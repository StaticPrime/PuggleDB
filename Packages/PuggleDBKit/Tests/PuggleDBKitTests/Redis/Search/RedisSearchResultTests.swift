import Foundation
import Testing
@testable import PuggleDBKit

/// `FT.SEARCH`, `FT.AGGREGATE`, `FT.CURSOR` and `FT.HYBRID` replies read from what Redis sent, in both protocols.
@Suite("Redis search results", .timeLimit(.minutes(1)))
struct RedisSearchResultTests {
    private func search(_ name: String, _ protocolVersion: Int) throws -> RedisSearchResult {
        try RedisSearchResult(reply: RedisSearchFixtures.reply(name, protocolVersion), command: RedisSearchFixtures.command(name))
    }

    @Test("Documents come with their key and every field in order, binary values kept as bytes: catches vector blobs garbled into text",
          arguments: RedisSearchFixtures.protocols)
    func documents(_ protocolVersion: Int) throws {
        let result = try search("search-tag", protocolVersion)
        #expect(result.total == 6)
        #expect(result.documents.count == 6)
        let first = try #require(result.documents.first)
        #expect(first.key.text.hasPrefix("dog:"))
        #expect(first.fields.count == 11)
        #expect(first.value("size")?.string == "small")
        #expect(first.value("personality")?.data?.count == 32)
        #expect(result.warnings.isEmpty)
    }

    @Test("NOCONTENT and RETURN 0 replies are keys only: catches every other key taken for a field list", arguments: RedisSearchFixtures.protocols)
    func keysOnly(_ protocolVersion: Int) throws {
        let nocontent = try search("search-nocontent", protocolVersion)
        #expect(nocontent.total == 20)
        #expect(nocontent.documents.count == 5)
        #expect(nocontent.documents.allSatisfy { $0.fields.isEmpty })
        let returnNone = try search("search-return0", protocolVersion)
        #expect(returnNone.documents.map(\.key.text).count == 3)
        #expect(Set(returnNone.documents.map(\.key)).count == 3)
    }

    @Test("Scores, sort keys and payloads take their places in each document: catches RESP2 groups read with the wrong size",
          arguments: RedisSearchFixtures.protocols)
    func scoresAndSortKeys(_ protocolVersion: Int) throws {
        let scored = try search("search-withscores-return", protocolVersion)
        #expect(scored.documents.map(\.key) == [RedisKey("dog:8"), RedisKey("dog:2")])
        #expect(scored.documents.allSatisfy { ($0.score ?? 0) > 2 })
        #expect(scored.documents[0].fields.map(\.nameText) == ["name", "story"])
        let sorted = try search("search-sortby-withsortkeys", protocolVersion)
        #expect(sorted.total == 14)
        #expect(sorted.documents.map(\.sortKey) == ["#5", "#5", "#4", "#4"])
        #expect(sorted.documents[0].value("name")?.string == "Noodle")
        let both = try search("search-nocontent-scores-sortkeys", protocolVersion)
        #expect(both.documents.map(\.key) == [RedisKey("dog:2"), RedisKey("dog:8")])
        #expect(both.documents.map(\.sortKey) == ["#6", "#9"])
        #expect(both.documents.allSatisfy { $0.score != nil && $0.fields.isEmpty })
        let payloads = try search("search-withpayloads", protocolVersion)
        #expect(payloads.documents.count == 2)
        #expect(payloads.documents.allSatisfy { $0.payload == nil && $0.value("name") != nil })
    }

    @Test("A score’s explanation is a tree of steps: catches EXPLAINSCORE’s nested lists flattened or lost", arguments: RedisSearchFixtures.protocols)
    func explainedScores(_ protocolVersion: Int) throws {
        let result = try search("search-explainscore", protocolVersion)
        let first = try #require(result.documents.first)
        #expect(first.score.map { abs($0 - 2.696106608409841) < 1e-9 } == true)
        let explanation = try #require(first.scoreExplanation)
        #expect(explanation.text.hasPrefix("Final BM25"))
        #expect(explanation.children.count == 1)
        #expect(explanation.children[0].text.hasPrefix("(Weight 1.00"))
        #expect(explanation.children[0].children.first?.text.hasPrefix("nap:") == true)
        #expect(first.value("name")?.string == "Dumpling")
    }

