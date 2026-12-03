import Foundation
import Testing
@testable import PuggleDBKit

/// FLOAT values with every digit: a query run for rows people see or export (`exactNumbers`) is prepared, and run prepared
/// when it returns FLOATs, which the server’s text rows round to 6 significant digits.
@Suite("MySQL exact numbers", .timeLimit(.minutes(1)))
struct MySQLExactNumbersTests {
    private static let exact = RelationalExecuteOptions(exactNumbers: true)
    private static let columns: [ScriptedMySQLColumn] = [.int("id"), .float("weight"), .double("ratio"), .varchar("name")]
    private static let sql = "SELECT * FROM `pugshop`.`dogs` LIMIT 50 OFFSET 0"

    /// The table’s rows as the server sends them: FLOATs with 6 significant digits as text, whole in binary rows.
    private static func dogs(_ request: ScriptedMySQLRequest) -> ScriptedMySQLReply {
        guard request.sql.contains("dogs") else { return .ok() }
        return .rows(columns: columns, rows: request.isPrepared ? [["1", "1234567", "0.1", "Ann"], ["2", nil, nil, nil], ["3", "3.1415927", "1e15", "Bo"]]
            : [["1", "1234570", "0.1", "Ann"], ["2", nil, nil, nil], ["3", "3.14159", "1e15", "Bo"]])
    }

    /// Everything the client sent for the statements themselves, its sign-in and facts left out.
    private static func sent(_ server: ScriptedMySQLServer, after mark: Int = 0) -> [String] {
        server.events.dropFirst(mark).compactMap { event in
            switch event {
            case .query(let sql): "query \(sql)"
            case .prepare(let sql): "prepare \(sql)"
            case .execute(let sql): "execute \(sql)"
            case .closeStatement: "close"
            default: nil
            }
        }
    }

    /// Whether the client sent exactly this since `mark`; COM_STMT_CLOSE has no reply, so the server may get it a moment
    /// after the run ended.
    private static func sends(_ expected: [String], to server: ScriptedMySQLServer, after mark: Int) async -> Bool {
        await MySQLClientTestSupport.eventually { sent(server, after: mark) == expected }
    }

    // MARK: Which statements

    @Test("Queries are prepared first and CALL is run prepared; statements that return no rows, several statements, and the ones that read what the last statement left go as they are: catches a SELECT … INTO prepared, or FOUND_ROWS() read after PREPARE")
    func ways() {
        func way(_ sql: String) -> MySQLExactNumbers.Way? { MySQLExactNumbers.way(for: sql, mode: MySQLSyntaxMode()) }
        for sql in ["SELECT * FROM t", "select 1", "/* note */ SELECT f FROM t -- end", "TABLE t", "VALUES ROW(1.5)", "(SELECT f FROM a) UNION (SELECT f FROM b)",
                    "WITH x AS (SELECT 1) SELECT * FROM x", "SELECT f FROM t WHERE note = 'into' AND `into` = 1", "SELECT f FROM t FOR UPDATE", "SELECT @@sql_mode",
                    "SELECT * FROM t WHERE id = LAST_INSERT_ID()"] {
            #expect(way(sql) == .preparedWhenRounded, "\(sql)")
        }
        #expect(way("CALL weigh(1)") == .prepared)
        for sql in ["UPDATE t SET f = 1", "INSERT INTO t SELECT * FROM u", "SHOW TABLES", "EXPLAIN SELECT 1", "SET @x = 1", "USE shop", "SELECT f INTO @f FROM t",
                    "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT 1; SELECT 2", "", "-- nothing", "SELECT ROW_COUNT()", "SELECT FOUND_ROWS()",
                    "SELECT @@warning_count", "SELECT @@session.error_count", "EXECUTE stmt", "BEGIN"] {
            #expect(way(sql) == nil, "\(sql)")
        }
        // A long script is read no further than its first word, unless that’s a query’s.
        #expect(way("INSERT INTO t VALUES " + Array(repeating: "(1.5)", count: 5_000).joined(separator: ",")) == nil)
        #expect(way("SELECT * FROM t WHERE id IN (" + (1...5_000).map(String.init).joined(separator: ",") + ")") == .preparedWhenRounded)
        #expect(way("/* " + String(repeating: "long ", count: 2_000) + "*/ SELECT f FROM t") == .preparedWhenRounded)
        // A backslash is itself under NO_BACKSLASH_ESCAPES, so this string ends before INTO.
        #expect(MySQLExactNumbers.way(for: "SELECT 'a\\' INTO @x", mode: MySQLSyntaxMode(backslashEscapes: false)) == nil)
    }

