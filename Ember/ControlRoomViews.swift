import SwiftUI

// MARK: - Value-Type View Models

struct DisplayCardModel: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var subtitle: String
    var isBuiltIn: Bool
    var supportsHardwareBrightness: Bool
    var isColorAppBypassed: Bool
    var pinnedTrueColor: Bool
    /// Fine-tune color temperature offset in Kelvin (-800...800).
    var kelvinOffset: Double
    /// Normalized brightness offset (-0.25...0.25, displayed as -25%...+25%).
    var dimOffset: Double
}

struct RoomEndpointCardModel: Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var kindTitle: String
    var host: String
    var enabled: Bool
}

struct TravelCardModel: Equatable, Sendable {
    var destination: String
    var offsetHours: Double
    var dayIndex: Int
    var totalDays: Int
    var todayShiftMinutes: Int
}

// MARK: - 1. Displays Control Pane

struct DisplaysControlPane: View {
    var displays: [DisplayCardModel]
    @Binding var hardwareDimmingEnabled: Bool
    @Binding var bradfordColorMathEnabled: Bool
    @Binding var perDisplayBypassEnabled: Bool
    @Binding var darkroomEnabled: Bool
    var thermostatEnabled: Binding<Bool> = .constant(false)
    var apertureModeEnabled: Binding<Bool> = .constant(false)
    var dawnBoostEnabled: Binding<Bool> = .constant(true)
    var retinalMelanopicEDI: Double = 0
    var roomCCT: Double? = nil
    var estimatedDLMOHour: Double? = nil
    var onTogglePin: (String, Bool) -> Void
    var onKelvinOffset: (String, Double) -> Void
    var onDimOffset: (String, Double) -> Void
    var onResetDisplay: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlPaneHeader(
                    title: "Displays",
                    subtitle: "Hardware backlight control, chromatic adaptation, and per-display offsets."
                )

                VStack(alignment: .leading, spacing: 0) {
                    ControlSectionLabel(title: "Engine")
                        .padding(.bottom, 6)

                    ToggleRow(
                        title: "Hardware backlight dimming",
                        caption: "Dims supported panels via backlight before software gamma.",
                        isOn: $hardwareDimmingEnabled
                    )
                    ControlDivider()
                    ToggleRow(
                        title: "Per-display true color bypass",
                        caption: "Restores native color only on the display showing a color app.",
                        isOn: $perDisplayBypassEnabled
                    )
                    ControlDivider()
                    ToggleRow(
                        title: "ICC Bradford color matching",
                        caption: "Chromatic adaptation keeps neutrals balanced across wide-gamut displays.",
                        isOn: $bradfordColorMathEnabled
                    )
                    ControlDivider()
                    ToggleRow(
                        title: "Darkroom (pure red)",
                        caption: "Drops green and blue channels to preserve night vision.",
                        isOn: $darkroomEnabled
                    )
                }
                .emberCard()

