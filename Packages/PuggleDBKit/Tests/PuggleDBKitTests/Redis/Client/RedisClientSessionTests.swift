import Foundation
import Network
import Testing
@testable import PuggleDBKit

/// Sessions against scripted servers: Test Connection's steps, pools, pipelines, retries, timeouts, cancellation,
/// read-only refusals, sentinels and cluster nodes reached as standalone servers, and SSH tunnels.
@Suite("Redis client sessions", .timeLimit(.minutes(1)))
struct RedisClientSessionTests {
    // MARK: Test Connection

    @Test("Signing in is reported with the user or the password, and the protocol: catches a sign-in step that doesn't say who signed in")
    func signInSteps() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.password = "pug"
            settings.users = ["alice": .init(password: "wonderland")]
        }
        defer { server.stop() }
        let user = StepLog()
        _ = try await RedisClientConnector.scripted().test(server.request(password: "wonderland") { $0.username = "alice" }) { user.append($0) }
        #expect(user.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Signing in as alice…")))
        #expect(user.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice (RESP3).")))
        let password = StepLog()
        _ = try await RedisClientConnector.scripted().test(server.request(password: "pug") { $0.protocolPreference = .resp2 }) { password.append($0) }
        #expect(password.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Signing in with the password…")))
        #expect(password.entries.contains(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in with the password (RESP2).")))
    }

    @Test("A full Test Connection lists the version and the keys in each database: catches a result without the keyspace")
    func testConnectionResult() async throws {
        let server = try await ScriptedRedisServer.start { $0.version = "8.12.0" }
        defer { server.stop() }
        server.set(Data("a".utf8), Data("1".utf8), database: 0)
        server.set(Data("b".utf8), Data("2".utf8), database: 0)
        server.set(Data("c".utf8), Data("3".utf8), database: 3)
        let steps = StepLog()
        let result = try await RedisClientConnector.scripted().test(server.request()) { steps.append($0) }
        #expect(steps.entries == [
            ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed: the connection doesn’t use an SSH tunnel."),
            ConnectionTestStep(kind: .resolving, outcome: .skipped, detail: "Not needed: the connection lists its hosts."),
            ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Connecting to 127.0.0.1:\(server.port)…"),
            ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(server.port)."),
            ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Opening the session…"),
            ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as the default user, which needs no password (RESP3)."),
            ConnectionTestStep(kind: .discovering, outcome: .skipped, detail: "Not needed: a standalone server works on its own."),
            ConnectionTestStep(kind: .serverVersion, outcome: .running, detail: "Asking for the server’s version…"),
            ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: "Redis 8.12.0."),
            ConnectionTestStep(kind: .listingDatabases, outcome: .running, detail: "Counting the keys in each database…"),
            ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "The server has 16 databases. Database 0 holds 2 keys and database 3 holds 1 key."),
        ])
        #expect(result.server.version == RedisVersion(8, 12, 0))
        #expect(result.topology == .standalone(server.node))
        #expect(result.tlsVersion == nil)
        #expect(result.keyspace == [RedisKeyspaceEntry(database: 0, keys: 2), RedisKeyspaceEntry(database: 3, keys: 1)])
        #expect(result.sentinelGroups.isEmpty)
        #expect(try await Live.eventually(within: .seconds(5)) { server.openClients == 0 })
    }

    @Test("A failure is reported on the step it happened in: catches failures shown on the wrong step or not at all")
    func failedSteps() async throws {
        let server = try await ScriptedRedisServer.start { $0.password = "right" }
        defer { server.stop() }
        let steps = StepLog()
        await #expect(throws: DatabaseError.self) {
            _ = try await RedisClientConnector.scripted().test(server.request(password: "wrong")) { steps.append($0) }
        }
        #expect(steps.entries.last == ConnectionTestStep(
            kind: .authenticating, outcome: .failed,
            detail: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."
        ))
        let refused = StepLog()
        let profile = RedisProfile(hosts: [RedisHost(host: "127.0.0.1", port: 1)], connectTimeoutSeconds: 5)
        await #expect(throws: DatabaseError.self) {
            _ = try await RedisClientConnector.scripted().test(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets())) { refused.append($0) }
        }
        #expect(refused.entries.last == ConnectionTestStep(kind: .connecting, outcome: .failed, detail: "Couldn’t reach 127.0.0.1:1: connection refused."))
    }

    @Test("The keyspace reads as a sentence: catches awkward counts", arguments: [
        ([RedisKeyspaceEntry](), 16, "The server has 16 databases, all empty."),
        ([], 1, "The server has 1 database, which is empty."),
        ([RedisKeyspaceEntry(database: 0, keys: 1)], 1, "The server has 1 database. Database 0 holds 1 key."),
        ([RedisKeyspaceEntry(database: 0, keys: 1_200), RedisKeyspaceEntry(database: 2, keys: 3), RedisKeyspaceEntry(database: 9, keys: 1)], 16,
         "The server has 16 databases. Database 0 holds 1,200 keys, database 2 holds 3 keys, and database 9 holds 1 key."),
    ])
    func keyspaceSentence(_ keyspace: [RedisKeyspaceEntry], _ databases: Int, _ sentence: String) {
        #expect(RedisClientServerProbe.keyspaceSentence(keyspace, databaseCount: databases) == sentence)
    }

    // MARK: Commands and pipelines

    @Test("send returns the reply and throws error replies; pipeline returns every reply in order, errors as values: catches one error losing the others' replies")
    func sendAndPipeline() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in
                command.name == "BOOM" ? .value(.error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value"))) : nil
            }
        }
        defer { server.stop() }
        let session = try await server.connect()
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .bulk("v"))
        await #expect(throws: RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value")) {
            _ = try await session.send(RedisCommand("BOOM"), database: 0)
        }
        let replies = try await session.pipeline([RedisCommand("GET", "k"), RedisCommand("BOOM"), RedisCommand("ECHO", "after")], database: 0)
        #expect(replies == [.bulk("v"), .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value")), .bulk("after")])
        #expect(try await session.pipeline([], database: 0).isEmpty)
        let runner = session.runner(database: 0)
        #expect(try await runner.send(RedisCommand("ECHO", "via runner")) == .bulk("via runner"))
        await session.disconnect()
    }

    @Test("Pooled work shares a few connections per database, each selecting its database once: catches a connection per command or SELECT per command")
    func pools() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in command.name == "SLOW" ? .delay(.milliseconds(50), then: .value(.ok)) : nil }
        }
        defer { server.stop() }
        let session = try await server.connect(connector: .scripted(poolSize: 3)) { $0.database = 2 }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask { _ = try await session.send(RedisCommand("SLOW"), database: 2) }
                group.addTask { _ = try await session.send(RedisCommand("SLOW"), database: 5) }
            }
            try await group.waitForAll()
        }
        let counts = await session.poolCounts
        #expect(counts["127.0.0.1:\(server.port)/2"]?.lent == 0)
        #expect((counts["127.0.0.1:\(server.port)/2"]?.idle ?? 0) <= 3)
        #expect((counts["127.0.0.1:\(server.port)/5"]?.idle ?? 0) <= 3)
        #expect(server.connectionCount <= 6)
        #expect(server.lines.filter { $0 == "SELECT 5" }.count == counts["127.0.0.1:\(server.port)/5"]?.idle)
        // Every SLOW ran in the database its pool is for.
        #expect(server.received.filter { $0.command.name == "SLOW" }.allSatisfy { $0.database == 2 || $0.database == 5 })
        await session.disconnect()
    }

    @Test("One more connection the server has no room for, pooled or of its own, isn’t a lost connection while others to it are open, and is one when none is: catches a server at its maxclients closing every Workbench, subscription and pooled connection")
    func refusedConnection() async throws {
        let refusing = LockedValue(false)
        let server = try await ScriptedRedisServer.start { settings in
            settings.refusal = { refusing.value ? "ERR max number of clients reached" : nil }
        }
        defer { server.stop() }
        let session = try await server.connect()
        let workbench = try await session.openConnection(database: 0, on: nil, name: "workbench")
        _ = try await workbench.send(RedisCommand("MULTI"))
        refusing.set(true)
        // Pooled, in a database without a pool yet, and of its own.
        let pooled = await #expect(throws: DatabaseError.self) { _ = try await session.send(RedisCommand("GET", "k"), database: 3) }
        let own = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(database: 0, on: nil, name: "cli") }
        for refused in [pooled, own] {
            #expect(refused?.isConnectionFailure == false)
            #expect(refused?.errorDescription?.contains("has no room for another connection") == true, "\(refused?.errorDescription ?? "")")
        }
        #expect(try await workbench.send(RedisCommand("ECHO", "still in its transaction")) == .simple("QUEUED"))
        #expect(try await session.send(RedisCommand("ECHO", "pooled"), database: 0) == .bulk("pooled"))
        // Once the server ends them all, a connection it doesn’t take is a lost one.
        await server.dropConnections()
        let lostPooled = await #expect(throws: DatabaseError.self) { _ = try await session.send(RedisCommand("GET", "k"), database: 3) }
        let lostOwn = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(database: 0, on: nil, name: "cli") }
        for lost in [lostPooled, lostOwn] { #expect(lost?.isConnectionFailure == true) }
        await session.disconnect()
    }

    @Test("A pooled command the server has no room for waits, within the connect timeout, for a connection in use to come back: catches a command refused while another runs on the only connection")
    func waitsForRoom() async throws {
        let refusing = LockedValue(false)
        let release = LockedValue(false)
        let server = try await ScriptedRedisServer.start { settings in
            settings.refusal = { refusing.value ? "ERR max number of clients reached" : nil }
            settings.respond = { command, _ in
                if command.name == "HOLD" {
                    // Keeps its connection until the test lets it go.
                    while !release.value { try? await Task.sleep(for: .milliseconds(20)) }
                    return .value(.ok)
                }
                return command.name == "SLOW" ? .delay(.milliseconds(600), then: .value(.ok)) : nil
            }
        }
        defer { server.stop() }
        // The connect timeout bounds the wait, and also every connect and refusal before it, which a busy Mac may take
        // seconds over: long enough for those, so only the wait is measured against it.
        let limit = Duration.seconds(10)
        let session = try await server.connect { $0.connectTimeoutSeconds = 10 }
        refusing.set(true)
        // A command waits for the one that has the pool’s only connection.
        let slow = Task { try await session.send(RedisCommand("SLOW"), database: 0) }
        #expect(try await Live.eventually { server.received.contains { $0.command.name == "SLOW" } })
        #expect(try await session.send(RedisCommand("ECHO", "after"), database: 0) == .bulk("after"))
        #expect(try await slow.value == .ok)
        // For no longer than the connect timeout, then it fails with the server’s sentence.
        let held = Task { try await session.send(RedisCommand("HOLD"), database: 0) }
        #expect(try await Live.eventually { server.received.contains { $0.command.name == "HOLD" } })
        let started = ContinuousClock.now
        let waited = await #expect(throws: DatabaseError.self) { _ = try await session.send(RedisCommand("ECHO", "late"), database: 0) }
        let elapsed = started.duration(to: .now)
        release.set(true)
        #expect(waited?.errorDescription?.contains("has no room for another connection") == true, "\(waited?.errorDescription ?? "")")
        #expect(waited?.isConnectionFailure == false)
        #expect(elapsed >= limit - .milliseconds(100) && elapsed < limit + .seconds(15), "\(elapsed)")
        #expect(try await held.value == .ok)
        await session.disconnect()
    }

    @Test("Idle pooled connections are closed after the idle limit: catches connections kept open forever")
    func idleConnectionsClose() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        var connector = RedisClientConnector.scripted()
        connector.idleLimit = .milliseconds(200)
        connector.sweepInterval = .milliseconds(100)
        let session = try await server.connect(connector: connector)
        _ = try await session.send(RedisCommand("PING"), database: 0)
        #expect(try await Live.eventually(within: .seconds(5)) { server.openClients == 0 })
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
    }

    @Test("A pooled connection the server dropped while idle is replaced, even for a write, and a read lost after it was sent goes once more: catches stale connections failing commands")
    func lostConnections() async throws {
        let attempts = LockedValue(0)
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in
                guard command.name == "GET", command.arguments.last == Data("flaky".utf8) else { return nil }
                return attempts.withLock { count -> ScriptedRedisServer.Reply in
                    count += 1
                    return count == 1 ? .close : .value(.bulk("second try"))
                }
            }
        }
        defer { server.stop() }
        let opened = LockedValue<[any RedisClientStream]>([])
        var connector = RedisClientConnector.scripted()
        connector.streamWrapper = { stream in
            opened.withLock { $0.append(stream) }
            return stream
        }
        let session = try await server.connect(connector: connector)
        _ = try await session.send(RedisCommand("PING"), database: 0)
        await server.dropConnections()
        // The network tells the client in its own time. Until it has, a write could still go out on the dead connection
        // and be lost there, which no client can tell from a write the server ran: `refusedWrites` covers the write the
        // network refuses, and `writesNotRetried` the one that goes out and is lost.
        #expect(try await Live.eventually(within: .seconds(30)) { !opened.value.isEmpty && opened.value.allSatisfy { $0.hasEnded } })
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        #expect(server.lines.filter { $0 == "SET k v" }.count == 1)
        #expect(server.value(Data("k".utf8), database: 0) == Data("v".utf8))
        // The server reads this GET, then closes the connection without answering: a read, so it goes once more.
        #expect(try await session.send(RedisCommand("GET", "flaky"), database: 0) == .bulk("second try"))
        #expect(server.lines.filter { $0 == "GET flaky" }.count == 2)
        await session.disconnect()
    }

    @Test("A write the network refused goes once more on a fresh connection, routed or sent to a node, but only once: catches a write lost to a connection dropped a moment before")
    func refusedWrites() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        // How many more SETs to refuse, as the network refuses a write to a connection the server has just dropped,
        // before anything said so. Only SET: the handshakes of the fresh connections go through.
        let refusals = LockedValue(0)
        var connector = RedisClientConnector.scripted()
        connector.streamWrapper = { stream in
            RefusingRedisStream(stream) { bytes in
                guard Data(bytes).range(of: Data("$3\r\nSET\r\n".utf8)) != nil else { return false }
                return refusals.withLock { count in
                    defer { count = max(count - 1, 0) }
                    return count > 0
                }
            }
        }
        let session = try await server.connect(connector: connector)

        refusals.set(1)
        #expect(try await session.send(RedisCommand("SET", "k", "v"), database: 0) == .ok)
        #expect(refusals.value == 0)
        #expect(server.lines.filter { $0 == "SET k v" }.count == 1)
        refusals.set(1)
        #expect(try await session.send(RedisCommand("SET", "k", "w"), database: 0, on: server.node) == .ok)
        #expect(refusals.value == 0)
        #expect(server.lines.filter { $0 == "SET k w" }.count == 1)
        #expect(server.value(Data("k".utf8), database: 0) == Data("w".utf8))

        // Refused on the fresh connection too: the failure is the caller's, without a third try.
        for node in [nil, server.node] {
            refusals.set(3)
            let error = await #expect(throws: DatabaseError.self) {
                if let node {
                    _ = try await session.send(RedisCommand("SET", "k", "x"), database: 0, on: node)
                } else {
                    _ = try await session.send(RedisCommand("SET", "k", "x"), database: 0)
                }
            }
            #expect(error?.isConnectionFailure == true)
            #expect(refusals.value == 1)
        }
        #expect(server.lines.filter { $0 == "SET k x" }.isEmpty)
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .bulk("w"))
        await session.disconnect()
    }

    @Test("A write whose connection was lost before the reply is never sent twice: catches a write retried and applied twice")
    func writesNotRetried() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in command.name == "INCR" ? .close : nil }
        }
        defer { server.stop() }
        let session = try await server.connect()
        let error = await #expect(throws: DatabaseError.self) { _ = try await session.send(RedisCommand("INCR", "counter"), database: 0) }
        #expect(error?.isConnectionFailure == true)
        #expect(server.lines.filter { $0 == "INCR counter" }.count == 1)
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
    }

    // MARK: Timeouts and cancellation

    @Test("A reply that doesn't come within the command timeout closes the connection with a sentence; the next command gets a fresh one: catches a hung command blocking the pool")
    func commandTimeout() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in command.name == "HANG" ? .silence : nil }
        }
        defer { server.stop() }
        // Every command has the timeout, the connect's own questions and the fresh connection's PING too: five seconds
        // leaves them room on a busy Mac, and is still far from the default's thirty.
        let session = try await server.connect { $0.commandTimeoutSeconds = 5 }
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: DatabaseError.connection(
            message: "127.0.0.1:\(server.port) didn’t answer HANG within 5 seconds, so PuggleDB closed the connection. If the server needs longer, raise the command timeout in the connection’s settings."
        )) {
            _ = try await session.send(RedisCommand("HANG"), database: 0)
        }
        let waited = start.duration(to: clock.now)
        #expect(waited >= .seconds(5) && waited < .seconds(20), "waited \(waited)")
        #expect(server.lines.filter { $0 == "HANG" }.count == 1)
        #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
        await session.disconnect()
    }

    @Test("Blocking commands wait for their own timeout plus the command timeout, or as long as it takes for 0: catches BLPOP cut off by the default timeout")
    func blockingCommands() async throws {
        // Each reply comes after the command timeout alone has run out, and well within the timeout plus the time the
        // command blocks, so a busy Mac's slower replies still come in time (and a limit that leaves the blocking time out
        // still fails). The connect's own questions get the five seconds too.
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in
                ["BLPOP", "XREAD"].contains(command.name) ? .delay(.milliseconds(5_500), then: .value(.null)) : nil
            }
        }
        defer { server.stop() }
        let session = try await server.connect { $0.commandTimeoutSeconds = 5 }
        #expect(try await session.send(RedisCommand("BLPOP", "queue", "10"), database: 0) == .null)
        #expect(try await session.send(RedisCommand("BLPOP", "queue", "0"), database: 0) == .null)
        #expect(try await session.send(RedisCommand("XREAD", "COUNT", "1", "BLOCK", "10000", "STREAMS", "s", "$"), database: 0) == .null)
        await session.disconnect()
    }

    @Test("Blocking commands name how long they may wait: catches a blocking command's timeout read from the wrong argument", arguments: [
        ("BLPOP a b 5", 5.0), ("BRPOP a 0", Double.infinity), ("BZPOPMIN z 0.5", 0.5), ("BLMOVE a b LEFT RIGHT 3", 3.0), ("BRPOPLPUSH a b 4", 4.0),
        ("BLMPOP 2 1 a LEFT", 2.0), ("BZMPOP 0 1 z MIN", Double.infinity), ("XREAD BLOCK 1500 STREAMS s $", 1.5), ("XREAD COUNT 2 STREAMS s 0", nil),
        ("XREADGROUP GROUP BLOCK c BLOCK 0 STREAMS s >", Double.infinity), ("WAIT 1 2500", 2.5), ("WAIT 1 0", Double.infinity), ("WAITAOF 1 0 1000", 1.0),
        ("DEBUG SLEEP 2", 2.0), ("GET a", nil),
    ] as [(String, Double?)])
    func blockingSeconds(_ line: String, _ seconds: Double?) throws {
        let command = RedisCommand(arguments: try RedisCommandLine.split(line))
        #expect(RedisClientBlocking.seconds(command) == seconds)
    }

    @Test("Cancelling a task waiting on a reply closes that connection and throws CancellationError: catches a connection reused with a reply in flight")
    func cancellation() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in command.name == "SLOW" ? .delay(.seconds(20), then: .value(.ok)) : nil }
        }
        defer { server.stop() }
        let session = try await server.connect()
        _ = try await session.send(RedisCommand("PING"), database: 0)
        let before = server.connectionCount
        let task = Task { try await session.send(RedisCommand("SLOW"), database: 0) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try await session.send(RedisCommand("ECHO", "fresh"), database: 0) == .bulk("fresh"))
        #expect(server.connectionCount == before + 1)
        await session.disconnect()
    }

    // MARK: Read-only

    @Test("A read-only session refuses writes before sending, judging other commands by the flags the server reports once: catches a write reaching the server")
    func readOnly() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.respond = { command, _ in
                switch command.name {
                case "CUSTOM.READ", "EVAL_RO", "PUBLISH": .value(.integer(1))
                default: nil
                }
            }
        }
        defer { server.stop() }
        let session = try await server.connect { $0.isReadOnly = true }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("SET", "k", "v"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("FLUSHALL"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("CUSTOM.WRITE", "x"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("CONFIG", "SET", "maxmemory", "1"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) {
            _ = try await session.pipeline([RedisCommand("GET", "a"), RedisCommand("MULTI"), RedisCommand("DEL", "a"), RedisCommand("EXEC")], database: 0)
        }
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .null)
        #expect(try await session.send(RedisCommand("CUSTOM.READ"), database: 0) == .integer(1))
        #expect(try await session.send(RedisCommand("CUSTOM.READ"), database: 0) == .integer(1))
        #expect(try await session.send(RedisCommand("EVAL_RO", "return 1", "0"), database: 0) == .integer(1))
        #expect(try await session.send(RedisCommand("PUBLISH", "news", "hi"), database: 0) == .integer(1))
        #expect(!server.lines.contains { $0.hasPrefix("SET ") || $0 == "FLUSHALL" || $0.hasPrefix("CUSTOM.WRITE") || $0.hasPrefix("DEL") })
        // Each command's flags are asked for once.
        #expect(server.lines.filter { $0.contains("custom.read") }.count == 1)
        // A connection of its own refuses writes too.
        let connection = try await session.openConnection(database: 0, on: nil, name: "cli")
        await #expect(throws: DatabaseError.readOnly) { _ = try await connection.send(RedisCommand("SET", "k", "v")) }
        #expect(try await connection.send(RedisCommand("SELECT", "1")) == .ok)
        await session.disconnect()
    }

    @Test("When the server won't say what commands do, PuggleDB's own list decides: catches every command allowed, or refused, when COMMAND INFO is refused")
    func readOnlyFallback() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.denied = ["COMMAND"]
            settings.respond = { command, _ in command.name == "CUSTOM.WRITE" ? .value(.ok) : nil }
        }
        defer { server.stop() }
        let session = try await server.connect { $0.isReadOnly = true }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("SET", "k", "v"), database: 0) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await session.send(RedisCommand("JSON.SET", "k", "$", "1"), database: 0) }
        #expect(try await session.send(RedisCommand("GET", "k"), database: 0) == .null)
        // Unknown to PuggleDB's list, so allowed.
        #expect(try await session.send(RedisCommand("CUSTOM.WRITE"), database: 0) == .ok)
        #expect(server.lines.filter { $0.hasPrefix("COMMAND INFO") && !$0.contains("FT._LIST") }.count == 1)
        await session.disconnect()
    }

    // MARK: Shared connections

    @Test("Commands that would change a shared connection are refused there with a sentence: catches SELECT or MULTI leaking to the next caller")
    func pooledRefusals() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        for command in [RedisCommand("SELECT", "2"), RedisCommand("MULTI"), RedisCommand("WATCH", "k"), RedisCommand("HELLO", "2"), RedisCommand("RESET"),
                        RedisCommand("SUBSCRIBE", "news"), RedisCommand("MONITOR"), RedisCommand("SYNC"), RedisCommand("CLIENT", "REPLY", "OFF")] {
            let error = await #expect(throws: DatabaseError.self) { _ = try await session.send(command, database: 0) }
            if case .invalidWrite = error {} else { Issue.record("\(command) wasn’t refused before sending: \(String(describing: error))") }
        }
        let replies = try await session.pipeline([RedisCommand("MULTI"), RedisCommand("SET", "k", "v"), RedisCommand("GET", "k"), RedisCommand("EXEC")], database: 0)
        #expect(replies == [.ok, .simple("QUEUED"), .simple("QUEUED"), .array([.ok, .bulk("v")])])
        #expect(!server.lines.contains("SELECT 2"))
        await session.disconnect()
    }

    @Test("Commands go to a node only when it's one of the session's servers: catches a session opening pools to anywhere")
    func nodes() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect()
        #expect(await session.primaries == [server.node])
        #expect(try await session.send(RedisCommand("PING"), database: 0, on: server.node) == .simple("PONG"))
        #expect(try await session.runner(database: 0, on: server.node).pipeline([RedisCommand("ECHO", "x")]) == [.bulk("x")])
        await #expect(throws: DatabaseError.configuration(message: "10.9.9.9:6379 isn’t one of this connection’s servers.")) {
            _ = try await session.send(RedisCommand("PING"), database: 0, on: RedisNode(host: "10.9.9.9", port: 6379))
        }
        try await session.refreshTopology()
        await session.disconnect()
        await #expect(throws: CancellationError.self) { _ = try await session.send(RedisCommand("PING"), database: 0) }
    }

    // MARK: Deployments

    @Test("A cluster node reached as standalone returns redirects as errors: catches MOVED followed or swallowed when the connection says standalone")
    func clusterNodeAsStandalone() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.mode = "cluster"
            settings.respond = { command, _ in
                command.name == "GET" ? .value(.error(RedisError(message: "MOVED 15495 127.0.0.1:7002"))) : nil
            }
        }
        defer { server.stop() }
        let session = try await server.connect { $0.deployment = .standalone }
        #expect(session.server.mode == .cluster)
        #expect(session.server.databaseCount == 1)
        let error = await #expect(throws: RedisError.self) { _ = try await session.send(RedisCommand("GET", "a"), database: 0) }
        #expect(error?.code == "MOVED")
        await session.disconnect()
    }

    @Test("A sentinel reached as a server fails connect saying so, while Test Connection lists its groups: catches a sentinel taken for a data server")
    func sentinel() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.mode = "sentinel"
            settings.sentinelMasters = [
                ["name": "mymaster", "ip": "10.0.0.5", "port": "6379", "flags": "master", "num-slaves": "2", "num-other-sentinels": "2"],
                ["name": "cache", "ip": "10.0.0.9", "port": "6380", "flags": "master,s_down", "num-slaves": "0", "num-other-sentinels": "0"],
            ]
        }
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(server.port) is a Redis Sentinel, not a server that holds keys. Choose the Sentinel deployment and one of the groups it watches: cache or mymaster."
        )) {
            _ = try await server.connect()
        }
        let steps = StepLog()
        let result = try await RedisClientConnector.scripted().test(server.request()) { steps.append($0) }
        #expect(result.server.mode == .sentinel)
        #expect(result.sentinelGroups == [
            RedisSentinelGroup(name: "cache", primary: RedisNode(host: "10.0.0.9", port: 6380), replicaCount: 0, sentinelCount: 1, flags: ["master", "s_down"]),
            RedisSentinelGroup(name: "mymaster", primary: RedisNode(host: "10.0.0.5", port: 6379), replicaCount: 2, sentinelCount: 3, flags: ["master"]),
        ])
        #expect(steps.entries.contains(ConnectionTestStep(kind: .discovering, outcome: .succeeded, detail: "Found 2 groups: cache and mymaster.")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: "Redis Sentinel 8.2.0.")))
        #expect(steps.entries.last == ConnectionTestStep(
            kind: .listingDatabases, outcome: .skipped, detail: "Not needed: a sentinel holds no keys. Choose one of the groups it watches to connect to."
        ))
        let groups = try await RedisClientConnector.scripted().sentinelGroups(server.request { $0.deployment = .sentinel })
        #expect(groups.map(\.name) == ["cache", "mymaster"])
        #expect(try await Live.eventually(within: .seconds(5)) { server.openClients == 0 })
    }

    @Test("sentinelGroups on a server that isn't a sentinel says so: catches a data server's error shown raw")
    func notASentinel() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(server.port) isn’t a sentinel: it doesn’t know SENTINEL MASTERS. Check the host and port (sentinels usually listen on 26379)."
        )) {
            _ = try await RedisClientConnector.scripted().sentinelGroups(server.request())
        }
    }

    @Test("Settings that can't work fail before anything is sent: catches empty hosts or impossible ports reaching the network")
    func badSettings() async throws {
        func failure(_ profile: RedisProfile) async -> DatabaseError? {
            await #expect(throws: DatabaseError.self) {
                _ = try await RedisClientConnector.scripted().connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
            }
        }
        #expect(await failure(RedisProfile(hosts: [])) == .configuration(message: "Add at least one host."))
        #expect(await failure(RedisProfile(hosts: [RedisHost(host: " ")])) == .configuration(message: "A host is empty. Enter the server’s host name or address."))
        #expect(await failure(RedisProfile(hosts: [RedisHost(host: "h", port: 0)])) == .configuration(message: "0 isn’t a valid port for h. Use a number from 1 to 65535."))
        #expect(await failure(RedisProfile(transport: .ssh)) == .configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off."))
        #expect(await failure(RedisProfile(tls: TLSSettings(isEnabled: true, usesClientCertificate: true)))
            == .configuration(message: "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings."))
    }

    // MARK: SSH tunnels

    @Test("Through an SSH tunnel: the tunnel opens first, every connection goes through it, and disconnecting closes it: catches connections bypassing the tunnel")
    func tunnel() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let harness = RedisTunnelHarness(targets: ["cache.internal:6379": server.port])
        var profile = server.profile()
        profile.hosts = [RedisHost(host: "cache.internal")]
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let secrets = ConnectionSecrets(sshPassword: SSHHarness.password)
        let steps = StepLog()
        _ = try await harness.connector.test(RedisConnectionRequest(profile: profile, secrets: secrets)) { steps.append($0) }
        #expect(steps.entries.first == ConnectionTestStep(kind: .tunneling, outcome: .running, detail: "Connecting to bastion.example.com:22…"))
        #expect(steps.entries[1].detail.hasPrefix("Signed in to bastion.example.com as deploy, host key SHA256:"))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to cache.internal:6379.")))

        let session = try await harness.connector.connect(RedisConnectionRequest(profile: profile, secrets: secrets))
        #expect(try await session.send(RedisCommand("SET", "k", "through"), database: 0) == .ok)
        let connection = try await session.openConnection(database: 0, on: nil, name: "tunneled")
        #expect(try await connection.send(RedisCommand("GET", "k")) == .bulk("through"))
        let tunnel = try #require((session as? RedisClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
        #expect(connection.isClosed)
    }
}

