import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redis sample connector", .timeLimit(.minutes(1)))
struct RedisSampleConnectorTests {
    private typealias T = RedisSampleTest

    private static func request(_ configure: (inout RedisProfile) -> Void = { _ in }) -> RedisConnectionRequest {
        var profile = RedisProfile(name: "Pug Cache (Redis)", hosts: [RedisHost(host: "127.0.0.1", port: 6379)])
        configure(&profile)
        return RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets())
    }

    private static func connector() -> RedisSampleConnector {
        RedisSampleConnector(server: RedisSampleTest.sampleServer())
    }

    private final class Steps: @unchecked Sendable {
        // Unchecked: `steps` is only touched under `lock`.
        private let lock = NSLock()
        private var steps: [ConnectionTestStep] = []
        func add(_ step: ConnectionTestStep) { lock.withLock { steps.append(step) } }
        var all: [ConnectionTestStep] { lock.withLock { steps } }
    }

    @Test("Connecting gives a standalone Redis 8.2 session with JSON and without search, in RESP3 unless RESP2 is asked for: catches capabilities the sample can't back up")
    func connect() async throws {
        let connector = Self.connector()
        let session = try await connector.connect(Self.request())
        #expect(session.server.version == RedisVersion(8, 2, 3))
        #expect(session.server.mode == .standalone)
        #expect(session.server.protocolVersion == .resp3)
        #expect(session.server.databaseCount == 16)
        #expect(session.server.modules.map(\.name) == ["ReJSON"])
        let capabilities = session.server.capabilities
        #expect(capabilities.json && capabilities.jsonVersion.map { $0 >= RedisVersion(2) } == true)
        #expect(!capabilities.search && !capabilities.vectorSets && !capabilities.timeSeries && !capabilities.probabilistic)
        #expect(capabilities.hashFieldExpiration && capabilities.scanType && capabilities.commandDocs && capabilities.popCount)
        #expect(await session.topology == .standalone(RedisNode(host: "127.0.0.1", port: 6379)))
        #expect(await session.primaries == [RedisNode(host: "127.0.0.1", port: 6379)])
        let resp2 = try await connector.connect(Self.request { $0.protocolPreference = .resp2 })
        #expect(resp2.server.protocolVersion == .resp2)
        #expect(try await resp2.send(RedisCommand("HGETALL", "user:1001"), database: 0).elements != nil)
        #expect(try await session.send(RedisCommand("HGETALL", "user:1001"), database: 0).pairs?.count == 9)
        if case .map = try await session.send(RedisCommand("HGETALL", "user:1001"), database: 0) {} else { Issue.record("RESP3 HGETALL isn't a map") }
        await session.disconnect()
        await resp2.disconnect()
    }

    @Test("Test Connection reports each step and the keys in each database, and refuses unknown users as the client words it: catches steps out of order")
    func testConnection() async throws {
        let connector = Self.connector()
        let steps = Steps()
        let result = try await connector.test(Self.request()) { steps.add($0) }
        let order = steps.all.map(\.kind)
        #expect(order.first == .tunneling)
        #expect(order.last == .listingDatabases)
        #expect(steps.all.filter { $0.outcome == .failed }.isEmpty)
        #expect(steps.all.contains { $0.kind == .serverVersion && $0.outcome == .succeeded && $0.detail.contains("8.2.3") })
        #expect(result.keyspace.map(\.database) == [0, 1, 3])
        #expect(result.server.version == RedisVersion(8, 2, 3))
        let refused = Steps()
        await #expect(throws: DatabaseError.self) {
            _ = try await connector.test(Self.request { $0.username = "admin" }) { refused.add($0) }
        }
        #expect(refused.all.last?.kind == .authenticating)
        #expect(refused.all.last?.outcome == .failed)
        await #expect(throws: DatabaseError.configuration(message: "127.0.0.1:6379 has no database 99. Choose a database the server has (they’re numbered from 0) in the connection’s settings.")) {
            _ = try await connector.connect(Self.request { $0.database = 99 })
        }
        await #expect(throws: RedisError.self) { _ = try await connector.sentinelGroups(Self.request()) }
    }

    @Test("Shared sends refuse what the client refuses there: SELECT, HELLO, QUIT, subscriptions, MONITOR and open transactions: catches the sample allowing what a real session refuses")
    func pooledRefusals() async throws {
        let session = try await Self.connector().connect(Self.request())
        for line in ["SELECT 1", "HELLO 3", "AUTH x", "RESET", "QUIT", "SUBSCRIBE news", "PSUBSCRIBE *", "MONITOR", "MULTI", "WATCH a"] {
            do {
                _ = try await session.send(T.command(line), database: 0)
                Issue.record("\(line) wasn't refused")
            } catch let error as DatabaseError {
                guard case .invalidWrite = error else {
                    Issue.record("\(line) was refused with \(error)")
                    continue
                }
                #expect(error == RedisClientRules.refusal(forReplying: [T.command(line)]) ?? RedisClientRules.refusal(forPooled: [T.command(line)]), "\(line)")
            }
        }
        let replies = try await session.pipeline([RedisCommand("MULTI"), RedisCommand("SET", "tx", "1"), RedisCommand("INCR", "tx"), RedisCommand("EXEC")], database: 4)
        #expect(replies == [.ok, .simple("QUEUED"), .simple("QUEUED"), .array([.ok, .integer(2)])])
        #expect(try await session.send(RedisCommand("GET", "tx"), database: 4) == .bulk("2"))
        await #expect(throws: RedisError(message: "ERR wrong number of arguments for 'get' command")) {
            _ = try await session.send(RedisCommand("GET"), database: 0)
        }
        #expect(try await session.pipeline([RedisCommand("GET")], database: 0).first?.error != nil)
        await session.disconnect()
        await #expect(throws: CancellationError.self) { _ = try await session.send(RedisCommand("PING"), database: 0) }
        await #expect(throws: CancellationError.self) { _ = try await session.openConnection(database: 0, on: nil, name: "late") }
    }

    @Test("A read-only profile refuses writes before they reach the server, decided as the client decides, but lets reads and PUBLISH through: catches half-run pipelines")
    func readOnly() async throws {
        let connector = Self.connector()
        let session = try await connector.connect(Self.request { $0.isReadOnly = true })
        for line in ["SET a 1", "DEL user:1001", "HSET h f v", "JSON.SET j $ 1", "XGROUP CREATE events:orders g $", "CONFIG SET maxmemory 1", "FLUSHALL",
                     "SLOWLOG RESET", "CLIENT KILL ID 3", "EXPIRE user:1001 10"] {
            await #expect(throws: DatabaseError.readOnly, "\(line)") { _ = try await session.send(T.command(line), database: 0) }
        }
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await session.pipeline([RedisCommand("SET", "first", "1"), RedisCommand("SET", "second", "2", "X")], database: 0)
        }
        #expect(try await session.send(RedisCommand("EXISTS", "first"), database: 0) == .integer(0))
        #expect(try await session.send(RedisCommand("GET", "stats:orders:today"), database: 0) == .bulk("142"))
        #expect(try await session.send(RedisCommand("PUBLISH", "news", "hi"), database: 0) == .integer(0))
        #expect(try await session.send(RedisCommand("XINFO", "STREAM", "events:orders"), database: 0).field("length") == .integer(120))
        let connection = try await session.openConnection(database: 0, on: nil, name: "readonly")
        await #expect(throws: DatabaseError.readOnly) { _ = try await connection.send(RedisCommand("INCR", "n")) }
        #expect(try await connection.send(RedisCommand("SELECT", "1")) == .ok)
        await session.disconnect()
    }

    @Test("Connections of their own keep their database, protocol and transaction, and refuse what the client's refuse: catches SELECT leaking into the session")
    func dedicatedConnections() async throws {
        let session = try await Self.connector().connect(Self.request())
        let connection = try await session.openConnection(database: 3, on: nil, name: "workbench")
        #expect(await connection.database == 3)
        #expect(try await connection.send(RedisCommand("LLEN", "queue:emails")) == .integer(4))
        #expect(try await connection.send(RedisCommand("SELECT", "1")) == .ok)
        #expect(await connection.database == 1)
        #expect(try await connection.send(RedisCommand("HGET", "feature:flags", "new-checkout")) == .bulk("on"))
        #expect(try await session.send(RedisCommand("EXISTS", "feature:flags"), database: 0) == .integer(0))
        #expect(try await connection.send(RedisCommand("MULTI")) == .ok)
        #expect(try await connection.send(RedisCommand("INCR", "visits")) == .simple("QUEUED"))
        #expect(try await connection.send(RedisCommand("EXEC")) == .array([.integer(1)]))
        await #expect(throws: DatabaseError.self) { _ = try await connection.send(RedisCommand("SUBSCRIBE", "news")) }
        do {
            try await connection.sendWithoutReply(RedisCommand("GET", "a"))
            Issue.record("GET was sent without a reply")
        } catch let error as DatabaseError {
            #expect(error == .invalidWrite(message: "Only SUBSCRIBE, PSUBSCRIBE, SSUBSCRIBE, their UNSUBSCRIBEs and MONITOR are sent without waiting for a reply; GET has a reply of its own."))
        }
        #expect(connection.protocolVersion == .resp3)
        _ = try await connection.send(RedisCommand("HELLO", "2"))
        #expect(connection.protocolVersion == .resp2)
        let list = try await session.send(RedisCommand("CLIENT", "LIST"), database: 0).string ?? ""
        #expect(list.contains("name=workbench") && list.contains("name=PuggleDB"))
        var messages = connection.messages().makeAsyncIterator()
        await connection.close()
        #expect(connection.isClosed)
        #expect(try await messages.next() == nil)
        await #expect(throws: DatabaseError.connection(message: "The connection to 127.0.0.1:6379 was closed.")) {
            _ = try await connection.send(RedisCommand("PING"))
        }
        await session.disconnect()
    }

    @Test("Pub/Sub works between sessions of one connector: a subscriber's messages() gets confirmations and messages, in RESP2 and RESP3: catches messages never delivered")
    func pubsubBetweenSessions() async throws {
        let connector = Self.connector()
        let listener = try await connector.connect(Self.request { $0.protocolPreference = .resp2 })
        let publisher = try await connector.connect(Self.request())
        let subscriber = try await listener.openConnection(database: 0, on: nil, name: "pubsub")
        var messages = subscriber.messages().makeAsyncIterator()
        try await subscriber.sendWithoutReply(RedisCommand("SUBSCRIBE", "orders"))
        try await subscriber.sendWithoutReply(RedisCommand("PSUBSCRIBE", "pets:*"))
        #expect(try await messages.next() == .array([.bulk("subscribe"), .bulk("orders"), .integer(1)]))
        #expect(try await messages.next() == .array([.bulk("psubscribe"), .bulk("pets:*"), .integer(2)]))
        #expect(try await publisher.send(RedisCommand("PUBLISH", "orders", "ord:1"), database: 0) == .integer(1))
        #expect(try await publisher.send(RedisCommand("PUBLISH", "pets:pug", "woof"), database: 0) == .integer(1))
        #expect(try await messages.next() == .array([.bulk("message"), .bulk("orders"), .bulk("ord:1")]))
        #expect(try await messages.next() == .array([.bulk("pmessage"), .bulk("pets:*"), .bulk("pets:pug"), .bulk("woof")]))
        let pushes = try await publisher.openConnection(database: 0, on: nil, name: "pushes")
        var pushed = pushes.messages().makeAsyncIterator()
        try await pushes.sendWithoutReply(RedisCommand("SUBSCRIBE", "orders"))
        #expect(try await pushed.next() == .push([.bulk("subscribe"), .bulk("orders"), .integer(1)]))
        #expect(try await pushes.send(RedisCommand("GET", "stats:orders:today")) == .bulk("142"))
        #expect(try await listener.send(RedisCommand("PUBLISH", "orders", "ord:2"), database: 0) == .integer(2))
        #expect(try await pushed.next() == .push([.bulk("message"), .bulk("orders"), .bulk("ord:2")]))
        await listener.disconnect()
        await publisher.disconnect()
    }

    @Test("MONITOR on a connection streams other sessions' commands and refuses anything else: catches the monitor running commands and missing lines")
    func monitor() async throws {
        let connector = Self.connector()
        let watcher = try await connector.connect(Self.request())
        let worker = try await connector.connect(Self.request())
        let monitor = try await watcher.openConnection(database: 0, on: nil, name: "profiler")
        var lines = monitor.messages().makeAsyncIterator()
        try await monitor.sendWithoutReply(RedisCommand("MONITOR"))
        #expect(try await lines.next() == .ok)
        _ = try await worker.send(RedisCommand("GET", "stats:orders:today"), database: 0)
        _ = try await worker.send(RedisCommand("HGET", "feature:flags", "ar-try-on"), database: 1)
        let first = try await lines.next()
        let second = try await lines.next()
        #expect(first?.string?.hasSuffix("] \"GET\" \"stats:orders:today\"") == true)
        #expect(second?.string?.contains(" [1 ") == true)
        await #expect(throws: DatabaseError.invalidWrite(message: "This connection is running MONITOR, so it can’t run other commands. Close it, or use another connection.")) {
            _ = try await monitor.send(RedisCommand("GET", "a"))
        }
        await watcher.disconnect()
        await worker.disconnect()
    }

    @Test("Many tasks sending through one session at once each get their own replies, in their own databases: catches races on the shared client")
    func concurrentSends() async throws {
        let session = try await Self.connector().connect(Self.request())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for task in 0..<8 {
                group.addTask {
                    for _ in 0..<250 {
                        _ = try await session.send(RedisCommand("INCR", "counter"), database: 5)
                        let value = try await session.send(RedisCommand("GET", "stats:orders:today"), database: task % 2 == 0 ? 0 : 5)
                        #expect(value == (task % 2 == 0 ? .bulk("142") : .null))
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try await session.send(RedisCommand("GET", "counter"), database: 5) == .bulk("2000"))
        await session.disconnect()
    }

    @Test("A connection the server closes ends with an error, and QUIT ends it cleanly: catches messages() that never finishes and sends after a kill")
    func closing() async throws {
        let connector = Self.connector()
        let session = try await connector.connect(Self.request())
        let victim = try await session.openConnection(database: 0, on: nil, name: "victim")
        var messages = victim.messages().makeAsyncIterator()
        let id = try #require(victim.clientID)
        #expect(try await session.send(RedisCommand("CLIENT", "KILL", "ID", RedisArgument(id)), database: 0) == .integer(1))
        #expect(victim.isClosed)
        await #expect(throws: DatabaseError.connection(message: "127.0.0.1:6379 closed the connection.")) { _ = try await messages.next() }
        await #expect(throws: DatabaseError.connection(message: "127.0.0.1:6379 closed the connection.")) {
            _ = try await victim.send(RedisCommand("PING"))
        }
        let quitter = try await session.openConnection(database: 0, on: nil, name: "quitter")
        var ending = quitter.messages().makeAsyncIterator()
        #expect(try await quitter.send(RedisCommand("QUIT")) == .ok)
        #expect(quitter.isClosed)
        #expect(try await ending.next() == nil)
        await #expect(throws: DatabaseError.connection(message: "The connection to 127.0.0.1:6379 was closed with QUIT.")) {
            _ = try await quitter.send(RedisCommand("PING"))
        }
        await session.disconnect()
    }
}
