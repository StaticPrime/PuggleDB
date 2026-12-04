import Foundation

// MARK: Field types

/// A column’s or parameter’s type on the wire, with MySQL’s own byte values (`enum_field_types`). The ones marked
/// internal never reach a client from a query, but are listed so every byte reads as something.
public enum MySQLFieldType: UInt8, Hashable, Sendable, Codable, CaseIterable {
    /// An old-style DECIMAL; servers send `newDecimal`.
    case decimal = 0
    /// TINYINT (and BOOL, which is TINYINT(1)).
    case tiny = 1
    /// SMALLINT.
    case short = 2
    /// INT.
    case long = 3
    case float = 4
    case double = 5
    /// NULL, as a parameter’s type.
    case null = 6
    case timestamp = 7
    /// BIGINT.
    case longLong = 8
    /// MEDIUMINT.
    case int24 = 9
    case date = 10
    case time = 11
    case dateTime = 12
    case year = 13
    /// Internal.
    case newDate = 14
    case varchar = 15
    case bit = 16
    /// Internal: TIMESTAMP with fractional seconds, as stored.
    case timestamp2 = 17
    /// Internal: DATETIME with fractional seconds, as stored.
    case dateTime2 = 18
    /// Internal: TIME with fractional seconds, as stored.
    case time2 = 19
    /// Internal: a multi-valued index’s array, in replication only.
    case typedArray = 20
    /// VECTOR (MySQL 9).
    case vector = 242
    /// Internal: no type.
    case invalid = 243
    /// Internal: a placeholder for BOOLEAN.
    case bool = 244
    case json = 245
    /// DECIMAL and NUMERIC.
    case newDecimal = 246
    /// ENUM; servers usually send `string` with the enum flag.
    case enumeration = 247
    /// SET; servers usually send `string` with the set flag.
    case set = 248
    case tinyBlob = 249
    case mediumBlob = 250
    case longBlob = 251
    /// BLOB and TEXT (TEXT is a blob whose character set isn’t binary).
    case blob = 252
    /// VARCHAR and VARBINARY.
    case varString = 253
    /// CHAR and BINARY.
    case string = 254
    case geometry = 255

    /// How a value of the type is laid out in a binary-protocol row (prepared statements’ results and parameters).
    public var binaryLayout: MySQLBinaryLayout {
        switch self {
        case .tiny: .fixed(1)
        case .short, .year: .fixed(2)
        case .long, .int24, .float: .fixed(4)
        case .longLong, .double: .fixed(8)
        case .null: .fixed(0)
        case .date, .dateTime, .timestamp, .time, .newDate, .timestamp2, .dateTime2, .time2: .lengthByte
        case .decimal, .varchar, .bit, .typedArray, .vector, .invalid, .bool, .json, .newDecimal, .enumeration, .set, .tinyBlob, .mediumBlob,
             .longBlob, .blob, .varString, .string, .geometry: .lengthEncoded
        }
    }
}

/// How a value of a type is laid out in a binary-protocol row.
public enum MySQLBinaryLayout: Hashable, Sendable {
    /// A fixed number of bytes, little-endian: 1 (TINYINT), 2 (SMALLINT, YEAR), 4 (INT, MEDIUMINT, FLOAT), 8 (BIGINT,
    /// DOUBLE); 0 for NULL.
    case fixed(Int)
    /// A length byte, then that many bytes: 0, 4, 7 or 11 for DATE, DATETIME and TIMESTAMP; 0, 8 or 12 for TIME.
    case lengthByte
    /// A length-encoded integer, then that many bytes: strings, blobs, DECIMAL (as text), BIT, ENUM, SET, JSON,
    /// GEOMETRY, VECTOR.
    case lengthEncoded
}

