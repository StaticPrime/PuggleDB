import Foundation
import Network
import Testing
@testable import PuggleDBKit

/// Where SQL Server connections go, against scripted servers: routing (Azure’s gateway, read-only routing), Azure’s
/// transient errors tried again, database mirroring partners, and MultiSubnetFailover.
@Suite("SQL Server topology", .timeLimit(.minutes(1)))
struct SQLServerTopologyScriptedTests {
    @Test("A routing ENVCHANGE reads as MS-TDS shows it: catches the port or the name read from the wrong bytes")
    func routingToken() async throws {
        let bytes: [UInt8] = [0xE3, 0x24, 0x00, 0x14, 0x1F, 0x00, 0x00, 0xFD, 0x2A, 0x0D, 0x00, 0x6E, 0x00, 0x6F, 0x00, 0x64, 0x00, 0x65, 0x00, 0x31, 0x00,
                              0x2E, 0x00, 0x65, 0x00, 0x78, 0x00, 0x61, 0x00, 0x6D, 0x00, 0x70, 0x00, 0x6C, 0x00, 0x65, 0x00, 0x00, 0x00]
        let reader = TDSTokenReader(source: { TDSPacket(type: 4, status: .endOfMessage, sessionID: 0, payload: bytes) })
        reader.beginMessage()
        guard case .environment(.routing(let host, let port, let database))? = try await reader.nextToken() else {
            Issue.record("No routing change.")
            return
        }
        #expect(host == "node1.example" && port == 11005 && database == nil)
    }

    @Test("A server that sends the connection on is followed: the same sign-in goes to the new address, naming it in LOGIN7, and every pooled connection is routed too: catches a session left on the gateway")
    func followsRouting() async throws {
        let node = try await ScriptedTDSServer.start()
        defer { node.stop() }
        let gateway = try await ScriptedTDSServer.start { $0.routing = ("127.0.0.1", Int(node.port)) }
        defer { gateway.stop() }
        let steps = ClientStepLog()
        let connector = SQLServerConnector.scriptedSignIn()
        _ = try await connector.test(gateway.profile(database: "shop"), secrets: gateway.secrets) { steps.record($0) }
        #expect(gateway.logins.count == 1 && node.logins.count == 1)
        #expect(node.logins.first?.serverName == "127.0.0.1,\(node.port)" && node.logins.first?.database == "shop")
        #expect(steps.all.contains { $0.kind == .authenticating && $0.detail.contains("sent the connection on to 127.0.0.1:\(node.port)") })
        #expect(steps.outcome(.connecting)?.detail.contains("where 127.0.0.1:\(gateway.port) sent the connection") == true)
        let session = try await connector.connect(gateway.profile(database: "shop"), secrets: gateway.secrets)
        let connection = try await session.openConnection(database: "shop")
        await connection.close()
        await session.disconnect()
        #expect(gateway.logins.count == 3 && node.logins.count == 3)
    }

