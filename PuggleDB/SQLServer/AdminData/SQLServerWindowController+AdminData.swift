import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL Server window's commands for keeping data safe and the server's jobs (AdminData area): Back Up Database…,
/// Restore Database… and Backup History; Database Tasks ▸ Take Offline, Bring Online, Detach…, Attach… and Shrink…;
/// SQL Server Agent, Extended Events, the Query Profiler (sharing the other windows' selector) and Query Store. Each
/// opens a tab of its own (`RelationalWorkspaceModel.openTool`) or a sheet that shows its T-SQL. Until the AdminData
/// area builds them, they're disabled.
extension SQLServerWindowController {
    /// Whether a data command can run now; nil for a command that isn't the area's.
    func canPerformAdminDataCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(backUpDatabase(_:)), #selector(restoreDatabase(_:)), #selector(showBackupHistory(_:)), #selector(takeDatabaseOffline(_:)),
             #selector(bringDatabaseOnline(_:)), #selector(detachDatabase(_:)), #selector(attachDatabase(_:)), #selector(shrinkDatabase(_:)),
             #selector(showAgent(_:)), #selector(showExtendedEvents(_:)), #selector(showQueryProfiler(_:)), #selector(showQueryStore(_:)):
            return false
        default:
            return nil
        }
    }

    /// Sets a data command's item's title just before it shows. The title starts as the menu bar's
    /// (`MenuBuilder.followedTitle`).
    func updateAdminDataItem(_ menuItem: NSMenuItem) {}

    // MARK: Backups

    /// Connection ▸ Back Up Database…: the selected database backed up, full, differential or log.
    @objc func backUpDatabase(_ sender: Any?) {}

    /// Connection ▸ Restore Database…: a restore plan from the server's history or backup files, to a point in time.
    @objc func restoreDatabase(_ sender: Any?) {}

    /// Connection ▸ Backup History: the selected database's backups and restores.
    @objc func showBackupHistory(_ sender: Any?) {}

    // MARK: Database tasks

    /// Connection ▸ Database Tasks ▸ Take Offline.
    @objc func takeDatabaseOffline(_ sender: Any?) {}

    /// Connection ▸ Database Tasks ▸ Bring Online.
    @objc func bringDatabaseOnline(_ sender: Any?) {}

    /// Connection ▸ Database Tasks ▸ Detach….
    @objc func detachDatabase(_ sender: Any?) {}

    /// Connection ▸ Database Tasks ▸ Attach…: a database's files on the server, attached.
    @objc func attachDatabase(_ sender: Any?) {}

    /// Connection ▸ Database Tasks ▸ Shrink…: the selected database or its files, made smaller.
    @objc func shrinkDatabase(_ sender: Any?) {}

    // MARK: Jobs, events and Query Store

    /// Connection ▸ SQL Server Agent: jobs, their activity and history, alerts, operators, proxies and the Agent's log.
    @objc func showAgent(_ sender: Any?) {}

    /// Connection ▸ Extended Events: the server's (or, on Azure SQL Database, the database's) event sessions.
    @objc func showExtendedEvents(_ sender: Any?) {}

    /// Connection ▸ Query Profiler: the statements the server runs, as they run, through an event session of PuggleDB's
    /// own.
    @objc func showQueryProfiler(_ sender: Any?) {}

    /// Connection ▸ Query Store: the selected database's Query Store, its reports and plans.
    @objc func showQueryStore(_ sender: Any?) {}

    // MARK: Closing, disconnecting and quitting

    /// Before the window closes: a running event session or Query Profiler asks first. False when it asked (it closes
    /// the window itself once answered).
    func adminDataAllowsClose(_ sender: NSWindow) -> Bool { true }

    /// Before a connection disconnects: what runs on it asks first, then `disconnect` goes ahead.
    func adminDataAllowsDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        disconnect()
    }

    /// Asks before PuggleDB quits with an event session or Query Profiler running. Nil when none is.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? { nil }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the AdminData area offers.
    var adminDataPanels: [RelationalPanel] { [] }

    /// Menu items the AdminData area adds beyond the menu bar's own (they go at the end of their menus: the Tools menu
    /// for a tool's actions, such as Start Job or Stop Session).
    static var adminDataMenuItems: [MenuBuilder.Extra] { [] }

    /// Toolbar buttons the AdminData area adds.
    var adminDataToolbarButtons: [RelationalToolbarButton] { [] }
}
