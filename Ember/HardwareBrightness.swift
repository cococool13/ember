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

/// Pure, testable state machine that reconciles Ember's dimming with manual user
/// brightness adjustments (Mac brightness keys or external monitor OSD).
///
/// Whenever observed physical brightness drifts more than `driftThreshold` (0.025)
/// from `lastWrittenHardware`, `baseline` is rebased cleanly so `baseline * currentDim`
/// matches the user's new physical brightness (clamped to `[0.05, 1.0]`).
struct UserBrightnessRebase: Equatable, Sendable {
    static let driftThreshold: Double = 0.025
    static let baselineRange: ClosedRange<Double> = 0.05 ... 1.0

    var baseline: Double
    var lastWrittenHardware: Double?
    var lastObservedHardware: Double?

    init(
        baseline: Double,
        lastWrittenHardware: Double? = nil,
        lastObservedHardware: Double? = nil
    ) {
        self.baseline = Self.clampBaseline(baseline)
        self.lastWrittenHardware = lastWrittenHardware.map(Self.clampUnit)
        self.lastObservedHardware = lastObservedHardware.map(Self.clampUnit)
    }

    /// Observes a physical hardware brightness reading while Ember is applying `currentDim`.
    /// Returns `true` if a user-initiated drift (`> 0.025`) caused `baseline` to rebase.
    @discardableResult
    mutating func observe(hardwareBrightness: Double, currentDim: Double) -> Bool {
        guard hardwareBrightness.isFinite else { return false }
        let observed = Self.clampUnit(hardwareBrightness)
        lastObservedHardware = observed

        let reference = lastWrittenHardware ?? baseline
        guard abs(observed - reference) > Self.driftThreshold else {
            return false
        }

        let dim = currentDim.isFinite ? Self.clampUnit(currentDim) : 1.0
        let rawBaseline = dim > 1e-6 ? (observed / dim) : observed
        baseline = Self.clampBaseline(rawBaseline)
        // Acknowledge the user's physical setting as the current hardware level so
        // identical subsequent splits do not immediately fight the adjustment.
        lastWrittenHardware = observed
        return true
    }

    /// Records a hardware brightness value committed by Ember.
    mutating func recordWrite(_ hardwareBrightness: Double) {
        guard hardwareBrightness.isFinite else { return }
        lastWrittenHardware = Self.clampUnit(hardwareBrightness)
    }

    /// Runs an optional observation check followed by `HardwareDimSplit.split` against
    /// the (possibly rebased) baseline.
    mutating func step(
        requestedDim: Double,
        observedHardware: Double?,
        previousDim: Double? = nil,
        hardwareFloor: Double = 0.08
    ) -> HardwareDimSplit {
        let clampedDim = Self.clampUnit(requestedDim)
        if let observed = observedHardware {
            _ = observe(hardwareBrightness: observed, currentDim: previousDim ?? clampedDim)
        }
        return HardwareDimSplit.split(
            requestedDim: clampedDim,
            baselineBrightness: baseline,
            hardwareFloor: hardwareFloor
        )
    }

    private static func clampUnit(_ value: Double) -> Double {
        min(1.0, max(0.0, value))
    }

