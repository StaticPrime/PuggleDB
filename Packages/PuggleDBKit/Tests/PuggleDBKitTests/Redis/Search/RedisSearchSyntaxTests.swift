import Foundation
import Testing
@testable import PuggleDBKit

/// The query language’s escaping rules and the editor’s completion helpers.
@Suite("Redis search syntax and completion", .timeLimit(.minutes(1)))
struct RedisSearchSyntaxTests {
    @Test("Terms and tags escape ASCII punctuation and spaces, and nothing else: catches é or digits escaped, or a hyphen left as a negation",
          arguments: [
            ("Border Collie", "Border\\ Collie"),
            ("a,b.c<d>e{f}g[h]i\"j'k:l;m!n@o#p$q%r^s&t*u(v)w-x+y=z~|/\\?", "a\\,b\\.c\\<d\\>e\\{f\\}g\\[h\\]i\\\"j\\'k\\:l\\;m\\!n\\@o\\#p\\$q\\%r\\^s\\&t\\*u\\(v\\)w\\-x\\+y\\=z\\~\\|\\/\\\\\\?"),
            ("café_2024", "café_2024"),
            ("tab\there", "tab\\\there"),
            ("", ""),
          ])
    func escaping(_ text: String, _ expected: String) {
        #expect(RedisSearchSyntax.escapeTerm(text) == expected)
        #expect(RedisSearchSyntax.escapeTag(text) == expected)
        #expect(RedisSearchSyntax.unescape(expected) == text)
    }

    @Test("Phrases, patterns, field names, index names and SCAN prefixes are each quoted their own way")
    func quoting() {
        #expect(RedisSearchSyntax.quotePhrase("say \"hi\" \\ now") == "\"say \\\"hi\\\" \\\\ now\"")
        #expect(RedisSearchSyntax.quoteWildcard("it's a\\b*") == "w'it\\'s a\\\\b*'")
        #expect(RedisSearchSyntax.fieldReference("first name") == "@first\\ name")
        #expect(RedisSearchSyntax.fieldReference("good_with") == "@good_with")
        #expect(RedisSearchSyntax.quoteIndexName("idx:dogs") == "idx:dogs")
        #expect(RedisSearchSyntax.quoteIndexName("my index") == "\"my index\"")
        #expect(RedisSearchSyntax.quoteIndexName("") == "\"\"")
        #expect(RedisSearchSyntax.scanPattern(forPrefix: "dog[1]*?:") == "dog\\[1\\]\\*\\?:*")
        #expect(RedisSearchSyntax.scanPattern(forPrefix: "") == "*")
        #expect(RedisSearchSyntax.isValidParameterName("vec_2") && !RedisSearchSyntax.isValidParameterName("vec-2") && !RedisSearchSyntax.isValidParameterName(""))
        #expect(RedisSearchSyntax.number(.infinity) == "+inf" && RedisSearchSyntax.number(-.infinity) == "-inf" && RedisSearchSyntax.number(3) == "3")
        #expect(RedisSearchSyntax.unescape("dangling\\") == "dangling\\")
    }

    @Test("Commands name their index at a known position, including FT.CURSOR’s and alias commands’")
    func indexPositions() {
        func args(_ words: String...) -> [Data] { words.map { Data($0.utf8) } }
        #expect(RedisSearchCompletion.indexName(in: args("ft.search", "idx:dogs", "*")) == "idx:dogs")
        #expect(RedisSearchCompletion.indexName(in: args("FT.CURSOR", "READ", "idx:pups", "12")) == "idx:pups")
        #expect(RedisSearchCompletion.indexName(in: args("FT.ALIASADD", "dogs", "idx:dogs")) == "idx:dogs")
        #expect(RedisSearchCompletion.indexName(in: args("FT.SEARCH")) == nil)
        #expect(RedisSearchCompletion.indexName(in: args("GET", "k")) == nil)
        #expect(RedisSearchCompletion.commandsWithFields.contains("FT.AGGREGATE"))
    }

