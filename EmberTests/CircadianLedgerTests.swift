@testable import Ember
import XCTest

private func localCalendar(_ name: String) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: name)!; return c }
private let ny = localCalendar("America/New_York")
private func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0, in c: Calendar = ny) -> Date {
    c.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute, second: second))!
}
private func hm(_ h: Int, _ m: Int = 0) -> ClockTime { ClockTime(hour: h, minute: m) }
private let habit = LightHabit(wake: hm(7), bed: hm(23), calendar: ny)
private func circular(_ a: Double) -> Double { var v = a.truncatingRemainder(dividingBy: 24); if v > 12 { v -= 24 }; if v <= -12 { v += 24 }; return v }
private func sample(_ medi: Double, glare: Double = 0.3, ceiling: Double = 10_000, awake: Bool = true) -> LightSample {
    LightSample(medi: medi, glare: glare, ceiling: ceiling, phase: .day, isAwake: awake)
}

final class CircadianTwinTests: XCTestCase {
    func testCBTMinComesAfterTheMinimumOfX() {
        let atMinimum = CircadianTwinState(x: -1, xc: 0, n: 0, timestamp: Date())
        XCTAssertEqual(atMinimum.hoursSinceCBTMin, 24 - 0.97, accuracy: 1e-9)
        let t = CircadianTwinState.entrained(at: at(3, 20, 12), wakeHour: 7, calendar: ny)
        XCTAssertEqual(t.hoursSinceCBTMin, 7, accuracy: 1e-9)
        XCTAssertEqual(t.estimatedCBTMinHour(calendar: ny), 5, accuracy: 1e-9)
        XCTAssertEqual(t.estimatedDLMOHour(calendar: ny), 22, accuracy: 1e-9)
        // The given calendar decides, not the Mac's.
        XCTAssertEqual(CircadianTwinState.entrained(at: at(3, 20, 12), wakeHour: 7, calendar: localCalendar("Asia/Tokyo")).estimatedCBTMinHour(calendar: localCalendar("Asia/Tokyo")), 5, accuracy: 1e-9)
    }

    func testZonesWrap() {
        for (h, want) in [(0.0, CircadianPRCZone.phaseDelay), (0.5, .phaseDelay), (0.999, .phaseDelay), (1, .phaseAdvance), (6.5, .phaseAdvance), (6.51, .deadZone), (15.99, .deadZone), (16, .phaseDelay), (23.99, .phaseDelay), (24.5, .phaseDelay), (25, .phaseAdvance), (-8, .phaseDelay), (-20, .phaseAdvance), (-0.1, .phaseDelay)] {
            XCTAssertEqual(CircadianPRCZone.zone(forHoursSinceCBTMin: h), want, "\(h) h")
        }
    }

    func testAbsurdLuxIsHarmless() {
        let start = CircadianTwinState.entrained(at: at(3, 20, 8), wakeHour: 7, calendar: ny)
        let sun = CircadianTwin.step(state: start, melanopicLux: 200_000, durationHours: 48)
        for lux in [1e6, 1e12, 1e308] { XCTAssertEqual(CircadianTwin.step(state: start, melanopicLux: lux, durationHours: 48), sun) }
        let dark = CircadianTwin.step(state: start, melanopicLux: 0, durationHours: 48)
        for lux in [-5, .nan, .infinity, -.infinity] as [Double] { XCTAssertEqual(CircadianTwin.step(state: start, melanopicLux: lux, durationHours: 48), dark) }
    }

    /// Ten-minute steps used to go unstable in sunlight: 17 minutes of phase per hour at 50,000 lux, 64 at 200,000.
    func testBrightLightIsIntegratedAccurately() {
        let start = CircadianTwinState.entrained(at: at(3, 20, 8), wakeHour: 7, calendar: ny)
        for lux in [0.0, 8, 150, 1000, 10_000, 30_000, 50_000, 100_000, 200_000] {
            let coarse = CircadianTwin.step(state: start, melanopicLux: lux, durationHours: 2)
            var fine = start
            for _ in 0 ..< 7200 { fine = CircadianTwin.step(state: fine, melanopicLux: lux, durationHours: 2.0 / 7200) }
            XCTAssertEqual(circular(coarse.hoursSinceCBTMin - fine.hoursSinceCBTMin) * 60, 0, accuracy: 0.5, "\(lux) lux")
            XCTAssertEqual(coarse.n, fine.n, accuracy: 0.01, "\(lux) lux")
        }
    }
}

final class CircadianLedgerTests: XCTestCase {
    /// Real use: ticks while awake with the display on, nothing overnight.
    private func live(_ l: inout CircadianLedger, from a: Date, to b: Date, every: Double = 300, habit: LightHabit = habit, _ light: (Date) -> Double) {
        var t = a
        while t < b {
            let on = habit.isAwake(at: t)
            l.advance(to: t, holding: on ? sample(light(t)) : nil, habit: habit)
            t = t.addingTimeInterval(on ? every : 600)
        }
        l.advance(to: b, holding: nil, habit: habit)
    }

    // MARK: Habit

    func testDaysSurviveClockChanges() {
        func day(_ wake: ClockTime, _ date: Date) -> Int { LightHabit(wake: wake, bed: hm(16), calendar: ny).day(at: date) }
        XCTAssertEqual(day(hm(0), at(3, 8, 12)), 20260308)
        XCTAssertEqual(day(hm(0, 30), at(3, 8, 3, 15)), 20260308)
        XCTAssertEqual(day(hm(23, 30), at(11, 1, 3)), 20261031)
        XCTAssertEqual(day(hm(7), at(3, 8, 6, 59)), 20260307)
        XCTAssertEqual(day(hm(7), at(3, 8, 7)), 20260308)
        // Every quarter hour of both clock-change weekends agrees with the wall clock.
        for (month, first) in [(3, 7), (10, 31)] { for wake in [hm(0), hm(0, 30), hm(1, 30), hm(7), hm(23, 30)] {
            let h = LightHabit(wake: wake, bed: wake.stepped(by: 960), calendar: ny)
            var t = at(month, first, 0)
            while t < at(month, first, 0).addingTimeInterval(3 * 86400) {
                let c = ny.dateComponents([.year, .month, .day, .hour, .minute], from: t)
                var want = c.year! * 10000 + c.month! * 100 + c.day!
                if c.hour! * 60 + c.minute! < wake.minutes { let p = ny.dateComponents([.year, .month, .day], from: ny.date(byAdding: .day, value: -1, to: ny.startOfDay(for: t))!); want = p.year! * 10000 + p.month! * 100 + p.day! }
                XCTAssertEqual(h.day(at: t), want)
                t.addTimeInterval(900)
            }
        } }
    }

    func testWindows() {
        XCTAssertEqual(habit.window(at: at(3, 20, 7), isAwake: true), .morning); XCTAssertEqual(habit.window(at: at(3, 20, 9, 59), isAwake: true), .morning)
        XCTAssertNil(habit.window(at: at(3, 20, 10), isAwake: true)); XCTAssertNil(habit.window(at: at(3, 20, 19, 59), isAwake: true))
        XCTAssertEqual(habit.window(at: at(3, 20, 20), isAwake: true), .evening)
        XCTAssertNil(habit.window(at: at(3, 20, 7, 30), isAwake: false), "nobody is up")
        let late = LightHabit(wake: hm(9), bed: hm(1), calendar: ny)
        XCTAssertEqual(late.day(at: at(3, 22, 0, 30)), 20260321); XCTAssertEqual(late.window(at: at(3, 22, 0, 30), isAwake: true), .evening)
        XCTAssertEqual(late.window(at: at(3, 22, 2), isAwake: true), .evening, "up past bedtime still counts"); XCTAssertNil(late.window(at: at(3, 22, 2), isAwake: false))
        XCTAssertNil(habit.window(at: at(3, 20, 6, 30), isAwake: true), "up early is neither evening nor morning")
        let none = LightHabit(wake: hm(7), bed: hm(7), calendar: ny)
        for h in 0 ..< 24 { XCTAssertNil(none.window(at: at(3, 20, h), isAwake: true)); XCTAssertFalse(none.isAwake(at: at(3, 20, h))) }
    }

