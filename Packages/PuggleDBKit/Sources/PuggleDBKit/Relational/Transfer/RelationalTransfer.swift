import Foundation

// Moving rows in and out of every SQL database after PostgreSQL: exports, imports, table copies, scripts and dumps,
// written against `RelationalSession` and the kind’s dialect only, so a new kind gets them by having a dialect.

// MARK: Export

/// The rows an export reads.
public enum RelationalExportSource: Hashable, Sendable {
    /// A table’s or view’s rows, filtered and sorted as a table tab shows them (nil: every row).
    case object(RelationalObjectRef, RelationalTableQuery?)
    /// A query’s rows: its first result set.
    case query(sql: String, database: String)
    /// Rows already at hand: a result’s selected rows. `name` names the file and, for INSERT statements without a
    /// table of their own, the table ("orders").
    case rows(columns: [RelationalColumn], rows: [RelationalRow], name: String)
    /// Several tables, each to its own file in a folder.
    case objects([RelationalObjectRef])
}

/// One export: rows streamed from the server into a file, a folder of files (one per table) or text, never all held at
/// once, as CSV, TSV, JSON, JSON Lines or INSERT statements.
public struct RelationalExportJob: Sendable {
    public var source: RelationalExportSource
    public var format: RelationalExportFormat
    /// `.file`, `.folder` (one file per table, `schema.table.csv`, with the database first for tables of one name in
    /// several databases) or `.text` (returned in the report, for the pasteboard).
    public var destination: ExportDestination
    /// Rows handed over at a time while streaming.
    public var batchSize: Int
    /// Added to each file’s name before its extension in a folder: a task’s date and time (" 2026-11-28 03.00").
    var fileNameSuffix = ""

    public init(source: RelationalExportSource, format: RelationalExportFormat, destination: ExportDestination, batchSize: Int = 5000) {
        self.source = source
        self.format = format
        self.destination = destination
        self.batchSize = batchSize
    }

    /// Why it can’t run as set up, in a sentence, or nil.
    public var problem: String? {
        RelationalExportPlanning.problem(self)
    }

    /// Runs the export. Progress counts rows (`documents`) against the expected count when it’s quick to know (a query
    /// isn’t counted, as that would run it twice), with `item` naming the table being written in an export of several.
    /// INSERT statements of a table leave out the columns the server fills in (computed and row version columns), and
    /// keep identity values with the statements the kind needs around them. A stopped export keeps the files it
    /// finished and leaves no partial one; the report’s `documents` are rows. Throws when it can’t go on: `problem`
    /// isn’t nil, a file can’t be written, the server refuses the query, the connection is lost.
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = RelationalExportRunner(job: self, session: session, stop: stop, progress: progress)
        return try await runner.run()
    }
}

// MARK: Import

/// Reads a CSV or JSON file into a table: one that’s there, or a new one made from the file’s columns.
///
/// The file is read as UTF-8 unless it starts with a byte-order mark (UTF-8, UTF-16 little- or big-endian). A new
/// table’s types are guessed from the file’s first rows (`scanLimit`); when a later row doesn’t fit a guessed type, the
/// column is widened (a longer text, a bigger number, text after all) before the row goes in, so a long file never fails
/// on a row the guess didn’t foresee. A kind with no statement for the change gets the table made again with the wider
/// column inside the import’s transaction; when not even that can be written, the import stops rather than let the row
/// go in changed. Rows that can’t go in are reported with their line, and the rest go in.
public struct RelationalImportJob: Sendable {
    /// A column of the table the import makes.
    public typealias Column = RelationalImportTask.Column

    /// How many rows are read to find the columns and guess their types.
    public static let scanLimit = 10_000

    public var file: URL
    public var format: RelationalImportFormat
    public var target: RelationalObjectRef
    /// Creates `target` first, with `createColumns`, or when that’s empty the file’s columns with their guessed types. A
    /// column whose type is the one the import guessed may be widened along the way; a type chosen by hand is kept.
    public var createsTable: Bool
    public var createColumns: [Column]
    /// The file’s columns (by position) to the table’s columns; nil skips one. Empty: by name (exactly, or in any case
    /// when only one column matches), or by position when no name matches. Computed and row version columns are never
    /// written; an identity column is written only when a file column goes into it, and keeps the file’s values.
    public var mapping: [String?]
    /// INSERTs, or the kind’s bulk load when it has one (INSERTs otherwise).
    public var method: RelationalImportMethod
    /// Empties the table first, in the import’s transaction.
    public var truncatesFirst: Bool
    /// The tables emptied with it, its own among them, in the order they can be: in an import of several files, those
    /// whose rows refer to one another (`emptiedTogether`). Empty for its own table alone.
    var emptiesTogether: [RelationalObjectRef] = []
    /// Rows sent at a time: in one INSERT statement (at most 1,000, and about 4 MB), or in one bulk load.
    public var batchSize: Int

