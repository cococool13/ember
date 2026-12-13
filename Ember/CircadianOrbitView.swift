import Foundation
import SwiftUI

/// Precision 24-hour circadian phase track, light-log metrics, and hourly exposure sparkline.
/// All readouts are observational estimates from the local light log.
struct CircadianOrbitView: View {
    private struct Snapshot: Equatable {
        var summary: CircadianSummary
        var buckets: [HourBucket]
        var dlmoDriftMinutesPerDay: Double?
        var wake: ClockTime
        var bed: ClockTime
        var solar: Solar.Events?
        var now: Date
    }

    private enum Source {
        case live(AppModel, Date?)
        case snapshot(Snapshot)
    }

    private let source: Source

    /// Observes `model` for live circadian summary, light-log buckets, and sleep schedule.
    init(model: AppModel, now: Date? = nil) {
        source = .live(model, now)
    }

    /// Deterministic initializer for previews, snapshots, and unit tests.
    init(
        summary: CircadianSummary,
        buckets: [HourBucket],
        dlmoDriftMinutesPerDay: Double?,
        wake: ClockTime,
        bed: ClockTime,
        solar: Solar.Events?,
        now: Date = Date()
    ) {
        source = .snapshot(Snapshot(
            summary: summary,
            buckets: buckets,
            dlmoDriftMinutesPerDay: dlmoDriftMinutesPerDay,
            wake: wake,
            bed: bed,
            solar: solar,
            now: now
        ))
    }

    var body: some View {
        switch source {
        case let .live(model, now):
            LiveCircadianOrbit(model: model, referenceDate: now)
        case let .snapshot(snapshot):
            CircadianOrbitBody(snapshot: snapshot)
        }
    }

    private struct LiveCircadianOrbit: View {
        @ObservedObject var model: AppModel
        var referenceDate: Date?

        var body: some View {
            let wallNow = referenceDate ?? Date()
            let twinTimestamp = model.circadianTwin.timestamp
            let now: Date = {
                if abs(wallNow.timeIntervalSince(twinTimestamp)) < 600 {
                    return twinTimestamp
                }
                if twinTimestamp.timeIntervalSince(wallNow) > 3600 {
                    return twinTimestamp
                }
                return wallNow
            }()
            let effective = model.rhythm.effectiveSchedule(on: now, weekdayWake: model.wake, weekdayBed: model.bed)
            CircadianOrbitBody(snapshot: Snapshot(
                summary: model.circadianSummary,
                buckets: model.ledger.buckets,
                dlmoDriftMinutesPerDay: model.ledger.dlmoDriftMinutesPerDay(in: .current),
                wake: effective.wake,
                bed: effective.bed,
                solar: model.solar,
                now: now
            ))
        }
    }

    private struct CircadianOrbitBody: View {
        let snapshot: Snapshot
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var observedBuckets: [HourBucket] {
            snapshot.buckets
                .filter { $0.seconds > 0 }
                .sorted { $0.hour < $1.hour }
        }

        private var clampedPressure: Double {
            let value = snapshot.summary.sleepPressure
            guard value.isFinite else { return 0 }
            return min(1, max(0, value))
        }

        private var pressurePercent: Int {
            Int((clampedPressure * 100).rounded())
        }

        private var dlmoClockText: String {
            Self.clockLabel(forHour: snapshot.summary.dlmoHour)
        }

        private var cbtMinClockText: String {
            Self.clockLabel(forHour: snapshot.summary.cbtMinHour)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                headerRow
                phaseTrackWell
                metricsRow
                exposureStrip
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
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Body clock")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ashInk)
                        .accessibilityAddTraits(.isHeader)
                    Text("Estimates from your light log")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(Theme.ash2)
                }

                Spacer(minLength: 8)

