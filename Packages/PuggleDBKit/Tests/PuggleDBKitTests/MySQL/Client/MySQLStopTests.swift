import Foundation
import Testing
@testable import PuggleDBKit

/// Stopping what runs on the server: closing a console, a window or the app stops its statement with `KILL QUERY` first
/// (MySQL doesn’t notice a closed connection until it writes to it, so an UPDATE would run on and commit), a `KILL QUERY`
/// on its way never stops the connection’s next statement, and one goes out only where its number surely names the
/// statement’s connection; elsewhere the connection is closed instead, saying why.
@Suite("MySQL stopping statements", .timeLimit(.minutes(1)))
struct MySQLStopTests {
    /// A server where statements starting with "slow" take `slow`, unless they’re stopped.
    private static func server(slow: Duration = .seconds(30), _ configure: @escaping (inout ScriptedMySQLServer.Settings) -> Void = { _ in }) async throws
        -> ScriptedMySQLServer {
        try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql.hasPrefix("slow") ? .delay(slow, then: .ok(affectedRows: 7)) : .text(["v"], [["fine"]])
            }
            configure(&settings)
        }
    }

    private static func kills(_ server: ScriptedMySQLServer) -> [UInt32] {
        server.events.compactMap { if case .kill(let id) = $0 { id } else { nil } }
    }

    /// Whether `closing` (a connection's close, or a session's disconnect) stopped statements with KILL QUERY as closing
    /// does: the KILL QUERYs `stopped` looks for went out before it returned, or, when a side connection's sign-in takes
    /// longer than `closeGrace` on a busy Mac, closing waited all of `closeGrace` first and they went out meanwhile.
    private static func closes(_ server: ScriptedMySQLServer, stopping stopped: @escaping @Sendable ([UInt32]) -> Bool,
                               by closing: () async -> Void) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        await closing()
        if stopped(Self.kills(server)) { return true }
        guard clock.now - start >= MySQLClientConnection.closeGrace else { return false }
        return await MySQLClientTestSupport.eventually { stopped(Self.kills(server)) }
    }

    /// Waits until the server has `count` statements starting with "slow" running.
    private static func running(_ count: Int, on server: ScriptedMySQLServer) async {
        _ = await MySQLClientTestSupport.eventually { server.events.filter { if case .query(let sql) = $0 { sql.hasPrefix("slow") } else { false } }.count >= count }
    }

    @Test("Closing a connection while its statement runs stops the statement with KILL QUERY, with or without a cancel before it: catches a statement that runs on and commits after its console closed",
          arguments: [false, true])
    func closingStopsTheStatement(cancelsFirst: Bool) async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        if cancelsFirst { await connection.cancel() }
        let id = connection.connectionID
        #expect(await Self.closes(server, stopping: { $0 == [id] }) { await connection.close() }, "\(Self.kills(server))")
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        await session.disconnect()
    }

    @Test("Closing over TLS stops the statement too: catches a side connection that never gets through")
    func closingStopsTheStatementOverTLS() async throws {
        let server = try await Self.server { $0.offersTLS = true }
        defer { server.stop() }
        let session = try await server.session { $0.tlsMode = .required }
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        let id = connection.connectionID
        #expect(await Self.closes(server, stopping: { $0 == [id] }) { await connection.close() }, "\(Self.kills(server))")
        _ = try? await run.value
        await session.disconnect()
    }

    @Test("Disconnecting stops every statement that runs, a console’s and a pooled one, before it returns: catches a window closed with its statements running on")
    func disconnectingStopsStatements() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let dedicated = Task { try await connection.execute("slow dedicated") }
        let pooled = Task { try await session.execute("slow pooled", in: "") }
        await Self.running(2, on: server)
        #expect(await Self.closes(server, stopping: { $0.count == 2 }) { await session.disconnect() }, "\(Self.kills(server))")
        for run in [dedicated, pooled] { await #expect(throws: CancellationError.self) { _ = try await run.value } }
    }

    @Test("A stream dropped part way on a pooled connection, which the pool then closes, stops its statement: catches a page load given up that runs on")
    func droppedPooledStream() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql == "slow results" ? .results([.text(["v"], [["first"]]), .delay(.seconds(30), then: .ok())]) : .text(["v"], [["fine"]])
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        try await session.withConnection(to: "") { connection in
            for try await event in connection.run("slow results") {
                if case .rows = event { break }
            }
        }
        #expect(await MySQLClientTestSupport.eventually { Self.kills(server).count == 1 })
        #expect(try await session.query("SELECT 1", in: "").rows == [["fine"]])
        await session.disconnect()
    }

    @Test("cancel() returns once the server has been asked: catches a cancel that’s forgotten when its caller closes the connection or the tunnel right after")
    func cancelWaitsForTheKill() async throws {
        let server = try await Self.server { $0.killDelay = .milliseconds(500) }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        await connection.cancel()
        #expect(Self.kills(server) == [connection.connectionID])
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(try await connection.query("SELECT 1").rows == [["fine"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("A KILL QUERY still on its way when its statement ends by itself doesn’t stop the connection’s next statement: catches another borrower’s statement interrupted")
    func lateKill() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.killDelay = .milliseconds(800)
            settings.respond = { request in
                switch request.sql {
                case "slow first": .delay(.milliseconds(400), then: .ok(affectedRows: 1))
                case "slow second": .delay(.milliseconds(1_200), then: .ok(affectedRows: 2))
                default: .text(["v"], [["fine"]])
                }
            }
        }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "test")
        connector.poolSize = 1
        let session = try await server.session(connector: connector)
        for round in 1...2 {
            let first = Task { try await session.execute("slow first", in: "") }
            await Self.running(round * 2 - 1, on: server)
            first.cancel()
            _ = try? await first.value
            let second = try await session.execute("slow second", in: "")
            #expect(second.last?.rowsAffected == 2, "round \(round)")
        }
        #expect(server.acceptedConnections <= 4, "the same pooled connection, and a side connection for each stop")
        await session.disconnect()
    }

    @Test("A stop whose side connection isn’t up yet when the statement ends by itself is given up: the next statement starts at once, and no KILL QUERY goes out: catches a connection held up by a stop nobody needs any more")
    func withdrawnKill() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.greetingDelay = .seconds(3)
            settings.greetingDelayStartsAfter = 2
            settings.respond = { request in
                request.sql == "slow first" ? .delay(.milliseconds(400), then: .ok(affectedRows: 1)) : .text(["v"], [["fine"]])
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let first = Task { try await connection.execute("slow first") }
        await Self.running(1, on: server)
        let started = ContinuousClock.now
        first.cancel()
        _ = try? await first.value
        #expect(try await connection.query("SELECT 1").rows == [["fine"]])
        #expect(started.duration(to: .now) < .seconds(2))
        try await Task.sleep(for: .seconds(4))
        #expect(Self.kills(server).isEmpty, "the side connection came up after the statement had ended")
        await connection.close()
        await session.disconnect()
    }

    @Test("Quitting stops every statement that runs, before the app ends and without the main thread, and waits for nothing when none runs: catches a statement that runs on and commits after the app quit, or a quit that always waits")
    func quitting() async throws {
        let server = try await Self.server { $0.killDelay = .milliseconds(300) }
        defer { server.stop() }
        let busy = try await server.session() as! MySQLClientSession
        let idle = try await server.session() as! MySQLClientSession
        let connection = try await busy.openConnection(database: nil)
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        func quit(_ sessions: [MySQLClientSession]) async -> Duration {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let started = ContinuousClock.now
                    MySQLConnector.stopRunningStatements(of: sessions, within: .seconds(20))
                    continuation.resume(returning: started.duration(to: .now))
                }
            }
        }
        _ = await quit([idle, busy])
        #expect(Self.kills(server).count == 1)
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(try await idle.query("SELECT 1", in: "").rows == [["fine"]], "a session that ran nothing is left alone")
        _ = await quit([idle])
        #expect(try await idle.query("SELECT 1", in: "").rows == [["fine"]])
        #expect(MySQLLiveSessions.all.contains { $0 === idle })
        await idle.disconnect()
    }

    // MARK: Endpoints that spread connections

    /// Two servers behind a relay that takes connections to one, then the other, as `routes` says (0 for the first).
    private static func spread(_ routes: [Int], aurora: Bool = false, _ body: (ScriptedMySQLServer, ScriptedMySQLServer, MySQLSpreadingRelay) async throws -> Void)
        async throws {
        func start(_ instance: String) async throws -> ScriptedMySQLServer {
            try await server(slow: .seconds(4)) { settings in
                guard aurora else { return }
                settings.auroraVersion = "3.10.2"
                settings.auroraServerID = instance
                settings.serverUUID = "the-cluster-volume"
            }
        }
        let first = try await start("puggledb-test-instance-1"), second = try await start("puggledb-test-instance-2")
        defer {
            first.stop()
            second.stop()
        }
        let relay = try await MySQLSpreadingRelay.start(routes: routes.map { $0 == 0 ? first.port : second.port })
        defer { relay.stop() }
        try await body(first, second, relay)
    }

    @Test("Behind an endpoint that spreads connections over several servers, KILL QUERY goes out only on the statement’s own server, trying again when a side connection reaches another, told apart by its UUID and on Aurora by its instance: catches another connection’s statement stopped because it has the same number on another server",
          arguments: [false, true])
    func stopsOnTheRightServer(aurora: Bool) async throws {
        // The session’s first connection goes to the first server, the statement’s to the second, the first side
        // connection to the first again, and the next to the second.
        try await Self.spread([0, 1, 0, 1], aurora: aurora) { first, second, relay in
            var profile = first.profile()
            profile.port = Int(relay.port)
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: first.secrets)
            let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
            let run = Task { try await connection.execute("slow") }
            await Self.running(1, on: second)
            await connection.cancel()
            await #expect(throws: CancellationError.self) { _ = try await run.value }
            #expect(Self.kills(first).isEmpty)
            #expect(Self.kills(second) == [connection.connectionID])
            await session.disconnect()
        }
    }

    @Test("When side connections keep reaching another server, the stop is given up after a few, nothing there is stopped, and the statement’s connection is closed instead, saying so: catches a kill sent to whichever server answers")
    func givesUpOnOtherServers() async throws {
        try await Self.spread([0, 1, 0]) { first, second, relay in
            var profile = first.profile()
            profile.port = Int(relay.port)
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: first.secrets)
            let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
            let run = Task { try await connection.execute("slow") }
            await Self.running(1, on: second)
            await connection.cancel()
            await #expect(throws: DatabaseError.connection(message: MySQLStopRefusal.otherServers.sentence(place: connection.place))) {
                _ = try await run.value
            }
            #expect(Self.kills(first).isEmpty && Self.kills(second).isEmpty)
            #expect((3...6).contains(relay.count), "\(relay.count) connections")
            await session.disconnect()
        }
    }

    @Test("The side connection goes to the address the statement’s connection reached, whatever the name leads to by then: catches a cluster’s endpoint that moved to another instance meanwhile")
    func sideConnectionsKeepTheAddress() async throws {
        let first = try await Self.server(), second = try await Self.server()
        defer {
            first.stop()
            second.stop()
        }
        try await AWSTestHooks.withOverrides(hosts: ["db.spread.test": ("127.0.0.1", Int(first.port))]) {
            var profile = first.profile(host: "db.spread.test")
            profile.port = nil
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: first.secrets)
            let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
            let run = Task { try await connection.execute("slow") }
            await Self.running(1, on: first)
            NetworkHostOverrides.set(["db.spread.test": ("127.0.0.1", Int(second.port))])
            await connection.cancel()
            await #expect(throws: CancellationError.self) { _ = try await run.value }
            #expect(Self.kills(first) == [connection.connectionID])
            #expect(second.acceptedConnections == 0)
            await session.disconnect()
        }
    }

    // MARK: Only where the number is sure

    /// The statements a connection sent, in order.
    private static func sent(by id: UInt32, on server: ScriptedMySQLServer) -> [String] {
        server.requests.filter { $0.connectionID == id }.map(\.sql)
    }

    @Test("Straight to the server, KILL QUERY goes out on the side connection in one transaction with the check that it reached the statement’s server, and that the server knows both connections by the numbers their greetings gave, on Aurora too: catches a check and a KILL QUERY that a proxy could send to two servers",
          arguments: [false, true])
    func stopsInOneTransaction(aurora: Bool) async throws {
        let server = try await Self.server { if aurora { $0.auroraVersion = "3.10.2" } }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        #expect(connection.keepsNumbers.value && connection.server.value?.isEmpty == false)
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        let kill = "KILL QUERY \(connection.connectionID)"
        let side = try #require(server.requests.first { $0.sql == kill }?.connectionID)
        #expect(Self.sent(by: side, on: server) == ["START TRANSACTION", MySQLConnectionFactory.identityQuery(aurora: aurora), kill, "COMMIT"],
                "\(Self.sent(by: side, on: server))")
        #expect(try await connection.query("SELECT 1").rows == [["fine"]], "the connection goes on")
        await connection.close()
        await session.disconnect()
    }

    @Test("Behind something that numbers connections its own way, such as a proxy, which CONNECTION_ID() differing from the number the greeting gave shows, a stop sends no KILL QUERY, which it may take for another client’s connection, and opens no side connection: the statement’s connection is closed at once instead, saying so and how to stop the statement, after a time limit too: catches another client’s statement stopped through the proxy")
    func renumberedConnectionsCloseInstead() async throws {
        let server = try await Self.server { $0.connectionNumber = { $0 + 1_000 } }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        #expect(!connection.keepsNumbers.value && connection.server.value?.isEmpty == false)
        let sentence = MySQLStopRefusal.renumbered.sentence(place: connection.place)
        let accepted = server.acceptedConnections
        let started = ContinuousClock.now
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        await connection.cancel()
        await #expect(throws: DatabaseError.connection(message: sentence)) { _ = try await run.value }
        #expect(started.duration(to: .now) < .seconds(10), "closed at once, not once the server had time to stop it")
        #expect(Self.kills(server).isEmpty && server.acceptedConnections == accepted, "no side connection, and no KILL QUERY")
        await #expect(throws: DatabaseError.self) { _ = try await connection.query("SELECT 1") }
        let timed = try await session.openConnection(database: nil)
        await #expect(throws: DatabaseError.connection(message: "The statement ran longer than 1 second. " + sentence)) {
            _ = try await timed.execute("slow update", parameters: [], options: RelationalExecuteOptions(timeout: .seconds(1)))
        }
        #expect(Self.kills(server).isEmpty)
        await timed.close()
        await session.disconnect()
    }

    @Test("A side connection that the server knows by another number than its greeting gave, while the statement’s connection keeps its own, sends no KILL QUERY either, and the statement’s connection is closed instead: catches a number trusted on the statement’s connection’s word alone")
    func renumberedSideConnection() async throws {
        let renumbersFrom = LockedValue(UInt32.max)
        let server = try await Self.server { settings in
            settings.connectionNumber = { id in id >= renumbersFrom.value ? id + 1_000 : id }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        renumbersFrom.set(connection.connectionID + 1)
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        await connection.cancel()
        await #expect(throws: DatabaseError.connection(message: MySQLStopRefusal.renumbered.sentence(place: connection.place))) { _ = try await run.value }
        let side = server.requests.filter { $0.connectionID > connection.connectionID }.map(\.sql)
        #expect(side == ["START TRANSACTION", MySQLConnectionFactory.identityQuery(aurora: false)], "\(side)")
        #expect(Self.kills(server).isEmpty)
        await session.disconnect()
    }

    @Test("Where the server refuses the transaction that keeps the check of which server was reached and KILL QUERY on one server, no KILL QUERY goes out, and the statement’s connection is closed instead, saying so: catches a KILL QUERY that a proxy could send apart from the check")
    func stopWithoutTheTransaction() async throws {
        let server = try await Self.server { $0.transactionRefusal = ScriptedMySQLError(code: 1105, message: "Transactions aren’t taken here") }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        let run = Task { try await connection.execute("slow update") }
        await Self.running(1, on: server)
        await connection.cancel()
        await #expect(throws: DatabaseError.connection(message: MySQLStopRefusal.transactionRefused.sentence(place: connection.place))) {
            _ = try await run.value
        }
        let side = server.requests.filter { $0.connectionID > connection.connectionID }.map(\.sql)
        #expect(side == ["START TRANSACTION"], "\(side)")
        #expect(Self.kills(server).isEmpty)
        await session.disconnect()
    }

    @Test("A connection says which server it reached, and the number that server knows it by, right after its sign-in, so a profile’s init statement that runs past the connect timeout straight to the server is stopped with KILL QUERY, as any statement is: catches a connect that closes the connection on an init statement it could stop, or a KILL QUERY sent before the connection said which server it reached")
    func initStatementsStopWithKill() async throws {
        let server = try await Self.server()
        defer { server.stop() }
        let limit = MySQLClientTestSupport.connectTimeoutPastSignInSeconds
        await #expect {
            _ = try await server.session {
                $0.initStatements = "slow init"
                $0.connectTimeoutSeconds = limit
            }
        } throws: { error in
            (error as? MySQLServerError)?.message == "The statement ran longer than \(limit) seconds, so PuggleDB stopped it."
        }
        let first = try #require(server.requests.first { $0.sql == "slow init" }?.connectionID)
        #expect(Array(Self.sent(by: first, on: server).prefix(2)) == [MySQLConnectionFactory.auroraCheck, MySQLConnectionFactory.identityQuery(aurora: false)],
                "\(Self.sent(by: first, on: server))")
        let kill = "KILL QUERY \(first)"
        #expect(Self.kills(server) == [first])
        let side = try #require(server.requests.first { $0.sql == kill }?.connectionID)
        #expect(Self.sent(by: side, on: server) == ["START TRANSACTION", MySQLConnectionFactory.identityQuery(aurora: false), kill, "COMMIT"],
                "\(Self.sent(by: side, on: server))")
    }

    @Test("A timeout or cancel while a connection says which server it reached, before anything of the session’s has run, ends the connect as one during the sign-in does, with the connect timeout’s sentence, and sends no KILL QUERY: catches a connect that times out saying a statement ran too long, or tries to stop its own question")
    func identityTimeoutIsAConnectTimeout() async throws {
        let server = try await Self.server { $0.identityAnswer = { .delay(.seconds(30), then: $0) } }
        defer { server.stop() }
        let place = HostAddress(host: "127.0.0.1", port: Int(server.port)).displayString
        await #expect(throws: DatabaseError.connection(message: "\(place) didn’t answer the sign-in within 2 seconds.")) {
            _ = try await server.session {
                $0.initStatements = "slow init"
                $0.connectTimeoutSeconds = 2
            }
        }
        let connecting = Task { try await server.session() }
        _ = await MySQLClientTestSupport.eventually { server.queries.filter { $0 == MySQLConnectionFactory.identityQuery(aurora: false) }.count == 2 }
        connecting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await connecting.value }
        #expect(Self.kills(server).isEmpty && server.acceptedConnections == 2, "no side connection, and no KILL QUERY")
        #expect(!server.queries.contains { $0.hasPrefix("SET ") || $0 == "slow init" }, "nothing of the session’s ran")
    }

    @Test("A time limit that passes on a connection whose server won’t say which server it is, and the number it knows the connection by, as on the profile’s init statements, sends no KILL QUERY, and the connection is closed instead, saying so: catches a KILL QUERY whose number may be another client’s connection")
    func unknownConnectionsCloseInstead() async throws {
        let server = try await Self.server { $0.identityAnswer = { _ in .error(1105, "This statement isn’t passed on") } }
        defer { server.stop() }
        let place = HostAddress(host: "127.0.0.1", port: Int(server.port)).displayString
        let limit = MySQLClientTestSupport.connectTimeoutPastSignInSeconds
        await #expect(throws: DatabaseError.connection(message: "The statement ran longer than \(limit) seconds. " + MySQLStopRefusal.unknown.sentence(place: place))) {
            _ = try await server.session {
                $0.initStatements = "slow init"
                $0.connectTimeoutSeconds = limit
            }
        }
        #expect(Self.kills(server).isEmpty && server.acceptedConnections == 1, "no side connection, and no KILL QUERY")
    }

    @Test("A connection whose server won’t say whether it’s Aurora right after the sign-in, for any reason but an expired password, is one PuggleDB can’t be sure of, even on Aurora, whose instances share one UUID: a stop there, as on the profile’s init statements, sends no KILL QUERY and closes the connection instead, saying so; the session’s later connections say which server they reached in the form the server’s facts give, and are stopped with KILL QUERY: catches a KILL QUERY trusted to the cluster’s UUID alone")
    func auroraCheckRefused() async throws {
        let server = try await Self.server { settings in
            settings.auroraVersion = "3.10.2"
            settings.auroraCheckAnswer = { _ in .error(1105, "This statement isn’t passed on") }
        }
        defer { server.stop() }
        let place = HostAddress(host: "127.0.0.1", port: Int(server.port)).displayString
        let limit = MySQLClientTestSupport.connectTimeoutPastSignInSeconds
        await #expect(throws: DatabaseError.connection(message: "The statement ran longer than \(limit) seconds. " + MySQLStopRefusal.unknown.sentence(place: place))) {
            _ = try await server.session {
                $0.initStatements = "slow init"
                $0.connectTimeoutSeconds = limit
            }
        }
        #expect(Self.kills(server).isEmpty && server.acceptedConnections == 1, "no side connection, and no KILL QUERY")
        #expect(server.queries.prefix(1) == [MySQLConnectionFactory.auroraCheck], "\(server.queries)")
        #expect(!server.queries.contains { $0.hasPrefix("SELECT @@server_uuid") }, "the UUID alone isn’t asked for")

        let session = try await server.session()
        let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
        #expect(connection.server.value == "\(server.settings.serverUUID) \(server.settings.auroraServerID)" && connection.keepsConnectionID,
                "\(connection.server.value ?? "no server")")
        let run = Task { try await connection.execute("slow") }
        await Self.running(2, on: server) // the first was the init statement
        await connection.cancel()
        await #expect(throws: CancellationError.self) { _ = try await run.value }
        #expect(Self.kills(server) == [connection.connectionID])
        await session.disconnect()
    }
}
