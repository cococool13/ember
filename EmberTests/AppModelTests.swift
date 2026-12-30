@testable import Ember
import XCTest

final class AppModelTests: XCTestCase {
    @MainActor
    func testSleepingDisplayCancelsPreviewAndCannotStartAnotherUntilWake() {
        withModel { model in
            model.scrub(to: 0.9)
            XCTAssertNotNil(model.preview)
            model.suspendDisplays()
            XCTAssertNil(model.preview)
            model.scrub(to: 0.9)
            XCTAssertNil(model.preview)
            model.wakeDisplays()
            model.scrub(to: 0.9)
            XCTAssertNotNil(model.preview)
        }
    }

    @MainActor
    func testAdditionalTrueColorAppsPersistAndCanBeRemoved() throws {
        let suite = "EmberColorApps.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        let id = "com.example.video"
        model.setLight(.trueColor, forApp: id, name: "Video")
        model.setLight(.trueColor, forApp: "com.apple.Photos", name: "Photos")

        let reopened = AppModel(defaults: defaults)
        XCTAssertEqual(reopened.exceptions, [AppException(id: id, name: "Video", light: .trueColor)], "Photos has it anyway")
        reopened.removeException(id)
        reopened.setLight(.schedule, forApp: "com.apple.Photos", name: "Photos")
        let nextLaunch = AppModel(defaults: defaults)
        XCTAssertEqual(nextLaunch.light(forApp: id), .schedule)
        XCTAssertEqual(nextLaunch.light(forApp: "com.apple.Photos"), .schedule, "a built-in app can be taken off")
        XCTAssertEqual(nextLaunch.light(forApp: "com.apple.Preview"), .trueColor)
    }

    /// What somebody chose in 0.10 is what they get in 0.11.
    @MainActor
    func testSettingsFrom0_10CarryOver() throws {
        let suite = "EmberMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("deep", forKey: "nightStrength")
        defaults.set(["com.example.video": "Video"], forKey: "additionalColorApps")
        let model = AppModel(defaults: defaults)
        XCTAssertEqual(model.curve, NightStrength.deep.curve)
        XCTAssertEqual(model.exceptions, [AppException(id: "com.example.video", name: "Video", light: .trueColor)])
        XCTAssertEqual([model.fadeSpeed.rawValue, model.pauseLength.rawValue, model.menuBarStyle.rawValue], ["smooth", "hour", "crescent"])
        XCTAssertTrue(model.usesRoomLight && model.lightensForCamera && model.lightensForVideo && model.colorAppBypass)
        model.curve.nightKelvin = 1500
        model.removeException("com.example.video")
        let next = AppModel(defaults: defaults)
        XCTAssertEqual(next.curve.nightKelvin, 1500, "the old key has no say anymore")
        XCTAssertEqual(next.exceptions, [])
    }

    @MainActor
    func testExistingInstallCannotPreviewBeforeLicenseResolves() throws {
        let suite = "EmberLicenseStartup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        let model = AppModel(defaults: defaults)
        XCTAssertFalse(model.isActive)
        model.scrub(to: 0.95)
        XCTAssertNil(model.preview)
        model.licenseLocked = false
        XCTAssertTrue(model.isActive)
        model.scrub(to: 0.95)
        XCTAssertNotNil(model.preview)
    }

