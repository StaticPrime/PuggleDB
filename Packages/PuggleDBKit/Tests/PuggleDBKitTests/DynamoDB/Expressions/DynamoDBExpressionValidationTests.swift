import Foundation
import Testing
@testable import PuggleDBKit

/// What DynamoDB refuses in an expression, found before sending and said in DynamoDB's words: syntax, reserved words,
/// placeholders, the 4 KB, 300-operator, 100-operand and 32-level limits, functions out of place, operand types,
/// BETWEEN's bounds, overlapping paths and repeated clauses.
@Suite("DynamoDB expressions: validation")
struct DynamoDBExpressionValidationTests {
    // MARK: Syntax

    @Test("A syntax error names the token and the text around it, and says where it is")
    func syntax() {
        #expect(ddError(.condition, "a = = :v") == "Invalid ConditionExpression: Syntax error; token: \"=\", near: \"= = :v\"")
        #expect(ddError(.condition, "a = :v AND") == "Invalid ConditionExpression: Syntax error; token: \"<EOF>\", near: \"AND\"")
        #expect(ddError(.update, "SET a = :v,") == "Invalid UpdateExpression: Syntax error; token: \"<EOF>\", near: \",\"")
        #expect(ddError(.condition, "a") == "Invalid ConditionExpression: Syntax error; token: \"<EOF>\", near: \"a\"")
        #expect(ddError(.condition, "a = 5") == "Invalid ConditionExpression: Syntax error; token: \"5\", near: \"= 5\"")
        #expect(ddError(.condition, "a < b < c") == "Invalid ConditionExpression: Syntax error; token: \"<\", near: \"b < c\"")
        #expect(ddError(.condition, "a = :v b = :w") == "Invalid ConditionExpression: Syntax error; token: \"b\", near: \":v b =\"")
        #expect(ddError(.filter, "a-b = :v") == "Invalid FilterExpression: Syntax error; token: \"-\", near: \"a-b\"")
        #expect(ddError(.condition, "a = :v é") == "Invalid ConditionExpression: Syntax error; token: \"é\", near: \":v é\"")
        #expect(ddError(.condition, "# = :v") == "Invalid ConditionExpression: Syntax error; token: \"#\", near: \"# =\"")
        #expect(ddError(.condition, "a IN ()") == "Invalid ConditionExpression: Syntax error; token: \")\", near: \"()\"")
        #expect(ddError(.condition, "a BETWEEN :v OR :w") == "Invalid ConditionExpression: Syntax error; token: \"OR\", near: \":v OR :w\"")
        #expect(ddError(.condition, "_a = :v") == "Invalid ConditionExpression: Syntax error; token: \"_\", near: \"_a\"")
        #expect(ddError(.update, "SET a = :v b = :w") == "Invalid UpdateExpression: Syntax error; token: \"b\", near: \":v b =\"")
        #expect(ddError(.update, "SET a = b + c + :v") == "Invalid UpdateExpression: Syntax error; token: \"+\", near: \"c + :v\"")
        #expect(ddError(.update, "SET a :v") == "Invalid UpdateExpression: Syntax error; token: \":v\", near: \"a :v\"")
        #expect(ddError(.update, "ADD a b") == "Invalid UpdateExpression: Syntax error; token: \"b\", near: \"a b\"")
        #expect(ddError(.update, "UPSERT a = :v") == "Invalid UpdateExpression: Syntax error; token: \"UPSERT\", near: \"UPSERT a\"")
        #expect(ddError(.update, "SET remove = :v") == "Invalid UpdateExpression: Syntax error; token: \"remove\", near: \"SET remove =\"")
        #expect(ddError(.projection, "a,") == "Invalid ProjectionExpression: Syntax error; token: \"<EOF>\", near: \",\"")
        #expect(ddError(.projection, "a b") == "Invalid ProjectionExpression: Syntax error; token: \"b\", near: \"a b\"")

        let error = ddParseError(DynamoDBExpressionTexts(condition: "attribute_exists(a) AND AND b", names: [:]))
        #expect(error?.code == .syntax)
        #expect(error?.kind == .condition)
        #expect(error?.range == 24..<27)
        // Offsets count UTF-16, as text views do.
        let emoji = ddParseError(DynamoDBExpressionTexts(condition: "a = :v 😀", values: [":v": ddN("1")]))
        #expect(emoji?.range == 7..<9)
    }

