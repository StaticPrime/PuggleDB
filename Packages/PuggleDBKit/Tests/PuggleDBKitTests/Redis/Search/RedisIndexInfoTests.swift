import Foundation
import Testing
@testable import PuggleDBKit

/// `FT.INFO` read from replies Redis 8.12 and search 2.10 sent, in both protocols.
@Suite("Redis index info", .timeLimit(.minutes(1)))
struct RedisIndexInfoTests {
    @Test("The sample hash index reads its definition, fields and counts in either protocol: catches RESP3 maps read as RESP2 lists",
          arguments: RedisSearchFixtures.protocols)
    func dogs(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-dogs", protocolVersion))
        #expect(info.name == "idx:dogs")
        #expect(info.definition.keyType == .hash)
        #expect(info.definition.prefixes == ["dog:"])
        #expect(info.documentCount == 20)
        #expect(info.fields.map(\.name) == ["name", "breed", "age", "size", "weight", "good_with", "story", "shelter", "location", "arrived", "personality"])
        #expect(info.fields.map(\.type) == [.text, .tag, .numeric, .tag, .numeric, .tag, .text, .tag, .geo, .numeric, .vector])
        #expect(info.field(named: "name")?.isSortable == true)
        #expect(info.field(named: "breed")?.isSortable == true)
        #expect(info.field(named: "breed")?.separator == nil)
        #expect(info.field(named: "age")?.isUnnormalized == false)
        let vector = try #require(info.field(named: "personality")?.vector)
        #expect(vector.algorithm == .flat)
        #expect(vector.dataType == .float32)
        #expect(vector.dimensions == 8)
        #expect(vector.distanceMetric == .cosine)
        #expect(info.isIndexing == false)
        #expect(info.percentIndexed == 1)
        #expect(info.indexingFailures == 0)
        #expect(!info.hasIndexingErrors)
        #expect(info.totalMemoryMegabytes ?? 0 > 0)
        #expect(info.memory.contains { $0.key == "vector_index_sz_mb" && $0.title == "Vector index" })
        #expect(info.dialects.map(\.key).starts(with: ["dialect_1", "dialect_2"]))
        #expect(info.garbageCollection.contains { $0.key == "average_cycle_time_ms" && $0.number == nil && $0.value == "nan" })
        #expect(info.fieldStatistics.count == 11)
        #expect(info.fieldTypes == [.text, .tag, .numeric, .geo, .vector])
    }

    @Test("Every option an index can report comes back: catches hidden filters, scores, separators, weights and flags",
          arguments: RedisSearchFixtures.protocols)
    func everything(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-everything", protocolVersion))
        let definition = info.definition
        #expect(definition.prefixes == ["all:", "every:"])
        #expect(definition.filter == "@n>0")
        #expect(definition.languageField == "lang")
        #expect(definition.score == 0.5)
        #expect(definition.scoreField == "score")
        #expect(definition.payloadField == "pay")
        #expect(definition.maxTextFields)
        #expect(definition.noFrequencies)
        #expect(definition.stopwords == ["a", "an", "the"])
        let title = try #require(info.field(named: "headline"))
        #expect(title.identifier == "title")
        #expect(title.alias == "headline")
        #expect(title.weight == 2.5)
        #expect(title.isSortable && title.isUnnormalized && title.noStemming && title.withSuffixTrie && title.indexesEmpty && title.indexesMissing)
        let tags = try #require(info.field(named: "tags"))
        #expect(tags.separator == ";")
        #expect(tags.isCaseSensitive && tags.isSortable && tags.withSuffixTrie && tags.indexesEmpty && tags.indexesMissing)
        let n = try #require(info.field(named: "n"))
        #expect(n.isSortable && n.isNotIndexed && !n.isUnnormalized)
        #expect(info.field(named: "m")?.indexesMissing == true)
        #expect(info.field(named: "g")?.isSortable == true)
        #expect(info.field(named: "shape")?.geoShapeSystem == .flat)
        #expect(info.field(named: "where")?.geoShapeSystem == .spherical)
        let vector = try #require(info.field(named: "v")?.vector)
        #expect(vector.algorithm == .hnsw)
        #expect(vector.dataType == .float64)
        #expect(vector.dimensions == 4)
        #expect(vector.distanceMetric == .innerProduct)
        #expect(vector.maxEdges == 8)
        #expect(vector.efConstruction == 100)
        #expect(vector.efRuntime == 20)
    }

    @Test("A field named like a flag is read as its name: catches SORTABLE or WITHSUFFIXTRIE in a value position read as flags",
          arguments: RedisSearchFixtures.protocols)
    func flagsAsNames(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-tricky", protocolVersion))
        #expect(info.fields.map(\.identifier) == ["SORTABLE", "n", "WITHSUFFIXTRIE", "plain"])
        #expect(info.fields.map(\.name) == ["SORTABLE", "n", "NOSTEM", "plain"])
        #expect(info.fields.allSatisfy { !$0.isSortable && !$0.withSuffixTrie })
        #expect(info.field(named: "NOSTEM")?.noStemming == false)
        #expect(info.field(named: "plain")?.noStemming == true)
    }

