import AppKit
import SwiftUI

@main
struct EmberApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { delegate.openPreferences() }.keyboardShortcut(",")
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Updates.shared.check() }
                Button("Open Ember") { delegate.openMain() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .appTermination) {
                Button("Quit Ember") { delegate.quitEmber() }.keyboardShortcut("q")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    @MainActor private var windows: EmberWindows?
    @MainActor private var status: StatusItem?
    @MainActor private var setup: SetupController?
    @MainActor private var license: LicenseController?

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
        let model = AppModel()
        self.model = model
        #if DEBUG
            let modelReady = ProcessInfo.processInfo.systemUptime
        #endif
        let status = StatusItem(model: model)
        self.status = status
        let windows = EmberWindows(model: model)
        self.windows = windows
        model.showMainWindow = { [weak status, weak windows] in
            status?.closeImmediately()
            windows?.showMain()
        }
        model.showPreferences = { [weak status, weak windows] in
            status?.closeImmediately()
            windows?.showPreferences()
        }
        if !AppModel.isRunningTests {
            let license = LicenseController(model: model)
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
            // `-UITesting`: the launch smoke opens the main window so it has something on screen to find;
            // the menu-bar item is out of reach when the menu bar is hidden.
            if ProcessInfo.processInfo.arguments.contains("-UITesting") {
                NSApp.setActivationPolicy(.regular)
                windows.showMain()
            }
        #endif
        // Off the launch path: Sparkle only schedules its first check here.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Updates.shared.start() }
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

    @MainActor func openMain() {
        model?.showMainWindow?()
    }

    @MainActor func openPreferences() {
        model?.showPreferences?()
    }

    @MainActor func quitEmber() {
        model?.quit()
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
            windows?.showMain()
        }
        return false
    }

    /// `ember://activate?key=…` from the purchase email, or local CLI commands (`ember://pause`, `ember://darkroom`, …).
    @MainActor func application(_: NSApplication, open urls: [URL]) {
        for url in urls {
            if let command = CommandBridge.parse(url: url) {
                model?.handleCommand(command)
            } else {
                license?.handle(url)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_: Notification) {
        // A copy rejected before model startup never owned the display tint.
        guard let model else { return }
        if !AppModel.isRunningTests {
            DisplayEngine.restore()
            DisplayEngine.flush()
        }
        model.closeLedger()
    }
}
