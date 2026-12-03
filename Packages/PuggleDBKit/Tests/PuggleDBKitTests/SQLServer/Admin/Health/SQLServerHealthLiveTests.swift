import Foundation
import Testing
@testable import PuggleDBKit

/// Health against real servers: fragmentation and maintenance statements that run, index usage, missing indexes,
/// statistics and their updates, and an integrity check with its last good time.
@Suite("Live: SQL Server health", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerHealthLiveTests {
    @Test("Fragmentation reads every index of a real table in each scan mode, and the REBUILD and REORGANIZE it writes run: catches maintenance statements the server refuses")
    func indexes() async throws {
        try await ServerAdminLive.withScratch("health_indexes") { session, database in
            try await ServerAdminLive.makeOrders(rows: 5_000, in: database, session: session)
            try await ServerAdminLive.run("DELETE dbo.orders WHERE id % 3 = 0", in: database, session: session)
            let orders = RelationalObjectRef(database: database, schema: "dbo", name: "orders")
            for mode in SQLServerScanMode.allCases {
                let list = try await SQLServerHealth.indexFragmentation(in: database, table: orders, mode: mode,
                                                                        thresholds: SQLServerIndexThresholds(reorganizeAbove: -1, rebuildAbove: 1_000, minimumPageCount: 1),
                                                                        session: session)
                #expect(Set(list.map(\.index)) == ["PK_orders", "IX_orders_customer"], "\(mode)")
                #expect(list.allSatisfy { $0.pageCount > 0 && $0.recommendation == .reorganize }, "\(mode)")
                #expect(list.allSatisfy { ($0.pageDensityPercent == nil) == (mode == .limited) }, "\(mode)")
            }
            let list = try await SQLServerHealth.indexFragmentation(in: database, table: orders, thresholds: SQLServerIndexThresholds(minimumPageCount: 1), session: session)
            try await SQLServerHealth.indexMaintenance(list, action: .reorganize, server: session.server).apply(session: session)
            try await SQLServerHealth.indexMaintenance(list, action: .rebuild, options: SQLServerIndexMaintenanceOptions(online: true, maxDegreeOfParallelism: 1,
                                                                                                                       sortsInTempDB: true, fillFactor: 90),
                                                       server: session.server).apply(session: session)
            try await ServerAdminLive.run("SELECT COUNT(*) FROM dbo.orders WHERE customer_id = 5", in: database, session: session)
            let usage = try await SQLServerHealth.indexUsage(in: database, session: session)
            #expect(usage.since != nil && usage.indexes.contains { $0.index == "PK_orders" && $0.isPrimaryKey && !$0.isUnused })
            _ = try await SQLServerHealth.missingIndexes(in: database, session: session)
        }
    }

    @Test("Statistics read with their columns and update with the sample asked for, and an integrity check passes and becomes the last good check: catches a CHECKDB summary misread as damage")
    func statisticsAndIntegrity() async throws {
        try await ServerAdminLive.withScratch("health_checks") { session, database in
            try await ServerAdminLive.makeOrders(rows: 2_000, in: database, session: session)
            try await ServerAdminLive.run("CREATE STATISTICS st_orders_total ON dbo.orders (total, customer_id)", in: database, session: session)
            let orders = RelationalObjectRef(database: database, schema: "dbo", name: "orders")
            try await SQLServerHealth.updateStatistics(of: orders, statistics: "st_orders_total", sample: .percent(50), persistSamplePercent: true).apply(session: session)
            try await SQLServerHealth.updateStatistics(of: orders, sample: .fullScan).apply(session: session)
            try await SQLServerHealth.updateAllStatistics(in: database).apply(session: session)
            let statistics = try await SQLServerHealth.statistics(in: database, table: orders, session: session)
            let created = try #require(statistics.first { $0.name == "st_orders_total" })
            #expect(created.columns == ["total", "customer_id"] && created.isUserCreated && created.rows == 2_000 && created.lastUpdated != nil)

            let started = Date().addingTimeInterval(-120)
            let result = try await SQLServerHealth.checkIntegrity(of: database, options: SQLServerIntegrityCheckOptions(dataPurity: true), session: session)
            #expect(!result.foundProblems && result.summary == "DBCC CHECKDB found no problems in \(database).")
            let physical = try await SQLServerHealth.checkIntegrity(of: database, options: SQLServerIntegrityCheckOptions(physicalOnly: true), session: session)
            #expect(!physical.foundProblems)
            let record = try #require(try await SQLServerHealth.lastGoodIntegrityChecks(session: session).first { $0.database == database })
            #expect((record.lastGoodCheck ?? .distantPast) > started)
        }
    }
}
