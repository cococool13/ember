@testable import Ember
import XCTest

final class ContextAndRhythmTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return c
    }

    private func makeDate(year: Int = 2026, month: Int = 11, day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.cohen.ember.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    // MARK: - ContextMonitor.resolveOverride

    func testCameraSafeWinsOverCinemaInEveningAndNight() {
        for phase in [Phase.evening, .night] {
            let result = ContextMonitor.resolveOverride(
                cameraActive: true,
                cameraSafeEnabled: true,
                cinemaApp: "IINA",
                cinemaModeEnabled: true,
                currentPhase: phase
            )
            XCTAssertEqual(result, .cameraSafe)
            XCTAssertEqual(result.target, DisplayEngine.Target(kelvin: 4200, dim: 0.86))
            XCTAssertEqual(result.label, "Camera-safe")
        }
    }

    func testCinemaActivatesInEveningAndNightWhenCameraInactive() {
        for phase in [Phase.evening, .night] {
            let result = ContextMonitor.resolveOverride(
                cameraActive: false,
                cameraSafeEnabled: true,
                cinemaApp: "IINA",
                cinemaModeEnabled: true,
                currentPhase: phase
            )
            XCTAssertEqual(result, .cinema(appName: "IINA"))
            XCTAssertEqual(result.target, DisplayEngine.Target(kelvin: 5200, dim: 0.94))
            XCTAssertEqual(result.label, "Cinema · IINA")
        }
    }

    func testNeitherOverrideActivatesDuringMorningOrDay() {
        for phase in [Phase.morning, .day] {
            let cameraResult = ContextMonitor.resolveOverride(
                cameraActive: true,
                cameraSafeEnabled: true,
                cinemaApp: "VLC",
                cinemaModeEnabled: true,
                currentPhase: phase
            )
            XCTAssertEqual(cameraResult, .none)
            XCTAssertNil(cameraResult.target)
            XCTAssertNil(cameraResult.label)
        }
    }

    func testTogglesDisableContextOverridesCleanly() {
        let cameraDisabledFallsBackToCinema = ContextMonitor.resolveOverride(
            cameraActive: true,
            cameraSafeEnabled: false,
            cinemaApp: "Infuse",
            cinemaModeEnabled: true,
            currentPhase: .night
        )
        XCTAssertEqual(cameraDisabledFallsBackToCinema, .cinema(appName: "Infuse"))

        let bothDisabled = ContextMonitor.resolveOverride(
            cameraActive: true,
            cameraSafeEnabled: false,
            cinemaApp: "Infuse",
            cinemaModeEnabled: false,
            currentPhase: .night
        )
        XCTAssertEqual(bothDisabled, .none)

        let cinemaDisabledOnly = ContextMonitor.resolveOverride(
            cameraActive: false,
            cameraSafeEnabled: true,
            cinemaApp: "QuickTime Player",
            cinemaModeEnabled: false,
            currentPhase: .evening
        )
        XCTAssertEqual(cinemaDisabledOnly, .none)
    }

    func testFullscreenWindowThreshold() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertTrue(ContextMonitor.isWindowFullscreen(screen, on: [screen]))
        XCTAssertTrue(ContextMonitor.isWindowFullscreen(CGRect(x: 0, y: 0, width: 1920, height: 1026), on: [screen]))
        XCTAssertFalse(ContextMonitor.isWindowFullscreen(CGRect(x: 0, y: 0, width: 1920, height: 900), on: [screen]))
    }

    @MainActor
    func testContextMonitorPersistsPreferences() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let monitor = ContextMonitor(defaults: defaults)
        XCTAssertTrue(monitor.cameraSafeEnabled)
        XCTAssertTrue(monitor.cinemaModeEnabled)
        XCTAssertFalse(monitor.syncMacAppearance)
        XCTAssertEqual(monitor.activeOverride, .none)

        monitor.cameraSafeEnabled = false
        monitor.cinemaModeEnabled = false
        monitor.syncMacAppearance = true

        let reloaded = ContextMonitor(defaults: defaults)
        XCTAssertFalse(reloaded.cameraSafeEnabled)
        XCTAssertFalse(reloaded.cinemaModeEnabled)
        XCTAssertTrue(reloaded.syncMacAppearance)
    }

    // MARK: - VideoApps

    func testVideoAppsMatching() {
        let expected = [
            "com.colliderli.iina",
            "org.videolan.vlc",
            "com.apple.QuickTimePlayerX",
            "com.apple.TV",
            "com.firecore.infuse",
            "tv.plex.desktop",
            "com.eltima.elmedia6",
        ]
        for id in expected {
            XCTAssertTrue(VideoApps.isVideoPlayer(id), "Expected \(id) to match VideoApps")
        }
        XCTAssertFalse(VideoApps.isVideoPlayer("com.apple.Safari"))
        XCTAssertFalse(VideoApps.isVideoPlayer("com.apple.Photos"))
        XCTAssertFalse(VideoApps.isVideoPlayer(nil))
    }

    // MARK: - WeekendSchedule

    func testWeekendScheduleAppliesOnSaturdayAndNotWednesday() {
        let weekdayWake = ClockTime(hour: 7, minute: 0)
        let weekdayBed = ClockTime(hour: 23, minute: 0)
        // 2026-11-28 is Saturday, 2026-11-25 is Wednesday
        let saturday = makeDate(year: 2026, month: 11, day: 28)
        let wednesday = makeDate(year: 2026, month: 11, day: 25)

        var schedule = WeekendSchedule()
        XCTAssertEqual(schedule.wake, ClockTime(hour: 8, minute: 30))
        XCTAssertEqual(schedule.bed, ClockTime(hour: 0, minute: 0))

        // Disabled: Saturday uses weekday times
        let disabledSat = schedule.effectiveTimes(
            on: saturday,
            weekdayWake: weekdayWake,
            weekdayBed: weekdayBed,
            calendar: calendar
        )
        XCTAssertEqual(disabledSat.wake, weekdayWake)
        XCTAssertEqual(disabledSat.bed, weekdayBed)

        // Enabled: Saturday uses weekend times, Wednesday stays on weekday times
        schedule.enabled = true
        let enabledSat = schedule.effectiveTimes(
            on: saturday,
            weekdayWake: weekdayWake,
            weekdayBed: weekdayBed,
            calendar: calendar
        )
        XCTAssertEqual(enabledSat.wake, ClockTime(hour: 8, minute: 30))
        XCTAssertEqual(enabledSat.bed, ClockTime(hour: 0, minute: 0))

        let enabledWed = schedule.effectiveTimes(
            on: wednesday,
            weekdayWake: weekdayWake,
            weekdayBed: weekdayBed,
            calendar: calendar
        )
        XCTAssertEqual(enabledWed.wake, weekdayWake)
        XCTAssertEqual(enabledWed.bed, weekdayBed)
    }

    // MARK: - TravelShiftPlan

    func testTravelShiftEastwardConvergence() {
        let start = makeDate(year: 2026, month: 11, day: 10)
        let plan = TravelShiftPlan(destinationName: "London", offsetHours: 6.0, startDate: start)

        XCTAssertEqual(plan.totalDays, 4)

        let day0 = start
        let day1 = makeDate(year: 2026, month: 11, day: 11)
        let day2 = makeDate(year: 2026, month: 11, day: 12)
        let day3 = makeDate(year: 2026, month: 11, day: 13)
        let day4 = makeDate(year: 2026, month: 11, day: 14)

        XCTAssertEqual(plan.shiftMinutes(on: day0, calendar: calendar), 360)
        XCTAssertEqual(plan.dayIndex(on: day0, calendar: calendar), 1)
        XCTAssertFalse(plan.isComplete(on: day0, calendar: calendar))

        XCTAssertEqual(plan.shiftMinutes(on: day1, calendar: calendar), 270)
        XCTAssertEqual(plan.dayIndex(on: day1, calendar: calendar), 2)

        XCTAssertEqual(plan.shiftMinutes(on: day2, calendar: calendar), 180)
        XCTAssertEqual(plan.dayIndex(on: day2, calendar: calendar), 3)

        XCTAssertEqual(plan.shiftMinutes(on: day3, calendar: calendar), 90)
        XCTAssertEqual(plan.dayIndex(on: day3, calendar: calendar), 4)
        XCTAssertFalse(plan.isComplete(on: day3, calendar: calendar))

        XCTAssertEqual(plan.shiftMinutes(on: day4, calendar: calendar), 0)
        XCTAssertEqual(plan.dayIndex(on: day4, calendar: calendar), 4)
        XCTAssertTrue(plan.isComplete(on: day4, calendar: calendar))
    }

    func testTravelShiftWestwardConvergenceAndMidnightWrap() {
        let start = makeDate(year: 2026, month: 11, day: 10)
        let plan = TravelShiftPlan(destinationName: "San Francisco", offsetHours: -9.0, startDate: start)

        XCTAssertEqual(plan.totalDays, 6)

        let day0 = start
        let day3 = makeDate(year: 2026, month: 11, day: 13)
        let day6 = makeDate(year: 2026, month: 11, day: 16)

        XCTAssertEqual(plan.shiftMinutes(on: day0, calendar: calendar), -540)
        XCTAssertEqual(plan.shiftMinutes(on: day3, calendar: calendar), -270)
        XCTAssertEqual(plan.shiftMinutes(on: day6, calendar: calendar), 0)
        XCTAssertTrue(plan.isComplete(on: day6, calendar: calendar))

        // Wrap-around across midnight: 07:00 - 9h = 22:00, 23:00 - 9h = 14:00
        let wake = ClockTime(hour: 7, minute: 0)
        let bed = ClockTime(hour: 23, minute: 0)
        let adjustedDay0 = plan.adjustedTimes(on: day0, wake: wake, bed: bed, calendar: calendar)
        XCTAssertEqual(adjustedDay0.wake, ClockTime(hour: 22, minute: 0))
        XCTAssertEqual(adjustedDay0.bed, ClockTime(hour: 14, minute: 0))

        // Eastward wrap-around across midnight: 23:00 + 3h = 02:00
        let eastPlan = TravelShiftPlan(destinationName: "Paris", offsetHours: 6.0, startDate: start)
        let day2 = makeDate(year: 2026, month: 11, day: 12) // +180 min
        let adjustedEast = eastPlan.adjustedTimes(on: day2, wake: wake, bed: bed, calendar: calendar)
        XCTAssertEqual(adjustedEast.wake, ClockTime(hour: 10, minute: 0))
        XCTAssertEqual(adjustedEast.bed, ClockTime(hour: 2, minute: 0))
    }

    func testTravelShiftClampsExtremeOffsets() {
        let start = makeDate(year: 2026, month: 11, day: 10)
        let plan = TravelShiftPlan(destinationName: "Far", offsetHours: 18.0, startDate: start)
        XCTAssertEqual(plan.offsetHours, 12.0)
        XCTAssertEqual(plan.totalDays, 8)
    }

    // MARK: - WindDownCue

    func testWindDownCueMinutesBeforeBed() {
        let plan = Schedule.plan(
            wake: ClockTime(hour: 7, minute: 0),
            bed: ClockTime(hour: 23, minute: 0),
            sunrise: nil,
            sunset: nil,
            calendar: calendar
        )
        // awakeMinutes = 960
        XCTAssertNil(WindDownCue.minutesBeforeBed(elapsed: 929.0, plan: plan))
        XCTAssertEqual(WindDownCue.minutesBeforeBed(elapsed: 930.0, plan: plan), 30)
        XCTAssertEqual(WindDownCue.minutesBeforeBed(elapsed: 945.0, plan: plan), 15)
        XCTAssertEqual(WindDownCue.minutesBeforeBed(elapsed: 959.5, plan: plan), 1)
        XCTAssertNil(WindDownCue.minutesBeforeBed(elapsed: 960.0, plan: plan))
        XCTAssertNil(WindDownCue.minutesBeforeBed(elapsed: 965.0, plan: plan))
    }

    func testWindDownCueBedtimeBreathWindow() {
        let plan = Schedule.plan(
            wake: ClockTime(hour: 7, minute: 0),
            bed: ClockTime(hour: 23, minute: 0),
            sunrise: nil,
            sunset: nil,
            calendar: calendar
        )
        XCTAssertFalse(WindDownCue.isBedtimeBreathWindow(elapsed: 959.9, plan: plan))
        XCTAssertTrue(WindDownCue.isBedtimeBreathWindow(elapsed: 960.0, plan: plan))
        XCTAssertTrue(WindDownCue.isBedtimeBreathWindow(elapsed: 960.0 + 3.0 / 60.0, plan: plan))
        XCTAssertTrue(WindDownCue.isBedtimeBreathWindow(elapsed: 960.0 + 5.0 / 60.0, plan: plan))
        XCTAssertFalse(WindDownCue.isBedtimeBreathWindow(elapsed: 960.0 + 6.0 / 60.0, plan: plan))
    }

    // MARK: - CircadianRhythm persistence & scheduling

    @MainActor
    func testCircadianRhythmPersistenceAndTimezoneJump() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rhythm = CircadianRhythm(defaults: defaults)
        XCTAssertFalse(rhythm.weekend.enabled)
        XCTAssertNil(rhythm.travelPlan)
        XCTAssertTrue(rhythm.windDownCueEnabled)
        XCTAssertNil(rhythm.detectedTimezoneJumpHours)

        let start = makeDate(year: 2026, month: 11, day: 10)
        rhythm.weekend = WeekendSchedule(enabled: true, wakeMinutes: 9 * 60, bedMinutes: 30)
        rhythm.windDownCueEnabled = false
        rhythm.startTravelShift(destination: "Tokyo", offsetHours: 9.0, startDate: start)

        let reloaded = CircadianRhythm(defaults: defaults)
        XCTAssertEqual(reloaded.weekend, WeekendSchedule(enabled: true, wakeMinutes: 9 * 60, bedMinutes: 30))
        XCTAssertEqual(reloaded.travelPlan?.destinationName, "Tokyo")
        XCTAssertEqual(reloaded.travelPlan?.offsetHours, 9.0)
        XCTAssertFalse(reloaded.windDownCueEnabled)

        reloaded.clearTravelShift()
        XCTAssertNil(reloaded.travelPlan)

        let afterClear = CircadianRhythm(defaults: defaults)
        XCTAssertNil(afterClear.travelPlan)

        // Timezone jump detection
        let (tzDefaults, tzSuite) = makeIsolatedDefaults()
        defer { tzDefaults.removePersistentDomain(forName: tzSuite) }
        let tzRhythm = CircadianRhythm(defaults: tzDefaults)

        let utcMinus5 = TimeZone(secondsFromGMT: -5 * 3600) ?? .current
        let utcMinus4 = TimeZone(secondsFromGMT: -4 * 3600) ?? .current
        let utcPlus1 = TimeZone(secondsFromGMT: 1 * 3600) ?? .current

        tzRhythm.checkTimezoneJump(current: utcMinus5)
        XCTAssertNil(tzRhythm.detectedTimezoneJumpHours)

        tzRhythm.checkTimezoneJump(current: utcMinus4)
        XCTAssertNil(tzRhythm.detectedTimezoneJumpHours)

        tzRhythm.checkTimezoneJump(current: utcPlus1)
        XCTAssertEqual(tzRhythm.detectedTimezoneJumpHours, 6.0)
    }

    @MainActor
    func testCircadianRhythmEffectiveScheduleCombinesWeekendAndTravel() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let rhythm = CircadianRhythm(defaults: defaults)
        // 2026-11-28 is Saturday
        let saturday = makeDate(year: 2026, month: 11, day: 28)
        rhythm.weekend = WeekendSchedule(enabled: true, wakeMinutes: 9 * 60, bedMinutes: 0)
        rhythm.startTravelShift(destination: "London", offsetHours: 3.0, startDate: saturday)

        let effective = rhythm.effectiveSchedule(
            on: saturday,
            weekdayWake: ClockTime(hour: 7, minute: 0),
            weekdayBed: ClockTime(hour: 23, minute: 0),
            calendar: calendar
        )
        // Weekend 09:00 + 3h = 12:00, Weekend 00:00 + 3h = 03:00
        XCTAssertEqual(effective.wake, ClockTime(hour: 12, minute: 0))
        XCTAssertEqual(effective.bed, ClockTime(hour: 3, minute: 0))
    }
}