    // MARK: Seed and targets

    func testSeedIsTheSteadyState() {
        var l = CircadianLedger.seeded(at: at(1, 20, 12), habit: habit)
        XCTAssertEqual(l.dlmo.count, 1); XCTAssertNil(l.dlmoDriftMinutesPerDay(in: ny), "one assumed night is no trend")
        live(&l, from: at(1, 20, 12), to: at(1, 30, 12)) { habit.medi(at: $0) }
        XCTAssertEqual(l.dlmo.count, 8)
        XCTAssertEqual(l.dlmoDriftMinutesPerDay(in: ny)!, 0, accuracy: 0.2)
        XCTAssertEqual(Schedule.minutes(in: l.dlmo.last!, calendar: ny) / 60, 20.6, accuracy: 0.3)
        // Short days settle slowest: three weeks of warm-up left one of 12 hours drifting 1.8 minutes a day.
        for wake in stride(from: 0, to: 24, by: 5) { for awake in [12, 14, 16, 18] {
            let h = LightHabit(wake: hm(wake), bed: hm((wake + awake) % 24), calendar: ny)
            var l = CircadianLedger.seeded(at: at(1, 20, 12), habit: h); l.advance(to: at(1, 29, 12), holding: nil, habit: h)
            XCTAssertEqual(l.dlmoDriftMinutesPerDay(in: ny)!, 0, accuracy: 0.2, "up at \(wake) for \(awake) h")
        } }
    }

