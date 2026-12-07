import Foundation

/// What one statement of a health change sent back.
public struct RedshiftHealthStatementRun: Hashable, Sendable {
    public var statement: String
    /// Its result sets: ANALYZE COMPRESSION's suggestions.
    public var results: [RelationalResult]
    /// Its notices, in order: VACUUM's and ANALYZE's INFO lines ("VACUUM reclaimed deleted rows up to xid 12345 as MVs on
    /// base table sales are not up to date").
    public var messages: [RelationalMessage]
    /// What the server said it did, in order: "VACUUM", "ANALYZE", "ANALYZE SKIP".
    public var summaries: [String]
    public var elapsed: Duration

    public init(statement: String, results: [RelationalResult] = [], messages: [RelationalMessage] = [], summaries: [String] = [],
                elapsed: Duration = .zero) {
        self.statement = statement
        self.results = results
        self.messages = messages
        self.summaries = summaries
        self.elapsed = elapsed
    }

    /// Its notices and what it said it did, as lines of text, in order.
    public var lines: [String] {
        messages.map { [$0.message, $0.detail, $0.hint.map { "Hint: \($0)" }].compactMap { $0 }.joined(separator: " ") } + summaries
    }
}

/// A statement of a health change that the server refused, in its words, with what came before it: the statements that
/// had finished, and the notices the failing one sent first.
public struct RedshiftHealthRunError: RelationalServerError, Hashable {
    /// The statement that failed.
    public var statement: String
    public var serverMessage: RelationalMessage
    public var isTimeout: Bool
    /// The statements that finished before it.
    public var completed: [RedshiftHealthStatementRun]
    /// The notices it sent before its error.
    public var notices: [RelationalMessage]

    public init(statement: String, serverMessage: RelationalMessage, isTimeout: Bool = false, completed: [RedshiftHealthStatementRun] = [],
                notices: [RelationalMessage] = []) {
        self.statement = statement
        self.serverMessage = serverMessage
        self.isTimeout = isTimeout
        self.completed = completed
        self.notices = notices
    }

    public var errorDescription: String? {
        [serverMessage.message, serverMessage.detail, serverMessage.hint.map { "Hint: \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }
}

/// Runs Table Health's changes: each statement alone, in order, on a connection of its own that's opened for the change
/// and closed after it, so nothing runs inside a transaction block (VACUUM refuses to) and a long VACUUM never holds a
/// connection the window's other work needs.
///
/// Cancelling the task stops the statement on the server: the run's stream ends early, which cancels what's left, and
/// the connection is cancelled again before it closes, so a VACUUM doesn't go on after the person stopped it.
public enum RedshiftHealthRunner {
    /// Runs the change's statements and returns what each sent back. Refused on a read-only connection. Each notice goes
    /// to `notice` as it arrives (VACUUM's and ANALYZE's progress lines). A statement the server refuses ends the run
    /// with a `RedshiftHealthRunError`; one that doesn't start in an idle session, without a transaction open, ends it
    /// before it's sent.
    public static func run(_ change: RedshiftHealthChange, in database: String, on session: any RelationalSession,
                           notice: (@Sendable (RelationalMessage) -> Void)? = nil) async throws -> [RedshiftHealthStatementRun] {
        if session.isReadOnly { throw DatabaseError.readOnly }
        guard !change.statements.isEmpty else { return [] }
        let connection = try await session.openConnection(to: database)
        var completed: [RedshiftHealthStatementRun] = []
        do {
            for statement in change.statements {
                guard await connection.transactionStatus == .idle else {
                    throw DatabaseError.configuration(message: "PuggleDB didn’t run \(statement.prefix(40)) because the connection was inside a "
                        + "transaction, where Redshift won’t run it.")
                }
                completed.append(try await run(statement, on: connection, completed: completed, notice: notice))
            }
        } catch {
            if Task.isCancelled || error is CancellationError { await connection.cancel() }
            await connection.close()
            throw error
        }
        await connection.close()
        return completed
    }

    /// Runs one statement on `connection` and gathers what it sent back.
    static func run(_ statement: String, on connection: any RelationalConnection, completed: [RedshiftHealthStatementRun],
                    notice: (@Sendable (RelationalMessage) -> Void)?) async throws -> RedshiftHealthStatementRun {
        let clock = ContinuousClock()
        let start = clock.now
        var collector = RelationalResultCollector(clock: nil)
        var notices: [RelationalMessage] = []
        var summaries: [String] = []
        for try await event in connection.run(statement) {
            collector.add(event)
            switch event {
            case .message(let message) where !message.isError:
                notices.append(message)
                notice?(message)
            case .resultEnded(_, let summary), .rowsAffected(_, let summary):
                if !summary.isEmpty { summaries.append(summary) }
            default:
                break
            }
        }
        if let error = collector.firstError {
            throw RedshiftHealthRunError(statement: statement, serverMessage: error, completed: completed, notices: notices)
        }
        try Task.checkCancellation()
        return RedshiftHealthStatementRun(statement: statement, results: collector.finish().filter(\.hasResultSet), messages: notices,
                                          summaries: summaries, elapsed: start.duration(to: clock.now))
    }
}
