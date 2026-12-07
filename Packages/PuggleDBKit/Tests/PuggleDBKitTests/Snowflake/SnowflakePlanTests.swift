import Foundation
import Testing
@testable import PuggleDBKit

/// Snowflake's plans: EXPLAIN USING JSON and GET_QUERY_OPERATOR_STATS as Snowflake's documentation shows them.
@Suite("Snowflake plans")
struct SnowflakePlanTests {
    typealias Server = SnowflakeScriptedServer

    static let explain = """
    {"GlobalStats":{"partitionsTotal":33,"partitionsAssigned":8,"bytesAssigned":1182208},
     "Operations":[[{"id":0,"operation":"Result","expressions":["COUNT(*)"]},
                    {"id":1,"parent":0,"operation":"Aggregate","expressions":["aggExprs: [COUNT(*)]"]},
                    {"id":2,"parent":1,"operation":"InnerJoin","expressions":["joinKey: (Z1.ID = Z2.ID)"]},
                    {"id":3,"parent":2,"operation":"Filter","expressions":["Z1.ID > 10"]},
                    {"id":4,"parent":3,"operation":"TableScan","objects":["SHOP.PUBLIC.Z1"],"expressions":["ID"],"alias":"Z1",
                     "partitionsAssigned":5,"partitionsTotal":30,"bytesAssigned":1048576},
                    {"id":5,"parent":2,"operation":"TableScan","objects":["SHOP.PUBLIC.Z2"],"expressions":["ID"],
                     "partitionsAssigned":3,"partitionsTotal":3,"bytesAssigned":133632}]]}
    """

