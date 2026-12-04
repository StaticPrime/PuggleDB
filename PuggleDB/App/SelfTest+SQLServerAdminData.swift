#if DEBUG
import AppKit
import PuggleDBKit

/// The AdminData area's self-test checks: `checkSQLServerAdminData` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerAdminDataOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver admin data: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`; the Query Profiler's own session is dropped as it stops).
extension SelfTest {
    // MARK: Helpers

    /// Selects a database in the explorer, as clicking it would.
    private static func selectDataDatabase(_ name: String, in controller: SQLServerWindowController, connection: RelationalOpenConnection) {
        controller.workspace.treeSelection = .node(connection.id, RelationalExplorerNode(id: "db:" + name, kind: "database", title: name, symbol: "cylinder",
                                                                                        isExpandable: true, database: name))
    }

    /// Closes any sheet or review a failed check left open.
    private static func closeDataSheets() {
        SQLServerBackupSheetModel.shown?.close()
        SQLServerRestoreSheetModel.shown?.close()
        SQLServerFolderBrowserModel.shown?.close()
        SQLServerAttachSheetModel.shown?.close()
        SQLServerShrinkSheetModel.shown?.close()
        SQLServerJobSheetModel.shown?.close()
        SQLServerScheduleSheetModel.shown?.close()
        SQLServerScheduleOnServerModel.shown?.close()
        SQLServerSessionSheetModel.shown?.close()
        SQLServerQueryStoreSettingsModel.shown?.close()
        RelationalChangeState.shown?.close()
    }

    /// The review titled `title`, once it shows (some commands read the server first).
    private static func dataReview(_ title: String, seconds: Double = 5) async -> RelationalChangeState? {
        _ = await waitFor(seconds) { RelationalChangeState.shown?.title == title }
        guard let state = RelationalChangeState.shown, state.title == title else { return nil }
        return state
    }

    /// Statements as a review keeps them (without their semicolons).
    private static func kept(_ statements: String...) -> [String] { statements.map(SQLServerDataText.withoutSemicolon) }

    /// What the sample server was sent since the recorder was cleared.
    private static var sentToSample: [String] { SampleSQLServer.recorder.sentSQL }

    // MARK: On the sample

    static func checkSQLServerAdminDataOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard connection.sqlServerSession != nil, connection.sqlServerInfo != nil else {
            check("sqlserver admin data: the sample connection is connected", false)
            return
        }
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let tasksBefore = Set(app.tasks.library.tasks.map(\.id))
        defer {
            closeDataSheets()
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            let made = Set(app.tasks.library.tasks.map(\.id)).subtracting(tasksBefore)
            app.tasks.edit { $0.remove(made) }
            workspace.treeSelection = .connection(connection.id)
        }
        await checkDataCommandsOnSample(app: app, controller: controller, connection: connection)
        await checkBackupOnSample(controller: controller, connection: connection)
        await checkFolderBrowserOnSample(controller: controller, connection: connection)
        await checkRestoreOnSample(controller: controller, connection: connection)
        await checkBackupHistoryOnSample(controller: controller, connection: connection)
        await checkDatabaseTasksOnSample(controller: controller, connection: connection)
        await checkAgentOnSample(app: app, controller: controller, connection: connection)
        await checkEventsOnSample(controller: controller, connection: connection)
        await checkProfilerOnSample(controller: controller, connection: connection)
        await checkQueryStoreOnSample(controller: controller, connection: connection)
        checkBackupTasksOnSample(app: app, connection: connection)
        checkSQLServerListsSort("admin data")
    }

    // MARK: Commands

    private static func checkDataCommandsOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        typealias S = SQLServerWindowController
        let workspace = controller.workspace
        func refused(_ actions: [Selector]) -> [String] { actions.filter { !controller.canPerform($0) }.map(NSStringFromSelector) }
        func allowed(_ actions: [Selector]) -> [String] { actions.filter { controller.canPerform($0) }.map(NSStringFromSelector) }

        selectDataDatabase("pugshop", in: controller, connection: connection)
        let usable = [#selector(S.backUpDatabase(_:)), #selector(S.restoreDatabase(_:)), #selector(S.showBackupHistory(_:)), #selector(S.takeDatabaseOffline(_:)),
                      #selector(S.detachDatabase(_:)), #selector(S.attachDatabase(_:)), #selector(S.shrinkDatabase(_:)), #selector(S.showAgent(_:)),
                      #selector(S.showExtendedEvents(_:)), #selector(S.showQueryProfiler(_:)), #selector(S.showQueryStore(_:))]
        let wrong = refused(usable) + allowed([#selector(S.bringDatabaseOnline(_:))])
        check("sqlserver admin data: with an online database selected, Back Up, Restore, Backup History, Take Offline, Detach, Attach, Shrink, SQL Server Agent, "
              + "Extended Events, the Query Profiler and Query Store can be used, and Bring Online can't", wrong.isEmpty, wrong.joined(separator: ", "))
        let tools = [#selector(S.newAgentJob(_:)), #selector(S.startAgentJob(_:)), #selector(S.newEventSession(_:)), #selector(S.startEventSession(_:)),
                     #selector(S.startProfiler(_:)), #selector(S.showQueryStoreSettings(_:)), #selector(S.forceQueryStorePlan(_:))]
        check("sqlserver admin data: the tools' Tools menu commands wait for their tab to be in front", allowed(tools).isEmpty, allowed(tools).joined(separator: ", "))
        let extras = SQLServerWindowController.adminDataMenuItems
        check("sqlserver admin data: the tools' commands are at the end of the Tools menu, without shortcuts of their own",
              extras.count == 14 && extras.allSatisfy { $0.menu == .tools && $0.item.keyEquivalent.isEmpty }
                  && extras.filter { !$0.item.isSeparatorItem }.allSatisfy { $0.item.action != nil },
              "\(extras.count) items")

        selectDataDatabase("archive", in: controller, connection: connection)
        let offline = refused([#selector(S.bringDatabaseOnline(_:)), #selector(S.showBackupHistory(_:))])
            + allowed([#selector(S.backUpDatabase(_:)), #selector(S.takeDatabaseOffline(_:)), #selector(S.shrinkDatabase(_:)), #selector(S.showQueryStore(_:))])
        check("sqlserver admin data: an offline database can be brought online, and not backed up, taken offline, shrunk or opened in Query Store",
              offline.isEmpty, offline.joined(separator: ", "))
        selectDataDatabase("master", in: controller, connection: connection)
        let master = allowed([#selector(S.detachDatabase(_:)), #selector(S.takeDatabaseOffline(_:)), #selector(S.showQueryStore(_:))])
        selectDataDatabase("tempdb", in: controller, connection: connection)
        let tempdb = allowed([#selector(S.backUpDatabase(_:)), #selector(S.showQueryStore(_:))])
        check("sqlserver admin data: system databases can't be detached or taken offline, tempdb can't be backed up, and neither has a Query Store to show",
              master.isEmpty && tempdb.isEmpty, (master + tempdb).joined(separator: ", "))

        // Azure SQL Database: backups, Agent and files are Azure's.
        if let azure = workspace.connections.first(where: { $0.isAzureSQLDatabase && $0.session != nil }) {
            selectDataDatabase("pugshop", in: controller, connection: azure)
            let wrongOnAzure = allowed([#selector(S.backUpDatabase(_:)), #selector(S.restoreDatabase(_:)), #selector(S.showAgent(_:)), #selector(S.takeDatabaseOffline(_:)),
                                        #selector(S.detachDatabase(_:)), #selector(S.attachDatabase(_:))])
                + refused([#selector(S.showBackupHistory(_:)), #selector(S.showExtendedEvents(_:)), #selector(S.showQueryStore(_:)), #selector(S.showQueryProfiler(_:))])
            check("sqlserver admin data: on Azure SQL Database, backups, restores, SQL Server Agent, offline and files are Azure's, while Backup History, "
                  + "Extended Events, the Query Profiler and Query Store work", wrongOnAzure.isEmpty, wrongOnAzure.joined(separator: ", "))
            controller.showBackupHistory(nil)
            if let history = workspace.selectedTab?.model as? SQLServerBackupHistoryTabModel, history.connection === azure {
                if !history.hasLoaded && !history.isLoading { history.load() }
                let read = await waitFor { history.hasLoaded && !history.isLoading && !history.backups.isEmpty }
                check("sqlserver admin data: an Azure SQL Database's Backup History shows its automatic backups, read-only",
                      read && history.isAzure && history.backups.count == 7 && history.restores.isEmpty, history.notice?.text ?? "\(history.backups.count)")
                workspace.closeTabs { $0.model === history }
            } else {
                check("sqlserver admin data: an Azure SQL Database's Backup History shows its automatic backups, read-only", false)
            }
            controller.showExtendedEvents(nil)
            if let events = workspace.selectedTab?.model as? SQLServerEventsTabModel, events.connection === azure {
                if !events.hasLoaded && !events.isLoading { events.load() }
                let read = await waitFor { events.hasLoaded && !events.isLoading }
                check("sqlserver admin data: on Azure SQL Database, Extended Events shows the database's own sessions",
                      read && events.scope == .database && events.sessions.map(\.name) == ["pugshop_waits"]
                          && workspace.selectedTab?.identity == SQLServerEventsTabModel.identity(database: "pugshop"),
                      events.sessions.map(\.name).joined(separator: ", "))
                workspace.closeTabs { $0.model === events }
            } else {
                check("sqlserver admin data: on Azure SQL Database, Extended Events shows the database's own sessions", false)
            }
            await checkEventsOfAnotherAzureDatabase(controller: controller, azure: azure)
        }

        // A production, read-only connection: nothing changes.
        if let saved = app.library.connections.first(where: { $0.displayName == "Self-Test SQL Server Production" }) {
            workspace.connect(saved)
            if let readOnly = workspace.connection(saved.id), await waitFor(10, { readOnly.session != nil && readOnly.databases != nil }) {
                selectDataDatabase("pugshop", in: controller, connection: readOnly)
                let wrongReadOnly = allowed([#selector(S.backUpDatabase(_:)), #selector(S.restoreDatabase(_:)), #selector(S.takeDatabaseOffline(_:)),
                                             #selector(S.detachDatabase(_:)), #selector(S.attachDatabase(_:)), #selector(S.shrinkDatabase(_:)),
                                             #selector(S.showQueryProfiler(_:))])
                    + refused([#selector(S.showBackupHistory(_:)), #selector(S.showAgent(_:)), #selector(S.showExtendedEvents(_:)), #selector(S.showQueryStore(_:))])
                check("sqlserver admin data: a read-only connection can look at backups, Agent, Extended Events and Query Store, and change nothing",
                      wrongReadOnly.isEmpty, wrongReadOnly.joined(separator: ", "))
                controller.showAgent(nil)
                if let agent = workspace.selectedTab?.model as? SQLServerAgentTabModel, agent.connection === readOnly {
                    check("sqlserver admin data: …its SQL Server Agent tab makes no jobs", !agent.canChange && !agent.canPerform(#selector(S.newAgentJob(_:))))
                    workspace.closeTabs { $0.model === agent }
                }
            } else {
                check("sqlserver admin data: a read-only connection can look at backups, Agent, Extended Events and Query Store, and change nothing", false,
                      "it didn't connect")
            }
            workspace.disconnect(saved.id)
        }
        selectDataDatabase("pugshop", in: controller, connection: connection)
    }

    // MARK: Back Up Database

    private static func checkBackupOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.backUpDatabase(nil)
        guard let sheet = SQLServerBackupSheetModel.shown, let server = connection.sqlServerInfo else {
            check("sqlserver admin data: Back Up Database… shows its sheet", false)
            return
        }
        defer { sheet.close() }
        let read = await waitFor { sheet.facts != nil && sheet.clock != nil && !sheet.destinations.isEmpty }
        let destination = sheet.destinations.first?.path ?? ""
        check("sqlserver admin data: Back Up Database… reads the database's recovery model and log chain, and suggests a file named for it and the server's time, "
              + "in the server's backup folder",
              read && sheet.database == "pugshop" && sheet.factsText == "Full recovery model, its log chain has started." && sheet.destinations.count == 1
                  && destination.hasPrefix("/var/opt/mssql/backup/pugshop_full_") && destination.hasSuffix(".bak"),
              sheet.factsText + " · " + destination)
        check("sqlserver admin data: …and shows the BACKUP and RESTORE VERIFYONLY the Kit writes for it",
              sheet.statements == SQLServerBackup.statements(sheet.options, server: server, clock: sheet.clock) && sheet.statements.count == 2
                  && sheet.statements[0].hasPrefix("BACKUP DATABASE [pugshop] TO DISK = N'/var/opt/mssql/backup/pugshop_full_")
                  && sheet.statements[0].contains("CHECKSUM") && sheet.statements[1].contains("RESTORE VERIFYONLY") && sheet.problems.isEmpty,
              sheet.script)
        sheet.kind = .log
        let log = sheet.destinations.first?.path ?? ""
        sheet.kind = .differential
        sheet.copyOnly = true
        let differential = sheet.statements.first ?? ""
        check("sqlserver admin data: a log backup goes to a .trn file, and a differential one can't be copy-only",
              log.hasPrefix("/var/opt/mssql/backup/pugshop_log_") && log.hasSuffix(".trn") && differential.contains("DIFFERENTIAL")
                  && !sheet.problems.isEmpty, log + " · " + differential)
        sheet.copyOnly = false
        sheet.kind = .full
        sheet.compression = .compressed
        sheet.algorithm = .zstd
        check("sqlserver admin data: SQL Server 2022 is offered compression algorithms, but not ZSTD, which is SQL Server 2025's",
              sheet.offersCompressionChoices && sheet.algorithms.contains(.qatDeflate) && !sheet.algorithms.contains(.zstd))
        sheet.algorithm = nil
        sheet.compression = .serverDefault
        SampleSQLServer.recorder.clear()
        await sheet.run()
        let sent = sentToSample
        check("sqlserver admin data: Back Up runs the backup, then verifies it, and reads the database's last backups again",
              sheet.result != nil && sheet.failure == nil && sent.contains { $0.hasPrefix("BACKUP DATABASE [pugshop] TO DISK") }
                  && sent.contains { $0.contains("RESTORE VERIFYONLY") } && sheet.lastBackupsText?.contains("last full backup") == true,
              sheet.failure ?? sent.joined(separator: " | "))
        let task = sheet.backupTask
        check("sqlserver admin data: …and the backup can be saved as a task that names its files from a dated template, in the same folder",
              sheet.taskProblem == nil && task?.database == "pugshop" && task?.folder == "/var/opt/mssql/backup"
                  && task?.fileNameTemplate == "{database}_{kind}_{date}_{time}.{extension}",
              "\(String(describing: task))")
    }

    // MARK: The server folder browser

    private static func checkFolderBrowserOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        var chosen: [String] = []
        let browser = SQLServerFolderBrowserModel.present(connection: connection, purpose: .restore, mode: .files(multiple: true, extensions: []),
                                                          title: "Restore From", over: controller.presentingWindow) { chosen = $0 }
        defer { if SQLServerFolderBrowserModel.shown === browser { browser.close() } }
        let listed = await waitFor { !browser.isLoading && !browser.entries.isEmpty }
        let names = browser.shownEntries.map(\.name)
        check("sqlserver admin data: the server folder browser starts in the instance's backup folder, folders first, and lists its backup files",
              listed && browser.folder == "/var/opt/mssql/backup" && names.first == "old" && names.contains { $0.hasPrefix("pugshop_full_") }
                  && names.contains { $0.hasSuffix(".trn") } && browser.places.first?.title == "On the Server",
              browser.problem ?? (browser.folder + ": " + names.prefix(4).joined(separator: ", ")))
        await browser.up()
        await browser.open("/var/opt/mssql/data")
        check("sqlserver admin data: …goes up and into folders", browser.folder == "/var/opt/mssql/data" && browser.entries.contains { $0.name == "petstore_old.mdf" },
              browser.folder)
        await browser.open("/var/opt/mssql/backup")
        let picked = browser.entries.filter { !$0.isDirectory }.prefix(2).map(\.path)
        browser.selection = Set(picked)
        browser.finish()
        check("sqlserver admin data: …hands back the files chosen, and remembers their folder for next time",
              Set(chosen) == Set(picked) && picked.count == 2 && SQLServerFolderBrowserModel.shown == nil
                  && SQLServerFolderMemory.shared.recent(for: .restore, connection: connection.id).first == "/var/opt/mssql/backup",
              chosen.joined(separator: ", "))

        let saving = SQLServerFolderBrowserModel.present(connection: connection, purpose: .backup, mode: .save(suggestedName: "pugshop.bak"), title: "Back Up To",
                                                         over: controller.presentingWindow) { _ in }
        defer { if SQLServerFolderBrowserModel.shown === saving { saving.close() } }
        _ = await waitFor { !saving.isLoading && !saving.folder.isEmpty }
        saving.fileName = "nightly/pugshop.bak"
        let refused = saving.choiceProblem
        saving.fileName = "pugshop nightly.bak"
        check("sqlserver admin data: …in save mode, names a new file in the folder, and refuses a name with a folder in it",
              refused != nil && saving.choiceProblem == nil && saving.chosenPaths == [saving.folder + "/pugshop nightly.bak"], saving.chosenPaths.joined())
        saving.close()
    }

    // MARK: Restore Database

    private static func checkRestoreOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.restoreDatabase(nil)
        guard let sheet = SQLServerRestoreSheetModel.shown, let server = connection.sqlServerInfo else {
            check("sqlserver admin data: Restore Database… shows its sheet", false)
            return
        }
        defer { if SQLServerRestoreSheetModel.shown === sheet { sheet.close() } }
        let planned = await waitFor { !sheet.isLoading && sheet.plan.isRunnable && sheet.plan.tailLog != nil && !sheet.filesInBackup.isEmpty }
        let steps = sheet.plan.steps
        check("sqlserver admin data: Restore Database… plans from the server's history: the full backup, the newest differential, the log backups after it, "
              + "and a tail-log backup, each saying why it's there",
              planned && steps.first?.backup.type == .full && steps.dropFirst().first?.backup.type == .differential
                  && steps.dropFirst(2).dropLast().allSatisfy { $0.backup.type == .log } && steps.count >= 3 && steps.last?.isTailLog == true
                  && steps.allSatisfy { !$0.reason.isEmpty } && sheet.takesTailLog && sheet.tailLogPath.hasPrefix("/var/opt/mssql/backup/pugshop_tail_"),
              steps.map { "\($0.backup.type)\($0.isTailLog ? " (tail)" : "")" }.joined(separator: ", ") + " · " + (sheet.loadProblem ?? ""))
        let text = sheet.scriptText
        let written = sheet.clock.flatMap { try? SQLServerRestore.script(sheet.plan, options: sheet.restoreOptions, server: server, clock: $0).text }
        check("sqlserver admin data: …and shows the Kit's script: other connections closed in the tail-log backup's batch, every step but the last WITH "
              + "NORECOVERY, the database opened to everyone again after",
              sheet.problems.isEmpty && written == text && text.contains("SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\nBACKUP LOG [pugshop] TO DISK = N'/var/opt/mssql/backup/pugshop_tail_")
                  && text.contains("RESTORE DATABASE [pugshop] FROM DISK = N'/var/opt/mssql/backup/pugshop_full_") && text.contains("NORECOVERY")
                  && text.contains("RECOVERY,") && text.contains("SET MULTI_USER"),
              sheet.problems.joined(separator: " ") + "\n" + text)

        // A point in time, in the server's time.
        if let full = sheet.sets.first(where: { $0.type == .full })?.finished {
            let point = full.addingTimeInterval(51 * 3600 + 900)
            sheet.choosePoint(point)
            let last = sheet.plan.steps.last
            check("sqlserver admin data: a point in time restores to it inside the log backup that holds it (STOPAT, in the server's time)",
                  sheet.pointChoice == .time && sheet.pointTime == point && last?.stopAt == point && last?.backup.type == .log
                      && sheet.scriptText.contains("STOPAT = N'") && sheet.zone.secondsFromGMT() == 0,
                  sheet.plan.problem ?? sheet.scriptText)
            sheet.choosePoint(nil)
        }

        // Under a new name: no tail-log backup, files moved and renamed.
        sheet.typeTarget("puggledb_t_restored")
        let moved = sheet.scriptText
        check("sqlserver admin data: restoring under a new name takes no tail-log backup and moves the files to the default folders, renamed",
              !sheet.takesTailLog && sheet.plan.tailLog == nil && !sheet.targetExists
                  && moved.contains("MOVE N'pugshop' TO N'/var/opt/mssql/data/puggledb_t_restored") && moved.contains("MOVE N'pugshop_log' TO N'/var/opt/mssql/data/puggledb_t_restored"),
              moved)
        SampleSQLServer.recorder.clear()
        await sheet.run()
        let sent = sentToSample
        let restores = sent.filter { $0.contains("RESTORE DATABASE [puggledb_t_restored]") || $0.contains("RESTORE LOG [puggledb_t_restored]") }
        check("sqlserver admin data: …and runs each step in its own batch, the last WITH RECOVERY",
              sheet.result != nil && sheet.failure == nil && restores.count == sheet.plan.steps.count && restores.count >= 2
                  && restores.dropLast().allSatisfy { $0.contains("NORECOVERY") } && restores.last?.contains("NORECOVERY") == false
                  && restores.last?.contains("RECOVERY,") == true,
              sheet.failure ?? sent.joined(separator: " | "))
        let task = sheet.restoreTask
        check("sqlserver admin data: …which can be saved as a restore task of its backup files", task?.targetDatabase == "puggledb_t_restored"
              && task?.backupFiles.count == sheet.plan.steps.count && task?.fileMoves.count == 2, "\(String(describing: task))")
        sheet.close()

        // From backup files.
        let sets = SampleBackups.sets(for: "pugshop")
        let files = sets.filter { $0.type == .full }.prefix(1).compactMap { $0.devices.first?.path }
            + sets.filter { $0.type == .log }.prefix(2).compactMap { $0.devices.first?.path }
        let fromFiles = SQLServerRestoreSheetModel.present(connection: connection, database: "pugshop", files: files, controller: controller)
        defer { if SQLServerRestoreSheetModel.shown === fromFiles { fromFiles.close() } }
        let readFiles = await waitFor { !fromFiles.isLoading && fromFiles.sets.count == 3 && fromFiles.plan.isRunnable }
        check("sqlserver admin data: backup files on the server are read for what they hold, and planned the same way",
              readFiles && fromFiles.source == .files && fromFiles.plan.sourceDatabase == "pugshop" && fromFiles.plan.steps.count >= 3
                  && fromFiles.fileProblems.isEmpty,
              fromFiles.loadProblem ?? "\(fromFiles.sets.count) sets")
        fromFiles.add(["/var/opt/mssql/backup/missing.bak"])
        let problem = await waitFor { !fromFiles.fileProblems.isEmpty }
        check("sqlserver admin data: …and a file that isn't there says so", problem, fromFiles.loadProblem ?? "")
        fromFiles.close()
    }

    // MARK: Backup History

    private static func checkBackupHistoryOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.showBackupHistory(nil)
        guard let history = workspace.selectedTab?.model as? SQLServerBackupHistoryTabModel else {
            check("sqlserver admin data: Backup History opens its tab", false)
            return
        }
        defer { workspace.closeTabs { $0.model === history } }
        if !history.hasLoaded && !history.isLoading { history.load() }
        let read = await waitFor { history.hasLoaded && !history.isLoading && !history.backups.isEmpty }
        let finished = history.backups.compactMap(\.finished)
        check("sqlserver admin data: Backup History lists the database's backups newest first, with their files, its restores, and when it was last backed up",
              read && workspace.selectedTab?.identity == "sqlserver.backups:pugshop" && history.backups.count >= 14 && finished == finished.sorted(by: >)
                  && history.backups.allSatisfy { !$0.devices.isEmpty } && history.restores.count == 1 && history.lastBackupsText.hasPrefix("Last full: ")
                  && history.selected != nil,
              history.notice?.text ?? "\(history.backups.count) backups")
        await noteSortable("Backups", ["Type", "Finished"], in: controller.window)
        history.pane = .restores
        await noteSortable("Restores", ["Restored", "What"], in: controller.window)
        history.pane = .backups
        history.forgetHistory(olderThanDays: 30)
        if let review = await dataReview("Forget the server’s backup history older than 30 days?") {
            check("sqlserver admin data: Forget History shows msdb's procedure call first",
                  review.change.statements.count == 1 && review.change.statements[0].hasPrefix("EXEC msdb.dbo.sp_delete_backuphistory"), review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Forget History shows msdb's procedure call first", false)
        }
        guard let selected = history.selected else { return }
        history.restoreFromSelected()
        if let restore = SQLServerRestoreSheetModel.shown {
            check("sqlserver admin data: Restore… from a backup restores to the moment it ended", restore.pointChoice == .time && restore.pointTime == selected.finished)
            restore.close()
        } else {
            check("sqlserver admin data: Restore… from a backup restores to the moment it ended", false)
        }
    }

    // MARK: Database tasks

    private static func checkDatabaseTasksOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        // Take Offline.
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.takeDatabaseOffline(nil)
        if let review = await dataReview("Take “pugshop” offline?") {
            let immediate = review.change.statements
            review.options[0].isOn = false
            let waiting = review.change.statements
            review.options[0].isOn = true
            check("sqlserver admin data: Take Offline says who else is connected, and ends their work at once or fails while they're there",
                  review.message.contains("3 other connections") && immediate == kept(SQLServerDatabaseTasks.takeOfflineSQL("pugshop", connections: .rollbackImmediate))
                      && waiting == kept(SQLServerDatabaseTasks.takeOfflineSQL("pugshop", connections: .noWait)) && review.isDestructive,
                  review.message + " · " + review.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await review.run()
            check("sqlserver admin data: …and runs it from master", ran && sentToSample.contains { $0.hasPrefix("ALTER DATABASE [pugshop] SET OFFLINE") },
                  review.problem ?? sentToSample.joined(separator: " | "))
        } else {
            check("sqlserver admin data: Take Offline says who else is connected, and ends their work at once or fails while they're there", false)
        }
        closeDataSheets()

        // Bring Online.
        selectDataDatabase("archive", in: controller, connection: connection)
        controller.bringDatabaseOnline(nil)
        if let review = await dataReview("Bring “archive” online?") {
            check("sqlserver admin data: Bring Online shows its ALTER DATABASE", review.change.statements == kept(SQLServerDatabaseTasks.bringOnlineSQL("archive")),
                  review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Bring Online shows its ALTER DATABASE", false)
        }

        // Detach.
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.detachDatabase(nil)
        if let review = await dataReview("Detach “pugshop”?") {
            let full = review.change.statements
            review.options[0].isOn = false
            let refused = !review.canRun && review.change.statements.isEmpty
            review.options[0].isOn = true
            check("sqlserver admin data: Detach… closes other connections in the same batch, updating statistics, and won't detach while others are there "
                  + "unless it closes them",
                  full == kept(SQLServerDatabaseTasks.detachSQL("pugshop", dropsConnections: true, updatesStatistics: true, keepsFullTextCatalogs: true))
                      && review.warning?.contains("3 other connections") == true && refused,
                  (review.warning ?? "") + " · " + review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Detach… closes other connections in the same batch, updating statistics, and won't detach while others are there "
                  + "unless it closes them", false)
        }

        // Attach.
        controller.attachDatabase(nil)
        if let attach = SQLServerAttachSheetModel.shown {
            attach.choosePrimaryFile()
            if let browser = SQLServerFolderBrowserModel.shown {
                _ = await waitFor { !browser.isLoading && !browser.entries.isEmpty }
                check("sqlserver admin data: Attach… chooses the primary data file in the server folder browser, starting in the data folder, showing .mdf files",
                      browser.folder == "/var/opt/mssql/data" && browser.shownEntries.allSatisfy { $0.isDirectory || $0.name.hasSuffix(".mdf") }
                          && browser.shownEntries.contains { $0.name == "petstore_old.mdf" },
                      browser.folder + ": " + browser.shownEntries.map(\.name).joined(separator: ", "))
                browser.selection = ["/var/opt/mssql/data/petstore_old.mdf"]
                browser.finish()
            }
            let read = await waitFor { attach.candidate != nil && !attach.isReading && attach.checks.count == 2 }
            check("sqlserver admin data: …reads the database's name and its files from the primary file, and checks each is on the server",
                  read && attach.name == "petstore" && attach.files == ["/var/opt/mssql/data/petstore_old.mdf", "/var/opt/mssql/data/petstore_old_log.ldf"]
                      && attach.problems.isEmpty
                      && attach.statements == SQLServerDatabaseTasks.attachSQL("petstore", files: attach.files, owner: nil, rebuildsLog: false),
                  attach.readProblem ?? attach.problems.joined(separator: " "))
            attach.name = "pugshop"
            let taken = attach.problems
            attach.name = "puggledb_t_petstore"
            attach.rebuildsLog = true
            check("sqlserver admin data: …refuses a name the server has, and can make the log anew",
                  !taken.isEmpty && attach.files.count == 1 && attach.statements.joined().contains("FOR ATTACH_REBUILD_LOG"), attach.statements.joined(separator: " | "))
            attach.rebuildsLog = false
            SampleSQLServer.recorder.clear()
            await attach.run()
            check("sqlserver admin data: …and attaches it", attach.isDone && attach.failure == nil
                  && sentToSample.contains { $0.hasPrefix("CREATE DATABASE [puggledb_t_petstore]") && $0.contains("FOR ATTACH;") },
                  attach.failure ?? sentToSample.joined(separator: " | "))
            attach.close()
        } else {
            check("sqlserver admin data: Attach… shows its sheet", false)
        }

        // Shrink.
        controller.shrinkDatabase(nil)
        if let shrink = SQLServerShrinkSheetModel.shown {
            let read = await waitFor { shrink.files.count == 2 }
            check("sqlserver admin data: Shrink… reads the database's files and their space, and shrinks the database leaving 10% free",
                  read && shrink.sql == SQLServerDatabaseTasks.shrinkDatabaseSQL("pugshop", freePercent: 10, truncateOnly: false, waitAtLowPriority: nil)
                      && shrink.allocated == 83_886_080 && shrink.problems.isEmpty,
                  shrink.loadProblem ?? shrink.sql)
            shrink.target = .file
            shrink.fileAction = .reorganize
            shrink.targetMegabytes = 10
            let tooSmall = shrink.problems
            shrink.targetMegabytes = shrink.minimumMegabytes
            shrink.waitsAtLowPriority = true
            check("sqlserver admin data: …or one file, not below what it holds, waiting at low priority on SQL Server 2022",
                  !tooSmall.isEmpty && shrink.minimumMegabytes == 42 && shrink.problems.isEmpty && shrink.offersLowPriority
                      && shrink.sql == SQLServerDatabaseTasks.shrinkFileSQL("pugshop", action: .reorganize(targetMegabytes: 42), waitAtLowPriority: shrink.lowPriorityWait)
                      && shrink.sql.contains("WAIT_AT_LOW_PRIORITY"),
                  tooSmall.joined(separator: " ") + " · " + shrink.sql)
            shrink.waitsAtLowPriority = false
            SampleSQLServer.recorder.clear()
            await shrink.run()
            check("sqlserver admin data: …and shrinks on a connection of its own, reading the files again after",
                  shrink.isDone && shrink.failure == nil && sentToSample.contains { $0.hasPrefix("DBCC SHRINKFILE") }, shrink.failure ?? "")
            shrink.close()
        } else {
            check("sqlserver admin data: Shrink… shows its sheet", false)
        }
    }

    // MARK: SQL Server Agent

    private static func checkAgentOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        typealias S = SQLServerWindowController
        let workspace = controller.workspace
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.showAgent(nil)
        guard let agent = workspace.selectedTab?.model as? SQLServerAgentTabModel else {
            check("sqlserver admin data: SQL Server Agent opens its tab", false)
            return
        }
        defer { workspace.closeTabs { $0.model === agent } }
        if !agent.hasLoaded && !agent.isLoading { agent.load() }
        let loaded = await waitFor { agent.jobs.count == 3 && agent.status != nil && agent.clock != nil }
        func job(_ name: String) -> SQLServerAgentJob? { agent.jobs.first { $0.name == name } }
        check("sqlserver admin data: SQL Server Agent lists the jobs as the job activity list does: running now, how they last ran, when they run next",
              loaded && workspace.selectedTab?.identity == "sqlserver.agent" && job("Index maintenance")?.isRunning == true
                  && job("Index maintenance")?.lastRunOutcome == .failed && job("Purge old page views")?.isEnabled == false
                  && job("Purge old page views")?.lastRunDuration == 369_000 && job("Nightly pugshop backup")?.nextRun != nil && agent.zone.secondsFromGMT() == 0,
              agent.notice?.text ?? agent.jobs.map(\.name).joined(separator: ", "))
        await noteSortable("Jobs", ["Name", "Status", "Last Run"], in: controller.window)
        guard let nightly = job("Nightly pugshop backup"), let maintenance = job("Index maintenance"), let purge = job("Purge old page views") else { return }

        // What the Tools menu offers for the selected job.
        let toggle = NSMenuItem(title: "Disable Job", action: #selector(S.toggleAgentJob(_:)), keyEquivalent: "")
        agent.selectedJobID = maintenance.id
        let running = !controller.canPerform(#selector(S.startAgentJob(_:))) && controller.canPerform(#selector(S.stopAgentJob(_:)))
        agent.selectedJobID = purge.id
        _ = controller.validateMenuItem(toggle)
        let disabledTitle = toggle.title
        agent.selectedJobID = nightly.id
        _ = controller.validateMenuItem(toggle)
        check("sqlserver admin data: a running job can be stopped, not started, and a disabled one is offered Enable Job",
              running && disabledTitle == "Enable Job" && toggle.title == "Disable Job" && controller.canPerform(#selector(S.startAgentJob(_:)))
                  && !controller.canPerform(#selector(S.stopAgentJob(_:))),
              disabledTitle + " · " + toggle.title)

        controller.startAgentJob(nil)
        if let review = await dataReview("Start “Nightly pugshop backup”?") {
            check("sqlserver admin data: Start Job shows msdb's sp_start_job first", review.change.statements == kept(SQLServerAgentStatements.startJob(nightly.id)),
                  review.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await review.run()
            check("sqlserver admin data: …and Agent queues the job", ran && sentToSample.contains { $0.hasPrefix("EXEC msdb.dbo.sp_start_job") }
                  && agent.notice?.text == "SQL Server Agent started “Nightly pugshop backup”.", review.problem ?? "")
        } else {
            check("sqlserver admin data: Start Job shows msdb's sp_start_job first", false)
        }

        // History.
        agent.selectedJobID = purge.id
        controller.showAgentJobHistory(nil)
        let history = await waitFor { agent.page == .history && agent.historyJobID == purge.id && agent.runs.count == 4 }
        let long = agent.historyRows.first { $0.duration == 369_000 }
        check("sqlserver admin data: Job History shows the job's runs with their steps and durations, past a day too",
              history && agent.historyRows.allSatisfy { $0.children?.count == 1 } && long != nil && SQLServerDataTime.duration(369_000) == "102 h 30 min",
              "\(agent.runs.count) runs")
        agent.historyJobID = nil
        _ = await waitFor { agent.runs.count >= 12 }
        agent.outcomeFilter = .failed
        let failed = agent.historyRows
        agent.outcomeFilter = .all
        check("sqlserver admin data: …every job's history, filtered by outcome", failed.count == 1 && failed.first?.title == "Index maintenance"
              && failed.first?.children?.last?.message.contains("deadlocked") == true, "\(failed.count) failed runs")
        agent.selectedHistoryRow = agent.historyRows.first?.children?.first?.id
        agent.loadStepLog()
        let stepLog = await waitFor { agent.selectedHistoryRow.flatMap { agent.stepLogs[$0] } != nil }
        check("sqlserver admin data: …and what a step wrote to msdb's step log", stepLog)

        // Pages.
        agent.page = .alerts
        _ = await waitFor { agent.pageProblems[.alerts] != nil }
        agent.page = .operators
        _ = await waitFor { !agent.operators.isEmpty }
        await noteSortable("Operators", ["Name", "E-mail"], in: controller.window)
        agent.page = .proxies
        _ = await waitFor { !agent.proxies.isEmpty }
        await noteSortable("Proxies", ["Name", "Credential"], in: controller.window)
        agent.page = .log
        _ = await waitFor { agent.logEntries.count == 7 && agent.logArchives.count == 3 }
        await noteSortable("Agent’s Log", ["", "Date", "Message"], in: controller.window)
        check("sqlserver admin data: alerts say Linux has none; operators, proxies and Agent's log and its archives are read",
              agent.pageProblems[.alerts] == "SQL Server on Linux has no SQL Server Agent alerts." && agent.operators.first?.name == "DBA team"
                  && agent.proxies.first?.name == "Backup copier" && agent.logEntries.count == 7 && agent.logArchives.count == 3,
              "\(agent.operators.count) operators, \(agent.proxies.count) proxies, \(agent.logEntries.count) log entries")
        agent.logSearch = "deadlock"
        agent.loadLog()
        let searched = await waitFor { agent.logEntries.count == 1 }
        check("sqlserver admin data: …Agent's log searched on the server", searched, "\(agent.logEntries.count) entries")
        agent.logSearch = ""
        agent.page = .jobs

        // The job sheet.
        agent.editJob(nightly.id)
        let opened = await waitFor { SQLServerJobSheetModel.shown?.old != nil }
        if opened, let sheet = SQLServerJobSheetModel.shown, let old = sheet.old {
            check("sqlserver admin data: Edit Job… reads the job's steps, schedules and notifications, and has nothing to save until something changes",
                  sheet.draft.steps.map(\.name) == ["Back up pugshop", "Verify the backup"] && sheet.draft.schedules.map(\.name) == ["Nightly 02:00"]
                      && sheet.draft.notifications.emailOperator == "DBA team" && !sheet.hasChanges && sheet.sql == "-- Nothing has changed.",
                  sheet.sql)
            sheet.draft.description = "Backs up pugshop every night, then checks the backup."
            sheet.selectedStepID = 2
            sheet.updateStep { $0.retryAttempts = 2 }
            check("sqlserver admin data: …and saves only what changed, in one transaction",
                  sheet.sql == SQLServerAgentStatements.changes(from: old, to: sheet.draft) && sheet.sql.contains("sp_update_job ")
                      && sheet.sql.contains("sp_update_jobstep") && !sheet.sql.contains("sp_add_job "),
                  sheet.sql)
            sheet.close()
        } else {
            check("sqlserver admin data: Edit Job… reads the job's steps, schedules and notifications, and has nothing to save until something changes", false)
        }
        controller.newAgentJob(nil)
        if let sheet = SQLServerJobSheetModel.shown, sheet.isNew {
            let unnamed = sheet.problems
            sheet.draft.name = "puggledb_t_job"
            sheet.updateStep { $0.command = "SELECT 1;" }
            sheet.draft.schedules.append(SQLServerAgentSchedule(name: "puggledb_t_daily", frequency: .daily(every: 1),
                                                                dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)),
                                                                startDate: SQLServerAgentDay(year: 2026, month: 12, day: 1)))
            check("sqlserver admin data: New Job… makes the job, its step and its schedule in one transaction",
                  !unnamed.isEmpty && sheet.problems.isEmpty && sheet.sql == SQLServerAgentStatements.createJob(sheet.draft)
                      && sheet.sql.contains("sp_add_job ") && sheet.sql.contains("sp_add_jobstep") && sheet.sql.contains("sp_add_jobserver")
                      && sheet.sql.contains("puggledb_t_daily"),
                  sheet.sql)
            SampleSQLServer.recorder.clear()
            await sheet.save()
            check("sqlserver admin data: …and says so once it's made", SQLServerJobSheetModel.shown == nil && agent.notice?.text == "“puggledb_t_job” was made."
                  && sentToSample.contains { $0.contains("sp_add_job ") }, sheet.failure ?? "")
            sheet.close()
        } else {
            check("sqlserver admin data: New Job… makes the job, its step and its schedule in one transaction", false)
        }

        // The schedule sheet.
        let schedule = SQLServerScheduleSheetModel.present(SampleAgent.sharedSchedules[2], isNew: false, over: controller.presentingWindow) { _ in }
        let repeating = schedule.kind == .daily && schedule.repeats && schedule.repeatEvery == 15 && schedule.repeatUnit == .minutes
        schedule.kind = .weekly
        schedule.weekdays = [.monday, .friday]
        check("sqlserver admin data: the schedule sheet reads a schedule that repeats in the day, and makes a weekly one",
              repeating && schedule.problem == nil && schedule.schedule.frequency == .weekly(every: 1, on: [.monday, .friday])
                  && schedule.schedule.dailyFrequency == .every(15, .minutes, from: .midnight, to: .endOfDay),
              schedule.schedule.summary())
        schedule.close()

        // Schedule on the Server, from a task.
        let task = TaskDefinition(name: "puggledb_t_backup", job: .sqlServerBackup(SQLServerBackupTask(connectionID: connection.id, database: "pugshop", kind: .log)),
                                  schedule: TaskSchedule(recurrence: .daily(hour: 1, minute: 30), start: Date()))
        app.tasks.save(task)
        check("sqlserver admin data: SQL Server Agent offers the connection's backup and maintenance tasks to schedule on the server",
              agent.schedulableTasks.contains { $0.id == task.id } && SQLServerScheduleOnServerModel.canSchedule(task.job)
                  && !SQLServerScheduleOnServerModel.canSchedule(.sqlServerRestore(SQLServerRestoreTask(connectionID: connection.id, backupFiles: [], targetDatabase: "x"))))
        agent.schedule(task)
        if let onServer = SQLServerScheduleOnServerModel.shown {
            let connected = await waitFor { onServer.server != nil }
            check("sqlserver admin data: Schedule on the Server makes the task a job of T-SQL steps, on the task's schedule in the server's time, "
                  + "and offers to turn the task's own schedule off",
                  connected && onServer.problems.isEmpty && onServer.jobName == "PuggleDB: puggledb_t_backup" && onServer.turnsOffTaskSchedule
                      && onServer.sql.contains("BACKUP LOG [pugshop]") && onServer.sql.contains("sp_add_jobschedule") && onServer.schedules.count == 1,
                  onServer.problems.joined(separator: " ") + "\n" + onServer.sql)
            SampleSQLServer.recorder.clear()
            await onServer.create()
            let turnedOff = app.tasks.library[task.id]?.schedule?.isEnabled == false
            check("sqlserver admin data: …makes it, and turns the task's own schedule off", onServer.isDone && turnedOff
                  && sentToSample.contains { $0.contains("sp_add_job ") }, onServer.failure ?? "")
            onServer.close()
        } else {
            check("sqlserver admin data: Schedule on the Server makes the task a job of T-SQL steps, on the task's schedule in the server's time, "
                  + "and offers to turn the task's own schedule off", false)
        }
    }

    // MARK: Extended Events

    /// Extended Events on an Azure SQL Database connection for a database other than the connection's own: what the tab,
    /// its session sheet and its live data tab read and run goes to connections to that database, which keeps its
    /// sessions to itself.
    private static func checkEventsOfAnotherAzureDatabase(controller: SQLServerWindowController, azure: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let name = "sqlserver admin data: on Azure SQL Database, Extended Events for a database other than the connection's lists, reads, stops, edits, makes, "
            + "watches and drops that database's sessions on connections to it"
        SampleSQLServer.recorder.clear()
        selectDataDatabase("analytics", in: controller, connection: azure)
        controller.showExtendedEvents(nil)
        guard let events = workspace.selectedTab?.model as? SQLServerEventsTabModel, events.connection === azure, events.database == "analytics",
              workspace.selectedTab?.identity == SQLServerEventsTabModel.identity(database: "analytics") else {
            check(name, false, "no Extended Events tab for analytics")
            return
        }
        defer {
            closeDataSheets()
            workspace.closeTabs { $0.model === events || ($0.model as? SQLServerLiveDataTabModel)?.connection === azure }
        }
        if !events.hasLoaded && !events.isLoading { events.load() }
        _ = await waitFor { events.hasLoaded && !events.isLoading }
        events.select("pugshop_waits")
        _ = await waitFor { events.selected?.name == "pugshop_waits" }
        events.readTarget()
        let target = await waitFor { events.targetData != nil }

        controller.stopEventSession(nil)
        var stopped = false
        if let review = await dataReview("Stop the session “pugshop_waits”?") { stopped = await review.run() }

        events.editSelected()
        let edited = await waitFor { SQLServerSessionSheetModel.shown?.old != nil && SQLServerSessionSheetModel.shown?.library != nil }
        let editedIn = SQLServerSessionSheetModel.shown?.database
        SQLServerSessionSheetModel.shown?.close()

        events.newSession()
        var made = false
        if let sheet = SQLServerSessionSheetModel.shown, sheet.isNew {
            _ = await waitFor { sheet.library != nil }
            sheet.definition.name = "puggledb_t_waits"
            sheet.template = .errors
            await sheet.save()
            made = SQLServerSessionSheetModel.shown == nil && events.notice?.text == "The session “puggledb_t_waits” was made."
            sheet.close()
        }

        events.select("pugshop_waits")
        _ = await waitFor { events.selected?.name == "pugshop_waits" }
        controller.watchEventSession(nil)
        let watching = await waitFor { workspace.selectedTab?.model is SQLServerLiveDataTabModel }
        let live = workspace.selectedTab?.model as? SQLServerLiveDataTabModel
        let liveIdentity = workspace.selectedTab?.identity
        live?.start()
        let read = await waitFor { live?.events.isEmpty == false }
        live?.pause()
        if let live { workspace.closeTabs { $0.model === live } }

        events.dropSelected()
        var dropped = false
        if let review = await dataReview("Drop the session “pugshop_waits”?") { dropped = await review.run() }

        let sessionRuns = SampleSQLServer.recorder.requests.filter { request in
            request.server.isAzureSQLDatabase && (request.key.contains("event_session") || request.key.contains("event session") || request.key.contains("dm_xe_"))
        }
        func sent(_ text: String) -> Bool { sessionRuns.contains { $0.key.contains(text) } }
        let elsewhere = sessionRuns.filter { $0.database != "analytics" }
        check(name, target && stopped && edited && editedIn == "analytics" && made && watching && read && dropped && elsewhere.isEmpty
                  && sent("from sys.database_event_sessions as s left join") && sent("declare @id int = (select event_session_id from sys.database_event_sessions")
                  && sent("from sys.dm_xe_objects as o") && sent("t.target_data) as target_data from sys.dm_xe_database_sessions")
                  && sent("as target_data, s.dropped_event_count from sys.dm_xe_database_sessions")
                  && sent("alter event session [pugshop_waits] on database state = stop") && sent("create event session [puggledb_t_waits] on database")
                  && sent("drop event session [pugshop_waits] on database"),
              "target \(target), stopped \(stopped), edited \(edited) in \(editedIn ?? "none"), made \(made), watched \(watching && read), dropped \(dropped) · "
                  + elsewhere.map { $0.database + ": " + String($0.sql.prefix(60)) }.joined(separator: " · "))
        check("sqlserver admin data: …and its live data tab names that database",
              liveIdentity == SQLServerLiveDataTabModel.identity(scope: .database, database: "analytics", name: "pugshop_waits") && live?.database == "analytics"
                  && liveIdentity != SQLServerLiveDataTabModel.identity(scope: .database, database: "pugshop", name: "pugshop_waits"),
              liveIdentity ?? "no live data tab")
    }

    private static func checkEventsOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        typealias S = SQLServerWindowController
        let workspace = controller.workspace
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.showExtendedEvents(nil)
        guard let events = workspace.selectedTab?.model as? SQLServerEventsTabModel else {
            check("sqlserver admin data: Extended Events opens its tab", false)
            return
        }
        defer { workspace.closeTabs { $0.model === events || $0.model is SQLServerLiveDataTabModel } }
        if !events.hasLoaded && !events.isLoading { events.load() }
        let loaded = await waitFor { events.sessions.count == 4 }
        func session(_ name: String) -> SQLServerXESession? { events.sessions.first { $0.name == name } }
        check("sqlserver admin data: Extended Events lists the server's sessions, whether each runs, and which SQL Server ships itself",
              loaded && workspace.selectedTab?.identity == "sqlserver.events" && events.scope == .server && session("pugshop_errors")?.isRunning == true
                  && session("slow_queries")?.isRunning == false && session("system_health")?.isBuiltIn == true && session("pugshop_errors")?.isBuiltIn == false,
              events.sessions.map(\.name).joined(separator: ", "))
        await noteSortable("Sessions", ["Session", "State", "Events"], in: controller.window)

        events.select("slow_queries")
        let stopped = controller.canPerform(#selector(S.startEventSession(_:))) && !controller.canPerform(#selector(S.stopEventSession(_:)))
            && !controller.canPerform(#selector(S.watchEventSession(_:)))
        events.select("pugshop_errors")
        let started = !controller.canPerform(#selector(S.startEventSession(_:))) && controller.canPerform(#selector(S.stopEventSession(_:)))
            && controller.canPerform(#selector(S.watchEventSession(_:)))
        check("sqlserver admin data: a stopped session can be started, and a running one stopped or watched", stopped && started)

        events.readTarget()
        let target = await waitFor { events.targetData != nil }
        var targetEvents = 0
        if case .events(let list, _, _)? = events.targetData { targetEvents = list.count }
        check("sqlserver admin data: a running session's ring buffer is read", target && targetEvents > 0, "\(targetEvents) events")
        await noteSortable("Ring Buffer", ["Time", "Event", "Fields"], in: controller.window)

        events.select("slow_queries")
        controller.startEventSession(nil)
        if let review = await dataReview("Start the session “slow_queries”?") {
            check("sqlserver admin data: Start Session shows its ALTER EVENT SESSION first",
                  review.change.statements == kept(SQLServerXESessions.stateSQL("slow_queries", scope: .server, start: true)), review.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await review.run()
            check("sqlserver admin data: …and starts it, on a connection to master as the server's sessions are",
                  ran && SampleSQLServer.recorder.requests.contains { $0.sql.hasPrefix("ALTER EVENT SESSION [slow_queries] ON SERVER STATE = START") && $0.database == "master" },
                  review.problem ?? "")
        } else {
            check("sqlserver admin data: Start Session shows its ALTER EVENT SESSION first", false)
        }

        events.editSelected()
        let opened = await waitFor { SQLServerSessionSheetModel.shown?.old != nil && SQLServerSessionSheetModel.shown?.library != nil }
        if opened, let sheet = SQLServerSessionSheetModel.shown, let old = sheet.old {
            var file = ""
            if case .eventFile(let path, _, _)? = sheet.definition.targets.first { file = path }
            check("sqlserver admin data: Edit Session… reads the session's events, filters and event file, and the server's event library",
                  sheet.definition.events.map(\.name) == ["rpc_completed", "sql_batch_completed"] && file == "/var/opt/mssql/log/slow_queries.xel"
                      && sheet.sql == "-- Nothing has changed." && (sheet.library?.events.count ?? 0) == 14,
                  sheet.sql + " · " + file)
            sheet.definition.options.maxDispatchLatencySeconds = 10
            check("sqlserver admin data: …and changes only what changed, as ALTER EVENT SESSION",
                  sheet.statements == SQLServerXESessions.alterSQL(from: old, to: sheet.definition, isRunning: false)
                      && sheet.statements.first?.hasPrefix("ALTER EVENT SESSION [slow_queries] ON SERVER") == true,
                  sheet.sql)
            sheet.close()
        } else {
            check("sqlserver admin data: Edit Session… reads the session's events, filters and event file, and the server's event library", false)
        }

        events.newSession()
        if let sheet = SQLServerSessionSheetModel.shown, sheet.isNew {
            _ = await waitFor { sheet.library != nil }
            sheet.definition.name = "puggledb_t_errors"
            sheet.template = .errors
            let fromTemplate = sheet.definition.events.contains { $0.name == "error_reported" } && sheet.definition.name == "puggledb_t_errors"
            sheet.addEvent("sqlserver.attention")
            sheet.selectedEventID = "sqlserver.attention"
            var draft = SQLServerXEPredicateDraft(nil)
            draft.conditions = [.init(field: "sqlserver.database_name", test: .compare(.equal), value: "pugshop")]
            sheet.setPredicate(draft)
            let attention = sheet.definition.events.first { $0.name == "attention" }
            check("sqlserver admin data: New Session… starts from a template, adds events from the library with the usual global fields and a filter, "
                  + "and makes and starts the session",
                  fromTemplate && attention?.actions.contains("sqlserver.client_app_name") == true && attention?.predicate != nil && sheet.problems.isEmpty
                      && sheet.statements == [SQLServerXESessions.createSQL(sheet.definition),
                                              SQLServerXESessions.stateSQL("puggledb_t_errors", scope: .server, start: true)]
                      && sheet.sql.contains("ADD EVENT sqlserver.attention"),
                  sheet.problems.joined(separator: " ") + "\n" + sheet.sql)
            SampleSQLServer.recorder.clear()
            await sheet.save()
            check("sqlserver admin data: …and says so once it's made", SQLServerSessionSheetModel.shown == nil
                  && events.notice?.text == "The session “puggledb_t_errors” was made." && sentToSample.contains { $0.hasPrefix("CREATE EVENT SESSION [puggledb_t_errors]") },
                  sheet.failure ?? "")
            sheet.close()
        } else {
            check("sqlserver admin data: New Session… starts from a template, adds events from the library with the usual global fields and a filter, "
                  + "and makes and starts the session", false)
        }

        events.select("system_health")
        _ = await waitFor { events.selected?.name == "system_health" }
        events.dropSelected()
        if let review = await dataReview("Drop the session “system_health”?") {
            check("sqlserver admin data: Drop Session… warns about a session SQL Server ships", review.warning?.contains("ships and uses") == true
                  && review.change.statements == kept(SQLServerXESessions.dropSQL("system_health", scope: .server)), review.warning ?? "")
            review.close()
        } else {
            check("sqlserver admin data: Drop Session… warns about a session SQL Server ships", false)
        }

        // Live data.
        events.select("pugshop_errors")
        _ = await waitFor { events.selected?.name == "pugshop_errors" }
        controller.watchEventSession(nil)
        let watching = await waitFor { workspace.selectedTab?.model is SQLServerLiveDataTabModel }
        guard watching, let live = workspace.selectedTab?.model as? SQLServerLiveDataTabModel else {
            check("sqlserver admin data: Watch Live Data opens the session's events in a tab of their own", false)
            return
        }
        live.start()
        let first = await waitFor { !live.events.isEmpty }
        let count = live.events.count
        let more = await waitFor(6) { live.events.count > count }
        check("sqlserver admin data: Watch Live Data reads the session's new events every second and a half, without repeating any, an error's message first",
              first && more && workspace.selectedTab?.identity == #"sqlserver.events.live:"server".*."pugshop_errors""# && live.source == .ringBuffer
                  && Set(live.events.map(\.id)).count == live.events.count && live.events.first?.name == "error_reported"
                  && SQLServerLiveDataTabModel.summary(live.events[0]).contains("REFERENCE constraint"),
              "\(count) then \(live.events.count) events · " + (live.events.first.map(SQLServerLiveDataTabModel.summary) ?? ""))
        await noteSortable("Live Data", ["Time", "Event", "What"], in: controller.window)
        live.pause()
        let paused = live.events.count
        try? await Task.sleep(for: .milliseconds(1700))
        check("sqlserver admin data: …and stops reading when paused", live.isPaused && live.events.count == paused)
        workspace.closeTabs { $0.model === live }
    }

    // MARK: Query Profiler

    private static func checkProfilerOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        typealias S = SQLServerWindowController
        let workspace = controller.workspace
        guard let window = controller.window else { return }
        selectDataDatabase("pugshop", in: controller, connection: connection)
        SampleSQLServer.recorder.clear()
        _ = (window.firstResponder ?? window).tryToPerform(#selector(S.showQueryProfiler(_:)), with: nil)
        guard let profiler = workspace.selectedTab?.model as? SQLServerProfilerTabModel else {
            check("sqlserver admin data: Query Profiler opens its tab, from the window's responder chain", false)
            return
        }
        defer { workspace.closeTabs { $0.model === profiler } }
        await profiler.cleanUpLeftoversOnce()
        let leftover = "puggledb_profiler_77_20261130081500123"
        let cleaned = await waitFor { sentToSample.contains { $0.hasPrefix("DROP EVENT SESSION [\(leftover)]") } }
        check("sqlserver admin data: the Query Profiler drops a session a crash left behind, once per connection, and says so",
              cleaned && workspace.selectedTab?.identity == "sqlserver.profiler" && connection.adminData.hasCleanedUpProfilers
                  && profiler.notice?.text.contains(leftover) == true,
              profiler.notice?.text ?? sentToSample.joined(separator: " | "))
        SampleSQLServer.recorder.clear()
        await profiler.cleanUpLeftoversOnce()
        check("sqlserver admin data: …and doesn't look again", sentToSample.isEmpty)

        profiler.filterDatabase = "pugshop"
        profiler.filterMinimumMS = "100"
        check("sqlserver admin data: the Query Profiler shows the session it makes, its filters done on the server",
              profiler.previewSQL.hasPrefix("CREATE EVENT SESSION [puggledb_profiler_") && profiler.previewSQL.contains("N'pugshop'")
                  && profiler.previewSQL.contains("100000") && controller.canPerform(#selector(S.startProfiler(_:)))
                  && !controller.canPerform(#selector(S.stopProfiler(_:))),
              profiler.previewSQL)
        profiler.filterDatabase = ""
        profiler.filterMinimumMS = ""
        SampleSQLServer.recorder.clear()
        controller.startProfiler(nil)
        let running = await waitFor { profiler.state == .running }
        let name = profiler.sessionName ?? ""
        let reading = await waitFor(6) { !profiler.events.isEmpty }
        check("sqlserver admin data: Start Profiler makes and starts its session on a connection of its own, and reads its events every second",
              running && reading && name.hasPrefix("puggledb_profiler_") && sentToSample.contains { $0.hasPrefix("CREATE EVENT SESSION [\(name)]") }
                  && profiler.events.contains { $0.text?.contains("dbo.Orders") == true },
              profiler.notice?.text ?? "\(profiler.events.count) events")
        await noteSortable("Query Profiler", ["Event", "Text", "Application"], in: window)
        controller.pauseProfiler(nil)
        let resume = NSMenuItem(title: "Start Profiler", action: #selector(S.startProfiler(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(resume)
        check("sqlserver admin data: Pause Profiler keeps its session, and Start Profiler becomes Resume Profiler",
              profiler.state == .paused && resume.title == "Resume Profiler" && profiler.sessionName == name)
        controller.startProfiler(nil)
        check("sqlserver admin data: …which reads again", profiler.state == .running && profiler.sessionName == name)
        let csv = SQLServerProfilerTabModel.csv(profiler.events)
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)
        let withCommas = profiler.events.compactMap(\.text).filter { $0.contains(",") }
        check("sqlserver admin data: Save Profiler Log… writes the events as CSV, quoting text with commas",
              lines.first?.hasPrefix("Time,Event,Text,Application") == true && lines.count == profiler.events.count + 2 && !withCommas.isEmpty
                  && withCommas.allSatisfy { csv.contains("\"" + $0 + "\"") },
              "\(lines.count) lines")
        SampleSQLServer.recorder.clear()
        controller.stopProfiler(nil)
        let dropped = await waitFor { sentToSample.contains { $0.hasPrefix("DROP EVENT SESSION [\(name)]") } }
        check("sqlserver admin data: Stop Profiler drops its session, keeping the events shown",
              dropped && profiler.state == .stopped && profiler.sessionName == nil && !profiler.events.isEmpty, sentToSample.joined(separator: " | "))
        controller.clearProfiler(nil)
        profiler.start()
        _ = await waitFor { profiler.state == .running }
        let second = profiler.sessionName ?? ""
        SampleSQLServer.recorder.clear()
        workspace.closeTabs { $0.model === profiler }
        let closed = await waitFor { sentToSample.contains { $0.hasPrefix("DROP EVENT SESSION [\(second)]") } }
        check("sqlserver admin data: closing the Query Profiler's tab drops its session too", closed && !second.isEmpty && profiler.state == .stopped)
    }

    // MARK: Query Store

    private static func checkQueryStoreOnSample(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        typealias S = SQLServerWindowController
        let workspace = controller.workspace
        guard let server = connection.sqlServerInfo else { return }
        selectDataDatabase("pugshop", in: controller, connection: connection)
        controller.showQueryStore(nil)
        guard let store = workspace.selectedTab?.model as? SQLServerQueryStoreTabModel else {
            check("sqlserver admin data: Query Store opens its tab", false)
            return
        }
        defer { workspace.closeTabs { $0.model === store } }
        if !store.hasLoaded && !store.isLoading { store.load() }
        let loaded = await waitFor { store.status != nil && store.queries.count == 4 && store.plans.count == 2 }
        check("sqlserver admin data: Query Store shows its state and the top resource consuming queries, the first one's plans with the forced one chosen",
              loaded && workspace.selectedTab?.identity == "sqlserver.querystore:pugshop" && store.statusText.contains("read-write")
                  && store.queries.map(\.queryID) == [917, 918, 919, 920] && store.selectedQueryID == 917 && store.plans.map(\.planID) == [9171, 9172]
                  && store.selectedPlanID == 9172 && store.selectedPlan?.isForced == true && !store.planPoints.isEmpty,
              store.notice?.text ?? store.statusText)
        await noteSortable("Top Resource Consuming Queries", ["Query", "Text"], in: controller.window)
        await noteSortable("Plans", ["Plan", "Parallel"], in: controller.window)

        store.report = .regressed
        let regressed = await waitFor { store.regressions.count == 2 }
        await noteSortable("Regressed Queries", ["Query", "Text", "Recent"], in: controller.window)
        store.report = .overall
        let overall = await waitFor { store.intervals.count == 120 }
        store.report = .forcedPlans
        let forced = await waitFor { store.forcedPlans.count == 1 }
        await noteSortable("Forced Plans", ["Query", "Plan", "Text"], in: controller.window)
        store.report = .waits
        let waits = await waitFor { store.waitCategories.count == 4 && !store.waitingQueries.isEmpty }
        await noteSortable("Wait Statistics", ["Category", "Waited"], in: controller.window)
        store.report = .tracked
        store.trackedSearch = "Products"
        store.findTracked()
        let tracked = await waitFor { store.foundQueries.map(\.queryID) == [918] && store.selectedQueryID == 918 && store.plans.count == 1 }
        check("sqlserver admin data: the regressed, overall, forced plans, wait statistics and tracked queries reports read their figures",
              regressed && overall && store.rangeChoice == .month && forced && store.forcedPlans.first?.plan.planID == 9172 && waits
                  && store.selectedWaitCategory == 1 && tracked,
              "regressed \(regressed), overall \(overall), forced \(forced), waits \(waits), tracked \(tracked) " + (store.notice?.text ?? ""))
        check("sqlserver admin data: …with a query's Query Store hints", store.selectedHints.first?.hints == "OPTION(RECOMPILE)" && store.offersHints)
        store.clearHints()
        if let review = await dataReview("Clear query 918’s hints?") {
            check("sqlserver admin data: Clear Hints… shows its procedure call", review.change.statements == kept(SQLServerQueryStore.clearHintsSQL(query: 918)),
                  review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Clear Hints… shows its procedure call", false)
        }
        store.removeSelectedQuery()
        if let review = await dataReview("Remove query 918 from Query Store?") {
            check("sqlserver admin data: Remove Query… shows its procedure call", review.isDestructive
                  && review.change.statements == kept(SQLServerQueryStore.removeQuerySQL(918)), review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Remove Query… shows its procedure call", false)
        }

        // Forcing plans.
        store.report = .topConsuming
        _ = await waitFor { store.selectedQueryID == 917 && store.plans.count == 2 }
        store.selectedPlanID = 9171
        let canForce = controller.canPerform(#selector(S.forceQueryStorePlan(_:))) && !controller.canPerform(#selector(S.unforceQueryStorePlan(_:)))
        controller.forceQueryStorePlan(nil)
        if let review = await dataReview("Force plan 9171 for query 917?") {
            check("sqlserver admin data: Force Plan shows sp_query_store_force_plan for the selected plan",
                  canForce && review.change.statements == kept(SQLServerQueryStore.forcePlanSQL(query: 917, plan: 9171, server: server)), review.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await review.run()
            check("sqlserver admin data: …and forces it", ran && sentToSample.contains { $0.contains("sp_query_store_force_plan") }
                  && store.notice?.text == "Plan 9171 is forced for query 917.", review.problem ?? "")
        } else {
            check("sqlserver admin data: Force Plan shows sp_query_store_force_plan for the selected plan", false)
        }
        _ = await waitFor { store.plans.count == 2 }
        store.selectedPlanID = 9172
        controller.unforceQueryStorePlan(nil)
        if let review = await dataReview("Unforce plan 9172 for query 917?") {
            check("sqlserver admin data: Unforce Plan shows its procedure call", review.change.statements == kept(SQLServerQueryStore.unforcePlanSQL(query: 917, plan: 9172)),
                  review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Unforce Plan shows its procedure call", false)
        }

        // Settings.
        controller.showQueryStoreSettings(nil)
        if let settings = SQLServerQueryStoreSettingsModel.shown {
            let unchanged = !settings.hasChanges
            settings.settings.maxSizeMB = 2000
            settings.settings.captureMode = .all
            check("sqlserver admin data: Query Store Settings… shows the ALTER DATABASE its changes make",
                  unchanged && settings.problems.isEmpty && settings.sql == SQLServerQueryStore.settingsSQL(settings.settings, database: "pugshop", server: server)
                      && settings.sql.contains("MAX_STORAGE_SIZE_MB = 2000") && settings.sql.contains("QUERY_CAPTURE_MODE = ALL") && settings.offersCustomCapture,
                  settings.sql)
            SampleSQLServer.recorder.clear()
            await settings.apply()
            check("sqlserver admin data: …applies it and reads Query Store's state again", SQLServerQueryStoreSettingsModel.shown == nil && settings.failure == nil
                  && sentToSample.contains { $0.hasPrefix("ALTER DATABASE [pugshop] SET QUERY_STORE") }, settings.failure ?? "")
            settings.close()
        } else {
            check("sqlserver admin data: Query Store Settings… shows the ALTER DATABASE its changes make", false)
        }

        // Plans open in the Plans area.
        store.selectedPlanID = 9171
        check("sqlserver admin data: Compare puts the selected plan beside the forced one", store.comparisonPair.map { $0 == (9172, 9171) } == true)
        store.openPlan(9171)
        let plan = await waitFor { (workspace.selectedTab?.model as? RelationalPlanTabModel)?.document.plan != nil }
        check("sqlserver admin data: Open Plan shows the stored plan in a plan tab", plan && workspace.selectedTab?.area == .plans)
        workspace.closeTabs { $0.model is RelationalPlanTabModel }
        store.comparePlans()
        let compared = await waitFor { workspace.selectedTab?.model is RelationalPlanComparisonTabModel }
        check("sqlserver admin data: Compare shows the two plans side by side", compared)
        workspace.closeTabs { $0.model is RelationalPlanComparisonTabModel }

        store.purge()
        if let review = await dataReview("Purge “pugshop”’s Query Store?") {
            check("sqlserver admin data: Purge… shows its ALTER DATABASE", review.isDestructive
                  && review.change.statements == kept(SQLServerQueryStore.purgeSQL(database: "pugshop", server: server)), review.change.script)
            review.close()
        } else {
            check("sqlserver admin data: Purge… shows its ALTER DATABASE", false)
        }
    }

    // MARK: Backup and restore tasks

    private static func checkBackupTasksOnSample(app: AppModel, connection: RelationalOpenConnection) {
        let backup = TaskDefinition(name: "puggledb_t_nightly", job: .sqlServerBackup(SQLServerBackupTask(connectionID: connection.id, database: "pugshop")))
        let restore = TaskDefinition(name: "puggledb_t_check", job: .sqlServerRestore(SQLServerRestoreTask(connectionID: connection.id, backupFiles: [],
                                                                                                          targetDatabase: "pugshop_test")))
        app.tasks.save(backup)
        app.tasks.save(restore)
        let tasks = TasksWindowState(model: app.tasks)
        tasks.selection = [backup.id]
        let offered = tasks.selectedIsSQLServerBackup
        tasks.editSQLServerBackupTask()
        guard offered, let editor = tasks.editingSQLServerBackup, editor.kind == .backup else {
            check("sqlserver admin data: the Tasks window edits a SQL Server backup task in its own editor", false)
            return
        }
        check("sqlserver admin data: the Tasks window edits a SQL Server backup task in its own editor, offering the open connection's databases",
              editor.database == "pugshop" && editor.databaseNames.contains("analytics") && !editor.databaseNames.contains("tempdb"))
        editor.backupKind = .differential
        editor.copyOnly = true
        let copyOnly = editor.editedJob() == nil && editor.problem != nil
        editor.copyOnly = false
        editor.fileNameTemplate = "nightly/{database}.bak"
        let badName = editor.editedJob() == nil && editor.problem != nil
        editor.backupKind = .log
        editor.folder = "/var/opt/mssql/backup/nightly"
        editor.fileNameTemplate = "{database}_{kind}_{date}.trn"
        editor.keepsForDays = true
        editor.retainDays = 7
        let example = editor.exampleFileName
        let saved = editor.save()
        var savedBackup: SQLServerBackupTask?
        if case .sqlServerBackup(let task)? = app.tasks.library[backup.id]?.job { savedBackup = task }
        check("sqlserver admin data: …refuses a copy-only differential and a file name with a folder, and saves the kind, folder, dated name and expiry",
              copyOnly && badName && saved && savedBackup?.kind == .log && savedBackup?.folder == "/var/opt/mssql/backup/nightly"
                  && savedBackup?.fileNameTemplate == "{database}_{kind}_{date}.trn" && savedBackup?.retainDays == 7 && example.hasPrefix("pugshop_log_"),
              (editor.problem ?? "") + " · " + example)
        tasks.editingSQLServerBackup = nil

        tasks.selection = [restore.id]
        tasks.editSQLServerBackupTask()
        guard let restoring = tasks.editingSQLServerBackup, restoring.kind == .restore else {
            check("sqlserver admin data: …and a restore task", false)
            return
        }
        let noFiles = restoring.editedJob() == nil && restoring.problem == "Add the backup files to restore from."
        restoring.typedFile = "/var/opt/mssql/backup/pugshop_full.bak"
        restoring.addTypedFile()
        restoring.targetDatabase = "master"
        let master = restoring.editedJob() == nil && restoring.problem == "PuggleDB doesn’t restore master."
        restoring.targetDatabase = "puggledb_t_check"
        restoring.checksIntegrity = true
        restoring.dropsAfterwards = true
        let restoreSaved = restoring.save()
        var savedRestore: SQLServerRestoreTask?
        if case .sqlServerRestore(let task)? = app.tasks.library[restore.id]?.job { savedRestore = task }
        check("sqlserver admin data: …and a restore task: its backup files, the database it makes, and a test restore that checks it and drops it",
              noFiles && master && restoreSaved && savedRestore?.backupFiles == ["/var/opt/mssql/backup/pugshop_full.bak"]
                  && savedRestore?.targetDatabase == "puggledb_t_check" && savedRestore?.checksIntegrity == true && savedRestore?.dropsAfterwards == true,
              restoring.problem ?? "")
        tasks.editingSQLServerBackup = nil
    }

    // MARK: On a real server

    static func checkSQLServerAdminData(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session, connection.sqlServerSession != nil else {
            check("sqlserver admin data: the real server's connection is connected", false)
            return
        }
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let databases = ["puggledb_t_data", "puggledb_t_data_copy"]
        var files: [String] = []
        await dropLiveScratch(databases, files: [], session: session)
        await checkLiveData(controller: controller, connection: connection, files: &files)
        closeDataSheets()
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.treeSelection = .connection(connection.id)
        await dropLiveScratch(databases, files: files, session: session)
        _ = try? await session.execute("""
            IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'puggledb_t_job') EXEC msdb.dbo.sp_delete_job @job_name = N'puggledb_t_job';
            IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'puggledb_t_xe') DROP EVENT SESSION [puggledb_t_xe] ON SERVER;
            """, in: "master")
        let left = (try? await session.query("""
            SELECT (SELECT COUNT(*) FROM sys.databases WHERE name LIKE N'puggledb[_]t[_]data%')
                 + (SELECT COUNT(*) FROM msdb.dbo.sysjobs WHERE name = N'puggledb_t_job')
                 + (SELECT COUNT(*) FROM sys.server_event_sessions WHERE name = N'puggledb_t_xe' OR name LIKE N'puggledb[_]profiler[_]%')
            """, in: "master"))?.rows.first?.first ?? nil
        check("sqlserver admin data: the real server is left as it was: no scratch databases, jobs or event sessions", left == "0", left ?? "nil")
        await connection.refreshDatabases()
    }

    /// Drops the scratch databases and deletes their backup files and history.
    private static func dropLiveScratch(_ databases: [String], files: [String], session: any RelationalSession) async {
        for database in databases {
            _ = try? await session.execute("""
                IF DB_ID(N'\(database)') IS NOT NULL
                BEGIN
                    ALTER DATABASE [\(database)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                    DROP DATABASE [\(database)];
                END
                EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'\(database)';
                """, in: "master")
        }
        for file in files {
            _ = try? await session.execute("EXEC master.dbo.xp_delete_file 0, N'\(file.replacingOccurrences(of: "'", with: "''"))';", in: "master")
        }
    }

    /// The real server's checks, recording the backup files they make (to delete afterwards).
    private static func checkLiveData(controller: SQLServerWindowController, connection: RelationalOpenConnection, files: inout [String]) async {
        guard let session = connection.session else { return }
        let workspace = controller.workspace
        let source = "puggledb_t_data"
        let copy = "puggledb_t_data_copy"
        func scalar(_ sql: String, in database: String = "master") async -> String? {
            ((try? await session.query(sql, in: database))?.rows.first?.first ?? nil)
        }
        do {
            _ = try await session.execute("CREATE DATABASE [\(source)];", in: "master")
            _ = try await session.execute("ALTER DATABASE [\(source)] SET RECOVERY FULL;", in: "master")
            _ = try await session.execute("""
                CREATE TABLE dbo.puggledb_t_rows (id int IDENTITY PRIMARY KEY, note nvarchar(50) NOT NULL);
                INSERT INTO dbo.puggledb_t_rows (note) VALUES (N'one'), (N'two');
                """, in: source)
        } catch {
            check("sqlserver admin data: a scratch database is made on the real server", false, error.localizedDescription)
            return
        }
        await connection.refreshDatabases()
        _ = await waitFor { connection.database(source) != nil }

        // MARK: Backups
        let backup = SQLServerBackupSheetModel.present(connection: connection, database: source, controller: controller)
        let read = await waitFor(15) { backup.facts != nil && !backup.destinations.isEmpty }
        check("sqlserver admin data: the real server's Back Up sheet reads a new database's full recovery model, with no log chain before its first full backup",
              read && backup.facts?.recoveryModel.uppercased() == "FULL" && backup.facts?.hasLogChain == false && backup.kind == .full,
              backup.factsText)
        await backup.run()
        files += backup.destinations.map(\.path)
        check("sqlserver admin data: the real server backs up the database in full and verifies it, and msdb shows it",
              backup.result != nil && backup.failure == nil && backup.lastBackups?.lastFull != nil, backup.failure ?? "")
        _ = try? await session.execute("INSERT INTO dbo.puggledb_t_rows (note) VALUES (N'three');", in: source)
        backup.kind = .log
        // The full backup started the log chain, which the sheet read again: nothing stands in the log backup's way.
        let logProblems = backup.problems
        await backup.run()
        files += backup.destinations.map(\.path)
        check("sqlserver admin data: …then its log, into a .trn file", logProblems.isEmpty && backup.failure == nil
              && backup.result?.destinations.first?.hasSuffix(".trn") == true, backup.failure ?? logProblems.joined(separator: " "))
        backup.close()

        selectDataDatabase(source, in: controller, connection: connection)
        let history = controller.openBackupHistory(of: source, in: connection)
        history.load()
        let listed = await waitFor(15) { history.hasLoaded && !history.isLoading && history.backups.count == 2 }
        check("sqlserver admin data: the real server's Backup History lists the full and log backups with their files",
              listed && Set(history.backups.map(\.type)) == [.full, .log] && Set(history.backups.flatMap { $0.devices.map(\.path) }) == Set(files),
              history.notice?.text ?? "\(history.backups.count) backups")
        workspace.closeTabs { $0.model === history }

        var chosen: [String] = []
        let browser = SQLServerFolderBrowserModel.present(connection: connection, purpose: .restore, mode: .files(multiple: true, extensions: []),
                                                          title: "Restore From", over: controller.presentingWindow) { chosen = $0 }
        let browsed = await waitFor(15) { !browser.isLoading && !browser.folder.isEmpty && !browser.entries.isEmpty }
        let paths = Set(browser.entries.map(\.path))
        check("sqlserver admin data: the real server's folder browser starts in its backup folder and lists the backup files",
              browsed && files.allSatisfy(paths.contains), browser.problem ?? browser.folder)
        browser.selection = Set(files)
        browser.finish()
        check("sqlserver admin data: …and hands them back", Set(chosen) == Set(files))
        if SQLServerFolderBrowserModel.shown === browser { browser.close() }

        // MARK: Restore
        let restore = SQLServerRestoreSheetModel.present(connection: connection, database: source, controller: controller)
        _ = await waitFor(20) { !restore.isLoading && restore.plan.isRunnable && !restore.filesInBackup.isEmpty }
        restore.typeTarget(copy)
        let planned = await waitFor(10) { restore.problems.isEmpty && restore.script != nil }
        check("sqlserver admin data: the real server's restore plan is the full backup and the log backup, under a new name with its files moved",
              planned && restore.plan.steps.map(\.backup.type) == [.full, .log] && restore.fileMoves.count == 2
                  && restore.fileMoves.allSatisfy { $0.path.contains(copy) },
              restore.problems.joined(separator: " ") + " · " + restore.scriptText)
        await restore.run()
        let rows = await scalar("SELECT COUNT(*) FROM dbo.puggledb_t_rows;", in: copy)
        check("sqlserver admin data: the real server restores it, with the row the log backup kept", restore.result != nil && restore.failure == nil && rows == "3",
              restore.failure ?? "rows: \(rows ?? "none")")
        restore.close()
        _ = await waitFor(10) { connection.database(copy) != nil }

        // MARK: Database tasks
        SQLServerDatabaseTaskSheets.takeOffline(copy, connection: connection, controller: controller)
        if let review = await dataReview("Take “\(copy)” offline?", seconds: 10) {
            let ran = await review.run()
            let state = await scalar("SELECT state_desc FROM sys.databases WHERE name = N'\(copy)';")
            check("sqlserver admin data: the real server takes the copy offline", ran && state == "OFFLINE", review.problem ?? state ?? "")
        } else {
            check("sqlserver admin data: the real server takes the copy offline", false)
        }
        SQLServerDatabaseTaskSheets.bringOnline(copy, connection: connection, controller: controller)
        if let review = await dataReview("Bring “\(copy)” online?", seconds: 10) {
            let ran = await review.run()
            let state = await scalar("SELECT state_desc FROM sys.databases WHERE name = N'\(copy)';")
            check("sqlserver admin data: …and brings it online", ran && state == "ONLINE", review.problem ?? state ?? "")
        } else {
            check("sqlserver admin data: …and brings it online", false)
        }
        let primary = await scalar("SELECT physical_name FROM sys.master_files WHERE database_id = DB_ID(N'\(copy)') AND file_id = 1;") ?? ""
        SQLServerDatabaseTaskSheets.detach(copy, connection: connection, controller: controller)
        if let review = await dataReview("Detach “\(copy)”?", seconds: 10) {
            let ran = await review.run()
            let gone = await scalar("SELECT COUNT(*) FROM sys.databases WHERE name = N'\(copy)';")
            check("sqlserver admin data: the real server detaches the copy, leaving its files", ran && gone == "0" && !primary.isEmpty, review.problem ?? "")
        } else {
            check("sqlserver admin data: the real server detaches the copy, leaving its files", false)
        }
        _ = await waitFor(10) { connection.database(copy) == nil }
        let attach = SQLServerAttachSheetModel.present(connection: connection, controller: controller)
        attach.primaryFile = primary
        await attach.readPrimaryFile()
        check("sqlserver admin data: …reads the database's name and files from its primary file",
              attach.name == copy && attach.files.count == 2 && attach.problems.isEmpty, attach.readProblem ?? attach.problems.joined(separator: " "))
        await attach.run()
        let back = await scalar("SELECT COUNT(*) FROM sys.databases WHERE name = N'\(copy)';")
        check("sqlserver admin data: …and attaches it again", attach.isDone && back == "1", attach.failure ?? "")
        attach.close()
        let shrink = SQLServerShrinkSheetModel.present(database: copy, connection: connection, controller: controller)
        _ = await waitFor(10) { shrink.files.count == 2 }
        shrink.reorganizes = false
        await shrink.run()
        check("sqlserver admin data: the real server shrinks the copy, giving back the free space at its files' ends", shrink.isDone && shrink.failure == nil,
              shrink.failure ?? shrink.loadProblem ?? "")
        shrink.close()

        // MARK: SQL Server Agent
        controller.showAgent(nil)
        if let agent = workspace.selectedTab?.model as? SQLServerAgentTabModel {
            if !agent.hasLoaded && !agent.isLoading { agent.load() }
            let loaded = await waitFor(15) { agent.hasLoaded && agent.status != nil && !agent.isLoading }
            check("sqlserver admin data: the real server's SQL Server Agent runs, and its jobs are listed", loaded && agent.status?.isRunning == true && agent.canChange,
                  agent.notice?.text ?? "")
            agent.newJob()
            if let sheet = SQLServerJobSheetModel.shown {
                sheet.draft.name = "puggledb_t_job"
                sheet.updateStep {
                    $0.name = "puggledb_t_step"
                    $0.command = "SELECT 1;"
                    $0.database = "master"
                }
                await sheet.save()
                let made = await waitFor(10) { agent.jobs.contains { $0.name == "puggledb_t_job" } }
                check("sqlserver admin data: the real server makes a job from the job sheet", made, sheet.failure ?? "")
                sheet.close()
            }
            if let job = agent.jobs.first(where: { $0.name == "puggledb_t_job" }) {
                agent.selectedJobID = job.id
                agent.startSelectedJob()
                if let review = await dataReview("Start “puggledb_t_job”?") { _ = await review.run() }
                agent.historyJobID = job.id
                agent.page = .history
                var succeeded = false
                for _ in 0..<30 where !succeeded {
                    try? await Task.sleep(for: .seconds(1))
                    agent.loadHistory()
                    _ = await waitFor(2) { !agent.isLoading }
                    succeeded = agent.runs.contains { $0.outcome == .succeeded && $0.steps.contains { $0.stepName == "puggledb_t_step" } }
                }
                check("sqlserver admin data: …starts it, and its history shows the run and its step, succeeded", succeeded,
                      agent.runs.map { "\($0.outcome)" }.joined(separator: ", "))
                agent.page = .jobs
                agent.selectedJobID = job.id
                agent.deleteSelectedJob()
                if let review = await dataReview("Delete “puggledb_t_job”?") {
                    let ran = await review.run()
                    let gone = await waitFor(10) { !agent.jobs.contains { $0.name == "puggledb_t_job" } }
                    check("sqlserver admin data: …and deletes it", ran && gone, review.problem ?? "")
                }
            }
            workspace.closeTabs { $0.model === agent }
        }

        // MARK: Extended Events
        controller.showExtendedEvents(nil)
        if let events = workspace.selectedTab?.model as? SQLServerEventsTabModel {
            if !events.hasLoaded && !events.isLoading { events.load() }
            _ = await waitFor(10) { events.hasLoaded && !events.isLoading }
            events.newSession()
            if let sheet = SQLServerSessionSheetModel.shown {
                _ = await waitFor(10) { sheet.library != nil }
                sheet.definition.name = "puggledb_t_xe"
                sheet.template = .errors
                sheet.definition.options.maxDispatchLatencySeconds = 1
                sheet.startsNow = true
                sheet.watchesNow = true
                await sheet.save()
                check("sqlserver admin data: the real server makes and starts an event session from a template", SQLServerSessionSheetModel.shown == nil,
                      sheet.failure ?? sheet.problems.joined(separator: " "))
                sheet.close()
            }
            let watching = await waitFor(10) { workspace.selectedTab?.model is SQLServerLiveDataTabModel }
            if watching, let live = workspace.selectedTab?.model as? SQLServerLiveDataTabModel {
                live.start()
                try? await Task.sleep(for: .milliseconds(500))
                _ = try? await session.execute("RAISERROR(N'puggledb_t_marker', 16, 1);", in: "master")
                let seen = await waitFor(20) { live.events.contains { ($0.fields + $0.actions).contains { $0.display.contains("puggledb_t_marker") } } }
                check("sqlserver admin data: …and its live data shows an error as it's raised", seen, live.notice?.text ?? "\(live.events.count) events")
                workspace.closeTabs { $0.model === live }
            } else {
                check("sqlserver admin data: …and its live data shows an error as it's raised", false, "no live data tab")
            }
            if let tab = workspace.tab(SQLServerEventsTabModel.identity(database: nil), in: connection) { workspace.selectedTabID = tab.id }
            _ = await waitFor(10) { events.sessions.contains { $0.name == "puggledb_t_xe" && $0.isRunning } }
            events.select("puggledb_t_xe")
            events.setSelectedRunning(false)
            if let review = await dataReview("Stop the session “puggledb_t_xe”?") { _ = await review.run() }
            _ = await waitFor(10) { events.sessions.contains { $0.name == "puggledb_t_xe" && !$0.isRunning } }
            events.select("puggledb_t_xe")
            events.dropSelected()
            if let review = await dataReview("Drop the session “puggledb_t_xe”?") {
                let ran = await review.run()
                let gone = await scalar("SELECT COUNT(*) FROM sys.server_event_sessions WHERE name = N'puggledb_t_xe';")
                check("sqlserver admin data: …stops it and drops it", ran && gone == "0", review.problem ?? "")
            }
            workspace.closeTabs { $0.model === events }
        }

        // MARK: Query Profiler
        controller.showQueryProfiler(nil)
        if let profiler = workspace.selectedTab?.model as? SQLServerProfilerTabModel {
            profiler.start()
            let running = await waitFor(15) { profiler.state == .running }
            let name = profiler.sessionName ?? ""
            var seen = false
            for _ in 0..<20 where !seen && running {
                _ = try? await session.execute("SELECT N'puggledb_t_profiled' AS marker;", in: "master")
                seen = await waitFor(1.5) { profiler.events.contains { $0.text?.contains("puggledb_t_profiled") == true } }
            }
            check("sqlserver admin data: the real server's Query Profiler shows a batch another connection runs", running && seen,
                  profiler.notice?.text ?? "\(profiler.events.count) events")
            profiler.stop()
            var gone = false
            for _ in 0..<20 where !gone {
                try? await Task.sleep(for: .milliseconds(250))
                gone = await scalar("SELECT COUNT(*) FROM sys.server_event_sessions WHERE name = N'\(name)';") == "0"
            }
            check("sqlserver admin data: …and Stop drops its session", gone && !name.isEmpty, name)
            workspace.closeTabs { $0.model === profiler }
        }

        // MARK: Query Store
        selectDataDatabase(source, in: controller, connection: connection)
        controller.showQueryStore(nil)
        if let store = workspace.selectedTab?.model as? SQLServerQueryStoreTabModel {
            if !store.hasLoaded && !store.isLoading { store.load() }
            _ = await waitFor(15) { store.status != nil }
            store.editSettings()
            if let settings = SQLServerQueryStoreSettingsModel.shown {
                settings.settings.mode = .readWrite
                settings.settings.captureMode = .all
                await settings.apply()
                check("sqlserver admin data: the real server's Query Store settings are applied and read again",
                      settings.failure == nil && store.status?.settings.captureMode == .all, settings.failure ?? "")
                settings.close()
            }
            for _ in 0..<3 { _ = try? await session.query("SELECT COUNT(*) FROM dbo.puggledb_t_rows WHERE note <> N'puggledb_t_qs';", in: source) }
            _ = try? await session.execute("EXEC sys.sp_query_store_flush_db;", in: source)
            var found: SQLServerQueryStoreQueryStats?
            for _ in 0..<10 where found == nil {
                store.loadReport()
                _ = await waitFor(3) { !store.isLoading }
                // Simple parameterization may turn the literal into @1, so the query is found by its table.
                found = store.queries.first { $0.text.contains("puggledb_t_rows") && $0.text.uppercased().contains("COUNT(") }
                if found == nil { try? await Task.sleep(for: .milliseconds(500)) }
            }
            check("sqlserver admin data: …and the top queries report shows a query that ran", found != nil, store.notice?.text ?? "\(store.queries.count) queries")
            if let found {
                store.selectedQueryID = found.queryID
                _ = await waitFor(10) { store.plans.count == 1 }
                if let plan = store.plans.first {
                    store.selectedPlanID = plan.planID
                    store.forceSelectedPlan()
                    if let review = await dataReview("Force plan \(plan.planID) for query \(found.queryID)?") { _ = await review.run() }
                    let forced = await waitFor(10) { store.plans.first?.isForced == true }
                    check("sqlserver admin data: …forces its plan", forced, store.notice?.text ?? "")
                    store.selectedPlanID = plan.planID
                    store.unforceSelectedPlan()
                    if let review = await dataReview("Unforce plan \(plan.planID) for query \(found.queryID)?") { _ = await review.run() }
                    let unforced = await waitFor(10) { store.plans.first?.isForced == false }
                    check("sqlserver admin data: …and unforces it", unforced, store.notice?.text ?? "")
                    store.openPlan(plan.planID)
                    let opened = await waitFor(10) { (workspace.selectedTab?.model as? RelationalPlanTabModel)?.document.plan != nil }
                    check("sqlserver admin data: …and opens it in a plan tab", opened)
                }
            }
            workspace.closeTabs { $0.model === store || $0.model is RelationalPlanTabModel }
        }
    }
}
#endif
