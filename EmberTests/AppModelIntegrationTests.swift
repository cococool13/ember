import AppKit
@testable import Ember
import XCTest

/// Runs the whole tick: the real schedule, plan and fader, on a clock the tests set. Only the last step is missing: a frame ends in
/// `model.writeFrame` and not on a display.
@MainActor
final class AppModelIntegrationTests: XCTestCase {
    private let hostID = Bundle.main.bundleIdentifier ?? ""
    /// What every model here takes for the time.
    private lazy var time = at(12)

    // MARK: - Timer

    func testTheTimerComesBackForWhatNobodyAnnounces() throws {
        func next(at date: Date, _ prepare: (AppModel) -> Void = { _ in }) -> TimeInterval? {
            let model = makeModel(prepare: prepare)
            tick(model, at: date)
            return model.timer?.fireDate.timeIntervalSince(date)
        }
        XCTAssertNil(next(at: at(21)) { $0.enabled = false }, "off, there is nothing to wake up for")

        // The windows of a color app on one of two displays, while there is a tint to keep off them.
        let colorApp: (AppModel) -> Void = {
            $0.displayManager.setDisplaysForTesting([self.display(1), self.display(2)])
            $0.frontmostApp = { .current }
            $0.displaysShowing = { _ in [1] }
        }
        // A fade is under way after one tick. Its end is at 1.8 s, and the windows are looked up at 2.
        XCTAssertEqual(try XCTUnwrap(next(at: at(23, 30), colorApp)), 2, accuracy: 0.21)
        XCTAssertGreaterThan(try XCTUnwrap(next(at: at(13), colorApp)), 60, "nothing is tinted by day")

        let ten = at(22), two = at(14)
        XCTAssertEqual(next(at: at(21)) { $0.pausedUntil = ten }, 3600)
        XCTAssertEqual(next(at: at(13)) { $0.nightUntil = two }, 3600)

        // A pause ends the evening's fade, and nothing waits for that one anymore.
        let model = makeModel()
        tick(model, at: at(21))
        model.pausedUntil = ten
        model.tick(); model.tick()
        XCTAssertEqual(model.timer?.fireDate, ten)
        // The clock is set back a second just as the pause ends. The timer that went off is not the next one.
        time = ten.addingTimeInterval(-1)
        model.timer?.fire()
        XCTAssertEqual(model.timer?.isValid, true); XCTAssertEqual(model.timer?.fireDate, ten)
    }

    // MARK: - Room light

    /// Ticks are counted by `frontmostApp`, which each one asks once.
    func testRoomLightTicksOnlyWhenItMovesTheScreen() {
        for (date, phase) in [(at(7, 10), Phase.morning), (at(13), .day), (at(21), .evening), (at(23, 30), .night)] {
            let model = makeModel()
            model.wireSubsystems()
            tick(model, at: date)
            XCTAssertEqual(model.state.phase, phase)
            wait(0.05)
            var ticks = 0, samples = 0
            model.frontmostApp = { ticks += 1; return nil }
            for lux in [5.0, 60, 60, 100, 60, 100, 300, 700, 900, 5000, 5000, 5000, 3000, 5000, 100, 0, 0, 0, 0, 0] {
                let last = model.ambientSensor.lux
                model.ambientSensor.ingestSample(lux)
                samples += last == model.ambientSensor.lux ? 0 : 1
                wait(0.01)
                let shown = model.displayTargets, ticksBefore = ticks
                model.tick()
                XCTAssertEqual(shown, model.displayTargets, "\(phase) at \(lux) lux: a tick had something to bring")
                ticks = ticksBefore
            }
            if phase == .morning || phase == .day {
                XCTAssertEqual(ticks, 0, "\(phase): the room has no say")
            } else {
                XCTAssertGreaterThan(ticks, 0); XCTAssertLessThan(ticks, samples)
            }
        }
    }

