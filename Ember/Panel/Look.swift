import SwiftUI

/// The colors of every window: warm neutrals, so the only color is the light.
struct Look: Equatable {
    var ground: Color
    var raised: Color
    /// The shade in the panel.
    var cloth: Color
    var ink: Color
    var quiet: Color
    var accent: Color

    static let light = Look(
        ground: Color(hex: 0xEFEDE9), raised: Color(hex: 0xF9F8F5), cloth: Color(hex: 0xE2DFD9), ink: Color(hex: 0x1C1A17),
        quiet: Color(hex: 0x5C5750), accent: Color(hex: 0x8F5310)
    )
    static let dark = Look(
        ground: Color(hex: 0x171615), raised: Color(hex: 0x211F1D), cloth: Color(hex: 0x1F1D1B), ink: Color(hex: 0xF1EEE9),
        quiet: Color(hex: 0xA8A29A), accent: Color(hex: 0xE39A45)
    )

    static func of(_ scheme: ColorScheme) -> Look { scheme == .dark ? dark : light }

    /// `ground` for a window, whose title bar the views don't reach.
    static let windowGround = NSColor(name: nil) { appearance in
        NSColor((appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light).ground)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

/// The light under the shade, as a wall lit from below would show it. The color is a lamp's at that
/// temperature, and the exposure rolls off like film: bright parts go pale, faint ones deep, and nothing is painted in.
enum LightField {
    enum Source: Equatable {
        case kelvin(Double)
        /// Darkroom.
        case red
        /// The screen isn't Ember's.
        case none
    }

    static let steps = 24

    static func gradient(_ source: Source, warmth: Double, dark: Bool) -> Gradient {
        Gradient(stops: (0 ... steps).map { step in
            let down = Double(step) / Double(steps)
            return .init(color: color(source, warmth: warmth, down: down, dark: dark), location: down)
        })
    }

    /// `down` runs from the shade's edge, 0, to the foot of the panel, 1.
    static func color(_ source: Source, warmth: Double, down: Double, dark: Bool) -> Color {
        let white: (r: Double, g: Double, b: Double)
        switch source {
        case .none:
            let level = dark ? 0.012 + 0.02 * down : 0.62 + 0.22 * down
            return Color(.sRGBLinear, red: level, green: level * 0.98, blue: level * 0.95)
        case .red: white = (1, 0, 0)
        case let .kelvin(kelvin):
            let gains = Temperature.gains(kelvin: kelvin)
            white = (pow(gains.r, 2.2), pow(gains.g, 2.2), pow(gains.b, 2.2))
        }
        let open = 1 - min(1, max(0, warmth))
        let exposure = 2.7 * pow(open, 1.1) + 0.8
        let floor = 0.4 * pow(open, 2) + 0.008
        let fall = exp(-pow((1 - down) / 1.02, 1.35) * 3.2)
        // The edge throws a little shadow.
        let light = exposure * (floor + (1 - floor) * fall) * (1 - 0.35 * exp(-down * 28))
        // Film's layers leak into each other, which is what keeps a bright amber from reading as orange paint.
        let leak = source == .red ? 0 : 0.05 * (white.r + white.g + white.b) / 3
        func film(_ channel: Double) -> Double { 1 - exp(-(channel * 0.95 + leak) * light) }
        return Color(.sRGBLinear, red: film(white.r), green: film(white.g), blue: film(white.b))
    }
}

/// Fine noise over the light. Without it a slow gradient this dark shows bands.
enum Grain {
    static let tile: Image = {
        let side = 128
        var seed: UInt64 = 7
        let pixels = (0 ..< side * side).map { _ -> UInt8 in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: seed >> 40)
        }
        let image = CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: [], provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return Image(decorative: image, scale: 2)
    }()
}
