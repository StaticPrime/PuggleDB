import Foundation

/// A BSON datetime: signed milliseconds since the Unix epoch, UTC.
///
/// The ISO-8601 conversion is done arithmetically (proleptic Gregorian calendar) rather than
/// with a `DateFormatter`, so it's locale-free, allocation-light and exact to the millisecond.
public struct BSONDate: Sendable, Hashable, Comparable {
    public var millisecondsSinceEpoch: Int64

    public init(millisecondsSinceEpoch: Int64) {
        self.millisecondsSinceEpoch = millisecondsSinceEpoch
    }

    /// Truncates to whole milliseconds, like the server does.
    public init(_ date: Date) {
        millisecondsSinceEpoch = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    public var date: Date { Date(timeIntervalSince1970: TimeInterval(millisecondsSinceEpoch) / 1000) }

    public static func < (lhs: BSONDate, rhs: BSONDate) -> Bool {
        lhs.millisecondsSinceEpoch < rhs.millisecondsSinceEpoch
    }

    // MARK: ISO-8601

    private static let millisecondsPerDay: Int64 = 86_400_000

    /// `2026-09-28T14:03:11.000Z` — always three fraction digits. Nil outside years 0000–9999,
    /// which ISO-8601's four-digit year can't express.
    public var iso8601String: String? {
        let (days, millisecondOfDay) = Self.floorDivide(millisecondsSinceEpoch, Self.millisecondsPerDay)
        let civil = CivilDate(days: days)
        guard (0...9999).contains(civil.year) else { return nil }
        let hour = millisecondOfDay / 3_600_000
        let minute = millisecondOfDay / 60_000 % 60
        let second = millisecondOfDay / 1000 % 60
        let millisecond = millisecondOfDay % 1000
        return Self.pad(civil.year, 4) + "-" + Self.pad(civil.month, 2) + "-" + Self.pad(civil.day, 2)
            + "T" + Self.pad(hour, 2) + ":" + Self.pad(minute, 2) + ":" + Self.pad(second, 2)
            + "." + Self.pad(millisecond, 3) + "Z"
    }

    /// Parses `YYYY-MM-DD`, optionally followed by `THH:MM[:SS[.fraction]]` and a zone
    /// (`Z`, `±HH:MM` or `±HHMM`). A missing zone means UTC, as in the shell's `ISODate`.
    /// Fractions beyond milliseconds are truncated.
    public init?(iso8601 text: some StringProtocol) {
        var scanner = ISOScanner(Array(text.utf8))
        guard let year = scanner.digits(4), scanner.skip("-"),
              let month = scanner.digits(2), scanner.skip("-"),
              let day = scanner.digits(2),
              (1...12).contains(month), (1...CivilDate.daysInMonth(year: year, month: month)).contains(day)
        else { return nil }

        var time = ISOScanner.TimeOfDay()
        if scanner.skip("T") || scanner.skip("t") || scanner.skip(" ") {
            guard let parsed = scanner.timeOfDay() else { return nil }
            time = parsed
        }
        guard scanner.isAtEnd else { return nil }
        let days = CivilDate(year: year, month: month, day: day).days
        millisecondsSinceEpoch = days * Self.millisecondsPerDay + time.millisecondOfDay - time.offsetMinutes * 60_000
    }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> (quotient: Int64, remainder: Int64) {
        let quotient = value / divisor
        let remainder = value % divisor
        return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
    }

    private static func pad(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }
}

/// A tiny cursor over ASCII bytes for `BSONDate(iso8601:)`.
private struct ISOScanner {
    private let bytes: [UInt8]
    private var index = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { index == bytes.count }

    mutating func skip(_ character: Unicode.Scalar) -> Bool {
        guard index < bytes.count, bytes[index] == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    mutating func digits(_ count: Int) -> Int64? {
        guard index + count <= bytes.count else { return nil }
        var value: Int64 = 0
        for offset in 0..<count {
            let byte = bytes[index + offset]
            guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int64(byte - UInt8(ascii: "0"))
        }
        index += count
        return value
    }

    /// One or more fraction digits, as milliseconds (truncated past three digits).
    mutating func fraction() -> Int64? {
        var millisecond: Int64 = 0
        var count = 0
        while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
            if count < 3 { millisecond = millisecond * 10 + Int64(bytes[index] - UInt8(ascii: "0")) }
            count += 1
            index += 1
        }
        guard count > 0 else { return nil }
        if count < 3 {
            for _ in count..<3 { millisecond *= 10 }
        }
        return millisecond
    }

    mutating func sign() -> Int64? {
        if skip("+") { return 1 }
        if skip("-") { return -1 }
        return nil
    }

    struct TimeOfDay {
        var millisecondOfDay: Int64 = 0
        /// Minutes east of UTC (`+02:00` is 120).
        var offsetMinutes: Int64 = 0
    }

    /// `HH:MM[:SS[.fraction]]` then an optional zone: `Z`, `±HH:MM` or `±HHMM`.
    mutating func timeOfDay() -> TimeOfDay? {
        guard let hour = digits(2), skip(":"), let minute = digits(2), (0...23).contains(hour), (0...59).contains(minute) else {
            return nil
        }
        var second: Int64 = 0
        var millisecond: Int64 = 0
        if skip(":") {
            guard let parsed = digits(2), (0...59).contains(parsed) else { return nil }
            second = parsed
            if skip(".") {
                guard let fraction = fraction() else { return nil }
                millisecond = fraction
            }
        }
        var time = TimeOfDay(millisecondOfDay: ((hour * 60 + minute) * 60 + second) * 1000 + millisecond)
        if skip("Z") || skip("z") { return time }
        if let sign = sign() {
            guard let offsetHour = digits(2), (0...23).contains(offsetHour) else { return nil }
            _ = skip(":")
            guard let offsetMinute = digits(2), (0...59).contains(offsetMinute) else { return nil }
            time.offsetMinutes = sign * (offsetHour * 60 + offsetMinute)
        }
        return time
    }
}

/// A proleptic Gregorian date, converted to and from days since the Unix epoch with Howard
/// Hinnant's `days_from_civil` / `civil_from_days` algorithms (exact for any Int64 year range).
private struct CivilDate {
    var year: Int64
    var month: Int64
    var day: Int64

    init(year: Int64, month: Int64, day: Int64) {
        self.year = year
        self.month = month
        self.day = day
    }

    init(days: Int64) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthPrime = (5 * dayOfYear + 2) / 153
        day = dayOfYear - (153 * monthPrime + 2) / 5 + 1
        month = monthPrime < 10 ? monthPrime + 3 : monthPrime - 9
        year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
    }

    var days: Int64 {
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func daysInMonth(year: Int64, month: Int64) -> Int64 {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func isLeap(_ year: Int64) -> Bool {
        year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
    }
}
