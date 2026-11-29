import Foundation
import Testing
@testable import PuggleDBKit

/// The Redis client against a real Redis 8 (`PUGGLEDB_LIVE_REDIS_URI`, see `LiveRedisSupport.swift`): sign-in in
/// both protocols, what the server can do, pipelines, Pub/Sub, MONITOR, transactions, read-only refusals, blocking
/// commands, cancellation and lost connections.
@Suite("Live: Redis client", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct LiveRedisClientTests {
    private var uri: String { RedisLive.uri ?? "" }

    @Test("Redis 8 signs in with RESP3 and lists its built-in modules with what they allow: catches capabilities missed on a real server")
    func serverInfo() async throws {
        let session = try await RedisLiveServers.connect(uri)
        let server = session.server
        #expect(server.protocolVersion == .resp3)
        #expect(server.version >= RedisVersion(8))
        #expect(server.mode == .standalone)
        #expect(server.databaseCount == 16)
        for name in ["search", "ReJSON", "timeseries", "bf", "vectorset"] {
            #expect(server.modules.contains { $0.name == name && $0.version != nil }, "\(name) in \(server.modules)")
        }
        let capabilities = server.capabilities
        #expect(capabilities.search && capabilities.json && capabilities.timeSeries && capabilities.probabilistic && capabilities.vectorSets)
        #expect(capabilities.acl && capabilities.hashFieldExpiration && capabilities.shardedPubSub)
        #expect((capabilities.searchVersion ?? RedisVersion(0)) >= RedisVersion(2))
        await session.disconnect()
    }

    @Test("Test Connection reports the version and the keys in each database: catches steps that fail on a real server")
    func testConnection() async throws {
        let steps = StepLog()
        let result = try await RedisLiveServers.connector.test(try RedisLiveServers.request(uri)) { steps.append($0) }
        #expect(steps.entries.contains { $0.kind == .serverVersion && $0.outcome == .succeeded && $0.detail == "Redis \(result.server.version)." })
        #expect(steps.entries.last?.kind == .listingDatabases)
        #expect(steps.entries.last?.outcome == .succeeded)
        #expect(steps.entries.last?.detail.hasPrefix("The server has 16 databases") == true)
        #expect(!steps.entries.contains { $0.outcome == .failed })
    }

    @Test("Commands and pipelines work in both protocols, error replies as values in pipelines: catches RESP2 or RESP3 replies read wrong")
    func commandsInBothProtocols() async throws {
        try await RedisLive.withScratchDatabase { _, database in
            for preference in [RedisProtocolPreference.resp3, .resp2] {
                let session = try await RedisLiveServers.connect(uri) { $0.protocolPreference = preference }
                #expect(session.server.protocolVersion == (preference == .resp3 ? .resp3 : .resp2))
                #expect(try await session.send(RedisCommand("SET", "string", RedisArgument(Data([0x00, 0xFF, 0x0A]))), database: database) == .ok)
                #expect(try await session.send(RedisCommand("GET", "string"), database: database) == .bulk(Data([0x00, 0xFF, 0x0A])))
                _ = try await session.send(RedisCommand("HSET", "hash", "a", "1", "b", "2"), database: database)
                let all = try await session.send(RedisCommand("HGETALL", "hash"), database: database)
                #expect(all.field("a") == .bulk("1"))
                #expect(all.field("b") == .bulk("2"))
                if preference == .resp3 { #expect(all.pairs != nil && all.elements == nil) }
                let replies = try await session.pipeline([
                    RedisCommand("INCR", "counter"), RedisCommand("HGET", "string", "x"), RedisCommand("INCRBYFLOAT", "float", "1.5"), RedisCommand("GET", "missing"),
                ], database: database)
                #expect(replies[0].int != nil)
                #expect(replies[1].error?.code == "WRONGTYPE")
                #expect(replies[2].double == 1.5 || replies[2].double == 3)
                #expect(replies[3] == .null)
                _ = try await session.send(RedisCommand("DEL", "float"), database: database)
                await session.disconnect()
            }
        }
    }

    @Test("A connection of its own subscribes, receives, and in RESP3 still runs commands; in RESP2 it gets arrays: catches Pub/Sub broken on a real server")
    func pubSub() async throws {
        for preference in [RedisProtocolPreference.resp3, .resp2] {
            let session = try await RedisLiveServers.connect(uri) { $0.protocolPreference = preference }
            let channel = "puggledb-live-\(UUID().uuidString)"
            let subscriber = try await session.openConnection(database: 0, on: nil, name: "PuggleDB-live-pubsub")
            var messages = subscriber.messages().makeAsyncIterator()
            try await subscriber.sendWithoutReply(RedisCommand("SUBSCRIBE", RedisArgument(channel)))
            let confirmation = try await subscriber.nextMessage(from: &messages)
            #expect(confirmation?.elements?.first == .bulk("subscribe"))
            if preference == .resp3 {
                if case .push = confirmation {} else { Issue.record("RESP3 confirmations should be pushes: \(String(describing: confirmation))") }
                #expect(try await subscriber.send(RedisCommand("ECHO", "while subscribed")) == .bulk("while subscribed"))
            } else {
                #expect(try await subscriber.send(RedisCommand("PING")) == .array([.bulk("pong"), .bulk("")]))
            }
            #expect(try await session.send(RedisCommand("PUBLISH", RedisArgument(channel), RedisArgument(Data([0x01, 0xFE]))), database: 0) == .integer(1))
            let message = try await subscriber.nextMessage(from: &messages)
            #expect(message?.elements == [.bulk("message"), .bulk(channel), .bulk(Data([0x01, 0xFE]))])
            try await subscriber.sendWithoutReply(RedisCommand("UNSUBSCRIBE"))
            #expect(try await subscriber.nextMessage(from: &messages)?.elements?.first == .bulk("unsubscribe"))
            #expect(try await subscriber.send(RedisCommand("ECHO", "after")) == .bulk("after"))
            await session.disconnect()
            #expect(subscriber.isClosed)
        }
    }

    @Test("MONITOR streams other connections' commands: catches monitor lines lost or taken for replies")
    func monitor() async throws {
        let session = try await RedisLiveServers.connect(uri)
        let monitor = try await session.openConnection(database: 0, on: nil, name: "PuggleDB-live-monitor")
        var lines = monitor.messages().makeAsyncIterator()
        try await monitor.sendWithoutReply(RedisCommand("MONITOR"))
        #expect(try await monitor.nextMessage(from: &lines) == .ok)
        let marker = "puggledb-monitor-\(UUID().uuidString)"
        _ = try await session.send(RedisCommand("ECHO", RedisArgument(marker)), database: 0)
        var found = false
        while !found, let line = try await monitor.nextMessage(from: &lines) {
            found = line.string?.contains(marker) == true
        }
        #expect(found)
        await session.disconnect()
    }

    @Test("Transactions and SELECT run in order on a connection of its own: catches MULTI or the database out of step")
    func transactions() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let connection = try await session.openConnection(database: database, on: nil, name: "PuggleDB-live-transaction")
            #expect(await connection.database == database)
            #expect(try await connection.send(RedisCommand("WATCH", "balance")) == .ok)
            #expect(try await connection.send(RedisCommand("MULTI")) == .ok)
            #expect(try await connection.send(RedisCommand("SET", "balance", "10")) == .simple("QUEUED"))
            #expect(try await connection.send(RedisCommand("INCRBY", "balance", "5")) == .simple("QUEUED"))
            #expect(try await connection.send(RedisCommand("EXEC")) == .array([.ok, .integer(15)]))
            let other = database == 15 ? 14 : database + 1
            #expect(try await connection.send(RedisCommand("SELECT", RedisArgument(other))) == .ok)
            #expect(await connection.database == other)
            #expect(try await connection.send(RedisCommand("GET", "balance")) == .null)
            #expect(try await session.send(RedisCommand("GET", "balance"), database: database) == .bulk("15"))
            await connection.close()
        }
    }

    @Test("A read-only session refuses writes, modules' too by the server's flags, and still reads: catches a write reaching a real server")
    func readOnly() async throws {
        let session = try await RedisLiveServers.connect(uri) { $0.isReadOnly = true }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("SET", "k", "v"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("JSON.SET", "k", "$", "1"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("TS.ADD", "t", "*", "1"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("VADD", "v", "VALUES", "1", "0.5", "e"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("CONFIG", "SET", "maxmemory-policy", "noeviction"), database: 0) }
        _ = try await session.send(RedisCommand("GET", "k"), database: 0)
        _ = try await session.send(RedisCommand("JSON.GET", "puggledb-missing"), database: 0)
        _ = try await session.send(RedisCommand("DBSIZE"), database: 0)
        _ = try await session.send(RedisCommand("CONFIG", "GET", "maxmemory"), database: 0)
        await session.disconnect()
    }

    @Test("A blocking command waits past the command timeout for its own timeout: catches BLPOP cut off by the default timeout")
    func blocking() async throws {
        // The command timeout leaves a few seconds' room for a server busy with every other live suite at once; the
        // blocking command still has to outlast it.
        let session = try await RedisLiveServers.connect(uri) { $0.commandTimeoutSeconds = 3 }
        let clock = ContinuousClock()
        let start = clock.now
        #expect(try await session.send(RedisCommand("BLPOP", RedisArgument("puggledb-empty-\(UUID().uuidString)"), "4"), database: 0) == .null)
        #expect(start.duration(to: clock.now) >= .seconds(3.9))
        await session.disconnect()
    }

    @Test("Cancelling a blocking command closes its connection, which the server sees go: catches a cancelled command left running on the server")
    func cancellation() async throws {
        let session = try await RedisLiveServers.connect(uri)
        let name = "PuggleDB-live-cancel-\(UUID().uuidString.prefix(8))"
        let connection = try await session.openConnection(database: 0, on: nil, name: name)
        #expect(try await RedisLiveServers.clients(named: name, on: session).count == 1)
        let task = Task { try await connection.send(RedisCommand("BLPOP", RedisArgument("puggledb-empty-\(UUID().uuidString)"), "0")) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(connection.isClosed)
        #expect(try await Live.eventually(within: .seconds(5)) { try await RedisLiveServers.clients(named: name, on: session).isEmpty })
        await session.disconnect()
    }

    @Test("Pooled connections the server kills are replaced on next use: catches a session stuck after its connections were dropped")
    func killedConnections() async throws {
        let name = "PuggleDB-live-pool-\(UUID().uuidString.prefix(8))"
        let session = try await RedisLiveServers.connect(uri) { $0.clientName = name }
        _ = try await session.send(RedisCommand("PING"), database: 0)
        let admin = try await RedisLiveServers.connect(uri)
        let pooled = try await RedisLiveServers.clients(named: name, on: admin)
        #expect(!pooled.isEmpty)
        for id in pooled { _ = try await admin.send(RedisCommand("CLIENT", "KILL", "ID", RedisArgument(id)), database: 0) }
        #expect(try await session.send(RedisCommand("ECHO", "back"), database: 0) == .bulk("back"))
        #expect(try await session.send(RedisCommand("SET", RedisArgument("puggledb-\(UUID().uuidString)"), "1", "EX", "5"), database: 0) == .ok)
        await admin.disconnect()
        await session.disconnect()
    }

    @Test("Connections name themselves and get their server ID: catches CLIENT SETNAME or CLIENT ID missing")
    func names() async throws {
        let session = try await RedisLiveServers.connect(uri)
        let name = "PuggleDB-live-name-\(UUID().uuidString.prefix(8))"
        let connection = try await session.openConnection(database: 0, on: nil, name: name)
        let ids = try await RedisLiveServers.clients(named: name, on: session)
        #expect(ids == [connection.clientID].compactMap { $0 })
        #expect(try await connection.send(RedisCommand("CLIENT", "GETNAME")) == .bulk(name))
        await session.disconnect()
    }
}

/// Signing in to a real server with a password, and as an ACL user with limited rights
/// (`PUGGLEDB_LIVE_REDIS_AUTH_URI`, `PUGGLEDB_LIVE_REDIS_ACL_URI`).
@Suite("Live: Redis sign-in", .enabled(if: RedisLiveServers.authURI != nil), .timeLimit(.minutes(3)))
struct LiveRedisSignInTests {
    @Test("The default user's password signs in with RESP3 and RESP2; a wrong or missing one is refused with advice: catches sign-in errors on a real server")
    func password() async throws {
        let uri = try #require(RedisLiveServers.authURI)
        for preference in [RedisProtocolPreference.resp3, .resp2] {
            let session = try await RedisLiveServers.connect(uri) { $0.protocolPreference = preference }
            #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
            await session.disconnect()
            var request = try RedisLiveServers.request(uri) { $0.protocolPreference = preference }
            request.secrets.password = "wrong"
            await #expect(throws: DatabaseError.configuration(
                message: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."
            )) {
                _ = try await RedisLiveServers.connector.connect(request)
            }
            request.secrets.password = nil
            let missing = await #expect(throws: DatabaseError.self) { _ = try await RedisLiveServers.connector.connect(request) }
            #expect(missing?.errorDescription?.hasSuffix("needs a password to sign in. Enter it in the connection’s settings.") == true)
        }
    }

    @Test("An ACL user without INFO, CONFIG or MODULE LIST still connects, learns the server from HELLO, and writes are refused by the server: catches restricted users locked out")
    func limitedUser() async throws {
        let uri = try #require(RedisLiveServers.aclURI)
        let steps = StepLog()
        let result = try await RedisLiveServers.connector.test(try RedisLiveServers.request(uri)) { steps.append($0) }
        #expect(result.server.version >= RedisVersion(8))
        #expect(result.server.databaseCount == 16)
        #expect(steps.entries.contains { $0.kind == .authenticating && $0.outcome == .succeeded && $0.detail.hasPrefix("Signed in as reader") })
        #expect(steps.entries.last?.outcome == .succeeded)
        let session = try await RedisLiveServers.connect(uri)
        #expect(session.server.capabilities.json)
        let refused = await #expect(throws: RedisError.self) { _ = try await session.send(RedisCommand("SET", "k", "v"), database: 0) }
        #expect(refused?.code == "NOPERM")
        _ = try await session.send(RedisCommand("GET", "k"), database: 0)
        await session.disconnect()
        var wrong = try RedisLiveServers.request(uri)
        wrong.secrets.password = "nope"
        await #expect(throws: DatabaseError.configuration(message: "The server refused the user name or password for reader: one of them is wrong, or the user is turned off.")) {
            _ = try await RedisLiveServers.connector.connect(wrong)
        }
    }
}

