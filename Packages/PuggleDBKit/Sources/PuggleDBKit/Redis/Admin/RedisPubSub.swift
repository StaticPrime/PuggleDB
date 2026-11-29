import Foundation
import os

// MARK: Values

/// What a subscription listens to.
public enum RedisPubSubKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// One channel by name (`SUBSCRIBE`).
    case channel
    /// Every channel matching a glob-style pattern (`PSUBSCRIBE`).
    case pattern
    /// One sharded channel (`SSUBSCRIBE`, Redis 7.0 and later), served by the cluster node that has its slot.
    case shardChannel

    /// The kind’s name, for a window.
    public var displayName: String {
        switch self {
        case .channel: "Channel"
        case .pattern: "Pattern"
        case .shardChannel: "Sharded Channel"
        }
    }
}

/// A channel, pattern or sharded channel subscribed to.
public struct RedisPubSubSubscription: Hashable, Sendable, Identifiable {
    /// What it listens to.
    public var kind: RedisPubSubKind
    /// The channel or pattern, as bytes.
    public var name: Data

    public var id: String { kind.rawValue + ":" + RedisKey(name).hex }

    public init(kind: RedisPubSubKind, name: Data) {
        self.kind = kind
        self.name = name
    }

    public init(kind: RedisPubSubKind, name: String) {
        self.init(kind: kind, name: Data(name.utf8))
    }

    /// The name as text, with bytes that aren’t UTF-8 written `\xHH`.
    public var text: String { RedisKey(name).text }
}

/// A message received.
public struct RedisPubSubMessage: Hashable, Sendable, Identifiable {
    /// The message’s number in the subscriber: 1 for the first kept.
    public var sequence: Int
    /// When this Mac received it (the server doesn’t say when it was published).
    public var receivedAt: Date
    /// The channel it was published to.
    public var channel: Data
    /// The pattern it matched, for a pattern subscription’s message.
    public var pattern: Data?
    /// What was published, as bytes.
    public var payload: Data
    /// Which kind of subscription it came through.
    public var kind: RedisPubSubKind
    /// The server it came from: for a sharded channel, the node that has its slot.
    public var node: RedisNode?

    public var id: Int { sequence }

    public init(sequence: Int = 0, receivedAt: Date, channel: Data, pattern: Data? = nil, payload: Data, kind: RedisPubSubKind, node: RedisNode? = nil) {
        self.sequence = sequence
        self.receivedAt = receivedAt
        self.channel = channel
        self.pattern = pattern
        self.payload = payload
        self.kind = kind
        self.node = node
    }
}

/// Something a subscribed connection receives: RESP2 arrays and RESP3 pushes read the same.
public enum RedisPubSubEvent: Hashable, Sendable {
    case message(channel: Data, payload: Data)
    case patternMessage(pattern: Data, channel: Data, payload: Data)
    case shardMessage(channel: Data, payload: Data)
    /// A subscription confirmed, with how many the connection now has of that family (channels and patterns count
    /// together; sharded channels apart).
    case subscribed(RedisPubSubKind, name: Data, count: Int)
    /// A subscription ended, by request or because the server dropped it (a sharded channel’s slot moved); the name is
    /// nil when there was nothing to unsubscribe from.
    case unsubscribed(RedisPubSubKind, name: Data?, count: Int)
    /// The answer to `PING` on a subscribed connection.
    case pong

    /// Reads a message, or nil for anything else.
    public init?(_ value: RedisValue) {
        if case .simple(let text) = value, text.uppercased() == "PONG" {
            self = .pong
            return
        }
        guard let items = value.elements, let kind = items.first?.string?.lowercased() else { return nil }
        func data(_ index: Int) -> Data? { index < items.count ? items[index].data : nil }
        func count(_ index: Int) -> Int { index < items.count ? Int(items[index].int ?? 0) : 0 }
        switch kind {
        case "message":
            guard let channel = data(1), let payload = data(2) else { return nil }
            self = .message(channel: channel, payload: payload)
        case "pmessage":
            guard let pattern = data(1), let channel = data(2), let payload = data(3) else { return nil }
            self = .patternMessage(pattern: pattern, channel: channel, payload: payload)
        case "smessage":
            guard let channel = data(1), let payload = data(2) else { return nil }
            self = .shardMessage(channel: channel, payload: payload)
        case "subscribe", "psubscribe", "ssubscribe":
            guard let name = data(1) else { return nil }
            self = .subscribed(Self.kind(kind), name: name, count: count(2))
        case "unsubscribe", "punsubscribe", "sunsubscribe":
            self = .unsubscribed(Self.kind(kind.replacingOccurrences(of: "unsubscribe", with: "subscribe")), name: data(1), count: count(2))
        case "pong":
            self = .pong
        default:
            return nil
        }
    }

