import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let transactionControl = RedshiftStandInRule(
        "transaction.control",
        sources: ["dg/r_BEGIN.html", "dg/r_START_TRANSACTION.html", "dg/r_COMMIT.html", "dg/r_END.html", "dg/r_ROLLBACK.html",
                  "dg/r_ABORT.html"],
        summary: "BEGIN, START TRANSACTION, COMMIT, END, ROLLBACK and ABORT go to the backend as written; the rewriter follows the block they open or close for the statements after them in the same text.")

    static let truncateCommits = RedshiftStandInRule(
        "transaction.truncate-commits",
        sources: ["dg/r_TRUNCATE.html"],
        summary: "TRUNCATE commits the transaction it runs in, so it can't be rolled back: inside a block, or after other statements of the same text, the stand-in commits first, and in a text of several statements it commits again before the next one.")

    static let runAlone = RedshiftStandInRule(
        "transaction.run-alone",
        sources: ["dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html", "dg/r_VACUUM_command.html", "dg/r_CREATE_DATABASE.html",
                  "dg/r_DROP_DATABASE.html", "dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_APPEND.html", "dg/r_CREATE_EXTERNAL_TABLE.html",
                  "dg/r_DROP_TABLE.html", "dg/r_CREATE_LIBRARY.html", "dg/r_DROP_LIBRARY.html"],
        summary: "Statements Redshift runs only outside a transaction block are refused inside one, where a text of several statements counts as a block.",
        code: "25001", message: "{command} cannot run inside a transaction block")

    static let postgresOnlyCommand = RedshiftStandInRule(
        "command.postgresql-only",
        sources: ["dg/c_SQL_commands.html", "dg/c_unsupported-postgresql-features.html"],
        summary: "PostgreSQL commands that aren't Redshift's (indexes, sequences, triggers, types, domains, rules, tablespaces, savepoints, LISTEN and NOTIFY and the like) are refused when they run.",
        code: "0A000", message: "{command} is not supported")

    static let syntaxError = RedshiftStandInRule(
        "command.syntax",
        sources: ["dg/c_SQL_commands.html", "dg/r_ALTER_TABLE.html"],
        summary: "Syntax Redshift's grammar doesn't have (commands and clauses PostgreSQL added after 8.0, options a Redshift command doesn't take) is refused before anything in the text runs. ALTER VIEW is one: Redshift renames a view or gives it a new owner with ALTER TABLE.",
        code: "42601", message: "syntax error at or near \"{token}\"")

    static let syntaxErrorAtEnd = RedshiftStandInRule(
        "command.syntax-end",
        sources: ["dg/c_SQL_commands.html"],
        summary: "A statement that stops before Redshift's grammar is done with it is refused before anything in the text runs.",
        code: "42601", message: "syntax error at end of input")

    static let truncateForm = RedshiftStandInRule(
        "command.truncate",
        sources: ["dg/r_TRUNCATE.html"],
        summary: "TRUNCATE takes one table, with TABLE before it or not; anything after the table is a syntax error.")

    static let commandGap = RedshiftStandInRule(
        "command.gap",
        sources: ["dg/r_ALTER_TABLE_APPEND.html", "dg/r_CREATE_LIBRARY.html", "dg/r_DROP_LIBRARY.html", "dg/r_USE_command.html"],
        summary: "Redshift commands the stand-in can't play (ALTER TABLE APPEND, CREATE and DROP LIBRARY, USE) are refused in its own words.",
        isGap: true)

    static let queryLogViews = RedshiftStandInRule(
        "command.query-log",
        sources: ["dg/SYS_QUERY_HISTORY.html", "dg/r_STL_QUERY.html", "dg/r_STV_RECENTS.html"],
        summary: "A statement that names a view built on the query log asks the front to bring the log up to date first.")

    static let leaderNodeStatement = RedshiftStandInRule(
        "command.leader-node",
        sources: ["dg/PG_LAST_QUERY_ID.html", "dg/LAST_USER_QUERY_ID.html", "dg/c_sql-functions-leader-node.html",
                  "dg/c_SQL_functions_leader_node_only.html"],
        summary: "SET, RESET, SHOW, the transaction-control statements, EXPLAIN and queries that read no user or STL, STV, SVL, SVV or SYS tables run on the leader node only, so they leave the session's last query IDs where they were. The page names user tables and the STL, STV, SVL and SVV views as what sends a query to the compute nodes; SYS views count with them, inferred.")

    static let maskedLog = RedshiftStandInRule(
        "command.log-mask",
        sources: ["dg/SYS_QUERY_TEXT.html", "dg/r_CREATE_USER.html"],
        summary: "The query log keeps a statement with the strings after PASSWORD, CREDENTIALS, SECRET_ACCESS_KEY, SESSION_TOKEN and MASTER_SYMMETRIC_KEY masked as '***'.")

    static let queryLogType = RedshiftStandInRule(
        "command.query-type",
        sources: ["dg/SYS_QUERY_HISTORY.html", "dg/r_STL_UTILITYTEXT.html", "dg/r_STL_DDLTEXT.html"],
        summary: "The query log types a statement with one of SYS_QUERY_HISTORY's query_type values: UTILITY for the statements STL_UTILITYTEXT keeps (ABORT, BEGIN, COMMIT, END, ROLLBACK, ANALYZE, CALL, CANCEL, COMMENT, CREATE, ALTER and DROP of a database or user, EXPLAIN, GRANT, REVOKE, LOCK, RESET, SET, SHOW and TRUNCATE) and VACUUM; DDL for the other CREATE, ALTER and DROP statements, as STL_DDLTEXT keeps those of schemas, tables and views; CTAS for CREATE TABLE AS and SELECT INTO; SELECT, INSERT, UPDATE, DELETE, COPY and UNLOAD for those; OTHER for the rest. Which value a statement the pages don't list gets is inferred.")

    /// The rules of the transaction area.
    static let transactionRules: [RedshiftStandInRule] = [transactionControl, truncateCommits, runAlone]

    /// The rules of the command area.
    static let commandRules: [RedshiftStandInRule] = [
        postgresOnlyCommand, syntaxError, syntaxErrorAtEnd, truncateForm, commandGap, queryLogViews,
        leaderNodeStatement, maskedLog, queryLogType,
    ]
}

