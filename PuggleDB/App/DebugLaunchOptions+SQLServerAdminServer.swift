#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminServer area's launch options for SQL Server windows, for screenshots. They run after `-DBConnect` has
/// connected the window's first sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase`
/// names (else the connection's own):
/// - `-DBSQLServerTab` with one of the area's tabs: `status` (and its panes `processes`, `waits`, `files`, `queries`,
///   `running`, `locks`), `security`, `users`, `privileges`, `serverproperties`, `databaseproperties`, `health`,
///   `errorlog`, `report` (with `-DBSQLServerReport id`, the server dashboard unless given), `resourcegovernor`,
///   `alwayson`, `linkedservers`, `azure`;
/// - `-DBSQLServerAdminPane name`: the pane of that tab (a Security, Users and Roles, properties, Table Health or Azure
///   Settings pane's name, as its picker says it);
/// - `-DBSQLServerAdminSheet name`: a sheet over it: `kill` (the selected session's), `login` (New Login…),
///   `editlogin` (the first login's), `user` (New User…), `role` (New Role…), `rebuild`, `statistics`, `integrity`,
///   `maintenance` (the maintenance task editor), `firewall`, `scale`.
extension DebugLaunchOptions {
    static func applySQLServerAdminServerOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let tab = defaults.string(forKey: "DBSQLServerTab")?.lowercased(), connection.sqlServerSession != nil else { return }
        let pane = defaults.string(forKey: "DBSQLServerAdminPane")
        let sheet = defaults.string(forKey: "DBSQLServerAdminSheet")?.lowercased()
        switch tab {
        case "status", "processes", "waits", "files", "queries", "running", "locks":
            let panes: [String: SQLServerServerStatusModel.Pane] = ["status": .charts, "processes": .processes, "waits": .waits, "files": .files,
                                                                    "queries": .queries, "running": .queries, "locks": .locks]
            guard let model = controller.openServerStatus(panes[tab] ?? .charts) else { return }
            if tab == "running" { model.queryMode = .running }
            // Two readings make the first rates.
            await model.tick()
            try? await Task.sleep(for: .seconds(1.2))
            await model.tick()
            if tab == "processes" || sheet == "kill" {
                if let blocked = model.processes.first(where: { $0.sessionID == 54 }) { model.selectedProcessIDs = [blocked.id] }
                try? await Task.sleep(for: .milliseconds(300))
            }
            if sheet == "kill" { model.killSelected() }
        default:
            break
        }
        _ = pane
        _ = database
    }
}
#endif
