import Foundation
import Testing
@testable import PuggleDBKit

/// The Workbench’s runner on scripted servers: real in-order pipelines, results with their database and node,
/// refusals, repeats, SELECT and MULTI, timeouts and Cancel with a new connection after, read-only refusals one
/// command at a time, lost connections, cluster redirects, and whole-server commands on every primary.
@Suite("Redis Workbench runner", .timeLimit(.minutes(1)))
struct RedisWorkbenchRunnerTests {
    /// A server that answers OK to SET, the key’s name to GET, counts INCRs, and errors for anything named ERR.
    private static func session(hanging: Set<String> = [], readOnly: Set<String> = [], losing: Set<String> = [],
                                opensFail: Bool = false) -> RedisWorkbenchTestSession {
        let counter = LockedValue(0)
        return RedisWorkbenchTestSession(hanging: hanging, readOnlyRefuses: readOnly, losing: losing, opensFail: opensFail) { command, database, _ in
            switch command.name {
            case "SET", "SELECT", "MULTI", "WATCH": return command.name == "MULTI" ? .ok : .ok
            case "GET": return .bulk(String(decoding: command.arguments[1], as: UTF8.self) + "@\(database)")
            case "INCR": return .integer(Int64(counter.withLock { value -> Int in value += 1; return value }))
            case "ERR": return .error(RedisError(message: "ERR asked for it"))
            case "PING": return .simple("PONG")
            default: return .error(RedisError(message: "ERR unknown command '\(command.name)'"))
            }
        }
    }

    private func script(_ text: String) -> RedisScript { RedisScript(text) }

