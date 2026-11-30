import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL Server window's commands for looking after the server (AdminServer area): Server Status (⌥⌘S) with its
/// processes and locks, Server Properties and Database Properties, Security (logins, server roles, credentials,
/// audits), Users and Roles, Privileges, Table Health with Rebuild Indexes…, Update Statistics… and Check Integrity…,
/// Error Logs, Reports ▸ (see `reportEntries`), Resource Governor, Always On, Linked Servers and, on Azure SQL
/// Database, Azure Settings. Server Status, Server Activity, Locks, Server Settings, Privileges and Table Health share
/// PostgreSQL's selectors. The toolbar's Status and Activity buttons are the area's too. Each opens a tab of its own
/// (`RelationalWorkspaceModel.openTool`) or a sheet. Until the AdminServer area builds them, they're disabled.
extension SQLServerWindowController {
    /// Reports ▸, in its order: each item's `representedObject` is the report's ID, which `showReport` reads; the
    /// database's reports come after the server's.
    static let reportEntries: [(id: String, title: String, isDatabaseReport: Bool)] = [
        ("serverDashboard", "Server Dashboard", false), ("memoryConsumption", "Memory Consumption", false),
        ("blockingTransactions", "All Blocking Transactions", false), ("transactionsByAge", "Top Transactions by Age", false),
        ("queriesByCPU", "Top Queries by Average CPU Time", false), ("queriesByIO", "Top Queries by Average IO", false),
        ("objectExecution", "Object Execution Statistics", false), ("schemaChanges", "Schema Changes History", false),
        ("missingIndexes", "Missing Indexes", false),
        ("diskUsage", "Disk Usage", true), ("diskUsageByTable", "Disk Usage by Top Tables", true), ("indexUsage", "Index Usage Statistics", true),
        ("indexPhysical", "Index Physical Statistics", true), ("backupEvents", "Backup and Restore Events", true),
        ("consistencyHistory", "Database Consistency History", true),
    ]

    /// Whether a server command can run now; nil for a command that isn't the area's.
    func canPerformAdminServerCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showServerStatus(_:)), #selector(showServerActivity(_:)), #selector(showServerLocks(_:)), #selector(showServerSettings(_:)),
             #selector(showDatabaseProperties(_:)), #selector(showSecurity(_:)), #selector(showDatabaseUsers(_:)), #selector(showPrivileges(_:)),
             #selector(showTableHealth(_:)), #selector(rebuildIndexes(_:)), #selector(updateStatistics(_:)), #selector(checkDatabaseIntegrity(_:)),
             #selector(showErrorLogs(_:)), #selector(showReport(_:)), #selector(showResourceGovernor(_:)), #selector(showAlwaysOn(_:)),
             #selector(showLinkedServers(_:)), #selector(showAzureSettings(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a server command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateAdminServerItem(_ menuItem: NSMenuItem) {}

    // MARK: Server Status

    /// Connection ▸ Server Status (⌥⌘S): charts, processes, waits, file I/O, expensive queries and locks.
    @objc func showServerStatus(_ sender: Any?) {}

    /// Connection ▸ Server Activity: Server Status on its processes, with the blocking tree.
    @objc func showServerActivity(_ sender: Any?) {}

    /// Connection ▸ Locks: Server Status on its locks.
    @objc func showServerLocks(_ sender: Any?) {}

    // MARK: Properties

    /// Connection ▸ Server Properties: the server's configuration, with what needs a restart.
    @objc func showServerSettings(_ sender: Any?) {}

    /// Connection ▸ Database Properties: the selected database's options, files and filegroups.
    @objc func showDatabaseProperties(_ sender: Any?) {}

    // MARK: Security

    /// Connection ▸ Security: logins, server roles, credentials and audits.
    @objc func showSecurity(_ sender: Any?) {}

    /// Connection ▸ Users and Roles: the selected database's users, roles, application roles and schemas.
    @objc func showDatabaseUsers(_ sender: Any?) {}

    /// Connection ▸ Privileges: who may do what to the selected object, schema or database.
    @objc func showPrivileges(_ sender: Any?) {}

    // MARK: Health

    /// Connection ▸ Table Health: index fragmentation, statistics, unused and missing indexes.
    @objc func showTableHealth(_ sender: Any?) {}

    /// Table ▸ Rebuild Indexes…: the selected table's indexes rebuilt or reorganized, as their fragmentation says.
    @objc func rebuildIndexes(_ sender: Any?) {}

    /// Table ▸ Update Statistics…: the selected table's statistics read again.
    @objc func updateStatistics(_ sender: Any?) {}

    /// Connection ▸ Database Tasks ▸ Check Integrity…: DBCC CHECKDB on the selected database, and its history.
    @objc func checkDatabaseIntegrity(_ sender: Any?) {}

    // MARK: Logs and reports

    /// Connection ▸ Error Logs: the server's error logs, newest first, searched on the server.
    @objc func showErrorLogs(_ sender: Any?) {}

    /// Connection ▸ Reports ▸ (the report's ID is the item's `representedObject`, see `reportEntries`).
    @objc func showReport(_ sender: Any?) {}

    // MARK: The rest of the server

    /// Connection ▸ Resource Governor: its pools, workload groups and classifier, read-only.
    @objc func showResourceGovernor(_ sender: Any?) {}

    /// Connection ▸ Always On: availability groups, replicas and databases, read-only.
    @objc func showAlwaysOn(_ sender: Any?) {}

    /// Connection ▸ Linked Servers: the server's linked servers, with Test Connection.
    @objc func showLinkedServers(_ sender: Any?) {}

    /// Connection ▸ Azure Settings: an Azure SQL Database's firewall rules, resource use, service objective, automatic
    /// tuning, geo-replication and copies.
    @objc func showAzureSettings(_ sender: Any?) {}

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the AdminServer area offers.
    var adminServerPanels: [RelationalPanel] { [] }

    /// Menu items the AdminServer area adds beyond the menu bar's own (they go at the end of their menus: the Tools
    /// menu for a tool's actions, such as Kill Process…).
    static var adminServerMenuItems: [MenuBuilder.Extra] { [] }

    /// The toolbar's Status and Activity buttons.
    var adminServerToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("Activity"), label: "Activity", symbol: "bolt.horizontal",
                                    toolTip: "What the Server’s Processes Are Running", action: #selector(showServerActivity(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("ServerStatus"), label: "Status", symbol: "gauge.with.dots.needle.33percent",
                                    toolTip: "Server Status (⌥⌘S)", action: #selector(showServerStatus(_:))),
        ]
    }
}
