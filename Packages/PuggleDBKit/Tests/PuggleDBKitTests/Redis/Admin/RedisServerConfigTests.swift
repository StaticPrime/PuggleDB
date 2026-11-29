import Foundation
import Testing
@testable import PuggleDBKit

/// Server settings: CONFIG GET on every node, CONFIG SET and CONFIG REWRITE on one, and the reasons servers refuse.
@Suite("Redis server configuration", .timeLimit(.minutes(1)))
struct RedisServerConfigTests {
    @Test("CONFIG GET * reads as settings in name order, from RESP3’s map and RESP2’s flat array")
    func entries() {
        let modern = RedisServerConfig.entries(from: RedisToolsFixtures.redis8ConfigAllRESP3)
        #expect(modern.count > 150)
        #expect(modern.map(\.name) == modern.map(\.name).sorted())
        #expect(modern.first { $0.name == "maxmemory-policy" }?.value == "noeviction")
        #expect(modern.first { $0.name == "io-threads" }?.value == "2")
        let old = RedisServerConfig.entries(from: RedisToolsFixtures.redis62ConfigAll)
        #expect(old.count > 100)
        #expect(old.map(\.name) == old.map(\.name).sorted())
        #expect(old.first { $0.name == "slowlog-max-len" }?.value == "128")
        #expect(RedisServerConfig.entries(from: RedisToolsFixtures.redis8MaxMemoryConfig) == RedisServerConfig.entries(from: RedisToolsFixtures.redis8MaxMemoryConfigRESP3))
    }

    @Test("Password settings are marked so a window can hide them")
    func sensitive() {
        #expect(RedisServerConfigEntry(name: "requirepass", value: "secret").isSensitive)
        #expect(RedisServerConfigEntry(name: "masterauth", value: "secret").isSensitive)
        #expect(!RedisServerConfigEntry(name: "maxmemory", value: "0").isSensitive)
    }