    private static func kind(_ word: String) -> RedisPubSubKind {
        switch word {
        case "psubscribe": .pattern
        case "ssubscribe": .shardChannel
        default: .channel
        }
    }
}

/// Where a subscriber is.
public struct RedisPubSubStatus: Hashable, Sendable {
    /// The subscriptions the server has confirmed, in the order it confirmed them.
    public var subscriptions: [RedisPubSubSubscription]
    /// Messages received, kept or not.
    public var receivedCount: Int
    /// Messages kept now (the newest 5,000 at most).
    public var keptCount: Int
    /// The newest message’s sequence number: ask `messages(after:)` with the last one seen.
    public var latestSequence: Int
    /// The latest thing that went wrong: a refused subscription, or a lost connection.
    public var problem: String?

    public init(subscriptions: [RedisPubSubSubscription] = [], receivedCount: Int = 0, keptCount: Int = 0, latestSequence: Int = 0, problem: String? = nil) {
        self.subscriptions = subscriptions
        self.receivedCount = receivedCount
        self.keptCount = keptCount
        self.latestSequence = latestSequence
        self.problem = problem
    }

    /// Whether the server has confirmed any subscription.
    public var isSubscribed: Bool { !subscriptions.isEmpty }
    /// Whether it listens to every channel (the pattern `*`).
    public var listensToEverything: Bool { subscriptions.contains { $0.kind == .pattern && $0.name == Data("*".utf8) } }
}

/// Channels with subscribers, and how many.
public struct RedisPubSubOverview: Hashable, Sendable {
    /// A channel and how many subscribe to it.
    public struct Channel: Hashable, Sendable, Identifiable {
        /// The channel’s name, as bytes.
        public var name: Data
        /// Its subscribers.
        public var subscribers: Int

        public var id: Data { name }

        public init(name: Data, subscribers: Int) {
            self.name = name
            self.subscribers = subscribers
        }

        /// The name as text, with bytes that aren’t UTF-8 written `\xHH`.
        public var text: String { RedisKey(name).text }
    }

    /// Channels with at least one subscriber (`PUBSUB CHANNELS`, `PUBSUB NUMSUB`), in byte order; in a cluster, added up
    /// over the nodes, where each node knows only its own subscribers.
    public var channels: [Channel]
    /// Pattern subscriptions (`PUBSUB NUMPAT`), added up over the nodes.
    public var patternCount: Int
    /// Sharded channels with subscribers (`PUBSUB SHARDCHANNELS`, `PUBSUB SHARDNUMSUB`, Redis 7.0 and later).
    public var shardChannels: [Channel]
    /// Nodes that couldn’t be asked, and why.
    public var problems: [RedisMonitorNodeProblem]

    public init(channels: [Channel] = [], patternCount: Int = 0, shardChannels: [Channel] = [], problems: [RedisMonitorNodeProblem] = []) {
        self.channels = channels
        self.patternCount = patternCount
        self.shardChannels = shardChannels
        self.problems = problems
    }
}

// MARK: Publishing and the overview

/// Publishing, the overview of channels in use, and reading what a user typed as patterns.
public enum RedisPubSub {
    /// The patterns in what a user typed: the words between spaces; nothing typed means every channel (`*`).
    public static func patterns(from text: String) -> [Data] {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map { Data($0.utf8) }
        return words.isEmpty ? [Data("*".utf8)] : words
    }

    /// Publishes a message (`PUBLISH`) and returns how many subscribers received it: in a cluster, only those of the
    /// node that took it, though the cluster passes it to every node’s subscribers. Publishing changes no data, so
    /// read-only connections allow it, as their command line does.
    public static func publish(_ message: Data, to channel: Data, session: any RedisSession) async throws -> Int {
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let reply = try await session.send(RedisCommand("PUBLISH", RedisArgument(channel), RedisArgument(message)), database: database)
        return Int(reply.int ?? 0)
    }

