import AppKit
@testable import Ember
import SwiftUI
import XCTest

final class PanelTests: XCTestCase {
    func testMenuBarClickDismisses() {
        XCTAssertEqual(StatusToggle.decide(panelOpen: false, leaving: false, sameEvent: false), .open)
        XCTAssertEqual(StatusToggle.decide(panelOpen: true, leaving: false, sameEvent: false), .close)
        // The click that closes is delivered again as the button action.
        XCTAssertEqual(StatusToggle.decide(panelOpen: true, leaving: true, sameEvent: true), .ignore)
        // A later click during the close animation reopens.
        XCTAssertEqual(StatusToggle.decide(panelOpen: true, leaving: true, sameEvent: false), .reverse)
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
