import Foundation

// How tasks are kept in `Tasks.json`. Choices are written with a "kind" and named fields
// (`{ "kind": "weekly", "weekdays": [2, 5], "hour": 21, "minute": 30 }`), and sets as sorted lists, so the file reads
// plainly and doesn't change when nothing did.

// MARK: Tasks

extension TaskDefinition {
    /// Bumped when a change can't be expressed as a new optional field. A task saved by a newer version then fails to
    /// decode instead of being misread, and the library keeps it as it was.
    public static let currentSchemaVersion = 1

    /// Thrown for a task saved by a newer version of PuggleDB, which this one can't be sure to read.
    public struct NewerSchemaError: Error, Hashable, Sendable, LocalizedError {
        public var schemaVersion: Int

        public var errorDescription: String? {
            "This task was saved by a newer version of PuggleDB (schema \(schemaVersion))."
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, job, schedule, created, modified
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version <= Self.currentSchemaVersion else { throw NewerSchemaError(schemaVersion: version) }
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            job: try container.decode(Job.self, forKey: .job),
            schedule: try container.decodeIfPresent(TaskSchedule.self, forKey: .schedule),
            created: try container.decode(Date.self, forKey: .created),
            modified: try container.decode(Date.self, forKey: .modified)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(job, forKey: .job)
        try container.encodeIfPresent(schedule, forKey: .schedule)
        try container.encode(created, forKey: .created)
        try container.encode(modified, forKey: .modified)
    }
}

extension TaskDefinition.Job {
    private enum CodingKeys: String, CodingKey {
        case kind, export
        case importData = "import"
        case copy, restore, script, compare
        case postgresScript, postgresExport, postgresImport, postgresCopy, postgresDump
        case redisExport, redisImport, redisCopy, redisUpload
        case relationalScript, relationalExport, relationalImport, relationalCopy, relationalDump
        case sqlServerBackup, sqlServerRestore, sqlServerMaintenance
        case sqliteMaintenance, sqliteBackup
        case dynamoDBExport, dynamoDBImport, dynamoDBCopy, dynamoDBBackup, dynamoDBPartiQL
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "export": self = .export(try container.decode(ExportTask.self, forKey: .export))
        case "import": self = .importData(try container.decode(ImportTask.self, forKey: .importData))
        case "copy": self = .copy(try container.decode(CopyTask.self, forKey: .copy))
        case "restore": self = .restore(try container.decode(RestoreTask.self, forKey: .restore))
        case "script": self = .script(try container.decode(ScriptTask.self, forKey: .script))
        case "compare": self = .compare(try container.decode(CompareTask.self, forKey: .compare))
        case "postgresScript": self = .postgresScript(try container.decode(PGScriptTask.self, forKey: .postgresScript))
        case "postgresExport": self = .postgresExport(try container.decode(PGExportTask.self, forKey: .postgresExport))
        case "postgresImport": self = .postgresImport(try container.decode(PGImportTask.self, forKey: .postgresImport))
        case "postgresCopy": self = .postgresCopy(try container.decode(PGCopyTask.self, forKey: .postgresCopy))
        case "postgresDump": self = .postgresDump(try container.decode(PGDumpTask.self, forKey: .postgresDump))
        case "redisExport": self = .redisExport(try container.decode(RedisExportTask.self, forKey: .redisExport))
        case "redisImport": self = .redisImport(try container.decode(RedisImportTask.self, forKey: .redisImport))
        case "redisCopy": self = .redisCopy(try container.decode(RedisCopyTask.self, forKey: .redisCopy))
        case "redisUpload": self = .redisUpload(try container.decode(RedisUploadTask.self, forKey: .redisUpload))
        case "relationalScript": self = .relationalScript(try container.decode(RelationalScriptTask.self, forKey: .relationalScript))
        case "relationalExport": self = .relationalExport(try container.decode(RelationalExportTask.self, forKey: .relationalExport))
        case "relationalImport": self = .relationalImport(try container.decode(RelationalImportTask.self, forKey: .relationalImport))
        case "relationalCopy": self = .relationalCopy(try container.decode(RelationalCopyTask.self, forKey: .relationalCopy))
        case "relationalDump": self = .relationalDump(try container.decode(RelationalDumpTask.self, forKey: .relationalDump))
        case "sqlServerBackup": self = .sqlServerBackup(try container.decode(SQLServerBackupTask.self, forKey: .sqlServerBackup))
        case "sqlServerRestore": self = .sqlServerRestore(try container.decode(SQLServerRestoreTask.self, forKey: .sqlServerRestore))
        case "sqlServerMaintenance": self = .sqlServerMaintenance(try container.decode(SQLServerMaintenanceTask.self, forKey: .sqlServerMaintenance))
        case "sqliteMaintenance": self = .sqliteMaintenance(try container.decode(SQLiteMaintenanceTask.self, forKey: .sqliteMaintenance))
        case "sqliteBackup": self = .sqliteBackup(try container.decode(SQLiteBackupTask.self, forKey: .sqliteBackup))
        case "dynamoDBExport": self = .dynamoDBExport(try container.decode(DynamoDBExportTask.self, forKey: .dynamoDBExport))
        case "dynamoDBImport": self = .dynamoDBImport(try container.decode(DynamoDBImportTask.self, forKey: .dynamoDBImport))
        case "dynamoDBCopy": self = .dynamoDBCopy(try container.decode(DynamoDBCopyTask.self, forKey: .dynamoDBCopy))
        case "dynamoDBBackup": self = .dynamoDBBackup(try container.decode(DynamoDBBackupTask.self, forKey: .dynamoDBBackup))
        case "dynamoDBPartiQL": self = .dynamoDBPartiQL(try container.decode(DynamoDBPartiQLTask.self, forKey: .dynamoDBPartiQL))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A task of a kind this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .export(let task):
            try container.encode("export", forKey: .kind)
            try container.encode(task, forKey: .export)
        case .importData(let task):
            try container.encode("import", forKey: .kind)
            try container.encode(task, forKey: .importData)
        case .copy(let task):
            try container.encode("copy", forKey: .kind)
            try container.encode(task, forKey: .copy)
        case .restore(let task):
            try container.encode("restore", forKey: .kind)
            try container.encode(task, forKey: .restore)
        case .script(let task):
            try container.encode("script", forKey: .kind)
            try container.encode(task, forKey: .script)
        case .compare(let task):
            try container.encode("compare", forKey: .kind)
            try container.encode(task, forKey: .compare)
        case .postgresScript(let task):
            try container.encode("postgresScript", forKey: .kind)
            try container.encode(task, forKey: .postgresScript)
        case .postgresExport(let task):
            try container.encode("postgresExport", forKey: .kind)
            try container.encode(task, forKey: .postgresExport)
        case .postgresImport(let task):
            try container.encode("postgresImport", forKey: .kind)
            try container.encode(task, forKey: .postgresImport)
        case .postgresCopy(let task):
            try container.encode("postgresCopy", forKey: .kind)
            try container.encode(task, forKey: .postgresCopy)
        case .postgresDump(let task):
            try container.encode("postgresDump", forKey: .kind)
            try container.encode(task, forKey: .postgresDump)
        case .redisExport(let task):
            try container.encode("redisExport", forKey: .kind)
            try container.encode(task, forKey: .redisExport)
        case .redisImport(let task):
            try container.encode("redisImport", forKey: .kind)
            try container.encode(task, forKey: .redisImport)
        case .redisCopy(let task):
            try container.encode("redisCopy", forKey: .kind)
            try container.encode(task, forKey: .redisCopy)
        case .redisUpload(let task):
            try container.encode("redisUpload", forKey: .kind)
            try container.encode(task, forKey: .redisUpload)
        case .relationalScript(let task):
            try container.encode("relationalScript", forKey: .kind)
            try container.encode(task, forKey: .relationalScript)
        case .relationalExport(let task):
            try container.encode("relationalExport", forKey: .kind)
            try container.encode(task, forKey: .relationalExport)
        case .relationalImport(let task):
            try container.encode("relationalImport", forKey: .kind)
            try container.encode(task, forKey: .relationalImport)
        case .relationalCopy(let task):
            try container.encode("relationalCopy", forKey: .kind)
            try container.encode(task, forKey: .relationalCopy)
        case .relationalDump(let task):
            try container.encode("relationalDump", forKey: .kind)
            try container.encode(task, forKey: .relationalDump)
        case .sqlServerBackup(let task):
            try container.encode("sqlServerBackup", forKey: .kind)
            try container.encode(task, forKey: .sqlServerBackup)
        case .sqlServerRestore(let task):
            try container.encode("sqlServerRestore", forKey: .kind)
            try container.encode(task, forKey: .sqlServerRestore)
        case .sqlServerMaintenance(let task):
            try container.encode("sqlServerMaintenance", forKey: .kind)
            try container.encode(task, forKey: .sqlServerMaintenance)
        case .sqliteMaintenance(let task):
            try container.encode("sqliteMaintenance", forKey: .kind)
            try container.encode(task, forKey: .sqliteMaintenance)
        case .sqliteBackup(let task):
            try container.encode("sqliteBackup", forKey: .kind)
            try container.encode(task, forKey: .sqliteBackup)
        case .dynamoDBExport(let task):
            try container.encode("dynamoDBExport", forKey: .kind)
            try container.encode(task, forKey: .dynamoDBExport)
        case .dynamoDBImport(let task):
            try container.encode("dynamoDBImport", forKey: .kind)
            try container.encode(task, forKey: .dynamoDBImport)
        case .dynamoDBCopy(let task):
            try container.encode("dynamoDBCopy", forKey: .kind)
            try container.encode(task, forKey: .dynamoDBCopy)
        case .dynamoDBBackup(let task):
            try container.encode("dynamoDBBackup", forKey: .kind)
            try container.encode(task, forKey: .dynamoDBBackup)
        case .dynamoDBPartiQL(let task):
            try container.encode("dynamoDBPartiQL", forKey: .kind)
            try container.encode(task, forKey: .dynamoDBPartiQL)
        }
    }
}

