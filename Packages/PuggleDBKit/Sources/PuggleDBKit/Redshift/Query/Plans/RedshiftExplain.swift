import Foundation

/// Redshift's plans: estimated ones from EXPLAIN's text (`RedshiftPlanText`), actual ones from what Redshift recorded of
/// a run in its SYS views (`RedshiftActualPlan`), and plan files of PuggleDB's (Redshift has none of its own) holding
/// what Redshift gave, so a plan read back is built the way it was made.
///
/// A file is `{"redshiftPlan": 1, "isActual": true, "statements": [{"sql": …, "queryId": …, "elapsedMs": …, "explain":
/// [EXPLAIN's lines], "history": {SYS_QUERY_HISTORY's row}, "nodes": [SYS_QUERY_EXPLAIN's rows], "steps":
/// [SYS_QUERY_DETAIL's rows], "childTexts": [SYS_CHILD_QUERY_TEXT's rows], "summary": [SVL_QUERY_SUMMARY's rows],
/// "alerts": [STL_ALERT_EVENT_LOG's rows], "notes": [sentences]}]}`, each row by its columns' names. EXPLAIN's text, as a
/// console shows it or saved as a text file, opens as a plan too.
///
/// **Actual plans** run the statement on the caller's connection with the result cache off (a reused result runs
/// nothing), an INSERT, UPDATE, DELETE, MERGE or CREATE TABLE AS inside a transaction that's rolled back, and ask
/// `last_user_query_id()` for its query ID before and after it (a statement the leader node runs alone gets none). Redshift
/// records a run's plan and steps a moment after it ends, so they're read a few times with waits between
/// (`RedshiftPlanWaits`), fewer on Serverless, where every query is billed.
public enum RedshiftExplain {
    /// Plan files are JSON (PuggleDB's own).
    public static let fileExtension = "json"

    /// What an actual plan's views say about its run.
    public static let rolledBackNote = "The statement ran inside a transaction that was rolled back, so it changed nothing."

    /// Said with an actual plan of a statement the leader node ran alone.
    static let leaderOnlyNote = "Redshift ran the statement on the leader node alone, which keeps no figures of a run: this is its estimated plan."

    /// Said with an actual plan of a statement Redshift answered from its result cache.
    static let cachedNote = "Redshift answered the statement from its result cache, so it didn’t run: this is its estimated plan."

    /// Said with an actual plan whose run Redshift hadn't recorded in time.
    static func unrecordedNote(seconds: Int) -> String {
        "Redshift hadn’t recorded the run’s plan after \(seconds) \(seconds == 1 ? "second" : "seconds"): this is its estimated plan, with the "
            + "figures Redshift had recorded."
    }

    /// Said with an actual plan whose run Redshift had recorded only in part.
    static func partialNote(seconds: Int) -> String {
        "Redshift hadn’t recorded the whole run after \(seconds) \(seconds == 1 ? "second" : "seconds"), so some steps may be missing their figures."
    }

    /// The statements whose plans Redshift shows, by their first word: CREATE only as CREATE TABLE … AS.
    static let explainable: Set<String> = ["SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE"]

    /// The SQL that reads the result cache's setting, and turns it off and on.
    static let showResultCache = "SHOW enable_result_cache_for_session"
    static let resultCacheOff = "SET enable_result_cache_for_session TO off"
    static let resultCacheOn = "SET enable_result_cache_for_session TO on"

    /// The SQL that asks for the session's last query ID.
    static let lastQueryIDSQL = "SELECT last_user_query_id()"

    /// EXPLAIN of the statement. `analyze` changes nothing: an actual plan reads what Redshift recorded of a run once
    /// it has, which a script can't wait for (`explain(_:analyze:parameters:deployment:on:options:waits:)` does).
    public static func script(for sql: String, analyze: Bool) -> [String] {
        ["EXPLAIN " + withoutExplain(sql)]
    }

