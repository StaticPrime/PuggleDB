import Foundation

// MARK: Results

/// What one statement returned: its rows when it returns any, and what the server said it did.
public struct RelationalResult: Hashable, Sendable {
    /// Empty for statements that return no rows (an INSERT without OUTPUT or RETURNING, a CREATE…).
    public var columns: [RelationalColumn]
    public var rows: [RelationalRow]
    /// The rows the statement changed or returned, when the server counted them: a result set’s count includes the rows
    /// `maxRows` kept back. Nil for statements the server doesn’t count (most DDL, or SQL Server with `NOCOUNT ON`).
    public var rowsAffected: Int?
    /// What the server said the statement did: "SELECT 3", "INSERT 0 1", "(3 rows affected)"; may be empty.
    public var summary: String
    /// How long the statement took on this side, from sending (or the previous statement’s end) to its end.
    public var elapsed: Duration
    /// `maxRows` stopped it: rows after the first `maxRows` weren’t kept, and `rowsAffected` counts them all.
    public var isCut: Bool
    /// Cells whose value was cut at `RelationalExecuteOptions.maxValueLength`, by their place in `rows`.
    public var truncatedCells: Set<RelationalCellIndex>

    public init(columns: [RelationalColumn] = [], rows: [RelationalRow] = [], rowsAffected: Int? = nil, summary: String = "", elapsed: Duration = .zero,
                isCut: Bool = false, truncatedCells: Set<RelationalCellIndex> = []) {
        self.columns = columns
        self.rows = rows
        self.rowsAffected = rowsAffected
        self.summary = summary
        self.elapsed = elapsed
        self.isCut = isCut
        self.truncatedCells = truncatedCells
    }

    /// Whether the statement returned a result set (columns), rather than only a count.
    public var hasResultSet: Bool { !columns.isEmpty }

    /// The value of the first column named `column` in `row`; nil for NULL or a column the result doesn’t have.
    public func value(_ column: String, in row: RelationalRow) -> String? {
        guard let index = columns.firstIndex(where: { $0.name == column }), row.indices.contains(index) else { return nil }
        return row[index]
    }
}

/// Rows of a result set as they arrive, a batch at a time.
public struct RelationalRowBatch: Hashable, Sendable {
    public var rows: [RelationalRow]
    /// Cells whose value was cut at `RelationalExecuteOptions.maxValueLength`, with row indexes counted within this
    /// batch (from 0).
    public var truncatedCells: Set<RelationalCellIndex>

    public init(rows: [RelationalRow], truncatedCells: Set<RelationalCellIndex> = []) {
        self.rows = rows
        self.truncatedCells = truncatedCells
    }
}

// MARK: Messages and errors

/// A message the server sent along the way: PRINT output, information, a warning or an error, with every detail it gave.
/// PostgreSQL’s notices and errors and SQL Server’s INFO and ERROR messages all arrive as these.
public struct RelationalMessage: Hashable, Sendable, Codable {
    /// How serious it is.
    public enum Severity: String, Hashable, Sendable, Codable, CaseIterable {
        /// Information, and PRINT output.
        case info
        /// Something worth knowing that isn’t wrong: "table doesn’t exist, skipping".
        case notice
        case warning
        /// The statement failed. In a T-SQL batch the statements after it may still run.
        case error
    }

    public var severity: Severity
    /// The code that names the condition: a SQLSTATE ("42P01"), or the error number as text ("208").
    public var code: String
    /// The error number, for kinds that number their messages (SQL Server’s 208); nil otherwise.
    public var number: Int?
    /// SQL Server’s state, which tells causes of one error number apart.
    public var state: Int?
    /// SQL Server’s class, 0–25: up to 10 is information, 11–16 an error the user can fix, 17 and up a problem with the
    /// server (20 and up end the connection).
    public var level: Int?
    public var message: String
    public var detail: String?
    public var hint: String?
    /// The character the message points at in the statement or batch, counting from 1 in characters (not UTF-16 units),
    /// as PostgreSQL reports it.
    public var position: Int?
    /// The line in the batch it’s about, from 1 (SQL Server reports one for every message from a batch).
    public var line: Int?
    /// The character on `line` that `position` points at, from 1, counting characters as the text shows them (a letter
    /// and its accents are one). Amazon Redshift’s client works it out from the position; nil when there’s none.
    public var column: Int?
    /// The procedure, function or trigger it came from, when it came from one.
    public var procedure: String?
    /// The server that sent it, when the server names itself (SQL Server’s instance name).
    public var server: String?
    /// Where in the server’s own code it was raised, as the server words it: Amazon Redshift’s CONTEXT, such as
    /// “PL/pgSQL function "count_rows" line 4 at RAISE”, a line for each level, innermost first. It’s kept apart from
    /// `detail`, which is the server’s detail alone. Nil when the server sent none.
    public var context: String?

