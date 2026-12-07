import Foundation

/// Snowflake's values as its JSON results and bindings carry them, and as PuggleDB writes them: column types as SQL writes
/// them (`NUMBER(38,0)`, `VARCHAR(16777216)`, `TIMESTAMP_NTZ(9)`) and rows in canonical text.
///
/// Canonical text: NUMBER exact with exactly `scale` fraction digits; FLOAT the shortest digits that read back the same
/// (`inf`, `-inf`, `NaN`); TEXT as is; BINARY upper-case hex; BOOLEAN `true`/`false`; DATE `YYYY-MM-DD`; TIME
/// `HH:MM:SS[.fraction]`; TIMESTAMP_NTZ `YYYY-MM-DD HH:MM:SS[.fraction]`; TIMESTAMP_LTZ the same in the session's
/// time zone plus ` +HH:MM`; TIMESTAMP_TZ with its own ` +HH:MM`; fractions without trailing zeros (no dot when none
/// are left); semi-structured, spatial and vector values as the server's text.
enum SnowflakeWireValues {
    // MARK: Column types

    /// A result column's type, as SQL writes it and as PuggleDB treats it.
    static func columnType(_ rowType: SnowflakeRowType) -> RelationalColumnType {
        RelationalColumnType(name: typeName(rowType), category: category(rowType), nativeID: rowType.type)
    }

    /// The type as SQL writes it: "NUMBER(38,0)", "VARCHAR(16777216)", "TIMESTAMP_TZ(9)", "ARRAY(NUMBER(38,0))".
    static func typeName(_ rowType: SnowflakeRowType) -> String {
        switch rowType.type {
        case "fixed": "NUMBER(\(rowType.precision ?? 38),\(rowType.scale ?? 0))"
        case "real": "FLOAT"
        case "text": "VARCHAR(\(rowType.length ?? 16_777_216))"
        case "binary": "BINARY(\(rowType.length ?? rowType.byteLength ?? 8_388_608))"
        case "boolean": "BOOLEAN"
        case "date": "DATE"
        case "time": "TIME(\(rowType.scale ?? 9))"
        case "timestamp_ntz": "TIMESTAMP_NTZ(\(rowType.scale ?? 9))"
        case "timestamp_ltz": "TIMESTAMP_LTZ(\(rowType.scale ?? 9))"
        case "timestamp_tz": "TIMESTAMP_TZ(\(rowType.scale ?? 9))"
        case "variant": "VARIANT"
        case "object":
            if let fields = rowType.fields, !fields.isEmpty {
                "OBJECT(" + fields.map { SnowflakeNames.quoted($0.name) + " " + typeName($0) }.joined(separator: ", ") + ")"
            } else {
                "OBJECT"
            }
        case "array":
            if let element = rowType.fields?.first { "ARRAY(" + typeName(element) + ")" } else { "ARRAY" }
        case "map":
            if let fields = rowType.fields, fields.count == 2 { "MAP(" + typeName(fields[0]) + ", " + typeName(fields[1]) + ")" } else { "MAP" }
        case "geography": "GEOGRAPHY"
        case "geometry": "GEOMETRY"
        case "vector":
            "VECTOR(" + (rowType.fields?.first?.type == "real" ? "FLOAT" : "INT") + ", " + String(rowType.vectorDimension ?? 0) + ")"
        case "decfloat": "DECFLOAT"
        case "interval_year_month": "INTERVAL YEAR TO MONTH"
        case "interval_day_time": "INTERVAL DAY TO SECOND"
        case "ipaddress": "IPADDRESS"
        default: rowType.type.uppercased()
        }
    }

    /// How a type's values behave.
    static func category(_ rowType: SnowflakeRowType) -> RelationalValueCategory {
        switch rowType.type {
        case "fixed": (rowType.scale ?? 0) == 0 ? .integer : .decimal
        case "real": .floatingPoint
        case "text": .text
        case "binary": .binary
        case "boolean": .boolean
        case "date": .date
        case "time": .time
        case "timestamp_ntz": .timestamp
        case "timestamp_ltz", "timestamp_tz": .timestampWithTimeZone
        case "variant", "object", "array", "map": .json
        case "geography", "geometry": .spatial
        case "vector": .vector
        case "decfloat": .decimal
        case "ipaddress": .network
        case let type where type.hasPrefix("interval"): .interval
        default: .other
        }
    }

