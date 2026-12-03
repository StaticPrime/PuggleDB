import Foundation
import Testing
@testable import PuggleDBKit

/// Health: fragmentation and the maintenance it calls for, index usage, missing indexes, statistics and integrity checks.
@Suite("SQL Server health", .timeLimit(.minutes(1)))
struct SQLServerHealthTests {
    private static let orders = RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")

    private static let fragmentationColumns = ["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count",
                                               "avg_fragmentation_in_percent", "avg_page_space_used_in_percent", "page_count", "record_count"]

    @Test("Fragmentation follows the thresholds, small indexes are left alone, and columnstore is judged by its deleted rows: catches a 40-page index rebuilt every night")
    func fragmentation() async throws {
        let session = ServerAdminSession(replies: [
            ("sys.dm_db_index_physical_stats", ServerAdminTest.rows(Self.fragmentationColumns, [
                ["dbo", "orders", "PK_orders", "1", "CLUSTERED", "1", "1", "42.5", "61.2", "50000", "1200000"],
                ["dbo", "orders", "IX_orders_customer", "2", "NONCLUSTERED", "1", "1", "12", nil, "8000", nil],
                ["dbo", "orders", "IX_orders_created", "3", "NONCLUSTERED", "1", "1", "3", nil, "8000", nil],
                ["dbo", "lines", "IX_tiny", "4", "NONCLUSTERED", "1", "1", "88", nil, "40", nil],
            ])),
            ("sys.dm_db_column_store_row_group_physical_stats", ServerAdminTest.rows(
                ["schema_name", "table_name", "index_name", "index_id", "type_desc", "partition_number", "partition_count", "total_rows", "deleted_rows", "size_bytes"],
                [["dbo", "sales", "CCI_sales", "1", "CLUSTERED COLUMNSTORE", "2", "4", "1000000", "250000", "81920000"]])),
        ])
        let list = try await SQLServerHealth.indexFragmentation(in: "shop", table: Self.orders, mode: .sampled, session: session)
        #expect(list.map(\.recommendation) == [.rebuild, .reorganize, .none, .none, .reorganize])
        #expect(list[0].reason == "Fragmentation is 42.5%, above 30%. Its pages are 61.2% full." && list[0].pageDensityPercent == 61.2)
        #expect(list[3].reason.contains("too small"))
        let columnstore = list[4]
        #expect(columnstore.isColumnstore && columnstore.deletedRowsPercent == 25 && columnstore.pageCount == 10_000 && columnstore.partitionCount == 4)
        #expect(session.sentSQL[0].contains("sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'[dbo].[orders]'), NULL, NULL, 'SAMPLED')"))
        #expect(session.calls.allSatisfy { $0.database == "shop" })
        let strict = try await SQLServerHealth.indexFragmentation(in: "shop", thresholds: SQLServerIndexThresholds(reorganizeAbove: 2, rebuildAbove: 10, minimumPageCount: 10),
                                                                  session: session)
        #expect(strict.prefix(4).map(\.recommendation) == [.rebuild, .rebuild, .reorganize, .rebuild])
    }

