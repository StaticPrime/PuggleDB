import Foundation
import Testing
@testable import PuggleDBKit

/// The visual query builder’s rows written as MySQL, and hand-written MySQL read back into rows.
@Suite("MySQL query builder", .timeLimit(.minutes(1)))
struct MySQLQueryBuilderTests {
    private let dialect = MySQLDialect(server: MySQLQueryServers.mysql80)
    private let types: [String: RelationalColumnType] = [
        "id": MySQLQueryTypes.int, "name": MySQLQueryTypes.varchar, "total": MySQLQueryTypes.decimal, "weight": MySQLQueryTypes.float,
        "active": MySQLQueryTypes.tinyint1, "created": MySQLQueryTypes.datetime, "data": MySQLQueryTypes.varbinary, "flags": MySQLQueryTypes.bit,
        "doc": MySQLQueryTypes.json, "status": MySQLQueryTypes.enumeration, "big": MySQLQueryTypes.bigintUnsigned,
    ]

    private func written(_ conditions: RelationalCondition..., match: RelationalConditionGroup.Match = .all, dialect: MySQLDialect? = nil) -> String {
        (dialect ?? self.dialect).whereClause(RelationalConditionGroup(match: match, items: conditions.map(RelationalConditionItem.condition)), types: types)
    }

    private func read(_ text: String, dialect: MySQLDialect? = nil) -> [RelationalCondition] {
        (dialect ?? self.dialect).readConditions(text).items.compactMap(\.condition)
    }

    /// The one row a WHERE clause reads as (an empty custom row when it reads as none).
    private func one(_ text: String, dialect: MySQLDialect? = nil) -> RelationalCondition {
        read(text, dialect: dialect).first ?? RelationalCondition(op: .custom, values: [])
    }

    // MARK: Writing

