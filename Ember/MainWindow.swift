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
            main = window(title: "Ember", size: NSSize(width: 660, height: 556),
                          toolbar: true, view: MainWindowView().environmentObject(model))
            main?.minSize = NSSize(width: 660, height: 556)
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
    @State private var selection = "light"

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Your light", systemImage: "sun.max").tag("light")
                    .listItemTint(Theme.ember)
                Label("Displays", systemImage: "display.2").tag("displays")
                    .listItemTint(Theme.ember)
                Label("Room & sensor", systemImage: "lightbulb.led").tag("room")
                    .listItemTint(Theme.ember)
                Label("Rhythm & travel", systemImage: "moon").tag("schedule")
                    .listItemTint(Theme.ember)
                Label("Intelligence", systemImage: "sparkles").tag("intelligence")
                    .listItemTint(Theme.ember)
                Label("About", systemImage: "info.circle").tag("about")
                    .listItemTint(Theme.ember)
            }
            .foregroundStyle(Theme.white)
            .navigationSplitViewColumnWidth(180)
        } detail: {
            Group {
                if selection == "about" {
                    AboutPane()
                } else if selection == "displays" {
                    displaysPane
                } else if selection == "room" {
                    roomPane
                } else if selection == "intelligence" {
                    intelligencePane
                } else if selection == "schedule" {
                    rhythmPane
                } else {
                    ScrollView {
                        MenuBarView(inMainWindow: true)
                            .environment(\.panelClockRunning, true)
                            .frame(maxWidth: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .foregroundStyle(Theme.white)
            .background { PanelMaterial() }
            .navigationTitle(navigationTitle)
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

    private var navigationTitle: String {
        switch selection {
        case "displays": return "Displays"
        case "room": return "Room & sensor"
        case "schedule": return "Rhythm & travel"
        case "intelligence": return "Intelligence"
        case "about": return "About"
        default: return "Your light"
        }
    }

    private var displaysPane: some View {
        DisplaysControlPane(
            displays: model.displayManager.displays.map { display in
                DisplayCardModel(
                    id: display.uuid,
                    name: display.name,
                    subtitle: display.profileName,
                    isBuiltIn: display.isBuiltIn,
                    supportsHardwareBrightness: display.supportsHardwareBrightness,
                    isColorAppBypassed: display.isColorAppBypassed,
                    pinnedTrueColor: display.override.pinnedTrueColor,
                    kelvinOffset: display.override.kelvinOffset,
                    dimOffset: display.override.dimOffset
                )
            },
            hardwareDimmingEnabled: $model.hardwareDimmingEnabled,
            bradfordColorMathEnabled: $model.bradfordColorMathEnabled,
            perDisplayBypassEnabled: $model.perDisplayBypassEnabled,
            darkroomEnabled: $model.darkroomEnabled,
            thermostatEnabled: $model.thermostatEnabled,
            apertureModeEnabled: $model.apertureModeEnabled,
            dawnBoostEnabled: $model.dawnBoostEnabled,
            retinalMelanopicEDI: model.retinalMelanopicEDI,
            roomCCT: model.ambientSensor.spectralSample?.cctKelvin,
            estimatedDLMOHour: model.circadianTwin.estimatedDLMOHour(),
            onTogglePin: { uuid, pinned in model.displayManager.setPinnedTrueColor(pinned, for: uuid) },
            onKelvinOffset: { uuid, offset in model.displayManager.setKelvinOffset(offset, for: uuid) },
            onDimOffset: { uuid, offset in model.displayManager.setDimOffset(offset, for: uuid) },
            onResetDisplay: { uuid in model.displayManager.resetOverride(for: uuid) }
        )
    }

    private var roomPane: some View {
        RoomSyncControlPane(
            roomLux: model.ambientSensor.lux,
            roomConditionTitle: model.ambientSensor.condition?.title,
            sensorAvailable: model.ambientSensor.isAvailable,
            ambientFusionEnabled: $model.ambientFusionEnabled,
            roomSyncEnabled: Binding(
                get: { model.roomSync.enabled },
                set: { model.roomSync.enabled = $0 }
            ),
            endpoints: model.roomSync.endpoints.map { endpoint in
                RoomEndpointCardModel(
                    id: endpoint.id,
                    name: endpoint.name,
                    kindTitle: endpoint.kind.title,
                    host: endpoint.host,
                    enabled: endpoint.enabled
                )
            },
            discoveredHosts: model.roomSync.discoveredHosts,
            isDiscovering: model.roomSync.isDiscovering,
            statusMessage: model.roomSync.lastSyncStatus,
            onScan: { model.roomSync.startDiscovery() },
            onAddHue: { name, host in
                Task { @MainActor in
                    let token = try? await model.roomSync.pairHueBridge(host: host)
                    let endpoint = RoomLightEndpoint(name: name.isEmpty ? "Hue Bridge" : name, kind: .hue, host: host)
                    model.roomSync.addEndpoint(endpoint, token: token)
                }
            },
            onAddWLED: { name, host in
                let endpoint = RoomLightEndpoint(name: name.isEmpty ? "WLED" : name, kind: .wled, host: host)
                model.roomSync.addEndpoint(endpoint)
            },
            onAddWebhook: { name, url, token in
                let endpoint = RoomLightEndpoint(name: name.isEmpty ? "Webhook" : name, kind: .webhook, host: url)
                model.roomSync.addEndpoint(endpoint, token: token.isEmpty ? nil : token)
            },
            onToggleEndpoint: { id in model.roomSync.toggleEndpoint(id: id) },
            onRemoveEndpoint: { id in model.roomSync.removeEndpoint(id: id) },
            onTestPulse: {
                model.roomSync.sync(
                    RoomLightCommand(
                        kelvin: model.state.kelvin,
                        dim: model.state.dim,
                        phase: model.state.phase,
                        darkroom: model.darkroomEnabled
                    ),
                    immediate: true
                )
            }
        )
    }

    private var rhythmPane: some View {
        let travelCard: TravelCardModel? = model.rhythm.travelPlan.map { plan in
            let now = Date()
            return TravelCardModel(
                destination: plan.destinationName,
                offsetHours: plan.offsetHours,
                dayIndex: plan.dayIndex(on: now),
                totalDays: plan.totalDays,
                todayShiftMinutes: plan.shiftMinutes(on: now)
            )
        }
        return RhythmControlPane(
            weekdayContent: { SleepScheduleView() },
            weekendEnabled: Binding(
                get: { model.rhythm.weekend.enabled },
                set: { model.rhythm.weekend.enabled = $0 }
            ),
            weekendWake: Binding(
                get: { model.rhythm.weekend.wake },
                set: { model.rhythm.weekend.wake = $0 }
            ),
            weekendBed: Binding(
                get: { model.rhythm.weekend.bed },
                set: { model.rhythm.weekend.bed = $0 }
            ),
            windDownCueEnabled: Binding(
                get: { model.rhythm.windDownCueEnabled },
                set: { model.rhythm.windDownCueEnabled = $0 }
            ),
            detectedTimezoneJumpHours: model.rhythm.detectedTimezoneJumpHours,
            activeTravelSummary: travelCard,
            onStartTravel: { destination, offsetHours in
                model.rhythm.startTravelShift(destination: destination, offsetHours: offsetHours)
            },
            onClearTravel: { model.rhythm.clearTravelShift() }
        )
    }

    private var intelligencePane: some View {
        IntelligenceControlPane(
            cameraSafeEnabled: Binding(
                get: { model.contextMonitor.cameraSafeEnabled },
                set: { model.contextMonitor.cameraSafeEnabled = $0 }
            ),
            isCameraActive: model.contextMonitor.isCameraActive,
            cinemaModeEnabled: Binding(
                get: { model.contextMonitor.cinemaModeEnabled },
                set: { model.contextMonitor.cinemaModeEnabled = $0 }
            ),
            activeCinemaApp: model.contextMonitor.activeCinemaApp,
            syncMacAppearance: Binding(
                get: { model.contextMonitor.syncMacAppearance },
                set: { model.contextMonitor.syncMacAppearance = $0 }
            ),
            hotkeysEnabled: Binding(
                get: { model.hotkeys.enabled },
                set: { model.hotkeys.enabled = $0 }
            ),
            hotkeyItems: EmberHotkeyAction.allCases.map { ($0.title, $0.shortcutLabel) },
            cliStatusMessage: model.cliStatusMessage,
            onInstallCLI: { model.installCLI() }
        )
    }
}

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
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}
