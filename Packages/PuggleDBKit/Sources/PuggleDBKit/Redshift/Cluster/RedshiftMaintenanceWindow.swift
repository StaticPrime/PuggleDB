import Foundation

/// A provisioned cluster's weekly maintenance window, as AWS writes it in UTC (`PreferredMaintenanceWindow`:
/// "sun:05:00-sun:05:30", "sun:23:15-mon:03:15"), told in words in UTC and in the Mac's time zone.
public struct RedshiftMaintenanceWindow: Hashable, Sendable {
    /// The day it starts and ends, 1 for Sunday to 7 for Saturday (as `Calendar` numbers weekdays).
    public var startDay: Int
    public var endDay: Int
    /// The minute of the day, in UTC, it starts and ends at.
    public var startMinute: Int
    public var endMinute: Int

    static let days = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// The window AWS wrote; nil when it isn't in AWS's form.
    public init?(_ text: String) {
        let halves = text.trimmingCharacters(in: .whitespaces).lowercased().split(separator: "-", omittingEmptySubsequences: false)
        guard halves.count == 2, let start = Self.point(halves[0]), let end = Self.point(halves[1]) else { return nil }
        (startDay, startMinute) = start
        (endDay, endMinute) = end
    }

    /// "wed:07:30" as a weekday and a minute of the day.
    private static func point(_ text: Substring) -> (day: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let day = days.firstIndex(of: String(parts[0])), let hour = Int(parts[1]), let minute = Int(parts[2]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return (day + 1, hour * 60 + minute)
    }

    /// How long it lasts, in minutes (it may run over midnight, into the next week too).
    public var durationMinutes: Int {
        let week = 7 * 24 * 60
        let start = (startDay - 1) * 24 * 60 + startMinute
        let end = (endDay - 1) * 24 * 60 + endMinute
        return ((end - start) % week + week) % week
    }

    /// When it next starts after `date`.
    public func nextStart(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.utc
        let components = DateComponents(hour: startMinute / 60, minute: startMinute % 60, weekday: startDay)
        return calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime) ?? date
    }

    /// The window in words, in `timeZone`: "Sundays, 05:00–05:30 UTC", or across days "Sundays 23:15 to Mondays 03:15
    /// UTC". The days and times are as `timeZone` has them that week, in 24-hour time.
    public func description(in timeZone: TimeZone, now: Date = Date()) -> String {
        let start = nextStart(after: now)
        let end = start.addingTimeInterval(TimeInterval(durationMinutes * 60))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE"
        let startDayName = formatter.string(from: start) + "s"
        let endDayName = formatter.string(from: end) + "s"
        formatter.dateFormat = "HH:mm"
        let zone = timeZone.identifier == "UTC" || timeZone.identifier == "GMT" ? "UTC"
            : (timeZone.abbreviation(for: start) ?? timeZone.identifier)
        if calendar.isDate(start, inSameDayAs: end) || end.timeIntervalSince(start) == 0 {
            return "\(startDayName), \(formatter.string(from: start))–\(formatter.string(from: end)) \(zone)"
        }
        return "\(startDayName) \(formatter.string(from: start)) to \(endDayName) \(formatter.string(from: end)) \(zone)"
    }

    /// The window in words in UTC, as AWS keeps it.
    public var utcDescription: String { description(in: Self.utc) }

    static let utc = TimeZone(identifier: "UTC") ?? .gmt
}