    /// Publishes to a sharded channel (`SPUBLISH`, Redis 7.0 and later) on the node that has the channel’s slot, and
    /// returns how many of that shard’s subscribers received it. Read-only connections allow it, like `publish`.
    public static func publishSharded(_ message: Data, to channel: Data, session: any RedisSession) async throws -> Int {
        guard session.server.capabilities.shardedPubSub else { throw RedisPubSubError.shardedNeedsRedis7 }
        let command = RedisCommand("SPUBLISH", RedisArgument(channel), RedisArgument(message))
        let topology = await session.topology
        let reply: RedisValue
        if topology.isCluster {
            guard let node = owner(of: channel, in: topology) else { throw RedisPubSubError.noNodeForSlot(RedisSlots.slot(for: channel)) }
            reply = try await session.send(command, database: 0, on: node)
        } else {
            reply = try await session.send(command, database: session.profile.database)
        }
        return Int(reply.int ?? 0)
    }

    /// Channels with subscribers, pattern subscriptions, and sharded channels with subscribers, asked of every node in a
    /// cluster and added up. `pattern` narrows the channels listed (glob-style).
    public static func overview(pattern: Data? = nil, session: any RedisSession) async throws -> RedisPubSubOverview {
        let nodes = await RedisMonitorSupport.everyNode(of: session)
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let sharded = session.server.capabilities.shardedPubSub
        let outcomes = await RedisMonitorSupport.eachNode(nodes) { node -> (channels: [Data: Int], patterns: Int, shards: [Data: Int]) in
            func list(_ subcommand: String, _ counts: String) async throws -> [Data: Int] {
                var command = RedisCommand("PUBSUB", RedisArgument(subcommand))
                if let pattern { command.arguments.append(pattern) }
                let names = (try await session.send(command, database: database, on: node).elements ?? []).compactMap(\.data)
                guard !names.isEmpty else { return [:] }
                let reply = try await session.send(RedisCommand("PUBSUB", arguments: [RedisArgument(counts)] + names.map { RedisArgument($0) }),
                                                   database: database, on: node)
                var result: [Data: Int] = [:]
                for pair in reply.pairs ?? [] {
                    if let name = pair.key.data { result[name, default: 0] += Int(pair.value.int ?? 0) }
                }
                for name in names where result[name] == nil { result[name] = 0 }
                return result
            }
            let channels = try await list("CHANNELS", "NUMSUB")
            let patterns = Int(try await session.send(RedisCommand("PUBSUB", "NUMPAT"), database: database, on: node).int ?? 0)
            let shards = sharded ? try await list("SHARDCHANNELS", "SHARDNUMSUB") : [:]
            return (channels, patterns, shards)
        }
        let (values, problems) = try RedisMonitorSupport.gather(outcomes)
        var channels: [Data: Int] = [:]
        var shards: [Data: Int] = [:]
        var patterns = 0
        for (_, value) in values {
            channels.merge(value.channels, uniquingKeysWith: +)
            shards.merge(value.shards, uniquingKeysWith: +)
            patterns += value.patterns
        }
        func sorted(_ counts: [Data: Int]) -> [RedisPubSubOverview.Channel] {
            counts.map { RedisPubSubOverview.Channel(name: $0.key, subscribers: $0.value) }.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        }
        return RedisPubSubOverview(channels: sorted(channels), patternCount: patterns, shardChannels: sorted(shards), problems: problems)
    }

    /// The primary that serves a channel’s slot.
    static func owner(of channel: Data, in topology: RedisTopology) -> RedisNode? {
        let slot = RedisSlots.slot(for: channel)
        return topology.primaries.first { node in node.slots.contains { $0.contains(slot) } }
    }
}

/// Why a subscription or a publish couldn’t be made.
public enum RedisPubSubError: Error, Hashable, Sendable, LocalizedError {
    case shardedNeedsRedis7
    case noNodeForSlot(Int)

    public var errorDescription: String? {
        switch self {
        case .shardedNeedsRedis7: "Sharded channels need Redis 7.0 or later."
        case .noNodeForSlot(let slot): "No node of the cluster serves slot \(slot), so the sharded channel can’t be reached. Refresh the connection and try again."
        }
    }
}

// MARK: Subscriber

