import Foundation
import Testing
@testable import PuggleDBKit

/// Redis tasks: kept in the tasks’ file, summed up in a line, and run through the Redis sessions the runner gets.
@Suite("Redis tasks", .timeLimit(.minutes(1)))
struct RedisTaskTests {
    private static let cache = TaskTest.id("cache")
    private static let archive = TaskTest.id("archive")

    /// Hands out Redis sessions by connection, one per connection, as the app does; a connection it doesn’t have was
    /// deleted.
    private final class Book: Sendable {
        let sessions: [ConnectionProfile.ID: ScriptedRedisSession]
        let asked = LockedValue<[ConnectionProfile.ID]>([])

        init(_ servers: [ConnectionProfile.ID: FakeRedis]) {
            sessions = servers.mapValues { $0.session(name: "Pug Cache") }
        }

        var runner: TaskRunner {
            TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, redisSessions: { [self] id in
                asked.withLock { $0.append(id) }
                guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
                return session
            }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        }
    }

    private func task(_ job: TaskDefinition.Job) -> TaskDefinition {
        TaskDefinition(name: "Task", job: job)
    }

    // MARK: Saving

    @Test("Every Redis job reads back from the tasks' file as it was saved, binary patterns and prefixes too: catches a filter's bytes lost")
    func coding() throws {
        let file = try TaskTest.storedLocation("/Exports/keys.jsonl", isFolder: false)
        let folder = try TaskTest.storedLocation("/Exports", isFolder: true)
        let binary = Data([0x00, 0xFF, 0x41])
        let jobs: [TaskDefinition.Job] = [
            .redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(database: 3, pattern: "user:*", types: [.hash, .json]),
                                         format: .jsonLines(includesStreamGroups: true), destination: file, datesFileNames: true)),
            .redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(patternBytes: binary, keys: [RedisKey(binary), RedisKey("plain")]),
                                         format: .commands(replacesKeys: false, includesStreamGroups: false), destination: folder)),
            .redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(), format: .keyList(CSVExportOptions(fields: ["key", "ttl"], delimiter: ";"),
                                                                                                                includesMemory: false), destination: file)),
            .redisImport(RedisImportTask(connectionID: Self.cache, source: file, format: .jsonLines, database: 2, existing: .stop, keepsTTLs: false,
                                         rename: RedisTransferKeyRename(removingBytes: binary, addingBytes: Data("new:".utf8)))),
            .redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.archive, filter: RedisTransferFilter(pattern: "a*"), targetDatabase: 7,
                                     rename: RedisTransferKeyRename(adding: "archive:"), existing: .skip, keepsTTLs: false)),
            .redisUpload(RedisUploadTask(connectionID: Self.cache, file: file, database: 1)),
        ]
        let library = TaskLibrary(tasks: jobs.map { task($0) } + [task(.script(ScriptTask(connectionID: Self.cache, database: "shop", script: "db.x.find()")))])
        let data = try JSONEncoder().encode(library)
        let decoded = try JSONDecoder().decode(TaskLibrary.self, from: data)
        #expect(decoded.tasks.map(\.job) == library.tasks.map(\.job))
        let json = String(decoding: data, as: UTF8.self)
        for kind in ["redisExport", "redisImport", "redisCopy", "redisUpload"] { #expect(json.contains("\"kind\":\"\(kind)\"")) }
        #expect(json.contains(#""pattern":{"base64":"AP9B"}"#) && json.contains(#""pattern":"user:*""#))
        #expect(json.contains(#""types":["hash","ReJSON-RL"]"#))
    }

    @Test("A Redis task this version can't read (a newer export format) is kept and written back as it was: catches an older PuggleDB deleting a newer one's tasks")
    func unreadableTasksAreKept() throws {
        let file = try TaskTest.storedLocation("/Exports/keys.jsonl", isFolder: false)
        let library = TaskLibrary(tasks: [task(.redisUpload(RedisUploadTask(connectionID: Self.cache, file: file)))])
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as? [String: Any])
        var tasks = try #require(json["tasks"] as? [[String: Any]])
        var newer = tasks[0]
        newer["id"] = UUID().uuidString
        newer["name"] = "Parquet"
        newer["job"] = ["kind": "redisExport", "redisExport": ["connectionID": Self.cache.description, "filter": ["database": 0],
                                                                 "format": ["kind": "parquet"], "destination": ["bookmark": "AQID", "path": "/x", "isFolder": true],
                                                                 "datesFileNames": false]]
        tasks.append(newer)
        var future = tasks[0]
        future["id"] = UUID().uuidString
        future["name"] = "Future"
        future["job"] = ["kind": "redisFuture", "redisFuture": [:]]
        tasks.append(future)
        json["tasks"] = tasks
        let loaded = try JSONDecoder().decode(TaskLibrary.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(loaded.tasks.count == 1)
        let written = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(loaded)) as? [String: Any])
        #expect((written["tasks"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["Task", "Parquet", "Future"])
    }

    @Test("A Redis task says what it does in a line, naming connections and databases: catches a copy that doesn't say where it goes")
    func summaries() throws {
        let file = try TaskTest.storedLocation("/Exports/keys.jsonl", isFolder: false)
        let names: (ConnectionProfile.ID) -> String? = { $0 == Self.cache ? "Pug Cache" : $0 == Self.archive ? "Archive" : nil }
        func summary(_ job: TaskDefinition.Job) -> String { task(job).summary(connectionName: names) }
        #expect(summary(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(pattern: "user:*"), format: .jsonLines(includesStreamGroups: false),
                                                     destination: file))) == "Export keys matching user:* from Pug Cache db0 as JSON Lines to keys.jsonl")
        #expect(summary(.redisExport(RedisExportTask(connectionID: TaskTest.id("gone"), filter: RedisTransferFilter(database: 2), format: .keyList(CSVExportOptions(),
                                                     includesMemory: true), destination: file))) == "Export every key from db2 as CSV to keys.jsonl")
        #expect(summary(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(pattern: "s:*", types: [.hash, .sortedSet]),
                                                     format: .commands(replacesKeys: true, includesStreamGroups: true), destination: file)))
            == "Export hash and sorted set keys matching s:* from Pug Cache db0 as Redis commands to keys.jsonl")
        #expect(summary(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(keys: [RedisKey("a"), RedisKey("b")]),
                                                     format: .jsonLines(includesStreamGroups: false), destination: file))) == "Export 2 keys from Pug Cache db0 as JSON Lines to keys.jsonl")
        #expect(summary(.redisImport(RedisImportTask(connectionID: Self.cache, source: file, format: .jsonLines, database: 4, rename: RedisTransferKeyRename(adding: "old:"))))
            == "Import keys.jsonl into Pug Cache db4, adding the prefix old:")
        #expect(summary(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.archive, filter: RedisTransferFilter(types: [.json]),
                                                 targetDatabase: 1))) == "Copy every JSON key from Pug Cache db0 into Archive db1")
        #expect(summary(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.cache, filter: RedisTransferFilter(pattern: "user:*"),
                                                 targetDatabase: 0, rename: RedisTransferKeyRename(removing: "user:", adding: "customer:"))))
            == "Copy keys matching user:* from db0 into db0 on Pug Cache, renaming user: to customer:")
        #expect(summary(.redisUpload(RedisUploadTask(connectionID: Self.cache, file: file, database: 3))) == "Run keys.jsonl on Pug Cache db3")
        #expect(task(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.archive, filter: RedisTransferFilter(), targetDatabase: 0)))
            .connectionIDs == [Self.cache, Self.archive])
    }

    // MARK: Running

    @Test("An export task writes a dated file beside the chosen one through the Redis sessions, and an import task reads it back: catches a Redis task asking for a MongoDB session")
    func exportAndImport() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = FakeRedis()
        RedisTransferTest.fill(source)
        let start = source.now
        let book = Book([Self.cache: source])
        let export = task(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(), format: .jsonLines(includesStreamGroups: true),
                                                       destination: try TaskTest.location(folder.appendingPathComponent("keys.jsonl"), bookmarksFolder: true),
                                                       datesFileNames: true)))
        let run = await book.runner.run(export, scheduled: true)
        #expect(run.outcome == .succeeded && run.documents == 9)
        let written = try #require(run.outputPath.map { URL(fileURLWithPath: $0) })
        #expect(written.lastPathComponent == "keys 2026-11-28 03.00.jsonl")
        #expect(book.asked.value == [Self.cache])

        let toFolder = task(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(), format: .keyList(CSVExportOptions(), includesMemory: false),
                                                         destination: try TaskTest.location(folder, isFolder: true), datesFileNames: true)))
        _ = await book.runner.run(toFolder, scheduled: true)
        _ = await book.runner.run(toFolder, scheduled: true)
        #expect(try TransferTest.fileNames(in: folder).filter { $0.hasSuffix(".csv") } == ["Pug Cache db0 2026-11-28 03.00 2.csv", "Pug Cache db0 2026-11-28 03.00.csv"])

        let target = FakeRedis()
        let importing = task(.redisImport(RedisImportTask(connectionID: Self.archive, source: try TaskTest.location(written), format: .jsonLines, database: 2)))
        let imported = await Book([Self.archive: target]).runner.run(importing, scheduled: false)
        #expect(imported.outcome == .succeeded && imported.documents == 9)
        #expect(RedisTransferTest.sameKeys(source, target, secondDatabase: 2, since: start))
    }

    @Test("A copy task uses one session for one connection and names the connection that's gone; one stopped by a key already there fails, naming it: catches a stopped copy reported as a success")
    func copying() async throws {
        let source = FakeRedis()
        source.put("a", .string(Data("1".utf8)))
        source.put("b", .string(Data("2".utf8)))
        let book = Book([Self.cache: source])
        let within = task(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.cache, filter: RedisTransferFilter(), targetDatabase: 1)))
        let run = await book.runner.run(within, scheduled: false)
        #expect(run.outcome == .succeeded && run.documents == 2)
        #expect(book.asked.value == [Self.cache])

        let missing = task(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.archive, filter: RedisTransferFilter(), targetDatabase: 0)))
        #expect(await book.runner.run(missing, scheduled: false).failure == "Its target connection was deleted.")

        let target = FakeRedis()
        target.put("a", .string(Data("old".utf8)))
        let stopping = task(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.archive, filter: RedisTransferFilter(), targetDatabase: 0,
                                                     existing: .stop)))
        let stopped = await Book([Self.cache: source, Self.archive: target]).runner.run(stopping, scheduled: false)
        #expect(stopped.failure == "key “a”: “a” is already in the target, so the copy stopped here.")
    }

    @Test("An upload task runs its file of commands on its database: catches an upload task that never sends its commands")
    func upload() async throws {
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("commands.txt")
        try Data("SET a 1\nNOSUCH\n".utf8).write(to: file)
        let redis = FakeRedis()
        let run = await Book([Self.cache: redis]).runner.run(task(.redisUpload(RedisUploadTask(connectionID: Self.cache, file: try TaskTest.location(file), database: 5))),
                                                              scheduled: false)
        #expect(run.outcome == .succeeded && run.documents == 1 && run.failed == 1)
        #expect(run.issues.first?.hasPrefix("line 2: unknown command 'NOSUCH'") == true)
        #expect(redis.entry("a", database: 5) != nil)
    }

    @Test("Without Redis sessions, a Redis task fails as if its connection were deleted: catches the app's runner breaking before it hands out Redis sessions")
    func withoutSessions() async throws {
        let file = try TaskTest.storedLocation("/Exports/keys.jsonl", isFolder: false)
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
        let run = await runner.run(task(.redisCopy(RedisCopyTask(sourceConnectionID: Self.cache, targetConnectionID: Self.cache, filter: RedisTransferFilter(),
                                                                 targetDatabase: 1))), scheduled: false)
        #expect(run.failure == "Its connection was deleted.")
        // An export’s problem is its failure, before anything connects.
        let refused = await runner.run(task(.redisExport(RedisExportTask(connectionID: Self.cache, filter: RedisTransferFilter(),
                                                                         format: .keyList(CSVExportOptions(delimiter: ""), includesMemory: false), destination: file))),
                                       scheduled: false)
        #expect(refused.failure == "The CSV delimiter can’t be empty.")
    }
}
