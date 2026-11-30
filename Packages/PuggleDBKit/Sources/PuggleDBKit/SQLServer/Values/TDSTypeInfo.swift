import Foundation

// MARK: Types

/// Every data type TDS carries, by the byte that names it in column metadata and parameters. The server sends the
/// fixed-length types for NOT NULL columns and the `…N` types for nullable ones; both decode to the same SQL type.
public enum TDSTypeID: UInt8, Hashable, Sendable, Codable, CaseIterable {
    /// The NULL literal, in parameters only; servers never send it.
    case null = 0x1F
    /// tinyint, NOT NULL.
    case int1 = 0x30
    /// bit, NOT NULL.
    case bit = 0x32
    /// smallint, NOT NULL.
    case int2 = 0x34
    /// int, NOT NULL.
    case int4 = 0x38
    /// smalldatetime, NOT NULL.
    case datetime4 = 0x3A
    /// real, NOT NULL.
    case float4 = 0x3B
    /// money, NOT NULL.
    case money = 0x3C
    /// datetime, NOT NULL.
    case datetime = 0x3D
    /// float, NOT NULL.
    case float8 = 0x3E
    /// smallmoney, NOT NULL.
    case money4 = 0x7A
    /// bigint, NOT NULL.
    case int8 = 0x7F
    /// uniqueidentifier.
    case guid = 0x24
    /// tinyint, smallint, int or bigint, by length (1, 2, 4, 8).
    case intN = 0x26
    /// bit.
    case bitN = 0x68
    /// decimal.
    case decimalN = 0x6A
    /// numeric.
    case numericN = 0x6C
    /// real or float, by length (4, 8).
    case floatN = 0x6D
    /// smallmoney or money, by length (4, 8).
    case moneyN = 0x6E
    /// smalldatetime or datetime, by length (4, 8).
    case datetimeN = 0x6F
    /// date.
    case dateN = 0x28
    /// time(n).
    case timeN = 0x29
    /// datetime2(n).
    case datetime2N = 0x2A
    /// datetimeoffset(n), stored as UTC with its offset.
    case datetimeOffsetN = 0x2B
    /// char(n) of old clients; not sent to TDS 7.2 and later in practice.
    case char = 0x2F
    /// varchar(n) of old clients.
    case varChar = 0x27
    /// binary(n) of old clients.
    case binary = 0x2D
    /// varbinary(n) of old clients.
    case varBinary = 0x25
    /// decimal of old clients.
    case decimal = 0x37
    /// numeric of old clients.
    case numeric = 0x3F
    /// varbinary(n) and varbinary(max).
    case bigVarBinary = 0xA5
    /// varchar(n) and varchar(max), in the collation’s code page (or UTF-8).
    case bigVarChar = 0xA7
    /// binary(n), and timestamp/rowversion (user type 0x50).
    case bigBinary = 0xAD
    /// char(n).
    case bigChar = 0xAF
    /// nvarchar(n) and nvarchar(max), in UTF-16LE.
    case nVarChar = 0xE7
    /// nchar(n).
    case nChar = 0xEF
    /// xml, in UTF-16LE.
    case xml = 0xF1
    /// CLR types: geometry, geography, hierarchyid and user types.
    case udt = 0xF0
    /// text (deprecated), in the collation’s code page.
    case text = 0x23
    /// image (deprecated).
    case image = 0x22
    /// ntext (deprecated), in UTF-16LE.
    case nText = 0x63
    /// sql_variant: a value that carries its own type.
    case sqlVariant = 0x62
    /// A table-valued parameter (parameters only).
    case tvp = 0xF3
    /// json (SQL Server 2025 and Azure), in UTF-8.
    case json = 0xF4
    /// vector (SQL Server 2025 and Azure).
    case vector = 0xF5

    /// A fixed-length type’s size in bytes; nil for types whose values carry a length.
    public var fixedLength: Int? {
        switch self {
        case .null: 0
        case .int1, .bit: 1
        case .int2: 2
        case .int4, .datetime4, .float4, .money4: 4
        case .money, .datetime, .float8, .int8: 8
        default: nil
        }
    }

    /// One of the types only old clients use.
    public var isLegacy: Bool {
        [.char, .varChar, .binary, .varBinary, .decimal, .numeric].contains(self)
    }

    /// Its TYPE_INFO carries a collation: the character types.
    public var hasCollation: Bool {
        [.bigChar, .bigVarChar, .nChar, .nVarChar, .text, .nText, .char, .varChar].contains(self)
    }

    /// Its text is UTF-16LE.
    public var isUnicode: Bool {
        [.nChar, .nVarChar, .nText, .xml].contains(self)
    }
}

// MARK: Collations

/// A collation as TDS carries it, in five bytes: a Windows locale ID, comparison flags, a version and, for SQL Server’s
/// own `SQL_…` collations, a sort ID. Decoding `varchar` needs its code page.
public struct SQLServerCollation: Hashable, Sendable, Codable {
    /// The Windows locale ID (20 bits): its low 16 bits are the language.
    public var lcid: UInt32
    /// Comparison flags: ignore case (0x01), ignore accents (0x02), ignore kana and width (0x04 and 0x08, in an order
    /// sources disagree on), binary (0x10), binary2 (0x20), UTF-8 (0x40).
    public var flags: UInt8
    /// The collation’s version (0 for SQL Server 2000’s, 1 for `_90`, 2 for `_100`, 3 for `_140`).
    public var version: UInt8
    /// A SQL collation’s sort ID (52 is `SQL_Latin1_General_CP1_CI_AS`); 0 for a Windows collation.
    public var sortID: UInt8

