import CoreGraphics
@testable import Ember
import XCTest

final class PhotonKernelContractTests: XCTestCase {
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 0)!; return c }

    private func inputs(hour: Int, minute: Int = 0, _ edit: (inout PhotonKernelInputs) -> Void = { _ in }) -> PhotonKernelInputs {
        let now = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: hour, minute: minute))!
        var i = PhotonKernelInputs(
            now: now, calendar: utc, enabled: true, isPaused: false, peekingTrueColor: false, darkroomEnabled: false, bradfordEnabled: true,
            hardwareDimmingEnabled: true, thermostatEnabled: false, ambientFusionEnabled: true, dawnBoostEnabled: true, perDisplayBypassEnabled: true,
            colorAppActive: false, colorBypassDisplayID: nil, wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil,
            strength: .standard, nightNowActive: false, contextOverride: .none, manualKelvinOffset: 0, manualDimOffset: 0,
            roomSample: AmbientSpectralSample.from(lux: 12, cctKelvin: 2700), twin: .entrained(at: now, calendar: utc), edrHeadroom: 2.5,
            displays: [1, 2, 3].map { PhotonDisplayInput(id: $0, primaries: $0 == 2 ? .sRGB : .displayP3, override: DisplayProfileOverride(), estimatedMaxNits: 400, screenSample: nil) }
        )
        edit(&i)
        return i
    }

    // MARK: Surround and lamps

    func testPeekingKeepsTheSurroundAndLampsWarm() {
        let steady = PhotonKernel.evaluate(inputs(hour: 22, minute: 30))
        let peek = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) { $0.peekingTrueColor = true })
        XCTAssertEqual(steady.surroundTarget, steady.baseTarget)
        XCTAssertEqual(peek.baseTarget, .neutral)
        XCTAssertTrue(peek.displayPlans.values.allSatisfy { $0.target == .neutral && $0.light == LightGains(r: 1, g: 1, b: 1) && !$0.isBypassed })
        XCTAssertEqual(peek.surroundTarget, steady.baseTarget)
        XCTAssertLessThan(peek.surroundTarget.kelvin, 2000)
        XCTAssertEqual(peek.roomCommand, steady.roomCommand)
        XCTAssertEqual(peek.roomCommand.kelvin, peek.surroundTarget.kelvin)
    }

    func testAMovieOrACallCoolsTheScreenButNotTheRoom() {
        let steady = PhotonKernel.evaluate(inputs(hour: 22, minute: 30))
        for (context, kelvin) in [(ContextOverride.cinema(appName: "IINA"), 5200.0), (.cameraSafe, 4200)] {
            let plan = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) { $0.contextOverride = context })
            XCTAssertEqual(plan.baseTarget.kelvin, kelvin); XCTAssertEqual(plan.surroundTarget, plan.baseTarget)
            XCTAssertEqual(plan.roomCommand, steady.roomCommand)
        }
    }

    func testColorAppLeavesTheSurroundAlone() {
        let plan = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) { $0.colorAppActive = true; $0.perDisplayBypassEnabled = false })
        XCTAssertTrue(plan.displayPlans.values.allSatisfy { $0.isBypassed && $0.target == .neutral })
        XCTAssertLessThan(plan.surroundTarget.kelvin, 2000)
    }

    func testPausedAndOffAreNeutralEverywhere() {
        for edit in [{ $0.isPaused = true }, { $0.enabled = false }] as [(inout PhotonKernelInputs) -> Void] {
            let plan = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) { edit(&$0); $0.darkroomEnabled = true; $0.manualKelvinOffset = -400 })
            XCTAssertEqual(plan.baseTarget, .neutral); XCTAssertEqual(plan.surroundTarget, .neutral); XCTAssertEqual(plan.dawnBoostIntensity, 0)
            XCTAssertEqual(plan.roomCommand, RoomLightCommand(kelvin: 6500, dim: 1, phase: .evening, darkroom: false))
            for d in plan.displayPlans.values {
                XCTAssertEqual(d.target, .neutral)
                XCTAssertEqual(d.metamericMatrix, ColorScience.Matrix3x3(m00: 1, m01: 0, m02: 0, m10: 0, m11: 1, m12: 0, m20: 0, m21: 0, m22: 1))
            }
        }
    }

    // MARK: Bypass

    func testBypassRule() {
        func bypassed(_ edit: @escaping (inout PhotonKernelInputs) -> Void) -> Set<CGDirectDisplayID> {
            Set(PhotonKernel.evaluate(inputs(hour: 22) { $0.colorAppActive = true; edit(&$0) }).displayPlans.values.filter(\.isBypassed).map(\.displayID))
        }
        XCTAssertEqual(bypassed { $0.colorBypassDisplayIDs = [1, 3] }, [1, 3])
        XCTAssertEqual(bypassed { $0.colorBypassDisplayIDs = [2]; $0.colorBypassDisplayID = 1 }, [2], "the set wins")
        XCTAssertEqual(bypassed { $0.colorBypassDisplayID = 1 }, [1], "old callers")
        XCTAssertEqual(bypassed { _ in }, [1, 2, 3], "no known host")
        XCTAssertEqual(bypassed { $0.colorBypassDisplayIDs = [1]; $0.perDisplayBypassEnabled = false }, [1, 2, 3])
        XCTAssertEqual(bypassed { $0.colorAppActive = false; $0.colorBypassDisplayIDs = [1] }, [])
        XCTAssertEqual(bypassed { $0.colorAppActive = false; $0.displays[1].override.pinnedTrueColor = true }, [2])
    }

    // MARK: m-EDI

    func testEveryDisplayIsCountedWithoutAThermostat() {
        let shaded = PhotonKernel.evaluate(inputs(hour: 22, minute: 30))
        for d in shaded.displayPlans.values { XCTAssertGreaterThan(d.estimatedScreenMEDI, 0.5) }
        // A quarter-white desktop on a 400 nit panel: 400 cd/m² · 0.32 sr · 0.25.
        for edit in [{ $0.peekingTrueColor = true }, { $0.isPaused = true }, { $0.enabled = false }, { $0.colorAppActive = true }] as [(inout PhotonKernelInputs) -> Void] {
            let plan = PhotonKernel.evaluate(inputs(hour: 22, minute: 30, edit))
            for d in plan.displayPlans.values { XCTAssertEqual(d.estimatedScreenMEDI, 32, accuracy: 1e-9) }
            XCTAssertEqual(plan.estimatedTotalMEDI, 32 + AmbientSpectralSample.from(lux: 12, cctKelvin: 2700).melanopicEDI, accuracy: 1e-9)
        }
        // A guess about the content never steers the screen.
        let on = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) { $0.thermostatEnabled = true })
        XCTAssertEqual(on.displayPlans[1]?.target, shaded.displayPlans[1]?.target)
        XCTAssertEqual(on.displayPlans[1]?.glareClamped, false)
    }

    /// The estimate is the color on screen times the dim, whichever color math put it there. With Bradford off it used to take
    /// encoded gains for light and read twice too high.
    func testEstimatesAgreeWithTheLightInBothColorModes() {
        for bradford in [true, false] { for darkroom in [true, false] { for hour in [20, 21, 23] {
            let plan = PhotonKernel.evaluate(inputs(hour: hour, minute: 40) { $0.bradfordEnabled = bradford; $0.darkroomEnabled = darkroom })
            for d in plan.displayPlans.values {
                let p: DisplayPrimaries = d.displayID == 2 ? .sRGB : .displayP3
                let color = ColorScience.lightGains(kelvin: d.target.kelvin, dim: 1, darkroom: darkroom, primaries: p, useBradford: bradford)
                XCTAssertEqual(d.estimatedScreenMEDI, 32 * SpectralScience.weights(for: p).melanopic.dot(color) * d.target.dim, accuracy: 1e-9)
            }
        } } }
        // And the thermostat judges the colors that are on screen: legacy gains are redder, so a white page needs less.
        func dim(_ bradford: Bool) -> Double { PhotonKernel.evaluate(inputs(hour: 23, minute: 30) { $0.bradfordEnabled = bradford; $0.thermostatEnabled = true; $0.roomSample = nil; $0.displays = [PhotonDisplayInput(id: 1, primaries: .displayP3, override: DisplayProfileOverride(), estimatedMaxNits: 300, screenSample: .whiteDocument)] }).displayPlans[1]!.target.dim }
        XCTAssertGreaterThan(dim(false), dim(true))
    }

    // MARK: Darkroom

    func testDarkroomSurvivesEveryOffset() {
        let plan = PhotonKernel.evaluate(inputs(hour: 22, minute: 30) {
            $0.darkroomEnabled = true; $0.manualKelvinOffset = -200; $0.manualDimOffset = 0.1; $0.thermostatEnabled = true
            $0.displays[0].override.kelvinOffset = 300; $0.displays[0].override.dimOffset = -0.05
            $0.displays[0].screenSample = .whiteDocument
            $0.displays[2].override.pinnedTrueColor = true
        })
        XCTAssertEqual(plan.baseTarget.darkroomMix, 1); XCTAssertEqual(plan.surroundTarget.darkroomMix, 1); XCTAssertTrue(plan.roomCommand.darkroom)
        XCTAssertEqual(plan.displayPlans[1]?.target.darkroomMix, 1); XCTAssertEqual(plan.displayPlans[1]?.light.g, 0); XCTAssertEqual(plan.displayPlans[1]?.light.b, 0)
        XCTAssertEqual(plan.displayPlans[1]?.metamericMatrix.m11, 0); XCTAssertEqual(plan.displayPlans[1]?.glareClamped, false)
        XCTAssertLessThan(plan.displayPlans[1]!.estimatedScreenMEDI, 1)
        // Pinned to true color: neither red nor a red matrix.
        XCTAssertEqual(plan.displayPlans[3]?.target, .neutral); XCTAssertEqual(plan.displayPlans[3]?.metamericMatrix.m11, 1)
        // By day too, and the lamps stay red through a peek.
        // By day there is no tint to turn red. A display with a warmer offset of its own has one.
        let day = PhotonKernel.evaluate(inputs(hour: 12) { $0.darkroomEnabled = true; $0.displays[1].override.kelvinOffset = -800 })
        XCTAssertEqual(day.baseTarget, .neutral); XCTAssertEqual(day.surroundTarget, .neutral); XCTAssertEqual(day.displayPlans[1]?.target, .neutral); XCTAssertEqual(day.displayPlans[2]?.target.darkroomMix, 1)
        XCTAssertEqual(PhotonKernel.evaluate(inputs(hour: 9) { $0.darkroomEnabled = true; $0.roomSample = nil }).dawnBoostIntensity, 0)
        XCTAssertTrue(PhotonKernel.evaluate(inputs(hour: 22) { $0.darkroomEnabled = true; $0.peekingTrueColor = true }).roomCommand.darkroom)
    }

    func testDawnBoostNeverPaintsOverAColorApp() {
        func boost(_ edit: @escaping (inout PhotonKernelInputs) -> Void) -> Double { PhotonKernel.evaluate(inputs(hour: 7, minute: 10) { $0.roomSample = .from(lux: 5); edit(&$0) }).dawnBoostIntensity }
        XCTAssertGreaterThan(boost { _ in }, 0.3)
        XCTAssertEqual(boost { $0.colorAppActive = true; $0.colorBypassDisplayIDs = [1] }, 0)
        XCTAssertEqual(boost { $0.peekingTrueColor = true }, 0); XCTAssertEqual(boost { $0.darkroomEnabled = true }, 0)
    }

    // MARK: Thermostat

    /// For any content, panel, room and schedule point: the clamp ends under its budget or at its floor, relief stays under
    /// the ceiling, and neither ever pushes the screen the wrong way.
    func testThermostatInvariants() {
        var clamps = 0, reliefs = 0
        let hdr = DisplayPrimaries(red: .init(x: 0.708, y: 0.292), green: .init(x: 0.170, y: 0.797), blue: .init(x: 0.131, y: 0.046), whitePoint: .init(x: 0.3127, y: 0.3290))
        for _ in 0 ..< 60_000 {
            let base = DisplayEngine.Target(kelvin: .random(in: 1200 ... 6500), dim: .random(in: 0.1 ... 1))
            let phase: Phase = Bool.random() ? .evening : .night, strength = NightStrength.allCases.randomElement()!
            let dark = Bool.random()
            func channel() -> Double { .random(in: 0 ... 9) < 1 ? 0 : .random(in: 0 ... (dark ? 0.15 : 1)) }
            let sample = ScreenLuminanceSample(meanLinearR: channel(), meanLinearG: channel(), meanLinearB: channel(), brightPixelFraction: .random(in: 0 ... (dark ? 0.3 : 1)), glareScore: 0.5)
            let room = AmbientSpectralSample.from(lux: .random(in: 0 ... 400), cctKelvin: 2700)
            let r = MelanopicThermostat.regulate(baseTarget: base, phase: phase, strength: strength, screenSample: sample, primaries: [.displayP3, .sRGB, hdr].randomElement()!, displayNits: .random(in: 40 ... 1600), roomSample: room)
            XCTAssertFalse(r.darkContentReliefActive && r.glareClampActive)
            XCTAssertEqual(r.estimatedTotalMEDI, r.estimatedScreenMEDI + room.melanopicEDI, accuracy: 1e-9)
            if r.darkContentReliefActive {
                reliefs += 1
                XCTAssertGreaterThanOrEqual(r.target.kelvin, base.kelvin - 1e-6); XCTAssertGreaterThanOrEqual(r.target.dim, base.dim - 1e-12)
                XCTAssertLessThanOrEqual(r.estimatedScreenMEDI, r.ceilingMEDI * 0.9 + 1e-9)
            } else if r.glareClampActive {
                clamps += 1
                XCTAssertLessThanOrEqual(r.target.kelvin, base.kelvin + 1e-6); XCTAssertLessThanOrEqual(r.target.dim, base.dim + 1e-12)
                let budget = sample.brightPixelFraction > 0.5 ? max(1, r.ceilingMEDI - room.melanopicEDI * 0.75) : r.ceilingMEDI
                let atFloor = r.target.dim <= max(0.22, base.dim * 0.42) + 1e-9
                XCTAssertTrue(r.estimatedScreenMEDI <= budget + 1e-9 || atFloor)
                XCTAssertTrue(atFloor || r.estimatedScreenMEDI >= budget * 0.98, "dimmed more than it had to: \(r.estimatedScreenMEDI) of \(budget)")
            } else { XCTAssertEqual(r.target, base) }
        }
        XCTAssertGreaterThan(clamps, 5000); XCTAssertGreaterThan(reliefs, 3000)
    }

    /// The first minutes of evening are still 6500 K. Relief used to pull a dark screen down to 4800 K there.
    func testReliefNeverWarmsAnEarlyEvening() {
        let base = DisplayEngine.Target(kelvin: 6300, dim: 0.99)
        let r = MelanopicThermostat.regulate(baseTarget: base, phase: .evening, strength: .standard, screenSample: .darkIDE, primaries: .displayP3, displayNits: 300, roomSample: nil)
        XCTAssertEqual(r.target, base)
    }

    func testThroughput() {
        let i = inputs(hour: 22, minute: 30) {
            $0.thermostatEnabled = true
            $0.displays = [PhotonDisplayInput(id: 1, primaries: .displayP3, override: DisplayProfileOverride(), estimatedMaxNits: 400, screenSample: .whiteDocument),
                           PhotonDisplayInput(id: 2, primaries: .sRGB, override: DisplayProfileOverride(), estimatedMaxNits: 350, screenSample: .darkIDE)]
        }
        var runs: [Double] = []
        for _ in 0 ..< 9 {
            let t = DispatchTime.now().uptimeNanoseconds
            for _ in 0 ..< 1000 { _ = PhotonKernel.evaluate(i) }
            runs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        runs.sort()
        print("EMBER_KERNEL 1000 two-display evaluations ms: median \(runs[4]) best \(runs[0])")
        XCTAssertLessThan(runs[4], 20)
    }
}

