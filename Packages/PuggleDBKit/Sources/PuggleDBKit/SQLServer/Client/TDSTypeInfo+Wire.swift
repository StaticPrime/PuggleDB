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

// MARK: Writing TYPE_INFO

/// Where a TYPE_INFO is written: column metadata (a result, a bulk load) carries a CLR type’s size and assembly name,
/// a parameter only its names.
enum TDSTypeInfoForm: Sendable {
    case metadata
    case parameter
}

extension TDSWriter {
    /// Writes `info` as TYPE_INFO: the type byte and what follows it for that type.
    mutating func typeInfo(_ info: TDSTypeInfo, form: TDSTypeInfoForm) {
        uint8(info.type.rawValue)
        switch info.type {
        case .null, .int1, .bit, .int2, .int4, .datetime4, .float4, .money, .datetime, .float8, .money4, .int8, .dateN, .json:
            break
        case .guid, .intN, .bitN, .floatN, .moneyN, .datetimeN, .binary, .varBinary:
            uint8(UInt8(clamping: info.length ?? info.type.defaultByteLength))
        case .decimalN, .numericN, .decimal, .numeric:
            let precision = info.precision ?? 38
            uint8(UInt8(clamping: info.length ?? TDSNumbers.decimalLength(precision: precision)))
            uint8(UInt8(clamping: precision))
            uint8(UInt8(clamping: info.scale ?? 0))
        case .timeN, .datetime2N, .datetimeOffsetN:
            uint8(UInt8(clamping: info.scale ?? 7))
        case .char, .varChar:
            uint8(UInt8(clamping: info.length ?? 255))
            raw(info.collation?.bytes ?? [0, 0, 0, 0, 0])
        case .bigVarChar, .bigChar, .nVarChar, .nChar:
            uint16(UInt16(clamping: info.length ?? TDSTypeInfo.maxLength))
            raw(info.collation?.bytes ?? [0, 0, 0, 0, 0])
        case .bigVarBinary, .bigBinary:
            uint16(UInt16(clamping: info.length ?? TDSTypeInfo.maxLength))
        case .text, .nText:
            uint32(UInt32(clamping: info.length ?? 0x7FFF_FFFF))
            raw(info.collation?.bytes ?? [0, 0, 0, 0, 0])
        case .image:
            uint32(UInt32(clamping: info.length ?? 0x7FFF_FFFF))
        case .sqlVariant:
            uint32(UInt32(clamping: info.length ?? 8_009))
        case .xml:
            if let schema = info.xmlSchema, form == .metadata {
                uint8(1)
                bVarchar(schema.database)
                bVarchar(schema.owningSchema)
                usVarchar(schema.collection)
            } else {
                uint8(0)
            }
        case .udt:
            let udt = info.udt ?? TDSTypeInfo.UDT(typeName: "")
            if form == .metadata { uint16(UInt16(clamping: info.length ?? TDSTypeInfo.maxLength)) }
            bVarchar(udt.database)
            bVarchar(udt.schema)
            bVarchar(udt.typeName)
            if form == .metadata { usVarchar(udt.assemblyQualifiedName) }
        case .vector:
            uint16(UInt16(clamping: info.length ?? 8_000))
            uint8(UInt8(clamping: info.scale ?? 0))
        case .tvp:
            break
        }
    }

    /// Writes one value (TYPE_VARBYTE) of `info`’s type: `bytes` as `SQLServerValueCodec.encode` makes them (the bare
    /// value, without a length), or the type’s NULL for nil. `inBulkLoad` gives text, ntext and image the dummy text
    /// pointer a bulk load’s rows carry.
    mutating func value(_ bytes: [UInt8]?, as info: TDSTypeInfo, inBulkLoad: Bool = false) {
        switch info.valueClass {
        case .fixed:
            if let bytes { raw(bytes) }
        case .byteLength:
            guard let bytes else { return uint8(0) }
            uint8(UInt8(clamping: bytes.count))
            raw(bytes)
        case .ushortLength:
            guard let bytes else { return uint16(0xFFFF) }
            uint16(UInt16(clamping: bytes.count))
            raw(bytes)
        case .plp:
            guard let bytes else { return uint64(UInt64.max) }
            // A bulk load's rows take only the unknown-length form; parameters say the length.
            uint64(inBulkLoad ? 0xFFFF_FFFF_FFFF_FFFE : UInt64(bytes.count))
            var offset = 0
            while offset < bytes.count {
                let chunk = min(bytes.count - offset, 0x0010_0000)
                uint32(UInt32(chunk))
                raw(bytes[offset..<offset + chunk])
                offset += chunk
            }
            uint32(0)
        case .textPointer:
            if inBulkLoad {
                guard let bytes else { return uint8(0) }
                uint8(16)
                raw([UInt8](repeating: 0xFF, count: 24))
                uint32(UInt32(clamping: bytes.count))
                raw(bytes)
            } else {
                guard let bytes else { return uint32(0xFFFF_FFFF) }
                uint32(UInt32(clamping: bytes.count))
                raw(bytes)
            }
        case .variant:
            guard let bytes else { return uint32(0) }
            uint32(UInt32(clamping: bytes.count))
            raw(bytes)
        }
    }
}

extension TDSTypeID {
    /// The length an `…N` type is written with when none is given.
    var defaultByteLength: Int {
        switch self {
        case .guid: 16
        case .bitN: 1
        default: 8
        }
    }
}
