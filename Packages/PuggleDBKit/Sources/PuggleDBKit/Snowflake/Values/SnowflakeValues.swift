import Foundation

/// How Snowflake's values show, compare, check and edit, from the canonical text the client writes:
/// - NUMBER: an exact decimal with exactly its scale's fraction digits; FLOAT: the shortest text that reads back the
///   same, `inf`, `-inf` or `NaN`; TEXT as it is; BINARY: upper-case hex without a prefix; BOOLEAN: `true` or `false`.
/// - DATE `YYYY-MM-DD`; TIME `HH:MM:SS[.fraction]`; TIMESTAMP_NTZ `YYYY-MM-DD HH:MM:SS[.fraction]`; TIMESTAMP_LTZ the
///   same in the session's time zone and TIMESTAMP_TZ in its own, each with ` +HH:MM`; fractions without trailing zeros.
/// - VARIANT, OBJECT, ARRAY, MAP and structured types as JSON; GEOGRAPHY, GEOMETRY and VECTOR as the server writes them.
///
/// Values sort as Snowflake sorts them: numbers by value (FLOAT's NaN after infinity), timestamps with a time zone by
/// the instant, text and bytes by their bytes, false before true; NULLs last. A value is refused before it's sent only
/// when Snowflake surely would: a NUMBER with too many digits before its point, a VARCHAR too long, hex that isn't hex,
/// a date, time or timestamp that isn't one, JSON that isn't JSON (an OBJECT's not an object, an ARRAY's not an array),
/// and a VECTOR without its dimension's numbers.
enum SnowflakeValues {
    // MARK: Showing

    static func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        switch category(of: type) {
        case .binary: return cut(text, limit: limit, replacingNewlines: false)
        case .json: return cut(RelationalJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        case .spatial where text.hasPrefix("{"): return cut(RelationalJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        default: return cut(text, limit: limit, replacingNewlines: true)
        }
    }

    /// The text an editor starts from: JSON (and GeoJSON) laid out, everything else as it is; "" for NULL.
    static func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        switch category(of: type) {
        case .json: return RelationalJSONText.pretty(text)
        case .spatial where text.hasPrefix("{"): return RelationalJSONText.pretty(text)
        default: return text
        }
    }

    /// The bytes of hex text (an even number of hex digits, in either case, `0x` before them or not); nil for other text.
    static func bytes(ofHex text: String) -> [UInt8]? {
        var digits = Substring(text.trimmingCharacters(in: .whitespaces))
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") { digits = digits.dropFirst(2) }
        let units = Array(digits.utf8)
        guard units.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(units.count / 2)
        var index = 0
        while index < units.count {
            guard let high = RelationalDecimalText.hexValue(units[index]), let low = RelationalDecimalText.hexValue(units[index + 1]) else { return nil }
            bytes.append(UInt8(high * 16 + low))
            index += 2
        }
        return bytes
    }

