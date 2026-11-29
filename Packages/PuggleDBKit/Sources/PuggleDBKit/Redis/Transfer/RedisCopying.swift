import Foundation

extension RedisCopyJob {
    /// Runs the copy, with keys of more than `wholeElements` elements going by type (tests use fewer, to keep their keys
    /// small).
    func run(from source: any RedisSession, to target: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             wholeElements: Int) async throws -> TransferReport {
        var runner = RedisCopyRunner(job: self, source: source, target: target, stop: stop, progress: progress, wholeElements: wholeElements)
        return try await runner.run()
    }
}

/// Runs one copy, a batch of keys at a time: within one connection with `COPY` where it can, then whole with `DUMP` and
/// `RESTORE`, then by type for what’s left (keys too large to hold whole, and payloads the target refused).
struct RedisCopyRunner {
    /// A key with more elements than this goes by type, a part at a time, rather than whole.
    static let wholeElements = 100_000
    /// A string longer than this goes by type, a part at a time, rather than whole.
    static let wholeBytes = 64 << 20
    /// The most `DUMP` payloads held at once.
    static let dumpBatch = 100
    /// About the most bytes of `DUMP` payloads held at once.
    static let dumpBytes = 32 << 20

    /// A key on its way: its facts and its name in the target.
    private struct Item {
        var facts: RedisTransferFacts
        var target: RedisKey
    }

    let job: RedisCopyJob
    let source: any RedisSession
    let target: any RedisSession
    let stop: TransferStopSignal
    /// A key with more elements than this goes by type, a part at a time.
    let wholeElementsLimit: Int
    var reporter: ProgressReporter
    var report = TransferReport()
    private var scanner: RedisTransferScanner
    private var copyWorks = false
    private var dumpsWork = true
    /// Why keys can’t go whole, once the target or the source has refused it for all of them.
    private var wholeRefusal: String?
    private var sameDatabase = false
    private var targetIsCluster = false
    private var copiedWithCopy = 0
    private var copiedWhole = 0
    private var copiedByType = 0
    private var stoppedAtExistingKey = false

    init(job: RedisCopyJob, source: any RedisSession, target: any RedisSession, stop: TransferStopSignal,
         progress: @escaping @Sendable (TransferProgress) -> Void, wholeElements: Int = RedisCopyRunner.wholeElements) {
        self.job = job
        self.source = source
        self.target = target
        self.stop = stop
        wholeElementsLimit = wholeElements
        reporter = ProgressReporter(send: progress)
        scanner = RedisTransferScanner(session: source, filter: job.filter)
    }

    private var sourceRunner: any RedisCommandRunner { source.runner(database: job.filter.database) }
    private var targetRunner: any RedisCommandRunner { target.runner(database: job.targetDatabase) }
    private var copied: Int { copiedWithCopy + copiedWhole + copiedByType }

    mutating func run() async throws -> TransferReport {
        if job.filter.database < 0 || job.targetDatabase < 0 { throw TransferError("Choose databases numbered 0 or more.") }
        targetIsCluster = await RedisTransferTopology.isCluster(target)
        if job.filter.database != 0, await RedisTransferTopology.isCluster(source) { throw TransferError(RedisExportPlanning.clusterDatabase) }
        if job.targetDatabase != 0, targetIsCluster { throw TransferError(RedisExportPlanning.clusterDatabase) }
        if target.profile.isReadOnly { throw DatabaseError.readOnly }
        let sameSession = source === target
        sameDatabase = sameSession && job.filter.database == job.targetDatabase
        if sameDatabase, job.rename.keepsNames {
            throw TransferError("The keys would be copied onto themselves. Choose another database, or rename them with a prefix.")
        }
        copyWorks = sameSession && source.server.version >= RedisVersion(6, 2)
        let clock = ContinuousClock()
        let start = clock.now
        reporter.progress.expectedDocuments = try await RedisTransferCounts.expected(job.filter, session: source)
        reporter.reportNow()
        let wanted = RedisTransferFactFinder.Wanted(lengths: true, expiryTimes: job.keepsTTLs)
        while let keys = try await scanner.next() {
            if stop.isStopped {
                report.wasStopped = true
                break
            }
            let facts = try await RedisTransferFactFinder.facts(for: keys, runner: sourceRunner, server: source.server, types: job.filter.types, wanted: wanted,
                                                                now: RedisTransferClock.now())
            try await copy(facts)
            reporter.progress.documents = copied
            reporter.report()
            if stoppedAtExistingKey { break }
        }
        report.documents = copied
        report.wasStopped = report.wasStopped || stoppedAtExistingKey
        for (name, count) in [("Copied with COPY", copiedWithCopy), ("Copied whole with DUMP and RESTORE", copiedWhole), ("Copied by type", copiedByType)] where count > 0 {
            report.parts.append(TransferReport.Part(name: name, documents: count))
        }
        report.duration = start.duration(to: clock.now)
        reporter.progress.documents = copied
        reporter.reportNow()
        return report
    }

