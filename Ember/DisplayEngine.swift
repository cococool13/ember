import AppKit
import CoreGraphics
import QuartzCore

enum DisplayEngine {
    struct Target: Equatable, Sendable {
        var kelvin: Double
        var dim: Double
        /// Continuous darkroom blend in `0...1` (0 = normal spectrum, 1 = pure-red darkroom)
        /// so toggling Darkroom fades green & blue smoothly at 120 Hz instead of snapping.
        var darkroomMix: Double = 0.0

        static let neutral = Target(kelvin: Schedule.dayKelvin, dim: Schedule.dayDim, darkroomMix: 0.0)

        init(kelvin: Double, dim: Double, darkroomMix: Double = 0.0) {
            self.kelvin = kelvin
            self.dim = dim
            self.darkroomMix = min(1.0, max(0.0, darkroomMix))
        }

        init(_ state: LightState, darkroomMix: Double = 0.0) {
            self.init(kelvin: state.kelvin, dim: state.dim, darkroomMix: darkroomMix)
        }

        /// Perceptual distance: mired difference + dim difference + darkroom mix difference.
        func distance(to other: Target) -> Double {
            abs(1_000_000 / kelvin - 1_000_000 / other.kelvin)
                + abs(dim - other.dim) * 400
                + abs(darkroomMix - other.darkroomMix) * 400
        }

        static func blend(_ a: Target, _ b: Target, _ t: Double) -> Target {
            let clamped = min(1, max(0, t))
            return Target(
                kelvin: Schedule.blendKelvin(a.kelvin, b.kelvin, clamped),
                dim: Schedule.lerp(a.dim, b.dim, clamped),
                darkroomMix: Schedule.lerp(a.darkroomMix, b.darkroomMix, clamped)
            )
        }
    }

    /// Context-aware transition cadence: snappy for Peek & Thermostat glare clamps,
    /// luxurious for scheduled/mode switches, brisk for quit.
    enum TransitionStyle: Sendable {
        case standard    // 1.8s: schedule, pause/resume, enable/disable
        case modeSwitch  // 0.75s: Darkroom, Night Now, Camera-safe, Cinema, Color app bypass
        case thermostat  // 0.45s: Closed-loop m-EDI glare clamp / dark-IDE relief
        case peek        // 0.26s: Hold-to-peek true color
        case quit        // 0.60s: App termination

        var duration: TimeInterval {
            switch self {
            case .standard: return 1.8
            case .modeSwitch: return 0.75
            case .thermostat: return 0.45
            case .peek: return 0.26
            case .quit: return 0.6
            }
        }
    }

    static func apply(_ state: LightState) {
        apply(Target(state))
    }

    /// Daylight. Channel gains are relative to 6500K, so this is an identity tint.
    static func isNeutral(_ target: Target) -> Bool {
        let slack = 0.004
        guard target.darkroomMix < slack else { return false }
        let gains = Temperature.gains(kelvin: target.kelvin)
        let blue = gains.b * melanopicBlueCut(kelvin: target.kelvin)
        return abs(target.dim - 1) < slack
            && abs(gains.r - 1) < slack
            && abs(gains.g - 1) < slack
            && abs(blue - 1) < slack
    }

    enum WritePath: String, Equatable, Sendable {
        case none
        case formulaFastPath
        case gammaTable
    }

    struct RenderOptions: Equatable, Sendable {
        var darkroom = false
        var useBradford = true
        var useHardwareDimming = true
        var useFormulaFastPath = true
        var perDisplayTargets: [CGDirectDisplayID: Target] = [:]
        var displayPrimaries: [CGDirectDisplayID: DisplayPrimaries] = [:]
        var useLUTGammaCorrection = true
    }

    static func configure(_ options: RenderOptions) {
        lock.lock()
        renderOptions = options
        lock.unlock()
    }

