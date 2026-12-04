import Foundation
import Testing
@testable import PuggleDBKit

/// The visual query builder’s rows written as MySQL, and hand-written MySQL read back into rows.
@Suite("MySQL query builder", .timeLimit(.minutes(1)))
struct MySQLQueryBuilderTests {
    private let dialect = MySQLDialect(server: MySQLQueryServers.mysql80)
    private let types: RelationalColumnTypes = [
        "id": MySQLQueryTypes.int, "name": MySQLQueryTypes.varchar, "total": MySQLQueryTypes.decimal, "weight": MySQLQueryTypes.float,
        "active": MySQLQueryTypes.tinyint1, "created": MySQLQueryTypes.datetime, "data": MySQLQueryTypes.varbinary, "flags": MySQLQueryTypes.bit,
        "doc": MySQLQueryTypes.json, "status": MySQLQueryTypes.enumeration, "big": MySQLQueryTypes.bigintUnsigned,
    ]

    private func written(_ conditions: RelationalCondition..., match: RelationalConditionGroup.Match = .all, dialect: MySQLDialect? = nil) -> String {
        (dialect ?? self.dialect).whereClause(RelationalConditionGroup(match: match, items: conditions.map(RelationalConditionItem.condition)), types: types)
    }

    private func read(_ text: String, dialect: MySQLDialect? = nil) -> [RelationalCondition] {
        (dialect ?? self.dialect).readConditions(text, types: types).items.compactMap(\.condition)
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

    @Test("A FLOAT column compares a number it shows as the FLOAT that shows it, in every comparison, and reads it back as that number: catches a filter on 1.1 that finds no row showing 1.1")
    func floats() {
        var types = types
        types["f74"] = RelationalColumnType(name: "float(7,4)", category: .floatingPoint)
        types["d"] = MySQLQueryTypes.double
        func written(_ column: String, _ op: RelationalConditionOperator, _ values: String..., dialect: MySQLDialect? = nil) -> String {
            (dialect ?? self.dialect).whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: column, op: op, values: values))]), types: types)
        }
        #expect(written("weight", .equals, "1.1") == "weight = CAST(1.1 AS FLOAT)")
        #expect(written("weight", .notEquals, "-0.1") == "weight <> CAST(-0.1 AS FLOAT)")
        #expect(written("weight", .lessOrEqual, "1.3") == "weight <= CAST(1.3 AS FLOAT)")
        #expect(written("weight", .isIn, "1.1", "2.5", "3.1415927") == "weight IN (CAST(1.1 AS FLOAT), 2.5, CAST(3.1415927 AS FLOAT))")
        #expect(written("weight", .between, "0.1", "0.2") == "weight BETWEEN CAST(0.1 AS FLOAT) AND CAST(0.2 AS FLOAT)")
        #expect(written("weight", .equals, "3.4028234e38") == "weight = CAST(3.4028234e38 AS FLOAT)")
        // A number FLOAT holds exactly, one no FLOAT shows, one past its range and text stay as they are.
        for number in ["2.5", "1234567", "-0", "0", "16777216", "16777217", "1.10000001", "1.100000023841858", "1e39"] {
            #expect(written("weight", .greater, number) == "weight > \(number)")
        }
        #expect(written("weight", .equals, "abc") == "weight = 'abc'")
        // FLOAT(M,D) and DOUBLE compare with the number itself.
        #expect(written("f74", .equals, "123.4567") == "f74 = 123.4567" && written("d", .equals, "1.1") == "d = 1.1")
        // MySQL before 8.0.17 has no cast to FLOAT: the DOUBLE the FLOAT is.
        #expect(written("weight", .equals, "1.1", dialect: MySQLDialect(server: MySQLQueryServers.old)) == "weight = 1.100000023841858")

        for (text, value) in [("weight = CAST(1.1 AS FLOAT)", "1.1"), ("weight > cast( -0.1 as float )", "-0.1"), ("CAST(1.1 AS FLOAT) < weight", "1.1")] {
            let row = one(text)
            #expect(row.column == "weight" && row.values == [value] && !row.valuesAreExpressions, "\(text)")
        }
        #expect(one("weight IN (CAST(1.1 AS FLOAT), 2.5)").values == ["1.1", "2.5"] && !one("weight IN (CAST(1.1 AS FLOAT), 2.5)").valuesAreExpressions)
        #expect(one("weight BETWEEN CAST(0.1 AS FLOAT) AND 2").values == ["0.1", "2"])
        // A cast the writer wouldn’t write stays as written.
        for text in ["weight = CAST(2.5 AS FLOAT)", "weight = CAST(other AS FLOAT)", "weight = CAST(1.1 AS DOUBLE)", "weight = CAST(16777217 AS FLOAT)"] {
            let row = one(text)
            #expect(row.valuesAreExpressions && "weight = \(row.values.first ?? "")" == text, "\(text)")
        }
        // A row keeps its place and its value when the bar is read again.
        let condition = RelationalCondition(column: "weight", values: ["1.1"])
        let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: [.condition(condition)]))
        let again = dialect.reading(builder, whereClause: builder.whereClause(using: dialect, types: types), orderBy: "")
        #expect(again == builder)
    }

    @Test("A VECTOR column (MySQL 9) compares with STRING_TO_VECTOR, is read as text through VECTOR_TO_STRING, and both read back into the same rows: catches a vector compared with text, which MySQL refuses")
    func vectors() {
        var types = types
        types["e"] = RelationalColumnType(name: "vector(3)", category: .vector)
        func written(_ condition: RelationalCondition) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
        }
        func one(_ text: String) -> RelationalCondition {
            dialect.readConditions(text, types: types).items.first?.condition ?? RelationalCondition(op: .custom, values: [])
        }
        let equals = RelationalCondition(column: "e", values: ["[1,2.5,-3]"])
        #expect(written(equals) == "e = STRING_TO_VECTOR('[1,2.5,-3]')")
        let contains = RelationalCondition(column: "e", op: .contains, values: ["2.5"])
        #expect(written(contains) == "VECTOR_TO_STRING(e) LIKE '%2.5%'")
        #expect(written(RelationalCondition(column: "e", op: .isIn, values: ["[1,2,3]", "[3,2,1]"])) == "e IN (STRING_TO_VECTOR('[1,2,3]'), STRING_TO_VECTOR('[3,2,1]'))")
        #expect(written(RelationalCondition(column: "e", op: .isNull)) == "e IS NULL")
        let readEquals = one("e = STRING_TO_VECTOR('[1,2.5,-3]')")
        #expect(readEquals.column == "e" && readEquals.op == .equals && readEquals.values == ["[1,2.5,-3]"] && !readEquals.valuesAreExpressions)
        let readContains = one("VECTOR_TO_STRING(e) LIKE '%2.5%'")
        #expect(readContains.column == "e" && readContains.op == .contains && readContains.values == ["2.5"])
        #expect(written(readEquals) == written(equals) && written(readContains) == written(contains))
        #expect(one("VECTOR_TO_STRING(e) REGEXP '^\\\\['").op == .matchesRegex)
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
        #expect(written(RelationalCondition(column: "data", op: .startsWith, values: ["0x0A"])) == "HEX(data) LIKE '0A%'")
        #expect(written(RelationalCondition(column: "name", op: .startsWith, values: ["@prefix"], valuesAreExpressions: true)) == "name LIKE CONCAT(@prefix, '%')")
        #expect(written(RelationalCondition(column: "name", op: .iLike, values: ["a%"])) == "LOWER(name) LIKE LOWER('a%')")
    }

    @Test("A binary column’s patterns match HEX(column), its digits, with the 0x PuggleDB shows before them matched here, and read back as rows that write the same; CONCAT('0x', HEX()) stays where a collation decides what matches 0x, and for regular expressions and expressions: catches a value over half of max_allowed_packet, which CONCAT makes NULL, so no pattern finds it")
    func binaryPatterns() {
        func data(_ op: RelationalConditionOperator, _ value: String, expression: Bool = false) -> String {
            written(RelationalCondition(column: "data", op: op, values: [value], valuesAreExpressions: expression))
        }
        #expect(data(.startsWith, "0x0A") == "HEX(data) LIKE '0A%'")
        #expect(data(.contains, "0A") == "HEX(data) LIKE '%0A%'")
        #expect(data(.endsWith, "0b") == "HEX(data) LIKE '%0b'")
        // The x can only be the one before the digits, and every value has 0x.
        #expect(data(.contains, "x0A") == "HEX(data) LIKE '0A%'")
        #expect(data(.contains, "0x") == "HEX(data) LIKE '%'")
        #expect(data(.like, "0x0_%") == "HEX(data) LIKE '0_%'")
        #expect(data(.like, "_x%") == "HEX(data) LIKE '%'")
        #expect(data(.notLike, "%0A") == "HEX(data) NOT LIKE '%0A'")
        // `0X` is `0x` only in a collation that ignores case, a fullwidth zero only in one that ignores width, and no value
        // holds a %.
        #expect(data(.startsWith, "0X0A") == "CONCAT('0x', HEX(data)) LIKE '0X0A%'")
        #expect(data(.contains, "\u{FF10}A").hasPrefix("CONCAT('0x', HEX(data)) LIKE "))
        #expect(data(.contains, "%") == "CONCAT('0x', HEX(data)) LIKE '%!%%' ESCAPE '!'")
        #expect(data(.matchesRegex, "^0x0A") == "CONCAT('0x', HEX(data)) REGEXP '^0x0A'")
        #expect(data(.contains, "@digits", expression: true) == "CONCAT('0x', HEX(data)) LIKE CONCAT('%', @digits, '%')")
        // Each reads back as a row that writes it again.
        let rows: [(RelationalConditionOperator, String)] = [(.startsWith, "0x0A"), (.contains, "0A"), (.endsWith, "0b"), (.contains, "x0A"),
                                                             (.contains, "0x"), (.like, "0x0_%"), (.notLike, "%0A"), (.startsWith, "0X0A"), (.contains, "%")]
        for (op, value) in rows {
            let text = data(op, value)
            let back = read(text)
            #expect(back.count == 1 && back.first?.op != .custom && back.first.map { written($0) } == text, "\(text) → \(back)")
        }
        let starts = one("HEX(data) LIKE '0A%'")
        #expect(starts.column == "data" && starts.op == .startsWith && starts.values == ["0x0A"])
        let contains = one("HEX(data) LIKE '%0A%'")
        #expect(contains.column == "data" && contains.op == .contains && contains.values == ["0A"])
        let pattern = one("HEX(data) NOT LIKE '0_%'")
        #expect(pattern.column == "data" && pattern.op == .notLike && pattern.values == ["0x0_%"])
        // What the writer doesn’t write on the digits is SQL of its own.
        #expect(one("HEX(data) REGEXP '^0A'").op == .custom)
        #expect(one("REGEXP_LIKE(HEX(data), '^0a', 'i')").op == .custom)
        #expect(one("HEX(data) LIKE '%x%'").op == .custom)
        #expect(one("HEX(data) LIKE CONCAT('%', @x, '%')").op == .custom)
        #expect(one("HEX(data) = '0A'").op == .custom)
    }

    @Test("HEX(column) LIKE reads back as a binary column’s condition only on a column whose type is binary, and is the SQL as typed on any other: catches HEX(name) LIKE '%41%' typed by hand read as name contains 41, which the builder would write back as name LIKE '%41%'")
    func hexDigitsOnlyOnBinary() {
        func one(_ text: String, _ types: RelationalColumnTypes) -> RelationalCondition {
            dialect.readConditions(text, types: types).items.first?.condition ?? RelationalCondition(op: .custom, values: [])
        }
        let contains = one("HEX(data) LIKE '%0A%'", types)
        #expect(contains.column == "data" && contains.op == .contains && contains.values == ["0A"])
        // The column’s name in another case, as MySQL compares names, reads by its type and writes back by it too, as do
        // other columns’ conditions read with a name in another case.
        for text in ["HEX(Data) NOT LIKE '0_%'", "DATA = 0x0A", "WEIGHT = CAST(1.1 AS FLOAT)", "Flags = b'0101'"] {
            let row = one(text, types)
            #expect(row.op != .custom && dialect.whereClause(RelationalConditionGroup(items: [.condition(row)]), types: types) == text, "\(text)")
        }
        #expect(one("HEX(Data) NOT LIKE '0_%'", types).op == .notLike)
        // A text, BIT, number or unknown column, or none whose type is known: the person’s own SQL.
        for (text, types) in [("HEX(name) LIKE '%41%'", types), ("HEX(flags) LIKE '%41%'", types), ("HEX(id) NOT LIKE '41%'", types),
                              ("HEX(unknown) LIKE '%41%'", types), ("HEX(data) LIKE '%0A%'", [:])] {
            let row = one(text, types)
            #expect(row.op == .custom && row.values == [text], "\(text)")
        }
        // Read into the builder, a text column’s stays as typed beside a binary column’s condition, and writes the same.
        let text = "HEX(name) LIKE '%41%' AND HEX(data) LIKE '%0A%'"
        let builder = dialect.reading(RelationalQueryBuilder(), whereClause: text, orderBy: "", types: types)
        #expect(builder.root.items.compactMap(\.condition).map(\.op) == [.custom, .contains])
        #expect(builder.whereClause(using: dialect, types: types) == text)
    }

    @Test("LPAD(BIN()), CONCAT('0x', HEX()) and VECTOR_TO_STRING() read back as the column only on one of the type (and BIT width) the writer writes them for, and LIKE or REGEXP on a BIT, binary or vector column itself stays as typed, also over a row the builder had: catches a search typed on another column, or on the bytes MySQL keeps, read as a row the builder writes as other SQL")
    func textFormsOnlyOnTheirTypes() {
        var types = types
        types["e"] = RelationalColumnType(name: "vector(3)", category: .vector)
        func one(_ text: String) -> RelationalCondition {
            dialect.readConditions(text, types: types).items.first?.condition ?? RelationalCondition(op: .custom, values: [])
        }
        func written(_ row: RelationalCondition) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(row)]), types: types)
        }
        // On the type they’re written for, rows that write the same again.
        for text in ["LPAD(BIN(flags), 8, '0') LIKE '0000%'", "CONCAT('0x', HEX(data)) REGEXP '^0x0A'", "VECTOR_TO_STRING(e) LIKE '%2.5%'",
                     "REGEXP_LIKE(CONCAT('0x', HEX(data)), '^0x0a', 'i')", "name LIKE '%a%'", "created LIKE '2024-05%'"] {
            let row = one(text)
            #expect(row.op != .custom && written(row) == text, "\(text) → \(written(row))")
        }
        // On another column, another BIT width, a column whose type isn’t known, or such a column itself: as typed.
        for text in ["LPAD(BIN(flags), 3, '0') LIKE '1%'", "LPAD(BIN(name), 8, '0') LIKE '1%'", "CONCAT('0x', HEX(name)) LIKE '0x41%'",
                     "CONCAT('0x', HEX(flags)) LIKE '0x0%'", "VECTOR_TO_STRING(name) LIKE '%1%'", "VECTOR_TO_STRING(unknown) LIKE '%1%'",
                     "data LIKE '%abc%'", "data NOT LIKE 'a%'", "flags LIKE '1%'", "e LIKE '%2.5%'", "data REGEXP '^a'", "REGEXP_LIKE(data, '^a', 'i')"] {
            let row = one(text)
            #expect(row.op == .custom && row.values == [text], "\(text) → \(row.op)")
        }
        // Without the types, a form written for a type is SQL of its own, and a column itself reads as it did.
        #expect(dialect.readConditions("CONCAT('0x', HEX(data)) LIKE '0x0A%'").items.first?.condition?.op == .custom)
        #expect(dialect.readConditions("data LIKE '%abc%'").items.first?.condition?.op == .contains)
        // Typed over the builder’s row, a search on the bytes takes that row’s place (and ID) instead of being taken for it.
        let row = RelationalCondition(column: "data", op: .contains, values: ["abc"])
        let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: [.condition(row)]))
        let typed = "data LIKE '%abc%'"
        let read = dialect.reading(builder, whereClause: typed, orderBy: "", types: types)
        #expect(read.root.items.first?.condition?.op == .custom && read.whereClause(using: dialect, types: types) == typed)
        #expect(read.root.items.first?.condition?.id == row.id)
    }

    @Test("A spatial value, as Filter by Selection takes it from a cell, compares as a geometry (ST_GeomFromText with its SRID, or its own bytes) and reads back as the value: catches a point compared with its text, which matches no row and says nothing")
    func spatialValues() {
        var types = types
        types["place"] = MySQLQueryTypes.point
        func written(_ op: RelationalConditionOperator, _ values: String...) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "place", op: op, values: values))]), types: types)
        }
        #expect(written(.equals, "SRID=4326;POINT(1 2)") == "place = ST_GeomFromText('POINT(1 2)', 4326)")
        #expect(written(.notEquals, "POINT(1 2)") == "place <> ST_GeomFromText('POINT(1 2)', 0)")
        #expect(written(.isIn, "SRID=3857;POINT(1 2)", "0x000000000101000000000000000000F03F0000000000000040")
            == "place IN (ST_GeomFromText('POINT(1 2)', 3857), 0x000000000101000000000000000000F03F0000000000000040)")
        let read = one("place = ST_GeomFromText('POINT(1 2)', 4326)")
        #expect(read.column == "place" && read.op == .equals && read.values == ["SRID=4326;POINT(1 2)"] && !read.valuesAreExpressions)
        #expect(one("place <> ST_GeomFromText('POINT(1 2)', 0)").values == ["POINT(1 2)"])
        #expect(one("place IN (ST_GeomFromText('POINT(1 2)', 3857), 0x0101)").values == ["SRID=3857;POINT(1 2)", "0x0101"])
        // Anything else stays the expression it is.
        let other = one("place = ST_GeomFromText(@wkt, 4326)")
        #expect(other.values == ["ST_GeomFromText(@wkt, 4326)"] && other.valuesAreExpressions)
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

    @Test("A value typed in the form the writer writes for its column’s type, or in one MySQL reads the same, is the value; in another it’s the SQL typed, which says something else, also over a row the builder had: catches data = '0x0A' (four characters) read as the byte 0x0A, or flags = '0101' (the number 101) as b'0101' (5)")
    func valuesInTheirOwnForm() {
        var types = types
        types["place"] = MySQLQueryTypes.point
        types["e"] = RelationalColumnType(name: "vector(3)", category: .vector)
        func written(_ row: RelationalCondition) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(row)]), types: types)
        }
        func one(_ text: String) -> RelationalCondition {
            dialect.readConditions(text, types: types).items.first?.condition ?? RelationalCondition(op: .custom, values: [])
        }
        // In the writer’s form: the value, which writes the same.
        for text in ["data = 0x0A", "data = 'abc'", "flags = b'0101'", "flags = 5", "doc = CAST('{\"a\":1}' AS JSON)", "e = STRING_TO_VECTOR('[1,2,3]')",
                     "place = ST_GeomFromText('POINT(1 2)', 4326)", "place = 0x0101", "id = 5", "name = 'x'", "active = 1", "status = 'paid'",
                     "total > -3.5", "created < '2024-05-01'"] {
            let row = one(text)
            #expect(row.op != .custom && !row.valuesAreExpressions && written(row) == text, "\(text) → \(written(row))")
        }
        // In a form MySQL reads the same (on a BIT column a number of 0s and 1s that’s the same number read as bits, on a
        // FLOAT one a number the writer compares as the FLOAT that shows it): the value, in the writer’s form.
        for (text, value, again) in [("flags = 1", "1", "flags = b'1'"), ("flags = 0", "0", "flags = b'0'"), ("weight = 1.1", "1.1", "weight = CAST(1.1 AS FLOAT)")] {
            let row = one(text)
            #expect(!row.valuesAreExpressions && row.values == [value] && written(row) == again, "\(text) → \(written(row))")
        }
        // In another form: the SQL typed, which writes the same.
        for text in ["data = '0x0A'", "data = 5", "data = b'0101'", "flags = '0101'", "flags = 10", "flags = 0x05", "doc = '{\"a\":1}'", "e = '[1,2,3]'",
                     "place = 'POINT(1 2)'", "place = ST_GeomFromText('SRID=4326;POINT(1 2)', 0)", "name = 5", "name = 0x41", "name = CAST('{}' AS JSON)",
                     "name = _binary'abc'", "name = _latin1'abc'", "status = 1", "total = b'101'", "active = 'true'", "weight = '1.1'", "id = '5'",
                     "data IN (0x0A, '0x0B')", "flags BETWEEN 1 AND 10", "name LIKE 0x25", "name REGEXP 0x5E"] {
            let row = one(text)
            #expect(row.op != .custom && row.valuesAreExpressions && written(row) == text, "\(text) → \(row.values) → \(written(row))")
        }
        // A value before its column is read only in the column’s own form; without the types, any literal is the value.
        #expect(one("'0x0A' = data").op == .custom && one("5 < total").values == ["5"])
        let untyped = dialect.readConditions("data = '0x0A'").items.first?.condition
        #expect(untyped?.values == ["0x0A"] && untyped?.valuesAreExpressions == false)
        // Typed over the builder’s row for the byte 0x0A, the four characters take that row’s place (and ID) instead of
        // being taken for it; the byte typed again leaves the row as it was.
        let row = RelationalCondition(column: "data", values: ["0x0a"])
        let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: [.condition(row)]))
        #expect(builder.whereClause(using: dialect, types: types) == "data = 0x0A")
        let characters = dialect.reading(builder, whereClause: "data = '0x0A'", orderBy: "", types: types)
        #expect(characters.root.items.first?.condition?.id == row.id && characters.root.items.first?.condition?.valuesAreExpressions == true)
        #expect(characters.whereClause(using: dialect, types: types) == "data = '0x0A'")
        #expect(dialect.reading(builder, whereClause: "data = 0x0A", orderBy: "", types: types) == builder)
    }

    @Test("Two columns whose names differ only in how an accent is written, which MySQL keeps apart, are written and read each by its own type: catches the bytes 0x0A on a binary column written as four characters because the other column’s type took its place")
    func accentTwins() {
        let composed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        let types: RelationalColumnTypes = [composed: MySQLQueryTypes.varbinary, decomposed: MySQLQueryTypes.varchar]
        func scalars(_ text: String?) -> [UInt32]? { text.map { $0.unicodeScalars.map(\.value) } }
        func written(_ row: RelationalCondition) -> String {
            dialect.whereClause(RelationalConditionGroup(items: [.condition(row)]), types: types)
        }
        func one(_ text: String) -> RelationalCondition {
            dialect.readConditions(text, types: types).items.first?.condition ?? RelationalCondition(op: .custom, values: [])
        }
        // The byte 0x0A on the binary column, the four characters on the text one.
        let bytes = written(RelationalCondition(column: composed, values: ["0x0A"]))
        let characters = written(RelationalCondition(column: decomposed, values: ["0x0A"]))
        #expect(scalars(bytes) == scalars("`\(composed)` = 0x0A") && scalars(characters) == scalars("`\(decomposed)` = '0x0A'"), "\(bytes) \(characters)")
        // Each reads back as its column’s value, and writes the same; typed the other way round, each is the SQL typed.
        for text in [bytes, characters] {
            let row = one(text)
            #expect(row.op == .equals && !row.valuesAreExpressions && row.values == ["0x0A"] && scalars(written(row)) == scalars(text), "\(text)")
        }
        for text in ["`\(composed)` = '0x0A'", "`\(decomposed)` = 0x0A"] {
            let row = one(text)
            #expect(row.valuesAreExpressions && scalars(written(row)) == scalars(text), "\(text)")
        }
        // HEX(column) LIKE is a row on the binary column only.
        let digits = one("HEX(`\(composed)`) LIKE '%0A%'")
        #expect(scalars(digits.column) == scalars(composed) && digits.op == .contains && digits.values == ["0A"])
        #expect(one("HEX(`\(decomposed)`) LIKE '%0A%'").op == .custom)
        // A name in other capitals is the same column, by its own type.
        #expect(MySQLQueryText.type(of: "CAF\u{C9}", in: types) == MySQLQueryTypes.varbinary)
        #expect(MySQLQueryText.type(of: "CAFE\u{301}", in: types) == MySQLQueryTypes.varchar)
    }

    /// Scalars Swift joins to the character before them, a quote or a backslash among them.
    static let joiningScalars = ["\u{0300}", "\u{0301}", "\u{FE0F}", "\u{200C}", "\u{20E3}", "\u{1F3FB}", "\u{E0061}"]

    @Test("Strings and names whose quotes or backslashes are followed by a combining mark read as MySQL reads them: catches a filter on a value that starts with one crashing the app",
          arguments: joiningScalars)
    func combiningMarks(mark: String) {
        func scalars(_ text: String?) -> [UInt32]? { text.map { $0.unicodeScalars.map(\.value) } }
        // The text of a WHERE, and the value (or the column) it says, scalar for scalar.
        for (text, value) in [("'\(mark)'", mark), ("'\(mark)a\(mark)'", mark + "a" + mark), ("'a''\(mark)b'", "a'" + mark + "b"), ("'''\(mark)'", "'" + mark),
                              ("'a\\\(mark)b'", "a" + mark + "b"), ("'a\\'\(mark)b'", "a'" + mark + "b"), ("'a\\\\\(mark)'", "a\\" + mark),
                              ("N'\(mark)x'", mark + "x"), ("_utf8mb4'\(mark)x'", mark + "x"), ("\"\(mark)x\"", mark + "x"), ("'\(mark)''\(mark)'", mark + "'" + mark)] {
            let condition = one("name = \(text)")
            #expect(condition.column == "name" && !condition.valuesAreExpressions && scalars(condition.values.first) == scalars(value), "\(text)")
        }
        // A character set’s name with the mark in it isn’t UTF-8’s, so its string stays the SQL as typed.
        let introduced = one("name = _\(mark)utf8mb4'x'")
        #expect(introduced.column == "name" && introduced.valuesAreExpressions && scalars(introduced.values.first) == scalars("_\(mark)utf8mb4'x'"))
        for (text, name) in [("`\(mark)x`", mark + "x"), ("`a``\(mark)b`", "a`" + mark + "b"), ("`a\(mark)`", "a" + mark)] {
            #expect(scalars(one("\(text) = 1").column) == scalars(name), "\(text)")
            #expect(scalars(dialect.readSort("\(text) DESC").first?.column) == scalars(name), "\(text)")
        }
        // Typed in the bar, it reads into the builder and back.
        let builder = dialect.reading(RelationalQueryBuilder(), whereClause: "name = '\(mark)' AND `\(mark)x` IS NULL", orderBy: "`\(mark)x`")
        #expect(builder.root.items.count == 2 && builder.sort.count == 1)
        // Without backslash escapes, a backslash is itself.
        let literal = MySQLDialect(server: MySQLQueryServers.noBackslashes)
        #expect(scalars(one("name = 'a\\\(mark)'", dialect: literal).values.first) == scalars("a\\" + mark))
        let ansi = MySQLDialect(server: MySQLQueryServers.ansiQuotes)
        #expect(scalars(one("\"\(mark)x\" = 1", dialect: ansi).column) == scalars(mark + "x"))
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

    @Test("Two columns whose names differ only in how an accent is written, which MySQL keeps apart, are each sorted by and shown, each once, and a NULLs key reads as its own column's alone: catches ⇧-clicking the second one's header sorting by the first alone")
    func accentTwinSorts() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        func bytes(_ texts: [String]) -> [[UInt8]] { texts.map { Array($0.utf8) } }
        let one = dialect.orderByClause([RelationalSortColumn(column: composed)])
        let other = dialect.orderByClause([RelationalSortColumn(column: decomposed, ascending: false)])
        let both = dialect.orderByClause([RelationalSortColumn(column: composed), RelationalSortColumn(column: decomposed, ascending: false),
                                          RelationalSortColumn(column: composed)])
        #expect(bytes([both]) == bytes([one + ", " + other]))
        let read = dialect.readSort(both)
        #expect(bytes(read.map(\.column)) == bytes([composed, decomposed]) && read.map(\.ascending) == [true, false])
        #expect(bytes(dialect.selectList([RelationalSelectColumn(column: composed), RelationalSelectColumn(column: decomposed),
                                          RelationalSelectColumn(column: composed)]))
            == bytes(dialect.selectList([RelationalSelectColumn(column: composed)]) + dialect.selectList([RelationalSelectColumn(column: decomposed)])))
        let keyed = dialect.readSort(dialect.orderByClause([RelationalSortColumn(column: composed, nullsFirst: false)]))
        #expect(keyed.count == 1 && keyed.first?.nullsFirst == false && bytes(keyed.map(\.column)) == bytes([composed]))
        let keyOfOne = dialect.readSort("\(one) IS NULL, \(dialect.orderByClause([RelationalSortColumn(column: decomposed)]))")
        #expect(keyOfOne.count == 2 && keyOfOne.first?.isExpression == true && bytes([keyOfOne.last?.column ?? ""]) == bytes([decomposed])
            && keyOfOne.last?.nullsFirst == nil)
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
