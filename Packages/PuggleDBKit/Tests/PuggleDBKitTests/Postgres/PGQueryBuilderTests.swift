import Foundation
import Testing
@testable import PuggleDBKit

/// Column types the PostgreSQL tests write values for.
enum PGTestTypes {
    static let integer = PGType(oid: PGTypeOID.int4, name: "integer", category: .integer)
    static let bigint = PGType(oid: PGTypeOID.int8, name: "bigint", category: .integer)
    static let numeric = PGType(oid: PGTypeOID.numeric, name: "numeric(10,2)", category: .decimal)
    static let text = PGType(oid: PGTypeOID.text, name: "text", category: .text)
    static let varchar = PGType(oid: PGTypeOID.varchar, name: "character varying(40)", category: .text)
    static let boolean = PGType(oid: PGTypeOID.bool, name: "boolean", category: .boolean)
    static let timestamptz = PGType(oid: PGTypeOID.timestamptz, name: "timestamp with time zone", category: .timestamp)
    static let date = PGType(oid: PGTypeOID.date, name: "date", category: .date)
    static let uuid = PGType(oid: PGTypeOID.uuid, name: "uuid", category: .uuid)
    static let jsonb = PGType(oid: PGTypeOID.jsonb, name: "jsonb", category: .json)
    static let json = PGType(oid: PGTypeOID.json, name: "json", category: .json)
    static let textArray = PGType(oid: 1009, name: "text[]", category: .array, elementOID: PGTypeOID.text)
    static let varcharArray = PGType(oid: 1015, name: "character varying(10)[]", category: .array, elementOID: PGTypeOID.varchar)
    static let bigintArray = PGType(oid: 1016, name: "bigint[]", category: .array, elementOID: PGTypeOID.int8)
    static let int4range = PGType(oid: 3904, name: "int4range", category: .range)
    static let money = PGType(oid: PGTypeOID.money, name: "money", category: .money)
    static let mood = PGType(oid: 16_400, name: "mood", category: .enumeration, enumLabels: ["sad", "ok"])

    /// The columns of the table the builder tests filter.
    static let orders: [String: PGType] = [
        "id": integer, "total": numeric, "status": text, "note": varchar, "paid": boolean, "created_at": timestamptz, "day": date,
        "token": uuid, "data": jsonb, "raw": json, "tags": textArray, "codes": varcharArray, "ids": bigintArray, "span": int4range,
        "price": money, "mood": mood, "Order Total": numeric, "order": text,
    ]
}

/// The visual query builder for SQL tables: the WHERE and ORDER BY it writes, reading the filter bar back, and
/// changing its rows.
@Suite("PostgreSQL query builder")
struct PGQueryBuilderTests {
    private static func builder(_ match: PGConditionGroup.Match = .all, _ conditions: PGCondition...) -> PGQueryBuilder {
        PGQueryBuilder(root: PGConditionGroup(match: match, items: conditions.map(PGConditionItem.condition)))
    }

    private static func written(_ condition: PGCondition, types: [String: PGType] = PGTestTypes.orders) -> String {
        builder(.all, condition).whereClause(types: types)
    }

    // MARK: Writing

