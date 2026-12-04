import Foundation
import os

extension MySQLDialect {
    /// How MySQL’s values are shown, compared, checked and edited.
    public var values: any RelationalValueSemantics { MySQLValueSemantics(server: server) }
}

extension MySQLDialect: RelationalExactNumberReading {
    /// Whether rows hold a FLOAT, which the server writes with 6 significant digits in its text rows. FLOAT(M,D) and
    /// DOUBLE values come whole.
    public func roundsNumbers(of types: [RelationalColumnType]) -> Bool {
        types.contains { MySQLQueryText.valueKind($0) == .float }
    }
}

/// MySQL’s values, from their canonical text: exact DECIMALs and BIGINT UNSIGNED, BIT and YEAR, dates and times with
/// their fractional seconds (and MySQL’s zero dates), ENUM and SET labels, JSON laid out for editing, binary as `0x…`,
/// spatial values as WKT.
public struct MySQLValueSemantics: RelationalValueSemantics {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?

    /// The semantics for a server, or for none before connecting.
    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    /// The text a cell shows: long text cut at `limit` characters with "…", newlines as "⏎", JSON on one line, binary
    /// as its hex cut at `limit` characters (0 shows everything). NULL is the caller’s to show.
    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        switch type.category {
        case .binary: MySQLValueText.cut(text, limit: limit, replacingNewlines: false)
        case .json: MySQLValueText.cut(RelationalJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        default: MySQLValueText.cut(text, limit: limit, replacingNewlines: true)
        }
    }

    /// Orders two values the way MySQL would, NULLs last: numbers by value with every digit (BIGINT UNSIGNED and
    /// DECIMAL exactly), dates and times by when they are (zero dates first), TIME by its signed length, BIT by its
    /// value, ENUM by its labels’ order and SET by its members’ bits when the type names them, binary byte by byte,
    /// text by its collation as far as its name tells (`_bin` by character code; the others by letter, then by accent
    /// unless they’re `_ai`, then by case, lower case first, when they’re `_cs`; PAD SPACE ignoring trailing spaces),
    /// anything else by code point.
    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        MySQLValueOrder.compare(lhs, rhs, type: type)
    }

    /// Why `text` can’t be a value of `type`, checked before an edit is sent ("“300” is out of range for tinyint,
    /// which holds -128 to 127."), or nil when it may be (the server has the last word). A spatial value is checked in
    /// the axis order of the server’s systems; before connecting, by MySQL’s own systems alone, so a geographic system
    /// only a server defines has its coordinates checked by that server as the value is saved.
    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        MySQLValueCheck.problem(with: text, for: type, spatialSystems: server?.spatialSystems ?? .builtIn)
    }

    /// The text an editor starts from: JSON indented two spaces a level, everything else as it is ("" for NULL).
    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        return type.category == .json ? RelationalJSONText.pretty(text) : text
    }

    /// The bytes of a binary value’s text (`0x…`); nil for text that isn’t one.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        MySQLHex.bytes(text).map { Data($0) }
    }

    /// The canonical text of bytes for a binary column: `0x` and upper-case hex.
    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        data.withUnsafeBytes { MySQLHex.text($0, limit: nil).text }
    }
}

// MARK: Display

/// Cutting text for a cell.
enum MySQLValueText {
    /// The first `limit` characters (all of them when `limit` isn’t positive) with "…" when there were more, each line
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
}

// MARK: Types

/// The MySQL types of shared column types, read once each: sorting compares many times.
enum MySQLTypeCache {
    /// The types read so far, at most 512 of them.
    private static let cache = OSAllocatedUnfairLock<[RelationalColumnType: MySQLTypeInfo]>(initialState: [:])

    /// The MySQL type a shared column type describes.
    static func info(for type: RelationalColumnType) -> MySQLTypeInfo {
        if let known = cache.withLock({ $0[type] }) { return known }
        let info = MySQLTypeInfo(columnType: type)
        cache.withLock { entries in
            if entries.count >= 512 { entries.removeAll() }
            entries[type] = info
        }
        return info
    }
}

// MARK: Order

