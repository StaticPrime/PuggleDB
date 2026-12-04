import Foundation

/// SQL Server’s backup and restore tasks made into their jobs, run through `TaskExecution.sqlServerSession`.
extension TaskExecution {
    func sqlServerBackup(_ task: SQLServerBackupTask) async throws -> TaskJobResult {
        let session = try await sqlServerSession(task.connectionID)
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw TransferError(reason) }
        let clock = try await SQLServerServerClock.read(session: session)
        let folders = task.folder.trimmingCharacters(in: .whitespaces).isEmpty && SQLServerServerFiles.unavailableReason(server: session.server) == nil
            ? try await SQLServerServerFiles.folders(session: session) : nil
        let options = SQLServerBackup.options(for: task, folders: folders, serverName: session.server.serverName, at: clock.now, clock: clock)
        guard !stop.isStopped else { return TaskJobResult.stopped }
        let progress = progress
        let result = try await SQLServerBackup.run(options, clock: clock, session: session) { step in
            let done = step.phase == .verifying ? 50 + step.percent / 2 : (options.verify ? step.percent / 2 : step.percent)
            progress(TransferProgress(documents: done, expectedDocuments: 100, item: task.database))
        }
        var job = TaskJobResult()
        job.documents = 1
        job.output = result.summary
        return job
    }

    func sqlServerRestore(_ task: SQLServerRestoreTask) async throws -> TaskJobResult {
        let session = try await sqlServerSession(task.connectionID)
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw TransferError(reason) }
        let files = task.backupFiles.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !files.isEmpty else { throw TransferError("The task has no backup files to restore.") }
        let target = task.targetDatabase.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { throw TransferError("The task doesn’t say which database to restore into.") }
        let clock = try await SQLServerServerClock.read(session: session)
        let reading = try await SQLServerBackupHistory.read(files.map { SQLServerBackupDevice($0) }, clock: clock, session: session)
        let point: SQLServerRestorePoint = task.stopAt.map { .time($0) } ?? .latest
        let plan = SQLServerRestorePlanner.plan(reading.sets, server: session.server, to: point, timeZone: clock.timeZone,
                                                locale: Locale(identifier: "en_US_POSIX"))
        guard plan.isRunnable else {
            throw TransferError(plan.problem ?? reading.problems.first ?? "The backup files hold nothing to restore.")
        }
        var moves = task.fileMoves
        if task.relocatesFiles, SQLServerServerFiles.unavailableReason(server: session.server) == nil {
            let contents = try await SQLServerBackupHistory.files(of: plan.steps[0].backup, session: session)
            let folders = try await SQLServerServerFiles.folders(session: session)
            let named = Set(moves.map { $0.logicalName.lowercased() })
            moves += SQLServerRestore.fileMoves(for: contents, sourceDatabase: plan.sourceDatabase, targetDatabase: target, folders: folders,
                                                server: session.server)
                .filter { !named.contains($0.logicalName.lowercased()) }
        }
        let options = SQLServerRestoreOptions(targetDatabase: target, replaces: task.replaces, recovery: task.recovery, standbyFile: task.standbyFile,
                                              fileMoves: moves, closesConnections: task.closesConnections)
        let script: SQLServerRestoreScript
        do {
            script = try SQLServerRestore.script(plan, options: options, server: session.server, clock: clock)
        } catch let error as SQLServerToolsError {
            throw TransferError(error.message)
        }
        guard !stop.isStopped else { return TaskJobResult.stopped }
        let progress = progress
        let result = try await SQLServerRestore.run(script, session: session) { step in
            progress(TransferProgress(documents: Int(step.fraction * 100), expectedDocuments: 100, item: target))
        }
        var job = TaskJobResult()
        job.documents = plan.steps.count
        var lines = [result.summary]
        lines += reading.problems + plan.warnings
        let restoredUnderNewName = target.caseInsensitiveCompare(plan.sourceDatabase) != .orderedSame
        if task.checksIntegrity, task.recovery != .noRecovery {
            let problems = try await SQLServerBackupTaskRuns.checkIntegrity(of: target, session: session)
            if problems.isEmpty {
                lines.append("DBCC CHECKDB found no problems in \(target).")
            } else {
                job.issues = Array(problems.prefix(TaskRun.maxIssues))
                job.failed = problems.count
                job.outcome = .failed("DBCC CHECKDB found problems in \(target): " + (problems.first ?? ""))
            }
        }
        if task.dropsAfterwards {
            if restoredUnderNewName {
                try await SQLServerBackupTaskRuns.drop(target, session: session)
                lines.append("\(target) was dropped afterwards, as the task asks.")
            } else {
                lines.append("\(target) wasn’t dropped: it has the backup’s own name, so it may be the database itself.")
            }
        }
        job.output = lines.joined(separator: "\n")
        return job
    }
}

/// What a backup or restore task does besides backing up and restoring.
enum SQLServerBackupTaskRuns {
    /// The integrity problems DBCC CHECKDB finds in `database`, as sentences; empty when it finds none.
    static func checkIntegrity(of database: String, session: any SQLServerSession) async throws -> [String] {
        let connection = try await session.openConnection(database: AdminDataSQL.serverDatabase(session))
        let outcome: Result<[RelationalMessage], any Error>
        do {
            outcome = .success(try await AdminDataRunning.run("DBCC CHECKDB (\(AdminDataSQL.literal(database))) WITH NO_INFOMSGS, ALL_ERRORMSGS;", on: connection) { _ in })
        } catch {
            outcome = .failure(error)
        }
        await connection.close()
        return try outcome.get().map(\.message)
    }

    /// Drops a database a test restore made, closing its connections first.
    static func drop(_ database: String, session: any SQLServerSession) async throws {
        let name = AdminDataSQL.name(database)
        _ = try await session.execute("""
            IF DATABASEPROPERTYEX(\(AdminDataSQL.literal(database)), 'Status') = N'ONLINE'
                ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            DROP DATABASE \(name);
            """, parameters: [], in: AdminDataSQL.serverDatabase(session), options: AdminDataSQL.longRunning)
    }
}

extension TaskJobResult {
    /// A job stopped before it started its work.
    static var stopped: TaskJobResult {
        var result = TaskJobResult()
        result.outcome = .stopped
        return result
    }
}
