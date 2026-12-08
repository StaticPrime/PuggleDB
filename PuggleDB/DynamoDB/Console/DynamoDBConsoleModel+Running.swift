import AppKit
import PuggleDBKit

/// One statement of a run, ready to send: as written in the script, as sent (comments and the closing semicolon taken
/// out), where it is, what it does, and its parameters' values once they're given.
struct DynamoDBConsoleStatement {
    var written: String
    var sent: String
    /// Its place in the script, to underline when DynamoDB refuses it.
    var range: NSRange?
    var line: Int?
    var parsed: DynamoDBPartiQLStatement
    /// How many `?` it has, and the values given for them, in order.
    var parameterCount: Int
    var parameters: [DynamoDBValue] = []

    init(_ statement: SQLStatement, syntax: DynamoDBPartiQLSyntax) {
        written = statement.text
        sent = DynamoDBPartiQLSyntax.sentText(statement.text)
        range = statement.range
        line = statement.line
        parsed = DynamoDBPartiQLStatement(sent)
        parameterCount = syntax.parameterNames(in: sent).count
    }
}

extension DynamoDBConsoleModel {
    // MARK: Running

    /// Run (⌘↩): the selection's statements, or the statement at the cursor, each on its own.
    func runAtCursor() {
        let picked = editorSelection.length > 0 ? statements(in: editorSelection) : syntax.statement(at: editorSelection.location, in: script).map { [$0] } ?? []
        run(picked, mode: .each)
    }

    /// Run All (⇧⌘↩): every statement, each on its own, stopping at the first that fails unless Settings say to go on.
    func runAll() {
        run(syntax.statements(in: script), mode: .each)
    }

    /// Run as Batch: the selection's statements, or every one, in one BatchExecuteStatement (at most 25, all reads or all
    /// writes); each succeeds or fails on its own.
    func runAsBatch() {
        run(editorSelection.length > 0 ? statements(in: editorSelection) : syntax.statements(in: script), mode: .batch)
    }

    /// Run as Transaction: the selection's statements, or every one, in one ExecuteTransaction (at most 100, all reads or
    /// all writes and EXISTS checks); all are applied, or none is.
    func runAsTransaction() {
        run(editorSelection.length > 0 ? statements(in: editorSelection) : syntax.statements(in: script), mode: .transaction)
    }

    /// Stop (⌘.): the request on its way is cancelled, and nothing after it is sent.
    func stop() {
        runTask?.cancel()
    }

    /// Checks the statements, asks for their parameters, then runs them: at once when they only read, after a review
    /// when one changes data.
    func run(_ picked: [SQLStatement], mode: RunMode) {
        guard !isBusy, !isStarting else { return }
        problem = nil
        let statements = picked.map { DynamoDBConsoleStatement($0, syntax: syntax) }.filter { !$0.sent.isEmpty }
        guard !statements.isEmpty else {
            problem = Problem(message: "There’s no statement here to run.", range: nil)
            return
        }
        if let refusal = refusal(of: statements, mode: mode) {
            let entry = beginEntry(refusal.statement?.written ?? statements[0].written, line: refusal.statement?.line ?? statements[0].line)
            finishEntry(entry, .refused(refusal.message), duration: nil)
            problem = Problem(message: refusal.message, range: refusal.statement?.range)
            pane = .output
            return
        }
        isStarting = true
        Task { [weak self] in
            guard let self else { return }
            let given = await self.askParameters(statements)
            self.isStarting = false
            guard let given else { return }
            if given.contains(where: \.parsed.changesData) {
                self.review(given, mode: mode)
            } else {
                self.runTask = Task { [weak self] in
                    _ = await self?.execute(given, mode: mode)
                }
            }
        }
    }

