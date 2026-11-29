import Foundation
import Testing
@testable import PuggleDBKit

/// The Workbench’s history on disk: the newest 30 runs per connection, results read only when opened, every reply
/// kind kept exactly, results over 1 MB replaced by a marker, and clearing and deleting a connection’s history; and
/// the CLI’s prompt, hints, Tab names and history.
@Suite("Redis Workbench history and CLI", .timeLimit(.minutes(1)))
struct RedisWorkbenchHistoryTests {
    private static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-workbench-\(UUID().uuidString)", isDirectory: true)
    }

    private static func run(_ results: [RedisWorkbenchResult], script: String = "PING", database: Int = 0) -> RedisWorkbenchRun {
        RedisWorkbenchRun(script: script, resultsMode: .separate, replyMode: .raw, results: results, commandCount: results.count,
                          succeeded: results.filter { $0.outcome.isSuccess }.count, failed: results.filter { !$0.outcome.isSuccess }.count,
                          startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: .milliseconds(12), wasCancelled: false, database: database)
    }

    private static func result(_ outcome: RedisWorkbenchOutcome, id: Int = 0, text: String = "PING", arguments: [Data] = [Data("PING".utf8)],
                               nodeResults: [RedisWorkbenchNodeResult] = []) -> RedisWorkbenchResult {
        RedisWorkbenchResult(id: id, commandID: id, text: text, arguments: arguments, outcome: outcome, executedAt: Date(timeIntervalSince1970: 1_800_000_001),
                             roundTrip: .microseconds(1500), batchCount: 2, node: RedisNode(host: "::1", port: 6380, role: .replica, nodeID: "n1"),
                             database: 3, nodeResults: nodeResults, lines: 2...4)
    }

    @Test("A run comes back with every kind of reply exactly, bytes and big integers included: catches history that rounds integers or garbles binary values")
    func roundTrip() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = RedisWorkbenchHistory(directory: directory)
        let connection = RedisProfile.ID(UUID())
        let reply = RedisValue.array([
            .simple("OK"), .error(RedisError(message: "WRONGTYPE nope")), .integer(Int64.max), .integer(Int64.min), .bulk(Data([0x00, 0xFF, 0x41])),
            .bulk("café"), .null, .double(1.25), .double(.infinity), .double(-.infinity), .boolean(true), .bigNumber("18446744073709551616"),
            .verbatim(format: "txt", text: "lines\nhere"), .map([RedisPair(key: .bulk("k"), value: .set([.integer(1)]))]), .push([.bulk("message")]),
        ])
        let original = Self.run([
            Self.result(.reply(reply), arguments: [Data("SET".utf8), Data([0xC3, 0x28])]),
            Self.result(.timedOut("No reply came."), id: 1),
            Self.result(.refused("Not sent."), id: 2),
            Self.result(.cancelled, id: 3),
            Self.result(.skipped("Skipped."), id: 4),
            Self.result(.failed("Lost."), id: 5),
            Self.result(.reply(.integer(1)), id: 6, nodeResults: [RedisWorkbenchNodeResult(node: RedisNode(host: "10.0.0.1", port: 7000), outcome: .reply(.integer(1)),
                                                                                            roundTrip: .milliseconds(1))]),
        ])
        let entry = try history.add(original, for: connection)
        let read = try history.run(entry, for: connection)
        #expect(read.results == original.results)
        #expect(read.id == original.id)
        #expect(read.replyMode == .raw)
        #expect(read.duration == .milliseconds(12))
        #expect(read.startedAt == original.startedAt)
        // A new history on the same folder reads the files back.
        let reopened = RedisWorkbenchHistory(directory: directory)
        let entries = try reopened.entries(for: connection)
        #expect(entries == [entry])
        #expect(try reopened.run(entries[0], for: connection).results == original.results)
    }

    @Test("Only the newest 30 runs are kept, newest first, and the oldest runs’ result files go with them: catches history growing without end")
    func limit() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = RedisWorkbenchHistory(directory: directory)
        let connection = RedisProfile.ID(UUID())
        var ids: [UUID] = []
        for index in 0..<33 {
            let entry = try history.add(Self.run([Self.result(.reply(.integer(Int64(index))))], script: "INCR n\(index)"), for: connection)
            ids.append(entry.id)
        }
        let entries = try history.entries(for: connection)
        #expect(entries.count == RedisWorkbenchHistory.maximumEntries)
        #expect(entries.first?.script == "INCR n32")
        #expect(entries.last?.script == "INCR n3")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(connection.rawValue.uuidString).path)
        #expect(files.count == RedisWorkbenchHistory.maximumEntries + 1)
        #expect(!files.contains(ids[0].uuidString + ".json"))
    }

    @Test("A result over 1 MB isn’t kept, and a marker says so; smaller ones are: catches one huge reply bloating history")
    func tooLarge() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = RedisWorkbenchHistory(directory: directory)
        let connection = RedisProfile.ID(UUID())
        let huge = RedisValue.bulk(Data(repeating: 0x61, count: 1_100_000))
        let entry = try history.add(Self.run([Self.result(.reply(huge)), Self.result(.reply(.bulk("small")), id: 1)]), for: connection)
        let read = try history.run(entry, for: connection)
        guard case .notStored(let message) = read.results[0].outcome else { Issue.record("the huge result was kept"); return }
        #expect(message.contains("more than the 1 MB history keeps"))
        #expect(read.results[0].outcome.isSuccess)
        #expect(read.results[0].text(mode: .escaped) == message)
        #expect(read.results[1].outcome == .reply(.bulk("small")))
    }

    @Test("Entries list their commands once per script line, with counts and the summary: catches a repeat count listed five times")
    func entries() throws {
        let run = Self.run([Self.result(.reply(.integer(1)), id: 0, text: "INCR c"), Self.result(.reply(.integer(2)), id: 1, text: "INCR c"),
                            Self.result(.reply(.error(RedisError(message: "ERR x"))), id: 2, text: "BAD")])
        var repeated = run
        repeated.results[1].commandID = 0
        repeated.results[2].commandID = 1
        let entry = RedisWorkbenchHistoryEntry(repeated)
        #expect(entry.commands == ["INCR c", "BAD"])
        #expect(entry.summary == "3 commands: 2 succeeded, 1 failed")
        #expect(entry.database == 0)
        // A silent run with no failures lists its script’s commands.
        let silent = RedisWorkbenchRun(script: "PING\nECHO a", resultsMode: .silent, replyMode: .escaped, results: [], commandCount: 2, succeeded: 2,
                                       failed: 0, startedAt: Date(), duration: .zero, wasCancelled: false, database: 0)
        #expect(RedisWorkbenchHistoryEntry(silent).commands == ["PING", "ECHO a"])
    }

    @Test("Runs are removed one at a time, cleared per connection, and deleted with the connection, leaving others alone: catches Clear Results wiping every connection")
    func removing() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = RedisWorkbenchHistory(directory: directory)
        let mine = RedisProfile.ID(UUID()), other = RedisProfile.ID(UUID())
        let first = try history.add(Self.run([Self.result(.reply(.ok))]), for: mine)
        let second = try history.add(Self.run([Self.result(.reply(.ok))]), for: mine)
        try history.add(Self.run([Self.result(.reply(.ok))]), for: other)
        try history.remove(first.id, for: mine)
        #expect(try history.entries(for: mine).map(\.id) == [second.id])
        try history.clear(mine)
        #expect(try history.entries(for: mine).isEmpty)
        #expect(try RedisWorkbenchHistory(directory: directory).entries(for: mine).isEmpty)
        #expect(try history.entries(for: other).count == 1)
        try history.deleteHistory(of: other)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(other.rawValue.uuidString).path))
        #expect(try RedisWorkbenchHistory(directory: directory).entries(for: other).isEmpty)
    }

    @Test("A run from the runner goes into history and comes back the same: catches results that can’t be saved")
    func fromRunner() async throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = RedisWorkbenchTestSession { command, _, _ in command.name == "GET" ? .bulk(Data([0xFF])) : .ok }
        let run = await RedisWorkbenchRunner(session: session, database: 0).run(RedisScript("SET a 1\nGET a\nSUBSCRIBE x"))
        let history = RedisWorkbenchHistory(directory: directory)
        let connection = RedisProfile.ID(UUID())
        let entry = try history.add(run, for: connection)
        #expect(try history.run(entry, for: connection) == run)
    }

    // MARK: The CLI

    @Test("A typed line is nothing, clear, or commands: catches clear sent to the server, or CLEAR not sent")
    func interpret() {
        #expect(RedisCLI.interpret("   ") == .empty)
        #expect(RedisCLI.interpret(" clear ") == .clear)
        guard case .script(let script) = RedisCLI.interpret("CLEAR") else { Issue.record("CLEAR wasn’t sent"); return }
        #expect(script.commands.first?.name == "CLEAR")
        guard case .script(let repeated) = RedisCLI.interpret("3 PING") else { Issue.record("no commands"); return }
        #expect(repeated.commands.first?.repeatCount == 3)
    }

    @Test("The prompt shows the database once it isn’t 0, and commands are echoed after it")
    func prompt() {
        #expect(RedisCLI.prompt(database: 0) == "> ")
        #expect(RedisCLI.prompt(database: 2) == "[db2] > ")
        #expect(RedisCLI.echo("  GET a ", database: 2) == "[db2] > GET a")
        let result = RedisWorkbenchResult(id: 0, commandID: 0, text: "GET a", arguments: [Data("GET".utf8), Data("a".utf8)], outcome: .reply(.null))
        #expect(RedisCLI.output(for: result) == "(nil)\n")
    }

    @Test("The gray hint shows the arguments still to type, spaced after the line: catches the hint running into the typed text")
    func hint() {
        let catalog = RedisCommandCatalogFixtures.redis8
        #expect(RedisCLI.hint(for: "SET", catalog: catalog) == nil)
        #expect(RedisCLI.hint(for: "SET ", catalog: catalog)?.hasPrefix("key value [NX") == true)
        #expect(RedisCLI.hint(for: "SET k", catalog: catalog)?.hasPrefix(" value [NX") == true)
        #expect(RedisCLI.hint(for: "GET k ", catalog: catalog) == nil)
        #expect(RedisCLI.hint(for: "NOSUCH ", catalog: catalog) == nil)
    }

    @Test("Tab cycles from the typed text through matching command names, two-word ones included: catches Tab completing arguments")
    func tab() {
        let catalog = RedisCommandCatalogFixtures.redis8
        let names = RedisCLI.tabCompletions(for: "client li", catalog: catalog)
        #expect(names == ["client li", "CLIENT LIST"])
        #expect(RedisCLI.tabCompletions(for: "get", catalog: catalog).prefix(3) == ["get", "GET", "GETBIT"])
        #expect(RedisCLI.tabCompletions(for: "set a b", catalog: catalog).isEmpty)
        #expect(RedisCLI.tabCompletions(for: "zzz", catalog: catalog).isEmpty)
    }

    @Test("CLI history keeps typed lines per connection, skipping blanks and repeats, up to 500, on disk: catches history shared between connections")
    func cliHistory() {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = RedisCLIHistory(directory: directory)
        let mine = RedisProfile.ID(UUID()), other = RedisProfile.ID(UUID())
        for line in ["GET a", "GET a", "  ", " SET a 1 ", "GET a"] { history.add(line, for: mine) }
        history.add("PING", for: other)
        #expect(history.lines(for: mine) == ["GET a", "SET a 1", "GET a"])
        #expect(RedisCLIHistory(directory: directory).lines(for: mine) == ["GET a", "SET a 1", "GET a"])
        #expect(history.lines(for: other) == ["PING"])
        for index in 0..<510 { history.add("ECHO \(index)", for: mine) }
        #expect(history.lines(for: mine).count == RedisCLIHistory.maximumLines)
        #expect(history.lines(for: mine).last == "ECHO 509")
        history.deleteHistory(of: mine)
        #expect(RedisCLIHistory(directory: directory).lines(for: mine).isEmpty)
        #expect(RedisCLIHistory().lines(for: mine).isEmpty)
    }

    @Test("↑ walks to older lines and ↓ back, ending on what was being typed: catches the draft lost after looking back")
    func cursor() {
        var cursor = RedisCLIHistoryCursor(lines: ["one", "two", "three"])
        #expect(cursor.newer() == nil)
        #expect(cursor.older(typing: "draft") == "three")
        #expect(cursor.older(typing: "ignored") == "two")
        #expect(cursor.older(typing: "") == "one")
        #expect(cursor.older(typing: "") == nil)
        #expect(cursor.newer() == "two")
        #expect(cursor.newer() == "three")
        #expect(cursor.newer() == "draft")
        #expect(cursor.newer() == nil)
        var empty = RedisCLIHistoryCursor(lines: [])
        #expect(empty.older(typing: "x") == nil)
    }
}
