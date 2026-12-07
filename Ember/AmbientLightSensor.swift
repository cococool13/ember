import Combine
import Darwin
import Foundation
import IOKit

/// Broad ambient lighting bucket derived from the Mac's light sensor (lux).
enum RoomLightCondition: String, Equatable, Sendable {
    case dark
    case dim
    case indoor
    case bright

    var title: String {
        switch self {
        case .dark: return "Dark room"
        case .dim: return "Dim room"
        case .indoor: return "Indoor light"
        case .bright: return "Bright room"
        }
    }

    static func from(lux: Double) -> RoomLightCondition {
        let level = lux.isFinite ? max(0, lux) : 0
        if level < 15 {
            return .dark
        }
        if level < 80 {
            return .dim
        }
        if level < 350 {
            return .indoor
        }
        return .bright
    }
}

/// Blends the scheduled display target with ambient room brightness during
/// evening and night phases so bright rooms stay legible and pitch-black
/// rooms do not glare.
enum AmbientFusion {
    private static let brightStartLux = 150.0
    private static let brightFullLux = 800.0
    private static let brightTargetKelvin = 4500.0
    private static let maxBrightKelvinBlend = 0.45
    private static let maxBrightDimLift = 0.18
    private static let maxBrightDimCap = 0.95

    private static let darkStartLux = 40.0
    private static let minDarkDimMultiplier = 0.85
    private static let darkDimFloor = 0.30

    static func adjust(
        target: DisplayEngine.Target,
        phase: Phase,
        lux: Double,
        enabled: Bool
    ) -> DisplayEngine.Target {
        guard enabled, phase == .evening || phase == .night, lux.isFinite else {
            return target
        }

        let level = max(0, lux)
        var kelvin = target.kelvin
        var dim = target.dim

        if level > brightStartLux {
            let t = Schedule.ease((level - brightStartLux) / (brightFullLux - brightStartLux))
            if kelvin < brightTargetKelvin {
                kelvin = Schedule.blendKelvin(kelvin, brightTargetKelvin, maxBrightKelvinBlend * t)
            }
            let lifted = min(maxBrightDimCap, dim + maxBrightDimLift * t)
            dim = max(dim, lifted)
        } else if level < darkStartLux {
            let t = Schedule.ease((darkStartLux - level) / darkStartLux)
            let multiplier = Schedule.lerp(1.0, minDarkDimMultiplier, t)
            dim = max(darkDimFloor, dim * multiplier)
        }

        return DisplayEngine.Target(kelvin: kelvin, dim: dim)
    }
}

/// Reads the Mac's built-in ambient light sensor (event-driven Apple Silicon IOHID
/// with full CIE XYZ + room CCT spectral channels, or Intel AppleLMUController fallback)
/// and publishes smoothed lux, room CCT, CIE S 026 room m-EDI, and room condition.
@MainActor
final class AmbientLightSensor: ObservableObject {
    static let smoothingAlpha = 0.25
    static let pollInterval: TimeInterval = 10.0

    @Published private(set) var lux: Double?
    @Published private(set) var spectralSample: AmbientSpectralSample?
    @Published private(set) var condition: RoomLightCondition?
    @Published private(set) var isAvailable = false
    @Published private(set) var isEventDriven = false

    private var timer: Timer?
    private var reader: AmbientLightHardwareReader?
    private var smoothedLux: Double?
    private var smoothedCCT: Double?

    init() {}

    func start() {
        guard !AppModel.isRunningTests, timer == nil, reader == nil else { return }

        let hardware = AmbientLightHardwareReader()
        reader = hardware
        if isAvailable != hardware.isAvailable {
            isAvailable = hardware.isAvailable
        }

        poll()

        // Prefer zero-polling event-driven IOHID callbacks on Apple Silicon (0 idle wakeups/min).
        if hardware.startEventStream(onSample: { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.ingestSpectralSample(sample)
            }
        }) {
            isEventDriven = true
            return
        }

