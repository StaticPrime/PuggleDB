import Foundation

/// Runs a SQL script on Amazon Aurora MySQL or MySQL statement by statement, as MySQL takes them: Run SQL File, the
/// restore of a dump, a script task. The dialect splits the script (`DELIMITER` lines honored, never inside strings,
/// comments or a routine’s body), and a file is read a piece at a time, so a dump of any size works. Each statement is
/// checked against the server’s `max_allowed_packet` before it’s sent (a bigger one would make the server drop the
/// connection); one that’s too big fails with a sentence instead.
///
/// MySQL commits each statement as it runs, and a structure change commits whatever came before it, so what ran before
/// a failure stays: the outcome says how much that was.
public struct MySQLScriptRestore: Sendable {
    /// How a restore runs.
    public struct Options: Hashable, Sendable {
        /// Stops at the first statement that fails (otherwise reports it and goes on).
        public var stopsOnError: Bool
        /// Runs the statements in one transaction, rolled back when one fails and `stopsOnError` is set. Only data changes
        /// roll back: MySQL commits a structure change, and what came before it, as it runs.
        public var singleTransaction: Bool

        public init(stopsOnError: Bool = true, singleTransaction: Bool = false) {
            self.stopsOnError = stopsOnError
            self.singleTransaction = singleTransaction
        }
    }

    /// The first statement that failed.
    public struct Failure: Hashable, Sendable {
        /// The script’s line the server’s message is about, from 1.
        public var line: Int
        /// The server’s message, or PuggleDB’s sentence for a statement it didn’t send.
        public var message: String

        public init(line: Int, message: String) {
            self.line = line
            self.message = message
        }
    }

    /// What a restore did.
    public struct Outcome: Hashable, Sendable {
        /// The run’s numbers: statements run (`documents`), failed ones as issues with their lines, and whether it was
        /// stopped.
        public var report: TransferReport
        /// Statements that ran without an error.
        public var applied: Int
        /// Statements that failed.
        public var failed: Int
        public var firstFailure: Failure?
        /// It was stopped (`TransferStopSignal`) before the end.
        public var wasStopped: Bool
        /// What it did in a sentence or two: “All 345 statements ran.”, “Stopped at line 120: Table 'orders' already
        /// exists. The 45 statements before it were applied, and the rest of the script wasn’t run.”
        public var summary: String

        public init(report: TransferReport, applied: Int, failed: Int, firstFailure: Failure?, wasStopped: Bool, summary: String) {
            self.report = report
            self.applied = applied
            self.failed = failed
            self.firstFailure = firstFailure
            self.wasStopped = wasStopped
            self.summary = summary
        }
    }

    public var script: RelationalScript
    /// The database the script starts in (a `USE` in it switches); empty for the session’s default, or none.
    public var database: String
    public var options: Options

    public init(script: RelationalScript, database: String, options: Options = Options()) {
        self.script = script
        self.database = database
        self.options = options
    }