    @Test("Comparisons quote names and literals; numbers and booleans stay bare only where the column's type is numeric or boolean")
    func comparisons() {
        #expect(Self.written(PGCondition(column: "status", op: .equals, values: ["shipped"])) == "status = 'shipped'")
        #expect(Self.written(PGCondition(column: "total", op: .greater, values: ["100"])) == "total > 100")
        #expect(Self.written(PGCondition(column: "total", op: .greater, values: ["100"]), types: [:]) == "total > '100'")
        #expect(Self.written(PGCondition(column: "total", op: .lessOrEqual, values: ["-2.5e3"])) == "total <= -2.5e3")
        #expect(Self.written(PGCondition(column: "total", op: .notEquals, values: ["12a"])) == "total <> '12a'")
        #expect(Self.written(PGCondition(column: "id", op: .equals, values: [" 7"])) == "id = ' 7'")
        #expect(Self.written(PGCondition(column: "paid", op: .equals, values: ["TRUE"])) == "paid = TRUE")
        #expect(Self.written(PGCondition(column: "paid", op: .equals, values: ["yes"])) == "paid = 'yes'")
        // Money compares with a string literal: 5 is an integer, and money > integer doesn't exist.
        #expect(Self.written(PGCondition(column: "price", op: .greater, values: ["5"])) == "price > '5'")
        #expect(Self.written(PGCondition(column: "created_at", op: .greaterOrEqual, values: ["2024-03-01"])) == "created_at >= '2024-03-01'")
        #expect(Self.written(PGCondition(column: "note", op: .equals, values: ["it's"])) == "note = 'it''s'")
        #expect(Self.written(PGCondition(column: "Order Total", op: .greater, values: ["5"])) == #""Order Total" > 5"#)
        #expect(Self.written(PGCondition(column: "order", op: .equals, values: ["a"])) == #""order" = 'a'"#)
        #expect(Self.written(PGCondition(column: "created_at", op: .greater, values: ["now() - interval '7 days'"], valuesAreExpressions: true))
                    == "created_at > now() - interval '7 days'")
        #expect(Self.written(PGCondition(column: "paid", op: .equals, values: ["a AND b"], valuesAreExpressions: true)) == "paid = (a AND b)")
    }

    @Test("LIKE and regular expressions read a column that isn't text as text; contains, starts with and ends with escape the value")
    func textOperators() {
        #expect(Self.written(PGCondition(column: "status", op: .like, values: ["a%b_"])) == "status LIKE 'a%b_'")
        #expect(Self.written(PGCondition(column: "status", op: .notILike, values: ["A%"])) == "status NOT ILIKE 'A%'")
        #expect(Self.written(PGCondition(column: "status", op: .contains, values: [#"50%_\"#])) == #"status LIKE '%50\%\_\\%'"#)
        #expect(Self.written(PGCondition(column: "status", op: .startsWith, values: ["new"])) == "status LIKE 'new%'")
        #expect(Self.written(PGCondition(column: "status", op: .endsWith, values: ["ped"])) == "status LIKE '%ped'")
        #expect(Self.written(PGCondition(column: "token", op: .contains, values: ["ab"])) == "token::text LIKE '%ab%'")
        #expect(Self.written(PGCondition(column: "id", op: .matchesRegex, values: ["^7"])) == "id::text ~ '^7'")
        #expect(Self.written(PGCondition(column: "mood", op: .matchesRegexIgnoringCase, values: ["^s"])) == "mood::text ~* '^s'")
        #expect(Self.written(PGCondition(column: "token", op: .contains, values: ["ab"]), types: [:]) == "token LIKE '%ab%'")
        #expect(Self.written(PGCondition(column: "status", op: .contains, values: ["other"], valuesAreExpressions: true))
                    == "status LIKE '%' || other || '%'")
    }

    @Test("IN lists, BETWEEN, IS NULL, IS TRUE and IS FALSE")
    func lists() {
        #expect(Self.written(PGCondition(column: "id", op: .isIn, values: ["1", "2", "3"])) == "id IN (1, 2, 3)")
        #expect(Self.written(PGCondition(column: "status", op: .notIn, values: ["new", "paid"])) == "status NOT IN ('new', 'paid')")
        #expect(Self.written(PGCondition(column: "total", op: .between, values: ["10", "20"])) == "total BETWEEN 10 AND 20")
        #expect(Self.written(PGCondition(column: "day", op: .notBetween, values: ["2024-01-01", "2024-01-31"]))
                    == "day NOT BETWEEN '2024-01-01' AND '2024-01-31'")
        #expect(Self.written(PGCondition(column: "note", op: .isNull)) == "note IS NULL")
        #expect(Self.written(PGCondition(column: "note", op: .isNotNull)) == "note IS NOT NULL")
        #expect(Self.written(PGCondition(column: "paid", op: .isTrue)) == "paid IS TRUE")
        #expect(Self.written(PGCondition(column: "paid", op: .isFalse)) == "paid IS FALSE")
    }

    @Test("@> and ?: JSON as jsonb, json columns read as jsonb, array elements cast to the column's array type")
    func containment() {
        #expect(Self.written(PGCondition(column: "data", op: .containsValue, values: [#"{"a":1}"#])) == #"data @> '{"a":1}'::jsonb"#)
        #expect(Self.written(PGCondition(column: "raw", op: .containsValue, values: [#"{"a":1}"#])) == #"raw::jsonb @> '{"a":1}'::jsonb"#)
        #expect(Self.written(PGCondition(column: "tags", op: .containsValue, values: ["a"])) == "tags @> ARRAY['a']")
        #expect(Self.written(PGCondition(column: "codes", op: .containsValue, values: ["a"])) == "codes @> ARRAY['a']::character varying[]")
        #expect(Self.written(PGCondition(column: "ids", op: .containsValue, values: ["5"])) == "ids @> ARRAY['5']::bigint[]")
        #expect(Self.written(PGCondition(column: "tags", op: .containsValue, values: ["{a,b}"])) == "tags @> '{a,b}'")
        #expect(Self.written(PGCondition(column: "span", op: .containsValue, values: ["5"])) == "span @> '5'::integer")
        #expect(Self.written(PGCondition(column: "span", op: .containsValue, values: ["[3,7)"])) == "span @> '[3,7)'")
        // Without the column's type, the value says what it is.
        #expect(Self.written(PGCondition(column: "x", op: .containsValue, values: [#"[{"a":1}]"#]), types: [:]) == #"x @> '[{"a":1}]'::jsonb"#)
        #expect(Self.written(PGCondition(column: "x", op: .containsValue, values: ["a"]), types: [:]) == "x @> ARRAY['a']")
        #expect(Self.written(PGCondition(column: "data", op: .hasKey, values: ["sku"])) == "data ? 'sku'")
        #expect(Self.written(PGCondition(column: "raw", op: .hasKey, values: ["sku"])) == "raw::jsonb ? 'sku'")
    }

    @Test("Groups nest in parentheses: NOT (… OR …) for none; rows switched off, incomplete or empty write nothing")
    func groups() {
        let a = PGCondition(column: "status", values: ["new"])
        let b = PGCondition(column: "total", op: .greater, values: ["5"])
        let c = PGCondition(column: "paid", op: .isTrue)
        var builder = PGQueryBuilder(root: PGConditionGroup(match: .all, items: [
            .condition(a),
            .group(PGConditionGroup(match: .any, items: [.condition(b), .condition(c)])),
            .group(PGConditionGroup(match: .none, items: [.condition(c)])),
            .condition(PGCondition(column: "note", op: .equals, values: ["x"], isEnabled: false)),
            .condition(PGCondition(column: "", op: .equals, values: ["x"])),
            .condition(PGCondition(column: "id", op: .isIn, values: [])),
            .group(PGConditionGroup(match: .any)),
        ]))
        #expect(builder.whereClause(types: PGTestTypes.orders) == "status = 'new' AND (total > 5 OR paid IS TRUE) AND NOT (paid IS TRUE)")
        builder.root.match = .any
        #expect(builder.whereClause(types: PGTestTypes.orders) == "status = 'new' OR (total > 5 OR paid IS TRUE) OR NOT (paid IS TRUE)")
        builder.root.match = .none
        #expect(builder.whereClause(types: PGTestTypes.orders) == "NOT (status = 'new' OR (total > 5 OR paid IS TRUE) OR NOT (paid IS TRUE))")
        builder.isWhereEnabled = false
        #expect(builder.whereClause(types: PGTestTypes.orders) == "")
        // A NOT group holding one AND group needs no second pair of parentheses.
        let none = PGQueryBuilder(root: PGConditionGroup(items: [.group(PGConditionGroup(match: .none, items: [
            .group(PGConditionGroup(match: .all, items: [.condition(a), .condition(b)])),
        ]))]))
        #expect(none.whereClause(types: PGTestTypes.orders) == "NOT (status = 'new' AND total > 5)")
    }

    @Test("A custom row is its SQL as written, in parentheses when it holds AND or OR of its own")
    func customRows() {
        let builder = Self.builder(.all, PGCondition(column: "status", values: ["a"]), PGCondition(op: .custom, values: ["f(x) OR g(y)"]),
                                   PGCondition(op: .custom, values: ["  lower(name) = 'x'  "]), PGCondition(op: .custom, values: ["   "]))
        #expect(builder.whereClause(types: [:]) == "status = 'a' AND (f(x) OR g(y)) AND lower(name) = 'x'")
    }

    @Test("ORDER BY: names quoted, DESC and NULLS as asked, expressions as written, each column once")
    func orderBy() {
        var builder = PGQueryBuilder(sort: [PGSortColumn(column: "created_at", ascending: false), PGSortColumn(column: "Order Total", nullsFirst: true),
                                            PGSortColumn(column: "lower(note)", ascending: false, nullsFirst: false, isExpression: true),
                                            PGSortColumn(column: "created_at"), PGSortColumn(column: "")])
        #expect(builder.postgresOrderByClause() == #"created_at DESC, "Order Total" NULLS FIRST, lower(note) DESC NULLS LAST"#)
        builder.isSortEnabled = false
        #expect(builder.postgresOrderByClause() == "")
    }

    @Test("Two columns whose names differ only in how an accent is written are each written by their own type, and each sorted by and shown")
    func accentTwinColumns() {
        let composed = "pr" + EquivalentNames.composed + "x"
        let decomposed = "pr" + EquivalentNames.decomposed + "x"
        let quotedComposed = PostgresSQL.quoteIdentifier(composed)
        let quotedDecomposed = PostgresSQL.quoteIdentifier(decomposed)
        let types = PGColumnTypes([(composed, PGTestTypes.numeric), (decomposed, PGTestTypes.text)])
        #expect(types[composed] == PGTestTypes.numeric && types[decomposed] == PGTestTypes.text && types.columns.count == 2)

        // A number is bare for the numeric column and a string literal for the text one, whichever comes first.
        let builder = Self.builder(.all, PGCondition(column: composed, op: .greater, values: ["5"]), PGCondition(column: decomposed, op: .greater, values: ["5"]))
        let written = builder.whereClause(types: types)
        #expect(EquivalentNames.bytes([written]) == EquivalentNames.bytes(["\(quotedComposed) > 5 AND \(quotedDecomposed) > '5'"]))
        let reversed = Self.builder(.all, PGCondition(column: decomposed, op: .greater, values: ["5"]), PGCondition(column: composed, op: .greater, values: ["5"]))
        #expect(EquivalentNames.bytes([reversed.whereClause(types: types)]) == EquivalentNames.bytes(["\(quotedDecomposed) > '5' AND \(quotedComposed) > 5"]))
        // The shared builder's types (the builder panel's) keep them apart too.
        #expect(EquivalentNames.bytes([PostgresDialect().whereClause(builder.root, types: types.relational)]) == EquivalentNames.bytes([written]))
        #expect(EquivalentNames.bytes([builder.tableQuery(for: PGRelationRef(database: "shop", schema: "public", name: "t"), types: types).whereClause])
            == EquivalentNames.bytes([written]))

        // Sorted by each, and each shown.
        var both = PGQueryBuilder(sort: [PGSortColumn(column: composed), PGSortColumn(column: decomposed, ascending: false)])
        #expect(EquivalentNames.bytes([both.postgresOrderByClause()]) == EquivalentNames.bytes(["\(quotedComposed), \(quotedDecomposed) DESC"]))
        both.columns = [PGSelectColumn(column: composed), PGSelectColumn(column: decomposed), PGSelectColumn(column: composed)]
        #expect(EquivalentNames.bytes(both.postgresSelectColumns()) == EquivalentNames.bytes([quotedComposed, quotedDecomposed]))
    }

    // MARK: Reading

    /// The rows a WHERE clause reads as, without their IDs.
    private static func read(_ whereClause: String) -> [String] {
        PGQueryBuilder().postgresReading(whereClause: whereClause, orderBy: "").root.items.map(describe)
    }

    private static func describe(_ item: PGConditionItem) -> String {
        switch item {
        case .condition(let condition):
            if condition.op == .custom { return "custom(\(condition.values[0]))" }
            let values = condition.valuesAreExpressions ? "expr" + condition.values.description : condition.values.description
            return "\(condition.column) \(condition.op) \(values)"
        case .group(let group):
            return "\(group.match)(" + group.items.map(describe).joined(separator: "; ") + ")"
        }
    }

    @Test("Reading comparisons, either way round, with literals and expressions")
    func readingComparisons() {
        #expect(Self.read(#"status = 'shipped' AND total > 100 AND "Order Total" <= -5 AND Paid = TRUE"#) ==
                    [#"status equals ["shipped"]"#, #"total greater ["100"]"#, #"Order Total lessOrEqual ["-5"]"#, #"paid equals ["TRUE"]"#])
        #expect(Self.read("5 < total AND 'x' <> status AND a != 1") == [#"total greater ["5"]"#, #"status notEquals ["x"]"#, #"a notEquals ["1"]"#])
        #expect(Self.read("created_at > now() - interval '7 days'") == [#"created_at greater expr["now() - interval \'7 days\'"]"#])
        #expect(Self.read(#"note = E'a\nb\'c' AND x = $$dollar's$$ AND y = N'nat'"#) == [#"note equals ["a\nb\'c"]"#, #"x equals ["dollar\'s"]"#, #"y equals ["nat"]"#])
        #expect(Self.read("day = DATE '2024-03-01' AND d = '2024-03-01'::date AND n = NULL") ==
                    [#"day equals expr["DATE \'2024-03-01\'"]"#, #"d equals expr["\'2024-03-01\'::date"]"#, #"n equals expr["NULL"]"#])
        #expect(Self.read("WHERE status = 'a'") == [#"status equals ["a"]"#])
    }

    @Test("Reading LIKE: '%x%', 'x%' and '%x' are contains, starts with and ends with, minding escapes; anything else stays a pattern")
    func readingLike() {
        #expect(Self.read(#"a LIKE '%50\%%' AND b LIKE 'new%' AND c LIKE '%ped' AND d LIKE 'a%b' AND e LIKE '%' AND f LIKE '%a_%'"#) ==
                    [#"a contains ["50%"]"#, #"b startsWith ["new"]"#, #"c endsWith ["ped"]"#, #"d like ["a%b"]"#, #"e like ["%"]"#, #"f like ["%a_%"]"#])
        #expect(Self.read(#"a NOT LIKE '%x%' AND b ILIKE '%x%' AND c NOT ILIKE 'y' AND d ~~ 'z%' AND e !~~* 'w'"#) ==
                    [#"a notLike ["%x%"]"#, #"b iLike ["%x%"]"#, #"c notILike ["y"]"#, #"d startsWith ["z"]"#, #"e notILike ["w"]"#])
        #expect(Self.read("token::text LIKE '%ab%' AND id::text ~ '^7' AND name ~* 'x'") ==
                    [#"token contains ["ab"]"#, #"id matchesRegex ["^7"]"#, #"name matchesRegexIgnoringCase ["x"]"#])
        #expect(Self.read("a LIKE 'x!%' ESCAPE '!'") == [#"a like expr["\'x!%\' ESCAPE \'!\'"]"#])
    }

    @Test("Reading IN, BETWEEN, IS, @> and ?")
    func readingOthers() {
        #expect(Self.read("id IN (1, 2, 3) AND s NOT IN ('a', 'b') AND t IN (now(), 'x')") ==
                    [#"id isIn ["1", "2", "3"]"#, #"s notIn ["a", "b"]"#, #"t isIn expr["now()", "\'x\'"]"#])
        #expect(Self.read("total BETWEEN 10 AND 20 AND day NOT BETWEEN '2024-01-01' AND '2024-02-01' AND x = 1") ==
                    [#"total between ["10", "20"]"#, #"day notBetween ["2024-01-01", "2024-02-01"]"#, #"x equals ["1"]"#])
        #expect(Self.read("a IS NULL AND b IS NOT NULL AND c ISNULL AND d NOTNULL AND e IS TRUE AND f IS FALSE") ==
                    ["a isNull []", "b isNotNull []", "c isNull []", "d isNotNull []", "e isTrue []", "f isFalse []"])
        #expect(Self.read(#"data @> '{"a":1}'::jsonb AND raw::jsonb @> '{"b":2}' AND tags @> ARRAY['a'] AND codes @> ARRAY['a', 'b c']::character varying[] AND span @> 5 AND data ? 'sku'"#) ==
                    [#"data containsValue ["{\"a\":1}"]"#, #"raw containsValue ["{\"b\":2}"]"#, #"tags containsValue ["a"]"#,
                     #"codes containsValue ["{a,\"b c\"}"]"#, #"span containsValue ["5"]"#, #"data hasKey ["sku"]"#])
    }

    @Test("Reading AND, OR and NOT with parentheses: AND before OR, parentheses make groups, NOT makes a none group")
    func readingNesting() {
        #expect(Self.read("a = 1 OR b = 2 AND c = 3") == [#"a equals ["1"]"#, #"all(b equals ["2"]; c equals ["3"])"#])
        #expect(PGQueryBuilder().postgresReading(whereClause: "a = 1 OR b = 2", orderBy: "").root.match == .any)
        #expect(Self.read("a = 1 AND (b = 2 OR c = 3)") == [#"a equals ["1"]"#, #"any(b equals ["2"]; c equals ["3"])"#])
        #expect(Self.read("NOT (a = 1 OR b = 2) AND NOT c = 3 AND NOT (d = 4 AND e = 5)") ==
                    [#"none(a equals ["1"]; b equals ["2"])"#, #"none(c equals ["3"])"#, #"none(all(d equals ["4"]; e equals ["5"]))"#])
        #expect(Self.read("(a = 1)") == [#"all(a equals ["1"])"#])
        #expect(Self.read("x BETWEEN 1 AND 2 AND y = CASE WHEN a AND b THEN 1 END") == [#"x between ["1", "2"]"#, #"y equals expr["CASE WHEN a AND b THEN 1 END"]"#])
    }

    @Test("What the builder has no row for becomes a custom row holding its SQL as written")
    func readingCustom() {
        #expect(Self.read("lower(name) = 'x' AND EXISTS (SELECT 1 FROM t) AND o.id = 1 AND id IN (SELECT 1) AND (a + b) > 3 AND active") ==
                    ["custom(lower(name) = 'x')", "custom(EXISTS (SELECT 1 FROM t))", "custom(o.id = 1)", "custom(id IN (SELECT 1))",
                     "custom((a + b) > 3)", "custom(active)"])
        #expect(Self.read("created_at::date = '2024-01-01' AND x BETWEEN SYMMETRIC 1 AND 2 AND data->>'a' = 'b'") ==
                    ["custom(created_at::date = '2024-01-01')", "custom(x BETWEEN SYMMETRIC 1 AND 2)", "custom(data->>'a' = 'b')"])
    }

    @Test("Reading ORDER BY: names, DESC, NULLS, and expressions as written")
    func readingOrderBy() {
        let sort = PGQueryBuilder().postgresReading(whereClause: "", orderBy: #"created_at DESC, "Order Total" NULLS FIRST, lower(note) ASC NULLS LAST, 2, x USING >"#).sort
        #expect(sort.map(\.column) == ["created_at", "Order Total", "lower(note)", "2", "x USING >"])
        #expect(sort.map(\.ascending) == [false, true, true, true, true])
        #expect(sort.map(\.nullsFirst) == [nil, true, false, nil, nil])
        #expect(sort.map(\.isExpression) == [false, false, true, true, true])
        #expect(PGQueryBuilder().postgresReading(whereClause: "", orderBy: "ORDER BY Name").sort.map(\.column) == ["name"])
    }

    // MARK: Round trips

    /// Builders of every shape the builder makes.
    private static var builders: [PGQueryBuilder] {
        let conditions: [PGCondition] = [
            PGCondition(column: "status", op: .equals, values: ["shipped"]), PGCondition(column: "total", op: .greater, values: ["100"]),
            PGCondition(column: "total", op: .lessOrEqual, values: ["-2.5"]), PGCondition(column: "id", op: .notEquals, values: [" 7"]),
            PGCondition(column: "paid", op: .equals, values: ["TRUE"]), PGCondition(column: "note", op: .equals, values: ["it's \"quoted\"\nnew line"]),
            PGCondition(column: "Order Total", op: .less, values: ["5"]), PGCondition(column: "order", op: .greaterOrEqual, values: ["b"]),
            PGCondition(column: "status", op: .like, values: ["abc%"]), PGCondition(column: "status", op: .like, values: ["%"]),
            PGCondition(column: "status", op: .notLike, values: ["%x%"]), PGCondition(column: "status", op: .iLike, values: ["A%"]),
            PGCondition(column: "status", op: .notILike, values: ["b"]), PGCondition(column: "status", op: .contains, values: [#"50%_\"#]),
            PGCondition(column: "status", op: .contains, values: [""]), PGCondition(column: "status", op: .startsWith, values: [""]),
            PGCondition(column: "token", op: .startsWith, values: ["ab"]), PGCondition(column: "id", op: .endsWith, values: ["9"]),
            PGCondition(column: "status", op: .matchesRegex, values: ["^a.*b$"]), PGCondition(column: "id", op: .matchesRegexIgnoringCase, values: ["7"]),
            PGCondition(column: "id", op: .isIn, values: ["1", "2", "3"]), PGCondition(column: "status", op: .notIn, values: ["a", "b, c"]),
            PGCondition(column: "total", op: .between, values: ["10", "20"]), PGCondition(column: "day", op: .notBetween, values: ["2024-01-01", "2024-12-31"]),
            PGCondition(column: "note", op: .isNull), PGCondition(column: "note", op: .isNotNull), PGCondition(column: "paid", op: .isTrue),
            PGCondition(column: "paid", op: .isFalse), PGCondition(column: "data", op: .containsValue, values: [#"{"a": [1, 2]}"#]),
            PGCondition(column: "raw", op: .containsValue, values: [#"{"a":1}"#]), PGCondition(column: "tags", op: .containsValue, values: ["a"]),
            PGCondition(column: "codes", op: .containsValue, values: ["x y"]), PGCondition(column: "ids", op: .containsValue, values: ["{1,2}"]),
            PGCondition(column: "span", op: .containsValue, values: ["5"]), PGCondition(column: "data", op: .hasKey, values: ["sku"]),
            PGCondition(column: "raw", op: .hasKey, values: ["k"]),
            PGCondition(column: "created_at", op: .greater, values: ["now() - interval '7 days'"], valuesAreExpressions: true),
            PGCondition(column: "total", op: .between, values: ["5", "price * 2"], valuesAreExpressions: true),
            PGCondition(column: "total", op: .between, values: ["5", "10"], valuesAreExpressions: true),
            PGCondition(column: "id", op: .isIn, values: ["1", "other_id"], valuesAreExpressions: true),
            PGCondition(column: "status", op: .contains, values: ["note"], valuesAreExpressions: true),
            PGCondition(column: "paid", op: .equals, values: ["a OR b"], valuesAreExpressions: true),
            PGCondition(column: "tags", op: .containsValue, values: ["ARRAY[note]"], valuesAreExpressions: true),
            PGCondition(op: .custom, values: ["lower(status) = 'x'"]), PGCondition(op: .custom, values: ["f(x) OR g(y)"]),
            PGCondition(op: .custom, values: ["status = 'typed as SQL'"]), PGCondition(op: .custom, values: ["NOT active"]),
            PGCondition(op: .custom, values: ["(a = 1)"]), PGCondition(op: .custom, values: ["x = 1 AND y = 2"]),
        ]
        var builders: [PGQueryBuilder] = []
        for match in PGConditionGroup.Match.allCases {
            builders.append(PGQueryBuilder(root: PGConditionGroup(match: match, items: conditions.map(PGConditionItem.condition))))
            for condition in conditions {
                builders.append(PGQueryBuilder(root: PGConditionGroup(match: match, items: [.condition(condition)])))
            }
        }
        let a = conditions[0], b = conditions[1], c = conditions[4], d = conditions[24]
        let nested: [PGConditionItem] = [
            .condition(a),
            .group(PGConditionGroup(match: .any, items: [.condition(b), .group(PGConditionGroup(match: .all, items: [.condition(c), .condition(d)]))])),
            .group(PGConditionGroup(match: .none, items: [.condition(c)])),
            .group(PGConditionGroup(match: .none, items: [.group(PGConditionGroup(match: .all, items: [.condition(a), .condition(b)]))])),
            .group(PGConditionGroup(match: .none, items: [.group(PGConditionGroup(match: .any, items: [.condition(a), .condition(b)]))])),
            .group(PGConditionGroup(match: .none, items: [.group(PGConditionGroup(match: .none, items: [.condition(d)]))])),
            .group(PGConditionGroup(match: .all, items: [.condition(d)])),
            .group(PGConditionGroup(match: .any, items: [.condition(d)])),
            .group(PGConditionGroup(match: .all, items: [.group(PGConditionGroup(match: .any, items: [.condition(a), .condition(c)]))])),
            .condition(PGCondition(column: "note", op: .equals, values: ["off"], isEnabled: false)),
            .group(PGConditionGroup(match: .any, items: [.condition(a)], isEnabled: false)),
            .group(PGConditionGroup(match: .all, items: [.condition(b), .condition(PGCondition(column: "", op: .equals))])),
            .group(PGConditionGroup(match: .any)),
            .condition(PGCondition(column: "id", op: .isIn)),
        ]
        for match in PGConditionGroup.Match.allCases {
            builders.append(PGQueryBuilder(root: PGConditionGroup(match: match, items: nested),
                                           sort: [PGSortColumn(column: "created_at", ascending: false), PGSortColumn(column: "Order Total", nullsFirst: true),
                                                  PGSortColumn(column: "lower(note)", ascending: false, nullsFirst: false, isExpression: true),
                                                  PGSortColumn(column: "status", isExpression: true), PGSortColumn(column: "order", ascending: true, nullsFirst: false)],
                                           columns: [PGSelectColumn(column: "id")]))
            builders.append(PGQueryBuilder(root: PGConditionGroup(match: match, items: nested.reversed())))
        }
        return builders
    }

    @Test("Writing then reading gives the same builder, IDs, switched-off rows and all, with the columns' types and without")
    func roundTrips() {
        for builder in Self.builders {
            for types in [PGTestTypes.orders, [:]] {
                let whereClause = builder.whereClause(types: types)
                let read = builder.postgresReading(whereClause: whereClause, orderBy: builder.postgresOrderByClause())
                #expect(read == builder, "\(whereClause) ORDER BY \(builder.postgresOrderByClause())")
            }
        }
    }

    @Test("Reading keeps the rows that didn't change, gives a changed row the ID of the one it replaced, and keeps switched-off rows in place")
    func keepingRows() {
        let a = PGCondition(column: "status", values: ["new"])
        let off = PGCondition(column: "note", op: .isNull, isEnabled: false)
        let b = PGCondition(column: "total", op: .greater, values: ["5"])
        let c = PGCondition(column: "paid", op: .isTrue)
        let builder = PGQueryBuilder(root: PGConditionGroup(items: [.condition(a), .condition(off), .condition(b), .condition(c)]))
        let read = builder.postgresReading(whereClause: "status = 'new' AND total > 50 AND paid IS TRUE AND id = 1", orderBy: "")
        let items = read.root.items
        #expect(items.count == 5)
        #expect(items[0] == .condition(a))
        #expect(items[1] == .condition(off))
        #expect(items[2].id == b.id && items[2].condition?.values == ["50"])
        #expect(items[3] == .condition(c))
        #expect(items[4].condition?.column == "id")
        #expect(read.root.id == builder.root.id)
        // A section that's switched off isn't in the text, so it stays as it was.
        var off2 = builder
        off2.isWhereEnabled = false
        #expect(off2.postgresReading(whereClause: "", orderBy: "").root == builder.root)
    }

    // MARK: Changing rows

    @Test("Adding, grouping, moving and removing rows by ID")
    func editing() {
        var builder = PGQueryBuilder()
        let a = PGCondition(column: "a", values: ["1"])
        let b = PGCondition(column: "b", values: ["2"])
        let c = PGCondition(column: "c", values: ["3"])
        builder.add(a)
        builder.add(b, at: 0)
        builder.addGroup(.any, conditions: [c])
        #expect(builder.root.items.map(\.id).prefix(2) == [b.id, a.id])
        guard case .group(let group)? = builder.root.items.last else {
            Issue.record("No group")
            return
        }
        #expect(builder.group(group.id)?.match == .any)
        #expect(builder.condition(c.id) == c)
        builder.move(a.id, to: group.id, at: 0)
        #expect(builder.group(group.id)?.items.map(\.id) == [a.id, c.id])
        // A group can't move into itself.
        builder.move(group.id, to: group.id, at: 0)
        #expect(builder.root.items.count == 2)
        builder.updateCondition(c.id) { $0.values = ["4"] }
        #expect(builder.condition(c.id)?.values == ["4"])
        builder.updateGroup(group.id) { $0.match = .none }
        #expect(builder.whereClause(types: [:]) == "b = '2' AND NOT (a = '1' OR c = '4')")
        builder.remove(group.id)
        #expect(builder.root.items.map(\.id) == [b.id])
        #expect(builder.location(of: b.id)?.index == 0)
        builder.clear()
        #expect(builder.isEmpty && builder.isWhereEnabled && builder.isSortEnabled)
    }

    @Test("A dropped column takes over a condition, and a dragged cell's value fills it when it has none")
    func droppingColumns() {
        var builder = PGQueryBuilder()
        let empty = PGCondition(column: "", op: .between)
        let filled = PGCondition(column: "x", op: .equals, values: ["kept"])
        let key = PGCondition(column: "", op: .hasKey)
        let custom = PGCondition(op: .custom, values: ["f(x)"])
        for condition in [empty, filled, key, custom] { builder.add(condition) }
        builder.dropColumn("total", value: "5", type: PGTestTypes.numeric, onto: empty.id)
        builder.dropColumn("status", value: "new", type: PGTestTypes.text, onto: filled.id)
        builder.dropColumn("id", value: "7", type: PGTestTypes.integer, onto: key.id)
        builder.dropColumn("note", value: nil, type: nil, onto: custom.id)
        #expect(builder.condition(empty.id) == PGCondition(id: empty.id, column: "total", op: .between, values: ["5", "5"]))
        #expect(builder.condition(filled.id)?.values == ["kept"])
        #expect(builder.condition(filled.id)?.column == "status")
        #expect(builder.condition(key.id)?.op == .equals)
        #expect(builder.condition(key.id)?.values == ["7"])
        #expect(builder.condition(custom.id)?.column == "note")
        #expect(builder.condition(custom.id)?.op == .equals)
        #expect(builder.condition(custom.id)?.values == [])
    }

    @Test("Sorting by a column replaces an earlier sort on it; the columns to show come out quoted")
    func sortingAndColumns() {
        var builder = PGQueryBuilder(columns: [PGSelectColumn(column: "id"), PGSelectColumn(column: "Order Total"), PGSelectColumn(column: "id")])
        builder.sortBy("a", ascending: true)
        builder.sortBy("b", ascending: false)
        let id = builder.sort[0].id
        builder.sortBy("a", ascending: false)
        #expect(builder.sort.map(\.column) == ["a", "b"])
        #expect(builder.sort[0].id == id && !builder.sort[0].ascending)
        builder.sortBy("a", ascending: true, at: 2)
        #expect(builder.sort.map(\.column) == ["b", "a"])
        builder.sortBy("c", ascending: true, at: 0)
        #expect(builder.postgresOrderByClause() == "c, b DESC, a")
        #expect(builder.postgresSelectColumns() == ["id", #""Order Total""#])
        let query = builder.tableQuery(for: PGRelationRef(database: "shop", schema: "public", name: "orders"))
        #expect(query.orderBy == "c, b DESC, a" && query.columns == builder.postgresSelectColumns())
    }

    @Test("Sort rows and columns to show change by ID, so a row added empty takes the column chosen for it: catches rows stuck on their first column")
    func sortAndColumnRowsByID() {
        var builder = PGQueryBuilder(sort: [PGSortColumn(column: ""), PGSortColumn(column: "")], columns: [PGSelectColumn(column: "")])
        #expect(builder.postgresOrderByClause() == "" && builder.postgresSelectColumns().isEmpty)
        let (first, second) = (builder.sort[0].id, builder.sort[1].id)
        builder.updateSort(second) { $0.column = "Order Total" }
        builder.updateSort(first) { $0.column = "status" }
        builder.updateSort(second) { $0.ascending = false }
        builder.updateSort(second) { $0.nullsFirst = false }
        builder.updateColumn(builder.columns[0].id) { $0.column = "status" }
        #expect(builder.postgresOrderByClause() == #"status, "Order Total" DESC NULLS LAST"#)
        #expect(builder.postgresSelectColumns() == ["status"])
        // Two rows on one column: each changes on its own, and the first is the one written.
        builder.updateSort(second) { $0.column = "status" }
        #expect(builder.sort.map(\.ascending) == [true, false])
        #expect(builder.postgresOrderByClause() == "status")
        builder.updateColumn(UUID()) { $0.column = "missing" }
        #expect(builder.columns.map(\.column) == ["status"])
        let query = builder.tableQuery(for: PGRelationRef(database: "shop", schema: "public", name: "orders"))
        #expect(query.orderBy == "status" && query.columns == ["status"])
    }

    @Test("A condition is complete with a column and the values its operator takes")
    func completeness() {
        #expect(!PGCondition(column: "", op: .equals, values: ["1"]).isComplete)
        #expect(!PGCondition(column: "a", op: .equals).isComplete)
        #expect(PGCondition(column: "a", op: .equals, values: [""]).isComplete)
        #expect(!PGCondition(column: "a", op: .equals, values: [" "], valuesAreExpressions: true).isComplete)
        #expect(PGCondition(column: "a", op: .isNull).isComplete)
        #expect(!PGCondition(column: "a", op: .between, values: ["1"]).isComplete)
        #expect(!PGCondition(column: "a", op: .isIn).isComplete)
        #expect(PGCondition(column: "a", op: .isIn, values: ["1"]).isComplete)
        #expect(PGCondition(op: .custom, values: ["a > 1"]).isComplete)
        #expect(!PGCondition(op: .custom, values: [""]).isComplete)
    }

    @Test("A sort saved before expressions existed reads as a column")
    func decodingSorts() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","column":"name","ascending":false}"#
        let sort = try JSONDecoder().decode(PGSortColumn.self, from: Data(json.utf8))
        #expect(sort.column == "name" && !sort.ascending && sort.nullsFirst == nil && !sort.isExpression)
        let builder = PGQueryBuilder(sort: [PGSortColumn(column: "x", isExpression: true)])
        #expect(try JSONDecoder().decode(PGQueryBuilder.self, from: JSONEncoder().encode(builder)) == builder)
    }
}