final class ThermostatHysteresisTests: XCTestCase {
    private let open = DisplayEngine.Target(kelvin: 3200, dim: 0.8), shut = DisplayEngine.Target(kelvin: 1700, dim: 0.3)
    private func travelled(_ t: DisplayEngine.Target, from a: DisplayEngine.Target, to b: DisplayEngine.Target) -> Double { (t.dim - a.dim) / (b.dim - a.dim) }

    func testAttackIsFastAndReleaseIsSlow() {
        var h = ThermostatHysteresis(shown: open)
        XCTAssertEqual(travelled(h.step(toward: shut, elapsed: 0.35), from: open, to: shut), 0.95, accuracy: 0.005)
        for _ in 0 ..< 60 { h.step(toward: shut, elapsed: 1.0 / 60) }
        XCTAssertEqual(h.shown, shut); XCTAssertTrue(h.isSettled)

        XCTAssertEqual(h.step(toward: open, elapsed: 0.79), shut, "waits first"); XCTAssertFalse(h.isSettled)
        XCTAssertEqual(travelled(h.step(toward: open, elapsed: 3.0 - 0.79), from: shut, to: open), 0.95, accuracy: 0.005)
        for _ in 0 ..< 600 { h.step(toward: open, elapsed: 1.0 / 60) }
        XCTAssertEqual(h.shown, open); XCTAssertTrue(h.isSettled)
    }

