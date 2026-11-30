import Foundation

extension SQLServerDialect {
    /// How SQL Server’s values are shown, compared, checked and edited.
    public var values: any RelationalValueSemantics { SQLServerValueSemantics(server: server) }
}

/// SQL Server’s values, from their canonical text: money with four decimals, `datetime`'s 1/300-second ticks,
/// `datetimeoffset` with its offset, GUIDs in SQL Server’s sort order, binary as `0x…`, spatial values as WKT.
public struct SQLServerValueSemantics: RelationalValueSemantics {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?

    /// The semantics for a server, or for none before connecting.
    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    /// The text a cell shows: long text cut at `limit` characters with "…", newlines as "⏎", JSON on one line, binary
    /// as its hex cut at `limit` characters (0 shows everything). NULL is the caller’s to show.
    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        switch type.category {
        case .binary: SQLServerValueText.cut(text, limit: limit, replacingNewlines: false)
        case .json: SQLServerValueText.cut(RelationalJSONText.oneLine(text), limit: limit, replacingNewlines: true)
        default: SQLServerValueText.cut(text, limit: limit, replacingNewlines: true)
        }
    }

    /// Orders two values the way SQL Server would, NULLs last: numbers by value with every digit, dates and times by
    /// instant (`datetimeoffset` in UTC), GUIDs by SQL Server’s byte order, binary byte by byte, `hierarchyid` depth
    /// first, text by the column’s collation as far as its flags tell (binary collations by code unit, otherwise
    /// ignoring case unless it’s case-sensitive), anything else by code point.
    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        SQLServerValueOrder.compare(lhs, rhs, type: type)
    }

    /// Why `text` can’t be a value of `type`, checked before an edit is sent ("“12a” isn’t a whole number."), or nil
    /// when it may be (the server has the last word).
    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        SQLServerValueCheck.problem(with: text, for: type)
    }

    /// The text an editor starts from: JSON indented two spaces a level, XML laid out an element a line, everything else
    /// as it is ("" for NULL).
    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        switch type.category {
        case .json: return RelationalJSONText.pretty(text)
        case .xml: return SQLServerXMLText.laidOut(text)
        default: return text
        }
    }

    /// The bytes of a binary value’s text (`0x…`); nil for text that isn’t one.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        TDSHex.bytes(text).map { Data($0) }
    }

    /// The canonical text of bytes for a binary column: `0x` and upper-case hex.
    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        data.withUnsafeBytes { TDSHex.text($0, limit: nil).text }
    }
}

// MARK: Display

