import SwiftUI

// What the control room is built from.
//
// Ember reads at 4.69:1 on Coal and at 4.27:1 on a raised card, under the 4.5:1 text needs. So text on a card is Ash, and
// Ember text only goes into something recessed: a well, a tag or a pill.

private let pill = Capsule(style: .circular)

// MARK: - Layout

/// One scrolling column of cards.
struct ControlPane<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }
}

/// The name of a section, at the top of its card.
struct ControlHeader: View {
    private let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.ashInk)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A raised group of settings under one header.
struct CoalCard<Accessory: View, Content: View>: View {
    private let title: String
    private let content: Content
    private let accessory: Accessory

    init(_ title: String, @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.content = content()
        self.accessory = accessory()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ControlHeader(title)
                Spacer(minLength: 0)
                accessory
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.coalRaised, in: shape)
        .overlay(shape.strokeBorder(Theme.steel, lineWidth: Theme.hairline))
    }
}

extension CoalCard where Accessory == EmptyView {
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.init(title, content: content, accessory: { EmptyView() })
    }
}

/// Coal sunk into a card, with a 1 px Steel edge.
struct CoalWell: ViewModifier {
    var padding: CGFloat = 12
    var edge = Theme.steel

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.coal, in: shape)
            .overlay(shape.strokeBorder(edge, lineWidth: Theme.hairline))
    }
}

extension View {
    func coalWell(padding: CGFloat = 12, edge: Color = Theme.steel) -> some View {
        modifier(CoalWell(padding: padding, edge: edge))
    }
}

struct ControlRule: View {
    var body: some View {
        Rectangle()
            .fill(Theme.steel)
            .frame(height: Theme.hairline)
            .accessibilityHidden(true)
    }
}

// MARK: - Text

/// A quiet line under a control or a title.
struct ControlNote: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.ash2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Something that went wrong and what to do about it.
struct ControlProblem: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.ember)
                .accessibilityLabel("Problem")
            Text(text)
                .foregroundStyle(Theme.ashInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .combine)
    }
}

/// What something is doing right now. Not for facts that never change.
struct ControlTag: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Theme.ember)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Theme.coal, in: pill)
            .overlay(pill.strokeBorder(Theme.ember, lineWidth: Theme.hairline))
    }
}

/// One value in a well. Without one it shows a dash, and VoiceOver reads `missing`.
struct ControlReading: View {
    var label: String
    var value: String?
    var missing = "No reading yet"

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Theme.ash2)
            Text(value ?? "—")
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .foregroundStyle(value == nil ? Theme.ash2 : Theme.ashInk)
                .accessibilityLabel(value ?? missing)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Controls

/// Draws its label as it is. `.plain` fades a disabled one under 4.5:1.
struct ControlBareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// A setting with a switch. The whole row takes the click.
struct ControlToggle: View {
    private let title: String
    private let caption: String?
    private let status: String?
    @Binding private var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled

    /// `status` is for what the setting is doing at the moment, such as "Camera on".
    init(_ title: String, caption: String? = nil, status: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.caption = caption
        self.status = status
        _isOn = isOn
    }

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 13))
                            .foregroundStyle(isEnabled ? Theme.ashInk : Theme.ash2)
                        if let status {
                            ControlTag(status)
                        }
                    }
                    if let caption {
                        ControlNote(caption)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                ControlSwitch(isOn: isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlBareStyle())
        .accessibilityRepresentation {
            // With a visible label it becomes an element of its own, and the switch is left without a name.
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .accessibilityHint([status, caption].compactMap { $0 }.joined(separator: ". "))
        }
    }
}

/// The switch from the website. Off, its edge is Ash: the website's fill alone is 2.2:1 on a card.
struct ControlSwitch: View {
    var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        pill
            .fill(isOn ? Theme.ember : Theme.coal)
            .overlay(pill.strokeBorder(isOn ? Theme.ember : Theme.ash2.opacity(0.7), lineWidth: Theme.hairline))
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Theme.ashInk)
                    .padding(3)
            }
            .frame(width: 32, height: 18)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
    }
}

