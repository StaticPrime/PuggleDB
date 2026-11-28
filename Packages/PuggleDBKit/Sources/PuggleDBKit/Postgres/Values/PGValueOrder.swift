import Foundation

/// Puts values of one type in the server's order, from their text (`PGValues.compare`).
enum PGValueOrder {
    static func compare(_ lhs: String?, _ rhs: String?, type: PGType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (let left?, let right?): return compare(left, right, type: type)
        }
    }

    static func compare(_ lhs: String, _ rhs: String, type: PGType) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        switch type.category {
        case .integer, .decimal:
            return parsed(lhs, rhs, { PGDecimalText($0) }, by: PGDecimalText.compare)
        case .floatingPoint:
            return parsed(lhs, rhs, floatingPoint, by: compareFloats)
        case .money:
            return parsed(lhs, rhs, money, by: PGDecimalText.compare)
        case .boolean:
            return parsed(lhs, rhs, { $0 == "t" ? 1 : $0 == "f" ? 0 : nil }, by: ordered)
        case .date:
            return parsed(lhs, rhs, PGTemporalText.date, by: ordered)
        case .timestamp:
            return parsed(lhs, rhs, PGTemporalText.timestamp, by: ordered)
        case .time:
            return parsed(lhs, rhs, PGTemporalText.time, by: ordered)
        case .interval:
            return parsed(lhs, rhs, PGTemporalText.interval, by: ordered)
        case .uuid:
            return codePoints(lhs.lowercased(), rhs.lowercased())
        case .network:
            if let left = PGNetworkAddress(lhs, cidr: true), let right = PGNetworkAddress(rhs, cidr: true) { return ordered(left, right) }
            return codePoints(macDigits(lhs), macDigits(rhs))
        case .enumeration:
            if let labels = type.enumLabels {
                return parsed(lhs, rhs, { labels.firstIndex(of: $0) }, by: ordered)
            }
        case .array:
            return compareArrays(lhs, rhs, type: type)
        case .range:
            if let subtype = rangeSubtypes[type.oid] { return compareRanges(lhs, rhs, subtype: subtype) }
            if let subtype = multirangeSubtypes[type.oid] { return compareMultiranges(lhs, rhs, subtype: subtype) }
        default:
            if type.oid == PGTypeOID.pgLSN { return parsed(lhs, rhs, logSequenceNumber, by: ordered) }
        }
        return codePoints(lhs, rhs)
    }

    /// Orders by the parsed values; text that doesn't parse goes after the values that do, in code point order, so the
    /// order stays consistent whatever a column holds.
    private static func parsed<Value>(_ lhs: String, _ rhs: String, _ parse: (String) -> Value?,
                                      by compare: (Value, Value) -> ComparisonResult) -> ComparisonResult {
        switch (parse(lhs), parse(rhs)) {
        case (let left?, let right?): return compare(left, right)
        case (.some, nil): return .orderedAscending
        case (nil, .some): return .orderedDescending
        case (nil, nil): return codePoints(lhs, rhs)
        }
    }

    private static func ordered<Value: Comparable>(_ lhs: Value, _ rhs: Value) -> ComparisonResult {
        lhs < rhs ? .orderedAscending : lhs == rhs ? .orderedSame : .orderedDescending
    }

    /// Text by code point (the "C" collation's order), which is the UTF-8 bytes' order.
    static func codePoints(_ lhs: String, _ rhs: String) -> ComparisonResult {
        var left = lhs.utf8.makeIterator()
        var right = rhs.utf8.makeIterator()
        while true {
            switch (left.next(), right.next()) {
            case (nil, nil): return .orderedSame
            case (nil, _): return .orderedAscending
            case (_, nil): return .orderedDescending
            case (let l?, let r?) where l != r: return l < r ? .orderedAscending : .orderedDescending
            default: continue
            }
        }
    }

    // MARK: Numbers

    private static func floatingPoint(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        switch trimmed.lowercased() {
        case "nan": return .nan
        case "infinity", "inf", "+infinity", "+inf": return .infinity
        case "-infinity", "-inf": return -.infinity
        default: return Double(trimmed)
        }
    }

    /// NaN after every number (and equal to itself), as the server puts it.
    private static func compareFloats(_ lhs: Double, _ rhs: Double) -> ComparisonResult {
        switch (lhs.isNaN, rhs.isNaN) {
        case (true, true): return .orderedSame
        case (true, false): return .orderedDescending
        case (false, true): return .orderedAscending
        default: return lhs < rhs ? .orderedAscending : lhs == rhs ? .orderedSame : .orderedDescending
        }
    }

    /// An amount of money as the server writes it for its locale ("$1,234.56", "-$1,234.56", "1.234,56 €"): its
    /// digits as one number, which orders amounts that all have the locale's same number of decimals.
    private static func money(_ text: String) -> PGDecimalText? {
        let digits = text.filter(\.isASCIIDigit)
        guard !digits.isEmpty else { return nil }
        let negative = text.contains("-") || text.contains("(")
        return PGDecimalText((negative ? "-" : "") + digits)
    }

    /// "16/B374D848" as one number.
    private static func logSequenceNumber(_ text: String) -> UInt64? {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let high = UInt64(parts[0], radix: 16), let low = UInt64(parts[1], radix: 16) else { return nil }
        return high << 32 | low
    }

    private static func macDigits(_ text: String) -> String {
        text.lowercased().filter(\.isHexDigit)
    }

    // MARK: Arrays and ranges

    /// Element by element with the element's type, a NULL element after any value, then the shorter array first.
    private static func compareArrays(_ lhs: String, _ rhs: String, type: PGType) -> ComparisonResult {
        let elementType = arrayElementType(type)
        let delimiter = PGBuiltinTypes.arrayDelimiter(forElement: type.elementOID ?? 0)
        guard let left = PGArrayText.elements(lhs, delimiter: delimiter), let right = PGArrayText.elements(rhs, delimiter: delimiter) else {
            return codePoints(lhs, rhs)
        }
        for (leftElement, rightElement) in zip(left, right) {
            let order: ComparisonResult
            if let leftText = leftElement, let rightText = rightElement, leftText.hasPrefix("{"), rightText.hasPrefix("{") {
                order = compareArrays(leftText, rightText, type: type)
            } else {
                order = compare(leftElement, rightElement, type: elementType)
            }
            if order != .orderedSame { return order }
        }
        return ordered(left.count, right.count)
    }

    /// An array's element type as far as the array's type tells: a built-in element's own type, else text.
    static func arrayElementType(_ type: PGType) -> PGType {
        let elementName = type.name.hasSuffix("[]") ? String(type.name.dropLast(2)) : ""
        if let oid = type.elementOID, var builtin = PGType.builtin(oid) {
            if !elementName.isEmpty { builtin.name = elementName }
            return builtin
        }
        return PGType(oid: type.elementOID ?? 0, name: elementName, category: .other)
    }

    /// The built-in range types' subtypes.
    static let rangeSubtypes: [UInt32: UInt32] = [
        3904: PGTypeOID.int4, 3926: PGTypeOID.int8, 3906: PGTypeOID.numeric, 3908: PGTypeOID.timestamp, 3910: PGTypeOID.timestamptz,
        3912: PGTypeOID.date,
    ]

    /// The built-in multirange types' subtypes.
    static let multirangeSubtypes: [UInt32: UInt32] = [
        4451: PGTypeOID.int4, 4536: PGTypeOID.int8, 4532: PGTypeOID.numeric, 4533: PGTypeOID.timestamp, 4534: PGTypeOID.timestamptz,
        4535: PGTypeOID.date,
    ]

    /// Empty ranges first; then by lower bound (unbounded first, an inclusive bound before an exclusive one at the
    /// same value), then by upper bound (unbounded last, exclusive before inclusive).
    private static func compareRanges(_ lhs: String, _ rhs: String, subtype: UInt32) -> ComparisonResult {
        guard let left = PGArrayText.range(lhs), let right = PGArrayText.range(rhs), let type = PGType.builtin(subtype) else {
            return codePoints(lhs, rhs)
        }
        return compareRanges(left, right, type: type)
    }

    private static func compareRanges(_ left: PGArrayText.Range, _ right: PGArrayText.Range, type: PGType) -> ComparisonResult {
        if left.isEmpty || right.isEmpty { return ordered(left.isEmpty ? 0 : 1, right.isEmpty ? 0 : 1) }
        let lower = compareBounds(left.lower, left.lowerInclusive, right.lower, right.lowerInclusive, isLower: true, type: type)
        if lower != .orderedSame { return lower }
        return compareBounds(left.upper, left.upperInclusive, right.upper, right.upperInclusive, isLower: false, type: type)
    }

    private static func compareBounds(_ lhs: String?, _ lhsInclusive: Bool, _ rhs: String?, _ rhsInclusive: Bool, isLower: Bool,
                                      type: PGType) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): return .orderedSame
        case (nil, _): return isLower ? .orderedAscending : .orderedDescending
        case (_, nil): return isLower ? .orderedDescending : .orderedAscending
        case (let left?, let right?):
            let order = compare(left, right, type: type)
            if order != .orderedSame || lhsInclusive == rhsInclusive { return order }
            // At the same value, [ starts before ( and ) ends before ].
            return isLower ? (lhsInclusive ? .orderedAscending : .orderedDescending) : (lhsInclusive ? .orderedDescending : .orderedAscending)
        }
    }

    private static func compareMultiranges(_ lhs: String, _ rhs: String, subtype: UInt32) -> ComparisonResult {
        guard let left = PGArrayText.multirange(lhs), let right = PGArrayText.multirange(rhs), let type = PGType.builtin(subtype) else {
            return codePoints(lhs, rhs)
        }
        for (leftRange, rightRange) in zip(left, right) {
            let order = compareRanges(leftRange, rightRange, type: type)
            if order != .orderedSame { return order }
        }
        return ordered(left.count, right.count)
    }
}

extension PGTypeOID {
    static let pgLSN: UInt32 = 3220
}
