import Foundation
import Network
import Testing
@testable import PuggleDBKit

/// Sessions against scripted servers: Test Connection's steps, pools, dedicated connections, several hosts with
/// target_session_attrs, and SSH tunnels.
@Suite("PostgreSQL sessions", .timeLimit(.minutes(1)))
struct PGSessionTests {
    private func request(_ profile: PostgresProfile, password: String? = nil) -> PostgresConnectionRequest {
        PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password))
    }

    // MARK: Test Connection

    @Test("Test Connection reports each step, skipping the ones PostgreSQL doesn't need, and disconnects")
    func testConnectionSteps() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.databases = [PGDatabase(name: "postgres"), PGDatabase(name: "shop"), PGDatabase(name: "template0", isTemplate: true)]
        }
        defer { server.stop() }
        let steps = StepLog()
        let result = try await PostgresClientConnector.scripted().test(request(server.profile())) { steps.append($0) }
        #expect(steps.entries == [
            ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed: the connection doesn’t use an SSH tunnel."),
            ConnectionTestStep(kind: .resolving, outcome: .skipped, detail: "Not needed: the connection lists its hosts."),
            ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Connecting to 127.0.0.1:\(server.port)…"),
            ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(server.port)."),
            ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Signing in as alice…"),
            ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in as alice: the server asked for no password."),
            ConnectionTestStep(kind: .discovering, outcome: .skipped, detail: "Not needed: a PostgreSQL connection works with one server."),
            ConnectionTestStep(kind: .serverVersion, outcome: .running, detail: "Asking for the server’s version…"),
            ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: "PostgreSQL 17.2."),
            ConnectionTestStep(kind: .listingDatabases, outcome: .running, detail: "Listing the databases…"),
            ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "Found 3 databases."),
        ])
        #expect(result == PostgresTestResult(serverVersion: PGServerVersion(number: 170_002, text: "17.2"), tlsVersion: nil, databases: ["postgres", "shop", "template0"]))
        #expect(try await Live.eventually(within: .seconds(5)) { server.openSessions == 0 })
    }

    @Test("A failure is reported on the step it happened in")
    func failedSteps() async throws {
        let refused = PostgresProfile(hosts: [PostgresHost(host: "127.0.0.1", port: 1)], username: "alice", connectTimeoutSeconds: 5)
        let steps = StepLog()
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach 127.0.0.1:1: connection refused.")) {
            _ = try await PostgresClientConnector.scripted().test(request(refused)) { steps.append($0) }
        }
        #expect(steps.entries.last == ConnectionTestStep(kind: .connecting, outcome: .failed, detail: "Couldn’t reach 127.0.0.1:1: connection refused."))

        let server = try await ScriptedPostgresServer.start { $0.auth = .scram(password: "pug") }
        defer { server.stop() }
        let signIn = StepLog()
        await #expect(throws: DatabaseError.self) {
            _ = try await PostgresClientConnector.scripted().test(request(server.profile(), password: "nope")) { signIn.append($0) }
        }
        #expect(signIn.entries.last?.kind == .authenticating)
        #expect(signIn.entries.last?.outcome == .failed)
        #expect(signIn.entries.last?.detail.hasPrefix("The server refused the password for alice") == true)
    }

    @Test("The database list gives owners, encodings, templates, sizes where readable, and comments")
    func databases() async throws {
        let listed = [PGDatabase(name: "postgres", owner: "postgres", size: 8_000_000, comment: "default administrative connection database"),
                      PGDatabase(name: "secret", owner: "bob", encoding: "LATIN1", allowsConnections: false),
                      PGDatabase(name: "template1", owner: "postgres", isTemplate: true, size: 7_000_000)]
        let server = try await ScriptedPostgresServer.start { $0.databases = listed }
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server.profile()))
        #expect(try await session.databases() == listed)
        await session.disconnect()
    }

    // MARK: Pools

    @Test("Pooled work shares a few connections per database, and each database gets a pool of its own")
    func pooling() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { _, _ in .delay(.milliseconds(30), then: .text(["n"], [["1"]])) }
        }
        defer { server.stop() }
        var connector = PostgresClientConnector.scripted()
        connector.poolSize = 2
        let session = try await connector.connect(request(server.profile()))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask { _ = try await session.query("SELECT \(index)", in: index % 2 == 0 ? "postgres" : "shop") }
            }
            try await group.waitForAll()
        }
        let databases = server.startups.map { $0["database"] ?? "" }
        #expect(databases.filter { $0 == "postgres" }.count == 2)
        #expect(databases.filter { $0 == "shop" }.count == 2)
        await session.disconnect()
    }

    @Test("Two databases whose names differ only in how an accent is written each get a pool of their own, whose connections signed in to that database: catches a statement for one run in the other, as pools kept under a String take the two for one")
    func accentTwins() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server.profile())) as! PGClientSession
        var signedInTo: [String] = []
        for database in [composed, decomposed, composed, decomposed] {
            signedInTo.append(try await session.withConnection(to: database) { $0.database })
            _ = try await session.query("SELECT 1", in: database)
        }
        #expect(EquivalentNames.bytes(signedInTo) == EquivalentNames.bytes([composed, decomposed, composed, decomposed]))
        // One connection to each, signed in by the name as written, and reused.
        let started = server.startups.compactMap { $0["database"] }.filter { $0 != "postgres" }
        #expect(EquivalentNames.bytes(started) == EquivalentNames.bytes([composed, decomposed]))
        let pools = session.pools
        #expect(pools.count == 3)
        #expect(pools[ScalarName(composed)] != nil && pools[ScalarName(decomposed)] != nil && pools[ScalarName(composed)] !== pools[ScalarName(decomposed)])
        await session.disconnect()
    }

    @Test("A connection given back in a transaction is closed, not lent again; handlers set while lent are cleared")
    func checkIn() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server.profile()))
        let first = try await session.withConnection(to: "postgres") { connection in
            await connection.setNoticeHandler { _ in }
            return connection.processID
        }
        #expect(try await session.withConnection(to: "postgres") { $0.processID } == first)
        let open = try await session.withConnection(to: "postgres") { connection in
            _ = try await connection.execute("BEGIN")
            return connection.processID
        }
        #expect(open == first)
        let next = try await session.withConnection(to: "postgres") { $0.processID }
        #expect(next != first)
        #expect(server.events.contains(.terminate))
        await session.disconnect()
    }

    @Test("Idle pooled connections are closed after a while")
    func idleConnections() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        var connector = PostgresClientConnector.scripted()
        connector.idleLimit = .milliseconds(200)
        connector.sweepInterval = .milliseconds(100)
        let session = try await connector.connect(request(server.profile()))
        _ = try await session.query("SELECT 1", in: "postgres")
        #expect(server.openSessions == 1)
        #expect(try await Live.eventually(within: .seconds(5)) { server.openSessions == 0 })
        _ = try await session.query("SELECT 1", in: "postgres")
        #expect(server.startups.count == 2)
        await session.disconnect()
    }

    @Test("Disconnecting closes pooled and dedicated connections; the session refuses work after")
    func disconnect() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server.profile()))
        let console = try await session.openConnection(to: "shop")
        _ = try await session.query("SELECT 1", in: "other")
        #expect(server.openSessions == 3)
        await session.disconnect()
        #expect(try await Live.eventually(within: .seconds(5)) { server.openSessions == 0 })
        await #expect(throws: (any Error).self) { _ = try await console.query("SELECT 1") }
        await #expect(throws: CancellationError.self) { _ = try await session.query("SELECT 1", in: "postgres") }
        await #expect(throws: CancellationError.self) { _ = try await session.openConnection(to: "postgres") }
    }

    @Test("Closing a connection and waiting for the server returns once the server has ended it, which a server process dropping temporary tables takes a moment to do, and waits only so long for one that doesn't: catches a console's Reconnect refused at its role's connection limit")
    func closeAndWaitForServer() async throws {
        let server = try await ScriptedPostgresServer.start { $0.endDelay = .milliseconds(400) }
        defer { server.stop() }
        let session = try await PostgresClientConnector.scripted().connect(request(server.profile()))
        let open = server.openSessions
        let console = try await session.openConnection(to: "shop")
        #expect(server.openSessions == open + 1)
        await console.closeAndWaitForServer()
        #expect(server.openSessions == open)
        #expect(server.events.contains(.terminate))
        await session.disconnect()

        let keeping = try await ScriptedPostgresServer.start { $0.endDelay = .seconds(3) }
        defer { keeping.stop() }
        let other = try await PostgresClientConnector.scripted().connect(request(keeping.profile()))
        let kept = try #require(try await other.openConnection(to: "shop") as? PGClientConnection)
        let started = ContinuousClock.now
        await kept.close(waitingUpTo: .milliseconds(200))
        #expect(ContinuousClock.now - started < .seconds(2))
        await other.disconnect()
    }

    // MARK: Several hosts

    @Test("Hosts are tried in order: one that can't be reached is passed over, and Test Connection says so")
    func failover() async throws {
        let server = try await ScriptedPostgresServer.start()
        defer { server.stop() }
        var profile = server.profile()
        profile.hosts = [PostgresHost(host: "127.0.0.1", port: 1), server.host]
        let steps = StepLog()
        _ = try await PostgresClientConnector.scripted().test(request(profile)) { steps.append($0) }
        #expect(steps.entries.contains(ConnectionTestStep(
            kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(server.port). Couldn’t reach 127.0.0.1:1: connection refused."
        )))
    }

    @Test("A server that's starting up is passed over too, but a refused sign-in stops at that server")
    func passingOver() async throws {
        let starting = try await ScriptedPostgresServer.start { $0.startupError = PGNotice(severity: "FATAL", code: "57P03", message: "the database system is starting up") }
        let refusing = try await ScriptedPostgresServer.start { $0.auth = .cleartext(password: "other") }
        let fine = try await ScriptedPostgresServer.start()
        defer {
            starting.stop()
            refusing.stop()
            fine.stop()
        }
        var profile = fine.profile()
        profile.hosts = [starting.host, fine.host]
        let session = try await PostgresClientConnector.scripted().connect(request(profile, password: "pug"))
        #expect(fine.startups.count == 1)
        await session.disconnect()
        profile.hosts = [refusing.host, fine.host]
        await #expect(throws: DatabaseError.self) { _ = try await PostgresClientConnector.scripted().connect(request(profile, password: "pug")) }
        #expect(fine.startups.count == 1)
    }

    @Test("target_session_attrs picks the server that fits, from reported parameters or by asking", arguments: [false, true])
    func targets(olderServers: Bool) async throws {
        let primary = try await ScriptedPostgresServer.start { $0.isOlderThan14 = olderServers }
        let readOnly = try await ScriptedPostgresServer.start {
            $0.isReadOnly = true
            $0.isOlderThan14 = olderServers
        }
        let standby = try await ScriptedPostgresServer.start {
            $0.inRecovery = true
            $0.isReadOnly = true
            $0.isOlderThan14 = olderServers
        }
        defer {
            primary.stop()
            readOnly.stop()
            standby.stop()
        }
        func chosen(_ target: PostgresTargetSession, _ servers: [ScriptedPostgresServer]) async throws -> UInt16? {
            var profile = primary.profile()
            profile.hosts = servers.map(\.host)
            profile.targetSession = target
            let session = try await PostgresClientConnector.scripted().connect(request(profile))
            defer { Task { await session.disconnect() } }
            return (session as? PGClientSession).map { UInt16($0.host.port) }
        }
        #expect(try await chosen(.readWrite, [readOnly, standby, primary]) == primary.port)
        #expect(try await chosen(.readOnly, [primary, readOnly]) == readOnly.port)
        #expect(try await chosen(.primary, [standby, readOnly]) == readOnly.port)
        #expect(try await chosen(.standby, [primary, standby]) == standby.port)
        #expect(try await chosen(.preferStandby, [primary, standby]) == standby.port)
        #expect(try await chosen(.preferStandby, [readOnly, primary]) == readOnly.port)
        #expect(try await chosen(.any, [standby, primary]) == standby.port)
        if olderServers {
            #expect(readOnly.queries.contains("SHOW transaction_read_only"))
            #expect(standby.queries.contains("SELECT pg_catalog.pg_is_in_recovery()"))
        } else {
            #expect(!readOnly.queries.contains("SHOW transaction_read_only"))
        }
        var profile = primary.profile()
        profile.hosts = [readOnly.host, standby.host]
        profile.targetSession = .readWrite
        await #expect(throws: DatabaseError.connection(
            message: "No server takes read-write sessions. 127.0.0.1:\(readOnly.port) is read-only. 127.0.0.1:\(standby.port) is read-only."
        )) {
            _ = try await PostgresClientConnector.scripted().connect(request(profile))
        }
    }

    @Test("A read-only profile judges read-write by recovery alone, since its own setting makes every server read-only")
    func readOnlyProfile() async throws {
        let primary = try await ScriptedPostgresServer.start()
        defer { primary.stop() }
        var profile = primary.profile()
        profile.isReadOnly = true
        profile.hosts = [primary.host, primary.host]
        profile.targetSession = .readWrite
        let session = try await PostgresClientConnector.scripted().connect(request(profile))
        #expect(primary.startups.first?["options"] == "-c default_transaction_read_only=on")
        await session.disconnect()
    }

    @Test("A server that takes no more connections refuses just the one more: what’s open goes on there, its transaction too, and the session stays with that server, whether the connection lists others or not: catches consoles, tables and the explorer split between two servers", arguments: [false, true])
    func refusedConnection(listsAnother: Bool) async throws {
        let refusing = LockedValue(false)
        let full = PGNotice(severity: "FATAL", code: "53300", message: "too many connections for role \"alice\"")
        let server = try await ScriptedPostgresServer.start { settings in
            settings.startupRefusal = { refusing.value ? full : nil }
            settings.respond = { _, _ in .text(["n"], [["1"]]) }
        }
        let other = try await ScriptedPostgresServer.start()
        defer {
            server.stop()
            other.stop()
        }
        var profile = server.profile()
        if listsAnother { profile.hosts = [server.host, other.host] }
        let session = try await PostgresClientConnector.scripted().connect(request(profile))
        let console = try await session.openConnection(to: "postgres")
        _ = try await console.execute("BEGIN")
        refusing.set(true)
        // Of its own, and pooled in a database without a pool yet.
        let own = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(to: "postgres") }
        let pooled = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "shop") }
        for refused in [own, pooled] {
            #expect(refused?.errorDescription?.contains("has no room for another connection (too many connections for role \"alice\")") == true,
                    "\(refused?.errorDescription ?? "")")
        }
        #expect(other.startups.isEmpty)
        #expect(await console.transactionStatus == .inTransaction)
        #expect(try await console.query("SELECT 1").rows == [["1"]])
        #expect(try await session.query("SELECT 1", in: "postgres").rows == [["1"]])
        // With none of the session’s open, the connection’s other hosts are tried, as when it connected.
        server.dropConnections()
        if listsAnother {
            #expect(try await Live.eventually {
                guard let again = try? await session.openConnection(to: "postgres") else { return false }
                await again.close()
                return true
            })
            #expect(!other.startups.isEmpty)
        }
        await session.disconnect()
    }

    @Test("A pooled connection the server has no room for waits, within the connect timeout, for one another caller has to come back, and fails at once when only the caller’s own could: catches a second read refused while the first is out, and a caller waiting for itself")
    func waitsForRoom() async throws {
        let refusing = LockedValue(false)
        let full = PGNotice(severity: "FATAL", code: "53300", message: "too many connections for role \"alice\"")
        let server = try await ScriptedPostgresServer.start { settings in
            settings.startupRefusal = { refusing.value ? full : nil }
            settings.respond = { _, _ in .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        // The connect timeout bounds the wait, and also every connect and refusal before it, which a busy Mac may take
        // seconds over: long enough for those, so only the wait is measured against it.
        let limit = Duration.seconds(10)
        var profile = server.profile()
        profile.connectTimeoutSeconds = 10
        let session = try await PostgresClientConnector.scripted().connect(request(profile)) as! PGClientSession
        refusing.set(true)
        let pool = try #require(session.pools[ScalarName("postgres")])

        // Inside its own use of the pool’s only connection, a caller can’t wait for that one to come back.
        let nested = try await session.withConnection(to: "postgres") { _ in
            let started = ContinuousClock.now
            let error = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "postgres") }
            return (error?.errorDescription ?? "", started.duration(to: .now))
        }
        #expect(nested.0.contains("has no room for another connection"), "\(nested.0)")
        #expect(nested.1 < limit / 2, "\(nested.1)")

        // Another caller’s read waits for it.
        let letGo = LockedValue(false)
        let first = Task { try await session.withConnection(to: "postgres") { _ in while !letGo.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(try await Live.eventually { await pool.counts.lent == 1 })
        let asked = server.startups.count
        let second = Task { try await session.query("SELECT 1", in: "postgres") }
        #expect(try await Live.eventually { server.startups.count > asked })
        letGo.set(true)
        #expect(try await second.value.rows == [["1"]])
        try await first.value

        // For no longer than the connect timeout, then it fails with the server’s sentence.
        let keep = LockedValue(true)
        let holder = Task { try await session.withConnection(to: "postgres") { _ in while keep.value { try await Task.sleep(for: .milliseconds(20)) } } }
        #expect(try await Live.eventually { await pool.counts.lent == 1 })
        let started = ContinuousClock.now
        let waited = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "postgres") }
        let elapsed = started.duration(to: .now)
        #expect(waited?.errorDescription?.contains("has no room for another connection") == true, "\(waited?.errorDescription ?? "")")
        #expect(elapsed >= limit - .milliseconds(100) && elapsed < limit + .seconds(15), "\(elapsed)")
        keep.set(false)
        try await holder.value
        await session.disconnect()
    }

    // MARK: SSH tunnels

    @Test("Through an SSH tunnel: the tunnel opens first, every connection and cancel request goes through it, and disconnecting closes it")
    func tunnel() async throws {
        let server = try await ScriptedPostgresServer.start { settings in
            settings.respond = { sql, _ in sql == "SELECT slow" ? .delay(.seconds(30), then: .command("SELECT 1")) : .text(["n"], [["1"]]) }
        }
        defer { server.stop() }
        let harness = PGTunnelHarness(targets: ["db.internal:5432": server.port])
        var profile = server.profile()
        profile.hosts = [PostgresHost(host: "db.internal")]
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        let secrets = ConnectionSecrets(sshPassword: SSHHarness.password)
        let steps = StepLog()
        _ = try await harness.connector.test(PostgresConnectionRequest(profile: profile, secrets: secrets)) { steps.append($0) }
        #expect(steps.entries.first == ConnectionTestStep(kind: .tunneling, outcome: .running, detail: "Connecting to bastion.example.com:22…"))
        #expect(steps.entries[1].detail.hasPrefix("Signed in to bastion.example.com as deploy, host key SHA256:"))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to db.internal:5432.")))

        let session = try await harness.connector.connect(PostgresConnectionRequest(profile: profile, secrets: secrets))
        let connection = try await session.openConnection(to: "postgres")
        let task = Task { try await connection.execute("SELECT slow") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(server.events.contains(.cancel(processID: connection.processID)))
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        let tunnel = try #require((session as? PGClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
        let sshServer = try #require(harness.servers.last)
        #expect(try await Live.eventually(within: .seconds(5)) { await sshServer.disconnectReceived })
    }

    @Test("A host the SSH server can't reach fails naming it")
    func tunnelUnreachable() async throws {
        let harness = PGTunnelHarness(targets: [:])
        var profile = PostgresProfile(hosts: [PostgresHost(host: "nowhere.internal")], username: "alice", transport: .ssh,
                                      ssh: SSHSettings(host: "bastion.example.com", username: "deploy"), connectTimeoutSeconds: 60)
        profile.sslMode = .disable
        // The SSH server refuses the channel at once; the long time limit only makes sure a busy Mac's slow SSH
        // handshake never runs out the clock first, which would fail with a different message.
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await harness.connector.connect(PostgresConnectionRequest(profile: profile, secrets: ConnectionSecrets(sshPassword: SSHHarness.password)))
        }
        #expect(error?.errorDescription?.hasPrefix("The SSH server bastion.example.com couldn’t connect to nowhere.internal:5432") == true)
    }
}

