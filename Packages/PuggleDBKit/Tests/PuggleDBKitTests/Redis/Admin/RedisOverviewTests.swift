import Foundation
import Testing
@testable import PuggleDBKit

/// The metrics strip: readings from INFO on a server and on every node of a cluster, CPU use between readings, the
/// cluster rules for adding nodes up, restricted INFO, and the sparkline history.
@Suite("Redis overview metrics", .timeLimit(.minutes(1)))
struct RedisOverviewTests {
    private static func info(_ value: RedisValue) -> RedisInfo { RedisInfo(parsing: value.string ?? "") }

    private static func cpuSeconds(_ info: RedisInfo) -> Double {
        (info.double("used_cpu_sys") ?? 0) + (info.double("used_cpu_user") ?? 0)
    }

    /// A standalone session whose INFO answers come from `infos` in turn (the last repeating).
    private static func standalone(_ infos: [RedisValue], threads: RedisValue = RedisToolsFixtures.redis8IOThreads,
                                   extra: @escaping @Sendable (RedisCommand) -> RedisValue? = { _ in nil }) -> ScriptedRedisSession {
        let queue = LockedValue(infos)
        return RedisToolsTesting.standalone { command, _, _ in
            if let answer = extra(command) { return answer }
            switch command.description {
            case "INFO": return queue.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
            case "CONFIG GET io-threads": return threads
            default: return RedisToolsTesting.unscripted(command)
            }
        }
    }

