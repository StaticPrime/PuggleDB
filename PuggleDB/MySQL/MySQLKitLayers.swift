import Foundation
import PuggleDBKit

/// Which of the Kit's MySQL layers a MySQL window may call yet. A layer that isn't in place stops PuggleDB when it's
/// called, so the window keeps to what is: each switch turns on as its layer arrives, and this file goes once they all
/// have (with `MySQLDatabaseListTree`).
enum MySQLKitLayers {
    /// The catalog: `MySQLExplorerTree`, `MySQLCatalogReader`, structure changes and scripts. Until it's in place, the
    /// explorer lists the databases alone (`MySQLDatabaseListTree`), and nothing reads their objects.
    static let hasCatalog = false
}

/// A MySQL window's explorer tree while the Kit's own (`MySQLExplorerTree`) isn't in place (`MySQLKitLayers.hasCatalog`):
/// the server's databases, as the session lists them, which don't open. The system's show only when the connection
/// shows system databases, and only the connection's own one when it doesn't show them all. Its nodes have no object or
/// target, so nothing asks the catalog about them.
nonisolated struct MySQLDatabaseListTree: RelationalExplorerTree {
    func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        let profile = (session as? any MySQLSession)?.profile
        var databases = try await session.databases()
        if profile?.showsSystemDatabases != true { databases.removeAll(where: \.isSystem) }
        if let profile, !profile.showsAllDatabases, !profile.database.isEmpty {
            databases.removeAll { $0.name.caseInsensitiveCompare(profile.database) != .orderedSame }
        }
        return databases.map(Self.node)
    }

    func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] { [] }

    func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        return try await roots(session: session).filter { $0.title.localizedCaseInsensitiveContains(wanted) }.prefix(limit).map { $0 }
    }

    /// A database's node: "db:" and its name, as the explorer's other trees name them.
    static func node(_ database: RelationalDatabase) -> RelationalExplorerNode {
        RelationalExplorerNode(id: "db:" + database.name, kind: RelationalExplorerKinds.database, title: database.name, symbol: "cylinder",
                               badges: database.isSystem ? [RelationalExplorerBadge("System")] : [], database: database.name)
    }
}
