import Foundation

/// COPY's DATEFORMAT or TIMEFORMAT (dg/copy-parameters-data-conversion.html).
enum RedshiftStandInDateTimeFormat: Sendable, Equatable {
    /// Not given: 'YYYY-MM-DD' for DATE, 'YYYY-MM-DD HH:MI:SS' for TIMESTAMP, and that with the offset from UTC for
    /// TIMESTAMPTZ.
    case standard
    /// 'auto': what a CAST takes (dg/automatic-recognition.html), which the server checks.
    case auto
    /// TIMEFORMAT 'epochsecs': seconds since 1970-01-01 00:00:00 UTC.
    case epochSeconds
    /// TIMEFORMAT 'epochmillisecs': milliseconds since then.
    case epochMilliseconds
    /// A format string of dateparts and timeparts.
    case pattern(RedshiftStandInDateTimePattern)

    /// Reads DATEFORMAT's or TIMEFORMAT's argument. 'auto', 'epochsecs' and 'epochmillisecs' are case-sensitive, and
    /// only TIMEFORMAT takes the epoch keywords.
    init(_ text: String, option: String) throws {
        switch text {
        case "auto": self = .auto
        case "epochsecs" where option == "TIMEFORMAT": self = .epochSeconds
        case "epochmillisecs" where option == "TIMEFORMAT": self = .epochMilliseconds
        default:
            guard let pattern = RedshiftStandInDateTimePattern(text) else {
                throw RedshiftStandInLoadSentences.invalidArgument(option, text, "it's 'auto'\(option == "TIMEFORMAT" ? ", 'epochsecs', 'epochmillisecs'" : "") "
                                                                   + "or a format of dateparts and timeparts such as 'YYYY-MM-DD'")
            }
            self = .pattern(pattern)
        }
    }
}

/// A DATEFORMAT or TIMEFORMAT string read into its parts (dg/r_DATEFORMAT_and_TIMEFORMAT_strings.html): YYYY, YY,
/// MM, MON, DD, HH or HH24, HH12, MI, SS (with fractions to the microsecond), AM or PM, and separators between them.
struct RedshiftStandInDateTimePattern: Sendable, Equatable {
    enum Part: Sendable, Equatable {
        case year, shortYear, month, monthName, day, hour, hour12, minute, second, meridian
        /// A separator, matched as written; a space matches a run of spaces.
        case separator(UInt8)

        /// Whether the part belongs to the time of day.
        var isTime: Bool {
            switch self {
            case .hour, .hour12, .minute, .second, .meridian: true
            default: false
            }
        }
    }

    var parts: [Part]
    /// The format as Redshift's load errors show it, in strftime's terms: "%Y-%m-%d %H:%M:%S".
    var shown: String

    /// The default DATE format.
    static let date = RedshiftStandInDateTimePattern("YYYY-MM-DD")!
    /// The default TIMESTAMP format.
    static let timestamp = RedshiftStandInDateTimePattern("YYYY-MM-DD HH:MI:SS")!

    /// Reads a format string; nil when it holds no datepart or timepart.
    init?(_ text: String) {
        let words: [(String, Part, String)] = [("YYYY", .year, "%Y"), ("YY", .shortYear, "%y"), ("MON", .monthName, "%b"), ("MM", .month, "%m"),
                                                ("DD", .day, "%d"), ("HH24", .hour, "%H"), ("HH12", .hour12, "%I"), ("HH", .hour, "%H"),
                                                ("MI", .minute, "%M"), ("SS", .second, "%S"), ("AM", .meridian, "%p"), ("PM", .meridian, "%p")]
        let bytes = Array(text.utf8)
        var parts: [Part] = []
        var shown = ""
        var index = 0
        scan: while index < bytes.count {
            for (word, part, strftime) in words where Self.matches(word, bytes, at: index) {
                parts.append(part)
                shown += strftime
                index += word.utf8.count
                continue scan
            }
            // A letter that isn't a part is a mistake, but for ISO 8601's "T" between the date and the time.
            if (0x41...0x5A).contains(bytes[index] & 0xDF), bytes[index] < 0x80, bytes[index] != UInt8(ascii: "T") { return nil }
            parts.append(.separator(bytes[index]))
            shown += String(decoding: [bytes[index]], as: UTF8.self)
            index += 1
        }
        guard parts.contains(where: { if case .separator = $0 { false } else { true } }) else { return nil }
        self.parts = parts
        self.shown = shown
    }

