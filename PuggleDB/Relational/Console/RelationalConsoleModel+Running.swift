import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// Running: ⌘↩, Run Batch, Run All and Check Syntax; reading the script with its script variables and included files;
/// the read-only, production and parameter checks before anything is sent; the batches streaming their messages and
/// results; and the plans the Plans area makes of them.
extension RelationalConsoleModel {
    /// What a run covers.
    enum RunScope: Equatable {
        /// ⌘↩: the selection, else the statement at the cursor.
        case cursor
        /// Run Batch (⌃⌘↩): the batch the cursor is in.
        case batch
        /// Run All (⇧⌘↩): every batch.
        case all
        /// Check Syntax (⌥⌘K): the selection, else every batch, checked by the server without running.
        case checkSyntax
    }

    /// How one batch went.
    struct BatchOutcome {
        var failed = false
        var stopped = false
        /// The console's connection was lost: nothing more can run on it.
        var lost = false
        var rows = 0
        /// Result sets that were plans (Include Actual Plan), for the Plans area.
        var planResults: [RelationalResult] = []
    }

    // MARK: Commands

    /// Run (⌘↩): the selection, else the statement at the cursor.
    func runAtCursor() { start(.cursor) }

    /// Run Batch (⌃⌘↩): the batch the cursor is in, its `GO 3` included.
    func runBatchAtCursor() { start(.batch) }

    /// Run All (⇧⌘↩): every batch, stopping at the first that fails unless the console keeps going.
    func runAll() { start(.all) }

    /// Check Syntax (⌥⌘K): the server reads the selection (else the script) without compiling or running it.
    func checkSyntax() { start(.checkSyntax) }