// MARK: Planning

extension RedshiftStandInRules {
    /// What the rules decide for `statement`, given what the statements before it in the same text left in `context`.
    static func plan(_ statement: RedshiftStandInStatementTokens, context: inout RedshiftStandInRewriteContext) -> RedshiftStandInPlan {
        var planner = RedshiftStandInStatementPlanner(statement: statement, context: context)
        planner.run(context: &context)
        context.index += 1
        return planner.plan
    }

    /// The words after which a quoted string is a secret the query log masks.
    static let secretWords: Set<String> = ["PASSWORD", "CREDENTIALS", "SECRET_ACCESS_KEY", "SESSION_TOKEN", "MASTER_SYMMETRIC_KEY"]

    /// The statement as the query log keeps it: secrets masked as '***'.
    static func maskedLogText(_ statement: RedshiftStandInStatementTokens) -> String {
        var secrets: [Range<Int>] = []
        for index in 0..<statement.count where statement.isWord(index, oneOf: secretWords) {
            var value = index + 1
            if statement.isWord(value, "AS") || statement.isOperator(value, "=") { value += 1 }
            if statement.isString(value) { secrets.append(statement.byteRange(value, through: value)) }
        }
        guard !secrets.isEmpty else { return statement.text }
        var text = ""
        var offset = statement.byteRange.lowerBound
        for secret in secrets {
            text += statement.tokens.text(offset..<secret.lowerBound) + "'***'"
            offset = secret.upperBound
        }
        return text + statement.tokens.text(offset..<statement.byteRange.upperBound)
    }

