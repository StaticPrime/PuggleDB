import Foundation
import Testing
@testable import PuggleDBKit

/// Pub/Sub: messages read from RESP2 arrays and RESP3 pushes, a subscriber’s channels, patterns and sharded channels
/// (on the node with their slot in a cluster), its 5,000-message ring, publishing, and the overview of channels in use.
@Suite("Redis Pub/Sub", .timeLimit(.minutes(1)))
struct RedisPubSubTests {
    private static func data(_ text: String) -> Data { Data(text.utf8) }

    // MARK: Reading messages

    @Test("Every message a RESP2 subscriber received reads, a payload that isn’t UTF-8 kept as bytes: catches binary messages mangled")
    func resp2Events() {
        let events = RedisToolsFixtures.redis8PubSubRESP2.map(RedisPubSubEvent.init)
        #expect(events.allSatisfy { $0 != nil })
        #expect(events[0] == .subscribed(.channel, name: Self.data("news.pugs"), count: 1))
        #expect(events[2] == .subscribed(.pattern, name: Self.data("news.*"), count: 3))
        #expect(events[3] == .subscribed(.shardChannel, name: Self.data("shard.1"), count: 1))
        #expect(events[4] == .message(channel: Self.data("news.pugs"), payload: Self.data("hello")))
        #expect(events[5] == .patternMessage(pattern: Self.data("news.*"), channel: Self.data("news.pugs"), payload: Self.data("hello")))
        #expect(events[6] == .message(channel: Self.data("news.cats"), payload: Data([0x00, 0xFF, 0x62, 0x69, 0x6E])))
        #expect(events[8] == .shardMessage(channel: Self.data("shard.1"), payload: Self.data("sharded")))
        #expect(events[11] == .unsubscribed(.pattern, name: Self.data("news.*"), count: 0))
        #expect(events[12] == .unsubscribed(.shardChannel, name: Self.data("shard.1"), count: 0))
        #expect(RedisToolsFixtures.redis62PubSubRESP2.map(RedisPubSubEvent.init).allSatisfy { $0 != nil })
    }

    @Test("RESP3 pushes read like RESP2 arrays, and PONG among them is recognized")
    func resp3Events() {
        for fixture in [RedisToolsFixtures.redis8PubSubRESP3, RedisToolsFixtures.redis62PubSubRESP3] {
            let events = fixture.map(RedisPubSubEvent.init)
            #expect(events.first == .subscribed(.channel, name: Self.data("news.pugs"), count: 1))
            #expect(events.last == .pong)
            #expect(events.contains(.message(channel: Self.data("news.pugs"), payload: Self.data("hi"))))
        }
        #expect(RedisPubSubEvent(.array([.bulk("unsubscribe"), .null, .integer(0)])) == .unsubscribed(.channel, name: nil, count: 0))
        #expect(RedisPubSubEvent(.strings("pong", "")) == .pong)
        #expect(RedisPubSubEvent(.simple("OK")) == nil)
        #expect(RedisPubSubEvent(.strings("message", "only-a-channel")) == nil)
    }

    @Test("What a user types reads as patterns, and nothing typed is every channel")
    func patterns() {
        #expect(RedisPubSub.patterns(from: "") == [Self.data("*")])
        #expect(RedisPubSub.patterns(from: "  news.*  user:?  ") == [Self.data("news.*"), Self.data("user:?")])
    }

    // MARK: Subscribing

