import AppKit
import PuggleDBKit

/// The tools of a MySQL window's own, each a tab of the shared kind `RelationalTabArea.tool`: MySQL's administration
/// (Admin area) and the Aurora cluster view (Aurora area). Each knows its title, symbol and identity, so the menus, the
/// launch options and the self-tests open the same tab (`MySQLWorkspaceModel.openTool`). The consoles, tables,
/// structures, definitions, diagrams and plans are the shared areas' tabs.
enum MySQLToolKind: String, CaseIterable, Identifiable {
    /// Server Status: the server's counters and charts (`SHOW GLOBAL STATUS`), and its memory and connections.
    case serverStatus
    /// Processes: what each connection is running (`performance_schema.processlist`), with Kill Query and Kill Connection.
    case processes
    /// Locks: who waits on whom (`performance_schema.data_lock_waits`, `sys.innodb_lock_waits`).
    case locks
    /// Server Variables: the global and session variables, and what Aurora sets only in parameter groups.
    case variables
    /// InnoDB Status: `SHOW ENGINE INNODB STATUS`, in sections.
    case innoDBStatus
    /// Top Queries: the statements that took the longest (`performance_schema.events_statements_summary_by_digest`).
    case topQueries
    /// Server Logs: the error log (`performance_schema.error_log`) and the slow query log.
    case logs
    /// Accounts and Roles: the server's users and roles, and their global privileges.
    case accounts
    /// Privileges: who may do what to a database (one tab per database).
    case privileges
    /// Table Health: a database's tables' sizes, free space and indexes (one tab per database).
    case tableHealth
    /// Database Properties: a database's character set, collation and options (one tab per database).
    case databaseProperties
    /// The Aurora cluster: its writer and readers, lag and CPU, endpoints, serverless capacity and instances, with
    /// failover and reboot (only for Aurora).
    case auroraCluster

    var id: Self { self }

    /// The tab's name.
    var title: String {
        switch self {
        case .serverStatus: "Server Status"
        case .processes: "Processes"
        case .locks: "Locks"
        case .variables: "Server Variables"
        case .innoDBStatus: "InnoDB Status"
        case .topQueries: "Top Queries"
        case .logs: "Server Logs"
        case .accounts: "Accounts and Roles"
        case .privileges: "Privileges"
        case .tableHealth: "Table Health"
        case .databaseProperties: "Database Properties"
        case .auroraCluster: "Aurora Cluster"
        }
    }

    /// The tab's SF Symbol.
    var symbol: String {
        switch self {
        case .serverStatus: "gauge.with.dots.needle.33percent"
        case .processes: "bolt.horizontal"
        case .locks: "lock"
        case .variables: "slider.horizontal.3"
        case .innoDBStatus: "internaldrive"
        case .topQueries: "chart.bar.xaxis"
        case .logs: "doc.text.magnifyingglass"
        case .accounts: "person.2"
        case .privileges: "key"
        case .tableHealth: "stethoscope"
        case .databaseProperties: "cylinder"
        case .auroraCluster: "server.rack"
        }
    }

    /// Whether the tool works on one database (one tab for each), rather than the whole server.
    var isDatabaseTool: Bool { self == .privileges || self == .tableHealth || self == .databaseProperties }

    /// Whether the tool is Aurora's own, offered only when the server is Aurora.
    var isAuroraOnly: Bool { self == .auroraCluster }

    /// What its tab shows, so asking again brings it forward (`RelationalTabModel.tabIdentity`): "mysql.processes", one
    /// per database "mysql.privileges:pugshop", and "aurora.cluster".
    func identity(database: String? = nil) -> String {
        let base = self == .auroraCluster ? "aurora.cluster" : "mysql." + rawValue
        guard isDatabaseTool, let database, !database.isEmpty else { return base }
        return base + ":" + database
    }

    /// The tool a launch option or a self-test names: its raw value or its tab's title, in any case ("processes",
    /// "innodbstatus", "Server Status").
    static func named(_ name: String) -> MySQLToolKind? {
        let wanted = name.lowercased().filter { !$0.isWhitespace }
        return allCases.first { $0.rawValue.lowercased() == wanted || $0.title.lowercased().filter { !$0.isWhitespace } == wanted }
    }
}

extension MySQLWorkspaceModel {
    /// Opens one of the window's own tools on a connection (on a database, for a database tool), or brings forward the
    /// tab already showing it. `make` makes the model when there's none; its `tabIdentity` must be
    /// `kind.identity(database:)`.
    @discardableResult
    func openTool<Model: RelationalTabModel>(_ kind: MySQLToolKind, in connection: RelationalOpenConnection, database: String? = nil,
                                             make: () -> Model) -> Model? {
        guard let workspace else { return nil }
        return workspace.openTool(kind.identity(database: database), in: connection, make: make)
    }

    /// The tab showing one of the window's own tools on a connection, if one is open.
    func toolTab(_ kind: MySQLToolKind, in connection: RelationalOpenConnection, database: String? = nil) -> RelationalTab? {
        workspace?.tab(kind.identity(database: database), in: connection)
    }
}
