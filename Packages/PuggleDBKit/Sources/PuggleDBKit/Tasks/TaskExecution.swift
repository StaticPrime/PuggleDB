import Foundation

/// One run of a task's job: the saved task made into its job (an export, an import, a copy…), run through the
/// sessions the runner gets, with what it did gathered for the run.
struct TaskExecution {
    let sessions: TaskRunner.Sessions
    let postgresSessions: TaskRunner.PostgresSessions
    let postgresServices: PGTransferServices
    let redisSessions: TaskRunner.RedisSessions
    let relationalSessions: TaskRunner.RelationalSessions
    let calendar: Calendar
    /// When the run started, which dates a dated export's names.
    let started: Date
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void
    /// Sessions for Amazon DynamoDB tasks' connections. Last, with a default, so executions made without it still
    /// build.
    var dynamoDBSessions: TaskRunner.DynamoDBSessions = { throw TaskRunner.MissingConnection($0) }

    func perform(_ job: TaskDefinition.Job) async throws -> TaskJobResult {
        switch job {
        case .export(let task): try await export(task)
        case .importData(let task): try await importData(task)
        case .copy(let task): try await copy(task)
        case .restore(let task): try await restore(task)
        case .script(let task): try await script(task)
        case .compare(let task): try await compare(task)
        case .postgresScript(let task): try await postgresScript(task)
        case .postgresExport(let task): try await postgresExport(task)
        case .postgresImport(let task): try await postgresImport(task)
        case .postgresCopy(let task): try await postgresCopy(task)
        case .postgresDump(let task): try await postgresDump(task)
        case .redisExport(let task): try await redisExport(task)
        case .redisImport(let task): try await redisImport(task)
        case .redisCopy(let task): try await redisCopy(task)
        case .redisUpload(let task): try await redisUpload(task)
        case .relationalScript(let task): try await relationalScript(task)
        case .relationalExport(let task): try await relationalExport(task)
        case .relationalImport(let task): try await relationalImport(task)
        case .relationalCopy(let task): try await relationalCopy(task)
        case .relationalDump(let task): try await relationalDump(task)
        case .sqlServerBackup(let task): try await sqlServerBackup(task)
        case .sqlServerRestore(let task): try await sqlServerRestore(task)
        case .sqlServerMaintenance(let task): try await sqlServerMaintenance(task)
        case .sqliteMaintenance(let task): try await sqliteMaintenance(task)
        case .sqliteBackup(let task): try await sqliteBackup(task)
        case .dynamoDBExport(let task): try await dynamoDBExport(task)
        case .dynamoDBImport(let task): try await dynamoDBImport(task)
        case .dynamoDBCopy(let task): try await dynamoDBCopy(task)
        case .dynamoDBBackup(let task): try await dynamoDBBackup(task)
        case .dynamoDBPartiQL(let task): try await dynamoDBPartiQL(task)
        }
    }

    // MARK: Sessions

    /// A session for a connection; `role` names it in a job of two ("source", "target").
    private func session(_ id: ConnectionProfile.ID, role: String? = nil) async throws -> any MongoSession {
        do {
            return try await sessions(id)
        } catch is TaskRunner.MissingConnection {
            throw TransferError("Its \(role.map { $0 + " " } ?? "")connection was deleted.")
        }
    }

    /// A session for a connection of a SQL kind after PostgreSQL; `role` names it in a job of two ("source", "target").
    func relationalSession(_ id: ConnectionProfile.ID, role: String? = nil) async throws -> any RelationalSession {
        let session: any RelationalSession
        do {
            session = try await relationalSessions(id)
        } catch is TaskRunner.MissingConnection {
            throw TransferError("Its \(role.map { $0 + " " } ?? "")connection was deleted.")
        }
        try refuseUnbuiltMySQLTasks(session)
        return session
    }

    /// A SQL Server session for a connection, for SQL Server’s own tasks; a connection of another kind fails the run.
    func sqlServerSession(_ id: ConnectionProfile.ID) async throws -> any SQLServerSession {
        guard let session = try await relationalSession(id) as? any SQLServerSession else {
            throw TransferError("Its connection isn’t a SQL Server or Azure SQL Database connection.")
        }
        return session
    }

