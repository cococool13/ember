import AppKit
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    var inMainWindow = false
    /// Renders pin the clock here; the app leaves it nil.
    var clockOverride: Date?

    /// The main window is Coal whatever the system appearance.
    private var colors: PanelColors {
        inMainWindow || colorScheme == .dark ? .dark : .light
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ClockedLight { date in
                light(at: date)
            }
            .padding(.top, 12)
            StrengthChoices(selection: $model.strength, colors: colors)
                .disabled(model.needsOnboarding || model.licenseLocked)
                .padding(.top, 10)
            actions
                .padding(.top, 8)
            if !inMainWindow {
                Spacer(minLength: 0)
                Rectangle().fill(colors.line).frame(height: Theme.hairline).padding(.bottom, 8)
                footer
            }
        }
        .foregroundStyle(colors.ink)
        .padding(.horizontal, inMainWindow ? 0 : 16)
        .padding(.vertical, inMainWindow ? 0 : 12)
        .frame(maxWidth: inMainWindow ? 364 : Theme.panelWidth)
        .frame(width: inMainWindow ? nil : Theme.panelWidth, height: inMainWindow ? nil : Theme.panelHeight)
        // Solid: with a bright desktop showing through, Ember text on Coal would drop under 4.5:1.
        .background(inMainWindow ? .clear : colors.ground)
        .clipShape(.rect(cornerRadius: inMainWindow ? 0 : Theme.panelRadius))
        .overlay {
            if !inMainWindow {
                RoundedRectangle(cornerRadius: Theme.panelRadius).strokeBorder(colors.line, lineWidth: Theme.hairline)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            EmberMark(lit: model.isActive).frame(width: 20, height: 20)
            Text("Ember").font(.system(size: 14, weight: .bold)).tracking(-0.2)
            Spacer()
            PanelMasterSwitch(
                isOn: $model.enabled,
                colors: colors,
                isDark: inMainWindow || colorScheme == .dark
            )
            .disabled(model.needsOnboarding || model.licenseLocked)
        }
        .frame(minHeight: 24)
    }

    private func light(at date: Date?) -> some View {
        let nowMinute = Schedule.minutes(in: clockOverride ?? date ?? Date(), calendar: .current)
        // The clock moves the knob and the time; the rest is what the display shows now.
        let current = model.state
        let shown = model.preview ?? current
        let minute = model.preview.map { preview in
            model.previewMinute ?? Double(preview.plan.wake.minutes) + preview.dayProgress * preview.plan.awakeMinutes
        } ?? nowMinute
        let cue = PanelCue(model, inMainWindow: inMainWindow)
        return VStack(spacing: 8) {
            ZStack {
                DayDial(
                    plan: current.plan, strength: model.strength, minute: minute, phase: shown.phase,
                    active: model.isActive, lockReason: cue.lockReason, previewing: model.preview != nil,
                    diameter: inMainWindow ? 204 : 170,
                    onScrub: { scrub(to: $0) }, onEnd: { model.endScrub() }
                )
                // A sibling, so VoiceOver reads it apart from the dial's slider.
                readout(cue, minute: minute)
                    .allowsHitTesting(false)
            }
            HStack(spacing: 6) {
                Text(cue.detail)
                    .foregroundStyle(colors.quiet)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if model.preview != nil {
                    inlineButton("Return to now") { model.endScrub() }
                } else if cue.isNudged {
                    inlineButton("Reset") { model.resetManualOverride() }
                        .accessibilityLabel("Reset fine-tuning")
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, minHeight: 16)
        }
    }

    private func inlineButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).underline().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private func scrub(to minute: Double) {
        model.scrub(to: DialGeometry.progress(minute: minute, plan: model.state.plan), minute: minute)
    }

    private func readout(_ cue: PanelCue, minute: Double) -> some View {
        VStack(spacing: 2) {
            Text(ClockTime.from(fractionalMinutes: minute).label)
                .font(.system(size: 26, weight: .semibold))
                .tracking(-0.8)
                .monospacedDigit()
            Text(cue.headline.uppercased())
                .font(.system(size: 11, weight: .heavy))
                .tracking(0.6)
                .foregroundStyle(cue.isWarm ? colors.accent : colors.ink)
                .accessibilityLabel(cue.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 2)
            if model.isActive {
                Text(cue.light)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(colors.quiet)
                    .accessibilityLabel(cue.light.replacingOccurrences(of: " K", with: " kelvin"))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.92)
        .frame(maxWidth: 120)
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        Group {
            if model.needsOnboarding {
                Button { model.showSetup?() } label: { wide("Finish setup") }
                    .buttonStyle(PanelButtonStyle(colors: colors, isPrimary: true))
            } else if model.licenseLocked {
                Button { model.showLicense?() } label: { wide("Activate…") }
                    .buttonStyle(PanelButtonStyle(colors: colors, isPrimary: true))
            } else if !model.enabled {
                Button { model.enabled = true } label: { wide("Turn on") }
                    .buttonStyle(PanelButtonStyle(colors: colors, isPrimary: true))
            } else if model.nightUntil != nil, !model.isPaused {
                Button { model.endNightNow() } label: { wide("End night light") }
            } else if model.isTimedPause {
                Button { model.resume() } label: { wide("Resume") }
                    .buttonStyle(PanelButtonStyle(colors: colors, isPrimary: true))
                    .keyboardShortcut("p", modifiers: .command)
            } else {
                HStack(spacing: 8) {
                    Button { model.pause(hours: 1) } label: { wide("Pause for 1 hour") }
                        .keyboardShortcut("p", modifiers: .command)
                    Button { model.pauseUntilMorning() } label: { wide("Until morning") }
                }
            }
        }
        .buttonStyle(PanelButtonStyle(colors: colors))
    }

    private func wide(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .frame(maxWidth: .infinity, minHeight: 28)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Open Ember") { model.showMainWindow?() }
                .buttonStyle(.plain)
                .keyboardShortcut("o", modifiers: .command)
            Spacer()
            Button("Settings", systemImage: "gearshape") { model.showPreferences?() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .help("Settings")
                .keyboardShortcut(",", modifiers: .command)
            Menu {
                if model.nightUntil == nil {
                    Button("Start Night Light Now") { model.nightNow() }
                        .disabled(!model.isActive)
                } else {
                    Button("End Night Light") { model.endNightNow() }
                }
                Button(model.darkroomEnabled ? "Turn Off Darkroom" : "Darkroom Mode (Pure Red)") {
                    model.toggleDarkroom()
                }
                .disabled(!model.isActive)
                if model.manualKelvinOffset != 0 || model.manualDimOffset != 0 {
                    Button("Reset Fine-Tuning") { model.resetManualOverride() }
                }
                Divider()
                Button("Quit Ember") { model.quit() }.keyboardShortcut("q", modifiers: .command)
            } label: {
                Label("More Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(colors.quiet)
        .frame(minHeight: 20)
    }
}

/// The panel's own capsule, in Coal or paper. The system's comes in a cold grey. The one next step is filled with ink.
private struct PanelButtonStyle: ButtonStyle {
    var colors: PanelColors
    var isPrimary = false

    func makeBody(configuration: Configuration) -> some View {
        let pill = Capsule(style: .circular)
        configuration.label
            .foregroundStyle(isPrimary ? colors.ground : colors.ink)
            .background(isPrimary ? colors.ink : colors.chosen, in: pill)
            .contentShape(pill)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Tactile master switch with WCAG 1.4.11 graphical contrast (>= 3.5:1 ON on both Coal and warm paper).
private struct PanelMasterSwitch: View {
    @Binding var isOn: Bool
    var colors: PanelColors
    var isDark: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private let pill = Capsule(style: .circular)

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            let offTrack = isDark ? Theme.coal : colors.quiet
            let offBorder = isDark ? Theme.ash2.opacity(0.75) : colors.quiet
            pill
                .fill(isOn ? Theme.ember : offTrack)
                .overlay(pill.strokeBorder(isOn ? Theme.ember : offBorder, lineWidth: Theme.hairline))
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(Theme.ashInk)
                        .padding(3)
                }
                .frame(width: 32, height: 18)
                .opacity(isEnabled ? 1 : 0.4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
                .frame(minWidth: 32, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlBareStyle())
        .accessibilityRepresentation {
            Toggle("Ember", isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }
}

/// Coal and Ash in the dark, warm paper in the light. Text clears 4.5:1 on both.
struct PanelColors {
    var ground: Color
    var ink: Color
    var quiet: Color
    var line: Color
    var chosen: Color
    var accent: Color

    static let dark = PanelColors(
        ground: Theme.coal, ink: Theme.ashInk, quiet: Theme.ash2, line: Theme.steel, chosen: Theme.graphite, accent: Theme.ember
    )
    /// `quiet` is Coal 2 of the palette. Ember is 3.6:1 on paper, so the accent is ink.
    static let light = PanelColors(
        ground: Color(red: 0.975, green: 0.96, blue: 0.94), ink: Theme.coal, quiet: Color(red: 94 / 255, green: 82 / 255, blue: 73 / 255),
        line: Theme.coal.opacity(0.16), chosen: Theme.coal.opacity(0.09), accent: Theme.coal
    )
}

/// What the panel says about the light: a word in the dial, its color under it and one line below.
@MainActor
struct PanelCue: Equatable {
    var headline: String
    var detail: String
    /// What the main display is asked for, or true color while a color app is in front.
    var light: String
    /// The headline is for a tint, so it gets the accent.
    var isWarm = false
    /// `detail` is about the user's own nudges, which can be reset.
    var isNudged = false
    /// Why the dial can't preview. `AppModel.scrub` does nothing in these cases.
    var lockReason: String?

    /// The main window shows nudges on a card of their own.
    init(_ model: AppModel, inMainWindow: Bool = false) {
        let state = model.preview ?? model.state
        let hasTint = !DisplayEngine.isNeutral(DisplayEngine.Target(state))
        let isLate = state.phase == .evening || state.phase == .night
        let main = model.displayManager.displays.first
        let target = Self.target(model, for: main, scheduled: DisplayEngine.Target(
            state, darkroomMix: model.darkroomEnabled && hasTint ? 1 : 0
        ))
        light = ControlFormat.light(target)
        lockReason = Self.lockReason(model)

        let scheduled = model.darkroomEnabled && hasTint ? "Darkroom" : state.phase.title
        let off = "Original display color"
        if model.needsOnboarding {
            (headline, detail) = ("Set up Ember", off)
        } else if model.licenseLocked {
            (headline, detail) = ("Not activated", off)
        } else if !model.enabled {
            (headline, detail) = ("Off", off)
        } else if model.isTimedPause {
            let until = model.pausedUntil.map { "Resumes at \($0.formatted(date: .omitted, time: .shortened))" }
            (headline, detail) = ("Paused", until ?? off)
        } else if model.peekingTrueColor {
            let key = EmberHotkeyAction.peekTrueColor.shortcutLabel
            (headline, detail) = (model.isLoupeActive ? "Loupe" : "True color", "Release \(key) to return")
        } else if let name = model.colorAppName {
            headline = "True color"
            if isLate, hasTint, !model.veiledDisplayIDs.isEmpty {
                detail = "\(name) only, the rest stays warm"
            } else if isLate, hasTint, model.isActive, model.displayManager.displays.contains(where: {
                !$0.override.pinnedTrueColor && !model.bypassedDisplayIDs.contains($0.id)
            }) {
                detail = "Other displays stay warm"
            } else {
                detail = "While \(name) is in front"
            }
        } else if hasTint, let main, main.override.pinnedTrueColor {
            let pinned = "\(main.name) is pinned to true color"
            (headline, detail) = (scheduled, model.preview == nil ? Self.notice(model) ?? pinned : pinned)
        } else {
            isWarm = isLate && !DisplayEngine.isNeutral(target)
            if model.preview != nil {
                (headline, detail) = (scheduled, "Preview")
            } else if model.darkroomEnabled, target.darkroomMix >= 0.5 {
                isWarm = true
                (headline, detail) = ("Darkroom", Self.notice(model) ?? Self.upcoming(model))
            } else {
                switch model.activeContextOverride {
                case .cameraSafe:
                    (headline, detail) = ("Camera-safe", "While your camera is on")
                case let .cinema(app):
                    (headline, detail) = ("Cinema", "While \(app) fills the screen")
                case let .app(profile):
                    (headline, detail) = (profile.look.isCustom ? "App profile" : profile.title, "While \(profile.appName) is in front")
                case .none:
                    headline = state.phase.title
                    if let notice = Self.notice(model) {
                        detail = notice
                    } else if !inMainWindow, let nudge = ControlFormat.nudge(
                        kelvin: model.manualKelvinOffset, dim: model.manualDimOffset, on: state
                    ) {
                        detail = nudge
                        isNudged = true
                    } else {
                        detail = model.darkroomEnabled
                            ? "Darkroom starts at \(state.plan.eveningStart.label)" : Self.upcoming(model)
                    }
                }
            }
        }
    }

    /// `scheduled` is for when nothing else has a say: before the first plan.
    private static func target(
        _ model: AppModel, for main: ManagedDisplay?, scheduled: DisplayEngine.Target
    ) -> DisplayEngine.Target {
        if model.colorAppName != nil || model.peekingTrueColor {
            return .neutral
        }
        guard let main else { return scheduled }
        if model.preview != nil {
            // As `AppModel.showPreview` does.
            return model.displayManager.effectiveTarget(
                for: main.id, baseTarget: scheduled, colorBypassDisplayIDs: [], perDisplayBypass: false, colorAppActive: false
            )
        }
        return model.lastDisplayPlans[main.id]?.target ?? scheduled
    }

    private static func lockReason(_ model: AppModel) -> String? {
        if let name = model.colorAppName {
            return "No preview while \(name) is in front"
        }
        if model.peekingTrueColor {
            return "No preview while true color is held"
        }
        if model.needsOnboarding {
            return "Finish setup to preview"
        }
        if model.licenseLocked {
            return "Activate Ember to preview"
        }
        if !model.enabled {
            return "Turn Ember on to preview"
        }
        return model.isActive ? nil : "Resume to preview"
    }

    /// What has no other place in the app.
    private static func notice(_ model: AppModel) -> String? {
        if let until = model.nightUntil {
            return "Night light until \(until.formatted(date: .omitted, time: .shortened))"
        }
        if let remaining = model.windDownMinutesRemaining {
            return "Last \(remaining)m before bed"
        }
        return model.state.plan.tooShort ? "Check your wake and bed times" : nil
    }

    private static func upcoming(_ model: AppModel) -> String {
        let plan = model.state.plan
        let time: ClockTime
        switch model.state.phase {
        case .morning: time = plan.morningEnd
        case .day: time = plan.eveningStart
        case .evening: time = plan.bed
        case .night: time = plan.wake
        }
        return "\(model.state.nextPhase.title) at \(time.label)"
    }
}

private extension OpticalAppProfile.Look {
    var isCustom: Bool {
        if case .custom = self {
            return true
        }
        return false
    }
}

extension EnvironmentValues {
    /// True while the panel or the main window shows the light.
    @Entry var panelClockRunning = false
}

/// Updates the light readout each minute only while the panel is shown. It is
/// the one view that reads `panelClockRunning`, so opening the panel does not
/// re-evaluate the rest of it, and the subtree keeps its identity either way.
private struct ClockedLight<Content: View>: View {
    @Environment(\.panelClockRunning) private var running
    @ViewBuilder var content: (Date?) -> Content

    var body: some View {
        let ticking = running
        TimelineView(MinuteSchedule(paused: !ticking)) { timeline in
            content(ticking ? timeline.date : nil)
        }
    }
}

/// `.everyMinute` that yields nothing while paused, so a hidden panel never
/// wakes and the view keeps its identity when the clock starts or stops.
struct MinuteSchedule: TimelineSchedule {
    var paused: Bool

    func entries(from startDate: Date, mode _: TimelineScheduleMode) -> AnyIterator<Date> {
        if paused {
            var sent = false
            return AnyIterator {
                defer { sent = true }
                return sent ? nil : startDate
            }
        }
        let calendar = Calendar.current
        var next: Date? = startDate
        return AnyIterator {
            defer {
                next = next.flatMap { calendar.nextDate(after: $0, matching: DateComponents(second: 0), matchingPolicy: .nextTime) }
            }
            return next
        }
    }
}

/// Night strength as three choices, each with its moon. VoiceOver gets the
/// native segmented control.
private struct StrengthChoices: View {
    @Binding var selection: NightStrength
    var colors: PanelColors
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 4) {
            ForEach(NightStrength.allCases, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    HStack(spacing: 6) {
                        MoonGlyph(terminator: option.moon).frame(width: 14, height: 14)
                            .opacity(isEnabled ? 1 : 0.4)
                        Text(option.label)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected ? colors.chosen : .clear))
                    // The fill alone is 1.2:1 on the panel.
                    .overlay(
                        RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? colors.quiet : .clear, lineWidth: Theme.hairline)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(ControlBareStyle())
                .foregroundStyle(selected && isEnabled ? colors.ink : colors.quiet)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .accessibilityRepresentation {
            // A visible label takes a column of its own and moves every choice off the one it stands for.
            Picker("Night light", selection: $selection) {
                ForEach(NightStrength.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}

private extension NightStrength {
    /// Gentle keeps the most light; Deep is a sliver.
    var moon: Double {
        switch self {
        case .gentle: return 0.1
        case .standard: return 0.5
        case .deep: return 0.85
        }
    }
}
