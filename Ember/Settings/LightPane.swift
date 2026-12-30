import AppKit
import SwiftUI

/// The shape of the day, and when it happens.
struct LightPane: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look

    var body: some View {
        SettingsSection {
            CurveEditor().settingsRow()
            SettingsRow("Night light") {
                SettingsChoice(title: "Night light", values: NightStrength.allCases, selection: model.curve.strength, name: \.label) {
                    model.curve.use($0)
                }
            }
            SettingsRow("Fade speed") {
                SettingsChoice(title: "Fade speed", values: FadeSpeed.allCases, selection: model.fadeSpeed, name: \.label) {
                    model.fadeSpeed = $0
                }
            }
            if model.ambientSensor.lux != nil {
                SettingsToggle("Adjust to the light in the room", isOn: $model.usesRoomLight)
            }
        }
        SettingsSection("Sleep schedule") {
            times("Wake", $model.wake, "Bedtime", $model.bed)
            SettingsToggle("Different times on weekends", isOn: $model.weekend.enabled)
            if model.weekend.enabled {
                times("Weekend wake", $model.weekend.wake, "Weekend bedtime", $model.weekend.bed)
            }
        }
        SettingsSection("Evening") {
            SettingsRow("Starts") {
                Picker("Starts", selection: $model.curve.evening) {
                    Text("At sunset, or 3 hours before bed").tag(LightCurve.Evening.automatic)
                    Text("Around sunset").tag(LightCurve.Evening.sunset)
                    Text("At a set time").tag(LightCurve.Evening.clock)
                }
                .fixedSize()
            }
            switch model.curve.evening {
            case .automatic:
                EmptyView()
            case .sunset:
                SettingsRow("Offset") {
                    Text(CurveText.offset(model.curve.sunsetOffset)).monospacedDigit().accessibilityHidden(true)
                    Stepper("Offset", value: $model.curve.sunsetOffset, in: LightCurve.sunsetOffsetRange, step: 5)
                        .accessibilityValue(CurveText.offset(model.curve.sunsetOffset))
                }
            case .clock:
                TimeRow(title: "Time", time: Binding(
                    get: { ClockTime.from(minutes: model.curve.eveningClock) }, set: { model.curve.eveningClock = $0.minutes }
                ))
            }
            if model.curve.evening != .clock {
                HStack {
                    Text(sunLine).help(model.location.access == .allowed ? "" : "Estimated from your time zone")
                    Spacer(minLength: 12)
                    LocationButton()
                }
                .settingsRow()
            }
        }
    }

    private func times(_ first: String, _ wake: Binding<ClockTime>, _ second: String, _ bed: Binding<ClockTime>) -> some View {
        HStack(spacing: 0) {
            TimeRow(title: first, time: wake)
            TimeRow(title: second, time: bed)
        }
    }

    private var sunLine: String {
        guard let solar = model.solar else { return "No sunset today" }
        // Rounded the way the panel does it, or the two would be a minute apart.
        return "Sunset today at \(ClockTime.from(fractionalMinutes: Schedule.minutes(in: solar.sunset, calendar: .current)).label)"
    }
}

struct TimeRow: View {
    var title: String
    @Binding var time: ClockTime

    var body: some View {
        SettingsRow(title) {
            DatePicker(title, selection: Binding(
                get: { Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date() },
                set: {
                    let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                    time = ClockTime(hour: c.hour ?? 0, minute: c.minute ?? 0)
                }
            ), displayedComponents: .hourAndMinute)
                .datePickerStyle(.field).fixedSize()
                .accessibilityLabel(title)
        }
    }
}

struct LocationButton: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        switch model.location.access {
        case .unknown:
            Button("Use My Location") { model.location.request() }
        case .denied:
            Button("Location Settings…") { LocationService.openSettings() }
        case .unavailable:
            HStack(spacing: 8) {
                Button("Try Again") { model.location.request() }
                Button("Location Settings…") { LocationService.openSettings() }
            }
        case .asking, .locating:
            ProgressView().controlSize(.small).accessibilityLabel("Finding location")
        case .allowed:
            EmptyView()
        }
    }
}