    @Test("Highlights, KNN distances, JSON documents and returned paths come through: catches $ documents or aliases dropped",
          arguments: RedisSearchFixtures.protocols)
    func specialFields(_ protocolVersion: Int) throws {
        let highlighted = try search("search-highlight", protocolVersion)
        #expect(highlighted.documents.contains { $0.value("story")?.string?.contains("<b>") == true })
        let knn = try search("search-knn", protocolVersion)
        #expect(knn.documents.count == 3)
        #expect(knn.documents.allSatisfy { $0.value("distance")?.double != nil })
        let json = try search("search-json", protocolVersion)
        #expect(json.total == 2)
        let document = try #require(json.documents.first?.value("$")?.string)
        #expect(document.contains("\"traits\""))
        let paths = try search("search-json-return", protocolVersion)
        #expect(paths.documents.map { $0.value("name")?.string } == ["Fennel", "Kiwi", "Scout"])
        #expect(paths.documents.allSatisfy { $0.value("where")?.string?.contains(",") == true })
        let empty = try search("search-empty", protocolVersion)
        #expect(empty.total == 0 && empty.documents.isEmpty)
        let cluster = try search("cluster-search", protocolVersion)
        #expect(cluster.documents.map(\.key.text) == ["dog:1", "dog:2", "dog:3", "dog:4"])
    }

    @Test("The older search module’s replies read the same way", arguments: RedisSearchFixtures.protocols)
    func olderServer(_ protocolVersion: Int) throws {
        #expect(try search("search-tag-v2", protocolVersion).documents.count == 6)
        #expect(try search("search-sortby-withsortkeys-v2", protocolVersion).documents.first?.sortKey == "#5")
        #expect(try search("search-explainscore-v2", protocolVersion).documents.first?.scoreExplanation != nil)
    }

    @Test("The reply’s shape comes from the command’s options, not from words inside its query or values: catches WITHSCORES in a query taken for the option")
    func shapeFromOptions() throws {
        let tricky = RedisCommand("FT.SEARCH", "idx", "WITHSCORES NOCONTENT", "RETURN", "2", "NOCONTENT", "WITHSORTKEYS", "PARAMS", "2", "v", "WITHPAYLOADS")
        let shape = RedisSearchReplyShape(command: tricky)
        #expect(shape == RedisSearchReplyShape())
        let real = RedisSearchReplyShape(command: RedisCommand("FT.SEARCH", "idx", "*", "WITHSCORES", "WITHSORTKEYS", "SORTBY", "age", "DESC", "LIMIT", "0", "3"))
        #expect(real.withScores && real.withSortKeys && real.hasContent && !real.withPayloads)
        let profiled = RedisSearchReplyShape(command: RedisCommand("FT.PROFILE", "idx", "SEARCH", "LIMITED", "QUERY", "*", "NOCONTENT"))
        #expect(!profiled.hasContent)
        let summarize = RedisSearchReplyShape(command: RedisCommand("FT.SEARCH", "idx", "*", "SUMMARIZE", "FIELDS", "1", "WITHSCORES", "LEN", "5", "WITHSCORES"))
        #expect(summarize.withScores)
        #expect(RedisSearchReplyShape(command: RedisCommand("FT.SEARCH", "idx", "*", "EXPLAINSCORE")).withScores)
    }