    /// GET_QUERY_OPERATOR_STATS's rows for a query of two steps.
    static let operators: [[String?]] = [
        ["q-7", "1", "0", nil, "Result", #"{"input_rows": 64}"#, #"{"overall_percentage": 0.0}"#, #"{"expressions": ["T1.ID", "T2.NAME"]}"#],
        ["q-7", "1", "1", "[\n  0\n]", "Join", #"{"input_rows": 128, "output_rows": 64}"#, #"{"overall_percentage": 25.0, "processing": 25.0}"#,
         #"{"equality_join_condition": "(T2.ID = T1.ID)", "join_type": "INNER"}"#],
        ["q-7", "1", "2", "[1]", "TableScan",
         #"{"io": {"bytes_scanned": 1024, "percentage_scanned_from_cache": 100.0}, "output_rows": 64, "pruning": {"partitions_scanned": 1, "partitions_total": 4}, "spilling": {"bytes_spilled_local_storage": 2097152}}"#,
         #"{"overall_percentage": 50.0, "local_disk_io": 10.0, "processing": 40.0}"#, #"{"columns": ["ID"], "table_name": "SHOP.PUBLIC.T1"}"#],
        ["q-7", "1", "3", "[1]", "TableScan", #"{"output_rows": 64, "pruning": {"partitions_scanned": 2, "partitions_total": 2}}"#,
         #"{"overall_percentage": 25.0}"#, #"{"columns": ["ID", "NAME"], "table_name": "SHOP.PUBLIC.T2"}"#],
        ["q-7", "2", "0", nil, "Insert", #"{"input_rows": 64, "dml": {"number_of_rows_inserted": 64}}"#, #"{"overall_percentage": 0.0}"#,
         #"{"table_names": ["SHOP.PUBLIC.T3"]}"#],
    ]

    nonisolated(unsafe) static let operatorColumns = [Server.column("QUERY_ID", "text"), Server.column("STEP_ID", "fixed", precision: 38, scale: 0),
                                  Server.column("OPERATOR_ID", "fixed", precision: 38, scale: 0), Server.column("PARENT_OPERATORS", "array"),
                                  Server.column("OPERATOR_TYPE", "text"), Server.column("OPERATOR_STATISTICS", "variant"),
                                  Server.column("EXECUTION_TIME_BREAKDOWN", "variant"), Server.column("OPERATOR_ATTRIBUTES", "variant")]

    static func statsResult(elapsed: Duration = .milliseconds(200)) -> [RelationalResult] {
        let columns = ["QUERY_ID", "STEP_ID", "OPERATOR_ID", "PARENT_OPERATORS", "OPERATOR_TYPE", "OPERATOR_STATISTICS", "EXECUTION_TIME_BREAKDOWN",
                       "OPERATOR_ATTRIBUTES"].map { RelationalColumn(name: $0, type: SnowflakeColumnTypes.columnType("VARIANT")) }
        return [RelationalResult(rowsAffected: 64, elapsed: elapsed), RelationalResult(columns: columns, rows: operators)]
    }

    @Test("Estimated plans are EXPLAIN USING JSON; actual ones run the statement without a reused result, then read its operator statistics")
    func scripts() {
        let dialect = SnowflakeDialect()
        #expect(dialect.explainScript(for: "  SELECT 1;; ", analyze: false) == ["EXPLAIN USING JSON SELECT 1"])
        #expect(dialect.explainScript(for: "explain using tabular SELECT 1", analyze: false) == ["EXPLAIN USING JSON SELECT 1"])
        #expect(dialect.explainScript(for: "SELECT 1", analyze: true) == [
            "ALTER SESSION SET USE_CACHED_RESULT = FALSE", "SELECT 1",
            "SELECT QUERY_ID, STEP_ID, OPERATOR_ID, PARENT_OPERATORS, OPERATOR_TYPE, OPERATOR_STATISTICS, EXECUTION_TIME_BREAKDOWN, OPERATOR_ATTRIBUTES "
                + "FROM TABLE(GET_QUERY_OPERATOR_STATS(LAST_QUERY_ID())) ORDER BY STEP_ID, OPERATOR_ID",
            "ALTER SESSION UNSET USE_CACHED_RESULT",
        ])
        #expect(SnowflakeExplain.operatorStatsSQL(queryID: "01b2-'x").contains("GET_QUERY_OPERATOR_STATS('01b2-''x')"))
    }

    @Test("An estimated plan has each operation under its parent, with its objects, expressions, partitions and bytes")
    func estimated() throws {
        let result = RelationalResult(columns: [RelationalColumn(name: "content", type: SnowflakeColumnTypes.columnType("VARCHAR"))], rows: [[Self.explain]])
        let plan = try SnowflakeDialect().plan(from: [result], analyze: false)
        #expect(!plan.isActual && plan.sourceFormat == .json)
        let root = try #require(plan.root)
        #expect(root.operation == "Result" && root.symbol == "result" && root.id == 0)
        let join = try #require(root.children.first?.children.first)
        #expect(join.operation == "InnerJoin" && join.children.map(\.operation) == ["Filter", "TableScan"])
        let scan = try #require(join.children.first?.children.first)
        #expect(scan.symbol == "tableScan" && scan.object == "SHOP.PUBLIC.Z1")
        #expect(scan.summary.map(\.value) == ["Z1", "ID", "5 of 30 assigned", "1 MB"])
        #expect(plan.nodes.map(\.id) == Array(0..<6))
        let statement = try #require(plan.statements.first)
        #expect(statement.properties.first { $0.name == "Partitions assigned" }?.value == "8")
        #expect(SnowflakeExplain.description(ofSymbol: scan.symbol) != nil)
    }

    @Test("An actual plan has rows in and out, each operator's share of the time, pruning, spilling and the query's steps")
    func actual() throws {
        let plan = try SnowflakeDialect().plan(from: Self.statsResult(), analyze: true)
        #expect(plan.isActual)
        let root = try #require(plan.root)
        #expect(root.operation == "Steps" && root.children.map(\.operation) == ["Step 1", "Step 2"])
        let join = try #require(root.children.first?.children.first?.children.first)
        #expect(join.operation == "Join" && join.actualRows == 64 && join.actualRowsRead == 128 && join.actualTimeMs == 50)
        #expect(join.summary.first { $0.name == "Equality join condition" }?.value == "(T2.ID = T1.ID)")
        let scan = try #require(join.children.first)
        #expect(scan.object == "SHOP.PUBLIC.T1" && scan.actualTimeMs == 100)
        #expect(scan.summary.contains(RelationalPlanProperty(name: "Partitions scanned", value: "1 of 4")))
        #expect(scan.warnings.map(\.kind) == ["spilling"] && scan.warnings.first?.message.contains("2 MB") == true)
        let statistics = try #require(scan.properties.first { $0.name == "Statistics" })
        #expect(statistics.children.first { $0.name == "Io" }?.children.first { $0.name == "Bytes scanned" }?.value == "1024")
        let statement = try #require(plan.statements.first)
        #expect(statement.executionTime == 200 && statement.properties.contains(RelationalPlanProperty(name: "Partitions scanned", value: "3 of 6")))
        #expect(statement.properties.first { $0.name == "Query ID" }?.value == "q-7")
        #expect(root.children.last?.children.first?.operation == "Insert")
    }

    @Test("Plans save as PuggleDB's JSON of what Snowflake gave and open again the same; EXPLAIN's own JSON opens too")
    func files() throws {
        for plan in [try SnowflakeDialect().plan(from: Self.statsResult(), analyze: true),
                     try SnowflakeExplain.plan(fromFile: Data(Self.explain.utf8))] {
            let reopened = try SnowflakeExplain.plan(fromFile: SnowflakeExplain.fileData(of: plan))
            #expect(reopened == plan)
            #expect(SnowflakeExplain.readableSource(of: plan).contains("\"snowflakePlan\" : 1"))
        }
        #expect(throws: SnowflakePlanError.self) { try SnowflakeExplain.plan(fromFile: Data("[1]".utf8)) }
        #expect(throws: SnowflakePlanError.self) { try SnowflakeExplain.plan(fromFile: Data(#"{"rows": 1}"#.utf8)) }
        let empty = [RelationalResult(columns: Self.statsResult()[1].columns, rows: [])]
        #expect(throws: SnowflakePlanError.self) { try SnowflakeDialect().plan(from: empty, analyze: true) }
    }

    @Test("Two plans compare by their shape: the same reads and joins match, and differing properties are named")
    func comparison() throws {
        let estimated = try SnowflakeExplain.plan(fromFile: Data(Self.explain.utf8))
        let other = Self.explain.replacingOccurrences(of: "\"Filter\"", with: "\"Sort\"").replacingOccurrences(of: "\"partitionsAssigned\":3", with: "\"partitionsAssigned\":1")
        let changed = try SnowflakeExplain.plan(fromFile: Data(other.utf8))
        let left = try #require(estimated.statements.first), right = try #require(changed.statements.first)
        let comparison = SnowflakePlanComparison.compare(left, right)
        #expect(comparison.matches.contains { $0.left == [4] && $0.right == [4] })
        #expect(comparison.matches.contains { $0.left == [5] && $0.right == [5] })
        let leftScan = try #require(estimated.nodes.first { $0.id == 5 }), rightScan = try #require(changed.nodes.first { $0.id == 5 })
        #expect(SnowflakePlanComparison.differences(between: leftScan, and: rightScan) == ["Partitions assigned"])
    }

    @Test("Against a scripted account: the script runs on one session, and a past query's profile reads its operator statistics by ID")
    func scripted() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("EXPLAIN") { return Server.rows([Server.column("content", "text")], [[Self.explain]]) }
            if sql.contains("GET_QUERY_OPERATOR_STATS") { return Server.rows(Self.operatorColumns, Self.operators, queryID: "q-stats") }
            if sql.hasPrefix("ALTER") { return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4000) }
            return Server.rows([Server.column("N", "fixed", precision: 38, scale: 0)], [["64"]], queryID: "q-7")
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let dialect = SnowflakeDialect()
        var results: [RelationalResult] = []
        for statement in dialect.explainScript(for: "SELECT COUNT(*) FROM T1", analyze: true) {
            results += try await connection.execute(statement)
        }
        let actual = try dialect.plan(from: results, analyze: true)
        #expect(actual.isActual && actual.nodes.count == 8)
        #expect(server.statements.suffix(4).first == "ALTER SESSION SET USE_CACHED_RESULT = FALSE")

        let profile = try await SnowflakeExplain.profile(ofQuery: "q-7", sql: "SELECT …", elapsedMs: 400, on: connection)
        #expect(server.statements.last?.contains("GET_QUERY_OPERATOR_STATS('q-7')") == true)
        #expect(profile.statements.first?.text == "SELECT …" && profile.nodes.first { $0.operation == "Join" }?.actualTimeMs == 100)

        let estimated = try dialect.plan(from: try await connection.execute(dialect.explainScript(for: "SELECT 1", analyze: false)[0]), analyze: false)
        #expect(estimated.nodes.count == 6)
        await connection.close()
        await session.disconnect()
    }

    @Test("Explaining on a console's connection: an actual plan of a DELETE runs it in a transaction that's rolled back, reading its statistics by ID")
    func explainOnConnection() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            if sql.hasPrefix("EXPLAIN") { return Server.rows([Server.column("content", "text")], [[Self.explain]]) }
            if sql.contains("GET_QUERY_OPERATOR_STATS") { return Server.rows(Self.operatorColumns, Self.operators, queryID: "q-stats") }
            if sql.hasPrefix("DELETE") { return Server.rows([Server.column("number of rows deleted", "fixed", precision: 19, scale: 0)], [["2"]], queryID: "q-7", type: 0x3300) }
            return Server.rows([Server.column("status", "text")], [["Statement executed successfully."]], type: 0x4000)
        }
        let session = try await SnowflakeConnector().open(server.profile(), secrets: ConnectionSecrets(password: "x"))
        let connection = try await session.openSnowflakeConnection(to: "")
        let before = server.statements.count
        let actual = try await SnowflakeExplain.explain("DELETE FROM T WHERE ID < 3;", analyze: true, on: connection)
        #expect(actual.plan.isActual && actual.wasRolledBack && actual.results.first?.rowsAffected == 2)
        #expect(Array(server.statements.dropFirst(before)) == ["ALTER SESSION SET USE_CACHED_RESULT = FALSE", "BEGIN", "DELETE FROM T WHERE ID < 3",
                                                               SnowflakeExplain.operatorStatsSQL(queryID: "q-7"), "ROLLBACK", "ALTER SESSION UNSET USE_CACHED_RESULT"])
        let estimated = try await SnowflakeExplain.explain("explain SELECT 1", analyze: false, on: connection)
        #expect(!estimated.plan.isActual && server.statements.last == "EXPLAIN USING JSON SELECT 1" && estimated.plan.statements.first?.text == "SELECT 1")
        await #expect(throws: SnowflakePlanError.self) { try await SnowflakeExplain.explain("CREATE TABLE T (A INT)", analyze: true, on: connection) }
        #expect(SnowflakeExplain.firstWord("  /* x */ (SELECT 1)") == "SELECT" && SnowflakeExplain.isPlanText(Self.explain) && !SnowflakeExplain.isPlanText("{}"))
        await connection.close()
        await session.disconnect()
    }
}