    // MARK: Values from JSON results

    /// A JSON result's value as canonical text. `timeZone` is the session's (`TIMEZONE`), for TIMESTAMP_LTZ. A value that
    /// isn't what its type promises is kept as Snowflake sent it.
    static func canonical(_ text: String, type rowType: SnowflakeRowType, timeZone: TimeZone) -> String {
        switch rowType.type {
        case "fixed": return fixed(text, scale: rowType.scale ?? 0)
        case "real": return Double(text.trimmingCharacters(in: .whitespaces)).map(SnowflakeWireValues.double) ?? text
        case "binary": return text.uppercased()
        case "boolean":
            switch text.lowercased() {
            case "1", "true": return "true"
            case "0", "false": return "false"
            default: return text
            }
        case "date":
            guard let days = Int64(text) else { return text }
            return date(days: days)
        case "time":
            guard let (seconds, nanos) = epoch(text) else { return text }
            return time(seconds: seconds, nanos: nanos)
        case "timestamp_ntz":
            guard let (seconds, nanos) = epoch(text) else { return text }
            return timestamp(seconds: seconds, nanos: nanos)
        case "timestamp_ltz":
            guard let (seconds, nanos) = epoch(text), secondRange.contains(seconds) else { return text }
            let offset = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(seconds)))
            return timestamp(seconds: seconds + Int64(offset), nanos: nanos) + " " + self.offset(minutes: offset / 60)
        case "timestamp_tz":
            let parts = text.split(separator: " ")
            guard parts.count == 2, let (seconds, nanos) = epoch(String(parts[0])), let biased = Int(parts[1]) else {
                // Without its offset, the time is UTC's.
                guard let (seconds, nanos) = epoch(text) else { return text }
                return timestamp(seconds: seconds, nanos: nanos) + " +00:00"
            }
            // The offset in minutes plus 1440: from 0 (-24:00) to 2880 (+24:00).
            guard (0...2880).contains(biased), secondRange.contains(seconds) else { return text }
            let minutes = biased - 1440
            return timestamp(seconds: seconds + Int64(minutes) * 60, nanos: nanos) + " " + offset(minutes: minutes)
        default:
            return text
        }
    }

    /// An exact decimal with exactly `scale` fraction digits: "12.30" for NUMBER(10,2)'s 12.3.
    static func fixed(_ text: String, scale: Int) -> String {
        guard scale > 0, !text.contains("e"), !text.contains("E") else { return text }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = parts[0].isEmpty || parts[0] == "-" ? parts[0] + "0" : parts[0]
        let fraction = parts.count > 1 ? String(parts[1]) : ""
        guard fraction.count < scale else { return whole + "." + fraction }
        return whole + "." + fraction + String(repeating: "0", count: scale - fraction.count)
    }

    /// A FLOAT: the shortest digits that read back as the same number, in fixed notation from 10⁻⁵ up to 10¹⁶ and with an
    /// exponent outside it ("0.1", "100", "1e+100", "1.5e-07"); `inf`, `-inf`, `NaN`.
    static func double(_ value: Double) -> String {
        guard value.isFinite else { return value.isNaN ? "NaN" : value < 0 ? "-inf" : "inf" }
        if value == 0 { return value.sign == .minus ? "-0" : "0" }
        var text = value.description
        if text.hasSuffix(".0") { text.removeLast(2) }
        return text
    }

    /// Seconds and nanoseconds from Snowflake's "seconds.fraction" ("1704164645.123000000", "-1.500000000"), the seconds
    /// rounded down so the nanoseconds are never negative.
    static func epoch(_ text: String) -> (seconds: Int64, nanos: Int)? {
        var body = Substring(text.trimmingCharacters(in: .whitespaces))
        let negative = body.hasPrefix("-")
        if negative || body.hasPrefix("+") { body = body.dropFirst() }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = Int64(parts[0].isEmpty ? "0" : parts[0]), whole >= 0 else { return nil }
        var nanos = 0
        if parts.count > 1 {
            guard parts[1].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            let digits = parts[1].prefix(9)
            guard let value = Int(digits.isEmpty ? "0" : digits) else { return nil }
            nanos = value * Int(pow(10, Double(9 - digits.count)))
        }
        if !negative { return (whole, nanos) }
        return nanos == 0 ? (-whole, 0) : (-whole - 1, 1_000_000_000 - nanos)
    }

    /// The days from 1970-01-01 dates are shown for (some 270 million years either way); a value past them (a reply
    /// that makes no sense) is shown as its number.
    static let dayRange: ClosedRange<Int64> = -100_000_000_000...100_000_000_000
    /// The seconds from the epoch timestamps are shown for: the same span as `dayRange`.
    static let secondRange: ClosedRange<Int64> = (dayRange.lowerBound * 86_400)...(dayRange.upperBound * 86_400)
    /// The years dates are read in, as text a person or a file gives.
    static let yearLimit: Int64 = 100_000_000

    /// "2024-01-02" for days since 1970-01-01; the number itself for days past `dayRange`.
    static func date(days: Int64) -> String {
        guard dayRange.contains(days) else { return String(days) }
        let (year, month, day) = civil(fromDays: days)
        return yearText(year) + "-" + twoDigits(month) + "-" + twoDigits(day)
    }

    /// "10:11:12.5" for seconds since midnight and nanoseconds.
    static func time(seconds: Int64, nanos: Int) -> String {
        let second = ((seconds % 86_400) + 86_400) % 86_400
        return twoDigits(Int(second / 3600)) + ":" + twoDigits(Int(second / 60 % 60)) + ":" + twoDigits(Int(second % 60)) + fraction(nanos)
    }

    /// "2024-01-02 10:11:12.5" for seconds since the epoch (wall-clock seconds) and nanoseconds; the number of seconds
    /// itself past `secondRange`.
    static func timestamp(seconds: Int64, nanos: Int) -> String {
        guard secondRange.contains(seconds) else { return String(seconds) + fraction(nanos) }
        let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
        return date(days: days) + " " + time(seconds: seconds - days * 86_400, nanos: nanos)
    }

    /// ".5" for 500,000,000 nanoseconds; "" for none.
    static func fraction(_ nanos: Int) -> String {
        guard nanos > 0 else { return "" }
        var digits = String(nanos)
        digits = String(repeating: "0", count: 9 - digits.count) + digits
        while digits.hasSuffix("0") { digits.removeLast() }
        return "." + digits
    }

    /// "+05:30", "-08:00".
    static func offset(minutes: Int) -> String {
        let magnitude = minutes.magnitude
        return (minutes < 0 ? "-" : "+") + twoDigits(Int(magnitude / 60)) + ":" + twoDigits(Int(magnitude % 60))
    }

    private static func twoDigits(_ value: Int) -> String {
        value < 10 ? "0" + String(value) : String(value)
    }

    private static func yearText(_ year: Int64) -> String {
        let digits = String(year.magnitude)
        return (year < 0 ? "-" : "") + String(repeating: "0", count: max(0, 4 - digits.count)) + digits
    }

    /// The proleptic Gregorian date of a day counted from 1970-01-01. Days past `dayRange` are taken as its ends
    /// (callers check first), so nothing overflows.
    static func civil(fromDays days: Int64) -> (year: Int64, month: Int, day: Int) {
        let z = min(max(days, dayRange.lowerBound), dayRange.upperBound) + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = Int(dayOfYear - (153 * monthIndex + 2) / 5 + 1)
        let month = Int(monthIndex < 10 ? monthIndex + 3 : monthIndex - 9)
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    /// The day counted from 1970-01-01 of a proleptic Gregorian date.
    static func days(year: Int64, month: Int, day: Int) -> Int64 {
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let monthIndex = Int64(month > 2 ? month - 3 : month + 9)
        let dayOfYear = (153 * monthIndex + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    // MARK: Bindings

    /// The binding type for a parameter's type as SQL writes it ("NUMBER(38,2)" is FIXED); TEXT when there's none or it's
    /// one Snowflake converts from text (VARIANT, GEOGRAPHY…).
    static func bindType(for type: RelationalColumnType?) -> String {
        guard let type else { return "TEXT" }
        let base = type.name.uppercased().prefix { $0.isLetter || $0 == "_" }
        switch base {
        case "NUMBER", "DECIMAL", "NUMERIC", "INT", "INTEGER", "BIGINT", "SMALLINT", "TINYINT", "BYTEINT": return "FIXED"
        case "FLOAT", "FLOAT4", "FLOAT8", "DOUBLE", "REAL": return "REAL"
        case "BOOLEAN": return "BOOLEAN"
        case "BINARY", "VARBINARY": return "BINARY"
        case "DATE": return "DATE"
        case "TIME": return "TIME"
        case "TIMESTAMP_NTZ", "DATETIME", "TIMESTAMPNTZ", "TIMESTAMP_WITHOUT_TIME_ZONE": return "TIMESTAMP_NTZ"
        case "TIMESTAMP_LTZ", "TIMESTAMPLTZ": return "TIMESTAMP_LTZ"
        case "TIMESTAMP_TZ", "TIMESTAMPTZ": return "TIMESTAMP_TZ"
        default: break
        }
        switch type.category {
        case .integer, .decimal: return "FIXED"
        case .floatingPoint: return "REAL"
        case .boolean: return "BOOLEAN"
        case .binary: return "BINARY"
        case .date: return "DATE"
        case .time: return "TIME"
        case .timestamp: return "TIMESTAMP_NTZ"
        default: return "TEXT"
        }
    }

    /// Canonical text as a binding of `bindType` carries it: DATE as milliseconds since the epoch, TIME as nanoseconds
    /// since midnight, TIMESTAMP_NTZ and _LTZ as nanoseconds since the epoch, TIMESTAMP_TZ as those and its offset in
    /// minutes plus 1440, BOOLEAN as `true`/`false`, BINARY as hex. Nil when the text isn't a value of the type: it's
    /// sent as TEXT then, for Snowflake to convert (a TIMESTAMP_LTZ without an offset is then in the session's time zone).
    static func bindValue(_ text: String, as bindType: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch bindType {
        case "FIXED": return isDecimal(trimmed) ? trimmed : nil
        case "REAL": return Double(trimmed) != nil ? trimmed : nil
        case "TEXT": return text
        case "BOOLEAN":
            switch trimmed.lowercased() {
            case "true", "1", "t", "yes", "on": return "true"
            case "false", "0", "f", "no", "off": return "false"
            default: return nil
            }
        case "BINARY":
            let hex = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") ? String(trimmed.dropFirst(2)) : trimmed
            guard hex.count.isMultiple(of: 2), hex.allSatisfy(\.isHexDigit) else { return nil }
            return hex.uppercased()
        case "DATE":
            guard let days = parseDate(Substring(trimmed)) else { return nil }
            return String(days * 86_400_000)
        case "TIME":
            guard let (seconds, nanos) = parseTime(Substring(trimmed)) else { return nil }
            return nanosText(seconds: seconds, nanos: nanos)
        case "TIMESTAMP_NTZ":
            guard let parsed = parseTimestamp(trimmed), parsed.offsetMinutes == nil else { return nil }
            return nanosText(seconds: parsed.seconds, nanos: parsed.nanos)
        case "TIMESTAMP_LTZ":
            guard let parsed = parseTimestamp(trimmed), let offset = parsed.offsetMinutes else { return nil }
            return nanosText(seconds: parsed.seconds - Int64(offset) * 60, nanos: parsed.nanos)
        case "TIMESTAMP_TZ":
            guard let parsed = parseTimestamp(trimmed), let offset = parsed.offsetMinutes else { return nil }
            return nanosText(seconds: parsed.seconds - Int64(offset) * 60, nanos: parsed.nanos) + " " + String(offset + 1440)
        default: return text
        }
    }

    /// Whether text is a decimal number: "-12", "3.50", ".5", "1e3".
    static func isDecimal(_ text: String) -> Bool {
        var bytes = Substring(text).utf8[...]
        if let sign = bytes.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
        let isDigit = { (byte: UInt8) in byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
        let whole = bytes.prefix(while: isDigit)
        bytes = bytes.dropFirst(whole.count)
        var digits = whole.count
        if bytes.first == UInt8(ascii: ".") {
            bytes = bytes.dropFirst()
            let fraction = bytes.prefix(while: isDigit)
            digits += fraction.count
            bytes = bytes.dropFirst(fraction.count)
        }
        guard digits > 0 else { return false }
        if let mark = bytes.first, mark == UInt8(ascii: "e") || mark == UInt8(ascii: "E") {
            bytes = bytes.dropFirst()
            if let sign = bytes.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") { bytes = bytes.dropFirst() }
            let exponent = bytes.prefix(while: isDigit)
            guard !exponent.isEmpty else { return false }
            bytes = bytes.dropFirst(exponent.count)
        }
        return bytes.isEmpty
    }

    /// Nanoseconds as decimal text, for any number of seconds (past what 64 bits of nanoseconds hold).
    static func nanosText(seconds: Int64, nanos: Int) -> String {
        func padded(_ value: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: 9 - digits.count) + digits
        }
        if seconds >= 0 { return seconds == 0 ? String(nanos) : String(seconds) + padded(nanos) }
        if nanos == 0 { return "-" + String(-seconds) + padded(0) }
        let whole = -seconds - 1
        return "-" + (whole == 0 ? String(1_000_000_000 - nanos) : String(whole) + padded(1_000_000_000 - nanos))
    }

    /// Days since 1970-01-01 for "YYYY-MM-DD".
    static func parseDate(_ text: Substring) -> Int64? {
        let negative = text.hasPrefix("-")
        let parts = (negative ? text.dropFirst() : text).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1].count == 2, parts[2].count == 2, let year = Int64(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        let signed = negative ? -year : year
        guard (-yearLimit...yearLimit).contains(signed) else { return nil }
        let days = days(year: signed, month: month, day: day)
        // A day past its month's end (February 30th) comes back as another date.
        guard civil(fromDays: days) == (signed, month, day) else { return nil }
        return days
    }

    /// Seconds since midnight and nanoseconds for "HH:MM:SS[.fraction]".
    static func parseTime(_ text: Substring) -> (seconds: Int64, nanos: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        let secondParts = parts[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let second = Int(secondParts[0]), (0...59).contains(second) else { return nil }
        var nanos = 0
        if secondParts.count > 1 {
            let digits = secondParts[1]
            guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(digits) else { return nil }
            nanos = value * Int(pow(10, Double(9 - digits.count)))
        }
        return (Int64(hour * 3600 + minute * 60 + second), nanos)
    }

    /// Wall-clock seconds since the epoch, nanoseconds and the offset in minutes for "YYYY-MM-DD HH:MM:SS[.fraction]"
    /// with an optional " +HH:MM" (or "Z"); a "T" may stand for the space.
    static func parseTimestamp(_ text: String) -> (seconds: Int64, nanos: Int, offsetMinutes: Int?)? {
        var body = Substring(text)
        var offset: Int?
        if body.hasSuffix("Z") {
            offset = 0
            body = body.dropLast()
        } else if let sign = body.lastIndex(where: { $0 == "+" || $0 == "-" }), body.distance(from: body.startIndex, to: sign) > 10 {
            let zone = body[body.index(after: sign)...].trimmingCharacters(in: .whitespaces)
            let pieces = zone.split(separator: ":")
            guard let hours = pieces.first.flatMap({ Int($0) }), hours <= 23 else { return nil }
            let minutes = pieces.count > 1 ? Int(pieces[1]) ?? -1 : 0
            guard (0...59).contains(minutes) else { return nil }
            offset = (hours * 60 + minutes) * (body[sign] == "-" ? -1 : 1)
            body = body[..<sign]
        }
        body = Substring(body.trimmingCharacters(in: .whitespaces))
        guard let split = body.firstIndex(where: { $0 == " " || $0 == "T" }) else { return nil }
        guard let days = parseDate(body[..<split]), let (seconds, nanos) = parseTime(body[body.index(after: split)...]) else { return nil }
        return (days * 86_400 + seconds, nanos, offset)
    }
}