    @Test("Each field type inserts its own snippet with the part to type over selected: catches the placeholder range off by the escapes")
    func snippets() {
        let fields = [
            RedisIndexField(identifier: "$.breed", alias: "breed", type: .tag),
            RedisIndexField(identifier: "story", type: .text, isSortable: true),
            RedisIndexField(identifier: "age", type: .numeric),
            RedisIndexField(identifier: "location", type: .geo),
            RedisIndexField(identifier: "area", type: .geoShape),
            RedisIndexField(identifier: "personality", type: .vector),
            RedisIndexField(identifier: "first name", type: .tag),
        ]
        let items = RedisSearchCompletion.fieldItems(fields, context: .query)
        func hole(_ item: RedisSearchCompletionItem) -> String {
            let characters = Array(item.text)
            return String(characters[item.placeholder!])
        }
        #expect(items.map(\.text) == ["@breed:{tag}", "@story:(term)", "@age:[min max]", "@location:[lon lat radius unit]", "@area:[WITHIN $shape]",
                                      "@personality $vector", "@first\\ name:{tag}"])
        #expect(items.map(hole) == ["tag", "term", "min max", "lon lat radius unit", "$shape", "vector", "tag"])
        #expect(items[1].detail == "TEXT, sortable")
        #expect(items.allSatisfy { $0.kind == .field })
        #expect(RedisSearchCompletion.fieldItems(fields, context: .property).first?.text == "@breed")
        #expect(RedisSearchCompletion.fieldItems(fields, context: .name).first?.text == "breed")
    }

    @Test("Index names, functions and reducers are offered, quoted and placed as the editor needs")
    func items() {
        let indexes = RedisSearchCompletion.indexItems(["idx:dogs", "my index", ""])
        #expect(indexes.map(\.text) == ["idx:dogs", "\"my index\"", "\"\""])
        #expect(indexes.map(\.label) == ["idx:dogs", "my index", "(empty name)"])
        let functions = RedisSearchCompletion.functionItems()
        let upper = functions.first { $0.label == "upper" }
        #expect(upper?.text == "upper()" && upper?.placeholder == 6..<6 && upper?.detail == "upper(s)")
        #expect(functions.count == RedisAggregateExpressionFunction.all.count)
        #expect(Set(functions.map(\.label)).count == functions.count)
        let reducers = RedisSearchCompletion.reducerItems()
        #expect(reducers.map(\.label) == RedisAggregateFunction.allCases.map(\.rawValue))
        #expect(reducers.allSatisfy { $0.detail?.hasSuffix(".") == true })
    }
}

/// Fields guessed from data, without a server.
@Suite("Redis index field guesses", .timeLimit(.minutes(1)))
struct RedisIndexInferenceTests {
    private func hash(_ pairs: [(String, Data)]) -> [(field: Data, value: Data)] {
        pairs.map { (field: Data($0.0.utf8), value: $0.1) }
    }

