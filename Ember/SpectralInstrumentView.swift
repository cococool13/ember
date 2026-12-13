import CoreGraphics
import SwiftUI

/// Calibrated 380–780 nm spectral power distribution instrument showing the live display output
/// against the panel's white reference and the CIE S 026 melanopic action spectrum.
struct SpectralInstrumentView: View {
    private struct Snapshot: Equatable {
        var primaries: DisplayPrimaries
        var light: LightGains
        var reading: SpectralScience.Reading
        var kelvin: Double
        var dim: Double
        var isDarkroom: Bool
        var isPreviewing: Bool
        var statusTag: String
        var emphasizeStatus: Bool
    }

    private enum Source {
        case live(AppModel)
        case snapshot(Snapshot)
    }

    private let source: Source

    /// Observes `model` and resolves the live display output (scrub preview, active plan, or fallback target).
    init(model: AppModel) {
        source = .live(model)
    }

    /// Deterministic initializer for previews, snapshots, and unit tests.
    init(
        primaries: DisplayPrimaries,
        light: LightGains,
        reading: SpectralScience.Reading,
        kelvin: Double,
        dim: Double,
        isDarkroom: Bool,
        isPreviewing: Bool,
        statusTag: String? = nil
    ) {
        let target = DisplayEngine.Target(kelvin: kelvin, dim: dim, darkroomMix: isDarkroom ? 1 : 0)
        let isNeutral = !isDarkroom && DisplayEngine.isNeutral(target)
        let resolvedTag: String
        let emphasize: Bool
        if let statusTag, !statusTag.isEmpty {
            resolvedTag = statusTag
            emphasize = isPreviewing || isDarkroom || statusTag == "Active"
        } else if isPreviewing {
            resolvedTag = "Previewing"
            emphasize = true
        } else if isDarkroom {
            resolvedTag = "Darkroom"
            emphasize = true
        } else if isNeutral {
            resolvedTag = "Neutral"
            emphasize = false
        } else {
            resolvedTag = "Active"
            emphasize = true
        }

        source = .snapshot(Snapshot(
            primaries: primaries,
            light: light,
            reading: reading,
            kelvin: kelvin,
            dim: dim,
            isDarkroom: isDarkroom,
            isPreviewing: isPreviewing,
            statusTag: resolvedTag,
            emphasizeStatus: emphasize
        ))
    }

    var body: some View {
        switch source {
        case let .live(model):
            LiveSpectralInstrument(model: model)
        case let .snapshot(snapshot):
            SpectralInstrumentBody(snapshot: snapshot)
        }
    }

