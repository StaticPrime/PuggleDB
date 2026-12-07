import Foundation

/// One run of a script.
struct RelationalScriptRunning {
    let options: RelationalScriptRunner.Options
    let connection: any RelationalConnection
    let dialect: any RelationalDialect
    let isReadOnly: Bool
    let stop: TransferStopSignal
    let batch: @Sendable (RelationalScriptRunner.BatchResult) -> Void
    var reporter: ProgressReporter
    var report = TransferReport()

    init(options: RelationalScriptRunner.Options, connection: any RelationalConnection, dialect: any RelationalDialect, isReadOnly: Bool, stop: TransferStopSignal,
         batch: @escaping @Sendable (RelationalScriptRunner.BatchResult) -> Void, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.options = options
        self.connection = connection
        self.dialect = dialect
        self.isReadOnly = isReadOnly
        self.stop = stop
        self.batch = batch
        reporter = ProgressReporter(send: progress)
    }

    mutating func run(_ script: RelationalScript, chunkSize: Int) async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        var reader = try RelationalBatchReader(script: script, dialect: dialect, chunkSize: chunkSize)
        reporter.progress.expectedBytes = reader.total
        reporter.progress.expectedDocuments = reader.knownRuns
        reporter.reportNow()
        if options.singleTransaction { _ = try await connection.execute(dialect.transactionVerbs.begin) }
        var failedToEnd = false
        var transactionLost = false
        do {
            batches: while let next = try reader.next() {
                for repetition in 1...max(next.repeatCount, 1) {
                    try Task.checkCancellation()
                    if stop.isStopped {
                        report.wasStopped = true
                        break batches
                    }
                    var result = try await perform(next, repetition: repetition)
                    if result.error != nil, options.singleTransaction, await connection.transactionStatus != .inTransaction {
                        result.endedTransaction = true
                    }
                    finish(result)
                    reporter.progress.bytes = reader.consumed
                    reporter.progress.documents = report.documents + report.failed
                    reporter.report()
                    if result.error == nil { continue }
                    if result.endedTransaction {
                        transactionLost = true
                        break batches
                    }
                    if options.stopsOnError {
                        failedToEnd = true
                        break batches
                    }
                }
            }
            if options.singleTransaction, !transactionLost {
                if failedToEnd {
                    await RelationalConnections.rollBack(connection, dialect: dialect)
                } else if await connection.transactionStatus != .idle {
                    _ = try await connection.execute(dialect.transactionVerbs.commit)
                }
            }
        } catch {
            if options.singleTransaction { await RelationalConnections.rollBack(connection, dialect: dialect) }
            throw error
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.bytes = reader.consumed
        reporter.reportNow()
        return report
    }

    /// Runs one batch once: what it did, and its first error.
    private func perform(_ next: RelationalBatch, repetition: Int) async throws -> RelationalScriptRunner.BatchResult {
        var result = RelationalScriptRunner.BatchResult(line: next.startLine, repetition: repetition)
        if isReadOnly, let refusal = dialect.readOnlyRefusal(next.text) {
            result.error = refusal
            result.errorLine = next.startLine
            return result
        }
        do {
            for try await event in connection.run(next.text, parameters: [], options: RelationalExecuteOptions()) {
                switch event {
                case .resultEnded(let count, let summary):
                    result.summaries.append(summary.isEmpty ? "(" + TransferText.number(count) + (count == 1 ? " row)" : " rows)") : summary)
                case .rowsAffected(_, let summary):
                    if !summary.isEmpty { result.summaries.append(summary) }
                case .message(let message):
                    result.messages.append(message)
                    if message.isError, result.error == nil {
                        result.error = Self.text(of: message)
                        result.errorLine = Self.line(of: message, in: next)
                    }
                default:
                    break
                }
            }
            // Stopped between its events, a run ends without an error, as if the batch had run.
            try Task.checkCancellation()
        } catch let error where RelationalTransferErrors.isServerRefusal(error) || (error as? any RelationalServerError)?.isTimeout == true {
            if result.error == nil {
                result.error = RelationalTransferErrors.message(error)
                result.errorLine = RelationalTransferErrors.serverMessage(error).map { Self.line(of: $0, in: next) } ?? next.startLine
            }
        }
        return result
    }