    /// The sessions of a job that reads one connection and writes (or reads) another: one session when they're the same.
    private func sessions(_ source: ConnectionProfile.ID, _ target: ConnectionProfile.ID) async throws -> (any MongoSession, any MongoSession) {
        guard source != target else {
            let session = try await session(source)
            return (session, session)
        }
        return (try await session(source, role: "source"), try await session(target, role: "target"))
    }

    // MARK: Jobs

    private func export(_ task: ExportTask) async throws -> TaskJobResult {
        let source = try TaskExports.source(task.source)
        // What the export would refuse is refused before connecting.
        let placeholder = URL(fileURLWithPath: "/", isDirectory: true)
        if let problem = ExportJob(source: source, format: task.format, destination: task.destination.isFolder ? .folder(placeholder) : .file(placeholder)).problem {
            throw TransferError(problem)
        }
        let report = try await task.destination.withAccess { url in
            let session = try await session(task.connectionID)
            let plan = TaskExports.destination(task, at: url, stamp: TaskExports.stamp(started, calendar: calendar))
            var job = ExportJob(source: source, format: task.format, destination: plan.destination)
            job.fileNameSuffix = plan.fileNameSuffix
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report)
    }

    private func importData(_ task: ImportTask) async throws -> TaskJobResult {
        let report = try await task.source.withAccess { url in
            let session = try await session(task.connectionID)
            let job = ImportJob(input: .file(url), format: task.format, csv: task.csv, target: task.target, mode: task.mode, stopsAtFirstError: task.stopsAtFirstError)
            return try await job.run(session: session, stop: stop, progress: progress)
        }
        return TaskJobResult(report, endsAtFailure: task.stopsAtFirstError ? "imported" : nil)
    }

    private func copy(_ task: CopyTask) async throws -> TaskJobResult {
        guard !task.sources.isEmpty else { throw TransferError("The task has no collections to copy.") }
        let (source, target) = try await sessions(task.sourceConnectionID, task.targetConnectionID)
        let copy = CollectionsCopy(sources: task.sources, targetDatabase: task.targetDatabase, renames: task.renames, existing: task.existing,
                                   copiesIndexes: task.copiesIndexes, copiesOptions: task.copiesOptions)
        return TaskJobResult(try await copy.run(from: source, to: target, stop: stop, progress: progress))
    }

    private func restore(_ task: RestoreTask) async throws -> TaskJobResult {
        let (report, missing) = try await task.folder.withAccess { url in
            let dump = try DumpFolder.read(url)
            let (items, missing) = try TaskRestores.items(task, in: dump)
            let session = try await session(task.connectionID)
            let job = DumpImportJob(items: items, mode: task.mode, restoresIndexes: task.restoresIndexes, restoresOptions: task.restoresOptions,
                                    stopsAtFirstError: task.stopsAtFirstError)
            return (try await job.run(session: session, stop: stop, progress: progress), missing)
        }
        var result = TaskJobResult(report, endsAtFailure: task.stopsAtFirstError ? "restored" : nil)
        result.issues = Array((missing + result.issues).prefix(TaskRun.maxIssues))
        return result
    }

    private func script(_ task: ScriptTask) async throws -> TaskJobResult {
        let session = try await session(task.connectionID)
        return await TaskScripts.run(task, session: session, stop: stop)
    }

    private func compare(_ task: CompareTask) async throws -> TaskJobResult {
        let (source, target) = try await sessions(task.sourceConnectionID, task.targetConnectionID)
        let options = CompareOptions(matchFields: task.matchFields, numbersAsEqual: task.numbersAsEqual, ignoredFields: task.ignoredFields)
        let found = try await DataCompare.run(source: task.source, in: source, target: task.target, in: target, options: options, stop: stop, progress: progress)
        return TaskJobResult(found)
    }
}

/// What a job did, for its run.
struct TaskJobResult {
    var documents = 0
    var skipped = 0
    var failed = 0
    var issues: [String] = []
    var output: String?
    var outputPath: String?
    var notes: [String]?
    var outcome = TaskRun.Outcome.succeeded

    init() {}

