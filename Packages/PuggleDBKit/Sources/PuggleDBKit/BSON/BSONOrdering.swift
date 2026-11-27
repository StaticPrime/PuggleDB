import Foundation

/// MongoDB's comparison and sort order for BSON values, which queries, sorts, indexes and the results table share.
///
/// Values of different types compare by type first, in this order:
///
///     MinKey < Undefined < Null < numbers < Symbol, String < Object < Array < BinData < ObjectId < Boolean
///            < Date < Timestamp < Regular Expression < DBPointer < JavaScript < JavaScript with scope < MaxKey
///
/// Undefined, a deprecated type, sorts with null, immediately before it, as MongoDB orders them. Numbers of every type
/// (Int32, Int64, Double, Decimal128) form one group and compare by numeric value: `1`, `NumberLong(1)`, `1.0` and
/// `NumberDecimal("1")` are equivalent. NaN sorts below every other number and is equivalent only to NaN. Decimal128
/// values compare exactly with integers when they hold a whole number, otherwise through their nearest Double.
///
/// Within a type: strings and symbols compare by their UTF-8 bytes (no collation); objects compare field by field,
/// each by its value's type, then its name, then its value, a shorter object sorting first when one is a prefix of
/// the other; arrays compare element by element the same way; BinData compares by length, then subtype, then bytes;
/// regular expressions by pattern, then options.
///
/// This is the order of whole values. A sort on a field that holds an array uses the array's smallest element
/// (ascending) or largest (descending), and an empty array sorts below null: that's the sample server's sort, which is
/// built on this comparison.
extension BSONValue {
    /// Where the value's type falls in MongoDB's order. Values whose ranks differ compare by rank alone; numbers share
    /// one rank, and so do strings and symbols.
    public var canonicalTypeRank: Int {
        switch self {
        case .minKey: -1
        case .undefined: 0
        case .null: 5
        case .int32, .int64, .double, .decimal128: 10
        case .string, .symbol: 15
        case .document: 20
        case .array: 25
        case .binary: 30
        case .objectId: 35
        case .bool: 40
        case .date: 45
        case .timestamp: 47
        case .regex: 50
        case .dbPointer: 55
        case .javascript: 60
        case .javascriptWithScope: 65
        case .maxKey: 127
        }
    }

    /// Compares two values in MongoDB's order (see the extension's overview).
    public static func compare(_ lhs: BSONValue, _ rhs: BSONValue) -> ComparisonResult {
        let leftRank = lhs.canonicalTypeRank
        let rightRank = rhs.canonicalTypeRank
        if leftRank != rightRank { return leftRank < rightRank ? .orderedAscending : .orderedDescending }
        return compareWithinRank(lhs, rhs)
    }

    /// Compares this value with another in MongoDB's order.
    public func compare(to other: BSONValue) -> ComparisonResult {
        Self.compare(self, other)
    }

    /// Whether two values are equal as MongoDB's queries compare them: numbers by value whatever their type (`$eq: 1`
    /// matches `1.0` and `NumberLong(1)`), strings by bytes, objects field by field in order, arrays element by element.
    /// Unlike `==`, which is exact about types and bit patterns.
    public func isEquivalent(to other: BSONValue) -> Bool {
        Self.compare(self, other) == .orderedSame
    }

    /// Whether the value is a number of any type (Int32, Int64, Double or Decimal128).
    public var isNumber: Bool {
        switch self {
        case .int32, .int64, .double, .decimal128: true
        default: false
        }
    }

    // MARK: Within a rank