/// Puts values of one type in MySQL’s order, from their text.
enum MySQLValueOrder {
    /// Two values or NULLs in order, NULLs last.
    static func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        case (let left?, let right?): compare(left, right, type: type)
        }
    }

    /// Two values in order by their type.
    static func compare(_ lhs: String, _ rhs: String, type: RelationalColumnType) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        switch type.category {
        case .integer, .decimal, .money:
            return parsed(lhs, rhs, { RelationalDecimalText($0) }, by: RelationalDecimalText.compare)
        case .floatingPoint:
            return parsed(lhs, rhs, MySQLNumberText.double, by: ordered)
        case .boolean:
            return parsed(lhs, rhs, MySQLValueEncoder.boolean, by: { ordered($0 ? 1 : 0, $1 ? 1 : 0) })
        case .bitString:
            return parsed(lhs, rhs, { MySQLBits.value($0)?.value }, by: ordered)
        case .date, .timestamp, .timestampWithTimeZone:
            return parsed(lhs, rhs, instant, by: ordered)
        case .time:
            return parsed(lhs, rhs, duration, by: ordered)
        case .binary:
            return parsed(lhs, rhs, MySQLHex.bytes) { left, right in
                for (l, r) in zip(left, right) where l != r { return ordered(l, r) }
                return ordered(left.count, right.count)
            }
        case .enumeration:
            let info = MySQLTypeCache.info(for: type)
            guard let labels = info.labels else { return compareText(lhs, rhs, info: info) }
            return parsed(lhs, rhs, { label in label.isEmpty ? 0 : labels.firstIndex(of: label).map { $0 + 1 } }, by: ordered)
        case .text:
            return compareText(lhs, rhs, info: MySQLTypeCache.info(for: type))
        case .other:
            let info = MySQLTypeCache.info(for: type)
            guard info.kind == .set, let labels = info.labels else { return codePoints(lhs, rhs) }
            return parsed(lhs, rhs, { setBits($0, labels: labels) }, by: ordered)
        default:
            return codePoints(lhs, rhs)
        }
    }

    /// A date or date and time as a number that orders them (zero dates first); nil for other text.
    private static func instant(_ text: String) -> Int64? {
        guard let parts = MySQLTemporalText.dateTime(text) else { return nil }
        let clock = parts.clock
        let day = Int64(parts.date.year) * 10_000 + Int64(parts.date.month) * 100 + Int64(parts.date.day)
        let seconds = Int64(clock?.hours ?? 0) * 3_600 + Int64(clock?.minutes ?? 0) * 60 + Int64(clock?.seconds ?? 0)
        return (day * 86_400 + seconds) * 1_000_000 + Int64(clock?.micro ?? 0)
    }

    /// A TIME as signed microseconds; nil for other text.
    private static func duration(_ text: String) -> Int64? {
        guard let clock = MySQLTemporalText.clock(text, allowsPastDay: true) else { return nil }
        let length = (Int64(clock.hours) * 3_600 + Int64(clock.minutes) * 60 + Int64(clock.seconds)) * 1_000_000 + Int64(clock.micro)
        return clock.isNegative ? -length : length
    }

    /// A SET value’s members as the number MySQL keeps (a bit per label); nil when a member isn’t a label.
    private static func setBits(_ text: String, labels: [String]) -> UInt64? {
        guard !text.isEmpty else { return 0 }
        var bits: UInt64 = 0
        for member in text.split(separator: ",", omittingEmptySubsequences: false) {
            guard let index = labels.firstIndex(of: String(member)), index < 64 else { return nil }
            bits |= 1 << UInt64(index)
        }
        return bits
    }

    /// Text in its collation as far as its name tells: binary ones by code point; the others letter by letter first,
    /// then (unless they ignore accents: `_ai`, and the older `_ci` ones) by accents, then (when they’re `_cs`) by case,
    /// lower case first; PAD SPACE ones ignoring trailing spaces. Ties are broken by code point, so the order is total.
    static func compareText(_ lhs: String, _ rhs: String, info: MySQLTypeInfo) -> ComparisonResult {
        let collation = info.characterSet ?? MySQLCharacterSet.with(id: MySQLCharacterSet.utf8mb4DefaultID)
        var left = Substring(lhs)
        var right = Substring(rhs)
        if collation?.padsWithSpaces == true {
            while left.last == " " { left = left.dropLast() }
            while right.last == " " { right = right.dropLast() }
        }
        if info.hasBinaryCollation || collation?.comparesByCode == true {
            let order = codePoints(String(left), String(right))
            return order == .orderedSame ? codePoints(lhs, rhs) : order
        }
        let name = collation?.collation ?? "utf8mb4_0900_ai_ci"
        let caseSensitive = name.hasSuffix("_cs")
        let accentSensitive = name.contains("_as_") || (caseSensitive && !name.contains("_ai_"))
        let letters = left.compare(right, options: [.caseInsensitive, .diacriticInsensitive])
        if letters != .orderedSame { return letters }
        if accentSensitive {
            let accents = left.compare(right, options: [.caseInsensitive])
            if accents != .orderedSame { return accents }
        }
        if caseSensitive {
            let cases = codePoints(swappingCase(left), swappingCase(right))
            if cases != .orderedSame { return cases }
        }
        return codePoints(lhs, rhs)
    }

    /// Text with its lower and upper case swapped, so that comparing by code point puts lower case first.
    private static func swappingCase(_ text: Substring) -> String {
        String(text.map { character -> String in
            if character.isLowercase { return character.uppercased() }
            if character.isUppercase { return character.lowercased() }
            return String(character)
        }.joined())
    }

    /// Orders by the parsed values; text that doesn’t parse goes after the values that do, in code point order.
    private static func parsed<Value>(_ lhs: String, _ rhs: String, _ parse: (String) -> Value?, by compare: (Value, Value) -> ComparisonResult) -> ComparisonResult {
        switch (parse(lhs), parse(rhs)) {
        case (let left?, let right?):
            let order = compare(left, right)
            return order == .orderedSame ? codePoints(lhs, rhs) : order
        case (.some, nil): return .orderedAscending
        case (nil, .some): return .orderedDescending
        case (nil, nil): return codePoints(lhs, rhs)
        }
    }

    /// Two comparable values in order.
    private static func ordered<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : lhs == rhs ? .orderedSame : .orderedDescending
    }

    /// By code point (the UTF-8 bytes’ order).
    static func codePoints(_ lhs: String, _ rhs: String) -> ComparisonResult {
        for (l, r) in zip(lhs.utf8, rhs.utf8) where l != r { return ordered(l, r) }
        return ordered(lhs.utf8.count, rhs.utf8.count)
    }
}

