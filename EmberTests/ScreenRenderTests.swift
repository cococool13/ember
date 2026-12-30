import AppKit
@testable import Ember
import LicenseKit
import SwiftUI
import XCTest

/// Draws the panel, Settings and setup off screen. Looks at the pixels, and at the accessibility tree that
/// VoiceOver and `LaunchSmokeTests` get. Set EMBER_PANEL_PNG to a folder to also write the pictures.
@MainActor
final class ScreenRenderTests: XCTestCase {
    private let looks = [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)]
    private let controls = ["AXButton", "AXCheckBox", "AXSlider", "AXTextField", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXLink"]

    override func tearDown() async throws {
        // Every test after this one would build the tree as well.
        Stage.setAccessibility(false)
    }

    // MARK: - Panel

    /// Solid to its edges, whatever is on the desktop behind it, and the same size in every state.
    func testThePanelInEveryState() throws {
        for (look, appearance) in looks {
            for state in panelStates() {
                let view = MenuBarView().environmentObject(state.model)
                XCTAssertEqual(NSHostingView(rootView: view).fittingSize, ShadePanel.size, "\(state.name)")
                let picture = try Stage(view, size: ShadePanel.size, appearance: appearance).picture("panel-\(state.name)-\(look)", scale: 2)
                XCTAssertFalse(picture.isFlat, "\(state.name), \(look)")
                for x in [3, ShadePanel.size.width - 3] {
                    for y in [40, ShadePanel.size.height / 2, ShadePanel.size.height - 40] {
                        XCTAssertEqual(picture.alpha(at: CGPoint(x: x, y: y)), 1, "\(state.name), \(look)")
                    }
                }
            }
        }
    }

    func testThePanelSaysWhatTheScreenShows() {
        let night = reading(hour: 23)
        XCTAssertEqual([night.headline, night.detail], ["Night", "Until 7:00 AM"])
        XCTAssertEqual(night.kelvin, 1800)
        XCTAssertEqual(night.action, .pause)
        XCTAssertFalse(night.isLocked)

        let held = reading(hour: 23) { $0.setHold(kelvin: 2400) }
        XCTAssertEqual([held.headline, held.detail], ["Held", "Until 7:00 AM"])
        XCTAssertEqual([held.kelvin, held.scheduledKelvin], [2400, 1800])
        XCTAssertTrue(held.isHeld)

        // The screen is back to its own white, and the shade waits where the light will return.
        let paused = reading(hour: 23) { $0.pause(hours: 1) }
        XCTAssertTrue(paused.isLocked)
        XCTAssertEqual([paused.kelvin, paused.scheduledKelvin], [6500, 1800])

        // Without a tint there is nothing to turn red.
        XCTAssertEqual(reading(hour: 23) { $0.darkroomEnabled = true }.headline, "Darkroom")
        XCTAssertEqual(reading(hour: 12) { $0.darkroomEnabled = true }.headline, "Daylight")
        XCTAssertEqual(reading(hour: 12) { $0.darkroomEnabled = true; $0.setHold(kelvin: 3000) }.headline, "Darkroom")

        let peek = reading(hour: 23) { $0.setPeekingTrueColor(true) }
        XCTAssertEqual([peek.headline, "\(peek.kelvin)"], ["True color", "6500.0"])
        XCTAssertTrue(peek.isLocked)
        XCTAssertEqual(reading(hour: 8) { $0.bed = ClockTime(hour: 7, minute: 30) }.detail, "Check your wake and bed times")
        XCTAssertEqual(reading(hour: 20) { _ = $0.nightNow(now: self.time) }.action, .endNight)
        XCTAssertEqual(reading(hour: 23) { $0.scrub(to: 0.4) }.kelvin, 6500, accuracy: 1, "a preview from Settings shows here too")
    }

    func testTheOneButtonIsAlwaysTheNextStep() {
        let cases: [(PanelReading.Action, (AppModel) -> Void)] = [
            (.pause, { _ in }), (.resume, { $0.pause(hours: 1) }), (.turnOn, { $0.enabled = false }), (.activate, { $0.licenseLocked = true }),
        ]
        for (action, change) in cases {
            let model = makeLiveModel(hour: 21)
            change(model)
            model.tick(now: time)
            XCTAssertEqual(PanelReading(model).action, action)
            XCTAssertEqual(PanelReading(model).isLocked, action != .pause)
        }
        let model = makeLiveModel(hour: 21)
        PanelReading.perform(.pause, on: model)
        XCTAssertTrue(model.isTimedPause)
        PanelReading.perform(PanelReading(model).action, on: model)
        XCTAssertFalse(model.isTimedPause)
        model.pauseLength = .morning
        PanelReading.perform(.pause, on: model)
        XCTAssertGreaterThan(try XCTUnwrap(model.pausedUntil).timeIntervalSince(time), 6 * 3600)
    }

    /// The shade goes down with the pointer from wherever it is taken hold of, and down is warmer.
    func testTheShadeFollowsTheMouse() throws {
        let model = makeLiveModel(hour: 12)
        let stage = Stage(MenuBarView().environmentObject(model), size: ShadePanel.size)
        XCTAssertEqual(PanelReading(model).warmth, 0)
        try stage.drag(from: CGPoint(x: 90, y: 180), by: 60)
        let pulled = PanelReading(model)
        XCTAssertTrue(pulled.isHeld)
        XCTAssertEqual(pulled.warmth, 60 / ShadePanel.travel, accuracy: 0.02)
        try stage.drag(from: CGPoint(x: 200, y: 200), by: -30)
        XCTAssertEqual(PanelReading(model).warmth, 30 / ShadePanel.travel, accuracy: 0.02)
        // All the way up is the schedule's own daylight again.
        try stage.drag(from: CGPoint(x: 200, y: 200), by: -60)
        XCTAssertNil(model.hold)
    }

    /// Down and right pull the shade down, which is warmer.
    func testTheShadeFollowsTheArrowKeys() throws {
        let model = makeLiveModel(hour: 23)
        let stage = Stage(MenuBarView().environmentObject(model), size: ShadePanel.size)
        let kelvins = [NSDownArrowFunctionKey, NSRightArrowFunctionKey, NSUpArrowFunctionKey, NSUpArrowFunctionKey, NSLeftArrowFunctionKey].map { arrow in
            for stop in stage.keyboardStops() {
                stage.focus(stop)
                let before = PanelReading(model).kelvin
                stage.press(arrow)
                if PanelReading(model).kelvin != before { return PanelReading(model).kelvin }
            }
            XCTFail("nothing takes the arrow keys")
            return 0
        }
        XCTAssertEqual(kelvins, [1700, 1600, 1700, 1800, 1900])
    }

    /// Close to the schedule the handle clicks back onto it, and the hold is over.
    func testTheWarmthHandle() {
        let model = makeLiveModel(hour: 23)
        func handle() -> WarmthHandle { WarmthHandle(model: model, reading: PanelReading(model)) }
        handle().drag(to: 0.2)
        XCTAssertEqual(PanelReading(model).warmth, 0.2, accuracy: 1e-9)
        handle().drag(to: handle().reading.scheduledWarmth + 0.01)
        XCTAssertNil(model.hold)
        XCTAssertEqual(PanelReading(model).kelvin, 1800)
        handle().step(warmer: true)
        XCTAssertEqual(PanelReading(model).kelvin, 1700)
        handle().drag(to: 7)
        XCTAssertEqual(PanelReading(model).kelvin, 1200, accuracy: 1e-6)
        model.pause(hours: 1)
        handle().drag(to: 0.5)
        handle().step(warmer: true)
        XCTAssertNil(model.hold)
    }

    func testAColorAppOnlyLeavesWarmWhatIsWarm() {
        func detail(hour: Int = 23, shownOn displays: Set<CGDirectDisplayID>) -> String {
            reading(hour: hour, displays: 2) { model in
                self.putColorAppInFront(of: model, on: displays)
            }.detail
        }
        let name = NSRunningApplication.current.localizedName ?? ""
        XCTAssertEqual(detail(shownOn: [2]), "Other displays stay warm")
        XCTAssertEqual(detail(shownOn: [1, 2]), "While \(name) is in front")
        XCTAssertEqual(detail(shownOn: []), "While \(name) is in front", "without a window it could be on any display")
        XCTAssertEqual(detail(hour: 12, shownOn: [2]), "While \(name) is in front", "nothing is warm by day")
    }

    /// VoiceOver gets the words, one slider and the button from the panel.
    func testVoiceOverGetsWordsASliderAndAButton() throws {
        let model = makeLiveModel(hour: 23)
        func elements() throws -> [Element] {
            try Stage(MenuBarView().environmentObject(model), size: ShadePanel.size).elements()
        }
        let found = try elements()
        XCTAssertEqual(found.filter { $0.text == "Night" }.count, 1)
        XCTAssertTrue(found.contains { $0.role == "AXButton" && $0.name == "Pause" })
        XCTAssertTrue(found.contains { $0.role == "AXButton" && $0.name == "Settings" })
        let sliders = found.filter { $0.role == "AXSlider" }
        XCTAssertEqual(sliders.map(\.name), ["Warmth"])
        sliders.first?.increment()
        XCTAssertEqual(model.hold?.kelvin, 1700)
        model.pause(hours: 1)
        XCTAssertEqual(try elements().first { $0.role == "AXSlider" }?.isEnabled, false)
    }

    func testTheHUDHoldsStillWhileAValueMoves() throws {
        func size(_ message: HUDMessage) -> NSSize {
            NSHostingView(rootView: NoteHUDView(state: shown(message))).fittingSize
        }
        func shown(_ message: HUDMessage) -> HUDState {
            let state = HUDState()
            (state.message, state.shown) = (message, true)
            return state
        }
        let widths = Set(["Scheduled", "+100 K offset", "-1200 K offset"].map { offset in
            size(HUDMessage(title: "2700 K", subtitle: offset, progress: 0.4)).width
        })
        XCTAssertEqual(widths.count, 1, "\(widths)")

        let paused = HUDMessage(title: "Paused", subtitle: "True color for 1 hour")
        for (look, appearance) in looks {
            let stage = Stage(NoteHUDView(state: shown(paused)), size: size(paused), appearance: appearance)
            let texts = try stage.elements().filter(\.isText)
            XCTAssertEqual(texts.count, 2)
            let picture = try stage.picture("hud-\(look)", scale: 3)
            for text in texts {
                XCTAssertGreaterThanOrEqual(picture.strongestContrast(in: text.frame), 4.5, "\(text.text), \(look)")
            }
        }
    }

    // MARK: - Settings and setup

    func testSettingsAreSolidInEveryLook() throws {
        for (look, appearance) in looks {
            let ground = RGB((look == "dark" ? Look.dark : Look.light).ground)
            for pane in SettingsPane.allCases {
                let model = makeBusyModel()
                let picture = try settings(pane, model: model, appearance: appearance).picture("settings-\(pane)-\(look)", scale: 2)
                for x in [4, picture.size.width - 4] {
                    XCTAssertLessThan(picture.color(at: CGPoint(x: x, y: 200)).distance(to: ground), 0.01, "\(pane), \(look)")
                }
            }
        }
    }

    /// `LaunchSmokeTests` finds Settings by "Sleep schedule".
    func testSettingsKeepsItsNames() throws {
        let texts = try settings(.light, model: makeBusyModel(), height: 1200).elements().map(\.text)
        for name in ["Sleep schedule", "Evening", "Weekend wake", "Weekend bedtime"] {
            XCTAssertTrue(texts.contains { $0.contains(name) }, "\(name) is missing in \(texts)")
        }
    }

    /// Everything setup asks is on its one screen, and it fits.
    func testSetupIsOneScreen() throws {
        let view = SetupView(finish: {}).environmentObject(makeModel())
        XCTAssertEqual(NSHostingView(rootView: view).fittingSize, NSSize(width: 480, height: 520))
        let names = try setup().elements().map(\.name)
        for name in ["Wake", "Bedtime", "Open at login", "Start Ember"] {
            XCTAssertTrue(names.contains { $0.contains(name) }, "\(name) is missing in \(names)")
        }
    }

    func testSetupAndLicenseAreDrawn() throws {
        let licensing = Licensing(config: LicensingConfig(appID: "ember-render-tests", appName: "Ember", plans: [.init("Buy for $9")]))
        for (look, appearance) in looks {
            for isInstalled in [true, false] {
                let stage = setup(isInstalled: isInstalled, appearance: appearance)
                XCTAssertFalse(try stage.picture("setup-\(isInstalled ? "" : "downloads-")\(look)", scale: 2).isFlat)
            }
            let view = LicenseView(licensing: licensing)
            let license = Stage(view, size: NSHostingView(rootView: view).fittingSize, appearance: appearance)
            XCTAssertTrue(try license.elements().contains { $0.name == "Buy for $9" })
            XCTAssertFalse(try license.picture("license-\(look)", scale: 2).isFlat)
        }
    }

    /// The handles of the graph change the curve, by VoiceOver as by hand.
    func testTheCurveHandles() throws {
        let model = makeLiveModel(hour: 13)
        func press(_ name: String, up: Bool) throws {
            let handle = try XCTUnwrap(try settings(.light, model: model, height: 1200).elements().first { $0.name == name }, name)
            up ? handle.increment() : handle.decrement()
        }
        try press("Night warmth", up: false)
        XCTAssertEqual(model.curve.nightKelvin, 1750)
        try press("Dusk warmth", up: true)
        XCTAssertEqual(model.curve.duskKelvin, 2750)
        let start = model.state.plan.eveningStartMinutes
        try press("Evening start", up: false)
        XCTAssertEqual(model.curve.evening, .clock)
        XCTAssertEqual(model.state.plan.eveningStartMinutes, start - 5, accuracy: 1.01)
        XCTAssertNil(model.curve.strength)
    }

    func testEveryControlHasAName() throws {
        func check(_ stage: Stage, _ place: String) throws {
            let found = try stage.elements().filter { controls.contains($0.role) }
            XCTAssertFalse(found.isEmpty, place)
            for control in found {
                XCTAssertFalse(control.name.isEmpty, "\(control.role) at \(control.frame) without a name in \(place)")
            }
        }
        for pane in SettingsPane.allCases {
            try check(settings(pane, model: makeBusyModel(), height: 1400), "\(pane)")
        }
        try check(setup(), "setup")
        for state in panelStates() {
            try check(Stage(MenuBarView().environmentObject(state.model), size: ShadePanel.size), "\(state.name)")
        }
    }

    /// With "Keyboard navigation" turned on in System Settings. A link inside a `Text` is out of reach, and says it is disabled.
    func testTabReachesEveryControl() throws {
        func check(_ stage: Stage, _ place: String) throws {
            let usable = try stage.elements().filter { controls.contains($0.role) && ($0.isEnabled || $0.role == "AXLink") }
            XCTAssertGreaterThanOrEqual(stage.keyboardStops().count, usable.count, "\(usable.map(\.name)) in \(place)")
        }
        try XCTSkipIf(settings(.light).keyboardStops().isEmpty, "no keyboard navigation here")
        for pane in SettingsPane.allCases {
            try check(settings(pane, model: makeBusyModel(), height: 1400), "\(pane)")
        }
        try check(setup(), "setup")
        for state in panelStates() {
            try check(Stage(MenuBarView().environmentObject(state.model), size: ShadePanel.size), "\(state.name)")
        }
    }

    // MARK: - Contrast

    func testTextColorsClearAA() {
        for look in [Look.dark, Look.light] {
            for ground in [look.ground, look.raised] {
                for text in [look.ink, look.quiet] {
                    XCTAssertGreaterThanOrEqual(RGB(text).contrast(with: RGB(ground)), 4.5)
                }
                XCTAssertGreaterThanOrEqual(RGB(look.accent).contrast(with: RGB(ground)), 3, "controls")
            }
        }
        // The temperature is written on the light where the shade is too short for it.
        for kelvin in stride(from: 5000.0, through: 6500, by: 100) {
            let light = LightField.color(.kelvin(kelvin), warmth: Warmth.fraction(kelvin: kelvin), down: 0.05, dark: true)
            XCTAssertGreaterThanOrEqual(RGB(Look.light.ink).contrast(with: RGB(light)), 4.5, "\(kelvin) K")
        }
    }

    /// Warmer is always less light, and the light only grows toward the foot.
    func testTheLightUnderTheShade() {
        func luminance(_ warmth: Double, _ down: Double) -> Double {
            RGB(LightField.color(.kelvin(Warmth.kelvin(fraction: warmth)), warmth: warmth, down: down, dark: true)).luminance
        }
        for step in 1 ... 50 {
            let at = Double(step) / 50
            XCTAssertLessThan(luminance(at, 1), luminance(at - 0.02, 1))
            XCTAssertGreaterThan(luminance(0.7, at), luminance(0.7, at - 0.02))
        }
    }

    /// Every piece of text as it is drawn, wherever it ends up.
    func testAllTextClearsAAWhereItIsDrawn() throws {
        func audit(_ stage: Stage, _ place: String) throws {
            let picture = try stage.picture(scale: 3)
            let ratios = try stage.elements().filter { $0.isText && $0.isEnabled && $0.frame.width > 4 }.map { element in
                // A heading or a reading can be several lines in several colors.
                (element.text, element.role == "AXButton"
                    ? picture.strongestContrast(in: element.frame) : picture.faintestLine(in: element.frame))
            }
            XCTAssertGreaterThan(ratios.count, 1, place)
            for (text, ratio) in ratios {
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\"\(text)\" in \(place)")
            }
            if let lowest = ratios.min(by: { $0.1 < $1.1 }) {
                print("EMBER_CONTRAST \(place): \(ratios.count) texts, lowest \(String(format: "%.2f", lowest.1)) \"\(lowest.0)\"")
            }
        }
        try audit(setup(), "setup")
        for (look, appearance) in looks {
            for pane in SettingsPane.allCases {
                let model = makeBusyModel()
                try audit(settings(pane, model: model, appearance: appearance, height: 1200), "\(pane), \(look)")
            }
            for isInstalled in [true, false] {
                try audit(setup(isInstalled: isInstalled, appearance: appearance), "setup, \(look)")
            }
            for state in panelStates() {
                let view = MenuBarView().environmentObject(state.model)
                try audit(Stage(view, size: ShadePanel.size, appearance: appearance), "\(state.name), \(look)")
            }
        }
    }

    func testTheHUDStaysDark() throws {
        let hudState = HUDState()
        hudState.message = HUDMessage(title: "Paused", subtitle: "True color for 1 hour")
        hudState.shown = true
        let hudSize = NSHostingView(rootView: NoteHUDView(state: hudState)).fittingSize
        let darkHUD = try Stage(NoteHUDView(state: hudState), size: hudSize, appearance: .darkAqua).picture(scale: 2)
        let lightHUD = try Stage(NoteHUDView(state: hudState), size: hudSize, appearance: .aqua).picture(scale: 2)
        let sample = CGPoint(x: hudSize.width - 10, y: hudSize.height / 2)
        XCTAssertLessThan(lightHUD.color(at: sample).distance(to: darkHUD.color(at: sample)), 0.04, "light HUD must not wash out")
    }

    // MARK: - Models

    /// What the live models take for the time.
    private var time = Date()

    private func makeDefaults() -> UserDefaults {
        let suite = "EmberRenderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "didShowSetup")
        return defaults
    }

    private func makeModel() -> AppModel {
        let defaults = makeDefaults()
        defaults.set(false, forKey: "colorAppBypass")
        return AppModel(defaults: defaults, licenseLocked: false)
    }

    /// Runs the whole tick, so there is a plan to read. Nothing reaches a display: `writeFrame` does nothing in tests.
    private func makeLiveModel(hour: Int, minute: Int = 10, displays: Int = 1) -> AppModel {
        let calendar = Calendar.current
        // Ahead of the real time, or the model's timers would fire at once.
        let day = calendar.date(byAdding: .day, value: 30, to: calendar.startOfDay(for: Date()))!
        time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        let model = AppModel(defaults: makeDefaults(), licenseLocked: false, clock: { [unowned self] in self.time })
        model.frontmostApp = { nil }
        model.displayManager.setDisplaysForTesting((1 ... displays).map { number in
            ManagedDisplay(
                id: CGDirectDisplayID(number), uuid: "uuid-\(number)", name: "Display \(number)", isBuiltIn: number == 1,
                profileName: "Display P3", supportsHardwareBrightness: number == 1, primaries: .displayP3
            )
        })
        model.skipsDisplays = false
        model.tick(now: time)
        return model
    }

    /// Something in every list, and every optional part open.
    private func makeBusyModel() -> AppModel {
        let model = makeLiveModel(hour: 22, displays: 2)
        model.setHold(kelvin: 2000)
        model.weekend.enabled = true
        model.setLight(.warmth(3400), forApp: "com.example.video", name: "Video")
        model.setLight(.trueColor, forApp: "com.example.paint", name: "Paint")
        model.tick(now: time)
        return model
    }

    private func reading(hour: Int, displays: Int = 1, _ change: (AppModel) -> Void = { _ in }) -> PanelReading {
        let model = makeLiveModel(hour: hour, displays: displays)
        change(model)
        model.tick(now: time)
        return PanelReading(model)
    }

    private func putColorAppInFront(of model: AppModel, on displays: Set<CGDirectDisplayID>) {
        model.frontmostApp = { .current }
        model.displaysShowing = { _ in displays }
        model.setLight(.trueColor, forApp: Bundle.main.bundleIdentifier ?? "", name: "Host")
        model.tick(now: time)
    }

    private func panelStates() -> [(name: String, model: AppModel, now: Date)] {
        func state(_ name: String, hour: Int, _ change: (AppModel) -> Void = { _ in }) -> (name: String, model: AppModel, now: Date) {
            let model = makeLiveModel(hour: hour)
            change(model)
            model.tick(now: time)
            return (name, model, time)
        }
        return [
            state("day", hour: 13),
            state("night", hour: 23),
            state("darkroom", hour: 23) { $0.darkroomEnabled = true },
            state("dusk", hour: 20),
            state("held", hour: 23) { $0.setHold(kelvin: 3200) },
            state("paused", hour: 21) { $0.pause(hours: 1) },
            state("off", hour: 21) { $0.enabled = false },
            state("locked", hour: 20) { $0.licenseLocked = true },
        ]
    }

    private func settings(
        _ pane: SettingsPane, model: AppModel? = nil, appearance: NSAppearance.Name = .darkAqua, height: CGFloat? = nil
    ) -> Stage {
        let size = NSSize(width: SettingsPane.width, height: height ?? pane.height)
        let view = SettingsView(pane: pane).environmentObject(model ?? makeModel()).frame(width: size.width, height: size.height)
        return Stage(view, size: size, appearance: appearance)
    }

    private func setup(isInstalled: Bool = true, appearance: NSAppearance.Name = .darkAqua) -> Stage {
        Stage(SetupView(finish: {}, isInstalled: isInstalled).environmentObject(makeModel()), size: NSSize(width: 480, height: 520), appearance: appearance)
    }
}

