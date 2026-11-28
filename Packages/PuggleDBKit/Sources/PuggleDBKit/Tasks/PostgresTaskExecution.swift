import Foundation

/// PostgreSQL tasks made into their jobs and run through the sessions the runner gets for them.
extension TaskExecution {
    /// A PostgreSQL session for a connection; `role` names it in a job of two ("source", "target").
    private func postgresSession(_ id: ConnectionProfile.ID, role: String? = nil) async throws -> any PostgresSession {
        do {
            return try await postgresSessions(id)
        } catch is TaskRunner.MissingConnection {
            throw TransferError("Its \(role.map { $0 + " " } ?? "")connection was deleted.")
        }
    }

    func postgresScript(_ task: PGScriptTask) async throws -> TaskJobResult {
        let session = try await postgresSession(task.connectionID)
        let runner = PGScriptRunner(options: PGScriptRunner.Options(stopsOnError: task.stopsOnError, singleTransaction: task.singleTransaction))
        let output = LockedValue(TaskOutput())
        let lastStatement = LockedValue<PGScriptRunner.StatementResult?>(nil)
        let statement: @Sendable (PGScriptRunner.StatementResult) -> Void = { result in
            output.withLock { output in
                let tag = result.isSkipped ? "skipped" : result.error.map { "failed: " + $0 } ?? result.commandTag
                output.append("Line \(result.line): " + tag)
            }
            if result.error != nil { lastStatement.set(result) }
        }
        let progress = progress
        let stop = stop
        let report = try await PGConnections.with(session, database: task.database) { connection in
            switch task.script {
            case .text(let text):
                return try await runner.run(.text(text), on: connection, stop: stop, statement: statement, progress: progress)
            case .file(let location):
                return try await location.withAccess { url in
                    try await runner.run(.file(url), on: connection, stop: stop, statement: statement, progress: progress)
                }
            }
        }
        var result = TaskJobResult(report)
        result.output = output.value.text
        if !report.wasStopped, task.stopsOnError, report.failed > 0, let failure = lastStatement.value {
            let rolledBack = task.singleTransaction ? " Nothing was kept: the script ran in one transaction, which was rolled back." : ""
            let place = report.issues.first(where: { $0.message == failure.error })?.location.capitalizedFirst ?? "Line \(failure.line)"
            result.outcome = .failed(place + ": " + (failure.error ?? "") + rolledBack)
        }
        return result
    }

    func postgresExport(_ task: PGExportTask) async throws -> TaskJobResult {
        let source = TaskPostgres.source(task.source)
        // What the export would refuse is refused before connecting.
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        if let problem = PGExportJob(source: source, format: task.format, destination: task.destination.isFolder ? .folder(placeholder) : .file(placeholder)).problem {
            throw TransferError(problem)
        }
        let report = try await task.destination.withAccess { url in
            let session = try await postgresSession(task.connectionID)
            let plan = TaskPostgres.destination(task, at: url, stamp: TaskExports.stamp(started, calendar: calendar))
            let job = PGExportJob(source: source, format: task.format, destination: plan.destination)
            return try await job.run(session: session, stop: stop, progress: progress, services: postgresServices, fileNameSuffix: plan.fileNameSuffix)
        }
        return TaskJobResult(report)
    }

    func postgresImport(_ task: PGImportTask) async throws -> TaskJobResult {
        let report = try await task.source.withAccess { url in
            let session = try await postgresSession(task.connectionID)
            let job = PGImportJob(file: url, format: task.format, target: task.target, createsTable: task.createsTable,
                                  createColumns: task.createColumns.map { (name: $0.name, type: $0.type) }, mapping: task.mapping, method: task.method,
                                  truncatesFirst: task.truncatesFirst)
            return try await job.run(session: session, stop: stop, progress: progress, services: postgresServices)
        }
        var result = TaskJobResult(report)
        // A copy that a row stops writes nothing, so the run failed.
        if task.method == .copy, report.failed > 0, let issue = report.issues.first {
            result.outcome = .failed(TaskJobResult.text(issue))
        }
        return result
    }