                VStack(alignment: .leading, spacing: 0) {
                    ControlSectionLabel(title: "Circadian Photonics")
                        .padding(.bottom, 6)

                    ToggleRow(
                        title: "Melanopic photon thermostat",
                        caption: "Samples screen content (32×18) to keep dark mode crisp and clamp white-page glare under CIE S 026 limits.",
                        isOn: thermostatEnabled
                    )
                    ControlDivider()
                    ToggleRow(
                        title: "True-color window apertures",
                        caption: "Keeps color-critical windows 100% D65 P3 while optically warming the surrounding desktop.",
                        isOn: apertureModeEnabled
                    )
                    ControlDivider()
                    ToggleRow(
                        title: "Morning XDR dawn boost",
                        caption: "Uses unused Liquid Retina XDR EDR headroom during your circadian phase-advance window.",
                        isOn: dawnBoostEnabled
                    )
                    ControlDivider()
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("RETINAL m-EDI")
                                .font(Theme.body(10))
                                .foregroundStyle(Theme.ash2)
                            Text(String(format: "%.1f lux", retinalMelanopicEDI))
                                .font(Theme.body(13))
                        }
                        if let roomCCT {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("ROOM CCT")
                                    .font(Theme.body(10))
                                    .foregroundStyle(Theme.ash2)
                                Text("\(Int(roomCCT.rounded())) K")
                                    .font(Theme.body(13))
                            }
                        }
                        if let dlmo = estimatedDLMOHour {
                            let h = Int(dlmo) % 24
                            let m = Int((dlmo - floor(dlmo)) * 60)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("EST. DLMO")
                                    .font(Theme.body(10))
                                    .foregroundStyle(Theme.ash2)
                                Text(ClockTime(hour: h, minute: m).label)
                                    .font(Theme.body(13))
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, 10)
                }
                .emberCard()

                VStack(alignment: .leading, spacing: 12) {
                    ControlSectionLabel(title: "Connected displays")

                    if displays.isEmpty {
                        Text("No active displays detected.")
                            .font(Theme.body(13))
                            .foregroundStyle(Theme.ash2)
                            .emberCard()
                    } else {
                        ForEach(displays) { display in
                            DisplayControlCard(
                                display: display,
                                onTogglePin: { onTogglePin(display.id, $0) },
                                onKelvinOffset: { onKelvinOffset(display.id, $0) },
                                onDimOffset: { onDimOffset(display.id, $0) },
                                onReset: { onResetDisplay(display.id) }
                            )
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.ashInk)
    }
}

private struct DisplayControlCard: View {
    var display: DisplayCardModel
    var onTogglePin: (Bool) -> Void
    var onKelvinOffset: (Double) -> Void
    var onDimOffset: (Double) -> Void
    var onReset: () -> Void

    private var hasCustomization: Bool {
        display.pinnedTrueColor || abs(display.kelvinOffset) >= 1 || abs(display.dimOffset) >= 0.005
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(display.name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.ashInk)
                    if !display.subtitle.isEmpty {
                        Text(display.subtitle)
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.ash2)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    ControlBadge(text: display.isBuiltIn ? "Built-in" : "External")
                    ControlBadge(text: display.supportsHardwareBrightness ? "HW Brightness" : "Gamma")
                    if display.isColorAppBypassed {
                        ControlBadge(text: "Bypass active", emphasized: true)
                    }
                }
            }

            ControlDivider()

            ToggleRow(
                title: "Pin true color",
                caption: "Keep this display at native 6500K regardless of schedule.",
                isOn: Binding(
                    get: { display.pinnedTrueColor },
                    set: { onTogglePin($0) }
                )
            )
            .padding(.vertical, -6)

            ControlDivider()

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Kelvin offset")
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.ashInk)
                        Spacer()
                        Text(ControlFormat.kelvinOffset(display.kelvinOffset))
                            .emberReading(11)
                            .monospacedDigit()
                            .foregroundStyle(abs(display.kelvinOffset) >= 1 ? Theme.ember : Theme.ash2)
                    }
                    Slider(
                        value: Binding(
                            get: { display.kelvinOffset },
                            set: { onKelvinOffset($0) }
                        ),
                        in: -800 ... 800,
                        step: 50
                    )
                    .tint(Theme.ember)
                    .accessibilityLabel("\(display.name) Kelvin offset")
                    .accessibilityValue(ControlFormat.kelvinOffset(display.kelvinOffset))

                    HStack {
                        Text("-800 K")
                        Spacer()
                        Text("0")
                        Spacer()
                        Text("+800 K")
                    }
                    .emberReading(10)
                    .monospacedDigit()
                    .foregroundStyle(Theme.ash2)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Dim offset")
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.ashInk)
                        Spacer()
                        Text(ControlFormat.dimOffset(display.dimOffset))
                            .emberReading(11)
                            .monospacedDigit()
                            .foregroundStyle(abs(display.dimOffset) >= 0.005 ? Theme.ember : Theme.ash2)
                    }
                    Slider(
                        value: Binding(
                            get: { display.dimOffset },
                            set: { onDimOffset($0) }
                        ),
                        in: -0.25 ... 0.25,
                        step: 0.01
                    )
                    .tint(Theme.ember)
                    .accessibilityLabel("\(display.name) Dim offset")
                    .accessibilityValue(ControlFormat.dimOffset(display.dimOffset))

                    HStack {
                        Text("-25%")
                        Spacer()
                        Text("0%")
                        Spacer()
                        Text("+25%")
                    }
                    .emberReading(10)
                    .monospacedDigit()
                    .foregroundStyle(Theme.ash2)
                }
            }
            .opacity(display.pinnedTrueColor ? 0.45 : 1)
            .disabled(display.pinnedTrueColor)

            HStack(alignment: .center, spacing: 8) {
                Text(display.pinnedTrueColor ? "Pinned to native 6500K." : (hasCustomization ? "Custom display offset active." : "Using shared circadian curve."))
                    .font(Theme.body(11))
                    .foregroundStyle(Theme.ash2)
                Spacer()
                Button("Reset", action: onReset)
                    .buttonStyle(MiniPillStyle())
                    .disabled(!hasCustomization)
                    .accessibilityLabel("Reset \(display.name) offsets")
            }
            .padding(.top, 2)
        }
        .emberCard()
    }
}