    @Test("Only FLOAT is rounded, not FLOAT(M,D), DOUBLE or DECIMAL; only MySQL’s dialect asks, for columns it knows or doesn’t: catches every page prepared, or another kind’s")
    func asking() {
        func type(_ name: String, _ category: RelationalValueCategory = .floatingPoint) -> RelationalColumnType { RelationalColumnType(name: name, category: category) }
        let dialect = MySQLDialect(server: MySQLQueryServers.mysql84)
        for name in ["float", "float unsigned", "FLOAT", "float unsigned zerofill"] { #expect(dialect.roundsNumbers(of: [type("int", .integer), type(name)]), "\(name)") }
        for name in ["float(7,4)", "float(10,2) unsigned", "double", "double(10,2)"] { #expect(!dialect.roundsNumbers(of: [type(name)]), "\(name)") }
        #expect(!dialect.roundsNumbers(of: [type("decimal(10,2)", .decimal), type("bigint", .integer), type("vector(3)", .vector)]))
        #expect(dialect.asksForExactNumbers() && dialect.asksForExactNumbers([type("float")]) && !dialect.asksForExactNumbers([type("double")]))
        #expect(!dialect.asksForExactNumbers([]))
        #expect(!SQLServerDialect(server: nil).asksForExactNumbers() && !SQLServerDialect(server: nil).asksForExactNumbers([type("real")]))
        #expect(MySQLExactNumbers.isRounded(ScriptedMySQLColumn.float("f").definition) && !MySQLExactNumbers.isRounded(ScriptedMySQLColumn.double("d").definition))
        #expect(!MySQLExactNumbers.isRounded(ScriptedMySQLColumn("f", type: .float, columnLength: 7, decimals: 4).definition))
        #expect(RelationalExecuteOptions() == RelationalExecuteOptions(exactNumbers: false))
    }

    // MARK: Running

    @Test("A query with a FLOAT column is run prepared: every digit, the same columns, types and origins, its statement closed: catches 1234567 read as 1234570",
          arguments: [true, false])
    func floats(deprecatesEOF: Bool) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.deprecatesEOF = deprecatesEOF
            settings.prepare = { _ in .columns(Self.columns) }
            settings.respond = { Self.dogs($0) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let plain = try await session.query(Self.sql, in: "")
        #expect(plain.rows == [["1", "1234570", "0.1", "Ann"], ["2", nil, nil, nil], ["3", "3.14159", "1e15", "Bo"]])
        let mark = server.events.count
        let result = try #require(try await session.execute(Self.sql, parameters: [], in: "", options: Self.exact).last)
        #expect(result.rows == [["1", "1234567", "0.1", "Ann"], ["2", nil, nil, nil], ["3", "3.1415927", "1e15", "Bo"]])
        #expect(result.columns == plain.columns && result.columns.map(\.type.name) == ["int", "float", "double", "varchar(40)"])
        #expect(result.summary == plain.summary && result.truncatedCells.isEmpty)
        #expect(await Self.sends(["prepare \(Self.sql)", "execute \(Self.sql)", "close"], to: server, after: mark), "\(Self.sent(server, after: mark))")
        // The connection goes on, as text when nothing is asked.
        #expect(try await session.query(Self.sql, in: "").rows == plain.rows)
        await session.disconnect()
    }

    @Test("A query without a FLOAT column goes as text after it’s prepared, its statement closed first: catches every result read through binary rows")
    func noFloats() async throws {
        let columns: [ScriptedMySQLColumn] = [.int("id"), .double("ratio")]
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .columns(columns) }
            settings.respond = { $0.sql.hasPrefix("SELECT") ? .rows(columns: columns, rows: [["1", "0.5"]]) : .ok() }
        }
        defer { server.stop() }
        let session = try await server.session()
        let mark = server.events.count
        #expect(try await session.execute("SELECT id, ratio FROM dogs", parameters: [], in: "", options: Self.exact).last?.rows == [["1", "0.5"]])
        #expect(await Self.sends(["prepare SELECT id, ratio FROM dogs", "close", "query SELECT id, ratio FROM dogs"], to: server, after: mark))
        await session.disconnect()
    }

