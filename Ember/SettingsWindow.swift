import AppKit
import SwiftUI

/// The one window besides setup and activation. The menu bar panel is everything else.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        model.refreshWhileVisible()
        let window = window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = "Ember Settings"
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 480, height: 480)
        window.contentView = NSHostingView(rootView: SettingsView().environmentObject(model))
        window.center()
        return window
    }

    /// Release the closed window tree immediately so the menu-bar-only footprint stays minimal.
    func windowWillClose(_: Notification) {
        window = nil
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("showDockIcon") private var showDockIcon = false
    @State private var shareAnalytics = Analytics.isEnabled()
    @State private var showsFineTuning: Bool
    @ObservedObject private var updates = Updates.shared

    init(showsFineTuning: Bool = false) {
        _showsFineTuning = State(initialValue: showsFineTuning)
    }

    var body: some View {
        Form {
            Section("Sleep schedule") {
                times(wake: $model.wake, bed: $model.bed)
                Toggle("Different times on weekends", isOn: $model.weekend.enabled)
                if model.weekend.enabled {
                    times("Weekend ", wake: $model.weekend.wake, bed: $model.weekend.bed)
                }
            }
            Section {
                PreferencesView()
                DisclosureGroup("Fine-tune", isExpanded: $showsFineTuning) {
                    FineTuning()
                }
            } header: {
                Text("Display & location")
            } footer: {
                Text("While on, Ember turns off Night Shift and quits f.lux so one app controls your light.")
            }
            Section {
                Toggle("Show Ember in the Dock", isOn: $showDockIcon)
                Toggle("Check for updates automatically", isOn: $updates.automaticallyChecks)
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
                Toggle("Share anonymous usage and crash reports", isOn: $shareAnalytics)
            } header: {
                Text("App")
            } footer: {
                Text("Ember \(version)")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.coal)
        .tint(Theme.ember)
        .preferredColorScheme(.dark)
        .onChange(of: showDockIcon) { _, visible in
            NSApp.setActivationPolicy(visible ? .regular : .accessory)
        }
        .onChange(of: shareAnalytics) { _, enabled in Analytics.setEnabled(enabled) }
    }

    private func times(_ prefix: String = "", wake: Binding<ClockTime>, bed: Binding<ClockTime>) -> some View {
        HStack(spacing: 16) {
            ClockField(title: prefix.isEmpty ? "Wake" : "\(prefix)wake", symbol: "sunrise", time: wake)
            ClockField(title: prefix.isEmpty ? "Bedtime" : "\(prefix)bedtime", symbol: "moon", time: bed)
        }
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}

/// The same nudges scrolling on the menu bar icon makes.
private struct FineTuning: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ControlSlider(
                title: "Color temperature",
                value: Binding(get: { model.manualKelvinOffset }, set: { model.setNudge(kelvin: $0) }),
                range: -1200 ... 1200,
                step: 50,
                neutral: 0,
                reading: ControlFormat.kelvinOffset(model.manualKelvinOffset),
                ends: ("Warmer", "Cooler")
            )
            ControlSlider(
                title: "Brightness",
                value: Binding(get: { model.manualDimOffset }, set: { model.setNudge(dim: $0) }),
                range: -0.35 ... 0.35,
                step: 0.01,
                neutral: 0,
                reading: ControlFormat.percentOffset(model.manualDimOffset),
                ends: ("Dimmer", "Brighter")
            )
            Button("Reset") { model.resetManualOverride() }
                .disabled(model.manualKelvinOffset == 0 && model.manualDimOffset == 0)
                .accessibilityLabel("Reset fine-tuning")
        }
        .disabled(!model.isActive)
    }
}
