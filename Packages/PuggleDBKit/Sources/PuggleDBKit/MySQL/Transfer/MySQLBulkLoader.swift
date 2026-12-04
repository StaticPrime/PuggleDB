import Foundation

/// MySQL’s bulk load for the shared transfers (imports and table copies), the same on Amazon Aurora MySQL and MySQL:
/// `LOAD DATA LOCAL INFILE` streamed from PuggleDB’s own rows when the server allows local files (`@@local_infile`) and
/// the profile does, multi-row INSERT statements sized under the server’s `max_allowed_packet` otherwise. Every MySQL
/// session has it through its dialect.
///
/// A load is all or nothing, like a single INSERT (in a table whose storage engine has transactions): it runs inside a
/// savepoint (or a transaction of its own when none is open), and a row the server would refuse undoes it and fails it
/// with the server’s words. That matters for `LOAD DATA LOCAL`, where MySQL turns errors into warnings and carries on (a
/// duplicate key skips the row, a bad number loads as 0): any warning fails the load, so a load never changes a value or
/// drops a row without saying so. Notes (a decimal rounded to its column’s scale) don’t.
public struct MySQLBulkLoader: RelationalBulkLoading, Sendable {
    /// How rows go in.
    public enum Method: String, Hashable, Sendable, Codable, CaseIterable {
        /// `LOAD DATA LOCAL INFILE` when the server and the profile allow local files, INSERT statements otherwise.
        case automatic
        /// Only `LOAD DATA LOCAL INFILE`: a server or profile that doesn’t allow local files fails the load with a
        /// sentence.
        case loadData
        /// Multi-row INSERT statements.
        case inserts
    }

    /// How a load runs.
    public struct Options: Hashable, Sendable {
        public var method: Method
        /// The most rows in one INSERT statement, when rows go in as INSERTs.
        public var rowsPerInsert: Int
        /// The most bytes in one INSERT statement; nil keeps each under the server’s `max_allowed_packet` (and at most
        /// 16 MB). A row too big for the server’s limit fails the load with a sentence.
        public var maxStatementBytes: Int?

        public init(method: Method = .automatic, rowsPerInsert: Int = 1000, maxStatementBytes: Int? = nil) {
            self.method = method
            self.rowsPerInsert = rowsPerInsert
            self.maxStatementBytes = maxStatementBytes
        }
    }

    /// Why rows go in as INSERT statements rather than with `LOAD DATA LOCAL INFILE`.
    public enum InsertsReason: Hashable, Sendable {
        /// They were asked for.
        case chosen
        /// The server’s `local_infile` is OFF.
        case localFilesOff
        /// The connection doesn’t let PuggleDB send local files (`MySQLProfile.allowsLocalFiles`).
        case localFilesNotAllowed
        /// `LOAD DATA LOCAL INFILE` was refused though the server’s `local_infile` is ON and the connection sends local
        /// files (a proxy between them, say).
        case localFilesRefused
        /// A column a bulk load can’t write, in a sentence (`refusal(for:)`).
        case column(String)
        /// The table’s storage engine has no transactions (MyISAM), so a batch that fails couldn’t be undone: each row
        /// is a statement of its own.
        case engine(String)
    }

    /// What a load did.
    public struct Result: Hashable, Sendable {
        /// Rows that went in.
        public var rows: Int
        /// How they went in: `.loadData` or `.inserts`.
        public var method: Method
        /// The notes the server left about them; warnings fail a load instead.
        public var notes: [RelationalMessage]
        /// Why they went in as INSERT statements; nil when they didn’t.
        public var reason: InsertsReason?

        public init(rows: Int, method: Method, notes: [RelationalMessage] = [], reason: InsertsReason? = nil) {
            self.rows = rows
            self.method = method
            self.notes = notes
            self.reason = reason
        }
    }

    /// How one import’s rows went in, once it ended.
    public struct ImportedRows: Hashable, Sendable {
        /// Rows that went in with `LOAD DATA LOCAL INFILE`.
        public var loaded: Int
        /// Rows that went in as INSERT statements.
        public var inserted: Int
        /// Why those went in as INSERT statements, each reason once.
        public var reasons: [InsertsReason]
        /// The server’s notes about the rows its loads kept.
        public var notes: [RelationalMessage]
        /// The server is Amazon Aurora or Amazon RDS for MySQL, whose `local_infile` is set in a parameter group.
        public var isManagedByAWS: Bool
        /// How many times the import started over, its transaction ended by the server to break a deadlock.
        public var restarts: Int

