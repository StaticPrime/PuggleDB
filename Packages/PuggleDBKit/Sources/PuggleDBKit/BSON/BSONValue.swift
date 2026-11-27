/// One BSON value, of any type the BSON spec defines, deprecated types included.
///
/// PuggleDB's own `Sendable` value type: the client, the app, saved queries and the codecs all
/// use it, so a value crosses between them unchanged.
///
/// Equality is exact rather than numeric or Unicode-equivalent: doubles compare by bit
/// pattern (so `NaN == NaN` and `-0.0 != 0.0`), strings compare by UTF-8 bytes, and
/// `.int32(1) != .int64(1)`. That's what "the value survived a round trip" means.
public enum BSONValue: Sendable {
    case double(Double)
    case string(String)
    case document(BSONDocument)
    case array([BSONValue])
    case binary(BSONBinary)
    /// Deprecated BSON type.
    case undefined
    case objectId(ObjectId)
    case bool(Bool)
    case date(BSONDate)
    case null
    case regex(BSONRegex)
    /// Deprecated BSON type.
    case dbPointer(namespace: String, id: ObjectId)
    case javascript(String)
    /// Deprecated BSON type.
    case symbol(String)
    /// Deprecated BSON type.
    case javascriptWithScope(code: String, scope: BSONDocument)
    case int32(Int32)
    case timestamp(BSONTimestamp)
    case int64(Int64)
    case decimal128(Decimal128)
    case minKey
    case maxKey

    public var type: BSONType {
        switch self {
        case .double: .double
        case .string: .string
        case .document: .document
        case .array: .array
        case .binary: .binary
        case .undefined: .undefined
        case .objectId: .objectId
        case .bool: .bool
        case .date: .date
        case .null: .null
        case .regex: .regex
        case .dbPointer: .dbPointer
        case .javascript: .javascript
        case .symbol: .symbol
        case .javascriptWithScope: .javascriptWithScope
        case .int32: .int32
        case .timestamp: .timestamp
        case .int64: .int64
        case .decimal128: .decimal128
        case .minKey: .minKey
        case .maxKey: .maxKey
        }
    }
}

extension BSONValue: Hashable {
    public static func == (lhs: BSONValue, rhs: BSONValue) -> Bool {
        switch (lhs, rhs) {
        case let (.double(left), .double(right)): left.bitPattern == right.bitPattern
        case let (.string(left), .string(right)): left.utf8.elementsEqual(right.utf8)
        case let (.document(left), .document(right)): left == right
        case let (.array(left), .array(right)): left == right
        case let (.binary(left), .binary(right)): left == right
        case let (.objectId(left), .objectId(right)): left == right
        case let (.bool(left), .bool(right)): left == right
        case let (.date(left), .date(right)): left == right
        case let (.regex(left), .regex(right)):
            left.pattern.utf8.elementsEqual(right.pattern.utf8) && left.options == right.options
        case let (.dbPointer(leftNamespace, leftId), .dbPointer(rightNamespace, rightId)):
            leftNamespace.utf8.elementsEqual(rightNamespace.utf8) && leftId == rightId
        case let (.javascript(left), .javascript(right)): left.utf8.elementsEqual(right.utf8)
        case let (.symbol(left), .symbol(right)): left.utf8.elementsEqual(right.utf8)
        case let (.javascriptWithScope(leftCode, leftScope), .javascriptWithScope(rightCode, rightScope)):
            leftCode.utf8.elementsEqual(rightCode.utf8) && leftScope == rightScope
        case let (.int32(left), .int32(right)): left == right
        case let (.timestamp(left), .timestamp(right)): left == right
        case let (.int64(left), .int64(right)): left == right
        case let (.decimal128(left), .decimal128(right)): left == right
        case (.undefined, .undefined), (.null, .null), (.minKey, .minKey), (.maxKey, .maxKey): true
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(type)
        switch self {
        case .double(let value): hasher.combine(value.bitPattern)
        case .string(let value), .javascript(let value), .symbol(let value): hasher.combine(value)
        case .document(let value): hasher.combine(value)
        case .array(let value): hasher.combine(value)
        case .binary(let value): hasher.combine(value)
        case .objectId(let value): hasher.combine(value)
        case .bool(let value): hasher.combine(value)
        case .date(let value): hasher.combine(value)
        case .regex(let value): hasher.combine(value)
        case .dbPointer(let namespace, let id):
            hasher.combine(namespace)
            hasher.combine(id)
        case .javascriptWithScope(let code, let scope):
            hasher.combine(code)
            hasher.combine(scope)
        case .int32(let value): hasher.combine(value)
        case .timestamp(let value): hasher.combine(value)
        case .int64(let value): hasher.combine(value)
        case .decimal128(let value): hasher.combine(value)
        case .undefined, .null, .minKey, .maxKey: break
        }
    }
}
