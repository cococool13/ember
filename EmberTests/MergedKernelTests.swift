import CoreGraphics
@testable import Ember
import XCTest

/// Needs Worktree C's `ContextOverride.app`, so it only compiles after the merge.
final class MergedKernelTests: XCTestCase {
    private func evaluate(_ preset: OpticalAppProfile.Preset, _ edit: (inout PhotonKernelInputs) -> Void = { _ in }) -> PhotonPlan {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 22, minute: 30))!
        var i = PhotonKernelInputs(
            now: now, calendar: utc, enabled: true, isPaused: false, peekingTrueColor: false, darkroomEnabled: false, bradfordEnabled: true,
            hardwareDimmingEnabled: true, thermostatEnabled: true, ambientFusionEnabled: true, dawnBoostEnabled: true, perDisplayBypassEnabled: true,
            colorAppActive: false, colorBypassDisplayID: nil, wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil,
            strength: .standard, nightNowActive: false, contextOverride: .app(OpticalAppProfile(bundleID: "x", appName: "X", look: .preset(preset))),
            manualKelvinOffset: 0, manualDimOffset: 0, roomSample: .from(lux: 12, cctKelvin: 2700), twin: .entrained(at: now, calendar: utc), edrHeadroom: 1,
            displays: [PhotonDisplayInput(id: 1, primaries: .displayP3, override: DisplayProfileOverride(), estimatedMaxNits: 400, screenSample: .whiteDocument)]
        )
        edit(&i)
        return PhotonKernel.evaluate(i)
    }

    func testADarkroomProfileIsPureRedThroughEveryOffset() {
        for edit in [{ _ in }, { $0.manualKelvinOffset = 200; $0.manualDimOffset = -0.1 }, { $0.displays[0].override.kelvinOffset = -100; $0.displays[0].override.dimOffset = 0.1 }] as [(inout PhotonKernelInputs) -> Void] {
            let plan = evaluate(.darkroom, edit), d = plan.displayPlans[1]!
            XCTAssertEqual(d.target.darkroomMix, 1); XCTAssertEqual(d.light.g, 0); XCTAssertEqual(d.light.b, 0); XCTAssertGreaterThan(d.light.r, 0)
            XCTAssertEqual(d.metamericMatrix.m11, 0); XCTAssertFalse(d.glareClamped); XCTAssertEqual(plan.surroundTarget.darkroomMix, 1)
            XCTAssertFalse(plan.roomCommand.darkroom, "one app's look doesn't turn the room red"); XCTAssertLessThan(plan.roomCommand.kelvin, 2100)
        }
    }

    func testOtherProfilesFollowTheirPresetAndLeaveTheRoomAlone() {
        for preset in OpticalAppProfile.Preset.allCases where preset != .darkroom {
            let plan = evaluate(preset)
            XCTAssertEqual(plan.baseTarget, preset.target, preset.title); XCTAssertEqual(plan.displayPlans[1]?.target, preset.target, preset.title)
            XCTAssertLessThan(plan.roomCommand.kelvin, 2000, preset.title)
        }
        XCTAssertEqual(evaluate(.warm) { $0.darkroomEnabled = true }.baseTarget.darkroomMix, 1, "the global switch still wins")
    }

    /// Worktree B wrote its own copy of `lutGains` to hand back after the merge. Same numbers, so it can go.
    func testTheEngineCanUseLutGains() {
        for p in [DisplayPrimaries.displayP3, .sRGB] { for bradford in [true, false] { for kelvin in stride(from: 1200.0, through: 6500, by: 100) { for dim in [0.2, 0.55, 1] { for mix in [0, 0.3, 1] {
            let theirs = DisplayEngine.lutAdjustedGains(kelvin: kelvin, dim: dim, darkroom: false, darkroomMix: mix, primaries: p, useBradford: bradford)
            let ours = ColorScience.lutGains(kelvin: kelvin, dim: dim, darkroom: false, darkroomMix: mix, primaries: p, useBradford: bradford)
            XCTAssertEqual(theirs.r, ours.r, accuracy: 1e-12); XCTAssertEqual(theirs.g, ours.g, accuracy: 1e-12); XCTAssertEqual(theirs.b, ours.b, accuracy: 1e-12)
        } } } } }
    }
}
