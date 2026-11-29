import Foundation

/// Redis tasks made into their jobs and run through the sessions the runner gets for them.
extension TaskExecution {
    /// A Redis session for a connection; `role` names it in a job of two (“source”, “target”).
    private func redisSession(_ id: ConnectionProfile.ID, role: String? = nil) async throws -> any RedisSession {
        do {
            return try await redisSessions(id)
        } catch is TaskRunner.MissingConnection {
            throw TransferError("Its \(role.map { $0 + " " } ?? "")connection was deleted.")
        }
    }

    func redisExport(_ task: RedisExportTask) async throws -> TaskJobResult {
        // What the export would refuse is refused before connecting.
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        let check = RedisExportJob(filter: task.filter, format: task.format, destination: task.destination.isFolder ? .folder(placeholder) : .file(placeholder))
        if let problem = check.problem { throw TransferError(problem) }
        let report = try await task.destination.withAccess { url in
            let session = try await redisSession(task.connectionID)
            let plan = TaskRedis.destination(task, at: url, stamp: TaskExports.stamp(started, calendar: calendar))
            let job = RedisExportJob(filter: task.filter, format: task.format, destination: plan.destination)
            return try await job.run(session: session, stop: stop, progress: progress, fileNameSuffix: plan.fileNameSuffix)
        }
        return TaskJobResult(report)
    }

    func redisImport(_ task: RedisImportTask) async throws -> TaskJobResult {
        let report = try await task.source.withAccess { url in
            let session = try await redisSession(task.connectionID)
            let job = RedisImportJob(file: url, format: task.format, database: task.database, existing: task.existing, keepsTTLs: task.keepsTTLs,
                                     rename: task.rename)
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskRedis.result(report, existing: task.format == .jsonLines ? task.existing : .replace, stop: stop)
    }

    func redisCopy(_ task: RedisCopyTask) async throws -> TaskJobResult {
        let source: any RedisSession
        let target: any RedisSession
        if task.sourceConnectionID == task.targetConnectionID {
            source = try await redisSession(task.sourceConnectionID)
            target = source
        } else {
            source = try await redisSession(task.sourceConnectionID, role: "source")
            target = try await redisSession(task.targetConnectionID, role: "target")
        }
        let job = RedisCopyJob(filter: task.filter, targetDatabase: task.targetDatabase, rename: task.rename, existing: task.existing, keepsTTLs: task.keepsTTLs)
        return TaskRedis.result(try await job.run(from: source, to: target, stop: stop, progress: progress), existing: task.existing, stop: stop)
    }

    func redisUpload(_ task: RedisUploadTask) async throws -> TaskJobResult {
        let report = try await task.file.withAccess { url in
            let session = try await redisSession(task.connectionID)
            return try await RedisBulkUpload(input: .file(url), database: task.database).run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report)
    }
}

/// Redis export tasks’ destinations, and what a Redis job’s report means for its run.
enum TaskRedis {
    /// Where a run writes: the location itself, or with dated names, a file of its own beside it, or in a folder a file
    /// whose name has the date before its extension. A name already taken (a run in the same minute) gets “ 2”, “ 3”…
    /// after the date, so no run replaces another’s.
    static func destination(_ task: RedisExportTask, at url: URL, stamp: String) -> TaskExports.Destination {
        guard task.datesFileNames else { return TaskExports.Destination(destination: task.destination.isFolder ? .folder(url) : .file(url)) }
        guard task.destination.isFolder else {
            return TaskExports.Destination(destination: .file(TaskPostgres.datedFile(url, stamp: stamp, defaultExtension: task.format.fileExtension)))
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        let ending = "." + task.format.fileExtension
        var number = 1
        var suffix = " " + stamp
        while names.contains(where: { $0.hasSuffix(suffix + ending) }), number < 1000 {
            number += 1
            suffix = " " + stamp + " \(number)"
        }
        return TaskExports.Destination(destination: .folder(url), fileNameSuffix: suffix)
    }

    /// The run’s result. A run that a key already in the target ended (the task stops at the first one) failed, naming
    /// the key; what came before it was done, and counts.
    static func result(_ report: TransferReport, existing: RedisTransferExistingKeys, stop: TransferStopSignal) -> TaskJobResult {
        var result = TaskJobResult(report)
        if existing == .stop, report.wasStopped, !stop.isStopped, let issue = report.issues.last {
            result.outcome = .failed(TaskJobResult.text(issue))
        }
        return result
    }
}