    @MainActor
    private static func resolve(model: AppModel) -> Snapshot {
        let mainDisplay = model.displayManager.displays.first
        let primaries = mainDisplay?.primaries ?? .displayP3
        let isPreviewing = model.preview != nil

        let target: DisplayEngine.Target
        let mainPlan = mainDisplay.flatMap { model.lastDisplayPlans[$0.id] }

        if let preview = model.preview {
            if mainDisplay?.override.pinnedTrueColor == true {
                target = .neutral
            } else {
                var base = DisplayEngine.Target(kelvin: preview.kelvin, dim: preview.dim)
                if model.manualKelvinOffset != 0 || model.manualDimOffset != 0 {
                    base.kelvin = min(Schedule.dayKelvin, max(1200, base.kelvin + model.manualKelvinOffset))
                    base.dim = min(1.0, max(0.2, base.dim + model.manualDimOffset))
                }
                if let mainDisplay {
                    base = model.displayManager.effectiveTarget(
                        for: mainDisplay.id,
                        baseTarget: base,
                        colorBypassDisplayIDs: [],
                        perDisplayBypass: false,
                        colorAppActive: false
                    )
                }
                let darkroomMix = model.darkroomEnabled && !DisplayEngine.isNeutral(base) ? 1.0 : 0.0
                target = DisplayEngine.Target(kelvin: base.kelvin, dim: base.dim, darkroomMix: darkroomMix)
            }
        } else if model.peekingTrueColor {
            target = .neutral
        } else if let planTarget = mainPlan?.target {
            target = planTarget
        } else if model.isActive {
            if let mainDisplay, mainDisplay.override.pinnedTrueColor || mainDisplay.isColorAppBypassed {
                target = .neutral
            } else {
                var base = model.activeContextOverride.target
                    ?? DisplayEngine.Target(kelvin: model.state.kelvin, dim: model.state.dim)
                if model.manualKelvinOffset != 0 || model.manualDimOffset != 0 {
                    base.kelvin = min(Schedule.dayKelvin, max(1200, base.kelvin + model.manualKelvinOffset))
                    base.dim = min(1.0, max(0.2, base.dim + model.manualDimOffset))
                }
                if let override = mainDisplay?.override, override.kelvinOffset != 0 || override.dimOffset != 0 {
                    base.kelvin = min(8000, max(1200, base.kelvin + override.kelvinOffset))
                    base.dim = min(1.0, max(0.1, base.dim + override.dimOffset))
                }
                let darkroomMix = model.darkroomEnabled && !DisplayEngine.isNeutral(base) ? 1.0 : base.darkroomMix
                target = DisplayEngine.Target(kelvin: base.kelvin, dim: base.dim, darkroomMix: darkroomMix)
            }
        } else {
            target = .neutral
        }

        let isDarkroom = target.darkroomMix >= 0.5
        let lut = ColorScience.lutGains(
            kelvin: target.kelvin,
            dim: target.dim,
            darkroom: target.darkroomMix >= 0.999,
            darkroomMix: target.darkroomMix,
            primaries: primaries,
            useBradford: model.bradfordColorMathEnabled
        )
        let light = LightGains(lut: lut)
        let weights = SpectralScience.weights(for: primaries)
        let reading = SpectralScience.reading(light, weights)

        let isColorAppBypassed = !isPreviewing && model.colorAppName != nil
            && (mainPlan?.isBypassed == true || mainDisplay?.isColorAppBypassed == true || !model.apertureModeEnabled)
        let isNeutral = !isDarkroom && DisplayEngine.isNeutral(target)

        let statusTag: String
        let emphasize: Bool
        if isPreviewing {
            statusTag = "Previewing"
            emphasize = true
        } else if model.isTimedPause {
            statusTag = "Paused"
            emphasize = false
        } else if isColorAppBypassed {
            statusTag = "Color app bypass"
            emphasize = false
        } else if !model.enabled || model.needsOnboarding || model.licenseLocked || model.peekingTrueColor {
            statusTag = "Neutral"
            emphasize = false
        } else if isDarkroom {
            statusTag = "Darkroom"
            emphasize = true
        } else if isNeutral {
            statusTag = "Neutral"
            emphasize = false
        } else {
            statusTag = "Active"
            emphasize = true
        }

        return Snapshot(
            primaries: primaries,
            light: light,
            reading: reading,
            kelvin: target.kelvin,
            dim: target.dim,
            isDarkroom: isDarkroom,
            isPreviewing: isPreviewing,
            statusTag: statusTag,
            emphasizeStatus: emphasize
        )
    }

    private struct LiveSpectralInstrument: View {
        @ObservedObject var model: AppModel

        var body: some View {
            SpectralInstrumentBody(snapshot: SpectralInstrumentView.resolve(model: model))
        }
    }

    private struct SpectralInstrumentBody: View, Equatable {
        let snapshot: Snapshot

        private var isNeutralLight: Bool {
            !snapshot.isDarkroom
                && abs(snapshot.light.r - 1) < 0.01
                && abs(snapshot.light.g - 1) < 0.01
                && abs(snapshot.light.b - 1) < 0.01
        }

        private var activeSpectrum: [Double] {
            SpectralScience.spectrum(snapshot.light, primaries: snapshot.primaries)
        }

        private var whiteSpectrum: [Double] {
            SpectralScience.spectrum(LightGains(r: 1, g: 1, b: 1), primaries: snapshot.primaries)
        }

        private var lightText: String {
            ControlFormat.light(
                DisplayEngine.Target(
                    kelvin: snapshot.kelvin,
                    dim: snapshot.dim,
                    darkroomMix: snapshot.isDarkroom ? 1 : 0
                )
            )
        }

        private var spokenLightText: String {
            lightText.replacingOccurrences(of: " K", with: " kelvin")
        }

        private var dimPercent: Int {
            Int((min(1, max(0, snapshot.dim)) * 100).rounded())
        }

        private var mDERText: String {
            String(format: "%.2f", max(0, snapshot.reading.mDER))
        }

        private var melanopicCutPercent: Int {
            Int((min(1, max(0, snapshot.reading.melanopicCut)) * 100).rounded())
        }

        private var rodCutPercent: Int {
            Int((min(1, max(0, snapshot.reading.rodCut)) * 100).rounded())
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                headerRow
                spectrumWell
                metricsRow
            }
            .padding(16)
            .frame(idealWidth: 432, maxWidth: .infinity, alignment: .leading)
            .background(Theme.coalRaised)
            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
        }