// MARK: - 2. Room & Sensor Control Pane

struct RoomSyncControlPane: View {
    var roomLux: Double?
    var roomConditionTitle: String?
    var sensorAvailable: Bool
    @Binding var ambientFusionEnabled: Bool
    @Binding var roomSyncEnabled: Bool
    var endpoints: [RoomEndpointCardModel]
    var discoveredHosts: [String]
    var isDiscovering: Bool
    var statusMessage: String
    var onScan: () -> Void
    var onAddHue: (String, String) -> Void
    var onAddWLED: (String, String) -> Void
    var onAddWebhook: (String, String, String) -> Void
    var onToggleEndpoint: (UUID) -> Void
    var onRemoveEndpoint: (UUID) -> Void
    var onTestPulse: () -> Void

    private enum EndpointDraftKind: String, CaseIterable, Hashable {
        case hue = "Hue"
        case wled = "WLED"
        case webhook = "Webhook"
    }

    @State private var draftKind: EndpointDraftKind = .hue
    @State private var draftName = ""
    @State private var draftHost = ""
    @State private var draftToken = ""

    private var luxReadingText: String {
        guard sensorAvailable, let lux = roomLux else {
            return "NO SENSOR DETECTED"
        }
        let rounded = Int(lux.rounded())
        if let condition = roomConditionTitle, !condition.isEmpty {
            return "\(rounded) LUX · \(condition.uppercased())"
        }
        return "\(rounded) LUX"
    }

    private var luxProgress: Double {
        guard sensorAvailable, let lux = roomLux else { return 0 }
        let clamped = max(0, min(1000, lux))
        return log10(clamped + 1) / log10(1001)
    }