    private static func sampler(_ session: ScriptedRedisSession, database: Int = 0, clock: RedisToolsClock, history: Int = 10) -> RedisOverviewSampler {
        RedisOverviewSampler(session: session, database: database, historyLength: history, now: { clock.now }, today: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    // MARK: A server

    @Test("The first reading’s CPU is calculating, and the next is CPU time over this Mac’s time between them: catches CPU worked out from the server’s one-second uptime")
    func cpuBetweenReadings() async throws {
        let session = Self.standalone([RedisToolsFixtures.redis8Info, RedisToolsFixtures.redis8InfoLater])
        let clock = RedisToolsClock()
        let sampler = Self.sampler(session, clock: clock)
        let first = try await sampler.sample()
        #expect(first.cpu == .calculating)
        clock.advance(by: .milliseconds(2500))
        let second = try await sampler.sample()
        let expected = (Self.cpuSeconds(Self.info(RedisToolsFixtures.redis8InfoLater)) - Self.cpuSeconds(Self.info(RedisToolsFixtures.redis8Info))) / 2.5 * 100
        guard case .percent(let percent, let maximum) = second.cpu else {
            Issue.record("Expected a CPU percentage, got \(second.cpu)")
            return
        }
        #expect(abs(percent - expected) < 1e-9)
        #expect(maximum == 200, "io-threads 2 lets the server use two cores")
        #expect(second.nodes.first?.cpu == second.cpu)
    }

    @Test("A server’s reading carries every metric INFO gives, network traffic with its fractions: catches kbps cut to whole numbers")
    func standaloneMetrics() async throws {
        let session = Self.standalone([RedisToolsFixtures.redis8Info])
        let overview = try await Self.sampler(session, database: 1, clock: RedisToolsClock()).sample()
        let info = Self.info(RedisToolsFixtures.redis8Info)
        #expect(overview.version == RedisVersion(8, 12, 0))
        #expect(overview.role == .primary)
        #expect(overview.mode == .standalone)
        #expect(overview.isRestricted == false)
        #expect(overview.uptimeSeconds == info.int("uptime_in_seconds"))
        #expect(overview.commandsPerSecond == info.double("instantaneous_ops_per_sec"))
        #expect(overview.networkInputKbps == info.double("instantaneous_input_kbps"))
        #expect(overview.usedMemory == info.int("used_memory"))
        #expect(overview.peakMemory == info.int("used_memory_peak"))
        #expect(overview.maxMemory == 0)
        #expect(overview.fragmentationRatio == info.double("mem_fragmentation_ratio"))
        #expect(overview.connectedClients == 1)
        #expect(overview.totalKeys == 10, "8 keys in database 0, 1 in database 1 and 1 in database 3")
        #expect(overview.keyspace.map(\.database) == [0, 1, 3])
        #expect(overview.keysInDatabase == 1)
        #expect(overview.hasMetrics)
        #expect(overview.problems.isEmpty)

        let tracked = RedisInfo(parsing: "# Stats\r\ninstantaneous_input_kbps:0.37\r\ninstantaneous_output_kbps:12.05\r\n")
        let fractional = Self.standalone([RedisToolsTesting.info(RedisToolsFixtures.redis8Info, changing: [
            "instantaneous_input_kbps": tracked["instantaneous_input_kbps"]!, "instantaneous_output_kbps": tracked["instantaneous_output_kbps"]!,
        ])])
        let reading = try await Self.sampler(fractional, clock: RedisToolsClock()).sample()
        #expect(reading.networkInputKbps == 0.37)
        #expect(reading.networkOutputKbps == 12.05)
    }

    @Test("INFO reads the same from RESP3’s verbatim string and from Redis 6.2: catches a strip left empty on RESP3 connections")
    func otherFormats() async throws {
        let resp3 = try await Self.sampler(Self.standalone([RedisToolsFixtures.redis8InfoRESP3]), clock: RedisToolsClock()).sample()
        #expect(resp3.totalKeys == 10)
        #expect(resp3.usedMemory != nil)
        let old = try await Self.sampler(Self.standalone([RedisToolsFixtures.redis62Info], threads: RedisToolsFixtures.redis62IOThreads),
                                         clock: RedisToolsClock()).sample()
        #expect(old.version == RedisVersion(6, 2, 24))
        #expect(old.totalKeys == 10)
        #expect(old.connectedClients == 1)
    }

    @Test("io-threads is asked once for the sampler’s life, and 1 when CONFIG is refused: catches CONFIG GET sent every five seconds")
    func ioThreadsAskedOnce() async throws {
        let session = Self.standalone([RedisToolsFixtures.redis8Info], threads: RedisToolsFixtures.redis8NoPermConfig)
        let clock = RedisToolsClock()
        let sampler = Self.sampler(session, clock: clock)
        for _ in 0..<3 {
            _ = try await sampler.sample()
            clock.advance(by: .seconds(5))
        }
        let later = Self.standalone([RedisToolsFixtures.redis8Info, RedisToolsFixtures.redis8InfoLater], threads: RedisToolsFixtures.redis8NoPermConfig)
        let laterSampler = Self.sampler(later, clock: clock)
        _ = try await laterSampler.sample()
        clock.advance(by: .seconds(1))
        let reading = try await laterSampler.sample()
        #expect(session.sentLines.filter { $0 == "CONFIG GET io-threads" }.count == 1)
        #expect(reading.nodes.first?.ioThreads == 1)
        if case .percent(_, let maximum) = reading.cpu { #expect(maximum == 100) } else { Issue.record("Expected a CPU percentage") }
    }

    @Test("Resetting starts CPU over, and so does a restart between readings: catches the first figure after a pause averaged over the pause")
    func resetAndRestart() async throws {
        let clock = RedisToolsClock()
        let session = Self.standalone([RedisToolsFixtures.redis8Info, RedisToolsFixtures.redis8InfoLater, RedisToolsFixtures.redis8InfoLater])
        let sampler = Self.sampler(session, clock: clock)
        _ = try await sampler.sample()
        sampler.reset()
        clock.advance(by: .seconds(1))
        #expect(try await sampler.sample().cpu == .calculating)
        clock.advance(by: .seconds(1))
        #expect(try await sampler.sample().cpu.percentValue != nil)

        let restarted = Self.standalone([RedisToolsFixtures.redis8InfoLater,
                                         RedisToolsTesting.info(RedisToolsFixtures.redis8InfoLater, changing: ["run_id": "0000000000000000000000000000000000000000"])])
        let restartSampler = Self.sampler(restarted, clock: clock)
        _ = try await restartSampler.sample()
        clock.advance(by: .seconds(1))
        #expect(try await restartSampler.sample().cpu == .calculating)

        let backwards = Self.standalone([RedisToolsFixtures.redis8InfoLater, RedisToolsFixtures.redis8Info])
        let backwardsSampler = Self.sampler(backwards, clock: clock)
        _ = try await backwardsSampler.sample()
        clock.advance(by: .seconds(1))
        #expect(try await backwardsSampler.sample().cpu == .calculating)
    }

    @Test("A server that reports no CPU time, or 0, hides CPU: catches 0 % shown for proxies and managed services")
    func cpuHidden() async throws {
        let zero = Self.standalone([RedisToolsTesting.info(RedisToolsFixtures.redis8Info, changing: ["used_cpu_sys": "0.000000", "used_cpu_user": "0.000000"])])
        #expect(try await Self.sampler(zero, clock: RedisToolsClock()).sample().cpu == .unavailable)
        let missing = Self.standalone([RedisToolsTesting.info(RedisToolsFixtures.redis8Info, removing: "used_cpu_sys")])
        let overview = try await Self.sampler(missing, clock: RedisToolsClock()).sample()
        #expect(overview.cpu == .unavailable)
        #expect(overview.usedMemory != nil, "only CPU is hidden")
    }

    @Test("A user who may not run INFO gets an empty strip, with the version and role from HELLO: catches a restricted user’s strip showing zeros")
    func restrictedInfo() async throws {
        let session = Self.standalone([RedisToolsFixtures.redis8NoPermInfo]) { command in
            command.description == "HELLO" ? RedisToolsFixtures.redis8Hello : nil
        }
        let overview = try await Self.sampler(session, clock: RedisToolsClock()).sample()
        #expect(overview.isRestricted)
        #expect(!overview.hasMetrics)
        #expect(overview.cpu == .unavailable)
        #expect(overview.usedMemory == nil && overview.totalKeys == nil && overview.connectedClients == nil && overview.commandsPerSecond == nil)
        #expect(overview.version == RedisVersion(8, 12, 0))
        #expect(overview.role == .primary)

        let noHello = Self.standalone([RedisToolsFixtures.redis62NoPermInfo]) { command in
            command.description == "HELLO" ? .error(RedisError(message: "NOPERM this user has no permissions to run the 'hello' command")) : nil
        }
        let fallback = try await Self.sampler(noHello, clock: RedisToolsClock()).sample()
        #expect(fallback.version == RedisVersion(8, 12, 0), "the session’s version when HELLO is refused too")
    }

    @Test("When shared connections won’t run HELLO, it’s asked once on a connection of its own: catches a restricted user’s role never shown")
    func helloOnItsOwnConnection() async throws {
        let base = Self.standalone([RedisToolsFixtures.redis8NoPermInfo]) { command in
            command.description == "HELLO" ? RedisToolsFixtures.redis8HelloRESP3 : nil
        }
        let session = RedisToolsPooledRulesSession(base: base)
        let sampler = RedisOverviewSampler(session: session, database: 0)
        let overview = try await sampler.sample()
        _ = try await sampler.sample()
        #expect(overview.role == .primary)
        #expect(overview.version == RedisVersion(8, 12, 0))
        #expect(base.openedConnections.count == 1, "HELLO is asked once for the sampler’s life")
        #expect(base.openedConnections.first?.isClosed == true)
    }

    @Test("A lost connection throws, so the strip can say so")
    func lostConnection() async {
        let session = RedisToolsTesting.standalone { _, _, _ in .error(RedisError(message: "ERR unreachable")) }
        let failing = RedisToolsFailingSession(base: session)
        await #expect(throws: DatabaseError.self) { _ = try await RedisOverviewSampler(session: failing, database: 0).sample() }
    }

    // MARK: A cluster

    @Test("A cluster adds up CPU, commands and network over every node, memory and keys over the primaries, and takes the median node’s clients: catches replicas’ memory counted twice")
    func clusterAggregation() async throws {
        let later = LockedValue(false)
        let session = RedisToolsTesting.clusterSession { command, _, node in
            guard let node else { return RedisToolsTesting.unscripted(command) }
            switch command.description {
            case "INFO":
                let base = RedisToolsTesting.clusterInfo[node.address]!
                guard later.value else { return base }
                let info = RedisInfo(parsing: base.string!)
                return RedisToolsTesting.info(base, changing: ["used_cpu_user": String(info.double("used_cpu_user")! + 0.5)])
            case "DBSIZE": return RedisToolsTesting.clusterDatabaseSizes[node.address]!
            case "CONFIG GET io-threads": return .strings("io-threads", "1")
            default: return RedisToolsTesting.unscripted(command)
            }
        }
        let clock = RedisToolsClock()
        let sampler = RedisOverviewSampler(session: session, database: 3, historyLength: 10, now: { clock.now }, today: { Date() })
        let first = try await sampler.sample()
        #expect(first.cpu == .calculating)
        later.set(true)
        clock.advance(by: .seconds(5))
        let overview = try await sampler.sample()

        let infos = RedisToolsTesting.clusterNodes.map { Self.info(RedisToolsTesting.clusterInfo[$0.address]!) }
        let primaries = Array(infos.prefix(3))
        guard case .percent(let percent, let maximum) = overview.cpu else {
            Issue.record("Expected a CPU percentage, got \(overview.cpu)")
            return
        }
        #expect(abs(percent - 60) < 1e-6, "each of six nodes used 0.5 s of CPU in 5 s: 10 % each")
        #expect(maximum == 600)
        #expect(overview.commandsPerSecond == infos.compactMap { $0.double("instantaneous_ops_per_sec") }.reduce(0, +))
        #expect(overview.networkInputKbps == infos.compactMap { $0.double("instantaneous_input_kbps") }.reduce(0, +))
        #expect(overview.usedMemory == primaries.compactMap { $0.int("used_memory") }.reduce(0, +))
        #expect(overview.peakMemory == primaries.compactMap { $0.int("used_memory_peak") }.reduce(0, +))
        #expect(overview.totalKeys == 3, "DBSIZE 0, 2 and 1 on the primaries")
        #expect(overview.connectedClients == 1.5, "1, 1, 1, 2, 2, 2")
        #expect(overview.uptimeSeconds == infos.compactMap { $0.int("uptime_in_seconds") }.max())
        #expect(overview.role == nil)
        #expect(overview.keysInDatabase == nil && overview.keyspace.isEmpty)
        #expect(overview.nodes.count == 6)
        #expect(overview.nodes.map(\.role) == [.primary, .primary, .primary, .replica, .replica, .replica])
        let weighted = zip(primaries.compactMap { $0.double("mem_fragmentation_ratio") }, primaries.compactMap { $0.int("used_memory") })
            .map { $0 * Double($1) }.reduce(0, +) / Double(overview.usedMemory!)
        #expect(abs(overview.fragmentationRatio! - weighted) < 1e-9)

        let dbsizeTargets = session.sent.filter { $0.command.name == "DBSIZE" }.compactMap(\.node)
        #expect(Set(dbsizeTargets) == Set(RedisToolsTesting.primaries), "DBSIZE goes to the primaries only")
        #expect(Set(session.sent.filter { $0.command.name == "INFO" }.compactMap(\.node)) == Set(RedisToolsTesting.clusterNodes))
        #expect(session.sent.allSatisfy { $0.database == 0 }, "a cluster has only database 0")
    }

    @Test("A metric hides when any node lacks it: catches a cluster total that silently leaves a node out")
    func clusterHiddenMetric() async throws {
        let session = RedisToolsTesting.clusterSession { command, _, node in
            guard let node else { return RedisToolsTesting.unscripted(command) }
            switch command.description {
            case "INFO":
                let base = RedisToolsTesting.clusterInfo[node.address]!
                return node == RedisToolsTesting.replica6 ? RedisToolsTesting.info(base, removing: "instantaneous_ops_per_sec") : base
            case "DBSIZE": return node == RedisToolsTesting.primary2 ? .error(RedisError(message: "NOPERM no DBSIZE")) : RedisToolsTesting.clusterDatabaseSizes[node.address]!
            default: return .strings("io-threads", "1")
            }
        }
        let overview = try await RedisOverviewSampler(session: session, database: 0).sample()
        #expect(overview.commandsPerSecond == nil)
        #expect(overview.connectedClients != nil)
        #expect(overview.totalKeys == 3, "a primary that refuses DBSIZE falls back to its keyspace line")
    }

    @Test("Nodes that don’t answer are listed and left out, while the others still count: catches one dead replica blanking the strip")
    func clusterUnreachableNode() async throws {
        let base = RedisToolsTesting.clusterSession { command, _, node in
            guard let node else { return RedisToolsTesting.unscripted(command) }
            switch command.description {
            case "INFO": return RedisToolsTesting.clusterInfo[node.address]!
            case "DBSIZE": return RedisToolsTesting.clusterDatabaseSizes[node.address]!
            default: return .strings("io-threads", "1")
            }
        }
        let session = RedisToolsFailingSession(base: base, failing: [RedisToolsTesting.replica4])
        let overview = try await RedisOverviewSampler(session: session, database: 0).sample()
        #expect(overview.problems.map(\.node) == [RedisToolsTesting.replica4])
        #expect(overview.nodes.count == 5)
        #expect(overview.usedMemory != nil)
        #expect(overview.connectedClients == 1, "1, 1, 1, 2, 2")

        let allDown = RedisToolsFailingSession(base: base, failing: RedisToolsTesting.clusterNodes)
        await #expect(throws: DatabaseError.self) { _ = try await RedisOverviewSampler(session: allDown, database: 0).sample() }
    }

    // MARK: History and helpers

    @Test("Readings go into a history of the length asked for, oldest dropped first")
    func history() async throws {
        let session = Self.standalone([RedisToolsFixtures.redis8Info])
        let clock = RedisToolsClock()
        let sampler = Self.sampler(session, clock: clock, history: 3)
        for _ in 0..<5 {
            _ = try await sampler.sample()
            clock.advance(by: .seconds(1))
        }
        let points = sampler.history
        #expect(points.count == 3)
        #expect(points.allSatisfy { $0.totalKeys == 10 && $0.usedMemory != nil })
        #expect(points.allSatisfy { $0.cpuPercent == 0 }, "the same INFO each time: no CPU time passed")
        sampler.clearHistory()
        #expect(sampler.history.isEmpty)
    }

    @Test("Refresh intervals are rounded to a tenth of a second and kept within 1…999.9 seconds", arguments: [
        (5.0, 5.0), (0.2, 1.0), (1.04, 1.0), (2.36, 2.4), (5000.0, 999.9), (-3.0, 1.0), (Double.nan, 5.0),
    ])
    func refreshIntervals(_ typed: Double, _ valid: Double) {
        #expect(RedisOverviewSampler.validRefreshInterval(typed) == valid)
    }

    @Test("The median is the middle value, or the average of the two middle ones")
    func median() {
        #expect(RedisOverviewSampler.median([3, 1, 2]) == 2)
        #expect(RedisOverviewSampler.median([4, 1, 3, 2]) == 2.5)
        #expect(RedisOverviewSampler.median([7]) == 7)
    }
}

/// A session that throws a lost connection for chosen nodes (every node when none are named), and passes the rest to
/// `base`.
final class RedisToolsFailingSession: RedisSession, @unchecked Sendable {
    let base: ScriptedRedisSession
    let failing: Set<RedisNode>?

    init(base: ScriptedRedisSession, failing: [RedisNode]? = nil) {
        self.base = base
        self.failing = failing.map(Set.init)
    }

    var profile: RedisProfile { base.profile }
    var server: RedisServerInfo { base.server }
    var topology: RedisTopology { get async { await base.topology } }
    var primaries: [RedisNode] { get async { await base.primaries } }

    private func check(_ node: RedisNode?) throws {
        if let failing, let node, !failing.contains(node) { return }
        throw DatabaseError.connection(message: "The connection to \(node?.address ?? "the server") was lost.")
    }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try check(nil)
        return try await base.send(command, database: database)
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        try check(nil)
        return try await base.pipeline(commands, database: database)
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try check(node)
        return try await base.send(command, database: database, on: node)
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        try check(node)
        return try await base.pipeline(commands, database: database, on: node)
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        try check(node)
        return try await base.openConnection(database: database, on: node, name: name)
    }

    func refreshTopology() async throws {}
    func disconnect() async {}
}

/// A session that refuses HELLO on its shared connections, as the real client does, and passes everything else to
/// `base`.
final class RedisToolsPooledRulesSession: RedisSession, @unchecked Sendable {
    let base: ScriptedRedisSession

    init(base: ScriptedRedisSession) {
        self.base = base
    }

    var profile: RedisProfile { base.profile }
    var server: RedisServerInfo { base.server }
    var topology: RedisTopology { get async { await base.topology } }
    var primaries: [RedisNode] { get async { await base.primaries } }

    private func check(_ commands: [RedisCommand]) throws {
        if commands.contains(where: { $0.name == "HELLO" }) {
            throw DatabaseError.invalidWrite(message: "HELLO changes or ends the connection itself, so it needs a connection of its own.")
        }
    }

    func send(_ command: RedisCommand, database: Int) async throws -> RedisValue {
        try check([command])
        return try await base.send(command, database: database)
    }

    func pipeline(_ commands: [RedisCommand], database: Int) async throws -> [RedisValue] {
        try check(commands)
        return try await base.pipeline(commands, database: database)
    }

    func send(_ command: RedisCommand, database: Int, on node: RedisNode) async throws -> RedisValue {
        try check([command])
        return try await base.send(command, database: database, on: node)
    }

    func pipeline(_ commands: [RedisCommand], database: Int, on node: RedisNode) async throws -> [RedisValue] {
        try check(commands)
        return try await base.pipeline(commands, database: database, on: node)
    }

    func openConnection(database: Int, on node: RedisNode?, name: String) async throws -> any RedisConnection {
        try await base.openConnection(database: database, on: node, name: name)
    }

    func refreshTopology() async throws {}
    func disconnect() async {}
}