        private var headerRow: some View {
            let pill = Capsule(style: .circular)
            return HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Screen spectrum")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ashInk)
                        .accessibilityAddTraits(.isHeader)
                    Text("380–780 nm · CIE S 026")
                        .font(Theme.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                        .accessibilityLabel("380 to 780 nanometers, CIE S 026")
                }

                Spacer(minLength: 8)

                Text("\(lightText) · \(dimPercent)%")
                    .font(Theme.mono(11))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ashInk)
                    .accessibilityLabel("\(spokenLightText), \(dimPercent) percent")

                Text(snapshot.statusTag)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(snapshot.emphasizeStatus ? Theme.ember : Theme.ash2)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Theme.coal, in: pill)
                    .overlay(
                        pill.strokeBorder(
                            snapshot.emphasizeStatus ? Theme.ember : Theme.steel,
                            lineWidth: Theme.hairline
                        )
                    )
            }
        }

        private var spectrumWell: some View {
            let output = activeSpectrum
            let baseline = whiteSpectrum
            let curveColor = isNeutralLight ? Theme.ashInk : Theme.ember

            return VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    legendItem(label: "Output", color: curveColor, dashed: false, lineWidth: 2)
                    legendItem(label: "White", color: Theme.ash2.opacity(0.55), dashed: false, lineWidth: 1.5)
                    legendItem(label: "ipRGC 490 nm", color: Theme.ash2.opacity(0.65), dashed: true, lineWidth: 1)
                    Spacer(minLength: 0)
                }
                .accessibilityHidden(true)

                Canvas { context, size in
                    drawSpectrum(
                        context: &context,
                        size: size,
                        output: output,
                        baseline: baseline,
                        curveColor: curveColor
                    )
                }
                .frame(height: 136)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "Screen spectrum, \(snapshot.statusTag), \(spokenLightText), \(dimPercent) percent brightness"
                )
                .accessibilityValue(
                    "m-DER \(mDERText), melanopic cut \(melanopicCutPercent) percent, rod cut \(rodCutPercent) percent"
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
        }

        private func legendItem(label: String, color: Color, dashed: Bool, lineWidth: CGFloat) -> some View {
            HStack(spacing: 5) {
                Canvas { context, size in
                    var line = Path()
                    let y = size.height / 2
                    line.move(to: CGPoint(x: 0, y: y))
                    line.addLine(to: CGPoint(x: size.width, y: y))
                    let style = StrokeStyle(
                        lineWidth: lineWidth,
                        lineCap: .round,
                        dash: dashed ? [2.5, 2.5] : []
                    )
                    context.stroke(line, with: .color(color), style: style)
                }
                .frame(width: 14, height: 10)
                .accessibilityHidden(true)

                Text(label)
                    .font(.system(size: 10, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ash2)
            }
        }

        private func drawSpectrum(
            context: inout GraphicsContext,
            size: CGSize,
            output: [Double],
            baseline: [Double],
            curveColor: Color
        ) {
            let leftInset: CGFloat = 34
            let rightInset: CGFloat = 10
            let topInset: CGFloat = 8
            let bottomInset: CGFloat = 20

            let plotWidth = max(1, size.width - leftInset - rightInset)
            let plotHeight = max(1, size.height - topInset - bottomInset)
            let plotRect = CGRect(x: leftInset, y: topInset, width: plotWidth, height: plotHeight)

            let minNM = SpectralScience.wavelengths.first ?? 380.0
            let maxNM = SpectralScience.wavelengths.last ?? 780.0
            let spanNM = max(1.0, maxNM - minNM)

            func xForWavelength(_ nm: Double) -> CGFloat {
                plotRect.minX + CGFloat((nm - minNM) / spanNM) * plotRect.width
            }

            func yForValue(_ value: Double) -> CGFloat {
                let clamped = min(1.0, max(0.0, value))
                return plotRect.maxY - CGFloat(clamped) * plotRect.height
            }

            // Horizontal gridlines at 0%, 50%, 100%
            let yTicks: [(Double, String)] = [(0.0, "0%"), (0.5, "50%"), (1.0, "100%")]
            for (level, label) in yTicks {
                let y = yForValue(level)
                var grid = Path()
                grid.move(to: CGPoint(x: plotRect.minX, y: y))
                grid.addLine(to: CGPoint(x: plotRect.maxX, y: y))
                context.stroke(
                    grid,
                    with: .color(level == 0 ? Theme.steel : Theme.steel.opacity(0.65)),
                    lineWidth: Theme.hairline
                )

                let resolved = context.resolve(
                    Text(label)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                )
                context.draw(resolved, at: CGPoint(x: plotRect.minX - 6, y: y), anchor: .trailing)
            }

            // Vertical wavelength guides and labels (400, 500, 600, 700 nm)
            for nm in [400.0, 500.0, 600.0, 700.0] {
                let x = xForWavelength(nm)
                var guide = Path()
                guide.move(to: CGPoint(x: x, y: plotRect.minY))
                guide.addLine(to: CGPoint(x: x, y: plotRect.maxY + 3))
                context.stroke(guide, with: .color(Theme.steel.opacity(0.45)), lineWidth: Theme.hairline)

                let labelText = nm == 700.0 ? "700 nm" : "\(Int(nm))"
                let resolved = context.resolve(
                    Text(labelText)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                )
                context.draw(resolved, at: CGPoint(x: x, y: plotRect.maxY + 12), anchor: .center)
            }

            // Melanopic action spectrum envelope (490 nm ipRGC)
            let melanopic = SpectralScience.melanopicActionSpectrum
            let melanopicCurve = curvePath(samples: melanopic, xForWavelength: xForWavelength, yForValue: yForValue)
            let melanopicFill = closedFillPath(
                samples: melanopic,
                baselineY: plotRect.maxY,
                xForWavelength: xForWavelength,
                yForValue: yForValue
            )
            context.fill(melanopicFill, with: .color(Theme.ash2.opacity(0.14)))
            context.stroke(
                melanopicCurve,
                with: .color(Theme.ash2.opacity(0.65)),
                style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round, dash: [3, 3])
            )

            // Display white baseline outline
            let whitePath = curvePath(samples: baseline, xForWavelength: xForWavelength, yForValue: yForValue)
            context.stroke(
                whitePath,
                with: .color(Theme.ash2.opacity(0.55)),
                style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
            )

            // Active SPD curve + subtle recessed fill
            let activeFill = closedFillPath(
                samples: output,
                baselineY: plotRect.maxY,
                xForWavelength: xForWavelength,
                yForValue: yForValue
            )
            context.fill(activeFill, with: .color(curveColor.opacity(0.18)))

            let activePath = curvePath(samples: output, xForWavelength: xForWavelength, yForValue: yForValue)
            context.stroke(
                activePath,
                with: .color(curveColor),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }

        private func curvePath(
            samples: [Double],
            xForWavelength: (Double) -> CGFloat,
            yForValue: (Double) -> CGFloat
        ) -> Path {
            var path = Path()
            let wavelengths = SpectralScience.wavelengths
            let count = min(samples.count, wavelengths.count)
            guard count > 0 else { return path }

            for index in 0 ..< count {
                let point = CGPoint(x: xForWavelength(wavelengths[index]), y: yForValue(samples[index]))
                if index == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
            return path
        }

        private func closedFillPath(
            samples: [Double],
            baselineY: CGFloat,
            xForWavelength: (Double) -> CGFloat,
            yForValue: (Double) -> CGFloat
        ) -> Path {
            let wavelengths = SpectralScience.wavelengths
            let count = min(samples.count, wavelengths.count)
            guard count > 1 else { return Path() }

            var path = Path()
            let firstX = xForWavelength(wavelengths[0])
            let lastX = xForWavelength(wavelengths[count - 1])
            path.move(to: CGPoint(x: firstX, y: baselineY))
            for index in 0 ..< count {
                path.addLine(to: CGPoint(x: xForWavelength(wavelengths[index]), y: yForValue(samples[index])))
            }
            path.addLine(to: CGPoint(x: lastX, y: baselineY))
            path.closeSubpath()
            return path
        }

        private var metricsRow: some View {
            HStack(alignment: .top, spacing: 8) {
                metricWell(
                    title: "m-DER",
                    value: mDERText,
                    subtitle: "Melanopic ratio",
                    accentValue: false
                )
                metricWell(
                    title: "Melanopic cut",
                    value: "\(melanopicCutPercent)%",
                    subtitle: "vs. display white",
                    accentValue: melanopicCutPercent > 0 && !isNeutralLight
                )
                metricWell(
                    title: "Rod cut",
                    value: "\(rodCutPercent)%",
                    subtitle: "Dark adaptation",
                    accentValue: false
                )
            }
            .fixedSize(horizontal: false, vertical: true)
        }

        private func metricWell(title: String, value: String, subtitle: String, accentValue: Bool) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(1)

                Text(value)
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(accentValue ? Theme.ember : Theme.ashInk)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(Theme.ash2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
            .accessibilityElement(children: .combine)
        }
    }
}
