import Foundation
import Testing
@testable import PuggleDBKit

/// Stopping what runs on the server: closing a console, a window or the app stops its statement with `KILL QUERY` first
/// (MySQL doesn’t notice a closed connection until it writes to it, so an UPDATE would run on and commit), and a
/// `KILL QUERY` on its way never stops the connection’s next statement.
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
        await connection.close()
        #expect(Self.kills(server) == [connection.connectionID])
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
        await connection.close()
        #expect(Self.kills(server) == [connection.connectionID])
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
        await session.disconnect()
        #expect(Self.kills(server).count == 2)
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

    @Test("When side connections keep reaching another server, the stop is given up after a few, and nothing there is stopped: catches a kill sent to whichever server answers")
    func givesUpOnOtherServers() async throws {
        try await Self.spread([0, 1, 0]) { first, second, relay in
            var profile = first.profile()
            profile.port = Int(relay.port)
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: first.secrets)
            let connection = try await session.openConnection(database: nil) as! MySQLClientConnection
            let run = Task { try await connection.execute("slow") }
            await Self.running(1, on: second)
            await connection.cancel()
            _ = try? await run.value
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
}
