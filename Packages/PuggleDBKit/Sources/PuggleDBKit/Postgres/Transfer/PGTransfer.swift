import Foundation

// MARK: Export

/// The rows an export reads.
public enum PGExportSource: Hashable, Sendable {
    /// A table's or view's rows, filtered and sorted as a table tab shows them (nil: every row).
    case relation(PGRelationRef, PGTableQuery?)
    /// A query's rows.
    case query(sql: String, database: String)
    /// Rows already at hand: a result's selected rows. `name` names the file ("orders").
    case rows(columns: [PGColumn], rows: [PGRow], name: String)
    /// Several tables, each to its own file in a folder.
    case relations([PGRelationRef])
}

public enum PGExportFormat: Hashable, Sendable {
    /// CSV (or TSV with a tab delimiter): the columns in `fields` order, empty for all.
    case csv(CSVExportOptions)
    /// JSON: an array of objects (indented when `pretty`), or one object per line (always compact); numbers, booleans
    /// and json and jsonb values as JSON, NULL as null, anything else (NaN and Infinity too) as a string of its text.
    case json(lines: Bool, pretty: Bool)
    /// INSERT statements into `table` (the source's own name when nil; a query has none, so it needs one),
    /// `rowsPerStatement` rows each, with names quoted as they must be and values as typed literals.
    case sqlInserts(table: PGRelationRef?, rowsPerStatement: Int)

    public var fileExtension: String {
        switch self {
        case .csv(let options): options.delimiter == "\t" ? "tsv" : "csv"
        case .json(let lines, _): lines ? "jsonl" : "json"
        case .sqlInserts: "sql"
        }
    }
}

/// One export: rows streamed from the server (a cursor, or `COPY … TO STDOUT` for CSV of a table or view when COPY
/// can write its options: a one-character delimiter and Unix line endings) into a file, a folder of files or text,
/// never all held at once.
public struct PGExportJob: Sendable {
    public var source: PGExportSource
    public var format: PGExportFormat
    /// `.file`, `.folder` (one file per relation, `schema.table.csv`, with the database first for relations of one
    /// name in several databases) or `.text` (returned in the report).
    public var destination: ExportDestination
    public var batchSize: Int

    public init(source: PGExportSource, format: PGExportFormat, destination: ExportDestination, batchSize: Int = 5000) {
        self.source = source
        self.format = format
        self.destination = destination
        self.batchSize = batchSize
    }

    /// Why it can't run as set up, or nil.
    public var problem: String? {
        PGExportPlanning.problem(self)
    }

    /// Runs the export. Progress counts rows (`documents`) against the expected count when known (a query isn't
    /// counted, as that would run it twice). A stopped export keeps finished files and leaves no partial one; the
    /// report's `documents` are rows. Throws when it can't go on: `problem` isn't nil, a file can't be written, the
    /// server refuses the query, the connection is lost.
    public func run(session: any PostgresSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, services: .standard)
    }
}

// MARK: Import

public enum PGImportFormat: Hashable, Sendable, Codable {
    /// CSV or TSV: `delimiter` (found from the first lines when empty), a header row or not, the text that means
    /// NULL. As in PostgreSQL's own CSV, a quoted cell is never NULL, so `""` is the empty string.
    case csv(delimiter: String, hasHeader: Bool, nullText: String)
    /// A JSON array of objects, or one object per line.
    case json
}

/// How an import's rows go in.
public enum PGImportMethod: String, Hashable, Sendable, Codable, CaseIterable {
    /// `COPY … FROM STDIN`: fastest, and all or nothing (one bad row and nothing is written).
    case copy
    /// INSERTs in batches: slower, a bad row is reported and skipped, the rest go in.
    case insert
}

/// Reads a file into a table: an existing one, or a new one made from the file's columns.
public struct PGImportJob: Sendable {
    public var file: URL
    public var format: PGImportFormat
    public var target: PGRelationRef
    /// Whether to create `target` first, with these column names and types (`createColumns`, or when empty the
    /// file's columns with their guessed types), in the import's transaction; otherwise it exists.
    public var createsTable: Bool
    public var createColumns: [(name: String, type: String)]
    /// The file's columns (by position) to the table's columns; nil skips one. Empty: by name (exactly, or in any
    /// case when only one column matches), or by position when no name matches. Generated columns are never written.
    public var mapping: [String?]
    public var method: PGImportMethod
    /// Empties the table first (TRUNCATE), in the same transaction.
    public var truncatesFirst: Bool
    public var batchSize: Int