    @Test("Maintenance writes REORGANIZE or REBUILD with only the options the edition allows, naming a partition where there are several: catches ONLINE = ON refused on Standard")
    func maintenance() {
        let big = SQLServerIndexFragmentation(table: Self.orders, index: "PK_orders", indexID: 1, kind: "CLUSTERED", recommendation: .rebuild)
        let medium = SQLServerIndexFragmentation(table: Self.orders, index: "IX_a", indexID: 2, recommendation: .reorganize)
        let partitioned = SQLServerIndexFragmentation(table: Self.orders, index: "IX_p", indexID: 3, partition: 3, partitionCount: 8, recommendation: .rebuild)
        let columnstore = SQLServerIndexFragmentation(table: Self.orders, index: "CCI", indexID: 4, isColumnstore: true, recommendation: .reorganize)
        let fine = SQLServerIndexFragmentation(table: Self.orders, index: "IX_ok", indexID: 5)
        let options = SQLServerIndexMaintenanceOptions(online: true, resumable: true, maxDegreeOfParallelism: 4, sortsInTempDB: true, fillFactor: 90,
                                                       compactsLargeValues: false)
        let enterprise = SQLServerHealth.indexMaintenance([big, medium, partitioned, columnstore, fine], options: options, server: ServerAdminTest.sql2022)
        #expect(enterprise.batches == [
            "ALTER INDEX [PK_orders] ON [dbo].[orders] REBUILD WITH (ONLINE = ON, RESUMABLE = ON, MAXDOP = 4, SORT_IN_TEMPDB = ON, FILLFACTOR = 90)",
            "ALTER INDEX [IX_a] ON [dbo].[orders] REORGANIZE WITH (LOB_COMPACTION = OFF)",
            "ALTER INDEX [IX_p] ON [dbo].[orders] REBUILD PARTITION = 3 WITH (ONLINE = ON, MAXDOP = 4, SORT_IN_TEMPDB = ON)",
            "ALTER INDEX [CCI] ON [dbo].[orders] REORGANIZE WITH (COMPRESS_ALL_ROW_GROUPS = ON)",
        ])
        #expect(enterprise.database == "shop" && enterprise.notes == ["A rebuild also updates the index’s statistics with a full scan."])
        let standard = SQLServerHealth.indexMaintenance([big], options: SQLServerIndexMaintenanceOptions(online: true), server: ServerAdminTest.standard2022)
        #expect(standard.batches == ["ALTER INDEX [PK_orders] ON [dbo].[orders] REBUILD"] && standard.notes.first?.contains("Enterprise") == true)
        #expect(!SQLServerHealth.supportsOnlineIndexOperations(server: ServerAdminTest.express2019) && SQLServerHealth.supportsOnlineIndexOperations(server: ServerAdminTest.azure))
        #expect(SQLServerHealth.indexMaintenance([fine], action: .reorganize, server: ServerAdminTest.sql2022).batches == ["ALTER INDEX [IX_ok] ON [dbo].[orders] REORGANIZE"])
        #expect(SQLServerHealth.indexMaintenance([fine], server: ServerAdminTest.sql2022).isEmpty)
    }

    @Test("Index usage reads since when it counts, unused nonclustered indexes stand out, and keys never do: catches a primary key offered for dropping")
    func indexUsage() async throws {
        let columns = ["schema_name", "table_name", "index_name", "index_id", "type_desc", "is_primary_key", "is_unique", "is_unique_constraint", "user_seeks",
                       "user_scans", "user_lookups", "user_updates", "last_user_seek", "last_user_scan", "last_user_lookup", "last_user_update", "size_kb"]
        let session = ServerAdminSession(replies: [("sys.dm_db_index_usage_stats", ServerAdminTest.rows(["since"], [["2026-11-20T00:00:00.000"]])
            + ServerAdminTest.rows(columns, [
                ["dbo", "orders", "IX_orders_old", "4", "NONCLUSTERED", "0", "0", "0", "0", "0", "0", "9000", nil, nil, nil, "2026-11-29T10:00:00.000", "2048"],
                ["dbo", "orders", "UQ_orders_ref", "5", "NONCLUSTERED", "0", "1", "1", "0", "0", "0", "9000", nil, nil, nil, nil, "512"],
                ["dbo", "orders", "PK_orders", "1", "CLUSTERED", "1", "1", "0", "120", "4", "0", "9000", nil, nil, nil, nil, "80000"],
            ]))])
        let report = try await SQLServerHealth.indexUsage(in: "shop", session: session)
        #expect(report.since == ServerAdminTest.utc("2026-11-20T00:00:00") && report.indexes.map(\.isUnused) == [true, false, false])
        #expect(report.indexes[2].reads == 124 && report.indexes[0].sizeKB == 2_048)
        #expect(SQLServerHealth.dropIndex(report.indexes[0]).batches == ["DROP INDEX [IX_orders_old] ON [dbo].[orders]"])
        #expect(!SQLServerIndexStatements.usageQuery(server: ServerAdminTest.azure).contains("sys.dm_os_sys_info"))
    }

    @Test("Missing indexes read their bracketed columns and come with a named CREATE INDEX: catches a column named with a bracket split in two")
    func missingIndexes() async throws {
        #expect(SQLServerIndexStatements.columnNames("[customer_id], [weird]]name], [created at]") == ["customer_id", "weird]name", "created at"])
        #expect(SQLServerIndexStatements.columnNames(nil).isEmpty)
        let session = ServerAdminSession(replies: [("sys.dm_db_missing_index_details", ServerAdminTest.rows(
            ["database_name", "schema_name", "table_name", "equality_columns", "inequality_columns", "included_columns", "user_seeks", "user_scans",
             "avg_total_user_cost", "avg_user_impact", "last_user_seek", "score"],
            [["shop", "dbo", "orders", "[customer_id]", "[created at]", "[total]", "1200", "3", "12.5", "88.1", nil, "1324920.75"]]))])
        let missing = try #require(try await SQLServerHealth.missingIndexes(in: "shop", session: session).first)
        #expect(missing.equalityColumns == ["customer_id"] && missing.inequalityColumns == ["created at"] && missing.includedColumns == ["total"])
        #expect(missing.createStatement == "CREATE NONCLUSTERED INDEX [IX_orders_customer_id_created_at] ON [dbo].[orders] ([customer_id], [created at]) INCLUDE ([total])")
        #expect(missing.score == 1_324_920.75 && missing.table == Self.orders)
        #expect(session.sentSQL[0].contains("WHERE d.database_id = DB_ID(N'shop')"))
        #expect(SQLServerHealth.createIndex(missing).database == "shop")
    }

    @Test("Statistics read their columns in order and how stale they are, and UPDATE STATISTICS writes the sample asked for: catches PERSIST_SAMPLE_PERCENT written with RESAMPLE")
    func statistics() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.stats AS s", ServerAdminTest.rows(
            ["schema_name", "table_name", "stats_name", "stats_id", "auto_created", "user_created", "no_recompute", "filter_definition", "is_incremental",
             "last_updated", "rows", "rows_sampled", "steps", "modification_counter", "persisted_sample_percent", "columns"],
            [["dbo", "orders", "IX_orders_customer", "2", "0", "0", "0", nil, "0", "2026-11-01T00:00:00.000", "100000", "25000", "200", "50000", "0",
              #"[{"n":"customer_id"},{"n":"created"}]"#],
             ["dbo", "orders", "_WA_Sys_00000003_1234", "3", "1", "0", "0", nil, "0", nil, nil, nil, nil, nil, nil, #"[{"n":"total"}]"#]]))])
        let list = try await SQLServerHealth.statistics(in: "shop", session: session)
        #expect(list[0].columns == ["customer_id", "created"] && list[0].modificationRatio == 0.5 && list[0].samplePercent == 25)
        #expect(list[1].isAutoCreated && list[1].modificationRatio == nil && list[1].lastUpdated == nil)
        #expect(SQLServerHealth.updateStatistics(of: Self.orders, statistics: "IX_orders_customer", sample: .percent(25), persistSamplePercent: true).batches
            == ["UPDATE STATISTICS [dbo].[orders] [IX_orders_customer] WITH SAMPLE 25 PERCENT, PERSIST_SAMPLE_PERCENT = ON"])
        #expect(SQLServerHealth.updateStatistics(of: Self.orders, sample: .resample, persistSamplePercent: true).batches == ["UPDATE STATISTICS [dbo].[orders] WITH RESAMPLE"])
        #expect(SQLServerHealth.updateStatistics(of: Self.orders, sample: .fullScan, noRecompute: true).batches
            == ["UPDATE STATISTICS [dbo].[orders] WITH FULLSCAN, NORECOMPUTE"])
        #expect(SQLServerHealth.updateStatistics(of: Self.orders).batches == ["UPDATE STATISTICS [dbo].[orders]"])
        #expect(SQLServerHealth.updateStatistics(of: Self.orders, sample: .rows(50_000)).batches == ["UPDATE STATISTICS [dbo].[orders] WITH SAMPLE 50000 ROWS"])
        #expect(SQLServerHealth.updateAllStatistics(in: "shop").batches == ["EXEC sys.sp_updatestats"])
    }

    @Test("An integrity check reads its summary and repair level from the messages, and damage is a result rather than an error: catches corruption shown as a failed connection")
    func integrityChecks() async throws {
        #expect(SQLServerHealth.integrityCheck(of: "shop", options: SQLServerIntegrityCheckOptions(physicalOnly: true, dataPurity: true, maxDegreeOfParallelism: 2)).batches
            == ["DBCC CHECKDB (N'shop') WITH NO_INFOMSGS, ALL_ERRORMSGS, PHYSICAL_ONLY, MAXDOP = 2"])
        #expect(SQLServerHealthStatements.checkStatement(database: "shop", options: SQLServerIntegrityCheckOptions(dataPurity: true, extendedLogicalChecks: true,
                                                                                                                   skipsNonclusteredIndexes: true, tableLock: true))
            == "DBCC CHECKDB (N'shop', NOINDEX) WITH NO_INFOMSGS, ALL_ERRORMSGS, DATA_PURITY, EXTENDED_LOGICAL_CHECKS, TABLOCK")

        let damaged = ServerAdminSession(replies: [("DBCC CHECKDB", [
            .message(Scripted.error("Table error: Object ID 901578250, index ID 1, partition ID 72057594043039744 … Page (1:280) is missing.", number: 8928)),
            .message(Scripted.error("CHECKDB found 0 allocation errors and 2 consistency errors in database 'shop'.", number: 8989)),
            .message(Scripted.error("repair_allow_data_loss is the minimum repair level for the errors found by DBCC CHECKDB (shop).", number: 8958)),
        ])])
        let result = try await SQLServerHealth.checkIntegrity(of: "shop", session: damaged)
        #expect(result.foundProblems && result.allocationErrors == 0 && result.consistencyErrors == 2 && result.repairLevel == "repair_allow_data_loss")
        #expect(result.errors.map(\.number) == [8928])
        #expect(result.summary == "DBCC CHECKDB found 0 allocation errors and 2 consistency errors in shop; REPAIR_ALLOW_DATA_LOSS is the least repair that fixes them.")
        #expect(damaged.calls[0].database == "shop" && damaged.calls[0].options.timeout == .seconds(86_400))

        let clean = ServerAdminSession(replies: [("DBCC CHECKDB", [])])
        let fine = try await SQLServerHealth.checkIntegrity(of: "shop", session: clean)
        #expect(!fine.foundProblems && fine.summary == "DBCC CHECKDB found no problems in shop.")
        let refused = ServerAdminSession(replies: [("DBCC CHECKDB", ServerAdminTest.error("User 'app' does not have permission to run DBCC checkdb for database 'shop'.",
                                                                                           number: 2571, level: 14))])
        await #expect(throws: DatabaseError.self) { try await SQLServerHealth.checkIntegrity(of: "shop", session: refused) }
    }

    @Test("An integrity check whose task is cancelled finds nothing out: catches a check cut short reported as “found no problems”")
    func cancelledIntegrityCheck() async {
        let session = ServerAdminSession { _, _ in
            // Cancelled just as the answer arrives.
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }
        let check = Task { try await SQLServerHealth.checkIntegrity(of: "shop", session: session) }
        await #expect(throws: CancellationError.self) { _ = try await check.value }
    }

    @Test("The last good integrity check is read per database, and SQL Server’s 1900 “never” reads as none: catches “last checked 126 years ago”")
    func lastGoodChecks() async throws {
        let session = ServerAdminSession(replies: [("LastGoodCheckDbTime", ServerAdminTest.rows(["name", "last_good"], [
            ["master", "2026-11-28T02:00:00.000"], ["shop", "1900-01-01T00:00:00.000"], ["scratch", nil],
        ]))])
        let records = try await SQLServerHealth.lastGoodIntegrityChecks(session: session)
        #expect(records == [SQLServerIntegrityCheckRecord(database: "master", lastGoodCheck: ServerAdminTest.utc("2026-11-28T02:00:00")),
                            SQLServerIntegrityCheckRecord(database: "shop"), SQLServerIntegrityCheckRecord(database: "scratch")])
    }

    @Test("A missing index’s columns are read whatever joins their brackets: catches two columns read as one")
    func joinedColumnNames() {
        for name in SQLServerJoinedMarks.texts(with: "]") {
            let quoted = SQLServerJoinedMarks.written(name, open: "[", close: "]")
            #expect(SQLServerIndexStatements.columnNames(quoted + ", [b]").map { SQLServerJoinedMarks.scalars($0) } == [SQLServerJoinedMarks.scalars(name), [0x62]], "\(SQLServerJoinedMarks.scalars(name) ?? [])")
        }
    }
}