/// TLS to a real server that asks for a client certificate (`PUGGLEDB_LIVE_REDIS_TLS_URI`).
@Suite("Live: Redis TLS", .enabled(if: RedisLiveServers.tlsURI != nil), .timeLimit(.minutes(3)))
struct LiveRedisTLSTests {
    private func request(_ configure: (inout RedisProfile) -> Void = { _ in }) throws -> RedisConnectionRequest {
        let uri = try #require(RedisLiveServers.tlsURI)
        let ca = try RedisLiveServers.tlsCA()
        return try RedisLiveServers.request(uri, secrets: try RedisLiveServers.tlsClientSecrets()) { profile in
            profile.tls.caCertificate = ca
            profile.tls.usesClientCertificate = true
            configure(&profile)
        }
    }

    @Test("TLS with the CA and a client certificate connects with TLS 1.3: catches TLS failing against a real server")
    func connects() async throws {
        let steps = StepLog()
        let result = try await RedisLiveServers.connector.test(try request()) { steps.append($0) }
        #expect(result.tlsVersion == "TLS 1.3")
        let session = try await RedisLiveServers.connector.connect(try request())
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        let connection = try await session.openConnection(database: 0, on: nil, name: "PuggleDB-live-tls")
        #expect(try await connection.send(RedisCommand("ECHO", "secure")) == .bulk("secure"))
        await session.disconnect()
    }

