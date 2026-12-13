import CoreGraphics
import Darwin
import Foundation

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
/// brightness adjustments (Mac brightness keys or a monitor's slider).
///
/// Whenever observed physical brightness drifts more than `driftThreshold` (0.025)
/// from `lastWrittenHardware`, `baseline` is rebased cleanly so `baseline * currentDim`
/// matches the user's new physical brightness (clamped to `[0, 1]`).
struct UserBrightnessRebase: Equatable, Sendable {
    static let driftThreshold: Double = 0.025
    /// Down to 0: a backlight the user keeps at 2% goes back to 2%, not up to some minimum.
    static let baselineRange: ClosedRange<Double> = 0.0 ... 1.0

    var baseline: Double
    var lastWrittenHardware: Double?

    init(baseline: Double, lastWrittenHardware: Double? = nil) {
        self.baseline = Self.clampBaseline(baseline)
        self.lastWrittenHardware = lastWrittenHardware.map(Self.clampUnit)
    }

    /// Observes a physical hardware brightness reading while Ember is applying `currentDim`.
    /// Returns `true` if a user-initiated drift (`> 0.025`) caused `baseline` to rebase.
    @discardableResult
    mutating func observe(hardwareBrightness: Double, currentDim: Double) -> Bool {
        guard hardwareBrightness.isFinite else { return false }
        let observed = Self.clampUnit(hardwareBrightness)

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

// MARK: - Control

/// A way to read and set the brightness of monitors. The app has `SystemBacklight`; tests bring their own.
protocol BacklightControl: Sendable {
    /// The monitor on `displayID`, by an identity it keeps when it moves to another slot. Nil when it has none, and then it
    /// can't be told from the next one on this slot.
    func monitor(on displayID: CGDirectDisplayID) -> String?
    /// The slot `monitor` is on now, or nil while it isn't connected.
    func displayID(of monitor: String) -> CGDirectDisplayID?
    /// False for a monitor without a brightness control, and for a moment after the displays wake for one that has it.
    func isAvailable(on displayID: CGDirectDisplayID) -> Bool
    /// 0...1, as the brightness slider shows it.
    func brightness(of displayID: CGDirectDisplayID) -> Double?
    /// Whether the control took it, which it can't while it isn't available. Only a reading tells whether the monitor did too.
    func setBrightness(_ level: Double, of displayID: CGDirectDisplayID) -> Bool
    /// The share of its peak luminance a monitor is at, where macOS knows it.
    func luminance(of displayID: CGDirectDisplayID) -> Double?
}

/// Controls nothing. Tests that don't bring a control of their own get this one, so they can't reach a real monitor.
struct NoBacklight: BacklightControl {
    func monitor(on _: CGDirectDisplayID) -> String? { nil }
    func displayID(of _: String) -> CGDirectDisplayID? { nil }
    func isAvailable(on _: CGDirectDisplayID) -> Bool { false }
    func brightness(of _: CGDirectDisplayID) -> Double? { nil }
    func setBrightness(_: Double, of _: CGDirectDisplayID) -> Bool { false }
    func luminance(of _: CGDirectDisplayID) -> Double? { nil }
}

/// The brightness control of macOS itself: built-in panels, Apple displays and every monitor with a slider in System
/// Settings. Its functions are private and loaded by name. Without them nothing can be controlled, and the gamma table dims.
final class SystemBacklight: BacklightControl, @unchecked Sendable {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias CanChangeBrightness = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias GetLinearBrightness = @convention(c) (CGDirectDisplayID) -> Double

    private let getBrightness: GetBrightness?
    private let setBrightness: SetBrightness?
    private let canChangeBrightness: CanChangeBrightness?
    private let getLinearBrightness: GetLinearBrightness?

    init() {
        let services = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        getBrightness = Self.symbol("DisplayServicesGetBrightness", in: services)
        setBrightness = Self.symbol("DisplayServicesSetBrightness", in: services)
        canChangeBrightness = Self.symbol("DisplayServicesCanChangeBrightness", in: services)
        let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)
        getLinearBrightness = Self.symbol("CoreDisplay_Display_GetLinearBrightness", in: coreDisplay)
    }

    private static func symbol<T>(_ name: String, in library: UnsafeMutableRawPointer?) -> T? {
        guard let library, let symbol = dlsym(library, name) else { return nil }
        return unsafeBitCast(symbol, to: T.self)
    }

    func monitor(on displayID: CGDirectDisplayID) -> String? {
        DisplayManager.persistentUUID(of: displayID)
    }

    func displayID(of monitor: String) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var online = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &online, &count) == .success else { return nil }
        // Without a match there is none. The first display in the list would be some other monitor.
        return online.prefix(Int(count)).first { DisplayManager.persistentUUID(of: $0) == monitor }
    }

    func isAvailable(on displayID: CGDirectDisplayID) -> Bool {
        supportsDisplayServices(for: displayID) || supportsDDC(for: displayID)
    }

    func brightness(of displayID: CGDirectDisplayID) -> Double? {
        var level: Float = 0
        guard let getBrightness, getBrightness(displayID, &level) == 0, level.isFinite else { return nil }
        return min(1.0, max(0.0, Double(level)))
    }

    func setBrightness(_ level: Double, of displayID: CGDirectDisplayID) -> Bool {
        // Nothing goes out over DDC. See `supportsDDC`.
        guard let setBrightness, supportsDisplayServices(for: displayID) else { return false }
        return setBrightness(displayID, Float(min(1.0, max(0.0, level)))) == 0
    }

    func luminance(of displayID: CGDirectDisplayID) -> Double? {
        guard let linear = getLinearBrightness?(displayID), linear.isFinite, linear >= 0 else { return nil }
        return min(1.0, linear)
    }

    private func supportsDisplayServices(for displayID: CGDirectDisplayID) -> Bool {
        guard getBrightness != nil, setBrightness != nil else { return false }
        return canChangeBrightness?(displayID) ?? (brightness(of: displayID) != nil)
    }

    /// No monitor is dimmed over DDC/CI. macOS doesn't say which I2C channel leads to which monitor: the EDID isn't on the
    /// channel's own branch of the registry. Going by the order in the list instead can dim the wrong one. The gamma table dims
    /// these.
    private func supportsDDC(for _: CGDirectDisplayID) -> Bool {
        false
    }
}

