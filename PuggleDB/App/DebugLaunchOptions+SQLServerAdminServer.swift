#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminServer area's launch options for SQL Server windows, for screenshots. They run after `-DBConnect` has
/// connected the window's first sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase`
/// names (else the connection's own):
/// - `-DBSQLServerTab` with one of the area's tabs: `status` (and its panes `processes`, `waits`, `files`, `queries`,
///   `running`, `locks`), `security`, `users`, `privileges` (of `-DBSQLServerObject`, `dbo.Orders` unless given),
///   `serverproperties`, `databaseproperties`, `health`, `errorlog`, `report` (with `-DBSQLServerReport id`, the server
///   dashboard unless given), `resourcegovernor`, `alwayson`, `linkedservers`, `azure` (with `-DBSQLServerAzure YES`);
/// - `-DBSQLServerAdminPane name`: the pane of that tab, as its picker says it ("Server Roles", "Files", "Unused
///   Indexes"…);
/// - `-DBSQLServerAdminSheet name`: a sheet over it: `kill` (Server Status's blocked session), `login` (New Login…, on the
///   page `-DBSQLServerAdminPage` names), `editlogin` (shop_app's), `user` (New User…), `role` (New Role…), `rebuild`,
///   `statistics`, `integrity`, `maintenance` (the maintenance task editor), `firewall`, `scale`.
extension DebugLaunchOptions {
    static func applySQLServerAdminServerOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let tab = defaults.string(forKey: "DBSQLServerTab")?.lowercased(), connection.sqlServerSession != nil else { return }
        let pane = defaults.string(forKey: "DBSQLServerAdminPane")
        let sheet = defaults.string(forKey: "DBSQLServerAdminSheet")?.lowercased()
        let window = controller.window
        func settle() async { try? await Task.sleep(for: .milliseconds(600)) }
        switch tab {
        case "status", "processes", "waits", "files", "queries", "running", "locks":
            let panes: [String: SQLServerServerStatusModel.Pane] = ["status": .charts, "processes": .processes, "waits": .waits, "files": .files,
                                                                    "queries": .queries, "running": .queries, "locks": .locks]
            guard let model = controller.openServerStatus(panes[tab] ?? .charts) else { return }
            if tab == "running" { model.queryMode = .running }
            SQLServerServerStatusModel.minimumQuerySpan = 1
            // A few readings make the first rates and a stretch of each chart.
            for _ in 0..<4 {
                await model.tick()
                try? await Task.sleep(for: .milliseconds(1100))
            }
            if tab == "processes" || sheet == "kill" {
                if let blocked = model.processes.first(where: { $0.sessionID == 54 }) { model.selectedProcessIDs = [blocked.id] }
                await settle()
            }
            if sheet == "kill" { model.killSelected() }
        case "security":
            guard let model = controller.openSecurity() else { return }
            if let pane, let chosen = SQLServerSecurityModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) { model.show(chosen) }
            await settle()
            switch sheet {
            case "login":
                let editor = SQLServerLoginEditor(connection: connection, existing: nil)
                editor.draft.name = "pug_reader"
                editor.draft.password = "Pug-Reader-1"
                editor.confirmPassword = "Pug-Reader-1"
                if let page = defaults.string(forKey: "DBSQLServerAdminPage"),
                   let chosen = SQLServerLoginEditor.Page.allCases.first(where: { $0.rawValue.lowercased() == page.lowercased() }) {
                    editor.page = chosen
                }
                editor.present(over: window)
                if editor.page == .userMapping { editor.mappingDatabase = database }
            case "editlogin":
                guard let login = model.logins.first(where: { $0.name == "shop_app" }) else { return }
                let editor = SQLServerLoginEditor(connection: connection, existing: login)
                if let page = defaults.string(forKey: "DBSQLServerAdminPage"),
                   let chosen = SQLServerLoginEditor.Page.allCases.first(where: { $0.rawValue.lowercased() == page.lowercased() }) {
                    editor.page = chosen
                }
                editor.present(over: window)
                if editor.page == .userMapping { editor.mappingDatabase = database }
            default: break
            }
        case "users":
            guard let model = controller.openDatabaseUsers(of: database) else { return }
            if let pane, let chosen = SQLServerDatabaseUsersModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) { model.show(chosen) }
            model.load()
            await settle()
            if sheet == "user" { model.editUser(nil) }
            if sheet == "role" { model.editRole(model.roles.first { $0.name == "order_clerks" }) }
        case "privileges":
            guard let model = controller.openPrivileges(of: .object(sampleSQLServerObject(in: database))) else { return }
            model.load()
            await settle()
            model.selectedPrincipal = "shop_app"
            model.cells["reporting", default: SQLServerPermissionCells()].setGrant("INSERT", true)
        case "serverproperties":
            guard let model = controller.openServerProperties() else { return }
            if let pane, let chosen = SQLServerServerPropertiesModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) {
                model.pane = chosen
            }
            model.load()
            await settle()
            if let memory = model.options.first(where: { $0.name == "max server memory (MB)" }) { model.setText("8192", of: memory) }
        case "databaseproperties":
            guard let model = controller.openDatabaseProperties(of: database) else { return }
            model.load()
            await settle()
            if let pane, let chosen = SQLServerDatabasePropertiesModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) {
                model.pane = chosen
            }
            if model.pane == .options, let recovery = model.properties?.options.first(where: { $0.option == .recoveryModel }) {
                model.setText("SIMPLE", of: recovery)
            }
        case "health":
            guard let model = controller.openTableHealth(of: database) else { return }
            if let pane, let chosen = SQLServerTableHealthModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) { model.show(chosen) }
            await settle()
            switch sheet {
            case "rebuild": model.maintainIndexes()
            case "statistics": SQLServerHealthSheets.updateStatistics(of: sampleSQLServerObject(in: database), connection: connection, over: window)
            case "integrity": SQLServerHealthSheets.checkIntegrity(of: database, connection: connection, over: window)
            case "maintenance":
                let task = TaskDefinition(name: "Maintain \(database)", job: .sqlServerMaintenance(SQLServerMaintenanceTask(connectionID: connection.id, databases: [database])))
                let state = SQLServerMaintenanceTaskEditorState(task: task, model: controller.app.tasks)
                SQLServerSheets.present("Maintenance Task", over: window) { close in SQLServerMaintenanceTaskEditor(state: state, close: close) }
            default: break
            }
        case "errorlog":
            guard let model = controller.openErrorLogs() else { return }
            model.start()
            await settle()
            model.selectedEntry = model.entries.first?.id
        case "report":
            let report = defaults.string(forKey: "DBSQLServerReport").flatMap(SQLServerReport.init(rawValue:)) ?? .serverDashboard
            controller.openReport(report, database: database)
        case "resourcegovernor": controller.openTopology(.resourceGovernor)
        case "alwayson": controller.openTopology(.alwaysOn)
        case "linkedservers":
            guard let model = controller.openTopology(.linkedServers) else { return }
            model.load()
            await settle()
            if let linked = model.linkedServers.first { model.test(linked) }
        case "azure":
            guard let model = controller.openAzureSettings() else { return }
            if let pane, let chosen = SQLServerAzureSettingsModel.Pane.allCases.first(where: { $0.rawValue.lowercased() == pane.lowercased() }) { model.show(chosen) }
            await settle()
            if sheet == "firewall" { model.editRule(nil, databaseLevel: false) }
            if sheet == "scale" { model.scale() }
        default:
            break
        }
    }
}
#endif