    func testTargetIsCachedAndMatchesASettledClock() {
        for (wake, bed) in [(hm(7), hm(23)), (hm(9), hm(1)), (hm(5, 15), hm(21, 30)), (hm(22), hm(14))] {
            let target = CircadianLedger.targetCBTMinHour(wake: wake, bed: bed)
            // The same schedule in a real calendar, read next to the minimum.
            let h = LightHabit(wake: wake, bed: bed, calendar: ny)
            let near = at(1, 20, Int(target), Int(target.truncatingRemainder(dividingBy: 1) * 60))
            let twin = CircadianLedger.seeded(at: near, habit: h).twin
            XCTAssertEqual(circular(twin.estimatedCBTMinHour(calendar: ny) - target) * 60, 0, accuracy: 2)
        }
        let t = DispatchTime.now().uptimeNanoseconds
        for _ in 0 ..< 1000 { _ = CircadianLedger.targetCBTMinHour(wake: hm(7), bed: hm(23)) }
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - t) / 1000, 20_000, "ns per cached lookup")
    }

    func testSummaryIsCheapDuringATrip() {
        var l = CircadianLedger.seeded(at: at(1, 20, 12), habit: habit)
        live(&l, from: at(1, 20, 12), to: at(1, 27, 12)) { habit.medi(at: $0) }
        let trip = TravelShiftPlan(destinationName: "London", offsetHours: 6, startDate: at(1, 27, 12))
        let london = LightHabit(wake: hm(7), bed: hm(23), calendar: localCalendar("Europe/London"))
        _ = l.summary(at: at(1, 27, 12), habit: london, travel: trip)
        let t = DispatchTime.now().uptimeNanoseconds
        for _ in 0 ..< 200 { _ = l.summary(at: at(1, 27, 12), habit: london, travel: trip) }
        let us = Double(DispatchTime.now().uptimeNanoseconds - t) / 200 / 1000
        print("EMBER_LEDGER summary during a trip: \(us) us")
        XCTAssertLessThan(us, 1000)
    }

    // MARK: Integration

    func testAnyTickSpacingGivesTheSameLedger() {
        let seed = CircadianLedger.seeded(at: at(3, 21, 6), habit: habit)
        var a = seed, b = seed
        var t = at(3, 21, 6, 30)
        while t <= at(3, 21, 22) { a.advance(to: t, holding: sample(200), habit: habit); t.addTimeInterval(4) }
        for (h, m) in [(6, 30), (8, 20), (10, 5), (11, 55), (13, 10), (14, 25), (15, 30), (17, 2), (18, 10), (19, 59), (21, 40), (22, 0)] { b.advance(to: at(3, 21, h, m), holding: sample(200), habit: habit) }
        XCTAssertEqual(a.buckets.map(\.hour), b.buckets.map(\.hour))
        for (x, y) in zip(a.buckets, b.buckets) {
            XCTAssertEqual(x.day, y.day); XCTAssertEqual(x.seconds, y.seconds, accuracy: 0.01); XCTAssertEqual(x.mediSeconds, y.mediSeconds, accuracy: 2)
            XCTAssertEqual(x.morning.seconds, y.morning.seconds, accuracy: 0.7); XCTAssertEqual(x.evening.seconds, y.evening.seconds, accuracy: 0.7)
        }
        XCTAssertEqual(a.twin.x, b.twin.x, accuracy: 1e-4); XCTAssertEqual(a.pressure.level, b.pressure.level, accuracy: 1e-9)
    }

    /// One reading at 09:50 with no tick until noon: ten minutes of morning, not two hours.
    func testAHeldReadingStopsAtEachBoundary() {
        var l = CircadianLedger.seeded(at: at(3, 21, 9, 50), habit: habit)
        l.advance(to: at(3, 21, 9, 50), holding: sample(300), habit: habit)
        l.advance(to: at(3, 21, 12), holding: nil, habit: habit)
        XCTAssertEqual(l.buckets.reduce(0) { $0 + $1.morning.seconds }, 600, accuracy: 0.7)
        XCTAssertEqual(l.buckets.reduce(0) { $0 + $1.seconds }, 7200, accuracy: 0.01, "a reading stands in for at most two hours")
        // Awake on schedule at 22:30 goes to bed at 23:00. Awake at 23:30 is up until told otherwise.
        var onTime = CircadianLedger.seeded(at: at(3, 21, 22, 30), habit: habit), late = CircadianLedger.seeded(at: at(3, 21, 23, 30), habit: habit)
        onTime.advance(to: at(3, 21, 22, 30), holding: sample(5), habit: habit); onTime.advance(to: at(3, 22, 0, 30), holding: nil, habit: habit)
        late.advance(to: at(3, 21, 23, 30), holding: sample(5), habit: habit); late.advance(to: at(3, 22, 1), holding: nil, habit: habit)
        XCTAssertEqual(onTime.buckets.reduce(0) { $0 + $1.evening.seconds }, 1800, accuracy: 0.7)
        XCTAssertEqual(late.buckets.reduce(0) { $0 + $1.evening.seconds }, 5400, accuracy: 0.7)
        XCTAssertTrue(late.buckets.allSatisfy { $0.evening.day == 20260321 })
    }

    /// Waking at 07:30, the 7 o'clock hour holds the end of one day and the start of the next.
    func testAnHourWithTheWakeTimeInsideBelongsToTwoDays() {
        let half = LightHabit(wake: hm(7, 30), bed: hm(23, 30), calendar: ny)
        var l = CircadianLedger.seeded(at: at(3, 21, 7), habit: half)
        var t = at(3, 21, 7)
        while t <= at(3, 21, 11) { l.advance(to: t, holding: sample(250), habit: half); t.addTimeInterval(60) }
        let first = l.buckets.first!
        XCTAssertEqual(first.day, 20260320); XCTAssertEqual(first.morning.day, 20260321); XCTAssertEqual(first.morning.seconds, 1800, accuracy: 0.7)
        XCTAssertEqual(l.score(.morning, day: 20260321), 100); XCTAssertNil(l.score(.morning, day: 20260320))
        XCTAssertEqual(l.buckets.reduce(0) { $0 + $1.morning.seconds }, 3 * 3600, accuracy: 1, "all three hours, none lost")
    }

    func testClockChangesKeepHoursWholeAndUnique() {
        for (month, day) in [(3, 7), (10, 31)] {
            var l = CircadianLedger.seeded(at: at(month, day, 0), habit: habit)
            var t = at(month, day, 0); let end = ny.date(byAdding: .day, value: 2, to: t)!
            while t <= end { l.advance(to: t, holding: sample(20), habit: habit); t.addTimeInterval(600) }
            let hours = l.buckets.map(\.hour)
            XCTAssertEqual(hours.count, Int(end.timeIntervalSince(at(month, day, 0)) / 3600))
            XCTAssertTrue(zip(hours, hours.dropFirst()).allSatisfy { $1 == $0 + 1 }); XCTAssertTrue(l.buckets.allSatisfy { abs($0.seconds - 3600) < 0.01 })
            for d in [day, day + 1] where month == 3 { XCTAssertEqual(l.buckets.filter { $0.morning.day == 20260300 + d }.reduce(0) { $0 + $1.morning.seconds }, 10800, accuracy: 1) }
            XCTAssertTrue(l.isPlausible)
        }
    }

    func testNightGapsMatchADarkNight() {
        var l = CircadianLedger.seeded(at: at(3, 20, 12), habit: habit)
        var truth = l.twin
        live(&l, from: at(3, 20, 12), to: at(3, 25, 12)) { habit.isAwake(at: $0) ? 250 : 0 }
        while truth.timestamp < at(3, 25, 12) { truth = CircadianTwin.step(state: truth, melanopicLux: habit.isAwake(at: truth.timestamp.addingTimeInterval(150)) ? 250 : 0, durationHours: 300 / 3600.0) }
        XCTAssertEqual(circular(l.twin.hoursSinceCBTMin - truth.hoursSinceCBTMin) * 60, 0, accuracy: 1)
    }

    // MARK: Bad input

    func testUnusableReadingsNeverReachTheRecord() throws {
        let seed = CircadianLedger.seeded(at: at(3, 20, 14), habit: habit)
        for bad in [Double.nan, .infinity, -.infinity] {
            var l = seed
            l.advance(to: at(3, 20, 14), holding: sample(bad), habit: habit); l.advance(to: at(3, 20, 15), holding: nil, habit: habit)
            XCTAssertTrue(l.buckets.isEmpty, "no reading, not darkness"); XCTAssertTrue(l.twin.x.isFinite)
        }
        for (medi, glare, ceiling) in [(1e308, 0.5, 10.0), (50, .infinity, 10), (50, .nan, 10), (50, 0.5, .nan), (50, -3, .infinity), (-20, 0.5, 10)] as [(Double, Double, Double)] {
            var l = seed
            l.advance(to: at(3, 20, 14), holding: sample(medi, glare: glare, ceiling: ceiling), habit: habit); l.advance(to: at(3, 20, 15, 30), holding: nil, habit: habit)
            XCTAssertTrue(l.isPlausible); XCTAssertEqual(l.buckets.count, 2)
            let back = try JSONDecoder().decode(CircadianLedger.self, from: JSONEncoder().encode(l))
            XCTAssertEqual(back, l)
        }
        var l = seed; let before = l
        for date in [Date(timeIntervalSinceReferenceDate: .nan), Date(timeIntervalSinceReferenceDate: .infinity), Date(timeIntervalSinceReferenceDate: 1e300)] { l.advance(to: date, holding: sample(5), habit: habit) }
        XCTAssertEqual(l, before)
    }

    // MARK: Clock steps

    func testClockSteps() {
        var lived = CircadianLedger.seeded(at: at(3, 20, 12), habit: habit)
        live(&lived, from: at(3, 20, 12), to: at(3, 25, 12, 30)) { _ in 250 }
        let kept = lived.buckets.count
        XCTAssertGreaterThan(kept, 50)
        // NTP nudges.
        for back in [0.02, 59] { var l = lived; l.advance(to: lived.twin.timestamp.addingTimeInterval(-back), holding: sample(50), habit: habit); XCTAssertEqual(l.twin, lived.twin); XCTAssertEqual(l.buckets, lived.buckets) }
        // Half an hour back: the body clock keeps its phase, the current hour starts over, and ticks count at once.
        var l = lived; let now = at(3, 25, 12)
        l.advance(to: now, holding: sample(50), habit: habit)
        XCTAssertEqual(l.twin.timestamp, now); XCTAssertEqual(l.twin.x, lived.twin.x); XCTAssertEqual(l.dlmo, lived.dlmo); XCTAssertEqual(l.buckets.count, kept - 1)
        l.advance(to: at(3, 25, 13), holding: nil, habit: habit)
        XCTAssertEqual(l.buckets.last!.seconds, 3600, accuracy: 0.01); XCTAssertTrue(l.isPlausible)
        // A day back, and two months forward: start again, keep what is still the past.
        l = lived; l.advance(to: at(3, 24, 12), holding: nil, habit: habit)
        XCTAssertEqual(l.twin.timestamp, at(3, 24, 12)); XCTAssertTrue(l.buckets.allSatisfy { $0.hour < CircadianLedger.hourIndex(at(3, 24, 12)) }); XCTAssertFalse(l.buckets.isEmpty)
        l = lived; l.advance(to: at(5, 20, 12), holding: nil, habit: habit); XCTAssertEqual(l.twin.timestamp, at(5, 20, 12)); XCTAssertTrue(l.buckets.isEmpty)
        l = lived; l.advance(to: at(3, 29, 12), holding: nil, habit: habit); XCTAssertEqual(l.twin.timestamp, at(3, 29, 12), "four days asleep still advance")
    }

    // MARK: DLMO

    /// 5000 lux around DLMO pushes the model back over it, and it crosses again within the hour.
    func testABrightEveningCountsAsOneDLMO() {
        for start in stride(from: 19.0, through: 22, by: 0.25) {
            var l = CircadianLedger.seeded(at: at(1, 20, 12), habit: habit)
            live(&l, from: at(1, 20, 12), to: at(1, 24, 6), every: 120) { let h = Schedule.minutes(in: $0, calendar: ny) / 60; return h >= start && h < start + 1 ? 5000 : habit.medi(at: $0) }
            XCTAssertTrue(zip(l.dlmo, l.dlmo.dropFirst()).allSatisfy { $1.timeIntervalSince($0) > 12 * 3600 }, "pulse at \(start)")
            XCTAssertTrue((3 ... 4).contains(l.dlmo.count - 1), "pulse at \(start): \(l.dlmo.count - 1) after the assumed one")
        }
    }

    private func ledger(dlmo: [Date]) throws -> CircadianLedger {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CircadianLedger.seeded(at: dlmo.last!.addingTimeInterval(3600), habit: habit))) as! [String: Any]
        json["dlmo"] = dlmo.map(\.timeIntervalSinceReferenceDate)
        return try JSONDecoder().decode(CircadianLedger.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testDriftIsUnwrappedAndOnTheWallClock() throws {
        func drift(_ minutesPerDay: Double, from start: Date, nights: [Int] = Array(0 ..< 8), in c: Calendar = ny) throws -> Double? {
            try ledger(dlmo: nights.map { start.addingTimeInterval(Double($0) * (86400 + minutesPerDay * 60)) }).dlmoDriftMinutesPerDay(in: c)
        }
        XCTAssertEqual(try drift(0, from: at(1, 5, 21))!, 0, accuracy: 1e-6); XCTAssertEqual(try drift(12, from: at(1, 5, 21))!, 12, accuracy: 1e-6); XCTAssertEqual(try drift(-9, from: at(1, 5, 21))!, -9, accuracy: 1e-6)
        XCTAssertEqual(try drift(120, from: at(1, 5, 21))!, 120, accuracy: 1e-6, "16 hours in a week, through midnight"); XCTAssertEqual(try drift(-120, from: at(1, 5, 3))!, -120, accuracy: 1e-6)
        XCTAssertEqual(try drift(15, from: at(1, 5, 23, 50), nights: [0, 1, 4, 5, 9])!, 15, accuracy: 1e-6, "missing nights")
        XCTAssertNil(try drift(5, from: at(1, 5, 21), nights: [0, 1, 2]))
        // 21:00 on the wall clock every night, through both clock changes.
        for (month, day) in [(3, 5), (10, 29)] {
            let nights = (0 ..< 8).map { ny.date(byAdding: .day, value: $0, to: at(month, day, 21))! }
            XCTAssertEqual(try ledger(dlmo: nights).dlmoDriftMinutesPerDay(in: ny)!, 0, accuracy: 1e-6)
        }
    }

    // MARK: Scores and Process S

    func testScores() {
        func scored(_ medi: Double, _ from: (Int, Int), _ to: (Int, Int)) -> CircadianLedger {
            var l = CircadianLedger.seeded(at: at(3, 21, from.0, from.1), habit: habit); var t = at(3, 21, from.0, from.1)
            while t <= at(3, 21, to.0, to.1) { l.advance(to: t, holding: sample(medi), habit: habit); t.addTimeInterval(60) }
            return l
        }
        for (medi, want) in [(300.0, 100), (125, 50), (25, 10)] { XCTAssertEqual(scored(medi, (7, 0), (10, 0)).score(.morning), want) }
        for (medi, want) in [(8.0, 100), (31.6228, 50), (100, 0), (4000, 0)] { XCTAssertEqual(scored(medi, (20, 0), (23, 0)).score(.evening), want) }
        XCTAssertNil(scored(300, (7, 0), (7, 29)).score(.morning)); XCTAssertEqual(scored(300, (7, 0), (7, 30)).score(.morning), 100); XCTAssertNil(scored(300, (12, 0), (15, 0)).score(.morning))
        XCTAssertEqual(scored(8, (20, 0), (23, 0)).score(.evening, day: 20260321), 100); XCTAssertNil(scored(8, (20, 0), (23, 0)).score(.evening, day: 20260320))
    }

    /// By day the ceiling is 10,000, which stands for "none". Full sun is brighter than that and breaks nothing.
    func testDaylightIsNeverOverTheCeiling() {
        func compliance(_ phase: Phase, _ medi: Double, _ ceiling: Double) -> Double {
            var b = HourBucket(hour: 0, day: 0, phase: phase); b.add(LightSample(medi: medi, glare: 0, ceiling: ceiling, phase: phase, isAwake: true), for: 60); return b.compliance
        }
        for phase in [Phase.morning, .day] { XCTAssertEqual(compliance(phase, 80_000, 10_000), 1) }
        for phase in Phase.allCases where phase != .morning && phase != .day { XCTAssertEqual(compliance(phase, 11, 10), 0, "\(phase)"); XCTAssertEqual(compliance(phase, 10, 10), 1, "\(phase)") }
    }

    func testProcessS() {
        XCTAssertEqual(SleepPressure.habitual(hoursAwake: 16, hoursSinceWake: 0).level, 0.0928, accuracy: 1e-3)
        XCTAssertEqual(SleepPressure.habitual(hoursAwake: 16, hoursSinceWake: 16).level, 0.6234, accuracy: 1e-3)
        XCTAssertEqual(SleepPressure.habitual(hoursAwake: 16, hoursSinceWake: 24).level, SleepPressure.habitual(hoursAwake: 16, hoursSinceWake: 0).level, accuracy: 1e-9)
        XCTAssertEqual(CircadianLedger.seeded(at: at(1, 20, 23), habit: habit).pressure.level, 0.6234, accuracy: 1e-3)
        XCTAssertEqual(CircadianLedger.seeded(at: at(1, 20, 7), habit: habit).pressure.level, 0.0928, accuracy: 1e-3)
    }

    // MARK: A year of everything

    func testAYearOfUseStaysPlausible() {
        var rng = SystemRandomNumberGenerator()
        var l = CircadianLedger.seeded(at: at(1, 1, 8), habit: habit), t = at(1, 1, 8), here = ny, h = habit
        while t < at(12, 31, 8) {
            t.addTimeInterval([4, 60, 900, 3 * 3600, 9 * 3600, 30 * 3600].randomElement(using: &rng)! * .random(in: 0.5 ... 1.5, using: &rng))
            if Int.random(in: 0 ..< 400, using: &rng) == 0 { here = localCalendar(["America/New_York", "Asia/Tokyo", "Europe/London", "Australia/Lord_Howe", "America/St_Johns", "Pacific/Kiritimati"].randomElement(using: &rng)!) }
            if Int.random(in: 0 ..< 300, using: &rng) == 0 { h = LightHabit(wake: ClockTime.from(minutes: .random(in: 0 ..< 1440, using: &rng)), bed: ClockTime.from(minutes: .random(in: 0 ..< 1440, using: &rng)), calendar: here) }
            if Int.random(in: 0 ..< 200, using: &rng) == 0 { t.addTimeInterval(-.random(in: 0 ... 20_000, using: &rng)) }
            h.calendar = here
            let light = Bool.random(using: &rng) ? nil : sample(pow(10, .random(in: -2 ... 6, using: &rng)), glare: .random(in: -1 ... 2, using: &rng), ceiling: 8, awake: .random(using: &rng))
            l.advance(to: t, holding: light, habit: h)
            XCTAssertTrue(l.isPlausible, "\(t)")
            XCTAssertLessThanOrEqual(l.buckets.count, 168); XCTAssertLessThanOrEqual(l.dlmo.count, 8)
            for s in [l.score(.morning), l.score(.evening)] { if let s { XCTAssertTrue((0 ... 100).contains(s)) } }
        }
    }

    func testAdvanceIsCheap() {
        var l = CircadianLedger.seeded(at: at(3, 20, 12), habit: habit)
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0 ..< 5000 { l.advance(to: at(3, 20, 12).addingTimeInterval(Double(i) * 4), holding: sample(50), habit: habit) }
        let us = Double(DispatchTime.now().uptimeNanoseconds - t0) / 5000 / 1000
        let t1 = DispatchTime.now().uptimeNanoseconds
        _ = CircadianLedger.seeded(at: at(3, 20, 12), habit: habit)
        print("EMBER_LEDGER advance \(us) us per tick, seed \(Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e6) ms")
        XCTAssertLessThan(us, 200)
    }
}

