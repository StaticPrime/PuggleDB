import Foundation

extension RedisImportJob {
    /// Runs the import, reading `chunkSize` bytes of the file at a time.
    func run(session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             chunkSize: Int) async throws -> TransferReport {
        switch format {
        case .commands:
            return try await RedisBulkUpload(input: .file(file), database: database).run(session: session, stop: stop, progress: progress, chunkSize: chunkSize)
        case .jsonLines:
            var runner = RedisImportRunner(job: self, session: session, stop: stop, progress: progress)
            return try await runner.run(chunkSize: chunkSize)
        }
    }
}

enum RedisImportPlanning {
    /// A key file when the first line that isn’t blank is a JSON object, commands otherwise.
    static func detect(_ url: URL) -> RedisImportFormat? {
        guard var lines = try? RedisTransferSources.lines(.file(url), chunkSize: 64 * 1024) else { return nil }
        while let line = try? lines.next() {
            guard let first = line.first(where: { $0 != 0x20 && $0 != 0x09 }) else { continue }
            return first == UInt8(ascii: "{") ? .jsonLines : .commands
        }
        return nil
    }
}

/// Runs one import of a key file: lines read a batch at a time, each key’s existence checked when that matters, then
/// every key’s commands sent in pipelines, each reply counted against its key.
struct RedisImportRunner {
    /// The most lines read before their keys are written.
    static let batchLines = 500
    static let batchBytes = 4 << 20

    /// A key being written: it may go on in the next batch’s lines.
    private struct Key {
        enum State {
            case writing
            case skipped
            case failed
        }

        var source: RedisKey
        var target: RedisKey
        var line: Int
        var ttl: Int64?
        var writer: RedisTransferWriter
        var state = State.writing
        var isDump = false
        /// Whether its last line has been seen.
        var isClosed = false
        /// Whether any of its commands were sent, so a failure may have left part of it.
        var wroteSomething = false
    }

    let job: RedisImportJob
    let session: any RedisSession
    let stop: TransferStopSignal
    var reporter: ProgressReporter
    var report = TransferReport()
    private var current: Key?
    /// Set when a key that was already there ended the import.
    private var stoppedAtExistingKey = false

    init(job: RedisImportJob, session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void) {
        self.job = job
        self.session = session
        self.stop = stop
        reporter = ProgressReporter(send: progress)
    }

    private var runner: any RedisCommandRunner { session.runner(database: job.database) }

    mutating func run(chunkSize: Int) async throws -> TransferReport {
        if job.database != 0, await RedisTransferTopology.isCluster(session) { throw TransferError(RedisExportPlanning.clusterDatabase) }
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        let clock = ContinuousClock()
        let start = clock.now
        var lines = try RedisTransferSources.lines(.file(job.file), chunkSize: chunkSize)
        reporter.progress.expectedBytes = lines.total
        reporter.reportNow()
        var isAtEnd = false
        while !isAtEnd {
            try Task.checkCancellation()
            var records: [(line: Int, read: Result<RedisDumpFileRecord, TransferError>)] = []
            var bytes = 0
            while records.count < Self.batchLines, bytes < Self.batchBytes {
                guard let line = try lines.next() else {
                    isAtEnd = true
                    break
                }
                guard line.contains(where: { $0 != 0x20 && $0 != 0x09 }) else { continue }
                bytes += line.count
                records.append((lines.number, Result { () throws(TransferError) in try RedisDumpFileRecord.parse(line) }))
            }
            try await write(records, closesLast: isAtEnd)
            reporter.progress.bytes = lines.consumed
            reporter.progress.documents = report.documents
            reporter.report()
            if stoppedAtExistingKey { break }
            if !isAtEnd, stop.isStopped {
                report.wasStopped = true
                try await write([], closesLast: true)
                break
            }
        }
        report.wasStopped = report.wasStopped || stoppedAtExistingKey
        report.duration = start.duration(to: clock.now)
        reporter.progress.documents = report.documents
        reporter.reportNow()
        return report
    }

