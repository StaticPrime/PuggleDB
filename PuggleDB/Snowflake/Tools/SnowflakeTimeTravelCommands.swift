import AppKit
import PuggleDBKit

/// Time Travel in a Snowflake window: Connection ▸ Time Travel (the dropped tables, schemas and databases in reach of
/// what's selected), the Table menu's Clone…, Query As Of… and Data Retention…, the Tools menu's Restore Dropped
/// Object…, and the same in the explorer's context menus on databases, schemas and tables (and Show Dropped Databases
/// on Databases).
///
/// Clone… and Data Retention… act on the database, schema or table the explorer has selected when the keyboard is
/// there, else on the table tab in front, else on the explorer's selection. External, hybrid and event tables keep no
/// Time Travel, and offer none.
extension SnowflakeWindowController {
    static var snowflakeTimeTravelMenuItems: [MenuBuilder.Extra] {
        typealias F = SnowflakeWindowController
        return [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Time Travel", #selector(F.showSnowflakeTimeTravel(_:)), symbol: "arrow.uturn.backward.circle")),
            MenuBuilder.Extra(menu: .collection, item: .separator()),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Clone…", #selector(F.cloneSnowflakeObject(_:)), symbol: "plus.square.on.square")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Query As Of…", #selector(F.querySnowflakeTableAsOf(_:)), symbol: "clock.arrow.circlepath")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Data Retention…", #selector(F.showSnowflakeRetention(_:)), symbol: "clock.badge.checkmark")),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Restore Dropped Object…", #selector(F.undropSnowflakeObject(_:)))),
        ]
    }

    func canPerformSnowflakeTimeTravelCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSnowflakeTimeTravel(_:)):
            return snowflakeOpsConnection != nil
        case #selector(cloneSnowflakeObject(_:)):
            return snowflakeTimeTravelTarget.map { !$0.connection.isReadOnly && $0.connection.snowflakeSession != nil } == true
        case #selector(showSnowflakeRetention(_:)):
            return snowflakeTimeTravelTarget.map { $0.connection.snowflakeSession != nil } == true
        case #selector(querySnowflakeTableAsOf(_:)):
            return snowflakeTimeTravelTarget.map { $0.target.kind == .table && $0.connection.snowflakeSession != nil } == true
        case #selector(undropSnowflakeObject(_:)):
            return (workspace.selectedTab?.model as? SnowflakeTimeTravelModel).map { $0.restoreRefusal == nil } == true
        default:
            return nil
        }
    }

    func addSnowflakeTimeTravelExplorerItems(_ kind: SnowflakeExplorerKind, node: RelationalExplorerNode, connection: RelationalOpenConnection,
                                             to menu: RelationalExplorerMenu) {
        if kind == .databases {
            menu.command("Show Dropped Databases", #selector(showSnowflakeTimeTravel(_:)), symbol: "arrow.uturn.backward.circle", in: .inspect,
                         representedObject: [String]())
            return
        }
        guard let target = Self.timeTravelTarget(of: node) else { return }
        switch target.kind {
        case .database:
            menu.command("Show Dropped Objects", #selector(showSnowflakeTimeTravel(_:)), symbol: "arrow.uturn.backward.circle", in: .inspect,
                         representedObject: [target.name])
        case .schema:
            menu.command("Show Dropped Objects", #selector(showSnowflakeTimeTravel(_:)), symbol: "arrow.uturn.backward.circle", in: .inspect,
                         representedObject: [target.database, target.name])
        case .table:
            menu.command("Query As Of…", #selector(querySnowflakeTableAsOf(_:)), symbol: "clock.arrow.circlepath", in: .run)
        }
        if !connection.isReadOnly {
            menu.command("Clone \(target.kind.title)…", #selector(cloneSnowflakeObject(_:)), symbol: "plus.square.on.square", in: .transfer)
        }
        menu.command("Data Retention…", #selector(showSnowflakeRetention(_:)), symbol: "clock.badge.checkmark", in: .manage)
    }

    /// The table, schema or database an explorer row is, when it keeps Time Travel.
    static func timeTravelTarget(of node: RelationalExplorerNode) -> SnowflakeTimeTravelTarget? {
        switch SnowflakeExplorerKind(rawValue: node.kind) {
        case .database?:
            guard let name = node.database, node.values["system"] != "true" else { return nil }
            return .database(name)
        case .schema?:
            guard let database = node.database, let schema = node.values["schema"], schema != "INFORMATION_SCHEMA" else { return nil }
            return .schema(schema, in: database)
        case .table?:
            let tableKind = node.values["tableKind"]
            guard let object = node.object, !Self.kindsWithoutTimeTravel.contains(tableKind ?? "") else { return nil }
            return .table(object, tableKind: tableKind)
        default:
            return nil
        }
    }

    /// The table kinds (`SnowflakeExplorerTree`'s `tableKind`) Time Travel doesn't reach.
    static let kindsWithoutTimeTravel: Set<String> = ["External", "Hybrid", "Event"]

    /// What Clone…, Query As Of… and Data Retention… act on: the explorer's selected database, schema or table when the
    /// keyboard is there, else the table tab in front, else the explorer's selection.
    var snowflakeTimeTravelTarget: (connection: RelationalOpenConnection, target: SnowflakeTimeTravelTarget)? {
        let fromExplorer = explorerNode.flatMap { found in Self.timeTravelTarget(of: found.node).map { (found.connection, $0) } }
        if explorerHasKeyboard, let fromExplorer { return fromExplorer }
        if let tab = workspace.selectedTab, let table = tab.table, let details = table.details, details.object.kind == .table {
            let tableKind = details.properties["Kind"]
            if !Self.kindsWithoutTimeTravel.contains(tableKind ?? "") { return (tab.connection, .table(table.object, tableKind: tableKind)) }
        }
        return fromExplorer
    }

    /// Connection ▸ Time Travel: the dropped objects in reach of the explorer's (or the tab's) database and schema; the
    /// explorer's Show Dropped … items give theirs as `[database, schema]`, `[database]`, or `[]` for the account.
    @objc func showSnowflakeTimeTravel(_ sender: Any?) {
        guard let connection = snowflakeOpsConnection else { return }
        if let scope = (sender as? NSMenuItem)?.representedObject as? [String] {
            openSnowflakeTimeTravel(on: connection, database: scope.first, schema: scope.count > 1 ? scope[1] : "")
            return
        }
        var schema = ""
        if let (_, node) = explorerNode, node.kind != SnowflakeExplorerKind.database.rawValue, let name = node.values["schema"], name != "INFORMATION_SCHEMA" {
            schema = name
        }
        openSnowflakeTimeTravel(on: connection, database: selectedDatabase, schema: schema)
    }

    @discardableResult
    func openSnowflakeTimeTravel(on connection: RelationalOpenConnection, database: String?, schema: String = "") -> SnowflakeTimeTravelModel {
        let database = database.flatMap { $0.isEmpty ? nil : $0 }
        return workspace.openTool(SnowflakeTimeTravelModel.identity(database: database, schema: schema), in: connection) {
            SnowflakeTimeTravelModel(connection: connection, database: database, schema: schema)
        }
    }

    @objc func cloneSnowflakeObject(_ sender: Any?) {
        guard let (connection, target) = snowflakeTimeTravelTarget, !connection.isReadOnly else { return }
        SnowflakeTimeTravelActions.clone(target, connection: connection, over: presentingWindow) { [weak self] in
            self?.snowflakeCatalogChanged(target, on: connection)
        }
    }

    @objc func querySnowflakeTableAsOf(_ sender: Any?) {
        guard let (connection, target) = snowflakeTimeTravelTarget, target.kind == .table, let runner = SnowflakeOpsChangeRunner(connection) else { return }
        let table = RelationalObjectRef(database: target.database, schema: target.schema, name: target.name)
        SnowflakeTimeTravelActions.queryAsOf(table, over: presentingWindow, syntax: runner.changeSyntax) { [weak self] sql in
            self?.runSnowflakeAsOf(sql, on: connection, database: target.database)
        }
    }

    /// Query As Of…'s SELECT in a new console, run (it's a read, on the session's warehouse).
    func runSnowflakeAsOf(_ sql: String, on connection: RelationalOpenConnection, database: String) {
        workspace.openConsole(in: connection, database: database, script: sql)
        // The console that just opened is the selected tab: Run All runs its one statement.
        performSharedCommand(#selector(runScript(_:)), nil)
    }

    @objc func showSnowflakeRetention(_ sender: Any?) {
        guard let (connection, target) = snowflakeTimeTravelTarget else { return }
        let window = presentingWindow
        Task { [weak self] in
            await SnowflakeTimeTravelActions.retention(target, connection: connection, over: window) { [weak self] in
                self?.snowflakeCatalogChanged(target, on: connection)
            }
        }
    }

    @objc func undropSnowflakeObject(_ sender: Any?) {
        guard let model = workspace.selectedTab?.model as? SnowflakeTimeTravelModel, model.restoreRefusal == nil else { return }
        model.restore()
    }

    /// After a clone, an UNDROP or a retention change: the explorer reads the database again (or the databases), and so
    /// do the connection's Time Travel tabs (each lists the account's dropped databases).
    func snowflakeCatalogChanged(_ target: SnowflakeTimeTravelTarget, on connection: RelationalOpenConnection) {
        if target.kind == .database {
            explorer.noteDatabasesChanged(on: connection)
        } else {
            explorer.noteCatalogChange(on: connection, database: target.database)
        }
        for tab in workspace.tabs where tab.connection === connection {
            (tab.model as? SnowflakeTimeTravelModel)?.refresh()
        }
    }
}
