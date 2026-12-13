import Foundation

// MARK: - Process S

/// Homeostatic sleep pressure in 0...1 (two-process model, Daan, Beersma & Borbély 1984).
struct SleepPressure: Codable, Equatable, Sendable {
    static let riseHours = 18.2
    static let fallHours = 4.2

    var level: Double

    /// The repeating value for a regular day, so a new ledger starts without a transient.
    static func habitual(hoursAwake: Double, hoursSinceWake: Double) -> SleepPressure {
        let a = exp(-hoursAwake / riseHours)
        let b = exp(-(24 - hoursAwake) / fallHours)
        let atWake = SleepPressure(level: b * (1 - a) / (1 - a * b))
        let awake = min(hoursSinceWake, hoursAwake)
        return atWake.advanced(hours: awake, awake: true)
            .advanced(hours: max(0, hoursSinceWake - hoursAwake), awake: false)
    }

    func advanced(hours: Double, awake: Bool) -> SleepPressure {
        guard hours > 0, hours.isFinite else { return self }
        return SleepPressure(level: awake
            ? 1 - (1 - level) * exp(-hours / Self.riseHours)
            : level * exp(-hours / Self.fallHours))
    }
}

// MARK: - Inputs

/// Light in force from one tick until the next.
struct LightSample: Equatable, Sendable {
    enum Window: Sendable { case morning, evening }

    /// Estimated m-EDI at the eye, room plus screen.
    var medi: Double
    /// Strongest display's white glare after Ember's dim, 0...1.
    var glare: Double
    /// `MelanopicThermostat.ceilingMEDI` in force.
    var ceiling: Double
    var phase: Phase
    /// Whether someone is up, as far as Ember can tell.
    var isAwake: Bool
    /// The ledger sets these two from the habit while it holds the sample. Callers can leave them out.
    var window: Window? = nil
    var day = 0

    /// Brought into range, or nil when there is no reading at all. A single infinity in a bucket would make
    /// `JSONEncoder` refuse the whole ledger until that hour aged out.
    var sanitized: LightSample? {
        guard medi.isFinite else { return nil }
        var sample = self
        sample.medi = min(200_000, max(0, medi))
        sample.glare = glare.isNaN ? 0 : min(1, max(0, glare))
        sample.ceiling = ceiling.isNaN ? 0 : min(100_000, max(0, ceiling))
        return sample
    }
}

/// What Ember assumes for hours it did not see: daylight, a dim evening, a dark night.
struct LightHabit: Equatable, Sendable {
    static let dayMEDI = 150.0
    static let eveningMEDI = 8.0
    /// Up this close to the usual wake time, the day has started early. The evening hasn't run late.
    static let earlyStartMinutes = 120.0

    var wake: ClockTime
    var bed: ClockTime
    var calendar: Calendar

    /// 0 when wake and bed are the same time: such a schedule has no day.
    var awakeMinutes: Double {
        Schedule.minutesBetween(Double(wake.minutes), Double(bed.minutes))
    }

    /// Minutes on the wall clock since the last usual wake time, 0..<1440.
    func elapsed(at date: Date) -> Double {
        Schedule.minutesBetween(Double(wake.minutes), Schedule.minutes(in: date, calendar: calendar))
    }

    func isAwake(at date: Date) -> Bool {
        isAwake(elapsed: elapsed(at: date))
    }

    func medi(at date: Date) -> Double {
        medi(elapsed: elapsed(at: date))
    }

    /// The scored window `date` falls in for someone who is up. Past bedtime it is still evening, until the early start of
    /// the next day.
    func window(at date: Date, isAwake: Bool) -> LightSample.Window? {
        window(elapsed: elapsed(at: date), isAwake: isAwake)
    }

    /// Local date of the wake that started this day, as yyyymmdd. Read off the wall clock: on the day of a clock change,
    /// counting back real time can land on the day before.
    func day(at date: Date) -> Int {
        let c = calendar.dateComponents([.year, .month, .day], from: midnight(of: date))
        return (c.year ?? 0) * 10000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }

    /// Midnight at the start of that date.
    fileprivate func midnight(of date: Date) -> Date {
        let isBeforeWake = Schedule.minutes(in: date, calendar: calendar) < Double(wake.minutes)
        let midnight = calendar.startOfDay(for: date)
        return isBeforeWake ? calendar.date(byAdding: .day, value: -1, to: midnight) ?? midnight : midnight
    }

