import Foundation
import Testing
@testable import PuggleDBKit

/// Writing expression trees as text with every name and value aliased: `#n0` and `:v0` placeholders shared across a
/// request, none unused, the fewest parentheses that keep the tree, update clauses grouped, and text that reads back as
/// the same tree.
@Suite("DynamoDB expressions: writing")
struct DynamoDBExpressionWriterTests {
    @Test("Every name and every value is aliased, whatever the name holds")
    func aliasing() {
        let condition = DynamoDBCondition.and(
            .comparison(.path(DynamoDBAttributePath("Size")), .greater, ddValue(ddN("1"))),
            .comparison(.path(DynamoDBAttributePath("a.b", [.name("my-key"), .index(2)])), .equal, ddValue(ddS("x y")))
        )
        let written = DynamoDBExpressions(condition: condition).written()
        #expect(written.condition == "#n0 > :v0 AND #n1.#n2[2] = :v1")
        #expect(written.names == ["#n0": "Size", "#n1": "a.b", "#n2": "my-key"])
        #expect(written.values == [":v0": ddN("1"), ":v1": ddS("x y")])
    }

    @Test("A request's expressions share one pair of maps; a name or value used twice has one placeholder")
    func sharing() {
        let expressions = DynamoDBExpressions(
            keyCondition: .comparison(ddAt("pk"), .equal, ddValue(ddS("u1"))),
            filter: .or(.comparison(ddAt("n"), .equal, ddValue(ddS("u1"))), .attributeNotExists(ddPath("n"))),
            projection: DynamoDBProjectionPaths([ddPath("pk"), ddPath("n.c")])
        )
        let written = expressions.written()
        #expect(written.keyCondition == "#n0 = :v0")
        #expect(written.filter == "#n1 = :v0 OR attribute_not_exists(#n1)")
        #expect(written.projection == "#n0, #n1.#n2")
        #expect(written.names == ["#n0": "pk", "#n1": "n", "#n2": "c"])
        #expect(written.values == [":v0": ddS("u1")])
        // Every placeholder written is used, so the request parses as it is.
        #expect(ddParseError(written) == nil)
        // Numbers equal by value share a placeholder.
        let numbers = DynamoDBExpressions(condition: .in(ddAt("a"), [ddValue(ddN("1.50")), ddValue(ddN("1.5")), ddValue(ddN("2"))]))
        #expect(numbers.written().condition == "#n0 IN (:v0, :v0, :v1)")
    }

    @Test("Every condition shape, written")
    func conditionShapes() {
        var writer = DynamoDBExpressionWriter()
        let p = ddAt("p")
        let v = ddValue(ddN("1"))
        #expect(writer.write(.between(p, lower: v, upper: .size(ddPath("q")))) == "#n0 BETWEEN :v0 AND size(#n1)")
        #expect(writer.write(.in(p, [v, ddAt("q")])) == "#n0 IN (:v0, #n1)")
        #expect(writer.write(.attributeExists(ddPath("p"))) == "attribute_exists(#n0)")
        #expect(writer.write(.attributeNotExists(ddPath("p[3]"))) == "attribute_not_exists(#n0[3])")
        #expect(writer.write(.attributeType(ddPath("p"), ddValue(ddS("M")))) == "attribute_type(#n0, :v1)")
        #expect(writer.write(.beginsWith(p, ddValue(ddS("M")))) == "begins_with(#n0, :v1)")
        #expect(writer.write(.contains(p, v)) == "contains(#n0, :v0)")
        #expect(writer.write(.comparison(.size(ddPath("p")), .lessOrEqual, v)) == "size(#n0) <= :v0")
        #expect(writer.names == ["#n0": "p", "#n1": "q"])
        #expect(writer.values == [":v0": ddN("1"), ":v1": ddS("M")])
    }

