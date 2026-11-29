import Foundation

// MARK: Results

/// How far a bulk delete (or its preview) has got on one server.
public struct RedisBulkDeleteServerProgress: Hashable, Sendable, Identifiable {
    /// The server’s address (“10.0.0.5:6379”).
    public var address: String
    /// Keys looked at: 10,000 for each SCAN call, never more than `total`, and once the server has finished, exactly
    /// its keys.
    public var scanned = 0
    /// The server’s keys when it started (`DBSIZE`), when known.
    public var total: Int?
    /// Keys the filter matched.
    public var matched = 0
    /// Keys deleted.
    public var deleted = 0
    /// Keys that were gone by the time they were deleted.
    public var missing = 0
    /// Keys the server refused to delete.
    public var failed = 0
    /// Whether the server has been scanned to its end.
    public var isFinished = false
    /// Why the server’s part ended early, when it did: the connection dropped, SCAN was refused.
    public var error: String?

    public init(address: String) {
        self.address = address
    }

    /// The server’s address.
    public var id: String { address }
}

/// How far a bulk delete (or its preview) has got, all servers together.
public struct RedisBulkDeleteProgress: Hashable, Sendable {
    /// Each primary’s progress, in the order of the session’s primaries.
    public var servers: [RedisBulkDeleteServerProgress]

    public init(servers: [RedisBulkDeleteServerProgress]) {
        self.servers = servers
    }

    /// Keys looked at, all servers together.
    public var scanned: Int { servers.reduce(0) { $0 + $1.scanned } }
    /// Keys the filter matched, all servers together.
    public var matched: Int { servers.reduce(0) { $0 + $1.matched } }
    /// Keys deleted, all servers together.
    public var deleted: Int { servers.reduce(0) { $0 + $1.deleted } }
    /// Keys that were gone by the time they were deleted, all servers together.
    public var missing: Int { servers.reduce(0) { $0 + $1.missing } }
    /// Keys the servers refused to delete, all together.
    public var failed: Int { servers.reduce(0) { $0 + $1.failed } }

    /// The database’s keys when it started, summed; nil when any server’s isn’t known.
    public var total: Int? {
        var sum = 0
        for server in servers {
            guard let total = server.total else { return nil }
            sum += total
        }
        return sum
    }

    /// How much has been looked at, from 0 to 1; nil while the total isn’t known.
    public var fraction: Double? {
        if !servers.isEmpty, servers.allSatisfy(\.isFinished) { return 1 }
        guard let total else { return nil }
        guard total > 0 else { return 0 }
        return min(Double(scanned) / Double(total), 1)
    }
}

/// The keys one SCAN call found and deleted on one server, handed over as each batch finishes, for a report written
/// as the run goes or for taking the keys out of the key list.
public struct RedisBulkDeleteBatch: Hashable, Sendable {
    /// The server the keys were on.
    public var address: String
    /// Keys deleted.
    public var deleted: [RedisKey]
    /// Keys that were gone by the time they were deleted.
    public var missing: [RedisKey]
    /// Keys the server refused to delete, with why.
    public var failures: [RedisKeyFailure]

    public init(address: String, deleted: [RedisKey] = [], missing: [RedisKey] = [], failures: [RedisKeyFailure] = []) {
        self.address = address
        self.deleted = deleted
        self.missing = missing
        self.failures = failures
    }
}

/// How many keys a bulk delete would delete, counted by scanning without deleting.
public struct RedisBulkDeletePreview: Hashable, Sendable {
    /// Keys the filter matched.
    public var matched: Int
    /// Keys looked at, all servers together.
    public var scanned: Int
    /// The database’s keys when it started, when known.
    public var total: Int?
    /// False when it was stopped before the end, so `matched` is a lower bound.
    public var isComplete: Bool
    /// Each primary’s count, in the order of the session’s primaries.
    public var servers: [RedisBulkDeleteServerProgress]

    public init(matched: Int, scanned: Int, total: Int?, isComplete: Bool, servers: [RedisBulkDeleteServerProgress]) {
        self.matched = matched
        self.scanned = scanned
        self.total = total
        self.isComplete = isComplete
        self.servers = servers
    }
}

/// How many keys a bulk delete is expected to delete, worked out from the key list’s own scan.
public struct RedisBulkDeleteEstimate: Hashable, Sendable {
    /// Keys expected.
    public var keys: Int
    /// Whether it’s extrapolated from a scan that hasn’t finished (shown with a “~”).
    public var isApproximate: Bool