    /// The statement without a leading EXPLAIN (and its VERBOSE) or the semicolons after it.
    static func withoutExplain(_ sql: String) -> String {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let regex = try? NSRegularExpression(pattern: #"^EXPLAIN(?:\s+VERBOSE)?\s+"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return text }
        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The statement's first word in capitals, after spaces, comments and opening parentheses.
    static func firstWord(_ sql: String) -> String {
        let pattern = #"^(?:\s+|\(|--[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)*([A-Za-z_]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)),
              let range = Range(match.range(at: 1), in: sql) else { return "" }
        return sql[range].uppercased()
    }

    /// The statement's words outside parentheses, strings, quoted names and comments, in capitals.
    static func topLevelWords(_ sql: String) -> [String] {
        let text = RedshiftConditionText(sql, dialect: RedshiftDialect())
        var depth = 0
        var words: [String] = []
        for index in text.tokens.indices {
            if text.isMark(index, "(") {
                depth += 1
            } else if text.isMark(index, ")") {
                depth = max(0, depth - 1)
            } else if depth == 0, let word = text.word(at: index) {
                words.append(word.uppercased())
            }
        }
        return words
    }

    /// Whether Redshift shows the statement's plan: a query, an INSERT, UPDATE, DELETE or MERGE, or a CREATE [TEMP]
    /// TABLE … AS.
    static func isExplainable(_ statement: String) -> Bool {
        let word = firstWord(statement)
        guard explainable.contains(word) else { return false }
        guard word == "CREATE" else { return true }
        let words = topLevelWords(statement).drop { $0 == "CREATE" || $0 == "LOCAL" || $0 == "TEMP" || $0 == "TEMPORARY" }
        return words.first == "TABLE" && words.contains("AS")
    }

    /// Whether running the statement changes data: an INSERT, UPDATE, DELETE, MERGE or CREATE TABLE AS, or a query
    /// with SELECT … INTO.
    static func changesData(_ statement: String) -> Bool {
        let word = firstWord(statement)
        if ["INSERT", "UPDATE", "DELETE", "MERGE", "CREATE"].contains(word) { return true }
        return topLevelWords(statement).contains("INTO")
    }

    // MARK: Explaining on a connection

    /// What explaining a statement returned: its plan and, for an actual plan, the statement's own results.
    public struct Explanation: Hashable, Sendable {
        public var plan: RelationalPlan
        /// The statement's result sets and counts, for an actual plan.
        public var results: [RelationalResult]
        public var messages: [RelationalMessage]
        /// The statement changed data inside a transaction that was rolled back.
        public var wasRolledBack: Bool

        public init(plan: RelationalPlan, results: [RelationalResult] = [], messages: [RelationalMessage] = [], wasRolledBack: Bool = false) {
            self.plan = plan
            self.results = results
            self.messages = messages
            self.wasRolledBack = wasRolledBack
        }
    }

    /// Explains a statement on a connection the caller keeps, such as a console's: estimated (EXPLAIN), or actual
    /// (`analyze`: see the type's notes). `waits` are the reads' waits, the deployment's own when nil.
    ///
    /// Throws a sentence for a statement Redshift shows no plan of, for several statements, and for an actual plan that
    /// would change data inside the connection's open transaction (Redshift has no savepoints, so it can't take back only
    /// the statement); and the server's error for one it refuses.
    public static func explain(_ sql: String, analyze: Bool, parameters: [RelationalParameter] = [], deployment: RedshiftDeployment = .provisioned,
                               on connection: any RelationalConnection, options: RelationalExecuteOptions = RelationalExecuteOptions(),
                               waits: RedshiftPlanWaits? = nil) async throws -> Explanation {
        let statement = withoutExplain(sql)
        guard !statement.isEmpty else { throw RedshiftPlanError("There’s no statement to explain.") }
        guard RedshiftDialect().statements(in: statement).count <= 1 else {
            throw RedshiftPlanError("Redshift explains one statement at a time: select the one to explain.")
        }
        guard isExplainable(statement) else {
            let word = firstWord(statement)
            let what = word.isEmpty ? "this statement" : word == "CREATE" ? "other CREATE statements" : word
            throw RedshiftPlanError("Redshift shows the plans of queries and of INSERT, UPDATE, DELETE, MERGE and CREATE TABLE AS statements, not of \(what).")
        }
        guard analyze else {
            let results = try await connection.execute("EXPLAIN " + statement, parameters: parameters, options: RelationalExecuteOptions())
            return Explanation(plan: try plan(fromResults: results, statement: statement))
        }
        return try await actual(statement, parameters: parameters, deployment: deployment, on: connection, options: options,
                                waits: waits ?? .standard(for: deployment))
    }

    /// An actual plan: the statement runs, then what Redshift recorded of it is read.
    static func actual(_ statement: String, parameters: [RelationalParameter], deployment: RedshiftDeployment, on connection: any RelationalConnection,
                       options: RelationalExecuteOptions, waits: RedshiftPlanWaits) async throws -> Explanation {
        let changes = changesData(statement)
        let status = await connection.transactionStatus
        if status == .failed {
            throw RedshiftPlanError("The open transaction failed, so Redshift runs nothing more in it: roll it back first.")
        }
        if changes, status == .inTransaction {
            throw RedshiftPlanError("Commit or roll back the open transaction first: Redshift has no savepoints, so it can’t take back only the statement "
                + "an actual plan runs.")
        }
        let cacheWasOn = (try? await resultCacheIsOn(on: connection)) ?? false
        var began = false
        let results: [RelationalResult]
        let elapsed: Double?
        let queryID: Int64
        let before: Int64
        do {
            if cacheWasOn { _ = try await connection.execute(resultCacheOff) }
            before = try await lastQueryID(on: connection)
            if changes {
                _ = try await connection.execute("BEGIN")
                began = true
            }
            let clock = ContinuousClock()
            let start = clock.now
            results = try await connection.execute(statement, parameters: parameters, options: options)
            elapsed = milliseconds(clock.now - start)
            queryID = try await lastQueryID(on: connection)
        } catch {
            try? await finish(rollingBack: began, restoringCache: cacheWasOn, on: connection)
            throw error
        }
        try await finish(rollingBack: began, restoringCache: cacheWasOn, on: connection)
        var run = RedshiftPlanRun(sql: statement, queryID: queryID > 0 ? queryID : nil, elapsedMs: elapsed)
        if queryID <= 0 || queryID == before {
            run.queryID = nil
            run.explain = try await explainLines(statement, parameters: parameters, on: connection)
            run.notes = [leaderOnlyNote]
        } else {
            try await read(&run, queryID: queryID, deployment: deployment, insideTransaction: status != .idle, on: connection, waits: waits)
            if run.nodes.isEmpty { run.explain = try await explainLines(statement, parameters: parameters, on: connection) }
        }
        let plan = try plan(Source(isActual: true, statements: [run]))
        return Explanation(plan: plan, results: results.filter { $0.hasResultSet || $0.rowsAffected != nil }, wasRolledBack: changes)
    }

    /// Reads what Redshift recorded of a run, as often as `waits` allow until it's whole, then the child queries' text
    /// when there are several and, on a provisioned cluster outside a transaction of the caller's, the steps' summaries
    /// and alerts. Notes say what was missing.
    static func read(_ run: inout RedshiftPlanRun, queryID: Int64, deployment: RedshiftDeployment, insideTransaction: Bool,
                     on connection: any RelationalConnection, waits: RedshiftPlanWaits) async throws {
        var isComplete = false
        for delay in waits.delays {
            if delay > .zero { try await Task.sleep(for: delay) }
            let results = try await connection.execute(RedshiftActualPlan.readSQL(queryID: queryID))
            RedshiftActualPlan.take(results, into: &run)
            if RedshiftActualPlan.isComplete(run) {
                isComplete = true
                break
            }
        }
        if RedshiftActualPlan.isTrue(run.history?["result_cache_hit"]) {
            run.nodes = []
            run.steps = []
            run.notes.append(cachedNote)
            return
        }
        guard !run.nodes.isEmpty else {
            run.notes.append(unrecordedNote(seconds: waits.totalSeconds))
            return
        }
        if !isComplete { run.notes.append(partialNote(seconds: waits.totalSeconds)) }
        if Set(run.nodes.map(RedshiftActualPlan.child)).count > 1,
           let texts = try? await connection.query(RedshiftActualPlan.childTextSQL(queryID: queryID)) {
            run.childTexts = RedshiftPlanRun.rows(texts)
        }
        if deployment == .provisioned, !insideTransaction,
           let sets = (try? await connection.execute(RedshiftActualPlan.provisionedSQL(queryID: queryID)))?.filter(\.hasResultSet), sets.count >= 2 {
            run.summary = RedshiftPlanRun.rows(sets[0])
            run.alerts = RedshiftPlanRun.rows(sets[1])
        }
    }

    /// Whether the session's result cache is on, as SHOW gives it.
    static func resultCacheIsOn(on connection: any RelationalConnection) async throws -> Bool {
        let result = try await connection.query(showResultCache)
        let value = (result.rows.first?.first ?? nil)?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return !["off", "false", "0", "no"].contains(value)
    }

    /// The session's last query ID, as `last_user_query_id()` gives it: -1 before any.
    static func lastQueryID(on connection: any RelationalConnection) async throws -> Int64 {
        let result = try await connection.query(lastQueryIDSQL)
        return (result.rows.first?.first ?? nil).flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) } ?? -1
    }

