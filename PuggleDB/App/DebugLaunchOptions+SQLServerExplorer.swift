#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's launch options for SQL Server windows, for screenshots. They run after `-DBConnect` has connected
/// the window's first sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else
/// the connection's own):
/// - `-DBSQLServerExplorerReveal schema.name`: that object revealed in the tree (its database's folders opened) and
///   selected;
/// - `-DBSQLServerExplorerOpen YES`: the revealed object opened, with its folders (columns, keys, indexes);
/// - `-DBSQLServerExplorerExpand YES`: the selected database's Tables, Views and Programmability folders opened;
/// - `-DBSQLServerExplorerSelect title` (or `kind:title`): the row with that title (as far as the tree has been read) selected;
/// - `-DBSQLServerExplorerMulti YES`: dbo.Customers and dbo.Orders selected together;
/// - `-DBSQLServerExplorerFilter text`: the connection's filter;
/// - `-DBSQLServerExplorerSearch text`: the search across databases;
/// - `-DBSQLServerExplorerSheet rename|drop|truncate|duplicate|database|schema|dependencies`: that sheet, for what's
///   selected.
extension DebugLaunchOptions {
    static func applySQLServerExplorerOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        let explorer = controller.explorer
        let workspace = controller.workspace
        guard connection.session != nil else { return }
        // The tree's top and the databases are read first.
        for _ in 0..<100 where connection.explorerChildren["databases"] == nil && connection.explorerRoots?.isEmpty != false {
            try? await Task.sleep(for: .milliseconds(30))
        }
        if defaults.bool(forKey: "DBSQLServerExplorerExpand"),
           let node = explorer.loadedNodes(in: connection).first(where: { $0.kind == RelationalExplorerKinds.database && $0.database == database }) {
            await explorer.reveal(node, in: connection)
            await explorer.loadAndWait(node, in: connection)
            for folder in connection.explorerChildren[node.id] ?? [] where ["tables", "views", "programmability"].contains(folder.kind) {
                await explorer.loadAndWait(folder, in: connection)
                if let item = explorer.item(for: folder.id, in: connection.id) { explorer.expand(item) }
                explorer.reload()
                if let item = explorer.item(for: folder.id, in: connection.id) { explorer.expand(item) }
            }
        }
        if let reveal = defaults.string(forKey: "DBSQLServerExplorerReveal") {
            let parts = reveal.split(separator: ".", maxSplits: 1).map(String.init)
            let object = RelationalObjectRef(database: database, schema: parts.count > 1 ? parts[0] : "dbo", name: parts.last ?? reveal)
            await controller.revealObject(object, in: connection)
            if defaults.bool(forKey: "DBSQLServerExplorerOpen"), let node = workspace.treeSelection?.node {
                await explorer.loadAndWait(node, in: connection)
                if let item = explorer.item(for: node.id, in: connection.id) { explorer.expand(item) }
                for folder in connection.explorerChildren[node.id] ?? [] where folder.isExpandable {
                    await explorer.loadAndWait(folder, in: connection)
                    explorer.reload()
                    if let item = explorer.item(for: folder.id, in: connection.id) { explorer.expand(item) }
                }
            }
        }
        if let wanted = defaults.string(forKey: "DBSQLServerExplorerSelect"),
           let node = explorer.loadedNodes(in: connection).first(where: { node in
               let parts = wanted.split(separator: ":", maxSplits: 1).map(String.init)
               return parts.count == 2 ? node.kind == parts[0] && node.title == parts[1] : node.title == wanted
           }) {
            await explorer.reveal(node, in: connection)
        }
        if defaults.bool(forKey: "DBSQLServerExplorerMulti") {
            let nodes = explorer.loadedNodes(in: connection).filter { ["dbo.Customers", "dbo.Orders"].contains($0.title) && $0.kind == RelationalExplorerKinds.table }
            if let first = nodes.first { await explorer.reveal(first, in: connection) }
            explorer.select(nodes.map { .node(connection.id, $0) })
        }
        if let filter = defaults.string(forKey: "DBSQLServerExplorerFilter") {
            explorer.setFilter(filter, for: connection.id)
            explorer.reload()
        }
        if let text = defaults.string(forKey: "DBSQLServerExplorerSearch") {
            explorer.searchFor(text)
            await explorer.search.waitUntilDone()
            explorer.reload()
        }
        try? await Task.sleep(for: .milliseconds(200))
        switch defaults.string(forKey: "DBSQLServerExplorerSheet")?.lowercased() {
        case "rename"?: controller.renameTable(nil)
        case "drop"?: controller.dropTable(nil)
        case "truncate"?: controller.truncateTable(nil)
        case "duplicate"?:
            controller.duplicateTable(nil)
            RelationalFormFlow.shown?.showReview()
        case "database"?:
            workspace.treeSelection = .connection(connection.id)
            controller.addDatabase(nil)
            (RelationalFormFlow.shown?.form as? RelationalExplorerNameForm)?.name = "puggledb_reports"
        case "schema"?:
            controller.newSchema(nil)
            (RelationalFormFlow.shown?.form as? RelationalExplorerNameForm)?.name = "reports"
        case "dependencies"?: controller.showDependencies(nil)
        default: break
        }
        // The sheets read what they show a moment after they open.
        try? await Task.sleep(for: .milliseconds(300))
    }
}
#endif