/// Listens to channels, patterns and sharded channels on connections of its own: one for channels and patterns (in a
/// cluster, any node hears every node’s messages), and in a cluster one per shard for sharded channels, on the node
/// that has their slots. It keeps the newest 5,000 messages, with when each arrived. A connection closes once nothing
/// is subscribed on it; `close()` closes them all.
public final class RedisPubSubSubscriber: Sendable {
    /// Messages kept: the newest 5,000.
    public static let capacity = 5_000

    private struct Link: Sendable {
        var connection: any RedisConnection
        var node: RedisNode?
        /// What the user asked this connection to listen to.
        var wanted: Set<RedisPubSubSubscription> = []
        var reader: Task<Void, Never>?
    }

    /// A subscription the server confirmed, and the connection it confirmed it on.
    private struct Confirmed: Sendable {
        var key: String
        var subscription: RedisPubSubSubscription
    }

    private struct Inner: Sendable {
        /// The connection for channels and patterns (and outside a cluster, sharded channels), under the key "", and in
        /// a cluster each shard’s, under its node’s address.
        var links: [String: Link] = [:]
        var confirmed: [Confirmed] = []
        var ring = RedisMonitorRing<RedisPubSubMessage>(capacity: RedisPubSubSubscriber.capacity)
        var received = 0
        var problem: String?
        var observers: [UUID: AsyncStream<RedisPubSubStatus>.Continuation] = [:]
        var notifyScheduled = false
    }

    /// The session its connections come from.
    public let session: any RedisSession
    private let connectionName: String
    private let inner = OSAllocatedUnfairLock(initialState: Inner())
    /// Keeps subscribing and unsubscribing in order.
    private let changes = RedisPubSubQueue()

    /// A subscriber whose connections take `connectionName`, by default the connection’s client name followed by “-pubsub”.
    public init(session: any RedisSession, connectionName: String? = nil) {
        self.session = session
        self.connectionName = connectionName ?? ((session.profile.clientName ?? "PuggleDB") + "-pubsub").replacingOccurrences(of: " ", with: "-")
    }

    /// Where the subscriber is now.
    public var status: RedisPubSubStatus {
        inner.withLock { Self.status(of: $0) }
    }

    /// The messages kept, oldest first.
    public var messages: [RedisPubSubMessage] {
        inner.withLock { $0.ring.elements }
    }

    /// The messages kept that came after the one numbered `sequence`, oldest first.
    public func messages(after sequence: Int) -> [RedisPubSubMessage] {
        inner.withLock { $0.ring.elements(after: sequence) }
    }

    /// Empties the list of messages (the server isn’t touched). Numbers carry on.
    public func clear() {
        inner.withLock { $0.ring.removeAll() }
        notify()
    }