    @Test("Nothing is prepared unless it’s asked for and the statement is a query; one with parameters is prepared as ever: catches a round trip added to every statement")
    func notAsked() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .columns(Self.columns) }
            settings.respond = { Self.dogs($0) }
        }
        defer { server.stop() }
        let session = try await server.session()
        var mark = server.events.count
        _ = try await session.query(Self.sql, in: "")
        _ = try await session.execute("UPDATE dogs SET weight = 1", parameters: [], in: "", options: Self.exact)
        _ = try await session.execute("SHOW TABLES", parameters: [], in: "", options: Self.exact)
        #expect(await Self.sends(["query \(Self.sql)", "query UPDATE dogs SET weight = 1", "query SHOW TABLES"], to: server, after: mark))
        mark = server.events.count
        let byKey = try await session.execute("SELECT * FROM dogs WHERE id > ?", parameters: [RelationalParameter(value: "0")], in: "", options: Self.exact)
        #expect(byKey.last?.rows.first == ["1", "1234567", "0.1", "Ann"])
        #expect(await Self.sends(["prepare SELECT * FROM dogs WHERE id > ?", "execute SELECT * FROM dogs WHERE id > ?", "close"], to: server, after: mark))
        await session.disconnect()
    }

    @Test("A statement the server won’t prepare goes as text: its FLOATs come rounded, with a warning and marked as cut where values are cut, an EXECUTE’s too, and any other result says nothing: catches a console that can’t query behind a full prepared statement limit")
    func notPrepared() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .error(ScriptedMySQLError(code: 1461, sqlState: "42000", message: "Can't create more than max_prepared_stmt_count statements (current value: 0)")) }
            settings.respond = { request in
                request.sql.contains("dogs") ? Self.dogs(request) : .text(["v"], [["1"]])
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        var messages: [RelationalMessage] = []
        var rows: [RelationalRow] = []
        var truncated: Set<RelationalCellIndex> = []
        for try await event in connection.run(Self.sql, parameters: [], options: RelationalExecuteOptions(maxValueLength: 1_000, exactNumbers: true)) {
            switch event {
            case .message(let message): messages.append(message)
            case .rows(let batch):
                truncated.formUnion(batch.truncatedCells.map { RelationalCellIndex(row: $0.row + rows.count, column: $0.column) })
                rows += batch.rows
            default: break
            }
        }
        #expect(rows.first == ["1", "1234570", "0.1", "Ann"])
        #expect(messages.map(\.severity) == [.warning] && messages.first?.message == MySQLExactNumbers.roundedSentence)
        #expect(truncated == [RelationalCellIndex(row: 0, column: 1), RelationalCellIndex(row: 2, column: 1)])
        for (sql, warned) in [("SELECT v FROM t", false), ("EXECUTE walk_dogs", true)] {
            messages = []
            let mark = server.events.count
            for try await event in connection.run(sql, parameters: [], options: Self.exact) {
                if case .message(let message) = event { messages.append(message) }
            }
            #expect(messages.map(\.message) == (warned ? [MySQLExactNumbers.roundedSentence] : []), "\(sql)")
            #expect(Self.sent(server, after: mark).contains("prepare \(sql)") == !warned)
        }
        await connection.close()
        await session.disconnect()
    }

    @Test("A statement that’s wrong fails with the server’s own error, once: catches an error of PREPARE’s shown beside the query’s")
    func wrongStatements() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .error(ScriptedMySQLError(code: 1146, sqlState: "42S02", message: "Table 'pugshop.cats' doesn't exist")) }
            settings.respond = { _ in .error(1146, "Table 'pugshop.cats' doesn't exist", sqlState: "42S02") }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        var messages: [RelationalMessage] = []
        for try await event in connection.run("SELECT * FROM cats", parameters: [], options: Self.exact) {
            if case .message(let message) = event { messages.append(message) }
        }
        #expect(messages.map(\.number) == [1146] && messages.first?.isError == true)
        // A ? the person wrote where a value belongs is the server’s to refuse.
        let placeholder = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .columns([.float("weight")]) }
            settings.respond = { $0.isPrepared ? .ok() : .error(1064, "You have an error in your SQL syntax", sqlState: "42000") }
        }
        defer { placeholder.stop() }
        let other = try await placeholder.session()
        await #expect { _ = try await other.execute("SELECT weight FROM dogs WHERE id = ?", parameters: [], in: "", options: Self.exact) } throws: { error in
            (error as? any RelationalServerError)?.serverMessage.number == 1064
        }
        await connection.close()
        await session.disconnect()
        await other.disconnect()
    }

    @Test("A prepared query the server says to prepare again (1615), or doesn’t know (1243), runs as text instead: catches a table altered as it’s read, or a proxy, failing the run",
          arguments: [1615, 1243])
    func preparedAgain(code: Int) async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { _ in .columns(Self.columns) }
            settings.respond = { request in
                request.isPrepared ? .error(code, "Prepared statement needs to be re-prepared") : Self.dogs(request)
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let mark = server.events.count
        let result = try await session.execute(Self.sql, parameters: [], in: "", options: Self.exact).last
        #expect(result?.rows.first == ["1", "1234570", "0.1", "Ann"])
        #expect(await Self.sends(["prepare \(Self.sql)", "execute \(Self.sql)", "close", "query \(Self.sql)"], to: server, after: mark))
        #expect(try await session.query("SELECT 1 FROM dogs", in: "").rows.count == 3)
        await session.disconnect()
    }

    @Test("The warnings parsing a prepared query gave show once, before its rows, when the connection fetches warnings: catches a deprecation warning lost")
    func warnings() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.warnings = [ScriptedMySQLWarning(level: "Warning", code: 1287, message: "SQL_CALC_FOUND_ROWS is deprecated")]
            settings.prepare = { _ in .columns(Self.columns, warnings: 1) }
            settings.respond = { Self.dogs($0) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        await connection.setFetchesWarnings(true)
        var messages: [RelationalMessage] = []
        var results = 0
        for try await event in connection.run("SELECT SQL_CALC_FOUND_ROWS * FROM dogs", parameters: [], options: Self.exact) {
            switch event {
            case .message(let message): messages.append(message)
            case .columns: results += 1
            default: break
            }
        }
        #expect(messages.map(\.number) == [1287] && messages.first?.severity == .warning && results == 1)
        await connection.setFetchesWarnings(false)
        _ = try await connection.execute("SELECT SQL_CALC_FOUND_ROWS * FROM dogs", parameters: [], options: Self.exact)
        #expect(server.queries.filter { $0 == "SHOW WARNINGS" }.count == 1)
        await connection.close()
        await session.disconnect()
    }

    @Test("A CALL runs prepared, and each result it returns has every digit: catches a procedure’s FLOATs rounded, or its second result lost")
    func calls() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                let weight = request.isPrepared ? "16777216" : "16777200"
                return .results([.rows(columns: [.float("w")], rows: [[weight]]), .text(["b"], [["x"]]), .ok()])
            }
        }
        defer { server.stop() }
        let session = try await server.session()
        let results = try await session.execute("CALL weigh()", parameters: [], in: "", options: Self.exact)
        #expect(results.map(\.rows) == [[["16777216"]], [["x"]], []])
        await session.disconnect()
    }

    @Test("Stopping a query while it’s being prepared ends it as cancelled (or as a timeout), and the connection goes on: catches a PREPARE waiting for a lock that can’t be stopped")
    func stopping() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { $0.contains("locked") ? .delay(.seconds(30)) : .columns(Self.columns) }
            settings.respond = { Self.dogs($0) }
        }
        defer { server.stop() }
        let session = try await server.session()
        let connection = try await session.openConnection(database: nil)
        let started = ContinuousClock.now
        let task = Task { try await connection.execute("SELECT * FROM locked", parameters: [], options: Self.exact) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        await #expect {
            _ = try await connection.execute("SELECT * FROM locked", parameters: [], options: RelationalExecuteOptions(timeout: .milliseconds(400), exactNumbers: true))
        } throws: { ($0 as? MySQLServerError)?.isTimeout == true }
        #expect(started.duration(to: .now) < .seconds(20))
        #expect(!server.queries.contains("SELECT * FROM locked"), "a stopped query isn’t sent as text")
        #expect(try await connection.execute(Self.sql, parameters: [], options: Self.exact).last?.rows.first == ["1", "1234567", "0.1", "Ann"])
        await connection.close()
        await session.disconnect()
    }

    @Test("A read-only connection refuses a write before it’s prepared: catches a write that reaches the server")
    func readOnly() async throws {
        let server = try await ScriptedMySQLServer.start { $0.respond = { Self.dogs($0) } }
        defer { server.stop() }
        var connector = MySQLConnector(appVersion: "9.9.9")
        connector.readOnlyRefusal = { sql, _ in sql.contains("OUTFILE") ? "Refused." : nil }
        let session = try await server.session(connector: connector) { $0.isReadOnly = true }
        let mark = server.events.count
        await #expect(throws: DatabaseError.invalidWrite(message: "Refused.")) {
            _ = try await session.execute("SELECT * FROM dogs INTO OUTFILE '/tmp/x'", parameters: [], in: "", options: Self.exact)
        }
        #expect(Self.sent(server, after: mark).isEmpty)
        await session.disconnect()
    }

    // MARK: Exports

    @Test("CSV, JSON and INSERT exports of a table and of a query write FLOATs with every digit, and a plain read goes on as it was: catches 1234570 exported for 1234567")
    func exports() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.prepare = { $0.contains("dogs") ? .columns(Self.columns) : .columns([]) }
            settings.respond = { Self.dogs($0) }
        }
        defer { server.stop() }
        let session = try await server.session()
        func export(_ format: RelationalExportFormat) async throws -> String {
            let job = RelationalExportJob(source: .query(sql: "SELECT * FROM dogs", database: "pugshop"), format: format, destination: .text)
            return try await job.run(session: session).text ?? ""
        }
        let csv = try await export(.csv(CSVExportOptions()))
        #expect(csv.contains("1,1234567,0.1,Ann") && csv.contains("3,3.1415927,1e15,Bo"), "\(csv)")
        let json = try await export(.json(lines: true, pretty: false))
        #expect(json.contains("\"weight\":1234567") || json.contains("\"weight\": 1234567"), "\(json)")
        #expect(json.contains("3.1415927"))
        let inserts = try await export(.sqlInserts(table: RelationalObjectRef(database: "pugshop", schema: "", name: "copy"), rowsPerStatement: 10))
        #expect(inserts.contains("(1, 1234567, 0.1, 'Ann')") && inserts.contains("(3, 3.1415927, 1e15, 'Bo')"), "\(inserts)")
        await session.disconnect()
    }
}