                zoneBadge(snapshot.summary.zone)
            }
        }

        private func zoneBadge(_ zone: CircadianPRCZone) -> some View {
            let emphasize = zone == .phaseDelay
            let textColor: Color = switch zone {
            case .phaseDelay: Theme.ember
            case .phaseAdvance: Theme.ashInk
            case .deadZone: Theme.ash2
            }
            let pill = Capsule(style: .circular)
            return Text(zone.orbitLabel)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Theme.coal, in: pill)
                .overlay(
                    pill.strokeBorder(emphasize ? Theme.ember : Theme.steel, lineWidth: Theme.hairline)
                )
        }

        private var phaseTrackWell: some View {
            let calendar = Calendar.current
            let nowHour = Self.hourOfDay(snapshot.now, calendar: calendar)
            let wakeHour = Double(snapshot.wake.minutes) / 60.0
            let bedHour = Double(snapshot.bed.minutes) / 60.0
            let sunsetHour = snapshot.solar.map { Self.hourOfDay($0.sunset, calendar: calendar) }
            let dlmoHour = Self.normalizedHour(snapshot.summary.dlmoHour)
            let cbtMinHour = Self.normalizedHour(snapshot.summary.cbtMinHour)
            let prescription = snapshot.summary.prescription

            return VStack(alignment: .leading, spacing: 8) {
                Canvas { context, size in
                    drawPhaseTrack(
                        context: &context,
                        size: size,
                        wakeHour: wakeHour,
                        bedHour: bedHour,
                        sunsetHour: sunsetHour,
                        dlmoHour: dlmoHour,
                        cbtMinHour: cbtMinHour,
                        nowHour: nowHour,
                        prescription: prescription,
                        calendar: calendar
                    )
                }
                .frame(height: 98)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("24-hour body clock track")
                .accessibilityValue(
                    "Wake \(snapshot.wake.label), bed \(snapshot.bed.label), dim light melatonin onset \(dlmoClockText), core body temperature minimum \(cbtMinClockText), zone \(snapshot.summary.zone.orbitLabel)"
                )

                if let prescription {
                    Rectangle()
                        .fill(Theme.steel.opacity(0.6))
                        .frame(height: Theme.hairline)

                    prescriptionLegend(prescription, calendar: calendar)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
        }

        private func prescriptionLegend(_ prescription: LightPrescription, calendar: Calendar) -> some View {
            let seekWindow = prescription.seekAwake ?? prescription.seek
            let seekLabel = "Seek \(Self.intervalLabel(seekWindow, calendar: calendar))"
            let avoidLabel = "Avoid \(Self.intervalLabel(prescription.avoid, calendar: calendar))"
            let directionText = prescription.direction == .earlier ? "earlier" : "later"
            let remaining = String(format: "%.1fh", max(0, prescription.remainingHours))
            let remainingLabel = "\(remaining) \(directionText)"

            return ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(seekLabel)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ashInk)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Text(avoidLabel)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ember)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 4)

                    Text(remainingLabel)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(seekLabel)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Theme.ashInk)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Spacer(minLength: 4)

                        Text(remainingLabel)
                            .font(.system(size: 10, weight: .regular))
                            .monospacedDigit()
                            .foregroundStyle(Theme.ash2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }

                    Text(avoidLabel)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ember)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .accessibilityElement(children: .combine)
        }

        private struct TrackMarker {
            var label: String
            var hour: Double
            var color: Color
            var weight: Font.Weight
            var style: MarkerStyle

            enum MarkerStyle {
                case schedule
                case solar
                case dlmo
                case cbtMin
                case now
            }
        }

        private struct PlacedLabel {
            var marker: TrackMarker
            var trueX: CGFloat
            var centerX: CGFloat
            var width: CGFloat
            var row: Int
        }

        private func drawPhaseTrack(
            context: inout GraphicsContext,
            size: CGSize,
            wakeHour: Double,
            bedHour: Double,
            sunsetHour: Double?,
            dlmoHour: Double,
            cbtMinHour: Double,
            nowHour: Double,
            prescription: LightPrescription?,
            calendar: Calendar
        ) {
            let sideInset: CGFloat = 14
            let trackTop: CGFloat = 38
            let trackHeight: CGFloat = 28
            let trackBottom = trackTop + trackHeight
            let plotLeft = sideInset
            let plotRight = max(plotLeft + 1, size.width - sideInset)
            let plotWidth = plotRight - plotLeft
            let trackRect = CGRect(x: plotLeft, y: trackTop, width: plotWidth, height: trackHeight)

            func xForHour(_ hour: Double) -> CGFloat {
                let clamped = min(24.0, max(0.0, hour))
                return plotLeft + CGFloat(clamped / 24.0) * plotWidth
            }

            // Base 24-hour track well
            let trackShape = Path(roundedRect: trackRect, cornerRadius: 4)
            context.fill(trackShape, with: .color(Theme.coalRaised))

            // Clipped interior spans (night span + travel light windows)
            context.drawLayer { layer in
                layer.clip(to: trackShape)

                // Shaded night span (bed -> wake)
                for (startH, endH) in Self.wrappedSpan(from: bedHour, to: wakeHour) {
                    let rect = CGRect(
                        x: xForHour(startH),
                        y: trackTop,
                        width: max(0, xForHour(endH) - xForHour(startH)),
                        height: trackHeight
                    )
                    layer.fill(Path(rect), with: .color(Theme.coal.opacity(0.88)))
                }

                // Subtle 6-hour vertical gridlines inside track
                for hour in [6.0, 12.0, 18.0] {
                    let x = xForHour(hour)
                    var divider = Path()
                    divider.move(to: CGPoint(x: x, y: trackTop))
                    divider.addLine(to: CGPoint(x: x, y: trackBottom))
                    layer.stroke(divider, with: .color(Theme.steel.opacity(0.45)), lineWidth: Theme.hairline)
                }

                // Travel prescription bands when present
                if let prescription {
                    let seekInterval = prescription.seekAwake ?? prescription.seek
                    for (startH, endH) in Self.hourSegments(for: seekInterval, calendar: calendar) {
                        let x0 = xForHour(startH)
                        let w = max(0, xForHour(endH) - x0)
                        let bandRect = CGRect(x: x0, y: trackTop, width: w, height: trackHeight)
                        layer.fill(Path(bandRect), with: .color(Theme.ashInk.opacity(0.16)))

                        var topRule = Path()
                        topRule.move(to: CGPoint(x: x0, y: trackTop + 1))
                        topRule.addLine(to: CGPoint(x: x0 + w, y: trackTop + 1))
                        layer.stroke(topRule, with: .color(Theme.ashInk), lineWidth: 2)

                        if w >= 38 {
                            let label = layer.resolve(
                                Text("Seek")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Theme.ashInk)
                            )
                            layer.draw(label, at: CGPoint(x: bandRect.midX, y: bandRect.midY), anchor: .center)
                        }
                    }

                    for (startH, endH) in Self.hourSegments(for: prescription.avoid, calendar: calendar) {
                        let x0 = xForHour(startH)
                        let w = max(0, xForHour(endH) - x0)
                        let bandRect = CGRect(x: x0, y: trackTop, width: w, height: trackHeight)
                        layer.fill(Path(bandRect), with: .color(Theme.ember.opacity(0.18)))

                        // Subtle 45-degree hatch inside Avoid band
                        layer.drawLayer { hatchLayer in
                            hatchLayer.clip(to: Path(bandRect))
                            var hatch = Path()
                            var offset: CGFloat = -trackHeight
                            while offset < w + trackHeight {
                                hatch.move(to: CGPoint(x: x0 + offset, y: trackBottom))
                                hatch.addLine(to: CGPoint(x: x0 + offset + trackHeight, y: trackTop))
                                offset += 7
                            }
                            hatchLayer.stroke(hatch, with: .color(Theme.ember.opacity(0.28)), lineWidth: 1)
                        }

                        var topRule = Path()
                        topRule.move(to: CGPoint(x: x0, y: trackTop + 1))
                        topRule.addLine(to: CGPoint(x: x0 + w, y: trackTop + 1))
                        layer.stroke(topRule, with: .color(Theme.ember), lineWidth: 2)

                        if w >= 42 {
                            let label = layer.resolve(
                                Text("Avoid")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Theme.ashInk)
                            )
                            layer.draw(label, at: CGPoint(x: bandRect.midX, y: bandRect.midY), anchor: .center)
                        }
                    }
                }
            }

            // Crisp outer hairline around track
            context.stroke(trackShape, with: .color(Theme.steel), lineWidth: Theme.hairline)

            // Hour axis ticks & labels (0, 6, 12, 18)
            for hour in [0.0, 6.0, 12.0, 18.0] {
                let x = xForHour(hour)
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: trackBottom))
                tick.addLine(to: CGPoint(x: x, y: trackBottom + 5))
                context.stroke(tick, with: .color(Theme.steel), lineWidth: Theme.hairline)

                let resolved = context.resolve(
                    Text("\(Int(hour))")
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                )
                context.draw(resolved, at: CGPoint(x: x, y: trackBottom + 15), anchor: .center)
            }

            // Build markers
            var markers: [TrackMarker] = [
                TrackMarker(label: "Wake", hour: wakeHour, color: Theme.ashInk, weight: .medium, style: .schedule),
                TrackMarker(label: "Bed", hour: bedHour, color: Theme.ashInk, weight: .medium, style: .schedule),
                TrackMarker(label: "DLMO", hour: dlmoHour, color: Theme.ember, weight: .medium, style: .dlmo),
                TrackMarker(label: "CBTmin", hour: cbtMinHour, color: Theme.ash2, weight: .regular, style: .cbtMin),
                TrackMarker(label: "Now", hour: nowHour, color: Theme.ember, weight: .semibold, style: .now),
            ]
            if let sunsetHour {
                markers.append(
                    TrackMarker(label: "Sunset", hour: sunsetHour, color: Theme.ash2, weight: .regular, style: .solar)
                )
            }

            // Draw exact marker hairlines & glyphs on the track
            for marker in markers {
                let x = xForHour(marker.hour)
                switch marker.style {
                case .schedule:
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: trackTop + 2))
                    line.addLine(to: CGPoint(x: x, y: trackBottom - 2))
                    context.stroke(line, with: .color(Theme.ashInk.opacity(0.85)), lineWidth: 1.5)
                case .solar:
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: trackTop + 4))
                    line.addLine(to: CGPoint(x: x, y: trackBottom - 4))
                    context.stroke(line, with: .color(Theme.ash2.opacity(0.75)), lineWidth: 1)
                case .cbtMin:
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: trackTop + 2))
                    line.addLine(to: CGPoint(x: x, y: trackBottom - 2))
                    context.stroke(
                        line,
                        with: .color(Theme.ash2.opacity(0.8)),
                        style: StrokeStyle(lineWidth: 1, dash: [2, 2])
                    )
                    let dot = Path(ellipseIn: CGRect(x: x - 2.5, y: trackRect.midY - 2.5, width: 5, height: 5))
                    context.fill(dot, with: .color(Theme.coal))
                    context.stroke(dot, with: .color(Theme.ash2), lineWidth: 1)
                case .dlmo:
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: trackTop + 2))
                    line.addLine(to: CGPoint(x: x, y: trackBottom - 2))
                    context.stroke(line, with: .color(Theme.ember.opacity(0.9)), lineWidth: 1.5)
                    let midY = trackRect.midY
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: x, y: midY - 3.5))
                    diamond.addLine(to: CGPoint(x: x + 3.5, y: midY))
                    diamond.addLine(to: CGPoint(x: x, y: midY + 3.5))
                    diamond.addLine(to: CGPoint(x: x - 3.5, y: midY))
                    diamond.closeSubpath()
                    context.fill(diamond, with: .color(Theme.ember))
                case .now:
                    var cursor = Path()
                    cursor.move(to: CGPoint(x: x, y: trackTop - 4))
                    cursor.addLine(to: CGPoint(x: x, y: trackBottom + 4))
                    context.stroke(cursor, with: .color(Theme.ember), lineWidth: 1.5)
                    let cap = Path(ellipseIn: CGRect(x: x - 2.5, y: trackBottom + 1.5, width: 5, height: 5))
                    context.fill(cap, with: .color(Theme.ember))
                }
            }

            // Place marker labels across 2 non-overlapping rows above the track
            let placed = Self.placeLabels(
                markers: markers,
                xForHour: xForHour,
                bounds: plotLeft ... plotRight,
                measureWidth: { marker in
                    let resolved = context.resolve(
                        Text(marker.label)
                            .font(.system(size: 10, weight: marker.weight))
                    )
                    return resolved.measure(in: CGSize(width: 120, height: 16)).width
                }
            )

            let rowY: [CGFloat] = [9, 23]
            // Draw all leader lines first so text knockout pads cleanly break any passing Row-0 leader
            for item in placed {
                let y = rowY[item.row]
                var leader = Path()
                leader.move(to: CGPoint(x: item.trueX, y: trackTop))
                leader.addLine(to: CGPoint(x: item.trueX, y: y + 6))
                if abs(item.centerX - item.trueX) > 1.5 {
                    leader.addLine(to: CGPoint(x: item.centerX, y: y + 6))
                }
                context.stroke(
                    leader,
                    with: .color(item.marker.style == .now ? Theme.ember.opacity(0.65) : Theme.steel.opacity(0.8)),
                    lineWidth: Theme.hairline
                )
            }

            for item in placed {
                let y = rowY[item.row]
                let padRect = CGRect(
                    x: item.centerX - item.width / 2 - 2,
                    y: y - 6,
                    width: item.width + 4,
                    height: 12
                )
                context.fill(Path(roundedRect: padRect, cornerRadius: 2), with: .color(Theme.coal))

                let resolved = context.resolve(
                    Text(item.marker.label)
                        .font(.system(size: 10, weight: item.marker.weight))
                        .foregroundStyle(item.marker.color)
                )
                context.draw(resolved, at: CGPoint(x: item.centerX, y: y), anchor: .center)
            }
        }

        private static func placeLabels(
            markers: [TrackMarker],
            xForHour: (Double) -> CGFloat,
            bounds: ClosedRange<CGFloat>,
            measureWidth: (TrackMarker) -> CGFloat
        ) -> [PlacedLabel] {
            let minGap: CGFloat = 8
            let sorted = markers
                .map { marker -> (marker: TrackMarker, x: CGFloat, width: CGFloat) in
                    (marker, xForHour(marker.hour), max(16, measureWidth(marker)))
                }
                .sorted { $0.x < $1.x }

            var rows: [[PlacedLabel]] = [[], []]
            var rowRight: [CGFloat] = [-.greatestFiniteMagnitude, -.greatestFiniteMagnitude]

            for entry in sorted {
                let half = entry.width / 2
                let clampedCenter = min(bounds.upperBound - half, max(bounds.lowerBound + half, entry.x))
                let left = clampedCenter - half

                let chosenRow: Int
                if left >= rowRight[1] + minGap {
                    chosenRow = 1
                } else if left >= rowRight[0] + minGap {
                    chosenRow = 0
                } else {
                    chosenRow = rowRight[1] <= rowRight[0] ? 1 : 0
                }

                let placed = PlacedLabel(
                    marker: entry.marker,
                    trueX: entry.x,
                    centerX: clampedCenter,
                    width: entry.width,
                    row: chosenRow
                )
                rows[chosenRow].append(placed)
                rowRight[chosenRow] = max(rowRight[chosenRow] + minGap + entry.width, clampedCenter + half)
            }

            // Two-pass 1D non-overlap clamp within each row
            for rowIndex in rows.indices where !rows[rowIndex].isEmpty {
                var items = rows[rowIndex]
                // Forward pass: push right so left bounds and gaps hold
                for i in items.indices {
                    let half = items[i].width / 2
                    let minCenter: CGFloat
                    if i == 0 {
                        minCenter = bounds.lowerBound + half
                    } else {
                        minCenter = items[i - 1].centerX + items[i - 1].width / 2 + minGap + half
                    }
                    if items[i].centerX < minCenter {
                        items[i].centerX = minCenter
                    }
                }
                // Backward pass: pull left so right bounds and gaps hold
                for i in items.indices.reversed() {
                    let half = items[i].width / 2
                    let maxCenter: CGFloat
                    if i == items.count - 1 {
                        maxCenter = bounds.upperBound - half
                    } else {
                        maxCenter = items[i + 1].centerX - items[i + 1].width / 2 - minGap - half
                    }
                    if items[i].centerX > maxCenter {
                        items[i].centerX = maxCenter
                    }
                }
                rows[rowIndex] = items
            }

            return rows[0] + rows[1]
        }

        private var metricsRow: some View {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2),
                alignment: .leading,
                spacing: 8
            ) {
                sleepPressureWell
                lightScoreWell(title: "Morning light", score: snapshot.summary.morningLight)
                lightScoreWell(title: "Evening light", score: snapshot.summary.eveningLight)
                dlmoWell
            }
        }

        private var sleepPressureWell: some View {
            VStack(alignment: .leading, spacing: 3) {
                Text("Sleep pressure")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(1)

                Text("\(pressurePercent)%")
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ashInk)
                    .lineLimit(1)

                GeometryReader { proxy in
                    let bar = Capsule(style: .circular)
                    ZStack(alignment: .leading) {
                        bar
                            .fill(Theme.coalRaised)
                        bar
                            .fill(Theme.ember)
                            .frame(width: clampedPressure > 0 ? max(3, proxy.size.width * clampedPressure) : 0)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: clampedPressure)
                    }
                    .overlay(
                        bar.strokeBorder(Theme.steel, lineWidth: Theme.hairline)
                    )
                }
                .frame(height: 5)
                .padding(.top, 5)
                .padding(.bottom, 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
            .accessibilityElement(children: .combine)
        }

        private func lightScoreWell(title: String, score: Int?) -> some View {
            let isWithheldOnTravel = score == nil && snapshot.summary.prescription != nil
            let subtitle = score == nil ? (isWithheldOnTravel ? "Withheld on travel" : "< 30m logged") : "of 100"

            return VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(1)

                Text(score.map { "\($0)" } ?? "—")
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(score == nil ? Theme.ash2 : Theme.ashInk)
                    .lineLimit(1)
                    .accessibilityLabel(score.map { "\($0)" } ?? "No score yet")

                Text(subtitle)
                    .font(.system(size: 10, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
            .accessibilityElement(children: .combine)
        }

        private var dlmoWell: some View {
            let driftText = snapshot.dlmoDriftMinutesPerDay.map(Self.formatDrift)
            let highlightDrift = (snapshot.dlmoDriftMinutesPerDay.map { abs($0) >= 5 } ?? false)

            return VStack(alignment: .leading, spacing: 3) {
                Text("DLMO")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ash2)
                    .lineLimit(1)
                    .accessibilityLabel("Dim light melatonin onset")

                Text(dlmoClockText)
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ashInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Text(driftText ?? "Est. onset")
                    .font(.system(size: 10, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(highlightDrift ? Theme.ember : Theme.ash2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
            .accessibilityElement(children: .combine)
        }

        private var exposureStrip: some View {
            let observed = observedBuckets
            let peakMEDI = observed.map(\.meanMEDI).max() ?? 0
            let latestMEDI = observed.last?.meanMEDI ?? 0

            return VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Recent exposure")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Theme.ash2)
                    Spacer(minLength: 8)
                    if !observed.isEmpty {
                        Text("Peak \(Int(peakMEDI.rounded())) lx · \(observed.count)h")
                            .font(Theme.mono(10))
                            .monospacedDigit()
                            .foregroundStyle(Theme.ash2)
                            .accessibilityLabel("Peak \(Int(peakMEDI.rounded())) lux, \(observed.count) hours")
                    }
                }

                if observed.isEmpty {
                    HStack {
                        Text("Waiting for room light data")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Theme.ash2)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 36)
                } else {
                    Canvas { context, size in
                        drawExposureBars(context: &context, size: size, buckets: observed, peakMEDI: peakMEDI)
                    }
                    .frame(height: 48)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Hourly light exposure")
                    .accessibilityValue(
                        "\(observed.count) observed hours, latest \(Int(latestMEDI.rounded())) lux, peak \(Int(peakMEDI.rounded())) lux"
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.coal)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.steel, lineWidth: Theme.hairline)
            )
        }

        private func drawExposureBars(
            context: inout GraphicsContext,
            size: CGSize,
            buckets: [HourBucket],
            peakMEDI: Double
        ) {
            let rightLabelWidth: CGFloat = 40
            let plotWidth = max(1, size.width - rightLabelWidth)
            let topInset: CGFloat = 4
            let bottomInset: CGFloat = 2
            let plotHeight = max(1, size.height - topInset - bottomInset)
            let baselineY = topInset + plotHeight

            let maxScale = max(2500.0, peakMEDI)
            let logMax = log10(1.0 + maxScale)

            func normalizedHeight(_ medi: Double) -> CGFloat {
                let safe = medi.isFinite ? max(0, medi) : 0
                guard logMax > 0 else { return 0 }
                return CGFloat(min(1.0, log10(1.0 + safe) / logMax))
            }

            func yForMEDI(_ medi: Double) -> CGFloat {
                baselineY - normalizedHeight(medi) * plotHeight
            }

            // Baseline rule
            var base = Path()
            base.move(to: CGPoint(x: 0, y: baselineY))
            base.addLine(to: CGPoint(x: plotWidth, y: baselineY))
            context.stroke(base, with: .color(Theme.steel), lineWidth: Theme.hairline)

            // Reference lines at 10 lx (evening) and 250 lx (daytime)
            for (lux, label) in [(10.0, "10 lx"), (250.0, "250 lx")] {
                let y = yForMEDI(lux)
                var ref = Path()
                ref.move(to: CGPoint(x: 0, y: y))
                ref.addLine(to: CGPoint(x: plotWidth, y: y))
                context.stroke(
                    ref,
                    with: .color(Theme.steel.opacity(0.65)),
                    style: StrokeStyle(lineWidth: Theme.hairline, dash: [2, 3])
                )

                let resolved = context.resolve(
                    Text(label)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ash2)
                )
                context.draw(resolved, at: CGPoint(x: plotWidth + 5, y: y), anchor: .leading)
            }

            guard !buckets.isEmpty else { return }
            let count = buckets.count
            let gap: CGFloat = count > 72 ? 1.0 : 2.0
            let rawSlot = plotWidth / CGFloat(count)
            let barWidth = min(10.0, max(1.5, rawSlot - gap))
            let totalBarsWidth = CGFloat(count) * barWidth + CGFloat(max(0, count - 1)) * gap
            let startX = max(0, plotWidth - totalBarsWidth)

            for (index, bucket) in buckets.enumerated() {
                let h = max(bucket.meanMEDI > 0 ? 2 : 0, normalizedHeight(bucket.meanMEDI) * plotHeight)
                let x = startX + CGFloat(index) * (barWidth + gap)
                let rect = CGRect(x: x, y: baselineY - h, width: barWidth, height: h)

                let isEveningOrNight = bucket.phase == .evening || bucket.phase == .night
                let barColor: Color
                if isEveningOrNight && (bucket.meanMEDI > 10 || bucket.compliance < 0.99) {
                    barColor = Theme.ember
                } else if !isEveningOrNight && bucket.meanMEDI >= 250 {
                    barColor = Theme.ashInk.opacity(0.85)
                } else {
                    barColor = Theme.ash2.opacity(0.6)
                }

                let corner = min(1.5, barWidth / 2)
                context.fill(Path(roundedRect: rect, cornerRadius: corner), with: .color(barColor))
            }
        }

        // MARK: - Time & Span Helpers

        private static func normalizedHour(_ hour: Double) -> Double {
            guard hour.isFinite else { return 0 }
            let wrapped = hour.truncatingRemainder(dividingBy: 24.0)
            return wrapped < 0 ? wrapped + 24.0 : wrapped
        }

        private static func hourOfDay(_ date: Date, calendar: Calendar) -> Double {
            Schedule.minutes(in: date, calendar: calendar) / 60.0
        }

        private static func clockLabel(forHour hour: Double) -> String {
            ClockTime.from(fractionalMinutes: normalizedHour(hour) * 60.0).label
        }

        private static func formatDrift(_ minutesPerDay: Double) -> String {
            guard minutesPerDay.isFinite else { return "0 min/day" }
            let rounded = Int(minutesPerDay.rounded())
            if rounded == 0 {
                return "0 min/day"
            }
            return rounded > 0 ? "+\(rounded) min/day" : "−\(abs(rounded)) min/day"
        }

        private static func intervalLabel(_ interval: DateInterval, calendar: Calendar) -> String {
            let start = ClockTime.from(fractionalMinutes: Schedule.minutes(in: interval.start, calendar: calendar))
            let end = ClockTime.from(fractionalMinutes: Schedule.minutes(in: interval.end, calendar: calendar))
            return "\(start.label)–\(end.label)"
        }

        private static func wrappedSpan(from startHour: Double, to endHour: Double) -> [(Double, Double)] {
            let s = normalizedHour(startHour)
            let e = normalizedHour(endHour)
            guard abs(s - e) > 1e-6 else { return [] }
            if s < e {
                return [(s, e)]
            }
            return [(s, 24.0), (0.0, e)]
        }

        private static func hourSegments(for interval: DateInterval, calendar: Calendar) -> [(Double, Double)] {
            guard interval.duration > 60 else { return [] }
            if interval.duration >= 24 * 3600 {
                return [(0.0, 24.0)]
            }
            let startH = hourOfDay(interval.start, calendar: calendar)
            let endH = hourOfDay(interval.end, calendar: calendar)
            return wrappedSpan(from: startH, to: endH)
        }
    }
}

private extension CircadianPRCZone {
    var orbitLabel: String {
        switch self {
        case .phaseAdvance: return "Phase advance"
        case .deadZone: return "Midday steady"
        case .phaseDelay: return "Phase delay"
        }
    }
}
