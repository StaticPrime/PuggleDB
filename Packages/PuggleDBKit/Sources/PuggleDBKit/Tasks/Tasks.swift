import Foundation

/// A file or folder a task reads or writes, kept so a later run can reach it again: a bookmark (security-scoped in the
/// app's sandbox) and its path as last known.
public struct TaskLocation: Hashable, Sendable, Codable {
    public var bookmark: Data
    /// For showing; the bookmark finds the item if it moved.
    public var path: String
    public var isFolder: Bool
    /// For a file kept by its folder (one that wasn't there yet, or an export's file): its name in the folder the
    /// bookmark finds. Nil when the bookmark is the item's own.
    public var fileName: String?

    /// Makes a location of a file or folder the person chose (it must exist, a file's folder for a file that doesn't
    /// yet). `bookmarksFolder` keeps a file by its folder and name even when it's there, as an export's file should be:
    /// a run then writes it again after it was moved or deleted, and can write dated names beside it. Throws a
    /// readable error when the item (or a new file's folder) isn't there.
    public init(url: URL, isFolder: Bool, bookmarksFolder: Bool = false) throws {
        let kept = try TaskBookmarks.keep(url, isFolder: isFolder, bookmarksFolder: bookmarksFolder)
        bookmark = kept.bookmark
        path = url.path
        self.isFolder = isFolder
        fileName = kept.fileName
    }

    /// The file's or folder's name as last known: "orders.json", "Exports".
    public var name: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    /// Runs `body` with the location's URL, with access to it for as long as `body` runs. Throws a readable error
    /// when it can't be found or reached any more: "The folder “Exports” can’t be found. Choose it again in the task."
    /// A stale bookmark (its item moved) still finds the item.
    public func withAccess<T: Sendable>(_ body: (URL) async throws -> T) async throws -> T {
        let found = try TaskBookmarks.resolve(self)
        let isAccessing = found.startAccessingSecurityScopedResource()
        defer {
            if isAccessing { found.stopAccessingSecurityScopedResource() }
        }
        // Checked with access, which the sandbox may need to see the item at all.
        try TaskBookmarks.checkReachable(found, for: self)
        return try await body(fileName.map { found.appendingPathComponent($0, isDirectory: false) } ?? found)
    }
}

/// An export to run again: what it reads, its format, and where it writes.
public struct ExportTask: Hashable, Sendable, Codable {
    public enum Source: Hashable, Sendable, Codable {
        case collection(CollectionNamespace)
        /// A find, as the query bar has it.
        case query(CollectionNamespace, QueryText)
        case aggregation(CollectionNamespace, AggregationQuery)
        case collections([CollectionNamespace])
    }

    public var connectionID: ConnectionProfile.ID
    public var source: Source
    public var format: ExportFormat
    /// A file (one collection's JSON or CSV), or a folder.
    public var destination: TaskLocation
    /// Each run writes a file of its own, its name ending with the date and time ("orders 2026-11-28 03.00.json"),
    /// rather than replacing the last run's.
    public var datesFileNames: Bool

    public init(connectionID: ConnectionProfile.ID, source: Source, format: ExportFormat, destination: TaskLocation, datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

public struct ImportTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    public var source: TaskLocation
    public var format: ImportFormat
    public var csv: CSVImportOptions
    public var target: CollectionNamespace
    public var mode: InsertionMode
    public var stopsAtFirstError: Bool

    public init(connectionID: ConnectionProfile.ID, source: TaskLocation, format: ImportFormat, csv: CSVImportOptions = CSVImportOptions(),
                target: CollectionNamespace, mode: InsertionMode = .insert, stopsAtFirstError: Bool = false) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.csv = csv
        self.target = target
        self.mode = mode
        self.stopsAtFirstError = stopsAtFirstError
    }
}

/// Copies collections from one connection's database to another's (or the same one's).
public struct CopyTask: Hashable, Sendable {
    public var sourceConnectionID: ConnectionProfile.ID
    public var targetConnectionID: ConnectionProfile.ID
    public var sources: [CollectionNamespace]
    public var targetDatabase: String
    /// A target name other than the source's, by source.
    public var renames: [CollectionNamespace: String]
    public var existing: ExistingCollectionPolicy
    public var copiesIndexes: Bool
    public var copiesOptions: Bool