    @Test("Values are literals of their column’s kind: numbers bare, booleans 1 or 0, bytes 0x…, bits b'…', JSON cast as JSON: catches JSON compared with a string")
    func literals() {
        #expect(written(RelationalCondition(column: "id", values: ["5"])) == "id = 5")
        #expect(written(RelationalCondition(column: "big", op: .greater, values: ["18446744073709551615"])) == "big > 18446744073709551615")
        #expect(written(RelationalCondition(column: "name", values: ["it's"])) == "name = 'it''s'")
        #expect(written(RelationalCondition(column: "active", values: ["true"])) == "active = 1")
        #expect(written(RelationalCondition(column: "data", values: ["0x0a0b"])) == "data = 0x0A0B")
        #expect(written(RelationalCondition(column: "flags", values: ["00000101"])) == "flags = b'00000101'")
        #expect(written(RelationalCondition(column: "doc", values: ["{\"a\": 1}"])) == "doc = CAST('{\"a\": 1}' AS JSON)")
        #expect(written(RelationalCondition(column: "total", op: .greater, values: ["abc"])) == "total > 'abc'")
        #expect(written(RelationalCondition(column: "unknown", values: ["5"])) == "unknown = '5'")
        #expect(written(RelationalCondition(column: "created", op: .less, values: ["NOW() - INTERVAL 7 DAY"], valuesAreExpressions: true))
            == "created < NOW() - INTERVAL 7 DAY")
    }

    @Test("Backslashes are doubled unless the session has NO_BACKSLASH_ESCAPES: catches C:\\temp read as C:<tab>emp")
    func backslashes() {
        #expect(written(RelationalCondition(column: "name", values: ["C:\\temp"])) == "name = 'C:\\\\temp'")
        let literal = MySQLDialect(server: MySQLQueryServers.noBackslashes)
        #expect(written(RelationalCondition(column: "name", values: ["C:\\temp"]), dialect: literal) == "name = 'C:\\temp'")
        #expect(read("name = 'C:\\\\temp'").first?.values == ["C:\\temp"])
        #expect(read("name = 'C:\\temp'", dialect: literal).first?.values == ["C:\\temp"])
    }

    @Test("Names go in backticks only when MySQL needs them: catches a reserved word, a space or a backtick read as SQL")
    func names() {
        #expect(written(RelationalCondition(column: "order", values: ["1"])) == "`order` = '1'")
        #expect(written(RelationalCondition(column: "Order Lines", values: ["1"])) == "`Order Lines` = '1'")
        #expect(written(RelationalCondition(column: "a`b", values: ["1"])) == "`a``b` = '1'")
        #expect(written(RelationalCondition(column: "2nd", values: ["1"])) == "`2nd` = '1'")
        #expect(written(RelationalCondition(column: "price$", values: ["1"])) == "price$ = '1'")
        #expect(read("`a``b` = 1").first?.column == "a`b")
    }

    @Test("Contains and its kin escape %, _ and ! with ESCAPE '!', and read bits and bytes as PuggleDB shows them: catches 50% matching 5000")
    func textOperators() {
        #expect(written(RelationalCondition(column: "name", op: .contains, values: ["50%_!x"])) == "name LIKE '%50!%!_!!x%' ESCAPE '!'")
        #expect(written(RelationalCondition(column: "name", op: .startsWith, values: ["A"])) == "name LIKE 'A%'")
        #expect(written(RelationalCondition(column: "name", op: .endsWith, values: ["z"])) == "name LIKE '%z'")
        #expect(written(RelationalCondition(column: "name", op: .contains, values: ["a\\b"])) == "name LIKE '%a\\\\b%' ESCAPE '!'")
        #expect(written(RelationalCondition(column: "created", op: .startsWith, values: ["2024-05"])) == "created LIKE '2024-05%'")
        #expect(written(RelationalCondition(column: "flags", op: .startsWith, values: ["0000"])) == "LPAD(BIN(flags), 8, '0') LIKE '0000%'")
        #expect(written(RelationalCondition(column: "data", op: .startsWith, values: ["0x0A"])) == "CONCAT('0x', HEX(data)) LIKE '0x0A%'")
        #expect(written(RelationalCondition(column: "name", op: .startsWith, values: ["@prefix"], valuesAreExpressions: true)) == "name LIKE CONCAT(@prefix, '%')")
        #expect(written(RelationalCondition(column: "name", op: .iLike, values: ["a%"])) == "LOWER(name) LIKE LOWER('a%')")
    }

    @Test("MySQL’s own forms: REGEXP, REGEXP_LIKE ignoring case, IS TRUE, JSON_CONTAINS and JSON_CONTAINS_PATH: catches PostgreSQL operators sent to MySQL")
    func mysqlForms() {
        #expect(written(RelationalCondition(column: "name", op: .matchesRegex, values: ["^A.*z$"])) == "name REGEXP '^A.*z$'")
        #expect(written(RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^a"])) == "REGEXP_LIKE(name, '^a', 'i')")
        #expect(written(RelationalCondition(column: "active", op: .isTrue)) == "active IS TRUE")
        #expect(written(RelationalCondition(column: "active", op: .isFalse)) == "active IS FALSE")
        #expect(written(RelationalCondition(column: "doc", op: .containsValue, values: ["[\"red\"]"])) == "JSON_CONTAINS(doc, '[\"red\"]')")
        #expect(written(RelationalCondition(column: "doc", op: .containsValue, values: ["red"])) == "JSON_CONTAINS(doc, '\"red\"')")
        #expect(written(RelationalCondition(column: "doc", op: .hasKey, values: ["name"])) == "JSON_CONTAINS_PATH(doc, 'one', '$.name')")
        #expect(written(RelationalCondition(column: "doc", op: .hasKey, values: ["first name"])) == "JSON_CONTAINS_PATH(doc, 'one', '$.\"first name\"')")
        #expect(written(RelationalCondition(column: "id", op: .isIn, values: ["1", "2"]), RelationalCondition(column: "total", op: .notBetween, values: ["1", "9"]))
            == "id IN (1, 2) AND total NOT BETWEEN 1 AND 9")
        #expect(dialect.conditionOperators.contains(.containsValue) && !dialect.conditionOperators.contains(.iLike))
    }

    @Test("Groups go in parentheses, a none group as NOT (… OR …), and custom SQL with its own OR in parentheses: catches a NOT that binds to one row only")
    func groups() {
        let any = RelationalConditionGroup(match: .any, items: [.condition(RelationalCondition(column: "id", values: ["1"])),
                                                                .condition(RelationalCondition(column: "id", values: ["2"]))])
        let none = RelationalConditionGroup(match: .none, items: any.items)
        let custom = RelationalCondition(op: .custom, values: ["a = 1 OR b = 2"])
        let root = RelationalConditionGroup(items: [.group(any), .group(none), .condition(custom)])
        #expect(dialect.whereClause(root, types: types) == "(id = 1 OR id = 2) AND NOT (id = 1 OR id = 2) AND (a = 1 OR b = 2)")
        let disabled = RelationalCondition(column: "id", values: ["3"], isEnabled: false)
        #expect(written(disabled) == "")
        #expect(written(RelationalCondition(column: "id", op: .between, values: ["1"])) == "")
    }

    @Test("Sorts write DESC, and NULLs where MySQL doesn’t put them with an IS NULL key first: catches NULLS LAST sent to MySQL")
    func sorting() {
        let sort = [RelationalSortColumn(column: "total", ascending: false), RelationalSortColumn(column: "name", nullsFirst: false),
                    RelationalSortColumn(column: "created", ascending: false, nullsFirst: true), RelationalSortColumn(column: "id", nullsFirst: true),
                    RelationalSortColumn(column: "LOWER(name)", isExpression: true), RelationalSortColumn(column: "total")]
        #expect(dialect.orderByClause(sort) == "total DESC, name IS NULL, name, created IS NULL DESC, created DESC, id, LOWER(name)")
        #expect(dialect.selectList([RelationalSelectColumn(column: "name"), RelationalSelectColumn(column: "order"), RelationalSelectColumn(column: "name")])
            == ["name", "`order`"])
    }

    // MARK: Reading

    @Test("Comparisons, LIKE, REGEXP, IN, BETWEEN, IS NULL and IS TRUE read back as rows, a value on the left too: catches the filter bar losing its rows")
    func readsRows() {
        let rows = read("id = 5 AND name <> 'x' AND 10 < total AND name LIKE 'a_c' AND name NOT LIKE '%z' AND name REGEXP '^A' AND id IN (1, 2) "
            + "AND total NOT BETWEEN 1 AND 9 AND created IS NULL AND active IS TRUE AND name RLIKE 'b'")
        #expect(rows.map(\.op) == [.equals, .notEquals, .greater, .like, .notLike, .matchesRegex, .isIn, .notBetween, .isNull, .isTrue, .matchesRegex])
        #expect(rows.count == 11)
        guard rows.count == 11 else { return }
        #expect(rows[2].column == "total" && rows[2].values == ["10"])
        // NOT LIKE '%z' stays a NOT LIKE row: there’s no “doesn’t end with”.
        #expect(rows[4].values == ["%z"])
        #expect(rows[6].values == ["1", "2"] && rows[7].values == ["1", "9"])
    }

    @Test("LIKE patterns read as contains, starts with and ends with, with ESCAPE’s character or a backslash before % and _: catches 50!% read as a wildcard")
    func likeShapes() {
        let escaped = one("name LIKE '%50!%!_x%' ESCAPE '!'")
        #expect(escaped.op == .contains && escaped.values == ["50%_x"])
        let backslashed = one("name LIKE '%50\\%%'")
        #expect(backslashed.op == .contains && backslashed.values == ["50%"])
        #expect(one("name LIKE 'A%'").op == .startsWith)
        #expect(one("name LIKE '%a%b%'").op == .like)
        let concatenated = one("name LIKE CONCAT('%', @x, '%')")
        #expect(concatenated.op == .contains && concatenated.values == ["@x"] && concatenated.valuesAreExpressions)
        // Without backslash escapes, a backslash is itself.
        let literal = MySQLDialect(server: MySQLQueryServers.noBackslashes)
        #expect(read("name LIKE '%a\\_b%'", dialect: literal).first?.op == .like)
    }

    @Test("MySQL’s functions read back: REGEXP_LIKE with i, JSON_CONTAINS, JSON_CONTAINS_PATH, and the writer’s LPAD(BIN()) and CONCAT('0x', HEX()): catches custom rows for the builder’s own SQL")
    func readsFunctions() {
        #expect(read("REGEXP_LIKE(name, '^a', 'i')").first?.op == .matchesRegexIgnoringCase)
        #expect(read("REGEXP_LIKE(name, '^a')").first?.op == .matchesRegex)
        #expect(read("REGEXP_LIKE(name, '^a', 'c')").first?.op == .custom)
        let contains = one("JSON_CONTAINS(doc, '\"red\"')")
        #expect(contains.op == .containsValue && contains.values == ["\"red\""])
        let key = one("JSON_CONTAINS_PATH(doc, 'one', '$.\"first name\"')")
        #expect(key.op == .hasKey && key.values == ["first name"])
        #expect(one("JSON_CONTAINS_PATH(doc, 'all', '$.a')").op == .custom)
        let bits = one("LPAD(BIN(flags), 8, '0') LIKE '0000%'")
        #expect(bits.column == "flags" && bits.op == .startsWith)
        let bytes = one("CONCAT('0x', HEX(data)) LIKE '0x0A%'")
        #expect(bytes.column == "data" && bytes.op == .startsWith && bytes.values == ["0x0A"])
    }

    @Test("Literals read as their values: N and character set prefixes, hex strings, 0x…, X'…', b'…', CAST('…' AS JSON), negative numbers: catches a value read as an expression")
    func readsLiterals() {
        #expect(read("name = N'x'").first?.values == ["x"])
        #expect(read("name = _utf8mb4'x'").first?.values == ["x"])
        let hex = one("name = _utf8mb4 X'433A5C74656D70'")
        #expect(hex.values == ["C:\\temp"] && !hex.valuesAreExpressions)
        #expect(read("data = X'0a0b'").first?.values == ["0x0A0B"])
        #expect(read("data = 0x0a0b").first?.values == ["0x0A0B"])
        #expect(read("flags = b'0101'").first?.values == ["0101"])
        let json = one("doc = CAST('{\"a\": 1}' AS JSON)")
        #expect(json.values == ["{\"a\": 1}"] && !json.valuesAreExpressions)
        #expect(read("total > -3.5").first?.values == ["-3.5"])
        #expect(read("name = \"it''s\"").first?.values == ["it''s"])
        #expect(read("name = 'it''s'").first?.values == ["it's"])
        let expression = one("created < NOW()")
        #expect(expression.values == ["NOW()"] && expression.valuesAreExpressions)
    }

    @Test("ANSI_QUOTES makes double quotes a name: catches \"name\" read as the string name")
    func ansiQuotes() {
        let ansi = MySQLDialect(server: MySQLQueryServers.ansiQuotes)
        let quoted = one("\"name\" = 'x'", dialect: ansi)
        #expect(quoted.column == "name" && quoted.values == ["x"])
        #expect(read("\"name\" = 'x'").first?.op == .custom)
    }

    @Test("AND, OR, &&, || and NOT nest as MySQL nests them, and XOR stays custom: catches OR read before AND")
    func nesting() {
        let root = dialect.readConditions("id = 1 OR id = 2 && name = 'x' OR NOT (total > 5 OR total < 1)")
        #expect(root.match == .any && root.items.count == 3)
        #expect(root.items[1].group?.match == .all && root.items[1].group?.items.count == 2)
        #expect(root.items[2].group?.match == RelationalConditionGroup.Match.none && root.items[2].group?.items.count == 2)
        #expect(dialect.readConditions("id = 1 XOR id = 2").items.first?.condition?.op == .custom)
        #expect(dialect.readConditions("! (id = 1)").items.first?.group?.match == RelationalConditionGroup.Match.none)
        #expect(dialect.readConditions("total BETWEEN 1 AND 5 AND id = 2").items.count == 2)
    }

    @Test("What can’t be read stays a custom row, as written: catches subqueries and qualified names turned into wrong rows")
    func customRows() {
        #expect(read("id IN (SELECT id FROM other)").first?.op == .custom)
        #expect(read("o.id = 5").first?.op == .custom)
        #expect(read("id <=> NULL").first?.op == .custom)
        #expect(read("id IS NOT TRUE").first?.op == .custom)
    }

    @Test("ORDER BY reads back with directions, expressions, and IS NULL keys as NULLs first or last: catches a NULLs key read as a column")
    func readsSort() {
        let sort = dialect.readSort("ORDER BY total DESC, name IS NULL, name, created IS NULL DESC, created DESC, ISNULL(id), id, LOWER(name) ASC, 2")
        #expect(sort.map(\.column) == ["total", "name", "created", "id", "LOWER(name)", "2"])
        #expect(sort.map(\.ascending) == [false, true, false, true, true, true])
        #expect(sort.map(\.nullsFirst) == [nil, false, true, false, nil, nil])
        #expect(sort.map(\.isExpression) == [false, false, false, false, true, true])
    }

    @Test("Writing then reading gives the same rows, for every operator MySQL offers: catches a round trip that changes a row")
    func roundTrips() {
        let conditions = [
            RelationalCondition(column: "id", op: .greaterOrEqual, values: ["5"]), RelationalCondition(column: "name", op: .contains, values: ["50%_!x\\y"]),
            RelationalCondition(column: "name", op: .startsWith, values: ["it's"]), RelationalCondition(column: "name", op: .endsWith, values: ["z"]),
            RelationalCondition(column: "name", op: .like, values: ["a_c"]), RelationalCondition(column: "name", op: .notLike, values: ["%q"]),
            RelationalCondition(column: "name", op: .matchesRegex, values: ["^A"]), RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["b$"]),
            RelationalCondition(column: "id", op: .isIn, values: ["1", "2"]), RelationalCondition(column: "id", op: .notIn, values: ["3"]),
            RelationalCondition(column: "total", op: .between, values: ["1", "9"]), RelationalCondition(column: "total", op: .notBetween, values: ["10", "20"]),
            RelationalCondition(column: "created", op: .isNull), RelationalCondition(column: "created", op: .isNotNull),
            RelationalCondition(column: "active", op: .isTrue), RelationalCondition(column: "active", op: .isFalse),
            RelationalCondition(column: "doc", op: .containsValue, values: ["[1]"]), RelationalCondition(column: "doc", op: .hasKey, values: ["a b"]),
            RelationalCondition(column: "data", values: ["0x0A0B"]), RelationalCondition(column: "flags", values: ["0101"]),
        ]
        for condition in conditions {
            let text = written(condition)
            let back = read(text)
            #expect(back.count == 1, "\(text)")
            #expect(back.first?.op == condition.op && back.first?.column == condition.column, "\(text)")
            #expect(back.first?.values == condition.values, "\(text)")
        }
    }

    @Test("Reading into a builder keeps the rows that still say the same, their IDs, and rows that write nothing: catches the builder losing its rows to the filter bar")
    func readingKeepsRows() {
        let kept = RelationalCondition(column: "id", values: ["5"])
        let changed = RelationalCondition(column: "name", op: .contains, values: ["a"])
        let off = RelationalCondition(column: "total", values: ["1"], isEnabled: false)
        let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: [.condition(kept), .condition(off), .condition(changed)]),
                                             sort: [RelationalSortColumn(column: "id")])
        let read = dialect.reading(builder, whereClause: "id = 5 AND name LIKE '%b%'", orderBy: "id DESC")
        #expect(read.root.id == builder.root.id)
        #expect(read.root.items.map(\.id) == [kept.id, off.id, changed.id])
        #expect(read.root.items[2].condition?.values == ["b"])
        #expect(read.sort.first?.id == builder.sort.first?.id && read.sort.first?.ascending == false)
        // Writing and reading back changes nothing.
        let again = dialect.reading(read, whereClause: read.whereClause(using: dialect, types: types), orderBy: read.orderByClause(using: dialect))
        #expect(again == read)
    }
}
