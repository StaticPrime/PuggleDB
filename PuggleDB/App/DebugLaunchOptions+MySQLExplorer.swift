#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// explorer's screens:
/// - `-DBMySQLExplorerExpand YES`: the selected database's tables shown, `-DBMySQLObject`'s table (customers) selected;
/// - `-DBMySQLExplorerNode kind:name`: the node of that kind (`MySQLExplorerKind`) and title selected, its ancestors opened,
///   for the Details pane (`-DBMySQLInspector details`): `table:customers`, `index:PRIMARY`, `storedProcedure:top_products`,
///   `event:purge_old_reviews`, `user:admin@%`, `database:pugshop` (a table's parts are `-DBMySQLObject`'s);
/// - `-DBMySQLExplorerSearch text`: the explorer's search for the text.
extension DebugLaunchOptions {
    /// Sets up what the Explorer area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLExplorerOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.session != nil else { return }
        if defaults.bool(forKey: "DBMySQLExplorerExpand") {
            await connection.loadExplorerRoots()
            guard let folder = (connection.explorerRoots ?? []).first(where: { $0.kind == "databases" }) else { return }
            await connection.loadChildren(of: folder)
            guard let databaseNode = (connection.explorerChildren[folder.id] ?? []).first(where: { $0.database == database }) else { return }
            await connection.loadChildren(of: databaseNode)
            guard let tables = (connection.explorerChildren[databaseNode.id] ?? []).first(where: { $0.kind == "tables" }) else { return }
            await connection.loadChildren(of: tables)
            let wanted = sampleMySQLObject(in: database).name
            if let table = (connection.explorerChildren[tables.id] ?? []).first(where: { $0.title == wanted }) {
                _ = await controller.explorer.reveal(table, in: connection)
            }
        }
        if let wanted = defaults.string(forKey: "DBMySQLExplorerNode"), let colon = wanted.firstIndex(of: ":"),
           let kind = MySQLExplorerKind(rawValue: String(wanted[..<colon])) {
            let title = String(wanted[wanted.index(after: colon)...])
            if let node = await mySQLNode(kind, titled: title, object: sampleMySQLObject(in: database).name, database: database, in: connection) {
                _ = await controller.explorer.reveal(node, in: connection)
            }
        }
        if let text = defaults.string(forKey: "DBMySQLExplorerSearch") {
            controller.explorer.searchFor(text)
        }
    }

    /// A node of the tree by its kind and title, read on the way down: an account or a database, what's in `database`, or a
    /// part of the table or view called `object` in it.
    static func mySQLNode(_ kind: MySQLExplorerKind, titled title: String, object: String, database: String, in connection: RelationalOpenConnection) async
        -> RelationalExplorerNode? {
        func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
            guard let node else { return [] }
            if connection.explorerChildren[node.id] == nil { await connection.loadChildren(of: node) }
            return connection.explorerChildren[node.id] ?? []
        }
        func child(_ parent: RelationalExplorerNode?, _ kind: MySQLExplorerKind, _ title: String? = nil) async -> RelationalExplorerNode? {
            await children(parent).first { $0.kind == kind.rawValue && (title == nil || $0.title == title) }
        }
        if connection.explorerRoots == nil { await connection.loadExplorerRoots() }
        func root(_ kind: MySQLExplorerKind) -> RelationalExplorerNode? { connection.explorerRoots?.first { $0.kind == kind.rawValue } }
        switch kind {
        case .user: return await child(root(.users), .user, title)
        case .role: return await child(root(.roles), .role, title)
        case .database: return await child(root(.databases), .database, title)
        default: break
        }
        let place = await child(root(.databases), .database, database)
        switch kind {
        case .table: return await child(child(place, .tables), .table, title)
        case .view: return await child(child(place, .views), .view, title)
        case .storedProcedure: return await child(child(place, .storedProcedures), .storedProcedure, title)
        case .function: return await child(child(place, .functions), .function, title)
        case .event: return await child(child(place, .events), .event, title)
        default: break
        }
        var owner = await child(child(place, .tables), .table, object)
        if owner == nil { owner = await child(child(place, .views), .view, object) }
        let folders: [MySQLExplorerKind: MySQLExplorerKind] = [.column: .columns, .index: .indexes, .foreignKey: .foreignKeys, .checkConstraint: .checks,
                                                               .trigger: .triggers, .partition: .partitions]
        guard let folder = folders[kind] else { return nil }
        return await child(child(owner, folder), kind, title)
    }
}
#endif
