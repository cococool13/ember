import AppKit
@testable import Ember
import XCTest

/// Runs the whole tick: the real schedule, kernel, ledger, hysteresis and fader, on a clock the tests set. Only the last step is
/// missing: a frame ends in `model.writeFrame` and not on a display.
@MainActor
final class AppModelIntegrationTests: XCTestCase {
    private let hostID = Bundle.main.bundleIdentifier ?? ""
    /// What every model here takes for the time.
    private lazy var time = at(12)

    // MARK: - Ledger

    func testAnEveningPausedOrOffGoesOnRecord() throws {
        func evening(_ prepare: (AppModel) -> Void) throws -> (seconds: Double, score: Int) {
            let model = makeModel(prepare: prepare)
            model.ambientSensor.ingestSample(5)
            live(model, from: at(20, 30), to: at(22, 30))
            XCTAssertEqual(model.circadianSummary.eveningLight, model.ledger.score(.evening))
            return (recorded(model, \.evening.seconds), try XCTUnwrap(model.circadianSummary.eveningLight))
        }
        let warm = try evening { XCTAssertTrue($0.isActive) }
        let paused = try evening { $0.pausedUntil = .distantFuture; XCTAssertFalse($0.isActive) }
        let off = try evening { $0.enabled = false }
        for evening in [warm, paused, off] {
            XCTAssertEqual(evening.seconds, 2 * 3600, accuracy: 1)
        }
        XCTAssertLessThan(paused.score, warm.score, "true color all evening costs something")
        XCTAssertEqual(paused.score, off.score)
    }

    func testAReadingIsTheRoomAndTheScreenTogether() throws {
        let model = makeModel()
        model.ambientSensor.ingestSample(200)
        live(model, from: at(22), to: at(22, 1))
        let hour = try XCTUnwrap(model.ledger.buckets.first)
        XCTAssertEqual(hour.meanMEDI, model.retinalMelanopicEDI, accuracy: 0.3)
        XCTAssertGreaterThan(hour.meanMEDI, 200 * 0.62 + 0.5)
        XCTAssertEqual(hour.phase, .evening)
        XCTAssertEqual(hour.compliance, 0, "far over the evening's ceiling")
        XCTAssertEqual(hour.peakGlare, 0.25 * (try XCTUnwrap(model.lastDisplayPlans[1])).target.dim, accuracy: 0.01)
    }

    func testNothingIsRecordedBeforeSetupAndLicense() {
        for (isSetUp, isLicensed) in [(false, true), (true, false), (false, false)] {
            time = at(21)
            let url = temporaryFile()
            let model = makeModel(store: .file(url), isSetUp: isSetUp, isLicensed: isLicensed)
            model.ambientSensor.ingestSample(300)
            let seed = model.ledger
            live(model, from: at(21), to: at(22))
            model.closeLedger()
            XCTAssertEqual(model.ledger, seed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(model.spectralReading.melanopicCut, 0, "the screen is in true color")

            model.completeSetup()
            model.licenseLocked = false
            live(model, from: at(22), to: at(22, 30))
            XCTAssertEqual(recorded(model, \.seconds), 1800, accuracy: 1)
            XCTAssertGreaterThan(model.spectralReading.melanopicCut, 0.5)
        }
    }

    /// Setup comes after the model is made, and asks for the sleep times. The body clock used to stay on the default ones.
    func testANewLedgerStartsOnTheTimesPickedInSetup() throws {
        func onset(wake: Int, bed: Int) -> Double {
            let habit = LightHabit(wake: ClockTime(hour: wake, minute: 0), bed: ClockTime(hour: bed, minute: 0), calendar: .current)
            return CircadianLedger.seeded(at: time, habit: habit).twin.estimatedDLMOHour()
        }
        let url = temporaryFile()
        let model = makeModel(store: .file(url), isSetUp: false)
        XCTAssertEqual(model.circadianSummary.dlmoHour, onset(wake: 7, bed: 23), accuracy: 0.1)
        model.wake = ClockTime(hour: 10, minute: 0)
        model.bed = ClockTime(hour: 2, minute: 0)
        model.completeSetup()
        XCTAssertEqual(model.circadianSummary.dlmoHour, onset(wake: 10, bed: 2), accuracy: 0.1)
        model.suspendDisplays()

        // Only once: the ledger on disk is the one that counts from then on.
        let restarted = makeModel(store: .file(url)) { $0.wake = ClockTime(hour: 5, minute: 0) }
        tick(restarted, at: time)
        XCTAssertEqual(restarted.circadianSummary.dlmoHour, onset(wake: 10, bed: 2), accuracy: 0.1)

        // The weekend, with later times: the clock of somebody who gets up at 7:00 on the other five days.
        let day = try XCTUnwrap((0 ..< 7).first { Calendar.current.isDateInWeekend(at(12, day: $0)) })
        time = at(12, day: day)
        let weekend = makeModel { $0.rhythm.weekend = WeekendSchedule(enabled: true, wakeMinutes: 600, bedMinutes: 120) }
        tick(weekend, at: time)
        XCTAssertEqual(weekend.circadianSummary.dlmoHour, onset(wake: 7, bed: 23), accuracy: 0.1)

        // A trip that is already entered: the body is still six hours behind.
        let landed = at(8, day: day)
        let traveler = makeModel { $0.rhythm.startTravelShift(destination: "Lisbon", offsetHours: 6, startDate: landed) }
        tick(traveler, at: time)
        XCTAssertEqual(try XCTUnwrap(traveler.circadianSummary.prescription).remainingHours, 6, accuracy: 0.5)
    }

    func testSleepAndQuitPutTheLedgerOnDiskAndARestartPicksItUp() {
        for isQuitting in [false, true] {
            time = at(13)
            let url = temporaryFile(), store = CircadianLedgerStore.file(url)
            let model = makeModel(store: store)
            model.ambientSensor.ingestSample(120)
            live(model, from: at(13), to: at(14))
            // A crash closes nothing. What the ticks handed over is all there is then.
            store.flushSave()
            XCTAssertEqual(store.load()?.buckets, model.ledger.buckets)
            // Four minutes the last throttled write hasn't seen.
            time = at(14, 4)
            if isQuitting {
                let delegate = AppDelegate()
                delegate.model = model
                delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            } else {
                model.suspendDisplays()
                let asleep = model.ledger
                tick(model, at: at(15))
                XCTAssertEqual(model.ledger, asleep, "nobody is looking while the displays sleep")
            }
            XCTAssertEqual(recorded(model, \.seconds), 3840, accuracy: 1)
            XCTAssertEqual(CircadianLedgerStore.file(url).load(), model.ledger)
            XCTAssertEqual(makeModel(store: .file(url)).ledger, model.ledger)
        }
    }

    func testAModelInTestsNeverTouchesTheUsersLedger() {
        let file = CommandBridge.statusFileURL.deletingLastPathComponent().appendingPathComponent("circadian-ledger.json")
        func modified() -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        }
        let before = modified()
        let model = AppModel(defaults: makeDefaults(), licenseLocked: false)
        model.skipsDisplays = false
        model.ambientSensor.ingestSample(120)
        model.tick()
        model.suspendDisplays()
        XCTAssertEqual(modified(), before)
    }

