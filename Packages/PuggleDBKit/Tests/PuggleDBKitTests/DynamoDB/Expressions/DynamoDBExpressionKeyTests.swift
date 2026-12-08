import Foundation
import Testing
@testable import PuggleDBKit

/// Key conditions and the color key rules: the partition key with `=`, one sort key condition, key attributes only and
/// values of the keys' types, multi-attribute index keys from the left, no keys in a Query's filter or an update, and
/// key conditions taken apart and put together for the builder.
@Suite("DynamoDB expressions: key conditions")
struct DynamoDBExpressionKeyTests {
    static let keys = DynamoDBExpressionKeys(partition: .init("id", .string), sort: .init("ts", .number))
    static let hashOnly = DynamoDBExpressionKeys(partition: .init("id", .string))
    static let values: [String: DynamoDBValue] = [
        ":id": ddS("u1"), ":t": ddN("10"), ":u": ddN("20"), ":s": ddS("x"), ":l": .list([]),
    ]

    func error(_ text: String, keys: DynamoDBExpressionKeys? = Self.keys, filter: String? = nil) -> String? {
        let used = Self.values.filter { key, _ in
            (text + " " + (filter ?? "")).range(of: key + "\\b", options: .regularExpression) != nil
        }
        return ddParseError(DynamoDBExpressionTexts(keyCondition: text, filter: filter, values: used), keys: keys)?
            .description
    }

    @Test("The partition key with =, and at most one sort key condition, in either order")
    func accepted() {
        for text in [
            "id = :id", "id = :id AND ts = :t", "id = :id AND ts < :t", "id = :id AND ts <= :t", "id = :id AND ts > :t",
            "id = :id AND ts >= :t", "id = :id AND ts BETWEEN :t AND :u", "ts > :t AND id = :id", ":id = id",
            "id = :id AND :t < ts", "(id = :id) AND (ts > :t)",
        ] {
            #expect(error(text) == nil, "\(text)")
        }
        let prefixKeys = DynamoDBExpressionKeys(partition: .init("id", .string), sort: .init("sk", .string))
        #expect(error("id = :id AND begins_with(sk, :s)", keys: prefixKeys) == nil)
    }

    @Test("Only AND between parts, and only the operators a key condition takes")
    func operators() {
        #expect(error("id = :id OR ts = :t") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: OR")
        #expect(error("NOT id = :id") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: NOT")
        #expect(error("id <> :id") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: <>")
        #expect(error("id = :id AND ts IN (:t)") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: IN")
        #expect(error("id = :id AND attribute_exists(ts)") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: attribute_exists")
        #expect(error("id = :id AND contains(ts, :t)") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: contains")
        #expect(error("id = :id AND size(ts) > :t") == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: size")
        // Shape alone, without keys.
        #expect(error("a = :id OR b = :t", keys: nil) == "Invalid KeyConditionExpression: Invalid operator used in KeyConditionExpression: OR")
        #expect(error("a = b", keys: nil) == "Query key condition not supported")
        #expect(error("a.b = :id", keys: nil) == "Query key condition not supported")
        #expect(error("a = :l", keys: nil) == "One or more parameter values were invalid: Condition parameter type does not match schema type")
        #expect(error("a = :id AND b > :t", keys: nil) == nil)
    }

    @Test("Key attributes only, one part each, the partition key with =, and values of the keys' types")
    func schema() {
        #expect(error("id = :id AND ts > :t AND ts < :u") == "Conditions can be of length 1 or 2 only")
        #expect(error("id = :id AND id = :s") == "KeyConditionExpressions must only contain one condition per key")
        #expect(error("ts = :t") == "Query condition missed key schema element: id")
        #expect(error("color = :s") == "Query condition missed key schema element: id")
        #expect(error("id = :id AND color = :s") == "Query condition missed key schema element: ts")
        #expect(error("id = :id AND color = :s", keys: Self.hashOnly) == "Query key condition not supported")
        #expect(error("id > :id") == "Query key condition not supported")
        #expect(error("id BETWEEN :id AND :s") == "Query key condition not supported")
        #expect(error("id = :t") == "One or more parameter values were invalid: Condition parameter type does not match schema type")
        #expect(error("id = :id AND ts BETWEEN :t AND :s") == "Invalid KeyConditionExpression: The BETWEEN operator requires same data type for lower and upper bounds; lower bound operand: AttributeValue: {N:10}, upper bound operand: AttributeValue: {S:x}")
        #expect(error("id = :id AND ts = :s") == "One or more parameter values were invalid: Condition parameter type does not match schema type")
        #expect(error("id = :id AND begins_with(ts, :t)") == "Invalid KeyConditionExpression: Incorrect operand type for operator or function; operator or function: begins_with, operand type: N")
        // A key whose type isn't known takes any S, N or B value.
        let untyped = DynamoDBExpressionKeys(partition: .init("id"), sort: .init("ts"))
        #expect(error("id = :t AND begins_with(ts, :s)", keys: untyped) == nil)
    }

