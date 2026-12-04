import Foundation
import Testing
@testable import PuggleDBKit

/// The standard reports: every one runs, says where it isn’t available, and builds the tables it makes itself.
@Suite("SQL Server reports", .timeLimit(.minutes(1)))
struct SQLServerReportsTests {
    /// Answers the reports’ own building blocks with rows, and anything else with empty result sets.
    private static func session(server: SQLServerServerInfo = ServerAdminTest.sql2022, defaultDatabase: String = "master") -> ServerAdminSession {
        ServerAdminSession(server: server, defaultDatabase: defaultDatabase) { sql, _ in
            if sql.contains("FROM sys.configurations") {
                return ServerAdminTest.rows(["configuration_id", "name", "value", "value_in_use", "minimum", "maximum", "is_dynamic", "is_advanced", "description"],
                                            [["1544", "max server memory (MB)", "4096", "4096", "128", "2147483647", "1", "1", ""],
                                             ["1539", "max degree of parallelism", "0", "0", "0", "32767", "1", "1", ""]])
            }
            if sql.contains("sys.dm_db_index_physical_stats") {
                return ServerAdminTest.rows(["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count",
                                             "avg_fragmentation_in_percent", "avg_page_space_used_in_percent", "page_count", "record_count"],
                                            [["dbo", "orders", "PK_orders", "1", "CLUSTERED", "1", "1", "42.56", nil, "5000", nil]])
            }
            if sql.contains("LastGoodCheckDbTime") {
                return ServerAdminTest.rows(["name", "last_good"], [["shop", "2026-11-28T02:00:00.000"], ["master", nil]])
            }
            if sql.contains("xp_readerrorlog") {
                return ServerAdminTest.rows(["utc_offset_seconds"], [["0"]])
                    + ServerAdminTest.rows(["LogDate", "ProcessInfo", "Text"], [["2026-11-28 02:00:03.000", "spid60", "DBCC CHECKDB (shop) … found 0 errors …"]])
            }
            if sql.contains("sys.dm_db_missing_index_details") {
                return ServerAdminTest.rows(["database_name", "schema_name", "table_name", "equality_columns", "inequality_columns", "included_columns",
                                             "user_seeks", "user_scans", "avg_total_user_cost", "avg_user_impact", "last_user_seek", "score"],
                                            [["shop", "dbo", "orders", "[customer_id]", nil, "[total]", "10", "0", "2", "50", nil, "1000"]])
            }
            if sql.contains("sys.traces") { return [] }
            return (0..<4).flatMap { _ in ServerAdminTest.rows(["Value"], []) }
        }
    }

    @Test("Every report runs and makes its sections, with charts only where they help: catches a report that throws on an empty server",
          arguments: SQLServerReport.allCases)
    func everyReportRuns(_ report: SQLServerReport) async throws {
        let session = Self.session()
        let result = try await SQLServerReports.run(report, database: "shop", session: session)
        #expect(!result.sections.isEmpty && result.report == report)
        #expect(result.database == (report.scope == .database ? "shop" : nil))
        let expected: [SQLServerReport: Int] = [.serverDashboard: 3, .memoryConsumption: 4, .diskUsage: 3, .backupAndRestoreEvents: 3, .databaseConsistencyHistory: 2]
        #expect(result.sections.count == expected[report] ?? 1, "\(report)")
        if report.scope == .database, report != .backupAndRestoreEvents, report != .schemaChangesHistory, report != .databaseConsistencyHistory {
            #expect(session.calls.allSatisfy { $0.database == "shop" }, "\(report)")
        }
    }

