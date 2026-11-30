#if DEBUG
import AppKit
import PuggleDBKit

/// `-DBConnect` in a SQL Server window (`-DBWindowKind sqlserver`): the sample SQL Server connections (1-based, or
/// `all`), connected to the made-up SQL Server (`usesSampleSQLServer`), or with `-DBLiveSQLServer YES` to a real server at
/// 127.0.0.1:`-DBSQLServerPort` (51433 unless given) as `-DBSQLServerUser` (sa) with `-DBSQLServerPassword`.
/// `-DBSQLServerAzure YES` makes the sample connection an Azure SQL Database one, and `-DBSQLServerEnvironment
/// production|development` and `-DBSQLServerReadOnly YES` change its settings first. Then, for screenshots, on the first
/// one:
/// - `-DBSQLServerDatabase name`: the database (else the connection's own), selected in the explorer;
/// - `-DBSQLServerObject schema.name`: the object the table, structure and definition tabs show (`dbo.Orders` unless
///   given);
/// - `-DBSQLServerTab console|table|structure|ddl|diagram|plan` (or `all`, one of each): that tab, open on it (an area's
///   own tabs by the names its options take);
/// - `-DBSQLServerInspector details` (or another pane's ID, or the last part of it): the inspector, on that pane;
/// - each area's own options, in its own file (`DebugLaunchOptions+SQLServer<Area>.swift`).
extension DebugLaunchOptions {
    static func connectSampleSQLServer(_ connect: String, in controller: SQLServerWindowController, app: AppModel) {
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind.windowKind == .sqlServer }
            var targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            let environment = defaults.string(forKey: "DBSQLServerEnvironment").flatMap { SQLServerEnvironment(rawValue: $0.lowercased()) }
            if environment != nil || defaults.bool(forKey: "DBSQLServerReadOnly") {
                for index in targets.indices {
                    if let environment { targets[index].sqlServer?.environment = environment }
                    if defaults.bool(forKey: "DBSQLServerReadOnly") { targets[index].sqlServer?.isReadOnly = true }
                    try? await app.library.save(targets[index], secrets: nil)
                }
            }
            if let password = rawArgument("DBSQLServerPassword") {
                for saved in targets { try? await app.library.save(saved, secrets: ConnectionSecrets(password: password)) }
            }
            guard let first = targets.first else { return }
            let workspace = controller.workspace
            for saved in targets { workspace.connect(saved) }
            guard let open = workspace.connection(first.id) else { return }
            // The connection connects and lists its databases, or fails.
            for _ in 0..<250 {
                if case .connecting = open.state {} else if open.session == nil || open.databases != nil || open.databasesError != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            let database = defaults.string(forKey: "DBSQLServerDatabase") ?? open.initialDatabase
            if open.session != nil, let listed = open.database(database) {
                workspace.treeSelection = .node(open.id, RelationalExplorerNode(id: "db:" + listed.name, kind: "database", title: listed.name,
                                                                                symbol: "cylinder", isExpandable: true, database: listed.name))
            }
            if let tab = defaults.string(forKey: "DBSQLServerTab") {
                openSQLServerTab(tab, in: workspace, connection: open, database: database)
            }
            if let pane = defaults.string(forKey: "DBSQLServerInspector") {
                let id = workspace.inspector.panes.first { $0.id == pane || $0.id.hasSuffix("." + pane) }?.id
                workspace.inspector.show(id)
            }
            // Each area's own launch options, in its own file (DebugLaunchOptions+SQLServer<Area>.swift).
            await applySQLServerConsoleOptions(in: controller, connection: open, database: database)
            await applySQLServerTableOptions(in: controller, connection: open, database: database)
            await applySQLServerExplorerOptions(in: controller, connection: open, database: database)
            await applySQLServerStructureOptions(in: controller, connection: open, database: database)
            await applySQLServerTransferOptions(in: controller, connection: open, database: database)
            await applySQLServerPlansOptions(in: controller, connection: open, database: database)
            await applySQLServerAdminServerOptions(in: controller, connection: open, database: database)
            await applySQLServerAdminDataOptions(in: controller, connection: open, database: database)
            await applySQLServerConnectOptions(in: controller, connection: open, database: database)
            // Nothing happens in an automated run to make the toolbar check its buttons again.
            controller.window?.toolbar?.validateVisibleItems()
        }
    }

    /// The object `-DBSQLServerObject` names (`schema.name`, `dbo.Orders` unless given), in a database.
    static func sampleSQLServerObject(in database: String) -> RelationalObjectRef {
        let parts = (defaults.string(forKey: "DBSQLServerObject") ?? "dbo.Orders").split(separator: ".", maxSplits: 1).map(String.init)
        return RelationalObjectRef(database: database, schema: parts.count > 1 ? parts[0] : "dbo", name: parts.last ?? "Orders")
    }

    /// `-DBSQLServerTab`: one of the shared tabs, open on a connection (and database). Other names are the areas' own.
    private static func openSQLServerTab(_ name: String, in workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String) {
        let object = sampleSQLServerObject(in: database)
        switch name.lowercased() {
        case "console": workspace.openConsole(in: connection, database: database, script: "SELECT TOP (10) *\nFROM \(object.schema).\(object.name);\n")
        case "table": workspace.openTable(object, in: connection)
        case "structure": workspace.openStructure(object, in: connection)
        case "ddl": workspace.openDDL(.object(object, .table), in: connection)
        case "diagram": workspace.openDiagram(database: database, in: connection)
        case "plan":
            let statement = RelationalPlanStatement(id: 1, text: "SELECT * FROM \(object.schema).\(object.name)", kind: "SELECT")
            workspace.openPlan(RelationalPlan(statements: [statement]), title: "Sample Plan", in: connection)
        case "all":
            for kind in ["console", "table", "structure", "ddl", "diagram", "plan"] {
                openSQLServerTab(kind, in: workspace, connection: connection, database: database)
            }
            workspace.selectedTabID = workspace.tabs.first?.id
        default:
            break
        }
    }
}
#endif