    /// Rolls back the transaction the plan began and turns the result cache back on, in a task of its own, so a
    /// cancelled plan still does both. Throws the rollback's error.
    static func finish(rollingBack: Bool, restoringCache: Bool, on connection: any RelationalConnection) async throws {
        guard rollingBack || restoringCache else { return }
        let failure: (any Error)? = await Task {
            var failure: (any Error)?
            if rollingBack {
                do { _ = try await connection.execute("ROLLBACK") } catch { failure = error }
            }
            if restoringCache { _ = try? await connection.execute(resultCacheOn) }
            return failure
        }.value
        if let failure { throw failure }
    }

    /// EXPLAIN's lines for the statement.
    static func explainLines(_ statement: String, parameters: [RelationalParameter], on connection: any RelationalConnection) async throws -> [String] {
        let results = try await connection.execute("EXPLAIN " + statement, parameters: parameters, options: RelationalExecuteOptions())
        return planLines(in: results) ?? []
    }

    // MARK: Reading

    /// The plan in a script's or a console's results: EXPLAIN's rows, one line each.
    public static func plan(fromResults results: [RelationalResult], statement: String = "") throws -> RelationalPlan {
        guard let lines = planLines(in: results) else { throw RedshiftPlanError("Redshift gave no plan for the statement.") }
        return try plan(Source(isActual: false, statements: [RedshiftPlanRun(sql: statement, explain: lines)]))
    }

