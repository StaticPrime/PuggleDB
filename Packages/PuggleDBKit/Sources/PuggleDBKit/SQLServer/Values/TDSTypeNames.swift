import Foundation

/// Where a value’s bytes are going: an RPC parameter, or a row of SQL Server’s bulk load. A few types travel
/// differently in each (see `TDSTypeInfo.sendable(for:)`).
public enum TDSEncodingTarget: Hashable, Sendable {
    /// A parameter of `sp_executesql` or a procedure call.
    case parameter
    /// A column of a bulk load’s rows.
    case bulkLoad
}

// MARK: Common types

extension TDSTypeInfo {
    /// bit, as a nullable column sends it (BITN of 1).
    public static let bit = TDSTypeInfo(type: .bitN, length: 1)
    /// tinyint (INTN of 1), unsigned.
    public static let tinyint = TDSTypeInfo(type: .intN, length: 1)
    /// smallint (INTN of 2).
    public static let smallint = TDSTypeInfo(type: .intN, length: 2)
    /// int (INTN of 4).
    public static let int = TDSTypeInfo(type: .intN, length: 4)
    /// bigint (INTN of 8).
    public static let bigint = TDSTypeInfo(type: .intN, length: 8)
    /// real, a 4-byte float (FLTN of 4).
    public static let real = TDSTypeInfo(type: .floatN, length: 4)
    /// float, an 8-byte float (FLTN of 8).
    public static let float = TDSTypeInfo(type: .floatN, length: 8)
    /// smallmoney (MONEYN of 4).
    public static let smallmoney = TDSTypeInfo(type: .moneyN, length: 4)
    /// money (MONEYN of 8).
    public static let money = TDSTypeInfo(type: .moneyN, length: 8)
    /// date: days from 0001-01-01.
    public static let date = TDSTypeInfo(type: .dateN, length: 3)
    /// smalldatetime (DATETIMN of 4), to the minute.
    public static let smalldatetime = TDSTypeInfo(type: .datetimeN, length: 4)
    /// datetime (DATETIMN of 8), to 1/300 of a second.
    public static let datetime = TDSTypeInfo(type: .datetimeN, length: 8)
    /// uniqueidentifier.
    public static let uniqueidentifier = TDSTypeInfo(type: .guid, length: 16)
    /// timestamp/rowversion, read-only eight bytes.
    public static let rowversion = TDSTypeInfo(type: .bigBinary, length: 8, userType: TDSTypeInfo.rowVersionUserType)
    /// xml without a schema collection.
    public static let xml = TDSTypeInfo(type: .xml, isPLP: true)
    /// json (SQL Server 2025 and Azure SQL Database).
    public static let json = TDSTypeInfo(type: .json, isPLP: true)
    /// sql_variant.
    public static let sqlVariant = TDSTypeInfo(type: .sqlVariant, length: 8_009)
    /// text (deprecated), in its collation’s code page.
    public static let text = TDSTypeInfo(type: .text, length: 2_147_483_647)
    /// ntext (deprecated).
    public static let ntext = TDSTypeInfo(type: .nText, length: 2_147_483_646)
    /// image (deprecated).
    public static let image = TDSTypeInfo(type: .image, length: 2_147_483_647)
    /// geometry, SQL Server’s planar spatial type.
    public static let geometry = TDSTypeInfo.systemUDT("geometry")
    /// geography, SQL Server’s round-earth spatial type.
    public static let geography = TDSTypeInfo.systemUDT("geography")
    /// hierarchyid, a position in a tree.
    public static let hierarchyid = TDSTypeInfo.systemUDT("hierarchyid")

    /// `decimal(precision, scale)`.
    public static func decimal(_ precision: Int, _ scale: Int) -> TDSTypeInfo {
        TDSTypeInfo(type: .decimalN, length: TDSNumbers.decimalLength(precision: precision), precision: precision, scale: scale)
    }

    /// `numeric(precision, scale)`.
    public static func numeric(_ precision: Int, _ scale: Int) -> TDSTypeInfo {
        TDSTypeInfo(type: .numericN, length: TDSNumbers.decimalLength(precision: precision), precision: precision, scale: scale)
    }