    @Test("Indexing failures and their last error come through: catches failures parsed and then hidden",
          arguments: RedisSearchFixtures.protocols)
    func failures(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-broken", protocolVersion))
        #expect(info.indexingFailures == 1)
        #expect(info.errors.failures == 1)
        #expect(info.errors.lastError != nil)
        #expect(info.errors.lastErrorKey == RedisKey("broken:1"))
        #expect(info.hasIndexingErrors)
        #expect(info.fieldStatistics.contains { $0.errors.failures > 0 })
    }

    @Test("Every vector algorithm, type and parameter is read, and flags after counted parameters still count: catches SVS-VAMANA or INDEXMISSING lost",
          arguments: RedisSearchFixtures.protocols)
    func vectors(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-vectors", protocolVersion))
        let flat = try #require(info.field(named: "flat")?.vector)
        #expect(flat.dataType == .float32 && flat.distanceMetric == .l2 && flat.dimensions == 8)
        let hnsw = try #require(info.field(named: "hnsw")?.vector)
        #expect(hnsw.algorithm == .hnsw && hnsw.dataType == .float16 && hnsw.maxEdges == 12 && hnsw.efConstruction == 150 && hnsw.efRuntime == 15)
        #expect(info.field(named: "bf")?.vector?.dataType == .bfloat16)
        #expect(info.field(named: "i8")?.vector?.dataType == .int8)
        #expect(info.field(named: "u8")?.vector?.dataType == .uint8)
        #expect(info.field(named: "u8")?.indexesMissing == true)
        let svs = try #require(info.field(named: "svs")?.vector)
        #expect(svs.algorithm == .svsVamana)
        #expect(svs.graphMaxDegree == 24)
        #expect(svs.constructionWindowSize == 100)
        #expect(svs.trainingThreshold == 1024)
        // On ARM the server reports the compression it fell back to (GlobalSQ8), which has no case here.
        #expect(svs.compression != nil || svs.otherParameters.contains { $0.name == "compression" })
    }

    @Test("Index options and JSON definitions read back: catches NOOFFSETS, empty stop words, INDEXALL or JSON paths lost",
          arguments: RedisSearchFixtures.protocols)
    func options(_ protocolVersion: Int) throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-options", protocolVersion))
        #expect(info.definition.keyType == .json)
        #expect(info.definition.noOffsets && info.definition.noHighlights && info.definition.noFields && info.definition.noFrequencies)
        #expect(info.definition.stopwords == [])
        #expect(info.definition.indexesAll == true)
        #expect(info.fields.map(\.identifier) == ["$.title", "$.tags[*]", "$.price"])
        #expect(info.field(named: "tags")?.separator == nil)
        #expect(info.garbageCollection.isEmpty)
    }

    @Test("An alias opens its index, and the older search module’s reply reads the same: catches 2.10 replies refused",
          arguments: RedisSearchFixtures.protocols)
    func aliasAndOlderServer(_ protocolVersion: Int) throws {
        #expect(try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-alias", protocolVersion)).name == "idx:dogs")
        let older = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-dogs-v2", protocolVersion))
        #expect(older.name == "idx:dogs")
        #expect(older.fields.count == 11)
        #expect(older.field(named: "personality")?.vector?.dimensions == 8)
        let cluster = try RedisIndexInfo(reply: RedisSearchFixtures.reply("cluster-info", protocolVersion))
        #expect(cluster.documentCount == 30)
    }

    @Test("A definition read from FT.INFO writes an FT.CREATE that makes the same index: catches info and create drifting apart")
    func infoRecreates() throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-everything", 2))
        let line = info.definition.command.description
        #expect(line.hasPrefix("FT.CREATE idx:everything ON HASH PREFIX 2 all: every: FILTER @n>0 LANGUAGE_FIELD lang SCORE 0.5 SCORE_FIELD score"))
        #expect(line.contains("title AS headline TEXT WEIGHT 2.5 NOSTEM WITHSUFFIXTRIE INDEXEMPTY INDEXMISSING SORTABLE UNF"))
        #expect(line.contains("tags TAG SEPARATOR ; CASESENSITIVE WITHSUFFIXTRIE INDEXEMPTY INDEXMISSING SORTABLE UNF"))
        #expect(line.contains("n NUMERIC SORTABLE NOINDEX"))
        #expect(line.contains("v VECTOR HNSW 12 TYPE FLOAT64 DIM 4 DISTANCE_METRIC IP M 8 EF_CONSTRUCTION 100 EF_RUNTIME 20"))
    }

    @Test("Which indexes cover a key follows the key type and prefixes byte for byte: catches a JSON index offered for a hash")
    func coverage() throws {
        let dogs = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-dogs", 2))
        let pups = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-pups", 2))
        #expect(dogs.covers(RedisKey("dog:1"), type: .hash))
        #expect(!dogs.covers(RedisKey("dog:1"), type: .json))
        #expect(!dogs.covers(RedisKey("cat:1"), type: .hash))
        #expect(pups.covers(RedisKey("pup:3"), type: .json))
        #expect(RedisIndexes.indexes(covering: RedisKey("pup:3"), type: .json, in: [dogs, pups]).map(\.name) == ["idx:pups"])
        var everything = dogs
        everything.definition.prefixes = []
        #expect(everything.covers(RedisKey(Data([0xFF, 0x00])), type: .hash))
    }
}
