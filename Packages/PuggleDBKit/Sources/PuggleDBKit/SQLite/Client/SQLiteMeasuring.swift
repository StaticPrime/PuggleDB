import Foundation
internal import CSQLite

// MARK: What a measured run gives

/// One step of a statement's plan as SQLite's scan status gives it (`sqlite3_stmt_scanstatus_v2` with
/// `SQLITE_SCANSTAT_COMPLEX`): the steps, numbers and words of EXPLAIN QUERY PLAN, with the planner's estimate for each
/// loop and, once the statement ran, what SQLite counted.
public struct SQLiteScanStep: Hashable, Sendable {
    /// Its number in the statement's plan, and its parent's (0 at the top): EXPLAIN QUERY PLAN's `id` and `parent`.
    public var id: Int
    public var parent: Int
    /// What it does, in SQLite's words: "SEARCH orders USING INDEX orders_customer (customer_id=?)".
    public var detail: String
    /// The table or index a loop reads; nil for other steps.
    public var name: String?
    /// For a loop: how many times it ran, and the rows it visited over all of them (0 when the statement only was
    /// prepared); nil for other steps.
    public var loops: Int64?
    public var rowsVisited: Int64?
    /// For a loop: the rows the planner expected each run of it to give.
    public var estimatedRows: Double?
    /// Ticks of the processor's time-stamp counter spent in it while the statement ran; nil where SQLite doesn't count
    /// them. A loop's are its own; a subquery's include the steps under it.
    public var cycles: Int64?

    public init(id: Int, parent: Int, detail: String, name: String? = nil, loops: Int64? = nil, rowsVisited: Int64? = nil, estimatedRows: Double? = nil,
                cycles: Int64? = nil) {
        self.id = id
        self.parent = parent
        self.detail = detail
        self.name = name
        self.loops = loops
        self.rowsVisited = rowsVisited
        self.estimatedRows = estimatedRows
        self.cycles = cycles
    }
}

/// One statement of a measured run: its text, its plan's steps and, when it ran, how long it took and what it gave.
public struct SQLiteMeasuredStatement: Hashable, Sendable {
    /// The statement as SQLite prepared it, without the white space around it.
    public var sql: String
    /// Its plan's steps in SQLite's order; none for a statement without a plan (CREATE, PRAGMA).
    public var steps: [SQLiteScanStep]
    /// Whether it ran (rather than only being prepared).
    public var ran: Bool
    /// The ticks spent in the whole statement, once it ran.
    public var cycles: Int64?
    /// How long it ran, from its first step to its last row.
    public var elapsed: Duration?
    /// Rows it returned, and rows it changed (INSERT, UPDATE, DELETE), once it ran.
    public var rowsReturned: Int?
    public var rowsChanged: Int?

    public init(sql: String, steps: [SQLiteScanStep] = [], ran: Bool = false, cycles: Int64? = nil, elapsed: Duration? = nil, rowsReturned: Int? = nil,
                rowsChanged: Int? = nil) {
        self.sql = sql
        self.steps = steps
        self.ran = ran
        self.cycles = cycles
        self.elapsed = elapsed
        self.rowsReturned = rowsReturned
        self.rowsChanged = rowsChanged
    }
}

/// What a measured run gave (`SQLiteConnection.measure`).
public struct SQLiteMeasurement: Hashable, Sendable {
    /// Each statement that was prepared, in order, up to the one that failed.
    public var statements: [SQLiteMeasuredStatement]
    /// What running gave, as a run's events: each statement's result set or count, then the error that ended it (a
    /// `.message`). Empty when the statements were only prepared and none failed.
    public var events: [RelationalEvent]
    /// The statements ran behind a savepoint that was then rolled back to: nothing they changed stays.
    public var wasRolledBack: Bool
    /// Why rolling back to the savepoint failed, in a sentence: a statement ended the transaction itself (an error that
    /// rolls everything back, or a stop in the middle of a change). Nil when it worked or nothing ran.
    public var rollbackProblem: String?

    public init(statements: [SQLiteMeasuredStatement] = [], events: [RelationalEvent] = [], wasRolledBack: Bool = false, rollbackProblem: String? = nil) {
        self.statements = statements
        self.events = events
        self.wasRolledBack = wasRolledBack
        self.rollbackProblem = rollbackProblem
    }
}

// MARK: Measuring

/// Prepares SQL statement by statement with the handle's scan status on (the handle turns it on around the call) and,
/// when running, steps each to its end behind a savepoint that's rolled back to afterwards, reading each statement's
/// scan status before it's finalized. Runs on the handle's executor.
struct SQLiteMeasurer {
    let db: OpaquePointer
    let file: SQLiteFileFacts

