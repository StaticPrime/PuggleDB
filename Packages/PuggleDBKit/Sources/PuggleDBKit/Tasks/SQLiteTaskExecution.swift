import Foundation

/// SQLite's own tasks made into their jobs, run on the connection's SQLite session. Its exports, imports, copies, dumps
/// and scripts are the shared relational jobs.
extension TaskExecution {
    /// A SQLite session for a connection, for SQLite's own tasks; a connection of another kind fails the run.
    func sqliteSession(_ id: ConnectionProfile.ID) async throws -> any SQLiteSession {
        guard let session = try await relationalSession(id) as? any SQLiteSession else {
            throw TransferError("Its connection isn’t a SQLite connection.")
        }
        return session
    }

    func sqliteMaintenance(_ task: SQLiteMaintenanceTask) async throws -> TaskJobResult {
        guard !task.steps.isEmpty else {
            throw TransferError("The task has nothing to do: choose a check, statistics, VACUUM or a checkpoint.")
        }
        let session = try await sqliteSession(task.connectionID)
        return try await SQLiteMaintenanceRun(task: task, session: session, stop: stop, progress: progress).run()
    }

    /// Copies the database to the task's file (or a dated one beside it), then checks the copy when the task asks.
    func sqliteBackup(_ task: SQLiteBackupTask) async throws -> TaskJobResult {
        let session = try await sqliteSession(task.connectionID)
        let progress = self.progress
        return try await task.destination.withAccess { url in
            let file = task.datesFileNames ? TaskPostgres.datedFile(url, stamp: TaskExports.stamp(started, calendar: calendar), defaultExtension: "sqlite") : url
            let quoted = SQLiteNames.alwaysQuoted(task.schema)
            let pages = try await session.query("PRAGMA " + quoted + ".page_count", in: task.schema).rows.first?.first.flatMap { $0 }.flatMap { Int64($0) }
            let pageSize = try await session.query("PRAGMA " + quoted + ".page_size", in: task.schema).rows.first?.first.flatMap { $0 }.flatMap { Int64($0) }
            let expected = pages.flatMap { pages in pageSize.map { pages * $0 } }
            progress(TransferProgress(expectedBytes: expected, item: task.schema))
            let size = try await SQLiteBackup.copy(task.schema, to: file, method: task.method, session: session) { share in
                progress(TransferProgress(bytes: Int64(share * Double(expected ?? 0)), expectedBytes: expected, item: task.schema))
            }
            var result = TaskJobResult()
            result.documents = 1
            result.outputPath = file.path
            var output = TaskOutput()
            output.append("Copied \(task.schema) to “\(file.lastPathComponent)” (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))).")
            if task.verifies {
                let check = try await Self.quickCheck(file)
                if check.isOK {
                    output.append("The copy’s quick check found no problems.")
                } else {
                    check.problems.forEach { output.append("The copy: " + $0) }
                    result.outcome = .failed("The copy “\(file.lastPathComponent)” failed its quick check: \(check.problems[0])")
                }
            }
            result.output = output.text
            return result
        }
    }

    /// A quick check of a copy, opened read-only on a connection of its own.
    static func quickCheck(_ file: URL) async throws -> SQLiteMaintenance.CheckResult {
        let session = try await SQLiteConnector().open(SQLiteProfile(path: file.path, isReadOnly: true))
        do {
            let result = try await SQLiteMaintenance.check(.quick, session: session)
            await session.disconnect()
            return result
        } catch {
            await session.disconnect()
            throw error
        }
    }
}

/// One run of a maintenance task, database by database: the integrity check, the foreign key check, statistics,
/// VACUUM, then the checkpoint. Each is an operation of its own; one that fails is an issue and the run goes on. A stop
/// ends it between two operations. Damage the integrity check finds fails the run, naming the database, and leaves the
/// database unchanged; a row whose foreign key refers to no row is an issue.
struct SQLiteMaintenanceRun {
    let task: SQLiteMaintenanceTask
    let session: any SQLiteSession
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void

    /// What the run has done so far.
    struct Tally {
        var operations = 0
        var failed = 0
        var issues: [String] = []
        var output = TaskOutput()
        var damage: [String] = []
        var stopped = false

        mutating func issue(_ text: String) {
            failed += 1
            if issues.count < TaskRun.maxIssues { issues.append(text) }
        }
    }

