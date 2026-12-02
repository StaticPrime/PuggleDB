import Foundation

// Tasks for every SQL database after PostgreSQL, run through `TaskRunner.relationalSessions`. Each payload decodes
// fields missing from what was saved as their defaults, so fields can be added without hiding saved tasks.

// MARK: Formats and choices

/// What an export of SQL rows writes.
public enum RelationalExportFormat: Hashable, Sendable {
    /// CSV (or TSV with a tab delimiter): the columns in `fields` order, empty for all.
    case csv(CSVExportOptions)
    /// JSON: an array of objects (indented when `pretty`), or one object per line; numbers, booleans and JSON values as
    /// JSON, NULL as null, anything else as a string of its text.
    case json(lines: Bool, pretty: Bool)
    /// INSERT statements into `table` (the source’s own when nil; a query has none, so it needs one), `rowsPerStatement`
    /// rows each.
    case sqlInserts(table: RelationalObjectRef?, rowsPerStatement: Int)

    /// The extension of the files it writes: "csv", "tsv", "json", "jsonl", "sql".
    public var fileExtension: String {
        switch self {
        case .csv(let options): options.delimiter == "\t" ? "tsv" : "csv"
        case .json(let lines, _): lines ? "jsonl" : "json"
        case .sqlInserts: "sql"
        }
    }
}

/// What an import of SQL rows reads.
public enum RelationalImportFormat: Hashable, Sendable {
    /// CSV or TSV: `delimiter` (found from the first lines when empty), a header row or not, the text that means NULL.
    case csv(delimiter: String, hasHeader: Bool, nullText: String)
    /// A JSON array of objects, or one object per line.
    case json
}

/// How an import’s rows go in.
public enum RelationalImportMethod: String, Hashable, Sendable, Codable, CaseIterable {
    /// INSERTs in batches: a bad row is reported and skipped, and the rest go in.
    case insert
    /// The kind’s bulk load (`RelationalBulkLoading`): fastest, a batch at a time.
    case bulkLoad
}

/// What a copy does when a target table is already there.
public enum RelationalExistingTablePolicy: String, Hashable, Sendable, Codable, CaseIterable {
    /// Adds the rows.
    case append
    /// Empties it first, then copies.
    case truncate
    /// Drops it, then creates it from the source’s definition.
    case replace
}

/// What a dump scripts.
public enum RelationalDumpScope: Hashable, Sendable {
    case database(String)
    case schemas(database: String, [String])
    case objects([RelationalObjectRef])
}

// MARK: Tasks

/// SQL run on a database a batch at a time: a script kept with the task, or a SQL file read as it runs. What each
/// batch did is kept as the run’s output.
public struct RelationalScriptTask: Hashable, Sendable {
    /// Where the script comes from.
    public enum Script: Hashable, Sendable {
        case text(String)
        case file(TaskLocation)
    }

    public var connectionID: ConnectionProfile.ID
    public var database: String
    public var script: Script
    /// The run stops, and fails, at the first batch that fails; otherwise it reports the batch and goes on.
    public var stopsOnError: Bool
    /// Everything in one transaction, rolled back when a batch fails and `stopsOnError` is set.
    public var singleTransaction: Bool

    public init(connectionID: ConnectionProfile.ID, database: String, script: Script, stopsOnError: Bool = true, singleTransaction: Bool = false) {
        self.connectionID = connectionID
        self.database = database
        self.script = script
        self.stopsOnError = stopsOnError
        self.singleTransaction = singleTransaction
    }
}

/// An export of SQL rows to run again: what it reads, its format, and where it writes.
public struct RelationalExportTask: Hashable, Sendable {
    /// The rows it reads.
    public enum Source: Hashable, Sendable {
        /// A table’s or view’s rows, filtered and sorted as a table tab shows them (nil: every row).
        case object(RelationalObjectRef, RelationalTableQuery?)
        case query(sql: String, database: String)
        /// Several tables, each to its own file in a folder.
        case objects([RelationalObjectRef])
    }

    public var connectionID: ConnectionProfile.ID
    public var source: Source
    public var format: RelationalExportFormat
    /// A file (one object’s or a query’s rows), or a folder.
    public var destination: TaskLocation
    /// Each run writes a file of its own, its name ending with the date and time ("dbo.orders 2026-11-28 03.00.csv"),
    /// rather than replacing the last run’s.
    public var datesFileNames: Bool