final class LightPrescriptionTests: XCTestCase {
    private func plan(_ offset: Double, _ count: Int = 5) -> (days: [LightPrescription], shift: TravelShiftPlan, there: Calendar) {
        var home = Calendar(identifier: .gregorian); home.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!
        var there = home; there.timeZone = TimeZone(secondsFromGMT: Int((-5 + offset) * 3600))!
        let arrive = at(1, 10, 12, in: home)
        let l = CircadianLedger.seeded(at: arrive, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: home))
        let shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: arrive)
        return (l.lightPlan(count, from: arrive, shift: shift, wake: hm(7), bed: hm(23), calendar: there), shift, there)
    }

    func testDirectionsAndRemainingHours() {
        for o in [3.0, 6, 9, -3, -6, -9] {
            let p = plan(o).days
            XCTAssertEqual(p.first!.remainingHours, abs(o), accuracy: 0.4, "\(o) h"); XCTAssertEqual(p.first!.direction, o > 0 ? .earlier : .later)
            XCTAssertTrue(zip(p, p.dropFirst()).allSatisfy { $0.remainingHours > $1.remainingHours })
            for d in p { XCTAssertNil(d.seek.intersection(with: d.avoid).flatMap { $0.duration > 0 ? $0 : nil }) }
        }
        XCTAssertTrue(plan(0.5).days.isEmpty, "within an hour already")
        XCTAssertTrue(CircadianLedger.seeded(at: at(1, 10, 12), habit: habit).lightPlan(3, from: at(1, 10, 12), shift: TravelShiftPlan(destinationName: "x", offsetHours: 6, startDate: at(1, 10, 12)), wake: hm(7), bed: hm(7), calendar: ny).isEmpty)
    }

    /// Going west, the window opens the day before the minimum, so that day's schedule decides who is awake in it.
    func testSeekAwakeUsesTheScheduleOfTheDayTheWindowOpens() {
        for o in [-9.0, -6, 6, 9] {
            let (days, shift, there) = plan(o)
            for d in days {
                let t = shift.adjustedTimes(on: d.seek.start, wake: hm(7), bed: hm(23), calendar: there)
                let h = LightHabit(wake: t.wake, bed: t.bed, calendar: there)
                // Longest awake run inside the window, minute by minute.
                var best = 0, run = 0, m = d.seek.start.addingTimeInterval(30)
                while m < d.seek.end { run = h.isAwake(at: m) ? run + 1 : 0; best = max(best, run); m.addTimeInterval(60) }
                XCTAssertEqual((d.seekAwake?.duration ?? 0) / 60, Double(best), accuracy: 1.5, "offset \(o)")
                if let s = d.seekAwake { XCTAssertGreaterThanOrEqual(s.start, d.seek.start); XCTAssertLessThanOrEqual(s.end, d.seek.end) }
            }
        }
    }

    /// The same check in New York over the spring and autumn weekends, where a day isn't 24 hours.
    func testSeekAwakeAcrossClockChanges() {
        for (month, day) in [(3, 6), (3, 7), (3, 8), (10, 30), (10, 31), (11, 1)] { for o in [-6.0, 6] { for (wake, bed) in [(hm(7), hm(23)), (hm(2, 30), hm(18)), (hm(10), hm(1, 30))] {
            let now = at(month, day, 12)
            let l = CircadianLedger.seeded(at: now, habit: LightHabit(wake: wake, bed: bed, calendar: localCalendar("Etc/GMT+\(o > 0 ? 11 : 1)")))
            let shift = TravelShiftPlan(destinationName: "x", offsetHours: o, startDate: now)
            for d in l.lightPlan(3, from: now, shift: shift, wake: wake, bed: bed, calendar: ny) {
                let t = shift.adjustedTimes(on: d.seek.start, wake: wake, bed: bed, calendar: ny)
                let h = LightHabit(wake: t.wake, bed: t.bed, calendar: ny)
                var best = 0, run = 0, m = d.seek.start.addingTimeInterval(30)
                while m < d.seek.end { run = h.isAwake(at: m) ? run + 1 : 0; best = max(best, run); m.addTimeInterval(60) }
                XCTAssertEqual((d.seekAwake?.duration ?? 0) / 60, Double(best), accuracy: 1.5, "\(month)/\(day) \(o) \(t.wake.label)")
            }
        } } }
    }

    private func zone(_ hours: Double) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: Int(hours * 3600))!; return c }
    /// Body clock settled in zone `from`, traveler standing in zone `to`, trip entered as `offset`.
    private func first(from: Double, to: Double, offset: Double, daysIn: Double = 0) -> LightPrescription? {
        let start = at(1, 10, 12, in: zone(to)), now = start.addingTimeInterval(daysIn * 86400)
        let l = CircadianLedger.seeded(at: now, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: zone(from)))
        return l.lightPlan(1, from: now, shift: TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: start), wake: hm(7), bed: hm(23), calendar: zone(to)).first
    }

    /// The trip comes from two UTC offsets, so Los Angeles to Tokyo arrives as 17 hours east, clamped to 12. The body clock has
    /// 7 to go, the other way.
    func testATripOverTheDateLineGoesTheShortWay() throws {
        for (from, to, hours, way) in [(-8.0, 9.0, 7.0, LightPrescription.Direction.later), (-8, 11, 5, .later), (9, -8, 7, .earlier), (11, -8, 5, .earlier), (-5, 1, 6, .earlier), (1, -5, 6, .later), (-8, 5.5, 10.5, .later)] {
            let rx = try XCTUnwrap(first(from: from, to: to, offset: to - from))
            XCTAssertEqual(rx.direction, way, "\(from) to \(to)"); XCTAssertEqual(rx.remainingHours, hours, accuracy: 0.4, "\(from) to \(to)")
        }
    }

    /// Ember hides the new-time-zone prompt while a plan is stored, so the old one is still there on the way home.
    func testAFlightHomeTurnsThePlanAround() throws {
        // Six hours east, three and a half of them done, and home again.
        let rx = try XCTUnwrap(first(from: -1.5, to: -5, offset: 6, daysIn: 5))
        XCTAssertEqual(rx.direction, .later); XCTAssertEqual(rx.remainingHours, 3.5, accuracy: 0.4)
        XCTAssertNil(first(from: -3.5, to: -5, offset: 6, daysIn: 5), "a small overshoot is not a trip")
    }

    /// Someone whose light is unusual may never settle where the model puts them. The plan ends anyway.
    func testThePlanRunsOut() {
        XCTAssertNotNil(first(from: -5, to: 1, offset: 6, daysIn: 17.9)); XCTAssertNil(first(from: -5, to: 1, offset: 6, daysIn: 18.1))
        XCTAssertNotNil(first(from: -5, to: -3, offset: 2, daysIn: 6.9)); XCTAssertNil(first(from: -5, to: -3, offset: 2, daysIn: 7.1))
    }

    /// Near the end the phase wobbles by more than the last hour within a day, and the plan used to come and go with it.
    func testThePlanEndsOnce() {
        var flickers = 0
        for offset in [-9.0, -7, -5, -3, 3, 4, 5, 6, 7, 8, 9] {
            let there = zone(-5 + offset), start = at(1, 10, 12, in: there)
            var l = CircadianLedger.seeded(at: start, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: zone(-5))), switches = 0, was: Bool?
            let shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: start)
            for i in 0 ..< 28 * 96 {
                let t = start.addingTimeInterval(Double(i) * 900), times = shift.adjustedTimes(on: t, wake: hm(7), bed: hm(23), calendar: there)
                let h = LightHabit(wake: times.wake, bed: times.bed, calendar: there)
                l.advance(to: t, holding: h.isAwake(at: t) ? sample(h.medi(at: t)) : nil, habit: h)
                let on = !l.lightPlan(1, from: t, shift: shift, wake: hm(7), bed: hm(23), calendar: there).isEmpty
                if let was, was != on { switches += 1 }
                was = on
            }
            XCTAssertEqual(was, false); XCTAssertLessThanOrEqual(switches, 3, "\(offset) h"); if switches > 1 { flickers += 1 }
        }
        XCTAssertLessThanOrEqual(flickers, 1)
    }

    /// Closed loop: following the windows is never slower than living on local time, east or west.
    func testFollowingTheWindowsHelps() {
        func days(_ offset: Double, follow: Bool) -> Double {
            var home = Calendar(identifier: .gregorian); home.timeZone = TimeZone(secondsFromGMT: -5 * 3600)!
            var there = home; there.timeZone = TimeZone(secondsFromGMT: Int((-5 + offset) * 3600))!
            let arrive = at(1, 10, 12, in: home), target = CircadianLedger.targetCBTMinHour(wake: hm(7), bed: hm(23))
            var l = CircadianLedger.seeded(at: arrive, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: home))
            let shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: arrive)
            var rx: LightPrescription?
            for i in 0 ..< 30 * 96 {
                let t = arrive.addingTimeInterval(Double(i) * 900)
                if i % 16 == 0 { rx = l.lightPlan(1, from: t, shift: shift, wake: hm(7), bed: hm(23), calendar: there).first }
                let times = follow ? shift.adjustedTimes(on: t, wake: hm(7), bed: hm(23), calendar: there) : (hm(7), hm(23))
                let h = LightHabit(wake: times.0, bed: times.1, calendar: there)
                var lux = h.medi(at: t)
                if follow, let rx, h.isAwake(at: t) { if rx.seek.contains(t) { lux = 1000 } else if rx.avoid.contains(t) { lux = 3 } }
                l.advance(to: t, holding: sample(lux, awake: h.isAwake(at: t)), habit: h)
                if i % 96 == 95, abs(circular(l.twin.estimatedCBTMinHour(calendar: there) - target)) < 1 { return Double(i + 1) / 96 }
            }
            return 99
        }
        for o in [3.0, 6, 9, -3, -6, -9] { let a = days(o, follow: true), b = days(o, follow: false); print("EMBER_JETLAG \(o) h: \(a) days with the windows, \(b) without"); XCTAssertLessThanOrEqual(a, b) }
    }

    func testSummaryShiftsTheScheduleItself() {
        let arrive = at(1, 10, 12), shift = TravelShiftPlan(destinationName: "x", offsetHours: 6, startDate: arrive)
        // Day one of the plan wakes at 13:00, so noon still belongs to the day before.
        let lived = LightHabit(wake: hm(13), bed: hm(5), calendar: ny)
        var l = CircadianLedger.seeded(at: at(1, 10, 13), habit: lived); var t = at(1, 10, 13)
        while t <= at(1, 10, 15) { l.advance(to: t, holding: sample(250), habit: lived); t.addTimeInterval(60) }
        let s = l.summary(at: at(1, 10, 15), habit: habit, travel: shift)
        XCTAssertEqual(s.morningLight, 100); XCTAssertNil(s.eveningLight); XCTAssertNotNil(s.prescription); XCTAssertEqual(s.zone, l.twin.prcZone)
        XCTAssertNil(l.summary(at: at(1, 10, 15), habit: habit, travel: nil).prescription)
    }

    /// "Seek light until 22:00" and a 12 for the evening would be two opposite instructions.
    func testScoresStayQuietWhereThePlanAsksForTheOpposite() throws {
        func summary(_ offset: Double, day: Int, hour: Int) -> CircadianSummary {
            let there = zone(-5 + offset), start = at(1, 10, 1, in: there), now = at(1, 10 + day, hour, in: there)
            let shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: start)
            var l = CircadianLedger.seeded(at: start, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: zone(-5))), t = start
            while t <= now {
                let times = shift.adjustedTimes(on: t, wake: hm(7), bed: hm(23), calendar: there), lived = LightHabit(wake: times.wake, bed: times.bed, calendar: there)
                l.advance(to: t, holding: lived.isAwake(at: t) ? sample(200) : nil, habit: lived); t.addTimeInterval(300)
            }
            return l.summary(at: now, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: there), travel: shift)
        }
        // Six hours west the first day runs from 1:00 to 17:00. Light in its evening is the point, and none until 4:00.
        let west = summary(-6, day: 0, hour: 17)
        XCTAssertEqual(try XCTUnwrap(west.prescription).direction, .later); XCTAssertNil(west.eveningLight); XCTAssertNil(west.morningLight)
        // Nine hours east it starts at 16:00, an hour after the body's night. Light is right from the start.
        let east = summary(9, day: 0, hour: 19)
        XCTAssertEqual(try XCTUnwrap(east.prescription).direction, .earlier); XCTAssertEqual(east.morningLight, 80)
        // Three days later the schedule is ahead of the body: up at 11:30, and no light until after 13:00.
        let ahead = summary(9, day: 3, hour: 15), rx = try XCTUnwrap(ahead.prescription)
        XCTAssertEqual(rx.direction, .earlier); XCTAssertGreaterThan(rx.avoid.end, at(1, 13, 12, 30, in: zone(4))); XCTAssertNil(ahead.morningLight)
    }

    /// Tonight's DLMO moves the plan on to the next windows and midnight moves the schedule. Neither may bring back or take away the
    /// score of a morning that is over.
    func testAScoreStaysPutOnceTheMorningIsOver() {
        var hidden = 0, scored = 0
        for offset in [-10.0, -8, -5, -3, 3, 5, 6, 8, 9] { for land in [8, 15, 21] {
            let there = zone(-5 + offset), start = at(1, 10, land, in: there), shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: start)
            let plain = LightHabit(wake: hm(7), bed: hm(23), calendar: there)
            var l = CircadianLedger.seeded(at: start, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: zone(-5))), t = start, seen: [Int: Set<Bool>] = [:]
            while t < start.addingTimeInterval(12 * 86400) {
                let times = shift.adjustedTimes(on: t, wake: hm(7), bed: hm(23), calendar: there), lived = LightHabit(wake: times.wake, bed: times.bed, calendar: there)
                l.advance(to: t, holding: lived.isAwake(at: t) ? sample(lived.medi(at: t)) : nil, habit: lived)
                if lived.elapsed(at: t) > 190 { seen[lived.day(at: t), default: []].insert(l.summary(at: t, habit: plain, travel: shift).morningLight == nil) }
                t.addTimeInterval(900)
            }
            for (day, states) in seen { XCTAssertEqual(states.count, 1, "\(offset) h landing \(land), \(day)"); if states == [true] { hidden += 1 } else { scored += 1 } }
        } }
        XCTAssertGreaterThan(hidden, 30); XCTAssertGreaterThan(scored, 30)
    }

    /// Any recent CBTmin will do: the windows are the ones that are open or come next.
    func testWhichNightTheMinimumIsFromMakesNoDifference() {
        let there = zone(1), start = at(1, 10, 12, in: there), shift = TravelShiftPlan(destinationName: "x", offsetHours: 6, startDate: start)
        for hour in 0 ..< 24 {
            func days(_ minimum: Date) -> [LightPrescription] { LightPrescription.days(3, from: start.addingTimeInterval(Double(hour) * 3600), minimum: minimum, targetCBTMinHour: 4, shift: shift, wake: hm(7), bed: hm(23), calendar: there) }
            let last = at(1, 10, 10, in: there), plan = days(last)
            XCTAssertEqual(plan.count, 3); XCTAssertEqual(plan[0].remainingHours, 6, accuracy: 1e-9)
            XCTAssertGreaterThan(plan[0].seek.end, start.addingTimeInterval(Double(hour) * 3600)); XCTAssertLessThan(plan[0].seek.end, start.addingTimeInterval(Double(hour + 24) * 3600 + 1))
            for nights in [-3.0, -1, 1, 2] { XCTAssertEqual(days(last.addingTimeInterval(nights * 86400)), plan, "\(nights) nights, \(hour):00") }
        }
    }

    /// A plan asked for as of this morning is the one this morning had, whatever has happened since.
    func testAPlanCanBeAskedForAsOfEarlier() throws {
        for offset in [-9.0, -5, 5, 8] {
            let there = zone(-5 + offset), start = at(1, 10, 12, in: there), shift = TravelShiftPlan(destinationName: "x", offsetHours: offset, startDate: start)
            var l = CircadianLedger.seeded(at: start, habit: LightHabit(wake: hm(7), bed: hm(23), calendar: zone(-5))), asked: [(Date, LightPrescription?)] = []
            for i in 0 ..< 5 * 96 {
                let t = start.addingTimeInterval(Double(i) * 900), times = shift.adjustedTimes(on: t, wake: hm(7), bed: hm(23), calendar: there)
                let h = LightHabit(wake: times.wake, bed: times.bed, calendar: there)
                l.advance(to: t, holding: h.isAwake(at: t) ? sample(h.medi(at: t)) : nil, habit: h)
                func plan(_ date: Date) -> LightPrescription? { l.lightPlan(1, from: date, shift: shift, wake: hm(7), bed: hm(23), calendar: there).first }
                if i > 96, i % 24 == 0 { asked.append((t, plan(t))) }
                for (date, then) in asked where t.timeIntervalSince(date) < 86400 { XCTAssertEqual(plan(date), then, "\(offset) h") }
            }
            XCTAssertNotNil(asked.first?.1)
        }
    }

    func testSummaryDoesNotWaitForATick() {
        for (hour, minute) in [(9, 40), (14, 0), (21, 30), (23, 20)] { for gap in [0.0, 61, 1500, 5400] {
            var l = CircadianLedger.seeded(at: at(1, 20, 7), habit: habit), t = at(1, 20, 7)
            while t <= at(1, 20, hour, minute) { l.advance(to: t, holding: sample(60), habit: habit); t.addTimeInterval(120) }
            let now = l.twin.timestamp.addingTimeInterval(gap), before = l.summary(at: now, habit: habit, travel: nil), unticked = l
            XCTAssertEqual(l, unticked, "asking changes nothing")
            l.advance(to: now, holding: nil, habit: habit)
            XCTAssertEqual(l.summary(at: now, habit: habit, travel: nil), before, "\(hour):\(minute) + \(gap) s")
        } }
    }

    /// Tokyo to Honolulu: January 10 happens twice.
    func testARepeatedDateStartsItsOwnScore() {
        let tokyo = zone(9), honolulu = zone(-10)
        let over = LightHabit(wake: hm(7), bed: hm(23), calendar: tokyo), back = LightHabit(wake: hm(7), bed: hm(23), calendar: honolulu)
        var l = CircadianLedger.seeded(at: at(1, 10, 7, in: tokyo), habit: over), t = at(1, 10, 7, in: tokyo)
        while t <= at(1, 10, 10, in: tokyo) { l.advance(to: t, holding: sample(300), habit: over); t.addTimeInterval(60) }
        XCTAssertEqual(l.summary(at: at(1, 10, 10, in: tokyo), habit: over, travel: nil).morningLight, 100)
        l.advance(to: at(1, 10, 8, in: honolulu), holding: nil, habit: back); t = at(1, 10, 8, in: honolulu)
        XCTAssertNil(l.summary(at: t, habit: back, travel: nil).morningLight, "nothing seen yet this morning")
        while t <= at(1, 10, 9, in: honolulu) { l.advance(to: t, holding: sample(25), habit: back); t.addTimeInterval(60) }
        XCTAssertEqual(l.summary(at: at(1, 10, 9, in: honolulu), habit: back, travel: nil).morningLight, 10)

        // The evening happens twice too: bright at the airport, dim after landing. Only the second is tonight's.
        l = CircadianLedger.seeded(at: at(1, 10, 19, in: tokyo), habit: over); t = at(1, 10, 19, in: tokyo)
        while t <= at(1, 10, 21, 30, in: tokyo) { l.advance(to: t, holding: sample(200), habit: over); t.addTimeInterval(60) }
        XCTAssertEqual(l.summary(at: t, habit: over, travel: nil).eveningLight, 0)
        l.advance(to: at(1, 10, 9, 55, in: honolulu), holding: nil, habit: back); t = at(1, 10, 9, 55, in: honolulu)
        while t <= at(1, 10, 23, in: honolulu) {
            l.advance(to: t, holding: sample(back.window(at: t, isAwake: true) == .evening ? 5 : 150), habit: back)
            let shown = l.summary(at: t, habit: back, travel: nil).eveningLight
            if t < at(1, 10, 20, 29, in: honolulu) { XCTAssertNil(shown, "not evening yet") } else if t > at(1, 10, 20, 31, in: honolulu) { XCTAssertEqual(shown, 100) }
            t.addTimeInterval(60)
        }
    }

    /// At midnight the weekend schedule takes over, and its evening starts later. The one under way is still tonight's.
    func testAnEveningSurvivesALaterBedtimeAtMidnight() {
        let friday = LightHabit(wake: hm(7), bed: hm(23, 30), calendar: ny), saturday = LightHabit(wake: hm(11), bed: hm(4), calendar: ny)
        var l = CircadianLedger.seeded(at: at(1, 9, 19), habit: friday), t = at(1, 9, 19)
        while t < at(1, 10, 2) {
            let h = t < at(1, 10, 0) ? friday : saturday
            l.advance(to: t, holding: sample(5), habit: h)
            if t > at(1, 9, 21, 1) { XCTAssertEqual(l.summary(at: t, habit: h, travel: nil).eveningLight, 100, "\(t)") }
            t.addTimeInterval(120)
        }
    }
}