    func run() async throws -> TaskJobResult {
        if session.isReadOnly && task.changesFiles {
            throw TransferError("This connection is read-only, so it can only check its databases. Leave only the checks, or use a connection that can write.")
        }
        var tally = Tally()
        for schema in try await schemas(&tally) {
            guard !stop.isStopped else {
                tally.stopped = true
                break
            }
            await maintain(schema, &tally)
        }
        if stop.isStopped { tally.stopped = true }
        var result = TaskJobResult()
        result.documents = tally.operations
        result.failed = tally.failed
        result.issues = tally.issues
        result.output = tally.output.text
        if tally.stopped {
            result.outcome = .stopped
        } else if let first = tally.damage.first {
            result.outcome = .failed(tally.damage.count == 1 ? first : first + " Other databases were damaged too; see the output.")
        } else if tally.operations == 0 && tally.failed > 0 {
            result.outcome = .failed(tally.issues.first ?? "Nothing could be maintained.")
        }
        return result
    }

    /// `main` and the attached databases in the connection's order, or those the task names; a name the connection
    /// doesn't have is an issue.
    func schemas(_ tally: inout Tally) async throws -> [String] {
        let names = try await session.query("SELECT name FROM pragma_database_list WHERE name <> 'temp' ORDER BY seq", in: "main").rows.compactMap { $0.first ?? nil }
        guard !task.schemas.isEmpty else { return names }
        var chosen: [String] = []
        for name in task.schemas {
            if let found = names.first(where: { SQLiteNames.same($0, name) }) {
                chosen.append(found)
            } else {
                tally.issue("\(name): The connection has no database by this name. Attach it in the connection’s settings.")
            }
        }
        return chosen
    }

    func maintain(_ schema: String, _ tally: inout Tally) async {
        if let check = task.check {
            report(schema, check.displayName, tally)
            do {
                let result = try await SQLiteMaintenance.check(check, schema: schema, session: session)
                tally.operations += 1
                if result.isOK {
                    tally.output.append("\(schema): The \(check.displayName.lowercased()) found no problems.")
                } else {
                    tally.damage.append("The \(check.displayName.lowercased()) found damage in \(schema): \(result.problems[0])")
                    result.problems.forEach { tally.output.append("\(schema): " + $0) }
                    if result.reachedLimit { tally.output.append("\(schema): The check stopped after \(result.problems.count) problems; there may be more.") }
                    // A damaged database is left as it is: statistics and VACUUM would read the damage, and may spread it.
                    return
                }
            } catch {
                tally.issue("\(schema): \(TaskFailure.reason(error))")
            }
        }
        if task.checksForeignKeys, !stop.isStopped {
            report(schema, "Foreign key check", tally)
            do {
                let result = try await SQLiteMaintenance.foreignKeyCheck(schema: schema, session: session)
                tally.operations += 1
                if result.problems.isEmpty { tally.output.append("\(schema): The foreign key check found no problems.") }
                for problem in result.problems {
                    let row = problem.rowID.map { "Row \($0)" } ?? "A row"
                    tally.issue("\(schema).\(problem.table): \(row) refers to no row of \(problem.parent).")
                }
                if result.reachedLimit { tally.output.append("\(schema): More rows refer to no row than the check lists.") }
            } catch {
                tally.issue("\(schema): \(TaskFailure.reason(error))")
            }
        }
        if let statistics = task.statistics, !stop.isStopped {
            await operation(statistics == .optimize ? .optimize : .analyze(.database), schema: schema, label: statistics.displayName, &tally)
        }
        if task.vacuums, !stop.isStopped {
            await operation(.vacuum, schema: schema, label: "VACUUM", &tally)
        }
        if let mode = task.checkpoint, !stop.isStopped {
            report(schema, "Checkpoint", tally)
            do {
                let result = try await SQLiteMaintenance.checkpoint(mode, schema: schema, session: session)
                tally.operations += 1
                tally.output.append("\(schema): " + result.summary)
            } catch {
                tally.issue("\(schema): Checkpoint: \(TaskFailure.reason(error))")
            }
        }
    }

    func report(_ schema: String, _ step: String, _ tally: Tally) {
        progress(TransferProgress(documents: tally.operations, item: schema + ": " + step))
    }

    /// Runs one operation on a database: done, or an issue.
    func operation(_ operation: SQLiteMaintenance.Operation, schema: String, label: String, _ tally: inout Tally) async {
        report(schema, label, tally)
        do {
            try await SQLiteMaintenance.run(operation, schema: schema, session: session)
            tally.operations += 1
            tally.output.append("\(schema): \(label) done.")
        } catch {
            tally.issue("\(schema): \(label): \(TaskFailure.reason(error))")
        }
    }
}