/// A slider with its value next to its name. With a `neutral` value the fill grows from there, so an offset of 0 looks like
/// nothing.
struct ControlSlider: View {
    var title: String
    /// For VoiceOver, where a pane has several sliders with the same title.
    var spokenTitle: String?
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double
    var neutral: Double?
    var reading: String
    var ends: (low: String, high: String)
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(isEnabled ? Theme.ashInk : Theme.ash2)
                Spacer(minLength: 8)
                Text(reading)
                    .font(Theme.mono(12))
                    .foregroundStyle(isEnabled && value != neutral ? Theme.ashInk : Theme.ash2)
            }
            .accessibilityHidden(true)
            slider
                .labelsHidden()
                .controlSize(.small)
                .tint(Theme.ember)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    move(by: press.key == .rightArrow || press.key == .upArrow ? step : -step)
                    return .handled
                }
                .accessibilityValue(reading)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: move(by: step)
                    case .decrement: move(by: -step)
                    @unknown default: break
                    }
                }
            HStack {
                Text(ends.low)
                Spacer()
                Text(ends.high)
            }
            .font(.system(size: 10))
            .foregroundStyle(Theme.ash2)
            .accessibilityHidden(true)
        }
    }

    /// Left alone, a slider jumps 5% of its range per arrow key. A step would do, but it draws a tick for every stop, so the newer
    /// slider goes without and `body` takes the keys. Before macOS 26 it is an `NSSlider`, which keeps them for itself.
    @ViewBuilder private var slider: some View {
        if #available(macOS 26.0, *) {
            Slider(value: stepped, in: range, neutralValue: neutral) { Text(spokenTitle ?? title) }
        } else {
            Slider(value: stepped, in: range, step: step) { Text(spokenTitle ?? title) }
        }
    }

    private var stepped: Binding<Double> {
        Binding(get: { value }, set: { value = snapped($0) })
    }

    private func move(by change: Double) {
        value = snapped(value + change)
    }

    private func snapped(_ value: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, (value / step).rounded() * step))
    }
}

/// One choice out of a few. The chosen one is sunk in, with an Ember edge.
struct ControlSegments<Option: Hashable>: View {
    var name: String
    var options: [Option]
    @Binding var selection: Option
    var label: (Option) -> String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isSelected && isEnabled ? Theme.ashInk : Theme.ash2)
                        .lineLimit(1)
                        // macOS tells identical displays apart by a number at the end.
                        .truncationMode(.middle)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(isSelected ? Theme.coal : .clear, in: pill)
                        .overlay(pill.strokeBorder(isSelected ? Theme.ember : Theme.pillBorder, lineWidth: Theme.hairline))
                        .contentShape(pill)
                }
                .buttonStyle(ControlBareStyle())
            }
        }
        .accessibilityRepresentation {
            // A visible label takes a column of its own and moves every choice off the one it stands for.
            Picker(name, selection: $selection) {
                ForEach(options, id: \.self) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }
}

/// The website's mini button on a Coal ground of its own, so an Ember label holds 4.69:1 on a card as well.
struct ControlPillStyle: ButtonStyle {
    /// The one next step of its card.
    var isPrimary = false

    func makeBody(configuration: Configuration) -> some View {
        ControlPill(isPrimary: isPrimary, isPressed: configuration.isPressed, label: configuration.label)
    }
}

private struct ControlPill<Label: View>: View {
    var isPrimary: Bool
    var isPressed: Bool
    var label: Label
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    private var isAccented: Bool {
        isPrimary && isEnabled
    }

    var body: some View {
        label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isAccented ? Theme.ember : Theme.ashInk)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(minHeight: 26)
            .background(Theme.coal, in: pill)
            // An Ember label has no contrast to spare, so a press fades its edge instead.
            .overlay(pill.strokeBorder(edge.opacity(isPressed && isAccented ? 0.5 : 1), lineWidth: Theme.hairline))
            .contentShape(pill)
            .opacity(isEnabled ? (isPressed && !isAccented ? 0.75 : 1) : 0.55)
            .onHover { isHovered = $0 }
    }

    private var edge: Color {
        if isAccented {
            return Theme.ember
        }
        return isHovered && isEnabled ? Theme.ash2 : Theme.pillBorder
    }
}