    /// Bytes as upper-case hex.
    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in bytes {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// The first `limit` characters (all of them when `limit` isn't positive) with "…" when there were more, each line
    /// break as "⏎" when `replacingNewlines`.
    static func cut(_ text: String, limit: Int, replacingNewlines: Bool) -> String {
        var shown = Substring(text)
        var wasCut = false
        if limit > 0, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex {
            shown = text[..<end]
            wasCut = true
        }
        var result = replacingNewlines && shown.contains(where: \.isNewline) ? String(shown.map { $0.isNewline ? "⏎" : $0 }) : String(shown)
        if wasCut { result += "…" }
        return result
    }

    /// A type's category: the one it carries, or read from its name when it carries none.
    static func category(of type: RelationalColumnType) -> RelationalValueCategory {
        type.category == .other ? SnowflakeColumnTypes.category(of: type.name) : type.category
    }

    // MARK: Comparing

    static func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (lhs?, rhs?):
            switch category(of: type) {
            case .integer, .decimal:
                if let left = RelationalDecimalText(lhs), let right = RelationalDecimalText(rhs) { return RelationalDecimalText.compare(left, right) }
            case .floatingPoint:
                if let left = float(lhs), let right = float(rhs) { return compareFloats(left, right) }
            case .boolean:
                if let left = boolean(lhs), let right = boolean(rhs) { return order(left ? 1 : 0, right ? 1 : 0) }
            case .date, .time, .timestamp, .timestampWithTimeZone:
                if let left = SnowflakeTemporal.sortKey(lhs), let right = SnowflakeTemporal.sortKey(rhs) {
                    return left == right ? .orderedSame : left < right ? .orderedAscending : .orderedDescending
                }
            case .binary:
                return compareBytes(lhs.uppercased(), rhs.uppercased())
            default:
                break
            }
            return compareBytes(lhs, rhs)
        }
    }

    private static func order<T: Comparable>(_ one: T, _ other: T) -> ComparisonResult {
        one < other ? .orderedAscending : one > other ? .orderedDescending : .orderedSame
    }

    /// Floats as Snowflake orders them: NaN after everything, NaN equal to NaN.
    private static func compareFloats(_ lhs: Double, _ rhs: Double) -> ComparisonResult {
        switch (lhs.isNaN, rhs.isNaN) {
        case (true, true): return .orderedSame
        case (true, false): return .orderedDescending
        case (false, true): return .orderedAscending
        default: return order(lhs, rhs)
        }
    }

    /// Text by its UTF-8 bytes, as Snowflake compares strings without a collation.
    private static func compareBytes(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs.utf8.elementsEqual(rhs.utf8) { return .orderedSame }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8) ? .orderedAscending : .orderedDescending
    }

    /// A FLOAT's text as a number: digits with a point and an exponent, `inf`, `-inf`, `infinity` and `NaN` in any case.
    static func float(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch trimmed.lowercased() {
        case "inf", "+inf", "infinity", "+infinity": return .infinity
        case "-inf", "-infinity": return -.infinity
        case "nan": return .nan
        default:
            guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ".eE+-".unicodeScalars.contains($0) }) else { return nil }
            return Double(trimmed)
        }
    }

    /// The words Snowflake reads as true or false, in any case: true, false, t, f, yes, no, y, n, on, off, 1, 0.
    static func boolean(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "t", "yes", "y", "on", "1": true
        case "false", "f", "no", "n", "off", "0": false
        default: nil
        }
    }

    // MARK: Checking

    static func problem(with text: String, for type: RelationalColumnType) -> String? {
        let parsed = SnowflakeColumnTypes.parse(type.name)
        let shown = cut(text, limit: 40, replacingNewlines: true)
        switch category(of: type) {
        case .integer, .decimal:
            let scale = parsed.scale ?? 0
            guard let number = RelationalDecimalText(text, integerOnly: false), number.kind == .finite else {
                return scale == 0 ? "“\(shown)” isn’t a whole number." : "“\(shown)” isn’t a number."
            }
            if let precision = parsed.precision {
                let whole = max(number.exponent, 0)
                if whole > precision - scale {
                    return scale == 0 ? "A \(SnowflakeColumnTypes.normalized(type.name)) holds at most \(precision) digits."
                        : "A \(SnowflakeColumnTypes.normalized(type.name)) holds at most \(precision - scale) digits before the decimal point."
                }
            }
            return nil
        case .floatingPoint:
            return float(text) == nil ? "“\(shown)” isn’t a number: write digits (1.5, -2e10), inf, -inf or NaN." : nil
        case .boolean:
            return boolean(text) == nil ? "A BOOLEAN takes true or false (or yes, no, on, off, 1 and 0)." : nil
        case .binary:
            guard let bytes = bytes(ofHex: text) else { return "“\(shown)” isn’t hex: write pairs of hex digits (0A1B)." }
            if let length = parsed.length, bytes.count > length {
                return "A \(type.name) holds at most \(length == 1 ? "1 byte" : "\(length) bytes"); this has \(bytes.count)."
            }
            return nil
        case .text:
            if let length = parsed.length {
                let count = text.count
                if count > length { return "A \(type.name) holds at most \(length) characters; this has \(count)." }
            }
            return nil
        case .date:
            return SnowflakeTemporal.date(text) == nil ? "“\(shown)” isn’t a date: write YYYY-MM-DD." : nil
        case .time:
            return SnowflakeTemporal.time(text) == nil ? "“\(shown)” isn’t a time: write HH:MM:SS, with a fraction if you like." : nil
        case .timestamp:
            return SnowflakeTemporal.timestamp(text) == nil ? "“\(shown)” isn’t a timestamp: write YYYY-MM-DD HH:MM:SS." : nil
        case .timestampWithTimeZone:
            return SnowflakeTemporal.timestamp(text) == nil ? "“\(shown)” isn’t a timestamp: write YYYY-MM-DD HH:MM:SS +HH:MM." : nil
        case .json:
            let value: RelationalJSONValue
            do {
                value = try RelationalJSONParser.parse(text)
            } catch {
                return "This isn’t JSON: \(error.message)"
            }
            switch parsed.base {
            case .object, .map:
                guard case .object = value else { return "\(parsed.isStructured ? "A " + parsed.base.rawValue + "(…)" : "An OBJECT") holds a JSON object: {…}." }
            case .array:
                guard case .array = value else { return "An ARRAY holds a JSON array: […]." }
            default:
                break
            }
            return nil
        case .vector:
            return vectorProblem(text, parsed: parsed)
        default:
            return nil
        }
    }

    private static func vectorProblem(_ text: String, parsed: SnowflakeColumnTypes.Parsed) -> String? {
        let whole = parsed.vectorElement == "INT"
        let what = "A VECTOR(\(parsed.vectorElement ?? "FLOAT"), \(parsed.vectorDimension.map(String.init) ?? "n")) holds a JSON array of "
            + (parsed.vectorDimension.map(String.init) ?? "its") + (whole ? " whole numbers" : " numbers") + ": [1, 2, 3]."
        guard case .array(let elements)? = try? RelationalJSONParser.parse(text) else { return what }
        if let dimension = parsed.vectorDimension, elements.count != dimension { return what }
        for element in elements {
            guard case .number(let number) = element else { return what }
            if whole, Int32(number) == nil { return what }
        }
        return nil
    }
}

