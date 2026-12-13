import AppKit
@testable import Ember
import SwiftUI
import XCTest

/// Draws the panel and every pane of the main window off screen. Looks at the pixels, and at the accessibility tree that
/// VoiceOver and `LaunchSmokeTests` get. Set EMBER_PANEL_PNG to a folder to also write the pictures.
@MainActor
final class ControlRoomRenderTests: XCTestCase {
    private let tabs = ["light", "displays", "room", "schedule", "intelligence", "about"]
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
        let redNoon = cue(hour: 12) { $0.darkroomEnabled = true; $0.displayManager.setKelvinOffset(-200, for: "uuid-1") }
        XCTAssertEqual([redNoon.headline, redNoon.light], ["Darkroom", "Pure red"])

        let peek = cue(hour: 23) { $0.setPeekingTrueColor(true) }
        XCTAssertEqual([peek.headline, peek.light], ["True color", "6,500 K"])
        XCTAssertFalse(peek.isWarm)
        let loupe = cue(hour: 23) { $0.loupeModeEnabled = true; $0.setPeekingTrueColor(true) }
        XCTAssertEqual(loupe.headline, "Loupe")
    }

    func testAnAppProfileNamesItself() {
        func profile(_ preset: OpticalAppProfile.Preset, darkroom: Bool = false) -> PanelCue {
            cue(hour: 23) { model in
                model.darkroomEnabled = darkroom
                model.contextMonitor.appProfiles = [
                    OpticalAppProfile(bundleID: Bundle.main.bundleIdentifier ?? "", appName: "Books", look: .preset(preset)),
                ]
                model.contextMonitor.refreshCinemaState(frontmostApp: .current)
            }
        }
        let reading = profile(.reading)
        XCTAssertEqual([reading.headline, reading.light, reading.detail], ["Reading", "3,400 K", "While Books is in front"])
        XCTAssertTrue(reading.isWarm)
        for plain in [profile(.trueColor), profile(.trueColor, darkroom: true)] {
            XCTAssertEqual([plain.headline, plain.light], ["True color", "6,500 K"])
            XCTAssertFalse(plain.isWarm)
        }
    }

    /// The line under the dial is the only place for the end of night light, the wind-down and the warning about the times.
    func testANudgeOnlyTakesTheLineOfTheNextPhase() {
        func nudge(_ model: AppModel) {
            model.handleCommand(.setManual(kelvin: model.state.kelvin - 300, dim: model.state.dim - 0.05))
        }
        let nudged = cue(hour: 23, nudge)
        XCTAssertEqual([nudged.light, nudged.detail], ["1,500 K", "300 K warmer, 5% dimmer"], "the schedule alone asks for 1,800")
        XCTAssertTrue(nudged.isNudged)
        let window = cue(hour: 23, inMainWindow: true, nudge)
        XCTAssertEqual([window.light, window.detail], ["1,500 K", "Morning at 7:00 AM"], "a card of its own has the nudge")

        let held = cue(hour: 20) { _ = $0.nightNow(now: self.time); nudge($0) }
        XCTAssertTrue(held.detail.hasPrefix("Night light until"), held.detail)
        let last = cue(hour: 22, minute: 40, nudge)
        XCTAssertEqual(last.detail, "Last 20m before bed")
        let short = cue(hour: 8) { $0.bed = ClockTime(hour: 7, minute: 30); $0.handleCommand(.setManual(kelvin: 2400, dim: nil)) }
        XCTAssertEqual(short.detail, "Check your wake and bed times")
    }

    /// `AppModel.showPreview` keeps each display's pin and offsets, so the reading does as well.
    func testAPreviewReadsWhatTheMainDisplayGets() {
        func preview(_ change: (AppModel) -> Void) -> PanelCue {
            cue(hour: 12) { model in
                change(model)
                model.scrub(to: 1, minute: 23 * 60 + 30)
            }
        }
        let plain = preview { _ in }
        XCTAssertEqual([plain.headline, plain.light, plain.detail], ["Night", "1,800 K", "Preview"])
        XCTAssertEqual(preview { $0.displayManager.setKelvinOffset(-300, for: "uuid-1") }.light, "1,500 K")
        let pinned = preview { $0.displayManager.setPinnedTrueColor(true, for: "uuid-1") }
        XCTAssertEqual([pinned.light, pinned.detail], ["6,500 K", "Display 1 is pinned to true color"])
        XCTAssertFalse(pinned.isWarm)

        XCTAssertEqual(preview { $0.darkroomEnabled = true }.light, "Pure red")
        let noon = cue(hour: 23) { model in
            model.darkroomEnabled = true
            model.scrub(to: DialGeometry.progress(minute: 12 * 60, plan: model.state.plan), minute: 12 * 60)
        }
        XCTAssertEqual([noon.headline, noon.light, noon.detail], ["Daylight", "6,500 K", "Preview"], "nothing there to turn red")
    }

    /// "The rest stays warm" was there with every display in true color.
    func testAColorAppOnlyLeavesWarmWhatIsWarm() {
        func detail(hour: Int = 23, shownOn displays: Set<CGDirectDisplayID>, _ change: (AppModel) -> Void = { _ in }) -> String {
            cue(hour: hour, displays: 2) { model in
                self.putColorAppInFront(of: model, on: displays)
                change(model)
            }.detail
        }
        let name = NSRunningApplication.current.localizedName ?? ""
        XCTAssertEqual(detail(shownOn: [2]), "Other displays stay warm")
        XCTAssertEqual(detail(shownOn: [2]) { $0.apertureModeEnabled = true }, "\(name) only, the rest stays warm")
        XCTAssertEqual(detail(shownOn: [1, 2]), "While \(name) is in front")
        XCTAssertEqual(detail(shownOn: []), "While \(name) is in front", "without a window it could be on any display")
        XCTAssertEqual(detail(shownOn: [2]) { $0.displayManager.setPinnedTrueColor(true, for: "uuid-1") }, "While \(name) is in front")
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

    // MARK: - Main window

    func testEveryTabDraws() throws {
        for (look, appearance) in looks {
            var pictures: Set<Data> = []
            for tab in tabs {
                let picture = try mainWindow(tab, appearance: appearance).picture("tab-\(tab)-\(look)")
                XCTAssertEqual(picture.size, NSSize(width: 660, height: 556), tab)
                XCTAssertFalse(picture.isFlat, "\(tab), \(look)")
                XCTAssertFalse(picture.isFlat(in: CGRect(x: 190, y: 0, width: 470, height: 556)), "nothing in the \(tab) pane, \(look)")
                pictures.insert(picture.data)
            }
            XCTAssertEqual(pictures.count, tabs.count, "two tabs look the same, \(look)")
        }
    }

    /// Coal to every edge, in both columns and both system appearances. A material here let the desktop's colors through.
    func testTheMainWindowIsSolidCoal() throws {
        for (look, appearance) in looks {
            for tab in tabs {
                let picture = try mainWindow(tab, appearance: appearance).picture()
                for point in [CGPoint(x: 90, y: 400), CGPoint(x: 90, y: 550), CGPoint(x: 186, y: 300), CGPoint(x: 655, y: 300)] {
                    XCTAssertLessThan(picture.color(at: point).distance(to: RGB(Theme.coal)), 0.01, "\(tab), \(look) at \(point)")
                }
            }
        }
    }

    /// The icons were dark on dark, and the selected row had a second pill under its own.
    func testSidebarRowsReadOnCoalWithOnePill() throws {
        for (selected, tab) in tabs.enumerated() {
            let stage = mainWindow(tab)
            let rows = try XCTUnwrap(stage.sidebar, "no sidebar").map { $0.convert($0.bounds, to: nil) }
            XCTAssertEqual(rows.count, tabs.count)
            let picture = try stage.picture()
            for (index, rect) in rows.enumerated() {
                let row = CGRect(x: rect.minX, y: 556 - rect.maxY, width: rect.width, height: rect.height).insetBy(dx: 0, dy: 4)
                let icon = picture.strongestContrast(in: CGRect(x: 14, y: row.minY, width: 30, height: row.height))
                let label = picture.strongestContrast(in: CGRect(x: 46, y: row.minY, width: 110, height: row.height))
                XCTAssertGreaterThanOrEqual(icon, 3, "icon \(index) with \(tab) selected")
                XCTAssertGreaterThanOrEqual(label, 4.5, "label \(index) with \(tab) selected")

                // The pill starts 10 points in. Inside it lies its own color, outside it Coal, and nothing else shows.
                let inside = picture.color(at: CGPoint(x: 13, y: row.midY)), outside = picture.color(at: CGPoint(x: 4, y: row.midY))
                XCTAssertLessThan(inside.distance(to: RGB(index == selected ? Theme.coalRaised : Theme.coal)), 0.01, "row \(index), \(tab)")
                XCTAssertLessThan(outside.distance(to: RGB(Theme.coal)), 0.01, "row \(index), \(tab)")
            }
        }
    }

    /// The pill takes the place of the system's selection, so it has to show the focus as well.
    func testTheSidebarWorksFromTheKeyboard() throws {
        let stage = mainWindow("light")
        let row = try XCTUnwrap(stage.sidebar?.first)
        let table = try XCTUnwrap(row.superview as? NSTableView)
        let edge = CGPoint(x: 10, y: 556 - row.convert(row.bounds, to: nil).midY)
        XCTAssertLessThan(try stage.picture().color(at: edge).distance(to: RGB(Theme.steel)), 0.01)

        stage.focus(table)
        XCTAssertGreaterThanOrEqual(try stage.picture().color(at: edge).contrast(with: RGB(Theme.coal)), 3)
        stage.press(NSDownArrowFunctionKey)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertTrue(try stage.elements().contains { $0.name == "Pin true color" }, "the pane follows")
    }

    /// The About pane asked for 2,545 points of height, and the window couldn't show it.
    func testEveryTabFitsTheSmallestWindow() {
        let smallest = NSSize(width: 660, height: 556)
        for tab in tabs {
            let needed = Stage(MainWindowView(selection: tab).environmentObject(makeModel()), size: smallest).neededSize
            XCTAssertGreaterThan(needed.height, 0, "nothing measured for \(tab)")
            XCTAssertLessThanOrEqual(needed.width, smallest.width, tab)
            XCTAssertLessThanOrEqual(needed.height, smallest.height, tab)
        }
    }

    /// `LaunchSmokeTests` finds the sidebar by "Sleep schedule".
    func testTheSidebarKeepsItsNames() throws {
        let names = ["Your light", "Displays", "Room & sensor", "Sleep schedule", "Intelligence", "About"]
        for tab in tabs {
            let texts = try mainWindow(tab).elements().map(\.text)
            for name in names {
                XCTAssertTrue(texts.contains(name), "\(name) is missing with \(tab) selected")
            }
        }
    }

    func testEveryControlHasAName() throws {
        func check(_ stage: Stage, _ place: String) throws {
            let found = try stage.elements().filter { controls.contains($0.role) }
            XCTAssertFalse(found.isEmpty, place)
            for control in found {
                XCTAssertFalse(control.name.isEmpty, "\(control.role) without a name in \(place)")
            }
        }
        for tab in tabs {
            try check(mainWindow(tab, model: makeBusyModel(), height: 2400), tab)
        }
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
        try XCTSkipIf(mainWindow("light").keyboardStops().isEmpty, "no keyboard navigation here")
        for tab in tabs {
            try check(mainWindow(tab, model: makeBusyModel(), height: 2400), tab)
        }
        for state in panelStates() {
            try check(Stage(MenuBarView(clockOverride: state.now).environmentObject(state.model), size: panelSize), state.name)
        }
    }

    /// VoiceOver's box, and the click it sends, have to land on the choice they belong to.
    func testEveryChoiceIsWhereItIsDrawn() throws {
        func check(_ names: [String], in stage: Stage, from left: CGFloat, to right: CGFloat) throws {
            let choices = try stage.elements().filter { $0.role == "AXRadioButton" && names.contains($0.name) }
            XCTAssertEqual(choices.map(\.name), names)
            let width = (right - left) / CGFloat(names.count)
            for (index, choice) in choices.enumerated() {
                XCTAssertEqual(choice.frame.midX, left + width * (CGFloat(index) + 0.5), accuracy: width / 4, choice.name)
            }
        }
        try check(["Gentle", "Standard", "Deep"], in: Stage(MenuBarView().environmentObject(makeModel()), size: panelSize), from: 16, to: 324)
        try check(["Gentle", "Standard", "Deep"], in: mainWindow("schedule", height: 2000), from: 220, to: 620)
        try check(["Hue Bridge", "WLED", "Webhook"], in: mainWindow("room", height: 2000), from: 220, to: 620)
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
            let ratios = try stage.elements().filter { $0.isText && $0.frame.width > 4 }.map { element in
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
        for tab in tabs {
            try audit(mainWindow(tab, model: makeBusyModel(), height: 2400), tab)
        }
        for (look, appearance) in looks {
            for state in panelStates() {
                let view = MenuBarView(clockOverride: state.now).environmentObject(state.model)
                try audit(Stage(view, size: panelSize, appearance: appearance), "\(state.name) panel, \(look)")
            }
        }
    }

    // MARK: - Panes

    /// The plan for the flight out stays until somebody ends it. It used to hide the offer for the flight home.
    func testANewTimeZoneIsOfferedDuringATrip() throws {
        let model = makeModel()
        let rhythm = model.rhythm
        XCTAssertNil(TravelOffer(rhythm))
        rhythm.startTravelShift(destination: "Tokyo", offsetHours: 9, startDate: daysAgo(10))
        XCTAssertNil(TravelOffer(rhythm), "nothing new yet")
        try moveClock(of: rhythm, by: -5)
        XCTAssertNotNil(rhythm.travelPlan)
        let offer = try XCTUnwrap(TravelOffer(rhythm, zone: XCTUnwrap(TimeZone(identifier: "America/New_York"))))
        XCTAssertEqual([offer.hours, offer.shift], [-5, -5])
        XCTAssertEqual([offer.place, offer.replaces], ["New York", "Tokyo"])

        func button(_ name: String) throws -> Element {
            try XCTUnwrap(
                try mainWindow("schedule", model: model, height: 2000).elements().first { $0.role == "AXButton" && $0.name.hasPrefix(name) }
            )
        }
        try button("End plan").press()
        XCTAssertNil(rhythm.travelPlan)
        XCTAssertNil(try XCTUnwrap(TravelOffer(rhythm), "ending the old plan doesn't answer the offer").replaces)
        try button("Adapt to").press()
        XCTAssertEqual(rhythm.travelPlan?.offsetHours, -5)
        XCTAssertNil(TravelOffer(rhythm))
    }

    /// Two days after a flight 5 hours east, 2 of the 5 hours are still to go. Back home that is 3 hours early, not 5.
    func testThePlanHomeStartsWhereTheLastOneStopped() throws {
        func offer(_ plan: Double, daysAgo days: Int, clock jump: Double) throws -> (TravelOffer, CircadianRhythm) {
            let rhythm = makeModel().rhythm
            rhythm.startTravelShift(destination: "London", offsetHours: plan, startDate: daysAgo(days))
            try moveClock(of: rhythm, by: jump)
            return (try XCTUnwrap(TravelOffer(rhythm)), rhythm)
        }
        let (early, rhythm) = try offer(5, daysAgo: 2, clock: -5)
        XCTAssertEqual([early.hours, early.shift], [-5, -3])
        rhythm.accept(early)
        let times = rhythm.effectiveSchedule(
            on: Date(), weekdayWake: ClockTime(hour: 7, minute: 0), weekdayBed: ClockTime(hour: 23, minute: 0)
        )
        XCTAssertEqual(times.wake, ClockTime(hour: 4, minute: 0))

        XCTAssertEqual(try offer(5, daysAgo: 30, clock: -5).0.shift, -5, "long settled")
        XCTAssertEqual(try offer(5, daysAgo: 0, clock: 5).0.shift, 5, "entered ahead of this flight")
        XCTAssertEqual(try offer(-10, daysAgo: 0, clock: -8).0.shift, 6, "the shorter way around")

        let (dayTrip, home) = try offer(5, daysAgo: 0, clock: -5)
        XCTAssertTrue(dayTrip.isBackToNormal)
        home.accept(dayTrip)
        XCTAssertNil(home.travelPlan)
        XCTAssertNil(TravelOffer(home))
    }

    func testThereIsNoScoreWithoutReadings() throws {
        let model = makeLiveModel(hour: 9)
        XCTAssertNil(model.circadianSummary.morningLight)
        XCTAssertNil(model.circadianSummary.eveningLight)
        let texts = try mainWindow("schedule", model: model, height: 2000).elements().map(\.text)
        for name in ["Morning light", "Evening light"] {
            let reading = try XCTUnwrap(texts.first { $0.hasPrefix(name) }, "\(texts)")
            XCTAssertNil(reading.range(of: "^\(name), [0-9]", options: .regularExpression), reading)
        }
    }

    func testPreviewBreathPlaysItOnce() throws {
        let model = makeLiveModel(hour: 21)
        func button() throws -> Element {
            try XCTUnwrap(try mainWindow("schedule", model: model, height: 2000).elements().first { $0.name == "Preview breath" })
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(try button().isEnabled)
            return
        }
        XCTAssertTrue(try button().isEnabled)
        try button().press()
        XCTAssertTrue(model.isBreathing)
        XCTAssertFalse(try button().isEnabled, "one at a time")
        model.cancelCandleBreath()
        XCTAssertTrue(try button().isEnabled)
    }

    /// VoiceOver moves a slider by the step it shows, and back to exactly nothing.
    func testFineTuningByStep() throws {
        let model = makeLiveModel(hour: 22)
        func slider() throws -> Element {
            try XCTUnwrap(try mainWindow("light", model: model, height: 1200).elements().first { $0.name == "Color temperature" })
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
        struct Travel: View {
            @State private var hours = 0.0
            var changed: (Double) -> Void

            var body: some View {
                ControlSlider(title: "Time difference", value: $hours, range: -12 ... 12, step: 0.5, neutral: 0, reading: "", ends: ("", ""))
                    .onChange(of: hours) { changed(hours) }
            }
        }
        var hours = 0.0
        let stage = Stage(Travel { hours = $0 }, size: NSSize(width: 400, height: 60))
        stage.focus(try XCTUnwrap(stage.keyboardStops().first))
        let values = [NSRightArrowFunctionKey, NSUpArrowFunctionKey, NSLeftArrowFunctionKey, NSDownArrowFunctionKey].map { arrow in
            stage.press(arrow)
            return hours
        }
        XCTAssertEqual(values, [0.5, 1, 0.5, 0])
    }

    /// The light follows at once, without waiting for `AppModel` to hear of it.
    func testADisplaysOffsetReachesItsPlan() throws {
        let model = makeLiveModel(hour: 23)
        let offset = try mainWindow("displays", model: model, height: 1200).elements().first { $0.name == "Color temperature offset" }
        try XCTUnwrap(offset).increment()
        XCTAssertEqual(model.displayManager.displays.first?.override.kelvinOffset, 50)
        XCTAssertEqual(try XCTUnwrap(model.lastDisplayPlans[1]).target.kelvin, 1850, accuracy: 1)
    }

    func testTheLoupeSwitchIsTheModels() throws {
        let model = makeModel()
        func loupe() throws -> Element {
            try XCTUnwrap(try mainWindow("intelligence", model: model, height: 2400).elements().first { $0.name == "Circular loupe" })
        }
        XCTAssertEqual(try loupe().help, "Hold ⌃⌥L for a circular loupe instead of full-screen peek.")
        try loupe().press()
        XCTAssertTrue(model.loupeModeEnabled)
        try loupe().press()
        XCTAssertFalse(model.loupeModeEnabled)
    }

    func testAnAppHasOneProfile() throws {
        let model = makeModel()
        let context = model.contextMonitor
        let books = OpticalAppProfile(bundleID: "com.apple.iBooksX", appName: "Books", look: .preset(.reading))
        context.appProfiles.set(books)
        context.appProfiles.set(OpticalAppProfile(bundleID: "com.apple.Terminal", appName: "Terminal", look: .preset(.warm)))
        var warmer = books
        warmer.look = .custom(kelvin: 2700, dim: 0.7)
        context.appProfiles.set(warmer)
        XCTAssertEqual(context.appProfiles.map(\.appName), ["Books", "Terminal"])
        XCTAssertEqual(context.appProfiles.first?.look, warmer.look)

        func control(_ name: String, _ role: String) throws -> Element {
            try XCTUnwrap(
                try mainWindow("intelligence", model: model, height: 2400).elements().first { $0.name == name && $0.role == role }
            )
        }
        try control("Terminal", "AXCheckBox").press()
        XCTAssertEqual(context.appProfiles.map(\.enabled), [true, false])
        try control("Remove Books", "AXButton").press()
        XCTAssertEqual(context.appProfiles.map(\.appName), ["Terminal"])
    }

    /// The reason is what the light said. A bridge that didn't pair has no key, so it isn't listed as if it worked.
    func testALightSaysWhyItFailed() async throws {
        let sync = makeModel().roomSync
        let refused = await sync.add(RoomLightDraft(kind: .hue, name: "Bridge", host: "not an address"))
        XCTAssertEqual(refused, RoomLightError.invalidHost.localizedDescription)
        XCTAssertTrue(sync.endpoints.isEmpty)
        let added = await sync.add(RoomLightDraft(kind: .wled, host: " wled-desk.local "))
        XCTAssertNil(added)
        XCTAssertEqual(sync.endpoints.map(\.host), ["wled-desk.local"])
        XCTAssertEqual(sync.endpoints.map(\.name), ["WLED"])

        let endpoint = RoomLightEndpoint(name: "Desk lamp", kind: .hue, host: "192.168.1.20")
        let health = RoomLightHealth(lastLatencyMs: 31, lastError: "unauthorized user", lastSuccessAt: nil)
        let row = RoomLampRow(endpoint: endpoint, health: health, toggle: {}, remove: {}).background(Theme.coalRaised)
        let texts = try Stage(row, size: NSSize(width: 400, height: 80)).elements().map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("unauthorized user") }, "\(texts)")
    }

    /// It would stay dark until the next change, which at night can be hours away. Off sends nothing: a command turns lamps on.
    func testALightHearsTheCurrentLightOnceItIsSwitchedOn() throws {
        let sync = makeModel().roomSync
        sync.enabled = true
        sync.addEndpoint(RoomLightEndpoint(name: "Desk lamp", kind: .wled, host: "wled-desk.local"))
        var sends = 0
        func press() throws {
            let card = Stage(RoomLampsCard(sync: sync) { sends += 1 }, size: NSSize(width: 432, height: 300))
            try XCTUnwrap(try card.elements().first { $0.role == "AXCheckBox" && $0.name == "Desk lamp" }).press()
        }
        try press()
        XCTAssertEqual([sync.endpoints[0].enabled ? 1 : 0, sends], [0, 0])
        try press()
        XCTAssertEqual([sync.endpoints[0].enabled ? 1 : 0, sends], [1, 1])
    }

    /// Bonjour gives names. Only WLED's is also an address.
    func testAFoundLightFillsInWhatItCan() {
        for name in ["wled-desk", "kitchen"] {
            XCTAssertEqual(RoomLightDraft(discovered: name), RoomLightDraft(kind: .wled, name: name, host: "\(name).local"))
        }
        XCTAssertEqual(RoomLightDraft(discovered: "Hue Bridge - 1A2B3C"), RoomLightDraft(kind: .hue, name: "Hue Bridge - 1A2B3C"))
    }

    func testANudgeIsDescribedByWhatItDoes() {
        let plan = Schedule.plan(wake: ClockTime(hour: 7, minute: 0), bed: ClockTime(hour: 23, minute: 0), sunrise: nil, sunset: nil)
        let day = Schedule.state(elapsed: 6 * 60, plan: plan), night = Schedule.state(elapsed: plan.awakeMinutes, plan: plan)
        XCTAssertNil(ControlFormat.nudge(kelvin: 0, dim: 0, on: night))
        XCTAssertNil(ControlFormat.nudge(kelvin: 200, dim: 0.1, on: day), "6500 K at full brightness is the top")
        XCTAssertEqual(ControlFormat.nudge(kelvin: 200, dim: 0, on: night), "200 K cooler")
        XCTAssertEqual(ControlFormat.nudge(kelvin: -1000, dim: 0.1, on: night), "600 K warmer, 10% brighter", "1200 K is the floor")
        XCTAssertEqual([-5, 0, 5.5].map(ControlFormat.hourOffset), ["−5 h", "0 h", "+5.5 h"])
        XCTAssertEqual([-0.08, 0, 0.1].map(ControlFormat.percentOffset), ["−8%", "0%", "+10%"])
    }

    func testAboutCreditsTheSpectralData() throws {
        let texts = try mainWindow("about").elements().map(\.text)
        let credit = "Spectral weights derived from CIE S 026:2018, CIE 1951, and CIE 1931 datasets (CC BY-SA 4.0)."
        XCTAssertTrue(texts.contains(credit), "\(texts)")
    }

    // MARK: - Instruments & Visual Regressions

    func testSpectralInstrumentRendersAndRespectsPinsAndOffsets() throws {
        let weights = SpectralScience.weights(for: .displayP3)
        let cases: [(name: String, kelvin: Double, dim: Double, darkroom: Bool, expectedHeader: String)] = [
            ("spectral-night-dark", 2230, 0.78, false, "2,230 K · 78%"),
            ("spectral-darkroom-dark", 1800, 0.65, true, "Pure red · 65%"),
            ("spectral-neutral-dark", 6500, 1.0, false, "6,500 K · 100%"),
        ]
        for item in cases {
            let lut = ColorScience.lutGains(
                kelvin: item.kelvin,
                dim: item.dim,
                darkroom: item.darkroom,
                darkroomMix: item.darkroom ? 1 : 0,
                primaries: .displayP3,
                useBradford: true
            )
            let light = LightGains(lut: lut)
            let reading = SpectralScience.reading(light, weights)
            let view = SpectralInstrumentView(
                primaries: .displayP3,
                light: light,
                reading: reading,
                kelvin: item.kelvin,
                dim: item.dim,
                isDarkroom: item.darkroom,
                isPreviewing: false
            )
            .padding(16)
            .frame(width: 464)
            .background(Theme.coal)
            .preferredColorScheme(.dark)

            let size = NSSize(width: 464, height: NSHostingView(rootView: view).fittingSize.height)
            let stage = Stage(view, size: size)
            let picture = try stage.picture(item.name, scale: 3)
            XCTAssertFalse(picture.isFlat, item.name)

            let elements = try stage.elements()
            let texts = elements.map(\.text)
            let expectedSpoken = item.expectedHeader
                .replacingOccurrences(of: " K", with: " kelvin")
                .replacingOccurrences(of: " · ", with: ", ")
                .replacingOccurrences(of: "%", with: " percent")
            XCTAssertTrue(texts.contains(expectedSpoken), "\(item.name): \(texts)")
            XCTAssertFalse(texts.contains("ipRGC 490 nm"), "legend row should be hidden from VoiceOver in \(item.name)")
            for text in elements.filter({ $0.isText && $0.frame.width > 4 }) {
                XCTAssertGreaterThanOrEqual(picture.faintestLine(in: text.frame), 4.5, "\"\(text.text)\" in \(item.name)")
            }
        }

        // Scrubbing preview respects display pin and offsets on live model.
        let pinnedModel = makeLiveModel(hour: 13)
        pinnedModel.displayManager.setPinnedTrueColor(true, for: "uuid-1")
        pinnedModel.scrub(to: 1, minute: 23 * 60 + 30)
        let pinnedStage = Stage(
            SpectralInstrumentView(model: pinnedModel).padding(16).frame(width: 464).background(Theme.coal),
            size: NSSize(width: 464, height: 340)
        )
        let pinnedTexts = try pinnedStage.elements().map(\.text)
        XCTAssertTrue(pinnedTexts.contains { $0.contains("6,500 kelvin") }, "\(pinnedTexts)")

        let offsetModel = makeLiveModel(hour: 13)
        offsetModel.displayManager.setKelvinOffset(-300, for: "uuid-1")
        offsetModel.scrub(to: 1, minute: 23 * 60 + 30)
        let offsetStage = Stage(
            SpectralInstrumentView(model: offsetModel).padding(16).frame(width: 464).background(Theme.coal),
            size: NSSize(width: 464, height: 340)
        )
        let offsetTexts = try offsetStage.elements().map(\.text)
        XCTAssertTrue(offsetTexts.contains { $0.contains("1,500 kelvin") }, "\(offsetTexts)")
    }

    func testCircadianOrbitBusyRenders2x2GridAndTravelCopy() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let day = calendar.startOfDay(for: Date())
        let now = calendar.date(bySettingHour: 20, minute: 30, second: 0, of: day)!
        let sunrise = calendar.date(bySettingHour: 6, minute: 45, second: 0, of: day)!
        let sunset = calendar.date(bySettingHour: 18, minute: 15, second: 0, of: day)!

        let seek = DateInterval(
            start: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)!,
            end: calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day)!
        )
        let avoid = DateInterval(
            start: calendar.date(bySettingHour: 19, minute: 30, second: 0, of: day)!,
            end: calendar.date(bySettingHour: 23, minute: 30, second: 0, of: day)!
        )
        let prescription = LightPrescription(
            direction: .earlier,
            remainingHours: 4.5,
            seek: seek,
            avoid: avoid,
            seekAwake: seek
        )
        let summary = CircadianSummary(
            zone: .phaseDelay,
            dlmoHour: 21.5,
            cbtMinHour: 4.5,
            sleepPressure: 0.78,
            morningLight: 86,
            eveningLight: nil,
            prescription: prescription
        )

        let baseHour = Int(day.timeIntervalSince1970 / 3600)
        let profile: [(offset: Int, phase: Phase, medi: Double, compliant: Bool)] = [
            (7, .morning, 310, true), (8, .morning, 640, true), (9, .morning, 880, true),
            (10, .day, 520, true), (11, .day, 410, true), (12, .day, 1200, true),
            (13, .day, 740, true), (14, .day, 390, true), (15, .day, 280, true),
            (16, .day, 190, true), (17, .day, 120, true), (18, .evening, 48, false),
            (19, .evening, 22, false), (20, .evening, 6, true),
        ]
        let buckets = profile.map { entry in
            HourBucket(
                hour: baseHour + entry.offset,
                day: 1,
                phase: entry.phase,
                seconds: 3600,
                mediSeconds: entry.medi * 3600,
                peakGlare: 0,
                compliantSeconds: entry.compliant ? 3600 : 1200
            )
        }

        let view = CircadianOrbitView(
            summary: summary,
            buckets: buckets,
            dlmoDriftMinutesPerDay: 14,
            wake: ClockTime(hour: 7, minute: 0),
            bed: ClockTime(hour: 23, minute: 0),
            solar: Solar.Events(sunrise: sunrise, sunset: sunset),
            now: now
        )
        .padding(16)
        .frame(width: 464)
        .background(Theme.coal)
        .preferredColorScheme(.dark)

        let size = NSSize(width: 464, height: NSHostingView(rootView: view).fittingSize.height)
        let stage = Stage(view, size: size)
        let picture = try stage.picture("orbit-busy-dark", scale: 3)
        XCTAssertFalse(picture.isFlat)

        let elements = try stage.elements()
        let texts = elements.map(\.text)
        XCTAssertTrue(texts.contains { $0.contains("Withheld on travel") && $0.contains("No score yet") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.contains("Dim light melatonin onset") }, "\(texts)")

        // Balanced 2x2 grid: Sleep pressure & Morning light share row 1; Evening light & DLMO share row 2.
        let pressure = try XCTUnwrap(elements.first { $0.text.hasPrefix("Sleep pressure") })
        let morning = try XCTUnwrap(elements.first { $0.text.hasPrefix("Morning light") })
        let evening = try XCTUnwrap(elements.first { $0.text.hasPrefix("Evening light") })
        let dlmo = try XCTUnwrap(elements.first { $0.text.hasPrefix("Dim light melatonin onset") })
        XCTAssertEqual(pressure.frame.minY, morning.frame.minY, accuracy: 2, "row 1 must align")
        XCTAssertEqual(evening.frame.minY, dlmo.frame.minY, accuracy: 2, "row 2 must align")
        XCTAssertGreaterThan(evening.frame.minY, pressure.frame.maxY, "2x2 grid has 2 rows")
        XCTAssertEqual(pressure.frame.width, dlmo.frame.width, accuracy: 4, "equal tile widths")

        for text in elements.filter({ $0.isText && $0.frame.width > 4 }) {
            XCTAssertGreaterThanOrEqual(picture.faintestLine(in: text.frame), 4.5, "\"\(text.text)\" in orbit-busy-dark")
        }
    }

    func testDisplayStageMultiDisplayRendersAndProtectsSmallBezels() throws {
        let bt2020 = DisplayPrimaries(
            red: .init(x: 0.7080, y: 0.2920),
            green: .init(x: 0.1700, y: 0.7970),
            blue: .init(x: 0.1310, y: 0.0460),
            whitePoint: .init(x: 0.31271, y: 0.32902)
        )
        let builtIn = ManagedDisplay(
            id: 1,
            uuid: "built-in",
            name: "Built-in XDR",
            isBuiltIn: true,
            profileName: "Display P3",
            supportsHardwareBrightness: true,
            primaries: .displayP3,
            override: DisplayProfileOverride(),
            isColorAppBypassed: false,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        let external = ManagedDisplay(
            id: 2,
            uuid: "pro-xdr",
            name: "Pro Display",
            isBuiltIn: false,
            profileName: "BT.2020",
            supportsHardwareBrightness: false,
            primaries: bt2020,
            override: DisplayProfileOverride(),
            isColorAppBypassed: false,
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        )
        let identity = ColorScience.Matrix3x3(
            m00: 1, m01: 0, m02: 0,
            m10: 0, m11: 1, m12: 0,
            m20: 0, m21: 0, m22: 1
        )
        let plans: [CGDirectDisplayID: PhotonDisplayPlan] = [
            1: PhotonDisplayPlan(
                displayID: 1,
                target: DisplayEngine.Target(kelvin: 2230, dim: 0.80, darkroomMix: 0),
                metamericMatrix: identity,
                estimatedScreenMEDI: 8,
                darkContentRelief: false,
                glareClamped: false
            ),
            2: PhotonDisplayPlan(
                displayID: 2,
                target: DisplayEngine.Target(kelvin: 2450, dim: 0.72, darkroomMix: 0),
                metamericMatrix: identity,
                estimatedScreenMEDI: 11,
                darkContentRelief: false,
                glareClamped: true
            ),
        ]

        let stageView = DisplayStageView(
            displays: [builtIn, external],
            plans: plans,
            selectedID: .constant(2)
        )
        .apertureDisplays([1])
        .padding(16)
        .frame(width: 464)
        .background(Theme.coal)
        .preferredColorScheme(.dark)

        let size = NSSize(width: 464, height: NSHostingView(rootView: stageView).fittingSize.height)
        let stage = Stage(stageView, size: size)
        let picture = try stage.picture("stage-multi-dark", scale: 2)
        XCTAssertFalse(picture.isFlat)

        let buttons = try stage.elements().filter { $0.role == "AXButton" }
        XCTAssertEqual(buttons.count, 2)
        XCTAssertFalse(buttons[0].frame.intersects(buttons[1].frame), "bezels must never overlap")
        XCTAssertTrue(buttons.contains { $0.name.contains("2,230 kelvin") && $0.name.contains("Aperture") }, "\(buttons.map(\.name))")
        XCTAssertTrue(buttons.contains { $0.name.contains("BT.2020") && $0.name.contains("Glare clamp") }, "\(buttons.map(\.name))")

        // Darkroom formatting renders "Pure red".
        let darkroomPlan = PhotonDisplayPlan(
            displayID: 1,
            target: DisplayEngine.Target(kelvin: 1800, dim: 0.55, darkroomMix: 1),
            metamericMatrix: identity,
            estimatedScreenMEDI: 1,
            darkContentRelief: false,
            glareClamped: false
        )
        let darkroomStage = Stage(
            DisplayStageView(displays: [builtIn, external], plans: [1: darkroomPlan], selectedID: .constant(1))
                .padding(16)
                .frame(width: 464)
                .background(Theme.coal),
            size: NSSize(width: 464, height: 220)
        )
        XCTAssertTrue(try darkroomStage.elements().contains { $0.name.contains("Pure red") })

        // Small bezel protection: 4 displays side by side never overlap.
        let four: [ManagedDisplay] = (1 ... 4).map { index in
            let originX = CGFloat(index - 1) * 1920
            return ManagedDisplay(
                id: CGDirectDisplayID(index),
                uuid: "tiny-\(index)",
                name: "Display \(index)",
                isBuiltIn: index == 1,
                profileName: "BT.2020",
                supportsHardwareBrightness: false,
                primaries: bt2020,
                override: DisplayProfileOverride(),
                isColorAppBypassed: false,
                frame: CGRect(x: originX, y: 0, width: 1920, height: 1080)
            )
        }
        let tinyStage = Stage(
            DisplayStageView(displays: four, plans: plans, selectedID: .constant(1))
                .frame(width: 432)
                .background(Theme.coal),
            size: NSSize(width: 432, height: 168)
        )
        let tinyButtons = try tinyStage.elements().filter { $0.role == "AXButton" }
        XCTAssertEqual(tinyButtons.count, 4)
        for i in 0 ..< tinyButtons.count {
            for j in (i + 1) ..< tinyButtons.count {
                XCTAssertFalse(tinyButtons[i].frame.intersects(tinyButtons[j].frame), "tiny bezels \(i) & \(j) overlapped")
            }
        }
    }

    func testFullHeightBusyTabsRenderWithoutClipping() throws {
        let lightPicture = try mainWindow("light", model: makeBusyModel(), height: 1040).picture("tab-light-full-dark")
        XCTAssertFalse(lightPicture.isFlat(in: CGRect(x: 200, y: 600, width: 420, height: 380)), "SpectralInstrumentView below fold")

        let schedulePicture = try mainWindow("schedule", model: makeBusyModel(), height: 1280).picture("tab-schedule-full-dark")
        XCTAssertFalse(schedulePicture.isFlat(in: CGRect(x: 200, y: 600, width: 420, height: 580)), "CircadianOrbitView & Travel below fold")
    }

    func testInactiveDialMasterSwitchHUDAndSensorlessToggleRegressions() throws {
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

        // 4. Sensorless Mac shows Ambient light fusion toggle visually OFF without mutating model preference.
        let sensorless = makeModel()
        sensorless.ambientFusionEnabled = true
        if sensorless.ambientSensor.lux == nil, !sensorless.ambientSensor.isAvailable {
            let roomStage = mainWindow("room", model: sensorless, height: 1200)
            let fusion = try XCTUnwrap(try roomStage.elements().first { $0.name == "Ambient light fusion" })
            XCTAssertFalse(fusion.isEnabled)
            XCTAssertTrue(sensorless.ambientFusionEnabled, "must not mutate user preference")
        }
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
        let model = AppModel(
            defaults: makeDefaults(), licenseLocked: false, clock: { [unowned self] in self.time }, ledgerStore: .disabled
        )
        model.frontmostApp = { nil }
        model.reduceMotion = { false }
        model.secondsSinceInput = { .infinity }
        model.displayManager.setDisplaysForTesting((1 ... displays).map { number in
            ManagedDisplay(
                id: CGDirectDisplayID(number), uuid: "uuid-\(number)", name: "Display \(number)", isBuiltIn: number == 1,
                profileName: "Display P3", supportsHardwareBrightness: number == 1, primaries: .displayP3,
                override: DisplayProfileOverride(), isColorAppBypassed: false
            )
        })
        model.skipsDisplays = false
        model.tick(now: time)
        return model
    }

    /// Something in every list, and every optional part of the panes open.
    private func makeBusyModel() -> AppModel {
        let model = makeLiveModel(hour: 22, displays: 2)
        model.ambientSensor.ingestSpectralSample(.from(lux: 42, cctKelvin: 2870))
        model.displayManager.setKelvinOffset(-200, for: "uuid-1")
        model.handleCommand(.setManual(kelvin: model.state.kelvin - 100, dim: nil))
        model.roomSync.enabled = true
        model.roomSync.addEndpoint(RoomLightEndpoint(name: "Desk lamp", kind: .hue, host: "192.168.1.20", colorCapable: false))
        model.rhythm.weekend.enabled = true
        model.rhythm.startTravelShift(destination: "Tokyo", offsetHours: 9, startDate: time)
        model.rhythm.checkTimezoneJump(current: TimeZone(secondsFromGMT: TimeZone.current.secondsFromGMT() - 5 * 3600)!)
        model.contextMonitor.appProfiles = [
            OpticalAppProfile(bundleID: "com.apple.Photos", appName: "Photos", look: .preset(.darkroom), enabled: false),
            OpticalAppProfile(bundleID: "com.apple.Terminal", appName: "Terminal", look: .custom(kelvin: 2700, dim: 0.7)),
        ]
        model.thermostatEnabled = true
        model.tick(now: time)
        return model
    }

    private func cue(
        hour: Int, minute: Int = 10, displays: Int = 1, inMainWindow: Bool = false, _ change: (AppModel) -> Void = { _ in }
    ) -> PanelCue {
        let model = makeLiveModel(hour: hour, minute: minute, displays: displays)
        change(model)
        model.tick(now: time)
        return PanelCue(model, inMainWindow: inMainWindow)
    }

    private func putColorAppInFront(of model: AppModel, on displays: Set<CGDirectDisplayID>) {
        model.frontmostApp = { .current }
        model.displaysShowing = { _ in displays }
        model.addColorApp(bundleID: Bundle.main.bundleIdentifier ?? "", name: "Host")
        model.tick(now: time)
    }

    private func daysAgo(_ days: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -days, to: Date())!
    }

    /// As if the Mac had just landed `hours` away from the zone it knows.
    private func moveClock(of rhythm: CircadianRhythm, by hours: Double) throws {
        let seconds = TimeZone.current.secondsFromGMT() + Int(hours * 3600)
        rhythm.checkTimezoneJump(current: try XCTUnwrap(TimeZone(secondsFromGMT: seconds)))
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
            state("nudged", hour: 23) { $0.handleCommand(.setManual(kelvin: $0.state.kelvin - 300, dim: $0.state.dim - 0.05)) },
            state("preview", hour: 13) { $0.scrub(to: 0.95) },
            state("paused", hour: 21) { $0.pause(hours: 1) },
            state("off", hour: 21) { $0.enabled = false },
            state("locked", hour: 20) { $0.licenseLocked = true },
        ]
    }

    private func mainWindow(
        _ tab: String, model: AppModel? = nil, appearance: NSAppearance.Name = .darkAqua, height: CGFloat = 556
    ) -> Stage {
        let size = NSSize(width: 660, height: height)
        let view = MainWindowView(selection: tab).environmentObject(model ?? makeModel()).frame(width: size.width, height: size.height)
        return Stage(view, size: size, appearance: appearance)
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

    /// The least the view asks its window for. A split view outside a window says zero.
    var neededSize: NSSize {
        host.fittingSize
    }

    /// The rows of the sidebar's table, top to bottom.
    var sidebar: [NSView]? {
        func table(in view: NSView) -> NSTableView? {
            view as? NSTableView ?? view.subviews.lazy.compactMap(table).first
        }
        return table(in: host).map { table in (0 ..< table.numberOfRows).compactMap { table.rowView(atRow: $0, makeIfNecessary: true) } }
    }

    func focus(_ view: NSView) {
        window.makeFirstResponder(view)
        settle()
    }

    /// Where Tab stops, apart from the sidebar. Sliders and buttons only take the focus with "Keyboard navigation" turned on.
    func keyboardStops() -> [NSView] {
        func stops(in view: NSView) -> [NSView] {
            if (view as? NSScrollView)?.documentView is NSTableView {
                return []
            }
            return (view.acceptsFirstResponder ? [view] : []) + view.subviews.flatMap(stops)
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
        name = label.isEmpty ? Self.read(object, "accessibilityTitle", "AXTitle") as? String ?? "" : label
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
