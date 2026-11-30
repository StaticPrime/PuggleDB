import Foundation

/// SQL Server’s dates and times: day numbers and calendar dates, each type’s wire value as its canonical text
/// (`2024-05-08 12:35:29.1234567 +12:15`), and the text people type read back with SQL Server’s rounding: `datetime` to
/// 1/300 of a second (`23:59:59.999` is the next day), `smalldatetime` to the minute, the others to their scale.
enum TDSTemporal {
    // MARK: Calendar

    /// 1900-01-01, where `datetime` and `smalldatetime` count from, in days from 0001-01-01.
    static let day1900 = 693_595
    /// 9999-12-31, the last day SQL Server holds, in days from 0001-01-01.
    static let lastDay = 3_652_058
    /// 1753-01-01, `datetime`’s first day, in days from 0001-01-01.
    static let firstDatetimeDay = 639_905
    /// 2079-06-06, `smalldatetime`’s last day, in days from 0001-01-01.
    static let lastSmallDatetimeDay = day1900 + 65_535
    /// Seconds in a day.
    static let secondsPerDay = 86_400
    /// `datetime`’s ticks in a day (300 a second).
    static let ticksPerDay = 86_400 * 300

    /// Powers of ten up to 10¹⁸.
    static let powersOfTen: [Int64] = (0...18).map { power in (0..<power).reduce(Int64(1)) { value, _ in value * 10 } }

