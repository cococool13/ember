import AppKit
import SwiftUI

/// Presentation only: every surface shares the same schedule and display model.
@MainActor
final class EmberWindows: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var main: NSWindow?
    private var preferences: NSWindow?

    init(model: AppModel) {
        self.model = model; super.init()
    }

    func showMain() {
        if main == nil {
            // Tall enough for all of Your light, fine-tuning included.
            main = window(title: "Ember", size: NSSize(width: 660, height: 680),
                          toolbar: true, view: MainWindowView().environmentObject(model))
            main?.minSize = NSSize(width: 660, height: 556)
            main?.backgroundColor = NSColor(Theme.coal)
        }
        show(main)
    }

    func showPreferences() {
        model.refreshWhileVisible()
        if preferences == nil {
            preferences = window(title: "Ember Settings", size: NSSize(width: 568, height: 640),
                                 view: SettingsWindowView().environmentObject(model))
            preferences?.minSize = NSSize(width: 568, height: 580)
        }
        show(preferences)
    }

    private func window<V: View>(title: String, size: NSSize, toolbar: Bool = false, view: V) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = title
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        if toolbar {
            window.toolbar = NSToolbar(identifier: title)
            window.toolbarStyle = .unified
        }
        window.contentView = NSHostingView(rootView: view)
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) {
        model.endScrub()
        // Release closed window trees immediately so menu-bar-only footprint stays minimal.
        if let closing = notification.object as? NSWindow {
            if closing === main {
                main = nil
            } else if closing === preferences {
                preferences = nil
            }
        }
    }

    private func show(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct MainWindowView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selection: String
    @FocusState private var isSidebarFocused: Bool

    init(selection: String = "light") {
        _selection = State(initialValue: selection)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                sidebarRow("Your light", symbol: "sun.max", tag: "light").tag("light")
                // `LaunchSmokeTests` looks for this name.
                sidebarRow("Sleep schedule", symbol: "moon", tag: "schedule").tag("schedule")
                sidebarRow("About", symbol: "info.circle", tag: "about").tag("about")
            }
            .focused($isSidebarFocused)
            .scrollContentBackground(.hidden)
            .background(Theme.coal)
            .navigationSplitViewColumnWidth(180)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(Theme.ashInk)
                .background(Theme.coal)
                .toolbarBackground(Theme.coal, for: .windowToolbar)
                .toolbarBackground(.visible, for: .windowToolbar)
                .toolbar {
                    Button { model.showPreferences?() } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .help("Settings (⌘,)")
                }
        }
        .preferredColorScheme(.dark)
        .onDisappear { model.endScrub() }
    }

    @ViewBuilder private var detail: some View {
        switch selection {
        case "schedule": SleepSchedulePane().navigationTitle("Sleep schedule")
        case "about": AboutPane().navigationTitle("About")
        default: LightControlPane().navigationTitle("Your light")
        }
    }

    private func sidebarRow(_ title: String, symbol: String, tag: String) -> some View {
        let isSelected = selection == tag
        return Label {
            Text(title)
                .foregroundStyle(isSelected ? Theme.ashInk : Theme.ash2)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(isSelected ? Theme.ember : Theme.ash2)
        }
        .listRowBackground(SidebarRowBackground(isSelected: isSelected, isFocused: isSidebarFocused))
    }
}

/// Lies over the selection macOS draws, which comes in the system accent or a grey, and draws the only pill there is. It has to
/// be opaque for that.
private struct SidebarRowBackground: View {
    var isSelected: Bool
    var isFocused: Bool

    var body: some View {
        Theme.coal.overlay {
            if isSelected {
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                shape
                    .fill(Theme.coalRaised)
                    .overlay(shape.strokeBorder(isFocused ? Theme.ash2 : Theme.steel, lineWidth: Theme.hairline))
                    .padding(.horizontal, 10)
            }
        }
    }
}

// MARK: - Your light

private struct LightControlPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ControlPane {
            MenuBarView(inMainWindow: true)
                .environment(\.panelClockRunning, true)
                .frame(maxWidth: .infinity)
            NudgeCard()
        }
        // The arrow keys and VoiceOver leave a preview on screen, and the way back is here.
        .onDisappear { model.endScrub() }
    }
}

// MARK: - Sleep schedule

private struct SleepSchedulePane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ControlPane {
            SleepTimesCard(rhythm: model.rhythm, wake: $model.wake, bed: $model.bed, strength: $model.strength)
        }
    }
}

private struct SleepTimesCard: View {
    @ObservedObject var rhythm: CircadianRhythm
    @Binding var wake: ClockTime
    @Binding var bed: ClockTime
    @Binding var strength: NightStrength

    var body: some View {
        CoalCard(rhythm.weekend.enabled ? "Weekdays" : "Every day") {
            HStack(spacing: 12) {
                ClockField(title: "Wake", symbol: "sunrise", time: $wake)
                ClockField(title: "Bedtime", symbol: "moon", time: $bed)
            }
            ControlRule()
            ControlToggle("Different times on weekends", isOn: $rhythm.weekend.enabled)
            if rhythm.weekend.enabled {
                HStack(spacing: 12) {
                    ClockField(title: "Weekend wake", symbol: "sunrise", time: $rhythm.weekend.wake)
                    ClockField(title: "Weekend bedtime", symbol: "moon", time: $rhythm.weekend.bed)
                }
            }
            ControlRule()
            VStack(alignment: .leading, spacing: 8) {
                Text("Night light")
                    .font(.system(size: 13))
                    .accessibilityHidden(true)
                ControlSegments(name: "Night light", options: NightStrength.allCases, selection: $strength, label: \.label)
            }
        }
    }
}

