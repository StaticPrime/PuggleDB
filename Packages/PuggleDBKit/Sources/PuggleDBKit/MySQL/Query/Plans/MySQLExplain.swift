import Foundation

/// MySQL’s execution plans: asking for them, finding them in results, reading every form EXPLAIN gives into
/// `RelationalPlan`s, and opening and saving plan files.
///
/// An estimated plan (`EXPLAIN FORMAT=JSON`) doesn’t run the statement. An actual plan (`EXPLAIN ANALYZE`, MySQL 8.0.18 and
/// later) runs it, so PuggleDB always runs it inside a transaction it rolls back, or, when the connection already has a
/// transaction open, after a savepoint it rolls back to: explaining changes nothing (in tables that take part in
/// transactions, as every InnoDB table does).
public enum MySQLExplain {
    /// The name of the column an EXPLAIN result in JSON or tree form has.
    public static let resultColumnName = "EXPLAIN"

    /// The file extension plans are saved with: a JSON plan as MySQL wrote it, and a tree as `{"EXPLAIN": "…"}`.
    public static let fileExtension = "json"

    /// What an actual plan’s view says about its run.
    public static let rolledBackNote = "The statement ran inside a transaction that was rolled back (in the console’s own, to a savepoint before it), so it changed "
        + "nothing (tables that don’t take part in transactions, such as MyISAM ones, can’t be rolled back)."

    /// The savepoint an actual plan rolls back to when the connection already has a transaction open.
    static let savepoint = "puggledb_explain"

    /// The user variable that holds the session’s JSON format version while a version-2 plan is made.
    static let formatVariable = "@puggledb_explain_format"

    // MARK: Finding plans

    /// Whether text is a MySQL plan: EXPLAIN’s JSON in either version (or a saved plan file), or the tree EXPLAIN ANALYZE
    /// and FORMAT=TREE print.
    public static func isPlanText(_ text: String) -> Bool {
        // A version-2 plan starts with the rewritten query, which can be long, so the markers are looked for further in.
        let head = text.prefix(65_536).trimmingCharacters(in: .whitespacesAndNewlines)
        if MySQLPlanTree.isTree(head) { return true }
        guard head.hasPrefix("{") else { return false }
        if head.contains("\"query_block\""), head.contains("\"select_id\"") || head.contains("\"union_result\"") { return true }
        if head.contains("\"operation\""), head.contains("\"access_type\"") || head.contains("\"estimated_total_cost\"") { return true }
        let wrapper = head.dropFirst().drop { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }
        return wrapper.hasPrefix("\"" + resultColumnName + "\"")
    }

    /// Whether a result set with these columns is a plan rather than rows: one column named EXPLAIN (JSON and tree
    /// forms), or the traditional EXPLAIN’s columns.
    public static func isPlanColumns(_ columns: [RelationalColumn]) -> Bool {
        if columns.count == 1, columns[0].name.caseInsensitiveCompare(resultColumnName) == .orderedSame { return true }
        return MySQLPlanTable.isTable(columns.map(\.name))
    }

    /// Whether a result is a plan: EXPLAIN’s columns and at least one row.
    public static func isPlanResult(_ result: RelationalResult) -> Bool {
        (isPlanColumns(result.columns) && !result.rows.isEmpty) || MariaDBExplain.isAnalyzeResult(result)
    }

    // MARK: Reading plans

