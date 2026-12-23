@testable import Ember
import XCTest

final class ContextAndWeekendTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return c
    }

    private func makeDate(year: Int = 2026, month: Int = 11, day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    // MARK: - ContextMonitor.resolveOverride

    func testTheCameraWinsOverAVideoInTheEveningAndAtNightOnly() {
        for phase in Phase.allCases {
            func context(camera: Bool, video: String?) -> ContextOverride {
                ContextMonitor.resolveOverride(cameraActive: camera, cinemaApp: video, currentPhase: phase)
            }
            let isLate = phase == .evening || phase == .night
            XCTAssertEqual(context(camera: true, video: "IINA"), isLate ? .cameraSafe : .none)
            XCTAssertEqual(context(camera: false, video: "IINA"), isLate ? .cinema(appName: "IINA") : .none)
            XCTAssertEqual(context(camera: false, video: nil), .none)
        }
        XCTAssertEqual(ContextOverride.cameraSafe.target, DisplayEngine.Target(kelvin: 4200, dim: 0.86))
        XCTAssertEqual(ContextOverride.cinema(appName: "IINA").target, DisplayEngine.Target(kelvin: 5200, dim: 0.94))
        XCTAssertNil(ContextOverride.none.target)
    }

    func testFullscreenWindowThreshold() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        XCTAssertTrue(ContextMonitor.isWindowFullscreen(screen, on: [screen]))
        XCTAssertTrue(ContextMonitor.isWindowFullscreen(CGRect(x: 0, y: 0, width: 1920, height: 1026), on: [screen]))
        XCTAssertFalse(ContextMonitor.isWindowFullscreen(CGRect(x: 0, y: 0, width: 1920, height: 900), on: [screen]))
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
}