    /// `time(scale)`.
    public static func time(_ scale: Int = 7) -> TDSTypeInfo {
        TDSTypeInfo(type: .timeN, length: TDSTemporal.timeLength(scale: scale), scale: scale)
    }

    /// `datetime2(scale)`.
    public static func datetime2(_ scale: Int = 7) -> TDSTypeInfo {
        TDSTypeInfo(type: .datetime2N, length: TDSTemporal.timeLength(scale: scale) + 3, scale: scale)
    }

    /// `datetimeoffset(scale)`.
    public static func datetimeOffset(_ scale: Int = 7) -> TDSTypeInfo {
        TDSTypeInfo(type: .datetimeOffsetN, length: TDSTemporal.timeLength(scale: scale) + 5, scale: scale)
    }

    /// `char(length)` in a collation.
    public static func char(_ length: Int, collation: SQLServerCollation? = nil) -> TDSTypeInfo {
        TDSTypeInfo(type: .bigChar, length: length, collation: collation)
    }

    /// `varchar(length)`, or `varchar(max)` for nil.
    public static func varchar(_ length: Int?, collation: SQLServerCollation? = nil) -> TDSTypeInfo {
        TDSTypeInfo(type: .bigVarChar, length: length ?? maxLength, collation: collation, isPLP: length == nil)
    }

    /// `nchar(characters)`.
    public static func nchar(_ characters: Int, collation: SQLServerCollation? = nil) -> TDSTypeInfo {
        TDSTypeInfo(type: .nChar, length: characters * 2, collation: collation)
    }

    /// `nvarchar(characters)`, or `nvarchar(max)` for nil.
    public static func nvarchar(_ characters: Int?, collation: SQLServerCollation? = nil) -> TDSTypeInfo {
        TDSTypeInfo(type: .nVarChar, length: characters.map { $0 * 2 } ?? maxLength, collation: collation, isPLP: characters == nil)
    }

    /// `binary(length)`.
    public static func binary(_ length: Int) -> TDSTypeInfo {
        TDSTypeInfo(type: .bigBinary, length: length)
    }

    /// `varbinary(length)`, or `varbinary(max)` for nil.
    public static func varbinary(_ length: Int?) -> TDSTypeInfo {
        TDSTypeInfo(type: .bigVarBinary, length: length ?? maxLength, isPLP: length == nil)
    }

    /// `vector(dimensions)` of float32 elements, or of float16 ones.
    public static func vector(_ dimensions: Int, float16: Bool = false) -> TDSTypeInfo {
        TDSTypeInfo(type: .vector, length: 8 + dimensions * (float16 ? 2 : 4), scale: float16 ? 1 : 0)
    }

    /// One of SQL Server’s own CLR types (`geometry`, `geography`, `hierarchyid`), in schema `sys`.
    static func systemUDT(_ name: String) -> TDSTypeInfo {
        TDSTypeInfo(type: .udt, length: maxLength, udt: UDT(schema: "sys", typeName: name), isPLP: true)
    }
}

// MARK: Names and categories