        public init(loaded: Int, inserted: Int, reasons: [InsertsReason] = [], notes: [RelationalMessage] = [], isManagedByAWS: Bool = false, restarts: Int = 0) {
            self.loaded = loaded
            self.inserted = inserted
            self.reasons = reasons
            self.notes = notes
            self.isManagedByAWS = isManagedByAWS
            self.restarts = restarts
        }
    }

    public var options: Options
    /// Writes the INSERT statements.
    let dialect: any RelationalDialect
    /// What the loads need to know about the server, when whoever made the loader has read it on the connection it loads
    /// on (an import, whose batches then don’t ask again); nil to read it for each load.
    var facts: MySQLLoadFacts?
    /// Why rows go in as INSERT statements when `options` ask for them.
    var insertsReason = InsertsReason.chosen
    /// The connection’s session refuses a value it would otherwise change (an import’s, in strict mode), so the errors of
    /// INSERT statements say all that’s wrong: a warning of theirs is only noted, and a load of one statement, which
    /// undoes itself when it fails, needs no savepoint.
    var insertsAreStrict = false

    /// A loader that writes its INSERT statements as `dialect` does (pass the session’s, which knows the server’s
    /// `sql_mode`).
    public init(dialect: MySQLDialect = MySQLDialect(server: nil), options: Options = Options()) {
        self.init(anyDialect: dialect, options: options)
    }

    init(anyDialect: any RelationalDialect, options: Options = Options()) {
        dialect = anyDialect
        self.options = options
    }

    /// The server the dialect writes for, when it’s MySQL’s: its sentences follow it (Amazon Aurora’s or MySQL’s ways).
    private var server: MySQLServerInfo? { (dialect as? MySQLDialect)?.server }

    /// The most notes a result keeps, and the most warnings a failure names.
    static let maxMessages = 20
    /// The savepoint a load runs in, inside a transaction that’s open.
    static let savepoint = "puggledb_load"

    /// Hears what each load that succeeds while it’s set did (`MySQLBulkLoader.$recorder.withValue(…)` around an import
    /// or a copy, and every load inside it, in any of its child tasks), and how each import that ended sent its rows, so
    /// whoever started them can say how the rows went in: through `LOAD DATA LOCAL INFILE` or as INSERT statements and
    /// why, and what the server noted (`MySQLLoadNotes`).
    @TaskLocal public static var recorder: Recorder?

    /// What the loads and imports did while it was set (`MySQLBulkLoader.recorder`).
    public final class Recorder: Sendable {
        private let kept = LockedValue<[Result]>([])
        private let ended = LockedValue<[ImportedRows]>([])
        private let planned = LockedValue<InsertsReason?>(nil)
        private let deadlocked = LockedValue(false)

        public init() {}

        /// Each load’s result, in the order they ended.
        public var results: [Result] { kept.value }

        /// How each import that ended (one for each file of an import of several) sent its rows, in the order they ended.
        public var imports: [ImportedRows] { ended.value }

        /// Why the import being run sends INSERT statements of its own rather than loads; nil while it doesn’t.
        var plannedReason: InsertsReason? { planned.value }

        func record(_ result: Result) {
            kept.withLock { $0.append(result) }
        }

        func record(_ rows: ImportedRows) {
            ended.withLock { $0.append(rows) }
        }

        func plan(_ reason: InsertsReason) {
            planned.set(reason)
        }

        /// Whether the server ended a load’s transaction to break a deadlock.
        var sawDeadlock: Bool { deadlocked.value }

        func noteDeadlock() {
            deadlocked.set(true)
        }
    }

    /// Loads rows (canonical text in `columns`’ order) into a table on a MySQL connection, and returns how many went in.
    /// Throws, before anything is sent, for a connection that isn’t MySQL’s or columns it can’t load (`refusal(for:)`);
    /// then `MySQLBulkLoadError` (or the server’s error) for rows the server refuses, and nothing of the load is kept.
    public func load(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                     on connection: any RelationalConnection) async throws -> Int {
        try await run(rows, into: table, columns: columns, on: connection).rows
    }