    /// The statement's kind for the query log, as SYS_QUERY_HISTORY's query_type gives it (`queryLogType`).
    static func queryType(_ statement: RedshiftStandInStatementTokens) -> String {
        var first = 0
        while statement.isPunctuation(first, "(") { first += 1 }
        switch statement.keyword(first) {
        case "SELECT":
            return statement.firstWord("INTO", from: first) != nil ? "CTAS" : "SELECT"
        case "WITH", "FETCH", "VALUES":
            return "SELECT"
        case "INSERT":
            return "INSERT"
        case "UPDATE", "MERGE":
            return "UPDATE"
        case "DELETE":
            return "DELETE"
        case "COPY":
            return "COPY"
        case "UNLOAD":
            return "UNLOAD"
        case "CREATE":
            if statement.isWord(first + 1, oneOf: ["DATABASE", "USER"]) { return "UTILITY" }
            return isCreateTableAs(statement) ? "CTAS" : "DDL"
        case "ALTER", "DROP":
            return statement.isWord(first + 1, oneOf: ["DATABASE", "USER"]) ? "UTILITY" : "DDL"
        case "SET", "RESET", "SHOW", "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT", "VACUUM", "ANALYZE", "LOCK", "CANCEL", "CALL",
             "EXPLAIN", "TRUNCATE", "GRANT", "REVOKE", "COMMENT", "DEALLOCATE", "PREPARE", "EXECUTE", "DECLARE", "CLOSE":
            return "UTILITY"
        default:
            return "OTHER"
        }
    }

    /// Whether the statement is CREATE [LOCAL] [TEMP] TABLE … AS a query.
    static func isCreateTableAs(_ statement: RedshiftStandInStatementTokens) -> Bool {
        guard statement.isWord(0, "CREATE") else { return false }
        var index = 1
        if statement.isWord(index, "LOCAL") { index += 1 }
        if statement.isWord(index, "TEMP") || statement.isWord(index, "TEMPORARY") { index += 1 }
        guard statement.isWord(index, "TABLE"), let alias = statement.firstWord("AS", from: index + 1) else { return false }
        var query = alias + 1
        while statement.isPunctuation(query, "(") { query += 1 }
        return statement.isWord(query, "SELECT") || statement.isWord(query, "WITH")
    }
}

/// Plans one client statement: which command it is, and what that command's rules make of it.
struct RedshiftStandInStatementPlanner {
    typealias Rules = RedshiftStandInRules

    let statement: RedshiftStandInStatementTokens
    /// The statement as the query log keeps it.
    let logText: String
    let caseSensitive: Bool
    let session: RedshiftStandInSQLSession
    var plan = RedshiftStandInPlan()

    init(statement: RedshiftStandInStatementTokens, context: RedshiftStandInRewriteContext) {
        self.statement = statement
        logText = Rules.maskedLogText(statement)
        caseSensitive = context.caseSensitiveIdentifiers
        session = context.session
        if logText != statement.text {
            plan.logText = logText
            plan.apply(Rules.maskedLog)
        }
        plan.queryType = Rules.queryType(statement)
        // Errors from the stand-in's own functions and procedures would name them; a CALL keeps the context of the
        // client's own procedure.
        plan.dropsErrorContext = !statement.isWord(0, "CALL")
    }