    /// The status now, then whenever it changes: at once for subscriptions and problems, at most every 50 ms while
    /// messages arrive.
    public func updates() -> AsyncStream<RedisPubSubStatus> {
        let (stream, continuation) = AsyncStream<RedisPubSubStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        let current = inner.withLock { inner -> RedisPubSubStatus in
            inner.observers[id] = continuation
            return Self.status(of: inner)
        }
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in
            self?.inner.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Every channel: the pattern `*`.
    public func subscribeToEverything() async throws {
        try await subscribe([Data("*".utf8)], kind: .pattern)
    }

    /// Subscribes to channels, patterns or sharded channels. The server confirms each in `status.subscriptions`, or
    /// refuses in `status.problem` (a user not allowed the channel, say). Throws when a connection can’t be opened, and
    /// for sharded channels before Redis 7.0.
    public func subscribe(_ names: [Data], kind: RedisPubSubKind) async throws {
        guard !names.isEmpty else { return }
        if kind == .shardChannel, !session.server.capabilities.shardedPubSub { throw RedisPubSubError.shardedNeedsRedis7 }
        try await changes.run {
            for (key, node, group) in try await self.route(names, kind: kind) {
                let connection = try await self.link(key, node: node)
                let command = RedisCommand(Self.subscribeCommand(kind), arguments: group.map { RedisArgument($0) })
                self.inner.withLock { inner in
                    for name in group { inner.links[key]?.wanted.insert(RedisPubSubSubscription(kind: kind, name: name)) }
                }
                try await connection.sendWithoutReply(command)
            }
        }
    }

    /// Unsubscribes from the channels, patterns or sharded channels given, or from every one of that kind when none are
    /// given. A connection left with nothing to listen to closes.
    public func unsubscribe(_ names: [Data] = [], kind: RedisPubSubKind) async throws {
        try await changes.run {
            let targets: [(String, [Data])]
            if names.isEmpty {
                targets = self.inner.withLock { inner in
                    inner.links.compactMap { key, link in
                        let mine = link.wanted.filter { $0.kind == kind }.map(\.name)
                        return mine.isEmpty ? nil : (key, mine)
                    }
                }
            } else {
                let wanted = self.inner.withLock { inner in inner.links.mapValues(\.wanted) }
                var grouped: [String: [Data]] = [:]
                for name in names {
                    let subscription = RedisPubSubSubscription(kind: kind, name: name)
                    if let key = wanted.first(where: { $0.value.contains(subscription) })?.key { grouped[key, default: []].append(name) }
                }
                targets = grouped.map { ($0.key, $0.value) }
            }
            for (key, group) in targets {
                let (connection, emptied) = self.inner.withLock { inner -> ((any RedisConnection)?, Bool) in
                    for name in group { inner.links[key]?.wanted.remove(RedisPubSubSubscription(kind: kind, name: name)) }
                    return (inner.links[key]?.connection, inner.links[key]?.wanted.isEmpty ?? false)
                }
                guard let connection else { continue }
                if emptied {
                    await self.drop(key)
                } else {
                    // Sharded channels go one slot at a time, as SSUBSCRIBE took them.
                    let batches = kind == .shardChannel ? Dictionary(grouping: group, by: { RedisSlots.slot(for: $0) }).map(\.value) : [group]
                    for batch in batches {
                        try await connection.sendWithoutReply(RedisCommand(Self.unsubscribeCommand(kind), arguments: batch.map { RedisArgument($0) }))
                    }
                }
            }
        }
    }

    /// Ends every subscription and closes the connections. Messages kept stay.
    public func close() async {
        try? await changes.run {
            let keys = self.inner.withLock { Array($0.links.keys) }
            for key in keys { await self.drop(key) }
        }
    }

    // MARK: Connections

    /// Which connection each name goes to: the main one, or in a cluster the node with a sharded channel’s slot, a
    /// command per slot.
    private func route(_ names: [Data], kind: RedisPubSubKind) async throws -> [(key: String, node: RedisNode?, names: [Data])] {
        let topology = await session.topology
        guard kind == .shardChannel, topology.isCluster else { return [("", nil, names)] }
        var routes: [(key: String, node: RedisNode?, names: [Data])] = []
        for (slot, group) in Dictionary(grouping: names, by: { RedisSlots.slot(for: $0) }).sorted(by: { $0.key < $1.key }) {
            guard let node = RedisPubSub.owner(of: group[0], in: topology) else { throw RedisPubSubError.noNodeForSlot(slot) }
            routes.append((node.address, node, group))
        }
        return routes
    }

    /// The connection under `key`, opened (with its reader) when it isn’t yet.
    private func link(_ key: String, node: RedisNode?) async throws -> any RedisConnection {
        if let existing = inner.withLock({ $0.links[key]?.connection }) { return existing }
        let database = await RedisMonitorSupport.database(session.profile.database, for: session)
        let connection = try await session.openConnection(database: database, on: node, name: connectionName)
        let messages = connection.messages()
        let identifier = ObjectIdentifier(connection)
        let origin = node ?? connection.node
        let reader = Task<Void, Never> { [weak self] in
            await self?.read(messages, key: key, connection: identifier, node: origin)
        }
        inner.withLock { inner in
            inner.links[key] = Link(connection: connection, node: node ?? connection.node, reader: reader)
            inner.problem = nil
        }
        return connection
    }

    /// Closes a connection; its confirmed subscriptions go with it.
    private func drop(_ key: String) async {
        let link = inner.withLock { inner -> Link? in
            guard let link = inner.links.removeValue(forKey: key) else { return nil }
            inner.confirmed.removeAll { $0.key == key }
            return link
        }
        guard let link else { return }
        await link.connection.close()
        link.reader?.cancel()
        notify()
    }

    // MARK: Reading

    private func read(_ messages: AsyncThrowingStream<RedisValue, any Error>, key: String, connection: ObjectIdentifier, node: RedisNode?) async {
        do {
            for try await message in messages {
                handle(message, key: key, node: node)
            }
            ended(key: key, connection: connection, problem: nil)
        } catch {
            ended(key: key, connection: connection, problem: RedisMonitorSupport.describe(error))
        }
    }

    private func handle(_ message: RedisValue, key: String, node: RedisNode?) {
        if let error = message.error {
            inner.withLock { $0.problem = error.message }
            notify()
            return
        }
        guard let event = RedisPubSubEvent(message) else { return }
        let now = Date()
        switch event {
        case .message(let channel, let payload):
            keep(RedisPubSubMessage(receivedAt: now, channel: channel, payload: payload, kind: .channel, node: node))
        case .patternMessage(let pattern, let channel, let payload):
            keep(RedisPubSubMessage(receivedAt: now, channel: channel, pattern: pattern, payload: payload, kind: .pattern, node: node))
        case .shardMessage(let channel, let payload):
            keep(RedisPubSubMessage(receivedAt: now, channel: channel, payload: payload, kind: .shardChannel, node: node))
        case .subscribed(let kind, let name, _):
            let subscription = RedisPubSubSubscription(kind: kind, name: name)
            inner.withLock { inner in
                if !inner.confirmed.contains(where: { $0.key == key && $0.subscription == subscription }) {
                    inner.confirmed.append(Confirmed(key: key, subscription: subscription))
                }
            }
            notify()
        case .unsubscribed(let kind, let name, _):
            guard let name else { return }
            let subscription = RedisPubSubSubscription(kind: kind, name: name)
            inner.withLock { inner in
                inner.confirmed.removeAll { $0.key == key && $0.subscription == subscription }
                // The server dropped a sharded channel the user still wants (its slot moved): say so.
                if inner.links[key]?.wanted.contains(subscription) == true {
                    inner.links[key]?.wanted.remove(subscription)
                    inner.problem = "The server ended the subscription to \(subscription.text), because its slot moved to another node. Subscribe again to follow it."
                }
            }
            notify()
        case .pong:
            break
        }
    }

    private func keep(_ message: RedisPubSubMessage) {
        let schedule = inner.withLock { inner -> Bool in
            var message = message
            inner.received += 1
            message.sequence = inner.ring.appendedCount + 1
            inner.ring.append(message)
            guard !inner.notifyScheduled, !inner.observers.isEmpty else { return false }
            inner.notifyScheduled = true
            return true
        }
        guard schedule else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.inner.withLock { $0.notifyScheduled = false }
            self?.notify()
        }
    }

