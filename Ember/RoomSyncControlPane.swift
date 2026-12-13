import SwiftUI

struct RoomSyncControlPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ControlPane {
            RoomLightCard(
                sensor: model.ambientSensor,
                melanopicEDI: model.retinalMelanopicEDI > 0 ? model.retinalMelanopicEDI : nil,
                adapts: $model.ambientFusionEnabled
            )
            RoomLampsCard(sync: model.roomSync, send: sendLight)
            AddLightCard(sync: model.roomSync, send: sendLight)
        }
        .onDisappear { model.roomSync.stopDiscovery() }
    }

    /// The light the lamps should have now, without waiting for the next change. While Ember is off, its last command is old.
    private func sendLight() {
        let scheduledTarget = DisplayEngine.Target(model.state)
        let scheduled = RoomLightCommand(
            kelvin: model.state.kelvin,
            dim: model.state.dim,
            phase: model.state.phase,
            darkroom: model.darkroomEnabled && !DisplayEngine.isNeutral(scheduledTarget)
        )
        var command = model.enabled ? (model.lastRoomCommand ?? scheduled) : scheduled
        let commandTarget = DisplayEngine.Target(kelvin: command.kelvin, dim: command.dim)
        if command.darkroom, DisplayEngine.isNeutral(commandTarget) {
            command.darkroom = false
        }
        model.roomSync.sync(command, immediate: true)
    }
}

// MARK: - Sensor

private struct RoomLightCard: View {
    @ObservedObject var sensor: AmbientLightSensor
    /// Estimated melanopic EDI. Without a reading from the sensor it is the screen's share alone.
    var melanopicEDI: Double?
    @Binding var adapts: Bool

    private var isMissing: Bool {
        sensor.lux == nil && !sensor.isAvailable
    }

    var body: some View {
        CoalCard("Ambient light") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 8) {
                    ControlReading(label: "Light sensor", value: sensor.lux.map { "\(Self.lux($0)) lx" })
                    ControlReading(label: "Room color", value: sensor.spectralSample?.cctKelvin.map(ControlFormat.kelvin))
                    ControlReading(
                        label: sensor.spectralSample == nil ? "Screen m-EDI" : "m-EDI at the eye",
                        value: melanopicEDI.map { "About \(Self.lux($0)) lx" }
                    )
                }
                if isMissing {
                    ControlNote("This Mac has no light sensor, so Ember goes by the schedule alone.")
                } else {
                    LuxScale(lux: sensor.lux)
                }
            }
            .coalWell()
            ControlToggle(
                "Ambient light fusion",
                caption: "From evening to morning, eases off in a bright room and dims further in a dark one.",
                isOn: Binding(
                    get: { isMissing ? false : adapts },
                    set: { adapts = $0 }
                )
            )
            .disabled(isMissing)
        }
    }

    private static func lux(_ value: Double) -> String {
        value < 10 ? String(format: "%.1f", value) : Int(value.rounded()).formatted()
    }
}

/// Lux on a log scale, with a mark where each `RoomLightCondition` begins.
private struct LuxScale: View {
    var lux: Double?

    private static let bands: [(name: String, condition: RoomLightCondition, from: Double, to: Double)] = [
        ("Dark", .dark, 0, 15), ("Dim", .dim, 15, 80), ("Indoor", .indoor, 80, 350), ("Bright", .bright, 350, 1000),
    ]

    private static func position(_ lux: Double) -> Double {
        log10(min(1000, max(0, lux)) + 1) / log10(1001)
    }

    var body: some View {
        let current = lux.map(RoomLightCondition.from(lux:))
        VStack(alignment: .leading, spacing: 4) {
            ControlMeter(progress: lux.map(Self.position) ?? 0)
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    ForEach(Self.bands, id: \.name) { band in
                        Text(band.name)
                            .font(.system(size: 10, weight: band.condition == current ? .semibold : .regular))
                            .foregroundStyle(band.condition == current ? Theme.ashInk : Theme.ash2)
                            .padding(.leading, band.from == 0 ? 0 : 4)
                            .frame(width: proxy.size.width * (Self.position(band.to) - Self.position(band.from)), alignment: .leading)
                            .overlay(alignment: .leading) {
                                if band.from > 0 {
                                    Rectangle().fill(Theme.pillBorder).frame(width: Theme.hairline)
                                }
                            }
                    }
                }
            }
            .frame(height: 13)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Room")
        .accessibilityValue(current?.title ?? "Waiting for the first reading")
    }
}

