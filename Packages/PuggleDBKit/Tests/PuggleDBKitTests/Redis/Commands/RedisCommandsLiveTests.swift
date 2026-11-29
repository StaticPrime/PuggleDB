import Foundation
import Testing
@testable import PuggleDBKit

/// The Workbench runner and the command catalog against real servers.
///
/// `PUGGLEDB_LIVE_REDIS_URI` is a Redis 8 (see `RedisLive`); `PUGGLEDB_LIVE_REDIS_62_URI` a Redis 6.2 and
/// `PUGGLEDB_LIVE_REDIS_72_URI` a Redis 7.2, for their catalogs. With Docker:
///
///     docker run -d --rm --name puggledb-test-commands-8 -p 127.0.0.1:56460:6379 redis:8
///     docker run -d --rm --name puggledb-test-commands-72 -p 127.0.0.1:56461:6379 redis:7.2-alpine
///     docker run -d --rm --name puggledb-test-commands-62 -p 127.0.0.1:56462:6379 redis:6.2-alpine
///
/// and `PUGGLEDB_LIVE_REDIS_URI=redis://127.0.0.1:56460 PUGGLEDB_LIVE_REDIS_72_URI=redis://127.0.0.1:56461
/// PUGGLEDB_LIVE_REDIS_62_URI=redis://127.0.0.1:56462`.
enum RedisCommandsLive {
    static var redis62URI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_62_URI"] }
    static var redis72URI: String? { ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_REDIS_72_URI"] }

    /// A session to a server named by a connection string, read-only when asked.
    static func session(_ uri: String, readOnly: Bool = false, database: Int? = nil) async throws -> any RedisSession {
        var (profile, password) = try RedisConnectionString.parse(uri)
        profile.isReadOnly = readOnly
        if let database { profile.database = database }
        profile.connectTimeoutSeconds = 10
        return try await RedisClientConnector(appVersion: "test").connect(RedisConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password)))
    }
}