    public init(severity: Severity, code: String = "", number: Int? = nil, state: Int? = nil, level: Int? = nil, message: String, detail: String? = nil,
                hint: String? = nil, position: Int? = nil, line: Int? = nil, procedure: String? = nil, server: String? = nil, context: String? = nil,
                column: Int? = nil) {
        self.severity = severity
        self.code = code
        self.number = number
        self.state = state
        self.level = level
        self.message = message
        self.detail = detail
        self.hint = hint
        self.position = position
        self.line = line
        self.procedure = procedure
        self.server = server
        self.context = context
        self.column = column
    }

    /// Whether the statement failed.
    public var isError: Bool { severity == .error }
}

/// An error a server sent, or a statement’s time limit running out, as each kind’s client throws it.
public protocol RelationalServerError: LocalizedError, Sendable {
    /// What the server said, with every detail it gave.
    var serverMessage: RelationalMessage { get }
    /// The statement ran out of time: PostgreSQL’s `statement_timeout` (57014), or the client’s own time limit.
    var isTimeout: Bool { get }
}

/// An error message the server sent for a statement, thrown by the conveniences that gather a run (`execute`, `stream`).
/// Its description is the message, then its detail and hint.
public struct RelationalStatementError: RelationalServerError, Hashable {
    public var serverMessage: RelationalMessage
    public var isTimeout: Bool

    public init(_ message: RelationalMessage, isTimeout: Bool = false) {
        serverMessage = message
        self.isTimeout = isTimeout
    }

