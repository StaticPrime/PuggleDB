import Foundation

// MARK: What a kind adds

/// What a kind’s dialect adds for the shared transfers beyond the public protocols: how INSERTs give an identity column
/// its values, the types an import’s guesses become, the line that ends a batch in scripts the transfers write, and a
/// way to tell that two objects are one. Optional: without it the transfers write no statements around INSERTs,
/// standard SQL type names, no batch lines, and can’t tell an object reached through two connections.
protocol RelationalTransferDialect: Sendable {
    /// The statements that let INSERTs on one connection give `table`’s identity column its values (`enable`), and those
    /// that put it back (`disable`): SQL Server’s `SET IDENTITY_INSERT … ON` and `OFF`.
    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String])

    /// Whether INSERTs can give a column the server always numbers (`RelationalColumnInfo.Identity.always`) its values,
    /// with `transferIdentityInsert`'s statements around them. Amazon Redshift's IDENTITY columns take none, so a copy
    /// that keeps identity values leaves them out there, and the server numbers the rows itself.
    var transferWritesAlwaysIdentity: Bool { get }

    /// The type a new table’s column gets for what an import found in the file: `int`, `nvarchar(255)`, `datetime2(3)`.
    func transferTypeName(for guess: RelationalImportGuess) -> String

    /// The most digits of a second the kind keeps in a time: more than that and an import keeps the values as text.
    var transferFractionDigits: Int { get }

    /// The line that ends a batch in a script the transfers write (T-SQL’s `GO`); nil when statements need none.
    var transferBatchSeparator: String? { get }

    /// A query whose one row tells an object apart from every other on any server (the server’s, the database’s and the
    /// object’s own identities), so a copy can refuse to write a table onto itself reached through another connection;
    /// nil when the kind can’t tell. A row with a NULL in it means the object isn’t there.
    func transferIdentitySQL(for object: RelationalObjectRef) -> String?

    /// Whether a failure says a statement waited longer than the server allows for another session’s lock (MySQL’s lock
    /// wait timeout, SQL Server’s `SET LOCK_TIMEOUT`), rather than refusing its rows: an import stops there, as its rows
    /// sent again in parts would only wait as long again.
    func transferIsLockWait(_ error: any Error) -> Bool
}

extension RelationalTransferDialect {
    /// No failure is a lock wait unless the kind says so.
    func transferIsLockWait(_ error: any Error) -> Bool { false }

    /// Always-numbered identity columns take values unless the kind says they don't.
    var transferWritesAlwaysIdentity: Bool { true }
}

/// The transfers’ view of a dialect: its own `RelationalTransferDialect` answers, else the plain defaults.
struct RelationalTransferKind: Sendable {
    let dialect: any RelationalDialect

    init(_ dialect: any RelationalDialect) {
        self.dialect = dialect
    }

    private var extra: (any RelationalTransferDialect)? { dialect as? any RelationalTransferDialect }

    func identityInsertStatements(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        extra?.transferIdentityInsert(for: table) ?? ([], [])
    }

    /// Whether INSERTs can give an always-numbered identity column its values (`transferWritesAlwaysIdentity`).
    var writesAlwaysIdentity: Bool { extra?.transferWritesAlwaysIdentity ?? true }

    func typeName(for guess: RelationalImportGuess) -> String {
        extra?.transferTypeName(for: guess) ?? guess.standardTypeName
    }

    var maxFractionDigits: Int { extra?.transferFractionDigits ?? 6 }

    var batchSeparator: String? { extra?.transferBatchSeparator }

    func identitySQL(for object: RelationalObjectRef) -> String? {
        extra?.transferIdentitySQL(for: object)
    }

    func isLockWait(_ error: any Error) -> Bool {
        extra?.transferIsLockWait(error) ?? false
    }

    /// The session’s or the dialect’s bulk loader, when the dialect says the kind has one (`.bulkLoad`).
    static func bulkLoader(for session: any RelationalSession) -> (any RelationalBulkLoading)? {
        guard session.dialect.capabilities.contains(.bulkLoad) else { return nil }
        return session as? any RelationalBulkLoading ?? session.dialect as? any RelationalBulkLoading
    }
}

/// A bulk loader that says beforehand which tables it can’t load (a column type it can’t send), so the transfers write
/// INSERTs for them instead.
protocol RelationalBulkLoadChecking: RelationalBulkLoading {
    /// Why rows of these columns can’t be bulk-loaded, in a sentence; nil when they can.
    func bulkLoadRefusal(for columns: [RelationalColumnInfo]) -> String?
}

