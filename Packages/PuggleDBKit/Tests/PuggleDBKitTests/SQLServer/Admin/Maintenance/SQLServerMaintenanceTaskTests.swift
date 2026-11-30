import Foundation
import Testing
@testable import PuggleDBKit

/// The maintenance task: integrity checks, index maintenance under the task’s thresholds, statistics, read-only
/// connections and databases, failures along the way, damage found, and Stop.
@Suite("SQL Server maintenance task", .timeLimit(.minutes(1)))
struct SQLServerMaintenanceTaskTests {
    private static let id = TaskTest.id("box")

    private static let databaseColumns = ["name", "is_read_only", "has_access", "state_desc"]
    private static let fragmentationColumns = ["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count",
                                               "avg_fragmentation_in_percent", "avg_page_space_used_in_percent", "page_count", "record_count"]
    private static let statisticsColumns = ["schema_name", "table_name", "stats_name", "stats_id", "auto_created", "user_created", "no_recompute",
                                            "filter_definition", "is_incremental", "last_updated", "rows", "rows_sampled", "steps", "modification_counter",
                                            "persisted_sample_percent", "columns"]

    /// A server with `shop` (and the databases given), each answering the maintenance queries; `respond` comes first.
    private static func session(server: SQLServerServerInfo = ServerAdminTest.sql2022, isReadOnly: Bool = false,
                                databases: [RelationalRow] = [["shop", "0", "1", "ONLINE"]],
                                respond: @escaping @Sendable (String, String) -> [RelationalEvent]? = { _, _ in nil }) -> ServerAdminSession {
        ServerAdminSession(server: server, isReadOnly: isReadOnly) { sql, database in
            if let events = respond(sql, database) { return events }
            if sql.contains("FROM sys.databases AS d") { return ServerAdminTest.rows(databaseColumns, databases) }
            if sql.contains("DBCC CHECKDB") { return [] }
            if sql.contains("sys.dm_db_index_physical_stats") {
                return ServerAdminTest.rows(fragmentationColumns, [
                    ["dbo", "orders", "PK_orders", "1", "CLUSTERED", "1", "1", "45", nil, "9000", nil],
                    ["dbo", "orders", "IX_orders_customer", "2", "NONCLUSTERED", "1", "1", "12", nil, "4000", nil],
                    ["dbo", "orders", "IX_fine", "3", "NONCLUSTERED", "1", "1", "1", nil, "4000", nil],
                    ["dbo", "lines", "IX_small", "4", "NONCLUSTERED", "1", "1", "90", nil, "20", nil],
                ])
            }
            if sql.contains("sys.dm_db_column_store_row_group_physical_stats") { return ServerAdminTest.rows(["index_name"], []) }
            if sql.contains("FROM sys.stats AS s") {
                return ServerAdminTest.rows(statisticsColumns, [
                    ["dbo", "orders", "PK_orders", "1", "0", "0", "0", nil, "0", nil, "100", "100", "10", "500", nil, nil],
                    ["dbo", "orders", "IX_orders_customer", "2", "0", "0", "0", nil, "0", nil, "100", "100", "10", "40", nil, nil],
                    ["dbo", "orders", "_WA_Sys_total", "5", "1", "0", "0", nil, "0", nil, "100", "100", "10", "0", nil, nil],
                ])
            }
            if sql.contains("ALTER INDEX") || sql.contains("UPDATE STATISTICS") || sql.contains("sp_updatestats") { return [] }
            return ServerAdminTest.error("Not scripted: \(sql)")
        }
    }