    /// Reads one plan as text: EXPLAIN’s JSON in either version, a saved plan file’s text, or a tree. It’s actual when it
    /// says what happened (EXPLAIN ANALYZE). Throws a sentence for text that isn’t a plan. On MariaDB (`server`), as
    /// `MariaDBExplain.plan(fromText:statement:)` reads it.
    public static func plan(fromText text: String, statement: String = "", server: MySQLServerInfo? = nil) throws -> RelationalPlan {
        if let server, server.isMariaDB { return try MariaDBExplain.plan(fromText: text, statement: statement) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("<not executable by iterator executor>") {
            let kind = kind(of: statement)
            throw MySQLPlanError("MySQL can’t make an actual plan of this \(kind.isEmpty ? "statement" : kind): EXPLAIN ANALYZE runs only what its "
                + "iterator executor runs, and on this server that leaves it out. Use Explain instead, which doesn’t run the statement.")
        }
        if MySQLPlanTree.isTree(trimmed) { return try MySQLPlanTree.plan(fromText: trimmed, statement: statement, kind: kind(of: statement)) }
        if trimmed.hasPrefix("{") {
            let value: RelationalJSONValue
            do {
                value = try RelationalJSONParser.parse(trimmed)
            } catch {
                throw MySQLPlanError("The plan’s JSON doesn’t read: \(error.message) at line \(error.line), column \(error.column).")
            }
            if let inner = value.planMember(resultColumnName)?.columnText, value.planMember("query_block") == nil {
                return try plan(fromText: inner, statement: statement)
            }
            if MariaDBPlanJSON.isMariaDB(value) { return try MariaDBPlanJSON.plan(from: value, source: text, statement: statement, kind: kind(of: statement)) }
            if MySQLPlanJSON.isVersion1(value) { return try MySQLPlanJSON.plan(from: value, source: text, statement: statement, kind: kind(of: statement)) }
            if MySQLPlanJSONV2.isVersion2(value) { return try MySQLPlanJSONV2.plan(from: value, source: text, statement: statement, kind: kind(of: statement)) }
            throw MySQLPlanError("This JSON isn’t a MySQL plan: it has no query block or operation.")
        }
        // A saved traditional EXPLAIN: columns, then rows, separated by tabs.
        let lines = trimmed.split(whereSeparator: \.isNewline).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        if let columns = lines.first, MySQLPlanTable.isTable(columns) {
            let rows = lines.dropFirst().map { $0.map { $0 == "NULL" ? nil : $0 } as RelationalRow }
            return try MySQLPlanTable.plan(columns: columns, rows: rows, statement: statement)
        }
        throw MySQLPlanError("This isn’t a MySQL plan: it isn’t EXPLAIN’s JSON or the tree EXPLAIN ANALYZE prints.")
    }

    /// Reads a plan file’s bytes (UTF-8, with a byte order mark or not, or UTF-16 with one), as `plan(fromText:)` reads
    /// its text.
    public static func plan(fromFile data: Data, server: MySQLServerInfo? = nil) throws -> RelationalPlan {
        let bytes = [UInt8](data.prefix(3))
        let text: String?
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            text = String(data: data.dropFirst(3), encoding: .utf8)
        } else if bytes.starts(with: [0xFF, 0xFE]) {
            text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        } else if bytes.starts(with: [0xFE, 0xFF]) {
            text = String(data: data.dropFirst(2), encoding: .utf16BigEndian)
        } else {
            text = String(data: data, encoding: .utf8)
        }
        guard let text else { throw MySQLPlanError("The file isn’t text: it can’t be a plan.") }
        return try plan(fromText: text, server: server)
    }

    /// A plan as a file of its own (`fileExtension`): a JSON plan’s JSON as MySQL wrote it, and a tree or table as a
    /// JSON object holding its text under `EXPLAIN`, the name of the column MySQL returns it in.
    public static func fileData(of plan: RelationalPlan) -> Data {
        if plan.sourceFormat == .json { return Data(plan.source.utf8) }
        let wrapper = RelationalJSONValue.object([RelationalJSONMember(key: resultColumnName, value: .string(plan.source))])
        return Data(RelationalJSONWriter.bytes(wrapper, pretty: true)) + Data("\n".utf8)
    }

    /// The plan as the server sent it, laid out for reading: JSON indented, a tree as it is.
    public static func readableSource(of plan: RelationalPlan) -> String {
        guard plan.sourceFormat == .json, let value = try? RelationalJSONParser.parse(plan.source) else { return plan.source }
        return String(decoding: RelationalJSONWriter.bytes(value, pretty: true), as: UTF8.self)
    }

