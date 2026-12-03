import Foundation

/// The built-in types' OIDs (`pg_type.oid`), which never change.
public enum PGTypeOID {
    public static let bool: UInt32 = 16
    public static let bytea: UInt32 = 17
    public static let char: UInt32 = 18
    public static let name: UInt32 = 19
    public static let int8: UInt32 = 20
    public static let int2: UInt32 = 21
    public static let int4: UInt32 = 23
    public static let text: UInt32 = 25
    public static let oid: UInt32 = 26
    public static let json: UInt32 = 114
    public static let xml: UInt32 = 142
    public static let point: UInt32 = 600
    public static let float4: UInt32 = 700
    public static let float8: UInt32 = 701
    public static let money: UInt32 = 790
    public static let macaddr: UInt32 = 829
    public static let inet: UInt32 = 869
    public static let cidr: UInt32 = 650
    public static let bpchar: UInt32 = 1042
    public static let varchar: UInt32 = 1043
    public static let date: UInt32 = 1082
    public static let time: UInt32 = 1083
    public static let timestamp: UInt32 = 1114
    public static let timestamptz: UInt32 = 1184
    public static let interval: UInt32 = 1186
    public static let timetz: UInt32 = 1266
    public static let bit: UInt32 = 1560
    public static let varbit: UInt32 = 1562
    public static let numeric: UInt32 = 1700
    public static let uuid: UInt32 = 2950
    public static let jsonb: UInt32 = 3802
    public static let tsvector: UInt32 = 3614
    public static let unknown: UInt32 = 705
    public static let void: UInt32 = 2278
    public static let record: UInt32 = 2249
}

/// How a type's values behave in PuggleDB: aligned, sorted, edited and written as literals.
public enum PGTypeCategory: String, Hashable, Sendable {
    case boolean, integer, decimal, floatingPoint, money
    case text, binary, json, xml, uuid
    case date, time, timestamp, interval
    case network, bitString, geometric, textSearch, range, array, enumeration, composite
    /// Anything else: shown and edited as its text.
    case other

    /// Numbers line up on the right in tables.
    public var isNumeric: Bool { self == .integer || self == .decimal || self == .floatingPoint || self == .money }
}

/// A column's or a parameter's type, as much as PuggleDB knows of it.
public struct PGType: Hashable, Sendable {
    public var oid: UInt32
    /// `format_type`'s name: "integer", "character varying(40)", "text[]", "public.mood".
    public var name: String
    public var category: PGTypeCategory
    /// For arrays: the element type's OID.
    public var elementOID: UInt32?
    /// For enums: their labels in order.
    public var enumLabels: [String]?

    public init(oid: UInt32, name: String, category: PGTypeCategory, elementOID: UInt32? = nil, enumLabels: [String]? = nil) {
        self.oid = oid
        self.name = name
        self.category = category
        self.elementOID = elementOID
        self.enumLabels = enumLabels
    }

    /// The category of a built-in type (`.other` for an OID PuggleDB doesn't know; ask the catalog for user types).
    public static func category(of oid: UInt32) -> PGTypeCategory {
        builtin(oid)?.category ?? .other
    }
}

/// Showing, comparing, checking and writing values, all from their text form.
public enum PGValues {
    /// The text a table cell shows: booleans as true/false, bytea as "\x…" cut at `limit` characters, JSON on one
    /// line, long text cut at `limit` with "…", newlines as "⏎". NULL is the caller's to show. A `limit` of 0 shows
    /// everything.
    public static func display(_ text: String, type: PGType, limit: Int = 500) -> String {
        PGValueDisplay.display(text, type: type, limit: limit)
    }

    /// Orders two values of one type the way the server would for the common types (numbers numerically, dates and
    /// times by instant, booleans false first, text by code point), NULLs last. For sorting a page that's already
    /// fetched. Numbers keep every digit (NaN after infinity, as the server has it); intervals go by length, a month
    /// as 30 days; enums by their labels' order; arrays element by element; built-in ranges by their bounds; network
    /// addresses and UUIDs as the server orders them; anything else by code point.
    public static func compare(_ lhs: String?, _ rhs: String?, type: PGType) -> ComparisonResult {
        PGValueOrder.compare(lhs, rhs, type: type)
    }

    /// Why `text` can't be a value of `type`, checked before sending an edit ("“12a” isn't a whole number."), or nil
    /// when it may be (the server has the last word).
    public static func problem(with text: String, for type: PGType) -> String? {
        PGValueCheck.problem(with: text, for: type)
    }

    /// JSON text indented for reading (json and jsonb cells): two spaces a level, keys in their order, numbers with
    /// every digit. Text that isn't JSON comes back as it was.
    public static func prettyJSON(_ text: String) -> String {
        PGJSONText.pretty(text)
    }

    /// The bytes of a bytea value in its text form (hex "\x…" or the old escape format); nil for text that's neither.
    public static func bytes(ofBytea text: String) -> Data? {
        PGByteaText.bytes(text)
    }

    /// The elements of an array value's text form ("{1,2,NULL}", "{\"a b\",c}"), nil elements for NULL; nested arrays
    /// as their text. Nil when the text isn't an array.
    public static func arrayElements(_ text: String) -> [String?]? {
        PGArrayText.elements(text)
    }

    /// A string literal for SQL, any quote in it doubled, whatever mark joins it: `'it''s'`. A backslash is plain text,
    /// as it is to the server while `standard_conforming_strings` is on, which every connection starts with.
    public static func literal(_ text: String) -> String {
        "'" + ScalarText.doubling("'", in: text) + "'"
    }

    /// A value written for SQL with its type: `'42'::integer`, `NULL`, `'{1,2}'::integer[]`. What generated
    /// INSERT and UPDATE statements contain.
    public static func typedLiteral(_ text: String?, typeName: String) -> String {
        guard let text else { return "NULL" }
        return typeName.isEmpty ? literal(text) : literal(text) + "::" + typeName
    }
}
