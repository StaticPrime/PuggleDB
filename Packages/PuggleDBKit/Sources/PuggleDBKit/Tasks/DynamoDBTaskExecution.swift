import Foundation

/// Amazon DynamoDB tasks made into their jobs and run through the sessions the runner gets for them.
extension TaskExecution {
    /// A session for an Amazon DynamoDB task's connection; `role` names it in a job of two ("source", "target").
    func dynamoDBSession(_ id: ConnectionProfile.ID, role: String? = nil) async throws -> DynamoDBSession {
        do {
            return try await dynamoDBSessions(id)
        } catch is TaskRunner.MissingConnection {
            throw TransferError("Its \(role.map { $0 + " " } ?? "")connection was deleted.")
        }
    }

    func dynamoDBExport(_ task: DynamoDBExportTask) async throws -> TaskJobResult {
        let sources = task.sources
        guard !sources.isEmpty else { throw TransferError("The task has no tables to export.") }
        guard let location = task.destination else { throw TransferError("The task has no file or folder to export to.") }
        if sources.count > 1, !location.isFolder { throw TransferError("An export of several tables goes to a folder.") }
        let report = try await location.withAccess { url in
            let session = try await dynamoDBSession(task.connectionID)
            let stamp = TaskExports.stamp(started, calendar: calendar)
            var total = TransferReport()
            for source in sources {
                if stop.isStopped {
                    total.wasStopped = true
                    break
                }
                let destination: ExportDestination
                if location.isFolder {
                    var name = TransferFileNames.plainName(source.name)
                    if task.datesFileNames { name += " " + stamp }
                    destination = .file(url.appendingPathComponent(name + "." + task.options.format.fileExtension, isDirectory: false))
                } else {
                    destination = .file(task.datesFileNames ? TaskPostgres.datedFile(url, stamp: stamp, defaultExtension: task.options.format.fileExtension) : url)
                }
                var readPace: Double?
                if let share = task.capacityShare, let table = source.tableName,
                   let described = try? await session.client.send(DynamoDBDescribeTableRequest(tableName: table)) {
                    readPace = DynamoDBCopyJob.readPace(described, share: share)
                }
                if location.isFolder { try ExportFolders.make(url) }
                let job = DynamoDBExportJob(source: source, options: task.options, destination: destination, readUnitsPerSecond: readPace)
                let report = try await job.run(on: session, stop: stop, progress: progress)
                total.documents += report.documents
                total.wasStopped = total.wasStopped || report.wasStopped
                total.parts.append(TransferReport.Part(name: source.name, documents: report.documents))
                total.output = sources.count == 1 ? report.output : url
            }
            return total
        }
        return TaskJobResult(report)
    }

