import Foundation
import Testing
@testable import PuggleDBKit

/// A Redshift table tab's SQL: pages, counts and the whole SELECT; the builder's rows written and read back; row changes
/// found by the declared key or by every value; and INSERTs for copies and exports, every value from `RedshiftLiterals`.
@Suite("Redshift queries")
struct RedshiftQueryTests {
    let dialect = RedshiftDialect()
    let orders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")

    static let integer = RelationalColumnType(name: "integer", category: .integer)
    static let bigint = RelationalColumnType(name: "bigint", category: .integer)
    static let numeric = RelationalColumnType(name: "numeric(18,2)", category: .decimal)
    static let text = RelationalColumnType(name: "character varying(256)", category: .text)
    static let boolean = RelationalColumnType(name: "boolean", category: .boolean)
    static let date = RelationalColumnType(name: "date", category: .date)
    static let superType = RelationalColumnType(name: "super", category: .json)
    static let varbyte = RelationalColumnType(name: "varbyte(64000)", category: .binary)
    static let float = RelationalColumnType(name: "double precision", category: .floatingPoint)
    static let geometry = RelationalColumnType(name: "geometry", category: .spatial)

    let types: RelationalColumnTypes = [
        "qty": Self.integer, "price": Self.numeric, "note": Self.text, "order note": Self.text, "flag": Self.boolean, "day": Self.date,
        "doc": Self.superType, "bin": Self.varbyte, "ratio": Self.float,
    ]

    // MARK: Pages