// MARK: Checks

/// Checks a value typed into a cell before it’s sent: whether it reads as the type (as `MySQLValueCodec.encodeParameter`
/// reads it), and whether it fits the column: an integer type’s range, DECIMAL’s precision, a length in characters or
/// bytes, a character set’s characters, ENUM’s labels and SET’s members, a date’s calendar, TIME’s and TIMESTAMP’s
/// ranges, WKT that MySQL reads.
enum MySQLValueCheck {
    /// Why `text` can’t be a value of the column type, or nil; a spatial value in the axis order of the `spatialSystems`
    /// of the server it goes to.
    static func problem(with text: String, for columnType: RelationalColumnType, spatialSystems: MySQLSpatialSystems) -> String? {
        let info = MySQLTypeCache.info(for: columnType)
        switch info.kind {
        case .tinyint, .smallint, .mediumint, .int, .bigint:
            return integerProblem(text, info: info)
        case .year:
            return yearProblem(text)
        case .boolean:
            return MySQLValueEncoder.boolean(text) == nil ? "“\(text)” isn’t true or false: write true or false, or 1 or 0." : nil
        case .decimal:
            return decimalProblem(text, info: info, isMariaDB: spatialSystems.isMariaDB)
        case .float, .double:
            return floatProblem(text, info: info, isMariaDB: spatialSystems.isMariaDB)
        case .bit:
            guard let (_, bits) = MySQLBits.value(text) else { return "“\(text)” isn’t a bit value: write binary digits, like 0101." }
            let width = info.length ?? 64
            return bits > width ? "“\(text)” takes \(bits) bits, but \(info.name) holds \(width)." : nil
        case .date, .datetime, .timestamp:
            return temporalProblem(text, info: info)
        case .time:
            guard let clock = MySQLTemporalText.clock(text, allowsPastDay: true) else {
                return "“\(text)” isn’t a time: write it as hh:mm:ss, like 12:35:29 or -838:59:59."
            }
            let seconds = clock.hours * 3_600 + clock.minutes * 60 + clock.seconds
            let limit = 838 * 3_600 + 59 * 60 + 59
            return seconds > limit || (seconds == limit && clock.micro > 0) ? "“\(text)” is out of range for time, which holds -838:59:59 to 838:59:59." : nil
        case .char, .varchar, .tinytext, .text, .mediumtext, .longtext:
            return textProblem(text, info: info)
        case .binary, .varbinary, .tinyblob, .blob, .mediumblob, .longblob:
            guard let bytes = MySQLHex.bytes(text) else { return "That isn’t binary in hex: write 0x and then two hex digits a byte, like 0x0A1B." }
            return lengthProblem(bytes.count, info: info, unit: "byte")
        case .enumeration:
            return labelProblem(text, info: info)
        case .set:
            return memberProblem(text, info: info)
        case .json:
            guard case .failure(let problem) = RelationalJSONText.tokens(Array(text.utf8)) else { return nil }
            return "That isn’t valid JSON: \(problem.reason) (at character \(problem.position))."
        case .spatial:
            do {
                _ = try MySQLSpatial.bytes(of: text, systems: spatialSystems)
                return nil
            } catch {
                return error.localizedDescription
            }
        case .vector:
            do {
                // MariaDB’s results give a vector as its bytes (`0x…`), four to a number.
                let shown = spatialSystems.isMariaDB ? MySQLHex.bytes(text) : nil
                if let shown, !shown.count.isMultiple(of: 4) { return "That’s \(shown.count) bytes, but a vector’s numbers are four bytes each." }
                let count = try (shown ?? MySQLVector.bytes(of: text)).count / 4
                if let length = info.length, count > length { return "That’s \(count) numbers, but \(info.name) holds \(length)." }
                return nil
            } catch {
                return error.localizedDescription
            }
        case .null, .unknown:
            return nil
        }
    }