final class CircadianLedgerStoreTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var url: URL { folder.appendingPathComponent("nested/circadian-ledger.json") }
    private var aside: URL { folder.appendingPathComponent("nested/circadian-ledger.corrupt.json") }
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func lived() -> CircadianLedger {
        var l = CircadianLedger.seeded(at: at(1, 20, 12), habit: habit), t = at(1, 20, 12)
        while t < at(1, 29, 12) { l.advance(to: t, holding: habit.isAwake(at: t) ? sample(habit.medi(at: t)) : nil, habit: habit); t.addTimeInterval(600) }
        l.advance(to: t, holding: nil, habit: habit)
        return l
    }

    func testRoundTripIsExact() {
        let store = CircadianLedgerStore.file(url), l = lived()
        XCTAssertNil(store.load()); XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "reading creates nothing")
        store.save(l); store.flushSave()
        XCTAssertEqual(CircadianLedgerStore.file(url).load(), l)
        XCTAssertEqual(l.buckets.count > 100, true); XCTAssertEqual(l.dlmo.count, 8)
        print("EMBER_LEDGER file \((try? Data(contentsOf: url).count) ?? 0) bytes for \(l.buckets.count) hours")
    }

    func testTornAndImplausibleFilesMoveAside() throws {
        let store = CircadianLedgerStore.file(url); store.save(lived()); store.flushSave()
        let good = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        func edited(_ edit: (inout [String: Any]) -> Void) throws -> Data { var j = good; edit(&j); return try JSONSerialization.data(withJSONObject: j) }
        func bucket(_ key: String, _ value: Any) throws -> Data { try edited { var b = $0["buckets"] as! [[String: Any]]; b[3][key] = value; $0["buckets"] = b } }
        func twin(_ key: String, _ value: Any) throws -> Data { try edited { var t = $0["twin"] as! [String: Any]; t[key] = value; $0["twin"] = t } }
        let cases: [(String, Data)] = try [
            ("torn", Data("{\"version\":1,\"tw".utf8)), ("empty", Data()), ("array", Data("[]".utf8)), ("no version", edited { $0["version"] = nil }), ("old version", edited { $0["version"] = 0 }),
            ("radius", twin("x", 9)), ("n", twin("n", 1.5)), ("date", twin("timestamp", 1e300)), ("pressure", edited { $0["pressure"] = ["level": 1.2] }),
            ("long hour", bucket("seconds", 3700)), ("negative", bucket("seconds", -1)), ("medi", bucket("mediSeconds", 1e12)), ("negative medi", bucket("mediSeconds", -5)), ("glare", bucket("peakGlare", 1.5)), ("compliant", bucket("compliantSeconds", 3700)),
            ("credit", bucket("morning", ["day": 20260120, "seconds": 10, "earned": 50])), ("phase", bucket("phase", "dusk")), ("order", bucket("hour", 1)), ("future", bucket("hour", 99_999_999)),
            ("nine nights", edited { $0["dlmo"] = (0 ..< 9).map { Double($0) } }), ("night order", edited { $0["dlmo"] = [5.0, 4.0] }), ("night ahead", edited { $0["dlmo"] = [1e12] }),
        ]
        for (name, data) in cases {
            try data.write(to: url); try? FileManager.default.removeItem(at: aside)
            XCTAssertNil(CircadianLedgerStore.file(url).load(), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), name); XCTAssertEqual(try Data(contentsOf: aside), data, name)
        }
        try JSONSerialization.data(withJSONObject: good).write(to: url); XCTAssertNotNil(CircadianLedgerStore.file(url).load())
    }

    func testANewerFileIsNeverTouched() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let newer = Data("{\"version\":2,\"twin\":\"reshaped\",\"future\":true}".utf8)
        for loads in [true, false] { // even by a store that never loaded first
            try newer.write(to: url)
            let store = CircadianLedgerStore.file(url, writeInterval: 0)
            if loads { XCTAssertNil(store.load()) }
            store.save(lived()); store.flushSave(); store.save(lived()); store.flushSave()
            XCTAssertEqual(try Data(contentsOf: url), newer); XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        }
    }

    /// A week of records behind a permission or disk error is worth more than the blank one this run would put in its place.
    func testAFileThatCannotBeReadIsLeftAlone() throws {
        let first = CircadianLedgerStore.file(url); first.save(lived()); first.flushSave()
        let kept = try Data(contentsOf: url)
        for loads in [true, false] {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
            let store = CircadianLedgerStore.file(url, writeInterval: 0)
            if loads { XCTAssertNil(store.load()) }
            store.save(.seeded(at: at(2, 1, 12), habit: habit)); store.flushSave()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            XCTAssertEqual(try Data(contentsOf: url), kept); XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        }
        XCTAssertNotNil(CircadianLedgerStore.file(url).load())
    }

    func testWritesAreThrottledAndTheLatestWins() throws {
        let store = CircadianLedgerStore.file(url, writeInterval: 0.6)
        var l = lived()
        func stamp() -> Date? { (try? JSONDecoder().decode(CircadianLedger.self, from: Data(contentsOf: url)))?.twin.timestamp }
        func pause(_ s: Double) { let done = expectation(description: "wait"); DispatchQueue.global().asyncAfter(deadline: .now() + s) { done.fulfill() }; self.wait(for: [done], timeout: s + 5) }
        store.save(l); pause(0.25)
        let first = stamp(); XCTAssertEqual(first, l.twin.timestamp, "the first goes out at once")
        for _ in 0 ..< 50 { l.advance(to: l.twin.timestamp.addingTimeInterval(4), holding: sample(20), habit: habit); store.save(l) }
        pause(0.05); XCTAssertEqual(stamp(), first, "the rest wait")
        pause(0.9); XCTAssertEqual(stamp(), l.twin.timestamp, "and only the latest is written")
        l.advance(to: l.twin.timestamp.addingTimeInterval(4), holding: nil, habit: habit); store.save(l); store.flushSave()
        XCTAssertEqual(stamp(), l.twin.timestamp, "flushing doesn't wait for the interval")
    }

    func testDisabledAndStandardStoresInTests() {
        let store = CircadianLedgerStore.disabled
        store.save(lived()); store.flushSave(); XCTAssertNil(store.load())
        XCTAssertTrue(CircadianLedgerStore.standard === store, "tests never touch the user's record")
    }
}