    /// EXPLAIN's lines among results: the last result set whose column is QUERY PLAN, else the last of one column that
    /// holds a plan node.
    static func planLines(in results: [RelationalResult]) -> [String]? {
        let sets = results.filter(\.hasResultSet)
        let named = sets.last { $0.columns.first?.name.uppercased() == "QUERY PLAN" }
        let found = named ?? sets.last { result in
            result.columns.count == 1 && result.rows.contains { row in
                (row.first ?? nil).map { $0.components(separatedBy: "\n").contains { RedshiftPlanText.nodeLine($0) != nil } } ?? false
            }
        }
        return found.map { $0.rows.compactMap { $0.first ?? nil } }
    }

    /// A plan document as text: PuggleDB's file, or EXPLAIN's text.
    public static func plan(fromText text: String) throws -> RelationalPlan {
        try plan(fromFile: Data(text.utf8))
    }

    /// Whether text is a plan document: PuggleDB's plan file, or EXPLAIN's text (a line of it is enough).
    public static func isPlanText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            return ((try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any])?["redshiftPlan"] != nil
        }
        return trimmed.components(separatedBy: .newlines).contains { RedshiftPlanText.nodeLine($0) != nil }
    }

    /// A plan file's plan: PuggleDB's file, or EXPLAIN's text.
    public static func plan(fromFile data: Data) throws -> RelationalPlan {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            guard object["redshiftPlan"] != nil else {
                throw RedshiftPlanError("The file isn’t a Redshift plan: its JSON isn’t a plan PuggleDB saved.")
            }
            let source: Source
            do {
                source = try JSONDecoder().decode(Source.self, from: data)
            } catch {
                throw RedshiftPlanError("The file isn’t a Redshift plan PuggleDB can read: its statements aren’t as PuggleDB saves them.")
            }
            return try plan(source)
        }
        guard let text = text(of: data), text.components(separatedBy: .newlines).contains(where: { RedshiftPlanText.nodeLine($0) != nil }) else {
            throw RedshiftPlanError("The file isn’t a Redshift plan: it holds neither a plan PuggleDB saved nor EXPLAIN’s text.")
        }
        return try plan(Source(isActual: false, statements: [RedshiftPlanRun(sql: "", explain: text.components(separatedBy: .newlines))]))
    }

    /// A text file's text: UTF-8 or UTF-16 (by its byte order mark), else Latin-1, without the mark.
    static func text(of data: Data) -> String? {
        let bytes = [UInt8](data.prefix(3))
        let text: String?
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else {
            text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        }
        return text.map { $0.hasPrefix("\u{FEFF}") ? String($0.dropFirst()) : $0 }
    }

    /// The file a plan is saved as: what Redshift gave for it, as the plan keeps it.
    public static func fileData(of plan: RelationalPlan) -> Data {
        Data(plan.source.utf8)
    }

    /// The plan as Redshift wrote it, for its Source tab: EXPLAIN's text, or the plan the SYS views kept of a run (each
    /// child query's under a line of its own), with a line before each statement when there are several.
    public static func readableSource(of plan: RelationalPlan) -> String {
        guard let source = try? JSONDecoder().decode(Source.self, from: Data(plan.source.utf8)) else { return plan.source }
        let several = source.statements.count > 1
        return source.statements.enumerated().map { index, run in
            ((several ? ["-- Statement \(index + 1)"] : []) + readableLines(run)).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// One statement's plan as text.
    static func readableLines(_ run: RedshiftPlanRun) -> [String] {
        let children = Array(Set(run.nodes.map(RedshiftActualPlan.child))).sorted()
        guard !children.isEmpty else { return run.explain ?? [] }
        var lines: [String] = []
        for child in children {
            if children.count > 1 { lines.append("-- Child query \(child)") }
            for row in run.nodes where RedshiftActualPlan.child(row) == child {
                let node = row["plan_node"] ?? ""
                lines.append(node)
                let expanded = RedshiftPlanText.expandingTabs(node)
                let indent = expanded.prefix { $0 == " " }.count + (expanded.trimmingCharacters(in: .whitespaces).hasPrefix("->") ? 6 : 2)
                for info in (row["plan_info"] ?? "").components(separatedBy: "\n") where !info.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.append(String(repeating: " ", count: indent) + info.trimmingCharacters(in: .whitespaces))
                }
            }
        }
        return lines
    }

    /// A line about an operation, by its icon key ("seqScan").
    public static func description(ofSymbol symbol: String) -> String? {
        descriptions[symbol]
    }

    static let descriptions: [String: String] = [
        "seqScan": "Reads a table, skipping the blocks whose sort key values its filters rule out.",
        "s3Scan": "Redshift Spectrum reads an external table’s files in Amazon S3.",
        "s3QueryScan": "Redshift Spectrum reads an external table’s files in Amazon S3 and filters, groups or aggregates their rows there.",
        "s3Aggregate": "Redshift Spectrum groups or aggregates an external table’s rows before they reach the cluster.",
        "partitionInfo": "Reads an external table’s partitions, so the scan skips those its filters rule out.",
        "partitionLoop": "Runs its input once for each partition of an external table.",
        "secureScan": "Reads a table through its row-level security policies or AWS Lake Formation’s permissions.",
        "federatedScan": "Reads a table of another database through a federated query.",
        "subqueryScan": "Reads a subquery’s rows, or the rows of one input of a UNION.",
        "hashJoin": "Joins two inputs by hashing one (usually the smaller) and looking up each row of the other in it.",
        "mergeJoin": "Joins two inputs already sorted and distributed on the join columns, without hashing either.",
        "nestedLoop": "Joins every row of one input with every row of the other: the slowest join, usually a join without a condition.",
        "spatialJoin": "Joins rows by a spatial condition.",
        "hash": "Builds a hash table of its input’s rows, for a hash join.",
        "aggregate": "Computes aggregates over all its rows, without grouping.",
        "hashAggregate": "Groups rows and computes aggregates, in a hash table.",
        "groupAggregate": "Groups rows already sorted by the grouping columns and computes aggregates.",
        "sort": "Orders rows, for ORDER BY, a merge or a UNION.",
        "merge": "Puts the sorted rows each slice sends together, in order.",
        "network": "Sends rows between the compute nodes, or to the leader node.",
        "limit": "Keeps the first rows.",
        "unique": "Leaves out duplicate rows, for DISTINCT or UNION.",
        "append": "Puts its inputs’ rows together, for UNION ALL.",
        "setOperation": "Keeps the rows its inputs share, or the rows of one that the other lacks (INTERSECT and EXCEPT).",
        "window": "Computes window functions.",
        "result": "Computes values without reading a table.",
        "materialize": "Keeps its input’s rows, to read them more than once.",
        "subplan": "A subquery run for the rows of the operation above it.",
    ]

    // MARK: Building

    /// What Redshift gave for a plan's statements, as a file keeps it.
    struct Source: Codable {
        var redshiftPlan = 1
        var isActual: Bool
        var statements: [RedshiftPlanRun]

        init(isActual: Bool, statements: [RedshiftPlanRun]) {
            self.isActual = isActual
            self.statements = statements
        }

        var json: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    /// The plan of what Redshift gave: each run's statements from its SYS rows, or from EXPLAIN's lines. It's an actual
    /// plan when a run's plan came from the SYS views.
    static func plan(_ source: Source) throws -> RelationalPlan {
        var statements: [RelationalPlanStatement] = []
        for run in source.statements {
            if source.isActual {
                statements += RedshiftActualPlan.statements(run, firstID: statements.count + 1)
            } else {
                statements += RedshiftPlanText.statements(fromLines: run.explain ?? [], sql: run.sql, firstID: statements.count + 1,
                                                          warnings: run.notes.map { RelationalPlanWarning(kind: "note", message: $0) })
            }
        }
        guard statements.contains(where: { $0.root != nil }) else { throw RedshiftPlanError("Redshift gave no plan for the statement.") }
        let isActual = source.isActual && source.statements.contains { !$0.nodes.isEmpty }
        return RelationalPlan(statements: statements, isActual: isActual, source: source.json, sourceFormat: .json)
    }

    static func milliseconds(_ duration: Duration) -> Double? {
        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return ms > 0 ? ms : nil
    }
}

/// Why a plan couldn't be read or made, in a sentence.
public struct RedshiftPlanError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}