    func postgresCopy(_ task: PGCopyTask) async throws -> TaskJobResult {
        guard !task.sources.isEmpty else { throw TransferError("The task has no tables to copy.") }
        let source: any PostgresSession
        let target: any PostgresSession
        if task.sourceConnectionID == task.targetConnectionID {
            source = try await postgresSession(task.sourceConnectionID)
            target = source
        } else {
            source = try await postgresSession(task.sourceConnectionID, role: "source")
            target = try await postgresSession(task.targetConnectionID, role: "target")
        }
        let copy = PGTableCopy(sources: task.sources, targetDatabase: task.targetDatabase, targetSchema: task.targetSchema, renames: task.renames,
                               existing: task.existing, createsTables: task.createsTables, copiesRows: task.copiesRows, copiesForeignKeys: task.copiesForeignKeys)
        return TaskJobResult(try await copy.run(from: source, to: target, stop: stop, progress: progress, services: postgresServices))
    }

    func postgresDump(_ task: PGDumpTask) async throws -> TaskJobResult {
        let report = try await task.destination.withAccess { url in
            let session = try await postgresSession(task.connectionID)
            let file = task.datesFileNames ? TaskPostgres.datedFile(url, stamp: TaskExports.stamp(started, calendar: calendar), defaultExtension: "sql") : url
            let job = PGDumpJob(scope: task.scope, includesDefinitions: task.includesDefinitions, includesRows: task.includesRows, rowsAsInserts: task.rowsAsInserts,
                                includesDrops: task.includesDrops, includesOwnersAndPrivileges: task.includesOwnersAndPrivileges, file: file)
            return try await job.run(session: session, stop: stop, progress: progress, services: postgresServices)
        }
        return TaskJobResult(report)
    }
}

/// PostgreSQL export and dump tasks made into their jobs.
enum TaskPostgres {
    static func source(_ source: PGExportTask.Source) -> PGExportSource {
        switch source {
        case .relation(let ref, let query): .relation(ref, query)
        case .query(let sql, let database): .query(sql: sql, database: database)
        case .relations(let refs): .relations(refs)
        }
    }

    /// Where a run writes: the location itself, or with dated names, a file of its own beside it, or in a folder, each
    /// file's name with the date before its extension. A name already taken (a run in the same minute) gets " 2",
    /// " 3"… after the date, so no run replaces another's.
    static func destination(_ task: PGExportTask, at url: URL, stamp: String) -> TaskExports.Destination {
        guard task.datesFileNames else { return TaskExports.Destination(destination: task.destination.isFolder ? .folder(url) : .file(url)) }
        guard task.destination.isFolder else {
            return TaskExports.Destination(destination: .file(datedFile(url, stamp: stamp, defaultExtension: task.format.fileExtension)))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let ending = "." + task.format.fileExtension
        let suffix = unused { " " + stamp + $0 } taken: { suffix in names.contains { $0.hasSuffix(suffix + ending) } }
        return TaskExports.Destination(destination: .folder(url), fileNameSuffix: suffix)
    }

    /// "orders 2026-11-28 03.00.csv" beside "orders.csv", or " 2", " 3"… after the date when that's taken.
    static func datedFile(_ url: URL, stamp: String, defaultExtension: String) -> URL {
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let pathExtension = url.pathExtension.isEmpty ? defaultExtension : url.pathExtension
        let name = unused { base + " " + stamp + $0 + "." + pathExtension } taken: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
        return folder.appendingPathComponent(name, isDirectory: false)
    }

    /// The first name `make` gives that isn't `taken`: with "", then " 2", " 3"…
    private static func unused(_ make: (String) -> String, taken: (String) -> Bool) -> String {
        var number = 1
        while true {
            let name = make(number == 1 ? "" : " \(number)")
            if !taken(name) || number >= 1000 { return name }
            number += 1
        }
    }
}

extension String {
    /// "line 12" as "Line 12", to start a sentence.
    fileprivate var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}