    /// The wake time on the date that starts at `midnight`.
    fileprivate func wakes(on midnight: Date) -> Date? {
        calendar.date(bySettingHour: wake.hour, minute: wake.minute, second: 0, of: midnight)
    }

    fileprivate func isAwake(elapsed: Double) -> Bool {
        elapsed < awakeMinutes
    }

    fileprivate func medi(elapsed: Double) -> Double {
        if elapsed >= awakeMinutes { return 0 }
        return elapsed >= awakeMinutes - CircadianLedger.windowMinutes ? Self.eveningMEDI : Self.dayMEDI
    }

    fileprivate func window(elapsed: Double, isAwake: Bool) -> LightSample.Window? {
        guard isAwake, awakeMinutes > 0 else { return nil }
        if elapsed < CircadianLedger.windowMinutes { return .morning }
        if elapsed >= awakeMinutes, elapsed >= 1440 - Self.earlyStartMinutes { return nil }
        return elapsed >= awakeMinutes - CircadianLedger.windowMinutes ? .evening : nil
    }

    /// Minutes from `elapsed` until any of the answers above changes. Never less than 0.01.
    fileprivate func minutesUntilChange(after elapsed: Double) -> Double {
        let window = CircadianLedger.windowMinutes
        var next = 1440.0
        for change in [window, awakeMinutes - window, awakeMinutes, 1440 - Self.earlyStartMinutes]
            where change > elapsed + 0.01 && change < next
        {
            next = change
        }
        return max(0.01, next - elapsed)
    }
}

// MARK: - Record

/// Time spent in a scored window, and how much of it was well lit.
struct LightCredit: Codable, Equatable, Sendable {
    /// The day it counts toward. An hour with the wake time inside it belongs to two.
    var day = 0
    var seconds = 0.0
    var earned = 0.0

    mutating func add(_ credit: Double, for duration: Double, day: Int) {
        self.day = day
        seconds += duration
        earned += min(1, max(0, credit)) * duration
    }
}

/// One observed hour. Stores sums, so adding time in any split gives the same result.
struct HourBucket: Codable, Equatable, Sendable, Identifiable {
    /// Whole hours since 1970 UTC: daylight saving and travel never split or merge a bucket.
    var hour: Int
    /// The day the hour began in. See `LightHabit.day(at:)`.
    var day: Int
    var phase: Phase
    var seconds = 0.0
    var mediSeconds = 0.0
    var peakGlare = 0.0
    var compliantSeconds = 0.0
    var morning = LightCredit()
    var evening = LightCredit()

    var id: Int { hour }
    var start: Date { Date(timeIntervalSince1970: Double(hour) * 3600) }
    var meanMEDI: Double { seconds > 0 ? mediSeconds / seconds : 0 }
    var compliance: Double { seconds > 0 ? compliantSeconds / seconds : 0 }

    mutating func add(_ sample: LightSample, for duration: Double) {
        phase = sample.phase
        seconds += duration
        mediSeconds += sample.medi * duration
        peakGlare = max(peakGlare, sample.glare)
        // By day there is no ceiling to break. `ceilingMEDI` says so with 10,000, and full sun is past that.
        let isDaytime = sample.phase == .morning || sample.phase == .day
        if isDaytime || sample.medi <= sample.ceiling { compliantSeconds += duration }
        switch sample.window {
        case .morning: morning.add(CircadianLedger.morningCredit(sample.medi), for: duration, day: sample.day)
        case .evening: evening.add(CircadianLedger.eveningCredit(sample.medi), for: duration, day: sample.day)
        case nil: break
        }
    }
}

// MARK: - Ledger

