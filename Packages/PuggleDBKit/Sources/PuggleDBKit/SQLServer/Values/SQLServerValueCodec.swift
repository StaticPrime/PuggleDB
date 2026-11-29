import Foundation

/// Turns TDS values into canonical text and back: exact decimals and money, dates and times with all their fractional
/// digits, `datetimeoffset` with its offset, GUIDs in their usual order, binary as `0x…`, and text in its collation's
/// code page.
public enum SQLServerValueCodec {
    /// A value's canonical text (nil for NULL), cut at `limit` characters for text or bytes for binary (nil for no
    /// limit), and whether it was cut. Throws a sentence for bytes that aren't a value of the type.
    public static func text(of value: TDSValue, type: TDSTypeInfo, limit: Int?) throws -> (text: String?, isTruncated: Bool) {
        fatalError("SQLServerValueCodec isn't built yet")
    }

    /// The bytes that send `text` as a value of `type`, for a parameter or a bulk load (nil for NULL). Throws a sentence
    /// for text that isn't a value of the type ("“abc” isn’t a number.").
    public static func encode(_ text: String?, as type: TDSTypeInfo) throws -> Data {
        fatalError("SQLServerValueCodec isn't built yet")
    }

    /// The type to send a parameter's text as, when only its category is known: `nvarchar(4000)` or `nvarchar(max)` for
    /// text by its length, `decimal(38, s)` for a decimal by its digits, `datetime2(7)` for a timestamp.
    public static func parameterType(for text: String?, category: RelationalValueCategory) -> TDSTypeInfo {
        fatalError("SQLServerValueCodec isn't built yet")
    }
}
