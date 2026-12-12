import Combine
import Foundation

struct WeekendSchedule: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var wakeMinutes: Int = 8 * 60 + 30
    var bedMinutes: Int = 24 * 60

    var wake: ClockTime {
        get { ClockTime.from(minutes: wakeMinutes) }
        set { wakeMinutes = newValue.minutes }
    }

    var bed: ClockTime {
        get { ClockTime.from(minutes: bedMinutes) }
        set { bedMinutes = newValue.minutes }
    }

    func effectiveTimes(
        on date: Date,
        weekdayWake: ClockTime,
        weekdayBed: ClockTime,
        calendar: Calendar = .current
    ) -> (wake: ClockTime, bed: ClockTime) {
        guard enabled, calendar.isDateInWeekend(date) else {
            return (weekdayWake, weekdayBed)
        }
        return (wake, bed)
    }
}

struct TravelShiftPlan: Codable, Equatable, Sendable {
    var destinationName: String
    var offsetHours: Double
    var startDate: Date
    var maxDailyShiftHours: Double = 1.5

    init(
        destinationName: String,
        offsetHours: Double,
        startDate: Date = Date(),
        maxDailyShiftHours: Double = 1.5
    ) {
        self.destinationName = destinationName
        self.offsetHours = min(12, max(-12, offsetHours))
        self.startDate = startDate
        self.maxDailyShiftHours = max(0.25, maxDailyShiftHours)
    }

    var totalDays: Int {
        let clampedOffset = min(12, max(-12, offsetHours))
        let step = max(0.25, maxDailyShiftHours)
        return max(1, Int(ceil(abs(clampedOffset) / step)))
    }

    /// Minutes to shift wake/bed toward the destination on `date`, stepping by at most
    /// `maxDailyShiftHours` each day and converging to 0 once `daysElapsed >= totalDays`.
    func shiftMinutes(on date: Date, calendar: Calendar = .current) -> Int {
        let elapsed = daysElapsed(on: date, calendar: calendar)
        guard elapsed < totalDays else { return 0 }
        let clampedOffset = min(12, max(-12, offsetHours))
        let step = max(0.25, maxDailyShiftHours)
        let remainingHours = max(0, abs(clampedOffset) - Double(elapsed) * step)
        let signedHours = clampedOffset >= 0 ? remainingHours : -remainingHours
        return Int((signedHours * 60).rounded())
    }

    /// 1-based current day of the plan, capped at `totalDays` once complete.
    func dayIndex(on date: Date, calendar: Calendar = .current) -> Int {
        let elapsed = daysElapsed(on: date, calendar: calendar)
        return min(totalDays, max(1, elapsed + 1))
    }

    func isComplete(on date: Date, calendar: Calendar = .current) -> Bool {
        daysElapsed(on: date, calendar: calendar) >= totalDays
    }

    func adjustedTimes(
        on date: Date,
        wake: ClockTime,
        bed: ClockTime,
        calendar: Calendar = .current
    ) -> (wake: ClockTime, bed: ClockTime) {
        let delta = shiftMinutes(on: date, calendar: calendar)
        return (wake.stepped(by: delta), bed.stepped(by: delta))
    }

    private func daysElapsed(on date: Date, calendar: Calendar) -> Int {
        let startDay = calendar.startOfDay(for: startDate)
        let currentDay = calendar.startOfDay(for: date)
        return max(0, calendar.dateComponents([.day], from: startDay, to: currentDay).day ?? 0)
    }
}

enum WindDownCue {
    /// Returns remaining minutes before bedtime when `0 < awake - elapsed <= 30`, else `nil`.
    static func minutesBeforeBed(elapsed: Double, plan: DayPlan) -> Int? {
        guard !plan.tooShort else { return nil }
        let remaining = plan.awakeMinutes - elapsed
        guard remaining > 1e-9, remaining <= 30 else { return nil }
        let minutes = Schedule.remainingMinutes(remaining)
        return minutes > 0 ? minutes : nil
    }

    /// True within the first 5 seconds of bedtime (`0 <= elapsed - awake <= 5.0 / 60.0`)
    /// so Ember can optionally perform a gentle candle-breath dip.
    static func isBedtimeBreathWindow(elapsed: Double, plan: DayPlan) -> Bool {
        guard !plan.tooShort else { return false }
        let pastBed = elapsed - plan.awakeMinutes
        return pastBed >= -1e-9 && pastBed <= 5.0 / 60.0 + 1e-9
    }
}