    private func start(_ scope: RunScope) {
        guard !isBusy, !isClosed else { return }
        activity = scope == .checkSyntax ? .checking : .running
        problem = nil
        editorProblemRange = nil
        endSnippetSession()
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.run(scope)
            self.activity = nil
            self.stopFinished()
        }
    }

    // MARK: A run

    private func run(_ scope: RunScope) async {
        guard let support = await waitForSupport(), let dialect else {
            problem = "“\(connection.name)” isn’t connected. Connect to it in the explorer, then run again."
            return
        }
        // A kind whose server can't check without running refuses before reading the script, so nothing is sent.
        if scope == .checkSyntax, let refusal = support.syntaxCheckRefusal {
            problem = refusal
            return
        }
        guard let (script, written) = await readForRun(scope, support: support) else { return }
        guard !script.batches.isEmpty else {
            problem = scope == .checkSyntax ? "There’s nothing to check: write a statement first." : "There’s nothing to run: write a statement first."
            if !script.notes.isEmpty {
                clearOutput()
                for note in script.notes { self.note(note.message) }
            }
            return
        }
        if connection.isReadOnly, scope != .checkSyntax, refuseOnReadOnly(script, support: support) { return }
        if scope != .checkSyntax, await refuseInOpenTransaction(script, support: support) { return }
        if connection.isProduction, scope != .checkSyntax, let first = script.batches.first(where: { dialect.changesData($0.text) }) {
            let goOn = await confirm("Run this on “\(connection.name)”, a production server?",
                                     "\(words.unit.capitalized) \((script.batches.firstIndex(of: first) ?? 0) + 1), from line \(first.startLine), changes data or structure. "
                                        + "Production connections ask before every change.", action: "Run")
            guard goOn, !isClosed else { return }
        }
        guard let prepared = await prepareParameters(script.batches, dialect: dialect), !isStopping else { return }
        if scope != .checkSyntax {
            let recorded = written.trimmingCharacters(in: .whitespacesAndNewlines)
            if !recorded.isEmpty { connection.workspace?.app?.queries.record(support.queryBody(recorded), target: target) }
        }
        guard let serverConnection = await readyConnection(), !isStopping else {
            if case .failed(let message) = connectionState { problem = "The console couldn’t connect to \(database): \(message)" }
            return
        }
        await perform(script, prepared: prepared, scope: scope, on: serverConnection, support: support, dialect: dialect)
    }

    /// The kind's support, once the connection is connected (a console opened as its connection connects waits).
    private func waitForSupport() async -> (any RelationalConsoleSupport)? {
        for _ in 0..<600 {
            if let support { return support }
            guard case .connecting = connection.state, !isClosed else { return support }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return support
    }

    private func perform(_ script: RelationalConsoleScript, prepared: [(sql: String, parameters: [RelationalParameter])], scope: RunScope,
                         on serverConnection: any RelationalConnection, support: any RelationalConsoleSupport, dialect: any RelationalDialect) async {
        clearOutput()
        pane = layout == .text ? .text : .messages
        runStarted()
        let clock = ContinuousClock()
        let started = clock.now
        let countersBefore = includesClientStatistics ? await support.clientCounters(of: serverConnection) : nil
        let plans = scope == .checkSyntax ? nil : connection.workspace?.plans
        var failed = false
        var stopped = false
        var lost = false
        var rows = 0
        // A manual commit's transaction begins before the first batch, ahead of the batches around the run, when the
        // batch may run in one and the server says none is open; before a later batch too, where the server's word says
        // the batch before it ended the transaction (`beginsTransaction(before:on:support:)`). Not while the session
        // holds table locks a begin would release (MySQL's LOCK TABLES): the batches run without one, as the run says once.
        let isManual = !isAutoCommit && scope != .checkSyntax
        var notedTableLocks = false
        func keepsTableLocks() -> Bool {
            guard let tableLocksNote else { return false }
            if !notedTableLocks {
                notedTableLocks = true
                note(tableLocksNote)
            }
            return true
        }
        if isManual, let first = script.batches.first, await beginsTransaction(before: first, on: serverConnection, support: support), !keepsTableLocks() {
            if await !runControl(dialect.transactionVerbs.begin, on: serverConnection) {
                finishRun(failed: true, stopped: false, rows: 0, elapsed: started.duration(to: clock.now))
                return
            }
        }
        let around = support.batchesAroundRun(options: sessionOptions, checkingSyntax: scope == .checkSyntax)
        let plansAround = plans?.batchesAroundRun(for: self) ?? (before: [], after: [])
        for sql in around.before + plansAround.before { await runAround(sql, on: serverConnection) }
        var noteIndex = 0
        func notes(before index: Int) {
            while noteIndex < script.notes.count, script.notes[noteIndex].beforeBatch <= index {
                note(script.notes[noteIndex].message)
                noteIndex += 1
            }
        }
        batches: for (index, batch) in script.batches.enumerated() {
            notes(before: index)
            if batch.repeatCount > 1 { note("Beginning execution loop: batch \(index + 1) runs \(batch.repeatCount.formatted()) times.") }
            var batchFailed = false
            var ran = 0
            for iteration in 1...batch.repeatCount {
                if isStopping || isClosed {
                    stopped = true
                    break batches
                }
                if isManual, index > 0 || iteration > 1 {
                    // A batch that would commit the open transaction by itself isn't sent, nor anything after it.
                    if await serverConnection.transactionStatus == .inTransaction, let refusal = support.openTransactionRefusal(forBatch: batch.text) {
                        showRefusal(refusal, of: batch)
                        let after = script.batches.count - index - 1
                        if after > 0 {
                            note("\(words.unit.capitalized) \(index + 1) wasn’t sent, so the \(after == 1 ? words.unit : words.units) after it didn’t run either.")
                        }
                        failed = true
                        break batches
                    }
                    if support.serverReportsTransactionStatus, await beginsTransaction(before: batch, on: serverConnection, support: support),
                       !keepsTableLocks(), await !runControl(dialect.transactionVerbs.begin, on: serverConnection) {
                        failed = true
                        lost = self.serverConnection !== serverConnection
                        break batches
                    }
                }
                plans?.runStarted(for: self, on: serverConnection, batch: batch.text, firstBatch: index == 0 && iteration == 1)
                let outcome = await runBatch(batch, number: index + 1, prepared: prepared[index], on: serverConnection, support: support, dialect: dialect)
                rows += outcome.rows
                ran += 1
                if scope != .checkSyntax { followTableLocks(after: batch, outcome: outcome, support: support) }
                if let plans { await plans.runFinished(for: self, results: outcome.planResults) }
                if outcome.lost {
                    lost = true
                    failed = true
                    break batches
                }
                if outcome.stopped {
                    stopped = true
                    break batches
                }
                batchFailed = batchFailed || outcome.failed
            }
            if batch.repeatCount > 1 { note("Batch execution completed \(ran.formatted()) \(ran == 1 ? "time" : "times").") }
            if batchFailed {
                failed = true
                let isLast = index == script.batches.count - 1
                if !isLast, batch.stopsOnError || !keepsGoingAfterErrors {
                    let reason = batch.stopsOnError ? "the script says to stop at an error (:on error exit)"
                        : "Run All stops at the first \(words.unit) that fails. To run the rest anyway, turn on Keep Going After Errors"
                    note("\(words.unit.capitalized) \(index + 1) failed, so the \(script.batches.count - index - 1 == 1 ? words.unit : words.units) after it didn’t run: "
                        + "\(reason).")
                    break batches
                }
            }
        }
        if !stopped, !lost { notes(before: script.batches.count) }
        if !lost {
            for sql in plansAround.after + around.after { await runAround(sql, on: serverConnection) }
            transactionStatus = await serverConnection.transactionStatus
        }
        if let countersBefore, !lost, let after = await support.clientCounters(of: serverConnection) { addTrial(after.since(countersBefore)) }
        if stopped { add(RelationalConsoleMessage(kind: .error, text: "Query was canceled: the server stopped the \(words.unit), and nothing after it ran.")) }
        finishRun(failed: failed, stopped: stopped, rows: rows, elapsed: started.duration(to: clock.now))
        if scope != .checkSyntax { noteCatalogChanges(in: script, dialect: dialect) }
    }

    /// Ends a run's output: "Commands completed successfully." when nothing else was said, the completion time, and the
    /// status bar's summary.
    private func finishRun(failed: Bool, stopped: Bool, rows: Int, elapsed: Duration) {
        if !messages.contains(where: { $0.kind != .note && $0.kind != .completion }), !failed, !stopped {
            add(RelationalConsoleMessage(kind: .success, text: "Commands completed successfully."))
        }
        if preferences.showsCompletionTime { add(RelationalConsoleMessage(kind: .completion, text: RelationalConsoleText.completionTime(Date()))) }
        let outcome: RelationalConsoleRunSummary.Outcome = stopped ? .stopped : (failed ? .failed : .succeeded)
        runFinished(RelationalConsoleRunSummary(outcome: outcome, elapsed: elapsed, rows: rows))
        if layout == .text {
            pane = .text
        } else if failed || stopped || results.isEmpty {
            pane = .messages
        } else if case .result = pane {
            // The first result is already in front.
        } else if let first = results.first {
            pane = .result(first.id)
        }
    }

    /// Runs one batch (one repetition of it), streaming what it sends into the messages and results.
    private func runBatch(_ batch: RelationalConsoleBatch, number: Int, prepared: (sql: String, parameters: [RelationalParameter]),
                          on serverConnection: any RelationalConnection, support: any RelationalConsoleSupport, dialect: any RelationalDialect) async
        -> BatchOutcome {
        var outcome = BatchOutcome()
        var current: RelationalConsoleResult?
        var plan: (columns: [RelationalColumn], rows: [RelationalRow])?
        var resultNumber = 0
        var notedLimit = false
        let plans = connection.workspace?.plans
        let clock = ContinuousClock()
        var lastShown = clock.now
        let options = RelationalExecuteOptions(maxValueLength: preferences.maxValueLength, exactNumbers: dialect.asksForExactNumbers())
        let cap = max(rowCapOverride ?? preferences.rowCap, 1)
        do {
            let events = serverConnection.run(prepared.sql, parameters: prepared.parameters, options: options)
            for try await event in events {
                switch event {
                case .columns(let columns):
                    current?.stopped()
                    current = nil
                    if plans?.isPlanResult(columns, for: self) == true {
                        plan = (columns, [])
                        continue
                    }
                    resultNumber += 1
                    guard results.count < Self.resultLimit else {
                        if !notedLimit {
                            notedLimit = true
                            note("A run keeps at most \(Self.resultLimit) result sets: the rows of the ones after that aren’t kept.")
                        }
                        continue
                    }
                    let result = RelationalConsoleResult(batch: number, number: resultNumber, batchText: batch.text, columns: columns, dialect: dialect,
                                                         unit: words.unit)
                    prepareGrid(of: result)
                    add(result)
                    current = result
                    if layout == .grid, results.count == 1 { pane = .result(result.id) }
                case .rows(let batchOfRows):
                    if plan != nil {
                        plan?.rows += batchOfRows.rows
                        continue
                    }
                    guard let result = current else { continue }
                    await take(batchOfRows, into: result, cap: cap)
                    if lastShown.duration(to: clock.now) > .milliseconds(250) {
                        lastShown = clock.now
                        result.showRows()
                        outputChanged()
                    }
                case .resultEnded(let rowCount, let summary):
                    if let finished = plan {
                        outcome.planResults.append(RelationalResult(columns: finished.columns, rows: finished.rows, rowsAffected: rowCount, summary: summary))
                        plan = nil
                        continue
                    }
                    if let result = current {
                        result.finish(rowCount: rowCount, summary: summary)
                        outcome.rows += result.rowCount
                        current = nil
                    } else {
                        outcome.rows += rowCount
                    }
                    if !summary.isEmpty { add(RelationalConsoleMessage(kind: .count, text: summary)) }
                case .rowsAffected(let count, let summary):
                    add(RelationalConsoleMessage(kind: .count, text: summary.isEmpty ? "(\(count.formatted()) \(count == 1 ? "row" : "rows") affected)" : summary))
                case .message(let message):
                    let place = place(of: message, in: batch, sent: prepared.sql)
                    if addServerMessage(message, place: place), message.isError {
                        outcome.failed = true
                        markFirstError(at: place.scriptLine)
                    }
                case .transactionStatus(let status):
                    transactionStatus = status
                case .databaseChanged(let name):
                    followDatabase(name)
                case .returnStatus, .outputParameters:
                    break
                }
            }
            current?.stopped()
            if isStopping { outcome.stopped = true }
        } catch is CancellationError {
            current?.stopped()
            outcome.stopped = true
        } catch {
            current?.stopped()
            outcome.failed = true
            if let error = error as? any RelationalServerError, error.isTimeout {
                add(RelationalConsoleMessage(kind: .error, text: error.serverMessage.message))
            } else if case DatabaseError.invalidWrite(let message) = error {
                add(RelationalConsoleMessage(kind: .error, text: message))
                problem = message
            } else {
                let message = OpenConnection.message(error)
                add(RelationalConsoleMessage(kind: .error, text: message))
                if (error as? DatabaseError)?.isConnectionFailure == true {
                    outcome.lost = true
                    connectionLost(message)
                }
            }
        }
        if makesTemporaryTables(batch.text, dialect: dialect) { madeTemporaryTables = true }
        outputChanged()
        return outcome
    }

    /// Adds rows to a result: kept up to the cap, where the console asks whether to fetch them all; past it only
    /// counted once the person chose Stop.
    private func take(_ rows: RelationalRowBatch, into result: RelationalConsoleResult, cap: Int) async {
        let all = fetchesAll.contains(result.id)
        guard !all, !isStopping else {
            result.add(rows, keeping: all)
            return
        }
        let room = cap - result.rows.count
        guard room < rows.rows.count else {
            result.add(rows, keeping: true)
            return
        }
        let kept = Array(rows.rows.prefix(max(room, 0)))
        if !kept.isEmpty {
            result.add(RelationalRowBatch(rows: kept, truncatedCells: rows.truncatedCells.filter { $0.row < kept.count }), keeping: true)
        }
        result.showRows()
        outputChanged()
        let rest = RelationalRowBatch(rows: Array(rows.rows.dropFirst(kept.count)),
                                      truncatedCells: Set(rows.truncatedCells.filter { $0.row >= kept.count }.map {
                                          RelationalCellIndex(row: $0.row - kept.count, column: $0.column)
                                      }))
        if await askToFetchAll(result) {
            result.add(rest, keeping: true)
        } else {
            result.add(rest, keeping: false)
            stop()
        }
    }

    /// Asks whether to fetch every row of a result past the cap, or stop the run; the run waits, and so does the server.
    private func askToFetchAll(_ result: RelationalConsoleResult) async -> Bool {
        fetchPause = RelationalConsoleFetchPause(result: result.id, title: result.title, kept: result.rows.count)
        if layout == .grid { pane = .result(result.id) }
        return await withCheckedContinuation { continuation in
            fetchContinuation = continuation
        }
    }

    /// Runs a batch of PuggleDB's own around a run (options on and off, Check Syntax's): its errors go to the messages.
    /// A run that was stopped still runs these, so the session is left as it was.
    private func runAround(_ sql: String, on serverConnection: any RelationalConnection) async {
        let messages = await Task { () -> [RelationalMessage] in
            var collected: [RelationalMessage] = []
            do {
                for try await event in serverConnection.run(sql, parameters: [], options: RelationalExecuteOptions()) {
                    if case .message(let message) = event, message.isError { collected.append(message) }
                }
            } catch {
                collected.append(RelationalMessage(severity: .error, message: OpenConnection.message(error)))
            }
            return collected
        }.value
        for message in messages { addServerMessage(message, place: RelationalConsoleMessagePlace(batchStartLine: 1)) }
    }

    /// Where in the script a message happened: the line its batch's line maps to (in an included file, the file and its
    /// line too), and the column on it when the message names one and the batch went as the script has it (`sent`);
    /// for a message from inside a procedure, the batch that called it.
    private func place(of message: RelationalMessage, in batch: RelationalConsoleBatch, sent: String) -> RelationalConsoleMessagePlace {
        if let procedure = message.procedure, !procedure.isEmpty {
            return RelationalConsoleMessagePlace(scriptLine: batch.startLine, batchStartLine: batch.startLine)
        }
        guard let line = message.line, line > 0, let origin = batch.origin(ofLine: line) else {
            return RelationalConsoleMessagePlace(batchStartLine: batch.startLine)
        }
        let column = origin.file == nil && sent == batch.text ? message.column.flatMap { Self.scriptColumn($0, onBatchLine: line, of: batch, in: script) } : nil
        return RelationalConsoleMessagePlace(scriptLine: origin.scriptLine, scriptColumn: column, file: origin.file,
                                             fileLine: origin.file == nil ? nil : origin.line, batchStartLine: batch.startLine)
    }

    /// The script's column (from 1, counting characters as the text shows them) of a column on one of a batch's lines:
    /// the same on the batch's later lines, and on its first, past what comes before the batch on that line of the script
    /// (`SELECT 1; SELECT nme` puts the second statement's column 8 at the script's 18). Nil when the batch isn't the
    /// script's text where it says it is.
    static func scriptColumn(_ column: Int, onBatchLine line: Int, of batch: RelationalConsoleBatch, in script: String) -> Int? {
        guard column > 0, line > 0, batch.isVerbatim(in: script) else { return nil }
        guard line == 1 else { return column }
        let text = script as NSString
        var lineStart = batch.range.location
        while lineStart > 0, ![0x0A, 0x0D].contains(text.character(at: lineStart - 1)) { lineStart -= 1 }
        return text.substring(with: NSRange(location: lineStart, length: batch.range.location - lineStart)).count + column
    }

    /// Underlines the line of the run's first error in the editor.
    private func markFirstError(at line: Int?) {
        guard editorProblemRange == nil, let line, let range = lineRange(line) else { return }
        editorProblemRange = range
    }

    /// The UTF-16 range of a script's line (from 1), without its line break.
    func lineRange(_ line: Int) -> NSRange? {
        let text = script as NSString
        var start = 0
        var current = 1
        while current < line {
            let next = text.range(of: "\n", range: NSRange(location: start, length: text.length - start))
            guard next.location != NSNotFound else { return nil }
            start = NSMaxRange(next)
            current += 1
        }
        var end = start
        while end < text.length, text.character(at: end) != 0x0A, text.character(at: end) != 0x0D { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Selects a script's line in the editor and puts the keyboard there: an error's line clicked in the messages.
    func selectLine(_ line: Int) {
        guard let range = lineRange(line) else { return }
        editorSelection = range
        if let editor {
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            editor.window?.makeFirstResponder(editor)
        }
    }

    /// Query ▸ Go to Next Error: the next error's line in the script, after the one shown last.
    func goToNextError() {
        let errors = messages.enumerated().filter { $0.element.kind == .error && $0.element.line != nil }
        guard !errors.isEmpty else { return }
        let next = errors.first { $0.offset > (shownErrorIndex ?? -1) } ?? errors[0]
        shownErrorIndex = next.offset
        if let line = next.element.line { selectLine(line) }
    }

    /// Whether the last run's messages hold an error with a line to go to.
    var hasErrorLines: Bool { messages.contains { $0.kind == .error && $0.line != nil } }

    // MARK: Reading the script

    /// The script (or the part a run covers) read into batches, asking for script variables and included files it
    /// needs; nil when it can't be run (the problem is shown) or a question was cancelled.
    func readForRun(_ scope: RunScope, support: any RelationalConsoleSupport) async -> (RelationalConsoleScript, String)? {
        var asked: Set<String> = []
        for _ in 0..<24 {
            let text = script
            let requests = RelationalConsoleFileRequests()
            let options = RelationalConsoleScriptOptions(variables: scriptVariables, runsScriptCommands: usesScriptCommands, readFile: fileReader(requests))
            do {
                return try read(text, scope: scope, options: options, support: support)
            } catch let error as RelationalConsoleScriptError {
                if let path = requests.needed {
                    guard await grantFile(path, line: error.line) else { return nil }
                    continue
                }
                if case .undefinedVariable(let name) = error.kind, usesScriptCommands, !asked.contains(name.lowercased()) {
                    let names = undefinedVariables(in: text, first: name).filter { !asked.contains($0.lowercased()) }
                    names.forEach { asked.insert($0.lowercased()) }
                    guard await askForVariables(names) else { return nil }
                    continue
                }
                showScriptError(error)
                return nil
            } catch {
                problem = OpenConnection.message(error)
                return nil
            }
        }
        return nil
    }

    private func read(_ text: String, scope: RunScope, options: RelationalConsoleScriptOptions, support: any RelationalConsoleSupport) throws
        -> (RelationalConsoleScript, String)? {
        let length = (text as NSString).length
        let selection = editorSelection
        let hasSelection = selection.length > 0 && NSMaxRange(selection) <= length
        switch scope {
        case .cursor:
            if hasSelection { return (try support.readScript(text, range: selection, options: options), (text as NSString).substring(with: selection)) }
            guard let statement = editorSyntax.statement(at: min(selection.location, length), in: text) else {
                problem = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "There’s nothing to run: write a statement first."
                    : "There’s no statement at the cursor: put it in one, or select what to run."
                return nil
            }
            return (try support.readScript(text, range: statement.range, options: options), statement.text)
        case .batch:
            guard let read = try support.readBatch(at: min(selection.location, length), in: text, options: options), let batch = read.batches.first else {
                problem = "There’s no batch at the cursor: put it in one, between GO lines."
                return nil
            }
            return (read, NSMaxRange(batch.range) <= length ? (text as NSString).substring(with: batch.range) : batch.text)
        case .all:
            return (try support.readScript(text, range: nil, options: options), text)
        case .checkSyntax:
            if hasSelection { return (try support.readScript(text, range: selection, options: options), (text as NSString).substring(with: selection)) }
            return (try support.readScript(text, range: nil, options: options), text)
        }
    }

    /// Shows why the script can't be sent: over the panes, underlined in the script, and in the messages.
    func showScriptError(_ error: RelationalConsoleScriptError) {
        problem = error.errorDescription
        let length = (script as NSString).length
        if error.range.length > 0, NSMaxRange(error.range) <= length {
            editorProblemRange = error.range
        } else if let line = lineRange(error.line) {
            editorProblemRange = line
        }
    }

    /// The script variables the script uses, in order of first use, that neither `:setvar` nor the console gives a value
    /// (starting with `first`, the one reading the script stopped at).
    private func undefinedVariables(in text: String, first: String) -> [String] {
        var names = [first]
        let source = text as NSString
        var set: Set<String> = []
        for token in editorSyntax.tokens(in: text) where token.kind == .directive {
            let word = source.substring(with: token.range)
            if word.lowercased().hasPrefix(":setvar") {
                let parts = word.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count > 1 { set.insert(parts[1].lowercased()) }
            } else if word.hasPrefix("$("), word.hasSuffix(")") {
                let name = String(word.dropFirst(2).dropLast())
                let known = set.contains(name.lowercased()) || scriptVariables.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
                if !known, !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
            }
        }
        return names
    }

    /// Asks for script variables' values (the Script Variables sheet); false when cancelled.
    private func askForVariables(_ names: [String]) async -> Bool {
        guard !names.isEmpty else { return false }
        let typed: [String: String]?
        if let variablePrompt {
            typed = await variablePrompt(names)
        } else {
            let fields = names.map { RelationalParameterField(key: "$(\($0))") }
            let remembered = Dictionary(uniqueKeysWithValues: names.map { ("$(\($0))", Optional(scriptVariables[$0] ?? "")) })
            let answered = await RelationalConsoleSheets.askForScriptVariables(fields, remembered: remembered, over: hostWindow)
            typed = answered.map { values in
                Dictionary(uniqueKeysWithValues: values.map { (String($0.key.dropFirst(2).dropLast()), ($0.value ?? "")) })
            }
        }
        guard let typed else { return false }
        scriptVariables.merge(typed) { _, new in new }
        return true
    }

    /// Reads included files: those the person chose, else beside the script's own file when PuggleDB may read there;
    /// otherwise it notes the file is needed (the console then asks for it).
    private func fileReader(_ requests: RelationalConsoleFileRequests) -> @Sendable (String) throws -> String {
        let granted = grantedFiles
        let folder = fileURL?.deletingLastPathComponent()
        return { path in
            if let url = granted[path] { return try RelationalConsoleFiles.read(url) }
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : folder.map { URL(fileURLWithPath: path, relativeTo: $0) }
            if let url, let text = try? RelationalConsoleFiles.read(url) { return text }
            requests.need(path)
            throw RelationalConsoleFileNeeded(path: path)
        }
    }

    /// Asks for a file the script includes, in an open panel (the self-test answers instead); false when cancelled.
    private func grantFile(_ path: String, line: Int) async -> Bool {
        let url: URL?
        if let filePrompt {
            url = await filePrompt(path, line)
        } else {
            url = await RelationalConsoleFiles.choose(path, line: line, folder: fileURL?.deletingLastPathComponent(), over: hostWindow)
        }
        guard let url else {
            problem = "Line \(line) includes “\(path)”, which wasn’t chosen, so nothing ran."
            return false
        }
        grantedFiles[path] = url
        return true
    }

    // MARK: Checks before sending

    /// On a read-only connection, refuses a script with a statement that would change something, before anything is
    /// sent: the sentence over the panes and in the messages, the statement underlined. True when it refused.
    private func refuseOnReadOnly(_ script: RelationalConsoleScript, support: any RelationalConsoleSupport) -> Bool {
        for batch in script.batches {
            guard let refusal = support.readOnlyRefusal(forBatch: batch.text) else { continue }
            clearOutput()
            showRefusal(refusal.message, of: batch, at: refusal.range)
            return true
        }
        return false
    }

    /// A manual commit's open transaction keeps a run from starting when its first batch would commit that transaction
    /// by itself (`RelationalConsoleSupport.openTransactionRefusal(forBatch:)`), as the server says one is open: nothing
    /// is sent. A later batch is refused as the run reaches it.
    private func refuseInOpenTransaction(_ script: RelationalConsoleScript, support: any RelationalConsoleSupport) async -> Bool {
        guard !isAutoCommit, let first = script.batches.first, let refusal = support.openTransactionRefusal(forBatch: first.text),
              let serverConnection, await serverConnection.transactionStatus == .inTransaction else { return false }
        clearOutput()
        showRefusal(refusal, of: first)
        return true
    }

    /// Shows why a batch isn't sent: in the messages at its line, as the console's problem, and in the editor, on the
    /// part of the batch in `range` (the whole batch when nil).
    private func showRefusal(_ message: String, of batch: RelationalConsoleBatch, at range: NSRange? = nil) {
        problem = message
        add(RelationalConsoleMessage(kind: .error, text: message, line: batch.startLine))
        if batch.isVerbatim(in: script) {
            let part = range ?? NSRange(location: 0, length: (batch.text as NSString).length)
            editorProblemRange = NSRange(location: batch.range.location + part.location, length: part.length)
        } else {
            editorProblemRange = lineRange(batch.startLine)
        }
        pane = layout == .text ? .text : .messages
    }

    /// Whether a manual commit's BEGIN goes before a batch: the batch may run in a transaction, and the connection says
    /// none is open (`RelationalConsoleSupport.serverReportsTransactionStatus` tells whether that's the server's word).
    private func beginsTransaction(before batch: RelationalConsoleBatch, on serverConnection: any RelationalConnection,
                                   support: any RelationalConsoleSupport) async -> Bool {
        guard !support.mustRunOutsideTransaction(batch.text) else { return false }
        return await serverConnection.transactionStatus == .idle
    }

    /// Follows the session's table locks after a batch ran (`RelationalConsoleSupport.tableLocks(after:)`), erring
    /// toward holding them: locks a batch takes count unless the server said it failed (a stopped one may have taken
    /// them), and they're let go only by a batch that ran to its end without an error. A lost connection let them go.
    private func followTableLocks(after batch: RelationalConsoleBatch, outcome: BatchOutcome, support: any RelationalConsoleSupport) {
        guard !outcome.lost, let locks = support.tableLocks(after: batch.text) else { return }
        switch locks {
        case .taken(let note):
            if !outcome.failed { tableLocksNote = note }
        case .released:
            if !outcome.failed, !outcome.stopped { tableLocksNote = nil }
        }
    }

    /// The batches as they're sent, after asking for the values of the parameters they use without declaring them
    /// (`@id`); nil when that was cancelled.
    private func prepareParameters(_ batches: [RelationalConsoleBatch], dialect: any RelationalDialect) async -> [(sql: String, parameters: [RelationalParameter])]? {
        var names: [String] = []
        for batch in batches {
            for name in dialect.parameterNames(in: batch.text) where !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                names.append(name)
            }
        }
        guard !names.isEmpty else { return batches.map { ($0.text, []) } }
        // Settings' warning: the server refuses a request with more parameters than it takes.
        if let limit = preferences.parameterLimit, let most = batches.map({ dialect.parameterNames(in: $0.text).count }).max(), most > limit {
            guard await confirm("A batch uses \(most.formatted()) parameters",
                                "The server takes at most \(limit.formatted()) parameters in one request, so it will refuse this batch. Send it anyway?",
                                action: "Send Anyway") else { return nil }
        }
        let typed: [String: String?]?
        if let parameterPrompt {
            typed = await parameterPrompt(names, parameterValues)
        } else {
            typed = await RelationalParametersSheet.ask(names.map { RelationalParameterField(key: $0) }, remembered: parameterValues, action: "Run",
                                                        over: hostWindow)
        }
        guard let typed else { return nil }
        parameterValues.merge(typed) { _, new in new }
        return batches.map { dialect.prepare($0.text, values: typed) }
    }

    // MARK: After a run

    /// After DDL the run sent, completions and the explorer read the catalog again (and the databases, when one was
    /// made, dropped or renamed).
    private func noteCatalogChanges(in script: RelationalConsoleScript, dialect: any RelationalDialect) {
        var objects = false
        var databases = false
        for batch in script.batches {
            let text = batch.text as NSString
            let words = dialect.tokens(in: batch.text).filter { $0.kind != .comment }.map { text.substring(with: $0.range).lowercased() }
            for (index, word) in words.enumerated() {
                switch word {
                case "create", "alter", "drop":
                    objects = true
                    if index + 1 < words.count, words[index + 1] == "database" { databases = true }
                case "sp_rename", "restore":
                    objects = true
                    databases = databases || word == "restore"
                default:
                    break
                }
            }
        }
        guard objects else { return }
        loadCatalog()
        guard let explorer = (hostWindow?.windowController as? RelationalWindowController)?.explorer else { return }
        if databases {
            explorer.noteDatabasesChanged(on: connection)
        } else {
            explorer.noteCatalogChange(on: connection, database: database)
        }
    }

    /// Whether a batch makes temporary tables (`CREATE TABLE #name`, `SELECT … INTO #name`, and on Amazon Redshift
    /// `CREATE TEMP TABLE` too: `RedshiftSessionScripts`), which a new connection wouldn't have.
    private func makesTemporaryTables(_ sql: String, dialect: any RelationalDialect) -> Bool {
        if dialect.kind == .redshift, RedshiftSessionScripts.makesTemporaryTables(sql) { return true }
        guard sql.contains("#") else { return false }
        let text = sql as NSString
        let tokens = dialect.tokens(in: sql).filter { $0.kind != .comment }
        for index in tokens.indices.dropFirst() {
            let word = text.substring(with: tokens[index].range)
            guard word.hasPrefix("#") || word.hasPrefix("[#") else { continue }
            let before = text.substring(with: tokens[index - 1].range).lowercased()
            if before == "table" || before == "into" { return true }
        }
        return false
    }

    // MARK: Plans

    /// Show Estimated Plan (⇧⌘E) or Show Actual Plan (⌥⇧⌘E): the Plans area makes the plan of the selection, else of
    /// the statement at the cursor, on the console's own connection (its temporary tables and options count), and the
    /// console's Plan pane shows it. An actual plan runs the batch in a transaction that's rolled back, so while the console
    /// has a transaction open it's refused, unless the kind can run it behind a savepoint (MySQL, SQL Server). While its
    /// session holds table locks, a plan whose transaction's begin would release them is refused before anything is sent
    /// (`RelationalConsoleSupport.tableLocksPlanRefusal(forBatch:analyze:)`).
    func explain(analyze: Bool) {
        guard !isBusy, !isClosed, let plans = connection.workspace?.plans else { return }
        activity = .explaining
        problem = nil
        editorProblemRange = nil
        runTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activity = nil
                self.stopFinished()
            }
            guard let support = await self.waitForSupport() else {
                self.problem = "“\(self.connection.name)” isn’t connected. Connect to it in the explorer, then try again."
                return
            }
            guard let (script, _) = await self.readForRun(.cursor, support: support) else { return }
            guard let first = script.batches.first else {
                self.problem = "There’s no statement to plan: write one first."
                return
            }
            if script.batches.count > 1 {
                self.problem = "The selection holds \(script.batches.count) \(self.words.units), and plans are made one \(self.words.unit) at a time: this is the first one’s."
            }
            guard let serverConnection = await self.readyConnection() else {
                if case .failed(let message) = self.connectionState { self.problem = "The console couldn’t connect to \(self.database): \(message)" }
                return
            }
            // A plan that would begin a transaction, releasing the session's table locks, isn't made: nothing is sent.
            if self.tableLocksNote != nil, await serverConnection.transactionStatus == .idle,
               let refusal = support.tableLocksPlanRefusal(forBatch: first.text, analyze: analyze) {
                self.problem = refusal
                return
            }
            self.showsResults = true
            self.pane = .plan
            await plans.explain(first.text, analyze: analyze, for: self, on: serverConnection)
            self.transactionStatus = await serverConnection.transactionStatus
        }
    }

    /// The console's plan, as the Plans area keeps it (its last Show Estimated Plan or Show Actual Plan, or a run's actual
    /// plan).
    var plan: RelationalPlanDocument? { connection.workspace?.plans.plan(for: self) }
}