    /// The plan in the results of running `MySQLDialect.explainScript` (or an EXPLAIN a console ran): the EXPLAIN result
    /// read into a plan, with the query as the optimizer rewrote it and the warnings `SHOW WARNINGS` returned. Throws a
    /// sentence when the results hold no plan. The plan’s text is read as `plan(fromText:)` reads it.
    public static func plan(fromResults results: [RelationalResult], isActual: Bool, statement: String = "", server: MySQLServerInfo? = nil) throws -> RelationalPlan {
        guard let result = results.first(where: isPlanResult) else { throw MySQLPlanError("There’s no plan: the server sent none.") }
        var plan: RelationalPlan
        if result.columns.count == 1, let text = result.rows.first?.first ?? nil {
            plan = try self.plan(fromText: text, statement: statement, server: server)
        } else {
            plan = try MySQLPlanTable.plan(columns: result.columns.map(\.name), rows: result.rows, statement: statement)
        }
        let warnings = results.filter { isWarningsResult($0) }.flatMap { warningRows($0) }
        apply(warnings, to: &plan)
        if isActual { plan.isActual = true }
        return plan
    }

    /// Whether a result is what SHOW WARNINGS returns: Level, Code and Message.
    static func isWarningsResult(_ result: RelationalResult) -> Bool {
        result.columns.map { $0.name.lowercased() } == ["level", "code", "message"]
    }

    /// SHOW WARNINGS’ rows as messages.
    static func warningRows(_ result: RelationalResult) -> [RelationalMessage] {
        result.rows.map { row in
            let level = (row.first ?? nil)?.lowercased() ?? "warning"
            let code = row.count > 1 ? row[1] ?? "" : ""
            let severity: RelationalMessage.Severity = level == "error" ? .error : level == "note" ? .notice : .warning
            return RelationalMessage(severity: severity, code: code, number: Int(code), message: row.count > 2 ? row[2] ?? "" : "")
        }
    }

    /// Puts what SHOW WARNINGS said into the plan’s statement: the rewritten query (note 1003) as a property, the
    /// warnings as the statement’s warnings, and other notes as notes.
    static func apply(_ messages: [RelationalMessage], to plan: inout RelationalPlan) {
        guard !messages.isEmpty, !plan.statements.isEmpty else { return }
        var statement = plan.statements[0]
        var notes: [RelationalPlanProperty] = []
        for message in messages {
            if message.number == 1003 {
                if !statement.properties.contains(where: { $0.name == "Rewritten query" }) {
                    statement.properties.append(RelationalPlanProperty(name: "Rewritten query", value: message.message))
                }
                if statement.text.isEmpty { statement.text = message.message }
            } else if message.severity == .notice || message.severity == .info {
                notes.append(RelationalPlanProperty(name: "Note \(message.code)", value: message.message))
            } else {
                statement.warnings.append(RelationalPlanWarning(kind: "Warning \(message.code)", message: message.message))
            }
        }
        if !notes.isEmpty { statement.properties.append(RelationalPlanProperty(name: "Notes", children: notes)) }
        plan.statements[0] = statement
    }

    // MARK: Statements

    /// A statement to explain: its text without a typed EXPLAIN in front, whether that EXPLAIN asked for ANALYZE, and
    /// what kind of statement it is.
    struct Request {
        /// The statement itself, without a trailing semicolon or a typed EXPLAIN.
        var statement: String
        /// A typed `EXPLAIN ANALYZE` asked for an actual plan.
        var analyze: Bool
        /// The statement’s kind in capitals: “SELECT”, “UPDATE”.
        var kind: String

        /// The kinds of statement EXPLAIN takes.
        static let explainable: Set<String> = ["SELECT", "TABLE", "VALUES", "INSERT", "REPLACE", "UPDATE", "DELETE"]