/// A text field with its name above it.
struct ControlField: View {
    var label: String
    @Binding var text: String
    var prompt: String
    var isCode = false
    var isSecret = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Theme.ash2)
                .accessibilityHidden(true)
            field
                .textFieldStyle(.plain)
                .font(isCode ? Theme.mono(12) : .system(size: 13))
                .foregroundStyle(Theme.ashInk)
                .autocorrectionDisabled()
                .focused($isFocused)
                .accessibilityLabel(label)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Theme.coal, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isFocused ? Theme.ember : Theme.ash2.opacity(0.7), lineWidth: isFocused ? 2 : Theme.hairline
                        )
                )
        }
    }

    @ViewBuilder private var field: some View {
        let prompt = Text(prompt).foregroundStyle(Theme.ash2.opacity(0.75))
        if isSecret {
            SecureField(label, text: $text, prompt: prompt)
        } else {
            TextField(label, text: $text, prompt: prompt)
        }
    }
}

/// How far along something is, 0 to 1.
struct ControlMeter: View {
    var progress: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let filled = min(1, max(0, progress.isFinite ? progress : 0))
        GeometryReader { proxy in
            pill
                .fill(Theme.ember)
                .frame(width: filled > 0 ? max(4, proxy.size.width * filled) : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: filled)
        }
        .frame(height: 4)
        .background(Theme.steel, in: pill)
    }
}

// MARK: - Numbers

enum ControlFormat {
    static func kelvin(_ value: Double) -> String {
        "\(Int(value.rounded()).formatted()) K"
    }

    /// The color of a display's light, to 10 K: the schedule moves it every few seconds, and a ticking last digit says nothing.
    static func light(_ target: DisplayEngine.Target) -> String {
        target.darkroomMix >= 0.5 ? "Pure red" : kelvin((target.kelvin / 10).rounded() * 10)
    }

    /// "4,200 K and 86%".
    static func look(_ target: DisplayEngine.Target) -> String {
        "\(light(target)) and \(percent(target.dim))"
    }

    /// 0 to 1.
    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    static func kelvinOffset(_ value: Double) -> String {
        "\(signed(Int(value.rounded()))) K"
    }

    static func percentOffset(_ value: Double) -> String {
        "\(signed(Int((value * 100).rounded())))%"
    }

    /// To the half hour: "+5.5 h".
    static func hourOffset(_ value: Double) -> String {
        let halves = Int((value * 2).rounded())
        return halves.isMultiple(of: 2) ? "\(signed(halves / 2)) h" : "\(halves < 0 ? "−" : "+")\(abs(halves) / 2).5 h"
    }

    /// "9:30 AM to 12:30 PM" on the Mac's own clock, to 5 minutes. For estimates.
    static func times(_ interval: DateInterval, calendar: Calendar = .current) -> String {
        [interval.start, interval.end]
            .map { ClockTime.from(fractionalMinutes: (Schedule.minutes(in: $0, calendar: calendar) / 5).rounded() * 5).label }
            .joined(separator: " to ")
    }

    /// What the user's own nudges do to the light of `state`: "400 K warmer, 5% dimmer". Nil when they change nothing, such as
    /// "cooler" by day, when the screen is already at 6500 K.
    static func nudge(kelvin: Double, dim: Double, on state: LightState) -> String? {
        var parts: [String] = []
        if kelvin != 0 {
            let change = Int((min(Schedule.dayKelvin, max(1200, state.kelvin + kelvin)) - state.kelvin).rounded())
            if change != 0, (change < 0) == (kelvin < 0) {
                parts.append("\(abs(change)) K \(change < 0 ? "warmer" : "cooler")")
            }
        }
        if dim != 0 {
            let change = Int(((min(1, max(0.2, state.dim + dim)) - state.dim) * 100).rounded())
            if change != 0, (change < 0) == (dim < 0) {
                parts.append("\(abs(change))% \(change < 0 ? "dimmer" : "brighter")")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private static func signed(_ value: Int) -> String {
        value == 0 ? "0" : "\(value < 0 ? "−" : "+")\(abs(value))"
    }
}