    /// A connection that ended without being closed here was lost: its subscriptions are gone.
    private func ended(key: String, connection: ObjectIdentifier, problem: String?) {
        let lost = inner.withLock { inner -> Bool in
            guard let link = inner.links[key], ObjectIdentifier(link.connection) == connection else { return false }
            inner.links[key] = nil
            inner.confirmed.removeAll { $0.key == key }
            inner.problem = "The subscriber lost its connection to \(link.node?.address ?? "the server")" + (problem.map { ": \($0)" } ?? ".")
            return true
        }
        if lost { notify() }
    }

    // MARK: Telling observers

    private static func status(of inner: Inner) -> RedisPubSubStatus {
        RedisPubSubStatus(subscriptions: inner.confirmed.map(\.subscription), receivedCount: inner.received, keptCount: inner.ring.count,
                          latestSequence: inner.ring.appendedCount, problem: inner.problem)
    }

    private func notify() {
        let (observers, status) = inner.withLock { inner in (Array(inner.observers.values), Self.status(of: inner)) }
        for observer in observers { observer.yield(status) }
    }

    static func subscribeCommand(_ kind: RedisPubSubKind) -> String {
        switch kind {
        case .channel: "SUBSCRIBE"
        case .pattern: "PSUBSCRIBE"
        case .shardChannel: "SSUBSCRIBE"
        }
    }

    static func unsubscribeCommand(_ kind: RedisPubSubKind) -> String {
        switch kind {
        case .channel: "UNSUBSCRIBE"
        case .pattern: "PUNSUBSCRIBE"
        case .shardChannel: "SUNSUBSCRIBE"
        }
    }
}

/// Runs a subscriber’s changes one at a time, in the order they were asked for.
final class RedisPubSubQueue: Sendable {
    private let tail = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    func run(_ body: @escaping @Sendable () async throws -> Void) async throws {
        let (previous, done) = tail.withLock { tail -> (Task<Void, Never>?, AsyncStream<Void>.Continuation) in
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let before = tail
            tail = Task {
                for await _ in stream {}
            }
            return (before, continuation)
        }
        await previous?.value
        defer { done.finish() }
        try await body()
    }
}
