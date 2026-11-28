import Foundation

extension PGScriptRunner {
    /// Runs the script reading it `chunkSize` bytes at a time (tests make it tiny, so statements and copy data cross
    /// chunk boundaries).
    func run(_ script: PGScript, on connection: any PostgresConnection, stop: TransferStopSignal, statement: @escaping @Sendable (StatementResult) -> Void,
             progress: @escaping @Sendable (TransferProgress) -> Void, chunkSize: Int) async throws -> TransferReport {
        var running = PGScriptRunning(options: options, connection: connection, stop: stop, statement: statement, progress: progress)
        return try await running.run(script, chunkSize: chunkSize)
    }
}

/// One run of a script.
struct PGScriptRunning {
    let options: PGScriptRunner.Options
    let connection: any PostgresConnection
    let stop: TransferStopSignal
    let statement: @Sendable (PGScriptRunner.StatementResult) -> Void
    var reporter: ProgressReporter
    var report = TransferReport()

    /// What a copy sends at a time.
    static let copyChunk = 1 << 20
    private static let savepoint = "puggledb_statement"

    init(options: PGScriptRunner.Options, connection: any PostgresConnection, stop: TransferStopSignal,
         statement: @escaping @Sendable (PGScriptRunner.StatementResult) -> Void, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.options = options
        self.connection = connection
        self.stop = stop
        self.statement = statement
        reporter = ProgressReporter(send: progress)
    }

    mutating func run(_ script: PGScript, chunkSize: Int) async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        let source: any ChunkSource
        switch script {
        case .text(let text): source = MemoryChunkSource(Array(text.utf8), chunkSize: chunkSize)
        case .file(let url): source = TextChunkSource(try FileChunkSource(url: url, chunkSize: chunkSize))
        }
        let reader = PGTransferBox(PGScriptReader(source))
        reporter.progress.expectedBytes = reader.value.total
        reporter.reportNow()
        if options.singleTransaction { _ = try await connection.execute("BEGIN", parameters: []) }
        var failedToEnd = false
        do {
            while let item = try reader.value.next() {
                try Task.checkCancellation()
                if stop.isStopped {
                    report.wasStopped = true
                    break
                }
                let ok = try await perform(item, reader: reader)
                reporter.progress.bytes = reader.value.consumed
                reporter.progress.documents = report.documents + report.failed + report.skipped
                reporter.report()
                if !ok, options.stopsOnError {
                    failedToEnd = true
                    break
                }
            }
            if options.singleTransaction {
                if failedToEnd {
                    await PGConnections.rollBack(connection)
                } else if await connection.transactionStatus != .idle {
                    _ = try await connection.execute("COMMIT", parameters: [])
                }
            }
        } catch {
            if options.singleTransaction { await PGConnections.rollBack(connection) }
            throw error
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.bytes = reader.value.consumed
        reporter.reportNow()
        return report
    }

    /// Runs one item. False when its statement failed.
    private mutating func perform(_ item: PGScriptItem, reader: PGTransferBox<PGScriptReader>) async throws -> Bool {
        let connection = connection
        switch item {
        case .command(let text, let line):
            report.skipped += 1
            var result = PGScriptRunner.StatementResult(line: line, commandTag: "")
            result.isSkipped = true
            statement(result)
            // Skipping `\connect` means what follows runs in this connection's database, which is worth saying.
            let name = text.split(separator: " ").first.map(String.init) ?? text
            if name == "\\connect" || name == "\\c" {
                report.record(TransferIssue(
                    location: "line " + TransferText.number(line),
                    message: "\(TransferText.quoted(text)) is a command for PostgreSQL’s own command-line client, so it was skipped: "
                        + "what follows ran in \(TransferText.quoted(connection.database))."
                ))
            }
            return true
        case .statement(let text, let line):
            return try await guarded(line: line, text: text) {
                if PGScriptRunning.copiesOut(text) {
                    // Its data has nowhere to go in a script: it's read and left.
                    return try await connection.copyOut(text) { _ in }
                }
                return try await connection.execute(text, parameters: []).last?.commandTag ?? ""
            }
        case .copyFromStdin(let text, let line):
            let ok = try await guarded(line: line, text: text) {
                try await connection.copyIn(text) {
                    try reader.value.copyData(maxBytes: PGScriptRunning.copyChunk).map { Data($0) }
                }
            }
            // A copy the server refused leaves its data in the script, to be passed over.
            while try reader.value.copyData(maxBytes: Self.copyChunk) != nil {}
            return ok
        }
    }

    /// Runs a statement and reports how it went. In one transaction that goes on after failures, each statement is
    /// behind a savepoint, so a failure takes back only that statement and the transaction can go on.
    private mutating func guarded(line: Int, text: String, _ body: () async throws -> String) async throws -> Bool {
        var usesSavepoint = false
        if options.singleTransaction, !options.stopsOnError {
            usesSavepoint = await connection.transactionStatus == .inTransaction
        }
        if usesSavepoint { _ = try await connection.execute("SAVEPOINT " + Self.savepoint, parameters: []) }
        do {
            let tag = try await body()
            if usesSavepoint, await connection.transactionStatus == .inTransaction {
                _ = try await connection.execute("RELEASE SAVEPOINT " + Self.savepoint, parameters: [])
            }
            report.documents += 1
            statement(PGScriptRunner.StatementResult(line: line, commandTag: tag))
            return true
        } catch let error as PGError {
            if usesSavepoint { _ = try? await connection.execute("ROLLBACK TO SAVEPOINT " + Self.savepoint, parameters: []) }
            let message = PGTransferErrors.message(error)
            report.failed += 1
            report.record(TransferIssue(location: "line " + TransferText.number(Self.line(of: error, in: text, startingAt: line)), message: message))
            statement(PGScriptRunner.StatementResult(line: line, commandTag: "", error: message))
            return false
        }
    }

    /// The line an error points at: the statement's own, moved down to the character the server names.
    static func line(of error: PGError, in text: String, startingAt line: Int) -> Int {
        guard let position = error.notice.position, position > 1 else { return line }
        var breaks = 0
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars.prefix(position - 1) {
            if scalar == "\n", previous != "\r" { breaks += 1 }
            if scalar == "\r" { breaks += 1 }
            previous = scalar
        }
        return line + breaks
    }

    /// Whether a statement is a `COPY … TO STDOUT`, whose data would come back to the client.
    static func copiesOut(_ text: String) -> Bool {
        let words = text.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
        guard words.first == "COPY", let to = words.lastIndex(of: "TO"), to + 1 < words.count else { return false }
        return words[to + 1] == "STDOUT"
    }
}