// MARK: - Stage

/// A view in a window that is never shown.
@MainActor
private final class Stage {
    private let window: FrontWindow
    private let host: NSView

    init<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name = .darkAqua) {
        host = NSHostingView(rootView: view)
        window = FrontWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        // Or the picture has the colors of whatever display this Mac has, rounded to 8 bits.
        window.colorSpace = .sRGB
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    deinit {
        MainActor.assumeIsolated { window.close() }
    }

    /// At `scale` 1 the way AppKit caches a view. A higher one shows the true color of thin strokes.
    func picture(_ name: String? = nil, scale: Int = 1) throws -> Picture {
        var rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        if scale > 1 {
            let large = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * scale, pixelsHigh: Int(host.bounds.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            )
            rep = try XCTUnwrap(large?.retagging(with: .sRGB))
            rep.size = host.bounds.size
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        let picture = try Picture(rep, size: host.bounds.size)
        if let name, let folder = ProcessInfo.processInfo.environment["EMBER_PANEL_PNG"] {
            try picture.data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        return picture
    }

    /// With the mouse, from the top left.
    func drag(from start: CGPoint, by distance: CGFloat) throws {
        window.orderFrontRegardless()
        func send(_ type: NSEvent.EventType, _ y: CGFloat) throws {
            try window.sendEvent(XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: start.x, y: host.bounds.height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )))
            settle()
        }
        try send(.leftMouseDown, start.y)
        for step in 1 ... 8 { try send(.leftMouseDragged, start.y + distance * CGFloat(step) / 8) }
        try send(.leftMouseUp, start.y + distance)
    }

    func focus(_ view: NSView) {
        window.makeFirstResponder(view)
        settle()
    }

    /// Where Tab stops. Sliders and buttons only take the focus with "Keyboard navigation" turned on.
    func keyboardStops() -> [NSView] {
        func stops(in view: NSView) -> [NSView] {
            (view.acceptsFirstResponder ? [view] : []) + view.subviews.flatMap(stops)
        }
        window.hasKeyboardNavigation = true
        window.recalculateKeyViewLoop()
        settle()
        return stops(in: host)
    }

    /// One of AppKit's `NS…ArrowFunctionKey`s, for whatever has the focus.
    func press(_ arrow: Int) {
        let codes: [Int: UInt16] = [
            NSLeftArrowFunctionKey: 123, NSRightArrowFunctionKey: 124, NSDownArrowFunctionKey: 125, NSUpArrowFunctionKey: 126,
        ]
        let text = String(UnicodeScalar(UInt16(arrow))!)
        if let code = codes[arrow], let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code
        ) {
            window.sendEvent(event)
        }
        settle()
    }

    /// SwiftUI picks up AppKit's focus and selection on the next turns of the run loop.
    private func settle() {
        for _ in 0 ..< 10 {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        host.layoutSubtreeIfNeeded()
    }

    /// The accessibility tree, flat. Skips the test on a system that doesn't build one for a hidden window.
    func elements() throws -> [Element] {
        Self.setAccessibility(true)
        host.layoutSubtreeIfNeeded()
        var found: [Element] = []
        func visit(_ object: Any) {
            guard let object = object as? NSObject, found.count < 2000 else { return }
            let element = Element(object, in: window)
            found.append(element)
            element.children.forEach(visit)
        }
        visit(host)
        if found.count < 3 {
            throw XCTSkip("no accessibility tree here")
        }
        return found
    }

    /// SwiftUI builds the tree once an assistive app has asked for it, which this is how they do.
    static func setAccessibility(_ isOn: Bool) {
        let setter = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        guard NSApp.responds(to: setter) else { return }
        _ = (NSApp as NSObject).perform(setter, with: NSNumber(value: isOn), with: "AXEnhancedUserInterface")
    }
}