/// The body clock, sleep pressure and the last week of light, kept between launches.
struct CircadianLedger: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let windowMinutes = 180.0
    static let retainedHours = 7 * 24
    /// Longest time one reading stands in for. Past this Ember was not watching.
    static let maxHold: TimeInterval = 2 * 3600
    static let reseedAfter: TimeInterval = 14 * 86400
    /// The system clock steps back this much when it syncs. Nothing happens until time has caught up.
    static let clockSlack: TimeInterval = 60
    static let minimumScoredSeconds = 30.0 * 60
    /// Far enough outside these, `hourIndex` would trap.
    private static let usableDates = Date.distantPast ... Date.distantFuture
    /// DLMO comes 7 hours before the next CBTmin.
    private static let dlmoHours = 17.0

    private(set) var version = CircadianLedger.currentVersion
    private(set) var twin: CircadianTwinState
    private(set) var pressure: SleepPressure
    /// Ascending by hour.
    private(set) var buckets: [HourBucket] = []
    /// When the model crossed DLMO, oldest first. At most 8.
    private(set) var dlmo: [Date] = []
    /// The reading in force since `twin.timestamp`. Never saved: after a launch the gap is unseen.
    private var held: LightSample?

    private enum CodingKeys: String, CodingKey { case version, twin, pressure, buckets, dlmo }

    /// Runs the model six weeks on the habitual day, so it starts on its own steady state. After three it is still 10
    /// minutes away and moving, which would read as a drift nobody has.
    ///
    /// This puts the body clock on `habit`. For a trip entered on a Mac that wasn't running Ember before the flight, pass
    /// the shifted schedule, or the traveler looks adjusted already and gets no plan.
    static func seeded(at now: Date, habit: LightHabit) -> CircadianLedger {
        let start = now.addingTimeInterval(-42 * 86400)
        var ledger = CircadianLedger(
            twin: .entrained(at: start, wakeHour: Double(habit.wake.minutes) / 60, calendar: habit.calendar),
            pressure: .habitual(hoursAwake: habit.awakeMinutes / 60, hoursSinceWake: habit.elapsed(at: start) / 60)
        )
        ledger.assume(habit, until: now)
        // Last night's stays, for a light plan to go by on the first day.
        ledger.dlmo = ledger.dlmo.suffix(1)
        return ledger
    }

    private init(twin: CircadianTwinState, pressure: SleepPressure) {
        self.twin = twin
        self.pressure = pressure
    }

    /// Integrates the light held since the last call up to `now`, then holds `next`.
    ///
    /// Pass nil when Ember stops watching: display asleep, no light sensor, quit. `habit` is the schedule being lived,
    /// weekend and travel shift included.
    mutating func advance(to now: Date, holding next: LightSample?, habit: LightHabit) {
        guard Self.usableDates.contains(now) else { return }
        let gap = now.timeIntervalSince(twin.timestamp)
        if gap < -Self.maxHold || gap > Self.reseedAfter {
            let kept = buckets.filter { $0.hour < Self.hourIndex(now) }
            self = .seeded(at: now, habit: habit)
            buckets = kept
        } else if gap < -Self.clockSlack {
            // The system clock was corrected. The body clock wasn't, so it keeps its phase and only its time moves.
            // This hour starts over, or it could collect more than 60 minutes.
            twin.timestamp = now
            buckets.removeAll { $0.hour >= Self.hourIndex(now) }
            dlmo.removeAll { $0 > now }
        } else if gap > 0 {
            if let held {
                observe(held, until: min(now, twin.timestamp.addingTimeInterval(Self.maxHold)), habit: habit)
            }
            assume(habit, until: now)
        }
        let oldest = Self.hourIndex(now) - Self.retainedHours
        buckets.removeAll { $0.hour <= oldest }
        held = next?.sanitized
    }

    /// Records `sample` until `end`, cut wherever the hour, the day, a scored window or bedtime changes: with no light
    /// sensor there can be hours between ticks.
    private mutating func observe(_ sample: LightSample, until end: Date, habit: LightHabit) {
        // Someone up past bedtime is up until the next reading says otherwise. Someone up on schedule goes to bed on it.
        let keepsOwnHours = sample.isAwake != habit.isAwake(at: twin.timestamp)
        while twin.timestamp < end {
            let start = twin.timestamp
            let hour = Self.hourIndex(start)
            let stop = min(
                end,
                Date(timeIntervalSince1970: Double(hour + 1) * 3600),
                start.addingTimeInterval(habit.minutesUntilChange(after: habit.elapsed(at: start)) * 60)
            )
            let seconds = stop.timeIntervalSince(start)
            let middle = start.addingTimeInterval(seconds / 2)
            let elapsed = habit.elapsed(at: middle)

            var part = sample
            part.isAwake = keepsOwnHours ? sample.isAwake : habit.isAwake(elapsed: elapsed)
            part.window = habit.window(elapsed: elapsed, isAwake: part.isAwake)
            part.day = habit.day(at: middle)
            if buckets.last?.hour != hour {
                buckets.append(HourBucket(hour: hour, day: part.day, phase: part.phase))
            }
            buckets[buckets.count - 1].add(part, for: seconds)
            step(medi: part.medi, awake: part.isAwake, until: stop)
        }
    }

    /// Fills time nobody watched with the habitual day.
    private mutating func assume(_ habit: LightHabit, until end: Date) {
        while twin.timestamp < end {
            let start = twin.timestamp
            let minutes = min(30, habit.minutesUntilChange(after: habit.elapsed(at: start)))
            let stop = min(end, start.addingTimeInterval(minutes * 60))
            let elapsed = habit.elapsed(at: start.addingTimeInterval(stop.timeIntervalSince(start) / 2))
            step(medi: habit.medi(elapsed: elapsed), awake: habit.isAwake(elapsed: elapsed), until: stop)
        }
    }

    private mutating func step(medi: Double, awake: Bool, until stop: Date) {
        let start = twin.timestamp
        let hours = stop.timeIntervalSince(start) / 3600
        let before = twin.hoursSinceCBTMin
        twin = CircadianTwin.step(state: twin, melanopicLux: medi, durationHours: hours)
        twin.timestamp = stop
        let after = twin.hoursSinceCBTMin
        pressure = pressure.advanced(hours: hours, awake: awake)

        // `after` far ahead of `before` is light pushing the clock back over CBTmin, not a night going by.
        guard before < Self.dlmoHours, after >= Self.dlmoHours, after - before < 12 else { return }
        let crossing = start.addingTimeInterval((Self.dlmoHours - before) / (after - before) * hours * 3600)
        // Bright light around DLMO can push the clock back over it, and then it crosses twice in one night.
        if let last = dlmo.last, crossing.timeIntervalSince(last) < 12 * 3600 { return }
        dlmo.append(crossing)
        if dlmo.count > 8 { dlmo.removeFirst() }
    }

    static func hourIndex(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 / 3600).rounded(.down))
    }
}