    /// Counts a batch run, records its failure, and tells the caller.
    private mutating func finish(_ result: RelationalScriptRunner.BatchResult) {
        if let error = result.error {
            report.failed += 1
            let location = "line " + TransferText.number(result.errorLine ?? result.line)
            report.record(TransferIssue(location: location, message: error))
            if result.endedTransaction {
                report.record(TransferIssue(location: location, message: Self.endedTransactionSentence))
            }
        } else {
            report.documents += 1
        }
        batch(result)
    }

    /// The issue of a script whose transaction the server ended.
    static let endedTransactionSentence = "The server ended the script’s transaction here, so nothing before it was kept."

    /// The message, then its detail and hint.
    static func text(of message: RelationalMessage) -> String {
        [message.message, message.detail, message.hint.map { "Hint: " + $0 }].compactMap { $0 }.joined(separator: "\n")
    }

    /// The script’s line a message is about: the batch’s own line moved down by the message’s line in the batch (or the
    /// character it points at), unless it came from inside a procedure, whose lines are its own.
    static func line(of message: RelationalMessage, in batch: RelationalBatch) -> Int {
        if let procedure = message.procedure, !procedure.isEmpty { return batch.startLine }
        if let line = message.line, line >= 1 { return batch.startLine + line - 1 }
        guard let position = message.position, position > 1 else { return batch.startLine }
        var breaks = 0
        var previous: Unicode.Scalar?
        for scalar in batch.text.unicodeScalars.prefix(position - 1) {
            if scalar == "\n", previous != "\r" { breaks += 1 }
            if scalar == "\r" { breaks += 1 }
            previous = scalar
        }
        return batch.startLine + breaks
    }
}

/// A dialect whose scripts can hold statements one transaction can't keep whole: Redshift's TRUNCATE commits the
/// transaction it's in, with everything before it, and its VACUUM can't run inside one. A script run in one transaction
/// is read through first, before a connection opens or anything is sent, and refused with the dialect's sentence when
/// it holds any (`RelationalScriptRunner.singleTransactionRefusal`).
protocol RelationalSingleTransactionChecking: Sendable {
    /// Why one transaction can't keep the statement whole, in the kind's words; nil when it can.
    func singleTransactionProblem(_ statement: String) -> String?

    /// The sentence a script is refused with: why, for each statement one transaction can't keep, by the script's line
    /// it starts on, in the script's order; and how to run the script instead.
    func singleTransactionRefusal(_ problems: [(line: Int, problem: String)]) -> String
}

extension RelationalScriptRunner {
    /// The sentence a script run in one transaction is refused with when its dialect says one transaction can't keep
    /// some of its statements whole (`RelationalSingleTransactionChecking`); nil when it can, or when the run isn't in one
    /// transaction. The script is read through for it, a file a piece at a time, and nothing is sent. Stopped while it
    /// reads, it's nil, and the run stops before its first statement.
    func singleTransactionRefusal(dialect: any RelationalDialect, chunkSize: Int = ChunkSize.standard,
                                  stop: TransferStopSignal = TransferStopSignal()) throws -> String? {
        guard options.singleTransaction, let checking = dialect as? any RelationalSingleTransactionChecking else { return nil }
        var reader = try RelationalBatchReader(script: script, dialect: dialect, chunkSize: chunkSize)
        var problems: [(line: Int, problem: String)] = []
        while let batch = try reader.next() {
            try Task.checkCancellation()
            if stop.isStopped { return nil }
            if let problem = checking.singleTransactionProblem(batch.text) { problems.append((batch.startLine, problem)) }
        }
        return problems.isEmpty ? nil : checking.singleTransactionRefusal(problems)
    }
}

/// A dialect whose scripts carry state from one batch to the next (MySQL’s `DELIMITER`), so text that starts at a batch
/// splits the same way only when it starts in that state. A reader that splits a long script a piece at a time keeps it.
protocol RelationalResumableBatches: Sendable {
    /// The batches of `script`, which starts in `state` (nil at a script’s start), each with the state it starts in.
    func batches(in script: String, startingIn state: String?) throws -> [(batch: RelationalBatch, state: String?)]
}