    /// Current Candle Breath software-dim multiplier in `[0.0, 1.0]` (`1.0` = inactive).
    static var currentBreathMultiplier: Double {
        lock.lock()
        let value = breathMultiplier
        lock.unlock()
        return value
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

    /// Sets the lock-guarded Candle Breath software-dim multiplier (`0.0...1.0`).
    /// Applied strictly AFTER the hardware dimming split so physical backlights stay
    /// untouched during bedtime breath modulation. Outside tests, schedules a coalesced
    /// LUT refresh so standalone breath updates (including daytime "Preview breath") take
    /// effect immediately.
    static func setBreath(_ multiplier: Double) {
        let clamped = multiplier.isFinite ? min(1.0, max(0.0, multiplier)) : 1.0
        lock.lock()
        let changed = abs(breathMultiplier - clamped) >= 0.0005
        breathMultiplier = clamped
        guard changed, !Self.isRunningTests else {
            lock.unlock()
            return
        }
        pending.refreshBreath = true
        let start = !pending.draining
        pending.draining = true
        lock.unlock()
        if start {
            queue.async {
                DisplayEngine.drain()
            }
        }
    }

    /// Computes gamma-encoded LUT gains (`pow(bradfordLinear, 1/2.2) * dim`) when Bradford
    /// adaptation and LUT gamma correction are enabled, so hardware transfer tables produce
    /// true Bradford chromaticities without over-darkening. Falls back cleanly to
    /// `ColorScience.channelGains(...)` when disabled.
    /// Note: Once Worktree A's `ColorScience.lutGains(...)` merges, this helper can delegate directly.
    static func lutAdjustedGains(
        kelvin: Double,
        dim: Double,
        darkroom: Bool,
        darkroomMix: Double = 0.0,
        primaries: DisplayPrimaries,
        useBradford: Bool,
        useLUTGammaCorrection: Bool = true
    ) -> RGBGains {
        guard useLUTGammaCorrection else {
            return ColorScience.channelGains(
                kelvin: kelvin,
                dim: dim,
                darkroom: darkroom,
                darkroomMix: darkroomMix,
                primaries: primaries,
                useBradford: useBradford
            )
        }
        return ColorScience.lutGains(
            kelvin: kelvin,
            dim: dim,
            darkroom: darkroom,
            darkroomMix: darkroomMix,
            primaries: primaries,
            useBradford: useBradford
        )
    }

    /// Show `target` (and optional per-display interpolated targets) on every display.
    /// Returns at once: the hardware write runs on `queue` with zero-allocation coalescing.
    static func apply(_ target: Target, perDisplay: [CGDirectDisplayID: Target]? = nil) {
        submit {
            $0.target = target
            $0.perDisplayTargets = perDisplay
            $0.refreshBreath = false
        }
    }

    /// Invalidates cached display list & hardware-control capabilities (call on display reconfiguration).
    static func invalidateDisplayCache() {
        submit { $0.invalidateCache = true }
    }

    /// Hand the display back to its ColorSync profile. Never dropped by
    /// coalescing: it runs before any target requested after it.
    static func restore() {
        lock.lock()
        breathMultiplier = 1.0
        pending.restore = true
        pending.target = nil
        pending.perDisplayTargets = nil
        pending.refreshBreath = false
        let start = !pending.draining
        pending.draining = true
        lock.unlock()
        if start {
            queue.async {
                DisplayEngine.drain()
            }
        }
    }

    /// Wait until every requested write has reached the displays (quit, tests).
    static func flush() {
        queue.sync {}
    }

    private struct Pending {
        var restore = false
        var invalidateCache = false
        var refreshBreath = false
        var target: Target?
        var perDisplayTargets: [CGDirectDisplayID: Target]?
        var draining = false
    }

    private static let queue = DispatchQueue(label: "com.cohen.ember.gamma", qos: .userInteractive)
    private static let lock = NSLock()
    /// Guarded by `lock`.
    private static var pending = Pending()
    private static var renderOptions = RenderOptions()
    private static var breathMultiplier: Double = 1.0

    private static func currentOptions() -> RenderOptions {
        lock.lock()
        let opts = renderOptions
        lock.unlock()
        return opts
    }

    private static func submit(_ change: (inout Pending) -> Void) {
        lock.lock()
        change(&pending)
        let start = !pending.draining
        pending.draining = true
        lock.unlock()
        if start {
            queue.async {
                DisplayEngine.drain()
            }
        }
    }

    private static func drain() {
        while true {
            lock.lock()
            let work = pending
            let hasWork = work.restore || work.invalidateCache || work.target != nil || work.refreshBreath
            pending = Pending(draining: hasWork)
            lock.unlock()
            guard hasWork else { return }
            if work.invalidateCache {
                cachedDisplays = nil
                cachedHardwareSupport.removeAll()
                baselines.removeAll()
                HardwareBrightnessController.shared.invalidateAllCaches()
            }
            if work.restore {
                writeRestore()
            }
            if let target = work.target {
                lastWrittenTarget = target
                lastWrittenPerDisplay = work.perDisplayTargets
                write(target, framePerDisplay: work.perDisplayTargets)
            } else if work.refreshBreath {
                write(lastWrittenTarget ?? .neutral, framePerDisplay: lastWrittenPerDisplay)
            }
        }
    }

    // Everything below runs on `queue` only.

    private static var cachedDisplays: [CGDirectDisplayID]?
    private static var cachedHardwareSupport: [CGDirectDisplayID: Bool] = [:]
    private static var lastWrittenTarget: Target?
    private static var lastWrittenPerDisplay: [CGDirectDisplayID: Target]?

    private static func activeDisplays() -> [CGDirectDisplayID] {
        if let cached = cachedDisplays, !cached.isEmpty {
            return cached
        }
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        let list = Array(displays.prefix(Int(count)))
        cachedDisplays = list
        return list
    }

    private static func supportsHardwareDimming(for displayID: CGDirectDisplayID) -> Bool {
        if let cached = cachedHardwareSupport[displayID] {
            return cached
        }
        let supported = HardwareBrightnessController.shared.supportsHardwareControl(for: displayID)
        cachedHardwareSupport[displayID] = supported
        return supported
    }

    private static func write(_ target: Target, framePerDisplay: [CGDirectDisplayID: Target]?) {
        let options = currentOptions()
        let breath = currentBreathMultiplier
        let breathNeutral = abs(breath - 1.0) < 0.001
        let perDisplay = framePerDisplay ?? options.perDisplayTargets
        let hasPerDisplayOverrides = !perDisplay.isEmpty
        if !options.darkroom, target.darkroomMix < 0.004, !hasPerDisplayOverrides, breathNeutral, isNeutral(target) {
            // Writing an identity table would still replace the display profile.
            if !usingSystemProfile {
                writeRestore()
            }
            return
        }
        let displays = activeDisplays()
        guard !displays.isEmpty else { return }
        var wrote = false
        var anyNonNeutral = false
        for displayID in displays {
            let displayTarget = perDisplay[displayID] ?? target
            let effectiveDarkroomMix = options.darkroom ? 1.0 : displayTarget.darkroomMix
            if effectiveDarkroomMix < 0.004, breathNeutral, isNeutral(displayTarget) {
                HardwareBrightnessController.shared.restore(displayID: displayID)
                let base = baseline(for: displayID)
                if options.useFormulaFastPath, base.isLinearIdentity {
                    _ = CGSetDisplayTransferByFormula(displayID, 0, 1, 1, 0, 1, 1, 0, 1, 1)
                } else {
                    _ = CGSetDisplayTransferByTable(displayID, UInt32(base.red.count), base.red, base.green, base.blue)
                }
                continue
            }
            anyNonNeutral = true
            let baseSoftwareDim: Double
            if options.useHardwareDimming, supportsHardwareDimming(for: displayID) {
                baseSoftwareDim = HardwareBrightnessController.shared.applyDim(displayTarget.dim, for: displayID)
            } else {
                baseSoftwareDim = displayTarget.dim
            }
            let softwareDim = min(1.0, max(0.0, baseSoftwareDim * breath))
            let primaries = options.displayPrimaries[displayID] ?? .sRGB
            let gains = lutAdjustedGains(
                kelvin: displayTarget.kelvin,
                dim: softwareDim,
                darkroom: options.darkroom,
                darkroomMix: effectiveDarkroomMix,
                primaries: primaries,
                useBradford: options.useBradford,
                useLUTGammaCorrection: options.useLUTGammaCorrection
            )
            wrote = apply(
                display: displayID,
                red: gains.r,
                green: gains.g,
                blue: gains.b,
                preferFormula: options.useFormulaFastPath
            ) || wrote
        }
        if !anyNonNeutral {
            if !usingSystemProfile {
                writeRestore()
            }
            return
        }
        usingSystemProfile = false
        guard wrote else { return }
        writes += 1
        if options.darkroom || target.darkroomMix > 0.05 || target.kelvin < Schedule.dayKelvin - 1 {
            // First warm frame on screen, from the schedule, a fade or a scrub.
            DispatchQueue.main.async { Analytics.activatedOnce("first_warmth") }
        }
    }

    /// Tinted frames that reached the displays. Read after `flush()`.
    private(set) static var writes = 0
    /// Duration of the last display hardware write in microseconds.
    private(set) static var lastWriteMicroseconds: Double = 0
    /// Whether the last write used the microsecond formula fast-path or the 1024-entry LUT.
    private(set) static var lastWritePath: WritePath = .none

    private static func writeRestore() {
        HardwareBrightnessController.shared.restoreAllAndWait(timeout: 0.35)
        CGDisplayRestoreColorSyncSettings()
        HardwareBrightnessController.shared.invalidateAllCaches()
        baselines.removeAll()
        cachedDisplays = nil
        cachedHardwareSupport.removeAll()
        lastWrittenTarget = nil
        lastWrittenPerDisplay = nil
        usingSystemProfile = true
        lastWritePath = .none
    }

    /// Heuristic attenuation of the display's blue primary below daylight.
    /// This gain does not measure melanopic exposure; display spectra vary.
    /// No cut at or above daylight, so the day phase stays true color.
    static func melanopicBlueCut(kelvin: Double) -> Double {
        let t = min(1, max(0, (kelvin - 1800) / (Schedule.dayKelvin - 1800)))
        return 0.58 + 0.42 * t
    }

    /// The display profile's gamma, captured before Ember writes. Tints multiply
    /// this table. A flat ramp would throw the calibration away.
    private struct GammaTable {
        var red: [CGGammaValue]
        var green: [CGGammaValue]
        var blue: [CGGammaValue]
        var isLinearIdentity: Bool
    }

    private static var baselines: [CGDirectDisplayID: GammaTable] = [:]
    // Touched only on `queue`. CGSetDisplayTransferByTable consumes these buffers
    // synchronously; one scratch table serves every display and every frame of a fade.
    private static var scratch = GammaTable(red: [], green: [], blue: [], isLinearIdentity: true)
    private static var usingSystemProfile = true

    /// Returns true when a gamma table is linear identity within 1/512 tolerance,
    /// meaning `CGSetDisplayTransferByFormula` is mathematically identical and ~50x faster.
    static func isLinearIdentityTable(_ red: [CGGammaValue], _ green: [CGGammaValue], _ blue: [CGGammaValue]) -> Bool {
        let count = red.count
        guard count >= 2, green.count == count, blue.count == count else { return false }
        let denom = Float(count - 1)
        let tolerance: Float = 0.0025
        for i in 0 ..< count {
            let expected = Float(i) / denom
            if abs(red[i] - expected) > tolerance
                || abs(green[i] - expected) > tolerance
                || abs(blue[i] - expected) > tolerance
            {
                return false
            }
        }
        return true
    }

    /// Multiply a gamma table by one channel gain. Shape stays; only the scale moves.
    static func scaledTable(_ table: [CGGammaValue], by gain: Double) -> [CGGammaValue] {
        var result: [CGGammaValue] = []
        scale(table, by: gain, into: &result)
        return result
    }

    private static func scale(_ table: [CGGammaValue], by gain: Double, into result: inout [CGGammaValue]) {
        if result.count < table.count {
            result = Array(repeating: 0, count: table.count)
        }
        let gain = CGGammaValue(min(1, max(0, gain)))
        for index in table.indices {
            result[index] = min(1, max(0, table[index] * gain))
        }
    }

    private static func apply(
        display: CGDirectDisplayID,
        red: Double,
        green: Double,
        blue: Double,
        preferFormula: Bool = true
    ) -> Bool {
        let start = CFAbsoluteTimeGetCurrent()
        let base = baseline(for: display)
        let r = CGGammaValue(min(1, max(0, red)))
        let g = CGGammaValue(min(1, max(0, green)))
        let b = CGGammaValue(min(1, max(0, blue)))

        if preferFormula, base.isLinearIdentity {
            let err = CGSetDisplayTransferByFormula(
                display,
                0, r, 1,
                0, g, 1,
                0, b, 1
            )
            if err == .success {
                lastWriteMicroseconds = (CFAbsoluteTimeGetCurrent() - start) * 1_000_000
                lastWritePath = .formulaFastPath
                return true
            }
        }

        scale(base.red, by: red, into: &scratch.red)
        scale(base.green, by: green, into: &scratch.green)
        scale(base.blue, by: blue, into: &scratch.blue)
        let ok = CGSetDisplayTransferByTable(display, UInt32(base.red.count), scratch.red, scratch.green, scratch.blue)
            == .success
        lastWriteMicroseconds = (CFAbsoluteTimeGetCurrent() - start) * 1_000_000
        lastWritePath = .gammaTable
        return ok
    }

    private static func baseline(for display: CGDirectDisplayID) -> GammaTable {
        if let saved = baselines[display] {
            return saved
        }
        let table = readTable(display) ?? identityTable(count: 256)
        baselines[display] = table
        return table
    }

    private static func identityTable(count: Int) -> GammaTable {
        let n = max(count, 2)
        let last = Double(n - 1)
        let values = (0 ..< n).map { CGGammaValue(Double($0) / last) }
        return GammaTable(red: values, green: values, blue: values, isLinearIdentity: true)
    }

    private static func readTable(_ display: CGDirectDisplayID) -> GammaTable? {
        let capacity = Int(CGDisplayGammaTableCapacity(display))
        let n = capacity > 1 ? capacity : 256
        var red = [CGGammaValue](repeating: 0, count: n)
        var green = [CGGammaValue](repeating: 0, count: n)
        var blue = [CGGammaValue](repeating: 0, count: n)
        var samples: UInt32 = 0
        let err = red.withUnsafeMutableBufferPointer { redBuf in
            green.withUnsafeMutableBufferPointer { greenBuf in
                blue.withUnsafeMutableBufferPointer { blueBuf in
                    CGGetDisplayTransferByTable(
                        display,
                        UInt32(n),
                        redBuf.baseAddress,
                        greenBuf.baseAddress,
                        blueBuf.baseAddress,
                        &samples
                    )
                }
            }
        }
        guard err == .success, samples > 1 else { return nil }
        let count = Int(samples)
        let r = Array(red.prefix(count))
        let g = Array(green.prefix(count))
        let b = Array(blue.prefix(count))
        return GammaTable(
            red: r,
            green: g,
            blue: b,
            isLinearIdentity: isLinearIdentityTable(r, g, b)
        )
    }
}

/// Eases the display between distant targets instead of snapping. Scheduled
/// ticks move a few kelvin at a time and apply directly; turning Ember on,
/// resuming from a pause, leaving a color app, or waking the screen fade in.
/// Fade frames follow the fastest display's refresh (120 Hz on ProMotion),
/// so the ramp is as smooth as the screen can show.
@MainActor
final class DisplayFader {
    static let fadeSeconds: TimeInterval = 1.8
    /// Quitting should not keep the user waiting; this is still slow enough
    /// that the screen reads as easing out, not snapping.
    static let quitSeconds: TimeInterval = 0.6
    /// Fallback cadence when no screen can drive a display link (headless, lid closed).
    static let fallbackFrameSeconds: TimeInterval = 1.0 / 60.0
    /// Below this the eye reads the change as continuous; above it we fade.
    static let snapThreshold = 12.0

