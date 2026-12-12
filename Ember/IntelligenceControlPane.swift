import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct IntelligenceControlPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ControlPane {
            AppProfilesCard(context: model.contextMonitor) { id in
                model.colorAppBypass && ColorApps.matches(bundleID: id, additional: model.additionalColorApps)
            }
            CoalCard("True color") {
                ControlToggle(
                    "Circular loupe",
                    caption: "Hold ⌃⌥L for a circular loupe instead of full-screen peek",
                    isOn: $model.loupeModeEnabled
                )
                ControlRule()
                ControlToggle(
                    "Aperture focus",
                    caption: model.colorAppBypass
                        ? "While a true color app is in front, its windows keep true color and the desktop around them stays warm."
                        : "True color apps are off in Settings.",
                    isOn: $model.apertureModeEnabled
                )
                .disabled(!model.colorAppBypass)
            }
            AutomationCard(
                sampler: model.photonSampler,
                thermostat: $model.thermostatEnabled,
                dawnBoost: $model.dawnBoostEnabled,
                isBoosting: isBoosting
            )
            ContextCard(context: model.contextMonitor)
            ShortcutsCard(hotkeys: model.hotkeys)
            CommandLineCard(message: model.cliStatusMessage) { model.installCLI() }
        }
    }

    /// `dawnBoostIntensity` is what the light asks for. `DawnBoostEngine` draws nothing in Low Power Mode or on a hot Mac.
    private var isBoosting: Bool {
        let info = ProcessInfo.processInfo
        let scale = DawnBoostMath.thermalScale(thermalState: info.thermalState, lowPowerMode: info.isLowPowerModeEnabled)
        return model.dawnBoostIntensity * scale > 0.02
    }
}

// MARK: - App profiles

extension [OpticalAppProfile] {
    /// One profile per app. An app that has one gets the new one in its place.
    mutating func set(_ profile: OpticalAppProfile) {
        if let index = firstIndex(where: { $0.bundleID == profile.bundleID }) {
            self[index] = profile
        } else {
            append(profile)
        }
    }

    mutating func remove(bundleID: String) {
        removeAll { $0.bundleID == bundleID }
    }
}

private struct AppProfilesCard: View {
    @ObservedObject var context: ContextMonitor
    var isColorApp: (_ bundleID: String) -> Bool
    @State private var isChoosing = false
    @State private var isInvalid = false

    var body: some View {
        CoalCard("App profiles") {
            ControlNote("From evening to morning, the screen takes on an app's profile while that app is in front.")
            ForEach(context.appProfiles) { profile in
                ControlRule()
                AppProfileRow(
                    profile: profile,
                    isColorApp: isColorApp(profile.bundleID),
                    update: { context.appProfiles.set($0) },
                    remove: { context.appProfiles.remove(bundleID: profile.bundleID) }
                )
            }
        } accessory: {
            Button("Add app…") { isChoosing = true }
                .buttonStyle(ControlPillStyle())
        }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.applicationBundle]) { result in
            guard case let .success(url) = result else { return }
            add(url)
        }
        .alert("Couldn't add this app", isPresented: $isInvalid) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("It has no bundle identifier, so Ember can't tell when it is in front.")
        }
    }

    private func add(_ url: URL) {
        guard let id = Bundle(url: url)?.bundleIdentifier else {
            isInvalid = true
            return
        }
        // Choosing an app again keeps what was set for it.
        guard !context.appProfiles.contains(where: { $0.bundleID == id }) else { return }
        let name = FileManager.default.displayName(atPath: url.path)
        context.appProfiles.set(OpticalAppProfile(bundleID: id, appName: name, look: .preset(.reading)))
    }
}

private struct AppProfileRow: View {
    var profile: OpticalAppProfile
    var isColorApp: Bool
    var update: (OpticalAppProfile) -> Void
    var remove: () -> Void