    public init(file: URL, format: PGImportFormat, target: PGRelationRef, createsTable: Bool = false, createColumns: [(name: String, type: String)] = [],
                mapping: [String?] = [], method: PGImportMethod = .copy, truncatesFirst: Bool = false, batchSize: Int = 1000) {
        self.file = file
        self.format = format
        self.target = target
        self.createsTable = createsTable
        self.createColumns = createColumns
        self.mapping = mapping
        self.method = method
        self.truncatesFirst = truncatesFirst
        self.batchSize = batchSize
    }

    /// The file's first rows and its columns' names, with a type guessed from the values of its first thousand rows
    /// (integer, bigint, numeric, boolean, date, timestamp with time zone, uuid, jsonb, text), for the import sheet. A
    /// JSON file's columns are its objects' keys in the order first found.
    public static func preview(of file: URL, format: PGImportFormat, rows: Int = 20) throws -> (columns: [(name: String, guessedType: String)], rows: [PGRow]) {
        try preview(of: file, format: format, rows: rows, chunkSize: ChunkSize.standard)
    }

    /// Runs the import. Progress counts bytes of the file and rows written; issues name the row (line) and the
    /// server's message. A copy that fails at a row writes nothing: the report counts that row as failed, with its
    /// issue. Stop ends it between batches (a copy, with the rows sent so far), and what went in is committed. Throws
    /// when it can't go on: the file can't be read, the table isn't there, the mapping doesn't fit it, the
    /// connection is read-only or lost.
    public func run(session: any PostgresSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, services: .standard)
    }
}

// MARK: Copying tables

/// What a copy does when a target table is already there.
public enum PGExistingTablePolicy: String, Hashable, Sendable, Codable, CaseIterable {
    /// Adds the rows (a row that breaks a unique key fails the copy of that table).
    case append
    /// Empties it first (TRUNCATE), then copies.
    case truncate
    /// Drops it, then creates it from the source's definition.
    case replace
}

/// Copies tables (definition and rows) into a schema, on the same server or another: drag and drop between
/// connections, Paste Tables, Duplicate Table. A view's or materialized view's copy is a table of its columns and rows,
/// and a partitioned table's a plain table.
public struct PGTableCopy: Sendable {
    public var sources: [PGRelationRef]
    public var targetDatabase: String
    public var targetSchema: String
    /// A target name other than the source's, by source ("orders" pasted as "orders_copy").
    public var renames: [PGRelationRef: String]
    public var existing: PGExistingTablePolicy
    /// Creates missing tables from the sources' definitions (columns, defaults, constraints, indexes, comments): a
    /// column whose default takes a sequence (`serial`) gets a sequence of its own, set past the copied rows, and
    /// constraints and indexes of a copy under another name are named for it.
    public var createsTables: Bool
    public var copiesRows: Bool
    /// Foreign keys among the copied tables, added after their rows (others are left out).
    public var copiesForeignKeys: Bool

    public init(sources: [PGRelationRef], targetDatabase: String, targetSchema: String, renames: [PGRelationRef: String] = [:],
                existing: PGExistingTablePolicy = .append, createsTables: Bool = true, copiesRows: Bool = true, copiesForeignKeys: Bool = true) {
        self.sources = sources
        self.targetDatabase = targetDatabase
        self.targetSchema = targetSchema
        self.renames = renames
        self.existing = existing
        self.createsTables = createsTables
        self.copiesRows = copiesRows
        self.copiesForeignKeys = copiesForeignKeys
    }

    /// Copies, a table at a time (tables that others refer to first), rows streamed with `COPY` out of the source and
    /// into the target, each table in a transaction of its own. The report's parts hold each table's rows; a table that
    /// fails is an issue and the rest go on. Stop ends a table's rows after a whole row, and keeps them. Throws before
    /// anything is copied when a table would be copied onto itself or two would get one name.
    public func run(from source: any PostgresSession, to target: any PostgresSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(from: source, to: target, stop: stop, progress: progress, services: .standard)
    }
}

