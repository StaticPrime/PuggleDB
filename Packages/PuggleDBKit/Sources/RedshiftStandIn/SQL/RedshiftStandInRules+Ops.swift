import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let cancel = RedshiftStandInRule(
        "ops.cancel",
        sources: ["dg/r_CANCEL.html", "dg/r_STV_RECENTS.html", "dg/SYS_QUERY_HISTORY.html"],
        summary: "CANCEL process_id ['message'] stops the statement the session with that process ID is running (STV_RECENTS.pid on a cluster, SYS_QUERY_HISTORY.session_id on a workgroup: the same number in the stand-in), through pg_standin.cancel. A user cancels their own sessions' statements, a superuser or a holder of the CANCEL privilege anyone's. Its tag is CANCEL, and it runs on the leader node only, leaving the session's last query IDs where they were; both inferred. Anything after CANCEL but a whole number and one quoted message is a syntax error, also inferred.")

    static let cancelledStatement = RedshiftStandInRule(
        "ops.cancelled",
        sources: ["dg/r_CANCEL.html", "dg/r_STV_INFLIGHT.html", "dg/PG_CANCEL_BACKEND.html"],
        summary: "A statement stopped by CANCEL without a message, by PG_CANCEL_BACKEND or by a cancel request fails with this sentence from the front, naming it by its query ID (STV_INFLIGHT.query on a cluster, SYS_QUERY_HISTORY.query_id on a workgroup: the same number in the stand-in). Its transaction block stays failed until ROLLBACK or ABORT, as the page says, but the backend ends the transaction itself at the error: its locks go at once and SVV_TRANSACTIONS stops listing it, where Redshift may keep both until the ROLLBACK that the page says discards its changes. The SQLSTATE is PostgreSQL's, inferred.",
        code: "57014", message: "Query ({query}) cancelled on user's request", isDocumentedText: true)

    static let cancelMessage = RedshiftStandInRule(
        "ops.cancel-message",
        sources: ["dg/r_CANCEL.html"],
        summary: "A statement stopped by CANCEL with a message fails with just that message, which the front keeps for the session for half a minute. The SQLSTATE is inferred.",
        code: "57014", message: "{message}", isDocumentedText: true)

    static let noSession = RedshiftStandInRule(
        "ops.no-session",
        sources: ["dg/r_CANCEL.html", "dg/r_STL_RESTARTED_SESSIONS.html"],
        summary: "CANCEL, PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND of a process ID no session has (the stand-in's own connections count as none) fail with the sentence CANCEL's page gives for a session whose PID changed. The SQLSTATE, and that the two functions say it too, are inferred.",
        code: "XX000", message: "Session {pid} does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details.",
        isDocumentedText: true)

    static let otherUsersSession = RedshiftStandInRule(
        "ops.other-users-session",
        sources: ["dg/r_CANCEL.html", "dg/PG_CANCEL_BACKEND.html", "dg/PG_TERMINATE_BACKEND.html"],
        summary: "Cancelling another user's statement takes a superuser or the CANCEL privilege, and ending another user's session takes a superuser; anyone else is refused, in PostgreSQL 8.0's words.",
        code: "42501", message: "must be superuser to signal other server processes")

    static let cancelBackend = RedshiftStandInRule(
        "ops.pg-cancel-backend",
        sources: ["dg/PG_CANCEL_BACKEND.html"],
        summary: "PG_CANCEL_BACKEND(pid) is CANCEL pid as a function (the page says they're functionally equivalent), through pg_standin.pg_cancel_backend: the same checks and errors, and 1 in a column named pg_cancel_backend. The page gives no return type; 1 is PostgreSQL 8.0's, inferred. The function is STRICT: a NULL argument gives NULL and signals nothing.")

    static let terminateBackend = RedshiftStandInRule(
        "ops.pg-terminate-backend",
        sources: ["dg/PG_TERMINATE_BACKEND.html"],
        summary: "PG_TERMINATE_BACKEND(pid) ends the session with that process ID, through pg_standin.pg_terminate_backend: a user ends their own sessions, a superuser anyone's. The call waits up to 5 seconds for the session to end, so its transaction has rolled back and its locks are gone when it returns, giving 1 in a column named pg_terminate_backend; the page gives no return type, so that's inferred. The function is STRICT: a NULL argument gives NULL and ends nothing.")

    static let backendFunctionArguments = RedshiftStandInRule(
        "ops.backend-function-arguments",
        sources: ["dg/PG_CANCEL_BACKEND.html", "dg/PG_TERMINATE_BACKEND.html"],
        summary: "PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND take one INTEGER. Any other number of arguments (PostgreSQL's PG_TERMINATE_BACKEND(pid, timeout) among them), or a number, boolean or cast whose type isn't an integer's, is refused as a function that doesn't exist, in PostgreSQL's words.",
        code: "42883", message: "function {name}({types}) does not exist")

    static let backendPID = RedshiftStandInRule(
        "ops.pg-backend-pid",
        sources: ["dg/PG_BACKEND_PID.html", "dg/r_STV_SESSIONS.html", "dg/SYS_QUERY_HISTORY.html"],
        summary: "PG_BACKEND_PID() gives the session's process ID: the server's for the session, which the sign-in's BackendKeyData carries and STV_RECENTS.pid, STV_SESSIONS.process and SYS_QUERY_HISTORY.session_id hold.")

    static let superuserQueue = RedshiftStandInRule(
        "ops.superuser-queue",
        sources: ["dg/cm-c-defining-query-queues.html", "dg/cm-c-executing-queries.html", "dg/r_query_group.html",
                  "dg/cm-c-wlm-system-tables-and-views.html"],
        summary: "SET query_group TO 'superuser' labels the session's statements as any query group does, until RESET query_group. The query log puts a superuser's statements under that label in the superuser queue, service class 5, as SYS_QUERY_HISTORY and the WLM views show on a cluster; every other statement is in service class 100. The stand-in has no queues to wait in. A user who isn't a superuser gets the label alone, in service class 100: the pages only say the queue is for superusers, so that's inferred.")

    static let lock = RedshiftStandInRule(
        "ops.lock",
        sources: ["dg/r_LOCK.html"],
        summary: "LOCK [TABLE] name [, …] takes each table's ACCESS EXCLUSIVE lock in turn, held until the transaction ends, in a DO block, so it runs outside a transaction block too, where the page says it means nothing: the lock goes at once. Its tag, LOCK TABLE, is PostgreSQL 8.0's, and it runs on the leader node only; PostgreSQL's IN … MODE, NOWAIT, ONLY and * aren't on the page and are syntax errors; all inferred.")

    static let lockNotTable = RedshiftStandInRule(
        "ops.lock-not-table",
        sources: ["dg/r_LOCK.html"],
        summary: "The page says views can't be locked: LOCK of a view, or of anything else that isn't a table, is refused before anything is locked, in PostgreSQL 8.0's words.",
        code: "42809", message: "\"{name}\" is not a table")

    static let statementTimeout = RedshiftStandInRule(
        "ops.statement-timeout",
        sources: ["dg/r_statement_timeout.html"],
        summary: "A statement running longer than statement_timeout's milliseconds (0, the default, sets no limit) is stopped and fails with this sentence from the front, canceled spelled as the page spells it, naming it by its query ID. PostgreSQL also takes the value with units, which the page doesn't mention, and the SQLSTATE is PostgreSQL's; both inferred.",
        code: "57014", message: "Query ({query}) canceled on user's request", isDocumentedText: true)

    /// The rules of the ops area.
    static let opsRules: [RedshiftStandInRule] = [
        cancel, cancelledStatement, cancelMessage, noSession, otherUsersSession, cancelBackend, terminateBackend, backendFunctionArguments,
        backendPID, superuserQueue, lock, lockNotTable, statementTimeout,
    ]
}