    /// Loads rows as `load` does, and says how they went in and what the server noted.
    public func run(_ rows: AsyncThrowingStream<[RelationalRow], any Error>, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                    on connection: any RelationalConnection) async throws -> Result {
        guard let connection = connection as? any MySQLConnection else {
            throw TransferError("A MySQL bulk load needs an Amazon Aurora MySQL or MySQL connection.")
        }
        if let refusal = options.method == .inserts ? Self.generatedRefusal(for: columns) : Self.refusal(for: columns) { throw TransferError(refusal) }
        guard !columns.isEmpty else { throw TransferError("A bulk load needs at least one column to write.") }
        let facts: MySQLLoadFacts
        if let known = self.facts { facts = known } else { facts = try await MySQLLoadFacts.read(on: connection) }
        if options.method == .loadData, !facts.localInfile {
            throw TransferError(MySQLLoadFacts.localFilesOffSentence(server: server))
        }
        let source = MySQLRowSource(rows)
        var scope = MySQLLoadScope(connection: connection)
        try await scope.prepare(keepingZeroIdentity: columns.contains(where: \.isIdentity) && !MySQLTransferSQL.sqlMode(facts.sqlMode, has: "NO_AUTO_VALUE_ON_ZERO"))
        var reason = options.method == .inserts ? insertsReason : .localFilesOff
        do {
            var outcome: MySQLLoadOutcome?
            if options.method != .inserts, facts.localInfile {
                try await scope.open()
                outcome = try await loadData(source, into: table, columns: columns, on: connection)
                if outcome == nil, options.method == .loadData { throw TransferError(MySQLLoadFacts.localFilesRefusedSentence) }
                reason = .localFilesNotAllowed
            }
            let finished: MySQLLoadOutcome
            if let outcome {
                finished = outcome
            } else {
                finished = try await insert(source, into: table, columns: columns, maxPacket: facts.maxAllowedPacket, on: connection, opening: { try await scope.open() })
            }
            let warningsAreNotes = insertsAreStrict && finished.method == .inserts
            let problems = warningsAreNotes ? [] : finished.messages.filter { $0.severity == .warning || $0.severity == .error }
            if !problems.isEmpty || finished.unexplained > 0 {
                throw MySQLBulkLoadError(messages: Array(problems.prefix(Self.maxMessages)), rowsSent: source.rowsRead, rowsSkipped: finished.unexplained)
            }
            try await scope.commit()
            let result = Result(rows: finished.rows, method: finished.method,
                                notes: Array(finished.messages.filter { warningsAreNotes || $0.severity == .notice || $0.severity == .info }.prefix(Self.maxMessages)),
                                reason: finished.method == .inserts ? reason : nil)
            Self.recorder?.record(result)
            return result
        } catch {
            if RelationalTransferErrors.serverMessage(error)?.number == MySQLTransferSQL.deadlock { Self.recorder?.noteDeadlock() }
            await scope.rollBack()
            throw error
        }
    }

    /// Why rows of these columns can’t be bulk-loaded, in a sentence; nil when they can. Generated columns take no
    /// values; spatial values are written with INSERT statements instead, which the transfers then do.
    public static func refusal(for columns: [RelationalColumnInfo]) -> String? {
        if let refusal = generatedRefusal(for: columns) { return refusal }
        if let column = columns.first(where: { $0.type.category == .spatial }) {
            return "\(TransferText.quoted(column.name)) holds spatial values, which PuggleDB writes with INSERT statements rather than a bulk load."
        }
        return nil
    }

    /// Why rows of these columns can’t be written at all: one is generated, and takes no values.
    static func generatedRefusal(for columns: [RelationalColumnInfo]) -> String? {
        columns.first { !$0.acceptsTransferValues }.map { "\(TransferText.quoted($0.name)) is \($0.unwritableKind), which a bulk load can’t write." }
    }

    // MARK: LOAD DATA

    /// The rows through `LOAD DATA LOCAL INFILE`; nil when the server or the client refused local files before any row
    /// was read, so the rows can still go in as INSERTs.
    private func loadData(_ source: MySQLRowSource, into table: RelationalObjectRef, columns: [RelationalColumnInfo],
                          on connection: any MySQLConnection) async throws -> MySQLLoadOutcome? {
        let plan = MySQLLoadDataPlan(table: table, columns: columns, isMariaDB: isMariaDBServer((dialect as? MySQLDialect)?.server))
        let asked = LockedValue(false)
        let name = plan.fileName
        await connection.setLocalFileProvider { requested in
            guard requested == name else {
                throw TransferError("The server asked for the file “\(requested)”, but PuggleDB sends only the rows it’s loading.")
            }
            asked.set(true)
            return source.fileData(plan)
        }
        let ran: (affected: Int, messages: [RelationalMessage])
        do {
            ran = try await MySQLLoadStatements.run(plan.statement, on: connection)
        } catch {
            await connection.setLocalFileProvider(nil)
            if !source.isStarted, MySQLLoadFacts.isLocalFileRefusal(error) { return nil }
            throw error
        }
        await connection.setLocalFileProvider(nil)
        // A client that refused the file without an error sent none: the rows are still to go in.
        guard asked.value || source.isStarted else { return nil }
        let explained = ran.messages.contains { $0.severity == .warning || $0.severity == .error }
        let unexplained = explained ? 0 : max(source.rowsRead - ran.affected, 0)
        return MySQLLoadOutcome(rows: ran.affected, method: .loadData, messages: MySQLLoadStatements.withoutRowNumbers(ran.messages), unexplained: unexplained)
    }