    @Test("The TLS server name is checked instead of an IP address, and a server asking for a client certificate refuses a connection without one: catches SNI or client certificates ignored")
    func serverNameAndClientCertificate() async throws {
        let uri = try #require(RedisLiveServers.tlsURI)
        let (parsed, _) = try RedisConnectionString.parse(uri)
        let port = parsed.hosts.first?.port ?? 6380
        let byAddress = await #expect(throws: DatabaseError.self) {
            _ = try await RedisLiveServers.connector.connect(try request { $0.hosts = [RedisHost(host: "127.0.0.1", port: port)] })
        }
        #expect(byAddress?.errorDescription?.hasPrefix("The server’s certificate isn’t valid for 127.0.0.1.") == true)
        let named = try await RedisLiveServers.connector.connect(try request { profile in
            profile.hosts = [RedisHost(host: "127.0.0.1", port: port)]
            profile.tlsServerName = "redis.test"
        })
        await named.disconnect()
        let withoutCertificate = await #expect(throws: DatabaseError.self) {
            _ = try await RedisLiveServers.connector.connect(try request { $0.tls.usesClientCertificate = false })
        }
        #expect(withoutCertificate?.isConnectionFailure == true)
        let wrongCA = await #expect(throws: DatabaseError.self) {
            _ = try await RedisLiveServers.connector.connect(try request { $0.tls.caCertificate = try? RedisTestTLS.ca("other-ca.pem") })
        }
        #expect(wrongCA == .configuration(message: "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."))
    }
}

