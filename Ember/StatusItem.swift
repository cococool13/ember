import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusItem: NSObject {
    private let model: AppModel
    private let item: NSStatusItem
    private var panel: NSPanel?
    private(set) var lastOpenLatencyMilliseconds = 0.0
    private var mark: MenuBarMark?
    private let presence = PanelPresence()
    /// Bumped on every open and close, so a stale close never hides a panel
    /// that was reopened mid-animation.
    private var generation = 0
    /// The mouse event that started the current close. A second delivery of
    /// that same click must not open the panel again.
    /// Set when a click on the icon already dismissed the panel, so the
    /// button action that follows does not reopen it.
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitors: [Any] = []
    private var scrollMonitor: Any?
    private var hover: HoverWindow?
    var isOpen: Bool { panel?.isVisible == true && presence.stage != .leaving }
    var isListeningForScroll: Bool { scrollMonitor != nil }
    private var scroll = ScrollSteps()

    init(model: AppModel) {
        self.model = model
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        item.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        item.button?.target = self
        item.button?.action = #selector(toggle(_:))
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        refreshChrome()
        if !AppModel.isRunningTests {
            watchForPointer()
        }
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshChrome() }
            .store(in: &cancellables)
        model.$quitting
            .filter { $0 }
            .sink { [weak self] _ in self?.close() }
            .store(in: &cancellables)
    }

    deinit {
        for monitor in eventMonitors + [scrollMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        NSStatusBar.system.removeStatusItem(item)
    }

    /// Scrolling over the icon nudges the warmth, and with Option held the brightness. Since macOS 26 another process draws the menu
    /// bar, so the icon itself never hears of it. Listening to every scroll on the Mac wakes Ember a hundred times a second while
    /// somebody reads a page, so it only listens while the pointer is on the icon.
    private func watchForPointer() {
        guard let window = item.button?.window else { return }
        let hover = HoverWindow { [weak self] in self?.listenForScroll($0) }
        self.hover = hover
        hover.cover(window)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .sink { [weak hover, weak window] _ in window.map { hover?.cover($0) } }
                .store(in: &cancellables)
        }
    }

    func listenForScroll(_ isOver: Bool) {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
        }
        scrollMonitor = isOver ? NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.scrolled(event) }
        } : nil
    }

    private func scrolled(_ event: NSEvent) {
        // The momentum after the fingers have left the trackpad would go on for another second.
        guard event.momentumPhase.isEmpty, clickHitsStatusItem(event), model.isActive else { return }
        if event.phase == .began {
            scroll = ScrollSteps()
        }
        let steps = scroll.add(event.scrollingDeltaY, isInPoints: event.hasPreciseScrollingDeltas)
        guard steps != 0 else { return }
        if event.modifierFlags.contains(.option) {
            model.nudgeDim(delta: 0.03 * Double(steps))
        } else {
            model.nudgeWarmth(deltaKelvin: 200 * Double(steps))
        }
    }

    private func refreshChrome() {
        let next = MenuBarMark(
            style: model.menuBarStyle, phase: model.isActive ? model.state.phase : nil,
            kelvin: model.isActive ? model.shownTarget.kelvin : Schedule.dayKelvin
        )
        if next != mark {
            item.button?.image = next.image()
            item.button?.title = next.title
            item.button?.imagePosition = next.title.isEmpty ? .imageOnly : .noImage
            mark = next
        }
        let tooltip = tooltip
        if item.button?.toolTip != tooltip {
            item.button?.toolTip = tooltip
        }
        item.button?.setAccessibilityLabel("Ember")
        item.button?.setAccessibilityValue(tooltip)
    }

    var tooltip: String {
        if !model.enabled { return "Ember is off" }
        if let name = model.colorAppName { return "True color for \(name)" }
        if model.hold != nil { return "Held until \(model.nextPhaseStart.label)" }
        if model.isTimedPause { return "Ember paused" }
        if model.needsOnboarding { return "Finish setting up Ember" }
        if model.licenseLocked { return "Buy Ember" }
        return "\(model.state.phase.title), \(model.state.signalLabel)"
    }

    @objc func toggle(_: Any?) {
        if NSApp.currentEvent?.type == .rightMouseDown || NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            closeImmediately()
            showPowerMenu()
            return
        }
        if isOpen {
            close()
        } else {
            open()
        }
    }

    @discardableResult
    func open() -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        model.refreshWhileVisible()
        generation += 1
        preparePanel()
        guard let panel else { return false }
        if !panel.isVisible {
            position(panel)
            presence.stage = .entering
            panel.alphaValue = 0
        }
        show(panel)
        panel.displayIfNeeded()
        lastOpenLatencyMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
        return true
    }

    /// Keep the hosting tree alive so opening never reconstructs the controls.
    private func preparePanel() {
        guard panel == nil, item.button?.window != nil else { return }
        let host = NSHostingController(rootView: PanelRoot(presence: presence).environmentObject(model))
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor
        let size = ShadePanel.size
        host.view.frame = NSRect(origin: .zero, size: size)

        let panel = EmberPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // The SwiftUI root paints the surface and its rounded edge; the
        // panel stays clear so the corners read against the desktop.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentViewController = host
        panel.setContentSize(size)

        self.panel = panel
    }

    private func position(_ panel: NSPanel) {
        guard let button = item.button, let buttonWindow = button.window else { return }
        let size = panel.frame.size
        let buttonRect = button.convert(button.bounds, to: nil)
        var screenRect = buttonWindow.convertToScreen(buttonRect)
        let visible = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? screenRect
        // Just launched, or no room in the menu bar: the icon has no place there, so the panel hangs from its right end.
        if screenRect.midY < visible.maxY {
            screenRect = NSRect(x: visible.maxX, y: visible.maxY, width: 0, height: 0)
        }
        let origin = NSPoint(
            x: min(max(screenRect.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8),
            y: max(visible.minY + 8, screenRect.minY - size.height - 6)
        )
        panel.setFrameOrigin(origin)
        presence.anchor = UnitPoint(x: min(1, max(0, (screenRect.midX - origin.x) / size.width)), y: 0)
    }

    private func show(_ panel: NSPanel) {
        panel.makeKeyAndOrderFront(nil)
        listenForDismiss()
        let motion = PanelMotion.open
        withAnimation(motion.swiftUI) { presence.stage = .shown }
        let generation = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = motion.seconds
            context.timingFunction = PanelMotion.easeOut
            panel.animator().alphaValue = 1
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                // The shadow was cut from the first, still-scaled frame.
                self.panel?.invalidateShadow()
            }
        }
    }

    private func close() {
        guard let panel, isOpen else { return }
        generation += 1
        model.endScrub()
        clearMonitors()
        let motion = PanelMotion.close
        withAnimation(motion.swiftUI) { presence.stage = .leaving }
        let generation = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = motion.seconds
            context.timingFunction = PanelMotion.easeOut
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.panel?.orderOut(nil)
                self.panel?.alphaValue = 0
            }
        }
    }

    func closeImmediately() {
        generation += 1
        model.endScrub()
        clearMonitors()
        presence.stage = .leaving
        panel?.orderOut(nil)
        panel?.alphaValue = 0
    }

    private func showPowerMenu() {
        guard let button = item.button else { return }
        let menu = NSMenu(title: "Ember")
        @discardableResult
        func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            menu.addItem(entry)
            return entry
        }
        add(model.enabled ? "Turn Ember Off" : "Turn Ember On", #selector(toggleEnabled))
        if model.needsOnboarding {
            add("Finish Setup", #selector(finishSetup))
        } else if model.licenseLocked {
            add("Buy Ember…", #selector(activate))
        } else if model.enabled {
            add(model.isTimedPause ? "Resume Schedule" : model.pauseLength == .hour ? "Pause for One Hour" : "Pause Until Morning", #selector(togglePause), key: "p")
            if !model.isTimedPause {
                if model.pauseLength == .hour {
                    add("Pause Until Morning", #selector(pauseUntilMorning))
                }
                if model.nightUntil == nil {
                    add("Start Night Light Now", #selector(toggleNightNow))
                } else {
                    add("End Night Light", #selector(toggleNightNow))
                }
                add(model.darkroomEnabled ? "Turn Off Darkroom" : "Darkroom Mode (Pure Red)", #selector(toggleDarkroom))
            }
        }
        menu.addItem(.separator())
        add("Settings…", #selector(openPreferences), key: ",")
        add("Check for Updates…", #selector(checkForUpdates))
        menu.addItem(.separator())
        add("Quit Ember", #selector(quitEmber), key: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY - 4), in: button)
    }

    @objc private func toggleEnabled() {
        model.enabled.toggle()
    }

    @objc private func togglePause() {
        if model.isTimedPause {
            model.resume()
        } else {
            model.pause()
        }
    }

    @objc private func toggleNightNow() {
        if model.nightUntil == nil {
            model.nightNow()
        } else {
            model.endNightNow()
        }
    }

    @objc private func toggleDarkroom() {
        model.toggleDarkroom()
    }

    @objc private func pauseUntilMorning() {
        model.pauseUntilMorning()
    }

    @objc private func finishSetup() {
        model.showSetup?()
    }

    @objc private func activate() {
        model.showLicense?()
    }

    @objc private func openPreferences() {
        model.showPreferences?()
    }

    @objc private func checkForUpdates() {
        Updates.shared.check()
    }

    @objc private func quitEmber() {
        model.quit()
    }

    /// A click on the icon is left to `toggle`, which hears of it a moment later and would open the panel again.
    private func listenForDismiss() {
        clearMonitors()
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 {
                    self.close()
                    return nil
                }
                return event
            }
            if event.window != self.panel, !self.clickHitsStatusItem(event) {
                self.close()
            }
            return event
        }) {
            eventMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            guard let self else { return }
            if !self.clickHitsStatusItem(event) {
                self.close()
            }
        }) {
            eventMonitors.append(global)
        }
    }

    private func clickHitsStatusItem(_ event: NSEvent) -> Bool {
        // An event from another app has no window. Neither has a button that isn't in the menu bar, and that made them the same.
        guard let button = item.button, let window = button.window else { return false }
        if event.window === window {
            return true
        }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        return rect.insetBy(dx: -4, dy: -6).contains(NSEvent.mouseLocation)
    }

    private func clearMonitors() {
        for monitor in eventMonitors {
            NSEvent.removeMonitor(monitor)
        }
        eventMonitors.removeAll()
    }
}

/// Clear, over the menu bar icon, and only there to say when the pointer comes and goes. Clicks and scrolls go through it.
@MainActor
final class HoverWindow: NSPanel {
    private let onHover: (Bool) -> Void

    init(onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityElement(false)
        contentView?.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    func cover(_ window: NSWindow) {
        setFrame(window.frame, display: false)
        orderFrontRegardless()
    }

    override func mouseEntered(with _: NSEvent) {
        onHover(true)
    }

    override func mouseExited(with _: NSEvent) {
        onHover(false)
    }

    override var canBecomeKey: Bool { false }
}

/// Turns scrolling into whole steps. A trackpad sends a hundred small events a second, and a nudge for each of them went from one
/// end of the range to the other in a flick.
struct ScrollSteps {
    static let pointsPerStep = 12.0

    private var travelled = 0.0

    /// Positive upward. A wheel with notches sends an event for each one, which is a step: the number in it, from 0.1 up, only says
    /// how fast it turns.
    mutating func add(_ delta: Double, isInPoints: Bool) -> Int {
        guard delta.isFinite, delta != 0 else { return 0 }
        // The other way counts from the start again.
        if (delta < 0) != (travelled < 0) {
            travelled = 0
        }
        travelled += isInPoints ? delta : copysign(Self.pointsPerStep, delta)
        let steps = travelled / Self.pointsPerStep
        travelled.formTruncatingRemainder(dividingBy: Self.pointsPerStep)
        return Int(min(100, max(-100, steps)))
    }
}

/// Scale state for the panel. The window's alpha carries opacity (and fades
/// the shadow with it); SwiftUI carries the scale so it can grow from the icon.
@MainActor
final class PanelPresence: ObservableObject {
    enum Stage { case entering, shown, leaving }

    @Published var stage = Stage.entering
    var anchor = UnitPoint.top
    var shown: Bool {
        stage == .shown
    }
}

/// The surface is submitted immediately; opacity settles within 90 ms.
private struct PanelMotion {
    var seconds: Double

    static let open = PanelMotion(seconds: 0.09)
    static let close = PanelMotion(seconds: 0.09)
    static let easeOut = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)

    var swiftUI: Animation {
        .spring(response: 0.22, dampingFraction: 0.9)
    }
}

private struct PanelRoot: View {
    @ObservedObject var presence: PanelPresence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        MenuBarView()
            // A closed panel keeps its views and takes on new light, but has nobody to animate it for.
            .transaction { if presence.stage == .leaving { $0.animation = nil; $0.disablesAnimations = true } }
            .scaleEffect(reduceMotion ? 1 : scale, anchor: presence.anchor)
            .offset(y: reduceMotion ? 0 : offset)
    }

    /// Enter from 0.95 a few points up; leave to 0.98 in place. Reduce Motion
    /// keeps the fade only.
    private var scale: CGFloat {
        switch presence.stage {
        case .entering: return 0.95
        case .shown: return 1
        case .leaving: return 0.98
        }
    }

    private var offset: CGFloat {
        presence.stage == .entering ? -4 : 0
    }
}

/// A borderless nonactivating panel still needs key status for Tab and Escape.
/// It does not become the main window or replace the frontmost color-work app.
private final class EmberPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }
}
