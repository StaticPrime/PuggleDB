import Foundation
import Testing
@testable import PuggleDBKit

/// Signing in with HELLO (RESP3) or AUTH (RESP2), the fallbacks between them, the errors a refused sign-in gives, and
/// what the first connection finds out about the server.
@Suite("Redis client handshake", .timeLimit(.minutes(1)))
struct RedisClientHandshakeTests {
    // MARK: Protocols

    @Test("HELLO 3 signs in and names the connection in one command, and the session speaks RESP3: catches extra round trips or RESP2 on a RESP3 server")
    func resp3() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.users = ["alice": .init(password: "wonderland")]
        }
        defer { server.stop() }
        let session = try await server.connect(password: "wonderland") { $0.username = "alice" }
        #expect(server.lines.first == "HELLO 3 AUTH alice wonderland SETNAME PuggleDB")
        #expect(!server.lines.contains { $0.hasPrefix("AUTH") || $0.hasPrefix("CLIENT SETNAME") })
        #expect(session.server.protocolVersion == .resp3)
        let connection = try await session.openConnection(database: 0, on: nil, name: "")
        #expect(connection.protocolVersion == .resp3)
        #expect(connection.clientID == Int64(server.clients.last?.id ?? 0))
        #expect(server.clients.last?.signedInUser == "alice")
        await session.disconnect()
    }

    @Test("A password alone signs in as the default user in HELLO, and with AUTH and its password alone in RESP2: catches the default user's name sent to old servers")
    func passwordOnly() async throws {
        let server = try await ScriptedRedisServer.start { $0.password = "pug" }
        defer { server.stop() }
        let resp3 = try await server.connect(password: "pug")
        #expect(server.lines.first == "HELLO 3 AUTH default pug SETNAME PuggleDB")
        await resp3.disconnect()
        let old = try await ScriptedRedisServer.start { settings in
            settings.password = "pug"
            settings.knowsHello = false
            settings.version = "5.0.14"
        }
        defer { old.stop() }
        let resp2 = try await old.connect(password: "pug")
        #expect(Array(old.lines.prefix(4)) == ["HELLO 3 AUTH default pug SETNAME PuggleDB", "AUTH pug", "CLIENT SETNAME PuggleDB", "CLIENT ID"])
        #expect(resp2.server.protocolVersion == .resp2)
        #expect(resp2.server.version == RedisVersion(5, 0, 14))
        // The server's lack of HELLO is remembered: the next connection goes straight to RESP2.
        let before = old.lines.filter { $0.hasPrefix("HELLO") }.count
        let connection = try await resp2.openConnection(database: 0, on: nil, name: "second")
        #expect(old.lines.filter { $0.hasPrefix("HELLO") }.count == before)
        #expect(connection.protocolVersion == .resp2)
        await resp2.disconnect()
    }

    @Test("RESP2 chosen in the settings never sends HELLO; RESP3 chosen fails on a server without it: catches the preference ignored")
    func forcedProtocols() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let resp2 = try await server.connect { $0.protocolPreference = .resp2 }
        #expect(!server.lines.contains { $0.hasPrefix("HELLO 3") })
        #expect(server.lines.first == "CLIENT SETNAME PuggleDB")
        #expect(resp2.server.protocolVersion == .resp2)
        await resp2.disconnect()

        let refusing = try await ScriptedRedisServer.start { $0.speaksRESP3 = false }
        defer { refusing.stop() }
        let message = "127.0.0.1:\(refusing.port) doesn’t speak RESP3, which Redis 6 and later do. Choose RESP2 or Automatic for the protocol in the connection’s settings."
        await #expect(throws: DatabaseError.configuration(message: message)) {
            _ = try await refusing.connect { $0.protocolPreference = .resp3 }
        }
        // Automatic falls back to RESP2 on NOPROTO.
        let automatic = try await refusing.connect()
        #expect(automatic.server.protocolVersion == .resp2)
        await automatic.disconnect()

        let old = try await ScriptedRedisServer.start { $0.knowsHello = false }
        defer { old.stop() }
        await #expect(throws: DatabaseError.configuration(message: message.replacingOccurrences(of: "\(refusing.port)", with: "\(old.port)"))) {
            _ = try await old.connect { $0.protocolPreference = .resp3 }
        }
    }

    // MARK: Refused sign-ins

    @Test("A refused sign-in says why with advice and never the password: catches a password shown or a vague error", arguments: [false, true])
    func refusedSignIn(resp2: Bool) async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.password = "right"
            settings.users = ["alice": .init(password: "wonderland"), "bob": .init(password: "builder", isEnabled: false)]
        }
        defer { server.stop() }
        func failure(user: String = "", password: String?) async -> DatabaseError? {
            await #expect(throws: DatabaseError.self) {
                _ = try await server.connect(password: password) { profile in
                    profile.username = user
                    if resp2 { profile.protocolPreference = .resp2 }
                }
            }
        }
        let wrong = await failure(password: "hunter2")
        #expect(wrong == .configuration(message: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."))
        let wrongUser = await failure(user: "alice", password: "hunter2")
        #expect(wrongUser == .configuration(message: "The server refused the user name or password for alice: one of them is wrong, or the user is turned off."))
        let disabled = await failure(user: "bob", password: "builder")
        #expect(disabled == .configuration(message: "The server refused the user name or password for bob: one of them is wrong, or the user is turned off."))
        let missing = await failure(password: nil)
        #expect(missing == .configuration(message: "127.0.0.1:\(server.port) needs a password to sign in. Enter it in the connection’s settings."))
        for error in [wrong, wrongUser, disabled, missing] {
            #expect(error?.errorDescription?.contains("hunter2") == false)
            #expect(error?.errorDescription?.contains("builder") == false)
        }
    }

    @Test("A user name on a server before 6.0 is refused with advice, a wrong password too: catches ACL sign-in sent to servers without users")
    func oldServerSignIn() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.knowsHello = false
            settings.password = "pug"
            settings.version = "5.0.14"
        }
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(server.port) runs a Redis older than 6.0, which has no users. Leave the user name empty and sign in with the password alone."
        )) {
            _ = try await server.connect(password: "pug") { $0.username = "alice" }
        }
        await #expect(throws: DatabaseError.configuration(
            message: "The server refused the password: it’s wrong, or the default user is turned off. If the server signs in with users, enter the user name too."
        )) {
            _ = try await server.connect(password: "nope")
        }
    }

    @Test("A password sent to a server that has none set is let in: catches a harmless extra password failing the connection")
    func unneededPassword() async throws {
        for knowsHello in [true, false] {
            let server = try await ScriptedRedisServer.start { $0.knowsHello = knowsHello }
            defer { server.stop() }
            let session = try await server.connect(password: "extra") { $0.protocolPreference = .resp2 }
            #expect(server.lines.first == "AUTH extra")
            #expect(try await session.send(RedisCommand("PING"), database: 0) == .simple("PONG"))
            await session.disconnect()
        }
    }

    // MARK: Connections

    @Test("CLIENT ID is nil before Redis 5.0 and the server's ID after: catches an error reply taken for an ID")
    func clientID() async throws {
        let old = try await ScriptedRedisServer.start { settings in
            settings.knowsHello = false
            settings.knowsClientID = false
            settings.version = "4.0.14"
        }
        defer { old.stop() }
        let session = try await old.connect()
        let connection = try await session.openConnection(database: 0, on: nil, name: "ids")
        #expect(connection.clientID == nil)
        #expect(session.server.capabilities.unlink)
        #expect(!session.server.capabilities.acl)
        await session.disconnect()
        let modern = try await ScriptedRedisServer.start { $0.knowsHello = false }
        defer { modern.stop() }
        let resp2 = try await modern.connect()
        let identified = try await resp2.openConnection(database: 0, on: nil, name: "ids")
        #expect(identified.clientID == Int64(modern.clients.last?.id ?? -1))
        await resp2.disconnect()
    }

    @Test("A database the server doesn't have, or any but 0 on a cluster node, is refused with advice: catches SELECT errors shown raw")
    func selectErrors() async throws {
        let server = try await ScriptedRedisServer.start { $0.databases = 4 }
        defer { server.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(server.port) has no database 7. Choose a database the server has (they’re numbered from 0) in the connection’s settings."
        )) {
            _ = try await server.connect { $0.database = 7 }
        }
        let session = try await server.connect { $0.database = 3 }
        #expect(server.lines.contains("SELECT 3"))
        #expect(session.server.databaseCount == 4)
        await session.disconnect()
        let node = try await ScriptedRedisServer.start { $0.mode = "cluster" }
        defer { node.stop() }
        await #expect(throws: DatabaseError.configuration(
            message: "127.0.0.1:\(node.port) is part of a cluster, which has only database 0. Choose database 0 in the connection’s settings."
        )) {
            _ = try await node.connect { $0.database = 2 }
        }
    }

    @Test("Connections take the profile's client name, or the name they're opened with, made fit for CLIENT SETNAME: catches names with spaces refused")
    func clientNames() async throws {
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let session = try await server.connect { $0.clientName = "Reports app" }
        #expect(server.lines.first == "HELLO 3 SETNAME Reports-app")
        _ = try await session.openConnection(database: 0, on: nil, name: "PuggleDB workbench 1")
        #expect(server.clients.last?.clientName == "PuggleDB-workbench-1")
        _ = try await session.openConnection(database: 0, on: nil, name: "")
        #expect(server.clients.last?.clientName == "Reports-app")
        await session.disconnect()
        #expect(RedisClientConnectionFactory.clientName("  ") == "PuggleDB")
        #expect(RedisClientConnectionFactory.clientName("Café\n") == "Caf-")
    }

    // MARK: Timeouts

    @Test("A server that never finishes the handshake fails within the connect timeout, naming it: catches a connect that hangs")
    func connectTimeout() async throws {
        let server = try await ScriptedRedisServer.start { $0.hangs = true }
        defer { server.stop() }
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: DatabaseError.connection(
            message: "127.0.0.1:\(server.port) didn’t finish signing in within 2 seconds. Check that it’s a Redis server, or raise the connect timeout in the connection’s settings."
        )) {
            _ = try await server.connect { $0.connectTimeoutSeconds = 0 }
        }
        #expect(start.duration(to: clock.now) < .seconds(10))
    }

    @Test("The connect timeout is 15 seconds unless set, at least 2; the command timeout 30 unless set, none for 0: catches defaults misread")
    func timeoutSettings() {
        #expect(RedisClientConnector.connectTimeout(RedisProfile()) == .seconds(15))
        #expect(RedisClientConnector.connectTimeout(RedisProfile(connectTimeoutSeconds: 1)) == .seconds(2))
        #expect(RedisClientConnector.connectTimeout(RedisProfile(connectTimeoutSeconds: 40)) == .seconds(40))
        #expect(RedisClientConnector.commandTimeout(RedisProfile()) == .seconds(30))
        #expect(RedisClientConnector.commandTimeout(RedisProfile(commandTimeoutSeconds: 0)) == nil)
        #expect(RedisClientConnector.commandTimeout(RedisProfile(commandTimeoutSeconds: 5)) == .seconds(5))
    }

    @Test("A port nothing listens on fails with a sentence; the next host is tried when there is one: catches the first host's failure ending the attempt")
    func unreachable() async throws {
        let refused = RedisProfile(hosts: [RedisHost(host: "127.0.0.1", port: 1)], connectTimeoutSeconds: 5)
        await #expect(throws: DatabaseError.connection(message: "Couldn’t reach 127.0.0.1:1: connection refused.")) {
            _ = try await RedisClientConnector.scripted().connect(RedisConnectionRequest(profile: refused, secrets: ConnectionSecrets()))
        }
        let server = try await ScriptedRedisServer.start()
        defer { server.stop() }
        let steps = StepLog()
        _ = try await RedisClientConnector.scripted().test(server.request { $0.hosts = [RedisHost(host: "127.0.0.1", port: 1), server.host] }) {
            steps.append($0)
        }
        #expect(steps.entries.contains(ConnectionTestStep(
            kind: .connecting, outcome: .succeeded, detail: "Connected to 127.0.0.1:\(server.port). Couldn’t reach 127.0.0.1:1: connection refused."
        )))
    }

    // MARK: Server info

    @Test("INFO and MODULE LIST give the version, modules and what they allow, as Redis 8 lists its built-in ones: catches capabilities left off")
    func serverInfo() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.version = "8.12.0"
            settings.databases = 32
            settings.modules = [("search", 81201), ("ReJSON", 81201), ("timeseries", 81201), ("bf", 81201), ("vectorset", 81201)]
        }
        defer { server.stop() }
        let session = try await server.connect()
        let info = session.server
        #expect(info.version == RedisVersion(8, 12, 0))
        #expect(info.mode == .standalone)
        #expect(info.serverName == "redis")
        #expect(info.databaseCount == 32)
        #expect(info.modules.map(\.name) == ["search", "ReJSON", "timeseries", "bf", "vectorset"])
        #expect(info.modules.first?.version == RedisVersion(8, 12, 1))
        let capabilities = info.capabilities
        #expect(capabilities.search && capabilities.json && capabilities.timeSeries && capabilities.probabilistic && capabilities.vectorSets)
        #expect(capabilities.searchVersion == RedisVersion(8, 12, 1))
        #expect(capabilities.jsonVersion == RedisVersion(8, 12, 1))
        #expect(!capabilities.graph)
        #expect(capabilities.hashFieldExpiration && capabilities.commandDocs && capabilities.shardedPubSub)
        await session.disconnect()
    }

    @Test("When MODULE LIST is refused, COMMAND INFO on each module's command finds them; CONFIG refused means 16 databases: catches ACL users seeing no modules")
    func probedModules() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.version = "7.2.4"
            settings.denied = ["MODULE", "CONFIG"]
            settings.commandFlags = ["ft._list": ["readonly"], "json.get": ["readonly"], "ts.range": ["readonly"], "graph.query": ["write"]]
        }
        defer { server.stop() }
        let session = try await server.connect()
        #expect(session.server.modules == [RedisModule(name: "search"), RedisModule(name: "ReJSON"), RedisModule(name: "timeseries"), RedisModule(name: "graph")])
        #expect(session.server.capabilities.search && session.server.capabilities.json && session.server.capabilities.timeSeries && session.server.capabilities.graph)
        #expect(!session.server.capabilities.probabilistic && !session.server.capabilities.vectorSets)
        #expect(session.server.databaseCount == 16)
        #expect(server.lines.contains("COMMAND INFO FT._LIST JSON.GET TS.RANGE BF.ADD VADD GRAPH.QUERY"))
        await session.disconnect()
    }

    @Test("Search before 2.0 doesn't count, and vector sets come with Redis 8: catches old modules enabling features they lack")
    func capabilityRules() {
        let old = RedisClientServerProbe.capabilities(version: RedisVersion(6, 2, 0), modules: [RedisModule(name: "search", version: RedisVersion(moduleVersion: 10_610))])
        #expect(!old.search)
        #expect(!old.vectorSets)
        let unknown = RedisClientServerProbe.capabilities(version: RedisVersion(7, 0, 0), modules: [RedisModule(name: "search")])
        #expect(unknown.search)
        #expect(RedisClientServerProbe.capabilities(version: RedisVersion(8, 0, 0), modules: []).vectorSets)
    }

    @Test("When INFO is refused, HELLO says the version and mode; a server naming itself otherwise keeps its name: catches version 0 on restricted users")
    func infoRefused() async throws {
        let server = try await ScriptedRedisServer.start { settings in
            settings.denied = ["INFO"]
            settings.version = "7.2.4"
            settings.serverName = "valkey"
        }
        defer { server.stop() }
        let session = try await server.connect { $0.protocolPreference = .resp2 }
        #expect(session.server.version == RedisVersion(7, 2, 4))
        #expect(session.server.serverName == "valkey")
        #expect(server.lines.contains("HELLO"))
        #expect(RedisClientServerProbe.versionSentence(session.server) == "valkey, compatible with Redis 7.2.4.")
        await session.disconnect()
    }
}