/// A kind that copies a table’s rows inside the server when the copy’s two sessions reach the same one, in one statement on
/// the target’s connection (Snowflake’s INSERT … SELECT across databases), rather than reading them out and writing them
/// back. Optional: without it, rows go through the copy as they’re read.
protocol RelationalInServerCopying: Sendable {
    /// Whether the target’s connection reads the source’s tables as the source’s session does.
    func copiesInServer(from source: any RelationalSession, to target: any RelationalSession) async -> Bool

    /// Copies `columns`’ values from one table into another on the target’s connection, and returns the rows copied and
    /// whether a stop ended it (keeping none).
    func copyRowsInServer(from source: RelationalObjectRef, to target: RelationalObjectRef, columns: [RelationalColumnInfo],
                          on connection: any RelationalConnection, stop: TransferStopSignal) async throws -> (rows: Int, wasStopped: Bool)
}

extension RelationalBulkLoading {
    /// Why the loader can’t load these columns; nil when it can (or doesn’t say).
    func transferRefusal(for columns: [RelationalColumnInfo]) -> String? {
        (self as? any RelationalBulkLoadChecking)?.bulkLoadRefusal(for: columns)
    }
}

/// What a kind adds to the shared imports: what it does around each one, how each one’s rows go in, and its words for a row
/// the server refuses. MySQL’s has the server refuse what it would otherwise change, keeps rows from going in twice into a
/// table without transactions, and notes how the rows went in. Optional: without it, an import’s rows go in with the
/// kind’s bulk load when it has one and the import asks for it, else as INSERT statements.
protocol RelationalKindImporting: Sendable {
    /// Runs an import (`run`, the shared one, from its start each time) and returns its report, with what the kind adds
    /// to it.
    func importing(_ job: RelationalImportJob, session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport

    /// Runs an import of several files (`run`, which runs each through `importing`) and returns their report, with what
    /// the kind adds about them together.
    func importingSeveral(session: any RelationalSession, run: () async throws -> TransferReport) async throws -> TransferReport

    /// For each of the tables an import of several files goes into, the others among them its rows refer to, whose files
    /// go first; none for a table left out.
    func importPrecedents(of targets: [RelationalObjectRef], session: any RelationalSession) async -> [RelationalObjectRef: Set<RelationalObjectRef>]

    /// Why rows that went into a table stay when its import fails after them, in a clause; nil when the import’s transaction
    /// undoes them, or it can’t be told.
    func importRowsStay(in table: RelationalObjectRef, session: any RelationalSession) async -> String?

    /// Empties the import’s tables in its transaction: in order, those whose rows refer to others before them.
    func importEmptying(_ tables: [RelationalObjectRef], on connection: any RelationalConnection) async throws

    /// How an import’s rows go in, asked on the import’s connection once its table is there, before any row is sent;
    /// `columns` are the ones written.
    func importSending(_ job: RelationalImportJob, columns: [RelationalColumnInfo], session: any RelationalSession,
                       on connection: any RelationalConnection) async throws -> RelationalImportSending
}

/// How an import’s rows go in.
struct RelationalImportSending: Sendable {
    /// The bulk loader they go through; nil for the import’s own INSERT statements.
    var loader: (any RelationalBulkLoading)?
    /// The most rows one INSERT statement holds.
    var rowsPerStatement = RelationalImportRunner.maxRowsPerStatement
    /// The server’s words for a row it refuses, as the report shows them.
    var message: @Sendable (String) -> String = { $0 }
    /// Whether an error of the server’s ends the whole transaction with it (a deadlock in MySQL), which the connection may
    /// not say.
    var endsTransaction: @Sendable (any Error) -> Bool = { _ in false }
    /// Why rows that went in stay when the import fails after them, in a clause; nil when its transaction undoes them.
    var rowsStayBecause: String?
}

// MARK: Columns

extension RelationalColumnInfo {
    /// Whether a transfer may write it: not a computed, row-version or generated-always column. An identity column may
    /// be written when the transfer keeps its values (the bulk load’s keep-identity, or the kind’s identity insert).
    var acceptsTransferValues: Bool {
        computedExpression == nil && !isRowVersion && !isGeneratedAlways
    }

    /// The server numbers its values.
    var isIdentity: Bool { identity != .none }

