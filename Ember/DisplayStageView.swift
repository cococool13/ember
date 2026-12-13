import CoreGraphics
import SwiftUI

/// Proportionally scaled spatial arrangement stage for connected displays on a recessed Coal well.
/// Selecting a display bezel updates `selectedID` and invokes `onSelect`.
struct DisplayStageView: View {
    var displays: [ManagedDisplay]
    var plans: [CGDirectDisplayID: PhotonDisplayPlan]
    @Binding var selectedID: CGDirectDisplayID?
    var onSelect: (CGDirectDisplayID) -> Void
    private var apertureDisplayIDs: Set<CGDirectDisplayID> = []

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        displays: [ManagedDisplay],
        plans: [CGDirectDisplayID: PhotonDisplayPlan] = [:],
        selectedID: Binding<CGDirectDisplayID?>,
        onSelect: @escaping (CGDirectDisplayID) -> Void = { _ in }
    ) {
        self.displays = displays
        self.plans = plans
        _selectedID = selectedID
        self.onSelect = onSelect
    }

    /// Marks displays currently running true-color window apertures so their status pill reads `"Aperture"`.
    func apertureDisplays(_ displayIDs: Set<CGDirectDisplayID>) -> DisplayStageView {
        var copy = self
        copy.apertureDisplayIDs = displayIDs
        return copy
    }

    private var stageHeight: CGFloat {
        let validFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard !validFrames.isEmpty else { return 156 }
        let union = validFrames.reduce(validFrames[0]) { $0.union($1) }
        guard union.width > 0 else { return 156 }
        let aspect = union.height / union.width
        return aspect > 0.65 ? 196 : 168
    }

    var body: some View {
        Group {
            if displays.isEmpty {
                emptyStage
            } else {
                GeometryReader { proxy in
                    let placements = Self.layoutDisplays(displays, in: proxy.size, inset: 16)
                    ZStack(alignment: .topLeading) {
                        ForEach(placements) { placement in
                            let display = placement.display
                            let plan = plans[display.id]
                            let isSelected = selectedID == display.id
                            DisplayBezelButton(
                                display: display,
                                plan: plan,
                                isSelected: isSelected,
                                isApertureActive: apertureDisplayIDs.contains(display.id),
                                rect: placement.rect,
                                reduceMotion: reduceMotion
                            ) {
                                selectedID = display.id
                                onSelect(display.id)
                            }
                            .frame(width: placement.rect.width, height: placement.rect.height)
                            .position(x: placement.rect.midX, y: placement.rect.midY)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
                .frame(idealWidth: 432, maxWidth: .infinity)
                .frame(height: stageHeight)
            }
        }
        .frame(idealWidth: 432, maxWidth: .infinity)
        .background(Theme.coal)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
        )
    }

    private var emptyStage: some View {
        HStack {
            Spacer(minLength: 0)
            Text("No connected displays")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(Theme.ash2)
            Spacer(minLength: 0)
        }
        .frame(height: 112)
    }

    // MARK: - Spatial Layout

    private struct DisplayPlacement: Identifiable {
        var display: ManagedDisplay
        var rect: CGRect
        var id: CGDirectDisplayID { display.id }
    }

    /// Maps AppKit `NSScreen.frame` coordinates (bottom-left origin, Y upward) into SwiftUI
    /// stage coordinates (top-left origin, Y downward) inside a 16 pt inset, or lays displays
    /// evenly horizontally when all frames are `.zero`.
    private static func layoutDisplays(
        _ displays: [ManagedDisplay],
        in stageSize: CGSize,
        inset: CGFloat
    ) -> [DisplayPlacement] {
        guard !displays.isEmpty else { return [] }
        let usableWidth = max(1, stageSize.width - inset * 2)
        let usableHeight = max(1, stageSize.height - inset * 2)
        let usableRect = CGRect(x: inset, y: inset, width: usableWidth, height: usableHeight)

        let validFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard !validFrames.isEmpty else {
            return horizontalFallbackLayout(displays, in: usableRect)
        }

        // Synthesize fallback frames for any zero-sized entry mixed with valid spatial frames
        var resolvedFrames: [CGRect] = []
        resolvedFrames.reserveCapacity(displays.count)
        var runningUnion = validFrames[0]
        for frame in validFrames.dropFirst() {
            runningUnion = runningUnion.union(frame)
        }
        let fallbackHeight = max(900, validFrames.map(\.height).reduce(0, +) / CGFloat(validFrames.count))
        let fallbackWidth = fallbackHeight * 1.6
        var nextFallbackX = runningUnion.maxX + 40

        for display in displays {
            if display.frame.width > 0, display.frame.height > 0 {
                resolvedFrames.append(display.frame)
            } else {
                let synth = CGRect(x: nextFallbackX, y: runningUnion.minY, width: fallbackWidth, height: fallbackHeight)
                resolvedFrames.append(synth)
                runningUnion = runningUnion.union(synth)
                nextFallbackX = synth.maxX + 40
            }
        }

        let unionWidth = max(1, runningUnion.width)
        let unionHeight = max(1, runningUnion.height)
        let scale = min(usableRect.width / unionWidth, usableRect.height / unionHeight)
        let scaledW = unionWidth * scale
        let scaledH = unionHeight * scale
        let originX = usableRect.minX + (usableRect.width - scaledW) / 2
        let originY = usableRect.minY + (usableRect.height - scaledH) / 2

        return zip(displays, resolvedFrames).map { display, frame in
            // Flip Y so higher AppKit maxY appears toward the top of the SwiftUI stage
            let normX = frame.minX - runningUnion.minX
            let normY = runningUnion.maxY - frame.maxY
            let rawRect = CGRect(
                x: originX + normX * scale,
                y: originY + normY * scale,
                width: frame.width * scale,
                height: frame.height * scale
            )
            // Inset slightly so touching displays maintain crisp bezel separation
            let gapInset: CGFloat = displays.count > 1 ? min(3, min(rawRect.width, rawRect.height) * 0.04) : 0
            let bezel = rawRect.insetBy(dx: gapInset, dy: gapInset)
            let clamped: CGRect
            if displays.count == 1 {
                clamped = CGRect(
                    x: bezel.minX,
                    y: bezel.minY,
                    width: max(44, bezel.width),
                    height: max(44, bezel.height)
                )
            } else {
                // Keep multi-display bezels strictly inside their proportional bounds so clamped tiles never overlap.
                clamped = CGRect(
                    x: bezel.minX,
                    y: bezel.minY,
                    width: max(1, bezel.width),
                    height: max(1, bezel.height)
                )
            }
            return DisplayPlacement(display: display, rect: clamped)
        }
    }

    private static func horizontalFallbackLayout(
        _ displays: [ManagedDisplay],
        in usableRect: CGRect
    ) -> [DisplayPlacement] {
        let count = displays.count
        let gap: CGFloat = 12
        let availableWidth = max(1, usableRect.width - gap * CGFloat(max(0, count - 1)))
        let tileWidth = min(220, availableWidth / CGFloat(count))
        let tileHeight = min(usableRect.height, max(76, tileWidth * 0.625))
        let rowWidth = tileWidth * CGFloat(count) + gap * CGFloat(max(0, count - 1))
        let startX = usableRect.minX + (usableRect.width - rowWidth) / 2
        let startY = usableRect.minY + (usableRect.height - tileHeight) / 2

        return displays.enumerated().map { index, display in
            let rect = CGRect(
                x: startX + CGFloat(index) * (tileWidth + gap),
                y: startY,
                width: tileWidth,
                height: tileHeight
            )
            return DisplayPlacement(display: display, rect: rect)
        }
    }

    // MARK: - Primary Gamut Classifier

    /// Maps calibrated ICC chromaticity coordinates to the nearest standard gamut badge.
    static func gamutBadge(for primaries: DisplayPrimaries) -> String {
        let bt2020 = DisplayPrimaries(
            red: .init(x: 0.7080, y: 0.2920),
            green: .init(x: 0.1700, y: 0.7970),
            blue: .init(x: 0.1310, y: 0.0460),
            whitePoint: .init(x: 0.31271, y: 0.32902)
        )
        let candidates: [(label: String, reference: DisplayPrimaries)] = [
            ("sRGB", .sRGB),
            ("P3", .displayP3),
            ("BT.2020", bt2020),
        ]
        return candidates.min { chromaticityDistance(primaries, $0.reference) < chromaticityDistance(primaries, $1.reference) }?.label
            ?? "sRGB"
    }

    private static func chromaticityDistance(_ a: DisplayPrimaries, _ b: DisplayPrimaries) -> Double {
        let pairs = [(a.red, b.red), (a.green, b.green), (a.blue, b.blue)]
        return pairs.reduce(0.0) { sum, pair in
            let dx = pair.0.x - pair.1.x
            let dy = pair.0.y - pair.1.y
            return sum + dx * dx + dy * dy
        }
    }
}

// MARK: - Monitor Bezel Button

private struct DisplayBezelButton: View {
    var display: ManagedDisplay
    var plan: PhotonDisplayPlan?
    var isSelected: Bool
    var isApertureActive: Bool
    var rect: CGRect
    var reduceMotion: Bool
    var action: () -> Void

    @State private var isHovered = false

    private struct StatusPill {
        var label: String
        var emphasized: Bool
    }

    private var gamutBadge: String {
        DisplayStageView.gamutBadge(for: display.primaries)
    }

    private var readoutText: String {
        if let target = plan?.target {
            return "\(ControlFormat.light(target)) · \(ControlFormat.percent(min(1, max(0, target.dim))))"
        }
        if display.override.pinnedTrueColor {
            return "\(ControlFormat.light(.neutral)) · \(ControlFormat.percent(1))"
        }
        return "—"
    }

    private var statusPill: StatusPill? {
        if let plan, plan.target.darkroomMix >= 0.5 {
            return StatusPill(label: "Darkroom", emphasized: true)
        }
        if isApertureActive {
            return StatusPill(label: "Aperture", emphasized: true)
        }
        if display.override.pinnedTrueColor || display.isColorAppBypassed || plan?.isBypassed == true {
            return StatusPill(label: "True color", emphasized: false)
        }
        if plan?.glareClamped == true {
            return StatusPill(label: "Glare clamp", emphasized: true)
        }
        if let plan, DisplayEngine.isNeutral(plan.target) {
            return StatusPill(label: "True color", emphasized: false)
        }
        return nil
    }

    private var showsSecondaryPills: Bool {
        rect.height >= 72 && rect.width >= 120
    }

    private var isCompactHeight: Bool {
        rect.height < 96
    }

    private var accessibilitySummary: String {
        var parts = [display.name, gamutBadge]
        if readoutText != "—" {
            let spoken = readoutText
                .replacingOccurrences(of: " K", with: " kelvin")
                .replacingOccurrences(of: " · ", with: ", ")
            parts.append(spoken)
        }
        if let pill = statusPill {
            parts.append(pill.label)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: isCompactHeight ? 3 : 5) {
                Text(display.name)
                    .font(.system(size: isCompactHeight ? 10 : 11, weight: .medium))
                    .foregroundStyle(Theme.ashInk)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if showsSecondaryPills {
                    if isCompactHeight {
                        if let pill = statusPill {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 4) {
                                    badgePill(text: gamutBadge, textColor: Theme.ash2, borderColor: Theme.steel)
                                        .fixedSize()
                                    badgePill(
                                        text: pill.label,
                                        textColor: pill.emphasized ? Theme.ember : Theme.ashInk,
                                        borderColor: pill.emphasized ? Theme.ember : Theme.steel
                                    )
                                    .fixedSize()
                                }
                                badgePill(
                                    text: pill.label,
                                    textColor: pill.emphasized ? Theme.ember : Theme.ashInk,
                                    borderColor: pill.emphasized ? Theme.ember : Theme.steel
                                )
                            }
                        } else {
                            badgePill(text: gamutBadge, textColor: Theme.ash2, borderColor: Theme.steel)
                        }
                    } else {
                        badgePill(text: gamutBadge, textColor: Theme.ash2, borderColor: Theme.steel)
                    }
                }

                Text(readoutText)
                    .font(Theme.mono(isCompactHeight ? 10 : 11))
                    .monospacedDigit()
                    .foregroundStyle(readoutText == "—" ? Theme.ash2 : Theme.ashInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if showsSecondaryPills, !isCompactHeight, let pill = statusPill {
                    badgePill(
                        text: pill.label,
                        textColor: pill.emphasized ? Theme.ember : Theme.ashInk,
                        borderColor: pill.emphasized ? Theme.ember : Theme.steel
                    )
                }
            }
            .padding(.horizontal, showsSecondaryPills ? 8 : 5)
            .padding(.vertical, showsSecondaryPills ? 6 : 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.coalRaised)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? Theme.ember : (isHovered ? Theme.ash2.opacity(0.6) : Theme.steel),
                        lineWidth: isSelected ? 2 : Theme.hairline
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Select display to view or adjust its settings")
    }

    private func badgePill(text: String, textColor: Color, borderColor: Color) -> some View {
        let pill = Capsule(style: .circular)
        return Text(text)
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(textColor)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.coal, in: pill)
            .overlay(
                pill.strokeBorder(borderColor, lineWidth: Theme.hairline)
            )
    }
}