        isEventDriven = false
        let pollTimer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.poll()
            }
        }
        pollTimer.tolerance = 2.0
        RunLoop.main.add(pollTimer, forMode: .common)
        timer = pollTimer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        reader?.close()
        reader = nil
        isEventDriven = false
    }

    /// Updates smoothed `lux` and `condition` using exponential moving average.
    /// Avoids publishing noisy sub-lux jitter so idle CPU stays near zero.
    func ingestSample(_ rawLux: Double) {
        guard rawLux.isFinite else { return }
        ingestSpectralSample(AmbientSpectralSample.from(lux: rawLux))
    }

    func ingestSpectralSample(_ raw: AmbientSpectralSample) {
        guard raw.lux.isFinite else { return }
        let sampleLux = max(0, raw.lux)
        let smoothed: Double
        if let current = smoothedLux ?? lux {
            smoothed = current + Self.smoothingAlpha * (sampleLux - current)
        } else {
            smoothed = sampleLux
        }
        smoothedLux = smoothed

        var nextCCT: Double?
        if let rawCCT = raw.cctKelvin, rawCCT.isFinite, rawCCT >= 1000, rawCCT <= 25000 {
            if let currentCCT = smoothedCCT {
                nextCCT = currentCCT + Self.smoothingAlpha * (rawCCT - currentCCT)
            } else {
                nextCCT = rawCCT
            }
            smoothedCCT = nextCCT
        } else {
            nextCCT = smoothedCCT
        }

        let nextSpectral = AmbientSpectralSample.from(
            lux: smoothed,
            cieXYZ: raw.cieXYZ,
            cctKelvin: nextCCT
        )
        let nextCondition = RoomLightCondition.from(lux: smoothed)
        let significantLux = lux.map { abs($0 - smoothed) >= 2.0 } ?? true
        let significantCCT = (spectralSample?.cctKelvin != nil && nextCCT != nil)
            ? abs((spectralSample?.cctKelvin ?? 0) - (nextCCT ?? 0)) >= 80.0
            : (spectralSample?.cctKelvin == nil && nextCCT != nil)

        if AppModel.isRunningTests || significantLux || significantCCT || condition != nextCondition {
            lux = smoothed
            spectralSample = nextSpectral
            if condition != nextCondition {
                condition = nextCondition
            }
        }
    }

    private func poll() {
        guard let reader else { return }
        if let sample = reader.readSpectralSample() {
            if !isAvailable {
                isAvailable = true
            }
            ingestSpectralSample(sample)
        }
    }
}

// MARK: - Hardware Reader (Apple Silicon IOHID + Intel AppleLMUController)

private final class AmbientLightHardwareReader {
    private enum Backend {
        case appleSilicon(AppleSiliconALS)
        case intel(IntelLMU)
        case unavailable
    }

    private var backend: Backend

    var isAvailable: Bool {
        if case .unavailable = backend {
            return false
        }
        return true
    }

    init() {
        if let hid = AppleSiliconALS() {
            backend = .appleSilicon(hid)
        } else if let lmu = IntelLMU() {
            backend = .intel(lmu)
        } else {
            backend = .unavailable
        }
    }

    func readSpectralSample() -> AmbientSpectralSample? {
        switch backend {
        case let .appleSilicon(hid):
            return hid.readSpectralSample()
        case let .intel(lmu):
            return lmu.readLux().map { AmbientSpectralSample.from(lux: $0) }
        case .unavailable:
            return nil
        }
    }

    func startEventStream(onSample: @escaping @Sendable (AmbientSpectralSample) -> Void) -> Bool {
        switch backend {
        case let .appleSilicon(hid):
            return hid.startEventStream(onSample: onSample)
        case .intel, .unavailable:
            return false
        }
    }

    func close() {
        switch backend {
        case let .appleSilicon(hid):
            hid.close()
        case let .intel(lmu):
            lmu.close()
        case .unavailable:
            break
        }
        backend = .unavailable
    }

    deinit {
        close()
    }
}

