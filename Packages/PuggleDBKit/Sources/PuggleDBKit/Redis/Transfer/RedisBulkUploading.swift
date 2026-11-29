import Foundation

extension RedisBulkUpload {
    /// Runs the upload, reading `chunkSize` bytes of the file at a time (tests read less, to cut lines across chunks)
    /// and sending a pipeline early once its arguments reach `batchBytes` (tests send less, to keep their lines small).
    func run(session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             chunkSize: Int, batchBytes: Int = RedisBulkUpload.batchBytes) async throws -> TransferReport {
        var runner = RedisBulkUploadRunner(upload: self, session: session, stop: stop, progress: progress, batchBytesLimit: batchBytes)
        return try await runner.run(chunkSize: chunkSize)
    }
}

/// Runs one upload: lines read and split a few at a time, gathered into pipelines, each reply counted against its line.
struct RedisBulkUploadRunner {
    /// The name the upload’s own connection gives itself.
    static let connectionName = "PuggleDB upload"

    let upload: RedisBulkUpload
    let session: any RedisSession
    let stop: TransferStopSignal
    /// A pipeline is sent early once its arguments reach this many bytes.
    let batchBytesLimit: Int
    var reporter: ProgressReporter
    var report = TransferReport()
    /// The lines gathered for the next pipeline, in order: each a command, or why its line can’t run, so issues are
    /// recorded in the file’s order.
    private var batch: [(line: Int, command: RedisCommand?, failure: String?)] = []
    private var batchCommands = 0
    private var batchBytes = 0

    init(upload: RedisBulkUpload, session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         batchBytesLimit: Int = RedisBulkUpload.batchBytes) {
        self.upload = upload
        self.session = session
        self.stop = stop
        self.batchBytesLimit = batchBytesLimit
        reporter = ProgressReporter(send: progress)
    }

    mutating func run(chunkSize: Int) async throws -> TransferReport {
        let clock = ContinuousClock()
        let start = clock.now
        let isCluster = await RedisTransferTopology.isCluster(session)
        if isCluster, upload.database != 0 { throw TransferError(RedisExportPlanning.clusterDatabase) }
        var lines = try RedisTransferSources.lines(upload.input, chunkSize: chunkSize)
        reporter.progress.expectedBytes = lines.total
        reporter.reportNow()
        // On one server the commands run in order on a connection of their own, so SELECT and transactions work; in a
        // cluster each goes to its key’s node.
        let connection: (any RedisConnection)? = isCluster ? nil
            : try await session.openConnection(database: upload.database, on: nil, name: Self.connectionName)
        let runner: any RedisCommandRunner = connection ?? session.runner(database: 0)
        do {
            while let line = try lines.next() {
                try Task.checkCancellation()
                let number = lines.number
                do {
                    guard let arguments = try Self.arguments(line) else { continue }
                    if let refusal = Self.refusal(arguments, isCluster: isCluster) {
                        batch.append((number, nil, refusal))
                    } else {
                        let command = RedisCommand(arguments: arguments)
                        batch.append((number, command, nil))
                        batchCommands += 1
                        batchBytes += RedisTransferPipelines.size(command)
                    }
                } catch {
                    batch.append((number, nil, error.errorDescription ?? "The line couldn’t be read."))
                }
                if batchCommands >= RedisBulkUpload.batchSize || batchBytes >= batchBytesLimit || batch.count >= 2 * RedisBulkUpload.batchSize {
                    if stop.isStopped {
                        report.wasStopped = true
                        break
                    }
                    try await flush(on: runner)
                    reporter.progress.bytes = lines.consumed
                    reporter.report()
                }
            }
            if !report.wasStopped {
                if stop.isStopped, batchCommands > 0 {
                    report.wasStopped = true
                } else {
                    try await flush(on: runner)
                }
            }
        } catch {
            await connection?.close()
            throw error
        }
        await connection?.close()
        reporter.progress.bytes = lines.consumed
        reporter.progress.item = nil
        report.duration = start.duration(to: clock.now)
        reporter.reportNow()
        return report
    }

    /// Sends the gathered commands and counts each reply against its line.
    private mutating func flush(on runner: any RedisCommandRunner) async throws {
        guard !batch.isEmpty else { return }
        let commands = batch.compactMap(\.command)
        let replies = commands.isEmpty ? [] : try await runner.pipeline(commands)
        var next = 0
        for entry in batch {
            guard let command = entry.command else {
                fail(line: entry.line, entry.failure ?? "The line couldn’t be read.")
                continue
            }
            let reply = next < replies.count ? replies[next] : .error(RedisError(message: "ERR The server didn’t answer this command."))
            next += 1
            if let error = reply.error {
                fail(line: entry.line, error.text)
            } else if command.name == "EXEC", reply.isNull {
                fail(line: entry.line, "The transaction didn’t run, because a key it watched changed.")
            } else if command.name == "EXEC", let inner = reply.elements, let first = inner.compactMap(\.error).first {
                let failed = inner.filter { $0.error != nil }.count
                fail(line: entry.line, "\(TransferText.number(failed)) of the transaction’s \(TransferText.number(inner.count)) commands failed: \(first.text)")
            } else {
                report.documents += 1
            }
        }
        reporter.progress.documents += commands.count
        reporter.progress.item = batch.last.map { "line " + TransferText.number($0.line) }
        batch.removeAll(keepingCapacity: true)
        batchCommands = 0
        batchBytes = 0
    }

    private mutating func fail(line: Int, _ message: String) {
        report.failed += 1
        report.record(TransferIssue(location: RedisTransferText.line(line), message: message))
    }