    @Test("Every node’s settings are read, a refusing node says why, and when every node refuses the reason is thrown")
    func readEveryNode() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, node in
            node == RedisToolsTesting.replica5 ? RedisToolsFixtures.redis8NoPermConfig : RedisToolsFixtures.redis8MaxMemoryConfig
        }
        let snapshots = try await RedisServerConfig.read(pattern: "maxmemory*", session: session)
        #expect(snapshots.map(\.node) == RedisToolsTesting.clusterNodes)
        #expect(snapshots[0]["maxmemory-policy"] == "noeviction")
        #expect(snapshots[4].entries.isEmpty)
        #expect(snapshots[4].problem?.contains("isn’t allowed") == true)
        #expect(Set(session.sentLines) == ["CONFIG GET maxmemory*"])

        let refused = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8NoPermConfig }
        await #expect(throws: RedisServerConfigError.notPermitted(command: "CONFIG GET",
                                                                  message: RedisToolsFixtures.redis8NoPermConfig.error!.message)) {
            _ = try await RedisServerConfig.read(session: refused)
        }
        let one = try await RedisServerConfig.read(pattern: "maxmemory*", on: RedisToolsTesting.primary2, session: session)
        #expect(one.count == 5)
    }

    @Test("Changing a setting goes to the node chosen, or the first primary, and a read-only connection refuses before sending anything")
    func set() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, _ in .ok }
        try await RedisServerConfig.set("maxmemory-policy", to: "allkeys-lru", on: RedisToolsTesting.primary2, session: session)
        try await RedisServerConfig.set("maxmemory", to: "100mb", session: session)
        #expect(session.sent.map(\.command.description) == ["CONFIG SET maxmemory-policy allkeys-lru", "CONFIG SET maxmemory 100mb"])
        #expect(session.sent.map(\.node) == [RedisToolsTesting.primary2, RedisToolsTesting.primary1])

        let readOnly = RedisToolsTesting.standalone(profile: RedisToolsTesting.readOnlyProfile) { _, _, _ in .ok }
        await #expect(throws: DatabaseError.readOnly) { try await RedisServerConfig.set("maxmemory", to: "1", session: readOnly) }
        await #expect(throws: DatabaseError.readOnly) { try await RedisServerConfig.rewrite(session: readOnly) }
        await #expect(throws: DatabaseError.readOnly) { _ = try await RedisServerConfig.setOnEveryPrimary("maxmemory", to: "1", session: readOnly) }
        #expect(readOnly.sent.isEmpty)
        await #expect(throws: RedisServerConfigError.self) { try await RedisServerConfig.set(" ", to: "1", session: session) }
    }

    @Test("Refusals read as reasons: an unknown setting or a bad value, a user without permission, a server without CONFIG", arguments: [
        (RedisToolsFixtures.redis8ConfigSetUnknown, "didn’t accept no-such-setting"),
        (RedisToolsFixtures.redis8ConfigSetBadValue, "argument must be a memory value"),
        (RedisToolsFixtures.redis8NoPermConfig, "isn’t allowed to run CONFIG SET"),
        (RedisValue.error(RedisError(message: "ERR unknown command 'CONFIG', with args beginning with: 'SET' ")), "doesn’t offer CONFIG SET"),
    ])
    func refusals(_ reply: RedisValue, _ wording: String) async {
        let session = RedisToolsTesting.standalone { _, _, _ in reply }
        do {
            try await RedisServerConfig.set("no-such-setting", to: "1", session: session)
            Issue.record("Expected a refusal")
        } catch let error as RedisServerConfigError {
            #expect(error.errorDescription?.contains(wording) == true, "\(error.errorDescription ?? "")")
        } catch {
            Issue.record("Unexpected \(error)")
        }
    }

    @Test("A change for every primary goes to the primaries only and lists those that refused")
    func setOnEveryPrimary() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, node in node == RedisToolsTesting.primary3 ? RedisToolsFixtures.redis8NoPermConfig : .ok }
        let problems = try await RedisServerConfig.setOnEveryPrimary("slowlog-max-len", to: "256", session: session)
        #expect(problems.map(\.node) == [RedisToolsTesting.primary3])
        #expect(Set(session.sent.compactMap(\.node)) == Set(RedisToolsTesting.primaries))
    }

    @Test("Rewriting the configuration file sends CONFIG REWRITE, and the server’s refusal reads as a reason")
    func rewrite() async throws {
        let session = RedisToolsTesting.standalone { _, _, _ in .ok }
        try await RedisServerConfig.rewrite(session: session)
        #expect(session.sentLines == ["CONFIG REWRITE"])
        let noFile = RedisToolsTesting.standalone { _, _, _ in .error(RedisError(message: "ERR The server is running without a config file")) }
        await #expect(throws: RedisServerConfigError.refused(setting: "", message: "The server is running without a config file")) {
            try await RedisServerConfig.rewrite(session: noFile)
        }
    }
}

/// The client list: CLIENT LIST read into typed connections on every node, CLIENT INFO, and CLIENT KILL.
@Suite("Redis client list", .timeLimit(.minutes(1)))
struct RedisClientListTests {
    @Test("Redis 8.12’s CLIENT LIST reads into typed connections with their library, transaction and subscription details")
    func redis8() throws {
        let clients = RedisClientList.parse(RedisToolsFixtures.redis8ClientList.string!)
        #expect(clients.count == 5)
        let app = try #require(clients.first { $0.name == "pug-app" })
        #expect(app.id == 15)
        #expect(app.address == "172.17.0.1:59890")
        #expect(app.localAddress == "172.17.0.11:6379")
        #expect(app.database == 3)
        #expect(app.libraryName == "puglib")
        #expect(app.libraryVersion == "1.2.3")
        #expect(app.protocolVersion == 2)
        #expect(app.user == "default")
        #expect(app.lastCommand == "select")
        #expect(app.flags.isEmpty && app.rawFlags == "N")
        #expect(app.transactionCommands == -1)
        #expect(app.totalMemory == 17664)
        #expect(app.networkInput == 173 && app.commandsProcessed == 4)
        #expect(app["io-thread"] == "1")
        let listener = try #require(clients.first { $0.name == "pug-listener" })
        #expect(listener.flags == [.subscriber])
        #expect(listener.channelSubscriptions == 1 && listener.patternSubscriptions == 0 && listener.shardChannelSubscriptions == 0)
        let transaction = try #require(clients.first { $0.flags.contains(.transaction) })
        #expect(transaction.transactionCommands == 1)
        #expect(clients.first?.name == "" && clients.first?.libraryName == nil)
        #expect(clients.first?.lastCommand == "client|list")
    }