    /// Runs the script on a connection of its own, closed at the end; `statement` is told about each statement as it
    /// finishes (a statement is a `RelationalScriptRunner.BatchResult`). Progress counts bytes of a file and statements.
    /// A statement a read-only connection refuses fails with the dialect’s sentence and isn’t sent. Stop ends it before
    /// its next statement. Throws when the script can’t be read or split, or the connection is lost.
    public func run(session: any RelationalSession, stop: TransferStopSignal = TransferStopSignal(),
                    statement: @escaping @Sendable (RelationalScriptRunner.BatchResult) -> Void = { _ in },
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> Outcome {
        let database = database.isEmpty ? session.defaultDatabase : database
        return try await RelationalConnections.with(session, database: database) { connection in
            try await run(on: connection, dialect: session.dialect, isReadOnly: session.isReadOnly, stop: stop, statement: statement, progress: progress)
        }
    }

    /// Runs the script on a connection the caller keeps (a console’s, whose session settings it shares), as
    /// `run(session:)` does.
    public func run(on connection: any RelationalConnection, dialect: any RelationalDialect, isReadOnly: Bool = false,
                    stop: TransferStopSignal = TransferStopSignal(), statement: @escaping @Sendable (RelationalScriptRunner.BatchResult) -> Void = { _ in },
                    progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> Outcome {
        let limit = await Self.packetLimit(on: connection)
        let guarded = MySQLStatementSizeGuard(base: connection, limit: limit)
        let first = LockedValue<Failure?>(nil)
        let runner = RelationalScriptRunner(script: script, database: database,
                                            options: RelationalScriptRunner.Options(stopsOnError: options.stopsOnError, singleTransaction: options.singleTransaction))
        let report = try await runner.run(on: guarded, dialect: dialect, isReadOnly: isReadOnly, stop: stop, batch: { result in
            if let error = result.error {
                first.withLock { failure in
                    if failure == nil { failure = Failure(line: result.errorLine ?? result.line, message: error) }
                }
            }
            statement(result)
        }, progress: progress)
        return Self.outcome(report, firstFailure: first.value, options: options)
    }

    /// The outcome of a run’s report, with its summary.
    static func outcome(_ report: TransferReport, firstFailure: Failure?, options: Options) -> Outcome {
        Outcome(report: report, applied: report.documents, failed: report.failed, firstFailure: firstFailure, wasStopped: report.wasStopped,
                summary: summary(applied: report.documents, failed: report.failed, firstFailure: firstFailure, wasStopped: report.wasStopped, options: options))
    }

    /// What a run did, in a sentence or two.
    static func summary(applied: Int, failed: Int, firstFailure: Failure?, wasStopped: Bool, options: Options) -> String {
        let statements = { (count: Int) in TransferText.number(count) + (count == 1 ? " statement" : " statements") }
        if let firstFailure, options.stopsOnError {
            let place = "Stopped at line \(TransferText.number(firstFailure.line)): " + sentence(firstFailure.message)
            if options.singleTransaction {
                return place + " The script’s transaction was rolled back: only structure changes that ran before it stay, as MySQL commits them as they run."
            }
            let before = applied == 0 ? "Nothing before it ran" : applied == 1 ? "The statement before it was applied" : "The \(statements(applied)) before it were applied"
            return place + " " + before + ", and the rest of the script wasn’t run."
        }
        if wasStopped {
            let done = "Stopped after \(statements(applied)), as asked; the rest of the script wasn’t run."
            guard let firstFailure else { return done }
            return done + " \(statements(failed).capitalizedFirst) failed, the first at line \(TransferText.number(firstFailure.line)): " + sentence(firstFailure.message)
        }
        if let firstFailure {
            return "\(statements(applied).capitalizedFirst) ran and \(TransferText.number(failed)) failed, the first at line \(TransferText.number(firstFailure.line)): "
                + sentence(firstFailure.message)
        }
        switch applied {
        case 0: return "The script holds no statements."
        case 1: return "The statement ran."
        default: return "All \(statements(applied)) ran."
        }
    }

    /// The server’s message ending with a full stop.
    private static func sentence(_ message: String) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = text.last else { return text }
        return ".!?…".contains(last) ? text : text + "."
    }

    /// `@@max_allowed_packet`, or nil when it can’t be read (the server then has the last word).
    static func packetLimit(on connection: any RelationalConnection) async -> Int? {
        guard let result = try? await connection.query("SELECT @@max_allowed_packet") else { return nil }
        return (result.rows.first?.first ?? nil).flatMap { Int($0) }
    }
}

/// A connection that refuses, with a sentence, to send a statement bigger than the server takes in one packet
/// (`max_allowed_packet`): the server would drop the connection instead. Everything else goes to the connection it
/// wraps.
final class MySQLStatementSizeGuard: RelationalConnection {
    let base: any RelationalConnection
    /// The server’s `max_allowed_packet`; nil sends everything.
    let limit: Int?

    init(base: any RelationalConnection, limit: Int?) {
        self.base = base
        self.limit = limit
    }

    var database: String { base.database }

    var transactionStatus: RelationalTransactionStatus {
        get async { await base.transactionStatus }
    }

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        // The command byte counts too.
        if let limit, sql.utf8.count + 1 > limit {
            let message = "This statement is \(TransferText.megabytes(sql.utf8.count)), more than the server takes in one (max_allowed_packet is "
                + "\(TransferText.megabytes(limit))), so it wasn’t sent. Raise max_allowed_packet on the server (on Amazon Aurora, in its parameter group), "
                + "or split the statement."
            return AsyncThrowingStream { continuation in
                continuation.yield(.message(RelationalMessage(severity: .error, code: "08S01", number: 1153, message: message)))
                continuation.finish()
            }
        }
        return base.run(sql, parameters: parameters, options: options)
    }

    func cancel() async {
        await base.cancel()
    }

    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {
        await base.setMessageHandler(handler)
    }

    func close() async {
        await base.close()
    }
}

extension String {
    /// The text with its first letter in upper case: "3 statements" stays, "statements" becomes "Statements".
    fileprivate var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
