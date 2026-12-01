import Foundation

/// MySQL’s explorer tree: databases with their tables, views, routines, triggers and events; users and roles; and for
/// Aurora the cluster’s instances, with badges for the writer, readers and state, lazy children and a search across
/// databases.
public struct MySQLExplorerTree: RelationalExplorerTree {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?

    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        fatalError("MySQLExplorerTree.roots isn't built yet")
    }

    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        fatalError("MySQLExplorerTree.children isn't built yet")
    }

    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        fatalError("MySQLExplorerTree.search isn't built yet")
    }
}
