import Foundation
internal import CSQLite

// MARK: The handle

/// One `sqlite3` handle on a serial executor of its own: a dispatch queue, so a long statement holds one of the queue's
/// threads, never one of Swift's shared ones. Everything done with the handle happens there, but `interrupt()`, which
/// SQLite allows from any thread.
///
/// Work takes turns: a run holds the handle from its first event to its last (or until it's stopped or dropped), and
/// the next one waits, so what's asked of one connection happens one at a time, in order. Each turn first brings the
/// handle's attached databases up to the session's, when no transaction is open.
actor SQLiteHandle {
    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// The handle as `interrupt()` reaches it, from any thread, while it's open.
    nonisolated let interruptTarget = SQLiteInterruptTarget()
    /// The database file, for sentences.
    nonisolated let file: SQLiteFileFacts
    private let attachments: SQLiteAttachmentRegistry?
    /// PuggleDB's access to the file, kept while the handle is (a connection can outlive its session).
    private let access: SQLiteFileAccess?
    /// The handle and its runs' statements, which it closes when it goes, should the actor go without `close()`.
    private let core: SQLiteHandleCore
    private let busyWait: SQLiteBusyWait

    private var turnHolder: Int?
    private var turnWaiters: [(id: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var lastID = 0
    private var attached: [SQLiteAttachmentRegistry.Entry] = []
    private var attachedGeneration = 0

    init(file: SQLiteFileFacts, busyTimeoutMilliseconds: Int, attachments: SQLiteAttachmentRegistry? = nil, access: SQLiteFileAccess? = nil) {
        queue = DispatchSerialQueue(label: "PuggleDB.SQLite", qos: .userInitiated)
        self.file = file
        self.attachments = attachments
        self.access = access
        busyWait = SQLiteBusyWait(timeoutMilliseconds: busyTimeoutMilliseconds)
        core = SQLiteHandleCore(interruptTarget: interruptTarget)
    }

    private var db: OpaquePointer? {
        get { core.db }
        set { core.db = newValue }
    }

    private var runs: [Int: SQLiteRunState] {
        get { core.runs }
        _modify { yield &core.runs }
    }

    // MARK: Opening and closing

    /// Opens the handle (`sqlite3_open_v2` with extended result codes, serialized), with the busy handler and foreign keys,
    /// and reads the schema once, which is where a file that isn't a database, or a write-ahead log that can't be
    /// reached, shows. Then attaches the session's databases.
    func open(filename: String, flags: Int32, enforcesForeignKeys: Bool) throws(SQLiteError) {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(filename, &handle, flags | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            let error = SQLiteErrors.error(handle, code: code, file: file)
            sqlite3_close_v2(handle)
            throw error
        }
        db = handle
        interruptTarget.open(handle)
        busyWait.db = handle
        sqlite3_busy_handler(handle, sqliteBusyHandler, Unmanaged.passUnretained(busyWait).toOpaque())
        // Statements collect their scan status only while a plan is measured (`measure`): it costs a little on every one.
        _ = csqlite_db_config_stmt_scanstatus(handle, 0, nil)
        do {
            try exec("PRAGMA foreign_keys = " + (enforcesForeignKeys ? "ON" : "OFF"))
            try exec("SELECT count(*) FROM main.sqlite_schema")
            try syncAttachments()
        } catch {
            closeNow()
            throw error
        }
    }

    /// Closes the handle: whatever ran is stopped, and an open transaction rolls back.
    func close() {
        closeNow()
    }

    private func closeNow() {
        for state in runs.values {
            sqlite3_finalize(state.statement)
            state.signal.end()
        }
        runs.removeAll()
        interruptTarget.close()
        if let db { sqlite3_close_v2(db) }
        db = nil
        busyWait.db = nil
        let waiters = turnWaiters
        turnWaiters.removeAll()
        turnHolder = nil
        for waiter in waiters { waiter.continuation.resume() }
    }

    var isOpen: Bool { db != nil }

    /// Open, with no transaction: a pool may lend it again.
    var isReusable: Bool { db.map { sqlite3_get_autocommit($0) != 0 } ?? false }

    // MARK: Facts

    var isAutocommit: Bool { db.map { sqlite3_get_autocommit($0) != 0 } ?? true }
    var lastInsertRowID: Int64 { db.map { sqlite3_last_insert_rowid($0) } ?? 0 }
    var totalChanges: Int64 { db.map { sqlite3_total_changes64($0) } ?? 0 }

    /// Whether a database the handle has (`main`, or an attached one) can only be read: opened so, or a file it can't write.
    func isReadOnly(_ schema: String = "main") -> Bool {
        guard let db else { return true }
        return sqlite3_db_readonly(db, schema) == 1
    }

    // MARK: Turns

    private func newID() -> Int {
        lastID += 1
        return lastID
    }

    private func takeTurn(_ id: Int) async {
        guard turnHolder != nil else {
            turnHolder = id
            return
        }
        await withCheckedContinuation { continuation in
            turnWaiters.append((id, continuation))
        }
    }

    private func releaseTurn(_ id: Int) {
        guard turnHolder == id else { return }
        guard !turnWaiters.isEmpty else {
            turnHolder = nil
            return
        }
        let next = turnWaiters.removeFirst()
        turnHolder = next.id
        next.continuation.resume()
    }

    /// Runs `body` in a turn of its own, between other work.
    private func inTurn<T>(_ body: () throws(SQLiteError) -> T) async throws(SQLiteError) -> T {
        let id = newID()
        await takeTurn(id)
        defer { releaseTurn(id) }
        guard db != nil else { throw SQLiteErrors.closed }
        try? syncAttachments()
        return try body()
    }

    // MARK: PuggleDB's own statements

    /// Runs SQL whose results don't matter (PuggleDB's own PRAGMAs), statement by statement.
    private func exec(_ sql: String) throws(SQLiteError) {
        guard let db else { throw SQLiteErrors.closed }
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw SQLiteErrors.error(db, code: code, file: file) }
    }

    /// Runs one statement with parameters, its rows read and dropped; returns the rows it changed.
    private func exec(_ sql: String, parameters: [RelationalParameter]) throws(SQLiteError) -> Int {
        guard let db else { throw SQLiteErrors.closed }
        var statement: OpaquePointer?
        var code = sqlite3_prepare_v3(db, sql, -1, 0, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw SQLiteErrors.error(db, code: code, file: file) }
        defer { sqlite3_finalize(statement) }
        var binder = SQLiteBinder(parameters: parameters)
        try binder.bind(statement, db: db)
        repeat { code = sqlite3_step(statement) } while code == SQLITE_ROW
        guard code == SQLITE_DONE else { throw SQLiteErrors.error(db, code: code, file: file) }
        return Int(sqlite3_changes64(db))
    }

    /// The rows of one statement of PuggleDB's own, each value as `SQLiteValueModel` writes it.
    func rows(_ sql: String, parameters: [RelationalParameter] = []) async throws(SQLiteError) -> [RelationalRow] {
        try await inTurn { () throws(SQLiteError) -> [RelationalRow] in
            guard let db else { throw SQLiteErrors.closed }
            var statement: OpaquePointer?
            var code = sqlite3_prepare_v3(db, sql, -1, 0, &statement, nil)
            guard code == SQLITE_OK, let statement else { throw SQLiteErrors.error(db, code: code, file: file) }
            defer { sqlite3_finalize(statement) }
            var binder = SQLiteBinder(parameters: parameters)
            try binder.bind(statement, db: db)
            let count = sqlite3_column_count(statement)
            var rows: [RelationalRow] = []
            while true {
                code = sqlite3_step(statement)
                guard code == SQLITE_ROW else { break }
                rows.append((0..<count).map { SQLiteRunner.value(statement, column: $0, maxLength: nil).0 })
            }
            guard code == SQLITE_DONE else { throw SQLiteErrors.error(db, code: code, file: file) }
            return rows
        }
    }

    // MARK: Attached databases

    /// Brings the handle's attached databases up to the session's when they've changed and no transaction is open
    /// (SQLite attaches and detaches only outside one).
    private func syncAttachments() throws(SQLiteError) {
        guard let attachments, let db, sqlite3_get_autocommit(db) != 0 else { return }
        let (generation, wanted) = attachments.snapshot()
        guard generation != attachedGeneration else { return }
        for entry in attached where !wanted.contains(entry) {
            try exec("DETACH DATABASE " + SQLiteAttachmentRegistry.quoted(entry.schemaName))
            attached.removeAll { $0 == entry }
        }
        for entry in wanted where !attached.contains(entry) {
            _ = try exec("ATTACH DATABASE ? AS " + SQLiteAttachmentRegistry.quoted(entry.schemaName),
                         parameters: [RelationalParameter(value: entry.filename)])
            attached.append(entry)
        }
        attachedGeneration = generation
    }

    /// Attaches and detaches as the session's list says now, in a turn of its own; throws what SQLite said.
    func applyAttachments() async throws(SQLiteError) {
        let id = newID()
        await takeTurn(id)
        defer { releaseTurn(id) }
        guard db != nil else { throw SQLiteErrors.closed }
        try syncAttachments()
    }

    // MARK: Many rows

    /// Runs one statement once for each row of parameters, prepared once; returns the rows changed. A failing row stops
    /// it, its number in the error's detail.
    func executeMany(_ sql: String, parameterRows: [[RelationalParameter]], signal: SQLiteRunSignal) async throws -> Int {
        let id = newID()
        await takeTurn(id)
        defer { releaseTurn(id) }
        guard let db else { throw SQLiteErrors.closed }
        try? syncAttachments()
        signal.begin(interruptTarget)
        defer { signal.end() }
        var statement: OpaquePointer?
        var hasMore = false
        let code = sql.withCString { text in
            var tail: UnsafePointer<CChar>?
            let code = sqlite3_prepare_v3(db, text, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, &tail)
            if let tail {
                hasMore = !String(cString: tail).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))).isEmpty
            }
            return code
        }
        guard code == SQLITE_OK, let statement else { throw SQLiteErrors.error(db, code: code, file: file) }
        defer { sqlite3_finalize(statement) }
        if hasMore { throw SQLiteError(.other, message: "Only one statement can run for each row.") }
        var changed = 0
        for (index, row) in parameterRows.enumerated() {
            if signal.isCancelled { throw CancellationError() }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            var binder = SQLiteBinder(parameters: row)
            do throws(SQLiteError) {
                try binder.bind(statement, db: db)
                var stepped: Int32
                repeat { stepped = sqlite3_step(statement) } while stepped == SQLITE_ROW
                guard stepped == SQLITE_DONE else { throw SQLiteErrors.error(db, code: stepped, file: file) }
            } catch {
                if signal.isCancelled { throw CancellationError() }
                var failure = error
                failure.serverMessage.detail = "Row \(index + 1) of \(parameterRows.count)." + (failure.serverMessage.detail.map { " " + $0 } ?? "")
                throw failure
            }
            changed += Int(sqlite3_changes64(db))
        }
        return changed
    }

    // MARK: Runs

    /// The next events of a run, made as the consumer asks for them: the first call (with the request) waits for the
    /// run's turn and starts it. A step marked last ends the run and gives its turn on.
    func advance(_ id: Int, starting request: SQLiteRunRequest?) async -> SQLiteRunStep {
        if let request {
            await takeTurn(id)
            guard db != nil else {
                releaseTurn(id)
                return .ending(failure: .closed)
            }
            try? syncAttachments()
            runs[id] = SQLiteRunState(request: request, autocommit: isAutocommit)
            request.signal.begin(interruptTarget)
        }
        guard var state = runs[id], let db else { return .ending(failure: .closed) }
        let step = SQLiteRunner(db: db, file: file).advance(&state)
        if step.isLast {
            sqlite3_finalize(state.statement)
            runs[id] = nil
            state.signal.end()
            releaseTurn(id)
        } else {
            runs[id] = state
        }
        return step
    }

    /// Ends a run whose stream was dropped before its last event: its statement is stopped and its turn given on.
    func abandon(_ id: Int) {
        guard let state = runs.removeValue(forKey: id) else { return }
        sqlite3_finalize(state.statement)
        state.signal.end()
        releaseTurn(id)
    }

    /// A number for a run that hasn't started.
    func reserveRunID() -> Int { newID() }

    // MARK: Measured runs and backups

    /// Prepares SQL statement by statement with SQLite's scan status collected and, with `running`, runs it behind a
    /// savepoint that's rolled back to, all in a turn of its own (`SQLiteMeasurer`). Throws `CancellationError` when
    /// stopped and a timeout error when out of time, after the savepoint is rolled back to.
    func measure(_ sql: String, parameters: [RelationalParameter], running: Bool, options: RelationalExecuteOptions,
                 signal: SQLiteRunSignal) async throws -> SQLiteMeasurement {
        let id = newID()
        await takeTurn(id)
        defer { releaseTurn(id) }
        guard let db else { throw SQLiteErrors.closed }
        try? syncAttachments()
        signal.begin(interruptTarget)
        defer { signal.end() }
        _ = csqlite_db_config_stmt_scanstatus(db, 1, nil)
        defer { _ = csqlite_db_config_stmt_scanstatus(db, 0, nil) }
        let (measurement, stopped) = SQLiteMeasurer(db: db, file: file).measure(sql, parameters: parameters, running: running, options: options,
                                                                              signal: signal)
        switch stopped {
        case .cancelled?: throw CancellationError()
        case .timeout?: throw SQLiteError(.timeout, code: 9, message: SQLiteRunOperation.timeoutSentence(options.timeout))
        case .closed?: throw SQLiteErrors.closed
        case nil: return measurement
        }
    }

    /// Copies one of the handle's databases into a new file at `path` with SQLite's backup API, in a turn of its own
    /// (`SQLiteBackupCopier`).
    func backup(_ schema: String, toPath path: String, signal: SQLiteRunSignal, progress: @Sendable (_ copied: Int, _ total: Int) -> Void) async throws {
        let id = newID()
        await takeTurn(id)
        defer { releaseTurn(id) }
        guard let db else { throw SQLiteErrors.closed }
        try? syncAttachments()
        try SQLiteBackupCopier(source: db, file: file).copy(schema, toPath: path, busyTimeoutMilliseconds: busyWait.timeoutMilliseconds, signal: signal,
                                                            progress: progress)
    }
}

