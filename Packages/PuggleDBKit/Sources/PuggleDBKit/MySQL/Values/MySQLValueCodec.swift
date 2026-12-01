import Foundation

/// Turns MySQL’s values into canonical text and back, losing nothing: exact DECIMALs, BIGINT UNSIGNED, dates and times
/// with all their fractional digits, BIT as its bits, YEAR, JSON as its text, binary as `0x…`, spatial values as WKT,
/// and text in its column’s character set.
public enum MySQLValueCodec {
    /// A text-protocol value’s canonical text (nil for NULL): `bytes` is the value as a row carries it, without its
    /// length prefix. Cut at `limit` characters for text or bytes for binary (nil for no limit), and whether it was
    /// cut. Throws a sentence for bytes that aren’t a value of the column’s type.
    public static func text(fromTextProtocol bytes: Data?, column: MySQLColumnDefinition, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        fatalError("MySQLValueCodec isn't built yet")
    }

    /// A binary-protocol value’s canonical text (nil for NULL): `bytes` is the value as `column.type.binaryLayout`
    /// lays it out, without its length byte or length prefix (the 1, 2, 4 or 8 bytes of a number; the 0, 4, 7 or 11
    /// bytes after a date’s length byte; a string’s bytes). Cut at `limit` like `text(fromTextProtocol:column:limit:)`.
    public static func text(fromBinaryProtocol bytes: Data?, column: MySQLColumnDefinition, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        fatalError("MySQLValueCodec isn't built yet")
    }

    /// How a parameter’s text is sent with a prepared statement (COM_STMT_EXECUTE): its type, whether it’s unsigned,
    /// and its bytes as the statement sends them, with the length prefix its layout needs (nil for NULL, which the
    /// statement’s null bitmap carries). Without a type, the text is sent as a string and the server converts it. Throws
    /// a sentence for text that isn’t a value of the type ("“abc” isn’t a number.").
    public static func encodeParameter(_ text: String?, type: RelationalColumnType?) throws -> (type: MySQLFieldType, isUnsigned: Bool, data: Data?) {
        fatalError("MySQLValueCodec isn't built yet")
    }

    /// A result column’s type for the shared layer: its name as MySQL writes it ("int unsigned", "varchar(40)",
    /// "decimal(10,2)", "datetime(6)"), its category, and its wire type, flags and collation in `nativeID`.
    public static func columnType(for column: MySQLColumnDefinition) -> RelationalColumnType {
        fatalError("MySQLValueCodec isn't built yet")
    }
}
