import AppKit
import PuggleDBKit

/// The MySQL window's commands for looking after the server (Admin area), each opening a tool tab of its own
/// (`MySQLWorkspaceModel.openTool`, `MySQLToolKind`; the tools are in `MySQL/ServerAdmin/`) or a sheet that shows its
/// SQL:
/// - Connection ▸ Server Status (⌥⌘S), Processes, Locks, Server Variables, InnoDB Status, Top Queries, Server Logs,
///   Replication;
/// - Connection ▸ Database Properties, Accounts and Roles, Privileges, Table Health;
/// - Table ▸ Analyze Table…, Optimize Table…, Check Table…, Checksum Table…;
/// - Tools ▸ Kill Query…, Kill Connection… and Pause Server Status, for the Processes, Locks or Server Status tab in
///   front.
///
/// Server Status, Processes (the Server Activity selector), Locks, Server Variables (Server Settings), Database
/// Properties, Accounts and Roles (Security), Privileges, Table Health and Server Logs (Error Logs) share the other
/// kinds' selectors, so one menu item serves every window; the menu bar names them in MySQL's words. The toolbar's
/// Status and Processes buttons are the area's too. The commands act on what the explorer has selected, else the
/// selected tab's connection and database; the Table menu's act on tables, on the connection those tables are on
/// (`maintenanceTarget`). When Amazon Aurora refuses something (`SET GLOBAL`, `KILL` of another
/// account's thread), the tools say what to do instead (the cluster's parameter group, `mysql.rds_kill`).
///
/// The explorer's Users and Roles open Accounts and Roles: `showSecurity` selects the account an explorer node stands
/// for, and `openAccountsNode(_:connection:)` is the hook for the explorer's double-click.
extension MySQLWindowController {
    /// Whether an administration command can run now; nil for a command that isn't the area's.
    func canPerformAdminCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showServerStatus(_:)), #selector(showServerActivity(_:)), #selector(showServerLocks(_:)), #selector(showServerSettings(_:)),
             #selector(showInnoDBStatus(_:)), #selector(showTopQueries(_:)), #selector(showErrorLogs(_:)), #selector(showSecurity(_:)),
             #selector(showReplication(_:)):
            return adminConnection != nil
        case #selector(showDatabaseProperties(_:)), #selector(showPrivileges(_:)), #selector(showTableHealth(_:)):
            return adminConnection != nil && adminDatabase != nil
        case #selector(analyzeTables(_:)), #selector(optimizeTables(_:)):
            return maintenanceTarget.map { !$0.connection.isReadOnly } ?? false
        case #selector(checkTables(_:)), #selector(checksumTables(_:)):
            return maintenanceTarget != nil
        case #selector(killMySQLQuery(_:)):
            return frontProcesses.map { $0.killQueryRefusal == nil } ?? false
        case #selector(killMySQLConnection(_:)):
            if let processes = frontProcesses { return processes.killRefusal == nil }
            if let locks = frontLocks { return locks.pane == .waits && locks.killRefusal == nil }
            return false
        case #selector(toggleMySQLStatusPause(_:)):
            return frontPolling != nil
        default:
            return nil
        }
    }

    /// Sets an administration command's item's title just before it shows (the title starts as the menu bar's,
    /// `MenuBuilder.followedTitle`): the connection a Kill item stops, and what Pause pauses.
    func updateAdminItem(_ menuItem: NSMenuItem) {
        guard let action = menuItem.action else { return }
        switch action {
        case #selector(killMySQLQuery(_:)):
            menuItem.title = frontProcesses?.selected.map { "Kill Query \($0.id)…" } ?? "Kill Query…"
            menuItem.toolTip = frontProcesses?.killQueryRefusal
        case #selector(killMySQLConnection(_:)):
            if let processes = frontProcesses {
                menuItem.title = processes.selected.map { "Kill Connection \($0.id)…" } ?? "Kill Connection…"
                menuItem.toolTip = processes.killRefusal
            } else if let wait = frontLocks?.selected, let id = wait.blockingProcessID {
                menuItem.title = "Kill Blocking Connection \(id)…"
                menuItem.toolTip = frontLocks?.killRefusal
            } else {
                menuItem.title = "Kill Connection…"
                menuItem.toolTip = nil
            }
        case #selector(toggleMySQLStatusPause(_:)):
            let what = frontProcesses != nil ? "Processes" : frontLocks != nil ? "Locks" : "Server Status"
            menuItem.title = (frontPolling?.isPaused == true ? "Resume " : "Pause ") + what
        default:
            break
        }
    }

    // MARK: What the commands act on

    /// The connected MySQL connection the commands act on: the explorer's selection's, else the selected tab's, else the
    /// window's only one.
    var adminConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.mySQLSession != nil else { return nil }
        return connection
    }

    /// The database the database tools act on: the explorer's selection's, else the selected tab's, else the
    /// connection's own.
    var adminDatabase: String? {
        guard adminConnection != nil else { return nil }
        return selectedDatabase
    }

    /// What Table ▸ Analyze, Optimize, Check and Checksum act on: tables, with the connection they're on, which the
    /// statement runs on. They're the explorer's selected tables (or a column, index or partition of one), else the
    /// selected tab's table, else the tables selected in a Table Health tab. Nil with none (a view and its columns aren't
    /// one), while their connection isn't connected, and with rows of several connections selected, as a statement runs on one.
    var maintenanceTarget: (connection: RelationalOpenConnection, tables: [RelationalObjectRef])? {
        func target(_ connection: RelationalOpenConnection, _ tables: [RelationalObjectRef]) -> (connection: RelationalOpenConnection, tables: [RelationalObjectRef])? {
            tables.isEmpty || connection.mySQLSession == nil ? nil : (connection, tables)
        }
        if !isTabContentFocused || workspace.selectedTab == nil, !explorerNodes.isEmpty {
            guard let (connection, nodes) = explorerTargets else { return nil }
            let kinds: Set<String> = ["table", "column", "columns", "index", "indexes", "partition", "partitions", "foreignKey", "checkConstraint", "trigger"]
            var tables: [RelationalObjectRef] = []
            for node in nodes where kinds.contains(node.kind) && !Self.isViews(node) {
                guard let object = node.object, !tables.contains(object) else { continue }
                tables.append(object)
            }
            if !tables.isEmpty { return target(connection, tables) }
        }
        guard workspace.treeSelection?.node == nil || isTabContentFocused, let tab = workspace.selectedTab else { return nil }
        if let table = tab.table, table.details?.viewDefinition == nil { return target(tab.connection, [table.object]) }
        if let structure = tab.structure { return structure.isView ? nil : target(tab.connection, [structure.object]) }
        if let health = tab.model as? MySQLTableHealthModel { return target(tab.connection, health.tablesForMaintenance) }
        return nil
    }

    /// Whether a node of the explorer is a view or one of its own (its Columns folder, a column), by the path its ID is.
    static func isViews(_ node: RelationalExplorerNode) -> Bool {
        node.id.split(separator: "/").contains { $0.hasPrefix("view:") }
    }

    /// The Processes tab in front, for the Tools menu's commands.
    var frontProcesses: MySQLProcessesModel? { workspace.selectedTab?.model as? MySQLProcessesModel }

    /// The Locks tab in front, for Kill Connection….
    var frontLocks: MySQLLocksModel? { workspace.selectedTab?.model as? MySQLLocksModel }

    /// The refresh of the tool in front that refreshes on a timer (Server Status, Processes, Locks).
    var frontPolling: MySQLServerPolling? {
        switch workspace.selectedTab?.model {
        case let status as MySQLServerStatusModel: status.polling
        case let processes as MySQLProcessesModel: processes.polling
        case let locks as MySQLLocksModel: locks.polling
        default: nil
        }
    }

    // MARK: The server

    /// Connection ▸ Server Status (⌥⌘S): the server's counters, charted every few seconds.
    @objc func showServerStatus(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openServerStatus(on: connection)
    }

    /// Connection ▸ Processes: what each connection is running, with Kill Query and Kill Connection (on Aurora through
    /// `mysql.rds_kill_query` and `mysql.rds_kill`).
    @objc func showServerActivity(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openProcesses(on: connection)
    }

    /// Connection ▸ Locks: who waits on whom, and what they hold.
    @objc func showServerLocks(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openLocks(on: connection)
    }

    /// Connection ▸ Server Variables: the global and session variables. Aurora sets its global ones only in the
    /// cluster's parameter groups, which the tool says.
    @objc func showServerSettings(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openVariables(on: connection)
    }

    /// Connection ▸ InnoDB Status: `SHOW ENGINE INNODB STATUS`, in its sections, with the latest deadlock.
    @objc func showInnoDBStatus(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openInnoDBStatus(on: connection)
    }

    /// Connection ▸ Top Queries: the statements that took the longest, from the Performance Schema's digests.
    @objc func showTopQueries(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openTopQueries(on: connection)
    }

    /// Connection ▸ Server Logs: the error log, the slow query log and the general query log.
    @objc func showErrorLogs(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openLogs(on: connection)
    }

    /// Connection ▸ Replication: the binary log, replica channels and Aurora's binary log retention, where they apply.
    @objc func showReplication(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        openReplication(on: connection)
    }

    @discardableResult
    func openServerStatus(on connection: RelationalOpenConnection) -> MySQLServerStatusModel? {
        mySQL.openTool(.serverStatus, in: connection) { MySQLServerStatusModel(connection: connection) }
    }

    @discardableResult
    func openProcesses(on connection: RelationalOpenConnection) -> MySQLProcessesModel? {
        mySQL.openTool(.processes, in: connection) { MySQLProcessesModel(connection: connection) }
    }

    @discardableResult
    func openLocks(on connection: RelationalOpenConnection, pane: MySQLLocksModel.Pane? = nil) -> MySQLLocksModel? {
        let model = mySQL.openTool(.locks, in: connection) { MySQLLocksModel(connection: connection, pane: pane ?? .waits) }
        if let pane { model?.pane = pane }
        return model
    }

    @discardableResult
    func openVariables(on connection: RelationalOpenConnection) -> MySQLServerVariablesModel? {
        mySQL.openTool(.variables, in: connection) { MySQLServerVariablesModel(connection: connection) }
    }

    @discardableResult
    func openInnoDBStatus(on connection: RelationalOpenConnection) -> MySQLInnoDBStatusModel? {
        mySQL.openTool(.innoDBStatus, in: connection) { MySQLInnoDBStatusModel(connection: connection) }
    }

    @discardableResult
    func openTopQueries(on connection: RelationalOpenConnection) -> MySQLTopQueriesModel? {
        mySQL.openTool(.topQueries, in: connection) { MySQLTopQueriesModel(connection: connection) }
    }

    @discardableResult
    func openLogs(on connection: RelationalOpenConnection, log: MySQLServerLogsModel.Log? = nil) -> MySQLServerLogsModel? {
        let model = mySQL.openTool(.logs, in: connection) { MySQLServerLogsModel(connection: connection, log: log ?? .error) }
        if let log { model?.log = log }
        return model
    }

    @discardableResult
    func openReplication(on connection: RelationalOpenConnection) -> MySQLReplicationModel? {
        workspace.openTool(MySQLReplicationModel.identity, in: connection) { MySQLReplicationModel(connection: connection) }
    }

    // MARK: Databases, accounts and tables

    /// Connection ▸ Database Properties: the selected database's character set, collation and options.
    @objc func showDatabaseProperties(_ sender: Any?) {
        guard let connection = adminConnection, let database = adminDatabase else { return }
        openDatabaseProperties(of: database, on: connection)
    }

    /// Connection ▸ Accounts and Roles: the server's users and roles; with a user or role selected in the explorer, that
    /// one.
    @objc func showSecurity(_ sender: Any?) {
        guard let connection = adminConnection else { return }
        if let selection = workspace.treeSelection, selection.connectionID == connection.id, let node = selection.node,
           openAccountsNode(node, connection: connection) {
            return
        }
        openAccounts(on: connection)
    }

    /// Connection ▸ Privileges: who may do what to the selected database.
    @objc func showPrivileges(_ sender: Any?) {
        guard let connection = adminConnection, let database = adminDatabase else { return }
        openPrivileges(of: database, on: connection)
    }

    /// Connection ▸ Table Health: the selected database's tables' sizes, free space, indexes, keys and auto-increment
    /// headroom.
    @objc func showTableHealth(_ sender: Any?) {
        guard let connection = adminConnection, let database = adminDatabase else { return }
        openTableHealth(of: database, on: connection)
    }

    @discardableResult
    func openAccounts(on connection: RelationalOpenConnection, selecting name: MySQLAccountName? = nil) -> MySQLAccountsModel? {
        let model = mySQL.openTool(.accounts, in: connection) { MySQLAccountsModel(connection: connection) }
        if let name { model?.select(name) }
        return model
    }

    /// Opens Accounts and Roles for an explorer node that stands for accounts: a user or role (selected in the tool), or
    /// the Users or Roles folder (the tool showing only those); false for any other node. The explorer's double-click
    /// and its context menu's Accounts and Roles can call it.
    @discardableResult
    func openAccountsNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        guard ["user", "role", "users", "roles"].contains(node.kind), connection.mySQLSession != nil,
              let model = openAccounts(on: connection) else { return false }
        switch node.kind {
        case "users": model.filter = .users
        case "roles": model.filter = .roles
        default: if let name = Self.accountName(of: node) { model.select(name) }
        }
        return true
    }

    /// The account a user or role node stands for (its `user` and `host` values, or its `account`).
    static func accountName(of node: RelationalExplorerNode) -> MySQLAccountName? {
        if let user = node.values["user"] { return MySQLAccountName(user: user, host: node.values["host"] ?? "%") }
        return node.values["account"].flatMap(MySQLAccountName.init(parsing:))
    }

    @discardableResult
    func openPrivileges(of database: String, on connection: RelationalOpenConnection) -> MySQLDatabasePrivilegesModel? {
        mySQL.openTool(.privileges, in: connection, database: database) { MySQLDatabasePrivilegesModel(connection: connection, database: database) }
    }

    @discardableResult
    func openTableHealth(of database: String, on connection: RelationalOpenConnection, pane: MySQLTableHealthModel.Pane? = nil) -> MySQLTableHealthModel? {
        let model = mySQL.openTool(.tableHealth, in: connection, database: database) {
            MySQLTableHealthModel(connection: connection, database: database, pane: pane ?? .sizes)
        }
        if let pane { model?.pane = pane }
        return model
    }

    @discardableResult
    func openDatabaseProperties(of database: String, on connection: RelationalOpenConnection) -> MySQLDatabasePropertiesModel? {
        mySQL.openTool(.databaseProperties, in: connection, database: database) { MySQLDatabasePropertiesModel(connection: connection, database: database) }
    }

    /// Tells the explorer a connection's users and roles changed, so its Users and Roles folders read them again.
    func noteAccountsChanged(on connection: RelationalOpenConnection) {
        for id in ["users", "roles"] { explorer.forgetSubtree(of: id, in: connection) }
    }

    /// Table ▸ Analyze Table…: `ANALYZE TABLE` on the selected tables, their key distribution read again.
    @objc func analyzeTables(_ sender: Any?) { openMaintenance(.analyze) }

    /// Table ▸ Optimize Table…: `OPTIMIZE TABLE` on the selected tables, rebuilt to reclaim free space.
    @objc func optimizeTables(_ sender: Any?) { openMaintenance(.optimize) }

    /// Table ▸ Check Table…: `CHECK TABLE` on the selected tables, with what it finds.
    @objc func checkTables(_ sender: Any?) { openMaintenance(.check) }

    /// Table ▸ Checksum Table…: `CHECKSUM TABLE` on the selected tables.
    @objc func checksumTables(_ sender: Any?) { openMaintenance(.checksum) }

    /// The Table Maintenance sheet on the selected tables, on their connection.
    @discardableResult
    func openMaintenance(_ operation: MySQLMaintenanceState.Operation) -> MySQLMaintenanceState? {
        guard let (connection, tables) = maintenanceTarget else { return nil }
        let state = MySQLMaintenanceState(connection: connection, tables: tables, operation: operation)
        state.present(over: window)
        return state
    }

    // MARK: The Tools menu

    /// Tools ▸ Kill Query…: the front Processes tab's selected connection's statement, after showing it.
    @objc func killMySQLQuery(_ sender: Any?) {
        frontProcesses?.killQuery()
    }

    /// Tools ▸ Kill Connection…: the front Processes tab's selected connection, or the Locks tab's blocking one.
    @objc func killMySQLConnection(_ sender: Any?) {
        if let processes = frontProcesses { processes.killConnection() } else { frontLocks?.killBlocker() }
    }

    /// Tools ▸ Pause Server Status (or Processes, or Locks; Resume when paused): stops the tool in front refreshing, or
    /// starts it again.
    @objc func toggleMySQLStatusPause(_ sender: Any?) {
        frontPolling?.isPaused.toggle()
    }

    // MARK: Closing

    /// The administration tools' questions before the window closes: true to go on closing. They have nothing to lose
    /// (every change is applied from its sheet as it's made).
    func adminAllowsClose(_ sender: NSWindow) -> Bool { true }

    /// The administration tools' questions before a connection disconnects; `disconnect` goes ahead once answered.
    func adminAllowsDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    /// The administration tools' question before PuggleDB quits (see `MySQLWindowController.confirmQuitting`): nil, as
    /// there's nothing to ask.
    static func confirmAdminQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the Admin area offers.
    var adminPanels: [RelationalPanel] { [] }

    /// Menu items the Admin area adds beyond the menu bar's own: Connection ▸ Replication, Table ▸ Checksum Table…, and
    /// the Tools menu's Kill Query…, Kill Connection… and Pause Server Status.
    static var adminMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: NSMenuItem(title: "Replication", action: #selector(showReplication(_:)), keyEquivalent: "")),
            MenuBuilder.Extra(menu: .collection, item: NSMenuItem(title: "Checksum Table…", action: #selector(checksumTables(_:)), keyEquivalent: "")),
            MenuBuilder.Extra(menu: .tools, item: NSMenuItem(title: "Kill Query…", action: #selector(killMySQLQuery(_:)), keyEquivalent: "")),
            MenuBuilder.Extra(menu: .tools, item: NSMenuItem(title: "Kill Connection…", action: #selector(killMySQLConnection(_:)), keyEquivalent: "")),
            MenuBuilder.Extra(menu: .tools, item: NSMenuItem(title: "Pause Server Status", action: #selector(toggleMySQLStatusPause(_:)), keyEquivalent: "")),
        ]
    }

    /// The toolbar's Processes and Status buttons.
    var adminToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("MySQLProcesses"), label: "Processes", symbol: MySQLToolKind.processes.symbol,
                                    toolTip: "What the Server’s Connections Are Running", action: #selector(showServerActivity(_:)), visibilityPriority: .high),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("MySQLServerStatus"), label: "Status", symbol: MySQLToolKind.serverStatus.symbol,
                                    toolTip: "Server Status (⌥⌘S)", action: #selector(showServerStatus(_:)), visibilityPriority: .high),
        ]
    }
}