    private(set) var shown: DisplayEngine.Target?
    private(set) var shownPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:]
    private var clock: FrameClock?
    private var destination: DisplayEngine.Target?
    private var destinationPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:]
    private let applyFrame: (DisplayEngine.Target, [CGDirectDisplayID: DisplayEngine.Target]?) -> Void

    init(apply: @escaping (DisplayEngine.Target) -> Void = { DisplayEngine.apply($0) }) {
        self.applyFrame = { target, _ in apply(target) }
    }

    init(applyMultiDisplay: @escaping (DisplayEngine.Target, [CGDirectDisplayID: DisplayEngine.Target]?) -> Void) {
        self.applyFrame = applyMultiDisplay
    }

    /// Quintic C² smootherstep (zero velocity and zero acceleration at t=0 and t=1)
    /// for perceptually invisible, jerk-free 120 Hz optical transitions.
    nonisolated static func smootherstep(_ t: Double) -> Double {
        let x = min(1.0, max(0.0, t))
        return x * x * x * (x * (x * 6.0 - 15.0) + 10.0)
    }

    func show(
        _ target: DisplayEngine.Target,
        perDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:],
        style: DisplayEngine.TransitionStyle = .standard
    ) {
        let target = DisplayEngine.isNeutral(target) ? .neutral : target
        let normalizedPerDisplay = perDisplay.mapValues { DisplayEngine.isNeutral($0) ? .neutral : $0 }
        let currentDest = destination ?? shown ?? .neutral
        let currentPerDisplayDest = destination != nil ? destinationPerDisplay : shownPerDisplay
        guard target != currentDest || normalizedPerDisplay != currentPerDisplayDest else { return }

        guard let from = shown else {
            fade(
                from: .neutral,
                to: target,
                fromPerDisplay: [:],
                toPerDisplay: normalizedPerDisplay,
                seconds: style.duration
            )
            return
        }

        let maxDist = Self.maxDistance(
            from: from,
            to: target,
            fromPerDisplay: shownPerDisplay,
            toPerDisplay: normalizedPerDisplay
        )
        if maxDist < Self.snapThreshold, destination != .neutral {
            snap(target, perDisplay: normalizedPerDisplay)
        } else {
            fade(
                from: from,
                to: target,
                fromPerDisplay: shownPerDisplay,
                toPerDisplay: normalizedPerDisplay,
                seconds: style.duration
            )
        }
    }

    /// Apply `target` now with no fade: scrubbing, or a screen that just woke
    /// in the dark and must not flash daylight white first.
    func snap(_ target: DisplayEngine.Target, perDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:]) {
        cancel()
        applyFrame(target, perDisplay.isEmpty ? nil : perDisplay)
        let allNeutral = DisplayEngine.isNeutral(target) && perDisplay.values.allSatisfy(DisplayEngine.isNeutral)
        shown = allNeutral ? nil : target
        shownPerDisplay = allNeutral ? [:] : perDisplay
    }

    /// Return the display to the system profile. Animated when Ember was
    /// coloring the screen; immediate otherwise.
    func release(animated: Bool, style: DisplayEngine.TransitionStyle = .standard) {
        if animated {
            show(.neutral, perDisplay: [:], style: style)
        } else {
            snap(.neutral, perDisplay: [:])
        }
    }

    /// Fade back to the system profile over `seconds`, then call `done`.
    /// Replaces any fade in progress, including a slower release.
    func release(seconds: TimeInterval, done: @escaping () -> Void) {
        guard let from = shown, from != .neutral || !shownPerDisplay.isEmpty else {
            cancel()
            applyFrame(.neutral, nil)
            shown = nil
            shownPerDisplay = [:]
            done()
            return
        }
        fade(from: from, to: .neutral, fromPerDisplay: shownPerDisplay, toPerDisplay: [:], seconds: seconds, done: done)
    }

    func cancel() {
        clock?.stop()
        clock = nil
        destination = nil
        destinationPerDisplay = [:]
    }

    private static func maxDistance(
        from: DisplayEngine.Target,
        to: DisplayEngine.Target,
        fromPerDisplay: [CGDirectDisplayID: DisplayEngine.Target],
        toPerDisplay: [CGDirectDisplayID: DisplayEngine.Target]
    ) -> Double {
        var best = from.distance(to: to)
        let allIDs = Set(fromPerDisplay.keys).union(toPerDisplay.keys)
        for id in allIDs {
            let a = fromPerDisplay[id] ?? from
            let b = toPerDisplay[id] ?? to
            best = max(best, a.distance(to: b))
        }
        return best
    }

    private func fade(
        from: DisplayEngine.Target,
        to: DisplayEngine.Target,
        fromPerDisplay: [CGDirectDisplayID: DisplayEngine.Target],
        toPerDisplay: [CGDirectDisplayID: DisplayEngine.Target],
        seconds: TimeInterval,
        done: (() -> Void)? = nil
    ) {
        cancel()
        destination = to
        destinationPerDisplay = toPerDisplay
        let start = ProcessInfo.processInfo.systemUptime
        let duration = max(0.016, seconds)
        shown = from
        shownPerDisplay = fromPerDisplay
        let allIDs = Array(Set(fromPerDisplay.keys).union(toPerDisplay.keys))
        var scratchPerDisplay: [CGDirectDisplayID: DisplayEngine.Target] = [:]
        scratchPerDisplay.reserveCapacity(allIDs.count)

        clock = FrameClock { [weak self] in
            guard let self else { return false }
            let rawT = min(1.0, (ProcessInfo.processInfo.systemUptime - start) / duration)
            if rawT >= 1.0 {
                self.snap(to, perDisplay: toPerDisplay)
                done?()
                return false
            }
            let eased = Self.smootherstep(rawT)
            let step = DisplayEngine.Target.blend(from, to, eased)
            if allIDs.isEmpty {
                self.applyFrame(step, nil)
                self.shown = step
                self.shownPerDisplay = [:]
            } else {
                scratchPerDisplay.removeAll(keepingCapacity: true)
                for id in allIDs {
                    let a = fromPerDisplay[id] ?? from
                    let b = toPerDisplay[id] ?? to
                    scratchPerDisplay[id] = DisplayEngine.Target.blend(a, b, eased)
                }
                self.applyFrame(step, scratchPerDisplay)
                self.shown = step
                self.shownPerDisplay = scratchPerDisplay
            }
            return true
        }
    }
}