    private static func matches(_ word: String, _ bytes: [UInt8], at index: Int) -> Bool {
        let word = Array(word.utf8)
        guard index + word.count <= bytes.count else { return false }
        return zip(word, bytes[index..<(index + word.count)]).allSatisfy { $0 == ($1 >= 0x61 && $1 <= 0x7A ? $1 - 0x20 : $1) }
    }
}

/// A date and time read from a load file, and written out as the server takes it.
struct RedshiftStandInDateTime: Sendable, Equatable {
    var year: Int
    var month: Int
    var day: Int
    var hour = 0
    var minute = 0
    var second = 0
    var microsecond = 0
    /// TIMESTAMPTZ's offset from UTC, in seconds east, when the value gave one.
    var offset: Int?

    static let monthNames = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]

    /// Reads `bytes` by `pattern`: nil when they don't match it or name no real date or time. Spaces around the value
    /// are ignored. `timeOptional` takes a value that stops after its date (midnight); `takesT` takes a "T" where the
    /// pattern has a space (ISO 8601's); `allowsOffset` takes an offset from UTC after it ("+05:30", "-08", "Z").
    static func parse(_ bytes: ArraySlice<UInt8>, pattern: RedshiftStandInDateTimePattern, timeOptional: Bool = false, takesT: Bool = false,
                      allowsOffset: Bool = false) -> RedshiftStandInDateTime? {
        var text = bytes
        while let first = text.first, first == 0x20 || first == 0x09 { text = text.dropFirst() }
        while let last = text.last, last == 0x20 || last == 0x09 { text = text.dropLast() }
        var index = text.startIndex
        var year: Int?
        var month: Int?
        var day: Int?
        var hour = 0
        var minute = 0
        var second = 0
        var microsecond = 0
        var meridian: Bool?
        var twelveHour = false
        func digits(_ least: Int, _ most: Int) -> Int? {
            var value = 0
            var count = 0
            while count < most, index < text.endIndex, (0x30...0x39).contains(text[index]) {
                value = value * 10 + Int(text[index] - 0x30)
                index += 1
                count += 1
            }
            return count >= least ? value : nil
        }
        for (position, part) in pattern.parts.enumerated() {
            if index == text.endIndex, timeOptional, pattern.parts[position...].allSatisfy({ part in
                if case .separator = part { return true }
                return part.isTime
            }) {
                break
            }
            switch part {
            case .year: guard let value = digits(4, 4) else { return nil }; year = value
            case .shortYear: guard let value = digits(2, 2) else { return nil }; year = value < 70 ? 2000 + value : 1900 + value
            case .month: guard let value = digits(1, 2) else { return nil }; month = value
            case .monthName:
                var letters = ""
                while index < text.endIndex, (0x41...0x5A).contains(text[index] & 0xDF), text[index] < 0x80 {
                    letters.append(Character(UnicodeScalar(text[index] | 0x20)))
                    index += 1
                }
                guard let found = monthNames.firstIndex(where: { $0 == letters || (letters.count == 3 && $0.hasPrefix(letters)) }) else { return nil }
                month = found + 1
            case .day: guard let value = digits(1, 2) else { return nil }; day = value
            case .hour: guard let value = digits(1, 2) else { return nil }; hour = value
            case .hour12: guard let value = digits(1, 2) else { return nil }; hour = value; twelveHour = true
            case .minute: guard let value = digits(1, 2) else { return nil }; minute = value
            case .second:
                guard let value = digits(1, 2) else { return nil }
                second = value
                if index < text.endIndex, text[index] == UInt8(ascii: ".") {
                    index += 1
                    var fraction = 0
                    var count = 0
                    while index < text.endIndex, (0x30...0x39).contains(text[index]) {
                        if count < 6 { fraction = fraction * 10 + Int(text[index] - 0x30) }
                        count += 1
                        index += 1
                    }
                    guard count > 0 else { return nil }
                    for _ in count..<max(count, 6) { fraction *= 10 }
                    microsecond = fraction
                }
            case .meridian:
                guard index + 1 < text.endIndex else { return nil }
                let first = text[index] | 0x20
                guard first == UInt8(ascii: "a") || first == UInt8(ascii: "p"), text[index + 1] | 0x20 == UInt8(ascii: "m") else { return nil }
                meridian = first == UInt8(ascii: "p")
                index += 2
            case .separator(let byte):
                if byte == 0x20 {
                    if takesT, index < text.endIndex, text[index] == UInt8(ascii: "T") {
                        index += 1
                        continue
                    }
                    guard index < text.endIndex, text[index] == 0x20 else { return nil }
                    while index < text.endIndex, text[index] == 0x20 { index += 1 }
                } else {
                    guard index < text.endIndex, text[index] == byte else { return nil }
                    index += 1
                }
            }
        }
        var offset: Int?
        if allowsOffset, index < text.endIndex {
            while index < text.endIndex, text[index] == 0x20 { index += 1 }
            if index < text.endIndex, text[index] | 0x20 == UInt8(ascii: "z") {
                offset = 0
                index += 1
            } else if index < text.endIndex, text[index] == UInt8(ascii: "+") || text[index] == UInt8(ascii: "-") {
                let sign = text[index] == UInt8(ascii: "-") ? -1 : 1
                index += 1
                let start = index
                guard let first = digits(1, 4) else { return nil }
                var hours = first
                var minutes = 0
                if index - start > 2 {
                    hours = first / 100
                    minutes = first % 100
                } else if index < text.endIndex, text[index] == UInt8(ascii: ":") {
                    index += 1
                    guard let value = digits(2, 2) else { return nil }
                    minutes = value
                }
                guard hours <= 15, minutes < 60 else { return nil }
                offset = sign * (hours * 3600 + minutes * 60)
            }
        }
        guard index == text.endIndex, let year, let month, let day else { return nil }
        if twelveHour || meridian != nil {
            guard (1...12).contains(hour) else { return nil }
            if meridian == true, hour < 12 { hour += 12 }
            if meridian == false, hour == 12 { hour = 0 }
        }
        guard (1...12).contains(month), (1...daysIn(month, of: year)).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        return RedshiftStandInDateTime(year: year, month: month, day: day, hour: hour, minute: minute, second: second, microsecond: microsecond,
                                       offset: offset)
    }

    /// Reads TIMEFORMAT 'epochsecs' or 'epochmillisecs': a number, a fraction allowed, of seconds or milliseconds since
    /// 1970-01-01 00:00:00 UTC.
    static func parse(epoch bytes: ArraySlice<UInt8>, unitsPerSecond: Int64) -> RedshiftStandInDateTime? {
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-" || $0 == "+") }),
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let microseconds = NSDecimalNumber(decimal: value * Decimal(1_000_000) / Decimal(unitsPerSecond)).int64Value
        guard abs(microseconds) < 253_402_300_800_000_000 else { return nil }
        return RedshiftStandInDateTime(epochMicroseconds: microseconds)
    }

    /// The same moment in UTC, when the value gave an offset.
    var utc: RedshiftStandInDateTime {
        guard let offset, offset != 0 else { return self }
        let micro = (Int64(Self.days(year: year, month: month, day: day)) * 86_400 + Int64(hour * 3600 + minute * 60 + second - offset)) * 1_000_000
            + Int64(microsecond)
        return RedshiftStandInDateTime(epochMicroseconds: micro)
    }

    /// "2024-01-02".
    var dateText: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// "2024-01-02 03:04:05", with the fraction of a second when there is one.
    var timestampText: String {
        var text = dateText + String(format: " %02d:%02d:%02d", hour, minute, second)
        if microsecond > 0 {
            var fraction = String(format: "%06d", microsecond)
            while fraction.hasSuffix("0") { fraction.removeLast() }
            text += "." + fraction
        }
        return text
    }

    /// A moment as a TIMESTAMP in UTC, to the microsecond: "2024-01-02 03:04:05.123456".
    static func text(of date: Date) -> String {
        let micro = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        return RedshiftStandInDateTime(epochMicroseconds: micro).timestampText
    }

    static func isLeap(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    static func daysIn(_ month: Int, of year: Int) -> Int {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    /// Days since 1970-01-01 of a date in the proleptic Gregorian calendar.
    static func days(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The date `days` after 1970-01-01.
    static func civil(days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }
}

extension RedshiftStandInDateTime {
    /// The moment `epochMicroseconds` after 1970-01-01 00:00:00 UTC.
    init(epochMicroseconds: Int64) {
        var days = epochMicroseconds / 86_400_000_000
        var rest = epochMicroseconds % 86_400_000_000
        if rest < 0 {
            rest += 86_400_000_000
            days -= 1
        }
        let (year, month, day) = Self.civil(days: Int(days))
        self.init(year: year, month: month, day: day, hour: Int(rest / 3_600_000_000), minute: Int(rest / 60_000_000 % 60),
                  second: Int(rest / 1_000_000 % 60), microsecond: Int(rest % 1_000_000))
    }
}
