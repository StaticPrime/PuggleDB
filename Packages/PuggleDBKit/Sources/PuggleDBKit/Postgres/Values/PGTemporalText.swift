import Foundation

/// A moment read from a date, timestamp or time value's ISO text, as a day number and the microseconds into it, for
/// putting values in order without a calendar: "2026-11-28", "2026-11-28 10:20:30.5+05:30", "0044-03-15 BC",
/// "infinity".
struct PGInstant: Comparable {
    /// -1 for "-infinity", 1 for "infinity", 0 for a real moment.
    var infinity: Int
    /// The Julian day number (UTC for values with an offset).
    var day: Int64
    var microsecond: Int64
    /// The offset east of UTC in seconds, for times with a time zone (they're ordered by it when the moments tie).
    var offset: Int?

    static let microsecondsPerDay: Int64 = 86_400_000_000

    init(infinity: Int = 0, day: Int64 = 0, microsecond: Int64 = 0, offset: Int? = nil) {
        self.infinity = infinity
        self.offset = offset
        // Keep the microseconds within the day, carrying whole days over.
        var day = day
        var microsecond = microsecond
        if microsecond < 0 || microsecond >= Self.microsecondsPerDay {
            let carried = microsecond >= 0 ? microsecond / Self.microsecondsPerDay : (microsecond + 1) / Self.microsecondsPerDay - 1
            day += carried
            microsecond -= carried * Self.microsecondsPerDay
        }
        self.day = day
        self.microsecond = microsecond
    }

    static func < (lhs: PGInstant, rhs: PGInstant) -> Bool {
        if lhs.infinity != rhs.infinity { return lhs.infinity < rhs.infinity }
        if lhs.day != rhs.day { return lhs.day < rhs.day }
        if lhs.microsecond != rhs.microsecond { return lhs.microsecond < rhs.microsecond }
        // Equal moments in different zones: the server puts the one further west (the smaller offset) last.
        return (lhs.offset ?? 0) > (rhs.offset ?? 0)
    }
}

/// An interval as months, days and microseconds, ordered the way the server orders them: a month counts as 30 days
/// and a day as 24 hours.
struct PGIntervalValue: Comparable {
    var infinity: Int
    var months: Int64
    var days: Int64
    var microseconds: Int64

    /// The whole span as days and the microseconds left over.
    private var span: (days: Int64, microseconds: Int64) {
        let totalDays = months * 30 + days
        let day = PGInstant.microsecondsPerDay
        let carried = microseconds >= 0 ? microseconds / day : (microseconds + 1) / day - 1
        return (totalDays + carried, microseconds - carried * day)
    }

    static func < (lhs: PGIntervalValue, rhs: PGIntervalValue) -> Bool {
        if lhs.infinity != rhs.infinity { return lhs.infinity < rhs.infinity }
        let left = lhs.span
        let right = rhs.span
        return left.days != right.days ? left.days < right.days : left.microseconds < right.microseconds
    }

    static func == (lhs: PGIntervalValue, rhs: PGIntervalValue) -> Bool {
        lhs.infinity == rhs.infinity && (lhs.infinity != 0 || lhs.span == rhs.span)
    }
}

/// Reads the text the server writes for dates, times and intervals with `DateStyle` ISO (and any `IntervalStyle`).
enum PGTemporalText {
    // MARK: Dates and timestamps

    /// "2026-11-28", "0044-03-15 BC", "infinity", "-infinity".
    static func date(_ text: String) -> PGInstant? {
        var scanner = ByteScanner(text)
        if let infinity = scanner.infinity() { return PGInstant(infinity: infinity) }
        guard let (year, month, day) = scanner.isoDate() else { return nil }
        let bc = scanner.era()
        guard scanner.atEnd else { return nil }
        return PGInstant(day: julianDay(year: bc ? 1 - year : year, month: month, day: day))
    }

