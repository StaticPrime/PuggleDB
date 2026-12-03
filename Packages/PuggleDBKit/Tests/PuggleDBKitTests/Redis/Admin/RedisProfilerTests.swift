import Foundation
import Testing
@testable import PuggleDBKit

/// The Profiler: MONITOR’s lines read, a connection per node, pausing and resuming, the 10,000-line ring, hiding
/// PuggleDB’s own connections, refusals and lost connections, and the log file.
@Suite("Redis profiler", .timeLimit(.minutes(1)))
struct RedisProfilerTests {
    private static let monitor = RedisCommand("MONITOR")

    /// Starts `profiler` on `session`’s next connection, answering MONITOR with `answer`, and returns the connection.
    private static func start(_ profiler: RedisProfiler, _ session: ScriptedRedisSession, index: Int = 0,
                              answer: RedisValue = RedisToolsFixtures.redis8MonitorStarted) async throws -> ScriptedRedisConnection {
        let starting = Task { try await profiler.start() }
        let connection = try #require(await RedisToolsTesting.connection(session, index))
        await RedisToolsTesting.eventually { connection.sentWithoutReply.contains(monitor) }
        connection.deliver(answer)
        try await starting.value
        return connection
    }

    private static func line(_ seconds: String, _ source: String, _ arguments: String) -> RedisValue {
        .simple("\(seconds) [0 \(source)] \(arguments)")
    }

    // MARK: Lines

    @Test("MONITOR’s lines read into time, database, source and arguments, escapes and bytes that aren’t UTF-8 included")
    func parsing() throws {
        let lines = RedisToolsFixtures.redis8MonitorLines.compactMap { RedisMonitorLine.parse($0.string!) }
        #expect(lines.count == 10)
        #expect(lines[0].time == Date(timeIntervalSince1970: 1_795_886_046.126434))
        #expect(lines[0].timestamp == "1795886046.126434")
        #expect(lines[0].source == .client("172.17.0.1:59890"))
        #expect(lines[1].arguments == [Data("SET".utf8), Data("plain".utf8), Data("value".utf8)])
        #expect(lines[2].arguments[1] == Data("quote\"d".utf8))
        #expect(lines[2].arguments[2] == Data("line\nbreak\ttab\\slash".utf8))
        #expect(lines[3].arguments[1] == Data([0x62, 0x69, 0x6E, 0x00, 0xFF]))
        #expect(lines[3].arguments[2] == Data([0x01, 0x02]))
        #expect(lines[4].database == 2 && lines[5].database == 2 && lines[6].database == 0)
        #expect(lines[8].source == .script)
        #expect(lines[8].commandName == "SET")
        #expect(lines[9].source == .unixSocket("/tmp/redis.sock"))
        #expect(lines[9].source.text == "unix:/tmp/redis.sock")
        #expect(lines[1].commandText == "SET plain value")
        let old = RedisToolsFixtures.redis62MonitorLines.compactMap { RedisMonitorLine.parse($0.string!) }
        #expect(old.count == RedisToolsFixtures.redis62MonitorLines.count)
        #expect(old.last?.source == .script)
    }

    @Test("A line with its bracket right after the time reads too, and MONITOR’s OK isn’t a line")
    func oddLines() throws {
        let squashed = try #require(RedisMonitorLine.parse(#"1700000000.5[3 10.0.0.1:5000] "GET" "a""#))
        #expect(squashed.time == Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(squashed.database == 3)
        #expect(squashed.arguments == [Data("GET".utf8), Data("a".utf8)])
        #expect(RedisMonitorLine.parse("OK") == nil)
        #expect(RedisMonitorLine.parse("hello [world]") == nil)
        #expect(RedisMonitorLine.parse(#"1700000000.1 [0 somewhere] "PING""#)?.source == .other("somewhere"))
    }

    // MARK: Running

