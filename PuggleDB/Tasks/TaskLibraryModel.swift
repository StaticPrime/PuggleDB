import AppKit
import Observation
import PuggleDBKit

/// The saved tasks and their runs, kept in `Tasks.json`, and the scheduler that runs tasks that are due while PuggleDB
/// is open (a run missed while it was closed runs once, as soon as it opens). Runs show in Operations.
@Observable
final class TaskLibraryModel {
    private(set) var library: TaskLibrary
    /// Tasks running now.
    private(set) var running: Set<UUID> = []
    private(set) var loadProblem: String?
    @ObservationIgnored private let store: LibraryFileStore<TaskLibrary>?
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var operations: [UUID: OperationsModel.Operation] = [:]
    @ObservationIgnored weak var app: AppModel?

    init(store: LibraryFileStore<TaskLibrary>?) {
        self.store = store
        let loaded = store?.load()
        library = loaded?.contents ?? TaskLibrary()
        loadProblem = loaded?.problem
    }

    /// The real file, in Application Support/PuggleDB.
    static func onDisk() -> TaskLibraryModel {
        TaskLibraryModel(store: .tasks())
    }

    // MARK: Changing

    func edit(_ change: (inout TaskLibrary) -> Void) {
        change(&library)
        guard let store else { return }
        do {
            try store.save(library)
        } catch {
            loadProblem = "The tasks couldn’t be saved: \(OpenConnection.message(error))"
        }
    }

    func save(_ task: TaskDefinition) {
        edit { $0.save(task) }
    }

    /// Asks for a name, then saves a new task (from the Export, Import, Paste, shell or Compare screens).
    func saveNew(_ job: TaskDefinition.Job, suggestedName: String, over window: NSWindow?) {
        Task {
            guard let name = await askForText("Save as Task", "Tasks run again from the Tasks window (⌥⌘T), now or on a schedule.",
                                              value: suggestedName, action: "Save Task", over: window),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let task = TaskDefinition(name: name.trimmingCharacters(in: .whitespaces), job: job)
            save(task)
            TasksWindowController.show(self, selecting: task.id)
        }
    }

    // MARK: Running

    func isRunning(_ id: UUID) -> Bool { running.contains(id) }

    /// What a run of a job counts, as its connection's kind runs it: a MySQL script task's statements (MySQL sends each
    /// statement on its own), else the job's own unit (a SQL Server script task's batches).
    func unit(of job: TaskDefinition.Job) -> OperationUnit {
        if case .relationalScript(let script) = job, app?.library.connections.first(where: { $0.id == script.connectionID })?.kind.windowKind == .mySQL {
            return .statements
        }
        return job.unit
    }

    /// Runs a task now (or because its schedule says so), in Operations. A task already running isn't started again.
    func run(_ task: TaskDefinition, scheduled: Bool = false) {
        guard !running.contains(task.id), let app else { return }
        running.insert(task.id)
        let lender = SessionLender(app: app)
        let runner = TaskRunner(sessions: { id in try await lender.session(for: id) }, postgresSessions: { id in try await lender.postgresSession(for: id) },
                                redisSessions: { id in try await lender.redisSession(for: id) },
                                relationalSessions: { id in try await lender.relationalSession(for: id) })
        let result = TaskRunHolder()
        let operation = app.operations.start(task.name, detail: scheduled ? "Scheduled task" : task.summary, symbol: "checklist",
                                             connections: task.connectionIDs, unit: unit(of: task.job)) { stop, progress in
            let run = await runner.run(task, scheduled: scheduled, stop: stop, progress: progress)
            await lender.closeOpened()
            result.run = run
            switch run.outcome {
            case .failed(let message): throw TaskFailure(message: message)
            case .succeeded, .stopped:
                return TransferReport(documents: run.documents, skipped: run.skipped, failed: run.failed,
                                      issues: run.issues.map { TransferIssue(location: "", message: $0) }, wasStopped: run.outcome == .stopped,
                                      duration: .seconds(run.finished.timeIntervalSince(run.started)),
                                      output: run.outputPath.map { URL(fileURLWithPath: $0) })
            }
        }
        operations[task.id] = operation
        Task {
            while operation.isRunning { try? await Task.sleep(for: .milliseconds(200)) }
            running.remove(task.id)
            operations[task.id] = nil
            if let run = result.run {
                edit { $0.record(run) }
            } else if case .failed(let message) = operation.state {
                edit { $0.record(TaskRun(taskID: task.id, started: operation.started, finished: Date(), outcome: .failed(message), wasScheduled: scheduled)) }
            }
        }
    }

    func stop(_ id: UUID) {
        operations[id]?.stop()
    }

    /// Checks every half minute for tasks that are due, and runs them.
    func startScheduler() {
        schedulerTask?.cancel()
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for task in library.due(at: Date()) where !running.contains(task.id) {
                    run(task, scheduled: true)
                }
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func stopScheduler() {
        schedulerTask?.cancel()
    }
}

/// A task's failure, as Operations shows it.
nonisolated private struct TaskFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Carries a task's run out of the job's closure.
nonisolated private final class TaskRunHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TaskRun?