extension TDSTypeInfo {
    /// The type as T-SQL writes it: `int`, `nvarchar(50)`, `varchar(max)`, `decimal(10,2)`, `datetime2(3)`,
    /// `rowversion`, `geography`, `vector(3)`; a user’s type and a schema collection by their names, in brackets when they
    /// need them (`dbo.Point3D`, `dbo.[Point 3D]`).
    public var sqlTypeName: String {
        switch type {
        case .null: "sql_variant"
        case .int1: "tinyint"
        case .int2: "smallint"
        case .int4: "int"
        case .int8: "bigint"
        case .intN:
            switch length {
            case 1: "tinyint"
            case 2: "smallint"
            case 8: "bigint"
            default: "int"
            }
        case .bit, .bitN: "bit"
        case .float4: "real"
        case .float8: "float"
        case .floatN: length == 4 ? "real" : "float"
        case .money4: "smallmoney"
        case .money: "money"
        case .moneyN: length == 4 ? "smallmoney" : "money"
        case .datetime4: "smalldatetime"
        case .datetime: "datetime"
        case .datetimeN: length == 4 ? "smalldatetime" : "datetime"
        case .decimal, .decimalN: "decimal(\(precision ?? 18),\(scale ?? 0))"
        case .numeric, .numericN: "numeric(\(precision ?? 18),\(scale ?? 0))"
        case .guid: "uniqueidentifier"
        case .dateN: "date"
        case .timeN: "time(\(scale ?? 7))"
        case .datetime2N: "datetime2(\(scale ?? 7))"
        case .datetimeOffsetN: "datetimeoffset(\(scale ?? 7))"
        case .bigChar, .char: "char(\(length ?? 1))"
        case .bigVarChar, .varChar: isMax ? "varchar(max)" : "varchar(\(length ?? 1))"
        case .nChar: "nchar(\((length ?? 2) / 2))"
        case .nVarChar: isMax ? "nvarchar(max)" : "nvarchar(\((length ?? 2) / 2))"
        case .bigBinary, .binary: isRowVersion ? "rowversion" : "binary(\(length ?? 1))"
        case .bigVarBinary, .varBinary: isMax ? "varbinary(max)" : "varbinary(\(length ?? 1))"
        case .text: "text"
        case .nText: "ntext"
        case .image: "image"
        case .xml: xmlSchema.map { "xml(" + Self.qualified($0.owningSchema, $0.collection) + ")" } ?? "xml"
        case .udt: udtName
        case .sqlVariant: "sql_variant"
        case .json: "json"
        case .vector:
            "vector(\(TDSVector.dimensions(length: length ?? 8, elementType: scale ?? 0))\(scale == 1 ? ", float16" : ""))"
        case .tvp: udt.map { Self.qualified($0.schema, $0.typeName) } ?? "table"
        }
    }

    /// A CLR type’s name: SQL Server’s own by itself, a user type with its schema.
    private var udtName: String {
        guard let udt else { return "varbinary(max)" }
        if isSystemUDT { return udt.typeName.lowercased() }
        return Self.qualified(udt.schema, udt.typeName)
    }

    /// A user’s type’s or a schema collection’s name as T-SQL reads it back, each part in brackets when it needs them.
    private static func qualified(_ schema: String, _ name: String) -> String {
        TSQLText.qualifiedName(RelationalObjectRef(database: "", schema: schema, name: name))
    }

    /// One of SQL Server’s own CLR types, `geometry`, `geography` or `hierarchyid`, rather than a user’s type.
    var isSystemUDT: Bool {
        guard type == .udt, let udt else { return false }
        guard ["geometry", "geography", "hierarchyid"].contains(udt.typeName.lowercased()) else { return false }
        return udt.schema.isEmpty || udt.schema.lowercased() == "sys" || udt.assemblyQualifiedName.contains("Microsoft.SqlServer.Types")
    }

    /// The system CLR type’s name in lower case (`geography`); nil for other types.
    var systemUDTName: String? { isSystemUDT ? udt?.typeName.lowercased() : nil }

    /// How its values behave in PuggleDB.
    public var category: RelationalValueCategory {
        switch type {
        case .int1, .int2, .int4, .int8, .intN: .integer
        case .bit, .bitN: .boolean
        case .float4, .float8, .floatN: .floatingPoint
        case .money4, .money, .moneyN: .money
        case .decimal, .numeric, .decimalN, .numericN: .decimal
        case .datetime4, .datetime, .datetimeN, .datetime2N: .timestamp
        case .datetimeOffsetN: .timestampWithTimeZone
        case .dateN: .date
        case .timeN: .time
        case .guid: .uuid
        case .bigChar, .bigVarChar, .nChar, .nVarChar, .char, .varChar, .text, .nText: .text
        case .bigBinary, .bigVarBinary, .binary, .varBinary, .image: .binary
        case .xml: .xml
        case .json: .json
        case .vector: .vector
        case .udt:
            switch systemUDTName {
            case "geometry", "geography": .spatial
            case "hierarchyid": .hierarchy
            default: .binary
            }
        case .sqlVariant, .null, .tvp: .other
        }
    }

    /// The type for shared code: its name, its category, and `nativeID` for SQL Server’s code to read back.
    public var columnType: RelationalColumnType {
        RelationalColumnType(name: sqlTypeName, category: category, nativeID: nativeID)
    }

