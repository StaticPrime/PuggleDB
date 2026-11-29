import Foundation
import Testing
@testable import PuggleDBKit

/// Search against a real Redis 8, in RESP3 and RESP2: the sample data, indexes made and changed, searches and
/// aggregations built in the builder, plans, profiles, cursors, browsing and field guessing.
@Suite("Live: Redis search", .enabled(if: RedisLive.isAvailable), .timeLimit(.minutes(3)), .serialized)
struct RedisSearchLiveTests {
    private func names(_ result: RedisSearchResult) -> [String] {
        result.documents.compactMap { $0.value("name")?.string }
    }

    @Test("The sample data loads in one pipeline with its indexes, and never overwrites: catches a second load clobbering keys",
          arguments: RedisSearchLive.protocols)
    func sampleData(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            let dogs = try await RedisSearchSampleData.load(RedisSearchSampleData.adoptableDogs, namespace: namespace, session: session)
            #expect(dogs.keyCount == 20)
            #expect(dogs.index == namespace + "idx:dogs")
            let info = try await RedisSearchLive.waitForIndex(dogs.index, documents: 20, session: session)
            #expect(info.documentCount == 20)
            #expect(info.fields.count == 11)
            let pups = try await RedisSearchSampleData.load(RedisSearchSampleData.fosterPuppies, namespace: namespace, session: session)
            try await RedisSearchLive.waitForIndex(pups.index, documents: 12, session: session)
            await #expect(throws: RedisSearchSampleDataError.indexExists(dogs.index)) {
                try await RedisSearchSampleData.load(RedisSearchSampleData.adoptableDogs, namespace: namespace, session: session)
            }
            try await RedisIndexes.drop(dogs.index, deletingDocuments: false, session: session)
            do {
                try await RedisSearchSampleData.load(RedisSearchSampleData.adoptableDogs, namespace: namespace, session: session)
                Issue.record("The second load should have refused to write over the keys.")
            } catch let error as RedisSearchSampleDataError {
                guard case .keysExist(let count, _) = error else { Issue.record("Unexpected \(error)"); return }
                #expect(count == 20)
            }
            #expect(try await RedisIndexes.names(session: session).contains(pups.index))
            #expect(try await RedisIndexes.maxSearchResults(session: session) == 1_000_000)
        }
    }

    @Test("Searches built in the builder find the right dogs and puppies: catches escaping, ranges, prefixes or vectors written wrong",
          arguments: RedisSearchLive.protocols)
    func builderSearches(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            let dogs = RedisSearchSampleData.adoptableDogs.namespaced(namespace)
            let pups = RedisSearchSampleData.fosterPuppies.namespaced(namespace)
            func run(_ builder: RedisQueryBuilder) async throws -> RedisSearchResult {
                try await RedisSearch.search(builder.command, session: session)
            }
            let samples = dogs.sampleSearches
            #expect(try await names(run(samples[0].builder)) == ["Waffles", "Noodle", "Pickles"])
            #expect(Set(try await names(run(samples[1].builder))) == ["Pickles", "Dumpling"])
            #expect(try await run(samples[2].builder).total == 5)
            let alike = try await run(samples[3].builder)
            #expect(alike.documents.first?.key == RedisKey(namespace + "dog:1"))
            #expect(alike.documents.first?.value("distance")?.double.map { $0 < 0.0001 } == true)
            let shelters = try await RedisSearch.aggregate(samples[4].builder.command, session: session)
            #expect(shelters.result.rows.count == 4)
            #expect(shelters.result.rows.allSatisfy { row in row.first { $0.nameText == "dogs" }?.value.int == 5 })

            func builder(_ items: [RedisQueryBuilderItem], match: RedisQueryBuilderGroup.Match = .all) -> RedisQueryBuilder {
                var builder = RedisQueryBuilder(index: dogs.index.name, root: RedisQueryBuilderGroup(match: match, items: items))
                builder.options.limit = 50
                return builder
            }
            let F = RedisQueryBuilderFixtures.self
            #expect(try await run(builder([.clause(F.tag("size", ["large"], negated: true))])).total == 14)
            #expect(try await run(builder([.clause(F.clause("age", .numeric(RedisQueryBuilderRange(minimum: 2, excludesMinimum: true, maximum: 5))))])).total == 9)
            #expect(Set(try await names(run(builder([.clause(F.text("name", "pi", .prefix))])))) == ["Pickles", "Pippin"])
            #expect(try await names(run(builder([.clause(F.text("name", "bisquit", .fuzzy))]))) == ["Biscuit"])
            #expect(try await names(run(builder([.clause(F.tag("breed", ["Border Collie"]))]))) == ["Juniper"])
            #expect(try await names(run(builder([.clause(F.tag("breed", ["Jack Russell Terrier", "Pug"]))]))).count == 2)
            #expect(try await run(builder([.clause(F.tag("good_with", ["kids", "cats"], all: true))])).total == 7)
            #expect(try await names(run(builder([.clause(F.text("name", "b?sc*t", .wildcard))]))) == ["Biscuit"])
            #expect(try await names(run(builder([.clause(F.text(nil, "sweaters pillow"))]))) == ["Turnip"])
            #expect(try await names(run(builder([.clause(F.text("story", "velvet curtains", .phrase))]))) == ["Dumpling"])
            let union = builder([.clause(F.tag("breed", ["Pug"])), .group(RedisQueryBuilderGroup(match: .all, items: [
                .clause(F.tag("size", ["large"])), .clause(F.clause("age", .numeric(RedisQueryBuilderRange(maximum: 1)))),
            ]))], match: .any)
            #expect(Set(try await names(run(union))) == ["Pickles", "Olive", "Sprout"])
            var range = builder([.clause(F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(
                radius: 0.0001, vector: RedisQueryBuilderVector(source: .numbers(RedisSearchSampleData.dogs[0].personality), dimensions: 8), distanceAlias: "d"))))])
            range.options.dialect = 1
            #expect(try await names(run(range)) == ["Biscuit"])

            let ready = try await run(pups.sampleSearches[0].builder)
            #expect(Set(names(ready)) == ["Pretzel", "Nutmeg", "Taco", "Bean"])
            #expect(try await run(pups.sampleSearches[1].builder).total == 5)
            #expect(try await run(pups.sampleSearches[2].builder).documents.first?.key == RedisKey(namespace + "pup:1"))
            let fees = try await RedisSearch.aggregate(pups.sampleSearches[3].builder.command, session: session)
            #expect(fees.result.rows.count == 4)
        }
    }

    @Test("Every sample search reads back from its line, and the server reads every command the builder writes: catches round trips the server refuses",
          arguments: RedisSearchLive.protocols)
    func roundTripsAndExplain(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            let datasets = RedisSearchSampleData.datasets.map { $0.namespaced(namespace) }
            for dataset in datasets {
                let info = try await RedisIndexes.info(dataset.index.name, session: session)
                let fields = RedisQueryBuilder.fields(of: info)
                for sample in dataset.sampleSearches {
                    let read = try RedisQueryBuilder.reading(sample.builder.line, fields: fields)
                    #expect(read.command == sample.builder.command, "\(sample.title)")
                    #expect(await sample.builder.validateOnServer(session: session) == nil, "\(sample.title)")
                    #expect(sample.builder.problems(fields: fields).filter { $0.severity == .error }.isEmpty, "\(sample.title)")
                }
            }
            var missing = RedisQueryBuilder(index: namespace + "idx:dogs")
            missing.addClause(for: RedisQueryBuilderField(name: "story", type: .text))
            missing.updateClause(missing.root.items[0].id) { $0.condition = .missing }
            #expect(await missing.validateOnServer(session: session)?.kind == .needsIndexMissing)
            let plan = try await RedisSearch.explain(datasets[0].sampleSearches[0].builder.explainCommand, session: session)
            #expect(plan.kind == .intersect)
            let profile = try await RedisSearch.profile(datasets[0].sampleSearches[0].builder.command, session: session)
            #expect(profile.shards.first?.iterators != nil)
            guard case .search(let results) = profile.results else { Issue.record("Expected the search’s results"); return }
            #expect(results.total == 3)
            let limited = try await RedisSearch.profile(datasets[0].sampleSearches[4].builder.command, limited: true, session: session)
            guard case .aggregate(let rows) = limited.results else { Issue.record("Expected rows"); return }
            #expect(rows.rows.count == 4)
            await #expect(throws: RedisSearchError.self) {
                _ = try await RedisSearch.search(RedisCommand("FT.SEARCH", RedisArgument(namespace + "nope"), "*"), session: session)
            }
            do {
                _ = try await RedisIndexes.info(namespace + "nope", session: session)
            } catch let error as RedisSearchError {
                #expect(error.kind == .unknownIndex)
            }
        }
    }

    @Test("A cursor reads an aggregation’s rows in batches until they run out, and can be closed early", arguments: RedisSearchLive.protocols)
    func cursors(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            var builder = RedisQueryBuilder(index: namespace + "idx:dogs", mode: .aggregate)
            builder.addStep(.load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "name")])))
            builder.aggregateOptions.cursor = RedisAggregateCursorOptions(count: 6, maxIdle: 10_000)
            var page = try await RedisSearch.aggregate(builder.command, session: session)
            var rows = page.result.rows
            while let cursor = page.cursor {
                page = try await RedisSearch.readCursor(cursor, session: session)
                rows += page.result.rows
            }
            #expect(rows.count == 20)
            #expect(Set(rows.compactMap { $0.first?.text }).count == 20)
            let open = try await RedisSearch.aggregate(builder.command, session: session)
            let cursor = try #require(open.cursor)
            try await RedisSearch.deleteCursor(cursor, session: session)
            try await RedisSearch.deleteCursor(cursor, session: session)
        }
    }

    @Test("Browsing by values pages through keys up to the total", arguments: RedisSearchLive.protocols)
    func browsing(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            let index = namespace + "idx:dogs"
            var keys: [RedisKey] = []
            var offset: Int? = 0
            var pages = 0
            while let start = offset {
                let page = try await RedisSearch.browse(index: index, query: "", offset: start, limit: 7, session: session)
                #expect(page.total == 20)
                #expect(page.maxResults == 1_000_000)
                keys += page.keys
                offset = page.nextOffset
                pages += 1
            }
            #expect(pages == 3)
            #expect(Set(keys).count == 20)
            let small = try await RedisSearch.browse(index: index, query: "@size:{small}", session: session)
            #expect(small.total == 6 && small.keys.count == 6 && small.nextOffset == nil)
        }
    }

    @Test("An index with every option is made, read back the same, given a field, aliased and dropped with its documents: catches options lost on the way",
          arguments: RedisSearchLive.protocols)
    func indexLifecycle(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            let definition = RedisIndexDefinition(
                name: namespace + "idx:all", keyType: .hash, prefixes: [namespace + "all:", namespace + "every:"], filter: "@n>0", languageField: "lang",
                score: 0.5, scoreField: "score", maxTextFields: true, noFrequencies: true, stopwords: ["the", "a"], fields: [
                    RedisIndexField(identifier: "title", alias: "headline", type: .text, isSortable: true, isUnnormalized: true, indexesEmpty: true,
                                    indexesMissing: true, weight: 2.5, noStemming: true, phonetic: .english, withSuffixTrie: true),
                    RedisIndexField(identifier: "weight", type: .numeric, isSortable: true),
                    RedisIndexField(identifier: "tags", type: .tag, isSortable: true, indexesEmpty: true, withSuffixTrie: true, separator: ";",
                                    isCaseSensitive: true),
                    RedisIndexField(identifier: "n", type: .numeric, isSortable: true, isNotIndexed: true),
                    RedisIndexField(identifier: "g", type: .geo, indexesMissing: true),
                    RedisIndexField(identifier: "shape", type: .geoShape, geoShapeSystem: .flat),
                    RedisIndexField(identifier: "v", type: .vector, vector: RedisIndexVectorOptions(
                        algorithm: .hnsw, dataType: .float32, dimensions: 4, distanceMetric: .innerProduct, initialCapacity: 10, maxEdges: 8,
                        efConstruction: 100, efRuntime: 20, epsilon: 0.02)),
                    RedisIndexField(identifier: "svs", type: .vector, vector: RedisIndexVectorOptions(
                        algorithm: .svsVamana, dataType: .float16, dimensions: 8, distanceMetric: .l2, compression: .lvq8, graphMaxDegree: 24)),
                ])
            #expect(definition.problems(searchVersion: session.server.capabilities.searchVersion).filter { $0.severity == .error }.isEmpty)
            try await RedisIndexes.create(definition, session: session)
            let info = try await RedisIndexes.info(definition.name, session: session)
            #expect(info.definition.prefixes == definition.prefixes)
            #expect(info.definition.filter == "@n>0")
            #expect(info.definition.score == 0.5)
            #expect(info.definition.stopwords.map(Set.init) == ["the", "a"])
            // The hash field “weight” can’t follow a TEXT field (the server would read it as WEIGHT), so it’s written first.
            #expect(info.fields.map(\.name) == ["weight", "headline", "tags", "n", "g", "shape", "v", "svs"])
            let title = try #require(info.field(named: "headline"))
            #expect(title.weight == 2.5 && title.isSortable && title.isUnnormalized && title.noStemming && title.withSuffixTrie && title.indexesEmpty)
            #expect(info.field(named: "weight")?.type == .numeric)
            #expect(info.field(named: "tags")?.separator == ";")
            #expect(info.field(named: "n")?.isNotIndexed == true)
            #expect(info.field(named: "shape")?.geoShapeSystem == .flat)
            #expect(info.field(named: "v")?.vector?.maxEdges == 8)
            #expect(info.field(named: "svs")?.vector?.algorithm == .svsVamana)

            _ = try await session.send(RedisCommand("HSET", RedisArgument(namespace + "all:1"), "title", "A sunny walk", "weight", "3", "tags", "Fast;Small",
                                                    "n", "1"), database: 0)
            try await RedisSearchLive.waitForIndex(definition.name, documents: 1, session: session)
            try await RedisIndexes.addFields([RedisIndexField(identifier: "extra", type: .tag)], to: definition.name, session: session)
            #expect(try await RedisIndexes.info(definition.name, session: session).field(named: "extra")?.type == .tag)
            #expect(try await RedisIndexes.tagValues(index: definition.name, field: "tags", session: session) == [Data("Fast".utf8), Data("Small".utf8)])
            let alias = namespace + "alias"
            try await RedisIndexes.addAlias(alias, to: definition.name, session: session)
            #expect(try await RedisIndexes.info(alias, session: session).name == definition.name)
            try await RedisIndexes.updateAlias(alias, to: definition.name, session: session)
            try await RedisIndexes.deleteAlias(alias, session: session)
            await #expect(throws: RedisSearchError.self) { _ = try await RedisIndexes.info(alias, session: session) }
            let coverage = try await RedisIndexes.coverage(for: RedisKey(namespace + "all:1"), database: 0, session: session)
            #expect(coverage.indexes.map(\.name) == [definition.name])
            #expect(!coverage.canMakeSearchable)
            try await RedisIndexes.drop(definition.name, deletingDocuments: true, session: session)
            #expect(try await session.send(RedisCommand("EXISTS", RedisArgument(namespace + "all:1")), database: 0).int == 0)
            await #expect(throws: RedisSearchError.self) { try await RedisIndexes.create(RedisIndexDefinition(name: "", fields: []), session: session) }
        }
    }

    @Test("Fields are guessed from sample keys, with vector sizes from the data", arguments: RedisSearchLive.protocols)
    func inference(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            let dogs = try await RedisIndexes.inferFields(prefix: namespace + "dog:", keyType: .hash, sampleSize: 20, session: session)
            #expect(dogs.sampledKeys.count == 20)
            let types = Dictionary(uniqueKeysWithValues: dogs.suggestions.map { ($0.field.identifier, $0.field.type) })
            #expect(types == ["name": .text, "breed": .tag, "age": .numeric, "size": .tag, "weight": .numeric, "good_with": .tag, "story": .text,
                              "shelter": .tag, "location": .geo, "arrived": .numeric, "personality": .vector])
            #expect(dogs.suggestions.first { $0.field.type == .vector }?.field.vector?.dimensions == 8)
            let definition = dogs.definition(name: namespace + "idx:guessed")
            try await RedisIndexes.create(definition, session: session)
            #expect(try await RedisSearchLive.waitForIndex(definition.name, documents: 20, session: session).documentCount == 20)

            let pups = try await RedisIndexes.inferFields(prefix: namespace + "pup:", keyType: .json, session: session)
            let paths = Dictionary(uniqueKeysWithValues: pups.suggestions.map { ($0.field.identifier, $0.field.type) })
            #expect(paths["$.name"] == .text)
            #expect(paths["$.breed"] == .tag)
            #expect(paths["$.traits[*]"] == .tag)
            #expect(paths["$.vaccinated"] == .tag)
            #expect(paths["$.fee"] == .numeric)
            #expect(paths["$.foster.location"] == .geo)
            #expect(paths["$.personality"] == .vector)
            #expect(pups.suggestions.first { $0.field.identifier == "$.foster.city" }?.field.alias == "city")
            let one = try await RedisIndexes.inferFields(keys: [RedisKey(namespace + "dog:1")], prefix: namespace + "dog:", keyType: .hash, session: session)
            #expect(one.suggestions.count == 11)
        }
    }

    @Test("A vector taken from a document finds that document first, from hashes and JSON alike", arguments: RedisSearchLive.protocols)
    func vectorsFromDocuments(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            for (index, key, field, type) in [("idx:dogs", "dog:7", "personality", RedisIndexKeyType.hash), ("idx:pups", "pup:4", "$.personality", .json)] {
                let vector = try await RedisQueryBuilder.vector(fromKey: RedisKey(namespace + key), field: field, keyType: type, dataType: .float32,
                                                                dimensions: 8, session: session)
                #expect(vector.count == 8)
                var builder = RedisQueryBuilder(index: namespace + index)
                builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 2, vector: vector, scoreAlias: "distance")
                builder.options.sortBy = RedisQueryBuilderSort(field: "distance")
                let result = try await RedisSearch.search(builder.command, session: session)
                #expect(result.documents.first?.key == RedisKey(namespace + key))
            }
        }
    }

    @Test("Hybrid searches, GEO searches and the Workbench’s reading of replies work on the real server", arguments: RedisSearchLive.protocols)
    func hybridGeoAndInterpreting(_ preference: RedisProtocolPreference) async throws {
        try await RedisSearchLive.withNamespace(preference) { session, namespace in
            try await RedisSearchLive.loadSamples(namespace, session: session)
            let index = namespace + "idx:dogs"
            let blob = RedisQueryBuilderVectorEncoding.encode(RedisSearchSampleData.dogs[1].personality, as: .float32)
            let hybrid = RedisCommand("FT.HYBRID", RedisArgument(index), "SEARCH", "nap", "VSIM", "@personality", "$vec", "LIMIT", "0", "4",
                                      "PARAMS", "2", "vec", RedisArgument(blob))
            let rows = try await RedisSearch.hybrid(hybrid, session: session)
            #expect(rows.keys.count == 4)
            let profile = try await RedisSearch.profile(hybrid, session: session)
            #expect(profile.shards.first?.parts.count == 2)

            for dog in RedisSearchSampleData.dogs.prefix(5) {
                _ = try await session.send(RedisCommand("GEOADD", RedisArgument(namespace + "places"), RedisArgument(dog.longitude), RedisArgument(dog.latitude),
                                                        RedisArgument(dog.name)), database: 0)
            }
            let search = RedisCommand("GEOSEARCH", RedisArgument(namespace + "places"), "FROMLONLAT", "-122.6765", "45.5231", "BYRADIUS", "500", "km",
                                      "WITHCOORD", "WITHDIST", "ASC")
            let reply = try await session.send(search, database: 0)
            let points = try #require(RedisGeo.points(for: search, reply: reply))
            #expect(points.count == 5)
            #expect(points.allSatisfy { $0.hasCoordinates })
            guard case .geo(let interpreted) = RedisSearch.interpret(reply, for: search) else { Issue.record("Expected points"); return }
            #expect(interpreted == points)

            let info = RedisCommand("FT.INFO", RedisArgument(index))
            guard case .info(let read) = RedisSearch.interpret(try await session.send(info, database: 0), for: info) else {
                Issue.record("Expected the index’s info")
                return
            }
            #expect(read.name == index)
        }
    }
}