    private var canSubmitDraft: Bool {
        !draftHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlPaneHeader(
                    title: "Room & sensor",
                    subtitle: "Read ambient light and carry Ember’s warmth across your room lamps."
                )

                ambientSensorCard
                roomSyncCard
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.ashInk)
    }

    private var ambientSensorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ControlSectionLabel(title: "Ambient light sensor")
                Spacer(minLength: 8)
                Text(luxReadingText)
                    .emberReading(11)
                    .monospacedDigit()
                    .foregroundStyle(sensorAvailable && roomLux != nil ? Theme.ember : Theme.ash2)
            }
            .accessibilityElement(children: .combine)

            VStack(alignment: .leading, spacing: 6) {
                ControlHairlineMeter(progress: luxProgress)
                    .accessibilityLabel("Ambient room brightness")
                    .accessibilityValue(luxReadingText)

                HStack {
                    Text("Dark")
                    Spacer()
                    Text("Dim")
                    Spacer()
                    Text("Indoor")
                    Spacer()
                    Text("Bright")
                }
                .emberReading(10)
                .foregroundStyle(Theme.ash2)
            }

            ControlDivider()

            ToggleRow(
                title: "Ambient light fusion",
                caption: "Adapts warmth in bright rooms and deepens dim in dark rooms.",
                isOn: $ambientFusionEnabled
            )
            .padding(.vertical, -6)
        }
        .emberCard()
    }

    private var roomSyncCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlSectionLabel(title: "Whole-room sync")

            ToggleRow(
                title: "Sync room lights",
                caption: "Pushes Ember’s current color temperature and brightness to paired lamps.",
                isOn: $roomSyncEnabled
            )
            .padding(.vertical, -6)

            HStack(spacing: 8) {
                Text(statusMessage.isEmpty ? "IDLE" : statusMessage)
                    .emberReading(11)
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(isDiscovering ? "Scanning…" : "Scan LAN", action: onScan)
                    .buttonStyle(MiniPillStyle())
                    .disabled(isDiscovering)
                Button("Test sync", action: onTestPulse)
                    .buttonStyle(MiniPillStyle(emphasized: roomSyncEnabled && !endpoints.isEmpty))
                    .disabled(endpoints.isEmpty)
            }

            if !discoveredHosts.isEmpty {
                ControlDivider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Discovered on LAN")
                        .emberReading(10)
                        .foregroundStyle(Theme.ash2)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(discoveredHosts, id: \.self) { host in
                                Button {
                                    addDiscoveredHost(host)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text(host)
                                            .font(Theme.mono(11))
                                    }
                                }
                                .buttonStyle(MiniPillStyle())
                                .accessibilityLabel("Add discovered host \(host)")
                            }
                        }
                    }
                }
            }

            ControlDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Paired lights")
                    .emberReading(10)
                    .foregroundStyle(Theme.ash2)

                if endpoints.isEmpty {
                    Text("No room lights paired yet.")
                        .font(Theme.body(12))
                        .foregroundStyle(Theme.ash2)
                        .padding(.vertical, 4)
                } else {
                    ForEach(Array(endpoints.enumerated()), id: \.element.id) { index, endpoint in
                        if index > 0 {
                            ControlDivider()
                        }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(endpoint.name)
                                    .font(Theme.body(13))
                                    .foregroundStyle(Theme.ashInk)
                                Text(endpoint.host)
                                    .font(Theme.mono(11))
                                    .foregroundStyle(Theme.ash2)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            ControlBadge(text: endpoint.kindTitle)
                            EmberSwitch(
                                isOn: Binding(
                                    get: { endpoint.enabled },
                                    set: { _ in onToggleEndpoint(endpoint.id) }
                                ),
                                label: "Enable \(endpoint.name)"
                            )
                            Button {
                                onRemoveEndpoint(endpoint.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(IconButtonStyle())
                            .accessibilityLabel("Remove \(endpoint.name)")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            ControlDivider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Add light")
                    .emberReading(10)
                    .foregroundStyle(Theme.ash2)

                SegmentedPills(
                    options: EndpointDraftKind.allCases,
                    label: \.rawValue,
                    selection: $draftKind
                )

                HStack(spacing: 8) {
                    ControlTextField(
                        placeholder: "Name (optional)",
                        text: $draftName,
                        accessibilityLabel: "Light name"
                    )
                    .frame(maxWidth: 160)

                    ControlTextField(
                        placeholder: draftKind == .webhook ? "https://host/hook" : "Bridge or host IP",
                        text: $draftHost,
                        monospaced: true,
                        accessibilityLabel: draftKind == .webhook ? "Webhook URL" : "Host address"
                    )
                }

                if draftKind == .webhook {
                    ControlTextField(
                        placeholder: "Bearer token (optional)",
                        text: $draftToken,
                        monospaced: true,
                        accessibilityLabel: "Webhook token"
                    )
                }

                HStack {
                    Text(composerHint)
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.ash2)
                    Spacer()
                    Button("Add \(draftKind.rawValue)") {
                        submitDraft()
                    }
                    .buttonStyle(MiniPillStyle(emphasized: canSubmitDraft))
                    .disabled(!canSubmitDraft)
                }
            }
        }
        .emberCard()
    }

    private var composerHint: String {
        switch draftKind {
        case .hue:
            return "Press the Hue Bridge link button when pairing."
        case .wled:
            return "Uses WLED’s local JSON API over LAN."
        case .webhook:
            return "POSTs JSON kelvin and dim updates on each change."
        }
    }

    private func addDiscoveredHost(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.localizedCaseInsensitiveContains("wled") {
            onAddWLED("WLED (\(trimmed))", trimmed)
        } else {
            onAddHue("Hue (\(trimmed))", trimmed)
        }
    }

    private func submitDraft() {
        let host = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        let rawName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? "\(draftKind.rawValue) \(host)" : rawName

        switch draftKind {
        case .hue:
            onAddHue(name, host)
        case .wled:
            onAddWLED(name, host)
        case .webhook:
            onAddWebhook(name, host, draftToken.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        draftName = ""
        draftHost = ""
        draftToken = ""
    }
}

// MARK: - 3. Rhythm & Travel Control Pane

struct RhythmControlPane<WeekdayContent: View>: View {
    @ViewBuilder var weekdayContent: () -> WeekdayContent
    @Binding var weekendEnabled: Bool
    @Binding var weekendWake: ClockTime
    @Binding var weekendBed: ClockTime
    @Binding var windDownCueEnabled: Bool
    var detectedTimezoneJumpHours: Double?
    var activeTravelSummary: TravelCardModel?
    var onStartTravel: (String, Double) -> Void
    var onClearTravel: () -> Void

    @State private var destinationDraft = ""
    @State private var offsetHoursDraft: Double = 3

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlPaneHeader(
                    title: "Rhythm & travel",
                    subtitle: "Weekday and weekend sleep windows, wind-down cues, and jet lag shifting."
                )

                weekdayContent()

                weekendScheduleCard
                windDownCard
                travelCard
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.ashInk)
    }

    private var weekendScheduleCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlSectionLabel(title: "Weekend schedule")

            ToggleRow(
                title: "Use separate weekend hours",
                caption: "Shift wake and bedtime automatically on Saturday and Sunday.",
                isOn: $weekendEnabled
            )
            .padding(.vertical, -6)

            if weekendEnabled {
                ControlDivider()
                HStack(spacing: 12) {
                    ClockField(title: "Weekend wake", symbol: "sunrise", time: $weekendWake)
                    Rectangle().fill(Theme.steel).frame(width: 1, height: 44)
                    ClockField(title: "Weekend bedtime", symbol: "moon", time: $weekendBed)
                }
            }
        }
        .emberCard()
    }

    private var windDownCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ControlSectionLabel(title: "Wind-down ritual")

            ToggleRow(
                title: "Bedtime candle-breath cue",
                caption: "A gentle, slow brightness breath before bedtime to signal sleep.",
                isOn: $windDownCueEnabled
            )
            .padding(.vertical, -6)
        }
        .emberCard()
    }

    private var travelCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlSectionLabel(title: "Travel & jet lag")

            if let jump = detectedTimezoneJumpHours, abs(jump) >= 1, activeTravelSummary == nil {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("TIMEZONE SHIFT DETECTED · \(ControlFormat.offsetHours(jump))")
                            .emberReading(11)
                            .monospacedDigit()
                            .foregroundStyle(Theme.ember)
                        Text("Start a gradual phase shift so your light adapts without shock.")
                            .font(Theme.body(12))
                            .foregroundStyle(Theme.ash2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Adapt") {
                        onStartTravel("New timezone", jump)
                    }
                    .buttonStyle(MiniPillStyle(emphasized: true))
                }
                .padding(12)
                .background(Theme.coal)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Theme.ember.opacity(0.65), lineWidth: Theme.hairline)
                )
            }

            if let summary = activeTravelSummary {
                activeTravelView(summary)
            } else {
                travelComposerView
            }
        }
        .emberCard()
    }

    private func activeTravelView(_ summary: TravelCardModel) -> some View {
        let total = max(1, summary.totalDays)
        let progress = min(1, max(0, Double(summary.dayIndex) / Double(total)))
        let progressHeadline = "DAY \(summary.dayIndex) OF \(total) · SHIFTING \(ControlFormat.shiftMinutes(summary.todayShiftMinutes)) TODAY"

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(summary.destination.isEmpty ? "Phase shift active" : summary.destination)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.ashInk)
                Spacer()
                ControlBadge(text: ControlFormat.offsetHours(summary.offsetHours), emphasized: true)
            }

            Text(progressHeadline)
                .emberReading(11)
                .monospacedDigit()
                .foregroundStyle(Theme.ember)

            ControlHairlineMeter(progress: progress)
                .accessibilityLabel("Jet lag phase shift progress")
                .accessibilityValue(progressHeadline)

            HStack {
                Text("Curve shifts incrementally each day toward destination time.")
                    .font(Theme.body(11))
                    .foregroundStyle(Theme.ash2)
                Spacer(minLength: 8)
                Button("Clear", action: onClearTravel)
                    .buttonStyle(MiniPillStyle())
            }
        }
    }

    private var travelComposerView: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlTextField(
                placeholder: "Destination (e.g. Tokyo, London)",
                text: $destinationDraft,
                accessibilityLabel: "Travel destination"
            )

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Timezone offset")
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.ashInk)
                    Text("Hours ahead (+) or behind (−) home.")
                        .font(Theme.body(11))
                        .foregroundStyle(Theme.ash2)
                }
                Spacer(minLength: 8)
                HStack(spacing: 10) {
                    Button {
                        offsetHoursDraft = max(-12, offsetHoursDraft - 1)
                    } label: {
                        Image(systemName: "minus")
                    }
                    .buttonStyle(RoundGlyphStyle())
                    .disabled(offsetHoursDraft <= -12)
                    .accessibilityLabel("Decrease timezone offset")

                    Text(ControlFormat.offsetHours(offsetHoursDraft))
                        .emberReading(12)
                        .monospacedDigit()
                        .foregroundStyle(offsetHoursDraft == 0 ? Theme.ash2 : Theme.ashInk)
                        .frame(minWidth: 44, alignment: .center)

                    Button {
                        offsetHoursDraft = min(12, offsetHoursDraft + 1)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(RoundGlyphStyle())
                    .disabled(offsetHoursDraft >= 12)
                    .accessibilityLabel("Increase timezone offset")
                }
            }

            HStack {
                Text("Shifts your schedule gradually across travel days.")
                    .font(Theme.body(11))
                    .foregroundStyle(Theme.ash2)
                Spacer(minLength: 8)
                Button("Start phase shift") {
                    let destination = destinationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    onStartTravel(destination.isEmpty ? "Trip" : destination, offsetHoursDraft)
                    destinationDraft = ""
                }
                .buttonStyle(MiniPillStyle(emphasized: offsetHoursDraft != 0))
                .disabled(offsetHoursDraft == 0)
            }
        }
    }
}