    @Test("Channels and patterns go on one connection; confirmations show as subscriptions, and messages are kept with when they arrived")
    func subscribe() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        try await subscriber.subscribe([Self.data("news.pugs"), Self.data("news.cats")], kind: .channel)
        try await subscriber.subscribe([Self.data("news.*")], kind: .pattern)
        let connection = try #require(session.openedConnections.first)
        #expect(session.openedConnections.count == 1)
        #expect(connection.name == "PuggleDB-pubsub")
        #expect(connection.sentWithoutReply.map(\.description) == ["SUBSCRIBE news.pugs news.cats", "PSUBSCRIBE news.*"])
        let fixture = RedisToolsFixtures.redis8PubSubRESP2
        for message in fixture[0...2] { connection.deliver(message) }
        await RedisToolsTesting.eventually { subscriber.status.subscriptions.count == 3 }
        #expect(subscriber.status.subscriptions.map(\.text) == ["news.pugs", "news.cats", "news.*"])
        #expect(subscriber.status.isSubscribed && !subscriber.status.listensToEverything)
        let before = Date()
        for message in fixture[4...7] { connection.deliver(message) }
        await RedisToolsTesting.eventually { subscriber.status.keptCount == 4 }
        let messages = subscriber.messages
        #expect(messages.map(\.sequence) == [1, 2, 3, 4])
        #expect(messages.map(\.kind) == [.channel, .pattern, .channel, .pattern])
        #expect(messages[1].pattern == Self.data("news.*") && messages[1].channel == Self.data("news.pugs"))
        #expect(messages[2].payload == Data([0x00, 0xFF, 0x62, 0x69, 0x6E]))
        #expect(messages.allSatisfy { $0.receivedAt >= before && $0.node == connection.node })
        #expect(subscriber.messages(after: 3).map(\.sequence) == [4])