/// Snowflake's dates, times and timestamps as the canonical text writes them (and as people type them: `T` between a
/// date and its time, an offset written `+HH:MM`, `+HHMM`, `+HH` or `Z`).
enum SnowflakeTemporal {
    struct DateParts: Hashable { var year: Int, month: Int, day: Int }
    struct TimeParts: Hashable {
        var hour: Int, minute: Int, second: Int
        /// The fraction's digits, up to nine, without trailing zeros.
        var fraction: String
    }

    /// `[-]YYYY-MM-DD`, a real date.
    static func date(_ text: String) -> DateParts? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let negative = trimmed.hasPrefix("-")
        let parts = (negative ? String(trimmed.dropFirst()) : trimmed).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, (4...6).contains(parts[0].count), parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        let signed = negative ? -year : year
        guard (1...12).contains(month), (1...daysInMonth(month, year: signed)).contains(day) else { return nil }
        return DateParts(year: signed, month: month, day: day)
    }

    /// `HH:MM[:SS[.fraction]]`, up to nine fraction digits.
    static func time(_ text: String) -> TimeParts? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var main = Substring(trimmed)
        var fraction = ""
        if let dot = trimmed.firstIndex(of: ".") {
            main = trimmed[..<dot]
            fraction = String(trimmed[trimmed.index(after: dot)...])
            guard (1...9).contains(fraction.count), fraction.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        }
        let parts = main.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), hour < 24, minute < 60 else { return nil }
        let second = parts.count == 3 ? Int(parts[2]) ?? 99 : 0
        guard second < 60, parts.count == 3 || fraction.isEmpty else { return nil }
        while fraction.hasSuffix("0") { fraction.removeLast() }
        return TimeParts(hour: hour, minute: minute, second: second, fraction: fraction)
    }

    /// A date and a time (`T` or spaces between), then maybe an offset; the offset in minutes east of UTC.
    static func timestamp(_ text: String) -> (date: DateParts, time: TimeParts, offsetMinutes: Int?)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let separator = trimmed.dropFirst().firstIndex(where: { $0 == "T" || $0 == " " }) else {
            return date(trimmed).map { ($0, TimeParts(hour: 0, minute: 0, second: 0, fraction: ""), nil) }
        }
        guard let day = date(String(trimmed[..<separator])) else { return nil }
        var rest = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        var offset: Int?
        if rest.hasSuffix("Z") {
            offset = 0
            rest = String(rest.dropLast()).trimmingCharacters(in: .whitespaces)
        } else if let sign = rest.lastIndex(where: { $0 == "+" || $0 == "-" }) {
            let written = rest[rest.index(after: sign)...].replacingOccurrences(of: ":", with: "")
            guard [2, 4].contains(written.count), written.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let hours = Int(written.prefix(2)), let minutes = Int(written.dropFirst(2).isEmpty ? "0" : String(written.dropFirst(2))),
                  hours <= 18, minutes < 60 else { return nil }
            offset = (hours * 60 + minutes) * (rest[sign] == "-" ? -1 : 1)
            rest = String(rest[..<sign]).trimmingCharacters(in: .whitespaces)
        }
        guard let time = time(rest) else { return nil }
        return (day, time, offset)
    }

    /// A value's place in time: the instant for a timestamp with an offset, the wall clock for the others, a time of
    /// day's seconds; nil for text that's none of them.
    static func sortKey(_ text: String) -> SortKey? {
        if let parts = timestamp(text) {
            let seconds = daysFromCivil(parts.date) * 86_400 + parts.time.hour * 3600 + parts.time.minute * 60 + parts.time.second
                - (parts.offsetMinutes ?? 0) * 60
            return SortKey(seconds: seconds, fraction: parts.time.fraction)
        }
        if let parts = time(text) {
            return SortKey(seconds: parts.hour * 3600 + parts.minute * 60 + parts.second, fraction: parts.fraction)
        }
        return nil
    }

    struct SortKey: Comparable {
        var seconds: Int
        var fraction: String

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if lhs.seconds != rhs.seconds { return lhs.seconds < rhs.seconds }
            return lhs.fraction.padding(toLength: 9, withPad: "0", startingAt: 0) < rhs.fraction.padding(toLength: 9, withPad: "0", startingAt: 0)
        }

        static func == (lhs: SortKey, rhs: SortKey) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
    }

    /// Days since 1970-01-01 in the proleptic Gregorian calendar.
    static func daysFromCivil(_ date: DateParts) -> Int {
        let year = date.month <= 2 ? date.year - 1 : date.year
        let era = (year >= 0 ? year : year - 399) / 400
        let yearOfEra = year - era * 400
        let monthIndex = (date.month + 9) % 12
        let dayOfYear = (153 * monthIndex + 2) / 5 + date.day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func daysInMonth(_ month: Int, year: Int) -> Int {
        switch month {
        case 2: (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }
}
