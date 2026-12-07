import Foundation

/// Stopping a statement or a session, and the review that says what each interrupts.
///
/// **Cancel** stops the statement a session is running (`CANCEL <pid>`): AWS names STV_RECENTS' `pid` for a provisioned
/// cluster and SYS_QUERY_HISTORY's `session_id` for Serverless. It doesn't stop the statement's transaction: if the
/// session began one, the session still has to end it with ROLLBACK or ABORT (dg/r_CANCEL.html).
/// **Terminate** ends the session (`SELECT PG_TERMINATE_BACKEND(<pid>)`): its transaction is rolled back and its locks
/// released (dg/PG_TERMINATE_BACKEND.html). A user can cancel and terminate their own; another's takes a superuser, or for
/// Cancel the CANCEL privilege (which the sys:operator role has).
public enum RedshiftOpsStop {
    public enum Action: String, Hashable, Sendable, CaseIterable {
        case cancel, terminate

        /// "Cancel Query", "Terminate Session".
        public var title: String {
            switch self {
            case .cancel: "Cancel Query"
            case .terminate: "Terminate Session"
            }
        }
    }

    /// Which number names a statement's session for CANCEL.
    public enum ProcessIDSource: Hashable, Sendable {
        /// STV_RECENTS' `pid`, as AWS says for a provisioned cluster; SYS_QUERY_HISTORY's `session_id` when STV_RECENTS
        /// doesn't list the statement.
        case clusterProcess
        /// SYS_QUERY_HISTORY's `session_id`, as AWS says for Serverless.
        case sessionID
    }

    /// The number each deployment's CANCEL takes. One switch, should a live cluster or workgroup show otherwise.
    public static func processIDSource(for deployment: RedshiftDeployment) -> ProcessIDSource {
        deployment == .serverless ? .sessionID : .clusterProcess
    }

    /// The number CANCEL takes for a statement; nil when the views gave none.
    public static func processID(of query: RedshiftOpsQuery, deployment: RedshiftDeployment) -> Int? {
        switch processIDSource(for: deployment) {
        case .clusterProcess: query.live?.processID ?? query.sessionID
        case .sessionID: query.sessionID ?? query.live?.processID
        }
    }

    /// How Cancel is written.
    public enum CancelForm: Hashable, Sendable {
        /// `CANCEL <pid>`, the command AWS documents for both deployments.
        case statement
        /// `SELECT PG_CANCEL_BACKEND(<pid>)`, "functionally equivalent" to CANCEL; its Serverless support isn't documented.
        case function
    }

    /// The form Cancel is sent in.
    public static let cancelForm = CancelForm.statement

    /// Cancels the statement session `processID` is running; `message` is what that session's error then says.
    public static func cancelSQL(processID: Int, message: String = "") -> String {
        switch cancelForm {
        case .statement:
            message.isEmpty ? "CANCEL \(processID)" : "CANCEL \(processID) \(RedshiftLiterals.string(message))"
        case .function:
            "SELECT PG_CANCEL_BACKEND(\(processID))"
        }
    }

    /// Ends session `processID`, rolling back its transaction.
    public static func terminateSQL(processID: Int) -> String {
        "SELECT PG_TERMINATE_BACKEND(\(processID))"
    }

    public static func sql(_ action: Action, processID: Int) -> String {
        switch action {
        case .cancel: cancelSQL(processID: processID)
        case .terminate: terminateSQL(processID: processID)
        }
    }

    /// Sends a superuser's statements to the superuser queue on a provisioned cluster's manual WLM, which is never full of
    /// other work (gsg/cancel_query.html).
    public static let superuserQueueStatements = (set: "SET query_group TO \(RedshiftLiterals.string("superuser"))", reset: "RESET query_group")

    /// The statements a stop sends, in order.
    public static func statements(_ action: Action, processID: Int, superuserQueue: Bool = false) -> [String] {
        let stop = sql(action, processID: processID)
        return superuserQueue ? [superuserQueueStatements.set, stop, superuserQueueStatements.reset] : [stop]
    }