// MARK: - Included files

/// The files a script tried to include that PuggleDB may not read yet, noted as reading goes.
nonisolated final class RelationalConsoleFileRequests: @unchecked Sendable {
    // Unchecked: every access goes through `lock`.
    private let lock = NSLock()
    private var path: String?

    func need(_ path: String) {
        lock.withLock { if self.path == nil { self.path = path } }
    }

    /// The first file that was needed.
    var needed: String? { lock.withLock { path } }
}

/// Thrown by the console's file reader for a file it may not read yet.
nonisolated struct RelationalConsoleFileNeeded: LocalizedError {
    let path: String

    var errorDescription: String? { "PuggleDB may not read “\(path)” until you choose it." }
}

/// Reading the files scripts include, and asking for them.
enum RelationalConsoleFiles {
    /// A text file's text: UTF-8 (with or without a byte order mark), else UTF-16 by its byte order mark, else Latin 1.
    nonisolated static func read(_ url: URL) throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return text(of: data)
    }

    /// Text from a file's bytes, in whatever encoding scripts come in.
    nonisolated static func text(of data: Data) -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]), let text = String(data: data.dropFirst(3), encoding: .utf8) { return text }
        if bytes.starts(with: [0xFF, 0xFE]), let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) { return text }
        if bytes.starts(with: [0xFE, 0xFF]), let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) { return text }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Asks for a file a script includes with an open panel over the window, starting in the script's folder; nil when
    /// cancelled.
    static func choose(_ path: String, line: Int, folder: URL?, over window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose an Included File"
        panel.message = "Line \(line) of the script includes “\(path)”. Choose it, so PuggleDB can read it."
        panel.prompt = "Include"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let folder { panel.directoryURL = folder }
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = panel.runModal()
        }
        return response == .OK ? panel.url : nil
    }
}
