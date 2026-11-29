import Foundation
import Testing
@testable import PuggleDBKit

// Live suites for the server tools, against the standalone Redis 8 in `PUGGLEDB_LIVE_REDIS_URI` (see `RedisLive`), which
// every Redis live suite shares at once. So they leave server-wide state alone: no flushing, no slow log reset, no
// configuration file rewrite, no scripts that hold up the server; the slow log threshold changes only inside one pipeline
// that puts it back; the one other setting changed (`maxmemory-samples`, which nothing else relies on) is put back; only
// connections made here are closed; and counts other suites can change are checked as lower bounds.

enum RedisToolsLive {
    /// A session to the live server with a client name and protocol of its own.
    static func session(database: Int? = nil, clientName: String? = nil, protocol preference: RedisProtocolPreference = .automatic) async throws -> any RedisSession {
        guard let uri = RedisLive.uri else { throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_REDIS_URI isn’t set.") }
        var (profile, password) = try RedisConnectionString.parse(uri)
        if let database { profile.database = database }
        profile.clientName = clientName
        profile.protocolPreference = preference
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }

    /// A name no other test uses.
    static func unique(_ prefix: String) -> Data { Data("puggledb-test-\(prefix)-\(UUID().uuidString)".utf8) }

    /// An empty file to log to, and its handle; the caller removes it.
    static func logFile() throws -> (url: URL, handle: FileHandle) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-profiler-live-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return (url, try FileHandle(forWritingTo: url))
    }

    /// The log’s lines that mention `marker`, read back as MONITOR lines.
    static func logged(_ marker: Data, in url: URL) -> [RedisMonitorLine] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let needle = String(decoding: marker, as: UTF8.self)
        return text.split(separator: "\n").filter { $0.contains(needle) }.compactMap { RedisMonitorLine.parse(String($0)) }
    }
}

@Suite("Live: Redis overview metrics", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisOverviewLiveTests {
    @Test("Readings from a real server carry its version, memory, clients and the database’s keys, and CPU from the second reading on")
    func readings() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            _ = try await session.pipeline((0..<5).map { RedisCommand("SET", RedisArgument("metrics:\($0)"), "v") }, database: database)
            let sampler = RedisOverviewSampler(session: session, database: database)
            let first = try await sampler.sample()
            #expect(first.cpu == .calculating)
            #expect(first.version == session.server.version)
            #expect(first.role == .primary)
            #expect((first.usedMemory ?? 0) > 0 && (first.peakMemory ?? 0) > 0)
            #expect((first.connectedClients ?? 0) >= 1)
            #expect(first.keysInDatabase == 5)
            #expect(first.keyspace.contains { $0.database == database && $0.keys == 5 })
            #expect(first.fragmentationRatio != nil && first.uptimeSeconds != nil)
            try await Task.sleep(for: .milliseconds(1_100))
            let second = try await sampler.sample()
            guard case .percent(let percent, let maximum) = second.cpu else {
                Issue.record("Expected a CPU percentage, got \(second.cpu)")
                return
            }
            #expect(percent >= 0)
            #expect(maximum >= 100 && maximum.truncatingRemainder(dividingBy: 100) == 0)
            #expect(second.commandsPerSecond != nil && second.networkInputKbps != nil && second.networkOutputKbps != nil)
            #expect(sampler.history.count == 2)
        }
    }
}

@Suite("Live: Redis slow log", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisSlowLogLiveTests {
    @Test("A command run while every command is logged shows with its client and argument count, and the threshold goes back at once")
    func commandLogged() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let settings = try #require(try await RedisSlowLog.settings(session: session).first?.settings)
            // A change to the same value: CONFIG SET and the read back run, and nothing changes for the suites around.
            let unchanged = try await RedisSlowLog.apply(maxLength: settings.maxLength, session: session)
            #expect(unchanged.first?.settings?.maxLength == settings.maxLength && unchanged.first?.problem == nil)
            guard settings.maxLength > 0 else { return }

            // One pipeline on one connection runs back to back, so only this command is logged by the threshold of 0, and
            // no other suite’s command sees it.
            let marker = RedisToolsLive.unique("slowlog")
            let replies = try await session.pipeline([
                RedisCommand("CONFIG", "SET", "slowlog-log-slower-than", "0"),
                RedisCommand("SET", RedisArgument(marker), "value"),
                RedisCommand("CONFIG", "SET", "slowlog-log-slower-than", RedisArgument(settings.slowerThan)),
            ], database: database)
            if replies.last?.error != nil { _ = try? await RedisSlowLog.apply(slowerThan: settings.slowerThan, session: session) }
            #expect(replies.allSatisfy { $0.error == nil }, "\(replies)")
            #expect(try await RedisSlowLog.settings(session: session).first?.settings?.slowerThan == settings.slowerThan)

            let result = try await RedisSlowLog.entries(count: .all, session: session)
            let entry = try #require(result.entries.first { $0.arguments.count > 1 && $0.arguments[1] == marker })
            #expect(entry.commandName == "SET")
            #expect(entry.clientName == "PuggleDB")
            #expect(entry.clientAddress?.contains(":") == true)
            #expect(entry.argumentCount == 3, "Redis 8.10 and later count the arguments")
            #expect(result.problems.isEmpty)
            #expect(try await RedisSlowLog.length(session: session) > 0)
        }
    }
}

