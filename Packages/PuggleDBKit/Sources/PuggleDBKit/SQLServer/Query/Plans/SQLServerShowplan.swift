import Foundation

/// SQL Server’s execution plans: asking for them, finding them in results, reading showplan XML into `RelationalPlan`s,
/// and opening and saving plan files.
///
/// An estimated plan (SET SHOWPLAN_XML) doesn’t run the batch; an actual plan (SET STATISTICS XML) runs it, and PuggleDB
/// always runs it inside a transaction it rolls back, so explaining changes nothing.
public enum SQLServerShowplan {
    /// The namespace every showplan document declares, whatever its version.
    public static let namespace = "http://schemas.microsoft.com/sqlserver/2004/07/showplan"

    /// The name of the column a showplan result set has.
    public static let resultColumnName = "Microsoft SQL Server 2005 XML Showplan"

    /// The file extension plans are saved with.
    public static let fileExtension = "sqlplan"

    /// What an actual plan’s view says about its run.
    public static let rolledBackNote = "The batch ran inside a transaction that was rolled back, so it changed nothing."

    /// What a console runs, each a batch of its own, before and after a run that includes its actual plan (Include
    /// Actual Plan): the batch runs for real, and its results hold a plan after each statement’s, which `documents(in:)`
    /// finds and `plan(fromDocuments:isActual:)` reads. Unlike `explain`, nothing is rolled back.
    public static let includeActualPlan = (before: ["SET STATISTICS XML ON"], after: ["SET STATISTICS XML OFF"])

    // MARK: Finding plans

    /// Whether text is a showplan document, so a result cell holding one can open as a plan.
    public static func isShowplan(_ text: String) -> Bool {
        let head = text.prefix(4096)
        return head.contains("<ShowPlanXML") && head.contains(namespace)
    }

    /// Whether a result set is a plan rather than rows: one column holding showplan documents, as STATISTICS XML and
    /// SHOWPLAN_XML send them.
    public static func isShowplanResult(_ result: RelationalResult) -> Bool {
        guard result.columns.count == 1 else { return false }
        if result.columns[0].name == resultColumnName { return true }
        return !result.rows.isEmpty && result.rows.allSatisfy { ($0.first ?? nil).map(isShowplan) ?? false }
    }

    /// The showplan documents in results, in order.
    public static func documents(in results: [RelationalResult]) -> [String] {
        results.filter(isShowplanResult).flatMap { $0.rows.compactMap { $0.first ?? nil } }.filter(isShowplan)
    }

    // MARK: Reading plans

    /// Reads one showplan document (a result cell, a plan file’s text, a Query Store or plan cache plan); it’s actual when
    /// it holds run-time counters. Throws a sentence for text that isn’t a plan.
    public static func plan(fromXML xml: String) throws -> RelationalPlan {
        try SQLServerShowplanReader.plan(documents: [xml], isActual: nil)
    }

    /// Reads several documents (one per batch for an estimated plan, one per statement for an actual one) into one plan
    /// with every statement, whose `source` is one document holding them all. Nil `isActual` decides from the documents.
    public static func plan(fromDocuments documents: [String], isActual: Bool? = nil) throws -> RelationalPlan {
        guard !documents.isEmpty else { throw SQLServerPlanError("There’s no plan: the server sent none.") }
        return try SQLServerShowplanReader.plan(documents: documents, isActual: isActual)
    }

    /// Reads a plan file’s bytes, in whatever encoding it was saved (UTF-8, or UTF-16 with or without a byte order mark,
    /// as plan files often are).
    public static func plan(fromFile data: Data) throws -> RelationalPlan {
        guard let text = text(ofFile: data) else { throw SQLServerPlanError("The file isn’t text: it can’t be a plan.") }
        return try plan(fromXML: text)
    }

    /// A plan file’s text: by its byte order mark, else UTF-16 when every other byte of its start is zero, else UTF-8.
    public static func text(ofFile data: Data) -> String? {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if bytes.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if bytes.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        if bytes.count == 4, bytes[0] == 0x3C, bytes[1] == 0, bytes[3] == 0 { return String(data: data, encoding: .utf16LittleEndian) }
        if bytes.count == 4, bytes[0] == 0, bytes[1] == 0x3C, bytes[2] == 0 { return String(data: data, encoding: .utf16BigEndian) }
        return String(data: data, encoding: .utf8)
    }