/// A column definition’s flags (two bytes on the wire).
public struct MySQLColumnFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// NOT NULL.
    public static let notNull = MySQLColumnFlags(rawValue: 1 << 0)
    /// Part of the primary key.
    public static let primaryKey = MySQLColumnFlags(rawValue: 1 << 1)
    /// Part of a unique key.
    public static let uniqueKey = MySQLColumnFlags(rawValue: 1 << 2)
    /// Part of a key that isn’t unique.
    public static let multipleKey = MySQLColumnFlags(rawValue: 1 << 3)
    /// A BLOB or TEXT column.
    public static let blob = MySQLColumnFlags(rawValue: 1 << 4)
    public static let unsigned = MySQLColumnFlags(rawValue: 1 << 5)
    public static let zerofill = MySQLColumnFlags(rawValue: 1 << 6)
    /// Binary: bytes rather than characters (or a binary collation).
    public static let binary = MySQLColumnFlags(rawValue: 1 << 7)
    public static let enumeration = MySQLColumnFlags(rawValue: 1 << 8)
    public static let autoIncrement = MySQLColumnFlags(rawValue: 1 << 9)
    public static let timestamp = MySQLColumnFlags(rawValue: 1 << 10)
    public static let set = MySQLColumnFlags(rawValue: 1 << 11)
    /// The column has no default value.
    public static let noDefaultValue = MySQLColumnFlags(rawValue: 1 << 12)
    /// ON UPDATE CURRENT_TIMESTAMP.
    public static let onUpdateNow = MySQLColumnFlags(rawValue: 1 << 13)
    /// Part of some key.
    public static let partOfKey = MySQLColumnFlags(rawValue: 1 << 14)
    /// A number. The same bit as `group`.
    public static let number = MySQLColumnFlags(rawValue: 1 << 15)
    /// In a GROUP BY. The same bit as `number`.
    public static let group = MySQLColumnFlags(rawValue: 1 << 15)
}

// MARK: Columns

/// A result column as the server describes it (protocol 41’s column definition).
public struct MySQLColumnDefinition: Hashable, Sendable {
    /// Always "def".
    public var catalog: String
    /// The database the column’s table is in; empty for an expression.
    public var schema: String
    /// The table’s alias in the query.
    public var table: String
    /// The table’s own name.
    public var orgTable: String
    /// The column’s name in the result (its alias).
    public var name: String
    /// The column’s own name in its table.
    public var orgName: String
    /// The collation’s ID (63 = binary), which says the character set.
    public var characterSetID: UInt16
    /// The column’s longest value in bytes, as the server reports it.
    public var columnLength: UInt32
    public var type: MySQLFieldType
    public var flags: MySQLColumnFlags
    /// The digits after the point (decimals, fractional seconds); 31 when they aren’t fixed (0x1f).
    public var decimals: UInt8
    /// MariaDB’s extended type name for the column, when its connection asked for extended metadata: "uuid", "inet4",
    /// "inet6", "vector", or a geometry’s ("point", "polygon"…); nil from MySQL, and for types without one.
    public var mariaDBTypeName: String?
    /// MariaDB’s extended format for the column: "json" for JSON (a LONGTEXT with a JSON check); nil otherwise.
    public var mariaDBFormat: String?

    public init(catalog: String = "def", schema: String = "", table: String = "", orgTable: String = "", name: String, orgName: String = "",
                characterSetID: UInt16 = MySQLCharacterSet.utf8mb4GeneralID, columnLength: UInt32 = 0, type: MySQLFieldType,
                flags: MySQLColumnFlags = [], decimals: UInt8 = 0) {
        self.catalog = catalog
        self.schema = schema
        self.table = table
        self.orgTable = orgTable
        self.name = name
        self.orgName = orgName
        self.characterSetID = characterSetID
        self.columnLength = columnLength
        self.type = type
        self.flags = flags
        self.decimals = decimals
    }

    /// Bytes rather than characters: the binary character set.
    public var isBinary: Bool { characterSetID == MySQLCharacterSet.binaryID }
    public var isUnsigned: Bool { flags.contains(.unsigned) }
    public var isNullable: Bool { !flags.contains(.notNull) }
}

/// A character set and collation, by the collation’s ID as the protocol sends it.
public struct MySQLCharacterSet: Hashable, Sendable, Codable, Identifiable {
    /// The binary character set’s collation ID: values of a column with it are bytes.
    public static let binaryID: UInt16 = 63
    /// `utf8mb4_general_ci`, which a connection asks for in its handshake (one byte holds only IDs up to 255).
    public static let utf8mb4GeneralID: UInt16 = 45
    /// `utf8mb4_0900_ai_ci`, MySQL 8’s default collation.
    public static let utf8mb4DefaultID: UInt16 = 255

    /// The collation’s ID.
    public var id: UInt16
    /// The collation’s name: "utf8mb4_0900_ai_ci".
    public var collation: String
    /// The character set’s name: "utf8mb4".
    public var name: String
    /// The most bytes one character takes: 4 for utf8mb4, 3 for utf8mb3, 1 for latin1 and binary.
    public var maxBytesPerCharacter: Int
    /// Whether it’s the character set’s default collation.
    public var isDefault: Bool

    public init(id: UInt16, collation: String, name: String, maxBytesPerCharacter: Int, isDefault: Bool = false) {
        self.id = id
        self.collation = collation
        self.name = name
        self.maxBytesPerCharacter = maxBytesPerCharacter
        self.isDefault = isDefault
    }

    /// Bytes rather than characters.
    public var isBinary: Bool { id == Self.binaryID }
}