    /// Why the statements can't be sent as asked, before anything is: a read-only connection and a statement that
    /// changes data; a batch or transaction that's too long, or mixes reads and writes.
    private func refusal(of statements: [DynamoDBConsoleStatement], mode: RunMode) -> (message: String, statement: DynamoDBConsoleStatement?)? {
        if connection.isReadOnly, let write = statements.first(where: \.parsed.changesData) {
            return (syntax.readOnlyRefusal(write.sent) ?? "This connection is read-only, so it runs only SELECT statements.", write)
        }
        switch mode {
        case .each:
            if let check = statements.first(where: { $0.parsed.kind == .exists }) {
                return ("EXISTS checks run only in a transaction: select it with the statements it guards and choose Run as Transaction.", check)
            }
        case .batch:
            if statements.count > DynamoDBBatchExecuteStatementRequest.maxStatements {
                return ("A batch runs at most \(DynamoDBBatchExecuteStatementRequest.maxStatements) statements, and this one has \(statements.count).", nil)
            }
            let reads = statements.filter { !$0.parsed.changesData }
            if !reads.isEmpty, reads.count < statements.count {
                return ("A batch is all reads or all writes: DynamoDB won’t run SELECT statements in a batch with statements that change data.", reads[0])
            }
            if let check = statements.first(where: { $0.parsed.kind == .exists }) {
                return ("EXISTS checks run only in a transaction.", check)
            }
        case .transaction:
            if statements.count > DynamoDBExecuteTransactionRequest.maxStatements {
                return ("A transaction runs at most \(DynamoDBExecuteTransactionRequest.maxStatements) statements, and this one has \(statements.count).", nil)
            }
            let selects = statements.filter { $0.parsed.kind == .select }
            if !selects.isEmpty, selects.count < statements.count {
                return ("A transaction is all reads or all writes: DynamoDB won’t run SELECT statements in a transaction with statements that change data. "
                    + "To check an item before writing, use EXISTS(SELECT …).", selects[0])
            }
        }
        return nil
    }

    /// Asks for the values of the statements' `?` parameters (none asked when they have none); nil when cancelled.
    func askParameters(_ statements: [DynamoDBConsoleStatement]) async -> [DynamoDBConsoleStatement]? {
        let withParameters = statements.indices.filter { statements[$0].parameterCount > 0 }
        guard !withParameters.isEmpty else { return statements }
        var slots: [DynamoDBParameterSlot] = []
        for (place, index) in withParameters.enumerated() {
            for position in 1...statements[index].parameterCount {
                slots.append(DynamoDBParameterSlot(statement: withParameters.count > 1 ? place + 1 : index + 1,
                                                   statementsWithParameters: withParameters.count, position: position))
            }
        }
        let typed: [String: String?]?
        if let parameterPrompt {
            typed = await parameterPrompt(slots, parameterValues)
        } else {
            typed = await DynamoDBParametersSheet.ask(slots, remembered: parameterValues, over: hostWindow)
        }
        guard let typed else { return nil }
        for (key, value) in typed { parameterValues[key] = value }
        var given = statements
        var slot = 0
        for index in withParameters {
            given[index].parameters = (0..<given[index].parameterCount).map { _ in
                defer { slot += 1 }
                return DynamoDBPartiQLParameterValue.value(from: typed[slots[slot].key] ?? nil)
            }
        }
        return given
    }

    // MARK: Reviewing what changes data