    private static func clampBaseline(_ value: Double) -> Double {
        min(baselineRange.upperBound, max(baselineRange.lowerBound, value))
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
    private typealias IOAVServiceReadI2CFn = @convention(c) (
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
    private let avServiceReadI2CFn: IOAVServiceReadI2CFn?

    private let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue
    private let lock = NSLock()

    /// Per-display rebase state (baseline, lastWrittenHardware, lastObservedHardware).
    private var rebaseStates: [CGDirectDisplayID: UserBrightnessRebase] = [:]
    /// Optional pre-Ember CoreDisplay linear luminance captured at baseline acquisition,
    /// cleared if the user rebases brightness so `baselineNits` smoothly tracks `baseline`.
    private var capturedBaselineLinear: [CGDirectDisplayID: Double] = [:]
    /// Most recent `requestedDim` applied to each display (used when rebasing before a new dim).
    private var lastRequestedDim: [CGDirectDisplayID: Double] = [:]
    /// Number of in-flight hardware writes queued per display (prevents misreading stale HW as user drift).
    private var pendingWriteCount: [CGDirectDisplayID: Int] = [:]
    /// Monotonic uptime when the last hardware write finished for each display.
    private var lastWriteCompletedAt: [CGDirectDisplayID: TimeInterval] = [:]

    /// Cached external `DCPAVServiceProxy` handles per display (`nil` value = checked and absent).
    private var cachedAVServices: [CGDirectDisplayID: CFTypeRef?] = [:]
    /// Cached DDC brightness readings for non-blocking main-thread lookups.
    private var cachedDDCReadings: [CGDirectDisplayID: (value: Double, timestamp: TimeInterval)] = [:]
    /// Displays with an active asynchronous DDC read/poll in flight.
    private var ddcPollInFlight: Set<CGDirectDisplayID> = []

    private static let displayServicesSettleSeconds: TimeInterval = 0.25
    private static let ddcSettleSeconds: TimeInterval = 1.5
    private static let ddcPollIntervalSeconds: TimeInterval = 1.5
    private static let ddcI2CAddress: UInt32 = 0x37
    private static let ddcDataAddress: UInt32 = 0x51
    private static let ddcVCPLuminance: UInt8 = 0x10

    private init() {
        let q = DispatchQueue(label: "com.cohen.ember.hardware-brightness", qos: .utility)
        q.setSpecific(key: queueKey, value: 1)
        queue = q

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
            avServiceReadI2CFn = Self.loadSymbol(ioHandle, name: "IOAVServiceReadI2C")
        } else {
            avServiceCreateFn = nil
            avServiceWriteI2CFn = nil
            avServiceReadI2CFn = nil
        }
    }

    private static func loadSymbol<T>(_ handle: UnsafeMutableRawPointer, name: String) -> T? {
        guard let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    /// Mirrors `AppModel.isRunningTests` without crossing `@MainActor` isolation.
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
        return ProcessInfo.processInfo.arguments.contains { $0.contains("xctest") }
    }()

    // MARK: - Cache Invalidation

    /// Invalidates cached `IOAVService` and DDC readback state for a single display.
    func invalidateCache(for displayID: CGDirectDisplayID) {
        lock.lock()
        cachedAVServices.removeValue(forKey: displayID)
        cachedDDCReadings.removeValue(forKey: displayID)
        lock.unlock()
    }

    /// Invalidates all cached `IOAVService` handles (call on display reconfiguration).
    func invalidateAllCaches() {
        lock.lock()
        cachedAVServices.removeAll()
        cachedDDCReadings.removeAll()
        lock.unlock()
    }

    // MARK: - Luminance & Brightness Reads

    /// Returns the display's physical linear luminance fraction (0...1) from CoreDisplay
    /// when available, falling back to DisplayServices/DDC brightness raised to gamma ~2.2.
    func readLinearBrightness(for displayID: CGDirectDisplayID) -> Double {
        guard !Self.isRunningTests else { return 0.5 }
        if let linear = readCoreDisplayLinear(for: displayID) {
            return linear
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

    /// Estimates pre-Ember baseline peak white luminance (nits / cd/m²) using the
    /// captured (or user-rebased) baseline brightness rather than the Ember-dimmed
    /// hardware backlight, so `PhotonKernel` does not double-dim screen m-EDI.
    func baselineNits(for displayID: CGDirectDisplayID) -> Double {
        let peakSDRNits: Double = CGDisplayIsBuiltin(displayID) != 0 ? 500.0 : 350.0
        guard !Self.isRunningTests else {
            return max(12.0, peakSDRNits * 0.5)
        }

        lock.lock()
        let savedBaseline = rebaseStates[displayID]?.baseline
        let savedLinear = capturedBaselineLinear[displayID]
        lock.unlock()

        if let savedLinear {
            return max(12.0, peakSDRNits * min(1.0, max(0.0, savedLinear)))
        }
        if let savedBaseline {
            let linear = pow(min(1.0, max(0.0, savedBaseline)), 2.2)
            return max(12.0, peakSDRNits * linear)
        }
        return estimatedCurrentNits(for: displayID)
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
        if let level = readDisplayServicesBrightness(for: displayID) {
            return level
        }
        if let ddc = readDDCBrightness(for: displayID) {
            return ddc
        }
        lock.lock()
        let cached = rebaseStates[displayID]?.lastWrittenHardware ?? rebaseStates[displayID]?.baseline
        lock.unlock()
        return cached
    }

    /// Reads external monitor brightness (VCP 0x10 Luminance) via `IOAVServiceReadI2C`.
    ///
    /// Safe from any thread: off the main thread, performs DDC Get VCP 0x10 with retry
    /// and backoff; on the main thread, returns the cached reading immediately and
    /// schedules an asynchronous refresh on `queue` so UI never stalls.
    func readDDCBrightness(for displayID: CGDirectDisplayID) -> Double? {
        guard !Self.isRunningTests,
              CGDisplayIsBuiltin(displayID) == 0,
              avServiceCreateFn != nil,
              avServiceWriteI2CFn != nil,
              avServiceReadI2CFn != nil
        else {
            return nil
        }

        if Thread.isMainThread {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let cached = cachedDDCReadings[displayID]
            let shouldRefresh = !ddcPollInFlight.contains(displayID)
                && (cached == nil || (now - cached!.timestamp) >= Self.ddcPollIntervalSeconds)
            if shouldRefresh {
                ddcPollInFlight.insert(displayID)
            }
            lock.unlock()

            if shouldRefresh {
                queue.async { [weak self] in
                    guard let self else { return }
                    _ = self.readDDCBrightnessBlocking(for: displayID)
                    self.lock.lock()
                    self.ddcPollInFlight.remove(displayID)
                    self.lock.unlock()
                }
            }
            return cached?.value
        }

        return readDDCBrightnessBlocking(for: displayID)
    }

    /// Parses a VESA DDC/CI VCP 0x10 (Luminance) Feature Reply buffer (11+ bytes).
    /// Returns normalized brightness in `[0.0, 1.0]` when header, opcode, result code,
    /// VCP code, maximum value, and VESA checksum (`0x50 ^ bytes[0..<10]`) are all valid.
    static func parseDDCVCP10Reply(_ bytes: [UInt8]) -> Double? {
        guard bytes.count >= 11 else { return nil }
        // Standard VESA DDC/CI VCP Feature Reply layout:
        // [0]=0x6E (source), [1]=0x88 (len=8), [2]=0x02 (VCP Reply),
        // [3]=0x00 (no error), [4]=0x10 (VCP Luminance), [5]=type,
        // [6]=MH, [7]=ML, [8]=SH, [9]=SL, [10]=checksum.
        guard bytes[0] == 0x6E,
              (bytes[1] & 0x80) != 0,
              (bytes[1] & 0x7F) >= 8,
              bytes[2] == 0x02,
              bytes[3] == 0x00,
              bytes[4] == ddcVCPLuminance
        else {
            return nil
        }

        var expectedChecksum: UInt8 = 0x50
        for index in 0 ..< 10 {
            expectedChecksum ^= bytes[index]
        }
        guard bytes[10] == expectedChecksum else {
            return nil
        }

        let maxValue = (UInt16(bytes[6]) << 8) | UInt16(bytes[7])
        let currentValue = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        guard maxValue > 0 else { return nil }
        return min(1.0, max(0.0, Double(currentValue) / Double(maxValue)))
    }

    // MARK: - Dimming & Restore

    /// Captures the display's baseline brightness on first touch, reconciles any manual
    /// user brightness adjustments via `UserBrightnessRebase`, splits `requestedDim`
    /// between hardware backlight and software gamma table, writes hardware asynchronously,
    /// and returns the remaining `softwareDim` factor for `DisplayEngine`.
    func applyDim(_ requestedDim: Double, for displayID: CGDirectDisplayID) -> Double {
        let clampedDim = min(1.0, max(0.0, requestedDim))
        guard supportsHardwareControl(for: displayID) else {
            return clampedDim
        }

        let isDisplayServices = supportsDisplayServices(for: displayID)
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        let hasExisting = rebaseStates[displayID] != nil
        let pendingWrites = pendingWriteCount[displayID] ?? 0
        let lastCompleted = lastWriteCompletedAt[displayID] ?? 0
        let previousDim = lastRequestedDim[displayID]
        lock.unlock()

        if !hasExisting {
            let initialBrightness: Double?
            if isDisplayServices {
                initialBrightness = readDisplayServicesBrightness(for: displayID)
            } else {
                initialBrightness = readDDCBrightness(for: displayID)
            }
            guard let current = initialBrightness else {
                return clampedDim
            }
            let initialLinear = readCoreDisplayLinear(for: displayID)

            lock.lock()
            if rebaseStates[displayID] == nil {
                rebaseStates[displayID] = UserBrightnessRebase(baseline: current)
                if let initialLinear {
                    capturedBaselineLinear[displayID] = initialLinear
                }
            }
            lock.unlock()
        } else if pendingWrites == 0 {
            if isDisplayServices {
                if (now - lastCompleted) >= Self.displayServicesSettleSeconds,
                   let observed = readDisplayServicesBrightness(for: displayID)
                {
                    lock.lock()
                    if var state = rebaseStates[displayID] {
                        let rebased = state.observe(
                            hardwareBrightness: observed,
                            currentDim: previousDim ?? clampedDim
                        )
                        rebaseStates[displayID] = state
                        if rebased {
                            capturedBaselineLinear.removeValue(forKey: displayID)
                        }
                    }
                    lock.unlock()
                }
            } else if (now - lastCompleted) >= Self.ddcSettleSeconds {
                scheduleAsyncDDCRebasePoll(for: displayID, activeDim: previousDim ?? clampedDim)
            }
        }

        lock.lock()
        guard let state = rebaseStates[displayID] else {
            lock.unlock()
            return clampedDim
        }
        let baseline = state.baseline
        lastRequestedDim[displayID] = clampedDim
        lock.unlock()

        let split = HardwareDimSplit.split(requestedDim: clampedDim, baselineBrightness: baseline)
        enqueueHardwareWrite(split.hardwareBrightness, for: displayID)
        return split.softwareDim
    }

    func restore(displayID: CGDirectDisplayID) {
        lock.lock()
        let saved = rebaseStates.removeValue(forKey: displayID)?.baseline
        capturedBaselineLinear.removeValue(forKey: displayID)
        lastRequestedDim.removeValue(forKey: displayID)
        lock.unlock()

        guard let saved, !Self.isRunningTests else { return }
        enqueueRestoreWrite(saved, for: displayID)
    }

    func restoreAll() {
        let savedBaselines = takeAllSavedBaselines()
        guard !savedBaselines.isEmpty, !Self.isRunningTests else { return }
        queue.async { [weak self] in
            guard let self else { return }
            for (displayID, level) in savedBaselines {
                self.writeBrightnessNow(level, for: displayID)
            }
        }
    }

    /// Restores all saved hardware brightness baselines on `queue` and waits up to
    /// `timeout` seconds so quitting never leaves a display stuck dim.
    @discardableResult
    func restoreAllAndWait(timeout: TimeInterval = 0.35) -> Bool {
        let savedBaselines = takeAllSavedBaselines()
        guard !savedBaselines.isEmpty, !Self.isRunningTests else { return true }

        if DispatchQueue.getSpecific(key: queueKey) != nil {
            for (displayID, level) in savedBaselines {
                writeBrightnessNow(level, for: displayID)
            }
            return true
        }

        let clampedTimeout = max(0.0, timeout)
        let group = DispatchGroup()
        group.enter()
        queue.async { [weak self] in
            defer { group.leave() }
            guard let self else { return }
            for (displayID, level) in savedBaselines {
                self.writeBrightnessNow(level, for: displayID)
            }
        }
        return group.wait(timeout: .now() + clampedTimeout) == .success
    }

    private func takeAllSavedBaselines() -> [CGDirectDisplayID: Double] {
        lock.lock()
        let saved = rebaseStates.mapValues(\.baseline)
        rebaseStates.removeAll()
        capturedBaselineLinear.removeAll()
        lastRequestedDim.removeAll()
        lock.unlock()
        return saved
    }

    private func scheduleAsyncDDCRebasePoll(for displayID: CGDirectDisplayID, activeDim: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let lastRead = cachedDDCReadings[displayID]?.timestamp ?? 0
        guard !ddcPollInFlight.contains(displayID),
              (now - lastRead) >= Self.ddcPollIntervalSeconds
        else {
            lock.unlock()
            return
        }
        ddcPollInFlight.insert(displayID)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let observed = self.readDDCBrightnessBlocking(for: displayID)
            self.lock.lock()
            self.ddcPollInFlight.remove(displayID)
            if let observed,
               (self.pendingWriteCount[displayID] ?? 0) == 0,
               var state = self.rebaseStates[displayID]
            {
                let dim = self.lastRequestedDim[displayID] ?? activeDim
                let rebased = state.observe(hardwareBrightness: observed, currentDim: dim)
                self.rebaseStates[displayID] = state
                if rebased {
                    self.capturedBaselineLinear.removeValue(forKey: displayID)
                }
            }
            self.lock.unlock()
        }
    }

    private func enqueueHardwareWrite(_ brightness: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(1.0, max(0.0, brightness))
        lock.lock()
        if let previous = rebaseStates[displayID]?.lastWrittenHardware,
           abs(previous - clamped) < 0.002
        {
            lock.unlock()
            return
        }
        rebaseStates[displayID]?.recordWrite(clamped)
        pendingWriteCount[displayID, default: 0] += 1
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.writeBrightnessNow(clamped, for: displayID)
            let finishedAt = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            self.pendingWriteCount[displayID] = max(0, (self.pendingWriteCount[displayID] ?? 1) - 1)
            self.lastWriteCompletedAt[displayID] = finishedAt
            self.lock.unlock()
        }
    }

    private func enqueueRestoreWrite(_ brightness: Double, for displayID: CGDirectDisplayID) {
        let clamped = min(1.0, max(0.0, brightness))
        lock.lock()
        pendingWriteCount[displayID, default: 0] += 1
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.writeBrightnessNow(clamped, for: displayID)
            let finishedAt = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            self.pendingWriteCount[displayID] = max(0, (self.pendingWriteCount[displayID] ?? 1) - 1)
            self.lastWriteCompletedAt[displayID] = finishedAt
            self.lock.unlock()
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

    // MARK: - DisplayServices / CoreDisplay Helpers

    private func readCoreDisplayLinear(for displayID: CGDirectDisplayID) -> Double? {
        guard let getLinearBrightnessFn else { return nil }
        let linear = getLinearBrightnessFn(displayID)
        guard linear.isFinite, linear >= 0 else { return nil }
        return min(1.0, max(0.0, linear))
    }

    private func readDisplayServicesBrightness(for displayID: CGDirectDisplayID) -> Double? {
        guard let getBrightnessFn else { return nil }
        var level: Float = 0
        guard getBrightnessFn(displayID, &level) == 0, level.isFinite else { return nil }
        return min(1.0, max(0.0, Double(level)))
    }

    private func supportsDisplayServices(for displayID: CGDirectDisplayID) -> Bool {
        guard getBrightnessFn != nil, setBrightnessFn != nil else { return false }
        if let canChangeBrightnessFn {
            return canChangeBrightnessFn(displayID)
        }
        var level: Float = 0
        return getBrightnessFn?(displayID, &level) == 0
    }

    // MARK: - DDC/CI VCP 0x10 via Cached IOAVService

    private func supportsDDC(for displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(displayID) == 0,
              avServiceCreateFn != nil,
              avServiceWriteI2CFn != nil
        else {
            return false
        }
        return cachedExternalAVService(for: displayID) != nil
    }

    /// Reads VCP 0x10 (Luminance) synchronously with bounded retry/backoff.
    /// Must only run off the main thread.
    private func readDDCBrightnessBlocking(for displayID: CGDirectDisplayID) -> Double? {
        guard !Thread.isMainThread,
              CGDisplayIsBuiltin(displayID) == 0,
              let writeI2C = avServiceWriteI2CFn,
              let readI2C = avServiceReadI2CFn
        else {
            return nil
        }

        var request: [UInt8] = [0x82, 0x01, Self.ddcVCPLuminance, 0x00]
        var checksum = UInt8((Self.ddcI2CAddress << 1) & 0xFF) ^ UInt8(Self.ddcDataAddress & 0xFF)
        for index in 0 ..< 3 {
            checksum ^= request[index]
        }
        request[3] = checksum

        // Three attempts with 40ms / 60ms / 80ms wait intervals per VESA DDC/CI timing.
        let waitMicros: [useconds_t] = [40_000, 60_000, 80_000]
        for (attempt, delay) in waitMicros.enumerated() {
            guard let avService = cachedExternalAVService(for: displayID) else {
                return nil
            }

            var reqCopy = request
            let writeResult = reqCopy.withUnsafeMutableBytes { buffer -> IOReturn in
                guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
                return writeI2C(avService, Self.ddcI2CAddress, Self.ddcDataAddress, base, UInt32(buffer.count))
            }
            if writeResult != kIOReturnSuccess {
                if Self.isStaleAVServiceError(writeResult) {
                    invalidateCache(for: displayID)
                }
                if attempt + 1 < waitMicros.count {
                    usleep(delay / 2)
                }
                continue
            }

            usleep(delay)

            var reply = [UInt8](repeating: 0, count: 12)
            let readResult = reply.withUnsafeMutableBytes { buffer -> IOReturn in
                guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
                return readI2C(avService, Self.ddcI2CAddress, 0x00, base, UInt32(buffer.count))
            }
            if readResult != kIOReturnSuccess {
                if Self.isStaleAVServiceError(readResult) {
                    invalidateCache(for: displayID)
                }
                if attempt + 1 < waitMicros.count {
                    usleep(delay / 2)
                }
                continue
            }

            if let normalized = Self.parseDDCVCP10Reply(reply) {
                let now = ProcessInfo.processInfo.systemUptime
                lock.lock()
                cachedDDCReadings[displayID] = (value: normalized, timestamp: now)
                lock.unlock()
                return normalized
            }

            if attempt + 1 < waitMicros.count {
                usleep(delay / 2)
            }
        }
        return nil
    }

    /// Writes VCP 0x10 (Luminance, 0...100) to an external display via cached Apple Silicon DCPAVServiceProxy.
    private func writeDDCBrightness(_ normalized: Double, for displayID: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(displayID) == 0,
              let writeI2C = avServiceWriteI2CFn,
              let avService = cachedExternalAVService(for: displayID)
        else {
            return false
        }

        let clamped = min(1.0, max(0.0, normalized))
        let value = UInt16((clamped * 100.0).rounded())
        let highByte = UInt8((value >> 8) & 0xFF)
        let lowByte = UInt8(value & 0xFF)

        var packet: [UInt8] = [0x84, 0x03, Self.ddcVCPLuminance, highByte, lowByte, 0x00]
        var checksum = UInt8((Self.ddcI2CAddress << 1) & 0xFF) ^ UInt8(Self.ddcDataAddress & 0xFF)
        for index in 0 ..< 5 {
            checksum ^= packet[index]
        }
        packet[5] = checksum

        let result = packet.withUnsafeMutableBytes { buffer -> IOReturn in
            guard let base = buffer.baseAddress else { return kIOReturnBadArgument }
            return writeI2C(avService, Self.ddcI2CAddress, Self.ddcDataAddress, base, UInt32(buffer.count))
        }
        if result == kIOReturnSuccess {
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            cachedDDCReadings[displayID] = (value: clamped, timestamp: now)
            lock.unlock()
            return true
        }
        if Self.isStaleAVServiceError(result) {
            invalidateCache(for: displayID)
        }
        return false
    }

    private static func isStaleAVServiceError(_ code: IOReturn) -> Bool {
        code == kIOReturnNotAttached
            || code == kIOReturnNoDevice
            || code == kIOReturnOffline
            || code == kIOReturnNotReady
    }

    /// Returns a cached `DCPAVServiceProxy` `CFTypeRef` for `displayID`, performing an
    /// `IORegistry` lookup only on a cache miss (invalidated on display reconfiguration).
    private func cachedExternalAVService(for displayID: CGDirectDisplayID) -> CFTypeRef? {
        lock.lock()
        if let cachedEntry = cachedAVServices[displayID] {
            lock.unlock()
            return cachedEntry
        }
        lock.unlock()

        let discovered = findExternalAVService(for: displayID)

        lock.lock()
        cachedAVServices[displayID] = discovered
        lock.unlock()
        return discovered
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
