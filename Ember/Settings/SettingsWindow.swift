import AppKit
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case light, apps, menuBar, general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "Light"
        case .apps: return "Apps"
        case .menuBar: return "Menu Bar"
        case .general: return "General"
        }
    }

    var symbol: String {
        switch self {
        case .light: return "sun.horizon"
        case .apps: return "macwindow"
        case .menuBar: return "menubar.rectangle"
        case .general: return "gearshape"
        }
    }

    static let width: CGFloat = 640

    var height: CGFloat {
        switch self {
        case .light: return 680
        case .apps: return 564
        case .menuBar: return 264
        case .general: return 590
        }
    }
}

/// Settings, one tab per subject. Only the tab on show is built.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        model.refreshWhileVisible()
        let isNew = window == nil
        let window = window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if isNew {
            // Or the graph's first handle would have the focus, and its reading would stand where the current one belongs.
            window.makeFirstResponder(nil)
        }
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: SettingsRoot { [weak self] in self?.fit($0) }.environmentObject(model))
        host.sizingOptions = []
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Ember Settings"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.setContentSize(SettingsRoot.size(.light))
        window.center()
        return window
    }

    /// Each pane is as tall as what is in it. The top edge stays where it is.
    private func fit(_ pane: SettingsPane) {
        guard let window else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: SettingsRoot.size(pane)))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        window.setFrame(frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// Release the closed window tree immediately so the menu-bar-only footprint stays minimal.
    func windowWillClose(_: Notification) {
        model.endScrub()
        window = nil
    }
}

/// The tabs, in the window's own surface instead of a toolbar, and the pane under them.
struct SettingsRoot: View {
    static let strip: CGFloat = 68

    static func size(_ pane: SettingsPane) -> NSSize {
        NSSize(width: SettingsPane.width, height: strip + pane.height)
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var scheme
    @State private var pane = SettingsPane.light
    var fit: (SettingsPane) -> Void

    var body: some View {
        let look = Look.of(scheme)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(SettingsPane.allCases) { tab($0, look) }
            }
            .frame(maxWidth: .infinity).frame(height: Self.strip)
            .accessibilityElement(children: .contain).accessibilityLabel("Tabs")
            // A new identity, so a pane opens at its top.
            SettingsView(pane: pane).id(pane)
        }
        .background(look.ground)
        .ignoresSafeArea()
        .onChange(of: pane) { _, pane in
            model.endScrub()
            fit(pane)
        }
    }

    private func tab(_ tab: SettingsPane, _ look: Look) -> some View {
        Button { pane = tab } label: {
            VStack(spacing: 4) {
                Image(systemName: tab.symbol).font(.system(size: 16)).frame(height: 20)
                Text(tab.title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(tab == pane ? look.ink : look.quiet)
            .frame(width: 76, height: 48)
            .background(tab == pane ? look.raised : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlBareStyle())
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(tab == pane ? .isSelected : [])
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var scheme
    var pane: SettingsPane

    var body: some View {
        let look = Look.of(scheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                switch pane {
                case .light: LightPane()
                case .apps: AppsPane()
                case .menuBar: MenuBarPane()
                case .general: GeneralPane()
                }
            }
            .padding([.horizontal, .bottom], 20).padding(.top, 4)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(look.ground)
        .foregroundStyle(look.ink)
        .tint(look.accent)
        .environment(\.look, look)
    }
}

extension EnvironmentValues {
    @Entry var look = Look.dark
}

/// Rows on a raised surface, under a title.
struct SettingsSection<Content: View>: View {
    @Environment(\.look) private var look
    var title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 16).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .padding(.vertical, 4)
                .background(look.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// A name on the left and its control on the right. The control brings the same name for VoiceOver.
struct SettingsRow<Control: View>: View {
    var title: String
    @ViewBuilder var control: Control

    init(_ title: String, @ViewBuilder control: () -> Control) {
        self.title = title
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title).accessibilityHidden(true)
            Spacer(minLength: 0)
            control.labelsHidden()
        }
        .settingsRow()
    }
}

struct SettingsToggle: View {
    var title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title) { Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small) }
    }
}

