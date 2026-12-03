import Foundation
import Testing
@testable import PuggleDBKit

/// FLOAT values with every digit on every live server the run started: read through `exactNumbers` as grids, consoles and
/// exports read them, found by their keys and by filters, written back, and scripted.
@Suite("Live: MySQL FLOAT values", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLFloatTests {
    static let exact = RelationalExecuteOptions(exactNumbers: true)

    static var servers: [MySQLLive.Server] { MySQLLive.servers }

    /// FLOATs as SQL writes them, and the text each reads as: the shortest digits the server reads back as it.
    static let values: [(sql: String, text: String)] = [
        ("1.1", "1.1"), ("1.1000001", "1.1000001"), ("1234567", "1234567"), ("1234570", "1234570"), ("0.0000001", "0.0000001"), ("3.14159265358979", "3.1415927"),
        ("16777217", "16777216"), ("123456789", "123456790"), ("-1.1", "-1.1"), ("3.4028234e38", "3.4028234e38"), ("-3.4028234e38", "-3.4028234e38"),
        ("1.17549435e-38", "1.1754944e-38"), ("1e-45", "1e-45"), ("7.0385307e-26", "7.0385307e-26"), ("7.0385313e-26", "7.0385313e-26"), ("0", "0"),
        ("1e20", "1e20"), ("1e15", "1e15"), ("100", "100"), ("0.33333334", "0.33333334"), ("12345.678", "12345.678"), ("0.1", "0.1"), ("2.5", "2.5"),
    ]

    static func object(_ database: String, _ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }

    /// A query’s rows, read with every digit.
    static func rows(_ sql: String, _ session: any MySQLSession, _ database: String) async throws -> [RelationalRow] {
        try await session.execute(sql, parameters: [], in: database, options: exact).last?.rows ?? []
    }

    static func makeValues(_ session: any MySQLSession, _ database: String) async throws {
        _ = try await session.execute("CREATE TABLE floats (f FLOAT NOT NULL PRIMARY KEY, note VARCHAR(30) NULL)", in: database)
        _ = try await session.execute("INSERT INTO floats VALUES " + values.map { "(\($0.sql), 'row \($0.text)')" }.joined(separator: ", "), in: database)
    }

    // MARK: Reading

    @Test("Every FLOAT reads as the digits that are it, where a plain run rounds it to 6, with the same columns, and every other value as before: catches 1234567 read as 1234570, or a type the binary rows read another way",
          arguments: MySQLLive.Server.allCases)
    func reading(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_read", on: server) { session, database in
            try await Self.makeValues(session, database)
            for row in try await Self.rows("SELECT f, note, f + 0e0 FROM floats", session, database) {
                let text = try #require(row[0])
                #expect(row[1] == "row \(text)", "\(server)")
                // The server’s own DOUBLE of it is the FLOAT the text reads back as.
                #expect(row[2].flatMap(Double.init).map { Float($0) } == Double(text).map { Float($0) }, "\(server): \(text)")
            }
            let plain = try await session.query("SELECT f FROM floats WHERE f = 1234567", in: database)
            #expect(plain.rows == [["1234570"]], "\(server): the text protocol rounds")
            let table = """
                SELECT id, f, u, z, m, d, name, amount, at, bits, doc, place, kind, big, bytes, span, yr FROM mixed
                """
            _ = try await session.execute("""
                CREATE TABLE mixed (id INT PRIMARY KEY, f FLOAT, u FLOAT UNSIGNED, z FLOAT ZEROFILL, m FLOAT(7,4), d DOUBLE, name VARCHAR(20), amount DECIMAL(20,6),
                    at DATETIME(3), bits BIT(6), doc JSON, place POINT, kind ENUM('a','b'), big BIGINT UNSIGNED, bytes VARBINARY(8), span TIME(2), yr YEAR)
                """, in: database)
            _ = try await session.execute("""
                INSERT INTO mixed VALUES (1, 1234567, 16777217, 1.1, 123.4567, 0.1e0 + 0.2e0, 'Größe', 12.5, '2026-12-02 10:20:30.125', b'000101', '{"a": [1, 2.5]}',
                    ST_GeomFromText('POINT(1 2)'), 'b', 18446744073709551615, 0x00FF, '-12:34:56.5', 2026),
                    (2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
                """, in: database)
            let text = try await session.query(table, in: database)
            let whole = try #require(try await session.execute(table, parameters: [], in: database, options: Self.exact).last)
            #expect(whole.columns == text.columns, "\(server): the same names, types and origins")
            #expect(whole.columns.map(\.type.name).prefix(6) == ["int", "float", "float unsigned", "float unsigned zerofill", "float(7,4)", "double"])
            #expect(whole.rows[0][1] == "1234567" && whole.rows[0][2] == "16777216" && whole.rows[0][3] == "0000000001.1" && whole.rows[0][4] == "123.4567")
            #expect(whole.rows[1].dropFirst().allSatisfy { $0 == nil })
            #expect(Array(whole.rows[0].dropFirst(3)) == Array(text.rows[0].dropFirst(3)), "\(server): everything else as it was")
            #expect(whole.summary == text.summary && whole.rowsAffected == 2)
        }
    }

    @Test("FLOATs of any bits written as their text come back as the same FLOAT and the same text, and a DOUBLE, FLOAT(M,D) or DOUBLE(M,D) beside them reads as the server writes it: catches a digit too few, or digits the server reads as another FLOAT",
          arguments: MySQLLive.Server.allCases)
    func anyFloat(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_any", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE floats (id INT PRIMARY KEY, f FLOAT NOT NULL, s FLOAT NOT NULL, d DOUBLE NOT NULL, m FLOAT(12,3) NOT NULL, n DOUBLE(20,4) NOT NULL)",
                                          in: database)
            var floats: [Float] = []
            var doubles: [Double] = []
            while floats.count < 2_000 {
                let float = Float(bitPattern: UInt32.random(in: .min ... .max))
                let double = Double(bitPattern: UInt64.random(in: .min ... .max))
                if float.isFinite { floats.append(float) }
                if double.isFinite, doubles.count < 2_000 { doubles.append(double) }
            }
            while doubles.count < 2_000 { doubles.append(Double.random(in: -1e6...1e6)) }
            let texts = floats.map(MySQLNumberText.floatText)
            // As a bare number and as a string, the two ways PuggleDB writes one.
            for start in stride(from: 0, to: texts.count, by: 500) {
                let rows = (start..<min(start + 500, texts.count)).map { index in
                    "(\(index), \(texts[index]), '\(texts[index])', \(doubles[index]), \(Float.random(in: -1e6...1e6)), \(Double.random(in: -1e9...1e9)))"
                }
                _ = try await session.execute("INSERT INTO floats VALUES " + rows.joined(separator: ", "), in: database)
            }
            let rows = try await Self.rows("SELECT f, s FROM floats ORDER BY id", session, database)
            #expect(rows.count == floats.count, "\(server)")
            for (row, text) in zip(rows, texts) where row != [text, text] { Issue.record("\(server): \(text) came back as \(row)") }
            let others = "SELECT id, f, d, m, n FROM floats ORDER BY id"
            let plain = try await session.query(others, in: database).rows.map { Array($0.dropFirst(2)) }
            for (whole, text) in zip(try await Self.rows(others, session, database).map({ Array($0.dropFirst(2)) }), plain) where whole != text {
                Issue.record("\(server): the server writes \(text), PuggleDB \(whole)")
            }
            #expect(plain.count == floats.count)
        }
    }

    @Test("Queries a console runs read FLOATs whole: expressions, unions, common table expressions, TABLE and VALUES, views and procedures; and leave the session as it was: catches FOUND_ROWS(), LAST_INSERT_ID() or a warning lost to PREPARE",
          arguments: MySQLLive.Server.allCases)
    func consoles(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_console", on: server) { session, database in
            let connection = try await session.openConnection(database: database)
            func rows(_ sql: String) async throws -> [RelationalRow] { try await connection.execute(sql, parameters: [], options: Self.exact).last(where: \.hasResultSet)?.rows ?? [] }
            do {
                _ = try await connection.execute("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, f FLOAT)")
                _ = try await connection.execute("INSERT INTO t (f) VALUES (1234567), (0.12345678), (NULL)")
                _ = try await connection.execute("CREATE VIEW v AS SELECT f FROM t")
                _ = try await connection.execute("CREATE PROCEDURE weigh() BEGIN SELECT f FROM t ORDER BY id; SELECT MAX(f) AS heaviest, 'x' AS note FROM t; END")
                #expect(try await rows("SELECT f FROM t ORDER BY id") == [["1234567"], ["0.12345678"], [nil]], "\(server)")
                #expect(try await rows("SELECT MAX(f), MIN(f), CAST(16777216 AS FLOAT), IF(1, f, 0) FROM t WHERE id = 1") == [["1234567", "1234567", "16777216", "1234567"]])
                #expect(try await rows("(SELECT f FROM t WHERE id = 1) UNION ALL (SELECT f FROM v WHERE f < 1)") == [["1234567"], ["0.12345678"]])
                #expect(try await rows("WITH w AS (SELECT f FROM v) SELECT f FROM w WHERE f > 1") == [["1234567"]])
                #expect(try await rows("TABLE v LIMIT 1") == [["1234567"]])
                #expect(try await rows("VALUES ROW(CAST(1234567 AS FLOAT))") == [["1234567"]])
                #expect(try await rows("SELECT CAST(1234567 AS FLOAT)") == [["1234567"]])
                let called = try await connection.execute("CALL weigh()", parameters: [], options: Self.exact).filter(\.hasResultSet)
                #expect(called.map(\.rows) == [[["1234567"], ["0.12345678"], [nil]], [["1234567", "x"]]], "\(server)")

                // The session’s own facts stand.
                _ = try await connection.execute("INSERT INTO t (f) VALUES (5.5)")
                #expect(try await rows("SELECT f FROM t WHERE id = LAST_INSERT_ID()") == [["5.5"]])
                #expect(try await rows("SELECT LAST_INSERT_ID()") == [["4"]], "\(server)")
                _ = try await connection.execute("UPDATE t SET f = 6.5 WHERE id > 2")
                #expect(try await rows("SELECT ROW_COUNT()") == [["2"]], "\(server)")
                #expect(try await rows("SELECT SQL_CALC_FOUND_ROWS f FROM t ORDER BY id LIMIT 1") == [["1234567"]])
                #expect(try await rows("SELECT FOUND_ROWS()") == [["4"]], "\(server)")
                #expect(try await rows("SELECT @n := 7, f FROM t WHERE id = 1") == [["7", "1234567"]])
                #expect(try await rows("SELECT @n") == [["7"]])

                // A parse warning shows once, a run’s own after it, and no warning shows twice.
                await connection.setFetchesWarnings(true)
                var warnings: [Int?] = []
                for try await event in connection.run("SELECT SQL_CALC_FOUND_ROWS f FROM t LIMIT 1", parameters: [], options: Self.exact) {
                    if case .message(let message) = event { warnings.append(message.number) }
                }
                #expect(warnings == [1287], "\(server)")
                warnings = []
                for try await event in connection.run("SELECT f, CAST('abc' AS SIGNED) FROM t WHERE id = 1", parameters: [], options: Self.exact) {
                    if case .message(let message) = event { warnings.append(message.number) }
                }
                #expect(warnings == [1292], "\(server)")
                await connection.setFetchesWarnings(false)

                // What isn’t prepared says when its FLOATs are rounded, and says nothing when it has none.
                func messages(_ sql: String) async throws -> [String] {
                    var found: [String] = []
                    for try await event in connection.run(sql, parameters: [], options: Self.exact) {
                        if case .message(let message) = event { found.append(message.message) }
                    }
                    return found
                }
                _ = try await connection.execute("PREPARE walk FROM 'SELECT f FROM t WHERE id = 1'")
                #expect(try await messages("EXECUTE walk") == [MySQLExactNumbers.roundedSentence], "\(server)")
                _ = try await connection.execute("DEALLOCATE PREPARE walk")
                for sql in ["EXPLAIN FORMAT=TRADITIONAL SELECT f FROM t", "EXPLAIN FORMAT=JSON SELECT f FROM t", "DESCRIBE t", "SHOW TABLE STATUS LIKE 't'", "SHOW INDEX FROM t",
                            "SHOW PROFILES", "SHOW SESSION STATUS LIKE 'Last_query_cost'", "CHECKSUM TABLE t", "SELECT 1", "SELECT f FROM t"] {
                    #expect(try await messages(sql).isEmpty, "\(server): \(sql)")
                }

                // The session’s own time limit stops it as it stops any query.
                _ = try await connection.execute("SET SESSION max_execution_time = 400")
                let started = ContinuousClock.now
                await #expect { _ = try await rows("SELECT f FROM t WHERE SLEEP(20) = 0") } throws: { ($0 as? any RelationalServerError)?.isTimeout == true }
                #expect(started.duration(to: .now) < .seconds(15), "\(server)")
                _ = try await connection.execute("SET SESSION max_execution_time = 0")

                // In a transaction, and after a statement that failed.
                _ = try await connection.execute("START TRANSACTION")
                _ = try await connection.execute("INSERT INTO t (f) VALUES (0.7654321)")
                #expect(try await rows("SELECT f FROM t ORDER BY id DESC LIMIT 1") == [["0.7654321"]])
                #expect(await connection.transactionStatus == .inTransaction)
                _ = try await connection.execute("ROLLBACK")
                await #expect { _ = try await rows("SELECT f FROM missing") } throws: { ($0 as? any RelationalServerError)?.serverMessage.number == 1146 }
                await #expect { _ = try await rows("SELECT f FRM t") } throws: { ($0 as? any RelationalServerError)?.serverMessage.number == 1064 }
                #expect(try await rows("SELECT COUNT(*), MAX(f) FROM t") == [["4", "1234567"]])
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
        }
    }

    @Test("A query reading FLOATs stops when asked, as any other, and the connection goes on: catches a prepared query KILL QUERY can’t end",
          arguments: MySQLLive.Server.allCases)
    func stopping(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_stop", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE t (f FLOAT)", in: database)
            _ = try await session.execute("INSERT INTO t VALUES (1234567)", in: database)
            let connection = try await session.openConnection(database: database)
            let started = ContinuousClock.now
            let task = Task { try await connection.execute("SELECT f FROM t WHERE SLEEP(60) = 0", parameters: [], options: Self.exact) }
            try await Task.sleep(for: .seconds(1))
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            #expect(started.duration(to: .now) < .seconds(20), "\(server)")
            #expect(try await connection.execute("SELECT f FROM t", parameters: [], options: Self.exact).last?.rows == [["1234567"]])
            await connection.close()
        }
    }

    // MARK: Keys and filters

    /// The details the catalog gives for `floats`.
    static func details(_ database: String, identity: Bool = true) -> RelationalTableDetails {
        RelationalTableDetails(object: RelationalObject(ref: object(database, "floats"), kind: .table),
                               columns: [RelationalColumnInfo(name: "f", position: 1, type: RelationalColumnType(name: "float", category: .floatingPoint), isNullable: false,
                                                              isPrimaryKey: identity),
                                         RelationalColumnInfo(name: "note", position: 2, type: RelationalColumnType(name: "varchar(30)", category: .text))],
                               constraints: identity ? [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["f"])] : [])
    }

    @Test("Rows are changed, rekeyed and deleted by a FLOAT key of any number of digits, each alone, and read back as stored; without the key, by the FLOAT among their values: catches 1234567 changing 1234570’s row, or not found at all",
          arguments: MySQLLive.Server.allCases)
    func keys(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_keys", on: server) { session, database in
            try await Self.makeValues(session, database)
            let dialect = MySQLDialect(server: session.server)
            let details = Self.details(database)
            func save(_ changes: RelationalRowChanges, literals: Bool = false, _ table: RelationalTableDetails? = nil) async throws -> [[RelationalResult]] {
                try await LiveMySQLQueryTests.save(try dialect.rowChangeStatements(changes, table: table ?? details, literals: literals), session: session, database: database,
                                                   options: Self.exact)
            }
            func key(_ text: String) -> RelationalRowChanges.RowKey { RelationalRowChanges.RowKey(values: ["f": text]) }
            // Each row by its key as the grid shows it, the preview’s literals too.
            for (index, value) in Self.values.enumerated() {
                let results = try await save(RelationalRowChanges(updates: [key(value.text): ["note": "changed \(value.text)"]]), literals: index % 2 == 1)
                #expect(results.last?.last?.rows == [[value.text, "changed \(value.text)"]], "\(server): \(value.text)")
            }
            #expect(try await session.query("SELECT COUNT(*), SUM(note LIKE 'changed%') FROM floats", in: database).rows == [[String(Self.values.count), String(Self.values.count)]])
            // New keys of 7, 8 and 9 digits, one with more than a FLOAT holds, each read back by the new key.
            for (old, typed, stored) in [("2.5", "7654321", "7654321"), ("100", "0.12345679", "0.12345679"), ("0.1", "0.0100122355", "0.0100122355"),
                                         ("1e15", "0.1000000015", "0.1"), ("12345.678", "33554431", "33554432")] {
                let moved = try await save(RelationalRowChanges(updates: [key(old): ["f": typed]]))
                #expect(moved.last?.last?.rows == [[stored, "changed \(old)"]], "\(server): \(old) → \(typed)")
            }
            // A new row by its key, a deletion that takes only its own row, and a key that isn’t there.
            let added = try await save(RelationalRowChanges(inserts: [["f": "1234568", "note": "new"]]))
            #expect(added.last?.last?.rows == [["1234568", "new"]], "\(server)")
            _ = try await save(RelationalRowChanges(deletes: [key("1234567"), key("1.1000001")]))
            #expect(try await Self.rows("SELECT f FROM floats WHERE f BETWEEN 1 AND 1.2 OR f BETWEEN 1234000 AND 1235000 ORDER BY f", session, database)
                == [["1.1"], ["1234568"], ["1234570"]], "\(server)")
            await #expect(throws: (any Error).self) { _ = try await save(RelationalRowChanges(updates: [key("1234567"): ["note": "gone"]])) }

            // The key’s index finds the row.
            let plan = try await session.query("EXPLAIN FORMAT=TRADITIONAL SELECT * FROM floats WHERE f = CAST('1.1' AS FLOAT)", in: database)
            #expect(plan.value("type", in: plan.rows.first ?? []) == "const" && plan.value("key", in: plan.rows.first ?? []) == "PRIMARY", "\(server)")

            // Without a key: by every value, the FLOAT’s digits among them.
            _ = try await session.execute("ALTER TABLE floats DROP PRIMARY KEY", in: database)
            _ = try await session.execute("INSERT INTO floats VALUES (0.7654321, 'twin'), (0.76543206, 'twin')", in: database)
            let twin = RelationalRowChanges.RowKey(values: ["f": "0.7654321", "note": "twin"])
            let removed = try await save(RelationalRowChanges(deletes: [twin]), Self.details(database, identity: false))
            #expect(removed.first?.first?.rowsAffected == 1)
            #expect(try await Self.rows("SELECT f FROM floats WHERE note = 'twin'", session, database) == [["0.76543206"]], "\(server)")
        }
    }

    @Test("A new row the server numbers is read back with its FLOATs whole: catches a row added showing 1234570 until it’s read again",
          arguments: MySQLLive.Server.allCases)
    func numberedRows(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_numbered", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE numbered (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, f FLOAT, g FLOAT DEFAULT 16777216)", in: database)
            let details = RelationalTableDetails(
                object: RelationalObject(ref: Self.object(database, "numbered"), kind: .table),
                columns: [RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "int", category: .integer), isNullable: false, identity: .byDefault, isPrimaryKey: true),
                          RelationalColumnInfo(name: "f", position: 2, type: RelationalColumnType(name: "float", category: .floatingPoint)),
                          RelationalColumnInfo(name: "g", position: 3, type: RelationalColumnType(name: "float", category: .floatingPoint), defaultExpression: "16777216")],
                constraints: [RelationalConstraint(name: "PRIMARY", kind: .primaryKey, columns: ["id"])])
            let statements = try MySQLDialect(server: session.server).rowChangeStatements(RelationalRowChanges(inserts: [["f": "1234567.1"]]), table: details, literals: false)
            let results = try await LiveMySQLQueryTests.save(statements, session: session, database: database, options: Self.exact)
            #expect(results.last?.last?.rows == [["1", "1234567.1", "16777216"]], "\(server)")
        }
    }

    @Test("Conditions on a FLOAT column find the rows that show the number, written and read back, and the index serves them: catches a filter on 1.1 that finds nothing",
          arguments: MySQLLive.Server.allCases)
    func filters(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_filters", on: server) { session, database in
            try await Self.makeValues(session, database)
            let dialect = MySQLDialect(server: session.server)
            let types = Dictionary(Self.details(database).columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
            /// The FLOATs a condition finds, by its text as written and as read back and written again.
            func found(_ condition: RelationalCondition) async throws -> Set<String> {
                let written = dialect.whereClause(RelationalConditionGroup(items: [.condition(condition)]), types: types)
                var results: [Set<String>] = []
                for text in [written, dialect.whereClause(dialect.readConditions(written), types: types)] {
                    let query = RelationalTableQuery(object: Self.object(database, "floats"), whereClause: text)
                    results.append(Set(try await Self.rows(dialect.pageSQL(query, offset: 0, limit: 100, identity: ["f"]), session, database).compactMap { $0[0] }))
                }
                #expect(results[0] == results[1], "\(server): \(written)")
                return results[0]
            }
            let shown = Set(Self.values.map(\.text))
            for text in shown {
                #expect(try await found(RelationalCondition(column: "f", values: [text])) == [text], "\(server): \(text)")
                #expect(try await found(RelationalCondition(column: "f", op: .notEquals, values: [text])) == shown.subtracting([text]), "\(server): \(text)")
            }
            #expect(try await found(RelationalCondition(column: "f", op: .isIn, values: ["1.1", "3.1415927", "2.5", "9.9"])) == ["1.1", "3.1415927", "2.5"], "\(server)")
            #expect(try await found(RelationalCondition(column: "f", op: .between, values: ["0.1", "1.1"])) == ["0.1", "0.33333334", "1.1"], "\(server)")
            let above = try await found(RelationalCondition(column: "f", op: .greater, values: ["1.1"]))
            let from = try await found(RelationalCondition(column: "f", op: .greaterOrEqual, values: ["1.1"]))
            #expect(!above.contains("1.1") && above.contains("1.1000001") && from == above.union(["1.1"]), "\(server)")
            // A number no FLOAT shows compares as it is.
            #expect(try await found(RelationalCondition(column: "f", values: ["16777217"])).isEmpty, "\(server)")
            #expect(try await found(RelationalCondition(column: "f", op: .less, values: ["16777217"])).contains("16777216"), "\(server)")
            #expect(try await found(RelationalCondition(column: "f", op: .less, values: ["1e39"])) == shown, "\(server)")
            let plan = try await session.query("EXPLAIN FORMAT=TRADITIONAL SELECT * FROM floats WHERE f IN (CAST(1.1 AS FLOAT), 2.5)", in: database)
            #expect(plan.value("type", in: plan.rows.first ?? []) == "range", "\(server)")
        }
    }

    // MARK: Exports and scripts

    @Test("CSV, JSON and INSERT exports and generated scripts write every digit, and each goes back in as the same FLOATs: catches a table that comes back rounded",
          arguments: MySQLLive.Server.allCases)
    func exports(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("floats_export", on: server) { session, database in
            try await Self.makeValues(session, database)
            for copy in ["csv", "json", "inserts", "query"] { _ = try await session.execute("CREATE TABLE floats_\(copy) LIKE floats", in: database) }
            let source = Self.object(database, "floats")
            try await RelationalTransferTest.withFolder { folder in
                let csv = folder.appendingPathComponent("floats.csv")
                let json = folder.appendingPathComponent("floats.json")
                let query = folder.appendingPathComponent("query.csv")
                let sql = folder.appendingPathComponent("floats.sql")
                let exports: [(RelationalExportSource, RelationalExportFormat, URL)] = [
                    (.object(source, nil), .csv(CSVExportOptions()), csv), (.object(source, RelationalTableQuery(object: source, orderBy: "f")), .json(lines: false, pretty: true), json),
                    (.query(sql: "SELECT f, note FROM floats ORDER BY f", database: database), .csv(CSVExportOptions()), query),
                    (.object(source, nil), .sqlInserts(table: RelationalObjectRef(database: "", schema: "", name: "floats_inserts"), rowsPerStatement: 5), sql),
                ]
                for (what, format, file) in exports {
                    let report = try await RelationalExportJob(source: what, format: format, destination: .file(file)).run(session: session)
                    #expect(report.documents == Self.values.count, "\(server)")
                }
                let text = try String(contentsOf: csv, encoding: .utf8)
                for value in Self.values { #expect(text.contains("\n\(value.text),row \(value.text)\n"), "\(server): \(value.text)") }
                #expect(try String(contentsOf: json, encoding: .utf8).contains("\"f\": 1234567,"), "\(server)")
                #expect(try String(contentsOf: sql, encoding: .utf8).contains("(0.33333334, 'row 0.33333334')"), "\(server)")
                for (format, file, table) in [(RelationalImportFormat.csv(delimiter: ",", hasHeader: true, nullText: ""), csv, "floats_csv"), (.json, json, "floats_json"),
                                              (.csv(delimiter: ",", hasHeader: true, nullText: ""), query, "floats_query")] {
                    let report = try await RelationalImportJob(file: file, format: format, target: Self.object(database, table), method: .bulkLoad).run(session: session)
                    #expect(report.documents == Self.values.count && report.failed == 0, "\(server) \(table): \(report.issues)")
                }
                let restored = try await MySQLScriptRestore(script: .file(sql), database: database).run(session: session)
                #expect(restored.failed == 0, "\(server): \(restored.summary)")
            }
            // Each copy holds the very same FLOATs.
            for copy in ["csv", "json", "inserts", "query"] {
                let same = try await session.query("SELECT COUNT(*) FROM floats AS a JOIN floats_\(copy) AS b ON a.f = b.f AND a.note = b.note", in: database).rows
                #expect(same == [[String(Self.values.count)]], "\(server): \(copy)")
            }
            let script = try await session.dialect.as(MySQLDialect.self).scriptObjects([.object(source, .table)], options: RelationalScriptOptions(data: .schemaAndData),
                                                                                      session: session) { _ in }
            #expect(script.contains("(1234567, 'row 1234567')") && script.contains("(3.4028234e38, 'row 3.4028234e38')"), "\(server)")
            try await MySQLLive.withScratchDatabase("floats_script", on: server) { target, other in
                let outcome = try await MySQLScriptRestore(script: .text(script), database: other).run(session: target)
                #expect(outcome.failed == 0, "\(server): \(outcome.summary)")
                let same = try await target.query("SELECT COUNT(*) FROM floats AS a JOIN `\(database)`.floats AS b ON a.f = b.f AND a.note = b.note", in: other).rows
                #expect(same == [[String(Self.values.count)]], "\(server)")
            }
        }
    }
}