/// A script’s batches, as the dialect splits it: all at once for text, or read from a file a little at a time, so only
/// the batch being run (and what follows it in the last chunk read) is in memory. Lines count from the script’s start.
struct RelationalBatchReader {
    private let dialect: any RelationalDialect
    private let source: (any ChunkSource)?
    /// Text not split yet; it starts where a batch starts.
    private var pending = ""
    /// UTF-8 bytes of a character cut by a chunk’s end.
    private var carry: [UInt8] = []
    /// Lines of the script before `pending`.
    private var linesBefore = 0
    /// Batches split and not handed out yet, their lines counted from the script’s start.
    private var ready: [RelationalBatch] = []
    private var isFinished = false
    /// Bytes to read before splitting again: it doubles while a long batch hasn’t ended, so splitting stays linear.
    private var readAhead = 0
    /// The least read before splitting.
    private let readSize: Int
    /// How many batch runs the script holds (a `GO 5` batch counts five), when it was split all at once.
    private(set) var knownRuns: Int?
    /// The state `pending` starts in, for a dialect whose scripts carry one (`RelationalResumableBatches`).
    private var state: String?

    /// The batches of text, split at once: throws the dialect’s sentence when it can’t be split.
    init(text: String, dialect: any RelationalDialect) throws {
        self.dialect = dialect
        source = nil
        ready = try dialect.batches(in: text)
        isFinished = true
        knownRuns = ready.reduce(0) { $0 + max($1.repeatCount, 1) }
        readSize = ChunkSize.standard
    }

    /// The batches of a file, `readSize` bytes or more at a time.
    init(source: any ChunkSource, dialect: any RelationalDialect, readSize: Int = ChunkSize.standard) {
        self.dialect = dialect
        self.source = source
        self.readSize = max(readSize, 1)
    }

    /// The batches of a script: its text split at once, or its file read `chunkSize` bytes or more at a time.
    init(script: RelationalScript, dialect: any RelationalDialect, chunkSize: Int) throws {
        switch script {
        case .text(let text): try self.init(text: text, dialect: dialect)
        case .file(let url): self.init(source: TextChunkSource(try FileChunkSource(url: url, chunkSize: chunkSize)), dialect: dialect, readSize: chunkSize)
        }
    }

    /// Bytes of a file read so far, and its size; nothing for text.
    var consumed: Int64 { source?.consumed ?? 0 }
    var total: Int64? { source?.total }

    mutating func next() throws -> RelationalBatch? {
        while ready.isEmpty {
            guard !isFinished, let source else { return nil }
            var bytes = carry
            carry = []
            var reachedEnd = false
            let wanted = max(readAhead, readSize)
            while bytes.count < wanted {
                guard let chunk = try source.nextChunk() else {
                    reachedEnd = true
                    break
                }
                bytes += chunk
            }
            let complete = reachedEnd ? bytes.count : Self.completePrefix(bytes)
            pending += String(decoding: bytes[..<complete], as: UTF8.self)
            carry = Array(bytes[complete...])
            if reachedEnd {
                ready = try split(pending).map { shifted($0.batch) }
                pending = ""
                isFinished = true
                continue
            }
            // A batch is whole once another starts after it; the last one waits for more text. A script that doesn’t
            // split yet (a client command cut in two) waits too.
            guard let batches = try? split(pending), batches.count >= 2, let last = batches.last else {
                readAhead = max(readAhead, readSize) * 2
                continue
            }
            readAhead = 0
            ready = batches.dropLast().map { shifted($0.batch) }
            let start = String.Index(utf16Offset: last.batch.range.location, in: pending)
            pending = String(pending[start...])
            linesBefore += last.batch.startLine - 1
            state = last.state
        }
        return ready.removeFirst()
    }

    /// The batches of `text`, which starts where a batch starts (in `state`), each with the state it starts in.
    private func split(_ text: String) throws -> [(batch: RelationalBatch, state: String?)] {
        if let resumable = dialect as? any RelationalResumableBatches { return try resumable.batches(in: text, startingIn: state) }
        return try dialect.batches(in: text).map { ($0, nil) }
    }

    private func shifted(_ batch: RelationalBatch) -> RelationalBatch {
        var batch = batch
        batch.startLine += linesBefore
        return batch
    }

    /// How many of the bytes make whole UTF-8 characters: a character cut at the end waits for the next chunk.
    static func completePrefix(_ bytes: [UInt8]) -> Int {
        var index = bytes.count
        var steps = 0
        while index > 0, steps < 4 {
            index -= 1
            steps += 1
            let byte = bytes[index]
            guard byte & 0xC0 == 0x80 else {
                let length = byte < 0x80 ? 1 : byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
                return bytes.count - index >= length ? bytes.count : index
            }
        }
        return bytes.count
    }
}