    func testFrameRateDoesNotMatter() {
        for target in [shut, open] {
            let from = target == shut ? open : shut
            var coarse = ThermostatHysteresis(shown: from), fine = coarse
            coarse.step(toward: target, elapsed: 0.9)
            for _ in 0 ..< 900 { fine.step(toward: target, elapsed: 0.001) }
            XCTAssertLessThan(coarse.shown.distance(to: fine.shown), 1.01)
        }
    }

    func testNoiseInsideTheDeadbandMovesNothing() {
        var h = ThermostatHysteresis(shown: shut)
        for i in 0 ..< 1000 {
            let noisy = DisplayEngine.Target(kelvin: 1700 + (i % 2 == 0 ? 6 : -6), dim: 0.3 + .random(in: -0.006 ... 0.006))
            XCTAssertEqual(h.step(toward: noisy, elapsed: 0.1), shut)
        }
        XCTAssertTrue(h.isSettled)
        // A slow drift isn't noise: it is followed, never more than the deadband behind.
        var dim = 0.3
        for _ in 0 ..< 400 { dim += 0.001; let t = DisplayEngine.Target(kelvin: 1700, dim: dim); h.step(toward: t, elapsed: 4); XCTAssertLessThan(h.shown.distance(to: t), ThermostatHysteresis.deadband) }
    }