    func testNightShiftIsSeenOffOnceAndAgainOnlyWhenItComesBack() {
        let model = makeModel()
        model.wireSubsystems()
        var stops = 0
        model.stopOtherTints = { stops += 1; return true }
        for minute in 0 ..< 60 {
            tick(model, at: at(21, minute))
        }
        XCTAssertEqual(stops, 1, "an hour of evening asks once")
        XCTAssertTrue(model.fluxQuit)
        model.otherTintCameBack()
        XCTAssertEqual(stops, 2, "at once, without waiting for a tick")
        model.enabled = false
        model.otherTintCameBack()
        XCTAssertEqual(stops, 2, "off, Night Shift is the user's")
        model.enabled = true
        XCTAssertEqual(stops, 3, "it may have been turned on meanwhile")
        model.pause(hours: 1)
        model.otherTintCameBack()
        XCTAssertEqual(stops, 3)
        model.resume()
        XCTAssertEqual(stops, 4)
    }

    func testTheEveningBeginsWithTheLightInTheRoomRightThen() throws {
        let model = makeModel()
        model.wireSubsystems()
        model.ambientSensor.ingestSample(900)
        tick(model, at: at(13))
        for _ in 0 ..< 20 {
            model.ambientSensor.ingestSample(5)
        }
        wait(0.05)
        XCTAssertEqual(model.displayTargets[1], .neutral)
        let evening = try XCTUnwrap(model.timer)
        time = evening.fireDate
        evening.fire()
        XCTAssertEqual(model.state.phase, .evening)
        let lux = try XCTUnwrap(model.ambientSensor.lux)
        XCTAssertLessThan(lux, 10)
        XCTAssertEqual(model.displayTargets[1], AmbientFusion.adjust(target: .init(model.state), phase: .evening, lux: lux))
        XCTAssertLessThan(try XCTUnwrap(model.displayTargets[1]).dim, 0.9, "a dark room dims at once")
    }

    // MARK: - Color apps

    func testAColorAppPausesASingleDisplay() {
        let model = makeModel()
        model.frontmostApp = { .current }
        tick(model, at: at(22, 30))
        XCTAssertNotNil(model.colorAppName)
        XCTAssertFalse(model.isActive); XCTAssertTrue(model.isPaused)
        XCTAssertEqual(model.bypassedDisplayIDs, [1]); XCTAssertEqual(model.displayTargets[1], .neutral)
        model.scrub(to: 0.9)
        XCTAssertNil(model.preview, "color work never previews a tint")

        model.enabled = false
        XCTAssertEqual(model.bypassedDisplayIDs, [], "off, nothing is in true color because of an app")
        model.enabled = true
        model.frontmostApp = { nil }
        tick(model, at: at(22, 31))
        XCTAssertTrue(model.isActive); XCTAssertNil(model.colorAppName); XCTAssertEqual(model.bypassedDisplayIDs, [])
    }

    func testOnlyTheDisplaysWithTheColorAppGoNeutral() throws {
        let model = makeModel(displays: [display(1), display(2), display(3)])
        model.frontmostApp = { .current }
        var asked: Set<pid_t?> = []
        model.displaysShowing = { asked.insert($0?.processIdentifier); return [1, 3] }
        tick(model, at: at(22, 30))
        XCTAssertTrue(model.isActive)
        XCTAssertEqual(model.bypassedDisplayIDs, [1, 3])
        XCTAssertEqual(model.displayTargets[1], .neutral); XCTAssertEqual(model.displayTargets[3], .neutral)
        XCTAssertLessThan(try XCTUnwrap(model.displayTargets[2]).kelvin, 2700)
        model.scrub(to: 0.9)
        XCTAssertNil(model.preview, "not even on the display without the app")
        XCTAssertEqual(asked, [NSRunningApplication.current.processIdentifier])

        // Its window moves to the second display.
        model.displaysShowing = { _ in [2] }
        tick(model, at: at(22, 31))
        XCTAssertEqual(model.bypassedDisplayIDs, [2])
        XCTAssertLessThan(try XCTUnwrap(model.displayTargets[1]).kelvin, 2700)

        // No window found: every display.
        model.displaysShowing = { _ in [] }
        tick(model, at: at(22, 32))
        XCTAssertEqual(model.bypassedDisplayIDs, [1, 2, 3])
        XCTAssertTrue(model.displayTargets.values.allSatisfy { $0 == .neutral })
    }