// MARK: - Scores

extension CircadianLedger {
    /// Full credit at 250 lx m-EDI (Brown et al. 2022, daytime), proportional below.
    static func morningCredit(_ medi: Double) -> Double {
        min(1, max(0, medi / 250))
    }

    /// Full credit at or under 10 lx m-EDI (Brown et al. 2022, evening), none from 100 lx up.
    static func eveningCredit(_ medi: Double) -> Double {
        medi <= 10 ? 1 : max(0, 1 - log10(medi / 10))
    }

    /// 0...100 for one day, or across everything kept when `day` is nil. Nil under 30 observed minutes.
    func score(_ window: LightSample.Window, day: Int? = nil) -> Int? {
        score(window, day: day, since: .min)
    }

    fileprivate func score(_ window: LightSample.Window, day: Int?, since hour: Int) -> Int? {
        var seconds = 0.0
        var earned = 0.0
        for bucket in buckets where bucket.hour >= hour {
            let credit = window == .morning ? bucket.morning : bucket.evening
            guard day == nil || credit.day == day else { continue }
            seconds += credit.seconds
            earned += credit.earned
        }
        guard seconds.rounded() >= Self.minimumScoredSeconds else { return nil }
        return Int((100 * earned / seconds).rounded())
    }

    /// `dlmoDriftMinutesPerDay(in:)` on the Mac's own clock.
    var dlmoDriftMinutesPerDay: Double? {
        dlmoDriftMinutesPerDay(in: .current)
    }