// MARK: - 4. Intelligence Control Pane

struct IntelligenceControlPane: View {
    @Binding var cameraSafeEnabled: Bool
    var isCameraActive: Bool
    @Binding var cinemaModeEnabled: Bool
    var activeCinemaApp: String?
    @Binding var syncMacAppearance: Bool
    @Binding var hotkeysEnabled: Bool
    var hotkeyItems: [(title: String, shortcut: String)]
    var cliStatusMessage: String?
    var onInstallCLI: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlPaneHeader(
                    title: "Intelligence",
                    subtitle: "Context-aware light, global shortcuts, and command-line control."
                )

                contextCard
                shortcutsCard
                cliCard
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.ashInk)
    }

    private var contextCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ControlSectionLabel(title: "Context")
                .padding(.bottom, 6)

            statusToggleRow(
                title: "Camera-safe light",
                caption: "Moderates deep warmth while your camera is active so video stays natural.",
                badge: isCameraActive ? "Camera active" : nil,
                isOn: $cameraSafeEnabled
            )
            ControlDivider()
            statusToggleRow(
                title: "Fullscreen cinema mode",
                caption: "Restores true color automatically during fullscreen video playback.",
                badge: (activeCinemaApp?.isEmpty == false) ? activeCinemaApp : nil,
                isOn: $cinemaModeEnabled
            )
            ControlDivider()
            ToggleRow(
                title: "Sync macOS Dark Mode",
                caption: "Switches macOS appearance to Dark at sunset and Light at sunrise.",
                isOn: $syncMacAppearance
            )
        }
        .emberCard()
    }

    private func statusToggleRow(
        title: String,
        caption: String,
        badge: String?,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(Theme.body(13))
                        .foregroundStyle(Theme.ashInk)
                    if let badge {
                        ControlBadge(text: badge, emphasized: true)
                    }
                }
                Text(caption)
                    .font(Theme.body(12))
                    .foregroundStyle(Theme.ash2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            EmberSwitch(isOn: isOn, label: title)
        }
        .padding(.vertical, 12)
    }

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlSectionLabel(title: "Global shortcuts & darkroom loupe")

            ToggleRow(
                title: "Enable global shortcuts",
                caption: "Control Ember from any app, including hold-to-peek true color.",
                isOn: $hotkeysEnabled
            )
            .padding(.vertical, -6)

            if !hotkeyItems.isEmpty {
                ControlDivider()

                VStack(spacing: 0) {
                    ForEach(Array(hotkeyItems.enumerated()), id: \.offset) { index, item in
                        if index > 0 {
                            Rectangle()
                                .fill(Theme.steel.opacity(0.65))
                                .frame(height: Theme.hairline)
                        }
                        HStack(spacing: 12) {
                            Text(item.title)
                                .font(Theme.body(12))
                                .foregroundStyle(hotkeysEnabled ? Theme.ashInk : Theme.ash2)
                            Spacer(minLength: 8)
                            Text(item.shortcut)
                                .font(Theme.mono(11))
                                .foregroundStyle(hotkeysEnabled ? Theme.ember : Theme.ash2)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Theme.coal)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(Theme.steel, lineWidth: Theme.hairline)
                                )
                        }
                        .padding(.vertical, 7)
                        .accessibilityElement(children: .combine)
                    }
                }
            }

            Text("Menu bar icon: scroll to nudge warmth, or Option-click to pause for an hour.")
                .font(Theme.body(11))
                .foregroundStyle(Theme.ash2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .emberCard()
    }

    private var cliCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ControlSectionLabel(title: "Command line")

            Text("Control Ember from Terminal, Raycast, or shell scripts with the `ember` CLI.")
                .font(Theme.body(12))
                .foregroundStyle(Theme.ash2)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                cliExampleRow(command: "ember status", detail: "Current phase, kelvin, and dim")
                Rectangle().fill(Theme.steel.opacity(0.6)).frame(height: Theme.hairline)
                cliExampleRow(command: "ember pause 1h", detail: "Pause true color for one hour")
                Rectangle().fill(Theme.steel.opacity(0.6)).frame(height: Theme.hairline)
                cliExampleRow(command: "ember darkroom", detail: "Toggle pure red darkroom mode")
            }
            .padding(12)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Theme.steel, lineWidth: Theme.hairline)
            )

            HStack(alignment: .center, spacing: 10) {
                if let status = cliStatusMessage, !status.isEmpty {
                    Text(status)
                        .emberReading(10)
                        .foregroundStyle(Theme.ash2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Install CLI…", action: onInstallCLI)
                    .buttonStyle(MiniPillStyle(emphasized: true))
            }
        }
        .emberCard()
    }

    private func cliExampleRow(command: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Text(command)
                .font(Theme.mono(11))
                .foregroundStyle(Theme.ashInk)
            Spacer(minLength: 8)
            Text(detail)
                .font(Theme.body(11))
                .foregroundStyle(Theme.ash2)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Shared Coal Control Room Primitives

private struct ControlPaneHeader: View {
    var title: String
    var subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .emberLabel(28)
                .foregroundStyle(Theme.ashInk)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(Theme.body(13))
                .foregroundStyle(Theme.ash2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ControlSectionLabel: View {
    var title: String

    var body: some View {
        Text(title)
            .emberLabel(12)
            .foregroundStyle(Theme.ash2)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct ControlDivider: View {
    var body: some View {
        Rectangle()
            .fill(Theme.steel)
            .frame(height: Theme.hairline)
    }
}

private struct ControlBadge: View {
    var text: String
    var emphasized = false

    var body: some View {
        Text(text)
            .emberReading(10)
            .monospacedDigit()
            .foregroundStyle(emphasized ? Theme.ember : Theme.ash2)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(emphasized ? Theme.ember.opacity(0.12) : Theme.coal)
            )
            .overlay(
                Capsule()
                    .stroke(emphasized ? Theme.ember : Theme.steel, lineWidth: Theme.hairline)
            )
    }
}

private struct ControlHairlineMeter: View {
    var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = min(1, max(0, progress))
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.coal)
                Capsule()
                    .fill(Theme.ember)
                    .frame(width: max(clamped > 0 ? 4 : 0, proxy.size.width * clamped))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: clamped)
            }
            .overlay(
                Capsule()
                    .stroke(Theme.steel, lineWidth: Theme.hairline)
            )
        }
        .frame(height: 5)
    }
}