    private enum Choice: Hashable {
        case preset(OpticalAppProfile.Preset)
        case custom
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.appName)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    ControlNote(summary)
                }
                Spacer(minLength: 8)
                Picker("Profile for \(profile.appName)", selection: choice) {
                    ForEach(OpticalAppProfile.Preset.allCases, id: \.self) { preset in
                        Text(preset.title).tag(Choice.preset(preset))
                    }
                    Divider()
                    Text("Custom").tag(Choice.custom)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                Button { setEnabled(!profile.enabled) } label: {
                    ControlSwitch(isOn: profile.enabled)
                        .frame(minWidth: 32, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlBareStyle())
                .accessibilityRepresentation {
                    Toggle(profile.appName, isOn: Binding(get: { profile.enabled }, set: setEnabled))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                Button("Remove \(profile.appName)", systemImage: "minus.circle", action: remove)
                    .labelStyle(.iconOnly)
                    .buttonStyle(IconButtonStyle())
                    .help("Remove \(profile.appName)")
            }
            if case let .custom(kelvin, dim) = profile.sanitized.look {
                VStack(alignment: .leading, spacing: 12) {
                    ControlSlider(
                        title: "Color temperature",
                        spokenTitle: "\(profile.appName) color temperature",
                        value: Binding(get: { kelvin }, set: { setLook(.custom(kelvin: $0, dim: dim)) }),
                        range: 1200 ... 6500,
                        step: 100,
                        reading: ControlFormat.kelvin(kelvin),
                        ends: ("Warmer", "Cooler")
                    )
                    ControlSlider(
                        title: "Brightness",
                        spokenTitle: "\(profile.appName) brightness",
                        value: Binding(get: { dim }, set: { setLook(.custom(kelvin: kelvin, dim: $0)) }),
                        range: 0.2 ... 1,
                        step: 0.05,
                        reading: ControlFormat.percent(dim),
                        ends: ("Dimmer", "Brighter")
                    )
                }
                .coalWell()
            }
        }
    }

    private var summary: String {
        let target = profile.target
        let light = if target.darkroomMix > 0 {
            "Pure red"
        } else if DisplayEngine.isNeutral(target) {
            "No tint"
        } else {
            "\(ControlFormat.kelvin(target.kelvin)), \(ControlFormat.percent(target.dim))"
        }
        return isColorApp ? "\(light). Its display stays in true color, because it is a true color app." : light
    }

    private var choice: Binding<Choice> {
        Binding {
            if case let .preset(preset) = profile.look {
                return .preset(preset)
            }
            return .custom
        } set: { choice in
            switch choice {
            case let .preset(preset):
                setLook(.preset(preset))
            case .custom:
                // Starts from the color and brightness the app has now. There is no custom red.
                setLook(.custom(kelvin: profile.target.kelvin, dim: profile.target.dim))
            }
        }
    }

    private func setLook(_ look: OpticalAppProfile.Look) {
        var changed = profile
        changed.look = look
        update(changed)
    }

    private func setEnabled(_ enabled: Bool) {
        var changed = profile
        changed.enabled = enabled
        update(changed)
    }
}

// MARK: - Automation

private struct AutomationCard: View {
    @ObservedObject var sampler: ScreenPhotonSampler
    @Binding var thermostat: Bool
    @Binding var dawnBoost: Bool
    var isBoosting: Bool

    var body: some View {
        CoalCard("Automation") {
            ControlToggle(
                "Thermostat",
                caption: "From evening to morning, warms and dims bright pages more and dark ones less. Reads the screen at 32 × 18 pixels.",
                isOn: $thermostat
            )
            if thermostat, !sampler.hasPermission {
                HStack(spacing: 8) {
                    ControlProblem("Waiting for Screen Recording permission. Allow Ember, then reopen it.")
                    Spacer(minLength: 8)
                    Button("Open System Settings…", action: openScreenRecording)
                        .buttonStyle(ControlPillStyle(isPrimary: true))
                }
            }
            ControlRule()
            ControlToggle(
                "Dawn boost",
                caption: "On an XDR display, a glow brighter than white around the edge in the morning. With a light sensor, a bright room ends it.",
                status: isBoosting ? "Glowing" : nil,
                isOn: $dawnBoost
            )
        }
    }

