import Foundation
import Testing
@testable import PuggleDBKit

/// Reading DynamoDB's condition, filter, key-condition, update and projection expressions into one tree: comparators,
/// BETWEEN, IN, the functions, AND, OR and NOT with DynamoDB's precedence, document paths, placeholders, and the four
/// update clauses.
@Suite("DynamoDB expressions: parsing")
struct DynamoDBExpressionParserTests {
    static let numbers: [String: DynamoDBValue] = [":v": ddN("1"), ":w": ddN("2"), ":x": ddN("3")]

    @Test("Each comparator compares two operands, a path and a value either way round")
    func comparators() throws {
        for comparator in DynamoDBComparator.allCases {
            let condition = try ddCondition("Price \(comparator.rawValue) :v", values: Self.numbers)
            #expect(condition == .comparison(ddAt("Price"), comparator, ddValue(ddN("1"))))
        }
        let reversed = try ddCondition(":v<=Price", values: Self.numbers)
        #expect(reversed == .comparison(ddValue(ddN("1")), .lessOrEqual, ddAt("Price")))
        let paths = try ddCondition("Price <> ListPrice")
        #expect(paths == .comparison(ddAt("Price"), .notEqual, ddAt("ListPrice")))
    }

    @Test("Placeholders give real names and values; one name or value may be used twice")
    func placeholders() throws {
        let condition = try ddCondition(
            "#p.#q[3] = :v OR #p = :v", names: ["#p": "Pictures.Front", "#q": "size"], values: [":v": ddS("x")]
        )
        let nested = DynamoDBAttributePath("Pictures.Front", [.name("size"), .index(3)])
        #expect(condition == .or(
            .comparison(.path(nested), .equal, ddValue(ddS("x"))),
            .comparison(.path(DynamoDBAttributePath("Pictures.Front")), .equal, ddValue(ddS("x")))
        ))
    }

    @Test("Document paths: map keys after dots, list positions in brackets, white space between steps")
    func paths() throws {
        let condition = try ddCondition("a.b[2].c[0][10] = :v AND d . e [ 1 ] = :w", values: Self.numbers)
        #expect(condition == .and(
            .comparison(ddAt("a.b[2].c[0][10]"), .equal, ddValue(ddN("1"))),
            .comparison(ddAt("d.e[1]"), .equal, ddValue(ddN("2")))
        ))
        #expect(ddPath("a.b[2].c").description == "a.b[2].c")
        #expect(ddPath("a.b[2].c").messageForm == "[a, b, [2], c]")
        #expect(ddPath("a.b[2]").dereferenceCount == 2)
        #expect(ddPath("a.b").isPrefix(of: ddPath("a.b[2]")))
        #expect(!ddPath("a.b[2]").isPrefix(of: ddPath("a.b")))
    }

    @Test("OR binds loosest, then AND, then NOT; chains nest to the left")
    func precedence() throws {
        let a = DynamoDBCondition.comparison(ddAt("a"), .equal, ddValue(ddN("1")))
        let b = DynamoDBCondition.comparison(ddAt("b"), .equal, ddValue(ddN("2")))
        let c = DynamoDBCondition.comparison(ddAt("c"), .equal, ddValue(ddN("3")))
        #expect(try ddCondition("a = :v OR b = :w AND NOT c = :x", values: Self.numbers) == .or(a, .and(b, .not(c))))
        #expect(try ddCondition("a = :v AND b = :w OR c = :x", values: Self.numbers) == .or(.and(a, b), c))
        #expect(try ddCondition("a = :v AND b = :w AND c = :x", values: Self.numbers) == .and(.and(a, b), c))
        #expect(try ddCondition("a = :v OR b = :w OR c = :x", values: Self.numbers) == .or(.or(a, b), c))
        #expect(try ddCondition("(a = :v OR b = :w) AND c = :x", values: Self.numbers) == .and(.or(a, b), c))
        #expect(try ddCondition("a = :v AND (b = :w AND c = :x)", values: Self.numbers) == .and(a, .and(b, c)))
        #expect(try ddCondition("NOT a = :v AND b = :w", values: Self.numbers) == .and(.not(a), b))
        #expect(try ddCondition("NOT (a = :v AND b = :w)", values: Self.numbers) == .not(.and(a, b)))
        #expect(try ddCondition("NOT NOT a = :v", values: Self.numbers) == .not(.not(a)))
        #expect(try ddCondition("(a = :v)", values: Self.numbers) == a)
    }

    @Test("BETWEEN takes its own AND before the logical one; IN takes a list")
    func betweenAndIn() throws {
        let condition = try ddCondition("a BETWEEN :v AND :w AND b IN (:v, :w, :x)", values: Self.numbers)
        #expect(condition == .and(
            .between(ddAt("a"), lower: ddValue(ddN("1")), upper: ddValue(ddN("2"))),
            .in(ddAt("b"), [ddValue(ddN("1")), ddValue(ddN("2")), ddValue(ddN("3"))])
        ))
        let single = try ddCondition("a IN (:v)", values: Self.numbers)
        #expect(single == .in(ddAt("a"), [ddValue(ddN("1"))]))
        let paths = try ddCondition("a IN (b, c.d)")
        #expect(paths == .in(ddAt("a"), [ddAt("b"), ddAt("c.d")]))
    }

    @Test("Keywords read in any case; function names only in lower case")
    func keywordCase() throws {
        let condition = try ddCondition("a between :v and :w or not b in (:x)", values: Self.numbers)
        #expect(condition == .or(
            .between(ddAt("a"), lower: ddValue(ddN("1")), upper: ddValue(ddN("2"))),
            .not(.in(ddAt("b"), [ddValue(ddN("3"))]))
        ))
        #expect(ddError(.condition, "Attribute_Exists(a)") == "Invalid ConditionExpression: Invalid function name; function: Attribute_Exists")
        #expect(ddError(.condition, "Size(a) > :v") == "Invalid ConditionExpression: Invalid function name; function: Size")
    }

    @Test("The condition functions, and size as an operand anywhere an operand goes")
    func functions() throws {
        let values: [String: DynamoDBValue] = [":t": ddS("SS"), ":p": ddS("ab"), ":n": ddN("3")]
        let condition = try ddCondition(
            "attribute_exists(a.b) AND attribute_not_exists(c[1]) AND attribute_type(d, :t) AND begins_with(e, :p) "
                + "AND contains(f, :p) AND size(g) > :n AND contains(h, size(i)) AND size(j) BETWEEN :n AND size(k)",
            values: values
        )
        #expect(condition?.conjuncts == [
            .attributeExists(ddPath("a.b")),
            .attributeNotExists(ddPath("c[1]")),
            .attributeType(ddPath("d"), ddValue(ddS("SS"))),
            .beginsWith(ddAt("e"), ddValue(ddS("ab"))),
            .contains(ddAt("f"), ddValue(ddS("ab"))),
            .comparison(.size(ddPath("g")), .greater, ddValue(ddN("3"))),
            .contains(ddAt("h"), .size(ddPath("i"))),
            .between(.size(ddPath("j")), lower: ddValue(ddN("3")), upper: .size(ddPath("k"))),
        ])
    }

    @Test("A name that isn't reserved may be bare, even one that's also a function's name")
    func bareNames() throws {
        #expect(try ddCondition("contains = :v", values: Self.numbers) == .comparison(ddAt("contains"), .equal, ddValue(ddN("1"))))
        #expect(try ddCondition("a_1B = :v", values: Self.numbers) == .comparison(ddAt("a_1B"), .equal, ddValue(ddN("1"))))
    }

    @Test("Update expressions: SET with + and -, list_append and if_not_exists, REMOVE, ADD and DELETE, in order")
    func updates() throws {
        let values: [String: DynamoDBValue] = [
            ":v": ddN("1"), ":l": .list([ddS("x")]), ":z": ddN("0"), ":ss": .stringSet(["a"]),
        ]
        let text = "SET a = :v, b = b + :v, c = list_append(c, :l), d = if_not_exists(d, :z), e = :v - e, "
            + "f = list_append(:l, if_not_exists(f, :l)) REMOVE g, h[2] ADD i :v, j :ss DELETE k :ss"
        let update = try DynamoDBExpressions.parse(DynamoDBExpressionTexts(update: text, values: values)).update
        #expect(update?.actions == [
            .set(ddPath("a"), .operand(ddValue(ddN("1")))),
            .set(ddPath("b"), .plus(ddAt("b"), ddValue(ddN("1")))),
            .set(ddPath("c"), .operand(.listAppend(ddAt("c"), ddValue(.list([ddS("x")]))))),
            .set(ddPath("d"), .operand(.ifNotExists(ddPath("d"), ddValue(ddN("0"))))),
            .set(ddPath("e"), .minus(ddValue(ddN("1")), ddAt("e"))),
            .set(ddPath("f"), .operand(.listAppend(ddValue(.list([ddS("x")])), .ifNotExists(ddPath("f"), ddValue(.list([ddS("x")])))))),
            .remove(ddPath("g")),
            .remove(ddPath("h[2]")),
            .add(ddPath("i"), ddN("1")),
            .add(ddPath("j"), .stringSet(["a"])),
            .delete(ddPath("k"), .stringSet(["a"])),
        ])
    }

    @Test("Update clauses come in any order and any case, each once, and keep the order they were written in")
    func updateClauseOrder() throws {
        let update = try DynamoDBExpressions.parse(
            DynamoDBExpressionTexts(update: "remove a set b = :v add c :v", values: [":v": ddN("1")])
        ).update
        #expect(update?.actions == [.remove(ddPath("a")), .set(ddPath("b"), .operand(ddValue(ddN("1")))), .add(ddPath("c"), ddN("1"))])
        #expect(update?.actions(in: .set) == [.set(ddPath("b"), .operand(ddValue(ddN("1"))))])
        #expect(update?.actions.map(\.clause) == [.remove, .set, .add])
        // A dash between names is a minus in a SET value.
        let minus = try DynamoDBExpressions.parse(DynamoDBExpressionTexts(update: "SET a = b-c")).update
        #expect(minus?.actions == [.set(ddPath("a"), .minus(ddAt("b"), ddAt("c")))])
    }

    @Test("Projection expressions: paths separated by commas")
    func projections() throws {
        let projection = try DynamoDBExpressions.parse(
            DynamoDBExpressionTexts(projection: "a, b.c, #n[1] ,d", names: ["#n": "Year"])
        ).projection
        #expect(projection == DynamoDBProjectionPaths([ddPath("a"), ddPath("b.c"), ddPath("Year[1]"), ddPath("d")]))
    }

    @Test("One request's expressions share their placeholders, each used by any of them")
    func sharedPlaceholders() throws {
        let texts = DynamoDBExpressionTexts(
            keyCondition: "#id = :id", filter: "#n > :v", projection: "#id, #n",
            names: ["#id": "Id", "#n": "Name"], values: [":id": ddS("u1"), ":v": ddN("1")]
        )
        let expressions = try DynamoDBExpressions.parse(texts)
        #expect(expressions.keyCondition == .comparison(ddAt("Id"), .equal, ddValue(ddS("u1"))))
        #expect(expressions.filter == .comparison(ddAt("Name"), .greater, ddValue(ddN("1"))))
        #expect(expressions.projection == DynamoDBProjectionPaths([ddPath("Id"), ddPath("Name")]))
        #expect(expressions.condition == nil && expressions.update == nil)
    }

    @Test("The trees' helpers: AND and OR chains built and taken apart")
    func chains() {
        let a = DynamoDBCondition.attributeExists(ddPath("a"))
        let b = DynamoDBCondition.attributeExists(ddPath("b"))
        let c = DynamoDBCondition.attributeExists(ddPath("c"))
        #expect(DynamoDBCondition.all([a, b, c]) == .and(.and(a, b), c))
        #expect(DynamoDBCondition.any([a, b, c]) == .or(.or(a, b), c))
        #expect(DynamoDBCondition.all([]) == nil)
        #expect(DynamoDBCondition.all([a]) == a)
        #expect(DynamoDBCondition.and(a, .and(b, c)).conjuncts == [a, b, c])
        #expect(DynamoDBCondition.or(a, .or(b, c)).disjuncts == [a, b, c])
        #expect(DynamoDBCondition.or(a, b).conjuncts == [.or(a, b)])
    }

    @Test("DynamoDB's 573 reserved words, matched in any case, kept with AWS's own spellings")
    func reservedWords() {
        #expect(DynamoDBReservedWords.all.count == 573)
        #expect(DynamoDBReservedWords.list.count == 573)
        for word in ["size", "Name", "YEAR", "FLATTERN", "INNTER", "LOGED", "ttl", "Status"] {
            #expect(DynamoDBReservedWords.contains(word), "\(word)")
        }
        for word in ["contains", "remove", "Price", "Id", "attribute_exists"] {
            #expect(!DynamoDBReservedWords.contains(word), "\(word)")
        }
    }
}