    func testFlickerNeverPumpsTheScreen() {
        var h = ThermostatHysteresis(shown: shut), highest = 0.0
        for i in 0 ..< 3000 { h.step(toward: (i / 30) % 2 == 0 ? open : shut, elapsed: 1.0 / 60); highest = max(highest, h.shown.dim) } // half a second each way
        XCTAssertEqual(highest, shut.dim, accuracy: 1e-9)
        // Two seconds of dark are long enough to open partway, and white still brings it straight back.
        for _ in 0 ..< 120 { h.step(toward: open, elapsed: 1.0 / 60) }
        XCTAssertGreaterThan(h.shown.dim, 0.5)
        for _ in 0 ..< 21 { h.step(toward: shut, elapsed: 1.0 / 60) }
        XCTAssertLessThan(h.shown.dim, 0.33)
    }

    /// Real pages are never exactly the white the screen is clamped for. The wait used to run while one was showing, and the
    /// next dark half second opened the screen halfway.
    func testNearlyWhitePagesDontUseUpTheWait() {
        for less in [1.5, 2, 5, 8, 20] { // how much less protection the white page asks for, in distance units
            let page = DisplayEngine.Target(kelvin: 1700, dim: 0.3 + less / 400)
            var h = ThermostatHysteresis(shown: shut), highest = 0.0
            for i in 0 ..< 3000 { h.step(toward: (i / 30) % 2 == 0 ? open : page, elapsed: 1.0 / 60); highest = max(highest, h.shown.dim) }
            XCTAssertLessThan(highest, page.dim + 0.005, "\(less) units")
        }
        var once = ThermostatHysteresis(shown: shut)
        once.step(toward: open, elapsed: 2.0 / 3)
        XCTAssertEqual(once.shown, shut, "one dark sample is not a dark screen")
    }