    public init(file: URL, format: RelationalImportFormat, target: RelationalObjectRef, createsTable: Bool = false, createColumns: [Column] = [],
                mapping: [String?] = [], method: RelationalImportMethod = .insert, truncatesFirst: Bool = false, batchSize: Int = 1000) {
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

    /// The file’s first rows and its columns, each with the type `dialect` would give it, guessed from the file’s first
    /// `scanLimit` rows: for the import sheet. A JSON file’s columns are its objects’ keys in the order first found.
    /// Throws when the file can’t be read.
    public static func preview(of file: URL, format: RelationalImportFormat, rows: Int = 20, dialect: any RelationalDialect) throws -> RelationalImportPreview {
        try RelationalImportScan.preview(of: file, format: format, rows: rows, kind: RelationalTransferKind(dialect), chunkSize: ChunkSize.standard)
    }

    /// Runs the import in one transaction (the table’s creation too, where the kind’s structure changes are
    /// transactional). Progress counts bytes of the file and rows written. A row that can’t go in (a value the column’s
    /// type can’t hold, a key the table already has) is reported with its line and the server’s message, and the rest
    /// go in. Stop ends it between batches, and what went in is committed. Throws when it can’t go on (the file can’t
    /// be read, the table isn’t there, the mapping doesn’t fit it, the connection is read-only or lost, or the server
    /// ended the transaction), and then nothing is kept (where structure changes aren’t transactional, as in MySQL,
    /// widening a column commits the rows before it, and those stay).
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let run = {
            var runner = RelationalImportRunner(job: self, session: session, stop: stop, progress: progress, chunkSize: ChunkSize.standard)
            return try await runner.run()
        }
        guard let kind = session.dialect as? any RelationalKindImporting else { return try await run() }
        return try await kind.importing(self, session: session, run: run)
    }
}

/// The start of an import’s file, for the import sheet: its columns with their guessed types, and its first rows.
public struct RelationalImportPreview: Hashable, Sendable {
    /// A column of the file.
    public struct Column: Hashable, Sendable {
        public var name: String
        /// The type a new table’s column gets, in the kind’s words: "int", "nvarchar(255)".
        public var guessedType: String
        /// How the guessed type’s values behave.
        public var category: RelationalValueCategory

        public init(name: String, guessedType: String, category: RelationalValueCategory) {
            self.name = name
            self.guessedType = guessedType
            self.category = category
        }
    }

    public var columns: [Column]
    /// The first rows, a value for each column (nil for NULL or a missing value).
    public var rows: [RelationalRow]
    /// The CSV delimiter the file uses (the one given, or the one found); empty for JSON.
    public var delimiter: String

    public init(columns: [Column], rows: [RelationalRow], delimiter: String = "") {
        self.columns = columns
        self.rows = rows
        self.delimiter = delimiter
    }
}

// MARK: Copying tables

/// Copies tables (definition and rows) into a schema, on the same server or another of the same kind (SQL Server and
/// Azure SQL Database are one kind): drag and drop between connections, Paste Tables, Duplicate Table. A view’s copy
/// is a table of its columns and rows.
public struct RelationalTableCopy: Sendable {
    public var sources: [RelationalObjectRef]
    public var targetDatabase: String
    /// Empty for kinds without schemas.
    public var targetSchema: String
    /// A target name other than the source’s, by source ("orders" pasted as "orders_copy").
    public var renames: [RelationalObjectRef: String]
    public var existing: RelationalExistingTablePolicy
    /// Creates missing tables from the sources’ definitions: columns with their types, defaults, identity, computed
    /// expressions and collations, then (after the rows) primary keys, unique and check constraints. Constraints of a
    /// copy under another name are named for it.
    public var createsTables: Bool
    public var copiesRows: Bool
    /// A created table’s indexes, besides those its keys make.
    public var copiesIndexes: Bool
    /// Foreign keys among the copied tables, added after every table’s rows (others are left out).
    public var copiesForeignKeys: Bool
    /// Identity columns keep the source’s values (so foreign keys still line up); otherwise the target numbers its rows
    /// itself.
    public var keepsIdentity: Bool
    /// Rows go in with the kind’s bulk load when it has one, INSERT statements otherwise.
    public var usesBulkLoad: Bool
    /// Rows read and written at a time (INSERT statements hold at most 1,000).
    public var batchSize: Int