    /// Whether a proleptic Gregorian year has a February 29.
    static func isLeap(_ year: Int) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }

    /// The days in a month of a year.
    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// The proleptic Gregorian date `day` days after 0001-01-01.
    static func civil(_ day: Int) -> (year: Int, month: Int, day: Int) {
        // Count from 0000-03-01, so a leap day ends its year, in 400-year eras of 146,097 days.
        let shifted = day + 306
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let dayOfMonth = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, dayOfMonth)
    }

    /// Days from 0001-01-01 to a proleptic Gregorian date.
    static func dayNumber(year: Int, month: Int, day: Int) -> Int {
        let marchYear = month <= 2 ? year - 1 : year
        let era = (marchYear >= 0 ? marchYear : marchYear - 399) / 400
        let yearOfEra = marchYear - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 306
    }

    // MARK: Wire values to text

    /// `date`: three bytes of days from 0001-01-01.
    static func dateText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count == 3 else { throw SQLServerValueError.length(bytes.count, of: "a date", expected: "3") }
        let day = Int(TDSBytes.unsigned(bytes, 0, 3))
        guard day <= lastDay else { throw SQLServerValueError("The server sent a date past 9999-12-31.") }
        return TDSASCII.make(capacity: 10) { $0.date(day) }
    }

    /// The byte count of a `time(scale)` value.
    static func timeLength(scale: Int) -> Int {
        scale <= 2 ? 3 : scale <= 4 ? 4 : 5
    }

    /// `time(scale)`: units of 10^-scale seconds from midnight.
    static func timeText(_ bytes: UnsafeRawBufferPointer, scale: Int) throws -> String {
        let units = try timeUnits(bytes, scale: scale, what: "a time")
        return TDSASCII.make(capacity: 16) { $0.time(units, scale: scale) }
    }

    /// `datetime2(scale)`: the time’s bytes, then the date’s.
    static func dateTime2Text(_ bytes: UnsafeRawBufferPointer, scale: Int) throws -> String {
        let timeBytes = timeLength(scale: scale)
        guard bytes.count == timeBytes + 3 else { throw SQLServerValueError.length(bytes.count, of: "a datetime2(\(scale))", expected: "\(timeBytes + 3)") }
        let units = try timeUnits(UnsafeRawBufferPointer(rebasing: bytes[..<timeBytes]), scale: scale, what: "a datetime2")
        let day = Int(TDSBytes.unsigned(bytes, timeBytes, 3))
        guard day <= lastDay else { throw SQLServerValueError("The server sent a date past 9999-12-31.") }
        return TDSASCII.make(capacity: 27) { writer in
            writer.date(day)
            writer.byte(UInt8(ascii: " "))
            writer.time(units, scale: scale)
        }
    }

    /// `datetimeoffset(scale)`: the time and date in UTC, then the offset in minutes; shown in local time with its
    /// offset.
    static func dateTimeOffsetText(_ bytes: UnsafeRawBufferPointer, scale: Int) throws -> String {
        let timeBytes = timeLength(scale: scale)
        guard bytes.count == timeBytes + 5 else {
            throw SQLServerValueError.length(bytes.count, of: "a datetimeoffset(\(scale))", expected: "\(timeBytes + 5)")
        }
        let utcUnits = try timeUnits(UnsafeRawBufferPointer(rebasing: bytes[..<timeBytes]), scale: scale, what: "a datetimeoffset")
        let utcDay = Int(TDSBytes.unsigned(bytes, timeBytes, 3))
        let offset = Int(Int16(bitPattern: UInt16(TDSBytes.unsigned(bytes, timeBytes + 3, 2))))
        guard (-840...840).contains(offset) else { throw SQLServerValueError("The server sent a time zone offset of \(offset) minutes, past ±14:00.") }
        let unitsPerDay = Int64(secondsPerDay) * powersOfTen[scale]
        var total = Int64(utcDay) * unitsPerDay + utcUnits + Int64(offset) * 60 * powersOfTen[scale]
        if total < 0 { total = 0 }
        let day = Int(total / unitsPerDay)
        let units = total % unitsPerDay
        return TDSASCII.make(capacity: 34) { writer in
            writer.date(day)
            writer.byte(UInt8(ascii: " "))
            writer.time(units, scale: scale)
            writer.byte(UInt8(ascii: " "))
            writer.offset(offset)
        }
    }

    /// `datetime`: days from 1900-01-01 (negative back to 1753), then 1/300-second ticks from midnight, shown to the
    /// millisecond the way SQL Server rounds them (.000, .003, .007).
    static func datetimeText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count == 8 else { throw SQLServerValueError.length(bytes.count, of: "a datetime", expected: "8") }
        let days = Int(Int32(bitPattern: UInt32(TDSBytes.unsigned(bytes, 0, 4))))
        let ticks = Int(TDSBytes.unsigned(bytes, 4, 4))
        guard ticks < ticksPerDay else { throw SQLServerValueError("The server sent a datetime whose time is past midnight.") }
        let day = day1900 + days
        guard (0...lastDay).contains(day) else { throw SQLServerValueError("The server sent a datetime out of range.") }
        let seconds = ticks / 300
        let milliseconds = (ticks % 300 * 10 + 1) / 3
        return TDSASCII.make(capacity: 23) { writer in
            writer.date(day)
            writer.byte(UInt8(ascii: " "))
            writer.clock(seconds)
            writer.byte(UInt8(ascii: "."))
            writer.digits(milliseconds, width: 3)
        }
    }

    /// `smalldatetime`: days from 1900-01-01, then minutes from midnight.
    static func smallDatetimeText(_ bytes: UnsafeRawBufferPointer) throws -> String {
        guard bytes.count == 4 else { throw SQLServerValueError.length(bytes.count, of: "a smalldatetime", expected: "4") }
        let days = Int(TDSBytes.unsigned(bytes, 0, 2))
        let minutes = Int(TDSBytes.unsigned(bytes, 2, 2))
        guard minutes < 1_440 else { throw SQLServerValueError("The server sent a smalldatetime whose time is past midnight.") }
        return TDSASCII.make(capacity: 19) { writer in
            writer.date(day1900 + days)
            writer.byte(UInt8(ascii: " "))
            writer.clock(minutes * 60)
        }
    }

    /// A `time` value’s units, checked to fall within a day.
    private static func timeUnits(_ bytes: UnsafeRawBufferPointer, scale: Int, what: String) throws -> Int64 {
        guard (0...7).contains(scale) else { throw SQLServerValueError("The server described \(what) with \(scale) fractional digits, past 7.") }
        let expected = timeLength(scale: scale)
        guard bytes.count == expected else { throw SQLServerValueError.length(bytes.count, of: "the time of \(what)", expected: "\(expected)") }
        let units = Int64(TDSBytes.unsigned(bytes, 0, expected))
        guard units < Int64(secondsPerDay) * powersOfTen[scale] else { throw SQLServerValueError("The server sent \(what) whose time is past midnight.") }
        return units
    }

    // MARK: Reading text

    /// What a date and time text says, field by field, before it’s checked against a type.
    struct Parts: Equatable {
        var year = 1900, month = 1, day = 1
        var hasDate = false
        var hour = 0, minute = 0, second = 0
        /// The fraction of a second in billionths (digits past the ninth are dropped).
        var nanoseconds = 0
        var hasTime = false
        /// The offset from UTC in minutes, when the text gives one.
        var offset: Int?
    }

    /// Reads `2024-05-08`, `2024-05-08 12:35:29.1234567`, `2024-05-08T12:35:29Z`, `2024-05-08 12:35 +12:15` or
    /// `12:35:29.5` (also `2024/05/08` and `20240508`), with spaces around. Returns a sentence about `what` the text
    /// was meant to be when it can’t be one.
    static func parse(_ text: String, what: String) -> Result<Parts, SQLServerValueError> {
        var scanner = TDSScanner(text)
        scanner.skipSpaces()
        var parts = Parts()
        let fail = SQLServerValueError("“\(text)” isn’t \(what).")
        let run = scanner.digitRun
        let separator = scanner.index + run < scanner.bytes.count ? scanner.bytes[scanner.index + run] : 0
        let isDateSeparator = separator == UInt8(ascii: "-") || separator == UInt8(ascii: "/") || separator == UInt8(ascii: ".")
        if run == 8 || (run == 4 && isDateSeparator) {
            let year = scanner.digits(atLeast: 4, atMost: 4) ?? 0
            if run == 8 {
                (parts.year, parts.month, parts.day) = (year, scanner.digits(atLeast: 2, atMost: 2) ?? 0, scanner.digits(atLeast: 2, atMost: 2) ?? 0)
            } else {
                scanner.index += 1
                guard let month = scanner.digits(atLeast: 1, atMost: 2), scanner.take(separator),
                      let day = scanner.digits(atLeast: 1, atMost: 2) else { return .failure(fail) }
                (parts.year, parts.month, parts.day) = (year, month, day)
            }
            if let next = scanner.peek, next >= UInt8(ascii: "0"), next <= UInt8(ascii: "9") { return .failure(fail) }
            parts.hasDate = true
            if let next = scanner.peek, next == UInt8(ascii: "T") || next == UInt8(ascii: "t") {
                scanner.index += 1
                guard scanner.time(into: &parts) else { return .failure(fail) }
            } else if scanner.peek == UInt8(ascii: " ") {
                let beforeSpaces = scanner.index
                scanner.skipSpaces()
                if let next = scanner.peek, next >= UInt8(ascii: "0"), next <= UInt8(ascii: "9") {
                    guard scanner.time(into: &parts) else { return .failure(fail) }
                } else {
                    scanner.index = beforeSpaces
                }
            }
        } else {
            guard scanner.time(into: &parts) else { return .failure(fail) }
        }
        scanner.skipSpaces()
        if parts.hasTime, !scanner.atEnd {
            if scanner.take(UInt8(ascii: "Z")) || scanner.take(UInt8(ascii: "z")) {
                parts.offset = 0
            } else if let sign = scanner.peek, sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") {
                scanner.index += 1
                guard let hours = scanner.digits(exactly: 2), scanner.take(UInt8(ascii: ":")), let minutes = scanner.digits(exactly: 2) else {
                    return .failure(SQLServerValueError("“\(text)” isn’t \(what): write a time zone offset as +hh:mm or -hh:mm."))
                }
                guard minutes < 60, hours * 60 + minutes <= 840 else {
                    return .failure(SQLServerValueError("“\(text)” isn’t \(what): time zone offsets go from -14:00 to +14:00."))
                }
                parts.offset = (sign == UInt8(ascii: "-") ? -1 : 1) * (hours * 60 + minutes)
            }
            scanner.skipSpaces()
        }
        guard scanner.atEnd else { return .failure(fail) }
        if parts.hasDate {
            guard (1...12).contains(parts.month) else { return .failure(SQLServerValueError("“\(text)” isn’t \(what): there’s no month \(parts.month).")) }
            guard parts.year >= 1 else { return .failure(SQLServerValueError("“\(text)” isn’t \(what): years start at 0001.")) }
            let days = daysIn(month: parts.month, year: parts.year)
            guard (1...days).contains(parts.day) else {
                return .failure(SQLServerValueError("“\(text)” isn’t \(what): \(monthNames[parts.month - 1]) \(parts.year) has \(days) days."))
            }
        }
        if parts.hasTime, parts.hour > 23 || parts.minute > 59 || parts.second > 59 {
            return .failure(SQLServerValueError("“\(text)” isn’t \(what): hours go up to 23, and minutes and seconds up to 59."))
        }
        return .success(parts)
    }

    /// The months’ names, for sentences.
    static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]

    // MARK: Text to wire values

    /// The units of 10^-scale seconds for a time of day, rounded as SQL Server reads text: the fraction first to seven
    /// digits, half up but never past .9999999 (`23:59:59.99999999` stays in its day), then to the scale, half up with
    /// the carry; 86,400 × 10^scale when that rounds up to the next midnight.
    static func units(of parts: Parts, scale: Int) -> Int64 {
        var sevenDigits = Int64(parts.nanoseconds) / 100
        if Int64(parts.nanoseconds) % 100 >= 50 { sevenDigits = Swift.min(sevenDigits + 1, 9_999_999) }
        let divisor = powersOfTen[7 - scale]
        var fraction = sevenDigits / divisor
        if sevenDigits % divisor * 2 >= divisor { fraction += 1 }
        return Int64(parts.hour * 3_600 + parts.minute * 60 + parts.second) * powersOfTen[scale] + fraction
    }

    /// `date`’s three bytes.
    static func dateBytes(_ text: String) throws -> [UInt8] {
        let parts = try parse(text, what: "a date").get()
        guard parts.hasDate, !parts.hasTime else {
            throw SQLServerValueError("“\(text)” isn’t a date: write it as yyyy-mm-dd.")
        }
        return TDSBytes.littleEndian(UInt64(dayNumber(year: parts.year, month: parts.month, day: parts.day)), count: 3)
    }

    /// `time(scale)`’s bytes.
    static func timeBytes(_ text: String, scale: Int) throws -> [UInt8] {
        let parts = try parse(text, what: "a time of day").get()
        guard parts.hasTime, !parts.hasDate, parts.offset == nil else {
            throw SQLServerValueError("“\(text)” isn’t a time of day: write it as hh:mm:ss, with up to \(scale) digits after the seconds.")
        }
        let value = units(of: parts, scale: scale)
        guard value < Int64(secondsPerDay) * powersOfTen[scale] else {
            throw SQLServerValueError("“\(text)” rounds up to midnight at time(\(scale))’s precision, which time can’t hold.")
        }
        return TDSBytes.littleEndian(UInt64(value), count: timeLength(scale: scale))
    }

    /// A date and time as days from 0001-01-01 and units of 10^-scale seconds, rounded at `scale` with the carry into
    /// the next day, and checked to stay within 9999-12-31.
    private static func dayAndUnits(_ parts: Parts, scale: Int, text: String, type: String) throws -> (day: Int, units: Int64) {
        var day = dayNumber(year: parts.year, month: parts.month, day: parts.day)
        var value = units(of: parts, scale: scale)
        let unitsPerDay = Int64(secondsPerDay) * powersOfTen[scale]
        if value >= unitsPerDay {
            value -= unitsPerDay
            day += 1
        }
        guard day <= lastDay else { throw SQLServerValueError("“\(text)” is out of range for \(type), which ends at 9999-12-31.") }
        return (day, value)
    }

    /// `datetime2(scale)`’s bytes: the time’s, then the date’s.
    static func dateTime2Bytes(_ text: String, scale: Int) throws -> [UInt8] {
        let parts = try parse(text, what: "a date and time").get()
        guard parts.hasDate, parts.offset == nil else {
            throw SQLServerValueError("“\(text)” isn’t a date and time: write it as yyyy-mm-dd hh:mm:ss, with up to \(scale) digits after the seconds.")
        }
        let (day, value) = try dayAndUnits(parts, scale: scale, text: text, type: "datetime2")
        return TDSBytes.littleEndian(UInt64(value), count: timeLength(scale: scale)) + TDSBytes.littleEndian(UInt64(day), count: 3)
    }

    /// `datetimeoffset(scale)`’s bytes: the time and date in UTC, then the offset. Text without an offset is UTC.
    static func dateTimeOffsetBytes(_ text: String, scale: Int) throws -> [UInt8] {
        let parts = try parse(text, what: "a date and time with an offset").get()
        guard parts.hasDate else {
            throw SQLServerValueError("“\(text)” isn’t a date and time with an offset: write it as yyyy-mm-dd hh:mm:ss +hh:mm.")
        }
        let (localDay, localUnits) = try dayAndUnits(parts, scale: scale, text: text, type: "datetimeoffset")
        let offset = parts.offset ?? 0
        let unitsPerDay = Int64(secondsPerDay) * powersOfTen[scale]
        let utc = Int64(localDay) * unitsPerDay + localUnits - Int64(offset) * 60 * powersOfTen[scale]
        guard utc >= 0, utc < Int64(lastDay + 1) * unitsPerDay else {
            throw SQLServerValueError("“\(text)” is out of range for datetimeoffset: in UTC it falls outside 0001-01-01 to 9999-12-31.")
        }
        let offsetBits = UInt16(bitPattern: Int16(offset))
        return TDSBytes.littleEndian(UInt64(utc % unitsPerDay), count: timeLength(scale: scale))
            + TDSBytes.littleEndian(UInt64(utc / unitsPerDay), count: 3) + TDSBytes.littleEndian(UInt64(offsetBits), count: 2)
    }

    /// A date and time as `datetime`’s days from 1900-01-01 and 1/300-second ticks, rounded half up with the carry into
    /// the next second and day.
    static func datetimeTicks(_ parts: Parts) -> (day: Int, ticks: Int) {
        var day = parts.hasDate ? dayNumber(year: parts.year, month: parts.month, day: parts.day) : day1900
        let fraction = (parts.nanoseconds * 300 + 500_000_000) / 1_000_000_000
        var ticks = (parts.hour * 3_600 + parts.minute * 60 + parts.second) * 300 + fraction
        if ticks >= ticksPerDay {
            ticks -= ticksPerDay
            day += 1
        }
        return (day, ticks)
    }

    /// `datetime`’s eight bytes.
    static func datetimeBytes(_ text: String) throws -> [UInt8] {
        let parts = try parse(text, what: "a date and time").get()
        guard parts.hasDate, parts.offset == nil else { throw SQLServerValueError("“\(text)” isn’t a date and time: write it as yyyy-mm-dd hh:mm:ss.mmm.") }
        let (day, ticks) = datetimeTicks(parts)
        guard (firstDatetimeDay...lastDay).contains(day) else {
            throw SQLServerValueError("“\(text)” is out of range for datetime, which holds 1753-01-01 to 9999-12-31 23:59:59.997.")
        }
        return TDSBytes.littleEndian(UInt64(UInt32(bitPattern: Int32(day - day1900))), count: 4) + TDSBytes.littleEndian(UInt64(ticks), count: 4)
    }

    /// `smalldatetime`’s four bytes: rounded to the minute, 29.998 seconds down and 29.999 up, as SQL Server rounds.
    static func smallDatetimeBytes(_ text: String) throws -> [UInt8] {
        let parts = try parse(text, what: "a date and time").get()
        guard parts.hasDate, parts.offset == nil else { throw SQLServerValueError("“\(text)” isn’t a date and time: write it as yyyy-mm-dd hh:mm.") }
        let (roundedDay, ticks) = datetimeTicks(parts)
        var day = roundedDay
        var minutes = (ticks + 9_000) / 18_000
        if minutes >= 1_440 {
            minutes -= 1_440
            day += 1
        }
        guard (day1900...lastSmallDatetimeDay).contains(day) else {
            throw SQLServerValueError("“\(text)” is out of range for smalldatetime, which holds 1900-01-01 to 2079-06-06 23:59.")
        }
        return TDSBytes.littleEndian(UInt64(day - day1900), count: 2) + TDSBytes.littleEndian(UInt64(minutes), count: 2)
    }

    // MARK: Ordering

    /// A value’s instant for sorting: days from 0001-01-01 and nanoseconds into the day, in UTC when the text has an
    /// offset. Nil for text that isn’t a date or time.
    static func instant(_ text: String) -> (day: Int, nanoseconds: Int64)? {
        guard case .success(let parts) = parse(text, what: "") else { return nil }
        var day = parts.hasDate ? dayNumber(year: parts.year, month: parts.month, day: parts.day) : 0
        var nanoseconds = Int64(parts.hour * 3_600 + parts.minute * 60 + parts.second) * 1_000_000_000 + Int64(parts.nanoseconds)
        if let offset = parts.offset {
            nanoseconds -= Int64(offset) * 60_000_000_000
            let perDay = Int64(secondsPerDay) * 1_000_000_000
            while nanoseconds < 0 {
                nanoseconds += perDay
                day -= 1
            }
            while nanoseconds >= perDay {
                nanoseconds -= perDay
                day += 1
            }
        }
        return (day, nanoseconds)
    }
}

