import Foundation

/// MySQL’s dates and times as text, the way the server writes them: DATE `2024-05-08`, DATETIME and TIMESTAMP
/// `2024-05-08 12:35:29.123` with the column’s fractional digits, TIME `-838:59:59.000000` (negative, and past 24
/// hours), and zero dates as they are (`0000-00-00`, `2024-00-00`). Read from binary rows, and read from text and
/// written as binary parameters.
enum MySQLTemporalText {
    // MARK: From binary rows

    /// A binary-protocol DATE (0, 4, 7 or 11 bytes after the length byte; a time is left out).
    static func date(_ bytes: UnsafeRawBufferPointer) throws -> String {
        switch bytes.count {
        case 0: return "0000-00-00"
        case 4, 7, 11:
            var output: [UInt8] = []
            output.reserveCapacity(10)
            appendDate(year: Int(bytes[0]) | Int(bytes[1]) << 8, month: Int(bytes[2]), day: Int(bytes[3]), to: &output)
            return String(decoding: output, as: UTF8.self)
        default:
            throw MySQLValueError.length(bytes.count, of: "a date", expected: "0, 4, 7 or 11")
        }
    }

    /// A binary-protocol DATETIME or TIMESTAMP (0, 4, 7 or 11 bytes) with `decimals` fractional digits (with 31 for
    /// none fixed: six when there are microseconds).
    static func dateTime(_ bytes: UnsafeRawBufferPointer, decimals: UInt8) throws -> String {
        var parts = [0, 0, 0, 0, 0, 0]
        var micro = 0
        switch bytes.count {
        case 0: break
        case 4, 7, 11:
            parts[0] = Int(bytes[0]) | Int(bytes[1]) << 8
            parts[1] = Int(bytes[2])
            parts[2] = Int(bytes[3])
            if bytes.count >= 7 {
                parts[3] = Int(bytes[4])
                parts[4] = Int(bytes[5])
                parts[5] = Int(bytes[6])
            }
            if bytes.count == 11 { micro = Int(littleEndian(bytes, 7, 4)) }
        default:
            throw MySQLValueError.length(bytes.count, of: "a date and time", expected: "0, 4, 7 or 11")
        }
        var output: [UInt8] = []
        output.reserveCapacity(26)
        appendDate(year: parts[0], month: parts[1], day: parts[2], to: &output)
        output.append(UInt8(ascii: " "))
        appendClock(hours: parts[3], minutes: parts[4], seconds: parts[5], to: &output)
        appendFraction(micro, digits: fractionDigits(decimals, micro: micro), to: &output)
        return String(decoding: output, as: UTF8.self)
    }

    /// A binary-protocol TIME (0, 8 or 12 bytes): a sign, days, hours, minutes, seconds and microseconds, written as
    /// hours (at least two digits), minutes and seconds with `decimals` fractional digits.
    static func time(_ bytes: UnsafeRawBufferPointer, decimals: UInt8) throws -> String {
        var isNegative = false
        var hours = 0
        var minutes = 0
        var seconds = 0
        var micro = 0
        switch bytes.count {
        case 0: break
        case 8, 12:
            isNegative = bytes[0] != 0
            hours = Int(littleEndian(bytes, 1, 4)) * 24 + Int(bytes[5])
            minutes = Int(bytes[6])
            seconds = Int(bytes[7])
            if bytes.count == 12 { micro = Int(littleEndian(bytes, 8, 4)) }
        default:
            throw MySQLValueError.length(bytes.count, of: "a time", expected: "0, 8 or 12")
        }
        var output: [UInt8] = isNegative ? [UInt8(ascii: "-")] : []
        output.reserveCapacity(18)
        appendClock(hours: hours, minutes: minutes, seconds: seconds, to: &output)
        appendFraction(micro, digits: fractionDigits(decimals, micro: micro), to: &output)
        return String(decoding: output, as: UTF8.self)
    }

    /// How many fractional digits a value shows: the column’s, or six when it has microseconds and no fixed count.
    private static func fractionDigits(_ decimals: UInt8, micro: Int) -> Int {
        decimals <= 6 ? Int(decimals) : (micro == 0 ? 0 : 6)
    }

    /// An unsigned little-endian number of `count` bytes at `offset`.
    private static func littleEndian(_ bytes: UnsafeRawBufferPointer, _ offset: Int, _ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<count { value |= UInt32(bytes[offset + index]) << (8 * UInt32(index)) }
        return value
    }

    /// `YYYY-MM-DD`.
    private static func appendDate(year: Int, month: Int, day: Int, to output: inout [UInt8]) {
        appendDigits(year, width: 4, to: &output)
        output.append(UInt8(ascii: "-"))
        appendDigits(month, width: 2, to: &output)
        output.append(UInt8(ascii: "-"))
        appendDigits(day, width: 2, to: &output)
    }