/// A connector whose SSH connections reach in-process SSH servers that forward each `host:port` in `targets` to a
/// scripted server's port on 127.0.0.1.
final class RedisTunnelHarness: Sendable {
    let connector: RedisClientConnector

    init(targets: [String: UInt16]) {
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in
            targets[HostAddress(host: host, port: port).displayString].map(PGBridgeTarget.init)
        }
        let finalBehavior = behavior
        var connector = RedisClientConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        connector.sshStreamOpener = { _, _, _, _ in
            TestSSHServer.start(finalBehavior).1
        }
        self.connector = connector
    }
}

/// A real stream that refuses the writes `refuses` picks, as the network refuses a write to a connection the server
/// has just dropped before anything said so: none of it is sent.
private final class RefusingRedisStream: RedisClientStream {
    private let inner: any RedisClientStream
    private let refuses: @Sendable ([UInt8]) -> Bool

    init(_ inner: any RedisClientStream, refuses: @escaping @Sendable ([UInt8]) -> Bool) {
        self.inner = inner
        self.refuses = refuses
    }

    var tlsVersion: String? { inner.tlsVersion }
    var hasEnded: Bool { inner.hasEnded }

    func send(_ bytes: [UInt8]) async throws {
        guard !refuses(bytes) else { throw DatabaseError.connection(message: "The network refused the write.") }
        try await inner.send(bytes)
    }

    func receive() async throws -> [UInt8] {
        try await inner.receive()
    }

    func close() {
        inner.close()
    }
}