    public init(sourceConnectionID: ConnectionProfile.ID, targetConnectionID: ConnectionProfile.ID, sources: [CollectionNamespace], targetDatabase: String,
                renames: [CollectionNamespace: String] = [:], existing: ExistingCollectionPolicy = .append, copiesIndexes: Bool = true, copiesOptions: Bool = true) {
        self.sourceConnectionID = sourceConnectionID
        self.targetConnectionID = targetConnectionID
        self.sources = sources
        self.targetDatabase = targetDatabase
        self.renames = renames
        self.existing = existing
        self.copiesIndexes = copiesIndexes
        self.copiesOptions = copiesOptions
    }
}

/// Renames are kept as a list (`"renamedCollections": [{ "source": {…}, "name": "orders_2026" }]`), which keeps apart two
/// collections whose names differ only in how an accent is written, and as the older `"renames"` object by
/// "database.collection" too, for versions that read only that.
extension CopyTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case sourceConnectionID, targetConnectionID, sources, targetDatabase, renames, renamedCollections, existing, copiesIndexes, copiesOptions
    }

    /// A source and its new name, as the list keeps them.
    private struct Rename: Codable {
        var source: CollectionNamespace
        var name: String
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sources = try container.decode([CollectionNamespace].self, forKey: .sources)
        var renames: [CollectionNamespace: String] = [:]
        if let list = try container.decodeIfPresent([Rename].self, forKey: .renamedCollections) {
            for rename in list { renames[rename.source] = rename.name }
        } else {
            // A task saved before the list: each key is its source's "database.collection", byte for byte.
            let older = try container.decodeIfPresent([String: String].self, forKey: .renames) ?? [:]
            for source in sources {
                if let name = older.first(where: { ScalarName.same($0.key, source.description) })?.value { renames[source] = name }
            }
        }
        self.init(
            sourceConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .sourceConnectionID),
            targetConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .targetConnectionID),
            sources: sources,
            targetDatabase: try container.decode(String.self, forKey: .targetDatabase),
            renames: renames,
            existing: try container.decode(ExistingCollectionPolicy.self, forKey: .existing),
            copiesIndexes: try container.decode(Bool.self, forKey: .copiesIndexes),
            copiesOptions: try container.decode(Bool.self, forKey: .copiesOptions)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceConnectionID, forKey: .sourceConnectionID)
        try container.encode(targetConnectionID, forKey: .targetConnectionID)
        try container.encode(sources, forKey: .sources)
        try container.encode(targetDatabase, forKey: .targetDatabase)
        // In the sources' order, so the file doesn't change when nothing did.
        let renamed = sources.compactMap { source in renames[source].map { Rename(source: source, name: $0) } }
        try container.encode(Dictionary(renamed.map { ($0.source.description, $0.name) }, uniquingKeysWith: { first, _ in first }), forKey: .renames)
        try container.encode(renamed, forKey: .renamedCollections)
        try container.encode(existing, forKey: .existing)
        try container.encode(copiesIndexes, forKey: .copiesIndexes)
        try container.encode(copiesOptions, forKey: .copiesOptions)
    }
}

/// Restores a dump folder's collections.
public struct RestoreTask: Hashable, Sendable, Codable {
    public struct Item: Hashable, Sendable, Codable {
        /// The dump's database and collection.
        public var database: String
        public var collection: String
        public var target: CollectionNamespace

        public init(database: String, collection: String, target: CollectionNamespace) {
            self.database = database
            self.collection = collection
            self.target = target
        }
    }

    public var connectionID: ConnectionProfile.ID
    public var folder: TaskLocation
    /// Empty: every collection in the folder, under its own name.
    public var items: [Item]
    public var mode: InsertionMode
    public var restoresIndexes: Bool
    public var restoresOptions: Bool
    public var stopsAtFirstError: Bool

    public init(connectionID: ConnectionProfile.ID, folder: TaskLocation, items: [Item] = [], mode: InsertionMode = .insert, restoresIndexes: Bool = true,
                restoresOptions: Bool = true, stopsAtFirstError: Bool = false) {
        self.connectionID = connectionID
        self.folder = folder
        self.items = items
        self.mode = mode
        self.restoresIndexes = restoresIndexes
        self.restoresOptions = restoresOptions
        self.stopsAtFirstError = stopsAtFirstError
    }
}

