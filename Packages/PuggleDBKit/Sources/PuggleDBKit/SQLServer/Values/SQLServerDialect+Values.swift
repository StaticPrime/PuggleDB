import Foundation

extension SQLServerDialect {
    /// How SQL Server’s values are shown, compared, checked and edited.
    public var values: any RelationalValueSemantics { SQLServerValueSemantics(server: server) }
}

/// SQL Server’s values, from their canonical text: money with four decimals, `datetime`'s 1/300-second ticks,
/// `datetimeoffset` with its offset, GUIDs in SQL Server’s sort order, binary as `0x…`, spatial values as WKT.
public struct SQLServerValueSemantics: RelationalValueSemantics {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?

    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        fatalError("SQLServerValueSemantics.display isn't built yet")
    }

    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        fatalError("SQLServerValueSemantics.compare isn't built yet")
    }

    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        fatalError("SQLServerValueSemantics.problem isn't built yet")
    }

    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        fatalError("SQLServerValueSemantics.editingText isn't built yet")
    }

    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        fatalError("SQLServerValueSemantics.bytes isn't built yet")
    }

    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        fatalError("SQLServerValueSemantics.text isn't built yet")
    }
}