    public init(connectionID: ConnectionProfile.ID, source: Source, format: RelationalExportFormat, destination: TaskLocation, datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.source = source
        self.format = format
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

/// A file read into a table.
public struct RelationalImportTask: Hashable, Sendable {
    /// A column of a table the import makes.
    public struct Column: Hashable, Sendable, Codable {
        public var name: String
        /// The type as SQL writes it: "int", "nvarchar(100)", "decimal(10,2)".
        public var type: String

        public init(name: String, type: String) {
            self.name = name
            self.type = type
        }
    }

    public var connectionID: ConnectionProfile.ID
    public var source: TaskLocation
    public var format: RelationalImportFormat
    public var target: RelationalObjectRef
    /// Creates `target` first, with `createColumns` (or, when empty, the file’s columns with their guessed types).
    public var createsTable: Bool
    public var createColumns: [Column]
    /// The file’s columns (by position) to the table’s; nil skips one. Empty: by name, then by position.
    public var mapping: [String?]
    public var method: RelationalImportMethod
    /// Empties the table first.
    public var truncatesFirst: Bool

    public init(connectionID: ConnectionProfile.ID, source: TaskLocation, format: RelationalImportFormat, target: RelationalObjectRef, createsTable: Bool = false,
                createColumns: [Column] = [], mapping: [String?] = [], method: RelationalImportMethod = .insert, truncatesFirst: Bool = false) {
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

/// Copies tables from one connection to another (or within one), on databases of the same kind.
public struct RelationalCopyTask: Hashable, Sendable {
    public var sourceConnectionID: ConnectionProfile.ID
    public var targetConnectionID: ConnectionProfile.ID
    public var sources: [RelationalObjectRef]
    public var targetDatabase: String
    public var targetSchema: String
    /// A target name other than the source’s, by source.
    public var renames: [RelationalObjectRef: String]
    public var existing: RelationalExistingTablePolicy
    public var createsTables: Bool
    public var copiesRows: Bool
    /// The tables' indexes with them.
    public var copiesIndexes: Bool
    /// Foreign keys among the copied tables, added after their rows.
    public var copiesForeignKeys: Bool
    /// Identity columns keep the source’s values; otherwise the target numbers the rows itself.
    public var keepsIdentity: Bool
    /// Rows go in with the kind’s bulk load when it has one.
    public var usesBulkLoad: Bool
    /// Rows read and written at a time.
    public var batchSize: Int

    public init(sourceConnectionID: ConnectionProfile.ID, targetConnectionID: ConnectionProfile.ID, sources: [RelationalObjectRef], targetDatabase: String,
                targetSchema: String, renames: [RelationalObjectRef: String] = [:], existing: RelationalExistingTablePolicy = .append, createsTables: Bool = true,
                copiesRows: Bool = true, copiesIndexes: Bool = true, copiesForeignKeys: Bool = true, keepsIdentity: Bool = true, usesBulkLoad: Bool = true,
                batchSize: Int = 10_000) {
        self.sourceConnectionID = sourceConnectionID
        self.targetConnectionID = targetConnectionID
        self.sources = sources
        self.targetDatabase = targetDatabase
        self.targetSchema = targetSchema
        self.renames = renames
        self.existing = existing
        self.createsTables = createsTables
        self.copiesRows = copiesRows
        self.copiesIndexes = copiesIndexes
        self.copiesForeignKeys = copiesForeignKeys
        self.keepsIdentity = keepsIdentity
        self.usesBulkLoad = usesBulkLoad
        self.batchSize = batchSize
    }
}

/// A database, schemas or tables written as one SQL script that makes them again, with their rows when the options say
/// so (`RelationalScripting.scriptObjects`).
public struct RelationalDumpTask: Hashable, Sendable {
    public var connectionID: ConnectionProfile.ID
    public var scope: RelationalDumpScope
    public var options: RelationalScriptOptions
    /// The script’s file.
    public var destination: TaskLocation
    /// Each run writes a script of its own, its name ending with the date and time ("shop 2026-11-28 03.00.sql").
    public var datesFileNames: Bool
    /// The script is what Generate Scripts writes (`RelationalScripting.scriptObjects`, for the objects its sheet lists),
    /// even for a kind with a dump of its own (MySQL’s): a task the Generate Scripts sheet saved.
    public var usesGenerateScripts = false

    public init(connectionID: ConnectionProfile.ID, scope: RelationalDumpScope, options: RelationalScriptOptions = RelationalScriptOptions(data: .schemaAndData),
                destination: TaskLocation, datesFileNames: Bool = false) {
        self.connectionID = connectionID
        self.scope = scope
        self.options = options
        self.destination = destination
        self.datesFileNames = datesFileNames
    }
}

// MARK: Summaries

extension RelationalScriptTask {
    /// "Run a script on shop", "Run nightly.sql on shop".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        switch script {
        case .text: "Run a script on \(database)"
        case .file(let location): "Run \(location.name) on \(database)"
        }
    }
}

extension RelationalExportTask {
    /// "Export shop.dbo.orders as CSV to orders.csv".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let what: String
        switch source {
        case .object(let ref, nil): what = RelationalTaskText.object(ref)
        case .object(let ref, _?): what = "rows of " + RelationalTaskText.object(ref)
        case .query(_, let database): what = "a query on \(database)"
        case .objects(let refs): what = refs.count == 1 ? RelationalTaskText.object(refs[0]) : RelationalTaskText.tables(refs.count)
        }
        return "Export \(what) as \(RelationalTaskText.formatName(format)) to \(destination.name)"
    }
}

extension RelationalImportTask {
    /// "Import orders.csv into shop.dbo.orders".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Import \(source.name) into \(RelationalTaskText.object(target))"
    }
}