    @Test("Hash values suggest their types: blobs are vectors sized from their bytes, points GEO, numbers NUMERIC, names and prose TEXT, the rest TAG")
    func hashes() {
        let vector = RedisQueryBuilderVectorEncoding.encode([0.1, 0.2, 0.3], as: .float32)
        // Each double’s low word reads as a FLOAT32 too tiny to be real, so only FLOAT64 makes sense of them.
        let doubles = RedisQueryBuilderVectorEncoding.encode([1.0000000000000002, 2.0000000000000004], as: .float64)
        let samples = [
            hash([("name", Data("Biscuit".utf8)), ("breed", Data("Beagle".utf8)), ("age", Data("3".utf8)), ("where", Data("-122.6,45.5".utf8)),
                  ("story", Data("Follows his nose everywhere and howls a little song.".utf8)), ("good_with", Data("kids,dogs".utf8)),
                  ("embedding", vector), ("big", doubles), ("shape", Data("POINT(1 2)".utf8)), ("mixed", Data("x".utf8)), ("raw", Data([0x00, 0x01])),
                  ("text_vector", Data("[0.1, 0.2]".utf8)), ("semis", Data("a;b".utf8))]),
            hash([("name", Data("Maple".utf8)), ("breed", Data("Golden Retriever".utf8)), ("age", Data("8.5".utf8)), ("where", Data("-122.3,47.6".utf8)),
                  ("embedding", vector), ("mixed", Data([0xFF, 0xFE, 0x00, 0x01])), ("empty", Data())]),
        ]
        let inference = RedisIndexInference.hashes(samples, keys: [RedisKey("dog:1"), RedisKey("dog:2")], prefix: "dog:")
        let types = Dictionary(uniqueKeysWithValues: inference.suggestions.map { ($0.field.identifier, $0.field.type) })
        #expect(types == ["name": .text, "breed": .tag, "age": .numeric, "where": .geo, "story": .text, "good_with": .tag, "embedding": .vector,
                          "big": .vector, "shape": .geoShape, "semis": .tag])
        let embedding = inference.suggestions.first { $0.field.identifier == "embedding" }
        #expect(embedding?.field.vector?.dimensions == 3)
        #expect(embedding?.field.vector?.dataType == .float32)
        #expect(embedding?.samples == ["[0.1, 0.2, 0.3] (3 numbers)"])
        #expect(inference.suggestions.first { $0.field.identifier == "big" }?.field.vector?.dataType == .float64)
        #expect(inference.suggestions.first { $0.field.identifier == "semis" }?.field.separator == ";")
        #expect(inference.suggestions.first { $0.field.identifier == "breed" }?.samples == ["Beagle", "Golden Retriever"])
        let skipped = Dictionary(uniqueKeysWithValues: inference.skipped.map { ($0.identifier, $0.reason) })
        #expect(skipped.keys.sorted() == ["empty", "mixed", "raw", "text_vector"])
        #expect(skipped["text_vector"]?.contains("binary FLOAT32") == true)
        let definition = inference.definition(name: "idx:dog")
        #expect(definition.prefixes == ["dog:"] && definition.fields.count == 10)
        #expect(definition.canCreate())
    }

    @Test("JSON documents suggest JSONPaths: nested values, tag arrays with [*], number arrays as vectors, booleans as tags, unique names")
    func json() {
        let documents = [
            #"[{"name":"Fennel","age":0.4,"vaccinated":true,"traits":["fluffy","curious"],"foster":{"city":"Portland","location":"-122.6,45.5"},"#
                + #""personality":[0.9,0.8,0.7],"note":null,"items":[{"toy":"ball","price":3}],"odd key":"x","mixed":[1,"a"]}]"#,
            #"{"name":"Marble","age":1,"vaccinated":false,"traits":["spotty"],"foster":{"city":"Seattle","location":"-122.3,47.6"},"personality":[0.1,0.2,0.3],"#
                + #""city":"Lyon","items":[{"toy":"rope","price":4.5}],"lengths":[1,2],"mixed":[2,"b"]}"#,
            #"{"lengths":[1,2,3]}"#,
            "not json",
        ].map { Data($0.utf8) }
        let inference = RedisIndexInference.json(documents, prefix: "pup:")
        let fields = Dictionary(uniqueKeysWithValues: inference.suggestions.map { ($0.field.identifier, $0.field) })
        #expect(fields["$.name"]?.type == .text)
        #expect(fields["$.name"]?.alias == nil || fields["$.name"]?.alias == "name")
        #expect(fields["$.age"]?.type == .numeric)
        #expect(fields["$.vaccinated"]?.type == .tag)
        #expect(fields["$.traits[*]"]?.type == .tag)
        #expect(fields["$.foster.city"]?.type == .tag)
        #expect(fields["$.foster.location"]?.type == .geo)
        #expect(fields["$.personality"]?.type == .vector)
        #expect(fields["$.personality"]?.vector?.dimensions == 3)
        #expect(fields["$.items[*].toy"]?.type == .tag)
        #expect(fields["$.items[*].price"]?.type == .numeric)
        #expect(fields["$[\"odd key\"]"]?.alias == "odd_key")
        #expect(Set(inference.suggestions.compactMap(\.field.alias)).count == inference.suggestions.compactMap(\.field.alias).count)
        #expect(fields["$.foster.city"]?.alias == "city")
        #expect(fields["$.city"]?.alias == "city_2" || fields["$.foster.city"]?.alias == "foster_city")
        let skipped = Set(inference.skipped.map(\.identifier))
        #expect(skipped.contains("$.note") && skipped.contains("$.lengths") && skipped.contains("$.mixed"))
        #expect(inference.keyType == .json && inference.prefix == "pup:")
    }
}