    /// Minutes per day the estimated DLMO is moving on the wall clock. Positive is later. Nil under four nights.
    func dlmoDriftMinutesPerDay(in calendar: Calendar) -> Double? {
        guard dlmo.count >= 4 else { return nil }
        var points = [(night: 0.0, minutes: 0.0)]
        for (last, next) in zip(dlmo, dlmo.dropFirst()) {
            // From night to night the change is always under 12 hours, so adding those up never jumps by a day, however
            // far the total goes.
            let change = Schedule.wrap(
                Schedule.minutes(in: next, calendar: calendar) - Schedule.minutes(in: last, calendar: calendar) + 720
            ) - 720
            let nights = ((next.timeIntervalSince(last) / 60 - change) / 1440).rounded()
            points.append((points[points.count - 1].night + nights, points[points.count - 1].minutes + change))
        }
        let count = Double(points.count)
        let meanNight = points.reduce(0) { $0 + $1.night } / count
        let meanMinutes = points.reduce(0) { $0 + $1.minutes } / count
        let spread = points.reduce(0) { $0 + ($1.night - meanNight) * ($1.night - meanNight) }
        guard spread > 0 else { return nil }
        return points.reduce(0) { $0 + ($1.night - meanNight) * ($1.minutes - meanMinutes) } / spread
    }
}

// MARK: - Jet lag

/// One day's light windows. Dates are absolute; format them in the calendar the traveler is living in.
struct LightPrescription: Equatable, Sendable {
    enum Direction: String, Codable, Sendable { case earlier, later }

    var direction: Direction
    /// Hours the body clock still has to move.
    var remainingHours: Double
    var seek: DateInterval
    var avoid: DateInterval
    /// `seek` limited to the hours the shifted schedule keeps you awake.
    var seekAwake: DateInterval?

    /// Hours around CBTmin. In Ember's own model light already advances the clock from about 3 hours before CBTmin, so
    /// the last hours of `avoidEarlier` slow the countdown a little.
    static let seekEarlier = 2.0 ... 5.0
    static let avoidEarlier = -8.0 ... 1.0
    static let seekLater = -8.0 ... -3.0
    static let avoidLater = -1.0 ... 5.0
    static let doneHours = 1.0
    /// Hours a day the model really moves when the windows are followed. The schedule shifts faster than that.
    static let dailyEarlier = 0.6
    static let dailyLater = 1.2

    /// `minimum` is any recent CBTmin of the traveler, and `targetCBTMinHour` where it has to end up.
    static func days(
        _ count: Int,
        from now: Date,
        minimum: Date,
        targetCBTMinHour: Double,
        shift: TravelShiftPlan,
        wake: ClockTime,
        bed: ClockTime,
        calendar: Calendar
    ) -> [LightPrescription] {
        // The minimum whose windows are current: the last one, until its final window closes.
        let closed = now.timeIntervalSince(minimum) - max(seekEarlier.upperBound, avoidLater.upperBound) * 3600
        var minimum = minimum.addingTimeInterval(((closed / 86400).rounded(.down) + 1) * 86400)
        // Hours to go in the direction of the trip, which is also the way its schedule shifts.
        let isEast = shift.offsetHours >= 0
        let localHour = Schedule.minutes(in: minimum, calendar: calendar) / 60
        let signed = isEast ? localHour - targetCBTMinHour : targetCBTMinHour - localHour
        var remaining = (signed + 48).truncatingRemainder(dividingBy: 24)
        var direction: Direction = isEast ? .earlier : .later
        if remaining > 13 {
            // No trip is that long one way. The traveler flew home, or crossed the date line and the plan was entered the
            // long way around. The body clock is closer the other way, unless it only overshot a little.
            remaining = 24 - remaining
            direction = isEast ? .later : .earlier
            if remaining < 2 { return [] }
        }
        let seekRange = direction == .earlier ? seekEarlier : seekLater
        let avoidRange = direction == .earlier ? avoidEarlier : avoidLater

        var result: [LightPrescription] = []
        for _ in 0 ..< count {
            guard remaining >= doneHours else { break }
            let seek = interval(seekRange, around: minimum)
            // The shifted schedule changes daily. Going west, `seek` opens on the day before the minimum.
            let times = shift.adjustedTimes(on: seek.start, wake: wake, bed: bed, calendar: calendar)
            result.append(LightPrescription(
                direction: direction,
                remainingHours: remaining,
                seek: seek,
                avoid: interval(avoidRange, around: minimum),
                seekAwake: awakePart(of: seek, habit: LightHabit(wake: times.wake, bed: times.bed, calendar: calendar))
            ))
            let moved = min(remaining, direction == .earlier ? dailyEarlier : dailyLater)
            remaining -= moved
            minimum.addTimeInterval(86400 + (direction == .earlier ? -moved : moved) * 3600)
        }
        return result
    }