/// The same nudges the shortcuts and the menu bar icon make.
private struct NudgeCard: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        CoalCard("Fine-tune") {
            VStack(alignment: .leading, spacing: 10) {
                ControlSlider(
                    title: "Color temperature",
                    value: Binding(
                        get: { model.manualKelvinOffset },
                        set: { model.handleCommand(.setManual(kelvin: model.state.kelvin + $0, dim: nil)) }
                    ),
                    range: -1200 ... 1200,
                    step: 50,
                    neutral: 0,
                    reading: ControlFormat.kelvinOffset(model.manualKelvinOffset),
                    ends: ("Warmer", "Cooler")
                )
                ControlSlider(
                    title: "Brightness",
                    value: Binding(
                        get: { model.manualDimOffset },
                        set: { model.handleCommand(.setManual(kelvin: nil, dim: model.state.dim + $0)) }
                    ),
                    range: -0.35 ... 0.35,
                    step: 0.01,
                    neutral: 0,
                    reading: ControlFormat.percentOffset(model.manualDimOffset),
                    ends: ("Dimmer", "Brighter")
                )
            }
        } accessory: {
            Button("Reset") { model.resetManualOverride() }
                .buttonStyle(ControlPillStyle())
                .disabled(model.manualKelvinOffset == 0 && model.manualDimOffset == 0)
                .accessibilityLabel("Reset fine-tuning")
        }
        .disabled(!model.isActive)
    }
}

// MARK: - Settings

struct SettingsWindowView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("showDockIcon") private var showDockIcon = false
    @State private var shareAnalytics = Analytics.isEnabled()
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        Form {
            Section("Sleep schedule") {
                HStack(spacing: 16) {
                    ClockField(title: "Wake", symbol: "sunrise", time: $model.wake)
                    ClockField(title: "Bedtime", symbol: "moon", time: $model.bed)
                }
                Picker("Night light", selection: $model.strength) {
                    ForEach(NightStrength.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            Section("Display & location") {
                PreferencesView()
            }
            Section {
                Toggle("Show Ember in the Dock", isOn: $showDockIcon)
            } header: {
                Text("Appearance")
            } footer: {
                Text("When hidden, Ember stays available in the menu bar. Closing a window keeps your light running.")
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $updates.automaticallyChecks)
                Button("Check for Updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
            Section {
                Toggle("Share anonymous usage and crash reports", isOn: $shareAnalytics)
            } footer: {
                Text("Anonymous events and crash reports help fix bugs. No personal data.")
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
}

/// A heavy word set edge to edge, the way the site's hero sets its rows.
struct PosterWord: View {
    var word: String
    var maxSize: CGFloat = 160

    var body: some View {
        GeometryReader { proxy in
            // Letter by letter where Core Text puts them, as on the setup poster,
            // so the word ends exactly at the trailing edge.
            let layout = PosterLayout.make(rows: [word], width: proxy.size.width,
                                           maxHeight: min(maxSize, proxy.size.height) / PosterLayout.lead)
            ZStack(alignment: .topLeading) {
                ForEach(Array(layout.letters.enumerated()), id: \.offset) { _, letter in
                    Text(letter.character)
                        .font(Theme.poster(layout.fontSize))
                        .fixedSize()
                        .frame(width: letter.width, height: layout.rowHeight)
                        .position(x: letter.x + letter.width / 2, y: proxy.size.height - layout.rowHeight / 2)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(word.capitalized)
        .accessibilityAddTraits(.isHeader)
    }
}

struct AboutPane: View {
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer(minLength: 0)
            EmberMark(lit: true).frame(width: 44, height: 44)
            PosterWord(word: "EMBER")
                .frame(height: 112)
                .foregroundStyle(Theme.ashInk)
            Text("Version \(version). $9 one time. macOS 14 or later, Apple silicon and Intel.")
                .font(Theme.body(13)).foregroundStyle(Theme.ember)
            Text("Ember warms and dims your display after sunset on a circadian curve. It lives in the menu bar and keeps running when you close its windows.")
                .font(Theme.body(14)).foregroundStyle(Theme.ash2)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 380, alignment: .leading)
            // CC BY-SA asks for a link to the license. Inside a `Text` the keyboard can't reach one.
            if let license = URL(string: "https://creativecommons.org/licenses/by-sa/4.0/") {
                Link(destination: license) {
                    Text("Spectral weights derived from CIE S 026:2018, CIE 1951, and CIE 1931 datasets (\(Text("CC BY-SA 4.0").underline())).")
                        .font(.system(size: 11)).foregroundStyle(Theme.ash2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 380, alignment: .leading)
            }
        }
        .padding(28)
        // Without the zeros the split view takes the height of this text at its narrowest, 3,600 pt, for a minimum, and the
        // whole window lays out off screen.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .bottomLeading)
    }
}
