import CoreGraphics
import Darwin
import Foundation
import IOKit

/// Splits a requested dim factor into hardware backlight brightness and remaining
/// software gamma-table dim, preferring hardware dimming first to preserve full bit depth.
struct HardwareDimSplit: Equatable, Sendable {
    var hardwareBrightness: Double
    var softwareDim: Double

    static func split(
        requestedDim: Double,
        baselineBrightness: Double,
        hardwareFloor: Double = 0.08
    ) -> HardwareDimSplit {
        let dim = min(1.0, max(0.0, requestedDim))
        let baseline = min(1.0, max(0.0, baselineBrightness))
        let floor = min(1.0, max(0.0, hardwareFloor))

        if dim >= 1.0 {
            return HardwareDimSplit(hardwareBrightness: baseline, softwareDim: 1.0)
        }
        if baseline <= 1e-9 {
            return HardwareDimSplit(hardwareBrightness: 0.0, softwareDim: dim)
        }

        let targetBrightness = baseline * dim
        let effectiveFloor = min(baseline, floor)

        if targetBrightness >= effectiveFloor {
            return HardwareDimSplit(hardwareBrightness: targetBrightness, softwareDim: 1.0)
        }

        let remainingSoftwareDim = effectiveFloor > 1e-9
            ? min(1.0, max(0.0, targetBrightness / effectiveFloor))
            : dim
        return HardwareDimSplit(
            hardwareBrightness: effectiveFloor,
            softwareDim: remainingSoftwareDim
        )
    }
}

/// Controls display backlight brightness via DisplayServices (Apple displays) and
/// DDC/CI VCP 0x10 via IOKit IOAVService (external monitors on Apple Silicon).
/// All private symbols are loaded dynamically and fail safely if unavailable.
final class HardwareBrightnessController: @unchecked Sendable {
    static let shared = HardwareBrightnessController()

    private typealias DisplayServicesGetBrightnessFn = @convention(c) (
        CGDirectDisplayID,
        UnsafeMutablePointer<Float>
    ) -> Int32
    private typealias DisplayServicesSetBrightnessFn = @convention(c) (
        CGDirectDisplayID,
        Float
    ) -> Int32
    private typealias DisplayServicesCanChangeBrightnessFn = @convention(c) (
        CGDirectDisplayID
    ) -> Bool

    private typealias IOAVServiceCreateWithServiceFn = @convention(c) (
        CFAllocator?,
        io_service_t
    ) -> Unmanaged<CFTypeRef>?
    private typealias IOAVServiceWriteI2CFn = @convention(c) (
        CFTypeRef,
        UInt32,
        UInt32,
        UnsafeMutableRawPointer,
        UInt32
    ) -> IOReturn

    private typealias CoreDisplayGetLinearBrightnessFn = @convention(c) (
        CGDirectDisplayID
    ) -> Double

    private let displayServicesHandle: UnsafeMutableRawPointer?
    private let getBrightnessFn: DisplayServicesGetBrightnessFn?
    private let setBrightnessFn: DisplayServicesSetBrightnessFn?
    private let canChangeBrightnessFn: DisplayServicesCanChangeBrightnessFn?

    private let coreDisplayHandle: UnsafeMutableRawPointer?
    private let getLinearBrightnessFn: CoreDisplayGetLinearBrightnessFn?

    private let ioKitHandle: UnsafeMutableRawPointer?
    private let avServiceCreateFn: IOAVServiceCreateWithServiceFn?
    private let avServiceWriteI2CFn: IOAVServiceWriteI2CFn?

    private let queue = DispatchQueue(label: "com.cohen.ember.hardware-brightness", qos: .utility)
    private let lock = NSLock()
    private var baselines: [CGDirectDisplayID: Double] = [:]
    private var lastWrittenHardware: [CGDirectDisplayID: Double] = [:]

    private init() {
        let dsPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        let dsHandle = dlopen(dsPath, RTLD_LAZY)
        displayServicesHandle = dsHandle
        if let dsHandle {
            getBrightnessFn = Self.loadSymbol(dsHandle, name: "DisplayServicesGetBrightness")
            setBrightnessFn = Self.loadSymbol(dsHandle, name: "DisplayServicesSetBrightness")
            canChangeBrightnessFn = Self.loadSymbol(dsHandle, name: "DisplayServicesCanChangeBrightness")
        } else {
            getBrightnessFn = nil
            setBrightnessFn = nil
            canChangeBrightnessFn = nil
        }

        let cdPath = "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"
        let cdHandle = dlopen(cdPath, RTLD_LAZY)
        coreDisplayHandle = cdHandle
        if let cdHandle {
            getLinearBrightnessFn = Self.loadSymbol(cdHandle, name: "CoreDisplay_Display_GetLinearBrightness")
        } else {
            getLinearBrightnessFn = nil
        }

        let ioPath = "/System/Library/Frameworks/IOKit.framework/IOKit"
        let ioHandle = dlopen(ioPath, RTLD_LAZY)
        ioKitHandle = ioHandle
        if let ioHandle {
            avServiceCreateFn = Self.loadSymbol(ioHandle, name: "IOAVServiceCreateWithService")
            avServiceWriteI2CFn = Self.loadSymbol(ioHandle, name: "IOAVServiceWriteI2C")
        } else {
            avServiceCreateFn = nil
            avServiceWriteI2CFn = nil
        }
    }

