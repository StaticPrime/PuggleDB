import Foundation
import Testing
@testable import PuggleDBKit

/// Turning commands back into the builder: what the builder writes reads back to the same builder, hand-written
/// queries read when the builder can show them, and the rest say why not.
@Suite("Redis query builder reading", .timeLimit(.minutes(1)))
struct RedisQueryBuilderReadingTests {
    private typealias F = RedisQueryBuilderFixtures

    /// Builders covering every clause, flag, group, vector and option the builder writes.
    static let builders: [RedisQueryBuilder] = {
        var all: [RedisQueryBuilder] = []
        func add(_ items: [RedisQueryBuilderItem], match: RedisQueryBuilderGroup.Match = .all, _ change: (inout RedisQueryBuilder) -> Void = { _ in }) {
            var builder = F.builder(items, match: match)
            change(&builder)
            all.append(builder)
        }
        add([])
        for mode in RedisQueryBuilderTextMatch.Mode.allCases {
            add([.clause(F.text("name", mode == .words ? "long nap" : "a-b c\"d", mode, fuzziness: mode == .fuzzy ? 2 : 1))])
            add([.clause(F.text(nil, mode == .phrase ? "long walks" : "nap", mode, fuzziness: mode == .fuzzy ? 3 : 1))])
        }
        add([.clause(F.text("name", "biscuit"))])
        add([.clause(F.tag("breed", ["Border Collie", "Pug", "a,b|c{d}"]))])
        add([.clause(F.tag("breed", ["bea", "bor"], prefix: true))])
        add([.clause(F.tag("good_with", ["kids", "cats"], all: true))])
        add([.clause(F.clause("age", .numeric(RedisQueryBuilderRange(minimum: 1.5, excludesMinimum: true, maximum: 5, excludesMaximum: true))))])
        add([.clause(F.clause("age", .numeric(RedisQueryBuilderRange(maximum: -2))))])
        add([.clause(F.clause("age", .numeric(RedisQueryBuilderRange())))])
        add([.clause(F.clause("location", .geo(RedisQueryBuilderGeoRadius(longitude: -122.6765, latitude: 45.5231, radius: 2.5, unit: .miles))))])
        add([.clause(F.clause("area", .geoShape(RedisQueryBuilderGeoShape(relation: .disjoint, wkt: "POLYGON((0 0, 0 2, 2 2, 0 0))"))))])
        add([.clause(F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(radius: 0.25, vector: F.vector(), distanceAlias: "d", epsilon: 0.01))))])
        add([.clause(F.clause("title", .missing)), .clause(F.clause("kind", .empty(.tag))), .clause(F.clause("title", .empty(.text)))])
        add([.clause(F.tag("size", ["large"], negated: true)), .clause(F.clause("name", .text(RedisQueryBuilderTextMatch(text: "pip")), optional: true)),
             .clause(F.clause("story", .text(RedisQueryBuilderTextMatch(mode: .prefix, text: "nap")), weight: 2.5))])
        let any = RedisQueryBuilderGroup(match: .any, items: [.clause(F.tag("size", ["small"])), .clause(F.text("story", "nap"))], weight: 3)
        let negated = RedisQueryBuilderGroup(match: .all, items: [.clause(F.tag("breed", ["Pug"])), .group(any)], isNegated: true)
        add([.clause(F.text(nil, "sunny")), .group(negated), .group(RedisQueryBuilderGroup(items: [.clause(F.tag("size", ["medium"]))], isOptional: true))])
        add([.clause(F.tag("size", ["small"])), .group(RedisQueryBuilderGroup(items: [.clause(F.tag("breed", ["Pug"])), .clause(F.text("name", "pip"))]))],
            match: .any)
        add([.clause(F.tag("size", ["small", "medium"]))]) { builder in
            builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 3, vector: F.vector(), scoreAlias: "distance", efRuntime: 12)
            builder.options.sortBy = RedisQueryBuilderSort(field: "distance")
            builder.options.returnFields = [RedisQueryBuilderReturnField(field: "name"), RedisQueryBuilderReturnField(field: "distance")]
        }
        add([]) { builder in
            builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "mood", k: 1, vector: F.vector([0.5, -1, 2.25, 0], type: .float16))
        }
        add([.clause(F.text("story", "nap"))]) { builder in
            builder.options = RedisQueryBuilderOptions(
                returnFields: [RedisQueryBuilderReturnField(field: "name"), RedisQueryBuilderReturnField(field: "$.a.b", alias: "b")],
                sortBy: RedisQueryBuilderSort(field: "age", ascending: false), offset: 20, limit: 7, withScores: true, verbatim: true, noStopwords: true,
                inOrder: true, slop: 1, language: "german", scorer: "TFIDF",
                highlight: RedisQueryBuilderHighlight(fields: ["story", "name"], openTag: "[", closeTag: "]"),
                summarize: RedisQueryBuilderSummarize(fields: ["story"], fragments: 2, length: 10, separator: " … "), timeout: 250, dialect: 4)
        }
        add([.clause(F.text("story", "nap"))]) { builder in
            builder.options.noContent = true
            builder.options.highlight = RedisQueryBuilderHighlight()
            builder.options.summarize = RedisQueryBuilderSummarize()
            builder.options.dialect = 1
        }
        add([.clause(F.tag("size", ["small"]))]) { builder in
            builder.mode = .aggregate
            builder.pipeline = [
                RedisAggregateStep(operation: .load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "name"),
                                                                                RedisAggregateLoadField(property: "$.fee", alias: "price")]))),
                RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: "upper(@name)", alias: "shout"))),
                RedisAggregateStep(operation: .filter("@age > 2")),
                RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["shelter", "size"], reducers: RedisAggregateFunction.allCases.map { function in
                    RedisAggregateReducer(function: function, property: function == .count ? nil : "age", quantile: function == .quantile ? 0.9 : nil,
                                          sampleSize: function == .randomSample ? 3 : nil, orderBy: function == .firstValue ? "name" : nil,
                                          orderAscending: function == .firstValue ? true : nil, alias: function.rawValue.lowercased())
                }))),
                RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "count", ascending: false)], max: 5))),
                RedisAggregateStep(operation: .limit(offset: 1, count: 2)),
            ]
            builder.aggregateOptions = RedisAggregateOptions(verbatim: true, addScores: true, scorer: "BM25", timeout: 99,
                                                             cursor: RedisAggregateCursorOptions(count: 4, maxIdle: 1000), dialect: 3)
        }
        add([]) { builder in
            builder.mode = .aggregate
            builder.pipeline = [RedisAggregateStep(operation: .load(RedisAggregateLoad(all: true))),
                                RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy())),
                                RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["a"], reducers: [RedisAggregateReducer(function: .firstValue,
                                                                                                                                                property: "b")])))]
            builder.aggregateOptions.cursor = RedisAggregateCursorOptions()
        }
        return all
    }()

    @Test("Every command the builder writes reads back to the same builder and the same command: catches anything the reader loses",
          arguments: Array(builders.indices))
    func roundTrip(_ index: Int) throws {
        let builder = Self.builders[index]
        let read = try RedisQueryBuilder.reading(builder.line, fields: F.fields)
        #expect(read.withZeroIDs() == builder.withZeroIDs(), "\(builder.line)")
        #expect(read.command == builder.command)
    }

    @Test("Hand-written queries read into clauses: comparisons, parameters, field scopes, attributes and the KNN alias form", arguments: [
        ("FT.SEARCH i \"@age>=3 @age<5\" DIALECT 2", "@age:[3 +inf] @age:[-inf (5]"),
        ("FT.SEARCH i \"@age>3 @weight<=11.5 @age==4\" DIALECT 2", "@age:[(3 +inf] @weight:[-inf 11.5] @age:[4 4]"),
        ("FT.SEARCH i \"@age:[$lo $hi]\" PARAMS 4 lo 1 hi 5 DIALECT 2", "@age:[1 5]"),
        ("FT.SEARCH i \"@location:[$lon $lat 5 km]\" PARAMS 4 lon -122.5 lat 45 DIALECT 2", "@location:[-122.5 45 5 km]"),
        ("FT.SEARCH i \"@story:(long | nap)\" DIALECT 2", "@story:long | @story:nap"),
        ("FT.SEARCH i \"@story:(nap)\" DIALECT 2", "@story:nap"),
        ("FT.SEARCH i \"@name:biscuit=>{$weight:2.0}\" DIALECT 2", "@name:biscuit => { $weight: 2 }"),
        ("FT.SEARCH i \"@breed:{ pug | Beagle }\"", "@breed:{pug | Beagle}"),
        ("FT.SEARCH i \"*=>[KNN $k @personality $v]=>{$yield_distance_as: d}\" PARAMS 4 k 2 v abcdefghabcdefghabcdefghabcdefgh DIALECT 2",
         "*=>[KNN 2 @personality $vec AS d]"),
        ("FT.SEARCH i \"(@size:{small} | @size:{large}) => { $weight: 2 }\" DIALECT 2", "(@size:{small} | @size:{large}) => { $weight: 2 }"),
        ("FT.SEARCH i \"nap sunbeam\" DIALECT 2", "nap sunbeam"),
        ("FT.SEARCH i *", "*"),
        ("FT.SEARCH i \"@first\\\\ name:Pip\" DIALECT 2", "@first\\ name:Pip"),
    ])
    func handWritten(_ line: String, _ expected: String) throws {
        #expect(try RedisQueryBuilder.reading(line, fields: F.fields).query == expected)
    }

    @Test("The dialect decides how a b | c groups: catches DIALECT 1 queries read with DIALECT 2’s precedence")
    func precedence() throws {
        let two = try RedisQueryBuilder.reading("FT.SEARCH i \"@a:{x} @b:{y} | @c:{z}\" DIALECT 2")
        #expect(two.root.match == .any)
        #expect(two.query == "(@a:{x} @b:{y}) | @c:{z}")
        let one = try RedisQueryBuilder.reading("FT.SEARCH i \"@a:{x} @b:{y} | @c:{z}\"")
        #expect(one.root.match == .all)
        #expect(one.query == "@a:{x} (@b:{y} | @c:{z})")
        #expect(one.options.dialect == 1)
    }

    @Test("A group of plain words reads as one words clause, and single values of one tag field as one clause matching all of them")
    func normalizations() throws {
        let words = F.builder([.group(RedisQueryBuilderGroup(items: [.clause(F.text(nil, "nap")), .clause(F.text(nil, "sunbeam"))])), .clause(F.text("name", "pip"))])
        let readWords = try RedisQueryBuilder.reading(words.line)
        #expect(readWords.root.items.first?.clause?.condition == .text(RedisQueryBuilderTextMatch(text: "nap sunbeam")))
        #expect(readWords.command == words.command)
        let tags = F.builder([.group(RedisQueryBuilderGroup(items: [.clause(F.tag("good_with", ["kids"])), .clause(F.tag("good_with", ["cats"]))]))])
        let readTags = try RedisQueryBuilder.reading(tags.line)
        #expect(readTags.root.items.first?.clause?.condition == .tag(RedisQueryBuilderTagMatch(values: ["kids", "cats"], matchesAll: true)))
    }

    @Test("Vectors read from parameters as their numbers, in the field’s type, and as a blob when they don’t fit the field")
    func vectors() throws {
        let blob = RedisQueryBuilderVectorEncoding.encode(F.personality, as: .float32)
        let command = RedisCommand("FT.SEARCH", "idx:dogs", "*=>[KNN 3 @personality $v AS d]", "PARAMS", "2", "v", RedisArgument(blob), "DIALECT", "2")
        let read = try RedisQueryBuilder.reading(command, fields: F.fields)
        #expect(read.vectorSearch?.vector.source == .numbers(F.personality))
        #expect(read.vectorSearch?.vector.dimensions == 8)
        let odd = RedisCommand("FT.SEARCH", "idx:dogs", "*=>[KNN 3 @personality $v]", "PARAMS", "2", "v", RedisArgument(Data([1, 2, 3])), "DIALECT", "2")
        #expect(try RedisQueryBuilder.reading(odd, fields: F.fields).vectorSearch?.vector.source == .blob(Data([1, 2, 3])))
        let unknownField = RedisCommand("FT.SEARCH", "x", "*=>[KNN 3 @v $v]", "PARAMS", "2", "v", RedisArgument(blob), "DIALECT", "2")
        #expect(try RedisQueryBuilder.reading(unknownField).vectorSearch?.vector.dataType == .float32)
    }

    @Test("What the builder can’t show is refused with the reason: catches a hand-written search silently changed", arguments: [
        ("GET key", "Only FT.SEARCH"),
        ("FT.SEARCH i", "needs an index and a query"),
        ("FT.SEARCH i * INKEYS 1 a", "INKEYS"),
        ("FT.SEARCH i * WITHSORTKEYS", "WITHSORTKEYS"),
        ("FT.SEARCH i * SORTBY a ASC WITHCOUNT", "WITHCOUNT"),
        ("FT.SEARCH i * RETURN 3 a", "RETURN needs"),
        ("FT.SEARCH i \"@t:{*gle}\" DIALECT 2", "suffix"),
        ("FT.SEARCH i \"@t:{a* | b}\" DIALECT 2", "mixes prefixes"),
        ("FT.SEARCH i \"@a:x *\" DIALECT 2", "“*” can only be the whole query"),
        ("FT.SEARCH i \"@a:[VECTOR_RANGE 1 $v]\" DIALECT 2", "PARAMS doesn’t give it"),
        ("FT.SEARCH i \"(@a:{x}\" DIALECT 2", "parenthesis isn’t closed"),
        ("FT.SEARCH i \"@a:x) b\" DIALECT 2", "isn’t opened"),
        ("FT.SEARCH i \"@a:x => { $slop: 1 }\" DIALECT 2", "$slop"),
        ("FT.SEARCH i \"@a!=3\" DIALECT 2", "!="),
        ("FT.SEARCH i \"@a:[1 2 3]\" DIALECT 2", "A range is written"),
        ("FT.SEARCH i \"a | | b\" DIALECT 2", "nothing before it"),
        ("FT.SEARCH i \"*=>[RANGE 3 @v $v]\" PARAMS 2 v x DIALECT 2", "Only KNN"),
        ("FT.AGGREGATE i * GROUPBY 1 @a REDUCE COLLECT 2 FIELDS * AS x", "COLLECT"),
        ("FT.AGGREGATE i * REDUCE COUNT 0", "doesn’t follow a GROUPBY"),
        ("FT.AGGREGATE i * FORMAT EXPAND", "FORMAT"),
        ("FT.SEARCH i \"open", "quote isn’t closed"),
    ])
    func refusals(_ line: String, _ reason: String) {
        do {
            _ = try RedisQueryBuilder.reading(line)
            Issue.record("\(line) shouldn’t read")
        } catch let error as RedisQueryBuilderReadingError {
            #expect(error.reason.contains(reason), "\(error.reason)")
            #expect(error.errorDescription?.hasSuffix("Keep editing it as text.") == true)
        } catch {
            Issue.record("Unexpected \(error)")
        }
    }

    @Test("Reading text back keeps the IDs of unchanged items and a vector taken from a document: catches the selection jumping after an edit")
    func keepingIDs() throws {
        var builder = F.builder([.clause(F.tag("size", ["small"])), .group(RedisQueryBuilderGroup(match: .any, items: [.clause(F.text("story", "nap")),
                                                                                                                        .clause(F.text("name", "pip"))]))])
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 2, vector: RedisQueryBuilderVector(
            source: .key(RedisQueryBuilderVectorKey(key: Data("dog:1".utf8), field: "personality",
                                                    bytes: RedisQueryBuilderVectorEncoding.encode(F.personality, as: .float32))), dimensions: 8))
        builder.mode = .aggregate
        builder.pipeline = [RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["size"], reducers: [RedisAggregateReducer(function: .count, alias: "n")])))]
        let edited = builder.line.replacingOccurrences(of: "@size:{small}", with: "@size:{large}")
        let read = try builder.reading(edited, fields: F.fields)
        #expect(read.root.id == builder.root.id)
        #expect(read.root.items[0].id != builder.root.items[0].id)
        #expect(read.root.items[1].id == builder.root.items[1].id)
        #expect(read.root.items[1].group?.items.map(\.id) == builder.root.items[1].group?.items.map(\.id))
        #expect(read.vectorSearch?.vector.source == builder.vectorSearch?.vector.source)
        #expect(read.pipeline.map(\.id) == builder.pipeline.map(\.id))
        guard case .groupBy(let before) = builder.pipeline[0].operation, case .groupBy(let after) = read.pipeline[0].operation else {
            Issue.record("Expected GROUPBY steps")
            return
        }
        #expect(before.reducers.map(\.id) == after.reducers.map(\.id))
    }
}