extension ExportTask.Source {
    private enum CodingKeys: String, CodingKey {
        case kind, namespace, query, aggregation, namespaces
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "collection":
            self = .collection(try container.decode(CollectionNamespace.self, forKey: .namespace))
        case "query":
            self = .query(try container.decode(CollectionNamespace.self, forKey: .namespace), try container.decode(QueryText.self, forKey: .query))
        case "aggregation":
            self = .aggregation(try container.decode(CollectionNamespace.self, forKey: .namespace), try container.decode(AggregationQuery.self, forKey: .aggregation))
        case "collections":
            self = .collections(try container.decode([CollectionNamespace].self, forKey: .namespaces))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export source this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .collection(let namespace):
            try container.encode("collection", forKey: .kind)
            try container.encode(namespace, forKey: .namespace)
        case .query(let namespace, let query):
            try container.encode("query", forKey: .kind)
            try container.encode(namespace, forKey: .namespace)
            try container.encode(query, forKey: .query)
        case .aggregation(let namespace, let aggregation):
            try container.encode("aggregation", forKey: .kind)
            try container.encode(namespace, forKey: .namespace)
            try container.encode(aggregation, forKey: .aggregation)
        case .collections(let namespaces):
            try container.encode("collections", forKey: .kind)
            try container.encode(namespaces, forKey: .namespaces)
        }
    }
}

