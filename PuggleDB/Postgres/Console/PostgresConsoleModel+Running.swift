import AppKit
import PuggleDBKit

/// Running statements: Run, Run All, Stop, their parameters, results and Load More, and Explain.
extension PostgresConsoleModel {
    // MARK: What runs

    /// What Run runs: the selection's statements (each of them, in order), else the one at the caret, with their
    /// ranges and lines in the script; and the text as the history keeps it.
    func statementsToRun() -> (statements: [SQLStatement], text: String)? {
        let text = script as NSString
        let selection = editorSelection
        if selection.length > 0, NSMaxRange(selection) <= text.length {
            let selected = text.substring(with: selection)
            let lineOffset = text.substring(to: selection.location).filter(\.isNewline).count
            let statements = PostgresSQL.statements(in: selected).map {
                SQLStatement(range: NSRange(location: $0.range.location + selection.location, length: $0.range.length), text: $0.text,
                             line: $0.line + lineOffset)
            }
            return statements.isEmpty ? nil : (statements, selected)
        }
        guard let statement = PostgresSQL.statement(at: min(selection.location, text.length), in: script) else { return nil }
        return ([statement], statement.text)
    }

    /// Run (⌘↩): the statement at the caret, or the selection's.
    func runAtCursor() {
        guard let (statements, text) = statementsToRun() else {
            problem = Problem(message: "There’s no statement to run: write one first.")
            return
        }
        run(statements, recording: text)
    }

    /// Run All (⇧⌘↩): every statement in order, stopping at the first that fails.
    func runAll() {
        let statements = PostgresSQL.statements(in: script)
        guard !statements.isEmpty else {
            problem = Problem(message: "There’s no statement to run: write one first.")
            return
        }
        run(statements, recording: script)
    }

    /// Runs statements in order, after asking for their parameters, and stops at the first that fails. Their results
    /// replace the last run's.
    func run(_ statements: [SQLStatement], recording text: String) {
        guard !isBusy, !isClosed else { return }
        activity = .running
        problem = nil
        runTask = Task { [weak self] in
            guard let self else { return }
            guard let values = await self.askForParameters(statements.map(\.text)), !Task.isCancelled else {
                self.activity = nil
                return
            }
            self.queries.record(.postgreSQL(text.trimmingCharacters(in: .whitespacesAndNewlines)), target: self.target)
            self.clearResults()
            self.isNotingResultLimit = false
            self.pane = .output
            await self.perform(statements, values: values)
            self.activity = nil
        }
    }

    private func perform(_ statements: [SQLStatement], values: PostgresParameterValues) async {
        guard let serverConnection = await readyConnection() else {
            if case .failed(let message) = connectionState { problem = Problem(message: "The console couldn’t connect to \(database): \(message)") }
            return
        }
        var ran: [String] = []
        for statement in statements {
            guard !Task.isCancelled, !isClosed else { break }
            ran.append(statement.text)
            guard await runStatement(statement, values: values, on: serverConnection) else { break }
        }
        await afterStatements(ran)
    }