// MARK: CANCEL, LOCK and the superuser queue

extension RedshiftStandInStatementPlanner {
    /// Plans the ops area's statements, CANCEL and LOCK, and notes the superuser queue on SET query_group TO
    /// 'superuser' before SET's own rules plan it. True when it planned the statement.
    mutating func planOps(context: inout RedshiftStandInRewriteContext) -> Bool {
        switch statement.keyword(0) {
        case "CANCEL":
            planCancel()
        case "LOCK":
            planLock()
        case "SET":
            noteSuperuserQueue()
            return false
        default:
            return false
        }
        context.hasWorkInTransaction = true
        return true
    }

    /// CANCEL process_id ['message'] (https://docs.aws.amazon.com/redshift/latest/dg/r_CANCEL.html), through
    /// pg_standin.cancel, which checks who may cancel whose statement. A message is left with the front before the
    /// CANCEL runs, for the cancelled session's error.
    mutating func planCancel() {
        guard statement.token(1)?.kind == .number, let processID = Int32(statement.text(1)) else {
            refuseSyntax(at: 1)
            return
        }
        var message: String?
        var end = 2
        if statement.token(2)?.kind == .string {
            message = statement.stringValue(2)
            end = 3
        }
        if end < statement.count {
            refuseSyntax(at: end)
            return
        }
        plan.apply(Rules.cancel)
        plan.action = .replace("CALL pg_standin.cancel(\(processID))")
        plan.commandTag = "CANCEL"
        plan.isLeaderNodeOnly = true
        if let message {
            plan.apply(Rules.cancelMessage)
            plan.effects.append(.cancelMessage(processID: processID, message: message))
        }
    }