    /// A transfer's numbers, its first issues and what it wrote. A job asked to end at the first document that fails
    /// (`endsAtFailure`, saying what the document couldn't be: "imported") failed when it did, with that document's
    /// issue as the reason; what came before it was still done, and counts.
    init(_ report: TransferReport, endsAtFailure verb: String? = nil) {
        documents = report.documents
        skipped = report.skipped
        failed = report.failed
        issues = report.issues.prefix(TaskRun.maxIssues).map(Self.text)
        outputPath = report.output?.path
        notes = report.notes.isEmpty ? nil : report.notes
        if report.wasStopped {
            outcome = .stopped
        } else if let verb, report.failed > 0 {
            let place = report.issues.first.map { ", at " + Self.text($0) } ?? "."
            outcome = .failed("It stopped at the first document that couldn’t be \(verb)\(place)")
        }
    }

    /// What a comparison found: its counts in words, and the match values it couldn't pair as issues.
    init(_ found: CompareResult) {
        documents = found.identical + found.different + found.onlyInSource + found.onlyInTarget
        output = TaskCompares.text(found)
        issues = found.multipleMatches.prefix(TaskRun.maxIssues).map(TaskCompares.issue)
        if found.wasStopped { outcome = .stopped }
    }

    static func text(_ issue: TransferIssue) -> String {
        issue.location + ": " + issue.message
    }

    func apply(to run: inout TaskRun) {
        run.documents = documents
        run.skipped = skipped
        run.failed = failed
        run.issues = issues
        run.output = output
        run.outputPath = outputPath
        run.notes = notes
        run.outcome = outcome
    }
}

/// Why a run couldn't run or go on, as its outcome.
enum TaskFailure {
    static func outcome(for error: any Error) -> TaskRun.Outcome {
        if error is CancellationError || Task.isCancelled { return .stopped }
        return .failed(reason(error))
    }

    static func reason(_ error: any Error) -> String {
        if let error = error as? TransferError { return error.message }
        if let description = (error as? any LocalizedError)?.errorDescription { return description }
        return error.localizedDescription
    }
}

/// What a comparison found, in words.
enum TaskCompares {
    /// "12 different, 3 only in the source, 0 only in the target, 4,980 identical".
    static func text(_ found: CompareResult) -> String {
        var parts = [
            TransferText.number(found.different) + " different",
            TransferText.number(found.onlyInSource) + " only in the source",
            TransferText.number(found.onlyInTarget) + " only in the target",
            TransferText.number(found.identical) + " identical",
        ]
        if !found.multipleMatches.isEmpty { parts.append(TransferText.number(found.multipleMatches.count) + " matched more than once") }
        return parts.joined(separator: ", ")
    }

    /// "{ _id: 7 }: 2 in the source and 1 in the target have it, so they weren’t compared."
    static func issue(_ match: (key: BSONDocument, source: Int, target: Int)) -> String {
        "\(ShellSyntax.format(.document(match.key))): \(TransferText.number(match.source)) in the source and \(TransferText.number(match.target)) in the target have it, so they weren’t compared."
    }
}

/// Which of a dump's collections a restore task restores, and where.
enum TaskRestores {
    /// The task's items found in the dump (every collection, under its own name, when it names none), and an issue
    /// for each one the dump no longer holds. Throws when none of them is there.
    static func items(_ task: RestoreTask, in dump: DumpFolder) throws -> (items: [DumpImportJob.Item], missing: [String]) {
        guard !task.items.isEmpty else {
            return (dump.collections.map { DumpImportJob.Item(source: $0, target: CollectionNamespace(database: $0.database, collection: $0.name)) }, [])
        }
        var items: [DumpImportJob.Item] = []
        var missing: [String] = []
        for item in task.items {
            if let collection = dump.collections.first(where: { $0.database == item.database && $0.name == item.collection }) {
                items.append(DumpImportJob.Item(source: collection, target: item.target))
            } else {
                missing.append("\(item.database).\(item.collection): The dump doesn’t hold this collection any more, so it wasn’t restored.")
            }
        }
        guard !items.isEmpty else { throw TransferError("“\(dump.url.lastPathComponent)” doesn’t hold any of the task’s collections any more.") }
        return (items, missing)
    }
}