    /// What it is when it can’t be written: "a computed column", "a row version column".
    var unwritableKind: String {
        if computedExpression != nil { return "a computed column" }
        if isRowVersion { return "a row version column" }
        return "a column the server fills in"
    }
}

// MARK: Names

/// Names as the transfers write them, through the dialect’s quoting.
enum RelationalTransferNames {
    /// "shop.dbo.orders": an object with its database, unquoted, as issues and reports name it.
    static func display(_ ref: RelationalObjectRef) -> String {
        ref.database.isEmpty ? ref.displayName : ref.database + "." + ref.displayName
    }

    /// A column list: `([id], [Order Date], [total])`.
    static func columnList(_ names: [String], dialect: any RelationalDialect) -> String {
        "(" + names.map(dialect.quoteIdentifier).joined(separator: ", ") + ")"
    }

    /// File names for objects in a folder, `schema.table` (with the database first for an object whose name appears in
    /// several databases), each made unique as a Mac’s disk compares names: `_2`, `_3`… for a clash.
    static func fileNames(_ items: [(ref: RelationalObjectRef?, name: String)]) -> [String] {
        let plain = items.map { item in item.ref.map(\.displayName) ?? item.name }
        var used = Set<String>()
        return items.enumerated().map { index, item in
            let repeated = plain.filter { $0 == plain[index] }.count > 1
            let base = repeated ? item.ref.map { $0.database + "." + $0.displayName } ?? plain[index] : plain[index]
            let name = TransferFileNames.plainName(base)
            var unique = name
            var suffix = 2
            while !used.insert(TransferFileNames.diskKey(unique)).inserted {
                unique = "\(name)_\(suffix)"
                suffix += 1
            }
            return unique
        }
    }

    /// A constraint’s or index’s name for a copy of its table under another name: the table’s name in it, as a word of
    /// its own, becomes the copy’s (`PK_orders` → `PK_orders_copy`, `orders_pkey` → `orders_copy_pkey`), and a name
    /// without it gets the copy’s name after it, so it doesn’t clash with the original’s in the same schema. Cut to
    /// `maxLength` characters. A name that differs only in how an accent is written is another name, scalar by scalar.
    static func renamed(_ name: String, from oldTable: String, to newTable: String, maxLength: Int) -> String {
        guard !ScalarName.same(oldTable, newTable), !name.isEmpty, !oldTable.isEmpty else { return name }
        let result: String
        if let range = wordRange(of: oldTable, in: name) {
            result = name.replacingCharacters(in: range, with: newTable)
        } else {
            result = name + "_" + newTable
        }
        return result.count > maxLength ? String(result.prefix(maxLength)) : result
    }

    /// Where `word` appears in `text` with no letter or digit right before or after it.
    private static func wordRange(of word: String, in text: String) -> Range<String.Index>? {
        var searchStart = text.startIndex
        while let range = text.range(of: word, range: searchStart..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let isEdge = { (character: Character?) in character.map { !($0.isLetter || $0.isNumber) } ?? true }
            if isEdge(before), isEdge(after) { return range }
            searchStart = text.index(after: range.lowerBound)
        }
        return nil
    }
}

// MARK: Connections and errors

/// Connections of their own for long jobs, closed when the job is done with them.
enum RelationalConnections {
    static func with<T>(_ session: any RelationalSession, database: String, _ body: (any RelationalConnection) async throws -> T) async throws -> T {
        let connection = try await session.openConnection(to: database)
        do {
            let result = try await body(connection)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Runs statements one after another on a connection; the first server error is thrown.
    static func run(_ statements: [String], on connection: any RelationalConnection) async throws {
        for statement in statements where !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await connection.execute(statement)
        }
    }

    /// Ends a transaction that’s still open after a failure, without letting a second failure hide the first.
    static func rollBack(_ connection: any RelationalConnection, dialect: any RelationalDialect) async {
        guard await connection.transactionStatus != .idle else { return }
        _ = try? await connection.execute(dialect.transactionVerbs.rollback)
    }
}

/// Server errors as the transfers report them.
enum RelationalTransferErrors {
    /// The error in a sentence, for an issue: the server’s message with its detail and hint, or the job’s own sentence.
    static func message(_ error: any Error) -> String {
        if let error = error as? TransferError { return error.message }
        if let description = (error as? any LocalizedError)?.errorDescription, !description.isEmpty { return description }
        return error.localizedDescription
    }