    /// LOCK [ TABLE ] table_name [, ...] (https://docs.aws.amazon.com/redshift/latest/dg/r_LOCK.html): one DO block that
    /// refuses each name that isn't a table, then locks it, in order.
    mutating func planLock() {
        var index = statement.isWord(1, "TABLE") ? 2 : 1
        var names: [ClosedRange<Int>] = []
        while true {
            // ONLY is one of PostgreSQL 8.0's reserved words, which LOCK doesn't take on Redshift's page.
            guard !statement.isWord(index, "ONLY"), let name = statement.qualifiedName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            names.append(index...(name.end - 1))
            index = name.end
            guard statement.isPunctuation(index, ",") else { break }
            index += 1
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        plan.apply(Rules.lock)
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        let notTable = RedshiftStandInSQLText.dollarQuoted(Rules.lockNotTable.message(["name": "%s"]))
        var body = "DECLARE target record; BEGIN"
        for name in names {
            pass.rewrite(from: name.lowerBound, to: name.upperBound + 1)
            let rendered = pass.render(name.lowerBound, through: name.upperBound)
            body += " SELECT c.relkind, c.relname INTO target FROM pg_catalog.pg_class c"
                + " WHERE c.oid = \(RedshiftStandInSQLText.dollarQuoted(rendered))::pg_catalog.regclass;"
                + " IF target.relkind NOT IN ('r', 'p') THEN RAISE EXCEPTION USING ERRCODE = '\(Rules.lockNotTable.code ?? "42809")',"
                + " MESSAGE = pg_catalog.format(\(notTable), target.relname); END IF;"
                + " LOCK TABLE \(rendered);"
        }
        body += " END"
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        plan.action = .replace("DO " + RedshiftStandInSQLText.dollarQuoted(body))
        plan.commandTag = "LOCK TABLE"
        plan.isLeaderNodeOnly = true
    }

    /// Notes the superuser queue on SET [SESSION] query_group TO 'superuser' (the value as a string or a name).
    mutating func noteSuperuserQueue() {
        let index = statement.isWord(1, "SESSION") ? 2 : 1
        guard let name = settingName(at: index), name.name == "query_group",
              statement.isWord(name.end, "TO") || statement.isOperator(name.end, "="), name.end + 2 == statement.count,
              case .value("superuser")? = settingValue((name.end + 1)..<statement.count) else { return }
        plan.apply(Rules.superuserQueue)
    }
}

// MARK: PG_CANCEL_BACKEND, PG_TERMINATE_BACKEND and PG_BACKEND_PID

extension RedshiftStandInExpressionPass {
    /// PG_CANCEL_BACKEND(pid) and PG_TERMINATE_BACKEND(pid) call the stand-in's own (pg_standin.pg_cancel_backend and
    /// pg_standin.pg_terminate_backend, the column still named after the call), which check who may signal whose
    /// session and keep the stand-in's connections out of reach; other arguments are refused as Redshift's function
    /// lookup refuses them. PG_BACKEND_PID() runs as it is. Returns the index to go on from.
    mutating func rewriteOpsCall(_ index: Int, start: Int, open: Int, close: Int) -> Int {
        let keyword = statement.keyword(index)
        guard keyword != "PG_BACKEND_PID" else {
            note(Rules.backendPID)
            return index + 1
        }
        let arguments = statement.commaSeparated(from: open + 1, before: close)
        // A missing argument is a syntax error, which the backend reports.
        guard arguments.allSatisfy({ !$0.isEmpty }) else { return index + 1 }
        let isInteger = arguments.count == 1 && writtenType(arguments[0]).map { $0 == "integer" || $0 == "smallint" } != false
        guard isInteger else {
            note(Rules.backendFunctionArguments)
            if refusal == nil {
                let types = arguments.map { guessedType($0, unknownStrings: true) }.joined(separator: ", ")
                refusal = Rules.backendFunctionArguments.refusal(["name": keyword.lowercased(), "types": types], position: statement.position(start),
                                                                 logText: logText)
            }
            return close + 1
        }
        replace(start, through: index, with: "pg_standin." + keyword.lowercased())
        note(keyword == "PG_CANCEL_BACKEND" ? Rules.cancelBackend : Rules.terminateBackend)
        return index + 1
    }

    /// The type of an argument written as a number, TRUE or FALSE, or ending in a cast; nil for any other expression,
    /// whose type the backend decides.
    func writtenType(_ range: Range<Int>) -> String? {
        if range.count == 1 {
            if statement.token(range.lowerBound)?.kind == .number { return guessedType(range, unknownStrings: true) }
            if statement.isWord(range.lowerBound, "TRUE") || statement.isWord(range.lowerBound, "FALSE") { return "boolean" }
            return nil
        }
        return range.count >= 3 && statement.isCast(range.upperBound - 2) ? guessedType(range, unknownStrings: true) : nil
    }
}