    public init(sources: [RelationalObjectRef], targetDatabase: String, targetSchema: String, renames: [RelationalObjectRef: String] = [:],
                existing: RelationalExistingTablePolicy = .append, createsTables: Bool = true, copiesRows: Bool = true, copiesIndexes: Bool = true,
                copiesForeignKeys: Bool = true, keepsIdentity: Bool = true, usesBulkLoad: Bool = true, batchSize: Int = 10_000) {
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

    /// Copies, a table at a time (tables that others refer to first), each in a transaction of its own on the target:
    /// made, emptied or replaced as `existing` says, its rows streamed from the source, then its keys and indexes. The
    /// report’s parts hold each table’s rows; a table that fails is an issue, nothing of it is kept, and the rest go on.
    /// Stop ends a table’s rows after a whole batch, and keeps them. Throws before anything is copied when the target is
    /// read-only or of another kind, a table would be copied onto itself, or two tables would get one name.
    public func run(from source: any RelationalSession, to target: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        var runner = RelationalCopyRunner(copy: self, source: source, target: target, stop: stop, progress: progress)
        return try await runner.run()
    }
}

// MARK: Scripts

/// A SQL script: text in memory, or a file (read a batch at a time as it runs, so a dump of any size works).
public enum RelationalScript: Hashable, Sendable {
    case text(String)
    case file(URL)
}

/// Runs a SQL script on one connection, a batch at a time (T-SQL’s `GO` batches, `GO 5` five times): a script task, a
/// restore of a dump, Run All on a console’s file.
public struct RelationalScriptRunner: Sendable {
    public struct Options: Hashable, Sendable {
        /// Stops at the first batch that fails (otherwise reports it and goes on).
        public var stopsOnError: Bool
        /// Runs everything in one transaction, rolled back when a batch fails and `stopsOnError` is set.
        public var singleTransaction: Bool

        public init(stopsOnError: Bool = true, singleTransaction: Bool = false) {
            self.stopsOnError = stopsOnError
            self.singleTransaction = singleTransaction
        }
    }

    /// What one run of a batch did.
    public struct BatchResult: Hashable, Sendable {
        /// The script’s line the batch starts on, from 1.
        public var line: Int
        /// Which run of a repeated batch (`GO 5`) this is, from 1.
        public var repetition: Int
        /// What the server said the batch’s statements did, in order: "(3 rows affected)", "(12 rows)".
        public var summaries: [String]
        /// Every message it sent, PRINT output and errors included, in order.
        public var messages: [RelationalMessage]
        /// The first error, as a sentence; nil when it didn’t fail.
        public var error: String?
        /// The script’s line the first error is about.
        public var errorLine: Int?
        /// In a script run in one transaction, the server ended the transaction with this failure: nothing before it
        /// was kept, and the script stopped.
        public var endedTransaction: Bool

        public init(line: Int, repetition: Int = 1, summaries: [String] = [], messages: [RelationalMessage] = [], error: String? = nil, errorLine: Int? = nil,
                    endedTransaction: Bool = false) {
            self.line = line
            self.repetition = repetition
            self.summaries = summaries
            self.messages = messages
            self.error = error
            self.errorLine = errorLine
            self.endedTransaction = endedTransaction
        }

        /// What it did in a few words: its summaries, or "done".
        public var summary: String {
            summaries.isEmpty ? "done" : summaries.joined(separator: ", ")
        }
    }

    public var script: RelationalScript
    /// The database the script starts in (a batch can switch with `USE`); empty for the session’s default.
    public var database: String
    public var options: Options

    public init(script: RelationalScript, database: String, options: Options = Options()) {
        self.script = script
        self.database = database
        self.options = options
    }

