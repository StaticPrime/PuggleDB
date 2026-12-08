import Foundation

/// What a task does, in a line: "Export shop.orders as JSON to orders.json".
enum TaskText {
    static func summary(_ job: TaskDefinition.Job, connectionName: (ConnectionProfile.ID) -> String?) -> String {
        switch job {
        case .export(let task):
            return "Export \(exported(task.source)) as \(formatName(task.format)) to \(task.destination.name)"
        case .importData(let task):
            return "Import \(task.source.name) into \(task.target)"
        case .copy(let task):
            let what = task.sources.count == 1 ? task.sources[0].description : collections(task.sources.count)
            let target = place(task.targetDatabase, on: connectionName(task.targetConnectionID))
            guard task.sourceConnectionID != task.targetConnectionID, let source = connectionName(task.sourceConnectionID) else {
                return "Copy \(what) into \(target)"
            }
            return "Copy \(what) from \(source) into \(target)"
        case .restore(let task):
            var text = "Restore "
            switch task.items.count {
            case 0: text += task.folder.name
            case 1: text += "\(task.items[0].database).\(task.items[0].collection) from \(task.folder.name)"
            default: text += "\(collections(task.items.count)) from \(task.folder.name)"
            }
            return text + (connectionName(task.connectionID).map { " into " + $0 } ?? "")
        case .script(let task):
            return "Run a script on \(task.database)"
        case .compare(let task):
            // Connections are named only when there are two to tell apart.
            let names: (String?, String?) = task.sourceConnectionID == task.targetConnectionID
                ? (nil, nil) : (connectionName(task.sourceConnectionID), connectionName(task.targetConnectionID))
            if let source = names.0, let target = names.1 {
                return "Compare \(task.source) on \(source) with \(task.target) on \(target)"
            }
            return "Compare \(task.source) with \(task.target)"
        case .postgresScript(let task):
            switch task.script {
            case .text: return "Run a script on \(task.database)"
            case .file(let location): return "Run \(location.name) on \(task.database)"
            }
        case .postgresExport(let task):
            return "Export \(exported(task.source)) as \(formatName(task.format)) to \(task.destination.name)"
        case .postgresImport(let task):
            return "Import \(task.source.name) into \(relation(task.target))"
        case .postgresCopy(let task):
            let what = task.sources.count == 1 ? relation(task.sources[0]) : tables(task.sources.count)
            let target = place(task.targetDatabase + "." + task.targetSchema, on: connectionName(task.targetConnectionID))
            guard task.sourceConnectionID != task.targetConnectionID, let source = connectionName(task.sourceConnectionID) else {
                return "Copy \(what) into \(target)"
            }
            return "Copy \(what) from \(source) into \(target)"
        case .postgresDump(let task):
            return "Dump \(dumped(task.scope)) to \(task.destination.name)"
        case .redisExport(let task):
            let source = redisPlace(task.filter.database, on: connectionName(task.connectionID))
            return "Export \(redisKeys(task.filter)) from \(source) as \(task.format.displayName) to \(task.destination.name)"
        case .redisImport(let task):
            return "Import \(task.source.name) into \(redisPlace(task.database, on: connectionName(task.connectionID)))" + redisRename(task.rename)
        case .redisCopy(let task):
            let what = redisKeys(task.filter)
            guard task.sourceConnectionID != task.targetConnectionID else {
                let databases = "from \(RedisTransferText.database(task.filter.database)) into \(RedisTransferText.database(task.targetDatabase))"
                return "Copy \(what) \(databases)" + (connectionName(task.sourceConnectionID).map { " on " + $0 } ?? "") + redisRename(task.rename)
            }
            let source = redisPlace(task.filter.database, on: connectionName(task.sourceConnectionID))
            let target = redisPlace(task.targetDatabase, on: connectionName(task.targetConnectionID))
            return "Copy \(what) from \(source) into \(target)" + redisRename(task.rename)
        case .redisUpload(let task):
            return "Run \(task.file.name) on \(redisPlace(task.database, on: connectionName(task.connectionID)))"
        case .relationalScript(let task): return task.summary(connectionName: connectionName)
        case .relationalExport(let task): return task.summary(connectionName: connectionName)
        case .relationalImport(let task): return task.summary(connectionName: connectionName)
        case .relationalCopy(let task): return task.summary(connectionName: connectionName)
        case .relationalDump(let task): return task.summary(connectionName: connectionName)
        case .sqlServerBackup(let task): return task.summary(connectionName: connectionName)
        case .sqlServerRestore(let task): return task.summary(connectionName: connectionName)
        case .sqlServerMaintenance(let task): return task.summary(connectionName: connectionName)
        case .sqliteMaintenance(let task): return task.summary(connectionName: connectionName)
        case .sqliteBackup(let task): return task.summary(connectionName: connectionName)
        case .dynamoDBExport(let task): return task.summary(connectionName: connectionName)
        case .dynamoDBImport(let task): return task.summary(connectionName: connectionName)
        case .dynamoDBCopy(let task): return task.summary(connectionName: connectionName)
        case .dynamoDBBackup(let task): return task.summary(connectionName: connectionName)
        case .dynamoDBPartiQL(let task): return task.summary(connectionName: connectionName)
        }
    }