/// A few choices side by side. The system's own puts white on the look's accent, and takes far longer to build.
struct SettingsChoice<Value: Hashable>: View {
    @Environment(\.look) private var look
    var title: String
    var values: [Value]
    var selection: Value?
    var name: (Value) -> String
    var choose: (Value) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(values, id: \.self) { value in
                let chosen = value == selection
                Button { choose(value) } label: {
                    Text(name(value)).font(.system(size: 13))
                        .foregroundStyle(chosen ? look.ink : look.quiet)
                        .frame(width: 84, height: 26)
                        .background(chosen ? look.raised : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .padding(2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlBareStyle())
                .accessibilityLabel("\(title), \(name(value))")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .background(look.ground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

extension View {
    func settingsRow() -> some View {
        padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }
}

// MARK: - Menu bar

private struct MenuBarPane: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look
    @AppStorage("showDockIcon") private var showDockIcon = false

    var body: some View {
        Group {
            SettingsSection("Icon") {
                HStack(spacing: 10) {
                    ForEach(MenuBarStyle.allCases, id: \.self) { style in tile(style) }
                }
                .padding(.vertical, 8)
                .settingsRow()
                .accessibilityElement(children: .contain)
            }
            SettingsSection {
                SettingsRow("Pause lasts") {
                    Picker("Pause lasts", selection: $model.pauseLength) {
                        ForEach(PauseLength.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .fixedSize()
                }
                SettingsToggle("Show Ember in the Dock", isOn: $showDockIcon)
            }
        }
        .onChange(of: showDockIcon) { _, visible in
            NSApp.setActivationPolicy(visible ? .regular : .accessory)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// The icon by day, in the evening and at night.
    private func tile(_ style: MenuBarStyle) -> some View {
        let chosen = model.menuBarStyle == style
        return Button { model.menuBarStyle = style } label: {
            VStack(spacing: 10) {
                Group {
                    if style == .temperature {
                        Text(MenuBarMark(style: style, phase: .night, kelvin: model.curve.nightKelvin).title)
                            .font(.system(size: 15).monospacedDigit())
                    } else {
                        HStack(spacing: 8) {
                            ForEach([(Phase.day, 6500.0), (.evening, model.curve.duskKelvin), (.night, model.curve.nightKelvin)], id: \.0) { phase, kelvin in
                                Image(nsImage: MenuBarMark(style: style, phase: phase, kelvin: kelvin).image(pointSize: 22)).renderingMode(.template)
                            }
                        }
                    }
                }
                .frame(height: 26)
                Text(style.label).font(.system(size: 12))
            }
            .foregroundStyle(chosen ? look.ink : look.quiet)
            .frame(maxWidth: .infinity).frame(height: 78)
            .background(look.ground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(look.ink, lineWidth: chosen ? 1.5 : 0) }
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlBareStyle())
        .accessibilityLabel(style.label)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

// MARK: - General

private struct GeneralPane: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look
    @State private var shareAnalytics = Analytics.isEnabled()
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        Group {
            SettingsSection {
                SettingsToggle("Adjust the display", isOn: $model.enabled)
                    .disabled(model.needsOnboarding || model.licenseLocked)
                    .help("While on, Ember turns off Night Shift and quits f.lux.")
                SettingsToggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
                if model.loginNeedsApproval || model.loginError != nil {
                    SettingsRow(model.loginError ?? "macOS needs your approval") {
                        if Installation.isInApplications() {
                            Button("Login Items…") { LoginItem.openSettings() }
                        } else {
                            Button("Show in Finder") { Installation.showInFinder() }
                        }
                    }
                }
            }
            SettingsSection("Shortcuts") {
                shortcut("Pause or resume", .togglePause)
                shortcut("Night light until morning", .toggleNightNow)
                shortcut("Darkroom, pure red", .toggleDarkroom)
                shortcut("Hold for true color", .peekTrueColor)
            }
            SettingsSection("Updates") {
                SettingsToggle("Check for updates automatically", isOn: $updates.automaticallyChecks)
                SettingsRow("Ember \(version)") {
                    Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck)
                }
            }
            SettingsSection {
                SettingsToggle("Share anonymous usage and crash reports", isOn: $shareAnalytics)
            }
            Button("Quit Ember") { model.quit() }
        }
        .onChange(of: shareAnalytics) { _, enabled in Analytics.setEnabled(enabled) }
    }

    private func shortcut(_ title: String, _ action: EmberHotkeyAction) -> some View {
        SettingsRow(title) { Text(action.shortcutLabel).foregroundStyle(look.quiet).accessibilityLabel("\(title), \(action.shortcutLabel)") }
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}