/// Reads ambient light lux, CIE 1931 XYZ chromaticity, and room CCT (Kelvin) on Apple Silicon Macs
/// via private IOHIDEventSystemClient symbols, using zero-polling dispatch-queue event callbacks.
private final class AppleSiliconALS {
    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloatValueFn = @convention(c) (AnyObject, UInt32) -> Double
    private typealias ScheduleWithQueueFn = @convention(c) (AnyObject, DispatchQueue) -> Void
    private typealias UnscheduleFromQueueFn = @convention(c) (AnyObject, DispatchQueue) -> Void
    private typealias EventCallbackFn = @convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Void
    private typealias RegisterCallbackFn = @convention(c) (
        AnyObject,
        EventCallbackFn?,
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> Void

    private static let eventTypeAmbientLightSensor: Int64 = 12
    private static let fieldLux: UInt32 = (12 << 16) | 0
    private static let fieldColorX: UInt32 = (12 << 16) | 7
    private static let fieldColorY: UInt32 = (12 << 16) | 8
    private static let fieldColorZ: UInt32 = (12 << 16) | 9
    private static let fieldCCT: UInt32 = (12 << 16) | 10

    private final class CallbackBox {
        let getFloatValue: GetFloatValueFn
        let onSample: @Sendable (AmbientSpectralSample) -> Void
        var lastEmitUptime: TimeInterval = 0

        init(getFloatValue: GetFloatValueFn, onSample: @escaping @Sendable (AmbientSpectralSample) -> Void) {
            self.getFloatValue = getFloatValue
            self.onSample = onSample
        }
    }

    private var handle: UnsafeMutableRawPointer?
    private var client: AnyObject?
    private let copyServices: CopyServicesFn
    private let copyEvent: CopyEventFn
    private let getFloatValue: GetFloatValueFn
    private let scheduleWithQueue: ScheduleWithQueueFn?
    private let unscheduleFromQueue: UnscheduleFromQueueFn?
    private let registerCallback: RegisterCallbackFn?
    private let eventQueue = DispatchQueue(label: "com.cohen.ember.als-hid", qos: .utility)
    private var callbackBox: CallbackBox?
    private var isScheduled = false

    init?() {
        guard let dl = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            return nil
        }

        let createSym = dlsym(dl, "IOHIDEventSystemClientCreate")
            ?? dlsym(dl, "IOHIDEventSystemClientCreateSimpleClient")
        guard
            let createSym,
            let setMatchingSym = dlsym(dl, "IOHIDEventSystemClientSetMatching"),
            let copyServicesSym = dlsym(dl, "IOHIDEventSystemClientCopyServices"),
            let copyEventSym = dlsym(dl, "IOHIDServiceClientCopyEvent"),
            let getFloatSym = dlsym(dl, "IOHIDEventGetFloatValue")
        else {
            dlclose(dl)
            return nil
        }

        let createClient = unsafeBitCast(createSym, to: CreateClientFn.self)
        let setMatching = unsafeBitCast(setMatchingSym, to: SetMatchingFn.self)
        let copyServicesFn = unsafeBitCast(copyServicesSym, to: CopyServicesFn.self)
        let copyEventFn = unsafeBitCast(copyEventSym, to: CopyEventFn.self)
        let getFloatFn = unsafeBitCast(getFloatSym, to: GetFloatValueFn.self)

        guard let created = createClient(kCFAllocatorDefault)?.takeRetainedValue() else {
            dlclose(dl)
            return nil
        }

        let matching: [String: Int] = [
            "PrimaryUsagePage": 0xFF00,
            "PrimaryUsage": 0x0004,
        ]
        setMatching(created, matching as CFDictionary)

        guard let services = copyServicesFn(created)?.takeRetainedValue() as? [AnyObject], !services.isEmpty else {
            dlclose(dl)
            return nil
        }

        handle = dl
        client = created
        copyServices = copyServicesFn
        copyEvent = copyEventFn
        getFloatValue = getFloatFn
        scheduleWithQueue = dlsym(dl, "IOHIDEventSystemClientScheduleWithDispatchQueue")
            .map { unsafeBitCast($0, to: ScheduleWithQueueFn.self) }
        unscheduleFromQueue = dlsym(dl, "IOHIDEventSystemClientUnscheduleFromDispatchQueue")
            .map { unsafeBitCast($0, to: UnscheduleFromQueueFn.self) }
        registerCallback = dlsym(dl, "IOHIDEventSystemClientRegisterEventCallback")
            .map { unsafeBitCast($0, to: RegisterCallbackFn.self) }
    }