    mutating func run(context: inout RedshiftStandInRewriteContext) {
        if context.commitPending {
            context.commitPending = false
            context.hasWorkInTransaction = false
            plan.hiddenBefore.append("COMMIT")
            plan.apply(Rules.truncateCommits)
        }
        if let (refusal, wholeText) = postgresOnlyRefusal() {
            plan.action = wholeText ? .refuseText(refusal) : .refuse(refusal)
            return
        }
        if planOps(context: &context) { return }
        if planAccess(context: &context) { return }
        if planMaintenance(context: &context) { return }
        if planLoad(context: &context) { return }
        if planSharing(context: &context) { return }
        let first = statement.keyword(0)
        if planTables(context: &context) { return }
        if planAlterTable(context: &context) { return }
        if planSchemas(context: &context) { return }
        if planViews(context: &context) { return }
        switch first {
        case "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT":
            planTransactionControl(first, context: &context)
            return
        case "SET":
            planSet(context: &context)
        case "RESET":
            planReset(context: &context)
        case "SHOW":
            planShow(context: context)
        case "DESC":
            planDescribe(context: context)
        case "TRUNCATE":
            planTruncate(context: &context)
        default:
            planStatement(context: context)
        }
        context.hasWorkInTransaction = true
    }

    // MARK: Refusing

    /// Refuses the statement when it runs: the statements before it in the text run first, as on Redshift.
    mutating func refuse(_ rule: RedshiftStandInRule, _ values: [String: String] = [:], at index: Int? = nil, detail: String? = nil,
                         hint: String? = nil, notices: [RedshiftStandInNotice] = []) {
        plan.action = .refuse(rule.refusal(values, position: index.flatMap(position), detail: detail, hint: hint, notices: notices, logText: logText))
    }

    /// Refuses the statement in the stand-in's own sentence: "The local Redshift stand-in doesn't support …".
    mutating func gap(_ what: String, rule: RedshiftStandInRule, at index: Int? = nil) {
        plan.action = .refuse(Rules.gap(what, rule: rule, position: index.flatMap(position), logText: logText))
    }

    /// A syntax error at token `index` (or at the end of the statement, past its last token), which refuses the whole
    /// text.
    func syntaxRefusal(at index: Int) -> RedshiftStandInRefusal {
        if index >= statement.count {
            return Rules.syntaxErrorAtEnd.refusal(position: endPosition, logText: logText)
        }
        return Rules.syntaxError.refusal(["token": statement.text(index)], position: position(index), logText: logText)
    }

    mutating func refuseSyntax(at index: Int) {
        plan.action = .refuseText(syntaxRefusal(at: index))
    }

    /// The 1-based character position of token `index` in the client's text.
    func position(_ index: Int) -> Int? {
        statement.position(index)
    }

    /// The position just past the statement's last token.
    var endPosition: Int {
        statement.tokens.characterPosition(ofByte: statement.byteRange.upperBound)
    }

    // MARK: PostgreSQL's own commands