        /// The request for `sql`, which throws a sentence for a statement EXPLAIN doesn’t take.
        init(_ sql: String) throws {
            var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
            var analyze = false
            let list = MySQLBuilderTokens.List(text)
            if let first = list.word(0), ["explain", "describe", "desc"].contains(first) {
                var position = 1
                while position < list.count {
                    if list.isWord(position, "analyze") {
                        analyze = true
                        position += 1
                    } else if list.isWord(position, "format"), list.isMark(position + 1, "=") {
                        position += 3
                    } else {
                        break
                    }
                }
                guard let start = list.token(position) else { throw MySQLPlanError("There’s nothing to explain.") }
                text = list.source.text(NSRange(location: start.range.location, length: list.source.text.length - start.range.location))
            }
            guard !text.isEmpty else { throw MySQLPlanError("There’s nothing to explain.") }
            let kind = MySQLExplain.kind(of: text)
            guard Self.explainable.contains(kind) else {
                let word = kind.isEmpty ? "This statement" : kind
                throw MySQLPlanError("MySQL explains SELECT, TABLE, INSERT, REPLACE, UPDATE and DELETE statements, so \(word) has no plan.")
            }
            statement = text
            self.analyze = analyze
            self.kind = kind
        }
    }

    /// A statement’s kind in capitals, from its first word (skipping comments and opening parentheses), or for WITH, the
    /// statement its common table expressions lead to: “SELECT”, “UPDATE”; "" when it has no words.
    static func kind(of sql: String) -> String {
        let list = MySQLBuilderTokens.List(sql)
        var position = 0
        while list.isMark(position, "(") { position += 1 }
        guard let first = list.word(position) else { return "" }
        guard first == "with" else { return first.uppercased() }
        var depth = 0
        for index in (position + 1)..<max(list.count, position + 1) {
            if list.isMark(index, "(") { depth += 1 }
            if list.isMark(index, ")") { depth -= 1 }
            if depth == 0, let word = list.word(index), ["select", "update", "delete", "insert", "replace", "table", "values"].contains(word) {
                return word.uppercased()
            }
        }
        return "SELECT"
    }

    /// What explaining runs, in its parts: what sets the connection up, the EXPLAIN, the SHOW WARNINGS after it, and what
    /// puts the connection back.
    struct Script {
        var setup: [String]
        var explain: String
        var warnings: String
        var restore: [String]

        /// Every statement, in order.
        var statements: [String] { setup + [explain, warnings] + restore }
    }

    /// The statements that explain `sql` (the dialect’s `explainScript`): see `script(for:analyze:server:inTransaction:)`.
    static func script(for sql: String, analyze: Bool, server: MySQLServerInfo?, inTransaction: Bool) -> [String] {
        let request = server?.isMariaDB == true ? try? MariaDBExplain.request(sql) : try? Request(sql)
        return parts(for: request?.statement ?? sql.trimmingCharacters(in: .whitespacesAndNewlines), analyze: analyze || (request?.analyze ?? false),
                     server: server, inTransaction: inTransaction).statements
    }

