import Foundation

/// PostgreSQL’s values as the shared views show, sort, check and edit them: `PGValues` behind the shared protocol, each
/// type read back from its `nativeID` (`PGType(relational:)`), so a shared grid shows PostgreSQL’s rows exactly as
/// PostgreSQL’s own code does.
public struct PostgresValueSemantics: RelationalValueSemantics {
    public init() {}

    /// `PGValues.display`: booleans as true and false, bytea in hex, JSON on one line, long text cut with “…”, line
    /// breaks as “⏎”.
    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        PGValues.display(text, type: PGType(relational: type), limit: limit)
    }

    /// `PGValues.compare`: the server’s order for the common types, NULLs last.
    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        PGValues.compare(lhs, rhs, type: PGType(relational: type))
    }

    /// `PGValues.problem`: why the text isn’t a value of the type, or nil.
    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        PGValues.problem(with: text, for: PGType(relational: type))
    }

    /// JSON laid out to read (`PGValues.prettyJSON`); everything else, XML too, as it is; “” for NULL.
    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        guard let text else { return "" }
        return type.category == .json ? PGValues.prettyJSON(text) : text
    }

    /// The bytes of bytea text, in hex (`\x…`) or the older escape format.
    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        PGValues.bytes(ofBytea: text)
    }

    /// Bytes as bytea’s hex text: `\x0102ff`.
    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        "\\x" + data.map { String(format: "%02x", $0) }.joined()
    }
}