enum CurveText {
    static func offset(_ minutes: Int) -> String {
        minutes == 0 ? "At sunset" : "\(abs(minutes)) minutes \(minutes < 0 ? "before" : "after") sunset"
    }

    static func percent(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }
}

// MARK: - Curve

/// The day's light as a graph. Its three handles are the evening's start, dusk and night. The screen shows the light
/// under a handle while it is held, and dragging anywhere else tries out another time.
struct CurveEditor: View {
    enum Measure: String, CaseIterable {
        case warmth = "Color", brightness = "Brightness"
    }

    enum Handle: String, CaseIterable, Identifiable {
        case evening = "Evening", dusk = "Dusk", night = "Night"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: AppModel
    @Environment(\.look) private var look
    @Environment(\.undoManager) private var undo
    @State private var measure = Measure.warmth
    @State private var held: Handle?
    @State private var before: LightCurve?
    @State private var scrubbed: Double?
    @FocusState private var focus: Handle?

    static let height: CGFloat = 200

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(readout).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                Spacer()
                SettingsChoice(title: "Graph", values: Measure.allCases, selection: measure, name: \.rawValue) { measure = $0 }
            }
            GeometryReader { proxy in
                let graph = CurveGraph(plan: model.state.plan, curve: model.curve, measure: measure, size: proxy.size)
                ZStack(alignment: .topLeading) {
                    // Redrawn once a minute, not with every light that is tried out.
                    CurveDrawing(graph: graph, look: look, now: nowElapsed.rounded())
                        .equatable()
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            let elapsed = graph.elapsed(x: value.location.x)
                            scrubbed = elapsed
                            preview(elapsed)
                        }.onEnded { _ in
                            scrubbed = nil
                            model.endScrub()
                        })
                        .accessibilityHidden(true)
                    ForEach(Handle.allCases) { handle in knob(handle, graph) }
                }
                .coordinateSpace(name: "graph")
            }
            .frame(height: Self.height)
        }
        .padding(.vertical, 6)
    }

    private func knob(_ handle: Handle, _ graph: CurveGraph) -> some View {
        let point = graph.point(elapsed: elapsed(of: handle))
        return Circle()
            .fill(handle == held ? look.ink : look.raised)
            .overlay(Circle().strokeBorder(look.ink, lineWidth: 1.5))
            .overlay(Circle().stroke(look.ink, lineWidth: focus == handle ? 2 : 0).padding(-4))
            .frame(width: 16, height: 16)
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .focusable().focused($focus, equals: handle).focusEffectDisabled()
            .onArrowKeys { key in
                switch key {
                case .leftArrow: nudge(handle, minutes: -5)
                case .rightArrow: nudge(handle, minutes: 5)
                case .upArrow: nudge(handle, steps: 1)
                default: nudge(handle, steps: -1)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(handle == .evening ? "Evening start" : "\(handle.rawValue) \(measure == .warmth ? "warmth" : "brightness")")
            .accessibilityValue(handle == .evening ? clock(elapsed(of: .evening)) : value(at: elapsed(of: handle)))
            .accessibilityAddTraits(.allowsDirectInteraction)
            .accessibilityAdjustableAction { direction in
                let up = direction == .increment
                if handle == .evening { nudge(handle, minutes: up ? 5 : -5) } else { nudge(handle, steps: up ? 1 : -1) }
            }
            .position(point)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("graph")).onChanged { value in
                if before == nil {
                    before = model.curve
                }
                held = handle
                move(handle, to: value.location, in: graph)
                preview(elapsed(of: handle))
            }.onEnded { _ in
                held = nil
                model.endScrub()
                registerUndo()
            })
    }

    // MARK: Reading

    private var plan: DayPlan { model.state.plan }

    private var nowElapsed: Double {
        Schedule.minutesBetween(Double(plan.wake.minutes), Schedule.minutes(in: model.now, calendar: .current))
    }

    private var sunsetElapsed: Double? {
        model.solar.map { Schedule.minutesBetween(Double(plan.wake.minutes), Schedule.minutes(in: $0.sunset, calendar: .current)) }
    }

    private var readout: String {
        if let held = held ?? focus {
            return "\(held.rawValue), \(clock(elapsed(of: held))), \(value(at: elapsed(of: held)))"
        }
        if let scrubbed {
            return "\(clock(scrubbed)), \(value(at: scrubbed))"
        }
        return "Now, \(value(at: nowElapsed))"
    }

    private func value(at elapsed: Double) -> String {
        let state = Schedule.state(elapsed: elapsed, plan: plan, curve: model.curve)
        return measure == .warmth ? ControlFormat.kelvin((state.kelvin / 10).rounded() * 10) : CurveText.percent(state.dim)
    }

    private func clock(_ elapsed: Double) -> String {
        ClockTime.from(fractionalMinutes: Double(plan.wake.minutes) + elapsed).label
    }

    private func elapsed(of handle: Handle) -> Double {
        switch handle {
        case .evening: return plan.eveningStartMinutes
        case .dusk: return plan.duskEndMinutes
        case .night: return plan.awakeMinutes
        }
    }

    private func preview(_ elapsed: Double) {
        model.scrub(to: elapsed / max(1, plan.awakeMinutes))
    }

    // MARK: Changing

    private func move(_ handle: Handle, to point: CGPoint, in graph: CurveGraph) {
        var curve = model.curve
        let minutes = (graph.elapsed(x: point.x) / 5).rounded() * 5
        if handle == .evening {
            startEvening(at: minutes, &curve)
        } else {
            if handle == .dusk {
                curve.duskMinutes = Int((minutes - plan.eveningStartMinutes).rounded())
            }
            set(graph.level(y: point.y), for: handle, &curve)
        }
        apply(curve)
    }

    private func nudge(_ handle: Handle, minutes: Double = 0, steps: Double = 0) {
        let old = model.curve
        var curve = old
        switch handle {
        case .evening where minutes != 0:
            startEvening(at: plan.eveningStartMinutes + minutes, &curve)
        case .dusk where minutes != 0:
            curve.duskMinutes += Int(minutes)
        case .dusk, .night:
            guard steps != 0 else { return }
            let kelvin = handle == .dusk ? curve.duskKelvin : curve.nightKelvin
            let dim = handle == .dusk ? curve.duskDim : curve.nightDim
            set(measure == .warmth ? 1 - Warmth.fraction(kelvin: kelvin + 50 * steps) : (dim + 0.01 * steps - LightCurve.dimmest) / (1 - LightCurve.dimmest),
                for: handle, &curve)
        case .evening:
            return
        }
        apply(curve)
        before = old
        registerUndo()
    }

    /// `level` runs from 1, daylight, down to 0, the warmest or dimmest.
    private func set(_ level: Double, for handle: Handle, _ curve: inout LightCurve) {
        if measure == .warmth {
            let kelvin = (Warmth.kelvin(fraction: 1 - level) / 50).rounded() * 50
            if handle == .dusk {
                curve.duskKelvin = kelvin
                // Night is never cooler than dusk, so it goes along.
                curve.nightKelvin = min(curve.nightKelvin, kelvin)
            } else {
                curve.nightKelvin = kelvin
            }
        } else {
            let dim = ((LightCurve.dimmest + level * (1 - LightCurve.dimmest)) * 100).rounded() / 100
            if handle == .dusk {
                curve.duskDim = dim
                curve.nightDim = min(curve.nightDim, dim)
            } else {
                curve.nightDim = dim
            }
        }
    }

    private func startEvening(at minutes: Double, _ curve: inout LightCurve) {
        // As the plan will have it, so the handle stops where the evening does.
        let minutes = min(plan.awakeMinutes - Double(Schedule.minimumEveningRamp), max(plan.morningEndMinutes, minutes))
        if curve.evening == .sunset, let sunsetElapsed {
            curve.sunsetOffset = Int(((minutes - sunsetElapsed) / 5).rounded()) * 5
        } else {
            curve.evening = .clock
            curve.eveningClock = ClockTime.from(fractionalMinutes: Double(plan.wake.minutes) + minutes).minutes
        }
    }

    private func apply(_ curve: LightCurve) {
        if curve.valid != model.curve {
            model.curve = curve
        }
    }

    private func registerUndo() {
        guard let old = before else { return }
        before = nil
        Self.registerUndo(to: old, on: model, with: undo)
    }

    private static func registerUndo(to old: LightCurve, on model: AppModel, with undo: UndoManager?) {
        guard old != model.curve else { return }
        undo?.registerUndo(withTarget: model) { [weak undo] model in
            MainActor.assumeIsolated {
                let current = model.curve
                model.curve = old
                registerUndo(to: current, on: model, with: undo)
            }
        }
        undo?.setActionName("Change Light")
    }
}