    @Test("Pages ordered by the sort, then the key's columns it leaves out, with LIMIT and OFFSET; counts and the whole SELECT")
    func pages() {
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 0, limit: 100, identity: ["id"])
            == "SELECT * FROM public.orders ORDER BY id LIMIT 100 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: 100, limit: 50, identity: []) == "SELECT * FROM public.orders LIMIT 50 OFFSET 100")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders), offset: -5, limit: 0, identity: []) == "SELECT * FROM public.orders LIMIT 1 OFFSET 0")
        let query = RelationalTableQuery(object: orders, whereClause: "WHERE qty > 1", orderBy: "ORDER BY note DESC", columns: ["note", "qty"])
        #expect(dialect.pageSQL(query, offset: 20, limit: 10, identity: ["id"])
            == "SELECT note, qty, id FROM public.orders WHERE qty > 1 ORDER BY note DESC, id LIMIT 10 OFFSET 20")
        // The sort names the key already, folded as Redshift folds names.
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, orderBy: "ID desc"), offset: 0, limit: 10, identity: ["id"])
            == "SELECT * FROM public.orders ORDER BY ID desc LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, columns: ["note", "ID"]), offset: 0, limit: 10, identity: ["id"])
            == "SELECT note, ID FROM public.orders ORDER BY id LIMIT 10 OFFSET 0")
        // A line comment ends its line, so it can't swallow what follows.
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1 -- big"), offset: 0, limit: 10, identity: ["id"])
            == "SELECT * FROM public.orders WHERE qty > 1 -- big\nORDER BY id LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, orderBy: "note -- by note"), offset: 0, limit: 10, identity: ["id"])
            == "SELECT * FROM public.orders ORDER BY note -- by note\n, id LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, orderBy: "note -- by note"), offset: 0, limit: 10, identity: [])
            == "SELECT * FROM public.orders ORDER BY note -- by note\nLIMIT 10 OFFSET 0")

        #expect(dialect.countSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1;")) == "SELECT COUNT(*) FROM public.orders WHERE qty > 1")
        #expect(dialect.countSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1 -- x")) == "SELECT COUNT(*) FROM public.orders WHERE qty > 1 -- x\n")
        #expect(dialect.countSQL(RelationalTableQuery(object: orders, whereClause: "WHERE")) == "SELECT COUNT(*) FROM public.orders")
        #expect(dialect.countSQL(RelationalTableQuery(object: orders, whereClause: "-- nothing")) == "SELECT COUNT(*) FROM public.orders")
        #expect(dialect.selectSQL(RelationalTableQuery(object: orders, orderBy: "note")) == "SELECT * FROM public.orders ORDER BY note")
        #expect(dialect.selectSQL(RelationalTableQuery(object: orders, whereClause: "qty > 1", orderBy: "note -- n"))
            == "SELECT * FROM public.orders WHERE qty > 1 ORDER BY note -- n\n")
        let lines = RelationalObjectRef(database: "dev", schema: "public", name: "Order Lines")
        #expect(dialect.countSQL(RelationalTableQuery(object: lines)) == "SELECT COUNT(*) FROM public.\"Order Lines\"")
        #expect(dialect.transactionVerbs == ("BEGIN", "COMMIT", "ROLLBACK"))
    }

    @Test("With case-sensitive names on, a quoted name in another case isn't the key's column")
    func caseSensitivePages() {
        let sensitive = RedshiftDialect(isCaseSensitiveIdentifier: true)
        #expect(sensitive.pageSQL(RelationalTableQuery(object: orders, columns: ["\"ID\""]), offset: 0, limit: 10, identity: ["id"])
            == "SELECT \"ID\", id FROM public.orders ORDER BY id LIMIT 10 OFFSET 0")
        #expect(dialect.pageSQL(RelationalTableQuery(object: orders, columns: ["\"ID\""]), offset: 0, limit: 10, identity: ["id"])
            == "SELECT \"ID\" FROM public.orders ORDER BY id LIMIT 10 OFFSET 0")
    }

    // MARK: Conditions

    func row(_ column: String, _ op: RelationalConditionOperator, _ values: [String] = [], expressions: Bool = false) -> RelationalConditionItem {
        .condition(RelationalCondition(column: column, op: op, values: values, valuesAreExpressions: expressions))
    }

    @Test("The builder's rows written in Redshift's words, each read back into rows that write the same SQL")
    func conditions() {
        let items: [(RelationalConditionItem, String)] = [
            (row("qty", .equals, ["5"]), "qty = 5"),
            (row("note", .equals, ["5"]), "note = '5'"),
            (row("price", .greater, ["1.50"]), "price > 1.50"),
            (row("flag", .equals, ["true"]), "flag = TRUE"),
            (row("day", .greaterOrEqual, ["2024-01-01"]), "day >= '2024-01-01'"),
            (row("bin", .equals, ["00ff"]), "bin = FROM_HEX('00ff')"),
            (row("doc", .equals, ["{\"a\":1}"]), "doc = JSON_PARSE('{\"a\":1}')"),
            (row("doc", .equals, ["7"]), "doc = 7"),
            (row("doc", .equals, ["x"]), "doc = 'x'"),
            (row("note", .equals, ["C:\\temp"]), "note = 'C:\\\\temp'"),
            (row("order note", .iLike, ["a%"]), "\"order note\" ILIKE 'a%'"),
            (row("note", .notLike, ["a\\b"]), "note NOT LIKE 'a\\\\b'"),
            (row("note", .contains, ["50%"]), "note LIKE '%50\\\\%%'"),
            (row("note", .startsWith, ["it's"]), "note LIKE 'it''s%'"),
            (row("note", .endsWith, ["a_b"]), "note LIKE '%a\\\\_b'"),
            (row("qty", .startsWith, ["5"]), "qty::VARCHAR LIKE '5%'"),
            (row("note", .matchesRegex, ["^a.*"]), "note ~ '^a.*'"),
            (row("note", .matchesRegexIgnoringCase, ["a.*"]), "REGEXP_COUNT(note, 'a.*', 1, 'i') > 0"),
            (row("day", .matchesRegexIgnoringCase, ["^2024"]), "REGEXP_COUNT(day::VARCHAR, '^2024', 1, 'i') > 0"),
            (row("qty", .isIn, ["1", "2"]), "qty IN (1, 2)"),
            (row("note", .notIn, ["a", "b"]), "note NOT IN ('a', 'b')"),
            (row("qty", .notBetween, ["1", "9"]), "qty NOT BETWEEN 1 AND 9"),
            (row("note", .isNull), "note IS NULL"),
            (row("note", .isNotNull), "note IS NOT NULL"),
            (row("flag", .isTrue), "flag IS TRUE"),
            (row("flag", .isFalse), "flag IS FALSE"),
            (row("day", .greater, ["CURRENT_DATE - 7"], expressions: true), "day > CURRENT_DATE - 7"),
            (row("qty", .equals, ["1 OR 1 = 1"], expressions: true), "qty = (1 OR 1 = 1)"),
            (row("note", .contains, ["LOWER('A')"], expressions: true), "note LIKE '%' || (LOWER('A')) || '%'"),
            (row("note", .startsWith, ["x"], expressions: true), "note LIKE (x) || '%'"),
            (row("note", .endsWith, ["x"], expressions: true), "note LIKE '%' || (x)"),
            (.group(RelationalConditionGroup(match: .any, items: [row("qty", .less, ["-1"]), row("ratio", .greater, ["inf"])])),
             "(qty < -1 OR ratio > 'inf'::double precision)"),
            (.group(RelationalConditionGroup(match: .none, items: [row("note", .like, ["%x%"]), row("note", .notILike, ["y"])])),
             "NOT (note LIKE '%x%' OR note NOT ILIKE 'y')"),
            (row("", .custom, ["a = 1 OR b = 2"]), "(a = 1 OR b = 2)"),
        ]
        for (item, expected) in items {
            let written = dialect.whereClause(RelationalConditionGroup(items: [item]), types: types)
            #expect(written == expected)
            #expect(dialect.whereClause(dialect.readConditions(written), types: types) == written, "\(written)")
        }
        let all = dialect.whereClause(RelationalConditionGroup(items: items.map(\.0)), types: types)
        #expect(all == items.map(\.1).joined(separator: " AND "))
        #expect(dialect.whereClause(dialect.readConditions("WHERE " + all), types: types) == all)
        // Rows without their values, and operators Redshift has no form for, write nothing.
        #expect(dialect.whereClause(RelationalConditionGroup(items: [row("qty", .equals)]), types: types).isEmpty)
        #expect(dialect.whereClause(RelationalConditionGroup(items: [row("doc", .containsValue, ["1"]), row("doc", .hasKey, ["a"])]), types: types).isEmpty)
        #expect(!dialect.conditionOperators.contains(.containsValue) && !dialect.conditionOperators.contains(.hasKey))
        #expect(dialect.conditionOperators.contains(.matchesRegexIgnoringCase) && dialect.conditionOperators.contains(.iLike))
        // The dictionary form of the column types writes the same.
        #expect(dialect.whereClause(RelationalConditionGroup(items: [row("qty", .startsWith, ["5"])]), types: ["qty": Self.integer]) == "qty::VARCHAR LIKE '5%'")
    }

    @Test("WHERE text read into rows: names as Redshift folds them, values only where they'd be written back the same")
    func reading() {
        func read(_ text: String) -> [String] {
            dialect.readConditions(text).items.map { item in
                guard case .condition(let condition) = item else { return "group" }
                return [condition.column, condition.op.rawValue, condition.values.joined(separator: "|"), condition.valuesAreExpressions ? "sql" : "value"]
                    .joined(separator: " ")
            }
        }
        #expect(read("QTY = 5 and \"order note\" ilike 'a%'") == ["qty = 5 value", "order note ILIKE a% value"])
        #expect(read("note = 'true' and note = '{}' and note = 'Ann' and qty = -1.5 and qty = - 1 and qty <> 2")
            == ["note = 'true' sql", "note = '{}' sql", "note = Ann value", "qty = -1.5 value", "qty = - 1 sql", "qty <> 2 value"])
        #expect(read("note = 'C:\\\\temp'") == ["note = C:\\temp value"])
        #expect(read("flag is true and flag is not null") == ["flag IS TRUE  value", "flag IS NOT NULL  value"])
        #expect(read("note ~ 'a' and REGEXP_COUNT(note, 'b', 1, 'i') > 0") == ["note ~ a value", "note ~* b value"])
        #expect(read("note like '%50\\\\%%' and qty::varchar like '5%' and note like 'a%b'")
            == ["note contains 50% value", "qty startsWith 5 value", "note LIKE a%b value"])
        #expect(read("qty between 1 and 5 and note not in ('a', 'b')") == ["qty BETWEEN 1|5 value", "note NOT IN a|b value"])
        #expect(read("x is distinct from y") == [" custom x is distinct from y value"])
        #expect(read("note !~ 'a'") == [" custom note !~ 'a' value"])
        #expect(read("note similar to 'a%'") == [" custom note similar to 'a%' value"])
        #expect(read("note like 'a!%' escape '!'") == [" custom note like 'a!%' escape '!' value"])
        #expect(read("qty in (select 1)") == [" custom qty in (select 1) value"])
        #expect(read("qty between symmetric 5 and 1") == [" custom qty between symmetric 5 and 1 value"])
        #expect(read("qty::varchar = '5'") == [" custom qty::varchar = '5' value"])
        #expect(read("qty = 1 -- note") == [" custom qty = 1 -- note value"])
        #expect(read("").isEmpty)

        let any = dialect.readConditions("qty = 1 or note is null")
        #expect(any.match == .any && any.items.count == 2)
        let none = dialect.readConditions("NOT (a = 1 AND b = 2)")
        guard case .group(let group)? = none.items.first else {
            Issue.record("NOT (…) isn't a group")
            return
        }
        #expect(group.match == .none && dialect.whereClause(none, types: [:]) == "NOT (a = 1 AND b = 2)")
        // A backslash before a quote is Redshift's escape: the text comes back as it was (keywords in capitals), whichever way it's read.
        for text in ["note = 'it\\'s'", "note = 'a\\\\' AND qty = 1", "note LIKE 'x\\'%'"] {
            #expect(dialect.whereClause(dialect.readConditions(text), types: types) == text, "\(text)")
        }
    }

    @Test("Sort columns and columns to show, written and read back")
    func sorting() {
        let sort = [RelationalSortColumn(column: "note"), RelationalSortColumn(column: "order note", ascending: false, nullsFirst: true),
                    RelationalSortColumn(column: "LOWER(note)", isExpression: true), RelationalSortColumn(column: "note")]
        let written = dialect.orderByClause(sort)
        #expect(written == "note, \"order note\" DESC NULLS FIRST, LOWER(note)")
        let read = dialect.readSort("ORDER BY " + written)
        #expect(read.map(\.column) == ["note", "order note", "LOWER(note)"] && read.map(\.ascending) == [true, false, true])
        #expect(read.map(\.nullsFirst) == [nil, true, nil] && read.map(\.isExpression) == [false, false, true])
        #expect(dialect.orderByClause(read) == written)
        #expect(dialect.readSort("NOTE desc nulls last").map(\.column) == ["note"])
        #expect(dialect.readSort("note -- why").map(\.isExpression) == [true])
        #expect(dialect.readSort("").isEmpty)
        #expect(dialect.selectList([RelationalSelectColumn(column: "id"), RelationalSelectColumn(column: "order note"), RelationalSelectColumn(column: "id")])
            == ["id", "\"order note\""])
    }

    // MARK: Row changes

    func columns() -> [RelationalColumnInfo] {
        [RelationalColumnInfo(name: "id", position: 1, type: Self.integer, isNullable: false),
         RelationalColumnInfo(name: "note", position: 2, type: Self.text),
         RelationalColumnInfo(name: "doc", position: 3, type: Self.superType),
         RelationalColumnInfo(name: "bin", position: 4, type: Self.varbyte),
         RelationalColumnInfo(name: "n", position: 5, type: Self.bigint, isNullable: false, identity: .always)]
    }

    func details(_ columns: [RelationalColumnInfo], key: [String] = ["id"], name: String = "orders") -> RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: RelationalObjectRef(database: "dev", schema: "public", name: name), kind: .table), columns: columns,
                               constraints: key.isEmpty ? [] : [RelationalConstraint(name: "orders_pkey", kind: .primaryKey, columns: key)])
    }

    func key(_ values: [String: String?]) -> RelationalRowChanges.RowKey {
        RelationalRowChanges.RowKey(values: Dictionary(uniqueKeysWithValues: values.map { (ScalarName($0.key), $0.value) }))
    }

    @Test("Row changes found by the key, sent as untyped text with SUPER and VARBYTE converted, read back while the key holds")
    func rowChanges() throws {
        let changes = RelationalRowChanges(
            updates: [key(["id": "3"]): [ScalarName("id"): "4"], key(["id": "2"]): [ScalarName("note"): nil, ScalarName("doc"): "{\"a\":1}"]],
            inserts: [[ScalarName("id"): "5", ScalarName("note"): "it's C:\\", ScalarName("bin"): "00ff"], [ScalarName("note"): "y"], [:],
                      [ScalarName("n"): nil, ScalarName("note"): "z"]],
            insertDefaults: [[], [ScalarName("id")], [ScalarName("id")], []],
            deletes: [key(["id": "1"])])
        let table = details(columns())
        let statements = try dialect.rowChangeStatements(changes, table: table, literals: false)
        #expect(statements.map(\.sql) == [
            "DELETE FROM public.orders WHERE id = $1",
            "UPDATE public.orders SET note = NULL, doc = JSON_PARSE($1) WHERE id = $2", "SELECT * FROM public.orders WHERE id = $1",
            "UPDATE public.orders SET id = $1 WHERE id = $2",
            "INSERT INTO public.orders (id, note, bin) VALUES ($1, $2, FROM_HEX($3))",
            "SELECT * FROM public.orders WHERE id = $1 AND (SELECT COUNT(*) FROM public.orders WHERE id = $2) = 1",
            "INSERT INTO public.orders (note) VALUES ($1)",
            "INSERT INTO public.orders DEFAULT VALUES",
            "INSERT INTO public.orders (note) VALUES ($1)",
        ])
        #expect(statements.map { $0.parameters.map(\.value) }
            == [["1"], ["{\"a\":1}", "2"], ["2"], ["4", "3"], ["5", "it's C:\\", "00ff"], ["5", "5"], ["y"], [], ["z"]])
        #expect(statements.flatMap(\.parameters).allSatisfy { $0.type == nil })

        let preview = try dialect.rowChangeStatements(changes, table: table, literals: true)
        #expect(preview.map(\.sql) == [
            "DELETE FROM public.orders WHERE id = 1",
            "UPDATE public.orders SET note = NULL, doc = JSON_PARSE('{\"a\":1}') WHERE id = 2", "SELECT * FROM public.orders WHERE id = 2",
            "UPDATE public.orders SET id = 4 WHERE id = 3",
            "INSERT INTO public.orders (id, note, bin) VALUES (5, 'it''s C:\\\\', FROM_HEX('00ff'))",
            "SELECT * FROM public.orders WHERE id = 5 AND (SELECT COUNT(*) FROM public.orders WHERE id = 5) = 1",
            "INSERT INTO public.orders (note) VALUES ('y')",
            "INSERT INTO public.orders DEFAULT VALUES",
            "INSERT INTO public.orders (note) VALUES ('z')",
        ])
        #expect(preview.allSatisfy { $0.parameters.isEmpty })
        #expect(try dialect.rowChangeStatements(RelationalRowChanges(), table: table, literals: false).isEmpty)

        // A key the row wasn't read with can't find it.
        #expect(throws: DatabaseError.invalidWrite(message: "The row’s “id” wasn’t read, so the row can’t be found by it. Nothing was changed.")) {
            try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key(["note": "x"])]), table: table, literals: false)
        }
        // Spatial values go through their constructors, by whether they're hex.
        let spatial = details([RelationalColumnInfo(name: "id", position: 1, type: Self.integer, isNullable: false),
                               RelationalColumnInfo(name: "shape", position: 2, type: Self.geometry)])
        let shapes = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("id"): "1", ScalarName("shape"): "0101000000"],
                                                                                    [ScalarName("id"): "2", ScalarName("shape"): "POINT(1 2)"]]),
                                                     table: spatial, literals: false)
        #expect(shapes.map(\.sql).filter { $0.hasPrefix("INSERT") } == [
            "INSERT INTO public.orders (id, shape) VALUES ($1, ST_GeomFromEWKB($2))", "INSERT INTO public.orders (id, shape) VALUES ($1, ST_GeomFromEWKT($2))",
        ])
        // GEOGRAPHY the same way, by its own constructors; HLLSKETCH by a cast.
        let places = details([RelationalColumnInfo(name: "id", position: 1, type: Self.integer, isNullable: false),
                              RelationalColumnInfo(name: "place", position: 2, type: RelationalColumnType(name: "geography", category: .spatial)),
                              RelationalColumnInfo(name: "visitors", position: 3, type: RelationalColumnType(name: "hllsketch", category: .other))])
        let sketch = "{\"version\":1,\"logm\":15,\"sparse\":{\"indices\":[1],\"values\":[1]}}"
        let visits = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("id"): "1", ScalarName("place"): "0101000000"],
                                                                                    [ScalarName("id"): "2", ScalarName("place"): "POINT(1 2)",
                                                                                     ScalarName("visitors"): sketch]]),
                                                     table: places, literals: false)
        #expect(visits.map(\.sql).filter { $0.hasPrefix("INSERT") } == [
            "INSERT INTO public.orders (id, place) VALUES ($1, ST_GeogFromWKB($2))",
            "INSERT INTO public.orders (id, place, visitors) VALUES ($1, ST_GeogFromText($2), $3::hllsketch)",
        ])
    }

    @Test("A table without a key finds rows by every value when each compares exactly, and takes new rows only otherwise")
    func keylessTables() throws {
        let exact = details([RelationalColumnInfo(name: "id", position: 1, type: Self.integer), RelationalColumnInfo(name: "note", position: 2, type: Self.text),
                             RelationalColumnInfo(name: "made", position: 3, type: Self.date)], key: [], name: "log")
        #expect(RedshiftRowFinding(exact) == .everyValue)
        let row = key(["id": "1", "note": nil, "made": "2024-01-01"])
        let changes = RelationalRowChanges(updates: [row: [ScalarName("note"): "x"]], deletes: [row])
        #expect(try dialect.rowChangeStatements(changes, table: exact, literals: false).map(\.sql) == [
            "DELETE FROM public.log WHERE id = $1 AND note IS NULL AND made = $2",
            "UPDATE public.log SET note = $1 WHERE id = $2 AND note IS NULL AND made = $3",
        ])
        #expect(try dialect.rowChangeStatements(changes, table: exact, literals: true).map(\.sql) == [
            "DELETE FROM public.log WHERE id = 1 AND note IS NULL AND made = '2024-01-01'",
            "UPDATE public.log SET note = 'x' WHERE id = 1 AND note IS NULL AND made = '2024-01-01'",
        ])
        // The table tab's probe: deleting a row of zeros writes SQL, so rows are found by their values.
        let zeros = key(Dictionary(uniqueKeysWithValues: exact.columns.map { ($0.name, "0") }))
        #expect(try !dialect.rowChangeStatements(RelationalRowChanges(deletes: [zeros]), table: exact, literals: true).isEmpty)
        // A row whose values were too long to read whole has none to be found by.
        #expect(throws: DatabaseError.invalidWrite(message: "The row’s values were too long to read whole, so it can’t be found by them. Nothing was changed.")) {
            try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key([:])]), table: exact, literals: false)
        }

        let inexact = details([RelationalColumnInfo(name: "id", position: 1, type: Self.integer), RelationalColumnInfo(name: "doc", position: 2, type: Self.superType),
                               RelationalColumnInfo(name: "ratio", position: 3, type: Self.float)], key: [], name: "events")
        let finding = RedshiftRowFinding(inexact)
        #expect(finding == .newRowsOnly(inexact: ["doc", "ratio"]))
        #expect(finding.refusal(table: "events", columns: inexact.columns)
            == "“events” has no primary key or unique key to find its rows by, and its columns “doc” (super) and “ratio” (double precision) hold values "
                + "that can’t be compared exactly, so a row can’t be found by its values either: rows can be added here, but not changed or deleted.")
        #expect(RedshiftRowFinding.newRowsOnly(inexact: ["doc"]).refusal(table: "t")
            == "“t” has no primary key or unique key to find its rows by, and its column “doc” holds values that can’t be compared exactly, so a row "
                + "can’t be found by its values either: rows can be added here, but not changed or deleted.")
        #expect(RedshiftRowFinding.everyValue.refusal(table: "t") == nil && RedshiftRowFinding.key(["id"]).refusal(table: "t") == nil)
        #expect(throws: DatabaseError.self) {
            try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key(["id": "0", "doc": "0", "ratio": "0"])]), table: inexact, literals: true)
        }
        #expect(try dialect.rowChangeStatements(RelationalRowChanges(inserts: [[ScalarName("doc"): "[1,2]"]]), table: inexact, literals: false).map(\.sql)
            == ["INSERT INTO public.events (doc) VALUES (JSON_PARSE($1))"])
        // A unique key whose columns can't be NULL finds rows as a primary key does.
        let unique = RelationalTableDetails(object: RelationalObject(ref: orders, kind: .table), columns: [
            RelationalColumnInfo(name: "code", position: 1, type: Self.text, isNullable: false), RelationalColumnInfo(name: "doc", position: 2, type: Self.superType),
        ], constraints: [RelationalConstraint(name: "orders_code_key", kind: .unique, columns: ["code"])])
        #expect(RedshiftRowFinding(unique) == .key(["code"]))
    }

    @Test("Which column types compare exactly, so a row can be found by them")
    func exactTypes() {
        func exact(_ name: String, _ category: RelationalValueCategory = .other) -> Bool {
            RedshiftRowFinding.comparesExactly(RelationalColumnType(name: name, category: category))
        }
        #expect(["smallint", "integer", "bigint", "numeric(18,2)", "boolean", "character(2)", "character varying(256)", "date", "time without time zone",
                 "timestamp with time zone", "interval year to month", "\"char\""].allSatisfy { exact($0) })
        #expect(!["super", "geometry", "geography", "hllsketch", "varbyte(64000)", "real", "double precision", "float"].contains { exact($0) })
        #expect(exact("mystery", .text) && !exact("mystery", .other) && !exact("mystery", .floatingPoint))
    }

    // MARK: INSERTs

    @Test("INSERTs for copies and exports: multi-row VALUES lists of Redshift's literals, split by rows and by size, each ending in a semicolon")
    func inserts() {
        let columns = [RelationalColumn(name: "id", type: Self.integer), RelationalColumn(name: "order note", type: Self.text),
                       RelationalColumn(name: "doc", type: Self.superType), RelationalColumn(name: "ratio", type: Self.float)]
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [["1", "a\\b", "{\"a\":1}", "1.5"], ["2", nil, nil, "NaN"]], rowsPerStatement: 1000)
            == ["INSERT INTO public.orders (id, \"order note\", doc, ratio) VALUES (1, 'a\\\\b', JSON_PARSE('{\"a\":1}'), 1.5), (2, NULL, NULL, 'NaN'::double precision);"])
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [["1", "x", nil, nil], ["2", "y", nil, nil]], rowsPerStatement: 1) == [
            "INSERT INTO public.orders (id, \"order note\", doc, ratio) VALUES (1, 'x', NULL, NULL);",
            "INSERT INTO public.orders (id, \"order note\", doc, ratio) VALUES (2, 'y', NULL, NULL);",
        ])
        #expect(dialect.insertStatements(into: orders, columns: columns, rows: [], rowsPerStatement: 10).isEmpty)
        #expect(dialect.insertStatements(into: orders, columns: [], rows: [["1"]], rowsPerStatement: 10).isEmpty)

        // A row too big for any statement goes alone, after the rows before it, for Redshift to refuse.
        let id = [RelationalColumn(name: "id", type: Self.text)]
        let huge = String(repeating: "x", count: RedshiftInsertWriter.maxStatementBytes)
        let statements = dialect.insertStatements(into: orders, columns: id, rows: [["a"], [huge], ["b"]], rowsPerStatement: 100)
        #expect(statements.count == 3 && statements[0] == "INSERT INTO public.orders (id) VALUES ('a');"
            && statements[1].hasPrefix("INSERT INTO public.orders (id) VALUES ('xxx") && statements[1].hasSuffix("');")
            && statements[2] == "INSERT INTO public.orders (id) VALUES ('b');", "\(statements.map { $0.prefix(60) })")
    }
}
