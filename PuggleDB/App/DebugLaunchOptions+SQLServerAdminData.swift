#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The AdminData area's launch options for SQL Server windows, for screenshots. They run after `-DBConnect` has connected
/// the window's first sample connection (`connectSampleSQLServer`), with the database `-DBSQLServerDatabase` names (else
/// the connection's own):
/// - `-DBSQLServerTab backups|agent|events|live|profiler|querystore`: the database's Backup History, SQL Server Agent,
///   Extended Events, a running session's live data (`pugshop_errors`), the Query Profiler or the database's Query Store;
/// - `-DBSQLServerDataPage <page>`: the tab's page: Agent's `jobs`, `history`, `alerts`, `operators`, `proxies` or `log`;
///   Backup History's `backups` or `restores`; Query Store's `top`, `regressed`, `variation`, `overall`, `forced`, `waits`
///   or `tracked`;
/// - `-DBSQLServerDataSelect name`: the job or event session of that name selected; `-DBSQLServerDataFilter failed` (or
///   another outcome) filters Agent's history;
/// - `-DBSQLServerDataStart YES`: the Query Profiler started;
/// - `-DBSQLServerDataSheet <sheet>`: `backup` (or `backup-media`, `backup-options`), `restore` (or `restore-time`,
///   `restore-files`, `restore-options`, and `restore-source` restoring from backup files), `offline`, `online` (the
///   database, else `archive`), `detach`, `attach`, `shrink` (or `shrink-file`), `folders`, `job` (the selected job's, or
///   `job-steps`, `job-schedules`, `job-notifications`), `newjob`, `schedule`, `scheduleonserver`, `session` (the
///   selected session's, or `session-events`, `session-storage`, `session-advanced`), `newsession` (from the Errors
///   template), `qssettings`, `backuptask` or `restoretask` (a task's editor, over the window).
extension DebugLaunchOptions {
    static func applySQLServerAdminDataOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        guard connection.session != nil else { return }
        if let tab = defaults.string(forKey: "DBSQLServerTab")?.lowercased() {
            await openSQLServerDataTab(tab, controller: controller, connection: connection, database: database)
        }
        if let sheet = defaults.string(forKey: "DBSQLServerDataSheet")?.lowercased() {
            await showSQLServerDataSheet(sheet, controller: controller, connection: connection, database: database)
        }
    }

    /// Waits (up to `seconds`) until `condition` holds.
    private static func until(_ seconds: Double = 4, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(30)) }
    }

    // MARK: Tabs

    private static func openSQLServerDataTab(_ name: String, controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        let page = defaults.string(forKey: "DBSQLServerDataPage")?.lowercased()
        let wanted = defaults.string(forKey: "DBSQLServerDataSelect")
        switch name {
        case "backups":
            let model = controller.openBackupHistory(of: database, in: connection)
            if page == "restores" { model.pane = .restores }
        case "agent":
            guard let model = openAgent(controller, connection: connection) else { return }
            if let page, let chosen = SQLServerAgentTabModel.Page.allCases.first(where: { $0.rawValue.lowercased() == page }) { model.page = chosen }
            if let filter = defaults.string(forKey: "DBSQLServerDataFilter")?.lowercased(),
               let chosen = SQLServerAgentTabModel.OutcomeFilter.allCases.first(where: { $0.rawValue.lowercased() == filter || "\($0)".lowercased() == filter }) {
                model.outcomeFilter = chosen
            }
            if let wanted {
                await until { model.jobs.contains { $0.name == wanted } }
                model.selectedJobID = model.jobs.first { $0.name == wanted }?.id
            }
        case "events", "live":
            guard let model = openEvents(controller, connection: connection) else { return }
            let session = wanted ?? (name == "live" ? "pugshop_errors" : nil)
            if let session {
                model.select(session)
                await until { model.selected?.name == session }
            }
            if name == "live", let session {
                model.watch(session)
                await until { controller.workspace.selectedTab?.model is SQLServerLiveDataTabModel }
            } else if model.selected?.isRunning == true {
                model.readTarget()
            }
        case "profiler":
            controller.showQueryProfiler(nil)
            if defaults.bool(forKey: "DBSQLServerDataStart"), let model = controller.workspace.selectedTab?.model as? SQLServerProfilerTabModel {
                model.start()
            }
        case "querystore":
            controller.showQueryStore(nil)
            guard let model = controller.workspace.selectedTab?.model as? SQLServerQueryStoreTabModel else { return }
            let reports: [String: SQLServerQueryStoreTabModel.Report] = ["top": .topConsuming, "regressed": .regressed, "variation": .highVariation,
                                                                          "overall": .overall, "forced": .forcedPlans, "waits": .waits, "tracked": .tracked]
            if let page, let report = reports[page] {
                model.report = report
                if report == .tracked {
                    model.trackedSearch = "917"
                    model.findTracked()
                }
            }
        default:
            break
        }
    }

    private static func openAgent(_ controller: SQLServerWindowController, connection: RelationalOpenConnection) -> SQLServerAgentTabModel? {
        controller.showAgent(nil)
        return controller.workspace.selectedTab?.model as? SQLServerAgentTabModel
    }

    private static func openEvents(_ controller: SQLServerWindowController, connection: RelationalOpenConnection) -> SQLServerEventsTabModel? {
        controller.showExtendedEvents(nil)
        return controller.workspace.selectedTab?.model as? SQLServerEventsTabModel
    }

    // MARK: Sheets

    private static func showSQLServerDataSheet(_ name: String, controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        let window = controller.presentingWindow
        switch name {
        case "backup", "backup-media", "backup-options":
            let model = SQLServerBackupSheetModel.present(connection: connection, database: database, controller: controller)
            await until { model.facts != nil }
            if name == "backup-media" { model.page = .media }
            if name == "backup-options" {
                model.page = .options
                model.compression = .compressed
            }
        case "restore", "restore-time", "restore-files", "restore-options", "restore-source":
            let files = name == "restore-source" ? restoreFiles(of: database) : []
            let model = SQLServerRestoreSheetModel.present(connection: connection, database: database, files: files, controller: controller)
            await until(6) { !model.sets.isEmpty && !model.isLoading }
            switch name {
            case "restore-time":
                if let range = model.plan.restorableRange ?? model.timelineRange {
                    model.choosePoint(range.lowerBound.addingTimeInterval(range.upperBound.timeIntervalSince(range.lowerBound) * 0.62))
                }
            case "restore-files":
                model.typeTarget(database + "_copy")
                await until { !model.filesInBackup.isEmpty }
                model.page = .files
            case "restore-options":
                model.page = .options
            default:
                break
            }
        case "offline":
            SQLServerDatabaseTaskSheets.takeOffline(database, connection: connection, controller: controller)
        case "online":
            let offline = connection.database(database)?.state.uppercased() == "OFFLINE" ? database : "archive"
            SQLServerDatabaseTaskSheets.bringOnline(offline, connection: connection, controller: controller)
        case "detach":
            SQLServerDatabaseTaskSheets.detach(database, connection: connection, controller: controller)
        case "attach":
            let model = SQLServerAttachSheetModel.present(connection: connection, controller: controller)
            let folder = (try? await connection.readServerFolders())?.data ?? "/var/opt/mssql/data/"
            model.primaryFile = SQLServerServerPath.join(folder, "petstore_old.mdf", style: connection.sqlServerInfo.map(SQLServerPathStyle.init(server:)) ?? .posix)
            await model.readPrimaryFile()
        case "shrink", "shrink-file":
            let model = SQLServerShrinkSheetModel.present(database: database, connection: connection, controller: controller)
            await until { !model.files.isEmpty }
            if name == "shrink-file" {
                model.target = .file
                model.fileAction = .reorganize
            }
        case "folders":
            SQLServerFolderBrowserModel.present(connection: connection, purpose: .backup, mode: .save(suggestedName: "\(database)_full.bak"), title: "Back Up To",
                                                over: window) { _ in }
        case "job", "job-steps", "job-schedules", "job-notifications", "newjob":
            guard let model = openAgent(controller, connection: connection) else { return }
            if name == "newjob" {
                model.newJob()
                return
            }
            let wanted = defaults.string(forKey: "DBSQLServerDataSelect") ?? "Nightly pugshop backup"
            await until { model.jobs.contains { $0.name == wanted } }
            guard let job = model.jobs.first(where: { $0.name == wanted }) else { return }
            model.selectedJobID = job.id
            model.editJob(job.id)
            await until { SQLServerJobSheetModel.shown != nil }
            let pages: [String: SQLServerJobSheetModel.Page] = ["job-steps": .steps, "job-schedules": .schedules, "job-notifications": .notifications]
            if let page = pages[name] { SQLServerJobSheetModel.shown?.page = page }
        case "schedule":
            let schedule = SQLServerAgentSchedule(name: "Weekdays, every 15 minutes", frequency: .weekly(every: 1, on: [.monday, .tuesday, .wednesday, .thursday, .friday]),
                                                  dailyFrequency: .every(15, .minutes, from: SQLServerAgentTime(hour: 8), to: SQLServerAgentTime(hour: 18)),
                                                  startDate: SQLServerAgentDay(year: 2026, month: 12, day: 1))
            SQLServerScheduleSheetModel.present(schedule, isNew: false, over: window) { _ in }
        case "scheduleonserver":
            let task = SQLServerBackupTask(connectionID: connection.id, database: database, kind: .full, folder: "", compression: .compressed, retainDays: 14)
            let model = SQLServerScheduleOnServerModel.present(task: .backup(task), taskName: "Back up \(database)", schedule: nil, connection: connection, over: window)
            await until { model.server != nil }
        case "session", "session-events", "session-storage", "session-advanced", "newsession":
            guard let model = openEvents(controller, connection: connection) else { return }
            if name == "newsession" {
                model.newSession()
                await until { SQLServerSessionSheetModel.shown != nil }
                guard let sheet = SQLServerSessionSheetModel.shown else { return }
                sheet.definition.name = "puggledb_errors"
                sheet.template = .errors
                return
            }
            let wanted = defaults.string(forKey: "DBSQLServerDataSelect") ?? "slow_queries"
            model.select(wanted)
            await until { model.selected?.name == wanted }
            model.editSelected()
            await until { SQLServerSessionSheetModel.shown != nil }
            guard let sheet = SQLServerSessionSheetModel.shown else { return }
            let pages: [String: SQLServerSessionSheetModel.Page] = ["session-events": .events, "session-storage": .storage, "session-advanced": .advanced]
            if let page = pages[name] { sheet.page = page }
            await until { sheet.library != nil }
        case "qssettings":
            controller.showQueryStore(nil)
            guard let model = controller.workspace.selectedTab?.model as? SQLServerQueryStoreTabModel else { return }
            if !model.hasLoaded { model.load() }
            await until { model.status != nil }
            model.editSettings()
        case "backuptask", "restoretask":
            showSampleBackupTaskEditor(restore: name == "restoretask", controller: controller, connection: connection, database: database)
        default:
            break
        }
    }

    /// Backup files on the sample server: the database's last full backup and the log backups after it.
    private static func restoreFiles(of database: String) -> [String] {
        let sets = SampleBackups.sets(for: database)
        guard let full = sets.last(where: { $0.type == .full }), let finished = full.finished else { return [] }
        let logs = sets.filter { $0.type == .log && ($0.finished ?? .distantPast) > finished }.prefix(2)
        return ([full] + logs).compactMap { $0.devices.first?.path }
    }

    /// A made-up backup or restore task's editor, shown over the window (the Tasks window's sheet isn't in a window's
    /// screenshot).
    private static func showSampleBackupTaskEditor(restore: Bool, controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) {
        guard let app = controller.workspace.app else { return }
        let job: TaskDefinition.Job = if restore {
            .sqlServerRestore(SQLServerRestoreTask(connectionID: connection.id, backupFiles: restoreFiles(of: database), targetDatabase: database + "_test",
                                                   checksIntegrity: true, dropsAfterwards: true))
        } else {
            .sqlServerBackup(SQLServerBackupTask(connectionID: connection.id, database: database, kind: .full, folder: "/var/opt/mssql/backup",
                                                 compression: .compressed, retainDays: 14))
        }
        let task = TaskDefinition(name: restore ? "Test restore of \(database)" : "Back up \(database) nightly", job: job)
        app.tasks.save(task)
        guard let state = SQLServerBackupTaskEditorState(task: task, model: app.tasks) else { return }
        RelationalSheet.present("Edit Task", over: controller.presentingWindow) { closer in
            SQLServerBackupTaskEditor(state: state) { closer.close() }
        }
    }
}
#endif