// MARK: Schedules

extension TaskSchedule.Recurrence {
    private enum CodingKeys: String, CodingKey {
        case kind, date, minutes, hour, minute, weekdays, days
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        func time() throws -> (hour: Int, minute: Int) {
            (try container.decode(Int.self, forKey: .hour), try container.decode(Int.self, forKey: .minute))
        }
        switch kind {
        case "once":
            self = .once(try container.decode(Date.self, forKey: .date))
        case "every":
            self = .every(minutes: try container.decode(Int.self, forKey: .minutes))
        case "daily":
            let (hour, minute) = try time()
            self = .daily(hour: hour, minute: minute)
        case "weekly":
            let (hour, minute) = try time()
            self = .weekly(weekdays: Set(try container.decode([Int].self, forKey: .weekdays)), hour: hour, minute: minute)
        case "monthly":
            let (hour, minute) = try time()
            self = .monthly(days: Set(try container.decode([Int].self, forKey: .days)), hour: hour, minute: minute)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A schedule this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        func time(_ hour: Int, _ minute: Int) throws {
            try container.encode(hour, forKey: .hour)
            try container.encode(minute, forKey: .minute)
        }
        switch self {
        case .once(let date):
            try container.encode("once", forKey: .kind)
            try container.encode(date, forKey: .date)
        case .every(let minutes):
            try container.encode("every", forKey: .kind)
            try container.encode(minutes, forKey: .minutes)
        case .daily(let hour, let minute):
            try container.encode("daily", forKey: .kind)
            try time(hour, minute)
        case .weekly(let weekdays, let hour, let minute):
            try container.encode("weekly", forKey: .kind)
            try container.encode(weekdays.sorted(), forKey: .weekdays)
            try time(hour, minute)
        case .monthly(let days, let hour, let minute):
            try container.encode("monthly", forKey: .kind)
            try container.encode(days.sorted(), forKey: .days)
            try time(hour, minute)
        }
    }
}

// MARK: Runs

extension TaskRun.Outcome {
    private enum CodingKeys: String, CodingKey {
        case kind, reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "succeeded": self = .succeeded
        case "stopped": self = .stopped
        case "failed": self = .failed(try container.decode(String.self, forKey: .reason))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A run outcome this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .succeeded:
            try container.encode("succeeded", forKey: .kind)
        case .stopped:
            try container.encode("stopped", forKey: .kind)
        case .failed(let reason):
            try container.encode("failed", forKey: .kind)
            try container.encode(reason, forKey: .reason)
        }
    }
}

// MARK: The library

extension TaskLibrary {
    private enum CodingKeys: String, CodingKey {
        case tasks, runs
    }

    /// Tasks this version can't read are kept as they were, to be written back; runs it can't read (their task's
    /// history, made by a newer version) are left out.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tasks = try container.decode([Readable<TaskDefinition>].self, forKey: .tasks)
        let runs = try container.decodeIfPresent([Readable<TaskRun>].self, forKey: .runs) ?? []
        self.init(tasks: tasks.compactMap(\.value), runs: runs.compactMap(\.value))
        unreadTasks = tasks.compactMap(\.raw)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var list = container.nestedUnkeyedContainer(forKey: .tasks)
        for task in tasks { try list.encode(task) }
        for task in unreadTasks { try list.encode(task) }
        try container.encode(runs, forKey: .runs)
    }
}

/// One item of a list in the file: read when this version can, otherwise kept as the JSON it was.
private struct Readable<Value: Decodable>: Decodable {
    var value: Value?
    var raw: JSONValue?

    init(from decoder: any Decoder) throws {
        do {
            value = try Value(from: decoder)
            raw = nil
        } catch {
            value = nil
            raw = try JSONValue(from: decoder)
        }
    }
}
