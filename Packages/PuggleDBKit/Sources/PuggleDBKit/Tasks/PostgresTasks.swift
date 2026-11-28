import Foundation

/// SQL run on a PostgreSQL database a statement at a time: a script kept with the task, or a SQL file (a dump to
/// restore) read as it runs. What each statement did is kept as the run's output.
public struct PGScriptTask: Hashable, Sendable, Codable {
    public enum Script: Hashable, Sendable {
        case text(String)
        case file(TaskLocation)
    }

    public var connectionID: ConnectionProfile.ID
    public var database: String
    public var script: Script
    /// The run stops, and fails, at the first statement that fails; otherwise it reports the statement and goes on.
    public var stopsOnError: Bool
    /// Everything in one transaction, rolled back when a statement fails and `stopsOnError` is set.
    public var singleTransaction: Bool

    public init(connectionID: ConnectionProfile.ID, database: String, script: Script, stopsOnError: Bool = true, singleTransaction: Bool = false) {
        self.connectionID = connectionID
        self.database = database
        self.script = script
        self.stopsOnError = stopsOnError
        self.singleTransaction = singleTransaction
    }
}

/// A PostgreSQL export to run again: what it reads, its format, and where it writes.
public struct PGExportTask: Hashable, Sendable, Codable {
    public enum Source: Hashable, Sendable {
        /// A table's or view's rows, filtered and sorted as a table tab shows them (nil: every row).
        case relation(PGRelationRef, PGTableQuery?)
        case query(sql: String, database: String)
        /// Several tables, each to its own file in a folder.
        case relations([PGRelationRef])
    }

    public var connectionID: ConnectionProfile.ID
    public var source: Source
    public var format: PGExportFormat
    /// A file (one relation's or a query's rows), or a folder.
    public var destination: TaskLocation
    /// Each run writes a file of its own, its name ending with the date and time ("public.orders 2026-11-28 03.00.csv"),
    /// rather than replacing the last run's.
    public var datesFileNames: Bool

    public init(connectionID: ConnectionProfile.ID, source: Source, format: PGExportFormat, destination: TaskLocation, datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

/// A file read into a PostgreSQL table, as `PGImportJob` reads it.
public struct PGImportTask: Hashable, Sendable, Codable {
    /// A column of a table the import makes.
    public struct Column: Hashable, Sendable, Codable {
        public var name: String
        /// The type as SQL writes it: "integer", "numeric(10,2)", "timestamp with time zone".
        public var type: String

        public init(name: String, type: String) {
            self.name = name
            self.type = type
        }
    }

    public var connectionID: ConnectionProfile.ID
    public var source: TaskLocation
    public var format: PGImportFormat
    public var target: PGRelationRef
    public var createsTable: Bool
    public var createColumns: [Column]
    /// The file's columns (by position) to the table's; nil skips one. Empty: by name, then by position.
    public var mapping: [String?]
    public var method: PGImportMethod
    public var truncatesFirst: Bool

    public init(connectionID: ConnectionProfile.ID, source: TaskLocation, format: PGImportFormat, target: PGRelationRef, createsTable: Bool = false,
                createColumns: [Column] = [], mapping: [String?] = [], method: PGImportMethod = .copy, truncatesFirst: Bool = false) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.target = target
        self.createsTable = createsTable
        self.createColumns = createColumns
        self.mapping = mapping
        self.method = method
        self.truncatesFirst = truncatesFirst
    }
}

/// Copies PostgreSQL tables from one connection to another (or the same one's), as `PGTableCopy` does.
public struct PGCopyTask: Hashable, Sendable {
    public var sourceConnectionID: ConnectionProfile.ID
    public var targetConnectionID: ConnectionProfile.ID
    public var sources: [PGRelationRef]
    public var targetDatabase: String
    public var targetSchema: String
    /// A target name other than the source's, by source.
    public var renames: [PGRelationRef: String]
    public var existing: PGExistingTablePolicy
    public var createsTables: Bool
    public var copiesRows: Bool
    public var copiesForeignKeys: Bool