    @Test("Redis 6.2’s CLIENT LIST reads without the fields it doesn’t have, and RESP3’s verbatim reply reads the same")
    func otherFormats() async throws {
        let old = RedisClientList.parse(RedisToolsFixtures.redis62ClientList.string!)
        #expect(old.count == 5)
        #expect(old.allSatisfy { $0.libraryName == nil && $0.shardChannelSubscriptions == nil && $0.networkInput == nil })
        #expect(old.first { $0.name == "pug-app" }?.database == 3)
        let session = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8ClientListRESP3 }
        let resp3 = try await RedisClientList.clients(session: session)
        #expect(resp3.clients.count == 5)
        #expect(resp3.clients.first?.node == RedisNode(host: "127.0.0.1", port: 6379))
    }

    @Test("Flags decode, and letters PuggleDB doesn’t know stay in the raw flags")
    func flags() throws {
        let client = try #require(RedisClientInfo(line: "id=3 addr=/tmp/redis.sock:0 fd=9 name=w flags=UOZ db=0"))
        #expect(client.flags == [.unixSocket, .monitor])
        #expect(client.rawFlags == "UOZ")
        #expect(RedisClientInfo.Flag.subscriber.displayName == "Subscribed to Pub/Sub")
        #expect(RedisClientInfo(line: "addr=1.2.3.4:5 name=x") == nil, "a line without an ID isn’t a client")
        #expect(client.isNamed(withPrefix: "w") && !client.isNamed(withPrefix: ""))
        #expect(client.isNamed(withAnyPrefixOf: ["", "W"]) && !client.isNamed(withAnyPrefixOf: ["", "x"]) && !client.isNamed(withAnyPrefixOf: []))
    }

    @Test("A cluster’s clients come from every node, each with its node, and a refusing node is listed")
    func cluster() async throws {
        let session = RedisToolsTesting.clusterSession { _, _, node in
            node == RedisToolsTesting.replica6 ? RedisToolsFixtures.redis8NoPermClient : RedisToolsFixtures.redis8ClientList
        }
        let result = try await RedisClientList.clients(type: .pubsub, session: session)
        #expect(result.clients.count == 25)
        #expect(Set(result.clients.compactMap(\.node)) == Set(RedisToolsTesting.clusterNodes.dropLast()))
        #expect(result.problems.map(\.node) == [RedisToolsTesting.replica6])
        #expect(Set(session.sentLines) == ["CLIENT LIST TYPE pubsub"])
        let one = try await RedisClientList.clients(on: RedisToolsTesting.primary2, session: session)
        #expect(one.allSatisfy { $0.node == RedisToolsTesting.primary2 })
    }

    @Test("CLIENT INFO describes the connection it runs on")
    func info() async throws {
        let session = RedisToolsTesting.standalone { _, _, _ in RedisToolsFixtures.redis8ClientInfo }
        let client = try await RedisClientList.info(of: session.runner(database: 0))
        #expect(client.name == "pug-app")
        let empty = RedisToolsTesting.standalone { _, _, _ in .bulk("") }
        await #expect(throws: DatabaseError.self) { _ = try await RedisClientList.info(of: empty.runner(database: 0)) }
    }

    @Test("Closing a connection sends CLIENT KILL ID to its node, says whether one closed, and a read-only connection refuses before sending")
    func kill() async throws {
        let session = RedisToolsTesting.clusterSession { command, _, _ in
            command.description == "CLIENT KILL ID 15" ? .integer(1) : RedisToolsFixtures.redis8ClientKillMissing
        }
        #expect(try await RedisClientList.kill(15, on: RedisToolsTesting.replica4, session: session))
        #expect(try await RedisClientList.kill(999_999, session: session) == false)
        #expect(session.sent.map(\.node) == [RedisToolsTesting.replica4, RedisToolsTesting.primary1])
        let readOnly = RedisToolsTesting.standalone(profile: RedisToolsTesting.readOnlyProfile) { _, _, _ in .integer(1) }
        await #expect(throws: DatabaseError.readOnly) { try await RedisClientList.kill(15, session: readOnly) }
        #expect(readOnly.sent.isEmpty)
    }
}
