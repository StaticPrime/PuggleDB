import Foundation
import Testing
@testable import PuggleDBKit

/// The search services against scripted sessions: listing on every primary, index changes spread across a cluster,
/// the server’s result cap read per call, which indexes read a key, cursors that go back to their node, paging,
/// explain and profile commands, and reading replies for the Workbench.
@Suite("Redis search services", .timeLimit(.minutes(1)))
struct RedisSearchServiceTests {
    static let nodeA = RedisNode(host: "10.0.0.1", port: 6379, role: .primary, nodeID: "a", slots: [0...8191])
    static let nodeB = RedisNode(host: "10.0.0.2", port: 6379, role: .primary, nodeID: "b", slots: [8192...16383])
    static let replica = RedisNode(host: "10.0.0.3", port: 6379, role: .replica, nodeID: "c", primaryID: "a")

    private func cluster(_ respond: @escaping ScriptedRedisSession.Responder) -> ScriptedRedisSession {
        ScriptedRedisSession(server: .scripted(mode: .cluster), nodes: [Self.nodeA, Self.nodeB, Self.replica], respond: respond)
    }

    @Test("Index names come from FT._LIST on every primary, without repeats, sorted as people read: catches indexes on one shard missed")
    func names() async throws {
        let session = cluster { command, database, node in
            #expect(database == 0)
            if node == Self.nodeA { return .strings("idx:b", "idx:10", "idx:2") }
            if node == Self.nodeB { return .strings("idx:2", "idx:a") }
            return .error(RedisError(message: "ERR replica asked"))
        }
        #expect(try await RedisIndexes.names(session: session) == ["idx:2", "idx:10", "idx:a", "idx:b"])
        #expect(Set(session.sent.compactMap(\.node)) == [Self.nodeA, Self.nodeB])
    }

    @Test("Listing reads every index’s FT.INFO in one pipeline and lists the ones that failed instead of hiding them")
    func list() async throws {
        let dogs = try RedisSearchFixtures.reply("info-dogs", 2)
        let session = ScriptedRedisSession { command, _, _ in
            switch command.description {
            case "FT._LIST": return .strings("idx:dogs", "idx:gone")
            case "FT.INFO idx:dogs": return dogs
            default: return .error(RedisError(message: "SEARCH_INDEX_NOT_FOUND Index not found: idx:gone"))
            }
        }
        let list = try await RedisIndexes.list(session: session)
        #expect(list.indexes.map(\.name) == ["idx:dogs"])
        #expect(list.failures.map(\.name) == ["idx:gone"])
        #expect(list.failures.first?.error.kind == .unknownIndex)
        await #expect(throws: RedisSearchError.self) { _ = try await RedisIndexes.info("idx:gone", session: session) }
    }

    @Test("The result cap is read anew each time, from Redis 8’s setting or FT.CONFIG, and -1 means none: catches a cap cached forever")
    func maxSearchResults() async throws {
        let calls = RedisSearchCounter()
        let modern = ScriptedRedisSession(server: .scripted(version: RedisVersion(8, 2))) { command, _, _ in
            calls.add()
            return command.name == "CONFIG" ? .strings("search-max-search-results", calls.value == 1 ? "500" : "700") : .null
        }
        #expect(try await RedisIndexes.maxSearchResults(session: modern) == 500)
        #expect(try await RedisIndexes.maxSearchResults(session: modern) == 700)
        let fallback = ScriptedRedisSession(server: .scripted(version: RedisVersion(8, 0))) { command, _, _ in
            command.name == "CONFIG" ? .error(RedisError(message: "NOPERM no")) : .array([.strings("MAXSEARCHRESULTS", "-1")])
        }
        #expect(try await RedisIndexes.maxSearchResults(session: fallback) == nil)
        let older = ScriptedRedisSession(server: .scripted(version: RedisVersion(7, 2))) { command, _, _ in
            #expect(command.name == "FT.CONFIG")
            return .map([RedisPair(key: .bulk("MAXSEARCHRESULTS"), value: .bulk("10000"))])
        }
        #expect(try await RedisIndexes.maxSearchResults(session: older) == 10000)
        #expect(RedisIndexes.configValue(try RedisSearchFixtures.reply("config-max", 3)) == 1_000_000)
        #expect(RedisIndexes.configValue(try RedisSearchFixtures.reply("config-max-redis8", 2)) == 1_000_000)
    }

