import XCTest

/// `just e2e`: launch Ember and check Settings opens. `-UITesting` keeps it from
/// changing the displays or asking for location, the license or a login item, and opens the window.
final class LaunchSmokeTests: XCTestCase {
    func testLaunchShowsSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-UITesting", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30), "Settings never opened")
        let schedule = app.windows.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Sleep schedule", "Sleep schedule")).firstMatch
        XCTAssertTrue(schedule.waitForExistence(timeout: 10), "Settings has no sleep schedule")
        app.terminate()
    }
}