/// A shell script, run as the shell runs it; what it prints is kept with the run.
public struct ScriptTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    public var database: String
    public var script: String
    /// Lets the script update, replace, delete, drop and rename without the confirmation the shell asks for. A task
    /// runs with nobody to answer, so without this those statements are refused and the run fails at the first; with
    /// it, the person agreed to them when they saved the task. Inserts and reads never ask.
    public var allowsChanges: Bool

    public init(connectionID: ConnectionProfile.ID, database: String, script: String, allowsChanges: Bool = false) {
        self.connectionID = connectionID
        self.database = database
        self.script = script
        self.allowsChanges = allowsChanges
    }
}

/// Compares two collections; the run keeps what it found (not the differences themselves, and nothing is synced).
public struct CompareTask: Hashable, Sendable, Codable {
    public var sourceConnectionID: ConnectionProfile.ID
    public var source: CollectionNamespace
    public var targetConnectionID: ConnectionProfile.ID
    public var target: CollectionNamespace
    public var matchFields: [String]
    public var numbersAsEqual: Bool
    public var ignoredFields: [String]

    public init(sourceConnectionID: ConnectionProfile.ID, source: CollectionNamespace, targetConnectionID: ConnectionProfile.ID, target: CollectionNamespace,
                matchFields: [String] = ["_id"], numbersAsEqual: Bool = false, ignoredFields: [String] = []) {
        self.sourceConnectionID = sourceConnectionID
        self.source = source
        self.targetConnectionID = targetConnectionID
        self.target = target
        self.matchFields = matchFields
        self.numbersAsEqual = numbersAsEqual
        self.ignoredFields = ignoredFields
    }
}

/// When a task runs by itself. PuggleDB runs it only while it's open; a run missed while it was closed runs once, as
/// soon as it opens.
public struct TaskSchedule: Hashable, Sendable, Codable {
    public enum Recurrence: Hashable, Sendable, Codable {
        case once(Date)
        /// Every so many minutes (60 for hourly).
        case every(minutes: Int)
        case daily(hour: Int, minute: Int)
        /// On these weekdays (1 Sunday … 7 Saturday).
        case weekly(weekdays: Set<Int>, hour: Int, minute: Int)
        /// On these days of the month (1…31; a month without the day runs on its last day).
        case monthly(days: Set<Int>, hour: Int, minute: Int)
    }

    public var recurrence: Recurrence
    /// Not before this (to the second, as the tasks' file keeps it). `every` counts its minutes from here.
    public var start: Date
    /// Not after this.
    public var end: Date?
    public var isEnabled: Bool

    public init(recurrence: Recurrence, start: Date, end: Date? = nil, isEnabled: Bool = true) {
        self.recurrence = recurrence
        self.start = start
        self.end = end
        self.isEnabled = isEnabled
    }

    /// The first run strictly after `date`, or nil when there's none (a past `once`, past `end`, or disabled).
    /// Daily, weekly and monthly times are the calendar's wall-clock times in its time zone: a time that doesn't exist
    /// on a day the clocks go forward runs as much later as they went forward (2:30 AM at 3:30 AM), and a time that
    /// happens twice when they go back runs the first time only. `every` counts real minutes from `start`, whatever the
    /// clocks do.
    public func nextRun(after date: Date, calendar: Calendar = .current) -> Date? {
        TaskOccurrences.next(self, after: date, calendar: calendar)
    }

    /// "Every day at 3:00 AM", "Every 15 minutes", "Mondays and Thursdays at 9:30 PM, until Dec 31, 2026": English
    /// words, with dates, times and numbers as `locale` writes them, in the calendar's time zone. ", from …" is added
    /// while `start` is still to come (after `now`); whether the schedule is on isn't part of it.
    public func summary(calendar: Calendar = .current, locale: Locale = .current, now: Date = Date()) -> String {
        TaskScheduleText.summary(self, calendar: calendar, locale: locale, now: now)
    }
}