    func testWithoutASensorNothingIsRecordedButTheBodyClockRuns() {
        let model = makeModel()
        live(model, from: at(13), to: at(21))
        XCTAssertTrue(model.ledger.buckets.isEmpty)
        XCTAssertNil(model.circadianSummary.eveningLight)
        XCTAssertEqual(model.circadianTwin.timestamp, at(21))
        XCTAssertEqual(model.circadianSummary.zone, model.circadianTwin.prcZone)
        XCTAssertGreaterThan(model.circadianSummary.sleepPressure, 0.4)
    }

    func testSomebodyTypingPastBedtimeIsUpAndADisplayLeftOnIsNot() {
        for (idle, seconds) in [(5.0, 3600.0), (.infinity, 0)] {
            time = at(1)
            let model = makeModel()
            model.ambientSensor.ingestSample(5)
            model.secondsSinceInput = { idle }
            live(model, from: at(1), to: at(2))
            XCTAssertEqual(recorded(model, \.evening.seconds), seconds, accuracy: 1)
            XCTAssertEqual(recorded(model, \.seconds), 3600, accuracy: 1)
        }
    }

    /// The ledger lives the day as it is, weekend and travel shift included. The summary gets the schedule without the shift, and on
    /// a trip the weekday one even at the weekend.
    func testTheLedgerAndItsSummaryGetTheSchedulesTheyAskFor() {
        let weekday = LightHabit(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), calendar: .current)
        let weekend = LightHabit(wake: ClockTime(hour: 10, minute: 0), bed: ClockTime(hour: 2, minute: 0), calendar: .current)
        for isTravelling in [false, true] {
            for day in 0 ..< 7 {
                time = at(1, day: day)
                let isWeekend = Calendar.current.isDateInWeekend(time), yesterday = at(1, day: day - 1)
                let model = makeModel {
                    $0.rhythm.weekend = WeekendSchedule(enabled: true, wakeMinutes: 600, bedMinutes: 120)
                    if isTravelling {
                        $0.rhythm.startTravelShift(destination: "Lisbon", offsetHours: 5, startDate: yesterday)
                    }
                }
                model.ambientSensor.ingestSample(5)
                live(model, from: time, to: at(1, 30, day: day))
                let home = isTravelling || !isWeekend ? weekday : weekend
                XCTAssertEqual(
                    model.circadianSummary, model.ledger.summary(at: time, habit: home, travel: model.rhythm.travelPlan), "day \(day)"
                )
                // 1:00 is evening with the weekend's 2:00 bedtime, or with 23:00 moved to 2:30 by the trip. On weekdays at home
                // everyone is asleep, and the trip moves the weekend's last three hours to 2:30.
                let isEvening = isWeekend != isTravelling
                XCTAssertEqual(recorded(model, \.evening.seconds), isEvening ? 1800 : 0, accuracy: 1, "day \(day)")
            }
        }
    }

    // MARK: - Timer

    func testTheTimerComesBackForWhatNobodyAnnounces() throws {
        func next(at date: Date, _ prepare: (AppModel) -> Void) -> TimeInterval? {
            let model = makeModel(prepare: prepare)
            tick(model, at: date)
            return model.timer?.fireDate.timeIntervalSince(date)
        }
        // Steady light. The ledger lets one reading stand in for two hours at most.
        let steady = try XCTUnwrap(next(at: at(13)) { $0.ambientSensor.ingestSample(50) })
        XCTAssertLessThan(steady, CircadianLedger.maxHold / 2); XCTAssertGreaterThan(steady, 60)
        XCTAssertEqual(next(at: at(21)) { $0.enabled = false; $0.ambientSensor.ingestSample(50) }, steady)
        XCTAssertNil(next(at: at(21)) { $0.enabled = false }, "off and without a sensor there is nothing to wake up for")

        // The windows of a color app, while there is a tint to keep off them.
        let colorApp: (AppModel) -> Void = { $0.apertureModeEnabled = true; $0.frontmostApp = { .current } }
        XCTAssertEqual(next(at: at(23, 30), colorApp), 2)
        XCTAssertGreaterThan(try XCTUnwrap(next(at: at(13), colorApp)), 60, "nothing is tinted by day")
        XCTAssertEqual(next(at: at(13)) { colorApp($0); $0.displayManager.setDimOffset(-0.1, for: "uuid-1") }, 2, "but for a display's own dim")

        // Lamps go on through a pause. Without any, only its end matters.
        let ten = at(22), two = at(14)
        XCTAssertEqual(next(at: at(21)) { $0.pausedUntil = ten }, 3600)
        XCTAssertEqual(next(at: at(21)) { $0.pausedUntil = ten; $0.roomSync.enabled = true }, 4)
        XCTAssertEqual(next(at: at(13)) { $0.pausedUntil = two; $0.roomSync.enabled = true }, 3600, "the pause still ends on time")
        XCTAssertEqual(next(at: at(13)) { $0.nightUntil = two }, 3600)
        XCTAssertNil(next(at: at(21)) { $0.enabled = false; $0.roomSync.enabled = true }, "off, the lamps stay as they are")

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

    // MARK: - Plan

    func testADarkroomProfileReachesTheScreenInPureRed() {
        let model = makeModel()
        model.contextMonitor.appProfiles = [OpticalAppProfile(bundleID: hostID, appName: "Host", look: .preset(.darkroom))]
        model.contextMonitor.refreshCinemaState(frontmostApp: .current)
        let red = OpticalAppProfile.Preset.darkroom.target
        tick(model, at: at(22, 30))
        XCTAssertTrue(model.activeContextOverride.isDarkroom)
        XCTAssertEqual(model.lastDisplayPlans[1]?.target, red)
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[1] == red })
        // The lamps keep the schedule's light and go red with the screen.
        XCTAssertEqual(model.lastRoomCommand?.darkroom, true)
        XCTAssertEqual(model.lastRoomCommand?.kelvin, model.state.kelvin)

        tick(model, at: at(12, day: 1))
        XCTAssertEqual(model.activeContextOverride, .none)
        XCTAssertEqual(model.lastDisplayPlans[1]?.target, .neutral)
        XCTAssertEqual(model.lastRoomCommand?.darkroom, false)
    }

    /// Both brightness functions answer half the peak in tests, so this can't tell whether the plan asked for the baseline.
    func testTheEstimateIsAQuarterWhiteDesktop() throws {
        let model = makeModel()
        tick(model, at: at(12))
        let nits = HardwareBrightnessController.shared.baselineNits(for: 1)
        XCTAssertEqual(try XCTUnwrap(model.lastDisplayPlans[1]).estimatedScreenMEDI, nits * 0.32 * 0.25, accuracy: 1e-9)
        XCTAssertEqual(model.retinalMelanopicEDI, nits * 0.32 * 0.25, accuracy: 1e-9)
    }

    /// What the sampler saw last says nothing once the thermostat is off.
    func testAnOldScreenSampleIsNotUsed() {
        let model = makeModel()
        model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
        func medi() -> Double { model.lastDisplayPlans[1]?.estimatedScreenMEDI ?? 0 }
        tick(model, at: at(12))
        let guessed = medi()
        model.thermostatEnabled = true
        XCTAssertEqual(medi(), guessed * 0.9 / 0.25, accuracy: 0.01)
        model.thermostatEnabled = false
        XCTAssertEqual(medi(), guessed, accuracy: 1e-9)
    }

    func testTheSpectralReadingIsTheMainDisplays() {
        let model = makeModel(displays: [display(1), display(2)])
        tick(model, at: at(12))
        XCTAssertEqual(model.spectralReading.mDER, 1, accuracy: 1e-9)
        XCTAssertEqual(model.spectralReading.melanopicCut, 0, accuracy: 1e-9)
        XCTAssertEqual(model.spectralReading.rodCut, 0, accuracy: 1e-9)
        tick(model, at: at(23, 30))
        let night = model.spectralReading
        XCTAssertLessThan(night.mDER, 0.4); XCTAssertGreaterThan(night.melanopicCut, 0.8)
        model.displayManager.setPinnedTrueColor(true, for: "uuid-2")
        tick(model, at: at(23, 30))
        XCTAssertEqual(model.spectralReading, night, "the second display isn't the one being read")
        model.displayManager.setPinnedTrueColor(true, for: "uuid-1")
        tick(model, at: at(23, 30))
        XCTAssertEqual(model.spectralReading.melanopicCut, 0, accuracy: 1e-9)
    }

    // MARK: - Lamps

    func testTheLampsKeepTheScheduleWhateverTheScreenShows() {
        let plain = makeModel()
        tick(plain, at: at(22, 30))
        let expected = plain.lastRoomCommand
        XCTAssertEqual(expected?.kelvin, plain.state.kelvin); XCTAssertEqual(expected?.dim, plain.state.dim)
        for (name, change) in [
            ("a pause", { $0.pausedUntil = .distantFuture }),
            ("a color app on the only display", { $0.frontmostApp = { .current } }),
            ("a color app with apertures", { $0.frontmostApp = { .current }; $0.apertureModeEnabled = true }),
            ("a peek", { $0.setPeekingTrueColor(true) }),
            ("a loupe", { $0.loupeModeEnabled = true; $0.setPeekingTrueColor(true) }),
            ("a movie", { self.putInFront(.cinema, $0) }),
        ] as [(String, (AppModel) -> Void)] {
            time = at(12)
            var sent: [RoomLightCommand] = []
            let model = makeModel { $0.sendToLamps = { command, _ in sent.append(command) } }
            tick(model, at: time)
            XCTAssertEqual(sent.map(\.kelvin), [6500])
            change(model)
            tick(model, at: at(22, 30)); tick(model, at: at(22, 30))
            XCTAssertNotEqual(model.lastDisplayPlans[1]?.target.kelvin, model.state.kelvin, name)
            XCTAssertEqual(Array(sent.dropFirst()), [expected], "\(name): the schedule's light, and only once")
        }
        // Off is off.
        tick(plain, at: at(22, 31))
        let before = plain.lastRoomCommand
        plain.enabled = false
        tick(plain, at: at(22, 45))
        XCTAssertEqual(plain.lastRoomCommand, before)
    }

    /// The arrow keys leave a preview up for as long as you like.
    func testTheLampsComeBackFromAPreviewHoweverItEnds() {
        for (name, end) in [
            ("release", { $0.endScrub() }), ("pause", { $0.pause(hours: 1) }), ("off", { $0.enabled = false }),
            ("sleep", { $0.suspendDisplays() }), ("peek", { $0.setPeekingTrueColor(true) }),
        ] as [(String, (AppModel) -> Void)] {
            for hour in [12, 21] {
                time = at(hour)
                let plain = makeModel(), model = makeModel()
                tick(plain, at: time)
                tick(model, at: at(12))
                model.scrub(to: 0.9); model.scrub(to: 1)
                if hour > 12 {
                    tick(model, at: at(hour))
                }
                XCTAssertEqual(model.lastRoomCommand?.kelvin, 1800, name)
                end(model)
                XCTAssertNil(model.preview, name)
                XCTAssertEqual(model.lastRoomCommand, plain.lastRoomCommand, "\(name) at \(hour):00")
            }
        }
    }

    func testLampsThatAreSwitchedOnHearTheLastCommand() {
        var sent = 0
        let model = makeModel { $0.sendToLamps = { _, _ in sent += 1 } }
        model.wireSubsystems()
        tick(model, at: at(13))
        XCTAssertEqual(sent, 1)
        model.roomSync.enabled = true
        XCTAssertTrue(wait(1) { sent == 2 })
    }

    // MARK: - Color apps

    func testAColorAppPausesASingleDisplayUntilAperturesAreOn() {
        let model = makeModel()
        model.frontmostApp = { .current }
        tick(model, at: at(22, 30))
        XCTAssertNotNil(model.colorAppName)
        XCTAssertFalse(model.apertureModeEnabled)
        XCTAssertFalse(model.isActive); XCTAssertTrue(model.isPaused)
        model.scrub(to: 0.9)
        XCTAssertNil(model.preview)

        // Apertures on with the app already in front.
        model.apertureModeEnabled = true
        XCTAssertTrue(model.isActive); XCTAssertFalse(model.isPaused)
        XCTAssertEqual(model.bypassedDisplayIDs, [1])
        XCTAssertEqual(model.lastDisplayPlans[1]?.target, .neutral, "the aperture shows the panel's own color")
        XCTAssertEqual(model.lastDisplayPlans[1]?.isBypassed, true)
        XCTAssertEqual(model.displayManager.displays.map(\.isColorAppBypassed), [true])
        model.scrub(to: 0.9)
        XCTAssertNil(model.preview, "color work never previews a tint")
        model.apertureModeEnabled = false
        XCTAssertFalse(model.isActive)

        // And the other way round: the app comes to the front with apertures already on.
        model.frontmostApp = { nil }
        model.apertureModeEnabled = true
        XCTAssertTrue(model.isActive); XCTAssertNil(model.colorAppName); XCTAssertEqual(model.bypassedDisplayIDs, [])
        XCTAssertEqual(model.displayManager.displays.map(\.isColorAppBypassed), [false])
        model.frontmostApp = { .current }
        tick(model, at: at(22, 31))
        XCTAssertTrue(model.isActive); XCTAssertEqual(model.bypassedDisplayIDs, [1])

        model.enabled = false
        XCTAssertEqual(model.bypassedDisplayIDs, [], "off, nothing is in true color because of an app")
    }

    func testOnlyTheDisplaysWithTheColorAppGoNeutral() throws {
        let model = makeModel(displays: [display(1), display(2), display(3)])
        model.frontmostApp = { .current }
        var asked: Set<pid_t?> = []
        model.displaysShowing = { asked.insert($0?.processIdentifier); return [1, 3] }
        for hasApertures in [false, true] {
            model.apertureModeEnabled = hasApertures
            tick(model, at: at(22, 30))
            XCTAssertTrue(model.isActive)
            XCTAssertEqual(model.bypassedDisplayIDs, [1, 3])
            XCTAssertEqual(model.displayManager.displays.map(\.isColorAppBypassed), [true, false, true])
            XCTAssertEqual(model.lastDisplayPlans[1]?.target, .neutral); XCTAssertEqual(model.lastDisplayPlans[3]?.target, .neutral)
            XCTAssertLessThan(try XCTUnwrap(model.lastDisplayPlans[2]).target.kelvin, 2700)
            model.scrub(to: 0.9)
            XCTAssertNil(model.preview, "not even on the display without the app")
        }
        XCTAssertEqual(asked, [NSRunningApplication.current.processIdentifier])

        // Its window moves to the second display.
        model.displaysShowing = { _ in [2] }
        tick(model, at: at(22, 31))
        XCTAssertEqual(model.bypassedDisplayIDs, [2])
        XCTAssertLessThan(try XCTUnwrap(model.lastDisplayPlans[1]).target.kelvin, 2700)

        // No window found, or the switch is off: every display.
        model.displaysShowing = { _ in [] }
        tick(model, at: at(22, 32))
        XCTAssertEqual(model.bypassedDisplayIDs, [1, 2, 3])
        model.displaysShowing = { _ in [2] }
        model.perDisplayBypassEnabled = false
        XCTAssertEqual(model.bypassedDisplayIDs, [1, 2, 3])
        XCTAssertTrue(model.lastDisplayPlans.values.allSatisfy { $0.target == .neutral })
    }

    /// Where the overlay draws the warm surround: on displays that are neutral and shouldn't look it.
    func testTheVeilGoesWhereTheScreenShouldStillLookWarm() throws {
        let model = makeModel(displays: [display(1), display(2)])
        model.displaysShowing = { _ in [1] }
        tick(model, at: at(23, 30))
        XCTAssertFalse(model.showsApertures); XCTAssertEqual(model.veiledDisplayIDs, [])
        model.loupeModeEnabled = true
        model.setPeekingTrueColor(true)
        XCTAssertEqual(model.veiledDisplayIDs, [1, 2], "around the loupe, wherever it goes")
        XCTAssertEqual(model.lastDisplayPlans[2]?.target, .neutral)
        model.setPeekingTrueColor(false)

        model.frontmostApp = { .current }
        model.apertureModeEnabled = true
        XCTAssertTrue(model.showsApertures); XCTAssertEqual(model.veiledDisplayIDs, [1])
        model.setPeekingTrueColor(true)
        XCTAssertTrue(model.showsApertures, "the color app keeps its aperture around a loupe"); XCTAssertEqual(model.veiledDisplayIDs, [1])
        XCTAssertLessThan(try XCTUnwrap(model.lastDisplayPlans[2]).target.kelvin, 2700, "no veil there, so its own tint stays")
        model.loupeModeEnabled = false
        XCTAssertFalse(model.showsApertures, "a plain peek shows everything"); XCTAssertEqual(model.veiledDisplayIDs, [])
        XCTAssertEqual(model.lastDisplayPlans[2]?.target, .neutral)
        model.setPeekingTrueColor(false)

        model.apertureModeEnabled = false
        model.loupeModeEnabled = true
        model.setPeekingTrueColor(true)
        XCTAssertEqual(model.veiledDisplayIDs, [2], "never a tint over a color app that has no aperture")
        model.setPeekingTrueColor(false)

        model.apertureModeEnabled = true
        model.displayManager.setPinnedTrueColor(true, for: "uuid-1")
        model.tick()
        XCTAssertEqual(model.veiledDisplayIDs, [], "pinned to true color")
    }

    // MARK: - Displays

    /// The engine falls back on the per-display targets in its options for a frame that brings none. Left in there, they would put
    /// the last warm light back at the end of every pause.
    func testAPauseHandsTheScreenBack() throws {
        let model = makeModel(displays: [display(1), display(2)])
        // The second tick finds the fade under way and leaves it alone. A third one, right after, brings what is missing.
        tick(model, at: at(22, 30))
        let first = try XCTUnwrap(model.lastDisplayPlans[2]).target, night = DisplayEngine.Target(kelvin: 1800, dim: 0.55)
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
        XCTAssertEqual(try XCTUnwrap(model.lastRenderOptions).perDisplayTargets, [:])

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
        let night = try XCTUnwrap(model.lastDisplayPlans[id]).target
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
        for thermostat in [false, true] {
            // For a new model the first look at the real displays is such a change.
            let model = makeModel(displays: known.displayManager.displays) { $0.thermostatEnabled = thermostat }
            tick(model, at: at(23, 30))
            XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[id] == model.lastDisplayPlans[id]?.target })
            model.tick()
            var frames = 0
            model.writeFrame = { _, _ in frames += 1 }
            model.screenParametersChanged()
            XCTAssertEqual(frames, 1)
        }
    }

    /// Neutral targets used to start a 1.8 s fade from neutral to neutral on every tick, all day.
    func testByDayNothingIsWritten() {
        for thermostat in [false, true] {
            var frames = 0
            let model = makeModel { $0.thermostatEnabled = thermostat; $0.writeFrame = { _, _ in frames += 1 } }
            for minute in 0 ..< 5 {
                tick(model, at: at(13, minute))
                wait(0.03)
            }
            XCTAssertEqual(frames, 0)
        }
    }

    /// The first tick with a color app in front marks its displays, and that alone brings the next tick a moment later. By then the
    /// evening has moved on by a hair, and the fade used to start over with more than twice the time.
    func testASecondTickDoesNotStretchAFade() {
        let model = makeModel(displays: [display(1), display(2)])
        model.displaysShowing = { _ in [1] }
        func target() -> DisplayEngine.Target { model.lastDisplayPlans[1]?.target ?? .neutral }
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
        // With apertures the veil goes at once, and the tint has to be there as fast.
        model.apertureModeEnabled = true
        model.frontmostApp = { .current }
        tick(model, at: time.addingTimeInterval(4))
        XCTAssertTrue(wait(5) { shown() == .neutral })
        model.frontmostApp = { nil }
        let started = Date()
        tick(model, at: time.addingTimeInterval(4))
        XCTAssertTrue(wait(5) { shown() == target() })
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.6, "0.26 s, and 0.75 for any other switch")
    }

    /// The engine only reads its options with the next frame, and at night that can be hours away.
    func testTheRenderSwitchesShowAtOnce() {
        for thermostat in [false, true] {
            var frames = 0
            let model = makeModel { $0.thermostatEnabled = thermostat }
            model.writeFrame = { _, _ in frames += 1 }
            tick(model, at: at(23, 30))
            func isAway(by distance: ClosedRange<Double>) -> Bool {
                let goal = model.lastDisplayPlans[1]?.target ?? .neutral
                return distance.contains((model.fader.shownPerDisplay[1] ?? .neutral).distance(to: goal))
            }
            // A fade goes on to its end, however close it is.
            XCTAssertTrue(wait(5) { isAway(by: 1 ... 11) })
            model.bradfordColorMathEnabled.toggle()
            XCTAssertTrue(wait(1) { isAway(by: 0 ... 0) })
            wait(0.05)
            let shown = model.fader.shownPerDisplay
            for flip in [{ $0.hardwareDimmingEnabled.toggle() }, { $0.bradfordColorMathEnabled.toggle() }] as [(AppModel) -> Void] {
                frames = 0
                flip(model)
                XCTAssertEqual(frames, 1)
                XCTAssertEqual(model.fader.shownPerDisplay, shown, "the same light, written the other way")
            }
            frames = 0
            tick(model, at: at(23, 31))
            XCTAssertEqual(frames, 0)

            model.scrub(to: 0.5)
            model.hardwareDimmingEnabled.toggle()
            XCTAssertEqual(model.lastRenderOptions?.useHardwareDimming, model.hardwareDimmingEnabled, "in a preview as well")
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
        let goal = try XCTUnwrap(model.lastDisplayPlans[id]).target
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
        model.strength = .deep
        XCTAssertTrue(model.previewCandleBreath(CandleBreathWave(cycleSeconds: 2)))
        wait(0.1)
        XCTAssertGreaterThan(try XCTUnwrap(model.fader.shownPerDisplay[id]).distance(to: XCTUnwrap(model.lastDisplayPlans[id]).target), 12)
        model.screenParametersChanged()
        wait(0.2)
        XCTAssertTrue(model.isBreathing)
        model.suspendDisplays()
    }

    /// macOS can detect a display anew under its old number, and the clock it was pacing never runs again.
    func testAClockThatHasStoppedIsReplaced() throws {
        let (model, id) = try makeModelOnARealScreen()
        func hasArrived() -> Bool { model.fader.shownPerDisplay[id] == model.lastDisplayPlans[id]?.target }
        tick(model, at: at(23, 30))
        wait(0.3)
        model.fader.cancel()
        model.screenParametersChanged()
        XCTAssertTrue(wait(1, until: hasArrived), "a fade")

        model.photonSampler.injectSampleForTesting(.darkIDE, for: id)
        model.thermostatEnabled = true
        XCTAssertTrue(wait(5, until: hasArrived))
        model.photonSampler.injectSampleForTesting(.whiteDocument, for: id)
        model.tick()
        XCTAssertTrue(model.previewCandleBreath(CandleBreathWave(cycleSeconds: 2)))
        wait(0.2)
        try XCTUnwrap(model.thermostatClock).stop(); try XCTUnwrap(model.breathClock).stop()
        wait(0.2)
        XCTAssertFalse(hasArrived()); XCTAssertTrue(model.isBreathing); XCTAssertLessThan(DisplayEngine.currentBreathMultiplier, 1)
        model.screenParametersChanged()
        XCTAssertTrue(wait(5, until: hasArrived), "the thermostat")
        XCTAssertTrue(wait(1) { DisplayEngine.currentBreathMultiplier == 1 }, "a breath"); XCTAssertFalse(model.isBreathing)
    }

    func testAPreviewKeepsPinsAndDarkroom() {
        let model = makeModel(displays: [display(1), display(2)])
        model.displayManager.setPinnedTrueColor(true, for: "uuid-2")
        tick(model, at: at(13))
        model.scrub(to: 1)
        XCTAssertEqual(model.fader.shownPerDisplay[1], DisplayEngine.Target(kelvin: 1800, dim: 0.55))
        XCTAssertEqual(model.fader.shownPerDisplay[2], .neutral, "pinned to true color")
        model.darkroomEnabled = true
        XCTAssertEqual(model.fader.shownPerDisplay[1]?.darkroomMix, 1, "no green or blue, not even for a preview")
        model.setPeekingTrueColor(true)
        XCTAssertNil(model.preview, "the note says true color, so true color it is")
        XCTAssertTrue(wait(0.9) { model.fader.shown == nil }, "0.26 s, as without the preview")
        model.scrub(to: 1)
        XCTAssertNil(model.preview)
    }

    /// A white page comes down fast and goes back up slowly. One display's page leaves the other alone.
    func testTheThermostatLeadsEachDisplayThroughItsHysteresis() throws {
        let model = makeModel(displays: [display(1), display(2)]) { $0.thermostatEnabled = true }
        model.photonSampler.injectSampleForTesting(.darkIDE, for: 1)
        model.photonSampler.injectSampleForTesting(.darkIDE, for: 2)
        tick(model, at: at(23, 30))
        XCTAssertEqual(model.lastDisplayPlans[1]?.darkContentRelief, true)
        let open = try XCTUnwrap(model.lastDisplayPlans[1]).target
        XCTAssertTrue(wait(5) { model.fader.shownPerDisplay == [1: open, 2: open] }, "the first look fades in")

        model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
        model.tick()
        let shut = try XCTUnwrap(model.lastDisplayPlans[1]).target
        XCTAssertEqual(model.lastDisplayPlans[1]?.glareClamped, true)
        XCTAssertEqual(model.thermostatHysteresis[1]?.isSettled, false)
        XCTAssertEqual(model.thermostatHysteresis[2]?.isSettled, true)
        var started = Date()
        XCTAssertTrue(wait(5) { model.thermostatHysteresis[1]?.isSettled == true })
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "0.7 s on an idle Mac")
        XCTAssertNil(model.thermostatClock, "nothing runs on at rest")
        XCTAssertEqual(model.fader.shownPerDisplay[1], shut)
        XCTAssertEqual(model.fader.shownPerDisplay[2], open)

        model.photonSampler.injectSampleForTesting(.darkIDE, for: 1)
        model.tick()
        started = Date()
        XCTAssertTrue(wait(5) { (model.fader.shownPerDisplay[1] ?? open).distance(to: shut) > 12 })
        XCTAssertGreaterThan(Date().timeIntervalSince(started), ThermostatHysteresis.releaseWait - 0.02, "it waits first")
        XCTAssertGreaterThan(try XCTUnwrap(model.fader.shownPerDisplay[1]).distance(to: open), 12, "and takes its time")

        // A peek is a look of its own: it doesn't wait, and the thermostat starts over where it lands.
        model.setPeekingTrueColor(true)
        XCTAssertTrue(wait(3) { model.fader.shown == nil })
        model.setPeekingTrueColor(false)
        XCTAssertTrue(wait(3) { model.fader.shownPerDisplay == [1: open, 2: open] })

        model.tick()
        XCTAssertEqual(Set(model.thermostatHysteresis.keys), [1, 2])
        model.displayManager.setDisplaysForTesting([display(1)])
        model.tick()
        model.tick()
        XCTAssertNil(model.thermostatHysteresis[2], "a display that is gone is forgotten")
        model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
        model.tick()
        XCTAssertNotNil(model.thermostatClock)
        model.suspendDisplays()
        XCTAssertNil(model.thermostatClock, "nothing runs on while the displays sleep")
        model.wakeDisplays()
        model.tick()
        XCTAssertFalse(model.thermostatHysteresis.isEmpty)
        model.thermostatEnabled = false
        XCTAssertTrue(model.thermostatHysteresis.isEmpty)
    }

    /// The thermostat only takes over from a fade once the fade has brought the screen to where it stands.
    func testAPageThatChangesDuringAFadeDoesNotMakeTheScreenJump() {
        let model = makeModel { $0.thermostatEnabled = true }
        model.photonSampler.injectSampleForTesting(.darkIDE, for: 1)
        tick(model, at: at(23, 30))
        wait(0.3)
        var last = model.fader.shownPerDisplay[1] ?? .neutral, biggest = 0.0
        model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
        model.tick()
        XCTAssertTrue(wait(5) {
            let shown = model.fader.shownPerDisplay[1] ?? .neutral
            biggest = max(biggest, shown.distance(to: last))
            last = shown
            return shown == model.lastDisplayPlans[1]?.target
        })
        XCTAssertLessThan(biggest, 250, "about 50 a frame, and over 290 when the thermostat cuts in")
    }

    // MARK: - Candle breath

    func testABreathDipsAndEndsOnFullBrightness() throws {
        let model = makeModel()
        let wave = CandleBreathWave(cycleSeconds: 0.3)
        XCTAssertTrue(model.previewCandleBreath(wave))
        XCTAssertTrue(model.isBreathing)
        var levels: [Double] = []
        XCTAssertTrue(wait(5) {
            levels.append(DisplayEngine.currentBreathMultiplier)
            return !model.isBreathing
        })
        XCTAssertEqual(DisplayEngine.currentBreathMultiplier, 1); XCTAssertNil(model.breathClock, "nothing runs on at rest")
        XCTAssertEqual(try XCTUnwrap(levels.min()), 0.86, accuracy: 0.02)
        // `DisplayEngine.setBreath` skips a change under 0.0005. Whole steps of 0.001 always get through, down to the last.
        for level in levels {
            XCTAssertEqual(level * 1000, (level * 1000).rounded(), accuracy: 1e-9)
        }
    }

    func testABreathThatIsCutShortEasesOut() {
        func startBreath() -> AppModel {
            let model = makeModel()
            model.previewCandleBreath(CandleBreathWave(cycleSeconds: 2))
            XCTAssertTrue(wait(5) { DisplayEngine.currentBreathMultiplier < 0.88 })
            return model
        }
        for interrupt in [
            { $0.setPeekingTrueColor(true) }, { $0.pause(hours: 1) }, { $0.scrub(to: 0.9) },
            { $0.wakeDisplays() }, // as after unplugging a display, which may be the one that paced the breath
        ] as [(AppModel) -> Void] {
            let model = startBreath()
            let before = DisplayEngine.currentBreathMultiplier
            interrupt(model)
            XCTAssertFalse(model.isBreathing)
            XCTAssertEqual(DisplayEngine.currentBreathMultiplier, before, accuracy: 0.005, "no snap")
            var levels = [before]
            let started = Date()
            XCTAssertTrue(wait(3) {
                levels.append(DisplayEngine.currentBreathMultiplier)
                return levels.last == 1
            })
            XCTAssertTrue((0.25 ... 1).contains(Date().timeIntervalSince(started)), "0.3 s on an idle Mac")
            XCTAssertTrue(zip(levels, levels.dropFirst()).allSatisfy { $0 <= $1 }, "up all the way")
        }

        // Dragging on doesn't hold it where it was.
        let dragged = startBreath()
        XCTAssertTrue(wait(1) {
            dragged.scrub(to: 0.9)
            return DisplayEngine.currentBreathMultiplier == 1
        })

        // Asked for again before the screen is all the way back up: it starts from there.
        let again = startBreath()
        again.cancelCandleBreath()
        wait(0.05)
        let level = DisplayEngine.currentBreathMultiplier
        XCTAssertTrue(again.previewCandleBreath(CandleBreathWave(cycleSeconds: 2)))
        XCTAssertTrue(again.isBreathing)
        XCTAssertTrue(wait(1) { DisplayEngine.currentBreathMultiplier != level })
        XCTAssertLessThan(DisplayEngine.currentBreathMultiplier, 0.95, "a wave that starts over at full brightness would be at 1")

        again.suspendDisplays()
        XCTAssertFalse(again.isBreathing); XCTAssertEqual(DisplayEngine.currentBreathMultiplier, 1, "nobody sees a dark display snap")
    }

    func testTheBreathCommandPlaysOrSaysWhyNot() throws {
        let breath = try XCTUnwrap(CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://breath"))))
        func answer(_ prepare: (AppModel) -> Void) -> String? {
            var notes: [HUDMessage] = []
            let model = makeModel(prepare: prepare)
            model.showNote = { note, _ in notes.append(note) }
            model.handleCommand(breath)
            defer { model.suspendDisplays() }
            XCTAssertEqual(notes.isEmpty, model.isBreathing, "either it plays or it says why not")
            return notes.first?.subtitle
        }
        XCTAssertNil(answer { _ in })
        XCTAssertEqual(answer { $0.reduceMotion = { true } }, "Off while Reduce Motion is on")
        XCTAssertEqual(answer { $0.enabled = false }, "Ember is off or paused")
        XCTAssertEqual(answer { $0.pause(hours: 1) }, "Ember is off or paused")
        XCTAssertEqual(answer { $0.setPeekingTrueColor(true) }, "Not while true color is showing")
        for hasApertures in [false, true] {
            let reason = answer { $0.apertureModeEnabled = hasApertures; $0.frontmostApp = { .current }; $0.tick() }
            XCTAssertEqual(reason, "Not while true color is showing")
        }
        XCTAssertEqual(DisplayEngine.currentBreathMultiplier, 1)
    }

    func testBedtimeBreathesOnceADay() {
        func bedtime(_ prepare: (AppModel) -> Void) -> (breathes: Bool, note: HUDMessage?) {
            var note: HUDMessage?
            time = at(22)
            let model = makeModel(prepare: prepare)
            model.showNote = { message, _ in note = message }
            tick(model, at: at(23, 0, 2))
            defer { model.suspendDisplays() }
            return (model.isBreathing, note)
        }
        XCTAssertTrue(bedtime { _ in }.breathes)
        for (name, obstacle) in [
            ("switched off", { $0.rhythm.windDownCueEnabled = false }), ("preview", { $0.scrub(to: 0.9) }),
            ("peek", { $0.setPeekingTrueColor(true) }), ("pause", { $0.pausedUntil = .distantFuture }),
            ("color app", { $0.frontmostApp = { .current } }), ("app profile", { self.putInFront(.reading, $0) }),
        ] as [(String, (AppModel) -> Void)] {
            let result = bedtime(obstacle)
            XCTAssertFalse(result.breathes, name); XCTAssertNil(result.note, name)
        }
        let still = bedtime { $0.reduceMotion = { true } }
        XCTAssertFalse(still.breathes)
        XCTAssertEqual(still.note, HUDMessage(title: "BEDTIME", subtitle: "11:00 PM"), "a quiet note in place of the motion")

        time = at(22)
        let model = makeModel()
        tick(model, at: at(22, 59, 58))
        XCTAssertFalse(model.isBreathing)
        tick(model, at: at(23))
        XCTAssertTrue(model.isBreathing)
        model.cancelCandleBreath()
        tick(model, at: at(23, 0, 4))
        XCTAssertFalse(model.isBreathing, "once is enough")
        tick(model, at: at(23, 0, 1, day: 1))
        XCTAssertTrue(model.isBreathing)
        model.suspendDisplays()
    }

    // MARK: - Loupe

    func testTheLoupeIsOptInAndEndsWithThePeek() throws {
        let defaults = makeDefaults()
        let model = makeModel(defaults: defaults)
        XCTAssertFalse(model.loupeModeEnabled)
        model.setPeekingTrueColor(true)
        XCTAssertFalse(model.isLoupeActive, "holding the key is a plain peek")
        model.setPeekingTrueColor(false)

        func send(_ command: String) throws {
            try model.handleCommand(XCTUnwrap(CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://\(command)")))))
        }
        var notes: [String] = []
        model.showNote = { note, _ in notes.append(note.title) }
        try send("loupe")
        XCTAssertEqual(notes, ["LOUPE ON"])
        XCTAssertTrue(model.loupeModeEnabled); XCTAssertFalse(model.isLoupeActive)
        XCTAssertTrue(AppModel(defaults: defaults).loupeModeEnabled)
        model.setPeekingTrueColor(true)
        XCTAssertTrue(model.isLoupeActive)
        model.suspendDisplays()
        XCTAssertFalse(model.peekingTrueColor); XCTAssertFalse(model.isLoupeActive)
        model.wakeDisplays()
        XCTAssertFalse(model.isLoupeActive)
        try send("loupe?on=true")
        XCTAssertTrue(model.loupeModeEnabled)
        try send("loupe?on=false")
        XCTAssertFalse(model.loupeModeEnabled)
        XCTAssertFalse(AppModel(defaults: defaults).loupeModeEnabled)
    }

    // MARK: - Quit

    /// No tick comes after Quit to put things right. With a peek, a breath or the thermostat still at work, the fade wouldn't get to
    /// true color and the exit would snap the rest.
    func testQuitHandsEverythingBack() {
        for (name, start) in [
            ("peek", { $0.loupeModeEnabled = true; $0.setPeekingTrueColor(true) }),
            ("breath", { XCTAssertTrue($0.previewCandleBreath(CandleBreathWave(cycleSeconds: 2))) }),
            ("thermostat", { $0.photonSampler.injectSampleForTesting(.darkIDE, for: 1); $0.tick() }),
        ] as [(String, (AppModel) -> Void)] {
            var exits = 0
            let model = makeModel { $0.thermostatEnabled = true; $0.terminate = { exits += 1 } }
            model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
            tick(model, at: at(23, 30))
            XCTAssertTrue(wait(5) { model.fader.shownPerDisplay[1] == model.lastDisplayPlans[1]?.target }, name)
            start(model)
            wait(0.5)
            model.quit()
            XCTAssertFalse(model.peekingTrueColor, name); XCTAssertFalse(model.isLoupeActive, name)
            wait(0.2)
            model.tick()
            XCTAssertTrue(wait(3) { exits > 0 }, name)
            XCTAssertNil(model.fader.shown, name); XCTAssertEqual(DisplayEngine.currentBreathMultiplier, 1, name)
            XCTAssertTrue(wait(3) { exits == 2 }, "once more, in case the fade got stuck")
        }

        var lamps: [(kelvin: Double, immediate: Bool)] = []
        let previewing = makeModel { $0.sendToLamps = { lamps.append(($0.kelvin, $1)) }; $0.terminate = {} }
        tick(previewing, at: at(12))
        previewing.scrub(to: 1)
        previewing.quit()
        XCTAssertEqual(lamps.map(\.kelvin), [6500, 1800, 6500]); XCTAssertEqual(lamps.map(\.immediate), [false, false, true])
    }

    // MARK: - Status

    /// What `ember status` opens with.
    func testTheStatusFileSaysWhatEmberIsDoing() throws {
        func status(_ change: (AppModel) -> Void = { _ in }) throws -> CommandBridge.StatusSnapshot {
            var written: CommandBridge.StatusSnapshot?
            let model = makeModel { $0.writeStatus = { written = $0 } }
            model.ambientSensor.ingestSpectralSample(.from(lux: 20, cctKelvin: 2700))
            tick(model, at: at(23, 30))
            change(model)
            return try XCTUnwrap(written)
        }
        let on = try status(), off = try status { $0.enabled = false }, paused = try status { $0.pause(hours: 1) }
        let red = try status { $0.darkroomEnabled = true; $0.strength = .deep }
        XCTAssertEqual([on, off, paused, red].map(\.enabled), [true, false, true, true])
        XCTAssertEqual([on, off, paused, red].map(\.active), [true, false, false, true])
        XCTAssertEqual([on, off, paused, red].map(\.paused), [false, false, true, false])
        XCTAssertEqual([on, off, paused, red].map(\.darkroom), [false, false, false, true])
        XCTAssertEqual([on.strength, red.strength], ["standard", "deep"])
        XCTAssertEqual(on.roomCCT, 2700)
    }

    func testTheStatusFileHasEveryReading() throws {
        var written: CommandBridge.StatusSnapshot?
        let model = makeModel(displays: [display(1), display(2), display(3)]) {
            $0.displayManager.setPinnedTrueColor(true, for: "uuid-2")
            $0.thermostatEnabled = true
            $0.apertureModeEnabled = true
            $0.loupeModeEnabled = true
            $0.writeStatus = { written = $0 }
        }
        model.photonSampler.injectSampleForTesting(.whiteDocument, for: 1)
        model.photonSampler.injectSampleForTesting(.darkIDE, for: 3)
        model.ambientSensor.ingestSample(1)
        live(model, from: at(7, 30, day: 1), to: at(23, 30, day: 1), every: 300)
        model.handleCommand(.status)

        let url = temporaryFile()
        try CommandBridge.writeStatus(XCTUnwrap(written), to: url)
        let status = try CommandBridge.readStatus(from: url)
        XCTAssertEqual(status.updatedAt, time)
        XCTAssertEqual(status.screenAccess, model.photonSampler.hasPermission)
        XCTAssertEqual(status.thermostatEnabled, true); XCTAssertEqual(status.apertureEnabled, true)
        XCTAssertEqual(status.loupeEnabled, true); XCTAssertEqual(status.dawnBoostEnabled, true)
        XCTAssertEqual(status.prcZone, "phaseDelay")
        XCTAssertEqual(try XCTUnwrap(status.sleepPressure), 0.55, accuracy: 0.03, "0.62 at bedtime, and half an hour of sleep")
        XCTAssertEqual(try XCTUnwrap(status.estimatedDLMOHour), 20.7, accuracy: 1.25)
        XCTAssertTrue((0 ... 50).contains(try XCTUnwrap(status.morningLightScore)))
        XCTAssertTrue((50 ... 100).contains(try XCTUnwrap(status.eveningLightScore)))
        XCTAssertNil(status.dlmoDriftMinutesPerDay, "two nights are no trend")
        XCTAssertTrue((50 ... 100).contains(try XCTUnwrap(status.melanopicCutPercent)))
        XCTAssertTrue((50 ... 100).contains(try XCTUnwrap(status.rodCutPercent)))
        let displays = try XCTUnwrap(status.displays)
        XCTAssertEqual(displays.map(\.id), ["uuid-1", "uuid-2", "uuid-3"])
        XCTAssertEqual(displays.map(\.name), ["Display 1", "Display 2", "Display 3"])
        XCTAssertEqual(displays.map(\.pinnedTrueColor), [false, true, false])
        XCTAssertEqual(displays.map(\.glareClamped), [true, false, false])
        XCTAssertEqual(displays.map(\.darkContentRelief), [false, false, true])
        XCTAssertLessThan(try XCTUnwrap(displays[0].kelvin), 1801); XCTAssertEqual(displays[1].kelvin, 6500)
        XCTAssertLessThan(try XCTUnwrap(displays[0].dim), 0.55); XCTAssertEqual(displays[1].dim, 1)
        XCTAssertGreaterThan(try XCTUnwrap(displays[1].screenMEDI), try XCTUnwrap(displays[0].screenMEDI))

        // The command line tool that ships in the app, on that file.
        for (command, expected) in [
            ("twin", ["Body clock    Light now shifts you later", "Sleep need", "Morning", "Evening"]),
            ("spectrum", ["Room", "Melanopic cut", "Rod cut"]),
            ("displays", ["Display 1", "Display 2               6500 K · 100%"]),
        ] {
            let output = try emberCLI(command, status: url)
            for text in expected {
                XCTAssertTrue(output.contains(text), "ember \(command): \(output)")
            }
        }

        live(model, from: time, to: at(12, day: 6), every: 1800)
        model.handleCommand(.status)
        XCTAssertEqual(try XCTUnwrap(written?.dlmoDriftMinutesPerDay), 0, accuracy: 30)
    }

    /// Written when a reading moves or a switch flips, and not on every tick.
    func testTheStatusFileIsOnlyRewrittenForNews() {
        var writes = 0
        let model = makeModel { $0.writeStatus = { _ in writes += 1 } }
        model.ambientSensor.ingestSample(40)
        tick(model, at: at(23, 30))
        XCTAssertEqual(writes, 1)
        tick(model, at: at(23, 30, 4))
        XCTAssertEqual(writes, 1)
        for (name, change) in [
            ("loupe", { $0.loupeModeEnabled = true }), ("aperture", { $0.apertureModeEnabled = true }),
            ("dawn boost", { $0.dawnBoostEnabled = false }), ("thermostat", { $0.thermostatEnabled = true }),
            ("pin", { $0.displayManager.setPinnedTrueColor(true, for: "uuid-1"); $0.tick() }), ("pause", { $0.pause(hours: 1) }),
        ] as [(String, (AppModel) -> Void)] {
            writes = 0
            change(model)
            XCTAssertEqual(writes, 1, name)
        }
        // A request always gets an answer: `ember status` waits for the file to change.
        writes = 0
        model.handleCommand(.status)
        XCTAssertEqual(writes, 1)

        // A video with the thermostat on changes the light of the screen all the time, and hardly any of that is news.
        let playing = makeModel { $0.thermostatEnabled = true; $0.writeStatus = { _ in writes += 1 } }
        writes = 0
        for frame in 0 ..< 600 {
            let light = 0.4 + 0.1 * sin(Double(frame) / 7)
            playing.photonSampler.injectSampleForTesting(ScreenLuminanceSample(
                meanLinearR: light, meanLinearG: light, meanLinearB: light, brightPixelFraction: 0.3, glareScore: light
            ), for: 1)
            tick(playing, at: at(13).addingTimeInterval(Double(frame)))
        }
        XCTAssertLessThan(writes, 120, "one sample in five at most, and nearly all of them by whole lux")
    }

    func testAStatusRequestGetsTheLightAsItIs() throws {
        var written: [CommandBridge.StatusSnapshot] = []
        let model = makeModel { $0.writeStatus = { written.append($0) } }
        model.ambientSensor.ingestSample(10)
        tick(model, at: at(15))
        let before = try XCTUnwrap(written.last)
        model.ambientSensor.ingestSample(1000)
        model.handleCommand(.status)
        XCTAssertGreaterThan(try XCTUnwrap(written.last?.retinalMelanopicEDI), try XCTUnwrap(before.retinalMelanopicEDI) + 50)

        // Over SSH, hours after the displays went to sleep.
        model.suspendDisplays()
        time = at(23, 30)
        model.handleCommand(.status)
        let asleep = try XCTUnwrap(written.last)
        XCTAssertEqual(asleep.updatedAt, time)
        XCTAssertEqual(asleep.phase, "night"); XCTAssertEqual(asleep.kelvin, 1800); XCTAssertEqual(asleep.dim, 0.55, accuracy: 1e-9)
        XCTAssertEqual(asleep.prcZone, "phaseDelay"); XCTAssertEqual(try XCTUnwrap(asleep.sleepPressure), 0.55, accuracy: 0.03)
        XCTAssertNil(asleep.roomLux); XCTAssertNil(asleep.roomCCT); XCTAssertNil(asleep.retinalMelanopicEDI)
        XCTAssertNil(asleep.melanopicCutPercent); XCTAssertNil(asleep.rodCutPercent)
        XCTAssertEqual(asleep.displays?.map(\.name), ["Display 1"]); XCTAssertNil(asleep.displays?.first?.kelvin)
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

    /// Ticks as the app does. Ends on `end` exactly.
    private func live(_ model: AppModel, from start: Date, to end: Date, every seconds: TimeInterval = 60) {
        for now in stride(from: start, to: end, by: seconds) {
            tick(model, at: now)
        }
        tick(model, at: end)
    }

    private func recorded(_ model: AppModel, _ seconds: KeyPath<HourBucket, Double>) -> Double {
        model.ledger.buckets.reduce(0) { $0 + $1[keyPath: seconds] }
    }

    private func putInFront(_ preset: OpticalAppProfile.Preset, _ model: AppModel) {
        model.contextMonitor.appProfiles = [OpticalAppProfile(bundleID: hostID, appName: "Host", look: .preset(preset))]
        model.contextMonitor.refreshCinemaState(frontmostApp: .current)
    }

    /// Fades, breaths and the thermostat all run on the main run loop.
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

    private func temporaryFile() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AppModelIntegration-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("file.json")
    }

    /// A place on this Mac's own meridian, so that the sun rises around 6:00 and sets around 18:00. With location access denied Ember
    /// takes Brunswick, GA instead, which is close enough in the Americas only.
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
        store: CircadianLedgerStore = .disabled,
        isSetUp: Bool = true,
        isLicensed: Bool = true,
        displays: [ManagedDisplay]? = nil,
        prepare: (AppModel) -> Void = { _ in }
    ) -> AppModel {
        let defaults = defaults ?? makeDefaults()
        defaults.set(isSetUp, forKey: "didShowSetup")
        let model = AppModel(
            defaults: defaults, licenseLocked: !isLicensed, clock: { [unowned self] in self.time }, ledgerStore: store
        )
        model.frontmostApp = { nil }
        model.reduceMotion = { false }
        model.secondsSinceInput = { .infinity }
        model.displayManager.setDisplaysForTesting(displays ?? [display(1)])
        model.addColorApp(bundleID: hostID, name: "Host")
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
            primaries: .sRGB, override: DisplayProfileOverride(), isColorAppBypassed: false
        )
    }

    private func emberCLI(_ command: String, status: URL) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [try XCTUnwrap(Bundle.main.url(forResource: "ember-cli", withExtension: nil)).path, command]
        process.environment = ["EMBER_STATUS_FILE": status.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }
}