@Suite("Live: Redis Workbench", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisWorkbenchLiveTests {
    @Test("Commands run in order as pipelines on the runner’s own connection, in its database")
    func pipelines() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let runner = RedisWorkbenchRunner(session: session, database: database)
            let script = RedisScript("5 INCR counter\nRPUSH list a b c\nLRANGE list 0 -1\nGET counter\nSET bin \"\\xff\\x00\"\nGET bin\nNOSUCHCOMMAND")
            let run = await runner.run(script, options: RedisWorkbenchOptions(batchSize: 3))
            #expect(run.results.prefix(5).map { $0.outcome.reply } == [.integer(1), .integer(2), .integer(3), .integer(4), .integer(5)])
            #expect(run.results[5].outcome.reply == .integer(3))
            #expect(run.results[6].outcome.reply == .array([.bulk("a"), .bulk("b"), .bulk("c")]))
            #expect(run.results[7].outcome.reply == .bulk("5"))
            #expect(run.results[9].outcome.reply == .bulk(Data([0xFF, 0x00])))
            #expect(run.results[9].text(mode: .escaped) == #""\xff\x00""#)
            #expect(run.results[10].outcome.reply?.error?.message.contains("unknown command") == true)
            #expect(run.results.allSatisfy { $0.database == database })
            #expect(run.results.map(\.batchCount) == [3, 3, 3, 3, 3, 3, 3, 3, 3, 2, 2])
            #expect(run.succeeded == 10 && run.failed == 1)
            // The values landed in the runner’s database.
            let stored = try await session.send(RedisCommand("GET", "counter"), database: database)
            #expect(stored == .bulk("5"))
            await runner.close()
        }
    }

    @Test("MULTI and EXEC queue and run on the runner’s connection, across runs")
    func transactions() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let runner = RedisWorkbenchRunner(session: session, database: database)
            let first = await runner.run(RedisScript("MULTI\nSET a 1\nINCR a"))
            #expect(first.results.map { $0.outcome.reply } == [.ok, .simple("QUEUED"), .simple("QUEUED")])
            #expect(runner.isInTransaction)
            let second = await runner.run(RedisScript("INCR a\nEXEC"))
            #expect(second.results[1].outcome.reply == .array([.ok, .integer(2), .integer(3)]))
            #expect(!runner.isInTransaction)
            let stored = try await session.send(RedisCommand("GET", "a"), database: database)
            #expect(stored == .bulk("3"))
            await runner.close()
        }
    }

    @Test("SELECT switches the runner’s connection, each result shows its database, and later runs keep it")
    func select() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            // Starts in database 0 without writing there, then works in the scratch database.
            let runner = RedisWorkbenchRunner(session: session, database: 0)
            let run = await runner.run(RedisScript("SELECT \(database)\nSET picked yes\nCLIENT INFO"))
            #expect(run.results.map(\.database) == [0, database, database])
            #expect(RedisReplyText.format(run.results[2].outcome.reply ?? .null, for: RedisCommand("CLIENT", "INFO")).contains("db=\(database)"))
            #expect(runner.database == database)
            let stored = try await session.send(RedisCommand("GET", "picked"), database: database)
            #expect(stored == .bulk("yes"))
            let next = await runner.run(RedisScript("GET picked"))
            #expect(next.results[0].outcome.reply == .bulk("yes"))
            #expect(next.results[0].prompt == "[db\(database)] > GET picked")
            await runner.close()
        }
    }

    @Test("A blocking command that outlasts the timeout is cut off, and the next command runs on a new connection in the same database")
    func blockingTimeout() async throws {
        try await RedisLive.withScratchDatabase { session, database in
            let runner = RedisWorkbenchRunner(session: session, database: 0)
            let run = await runner.run(RedisScript("SELECT \(database)\nBLPOP nothing-here 0\nSET after timeout"),
                                       options: RedisWorkbenchOptions(batchSize: 1, timeout: .milliseconds(500)))
            guard case .timedOut = run.results[1].outcome else { Issue.record("BLPOP wasn’t cut off: \(run.results[1].outcome)"); return }
            #expect(run.results[2].outcome.reply == .ok)
            #expect(run.results[2].database == database)
            let stored = try await session.send(RedisCommand("GET", "after"), database: database)
            #expect(stored == .bulk("timeout"))
            await runner.close()
        }
    }

    @Test("A blocking command gets its own timeout, longer than the runner’s")
    func blockingOwnTimeout() async throws {
        let session = try await RedisLive.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(RedisScript("BLPOP nothing-at-all 1"), options: RedisWorkbenchOptions(timeout: .milliseconds(200)))
        #expect(run.results[0].outcome.reply == .null)
        #expect(run.results[0].roundTrip >= .milliseconds(900))
        await runner.close()
        await session.disconnect()
    }

    @Test("Cancel stops a waiting command by closing its connection, and the next run opens a new one")
    func cancel() async throws {
        let session = try await RedisLive.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        _ = await runner.run(RedisScript("CLIENT ID"))
        let task = Task { await runner.run(RedisScript("BLPOP nothing-to-pop 0"), options: RedisWorkbenchOptions(timeout: nil)) }
        try await Task.sleep(for: .milliseconds(300))
        await runner.cancel()
        let run = await task.value
        #expect(run.wasCancelled)
        // A cancel that lands before BLPOP is sent leaves no result at all.
        #expect(run.results.allSatisfy { $0.outcome == .cancelled })
        let next = await runner.run(RedisScript("PING"))
        #expect(next.results.first?.outcome.reply == .simple("PONG") || next.results.first?.outcome.reply == .bulk("PONG"))
        await runner.close()
        await session.disconnect()
    }

    @Test("Refused commands aren’t sent, and reports read as lines")
    func refusalsAndReports() async throws {
        let session = try await RedisLive.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(RedisScript("SUBSCRIBE news\nMONITOR\nINFO server\nHELLO"))
        guard case .refused = run.results[0].outcome, case .refused = run.results[1].outcome else { Issue.record("a refused command was sent"); return }
        let info = run.results[2].text(mode: .escaped)
        #expect(info.hasPrefix("# Server\nredis_version:"))
        #expect(run.results[3].outcome.reply?.field("server")?.string == "redis")
        await runner.close()
        await session.disconnect()
    }

    @Test("On a read-only connection only the commands that write are refused")
    func readOnly() async throws {
        let uri = try #require(RedisLive.uri)
        let session = try await RedisCommandsLive.session(uri, readOnly: true)
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(RedisScript("PING\nSET not-allowed 1\nEXISTS not-allowed"), options: RedisWorkbenchOptions(batchSize: 5))
        #expect(run.results[0].outcome.isSuccess)
        guard case .refused = run.results[1].outcome else { Issue.record("SET wasn’t refused: \(run.results[1].outcome)"); return }
        #expect(run.results[2].outcome.reply == .integer(0))
        await runner.close()
        await session.disconnect()
    }

    @Test("A run goes into history and comes back the same")
    func history() async throws {
        let session = try await RedisLive.session()
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(RedisScript("PING\nECHO \"caf\\xc3\\xa9\"\nTIME"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-live-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RedisWorkbenchHistory(directory: directory)
        let entry = try store.add(run, for: session.profile.id)
        #expect(try store.run(entry, for: session.profile.id).results.map(\.outcome) == run.results.map(\.outcome))
        await runner.close()
        await session.disconnect()
    }
}

@Suite("Live: Redis command catalog", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)))
struct RedisCommandCatalogLiveTests {
    @Test("Redis 8’s catalog comes from the server, module commands and their groups included, and completions walk it")
    func redis8() async throws {
        let session = try await RedisLive.session()
        let catalog = try await RedisCommandCatalog.load(from: session, cache: nil)
        #expect(catalog.serverVersion >= RedisVersion(8))
        #expect(catalog.doc(named: "SET")?.source == .server)
        #expect(catalog.doc(named: "HEXPIRE") != nil)
        #expect(catalog.doc(named: "FT.SEARCH")?.group.displayName == "Search")
        #expect(catalog.doc(named: "JSON.GET")?.group.displayName == "JSON")
        #expect(catalog.doc(named: "CLIENT LIST")?.container == "CLIENT")
        #expect(catalog.groups.contains { $0.displayName == "Time Series" })
        let completions = RedisCompletion.completions(in: "SET k v ", cursor: 8, context: RedisCompletionContext(catalog: catalog))
        #expect(completions.items.contains { $0.text == "NX" })
        let dangerous = await RedisCommandTraits.dangerousCommands(using: session.runner(database: 0), server: session.server)
        #expect(dangerous.contains("FLUSHALL") && dangerous.contains("CLIENT KILL"))
        await session.disconnect()
    }