    /// Shows the statements in a review before they run: what changes data, the parameters' values, and how they run.
    /// Run in the review runs them here, as any run does; a failure stays on the sheet and in Output.
    func review(_ statements: [DynamoDBConsoleStatement], mode: RunMode) {
        let writes = statements.filter(\.parsed.changesData)
        var change = RelationalChange(statements: statements.map(\.sent), mode: .eachOnItsOwn, database: connection.place)
        change.runNote = Self.runNote(mode: mode, count: statements.count, continues: settings.dynamoDB.continuesAfterError)
        let verbs = writes.map { $0.parsed.kind == .unknown ? "a statement PuggleDB doesn’t know" : $0.parsed.kind.verb }
        let tables = Set(writes.compactMap(\.parsed.table)).sorted()
        let place = tables.isEmpty ? "" : " on " + tables.map { "“\($0)”" }.joined(separator: ", ")
        let message = statements.count == 1
            ? "This \(verbs[0]) changes data\(place). Check it, then run it."
            : "\(writes.count) of the \(statements.count) statements change data\(place). Check them, then run them."
        var notes: [String] = []
        for (number, statement) in statements.enumerated() where !statement.parameters.isEmpty {
            let values = statement.parameters.enumerated().map { "?\($0.offset + 1) is " + Self.parameterText($0.element) }
            notes.append((statements.count > 1 ? "Statement \(number + 1): " : "") + values.joined(separator: ", ") + ".")
        }
        if statements.contains(where: { $0.parsed.kind == .unknown }) {
            notes.append("PuggleDB doesn’t know every statement here, so it treats them as changing data.")
        }
        let runner = DynamoDBChangeRunner(connection: connection) { [weak self] _ in
            guard let self else { return }
            try await self.perform(statements, mode: mode)
        }
        let title = statements.count == 1 ? "Run \(verbs[0] == "a statement PuggleDB doesn’t know" ? "Statement" : verbs[0])" : "Run \(statements.count) Statements"
        let state = RelationalChangeState(title: title, message: message, actionTitle: "Run",
                                          isDestructive: writes.contains { $0.parsed.kind == .delete }, connection: runner, change: change, notes: notes)
        state.notesTitle = "Parameters"
        state.present(over: hostWindow)
    }

    /// How the review says the statements run.
    static func runNote(mode: RunMode, count: Int, continues: Bool) -> String {
        switch mode {
        case .each where count == 1:
            "It runs on its own, with ExecuteStatement."
        case .each:
            continues ? "Each statement runs on its own, with ExecuteStatement; one that fails doesn’t stop the rest."
                : "Each statement runs on its own, with ExecuteStatement: if one fails, the ones before it stay done and the rest don’t run."
        case .batch:
            "They run as one batch, with BatchExecuteStatement: each succeeds or fails on its own."
        case .transaction:
            "They run as one transaction, with ExecuteTransaction: if one fails, none of them is applied."
        }
    }

    /// A parameter's value as the review lists it: as PartiQL writes it, or its type for binary data.
    static func parameterText(_ value: DynamoDBValue) -> String {
        DynamoDBPartiQLLiteral.text(value) ?? "binary data (\(value.type.displayName))"
    }

