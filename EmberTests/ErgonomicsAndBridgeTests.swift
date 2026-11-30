import Carbon.HIToolbox
@testable import Ember
import XCTest

final class ErgonomicsAndBridgeTests: XCTestCase {
    // MARK: - CommandBridge URL Parsing

    func testParsePauseVariants() throws {
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://pause"))),
            .pause(hours: 1)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://pause?hours=1"))),
            .pause(hours: 1)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://pause?hours=2.5"))),
            .pause(hours: 2.5)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://pause?until=morning"))),
            .pauseUntilMorning
        )
    }

    func testParseResumeEnableAndNightVariants() throws {
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://resume"))),
            .resume
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://on"))),
            .setEnabled(true)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://off"))),
            .setEnabled(false)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://night"))),
            .nightNow
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://night?on=true"))),
            .nightNow
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://night?on=false"))),
            .endNightNow
        )
    }

    func testParseStrengthDarkroomManualResetAndStatus() throws {
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://strength?value=gentle"))),
            .setStrength(.gentle)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://strength?value=standard"))),
            .setStrength(.standard)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://strength?value=deep"))),
            .setStrength(.deep)
        )

        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://darkroom"))),
            .setDarkroom(nil)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://darkroom?on=true"))),
            .setDarkroom(true)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://darkroom?on=false"))),
            .setDarkroom(false)
        )

        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://set?kelvin=2200&dim=0.6"))),
            .setManual(kelvin: 2200, dim: 0.6)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://set?kelvin=1900"))),
            .setManual(kelvin: 1900, dim: nil)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://set?dim=0.5"))),
            .setManual(kelvin: nil, dim: 0.5)
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://reset"))),
            .clearManual
        )
        XCTAssertEqual(
            try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://status"))),
            .status
        )
    }

    func testActivateURLReturnsNilForLicenseKit() throws {
        XCTAssertNil(try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://activate?key=abc"))))
        XCTAssertNil(try CommandBridge.parse(url: XCTUnwrap(URL(string: "ember://activate"))))
        XCTAssertNil(try CommandBridge.parse(url: XCTUnwrap(URL(string: "EMBER://ACTIVATE?key=XYZ"))))
    }

    func testInvalidURLsReturnNil() throws {
        let invalid = [
            "https://pause?hours=1",
            "other://on",
            "ember://unknown",
            "ember://pause?hours=0",
            "ember://pause?hours=-2",
            "ember://pause?hours=abc",
            "ember://pause?until=midnight",
            "ember://night?on=maybe",
            "ember://darkroom?on=maybe",
            "ember://strength",
            "ember://strength?value=ultra",
            "ember://set",
            "ember://set?kelvin=abc",
            "ember://set?kelvin=-500",
            "ember://set?dim=1.5",
            "ember://set?dim=-0.1",
        ]

        for raw in invalid {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(CommandBridge.parse(url: url), "Expected nil for \(raw)")
        }
    }

    // MARK: - StatusSnapshot Round-Trip

    func testStatusSnapshotJSONRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmberCommandBridgeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("nested/status.json")
        let timestamp = Date(timeIntervalSince1970: 1_764_473_165)
        let original = CommandBridge.StatusSnapshot(
            enabled: true,
            active: true,
            phase: "evening",
            kelvin: 2200,
            dim: 0.62,
            strength: "deep",
            darkroom: false,
            paused: false,
            cameraSafe: true,
            roomLux: 18.5,
            updatedAt: timestamp
        )

        try CommandBridge.writeStatus(original, to: targetURL)
        let decoded = try CommandBridge.readStatus(from: targetURL)
        XCTAssertEqual(decoded, original)

        let noLux = CommandBridge.StatusSnapshot(
            enabled: false,
            active: false,
            phase: "day",
            kelvin: 6500,
            dim: 1.0,
            strength: "standard",
            darkroom: false,
            paused: true,
            cameraSafe: false,
            roomLux: nil,
            updatedAt: timestamp
        )
        try CommandBridge.writeStatus(noLux, to: targetURL)
        let decodedNoLux = try CommandBridge.readStatus(from: targetURL)
        XCTAssertEqual(decodedNoLux, noLux)
    }

    // MARK: - EmberHotkeyAction

    func testHotkeyActionUniquenessAndKeyCodes() {
        let actions = EmberHotkeyAction.allCases
        XCTAssertEqual(actions.count, 6)

        let ids = Set(actions.map(\.id))
        let keyCodes = Set(actions.map(\.keyCode))
        let labels = Set(actions.map(\.shortcutLabel))
        let titles = Set(actions.map(\.title))

        XCTAssertEqual(ids.count, actions.count)
        XCTAssertEqual(keyCodes.count, actions.count)
        XCTAssertEqual(labels.count, actions.count)
        XCTAssertEqual(titles.count, actions.count)

        XCTAssertEqual(EmberHotkeyAction.togglePause.keyCode, 35)
        XCTAssertEqual(EmberHotkeyAction.toggleDarkroom.keyCode, 2)
        XCTAssertEqual(EmberHotkeyAction.toggleNightNow.keyCode, 45)
        XCTAssertEqual(EmberHotkeyAction.peekTrueColor.keyCode, 37)
        XCTAssertEqual(EmberHotkeyAction.warmer.keyCode, 33)
        XCTAssertEqual(EmberHotkeyAction.cooler.keyCode, 30)

        let expectedModifiers = UInt32(controlKey | optionKey)
        for action in actions {
            XCTAssertEqual(action.modifiers, expectedModifiers)
            XCTAssertFalse(action.title.isEmpty)
            XCTAssertFalse(action.shortcutLabel.isEmpty)
        }
    }

    // MARK: - HUDMessage

    func testHUDMessageCreation() {
        let simple = HUDMessage(title: "PAUSED")
        XCTAssertEqual(simple.title, "PAUSED")
        XCTAssertNil(simple.subtitle)
        XCTAssertTrue(simple.lit)
        XCTAssertNil(simple.progress)

        let detailed = HUDMessage(
            title: "2,200 K",
            subtitle: "Pure red · 45%",
            lit: false,
            progress: 0.45
        )
        XCTAssertEqual(detailed.title, "2,200 K")
        XCTAssertEqual(detailed.subtitle, "Pure red · 45%")
        XCTAssertFalse(detailed.lit)
        XCTAssertEqual(detailed.progress, 0.45)

        let copy = HUDMessage(
            title: "2,200 K",
            subtitle: "Pure red · 45%",
            lit: false,
            progress: 0.45
        )
        XCTAssertEqual(detailed, copy)
    }
}