    /// A fade or a slow scroll opens the target a little with every sample. Each of those used to start the wait over, so the
    /// screen stood still for seconds or went up in jerks.
    func testAGradualOpeningIsOneMove() throws {
        for seconds in [3.0, 5, 10, 20, 40] {
            var h = ThermostatHysteresis(shown: shut), target = shut, t = 0.0, sample = 0.0, still = 0.0, first: Double?
            while t < seconds + 7 {
                if t >= sample { target = .blend(shut, open, min(1, t / seconds)); h.step(toward: target, elapsed: 0); sample += 2.0 / 3 }
                let before = h.shown
                h.step(toward: target, elapsed: 1.0 / 60); t += 1.0 / 60
                if h.shown != before { first = first ?? t } else if first != nil, !h.isSettled { still += 1.0 / 60 }
            }
            XCTAssertLessThan(try XCTUnwrap(first), 1.6, "\(seconds) s"); XCTAssertLessThan(still, 0.05, "\(seconds) s"); XCTAssertEqual(h.shown, open)
        }
    }

    /// The rule itself, over random histories: opening never goes past anything asked for in the last 0.8 s.
    func testNeverOpensPastTheLastWait() {
        func protection(_ t: DisplayEngine.Target) -> Double { 1_000_000 / t.kelvin - 400 * t.dim }
        for _ in 0 ..< 300 {
            var h = ThermostatHysteresis(shown: shut), recent = [(shut, 0.0)], t = 0.0 // each target and when it was last in force
            for _ in 0 ..< 40 {
                let target = DisplayEngine.Target(kelvin: .random(in: 1400 ... 6500), dim: .random(in: 0.2 ... 1))
                for _ in 0 ..< Int.random(in: 1 ... 90) {
                    t += 1.0 / 60
                    if recent.last!.0 == target { recent[recent.count - 1].1 = t } else { recent.append((target, t)) }
                    let before = protection(h.shown), after = protection(h.step(toward: target, elapsed: 1.0 / 60))
                    recent.removeAll { $0.1 < t - ThermostatHysteresis.releaseWait + 0.03 }
                    if after < before { XCTAssertGreaterThan(after, recent.map { protection($0.0) }.max()! - 1.01) }
                }
            }
        }
    }

