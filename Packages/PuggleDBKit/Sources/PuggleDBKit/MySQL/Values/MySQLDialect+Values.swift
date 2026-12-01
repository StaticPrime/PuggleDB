import Foundation

extension MySQLDialect {
    /// How MySQL’s values are shown, compared, checked and edited.
    public var values: any RelationalValueSemantics { MySQLValueSemantics(server: server) }
}

/// MySQL’s values, from their canonical text: exact DECIMALs and BIGINT UNSIGNED, BIT and YEAR, dates and times with
/// their fractional seconds (and MySQL’s zero dates), ENUM and SET labels, JSON laid out for editing, binary as `0x…`,
/// spatial values as WKT.
public struct MySQLValueSemantics: RelationalValueSemantics {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?

    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    public func display(_ text: String, type: RelationalColumnType, limit: Int) -> String {
        fatalError("MySQLValueSemantics.display isn't built yet")
    }

    public func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult {
        fatalError("MySQLValueSemantics.compare isn't built yet")
    }

    public func problem(with text: String, for type: RelationalColumnType) -> String? {
        fatalError("MySQLValueSemantics.problem isn't built yet")
    }

    public func editingText(_ text: String?, type: RelationalColumnType) -> String {
        fatalError("MySQLValueSemantics.editingText isn't built yet")
    }

    public func bytes(of text: String, type: RelationalColumnType) -> Data? {
        fatalError("MySQLValueSemantics.bytes isn't built yet")
    }

    public func text(ofBytes data: Data, type: RelationalColumnType) -> String {
        fatalError("MySQLValueSemantics.text isn't built yet")
    }
}
