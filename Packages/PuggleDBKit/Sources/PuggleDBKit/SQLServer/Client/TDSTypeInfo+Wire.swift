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

    /// The type with what a parameter or bulk load needs: the `…N` form of a NOT NULL type, the current form of a type
    /// only old clients use, and `(max)` types marked as PLP.
    var forSending: TDSTypeInfo {
        var info = self
        switch type {
        case .int1: info = TDSTypeInfo(type: .intN, length: 1)
        case .int2: info = TDSTypeInfo(type: .intN, length: 2)
        case .int4: info = TDSTypeInfo(type: .intN, length: 4)
        case .int8: info = TDSTypeInfo(type: .intN, length: 8)
        case .bit: info = TDSTypeInfo(type: .bitN, length: 1)
        case .float4: info = TDSTypeInfo(type: .floatN, length: 4)
        case .float8: info = TDSTypeInfo(type: .floatN, length: 8)
        case .money4: info = TDSTypeInfo(type: .moneyN, length: 4)
        case .money: info = TDSTypeInfo(type: .moneyN, length: 8)
        case .datetime4: info = TDSTypeInfo(type: .datetimeN, length: 4)
        case .datetime: info = TDSTypeInfo(type: .datetimeN, length: 8)
        case .decimal: info.type = .decimalN
        case .numeric: info.type = .numericN
        case .char: info.type = .bigChar
        case .varChar: info.type = .bigVarChar
        case .binary: info.type = .bigBinary
        case .varBinary: info.type = .bigVarBinary
        default: break
        }
        if [.decimalN, .numericN].contains(info.type) {
            info.length = TDSTypeNames.decimalLength(precision: info.precision ?? 38)
        }
        if [.bigVarChar, .nVarChar, .bigVarBinary].contains(info.type), info.length == Self.maxLength { info.isPLP = true }
        info.userType = 0
        return info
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
            uint8(UInt8(clamping: info.length ?? TDSTypeNames.decimalLength(precision: precision)))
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

// MARK: Native IDs

extension TDSTypeInfo {
    /// The type as `RelationalColumnType.nativeID` carries it, so a value sent back (an edited cell) goes as exactly
    /// the type it came as: `tds:t=E7;l=80;c=0904D00034`, with the type byte in hex, then whichever of length,
    /// precision, scale, collation, user type, PLP and a CLR type’s or typed XML’s names the type has.
    var nativeID: String {
        var parts = ["t=" + String(format: "%02X", type.rawValue)]
        if let length { parts.append("l=\(length)") }
        if let precision { parts.append("p=\(precision)") }
        if let scale { parts.append("s=\(scale)") }
        if let collation { parts.append("c=" + collation.bytes.map { String(format: "%02X", $0) }.joined()) }
        if userType != 0 { parts.append("u=\(userType)") }
        if isPLP { parts.append("plp=1") }
        if let udt {
            parts += ["ud=" + Self.escape(udt.database), "us=" + Self.escape(udt.schema), "un=" + Self.escape(udt.typeName),
                      "ua=" + Self.escape(udt.assemblyQualifiedName)]
        }
        if let xmlSchema {
            parts += ["xd=" + Self.escape(xmlSchema.database), "xs=" + Self.escape(xmlSchema.owningSchema), "xc=" + Self.escape(xmlSchema.collection)]
        }
        return "tds:" + parts.joined(separator: ";")
    }

    /// The type a `nativeID` describes, or nil for text that isn’t one (another kind’s, or empty).
    init?(nativeID: String) {
        guard nativeID.hasPrefix("tds:") else { return nil }
        var fields: [String: String] = [:]
        for part in nativeID.dropFirst(4).split(separator: ";") {
            guard let equals = part.firstIndex(of: "=") else { return nil }
            fields[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        guard let typeText = fields["t"], let raw = UInt8(typeText, radix: 16), let type = TDSTypeID(rawValue: raw) else { return nil }
        var collation: SQLServerCollation?
        if let hex = fields["c"] {
            let bytes = stride(from: 0, to: hex.count - 1, by: 2).compactMap { offset -> UInt8? in
                let start = hex.index(hex.startIndex, offsetBy: offset)
                return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)
            }
            collation = SQLServerCollation(bytes: bytes)
        }
        var udt: UDT?
        if let name = fields["un"] {
            udt = UDT(database: Self.unescape(fields["ud"]), schema: Self.unescape(fields["us"]), typeName: Self.unescape(name),
                      assemblyQualifiedName: Self.unescape(fields["ua"]))
        }
        var xmlSchema: XMLSchema?
        if let collection = fields["xc"] {
            xmlSchema = XMLSchema(database: Self.unescape(fields["xd"]), owningSchema: Self.unescape(fields["xs"]), collection: Self.unescape(collection))
        }
        self.init(type: type, length: fields["l"].flatMap { Int($0) }, precision: fields["p"].flatMap { Int($0) }, scale: fields["s"].flatMap { Int($0) },
                  collation: collation, udt: udt, xmlSchema: xmlSchema, isPLP: fields["plp"] == "1", userType: fields["u"].flatMap { UInt32($0) } ?? 0)
    }

    private static let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    private static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static func unescape(_ text: String?) -> String {
        text.flatMap { $0.removingPercentEncoding } ?? ""
    }
}

// MARK: Type names

/// T-SQL’s type names, to and from TDS types: what a parameter is declared as, what a procedure’s parameter or a bulk
/// load’s column says it is.
enum TDSTypeNames {
    /// The bytes a decimal of `precision` digits takes on the wire, with its sign byte.
    static func decimalLength(precision: Int) -> Int {
        switch precision {
        case ...9: 5
        case 10...19: 9
        case 20...28: 13
        default: 17
        }
    }

    /// The bytes a time, datetime2 or datetimeoffset of `scale` fractional digits takes, without its date or offset.
    static func timeLength(scale: Int) -> Int {
        switch scale {
        case ...2: 3
        case 3...4: 4
        default: 5
        }
    }

    /// The type a T-SQL name stands for ("nvarchar(40)", "decimal(10, 2)", "datetime2", "varbinary(max)", "sysname"),
    /// with `collation` for character types; nil for a name that isn’t a type TDS can send.
    static func typeInfo(forName name: String, collation: SQLServerCollation?) -> TDSTypeInfo? {
        var text = name.trimmingCharacters(in: .whitespaces).lowercased()
        // A bracketed or schema-qualified name: [sys].[nvarchar], sys.geography.
        text = text.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        var arguments: [String] = []
        if let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close {
            arguments = text[text.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        if let dot = text.lastIndex(of: ".") { text = String(text[text.index(after: dot)...]) }
        let first = arguments.first
        let isMax = first == "max"
        let number = first.flatMap { Int($0) }
        let collation = collation ?? SQLServerCollation(lcid: 0x0409, flags: 0x0D, version: 0, sortID: 52)
        switch text {
        case "bit": return TDSTypeInfo(type: .bitN, length: 1)
        case "tinyint": return TDSTypeInfo(type: .intN, length: 1)
        case "smallint": return TDSTypeInfo(type: .intN, length: 2)
        case "int", "integer": return TDSTypeInfo(type: .intN, length: 4)
        case "bigint": return TDSTypeInfo(type: .intN, length: 8)
        case "real": return TDSTypeInfo(type: .floatN, length: 4)
        case "float", "double precision":
            return TDSTypeInfo(type: .floatN, length: (number ?? 53) <= 24 ? 4 : 8)
        case "smallmoney": return TDSTypeInfo(type: .moneyN, length: 4)
        case "money": return TDSTypeInfo(type: .moneyN, length: 8)
        case "decimal", "dec", "numeric":
            let precision = min(max(number ?? 18, 1), 38)
            let scale = min(max(arguments.count > 1 ? Int(arguments[1]) ?? 0 : 0, 0), precision)
            return TDSTypeInfo(type: text == "numeric" ? .numericN : .decimalN, length: decimalLength(precision: precision), precision: precision, scale: scale)
        case "smalldatetime": return TDSTypeInfo(type: .datetimeN, length: 4)
        case "datetime": return TDSTypeInfo(type: .datetimeN, length: 8)
        case "date": return TDSTypeInfo(type: .dateN, length: 3)
        case "time": return TDSTypeInfo(type: .timeN, scale: min(max(number ?? 7, 0), 7))
        case "datetime2": return TDSTypeInfo(type: .datetime2N, scale: min(max(number ?? 7, 0), 7))
        case "datetimeoffset": return TDSTypeInfo(type: .datetimeOffsetN, scale: min(max(number ?? 7, 0), 7))
        case "uniqueidentifier": return TDSTypeInfo(type: .guid, length: 16)
        case "char", "character":
            return TDSTypeInfo(type: .bigChar, length: min(max(number ?? 1, 1), 8_000), collation: collation)
        case "varchar", "character varying", "char varying":
            return isMax ? TDSTypeInfo(type: .bigVarChar, length: TDSTypeInfo.maxLength, collation: collation, isPLP: true)
                : TDSTypeInfo(type: .bigVarChar, length: min(max(number ?? 1, 1), 8_000), collation: collation)
        case "nchar", "national char", "national character":
            return TDSTypeInfo(type: .nChar, length: min(max(number ?? 1, 1), 4_000) * 2, collation: collation)
        case "nvarchar", "national char varying", "national character varying":
            return isMax ? TDSTypeInfo(type: .nVarChar, length: TDSTypeInfo.maxLength, collation: collation, isPLP: true)
                : TDSTypeInfo(type: .nVarChar, length: min(max(number ?? 1, 1), 4_000) * 2, collation: collation)
        case "sysname": return TDSTypeInfo(type: .nVarChar, length: 256, collation: collation)
        case "binary": return TDSTypeInfo(type: .bigBinary, length: min(max(number ?? 1, 1), 8_000))
        case "varbinary", "binary varying":
            return isMax ? TDSTypeInfo(type: .bigVarBinary, length: TDSTypeInfo.maxLength, isPLP: true)
                : TDSTypeInfo(type: .bigVarBinary, length: min(max(number ?? 1, 1), 8_000))
        case "rowversion", "timestamp": return TDSTypeInfo(type: .bigBinary, length: 8, userType: TDSTypeInfo.rowVersionUserType)
        case "text": return TDSTypeInfo(type: .text, length: 0x7FFF_FFFF, collation: collation)
        case "ntext": return TDSTypeInfo(type: .nText, length: 0x7FFF_FFFF, collation: collation)
        case "image": return TDSTypeInfo(type: .image, length: 0x7FFF_FFFF)
        case "xml": return TDSTypeInfo(type: .xml, isPLP: true)
        case "json": return TDSTypeInfo(type: .json, isPLP: true)
        case "sql_variant": return TDSTypeInfo(type: .sqlVariant, length: 8_009)
        case "vector":
            let dimensions = min(max(number ?? 1, 1), 3_996)
            let isHalf = arguments.count > 1 && arguments[1] == "float16"
            return TDSTypeInfo(type: .vector, length: 8 + dimensions * (isHalf ? 2 : 4), scale: isHalf ? 1 : 0)
        case "geography", "geometry", "hierarchyid":
            return TDSTypeInfo(type: .udt, length: TDSTypeInfo.maxLength, udt: TDSTypeInfo.UDT(database: "", schema: "sys", typeName: text), isPLP: true)
        default: return nil
        }
    }

    /// The type as T-SQL declares it: "nvarchar(4000)", "decimal(38,4)", "varbinary(max)", "datetime2(7)".
    static func declaration(for info: TDSTypeInfo) -> String {
        func size(_ bytes: Int?, divisor: Int = 1) -> String {
            guard let bytes, bytes != TDSTypeInfo.maxLength, !info.isPLP else { return "max" }
            return String(max(bytes / divisor, 1))
        }
        switch info.type {
        case .null: return "nvarchar(1)"
        case .int1: return "tinyint"
        case .int2: return "smallint"
        case .int4: return "int"
        case .int8: return "bigint"
        case .intN:
            switch info.length {
            case 1: return "tinyint"
            case 2: return "smallint"
            case 4: return "int"
            default: return "bigint"
            }
        case .bit, .bitN: return "bit"
        case .float4: return "real"
        case .float8: return "float"
        case .floatN: return info.length == 4 ? "real" : "float"
        case .money4: return "smallmoney"
        case .money: return "money"
        case .moneyN: return info.length == 4 ? "smallmoney" : "money"
        case .datetime4: return "smalldatetime"
        case .datetime: return "datetime"
        case .datetimeN: return info.length == 4 ? "smalldatetime" : "datetime"
        case .decimalN, .decimal: return "decimal(\(info.precision ?? 38),\(info.scale ?? 0))"
        case .numericN, .numeric: return "numeric(\(info.precision ?? 38),\(info.scale ?? 0))"
        case .guid: return "uniqueidentifier"
        case .dateN: return "date"
        case .timeN: return "time(\(info.scale ?? 7))"
        case .datetime2N: return "datetime2(\(info.scale ?? 7))"
        case .datetimeOffsetN: return "datetimeoffset(\(info.scale ?? 7))"
        case .char, .bigChar: return "char(\(size(info.length)))"
        case .varChar, .bigVarChar: return "varchar(\(size(info.length)))"
        case .nChar: return "nchar(\(size(info.length, divisor: 2)))"
        case .nVarChar: return "nvarchar(\(size(info.length, divisor: 2)))"
        case .binary, .bigBinary: return info.isRowVersion ? "rowversion" : "binary(\(size(info.length)))"
        case .varBinary, .bigVarBinary: return "varbinary(\(size(info.length)))"
        case .text: return "text"
        case .nText: return "ntext"
        case .image: return "image"
        case .sqlVariant: return "sql_variant"
        case .xml: return "xml"
        case .json: return "json"
        case .udt: return info.udt?.typeName.isEmpty == false ? info.udt?.typeName ?? "varbinary(max)" : "varbinary(max)"
        case .vector:
            let isHalf = info.scale == 1
            let dimensions = max(((info.length ?? 8) - 8) / (isHalf ? 2 : 4), 1)
            return isHalf ? "vector(\(dimensions), float16)" : "vector(\(dimensions))"
        case .tvp: return "table"
        }
    }
}