    // MARK: INSERT statements

    /// The rows as multi-row INSERT statements, each under the server’s packet limit. `opening` opens what a failed load
    /// is undone to, before the first statement, or before the first of several when one alone undoes itself.
    private func insert(_ source: MySQLRowSource, into table: RelationalObjectRef, columns: [RelationalColumnInfo], maxPacket: Int,
                        on connection: any MySQLConnection, opening: () async throws -> Void) async throws -> MySQLLoadOutcome {
        var isOpen = false
        func open() async throws {
            guard !isOpen else { return }
            isOpen = true
            try await opening()
        }
        // Without a transaction to hold it (or strictness to rely on), even one statement is opened for.
        let inTransaction = await connection.transactionStatus == .inTransaction
        if !insertsAreStrict || !inTransaction { try await open() }
        let resultColumns = columns.map { RelationalColumn(name: $0.name, type: $0.type) }
        let perStatement = max(options.rowsPerInsert, 1)
        let limit = max(maxPacket - 1024, 1024)
        let budget = min(options.maxStatementBytes ?? min(limit, 16 << 20), limit)
        var outcome = MySQLLoadOutcome(rows: 0, method: .inserts, messages: [], unexplained: 0)
        var pending: [RelationalRow] = []
        var pendingBytes = 0
        func send(_ rows: [RelationalRow]) async throws {
            guard !rows.isEmpty else { return }
            let statements = dialect.insertStatements(into: table, columns: resultColumns, rows: rows, rowsPerStatement: rows.count)
            if statements.contains(where: { $0.utf8.count > limit }) {
                guard rows.count > 1 else {
                    let size = statements.map(\.utf8.count).max() ?? 0
                    throw TransferError("A row needs a statement of \(MySQLTransferSQL.size(size)), more than the server takes in one (max_allowed_packet is "
                                        + "\(MySQLTransferSQL.size(maxPacket))). " + MySQLAdvice.raisePacketLimit(isAurora: server?.isAurora ?? false, isAmazonRDS: server?.isAmazonRDS ?? false,
                                                                                                   isMariaDB: isMariaDBServer(server)))
                }
                try await open()
                try await send(Array(rows[..<(rows.count / 2)]))
                try await send(Array(rows[(rows.count / 2)...]))
                return
            }
            if statements.count > 1 { try await open() }
            for statement in statements {
                let ran = try await MySQLLoadStatements.run(statement, on: connection)
                outcome.rows += ran.affected
                // A warning fails the load: what’s left of it isn’t sent.
                let problems = insertsAreStrict ? [] : ran.messages.filter { $0.severity == .warning || $0.severity == .error }
                if !problems.isEmpty {
                    throw MySQLBulkLoadError(messages: Array(MySQLLoadStatements.withoutRowNumbers(problems).prefix(Self.maxMessages)), rowsSent: source.rowsRead)
                }
                outcome.messages += ran.messages.prefix(max(Self.maxMessages - outcome.messages.count, 0))
            }
        }
        while let batch = try await source.next() {
            for row in batch {
                let size = row.reduce(16) { $0 + 2 * ($1?.utf8.count ?? 2) + 4 }
                if !pending.isEmpty, pending.count >= perStatement || pendingBytes + size > budget {
                    try await open()
                    try await send(pending)
                    pending.removeAll(keepingCapacity: true)
                    pendingBytes = 0
                }
                pending.append(row)
                pendingBytes += size
            }
        }
        try await send(pending)
        outcome.messages = MySQLLoadStatements.withoutRowNumbers(outcome.messages)
        return outcome
    }
}