    // MARK: A batch

    private mutating func copy(_ facts: [RedisTransferFacts]) async throws {
        var items: [Item] = []
        for fact in facts {
            let name = job.rename.apply(fact.key)
            if sameDatabase, name == fact.key {
                fail(fact.key, "Its new name is its own, so it would be copied onto itself.")
                continue
            }
            if let missing = RedisTransferTypes.missingSupport(for: fact.type, on: target.server) {
                fail(fact.key, missing)
                continue
            }
            items.append(Item(facts: fact, target: name))
        }
        items = try await leaveOutExisting(items)
        if copyWorks { items = try await copyWithCopy(items) }
        if dumpsWork { items = try await copyWhole(items) }
        try await copyByType(items)
    }

    /// Without replacing, the keys already in the target are skipped, or the copy stops at the first of them.
    private mutating func leaveOutExisting(_ items: [Item]) async throws -> [Item] {
        guard job.existing != .replace, !items.isEmpty else { return items }
        let replies = try await RedisTransferPipelines.send(items.map { RedisCommand("EXISTS", RedisArgument($0.target.bytes)) }, on: targetRunner)
        var kept: [Item] = []
        for (item, reply) in zip(items, replies) {
            guard (reply.int ?? 0) > 0 else {
                kept.append(item)
                continue
            }
            if job.existing == .stop {
                report.record(TransferIssue(location: RedisTransferText.key(item.facts.key),
                                            message: "\(TransferText.quoted(item.target.text, limit: 80)) is already in the target, so the copy stopped here."))
                stoppedAtExistingKey = true
                return kept
            }
            report.skipped += 1
        }
        return kept
    }

    /// Copies within one connection with `COPY` (Redis 6.2 and later): across databases outside a cluster, and within a
    /// cluster when both names share a slot. Returns the keys `COPY` didn’t take.
    private mutating func copyWithCopy(_ items: [Item]) async throws -> [Item] {
        var eligible: [Item] = []
        var rest: [Item] = []
        for item in items {
            if !targetIsCluster || RedisSlots.slot(for: item.facts.key.bytes) == RedisSlots.slot(for: item.target.bytes) {
                eligible.append(item)
            } else {
                rest.append(item)
            }
        }
        guard !eligible.isEmpty else { return items }
        let commands = eligible.map { item in
            var arguments: [RedisArgument] = [RedisArgument(item.facts.key.bytes), RedisArgument(item.target.bytes)]
            if !targetIsCluster, job.targetDatabase != job.filter.database { arguments += ["DB", RedisArgument(job.targetDatabase)] }
            if job.existing == .replace { arguments.append("REPLACE") }
            return RedisCommand("COPY", arguments: arguments)
        }
        let replies = try await RedisTransferPipelines.send(commands, on: sourceRunner)
        var persist: [RedisCommand] = []
        for (item, reply) in zip(eligible, replies) {
            if let error = reply.error {
                if RedisTransferErrors.isNotPermitted(error) { copyWorks = false }
                rest.append(item)
                continue
            }
            if reply.int == 1 {
                copiedWithCopy += 1
                made(item)
                if !job.keepsTTLs, item.facts.ttl != nil { persist.append(RedisCommand("PERSIST", RedisArgument(item.target.bytes))) }
            } else if job.existing == .skip {
                // Already there (it appeared since the check), or the source key went.
                report.skipped += 1
            }
        }
        _ = try await RedisTransferPipelines.send(persist, on: targetRunner)
        return rest
    }