    public init(sourceConnectionID: ConnectionProfile.ID, targetConnectionID: ConnectionProfile.ID, sources: [PGRelationRef], targetDatabase: String,
                targetSchema: String, renames: [PGRelationRef: String] = [:], existing: PGExistingTablePolicy = .append, createsTables: Bool = true,
                copiesRows: Bool = true, copiesForeignKeys: Bool = true) {
        self.sourceConnectionID = sourceConnectionID
        self.targetConnectionID = targetConnectionID
        self.sources = sources
        self.targetDatabase = targetDatabase
        self.targetSchema = targetSchema
        self.renames = renames
        self.existing = existing
        self.createsTables = createsTables
        self.copiesRows = copiesRows
        self.copiesForeignKeys = copiesForeignKeys
    }
}

/// A PostgreSQL database, schemas or tables written as a SQL script, as `PGDumpJob` writes it.
public struct PGDumpTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    public var scope: PGDumpJob.Scope
    public var includesDefinitions: Bool
    public var includesRows: Bool
    public var rowsAsInserts: Bool
    public var includesDrops: Bool
    public var includesOwnersAndPrivileges: Bool
    /// The script's file.
    public var destination: TaskLocation
    /// Each run writes a script of its own, its name ending with the date and time ("shop 2026-11-28 03.00.sql").
    public var datesFileNames: Bool

    public init(connectionID: ConnectionProfile.ID, scope: PGDumpJob.Scope, includesDefinitions: Bool = true, includesRows: Bool = true,
                rowsAsInserts: Bool = false, includesDrops: Bool = false, includesOwnersAndPrivileges: Bool = false, destination: TaskLocation,
                datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.scope = scope
        self.includesDefinitions = includesDefinitions
        self.includesRows = includesRows
        self.rowsAsInserts = rowsAsInserts
        self.includesDrops = includesDrops
        self.includesOwnersAndPrivileges = includesOwnersAndPrivileges
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

// MARK: Coding

extension PGScriptTask.Script: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, text, file
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "text": self = .text(try container.decode(String.self, forKey: .text))
        case "file": self = .file(try container.decode(TaskLocation.self, forKey: .file))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A script this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .kind)
            try container.encode(text, forKey: .text)
        case .file(let location):
            try container.encode("file", forKey: .kind)
            try container.encode(location, forKey: .file)
        }
    }
}

extension PGExportTask.Source: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, relation, query, sql, database, relations
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "relation":
            self = .relation(try container.decode(PGRelationRef.self, forKey: .relation), try container.decodeIfPresent(PGTableQuery.self, forKey: .query))
        case "query":
            self = .query(sql: try container.decode(String.self, forKey: .sql), database: try container.decode(String.self, forKey: .database))
        case "relations":
            self = .relations(try container.decode([PGRelationRef].self, forKey: .relations))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export source this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .relation(let relation, let query):
            try container.encode("relation", forKey: .kind)
            try container.encode(relation, forKey: .relation)
            try container.encodeIfPresent(query, forKey: .query)
        case .query(let sql, let database):
            try container.encode("query", forKey: .kind)
            try container.encode(sql, forKey: .sql)
            try container.encode(database, forKey: .database)
        case .relations(let relations):
            try container.encode("relations", forKey: .kind)
            try container.encode(relations, forKey: .relations)
        }
    }
}

/// Renames are kept as a list (`[{ "source": {…}, "name": "orders_copy" }]`), since a relation isn't a JSON key.
extension PGCopyTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case sourceConnectionID, targetConnectionID, sources, targetDatabase, targetSchema, renames, existing, createsTables, copiesRows, copiesForeignKeys
    }

    private struct Rename: Codable {
        var source: PGRelationRef
        var name: String
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let renames = try container.decodeIfPresent([Rename].self, forKey: .renames) ?? []
        self.init(
            sourceConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .sourceConnectionID),
            targetConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .targetConnectionID),
            sources: try container.decode([PGRelationRef].self, forKey: .sources),
            targetDatabase: try container.decode(String.self, forKey: .targetDatabase),
            targetSchema: try container.decode(String.self, forKey: .targetSchema),
            renames: Dictionary(renames.map { ($0.source, $0.name) }, uniquingKeysWith: { _, last in last }),
            existing: try container.decode(PGExistingTablePolicy.self, forKey: .existing),
            createsTables: try container.decode(Bool.self, forKey: .createsTables),
            copiesRows: try container.decode(Bool.self, forKey: .copiesRows),
            copiesForeignKeys: try container.decode(Bool.self, forKey: .copiesForeignKeys)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceConnectionID, forKey: .sourceConnectionID)
        try container.encode(targetConnectionID, forKey: .targetConnectionID)
        try container.encode(sources, forKey: .sources)
        try container.encode(targetDatabase, forKey: .targetDatabase)
        try container.encode(targetSchema, forKey: .targetSchema)
        // In the sources' order, so the file doesn't change when nothing did.
        let renamed = sources.compactMap { source in renames[source].map { Rename(source: source, name: $0) } }
        try container.encode(renamed, forKey: .renames)
        try container.encode(existing, forKey: .existing)
        try container.encode(createsTables, forKey: .createsTables)
        try container.encode(copiesRows, forKey: .copiesRows)
        try container.encode(copiesForeignKeys, forKey: .copiesForeignKeys)
    }
}
