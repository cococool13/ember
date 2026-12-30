import SwiftUI

/// The shade and the light under it.
struct Shade: View {
    private static let hem: CGFloat = 5
    private static let sides = Gradient(stops: (0 ... 12).map { step in
        let across = Double(step) / 12
        return .init(color: .black.opacity(0.12 * pow(2 * across - 1, 2)), location: across)
    })

    var source: LightField.Source
    var warmth: Double
    /// How far down the edge hangs.
    var drop: CGFloat
    /// How plainly the edge asks to be taken hold of.
    var grip = 0.0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let look = Look.of(scheme), dark = scheme == .dark
        VStack(spacing: 0) {
            cloth(look, dark: dark).frame(height: drop)
            Rectangle()
                .fill(LinearGradient(gradient: LightField.gradient(source, warmth: warmth, dark: dark), startPoint: .top, endPoint: .bottom))
                .overlay { Grain.tile.resizable(resizingMode: .tile).blendMode(.overlay).opacity(0.05) }
                // A lamp is brightest in the middle.
                .overlay { LinearGradient(gradient: Self.sides, startPoint: .leading, endPoint: .trailing) }
        }
        .accessibilityHidden(true)
    }

    private func cloth(_ look: Look, dark: Bool) -> some View {
        look.cloth
            // What comes through, just above the edge.
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, LightField.color(source, warmth: warmth, down: 0.6, dark: dark).opacity(source == .none ? 0 : 0.13)],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 64)
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(dark ? Color.white.opacity(0.045) : Color.black.opacity(0.05)).frame(height: Self.hem)
                    .overlay(alignment: .top) { Rectangle().fill(.black.opacity(dark ? 0.35 : 0.08)).frame(height: 0.5) }
                    // The edge itself catches the light.
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(LightField.color(source, warmth: warmth, down: 0.8, dark: dark))
                            .opacity(source == .none ? 0 : 0.6).frame(height: 0.5)
                    }
                    .overlay { Capsule().fill(look.ink.opacity(grip)).frame(width: 26, height: 1.5) }
            }
            .overlay(alignment: .top) { Rectangle().fill(.black.opacity(dark ? 0.5 : 0.1)).frame(height: 0.5) }
            .clipped()
    }
}

/// The one button of a screen.
struct MainButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        let look = Look.of(scheme)
        configuration.label.font(.system(size: 13, weight: .medium)).foregroundStyle(look.ground)
            .padding(.horizontal, 16).frame(height: 30)
            .background(look.ink, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .padding(7).contentShape(Rectangle())
    }
}