/// Draws its controls as they look in front of somebody.
private final class FrontWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }

    var hasKeyboardNavigation = false
    /// Where AppKit and SwiftUI look the setting up. The setting itself is the whole Mac's.
    @objc(_allowsAnyValidResponder) private var allowsAnyValidResponder: Bool { hasKeyboardNavigation }
}

/// One element as VoiceOver gets it.
@MainActor
private struct Element {
    private let object: NSObject
    let role: String
    let name: String
    let help: String
    let isEnabled: Bool
    /// In points, from the top left of the window.
    let frame: CGRect
    private let value: String

    init(_ object: NSObject, in window: NSWindow) {
        self.object = object
        role = Self.read(object, "accessibilityRole", "AXRole") as? String ?? ""
        let label = Self.read(object, "accessibilityLabel", "AXDescription") as? String ?? ""
        let title = Self.read(object, "accessibilityTitle", "AXTitle") as? String ?? ""
        // In a form the text next to a switch is an element of its own.
        let titleElement = Self.read(object, "accessibilityTitleUIElement", "AXTitleUIElement") as? NSObject
        name = [label, title, titleElement.flatMap { Self.read($0, "accessibilityValue", "AXValue") as? String } ?? ""].first { !$0.isEmpty } ?? ""
        value = Self.read(object, "accessibilityValue", "AXValue") as? String ?? ""
        help = Self.read(object, "accessibilityHelp", "AXHelp") as? String ?? ""
        isEnabled = Self.read(object, "isAccessibilityEnabled", "AXEnabled") as? Bool ?? true
        let screen = (Self.read(object, "accessibilityFrame", "AXFrame") as? NSValue)?.rectValue ?? .zero
        let rect = window.convertFromScreen(screen)
        frame = CGRect(x: rect.minX, y: window.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// What it says: a text's value, or a control's name.
    var text: String {
        value.isEmpty ? name : value
    }

    var isText: Bool {
        ["AXStaticText", "AXHeading", "AXButton", "AXLink"].contains(role)
    }

    var children: [Any] {
        let key = role == "AXOutline" ? ("accessibilityRows", "AXRows") : ("accessibilityChildren", "AXChildren")
        return Self.read(object, key.0, key.1) as? [Any] ?? []
    }

    func press() {
        _ = object.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    func increment() {
        _ = object.perform(NSSelectorFromString("accessibilityPerformIncrement"))
    }

    func decrement() {
        _ = object.perform(NSSelectorFromString("accessibilityPerformDecrement"))
    }

    /// SwiftUI's elements answer to `NSAccessibilityProtocol` without conforming to it. The rows of an `NSOutlineView` only know
    /// the attributes from before it.
    private static func read(_ object: NSObject, _ getter: String, _ attribute: String) -> Any? {
        if object.responds(to: NSSelectorFromString(getter)) {
            return object.value(forKey: getter)
        }
        let older = NSSelectorFromString("accessibilityAttributeValue:")
        return object.responds(to: older) ? object.perform(older, with: attribute)?.takeUnretainedValue() : nil
    }
}

// MARK: - Pixels

private struct RGB: Hashable {
    var r: Double
    var g: Double
    var b: Double

    init(r: Double, g: Double, b: Double) {
        (self.r, self.g, self.b) = (r, g, b)
    }

    init(_ color: Color, over ground: Color? = nil) {
        let top = NSColor(color).usingColorSpace(.sRGB) ?? .magenta
        self.init(r: top.redComponent, g: top.greenComponent, b: top.blueComponent)
        if let ground {
            let under = RGB(ground), alpha = top.alphaComponent
            self.init(
                r: r * alpha + under.r * (1 - alpha), g: g * alpha + under.g * (1 - alpha), b: b * alpha + under.b * (1 - alpha)
            )
        }
    }

    /// WCAG 2.2.
    var luminance: Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    func contrast(with other: RGB) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Largest difference in any channel, 0 to 1.
    func distance(to other: RGB) -> Double {
        max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
    }
}

/// Addressed in points from the top left.
private struct Picture {
    let size: NSSize
    let data: Data
    private let rep: NSBitmapImageRep
    private let scale: Double

    init(_ rep: NSBitmapImageRep, size: NSSize) throws {
        self.rep = try XCTUnwrap(rep.converting(to: .sRGB, renderingIntent: .relativeColorimetric))
        data = try XCTUnwrap(self.rep.representation(using: .png, properties: [:]))
        self.size = size
        scale = Double(self.rep.pixelsWide) / size.width
    }

    var isFlat: Bool {
        isFlat(in: CGRect(origin: .zero, size: size))
    }

    /// One color, or close to it.
    func isFlat(in rect: CGRect) -> Bool {
        let values = pixels(in: rect).map(\.luminance)
        let mean = values.reduce(0, +) / Double(values.count)
        return values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count) < 1e-5
    }

    func color(at point: CGPoint) -> RGB {
        pixel(Int(point.x * scale), Int(point.y * scale))
    }

    func alpha(at point: CGPoint) -> Double {
        rep.colorAt(x: Int(point.x * scale), y: Int(point.y * scale)).map { Double($0.alphaComponent) } ?? 0
    }

    /// Between the most common color in `rect` and the one that stands out from it most.
    func strongestContrast(in rect: CGRect) -> Double {
        var counts: [RGB: Int] = [:]
        for pixel in pixels(in: rect) {
            counts[pixel, default: 0] += 1
        }
        guard let ground = counts.max(by: { $0.value < $1.value })?.key else { return 1 }
        return counts.keys.map { $0.contrast(with: ground) }.max() ?? 1
    }

    /// `strongestContrast` of the faintest line of text in `rect`. Rows of plain ground separate the lines.
    func faintestLine(in rect: CGRect) -> Double {
        let rows = rows(in: rect)
        var counts: [RGB: Int] = [:]
        for pixel in rows.joined() {
            counts[pixel, default: 0] += 1
        }
        guard let ground = counts.max(by: { $0.value < $1.value })?.key else { return 1 }
        var lines: [Double] = []
        var line = (contrast: 1.0, rows: 0)
        for row in rows + [[]] {
            let strongest = row.map { $0.contrast(with: ground) }.max() ?? 1
            if strongest > 1.05 {
                line = (max(line.contrast, strongest), line.rows + 1)
                continue
            }
            // Less than 3 points is an underline or the edge of something.
            if Double(line.rows) / scale >= 3 {
                lines.append(line.contrast)
            }
            line = (1, 0)
        }
        return lines.min() ?? 1
    }

    private func pixels(in rect: CGRect) -> [RGB] {
        Array(rows(in: rect).joined())
    }

    private func rows(in rect: CGRect) -> [[RGB]] {
        let xs = max(0, Int(rect.minX * scale)) ..< max(0, min(rep.pixelsWide, Int(rect.maxX * scale)))
        let ys = max(0, Int(rect.minY * scale)) ..< max(0, min(rep.pixelsHigh, Int(rect.maxY * scale)))
        return ys.map { y in xs.map { pixel($0, y) } }
    }

    private func pixel(_ x: Int, _ y: Int) -> RGB {
        var samples = [Int](repeating: 0, count: max(4, rep.samplesPerPixel))
        rep.getPixel(&samples, atX: x, y: y)
        let top = Double((1 << rep.bitsPerSample) - 1)
        return RGB(r: Double(samples[0]) / top, g: Double(samples[1]) / top, b: Double(samples[2]) / top)
    }
}
