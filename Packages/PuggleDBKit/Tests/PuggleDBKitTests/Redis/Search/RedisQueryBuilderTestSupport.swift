import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the query builder suites.

enum RedisQueryBuilderFixtures {
    /// The sample dogs index’s fields, plus a few the shapes index has (missing and empty values, shapes) and an
    /// HNSW vector, so every clause type has a field.
    static let fields: [RedisQueryBuilderField] = [
        RedisQueryBuilderField(name: "name", type: .text, isSortable: true),
        RedisQueryBuilderField(name: "story", type: .text),
        RedisQueryBuilderField(name: "breed", type: .tag, isSortable: true),
        RedisQueryBuilderField(name: "size", type: .tag),
        RedisQueryBuilderField(name: "good_with", type: .tag),
        RedisQueryBuilderField(name: "age", type: .numeric, isSortable: true),
        RedisQueryBuilderField(name: "weight", type: .numeric),
        RedisQueryBuilderField(name: "location", type: .geo),
        RedisQueryBuilderField(name: "area", type: .geoShape),
        RedisQueryBuilderField(name: "kind", type: .tag, indexesMissing: true, indexesEmpty: true),
        RedisQueryBuilderField(name: "title", type: .text, indexesMissing: true, indexesEmpty: true),
        RedisQueryBuilderField(name: "personality", type: .vector,
                               vector: RedisIndexVectorOptions(algorithm: .flat, dataType: .float32, dimensions: 8, distanceMetric: .cosine)),
        RedisQueryBuilderField(name: "mood", type: .vector,
                               vector: RedisIndexVectorOptions(algorithm: .hnsw, dataType: .float16, dimensions: 4, distanceMetric: .l2)),
    ]

    static func field(_ name: String) -> RedisQueryBuilderField {
        fields.first { $0.name == name }!
    }

    /// A personality vector for the dogs’ 8 dimensions.
    static let personality: [Double] = [0.82, 0.71, 0.58, 0.41, 0.88, 0.39, 0.79, 0.52]

    static func vector(_ numbers: [Double] = personality, type: RedisIndexVectorType = .float32) -> RedisQueryBuilderVector {
        RedisQueryBuilderVector(source: .numbers(numbers), dataType: type, dimensions: numbers.count)
    }

    static func clause(_ field: String?, _ condition: RedisQueryBuilderCondition, negated: Bool = false, optional: Bool = false,
                       weight: Double? = nil) -> RedisQueryBuilderClause {
        RedisQueryBuilderClause(field: field, condition: condition, isNegated: negated, isOptional: optional, weight: weight)
    }

    static func text(_ field: String?, _ text: String, _ mode: RedisQueryBuilderTextMatch.Mode = .words, fuzziness: Int = 1) -> RedisQueryBuilderClause {
        clause(field, .text(RedisQueryBuilderTextMatch(mode: mode, text: text, fuzziness: fuzziness)))
    }

    static func tag(_ field: String, _ values: [String], all: Bool = false, prefix: Bool = false, negated: Bool = false) -> RedisQueryBuilderClause {
        clause(field, .tag(RedisQueryBuilderTagMatch(values: values, matchesAll: all, isPrefix: prefix)), negated: negated)
    }

    /// A builder for the dogs index holding these items in its root.
    static func builder(_ items: [RedisQueryBuilderItem], match: RedisQueryBuilderGroup.Match = .all) -> RedisQueryBuilder {
        RedisQueryBuilder(index: "idx:dogs", root: RedisQueryBuilderGroup(match: match, items: items))
    }
}