@Suite("Live: Redis profiler", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisProfilerLiveTests {
    /// How long to wait for a line to reach the log: MONITOR sees every command on the server, and other live suites
    /// sharing it (a 100,000-command upload among them) can keep the profiler busy for a while.
    static let monitorWait = 60.0

    @Test("MONITOR sees a command another connection runs, with its database and client, and again after pausing and resuming")
    func seesOtherConnection() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let log = try RedisToolsLive.logFile()
            defer { try? FileManager.default.removeItem(at: log.url) }
            let profiler = RedisProfiler(session: session, log: log.handle)
            try await profiler.start()
            let other = try await RedisToolsLive.session(database: database, clientName: "LiveOther")
            let marker = RedisToolsLive.unique("monitor")
            _ = try await other.send(RedisCommand("SET", RedisArgument(marker), "1"), database: database)
            await RedisToolsTesting.eventually(within: Self.monitorWait) { !RedisToolsLive.logged(marker, in: log.url).isEmpty }
            let line = try #require(RedisToolsLive.logged(marker, in: log.url).first)
            #expect(line.database == database)
            #expect(line.commandName == "SET")
            if case .client(let address) = line.source { #expect(address.contains(":")) } else { Issue.record("Expected a client, got \(line.source)") }
            #expect(profiler.status.state == .running && profiler.status.receivedCount > 0)
            await profiler.pause()
            #expect(profiler.status.state == .paused)
            try await profiler.resume()
            let after = RedisToolsLive.unique("resumed")
            _ = try await other.send(RedisCommand("GET", RedisArgument(after)), database: database)
            await RedisToolsTesting.eventually(within: Self.monitorWait) { !RedisToolsLive.logged(after, in: log.url).isEmpty }
            await profiler.stop()
            #expect(profiler.status.state == .stopped)
            try log.handle.close()
            await other.disconnect()
        }
    }

    @Test("PuggleDB’s own connections are left out while another client’s commands show")
    func hidesOwnConnections() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let log = try RedisToolsLive.logFile()
            defer { try? FileManager.default.removeItem(at: log.url) }
            let profiler = RedisProfiler(session: session, hidingClientsNamed: "PuggleDB", log: log.handle)
            try await profiler.start()
            let other = try await RedisToolsLive.session(database: database, clientName: "LiveOther")
            let mine = RedisToolsLive.unique("mine")
            let theirs = RedisToolsLive.unique("theirs")
            _ = try await session.send(RedisCommand("SET", RedisArgument(mine), "1"), database: database)
            _ = try await other.send(RedisCommand("SET", RedisArgument(theirs), "1"), database: database)
            await RedisToolsTesting.eventually(within: Self.monitorWait) { !RedisToolsLive.logged(theirs, in: log.url).isEmpty }
            await RedisToolsTesting.eventually(within: Self.monitorWait) { profiler.status.hiddenCount > 0 }
            #expect(RedisToolsLive.logged(mine, in: log.url).isEmpty, "the log keeps every line shown, and this one is PuggleDB’s own")
            #expect(profiler.status.filterProblem == nil)
            await profiler.stop()
            try log.handle.close()
            await other.disconnect()
        }
    }
}