/// Calls `frame` once per refresh of the fastest connected display until it
/// returns false or `stop()` runs. A CADisplayLink paces with the panel's
/// compositor, so a 120 Hz screen gets 120 gamma steps a second instead of a
/// fixed 30 Hz timer that steps visibly.
///
/// Includes a 16 ms initial step kick and 35 ms startup watchdog that falls back
/// to a 60 Hz Timer if `CADisplayLink` fails to fire under test/virtual-display load,
/// seamlessly yielding back to `CADisplayLink` as soon as a display-link tick arrives.
@MainActor
final class FrameClock: NSObject {
    static let startupKickSeconds: TimeInterval = 0.016
    static let displayLinkWatchdogSeconds: TimeInterval = 0.035

    private var link: CADisplayLink?
    private var timer: Timer?
    private var startupKickTimer: Timer?
    private var watchdogTimer: Timer?
    private var receivedDisplayLinkTick = false
    private var isStopped = false
    private let frame: () -> Bool

    /// `isAsleep` is injectable so tests can simulate displays that are off.
    init(
        frame: @escaping () -> Bool,
        isAsleep: (CGDirectDisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 }
    ) {
        self.frame = frame
        super.init()
        if let screen = Self.drivingScreen(isAsleep: isAsleep) {
            let link = screen.displayLink(target: self, selector: #selector(displayLinkStep))
            let fastest = Float(max(60, screen.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: fastest, preferred: fastest)
            link.add(to: .main, forMode: .common)
            self.link = link
            scheduleDisplayLinkWatchdogs()
        } else {
            startFallbackTimer()
        }
    }

    /// The fastest awake screen. A sleeping display stays in `NSScreen.screens`
    /// but its display link never fires, so a fade paced by it would stall.
    static func drivingScreen(isAsleep: (CGDirectDisplayID) -> Bool) -> NSScreen? {
        NSScreen.screens
            .filter { screen in
                let key = NSDeviceDescriptionKey("NSScreenNumber")
                guard let id = screen.deviceDescription[key] as? CGDirectDisplayID else { return false }
                return !isAsleep(id)
            }
            .max(by: { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
    }

    private func scheduleDisplayLinkWatchdogs() {
        let kick = Timer(timeInterval: Self.startupKickSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleStartupKick() }
        }
        RunLoop.main.add(kick, forMode: .common)
        startupKickTimer = kick

        let watchdog = Timer(timeInterval: Self.displayLinkWatchdogSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWatchdogExpired() }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        watchdogTimer = watchdog
    }

    private func handleStartupKick() {
        startupKickTimer = nil
        guard !isStopped, !receivedDisplayLinkTick else { return }
        step()
    }

    private func handleWatchdogExpired() {
        watchdogTimer = nil
        guard !isStopped, !receivedDisplayLinkTick else { return }
        step()
        if !isStopped, !receivedDisplayLinkTick, timer == nil {
            startFallbackTimer()
        }
    }

    private func startFallbackTimer() {
        guard !isStopped, timer == nil else { return }
        let fallback = Timer(timeInterval: DisplayFader.fallbackFrameSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fallbackStep() }
        }
        RunLoop.main.add(fallback, forMode: .common)
        timer = fallback
    }

    @objc private func displayLinkStep() {
        guard !isStopped else { return }
        if !receivedDisplayLinkTick {
            receivedDisplayLinkTick = true
            startupKickTimer?.invalidate()
            startupKickTimer = nil
            watchdogTimer?.invalidate()
            watchdogTimer = nil
            timer?.invalidate()
            timer = nil
        }
        step()
    }

    private func fallbackStep() {
        guard !isStopped, !receivedDisplayLinkTick else { return }
        step()
    }

    private func step() {
        guard !isStopped else { return }
        if !frame() {
            stop()
        }
    }

    func stop() {
        isStopped = true
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        startupKickTimer?.invalidate()
        startupKickTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }
}

enum Temperature {
    /// Tanner Helland / Planckian approximation, channels in 0...1.
    static func rgb(kelvin: Double) -> (r: Double, g: Double, b: Double) {
        let k = min(max(kelvin, 1000), 40000) / 100
        let r: Double
        let g: Double
        let b: Double
        if k <= 66 {
            r = 1
        } else {
            r = clamp(1.292936186 * pow(k - 60, -0.1332047592))
        }
        if k <= 66 {
            g = clamp(0.390081579 * log(k) - 0.6318414439)
        } else {
            g = clamp(1.129890861 * pow(k - 60, -0.0755148492))
        }
        if k >= 66 {
            b = 1
        } else if k <= 19 {
            b = 0
        } else {
            b = clamp(0.543206789 * log(k - 10) - 1.196254089)
        }
        return (r, g, b)
    }

    /// Channel gains relative to daylight. `Schedule.dayKelvin` is (1, 1, 1),
    /// so the day phase can leave a calibrated display alone.
    static func gains(kelvin: Double) -> (r: Double, g: Double, b: Double) {
        let white = rgb(kelvin: Schedule.dayKelvin)
        let sample = rgb(kelvin: kelvin)
        return (channel(sample.r, over: white.r), channel(sample.g, over: white.g), channel(sample.b, over: white.b))
    }

    private static func channel(_ sample: Double, over white: Double) -> Double {
        guard white > 0.001 else { return 0 }
        return clamp(sample / white)
    }

    private static func clamp(_ x: Double) -> Double {
        min(1, max(0, x))
    }
}
