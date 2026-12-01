import AppKit
import PuggleDBKit
import SwiftUI

/// The SQL Server window's commands for keeping data safe and the server's jobs (AdminData area): Back Up Database…,
/// Restore Database… and Backup History; Database Tasks ▸ Take Offline, Bring Online, Detach…, Attach… and Shrink…;
/// SQL Server Agent, Extended Events, the Query Profiler (sharing the other windows' selector) and Query Store. Each
/// opens a tab of its own (`RelationalWorkspaceModel.openTool`) or a sheet that shows its T-SQL. The tools' own actions
/// (Start Job, Start Session, Force Plan…) are in the Tools menu, for the tab in front; the Query Profiler answers the
/// Tools menu's Start, Pause, Stop and Clear Profiler and Save Profiler Log….
extension SQLServerWindowController {
    /// Whether a data command can run now; nil for a command that isn't the area's.
    func canPerformAdminDataCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(backUpDatabase(_:)):
            guard let connection = dataConnection, let database = selectedDatabase, !connection.isReadOnly, !connection.isAzureSQLDatabase else { return false }
            return database.caseInsensitiveCompare("tempdb") != .orderedSame && isOnline(database, in: connection)
        case #selector(restoreDatabase(_:)):
            guard let connection = dataConnection else { return false }
            return !connection.isReadOnly && !connection.isAzureSQLDatabase
        case #selector(showBackupHistory(_:)):
            return dataConnection != nil && selectedDatabase != nil
        case #selector(takeDatabaseOffline(_:)), #selector(bringDatabaseOnline(_:)):
            guard let connection = dataConnection, let server = connection.sqlServerInfo, let database = selectedDatabase, !connection.isReadOnly,
                  SQLServerDatabaseTasks.offlineProblem(database, server: server) == nil else { return false }
            let online = isOnline(database, in: connection)
            return action == #selector(takeDatabaseOffline(_:)) ? online : connection.database(database)?.state.uppercased() == "OFFLINE"
        case #selector(detachDatabase(_:)):
            guard let connection = dataConnection, let server = connection.sqlServerInfo, let database = selectedDatabase, !connection.isReadOnly else { return false }
            return SQLServerDatabaseTasks.detachProblem(server: server) == nil && connection.database(database)?.isSystem == false
        case #selector(attachDatabase(_:)):
            guard let connection = dataConnection, let server = connection.sqlServerInfo, !connection.isReadOnly else { return false }
            return SQLServerDatabaseTasks.detachProblem(server: server) == nil
        case #selector(shrinkDatabase(_:)):
            guard let connection = dataConnection, let database = selectedDatabase, !connection.isReadOnly else { return false }
            return isOnline(database, in: connection)
        case #selector(showAgent(_:)):
            guard let server = dataConnection?.sqlServerInfo else { return false }
            return SQLServerAgent.unavailableReason(server: server) == nil
        case #selector(showExtendedEvents(_:)):
            return dataConnection != nil
        case #selector(showQueryProfiler(_:)):
            guard let connection = dataConnection else { return false }
            return !connection.isReadOnly
        case #selector(showQueryStore(_:)):
            guard let connection = dataConnection, let database = selectedDatabase else { return false }
            return !["master", "tempdb"].contains(database.lowercased()) && isOnline(database, in: connection)
        case #selector(newAgentJob(_:)), #selector(startAgentJob(_:)), #selector(stopAgentJob(_:)), #selector(toggleAgentJob(_:)), #selector(showAgentJobHistory(_:)):
            return selectedAgentTab?.canPerform(action) ?? false
        case #selector(newEventSession(_:)), #selector(startEventSession(_:)), #selector(stopEventSession(_:)), #selector(watchEventSession(_:)):
            return selectedEventsTab?.canPerform(action) ?? false
        case #selector(startProfiler(_:)), #selector(pauseProfiler(_:)), #selector(stopProfiler(_:)), #selector(clearProfiler(_:)), #selector(saveProfilerLog(_:)):
            return selectedProfilerTab?.canPerform(action) ?? false
        case #selector(showQueryStoreSettings(_:)), #selector(forceQueryStorePlan(_:)), #selector(unforceQueryStorePlan(_:)):
            return selectedQueryStoreTab?.canPerform(action) ?? false
        default:
            return nil
        }
    }

    /// Sets a data command's item's title just before it shows: Enable Job or Disable Job, Start or Resume Profiler. The
    /// title starts as the menu bar's (`MenuBuilder.followedTitle`).
    func updateAdminDataItem(_ menuItem: NSMenuItem) {
        switch menuItem.action {
        case #selector(toggleAgentJob(_:)):
            menuItem.title = selectedAgentTab?.selectedJob?.isEnabled == false ? "Enable Job" : "Disable Job"
        case #selector(startProfiler(_:)):
            if selectedProfilerTab?.state == .paused { menuItem.title = "Resume Profiler" }
        default:
            break
        }
    }

    /// The selected connection, when it's a connected SQL Server one.
    private var dataConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.sqlServerSession != nil else { return nil }
        return connection
    }

    /// Whether a database is online (or its state isn't known, for a database the list hasn't caught up with).
    private func isOnline(_ database: String, in connection: RelationalOpenConnection) -> Bool {
        guard let state = connection.database(database)?.state, !state.isEmpty else { return true }
        return state.uppercased() == "ONLINE"
    }

    private var selectedAgentTab: SQLServerAgentTabModel? { workspace.selectedTab?.model as? SQLServerAgentTabModel }
    private var selectedEventsTab: SQLServerEventsTabModel? { workspace.selectedTab?.model as? SQLServerEventsTabModel }
    private var selectedProfilerTab: SQLServerProfilerTabModel? { workspace.selectedTab?.model as? SQLServerProfilerTabModel }
    private var selectedQueryStoreTab: SQLServerQueryStoreTabModel? { workspace.selectedTab?.model as? SQLServerQueryStoreTabModel }

    // MARK: Backups

    /// Connection ▸ Back Up Database…: the selected database backed up, full, differential or log.
    @objc func backUpDatabase(_ sender: Any?) {
        guard canPerform(#selector(backUpDatabase(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        SQLServerBackupSheetModel.present(connection: connection, database: database, controller: self)
    }

    /// Connection ▸ Restore Database…: a restore plan from the server's history or backup files, to a point in time.
    @objc func restoreDatabase(_ sender: Any?) {
        guard canPerform(#selector(restoreDatabase(_:))), let connection = dataConnection else { return }
        let database = selectedDatabase ?? connection.initialDatabase
        SQLServerRestoreSheetModel.present(connection: connection, database: database, controller: self)
    }

    /// Connection ▸ Backup History: the selected database's backups and restores.
    @objc func showBackupHistory(_ sender: Any?) {
        guard let connection = dataConnection, let database = selectedDatabase else { return }
        openBackupHistory(of: database, in: connection)
    }

    /// Opens (or brings forward) a database's Backup History tab.
    @discardableResult
    func openBackupHistory(of database: String, in connection: RelationalOpenConnection) -> SQLServerBackupHistoryTabModel {
        workspace.openTool(SQLServerBackupHistoryTabModel.identity(database), in: connection) {
            SQLServerBackupHistoryTabModel(connection: connection, database: database, controller: self)
        }
    }

    // MARK: Database tasks

    /// Connection ▸ Database Tasks ▸ Take Offline.
    @objc func takeDatabaseOffline(_ sender: Any?) {
        guard canPerform(#selector(takeDatabaseOffline(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        SQLServerDatabaseTaskSheets.takeOffline(database, connection: connection, controller: self)
    }

    /// Connection ▸ Database Tasks ▸ Bring Online.
    @objc func bringDatabaseOnline(_ sender: Any?) {
        guard canPerform(#selector(bringDatabaseOnline(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        SQLServerDatabaseTaskSheets.bringOnline(database, connection: connection, controller: self)
    }

    /// Connection ▸ Database Tasks ▸ Detach….
    @objc func detachDatabase(_ sender: Any?) {
        guard canPerform(#selector(detachDatabase(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        SQLServerDatabaseTaskSheets.detach(database, connection: connection, controller: self)
    }

    /// Connection ▸ Database Tasks ▸ Attach…: a database's files on the server, attached.
    @objc func attachDatabase(_ sender: Any?) {
        guard canPerform(#selector(attachDatabase(_:))), let connection = dataConnection else { return }
        SQLServerAttachSheetModel.present(connection: connection, controller: self)
    }

    /// Connection ▸ Database Tasks ▸ Shrink…: the selected database or its files, made smaller.
    @objc func shrinkDatabase(_ sender: Any?) {
        guard canPerform(#selector(shrinkDatabase(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        SQLServerShrinkSheetModel.present(database: database, connection: connection, controller: self)
    }

    // MARK: Jobs, events and Query Store

    /// Connection ▸ SQL Server Agent: jobs, their activity and history, alerts, operators, proxies and the Agent's log.
    /// With a job, an alert, an operator, a proxy or one of Agent's logs selected in the explorer, the tab shows it.
    @objc func showAgent(_ sender: Any?) {
        guard canPerform(#selector(showAgent(_:))), let connection = dataConnection else { return }
        let model = workspace.openTool(SQLServerAgentTabModel.identity, in: connection) { SQLServerAgentTabModel(connection: connection, controller: self) }
        if let node = workspace.treeSelection?.node, workspace.treeSelection?.connectionID == connection.id { model.show(node) }
    }

    /// Connection ▸ Extended Events: the server's (or, on Azure SQL Database, the database's) event sessions; with a
    /// session selected in the explorer, that one.
    @objc func showExtendedEvents(_ sender: Any?) {
        guard let connection = dataConnection else { return }
        let scope = SQLServerXEScope.default(for: connection.sqlServerInfo ?? SQLServerServerInfoBlank.server)
        let database = scope == .database ? (selectedDatabase ?? connection.initialDatabase) : nil
        let model = workspace.openTool(SQLServerEventsTabModel.identity(database: database), in: connection) {
            SQLServerEventsTabModel(connection: connection, database: database, controller: self)
        }
        if let node = workspace.treeSelection?.node, node.kind == "eventSession" || node.kind == "xeSession", let name = node.values["name"] ?? node.target?.name {
            model.select(name)
        }
    }

    /// Connection ▸ Query Profiler: the statements the server runs, as they run, through an event session of PuggleDB's
    /// own.
    @objc func showQueryProfiler(_ sender: Any?) {
        guard canPerform(#selector(showQueryProfiler(_:))), let connection = dataConnection else { return }
        workspace.openTool(SQLServerProfilerTabModel.identity, in: connection) { SQLServerProfilerTabModel(connection: connection, controller: self) }
    }

    /// Connection ▸ Query Store: the selected database's Query Store, its reports and plans; with one of the explorer's
    /// Query Store reports selected, that report.
    @objc func showQueryStore(_ sender: Any?) {
        guard canPerform(#selector(showQueryStore(_:))), let connection = dataConnection, let database = selectedDatabase else { return }
        let model = workspace.openTool(SQLServerQueryStoreTabModel.identity(database), in: connection) {
            SQLServerQueryStoreTabModel(connection: connection, database: database, controller: self)
        }
        if let node = workspace.treeSelection?.node, node.kind == "queryStoreReport", let key = node.values["report"],
           let report = SQLServerQueryStoreTabModel.Report(explorerKey: key) {
            model.report = report
        }
    }

    // MARK: The tools' actions (Tools menu)

    /// Tools ▸ New Job…: a new SQL Server Agent job, in the job sheet.
    @objc func newAgentJob(_ sender: Any?) { selectedAgentTab?.newJob() }

    /// Tools ▸ Start Job: the selected job, now.
    @objc func startAgentJob(_ sender: Any?) { selectedAgentTab?.startSelectedJob() }

    /// Tools ▸ Stop Job: the selected running job, stopped.
    @objc func stopAgentJob(_ sender: Any?) { selectedAgentTab?.stopSelectedJob() }

    /// Tools ▸ Enable Job or Disable Job.
    @objc func toggleAgentJob(_ sender: Any?) { selectedAgentTab?.toggleSelectedJob() }

    /// Tools ▸ Job History: the selected job's runs.
    @objc func showAgentJobHistory(_ sender: Any?) { selectedAgentTab?.showHistoryOfSelectedJob() }

    /// Tools ▸ New Event Session…: a new Extended Events session, from a template or from scratch.
    @objc func newEventSession(_ sender: Any?) { selectedEventsTab?.newSession() }

    /// Tools ▸ Start Session.
    @objc func startEventSession(_ sender: Any?) { selectedEventsTab?.setSelectedRunning(true) }

    /// Tools ▸ Stop Session.
    @objc func stopEventSession(_ sender: Any?) { selectedEventsTab?.setSelectedRunning(false) }

    /// Tools ▸ Watch Live Data: the selected session's events as they come, in a tab of their own.
    @objc func watchEventSession(_ sender: Any?) { selectedEventsTab?.watchSelected() }

    /// Tools ▸ Start Profiler (or Resume Profiler): the Query Profiler in front starts reading.
    @objc func startProfiler(_ sender: Any?) { selectedProfilerTab?.start() }

    /// Tools ▸ Pause Profiler: it stops reading, keeping its session.
    @objc func pauseProfiler(_ sender: Any?) { selectedProfilerTab?.pause() }

    /// Tools ▸ Stop Profiler: its session is dropped.
    @objc func stopProfiler(_ sender: Any?) { selectedProfilerTab?.stop() }

    /// Tools ▸ Clear Profiler: the events shown, cleared.
    @objc func clearProfiler(_ sender: Any?) { selectedProfilerTab?.clear() }

    /// Tools ▸ Save Profiler Log…: the events shown, as a CSV file.
    @objc func saveProfilerLog(_ sender: Any?) { selectedProfilerTab?.saveLog() }

    /// Tools ▸ Query Store Settings…: the Query Store in front's settings sheet.
    @objc func showQueryStoreSettings(_ sender: Any?) { selectedQueryStoreTab?.editSettings() }

    /// Tools ▸ Force Plan: the selected plan, forced for its query.
    @objc func forceQueryStorePlan(_ sender: Any?) { selectedQueryStoreTab?.forceSelectedPlan() }

    /// Tools ▸ Unforce Plan.
    @objc func unforceQueryStorePlan(_ sender: Any?) { selectedQueryStoreTab?.unforceSelectedPlan() }

    // MARK: Closing, disconnecting and quitting

    /// Before the window closes: a running Query Profiler asks first (closing drops its session, and its events go). False
    /// when it asked (it closes the window itself once answered).
    func adminDataAllowsClose(_ sender: NSWindow) -> Bool {
        let running = runningProfilers(on: nil)
        guard !running.isEmpty else { return true }
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return true }
        #endif
        Task {
            guard await ask("Stop the Query Profiler?", "Closing the window stops it and drops its event session from the server; the events it showed go too.",
                            action: "Stop and Close", over: presentingWindow) else { return }
            for profiler in running { profiler.stop() }
            sender.performClose(nil)
        }
        return false
    }

    /// Before a connection disconnects: a Query Profiler running on it asks first, then `disconnect` goes ahead.
    func adminDataAllowsDisconnecting(_ connection: RelationalOpenConnection, then disconnect: @escaping () -> Void) {
        let running = runningProfilers(on: connection)
        #if DEBUG
        if DebugLaunchOptions.isAutomated {
            disconnect()
            return
        }
        #endif
        guard !running.isEmpty else { return disconnect() }
        Task {
            guard await ask("Stop the Query Profiler?", "Disconnecting stops it and drops its event session from the server.", action: "Stop and Disconnect",
                            over: presentingWindow) else { return }
            for profiler in running { profiler.stop() }
            disconnect()
        }
    }

    /// The Query Profilers running in this window (on one connection, when it's given).
    private func runningProfilers(on connection: RelationalOpenConnection?) -> [SQLServerProfilerTabModel] {
        workspace.tabs.compactMap { $0.model as? SQLServerProfilerTabModel }
            .filter { $0.state == .running && (connection == nil || $0.connection === connection) }
    }

    /// Asks before PuggleDB quits with a Query Profiler running. Nil when none is.
    static func confirmQuitting(_ app: AppModel) -> NSApplication.TerminateReply? {
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return nil }
        #endif
        let running = app.sqlServerWindows.flatMap { $0.runningProfilers(on: nil) }
        guard !running.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = "Stop the Query Profiler?"
        alert.informativeText = "Quitting stops it and drops its event session from the server."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        for profiler in running { profiler.stop() }
        return .terminateNow
    }

    // MARK: What the area adds to the window

    /// The inspector panes and drawer panels the AdminData area offers.
    var adminDataPanels: [RelationalPanel] { [] }

    /// Menu items the AdminData area adds beyond the menu bar's own, at the end of the Tools menu: the SQL Server Agent
    /// tab's job actions, the Extended Events tab's session actions and the Query Store tab's plan actions.
    static var adminDataMenuItems: [MenuBuilder.Extra] {
        typealias S = SQLServerWindowController
        let items: [NSMenuItem] = [
            MenuBuilder.item("New Job…", #selector(S.newAgentJob(_:)), symbol: "clock.arrow.2.circlepath"),
            MenuBuilder.item("Start Job", #selector(S.startAgentJob(_:))),
            MenuBuilder.item("Stop Job", #selector(S.stopAgentJob(_:))),
            MenuBuilder.item("Disable Job", #selector(S.toggleAgentJob(_:))),
            MenuBuilder.item("Job History", #selector(S.showAgentJobHistory(_:))),
            .separator(),
            MenuBuilder.item("New Event Session…", #selector(S.newEventSession(_:)), symbol: "waveform.path.ecg"),
            MenuBuilder.item("Start Session", #selector(S.startEventSession(_:))),
            MenuBuilder.item("Stop Session", #selector(S.stopEventSession(_:))),
            MenuBuilder.item("Watch Live Data", #selector(S.watchEventSession(_:))),
            .separator(),
            MenuBuilder.item("Query Store Settings…", #selector(S.showQueryStoreSettings(_:)), symbol: "chart.bar.xaxis"),
            MenuBuilder.item("Force Plan", #selector(S.forceQueryStorePlan(_:))),
            MenuBuilder.item("Unforce Plan", #selector(S.unforceQueryStorePlan(_:))),
        ]
        return items.map { MenuBuilder.Extra(menu: .tools, item: $0) }
    }

    /// Toolbar buttons the AdminData area adds.
    var adminDataToolbarButtons: [RelationalToolbarButton] { [] }
}

/// A blank server description, for deciding things before a connection has said what it is.
enum SQLServerServerInfoBlank {
    static let server = SQLServerServerInfo(serverName: "", productVersion: "16.0", majorVersion: 16, productLevel: "RTM", edition: "",
                                            engineEdition: .enterprise, collation: "", login: "", defaultDatabase: "master", tdsVersion: "7.4",
                                            isEncrypted: true, hostPlatform: "Linux")
}