    @Test("Multi-attribute index keys: = on every partition key attribute, sort key attributes from the left")
    func multiAttributeKeys() {
        let keys = DynamoDBExpressionKeys(
            partition: [.init("a", .string), .init("b", .string)],
            sort: [.init("c", .number), .init("d", .number), .init("e", .string)]
        )
        func error(_ text: String) -> String? {
            let values: [String: DynamoDBValue] = [":s": ddS("x"), ":n": ddN("1"), ":m": ddN("2")]
            let used = values.filter { text.contains($0.key) }
            return ddParseError(DynamoDBExpressionTexts(keyCondition: text, values: used), keys: keys)?.description
        }
        #expect(error("a = :s AND b = :s") == nil)
        #expect(error("a = :s AND b = :s AND c = :n AND d > :n") == nil)
        #expect(error("a = :s AND b = :s AND c = :n AND d = :n AND begins_with(e, :s)") == nil)
        #expect(error("a = :s AND b = :s AND c BETWEEN :n AND :m") == nil)
        #expect(error("a = :s") == "Query condition missed key schema element: b")
        #expect(error("a = :s AND b = :s AND d = :n") == "Query condition missed key schema element: c")
        #expect(error("a = :s AND b = :s AND c > :n AND d = :n") == "Query key condition not supported")
        #expect(error("a = :s AND b > :s") == "Query key condition not supported")
    }

    @Test("A Query's filter names no key attribute; a Scan's may; an update changes no key attribute")
    func filterAndUpdate() {
        #expect(error("id = :id", filter: "ts > :t") == "Filter Expression can only contain non-primary key attributes: Primary key attribute: ts")
        #expect(error("id = :id", filter: "color = :s OR size(id) > :t") == "Filter Expression can only contain non-primary key attributes: Primary key attribute: id")
        #expect(error("id = :id", filter: "color = :s") == nil)
        let scan = DynamoDBExpressionTexts(filter: "id = :id", values: [":id": ddS("u1")])
        #expect(ddParseError(scan, keys: Self.keys) == nil)
        let update = DynamoDBExpressionTexts(update: "SET ts = :t, color = :s", values: [":t": ddN("1"), ":s": ddS("x")])
        #expect(ddParseError(update, keys: Self.keys)?.description == "Cannot update attribute ts. This attribute is part of the key")
        let nested = DynamoDBExpressionTexts(update: "REMOVE color, id.x")
        #expect(ddParseError(nested, keys: Self.keys)?.description == "Cannot update attribute id. This attribute is part of the key")
        #expect(ddParseError(update) == nil)
        // A condition on the key is fine.
        let conditional = DynamoDBExpressionTexts(
            condition: "attribute_exists(id)", update: "SET color = :s", values: [":s": ddS("x")]
        )
        #expect(ddParseError(conditional, keys: Self.keys) == nil)
    }

    @Test("A key condition in parts: built into a condition, and taken apart again against its keys")
    func parts() throws {
        let built = DynamoDBKeyCondition(partitionKey: "id", value: ddS("u1"), sortKey: "ts", test: .between(ddN("1"), ddN("9")))
        #expect(built.condition == .and(
            .comparison(ddAt("id"), .equal, ddValue(ddS("u1"))),
            .between(ddAt("ts"), lower: ddValue(ddN("1")), upper: ddValue(ddN("9")))
        ))
        #expect(DynamoDBKeyCondition(built.condition, keys: Self.keys) == built)

        let written = DynamoDBExpressions(keyCondition: built.condition).written()
        #expect(written.keyCondition == "#n0 = :v0 AND #n1 BETWEEN :v1 AND :v2")
        let reparsed = try DynamoDBExpressions.parse(written, keys: Self.keys)
        #expect(reparsed.keyCondition.flatMap { DynamoDBKeyCondition($0, keys: Self.keys) } == built)

        // Order and sides don't matter; a value on the left flips the comparator.
        let flipped = try #require(try ddCondition(":t < ts AND :id = id", kind: .keyCondition, values: [":t": ddN("10"), ":id": ddS("u1")]))
        #expect(DynamoDBKeyCondition(flipped, keys: Self.keys) == DynamoDBKeyCondition(
            partitionKey: "id", value: ddS("u1"), sortKey: "ts", test: .comparison(.greater, ddN("10"))
        ))
        let prefix = DynamoDBKeyCondition(partitionKey: "id", value: ddS("u1"), sortKey: "sk", test: .beginsWith(ddS("2026-")))
        #expect(prefix.condition.conjuncts.last == .beginsWith(ddAt("sk"), ddValue(ddS("2026-"))))
        #expect(DynamoDBKeyCondition(partitionKey: "id", value: ddS("u1")).condition == .comparison(ddAt("id"), .equal, ddValue(ddS("u1"))))

        // Not a key condition for these keys.
        #expect(DynamoDBKeyCondition(.comparison(ddAt("ts"), .equal, ddValue(ddN("1"))), keys: Self.keys) == nil)
        #expect(DynamoDBKeyCondition(.or(built.condition, built.condition), keys: Self.keys) == nil)
        #expect(Self.keys.names == ["id", "ts"])

        let multi = DynamoDBKeyCondition(
            partition: [DynamoDBAttribute(name: "a", value: ddS("x")), DynamoDBAttribute(name: "b", value: ddS("y"))],
            sort: [.init("c", .comparison(.equal, ddN("1"))), .init("d", .comparison(.lessOrEqual, ddN("5")))]
        )
        let multiKeys = DynamoDBExpressionKeys(partition: [.init("a"), .init("b")], sort: [.init("c"), .init("d")])
        #expect(DynamoDBKeyCondition(multi.condition, keys: multiKeys) == multi)
        #expect(throws: Never.self) { try DynamoDBExpressions(keyCondition: multi.condition).validate(keys: multiKeys) }
    }
}
