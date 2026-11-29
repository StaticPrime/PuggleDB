import Foundation
import Testing
@testable import PuggleDBKit

/// The FT.CREATE builder: every option written in the order the server reads it, a readable preview, fields ordered
/// so a hash field named like an option isn’t misread, and problems found before anything is sent.
@Suite("Redis index definitions", .timeLimit(.minutes(1)))
struct RedisIndexDefinitionTests {
    @Test("The sample hash index writes exactly the command it was captured with")
    func sampleIndex() {
        let line = RedisSearchSampleData.adoptableDogs.index.command.description
        #expect(line == "FT.CREATE idx:dogs ON HASH PREFIX 1 dog: SCHEMA name TEXT SORTABLE breed TAG SORTABLE age NUMERIC SORTABLE size TAG "
                + "weight NUMERIC good_with TAG story TEXT shelter TAG location GEO arrived NUMERIC SORTABLE personality VECTOR FLAT 6 TYPE FLOAT32 "
                + "DIM 8 DISTANCE_METRIC COSINE")
        let pups = RedisSearchSampleData.fosterPuppies.index.command.description
        #expect(pups.contains("$.traits[*] AS traits TAG"))
        #expect(pups.hasSuffix("$.personality AS personality VECTOR HNSW 6 TYPE FLOAT32 DIM 8 DISTANCE_METRIC COSINE"))
    }

    @Test("Every index option is written, in order, and stop words can be turned off: catches STOPWORDS 0 dropped as no option")
    func options() {
        let definition = RedisIndexDefinition(name: "idx", keyType: .json, prefixes: ["a:", "", "b:"], filter: "@n>0", language: "german",
                                              languageField: "lang", score: 0.5, scoreField: "s", payloadField: "p", maxTextFields: true,
                                              temporarySeconds: 3600, noOffsets: true, noHighlights: true, noFields: true, noFrequencies: true,
                                              stopwords: [], skipInitialScan: true, indexesAll: true,
                                              fields: [RedisIndexField(identifier: "$.t", alias: "t", type: .text)])
        #expect(definition.command.description == "FT.CREATE idx ON JSON PREFIX 2 a: b: FILTER @n>0 LANGUAGE german LANGUAGE_FIELD lang SCORE 0.5 "
                + "SCORE_FIELD s PAYLOAD_FIELD p MAXTEXTFIELDS TEMPORARY 3600 NOOFFSETS NOHL NOFIELDS NOFREQS STOPWORDS 0 SKIPINITIALSCAN "
                + "INDEXALL ENABLE SCHEMA $.t AS t TEXT")
        #expect(RedisIndexDefinition(name: "i", stopwords: ["a", "the"], fields: [RedisIndexField(identifier: "x", type: .tag)]).command.description
                == "FT.CREATE i ON HASH STOPWORDS 2 a the SCHEMA x TAG")
    }

    @Test("Field options come in the order the server reads them: type options, then INDEXEMPTY and INDEXMISSING, then SORTABLE UNF, then NOINDEX",
          arguments: [
            (RedisIndexField(identifier: "t", alias: "title", type: .text, isSortable: true, isUnnormalized: true, indexesEmpty: true, indexesMissing: true,
                             weight: 2.5, noStemming: true, phonetic: .french, withSuffixTrie: true),
             "t AS title TEXT WEIGHT 2.5 NOSTEM PHONETIC dm:fr WITHSUFFIXTRIE INDEXEMPTY INDEXMISSING SORTABLE UNF"),
            (RedisIndexField(identifier: "g", type: .tag, isSortable: true, isNotIndexed: true, separator: ";", isCaseSensitive: true),
             "g TAG SEPARATOR ; CASESENSITIVE SORTABLE NOINDEX"),
            (RedisIndexField(identifier: "g", type: .tag, separator: ","), "g TAG"),
            (RedisIndexField(identifier: "t", type: .text, weight: 1), "t TEXT"),
            (RedisIndexField(identifier: "n", type: .numeric, isSortable: true, indexesEmpty: true, indexesMissing: true), "n NUMERIC INDEXMISSING SORTABLE"),
            (RedisIndexField(identifier: "s", type: .geoShape, indexesMissing: true, geoShapeSystem: .flat), "s GEOSHAPE FLAT INDEXMISSING"),
            (RedisIndexField(identifier: "v", type: .vector, isSortable: true, indexesMissing: true, vector: RedisIndexVectorOptions(
                algorithm: .hnsw, dataType: .float16, dimensions: 8, distanceMetric: .l2, initialCapacity: 100, blockSize: 5, maxEdges: 16,
                efConstruction: 200, efRuntime: 10, epsilon: 0.01)),
             "v VECTOR HNSW 16 TYPE FLOAT16 DIM 8 DISTANCE_METRIC L2 INITIAL_CAP 100 M 16 EF_CONSTRUCTION 200 EF_RUNTIME 10 EPSILON 0.01 INDEXMISSING"),
            (RedisIndexField(identifier: "f", type: .vector, vector: RedisIndexVectorOptions(algorithm: .flat, dimensions: 4, initialCapacity: 10,
                                                                                               blockSize: 20, maxEdges: 3, epsilon: 1)),
             "f VECTOR FLAT 10 TYPE FLOAT32 DIM 4 DISTANCE_METRIC COSINE INITIAL_CAP 10 BLOCK_SIZE 20"),
            (RedisIndexField(identifier: "z", type: .vector, vector: RedisIndexVectorOptions(
                algorithm: .svsVamana, dimensions: 8, distanceMetric: .innerProduct, epsilon: 0.01, compression: .leanVec4x8, constructionWindowSize: 100,
                graphMaxDegree: 24, searchWindowSize: 12, trainingThreshold: 1024, reducedDimensions: 4)),
             "z VECTOR SVS-VAMANA 20 TYPE FLOAT32 DIM 8 DISTANCE_METRIC IP COMPRESSION LeanVec4x8 CONSTRUCTION_WINDOW_SIZE 100 GRAPH_MAX_DEGREE 24 "
                + "SEARCH_WINDOW_SIZE 12 EPSILON 0.01 TRAINING_THRESHOLD 1024 REDUCE 4"),
          ])
    func fieldArguments(_ field: RedisIndexField, _ expected: String) {
        #expect(field.arguments.joined(separator: " ") == expected)
    }

    @Test("A hash field named like an option moves where the field before it can’t take that option: catches weight read as TEXT’s WEIGHT")
    func ordering() {
        func names(_ fields: [RedisIndexField]) -> [String] { RedisIndexDefinition(name: "i", fields: fields).schemaOrder.fields.map(\.identifier) }
        let text = RedisIndexField(identifier: "title", type: .text)
        let weight = RedisIndexField(identifier: "weight", type: .numeric)
        let tag = RedisIndexField(identifier: "breed", type: .tag)
        #expect(names([text, weight, tag]) == ["weight", "title", "breed"])
        #expect(names([tag, weight, text]) == ["breed", "weight", "title"])
        let sortable = RedisIndexField(identifier: "sortable", type: .tag)
        let separator = RedisIndexField(identifier: "Separator", type: .numeric)
        let vector = RedisIndexField(identifier: "v", type: .vector, vector: RedisIndexVectorOptions(dimensions: 2))
        let order = names([text, tag, separator, sortable, vector])
        #expect(order.first == "sortable" || order[order.firstIndex(of: "sortable")! - 1] == "v")
        let separatorIndex = order.firstIndex(of: "Separator")!
        #expect(separatorIndex == 0 || order[separatorIndex - 1] != "breed")
        let definition = RedisIndexDefinition(name: "i", fields: [text, RedisIndexField(identifier: "indexmissing", type: .tag),
                                                                RedisIndexField(identifier: "SORTABLE", type: .text)])
        #expect(definition.schemaOrder.unresolved.count == 1)
        #expect(definition.problems().contains { $0.severity == .error && $0.message.contains("named like an option") })
        let json = RedisIndexDefinition(name: "j", keyType: .json, fields: [text, RedisIndexField(identifier: "$.weight", alias: "weight", type: .numeric)])
        #expect(json.schemaOrder.fields.map(\.identifier) == ["title", "$.weight"])
        #expect(RedisIndexDefinition.alterCommand(index: "i", adding: [text, weight], skipInitialScan: true).description
                == "FT.ALTER i SKIPINITIALSCAN SCHEMA ADD weight NUMERIC title TEXT")
    }

    @Test("The preview puts each option and field on its own line and reads back as the same command")
    func preview() throws {
        let preview = RedisSearchSampleData.fosterPuppies.index.preview
        let lines = preview.split(separator: "\n").map(String.init)
        #expect(lines.first == "FT.CREATE idx:pups")
        #expect(lines[1] == "  ON JSON")
        #expect(lines[2] == "  PREFIX 1 pup:")
        #expect(lines[3] == "  SCHEMA")
        #expect(lines.contains("    $.traits[*] AS traits TAG"))
        #expect(lines.contains("    $.personality AS personality VECTOR HNSW 6"))
        #expect(lines.contains("      TYPE FLOAT32"))
        #expect(lines.last == "      DISTANCE_METRIC COSINE")
        let joined = try lines.flatMap { try RedisCommandLine.split($0) }
        #expect(joined == RedisSearchSampleData.fosterPuppies.index.command.arguments)
        let spaced = RedisIndexDefinition(name: "my index", prefixes: ["a b:"], fields: [RedisIndexField(identifier: "first name", type: .text)])
        #expect(spaced.preview == "FT.CREATE \"my index\"\n  ON HASH\n  PREFIX 1 \"a b:\"\n  SCHEMA\n    \"first name\" TEXT")
    }

    @Test("Problems are found before sending: no fields, duplicate names, missing dimensions, SVS types, options that can’t go together")
    func problems() {
        #expect(RedisIndexDefinition(name: "i").problems().contains { $0.severity == .error && $0.message == "Add at least one field to index." })
        #expect(RedisIndexDefinition(name: "", fields: [RedisIndexField(identifier: "a", type: .tag)]).problems().map(\.severity) == [.warning])
        let fields = [
            RedisIndexField(identifier: "a", type: .tag),
            RedisIndexField(identifier: "b", alias: "a", type: .text),
            RedisIndexField(identifier: "v", type: .vector, vector: RedisIndexVectorOptions()),
            RedisIndexField(identifier: "s", type: .vector, vector: RedisIndexVectorOptions(algorithm: .svsVamana, dataType: .int8, dimensions: 4,
                                                                                              reducedDimensions: 8)),
            RedisIndexField(identifier: "n", type: .numeric, isNotIndexed: true, indexesMissing: true),
            RedisIndexField(identifier: "t", type: .text, weight: 0),
            RedisIndexField(identifier: "g", type: .tag, separator: ";;"),
            RedisIndexField(identifier: "", type: .tag),
        ]
        let messages = RedisIndexDefinition(name: "i", score: 2, fields: fields).problems().filter { $0.severity == .error }.map(\.message)
        #expect(messages.contains("Two fields are named “a”. Give one of them another name with AS."))
        #expect(messages.contains("Enter how many dimensions v’s vectors have."))
        #expect(messages.contains("SVS-VAMANA vectors must be FLOAT16 or FLOAT32."))
        #expect(messages.contains("The field “n” can’t be both not indexed (NOINDEX) and indexed when missing (INDEXMISSING)."))
        #expect(messages.contains("The field “t”’s weight must be more than 0."))
        #expect(messages.contains("The field “g”’s separator must be one character."))
        #expect(messages.contains("Enter the hash field the field reads."))
        #expect(messages.contains("The default score must be between 0 and 1."))
        let warnings = RedisIndexDefinition(name: "i", keyType: .json, fields: [RedisIndexField(identifier: "name", type: .text),
                                                                               RedisIndexField(identifier: "u", type: .numeric, isUnnormalized: true)])
            .problems().filter { $0.severity == .warning }.map(\.message)
        #expect(warnings.contains { $0.contains("isn’t a JSONPath") })
        #expect(warnings.contains { $0.hasPrefix("UNF only matters") })
        #expect(RedisIndexDefinition(name: "i", fields: [RedisIndexField(identifier: "a", type: .tag)]).canCreate())
    }

    @Test("Options the server’s search version doesn’t have are refused for it: catches FLOAT16 offered before search 2.10")
    func versions() {
        let definition = RedisIndexDefinition(name: "i", fields: [
            RedisIndexField(identifier: "v", type: .vector, vector: RedisIndexVectorOptions(dataType: .float16, dimensions: 4)),
            RedisIndexField(identifier: "t", type: .text, indexesEmpty: true),
            RedisIndexField(identifier: "s", type: .geoShape),
        ])
        let old = definition.problems(searchVersion: RedisVersion(2, 6)).filter { $0.severity == .error }
        #expect(old.count == 3)
        #expect(old.contains { $0.message == "Search 2.10 or later is needed for FLOAT16 vectors; this server has 2.6.0." })
        #expect(definition.canCreate(searchVersion: RedisVersion(8, 12, 1)))
        #expect(!definition.canCreate(searchVersion: RedisVersion(2, 8)))
    }

    @Test("DROPINDEX writes DD only when the documents should go too")
    func drop() {
        #expect(RedisIndexDefinition.dropCommand(index: "i", deletingDocuments: true).description == "FT.DROPINDEX i DD")
        #expect(RedisIndexDefinition.dropCommand(index: "i", deletingDocuments: false).description == "FT.DROPINDEX i")
    }
}
