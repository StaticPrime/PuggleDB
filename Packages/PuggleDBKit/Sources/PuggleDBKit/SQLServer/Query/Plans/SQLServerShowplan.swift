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
    public static let rolledBackNote = "The batch ran inside a transaction that was rolled back (in the console’s own, to a savepoint before it), so it "
        + "changed nothing."

    /// What a console runs, each a batch of its own, before and after a run that includes its actual plan (Include
    /// Actual Plan): the batch runs for real, and its results hold a plan after each statement’s, which `documents(in:)`
    /// finds and `plan(fromDocuments:isActual:)` reads. Unlike `explain`, nothing is rolled back.
    public static let includeActualPlan = (before: ["SET STATISTICS XML ON"], after: ["SET STATISTICS XML OFF"])

    /// What an actual plan asks first on a connection with a transaction open: `xact_state` is 1 when the transaction can
    /// still commit, −1 when it can only be rolled back and 0 when there’s none; `xact_abort` isn’t 0 when XACT_ABORT is on.
    public static let transactionCheck = "SELECT XACT_STATE() AS xact_state, @@OPTIONS & 16384 AS xact_abort"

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
    /// console’s: runs `dialect.explainScript(for:analyze:inTransaction:)` in order and reads the plan. What puts the
    /// connection back (SHOWPLAN or STATISTICS XML off, the rollback) runs for each step before the batch that took, even
    /// when the batch fails or the task is stopped, which then throws `CancellationError`. An estimated plan of a batch
    /// that fails throws a sentence that says why (`problem(with:sql:)`); an actual plan returns what ran, and throws
    /// only when no statement made a plan. On a connection with a transaction open, an actual plan runs behind a
    /// savepoint it rolls back to, so the transaction and its changes stay; it’s refused, saying why, where it couldn’t
    /// get back to the savepoint (`actualPlanRefusal(for:inTransaction:)`, a transaction that failed, XACT_ABORT on, a
    /// distributed transaction), and a rollback to the savepoint that fails throws a sentence that says so.
    public static func explain(_ sql: String, analyze: Bool, dialect: SQLServerDialect = SQLServerDialect(server: nil),
                               on connection: any RelationalConnection, options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> Explanation {
        let inTransaction = analyze ? try await actualPlanRunsInTransaction(sql, on: connection) : false
        let script = dialect.explainScript(for: sql, analyze: analyze, inTransaction: inTransaction)
        guard let batchIndex = script.firstIndex(of: sql) else { throw SQLServerPlanError("There’s nothing to explain.") }
        var collector = RelationalResultCollector()
        var failure: (any Error)?
        // How many of the steps before the batch took: after it, each step undoes one of them, the last first.
        var took = 0
        for (index, batch) in script[...batchIndex].enumerated() {
            do {
                var stepCollector = RelationalResultCollector()
                for try await event in connection.run(batch, parameters: [], options: index == batchIndex ? options : RelationalExecuteOptions()) {
                    stepCollector.add(event)
                    collector.add(event)
                }
                if index < batchIndex {
                    if let error = stepCollector.firstError { failure = RelationalStatementError(error) } else { took += 1 }
                }
            } catch {
                failure = error
            }
            if failure != nil { break }
        }
        let undoing = script[(batchIndex + 1)...].enumerated().filter { batchIndex - 1 - $0.offset < took }.map(\.element)
        // In a task of its own, since a stopped task’s runs end before they start.
        let undone = await Task { await run(undoing, on: connection) }.value
        for step in undone { step.events.forEach { collector.add($0) } }
        if inTransaction, undoing.last == script.last, let problem = undone.last?.problem {
            throw SQLServerPlanError("The batch ran, but PuggleDB couldn’t roll back to before it: the transaction open on this connection has ended, or can "
                + "only be rolled back. Check it before going on. \(problem)")
        }
        try Task.checkCancellation()
        if inTransaction, took == 0, (failure as? any RelationalServerError)?.serverMessage.number == 627 {
            throw SQLServerPlanError("The transaction open on this connection is a distributed one, which takes no savepoints, so an actual plan can’t run "
                + "inside it. Commit or roll back first, then show the actual plan.")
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
        return Explanation(plan: plan, results: results.filter { !isShowplanResult($0) }, messages: messages, wasRolledBack: analyze)
    }

    /// Runs batches in order, each whatever came of the one before: the events of each, and what went wrong in it.
    private static func run(_ batches: [String], on connection: any RelationalConnection) async -> [(events: [RelationalEvent], problem: String?)] {
        var steps: [(events: [RelationalEvent], problem: String?)] = []
        for batch in batches {
            var collector = RelationalResultCollector()
            var events: [RelationalEvent] = []
            do {
                for try await event in connection.run(batch, parameters: [], options: RelationalExecuteOptions()) {
                    collector.add(event)
                    events.append(event)
                }
                steps.append((events, collector.firstError?.message))
            } catch {
                steps.append((events, error.localizedDescription))
            }
        }
        return steps
    }

    /// The sentence that refuses an actual plan inside a transaction that failed.
    private static let failedTransaction = "The connection’s transaction failed, so an actual plan can’t run inside it. Roll the transaction back first."

    /// Whether an actual plan of `sql` runs inside a transaction the connection has open, behind a savepoint, once it’s
    /// checked that it can: throws a sentence for a batch the plan couldn’t make (`actualPlanRefusal(for:inTransaction:)`),
    /// for a transaction that failed (the client’s status, or `XACT_STATE()` of −1), and for XACT_ABORT on, with which an
    /// error in the batch would roll back the whole transaction.
    private static func actualPlanRunsInTransaction(_ sql: String, on connection: any RelationalConnection) async throws -> Bool {
        let status = await connection.transactionStatus
        if status == .failed { throw SQLServerPlanError(failedTransaction) }
        if let refusal = actualPlanRefusal(for: sql, inTransaction: status == .inTransaction) { throw SQLServerPlanError(refusal) }
        guard status == .inTransaction else { return false }
        var collector = RelationalResultCollector()
        for try await event in connection.run(transactionCheck, parameters: [], options: RelationalExecuteOptions()) { collector.add(event) }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        let row = collector.finish().first?.rows.first ?? []
        func number(_ index: Int) -> Int? {
            row.indices.contains(index) ? row[index].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } : nil
        }
        switch number(0) {
        case -1: throw SQLServerPlanError(failedTransaction)
        case 0: return false
        default: break
        }
        if let xactAbort = number(1), xactAbort != 0 {
            throw SQLServerPlanError("XACT_ABORT is on for this connection, so an error in the batch would roll back the whole transaction open on it, not "
                + "only the batch. Set XACT_ABORT OFF, or commit or roll back first, then show the actual plan.")
        }
        return true
    }

    /// The sentence an actual plan of `sql` is refused with before anything runs, or nil: a statement SQL Server runs only
    /// outside a transaction (the plan runs the batch inside one); and with a transaction open on the connection
    /// (`inTransaction`: the plan runs behind a savepoint), a statement that begins, commits or rolls back a
    /// transaction, or sets XACT_ABORT ON, which would take the transaction past the savepoint. A procedure, function or
    /// trigger the batch makes doesn’t run, so its statements don’t count.
    static func actualPlanRefusal(for sql: String, inTransaction: Bool) -> String? {
        let list = TSQLTokenList(TSQLSource(sql, clientCommands: false))
        let parser = TSQLStatementParser(list: list)
        func words(_ position: Int, _ count: Int) -> String {
            (position..<position + count).compactMap { list.word($0)?.uppercased() }.joined(separator: " ")
        }
        func refusal(of statement: TSQLStatement) -> String? {
            let start = statement.positions.lowerBound
            let first = list.word(start) ?? ""
            let second = list.word(start + 1) ?? ""
            var outside: String?
            if ["alter", "create", "drop"].contains(first), second == "database", !["scoped", "audit", "encryption"].contains(list.word(start + 2) ?? "") {
                outside = words(start, 2)
            } else if ["alter", "create", "drop"].contains(first), second == "fulltext", ["catalog", "index"].contains(list.word(start + 2) ?? "") {
                outside = words(start, 3)
            } else if ["backup", "restore"].contains(first), ["database", "log"].contains(second) {
                outside = words(start, 1)
            } else if first == "reconfigure" {
                outside = words(start, 1)
            }
            if let outside {
                return "SQL Server doesn’t run \(outside) inside a transaction, and an actual plan runs the batch inside one, so it can’t be made of this batch."
            }
            guard inTransaction else { return nil }
            var name: String?
            if first == "begin", ["tran", "transaction", "distributed"].contains(second) {
                name = words(start, second == "distributed" ? 3 : 2)
            } else if first == "commit" || first == "rollback" {
                name = words(start, ["tran", "transaction", "work"].contains(second) ? 2 : 1)
            }
            if let name {
                return "The batch’s \(name) would act on the transaction open on this connection, so the actual plan couldn’t roll back to before the batch. "
                    + "Commit or roll back first, then show the actual plan."
            }
            if first == "set", let option = statement.positions.first(where: { list.isWord($0, "xact_abort") }),
               (option..<statement.positions.upperBound).first(where: { list.isWord($0, "on") || list.isWord($0, "off") }).map({ list.isWord($0, "on") }) == true {
                return "The batch sets XACT_ABORT ON, so an error in it would roll back the whole transaction open on this connection, not only the batch. "
                    + "Commit or roll back first, then show the actual plan."
            }
            return nil
        }
        func walk(_ statements: [TSQLStatement]) -> String? {
            for statement in statements {
                switch statement.kind {
                case .module, .label:
                    continue
                case .simple:
                    if let found = refusal(of: statement) { return found }
                default:
                    if let found = walk(statement.children + statement.otherChildren) { return found }
                }
            }
            return nil
        }
        return list.batches.lazy.compactMap { walk(parser.statements(in: $0)) }.first
    }

    /// A sentence for a failure explaining is known for, in place of the server’s: an estimated plan of a batch that uses
    /// a temporary table it makes itself (the plan doesn’t run the CREATE), and a missing SHOWPLAN permission. Nil for
    /// other failures.
    public static func problem(with message: RelationalMessage, sql: String) -> String? {
        switch message.number {
        case 208:
            guard let name = quoted(in: message.message), name.hasPrefix("#") else { return nil }
            // The batch makes it: CREATE TABLE #name, or SELECT … INTO #name.
            let list = SQLServerBuilderTokens.List(sql)
            let makes = (0..<list.count).contains { position in
                guard let token = list.token(position), token.kind == .word,
                      list.source.text(of: token).caseInsensitiveCompare(name) == .orderedSame else { return false }
                return list.isWord(position - 1, "into") || (list.isWord(position - 1, "table") && list.isWord(position - 2, "create"))
            }
            guard makes else { return nil }
            return "An estimated plan doesn’t run the batch, so \(name), which the batch makes itself, doesn’t exist yet. Show the actual plan "
                + "instead: it runs the batch inside a transaction that’s rolled back."
        case 262:
            let database = quoted(in: message.message).map { " in “\($0)”" } ?? ""
            return "Plans need the SHOWPLAN permission\(database). Ask the database’s owner to grant it."
        default:
            return nil
        }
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
        let table = commented([index.schema, index.table].filter { !$0.isEmpty }.joined(separator: "."))
        let impact = SQLServerShowplanReader.number(index.impact)
        return """
            /*
            A missing index on \(table) in \(commented(index.database)), which the plan expects to cut the statement’s cost by \(impact)%.
            It’s a hint from the optimizer: check the table’s indexes before you make it, since a similar one may serve.
            */
            \(index.createStatement)

            """
    }

    /// A name inside a block comment: a space parts each `*/` and `/*` in it, which would end the comment or nest one.
    private static func commented(_ name: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if let last = result.last, (last == "*" && scalar == "/") || (last == "/" && scalar == "*") { result.append(" ") }
            result.append(scalar)
        }
        return String(result)
    }

    /// What an operator does, in a sentence, by its icon key (`RelationalPlanNode.symbol`).
    public static func description(ofSymbol symbol: String) -> String? {
        SQLServerPlanOperators.descriptions[symbol]
    }
}
