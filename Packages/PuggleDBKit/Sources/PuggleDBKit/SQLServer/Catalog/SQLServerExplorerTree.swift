import Foundation

/// SQL Server's explorer tree: databases and their folders and objects, server security, server objects, Always On,
/// management and SQL Server Agent, with state badges, lazy children and a search across databases.
public struct SQLServerExplorerTree: RelationalExplorerTree {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?

    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    public func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        fatalError("SQLServerExplorerTree.roots isn't built yet")
    }

    public func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        fatalError("SQLServerExplorerTree.children isn't built yet")
    }

    public func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        fatalError("SQLServerExplorerTree.search isn't built yet")
    }
}
