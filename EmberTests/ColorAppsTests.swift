@testable import Ember
import XCTest

final class ColorAppsTests: XCTestCase {
    func testKnowsPhotoAndDesignApps() {
        XCTAssertTrue(ColorApps.bundleIDs.contains("com.apple.Photos"))
        XCTAssertTrue(ColorApps.bundleIDs.contains("com.figma.Desktop"))
        XCTAssertTrue(ColorApps.bundleIDs.contains("com.adobe.Photoshop"))
        XCTAssertFalse(ColorApps.bundleIDs.contains("com.apple.Safari"))
        XCTAssertTrue(ColorApps.isBuiltIn("com.cohen.lumen"))
        XCTAssertTrue(ColorApps.isBuiltIn("com.adobe.PremierePro"))
        XCTAssertTrue(ColorApps.isBuiltIn("com.adobe.AfterEffects"))
        XCTAssertTrue(ColorApps.isBuiltIn("com.captureone.captureone23"))
        XCTAssertFalse(ColorApps.isBuiltIn("com.apple.Safari"))
    }
}