    /// Copies keys whole with `DUMP` and `RESTORE`. Returns the keys to copy by type: those too large to hold whole, and
    /// those whose payload the target refused.
    private mutating func copyWhole(_ items: [Item]) async throws -> [Item] {
        var rest: [Item] = []
        var eligible: [Item] = []
        for item in items {
            if RedisTransferTypes.typed.contains(item.facts.type), !isSmallEnough(item.facts) {
                rest.append(item)
            } else {
                eligible.append(item)
            }
        }
        let targets = Dictionary(eligible.map { ($0.facts.key, $0.target) }, uniquingKeysWith: { first, _ in first })
        for group in RedisTransferBatches.groups(eligible.map(\.facts), maxKeys: Self.dumpBatch, maxBytes: Self.dumpBytes) {
            let batch = group.map { Item(facts: $0, target: targets[$0.key] ?? $0.key) }
            guard dumpsWork else {
                rest += batch
                continue
            }
            let dumps = try await RedisTransferPipelines.send(batch.map { RedisCommand("DUMP", RedisArgument($0.facts.key.bytes)) }, on: sourceRunner)
            var restoring: [(item: Item, command: RedisCommand)] = []
            let now = RedisTransferClock.now()
            for (item, dump) in zip(batch, dumps) {
                if let error = dump.error {
                    if RedisTransferErrors.isNotPermitted(error) {
                        stopWhole(item, because: "The source doesn’t allow DUMP (\(error.text))")
                        rest.append(item)
                    } else if RedisTransferErrors.isUnknownCommand(error) {
                        stopWhole(item, because: "The source doesn’t have DUMP (\(TransferText.quoted(error.text, limit: 60)))")
                        rest.append(item)
                    } else {
                        fail(item.facts.key, error.text)
                    }
                    continue
                }
                guard let payload = dump.data else { continue }
                let writer = RedisTransferWriter(key: item.target.bytes, server: target.server)
                let expiresAt = job.keepsTTLs ? item.facts.expiresAt : nil
                restoring.append((item, writer.restore(payload: payload, expiresAt: expiresAt, now: now, replacing: job.existing == .replace)))
            }
            let replies = try await RedisTransferPipelines.send(restoring.map(\.command), on: targetRunner)
            for (entry, reply) in zip(restoring, replies) {
                guard let error = reply.error else {
                    copiedWhole += 1
                    made(entry.item)
                    continue
                }
                if RedisTransferErrors.isBusyKey(error) {
                    report.skipped += 1
                } else if RedisTransferErrors.refusesPayloadVersion(error) {
                    stopWhole(entry.item, because: "The target refused its DUMP payload (\(TransferText.quoted(error.text, limit: 60))), which a newer Redis made")
                    rest.append(entry.item)
                } else if RedisTransferErrors.isNotPermitted(error) {
                    stopWhole(entry.item, because: "The target doesn’t allow RESTORE (\(error.text))")
                    rest.append(entry.item)
                } else if RedisTransferErrors.isUnknownCommand(error) {
                    stopWhole(entry.item, because: "The target doesn’t have RESTORE (\(TransferText.quoted(error.text, limit: 60)))")
                    rest.append(entry.item)
                } else if RedisTransferErrors.refusesPayload(error), RedisTransferTypes.typed.contains(entry.item.facts.type) {
                    report.record(TransferIssue(location: RedisTransferText.key(entry.item.facts.key),
                                                message: "The target couldn’t load its DUMP payload (\(TransferText.quoted(error.text, limit: 60))), so it was copied by type."))
                    rest.append(entry.item)
                } else {
                    fail(entry.item.facts.key, error.text)
                }
            }
        }
        return rest
    }

    /// Notes once that keys can’t go whole any more, and why.
    private mutating func stopWhole(_ item: Item, because reason: String) {
        guard dumpsWork else { return }
        dumpsWork = false
        wholeRefusal = reason
        report.record(TransferIssue(location: RedisTransferText.key(item.facts.key), message: reason + ", so it and the keys after it were copied by type."))
    }

