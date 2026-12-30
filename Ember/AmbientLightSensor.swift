import Combine
import Darwin
import Foundation
import IOKit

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
        lux: Double
    ) -> DisplayEngine.Target {
        guard phase == .evening || phase == .night, lux.isFinite else {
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

/// Reads the Mac's built-in ambient light sensor (event-driven Apple Silicon IOHID, or the Intel AppleLMUController fallback)
/// and publishes smoothed lux.
@MainActor
final class AmbientLightSensor: ObservableObject {
    static let smoothingAlpha = 0.25
    static let pollInterval: TimeInterval = 10.0

    @Published private(set) var lux: Double?

    private var timer: Timer?
    private var reader: AmbientLightHardwareReader?
    private var smoothedLux: Double?
    /// Without one there is nothing to read, now or later.
    private var hasSensor = true

    func start() {
        guard !AppModel.isRunningTests, timer == nil, reader == nil else { return }

        guard hasSensor else { return }
        let hardware = AmbientLightHardwareReader()
        guard hardware.isAvailable else {
            hasSensor = false
            return
        }
        reader = hardware
        poll()

        // Prefer zero-polling event-driven IOHID callbacks on Apple Silicon (0 idle wakeups/min).
        if hardware.startEventStream(onLux: { [weak self] lux in
            Task { @MainActor [weak self] in
                self?.ingestSample(lux)
            }
        }) {
            return
        }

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
        guard reader != nil else { return }
        timer?.invalidate()
        timer = nil
        reader?.close()
        reader = nil
        // The next reading may be hours away, and stands for itself.
        smoothedLux = nil
    }

    /// Updates smoothed `lux` using an exponential moving average.
    /// Avoids publishing noisy sub-lux jitter so idle CPU stays near zero.
    func ingestSample(_ rawLux: Double) {
        guard rawLux.isFinite else { return }
        let sample = max(0, rawLux)
        let smoothed = smoothedLux.map { $0 + Self.smoothingAlpha * (sample - $0) } ?? sample
        smoothedLux = smoothed
        if lux.map({ abs($0 - smoothed) >= 2 }) ?? true {
            lux = smoothed
        }
    }

    private func poll() {
        if let lux = reader?.readLux() {
            ingestSample(lux)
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
        if case .unavailable = backend { return false }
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

    func readLux() -> Double? {
        switch backend {
        case let .appleSilicon(hid):
            return hid.readLux()
        case let .intel(lmu):
            return lmu.readLux()
        case .unavailable:
            return nil
        }
    }

    func startEventStream(onLux: @escaping @Sendable (Double) -> Void) -> Bool {
        switch backend {
        case let .appleSilicon(hid):
            return hid.startEventStream(onLux: onLux)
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

/// Reads ambient light lux on Apple Silicon Macs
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

    private final class CallbackBox {
        let getFloatValue: GetFloatValueFn
        let onLux: @Sendable (Double) -> Void
        var lastEmitUptime: TimeInterval = 0

        init(getFloatValue: GetFloatValueFn, onLux: @escaping @Sendable (Double) -> Void) {
            self.getFloatValue = getFloatValue
            self.onLux = onLux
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

    func readLux() -> Double? {
        guard let client, let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] else {
            return nil
        }
        for service in services {
            if let event = copyEvent(service, Self.eventTypeAmbientLightSensor, 0, 0)?.takeRetainedValue() {
                if let lux = Self.lux(of: event, getFloat: getFloatValue) {
                    return lux
                }
            }
        }
        return nil
    }

    func startEventStream(onLux: @escaping @Sendable (Double) -> Void) -> Bool {
        guard let client, let scheduleWithQueue, let registerCallback, !isScheduled else {
            return false
        }
        let box = CallbackBox(getFloatValue: getFloatValue, onLux: onLux)
        callbackBox = box
        let targetPtr = Unmanaged.passUnretained(box).toOpaque()

        let callback: EventCallbackFn = { target, _, _, eventPtr in
            guard let target, let eventPtr else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(target).takeUnretainedValue()
            let now = ProcessInfo.processInfo.systemUptime
            // Coalesce bursty hardware ALS reports to at most 1 Hz.
            guard now - box.lastEmitUptime >= 1.0 else { return }
            let eventObj = Unmanaged<AnyObject>.fromOpaque(eventPtr).takeUnretainedValue()
            if let lux = AppleSiliconALS.lux(of: eventObj, getFloat: box.getFloatValue) {
                box.lastEmitUptime = now
                box.onLux(lux)
            }
        }

        registerCallback(client, callback, targetPtr, nil)
        scheduleWithQueue(client, eventQueue)
        isScheduled = true
        return true
    }

    private static func lux(of event: AnyObject, getFloat: GetFloatValueFn) -> Double? {
        let lux = getFloat(event, fieldLux)
        return lux.isFinite && lux >= 0 ? lux : nil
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
