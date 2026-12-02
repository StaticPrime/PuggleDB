import AppKit
import PuggleDBKit

/// The MySQL window's commands for looking after the server (Admin area), each opening a tool tab of its own
/// (`MySQLWorkspaceModel.openTool`, `MySQLToolKind`) or a sheet that shows its SQL:
/// - Connection ▸ Server Status (⌥⌘S), Processes, Locks, Server Variables, InnoDB Status, Top Queries, Server Logs;
/// - Connection ▸ Database Properties, Accounts and Roles, Privileges, Table Health;
/// - Table ▸ Analyze Table…, Optimize Table…, Check Table….
///
/// Server Status, Processes (the Server Activity selector), Locks, Server Variables (Server Settings), Database
/// Properties, Accounts and Roles (Security), Privileges, Table Health and Server Logs (Error Logs) share the other
/// kinds' selectors, so one menu item serves every window; the menu bar names them in MySQL's words. The toolbar's
/// Status and Processes buttons are the area's too. When Aurora refuses something (`SET GLOBAL`, `KILL` of another
/// account's thread), the tools say what to do instead (the cluster's parameter group, `mysql.rds_kill`). Until the area
/// builds them, they're disabled.
extension MySQLWindowController {
    /// Whether an administration command can run now; nil for a command that isn't the area's.
    func canPerformAdminCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showServerStatus(_:)), #selector(showServerActivity(_:)), #selector(showServerLocks(_:)), #selector(showServerSettings(_:)),
             #selector(showInnoDBStatus(_:)), #selector(showTopQueries(_:)), #selector(showErrorLogs(_:)), #selector(showDatabaseProperties(_:)),
             #selector(showSecurity(_:)), #selector(showPrivileges(_:)), #selector(showTableHealth(_:)), #selector(analyzeTables(_:)),
             #selector(optimizeTables(_:)), #selector(checkTables(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets an administration command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateAdminItem(_ menuItem: NSMenuItem) {}

    // MARK: The server

    /// Connection ▸ Server Status (⌥⌘S): the server's counters and charts, its connections and memory.
    @objc func showServerStatus(_ sender: Any?) {}

    /// Connection ▸ Processes: what each connection is running, with Kill Query and Kill Connection (on Aurora through
    /// `mysql.rds_kill_query` and `mysql.rds_kill`).
    @objc func showServerActivity(_ sender: Any?) {}

    /// Connection ▸ Locks: who waits on whom, and what they hold.
    @objc func showServerLocks(_ sender: Any?) {}

    /// Connection ▸ Server Variables: the global and session variables. Aurora sets its global ones only in the
    /// cluster's parameter groups, which the tool says.
    @objc func showServerSettings(_ sender: Any?) {}

    /// Connection ▸ InnoDB Status: `SHOW ENGINE INNODB STATUS`, in its sections.
    @objc func showInnoDBStatus(_ sender: Any?) {}

    /// Connection ▸ Top Queries: the statements that took the longest, from the Performance Schema's digests.
    @objc func showTopQueries(_ sender: Any?) {}

    /// Connection ▸ Server Logs: the error log and the slow query log.
    @objc func showErrorLogs(_ sender: Any?) {}

    // MARK: Databases, accounts and tables

    /// Connection ▸ Database Properties: the selected database's character set, collation and options.
    @objc func showDatabaseProperties(_ sender: Any?) {}

    /// Connection ▸ Accounts and Roles: the server's users and roles, their global privileges and passwords.
    @objc func showSecurity(_ sender: Any?) {}

    /// Connection ▸ Privileges: who may do what to the selected database or object.
    @objc func showPrivileges(_ sender: Any?) {}

    /// Connection ▸ Table Health: the selected database's tables' sizes, free space, fragmentation and unused indexes.
    @objc func showTableHealth(_ sender: Any?) {}

    /// Table ▸ Analyze Table…: `ANALYZE TABLE` on the selected tables, their key distribution read again.
    @objc func analyzeTables(_ sender: Any?) {}

    /// Table ▸ Optimize Table…: `OPTIMIZE TABLE` on the selected tables, rebuilt to reclaim free space.
    @objc func optimizeTables(_ sender: Any?) {}

    /// Table ▸ Check Table…: `CHECK TABLE` on the selected tables, with what it finds.
    @objc func checkTables(_ sender: Any?) {}

    // MARK: Closing

    /// The administration tools' questions before the window closes: true to go on closing, false when one asked (and
    /// closes the window itself once answered). Nothing to ask yet.
    func adminAllowsClose(_ sender: NSWindow) -> Bool { true }

    /// The administration tools' questions before a connection disconnects; `disconnect` goes ahead once answered.
    func adminAllowsDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    /// The administration tools' question before PuggleDB quits (see `MySQLWindowController.confirmQuitting`): nil when
    /// there's nothing to ask, `.terminateCancel` to stay open.
    static func confirmAdminQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the Admin area offers.
    var adminPanels: [RelationalPanel] { [] }

    /// Menu items the Admin area adds beyond the menu bar's own (at the end of their menus: the Tools menu for a tool's
    /// actions, such as Kill Connection…).
    static var adminMenuItems: [MenuBuilder.Extra] { [] }

    /// The toolbar's Processes and Status buttons.
    var adminToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("MySQLProcesses"), label: "Processes", symbol: MySQLToolKind.processes.symbol,
                                    toolTip: "What the Server’s Connections Are Running", action: #selector(showServerActivity(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("MySQLServerStatus"), label: "Status", symbol: MySQLToolKind.serverStatus.symbol,
                                    toolTip: "Server Status (⌥⌘S)", action: #selector(showServerStatus(_:))),
        ]
    }
}