@Suite("Live: Redis Pub/Sub", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisPubSubLiveTests {
    @Test("Messages published to a channel, a pattern’s channel and a sharded channel arrive with their bytes, and the overview lists them", arguments: [
        RedisProtocolPreference.resp3, .resp2,
    ])
    func roundTrips(_ preference: RedisProtocolPreference) async throws {
        let session = try await RedisToolsLive.session(protocol: preference)
        let subscriber = RedisPubSubSubscriber(session: session)
        let channel = RedisToolsLive.unique("channel")
        let pattern = channel + Data(".*".utf8)
        try await subscriber.subscribe([channel], kind: .channel)
        try await subscriber.subscribe([pattern], kind: .pattern)
        await RedisToolsTesting.eventually { subscriber.status.subscriptions.count == 2 }
        let payload = Data([0x00, 0xFF, 0x41])
        #expect(try await RedisPubSub.publish(payload, to: channel, session: session) >= 1, "another suite’s pattern may hear it too")
        let child = channel + Data(".child".utf8)
        #expect(try await RedisPubSub.publish(Data("hi".utf8), to: child, session: session) >= 1)
        await RedisToolsTesting.eventually { subscriber.status.keptCount == 2 }
        let messages = subscriber.messages
        #expect(messages.first?.channel == channel && messages.first?.payload == payload && messages.first?.kind == .channel)
        #expect(messages.last?.pattern == pattern && messages.last?.channel == child && messages.last?.kind == .pattern)

        let overview = try await RedisPubSub.overview(pattern: channel, session: session)
        #expect(overview.channels.first { $0.name == channel }?.subscribers == 1)
        #expect(overview.patternCount >= 1)

        let shard = RedisToolsLive.unique("shard")
        try await subscriber.subscribe([shard], kind: .shardChannel)
        await RedisToolsTesting.eventually { subscriber.status.subscriptions.count == 3 }
        #expect(try await RedisPubSub.publishSharded(Data("s".utf8), to: shard, session: session) == 1)
        await RedisToolsTesting.eventually { subscriber.status.keptCount == 3 }
        #expect(subscriber.messages.last?.kind == .shardChannel && subscriber.messages.last?.channel == shard)
        #expect(try await RedisPubSub.overview(session: session).shardChannels.contains { $0.name == shard && $0.subscribers == 1 })

        try await subscriber.unsubscribe([channel], kind: .channel)
        await RedisToolsTesting.eventually { subscriber.status.subscriptions.count == 2 }
        let received = subscriber.status.receivedCount
        _ = try await RedisPubSub.publish(Data("gone".utf8), to: channel, session: session)
        try await Task.sleep(for: .milliseconds(200))
        #expect(subscriber.status.receivedCount == received, "no longer subscribed to the channel")
        await subscriber.close()
        #expect(subscriber.status.subscriptions.isEmpty)
        #expect(subscriber.status.problem == nil)
        await session.disconnect()
    }
}

@Suite("Live: Redis clients and settings", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisClientsAndSettingsLiveTests {
    @Test("The client list shows a connection by its name, CLIENT INFO describes it, and closing it by ID ends it")
    func clientListAndKill() async throws {
        let session = try await RedisLive.session()
        let name = "puggledb-test-\(UUID().uuidString.prefix(8))"
        let connection = try await session.openConnection(database: 0, on: nil, name: name)
        let result = try await RedisClientList.clients(session: session)
        let client = try #require(result.clients.first { $0.name == name })
        #expect(client.id == connection.clientID)
        #expect(client.database == 0)
        #expect(client.user != nil && client.lastCommand != nil)
        let described = try await RedisClientList.info(of: connection)
        #expect(described.id == client.id && described.name == name)
        #expect(try await RedisClientList.kill(client.id, session: session))
        await RedisToolsTesting.eventually { (try? await connection.send(RedisCommand("PING"))) == nil }
        #expect(!(try await RedisClientList.clients(session: session)).clients.contains { $0.name == name })
        #expect(try await RedisClientList.kill(client.id, session: session) == false)
        await connection.close()
        await session.disconnect()
    }

    @Test("A setting changes, reads back and goes back as it was, and an unknown one says why")
    func settings() async throws {
        let session = try await RedisLive.session()
        let original = try #require(try await RedisServerConfig.read(pattern: "maxmemory-samples", session: session).first?["maxmemory-samples"])
        try await RedisServerConfig.set("maxmemory-samples", to: "7", session: session)
        #expect(try await RedisServerConfig.read(pattern: "maxmemory-samples", session: session).first?["maxmemory-samples"] == "7")
        try await RedisServerConfig.set("maxmemory-samples", to: original, session: session)
        #expect(try await RedisServerConfig.read(pattern: "maxmemory-samples", session: session).first?["maxmemory-samples"] == original)

        let all = try #require(try await RedisServerConfig.read(session: session).first)
        #expect(all.entries.count > 100 && all.problem == nil)
        #expect(all["maxmemory-policy"] != nil)
        do {
            try await RedisServerConfig.set("no-such-setting", to: "1", session: session)
            Issue.record("An unknown setting was accepted")
        } catch let error as RedisServerConfigError {
            #expect(error.errorDescription?.contains("didn’t accept no-such-setting") == true)
        }
        await session.disconnect()
    }
}