    /// Runs reviewed statements and throws the first failure, as the review shows it: which statement, DynamoDB's words,
    /// and what stayed applied.
    func perform(_ statements: [DynamoDBConsoleStatement], mode: RunMode) async throws {
        let task = Task { [weak self] in await self?.execute(statements, mode: mode) }
        // Stop in the console cancels the run as it cancels any.
        runTask = Task { await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() } }
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard let outcome, let failed = outcome.failed else { return }
        throw RelationalChange.Failure(message: outcome.message ?? "It failed.", statement: failed + 1, count: statements.count,
                                       applied: mode == .transaction ? [] : outcome.applied.map { statements[$0].sent },
                                       rolledBack: mode == .transaction, cause: outcome.wasStopped ? CancellationError() : nil)
    }

    /// What came of a run: the first statement that failed (by its place), DynamoDB's words for it, the statements that
    /// were applied, and whether it was stopped.
    struct Outcome {
        var failed: Int?
        var message: String?
        var applied: [Int] = []
        var wasStopped = false
    }

    /// Sends the statements as `mode` says, logging each in Output and opening a result tab for each that brought
    /// items, and records the run in the history.
    func execute(_ statements: [DynamoDBConsoleStatement], mode: RunMode) async -> Outcome {
        activity = .running
        results = []
        pane = .output
        defer {
            activity = nil
            if problem == nil, let first = results.first { pane = .result(first.id) }
        }
        queries.record(.dynamoDBPartiQL(statements.map(\.written).joined(separator: ";\n\n")), target: target)
        guard let client = connection.session?.client else {
            let message = "“\(connection.name)” isn’t connected. Connect to it in the sidebar, then run again."
            appendNote(message, isError: true)
            problem = Problem(message: message, range: nil)
            return Outcome(failed: 0, message: message)
        }
        switch mode {
        case .each:
            var outcome = Outcome()
            for (index, statement) in statements.enumerated() {
                if Task.isCancelled {
                    outcome.wasStopped = true
                    break
                }
                let result = await executeOne(statement, number: index + 1, of: statements.count, client: client)
                switch result {
                case .done:
                    outcome.applied.append(index)
                case .failed(let message, let lost):
                    if outcome.failed == nil {
                        outcome.failed = index
                        outcome.message = message
                    }
                    if lost || !settings.dynamoDB.continuesAfterError { return outcome }
                case .stopped:
                    outcome.wasStopped = true
                    if outcome.failed == nil {
                        outcome.failed = index
                        outcome.message = "Stopped."
                    }
                    return outcome
                }
            }
            return outcome
        case .batch:
            return await executeBatch(statements, client: client)
        case .transaction:
            return await executeTransaction(statements, client: client)
        }
    }

    /// What became of one statement.
    enum StatementResult {
        case done
        case failed(String, lost: Bool)
        case stopped
    }

    /// The capacity to ask DynamoDB to report, as Settings say.
    var capacityReporting: DynamoDBReturnConsumedCapacity? {
        settings.dynamoDB.showsConsumedCapacity ? .total : nil
    }

    /// Sends one statement with ExecuteStatement: a SELECT's first page into a result tab, a write's returned items
    /// into one too.
    private func executeOne(_ statement: DynamoDBConsoleStatement, number: Int, of count: Int, client: DynamoDBClient) async -> StatementResult {
        let id = beginEntry(statement.written, line: statement.line)
        let parsed = statement.parsed
        let start = ContinuousClock.now
        if parsed.kind == .select, let table = parsed.table, connection.descriptions[table] == nil, connection.tables?.contains(table) == true {
            _ = await connection.description(of: table)
        }
        if let warning = scanWarning(for: parsed) { addDetail(id, warning, warning: true) }
        do {
            if parsed.kind == .select {
                let consistent = settings.dynamoDB.readsConsistently && !readsGlobalIndex(parsed) ? true : nil
                let result = DynamoDBConsoleResult(title: DynamoDBConsoleText.resultTitle(for: parsed), statement: statement.sent,
                                                   parameters: statement.parameters, consistentRead: consistent, table: parsed.table,
                                                   keys: keys(of: parsed) ?? [])
                let request = DynamoDBExecuteStatementRequest(statement: statement.sent, parameters: statement.parameters, consistentRead: consistent,
                                                              limit: pageSize, returnConsumedCapacity: capacityReporting, isWrite: false)
                let capacity = try await readPage(into: result, request, client: client)
                noteAttributes(of: result.items, in: parsed.table)
                let titles = addResult(result)
                finishEntry(id, .succeeded(result.readout), duration: ContinuousClock.now - start, resultTitles: titles)
                if let capacity { addDetail(id, "Used " + DynamoDBConsoleText.capacity(capacity) + ".") }
            } else {
                let request = DynamoDBExecuteStatementRequest(statement: statement.sent, parameters: statement.parameters,
                                                              returnConsumedCapacity: capacityReporting, returnsItemOnConditionFailure: true)
                let reply = try await client.send(request)
                var titles: [String] = []
                if !reply.items.isEmpty {
                    let result = DynamoDBConsoleResult(title: DynamoDBConsoleText.resultTitle(for: parsed), statement: statement.sent,
                                                       parameters: statement.parameters, consistentRead: nil, table: parsed.table,
                                                       keys: keys(of: parsed) ?? [])
                    result.append(reply.items, nextToken: nil, capacity: nil)
                    noteAttributes(of: reply.items, in: parsed.table)
                    titles = addResult(result)
                }
                let done = reply.items.isEmpty ? "Done" : "Done · " + DynamoDBConsoleText.items(reply.items.count) + " returned"
                finishEntry(id, .succeeded(done), duration: ContinuousClock.now - start, resultTitles: titles)
                if let units = reply.consumedCapacity?.total.capacityUnits { addDetail(id, "Used " + DynamoDBConsoleText.capacity(units) + ".") }
            }
            return .done
        } catch {
            return fail(id, error, statement: statement, number: count > 1 ? number : nil, duration: ContinuousClock.now - start)
        }
    }

    /// Reads a page of a SELECT into its result: the next request's worth, and on while DynamoDB's pages come back empty
    /// with a NextToken (at most `emptyPageLimit` requests). Returns the capacity they used, when DynamoDB said.
    @discardableResult
    func readPage(into result: DynamoDBConsoleResult, _ first: DynamoDBExecuteStatementRequest, client: DynamoDBClient) async throws -> Double? {
        var request = first
        var capacity: Double?
        for _ in 0..<Self.emptyPageLimit {
            try Task.checkCancellation()
            let reply = try await client.send(request)
            let units = reply.consumedCapacity?.total.capacityUnits
            if let units { capacity = (capacity ?? 0) + units }
            result.append(reply.items, nextToken: reply.nextToken, capacity: units)
            guard reply.items.isEmpty, let token = reply.nextToken else { break }
            request.nextToken = token
        }
        return capacity
    }

    /// Load More: the next page of a SELECT's items, with the same statement and parameters and the last page's
    /// NextToken.
    func loadMore(_ result: DynamoDBConsoleResult) {
        guard !isBusy, let token = result.nextToken else { return }
        guard let client = connection.session?.client else {
            result.loadError = "“\(connection.name)” isn’t connected."
            return
        }
        activity = .loadingMore
        result.isLoadingMore = true
        result.loadError = nil
        runTask = Task { [weak self] in
            guard let self else { return }
            defer {
                result.isLoadingMore = false
                self.activity = nil
            }
            let request = DynamoDBExecuteStatementRequest(statement: result.statement, parameters: result.parameters, consistentRead: result.consistentRead,
                                                          nextToken: token, limit: self.pageSize, returnConsumedCapacity: self.capacityReporting,
                                                          isWrite: false)
            do {
                try await self.readPage(into: result, request, client: client)
                self.noteAttributes(of: result.items, in: result.table)
            } catch is CancellationError {
                result.loadError = "Stopped."
            } catch {
                result.loadError = DynamoDBConsoleText.message(error)
                _ = self.connection.noteFailure(error)
            }
        }
    }

    /// Adds a result tab, unless the run has opened `resultLimit` already; the titles it went to.
    private func addResult(_ result: DynamoDBConsoleResult) -> [String] {
        guard results.count < Self.resultLimit else {
            if results.count == Self.resultLimit { appendNote("This run has \(Self.resultLimit) result tabs; later statements’ items aren’t shown.") }
            return []
        }
        results.append(result)
        return [result.title]
    }

    /// Ends a statement's entry with its error: DynamoDB's words (with the item a failed condition found), a lost
    /// connection, or Stop. The statement is underlined in the script.
    private func fail(_ id: UUID, _ error: any Error, statement: DynamoDBConsoleStatement, number: Int?, duration: Duration) -> StatementResult {
        if error is CancellationError || Task.isCancelled {
            finishEntry(id, .stopped, duration: duration)
            return .stopped
        }
        let message = DynamoDBConsoleText.message(error)
        let code = (error as? DynamoDBError).map { $0.code.hasPrefix(DynamoDBError.ownPrefix) ? nil : $0.code } ?? nil
        finishEntry(id, .failed(message, code: code), duration: duration)
        if let item = (error as? DynamoDBError)?.item {
            addDetail(id, "The item as it is: " + (DynamoDBPartiQLLiteral.text(item) ?? DynamoDBJSON.text(item)))
        }
        problem = Problem(message: (number.map { "Statement \($0): " } ?? "") + message, range: statement.range)
        let lost = connection.noteFailure(error)
        return .failed(message, lost: lost)
    }

    // MARK: Batches and transactions

    /// Sends the statements in one BatchExecuteStatement and logs each one's answer: its item, or its own error.
    private func executeBatch(_ statements: [DynamoDBConsoleStatement], client: DynamoDBClient) async -> Outcome {
        let ids = statements.map { beginEntry($0.written, line: $0.line) }
        let reads = !statements.contains(where: \.parsed.changesData)
        let consistent = reads && settings.dynamoDB.readsConsistently && !statements.contains(where: { readsGlobalIndex($0.parsed) }) ? true : nil
        let request = DynamoDBBatchExecuteStatementRequest(statements: statements.map {
            DynamoDBParameterizedStatement(statement: $0.sent, parameters: $0.parameters, consistentRead: consistent, returnsItemOnConditionFailure: !reads)
        }, returnConsumedCapacity: capacityReporting)
        let start = ContinuousClock.now
        do {
            let reply = try await client.send(request)
            let duration = ContinuousClock.now - start
            var outcome = Outcome()
            var found: [DynamoDBItem] = []
            for (index, id) in ids.enumerated() {
                let response = reply.responses.indices.contains(index) ? reply.responses[index] : DynamoDBBatchStatementResponse()
                if let error = response.error {
                    let message = Self.reasonText(code: error.code, message: error.message, statement: statements[index])
                    finishEntry(id, .failed(message, code: error.code), duration: duration)
                    if let item = error.item { addDetail(id, "The item as it is: " + (DynamoDBPartiQLLiteral.text(item) ?? DynamoDBJSON.text(item))) }
                    if outcome.failed == nil {
                        outcome.failed = index
                        outcome.message = message
                        problem = Problem(message: "Statement \(index + 1): " + message, range: statements[index].range)
                    }
                } else {
                    outcome.applied.append(index)
                    if reads {
                        if let item = response.item { found.append(item) }
                        finishEntry(id, .succeeded(response.item == nil ? "No item" : "1 item"), duration: duration, resultTitles: response.item == nil ? [] : ["Batch"])
                    } else {
                        finishEntry(id, .succeeded("Done"), duration: duration)
                    }
                }
            }
            if let units = DynamoDBConsoleText.units(reply.consumedCapacity), let last = ids.last {
                addDetail(last, "The batch used " + DynamoDBConsoleText.capacity(units) + ".")
            }
            if reads { showItems(found, title: "Batch", statements: statements) }
            return outcome
        } catch {
            return failAll(ids, error, statements: statements, duration: ContinuousClock.now - start, what: "batch")
        }
    }

    /// Sends the statements in one ExecuteTransaction. When DynamoDB cancels it, each statement's reason is logged under
    /// it: the one that failed and why, and the rest not applied.
    private func executeTransaction(_ statements: [DynamoDBConsoleStatement], client: DynamoDBClient) async -> Outcome {
        let ids = statements.map { beginEntry($0.written, line: $0.line) }
        let reads = !statements.contains(where: \.parsed.changesData)
        let request = DynamoDBExecuteTransactionRequest(transactStatements: statements.map {
            DynamoDBParameterizedStatement(statement: $0.sent, parameters: $0.parameters, returnsItemOnConditionFailure: !reads)
        }, returnConsumedCapacity: capacityReporting)
        let start = ContinuousClock.now
        do {
            let reply = try await client.send(request)
            let duration = ContinuousClock.now - start
            var found: [DynamoDBItem] = []
            for (index, id) in ids.enumerated() {
                if reads {
                    let item = reply.items.indices.contains(index) ? reply.items[index] : nil
                    if let item { found.append(item) }
                    finishEntry(id, .succeeded(item == nil ? "No item" : "1 item"), duration: duration, resultTitles: item == nil ? [] : ["Transaction"])
                } else {
                    finishEntry(id, .succeeded(statements[index].parsed.kind == .exists ? "Held" : "Done"), duration: duration)
                }
            }
            if let units = DynamoDBConsoleText.units(reply.consumedCapacity), let last = ids.last {
                addDetail(last, "The transaction used " + DynamoDBConsoleText.capacity(units) + ".")
            }
            if reads { showItems(found, title: "Transaction", statements: statements) }
            return Outcome(applied: Array(statements.indices))
        } catch let error as DynamoDBError where error.code == "TransactionCanceledException" && !error.cancellationReasons.isEmpty {
            let duration = ContinuousClock.now - start
            var outcome = Outcome()
            var reasons: [String] = []
            for (index, id) in ids.enumerated() {
                let reason = error.cancellationReasons.indices.contains(index) ? error.cancellationReasons[index] : nil
                guard let reason, !reason.isNone else {
                    finishEntry(id, .notApplied, duration: duration)
                    continue
                }
                let words = Self.reasonText(code: reason.code, message: reason.message, statement: statements[index])
                finishEntry(id, .failed(words, code: reason.code), duration: duration)
                if let item = reason.item { addDetail(id, "The item as it is: " + (DynamoDBPartiQLLiteral.text(item) ?? DynamoDBJSON.text(item))) }
                reasons.append("Statement \(index + 1): " + words)
                if outcome.failed == nil {
                    outcome.failed = index
                    problem = Problem(message: "", range: statements[index].range)
                }
            }
            outcome.message = "DynamoDB cancelled the transaction, so none of its statements were applied. " + reasons.joined(separator: " ")
            problem?.message = outcome.message ?? ""
            return outcome
        } catch {
            return failAll(ids, error, statements: statements, duration: ContinuousClock.now - start, what: "transaction")
        }
    }

    /// Why one statement of a batch or a transaction failed, in a sentence: its condition, a conflict, an item that's
    /// there already, or DynamoDB's code and words.
    static func reasonText(code: String, message: String?, statement: DynamoDBConsoleStatement) -> String {
        switch code {
        case "ConditionalCheckFailed", "ConditionalCheckFailedException":
            return statement.parsed.kind == .exists ? "Its EXISTS check found no item that meets its condition." : "Its condition wasn’t met."
        case "TransactionConflict", "TransactionConflictException":
            return "Another request was changing the item at the same time."
        case "DuplicateItem", "DuplicateItemException":
            return "An item with that key already exists."
        default:
            let words = message.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            let text = "DynamoDB refused it (\(code))" + (words.map { ": " + $0 } ?? "")
            return text.hasSuffix(".") ? text : text + "."
        }
    }

    /// Ends every entry of a batch or transaction DynamoDB refused as a whole (or that was stopped) with why.
    private func failAll(_ ids: [UUID], _ error: any Error, statements: [DynamoDBConsoleStatement], duration: Duration, what: String) -> Outcome {
        if error is CancellationError || Task.isCancelled {
            for id in ids { finishEntry(id, .stopped, duration: duration) }
            return Outcome(failed: 0, message: "Stopped.", wasStopped: true)
        }
        let message = DynamoDBConsoleText.message(error)
        let code = (error as? DynamoDBError).map { $0.code.hasPrefix(DynamoDBError.ownPrefix) ? nil : $0.code } ?? nil
        for id in ids { finishEntry(id, .failed(message, code: code), duration: duration) }
        problem = Problem(message: "The \(what) failed: " + message, range: nil)
        _ = connection.noteFailure(error)
        return Outcome(failed: 0, message: message)
    }

    /// The items a batch or transaction of reads found, in one result tab.
    private func showItems(_ items: [DynamoDBItem], title: String, statements: [DynamoDBConsoleStatement]) {
        guard !items.isEmpty else { return }
        let tables = Set(statements.compactMap(\.parsed.table))
        let table = tables.count == 1 ? tables.first : nil
        let keys = table.flatMap { connection.descriptions[$0]?.keyAttributeNames } ?? []
        let result = DynamoDBConsoleResult(title: title, statement: "", parameters: [], consistentRead: nil, table: table, keys: keys)
        result.append(items, nextToken: nil, capacity: nil)
        for statement in statements { noteAttributes(of: items, in: statement.parsed.table) }
        _ = addResult(result)
    }
}