/// A saved task: a job, a name, and when it runs by itself.
public struct TaskDefinition: Identifiable, Hashable, Sendable, Codable {
    public enum Job: Hashable, Sendable, Codable {
        case export(ExportTask)
        case importData(ImportTask)
        case copy(CopyTask)
        case restore(RestoreTask)
        case script(ScriptTask)
        case compare(CompareTask)
        /// SQL run on a PostgreSQL database: a script, or a SQL file such as a dump to restore.
        case postgresScript(PGScriptTask)
        case postgresExport(PGExportTask)
        case postgresImport(PGImportTask)
        case postgresCopy(PGCopyTask)
        case postgresDump(PGDumpTask)
        /// Redis keys written to a file: PuggleDB's key file, Redis commands, or a list of the keys.
        case redisExport(RedisExportTask)
        /// A key file read into a Redis database, or a file of commands run on it.
        case redisImport(RedisImportTask)
        case redisCopy(RedisCopyTask)
        /// A file of Redis commands run on a database.
        case redisUpload(RedisUploadTask)
        /// SQL run on a database of a SQL kind after PostgreSQL (SQL Server, Azure SQL Database): a script, or a SQL file.
        case relationalScript(RelationalScriptTask)
        /// SQL rows written to files.
        case relationalExport(RelationalExportTask)
        /// A file read into a table.
        case relationalImport(RelationalImportTask)
        /// Tables copied between connections of the same kind.
        case relationalCopy(RelationalCopyTask)
        /// A database, schemas or tables written as a SQL script.
        case relationalDump(RelationalDumpTask)
        /// A SQL Server database backed up to a file on the server.
        case sqlServerBackup(SQLServerBackupTask)
        /// A SQL Server database restored from backup files on the server.
        case sqlServerRestore(SQLServerRestoreTask)
        /// SQL Server’s integrity checks, index maintenance and statistics.
        case sqlServerMaintenance(SQLServerMaintenanceTask)
        /// SQLite's checks, statistics, VACUUM and checkpoint on a connection's databases.
        case sqliteMaintenance(SQLiteMaintenanceTask)
        /// A SQLite database copied to a file.
        case sqliteBackup(SQLiteBackupTask)
        /// Amazon DynamoDB tables' items written to files.
        case dynamoDBExport(DynamoDBExportTask)
        /// A file read into an Amazon DynamoDB table.
        case dynamoDBImport(DynamoDBImportTask)
        /// Amazon DynamoDB tables' items copied between connections.
        case dynamoDBCopy(DynamoDBCopyTask)
        /// On-demand backups of Amazon DynamoDB tables.
        case dynamoDBBackup(DynamoDBBackupTask)
        /// PartiQL statements run on an Amazon DynamoDB connection.
        case dynamoDBPartiQL(DynamoDBPartiQLTask)
    }

    public var id: UUID
    public var name: String
    public var job: Job
    public var schedule: TaskSchedule?
    public var created: Date
    public var modified: Date

    public init(id: UUID = UUID(), name: String, job: Job, schedule: TaskSchedule? = nil, created: Date = Date(), modified: Date? = nil) {
        self.id = id
        self.name = name
        self.job = job
        self.schedule = schedule
        self.created = created
        self.modified = modified ?? created
    }