    /// Whether the job can go on after `error` with its next table, batch or row: the server refused something, which
    /// says nothing of the connection. A lost connection, a cancelled task or anything else ends the job.
    static func isServerRefusal(_ error: any Error) -> Bool {
        if error is CancellationError { return false }
        if error is TransferError { return true }
        if let error = error as? any RelationalServerError { return !error.isTimeout }
        // A value the client wouldn’t send: the row is refused, the connection goes on.
        if case .invalidWrite? = error as? DatabaseError { return true }
        return false
    }

    /// The server’s message, when the error is one the server sent.
    static func serverMessage(_ error: any Error) -> RelationalMessage? {
        (error as? any RelationalServerError)?.serverMessage
    }
}

/// Thrown from inside a stream’s callback to end it early when the job is asked to stop; caught by the job, which
/// reports the stop.
struct RelationalTransferStopped: Error {}

/// A box for state that a stream’s callbacks change. The callbacks run one at a time, in order, so the box needs no lock.
final class RelationalTransferBox<Value>: @unchecked Sendable {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

// MARK: Counts

/// Counts for progress.
enum RelationalRowCounts {
    /// How long a count may take before progress goes without one.
    static let timeout = Duration.seconds(2)

    /// The rows an object holds, counted within `timeout`; nil when the count fails or takes longer.
    static func rows(of ref: RelationalObjectRef, session: any RelationalSession) async throws -> Int? {
        do {
            return Int(try await session.dialect.catalog.exactRowCount(of: ref, session: session, timeout: timeout))
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// The number a counting query gives, within `timeout`; nil when it fails or takes longer.
    static func count(_ sql: String, database: String, session: any RelationalSession) async throws -> Int? {
        do {
            let result = try await session.execute(sql, parameters: [], in: database, options: RelationalExecuteOptions(timeout: timeout)).last
            return (result?.rows.first?.first ?? nil).flatMap { Int($0) }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }
}

// MARK: Handing rows between tasks

/// Hands batches of rows from a reading task to a writing one (a stream to a bulk load), a few at a time: the reading
/// side waits while it’s full, the writing side while it’s empty. Either side failing fails the other.
actor RelationalRowChannel {
    private var batches: [[RelationalRow]] = []
    private let capacity: Int
    private var isFinished = false
    private var failure: (any Error)?
    private var receiver: CheckedContinuation<[RelationalRow]?, any Error>?
    private var senders: [CheckedContinuation<Void, any Error>] = []

    init(capacity: Int = 4) {
        self.capacity = max(capacity, 1)
    }

    func send(_ rows: [RelationalRow]) async throws {
        while true {
            if let failure { throw failure }
            if let receiver {
                self.receiver = nil
                receiver.resume(returning: rows)
                return
            }
            if batches.count < capacity {
                batches.append(rows)
                return
            }
            try await withCheckedThrowingContinuation { senders.append($0) }
        }
    }

    /// The next batch, or nil once the sending side has finished and every batch is taken.
    func next() async throws -> [RelationalRow]? {
        if !batches.isEmpty {
            let batch = batches.removeFirst()
            if !senders.isEmpty { senders.removeFirst().resume() }
            return batch
        }
        if let failure { throw failure }
        if isFinished { return nil }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    func finish() {
        isFinished = true
        receiver?.resume(returning: nil)
        receiver = nil
    }

    func fail(_ error: any Error) {
        guard failure == nil else { return }
        failure = error
        receiver?.resume(throwing: error)
        receiver = nil
        for sender in senders { sender.resume(throwing: error) }
        senders = []
    }

    /// The batches as a stream a bulk loader reads; cancelling the reader fails the channel.
    nonisolated func stream() -> AsyncThrowingStream<[RelationalRow], any Error> {
        AsyncThrowingStream { [self] in
            try await withTaskCancellationHandler {
                try await self.next()
            } onCancel: {
                Task { await self.fail(CancellationError()) }
            }
        }
    }

    /// Rows already at hand as a stream, a batch at a time.
    static func stream(of rows: [RelationalRow], batchSize: Int) -> AsyncThrowingStream<[RelationalRow], any Error> {
        let size = max(batchSize, 1)
        return AsyncThrowingStream { continuation in
            var start = 0
            while start < rows.count {
                let end = min(start + size, rows.count)
                continuation.yield(Array(rows[start..<end]))
                start = end
            }
            continuation.finish()
        }
    }
}