/// Older servers: Redis 6.2 (RESP3, ACL) and Redis 5 (no `HELLO`, no users) (`PUGGLEDB_LIVE_REDIS_62_URI`,
/// `PUGGLEDB_LIVE_REDIS_5_URI`).
@Suite("Live: Redis older servers", .enabled(if: RedisLiveServers.redis62URI != nil || RedisLiveServers.redis5URI != nil), .timeLimit(.minutes(3)))
struct LiveRedisOlderServerTests {
    @Test("Redis 6.2 speaks RESP3 and has what 6.2 has, nothing later: catches capabilities claimed for old servers")
    func redis62() async throws {
        guard let uri = RedisLiveServers.redis62URI else { return }
        let session = try await RedisLiveServers.connect(uri)
        #expect(session.server.protocolVersion == .resp3)
        #expect(session.server.version >= RedisVersion(6, 2) && session.server.version < RedisVersion(7))
        #expect(session.server.capabilities.popCount && session.server.capabilities.scanType)
        #expect(!session.server.capabilities.hashFieldExpiration && !session.server.capabilities.commandDocs && !session.server.capabilities.vectorSets)
        #expect(session.server.modules.isEmpty)
        let connection = try await session.openConnection(database: 1, on: nil, name: "PuggleDB-live-62")
        #expect(connection.clientID != nil)
        await session.disconnect()
        let resp2 = try await RedisLiveServers.connect(uri) { $0.protocolPreference = .resp2 }
        #expect(resp2.server.protocolVersion == .resp2)
        await resp2.disconnect()
    }

