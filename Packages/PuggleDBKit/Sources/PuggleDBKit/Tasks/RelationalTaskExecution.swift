import Foundation

/// The relational tasks made into their jobs, run through the sessions `TaskRunner.relationalSessions` gives.
extension TaskExecution {
    func relationalScript(_ task: RelationalScriptTask) async throws -> TaskJobResult {
        let session = try await relationalSession(task.connectionID)
        if session.kind.windowKind == .mySQL { return try await mySQLScript(task, session: session) }
        let options = RelationalScriptRunner.Options(stopsOnError: task.stopsOnError, singleTransaction: task.singleTransaction)
        let output = LockedValue(TaskOutput())
        let lastFailure = LockedValue<RelationalScriptRunner.BatchResult?>(nil)
        let batch: @Sendable (RelationalScriptRunner.BatchResult) -> Void = { result in
            output.withLock { output in
                for line in TaskRelational.outputLines(result) { output.append(line) }
            }
            if result.error != nil { lastFailure.set(result) }
        }
        let report: TransferReport
        switch task.script {
        case .text(let text):
            report = try await RelationalScriptRunner(script: .text(text), database: task.database, options: options)
                .run(session: session, stop: stop, batch: batch, progress: progress)
        case .file(let location):
            report = try await location.withAccess { url in
                try await RelationalScriptRunner(script: .file(url), database: task.database, options: options)
                    .run(session: session, stop: stop, batch: batch, progress: progress)
            }
        }
        var result = TaskJobResult(report)
        result.output = output.value.text
        if !report.wasStopped, report.failed > 0, let failure = lastFailure.value, task.stopsOnError || failure.endedTransaction {
            let rolledBack = task.singleTransaction ? " Nothing was kept: the script ran in one transaction, which was rolled back." : ""
            result.outcome = .failed("Line \(TransferText.number(failure.errorLine ?? failure.line)): " + (failure.error ?? "") + rolledBack)
        }
        return result
    }

    func relationalExport(_ task: RelationalExportTask) async throws -> TaskJobResult {
        let source = TaskRelational.source(task.source)
        // What the export would refuse is refused before connecting.
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        if let problem = RelationalExportJob(source: source, format: task.format, destination: task.destination.isFolder ? .folder(placeholder) : .file(placeholder)).problem {
            throw TransferError(problem)
        }
        let report = try await task.destination.withAccess { url in
            let session = try await relationalSession(task.connectionID)
            let plan = TaskRelational.destination(task, at: url, stamp: TaskExports.stamp(started, calendar: calendar))
            var job = RelationalExportJob(source: source, format: task.format, destination: plan.destination)
            job.fileNameSuffix = plan.fileNameSuffix
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report)
    }

    func relationalImport(_ task: RelationalImportTask) async throws -> TaskJobResult {
        let report = try await task.source.withAccess { url in
            let session = try await relationalSession(task.connectionID)
            let job = RelationalImportJob(file: url, format: task.format, target: task.target, createsTable: task.createsTable, createColumns: task.createColumns,
                                          mapping: task.mapping, method: task.method, truncatesFirst: task.truncatesFirst)
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report)
    }

    func relationalCopy(_ task: RelationalCopyTask) async throws -> TaskJobResult {
        guard !task.sources.isEmpty else { throw TransferError("The task has no tables to copy.") }
        let source: any RelationalSession
        let target: any RelationalSession
        if task.sourceConnectionID == task.targetConnectionID {
            source = try await relationalSession(task.sourceConnectionID)
            target = source
        } else {
            source = try await relationalSession(task.sourceConnectionID, role: "source")
            target = try await relationalSession(task.targetConnectionID, role: "target")
        }
        let copy = RelationalTableCopy(sources: task.sources, targetDatabase: task.targetDatabase, targetSchema: task.targetSchema, renames: task.renames,
                                       existing: task.existing, createsTables: task.createsTables, copiesRows: task.copiesRows, copiesIndexes: task.copiesIndexes,
                                       copiesForeignKeys: task.copiesForeignKeys, keepsIdentity: task.keepsIdentity, usesBulkLoad: task.usesBulkLoad,
                                       batchSize: task.batchSize)
        return TaskJobResult(try await copy.run(from: source, to: target, stop: stop, progress: progress))
    }

    func relationalDump(_ task: RelationalDumpTask) async throws -> TaskJobResult {
        let report = try await task.destination.withAccess { url in
            let session = try await relationalSession(task.connectionID)
            let file = task.datesFileNames ? TaskPostgres.datedFile(url, stamp: TaskExports.stamp(started, calendar: calendar), defaultExtension: "sql") : url
            var job = RelationalDumpJob(scope: task.scope, options: task.options, file: file)
            job.usesGenerateScripts = task.usesGenerateScripts
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report)
    }
}

/// Relational export tasks made into their jobs, and what a script task’s run shows.
enum TaskRelational {
    static func source(_ source: RelationalExportTask.Source) -> RelationalExportSource {
        switch source {
        case .object(let ref, let query): .object(ref, query)
        case .query(let sql, let database): .query(sql: sql, database: database)
        case .objects(let refs): .objects(refs)
        }
    }

    /// Where a run writes: the location itself, or with dated names, a file of its own beside it, or in a folder, each
    /// file’s name with the date before its extension. A name already taken (a run in the same minute) gets " 2",
    /// " 3"… after the date, so no run replaces another’s.
    static func destination(_ task: RelationalExportTask, at url: URL, stamp: String) -> TaskExports.Destination {
        guard task.datesFileNames else { return TaskExports.Destination(destination: task.destination.isFolder ? .folder(url) : .file(url)) }
        guard task.destination.isFolder else {
            return TaskExports.Destination(destination: .file(TaskPostgres.datedFile(url, stamp: stamp, defaultExtension: task.format.fileExtension)))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let ending = "." + task.format.fileExtension
        var number = 1
        while true {
            let suffix = " " + stamp + (number == 1 ? "" : " \(number)")
            if !names.contains(where: { $0.hasSuffix(suffix + ending) }) || number >= 1000 {
                return TaskExports.Destination(destination: .folder(url), fileNameSuffix: suffix)
            }
            number += 1
        }
    }

    /// A batch run as a script task’s output shows it: its PRINT output and information, then what it did or why it
    /// failed, each line starting with the script’s line ("Line 12: (3 rows affected)").
    static func outputLines(_ result: RelationalScriptRunner.BatchResult) -> [String] {
        let place = "Line \(TransferText.number(result.line))" + (result.repetition > 1 ? " (run \(TransferText.number(result.repetition)))" : "") + ": "
        var lines = result.messages.filter { !$0.isError }.map { place + $0.message }
        lines.append(place + (result.error.map { "failed: " + $0 } ?? result.summary))
        return lines
    }
}