    /// Kinds of object Redshift creates, alters or drops (https://docs.aws.amazon.com/redshift/latest/dg/c_SQL_commands.html).
    static let redshiftCreateKinds: Set<String> = [
        "DATABASE", "DATASHARE", "EXTERNAL", "FUNCTION", "GROUP", "IDENTITY", "LIBRARY", "MASKING", "MATERIALIZED", "MODEL", "PROCEDURE",
        "RLS", "ROLE", "SCHEMA", "TABLE", "TEMPLATE", "USER", "VIEW",
    ]
    static let redshiftAlterKinds: Set<String> = [
        "DATABASE", "DATASHARE", "DEFAULT", "EXTERNAL", "FUNCTION", "GROUP", "IDENTITY", "MASKING", "MATERIALIZED", "RLS", "ROLE", "PROCEDURE",
        "SCHEMA", "SYSTEM", "TABLE", "TEMPLATE", "USER",
    ]
    static let redshiftDropKinds: Set<String> = [
        "DATABASE", "DATASHARE", "EXTERNAL", "FUNCTION", "GROUP", "IDENTITY", "LIBRARY", "MASKING", "MODEL", "MATERIALIZED", "PROCEDURE",
        "RLS", "ROLE", "SCHEMA", "TABLE", "TEMPLATE", "USER", "VIEW",
    ]
    /// Kinds of object PostgreSQL 8.0 had and Redshift doesn't (https://docs.aws.amazon.com/redshift/latest/dg/c_unsupported-postgresql-features.html):
    /// commands for them are refused as not supported. Kinds PostgreSQL added later are syntax errors.
    static let postgres80Kinds: [String: String] = [
        "INDEX": "INDEX", "UNIQUE": "INDEX", "SEQUENCE": "SEQUENCE", "TRIGGER": "TRIGGER", "CONSTRAINT": "CONSTRAINT TRIGGER", "TYPE": "TYPE",
        "DOMAIN": "DOMAIN", "AGGREGATE": "AGGREGATE", "CAST": "CAST", "CONVERSION": "CONVERSION", "OPERATOR": "OPERATOR", "LANGUAGE": "LANGUAGE",
        "TRUSTED": "LANGUAGE", "PROCEDURAL": "LANGUAGE", "RULE": "RULE", "TABLESPACE": "TABLESPACE",
    ]
    /// The first words of Redshift's commands.
    static let redshiftCommands: Set<String> = [
        "ABORT", "ALTER", "ANALYZE", "ATTACH", "BEGIN", "CALL", "CANCEL", "CLOSE", "COMMENT", "COMMIT", "COPY", "CREATE", "DEALLOCATE",
        "DECLARE", "DELETE", "DESC", "DETACH", "DROP", "END", "EXECUTE", "EXPLAIN", "FETCH", "GRANT", "INSERT", "LOCK", "MERGE", "PREPARE",
        "REFRESH", "RESET", "REVOKE", "ROLLBACK", "SELECT", "SET", "SHOW", "START", "TRUNCATE", "UNLOAD", "UPDATE", "USE", "VACUUM", "WITH",
    ]
    /// PostgreSQL 8.0 commands Redshift doesn't have, refused as not supported.
    static let postgres80Commands: Set<String> = ["CLUSTER", "CHECKPOINT", "REINDEX", "LISTEN", "NOTIFY", "UNLISTEN", "LOAD", "MOVE", "SAVEPOINT", "RELEASE"]