    @Test("Redis 5 falls back to RESP2 with AUTH and its password alone, refuses RESP3 and user names with advice: catches modern sign-in sent to old servers")
    func redis5() async throws {
        guard let uri = RedisLiveServers.redis5URI else { return }
        let steps = StepLog()
        let result = try await RedisLiveServers.connector.test(try RedisLiveServers.request(uri)) { steps.append($0) }
        #expect(result.server.version.major == 5)
        #expect(result.server.protocolVersion == .resp2)
        #expect(steps.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in with the password (RESP2).")))
        let session = try await RedisLiveServers.connect(uri)
        #expect(!session.server.capabilities.acl)
        let connection = try await session.openConnection(database: 2, on: nil, name: "PuggleDB-live-5")
        #expect(connection.clientID != nil)
        #expect(try await connection.send(RedisCommand("ECHO", "old")) == .bulk("old"))
        await session.disconnect()
        let resp3 = await #expect(throws: DatabaseError.self) { _ = try await RedisLiveServers.connect(uri) { $0.protocolPreference = .resp3 } }
        #expect(resp3?.errorDescription?.hasSuffix("doesn’t speak RESP3, which Redis 6 and later do. Choose RESP2 or Automatic for the protocol in the connection’s settings.") == true)
        let user = await #expect(throws: DatabaseError.self) { _ = try await RedisLiveServers.connect(uri) { $0.username = "alice" } }
        #expect(user?.errorDescription?.hasSuffix("runs a Redis older than 6.0, which has no users. Leave the user name empty and sign in with the password alone.") == true)
    }
}