    /// Through the morning ramp the target creeps up to neutral. The deadband used to stop a few units short of it, and a tint
    /// stayed up all day.
    func testTheMorningEndsOnNeutral() {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        for strength in NightStrength.allCases { for minute in stride(from: 0, to: 60, by: 7) {
            let wake = ClockTime(hour: 6, minute: minute), bed = ClockTime(hour: 22, minute: minute)
            var t = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 5))!
            var h: ThermostatHysteresis?
            while t < utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14))! {
                let state = Schedule.state(now: t, calendar: utc, wake: wake, bed: bed, sunrise: nil, sunset: nil, strength: strength)
                let target = DisplayEngine.Target(state)
                if h == nil { h = ThermostatHysteresis(shown: target) }
                h?.step(toward: target, elapsed: 0)
                for _ in 0 ..< 240 where h?.isSettled == false { h?.step(toward: target, elapsed: 1.0 / 60) }
                t = min(Schedule.nextUpdate(after: t, plan: state.plan, active: true, pausedUntil: nil, calendar: utc)!, utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 14))!)
            }
            XCTAssertEqual(h?.shown, .neutral)
        } }
    }

    /// Any history of targets: once it stops changing, the screen gets there.
    func testEveryHistoryArrives() {
        for _ in 0 ..< 500 {
            var h = ThermostatHysteresis(shown: shut), target = open
            for _ in 0 ..< 40 { target = DisplayEngine.Target(kelvin: .random(in: 1400 ... 6500), dim: .random(in: 0.2 ... 1)); for _ in 0 ..< Int.random(in: 1 ... 90) { h.step(toward: target, elapsed: 1.0 / 60) } }
            for _ in 0 ..< 1200 { h.step(toward: target, elapsed: 1.0 / 60) }
            XCTAssertTrue(h.isSettled); XCTAssertLessThan(h.shown.distance(to: target), ThermostatHysteresis.deadband)
        }
    }

    func testBadTimesAreHarmless() {
        var h = ThermostatHysteresis(shown: open)
        for t in [-1, .nan, 0] as [Double] { XCTAssertEqual(h.step(toward: shut, elapsed: t), open) }
        XCTAssertEqual(h.step(toward: shut, elapsed: .infinity), shut)
        XCTAssertEqual(h.step(toward: open, elapsed: .infinity), open)
    }
}
