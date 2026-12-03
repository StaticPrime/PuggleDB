import Foundation
import Testing
@testable import PuggleDBKit

/// Connecting’s own steps: Test Connection’s Looking-up step and the `resolving` progress (`MySQLHostLookup`), and how
/// a stopped statement is stopped when `KILL QUERY` is refused.
@Suite("MySQL connecting and stopping", .timeLimit(.minutes(1)))
struct MySQLNetworkConnectTests {
    /// A connector whose host lookups answer `lookup` instead of asking DNS.
    private func connector(_ lookup: @escaping @Sendable (String) throws -> [String]) -> MySQLConnector {
        var connector = MySQLConnector(appVersion: "test")
        connector.hostLookup = { host, _ in try lookup(host) }
        return connector
    }

    @Test("A host name is looked up before connecting: Test Connection’s Looking-up step runs and says what it found, and the connect reports resolving before connecting: catches a step the editor shows that never comes")
    func looksUpNames() async throws {
        // The test host map belongs to the whole process; without it held clear, a name isn’t looked up.
        try await AWSTestHooks.exclusive { try await checkLooksUpNames() }
    }

    private func checkLooksUpNames() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let asked = LockedValue<[String]>([])
        let connector = connector { host in
            asked.withLock { $0.append(host) }
            return ["127.0.0.1"]
        }
        let steps = MySQLStepRecorder()
        _ = try await connector.test(server.profile(host: "localhost"), secrets: server.secrets, progress: steps.progress)
        #expect(steps.outcomes.map(\.0) == [.tunneling, .awsCredentials, .awsSecret, .iamToken, .resolving, .connecting, .authenticating, .discovering,
                                             .serverVersion, .listingDatabases])
        #expect(steps.all.filter { $0.kind == .resolving }.map(\.detail) == ["Looking up localhost…", "Found localhost at 127.0.0.1."])
        #expect(asked.value == ["localhost"])
        let progress = MySQLProgressRecorder()
        let session = try await connector.connect(server.profile(host: "localhost"), secrets: server.secrets, progress: progress.progress)
        await session.disconnect()
        let resolving = progress.all.firstIndex(of: .resolving(host: "localhost"))
        let connecting = progress.all.firstIndex { if case .connecting = $0 { true } else { false } }
        #expect(resolving != nil && connecting != nil && resolving! < connecting!, "\(progress.all)")
    }

    @Test("A name with no address fails the Looking-up step with its sentence, before anything is sent; an IP address and a name the proxy looks up skip the step, saying why: catches a lookup that hides the reason or runs where it can’t")
    func lookupFailuresAndSkips() async throws {
        try await AWSTestHooks.exclusive { try await checkLookupFailuresAndSkips() }
    }

    private func checkLookupFailuresAndSkips() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let failing = connector { host in throw DatabaseError.connection(message: "Couldn’t find \(host): DNS has no address for it.") }
        let steps = MySQLStepRecorder()
        await #expect(throws: DatabaseError.connection(message: "Couldn’t find db.example.test: DNS has no address for it.")) {
            _ = try await failing.test(server.profile(host: "db.example.test"), secrets: server.secrets, progress: steps.progress)
        }
        #expect(steps.last(.resolving)?.outcome == .failed)
        #expect(steps.last(.connecting) == nil)
        #expect(server.acceptedConnections == 0)

        let proxy = try await ScriptedSOCKSProxy.start(targetPort: server.port)
        defer { proxy.stop() }
        let unused = connector { host in throw DatabaseError.connection(message: "\(host) shouldn’t be looked up here.") }
        let proxied = MySQLStepRecorder()
        _ = try await unused.test(server.profile(host: "db.socks.test") { profile in
            profile.proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port))
        }, secrets: server.secrets, progress: proxied.progress)
        #expect(proxied.last(.resolving) == ConnectionTestStep(kind: .resolving, outcome: .skipped, detail: "Not needed: the proxy looks up db.socks.test."))
    }

    @Test("A server that closes the connection before its greeting, at once or part way through it, fails the connect at once with a sentence, not one about a wake-up it isn’t in: catches a load balancer with nothing behind it waited out for half a minute or more",
          arguments: [[], [0x4A, 0x00, 0x00]] as [[UInt8]])
    func closesBeforeTheGreeting(bytes: [UInt8]) async throws {
        let server = try await MySQLRawServer.start(.closes(after: bytes))
        defer { server.stop() }
        let place = "127.0.0.1:\(server.port)"
        for kind in [DatabaseKind.mySQL, .auroraMySQL] {
            var profile = MySQLProfile(kind: kind, host: "127.0.0.1", port: Int(server.port), authentication: .password(user: "admin"), tlsMode: .preferred)
            profile.connectTimeoutSeconds = 20
            let started = ContinuousClock.now
            let connect = Task { [profile] in try await MySQLConnector(appVersion: "test").connect(profile, secrets: ConnectionSecrets(password: "x")) }
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(15))
                if !Task.isCancelled { connect.cancel() }
            }
            defer { watchdog.cancel() }
            let outcome = await connect.result
            let expected = "\(place) closed the connection before greeting PuggleDB. " + (kind == .mySQL
                ? "Check that a MySQL server is running there: a forwarded port or a load balancer may have nothing behind it."
                : "The instance may be restarting, failing over or just waking up: try again shortly.")
            #expect(throws: DatabaseError.connection(message: expected)) { _ = try outcome.get() }
            #expect(started.duration(to: .now) < .seconds(10))
        }
    }

    @Test("An IPv6 address in brackets is taken as the address it is: catches a host looked up as a name with brackets in it")
    func bracketedAddress() async throws {
        let server = try await MySQLRawServer.start(.silent)
        server.stop()
        var profile = MySQLProfile(host: "[::1]", port: Int(server.port), authentication: .password(user: "admin"))
        profile.connectTimeoutSeconds = 5
        let steps = MySQLStepRecorder()
        await #expect {
            _ = try await MySQLConnector(appVersion: "test").test(profile, secrets: ConnectionSecrets(password: "x"), progress: steps.progress)
        } throws: { error in
            (error as? DatabaseError) == .connection(message: "Couldn’t reach [::1]:\(server.port): connection refused.")
        }
        #expect(steps.last(.resolving)?.detail == "Not needed: ::1 is an IP address.")
    }

    @Test("The system’s resolver finds localhost on this Mac without asking the network: catches a lookup that never answers")
    func realLookup() async throws {
        let addresses = try await MySQLHostLookup.addresses(of: "localhost", within: .seconds(10))
        #expect(addresses.contains("127.0.0.1") || addresses.contains("::1"), "\(addresses)")
        #expect(MySQLHostLookup.summary(of: "db", ["10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4"]) == "Found db at 10.0.0.1, 10.0.0.2 and 2 more.")
    }

    @Test("When KILL QUERY is refused, Aurora’s own procedure stops the statement on Aurora, and plain MySQL, which lacks it, is never sent it: catches mysql.rds_kill_query called on any server")
    func stopFallsBackOnlyOnAurora() async throws {
        for aurora in [false, true] {
            let server = try await ScriptedMySQLServer.start { settings in
                settings.killRefusal = ScriptedMySQLError(code: 1095, message: "You are not owner of thread 100")
                if aurora { settings.auroraVersion = "3.08.0" }
                settings.respond = { request in
                    request.sql == "SELECT SLEEP(3)" ? .delay(.seconds(3), then: .text(["SLEEP(3)"], [["0"]])) : .ok()
                }
            }
            defer { server.stop() }
            let session = try await server.session()
            let running = Task { try await session.query("SELECT SLEEP(3)", in: "") }
            try await Task.sleep(for: .milliseconds(300))
            running.cancel()
            _ = try? await running.value
            let calls = server.events.filter { if case .query(let sql) = $0 { sql.hasPrefix("CALL mysql.rds_kill_query(") } else { false } }
            #expect(calls.count == (aurora ? 1 : 0), aurora ? "Aurora" : "MySQL")
            #expect(server.events.contains { if case .kill = $0 { true } else { false } } == aurora, aurora ? "Aurora" : "MySQL")
            await session.disconnect()
        }
    }
}