    private static func interval(_ hours: ClosedRange<Double>, around date: Date) -> DateInterval {
        DateInterval(start: date.addingTimeInterval(hours.lowerBound * 3600),
                     end: date.addingTimeInterval(hours.upperBound * 3600))
    }

    /// The longest stretch of `window` between a wake and the bedtime after it, both on the wall clock.
    private static func awakePart(of window: DateInterval, habit: LightHabit) -> DateInterval? {
        guard habit.awakeMinutes > 0 else { return nil }
        let calendar = habit.calendar
        let midnight = calendar.startOfDay(for: window.start)
        return (-1 ... 1).compactMap { offset -> DateInterval? in
            guard let day = calendar.date(byAdding: .day, value: offset, to: midnight),
                  let woke = habit.wakes(on: day),
                  let slept = calendar.nextDate(
                      after: woke,
                      matching: DateComponents(hour: habit.bed.hour, minute: habit.bed.minute, second: 0),
                      matchingPolicy: .nextTime
                  )
            else { return nil }
            return window.intersection(with: DateInterval(start: woke, end: slept))
        }
        .filter { $0.duration > 0 }
        .max { $0.duration < $1.duration }
    }
}

extension CircadianLedger {
    private static let targetLock = NSLock()
    /// Guarded by `targetLock`.
    private static var targets: [Int: Double] = [:]