extension MySQLBulkLoader: RelationalBulkLoadChecking {
    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String? {
        Self.refusal(for: columns)
    }
}

/// Rows a bulk load would have changed or left out without an error (MySQL’s warnings, which `LOAD DATA LOCAL` gives
/// instead of errors), so the load was undone: the server’s words for them, in order.
public struct MySQLBulkLoadError: RelationalServerError, Hashable {
    /// The server’s warnings and errors about the rows, the first few of them.
    public var messages: [RelationalMessage]
    /// Rows the load had sent when it was undone.
    public var rowsSent: Int
    /// Rows the server left out without a warning to say why.
    public var rowsSkipped: Int

    public init(messages: [RelationalMessage], rowsSent: Int = 0, rowsSkipped: Int = 0) {
        self.messages = messages
        self.rowsSent = rowsSent
        self.rowsSkipped = rowsSkipped
    }

    /// The first warning, as the error the load failed with.
    public var serverMessage: RelationalMessage {
        var message = messages.first ?? RelationalMessage(severity: .error, code: "HY000", message: errorDescription ?? "")
        message.severity = .error
        return message
    }

    public var isTimeout: Bool { false }

    /// The first warning, and how many more there were: "Duplicate entry '7' for key 'orders.PRIMARY' (and 2 more
    /// problems)."
    public var errorDescription: String? {
        guard let first = messages.first else {
            return "The server left out \(TransferText.number(rowsSkipped)) of the rows without saying why, so none of them were kept."
        }
        let more = messages.count - 1
        return first.message + (more > 0 ? " (and \(TransferText.number(more)) more problem\(more == 1 ? "" : "s"))" : "")
    }
}

// MARK: Running a load

/// What one way of loading did.
struct MySQLLoadOutcome {
    var rows: Int
    var method: MySQLBulkLoader.Method
    var messages: [RelationalMessage]
    /// Rows the server left out without a warning.
    var unexplained: Int
}

/// What a load needs to know about the server, read on its connection.
struct MySQLLoadFacts {
    /// `@@local_infile`.
    var localInfile: Bool
    /// `@@max_allowed_packet`.
    var maxAllowedPacket: Int
    /// The session’s `sql_mode`.
    var sqlMode: String
    /// `@@innodb_rollback_on_timeout`: a lock wait that times out rolls the whole transaction back, not its statement.
    var rollsBackOnTimeout = false

    static func read(on connection: any RelationalConnection) async throws -> MySQLLoadFacts {
        let row = try await connection.query("SELECT @@GLOBAL.local_infile, @@max_allowed_packet, @@SESSION.sql_mode, @@innodb_rollback_on_timeout").rows.first ?? []
        func value(_ index: Int) -> String? { index < row.count ? row[index] : nil }
        func flag(_ index: Int) -> Bool { value(index).map { ["1", "on", "true"].contains($0.lowercased()) } ?? false }
        return MySQLLoadFacts(localInfile: flag(0), maxAllowedPacket: value(1).flatMap { Int($0) } ?? 64 << 20, sqlMode: value(2) ?? "", rollsBackOnTimeout: flag(3))
    }

    /// Why `LOAD DATA LOCAL INFILE` can’t load the rows (`local_infile` is off), and what to do: INSERT statements, or
    /// turning it on (on Amazon Aurora and Amazon RDS for MySQL in the instance’s DB parameter group, elsewhere with SET
    /// PERSIST).
    static func localFilesOffSentence(server: MySQLServerInfo?) -> String {
        "The server doesn’t take LOAD DATA LOCAL INFILE (local_infile is OFF). Load the rows with INSERT statements, or "
            + (server?.isAurora == true || server?.isAmazonRDS == true
                ? "turn local_infile on in \(MySQLAmazonRDS.parameterGroup) in Amazon RDS."
                : "have an administrator turn it on with " + MySQLAdvice.turnOnLocalFiles + ".")
    }
    static let localFilesRefusedSentence = "LOAD DATA LOCAL INFILE was refused: the connection doesn’t let imports send local files. Turn on “Let PuggleDB’s "
        + "imports send local files” in the connection’s Advanced settings, or load the rows with INSERT statements."

    /// Whether the server or the client refused `LOAD DATA LOCAL` itself (local files off on either side), before it read
    /// any rows: 1148, 2068, 3948, 3950.
    static func isLocalFileRefusal(_ error: any Error) -> Bool {
        guard let number = (error as? any RelationalServerError)?.serverMessage.number else { return false }
        return [1148, 2068, 3948, 3950].contains(number)
    }
}