    public var errorDescription: String? {
        [serverMessage.message, serverMessage.detail, serverMessage.hint.map { "Hint: \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }
}

// MARK: Running statements

/// Where a connection’s transaction stands.
public enum RelationalTransactionStatus: Hashable, Sendable {
    /// No transaction is open: each statement commits by itself.
    case idle
    /// A transaction is open (after BEGIN, or SQL Server’s BEGIN TRANSACTION).
    case inTransaction
    /// The open transaction failed and can only be rolled back (PostgreSQL’s aborted block, SQL Server’s uncommittable
    /// transaction).
    case failed
}

/// How a statement or batch runs.
public struct RelationalExecuteOptions: Hashable, Sendable {
    /// Keeps at most this many rows of each result set: a console’s first page. The rest aren’t kept (a kind may not
    /// fetch them at all), and the result is `isCut`. Nil keeps every row.
    public var maxRows: Int?
    /// How long the statement may run before it’s cancelled and fails as a timeout; nil keeps the connection’s.
    public var timeout: Duration?
    /// Cuts each value at this many characters (text) or bytes (binary), marking the cell as truncated: big values stay
    /// out of a grid until they’re asked for. Nil keeps every value whole.
    public var maxValueLength: Int?
    /// Reads numbers with every digit they hold where a kind’s server rounds some in the rows it sends unless asked
    /// (MySQL’s FLOAT, which takes preparing the statement first). Kinds whose servers send every number whole ignore
    /// it; `RelationalDialect.asksForExactNumbers(_:)` says when to set it.
    public var exactNumbers: Bool

    public init(maxRows: Int? = nil, timeout: Duration? = nil, maxValueLength: Int? = nil, exactNumbers: Bool = false) {
        self.maxRows = maxRows
        self.timeout = timeout
        self.maxValueLength = maxValueLength
        self.exactNumbers = exactNumbers
    }
}

/// A value sent with a statement, as text.
public struct RelationalParameter: Hashable, Sendable {
    /// The parameter’s name as the statement uses it ("@id"), or nil for a positional one (`$1`, `?`).
    public var name: String?
    /// The value as canonical text, nil for NULL.
    public var value: String?
    /// The type to send it as; nil lets the server or the kind decide (usually text).
    public var type: RelationalColumnType?

    public init(name: String? = nil, value: String?, type: RelationalColumnType? = nil) {
        self.name = name
        self.value = value
        self.type = type
    }
}

/// What a running statement or batch sends back, in the server’s order: the streaming form of one run.
///
/// A run’s stream finishes normally at the end of the batch, whatever the server said along the way: in a T-SQL batch a
/// statement’s error is a `.message`, and the statements after it may still run. The stream throws only when it can’t
/// go on: the connection failed, the time limit ran out (a `RelationalServerError` with `isTimeout`), or the run was
/// cancelled (`CancellationError`). Ending the iteration early cancels what’s left on the server.
public enum RelationalEvent: Hashable, Sendable {
    /// A result set begins, with these columns. Its rows follow.
    case columns([RelationalColumn])
    /// More rows of the current result set.
    case rows(RelationalRowBatch)
    /// The current result set ended. `rowCount` counts every row it had, those `maxRows` kept back included, so a count
    /// larger than the rows sent means it was cut; `summary` is what the server said ("SELECT 3", "(3 rows affected)").
    case resultEnded(rowCount: Int, summary: String)
    /// A statement without a result set changed or counted rows: "(3 rows affected)", "UPDATE 3".
    case rowsAffected(Int, summary: String)
    /// PRINT output, information, a warning or an error.
    case message(RelationalMessage)
    /// The status a procedure returned (`RETURN 2`).
    case returnStatus(Int)
    /// A procedure’s output parameters, by name ("@total"), as text (nil for NULL).
    case outputParameters([String: String?])
    /// The connection’s transaction began, ended or failed.
    case transactionStatus(RelationalTransactionStatus)
    /// The connection now works in another database (`USE shop`).
    case databaseChanged(String)
}

/// Gathers a run’s events into results, as `RelationalConnection.execute` returns them: a result for each result set and
/// each count, in order, with the run’s messages, return status, output parameters and state changes kept beside them.
public struct RelationalResultCollector: Sendable {
    /// The finished results, in the order the server sent them.
    public private(set) var results: [RelationalResult] = []
    /// Every message, in order.
    public private(set) var messages: [RelationalMessage] = []
    /// The status the last procedure returned, if one did.
    public private(set) var returnStatus: Int?
    /// Output parameters, by name; a later value for a name replaces an earlier one.
    public private(set) var outputParameters: [String: String?] = [:]
    /// The transaction’s state as the run left it, when it changed.
    public private(set) var transactionStatus: RelationalTransactionStatus?
    /// The database the run switched to, when it switched.
    public private(set) var database: String?
    private var current: RelationalResult?
    private let clock: (@Sendable () -> ContinuousClock.Instant)?
    private var lastEnd: ContinuousClock.Instant?

    /// A collector that times each result with `clock` from when it’s made (nil leaves every `elapsed` zero, which
    /// tests compare easily).
    public init(clock: (@Sendable () -> ContinuousClock.Instant)? = { ContinuousClock.now }) {
        self.clock = clock
        lastEnd = clock?()
    }

    /// The first error message, if the server sent one.
    public var firstError: RelationalMessage? { messages.first(where: \.isError) }

    /// Adds the next event.
    public mutating func add(_ event: RelationalEvent) {
        switch event {
        case .columns(let columns):
            closeCurrent(rowCount: nil, summary: "")
            current = RelationalResult(columns: columns)
        case .rows(let batch):
            var result = current ?? RelationalResult()
            let offset = result.rows.count
            result.truncatedCells.formUnion(batch.truncatedCells.map { RelationalCellIndex(row: $0.row + offset, column: $0.column) })
            result.rows += batch.rows
            current = result
        case .resultEnded(let rowCount, let summary):
            closeCurrent(rowCount: rowCount, summary: summary)
        case .rowsAffected(let count, let summary):
            closeCurrent(rowCount: nil, summary: "")
            results.append(RelationalResult(rowsAffected: count, summary: summary, elapsed: elapsedSinceLastEnd()))
        case .message(let message):
            messages.append(message)
        case .returnStatus(let status):
            returnStatus = status
        case .outputParameters(let values):
            outputParameters.merge(values) { _, new in new }
        case .transactionStatus(let status):
            transactionStatus = status
        case .databaseChanged(let name):
            database = name
        }
    }

    /// The results, with a result set the run left open closed as it stands.
    public mutating func finish() -> [RelationalResult] {
        closeCurrent(rowCount: nil, summary: "")
        return results
    }

    private mutating func closeCurrent(rowCount: Int?, summary: String) {
        guard var result = current else { return }
        current = nil
        result.rowsAffected = rowCount ?? result.rows.count
        result.summary = summary
        result.isCut = (rowCount ?? 0) > result.rows.count
        result.elapsed = elapsedSinceLastEnd()
        results.append(result)
    }

    private mutating func elapsedSinceLastEnd() -> Duration {
        guard let clock, let start = lastEnd else { return .zero }
        let now = clock()
        lastEnd = now
        return now - start
    }
}