    var run: TaskRun? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Lends a task (or a copy of Redis keys) the sessions it needs: a connection that's open in a window is used as it
/// is; any other saved connection is connected for the task alone, and disconnected when it's done.
actor SessionLender {
    private let app: AppModel
    private var opened: [ConnectionProfile.ID: any MongoSession] = [:]
    private var openedPostgres: [ConnectionProfile.ID: any PostgresSession] = [:]
    private var openedRedis: [ConnectionProfile.ID: any RedisSession] = [:]
    private var openedRelational: [ConnectionProfile.ID: any RelationalSession] = [:]

    init(app: AppModel) {
        self.app = app
    }

    func session(for id: ConnectionProfile.ID) async throws -> any MongoSession {
        if let open = await MainActor.run(body: { app.openConnection(id)?.session }) { return open }
        if let session = opened[id] { return session }
        let request = try await MainActor.run { () throws -> (ConnectionProfile, AppModel) in
            guard let saved = app.library.connections.first(where: { $0.id == id }), let profile = saved.mongoDB else {
                throw TaskRunner.MissingConnection(id)
            }
            return (profile, app)
        }
        let secrets = try await request.1.library.secrets(for: id)
        let session = try await request.1.connector.connect(ConnectionRequest(profile: request.0, secrets: secrets))
        opened[id] = session
        return session
    }

    /// A PostgreSQL connection's session: the one open in a window, else one connected with its saved settings and
    /// the keychain's secrets. A connection that's gone, or isn't a PostgreSQL one, is `MissingConnection`.
    func postgresSession(for id: ConnectionProfile.ID) async throws -> any PostgresSession {
        if let open = await MainActor.run(body: { app.openPostgresConnection(id)?.session }) { return open }
        if let session = openedPostgres[id] { return session }
        let request = try await MainActor.run { () throws -> (PostgresProfile, AppModel) in
            guard let saved = app.library.connections.first(where: { $0.id == id }), let profile = saved.postgreSQL else {
                throw TaskRunner.MissingConnection(id)
            }
            return (profile, app)
        }
        let secrets = try await request.1.library.secrets(for: id)
        let session = try await request.1.postgresConnector.connect(PostgresConnectionRequest(profile: request.0, secrets: secrets))
        openedPostgres[id] = session
        return session
    }

    /// A Redis connection's session: the one open in a window, else one connected with its saved settings and the
    /// keychain's secrets (closed by `closeOpened`). A connection that's gone, or isn't a Redis one, is
    /// `MissingConnection`.
    func redisSession(for id: ConnectionProfile.ID) async throws -> any RedisSession {
        if let open = await MainActor.run(body: { app.openRedisConnection(id)?.session }) { return open }
        if let session = openedRedis[id] { return session }
        let request = try await MainActor.run { () throws -> (RedisProfile, AppModel) in
            guard let saved = app.library.connections.first(where: { $0.id == id }), let profile = saved.redis else {
                throw TaskRunner.MissingConnection(id)
            }
            return (profile, app)
        }
        let secrets = try await request.1.library.secrets(for: id)
        let session = try await request.1.redisConnector.connect(RedisConnectionRequest(profile: request.0, secrets: secrets))
        openedRedis[id] = session
        return session
    }

    /// A SQL connection's session (SQL Server's, Azure SQL Database's…): the one open in a window, else one connected
    /// with its saved settings and the keychain's secrets through the app's connector for its kind (closed by
    /// `closeOpened`). A connection that's gone, or of a kind without a SQL connector, is `MissingConnection`.
    func relationalSession(for id: ConnectionProfile.ID) async throws -> any RelationalSession {
        if let open = await MainActor.run(body: { app.openRelationalConnection(id)?.session }) { return open }
        if let session = openedRelational[id] { return session }
        let request = try await MainActor.run { () throws -> (SavedConnection, any RelationalConnecting, AppModel) in
            guard let saved = app.library.connections.first(where: { $0.id == id }), let connector = app.relationalConnector(for: saved.kind) else {
                throw TaskRunner.MissingConnection(id)
            }
            return (saved, connector, app)
        }
        let secrets = try await request.2.library.secrets(for: id)
        let session = try await request.1.connect(request.0, secrets: secrets)
        openedRelational[id] = session
        return session
    }

    /// Whether the lender connected a Redis connection itself (rather than lending a window's).
    func hasOpenedRedis(_ id: ConnectionProfile.ID) -> Bool { openedRedis[id] != nil }

    func closeOpened() async {
        for session in opened.values { await session.disconnect() }
        for session in openedPostgres.values { await session.disconnect() }
        for session in openedRedis.values { await session.disconnect() }
        for session in openedRelational.values { await session.disconnect() }
        opened = [:]
        openedPostgres = [:]
        openedRedis = [:]
        openedRelational = [:]
    }
}

extension TaskDefinition.Job {
    /// What a run of the job counts: a PostgreSQL job's rows (a script's statements), a Redis job's keys (an upload's
    /// commands), a MongoDB job's documents.
    var unit: OperationUnit {
        switch self {
        case .postgresScript: .statements
        case .postgresExport, .postgresImport, .postgresCopy, .postgresDump: .rows
        case .redisExport, .redisCopy: .keys
        case .redisImport(let task): task.format == .commands ? .commands : .keys
        case .redisUpload: .commands
        case .relationalScript: .batches
        case .sqlServerBackup, .sqlServerRestore, .sqlServerMaintenance: .statements
        case .relationalExport, .relationalImport, .relationalCopy: .rows
        case .relationalDump: .objects
        case .export, .importData, .copy, .restore, .script, .compare: .documents
        }
    }
}

extension QueryText {
    /// A find's spec as the query bar writes it: its filter, projection, sort, skip and limit.
    init(spec: QuerySpec) {
        self.init(
            filter: spec.filter.isEmpty ? "" : ShellSyntax.format(.document(spec.filter)),
            projection: spec.projection.map { ShellSyntax.format(.document($0)) } ?? "",
            sort: spec.sort.map { ShellSyntax.format(.document($0)) } ?? "",
            skip: spec.skip > 0 ? String(spec.skip) : "",
            limit: spec.limit.map(String.init) ?? ""
        )
    }
}