    func dynamoDBImport(_ task: DynamoDBImportTask) async throws -> TaskJobResult {
        guard !task.tableName.isEmpty else { throw TransferError("The task has no table to import into.") }
        guard let location = task.source else { throw TransferError("The task has no file to import.") }
        let report = try await location.withAccess { url in
            let session = try await dynamoDBSession(task.connectionID)
            let job = DynamoDBImportJob(input: .file(url), tableName: task.tableName, format: task.format, csv: task.csv, mode: task.mode,
                                        stopsAtFirstError: task.stopsAtFirstError)
            return try await job.run(on: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report, endsAtFailure: task.stopsAtFirstError ? "imported" : nil)
    }

    func dynamoDBCopy(_ task: DynamoDBCopyTask) async throws -> TaskJobResult {
        guard !task.tableNames.isEmpty else { throw TransferError("The task has no tables to copy.") }
        let source: DynamoDBSession
        let target: DynamoDBSession
        if task.sourceConnectionID == task.targetConnectionID {
            source = try await dynamoDBSession(task.sourceConnectionID)
            target = source
        } else {
            source = try await dynamoDBSession(task.sourceConnectionID, role: "source")
            target = try await dynamoDBSession(task.targetConnectionID, role: "target")
        }
        let job = DynamoDBCopyJob(tables: task.tables, targetRegion: task.targetRegion, createsMissingTables: task.createsMissingTables,
                                  newTableBillingMode: task.newTableBillingMode, copiesIntoTablesWithItems: task.copiesIntoTablesWithItems,
                                  capacityShare: task.capacityShare)
        let report = try await job.run(from: source, to: target, stop: stop, progress: progress)
        var result = TaskJobResult(report)
        let problems = report.parts.compactMap { part in part.problem.map { part.name + ": " + $0 } }
        result.issues = Array((problems + result.issues).prefix(TaskRun.maxIssues))
        if !report.wasStopped, !problems.isEmpty {
            result.outcome = .failed(problems.count == 1 ? problems[0] : "\(problems.count) tables couldn’t be copied. \(problems[0])")
        }
        return result
    }

    func dynamoDBBackup(_ task: DynamoDBBackupTask) async throws -> TaskJobResult {
        let session = try await dynamoDBSession(task.connectionID)
        var tables = task.tableNames
        if tables.isEmpty {
            var start: String?
            repeat {
                let page = try await session.client.send(DynamoDBListTablesRequest(exclusiveStartTableName: start))
                tables += page.tableNames
                start = page.lastEvaluatedTableName
            } while start != nil
        }
        guard !tables.isEmpty else { throw TransferError("The region has no tables to back up.") }
        let run = DynamoDBBackupRun(tables: tables, keepsLast: task.keepsLast, waitsUntilAvailable: task.waitsUntilAvailable, at: started,
                                    calendar: calendar)
        return try await run.run(client: session.client, stop: stop, progress: progress)
    }

    func dynamoDBPartiQL(_ task: DynamoDBPartiQLTask) async throws -> TaskJobResult {
        // Each statement goes as the console sends it, its comments taken out, and whether it changes items is read
        // from that same text.
        let statements = DynamoDBTaskStatements.split(task.statements).map(DynamoDBPartiQLSyntax.sentText).filter { !$0.isEmpty }
        guard !statements.isEmpty else { throw TransferError("The task has no statements to run.") }
        if !task.allowsChanges, let change = statements.first(where: { DynamoDBPartiQLStatement($0).changesData }) {
            throw TransferError("The task runs only SELECT statements, and “\(change.prefix(60))” changes items. Let it make changes, or take the "
                + "statement out.")
        }
        let session = try await dynamoDBSession(task.connectionID)
        var result = TaskJobResult()
        var lines: [String] = []
        for (index, statement) in statements.enumerated() {
            if stop.isStopped {
                result.outcome = .stopped
                break
            }
            let changesData = DynamoDBPartiQLStatement(statement).changesData
            do {
                var pager = DynamoDBStatementPager(DynamoDBExecuteStatementRequest(statement: statement, isWrite: changesData), on: session.client)
                var read = 0
                while let page = try await pager.next() {
                    read += page.items.count
                    if stop.isStopped { break }
                }
                if changesData {
                    result.documents += 1
                    lines.append("Statement \(index + 1): done.")
                } else {
                    result.documents += read
                    lines.append("Statement \(index + 1): \(TransferText.number(read)) \(read == 1 ? "item" : "items") read.")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason = TaskFailure.reason(error)
                result.failed += 1
                if result.issues.count < TaskRun.maxIssues { result.issues.append("Statement \(index + 1): " + reason) }
                lines.append("Statement \(index + 1) failed.")
                if task.stopsAtFirstError {
                    result.outcome = .failed("Statement \(index + 1) failed: " + reason)
                    break
                }
            }
        }
        result.output = lines.joined(separator: "\n")
        if case .succeeded = result.outcome, result.failed > 0 {
            result.outcome = .failed(result.failed == 1 ? "1 statement failed." : "\(result.failed) statements failed.")
        }
        return result
    }
}

/// One run of a backup task: a backup of each table under a dated name, then the oldest of the task's own backups
/// deleted past the number it keeps.
struct DynamoDBBackupRun {
    var tables: [String]
    var keepsLast: Int?
    var waitsUntilAvailable: Bool
    var at: Date
    var calendar: Calendar
    /// The waits, which tests shorten.
    var waiter: ((DynamoDBClient) -> DynamoDBStatusWaiter)?

    init(tables: [String], keepsLast: Int?, waitsUntilAvailable: Bool, at: Date, calendar: Calendar) {
        self.tables = tables
        self.keepsLast = keepsLast
        self.waitsUntilAvailable = waitsUntilAvailable
        self.at = at
        self.calendar = calendar
    }

    func run(client: DynamoDBClient, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TaskJobResult {
        var result = TaskJobResult()
        var lines: [String] = []
        let waiter = waiter?(client) ?? DynamoDBStatusWaiter(client: client)
        var reported = TransferProgress(expectedDocuments: tables.count)
        for table in tables {
            if stop.isStopped {
                result.outcome = .stopped
                break
            }
            reported.item = table
            progress(reported)
            let name = DynamoDBBackupSummary.suggestedName(for: table, at: at, calendar: calendar)
            do {
                let backup = try await client.send(DynamoDBCreateBackupRequest(tableName: table, backupName: name))
                if waitsUntilAvailable { try await waiter.backupAvailable(backup.backupARN) }
                result.documents += 1
                lines.append("\(table): backed up as \(name).")
                if let keepsLast {
                    let deleted = try await prune(table, keeping: max(1, keepsLast), client: client)
                    if !deleted.isEmpty { lines.append("\(table): deleted \(TransferText.list(deleted)), keeping the last \(max(1, keepsLast)).") }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result.failed += 1
                let reason = TaskFailure.reason(error)
                if result.issues.count < TaskRun.maxIssues { result.issues.append(table + ": " + reason) }
                lines.append("\(table): not backed up.")
            }
            reported.documents += 1
            progress(reported)
        }
        result.output = lines.joined(separator: "\n")
        if case .succeeded = result.outcome, result.failed > 0 {
            result.outcome = .failed(result.failed == 1 ? (result.issues.first ?? "A table wasn’t backed up.")
                                                        : "\(result.failed) tables weren’t backed up. " + (result.issues.first ?? ""))
        }
        return result
    }

    /// Deletes the task's oldest AVAILABLE backups of `table` past the newest `count`, and returns their names.
    func prune(_ table: String, keeping count: Int, client: DynamoDBClient) async throws -> [String] {
        var backups: [DynamoDBBackupSummary] = []
        var start: String?
        repeat {
            let page = try await client.send(DynamoDBListBackupsRequest(tableName: table, backupType: "USER", exclusiveStartBackupARN: start))
            backups += page.backups
            start = page.lastEvaluatedBackupARN
        } while start != nil
        let own = backups.filter { DynamoDBBackupTask.isTaskBackup($0.backupName, of: table) && $0.isAvailable }
            .sorted { ($0.creationDateTime ?? .distantPast) > ($1.creationDateTime ?? .distantPast) }
        var deleted: [String] = []
        for backup in own.dropFirst(count) {
            _ = try await client.send(DynamoDBDeleteBackupRequest(backupARN: backup.backupARN))
            deleted.append(backup.backupName)
        }
        return deleted
    }
}