extension RelationalCopyTask {
    /// "Copy 3 tables from Local into Analytics · archive.dbo".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let what = sources.count == 1 ? RelationalTaskText.object(sources[0]) : RelationalTaskText.tables(sources.count)
        let place = targetDatabase + (targetSchema.isEmpty ? "" : "." + targetSchema)
        let target = connectionName(targetConnectionID).map { $0 + " · " + place } ?? place
        guard sourceConnectionID != targetConnectionID, let source = connectionName(sourceConnectionID) else { return "Copy \(what) into \(target)" }
        return "Copy \(what) from \(source) into \(target)"
    }
}

extension RelationalDumpTask {
    /// "Script shop to shop.sql".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let what: String
        switch scope {
        case .database(let database): what = database
        case .schemas(let database, let schemas): what = schemas.count == 1 ? database + "." + schemas[0] : "\(schemas.count) schemas of \(database)"
        case .objects(let refs): what = refs.count == 1 ? RelationalTaskText.object(refs[0]) : RelationalTaskText.tables(refs.count)
        }
        return "Script \(what) to \(destination.name)"
    }
}

/// Words the relational tasks' summaries share.
enum RelationalTaskText {
    /// "shop.dbo.orders": an object with its database, unquoted.
    static func object(_ ref: RelationalObjectRef) -> String {
        ref.database + "." + ref.displayName
    }

    static func tables(_ count: Int) -> String {
        count == 1 ? "1 table" : "\(TransferText.number(count)) tables"
    }

    static func formatName(_ format: RelationalExportFormat) -> String {
        switch format {
        case .csv(let options): options.delimiter == "\t" ? "TSV" : "CSV"
        case .json(let lines, _): lines ? "JSON Lines" : "JSON"
        case .sqlInserts: "INSERT statements"
        }
    }
}

// MARK: Coding

extension RelationalExportFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, csv, lines, pretty, table, rowsPerStatement
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "csv": self = .csv(try container.decodeIfPresent(CSVExportOptions.self, forKey: .csv) ?? CSVExportOptions())
        case "json":
            self = .json(lines: try container.decodeIfPresent(Bool.self, forKey: .lines) ?? false, pretty: try container.decodeIfPresent(Bool.self, forKey: .pretty) ?? true)
        case "sqlInserts":
            self = .sqlInserts(table: try container.decodeIfPresent(RelationalObjectRef.self, forKey: .table),
                               rowsPerStatement: try container.decodeIfPresent(Int.self, forKey: .rowsPerStatement) ?? 1000)
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export format this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .csv(let options):
            try container.encode("csv", forKey: .kind)
            try container.encode(options, forKey: .csv)
        case .json(let lines, let pretty):
            try container.encode("json", forKey: .kind)
            try container.encode(lines, forKey: .lines)
            try container.encode(pretty, forKey: .pretty)
        case .sqlInserts(let table, let rowsPerStatement):
            try container.encode("sqlInserts", forKey: .kind)
            try container.encodeIfPresent(table, forKey: .table)
            try container.encode(rowsPerStatement, forKey: .rowsPerStatement)
        }
    }
}