    /// `hh:mm:ss`, hours at least two digits.
    private static func appendClock(hours: Int, minutes: Int, seconds: Int, to output: inout [UInt8]) {
        appendDigits(hours, width: 2, to: &output)
        output.append(UInt8(ascii: ":"))
        appendDigits(minutes, width: 2, to: &output)
        output.append(UInt8(ascii: ":"))
        appendDigits(seconds, width: 2, to: &output)
    }

    /// `.` and the first `digits` digits of the microseconds; nothing for no digits.
    private static func appendFraction(_ micro: Int, digits: Int, to output: inout [UInt8]) {
        guard digits > 0 else { return }
        output.append(UInt8(ascii: "."))
        var text: [UInt8] = []
        appendDigits(micro, width: 6, to: &text)
        output += text.prefix(digits)
    }

    /// A number’s decimal digits, zero-padded to at least `width`.
    private static func appendDigits(_ value: Int, width: Int, to output: inout [UInt8]) {
        var digits: [UInt8] = []
        var rest = Swift.max(value, 0)
        repeat {
            digits.append(UInt8(ascii: "0") + UInt8(rest % 10))
            rest /= 10
        } while rest > 0
        if digits.count < width { digits += Array(repeating: UInt8(ascii: "0"), count: width - digits.count) }
        output += digits.reversed()
    }

    // MARK: Reading text

    /// A date’s parts.
    struct DateParts: Hashable, Sendable {
        /// 0 to 9999.
        var year: Int
        /// 0 to 12 (0 in a zero date).
        var month: Int
        /// 0 to 31 (0 in a zero date).
        var day: Int
    }

    /// A time of day’s parts, or a TIME’s (hours past 24, and negative).
    struct ClockParts: Hashable, Sendable {
        /// A negative TIME.
        var isNegative = false
        /// Hours, past 24 for a TIME (its days included).
        var hours: Int
        /// 0 to 59.
        var minutes: Int
        /// 0 to 59.
        var seconds: Int
        /// Microseconds, from the first six fractional digits.
        var micro: Int
        /// The fractional digits written; more than 6 can’t travel as binary.
        var fractionDigits: Int
    }

    /// A DATETIME’s or TIMESTAMP’s parts, with the offset written after it (`+05:30`), if any.
    struct DateTimeParts: Hashable, Sendable {
        /// The date.
        var date: DateParts
        /// The time of day; nil for a date alone.
        var clock: ClockParts?
        /// The offset written after the time (`+05:30`); nil for none.
        var offset: String?
    }

    /// A date written `YYYY-MM-DD` (`/` and `.` also separate; one-digit months and days allowed; zero parts allowed,
    /// as MySQL keeps them), optionally followed by a time; nil for other text.
    static func dateTime(_ text: String) -> DateTimeParts? {
        let characters = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var index = 0
        func number(maxDigits: Int) -> (value: Int, digits: Int)? {
            let start = index
            var value = 0
            while index < characters.count, index - start < maxDigits, characters[index] >= UInt8(ascii: "0"), characters[index] <= UInt8(ascii: "9") {
                value = value * 10 + Int(characters[index] - UInt8(ascii: "0"))
                index += 1
            }
            return index > start ? (value, index - start) : nil
        }
        guard let year = number(maxDigits: 4), year.digits == 4, index < characters.count else { return nil }
        let separator = characters[index]
        guard separator == UInt8(ascii: "-") || separator == UInt8(ascii: "/") || separator == UInt8(ascii: ".") else { return nil }
        index += 1
        guard let month = number(maxDigits: 2), index < characters.count, characters[index] == separator else { return nil }
        index += 1
        guard let day = number(maxDigits: 2) else { return nil }
        let date = DateParts(year: year.value, month: month.value, day: day.value)
        guard isValid(date) else { return nil }
        if index == characters.count { return DateTimeParts(date: date) }
        guard characters[index] == UInt8(ascii: " ") || characters[index] == UInt8(ascii: "T") else { return nil }
        while index < characters.count, characters[index] == UInt8(ascii: " ") || characters[index] == UInt8(ascii: "T") { index += 1 }
        var rest = String(decoding: characters[index...], as: UTF8.self)
        var offset: String?
        let candidate = String(rest.suffix(6))
        if rest.count > 6, candidate.first == "+" || candidate.first == "-" {
            guard isValidOffset(candidate) else { return nil }
            offset = candidate
            rest = String(rest.dropLast(6))
        }
        guard let clock = clock(rest, allowsPastDay: false) else { return nil }
        return DateTimeParts(date: date, clock: clock, offset: offset)
    }

    /// Hours past any TIME’s range, which a longer count of them is read as: the arithmetic on them stays in bounds.
    private static let hoursPastAnyTime = 1_000_000