    func readSpectralSample() -> AmbientSpectralSample? {
        guard let client, let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] else {
            return nil
        }
        for service in services {
            if let event = copyEvent(service, Self.eventTypeAmbientLightSensor, 0, 0)?.takeRetainedValue() {
                if let sample = Self.extractSpectralSample(from: event, getFloat: getFloatValue) {
                    return sample
                }
            }
        }
        return nil
    }

    func startEventStream(onSample: @escaping @Sendable (AmbientSpectralSample) -> Void) -> Bool {
        guard let client, let scheduleWithQueue, let registerCallback, !isScheduled else {
            return false
        }
        let box = CallbackBox(getFloatValue: getFloatValue, onSample: onSample)
        callbackBox = box
        let targetPtr = Unmanaged.passUnretained(box).toOpaque()

        let callback: EventCallbackFn = { target, _, _, eventPtr in
            guard let target, let eventPtr else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(target).takeUnretainedValue()
            let now = ProcessInfo.processInfo.systemUptime
            // Coalesce bursty hardware ALS reports to at most 1 Hz.
            guard now - box.lastEmitUptime >= 1.0 else { return }
            let eventObj = Unmanaged<AnyObject>.fromOpaque(eventPtr).takeUnretainedValue()
            if let sample = AppleSiliconALS.extractSpectralSample(from: eventObj, getFloat: box.getFloatValue) {
                box.lastEmitUptime = now
                box.onSample(sample)
            }
        }

        registerCallback(client, callback, targetPtr, nil)
        scheduleWithQueue(client, eventQueue)
        isScheduled = true
        return true
    }

    private static func extractSpectralSample(
        from event: AnyObject,
        getFloat: GetFloatValueFn
    ) -> AmbientSpectralSample? {
        let lux = getFloat(event, fieldLux)
        guard lux.isFinite, lux >= 0 else { return nil }
        let x = getFloat(event, fieldColorX)
        let y = getFloat(event, fieldColorY)
        let z = getFloat(event, fieldColorZ)
        let cct = getFloat(event, fieldCCT)
        let xyz: ColorScience.Vector3? = (x.isFinite && y.isFinite && z.isFinite && y > 0.01)
            ? ColorScience.Vector3(x: x, y: y, z: z)
            : nil
        let validCCT: Double? = (cct.isFinite && cct >= 1000 && cct <= 25000) ? cct : nil
        return AmbientSpectralSample.from(lux: lux, cieXYZ: xyz, cctKelvin: validCCT)
    }

    func close() {
        if isScheduled, let client {
            registerCallback?(client, nil, nil, nil)
            unscheduleFromQueue?(client, eventQueue)
            isScheduled = false
        }
        callbackBox = nil
        client = nil
        if let handle {
            dlclose(handle)
            self.handle = nil
        }
    }

    deinit {
        close()
    }
}

/// Reads ambient light on Intel Macs via the `AppleLMUController` IOKit service.
private final class IntelLMU {
    private var connection: io_connect_t = 0

    init?() {
        guard let matching = IOServiceMatching("AppleLMUController") else {
            return nil
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else {
            return nil
        }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = 0
        let result = IOServiceOpen(service, mach_task_self_, 0, &connect)
        guard result == KERN_SUCCESS, connect != IO_OBJECT_NULL else {
            return nil
        }
        connection = connect
    }

    func readLux() -> Double? {
        guard connection != IO_OBJECT_NULL else { return nil }
        var outputCount: UInt32 = 2
        var values: [UInt64] = [0, 0]
        let status = IOConnectCallMethod(
            connection,
            0,
            nil,
            0,
            nil,
            0,
            &values,
            &outputCount,
            nil,
            nil
        )
        guard status == KERN_SUCCESS, outputCount > 0 else {
            return nil
        }
        let averageRaw: Double
        if outputCount >= 2 {
            averageRaw = Double(values[0] + values[1]) * 0.5
        } else {
            averageRaw = Double(values[0])
        }
        // Linear approximation mapping AppleLMUController raw counts to lux.
        return max(0, averageRaw * 3.9e-5)
    }

    func close() {
        if connection != IO_OBJECT_NULL {
            IOServiceClose(connection)
            connection = IO_OBJECT_NULL
        }
    }

    deinit {
        close()
    }
}