// MARK: Dumps and scripts

/// Writes a database, schemas or tables as one SQL script that recreates them: PostgreSQL's own command-line client
/// can run it, and so can PuggleDB's script runner.
public struct PGDumpJob: Sendable {
    public enum Scope: Hashable, Sendable {
        case database(String)
        case schemas(database: String, [String])
        case relations([PGRelationRef])
    }

    public var scope: Scope
    public var includesDefinitions: Bool
    public var includesRows: Bool
    /// Rows as `COPY … FROM stdin` blocks (fast), or INSERT statements (any client can run them).
    public var rowsAsInserts: Bool
    /// DROP … IF EXISTS … CASCADE before each CREATE, so the script restores over an earlier restore of it (what
    /// depends on a dropped object outside the dump goes too).
    public var includesDrops: Bool
    /// OWNER TO, and REVOKE and GRANT for privileges changed from the defaults, at the end.
    public var includesOwnersAndPrivileges: Bool
    public var file: URL

    public init(scope: Scope, includesDefinitions: Bool = true, includesRows: Bool = true, rowsAsInserts: Bool = false, includesDrops: Bool = false,
                includesOwnersAndPrivileges: Bool = false, file: URL) {
        self.scope = scope
        self.includesDefinitions = includesDefinitions
        self.includesRows = includesRows
        self.rowsAsInserts = rowsAsInserts
        self.includesDrops = includesDrops
        self.includesOwnersAndPrivileges = includesOwnersAndPrivileges
        self.file = file
    }

    /// Writes the script (to a temporary file moved into place at the end; a stopped dump leaves none). Objects come in
    /// dependency order: schemas, types, sequences, tables, rows, then constraints, indexes, views and functions (a
    /// function before the views that call it), defaults, checks and indexes that call those functions, triggers.
    /// Every table's rows are read in one snapshot. A dump of chosen tables brings their sequences and partitions, and
    /// leaves out foreign keys to tables it doesn't hold, each an issue. The report's `documents` are rows.
    public func run(session: any PostgresSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(session: session, stop: stop, progress: progress, services: .standard)
    }
}

/// Runs a SQL script on one connection, a statement at a time: a restore, a script task, Run All in a console file.
public struct PGScriptRunner: Sendable {
    public struct Options: Hashable, Sendable {
        /// Stops at the first statement that fails (otherwise reports it and goes on).
        public var stopsOnError: Bool
        /// Runs everything in one transaction, rolled back when a statement fails and `stopsOnError` is set.
        public var singleTransaction: Bool

        public init(stopsOnError: Bool = true, singleTransaction: Bool = false) {
            self.stopsOnError = stopsOnError
            self.singleTransaction = singleTransaction
        }
    }

    /// One statement's outcome.
    public struct StatementResult: Hashable, Sendable {
        /// 1-based line where it starts in the script.
        public var line: Int
        public var commandTag: String
        public var error: String?
        /// A backslash command for PostgreSQL's own command-line client (`\connect`, `\set`), which isn't run: its
        /// `commandTag` is empty.
        public var isSkipped = false

        public init(line: Int, commandTag: String, error: String? = nil) {
            self.line = line
            self.commandTag = commandTag
            self.error = error
        }
    }

    public var options: Options

    public init(options: Options = Options()) {
        self.options = options
    }

    /// Runs `script` (text, or a file read a statement at a time), with `COPY … FROM stdin` data blocks sent as
    /// copies. Client-side backslash commands (`\connect`, `\set`) are reported as skipped. `statement` is told about
    /// each one as it finishes. The report counts statements as `documents`, failed ones with their line and the
    /// server's message as issues. In one transaction that goes on after failures, each statement is behind a
    /// savepoint. Stop ends it before its next statement, and what ran is kept.
    public func run(_ script: PGScript, on connection: any PostgresConnection, stop: TransferStopSignal = TransferStopSignal(),
                    statement: @escaping @Sendable (StatementResult) -> Void = { _ in },
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await run(script, on: connection, stop: stop, statement: statement, progress: progress, chunkSize: ChunkSize.standard)
    }
}

/// A SQL script: text in memory, or a file (read as it runs, so a dump of any size works).
public enum PGScript: Hashable, Sendable {
    case text(String)
    case file(URL)
}