/// What an `SQLiteHandle` holds of SQLite's: the handle and its runs' statements, finalized and closed when it goes.
/// Only the handle's executor touches it.
final class SQLiteHandleCore: @unchecked Sendable {
    let interruptTarget: SQLiteInterruptTarget
    var db: OpaquePointer?
    var runs: [Int: SQLiteRunState] = [:]

    init(interruptTarget: SQLiteInterruptTarget) {
        self.interruptTarget = interruptTarget
    }

    deinit {
        for state in runs.values { sqlite3_finalize(state.statement) }
        interruptTarget.close()
        if let db { sqlite3_close_v2(db) }
    }
}

// MARK: Attached databases

/// The databases a session attaches to every connection, and a count that goes up with each change, so each handle
/// knows when to catch up.
final class SQLiteAttachmentRegistry: @unchecked Sendable {
    struct Entry: Hashable, Sendable {
        /// The name statements use for it.
        var schemaName: String
        /// What ATTACH opens: the file's path, or a `file:` URI for one attached read-only.
        var filename: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var generation = 0

    func snapshot() -> (generation: Int, entries: [Entry]) {
        lock.withLock { (generation, entries) }
    }

    func add(_ entry: Entry) {
        lock.withLock {
            entries.append(entry)
            generation += 1
        }
    }