    /// "Pug Cache db0", or "db0" when the connection's name isn't known.
    private static func redisPlace(_ database: Int, on connection: String?) -> String {
        (connection.map { $0 + " " } ?? "") + RedisTransferText.database(database)
    }

    /// The keys a filter takes, in words: "every key", "keys matching user:*", "hash and string keys matching
    /// user:*", "user:1", "3 keys".
    private static func redisKeys(_ filter: RedisTransferFilter) -> String {
        let types = filter.types.map { $0 == .json ? "JSON" : $0.displayName.lowercased() }
        if !filter.keys.isEmpty {
            let count = Set(filter.keys).count
            return count == 1 ? filter.keys[0].text : "\(TransferText.number(count)) keys"
        }
        let kinds = types.isEmpty ? "keys" : TransferText.list(types) + " keys"
        guard !filter.matchesEveryName else { return types.isEmpty ? "every key" : "every " + TransferText.list(types) + " key" }
        return kinds + " matching " + filter.patternText
    }

    /// ", adding the prefix archive:", ", renaming user: to customer:", or nothing.
    private static func redisRename(_ rename: RedisTransferKeyRename) -> String {
        guard !rename.keepsNames else { return "" }
        let adding = RedisKey(rename.adding).text
        guard !rename.removing.isEmpty else { return ", adding the prefix " + adding }
        let removing = RedisKey(rename.removing).text
        return rename.adding.isEmpty ? ", removing the prefix " + removing : ", renaming " + removing + " to " + adding
    }

    /// "shop.public.orders": a relation with its database, each part quoted as SQL needs it.
    private static func relation(_ ref: PGRelationRef) -> String {
        PGTransferNames.withDatabase(ref)
    }

    private static func tables(_ count: Int) -> String {
        count == 1 ? "1 table" : "\(TransferText.number(count)) tables"
    }

    private static func exported(_ source: PGExportTask.Source) -> String {
        switch source {
        case .relation(let ref, nil): return relation(ref)
        case .relation(let ref, _?): return "rows of \(relation(ref))"
        case .query(_, let database): return "a query on \(database)"
        case .relations(let refs):
            guard refs.count != 1 else { return relation(refs[0]) }
            let databases = Set(refs.map(\.database))
            return tables(refs.count) + (databases.count == 1 ? " from \(databases.first ?? "")" : "")
        }
    }

    private static func formatName(_ format: PGExportFormat) -> String {
        switch format {
        case .csv(let options): options.delimiter == "\t" ? "TSV" : "CSV"
        case .json(let lines, _): lines ? "JSON Lines" : "JSON"
        case .sqlInserts: "INSERT statements"
        }
    }

    private static func dumped(_ scope: PGDumpJob.Scope) -> String {
        switch scope {
        case .database(let database): return database
        case .schemas(let database, let schemas):
            return schemas.count == 1 ? database + "." + schemas[0] : "\(TransferText.number(schemas.count)) schemas of \(database)"
        case .relations(let refs):
            guard refs.count != 1 else { return relation(refs[0]) }
            let databases = Set(refs.map(\.database))
            return tables(refs.count) + (databases.count == 1 ? " of \(databases.first ?? "")" : "")
        }
    }

    private static func exported(_ source: ExportTask.Source) -> String {
        switch source {
        case .collection(let namespace): return namespace.description
        case .query(let namespace, _): return "a query on \(namespace)"
        case .aggregation(let namespace, _): return "an aggregation on \(namespace)"
        case .collections(let namespaces):
            guard namespaces.count != 1 else { return namespaces[0].description }
            let databases = Set(namespaces.map(\.database))
            return collections(namespaces.count) + (databases.count == 1 ? " from \(databases.first ?? "")" : "")
        }
    }

    private static func formatName(_ format: ExportFormat) -> String {
        switch format {
        case .json: "JSON"
        case .csv: "CSV"
        case .bsonDump: "a dump"
        }
    }

    private static func collections(_ count: Int) -> String {
        count == 1 ? "1 collection" : "\(TransferText.number(count)) collections"
    }

    /// "Analytics · archive", or the database alone when the connection's name isn't known.
    private static func place(_ database: String, on connection: String?) -> String {
        connection.map { $0 + " · " + database } ?? database
    }
}