    /// Runs the script on a connection of its own, closed at the end. The report counts batch runs as `documents`, failed
    /// ones (with the script’s line of the server’s message) as issues; `batch` is told about each as it finishes. A
    /// batch a read-only connection refuses fails with the dialect’s sentence and isn’t sent. In one transaction that
    /// goes on after failures, a failure the server ends the transaction for stops the script, as nothing before it can
    /// be kept. Stop ends it before its next batch, and what ran is kept. Throws when the script can’t be read or split
    /// (a `GO` count that isn’t a number), or the connection is lost. In one transaction, a script holding statements
    /// the kind can't keep in one (Redshift's TRUNCATE and VACUUM) is refused with the kind's sentence before a
    /// connection opens (`refusal(for:stop:)`).
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    batch: @escaping @Sendable (BatchResult) -> Void = { _ in },
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let database = database.isEmpty ? session.defaultDatabase : database
        if let refusal = try singleTransactionRefusal(dialect: session.dialect, stop: stop) { throw TransferError(refusal) }
        return try await RelationalConnections.with(session, database: database) { connection in
            try await running(on: connection, dialect: session.dialect, isReadOnly: session.isReadOnly, stop: stop, batch: batch, progress: progress)
        }
    }

    /// Runs the script on a connection the caller keeps (a console’s, whose transaction and SET options it shares), as
    /// `run(session:)` does.
    public func run(on connection: any RelationalConnection, dialect: any RelationalDialect, isReadOnly: Bool = false,
                    stop: TransferStopSignal = TransferStopSignal(), batch: @escaping @Sendable (BatchResult) -> Void = { _ in },
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        if let refusal = try singleTransactionRefusal(dialect: dialect, stop: stop) { throw TransferError(refusal) }
        return try await running(on: connection, dialect: dialect, isReadOnly: isReadOnly, stop: stop, batch: batch, progress: progress)
    }

    /// The sentence `run(session:)` refuses the script with before anything is sent, for a caller with work to do first
    /// that a refused script mustn't leave behind (Run SQL File… making the database it runs in): in one transaction, a
    /// script holding statements the kind can't keep in one, in the kind's words. Nil when it runs, and when `stop` is
    /// stopped while the script is read.
    public func refusal(for dialect: any RelationalDialect, stop: TransferStopSignal = TransferStopSignal()) throws -> String? {
        try singleTransactionRefusal(dialect: dialect, stop: stop)
    }

    private func running(on connection: any RelationalConnection, dialect: any RelationalDialect, isReadOnly: Bool, stop: TransferStopSignal,
                         batch: @escaping @Sendable (BatchResult) -> Void, progress: @escaping @Sendable (TransferProgress) -> Void) async throws
        -> TransferReport {
        var running = RelationalScriptRunning(options: options, connection: connection, dialect: dialect, isReadOnly: isReadOnly, stop: stop, batch: batch,
                                              progress: progress)
        return try await running.run(script, chunkSize: ChunkSize.standard)
    }
}

// MARK: Dumps

/// Writes a database, schemas or tables as one SQL script that makes them again, with their rows when the options say
/// so: the kind’s Generate Scripts (`RelationalScripting.scriptObjects`), in dependency order. PuggleDB’s script runner
/// restores it on any server of the kind (SQL Server, Azure SQL Database or Managed Instance).
public struct RelationalDumpJob: Sendable {
    public var scope: RelationalDumpScope
    public var options: RelationalScriptOptions
    public var file: URL
    /// The script is Generate Scripts’ even where the kind has a dump of its own (MySQL’s): the objects its sheet lists
    /// for the scope, through `RelationalScripting.scriptObjects`, as a Generate Scripts task writes them.
    public var usesGenerateScripts = false

    public init(scope: RelationalDumpScope, options: RelationalScriptOptions = RelationalScriptOptions(data: .schemaAndData), file: URL) {
        self.scope = scope
        self.options = options
        self.file = file
    }

    /// Writes the script (to a temporary file moved into place at the end; a stopped or failed dump leaves none). A
    /// database’s or schema’s dump holds every schema, table, view, sequence, synonym and routine the catalog lists in
    /// it, the system’s left out. Progress counts objects scripted (`documents`) and names the current one (`item`);
    /// the report’s `documents` are objects. Throws when the kind can’t script, the scope holds nothing, or the server
    /// or the file fails.
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        try await RelationalDumpRunner(job: self, session: session, stop: stop, progress: progress).run()
    }
}