    public init(keys: Int, isApproximate: Bool) {
        self.keys = keys
        self.isApproximate = isApproximate
    }
}

/// What a bulk delete did.
public struct RedisBulkDeleteSummary: Hashable, Sendable {
    /// How a bulk delete ended.
    public enum Outcome: Hashable, Sendable {
        /// Every server was scanned to its end.
        case completed
        /// It was stopped; the batch in flight finished first, so what it says was deleted was.
        case stopped
        /// A server’s part ended early, for this reason; the other servers’ parts went on.
        case failed(String)
    }

    /// The most per-key failures a summary keeps; `failed` counts every one, and the batches hand over all of them.
    public static let maximumFailures = 1_000

    /// How it ended.
    public var outcome: Outcome
    /// Keys looked at, all servers together.
    public var scanned: Int
    /// The database’s keys when it started, when known.
    public var total: Int?
    /// Keys the filter matched.
    public var matched: Int
    /// Keys deleted.
    public var deleted: Int
    /// Keys that were gone by the time they were deleted.
    public var missing: Int
    /// Keys the server refused to delete; `failures` keeps the first of them.
    public var failed: Int
    /// The first `maximumFailures` keys the server refused to delete.
    public var failures: [RedisKeyFailure]
    /// How long it took.
    public var duration: Duration
    /// Each primary’s part, in the order of the session’s primaries.
    public var servers: [RedisBulkDeleteServerProgress]

    public init(outcome: Outcome, scanned: Int, total: Int?, matched: Int, deleted: Int, missing: Int, failed: Int, failures: [RedisKeyFailure],
                duration: Duration, servers: [RedisBulkDeleteServerProgress]) {
        self.outcome = outcome
        self.scanned = scanned
        self.total = total
        self.matched = matched
        self.deleted = deleted
        self.missing = missing
        self.failed = failed
        self.failures = failures
        self.duration = duration
        self.servers = servers
    }
}

// MARK: Bulk delete

/// Deletes every key that matches the key list’s filter (pattern and type), however many there are: each primary is
/// scanned (`SCAN … COUNT 10000 MATCH … [TYPE …]`) at the same time as the others, and each batch a SCAN call finds is
/// deleted in one pipeline of `UNLINK`s (`DEL` before Redis 4.0). Progress comes after every batch, per server.
///
/// Stopping it (with the stop signal, or by cancelling its task) lets the batch in flight finish, so the summary says
/// exactly what was deleted. Keys the server refuses to delete are collected and the run goes on. On a production
/// connection the app asks for the typed confirmation first (`needsTypedConfirmation`, `confirmationText`).
public struct RedisBulkDelete: Sendable {
    /// Keys each SCAN call is asked to look at.
    public static let scanCount = 10_000

    /// The keys to delete: the key list’s pattern and type.
    public let filter: RedisKeyFilter

    public init(filter: RedisKeyFilter) {
        self.filter = filter
    }

    /// Whether it would delete every key in the database: pattern `*` and no type.
    public var deletesEveryKey: Bool { filter.pattern.matchesEverything && filter.type == nil }

    /// Whether the connection wants the bulk delete confirmed by typing `confirmationText(for:)`: on Production.
    public static func needsTypedConfirmation(for profile: RedisProfile) -> Bool {
        profile.environment == .production
    }