    // MARK: Reading type names

    /// The type a T-SQL type name means: `int`, `nvarchar(40)`, `varchar(max)`, `decimal(10,2)`, `float(24)`,
    /// `datetime2`, `sysname`, `vector(3, float16)`, `geography`, in any case and with brackets or not. Lengths default
    /// as in a declaration (`varchar` is `varchar(1)`, `decimal` is `decimal(18,0)`, `time` is `time(7)`). Nil for a
    /// name that isn’t one of SQL Server’s types (a user’s type or alias) or has arguments out of range.
    public init?(sqlTypeName name: String, collation: SQLServerCollation? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var text = trimmed
        // The arguments keep their case: an XML schema collection’s name is in them.
        var arguments: [String] = []
        if let open = trimmed.firstIndex(of: "(") {
            guard trimmed.hasSuffix(")") else { return nil }
            arguments = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)].split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            text = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
        }
        text = text.lowercased().replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        if text.hasPrefix("sys.") { text.removeFirst(4) }
        text = text.split(separator: " ").joined(separator: " ")
        let synonyms = [
            "integer": "int", "dec": "decimal", "character": "char", "char varying": "varchar", "character varying": "varchar",
            "national char": "nchar", "national character": "nchar", "national char varying": "nvarchar", "national character varying": "nvarchar",
            "nchar varying": "nvarchar", "double precision": "float", "binary varying": "varbinary", "national text": "ntext", "timestamp": "rowversion",
        ]
        text = synonyms[text] ?? text

        func count(_ index: Int, default value: Int, in range: ClosedRange<Int>) -> Int? {
            guard index < arguments.count else { return value }
            guard let number = Int(arguments[index]), range.contains(number) else { return nil }
            return number
        }
        func length(maximum: Int) -> Int?? {
            guard let first = arguments.first else { return .some(1) }
            if first.lowercased() == "max" { return .some(nil) }
            guard let number = Int(first), (1...maximum).contains(number) else { return nil }
            return .some(number)
        }

        switch text {
        case "bit": self = .bit
        case "tinyint": self = .tinyint
        case "smallint": self = .smallint
        case "int": self = .int
        case "bigint": self = .bigint
        case "real": self = .real
        case "float":
            guard let bits = count(0, default: 53, in: 1...53) else { return nil }
            self = bits <= 24 ? .real : .float
        case "smallmoney": self = .smallmoney
        case "money": self = .money
        case "decimal", "numeric":
            guard let precision = count(0, default: 18, in: 1...38), let scale = count(1, default: 0, in: 0...precision) else { return nil }
            self = text == "decimal" ? .decimal(precision, scale) : .numeric(precision, scale)
        case "date": self = .date
        case "time", "datetime2", "datetimeoffset":
            guard let scale = count(0, default: 7, in: 0...7) else { return nil }
            self = text == "time" ? .time(scale) : text == "datetime2" ? .datetime2(scale) : .datetimeOffset(scale)
        case "smalldatetime": self = .smalldatetime
        case "datetime": self = .datetime
        case "uniqueidentifier": self = .uniqueidentifier
        case "char", "varchar":
            guard let size = length(maximum: 8_000) else { return nil }
            if text == "char" {
                guard let size else { return nil }
                self = .char(size, collation: collation)
            } else {
                self = .varchar(size, collation: collation)
            }
        case "nchar", "nvarchar":
            guard let size = length(maximum: 4_000) else { return nil }
            if text == "nchar" {
                guard let size else { return nil }
                self = .nchar(size, collation: collation)
            } else {
                self = .nvarchar(size, collation: collation)
            }
        case "sysname": self = .nvarchar(128, collation: collation)
        case "binary", "varbinary":
            guard let size = length(maximum: 8_000) else { return nil }
            if text == "binary" {
                guard let size else { return nil }
                self = .binary(size)
            } else {
                self = .varbinary(size)
            }
        case "rowversion": self = .rowversion
        case "text": self = TDSTypeInfo(type: .text, length: 2_147_483_647, collation: collation)
        case "ntext": self = TDSTypeInfo(type: .nText, length: 2_147_483_646, collation: collation)
        case "image": self = .image
        case "xml":
            var info = TDSTypeInfo.xml
            if let collection = arguments.first?.split(separator: " ").last {
                let parts = collection.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "").split(separator: ".").map(String.init)
                info.xmlSchema = XMLSchema(database: "", owningSchema: parts.count > 1 ? parts[parts.count - 2] : "", collection: parts.last ?? "")
            }
            self = info
        case "sql_variant": self = .sqlVariant
        case "json": self = .json
        case "vector":
            guard let first = arguments.first, let dimensions = Int(first) else { return nil }
            let elementType = arguments.count > 1 ? arguments[1].lowercased() : "float32"
            let float16 = elementType == "float16"
            guard ["float16", "float32"].contains(elementType), (1...(float16 ? 3_996 : 1_998)).contains(dimensions) else { return nil }
            self = .vector(dimensions, float16: float16)
        case "geometry": self = .geometry
        case "geography": self = .geography
        case "hierarchyid": self = .hierarchyid
        default: return nil
        }
    }

    /// The type a shared column type stands for: from its `nativeID` when SQL Server’s code made it, else from its
    /// name. Nil when neither tells (a user’s alias type the catalog didn’t resolve).
    public init?(columnType: RelationalColumnType) {
        if let info = TDSTypeInfo(nativeID: columnType.nativeID) {
            self = info
        } else if let info = TDSTypeInfo(sqlTypeName: columnType.name) {
            self = info
        } else {
            return nil
        }
    }

    /// How T-SQL writes a column of a system type from the catalog’s numbers (`sys.types.name`, `max_length` in bytes
    /// with −1 for `max`, `precision`, `scale`): `nvarchar(50)`, `varbinary(max)`, `decimal(10,2)`, `datetime2(3)`.
    public static func sqlTypeName(systemType name: String, maxLength: Int, precision: Int, scale: Int) -> String {
        let base = name.lowercased()
        switch base {
        case "char", "varchar", "binary", "varbinary": return maxLength == -1 ? "\(base)(max)" : "\(base)(\(maxLength))"
        case "nchar", "nvarchar": return maxLength == -1 ? "\(base)(max)" : "\(base)(\(maxLength / 2))"
        case "decimal", "numeric": return "\(base)(\(precision),\(scale))"
        case "time", "datetime2", "datetimeoffset": return "\(base)(\(scale))"
        case "float": return precision == 24 ? "real" : "float"
        case "timestamp": return "rowversion"
        case "vector":
            let float16 = scale == 1
            return "vector(\(TDSVector.dimensions(length: maxLength, elementType: float16 ? 1 : 0))\(float16 ? ", float16" : ""))"
        default: return base
        }
    }

    // MARK: Native IDs

    /// The type as text that keeps everything TDS said about it (`tds:E7;l=100;c=0904D00034`), for
    /// `RelationalColumnType.nativeID`.
    public var nativeID: String {
        var text = "tds:" + Self.hex([type.rawValue])
        if let length { text += ";l=\(length)" }
        if let precision { text += ";p=\(precision)" }
        if let scale { text += ";s=\(scale)" }
        if let collation { text += ";c=" + Self.hex(collation.bytes) }
        if isPLP { text += ";plp=1" }
        if userType != 0 { text += ";u=\(userType)" }
        if let udt {
            text += ";udt=" + [udt.database, udt.schema, udt.typeName].map(Self.escape).joined(separator: ".")
            if !udt.assemblyQualifiedName.isEmpty { text += ";asm=" + Self.escape(udt.assemblyQualifiedName) }
        }
        if let xmlSchema {
            text += ";xs=" + [xmlSchema.database, xmlSchema.owningSchema, xmlSchema.collection].map(Self.escape).joined(separator: ".")
        }
        return text
    }

    /// The type a `nativeID` describes; nil for text another kind made, or none.
    public init?(nativeID: String) {
        guard nativeID.hasPrefix("tds:") else { return nil }
        let fields = nativeID.unicodeScalars.dropFirst(4).split(separator: ";", omittingEmptySubsequences: false)
        guard let first = fields.first, let byte = UInt8(String(first), radix: 16), let type = TDSTypeID(rawValue: byte) else { return nil }
        self.init(type: type)
        for field in fields.dropFirst() {
            guard let equals = field.firstIndex(of: "=") else { return nil }
            let key = String(field[..<equals])
            let value = String(field[field.index(after: equals)...])
            switch key {
            case "l": length = Int(value)
            case "p": precision = Int(value)
            case "s": scale = Int(value)
            case "c": collation = Self.unhex(value).flatMap { SQLServerCollation(bytes: $0) }
            case "plp": isPLP = value == "1"
            case "u": userType = UInt32(value) ?? 0
            case "udt":
                let parts = value.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false).map { Self.unescape(String($0)) }
                guard parts.count == 3 else { return nil }
                udt = UDT(database: parts[0], schema: parts[1], typeName: parts[2], assemblyQualifiedName: udt?.assemblyQualifiedName ?? "")
            case "asm":
                udt = UDT(database: udt?.database ?? "", schema: udt?.schema ?? "", typeName: udt?.typeName ?? "", assemblyQualifiedName: Self.unescape(value))
            case "xs":
                let parts = value.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false).map { Self.unescape(String($0)) }
                guard parts.count == 3 else { return nil }
                xmlSchema = XMLSchema(database: parts[0], owningSchema: parts[1], collection: parts[2])
            default: continue
            }
        }
    }

    /// Bytes as upper-case hex.
    private static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] }, as: UTF8.self)
    }

    /// The bytes of hex text; nil for anything else.
    private static func unhex(_ text: String) -> [UInt8]? {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = 0
        while index < digits.count {
            guard let high = RelationalDecimalText.hexValue(digits[index]), let low = RelationalDecimalText.hexValue(digits[index + 1]) else { return nil }
            bytes.append(UInt8(high << 4 | low))
            index += 2
        }
        return bytes
    }

    /// A name with `%`, `;`, `=` and `.` written as `%25`, `%3B`, `%3D` and `%2E`.
    private static func escape(_ text: String) -> String {
        ScalarText.rewriting(text) { scalar in
            switch scalar {
            case "%": "%25"
            case ";": "%3B"
            case "=": "%3D"
            case ".": "%2E"
            default: nil
            }
        }
    }

    /// A name with its escapes undone.
    private static func unescape(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var rest = text.unicodeScalars[...]
        while let scalar = rest.popFirst() {
            guard scalar == "%", let code = UInt8(String(rest.prefix(2)), radix: 16) else {
                result.append(scalar)
                continue
            }
            result.append(Unicode.Scalar(code))
            rest = rest.dropFirst(2)
        }
        return String(result)
    }
}