    /// "2026-11-28 10:20:30.123456", with an offset ("+05:30") for timestamptz, and " BC" after.
    static func timestamp(_ text: String) -> PGInstant? {
        var scanner = ByteScanner(text)
        if let infinity = scanner.infinity() { return PGInstant(infinity: infinity) }
        guard let (year, month, day) = scanner.isoDate() else { return nil }
        guard scanner.take(UInt8(ascii: " ")) || scanner.take(UInt8(ascii: "T")), let time = scanner.timeOfDay() else { return nil }
        let offset = scanner.offset()
        let bc = scanner.era()
        guard scanner.atEnd else { return nil }
        let julian = julianDay(year: bc ? 1 - year : year, month: month, day: day)
        return PGInstant(day: julian, microsecond: time - Int64(offset ?? 0) * 1_000_000)
    }

    /// "10:20:30.5", with an offset ("+05:30") for timetz.
    static func time(_ text: String) -> PGInstant? {
        var scanner = ByteScanner(text)
        guard let time = scanner.timeOfDay() else { return nil }
        let offset = scanner.offset()
        guard scanner.atEnd else { return nil }
        return PGInstant(microsecond: time - Int64(offset ?? 0) * 1_000_000, offset: offset)
    }

    /// The Julian day number of a date in the proleptic Gregorian calendar (year 0 is 1 BC), as the server counts.
    static func julianDay(year: Int, month: Int, day: Int) -> Int64 {
        var y = Int64(year)
        var m = Int64(month)
        if m > 2 {
            m += 1
            y += 4800
        } else {
            m += 13
            y += 4799
        }
        let century = floorDivide(y, 100)
        var julian = y * 365 - 32167
        julian += floorDivide(y, 4) - century + floorDivide(century, 4)
        julian += 7834 * m / 256 + Int64(day)
        return julian
    }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        value >= 0 ? value / divisor : -((-value + divisor - 1) / divisor)
    }

    static func isLeapYear(_ year: Int) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: isLeapYear(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    // MARK: Intervals

    /// An interval in any `IntervalStyle`: "1 year 2 mons 3 days 04:05:06.5" (postgres), "@ 1 year 2 mons ago"
    /// (postgres_verbose), "P1Y2M3DT4H5M6.5S" (iso_8601) or "1-2 3 4:05:06.5" (sql_standard); "infinity" too.
    static func interval(_ text: String) -> PGIntervalValue? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch trimmed {
        case "infinity", "+infinity": return PGIntervalValue(infinity: 1, months: 0, days: 0, microseconds: 0)
        case "-infinity": return PGIntervalValue(infinity: -1, months: 0, days: 0, microseconds: 0)
        default: break
        }
        if trimmed.hasPrefix("P") || trimmed.hasPrefix("-P") { return isoInterval(trimmed) }
        return wordInterval(trimmed)
    }

    /// The postgres, postgres_verbose and sql_standard styles: numbers with units, a time, and "ago".
    private static func wordInterval(_ text: String) -> PGIntervalValue? {
        var words = text.split(separator: " ").map(String.init)
        var negateAll = false
        if words.first == "@" { words.removeFirst() }
        if words.last == "ago" {
            negateAll = true
            words.removeLast()
        }
        guard !words.isEmpty else { return nil }
        var months: Int64 = 0
        var days: Int64 = 0
        var microseconds: Int64 = 0
        var index = 0
        var bareNumbers = 0
        while index < words.count {
            let word = words[index]
            if word.contains(":") {
                guard let time = signedTime(word) else { return nil }
                microseconds += time
                index += 1
                continue
            }
            if index + 1 < words.count, let unit = Unit(words[index + 1]) {
                guard let amount = PGDecimalText(word), amount.kind == .finite else { return nil }
                let (unitMonths, unitDays, unitMicroseconds) = unit.parts(of: amount)
                months += unitMonths
                days += unitDays
                microseconds += unitMicroseconds
                index += 2
                continue
            }
            // sql_standard: "1-2" is years and months, a lone number is days ("3 4:05:06") or seconds ("5").
            if let yearMonth = sqlYearMonth(word) {
                months += yearMonth
            } else if let number = Int64(word.hasPrefix("+") ? String(word.dropFirst()) : word) {
                bareNumbers += 1
                if index + 1 < words.count, words[index + 1].contains(":") {
                    days += number
                } else {
                    microseconds += number * 1_000_000
                }
            } else if let seconds = PGDecimalText(word), seconds.kind == .finite, bareNumbers == 0 {
                microseconds += Unit.second.parts(of: seconds).2
            } else {
                return nil
            }
            index += 1
        }
        let sign: Int64 = negateAll ? -1 : 1
        return PGIntervalValue(infinity: 0, months: months * sign, days: days * sign, microseconds: microseconds * sign)
    }

    /// "[+-]H+:MM[:SS[.ffffff]]" as signed microseconds.
    private static func signedTime(_ word: String) -> Int64? {
        var text = Substring(word)
        var negative = false
        if text.hasPrefix("-") || text.hasPrefix("+") {
            negative = text.hasPrefix("-")
            text = text.dropFirst()
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, let hours = Int64(parts[0]), let minutes = Int64(parts[1]) else { return nil }
        var micro = (hours * 3600 + minutes * 60) * 1_000_000
        if parts.count == 3 {
            guard let seconds = PGDecimalText(parts[2]), seconds.kind == .finite, !seconds.isNegative else { return nil }
            micro += Unit.second.parts(of: seconds).2
        }
        return negative ? -micro : micro
    }

    /// sql_standard's "Y-M" (or "-Y-M"), as months.
    private static func sqlYearMonth(_ word: String) -> Int64? {
        var text = Substring(word)
        var negative = false
        if text.hasPrefix("-") || text.hasPrefix("+") {
            negative = text.hasPrefix("-")
            text = text.dropFirst()
        }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let years = Int64(parts[0]), let months = Int64(parts[1]) else { return nil }
        let total = years * 12 + months
        return negative ? -total : total
    }

    /// iso_8601: "P1Y2M3DT4H5M6.5S", with a sign on any part ("P-1Y-2M3DT-4H").
    private static func isoInterval(_ text: String) -> PGIntervalValue? {
        var body = Substring(text)
        var negateAll = false
        if body.hasPrefix("-") {
            negateAll = true
            body = body.dropFirst()
        }
        guard body.hasPrefix("P") else { return nil }
        body = body.dropFirst()
        var months: Int64 = 0
        var days: Int64 = 0
        var microseconds: Int64 = 0
        var inTime = false
        var number = ""
        for character in body {
            if character == "T" {
                guard number.isEmpty else { return nil }
                inTime = true
                continue
            }
            if character.isNumber || character == "." || character == "-" || character == "+" {
                number.append(character)
                continue
            }
            guard let amount = PGDecimalText(number), amount.kind == .finite else { return nil }
            number = ""
            let unit: Unit
            switch (character, inTime) {
            case ("Y", false): unit = .year
            case ("M", false): unit = .month
            case ("W", false): unit = .week
            case ("D", false): unit = .day
            case ("H", true): unit = .hour
            case ("M", true): unit = .minute
            case ("S", true): unit = .second
            default: return nil
            }
            let parts = unit.parts(of: amount)
            months += parts.0
            days += parts.1
            microseconds += parts.2
        }
        guard number.isEmpty else { return nil }
        let sign: Int64 = negateAll ? -1 : 1
        return PGIntervalValue(infinity: 0, months: months * sign, days: days * sign, microseconds: microseconds * sign)
    }

    private enum Unit {
        case millennium, century, decade, year, month, week, day, hour, minute, second, millisecond, microsecond

        init?(_ word: String) {
            switch word.lowercased() {
            case "millennium", "millennia", "millenniums", "mil", "mils": self = .millennium
            case "century", "centuries", "cent", "c": self = .century
            case "decade", "decades", "dec", "decs": self = .decade
            case "year", "years", "yr", "yrs", "y": self = .year
            case "mon", "mons", "month", "months": self = .month
            case "week", "weeks", "w": self = .week
            case "day", "days", "d": self = .day
            case "hour", "hours", "hr", "hrs", "h": self = .hour
            case "min", "mins", "minute", "minutes", "m": self = .minute
            case "sec", "secs", "second", "seconds", "s": self = .second
            case "millisecond", "milliseconds", "msec", "msecs", "ms": self = .millisecond
            case "microsecond", "microseconds", "usec", "usecs", "us": self = .microsecond
            default: return nil
            }
        }

        /// An amount of this unit as months, days and microseconds; fractions spill into the smaller units the way
        /// the server spills them (a month is 30 days, a day 24 hours).
        func parts(of amount: PGDecimalText) -> (Int64, Int64, Int64) {
            let value = PGTemporalText.double(amount)
            switch self {
            case .millennium: return (Int64((value * 12_000).rounded(.towardZero)), 0, 0)
            case .century: return (Int64((value * 1_200).rounded(.towardZero)), 0, 0)
            case .decade: return (Int64((value * 120).rounded(.towardZero)), 0, 0)
            case .year: return (Int64((value * 12).rounded(.towardZero)), 0, 0)
            case .month:
                let whole = value.rounded(.towardZero)
                let fraction = value - whole
                let fractionDays = fraction * 30
                let days = fractionDays.rounded(.towardZero)
                return (Int64(whole), Int64(days), Int64(((fractionDays - days) * 86_400_000_000).rounded()))
            case .week, .day:
                let total = self == .week ? value * 7 : value
                let whole = total.rounded(.towardZero)
                return (0, Int64(whole), Int64(((total - whole) * 86_400_000_000).rounded()))
            case .hour: return (0, 0, PGTemporalText.microseconds(amount, scale: 3_600_000_000))
            case .minute: return (0, 0, PGTemporalText.microseconds(amount, scale: 60_000_000))
            case .second: return (0, 0, PGTemporalText.microseconds(amount, scale: 1_000_000))
            case .millisecond: return (0, 0, PGTemporalText.microseconds(amount, scale: 1_000))
            case .microsecond: return (0, 0, PGTemporalText.microseconds(amount, scale: 1))
            }
        }
    }

    /// An amount times `scale`, rounded to whole microseconds, exactly for the amounts intervals hold.
    static func microseconds(_ amount: PGDecimalText, scale: Int64) -> Int64 {
        guard !amount.digits.isEmpty else { return 0 }
        // The whole part and six decimal places (all an interval keeps), each times the scale.
        let rounded = amount.rounded(toScale: 6)
        // 0.d₁d₂… × 10^e: the first e digits are the whole part, the rest are the fraction.
        let digits = rounded.exponent >= 0 ? rounded.digits : Array(repeating: 0, count: -rounded.exponent) + rounded.digits
        let wholeCount = max(rounded.exponent, 0)
        var whole: Int64 = 0
        for position in 0..<wholeCount {
            guard whole < Int64.max / 10 else { return rounded.isNegative ? Int64.min : Int64.max }
            whole = whole * 10 + (position < digits.count ? Int64(digits[position]) : 0)
        }
        var millionths: Int64 = 0
        for position in wholeCount..<(wholeCount + 6) {
            millionths = millionths * 10 + (position < digits.count ? Int64(digits[position]) : 0)
        }
        let (product, overflow) = whole.multipliedReportingOverflow(by: scale)
        guard !overflow else { return rounded.isNegative ? Int64.min : Int64.max }
        let fraction = (millionths * scale + 500_000) / 1_000_000
        let value = product.addingReportingOverflow(fraction)
        guard !value.overflow else { return rounded.isNegative ? Int64.min : Int64.max }
        return rounded.isNegative ? -value.partialValue : value.partialValue
    }

    static func double(_ amount: PGDecimalText) -> Double {
        var text = amount.isNegative ? "-0." : "0."
        text += amount.digits.map { String($0) }.joined()
        text += "e\(amount.exponent)"
        return Double(text) ?? 0
    }
}