    /// Local hour where CBTmin settles on this schedule. Where and when makes no difference, so each schedule is simulated
    /// once and remembered.
    static func targetCBTMinHour(wake: ClockTime, bed: ClockTime) -> Double {
        let schedule = wake.minutes * 1440 + bed.minutes
        targetLock.lock()
        let known = targets[schedule]
        targetLock.unlock()
        if let known {
            return known
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let habit = LightHabit(wake: wake, bed: bed, calendar: calendar)
        // The phase runs unevenly through the day, so it is read at the minimum itself. Each round starts closer to it.
        var minimum = Date(timeIntervalSinceReferenceDate: 0)
        for _ in 0 ..< 3 {
            minimum.addTimeInterval((24 - seeded(at: minimum, habit: habit).twin.hoursSinceCBTMin) * 3600)
        }
        let hour = Schedule.minutes(in: minimum, calendar: calendar) / 60
        targetLock.lock()
        if targets.count >= 64 {
            targets.removeAll()
        }
        targets[schedule] = hour
        targetLock.unlock()
        return hour
    }

    /// Light windows for the next `count` days of `shift`. Empty once the body clock is within an hour, and in any case
    /// three days per hour of offset after the start: not everybody settles where the assumed person does.
    /// `wake` and `bed` are the unshifted times; `calendar` is the local one, already at the destination.
    func lightPlan(
        _ count: Int, from now: Date, shift: TravelShiftPlan, wake: ClockTime, bed: ClockTime, calendar: Calendar
    ) -> [LightPrescription] {
        let longest = max(7, 3 * abs(shift.offsetHours)) * 86400
        guard wake != bed, now < shift.startDate.addingTimeInterval(longest) else { return [] }
        // From last night's DLMO, so the plan changes once a day. The phase right now runs unevenly, and near the end the
        // plan would come and go with it.
        let crossed = dlmo.last { $0 <= now }.flatMap { now.timeIntervalSince($0) < 36 * 3600 ? $0 : nil }
        let minimum = crossed?.addingTimeInterval((24 - Self.dlmoHours) * 3600)
            ?? twin.timestamp.addingTimeInterval(-twin.hoursSinceCBTMin * 3600)
        return LightPrescription.days(
            count, from: now, minimum: minimum, targetCBTMinHour: Self.targetCBTMinHour(wake: wake, bed: bed),
            shift: shift, wake: wake, bed: bed, calendar: calendar
        )
    }
}

// MARK: - Summary

/// What the views and the status file read. Every value is an estimate.
struct CircadianSummary: Equatable, Sendable {
    var zone: CircadianPRCZone
    /// Local hours, 0..<24.
    var dlmoHour: Double
    var cbtMinHour: Double
    var sleepPressure: Double
    /// Today's scores, 0...100. Nil until there are 30 minutes to go on, and on days when a trip asks for the opposite:
    /// light in the evening, or none in part of the morning.
    var morningLight: Int?
    var eveningLight: Int?
    /// Nil without a trip, or once the body clock has caught up with it.
    var prescription: LightPrescription?
}

extension CircadianLedger {
    /// Everything as of `now`, however long ago the last tick was.
    ///
    /// `habit` is the schedule before any travel shift: `travel` shifts it here. `advance` takes the shifted one. During a
    /// trip pass the weekday schedule all week, or the plan's goal moves at the weekend.
    ///
    /// For a date no calendar can work with, NaN included, everything is as of the last tick.
    func summary(at date: Date, habit: LightHabit, travel: TravelShiftPlan?) -> CircadianSummary {
        let now = Self.usableDates.contains(date) ? date : twin.timestamp
        func shifted(on date: Date) -> LightHabit {
            guard let travel else { return habit }
            let times = travel.adjustedTimes(on: date, wake: habit.wake, bed: habit.bed, calendar: habit.calendar)
            return LightHabit(wake: times.wake, bed: times.bed, calendar: habit.calendar)
        }
        let lived = shifted(on: now)
        var current = self
        current.advance(to: now, holding: nil, habit: lived)
        func plan(at date: Date) -> LightPrescription? {
            guard let travel else { return nil }
            return current.lightPlan(
                1, from: date, shift: travel, wake: habit.wake, bed: habit.bed, calendar: habit.calendar
            ).first
        }
        let prescription = plan(at: now)

        // What the plan asked for at wake goes for the whole day. Tonight's DLMO moves the next windows and midnight the
        // schedule, but neither changes what this morning was for.
        var sparesMorning = false
        var asksForEvening = false
        let midnight = lived.midnight(of: now)
        if let travel, let woke = shifted(on: midnight).wakes(on: midnight),
           let asked = plan(at: max(woke, travel.startDate)) ?? prescription
        {
            let morning = DateInterval(start: woke, duration: Self.windowMinutes * 60)
            sparesMorning = (asked.avoid.intersection(with: morning)?.duration ?? 0) > 60
            asksForEvening = asked.direction == .later
        }

        // Flying east over the date line repeats a date, so the morning counts from the last wake and the evening from when
        // it began, or ten hours earlier for anyone who flew west since. Before it begins there can still be an evening that
        // a later bedtime put off at midnight. Six hours reach back over that, and not to the one before a flight.
        let day = lived.day(at: now)
        let sinceWake = lived.elapsed(at: now)
        let sinceEvening = sinceWake - max(0, lived.awakeMinutes - Self.windowMinutes)
        func hour(minutesAgo minutes: Double) -> Int { Self.hourIndex(now.addingTimeInterval(-minutes * 60)) }
        let eveningBegan = hour(minutesAgo: sinceEvening > 0 ? sinceEvening + 600 : 360)
        return CircadianSummary(
            zone: current.twin.prcZone,
            dlmoHour: current.twin.estimatedDLMOHour(calendar: habit.calendar),
            cbtMinHour: current.twin.estimatedCBTMinHour(calendar: habit.calendar),
            sleepPressure: current.pressure.level,
            morningLight: sparesMorning ? nil : current.score(.morning, day: day, since: hour(minutesAgo: sinceWake + 600)),
            eveningLight: asksForEvening ? nil : current.score(.evening, day: day, since: eveningBegan),
            prescription: prescription
        )
    }
}

// MARK: - Storage

extension CircadianLedger {
    /// The file came from an Ember that knows more than this one.
    struct NewerVersion: Error {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else { throw NewerVersion() }
        twin = try values.decode(CircadianTwinState.self, forKey: .twin)
        pressure = try values.decode(SleepPressure.self, forKey: .pressure)
        buckets = try values.decode([HourBucket].self, forKey: .buckets)
        dlmo = try values.decode([Date].self, forKey: .dlmo)
    }