// MARK: Sending values

extension TDSTypeInfo {
    /// The type a value of this type is sent as, which `SQLServerValueCodec.encode` writes and the TYPE_INFO must
    /// declare:
    /// - the fixed types of NOT NULL columns become their nullable forms (`int` as INTN 4), and the old types their
    ///   current ones; text, ntext and image become `varchar(max)`, `nvarchar(max)` and `varbinary(max)`;
    /// - xml, json and vector go as `nvarchar(max)` text the server converts; sql_variant as `nvarchar(4000)`;
    /// - geometry and geography go as `nvarchar(max)` WKT the server reads (it marks each value valid or not and
    ///   trusts that mark, so PuggleDB never builds their binary form);
    /// - hierarchyid goes as its path in `nvarchar(4000)` to a parameter, and as its binary form in `varbinary(892)` to
    ///   a bulk load; a user’s CLR type goes as its bytes in `varbinary(max)`;
    /// - a rowversion goes as `binary(8)`, for comparing with it.
    public func sendable(for target: TDSEncodingTarget) -> TDSTypeInfo {
        switch type {
        case .int1, .int2, .int4, .int8: return TDSTypeInfo(type: .intN, length: type.fixedLength)
        case .bit: return .bit
        case .float4: return .real
        case .float8: return .float
        case .money4: return .smallmoney
        case .money: return .money
        case .datetime4: return .smalldatetime
        case .datetime: return .datetime
        case .decimal: return .decimal(precision ?? 18, scale ?? 0)
        case .numeric: return .numeric(precision ?? 18, scale ?? 0)
        case .char: return .char(length ?? 1, collation: collation)
        case .varChar: return .varchar(length ?? 1, collation: collation)
        case .binary: return .binary(length ?? 1)
        case .varBinary: return .varbinary(length ?? 1)
        case .text: return .varchar(nil, collation: collation)
        case .nText: return .nvarchar(nil, collation: collation)
        case .image: return .varbinary(nil)
        case .xml, .json, .vector: return .nvarchar(nil, collation: collation)
        case .sqlVariant, .null: return .nvarchar(4_000, collation: collation)
        case .udt:
            switch systemUDTName {
            case "geometry", "geography": return .nvarchar(nil)
            case "hierarchyid": return target == .parameter ? .nvarchar(4_000) : .varbinary(TDSHierarchyID.maximumLength)
            default: return .varbinary(nil)
            }
        case .bigBinary where userType != 0: return .binary(length ?? 8)
        case .bigVarChar, .bigVarBinary, .nVarChar:
            var info = self
            info.isPLP = isMax
            info.userType = 0
            return info
        default:
            var info = self
            info.userType = 0
            return info
        }
    }

