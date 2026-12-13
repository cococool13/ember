import SwiftUI

struct RhythmControlPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ControlPane {
            TravelOfferCard(rhythm: model.rhythm)
            SleepTimesCard(rhythm: model.rhythm, wake: $model.wake, bed: $model.bed, strength: $model.strength)
            circadianOrbitSlot
            WindDownCard(rhythm: model.rhythm, isBreathing: model.isBreathing) { model.previewCandleBreath() }
            TravelCard(rhythm: model.rhythm, wake: model.wake, bed: model.bed)
        }
    }

    /// Precision 24-hour circadian orbit and exposure ledger instrument.
    private var circadianOrbitSlot: some View {
        TimelineView(.periodic(from: .now, by: 600)) { timeline in
            CircadianOrbitView(model: model, now: timeline.date)
        }
    }
}

// MARK: - Schedule

private struct SleepTimesCard: View {
    @ObservedObject var rhythm: CircadianRhythm
    @Binding var wake: ClockTime
    @Binding var bed: ClockTime
    @Binding var strength: NightStrength

    var body: some View {
        CoalCard(rhythm.weekend.enabled ? "Weekdays" : "Every day") {
            HStack(spacing: 12) {
                ClockField(title: "Wake", symbol: "sunrise", time: $wake)
                ClockField(title: "Bedtime", symbol: "moon", time: $bed)
            }
            ControlRule()
            ControlToggle("Different times on weekends", isOn: $rhythm.weekend.enabled)
            if rhythm.weekend.enabled {
                HStack(spacing: 12) {
                    ClockField(title: "Weekend wake", symbol: "sunrise", time: $rhythm.weekend.wake)
                    ClockField(title: "Weekend bedtime", symbol: "moon", time: $rhythm.weekend.bed)
                }
            }
            ControlRule()
            VStack(alignment: .leading, spacing: 8) {
                Text("Night light")
                    .font(.system(size: 13))
                    .accessibilityHidden(true)
                ControlSegments(name: "Night light", options: NightStrength.allCases, selection: $strength, label: \.label)
            }
        }
    }
}

private struct WindDownCard: View {
    @ObservedObject var rhythm: CircadianRhythm
    var isBreathing: Bool
    var preview: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let wave = CandleBreathWave.bedtime
        CoalCard("Wind-down") {
            ControlToggle(
                "Candle breath at bedtime",
                caption: reduceMotion
                    ? "Reduce Motion is on, so bedtime shows a short note instead."
                    : "The screen dims and recovers \(wave.dips.count) times over \(Int(wave.duration)) seconds.",
                status: isBreathing ? "Breathing" : nil,
                isOn: $rhythm.windDownCueEnabled
            )
        } accessory: {
            Button("Preview breath", action: preview)
                .buttonStyle(ControlPillStyle())
                .disabled(isBreathing || reduceMotion)
        }
    }
}

// MARK: - Travel

/// The offer to adapt after the Mac's clock moved to another time zone. A trip under way doesn't hide it: the flight home
/// needs a plan of its own.
struct TravelOffer: Equatable {
    /// Hours from the last time zone to this one.
    var hours: Double
    /// Hours from the usual times here to the ones lived now, where the new plan starts. Not `hours` when the last trip's plan
    /// still had some way to go.
    var shift: Double
    var place: String
    /// The trip this one would replace.
    var replaces: String?

    @MainActor
    init?(_ rhythm: CircadianRhythm, zone: TimeZone = .current, now: Date = Date()) {
        guard let jump = rhythm.detectedTimezoneJumpHours, abs(jump) >= 1 else { return nil }
        (hours, shift) = (jump, jump)
        place = Self.place(in: zone)
        guard let plan = rhythm.travelPlan else { return }
        replaces = plan.destinationName
        // A plan with the same offset was entered ahead of this very flight.
        guard plan.offsetHours != jump else { return }
        shift += Double(plan.shiftMinutes(on: now)) / 60
        if abs(shift) > 12 {
            shift += shift > 0 ? -24 : 24
        }
    }

    /// The usual times fit here again, as after a day trip.
    var isBackToNormal: Bool {
        abs(shift) < 0.25
    }

    /// "America/New_York" is New York. Zones without a city, such as GMT+2, keep their own name.
    static func place(in zone: TimeZone) -> String {
        let parts = zone.identifier.split(separator: "/")
        guard parts.count > 1, let city = parts.last, parts.first != "Etc" else {
            return zone.abbreviation() ?? zone.identifier
        }
        return city.replacingOccurrences(of: "_", with: " ")
    }
}