    /// A refusal for a command that's PostgreSQL's and not Redshift's, and whether it refuses the whole text (a syntax
    /// error) rather than the statement when it runs.
    func postgresOnlyRefusal() -> (RedshiftStandInRefusal, Bool)? {
        func notSupported(_ command: String) -> (RedshiftStandInRefusal, Bool) {
            (Rules.postgresOnlyCommand.refusal(["command": command], position: position(0), logText: logText), false)
        }
        func syntax(_ index: Int) -> (RedshiftStandInRefusal, Bool) {
            (syntaxRefusal(at: index), true)
        }
        if statement.isPunctuation(0, "(") { return nil }
        let first = statement.keyword(0)
        switch first {
        case "CREATE", "ALTER", "DROP":
            var index = 1
            if first == "CREATE" {
                if statement.isWord(index, "OR"), statement.isWord(index + 1, "REPLACE") { index += 2 }
                if statement.isWord(index, "LOCAL") { index += 1 }
                if statement.isWord(index, "TEMP") || statement.isWord(index, "TEMPORARY") { index += 1 }
                if statement.isWord(index, "DEFAULT"), statement.isWord(index + 1, "CONVERSION") { index += 1 }
            }
            let kind = statement.keyword(index)
            let kinds = first == "CREATE" ? Self.redshiftCreateKinds : first == "ALTER" ? Self.redshiftAlterKinds : Self.redshiftDropKinds
            if kinds.contains(kind) {
                // Two-word kinds whose second word decides.
                if kind == "EXTERNAL" || kind == "MATERIALIZED" || kind == "IDENTITY" || kind == "MASKING" || kind == "RLS" {
                    let second = statement.keyword(index + 1)
                    let allowed: Set<String> = switch kind {
                    case "EXTERNAL": first == "DROP" ? ["VIEW", "SCHEMA", "TABLE"] : ["FUNCTION", "MODEL", "SCHEMA", "TABLE", "VIEW"]
                    case "MATERIALIZED": ["VIEW"]
                    case "IDENTITY": ["PROVIDER"]
                    default: ["POLICY"]
                    }
                    return allowed.contains(second) ? nil : syntax(index + 1)
                }
                if kind == "DEFAULT", first == "ALTER" {
                    return statement.isWord(index + 1, "PRIVILEGES") ? nil : syntax(index + 1)
                }
                return nil
            }
            if let name = Self.postgres80Kinds[kind] {
                return notSupported("\(first) \(name)")
            }
            return syntax(index)
        case "ROLLBACK":
            var index = 1
            if statement.isWord(index, "WORK") || statement.isWord(index, "TRANSACTION") { index += 1 }
            if statement.isWord(index, "TO") { return notSupported("ROLLBACK TO SAVEPOINT") }
            if statement.isWord(1, "PREPARED") { return syntax(1) }
            return nil
        case "COMMIT":
            return statement.isWord(1, "PREPARED") ? syntax(1) : nil
        case "PREPARE":
            return statement.isWord(1, "TRANSACTION") ? syntax(2) : nil
        case "SET":
            if statement.isWord(1, "CONSTRAINTS") { return notSupported("SET CONSTRAINTS") }
            if statement.isWord(1, "TRANSACTION") { return notSupported("SET TRANSACTION") }
            return nil
        case "EXPLAIN":
            if statement.isWord(1, "ANALYZE") || statement.isWord(1, "ANALYSE") { return notSupported("EXPLAIN ANALYZE") }
            if statement.isPunctuation(1, "(") { return syntax(1) }
            return nil
        case "REFRESH":
            if statement.isWord(1, "MATERIALIZED"), statement.isWord(2, "VIEW"), statement.isWord(3, "CONCURRENTLY") { return syntax(3) }
            return nil
        case "VALUES":
            // A VALUES list used as a constant table, on its own.
            return (Rules.postgresClause.refusal(["token": statement.text(0)], position: position(0), logText: logText), true)
        default:
            if Self.postgres80Commands.contains(first) { return notSupported(first) }
            if Self.redshiftCommands.contains(first) { return nil }
            return syntax(0)
        }
    }

    // MARK: Transactions

    mutating func planTransactionControl(_ first: String, context: inout RedshiftStandInRewriteContext) {
        if first == "START", !statement.isWord(1, "TRANSACTION") {
            refuseSyntax(at: 1)
            return
        }
        plan.apply(Rules.transactionControl)
        plan.apply(Rules.leaderNodeStatement)
        plan.isLeaderNodeOnly = true
        if first == "BEGIN" || first == "START" {
            context.inExplicitBlock = true
        } else {
            context.inExplicitBlock = false
            context.inFailedBlock = false
            context.hasWorkInTransaction = false
        }
    }

    /// The command name Redshift's 25001 error gives, for a statement that can't run inside a transaction block
    /// (https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html).
    func runAloneCommand() -> String? {
        switch statement.keyword(0) {
        case "VACUUM":
            return "VACUUM"
        case "CREATE":
            var index = 1
            if statement.isWord(index, "OR"), statement.isWord(index + 1, "REPLACE") { index += 2 }
            if statement.isWord(index, "DATABASE") { return "CREATE DATABASE" }
            if statement.isWord(index, "LIBRARY") { return "CREATE LIBRARY" }
            if statement.isWord(index, "EXTERNAL"), statement.isWord(index + 1, "TABLE") { return "CREATE EXTERNAL TABLE" }
            return nil
        case "DROP":
            if statement.isWord(1, "DATABASE") { return "DROP DATABASE" }
            if statement.isWord(1, "LIBRARY") { return "DROP LIBRARY" }
            return nil
        case "ALTER":
            guard statement.isWord(1, "TABLE"), let name = statement.qualifiedName(at: 2), statement.isWord(name.end, "APPEND") else { return nil }
            return "ALTER TABLE APPEND"
        default:
            return nil
        }
    }

