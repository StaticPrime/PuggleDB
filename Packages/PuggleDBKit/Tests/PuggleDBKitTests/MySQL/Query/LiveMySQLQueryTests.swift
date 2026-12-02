import Foundation
import Testing
@testable import PuggleDBKit

/// The query writers’ MySQL run against the live servers (8.0, and 8.4 when it’s running), each test in a scratch
/// database of its own: pages that never overlap, the builder’s conditions finding the rows they say both written and
/// read back, row changes by key and by the whole row, and INSERTs that copy rows exactly.
@Suite("Live: MySQL query writing", .enabled(if: MySQLLive.isAvailable), .timeLimit(.minutes(5)))
struct LiveMySQLQueryTests {
    /// `orders` with an AUTO_INCREMENT key, text, numbers, a date, bytes, bits, JSON, an ENUM, a big unsigned number, a
    /// boolean, a generated column and a column ON UPDATE sets.
    static let createOrders = """
        CREATE TABLE orders (
            id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
            name VARCHAR(40) NULL,
            total DECIMAL(10,2) NOT NULL DEFAULT 0,
            weight FLOAT NULL,
            created DATETIME(6) NULL,
            data VARBINARY(16) NULL,
            flags BIT(8) NULL,
            doc JSON NULL,
            status ENUM('new','paid','shipped') NULL,
            big BIGINT UNSIGNED NULL,
            active TINYINT(1) NULL,
            doubled DECIMAL(11,2) AS (total * 2) VIRTUAL,
            touched TIMESTAMP(6) NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP(6)
        )
        """

