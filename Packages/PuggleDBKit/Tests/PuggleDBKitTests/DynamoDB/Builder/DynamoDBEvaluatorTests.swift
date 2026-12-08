import Foundation
import Testing
@testable import PuggleDBKit

/// Conditions, projections and updates run against items as DynamoDB runs them.
@Suite("DynamoDB builder: evaluating expressions")
struct DynamoDBEvaluatorTests {
    static let item: DynamoDBItem = [
        "id": "p1", "name": "Pug", "age": ddN("3"), "tags": .stringSet(["small", "loud"]), "scores": .numberSet([DynamoDBNumber(1), DynamoDBNumber(5)]),
        "address": .map(["city": "Nelson", "lines": .list(["1 Main St", "Unit 2", "Box 9"])]), "data": .binary(Data([1, 2, 3])),
        "awake": true, "note": .null, "list": .list(["a", ddN("1")]),
    ]

    func matches(_ condition: DynamoDBCondition) -> Bool {
        DynamoDBExpressionEvaluator.matches(condition, item: Self.item)
    }

    @Test("Comparisons: missing attributes and other types are false, except <>")
    func comparisons() {
        #expect(matches(.comparison(ddAt("age"), .equal, ddValue(ddN("3.0")))))
        #expect(matches(.comparison(ddAt("age"), .less, ddValue(ddN("10")))))
        #expect(!matches(.comparison(ddAt("age"), .less, ddValue(ddS("10")))))
        #expect(!matches(.comparison(ddAt("missing"), .equal, ddValue(ddS("x")))))
        #expect(matches(.comparison(ddAt("missing"), .notEqual, ddValue(ddS("x")))))
        #expect(matches(.comparison(ddAt("age"), .notEqual, ddValue(ddS("3")))))
        #expect(matches(.comparison(ddAt("tags"), .equal, ddValue(.stringSet(["loud", "small"])))))
        #expect(matches(.comparison(ddAt("address.city"), .greaterOrEqual, ddValue(ddS("Nelson")))))
        #expect(matches(.comparison(ddAt("address.lines[1]"), .equal, ddValue(ddS("Unit 2")))))
        #expect(!matches(.comparison(ddAt("awake"), .greater, ddValue(.bool(false)))))
    }

    @Test("BETWEEN, IN, begins_with and contains")
    func functions() {
        #expect(matches(.between(ddAt("age"), lower: ddValue(ddN("3")), upper: ddValue(ddN("4")))))
        #expect(!matches(.between(ddAt("name"), lower: ddValue(ddS("a")), upper: ddValue(ddS("z")))))
        #expect(matches(.in(ddAt("name"), [ddValue(ddS("Cat")), ddValue(ddS("Pug"))])))
        #expect(matches(.beginsWith(ddAt("name"), ddValue(ddS("Pu")))))
        #expect(matches(.beginsWith(ddAt("data"), ddValue(.binary(Data([1, 2]))))))
        #expect(!matches(.beginsWith(ddAt("age"), ddValue(ddS("3")))))
        #expect(matches(.contains(ddAt("name"), ddValue(ddS("ug")))))
        #expect(matches(.contains(ddAt("tags"), ddValue(ddS("loud")))))
        #expect(matches(.contains(ddAt("scores"), ddValue(ddN("5")))))
        #expect(matches(.contains(ddAt("list"), ddValue(ddN("1")))))
        #expect(!matches(.contains(ddAt("tags"), ddValue(ddN("1")))))
    }

    @Test("Existence, types and sizes")
    func existenceAndSize() {
        #expect(matches(.attributeExists(ddPath("address.city"))))
        #expect(matches(.attributeNotExists(ddPath("address.zip"))))
        #expect(matches(.attributeType(ddPath("note"), ddValue(ddS("NULL")))))
        #expect(matches(.attributeType(ddPath("tags"), ddValue(ddS("SS")))))
        #expect(matches(.comparison(.size(ddPath("tags")), .equal, ddValue(ddN("2")))))
        #expect(matches(.comparison(.size(ddPath("data")), .equal, ddValue(ddN("3")))))
        #expect(matches(.comparison(.size(ddPath("address")), .equal, ddValue(ddN("2")))))
        #expect(!matches(.comparison(.size(ddPath("age")), .greaterOrEqual, ddValue(ddN("0")))))
        #expect(matches(.not(.comparison(.size(ddPath("missing")), .equal, ddValue(ddN("0"))))))
    }