    @Test("Commands go in order as pipelines of the batch size, each result saying how many shared its round trip: catches a batch’s commands running out of order")
    func pipelines() async {
        let session = Self.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("SET a 1\nGET a\nINCR c\nGET b\nPING"), options: RedisWorkbenchOptions(batchSize: 2))
        #expect(session.sentLines == ["SET a 1", "GET a", "INCR c", "GET b", "PING"])
        #expect(run.results.map(\.batchCount) == [2, 2, 2, 2, 1])
        #expect(run.results.map { $0.outcome.reply } == [.ok, .bulk("a@0"), .integer(1), .bulk("b@0"), .simple("PONG")])
        #expect(run.results.map(\.id) == [0, 1, 2, 3, 4])
        #expect(run.results.allSatisfy { $0.node == RedisNode(host: "127.0.0.1", port: 6379) })
        #expect(run.commandCount == 5 && run.succeeded == 5 && run.failed == 0)
        #expect(session.openedConnections.count == 1)
        #expect(session.openedConnections[0].connectionName == "puggledb-workbench")
        #expect(run.summary == "5 commands: 5 succeeded, 0 failed")
    }

    @Test("A batch size of 0 or 1 sends commands one at a time: catches the setting ignored")
    func oneAtATime() async {
        for size in [0, 1] {
            let runner = RedisWorkbenchRunner(session: Self.session(), database: 0)
            let run = await runner.run(script("PING\nPING\nPING"), options: RedisWorkbenchOptions(batchSize: size))
            #expect(run.results.map(\.batchCount) == [1, 1, 1])
        }
        // The script’s own parameters line wins over the options.
        let runner = RedisWorkbenchRunner(session: Self.session(), database: 0)
        let run = await runner.run(script("[pipeline=3]\nPING\nPING\nPING"), options: RedisWorkbenchOptions(batchSize: 1))
        #expect(run.results.map(\.batchCount) == [3, 3, 3])
    }

    @Test("Error replies are results that failed, without stopping the run: catches one WRONGTYPE losing the replies after it")
    func errorReplies() async {
        let runner = RedisWorkbenchRunner(session: Self.session(), database: 0)
        let run = await runner.run(script("PING\nERR\nPING"))
        #expect(run.results[1].outcome == .reply(.error(RedisError(message: "ERR asked for it"))))
        #expect(run.results[1].outcome.problem == "ERR asked for it")
        #expect(run.results[2].outcome.isSuccess)
        #expect(run.succeeded == 2 && run.failed == 1)
        #expect(run.results[1].text(mode: .escaped) == "(error) ERR asked for it")
    }

    @Test("Refused and unreadable commands aren’t sent, and the commands around them keep their order: catches SUBSCRIBE sent, or a later command sent first")
    func refusals() async {
        let session = Self.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("SET a 1\nSUBSCRIBE news\nGET \"open\nMONITOR\nGET a\nHELLO 3\nHELLO 2"), options: RedisWorkbenchOptions(batchSize: 10))
        #expect(session.sentLines == ["SET a 1", "GET a", "HELLO 2"])
        guard case .refused(let subscribe) = run.results[1].outcome else { Issue.record("SUBSCRIBE was sent"); return }
        #expect(subscribe.contains("Pub/Sub"))
        guard case .refused(let quote) = run.results[2].outcome else { Issue.record("an unreadable command was sent"); return }
        #expect(quote == RedisCommandLineError.unbalancedQuotes.errorDescription)
        guard case .refused(let monitor) = run.results[3].outcome else { Issue.record("MONITOR was sent"); return }
        #expect(monitor.contains("Profiler"))
        #expect(run.results[4].outcome.reply == .bulk("a@0"))
        guard case .refused = run.results[5].outcome else { Issue.record("HELLO 3 was sent on a RESP2 connection"); return }
        #expect(run.results.map(\.lines) == [1...1, 2...2, 3...3, 4...4, 5...5, 6...6, 7...7])
    }

    @Test("A repeat count sends the command that many times, each with a result: catches 5 INCR counter sent once")
    func repeats() async {
        let session = Self.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("3 INCR c\nGET c"), options: RedisWorkbenchOptions(batchSize: 2))
        #expect(session.sentLines == ["INCR c", "INCR c", "INCR c", "GET c"])
        #expect(run.results.map { $0.outcome.reply } == [.integer(1), .integer(2), .integer(3), .bulk("c@0")])
        #expect(run.results.map(\.commandID) == [0, 0, 0, 1])
        #expect(run.commandCount == 4)
    }

    @Test("SELECT switches the runner’s database, which each later result shows and the next run keeps: catches cards that show the wrong database")
    func select() async {
        let session = Self.session()
        let runner = RedisWorkbenchRunner(session: session, database: 1)
        let run = await runner.run(script("GET a\nSELECT 4\nGET a\nSELECT x\nGET b"), options: RedisWorkbenchOptions(batchSize: 10))
        #expect(run.results.map(\.database) == [1, 1, 4, 4, 4])
        #expect(run.results[2].outcome.reply == .bulk("a@4"))
        #expect(run.results[2].prompt == "[db4] > GET a")
        #expect(runner.database == 4)
        #expect(run.database == 4)
        let next = await runner.run(script("GET c"))
        #expect(next.results[0].database == 4)
        #expect(next.results[0].outcome.reply == .bulk("c@4"))
        let zero = await RedisWorkbenchRunner(session: Self.session(), database: 0).run(script("GET a"))
        #expect(zero.results[0].prompt == "> GET a")
    }

    @Test("MULTI and EXEC run in order on the runner’s own connection, and the runner knows a transaction is open: catches queued commands sent elsewhere")
    func transactions() async {
        let session = RedisWorkbenchTestSession { command, _, _ in
            switch command.name {
            case "MULTI": .ok
            case "EXEC": .array([.ok, .integer(1)])
            default: .simple("QUEUED")
            }
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let open = await runner.run(script("MULTI\nSET a 1"))
        #expect(runner.isInTransaction)
        #expect(open.results[1].outcome.reply == .simple("QUEUED"))
        let close = await runner.run(script("INCR b\nEXEC"))
        #expect(!runner.isInTransaction)
        #expect(close.results[1].outcome.reply == .array([.ok, .integer(1)]))
        #expect(session.sentLines == ["MULTI", "SET a 1", "INCR b", "EXEC"])
        #expect(Set(session.sent.map(\.connection)) == [0])
    }

    @Test("A command that takes too long times out, closing the connection; the run goes on with a new one in the same database: catches a stuck BLPOP freezing the Workbench")
    func timeouts() async {
        let session = Self.session(hanging: ["BLPOP"])
        let runner = RedisWorkbenchRunner(session: session, database: 2)
        let run = await runner.run(script("SELECT 5\nBLPOP list 0\nGET a"), options: RedisWorkbenchOptions(batchSize: 1, timeout: .milliseconds(200)))
        guard case .timedOut(let message) = run.results[1].outcome else { Issue.record("BLPOP didn’t time out"); return }
        #expect(message.contains("200 milliseconds"))
        #expect(message.contains("may or may not have run"))
        #expect(run.results[2].outcome.reply == .bulk("a@5"))
        #expect(session.openedConnections.count == 2)
        #expect(session.openedConnections[0].isClosed)
        #expect(await session.openedConnections[1].database == 5)
        #expect(run.failed == 1 && !run.wasCancelled)
    }

    @Test("A blocking command gets its own timeout and a little more before the runner gives up: catches BLPOP list 1 cut off by a shorter Workbench timeout")
    func blockingTimeout() async {
        let session = RedisWorkbenchTestSession { command, _, _ in
            if command.name == "BLPOP" {
                try? await Task.sleep(for: .milliseconds(300))
                return .null
            }
            return .ok
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("BLPOP list 1"), options: RedisWorkbenchOptions(timeout: .milliseconds(100)))
        #expect(run.results[0].outcome == .reply(.null))
        #expect(run.results[0].roundTrip >= .milliseconds(300))
    }

    /// Waits until a command has been sent (and so is waiting, for a hanging one).
    private func waitUntilSent(_ line: String, to session: RedisWorkbenchTestSession) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(20)
        while !session.sentLines.contains(line), clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.sentLines.contains(line))
    }

    @Test("Cancel closes the connection, ends the run with the waiting command cancelled, and the next run opens a new connection: catches Cancel that leaves the Workbench stuck")
    func cancel() async throws {
        let session = Self.session(hanging: ["BLPOP"])
        let runner = RedisWorkbenchRunner(session: session, database: 3)
        let task = Task { await runner.run(script("PING\nBLPOP list 0\nGET a"), options: RedisWorkbenchOptions(batchSize: 1, timeout: nil)) }
        try await waitUntilSent("BLPOP list 0", to: session)
        await runner.cancel()
        let run = await task.value
        #expect(run.wasCancelled)
        try #require(run.results.count == 2)
        #expect(run.results[1].outcome == .cancelled)
        #expect(!session.sentLines.contains("GET a"))
        #expect(session.openedConnections[0].isClosed)
        #expect(run.summary == "2 commands: 1 succeeded, 1 failed; the run was cancelled")
        let next = await runner.run(script("GET a"))
        #expect(next.results[0].outcome.reply == .bulk("a@3"))
        #expect(!next.wasCancelled)
        #expect(session.openedConnections.count == 2)
    }

    @Test("A cancel between batches sends nothing more, not even commands already gathered: catches commands sent after Cancel")
    func cancelBetweenBatches() async throws {
        let session = RedisWorkbenchTestSession { _, _, _ in
            try? await Task.sleep(for: .milliseconds(20))
            return .simple("PONG")
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let task = Task { await runner.run(script("100 PING"), options: RedisWorkbenchOptions(batchSize: 1)) }
        try await waitUntilSent("PING", to: session)
        await runner.cancel()
        let run = await task.value
        #expect(run.wasCancelled)
        let sent = session.sentLines.count
        #expect(sent < 100)
        try await Task.sleep(for: .milliseconds(100))
        #expect(session.sentLines.count == sent)
        #expect(run.results.count <= sent)
    }

    @Test("Cancelling the task running the commands works like Cancel: catches a closed window leaving a command waiting forever")
    func taskCancellation() async throws {
        let session = Self.session(hanging: ["BLPOP"])
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let task = Task { await runner.run(script("BLPOP list 0\nGET a"), options: RedisWorkbenchOptions(timeout: nil)) }
        try await waitUntilSent("BLPOP list 0", to: session)
        task.cancel()
        let run = await task.value
        #expect(run.wasCancelled)
        #expect(run.results.first?.outcome == .cancelled)
        #expect(session.openedConnections[0].isClosed)
    }

    @Test("Silent mode keeps only the failures, counting everything: catches a silent run that shows every success")
    func silent() async {
        let runner = RedisWorkbenchRunner(session: Self.session(), database: 0)
        let run = await runner.run(script("[results=silent]\nPING\nERR\nPING\nERR"))
        #expect(run.resultsMode == .silent)
        #expect(run.results.map(\.text) == ["ERR", "ERR"])
        #expect(run.results.map(\.id) == [1, 3])
        #expect(run.commandCount == 4 && run.succeeded == 2 && run.failed == 2)
    }

    @Test("A group card’s transcript shows each command as a prompt and its reply, in the chosen mode: catches group results missing their commands")
    func group() async {
        let session = RedisWorkbenchTestSession { command, _, _ in
            command.name == "GET" ? .bulk(Data("café".utf8)) : .ok
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("SELECT 2\nGET k"), options: RedisWorkbenchOptions(resultsMode: .group))
        #expect(run.transcript() == "> SELECT 2\nOK\n\n[db2] > GET k\n\"caf\\xc3\\xa9\"")
        #expect(run.transcript(mode: .raw) == "> SELECT 2\nOK\n\n[db2] > GET k\n\"café\"")
    }

    @Test("On a read-only connection only the commands that write are refused, not the whole pipeline: catches one SET refusing its batch’s reads")
    func readOnly() async {
        let session = Self.session(readOnly: ["SET"])
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("GET a\nSET a 1\nGET b"), options: RedisWorkbenchOptions(batchSize: 5))
        #expect(run.results[0].outcome.reply == .bulk("a@0"))
        guard case .refused(let message) = run.results[1].outcome else { Issue.record("SET wasn’t refused"); return }
        #expect(message == DatabaseError.readOnly.errorDescription)
        #expect(run.results[2].outcome.reply == .bulk("b@0"))
        #expect(session.sentLines == ["GET a", "GET b"])
    }

    @Test("A lost connection fails the batch and skips the rest of the run with a sentence: catches every later command waiting for a connect timeout")
    func lostConnection() async {
        let session = Self.session(losing: ["DEBUG"])
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("PING\nDEBUG RELOAD\nPING\nPING"), options: RedisWorkbenchOptions(batchSize: 1))
        guard case .failed(let failure) = run.results[1].outcome else { Issue.record("the lost connection wasn’t reported"); return }
        #expect(failure.contains("was lost"))
        guard case .skipped(let skipped) = run.results[2].outcome else { Issue.record("the run went on"); return }
        #expect(skipped.hasPrefix("Not sent, because the connection failed"))
        #expect(run.results.count == 4)
        #expect(session.sentLines == ["PING", "DEBUG RELOAD"])
        // The next run opens a new connection.
        let next = await runner.run(script("PING"))
        #expect(next.results[0].outcome.reply == .simple("PONG"))
    }

    @Test("A connection that can’t open fails every command with the reason: catches a run that silently does nothing")
    func cantOpen() async {
        let runner = RedisWorkbenchRunner(session: Self.session(opensFail: true), database: 0)
        let run = await runner.run(script("PING\nPING"), options: RedisWorkbenchOptions(batchSize: 1))
        guard case .failed(let message) = run.results[0].outcome else { Issue.record("no failure"); return }
        #expect(message.contains("Couldn’t connect"))
        guard case .skipped = run.results[1].outcome else { Issue.record("the second command wasn’t skipped"); return }
    }

    @Test("Results arrive through progress as they come, in order: catches cards appearing only when everything is done")
    func progress() async {
        let seen = LockedValue<[Int]>([])
        let runner = RedisWorkbenchRunner(session: Self.session(), database: 0)
        _ = await runner.run(script("PING\nPING\nPING"), options: RedisWorkbenchOptions(batchSize: 1)) { result in
            seen.withLock { $0.append(result.id) }
        }
        #expect(seen.value == [0, 1, 2])
    }

    @Test("Runs on one runner take turns rather than mixing their commands: catches two Run clicks interleaving")
    func turns() async {
        let session = RedisWorkbenchTestSession { command, _, _ in
            try? await Task.sleep(for: .milliseconds(5))
            return .bulk(String(decoding: command.arguments.last ?? Data(), as: UTF8.self))
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        async let first = runner.run(script("ECHO a1\nECHO a2\nECHO a3"), options: RedisWorkbenchOptions(batchSize: 1))
        async let second = runner.run(script("ECHO b1\nECHO b2\nECHO b3"), options: RedisWorkbenchOptions(batchSize: 1))
        _ = await (first, second)
        let lines = session.sentLines
        let firstA = lines.firstIndex(of: "ECHO a1")!, lastA = lines.firstIndex(of: "ECHO a3")!
        let firstB = lines.firstIndex(of: "ECHO b1")!, lastB = lines.firstIndex(of: "ECHO b3")!
        #expect(lastA < firstB || lastB < firstA)
    }

    // MARK: Clusters

    private static let nodeA = RedisNode(host: "10.0.0.1", port: 7000, nodeID: "a", slots: [0...5460])
    private static let nodeB = RedisNode(host: "10.0.0.2", port: 7001, nodeID: "b", slots: [5461...10922])
    private static let nodeC = RedisNode(host: "10.0.0.3", port: 7002, nodeID: "c", slots: [10923...16383])

    @Test("In a cluster a command for another node’s key follows MOVED and ASK to that node, on a connection of its own there: catches MOVED errors shown instead of the value")
    func redirects() async {
        let session = RedisWorkbenchTestSession(nodes: [Self.nodeA, Self.nodeB, Self.nodeC]) { command, _, node in
            switch (command.name, node?.port) {
            case ("GET", 7000): .error(RedisError(message: "MOVED 12182 10.0.0.3:7002"))
            case ("GET", 7002): .bulk("from C")
            case ("SET", 7000): .error(RedisError(message: "ASK 5798 10.0.0.2:7001"))
            case ("ASKING", 7001): .ok
            case ("SET", 7001): .ok
            default: .simple("PONG")
            }
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("GET foo\nSET bar 1\nPING"), options: RedisWorkbenchOptions(batchSize: 3))
        #expect(run.results[0].outcome.reply == .bulk("from C"))
        #expect(run.results[0].node?.port == 7002)
        #expect(run.results[1].outcome.reply == .ok)
        #expect(run.results[1].node?.port == 7001)
        #expect(run.results[2].node?.port == 7000)
        let onB = session.sent.filter { $0.node?.port == 7001 }.map(\.command.description)
        #expect(onB == ["ASKING", "SET bar 1"])
        #expect(session.openedConnections.map(\.node.port) == [7000, 7002, 7001])
    }

    @Test("Redirects stop after three hops, showing the last reply: catches a redirect loop hanging the run")
    func redirectLimit() async {
        let session = RedisWorkbenchTestSession(nodes: [Self.nodeA, Self.nodeB, Self.nodeC]) { _, _, node in
            .error(RedisError(message: node?.port == 7000 ? "MOVED 1 10.0.0.2:7001" : "MOVED 1 10.0.0.1:7000"))
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("GET loop"))
        #expect(run.results[0].outcome.reply?.error?.code == "MOVED")
        #expect(session.sentLines.count == 1 + RedisWorkbenchRunner.maximumRedirects)
    }

    @Test("Whole-server commands run on every primary when asked, with a reply from each; otherwise on the runner’s node: catches DBSIZE counting one node of a cluster")
    func everyPrimary() async {
        let replica = RedisNode(host: "10.0.0.9", port: 7009, role: .replica, nodeID: "r", primaryID: "a")
        let session = RedisWorkbenchTestSession(nodes: [Self.nodeA, Self.nodeB, Self.nodeC, replica]) { command, _, node in
            command.name == "DBSIZE" ? .integer(Int64(node?.port ?? 0) - 7000 + 10) : .ok
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("DBSIZE\nSET a 1"), options: RedisWorkbenchOptions(runsOnEveryPrimary: true))
        let result = run.results[0]
        #expect(result.nodeResults.map(\.node.port) == [7000, 7001, 7002])
        #expect(result.nodeResults.map { $0.outcome.reply } == [.integer(10), .integer(11), .integer(12)])
        #expect(result.outcome.reply == .map([
            RedisPair(key: .bulk("10.0.0.1:7000"), value: .integer(10)),
            RedisPair(key: .bulk("10.0.0.2:7001"), value: .integer(11)),
            RedisPair(key: .bulk("10.0.0.3:7002"), value: .integer(12)),
        ]))
        #expect(result.text(mode: .escaped) == "1# \"10.0.0.1:7000\" => (integer) 10\n2# \"10.0.0.2:7001\" => (integer) 11\n3# \"10.0.0.3:7002\" => (integer) 12")
        #expect(session.sent.filter { $0.command.name == "DBSIZE" }.allSatisfy { $0.connection == nil })
        #expect(run.results[1].outcome.reply == .ok)

        let single = await RedisWorkbenchRunner(session: session, database: 0).run(script("DBSIZE"))
        #expect(single.results[0].nodeResults.isEmpty)
        #expect(single.results[0].outcome.reply == .integer(10))
    }

    @Test("A primary that fails makes the whole-server command count as failed, showing the others’ replies: catches a partial answer passed off as complete")
    func everyPrimaryFailure() async {
        let session = RedisWorkbenchTestSession(nodes: [Self.nodeA, Self.nodeB]) { _, _, node in
            node?.port == 7001 ? .error(RedisError(message: "LOADING Redis is loading the dataset in memory")) : .integer(1)
        }
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(script("DBSIZE"), options: RedisWorkbenchOptions(runsOnEveryPrimary: true))
        #expect(run.failed == 1)
        #expect(run.results[0].nodeResults[1].outcome.reply?.error?.code == "LOADING")
    }

    @Test("A node’s address reads back from MOVED’s host:port, IPv6 included")
    func addresses() {
        #expect(RedisWorkbenchRunner.node(address: "10.0.0.1:7000") == RedisNode(host: "10.0.0.1", port: 7000))
        #expect(RedisWorkbenchRunner.node(address: "[::1]:6380") == RedisNode(host: "::1", port: 6380))
        #expect(RedisWorkbenchRunner.node(address: "::1:6380") == RedisNode(host: "::1", port: 6380))
    }
}
