import Carbon.HIToolbox
@testable import Ember
import XCTest

final class ShortcutTests: XCTestCase {
    // MARK: - EmberHotkeyAction

    func testHotkeyActionUniquenessAndKeyCodes() {
        let actions = EmberHotkeyAction.allCases
        XCTAssertEqual(actions.count, 4)

        let keyCodes = Set(actions.map(\.keyCode))
        let labels = Set(actions.map(\.shortcutLabel))

        XCTAssertEqual(keyCodes.count, actions.count)
        XCTAssertEqual(labels.count, actions.count)

        XCTAssertEqual(EmberHotkeyAction.togglePause.keyCode, 35)
        XCTAssertEqual(EmberHotkeyAction.toggleDarkroom.keyCode, 2)
        XCTAssertEqual(EmberHotkeyAction.toggleNightNow.keyCode, 45)
        XCTAssertEqual(EmberHotkeyAction.peekTrueColor.keyCode, 37)

        let expectedModifiers = UInt32(controlKey | optionKey)
        for action in actions {
            XCTAssertEqual(action.modifiers, expectedModifiers)
            XCTAssertFalse(action.shortcutLabel.isEmpty)
        }
    }

    // MARK: - HUDMessage

    func testHUDMessageCreation() {
        let simple = HUDMessage(title: "Paused")
        XCTAssertEqual(simple.title, "Paused")
        XCTAssertNil(simple.subtitle)
        XCTAssertNil(simple.progress)

        let detailed = HUDMessage(
            title: "2,200 K",
            subtitle: "Pure red · 45%",
            progress: 0.45
        )
        XCTAssertEqual(detailed.title, "2,200 K")
        XCTAssertEqual(detailed.subtitle, "Pure red · 45%")
        XCTAssertEqual(detailed.progress, 0.45)

        let copy = HUDMessage(
            title: "2,200 K",
            subtitle: "Pure red · 45%",
            progress: 0.45
        )
        XCTAssertEqual(detailed, copy)
    }
}