// MARK: - Controller

/// Dims through the backlight first, which keeps the full bit depth of the gamma table, and gives every monitor its own
/// brightness back when Ember is done.
///
/// Monitors go by their UUID. A display ID is only a slot. Unplug one of two monitors and the other can end up with its
/// number, and used to end up with its brightness as well.
final class HardwareBrightnessController: @unchecked Sendable {
    static let shared = HardwareBrightnessController(
        control: isRunningTests ? NoBacklight() : SystemBacklight(), dimAgain: { DisplayEngine.rewriteFrame() }
    )

    /// A monitor that doesn't take its own brightness back, or can't be dimmed yet, is asked again this often, and for this many
    /// times. After that it waits for `retryRestores`.
    static let retryInterval: TimeInterval = 1
    static let retries = 10
    /// A reading can be this far behind a write.
    private static let settleSeconds: TimeInterval = 0.25

    /// A monitor Ember has dimmed, until its own brightness is confirmed to be back.
    private struct Backlight {
        /// The user's own brightness, and the last one Ember sent.
        var rebase: UserBrightnessRebase
        /// What the monitor's own brightness was in luminance. Nil once the user has picked another one.
        var luminance: Double?
        /// The dim asked for last.
        var dim = 1.0
        /// Ember is done with this one, and `rebase.baseline` is still on its way back to it.
        var isUnrestored = false
        /// The last level that is known to have reached the monitor.
        var arrived: Double?
        var writesUnderWay = 0
        var lastWriteAt = -TimeInterval.infinity
        /// A brightness of an unrestored monitor that isn't from Ember, and since when it has been there.
        var strange: (level: Double, since: TimeInterval)?

        /// No write of Ember's can still be changing what the monitor reads.
        func isSettled(at time: TimeInterval) -> Bool {
            writesUnderWay == 0 && time - lastWriteAt >= HardwareBrightnessController.settleSeconds
        }

        /// Neither where Ember left it nor where it belongs: somebody has moved the slider.
        func isUsersOwn(_ level: Double) -> Bool {
            abs(level - rebase.baseline) > UserBrightnessRebase.driftThreshold
                && abs(level - (rebase.lastWrittenHardware ?? rebase.baseline)) > UserBrightnessRebase.driftThreshold
        }

        /// Dimming starts again before the monitor has its own brightness back. That one still counts, not the one it is at now.
        mutating func resume(at level: Double?) {
            // Without a reading the next write has to go out whatever it is.
            rebase.lastWrittenHardware = level
            strange = nil
        }