    @Test("A key’s coverage follows its type and the indexes’ prefixes, suggests a free name for a new index, and is empty outside database 0")
    func coverage() async throws {
        let dogs = try RedisSearchFixtures.reply("info-dogs", 3)
        let session = ScriptedRedisSession { command, _, _ in
            switch command.description {
            case "TYPE dog:1", "TYPE cat:1": return .simple("hash")
            case "TYPE list:1": return .simple("list")
            case "FT._LIST": return .strings("idx:dogs", "idx:cat")
            case "FT.INFO idx:dogs": return dogs
            default: return .error(RedisError(message: "ERR no such index"))
            }
        }
        let dog = try await RedisIndexes.coverage(for: RedisKey("dog:1"), database: 0, session: session)
        #expect(dog.indexes.map(\.name) == ["idx:dogs"])
        #expect(!dog.canMakeSearchable)
        let cat = try await RedisIndexes.coverage(for: RedisKey("cat:1"), database: 0, session: session)
        #expect(cat.indexes.isEmpty && cat.canMakeSearchable)
        #expect(cat.suggestedPrefix == "cat:")
        #expect(cat.suggestedName == "idx:cat_2")
        let list = try await RedisIndexes.coverage(for: RedisKey("list:1"), database: 0, session: session)
        #expect(list.keyType == nil && !list.canMakeSearchable)
        let elsewhere = try await RedisIndexes.coverage(for: RedisKey("dog:1"), database: 3, session: session)
        #expect(elsewhere.indexes.isEmpty && !elsewhere.canMakeSearchable)
        #expect(RedisIndexes.suggestedPrefix(for: RedisKey("a:b:c")) == "a:b:")
        #expect(RedisIndexes.suggestedPrefix(for: RedisKey("plain")) == "")
        #expect(RedisIndexes.suggestedName(forPrefix: "", keyType: .json) == "idx:documents")
        #expect(RedisIndexes.suggestedName(forPrefix: "user::", keyType: .hash) == "idx:user")
        #expect(RedisIndexes.supports(database: 0) && !RedisIndexes.supports(database: 1))
    }

    @Test("Creating checks the OK, and in a cluster sends FT.CREATE to any primary that didn’t get the index: catches an index on one shard only")
    func createInCluster() async throws {
        let definition = RedisIndexDefinition(name: "idx:x", fields: [RedisIndexField(identifier: "a", type: .tag)])
        let session = cluster { command, _, node in
            switch command.name {
            case "FT.CREATE": return .ok
            case "FT._LIST": return node == Self.nodeA ? .strings("idx:x") : .strings()
            default: return .null
            }
        }
        let change = try await RedisIndexes.create(definition, session: session)
        #expect(change.alsoSentTo == [Self.nodeB])
        #expect(session.sent.filter { $0.command.name == "FT.CREATE" }.map(\.node) == [nil, Self.nodeB])
        let standalone = ScriptedRedisSession { _, _, _ in .simple("QUEUED") }
        await #expect(throws: RedisSearchError.self) { try await RedisIndexes.create(definition, session: standalone) }
        let refused = ScriptedRedisSession { _, _, _ in .error(RedisError(message: "SEARCH_INDEX_EXISTS Index already exists")) }
        do {
            try await RedisIndexes.create(definition, session: refused)
        } catch let error as RedisSearchError {
            #expect(error.kind == .indexExists)
        }
    }