    // MARK: TRUNCATE

    mutating func planTruncate(context: inout RedshiftStandInRewriteContext) {
        var index = 1
        if statement.isWord(index, "TABLE") { index += 1 }
        // ONLY is one of PostgreSQL 8.0's reserved words, which its TRUNCATE doesn't take.
        guard !statement.isWord(index, "ONLY"), let name = statement.qualifiedName(at: index) else {
            refuseSyntax(at: index)
            return
        }
        if name.end < statement.count {
            refuseSyntax(at: name.end)
            return
        }
        plan.apply(Rules.truncateForm)
        rewriteExpressions(context: context)
        // In a failed block the backend refuses it, as Redshift does, and nothing after it runs.
        guard case .forward = plan.action, !context.inFailedBlock else { return }
        if let refusal = otherDatabaseRefusal(name) {
            plan.action = .refuse(refusal)
            return
        }
        // A table other tables' foreign keys reference is emptied too.
        plan.action = .replace(Self.doBlock("PERFORM pg_standin.truncate(\(RedshiftStandInSQLText.dollarQuoted(backendRelationName(name))));"))
        plan.commandTag = "TRUNCATE TABLE"
        plan.apply(Rules.tableTruncate)
        plan.apply(Rules.truncateCommits)
        if context.inExplicitBlock || context.hasWorkInTransaction, !plan.hiddenBefore.contains("COMMIT") {
            plan.hiddenBefore.append("COMMIT")
        }
        context.inExplicitBlock = false
        if context.isMultiStatement, context.index + 1 < context.statementCount {
            context.commitPending = true
        }
    }

    // MARK: Everything else

    /// Statements the expression rules apply to: queries, data changes and DDL.
    mutating func planStatement(context: RedshiftStandInRewriteContext) {
        if let command = runAloneCommand() {
            if context.isInBlock {
                refuse(Rules.runAlone, ["command": command], at: 0)
                return
            }
            switch command {
            case "ALTER TABLE APPEND", "CREATE LIBRARY", "DROP LIBRARY":
                gap(command, rule: Rules.commandGap, at: 0)
                return
            default:
                break
            }
        }
        if statement.isWord(0, "USE") {
            gap("USE", rule: Rules.commandGap, at: 0)
            return
        }
        rewriteExpressions(context: context)
    }

    /// Runs the expression rules over the whole statement: rewrites, and what a query on the compute nodes refuses.
    mutating func rewriteExpressions(context: RedshiftStandInRewriteContext) {
        let first = statement.keyword(0)
        // User and group names keep the case they're quoted in.
        let keepsQuotedNames = first == "GRANT" || first == "REVOKE"
            || ((first == "CREATE" || first == "ALTER" || first == "DROP") && statement.isWord(1, oneOf: ["USER", "GROUP", "ROLE"]))
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText,
                                                 foldsQuotedNames: !keepsQuotedNames)
        pass.analyze()
        if let refusal = pass.textRefusal {
            plan.action = .refuseText(refusal)
            return
        }
        pass.rewriteStatement()
        if let refusal = pass.refusal {
            plan.action = .refuse(refusal)
            return
        }
        plan.edits = pass.edits
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        if pass.readsQueryLog {
            plan.readsQueryLog = true
            plan.apply(Rules.queryLogViews)
        }
        var query = 0
        while statement.isPunctuation(query, "(") { query += 1 }
        let isQuery = statement.isWord(query, "SELECT") || statement.isWord(query, "WITH")
        if (isQuery && !pass.readsComputeTables) || first == "EXPLAIN" {
            plan.isLeaderNodeOnly = true
            plan.apply(Rules.leaderNodeStatement)
        }
    }
}