    /// What to type to confirm: the connection’s name, or its server when it has none.
    public static func confirmationText(for profile: RedisProfile) -> String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? profile.serverDescription : name
    }

    /// The keys the key list’s scan suggests the filter matches: what it found, exactly when it has finished, else
    /// extrapolated from how much it has looked at (found × total ÷ scanned). Nil when that can’t be told: nothing
    /// looked at yet, or nothing found while the scan hasn’t finished.
    public static func estimate(from state: RedisScanState) -> RedisBulkDeleteEstimate? {
        estimate(matching: state.found, in: state)
    }

    /// The same, from another count of the scan’s keys: a folder’s, for deleting the keys in it.
    public static func estimate(matching count: Int, in state: RedisScanState) -> RedisBulkDeleteEstimate? {
        if state.isFinished { return RedisBulkDeleteEstimate(keys: count, isApproximate: false) }
        guard count > 0, state.scanned > 0, let total = state.total else { return nil }
        let extrapolated = Int((Double(count) * Double(total) / Double(state.scanned)).rounded())
        return RedisBulkDeleteEstimate(keys: min(max(extrapolated, count), max(total, count)), isApproximate: true)
    }

    /// Counts the keys it would delete by scanning every primary without deleting anything. Stopping it gives the count
    /// so far, marked incomplete.
    public func preview(session: any RedisSession, database: Int, stop: TransferStopSignal? = nil,
                        progress: @escaping @Sendable (RedisBulkDeleteProgress) -> Void = { _ in }) async throws -> RedisBulkDeletePreview {
        let run = await RedisBulkDeleteRun(filter: filter, session: session, database: database, deleting: false, stop: stop, progress: progress, batch: { _ in })
        let result = await run.run()
        let tally = RedisBulkDeleteProgress(servers: result.servers)
        return RedisBulkDeletePreview(matched: tally.matched, scanned: tally.scanned, total: tally.total,
                                      isComplete: !result.wasStopped && result.servers.allSatisfy { $0.isFinished && $0.error == nil },
                                      servers: result.servers)
    }

    /// Deletes the keys. `progress` should return quickly, since the servers wait while it runs. Refuses on a read-only
    /// connection before anything is sent (`DatabaseError.readOnly`);
    /// otherwise it doesn’t throw: a server whose part ends early (the connection dropped) is in the summary with why.
    public func run(session: any RedisSession, database: Int, stop: TransferStopSignal? = nil,
                    progress: @escaping @Sendable (RedisBulkDeleteProgress) -> Void = { _ in },
                    batch: @escaping @Sendable (RedisBulkDeleteBatch) -> Void = { _ in }) async throws -> RedisBulkDeleteSummary {
        try RedisKeyReplies.requireWritable(session)
        let clock = ContinuousClock()
        let started = clock.now
        let run = await RedisBulkDeleteRun(filter: filter, session: session, database: database, deleting: true, stop: stop, progress: progress, batch: batch)
        let result = await run.run()
        let tally = RedisBulkDeleteProgress(servers: result.servers)
        let outcome: RedisBulkDeleteSummary.Outcome = if let error = result.servers.lazy.compactMap(\.error).first {
            .failed(error)
        } else if result.wasStopped {
            .stopped
        } else {
            .completed
        }
        return RedisBulkDeleteSummary(outcome: outcome, scanned: tally.scanned, total: tally.total, matched: tally.matched, deleted: tally.deleted,
                                      missing: tally.missing, failed: tally.failed, failures: result.failures, duration: clock.now - started,
                                      servers: result.servers)
    }
}

// MARK: Running

/// One run of a bulk delete or its preview: a task per primary, sharing their tally.
struct RedisBulkDeleteRun: Sendable {
    /// What the servers did between them.
    struct Tally: Sendable {
        var servers: [RedisBulkDeleteServerProgress]
        var failures: [RedisKeyFailure] = []
        var wasStopped = false
    }

    let filter: RedisKeyFilter
    let session: any RedisSession
    let database: Int
    let deleting: Bool
    let stop: TransferStopSignal?
    let progress: @Sendable (RedisBulkDeleteProgress) -> Void
    let batch: @Sendable (RedisBulkDeleteBatch) -> Void
    let primaries: [RedisNode]
    let tally: LockedValue<Tally>

    init(filter: RedisKeyFilter, session: any RedisSession, database: Int, deleting: Bool, stop: TransferStopSignal?,
         progress: @escaping @Sendable (RedisBulkDeleteProgress) -> Void, batch: @escaping @Sendable (RedisBulkDeleteBatch) -> Void) async {
        self.filter = filter
        self.session = session
        self.database = database
        self.deleting = deleting
        self.stop = stop
        self.progress = progress
        self.batch = batch
        primaries = RedisKeyScanner.unique(await session.primaries)
        tally = LockedValue(Tally(servers: primaries.map { RedisBulkDeleteServerProgress(address: $0.address) }))
    }

    /// Runs every server’s part and returns the tally.
    func run() async -> Tally {
        await withTaskGroup(of: Void.self) { group in
            for (index, node) in primaries.enumerated() {
                group.addTask { await runServer(node, index: index) }
            }
        }
        return tally.value
    }

    private var isStopping: Bool { stop?.isStopped == true || Task.isCancelled }