    func remove(_ schemaName: String) {
        lock.withLock {
            entries.removeAll { $0.schemaName.caseInsensitiveCompare(schemaName) == .orderedSame }
            generation += 1
        }
    }

    /// A name in double quotes, as SQL writes an identifier.
    static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

// MARK: Interrupting

/// The handle as `interrupt()` sees it: set while it's open, behind a lock, so an interrupt never reaches a closed one;
/// and the work that holds the handle's turn, for `cancelActive()`.
final class SQLiteInterruptTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var active: SQLiteRunSignal?

    func open(_ db: OpaquePointer) { lock.withLock { self.db = db } }

    func close() { lock.withLock { db = nil } }

    /// Stops what the handle is running (`sqlite3_interrupt`); it ends with SQLITE_INTERRUPT.
    func interrupt() { lock.withLock { if let db { sqlite3_interrupt(db) } } }

    /// Stops the work that holds the handle's turn, which then ends as cancelled.
    func cancelActive() {
        let signal = lock.withLock { active }
        signal?.cancel()
    }

    fileprivate func setActive(_ signal: SQLiteRunSignal?) { lock.withLock { active = signal } }

    fileprivate func clearActive(_ signal: SQLiteRunSignal) { lock.withLock { if active === signal { active = nil } } }
}

/// What a run or a load is asked from outside while it goes: to stop, or that its time is up. The interrupt reaches the
/// handle only while the work holds its turn, so it never stops another's.
final class SQLiteRunSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var target: SQLiteInterruptTarget?
    private var cancelled = false
    private var timedOut = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    var isTimedOut: Bool { lock.withLock { timedOut } }