/// Statements a load runs, with what they did and the messages they left.
enum MySQLLoadStatements {
    /// Runs a statement: the rows it affected, and its notes and warnings. Its error is thrown.
    static func run(_ sql: String, on connection: any RelationalConnection) async throws -> (affected: Int, messages: [RelationalMessage]) {
        var affected = 0
        var messages: [RelationalMessage] = []
        var failure: RelationalMessage?
        for try await event in connection.run(sql, parameters: [], options: RelationalExecuteOptions()) {
            switch event {
            case .rowsAffected(let count, _): affected += count
            case .message(let message):
                if message.isError, failure == nil { failure = message } else if !message.isError { messages.append(message) }
            default: break
            }
        }
        if let failure { throw RelationalStatementError(failure) }
        return (affected, messages)
    }

    /// Messages without the " at row 3" that counts rows of PuggleDB’s own file or statement, which isn’t where the row
    /// was in what the person loaded.
    static func withoutRowNumbers(_ messages: [RelationalMessage]) -> [RelationalMessage] {
        messages.map { message in
            var message = message
            message.message = withoutRowNumber(message.message)
            return message
        }
    }

    /// A message’s text without its " at row 3", whether it ends the text or its first line (advice follows).
    static func withoutRowNumber(_ text: String) -> String {
        guard let range = text.range(of: #" at row \d+(?=$|\n)"#, options: .regularExpression) else { return text }
        return text.replacingCharacters(in: range, with: "")
    }
}

/// The settings a load runs in on its connection, put back afterwards: warnings fetched, `NO_AUTO_VALUE_ON_ZERO` when
/// AUTO_INCREMENT values are written, and once it’s opened, a savepoint (or a transaction of its own when none is open).
struct MySQLLoadScope {
    let connection: any MySQLConnection
    private var ownsTransaction = false
    private var keepsZeroIdentity = false
    /// The load turned on fetching warnings, so it turns it off again.
    private var turnedOnWarnings = false
    private var isOpen = false

    init(connection: any MySQLConnection) {
        self.connection = connection
    }

    /// Sets the session up for a load.
    mutating func prepare(keepingZeroIdentity: Bool) async throws {
        if await !connection.fetchesWarnings {
            await connection.setFetchesWarnings(true)
            turnedOnWarnings = true
        }
        guard keepingZeroIdentity else { return }
        do {
            try await RelationalConnections.run(MySQLTransferSQL.keepingZeroIdentity(variable: "puggledb_load_sql_mode").enable, on: connection)
            keepsZeroIdentity = true
        } catch {
            await restore()
            throw error
        }
    }

    /// Opens the savepoint (or the transaction) the load is undone to when it fails.
    mutating func open() async throws {
        guard !isOpen else { return }
        ownsTransaction = await connection.transactionStatus == .idle
        _ = try await connection.execute(ownsTransaction ? "START TRANSACTION" : "SAVEPOINT " + MySQLBulkLoader.savepoint)
        isOpen = true
    }

    /// Keeps what the load did.
    mutating func commit() async throws {
        guard isOpen else {
            await restore()
            return
        }
        isOpen = false
        do {
            _ = try await connection.execute(ownsTransaction ? "COMMIT" : "RELEASE SAVEPOINT " + MySQLBulkLoader.savepoint)
        } catch {
            await restore()
            throw error
        }
        await restore()
    }

    /// Undoes what the load did, without letting a second failure hide the first (a deadlock may have ended the whole
    /// transaction already).
    mutating func rollBack() async {
        if isOpen {
            isOpen = false
            if ownsTransaction {
                _ = try? await connection.execute("ROLLBACK")
            } else if await connection.transactionStatus != .idle {
                _ = try? await connection.execute("ROLLBACK TO SAVEPOINT " + MySQLBulkLoader.savepoint)
                _ = try? await connection.execute("RELEASE SAVEPOINT " + MySQLBulkLoader.savepoint)
            }
        }
        await restore()
    }

    private mutating func restore() async {
        if keepsZeroIdentity {
            keepsZeroIdentity = false
            _ = try? await RelationalConnections.run(MySQLTransferSQL.keepingZeroIdentity(variable: "puggledb_load_sql_mode").disable, on: connection)
        }
        if turnedOnWarnings {
            turnedOnWarnings = false
            await connection.setFetchesWarnings(false)
        }
    }
}