    // MARK: - Fades

    func testAPauseHandsTheScreenBack() throws {
        let model = makeModel(displays: [display(1), display(2)])
        // The second tick finds the fade under way and leaves it alone. A third one, right after, brings what is missing.
        tick(model, at: at(22, 30))
        let first = try XCTUnwrap(model.displayTargets[2]), night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)
        XCTAssertNotEqual(first, night)
        tick(model, at: at(23, 30))
        XCTAssertEqual(model.timer?.fireDate, at(23, 30).addingTimeInterval(1.8))
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[2] == first })
        tick(model, at: at(23, 30, 2))
        XCTAssertEqual(model.fader.shownPerDisplay[2], night)
        var last: (base: DisplayEngine.Target, perDisplay: [CGDirectDisplayID: DisplayEngine.Target]?)?
        model.writeFrame = { last = ($0, $1) }
        model.pause(hours: 1)
        XCTAssertTrue(wait(5) { model.fader.shown == nil })
        XCTAssertEqual(try XCTUnwrap(last).base, .neutral); XCTAssertNil(try XCTUnwrap(last).perDisplay)

        // A peek keeps its own pace, even with the screen on its way to true color already.
        model.resume()
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[2] == night })
        model.pause(hours: 1)
        model.setPeekingTrueColor(true)
        model.resume()
        XCTAssertTrue(wait(0.9) { model.fader.shown == nil }, "0.26 s, and not the 1.8 s of the pause")
    }

    /// Giving it back would come as the panels go dark. A monitor on DDC would miss its own brightness, and a screen that wakes at
    /// night would start out white.
    func testTheDisplaysKeepTheirLightThroughSleep() throws {
        let (model, id) = try makeModelOnARealScreen()
        tick(model, at: at(23, 30))
        let night = try XCTUnwrap(model.displayTargets[id])
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[id] == night })
        var sent: [DisplayEngine.Target?] = []
        model.writeFrame = { sent.append($1?[id]) }
        model.suspendDisplays()
        model.screenParametersChanged()
        wait(0.2)
        XCTAssertEqual(sent, [])
        model.wakeDisplays()
        XCTAssertEqual(sent, [night], "at once")

        // A fade stops where it is, and waking skips the rest of it.
        model.pause(hours: 1)
        wait(0.5)
        model.suspendDisplays()
        sent = []
        wait(0.2)
        XCTAssertEqual(sent, [])
        model.wakeDisplays()
        XCTAssertEqual(sent, [nil], "true color"); XCTAssertNil(model.fader.shown)
    }

    /// macOS loads every display's own profile when one comes, goes or moves.
    func testDisplaysThatWereSetUpAnewGetTheirLightAtOnce() throws {
        let (known, id) = try makeModelOnARealScreen()
        // For a new model the first look at the real displays is such a change.
        let model = makeModel(displays: known.displayManager.displays)
        tick(model, at: at(23, 30))
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[id] == model.displayTargets[id] })
        model.tick()
        var frames = 0
        model.writeFrame = { _, _ in frames += 1 }
        model.screenParametersChanged()
        XCTAssertEqual(frames, 1)
    }

    /// Neutral targets used to start a 1.8 s fade from neutral to neutral on every tick, all day.
    func testByDayNothingIsWritten() {
        var frames = 0
        let model = makeModel { $0.writeFrame = { _, _ in frames += 1 } }
        for minute in 0 ..< 5 {
            tick(model, at: at(13, minute))
            wait(0.03)
        }
        XCTAssertEqual(frames, 0)
    }

    /// The first tick with a color app in front marks its displays, and that alone brings the next tick a moment later. By then the
    /// evening has moved on by a hair, and the fade used to start over with more than twice the time.
    func testASecondTickDoesNotStretchAFade() {
        let model = makeModel(displays: [display(1), display(2)])
        model.displaysShowing = { _ in [1] }
        func target() -> DisplayEngine.Target { model.displayTargets[1] ?? .neutral }
        func shown() -> DisplayEngine.Target { model.fader.shownPerDisplay[1] ?? .neutral }
        tick(model, at: at(21, 45))
        XCTAssertTrue(wait(5) { shown() == target() })
        for app in [NSRunningApplication.current, nil] {
            model.frontmostApp = { app }
            let started = Date()
            tick(model, at: time.addingTimeInterval(4))
            wait(0.02)
            tick(model, at: time.addingTimeInterval(0.02))
            XCTAssertGreaterThan(shown().distance(to: target()), 100)
            XCTAssertTrue(wait(5) { shown().distance(to: target()) < 1 })
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.3, "0.75 s, and over 1.8 when it starts over")
        }
    }

    /// AppKit says that screen parameters changed whenever the HDR headroom moves, and that follows the backlight Ember dims.
    func testHDRContentLeavesFadesAlone() throws {
        let (model, id) = try makeModelOnARealScreen()
        func arrives(_ hasArrived: () -> Bool) -> TimeInterval {
            let started = Date()
            while !hasArrived(), Date().timeIntervalSince(started) < 5 {
                model.screenParametersChanged()
                wait(0.05, until: hasArrived)
            }
            return Date().timeIntervalSince(started)
        }
        tick(model, at: at(23, 30))
        let goal = try XCTUnwrap(model.displayTargets[id])
        XCTAssertEqual(arrives { model.fader.shownPerDisplay[id] == goal }, 1.8, accuracy: 0.7, "it isn't cut short")
        model.pause(hours: 1)
        XCTAssertEqual(arrives { model.fader.shown == nil }, 1.8, accuracy: 0.7, "and doesn't start over")
        model.resume()
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[id] == goal })
        wait(0.2)

        var frames = 0
        model.writeFrame = { _, perDisplay in
            frames += 1
            XCTAssertEqual(perDisplay?[id], goal)
        }
        model.screenParametersChanged(); model.screenParametersChanged()
        wait(0.05)
        XCTAssertEqual(frames, 1, "at rest it is sent once more, in case macOS did reset the table")
        wait(0.2)
        XCTAssertEqual(frames, 1)

        // What has only just started has no frame to show for it yet.
        model.writeFrame = { _, _ in }
        model.screenParametersChanged()
        Thread.sleep(forTimeInterval: 0.15)
        model.curve.use(.deep)
        wait(0.1)
        XCTAssertGreaterThan(try XCTUnwrap(model.fader.shownPerDisplay[id]).distance(to: XCTUnwrap(model.displayTargets[id])), 12)
        model.screenParametersChanged()
        wait(0.2)
        model.suspendDisplays()
    }

    /// macOS can detect a display anew under its old number, and the clock it was pacing never runs again.
    func testAClockThatHasStoppedIsReplaced() throws {
        let (model, id) = try makeModelOnARealScreen()
        func hasArrived() -> Bool { model.fader.shownPerDisplay[id] == model.displayTargets[id] }
        tick(model, at: at(23, 30))
        wait(0.3)
        model.fader.cancel()
        model.screenParametersChanged()
        XCTAssertTrue(wait(1, until: hasArrived), "a fade")
    }

    func testAPreviewKeepsDarkroomAndAPeekEndsIt() {
        let model = makeModel(displays: [display(1), display(2)])
        tick(model, at: at(13))
        model.scrub(to: 1)
        let night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)
        XCTAssertEqual(model.fader.shownPerDisplay, [1: night, 2: night])
        model.darkroomEnabled = true
        XCTAssertEqual(model.fader.shownPerDisplay[1]?.darkroomMix, 1, "no green or blue, not even for a preview")
        model.setPeekingTrueColor(true)
        XCTAssertNil(model.preview, "the note says true color, so true color it is")
        XCTAssertTrue(wait(0.9) { model.fader.shown == nil }, "0.26 s, as without the preview")
        model.scrub(to: 1)
        XCTAssertNil(model.preview)
    }

    /// No tick comes after Quit to put things right. With a peek still at work, the exit would snap the rest.
    func testQuitHandsEverythingBack() {
        for isPeeking in [false, true] {
            var exits = 0
            let model = makeModel { $0.terminate = { exits += 1 } }
            tick(model, at: at(23, 30))
            XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[1] == model.displayTargets[1] })
            model.setPeekingTrueColor(isPeeking)
            wait(0.1)
            model.quit()
            XCTAssertFalse(model.peekingTrueColor)
            wait(0.2)
            model.tick()
            XCTAssertTrue(wait(3) { exits > 0 })
            XCTAssertNil(model.fader.shown)
            XCTAssertTrue(wait(3) { exits == 2 }, "once more, in case the fade got stuck")
        }
    }

    // MARK: - Holds, apps and weekends

    func testAHoldLastsUntilTheNextPartOfTheDay() {
        let model = makeModel()
        tick(model, at: at(20, 30))
        model.setHold(kelvin: 4000, tracking: true)
        XCTAssertEqual(model.displayTargets[1]?.kelvin, 4000)
        XCTAssertEqual(model.fader.shownPerDisplay[1]?.kelvin, 4000, "under a drag there is no fade")
        XCTAssertEqual(model.displayTargets[1]?.dim ?? 0, model.state.dim, accuracy: 1e-9, "brightness stays with the schedule")
        tick(model, at: at(22, 59))
        XCTAssertEqual(model.displayTargets[1]?.kelvin, 4000)
        tick(model, at: at(23, 1))
        XCTAssertNil(model.hold)
        XCTAssertEqual(model.displayTargets[1], DisplayEngine.Target(kelvin: 1800, dim: 0.55))
    }

    func testAHoldStaysInRangeAndEndsWithAPause() {
        let model = makeModel()
        tick(model, at: at(23, 30))
        model.setHold(kelvin: 99, dim: -3)
        XCTAssertEqual(model.displayTargets[1], DisplayEngine.Target(kelvin: 1200, dim: 0.2))
        model.endHold()
        XCTAssertEqual(model.displayTargets[1], DisplayEngine.Target(kelvin: 1800, dim: 0.55))
        model.setHold(kelvin: 3000)
        model.pause(hours: 1)
        XCTAssertNil(model.hold)
        model.setHold(kelvin: 3000)
        XCTAssertNil(model.hold, "a paused screen isn't Ember's")
    }

    func testAnAppGetsItsOwnWarmthOnItsOwnDisplay() {
        let defaults = makeDefaults()
        let model = makeModel(defaults: defaults)
        model.displayManager.setDisplaysForTesting([1, 2].map { id in
            ManagedDisplay(id: id, uuid: "\(id)", name: "\(id)", isBuiltIn: id == 1, profileName: "sRGB", supportsHardwareBrightness: false, primaries: .sRGB)
        })
        let host = Bundle.main.bundleIdentifier ?? ""
        model.frontmostApp = { .current }
        model.displaysShowing = { _ in [2] }
        model.setLight(.warmth(3400), forApp: host, name: "Host")
        tick(model, at: at(23, 30))
        XCTAssertEqual(model.displayTargets[1], DisplayEngine.Target(kelvin: 1800, dim: 0.55))
        XCTAssertEqual(model.displayTargets[2], DisplayEngine.Target(kelvin: 3400, dim: 0.55))
        tick(model, at: at(12, day: 1))
        XCTAssertEqual(model.displayTargets[1], .neutral)
        XCTAssertEqual(model.displayTargets[2], DisplayEngine.Target(kelvin: 3400, dim: 1), "by day as well")
        model.colorAppBypass = false
        XCTAssertEqual(model.displayTargets[2], .neutral)
        model.colorAppBypass = true
        model.removeException(host)
        XCTAssertEqual(model.displayTargets[2], .neutral)
        model.setLight(.warmth(2000), forApp: host, name: "Host")
        XCTAssertEqual(AppModel(defaults: defaults).light(forApp: host), .warmth(2000))
    }

    func testAFadeTakesAsLongAsAsked() {
        XCTAssertEqual(FadeSpeed.smooth.seconds(for: .standard), 1.8, "what it always was")
        XCTAssertEqual(FadeSpeed.quick.seconds(for: .standard), 0.63, accuracy: 1e-9)
        for speed in FadeSpeed.allCases {
            XCTAssertEqual(speed.seconds(for: .peek), 0.26)
            XCTAssertEqual(speed.seconds(for: .quit), 0.6)
        }
    }

    func testWeekendTimesAreSavedAndUsedOnTheWeekendOnly() {
        let defaults = makeDefaults(), model = makeModel(defaults: defaults)
        model.weekend = WeekendSchedule(enabled: true, wakeMinutes: 600, bedMinutes: 120)
        tick(model, at: at(12))
        XCTAssertEqual(model.state.plan.wake, model.wake, "a Wednesday")
        tick(model, at: at(12, day: 3))
        XCTAssertEqual(model.state.plan.wake, ClockTime(hour: 10, minute: 0), "a Saturday")
        XCTAssertEqual(makeModel(defaults: defaults).weekend, model.weekend)
    }

    // MARK: - Helpers

    /// A clock time on a Wednesday next January, or `day` days after it. That is always ahead of the real time, or the timers set for
    /// it would go off at once, and no country changes its clocks then.
    private func at(_ hour: Int, _ minute: Int = 0, _ second: Int = 0, day: Int = 0) -> Date {
        let calendar = Calendar.current
        let year = calendar.component(.year, from: Date()) + 1
        let wednesday = calendar.date(from: DateComponents(year: year, month: 1, weekday: 4, weekdayOrdinal: 3))!
        let date = calendar.date(byAdding: .day, value: day, to: wednesday)!
        return calendar.date(bySettingHour: hour, minute: minute, second: second, of: date)!
    }

    private func tick(_ model: AppModel, at date: Date) {
        time = date
        model.tick(now: date)
    }

    /// Fades run on the main run loop.
    @discardableResult
    private func wait(_ seconds: TimeInterval, until isDone: () -> Bool = { false }) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if isDone() {
                return true
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return isDone()
    }

    /// A place on this Mac's own meridian, so that the sun rises around 6:00 and sets around 18:00.
    private func makeDefaults() -> UserDefaults {
        let suite = "AppModelIntegration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        defaults.set(0.0, forKey: "locationLatitude")
        defaults.set(Double(TimeZone.current.secondsFromGMT(for: at(12))) / 240, forKey: "locationLongitude")
        return defaults
    }

    /// `prepare` runs before the whole tick is on. The test host counts as a color app, but nothing is in front until a test says so.
    private func makeModel(
        defaults: UserDefaults? = nil,
        isSetUp: Bool = true,
        isLicensed: Bool = true,
        displays: [ManagedDisplay]? = nil,
        prepare: (AppModel) -> Void = { _ in }
    ) -> AppModel {
        let defaults = defaults ?? makeDefaults()
        defaults.set(isSetUp, forKey: "didShowSetup")
        let model = AppModel(defaults: defaults, licenseLocked: !isLicensed, clock: { [unowned self] in self.time })
        model.frontmostApp = { nil }
        model.displayManager.setDisplaysForTesting(displays ?? [display(1)])
        model.setLight(.trueColor, forApp: hostID, name: "Host")
        prepare(model)
        model.skipsDisplays = false
        return model
    }

    /// `screenParametersChanged` looks up the Mac's real screens. Nothing is sent to them.
    private func makeModelOnARealScreen() throws -> (AppModel, CGDirectDisplayID) {
        let model = makeModel(displays: [])
        model.screenParametersChanged()
        guard let screen = model.displayManager.displays.first else { throw XCTSkip("This Mac has no screen") }
        return (model, screen.id)
    }

    private func display(_ id: CGDirectDisplayID) -> ManagedDisplay {
        ManagedDisplay(
            id: id, uuid: "uuid-\(id)", name: "Display \(id)", isBuiltIn: false, profileName: "sRGB", supportsHardwareBrightness: false,
            primaries: .sRGB
        )
    }
}