extension RelationalImportFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, delimiter, hasHeader, nullText
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "csv":
            self = .csv(delimiter: try container.decodeIfPresent(String.self, forKey: .delimiter) ?? "",
                        hasHeader: try container.decodeIfPresent(Bool.self, forKey: .hasHeader) ?? true,
                        nullText: try container.decodeIfPresent(String.self, forKey: .nullText) ?? "")
        case "json": self = .json
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An import format this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .csv(let delimiter, let hasHeader, let nullText):
            try container.encode("csv", forKey: .kind)
            try container.encode(delimiter, forKey: .delimiter)
            try container.encode(hasHeader, forKey: .hasHeader)
            try container.encode(nullText, forKey: .nullText)
        case .json:
            try container.encode("json", forKey: .kind)
        }
    }
}

extension RelationalDumpScope: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, database, schemas, objects
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "database": self = .database(try container.decode(String.self, forKey: .database))
        case "schemas": self = .schemas(database: try container.decode(String.self, forKey: .database), try container.decode([String].self, forKey: .schemas))
        case "objects": self = .objects(try container.decode([RelationalObjectRef].self, forKey: .objects))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "A dump scope this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .database(let database):
            try container.encode("database", forKey: .kind)
            try container.encode(database, forKey: .database)
        case .schemas(let database, let schemas):
            try container.encode("schemas", forKey: .kind)
            try container.encode(database, forKey: .database)
            try container.encode(schemas, forKey: .schemas)
        case .objects(let objects):
            try container.encode("objects", forKey: .kind)
            try container.encode(objects, forKey: .objects)
        }
    }
}

extension RelationalScriptTask.Script: Codable {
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

extension RelationalScriptTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, database, script, stopsOnError, singleTransaction
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                  database: try container.decodeIfPresent(String.self, forKey: .database) ?? "",
                  script: try container.decode(Script.self, forKey: .script),
                  stopsOnError: try container.decodeIfPresent(Bool.self, forKey: .stopsOnError) ?? true,
                  singleTransaction: try container.decodeIfPresent(Bool.self, forKey: .singleTransaction) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(database, forKey: .database)
        try container.encode(script, forKey: .script)
        try container.encode(stopsOnError, forKey: .stopsOnError)
        try container.encode(singleTransaction, forKey: .singleTransaction)
    }
}

extension RelationalExportTask.Source: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, object, query, sql, database, objects
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "object":
            self = .object(try container.decode(RelationalObjectRef.self, forKey: .object), try container.decodeIfPresent(RelationalTableQuery.self, forKey: .query))
        case "query":
            self = .query(sql: try container.decode(String.self, forKey: .sql), database: try container.decode(String.self, forKey: .database))
        case "objects":
            self = .objects(try container.decode([RelationalObjectRef].self, forKey: .objects))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export source this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .object(let object, let query):
            try container.encode("object", forKey: .kind)
            try container.encode(object, forKey: .object)
            try container.encodeIfPresent(query, forKey: .query)
        case .query(let sql, let database):
            try container.encode("query", forKey: .kind)
            try container.encode(sql, forKey: .sql)
            try container.encode(database, forKey: .database)
        case .objects(let objects):
            try container.encode("objects", forKey: .kind)
            try container.encode(objects, forKey: .objects)
        }
    }
}

extension RelationalExportTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, source, format, destination, datesFileNames
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                  source: try container.decode(Source.self, forKey: .source),
                  format: try container.decode(RelationalExportFormat.self, forKey: .format),
                  destination: try container.decode(TaskLocation.self, forKey: .destination),
                  datesFileNames: try container.decodeIfPresent(Bool.self, forKey: .datesFileNames) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(source, forKey: .source)
        try container.encode(format, forKey: .format)
        try container.encode(destination, forKey: .destination)
        try container.encode(datesFileNames, forKey: .datesFileNames)
    }
}

extension RelationalImportTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, source, format, target, createsTable, createColumns, mapping, method, truncatesFirst
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                  source: try container.decode(TaskLocation.self, forKey: .source),
                  format: try container.decode(RelationalImportFormat.self, forKey: .format),
                  target: try container.decode(RelationalObjectRef.self, forKey: .target),
                  createsTable: try container.decodeIfPresent(Bool.self, forKey: .createsTable) ?? false,
                  createColumns: try container.decodeIfPresent([Column].self, forKey: .createColumns) ?? [],
                  mapping: try container.decodeIfPresent([String?].self, forKey: .mapping) ?? [],
                  method: try container.decodeIfPresent(RelationalImportMethod.self, forKey: .method) ?? .insert,
                  truncatesFirst: try container.decodeIfPresent(Bool.self, forKey: .truncatesFirst) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(source, forKey: .source)
        try container.encode(format, forKey: .format)
        try container.encode(target, forKey: .target)
        try container.encode(createsTable, forKey: .createsTable)
        try container.encode(createColumns, forKey: .createColumns)
        try container.encode(mapping, forKey: .mapping)
        try container.encode(method, forKey: .method)
        try container.encode(truncatesFirst, forKey: .truncatesFirst)
    }
}