// MARK: Scanning text

/// A cursor over a text’s UTF-8 bytes, for reading what people type.
struct TDSScanner {
    let bytes: [UInt8]
    var index = 0

    /// A cursor at the start of the text.
    init(_ text: some StringProtocol) {
        bytes = Array(text.utf8)
    }

    var atEnd: Bool { index >= bytes.count }
    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    /// Takes `byte` when it comes next.
    mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        index += 1
        return true
    }

    /// Skips spaces, tabs and line breaks.
    mutating func skipSpaces() {
        while let byte = peek, byte == 0x20 || (0x09...0x0D).contains(byte) { index += 1 }
    }

    /// Between `atLeast` and `atMost` digits as a number.
    mutating func digits(atLeast minimum: Int, atMost maximum: Int) -> Int? {
        var value = 0
        var count = 0
        while count < maximum, let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
            count += 1
            index += 1
        }
        return count >= minimum ? value : nil
    }

    /// How many digits follow the cursor.
    var digitRun: Int {
        var end = index
        while end < bytes.count, bytes[end] >= UInt8(ascii: "0"), bytes[end] <= UInt8(ascii: "9") { end += 1 }
        return end - index
    }

    /// Exactly `count` digits as a number; the cursor stays put otherwise.
    mutating func digits(exactly count: Int) -> Int? {
        let start = index
        guard let value = digits(atLeast: count, atMost: count) else {
            index = start
            return nil
        }
        return value
    }

    /// `h:mm[:ss[.fffffffff]]` into `parts`.
    mutating func time(into parts: inout TDSTemporal.Parts) -> Bool {
        guard let hour = digits(atLeast: 1, atMost: 2), take(UInt8(ascii: ":")), let minute = digits(atLeast: 2, atMost: 2) else { return false }
        parts.hour = hour
        parts.minute = minute
        parts.hasTime = true
        if take(UInt8(ascii: ":")) {
            guard let second = digits(atLeast: 2, atMost: 2) else { return false }
            parts.second = second
            if take(UInt8(ascii: ".")) {
                var nanoseconds = 0
                var count = 0
                while let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                    if count < 9 { nanoseconds = nanoseconds * 10 + Int(byte - UInt8(ascii: "0")) }
                    count += 1
                    index += 1
                }
                guard count > 0 else { return false }
                if count < 9 { nanoseconds *= Int(TDSTemporal.powersOfTen[9 - count]) }
                parts.nanoseconds = nanoseconds
            }
        }
        if let byte = peek, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") { return false }
        return true
    }
}