    /// A time of day (`hh:mm:ss[.ffffff]`, or `hh:mm`) or, with `allowsPastDay`, a TIME: a sign, a day count before a
    /// space, and hours past 24 (`-838:59:59`, `2 10:00:00`, `100:00`); nil for other text. Hours past a TIME’s range, however
    /// many digits they take, are a TIME past it.
    static func clock(_ text: String, allowsPastDay: Bool) -> ClockParts? {
        var body = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var isNegative = false
        if allowsPastDay, body.first == "-" {
            isNegative = true
            body = body.dropFirst()
        }
        var days = 0
        if allowsPastDay, let space = body.firstIndex(of: " ") {
            guard let count = Int(body[..<space]), count >= 0, count <= 34 else { return nil }
            days = count
            body = body[body.index(after: space)...].drop { $0 == " " }
        }
        var fraction = Substring("")
        if let point = body.firstIndex(of: ".") {
            fraction = body[body.index(after: point)...]
            body = body[..<point]
            guard !fraction.isEmpty, fraction.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }
        let fields = body.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2 || fields.count == 3, fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              fields.dropFirst().allSatisfy({ $0.count <= 2 }), let minutes = Int(fields[1]) else { return nil }
        let hours = min(Int(fields[0]) ?? hoursPastAnyTime, hoursPastAnyTime)
        let seconds = fields.count == 3 ? Int(fields[2]) ?? 0 : 0
        if fields.count == 2 && !fraction.isEmpty { return nil }
        guard minutes < 60, seconds < 60, allowsPastDay || (hours < 24 && fields[0].count <= 2) else { return nil }
        let digits = String(fraction.prefix(6)).padding(toLength: 6, withPad: "0", startingAt: 0)
        return ClockParts(isNegative: isNegative, hours: days * 24 + hours, minutes: minutes, seconds: seconds, micro: Int(digits) ?? 0,
                          fractionDigits: fraction.count)
    }

    /// Whether a date’s parts can be a MySQL date: years 0 to 9999, months 0 to 12, days 0 to 31, and a real day of its
    /// month when the month and day aren’t zero.
    static func isValid(_ date: DateParts) -> Bool {
        guard date.year <= 9999, date.month <= 12, date.day <= 31 else { return false }
        guard date.month > 0, date.day > 0 else { return true }
        return date.day <= daysIn(month: date.month, year: date.year)
    }

    /// The days in a month of the proleptic Gregorian calendar.
    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Whether an offset (`+05:30`) is one MySQL takes after a date and time: two-digit hours, -13:59 to +14:00, and
    /// not `-00:00`.
    static func isValidOffset(_ text: String) -> Bool {
        let characters = Array(text.utf8)
        guard characters.count == 6, characters[0] == UInt8(ascii: "+") || characters[0] == UInt8(ascii: "-"), characters[3] == UInt8(ascii: ":"),
              let hours = Int(String(decoding: characters[1..<3], as: UTF8.self)), let minutes = Int(String(decoding: characters[4..<6], as: UTF8.self)),
              characters[1..<3].allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }), minutes < 60 else { return false }
        if characters[0] == UInt8(ascii: "-") { return hours * 60 + minutes > 0 && hours * 60 + minutes <= 13 * 60 + 59 }
        return hours * 60 + minutes <= 14 * 60
    }

    // MARK: Binary parameters

    /// A DATE parameter’s bytes, its length byte first.
    static func dateBytes(_ date: DateParts) -> [UInt8] {
        [4, UInt8(date.year & 0xFF), UInt8(date.year >> 8), UInt8(date.month), UInt8(date.day)]
    }

    /// A DATETIME parameter’s bytes, its length byte first: 7 bytes, or 11 with microseconds.
    static func dateTimeBytes(_ parts: DateTimeParts) -> [UInt8] {
        let clock = parts.clock ?? ClockParts(hours: 0, minutes: 0, seconds: 0, micro: 0, fractionDigits: 0)
        var bytes: [UInt8] = [7, UInt8(parts.date.year & 0xFF), UInt8(parts.date.year >> 8), UInt8(parts.date.month), UInt8(parts.date.day),
                              UInt8(clock.hours), UInt8(clock.minutes), UInt8(clock.seconds)]
        if clock.micro != 0 {
            bytes[0] = 11
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: clock.micro >> (8 * $0)) }
        }
        return bytes
    }

    /// A TIME parameter’s bytes, its length byte first: 8 bytes, or 12 with microseconds.
    static func timeBytes(_ clock: ClockParts) -> [UInt8] {
        let days = clock.hours / 24
        var bytes: [UInt8] = [8, clock.isNegative ? 1 : 0] + (0..<4).map { UInt8(truncatingIfNeeded: days >> (8 * $0)) }
        bytes += [UInt8(clock.hours % 24), UInt8(clock.minutes), UInt8(clock.seconds)]
        if clock.micro != 0 {
            bytes[0] = 12
            bytes += (0..<4).map { UInt8(truncatingIfNeeded: clock.micro >> (8 * $0)) }
        }
        return bytes
    }
}