/// Renames are kept as a list (`[{ "source": {…}, "name": "orders_copy" }]`) in the sources' order, since an object
/// isn’t a JSON key and the file shouldn’t change when nothing did.
extension RelationalCopyTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case sourceConnectionID, targetConnectionID, sources, targetDatabase, targetSchema, renames, existing, createsTables, copiesRows, copiesIndexes
        case copiesForeignKeys, keepsIdentity, usesBulkLoad, batchSize
    }

    private struct Rename: Codable {
        var source: RelationalObjectRef
        var name: String
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let renames = try container.decodeIfPresent([Rename].self, forKey: .renames) ?? []
        self.init(sourceConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .sourceConnectionID),
                  targetConnectionID: try container.decode(ConnectionProfile.ID.self, forKey: .targetConnectionID),
                  sources: try container.decodeIfPresent([RelationalObjectRef].self, forKey: .sources) ?? [],
                  targetDatabase: try container.decodeIfPresent(String.self, forKey: .targetDatabase) ?? "",
                  targetSchema: try container.decodeIfPresent(String.self, forKey: .targetSchema) ?? "",
                  renames: Dictionary(renames.map { ($0.source, $0.name) }, uniquingKeysWith: { _, last in last }),
                  existing: try container.decodeIfPresent(RelationalExistingTablePolicy.self, forKey: .existing) ?? .append,
                  createsTables: try container.decodeIfPresent(Bool.self, forKey: .createsTables) ?? true,
                  copiesRows: try container.decodeIfPresent(Bool.self, forKey: .copiesRows) ?? true,
                  copiesIndexes: try container.decodeIfPresent(Bool.self, forKey: .copiesIndexes) ?? true,
                  copiesForeignKeys: try container.decodeIfPresent(Bool.self, forKey: .copiesForeignKeys) ?? true,
                  keepsIdentity: try container.decodeIfPresent(Bool.self, forKey: .keepsIdentity) ?? true,
                  usesBulkLoad: try container.decodeIfPresent(Bool.self, forKey: .usesBulkLoad) ?? true,
                  batchSize: try container.decodeIfPresent(Int.self, forKey: .batchSize) ?? 10_000)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceConnectionID, forKey: .sourceConnectionID)
        try container.encode(targetConnectionID, forKey: .targetConnectionID)
        try container.encode(sources, forKey: .sources)
        try container.encode(targetDatabase, forKey: .targetDatabase)
        try container.encode(targetSchema, forKey: .targetSchema)
        let renamed = sources.compactMap { source in renames[source].map { Rename(source: source, name: $0) } }
        try container.encode(renamed, forKey: .renames)
        try container.encode(existing, forKey: .existing)
        try container.encode(createsTables, forKey: .createsTables)
        try container.encode(copiesRows, forKey: .copiesRows)
        try container.encode(copiesIndexes, forKey: .copiesIndexes)
        try container.encode(copiesForeignKeys, forKey: .copiesForeignKeys)
        try container.encode(keepsIdentity, forKey: .keepsIdentity)
        try container.encode(usesBulkLoad, forKey: .usesBulkLoad)
        try container.encode(batchSize, forKey: .batchSize)
    }
}

extension RelationalDumpTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, scope, options, destination, datesFileNames, usesGenerateScripts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                  scope: try container.decode(RelationalDumpScope.self, forKey: .scope),
                  options: try container.decodeIfPresent(RelationalScriptOptions.self, forKey: .options) ?? RelationalScriptOptions(data: .schemaAndData),
                  destination: try container.decode(TaskLocation.self, forKey: .destination),
                  datesFileNames: try container.decodeIfPresent(Bool.self, forKey: .datesFileNames) ?? false)
        usesGenerateScripts = try container.decodeIfPresent(Bool.self, forKey: .usesGenerateScripts) ?? false
    }

    /// A dump task's encoding stays as it was; only a Generate Scripts task adds `usesGenerateScripts`.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(scope, forKey: .scope)
        try container.encode(options, forKey: .options)
        try container.encode(destination, forKey: .destination)
        try container.encode(datesFileNames, forKey: .datesFileNames)
        if usesGenerateScripts { try container.encode(true, forKey: .usesGenerateScripts) }
    }
}
