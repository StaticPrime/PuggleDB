import Foundation

// MARK: Value classes

/// How a type’s values are laid out on the wire (TYPE_VARBYTE), which decides how a value’s length is read and written.
enum TDSValueClass: Hashable, Sendable {
    /// Exactly this many bytes, without a length: the NOT NULL integer, float, money and datetime types.
    case fixed(Int)
    /// A one-byte length, 0 for NULL.
    case byteLength
    /// A two-byte length, 0xFFFF for NULL.
    case ushortLength
    /// Partially length-prefixed chunks: `(max)` types, xml, json and CLR types.
    case plp
    /// text, ntext and image: a text pointer and timestamp, then a four-byte length.
    case textPointer
    /// sql_variant: a four-byte length, 0 for NULL, then the value with its own type.
    case variant
}

extension TDSTypeInfo {
    /// How this type’s values are laid out.
    var valueClass: TDSValueClass {
        if let fixed = type.fixedLength { return .fixed(fixed) }
        switch type {
        case .bigVarBinary, .bigVarChar, .nVarChar, .bigBinary, .bigChar, .nChar:
            return isPLP || length == Self.maxLength ? .plp : .ushortLength
        case .vector: return .ushortLength
        case .xml, .udt, .json: return .plp
        case .text, .nText, .image: return .textPointer
        case .sqlVariant: return .variant
        default: return .byteLength
        }
    }
}