    /// Writes a batch of lines (each read, or why it couldn’t be). With `closesLast`, the batch’s last key (or the one
    /// carried over) is finished: nothing more of it follows. The batch’s issues are recorded in the order of their lines.
    private mutating func write(_ records: [(line: Int, read: Result<RedisDumpFileRecord, TransferError>)], closesLast: Bool) async throws {
        var issues: [(line: Int, issue: TransferIssue)] = []
        func issue(_ line: Int, _ key: RedisKey?, _ message: String) {
            issues.append((line, TransferIssue(location: RedisTransferText.line(line, key: key), message: message)))
        }
        defer {
            for entry in issues.sorted(by: { $0.line < $1.line }) { report.record(entry.issue) }
        }
        // Which keys are already there, when that matters.
        var exists: [Int: Bool] = [:]
        if job.existing != .replace {
            let starts = records.indices.filter { (try? records[$0].read.get())?.part == 1 }
            let names = starts.compactMap { try? records[$0].read.get().key }
            let replies = try await RedisTransferPipelines.send(names.map { RedisCommand("EXISTS", RedisArgument(job.rename.apply($0).bytes)) }, on: runner)
            for (index, reply) in zip(starts, replies) { exists[index] = (reply.int ?? 0) > 0 }
        }
        var keys: [Key] = current.map { [$0] } ?? []
        var commands: [RedisCommand] = []
        var owners: [Int] = []
        func add(_ more: [RedisCommand], for key: Int) {
            commands += more
            owners += Array(repeating: key, count: more.count)
            if !more.isEmpty { keys[key].wroteSomething = true }
        }
        for (index, entry) in records.enumerated() {
            let record: RedisDumpFileRecord
            switch entry.read {
            case .success(let read):
                record = read
            case .failure(let error):
                report.failed += 1
                issue(entry.line, nil, error.message)
                continue
            }
            if record.part == 1 {
                if let last = keys.indices.last, !keys[last].isClosed { add(close(&keys[last]), for: last) }
                var key = Key(source: record.key, target: job.rename.apply(record.key), line: entry.line, ttl: job.keepsTTLs ? record.ttl : nil,
                              writer: RedisTransferWriter(key: job.rename.apply(record.key).bytes, server: session.server))
                if let missing = RedisTransferTypes.missingSupport(for: record.type, on: session.server) {
                    key.state = .failed
                    report.failed += 1
                    issue(entry.line, record.key, missing)
                } else if exists[index] == true {
                    if job.existing == .stop {
                        issue(entry.line, record.key, "It’s already in the database, so the import stopped here.")
                        stoppedAtExistingKey = true
                        break
                    }
                    key.state = .skipped
                    report.skipped += 1
                }
                keys.append(key)
                let last = keys.count - 1
                if key.state == .writing, job.existing == .replace, !record.parts.contains(where: \.isDump) {
                    add([keys[last].writer.delete()], for: last)
                }
            } else {
                guard let last = keys.indices.last, keys[last].source == record.key, !keys[last].isClosed else {
                    report.failed += 1
                    issue(entry.line, record.key, "This line adds part \(record.part) to a key whose first line doesn’t come before it.")
                    continue
                }
            }
            let last = keys.count - 1
            guard keys[last].state == .writing else { continue }
            for part in record.parts {
                if case .dump(let payload, _) = part {
                    keys[last].isDump = true
                    add([keys[last].writer.restore(payload: payload, ttl: keys[last].ttl, replacing: job.existing == .replace)], for: last)
                } else {
                    add(keys[last].writer.commands(for: [part]), for: last)
                }
            }
        }
        if closesLast || stoppedAtExistingKey, let last = keys.indices.last, !keys[last].isClosed { add(close(&keys[last]), for: last) }
        let replies = try await RedisTransferPipelines.send(commands, on: runner)
        for (index, reply) in replies.enumerated() {
            guard let error = reply.error, keys[owners[index]].state == .writing else { continue }
            keys[owners[index]].state = .failed
            report.failed += 1
            issue(keys[owners[index]].line, keys[owners[index]].source, error.text)
        }
        // A key that failed part-way is removed rather than left half-written.
        var cleanup: [RedisCommand] = []
        for key in keys where key.isClosed || key.state == .failed {
            switch key.state {
            case .writing:
                report.documents += 1
                if !key.writer.leftOut.isEmpty {
                    issue(key.line, key.source, "It was imported without " + TransferText.list(key.writer.leftOut) + ".")
                }
            case .failed where key.wroteSomething:
                cleanup.append(key.writer.delete())
            case .failed, .skipped:
                break
            }
        }
        _ = try await RedisTransferPipelines.send(cleanup, on: runner)
        // A key whose last line isn’t in yet goes on in the next batch, whatever its state, so its lines are known.
        current = keys.last.flatMap { $0.isClosed ? nil : $0 }
        // A failed key was removed just now; its later lines are passed over and need no second removal.
        if current?.state == .failed { current?.wroteSomething = false }
    }

    /// What finishes a key once its last line is in: its time to live.
    private func close(_ key: inout Key) -> [RedisCommand] {
        key.isClosed = true
        guard key.state == .writing, !key.isDump, let ttl = key.ttl else { return [] }
        return [key.writer.expire(milliseconds: ttl)]
    }
}

extension RedisTransferPart {
    /// Whether it’s a whole key’s `DUMP` payload.
    var isDump: Bool {
        if case .dump = self { true } else { false }
    }
}