    /// The work has its turn: a stop asked before now takes effect at once.
    func begin(_ target: SQLiteInterruptTarget) {
        let stop = lock.withLock {
            self.target = target
            return cancelled || timedOut
        }
        target.setActive(self)
        if stop { target.interrupt() }
    }

    func end() {
        let target = lock.withLock {
            defer { self.target = nil }
            return self.target
        }
        target?.clearActive(self)
    }

    func cancel() {
        let target = lock.withLock {
            cancelled = true
            return self.target
        }
        target?.interrupt()
    }

    func timeOut() {
        let target = lock.withLock {
            timedOut = true
            return self.target
        }
        target?.interrupt()
    }
}

// MARK: Waiting for locks

/// The busy handler's state: how long a statement may wait for another connection's lock, and when this wait began.
/// SQLite calls the handler on the thread that's stepping, so only the handle's executor touches it.
final class SQLiteBusyWait: @unchecked Sendable {
    let timeoutMilliseconds: Int
    var db: OpaquePointer?
    private var started: UInt64 = 0

    init(timeoutMilliseconds: Int) {
        self.timeoutMilliseconds = max(timeoutMilliseconds, 0)
    }

    /// Whether to try again after a short sleep: until the timeout, and never once the handle is interrupted, so Stop
    /// works while a statement waits.
    func retry(_ count: Int32) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if count == 0 { started = now }
        let waited = Int((now - started) / 1_000_000)
        guard waited < timeoutMilliseconds, !isInterrupted else { return false }
        let delays = [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100]
        var remaining = min(delays[min(Int(count), delays.count - 1)], timeoutMilliseconds - waited)
        while remaining > 0, !isInterrupted {
            let slice = min(remaining, 10)
            usleep(useconds_t(slice * 1000))
            remaining -= slice
        }
        return !isInterrupted
    }

    private var isInterrupted: Bool { db.map { sqlite3_is_interrupted($0) != 0 } ?? true }
}

/// SQLite's busy handler: asks the handle's `SQLiteBusyWait`.
private func sqliteBusyHandler(_ context: UnsafeMutableRawPointer?, _ count: Int32) -> Int32 {
    guard let context else { return 0 }
    return Unmanaged<SQLiteBusyWait>.fromOpaque(context).takeUnretainedValue().retry(count) ? 1 : 0
}
