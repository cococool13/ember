import AppKit
@testable import Ember
import SwiftUI
import XCTest

/// Draws the panel, Settings and setup off screen. Looks at the pixels, and at the accessibility tree that
/// VoiceOver and `LaunchSmokeTests` get. Set EMBER_PANEL_PNG to a folder to also write the pictures.
@MainActor
final class ScreenRenderTests: XCTestCase {
    private let looks = [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)]
    private let panelSize = NSSize(width: 340, height: 365)
    private let controls = ["AXButton", "AXCheckBox", "AXSlider", "AXTextField", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXLink"]

    override func tearDown() async throws {
        // Every test after this one would build the tree as well.
        Stage.setAccessibility(false)
    }

    // MARK: - Panel

    func testThePanelKeepsItsSizeInEveryState() throws {
        XCTAssertEqual(NSSize(width: Theme.panelWidth, height: Theme.panelHeight), panelSize)
        for (look, appearance) in looks {
            for state in panelStates() {
                let view = MenuBarView(clockOverride: state.now).environmentObject(state.model)
                XCTAssertEqual(NSHostingView(rootView: view).fittingSize, panelSize, "\(state.name), \(look)")
                let picture = try Stage(view, size: panelSize, appearance: appearance).picture("cue-\(state.name)-\(look)")
                XCTAssertEqual(picture.size, panelSize, "\(state.name), \(look)")
                XCTAssertFalse(picture.isFlat, "\(state.name), \(look)")
            }
        }
    }

    /// Nothing of the desktop behind the panel shows through and takes contrast away from its text.
    func testThePanelIsSolid() throws {
        for (look, appearance) in looks {
            let ground = RGB(look == "dark" ? PanelColors.dark.ground : PanelColors.light.ground)
            let picture = try Stage(MenuBarView().environmentObject(makeModel()), size: panelSize, appearance: appearance).picture()
            for point in [CGPoint(x: 8, y: 180), CGPoint(x: 332, y: 180), CGPoint(x: 170, y: 358)] {
                XCTAssertLessThan(picture.color(at: point).distance(to: ground), 0.01, "\(look) at \(point)")
            }
        }
    }

    func testThePanelSaysWhatTheScreenShows() {
        let night = cue(hour: 23)
        XCTAssertEqual([night.headline, night.light, night.detail], ["Night", "1,800 K", "Morning at 7:00 AM"])
        XCTAssertTrue(night.isWarm)
        XCTAssertNil(night.lockReason)

        // Without a tint there is nothing to turn red. An offset is a tint, by day as well.
        let red = cue(hour: 23) { $0.darkroomEnabled = true }
        XCTAssertEqual([red.headline, red.light], ["Darkroom", "Pure red"])
        let noon = cue(hour: 12) { $0.darkroomEnabled = true }
        XCTAssertEqual([noon.headline, noon.light], ["Daylight", "6,500 K"])
        XCTAssertTrue(noon.detail.hasPrefix("Darkroom starts at"), noon.detail)
        let redNoon = cue(hour: 12) { $0.darkroomEnabled = true; $0.setNudge(kelvin: -200) }
        XCTAssertEqual([redNoon.headline, redNoon.light], ["Darkroom", "Pure red"])

        let peek = cue(hour: 23) { $0.setPeekingTrueColor(true) }
        XCTAssertEqual([peek.headline, peek.light], ["True color", "6,500 K"])
        XCTAssertFalse(peek.isWarm)
    }

    /// The line under the dial is the only place for the end of night light, the wind-down and the warning about the times.
    func testANudgeOnlyTakesTheLineOfTheNextPhase() {
        func nudge(_ model: AppModel) {
            model.setNudge(kelvin: -300, dim: -0.05)
        }
        let nudged = cue(hour: 23, nudge)
        XCTAssertEqual([nudged.light, nudged.detail], ["1,500 K", "300 K warmer, 5% dimmer"], "the schedule alone asks for 1,800")
        XCTAssertTrue(nudged.isNudged)

        let held = cue(hour: 20) { _ = $0.nightNow(now: self.time); nudge($0) }
        XCTAssertTrue(held.detail.hasPrefix("Night light until"), held.detail)
        let last = cue(hour: 22, minute: 40, nudge)
        XCTAssertEqual(last.detail, "Last 20m before bed")
        let short = cue(hour: 8) { $0.bed = ClockTime(hour: 7, minute: 30); $0.setNudge(kelvin: 400) }
        XCTAssertEqual(short.detail, "Check your wake and bed times")
    }

    /// `AppModel.showPreview` keeps Darkroom, so the reading does as well.
    func testAPreviewReadsWhatTheMainDisplayGets() {
        func preview(_ change: (AppModel) -> Void) -> PanelCue {
            cue(hour: 12) { model in
                change(model)
                model.scrub(to: 1, minute: 23 * 60 + 30)
            }
        }
        let plain = preview { _ in }
        XCTAssertEqual([plain.headline, plain.light, plain.detail], ["Night", "1,800 K", "Preview"])
        XCTAssertEqual(preview { $0.darkroomEnabled = true }.light, "Pure red")
        let noon = cue(hour: 23) { model in
            model.darkroomEnabled = true
            model.scrub(to: DialGeometry.progress(minute: 12 * 60, plan: model.state.plan), minute: 12 * 60)
        }
        XCTAssertEqual([noon.headline, noon.light, noon.detail], ["Daylight", "6,500 K", "Preview"], "nothing there to turn red")
    }

    /// "The rest stays warm" was there with every display in true color.
    func testAColorAppOnlyLeavesWarmWhatIsWarm() {
        func detail(hour: Int = 23, shownOn displays: Set<CGDirectDisplayID>) -> String {
            cue(hour: hour, displays: 2) { model in
                self.putColorAppInFront(of: model, on: displays)
            }.detail
        }
        let name = NSRunningApplication.current.localizedName ?? ""
        XCTAssertEqual(detail(shownOn: [2]), "Other displays stay warm")
        XCTAssertEqual(detail(shownOn: [1, 2]), "While \(name) is in front")
        XCTAssertEqual(detail(shownOn: []), "While \(name) is in front", "without a window it could be on any display")
        XCTAssertEqual(detail(hour: 12, shownOn: [2]), "While \(name) is in front", "nothing is warm by day")
    }

    func testTheDialNamesTheWayToAPreview() {
        XCTAssertEqual(cue(hour: 21) { $0.pause(hours: 1) }.lockReason, "Resume to preview")
        XCTAssertEqual(cue(hour: 21) { $0.enabled = false }.lockReason, "Turn Ember on to preview")
        XCTAssertEqual(cue(hour: 21) { $0.licenseLocked = true }.lockReason, "Activate Ember to preview")
    }

    func testTheHUDHoldsStillWhileAValueMoves() throws {
        func size(_ message: HUDMessage) -> NSSize {
            NSHostingView(rootView: CoalHUDView(state: shown(message))).fittingSize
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

        let paused = HUDMessage(title: "Paused", subtitle: "True color for 1 hour", lit: false)
        for (look, appearance) in looks {
            let stage = Stage(CoalHUDView(state: shown(paused)), size: size(paused), appearance: appearance)
            let texts = try stage.elements().filter(\.isText)
            XCTAssertEqual(texts.count, 2)
            let picture = try stage.picture("hud-\(look)", scale: 3)
            for text in texts {
                XCTAssertGreaterThanOrEqual(picture.strongestContrast(in: text.frame), 4.5, "\(text.text), \(look)")
            }
        }
    }

    /// `AppModel.scrub` refuses while a color app is in front. The dial used to look and feel live on a second display.
    func testTheDialLocksWhileAColorAppIsInFront() throws {
        func dial(_ change: (AppModel) -> Void) throws -> (model: AppModel, slider: Element, ring: Double) {
            let model = makeLiveModel(hour: 13, displays: 2)
            change(model)
            let stage = Stage(MenuBarView(clockOverride: time).environmentObject(model), size: panelSize)
            let slider = try XCTUnwrap(try stage.elements().first { $0.name == "24-hour dial" })
            // Noon, where the ring is white.
            return (model, slider, try stage.picture().color(at: CGPoint(x: 170, y: 53)).luminance)
        }
        let free = try dial { _ in }
        XCTAssertTrue(free.slider.isEnabled)
        free.slider.increment()
        XCTAssertNotNil(free.model.preview, "the dial previews")

        let locked = try dial { model in
            self.putColorAppInFront(of: model, on: [2])
            XCTAssertTrue(model.isActive, "the other display is still Ember's")
        }
        XCTAssertNotNil(locked.model.colorAppName)
        XCTAssertNotNil(PanelCue(locked.model).lockReason)
        XCTAssertFalse(locked.slider.isEnabled)
        locked.slider.increment()
        XCTAssertNil(locked.model.preview)
        XCTAssertLessThan(locked.ring, free.ring / 3, "and it looks like it")
    }

    // MARK: - Settings and setup

    /// Coal to every edge in both system appearances. A material here let the desktop's colors through.
    func testSettingsAndSetupAreSolidCoal() throws {
        for (look, appearance) in looks {
            for (name, stage) in [
                ("settings", settings(appearance: appearance)), ("settings-busy", settings(model: makeBusyModel(), appearance: appearance, height: 1100)),
                ("setup", setup(appearance: appearance)), ("setup-elsewhere", setup(isInstalled: false, appearance: appearance)),
            ] {
                let picture = try stage.picture("\(name)-\(look)", scale: 2)
                XCTAssertFalse(picture.isFlat, "\(name), \(look)")
                for x in [4, picture.size.width - 4] {
                    XCTAssertLessThan(picture.color(at: CGPoint(x: x, y: 300)).distance(to: RGB(Theme.coal)), 0.01, "\(name), \(look)")
                }
            }
        }
    }

    /// `LaunchSmokeTests` finds Settings by "Sleep schedule".
    func testSettingsKeepsItsNames() throws {
        let texts = try settings(model: makeBusyModel(), height: 1400).elements().map(\.text)
        for name in ["Sleep schedule", "Display & location", "App", "Weekend wake", "Weekend bedtime"] {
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

    func testEveryControlHasAName() throws {
        func check(_ stage: Stage, _ place: String) throws {
            let found = try stage.elements().filter { controls.contains($0.role) }
            XCTAssertFalse(found.isEmpty, place)
            for control in found {
                XCTAssertFalse(control.name.isEmpty, "\(control.role) at \(control.frame) without a name in \(place)")
            }
        }
        try check(settings(model: makeBusyModel(), height: 1400), "settings")
        try check(setup(), "setup")
        for state in panelStates() {
            try check(Stage(MenuBarView().environmentObject(state.model), size: panelSize), state.name)
        }
    }

    /// With "Keyboard navigation" turned on in System Settings. A link inside a `Text` is out of reach, and says it is disabled.
    func testTabReachesEveryControl() throws {
        func check(_ stage: Stage, _ place: String) throws {
            let usable = try stage.elements().filter { controls.contains($0.role) && ($0.isEnabled || $0.role == "AXLink") }
            XCTAssertGreaterThanOrEqual(stage.keyboardStops().count, usable.count, "\(usable.map(\.name)) in \(place)")
        }
        try XCTSkipIf(settings().keyboardStops().isEmpty, "no keyboard navigation here")
        try check(settings(model: makeBusyModel(), height: 1400), "settings")
        try check(setup(), "setup")
        for state in panelStates() {
            try check(Stage(MenuBarView(clockOverride: state.now).environmentObject(state.model), size: panelSize), state.name)
        }
    }

    /// VoiceOver's box, and the click it sends, have to land on the choice they belong to.
    func testEveryChoiceIsWhereItIsDrawn() throws {
        let names = ["Gentle", "Standard", "Deep"], stage = Stage(MenuBarView().environmentObject(makeModel()), size: panelSize)
        let choices = try stage.elements().filter { $0.role == "AXRadioButton" && names.contains($0.name) }
        XCTAssertEqual(choices.map(\.name), names)
        let width = (324.0 - 16) / CGFloat(names.count)
        for (index, choice) in choices.enumerated() {
            XCTAssertEqual(choice.frame.midX, 16 + width * (CGFloat(index) + 0.5), accuracy: width / 4, choice.name)
        }
    }

    // MARK: - Contrast

    func testTextColorsClearAA() {
        for ground in [Theme.coal, Theme.coalRaised] {
            for text in [Theme.ashInk, Theme.ash2] {
                XCTAssertGreaterThanOrEqual(RGB(text).contrast(with: RGB(ground)), 4.5)
            }
        }
        XCTAssertGreaterThanOrEqual(RGB(Theme.ember).contrast(with: RGB(Theme.coal)), 4.5)
        XCTAssertLessThan(RGB(Theme.ember).contrast(with: RGB(Theme.coalRaised)), 4.5, "the reason Ember text stays on Coal")

        for colors in [PanelColors.dark, .light] {
            let chosen = RGB(colors.chosen, over: colors.ground)
            for text in [colors.ink, colors.quiet] {
                XCTAssertGreaterThanOrEqual(RGB(text).contrast(with: RGB(colors.ground)), 4.5)
                XCTAssertGreaterThanOrEqual(RGB(text).contrast(with: chosen), 4.5)
            }
            XCTAssertGreaterThanOrEqual(RGB(colors.accent).contrast(with: RGB(colors.ground)), 4.5)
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
            XCTAssertGreaterThan(ratios.count, 4, place)
            for (text, ratio) in ratios {
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\"\(text)\" in \(place)")
            }
            if let lowest = ratios.min(by: { $0.1 < $1.1 }) {
                print("EMBER_CONTRAST \(place): \(ratios.count) texts, lowest \(String(format: "%.2f", lowest.1)) \"\(lowest.0)\"")
            }
        }
        try audit(settings(model: makeBusyModel(), height: 1400), "settings")
        try audit(setup(), "setup")
        for (look, appearance) in looks {
            for state in panelStates() {
                let view = MenuBarView(clockOverride: state.now).environmentObject(state.model)
                try audit(Stage(view, size: panelSize, appearance: appearance), "\(state.name) panel, \(look)")
            }
        }
    }

    // MARK: - Fine-tuning

    /// VoiceOver moves a slider by the step it shows, and back to exactly nothing.
    func testFineTuningByStep() throws {
        let model = makeLiveModel(hour: 22)
        func slider() throws -> Element {
            try XCTUnwrap(try settings(model: model, height: 1400).elements().first { $0.name == "Color temperature" })
        }
        try slider().increment()
        XCTAssertEqual(model.manualKelvinOffset, 50, accuracy: 1e-6)
        try slider().decrement()
        XCTAssertEqual(model.manualKelvinOffset, 0)
        try slider().decrement()
        XCTAssertEqual(model.manualKelvinOffset, -50, accuracy: 1e-6)
    }

    /// Left alone, the system's slider jumps 5% of its range: whole hours here, and no way to +5.5 h.
    func testArrowKeysMoveASliderByOneStep() throws {
        struct SteppedSlider: View {
            @State private var hours = 0.0
            var changed: (Double) -> Void

            var body: some View {
                ControlSlider(title: "Offset", value: $hours, range: -12 ... 12, step: 0.5, neutral: 0, reading: "", ends: ("", ""))
                    .onChange(of: hours) { changed(hours) }
            }
        }
        var hours = 0.0
        let stage = Stage(SteppedSlider { hours = $0 }, size: NSSize(width: 400, height: 60))
        stage.focus(try XCTUnwrap(stage.keyboardStops().first))
        let values = [NSRightArrowFunctionKey, NSUpArrowFunctionKey, NSLeftArrowFunctionKey, NSDownArrowFunctionKey].map { arrow in
            stage.press(arrow)
            return hours
        }
        XCTAssertEqual(values, [0.5, 1, 0.5, 0])
    }

    func testANudgeIsDescribedByWhatItDoes() {
        let plan = Schedule.plan(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil)
        let day = Schedule.state(elapsed: 6 * 60, plan: plan), night = Schedule.state(elapsed: plan.awakeMinutes, plan: plan)
        XCTAssertNil(ControlFormat.nudge(kelvin: 0, dim: 0, on: night))
        XCTAssertNil(ControlFormat.nudge(kelvin: 200, dim: 0.1, on: day), "6500 K at full brightness is the top")
        XCTAssertEqual(ControlFormat.nudge(kelvin: 200, dim: 0, on: night), "200 K cooler")
        XCTAssertEqual(ControlFormat.nudge(kelvin: -1000, dim: 0.1, on: night), "600 K warmer, 10% brighter", "1200 K is the floor")
        XCTAssertEqual([-0.08, 0, 0.1].map(ControlFormat.percentOffset), ["−8%", "0%", "+10%"])
    }

    // MARK: - Visual Regressions

    func testInactiveDialMasterSwitchAndHUDRegressions() throws {
        // 1. Inactive DayDial ring is strictly monochrome (no warm amber bleed on bottom arc).
        let offModel = makeLiveModel(hour: 21)
        offModel.enabled = false
        offModel.tick(now: time)
        let offPicture = try Stage(MenuBarView(clockOverride: time).environmentObject(offModel), size: panelSize).picture(scale: 2)
        // Bottom of the 170 pt ring centered at x=170 (header 24 + top 12 + topPad 12 = 48 -> bottom ring stroke around y=213).
        let bottomRing = offPicture.color(at: CGPoint(x: 170, y: 213))
        XCTAssertLessThan(max(abs(bottomRing.r - bottomRing.g), abs(bottomRing.g - bottomRing.b)), 0.02, "inactive ring must be true monochrome: \(bottomRing)")

        // 2. Master switch clears WCAG 1.4.11 (>= 3.5:1) ON track in both dark and light appearances, and disables when locked.
        for (look, appearance) in looks {
            let activeModel = makeLiveModel(hour: 13)
            let stage = Stage(MenuBarView(clockOverride: time).environmentObject(activeModel), size: panelSize, appearance: appearance)
            let toggle = try XCTUnwrap(try stage.elements().first { $0.role == "AXCheckBox" && $0.name == "Ember" })
            XCTAssertTrue(toggle.isEnabled, look)
            let picture = try stage.picture(scale: 3)
            let ground = RGB(look == "dark" ? PanelColors.dark.ground : PanelColors.light.ground)
            // Sample Ember ON track near left side of the 32x18 pill (away from right-aligned knob).
            let trackPoint = CGPoint(x: toggle.frame.minX + 7, y: toggle.frame.midY)
            XCTAssertGreaterThanOrEqual(picture.color(at: trackPoint).contrast(with: ground), 3.5, "master switch contrast in \(look)")
        }
        let lockedModel = makeLiveModel(hour: 20)
        lockedModel.licenseLocked = true
        let lockedStage = Stage(MenuBarView(clockOverride: time).environmentObject(lockedModel), size: panelSize)
        let lockedToggle = try XCTUnwrap(try lockedStage.elements().first { $0.role == "AXCheckBox" && $0.name == "Ember" })
        XCTAssertFalse(lockedToggle.isEnabled, "master switch must disable while locked")

        // 3. CoalHUD stays dark Coal even when hosted in light (.aqua) appearance.
        let hudState = HUDState()
        hudState.message = HUDMessage(title: "Paused", subtitle: "True color for 1 hour", lit: false)
        hudState.shown = true
        let hudSize = NSHostingView(rootView: CoalHUDView(state: hudState)).fittingSize
        let darkHUD = try Stage(CoalHUDView(state: hudState), size: hudSize, appearance: .darkAqua).picture(scale: 2)
        let lightHUD = try Stage(CoalHUDView(state: hudState), size: hudSize, appearance: .aqua).picture(scale: 2)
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
        model.setNudge(kelvin: -100)
        model.weekend.enabled = true
        model.addColorApp(bundleID: "com.example.video", name: "Video")
        model.tick(now: time)
        return model
    }

    private func cue(
        hour: Int, minute: Int = 10, displays: Int = 1, _ change: (AppModel) -> Void = { _ in }
    ) -> PanelCue {
        let model = makeLiveModel(hour: hour, minute: minute, displays: displays)
        change(model)
        model.tick(now: time)
        return PanelCue(model)
    }

    private func putColorAppInFront(of model: AppModel, on displays: Set<CGDirectDisplayID>) {
        model.frontmostApp = { .current }
        model.displaysShowing = { _ in displays }
        model.addColorApp(bundleID: Bundle.main.bundleIdentifier ?? "", name: "Host")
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
            state("nudged", hour: 23) { $0.setNudge(kelvin: -300, dim: -0.05) },
            state("preview", hour: 13) { $0.scrub(to: 0.95) },
            state("paused", hour: 21) { $0.pause(hours: 1) },
            state("off", hour: 21) { $0.enabled = false },
            state("locked", hour: 20) { $0.licenseLocked = true },
        ]
    }

    /// With "Fine-tune" open.
    private func settings(model: AppModel? = nil, appearance: NSAppearance.Name = .darkAqua, height: CGFloat = 680) -> Stage {
        let size = NSSize(width: 520, height: height)
        let view = SettingsView(showsFineTuning: true).environmentObject(model ?? makeModel()).frame(width: size.width, height: size.height)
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