    @Test("Projections keep nested values inside their parents and list elements in order")
    func projections() {
        let projected = DynamoDBExpressionEvaluator.project(Self.item, DynamoDBProjectionPaths([
            ddPath("address.lines[2]"), ddPath("name"), ddPath("address.lines[0]"), ddPath("missing"),
        ]))
        #expect(projected == ["name": "Pug", "address": .map(["lines": .list(["1 Main St", "Box 9"])])])
        #expect(projected.names == ["name", "address"])
    }

    @Test("SET, REMOVE, ADD and DELETE, each read against the item as it was")
    func updates() throws {
        let update = DynamoDBUpdate([
            .set(ddPath("age"), .plus(ddAt("age"), ddValue(ddN("1")))),
            .set(ddPath("was"), .operand(ddAt("age"))),
            .set(ddPath("address.zip"), .operand(ddValue(ddS("7010")))),
            .set(ddPath("list"), .operand(.listAppend(ddAt("list"), ddValue(.list(["z"]))))),
            .set(ddPath("visits"), .operand(.ifNotExists(ddPath("visits"), ddValue(ddN("0"))))),
            .remove(ddPath("address.lines[0]")),
            .remove(ddPath("address.lines[2]")),
            .remove(ddPath("note")),
            .add(ddPath("tags"), .stringSet(["calm"])),
            .add(ddPath("count"), ddN("5")),
            .delete(ddPath("scores"), .numberSet([DynamoDBNumber(1), DynamoDBNumber(5)])),
        ])
        let result = try DynamoDBExpressionEvaluator.apply(update, to: Self.item)
        #expect(result["age"] == ddN("4"))
        #expect(result["was"] == ddN("3"))
        #expect(result["address"] == .map(["city": "Nelson", "lines": .list(["Unit 2"]), "zip": "7010"]))
        #expect(result["list"] == .list(["a", ddN("1"), "z"]))
        #expect(result["visits"] == ddN("0"))
        #expect(result["note"] == nil)
        #expect(result["tags"] == .stringSet(["small", "loud", "calm"]))
        #expect(result["count"] == ddN("5"))
        #expect(result["scores"] == nil)
    }

    @Test("Updates DynamoDB refuses are refused in its words")
    func refusedUpdates() {
        #expect(throws: DynamoDBValueError("The provided expression refers to an attribute that does not exist in the item")) {
            try DynamoDBExpressionEvaluator.apply(DynamoDBUpdate([.set(ddPath("a"), .operand(ddAt("missing")))]), to: Self.item)
        }
        #expect(throws: DynamoDBValueError("The document path provided in the update expression is invalid for update")) {
            try DynamoDBExpressionEvaluator.apply(DynamoDBUpdate([.set(ddPath("nothing.here"), .operand(ddValue(ddS("x"))))]), to: Self.item)
        }
        #expect(throws: DynamoDBValueError("An operand in the update expression has an incorrect data type")) {
            try DynamoDBExpressionEvaluator.apply(DynamoDBUpdate([.add(ddPath("name"), ddN("1"))]), to: Self.item)
        }
    }

    @Test("Arithmetic keeps 38 digits exactly")
    func exactArithmetic() throws {
        let item: DynamoDBItem = ["n": ddN("12345678901234567890.12345678901234567")]
        let result = try DynamoDBExpressionEvaluator.apply(DynamoDBUpdate([.add(ddPath("n"), ddN("0.00000000000000001"))]), to: item)
        #expect(result["n"]?.numberValue?.text == "12345678901234567890.12345678901234568")
    }
}
