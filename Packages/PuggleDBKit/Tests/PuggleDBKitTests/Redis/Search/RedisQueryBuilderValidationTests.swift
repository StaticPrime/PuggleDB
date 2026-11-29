import Foundation
import Testing
@testable import PuggleDBKit

/// The builder’s messages as it’s edited, and vectors: their bytes in each number type, pasted numbers, and vectors
/// taken from other documents.
@Suite("Redis query builder validation and vectors", .timeLimit(.minutes(1)))
struct RedisQueryBuilderValidationTests {
    private typealias F = RedisQueryBuilderFixtures

    private func messages(_ builder: RedisQueryBuilder, _ severity: RedisQueryBuilderProblem.Severity) -> [String] {
        builder.problems(fields: F.fields).filter { $0.severity == severity }.map(\.message)
    }

    @Test("Clauses are checked against the index: unknown fields, wrong types, and missing or empty values the field doesn’t index")
    func schemaChecks() {
        let builder = F.builder([
            .clause(F.tag("colour", ["red"])),
            .clause(F.tag("age", ["3"])),
            .clause(F.clause("story", .missing)),
            .clause(F.clause("breed", .empty(.tag))),
            .clause(F.clause("title", .missing)),
            .clause(F.clause("kind", .empty(.tag))),
        ])
        let errors = messages(builder, .error)
        #expect(errors.contains("The index has no field named “colour”."))
        #expect(errors.contains("@age is a NUMERIC field, but the clause is written for TAG."))
        #expect(errors.contains { $0.contains("@story wasn’t made with INDEXMISSING") })
        #expect(errors.contains { $0.contains("@breed wasn’t made with INDEXEMPTY") })
        #expect(errors.count == 4)
        #expect(builder.problems().filter { $0.severity == .error }.isEmpty)
    }

    @Test("Values are checked as they’re typed: short prefixes, empty ranges, points off the map, and incomplete clauses noted")
    func valueChecks() {
        let builder = F.builder([
            .clause(F.text("name", "b", .prefix)),
            .clause(F.text("name", "", .words)),
            .clause(F.clause("age", .numeric(RedisQueryBuilderRange(minimum: 5, maximum: 3)))),
            .clause(F.clause("location", .geo(RedisQueryBuilderGeoRadius(longitude: 200, latitude: 10, radius: -1)))),
            .clause(F.clause("area", .geoShape(RedisQueryBuilderGeoShape(wkt: "CIRCLE(1 1)")))),
            .clause(F.tag("breed", [])),
            .clause(F.clause("name", .text(RedisQueryBuilderTextMatch(text: "x")), negated: true, optional: true, weight: 2)),
        ])
        let errors = messages(builder, .error)
        #expect(errors.contains("A prefix needs at least 2 characters."))
        #expect(errors.contains("A longitude must be between −180 and 180."))
        #expect(errors.contains("The radius must be more than 0."))
        let warnings = messages(builder, .warning)
        #expect(warnings.contains("@age’s range is empty, so nothing matches."))
        #expect(warnings.contains("Shapes are written as POINT(x y) or POLYGON((x y, …))."))
        #expect(warnings.contains { $0.contains("both excluded and optional") })
        #expect(warnings.contains { $0.contains("weight is left out") })
        let notes = messages(builder, .note)
        #expect(notes.contains("@name has no text yet, so it’s left out."))
        #expect(notes.contains("@breed has no values yet, so it’s left out."))
    }