    /// Not a whole number, or out of the integer type’s range.
    private static func integerProblem(_ text: String, info: MySQLTypeInfo) -> String? {
        guard let (isNegative, size) = MySQLNumberText.wholeNumber(text) else { return "“\(text)” isn’t a whole number." }
        let range = MySQLNumberText.range(of: info.kind, isUnsigned: info.isUnsigned)
        if let size, MySQLNumberText.contains(range, isNegative: isNegative, magnitude: size) { return nil }
        return "“\(text)” is out of range for \(info.name), which holds \(range.lower) to \(range.upper)."
    }

    /// YEAR takes 1901 to 2155, 0 (`0000`), and 1 to 99 (2001 to 2069 and 1970 to 1999).
    private static func yearProblem(_ text: String) -> String? {
        guard let (isNegative, size) = MySQLNumberText.wholeNumber(text) else { return "“\(text)” isn’t a year: write four digits, like 2024." }
        if !isNegative || size == 0, let size, size <= 99 || (1901...2155).contains(size) { return nil }
        return "“\(text)” is out of range for year, which holds 1901 to 2155 (and 0000)."
    }

    /// Not a number, or too many digits before the point for DECIMAL(P,S) (more after it are rounded).
    private static func decimalProblem(_ text: String, info: MySQLTypeInfo, isMariaDB: Bool = false) -> String? {
        guard let number = RelationalDecimalText(text) else { return MySQLValueEncoder.notANumber(text, isMariaDB: isMariaDB).message }
        guard number.kind == .finite else { return "\(mySQLOrMariaDB(isMariaDB: isMariaDB))’s DECIMAL can’t hold NaN or infinity." }
        let precision = info.length ?? 65
        let scale = info.scale ?? 0
        let largest = MySQLNumberText.largestDecimal(precision: precision, scale: scale)
        if info.isUnsigned, number.isNegative, !number.rounded(toScale: scale).isZero {
            return "“\(text)” is out of range for \(info.name), which holds 0 to \(largest)."
        }
        guard number.fits(precision: precision, scale: scale) else {
            return "“\(text)” is out of range for \(info.name), which holds \(info.isUnsigned ? "0" : "-" + largest) to \(largest)."
        }
        return nil
    }

    /// Not a number, NaN or infinity, or out of FLOAT’s, DOUBLE’s or FLOAT(M,D)’s range.
    private static func floatProblem(_ text: String, info: MySQLTypeInfo, isMariaDB: Bool = false) -> String? {
        guard let value = MySQLNumberText.double(text) else { return MySQLValueEncoder.notANumber(text, isMariaDB: isMariaDB).message }
        let outOfRange = "“\(text)” is out of range for \(info.name)."
        guard value.isFinite else { return outOfRange }
        if info.kind == .float, value.magnitude > Double(Float.greatestFiniteMagnitude) { return outOfRange }
        if info.isUnsigned, value < 0 { return outOfRange }
        if let digits = info.length, let scale = info.scale, let number = RelationalDecimalText(text), !number.fits(precision: digits, scale: scale) {
            let largest = MySQLNumberText.largestDecimal(precision: digits, scale: scale)
            return "“\(text)” is out of range for \(info.name), which holds \(info.isUnsigned ? "0" : "-" + largest) to \(largest)."
        }
        return nil
    }

