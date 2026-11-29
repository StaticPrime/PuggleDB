import Foundation

/// The unit a timestamp counts in, told by how many digits its whole part has.
public enum RedisTimestampUnit: String, Hashable, Sendable, CaseIterable {
    /// 10 digits (9 when negative).
    case seconds
    /// 13 digits (12 when negative).
    case milliseconds
    /// 16 digits (15 when negative).
    case microseconds
    /// 19 digits (18 when negative).
    case nanoseconds

    /// How many of the unit make a second.
    var perSecond: Int64 {
        switch self {
        case .seconds: 1
        case .milliseconds: 1000
        case .microseconds: 1_000_000
        case .nanoseconds: 1_000_000_000
        }
    }
}

/// A moment written as a number of seconds, milliseconds, microseconds or nanoseconds since 1970-01-01 UTC, the way
/// apps store times in Redis: “1764345909”, “1764345909250”, “1764345909.25”, “-86400000”.
public struct RedisTimestamp: Hashable, Sendable {
    /// The number as it was written (spaces around it trimmed).
    public var text: String
    /// What the number counts.
    public var unit: RedisTimestampUnit
    /// Whole seconds since 1970-01-01 UTC, rounded down.
    public var seconds: Int64
    /// Nanoseconds past `seconds`, from 0 up to 999,999,999.
    public var nanoseconds: Int

    /// Reads a timestamp: an optional minus sign, a whole part of 10, 13, 16 or 19 digits (9, 12, 15 or 18 when
    /// negative) that doesn’t start with 0, and optionally a decimal point and more digits. The count of digits says
    /// the unit (seconds, milliseconds, microseconds or nanoseconds); a fraction finer than a nanosecond is dropped.
    /// Nil for anything else.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var utf8 = Substring(trimmed).utf8[...]
        let negative = utf8.first == UInt8(ascii: "-")
        if negative { utf8 = utf8.dropFirst() }
        let whole = utf8.prefix { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        var rest = utf8.dropFirst(whole.count)
        var fraction = rest.dropFirst(rest.count)
        if let point = rest.first {
            guard point == UInt8(ascii: ".") else { return nil }
            rest = rest.dropFirst()
            fraction = rest
            guard !fraction.isEmpty, fraction.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
        }
        guard let first = whole.first, first != UInt8(ascii: "0") else { return nil }
        let unit: RedisTimestampUnit
        switch whole.count + (negative ? 1 : 0) {
        case 10: unit = .seconds
        case 13: unit = .milliseconds
        case 16: unit = .microseconds
        case 19: unit = .nanoseconds
        default: return nil
        }
        // At most 19 digits always fit in an unsigned 64-bit integer.
        let units = whole.reduce(UInt64(0)) { $0 * 10 + UInt64($1 - UInt8(ascii: "0")) }
        let perSecond = UInt64(unit.perSecond)
        let nanosecondsPerUnit = 1_000_000_000 / perSecond
        var nanoseconds = (units % perSecond) * nanosecondsPerUnit
        // The fraction of one unit, to the nanosecond.
        let fractionDigits = 9 - String(perSecond).count + 1
        if fractionDigits > 0 {
            let digits = Array(fraction.prefix(fractionDigits)) + Array(repeating: UInt8(ascii: "0"), count: max(0, fractionDigits - fraction.count))
            nanoseconds += digits.reduce(UInt64(0)) { $0 * 10 + UInt64($1 - UInt8(ascii: "0")) }
        }
        var seconds = Int64(units / perSecond)
        if negative {
            seconds = -seconds
            if nanoseconds > 0 {
                seconds -= 1
                nanoseconds = 1_000_000_000 - nanoseconds
            }
        }
        self.text = trimmed
        self.unit = unit
        self.seconds = seconds
        self.nanoseconds = Int(nanoseconds)
    }

    /// The moment as a date (to the precision a `Date` holds).
    public var date: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
    }

    /// The moment in ISO 8601, UTC: “2025-11-28T16:05:09.250Z”.
    public var iso8601: String {
        RedisFormatDates.iso8601(seconds: seconds, nanoseconds: nanoseconds)
    }
}