    /// The TYPE_INFO bytes that declare this type for an RPC parameter or a bulk load column (call it on the
    /// `sendable(for:)` type). A character type without a collation of its own takes `defaultCollation` (the
    /// database’s, from the login’s ENVCHANGE), else five zero bytes.
    public func typeInfoBytes(defaultCollation: SQLServerCollation? = nil) -> Data {
        var bytes: [UInt8] = [type.rawValue]
        let collationBytes = (collation ?? defaultCollation)?.bytes ?? [0, 0, 0, 0, 0]
        func ushort(_ value: Int) { bytes += TDSBytes.littleEndian(UInt64(value), count: 2) }
        func long(_ value: Int) { bytes += TDSBytes.littleEndian(UInt64(value), count: 4) }
        func bVarChar(_ text: String) {
            let units = Array(text.utf16.prefix(255))
            bytes.append(UInt8(units.count))
            for unit in units { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        }
        switch type {
        case .null, .int1, .bit, .int2, .int4, .datetime4, .float4, .money, .datetime, .float8, .money4, .int8, .dateN, .json:
            break
        case .guid, .intN, .bitN, .floatN, .moneyN, .datetimeN:
            bytes.append(UInt8(length ?? type.fixedLength ?? 0))
        case .decimalN, .numericN, .decimal, .numeric:
            let precision = precision ?? 18
            bytes += [UInt8(length ?? TDSNumbers.decimalLength(precision: precision)), UInt8(precision), UInt8(scale ?? 0)]
        case .timeN, .datetime2N, .datetimeOffsetN:
            bytes.append(UInt8(scale ?? 7))
        case .char, .varChar, .binary, .varBinary:
            bytes.append(UInt8(Swift.min(length ?? 1, 255)))
            if type == .char || type == .varChar { bytes += collationBytes }
        case .bigChar, .bigVarChar, .nChar, .nVarChar:
            ushort(length ?? TDSTypeInfo.maxLength)
            bytes += collationBytes
        case .bigBinary, .bigVarBinary:
            ushort(length ?? TDSTypeInfo.maxLength)
        case .text, .nText:
            long(length ?? 2_147_483_647)
            bytes += collationBytes
        case .image, .sqlVariant:
            long(length ?? (type == .image ? 2_147_483_647 : 8_009))
        case .xml:
            if let xmlSchema {
                bytes.append(1)
                bVarChar(xmlSchema.database)
                bVarChar(xmlSchema.owningSchema)
                let units = Array(xmlSchema.collection.utf16)
                ushort(units.count)
                for unit in units { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
            } else {
                bytes.append(0)
            }
        case .udt:
            bVarChar(udt?.database ?? "")
            bVarChar(udt?.schema ?? "")
            bVarChar(udt?.typeName ?? "")
        case .vector:
            ushort(length ?? 8)
            bytes.append(UInt8(scale ?? 0))
        case .tvp:
            break
        }
        return Data(bytes)
    }
}
