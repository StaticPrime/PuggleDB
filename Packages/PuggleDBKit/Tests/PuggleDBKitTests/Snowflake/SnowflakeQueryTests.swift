import Foundation
import Testing
@testable import PuggleDBKit

/// A Snowflake table tab's SQL: pages, counts and the whole SELECT; the builder's rows written and read back; row
/// changes by primary key; and INSERTs for copies and exports.
@Suite("Snowflake queries")
struct SnowflakeQueryTests {
    let dialect = SnowflakeDialect()
    let orders = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "ORDERS")

    static let number = SnowflakeColumnTypes.columnType("NUMBER(38,0)")
    static let text = SnowflakeColumnTypes.columnType("VARCHAR(16777216)")
    let types: RelationalColumnTypes = [
        "QTY": Self.number, "NOTE": Self.text, "name": Self.text, "FLAG": SnowflakeColumnTypes.columnType("BOOLEAN"), "DAY": SnowflakeColumnTypes.columnType("DATE"),
        "BIN": SnowflakeColumnTypes.columnType("BINARY(8388608)"), "DOC": SnowflakeColumnTypes.columnType("VARIANT"),
        "TAGS": SnowflakeColumnTypes.columnType("ARRAY"), "PRICE": SnowflakeColumnTypes.columnType("FLOAT"),
    ]

    @Test("Pages ordered by the sort, then the key's columns it leaves out; counts and the whole SELECT name the table fully")
    func pages() {
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 0, limit: 100, identity: ["ID"])
            == "SELECT * FROM SHOP.PUBLIC.ORDERS ORDER BY ID LIMIT 100 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 100, limit: 50, identity: []) == "SELECT * FROM SHOP.PUBLIC.ORDERS LIMIT 50 OFFSET 100")
        let query = RelationalTableQuery(object: orders, whereClause: "WHERE qty > 1", orderBy: "ORDER BY note DESC", columns: ["NOTE", "QTY"])
        #expect(dialect.pageSQL(query, offset: 20, limit: 10, identity: ["ID"])
            == "SELECT NOTE, QTY, ID FROM SHOP.PUBLIC.ORDERS WHERE qty > 1 ORDER BY note DESC, ID LIMIT 10 OFFSET 20")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, orderBy: "id desc"), offset: 0, limit: 10, identity: ["ID"])
            == "SELECT * FROM SHOP.PUBLIC.ORDERS ORDER BY id desc LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1 -- big"), offset: 0, limit: 10, identity: ["ID"])
            == "SELECT * FROM SHOP.PUBLIC.ORDERS WHERE qty > 1 -- big\nORDER BY ID LIMIT 10 OFFSET 0")
        #expect(dialect.countSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1;")) == "SELECT COUNT(*) FROM SHOP.PUBLIC.ORDERS WHERE qty > 1")
        #expect(dialect.selectSQL(RelationalTableQuery(object: orders, orderBy: "note")) == "SELECT * FROM SHOP.PUBLIC.ORDERS ORDER BY note")
        let lines = RelationalObjectRef(database: "shop", schema: "PUBLIC", name: "Order Lines")
        #expect(dialect.countSQL(RelationalTableQuery(object: lines)) == "SELECT COUNT(*) FROM \"shop\".PUBLIC.\"Order Lines\"")
        #expect(dialect.transactionVerbs == ("BEGIN", "COMMIT", "ROLLBACK"))
    }

    func row(_ column: String, _ op: RelationalConditionOperator, _ values: [String] = [], expressions: Bool = false) -> RelationalConditionItem {
        .condition(RelationalCondition(column: column, op: op, values: values, valuesAreExpressions: expressions))
    }

    @Test("The builder's rows written in Snowflake's words, each read back into rows that write the same SQL")
    func conditions() {
        let items: [(RelationalConditionItem, String)] = [
            (row("QTY", .equals, ["5"]), "QTY = 5"),
            (row("NOTE", .equals, ["5"]), "NOTE = '5'"),
            (row("FLAG", .equals, ["true"]), "FLAG = TRUE"),
            (row("DAY", .greaterOrEqual, ["2024-01-01"]), "DAY >= '2024-01-01'"),
            (row("BIN", .equals, ["00FF"]), "BIN = TO_BINARY('00FF', 'HEX')"),
            (row("DOC", .equals, ["{\"a\":1}"]), "DOC = PARSE_JSON('{\"a\":1}')"),
            (row("name", .iLike, ["a%"]), "\"name\" ILIKE 'a%'"),
            (row("NOTE", .contains, ["50%"]), "CONTAINS(NOTE, '50%')"),
            (row("NOTE", .startsWith, ["it's"]), "STARTSWITH(NOTE, 'it''s')"),
            (row("NOTE", .endsWith, ["y"]), "ENDSWITH(NOTE, 'y')"),
            (row("NOTE", .matchesRegex, ["a.*"]), "NOTE RLIKE 'a.*'"),
            (row("NOTE", .matchesRegexIgnoringCase, ["a.*"]), "REGEXP_LIKE(NOTE, 'a.*', 'i')"),
            (row("QTY", .isIn, ["1", "2"]), "QTY IN (1, 2)"),
            (row("QTY", .notBetween, ["1", "9"]), "QTY NOT BETWEEN 1 AND 9"),
            (row("NOTE", .isNull), "NOTE IS NULL"),
            (row("NOTE", .isNotNull), "NOTE IS NOT NULL"),
            (row("FLAG", .isTrue), "FLAG = TRUE"),
            (row("FLAG", .isFalse), "FLAG = FALSE"),
            (row("TAGS", .containsValue, ["red"]), "ARRAY_CONTAINS(TO_VARIANT('red'), TAGS)"),
            (row("TAGS", .containsValue, ["1"]), "ARRAY_CONTAINS(PARSE_JSON('1'), TAGS)"),
            (row("DOC", .hasKey, ["a"]), "GET(DOC, 'a') IS NOT NULL"),
            (row("DAY", .greater, ["CURRENT_DATE() - 7"], expressions: true), "DAY > CURRENT_DATE() - 7"),
            (row("QTY", .equals, ["1 OR 1 = 1"], expressions: true), "QTY = (1 OR 1 = 1)"),
            (.group(RelationalConditionGroup(match: .any, items: [row("QTY", .less, ["-1"]), row("PRICE", .greater, ["inf"])])), "(QTY < -1 OR PRICE > 'inf')"),
            (.group(RelationalConditionGroup(match: .none, items: [row("NOTE", .like, ["%x%"]), row("NOTE", .notILike, ["y"])])),
             "NOT (NOTE LIKE '%x%' OR NOTE NOT ILIKE 'y')"),
            (row("", .custom, ["v:size = 'L' OR v:size = 'XL'"]), "(v:size = 'L' OR v:size = 'XL')"),
        ]
        for (item, expected) in items {
            let written = dialect.whereClause(RelationalConditionGroup(items: [item]), types: types)
            #expect(written == expected)
            #expect(dialect.whereClause(dialect.readConditions(written), types: types) == written, "\(written)")
        }
        let all = dialect.whereClause(RelationalConditionGroup(items: items.map(\.0)), types: types)
        #expect(all == items.map(\.1).joined(separator: " AND "))
        #expect(dialect.whereClause(dialect.readConditions("WHERE " + all), types: types) == all)
        #expect(dialect.whereClause(RelationalConditionGroup(items: [row("QTY", .equals)]), types: types).isEmpty)
    }

    @Test("WHERE text read into rows: names as Snowflake resolves them, values only where they'd be written back the same")
    func reading() {
        func read(_ text: String) -> [String] {
            dialect.readConditions(text).items.map { item in
                guard case .condition(let condition) = item else { return "group" }
                return [condition.column, condition.op.rawValue, condition.values.joined(separator: "|"), condition.valuesAreExpressions ? "sql" : "value"]
                    .joined(separator: " ")
            }
        }
        #expect(read("qty = 5 and \"name\" ilike 'a%'") == ["QTY = 5 value", "name ILIKE a% value"])
        #expect(read("note = 'true' and note = '{}' and note = 'Ann' and qty = - 1 and qty = -1.5")
            == ["NOTE = 'true' sql", "NOTE = '{}' sql", "NOTE = Ann value", "QTY = - 1 sql", "QTY = -1.5 value"])
        #expect(read("flag = true and flag <> false") == ["FLAG IS TRUE  value", "FLAG <> false sql"])
        #expect(read("x is distinct from y") == [" custom x is distinct from y value"])
        #expect(read("v:name = 'a'") == [" custom v:name = 'a' value"])
        #expect(read("note like 'a!%' escape '!'") == [" custom note like 'a!%' escape '!' value"])
        #expect(read("note regexp 'a'") == [" custom note regexp 'a' value"])
        #expect(read("qty in (select 1)") == [" custom qty in (select 1) value"])
        #expect(read("qty = 1 -- note") == [" custom qty = 1 -- note value"])
        #expect(read("").isEmpty)
        let none = dialect.readConditions("NOT (a = 1 AND b = 2)")
        guard case .group(let group)? = none.items.first else {
            Issue.record("NOT (…) isn't a group")
            return
        }
        #expect(group.match == .none && dialect.whereClause(none, types: [:]) == "NOT (A = 1 AND B = 2)")
    }

    @Test("Sort columns and columns to show, written and read back")
    func sorting() {
        let sort = [RelationalSortColumn(column: "NOTE"), RelationalSortColumn(column: "name", ascending: false, nullsFirst: true),
                    RelationalSortColumn(column: "LOWER(NOTE)", isExpression: true), RelationalSortColumn(column: "NOTE")]
        let written = dialect.orderByClause(sort)
        #expect(written == "NOTE, \"name\" DESC NULLS FIRST, LOWER(NOTE)")
        let read = dialect.readSort("ORDER BY " + written)
        #expect(read.map(\.column) == ["NOTE", "name", "LOWER(NOTE)"] && read.map(\.ascending) == [true, false, true])
        #expect(read.map(\.nullsFirst) == [nil, true, nil] && read.map(\.isExpression) == [false, false, true])
        #expect(dialect.orderByClause(read) == written)
        #expect(dialect.readSort("note -- why").map(\.isExpression) == [true])
        #expect(dialect.selectList([RelationalSelectColumn(column: "ID"), RelationalSelectColumn(column: "note"), RelationalSelectColumn(column: "ID")])
            == ["ID", "\"note\""])
    }

    func details(key: Bool = true, properties: [String: String] = [:]) -> RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table),
                               columns: [RelationalColumnInfo(name: "ID", position: 1, type: Self.number, isNullable: false),
                                         RelationalColumnInfo(name: "NOTE", position: 2, type: Self.text),
                                         RelationalColumnInfo(name: "BIN", position: 3, type: SnowflakeColumnTypes.columnType("BINARY(8388608)")),
                                         RelationalColumnInfo(name: "DOC", position: 4, type: SnowflakeColumnTypes.columnType("VARIANT"))],
                               constraints: key ? [RelationalConstraint(name: "PK", kind: .primaryKey, columns: ["ID"])] : [],
                               properties: properties)
    }

    @Test("Row changes found by the primary key, sent as text with conversions, each UPDATE read back, inserts by SELECT when they convert")
    func rowChanges() throws {
        func key(_ id: String) -> RelationalRowChanges.RowKey { RelationalRowChanges.RowKey(values: [ScalarName("ID"): id]) }
        let changes = RelationalRowChanges(
            updates: [key("3"): [ScalarName("ID"): "4"], key("2"): [ScalarName("NOTE"): nil, ScalarName("BIN"): "00FF"]],
            inserts: [[ScalarName("ID"): "5", ScalarName("DOC"): "{\"a\":1}"], [ScalarName("NOTE"): "y"], [:]],
            insertDefaults: [[], [ScalarName("ID")], [ScalarName("ID")]],
            deletes: [key("1")])
        let statements = try dialect.rowChangeStatements(changes, table: details(), literals: false)
        #expect(statements.map(\.sql) == [
            "DELETE FROM SHOP.PUBLIC.ORDERS WHERE ID = ?",
            "UPDATE SHOP.PUBLIC.ORDERS SET NOTE = NULL, BIN = TO_BINARY(?, 'HEX') WHERE ID = ?", "SELECT * FROM SHOP.PUBLIC.ORDERS WHERE ID = ?",
            "UPDATE SHOP.PUBLIC.ORDERS SET ID = ? WHERE ID = ?", "SELECT * FROM SHOP.PUBLIC.ORDERS WHERE ID = ?",
            "INSERT INTO SHOP.PUBLIC.ORDERS (ID, DOC) SELECT ?, PARSE_JSON(?)", "SELECT * FROM SHOP.PUBLIC.ORDERS WHERE ID = ?",
            "INSERT INTO SHOP.PUBLIC.ORDERS (NOTE) VALUES (?)",
            "INSERT INTO SHOP.PUBLIC.ORDERS (ID) VALUES (DEFAULT)",
        ])
        #expect(statements.map { $0.parameters.map(\.value) } == [["1"], ["00FF", "2"], ["2"], ["4", "3"], ["4"], ["5", "{\"a\":1}"], ["5"], ["y"], []])
        #expect(statements.flatMap(\.parameters).allSatisfy { $0.type == SnowflakeColumnTypes.textBind })

        let preview = try dialect.rowChangeStatements(changes, table: details(), literals: true)
        #expect(Array(preview.prefix(2).map(\.sql)) == ["DELETE FROM SHOP.PUBLIC.ORDERS WHERE ID = 1",
                                              "UPDATE SHOP.PUBLIC.ORDERS SET NOTE = NULL, BIN = TO_BINARY('00FF', 'HEX') WHERE ID = 2"])
        #expect(preview[5].sql == "INSERT INTO SHOP.PUBLIC.ORDERS (ID, DOC) SELECT 5, PARSE_JSON('{\"a\":1}')" && preview.allSatisfy { $0.parameters.isEmpty })

        // Without a key, rows can be added but not found again.
        #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key("1")]), table: details(key: false), literals: true) }
        let added = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("NOTE"): "z"]]), table: details(key: false), literals: false)
        #expect(added.map(\.sql) == ["INSERT INTO SHOP.PUBLIC.ORDERS (NOTE) VALUES (?)"])
        // A dynamic table's rows come from its query.
        #expect(throws: DatabaseError.self) {
            try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("NOTE"): "z"]]), table: details(properties: ["Kind": "Dynamic"]), literals: false)
        }
        #expect(try dialect.rowChangeStatements(RelationalRowChanges(), table: details(properties: ["Kind": "Dynamic"]), literals: false).isEmpty)
    }

    @Test("INSERTs for copies and exports: plain VALUES lists, and SELECT … FROM VALUES where values need converting")
    func inserts() {
        let float = SnowflakeColumnTypes.columnType("FLOAT")
        let columns = [RelationalColumn(name: "ID", type: Self.number), RelationalColumn(name: "note", type: Self.text), RelationalColumn(name: "F", type: float)]
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [["1", "a", "1.5"], ["2", nil, "2"]], rowsPerStatement: 1000)
            == ["INSERT INTO SHOP.PUBLIC.ORDERS (ID, \"note\", F) VALUES\n  (1, 'a', 1.5),\n  (2, NULL, 2);"])
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [["1", "a", "inf"], ["2", "b", "2.5"]], rowsPerStatement: 1000)
            == ["INSERT INTO SHOP.PUBLIC.ORDERS (ID, \"note\", F)\nSELECT COLUMN1, COLUMN2, COLUMN3::FLOAT\nFROM VALUES\n  (1, 'a', 'inf'),\n  (2, 'b', '2.5');"])
        let converted = [RelationalColumn(name: "ID", type: Self.number), RelationalColumn(name: "B", type: SnowflakeColumnTypes.columnType("BINARY")),
                         RelationalColumn(name: "V", type: SnowflakeColumnTypes.columnType("VARIANT"))]
        #expect(dialect.insertStatements(into: orders, columns: converted, rows: [["1", "00FF", "{\"a\":1}"], ["2", nil, nil]], rowsPerStatement: 1)
            == ["INSERT INTO SHOP.PUBLIC.ORDERS (ID, B, V)\nSELECT COLUMN1, TO_BINARY(COLUMN2, 'HEX'), PARSE_JSON(COLUMN3)\nFROM VALUES\n  (1, '00FF', '{\"a\":1}');",
                "INSERT INTO SHOP.PUBLIC.ORDERS (ID, B, V)\nSELECT COLUMN1, TO_BINARY(COLUMN2, 'HEX'), PARSE_JSON(COLUMN3)\nFROM VALUES\n  (2, NULL, NULL);"])
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [], rowsPerStatement: 10).isEmpty)
    }
}