// MARK: Bytes

/// Little-endian integers in wire bytes.
enum TDSBytes {
    /// `count` bytes from `offset` as an unsigned little-endian integer.
    static func unsigned(_ bytes: UnsafeRawBufferPointer, _ offset: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0..<count).reversed() { value = value << 8 | UInt64(bytes[offset + index]) }
        return value
    }

    /// The low `count` bytes of `value`, little-endian.
    static func littleEndian(_ value: UInt64, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }
}

// MARK: Writing ASCII

/// Writes ASCII text straight into a new string’s storage, for the values decoded in every row.
struct TDSASCII {
    let buffer: UnsafeMutableBufferPointer<UInt8>
    var count = 0

    /// A string of at most `capacity` ASCII bytes, written by `body`.
    static func make(capacity: Int, _ body: (inout TDSASCII) -> Void) -> String {
        String(unsafeUninitializedCapacity: capacity) { buffer in
            var writer = TDSASCII(buffer: buffer)
            body(&writer)
            return writer.count
        }
    }

    /// Writes one byte.
    mutating func byte(_ value: UInt8) {
        buffer[count] = value
        count += 1
    }

    /// Writes a fixed text’s bytes.
    mutating func bytes(_ text: StaticString) {
        text.withUTF8Buffer { for value in $0 { byte(value) } }
    }