    /// The statements that explain a statement. Estimated: `EXPLAIN FORMAT=JSON`, in version 2 on MySQL 8.3 and later
    /// (the session’s version kept in a user variable and put back after), then `SHOW WARNINGS`. Actual: `EXPLAIN ANALYZE`
    /// and `SHOW WARNINGS` inside `START TRANSACTION` … `ROLLBACK`, or with a transaction open, after
    /// `SAVEPOINT puggledb_explain`, rolled back to and released after.
    static func parts(for statement: String, analyze: Bool, server: MySQLServerInfo?, inTransaction: Bool) -> Script {
        if server?.isMariaDB == true {
            let explain = MariaDBExplain.statement(statement, analyze: analyze)
            if !analyze { return Script(setup: [], explain: explain, warnings: "SHOW WARNINGS", restore: []) }
            if inTransaction {
                return Script(setup: ["SAVEPOINT " + savepoint], explain: explain, warnings: "SHOW WARNINGS",
                              restore: ["ROLLBACK TO SAVEPOINT " + savepoint, "RELEASE SAVEPOINT " + savepoint])
            }
            return Script(setup: ["START TRANSACTION"], explain: explain, warnings: "SHOW WARNINGS", restore: ["ROLLBACK"])
        }
        if analyze {
            if inTransaction {
                return Script(setup: ["SAVEPOINT " + savepoint], explain: "EXPLAIN ANALYZE " + statement, warnings: "SHOW WARNINGS",
                              restore: ["ROLLBACK TO SAVEPOINT " + savepoint, "RELEASE SAVEPOINT " + savepoint])
            }
            return Script(setup: ["START TRANSACTION"], explain: "EXPLAIN ANALYZE " + statement, warnings: "SHOW WARNINGS", restore: ["ROLLBACK"])
        }
        guard server?.supportsJSONExplainV2 == true else {
            return Script(setup: [], explain: "EXPLAIN FORMAT=JSON " + statement, warnings: "SHOW WARNINGS", restore: [])
        }
        return Script(setup: ["SET \(formatVariable) = @@SESSION.explain_json_format_version, @@SESSION.explain_json_format_version = 2"],
                      explain: "EXPLAIN FORMAT=JSON " + statement, warnings: "SHOW WARNINGS",
                      restore: ["SET @@SESSION.explain_json_format_version = \(formatVariable), \(formatVariable) = NULL"])
    }

    // MARK: Explaining

    /// What explaining a statement returned: its plan, and everything the server said.
    public struct Explanation: Hashable, Sendable {
        /// The plan.
        public var plan: RelationalPlan
        /// The statement’s own results: none, since EXPLAIN returns only the plan.
        public var results: [RelationalResult]
        /// Everything the server said, errors and SHOW WARNINGS’ rows included.
        public var messages: [RelationalMessage]
        /// The statement ran inside a transaction (or after a savepoint) that was rolled back: every actual plan.
        public var wasRolledBack: Bool

        /// What explaining a statement returned.
        public init(plan: RelationalPlan, results: [RelationalResult] = [], messages: [RelationalMessage] = [], wasRolledBack: Bool = false) {
            self.plan = plan
            self.results = results
            self.messages = messages
            self.wasRolledBack = wasRolledBack
        }
    }