/// Three slow candle breaths at bedtime, each shallower than the last. Multiplies brightness only.
struct CandleBreathWave: Equatable, Sendable {
    static let bedtime = CandleBreathWave()

    var cycleSeconds = 6.0
    /// How far each breath dims, as a fraction of the light on screen.
    var dips = [0.14, 0.11, 0.08]
    /// Part of each cycle spent dimming. The return is slower than the dip.
    var fallFraction = 0.42

    var duration: TimeInterval {
        cycleSeconds * Double(dips.count)
    }

    /// 1 outside the wave. Speed and acceleration are zero at the top and bottom of every breath.
    func brightness(at time: TimeInterval) -> Double {
        guard !dips.isEmpty, cycleSeconds > 0,
              time.isFinite, time > 0, time < duration,
              fallFraction > 0.01, fallFraction < 0.99
        else { return 1 }
        // `time` just under `duration` can divide to a whole `dips.count`.
        let cycle = min(dips.count - 1, max(0, Int(time / cycleSeconds)))
        let u = time / cycleSeconds - Double(cycle)
        let depth = u < fallFraction
            ? Schedule.ease(u / fallFraction)
            : 1 - Schedule.ease((u - fallFraction) / (1 - fallFraction))
        return 1 - dips[cycle] * depth
    }
}

@MainActor
final class CircadianRhythm: ObservableObject {
    @Published var weekend: WeekendSchedule {
        didSet { persist(weekend, forKey: Keys.weekend) }
    }

    @Published var travelPlan: TravelShiftPlan? {
        didSet { persist(travelPlan, forKey: Keys.travelPlan) }
    }

    @Published var windDownCueEnabled: Bool {
        didSet { defaults.set(windDownCueEnabled, forKey: Keys.windDownCueEnabled) }
    }

    @Published private(set) var detectedTimezoneJumpHours: Double? = nil

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        weekend = Self.load(WeekendSchedule.self, from: defaults, forKey: Keys.weekend) ?? WeekendSchedule()
        travelPlan = Self.load(TravelShiftPlan.self, from: defaults, forKey: Keys.travelPlan)
        windDownCueEnabled = defaults.object(forKey: Keys.windDownCueEnabled) as? Bool ?? true
    }

    func checkTimezoneJump(current: TimeZone = .current) {
        let currentOffset = current.secondsFromGMT()
        guard let savedOffset = defaults.object(forKey: Keys.homeTimezoneOffsetSeconds) as? Int else {
            defaults.set(currentOffset, forKey: Keys.homeTimezoneOffsetSeconds)
            detectedTimezoneJumpHours = nil
            return
        }
        let rawDelta = Double(currentOffset - savedOffset) / 3600.0
        let deltaHours = rawDelta >= 12 ? rawDelta - 24 : (rawDelta < -12 ? rawDelta + 24 : rawDelta)
        if abs(deltaHours) >= 2.0 {
            detectedTimezoneJumpHours = deltaHours
        } else {
            detectedTimezoneJumpHours = nil
        }
    }

    func startTravelShift(destination: String, offsetHours: Double, startDate: Date = Date()) {
        travelPlan = TravelShiftPlan(
            destinationName: destination,
            offsetHours: offsetHours,
            startDate: startDate
        )
        detectedTimezoneJumpHours = nil
        defaults.set(TimeZone.current.secondsFromGMT(), forKey: Keys.homeTimezoneOffsetSeconds)
    }

    func clearTravelShift() {
        travelPlan = nil
        detectedTimezoneJumpHours = nil
    }

    func effectiveSchedule(
        on date: Date,
        weekdayWake: ClockTime,
        weekdayBed: ClockTime,
        calendar: Calendar = .current
    ) -> (wake: ClockTime, bed: ClockTime) {
        let base = weekend.effectiveTimes(
            on: date,
            weekdayWake: weekdayWake,
            weekdayBed: weekdayBed,
            calendar: calendar
        )
        guard let travelPlan else {
            return base
        }
        return travelPlan.adjustedTimes(on: date, wake: base.wake, bed: base.bed, calendar: calendar)
    }

    private func persist<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(_ type: T.Type, from defaults: UserDefaults, forKey key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private enum Keys {
        static let weekend = "ember.rhythm.weekend"
        static let travelPlan = "ember.rhythm.travelPlan"
        static let windDownCueEnabled = "ember.rhythm.windDownCueEnabled"
        static let homeTimezoneOffsetSeconds = "ember.rhythm.homeTimezoneOffsetSeconds"
    }
}