    @Test("Redis 7.2’s catalog comes from COMMAND DOCS in RESP2", .enabled(if: RedisCommandsLive.redis72URI != nil))
    func redis72() async throws {
        let session = try await RedisCommandsLive.session(try #require(RedisCommandsLive.redis72URI))
        let catalog = try await RedisCommandCatalog.load(from: session, cache: nil)
        #expect(catalog.doc(named: "SET")?.source == .server)
        #expect(catalog.doc(named: "HEXPIRE") == nil)
        #expect(catalog.doc(named: "XADD")?.syntax.hasPrefix("XADD key [NOMKSTREAM]") == true)
        await session.disconnect()
    }

    @Test("Redis 6.2’s catalog is COMMAND with PuggleDB’s grammar, and its dangerous commands come from ACL CAT", .enabled(if: RedisCommandsLive.redis62URI != nil))
    func redis62() async throws {
        let session = try await RedisCommandsLive.session(try #require(RedisCommandsLive.redis62URI))
        let catalog = try await RedisCommandCatalog.load(from: session, cache: nil)
        #expect(catalog.serverVersion < RedisVersion(7))
        #expect(catalog.doc(named: "SET")?.source == .builtIn)
        #expect(catalog.doc(named: "CLIENT LIST")?.source == .builtIn)
        #expect(catalog.doc(named: "GETDEL") != nil)
        #expect(catalog.doc(named: "LPUSHX")?.group == .builtIn("list"))
        #expect(catalog.doc(named: "HEXPIRE") == nil)
        let dangerous = await RedisCommandTraits.dangerousCommands(using: session.runner(database: 0), server: session.server)
        #expect(dangerous.contains("FLUSHALL") && dangerous.contains("CONFIG"))
        // The Workbench runs on it too.
        let runner = RedisWorkbenchRunner(session: session, database: 0)
        let run = await runner.run(RedisScript("PING\nECHO hi"))
        #expect(run.results.map { $0.outcome.isSuccess } == [true, true])
        await runner.close()
        await session.disconnect()
    }
}