        mutating func finishWrite(of level: Double, arrived hasArrived: Bool, at time: TimeInterval) {
            writesUnderWay -= 1
            lastWriteAt = time
            if hasArrived {
                arrived = level
            }
            // Only the last one under way decides. If it never got there, the next frame has to send it again.
            if writesUnderWay == 0 {
                rebase.lastWrittenHardware = arrived
            }
        }
    }

    private let control: BacklightControl
    private let now: () -> TimeInterval
    private let later: (TimeInterval, @escaping () -> Void) -> Void
    /// Has the last frame sent once more, so `applyDim` is called again.
    private let dimAgain: () -> Void
    /// Everything that sets a brightness runs here, one after the other.
    private let queue = DispatchQueue(label: "com.cohen.ember.hardware-brightness", qos: .utility)
    private let lock = NSLock()
    // Guarded by `lock`, which is never held while a monitor is asked something.
    private var backlights: [String: Backlight] = [:]
    /// Displays to be dimmed that only have the gamma table for it, because their monitor doesn't answer or reads something odd.
    private var waiting: Set<CGDirectDisplayID> = []
    private var retriesLeft = 0
    private var isRetryScheduled = false

    init(
        control: BacklightControl,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        later: @escaping (TimeInterval, @escaping () -> Void) -> Void = {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + $0, execute: $1)
        },
        dimAgain: @escaping () -> Void = {}
    ) {
        self.control = control
        self.now = now
        self.later = later
        self.dimAgain = dimAgain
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

    func supportsHardwareControl(for displayID: CGDirectDisplayID) -> Bool {
        control.isAvailable(on: displayID)
    }

    /// Peak white of the panel (nits / cd/m²) at the user's own brightness, without Ember's dim, or `PhotonKernel` would count
    /// that twice. Liquid Retina XDR and Retina panels peak near 500 nits in SDR, external monitors near 350.
    func baselineNits(for displayID: CGDirectDisplayID) -> Double {
        let peak: Double = CGDisplayIsBuiltin(displayID) != 0 ? 500.0 : 350.0
        let monitor = control.monitor(on: displayID)
        let share: Double
        if let light = lock.withLock({ monitor.flatMap { backlights[$0] } }) {
            share = light.luminance ?? pow(light.rebase.baseline, 2.2)
        } else {
            share = control.luminance(of: displayID) ?? control.brightness(of: displayID).map { pow($0, 2.2) } ?? 0.5
        }
        return max(12.0, peak * share)
    }

    // MARK: Dimming

    /// Splits `requestedDim` between the backlight and the gamma table, sends the backlight its part, and returns what is
    /// left for the gamma table. The first call takes down the monitor's own brightness.
    func applyDim(_ requestedDim: Double, for displayID: CGDirectDisplayID) -> Double {
        let dim = min(1.0, max(0.0, requestedDim))
        guard control.isAvailable(on: displayID), let monitor = control.monitor(on: displayID),
              let baseline = baseline(of: monitor, on: displayID, dim: dim)
        else {
            wait(for: displayID)
            return dim
        }
        let split = HardwareDimSplit.split(requestedDim: dim, baselineBrightness: baseline)
        enqueueWrite(split.hardwareBrightness, to: monitor)
        return split.softwareDim
    }

    /// The gamma table does it all for now. After a wake that is for a moment, but with steady light the next frame is hours away. So
    /// the retries look out for the monitor and then ask for a frame. Until they do, the dim counts twice on a backlight that is
    /// still lowered.
    private func wait(for displayID: CGDirectDisplayID) {
        let monitor = lock.withLock { !backlights.isEmpty } ? control.monitor(on: displayID) : nil
        let isNews = lock.withLock {
            var isNews = waiting.insert(displayID).inserted
            if let monitor, backlights[monitor]?.isUnrestored == false {
                backlights[monitor]?.isUnrestored = true
                isNews = true
            }
            if isNews {
                retriesLeft = Self.retries
            }
            return isNews
        }
        if isNews {
            scheduleRetry()
        }
    }

    /// The user's own brightness, with whatever they have changed about it since the last frame. Nil while there is no telling.
    private func baseline(of monitor: String, on displayID: CGDirectDisplayID, dim: Double) -> Double? {
        let known = lock.withLock {
            let known = backlights[monitor]
            // From here on it is being dimmed again, and no restore can start.
            backlights[monitor]?.isUnrestored = false
            return known
        }
        guard let known else {
            guard let level = control.brightness(of: displayID) else { return nil }
            let light = Backlight(
                rebase: UserBrightnessRebase(baseline: level), luminance: control.luminance(of: displayID), dim: dim
            )
            lock.withLock {
                backlights[monitor] = light
                waiting.remove(displayID)
            }
            return light.rebase.baseline
        }
        let level = known.isSettled(at: now()) ? control.brightness(of: displayID) : nil
        return lock.withLock {
            guard var light = backlights[monitor] else { return nil }
            if known.isUnrestored {
                // Somebody has moved the slider, or the monitor is still coming up after a wake. The retries find out which.
                if let level, light.isUsersOwn(level) { return nil }
                light.resume(at: level)
            } else if let level, light.rebase.observe(hardwareBrightness: level, currentDim: known.dim) {
                light.luminance = nil
            }
            light.dim = dim
            backlights[monitor] = light
            waiting.remove(displayID)
            return light.rebase.baseline
        }
    }

    private func enqueueWrite(_ level: Double, to monitor: String) {
        let isNews = lock.withLock {
            guard var light = backlights[monitor] else { return false }
            if let last = light.rebase.lastWrittenHardware, abs(last - level) < 0.002 {
                return false
            }
            light.rebase.recordWrite(level)
            light.writesUnderWay += 1
            backlights[monitor] = light
            return true
        }
        guard isNews else { return }
        queue.async { [self] in
            // Looked up now: the slot it was on a moment ago can be another monitor's.
            let hasArrived = control.displayID(of: monitor).map { control.setBrightness(level, of: $0) } ?? false
            let time = now()
            lock.withLock { backlights[monitor]?.finishWrite(of: level, arrived: hasArrived, at: time) }
        }
    }

    // MARK: Restoring

    /// The monitors that don't have their own brightness back yet, and what it is. One that is unplugged stays in here until
    /// it returns.
    var unrestored: [String: Double] {
        lock.withLock { backlights.filter { $0.value.isUnrestored }.mapValues(\.rebase.baseline) }
    }

    func restore(displayID: CGDirectDisplayID) {
        // Every frame comes by here for a display in true color, and nearly always there is nothing to give back.
        let (wasWaiting, isAnyDimmed) = lock.withLock { (waiting.remove(displayID) != nil, !backlights.isEmpty) }
        guard isAnyDimmed else { return }
        noteUserChanges()
        guard let monitor = control.monitor(on: displayID) else { return }
        let isNews = lock.withLock {
            // One that was to be dimmed again may have used up its retries.
            guard let light = backlights[monitor], !light.isUnrestored || wasWaiting else { return false }
            backlights[monitor]?.isUnrestored = true
            return true
        }
        if isNews {
            startRestoring()
        }
    }

    func restoreAll() {
        if markAllUnrestored() {
            startRestoring()
        }
    }

    /// Restores every monitor and waits up to `timeout` seconds for it, so quitting never leaves one dim. Returns whether all
    /// of them have their own brightness back. The others are asked again for as long as Ember runs.
    @discardableResult
    func restoreAllAndWait(timeout: TimeInterval = 0.35) -> Bool {
        guard markAllUnrestored() else { return true }
        // Waiting for the work item lifts everything ahead of it in the queue to the priority of whoever waits.
        return startRestoring().wait(timeout: .now() + max(0.0, timeout)) == .success && unrestored.isEmpty
    }

    /// The displays have just woken, or a monitor came, went or got its slider back.
    func retryRestores() {
        if lock.withLock({ isAnythingOpen }) {
            startRestoring()
        }
    }

    /// Waits until everything asked for so far has gone out (tests).
    func flush() {
        queue.sync {}
    }

    /// Captures manual brightness key presses made while dimmed before sleep or restore detaches the dim context.
    func noteUserChanges() {
        let dimmed = lock.withLock { backlights.filter { !$0.value.isUnrestored && $0.value.isSettled(at: now()) }.keys.sorted() }
        for monitor in dimmed {
            guard let displayID = control.displayID(of: monitor), control.isAvailable(on: displayID),
                  let level = control.brightness(of: displayID) else { continue }
            lock.withLock {
                guard var light = backlights[monitor], !light.isUnrestored, light.isSettled(at: now()) else { return }
                if light.rebase.observe(hardwareBrightness: level, currentDim: light.dim) { light.luminance = nil }
                backlights[monitor] = light
            }
        }
    }

    private func markAllUnrestored() -> Bool {
        noteUserChanges()
        return lock.withLock {
            waiting.removeAll()
            for monitor in backlights.keys {
                backlights[monitor]?.isUnrestored = true
            }
            return !backlights.isEmpty
        }
    }

    @discardableResult
    private func startRestoring() -> DispatchWorkItem {
        lock.withLock { retriesLeft = Self.retries }
        let work = DispatchWorkItem { [self] in seeWhoAnswers() }
        queue.async(execute: work)
        return work
    }

    /// Runs on `queue`, so after every write that was asked for before it.
    private func seeWhoAnswers() {
        let back = lock.withLock { waiting }.filter(canBeDimmed)
        // These are about to be dimmed again. Given back first, their light would go up and down.
        let spared = Set(back.compactMap(control.monitor(on:)))
        for monitor in unrestored.keys.sorted() where !spared.contains(monitor) {
            restore(monitor)
        }
        if !back.isEmpty {
            lock.withLock { waiting.subtract(back) }
            dimAgain()
        }
        scheduleRetry()
    }

    /// Whether `applyDim` would get through now. It goes by the same.
    private func canBeDimmed(_ displayID: CGDirectDisplayID) -> Bool {
        guard control.isAvailable(on: displayID), let monitor = control.monitor(on: displayID),
              let level = control.brightness(of: displayID)
        else { return false }
        let time = now()
        return lock.withLock {
            guard let light = backlights[monitor], light.isUnrestored, light.isSettled(at: time) else { return true }
            return !light.isUsersOwn(level)
        }
    }

    /// A monitor is without its own brightness, or without the dim it should have. Call it with `lock` held.
    private var isAnythingOpen: Bool {
        !waiting.isEmpty || backlights.values.contains(where: \.isUnrestored)
    }

    private func scheduleRetry() {
        let isDue = lock.withLock {
            guard !isRetryScheduled, retriesLeft > 0, isAnythingOpen else { return false }
            isRetryScheduled = true
            retriesLeft -= 1
            return true
        }
        guard isDue else { return }
        later(Self.retryInterval) { [weak self] in
            self?.queue.async {
                guard let self else { return }
                self.lock.withLock { self.isRetryScheduled = false }
                self.seeWhoAnswers()
            }
        }
    }

    /// One try. The monitor's own brightness is only forgotten once the monitor reads that brightness, or one the user picked.
    private func restore(_ monitor: String) {
        guard let displayID = control.displayID(of: monitor), control.isAvailable(on: displayID),
              let level = control.brightness(of: displayID)
        else { return }
        let time = now()
        let target = lock.withLock { () -> Double? in
            // With a dim still waiting behind this pass, the monitor would be forgotten now and dimmed for good afterwards. The pass
            // that was asked for after that dim sees to it.
            guard var light = backlights[monitor], light.isUnrestored, light.writesUnderWay == 0 else { return nil }
            guard !light.isSettled(at: time) || !light.isUsersOwn(level) else {
                // The user's own brightness stays. It has to hold for a second: right after the displays wake, a monitor may read
                // anything on its way to where Ember left it.
                let held = light.strange.flatMap { abs($0.level - level) <= UserBrightnessRebase.driftThreshold ? $0 : nil }
                light.strange = held ?? (level, time)
                let hasSettled = held.map { time - $0.since >= Self.retryInterval } ?? false
                backlights[monitor] = hasSettled ? nil : light
                return nil
            }
            light.strange = nil
            light.writesUnderWay += 1
            backlights[monitor] = light
            return light.rebase.baseline
        }
        guard let target else { return }
        let hasTaken = control.setBrightness(target, of: displayID)
        let reached = control.brightness(of: displayID)
        let finished = now()
        lock.withLock {
            guard var light = backlights[monitor] else { return }
            light.writesUnderWay -= 1
            light.lastWriteAt = finished
            light.arrived = reached ?? light.arrived
            let isBack = hasTaken && reached.map { abs($0 - target) <= UserBrightnessRebase.driftThreshold } ?? false
            // `applyDim` can have taken it up again in the meantime, and even let go of it once more.
            backlights[monitor] = isBack && light.isUnrestored && light.writesUnderWay == 0 ? nil : light
        }
    }

    // MARK: DDC/CI

    private static let ddcVCPLuminance: UInt8 = 0x10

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
}