    @MainActor
    func testPauseUntilMorningAfterSunriseUsesTomorrowsSunrise() throws {
        try withModel { model in
            let now = Date()
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "America/New_York")!
            let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
            let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now))
            let sunrise = try XCTUnwrap(Solar.events(on: tomorrow, latitude: model.location.latitude,
                                                     longitude: model.location.longitude, timeZone: calendar.timeZone)?.sunrise)
            model.scrub(to: 0.95)
            model.pauseUntilMorning(now: noon, calendar: calendar)
            XCTAssertEqual(model.pausedUntil, sunrise)
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.isActive)
        }
    }

    @MainActor
    func testLicenseLockKeepsTrueColorAndCancelsPreview() {
        withModel { model in
            model.scrub(to: 0.95)
            XCTAssertNotNil(model.preview)
            model.licenseLocked = true
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.isActive)
            model.scrub(to: 0.95)
            XCTAssertNil(model.preview)

            model.licenseLocked = false
            XCTAssertTrue(model.isActive)
        }
    }

    @MainActor
    func testOffAndPausedNeverPreviewScreenTint() {
        withModel { model in
            model.enabled = false
            model.scrub(to: 0.95)
            XCTAssertNil(model.preview)

            model.enabled = true
            model.pause(hours: 1)
            model.scrub(to: 0.95)
            XCTAssertNil(model.preview)
            XCTAssertTrue(model.isTimedPause)
        }
    }

    @MainActor
    func testColorWorkNeverPreviewsScreenTint() {
        withModel { model in
            model.colorAppName = "Photos"
            model.scrub(to: 0.95)
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.isActive)
        }
    }

    @MainActor
    func testPauseAndOffCancelAnExistingPreview() {
        withModel { model in
            model.scrub(to: 0.95)
            XCTAssertNotNil(model.preview)
            model.pause(hours: 1)
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.isActive)

            model.resume()
            model.scrub(to: 0.95)
            XCTAssertNotNil(model.preview)
            model.enabled = false
            XCTAssertNil(model.preview)
            XCTAssertFalse(model.isActive)
        }
    }

    @MainActor
    func testResumeReturnsToScheduleAndOffClearsPause() {
        withModel { model in
            model.pause(hours: 1)
            XCTAssertFalse(model.isActive)
            model.resume()
            XCTAssertTrue(model.isActive)
            XCTAssertNil(model.pausedUntil)

            model.pause(hours: 1)
            model.enabled = false
            XCTAssertNil(model.pausedUntil)
            model.enabled = true
            XCTAssertTrue(model.isActive)
        }
    }

    @MainActor
    func testExpiredPauseReturnsToSchedule() {
        withModel { model in
            model.pausedUntil = Date().addingTimeInterval(-1)
            model.tick()
            XCTAssertNil(model.pausedUntil)
            XCTAssertTrue(model.isActive)
        }
    }

    @MainActor
    func testNightNowShowsNightUntilWakeAndPauseOrOffEndIt() {
        withModel { model in
            model.nightNow()
            XCTAssertEqual(model.state.phase, .night)
            XCTAssertEqual(model.state.kelvin, NightStrength.standard.nightKelvin, accuracy: 1)
            let until = try? XCTUnwrap(model.nightUntil)
            let wake = Schedule.nextWake(after: Date(), wake: model.wake)
            XCTAssertEqual(until, wake)
            XCTAssertTrue(model.isActive)

            model.pause(hours: 1)
            XCTAssertNil(model.nightUntil)
            model.resume()
            model.nightNow()
            model.enabled = false
            XCTAssertNil(model.nightUntil)
            XCTAssertFalse(model.nightNow(), "Night now does nothing while Ember is off")
            XCTAssertNil(model.nightUntil)
            model.enabled = true

            model.nightNow()
            model.nightUntil = Date().addingTimeInterval(-1)
            model.tick()
            XCTAssertNil(model.nightUntil, "Night now ends at wake")
            model.nightNow()
            model.endNightNow()
            XCTAssertNil(model.nightUntil)
        }
    }

    @MainActor
    func testScrubReleaseReturnsToCurrentState() {
        withModel { model in
            let current = model.state
            model.scrub(to: 0.95)
            XCTAssertNotNil(model.preview)
            XCTAssertEqual(model.state, current)
            model.endScrub()
            XCTAssertNil(model.preview)
            XCTAssertTrue(model.isActive)
        }
    }

    @MainActor
    func testFirstRunWaitsForCompletionAndPersistsSchedule() throws {
        let suite = "EmberSetupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, licenseLocked: false)
        XCTAssertTrue(model.needsOnboarding)
        XCTAssertFalse(model.isActive)
        model.scrub(to: 0.9)
        XCTAssertNil(model.preview)
        model.wake = ClockTime(hour: 8, minute: 15)
        model.bed = ClockTime(hour: 0, minute: 30)
        model.curve.use(.gentle)
        // An interrupted setup can be resumed, without losing chosen times.
        XCTAssertTrue(AppModel(defaults: defaults, licenseLocked: false).needsOnboarding)
        model.completeSetup()
        XCTAssertTrue(model.isActive)
        let nextLaunch = AppModel(defaults: defaults, licenseLocked: false)
        XCTAssertFalse(nextLaunch.needsOnboarding)
        XCTAssertEqual(nextLaunch.wake, model.wake)
        XCTAssertEqual(nextLaunch.bed, model.bed)
        XCTAssertEqual(nextLaunch.curve.strength, .gentle)
        XCTAssertFalse(nextLaunch.openAtLogin)
    }

    @MainActor
    func testExistingSetupDoesNotResetPreferences() {
        withModel { model in
            XCTAssertFalse(model.needsOnboarding)
            model.enabled = false
            model.wake = ClockTime(hour: 9, minute: 45)
            model.completeSetup()
            XCTAssertFalse(model.enabled)
            XCTAssertEqual(model.wake, ClockTime(hour: 9, minute: 45))
        }
    }

    func testApplicationsLocationIsAnActualDirectoryBoundary() {
        XCTAssertTrue(Installation.isInApplications(URL(fileURLWithPath: "/Applications/Ember.app")))
        XCTAssertTrue(Installation.isInApplications(URL(fileURLWithPath: "/Applications/Utilities/Ember.app")))
        XCTAssertTrue(Installation.isInApplications(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ember.app")))
        XCTAssertFalse(Installation.isInApplications(URL(fileURLWithPath: "/Volumes/Ember/Ember.app")))
        XCTAssertFalse(Installation.isInApplications(URL(fileURLWithPath: "/Applications Backup/Ember.app")))
    }

    @MainActor
    private func withModel(_ test: (AppModel) throws -> Void) rethrows {
        let suite = "EmberTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        defaults.set(true, forKey: "enabled")
        defaults.set(false, forKey: "colorAppBypass")
        try test(AppModel(defaults: defaults, licenseLocked: false))
    }
}