    /// The savepoint a measured run goes behind.
    static let savepoint = "puggledb_measure"

    /// The first words of statements that begin or end transactions, which would end the savepoint a run goes behind.
    static let transactionWords: Set<String> = ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"]

    /// The rows a result keeps without a `maxRows`.
    static let defaultKeptRows = 1000

    /// The statements, what running them gave, and why it stopped early (cancelled or out of time).
    func measure(_ sql: String, parameters: [RelationalParameter], running: Bool, options: RelationalExecuteOptions,
                 signal: SQLiteRunSignal) -> (measurement: SQLiteMeasurement, stopped: SQLiteRunFailure?) {
        var measurement = SQLiteMeasurement()
        if running {
            let code = sqlite3_exec(db, "SAVEPOINT " + Self.savepoint, nil, nil, nil)
            guard code == SQLITE_OK else {
                measurement.events.append(.message(SQLiteErrors.error(db, code: code, file: file).serverMessage))
                return (measurement, nil)
            }
        }
        let stopped = measureStatements(sql, parameters: parameters, running: running, options: options, signal: signal, into: &measurement)
        if running {
            let undone = sqlite3_exec(db, "ROLLBACK TO " + Self.savepoint, nil, nil, nil) == SQLITE_OK
                && sqlite3_exec(db, "RELEASE " + Self.savepoint, nil, nil, nil) == SQLITE_OK
            if undone {
                measurement.wasRolledBack = true
            } else {
                measurement.rollbackProblem = "The statement ended the transaction it ran in (SQLite rolls a whole transaction back after some errors, "
                    + "and after a change is stopped), so a transaction the connection had open before was rolled back too."
            }
        }
        return (measurement, stopped)
    }

    private func measureStatements(_ sql: String, parameters: [RelationalParameter], running: Bool, options: RelationalExecuteOptions,
                                   signal: SQLiteRunSignal, into measurement: inout SQLiteMeasurement) -> SQLiteRunFailure? {
        let text = sql.utf8CString
        var offset = 0
        var binder = SQLiteBinder(parameters: parameters)
        while offset < text.count - 1 {
            if signal.isCancelled || signal.isTimedOut { return signal.isTimedOut ? .timeout : .cancelled }
            let start = offset
            var statement: OpaquePointer?
            var next = text.count - 1
            let code = text.withUnsafeBufferPointer { buffer in
                var tail: UnsafePointer<CChar>?
                let code = sqlite3_prepare_v3(db, buffer.baseAddress! + start, Int32(clamping: text.count - 1 - start), 0, &statement, &tail)
                if let tail { next = tail - buffer.baseAddress! }
                return code
            }
            offset = max(next, start)
            guard code == SQLITE_OK else {
                measurement.events.append(.message(message(code, statementStart: start, in: text)))
                return nil
            }
            guard let statement else {
                if offset == start { return nil }
                continue
            }
            defer { sqlite3_finalize(statement) }
            let statementText = sqlite3_sql(statement).map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var measured = SQLiteMeasuredStatement(sql: statementText)
            if running {
                var words = SQLiteWordScanner(statementText)
                if let word = words.nextWord(), Self.transactionWords.contains(word) {
                    measurement.events.append(.message(RelationalMessage(severity: .error, code: "SQLITE_MISUSE", message:
                        "A plan can’t be measured for \(word): the statements run inside a savepoint that’s rolled back, and \(word) would end it.")))
                    return nil
                }
                do {
                    try binder.bind(statement, db: db)
                } catch {
                    measurement.events.append(.message(error.serverMessage))
                    return nil
                }
                if let stop = run(statement, start: start, text: text, options: options, signal: signal, into: &measured, events: &measurement.events) {
                    measured.steps = Self.steps(of: statement)
                    measurement.statements.append(measured)
                    return stop.failure
                }
                var cycles: Int64 = 0
                if sqlite3_stmt_scanstatus_v2(statement, -1, SQLITE_SCANSTAT_NCYCLE, 0, &cycles) == 0, cycles > 0 { measured.cycles = cycles }
            }
            measured.steps = Self.steps(of: statement)
            measurement.statements.append(measured)
        }
        return nil
    }

    /// Why a statement's run ended early: SQLite's error (in the events), or a stop from outside.
    private struct Stop {
        var failure: SQLiteRunFailure?
    }

