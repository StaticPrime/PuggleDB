import Foundation
import PuggleDBKit

/// Which of the Kit's MySQL layers a MySQL window may call yet. A layer that isn't in place stops PuggleDB when it's
/// called, so the window keeps to what is: each switch turns on as its layer arrives, and this file goes once they all
/// have (with `MySQLDatabaseListTree`).
enum MySQLKitLayers {
    /// The catalog: `MySQLExplorerTree`, `MySQLCatalogReader`, structure changes and scripts. Until it's in place, the
    /// explorer lists the databases alone (`MySQLDatabaseListTree`), and nothing reads their objects.
    static let hasCatalog = false

    /// MySQL's connection strings (`MySQLConnectionString`): until they're in place, a pasted `mysql://` link isn't read
    /// (the editor opens blank, saying so), and the editor's Connection String… is off.
    static let hasConnectionStrings = false
}

/// A MySQL window's explorer tree while the Kit's own (`MySQLExplorerTree`) isn't in place (`MySQLKitLayers.hasCatalog`):
/// a Databases folder (which the explorer opens by itself) with the server's databases as the session lists them, the
/// system's in a folder of their own when the connection shows them, and only the connection's own database when it
/// doesn't show them all. The databases don't open, and their nodes have no object or target, so nothing asks the
/// catalog about them.
nonisolated struct MySQLDatabaseListTree: RelationalExplorerTree {
    /// The folders' node IDs: the system databases' folder is under the Databases folder, so forgetting one forgets both.
    static let databasesID = "databases"
    static let systemID = "databases/system"

    func roots(session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        [RelationalExplorerNode(id: Self.databasesID, kind: "databases", title: "Databases", symbol: "cylinder.split.1x2", isExpandable: true)]
    }

    func children(of node: RelationalExplorerNode, session: any RelationalSession) async throws -> [RelationalExplorerNode] {
        let databases = try await listed(session: session)
        switch node.id {
        case Self.databasesID:
            let system = databases.filter(\.isSystem)
            let folder = system.isEmpty ? [] : [RelationalExplorerNode(id: Self.systemID, kind: "folder", title: "System Databases", symbol: "folder",
                                                                       isExpandable: true)]
            return folder + databases.filter { !$0.isSystem }.map(Self.node)
        case Self.systemID:
            return databases.filter(\.isSystem).map(Self.node)
        default:
            return []
        }
    }

    func search(_ text: String, session: any RelationalSession, limit: Int) async throws -> [RelationalExplorerNode] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        return try await listed(session: session).filter { $0.name.localizedCaseInsensitiveContains(wanted) }.prefix(limit).map(Self.node)
    }

    /// The databases the connection shows: the system's only when it shows them, and only its own when it doesn't show
    /// them all.
    private func listed(session: any RelationalSession) async throws -> [RelationalDatabase] {
        let profile = (session as? any MySQLSession)?.profile
        var databases = try await session.databases()
        if profile?.showsSystemDatabases != true { databases.removeAll(where: \.isSystem) }
        if let profile, !profile.showsAllDatabases, !profile.database.isEmpty {
            databases.removeAll { $0.name.caseInsensitiveCompare(profile.database) != .orderedSame }
        }
        return databases
    }

    /// A database's node: "db:" and its name, as the explorer's other trees name them.
    static func node(_ database: RelationalDatabase) -> RelationalExplorerNode {
        RelationalExplorerNode(id: "db:" + database.name, kind: RelationalExplorerKinds.database, title: database.name, symbol: "cylinder",
                               database: database.name)
    }
}
