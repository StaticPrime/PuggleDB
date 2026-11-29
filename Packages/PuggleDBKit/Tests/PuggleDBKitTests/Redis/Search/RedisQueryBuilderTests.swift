import Foundation
import Testing
@testable import PuggleDBKit

/// What the visual query builder writes: the query for each kind of clause, groups, vector searches, the search’s
/// options and an aggregation’s pipeline, as exact commands.
@Suite("Redis query builder commands", .timeLimit(.minutes(1)))
struct RedisQueryBuilderTests {
    private typealias F = RedisQueryBuilderFixtures

    private func query(_ clause: RedisQueryBuilderClause) -> String {
        F.builder([.clause(clause)]).query
    }

    @Test("An empty builder searches for everything")
    func empty() {
        let builder = RedisQueryBuilder(index: "idx:dogs")
        #expect(builder.query == "*")
        #expect(builder.line == "FT.SEARCH idx:dogs * DIALECT 2")
        #expect(builder.isEmpty)
        #expect(RedisQueryBuilder(index: "idx:dogs", mode: .aggregate).line == "FT.AGGREGATE idx:dogs * DIALECT 2")
    }

    @Test("Each text mode writes its own syntax, escaped: catches a word with punctuation split or read as syntax", arguments: [
        (RedisQueryBuilderTextMatch.Mode.words, "biscuit", "@name:biscuit"),
        (.words, "long nap", "@name:(long nap)"),
        (.words, "hello-world e.g.", "@name:(hello\\-world e\\.g\\.)"),
        (.phrase, "sunny \"spot\"", "@name:\"sunny \\\"spot\\\"\""),
        (.prefix, "bis", "@name:bis*"),
        (.suffix, "cuit", "@name:*cuit"),
        (.contains, "isc", "@name:*isc*"),
        (.wildcard, "B?s'c*", "@name:w'B?s\\'c*'"),
    ])
    func textModes(_ mode: RedisQueryBuilderTextMatch.Mode, _ text: String, _ expected: String) {
        #expect(query(F.text("name", text, mode)) == expected)
    }

    @Test("Fuzzy matches write 1 to 3 percent signs, and text without a field searches every TEXT field")
    func fuzzyAndFreeText() {
        #expect(query(F.text("story", "naap", .fuzzy, fuzziness: 2)) == "@story:%%naap%%")
        #expect(query(F.text("story", "naap", .fuzzy, fuzziness: 7)) == "@story:%%%naap%%%")
        #expect(query(F.text(nil, "nap")) == "nap")
        #expect(query(F.text(nil, "nap sunbeam")) == "(nap sunbeam)")
        #expect(query(F.text(nil, "long walks", .phrase)) == "\"long walks\"")
    }

    @Test("Tags are escaped, joined with | for any and written separately for all: catches Border Collie read as two values")
    func tags() {
        #expect(query(F.tag("breed", ["Border Collie", "Pug"])) == "@breed:{Border\\ Collie | Pug}")
        #expect(query(F.tag("breed", ["a,b.c-d@e:f"])) == "@breed:{a\\,b\\.c\\-d\\@e\\:f}")
        #expect(query(F.tag("breed", ["bea", "bor"], prefix: true)) == "@breed:{bea* | bor*}")
        #expect(query(F.tag("good_with", ["kids", "cats"], all: true)) == "(@good_with:{kids} @good_with:{cats})")
        #expect(query(F.tag("good_with", ["kids"], all: true)) == "@good_with:{kids}")
        #expect(query(F.tag("breed", ["star*"])) == "@breed:{star\\*}")
    }

    @Test("Ranges write their ends, exclusive ends with a parenthesis, missing ends as infinity: catches an exclusive end lost")
    func ranges() {
        #expect(query(F.clause("age", .numeric(RedisQueryBuilderRange(minimum: 1, maximum: 5, excludesMaximum: true)))) == "@age:[1 (5]")
        #expect(query(F.clause("age", .numeric(RedisQueryBuilderRange(maximum: 3)))) == "@age:[-inf 3]")
        #expect(query(F.clause("age", .numeric(RedisQueryBuilderRange(minimum: 2, excludesMinimum: true)))) == "@age:[(2 +inf]")
        #expect(query(F.clause("age", .numeric(RedisQueryBuilderRange()))) == "@age:[-inf +inf]")
        #expect(query(F.clause("weight", .numeric(.equal(to: 11.5)))) == "@weight:[11.5 11.5]")
        #expect(query(F.clause("arrived", .numeric(RedisQueryBuilderRange(minimum: 1_789_387_200)))) == "@arrived:[1789387200 +inf]")
    }

