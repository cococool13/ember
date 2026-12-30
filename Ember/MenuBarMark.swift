import AppKit

/// The Ember mark: a disc with its lit side toward the lower right, like the
/// sun going down, cut by an elliptical terminator as on a real sphere.
enum EmberGeometry {
    static let tilt = 28.0 * Double.pi / 180

    /// The lit crescent. `terminator` 0 lights half the disc; near 1 lights a
    /// sliver. `yDown` is true for SwiftUI and flipped views.
    static func crescent(center: CGPoint, radius r: CGFloat, terminator: Double, yDown: Bool) -> CGPath {
        let angle = yDown ? tilt : -tilt
        let (ca, sa) = (CGFloat(cos(angle)), CGFloat(sin(angle)))
        func place(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: center.x + x * ca - y * sa, y: center.y + x * sa + y * ca)
        }
        let steps = 48
        let path = CGMutablePath()
        for i in 0 ... steps {
            let t = -Double.pi / 2 + Double.pi * Double(i) / Double(steps)
            let p = place(r * CGFloat(cos(t)), r * CGFloat(sin(t)))
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let t = -Double.pi / 2 + Double.pi * Double(i) / Double(steps)
            path.addLine(to: place(r * CGFloat(terminator * cos(t)), r * CGFloat(sin(t))))
        }
        path.closeSubpath()
        return path
    }
}

enum MenuBarStyle: String, CaseIterable, Sendable {
    case crescent, sun, level, temperature

    var label: String { rawValue.capitalized }
}

/// What stands in the menu bar. Equal ones look the same, so the button is only touched when something changed.
struct MenuBarMark: Equatable {
    private static let levels = 8.0

    let style: MenuBarStyle
    /// Nil while Ember is off or paused.
    let phase: Phase?
    /// The warmth in eighths, for `.level`.
    let level: Double
    /// Words in place of a picture.
    let title: String

    init(style: MenuBarStyle, phase: Phase?, kelvin: Double = Schedule.dayKelvin) {
        self.style = style
        self.phase = style == .temperature ? nil : phase
        level = style == .level ? (Warmth.fraction(kelvin: kelvin) * Self.levels).rounded(.up) / Self.levels : 0
        title = style == .temperature ? ControlFormat.kelvin((kelvin / 100).rounded() * 100) : ""
    }

    /// Template image. By day it is an outline; it fills in at dusk and at night.
    func image(pointSize: CGFloat = 18) -> NSImage {
        let mark = self
        let size = NSSize(width: pointSize, height: pointSize)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.set()
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let r = min(rect.width, rect.height) / 2 - 2.5
            let center = CGPoint(x: rect.midX, y: rect.midY)
            switch mark.style {
            case .crescent, .temperature: mark.drawCrescent(center, r)
            case .sun: mark.drawSun(context, center, r)
            case .level: mark.drawLevel(context, center, r)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func drawCrescent(_ center: CGPoint, _ r: CGFloat) {
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        ring.lineWidth = 1
        ring.stroke()
        let terminator: Double?
        switch phase {
        case .evening: terminator = 0.64
        case .night: terminator = 0.5
        default: terminator = nil
        }
        if let terminator, let context = NSGraphicsContext.current?.cgContext {
            context.addPath(EmberGeometry.crescent(center: center, radius: r, terminator: terminator, yDown: false))
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
        }
    }

    /// High by day, on the horizon in the morning and evening, a sliver above it at night.
    private func drawSun(_ context: CGContext, _ center: CGPoint, _ r: CGFloat) {
        let horizon = center.y - r * 0.62
        let height: CGFloat
        switch phase {
        case .morning, .evening: height = horizon + r * 0.2
        case .night: height = horizon - r * 0.28
        case .day, nil: height = center.y + r * 0.42
        }
        context.setLineWidth(1.4)
        context.setLineCap(.round)
        context.move(to: CGPoint(x: center.x - r, y: horizon))
        context.addLine(to: CGPoint(x: center.x + r, y: horizon))
        context.strokePath()
        context.saveGState()
        context.clip(to: CGRect(x: center.x - r, y: horizon + 1.6, width: r * 2, height: r * 3))
        let sun = r * 0.78
        let disc = CGRect(x: center.x - sun, y: height - sun, width: sun * 2, height: sun * 2)
        if phase == nil {
            context.setLineWidth(1)
            context.strokeEllipse(in: disc.insetBy(dx: 0.5, dy: 0.5))
        } else {
            context.fillEllipse(in: disc)
        }
        context.restoreGState()
    }

    /// A glass that fills up as the light gets warmer.
    private func drawLevel(_ context: CGContext, _ center: CGPoint, _ r: CGFloat) {
        let glass = CGRect(x: center.x - r * 0.72, y: center.y - r, width: r * 1.44, height: r * 2)
        let outline = CGPath(roundedRect: glass, cornerWidth: 3, cornerHeight: 3, transform: nil)
        context.setLineWidth(1)
        context.addPath(outline)
        context.strokePath()
        context.saveGState()
        context.addPath(CGPath(roundedRect: glass.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        context.clip()
        context.fill(CGRect(x: glass.minX, y: glass.minY + 1.5, width: glass.width, height: (glass.height - 3) * level))
        context.restoreGState()
    }
}
