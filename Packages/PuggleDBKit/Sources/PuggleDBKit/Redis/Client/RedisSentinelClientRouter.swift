import Foundation
import os

/// The router of a primary found through sentinels: every command goes to the current primary, and the session
/// follows a failover.
///
/// - When the primary answers `READONLY` (it became a replica), the sentinels are asked again; when they name another
///   primary, the command goes there (it wasn't run, so it's safe to send again).
/// - When the primary can't be reached or its connection is lost, the sentinels are asked again before the session
///   tries elsewhere (a lost write is never sent again; its caller gets the error, and later commands go to the new
///   primary).
/// - A watcher subscribes to `+switch-master` on a sentinel and asks again as soon as one announces a failover of the
///   group, so the session usually knows before a command fails.
/// - `topology` is `.sentinel(group:primary:replicas:sentinels:)` as last asked; per-node calls may go to the primary
///   or a replica.
final class RedisSentinelClientRouter: RedisClientRouting {
    /// Asks the sentinels again, without keeping a connection to the primary.
    typealias Discoverer = @Sendable () async throws -> RedisSentinelClientFound

    /// The group the sentinels watch.
    let group: String
    private let discoverer = LockedValue<Discoverer?>(nil)
    private let state: OSAllocatedUnfairLock<State>
    private let clock = ContinuousClock()

    private struct State: Sendable {
        var primary: RedisNode
        var replicas: [RedisNode]
        var sentinels: [RedisNode]
        var refreshing: Task<Void, any Error>?
        var background: Task<Void, Never>?
        var watcher: Task<Void, Never>?
        var lastRefresh: ContinuousClock.Instant
        var isStopped = false
    }

    /// A router for `group`, whose sentinels found `found`.
    init(group: String, found: RedisSentinelClientFound) {
        self.group = group
        state = OSAllocatedUnfairLock(initialState: State(
            primary: found.primary, replicas: found.replicas, sentinels: found.sentinels, lastRefresh: ContinuousClock().now
        ))
    }

    /// Sets how the sentinels are asked again (the connector does).
    func setDiscoverer(_ discoverer: @escaping Discoverer) {
        self.discoverer.set(discoverer)
    }

    /// Keeps the task that watches for failovers, to stop it with the session.
    func setWatcher(_ watcher: Task<Void, Never>) {
        let stopped = state.withLock { state -> Bool in
            guard !state.isStopped else { return true }
            state.watcher = watcher
            return false
        }
        if stopped { watcher.cancel() }
    }

    /// The sentinels as known now.
    var sentinels: [RedisNode] { state.withLock { $0.sentinels } }

    /// The primary as known now.
    var primary: RedisNode { state.withLock { $0.primary } }

    // MARK: RedisClientRouting

    var topology: RedisTopology {
        get async {
            let current = state.withLock { $0 }
            return .sentinel(group: group, primary: current.primary, replicas: current.replicas, sentinels: current.sentinels)
        }
    }

    var followsTopology: Bool { true }

    func route(_ unit: [RedisCommand]) async throws -> RedisClientRouted {
        RedisClientRouted(parts: [RedisClientPart(node: primary, commands: unit)], combine: .whole)
    }

    func redirect(for error: RedisError, from node: RedisNode) async -> RedisClientRedirect? {
        guard error.code == "READONLY" else { return nil }
        try? await refresh()
        let current = primary
        return current.address == node.address ? nil : .moved(current)
    }

    func refresh() async throws {
        let task = state.withLock { state -> Task<Void, any Error> in
            if let running = state.refreshing { return running }
            let task = Task { try await self.discoverNow() }
            state.refreshing = task
            return task
        }
        try await task.value
    }

    func lost(_ node: RedisNode) async {
        // Several connections failing at once share one reading.
        try? await refresh()
    }

    func member(_ node: RedisNode) async -> RedisNode? {
        let current = state.withLock { $0 }
        return ([current.primary] + current.replicas).first { $0.address == node.address }
    }

    var defaultNode: RedisNode? {
        get async { primary }
    }

    func stop() {
        let tasks = state.withLock { state in
            state.isStopped = true
            return [state.watcher, state.background].compactMap { $0 }
        }
        for task in tasks { task.cancel() }
        state.withLock { $0.refreshing }?.cancel()
    }

    /// Asks the sentinels again in the background: at most once a second, or at once when a sentinel announced a
    /// failover (`announced`).
    func refreshSoon(announced: Bool = false) {
        let start = state.withLock { state -> Bool in
            !state.isStopped && state.refreshing == nil && state.background == nil
                && (announced || state.lastRefresh.duration(to: clock.now) > .seconds(1))
        }
        guard start else { return }
        let task = Task { [weak self] in
            try? await self?.refresh()
            self?.state.withLock { $0.background = nil }
        }
        state.withLock { $0.background = task }
    }

    private func discoverNow() async throws {
        defer { state.withLock { $0.refreshing = nil } }
        guard let discoverer = discoverer.value else { return }
        let found = try await discoverer()
        state.withLock { state in
            state.primary = found.primary
            state.replicas = found.replicas
            if !found.sentinels.isEmpty { state.sentinels = found.sentinels }
            state.lastRefresh = clock.now
        }
    }

    // MARK: Watching for failovers

    /// Subscribes to `+switch-master` on the sentinels, one at a time, and asks again when one announces a failover
    /// of `router`'s group. A lost sentinel connection moves on to the next sentinel a second later. Runs until
    /// cancelled.
    static func watch(_ router: RedisSentinelClientRouter, factory: RedisClientConnectionFactory) async {
        var attempt = 0
        while !Task.isCancelled {
            let sentinels = router.sentinels
            guard !sentinels.isEmpty else { return }
            let sentinel = sentinels[attempt % sentinels.count]
            attempt += 1
            do {
                let (connection, _) = try await factory.open(sentinel, database: 0, deliversMessages: true)
                defer { connection.closeNow() }
                try await connection.sendWithoutReply(RedisCommand("SUBSCRIBE", "+switch-master"))
                for try await message in connection.messages() {
                    // ["message", "+switch-master", "mymaster 10.0.0.5 6379 10.0.0.6 6379"]
                    guard let elements = message.elements, elements.count >= 3, elements[0].string == "message",
                          let payload = elements[2].string, payload.split(separator: " ").first.map(String.init) == router.group else { continue }
                    router.refreshSoon(announced: true)
                }
            } catch {
                // The next sentinel is tried below.
            }
            if Task.isCancelled { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