    public init(lcid: UInt32, flags: UInt8, version: UInt8, sortID: UInt8) {
        self.lcid = lcid & 0xF_FFFF
        self.flags = flags
        self.version = version & 0x0F
        self.sortID = sortID
    }

    /// The collation in TDS’s five bytes (`09 04 D0 00 34`), or nil when there aren’t five.
    public init?(bytes: some Collection<UInt8>) {
        let bytes = Array(bytes)
        guard bytes.count == 5 else { return nil }
        let info = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        self.init(lcid: info & 0xF_FFFF, flags: UInt8((info >> 20) & 0xFF), version: UInt8(info >> 28), sortID: bytes[4])
    }

    /// The five bytes TDS writes.
    public var bytes: [UInt8] {
        let info = lcid & 0xF_FFFF | UInt32(flags) << 20 | UInt32(version & 0x0F) << 28
        return [UInt8(info & 0xFF), UInt8((info >> 8) & 0xFF), UInt8((info >> 16) & 0xFF), UInt8(info >> 24), sortID]
    }

    /// `varchar` values are UTF-8 (a `…_UTF8` collation, SQL Server 2019 and later).
    public var isUTF8: Bool { flags & 0x40 != 0 }

    /// All five bytes are zero: the "raw" collation, which says nothing.
    public var isRaw: Bool { lcid == 0 && flags == 0 && version == 0 && sortID == 0 }

    /// The Windows code page `varchar` values use (1252, 932, 65001 for UTF-8…); 0 for a collation only `nchar` and
    /// `nvarchar` can use, as SQL Server reports it; nil when it can’t be told (the raw collation, an unknown sort ID).
    public var codePage: Int? {
        TDSCodePages.codePage(of: self)
    }
}

// MARK: Type info

/// A column’s or parameter’s type as TDS describes it (TYPE_INFO): the type byte and whatever follows it.
public struct TDSTypeInfo: Hashable, Sendable, Codable {
    /// A CLR type’s names.
    public struct UDT: Hashable, Sendable, Codable {
        public var database: String
        public var schema: String
        /// "geometry", "geography", "hierarchyid", or a user type’s name.
        public var typeName: String
        /// The .NET type that holds it, as the server names it with its assembly and version; empty in parameters.
        public var assemblyQualifiedName: String

        public init(database: String = "", schema: String = "", typeName: String, assemblyQualifiedName: String = "") {
            self.database = database
            self.schema = schema
            self.typeName = typeName
            self.assemblyQualifiedName = assemblyQualifiedName
        }
    }

    /// Typed XML’s schema collection.
    public struct XMLSchema: Hashable, Sendable, Codable {
        public var database: String
        public var owningSchema: String
        public var collection: String

        public init(database: String, owningSchema: String, collection: String) {
            self.database = database
            self.owningSchema = owningSchema
            self.collection = collection
        }
    }

    public var type: TDSTypeID
    /// The maximum length in bytes (`nvarchar(50)` is 100; 0xFFFF for a `(max)` type), or the length of an `…N` type
    /// (`intN` of 4 is int); nil when the type carries none.
    public var length: Int?
    /// decimal’s and numeric’s precision.
    public var precision: Int?
    /// decimal’s and numeric’s scale, time types' fractional digits, or vector’s element type (0 float32, 1 float16).
    public var scale: Int?
    /// A character type’s collation.
    public var collation: SQLServerCollation?
    /// A CLR type’s names.
    public var udt: UDT?
    /// Typed XML’s schema collection.
    public var xmlSchema: XMLSchema?
    /// Values come in partially length-prefixed chunks (PLP): `(max)` types, xml, json and CLR types.
    public var isPLP: Bool
    /// The column’s user type: 0x50 marks timestamp/rowversion.
    public var userType: UInt32

    public init(type: TDSTypeID, length: Int? = nil, precision: Int? = nil, scale: Int? = nil, collation: SQLServerCollation? = nil, udt: UDT? = nil,
                xmlSchema: XMLSchema? = nil, isPLP: Bool = false, userType: UInt32 = 0) {
        self.type = type
        self.length = length
        self.precision = precision
        self.scale = scale
        self.collation = collation
        self.udt = udt
        self.xmlSchema = xmlSchema
        self.isPLP = isPLP
        self.userType = userType
    }

    /// The length that marks a `(max)` type.
    public static let maxLength = 0xFFFF

    /// The user type TDS gives timestamp/rowversion columns.
    public static let rowVersionUserType: UInt32 = 0x50

    /// A `(max)` type: varchar(max), nvarchar(max) or varbinary(max).
    public var isMax: Bool { length == Self.maxLength && [.bigVarChar, .nVarChar, .bigVarBinary].contains(type) }

    /// A timestamp/rowversion column.
    public var isRowVersion: Bool { type == .bigBinary && userType == Self.rowVersionUserType }
}

/// One value as TDS sent it, before it’s turned into text.
public struct TDSValue: Hashable, Sendable {
    /// The value’s bytes, as they came off the wire (PLP chunks joined); nil for NULL.
    public var bytes: Data?
    /// The value’s whole length in bytes, when the server said and it differs from what’s held (a cut value); nil when
    /// `bytes` is all of it or the length is unknown.
    public var totalLength: Int?
    /// `bytes` holds only the start of the value: the rest was skipped to keep big values out of memory.
    public var isTruncated: Bool

    public init(bytes: Data?, totalLength: Int? = nil, isTruncated: Bool = false) {
        self.bytes = bytes
        self.totalLength = totalLength
        self.isTruncated = isTruncated
    }

    /// The NULL value.
    public static let null = TDSValue(bytes: nil)
}
