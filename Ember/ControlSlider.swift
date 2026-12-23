import SwiftUI

/// A slider with its value next to its name. With a `neutral` value the fill grows from there, so an offset of 0 looks like
/// nothing.
struct ControlSlider: View {
    var title: String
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
                    .font(.system(size: 12).monospacedDigit())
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
            Slider(value: stepped, in: range, neutralValue: neutral) { Text(title) }
        } else {
            Slider(value: stepped, in: range, step: step) { Text(title) }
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

enum ControlFormat {
    static func kelvin(_ value: Double) -> String {
        "\(Int(value.rounded()).formatted()) K"
    }

    /// The color of a display's light, to 10 K: the schedule moves it every few seconds, and a ticking last digit says nothing.
    static func light(_ target: DisplayEngine.Target) -> String {
        target.darkroomMix >= 0.5 ? "Pure red" : kelvin((target.kelvin / 10).rounded() * 10)
    }

    static func kelvinOffset(_ value: Double) -> String {
        "\(signed(Int(value.rounded()))) K"
    }

    static func percentOffset(_ value: Double) -> String {
        "\(signed(Int((value * 100).rounded())))%"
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

/// Draws its label as it is. `.plain` fades a disabled one under 4.5:1.
struct ControlBareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