    /// The connections the job uses.
    public var connectionIDs: [ConnectionProfile.ID] {
        switch job {
        case .export(let task): [task.connectionID]
        case .importData(let task): [task.connectionID]
        case .copy(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .restore(let task): [task.connectionID]
        case .script(let task): [task.connectionID]
        case .compare(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .postgresScript(let task): [task.connectionID]
        case .postgresExport(let task): [task.connectionID]
        case .postgresImport(let task): [task.connectionID]
        case .postgresCopy(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .postgresDump(let task): [task.connectionID]
        case .redisExport(let task): [task.connectionID]
        case .redisImport(let task): [task.connectionID]
        case .redisCopy(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .redisUpload(let task): [task.connectionID]
        case .relationalScript(let task): [task.connectionID]
        case .relationalExport(let task): [task.connectionID]
        case .relationalImport(let task): [task.connectionID]
        case .relationalCopy(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .relationalDump(let task): [task.connectionID]
        case .sqlServerBackup(let task): [task.connectionID]
        case .sqlServerRestore(let task): [task.connectionID]
        case .sqlServerMaintenance(let task): [task.connectionID]
        case .sqliteMaintenance(let task): [task.connectionID]
        case .sqliteBackup(let task): [task.connectionID]
        case .dynamoDBExport(let task): [task.connectionID]
        case .dynamoDBImport(let task): [task.connectionID]
        case .dynamoDBCopy(let task): [task.sourceConnectionID, task.targetConnectionID]
        case .dynamoDBBackup(let task): [task.connectionID]
        case .dynamoDBPartiQL(let task): [task.connectionID]
        }
    }

    /// What it does, in a line: "Export shop.orders as JSON to orders.json". Connections aren't named; see
    /// `summary(connectionName:)`.
    public var summary: String {
        summary(connectionName: { _ in nil })
    }

    /// What it does, in a line, naming connections where a copy, a restore or a comparison goes between them:
    /// "Copy 3 collections from Local into Analytics · archive", "Restore dump into Local". `connectionName` gives a
    /// saved connection's name, or nil for one that's gone (it's then left out).
    public func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        TaskText.summary(job, connectionName: connectionName)
    }
}

/// One run of a task, and what it did.
public struct TaskRun: Identifiable, Hashable, Sendable, Codable {
    public enum Outcome: Hashable, Sendable, Codable {
        /// It ran to the end. Documents that failed on the way are counted in `failed`, with their issues.
        case succeeded
        /// Stop (or quitting) ended it part-way; what it did until then is counted.
        case stopped
        /// Why it couldn't run or go on, as a sentence: "Its connection was deleted.", "The folder “Exports” can’t
        /// be found. Choose it again in the task."
        case failed(String)
    }

    /// The most issues a run keeps; `failed` still counts every one.
    public static let maxIssues = 20

    public var id: UUID
    public var taskID: UUID
    public var started: Date
    public var finished: Date
    public var outcome: Outcome
    /// Started by the schedule (rather than Run).
    public var wasScheduled: Bool
    public var documents: Int
    public var skipped: Int
    public var failed: Int
    /// The first issues, as "location: message".
    public var issues: [String]
    /// What a script printed (its start and end, when it printed a lot), or what a comparison found, in words.
    public var output: String?
    /// The file or folder an export wrote.
    public var outputPath: String?
    /// How it went, in sentences (a MySQL import's load method and why, and what the server noted); nil when there's
    /// nothing to say, and for a run an earlier version kept.
    public var notes: [String]?

    public init(id: UUID = UUID(), taskID: UUID, started: Date, finished: Date, outcome: Outcome, wasScheduled: Bool, documents: Int = 0, skipped: Int = 0,
                failed: Int = 0, issues: [String] = [], output: String? = nil, outputPath: String? = nil, notes: [String]? = nil) {
        self.id = id
        self.taskID = taskID
        self.started = started
        self.finished = finished
        self.outcome = outcome
        self.wasScheduled = wasScheduled
        self.documents = documents
        self.skipped = skipped
        self.failed = failed
        self.issues = issues
        self.output = output
        self.outputPath = outputPath
        self.notes = notes
    }
}

/// The saved tasks and their recent runs, kept in `Tasks.json`.
///
/// A task this version can't read (saved by a newer PuggleDB, or of a kind it doesn't know) is kept as it was and
/// written back untouched, so it's there again in the version that made it.
public struct TaskLibrary: Hashable, Sendable, Codable {
    /// The most runs kept for each task.
    public static let runsKept = 50

    public var tasks: [TaskDefinition]
    /// Newest first.
    public var runs: [TaskRun]
    /// Tasks this version couldn't read, as they were in the file.
    var unreadTasks: [JSONValue] = []

    public init(tasks: [TaskDefinition] = [], runs: [TaskRun] = []) {
        self.tasks = tasks
        self.runs = runs
    }

    public subscript(id: UUID) -> TaskDefinition? { tasks.first { $0.id == id } }

    /// Adds the task, or replaces the one with its ID where it is (keeping its `created`, `modified` set to `now`).
    public mutating func save(_ task: TaskDefinition, now: Date = Date()) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else {
            tasks.append(task)
            return
        }
        var task = task
        task.created = tasks[index].created
        task.modified = now
        tasks[index] = task
    }

    /// Removes tasks and their runs.
    public mutating func remove(_ ids: Set<UUID>) {
        tasks.removeAll { ids.contains($0.id) }
        runs.removeAll { ids.contains($0.taskID) }
    }

    /// A copy named "… copy" ("… copy 2" when that's taken), without a schedule or runs, placed after the original.
    @discardableResult
    public mutating func duplicate(_ id: UUID, now: Date = Date()) -> TaskDefinition? {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = tasks[index]
        copy.id = UUID()
        copy.name = unusedName(copy.name + " copy")
        copy.schedule = nil
        copy.created = now
        copy.modified = now
        tasks.insert(copy, at: index + 1)
        return copy
    }

    /// `name`, or `name 2`, `name 3`… so no two tasks share a name.
    public func unusedName(_ name: String) -> String {
        let taken = Set(tasks.map(\.name))
        guard taken.contains(name) else { return name }
        var number = 2
        while taken.contains("\(name) \(number)") { number += 1 }
        return "\(name) \(number)"
    }

    /// Keeps a run, newest first (by when it started), dropping the task's oldest past `runsKept`. A run recorded again
    /// replaces itself. A run of a task that's no longer here (removed while it ran) isn't kept.
    public mutating func record(_ run: TaskRun) {
        guard self[run.taskID] != nil else { return }
        runs.removeAll { $0.id == run.id }
        runs.insert(run, at: runs.firstIndex { $0.started <= run.started } ?? runs.endIndex)
        let ofTask = runs.indices.filter { runs[$0].taskID == run.taskID }
        guard ofTask.count > Self.runsKept else { return }
        let dropped = Set(ofTask.dropFirst(Self.runsKept))
        runs = runs.indices.filter { !dropped.contains($0) }.map { runs[$0] }
    }

    public func runs(of taskID: UUID) -> [TaskRun] { runs.filter { $0.taskID == taskID } }
    public func lastRun(of taskID: UUID) -> TaskRun? { runs.first { $0.taskID == taskID } }

    /// When a task next runs by itself: its schedule's next run after its last run (or, never run, after its
    /// schedule's start, so a start in the past runs once). Nil without an enabled schedule. Runs missed since the last
    /// one make one run, not one each: it's the first of them, already due.
    ///
    /// Any run counts, Run's as well as the schedule's. So when the person turns a schedule on or changes it, set its
    /// `start` to that moment (or later); otherwise an occurrence missed since the task last ran is due at once.
    public func nextRun(of task: TaskDefinition, calendar: Calendar = .current) -> Date? {
        guard let schedule = task.schedule, schedule.isEnabled else { return nil }
        let after = lastRun(of: task.id)?.started ?? schedule.start.addingTimeInterval(-1)
        return schedule.nextRun(after: after, calendar: calendar)
    }

    /// The tasks due at `now`: each with a next run at or before it, in the order they fell due (the library's order
    /// for the same time). A task that's running is still listed; the caller doesn't start it twice.
    public func due(at now: Date, calendar: Calendar = .current) -> [TaskDefinition] {
        let due = tasks.enumerated().compactMap { index, task -> (task: TaskDefinition, at: Date, index: Int)? in
            guard let next = nextRun(of: task, calendar: calendar), next <= now else { return nil }
            return (task, next, index)
        }
        return due.sorted { ($0.at, $0.index) < ($1.at, $1.index) }.map(\.task)
    }
}

extension LibraryFileStore where Contents == TaskLibrary {
    /// `Tasks.json` in PuggleDB's folder: Application Support/PuggleDB/Tasks.json.
    public static func tasks(at url: URL = defaultFileURL(named: "Tasks.json")) -> LibraryFileStore<TaskLibrary> {
        LibraryFileStore(fileURL: url, description: "tasks")
    }
}

/// Runs tasks' jobs.
public struct TaskRunner: Sendable {
    /// A live session for a saved connection (the app connects with its saved settings and keychain). It throws
    /// `MissingConnection` for a connection that's no longer saved, and the connection's own error when it can't
    /// connect.
    public typealias Sessions = @Sendable (ConnectionProfile.ID) async throws -> any MongoSession

    /// A live session for a saved PostgreSQL connection, as `Sessions` is for MongoDB ones: `MissingConnection` for
    /// one that's no longer saved (or isn't a PostgreSQL connection).
    public typealias PostgresSessions = @Sendable (ConnectionProfile.ID) async throws -> any PostgresSession

    /// A live session for a saved Redis connection, as `Sessions` is for MongoDB ones: `MissingConnection` for one
    /// that's no longer saved (or isn't a Redis connection).
    public typealias RedisSessions = @Sendable (ConnectionProfile.ID) async throws -> any RedisSession

    /// A live session for a saved connection of a SQL kind after PostgreSQL (SQL Server, Azure SQL Database, Amazon
    /// Aurora MySQL, MySQL), as `Sessions` is for MongoDB ones: `MissingConnection` for one that’s no longer saved (or
    /// isn’t of such a kind).
    public typealias RelationalSessions = @Sendable (ConnectionProfile.ID) async throws -> any RelationalSession

    /// A live session for a saved Amazon DynamoDB connection, as `Sessions` is for MongoDB ones: `MissingConnection`
    /// for one that’s no longer saved (or isn’t a DynamoDB connection).
    public typealias DynamoDBSessions = @Sendable (ConnectionProfile.ID) async throws -> DynamoDBSession

    /// What `sessions` throws for a connection that isn't saved any more: the run fails with "Its connection was
    /// deleted."
    public struct MissingConnection: Error, Hashable, Sendable, LocalizedError {
        public var id: ConnectionProfile.ID

        public init(_ id: ConnectionProfile.ID) {
            self.id = id
        }

        public var errorDescription: String? { "Its connection was deleted." }
    }

    public let sessions: Sessions
    public let postgresSessions: PostgresSessions
    public let redisSessions: RedisSessions
    public let relationalSessions: RelationalSessions
    public let dynamoDBSessions: DynamoDBSessions
    /// Whose time zone dates a dated export's names.
    public let calendar: Calendar
    /// When runs start and finish.
    let now: @Sendable () -> Date
    /// What PostgreSQL jobs take from the catalog; tests stand in for it.
    var postgresServices = PGTransferServices.standard

    /// - Parameters:
    ///   - postgresSessions: sessions for PostgreSQL tasks' connections. Without it, a PostgreSQL task fails as if its
    ///     connection were deleted.
    ///   - redisSessions: sessions for Redis tasks' connections, likewise.
    ///   - relationalSessions: sessions for the relational and SQL Server tasks' connections, likewise.
    ///   - dynamoDBSessions: sessions for Amazon DynamoDB tasks' connections, likewise.
    public init(sessions: @escaping Sessions, postgresSessions: @escaping PostgresSessions = { throw MissingConnection($0) },
                redisSessions: @escaping RedisSessions = { throw MissingConnection($0) },
                relationalSessions: @escaping RelationalSessions = { throw MissingConnection($0) },
                dynamoDBSessions: @escaping DynamoDBSessions = { throw MissingConnection($0) }, calendar: Calendar = .autoupdatingCurrent,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.sessions = sessions
        self.postgresSessions = postgresSessions
        self.redisSessions = redisSessions
        self.relationalSessions = relationalSessions
        self.dynamoDBSessions = dynamoDBSessions
        self.calendar = calendar
        self.now = now
    }

    /// Runs the task's job, as its sheet would. Never throws: a failure is the run's outcome, with its reason.
    ///
    /// Sessions come from `sessions` (a PostgreSQL task's from `postgresSessions`, a Redis task's from `redisSessions`), once
    /// per connection (a copy or
    /// comparison within one connection uses one), and are left open: they're the caller's. A stop ends it as the
    /// job's own Stop does, between two batches (a script at its next statement or database call); so does cancelling
    /// the calling task.
    public func run(_ task: TaskDefinition, scheduled: Bool, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async -> TaskRun {
        let started = now()
        var run = TaskRun(taskID: task.id, started: started, finished: started, outcome: .succeeded, wasScheduled: scheduled)
        let execution = TaskExecution(sessions: sessions, postgresSessions: postgresSessions, postgresServices: postgresServices,
                                      redisSessions: redisSessions, relationalSessions: relationalSessions, calendar: calendar, started: started,
                                      stop: stop, progress: progress, dynamoDBSessions: dynamoDBSessions)
        do {
            try await execution.perform(task.job).apply(to: &run)
        } catch {
            run.outcome = TaskFailure.outcome(for: error)
        }
        run.finished = now()
        return run
    }
}