    private static func compareWithinRank(_ lhs: BSONValue, _ rhs: BSONValue) -> ComparisonResult {
        switch (lhs, rhs) {
        case (.minKey, .minKey), (.maxKey, .maxKey), (.null, .null), (.undefined, .undefined):
            return .orderedSame
        case let (.string(left), .string(right)), let (.string(left), .symbol(right)),
             let (.symbol(left), .string(right)), let (.symbol(left), .symbol(right)),
             let (.javascript(left), .javascript(right)):
            return compareUTF8(left, right)
        case let (.document(left), .document(right)):
            return BSONDocument.compare(left, right)
        case let (.array(left), .array(right)):
            return compareArrays(left, right)
        case let (.binary(left), .binary(right)):
            if left.data.count != right.data.count { return ordered(left.data.count, right.data.count) }
            if left.subtype != right.subtype { return ordered(left.subtype, right.subtype) }
            return compareBytes(left.data, right.data)
        case let (.objectId(left), .objectId(right)):
            return left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        case let (.bool(left), .bool(right)):
            return left == right ? .orderedSame : (!left ? .orderedAscending : .orderedDescending)
        case let (.date(left), .date(right)):
            return ordered(left.millisecondsSinceEpoch, right.millisecondsSinceEpoch)
        case let (.timestamp(left), .timestamp(right)):
            return ordered(left.rawValue, right.rawValue)
        case let (.regex(left), .regex(right)):
            let pattern = compareUTF8(left.pattern, right.pattern)
            return pattern != .orderedSame ? pattern : compareUTF8(left.options, right.options)
        case let (.dbPointer(leftNamespace, leftId), .dbPointer(rightNamespace, rightId)):
            let leftLength = leftNamespace.utf8.count
            let rightLength = rightNamespace.utf8.count
            if leftLength != rightLength { return ordered(leftLength, rightLength) }
            let namespace = compareUTF8(leftNamespace, rightNamespace)
            if namespace != .orderedSame { return namespace }
            return leftId == rightId ? .orderedSame : (leftId < rightId ? .orderedAscending : .orderedDescending)
        case let (.javascriptWithScope(leftCode, leftScope), .javascriptWithScope(rightCode, rightScope)):
            let code = compareUTF8(leftCode, rightCode)
            return code != .orderedSame ? code : BSONDocument.compare(leftScope, rightScope)
        default:
            if let left = NumericValue(lhs), let right = NumericValue(rhs) { return NumericValue.compare(left, right) }
            // Unreachable for values of the same rank; ordering by type keeps the comparison total regardless.
            return ordered(lhs.type.rawValue, rhs.type.rawValue)
        }
    }

    private static func compareArrays(_ lhs: [BSONValue], _ rhs: [BSONValue]) -> ComparisonResult {
        for (left, right) in zip(lhs, rhs) {
            let result = compare(left, right)
            if result != .orderedSame { return result }
        }
        return ordered(lhs.count, rhs.count)
    }

    static func compareUTF8(_ lhs: String, _ rhs: String) -> ComparisonResult {
        compareBytes(lhs.utf8, rhs.utf8)
    }

    private static func compareBytes(_ lhs: some Sequence<UInt8>, _ rhs: some Sequence<UInt8>) -> ComparisonResult {
        var left = lhs.makeIterator()
        var right = rhs.makeIterator()
        while true {
            switch (left.next(), right.next()) {
            case (nil, nil): return .orderedSame
            case (nil, _): return .orderedAscending
            case (_, nil): return .orderedDescending
            case let (leftByte?, rightByte?):
                if leftByte != rightByte { return leftByte < rightByte ? .orderedAscending : .orderedDescending }
            }
        }
    }

    private static func ordered<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
    }

    // MARK: Hashing that agrees with equivalence

    /// Feeds the hasher so that equivalent values (`isEquivalent(to:)`) hash alike: numbers by value, strings and
    /// symbols alike. For grouping and de-duplicating values as MongoDB does.
    func hashEquivalent(into hasher: inout Hasher) {
        hasher.combine(canonicalTypeRank)
        switch self {
        case .int32, .int64, .double, .decimal128:
            switch NumericValue(self) {
            case .integer(let integer)?: hasher.combine(Double(integer))
            case .double(let double)?:
                if double.isNaN { hasher.combine(UInt64.max) } else { hasher.combine(double == 0 ? 0 : double) }
            case nil: break
            }
        case .string(let string), .symbol(let string), .javascript(let string):
            hasher.combine(string)
        case .document(let document):
            hasher.combine(document.count)
            for element in document {
                hasher.combine(element.key)
                element.value.hashEquivalent(into: &hasher)
            }
        case .array(let elements):
            hasher.combine(elements.count)
            for element in elements { element.hashEquivalent(into: &hasher) }
        case .binary(let binary): hasher.combine(binary)
        case .objectId(let id): hasher.combine(id)
        case .bool(let bool): hasher.combine(bool)
        case .date(let date): hasher.combine(date)
        case .timestamp(let timestamp): hasher.combine(timestamp)
        case .regex(let regex): hasher.combine(regex)
        case .dbPointer(let namespace, let id):
            hasher.combine(namespace)
            hasher.combine(id)
        case .javascriptWithScope(let code, let scope):
            hasher.combine(code)
            BSONValue.document(scope).hashEquivalent(into: &hasher)
        case .minKey, .maxKey, .null, .undefined:
            break
        }
    }
}