    @Test("Vectors are checked against their field: the wrong number of numbers, a blob of the wrong size, EF_RUNTIME on a FLAT field")
    func vectorChecks() {
        var builder = RedisQueryBuilder(index: "idx:dogs")
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 0, vector: F.vector([1, 2, 3]), efRuntime: 10)
        var errors = messages(builder, .error)
        #expect(errors.contains("The vector has 3 numbers; the field’s vectors have 8."))
        #expect(errors.contains("The vector search needs at least 1 neighbor (K)."))
        #expect(errors.contains("EF_RUNTIME only applies to HNSW fields."))
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", vector: RedisQueryBuilderVector(source: .blob(Data(count: 12))))
        errors = messages(builder, .error)
        #expect(errors.contains("The vector is 12 bytes; the field expects 32 (8 × FLOAT32)."))
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "breed")
        #expect(messages(builder, .error).contains("@breed isn’t a VECTOR field."))
        #expect(messages(builder, .note).contains { $0.hasPrefix("Give the vector to search with") })
        var range = F.builder([.clause(F.clause("personality", .vectorRange(RedisQueryBuilderVectorRange(radius: 1, vector: F.vector(), epsilon: 0.1))))])
        #expect(messages(range, .error).contains { $0.hasPrefix("EPSILON only applies") })
        range.root.items = [.clause(F.clause("mood", .vectorRange(RedisQueryBuilderVectorRange(radius: 1, vector: F.vector([1, 2, 3, 4], type: .float16), epsilon: 0.1))))]
        #expect(messages(range, .error).isEmpty)
    }

    @Test("Search options are checked: sorting by a field that isn’t sortable, RETURN without the distance, highlighting a field that isn’t TEXT")
    func optionChecks() {
        var builder = F.builder([.clause(F.text("story", "nap"))])
        builder.options.sortBy = RedisQueryBuilderSort(field: "weight")
        builder.options.highlight = RedisQueryBuilderHighlight(fields: ["breed"], openTag: "<b>")
        builder.vectorSearch = RedisQueryBuilderVectorSearch(field: "personality", k: 2, vector: F.vector(), scoreAlias: "distance")
        builder.options.returnFields = [RedisQueryBuilderReturnField(field: "name")]
        builder.options.dialect = 1
        let warnings = messages(builder, .warning)
        #expect(warnings.contains("@weight isn’t SORTABLE, so sorting by it is slower."))
        #expect(warnings.contains("Only TEXT fields can be highlighted; “breed” isn’t one."))
        #expect(warnings.contains { $0.hasPrefix("Highlighting needs both") })
        let notes = messages(builder, .note)
        #expect(notes.contains("Add distance to RETURN to see each document’s distance."))
        #expect(notes.contains { $0.hasPrefix("The query needs DIALECT 2") })
        builder.options.sortBy = RedisQueryBuilderSort(field: "distance")
        #expect(!messages(builder, .warning).contains { $0.contains("SORTABLE") })
        builder.options.sortBy = RedisQueryBuilderSort(field: "nope")
        #expect(messages(builder, .error).contains("The index has no field named “nope” to sort by."))
    }

    @Test("The pipeline is checked: LOAD after GROUPBY, APPLY without a name, properties a GROUPBY dropped, SORTBY without MAX, a bad quantile")
    func pipelineChecks() {
        var builder = RedisQueryBuilder(index: "idx:dogs", mode: .aggregate)
        builder.pipeline = [
            RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["size"], reducers: [
                RedisAggregateReducer(function: .quantile, property: "age", quantile: 2, alias: "q"),
                RedisAggregateReducer(function: .sum, alias: "s"),
                RedisAggregateReducer(function: .count),
            ]))),
            RedisAggregateStep(operation: .load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: "name")]))),
            RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: "@q * 2", alias: ""))),
            RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "breed")]))),
        ]
        let errors = messages(builder, .error)
        #expect(errors.contains("LOAD can’t come after a GROUPBY; move it before."))
        #expect(errors.contains("APPLY needs a name for its result (AS)."))
        #expect(errors.contains("QUANTILE needs a share between 0 and 1."))
        let warnings = messages(builder, .warning)
        #expect(warnings.contains { $0.hasPrefix("@breed isn’t there after the GROUPBY") })
        let notes = messages(builder, .note)
        #expect(notes.contains("Choose the property SUM reads."))
        #expect(notes.contains("Name the result with AS, so later steps can use it."))
        #expect(notes.contains("Without MAX (or a LIMIT), only the first 10 sorted rows come back."))
        builder.pipeline.append(RedisAggregateStep(operation: .limit(offset: 0, count: 50)))
        #expect(!messages(builder, .note).contains { $0.hasPrefix("Without MAX") })
    }

    // MARK: Vectors

    @Test("Numbers encode to each type’s little-endian bytes and decode back to the shortest same numbers: catches FLOAT16 and BFLOAT16 rounding wrong",
          arguments: RedisIndexVectorType.allCases)
    func encoding(_ type: RedisIndexVectorType) throws {
        let numbers: [Double] = type == .int8 ? [-128, 0, 5, 127] : type == .uint8 ? [0, 1, 200, 255] : [0.1, -2.5, 1, 0.82]
        let bytes = RedisQueryBuilderVectorEncoding.encode(numbers, as: type)
        #expect(bytes.count == numbers.count * type.byteCount)
        let decoded = try #require(RedisQueryBuilderVectorEncoding.decode(bytes, as: type))
        #expect(RedisQueryBuilderVectorEncoding.encode(decoded, as: type) == bytes)
        if type == .float32 || type == .float64 || type == .int8 || type == .uint8 { #expect(decoded == numbers) }
        #expect(RedisQueryBuilderVectorEncoding.decode(Data(count: type.byteCount * 3 + (type.byteCount > 1 ? 1 : 0)), as: type) == (type.byteCount > 1 ? nil : [0, 0, 0]))
    }

    @Test("Half and bfloat16 bits match the standard values, and integers clamp to their range")
    func knownBits() {
        #expect(RedisQueryBuilderVectorEncoding.encode([1], as: .float16) == Data([0x00, 0x3C]))
        #expect(RedisQueryBuilderVectorEncoding.encode([0.5, -2], as: .float16) == Data([0x00, 0x38, 0x00, 0xC0]))
        #expect(RedisQueryBuilderVectorEncoding.encode([65504], as: .float16) == Data([0xFF, 0x7B]))
        #expect(RedisQueryBuilderVectorEncoding.encode([1e6], as: .float16) == Data([0x00, 0x7C]))
        #expect(RedisQueryBuilderVectorEncoding.encode([1e-9], as: .float16) == Data([0x00, 0x00]))
        #expect(RedisQueryBuilderVectorEncoding.halfBits(Float(5.960464477539063e-08)) == 1)
        #expect(RedisQueryBuilderVectorEncoding.floatFromHalf(1) == Float(5.960464477539063e-08))
        #expect(RedisQueryBuilderVectorEncoding.encode([1], as: .bfloat16) == Data([0x80, 0x3F]))
        #expect(RedisQueryBuilderVectorEncoding.encode([300, -300], as: .int8) == Data([0x7F, 0x80]))
        #expect(RedisQueryBuilderVectorEncoding.encode([-1, 2.6], as: .uint8) == Data([0x00, 0x03]))
        #expect(RedisQueryBuilderVectorEncoding.decode(RedisQueryBuilderVectorEncoding.encode([0.1], as: .float16), as: .float16) == [0.1])
    }

    @Test("Pasted numbers read with commas, spaces or brackets, and anything else is refused")
    func pastedNumbers() {
        #expect(RedisQueryBuilderVectorEncoding.numbers(in: "[0.1, 0.2,0.3]") == [0.1, 0.2, 0.3])
        #expect(RedisQueryBuilderVectorEncoding.numbers(in: "1 2\n3; -4e-1") == [1, 2, 3, -0.4])
        #expect(RedisQueryBuilderVectorEncoding.numbers(in: "1, two") == nil)
        #expect(RedisQueryBuilderVectorEncoding.numbers(in: " [] ") == nil)
        #expect(RedisQueryBuilderVectorEncoding.numbers(in: "1, nan") == nil)
    }

    @Test("A vector is taken from a hash’s blob or a JSON document’s numbers, in database 0: catches JSON vectors sent as text")
    func vectorFromKey() async throws {
        let blob = RedisQueryBuilderVectorEncoding.encode([1, 2], as: .float32)
        let session = ScriptedRedisSession { command, database, _ in
            #expect(database == 0)
            switch command.description {
            case "HGET dog:1 personality": return .bulk(blob)
            case "JSON.GET pup:1 $.personality": return .bulk("[[0.5,0.25]]")
            case "JSON.GET pup:2 $.personality": return .bulk("[[\"a\"]]")
            default: return .null
            }
        }
        let hash = try await RedisQueryBuilder.vector(fromKey: RedisKey("dog:1"), field: "personality", keyType: .hash, dataType: .float32, dimensions: 2,
                                                      session: session)
        #expect(hash.bytes == blob)
        #expect(hash.source == .key(RedisQueryBuilderVectorKey(key: Data("dog:1".utf8), field: "personality", bytes: blob)))
        let json = try await RedisQueryBuilder.vector(fromKey: RedisKey("pup:1"), field: "personality", keyType: .json, dataType: .float16, dimensions: 2,
                                                      session: session)
        #expect(json.bytes == RedisQueryBuilderVectorEncoding.encode([0.5, 0.25], as: .float16))
        #expect(json.count == 2)
        await #expect(throws: RedisSearchError.self) {
            _ = try await RedisQueryBuilder.vector(fromKey: RedisKey("pup:2"), field: "$.personality", keyType: .json, dataType: .float32, dimensions: 2,
                                                   session: session)
        }
        await #expect(throws: RedisSearchError.self) {
            _ = try await RedisQueryBuilder.vector(fromKey: RedisKey("dog:9"), field: "personality", keyType: .hash, dataType: .float32, dimensions: 2,
                                                   session: session)
        }
    }
}
