import Foundation

/// How Snowflake's values show, compare, check and edit, read from the canonical text the client writes (see
/// `SnowflakeConnection`): BINARY in upper-case hex, VARIANT, OBJECT and ARRAY as JSON, dates, times and timestamps
/// in ISO order with TIMESTAMP_LTZ's and TIMESTAMP_TZ's offset after a space.
public struct SnowflakeValueSemantics: RelationalValueSemantics {
    public init() {}

    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String { SnowflakeValues.display(text, type: type, limit: limit) }

    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        SnowflakeValues.compare(lhs, rhs, type: type)
    }

    public func problem(with text: String, for type: RelationalColumnType) -> String? { SnowflakeValues.problem(with: text, for: type) }

    public func editingText(_ text: String?, type: RelationalColumnType) -> String { SnowflakeValues.editingText(text, type: type) }

    /// The bytes of hex text (`00FF`, `0x00ff`); nil for text that isn't hex.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? { SnowflakeValues.bytes(ofHex: text).map { Data($0) } }

    /// Bytes as BINARY's canonical text: upper-case hex without a prefix.
    public func text(ofBytes data: Data, type: RelationalColumnType) -> String { SnowflakeValues.hex(data) }
}