extension BSONDocument {
    /// Compares two documents in MongoDB's order: field by field, each by its value's type, then its name, then its
    /// value; when one document is a prefix of the other, the shorter sorts first.
    public static func compare(_ lhs: BSONDocument, _ rhs: BSONDocument) -> ComparisonResult {
        for (left, right) in zip(lhs.elements, rhs.elements) {
            let leftRank = left.value.canonicalTypeRank
            let rightRank = right.value.canonicalTypeRank
            if leftRank != rightRank { return leftRank < rightRank ? .orderedAscending : .orderedDescending }
            let name = BSONValue.compareUTF8(left.key, right.key)
            if name != .orderedSame { return name }
            let value = BSONValue.compare(left.value, right.value)
            if value != .orderedSame { return value }
        }
        return lhs.count == rhs.count ? .orderedSame : (lhs.count < rhs.count ? .orderedAscending : .orderedDescending)
    }
}

/// A number reduced to what comparisons need: an exact integer, or a Double.
enum NumericValue {
    case integer(Int64)
    case double(Double)

    init?(_ value: BSONValue) {
        switch value {
        case .int32(let int): self = .integer(Int64(int))
        case .int64(let int): self = .integer(int)
        case .double(let double): self = .double(double)
        case .decimal128(let decimal): self = Self.decimal(decimal)
        default: return nil
        }
    }

    /// A Decimal128 as an exact integer when it's a whole number in Int64's range written without an exponent,
    /// otherwise as the nearest Double.
    private static func decimal(_ decimal: Decimal128) -> NumericValue {
        let text = decimal.description
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        if !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }), let integer = Int64(text) {
            return .integer(integer)
        }
        return .double(Double(text) ?? .nan)
    }

    /// The value as a Double (integers beyond 2^53 round).
    var doubleValue: Double {
        switch self {
        case .integer(let integer): Double(integer)
        case .double(let double): double
        }
    }

    static func compare(_ lhs: NumericValue, _ rhs: NumericValue) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (.integer(left), .integer(right)):
            return left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        case let (.integer(left), .double(right)):
            return compareInteger(left, toDouble: right)
        case let (.double(left), .integer(right)):
            switch compareInteger(right, toDouble: left) {
            case .orderedAscending: return .orderedDescending
            case .orderedDescending: return .orderedAscending
            case .orderedSame: return .orderedSame
            }
        case let (.double(left), .double(right)):
            if left.isNaN || right.isNaN {
                if left.isNaN && right.isNaN { return .orderedSame }
                return left.isNaN ? .orderedAscending : .orderedDescending
            }
            return left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        }
    }

    /// Exact, unlike converting the integer to a Double, which rounds past 2^53.
    private static func compareInteger(_ integer: Int64, toDouble double: Double) -> ComparisonResult {
        if double.isNaN { return .orderedDescending }
        // 2^63 is exactly representable; every Double at or above it exceeds every Int64.
        if double >= 9_223_372_036_854_775_808.0 { return .orderedAscending }
        if double < -9_223_372_036_854_775_808.0 { return .orderedDescending }
        let truncated = double.rounded(.towardZero)
        let whole = Int64(truncated)
        if integer != whole { return integer < whole ? .orderedAscending : .orderedDescending }
        let fraction = double - truncated
        if fraction > 0 { return .orderedAscending }
        if fraction < 0 { return .orderedDescending }
        return .orderedSame
    }
}