    @Test("A routed address that can’t be reached says where the connection was sent, and on Azure which ports its redirect needs: catches a bare network error after Azure’s gateway answered")
    func unreachableRoute() async throws {
        let closed = try await ScriptedTDSServer.start()
        let closedPort = closed.port
        closed.stop()
        let gateway = try await ScriptedTDSServer.start { $0.routing = ("127.0.0.1", Int(closedPort)) }
        defer { gateway.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        for kind in [DatabaseKind.azureSQL, .sqlServer] {
            do {
                _ = try await connector.connect(gateway.profile { $0.kind = kind }, secrets: gateway.secrets)
                Issue.record("An unreachable route connected.")
            } catch let error as DatabaseError {
                let text = error.errorDescription ?? ""
                #expect(text.contains("127.0.0.1:\(gateway.port) sent the connection on to 127.0.0.1:\(closedPort)") && text.contains("which PuggleDB couldn’t reach"))
                #expect(text.contains("ports 11000 to 11999") == (kind == .azureSQL))
            }
        }
    }

    @Test("Routing that never ends stops after ten hops with a sentence: catches a connection that loops forever")
    func routingLoop() async throws {
        let loop = try await ScriptedTDSServer.start { $0.routesToItself = true }
        defer { loop.stop() }
        do {
            _ = try await SQLServerConnector.scriptedSignIn().connect(loop.profile(), secrets: loop.secrets)
            Issue.record("An endless route connected.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("sent the connection on more than 10 times") == true)
        }
        #expect(loop.logins.count == 11)
    }

    @Test("On Azure, a transient error is tried again after a wait, which Test Connection reports; elsewhere, and for errors that aren’t transient, it isn’t: catches a paused serverless database failing the first connection")
    func azureTransientErrors() async throws {
        let azure = try await ScriptedTDSServer.start { $0.loginFailures = [(40613, "Database 'shop' on server 'pugs' is not currently available.")] }
        defer { azure.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        let steps = ClientStepLog()
        _ = try await connector.test(azure.profile(database: "shop") { $0.kind = .azureSQL }, secrets: azure.secrets) { steps.record($0) }
        #expect(azure.logins.count == 2)
        #expect(steps.all.contains { $0.detail.hasPrefix("Azure is resuming the database or moving it (error 40613). Trying again in ") })

        let box = try await ScriptedTDSServer.start { $0.loginFailures = [(40613, "Database 'shop' on server 'pugs' is not currently available.")] }
        defer { box.stop() }
        await #expect(throws: DatabaseError.self) { _ = try await connector.connect(box.profile(database: "shop"), secrets: box.secrets) }
        #expect(box.logins.count == 1)

        let wrongDatabase = try await ScriptedTDSServer.start { $0.loginFailures = [(4060, "Cannot open database"), (4060, "Cannot open database"), (4060, "Cannot open database")] }
        defer { wrongDatabase.stop() }
        do {
            _ = try await connector.connect(wrongDatabase.profile(database: "shopp") { $0.kind = .azureSQL }, secrets: wrongDatabase.secrets)
            Issue.record("A database that can’t be opened connected.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("can’t open “shopp”") == true)
        }
        #expect(wrongDatabase.logins.count == 2)

        let refused = try await ScriptedTDSServer.start { $0.loginFailures = [(18456, "Login failed for user 'sa'.")] }
        defer { refused.stop() }
        await #expect(throws: DatabaseError.self) { _ = try await connector.connect(refused.profile { $0.kind = .azureSQL }, secrets: refused.secrets) }
        #expect(refused.logins.count == 1)
    }

    @Test("When the server can’t be reached, its mirroring partner is tried, and the partner the server names replaces the profile’s: catches a mirrored database unreachable after a failover")
    func failoverPartner() async throws {
        let closed = try await ScriptedTDSServer.start()
        let closedPort = closed.port
        closed.stop()
        let mirror = try await ScriptedTDSServer.start()
        defer { mirror.stop() }
        let connector = SQLServerConnector.scriptedSignIn()
        let steps = ClientStepLog()
        let profile = mirror.profile(database: "shop") { profile in
            profile.port = Int(closedPort)
            profile.failoverPartner = "127.0.0.1,\(mirror.port)"
            profile.connectTimeoutSeconds = 10
        }
        _ = try await connector.test(profile, secrets: mirror.secrets) { steps.record($0) }
        #expect(mirror.logins.count == 1)
        #expect(steps.all.contains { $0.detail.contains("trying its mirroring partner 127.0.0.1:\(mirror.port)") })

        // The principal names a partner of its own, which is used once the principal goes away.
        let partner = try await ScriptedTDSServer.start()
        defer { partner.stop() }
        let principal = try await ScriptedTDSServer.start { $0.mirroringPartner = "127.0.0.1,\(partner.port)" }
        let session = try await connector.connect(principal.profile(database: "shop") { profile in
            profile.failoverPartner = "127.0.0.1,\(closedPort)"
            profile.connectTimeoutSeconds = 10
        }, secrets: principal.secrets)
        principal.stop()
        let connection = try await session.openConnection(database: "shop")
        await connection.close()
        await session.disconnect()
        #expect(partner.logins.count == 1)
    }

    @Test("A failover partner can’t be used with MultiSubnetFailover, a read-only intent or no database, and must be readable: catches settings that can’t work sent to the server")
    func failoverPartnerRules() throws {
        let connector = SQLServerConnector.scripted()
        let base = SQLServerProfile(host: "db.example.com", database: "shop", authentication: .sqlLogin(user: "sa"), failoverPartner: "mirror.example.com")
        func refusal(_ change: (inout SQLServerProfile) -> Void) -> String? {
            var profile = base
            change(&profile)
            do {
                _ = try connector.makeFactory(profile, secrets: ConnectionSecrets(password: "x"), tunnel: nil)
                return nil
            } catch {
                return (error as? DatabaseError)?.errorDescription
            }
        }
        #expect(refusal { _ in } == nil)
        #expect(refusal { $0.multiSubnetFailover = true }?.contains("can’t be used together") == true)
        #expect(refusal { $0.applicationIntent = .readOnly }?.contains("read-only application intent") == true)
        #expect(refusal { $0.database = "" }?.contains("needs the connection’s database") == true)
        #expect(refusal { $0.failoverPartner = "np:\\\\mirror\\pipe\\sql\\query" }?.contains("can’t read") == true)
    }

    @Test("MultiSubnetFailover connects to each of the host’s addresses at once and keeps the one that answers, while LOGIN7 still names the host: catches an address that never answers holding up the connection")
    func multiSubnetFailover() async throws {
        let server = try await ScriptedTDSServer.start()
        defer { server.stop() }
        // ::1 takes the connection at the same port but never answers, as a listener’s offline subnet can.
        let silent = await SilentListener.start(host: .ipv6(.loopback), port: server.port)
        defer { silent?.stop() }
        var connector = SQLServerConnector.scriptedSignIn()
        connector.services.resolve = { host in host == "pugs-listener.test" ? ["::1", "127.0.0.1"] : [host] }
        let steps = ClientStepLog()
        let started = ContinuousClock.now
        _ = try await connector.test(server.profile { profile in
            profile.host = "pugs-listener.test"
            profile.multiSubnetFailover = true
        }, secrets: server.secrets) { steps.record($0) }
        #expect(ContinuousClock.now - started < .seconds(15))
        #expect(server.logins.first?.serverName == "pugs-listener.test")
        #expect(steps.all.contains { $0.detail == "Connecting to pugs-listener.test:\(server.port) at its 2 addresses at once…" })
    }
}