    /// Stops a statement or a session, from `database` (the session's default when it's empty). Through the superuser
    /// queue it runs on a connection of its own, closed afterwards, so a pooled connection is never left in that queue.
    public static func perform(_ action: Action, processID: Int, superuserQueue: Bool = false, on session: any RelationalSession,
                               in database: String = "") async throws {
        let statements = statements(action, processID: processID, superuserQueue: superuserQueue)
        let database = RedshiftOpsSQL.database(database, on: session)
        guard superuserQueue else {
            _ = try await session.execute(statements[0], in: database)
            return
        }
        let connection = try await session.openConnection(to: database)
        do {
            for statement in statements { _ = try await connection.execute(statement) }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// What a stop's review shows: what it interrupts, what follows, and the SQL.
    public struct Review: Hashable, Sendable {
        public var action: Action
        public var processID: Int
        /// "Cancel the query in session 1073840810?"
        public var title: String
        /// What it interrupts, in a sentence.
        public var summary: String
        /// The statement it stops, or the one the session is running; empty for none known.
        public var statementText: String
        /// What follows, and what Redshift requires, a sentence each.
        public var notes: [String]
        public var statements: [String]

        public init(action: Action, processID: Int, title: String, summary: String, statementText: String = "", notes: [String] = [],
                    statements: [String]) {
            self.action = action
            self.processID = processID
            self.title = title
            self.summary = summary
            self.statementText = statementText
            self.notes = notes
            self.statements = statements
        }
    }

    /// The sentence that says a statement's transaction outlives its Cancel, in what AWS's CANCEL page says of it
    /// (dg/r_CANCEL.html): the session still has to end it.
    public static let cancelLeavesTransactionNote = "CANCEL stops the statement, not its transaction: if the session began one, the session "
        + "still has to end it with ROLLBACK or ABORT, which discards its changes. Terminate the session to roll it back now."

    /// The review for canceling `query`. `isOwnConsole`: the statement runs in one of the person's own consoles.
    public static func cancelReview(_ query: RedshiftOpsQuery, deployment: RedshiftDeployment, viewer: RedshiftOpsViewer,
                                    superuserQueue: Bool = false, isOwnConsole: Bool = false) -> Review? {
        guard let processID = processID(of: query, deployment: deployment) else { return nil }
        let place = whose(user: query.user, database: query.database)
        let doing = query.status == "queued" || query.statusTitle == "Queued" ? "has waiting in a queue" : "is running"
        var notes = [cancelLeavesTransactionNote]
        if isOwnConsole {
            notes.append("This statement is running in one of your own consoles.")
        } else if !viewer.isSuperuser, !isViewer(query.userID, query.user, viewer) {
            notes.append("Canceling another user’s query takes a superuser, or the CANCEL privilege (the sys:operator role has it).")
        }
        if query.isSystem { notes.append("This statement is Redshift’s own (rdsdb), part of the cluster’s maintenance.") }
        return Review(action: .cancel, processID: processID, title: "Cancel the query in session \(processID)?",
                      summary: "Cancels the statement session \(processID) \(doing)\(place).", statementText: query.text, notes: notes,
                      statements: statements(.cancel, processID: processID, superuserQueue: superuserQueue))
    }

    /// The review for terminating a session; `running` is what it's running, as far as the lists show.
    public static func terminateReview(processID: Int, session: RedshiftOpsSession?, running: [RedshiftOpsQuery] = [],
                                       viewer: RedshiftOpsViewer, superuserQueue: Bool = false, isOwnConsole: Bool = false) -> Review {
        let user = session?.user ?? running.first?.user ?? ""
        let place = whose(user: user, database: session?.database ?? running.first?.database ?? "")
        var notes = ["Whatever the session is running stops, its open transaction is rolled back, and its locks are released.",
                     "The program connected through it loses its connection and has to connect again."]
        if isOwnConsole {
            notes.append("This is one of your own consoles: it will have to reconnect, and anything it hadn’t committed is rolled back.")
        } else if !viewer.isSuperuser, !isViewer(session?.userID ?? running.first?.userID, user, viewer) {
            notes.append("Terminating another user’s session takes a superuser.")
        }
        if RedshiftOpsViewer.isSystemUser(id: session?.userID ?? running.first?.userID, name: user) {
            notes.append("This session is Redshift’s own (rdsdb), which runs the cluster’s maintenance.")
        }
        return Review(action: .terminate, processID: processID, title: "Terminate session \(processID)?",
                      summary: "Ends session \(processID)\(place), as if its connection were cut.",
                      statementText: running.first(where: \.isRunning)?.text ?? "", notes: notes,
                      statements: statements(.terminate, processID: processID, superuserQueue: superuserQueue))
    }

    /// Whether a stop can go through the superuser queue: a superuser on a provisioned cluster.
    public static func offersSuperuserQueue(deployment: RedshiftDeployment, viewer: RedshiftOpsViewer) -> Bool {
        deployment == .provisioned && viewer.isSuperuser
    }

    /// What a stop that failed means, in a sentence.
    public static func failure(_ error: any Error, action: Action) -> String {
        let said = RedshiftOpsSQL.sentence(error)
        let lower = said.lowercased()
        if lower.contains("does not exist") && (lower.contains("session") || lower.contains("process") || lower.contains("pid")) {
            return "That session has ended, or Redshift restarted it under a new process ID. Refresh and try again. (\(said))"
        }
        if RedshiftOpsSQL.isPermissionDenied(error) || lower.contains("must be superuser") || lower.contains("not allowed") {
            let rule = action == .cancel
                ? "Canceling another user’s query takes a superuser, or the CANCEL privilege."
                : "Terminating another user’s session takes a superuser."
            return said + " " + rule
        }
        return said
    }

    /// What a stop that went through means, in a sentence.
    public static func success(_ action: Action, processID: Int) -> String {
        switch action {
        case .cancel: "Redshift was asked to cancel the statement in session \(processID). If that session began a transaction, the session "
            + "still has to end it with ROLLBACK or ABORT."
        case .terminate: "Session \(processID) was ended."
        }
    }

    // MARK: Words

    private static func whose(user: String, database: String) -> String {
        switch (user.isEmpty, database.isEmpty) {
        case (false, false): " for \(user) in \(database)"
        case (false, true): " for \(user)"
        case (true, false): " in \(database)"
        case (true, true): ""
        }
    }

    private static func isViewer(_ userID: Int?, _ user: String, _ viewer: RedshiftOpsViewer) -> Bool {
        if let userID, let mine = viewer.userID { return userID == mine }
        return !user.isEmpty && user == viewer.userName
    }
}
