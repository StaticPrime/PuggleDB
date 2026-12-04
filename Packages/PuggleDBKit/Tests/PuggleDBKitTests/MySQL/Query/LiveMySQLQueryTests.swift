import Foundation
import Testing
@testable import PuggleDBKit

/// The query writers’ MySQL run against every live server the run started, each test in a scratch database of its own:
/// pages that never overlap, the builder’s conditions finding the rows they say both written and read back, row changes
/// by key and by the whole row, and INSERTs that copy rows exactly.
@Suite("Live: MySQL query writing", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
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

    /// The servers to run on: every one the run started.
    static var servers: [MySQLLive.Server] { MySQLLive.servers }

    /// Runs the statements as the table tab does: in one transaction on one connection, each UPDATE and DELETE touching
    /// exactly one row (the read-backs one row too), rolled back when one fails; returns each statement’s results.
    static func save(_ statements: [(sql: String, parameters: [RelationalParameter])], session: any MySQLSession, database: String,
                     options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> [[RelationalResult]] {
        let connection = try await session.openConnection(to: database)
        let verbs = MySQLDialect(server: session.server).transactionVerbs
        do {
            _ = try await connection.execute(verbs.begin)
            var results: [[RelationalResult]] = []
            for statement in statements {
                let ran = try await connection.execute(statement.sql, parameters: statement.parameters, options: options)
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
                let types = RelationalColumnTypes(Self.ordersDetails(database).columns.map { ($0.name, $0.type) })
                func ids(_ conditions: RelationalCondition..., line: Int = #line) async throws -> [String] {
                    let builder = RelationalQueryBuilder(root: RelationalConditionGroup(items: conditions.map(RelationalConditionItem.condition)))
                    let text = builder.whereClause(using: dialect, types: types)
                    let written = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: Self.object(database), whereClause: text,
                                                                                                          orderBy: "id")), in: database))
                    // Read back into rows (by the columns’ types, as a table tab reads its filter bar) and written again, it
                    // finds the same rows.
                    let again = dialect.whereClause(dialect.readConditions(text, types: types), types: types)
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
                // Patterns on bytes match their HEX() digits, the 0x before them matched by PuggleDB.
                #expect(try await ids(RelationalCondition(column: "data", op: .contains, values: ["0A"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "data", op: .endsWith, values: ["0B"])) == ["1"])
                #expect(try await ids(RelationalCondition(column: "data", op: .contains, values: ["x0C"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "data", op: .like, values: ["0x0_"])) == ["2"])
                #expect(try await ids(RelationalCondition(column: "data", op: .notLike, values: ["%0B"])) == ["2"])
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

    @Test("Filter by Selection on a spatial value finds its row, and its text read back finds the same: points with and without an SRID, a latitude-first one, every digit of a double, a shape: catches a geometry compared with its text, which finds nothing")
    func spatialSelection() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("spatial_filter", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE places (id INT NOT NULL PRIMARY KEY, place GEOMETRY NULL)", in: database)
                _ = try await session.execute("""
                    INSERT INTO places VALUES
                        (1, ST_GeomFromText('POINT(1 2)')), (2, ST_GeomFromText('POINT(1 2)', 3857)), (3, ST_GeomFromText('POINT(10 20)', 4326)),
                        (4, ST_GeomFromText('POINT(20 10)', 4326)), (5, POINT(0.1e0 + 0.2e0, 1/3e0)), (6, POINT(1e20, -0e0)),
                        (7, ST_GeomFromText('POLYGON((0 0,4 0,4 4,0 0))', 4326)), (8, NULL)
                    """, in: database)
                let dialect = MySQLDialect(server: session.server)
                let types = ["place": RelationalColumnType(name: "geometry", category: .spatial)]
                let table = Self.object(database, "places")
                func ids(_ condition: RelationalCondition) async throws -> [String] {
                    let text = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
                    let written = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: table, whereClause: text, orderBy: "id")), in: database))
                    // The filter bar’s text, read back into rows and written again, finds the same rows.
                    let again = dialect.whereClause(dialect.readConditions(text), types: types)
                    let reread = Self.ids(try await session.query(dialect.selectSQL(RelationalTableQuery(object: table, whereClause: again, orderBy: "id")), in: database))
                    #expect(written == reread, "\(text) → \(again) (\(server))")
                    return written
                }
                let all = try await session.query("SELECT id, place FROM places ORDER BY id", in: database)
                var shown: [String] = []
                for row in all.rows {
                    guard let id = all.value("id", in: row), let value = all.value("place", in: row) else { continue }
                    shown.append(value)
                    #expect(try await ids(RelationalCondition(column: "place", values: [value])) == [id], "\(value) (\(server))")
                }
                #expect(shown.count == 7, "\(shown) (\(server))")
                #expect(try await ids(RelationalCondition(column: "place", op: .notEquals, values: ["POINT(1 2)"])) == ["2", "3", "4", "5", "6", "7"], "\(server)")
                #expect(try await ids(RelationalCondition(column: "place", op: .isIn, values: ["SRID=3857;POINT(1 2)", "SRID=4326;POINT(20 10)"])) == ["2", "4"], "\(server)")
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
                let edits: [ScalarName: String?] = ["name": "Pug", "total": "12.50", "weight": "1.1", "created": "2024-05-08 10:00:00.123456", "data": "0x0A0B",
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

    @Test("A new row of a MyISAM table that numbers its rows within a group (PRIMARY KEY (grp, id)) reads back as itself, not as another group’s row with the same number: catches a read-back by LAST_INSERT_ID() alone")
    func insertReadBackInAGroup() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_grouped", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE grouped (grp VARCHAR(4) NOT NULL, id INT NOT NULL AUTO_INCREMENT, name VARCHAR(10) NULL, "
                                              + "PRIMARY KEY (grp, id)) ENGINE=MyISAM", in: database)
                _ = try await session.execute("INSERT INTO grouped (grp, name) VALUES ('a', 'first')", in: database)
                var columns = [RelationalColumnInfo(name: "grp", position: 1, type: RelationalColumnType(name: "varchar(4)", category: .text), isNullable: false),
                               RelationalColumnInfo(name: "id", position: 2, type: RelationalColumnType(name: "int", category: .integer), isNullable: false),
                               RelationalColumnInfo(name: "name", position: 3, type: RelationalColumnType(name: "varchar(10)", category: .text), isNullable: true)]
                columns[0].isPrimaryKey = true
                columns[1].isPrimaryKey = true
                columns[1].identity = .byDefault
                let details = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "grouped"), kind: .table), columns: columns,
                                                     constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["grp", "id"])])
                let insert = try MySQLDialect(server: session.server).rowChangeStatements(RelationalRowChanges(inserts: [["grp": "b", "name": "second"]]),
                                                                                           table: details, literals: false)
                let inserted = try #require(try await Self.save(insert, session: session, database: database).last?.last)
                // MyISAM numbered it 1 within b, as a’s row is numbered within a.
                #expect(inserted.rows.count == 1 && inserted.value("grp", in: inserted.rows[0]) == "b" && inserted.value("id", in: inserted.rows[0]) == "1"
                        && inserted.value("name", in: inserted.rows[0]) == "second", "\(server): \(inserted.rows)")
            }
        }
    }

    @Test("A TIMESTAMP key at a time the session’s zone shows twice finds only one of its two moments, so PuggleDB won’t change that row, and changes the row an hour later as before: catches an edit that lands on the other row of that hour")
    func timestampKeyInARepeatedHour() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("repeated_hour", on: server) { session, database in
                _ = try await session.execute("CREATE TABLE stamps (ts TIMESTAMP NOT NULL PRIMARY KEY, note VARCHAR(10) NOT NULL)", in: database)
                var columns = [RelationalColumnInfo(name: "ts", position: 1, type: RelationalColumnType(name: "timestamp", category: .timestamp), isNullable: false),
                               RelationalColumnInfo(name: "note", position: 2, type: RelationalColumnType(name: "varchar(10)", category: .text), isNullable: false)]
                columns[0].isPrimaryKey = true
                let details = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "stamps"), kind: .table), columns: columns,
                                                     constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["ts"])])
                var info = session.server
                info.timeZone = "America/New_York"
                let dialect = MySQLDialect(server: info)
                let connection = try await session.openConnection(to: database)
                do {
                    _ = try await connection.execute("SET time_zone = '+00:00'")
                    _ = try await connection.execute("INSERT INTO stamps VALUES ('2026-11-01 05:30:00', 'first'), ('2026-11-01 06:30:00', 'second'), "
                        + "('2026-11-01 07:30:00', 'later')")
                    // New York’s clocks go back from 2:00 to 1:00 that night: 5:30 and 6:30 UTC are both 1:30 there.
                    _ = try await connection.execute("SET time_zone = 'America/New_York'")
                    let shown = try await connection.execute("SELECT note, CAST(ts AS CHAR) FROM stamps ORDER BY note").last
                    #expect(shown?.rows == [["first", "2026-11-01 01:30:00"], ["later", "2026-11-01 02:30:00"], ["second", "2026-11-01 01:30:00"]], "\(server)")
                    let found = try await connection.execute("SELECT note FROM stamps WHERE ts = '2026-11-01 01:30:00'").last
                    #expect(found?.rows.count == 1, "\(server): the key finds \(found?.rows ?? [])")
                    let repeated = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["ts": "2026-11-01 01:30:00"]): ["note": "changed"]])
                    #expect(throws: DatabaseError.self) { try dialect.rowChangeStatements(repeated, table: details, literals: false) }
                    let later = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["ts": "2026-11-01 02:30:00"]): ["note": "changed"]])
                    _ = try await connection.execute("START TRANSACTION")
                    var touched: [Int?] = []
                    for statement in try dialect.rowChangeStatements(later, table: details, literals: false) {
                        touched.append(try await connection.execute(statement.sql, parameters: statement.parameters).first?.rowsAffected)
                    }
                    _ = try await connection.execute("COMMIT")
                    #expect(touched.first == 1, "\(server)")
                    let after = try await connection.execute("SELECT note FROM stamps ORDER BY ts").last
                    #expect(after?.rows == [["first"], ["second"], ["changed"]], "\(server)")
                } catch {
                    await connection.close()
                    throw error
                }
                await connection.close()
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
                // A FLOAT with more digits than the text protocol writes is found by the text the grid shows, not by a near one’s.
                _ = try await session.execute("INSERT INTO logs VALUES ('f', 7, 1234567, NULL, 'p'), ('f', 7, 1234570, NULL, 'p')", in: database)
                let shown = try await session.execute("SELECT w FROM logs WHERE msg = 'f' ORDER BY w LIMIT 1", parameters: [], in: database,
                                                      options: RelationalExecuteOptions(exactNumbers: true)).last?.rows.first?.first ?? nil
                let float = RelationalRowChanges.RowKey(values: ["msg": "f", "n": "7", "w": shown, "doc": nil, "pad": "p"])
                let floatDelete = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [float]), table: details, literals: false)
                #expect(try await Self.save(floatDelete, session: session, database: database).first?.first?.rowsAffected == 1, "\(server): \(shown ?? "NULL")")
                #expect(try await session.query("SELECT w + 0e0 FROM logs WHERE msg = 'f'", in: database).rows == [["1234570"]], "\(server)")
                // A row someone changed since it was read isn’t found, and nothing is saved.
                let stale = RelationalRowChanges.RowKey(values: ["msg": "a", "n": "2", "w": "1.1", "doc": "{\"x\": 1, \"y\": 2}", "pad": "p "])
                let changed = try dialect.rowChangeStatements(RelationalRowChanges(updates: [stale: ["n": "9"]]), table: details, literals: false)
                await #expect(throws: (any Error).self) { try await Self.save(changed, session: session, database: database) }
            }
        }
    }

    @Test("The statements for servers before 8.0.17 find the same rows: a DOUBLE’s and a FLOAT’s every digit, and text exactly (letters, accents, trailing spaces, character sets): catches a form those servers take that finds another row")
    func olderForms() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_older", on: server) { session, database in
                let dialect = MySQLDialect(server: MySQLServerInfo(versionString: "8.0.16"))
                _ = try await session.execute("CREATE TABLE numbers (d DOUBLE NOT NULL, f FLOAT NOT NULL, note VARCHAR(10), PRIMARY KEY (d, f))", in: database)
                _ = try await session.execute("INSERT INTO numbers VALUES (0.1, 1.1, 'a'), (0.30000000000000004, 1234567, 'b'), (0.3, 1234570, 'c'), (1e-300, 3.4028234e38, 'd')",
                                              in: database)
                func column(_ name: String, _ position: Int, _ type: String, _ category: RelationalValueCategory, key: Bool = false) -> RelationalColumnInfo {
                    RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type, category: category), isNullable: !key, isPrimaryKey: key)
                }
                let numbers = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "numbers"), kind: .table),
                                                     columns: [column("d", 1, "double", .floatingPoint, key: true), column("f", 2, "float", .floatingPoint, key: true),
                                                               column("note", 3, "varchar(10)", .text)],
                                                     constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["d", "f"])])
                for (d, f) in [("0.1", "1.1"), ("0.30000000000000004", "1234567"), ("1e-300", "3.4028234e38")] {
                    for literals in [false, true] {
                        let change = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["d": d, "f": f]): ["note": literals ? "literal" : "sent"]])
                        let saved = try await Self.save(try dialect.rowChangeStatements(change, table: numbers, literals: literals), session: session, database: database)
                        #expect(saved.first?.first?.rowsAffected == 1 && saved.last?.last?.rows.count == 1, "\(server): \(d), \(f)")
                    }
                }
                #expect(try await session.query("SELECT note FROM numbers WHERE f = 1234570", in: database).rows == [["c"]], "\(server)")

                _ = try await session.execute("CREATE TABLE words (w VARCHAR(20) CHARACTER SET latin1 NULL, u VARCHAR(20) NULL, e ENUM('a','b') NULL)", in: database)
                _ = try await session.execute("INSERT INTO words VALUES ('Crème', 'p ', 'a'), ('creme', 'p ', 'a'), ('Creme', 'p', 'a'), ('Crème', 'p', 'b')", in: database)
                let words = RelationalTableDetails(object: RelationalObject(ref: Self.object(database, "words"), kind: .table),
                                                   columns: [column("w", 1, "varchar(20)", .text), column("u", 2, "varchar(20)", .text), column("e", 3, "enum('a','b')", .enumeration)])
                for (literals, values) in [(false, ["w": "Crème", "u": "p ", "e": "a"]), (true, ["w": "creme", "u": "p ", "e": "a"])] {
                    let key = RelationalRowChanges.RowKey(values: Dictionary(uniqueKeysWithValues: values.map { (ScalarName($0.key), Optional($0.value)) }))
                    let statements = try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key]), table: words, literals: literals)
                    #expect(try await Self.save(statements, session: session, database: database).first?.first?.rowsAffected == 1, "\(server): \(values)")
                }
                #expect(try await session.query("SELECT w, u FROM words ORDER BY u, e", in: database).rows == [["Creme", "p"], ["Crème", "p"]], "\(server)")
            }
        }
    }

    @Test("A table, its columns and its values with quotes, backticks, backslashes and wildcards beside combining marks open, filter and change as any other, in either backslash mode: catches a name or a value that runs as SQL")
    func awkwardNamesAndValues() async throws {
        for server in Self.servers {
            try await MySQLLive.withScratchDatabase("query_awkward", on: server) { session, database in
                // The last scalar joins the one after it, as a combining mark joins the one before it.
                let joiners = [("", "\u{0301}"), ("", "\u{FE0F}"), ("", "\u{200C}"), ("\u{0600}", "")]
                let name = "x`" + joiners[0].1 + " WHERE 1=0 UNION SELECT 1#"
                let column = "c`" + joiners[0].1 + "`, (SELECT 1)#"
                let table = Self.object(database, name)
                let connection = try await session.openConnection(to: database)
                do {
                    _ = try await connection.execute("CREATE TABLE \(MySQLQuoting.name(name)) (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, \(MySQLQuoting.name(column)) VARCHAR(80) "
                        + "CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_bin NULL, doc JSON NULL)")
                    var values: [String] = []
                    for (before, after) in joiners {
                        for mark in ["'", "\\", "%", "_", "!", "`", "\""] { values.append("x" + before + mark + after + ", y); DROP TABLE t; -- ") }
                        values += [before + "'" + after, before + "\\" + after, "50" + before + "%" + after, after + before + "z"]
                    }
                    let columns = [RelationalColumn(name: "id", type: RelationalColumnType(name: "int", category: .integer)),
                                   RelationalColumn(name: column, type: RelationalColumnType(name: "varchar(80)", category: .text))]
                    let types = [column: columns[1].type, "doc": RelationalColumnType(name: "json", category: .json)]
                    let text = MySQLQuoting.name(column)
                    for mode in ["", "NO_BACKSLASH_ESCAPES"] {
                        _ = try await connection.execute("SET SESSION sql_mode = CONCAT(@@GLOBAL.sql_mode, IF('\(mode)' = '', '', ',\(mode)'))")
                        _ = try await connection.execute("TRUNCATE TABLE \(MySQLQuoting.name(name))")
                        let dialect = MySQLDialect(server: MySQLServerInfo(versionString: session.server.versionString, sqlMode: mode))
                        let rows: [RelationalRow] = values.enumerated().map { [String($0.offset + 1), $0.element] }
                        for statement in dialect.insertStatements(into: table, columns: columns, rows: rows, rowsPerStatement: 7) { _ = try await connection.execute(statement) }
                        let page = try await connection.query(dialect.pageSQL(RelationalTableQuery(object: table, columns: ["id", text]), offset: 0, limit: 100, identity: ["id"]))
                        #expect(page.rows.map { $0[1].map { Array($0.unicodeScalars) } } == values.map { Array($0.unicodeScalars) }, "\(server) \(mode)")
                        // Each value is found by the conditions on it, as written and as read back and written again.
                        for (index, value) in values.enumerated() {
                            for op in [RelationalConditionOperator.equals, .contains, .startsWith, .endsWith] {
                                let written = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: column, op: op, values: [value]))]), types: types)
                                let again = dialect.whereClause(dialect.readConditions(written), types: types)
                                let found = try await connection.query(dialect.selectSQL(RelationalTableQuery(object: table, whereClause: written, columns: ["id"])))
                                #expect(written == again && found.rows.contains([String(index + 1)]), "\(server) \(mode): \(written)")
                                if op == .equals { #expect(found.rows == [[String(index + 1)]], "\(server) \(mode): \(written)") }
                            }
                        }
                        let details = RelationalTableDetails(
                            object: RelationalObject(ref: table, kind: .table),
                            columns: [RelationalColumnInfo(name: "id", position: 1, type: columns[0].type, isNullable: false, identity: .byDefault, isPrimaryKey: true),
                                      RelationalColumnInfo(name: column, position: 2, type: columns[1].type)],
                            constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"])])
                        // Changed by key, each value written by a parameter and as the preview’s literal.
                        for (index, value) in values.reversed().enumerated() {
                            let change = RelationalRowChanges(updates: [RelationalRowChanges.RowKey(values: ["id": String(index + 1)]): [ScalarName(column): value]])
                            for statement in try dialect.rowChangeStatements(change, table: details, literals: index % 2 == 0) {
                                _ = try await connection.execute(statement.sql, parameters: statement.parameters)
                            }
                        }
                        let changed = try await connection.query("SELECT \(text) FROM \(MySQLQuoting.name(name)) ORDER BY id")
                        #expect(changed.rows.map { $0[0].map { Array($0.unicodeScalars) } } == values.reversed().map { Array($0.unicodeScalars) }, "\(server) \(mode)")
                        // Without its key, by every value, the statement’s note naming the table.
                        var keyless = details
                        keyless.constraints = []
                        keyless.columns[0].isPrimaryKey = false
                        keyless.columns[0].identity = .none
                        let key = RelationalRowChanges.RowKey(values: ["id": "1", ScalarName(column): values.last])
                        for statement in try dialect.rowChangeStatements(RelationalRowChanges(deletes: [key]), table: keyless, literals: true) {
                            #expect(try await connection.execute(statement.sql).first?.rowsAffected == 1, "\(server) \(mode): \(statement.sql)")
                        }
                        // A JSON key with the same marks is found by has key.
                        let member = "a\"" + joiners[0].1 + "b\\" + joiners[0].1
                        _ = try await connection.execute("UPDATE \(MySQLQuoting.name(name)) SET doc = JSON_OBJECT(\(MySQLQuoting.string(member, backslashEscapes: mode.isEmpty)), 1) WHERE id = 2")
                        let hasKey = dialect.whereClause(RelationalConditionGroup(items: [.condition(RelationalCondition(column: "doc", op: .hasKey, values: [member]))]), types: types)
                        #expect(try await connection.query(dialect.selectSQL(RelationalTableQuery(object: table, whereClause: hasKey, columns: ["id"]))).rows == [["2"]], "\(server) \(mode): \(hasKey)")
                    }
                } catch {
                    await connection.close()
                    throw error
                }
                await connection.close()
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
