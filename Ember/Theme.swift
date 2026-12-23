import SwiftUI

/// Coal (docs/design/DIRECTION.md): one ground, one ink, one ember.
/// Ember is the crescent and the one accent per screen; everything else is
/// Coal and Ash.
enum Theme {
    /// Ground. `#1A1512`.
    static let coal = Color(red: 26 / 255, green: 21 / 255, blue: 18 / 255)
    /// Raised surface on Coal.
    static let coalRaised = Color(red: 36 / 255, green: 30 / 255, blue: 26 / 255)
    /// Ink. `#EFE4D6`, 14.6:1 on Coal.
    static let ashInk = Color(red: 239 / 255, green: 228 / 255, blue: 214 / 255)
    /// Secondary text on Coal. `#B3A694`, 7.6:1.
    static let ash2 = Color(red: 179 / 255, green: 166 / 255, blue: 148 / 255)
    /// `#CC6437`, 4.7:1 on Coal.
    static let ember = Color(red: 204 / 255, green: 100 / 255, blue: 55 / 255)

    // Older role names, now on the Coal palette.
    static let void = coal
    static let charcoal = coalRaised
    static let graphite = Color(red: 46 / 255, green: 38 / 255, blue: 33 / 255)
    static let ash = ashInk
    static let smoke = ash2
    /// Hairlines and dividers only. Too dark for text.
    static let steel = Color(red: 62 / 255, green: 52 / 255, blue: 45 / 255)
    static let white = ashInk
    static let pillBorder = Color(red: 94 / 255, green: 82 / 255, blue: 73 / 255)

    static let cardRadius: CGFloat = 12
    static let panelRadius: CGFloat = 14
    static let hairline: CGFloat = 1
    static let panelWidth: CGFloat = 340
    static let panelHeight: CGFloat = 365

    static func display(_ size: CGFloat) -> Font {
        .system(size: size, weight: .medium, design: .default)
    }

    /// Kron's display voice, in the system face: heavy capitals, pulled tight.
    static func poster(_ size: CGFloat) -> Font {
        .system(size: size, weight: .heavy, design: .default)
    }

    static let posterTracking = -0.052

    static func body(_ size: CGFloat = 15) -> Font {
        .system(size: size, weight: .regular)
    }
}

extension View {
    /// Section labels in the system face.
    func emberLabel(_ size: CGFloat = 14) -> some View {
        font(Theme.display(size))
            .textCase(.uppercase)
            .tracking(size >= 14 ? -0.02 * size : -0.01 * size)
    }

    /// Readings in the system face with level digits. Times, kelvin, percentages.
    func emberReading(_ size: CGFloat = 11) -> some View {
        font(.system(size: size, weight: .medium)).monospacedDigit()
    }

    func emberCard(padding: CGFloat = 16) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.charcoal)
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

/// Website mini-button: tight capsule, hairline.
struct MiniPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MiniPillBody(isPressed: configuration.isPressed) {
            configuration.label
        }
    }
}

private struct MiniPillBody<Label: View>: View {
    var isPressed: Bool
    @ViewBuilder var label: () -> Label
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        label()
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.ash)
            .padding(.vertical, 4)
            .padding(.horizontal, 10)
            .frame(minHeight: 26)
            .contentShape(Capsule(style: .circular))
            .background(Capsule(style: .circular).fill(Color.white.opacity(hover && !isPressed ? 0.06 : 0)))
            .overlay(
                Capsule(style: .circular).strokeBorder(
                    Theme.pillBorder.opacity(isPressed ? 0.5 : 1),
                    lineWidth: Theme.hairline
                )
            )
            .opacity(!enabled ? 0.55 : isPressed ? 0.7 : 1)
            .onHover { hover = $0 }
    }
}

/// A real AppKit material, with a solid surface when transparency is reduced.
struct PanelMaterial: View {
    var surface = Theme.void
    var opacity = 0.65
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            surface
        } else {
            VisualEffectSurface()
                .overlay(surface.opacity(opacity))
        }
    }
}

private struct VisualEffectSurface: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context _: Context) {
        view.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
    }
}