    @Test("Starting opens a connection that runs MONITOR, keeps each line with its number, and stopping closes it")
    func startAndStop() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        #expect(profiler.status.state == .ready)
        let connection = try await Self.start(profiler, session)
        #expect(connection.name == "PuggleDB-profiler")
        #expect(profiler.status.state == .running)
        #expect(profiler.status.startedAt != nil)
        for line in RedisToolsFixtures.redis8MonitorLines { connection.deliver(line) }
        await RedisToolsTesting.eventually { profiler.status.keptCount == 10 }
        let lines = profiler.lines
        #expect(lines.map(\.sequence) == Array(1...10))
        #expect(lines.allSatisfy { $0.node == RedisNode(host: "127.0.0.1", port: 6379) })
        #expect(profiler.lines(after: 8).map(\.sequence) == [9, 10])
        #expect(profiler.status.receivedCount == 10 && profiler.status.hiddenCount == 0 && profiler.status.latestSequence == 10)
        await profiler.stop()
        #expect(connection.isClosed)
        #expect(profiler.status.state == .stopped)
        #expect(profiler.status.runningTime > .zero)
        try await profiler.start()
        #expect(session.openedConnections.count == 1, "a stopped profiler doesn’t start again")
    }

    @Test("A user who may not run MONITOR gets the reason, and the connection closes: catches a Profiler that waits forever")
    func notPermitted() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let starting = Task { try await profiler.start() }
        let connection = try #require(await RedisToolsTesting.connection(session))
        await RedisToolsTesting.eventually { connection.sentWithoutReply.contains(Self.monitor) }
        connection.deliver(RedisToolsFixtures.redis8NoPermMonitor)
        await #expect(throws: RedisProfilerError.notPermitted(node: "127.0.0.1:6379", message: RedisToolsFixtures.redis8NoPermMonitor.error!.message)) {
            try await starting.value
        }
        await RedisToolsTesting.eventually { connection.isClosed }
        #expect(profiler.status.state == .ready)
        #expect(profiler.status.problem?.errorDescription?.contains("isn’t allowed to run MONITOR") == true)

        let renamed = RedisProfilerError(RedisError(message: "ERR unknown command 'MONITOR', with args beginning with: "), node: RedisNode(host: "h", port: 1))
        #expect(renamed == .unavailable(node: "h:1", message: "ERR unknown command 'MONITOR', with args beginning with: "))
    }

    @Test("Pausing closes the MONITOR connection and keeps the lines; resuming opens a new one: catches a paused Profiler still costing the server")
    func pauseAndResume() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let first = try await Self.start(profiler, session)
        first.deliver(RedisToolsFixtures.redis8MonitorLines[0])
        await RedisToolsTesting.eventually { profiler.status.keptCount == 1 }
        await profiler.pause()
        #expect(first.isClosed)
        #expect(profiler.status.state == .paused)
        let paused = profiler.status.runningTime
        try await Task.sleep(for: .milliseconds(30))
        #expect(profiler.status.runningTime == paused, "time paused doesn’t count")

        let resuming = Task { try await profiler.resume() }
        let second = try #require(await RedisToolsTesting.connection(session, 1))
        await RedisToolsTesting.eventually { second.sentWithoutReply.contains(Self.monitor) }
        second.deliver(.simple("OK"))
        try await resuming.value
        #expect(profiler.status.state == .running)
        second.deliver(RedisToolsFixtures.redis8MonitorLines[1])
        await RedisToolsTesting.eventually { profiler.status.keptCount == 2 }
        #expect(profiler.lines.map(\.sequence) == [1, 2])
        profiler.clear()
        #expect(profiler.lines.isEmpty && profiler.status.latestSequence == 2)
        await profiler.stop()
    }

    @Test("Stopping while the server is still answering MONITOR leaves the Profiler stopped and closes the connection: catches a Profiler that runs after Stop")
    func stopWhileStarting() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let starting = Task { try await profiler.start() }
        let connection = try #require(await RedisToolsTesting.connection(session))
        await RedisToolsTesting.eventually { connection.sentWithoutReply.contains(Self.monitor) }
        await profiler.stop()
        connection.deliver(.simple("OK"))
        try await starting.value
        #expect(profiler.status.state == .stopped)
        await RedisToolsTesting.eventually { connection.isClosed }
    }

    @Test("A lost connection pauses the Profiler and says why")
    func lostConnection() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let connection = try await Self.start(profiler, session)
        connection.fail(DatabaseError.connection(message: "The network went away."))
        await RedisToolsTesting.eventually { profiler.status.state == .paused }
        #expect(profiler.status.problem == .connectionLost(node: "127.0.0.1:6379", message: "The network went away."))
    }

    @Test("Only the newest 10,000 lines are kept, while numbers and counts carry on")
    func ring() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let connection = try await Self.start(profiler, session)
        for index in 0..<10_050 {
            connection.deliver(Self.line("1700000000.\(String(format: "%06d", index))", "10.0.0.1:1", "\"INCR\" \"n\""))
        }
        await RedisToolsTesting.eventually { profiler.status.receivedCount == 10_050 }
        #expect(profiler.status.keptCount == RedisProfiler.capacity)
        #expect(profiler.status.latestSequence == 10_050)
        #expect(profiler.lines.first?.sequence == 51)
        #expect(profiler.lines(after: 10_040).count == 10)
        await profiler.stop()
    }

    @Test("PuggleDB’s own connections are left out, a script’s commands go with the client that ran it, and new clients are looked up: catches the Profiler showing its own INFO polling")
    func hidesOwnConnections() async throws {
        let clients = LockedValue("id=1 addr=10.0.0.1:1000 name=PuggleDB fd=8\nid=2 addr=10.0.0.2:2000 name=app fd=9\n")
        let session = RedisToolsTesting.standalone { command, _, _ in
            command.description == "CLIENT LIST" ? .bulk(clients.value) : RedisToolsTesting.unscripted(command)
        }
        let profiler = RedisProfiler(session: session, hidingClientsNamed: "PuggleDB")
        let connection = try await Self.start(profiler, session)
        clients.set(clients.value + "id=3 addr=10.0.0.3:3000 name=PuggleDB-pool fd=10\n")
        for line in [
            Self.line("1700000000.000001", "10.0.0.1:1000", "\"GET\" \"mine\""),
            Self.line("1700000000.000002", "10.0.0.2:2000", "\"GET\" \"theirs\""),
            Self.line("1700000000.000003", "10.0.0.1:1000", "\"EVAL\" \"return 1\" \"0\""),
            Self.line("1700000000.000004", "lua", "\"GET\" \"x\""),
            Self.line("1700000000.000005", "10.0.0.2:2000", "\"EVAL\" \"return 2\" \"0\""),
            Self.line("1700000000.000006", "lua", "\"GET\" \"y\""),
            Self.line("1700000000.000007", "10.0.0.3:3000", "\"PING\""),
            Self.line("1700000000.000008", "10.0.0.2:2000", "\"GET\" \"last\""),
        ] { connection.deliver(line) }
        await RedisToolsTesting.eventually { profiler.status.receivedCount == 8 && profiler.status.keptCount + profiler.status.hiddenCount == 8 }
        #expect(profiler.lines.map { String(decoding: $0.arguments.last!, as: UTF8.self) } == ["theirs", "0", "y", "last"])
        #expect(profiler.status.hiddenCount == 4)
        #expect(session.sentLines.filter { $0 == "CLIENT LIST" }.count == 2, "once at the start, once for the new client")
        await profiler.stop()
    }

    @Test("Connections named after any of several prefixes are PuggleDB’s own, whatever their case: catches the Workbench’s and CLI’s lowercase names showing when the client name is “PuggleDB”")
    func hidesEveryPrefix() async throws {
        let clients = "id=1 addr=10.0.0.1:1000 name=MyApp fd=8\nid=2 addr=10.0.0.2:2000 name=puggledb-cli fd=9\n"
            + "id=3 addr=10.0.0.3:3000 name=myapp-pubsub fd=10\nid=4 addr=10.0.0.4:4000 name=shop fd=11\n"
        let session = RedisToolsTesting.standalone { command, _, _ in
            command.description == "CLIENT LIST" ? .bulk(clients) : RedisToolsTesting.unscripted(command)
        }
        let profiler = RedisProfiler(session: session, hidingClientsNamedAnyOf: ["MyApp", "puggledb", ""])
        let connection = try await Self.start(profiler, session)
        for (index, address) in ["10.0.0.1:1000", "10.0.0.2:2000", "10.0.0.3:3000", "10.0.0.4:4000"].enumerated() {
            connection.deliver(Self.line("1700000000.00000\(index + 1)", address, "\"GET\" \"k\(index + 1)\""))
        }
        await RedisToolsTesting.eventually { profiler.status.keptCount + profiler.status.hiddenCount == 4 }
        #expect(profiler.lines.map { String(decoding: $0.arguments.last!, as: UTF8.self) } == ["k4"])
        #expect(profiler.status.hiddenCount == 3)
        await profiler.stop()
    }

    /// A Profiler hiding PuggleDB’s connections, with limits a test can reach, logging to a file of its own.
    private static func hidingProfiler(_ session: ScriptedRedisSession, limits: RedisProfiler.HoldLimits) throws -> (RedisProfiler, URL, FileHandle) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-profiler-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        let profiler = RedisProfiler(session: session, nodes: nil, prefixes: ["PuggleDB"], connectionName: nil, log: handle, limits: limits)
        return (profiler, url, handle)
    }

    private static func logLines(_ url: URL) -> [Substring] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
    }

    private static let known = "id=1 addr=10.0.0.1:1000 name=PuggleDB fd=8\nid=2 addr=10.0.0.2:2000 name=app fd=9\n"

    @Test("A flood from a client not yet identified holds up no other client, and once it outgrows its group it’s shown, every line logged: catches the Profiler stalling or losing lines on a busy server")
    func floodFromUnidentifiedClient() async throws {
        let lookups = LockedValue(0)
        let session = RedisToolsTesting.standalone { command, _, _ in
            guard command.description == "CLIENT LIST" else { return RedisToolsTesting.unscripted(command) }
            lookups.withLock { $0 += 1 }
            return .bulk(Self.known)
        }
        let (profiler, url, handle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 100, total: 1_000, time: .seconds(60),
                                                                                                        lookupSpacing: .seconds(60)))
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = try await Self.start(profiler, session)
        for index in 0..<50 { connection.deliver(Self.line("1700000000.\(String(format: "%06d", index))", "10.0.0.9:9000", "\"INCR\" \"flood\"")) }
        connection.deliver(Self.line("1700000001.000000", "10.0.0.2:2000", "\"GET\" \"theirs\""))
        await RedisToolsTesting.eventually { profiler.lines.contains { $0.arguments.last == Data("theirs".utf8) } }
        #expect(profiler.status.keptCount == 1, "the unidentified client’s lines wait; another client’s don’t wait behind them")
        for index in 50..<20_000 { connection.deliver(Self.line("1700000002.\(String(format: "%06d", index))", "10.0.0.9:9000", "\"INCR\" \"flood\"")) }
        await RedisToolsTesting.eventually { profiler.status.receivedCount == 20_001 && profiler.status.latestSequence == 20_001 }
        #expect(profiler.status.keptCount == RedisProfiler.capacity && profiler.status.hiddenCount == 0)
        await profiler.stop()
        try handle.close()
        #expect(Self.logLines(url).count == 20_001, "the log has every line shown, more than the ring holds")
        #expect(lookups.value == 1, "no lookup storm: the one lookup for the new client waits its turn")
    }

    @Test("Lines from a client that connects while a lookup is under way wait for the next lookup instead of being shown: catches PuggleDB’s new connections shown")
    func clientArrivingDuringLookup() async throws {
        let calls = LockedValue(0)
        let session = RedisToolsTesting.standalone { command, _, _ in
            guard command.description == "CLIENT LIST" else { return RedisToolsTesting.unscripted(command) }
            switch calls.withLock({ calls -> Int in calls += 1; return calls }) {
            case 1: return .bulk(Self.known)
            case 2:
                // The lookup for 10.0.0.7, which has gone; 10.0.0.8 connects only after this list is made.
                Thread.sleep(forTimeInterval: 0.3)
                return .bulk(Self.known)
            default: return .bulk(Self.known + "id=8 addr=10.0.0.8:8000 name=PuggleDB-pool fd=10\n")
            }
        }
        let (profiler, url, handle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 100, total: 1_000, time: .seconds(60),
                                                                                                        lookupSpacing: .milliseconds(10)))
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = try await Self.start(profiler, session)
        connection.deliver(Self.line("1700000000.000001", "10.0.0.7:7000", "\"GET\" \"gone\""))
        await RedisToolsTesting.eventually { calls.value == 2 }
        connection.deliver(Self.line("1700000000.000002", "10.0.0.8:8000", "\"GET\" \"mine\""))
        connection.deliver(Self.line("1700000000.000003", "lua", "\"GET\" \"mine-too\""))
        await RedisToolsTesting.eventually { calls.value >= 3 && profiler.status.hiddenCount == 2 }
        #expect(profiler.lines.map { String(decoding: $0.arguments.last!, as: UTF8.self) } == ["gone"], "a client gone can’t be identified, so it shows")
        await profiler.stop()
        try handle.close()
        #expect(Self.logLines(url).count == 1)
    }

    @Test("Lines that wait too long are shown, and showing more held lines at once than the ring holds still logs every one")
    func timeLimitAndBigRelease() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in
            command.description == "CLIENT LIST" ? .bulk(Self.known) : RedisToolsTesting.unscripted(command)
        }
        let (quick, quickURL, quickHandle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 100, total: 1_000,
                                                                                                             time: .milliseconds(100), lookupSpacing: .seconds(60)))
        defer { try? FileManager.default.removeItem(at: quickURL) }
        let quickConnection = try await Self.start(quick, session)
        quickConnection.deliver(Self.line("1700000000.000001", "10.0.0.5:5000", "\"GET\" \"slow\""))
        // It waits from when it's read, which a busy Mac may take a while to do.
        await RedisToolsTesting.eventually { quick.status.receivedCount == 1 }
        try await Task.sleep(for: .milliseconds(400))
        quickConnection.deliver(Self.line("1700000000.000002", "10.0.0.2:2000", "\"GET\" \"theirs\""))
        await RedisToolsTesting.eventually { quick.status.keptCount == 2 }
        #expect(quick.lines.map { String(decoding: $0.arguments.last!, as: UTF8.self) } == ["slow", "theirs"])
        await quick.stop()
        try quickHandle.close()

        let (profiler, url, handle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 2_000, total: 20_000, time: .seconds(60),
                                                                                                        lookupSpacing: .seconds(60)))
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = try await Self.start(profiler, session, index: 1)
        for client in 0..<12 {
            for index in 0..<1_000 { connection.deliver(Self.line("1700000000.\(String(format: "%06d", index))", "10.0.1.\(client):5000", "\"PING\"")) }
        }
        await RedisToolsTesting.eventually { profiler.status.receivedCount == 12_000 }
        #expect(profiler.status.keptCount == 0, "every line waits for a lookup that hasn’t come")
        await profiler.stop()
        try handle.close()
        #expect(profiler.status.latestSequence == 12_000 && profiler.status.keptCount == RedisProfiler.capacity)
        #expect(Self.logLines(url).count == 12_000)
    }

    @Test("When every group together grows too big, the biggest are shown and a client with a line or two keeps waiting for its lookup")
    func biggestGroupsShownFirst() async throws {
        let calls = LockedValue(0)
        let session = RedisToolsTesting.standalone { command, _, _ in
            guard command.description == "CLIENT LIST" else { return RedisToolsTesting.unscripted(command) }
            let call = calls.withLock { calls -> Int in calls += 1; return calls }
            return .bulk(call == 1 ? Self.known : Self.known + "id=3 addr=10.0.0.3:3000 name=puggledb-pool fd=11\n")
        }
        let (profiler, url, handle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 1_000, total: 1_000, time: .seconds(60),
                                                                                                        lookupSpacing: .milliseconds(300)))
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = try await Self.start(profiler, session)
        connection.deliver(Self.line("1700000000.000001", "10.0.0.3:3000", "\"GET\" \"mine\""))
        for client in 0..<3 {
            for index in 0..<400 { connection.deliver(Self.line("1700000000.\(String(format: "%06d", index))", "10.0.2.\(client):5000", "\"PING\"")) }
        }
        await RedisToolsTesting.eventually { profiler.status.receivedCount == 1_201 }
        #expect(profiler.status.keptCount >= 400, "a big group was shown to make room")
        await RedisToolsTesting.eventually { profiler.status.hiddenCount == 1 }
        #expect(!profiler.lines.contains { $0.arguments.last == Data("mine".utf8) }, "the lone line waited for its lookup, and was PuggleDB’s own")
        await profiler.stop()
        try handle.close()
        #expect(Self.logLines(url).count == 1_200)
    }

    @Test("When a later lookup is refused, the waiting lines and every line after them are shown, with the reason")
    func lookupRefusedLater() async throws {
        let calls = LockedValue(0)
        let session = RedisToolsTesting.standalone { command, _, _ in
            guard command.description == "CLIENT LIST" else { return RedisToolsTesting.unscripted(command) }
            return calls.withLock { calls -> RedisValue in
                calls += 1
                return calls == 1 ? .bulk(Self.known) : RedisToolsFixtures.redis8NoPermClient
            }
        }
        let (profiler, url, handle) = try Self.hidingProfiler(session, limits: RedisProfiler.HoldLimits(perClient: 100, total: 1_000, time: .seconds(60),
                                                                                                        lookupSpacing: .milliseconds(10)))
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = try await Self.start(profiler, session)
        connection.deliver(Self.line("1700000000.000001", "10.0.0.6:6000", "\"GET\" \"unknown\""))
        await RedisToolsTesting.eventually { profiler.status.filterProblem != nil && profiler.status.keptCount == 1 }
        connection.deliver(Self.line("1700000000.000002", "10.0.0.1:1000", "\"GET\" \"mine-now-shown\""))
        await RedisToolsTesting.eventually { profiler.status.keptCount == 2 }
        await profiler.stop()
        try handle.close()
    }

    @Test("When the server won’t list its connections, every line is shown and the reason given")
    func filterUnavailable() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in
            command.description == "CLIENT LIST" ? RedisToolsFixtures.redis8NoPermClient : RedisToolsTesting.unscripted(command)
        }
        let profiler = RedisProfiler(session: session, hidingClientsNamed: "PuggleDB")
        let connection = try await Self.start(profiler, session)
        for line in RedisToolsFixtures.redis8MonitorLines { connection.deliver(line) }
        await RedisToolsTesting.eventually { profiler.status.keptCount == 10 }
        #expect(profiler.status.filterProblem?.contains("NOPERM") == true)
        await profiler.stop()
    }

    @Test("Each line kept goes to the log as text, in a cluster after its node’s address, from a connection to every node")
    func logAndCluster() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-profiler-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        let session = RedisToolsTesting.clusterSession { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session, log: handle)
        let starting = Task { try await profiler.start() }
        await RedisToolsTesting.eventually { session.openedConnections.count == 6 }
        for connection in session.openedConnections {
            await RedisToolsTesting.eventually { connection.sentWithoutReply.contains(Self.monitor) }
            connection.deliver(.simple("OK"))
        }
        try await starting.value
        #expect(Set(session.openedConnections.map(\.node)) == Set(RedisToolsTesting.clusterNodes))
        let replica = try #require(session.openedConnections.first { $0.node == RedisToolsTesting.replica5 })
        replica.deliver(RedisToolsFixtures.redis8MonitorLines[1])
        replica.deliver(RedisToolsFixtures.redis8MonitorLines[2])
        await RedisToolsTesting.eventually { profiler.status.keptCount == 2 }
        #expect(profiler.lines.allSatisfy { $0.node == RedisToolsTesting.replica5 })
        await RedisToolsTesting.eventually {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").count == 2
        }
        await profiler.stop()
        try handle.close()
        let text = try String(contentsOf: url, encoding: .utf8)
        let first = try #require(RedisToolsFixtures.redis8MonitorLines[1].string)
        let second = try #require(RedisToolsFixtures.redis8MonitorLines[2].string)
        #expect(text == "[172.18.0.10:6379] \(first)\n[172.18.0.10:6379] \(second)\n")
        #expect(session.openedConnections.allSatisfy { $0.isClosed })
    }

    @Test("Status updates come at once for a change of state")
    func updates() async throws {
        let session = RedisToolsTesting.standalone { command, _, _ in RedisToolsTesting.unscripted(command) }
        let profiler = RedisProfiler(session: session)
        let updates = profiler.updates()
        var iterator = updates.makeAsyncIterator()
        #expect(await iterator.next()?.state == .ready)
        _ = try await Self.start(profiler, session)
        var sawRunning = false
        while let status = await iterator.next() {
            if status.state == .running {
                sawRunning = true
                break
            }
        }
        #expect(sawRunning)
        await profiler.stop()
    }
}