// MARK: - Lamps

struct RoomLampsCard: View {
    @ObservedObject var sync: RoomLightSync
    var send: () -> Void

    private var canSend: Bool {
        sync.enabled && sync.endpoints.contains(where: \.enabled)
    }

    /// A reason that one of the lights gives isn't repeated, not even once that light is off.
    private var summary: String? {
        guard sync.enabled, !sync.endpoints.isEmpty else { return nil }
        let reasons = sync.endpoints.compactMap { sync.health[$0.id]?.lastError }
        return reasons.contains(sync.lastSyncStatus) ? nil : sync.lastSyncStatus
    }

    var body: some View {
        CoalCard("Room lights") {
            ControlToggle(
                "Sync room lights",
                caption: "Turns the lights below on and keeps them at Ember's color and brightness.",
                isOn: $sync.enabled
            )
            ControlRule()
            if sync.endpoints.isEmpty {
                ControlNote("No lights yet.")
            } else {
                ForEach(sync.endpoints) { endpoint in
                    RoomLampRow(
                        endpoint: endpoint,
                        health: sync.enabled && endpoint.enabled ? sync.health[endpoint.id] : nil,
                        toggle: { toggle(endpoint) },
                        remove: { sync.removeEndpoint(id: endpoint.id) }
                    )
                    ControlRule()
                }
                HStack(spacing: 8) {
                    if let summary {
                        ControlNote(summary)
                    }
                    Spacer(minLength: 8)
                    Button("Test lights", action: send)
                        .buttonStyle(ControlPillStyle())
                        .disabled(!canSend)
                        .help(canSend ? "Sends the current light again" : "Turn on sync and a light first")
                }
            }
        }
    }

    /// A light that was just switched on hasn't heard the last command. Switching one off sends nothing: every command also turns
    /// lamps on.
    private func toggle(_ endpoint: RoomLightEndpoint) {
        sync.toggleEndpoint(id: endpoint.id)
        if !endpoint.enabled {
            send()
        }
    }
}

struct RoomLampRow: View {
    var endpoint: RoomLightEndpoint
    /// Nil until it has been asked, and while it is off.
    var health: RoomLightHealth?
    var toggle: () -> Void
    var remove: () -> Void

