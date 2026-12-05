import Foundation

/// A SQLite dump: the script the scripter writes (`SQLiteScripter`, foreign keys off, then the tables with their parents
/// first, views, rows, indexes, triggers and AUTOINCREMENT's numbers in one transaction), with the database's
/// `user_version` and `application_id` added inside that transaction when they aren't 0. A restore runs it on a
/// connection of its own (`RelationalScriptRunner`), so foreign keys stay off nowhere else.
extension SQLiteDialect: RelationalKindDumping {
    func dump(_ job: RelationalDumpJob, session: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport {
        try await SQLiteDump(dialect: self, job: job, session: session, stop: stop, progress: progress).run()
    }

    /// The catalog's: every table and view.
    func generateScriptsTargets(for scope: RelationalDumpScope, session: any RelationalSession) async throws -> [RelationalDefinitionTarget]? {
        nil
    }
}

/// One dump, written to its file a piece at a time as the scripter hands the script over; a stop cancels it, and the
/// file is left out.
struct SQLiteDump {
    let dialect: SQLiteDialect
    let job: RelationalDumpJob
    let session: any RelationalSession
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void

    /// The script's last piece when it ends its transaction.
    static let commit = "COMMIT;\n"

    func run() async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        progress(TransferProgress())
        let targets = try await RelationalDumpRunner(job: job, session: session, stop: stop, progress: progress).targets()
        guard !targets.isEmpty else {
            throw TransferError("There’s nothing to dump: \(RelationalDumpRunner.describe(job.scope)) holds no tables or views.")
        }
        var report = TransferReport()
        // A dump stopped before it starts writes nothing.
        guard !stop.isStopped else {
            report.wasStopped = true
            report.duration = start.duration(to: clock.now)
            return report
        }
        let settings = try await settings()
        let last = LockedValue(TransferProgress(expectedDocuments: targets.count))
        let held = LockedValue<String?>(nil)
        let progress = progress
        let stop = stop
        let options = job.options
        let session = session
        let dialect = dialect
        let file = try RelationalDumpFile(job.file)
        let completed: Bool
        do {
            completed = try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    // Each piece waits for the next, so the settings can go in before the script's COMMIT.
                    try await dialect.scriptObjects(targets, options: options, session: session, progress: { found in
                        last.set(found)
                        progress(found)
                    }, write: { piece in
                        try Task.checkCancellation()
                        if let previous = held.value { try file.write(previous) }
                        held.set(piece)
                    })
                    try Task.checkCancellation()
                    let final = held.value
                    if final == Self.commit {
                        try file.write(settings + Self.commit)
                    } else {
                        if let final { try file.write(final) }
                        if !settings.isEmpty { try file.write(settings) }
                    }
                    return true
                }
                group.addTask {
                    while !stop.isStopped { try await Task.sleep(for: RelationalDumpRunner.stopCheck) }
                    return false
                }
                defer { group.cancelAll() }
                return try await group.next() ?? false
            }
            if completed { try file.finish() } else { file.discard() }
        } catch {
            file.discard()
            throw error
        }
        report.duration = start.duration(to: clock.now)
        guard completed else {
            report.wasStopped = true
            return report
        }
        var finished = last.value
        finished.item = nil
        progress(finished)
        report.documents = max(finished.documents, targets.count)
        report.output = job.file
        return report
    }

    /// `PRAGMA user_version = 7;` and `PRAGMA application_id = …;` for a whole database's dump that writes its tables, each
    /// only when it isn't 0. A dump of some tables, or of rows alone, leaves the numbers of the database it goes into.
    func settings() async throws -> String {
        guard case .database(let name) = job.scope, job.options.data != .dataOnly else { return "" }
        let database = name.isEmpty ? session.defaultDatabase : name
        var text = ""
        for pragma in ["user_version", "application_id"] {
            let rows = try await session.query("PRAGMA " + SQLiteNames.alwaysQuoted(database) + "." + pragma, in: database).rows
            if let value = rows.first?.first ?? nil, let number = Int64(value), number != 0 {
                text += "PRAGMA " + pragma + " = \(number);\n"
            }
        }
        return text
    }
}