    /// Whether a decoded ledger could have come from `advance`. Anything else would be integrated forward for good.
    var isPlausible: Bool {
        let radius = hypot(twin.x, twin.xc)
        let now = twin.timestamp
        guard version == Self.currentVersion,
              radius > 0.05, radius < 4, (0 ... 1).contains(twin.n), (0 ... 1).contains(pressure.level),
              Self.usableDates.contains(now)
        else { return false }
        return buckets.count <= Self.retainedHours
            && buckets.allSatisfy { $0.isPlausible && $0.hour <= Self.hourIndex(now) }
            && zip(buckets, buckets.dropFirst()).allSatisfy { $0.hour < $1.hour }
            && dlmo.count <= 8
            && dlmo.allSatisfy { $0 <= now }
            && zip(dlmo, dlmo.dropFirst()).allSatisfy { $0 < $1 }
    }
}

private extension HourBucket {
    var isPlausible: Bool {
        // A hair over, for the rounding in 900 four-second ticks.
        let whole = 0 ... 3600.1
        return whole.contains(seconds)
            && (0 ... 200_000 * 3600.1).contains(mediSeconds)
            && (0 ... 1).contains(peakGlare)
            && (0 ... seconds + 0.1).contains(compliantSeconds)
            && [morning, evening].allSatisfy {
                whole.contains($0.seconds) && (0 ... $0.seconds + 0.1).contains($0.earned)
            }
    }
}

/// Where the ledger lives between launches.
///
/// `save` is cheap enough for every tick: the latest ledger goes to disk in the background, at most once per interval.
/// Call `flushSave` on display sleep and quit.
final class CircadianLedgerStore: @unchecked Sendable {
    /// Loads nothing and writes nothing.
    static let disabled = CircadianLedgerStore(url: nil, writeInterval: 0)

    /// Next to the status file. Disabled in tests, so they never touch the user's record.
    static let standard = isRunningTests ? disabled : file(
        CommandBridge.statusFileURL.deletingLastPathComponent().appendingPathComponent("circadian-ledger.json")
    )

    static func file(_ url: URL, writeInterval: TimeInterval = 5 * 60) -> CircadianLedgerStore {
        CircadianLedgerStore(url: url, writeInterval: writeInterval)
    }

    /// `AppModel.isRunningTests` belongs to the main actor.
    private static let isRunningTests: Bool = {
        let info = ProcessInfo.processInfo
        let keys = ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCTestBundlePath"]
        if keys.contains(where: { info.environment[$0] != nil }) {
            return true
        }
        #if DEBUG
            if info.arguments.contains("-UITesting") {
                return true
            }
        #endif
        return info.arguments.contains { $0.contains("xctest") }
    }()

    private let url: URL?
    private let writeInterval: TimeInterval
    private let queue = DispatchQueue(label: "com.cohen.ember.ledger", qos: .utility)
    // Everything below is touched on `queue` only.
    private var pending: CircadianLedger?
    private var isScheduled = false
    private var nextWrite = DispatchTime.now()
    private var hasRead = false
    /// Set when the file belongs to a newer Ember, or is there but couldn't be read. Either way it is worth more than
    /// what this run would write over it.
    private var leavesFileAlone = false

    private init(url: URL?, writeInterval: TimeInterval) {
        self.url = url
        self.writeInterval = writeInterval
    }

    /// Nil when there is no usable file. A damaged one is moved aside. One from a newer Ember, or one that can't be opened,
    /// is left alone for good: this store won't write over it either.
    func load() -> CircadianLedger? {
        queue.sync { read() }
    }

    func save(_ ledger: CircadianLedger) {
        guard url != nil else { return }
        queue.async { [self] in
            pending = ledger
            guard !isScheduled else { return }
            isScheduled = true
            queue.asyncAfter(deadline: max(.now(), nextWrite)) { [self] in
                isScheduled = false
                writePending()
            }
        }
    }

    /// Writes the last saved ledger now, and returns once it is on disk.
    func flushSave() {
        queue.sync { writePending() }
    }

    private func read() -> CircadianLedger? {
        hasRead = true
        guard let url else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            leavesFileAlone = true
            return nil
        }
        do {
            let ledger = try JSONDecoder().decode(CircadianLedger.self, from: data)
            if ledger.isPlausible { return ledger }
        } catch is CircadianLedger.NewerVersion {
            leavesFileAlone = true
            return nil
        } catch {}
        let aside = url.deletingPathExtension().appendingPathExtension("corrupt.json")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return nil
    }

    private func writePending() {
        guard let url, let ledger = pending else { return }
        pending = nil
        nextWrite = .now() + writeInterval
        if !hasRead { _ = read() }
        guard !leavesFileAlone else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(ledger) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