    @Test("Dropping and adding fields reach every primary that still needs them in a cluster")
    func dropAndAlterInCluster() async throws {
        let dogs = try RedisSearchFixtures.reply("info-dogs", 2)
        let session = cluster { command, _, node in
            switch command.name {
            case "FT.DROPINDEX": return node == Self.nodeB ? .error(RedisError(message: "SEARCH_INDEX_NOT_FOUND Index not found: idx:dogs")) : .ok
            case "FT._LIST": return node == nil ? .strings() : .strings("idx:dogs")
            case "FT.ALTER": return .ok
            case "FT.INFO": return dogs
            default: return .null
            }
        }
        let dropped = try await RedisIndexes.drop("idx:dogs", deletingDocuments: true, session: session)
        #expect(dropped.alsoSentTo == [Self.nodeA])
        #expect(session.sentLines.contains("FT.DROPINDEX idx:dogs DD"))
        let altered = try await RedisIndexes.addFields([RedisIndexField(identifier: "extra", type: .tag)], to: "idx:dogs", session: session)
        #expect(altered.alsoSentTo == [Self.nodeA, Self.nodeB])
        #expect(session.sentLines.contains("FT.ALTER idx:dogs SCHEMA ADD extra TAG"))
    }

    @Test("Tag values come sorted byte for byte, and aliases are added, updated and removed")
    func tagValuesAndAliases() async throws {
        let session = ScriptedRedisSession { command, _, _ in
            command.name == "FT.TAGVALS" ? .set([.bulk("pug"), .bulk("beagle"), .bulk("Corgi")]) : .ok
        }
        #expect(try await RedisIndexes.tagValues(index: "idx:dogs", field: "breed", session: session).map { String(decoding: $0, as: UTF8.self) }
                == ["Corgi", "beagle", "pug"])
        try await RedisIndexes.addAlias("dogs", to: "idx:dogs", session: session)
        try await RedisIndexes.updateAlias("dogs", to: "idx:dogs2", session: session)
        try await RedisIndexes.deleteAlias("dogs", session: session)
        #expect(session.sentLines.suffix(3) == ["FT.ALIASADD dogs idx:dogs", "FT.ALIASUPDATE dogs idx:dogs2", "FT.ALIASDEL dogs"])
    }

    @Test("In a cluster an aggregation with a cursor runs on one primary and its reads go back there: catches cursor reads sent to the wrong shard")
    func cursorsInCluster() async throws {
        let reads = RedisSearchCounter()
        let session = cluster { command, _, node in
            switch command.name {
            case "FT.AGGREGATE": return .array([.array([.integer(2), .strings("name", "a"), .strings("name", "b")]), .integer(42)])
            case "FT.CURSOR":
                #expect(node == Self.nodeA)
                if command.description.hasPrefix("FT.CURSOR DEL") { return .error(RedisError(message: "Cursor does not exist")) }
                reads.add()
                return .array([.array([.integer(1), .strings("name", "c")]), .integer(reads.value == 1 ? 42 : 0)])
            default: return .null
            }
        }
        var page = try await RedisSearch.aggregate(RedisCommand("FT.AGGREGATE", "idx", "*", "LOAD", "1", "@name", "WITHCURSOR", "COUNT", "2"), session: session)
        #expect(page.cursor == RedisSearchCursor(index: "idx", id: 42, node: Self.nodeA))
        var rows = page.result.rows.count
        while let cursor = page.cursor {
            page = try await RedisSearch.readCursor(cursor, count: 2, session: session)
            rows += page.result.rows.count
        }
        #expect(rows == 4)
        #expect(session.sentLines.contains("FT.CURSOR READ idx 42 COUNT 2"))
        try await RedisSearch.deleteCursor(RedisSearchCursor(index: "idx", id: 42, node: Self.nodeA), session: session)
        let plain = try await RedisSearch.aggregate(RedisCommand("FT.AGGREGATE", "idx", "*"), session: ScriptedRedisSession { _, _, _ in
            .array([.integer(1), .strings("n", "1")])
        })
        #expect(plain.cursor == nil)
    }

    @Test("Browsing pages with NOCONTENT and LIMIT, stops at the server’s cap, and searches everything for an empty query")
    func browsing() async throws {
        let cap = LockedValue<Int?>(12)
        let session = ScriptedRedisSession(server: .scripted(version: RedisVersion(8, 2))) { command, _, _ in
            if command.name == "CONFIG" {
                guard let value = cap.value else { return .error(RedisError(message: "NOPERM no")) }
                return .strings("search-max-search-results", String(value))
            }
            if command.name == "FT.CONFIG" { return .error(RedisError(message: "NOPERM no")) }
            let arguments = command.arguments.map { String(decoding: $0, as: UTF8.self) }
            let count = Int(arguments[6]) ?? 0
            let start = Int(arguments[5]) ?? 0
            return .array([.integer(30)] + (0..<min(count, max(0, 30 - start))).map { .bulk("k:\(start + $0)") })
        }
        let page = try await RedisSearch.browse(index: "idx", query: "  ", offset: 10, limit: 5, session: session)
        #expect(session.sentLines.last == "FT.SEARCH idx * NOCONTENT LIMIT 10 2")
        #expect(page.keys == [RedisKey("k:10"), RedisKey("k:11")])
        #expect(page.nextOffset == nil && page.isCapped && page.total == 30 && page.maxResults == 12)
        let past = try await RedisSearch.browse(index: "idx", query: "@a:{b}", offset: 12, limit: 5, dialect: 2, session: session)
        #expect(session.sentLines.last == "FT.SEARCH idx @a:{b} NOCONTENT LIMIT 0 0 DIALECT 2")
        #expect(past.keys.isEmpty && past.nextOffset == nil)
        cap.set(nil)
        let open = try await RedisSearch.browse(index: "idx", query: "", session: session)
        #expect(session.sentLines.last == "FT.SEARCH idx * NOCONTENT LIMIT 0 500")
        #expect(open.keys.count == 30 && open.nextOffset == nil && !open.isCapped && open.maxResults == nil)
        let first = try await RedisSearch.browse(index: "idx", query: "", limit: 7, session: session)
        #expect(first.nextOffset == 7)
    }

    @Test("Explain and profile commands are made from the arguments, so a quoted index name with spaces stays whole: catches splitting on spaces")
    func rewrites() throws {
        let search = try RedisCommand(arguments: RedisCommandLine.split("FT.SEARCH \"my idx\" \"@a:{b c}\" LIMIT 0 5 PARAMS 2 v x RETURN 1 a DIALECT 2"))
        #expect(RedisSearch.explainCommand(for: search)?.description == "FT.EXPLAIN \"my idx\" \"@a:{b c}\" PARAMS 2 v x DIALECT 2")
        #expect(RedisSearch.profileCommand(for: search, limited: true)?.description
                == "FT.PROFILE \"my idx\" SEARCH LIMITED QUERY \"@a:{b c}\" LIMIT 0 5 PARAMS 2 v x RETURN 1 a DIALECT 2")
        let aggregate = RedisCommand("FT.AGGREGATE", "idx", "*", "GROUPBY", "1", "@a", "DIALECT", "3")
        #expect(RedisSearch.explainCommand(for: aggregate)?.description == "FT.EXPLAIN idx * DIALECT 3")
        #expect(RedisSearch.profileCommand(for: aggregate)?.description == "FT.PROFILE idx AGGREGATE QUERY * GROUPBY 1 @a DIALECT 3")
        let hybrid = RedisCommand("FT.HYBRID", "idx", "SEARCH", "nap", "VSIM", "@v", "$v")
        #expect(RedisSearch.profileCommand(for: hybrid)?.description == "FT.PROFILE idx HYBRID QUERY SEARCH nap VSIM @v $v")
        #expect(RedisSearch.explainCommand(for: RedisCommand("GET", "k")) == nil)
        #expect(RedisSearch.profileCommand(for: RedisCommand("FT.INFO", "idx")) == nil)
    }

    @Test("The Workbench’s replies are read by command: tables, info, plans, profiles, lists and points")
    func interpreting() throws {
        func read(_ name: String, _ protocolVersion: Int = 2) throws -> RedisSearchReply? {
            RedisSearch.interpret(try RedisSearchFixtures.reply(name, protocolVersion), for: try RedisSearchFixtures.command(name))
        }
        guard case .search(let search) = try read("search-tag", 3) else { Issue.record("Expected a search"); return }
        #expect(search.total == 6)
        guard case .aggregate = try read("aggregate-groupby") else { Issue.record("Expected rows"); return }
        guard case .info(let info) = try read("info-dogs") else { Issue.record("Expected info"); return }
        #expect(info.name == "idx:dogs")
        guard case .plan = try read("explaincli-complex") else { Issue.record("Expected a plan"); return }
        guard case .profile = try read("profile-search", 3) else { Issue.record("Expected a profile"); return }
        guard case .indexNames(let names) = try read("list") else { Issue.record("Expected names"); return }
        #expect(names.contains("idx:dogs"))
        guard case .tagValues(let values) = try read("tagvals") else { Issue.record("Expected tag values"); return }
        #expect(values.count == 20)
        guard case .hybrid = try read("hybrid") else { Issue.record("Expected hybrid rows"); return }
        guard case .geo(let points) = try read("geo-pos", 3) else { Issue.record("Expected points"); return }
        #expect(points.count == 3)
        let cursorRead = RedisSearch.interpret(try RedisSearchFixtures.reply("cursor-read", 2), for: RedisCommand("FT.CURSOR", "READ", "idx:dogs", "1"))
        guard case .aggregate(let rows) = cursorRead else { Issue.record("Expected cursor rows"); return }
        #expect(rows.rows.count == 8)
        #expect(RedisSearch.interpret(.error(RedisError(message: "ERR x")), for: RedisCommand("FT.SEARCH", "i", "*")) == nil)
        #expect(RedisSearch.interpret(.ok, for: RedisCommand("SET", "k", "v")) == nil)
    }

    // MARK: Sample data

    @Test("Loading sample data refuses without search or JSON, when the index exists, or when any key exists, writing nothing")
    func sampleRefusals() async throws {
        let dogs = RedisSearchSampleData.adoptableDogs
        let noSearch = ScriptedRedisSession { _, _, _ in .ok }
        do {
            try await RedisSearchSampleData.load(dogs, session: noSearch)
            Issue.record("Should refuse without search")
        } catch let error as RedisSearchSampleDataError {
            guard case .unavailable = error else { Issue.record("Unexpected \(error)"); return }
        }
        let searchOnly = RedisServerInfo.scripted { $0.search = true }
        #expect(RedisSearchSampleData.fosterPuppies.missingRequirement(on: searchOnly) != nil)
        #expect(dogs.missingRequirement(on: searchOnly) == nil)
        let exists = ScriptedRedisSession(server: searchOnly) { command, _, _ in
            switch command.name {
            case "FT._LIST": return .strings()
            case "EXISTS": return .integer(command.description.hasSuffix("dog:3") || command.description.hasSuffix("dog:4") ? 1 : 0)
            default: Issue.record("Wrote \(command.description)"); return .ok
            }
        }
        do {
            try await RedisSearchSampleData.load(dogs, session: exists)
            Issue.record("Should refuse over existing keys")
        } catch let error as RedisSearchSampleDataError {
            #expect(error == .keysExist(count: 2, example: "dog:3"))
            #expect(error.errorDescription?.contains("Nothing was written") == true)
        }
        let taken = ScriptedRedisSession(server: searchOnly) { command, _, _ in command.name == "FT._LIST" ? .strings("idx:dogs") : .ok }
        await #expect(throws: RedisSearchSampleDataError.indexExists("idx:dogs")) { try await RedisSearchSampleData.load(dogs, session: taken) }
    }

    @Test("Sample data loads its writes and FT.CREATE in one pipeline under a namespace, and a failed write says so")
    func sampleLoad() async throws {
        let server = RedisServerInfo.scripted { $0.search = true; $0.json = true }
        let session = ScriptedRedisSession(server: server) { command, database, _ in
            #expect(database == 0)
            switch command.name {
            case "FT._LIST": return .strings()
            case "EXISTS": return .integer(0)
            case "JSON.SET": return .ok
            case "FT.CREATE": return .ok
            default: return .integer(1)
            }
        }
        let load = try await RedisSearchSampleData.load(RedisSearchSampleData.fosterPuppies, namespace: "try:", session: session)
        #expect(load == RedisSearchSampleLoad(index: "try:idx:pups", keyCount: 12, change: RedisIndexChange(index: "try:idx:pups")))
        let writes = session.sentLines.filter { $0.hasPrefix("JSON.SET") }
        #expect(writes.count == 12 && writes.allSatisfy { $0.hasPrefix("JSON.SET try:pup:") && $0.hasSuffix(" NX") })
        #expect(session.sentLines.last?.hasPrefix("FT.CREATE try:idx:pups ON JSON PREFIX 1 try:pup: SCHEMA") == true)
        let failing = ScriptedRedisSession(server: server) { command, _, _ in
            switch command.name {
            case "FT._LIST": return .strings()
            case "EXISTS": return .integer(0)
            case "FT.CREATE": return .error(RedisError(message: "Cannot create index on db != 0"))
            default: return .integer(10)
            }
        }
        do {
            try await RedisSearchSampleData.load(RedisSearchSampleData.adoptableDogs, session: failing)
            Issue.record("Should report the failed FT.CREATE")
        } catch let error as RedisSearchSampleDataError {
            guard case .writeFailed(let message) = error else { Issue.record("Unexpected \(error)"); return }
            #expect(message.contains("database 0"))
        }
    }

    @Test("The sample datasets are our own, consistent and valid: 20 dogs and 12 puppies with 8-number vectors and JSON that parses")
    func sampleContent() throws {
        let dogs = RedisSearchSampleData.adoptableDogs
        #expect(dogs.keys.count == 20 && dogs.commands.count == 20)
        #expect(Set(RedisSearchSampleData.dogs.map(\.name)).count == 20)
        #expect(RedisSearchSampleData.dogs.allSatisfy { $0.personality.count == 8 && $0.personality.allSatisfy { (0...1).contains($0) } })
        #expect(dogs.commands[0].arguments.last == RedisQueryBuilderVectorEncoding.encode(RedisSearchSampleData.dogs[0].personality, as: .float32))
        let pups = RedisSearchSampleData.fosterPuppies
        for command in pups.commands {
            let json = try JSONSerialization.jsonObject(with: command.arguments[3]) as? [String: Any]
            #expect((json?["personality"] as? [Double])?.count == 8)
            #expect((json?["foster"] as? [String: Any])?["location"] is String)
        }
        let captured = try RedisSearchFixtures.reply("search-json", 2)
        let documentText = try #require(RedisSearchResult(reply: captured, command: RedisSearchFixtures.command("search-json")).documents
            .first { $0.key == RedisKey("pup:1") }?.value("$")?.string)
        #expect(String(decoding: pups.commands[0].arguments[3], as: UTF8.self) == documentText)
        #expect(dogs.sampleSearches.count == 5 && pups.sampleSearches.count == 4)
        for search in dogs.sampleSearches + pups.sampleSearches {
            #expect(search.builder.problems(fields: RedisQueryBuilder.fields(of: RedisIndexInfo(name: search.builder.index,
                definition: search.builder.index == "idx:dogs" ? dogs.index : pups.index))).filter { $0.severity == .error }.isEmpty, "\(search.title)")
        }
        #expect(dogs.namespaced("x:").sampleSearches.allSatisfy { $0.builder.index == "x:idx:dogs" })
        #expect(dogs.namespaced("") == dogs)
    }
}

/// A counter tests can share with a scripted session’s responder.
final class RedisSearchCounter: @unchecked Sendable {
    // Unchecked: `count` is only touched under `lock`.
    private let lock = NSLock()
    private var count = 0

    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