final class ScheduleBedtimeTests: XCTestCase {
    func testAnEveningTickAlwaysLandsInTheBreathWindow() {
        let plan = Schedule.plan(wake: hm(7), bed: hm(23), sunrise: nil, sunset: nil, calendar: ny)
        let bed = at(11, 4, 23)
        func next(_ now: Date) -> Date { Schedule.nextUpdate(after: now, plan: plan, active: true, pausedUntil: nil, calendar: ny)! }
        XCTAssertEqual(next(bed.addingTimeInterval(-10)), bed.addingTimeInterval(-6))
        XCTAssertEqual(next(bed.addingTimeInterval(-4)), bed)
        XCTAssertEqual(next(bed.addingTimeInterval(-1.5)).timeIntervalSince(bed), 0, accuracy: 1e-5)
        XCTAssertEqual(next(bed.addingTimeInterval(-0.005)).timeIntervalSince(bed), 3.995, accuracy: 1e-5, "too close to aim for")
        // AppModel takes a new deadline within 0.1 s of the timer that is firing for the same one, and never sets it.
        for left in [0.011, 0.05, 0.1, 0.149] { XCTAssertEqual(next(bed.addingTimeInterval(-left)).timeIntervalSince(bed.addingTimeInterval(-left)), 0.15, accuracy: 1e-5) }
        // From any point in the last minutes, with timers as late as AppModel lets them be.
        for _ in 0 ..< 3000 {
            var t = bed.addingTimeInterval(-.random(in: 0 ... 60)), landed = false
            while t < bed.addingTimeInterval(6) {
                let elapsed = Schedule.minutesBetween(Double(plan.wake.minutes), Schedule.minutes(in: t, calendar: ny))
                if WindDownCue.isBedtimeBreathWindow(elapsed: elapsed, plan: plan) { landed = true; break }
                let n = next(t); t = n.addingTimeInterval(.random(in: 0 ... min(0.8, n.timeIntervalSince(t) / 5)))
            }
            XCTAssertTrue(landed)
        }
    }