    /// `value` in decimal, zero-padded to `width` digits.
    mutating func digits(_ value: Int, width: Int) {
        var remaining = value
        var position = count + width - 1
        while position >= count {
            buffer[position] = UInt8(ascii: "0") + UInt8(remaining % 10)
            remaining /= 10
            position -= 1
        }
        count += width
    }

    /// `yyyy-mm-dd` for a day from 0001-01-01.
    mutating func date(_ day: Int) {
        let (year, month, dayOfMonth) = TDSTemporal.civil(day)
        digits(year, width: 4)
        byte(UInt8(ascii: "-"))
        digits(month, width: 2)
        byte(UInt8(ascii: "-"))
        digits(dayOfMonth, width: 2)
    }

    /// `hh:mm:ss` for seconds from midnight.
    mutating func clock(_ seconds: Int) {
        digits(seconds / 3_600, width: 2)
        byte(UInt8(ascii: ":"))
        digits(seconds / 60 % 60, width: 2)
        byte(UInt8(ascii: ":"))
        digits(seconds % 60, width: 2)
    }

    /// `hh:mm:ss[.fffffff]` with `scale` fractional digits, for units of 10^-scale seconds from midnight.
    mutating func time(_ units: Int64, scale: Int) {
        let perSecond = TDSTemporal.powersOfTen[scale]
        clock(Int(units / perSecond))
        if scale > 0 {
            byte(UInt8(ascii: "."))
            digits(Int(units % perSecond), width: scale)
        }
    }

    /// `+hh:mm` or `-hh:mm`.
    mutating func offset(_ minutes: Int) {
        byte(minutes < 0 ? UInt8(ascii: "-") : UInt8(ascii: "+"))
        digits(abs(minutes) / 60, width: 2)
        byte(UInt8(ascii: ":"))
        digits(abs(minutes) % 60, width: 2)
    }
}