    private static func loadSymbol<T>(_ handle: UnsafeMutableRawPointer, name: String) -> T? {
        guard let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    private static let isRunningTests: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || env["XCTestBundlePath"] != nil
        {
            return true
        }
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-UITesting") {
                return true
            }
        #endif
        return false
    }()

    /// Returns the display's physical linear luminance fraction (0...1) from CoreDisplay
    /// when available, falling back to DisplayServices brightness squared (gamma ~2.2).
    func readLinearBrightness(for displayID: CGDirectDisplayID) -> Double {
        guard !Self.isRunningTests else { return 0.5 }
        if let getLinearBrightnessFn {
            let linear = getLinearBrightnessFn(displayID)
            if linear.isFinite, linear >= 0 {
                return min(1.0, max(0.0, linear))
            }
        }
        if let perceptual = readBrightness(for: displayID) {
            return pow(min(1.0, max(0.0, perceptual)), 2.2)
        }
        return 0.5
    }

    /// Estimates current physical peak white luminance (nits / cd/m²) for `displayID`.
    /// Liquid Retina XDR / Retina panels peak ~500–600 nits in SDR; external monitors ~350 nits.
    func estimatedCurrentNits(for displayID: CGDirectDisplayID) -> Double {
        let peakSDRNits: Double = CGDisplayIsBuiltin(displayID) != 0 ? 500.0 : 350.0
        let linear = readLinearBrightness(for: displayID)
        return max(12.0, peakSDRNits * linear)
    }

    func supportsHardwareControl(for displayID: CGDirectDisplayID) -> Bool {
        guard !Self.isRunningTests else { return false }
        if supportsDisplayServices(for: displayID) {
            return true
        }
        return supportsDDC(for: displayID)
    }

    func readBrightness(for displayID: CGDirectDisplayID) -> Double? {
        guard !Self.isRunningTests else { return nil }
        if let getBrightnessFn {
            var level: Float = 0
            if getBrightnessFn(displayID, &level) == 0, level.isFinite {
                return min(1.0, max(0.0, Double(level)))
            }
        }
        lock.lock()
        let cached = lastWrittenHardware[displayID] ?? baselines[displayID]
        lock.unlock()
        return cached
    }

    /// Captures the display's baseline brightness on first touch, splits `requestedDim`
    /// between hardware backlight and software gamma table, writes hardware asynchronously,
    /// and returns the remaining `softwareDim` factor for `DisplayEngine`.
    func applyDim(_ requestedDim: Double, for displayID: CGDirectDisplayID) -> Double {
        let clampedDim = min(1.0, max(0.0, requestedDim))
        guard supportsHardwareControl(for: displayID) else {
            return clampedDim
        }

        let baseline: Double
        lock.lock()
        if let saved = baselines[displayID] {
            baseline = saved
            lock.unlock()
        } else {
            lock.unlock()
            guard let current = readBrightness(for: displayID) else {
                return clampedDim
            }
            lock.lock()
            let recorded = baselines[displayID] ?? current
            baselines[displayID] = recorded
            baseline = recorded
            lock.unlock()
        }

        let split = HardwareDimSplit.split(requestedDim: clampedDim, baselineBrightness: baseline)
        enqueueHardwareWrite(split.hardwareBrightness, for: displayID)
        return split.softwareDim
    }

    func restore(displayID: CGDirectDisplayID) {
        lock.lock()
        let saved = baselines.removeValue(forKey: displayID)
        lastWrittenHardware.removeValue(forKey: displayID)
        lock.unlock()

        guard let saved, !Self.isRunningTests else { return }
        queue.async { [weak self] in
            self?.writeBrightnessNow(saved, for: displayID)
        }
    }

    func restoreAll() {
        lock.lock()
        let savedBaselines = baselines
        baselines.removeAll()
        lastWrittenHardware.removeAll()
        lock.unlock()

        guard !savedBaselines.isEmpty, !Self.isRunningTests else { return }
        queue.async { [weak self] in
            for (displayID, level) in savedBaselines {
                self?.writeBrightnessNow(level, for: displayID)
            }
        }
    }

    private func enqueueHardwareWrite(_ brightness: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(1.0, max(0.0, brightness))
        lock.lock()
        if let previous = lastWrittenHardware[displayID], abs(previous - clamped) < 0.002 {
            lock.unlock()
            return
        }
        lastWrittenHardware[displayID] = clamped
        lock.unlock()

        queue.async { [weak self] in
            self?.writeBrightnessNow(clamped, for: displayID)
        }
    }

    private func writeBrightnessNow(_ brightness: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(1.0, max(0.0, brightness))
        if let setBrightnessFn, supportsDisplayServices(for: displayID) {
            _ = setBrightnessFn(displayID, Float(clamped))
            return
        }
        _ = writeDDCBrightness(clamped, for: displayID)
    }

    private func supportsDisplayServices(for displayID: CGDirectDisplayID) -> Bool {
        guard getBrightnessFn != nil, setBrightnessFn != nil else { return false }
        if let canChangeBrightnessFn {
            return canChangeBrightnessFn(displayID)
        }
        var level: Float = 0
        return getBrightnessFn?(displayID, &level) == 0
    }

    private func supportsDDC(for displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(displayID) == 0, avServiceCreateFn != nil, avServiceWriteI2CFn != nil else { return false }
        return findExternalAVService(for: displayID) != nil
    }

    /// Writes VCP 0x10 (Luminance, 0...100) to an external display via Apple Silicon DCPAVServiceProxy.
    private func writeDDCBrightness(_ normalized: Double, for displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(displayID) == 0,
              let writeI2C = avServiceWriteI2CFn,
              let avService = findExternalAVService(for: displayID)
        else {
            return false
        }

        let value = UInt16((min(1.0, max(0.0, normalized)) * 100.0).rounded())
        let highByte = UInt8((value >> 8) & 0xFF)
        let lowByte = UInt8(value & 0xFF)
        let i2cAddress: UInt32 = 0x37
        let dataAddress: UInt32 = 0x51
        let vcpLuminance: UInt8 = 0x10

        var packet: [UInt8] = [0x84, 0x03, vcpLuminance, highByte, lowByte, 0x00]
        var checksum = UInt8((i2cAddress << 1) & 0xFF) ^ UInt8(dataAddress & 0xFF)
        for index in 0 ..< 5 {
            checksum ^= packet[index]
        }
        packet[5] = checksum

        let result = packet.withUnsafeMutableBytes { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return writeI2C(avService, i2cAddress, dataAddress, base, UInt32(buffer.count))
        }
        return result == kIOReturnSuccess
    }

    /// Matches an external `CGDirectDisplayID` to its specific Apple Silicon `DCPAVServiceProxy`
    /// using EDID ProductAttributes (VendorID / ProductID / SerialNumber), falling back to
    /// external display index order when multi-monitor attributes are unavailable.
    private func findExternalAVService(for displayID: CGDirectDisplayID) -> CFTypeRef? {
        guard let createService = avServiceCreateFn, let matching = IOServiceMatching("DCPAVServiceProxy") else { return nil }

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        let targetVendor = CGDisplayVendorNumber(displayID)
        let targetModel = CGDisplayModelNumber(displayID)
        let targetSerial = CGDisplaySerialNumber(displayID)

        var externalServices: [CFTypeRef] = []

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 {
                break
            }
            defer { IOObjectRelease(service) }

            guard let locationProp = IORegistryEntryCreateCFProperty(
                service,
                "Location" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String, locationProp == "External" else {
                continue
            }

            guard let avService = createService(kCFAllocatorDefault, service)?.takeRetainedValue() else {
                continue
            }

            if Self.serviceMatchesDisplay(
                service: service,
                vendor: targetVendor,
                model: targetModel,
                serial: targetSerial
            ) {
                return avService
            }
            externalServices.append(avService)
        }

        // Deterministic fallback for multi-monitor setups without ProductAttributes:
        // map by position among active external displays.
        guard !externalServices.isEmpty else { return nil }
        var count: UInt32 = 0
        if CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 {
            var active = [CGDirectDisplayID](repeating: 0, count: Int(count))
            if CGGetActiveDisplayList(count, &active, &count) == .success {
                let externals = active.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }
                if let idx = externals.firstIndex(of: displayID), idx < externalServices.count {
                    return externalServices[idx]
                }
            }
        }
        return externalServices.first
    }

    private static func serviceMatchesDisplay(
        service: io_service_t,
        vendor: UInt32,
        model: UInt32,
        serial: UInt32
    ) -> Bool {
        guard let attrs = IORegistryEntrySearchCFProperty(
            service,
            kIOServicePlane,
            "DisplayAttributes" as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? [String: Any],
            let productAttrs = attrs["ProductAttributes"] as? [String: Any]
        else {
            return false
        }
        let propProduct = (productAttrs["ProductID"] as? NSNumber)?.uint32Value
        let propSerial = (productAttrs["SerialNumber"] as? NSNumber)?.uint32Value
        if let propProduct, propProduct == model {
            if serial == 0 || propSerial == nil || propSerial == serial {
                return true
            }
        }
        _ = vendor
        return false
    }
}