    /// Steps a statement to its end: its result set (rows kept up to `maxRows`, every one counted) or its count goes into
    /// `events`. Nil when it finished; a `Stop` when it failed or was stopped.
    private func run(_ statement: OpaquePointer, start: Int, text: ContiguousArray<CChar>, options: RelationalExecuteOptions, signal: SQLiteRunSignal,
                     into measured: inout SQLiteMeasuredStatement, events: inout [RelationalEvent]) -> Stop? {
        let columnCount = sqlite3_column_count(statement)
        let keep = options.maxRows ?? Self.defaultKeptRows
        let clock = ContinuousClock()
        let began = clock.now
        var code = sqlite3_step(statement)
        var rows: [RelationalRow] = []
        var truncated: Set<RelationalCellIndex> = []
        var count = 0
        if columnCount > 0, code == SQLITE_ROW || code == SQLITE_DONE {
            events.append(.columns(SQLiteRunner.columns(of: statement, count: columnCount, hasRow: code == SQLITE_ROW)))
        }
        while code == SQLITE_ROW {
            count += 1
            if rows.count < keep {
                var row: RelationalRow = []
                row.reserveCapacity(Int(columnCount))
                for column in 0..<columnCount {
                    let (value, cut) = SQLiteRunner.value(statement, column: column, maxLength: options.maxValueLength)
                    if cut { truncated.insert(RelationalCellIndex(row: rows.count, column: Int(column))) }
                    row.append(value)
                }
                rows.append(row)
            }
            code = sqlite3_step(statement)
        }
        measured.ran = true
        measured.elapsed = clock.now - began
        if columnCount > 0, !rows.isEmpty { events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated))) }
        guard code == SQLITE_DONE else {
            if signal.isCancelled || signal.isTimedOut { return Stop(failure: signal.isTimedOut ? .timeout : .cancelled) }
            events.append(.message(message(code, statementStart: start, in: text)))
            return Stop()
        }
        if columnCount > 0 {
            measured.rowsReturned = count
            events.append(.resultEnded(rowCount: count, summary: count == 1 ? "1 row" : "\(count) rows"))
        } else if let verb = SQLiteStatementVerb(statement), verb.changesRows {
            let changed = Int(sqlite3_changes64(db))
            measured.rowsChanged = changed
            events.append(.rowsAffected(changed, summary: verb.summary(changed)))
        }
        return nil
    }

    /// SQLite's error after `code`, with where in the SQL it points.
    private func message(_ code: Int32, statementStart: Int, in text: ContiguousArray<CChar>) -> RelationalMessage {
        var error = SQLiteErrors.error(db, code: code, file: file)
        if let offset = SQLiteErrors.offset(db) {
            error.serverMessage.position = text.withUnsafeBufferPointer { buffer in
                SQLiteErrors.characterPosition(in: buffer, byteOffset: statementStart + offset)
            }
        }
        return error.serverMessage
    }

    /// A prepared (or stepped) statement's plan steps, in the order EXPLAIN QUERY PLAN lists them.
    static func steps(of statement: OpaquePointer) -> [SQLiteScanStep] {
        let complex = Int32(SQLITE_SCANSTAT_COMPLEX)
        var steps: [Int: SQLiteScanStep] = [:]
        var index: Int32 = 0
        while true {
            var id: Int32 = 0
            guard sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_SELECTID, complex, &id) == 0 else { break }
            defer { index += 1 }
            var parent: Int32 = 0
            var explain: UnsafePointer<CChar>?
            var name: UnsafePointer<CChar>?
            var loops: Int64 = -1
            var visits: Int64 = -1
            var cycles: Int64 = -1
            var estimate: Double = -1
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_PARENTID, complex, &parent)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_EXPLAIN, complex, &explain)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_NAME, complex, &name)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_NLOOP, complex, &loops)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_NVISIT, complex, &visits)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_NCYCLE, complex, &cycles)
            _ = sqlite3_stmt_scanstatus_v2(statement, index, SQLITE_SCANSTAT_EST, complex, &estimate)
            guard id >= 0, let explain else { continue }
            let isLoop = loops >= 0
            let step = SQLiteScanStep(id: Int(id), parent: Int(max(parent, 0)), detail: String(cString: explain), name: name.map { String(cString: $0) },
                                      loops: isLoop ? loops : nil, rowsVisited: isLoop && visits >= 0 ? visits : nil,
                                      estimatedRows: isLoop && estimate >= 0 ? estimate : nil, cycles: cycles >= 0 ? cycles : nil)
            // A step SQLite lists twice keeps what its loop says.
            if let known = steps[step.id], known.loops != nil, step.loops == nil { continue }
            steps[step.id] = step
        }
        return steps.values.sorted { $0.id < $1.id }
    }
}
