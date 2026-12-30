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