    /// Not a date (or date and time), a day its month lacks, or out of TIMESTAMP’s range.
    private static func temporalProblem(_ text: String, info: MySQLTypeInfo) -> String? {
        guard let parts = MySQLTemporalText.dateTime(text) else {
            if info.kind == .date { return "“\(text)” isn’t a date: write it as YYYY-MM-DD, like 2024-05-08." }
            return "“\(text)” isn’t a date and time: write it as YYYY-MM-DD hh:mm:ss, like 2024-05-08 12:35:29."
        }
        guard info.kind == .timestamp else { return nil }
        let date = parts.date
        if date.year == 0 && date.month == 0 && date.day == 0 { return nil }
        let day = date.year * 10_000 + date.month * 100 + date.day
        if day < 1970_01_01 || day > 2038_01_19 || date.month == 0 || date.day == 0 {
            return "“\(text)” is out of range for timestamp, which holds 1970-01-01 00:00:01 to 2038-01-19 03:14:07 UTC."
        }
        return nil
    }

    /// Too long for the type, or a character its character set lacks.
    private static func textProblem(_ text: String, info: MySQLTypeInfo) -> String? {
        let characterSet = info.characterSet?.name ?? "utf8mb4"
        if let missing = MySQLText.firstUnheld(in: text, characterSet: characterSet) {
            return "“\(String(missing))” isn’t in \(characterSet), the column’s character set."
        }
        switch info.kind {
        case .char, .varchar:
            return lengthProblem(text.unicodeScalars.count, info: info, unit: "character")
        default:
            return lengthProblem(MySQLText.byteCount(of: text, characterSet: characterSet), info: info, unit: "byte")
        }
    }

    /// Why a value `count` units long doesn’t fit the type; nil when it does or there’s no limit.
    private static func lengthProblem(_ count: Int, info: MySQLTypeInfo, unit: String) -> String? {
        guard let capacity = info.capacity, count > capacity else { return nil }
        return "That’s \(count) \(unit)\(count == 1 ? "" : "s"), but \(info.name) holds \(capacity)."
    }

    /// Not one of an ENUM’s labels (compared as MySQL does: ignoring case unless the collation is binary, and trailing
    /// spaces).
    private static func labelProblem(_ text: String, info: MySQLTypeInfo) -> String? {
        guard let labels = info.labels, !labels.isEmpty else { return nil }
        if matches(text, labels: labels, info: info) { return nil }
        return "“\(text)” isn’t one of the labels: \(list(labels))."
    }

    /// A member that isn’t one of a SET’s labels.
    private static func memberProblem(_ text: String, info: MySQLTypeInfo) -> String? {
        guard let labels = info.labels, !labels.isEmpty, !text.isEmpty else { return nil }
        for member in text.split(separator: ",", omittingEmptySubsequences: false) where !matches(String(member), labels: labels, info: info) {
            return "“\(member)” isn’t one of the set’s members: \(list(labels))."
        }
        return nil
    }

    /// Whether text is one of the labels, as the server matches them: without trailing spaces, and ignoring case and
    /// accents as far as the column’s collation does (binary ones match exactly).
    private static func matches(_ text: String, labels: [String], info: MySQLTypeInfo) -> Bool {
        var value = Substring(text)
        while value.last == " " { value = value.dropLast() }
        let collation = info.characterSet
        if info.hasBinaryCollation || collation?.comparesByCode == true { return labels.contains { $0 == value } }
        let name = collation?.collation ?? "utf8mb4_0900_ai_ci"
        let caseSensitive = name.hasSuffix("_cs")
        let accentSensitive = name.contains("_as_") || (caseSensitive && !name.contains("_ai_"))
        var options: String.CompareOptions = []
        if !caseSensitive { options.insert(.caseInsensitive) }
        if !accentSensitive { options.insert(.diacriticInsensitive) }
        return labels.contains { $0.compare(value, options: options) == .orderedSame }
    }

    /// Labels for a sentence: up to ten, then “…”.
    private static func list(_ labels: [String]) -> String {
        labels.prefix(10).joined(separator: ", ") + (labels.count > 10 ? ", …" : "")
    }
}