/// Cutting text for a cell.
enum SQLServerValueText {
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

// MARK: Order

/// Puts values of one type in SQL Server’s order, from their text.
enum SQLServerValueOrder {
    /// Two values or NULLs in order, NULLs last.
    static func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (let left?, let right?): return compare(left, right, type: type)
        }
    }

    /// Two values in order by their type’s category.
    static func compare(_ lhs: String, _ rhs: String, type: RelationalColumnType) -> ComparisonResult {
        switch type.category {
        case .integer, .decimal, .money:
            if lhs == rhs { return .orderedSame }
            return parsed(lhs, rhs, { RelationalDecimalText($0.replacingOccurrences(of: ",", with: "")) }, by: RelationalDecimalText.compare)
        case .floatingPoint:
            return parsed(lhs, rhs, { Double($0.trimmingCharacters(in: .whitespaces)) }, by: ordered)
        case .boolean:
            return parsed(lhs, rhs, { (try? TDSNumbers.bit($0).get()).map(Int.init) }, by: ordered)
        case .date, .time, .timestamp, .timestampWithTimeZone:
            return parsed(lhs, rhs, TDSTemporal.instant) { left, right in
                left.day != right.day ? ordered(left.day, right.day) : ordered(left.nanoseconds, right.nanoseconds)
            }
        case .uuid:
            return parsed(lhs, rhs, TDSGUID.bytes) { left, right in
                for index in TDSGUID.sortOrder where left[index] != right[index] { return ordered(left[index], right[index]) }
                return .orderedSame
            }
        case .binary:
            return parsed(lhs, rhs, TDSHex.bytes) { left, right in
                for (l, r) in zip(left, right) where l != r { return ordered(l, r) }
                return ordered(left.count, right.count)
            }
        case .hierarchy:
            return TDSHierarchyID.compare(lhs, rhs) ?? codePoints(lhs, rhs)
        case .text:
            return compareText(lhs, rhs, type: type)
        case .other where type.name.lowercased() == "sql_variant":
            if let left = RelationalDecimalText(lhs), let right = RelationalDecimalText(rhs), left.kind == .finite, right.kind == .finite {
                return RelationalDecimalText.compare(left, right)
            }
            return compareText(lhs, rhs, type: type)
        default:
            return codePoints(lhs, rhs)
        }
    }

    /// Text in the column’s collation as far as its flags tell: binary collations by UTF-16 unit, case-sensitive ones
    /// by character, the rest ignoring case (ties broken by character, so the order is total).
    private static func compareText(_ lhs: String, _ rhs: String, type: RelationalColumnType) -> ComparisonResult {
        let flags = collationFlags(in: type.nativeID) ?? 0x01
        if flags & 0x30 != 0 { return utf16Units(lhs, rhs) }
        let ignoresCase = flags & 0x01 != 0
        let ignoresAccents = flags & 0x02 != 0
        var options: String.CompareOptions = []
        if ignoresCase { options.insert(.caseInsensitive) }
        if ignoresAccents { options.insert(.diacriticInsensitive) }
        if !options.isEmpty {
            let order = lhs.compare(rhs, options: options)
            if order != .orderedSame { return order }
        }
        return lhs.compare(rhs)
    }

    /// A native ID’s collation flags, read straight from its `c=` field (sorting compares many times).
    private static func collationFlags(in nativeID: String) -> UInt8? {
        guard nativeID.hasPrefix("tds:"), let field = nativeID.range(of: ";c=") else { return nil }
        let digits = Array(nativeID.utf8[field.upperBound...].prefix(8))
        guard digits.count == 8 else { return nil }
        var info: UInt32 = 0
        for index in 0..<4 {
            guard let high = RelationalDecimalText.hexValue(digits[index * 2]), let low = RelationalDecimalText.hexValue(digits[index * 2 + 1]) else { return nil }
            info |= UInt32(high << 4 | low) << (8 * UInt32(index))
        }
        return UInt8((info >> 20) & 0xFF)
    }

    /// Orders by the parsed values; text that doesn’t parse goes after the values that do, in code point order.
    private static func parsed<Value>(_ lhs: String, _ rhs: String, _ parse: (String) -> Value?, by compare: (Value, Value) -> ComparisonResult) -> ComparisonResult {
        switch (parse(lhs), parse(rhs)) {
        case (let left?, let right?): return compare(left, right)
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

    /// By UTF-16 code unit, as SQL Server’s BIN2 collations compare nvarchar.
    static func utf16Units(_ lhs: String, _ rhs: String) -> ComparisonResult {
        for (l, r) in zip(lhs.utf16, rhs.utf16) where l != r { return ordered(l, r) }
        return ordered(lhs.utf16.count, rhs.utf16.count)
    }
}

// MARK: Checks

/// Checks a value typed into a cell before it’s sent: the same rules `SQLServerValueCodec.encode` applies, plus the
/// column’s length and code page when its type tells them.
enum SQLServerValueCheck {
    /// Why `text` can’t be a value of the column type, or nil.
    static func problem(with text: String, for columnType: RelationalColumnType) -> String? {
        let info = TDSTypeInfo(columnType: columnType)
        switch columnType.category {
        case .integer:
            return TDSNumbers.integer(text, size: info?.length ?? 8).failureMessage
        case .boolean:
            return TDSNumbers.bit(text).failureMessage
        case .floatingPoint:
            return TDSNumbers.floatingPoint(text, size: info?.length ?? 8).failureMessage
        case .decimal:
            let precision = info?.precision ?? 38
            let scale = info?.scale ?? Swift.min(RelationalDecimalText(text).map { Swift.max($0.digits.count - $0.exponent, 0) } ?? 0, 38)
            return TDSNumbers.decimal(text, precision: precision, scale: scale, typeName: info?.sqlTypeName ?? "decimal").failureMessage
        case .money:
            return TDSNumbers.money(text, size: info?.length ?? 8).failureMessage
        case .uuid:
            return TDSGUID.bytes(text) == nil
                ? "“\(text)” isn’t a uniqueidentifier: write 32 hex digits as 8-4-4-4-12, like 6F9619FF-8B86-D011-B42D-00C04FC964FF." : nil
        case .binary:
            guard info?.isRowVersion != true else { return "A rowversion is set by the server; it can’t be edited." }
            guard let bytes = TDSHex.bytes(text) else { return "That isn’t binary in hex: write 0x and then two hex digits a byte, like 0x0A1B." }
            return lengthProblem(bytes.count, info: info, unit: "byte")
        case .text:
            return textProblem(text, info: info)
        case .json:
            guard case .failure(let problem) = RelationalJSONText.tokens(Array(text.utf8)) else {
                if info?.type == .json, let first = text.first(where: { !$0.isWhitespace }), first != "{" && first != "[" {
                    return "SQL Server’s json type holds an object or an array: start with { or [."
                }
                return nil
            }
            return "That isn’t valid JSON: \(problem.reason) (at character \(problem.position))."
        case .date, .time, .timestamp, .timestampWithTimeZone:
            return temporalProblem(text, info: info, category: columnType.category)
        case .spatial:
            return TDSSpatial.problem(with: text, isGeography: info?.systemUDTName == "geography" || columnType.name.lowercased() == "geography")
        case .hierarchy:
            return TDSHierarchyID.bytes(text).failureMessage
        case .vector:
            let dimensions = info.map { TDSVector.dimensions(length: $0.length ?? 8, elementType: $0.scale ?? 0) }
            do {
                _ = try TDSVector.bytes(text, dimensions: dimensions, elementType: info?.scale ?? 0)
                return nil
            } catch {
                return error.localizedDescription
            }
        default:
            return nil
        }
    }

    /// Too long for `char(n)`/`varchar(n)` in the column’s code page, or for `nchar(n)`/`nvarchar(n)` in UTF-16
    /// units; or a character the column’s code page lacks.
    private static func textProblem(_ text: String, info: TDSTypeInfo?) -> String? {
        guard let info else { return nil }
        switch info.type {
        case .bigChar, .bigVarChar, .char, .varChar, .text:
            if info.collation != nil {
                do {
                    let bytes = try TDSCodePages.bytes(of: text, collation: info.collation)
                    return lengthProblem(bytes.count, info: info, unit: "byte")
                } catch {
                    return error.localizedDescription
                }
            }
            return lengthProblem(text.utf8.count == text.unicodeScalars.count ? text.utf8.count : text.unicodeScalars.count, info: info, unit: "character")
        case .nChar, .nVarChar, .nText:
            return lengthProblem(text.utf16.count, info: info, unit: "character")
        default:
            return nil
        }
    }

    /// Why a value `count` units long doesn’t fit the type’s length; nil when it does or there’s no length.
    private static func lengthProblem(_ count: Int, info: TDSTypeInfo?, unit: String) -> String? {
        guard let info, let length = info.length, length != TDSTypeInfo.maxLength, [.bigChar, .bigVarChar, .nChar, .nVarChar, .bigBinary, .bigVarBinary,
                                                                                .char, .varChar, .binary, .varBinary].contains(info.type) else { return nil }
        let capacity = info.type == .nChar || info.type == .nVarChar ? length / 2 : length
        guard count > capacity else { return nil }
        return "That’s \(count) \(unit)\(count == 1 ? "" : "s"), but \(info.sqlTypeName) holds \(capacity)."
    }

    /// Why text can’t be a value of a date or time type (by the type when known, else by the category).
    private static func temporalProblem(_ text: String, info: TDSTypeInfo?, category: RelationalValueCategory) -> String? {
        let type = info ?? {
            switch category {
            case .date: return .date
            case .time: return .time(7)
            case .timestampWithTimeZone: return .datetimeOffset(7)
            default: return .datetime2(7)
            }
        }()
        do {
            switch type.type {
            case .dateN: _ = try TDSTemporal.dateBytes(text)
            case .timeN: _ = try TDSTemporal.timeBytes(text, scale: type.scale ?? 7)
            case .datetimeOffsetN: _ = try TDSTemporal.dateTimeOffsetBytes(text, scale: type.scale ?? 7)
            case .datetimeN, .datetime, .datetime4:
                _ = try type.length == 4 || type.type == .datetime4 ? TDSTemporal.smallDatetimeBytes(text) : TDSTemporal.datetimeBytes(text)
            default: _ = try TDSTemporal.dateTime2Bytes(text, scale: type.scale ?? 7)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

extension Result where Failure == SQLServerValueError {
    /// The failure’s sentence; nil on success.
    fileprivate var failureMessage: String? {
        if case .failure(let error) = self { return error.message }
        return nil
    }
}