/// Where things are on the graph. Left is waking up, right the next time.
struct CurveGraph: Equatable {
    static let axis: CGFloat = 22
    static let inset: CGFloat = 10

    var plan: DayPlan
    var curve: LightCurve
    var measure: CurveEditor.Measure
    var size: CGSize

    var plot: CGFloat { max(1, size.height - Self.axis - Self.inset * 2) }

    func x(elapsed: Double) -> CGFloat { CGFloat(elapsed / 1440) * size.width }

    func elapsed(x: CGFloat) -> Double { min(1439, max(0, Double(x / max(1, size.width)) * 1440)) }

    func level(y: CGFloat) -> Double { 1 - min(1, max(0, Double((y - Self.inset) / plot))) }

    func level(_ state: LightState) -> Double {
        measure == .warmth ? 1 - Warmth.fraction(kelvin: state.kelvin) : (state.dim - LightCurve.dimmest) / (1 - LightCurve.dimmest)
    }

    func state(elapsed: Double) -> LightState { Schedule.state(elapsed: elapsed, plan: plan, curve: curve) }

    func point(elapsed: Double) -> CGPoint {
        CGPoint(x: x(elapsed: elapsed), y: Self.inset + plot * CGFloat(1 - level(state(elapsed: elapsed))))
    }
}

