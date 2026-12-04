#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots of the
/// administration tools' tabs and sheets:
/// - `-DBMySQLServerAdmin <tool>`: one of the window's own tools by name (`MySQLToolKind.named`: `serverStatus`,
///   `processes`, `locks`, `variables`, `innoDBStatus`, `topQueries`, `logs`, `accounts`, `privileges`, `tableHealth`,
///   `databaseProperties`), or `replication`; the database tools open on the selected database;
/// - `-DBMySQLServerAdminPane <pane>`: Locks' pane (`waits`, `dataLocks`, `metadataLocks`, `transactions`), Server
///   Logs' log (`error`, `slow`, `general`), Table Health's pane (`sizes`, `indexes`, `keys`, `autoIncrement`), the
///   account's pane in Accounts and Roles (`overview`, `privileges`, `grants`), or `own` in Processes (the tab's own
///   connection selected, its details under the list);
/// - `-DBMySQLServerAdminAccount user@host`: the account Accounts and Roles selects;
/// - `-DBMySQLLimitedUser <user>`: (self-test) the Admin area's checks for an ordinary account;
/// - `-DBMySQLServerAdminSheet <sheet>`: `newuser`, `newrole`, `account` (the selected account's sheet), `grants` (its
///   Privileges sheet), `partialrevokes` (the same, with a change that would drop the account's first partial revoke, and
///   its warning), `drop` (its Drop review), `variable` (Edit Value on `-DBMySQLServerAdminVariable`, else
///   `max_connections`), `maintenance` (Optimize on the sample table), `histogram` (Analyze making the sample table's
///   `country` histogram), `kill` (Kill Query… on another connection), `turnon` (Server Logs' Turn On… for the log
///   `-DBMySQLServerAdminPane` names, when it's off or written to a file).
extension DebugLaunchOptions {
    /// `-DBMySQLLimitedUser <user>` (the test servers' `puggledb_limited`): the MySQL self-test's Admin area also checks
    /// the tools as this ordinary account, on a connection of its own that signs in with `-DBMySQLPassword`
    /// (SelfTest+MySQLOrdinaryAccount.swift); nil when it isn't given.
    static var mySQLLimitedUser: String? {
        // The MariaDB self-test's (`-DBMariaDBLimitedUser`), as it runs MySQL's checks too.
        defaults.string(forKey: "DBMySQLLimitedUser").flatMap { $0.isEmpty ? nil : $0 }
            ?? (defaults.bool(forKey: "DBSelfTestMariaDB") ? mariaDBUser("DBMariaDBLimitedUser") : nil)
    }

    /// Sets up what the Admin area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLServerAdminOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.mySQLSession != nil, let name = defaults.string(forKey: "DBMySQLServerAdmin") else { return }
        let pane = defaults.string(forKey: "DBMySQLServerAdminPane").map { $0.lowercased().filter { !$0.isWhitespace } }
        let sheet = defaults.string(forKey: "DBMySQLServerAdminSheet")?.lowercased()
        func matches(_ title: String, _ raw: String) -> Bool {
            guard let pane else { return false }
            return title.lowercased().filter { !$0.isWhitespace } == pane || raw.lowercased() == pane
        }
        if name.lowercased() == "replication" {
            controller.openReplication(on: connection)
            return
        }
        guard let kind = MySQLToolKind.named(name), !kind.isAuroraOnly else { return }
        switch kind {
        case .serverStatus: controller.openServerStatus(on: connection)
        case .processes:
            guard let model = controller.openProcesses(on: connection) else { return }
            if sheet == "kill" {
                await model.tick()
                guard let other = model.processes.first(where: { MySQLServerActivity.killRefusal(for: $0) == nil }) else { return }
                model.selection = [other.id]
                model.killQuery()
            } else if pane == "own" {
                // The tab's own connection selected, to see its details (and, for an ordinary account, what it can't read).
                await model.tick()
                if let own = model.processes.first(where: \.isOwnConnection) { model.selection = [own.id] }
            }
        case .locks:
            let chosen = MySQLLocksModel.Pane.allCases.first { matches($0.rawValue, "\($0)") }
            controller.openLocks(on: connection, pane: chosen)
        case .variables:
            guard let model = controller.openVariables(on: connection) else { return }
            if sheet == "variable" {
                await model.load()
                model.selection = defaults.string(forKey: "DBMySQLServerAdminVariable") ?? "max_connections"
                model.editSelected()
            }
        case .innoDBStatus: controller.openInnoDBStatus(on: connection)
        case .topQueries: controller.openTopQueries(on: connection)
        case .logs:
            let model = controller.openLogs(on: connection, log: MySQLServerLogsModel.Log.allCases.first { matches($0.rawValue, "\($0)") })
            if sheet == "turnon", let model {
                await model.load()
                model.turnOn()
            }
        case .accounts:
            await openAccounts(in: controller, connection: connection, sheet: sheet, pane: MySQLAccountsModel.Pane.allCases.first { matches($0.rawValue, "\($0)") })
        case .privileges: controller.openPrivileges(of: database, on: connection)
        case .tableHealth:
            controller.openTableHealth(of: database, on: connection, pane: MySQLTableHealthModel.Pane.allCases.first { matches($0.rawValue, "\($0)") })
            if sheet == "maintenance" || sheet == "histogram" {
                let state = MySQLMaintenanceState(connection: connection, tables: [sampleMySQLObject(in: database)],
                                                  operation: sheet == "histogram" ? .analyze : .optimize)
                if sheet == "histogram" {
                    state.analyzeKind = .updateHistograms
                    state.histogramColumns = ["country"]
                    state.buckets = "32"
                }
                state.present(over: controller.window)
            }
        case .databaseProperties: controller.openDatabaseProperties(of: database, on: connection)
        case .auroraCluster: break
        }
    }

    /// Accounts and Roles, with `-DBMySQLServerAdminAccount` selected and a sheet over it when asked.
    private static func openAccounts(in controller: MySQLWindowController, connection: RelationalOpenConnection, sheet: String?,
                                     pane: MySQLAccountsModel.Pane?) async {
        guard let model = controller.openAccounts(on: connection) else { return }
        await model.load()
        if let account = defaults.string(forKey: "DBMySQLServerAdminAccount").flatMap(MySQLAccountName.init(parsing:)) { model.select(account) }
        if let pane { model.pane = pane }
        switch sheet {
        case "newuser": model.newAccount(role: false)
        case "newrole": model.newAccount(role: true)
        case "account": model.editSelected()
        case "grants": model.editPrivileges()
        case "partialrevokes":
            model.editPrivileges()
            for _ in 0..<100 where MySQLGrantEditorState.shown == nil { try? await Task.sleep(for: .milliseconds(50)) }
            if let editor = MySQLGrantEditorState.shown, let revoke = editor.revoked?.first, let index = editor.levels.firstIndex(where: { $0.level == .global }) {
                editor.levels[index].privileges.subtract(revoke.privileges)
            }
        case "drop": model.dropSelected()
        default: break
        }
    }
}
#endif