    @Test("Azure SQL Database doesn’t offer the reports about the server it runs on or the default trace: catches a menu of reports that fail on Azure")
    func azureReports() async throws {
        let azure = ServerAdminTest.azure
        #expect(SQLServerReports.reports(for: .server, server: azure) == [.blockingTransactions, .topTransactionsByAge, .topQueriesByAverageCPU,
                                                                          .topQueriesByAverageIO, .topQueriesByTotalCPU, .topQueriesByTotalIO,
                                                                          .objectExecutionStatistics, .missingIndexes])
        #expect(!SQLServerReports.reports(for: .database, server: azure).contains(.schemaChangesHistory))
        #expect(SQLServerReports.reports(for: .server, server: ServerAdminTest.sql2022).count == 10)
        let session = Self.session(server: azure, defaultDatabase: "shop")
        await #expect(throws: DatabaseError.self) { try await SQLServerReports.run(.serverDashboard, session: session) }
        let backups = try await SQLServerReports.run(.backupAndRestoreEvents, database: "shop", session: session)
        #expect(backups.sections.map(\.title) == ["Backups"] && session.sentSQL.last?.contains("sys.dm_database_backups") == true && backups.notes.count == 1)
        let history = try await SQLServerReports.run(.databaseConsistencyHistory, database: "shop", session: session)
        #expect(history.sections.map(\.title) == ["Last good check"])
    }

    @Test("Top queries rank by the column each report is named for and chart it: catches the average-CPU report sorted by total CPU")
    func topQueries() async throws {
        let session = Self.session()
        for (report, order, column) in [(SQLServerReport.topQueriesByAverageCPU, "avg_cpu_ms", "Average CPU (ms)"), (.topQueriesByAverageIO, "avg_io", "Average I/O"),
                                        (.topQueriesByTotalCPU, "worker_us", "Total CPU (ms)"), (.topQueriesByTotalIO, "io", "Total I/O")] {
            let result = try await SQLServerReports.run(report, session: session)
            #expect(session.sentSQL.last?.contains("ORDER BY \(order) DESC") == true && session.sentSQL.last?.contains("ORDER BY r.\(order) DESC") == true)
            #expect(result.sections[0].chart == SQLServerReportChart(kind: .bar, labelColumn: "Query hash", valueColumns: [column]))
        }
    }

    @Test("The dashboard lists only settings changed from SQL Server’s defaults, and the tables made here have their columns: catches every setting listed as changed")
    func tablesMadeHere() async throws {
        let session = Self.session()
        let dashboard = try await SQLServerReports.run(.serverDashboard, session: session)
        let settings = dashboard.sections[1].table
        #expect(settings.columns.map(\.name) == ["Setting", "Configured", "Running", "Default"])
        #expect(settings.rows == [["max server memory (MB)", "4096", "4096", "2147483647"]])

        let physical = try await SQLServerReports.run(.indexPhysicalStatistics, database: "shop", session: session)
        #expect(physical.sections[0].table.rows.first?[5] == "42.6" && physical.sections[0].table.rows.first?[7] == "Rebuild")

        let consistency = try await SQLServerReports.run(.databaseConsistencyHistory, database: "shop", session: session)
        #expect(consistency.sections[0].table.rows == [["shop", "2026-11-28T02:00:00.000"]])
        #expect(consistency.sections[1].table.rows.first?[1]?.hasPrefix("DBCC CHECKDB (shop)") == true)

        let missing = try await SQLServerReports.run(.missingIndexes, session: session)
        #expect(missing.sections[0].table.rows.first?.last == "CREATE NONCLUSTERED INDEX [IX_orders_customer_id] ON [dbo].[orders] ([customer_id]) INCLUDE ([total])")
    }

    @Test("Consistency history finds the database’s last good check as the server compares its name: “SHOP” finds “shop” under the usual collations, and under a binary one only the database written as asked: catches an empty history for a name in capitals, or two databases whose names differ only in how an accent is written listed together")
    func consistencyHistoryNames() async throws {
        /// A server whose last good checks are `checks` (name, time).
        func session(_ server: SQLServerServerInfo, _ checks: [RelationalRow]) -> ServerAdminSession {
            ServerAdminSession(server: server) { sql, _ in
                if sql.contains("LastGoodCheckDbTime") { return ServerAdminTest.rows(["name", "last_good"], checks) }
                if sql.contains("xp_readerrorlog") {
                    return ServerAdminTest.rows(["utc_offset_seconds"], [["0"]]) + ServerAdminTest.rows(["LogDate", "ProcessInfo", "Text"], [])
                }
                return (0..<4).flatMap { _ in ServerAdminTest.rows(["Value"], []) }
            }
        }
        let usual = try await SQLServerReports.run(.databaseConsistencyHistory, database: "SHOP",
                                                   session: session(ServerAdminTest.sql2022, [["shop", "2026-11-28T02:00:00.000"], ["master", nil]]))
        #expect(usual.sections[0].table.rows == [["shop", "2026-11-28T02:00:00.000"]])

        var binaryServer = ServerAdminTest.sql2022
        binaryServer.collation = "Latin1_General_100_BIN2"
        let twins = ["caf\u{E9}", "cafe\u{301}"]
        let binary = try await SQLServerReports.run(.databaseConsistencyHistory, database: twins[1],
                                                    session: session(binaryServer, [[twins[0], "2026-11-27T02:00:00.000"], [twins[1], "2026-11-28T02:00:00.000"]]))
        let rows = binary.sections[0].table.rows
        #expect(rows.count == 1 && ScalarName.same(rows.first?.first.flatMap { $0 } ?? "", twins[1]) && rows.first?.last == "2026-11-28T02:00:00.000",
                "\(rows)")
    }

    @Test("Schema changes say when the default trace is off, and backups read msdb’s history for the database: catches an empty report with no reason")
    func schemaChangesAndBackups() async throws {
        let session = Self.session()
        let changes = try await SQLServerReports.run(.schemaChangesHistory, database: "shop", session: session)
        #expect(changes.sections[0].note?.contains("default trace is off") == true)
        #expect(session.sentSQL.last?.contains("t.DatabaseName = N'shop'") == true && session.calls.last?.database == "master")
        let backups = try await SQLServerReports.run(.backupAndRestoreEvents, database: "shop", session: session)
        #expect(backups.sections.map(\.title) == ["Backups", "By kind", "Restores"] && session.sentSQL.last?.contains("WHERE b.database_name = N'shop'") == true)
    }
}