    @Test("A search’s table has the key first, then score and sort key, then fields in the order first seen: catches columns in a random order")
    func searchTable() throws {
        let result = RedisSearchResult(total: 2, documents: [
            RedisSearchDocument(key: RedisKey("a"), score: 1.5, fields: [RedisSearchField("name", .bulk("Pip")), RedisSearchField("age", .bulk("2"))]),
            RedisSearchDocument(key: RedisKey("b"), score: 0.5, fields: [RedisSearchField("color", .bulk("tan")), RedisSearchField("name", .bulk("Bo"))]),
        ])
        let table = result.table
        #expect(table.columns.map(\.title) == ["Key", "Score", "name", "age", "color"])
        #expect(table.columns.map(\.role) == [.key, .score, .field, .field, .field])
        #expect(table.text(row: 1, column: 2) == "Bo")
        #expect(table.text(row: 1, column: 3) == nil)
        #expect(table.text(row: 0, column: 1) == "1.5")
        #expect(table.total == 2)
    }

    // MARK: Aggregations

    @Test("Aggregation rows keep their fields in order, lists included: catches TOLIST values flattened", arguments: RedisSearchFixtures.protocols)
    func aggregations(_ protocolVersion: Int) throws {
        let grouped = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-groupby", protocolVersion))
        #expect(grouped.rows.count == 3)
        #expect(grouped.rows[0].map(\.nameText) == ["size", "dogs", "avg_age"])
        #expect(grouped.cursorID == nil && !grouped.hasMore)
        let applied = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-apply-filter", protocolVersion))
        #expect(applied.rows.count == 5)
        #expect(applied.rows.allSatisfy { row in (row.first { $0.nameText == "dog_years" }?.value.double ?? 0) >= 35 })
        let reducers = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-reducers", protocolVersion))
        #expect(reducers.rows.count == 4)
        let names = try #require(reducers.rows[0].first { $0.nameText == "names" })
        #expect((names.value.elements?.count ?? 0) == 5)
        #expect(names.text.hasPrefix("["))
        let collect = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-collect", protocolVersion))
        let members = try #require(collect.rows.first?.first { $0.nameText == "members" })
        #expect((members.value.elements?.count ?? 0) > 0)
        #expect(try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-empty", protocolVersion)).rows.isEmpty)
        let json = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-json", protocolVersion))
        #expect(json.rows.map { $0.first?.text } == ["Eugene", "Portland", "Seattle", "Tacoma"])
    }

    @Test("Cursors come back with their ID, and a cursor that has finished says so: catches the cursor ID read as a row", arguments: RedisSearchFixtures.protocols)
    func cursors(_ protocolVersion: Int) throws {
        let first = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-cursor", protocolVersion))
        #expect(first.rows.count == 8)
        #expect(first.hasMore)
        let next = try RedisAggregateResult(reply: RedisSearchFixtures.reply("cursor-read", protocolVersion))
        #expect(next.rows.count == 8)
        #expect(next.cursorID == first.cursorID)
        let last = try RedisAggregateResult(reply: RedisSearchFixtures.reply("cursor-read-last", protocolVersion))
        #expect(last.rows.count == 4)
        #expect(last.cursorID == 0 && !last.hasMore)
        let sorted = try RedisAggregateResult(reply: RedisSearchFixtures.reply("aggregate-cursor-sorted", protocolVersion))
        #expect(sorted.rows.count == 8)
        #expect(sorted.table.columns.map(\.title) == ["name", "age"])
        #expect(sorted.table.cursor == sorted.cursorID)
    }

    @Test("Hybrid search rows read from the key-value reply, with their keys: catches FT.HYBRID refused as an unknown shape",
          arguments: RedisSearchFixtures.protocols)
    func hybrid(_ protocolVersion: Int) throws {
        let loaded = try RedisSearchHybridResult(reply: RedisSearchFixtures.reply("hybrid", protocolVersion))
        #expect(loaded.total == 8)
        #expect(loaded.rows.map { $0.first { $0.nameText == "name" }?.text } == ["Waffles", "Pickles", "Biscuit"])
        #expect(loaded.executionTime != nil)
        let keyed = try RedisSearchHybridResult(reply: RedisSearchFixtures.reply("hybrid-keys", protocolVersion))
        #expect(keyed.keys.count == 4)
        #expect(keyed.keys.allSatisfy { $0?.text.hasPrefix("dog:") == true })
        #expect(keyed.table.columns.map(\.role) == [.key, .score])
    }
}
