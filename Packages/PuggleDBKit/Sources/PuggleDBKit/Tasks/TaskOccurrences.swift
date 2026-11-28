import Foundation

/// When a schedule runs: the first time strictly after a date, within its start and end.
///
/// Times are whole seconds (daily, weekly and monthly ones whole minutes), and `start` counts to the second, as the
/// tasks' file keeps dates: a schedule and its runs read back from the file then give the same times as before they
/// were saved, so nothing runs twice.
enum TaskOccurrences {
    static func next(_ schedule: TaskSchedule, after date: Date, calendar: Calendar) -> Date? {
        guard schedule.isEnabled else { return nil }
        let start = Date(timeIntervalSinceReferenceDate: schedule.start.timeIntervalSinceReferenceDate.rounded(.down))
        // Strictly after both `date` and a second before `start`: at or after `start`, since times are whole seconds.
        let bound = max(date, start.addingTimeInterval(-1))
        let next: Date?
        switch schedule.recurrence {
        case .once(let time):
            next = time > bound ? time : nil
        case .every(let minutes):
            next = every(minutes, from: start, after: bound)
        case .daily(let hour, let minute):
            next = onDays(after: bound, hour: hour, minute: minute, searching: 2, calendar: calendar) { _, _ in true }
        case .weekly(let weekdays, let hour, let minute):
            next = onDays(after: bound, hour: hour, minute: minute, searching: 8, calendar: calendar) { parts, _ in
                parts.weekday.map(weekdays.contains) ?? false
            }
        case .monthly(let days, let hour, let minute):
            let wanted = days.filter { (1...31).contains($0) }
            guard !wanted.isEmpty else { return nil }
            next = onDays(after: bound, hour: hour, minute: minute, searching: 62, calendar: calendar) { parts, day in
                guard let dayOfMonth = parts.day, let last = calendar.range(of: .day, in: .month, for: day).map({ $0.upperBound - 1 }) else { return false }
                // A month without a chosen day runs on its last day, once however many of them it lacks.
                return wanted.contains(dayOfMonth) || (dayOfMonth == last && wanted.contains { $0 > last })
            }
        }
        guard let next else { return nil }
        if let end = schedule.end, next > end { return nil }
        return next
    }

    /// `start` and every so many real minutes after it: the first strictly after `bound`.
    private static func every(_ minutes: Int, from start: Date, after bound: Date) -> Date? {
        guard minutes > 0 else { return nil }
        guard bound >= start else { return start }
        let interval = Double(minutes) * 60
        let elapsed = bound.timeIntervalSince(start)
        var next = start.addingTimeInterval((elapsed / interval).rounded(.down) * interval + interval)
        // Rounding can land on `bound` itself.
        if next <= bound { next.addTimeInterval(interval) }
        return next
    }

    /// The first time strictly after `bound` at `hour:minute` on a day `matches` takes, looking at most `searching`
    /// days past `bound`'s. Each day is built from its date and the wall-clock time, so a day the clocks change on
    /// gives one time: a time the change skips comes as much later as the clocks went forward, and a time it repeats
    /// comes the first time.
    private static func onDays(after bound: Date, hour: Int, minute: Int, searching days: Int, calendar: Calendar,
                               matches: (DateComponents, Date) -> Bool) -> Date? {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        let first = calendar.dateComponents([.era, .year, .month, .day], from: bound)
        // Noon, which no clock change moves to another day.
        guard let firstNoon = calendar.date(from: DateComponents(era: first.era, year: first.year, month: first.month, day: first.day, hour: 12)) else {
            return nil
        }
        for offset in 0...days {
            guard let noon = calendar.date(byAdding: .day, value: offset, to: firstNoon) else { return nil }
            let parts = calendar.dateComponents([.era, .year, .month, .day, .weekday], from: noon)
            guard matches(parts, noon) else { continue }
            let wanted = DateComponents(era: parts.era, year: parts.year, month: parts.month, day: parts.day, hour: hour, minute: minute, second: 0)
            if let time = calendar.date(from: wanted), time > bound { return time }
        }
        return nil
    }
}
