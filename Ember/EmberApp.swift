import AppKit
import SelfInstall

/// AppKit's own lifecycle. SwiftUI's keeps a scene graph for an app that has no scenes, a third of what Ember weighs at rest.
@main
enum Main {
    @MainActor static func main() {
        SelfInstall.run()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.mainMenu = MainMenu.make(for: delegate)
        // `delegate` is weak.
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// Only on screen with the Dock icon, but its shortcuts work in every window: a license key is pasted through it.
@MainActor
enum MainMenu {
    static func make(for delegate: AppDelegate) -> NSMenu {
        let app = menu("Ember", [
            item("About Ember", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(AppDelegate.checkForUpdates), target: delegate),
            .separator(),
            item("Settings…", #selector(AppDelegate.openPreferences), ",", target: delegate),
            .separator(),
            item("Hide Ember", #selector(NSApplication.hide(_:)), "h"),
            item("Quit Ember", #selector(AppDelegate.quitEmber), "q", target: delegate),
        ])
        let edit = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "Z"),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        let bar = NSMenu()
        for submenu in [app, edit, window] {
            let entry = NSMenuItem()
            entry.submenu = submenu
            bar.addItem(entry)
        }
        return bar
    }

    private static func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        return menu
    }

    private static func item(_ title: String, _ action: Selector, _ key: String = "", target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target
        return item
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    @MainActor private var settings: SettingsWindow?
    @MainActor private var status: StatusItem?
    @MainActor private var setup: SetupController?
    @MainActor private var license: LicenseController?
    /// Not run yet. AppKit hands over the URL that launched Ember before launching has finished, when nothing can take it.
    @MainActor private var waitingURLs: [URL] = []
    // Tests put their own here.
    @MainActor var makeModel: () -> AppModel = { AppModel() }
    func applicationDidFinishLaunching(_: Notification) {
        if !AppModel.isRunningTests {
            guard Self.keepNewestCopy() else { return }
        }
        if !AppModel.isRunningTests {
            Analytics.start()
        }
        #if DEBUG
            let benchmarkStartup = ProcessInfo.processInfo.arguments.contains("xctest-benchmark-startup")
            let startupStart = ProcessInfo.processInfo.systemUptime
        #endif
        NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: "showDockIcon") ? .regular : .accessory)
        let model = makeModel()
        self.model = model
        #if DEBUG
            let modelReady = ProcessInfo.processInfo.systemUptime
        #endif
        let status = StatusItem(model: model)
        self.status = status
        let settings = SettingsWindow(model: model)
        self.settings = settings
        model.showPreferences = { [weak status, weak settings] in
            status?.closeImmediately()
            settings?.show()
        }
        if !AppModel.isRunningTests {
            let license = LicenseController(model: model) { [weak status] in status?.open() }
            self.license = license
            license.start()
        }
        model.showSetup = { [weak self, weak model, weak status] in
            guard let self, let model else { return }
            if self.setup == nil {
                self.setup = SetupController(model: model) { [weak model, weak status, weak self] in
                    self?.setup = nil
                    if model?.licenseLocked == true {
                        model?.showLicense?()
                    } else {
                        status?.open()
                    }
                }
            }
            self.setup?.show()
        }
        model.startSetupIfNeeded()
        #if DEBUG
            // `-UITesting`: the launch smoke opens Settings so it has something on screen to find;
            // the menu-bar item is out of reach when the menu bar is hidden.
            if ProcessInfo.processInfo.arguments.contains("-UITesting") {
                NSApp.setActivationPolicy(.regular)
                settings.show()
            }
        #endif
        // Off the launch path: Sparkle only schedules its first check here.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Updates.shared.start() }
        runWaitingURLs()
        #if DEBUG
            if benchmarkStartup {
                let initialized = ProcessInfo.processInfo.systemUptime - startupStart
                DispatchQueue.main.async {
                    // Runs after StatusItem's normal preparation task.
                    status.open()
                    let ready = ProcessInfo.processInfo.systemUptime - startupStart
                    print("EMBER_STARTUP model_ms=\((modelReady - startupStart) * 1000) init_ms=\(initialized * 1000) panel_ready_ms=\(ready * 1000)")
                    fflush(stdout)
                    status.closeImmediately()
                    NSApp.terminate(nil)
                }
            }
        #endif
    }

    @MainActor @objc func openPreferences() {
        model?.showPreferences?()
    }

    @MainActor @objc func quitEmber() {
        model?.quit()
    }

    @MainActor @objc func checkForUpdates() {
        Updates.shared.check()
    }

    /// One Ember. A newer copy replaces an older one, including a different build path.
    private static func keepNewestCopy() -> Bool {
        let me = NSRunningApplication.current
        let myPID = me.processIdentifier
        let myStart = me.launchDate ?? Date()
        let bundleID = Bundle.main.bundleIdentifier
        for other in NSWorkspace.shared.runningApplications {
            guard other.bundleIdentifier == bundleID, other.processIdentifier != myPID else { continue }
            let otherStart = other.launchDate ?? .distantPast
            let otherIsNewer = otherStart > myStart || (otherStart == myStart && other.processIdentifier > myPID)
            if otherIsNewer {
                NSApp.terminate(nil)
                return false
            }
            other.forceTerminate()
        }
        return true
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if model?.needsOnboarding == true {
            setup?.show()
        } else if model?.licenseLocked == true {
            license?.show()
        } else {
            settings?.show()
        }
        return false
    }

    /// `ember://activate?key=…` from the purchase page.
    @MainActor func application(_: NSApplication, open urls: [URL]) {
        waitingURLs += urls
        runWaitingURLs()
    }

    @MainActor private func runWaitingURLs() {
        guard let license else { return }
        let urls = waitingURLs
        waitingURLs = []
        urls.forEach { license.handle($0) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_: Notification) {
        // A copy rejected before model startup never owned the display tint.
        guard model != nil, !AppModel.isRunningTests else { return }
        DisplayEngine.restore()
        DisplayEngine.flush()
    }
}