private struct CurveDrawing: View, Equatable {
    var graph: CurveGraph
    var look: Look
    var now: Double

    var body: some View {
        Canvas { context, size in
            let floor = size.height - CurveGraph.axis
            var line = Path(), stops: [Gradient.Stop] = []
            for step in 0 ... 288 {
                let elapsed = min(1439.99, Double(step) * 5)
                let point = graph.point(elapsed: elapsed)
                if step == 0 { line.move(to: point) } else { line.addLine(to: point) }
                if step % 4 == 0 {
                    let state = graph.state(elapsed: elapsed)
                    stops.append(.init(color: DisplayWhite.color(kelvin: state.kelvin, dim: state.dim), location: Double(step) / 288))
                }
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width, y: floor))
            area.addLine(to: CGPoint(x: 0, y: floor))
            area.closeSubpath()
            // The screen's own white at every hour, thinning out below so a whole day of it doesn't glare.
            context.drawLayer { layer in
                layer.fill(area, with: .linearGradient(Gradient(stops: stops), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                layer.blendMode = .destinationIn
                layer.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                    Gradient(colors: [.black.opacity(0.8), .black.opacity(0.06)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: floor)
                ))
            }
            context.stroke(line, with: .color(look.ink), lineWidth: 1.5)

            let wake = Double(graph.plan.wake.minutes)
            for hour in stride(from: 0, to: 24, by: 3) {
                let x = graph.x(elapsed: Schedule.minutesBetween(wake, Double(hour) * 60))
                guard x > 16, x < size.width - 16 else { continue }
                let name = "\(hour % 12 == 0 ? 12 : hour % 12) \(hour < 12 ? "AM" : "PM")"
                context.draw(Text(name).font(.system(size: 11)).foregroundStyle(look.quiet), at: CGPoint(x: x, y: size.height - 7))
            }
            let x = graph.x(elapsed: now)
            context.fill(Path(CGRect(x: x - 0.5, y: 0, width: 1, height: floor)), with: .color(look.quiet))
        }
    }
}

/// White at a temperature, without the extra blue cut the display gets: on a chart that reads as mustard.
enum DisplayWhite {
    static func color(kelvin: Double, dim: Double) -> Color {
        let gains = Temperature.gains(kelvin: kelvin)
        return Color(.sRGB, red: gains.r * dim, green: gains.g * dim, blue: gains.b * dim)
    }
}