    /// Copies keys by type: small ones read in one pipeline and written in another, large ones a part at a time.
    private mutating func copyByType(_ items: [Item]) async throws {
        var small: [Item] = []
        var large: [Item] = []
        for item in items {
            guard RedisTransferTypes.typed.contains(item.facts.type) else {
                let reason = wholeRefusal.map { $0 + "." } ?? "The target refused to restore it."
                fail(item.facts.key, "A key of this type can only be copied whole, with DUMP and RESTORE. " + reason)
                continue
            }
            if RedisTransferReader.readsWhole(item.facts) { small.append(item) } else { large.append(item) }
        }
        let reader = RedisTransferReader(session: source, database: job.filter.database, includesStreamGroups: true)
        let targets = Dictionary(small.map { ($0.facts.key, $0.target) }, uniquingKeysWith: { first, _ in first })
        for group in RedisTransferBatches.groups(small.map(\.facts)) {
            let small = group.map { Item(facts: $0, target: targets[$0.key] ?? $0.key) }
            let reads = try await reader.readWhole(group)
            var commands: [RedisCommand] = []
            var owners: [Int] = []
            var writers: [RedisTransferWriter] = []
            var written: [Int] = []
            for (index, (item, read)) in zip(small, reads).enumerated() {
                var writer = RedisTransferWriter(key: item.target.bytes, server: target.server)
                defer { writers.append(writer) }
                switch read {
                case .parts(let parts):
                    var more = job.existing == .replace ? [writer.delete()] : []
                    more += writer.commands(for: parts)
                    if job.keepsTTLs, let expiresAt = item.facts.expiresAt { more.append(writer.expire(at: expiresAt)) }
                    commands += more
                    owners += Array(repeating: index, count: more.count)
                    written.append(index)
                case .failed(let message):
                    fail(item.facts.key, message)
                case .gone, .finished, .abandoned:
                    break
                }
            }
            let replies = try await RedisTransferPipelines.send(commands, on: targetRunner)
            var failed = Set<Int>()
            for (owner, reply) in zip(owners, replies) {
                guard let error = reply.error, !failed.contains(owner) else { continue }
                failed.insert(owner)
                fail(small[owner].facts.key, error.text + " It wasn’t copied.")
            }
            _ = try await RedisTransferPipelines.send(failed.sorted().map { writers[$0].delete() }, on: targetRunner)
            for index in written where !failed.contains(index) {
                copiedByType += 1
                made(small[index])
                noteLeftOut(small[index], writers[index])
            }
        }
        for item in large {
            if stop.isStopped { return }
            try await copyInParts(item, reader: reader)
        }
    }

    /// Copies a large key a part at a time; a key that fails part-way is removed from the target.
    private mutating func copyInParts(_ item: Item, reader: RedisTransferReader) async throws {
        var writer = RedisTransferWriter(key: item.target.bytes, server: target.server)
        var failure: String?
        var isFirst = true
        let runner = targetRunner
        let replacing = job.existing == .replace
        let read = try await reader.readInParts(item.facts) { parts in
            var commands = isFirst && replacing ? [writer.delete()] : []
            isFirst = false
            commands += writer.commands(for: parts)
            let replies = try await RedisTransferPipelines.send(commands, on: runner)
            if let error = replies.compactMap(\.error).first {
                failure = error.text
                return false
            }
            return true
        }
        switch read {
        case .finished where failure == nil:
            if job.keepsTTLs, let expiresAt = item.facts.expiresAt { _ = try await targetRunner.pipeline([writer.expire(at: expiresAt)]) }
            copiedByType += 1
            made(item)
            noteLeftOut(item, writer)
        case .failed(let message):
            if !isFirst { _ = try await targetRunner.pipeline([writer.delete()]) }
            fail(item.facts.key, message + (isFirst ? "" : " It wasn’t copied."))
        case .gone, .parts, .abandoned, .finished:
            if let failure {
                _ = try await targetRunner.pipeline([writer.delete()])
                fail(item.facts.key, failure + " It wasn’t copied.")
            }
        }
    }

    // MARK: Bookkeeping

    /// Whether a key is small enough to hold whole as a `DUMP` payload.
    private func isSmallEnough(_ facts: RedisTransferFacts) -> Bool {
        guard let length = facts.length else { return true }
        return facts.type == .string ? length <= Self.wholeBytes : length <= wholeElementsLimit
    }

    /// Remembers a key the copy made, so a copy within one database never copies it again.
    private mutating func made(_ item: Item) {
        if sameDatabase { scanner.excluded.insert(item.target.bytes) }
    }

    private mutating func noteLeftOut(_ item: Item, _ writer: RedisTransferWriter) {
        guard !writer.leftOut.isEmpty else { return }
        report.record(TransferIssue(location: RedisTransferText.key(item.facts.key), message: "It was copied without " + TransferText.list(writer.leftOut) + "."))
    }

    private mutating func fail(_ key: RedisKey, _ message: String) {
        report.failed += 1
        report.record(TransferIssue(location: RedisTransferText.key(key), message: message))
    }
}