/// A connector whose SSH connections reach in-process SSH servers that forward each `host:port` in `targets` to a
/// scripted PostgreSQL server's port on 127.0.0.1.
final class PGTunnelHarness: Sendable {
    let connector: PostgresClientConnector
    private let started = LockedValue<[TestSSHServer]>([])

    init(targets: [String: UInt16]) {
        var behavior = SSHHarness.behavior()
        behavior.targets = { host, port in
            targets[HostAddress(host: host, port: port).displayString].map(PGBridgeTarget.init)
        }
        let finalBehavior = behavior
        var connector = PostgresClientConnector(appVersion: "9.9.9", sshHostKeys: RecordingHostKeyVerifier())
        let started = started
        connector.sshStreamOpener = { _, _, _, _ in
            let (server, stream) = TestSSHServer.start(finalBehavior)
            started.withLock { $0.append(server) }
            return stream
        }
        self.connector = connector
    }

    var servers: [TestSSHServer] { started.value }
}

/// Carries a tunnel channel's bytes to a port on 127.0.0.1 and back.
final class PGBridgeTarget: SSHTestTarget, @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private var connection: NWConnection?

    init(port: UInt16) {
        self.port = port
    }

    func received(_ bytes: [UInt8], reply: @escaping @Sendable ([UInt8]) async -> Void) async {
        let connection = lock.withLock { () -> NWConnection in
            if let connection = self.connection { return connection }
            // From a free local port of its own, so a port an SSH tunnel's connection asked for can't refuse it.
            let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any, using: LoopbackConnection.ownLocalPort(.tcp))
            connection.start(queue: DispatchQueue(label: "PGBridgeTarget"))
            self.connection = connection
            Self.pump(connection, reply)
            return connection
        }
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private static func pump(_ connection: NWConnection, _ reply: @escaping @Sendable ([UInt8]) async -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            guard let data, !data.isEmpty else {
                if !isComplete, error == nil { pump(connection, reply) }
                return
            }
            Task {
                await reply([UInt8](data))
                pump(connection, reply)
            }
        }
    }
}