        try await subscriber.unsubscribe([Self.data("news.cats")], kind: .channel)
        #expect(connection.sentWithoutReply.last?.description == "UNSUBSCRIBE news.cats")
        connection.deliver(fixture[10])
        await RedisToolsTesting.eventually { subscriber.status.subscriptions.count == 2 }
        #expect(subscriber.status.problem == nil)
        try await subscriber.unsubscribe(kind: .channel)
        #expect(connection.sentWithoutReply.last?.description == "UNSUBSCRIBE news.pugs")
        try await subscriber.unsubscribe(kind: .pattern)
        #expect(connection.isClosed, "nothing left to listen to")
        #expect(subscriber.status.subscriptions.isEmpty)
        #expect(subscriber.messages.count == 4, "messages stay after unsubscribing")
    }

    @Test("Every channel is the pattern *")
    func everything() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        try await subscriber.subscribeToEverything()
        let connection = try #require(session.openedConnections.first)
        #expect(connection.sentWithoutReply.map(\.description) == ["PSUBSCRIBE *"])
        connection.deliver(.array([.bulk("psubscribe"), .bulk("*"), .integer(1)]))
        await RedisToolsTesting.eventually { subscriber.status.listensToEverything }
        await subscriber.close()
        #expect(connection.isClosed)
    }

    @Test("Outside a cluster, sharded channels share the connection; in a cluster each goes to the node with its slot, a command per slot: catches sharded messages never arriving")
    func sharded() async throws {
        let standalone = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let single = RedisPubSubSubscriber(session: standalone)
        try await single.subscribe([Self.data("shard.1")], kind: .shardChannel)
        #expect(standalone.openedConnections.count == 1)
        #expect(standalone.openedConnections[0].sentWithoutReply.map(\.description) == ["SSUBSCRIBE shard.1"])

        let session = RedisToolsTesting.clusterSession { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        let together = [Self.data("{orders}.paid"), Self.data("{orders}.shipped")]
        let apart = Self.data("{users}.signed-up")
        try await subscriber.subscribe(together + [apart], kind: .shardChannel)
        let topology = await session.topology
        let ordersNode = try #require(RedisPubSub.owner(of: together[0], in: topology))
        let usersNode = try #require(RedisPubSub.owner(of: apart, in: topology))
        try #require(ordersNode != usersNode, "the two hash tags are on different primaries")
        let ordersConnection = try #require(session.openedConnections.first { $0.node == ordersNode })
        #expect(ordersConnection.sentWithoutReply.contains(RedisCommand("SSUBSCRIBE", "{orders}.paid", "{orders}.shipped")))
        let usersConnection = try #require(session.openedConnections.first { $0.node == usersNode })
        #expect(usersConnection.sentWithoutReply.contains(RedisCommand("SSUBSCRIBE", "{users}.signed-up")))
        usersConnection.deliver(.array([.bulk("ssubscribe"), .bulk(apart), .integer(1)]))
        usersConnection.deliver(.array([.bulk("smessage"), .bulk(apart), .bulk("ann")]))
        await RedisToolsTesting.eventually { subscriber.status.keptCount == 1 }
        #expect(subscriber.messages.first?.node == usersNode)
        #expect(subscriber.messages.first?.kind == .shardChannel)

        try await subscriber.unsubscribe([apart], kind: .shardChannel)
        #expect(usersConnection.isClosed, "that shard has nothing left")
        #expect(subscriber.status.subscriptions.isEmpty)

        let old = RedisToolsTesting.standalone(server: .scripted(version: RedisVersion(6, 2, 24))) { command, _, _ in RedisToolsTesting.unscripted(command) }
        await #expect(throws: RedisPubSubError.shardedNeedsRedis7) { try await RedisPubSubSubscriber(session: old).subscribe([apart], kind: .shardChannel) }
    }

    @Test("A sharded channel the server drops while still wanted (its slot moved) says so")
    func droppedSharded() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        try await subscriber.subscribe([Self.data("shard.1")], kind: .shardChannel)
        let connection = try #require(session.openedConnections.first)
        connection.deliver(.array([.bulk("ssubscribe"), .bulk("shard.1"), .integer(1)]))
        await RedisToolsTesting.eventually { subscriber.status.isSubscribed }
        connection.deliver(.array([.bulk("sunsubscribe"), .bulk("shard.1"), .integer(0)]))
        await RedisToolsTesting.eventually { subscriber.status.problem != nil }
        #expect(subscriber.status.problem?.contains("slot moved") == true)
        #expect(!subscriber.status.isSubscribed)
    }

    @Test("A refused subscription and a lost connection show as problems, and a lost connection’s subscriptions are gone")
    func problems() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        try await subscriber.subscribe([Self.data("secret")], kind: .channel)
        let connection = try #require(session.openedConnections.first)
        connection.deliver(.error(RedisError(message: "NOPERM No permissions to access a channel")))
        await RedisToolsTesting.eventually { subscriber.status.problem != nil }
        #expect(subscriber.status.problem == "NOPERM No permissions to access a channel")
        connection.deliver(.array([.bulk("subscribe"), .bulk("secret"), .integer(1)]))
        await RedisToolsTesting.eventually { subscriber.status.isSubscribed }
        connection.fail(DatabaseError.connection(message: "The network went away."))
        await RedisToolsTesting.eventually { !subscriber.status.isSubscribed }
        #expect(subscriber.status.problem?.contains("lost its connection") == true)
        try await subscriber.subscribe([Self.data("secret")], kind: .channel)
        #expect(session.openedConnections.count == 2, "subscribing again opens a new connection")
    }

    @Test("Only the newest 5,000 messages are kept, while the count goes on")
    func ring() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let subscriber = RedisPubSubSubscriber(session: session)
        try await subscriber.subscribe([Self.data("busy")], kind: .channel)
        let connection = try #require(session.openedConnections.first)
        for index in 0..<5_010 { connection.deliver(.strings("message", "busy", "\(index)")) }
        await RedisToolsTesting.eventually { subscriber.status.receivedCount == 5_010 }
        #expect(subscriber.status.keptCount == RedisPubSubSubscriber.capacity)
        #expect(subscriber.messages.first?.payload == Self.data("10"))
        subscriber.clear()
        #expect(subscriber.messages.isEmpty && subscriber.status.latestSequence == 5_010)
        await subscriber.close()
    }

    // MARK: Publishing and the overview

    @Test("Publishing returns how many received it, a sharded message goes to the node with its slot, and a read-only connection may publish")
    func publish() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in command.name == "PUBLISH" ? RedisToolsFixtures.redis8Publish : RedisToolsFixtures.redis8SPublish }
        #expect(try await RedisPubSub.publish(Self.data("hello"), to: Self.data("news.pugs"), session: session) == 3)
        #expect(try await RedisPubSub.publishSharded(Self.data("sharded"), to: Self.data("shard.1"), session: session) == 1)
        #expect(session.sentLines == ["PUBLISH news.pugs hello", "SPUBLISH shard.1 sharded"])

        let cluster = RedisToolsTesting.clusterSession { _, _, _ in .integer(1) }
        _ = try await RedisPubSub.publishSharded(Self.data("x"), to: Self.data("{users}.signed-up"), session: cluster)
        let owner = RedisPubSub.owner(of: Self.data("{users}.signed-up"), in: await cluster.topology)
        #expect(cluster.sent.first?.node == owner)

        let readOnly = RedisToolsTesting.standalone(profile: RedisToolsTesting.readOnlyProfile) { _, _, _ in .integer(1) }
        #expect(try await RedisPubSub.publish(Self.data("x"), to: Self.data("y"), session: readOnly) == 1, "publishing changes no data")
        let old = RedisToolsTesting.standalone(server: .scripted(version: RedisVersion(6, 2, 24))) { _, _, _ in .integer(1) }
        await #expect(throws: RedisPubSubError.shardedNeedsRedis7) { _ = try await RedisPubSub.publishSharded(Self.data("x"), to: Self.data("y"), session: old) }
    }

    /// Answers PUBSUB as a server with `channels` (each with one subscriber), one pattern and the sharded channel shard.1.
    private static func pubsubResponder(_ command: RedisCommand) -> RedisValue {
        let words = command.arguments.map { String(decoding: $0, as: UTF8.self) }
        switch words.dropFirst().first?.uppercased() {
        case "CHANNELS": return RedisToolsFixtures.redis8PubSubChannels
        case "NUMSUB", "SHARDNUMSUB": return .array(words.dropFirst(2).flatMap { [RedisValue.bulk($0), .integer(1)] })
        case "NUMPAT": return RedisToolsFixtures.redis8PubSubNumPat
        case "SHARDCHANNELS": return RedisToolsFixtures.redis8PubSubShardChannels
        default: return RedisToolsTesting.unscripted(command)
        }
    }

    @Test("The overview lists channels with their subscribers, patterns and sharded channels, added up over a cluster’s nodes")
    func overview() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in Self.pubsubResponder(command) }
        let overview = try await RedisPubSub.overview(session: session)
        #expect(overview.channels.map(\.text) == ["news.cats", "news.pugs"])
        #expect(overview.channels.allSatisfy { $0.subscribers == 1 })
        #expect(overview.patternCount == 1)
        #expect(overview.shardChannels.map(\.text) == ["shard.1"])
        #expect(session.sentLines.contains("PUBSUB NUMSUB news.pugs news.cats"))

        let cluster = RedisToolsTesting.clusterSession { command, _, _ in Self.pubsubResponder(command) }
        let summed = try await RedisPubSub.overview(pattern: Self.data("news.*"), session: cluster)
        #expect(summed.channels.map(\.subscribers) == [6, 6])
        #expect(summed.patternCount == 6)
        #expect(cluster.sentLines.contains("PUBSUB CHANNELS news.*"))

        let old = RedisToolsTesting.standalone(server: .scripted(version: RedisVersion(6, 2, 24))) { command, _, _ in Self.pubsubResponder(command) }
        let oldOverview = try await RedisPubSub.overview(session: old)
        #expect(oldOverview.shardChannels.isEmpty)
        #expect(!old.sentLines.contains { $0.contains("SHARD") })
    }
}