    /// Closer deadlines than 0.1 s get lost in AppModel, and Ember then stands still until something else wakes it. Midnight used to
    /// cut them shorter, which is bedtime itself for a schedule that ends at 24:00.
    func testNoDeadlineIsTooCloseToSet() {
        for (wake, bed) in [(hm(8), hm(0)), (hm(9), hm(1)), (hm(7), hm(23)), (hm(22), hm(14)), (hm(7), hm(8))] {
            let plan = Schedule.plan(wake: wake, bed: bed, sunrise: nil, sunset: nil, calendar: ny)
            func left(_ now: Date) -> Double { Schedule.nextUpdate(after: now, plan: plan, active: true, pausedUntil: nil, calendar: ny)!.timeIntervalSince(now) }
            for edge in [at(11, 4, 0), at(11, 4, 1), at(11, 4, 5), at(11, 4, 20), at(11, 4, 23), at(3, 8, 3), at(11, 1, 1)] {
                for before in [0, 1e-4, 0.005, 0.05, 0.149, 0.2, 3.9, 4.05] { XCTAssertGreaterThan(left(edge.addingTimeInterval(-before)), 0.1499, "\(bed.label), \(before) s before \(edge)") }
            }
            for _ in 0 ..< 3000 { XCTAssertGreaterThan(left(at(11, 4, 0).addingTimeInterval(.random(in: 0 ..< 86400))), 0.1499) }
        }
    }

    func testPhaseSurvivesJSON() throws {
        for p in Phase.allCases { XCTAssertEqual(try JSONDecoder().decode([Phase].self, from: JSONEncoder().encode([p])), [p]) }
    }
}