    private static func run(_ task: SQLServerMaintenanceTask, on session: ServerAdminSession, stop: TransferStopSignal = TransferStopSignal()) async -> TaskRun {
        let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session }, calendar: TaskTest.newYork,
                                now: { TaskTest.runTime })
        return await runner.run(TaskDefinition(name: "Maintenance", job: .sqlServerMaintenance(task)), scheduled: true, stop: stop)
    }

    @Test("A run checks, then rebuilds or reorganizes what the thresholds call for, then updates stale statistics but not those a rebuild refreshed: catches a full-scan update right after a rebuild")
    func fullRun() async throws {
        let session = Self.session()
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"], statisticsFullScan: true), on: session)
        #expect(run.outcome == .succeeded && run.failed == 0 && run.documents == 4)
        let sent = session.sentSQL.filter { !$0.contains("SELECT") }
        #expect(sent == [
            "DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS",
            "ALTER INDEX [PK_orders] ON [dbo].[orders] REBUILD",
            "ALTER INDEX [IX_orders_customer] ON [dbo].[orders] REORGANIZE",
            "UPDATE STATISTICS [dbo].[orders] [IX_orders_customer] WITH FULLSCAN",
        ])
        #expect(session.calls.filter { !$0.sql.contains("FROM sys.databases") }.allSatisfy { $0.database == "shop" })
        #expect(run.output == """
            shop: DBCC CHECKDB found no problems in shop.
            shop: rebuilt 1 index and reorganized 1 index.
            shop: updated 1 statistics object with a full scan.
            """)
    }

    @Test("Without databases named, every user database the login can open is maintained, and named ones that can’t be are issues: catches master rebuilt by a nightly task")
    func whichDatabases() async throws {
        let session = Self.session(databases: [["shop", "0", "1", "ONLINE"], ["archive", "1", "1", "ONLINE"], ["locked", "0", "0", "ONLINE"], ["old", "0", "1", "OFFLINE"]])
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, maintainsIndexes: false, updatesStatistics: false), on: session)
        let query = try #require(session.sentSQL.first)
        #expect(query.contains("d.name NOT IN (N'master', N'tempdb', N'model', N'msdb') AND d.source_database_id IS NULL"))
        #expect(session.sentSQL.filter { $0.hasPrefix("DBCC") } == ["DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS",
                                                                     "DBCC CHECKDB (N'archive') WITH NO_INFOMSGS, ALL_ERRORMSGS"])
        #expect(run.issues == ["locked: This login can’t open the database, so it wasn’t maintained."] && run.failed == 1 && run.outcome == .succeeded)

        let named = Self.session(databases: [["shop", "0", "1", "ONLINE"]])
        let missing = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop", "gone"], checksIntegrity: true, maintainsIndexes: false,
                                                             updatesStatistics: false), on: named)
        #expect(missing.issues == ["gone: The server has no database by this name, or this login can’t see it."])
        #expect(named.sentSQL.first?.contains("d.name IN (N'shop', N'gone')") == true)
    }

    @Test("Damage found by an integrity check fails the run with its summary, and the rest is still done: catches corruption reported as a successful night")
    func damage() async throws {
        let session = Self.session { sql, _ in
            guard sql.hasPrefix("DBCC CHECKDB") else { return nil }
            return [.message(Scripted.error("Table error: …", number: 8928)),
                    .message(Scripted.error("CHECKDB found 0 allocation errors and 1 consistency errors in database 'shop'.", number: 8989))]
        }
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"]), on: session)
        #expect(run.outcome == .failed("DBCC CHECKDB found 0 allocation errors and 1 consistency error in shop."))
        #expect(session.sentSQL.contains("EXEC sys.sp_updatestats") && run.issues.first?.hasPrefix("shop: DBCC CHECKDB found") == true)
    }

    @Test("A statement that fails is an issue and the run goes on: catches one locked table ending a night’s maintenance")
    func failuresGoOn() async throws {
        let session = Self.session { sql, _ in
            sql.contains("REBUILD") ? ServerAdminTest.error("Lock request time out period exceeded.", number: 1222) : nil
        }
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"], checksIntegrity: false), on: session)
        #expect(run.outcome == .succeeded && run.failed == 1 && run.documents == 2)
        #expect(run.issues == ["shop, dbo.orders.PK_orders: Lock request time out period exceeded."])
        #expect(session.sentSQL.contains("EXEC sys.sp_updatestats"))
    }

    @Test("A read-only connection runs only integrity checks, and a read-only database is checked but left as it is: catches index maintenance tried where it can’t write")
    func readOnly() async throws {
        let readOnly = Self.session(isReadOnly: true)
        let refused = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"]), on: readOnly)
        #expect(refused.failure?.contains("read-only") == true && readOnly.calls.isEmpty)
        let checking = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"], maintainsIndexes: false, updatesStatistics: false),
                                      on: Self.session(isReadOnly: true))
        #expect(checking.outcome == .succeeded && checking.documents == 1)

        let archive = Self.session(databases: [["archive", "1", "1", "ONLINE"]])
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["archive"]), on: archive)
        #expect(run.documents == 1 && archive.sentSQL.filter { !$0.contains("SELECT") } == ["DBCC CHECKDB (N'archive') WITH NO_INFOMSGS, ALL_ERRORMSGS"])
        #expect(run.output?.contains("read-only") == true)
    }

    @Test("Rebuilds run online where the edition allows, with PHYSICAL_ONLY checks when asked, and a task with nothing to do says so: catches ONLINE = ON sent to Standard edition")
    func optionsAndEditions() async throws {
        let task = SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"], physicalOnly: true, rebuildsOnline: true, updatesStatistics: false)
        let enterprise = Self.session()
        _ = await Self.run(task, on: enterprise)
        #expect(enterprise.sentSQL.contains("ALTER INDEX [PK_orders] ON [dbo].[orders] REBUILD WITH (ONLINE = ON)"))
        #expect(enterprise.sentSQL.contains("DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS, PHYSICAL_ONLY"))
        let standard = Self.session(server: ServerAdminTest.standard2022)
        _ = await Self.run(task, on: standard)
        #expect(standard.sentSQL.contains("ALTER INDEX [PK_orders] ON [dbo].[orders] REBUILD"))
        let nothing = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, checksIntegrity: false, maintainsIndexes: false, updatesStatistics: false),
                                     on: Self.session())
        #expect(nothing.failure?.hasPrefix("The task has nothing to do") == true)
    }

    @Test("Stop ends the run between operations: catches a stopped task that goes on rebuilding")
    func stopping() async throws {
        let stop = TransferStopSignal()
        stop.stop()
        let session = Self.session()
        let run = await Self.run(SQLServerMaintenanceTask(connectionID: Self.id, databases: ["shop"]), on: session, stop: stop)
        #expect(run.outcome == .stopped && session.sentSQL.allSatisfy { $0.contains("SELECT") })
    }
}