    /// Explains one statement on a connection the caller keeps, such as a console’s, running the statements in order and
    /// reading the plan. An actual plan (`analyze`, or an `EXPLAIN ANALYZE` typed before the statement) runs the statement
    /// inside a transaction that’s rolled back, or after a savepoint when the connection has a transaction open, so a write
    /// changes nothing; what puts the connection back runs even when the statement fails. A statement EXPLAIN doesn’t take, an actual plan on a server older than 8.0.18, and an actual plan on a connection
    /// whose transaction failed are refused with a sentence before anything is sent; a statement that fails throws the
    /// server’s message, worded where it’s known.
    public static func explain(_ sql: String, analyze: Bool, dialect: MySQLDialect = MySQLDialect(server: nil), on connection: any RelationalConnection,
                               options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> Explanation {
        let mariaDB = dialect.server?.isMariaDB == true
        let request = try mariaDB ? MariaDBExplain.request(sql) : Request(sql)
        let actual = analyze || request.analyze
        var inTransaction = false
        if actual {
            if let server = dialect.server, !server.supportsExplainAnalyze, !mariaDB {
                throw MySQLPlanError("Explain Analyze needs MySQL 8.0.18 or later, and this server is \(server.serverDescription). Use Explain instead, "
                    + "which doesn’t run the statement.")
            }
            switch await connection.transactionStatus {
            case .failed:
                throw MySQLPlanError("The connection’s transaction failed, so an actual plan can’t run inside it. Roll the transaction back first.")
            case .inTransaction:
                inTransaction = true
            case .idle:
                break
            }
        }
        let script = parts(for: request.statement, analyze: actual, server: dialect.server, inTransaction: inTransaction)
        var collector = RelationalResultCollector()
        var failure: (any Error)?
        var explained = false
        // What sets up; after a failure, only what puts the connection back still runs.
        for statement in script.setup where failure == nil {
            failure = await run(statement, on: connection, options: RelationalExecuteOptions(), into: &collector)
        }
        if failure == nil {
            failure = await run(script.explain, on: connection, options: options, into: &collector)
            explained = failure == nil
            if explained { _ = await run(script.warnings, on: connection, options: RelationalExecuteOptions(), into: &collector) }
        }
        var restoreFailure: (any Error)?
        for statement in script.restore {
            if let error = await run(statement, on: connection, options: RelationalExecuteOptions(), into: &collector), restoreFailure == nil {
                restoreFailure = error
            }
        }
        let results = collector.finish()
        var messages = collector.messages + results.filter(isWarningsResult).flatMap(warningRows)
        if let failure {
            if let statementError = failure as? any RelationalServerError,
               let sentence = mariaDB ? MariaDBExplain.problem(with: statementError.serverMessage) : problem(with: statementError.serverMessage, statement: request) {
                throw MySQLPlanError(sentence)
            }
            throw failure
        }
        var plan = try self.plan(fromResults: results, isActual: actual, statement: request.statement, server: dialect.server)
        if plan.statements.first?.kind.isEmpty ?? false { plan.statements[0].kind = request.kind }
        if actual, restoreFailure != nil {
            messages.append(RelationalMessage(severity: .warning, message: "The plan was made, but rolling back afterwards failed, so the server may have "
                + "rolled back the whole transaction already. Check the connection’s transaction before going on."))
        }
        return Explanation(plan: plan, results: [], messages: messages, wasRolledBack: actual && restoreFailure == nil)
    }

    /// Runs one statement into the collector; returns its failure (a thrown error, or the server’s first error message).
    private static func run(_ statement: String, on connection: any RelationalConnection, options: RelationalExecuteOptions,
                            into collector: inout RelationalResultCollector) async -> (any Error)? {
        var step = RelationalResultCollector()
        do {
            for try await event in connection.run(statement, parameters: [], options: options) {
                step.add(event)
                collector.add(event)
            }
        } catch {
            return error
        }
        return step.firstError.map { RelationalStatementError($0) }
    }

    /// A sentence for a failure explaining is known for, in place of the server’s: a statement EXPLAIN ANALYZE doesn’t take
    /// (1235), and a missing privilege (1142, 1143, 1227). Nil for other failures.
    static func problem(with message: RelationalMessage, statement: Request) -> String? {
        switch message.number {
        case 1235:
            return "MySQL can’t make an actual plan of this \(statement.kind): EXPLAIN ANALYZE takes SELECT and TABLE statements, and UPDATE and DELETE "
                + "statements that name several tables. Use Explain instead, which doesn’t run the statement."
        case 1142, 1143, 1227:
            return "Explaining a statement needs the privileges running it needs: " + message.message
        default:
            return nil
        }
    }

    /// What a step does, in a sentence, by its icon key (`RelationalPlanNode.symbol`); on MariaDB (`server`), about
    /// MariaDB.
    public static func description(ofSymbol symbol: String, server: MySQLServerInfo? = nil) -> String? {
        if let server, server.isMariaDB { return MariaDBPlanJSON.description(ofSymbol: symbol) }
        return MySQLPlanSteps.descriptions[symbol]
    }
}

/// Why a MySQL plan couldn’t be made or read, in a sentence.
public struct MySQLPlanError: LocalizedError, Hashable, Sendable {
    /// The sentence that says what’s wrong.
    public var message: String

    /// An error that says `message`.
    public init(_ message: String) {
        self.message = message
    }

    /// The sentence, as errors show it.
    public var errorDescription: String? { message }
}