    private func runServer(_ node: RedisNode, index: Int) async {
        let scanner = RedisKeyScanner(session: session, database: database)
        let total = try? await scanner.serverTotals([node])[node.address]
        update(index) { $0.total = total }
        let unlink = session.server.capabilities.unlink ? "UNLINK" : "DEL"
        var checksTypesItself = filter.type != nil && !session.server.capabilities.scanType
        var cursor = "0"
        while true {
            if isStopping {
                tally.withLock { $0.wasStopped = true }
                return
            }
            var keys: [RedisKey]
            do {
                var reply = try await session.pipeline([RedisKeyScanner.scanCommand(cursor: cursor, filter: filter, count: RedisBulkDelete.scanCount,
                                                                                    withType: !checksTypesItself)],
                                                       database: database, on: node).first ?? .null
                if !checksTypesItself, filter.type != nil, let error = reply.error, error.message.lowercased().contains("syntax") {
                    // A server that doesn’t know SCAN’s TYPE option: types are checked here instead.
                    checksTypesItself = true
                    reply = try await session.send(RedisKeyScanner.scanCommand(cursor: cursor, filter: filter, count: RedisBulkDelete.scanCount, withType: false),
                                                   database: database, on: node)
                }
                if let error = reply.error { throw error }
                let (next, elements) = try RedisKeyReplies.scan(reply)
                cursor = next
                keys = elements.compactMap { $0.data.map(RedisKey.init) }
                if checksTypesItself, let type = filter.type { keys = try await scanner.keep(keys, ofType: type, on: node) }
            } catch is CancellationError {
                tally.withLock { $0.wasStopped = true }
                return
            } catch {
                if isStopping {
                    tally.withLock { $0.wasStopped = true }
                } else {
                    update(index) { $0.error = Self.message(error) }
                }
                return
            }
            var outcome = RedisBulkDeleteBatch(address: node.address)
            if deleting, !keys.isEmpty {
                // The batch runs in a task of its own, which cancelling this one doesn’t interrupt, so it finishes.
                let commands = keys.map { RedisCommand(unlink, RedisArgument($0.bytes)) }
                let result = await Task { try await deleteBatch(commands, on: node) }.result
                switch result {
                case .success(let replies):
                    for (key, reply) in zip(keys, replies) {
                        if let error = reply.error {
                            outcome.failures.append(RedisKeyFailure(key: key, message: error.message))
                        } else if (reply.int ?? 0) > 0 {
                            outcome.deleted.append(key)
                        } else {
                            outcome.missing.append(key)
                        }
                    }
                case .failure(let error):
                    update(index) { $0.error = Self.message(error) }
                    return
                }
            }
            let finished = cursor == "0"
            let found = keys.count
            let done = outcome
            update(index) { server in
                server.matched += found
                server.deleted += done.deleted.count
                server.missing += done.missing.count
                server.failed += done.failures.count
                if finished {
                    server.isFinished = true
                    server.scanned = server.total ?? (server.scanned + RedisBulkDelete.scanCount)
                } else {
                    server.scanned = min(server.scanned + RedisBulkDelete.scanCount, server.total ?? Int.max)
                }
            }
            if !outcome.failures.isEmpty {
                let failures = outcome.failures
                tally.withLock { tally in
                    let room = RedisBulkDeleteSummary.maximumFailures - tally.failures.count
                    if room > 0 { tally.failures += failures.prefix(room) }
                }
            }
            if deleting { batch(outcome) }
            if finished { return }
        }
    }

    /// Sends a batch of deletions to a server; ones whose slot moved meanwhile go again the session’s way.
    private func deleteBatch(_ commands: [RedisCommand], on node: RedisNode) async throws -> [RedisValue] {
        var replies = try await session.pipeline(commands, database: database, on: node)
        let moved = replies.indices.filter { RedisKeyRouter.isRedirection(replies[$0]) }
        if !moved.isEmpty {
            let again = try await session.pipeline(moved.map { commands[$0] }, database: database)
            for (index, reply) in zip(moved, again) { replies[index] = reply }
        }
        return replies
    }

    /// Changes one server’s progress and reports everyone’s. The report is made while the tally is held, so reports
    /// from different servers arrive in the order they happened and the last is the latest.
    private func update(_ index: Int, _ change: @Sendable (inout RedisBulkDeleteServerProgress) -> Void) {
        let progress = progress
        tally.withLock { tally in
            change(&tally.servers[index])
            progress(RedisBulkDeleteProgress(servers: tally.servers))
        }
    }

    private static func message(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