    @Test("Points, shapes, vector ranges, missing and empty values write their syntax, with shapes and vectors as parameters")
    func otherConditions() {
        #expect(query(F.clause("location", .geo(RedisQueryBuilderGeoRadius(longitude: -122.6765, latitude: 45.5231, radius: 10, unit: .kilometers))))
                == "@location:[-122.6765 45.5231 10 km]")
        let shape = F.builder([.clause(F.clause("area", .geoShape(RedisQueryBuilderGeoShape(relation: .contains, wkt: "POINT(1 1)"))))])
        #expect(shape.query == "@area:[CONTAINS $shape]")
        #expect(shape.parameters == [RedisQueryBuilderParameter(name: "shape", value: Data("POINT(1 1)".utf8))])
        #expect(shape.line == "FT.SEARCH idx:dogs \"@area:[CONTAINS $shape]\" PARAMS 2 shape \"POINT(1 1)\" DIALECT 2")
        let range = F.builder([.clause(F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(radius: 0.3, vector: F.vector(), distanceAlias: "dist"))))])
        #expect(range.query == "@personality:[VECTOR_RANGE 0.3 $vec] => { $YIELD_DISTANCE_AS: dist }")
        #expect(range.parameters.first?.value == RedisQueryBuilderVectorEncoding.encode(F.personality, as: .float32))
        #expect(range.parameters.first?.vectorType == .float32)
        let epsilon = F.clause("mood", .vectorRange(RedisQueryBuilderVectorRange(radius: 1, vector: F.vector([1, 2, 3, 4], type: .float16), epsilon: 0.01)))
        #expect(query(epsilon) == "@mood:[VECTOR_RANGE 1 $vec] => { $EPSILON: 0.01 }")
        #expect(query(F.clause("title", .missing)) == "ismissing(@title)")
        #expect(query(F.clause("kind", .empty(.tag))) == "@kind:{\"\"}")
        #expect(query(F.clause("title", .empty(.text))) == "@title:\"\"")
    }

    @Test("Negated, optional and weighted clauses write -, ~ and an attribute; a negated clause drops its weight")
    func flags() {
        #expect(query(F.tag("size", ["large"], negated: true)) == "-@size:{large}")
        #expect(query(F.clause("name", .text(RedisQueryBuilderTextMatch(text: "biscuit")), optional: true)) == "~@name:biscuit")
        #expect(query(F.clause("name", .text(RedisQueryBuilderTextMatch(text: "biscuit")), weight: 2)) == "@name:biscuit => { $weight: 2 }")
        #expect(query(F.clause("name", .text(RedisQueryBuilderTextMatch(text: "biscuit")), negated: true, weight: 2)) == "-@name:biscuit")
        let both = F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(radius: 0.2, vector: F.vector(), distanceAlias: "d")), weight: 1.5)
        #expect(query(both) == "@personality:[VECTOR_RANGE 0.2 $vec] => { $YIELD_DISTANCE_AS: d; $weight: 1.5 }")
    }

    @Test("Groups nest in parentheses, All with spaces and Any with bars, so the dialect’s precedence never matters: catches a b | c read differently")
    func groups() {
        let any = RedisQueryBuilderGroup(match: .any, items: [.clause(F.tag("size", ["small"])), .clause(F.tag("size", ["large"]))])
        let builder = F.builder([.clause(F.text("story", "nap")), .group(any)])
        #expect(builder.query == "@story:nap (@size:{small} | @size:{large})")
        let rootAny = F.builder([.clause(F.text("story", "nap")), .group(RedisQueryBuilderGroup(items: [.clause(F.tag("size", ["small"])),
                                                                                                         .clause(F.tag("breed", ["Pug"]))]))], match: .any)
        #expect(rootAny.query == "@story:nap | (@size:{small} @breed:{Pug})")
        var flagged = any
        flagged.isNegated = true
        #expect(F.builder([.group(flagged)]).query == "-(@size:{small} | @size:{large})")
        flagged.isNegated = false
        flagged.isOptional = true
        flagged.weight = 3
        #expect(F.builder([.group(flagged)]).query == "~(@size:{small} | @size:{large}) => { $weight: 3 }")
        let single = RedisQueryBuilderGroup(items: [.clause(F.tag("size", ["small"]))])
        #expect(F.builder([.group(single), .clause(F.text("story", "nap"))]).query == "(@size:{small}) @story:nap")
        var root = RedisQueryBuilderGroup(items: [.clause(F.tag("size", ["small"]))])
        root.isNegated = true
        #expect(RedisQueryBuilder(index: "i", root: root).query == "-(@size:{small})")
    }

    @Test("Switched-off and incomplete items are left out, and an empty group too: catches @breed:{} sent to the server")
    func leftOut() {
        var off = F.tag("size", ["small"])
        off.isEnabled = false
        let empty = RedisQueryBuilderGroup(match: .any, items: [.clause(F.tag("breed", []))])
        let builder = F.builder([.clause(off), .group(empty), .clause(F.text("story", "  ")), .clause(F.clause("location", .geo(RedisQueryBuilderGeoRadius(longitude: 1)))),
                                 .clause(F.clause("area", .geoShape(RedisQueryBuilderGeoShape()))), .clause(F.text("story", "nap"))])
        #expect(builder.query == "@story:nap")
        let nothing = F.builder([.clause(F.tag("breed", ["", ""]))])
        #expect(nothing.query == "*")
    }

    @Test("A vector search writes KNN after the filter (or *) with the vector as a parameter, and forces DIALECT 2: catches the blob put in the query")
    func vectorSearch() throws {
        var builder = RedisQueryBuilder(index: "idx:dogs")
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 3, vector: F.vector(), scoreAlias: "distance")
        builder.options.dialect = 1
        #expect(builder.query == "*=>[KNN 3 @personality $vec AS distance]")
        #expect(builder.effectiveDialect == 2)
        #expect(builder.formattedLines() == ["FT.SEARCH idx:dogs \"*=>[KNN 3 @personality $vec AS distance]\"", "  PARAMS 2 vec <vector: 8 × FLOAT32>",
                                             "  DIALECT 2"])
        #expect(builder.command.arguments[6] == RedisQueryBuilderVectorEncoding.encode(F.personality, as: .float32))
        #expect(try RedisCommandLine.split(builder.line) == builder.command.arguments)
        builder.root.items = [.clause(F.tag("size", ["small", "medium"]))]
        builder.vectorSearch?.efRuntime = 20
        builder.vectorSearch?.scoreAlias = nil
        #expect(builder.query == "(@size:{small | medium})=>[KNN 3 @personality $vec EF_RUNTIME 20]")
        #expect(builder.vectorSearch?.scoreName == "__personality_score")
        builder.root.items.append(.clause(F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(radius: 0.5, vector: F.vector())))))
        #expect(builder.query == "(@size:{small | medium} @personality:[VECTOR_RANGE 0.5 $vec])=>[KNN 3 @personality $vec2 EF_RUNTIME 20]")
        #expect(builder.parameters.map(\.name) == ["vec", "vec2"])
        builder.vectorSearch?.vector = RedisQueryBuilderVector(dimensions: 8)
        #expect(builder.query == "@size:{small | medium} @personality:[VECTOR_RANGE 0.5 $vec]")
    }

    @Test("Every FT.SEARCH option is written in its form: catches RETURN’s count, HIGHLIGHT’s tags or LIMIT’s defaults wrong")
    func searchOptions() {
        var builder = F.builder([.clause(F.text("story", "nap"))])
        builder.options = RedisQueryBuilderOptions(
            returnFields: [RedisQueryBuilderReturnField(field: "name"), RedisQueryBuilderReturnField(field: "$.foster.city", alias: "city")],
            sortBy: RedisQueryBuilderSort(field: "age", ascending: false), offset: 10, limit: 5, withScores: true, verbatim: true, noStopwords: true,
            inOrder: true, slop: 2, language: "english", scorer: "BM25STD",
            highlight: RedisQueryBuilderHighlight(fields: ["story"], openTag: "<b>", closeTag: "</b>"),
            summarize: RedisQueryBuilderSummarize(fields: ["story"], fragments: 1, length: 6, separator: "…"), timeout: 500, dialect: 3)
        #expect(builder.line == "FT.SEARCH idx:dogs @story:nap VERBATIM NOSTOPWORDS WITHSCORES INORDER SLOP 2 RETURN 4 name $.foster.city AS city "
                + "SUMMARIZE FIELDS 1 story FRAGS 1 LEN 6 SEPARATOR … HIGHLIGHT FIELDS 1 story TAGS <b> </b> LANGUAGE english SCORER BM25STD "
                + "SORTBY age DESC LIMIT 10 5 TIMEOUT 500 DIALECT 3")
        builder.options = RedisQueryBuilderOptions(returnFields: [RedisQueryBuilderReturnField(field: "name")], noContent: true,
                                                   highlight: RedisQueryBuilderHighlight())
        #expect(builder.line == "FT.SEARCH idx:dogs @story:nap NOCONTENT HIGHLIGHT DIALECT 2")
        #expect(builder.formattedLines() == ["FT.SEARCH idx:dogs @story:nap", "  NOCONTENT", "  HIGHLIGHT", "  DIALECT 2"])
    }

    @Test("An aggregation writes its steps in order, each reducer in its form: catches a reducer’s argument count wrong")
    func aggregation() throws {
        var builder = RedisQueryBuilder(index: "idx:dogs", mode: .aggregate, root: RedisQueryBuilderGroup(items: [.clause(F.tag("size", ["small"]))]))
        builder.pipeline = [
            RedisAggregateStep(operation: .load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "name"),
                                                                            RedisAggregateLoadField(property: "$.fee", alias: "price")]))),
            RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: "@age * 7", alias: "dog_years"))),
            RedisAggregateStep(operation: .filter("@dog_years >= 35")),
            RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["shelter"], reducers: [
                RedisAggregateReducer(function: .count, alias: "dogs"),
                RedisAggregateReducer(function: .countDistinct, property: "breed", alias: "breeds"),
                RedisAggregateReducer(function: .countDistinctish, property: "size"),
                RedisAggregateReducer(function: .sum, property: "weight", alias: "total"),
                RedisAggregateReducer(function: .min, property: "weight"),
                RedisAggregateReducer(function: .max, property: "weight"),
                RedisAggregateReducer(function: .average, property: "age", alias: "average"),
                RedisAggregateReducer(function: .standardDeviation, property: "age"),
                RedisAggregateReducer(function: .quantile, property: "age", quantile: 0.5, alias: "median"),
                RedisAggregateReducer(function: .toList, property: "name", alias: "names"),
                RedisAggregateReducer(function: .firstValue, property: "name", orderBy: "age", orderAscending: false, alias: "oldest"),
                RedisAggregateReducer(function: .randomSample, property: "name", sampleSize: 2, alias: "picks"),
            ]))),
            RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "dogs", ascending: false),
                                                                              RedisAggregateSortKey(property: "shelter")], max: 3))),
            RedisAggregateStep(operation: .limit(offset: 0, count: 2)),
        ]
        builder.aggregateOptions = RedisAggregateOptions(verbatim: true, addScores: true, scorer: "TFIDF", timeout: 100,
                                                         cursor: RedisAggregateCursorOptions(count: 6, maxIdle: 5000), dialect: 2)
        #expect(builder.formattedLines(collapsingVectors: true) == [
            "FT.AGGREGATE idx:dogs @size:{small}",
            "  VERBATIM", "  ADDSCORES", "  SCORER TFIDF",
            "  LOAD 4 @name $.fee AS price",
            "  APPLY \"@age * 7\" AS dog_years",
            "  FILTER \"@dog_years >= 35\"",
            "  GROUPBY 1 @shelter",
            "  REDUCE COUNT 0 AS dogs",
            "  REDUCE COUNT_DISTINCT 1 @breed AS breeds",
            "  REDUCE COUNT_DISTINCTISH 1 @size",
            "  REDUCE SUM 1 @weight AS total",
            "  REDUCE MIN 1 @weight",
            "  REDUCE MAX 1 @weight",
            "  REDUCE AVG 1 @age AS average",
            "  REDUCE STDDEV 1 @age",
            "  REDUCE QUANTILE 2 @age 0.5 AS median",
            "  REDUCE TOLIST 1 @name AS names",
            "  REDUCE FIRST_VALUE 4 @name BY @age DESC AS oldest",
            "  REDUCE RANDOM_SAMPLE 2 @name 2 AS picks",
            "  SORTBY 4 @dogs DESC @shelter ASC MAX 3",
            "  LIMIT 0 2",
            "  WITHCURSOR COUNT 6 MAXIDLE 5000",
            "  TIMEOUT 100",
            "  DIALECT 2",
        ])
        #expect(try RedisCommandLine.split(builder.line) == builder.command.arguments)
    }

    @Test("Incomplete and switched-off steps are left out, and LOAD * loads everything")
    func incompleteSteps() {
        var builder = RedisQueryBuilder(index: "i", mode: .aggregate)
        builder.pipeline = [
            RedisAggregateStep(operation: .load(RedisAggregateLoad(all: true))),
            RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: "@a", alias: ""))),
            RedisAggregateStep(operation: .filter(" ")),
            RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy())),
            RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: [], reducers: [RedisAggregateReducer(function: .sum),
                                                                                                  RedisAggregateReducer(function: .quantile, property: "a")]))),
            RedisAggregateStep(operation: .limit(offset: 0, count: 1), isEnabled: false),
        ]
        #expect(builder.line == "FT.AGGREGATE i * LOAD * GROUPBY 0 DIALECT 2")
    }

    @Test("Explain and profile commands keep the query, parameters and dialect: catches FT.EXPLAIN sent options it refuses")
    func explainAndProfile() {
        var builder = F.builder([.clause(F.clause("area", .geoShape(RedisQueryBuilderGeoShape(wkt: "POINT(1 1)"))))])
        builder.options.limit = 3
        builder.options.withScores = true
        #expect(builder.explainCommand.description == "FT.EXPLAIN idx:dogs \"@area:[WITHIN $shape]\" PARAMS 2 shape \"POINT(1 1)\" DIALECT 2")
        #expect(builder.profileCommand(limited: true).description
                == "FT.PROFILE idx:dogs SEARCH LIMITED QUERY \"@area:[WITHIN $shape]\" WITHSCORES LIMIT 0 3 PARAMS 2 shape \"POINT(1 1)\" DIALECT 2")
        builder.mode = .aggregate
        #expect(builder.profileCommand().description.hasPrefix("FT.PROFILE idx:dogs AGGREGATE QUERY"))
    }

    @Test("The stored form round-trips with its version, and a newer one is refused with a clear message")
    func storage() throws {
        var builder = F.builder([.clause(F.tag("size", ["small"])), .group(RedisQueryBuilderGroup(match: .any, items: [.clause(F.text(nil, "nap"))]))])
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 2, vector: RedisQueryBuilderVector(
            source: .key(RedisQueryBuilderVectorKey(key: Data([0xFF, 0x01]), field: "personality", bytes: Data([1, 2, 3, 4]))), dimensions: 1))
        builder.pipeline = [RedisAggregateStep(operation: .limit(offset: 0, count: 1))]
        let data = try builder.encoded()
        #expect(try RedisQueryBuilder.decode(data) == builder)
        let saved = try builder.savedSearch()
        #expect(saved.index == "idx:dogs" && saved.command == builder.line)
        #expect(try RedisQueryBuilder(savedSearch: saved) == builder)
        var json = try #require(String(data: data, encoding: .utf8))
        json = json.replacingOccurrences(of: "\"version\":1", with: "\"version\":99")
        #expect(throws: RedisQueryBuilderStorageError.newerVersion(99)) { try RedisQueryBuilder.decode(Data(json.utf8)) }
        #expect(RedisQueryBuilderStorageError.newerVersion(99).errorDescription?.contains("newer version of PuggleDB") == true)
        let handWritten = RedisSavedSearch(index: "idx:dogs", command: "FT.SEARCH idx:dogs @size:{small} DIALECT 2")
        #expect(try RedisQueryBuilder(savedSearch: handWritten).query == "@size:{small}")
    }

    @Test("The palette groups fields by type in the index list’s order")
    func palette() throws {
        let info = try RedisIndexInfo(reply: RedisSearchFixtures.reply("info-dogs", 2))
        let fields = RedisQueryBuilder.fields(of: info)
        let palette = RedisQueryBuilder.palette(for: fields)
        #expect(palette.map(\.type) == [.text, .tag, .numeric, .geo, .vector])
        #expect(palette[0].fields.map(\.name) == ["name", "story"])
        #expect(palette.last?.fields.first?.vector?.dimensions == 8)
        #expect(RedisQueryBuilder(index: info).index == "idx:dogs")
    }
}