/// Reads ASCII text a byte at a time, for the fixed formats the server writes.
struct ByteScanner {
    let bytes: [UInt8]
    var index = 0

    init(_ text: String) {
        bytes = Array(text.utf8)
    }

    var atEnd: Bool { index == bytes.count }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        index += 1
        return true
    }

    /// Up to `maximum` digits (at least `minimum`), as a number.
    mutating func number(minimum: Int = 1, maximum: Int = 18) -> (value: Int, digits: Int)? {
        var value = 0
        var count = 0
        while count < maximum, let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
            count += 1
            index += 1
        }
        return count >= minimum ? (value, count) : nil
    }

    /// "infinity" or "-infinity", the whole text.
    mutating func infinity() -> Int? {
        switch String(decoding: bytes, as: UTF8.self) {
        case "infinity", "+infinity": return 1
        case "-infinity": return -1
        default: return nil
        }
    }

    /// "YYYY-MM-DD", the year with four or more digits.
    mutating func isoDate() -> (year: Int, month: Int, day: Int)? {
        guard let year = number(minimum: 4, maximum: 9), take(UInt8(ascii: "-")), let month = number(minimum: 2, maximum: 2),
              take(UInt8(ascii: "-")), let day = number(minimum: 2, maximum: 2) else { return nil }
        return (year.value, month.value, day.value)
    }

    /// "HH:MM:SS[.ffffff]" as microseconds since midnight.
    mutating func timeOfDay() -> Int64? {
        guard let hour = number(minimum: 1, maximum: 9), take(UInt8(ascii: ":")), let minute = number(minimum: 2, maximum: 2) else { return nil }
        var seconds = 0
        var fraction: Int64 = 0
        if take(UInt8(ascii: ":")) {
            guard let second = number(minimum: 2, maximum: 2) else { return nil }
            seconds = second.value
            if take(UInt8(ascii: ".")) {
                guard let digits = number(minimum: 1, maximum: 6) else { return nil }
                var scaled = Int64(digits.value)
                for _ in digits.digits..<6 { scaled *= 10 }
                fraction = scaled
                // More than six digits never come from the server; refuse them rather than guess.
                if let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") { return nil }
            }
        }
        return (Int64(hour.value) * 3600 + Int64(minute.value) * 60 + Int64(seconds)) * 1_000_000 + fraction
    }

    /// "+HH", "-HH:MM" or "+HH:MM:SS", as seconds east of UTC; nil when there's none.
    mutating func offset() -> Int? {
        guard let sign = peek, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") else { return nil }
        let start = index
        index += 1
        guard let hours = number(minimum: 2, maximum: 2) else {
            index = start
            return nil
        }
        var seconds = hours.value * 3600
        if take(UInt8(ascii: ":")) {
            guard let minutes = number(minimum: 2, maximum: 2) else { return nil }
            seconds += minutes.value * 60
            if take(UInt8(ascii: ":")) {
                guard let extra = number(minimum: 2, maximum: 2) else { return nil }
                seconds += extra.value
            }
        }
        return sign == UInt8(ascii: "-") ? -seconds : seconds
    }

    /// " BC" (true) or " AD"/nothing (false).
    mutating func era() -> Bool {
        let rest = String(decoding: bytes[index...], as: UTF8.self)
        if rest == " BC" {
            index = bytes.count
            return true
        }
        if rest == " AD" { index = bytes.count }
        return false
    }
}