    /// The details the catalog gives for `orders`, as row editing receives them.
    static func ordersDetails(_ database: String) -> RelationalTableDetails {
        func column(_ name: String, _ position: Int, _ type: String, _ category: RelationalValueCategory, nullable: Bool = true) -> RelationalColumnInfo {
            RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type, category: category), isNullable: nullable)
        }
        var columns = [
            column("id", 1, "int unsigned", .integer, nullable: false), column("name", 2, "varchar(40)", .text),
            column("total", 3, "decimal(10,2)", .decimal, nullable: false), column("weight", 4, "float", .floatingPoint),
            column("created", 5, "datetime(6)", .timestamp), column("data", 6, "varbinary(16)", .binary), column("flags", 7, "bit(8)", .bitString),
            column("doc", 8, "json", .json), column("status", 9, "enum('new','paid','shipped')", .enumeration),
            column("big", 10, "bigint unsigned", .integer), column("active", 11, "tinyint(1)", .integer), column("doubled", 12, "decimal(11,2)", .decimal),
            column("touched", 13, "timestamp(6)", .timestamp),
        ]
        columns[0].identity = .byDefault
        columns[0].isPrimaryKey = true
        columns[2].defaultExpression = "0.00"
        columns[11].computedExpression = "(`total` * 2)"
        return RelationalTableDetails(object: RelationalObject(ref: object(database), kind: .table), columns: columns,
                                      constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"])])
    }

    static func object(_ database: String, _ name: String = "orders") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "", name: name)
    }

    /// The servers to run on: 8.0, and 8.4 when it’s running.
    static var servers: [MySQLLive.Server] {
        MySQLLive.Server.allCases.filter(MySQLLive.isAvailable)
    }

    /// Runs the statements as the table tab does: in one transaction on one connection, each UPDATE and DELETE touching
    /// exactly one row (the read-backs one row too), rolled back when one fails; returns each statement’s results.
    static func save(_ statements: [(sql: String, parameters: [RelationalParameter])], session: any MySQLSession, database: String,
                     kinds: [String]? = nil) async throws -> [[RelationalResult]] {
        let connection = try await session.openConnection(to: database)
        let verbs = MySQLDialect(server: session.server).transactionVerbs
        do {
            _ = try await connection.execute(verbs.begin)
            var results: [[RelationalResult]] = []
            for statement in statements {
                let ran = try await connection.execute(statement.sql, parameters: statement.parameters)
                if !statement.sql.contains("INSERT INTO"), ran.count == 1, let count = ran[0].rowsAffected, count != 1 {
                    throw DatabaseError.invalidWrite(message: "\(statement.sql) touched \(count) rows.")
                }
                results.append(ran)
            }
            _ = try await connection.execute(verbs.commit)
            await connection.close()
            return results
        } catch {
            _ = try? await connection.execute(verbs.rollback)
            await connection.close()
            throw error
        }
    }

    private static func ids(_ result: RelationalResult) -> [String] {
        result.rows.map { result.value("id", in: $0) ?? "" }
    }

    // MARK: Pages

    @Test("Pages ordered by a sort that isn’t unique never overlap, and counts and whole selects run as written: catches LIMIT/OFFSET pages without a tie-breaker")
    func pages() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_pages", on: server) { session, database in
                _ = try await session.execute(Self.createOrders, in: database)
                let values = (1...25).map { "('n\($0)', 5)" }.joined(separator: ", ")
                _ = try await session.execute("INSERT INTO orders (name, total) VALUES " + values, in: database)
                let dialect = MySQLDialect(server: session.server)
                var seen: [String] = []
                for offset in stride(from: 0, to: 30, by: 10) {
                    let query = RelationalTableQuery(object: Self.object(database), orderBy: "total DESC", columns: ["name"])
                    seen += Self.ids(try await session.query(dialect.pageSQL(query, offset: offset, limit: 10, identity: ["id"]), in: database))
                }
                #expect(seen.count == 25 && Set(seen).count == 25, "\(server)")
                let filtered = RelationalTableQuery(object: Self.object(database), whereClause: "WHERE id <= 3 -- the first three", orderBy: "id DESC # newest")
                #expect(try await session.query(dialect.countSQL(filtered), in: database).rows.first?.first == "3")
                #expect(Self.ids(try await session.query(dialect.selectSQL(filtered), in: database)) == ["3", "2", "1"])
                #expect(Self.ids(try await session.query(dialect.pageSQL(filtered, offset: 1, limit: 1, identity: ["id"]), in: database)) == ["2"])
            }
        }
    }

    // MARK: The builder

    @Test("The builder’s conditions find the rows they say, and their text read back finds the same: % and _ as characters, backslashes, JSON, bits and bytes: catches 50% matching 5000")
    func builder() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_builder", on: server) { session, database in
                _ = try await session.execute(Self.createOrders, in: database)
                _ = try await session.execute("""
                    INSERT INTO orders (name, total, weight, created, data, flags, doc, status, big, active) VALUES
                        ('50% off', 10, 1.5, '2024-05-08 10:00:00.123456', 0x0A0B, b'00000101', '{"tags": ["red", "big"], "n": 1}', 'paid', 18446744073709551615, 1),
                        ('5000 off', 20, 2.5, '2023-01-02 00:00:00', 0x0C, b'11110000', '{"tags": ["blue"]}', 'new', 1, 0),
                        ('a_b [x]', 30, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
                        (CONCAT('C:', CHAR(92), 'temp'), 40, NULL, NULL, NULL, NULL, '{"first name": "Pug"}', 'shipped', NULL, NULL)
                    """, in: database)
                let dialect = MySQLDialect(server: session.server)
                let types = Dictionary(Self.ordersDetails(database).columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
                func ids(_ conditions: RelationalCondition..., line: Int = #line) async throws -> [String] {
                    let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: conditions.map(RelationalConditionItem.condition)))
                    let text = builder.whereClause(using: dialect, types: types)
                    let written = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: Self.object(database), whereClause: text,
                                                                                                          orderBy: "id")), in: database))
                    // Read back into rows and written again, it finds the same rows.
                    let again = dialect.whereClause(dialect.readConditions(text), types: types)
                    let reread = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: Self.object(database), whereClause: again,
                                                                                                         orderBy: "id")), in: database))
                    #expect(written == reread, "\(text) → \(again) (line \(line), \(server))")
                    return written
                }
                #expect(try await ids(RelationalCondition(column: "name", op: .contains, values: ["50%"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "name", op: .contains, values: ["_b ["])) == ["3"])
                #expect(try await ids(RelationalCondition(column: "name", op: .contains, values: ["C:\\temp"])) == ["4"])
                #expect(try await ids(RelationalCondition(column: "name", values: ["C:\\temp"])) == ["4"])
                #expect(try await ids(RelationalCondition(column: "name", op: .startsWith, values: ["50"])) == ["1", "2"])
                #expect(try await ids(RelationalCondition(column: "active", op: .isTrue)) == ["1"])
                #expect(try await ids(RelationalCondition(column: "active", op: .isFalse)) == ["2"])
                #expect(try await ids(RelationalCondition(column: "created", op: .startsWith, values: ["2024-05-08"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "data", values: ["0x0A0B"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "data", op: .startsWith, values: ["0x0C"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "flags", values: ["00000101"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "flags", op: .startsWith, values: ["1111"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "doc", op: .containsValue, values: ["{\"tags\": [\"red\"]}"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "doc", op: .hasKey, values: ["first name"])) == ["4"])
                #expect(try await ids(RelationalCondition(column: "doc", values: ["{\"tags\":[\"blue\"]}"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "big", op: .greater, values: ["18446744073709551614"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "status", op: .isIn, values: ["new", "shipped"])) == ["2", "4"])
                #expect(try await ids(RelationalCondition(column: "total", op: .between, values: ["15", "30"]),
                                      RelationalCondition(column: "id", op: .notIn, values: ["3"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "name", op: .matchesRegex, values: ["^[0-9]+%"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "name", op: .matchesRegexIgnoringCase, values: ["^C:"])) == ["4"])
                #expect(try await ids(RelationalCondition(column: "created", op: .isNull)) == ["3", "4"])
                #expect(try await ids(RelationalCondition(column: "weight", op: .greaterOrEqual, values: ["2.5"])) == ["2"])
                let sorted = dialect.orderByClause([RelationalSortColumn(column: "weight", nullsFirst: false), RelationalSortColumn(column: "id", ascending: false)])
                let order = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: Self.object(database), orderBy: sorted)), in: database))
                #expect(order == ["1", "2", "4", "3"], "\(server)")
            }
        }
    }

    // MARK: Row changes

    @Test("Edits by key save as the table tab sends them, each read back as stored, with every kind of value converted exactly: catches 0x… stored as characters and a big key compared as a double")
    func rowChangesByKey() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_rows", on: server) { session, database in
                _ = try await session.execute(Self.createOrders, in: database)
                _ = try await session.execute("INSERT INTO orders (name, total) VALUES ('a', 1), ('b', 2)", in: database)
                let dialect = MySQLDialect(server: session.server)
                let details = Self.ordersDetails(database)
                let key = RelationalRowChanges.RowKey(values: ["id": "1"])
                let edits: [String: String?] = ["name": "Pug", "total": "12.50", "weight": "1.1", "created": "2024-05-08 10:00:00.123456", "data": "0x0A0B",
                                                "flags": "00000101", "doc": "{\"b\": 2, \"a\": [1, 2]}", "status": "paid", "big": "18446744073709551615",
                                                "active": "true"]
                let statements = try dialect.rowChangeStatements(RelationalRowChanges(updates: [key: edits]), table: details, literals: false)
                let results = try await Self.save(statements, session: session, database: database)
                // The UPDATE matched one row, and the read-back returned it as stored, ON UPDATE column and all.
                #expect(results.count == 2 && results[0].first?.rowsAffected == 1)
                let stored = try #require(results.last?.last)
                #expect(stored.rows.count == 1 && stored.value("name", in: stored.rows[0]) == "Pug" && stored.value("doubled", in: stored.rows[0]) == "25.00")
                #expect(stored.value("touched", in: stored.rows[0]) != nil)
                let check = try await session.query("""
                    SELECT name, total, HEX(data), BIN(flags), JSON_EXTRACT(doc, '$.a[1]'), status, big, active, created, weight = CAST('1.1' AS FLOAT)
                    FROM orders WHERE id = 1
                    """, in: database)
                #expect(check.rows.first == ["Pug", "12.50", "0A0B", "101", "2", "paid", "18446744073709551615", "1", "2024-05-08 10:00:00.123456", "1"], "\(server)")
                // An insert leaves the key and the defaults to the server and reads the new row back, key and all.
                let insert = try dialect.rowChangeStatements(RelationalRowChanges(inserts: [["name": "new", "id": nil]], insertDefaults: [["total"]]),
                                                             table: details, literals: false)
                let inserted = try #require(try await Self.save(insert, session: session, database: database).last?.last)
                #expect(inserted.rows.count == 1 && inserted.value("id", in: inserted.rows[0]) == "3" && inserted.value("total", in: inserted.rows[0]) == "0.00")
                // Changing the key reads the row back by its new key; deleting finds it by that.
                let rekey = try dialect.rowChangeStatements(RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "2"]): ["id": "20"]]),
                                                            table: details, literals: false)
                let moved = try #require(try await Self.save(rekey, session: session, database: database).last?.last)
                #expect(moved.rows.count == 1 && moved.value("id", in: moved.rows[0]) == "20")
                let delete = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [RelationalRowChanges.RowKey(values: ["id": "20"])]), table: details,
                                                             literals: false)
                _ = try await Self.save(delete, session: session, database: database)
                #expect(try await session.query("SELECT COUNT(*) FROM orders", in: database).rows.first?.first == "2")
                // A row that isn’t there touches nothing, and nothing is saved.
                let missing = try dialect.rowChangeStatements(RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": "99"]): ["name": "x"]]),
                                                              table: details, literals: false)
                await #expect(throws: (any Error).self) { try await Self.save(missing, session: session, database: database) }
            }
        }
    }

    @Test("A table without a key changes one of several rows that are alike, finds text exactly, floats and JSON by value, and its previews run too: catches LIMIT 1 changing the row that only looks alike")
    func rowChangesWithoutKey() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_keyless", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE logs (msg VARCHAR(20) NULL, n INT NULL, w FLOAT NULL, doc JSON NULL, pad VARCHAR(5) NULL)", in: database)
                _ = try await session.execute("""
                    INSERT INTO logs VALUES ('a', 1, 1.1, '{"x": 1, "y": 2}', 'p '), ('a', 1, 1.1, '{"x": 1, "y": 2}', 'p '), ('A', 1, 1.1, '{"x": 1, "y": 2}', 'p '),
                        ('b', NULL, NULL, NULL, 'p')
                    """, in: database)
                let dialect = MySQLDialect(server: session.server)
                let columns = [("msg", "varchar(20)", RelationalValueCategory.text), ("n", "int", .integer), ("w", "float", .floatingPoint), ("doc", "json", .json),
                               ("pad", "varchar(5)", .text)]
                let details = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "logs"), kind: .table),
                                                     columns: columns.enumerated().map { index, column in
                                                         RelationalColumnInfo(name: column.0, position: index + 1, type: RelationalColumnType(name: column.1, category: column.2))
                                                     })
                // The JSON as read is written another way (key order, spaces): it’s found by value.
                let alike = RelationalRowChanges.RowKey(values: ["msg": "a", "n": "1", "w": "1.1", "doc": "{\"y\": 2, \"x\": 1}", "pad": "p "])
                let delete = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [alike]), table: details, literals: false)
                let deleted = try await Self.save(delete, session: session, database: database)
                #expect(deleted.first?.first?.rowsAffected == 1, "\(server)")
                #expect(try await session.query("SELECT COUNT(*) FROM logs WHERE BINARY msg = 'a'", in: database).rows.first?.first == "1")
                #expect(try await session.query("SELECT COUNT(*) FROM logs WHERE BINARY msg = 'A'", in: database).rows.first?.first == "1")
                // “p” without its trailing space isn’t “p ”: the row with NULLs is found by IS NULL and its exact text.
                let nulls = RelationalRowChanges.RowKey(values: ["msg": "b", "n": nil, "w": nil, "doc": nil, "pad": "p"])
                let update = try dialect.rowChangeStatements(RelationalRowChanges(updates: [nulls: ["n": "5"]]), table: details, literals: true)
                let updated = try await Self.save(update, session: session, database: database)
                #expect(updated.first?.first?.rowsAffected == 1)
                #expect(try await session.query("SELECT n FROM logs WHERE msg = 'b'", in: database).rows.first?.first == "5")
                // A FLOAT with more digits than the text protocol writes is found by the text the grid shows.
                _ = try await session.execute("INSERT INTO logs VALUES ('f', 7, 1234567, NULL, 'p')", in: database)
                let shown = try await session.query("SELECT w FROM logs WHERE msg = 'f'", in: database).rows.first?.first ?? nil
                let float = RelationalRowChanges.RowKey(values: ["msg": "f", "n": "7", "w": shown, "doc": nil, "pad": "p"])
                let floatDelete = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [float]), table: details, literals: false)
                #expect(try await Self.save(floatDelete, session: session, database: database).first?.first?.rowsAffected == 1, "\(server): \(shown ?? "NULL")")
                // A row someone changed since it was read isn’t found, and nothing is saved.
                let stale = RelationalRowChanges.RowKey(values: ["msg": "a", "n": "2", "w": "1.1", "doc": "{\"x\": 1, \"y\": 2}", "pad": "p "])
                let changed = try dialect.rowChangeStatements(RelationalRowChanges(updates: [stale: ["n": "9"]]), table: details, literals: false)
                await #expect(throws: (any Error).self) { try await Self.save(changed, session: session, database: database) }
            }
        }
    }

    @Test("INSERT statements copy rows exactly, whatever the session’s sql_mode: quotes, backslashes, bytes, bits and NULLs: catches a copy that changes a value")
    func insertStatements() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_inserts", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE copies (id INT, name VARCHAR(40), data VARBINARY(8), flags BIT(4), price DECIMAL(20,6), doc JSON)", in: database)
                let dialect = MySQLDialect(server: session.server)
                let columns = [RelationalColumn(name: "id", type: RelationalColumnType(name: "int", category: .integer)),
                               RelationalColumn(name: "name", type: RelationalColumnType(name: "varchar(40)", category: .text)),
                               RelationalColumn(name: "data", type: RelationalColumnType(name: "varbinary(8)", category: .binary)),
                               RelationalColumn(name: "flags", type: RelationalColumnType(name: "bit(4)", category: .bitString)),
                               RelationalColumn(name: "price", type: RelationalColumnType(name: "decimal(20,6)", category: .decimal)),
                               RelationalColumn(name: "doc", type: RelationalColumnType(name: "json", category: .json))]
                let rows: [RelationalRow] = [["1", "it's C:\\temp", "0x00FF", "1010", "12345678901234.123456", "{\"a\": \"\\\\\"}"],
                                             ["2", "Grüße 🐶", "0x", "0", "-0.000001", nil], ["3", nil, nil, nil, nil, "[1, 2]"]]
                let connection = try await session.openConnection(to: database)
                // Under NO_BACKSLASH_ESCAPES as well as without it.
                for mode in ["", "NO_BACKSLASH_ESCAPES"] {
                    _ = try await connection.execute("SET SESSION sql_mode = CONCAT(@@GLOBAL.sql_mode, IF('\(mode)' = '', '', ',\(mode)'))")
                    _ = try await connection.execute("DELETE FROM copies")
                    for statement in dialect.insertStatements(into: Self.object(database, "copies"), columns: columns, rows: rows, rowsPerStatement: 2) {
                        _ = try await connection.execute(statement)
                    }
                    let back = try await connection.query("SELECT id, name, HEX(data), BIN(flags), price, doc FROM copies ORDER BY id")
                    #expect(back.rows == [["1", "it's C:\\temp", "00FF", "1010", "12345678901234.123456", "{\"a\": \"\\\\\"}"],
                                          ["2", "Grüße 🐶", "", "0", "-0.000001", nil], ["3", nil, nil, nil, nil, "[1, 2]"]], "\(server) \(mode)")
                }
                await connection.close()
            }
        }
    }
}