    @Test("List indexes: digits without a leading zero, in range")
    func listIndexes() {
        #expect(ddError(.condition, "a[01] = :v") == "Invalid ConditionExpression: Syntax error; token: \"01\", near: \"[01]\"")
        #expect(ddError(.condition, "a[-1] = :v") == "Invalid ConditionExpression: Syntax error; token: \"-\", near: \"[-1\"")
        #expect(ddError(.condition, "a[1.5] = :v") == "Invalid ConditionExpression: Syntax error; token: \".\", near: \"1.5\"")
        #expect(ddError(.condition, "a[#i] = :v", names: ["#i": "x"]) == "Invalid ConditionExpression: Syntax error; token: \"#i\", near: \"[#i]\"")
        #expect(ddError(.condition, "a[99999999999] = :v") == "Invalid ConditionExpression: List index is not within the allowable range; index: [99999999999]")
        #expect(ddError(.condition, "a[0] = :v") == nil)
        #expect(ddError(.condition, "a[2147483647] = :v") == nil)
    }

    @Test("An empty or blank expression is refused")
    func empty() {
        #expect(ddError(.condition, "") == "Invalid ConditionExpression: The expression can not be empty;")
        #expect(ddError(.update, "  \n ") == "Invalid UpdateExpression: The expression can not be empty;")
        #expect(ddError(.projection, "") == "Invalid ProjectionExpression: The expression can not be empty;")
        #expect(throws: DynamoDBExpressionError(.empty, kind: .update, detail: "The expression can not be empty;")) {
            try DynamoDBExpressions(update: DynamoDBUpdate([])).validate()
        }
        #expect(throws: DynamoDBExpressionError(.empty, kind: .projection, detail: "The expression can not be empty;")) {
            try DynamoDBExpressions(projection: DynamoDBProjectionPaths([])).validate()
        }
    }

    @Test("An expression may be 4 KB of UTF-8 and no more")
    func size() {
        let padding = String(repeating: " ", count: 4096 - "a = :v".utf8.count)
        #expect(ddError(.filter, "a = :v" + padding) == nil)
        #expect(ddError(.filter, "a = :v" + padding + " ") == "Invalid FilterExpression: Expression size has exceeded the maximum allowed size; expression size: 4097")
        let accented = "a = :v" + String(repeating: "é", count: 2046)
        #expect(ddError(.filter, accented)?.contains("expression size: 4098") == true)
    }

    // MARK: Names and placeholders

    @Test("A reserved word can't be a bare name anywhere in a path, in any case; through a placeholder it can")
    func reservedWords() {
        #expect(ddError(.condition, "size = :v") == "Invalid ConditionExpression: Attribute name is a reserved keyword; reserved keyword: size")
        #expect(ddError(.condition, "a.Name = :v") == "Invalid ConditionExpression: Attribute name is a reserved keyword; reserved keyword: Name")
        #expect(ddError(.projection, "Id, Year") == "Invalid ProjectionExpression: Attribute name is a reserved keyword; reserved keyword: Year")
        #expect(ddError(.update, "SET Status = :v") == "Invalid UpdateExpression: Attribute name is a reserved keyword; reserved keyword: Status")
        #expect(ddError(.condition, "AND = :v") == "Invalid ConditionExpression: Syntax error; token: \"AND\", near: \"AND =\"")
        #expect(ddError(.condition, "a.in = :v") == "Invalid ConditionExpression: Syntax error; token: \"in\", near: \".in =\"")
        #expect(ddError(.condition, "#s = :v", names: ["#s": "size"]) == nil)
    }

    @Test("Every placeholder used is defined, and every one defined is used by some expression")
    func undefinedAndUnused() {
        #expect(ddError(.condition, "#a = :v") == "Invalid ConditionExpression: An expression attribute name used in the document path is not defined; attribute name: #a")
        #expect(ddError(.update, "SET a = :zz", values: [:]) == "Invalid UpdateExpression: An expression attribute value used in expression is not defined; attribute value: :zz")
        #expect(ddError(.condition, "a = :v", names: ["#b": "b", "#a": "a"]) == "Value provided in ExpressionAttributeNames unused in expressions: keys: {#a, #b}")
        #expect(ddError(.condition, "a = :v", values: [":v": ddN("1"), ":w": ddN("2")]) == "Value provided in ExpressionAttributeValues unused in expressions: keys: {:w}")
        // One map serves every expression of the request.
        let texts = DynamoDBExpressionTexts(
            condition: "attribute_exists(#a)", update: "SET #a = :v", names: ["#a": "a"], values: [":v": ddN("1")]
        )
        #expect(ddParseError(texts) == nil)
        let error = ddParseError(DynamoDBExpressionTexts(condition: "a = :v", names: ["#x": "x"], values: [":v": ddN("1")]))
        #expect(error?.code == .unusedNames)
        #expect(error?.kind == nil)
    }

    @Test("Placeholder keys are # or : then letters, digits and underscores, at most 255 bytes; maps need expressions")
    func placeholderKeys() {
        #expect(ddError(.condition, "a = :v", names: ["a": "a"]) == "ExpressionAttributeNames contains invalid key: Syntax error; key: \"a\"")
        #expect(ddError(.condition, "a = :v", names: ["#a-b": "a"]) == "ExpressionAttributeNames contains invalid key: Syntax error; key: \"#a-b\"")
        #expect(ddError(.condition, "a = :v", values: ["v": ddN("1")]) == "ExpressionAttributeValues contains invalid key: Syntax error; key: \"v\"")
        #expect(ddError(.condition, "a = :v", values: [":": ddN("1")]) == "ExpressionAttributeValues contains invalid key: Syntax error; key: \":\"")
        let longest = "#" + String(repeating: "n", count: 254)
        #expect(ddError(.condition, "\(longest) = :v", names: [longest: "a"]) == nil)
        let tooLong = longest + "n"
        #expect(ddError(.condition, "\(tooLong) = :v", names: [tooLong: "a"]) == "ExpressionAttributeNames contains invalid key: The key is longer than 255 bytes; key: \"\(tooLong)\"")
        #expect(ddParseError(DynamoDBExpressionTexts(names: ["#a": "a"]))?.description == "ExpressionAttributeNames can only be specified when using expressions")
        #expect(ddParseError(DynamoDBExpressionTexts(values: [":v": ddN("1")]))?.description == "ExpressionAttributeValues can only be specified when using expressions")
        #expect(ddParseError(DynamoDBExpressionTexts()) == nil)
    }

    // MARK: Limits

    @Test("At most 300 operators and functions; DynamoDB always reports 301")
    func operatorLimit() {
        let comparisons = Array(repeating: "a = :v", count: 150)
        // 150 comparisons, 149 ORs and a NOT.
        #expect(ddError(.condition, "NOT (" + comparisons.joined(separator: " OR ") + ")") == nil)
        let more = Array(repeating: "a = :v", count: 151).joined(separator: " OR ")
        #expect(ddError(.condition, more) == "Invalid ConditionExpression: The expression contains too many operators; operator count: 301")
        // Functions count, and so do an update's + and -; a SET's = doesn't.
        let sets = (0..<299).map { "a\($0)=b+c" }.joined(separator: ",")
        #expect(ddError(.update, "SET " + sets + ",z=if_not_exists(y,:v)") == nil)
        let tooMany = (0..<300).map { "a\($0)=b+c" }.joined(separator: ",")
        #expect(ddError(.update, "SET " + tooMany + ",z=if_not_exists(y,:v)") == "Invalid UpdateExpression: The expression contains too many operators; operator count: 301")
        let plain = (0..<320).map { "a\($0) = :v" }.joined(separator: ", ")
        #expect(ddError(.update, "SET " + plain) == nil)
    }

    @Test("Chains of 300 operators read, check, write and compare without a deep stack")
    func longChains() throws {
        let text = Array(repeating: "a = :v", count: 150).joined(separator: " OR ")
        let texts = DynamoDBExpressionTexts(filter: "NOT (" + text + ")", values: [":v": ddN("1")])
        let parsed = try DynamoDBExpressions.parse(texts)
        let written = parsed.written()
        #expect(written.filter?.hasPrefix("NOT (#n0 = :v0 OR #n0 = :v0 OR ") == true)
        let reparsed = try DynamoDBExpressions.parse(written)
        #expect(reparsed == parsed)
        #expect(Set([parsed, reparsed]).count == 1)
        if case .not(let chain) = try #require(parsed.filter) {
            #expect(chain.disjuncts.count == 150)
        } else {
            Issue.record("Not a NOT")
        }
        // Built by hand: 151 comparisons and 150 ANDs is one too many.
        let comparisons = (0..<151).map { DynamoDBCondition.comparison(ddAt("a\($0)"), .equal, ddValue(ddN("1"))) }
        let built = DynamoDBExpressions(condition: DynamoDBCondition.all(comparisons))
        #expect(throws: DynamoDBExpressionError(.tooManyOperators, kind: .condition, detail: "The expression contains too many operators; operator count: 301")) {
            try built.validate()
        }
        #expect(built.condition?.conjuncts.count == 151)
        #expect(DynamoDBExpressionKeys.attributeNames(in: try #require(built.condition)).count == 151)
        let fits = DynamoDBExpressions(condition: DynamoDBCondition.all(Array(comparisons.prefix(150))))
        #expect(throws: Never.self) { try fits.validate() }
    }

    @Test("Parentheses, NOT and functions nest at most 32 levels deep")
    func nesting() {
        func nested(_ levels: Int) -> String {
            String(repeating: "(a = :v AND ", count: levels) + "a = :v" + String(repeating: ")", count: levels)
        }
        #expect(ddError(.condition, nested(32)) == nil)
        let tooDeep = "Invalid ConditionExpression: The expression nests parentheses, NOT and functions more than 32 levels deep, more than PuggleDB reads."
        #expect(ddError(.condition, nested(33)) == tooDeep)
        #expect(ddError(.condition, String(repeating: "NOT ", count: 32) + "a = :v") == nil)
        #expect(ddError(.condition, String(repeating: "NOT ", count: 33) + "a = :v") == tooDeep)
        // Thousands of levels are refused without reading them all.
        #expect(ddError(.condition, String(repeating: "(", count: 2000)) == tooDeep)
        func appended(_ levels: Int) -> String {
            "SET a = " + String(repeating: "list_append(", count: levels) + "b" + String(repeating: ", :l)", count: levels)
        }
        #expect(ddError(.update, appended(32), values: [":l": .list([])]) == nil)
        #expect(ddError(.update, appended(33), values: [":l": .list([])])?.contains("more than 32 levels deep") == true)
        // Trees built by hand are held to the same depth before they're written.
        var deep = DynamoDBCondition.attributeExists(ddPath("a"))
        for _ in 0..<40 { deep = .not(deep) }
        #expect(throws: DynamoDBExpressionError.self) { try DynamoDBExpressions(condition: deep).validate() }
    }

    @Test("IN takes at most 100 operands")
    func inLimit() {
        let hundred = Array(repeating: ":v", count: 100).joined(separator: ", ")
        #expect(ddError(.filter, "a IN (\(hundred))") == nil)
        #expect(ddError(.filter, "a IN (\(hundred), :w)") == "Invalid FilterExpression: The IN operator is provided with too many operands; number of operands: 101")
        let built = DynamoDBExpressions(filter: .in(ddAt("a"), []))
        #expect(throws: DynamoDBExpressionError(.operandCount, kind: .filter, detail: "Incorrect number of operands for operator or function; operator or function: IN, number of operands: 0")) {
            try built.validate()
        }
    }

    @Test("A path may have 32 dereferences and no more")
    func depth() {
        let deep = "a" + String(repeating: ".b", count: 32)
        #expect(ddError(.projection, deep) == nil)
        #expect(ddError(.projection, deep + "[0]") == "Invalid ProjectionExpression: The document path has too many nesting levels; nesting levels: 33")
        let built = DynamoDBExpressions(condition: .attributeExists(DynamoDBAttributePath("a", [.name("")])))
        #expect(throws: DynamoDBExpressionError.self) { try built.validate() }
    }

    // MARK: Functions

    @Test("Functions only where they belong")
    func misplacedFunctions() {
        #expect(ddError(.condition, "size(a)") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: size")
        #expect(ddError(.condition, "size(a) AND b = :v") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: size")
        #expect(ddError(.condition, "(size(a))") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: size")
        #expect(ddError(.condition, "attribute_exists(a) = :v") == "Invalid ConditionExpression: Syntax error; token: \"=\", near: \") = :v\"")
        #expect(ddError(.condition, "a = attribute_exists(b)") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: attribute_exists")
        #expect(ddError(.condition, "if_not_exists(a, :v) = :w") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: if_not_exists")
        #expect(ddError(.condition, "a = list_append(b, :v)") == "Invalid ConditionExpression: The function is not allowed to be used this way in an expression; function: list_append")
        #expect(ddError(.update, "SET a = size(b)") == "Invalid UpdateExpression: The function is not allowed in an update expression; function: size")
        #expect(ddError(.update, "SET a = begins_with(b, :s)") == "Invalid UpdateExpression: The function is not allowed in an update expression; function: begins_with")
        #expect(ddError(.condition, "foo(a)") == "Invalid ConditionExpression: Invalid function name; function: foo")
        #expect(ddError(.condition, "a = foo(b)") == "Invalid ConditionExpression: Invalid function name; function: foo")
        #expect(ddError(.update, "SET a = foo(b)") == "Invalid UpdateExpression: Invalid function name; function: foo")
        // Trees built by hand are checked the same way.
        #expect(throws: DynamoDBExpressionError(.misplacedFunction, kind: .condition, detail: "The function is not allowed to be used this way in an expression; function: if_not_exists")) {
            try DynamoDBExpressions(condition: .comparison(.ifNotExists(ddPath("a"), ddAt("b")), .equal, ddAt("c"))).validate()
        }
        #expect(throws: DynamoDBExpressionError(.misplacedFunction, kind: .update, detail: "The function is not allowed in an update expression; function: size")) {
            try DynamoDBExpressions(update: DynamoDBUpdate([.set(ddPath("a"), .operand(.size(ddPath("b"))))])).validate()
        }
    }

    @Test("Functions take their number of operands, and a document path where they need one")
    func functionOperands() {
        #expect(ddError(.condition, "begins_with(a)") == "Invalid ConditionExpression: Incorrect number of operands for operator or function; operator or function: begins_with, number of operands: 1")
        #expect(ddError(.condition, "attribute_exists(a, b)") == "Invalid ConditionExpression: Incorrect number of operands for operator or function; operator or function: attribute_exists, number of operands: 2")
        #expect(ddError(.condition, "size() > :v") == "Invalid ConditionExpression: Incorrect number of operands for operator or function; operator or function: size, number of operands: 0")
        #expect(ddError(.update, "SET a = list_append(a)") == "Invalid UpdateExpression: Incorrect number of operands for operator or function; operator or function: list_append, number of operands: 1")
        #expect(ddError(.condition, "attribute_exists(:v)") == "Invalid ConditionExpression: Operator or function requires a document path; operator or function: attribute_exists")
        #expect(ddError(.condition, "attribute_type(:s, :s)") == "Invalid ConditionExpression: Operator or function requires a document path; operator or function: attribute_type")
        #expect(ddError(.condition, "size(:v) > :w") == "Invalid ConditionExpression: Operator or function requires a document path; operator or function: size")
        #expect(ddError(.update, "SET a = if_not_exists(:v, :w)") == "Invalid UpdateExpression: Operator or function requires a document path; operator or function: if_not_exists")
    }

    // MARK: Operand types

    @Test("Value operands of the types each operator and function takes")
    func operandTypes() {
        let values: [String: DynamoDBValue] = [
            ":b": .bool(true), ":n": ddN("1"), ":s": ddS("x"), ":ss": .stringSet(["a"]), ":ns": .numberSet([DynamoDBNumber("1")!]),
            ":l": .list([]), ":m": .map([:]), ":nul": .null, ":bin": .binary(Data([1])), ":type": ddS("XYZ"),
        ]
        func error(_ kind: DynamoDBExpressionKind, _ text: String) -> String? {
            let used = values.filter { key, _ in text.range(of: key + "\\b", options: .regularExpression) != nil }
            return ddError(kind, text, values: used)
        }
        #expect(error(.condition, "a < :b") == "Invalid ConditionExpression: Incorrect operand type for operator or function; operator or function: <, operand type: BOOL")
        #expect(error(.condition, ":m >= a") == "Invalid ConditionExpression: Incorrect operand type for operator or function; operator or function: >=, operand type: M")
        #expect(error(.condition, "a = :b") == nil)
        #expect(error(.condition, "a <> :m") == nil)
        #expect(error(.condition, "a < :bin") == nil)
        #expect(error(.condition, "a BETWEEN :l AND :l") == "Invalid ConditionExpression: Incorrect operand type for operator or function; operator or function: BETWEEN, operand type: L")
        #expect(error(.condition, "begins_with(a, :n)") == "Invalid ConditionExpression: Incorrect operand type for operator or function; operator or function: begins_with, operand type: N")
        #expect(error(.condition, "begins_with(a, :bin)") == nil)
        #expect(error(.condition, "attribute_type(a, :n)") == "Invalid ConditionExpression: Incorrect operand type for operator or function; operator or function: attribute_type, operand type: N")
        #expect(error(.condition, "attribute_type(a, :type)") == "Invalid ConditionExpression: Invalid attribute type name found in type condition; attribute type: XYZ")
        #expect(error(.condition, "attribute_type(a, :s)") == "Invalid ConditionExpression: Invalid attribute type name found in type condition; attribute type: x")
        for type in DynamoDBValueType.allCases {
            #expect(ddError(.condition, "attribute_type(a, :t)", values: [":t": ddS(type.rawValue)]) == nil)
        }
        #expect(error(.update, "SET a = b + :s") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator or function: +, operand type: S")
        #expect(error(.update, "SET a = :l - b") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator or function: -, operand type: L")
        #expect(error(.update, "SET a = list_append(a, :s)") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator or function: list_append, operand type: S")
        #expect(error(.update, "ADD a :s") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator: ADD, operand type: STRING, typeSet: ALLOWED_FOR_ADD_OPERAND")
        #expect(error(.update, "ADD a :m") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator: ADD, operand type: MAP, typeSet: ALLOWED_FOR_ADD_OPERAND")
        #expect(error(.update, "DELETE a :n") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator: DELETE, operand type: NUMBER, typeSet: ALLOWED_FOR_DELETE_OPERAND")
        #expect(error(.update, "DELETE a :nul") == "Invalid UpdateExpression: Incorrect operand type for operator or function; operator: DELETE, operand type: NULL, typeSet: ALLOWED_FOR_DELETE_OPERAND")
        #expect(error(.update, "ADD a :n, b :ss, c :ns DELETE d :ss") == nil)
    }

    @Test("BETWEEN's bounds have one type and the lower isn't above the upper: numbers by value, strings and binary by bytes")
    func betweenBounds() {
        func error(_ low: DynamoDBValue, _ high: DynamoDBValue) -> String? {
            ddError(.condition, "a BETWEEN :lo AND :hi", values: [":lo": low, ":hi": high])
        }
        #expect(error(ddN("5"), ddN("1")) == "Invalid ConditionExpression: The BETWEEN operator requires upper bound to be greater than or equal to lower bound; lower bound operand: AttributeValue: {N:5}, upper bound operand: AttributeValue: {N:1}")
        #expect(error(ddN("1"), ddS("a")) == "Invalid ConditionExpression: The BETWEEN operator requires same data type for lower and upper bounds; lower bound operand: AttributeValue: {N:1}, upper bound operand: AttributeValue: {S:a}")
        #expect(error(ddN("9"), ddN("10")) == nil)
        #expect(error(ddN("-10"), ddN("-9.5")) == nil)
        #expect(error(ddN("1.50"), ddN("1.5")) == nil)
        #expect(error(ddS("a"), ddS("B"))?.contains("requires upper bound") == true)
        #expect(error(ddS("B"), ddS("a")) == nil)
        #expect(error(.binary(Data([2])), .binary(Data([1, 9]))) != nil)
        #expect(error(.binary(Data([1])), .binary(Data([1, 0]))) == nil)
        // A path at either end isn't checked here.
        #expect(ddError(.condition, "a BETWEEN b AND :v") == nil)
    }

    // MARK: Paths and clauses

    @Test("Two update or projection paths may not overlap or conflict")
    func overlappingPaths() {
        #expect(ddError(.update, "SET a = :v, a.b = :w") == "Invalid UpdateExpression: Two document paths overlap with each other; must remove or rewrite one of these paths; path one: [a], path two: [a, b]")
        #expect(ddError(.update, "SET a[1] = :v REMOVE a") == "Invalid UpdateExpression: Two document paths overlap with each other; must remove or rewrite one of these paths; path one: [a, [1]], path two: [a]")
        #expect(ddError(.update, "SET a = :v ADD a :w") == "Invalid UpdateExpression: Two document paths overlap with each other; must remove or rewrite one of these paths; path one: [a], path two: [a]")
        #expect(ddError(.update, "SET a.b = :v, a[0] = :w") == "Invalid UpdateExpression: Two document paths conflict with each other; must remove or rewrite one of these paths; path one: [a, b], path two: [a, [0]]")
        #expect(ddError(.projection, "a, b, a.c") == "Invalid ProjectionExpression: Two document paths overlap with each other; must remove or rewrite one of these paths; path one: [a], path two: [a, c]")
        #expect(ddError(.projection, "a.b, a.b") == "Invalid ProjectionExpression: Two document paths overlap with each other; must remove or rewrite one of these paths; path one: [a, b], path two: [a, b]")
        #expect(ddError(.projection, "a[0].x, a.y") == "Invalid ProjectionExpression: Two document paths conflict with each other; must remove or rewrite one of these paths; path one: [a, [0], x], path two: [a, y]")
        #expect(ddError(.update, "SET a.b = :v, a.c = :w, a[0].x = b REMOVE c[1], c[2]")?.contains("conflict") == true)
        #expect(ddError(.update, "SET a.b = :v, a.c = :w REMOVE c[1], c[2] ADD d.e :v") == nil)
        #expect(ddError(.projection, "a.b, a.c, a.bb, ab") == nil)
        // Reading a path while setting it is fine.
        #expect(ddError(.update, "SET a = a + :v, b = if_not_exists(b, a)") == nil)
    }

    @Test("Each update clause at most once, in any case")
    func repeatedClauses() {
        #expect(ddError(.update, "SET a = :v SET b = :w") == "Invalid UpdateExpression: The \"SET\" section can only be used once in an update expression;")
        #expect(ddError(.update, "remove a SET b = :v Remove c") == "Invalid UpdateExpression: The \"REMOVE\" section can only be used once in an update expression;")
        #expect(ddError(.update, "SET a = :v REMOVE b ADD c :v DELETE d :ss", values: [":v": ddN("1"), ":ss": .stringSet(["x"])]) == nil)
    }

    @Test("Parentheses directly around parentheses are redundant")
    func redundantParentheses() {
        #expect(ddError(.condition, "((a = :v))") == "Invalid ConditionExpression: The expression has redundant parentheses;")
        #expect(ddError(.filter, "b = :w AND NOT ((a = :v))") == "Invalid FilterExpression: The expression has redundant parentheses;")
        #expect(ddError(.condition, "(a = :v)") == nil)
        #expect(ddError(.condition, "((a = :v) AND b = :w)") == nil)
        #expect(ddError(.condition, "(NOT (a = :v))") == nil)
        let error = ddParseError(DynamoDBExpressionTexts(condition: "b = :v OR ((a = :v))", values: [":v": ddN("1")]))
        #expect(error?.range == 10..<11)
    }

    @Test("Messages read as DynamoDB's: the expression's name first, except for the placeholder maps and keys")
    func messageShape() {
        let error = DynamoDBExpressionError(.syntax, kind: .keyCondition, detail: "x")
        #expect(error.description == "Invalid KeyConditionExpression: x")
        #expect(error.errorDescription == "Invalid KeyConditionExpression: x")
        #expect(DynamoDBExpressionError(.unusedValues, kind: nil, detail: "y").description == "y")
        #expect(DynamoDBExpressionError(.keyAttributeInUpdate, kind: .update, detail: "z").description == "z")
        #expect(DynamoDBExpressionKind.keyCondition.isCondition && !DynamoDBExpressionKind.update.isCondition)
    }
}
