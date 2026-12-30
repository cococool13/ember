import AppKit
@testable import Ember
import SwiftUI
import XCTest

final class PanelTests: XCTestCase {
    @MainActor
    func testMenuBarClickDismisses() {
        let status = StatusItem(model: makeModel())
        // The third comes while the panel is still on its way out.
        for isOpen in [true, false, true, false] {
            status.toggle(nil)
            XCTAssertEqual(status.isOpen, isOpen)
        }
    }

    @MainActor
    private func makeModel() -> AppModel {
        let suite = "EmberPanelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: "didShowSetup")
        defaults.set(true, forKey: "enabled")
        defaults.set(false, forKey: "colorAppBypass")
        let model = AppModel(defaults: defaults, licenseLocked: false)
        defaults.removePersistentDomain(forName: suite)
        return model
    }

    /// Every scroll in every app would wake Ember.
    @MainActor
    func testScrollingIsOnlyHeardWhileThePointerIsOnTheIcon() {
        let status = StatusItem(model: makeModel())
        XCTAssertFalse(status.isListeningForScroll)
        status.listenForScroll(true)
        XCTAssertTrue(status.isListeningForScroll)
        status.listenForScroll(false)
        XCTAssertFalse(status.isListeningForScroll)
        let hover = HoverWindow { _ in }
        XCTAssertTrue(hover.ignoresMouseEvents, "clicks belong to the icon")
        XCTAssertFalse(hover.canBecomeKey)
    }

    /// The title bar lies over the content. Counted twice, it leaves an empty strip at the bottom.
    @MainActor
    func testWindowsAreAsTallAsWhatIsInThem() throws {
        let model = makeModel()
        SettingsWindow(model: model).show()
        SetupController(model: model) {}.show()
        RunLoop.main.run(until: Date() + 0.5)
        for (title, size) in [("Ember Settings", SettingsRoot.size(.light)), ("Set up Ember", SetupView.size)] {
            let window = try XCTUnwrap(NSApp.windows.first { $0.title == title && $0.isVisible })
            XCTAssertEqual(window.frame.size, size, title)
            window.close()
        }
    }

    @MainActor
    func testPanelReopenLatencyAndScrubCleanup() {
        let model = makeModel()
        let status = StatusItem(model: model)
        XCTAssertTrue(status.open())
        let cold = status.lastOpenLatencyMilliseconds
        status.closeImmediately()
        var samples: [Double] = []
        for _ in 0 ..< 20 {
            model.scrub(to: 0.8)
            XCTAssertTrue(status.open())
            samples.append(status.lastOpenLatencyMilliseconds)
            status.closeImmediately()
            XCTAssertNil(model.preview, "Dismissing must restore the current light")
        }
        let sorted = samples.sorted()
        print("EMBER_OPEN_LATENCY submission ms: cold=\(cold), warm median=\(sorted[10]), p95=\(sorted[18]), max=\(sorted[19])")
        XCTAssertLessThan(sorted[18], 100, "Warm opening should submit the panel in under 100 ms")
    }

    @MainActor
    func testTooltipReadsAsPlainText() {
        let model = makeModel()
        let status = StatusItem(model: model)
        XCTAssertEqual(status.tooltip, "\(model.state.phase.title), \(model.state.signalLabel)")
        model.enabled = false
        XCTAssertEqual(status.tooltip, "Ember is off")
    }
}