    private var place: String {
        switch endpoint.kind {
        case .hue:
            return "Every lamp on the Hue Bridge at \(endpoint.host)"
        case .wled:
            return "WLED at \(endpoint.host)"
        case .webhook:
            // Its path can be all it takes to call it, so only the server is shown.
            let text = endpoint.host.contains("://") ? endpoint.host : "http://\(endpoint.host)"
            return URL(string: text)?.host().map { "Webhook at \($0)" } ?? "Webhook"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(endpoint.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                ControlNote(place)
                if let error = health?.lastError {
                    ControlProblem(error)
                } else if let latency = health?.lastLatencyMs {
                    ControlNote("Answered in \(Int(latency.rounded())) ms")
                }
                if endpoint.colorCapable == false {
                    ControlNote("White only, so Darkroom shows as its warmest white.")
                }
            }
            Spacer(minLength: 8)
            Button(action: toggle) {
                ControlSwitch(isOn: endpoint.enabled)
                    .frame(minWidth: 32, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ControlBareStyle())
            .accessibilityRepresentation {
                Toggle(endpoint.name, isOn: Binding(get: { endpoint.enabled }, set: { _ in toggle() }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            Button("Remove \(endpoint.name)", systemImage: "minus.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle())
                .help("Remove \(endpoint.name)")
        }
    }
}

// MARK: - Adding a light

/// A light as typed into the form.
struct RoomLightDraft: Equatable {
    var kind = RoomLightKind.hue
    var name = ""
    var host = ""
    var token = ""

    init(kind: RoomLightKind = .hue, name: String = "", host: String = "", token: String = "") {
        self.kind = kind
        self.name = name
        self.host = host
        self.token = token
    }

    /// Scanning only gives Bonjour names. WLED answers to its name on the network, whatever its owner calls it. A Hue Bridge
    /// doesn't, so its address is left to fill in.
    init(discovered name: String) {
        let isWLED = name.localizedCaseInsensitiveContains("wled") || !name.localizedCaseInsensitiveContains("hue")
        self.init(kind: isWLED ? .wled : .hue, name: name, host: isWLED && !name.contains(" ") ? "\(name).local" : "")
    }
}

extension RoomLightSync {
    /// Adds the light, or returns why it couldn't. A Hue Bridge takes no commands without the key it gives out while its link
    /// button is lit, so it isn't added before that.
    func add(_ draft: RoomLightDraft) async -> String? {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var token = draft.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return RoomLightError.invalidHost.localizedDescription
        }
        if draft.kind == .hue {
            do {
                token = try await pairHueBridge(host: host)
            } catch {
                return error.localizedDescription
            }
        }
        let endpoint = RoomLightEndpoint(name: name.isEmpty ? draft.kind.shortTitle : name, kind: draft.kind, host: host)
        addEndpoint(endpoint, token: token.isEmpty ? nil : token)
        return nil
    }
}

private extension RoomLightKind {
    var shortTitle: String {
        switch self {
        case .hue: return "Hue Bridge"
        case .wled: return "WLED"
        case .webhook: return "Webhook"
        }
    }
}

private struct AddLightCard: View {
    @ObservedObject var sync: RoomLightSync
    var send: () -> Void
    @State private var draft = RoomLightDraft()
    @State private var problem: String?
    @State private var isAdding = false

    var body: some View {
        CoalCard("Add a light") {
            Group {
                ControlSegments(name: "Kind", options: RoomLightKind.allCases, selection: $draft.kind, label: \.shortTitle)
                HStack(alignment: .top, spacing: 12) {
                    ControlField(label: "Name", text: $draft.name, prompt: draft.kind.shortTitle)
                    ControlField(
                        label: "Address",
                        text: $draft.host,
                        prompt: draft.kind == .webhook ? "https://server/hook" : "192.168.1.20",
                        isCode: true
                    )
                }
                if draft.kind == .webhook {
                    ControlField(label: "Bearer token", text: $draft.token, prompt: "Optional", isCode: true, isSecret: true)
                }
            }
            // What is typed now would be gone once the bridge answers.
            .disabled(isAdding)
            HStack(spacing: 8) {
                if let problem {
                    ControlProblem(problem)
                } else {
                    ControlNote(hint)
                }
                Spacer(minLength: 8)
                Button(draft.kind == .hue ? (isAdding ? "Pairing…" : "Pair") : "Add", action: add)
                    .buttonStyle(ControlPillStyle(isPrimary: true))
                    .disabled(isAdding || draft.host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ControlRule()
            discovery
        }
        .onChange(of: draft) { problem = nil }
    }

    private var hint: String {
        switch draft.kind {
        case .hue: return "Controls every lamp on the bridge. Press its link button, then pair within 30 seconds."
        case .wled: return "Uses WLED's JSON API on your own network."
        case .webhook: return "Gets a POST with kelvin, mired, dim, phase and darkroom."
        }
    }

    private var discovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ControlNote(scanNote)
                Spacer(minLength: 8)
                Button(sync.isDiscovering ? "Stop" : "Scan") {
                    if sync.isDiscovering {
                        sync.stopDiscovery()
                    } else {
                        sync.startDiscovery()
                    }
                }
                .buttonStyle(ControlPillStyle())
                .accessibilityLabel(sync.isDiscovering ? "Stop scanning" : "Scan the network")
            }
            ForEach(sync.discoveredHosts, id: \.self) { name in
                Button(name) { draft = RoomLightDraft(discovered: name) }
                    .buttonStyle(ControlPillStyle())
                    .accessibilityLabel("Fill in \(name)")
            }
        }
    }

    private var scanNote: String {
        if !sync.discoveredHosts.isEmpty {
            return draft.kind == .hue && !draft.name.isEmpty && draft.host.isEmpty
                ? "Scanning finds a bridge's name. Its IP address is in the Hue app."
                : "Pick one to fill in the form."
        }
        return sync.isDiscovering ? "Looking for Hue and WLED…" : "Find Hue and WLED on your network."
    }

    private func add() {
        isAdding = true
        Task {
            let failure = await sync.add(draft)
            isAdding = false
            if failure == nil {
                draft = RoomLightDraft(kind: draft.kind)
                send()
            }
            problem = failure
            if let failure {
                // Or VoiceOver says nothing, and the bridge only waits 30 seconds.
                var spoken = AttributedString(failure)
                spoken.accessibilitySpeechAnnouncementPriority = .high
                AccessibilityNotification.Announcement(spoken).post()
            }
        }
    }
}