    /// A plan as a file other tools open: its XML in UTF-8 with a declaration that says so.
    public static func fileData(of plan: RelationalPlan) -> Data {
        Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n" + SQLServerShowplanReader.withoutDeclaration(plan.source)).utf8)
    }

    // MARK: Explaining

    /// What explaining a batch returned: its plan, and for an actual plan the batch’s own results and messages.
    public struct Explanation: Hashable, Sendable {
        /// The plan, with every statement of the batch.
        public var plan: RelationalPlan
        /// The batch’s result sets and counts, without the plans (an actual plan’s batch runs).
        public var results: [RelationalResult]
        /// Everything the server said, errors included.
        public var messages: [RelationalMessage]
        /// The batch ran inside a transaction that was rolled back (every actual plan).
        public var wasRolledBack: Bool

        /// What explaining a batch returned.
        public init(plan: RelationalPlan, results: [RelationalResult] = [], messages: [RelationalMessage] = [], wasRolledBack: Bool = false) {
            self.plan = plan
            self.results = results
            self.messages = messages
            self.wasRolledBack = wasRolledBack
        }
    }

    /// Explains one batch (no `GO` lines; explain a script batch by batch) on a connection the caller keeps, such as a
    /// console’s: runs `dialect.explainScript(for:analyze:)` in order and reads the plan. What puts the connection back
    /// (SHOWPLAN or STATISTICS XML off, the rollback) runs even when the batch fails. An estimated plan of a batch that
    /// fails throws a sentence that says why (`problem(with:sql:)`); an actual plan returns what ran, and throws only
    /// when no statement made a plan.
    public static func explain(_ sql: String, analyze: Bool, dialect: SQLServerDialect = SQLServerDialect(server: nil),
                               on connection: any RelationalConnection, options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> Explanation {
        let script = dialect.explainScript(for: sql, analyze: analyze)
        guard let batchIndex = script.firstIndex(of: sql) else { throw SQLServerPlanError("There’s nothing to explain.") }
        var collector = RelationalResultCollector()
        var failure: (any Error)?
        for (index, batch) in script.enumerated() {
            // After a failure, only what puts the connection back still runs.
            if failure != nil, index <= batchIndex { continue }
            do {
                var stepCollector = RelationalResultCollector()
                for try await event in connection.run(batch, parameters: [], options: index == batchIndex ? options : RelationalExecuteOptions()) {
                    stepCollector.add(event)
                    collector.add(event)
                }
                if index < batchIndex, let error = stepCollector.firstError {
                    failure = RelationalStatementError(error)
                }
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure, collector.results.isEmpty { throw failure }
        let results = collector.finish()
        let documents = documents(in: results)
        let messages = collector.messages
        if documents.isEmpty || (!analyze && messages.contains(where: \.isError)) {
            if let error = messages.first(where: \.isError) {
                throw SQLServerPlanError(problem(with: error, sql: sql) ?? error.message)
            }
            throw SQLServerPlanError(analyze ? "The batch made no plan: none of its statements has one." : "The server sent no plan for the batch.")
        }
        let plan = try plan(fromDocuments: documents, isActual: analyze)
        if !analyze, let problem = unplannedTemporaryTable(in: plan, sql: sql) { throw SQLServerPlanError(problem) }
        return Explanation(plan: plan, results: results.filter { !isShowplanResult($0) }, messages: messages, wasRolledBack: analyze)
    }

    /// A sentence for a failure explaining is known for, in place of the server’s: an estimated plan of a batch that uses
    /// a temporary table it makes itself (the plan doesn’t run the CREATE), and a missing SHOWPLAN permission. Nil for
    /// other failures.
    public static func problem(with message: RelationalMessage, sql: String) -> String? {
        switch message.number {
        case 208:
            guard let name = quoted(in: message.message), name.hasPrefix("#") else { return nil }
            guard temporaryTables(in: sql).contains(where: { $0.makes && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
            return temporaryTableSentence(name)
        case 262:
            let database = quoted(in: message.message).map { " in “\($0)”" } ?? ""
            return "Plans need the SHOWPLAN permission\(database). Ask the database’s owner to grant it."
        default:
            return nil
        }
    }

    /// Why an estimated plan of a batch that makes its own temporary table can’t show the statements that use it.
    static func temporaryTableSentence(_ name: String) -> String {
        "An estimated plan doesn’t run the batch, so \(name), which the batch makes itself, doesn’t exist yet. Show the actual plan "
            + "instead: it runs the batch inside a transaction that’s rolled back."
    }

    /// The statements that read or change data.
    private static let dataStatements: Set<String> = ["select", "insert", "update", "delete", "merge", "with"]

    /// The sentence for an estimated plan that couldn’t plan a statement using a temporary table the batch makes itself:
    /// the server, which doesn’t run the CREATE, sends that statement without operators or leaves it out (where older
    /// servers refuse the batch with error 208). Nil when every such statement has its plan.
    static func unplannedTemporaryTable(in plan: RelationalPlan, sql: String) -> String? {
        let made = temporaryTables(in: sql).filter(\.makes)
        guard !made.isEmpty else { return nil }
        func uses(_ text: String, _ name: String) -> Bool {
            let found = temporaryTables(in: text).filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            return found.contains { !$0.makes } && !found.contains { $0.makes }
        }
        let statements = TSQLStatements.statements(in: sql).map(\.text)
        for name in Set(made.map { $0.name.lowercased() }).sorted() {
            // The batch’s statements that read or change the table, and the plan’s.
            let written = statements.filter { statement in
                guard let first = SQLServerBuilderTokens.List(statement).word(0), dataStatements.contains(first) else { return false }
                return uses(statement, name)
            }
            guard !written.isEmpty else { continue }
            let planned = plan.statements.filter { dataStatements.contains($0.kind.lowercased()) && uses($0.text, name) }
            if planned.count < written.count || planned.contains(where: { $0.root == nil }) {
                return temporaryTableSentence(made.first { $0.name.lowercased() == name }?.name ?? name)
            }
        }
        return nil
    }

    /// The temporary tables a text names (`#parts`, `##shared`), in order, each with whether that place makes it:
    /// CREATE TABLE #name, or SELECT … INTO #name (not INSERT INTO or MERGE INTO, which use it).
    static func temporaryTables(in text: String) -> [(name: String, makes: Bool)] {
        let list = SQLServerBuilderTokens.List(text)
        var found: [(name: String, makes: Bool)] = []
        for position in 0..<list.count {
            guard let token = list.token(position), token.kind == .word else { continue }
            let name = list.source.text(of: token)
            guard name.hasPrefix("#") else { continue }
            let created = list.isWord(position - 1, "table") && list.isWord(position - 2, "create")
            let selectedInto = list.isWord(position - 1, "into") && !list.isWord(position - 2, "insert") && !list.isWord(position - 2, "merge")
            found.append((name, created || selectedInto))
        }
        return found
    }

    /// The first text between single quotes in a message.
    private static func quoted(in text: String) -> String? {
        guard let open = text.firstIndex(of: "'") else { return nil }
        let rest = text[text.index(after: open)...]
        guard let close = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<close])
    }

    // MARK: Missing indexes

    /// A script for a missing index, to open in a console: what the plan expects of it, then its CREATE INDEX, to run in
    /// its database.
    public static func missingIndexScript(_ index: RelationalMissingIndex) -> String {
        let table = [index.schema, index.table].filter { !$0.isEmpty }.joined(separator: ".")
        let impact = SQLServerShowplanReader.number(index.impact)
        return """
            /*
            A missing index on \(table) in \(index.database), which the plan expects to cut the statement’s cost by \(impact)%.
            It’s a hint from the optimizer: check the table’s indexes before you make it, since a similar one may serve.
            */
            \(index.createStatement)

            """
    }

    /// What an operator does, in a sentence, by its icon key (`RelationalPlanNode.symbol`).
    public static func description(ofSymbol symbol: String) -> String? {
        SQLServerPlanOperators.descriptions[symbol]
    }
}