    private func openScreenRecording() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct ContextCard: View {
    @ObservedObject var context: ContextMonitor

    private static let cameraLight = ContextOverride.cameraSafe.target ?? .neutral

    var body: some View {
        CoalCard("Context") {
            ControlToggle(
                "Camera-safe light",
                caption: "Holds \(ControlFormat.look(Self.cameraLight)) from evening to morning while your camera is on, so your face looks natural on video.",
                status: context.isCameraActive ? "Camera on" : nil,
                isOn: $context.cameraSafeEnabled
            )
            ControlRule()
            ControlToggle(
                "Full-screen cinema",
                caption: "Holds \(ControlFormat.look(OpticalAppProfile.Preset.cinema.target)) while TV, VLC, QuickTime Player or another video app fills the screen. Not for video in a browser.",
                status: context.activeCinemaApp,
                isOn: $context.cinemaModeEnabled
            )
            ControlRule()
            ControlToggle(
                "Sync macOS Dark Mode",
                caption: "Dark from evening to morning, Light by day.",
                isOn: $context.syncMacAppearance
            )
        }
    }
}

// MARK: - Keyboard and Terminal

private struct ShortcutsCard: View {
    @ObservedObject var hotkeys: GlobalHotkeys

    var body: some View {
        CoalCard("Keyboard") {
            ControlToggle("Global shortcuts", caption: "Work in any app, and need no extra permission.", isOn: $hotkeys.enabled)
            VStack(spacing: 8) {
                ForEach(EmberHotkeyAction.allCases) { action in
                    HStack(spacing: 8) {
                        Text(action.title)
                            .font(.system(size: 12))
                        Spacer(minLength: 8)
                        Text(action.shortcutLabel)
                            .font(Theme.mono(12))
                            .foregroundStyle(hotkeys.enabled ? Theme.ember : Theme.ash2)
                            .accessibilityLabel(Self.spoken(action.shortcutLabel))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .coalWell()
            ControlNote(iconGestures)
        }
    }

    /// Before macOS 26 the icon's window is Ember's own, and the global monitor `StatusItem` scrolls by never hears of it.
    private var iconGestures: String {
        if #available(macOS 26.0, *) {
            return "On the menu bar icon: scroll for warmth, Option-scroll for brightness, right-click for more."
        }
        return "Right-click the menu bar icon for more."
    }

    /// VoiceOver doesn't read the symbols as keys.
    private static func spoken(_ shortcut: String) -> String {
        let names: [Character: String] = ["⌃": "Control", "⌥": "Option", "[": "Left Bracket", "]": "Right Bracket"]
        return shortcut.map { names[$0] ?? String($0) }.joined(separator: " ")
    }
}

private struct CommandLineCard: View {
    var message: String?
    var install: () -> Void

    /// macOS comes without that folder, and where it exists it can belong to root.
    private static let nextStep = "Paste it in Terminal. If it fails, run sudo mkdir -p /usr/local/bin, "
        + "then the copied command with sudo in front."

    private static let commands = [
        ("ember status", "What Ember is doing"),
        ("ember twin", "Body clock estimate and light scores"),
        ("ember spectrum", "Room light and what reaches your eye"),
        ("ember displays", "Each display"),
        ("ember breath", "Play the bedtime candle breath now"),
        ("ember loupe", "Turn the circular loupe on or off"),
    ]

    var body: some View {
        CoalCard("Command line") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Self.commands, id: \.0) { command, purpose in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(command)
                            .font(Theme.mono(12))
                        Spacer(minLength: 8)
                        ControlNote(purpose)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .coalWell()
            HStack(spacing: 8) {
                ControlNote(message.map { "\($0) \(Self.nextStep)" } ?? "Copies one command that links Ember into /usr/local/bin.")
                Spacer(minLength: 8)
                Button("Install CLI…", action: install)
                    .buttonStyle(ControlPillStyle())
            }
        }
    }
}