private struct ControlTextField: View {
    var placeholder: String
    @Binding var text: String
    var monospaced = false
    var accessibilityLabel: String
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(
            "",
            text: $text,
            prompt: Text(placeholder).foregroundStyle(Theme.ash2.opacity(0.75))
        )
        .textFieldStyle(.plain)
        .font(monospaced ? Theme.mono(12) : Theme.body(13))
        .foregroundStyle(Theme.ashInk)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.coal)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isFocused ? Theme.ember : Theme.steel, lineWidth: Theme.hairline)
        )
        .focused($isFocused)
        .accessibilityLabel(accessibilityLabel)
    }
}

private enum ControlFormat {
    static func kelvinOffset(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        if rounded == 0 {
            return "0 K"
        }
        return rounded > 0 ? "+\(rounded) K" : "\(rounded) K"
    }

    static func dimOffset(_ value: Double) -> String {
        let percent = Int((value * 100).rounded())
        if percent == 0 {
            return "0%"
        }
        return percent > 0 ? "+\(percent)%" : "\(percent)%"
    }

    static func offsetHours(_ hours: Double) -> String {
        let rounded = (hours * 2).rounded() / 2
        let isWhole = abs(rounded.rounded() - rounded) < 0.01
        let magnitude = isWhole ? "\(Int(abs(rounded).rounded()))h" : String(format: "%.1fh", abs(rounded))
        if abs(rounded) < 0.01 {
            return "0h"
        }
        return rounded > 0 ? "+\(magnitude)" : "−\(magnitude)"
    }

    static func shiftMinutes(_ minutes: Int) -> String {
        if minutes == 0 {
            return "0 MIN"
        }
        return minutes > 0 ? "+\(minutes) MIN" : "\(minutes) MIN"
    }
}