    /// Runs one statement and logs it; false when the run stops there (it failed, was refused or was stopped).
    private func runStatement(_ statement: SQLStatement, values: PostgresParameterValues, on serverConnection: any PostgresConnection) async -> Bool {
        let text = statement.text
        if connection.isReadOnly, PostgresSQL.changesData(text) {
            let reason = "“\(connection.name)” is read-only, so a statement that changes data isn’t run on it."
            let entryID = beginEntry(text, line: statement.line)
            finishEntry(entryID, .refused(reason), duration: nil)
            problem = Problem(message: reason)
            return false
        }
        if !isAutoCommit, transactionStatus == .idle, !PostgresConsoleText.controlsTransaction(text),
           !PostgresConsoleText.runsOutsideTransactions(text) {
            guard await runControl("BEGIN", on: serverConnection) else { return false }
        }
        let prepared = values.prepare(text)
        let canRunAgain = PostgresConsoleText.canRunAgain(text)
        let entryID = beginEntry(text, line: statement.line)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let ran: [PGResult]
            if let copy = PostgresConsoleText.copyFromStdin(text) {
                // A dump's COPY with its data lines after it: the data goes as COPY's own.
                let source = PostgresCopySource(copy.data)
                ran = [PGResult(commandTag: try await serverConnection.copyIn(copy.command) { source.next() })]
            } else {
                ran = try await serverConnection.execute(prepared.sql, parameters: prepared.parameters,
                                                         options: PGExecuteOptions(maxRows: canRunAgain ? pageSize : nil))
            }
            let elapsed = start.duration(to: clock.now)
            transactionStatus = await serverConnection.transactionStatus
            var titles: [String] = []
            for result in ran where !result.columns.isEmpty {
                guard results.count < Self.resultLimit else {
                    if !results.isEmpty, results.count == Self.resultLimit, !isNotingResultLimit {
                        isNotingResultLimit = true
                        appendNote("A run opens at most \(Self.resultLimit) result tabs: the rows of the statements after that aren’t kept.")
                    }
                    continue
                }
                let title = uniqueTitle(PostgresConsoleText.resultTitle(for: text) + " · line \(statement.line)")
                let tab = PostgresConsoleResult(title: title, result: result,
                                                source: canRunAgain ? .init(sql: prepared.sql, parameters: prepared.parameters) : nil)
                tab.grid.hostWindow = hostWindow
                tab.grid.relation = relation(of: tab)
                results.append(tab)
                titles.append(title)
                // The run's first result shows itself; later ones wait in their tabs.
                if pane == .output { pane = .result(tab.id) }
                describeTypes(of: tab)
            }
            let tags = ran.map(Self.tag)
            finishEntry(entryID, .succeeded(tags.isEmpty ? "Done" : tags.joined(separator: ", ")), duration: elapsed, resultTitles: titles)
            return true
        } catch {
            let elapsed = start.duration(to: clock.now)
            transactionStatus = await serverConnection.transactionStatus
            fail(entryID, Self.positioned(error, sent: prepared.sql, written: text), statement: text, start: statement.range.location, duration: elapsed)
            return false
        }
    }

    /// What Output says a statement did: its command tag, or how many rows came when there are more to load.
    static func tag(_ result: PGResult) -> String {
        if !result.commandTag.isEmpty { return result.commandTag }
        if !result.columns.isEmpty { return "First \(result.rows.count.formatted()) \(result.rows.count == 1 ? "row" : "rows")" }
        return "Done"
    }

    /// The error with its position moved from the SQL as sent to the statement as written (parameters can change its
    /// length).
    static func positioned(_ error: any Error, sent: String, written: String) -> any Error {
        guard var pgError = error as? PGError, let position = pgError.notice.position, sent != written else { return error }
        pgError.notice.position = originalPosition(position, sent: sent, written: written)
        return pgError
    }

    /// A 1-based position in the SQL as sent, in the statement as written: exact before and after what parameters
    /// changed, at the first change in between.
    static func originalPosition(_ position: Int, sent: String, written: String) -> Int {
        let sentScalars = Array(sent.unicodeScalars)
        let writtenScalars = Array(written.unicodeScalars)
        var prefix = 0
        while prefix < min(sentScalars.count, writtenScalars.count), sentScalars[prefix] == writtenScalars[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(sentScalars.count, writtenScalars.count) - prefix,
              sentScalars[sentScalars.count - 1 - suffix] == writtenScalars[writtenScalars.count - 1 - suffix] {
            suffix += 1
        }
        let index = position - 1
        if index < prefix { return position }
        if index >= sentScalars.count - suffix { return position - (sentScalars.count - writtenScalars.count) }
        return prefix + 1
    }

    /// The title, or with a number after it when a result already has it.
    private func uniqueTitle(_ title: String) -> String {
        guard results.contains(where: { $0.title == title }) else { return title }
        var number = 2
        while results.contains(where: { $0.title == "\(title) (\(number))" }) { number += 1 }
        return "\(title) (\(number))"
    }

    /// After statements ran: the search path and the completions' catalog read again when they may have changed.
    func afterStatements(_ statements: [String]) async {
        if statements.contains(where: PostgresConsoleText.mayChangeSearchPath) { await refreshSearchPath() }
        if statements.contains(where: PostgresConsoleText.mayChangeObjects) { loadCatalog() }
    }

    /// Stop (⌘.): the statement running is cancelled on the server, and the run goes no further.
    func stop() {
        runTask?.cancel()
    }

    // MARK: Results

    func clearResults() {
        results = []
        if case .result = pane { pane = .output }
    }

    func closeResult(_ id: UUID) {
        results.removeAll { $0.id == id }
        if pane == .result(id) { pane = results.last.map { .result($0.id) } ?? .output }
    }

    /// User types' names and kinds for the result's columns, from the catalog (built-in ones need none).
    private func describeTypes(of result: PostgresConsoleResult) {
        let unknown = Set(result.columns.map(\.typeOID).filter { PGType.builtin($0) == nil })
        guard !unknown.isEmpty, let session = connection.session else { return }
        let database = database
        Task { [weak result] in
            guard let described = try? await PostgresCatalog.types(oids: unknown, database: database, session: session) else { return }
            result?.describeTypes(described)
        }
    }

    /// Load More: the statement runs again on the console's connection, the rows already shown are skipped, and the
    /// next page is added.
    func loadMore(_ result: PostgresConsoleResult) {
        guard !isBusy, result.hasMore, let source = result.source, let serverConnection else { return }
        activity = .loadingMore
        result.isLoadingMore = true
        result.loadError = nil
        let collector = PostgresRowCollector(skip: result.rows.count, take: pageSize)
        let batchSize = max(pageSize, 500)
        runTask = Task { [weak self] in
            do {
                _ = try await serverConnection.stream(source.sql, parameters: source.parameters, batchSize: batchSize, columns: { _ in },
                                                      rows: { try collector.add($0) })
                result.append(collector.page.rows, hasMore: false)
            } catch is PostgresRowCollector.Enough {
                let page = collector.page
                result.append(page.rows, hasMore: page.hasMore)
            } catch is CancellationError {
                // Stopped: the rows stay as they were.
            } catch {
                result.loadError = OpenConnection.message(error)
                if case DatabaseError.connection(let message) = error { self?.connectionLost(message) }
            }
            result.isLoadingMore = false
            if let self {
                if self.serverConnection != nil { self.transactionStatus = await serverConnection.transactionStatus }
                self.activity = nil
            }
        }
    }

    // MARK: Parameters

    /// The values for the statements' parameters, asked for when they have any; nil when that was cancelled.
    func askForParameters(_ statements: [String], action: String = "Run") async -> PostgresParameterValues? {
        let request = PostgresParameterRequest(statements: statements)
        guard !request.isEmpty else { return PostgresParameterValues() }
        let typed: [String: String?]?
        if let parameterPrompt {
            typed = await parameterPrompt(request, parameterValues)
        } else {
            typed = await PostgresParametersSheet.ask(request, remembered: parameterValues, action: action, over: hostWindow)
        }
        guard let typed else { return nil }
        parameterValues.merge(typed) { _, new in new }
        return request.values(from: typed)
    }

    // MARK: Explain

    /// Explain (⇧⌘E) or Explain Analyze: the plan of the statement at the caret (or the selection's first), in the
    /// Plan pane. ANALYZE runs the statement: one that changes data runs in a transaction (inside the console's own, a
    /// savepoint) that's rolled back, and the plan says so. Inside the console's transaction every explain runs behind a
    /// savepoint, so one that fails leaves the transaction going, and in a transaction that failed explaining is refused.
    func explain(analyze: Bool) {
        guard !isBusy, !isClosed else { return }
        guard let statement = statementsToRun()?.statements.first else {
            plan = PostgresPlanState(statement: "", analyze: analyze, error: "There’s no statement to explain: write one first.")
            pane = .plan
            return
        }
        let text = statement.text
        let changes = analyze && PostgresSQL.changesData(text)
        if changes, connection.isReadOnly {
            plan = PostgresPlanState(statement: PostgresConsoleText.firstLine(of: text), analyze: true,
                                     error: "“\(connection.name)” is read-only, and Explain Analyze runs the statement, which changes data. Explain plans it without running it.")
            pane = .plan
            return
        }
        if transactionStatus == .failed {
            plan = PostgresPlanState(statement: PostgresConsoleText.firstLine(of: text), analyze: analyze,
                                     error: "The console’s transaction failed, so nothing more runs in it. Roll it back, then explain again.")
            pane = .plan
            return
        }
        activity = .explaining
        problem = nil
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.explain(statement, analyze: analyze, rollsBack: changes)
            self.activity = nil
        }
    }

    private func explain(_ statement: SQLStatement, analyze: Bool, rollsBack: Bool) async {
        let text = statement.text
        let firstLine = PostgresConsoleText.firstLine(of: text)
        guard let values = await askForParameters([text], action: analyze ? "Explain Analyze" : "Explain"), !Task.isCancelled else { return }
        guard let serverConnection = await readyConnection() else {
            if case .failed(let message) = connectionState { plan = PostgresPlanState(statement: firstLine, analyze: analyze, error: message) }
            pane = .plan
            return
        }
        let prepared = values.prepare(text)
        let sql = PGExplainPlan.explainSQL(for: prepared.sql, analyze: analyze)
        let entryID = beginEntry(sql, line: statement.line)
        let clock = ContinuousClock()
        let start = clock.now
        // ANALYZE of a change runs between BEGIN and ROLLBACK. Inside the console's transaction every explain runs between
        // a savepoint and a rollback to it, so the transaction goes on as it was, even when the explain fails (which
        // would fail the whole transaction).
        let savepoint = transactionStatus == .inTransaction
        let guarded = rollsBack || savepoint
        let undo = savepoint ? "ROLLBACK TO SAVEPOINT puggledb_explain; RELEASE SAVEPOINT puggledb_explain" : "ROLLBACK"
        do {
            if guarded { _ = try await serverConnection.execute(savepoint ? "SAVEPOINT puggledb_explain" : "BEGIN", parameters: []) }
            let outcome: Result<PGResult, any Error>
            do {
                outcome = .success(try await serverConnection.query(sql, parameters: prepared.parameters))
            } catch {
                outcome = .failure(error)
            }
            if guarded {
                // Not to be stopped by Stop: the change must be undone.
                _ = try await Task { try await serverConnection.execute(undo, parameters: []) }.value
            }
            let result = try outcome.get()
            let elapsed = start.duration(to: clock.now)
            transactionStatus = await serverConnection.transactionStatus
            let json = result.rows.first?.first.flatMap { $0 } ?? ""
            let parsed = try PGExplainPlan.parse(json: json)
            plan = PostgresPlanState(statement: firstLine, analyze: analyze, plan: parsed, rolledBack: rollsBack)
            finishEntry(entryID, .succeeded(rollsBack ? "EXPLAIN · its changes were rolled back" : "EXPLAIN"), duration: elapsed)
            pane = .plan
        } catch {
            let elapsed = start.duration(to: clock.now)
            transactionStatus = await serverConnection.transactionStatus
            // Where the error points, in the statement rather than the EXPLAIN around it.
            let prefix = PGExplainPlan.explainSQL(for: "", analyze: analyze)
            var located = error
            if var pgError = error as? PGError, let position = pgError.notice.position {
                let inStatement = position - prefix.unicodeScalars.count
                pgError.notice.position = inStatement > 0 ? Self.originalPosition(inStatement, sent: prepared.sql, written: text) : nil
                located = pgError
            }
            fail(entryID, located, statement: text, start: statement.range.location, duration: elapsed)
            let message = (error is CancellationError || (error as? PGError)?.code == "57014" && Task.isCancelled) ? "Explain was stopped."
                : problem?.message ?? OpenConnection.message(error)
            plan = PostgresPlanState(statement: firstLine, analyze: analyze, error: message)
            pane = .plan
        }
    }

    // MARK: Editing

    /// Format (⌥⇧⌘F): the selection laid out to read, else the whole script. Undoable.
    func formatSQL() {
        if let editor {
            editor.formatSQL()
        } else {
            script = PostgresSQL.format(script)
        }
    }

    /// Comment or Uncomment (⌥⌘/): `-- ` before the selected lines, or taken off them when they all have it.
    func toggleComment() {
        editor?.toggleComment()
    }

    // MARK: Query Code

    /// The statement Query Code writes out, as it would be sent with the values last given for its parameters.
    var queryCodeStatement: (sql: String, parameters: [String?])? {
        guard let statement = statementsToRun()?.statements.first else { return nil }
        let request = PostgresParameterRequest(statements: [statement.text])
        return request.values(from: parameterValues).prepare(statement.text)
    }
}
