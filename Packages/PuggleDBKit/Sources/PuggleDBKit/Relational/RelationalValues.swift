import Foundation

// MARK: Types

/// How a column’s values behave in PuggleDB, whatever the database: how they line up, sort, edit and turn into
/// literals. Each kind maps its own types onto these; shared code never looks at a kind’s type names.
public enum RelationalValueCategory: String, Hashable, Sendable, Codable, CaseIterable {
    /// true or false: PostgreSQL’s `boolean`, SQL Server’s `bit`.
    case boolean
    /// Whole numbers of any size.
    case integer
    /// Exact decimals: `numeric`, `decimal`.
    case decimal
    /// Binary floating point: `real`, `double precision`, `float`.
    case floatingPoint
    /// `money` and `smallmoney`.
    case money
    /// Characters of any length and encoding.
    case text
    /// Bytes: `bytea`, `binary`, `varbinary`, `image`, `rowversion`.
    case binary
    /// JSON documents, kept as their exact text.
    case json
    case xml
    /// `uuid`, `uniqueidentifier`.
    case uuid
    case date
    /// A time of day.
    case time
    /// A date and time without a time zone: `timestamp`, `datetime2`, `datetime`.
    case timestamp
    /// A date and time with a time zone or offset: `timestamptz`, `datetimeoffset`.
    case timestampWithTimeZone
    /// A length of time.
    case interval
    /// Network addresses.
    case network
    /// Bit strings: `bit(n)`, `bit varying`.
    case bitString
    /// PostgreSQL’s points, lines, boxes and polygons.
    case geometric
    /// Spatial data written as text: SQL Server’s `geometry` and `geography`, PostGIS types.
    case spatial
    /// Full-text search documents and queries.
    case textSearch
    /// Ranges of values.
    case range
    /// Arrays of another type.
    case array
    /// A value from a fixed list of labels.
    case enumeration
    /// A row of named fields.
    case composite
    /// A position in a tree: SQL Server’s `hierarchyid`, PostgreSQL’s `ltree`.
    case hierarchy
    /// A vector of numbers for similarity search.
    case vector
    /// Anything else: shown and edited as its text.
    case other

    /// Numbers line up on the right in tables.
    public var isNumeric: Bool { self == .integer || self == .decimal || self == .floatingPoint || self == .money }
}

/// A column’s or a parameter’s type: its name as the database writes it, how its values behave, and the kind’s own
/// identity for it.
public struct RelationalColumnType: Hashable, Sendable, Codable {
    /// The type as the database writes it: "integer", "nvarchar(40)", "decimal(10,2)", "character varying(255)".
    public var name: String
    /// How its values behave.
    public var category: RelationalValueCategory
    /// An enumeration’s labels in order; nil for other types.
    public var enumLabels: [String]?
    /// An array’s element type, as the database writes it; nil for other types.
    public var elementName: String?
    /// The kind’s own identity for the type (a PostgreSQL OID, a TDS type with its length and collation), as text. Only
    /// the kind that made it reads it; shared code passes it along untouched.
    public var nativeID: String

    public init(name: String, category: RelationalValueCategory = .other, enumLabels: [String]? = nil, elementName: String? = nil,
                nativeID: String = "") {
        self.name = name
        self.category = category
        self.enumLabels = enumLabels
        self.elementName = elementName
        self.nativeID = nativeID
    }
}

// MARK: Result columns and rows

/// Where a result column’s values come from: a table’s or view’s column, when the server says.
public struct RelationalColumnOrigin: Hashable, Sendable, Codable {
    public var object: RelationalObjectRef
    public var column: String

    public init(object: RelationalObjectRef, column: String) {
        self.object = object
        self.column = column
    }
}

/// One column of a result, as the server describes it.
public struct RelationalColumn: Hashable, Sendable, Codable {
    /// The column’s name in the result. It may be empty (an expression without an alias), and names may repeat.
    public var name: String
    public var type: RelationalColumnType
    /// The table column it comes from, when the server says; nil for expressions.
    public var origin: RelationalColumnOrigin?

    public init(name: String, type: RelationalColumnType, origin: RelationalColumnOrigin? = nil) {
        self.name = name
        self.type = type
        self.origin = origin
    }
}

/// One row: each column’s value as its **canonical text**, nil for NULL. Every kind writes values the same way for a
/// category (exact decimals, ISO dates and times with all their fractional digits, binary as `0x…` or `\x…` as the
/// kind writes it, JSON and XML as their text), so grids, editors, exports and row changes are shared.
public typealias RelationalRow = [String?]

/// A cell of a result: its row and its column, both from 0.
public struct RelationalCellIndex: Hashable, Sendable, Codable, Comparable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    /// Row by row, then column by column.
    public static func < (lhs: RelationalCellIndex, rhs: RelationalCellIndex) -> Bool {
        (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
}
