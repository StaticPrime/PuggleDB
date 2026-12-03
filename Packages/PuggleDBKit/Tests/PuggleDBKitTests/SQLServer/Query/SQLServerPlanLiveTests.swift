import Foundation
import Testing
@testable import PuggleDBKit

/// Plans asked for and read from real servers, each test in a scratch database of its own.
@Suite("Live: SQL Server plans", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerPlanLiveTests {
    /// Customers and their orders, enough of them for the optimizer to want an index.
    static let setup = """
        CREATE TABLE dbo.Customers (id int NOT NULL PRIMARY KEY, name nvarchar(40) NOT NULL, country char(2) NOT NULL);
        CREATE TABLE dbo.Orders (id int IDENTITY NOT NULL PRIMARY KEY, customer_id int NOT NULL, total decimal(10, 2) NOT NULL, note nvarchar(100) NULL);
        INSERT INTO dbo.Customers (id, name, country)
            SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), N'customer', 'US' FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
        INSERT INTO dbo.Orders (customer_id, total)
            SELECT TOP (50000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 2000 + 1, 10 FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
        """

    static let join = "SELECT o.id, c.name FROM dbo.Orders AS o JOIN dbo.Customers AS c ON c.id = o.customer_id WHERE o.customer_id = 7 AND o.total > 5"

    /// The live servers this run has.
    static var servers: [SQLServerLive.Server] { [.sql2022, .sql2025].filter(SQLServerLive.isAvailable) }

    @Test("An estimated join reads as its operators, with a missing index whose CREATE INDEX runs, and the console is left out of SHOWPLAN mode: catches a script the server refuses")
    func estimated() async throws {
        for server in Self.servers {
            try await SQLServerLive.withScratchDatabase("plan_estimated", on: server) { session, database in
                _ = try await session.execute(Self.setup, in: database)
                let connection = try await session.openConnection(to: database)
                let dialect = SQLServerDialect(server: session.server)
                let explanation = try await SQLServerShowplan.explain(Self.join, analyze: false, dialect: dialect, on: connection)
                let plan = explanation.plan
                #expect(!plan.isActual && plan.statements.count == 1 && plan.statements[0].kind == "SELECT" && plan.statements[0].costShare == 1)
                #expect(plan.nodes.contains { $0.object == "dbo.Orders" } && plan.nodes.contains { $0.object == "dbo.Customers" })
                #expect(plan.nodes.allSatisfy { $0.estimatedRows != nil && $0.operatorCost != nil && $0.actualRows == nil })
                let index = try #require(plan.statements[0].missingIndexes.first, "\(server)")
                #expect(index.table == "Orders" && index.equality == ["customer_id"] && index.database == database)
                _ = try await connection.execute(index.createStatement)
                // SHOWPLAN_XML is off again: a query returns its rows, not a plan.
                let one = try await connection.query("SELECT 1 AS one")
                #expect(one.columns.map(\.name) == ["one"])
                await connection.close()
                #expect(try SQLServerShowplan.plan(fromXML: plan.source).statements.count == 1)
            }
        }
    }

    @Test("An actual plan runs the batch inside a transaction that’s rolled back, with rows per execution and each step’s own time: catches an explained DELETE that deletes")
    func actual() async throws {
        for server in Self.servers {
            try await SQLServerLive.withScratchDatabase("plan_actual", on: server) { session, database in
                _ = try await session.execute(Self.setup, in: database)
                let connection = try await session.openConnection(to: database)
                let sql = "DELETE FROM dbo.Orders WHERE customer_id = 7;\nSELECT COUNT(*) AS remaining FROM dbo.Orders;"
                let explanation = try await SQLServerShowplan.explain(sql, analyze: true, dialect: SQLServerDialect(server: session.server), on: connection)
                #expect(explanation.wasRolledBack && explanation.plan.isActual && explanation.plan.statements.count >= 2)
                let remaining = try #require(explanation.results.first { $0.hasResultSet })
                #expect(remaining.rows.first?.first == "49975")
                let delete = try #require(explanation.plan.statements.first { $0.kind == "DELETE" })
                #expect(delete.root.map { $0.actualRows != nil && $0.actualExecutions != nil } == true && delete.executionTime != nil)
                #expect(delete.nodes.allSatisfy { ($0.actualTimeMs ?? 0) >= 0 })
                let shares = explanation.plan.statements.compactMap(\.costShare).reduce(0, +)
                #expect(abs(shares - 1) < 0.000_1)
                // OPEN is a reserved word, so the column has another name.
                #expect(try await connection.query("SELECT @@TRANCOUNT AS open_transactions").rows.first?.first == "0")
                await connection.close()
                #expect(try await session.query("SELECT COUNT(*) FROM dbo.Orders", in: database).rows.first?.first == "50000")
            }
        }
    }

    /// SQL Server 2022 and 2025 plan the statements on a temp table the batch makes, though the estimate doesn’t run
    /// the CREATE (older servers refuse with error 208, which `SQLServerShowplan.problem(with:sql:)` explains).
    @Test("An estimated plan of a batch that makes its own temp table plans the statements that use it on SQL Server 2022 and 2025, and so does the actual plan: catches a batch the server can plan refused")
    func temporaryTable() async throws {
        for server in Self.servers {
            try await SQLServerLive.withScratchDatabase("plan_temp", on: server) { session, database in
                let connection = try await session.openConnection(to: database)
                let sql = "CREATE TABLE #parts (id int);\nINSERT INTO #parts VALUES (1);\nSELECT * FROM #parts;"
                let estimated = try await SQLServerShowplan.explain(sql, analyze: false, on: connection)
                #expect(estimated.plan.statements.map(\.kind) == ["CREATE TABLE", "INSERT", "SELECT"], "\(server)")
                #expect(estimated.plan.statements.dropFirst().allSatisfy { $0.root != nil }, "\(server)")
                let actual = try await SQLServerShowplan.explain(sql, analyze: true, on: connection)
                #expect(actual.plan.statements.contains { $0.kind == "SELECT" })
                await connection.close()
            }
        }
    }

    @Test("A procedure’s estimated plan lists its statements after the EXEC, and the same query’s plans match by their shape: catches a plan with only the EXEC")
    func proceduresAndComparison() async throws {
        try await SQLServerLive.withScratchDatabase("plan_procedure") { session, database in
            _ = try await session.execute(Self.setup, in: database)
            _ = try await session.execute("""
                CREATE PROCEDURE dbo.usp_customer_orders @customer int AS
                BEGIN
                    SELECT COUNT(*) FROM dbo.Orders WHERE customer_id = @customer;
                    IF @customer > 10 SELECT name FROM dbo.Customers WHERE id = @customer;
                END
                """, in: database)
            let connection = try await session.openConnection(to: database)
            let procedure = try await SQLServerShowplan.explain("EXEC dbo.usp_customer_orders @customer = 42", analyze: false, on: connection)
            #expect(procedure.plan.statements.count >= 3 && procedure.plan.statements.contains { $0.kind == "COND" })
            let first = try await SQLServerShowplan.explain(Self.join, analyze: false, on: connection)
            let second = try await SQLServerShowplan.explain(Self.join, analyze: false, on: connection)
            // The same query’s plans match as one region from the top.
            let match = try #require(SQLServerPlanComparison.compare(first.plan, second.plan).first?.matches.first)
            #expect(match.left == match.right && !match.left.isEmpty)
            await connection.close()
        }
    }
}

/// Live Query Statistics watching a real query run.
@Suite("Live: SQL Server live query statistics", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerLiveQueryStatisticsLiveTests {
    /// A query that runs far longer than the test watches it. The condition on every row keeps the optimizer from
    /// counting the cross join by multiplying each side’s count, which answers in a fraction of a second.
    static let longQuery = """
        SELECT COUNT_BIG(*) AS n FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b CROSS JOIN sys.all_objects AS c
        WHERE CHECKSUM(a.object_id, b.object_id, c.object_id) <> 0 OPTION (MAXDOP 1)
        """

    /// Runs the long query on a connection of its own, watches it, cancels it after two running readings, and returns
    /// every reading.
    private static func watch(_ session: any SQLServerSession, database: String, source: SQLServerLiveQueryStatistics.Source?,
                              before: [String]) async throws -> [SQLServerLivePlanSnapshot] {
        let connection = try await session.openConnection(database: database)
        for statement in before { _ = try await connection.execute(statement) }
        let running = Task {
            do {
                for try await _ in connection.run(longQuery) {}
            } catch {}
        }
        let live = SQLServerLiveQueryStatistics(session: session, database: database, processID: connection.processID, server: session.server, source: source)
        var snapshots: [SQLServerLivePlanSnapshot] = []
        for try await snapshot in live.snapshots(every: .milliseconds(400)) {
            snapshots.append(snapshot)
            if snapshots.filter({ $0.state == .running }).count == 2 { await connection.cancel() }
            if snapshots.count >= 60 { break }
        }
        _ = await running.value
        await connection.close()
        return snapshots
    }

    @Test("A running query’s operators show their rows and progress from the in-flight plan, and the stream ends when the query does: catches a stream that never ends")
    func inFlight() async throws {
        for server in [SQLServerLive.Server.sql2022, .sql2025] where SQLServerLive.isAvailable(server) {
            try await SQLServerLive.withScratchDatabase("live_stats", on: server) { session, database in
                let snapshots = try await Self.watch(session, database: database, source: nil, before: [])
                let running = try #require(snapshots.first { $0.state == .running }, "\(server)")
                #expect(running.source == .queryStatisticsXML && running.plan != nil && !running.progress.isEmpty)
                #expect(running.progress.values.contains { $0.actualRows > 0 } && (running.overallProgress ?? -1) >= 0)
                #expect(snapshots.last?.state == .finished)
            }
        }
    }

    @Test("SQL Server 2017’s way, the profiles laid over the cached plan, follows a query that profiles itself: catches the fallback reading nothing")
    func profiles() async throws {
        try await SQLServerLive.withScratchDatabase("live_profiles") { session, database in
            let snapshots = try await Self.watch(session, database: database, source: .queryProfiles, before: ["SET STATISTICS XML ON"])
            let running = try #require(snapshots.first { $0.state == .running })
            #expect(running.source == .queryProfiles && running.plan?.isActual == true)
            #expect(running.progress.values.contains { $0.actualRows > 0 && $0.state == .running })
            #expect(snapshots.last?.state == .finished)
        }
    }
}
