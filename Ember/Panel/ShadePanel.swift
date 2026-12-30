import SwiftUI

/// A window with a shade. By day it is up and the light is white; the further down, the warmer and less light.
struct ShadePanel: View {
    static let size = CGSize(width: 272, height: 264)
    static let radius: CGFloat = 13

    private static let header: CGFloat = 58
    /// The shade never rolls up all the way, so there is an edge to take hold of.
    private static let rolled: CGFloat = 10
    /// Nor does it ever close.
    private static let opening: CGFloat = 44
    static let travel = size.height - header - rolled - opening

    let reading: PanelReading
    let handle: WarmthHandle
    let act: () -> Void
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var grab: Double?
    @State private var hovers = false

    var body: some View {
        let look = Look.of(scheme)
        let drop = reading.action.isStep ? Self.rolled : Self.drop(reading.isLocked ? reading.scheduledWarmth : reading.warmth)
        VStack(spacing: 0) {
            header(look)
            window(look, drop: drop)
        }
        .background(look.ground)
    }

    private static func drop(_ warmth: Double) -> CGFloat { rolled + travel * warmth }

    // MARK: Header

    private func header(_ look: Look) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(reading.headline).font(.system(size: 14, weight: .semibold)).foregroundStyle(look.ink)
                Text(reading.detail).font(.system(size: 12)).foregroundStyle(look.quiet)
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            if !reading.action.isStep {
                Button(action: act) {
                    Image(systemName: reading.action.symbol).font(.system(size: 13))
                        .frame(width: 34, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(reading.action.title).help(reading.action.title)
            }
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.system(size: 13.5))
                    .frame(width: 34, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Settings").help("Settings")
            .keyboardShortcut(",", modifiers: .command)
        }
        .buttonStyle(ControlBareStyle())
        .foregroundStyle(look.ink)
        .padding(.leading, 16).padding(.trailing, 8)
        .frame(height: Self.header)
    }

    // MARK: Window

    private func window(_ look: Look, drop: CGFloat) -> some View {
        let source: LightField.Source = reading.isLocked ? .none : reading.isDarkroom ? .red : .kelvin(reading.kelvin)
        let grip = reading.isLocked ? 0 : hovers || grab != nil ? 0.75 : 0.35
        return Shade(source: source, warmth: reading.warmth, drop: drop, grip: grip)
            .overlay(alignment: .topTrailing) { marks(look, drop: drop) }
            .animation(reduceMotion || grab != nil ? nil : .spring(response: 0.42, dampingFraction: 0.9), value: drop)
            .accessibilityHidden(true)
            // A sibling, so VoiceOver gets one slider and not the drawing.
            .overlay {
                Color.clear.contentShape(Rectangle())
                    .onHover { hovers = $0 }
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        // Relative, so the light never jumps to where the pointer came down.
                        let start = grab ?? reading.warmth
                        grab = start
                        handle.drag(to: start + value.translation.height / Self.travel)
                    }.onEnded { _ in grab = nil })
                    .warmthControl(handle)
                    .modifier(ResizePointer(isOn: !reading.isLocked))
            }
            .overlay {
                if reading.action.isStep {
                    Button(reading.action.title, action: act).buttonStyle(MainButtonStyle())
                }
            }
    }

    /// The temperature while it is being set, and the place the schedule has for the edge.
    @ViewBuilder private func marks(_ look: Look, drop: CGFloat) -> some View {
        let onCloth = drop > 34
        if !reading.isLocked {
            ZStack(alignment: .topTrailing) {
                Text(ControlFormat.kelvin(reading.kelvin))
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .foregroundStyle(onCloth ? look.ink : Look.light.ink)
                    .padding(.trailing, 16)
                    .offset(y: onCloth ? drop - 25 : drop + 9)
                    .opacity(hovers || grab != nil || reading.isHeld ? 1 : 0)
                if reading.isHeld {
                    let scheduled = Self.drop(reading.scheduledWarmth)
                    Rectangle().fill(scheduled < drop ? look.ink : Look.light.ink).opacity(0.7).frame(width: 7, height: 1)
                        .offset(y: scheduled)
                }
            }
        }
    }
}

private struct ResizePointer: ViewModifier {
    var isOn: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(isOn ? .rowResize : nil)
        } else {
            content
        }
    }
}