extension CircadianRhythm {
    func accept(_ offer: TravelOffer, now: Date = Date()) {
        // Takes note of the new time zone too, so this comes first even with nothing left to shift.
        startTravelShift(destination: offer.place, offsetHours: offer.shift, startDate: now)
        if offer.isBackToNormal {
            travelPlan = nil
        }
    }
}

private struct TravelOfferCard: View {
    @ObservedObject var rhythm: CircadianRhythm

    var body: some View {
        if let offer = TravelOffer(rhythm) {
            CoalCard("New time zone") {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(offer.place), \(ControlFormat.hourOffset(offer.hours))")
                            .font(.system(size: 13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Theme.ember)
                        ControlNote(note(for: offer))
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button("Keep my times") { rhythm.dismissTravelOffer() }
                            .buttonStyle(ControlPillStyle())
                            .accessibilityLabel("Keep current sleep times")
                        Button("Adapt") { rhythm.accept(offer) }
                            .buttonStyle(ControlPillStyle(isPrimary: true))
                            .accessibilityLabel("Adapt to \(offer.place)")
                    }
                }
                .coalWell(edge: Theme.ember)
            }
        }
    }

    private func note(for offer: TravelOffer) -> String {
        if offer.isBackToNormal {
            return "Your usual times fit here again." + (offer.replaces.map { " Ends the \($0) plan." } ?? "")
        }
        return "Moves wake and bedtime to local time over \(TravelShiftPlan.days(for: offer.shift))."
            + (offer.replaces.map { " Replaces the \($0) plan." } ?? "")
    }
}

private extension TravelShiftPlan {
    /// "1 day", "4 days".
    static func days(for offsetHours: Double) -> String {
        let days = TravelShiftPlan(destinationName: "", offsetHours: offsetHours).totalDays
        return "\(days) \(days == 1 ? "day" : "days")"
    }
}

private struct TravelCard: View {
    @ObservedObject var rhythm: CircadianRhythm
    var wake: ClockTime
    var bed: ClockTime

    var body: some View {
        CoalCard("Travel") {
            if let plan = rhythm.travelPlan {
                let now = Date()
                let today = rhythm.effectiveSchedule(on: now, weekdayWake: wake, weekdayBed: bed)
                TravelProgress(
                    plan: plan,
                    day: plan.dayIndex(on: now),
                    isDone: plan.isComplete(on: now),
                    today: "Today: wake \(today.wake.label), bed \(today.bed.label)."
                )
            } else {
                TravelForm { rhythm.startTravelShift(destination: $0, offsetHours: $1) }
            }
        } accessory: {
            if rhythm.travelPlan != nil {
                // `clearTravelShift` would drop the offer for a new time zone along with the plan.
                Button("End plan") { rhythm.travelPlan = nil }
                    .buttonStyle(ControlPillStyle())
            }
        }
    }
}

private struct TravelProgress: View {
    var plan: TravelShiftPlan
    var day: Int
    var isDone: Bool
    var today: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(plan.destinationName.isEmpty ? "Trip" : plan.destinationName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(ControlFormat.hourOffset(plan.offsetHours))
                    .font(Theme.mono(12))
                    .foregroundStyle(Theme.ember)
            }
            ControlMeter(progress: isDone ? 1 : Double(day) / Double(plan.totalDays))
                .accessibilityHidden(true)
            ControlNote(isDone ? "Wake and bedtime are back to your usual times." : "Day \(day) of \(plan.totalDays). \(today)")
        }
        .coalWell()
    }
}

private struct TravelForm: View {
    var start: (_ destination: String, _ offsetHours: Double) -> Void
    @State private var destination = ""
    @State private var hours = 0.0

    var body: some View {
        ControlField(label: "Destination", text: $destination, prompt: "Tokyo")
        ControlSlider(
            title: "Time difference",
            value: $hours,
            range: -12 ... 12,
            step: 0.5,
            neutral: 0,
            reading: ControlFormat.hourOffset(hours),
            ends: ("Behind home", "Ahead of home")
        )
        HStack(spacing: 8) {
            ControlNote(note)
            Spacer(minLength: 8)
            Button("Start plan") {
                let name = destination.trimmingCharacters(in: .whitespacesAndNewlines)
                start(name.isEmpty ? "Trip" : name, hours)
            }
            .buttonStyle(ControlPillStyle(isPrimary: true))
            .disabled(hours == 0)
        }
    }

    /// The plan starts with the whole difference. At home, that would be the middle of the night by day.
    private var note: String {
        let pace = hours == 0 ? "a little each day" : "over \(TravelShiftPlan.days(for: hours))"
        return "Start it once you land and this Mac shows the local time. Wake and bedtime then move \(pace)."
    }
}
