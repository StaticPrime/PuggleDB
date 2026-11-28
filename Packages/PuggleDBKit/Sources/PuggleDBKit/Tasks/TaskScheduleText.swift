import Foundation

/// A schedule in a few words, as the Tasks tab lists it: the sentence is English, as the app's are, and the dates,
/// times and numbers in it are written as the locale writes them.
enum TaskScheduleText {
    private static let weekdayNames = ["Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays"]

    /// What a schedule that can never run (no days, no minutes, a time that isn't one) says.
    private static let never = "Never"

    static func summary(_ schedule: TaskSchedule, calendar: Calendar, locale: Locale, now: Date) -> String {
        let writer = Writer(calendar: calendar, locale: locale)
        var text: String
        switch schedule.recurrence {
        case .once(let date):
            return "Once on " + writer.dateAndTime(date)
        case .every(let minutes):
            guard minutes > 0 else { return never }
            text = every(minutes, locale: locale)
        case .daily(let hour, let minute):
            guard let time = writer.time(hour: hour, minute: minute) else { return never }
            text = "Every day at " + time
        case .weekly(let weekdays, let hour, let minute):
            guard let days = days(weekdays, calendar: calendar), let time = writer.time(hour: hour, minute: minute) else { return never }
            text = days + " at " + time
        case .monthly(let days, let hour, let minute):
            guard let days = daysOfMonth(days), let time = writer.time(hour: hour, minute: minute) else { return never }
            text = days + " at " + time
        }
        if schedule.start > now { text += ", from " + writer.dateAndTime(schedule.start, timeUnlessWholeDay: true) }
        if let end = schedule.end { text += ", until " + writer.dateAndTime(end, timeUnlessWholeDay: true) }
        return text
    }

    private static func every(_ minutes: Int, locale: Locale) -> String {
        func count(_ value: Int, _ unit: String) -> String {
            value == 1 ? "Every " + unit : "Every " + value.formatted(.number.locale(locale)) + " " + unit + "s"
        }
        return minutes % 60 == 0 ? count(minutes / 60, "hour") : count(minutes, "minute")
    }

    /// "Mondays and Thursdays", in the calendar's week order; "Every day", "Weekdays" and "Weekends" for those sets.
    /// Nil for none.
    private static func days(_ weekdays: Set<Int>, calendar: Calendar) -> String? {
        let valid = weekdays.filter { (1...7).contains($0) }
        switch valid {
        case []: return nil
        case Set(1...7): return "Every day"
        case Set(2...6): return "Weekdays"
        case [1, 7]: return "Weekends"
        default:
            let ordered = valid.sorted { ($0 - calendar.firstWeekday + 7) % 7 < ($1 - calendar.firstWeekday + 7) % 7 }
            return TransferText.list(ordered.map { weekdayNames[$0 - 1] })
        }
    }

    /// "On the 1st and 15th of each month"; the 31st is the last day, which every month has. Nil for none.
    private static func daysOfMonth(_ days: Set<Int>) -> String? {
        let valid = days.filter { (1...31).contains($0) }.sorted()
        guard !valid.isEmpty else { return nil }
        let names = valid.map { $0 == 31 ? "last" : ordinal($0) }
        return "On the " + TransferText.list(names) + (valid.last == 31 ? " day" : "") + " of each month"
    }

    private static func ordinal(_ number: Int) -> String {
        let suffix = switch (number % 10, number % 100) {
        case (_, 11...13): "th"
        case (1, _): "st"
        case (2, _): "nd"
        case (3, _): "rd"
        default: "th"
        }
        return String(number) + suffix
    }

    /// Dates and times as the locale writes them, in the calendar and its time zone.
    private struct Writer {
        let calendar: Calendar
        let locale: Locale

        /// "Nov 28, 2026 at 3:00 AM"; with `timeUnlessWholeDay`, just the date when it's midnight or 11:59 PM, the start
        /// or end of a day.
        func dateAndTime(_ date: Date, timeUnlessWholeDay: Bool = false) -> String {
            let day = date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            if timeUnlessWholeDay, (parts.hour == 0 && parts.minute == 0) || (parts.hour == 23 && parts.minute == 59) { return day }
            return day + " at " + date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
        }

        /// A wall-clock time, "3:00 AM": formatted on a day in GMT, where no clock change can move it. Nil for one that
        /// isn't a time of day.
        func time(hour: Int, minute: Int) -> String? {
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = .gmt
            guard (0...23).contains(hour), (0...59).contains(minute),
                  let date = gregorian.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: hour, minute: minute)) else { return nil }
            return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: .gmt))
        }
    }
}