    @Test("Parentheses only where the tree needs them, never around parentheses")
    func parentheses() {
        let a = DynamoDBCondition.attributeExists(ddPath("a"))
        let b = DynamoDBCondition.attributeExists(ddPath("b"))
        let c = DynamoDBCondition.attributeExists(ddPath("c"))
        func text(_ condition: DynamoDBCondition) -> String {
            var writer = DynamoDBExpressionWriter()
            return writer.write(condition)
                .replacingOccurrences(of: "attribute_exists(#n0)", with: "a")
                .replacingOccurrences(of: "attribute_exists(#n1)", with: "b")
                .replacingOccurrences(of: "attribute_exists(#n2)", with: "c")
        }
        #expect(text(.and(.and(a, b), c)) == "a AND b AND c")
        #expect(text(.and(a, .and(b, c))) == "a AND (b AND c)")
        #expect(text(.or(.or(a, b), c)) == "a OR b OR c")
        #expect(text(.or(a, .or(b, c))) == "a OR (b OR c)")
        #expect(text(.and(.or(a, b), c)) == "(a OR b) AND c")
        #expect(text(.and(a, .or(b, c))) == "a AND (b OR c)")
        #expect(text(.or(.and(a, b), c)) == "a AND b OR c")
        #expect(text(.or(a, .and(b, c))) == "a OR b AND c")
        #expect(text(.not(.and(a, b))) == "NOT (a AND b)")
        #expect(text(.not(.or(a, b))) == "NOT (a OR b)")
        #expect(text(.not(.not(a))) == "NOT NOT a")
        #expect(text(.and(.not(a), .not(.or(b, c)))) == "NOT a AND NOT (b OR c)")
    }