    // MARK: Lines

    /// A line’s arguments; nil for a blank line or a comment (`#` first). Text that’s UTF-8 is split by
    /// `RedisCommandLine`; a line holding other bytes is split the same way, byte by byte, so they’re sent as they are.
    static func arguments(_ line: [UInt8]) throws(RedisCommandLineError) -> [Data]? {
        var start = 0
        var end = line.count
        while start < end, line[start] == 0x20 || line[start] == 0x09 { start += 1 }
        while end > start, line[end - 1] == 0x20 || line[end - 1] == 0x09 { end -= 1 }
        guard start < end, line[start] != UInt8(ascii: "#") else { return nil }
        let bytes = Array(line[start..<end])
        let arguments: [Data]
        if let text = String(bytes: bytes, encoding: .utf8) {
            arguments = try RedisCommandLine.split(text)
        } else {
            arguments = try RedisBulkUploadSplitter.split(bytes)
        }
        return arguments.isEmpty ? nil : arguments
    }

    /// Why a command can’t run in an upload, or nil: commands that don’t answer once (they would put every later reply
    /// out of step, so the client refuses the whole pipeline), commands that change or end the connection, and in a
    /// cluster, where commands share the session’s connections, `SELECT`, `AUTH` and transactions.
    static func refusal(_ arguments: [Data], isCluster: Bool) -> String? {
        func word(_ index: Int) -> String? {
            index < arguments.count ? String(decoding: arguments[index], as: UTF8.self).uppercased() : nil
        }
        let name = word(0) ?? ""
        let quoted = "“" + name + "”"
        switch name {
        case "SUBSCRIBE", "PSUBSCRIBE", "SSUBSCRIBE", "UNSUBSCRIBE", "PUNSUBSCRIBE", "SUNSUBSCRIBE", "MONITOR":
            return "\(quoted) can’t run in an upload: it waits for messages instead of answering once."
        case "QUIT", "RESET", "HELLO", "SYNC", "PSYNC", "REPLCONF":
            return "\(quoted) can’t run in an upload: it changes how the connection answers."
        case "CLIENT" where word(1) == "REPLY" && word(2) != "ON":
            return "“CLIENT REPLY” can’t run in an upload: it changes how the connection answers."
        case "SCRIPT" where word(1) == "DEBUG" && word(2) != "NO":
            return "“SCRIPT DEBUG” can’t run in an upload: it starts the Lua debugger."
        case "SELECT" where isCluster:
            return "“SELECT” can’t run in an upload to a cluster, which has only database 0."
        case "AUTH" where isCluster:
            return "“AUTH” can’t run in an upload to a cluster, where commands share the connection’s sign-in. Change the user in the connection’s settings."
        default:
            let transactions: Set<String> = ["MULTI", "EXEC", "DISCARD", "WATCH", "UNWATCH"]
            guard isCluster, transactions.contains(name) else { return nil }
            return "\(quoted) can’t run in an upload to a cluster, where each command goes to the node that holds its key."
        }
    }
}

/// Splits a line that isn’t UTF-8 into arguments exactly as `RedisCommandLine.split` splits text, byte by byte.
enum RedisBulkUploadSplitter {
    static func split(_ bytes: [UInt8]) throws(RedisCommandLineError) -> [Data] {
        var arguments: [Data] = []
        var index = 0
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C }
        func hexValue(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        while true {
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count else { return arguments }
            var current: [UInt8] = []
            var inDoubleQuotes = false
            var inSingleQuotes = false
            var done = false
            while !done {
                if inDoubleQuotes {
                    guard index < bytes.count else { throw .unbalancedQuotes }
                    let byte = bytes[index]
                    if byte == 0x5C, index + 3 < bytes.count, bytes[index + 1] == 0x78, let high = hexValue(bytes[index + 2]), let low = hexValue(bytes[index + 3]) {
                        current.append(high << 4 | low)
                        index += 4
                    } else if byte == 0x5C, index + 1 < bytes.count {
                        switch bytes[index + 1] {
                        case 0x6E: current.append(0x0A)
                        case 0x72: current.append(0x0D)
                        case 0x74: current.append(0x09)
                        case 0x62: current.append(0x08)
                        case 0x61: current.append(0x07)
                        default: current.append(bytes[index + 1])
                        }
                        index += 2
                    } else if byte == 0x22 {
                        if index + 1 < bytes.count, !isSpace(bytes[index + 1]) { throw .textAfterClosingQuote }
                        index += 1
                        done = true
                    } else {
                        current.append(byte)
                        index += 1
                    }
                } else if inSingleQuotes {
                    guard index < bytes.count else { throw .unbalancedQuotes }
                    let byte = bytes[index]
                    if byte == 0x5C, index + 1 < bytes.count, bytes[index + 1] == 0x27 {
                        current.append(0x27)
                        index += 2
                    } else if byte == 0x27 {
                        if index + 1 < bytes.count, !isSpace(bytes[index + 1]) { throw .textAfterClosingQuote }
                        index += 1
                        done = true
                    } else {
                        current.append(byte)
                        index += 1
                    }
                } else if index >= bytes.count || isSpace(bytes[index]) {
                    done = true
                } else if bytes[index] == 0x22 {
                    inDoubleQuotes = true
                    index += 1
                } else if bytes[index] == 0x27 {
                    inSingleQuotes = true
                    index += 1
                } else {
                    current.append(bytes[index])
                    index += 1
                }
            }
            arguments.append(Data(current))
        }
    }
}