    @Test("Updates: SET, REMOVE, ADD and DELETE clauses in that order, actions in their order within each")
    func updates() {
        let update = DynamoDBUpdate([
            .remove(ddPath("r")),
            .set(ddPath("a"), .plus(ddAt("a"), ddValue(ddN("1")))),
            .add(ddPath("n"), ddN("1")),
            .set(ddPath("l"), .operand(.listAppend(.ifNotExists(ddPath("l"), ddValue(.list([]))), ddValue(.list([ddS("x")]))))),
            .delete(ddPath("s"), .stringSet(["x"])),
            .set(ddPath("m"), .minus(ddValue(ddN("10")), ddAt("m"))),
            .remove(ddPath("q[0]")),
        ])
        let written = DynamoDBExpressions(update: update).written()
        #expect(written.update == "SET #n0 = #n0 + :v0, #n1 = list_append(if_not_exists(#n1, :v1), :v2), #n2 = :v3 - #n2 "
            + "REMOVE #n3, #n4[0] ADD #n5 :v0 DELETE #n6 :v4")
        #expect(written.names == ["#n0": "a", "#n1": "l", "#n2": "m", "#n3": "r", "#n4": "q", "#n5": "n", "#n6": "s"])
        #expect(ddParseError(written) == nil)
    }

    @Test("Written text reads back as the same tree")
    func roundTrip() throws {
        let values: [String: DynamoDBValue] = [
            ":a": ddS("x"), ":b": ddN("-12.5e3"), ":c": .binary(Data([0, 255])), ":d": .bool(false), ":e": .null,
            ":f": .stringSet(["p", "q"]), ":g": .numberSet([DynamoDBNumber("1")!]), ":h": .list([ddS("x"), ddN("2")]),
            ":i": .map(["k": ddS("v")]), ":t": ddS("SS"),
        ]
        let texts: [DynamoDBExpressionTexts] = [
            .init(condition: "#r = :a AND (b < :b OR NOT c BETWEEN :b AND :b) AND d IN (:a, :c, :d, :e)", names: ["#r": "Name"], values: values),
            .init(filter: "attribute_type(#d.e[3], :t) OR begins_with(f, :c) AND contains(g, :a) OR size(#x) >= :b", names: ["#d": "a.b", "#x": "with space"], values: values),
            .init(filter: "NOT (a = :a AND b = :a) OR a = :a AND (b = :a OR c = :a)", values: values),
            .init(filter: "a = :a OR (b = :a OR c = :a)", values: values),
            .init(update: "SET a = :h, b[1].c = if_not_exists(b[1].c, :b) + :b, d = list_append(:h, d) REMOVE e ADD f :f, g :g DELETE h :f", values: values),
            .init(update: "SET m = :i, x = :d, y = :e, z = :c", values: values),
            .init(projection: "a, b.c[2], #r, #d", names: ["#r": "Name", "#d": "a.b"]),
            .init(keyCondition: "pk = :a AND sk BETWEEN :b AND :b", values: values),
        ]
        for original in texts {
            let used = original.values.filter { key, _ in
                DynamoDBExpressionKind.allCases.contains { original[$0]?.range(of: key + "\\b", options: .regularExpression) != nil }
            }
            var request = original
            request.values = used
            let first = try DynamoDBExpressions.parse(request)
            let written = first.written()
            let second = try DynamoDBExpressions.parse(written)
            #expect(second == first, "\(written)")
            // A request's placeholder maps carry the written ones as they are.
            let carried = DynamoDBExpressionTexts(
                keyCondition: written.keyCondition, filter: written.filter, condition: written.condition, update: written.update,
                projection: written.projection, attributes: written.attributes
            )
            #expect(carried == written)
            #expect(second.written() == written)
            for kind in DynamoDBExpressionKind.allCases {
                guard let text = written[kind] else { continue }
                // Nothing but placeholders, keywords, functions and punctuation.
                let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "#" && $0 != ":" })
                for word in words where !word.hasPrefix("#n") && !word.hasPrefix(":v") && Int(word) == nil {
                    #expect(["AND", "OR", "NOT", "BETWEEN", "IN", "SET", "REMOVE", "ADD", "DELETE", "size", "attribute_exists",
                             "attribute_not_exists", "attribute_type", "begins_with", "contains", "if_not_exists", "list_append"]
                        .contains(String(word)), "\(word) in \(text)")
                }
            }
        }
    }

    @Test("Trees built by hand are checked as parsed text is, the written size included")
    func validateBuilt() {
        let fine = DynamoDBExpressions(
            filter: .in(ddAt("a"), (0..<100).map { ddValue(ddN(String($0))) }),
            update: DynamoDBUpdate([.set(ddPath("a"), .operand(ddValue(ddS("x"))))])
        )
        #expect(throws: Never.self) { try fine.validate() }
        let tooMany = DynamoDBExpressions(filter: .in(ddAt("a"), (0..<101).map { ddValue(ddN(String($0))) }))
        #expect(throws: DynamoDBExpressionError(.tooManyOperands, kind: .filter, detail: "The IN operator is provided with too many operands; number of operands: 101")) {
            try tooMany.validate()
        }
        // 30 comparisons of paths 30 levels deep write more than 4 KB, though each is fine.
        let deep = DynamoDBAttributePath("a", (0..<30).map { .name("k\($0)") })
        let long = DynamoDBExpressions(condition: DynamoDBCondition.all((0..<30).map { .comparison(.path(deep), .equal, ddValue(ddN(String($0)))) }))
        #expect(throws: DynamoDBExpressionError.self) { try long.validate() }
        do {
            try long.validate()
        } catch {
            #expect(error.code == .tooLong)
            #expect(error.kind == .condition)
            #expect(error.description.hasPrefix("Invalid ConditionExpression: Expression size has exceeded the maximum allowed size; expression size: "))
        }
        let keys = DynamoDBExpressionKeys(partition: .init("pk", .string))
        let keyed = DynamoDBExpressions(update: DynamoDBUpdate([.remove(ddPath("pk"))]))
        #expect(throws: DynamoDBExpressionError(.keyAttributeInUpdate, kind: .update, detail: "Cannot update attribute pk. This attribute is part of the key")) {
            try keyed.validate(keys: keys)
        }
        #expect(throws: Never.self) { try keyed.validate() }
        #expect(DynamoDBExpressions().isEmpty)
        #expect(!keyed.isEmpty)
    }
}
