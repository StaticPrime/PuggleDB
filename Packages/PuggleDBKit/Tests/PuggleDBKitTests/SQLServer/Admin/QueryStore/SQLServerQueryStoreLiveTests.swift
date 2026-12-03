import Foundation
import Testing
@testable import PuggleDBKit

/// Query Store against a real server, in a scratch database: settings applied and read back, queries captured and
/// reported by every report, a plan forced and unforced, hints where the server has them, and a purge.
@Suite("Live: SQL Server Query Store", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerQueryStoreLiveTests {
    @Test("Settings apply, queries are captured and every report reads them, a plan is forced and unforced, and Query Store is purged: catches a report query the server refuses",
          arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func reports(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        try await SQLServerLive.withScratchDatabase("querystore", on: server) { session, database in
            let settings = SQLServerQueryStoreSettings(flushIntervalMinutes: 1, intervalLengthMinutes: 1, captureMode: .all)
            try await SQLServerQueryStore.apply(settings, database: database, session: session)
            let status = try await SQLServerQueryStore.status(in: database, session: session)
            #expect(status.settings.mode == .readWrite && status.settings.intervalLengthMinutes == 1 && status.settings.captureMode == .all)
            _ = try await session.execute("CREATE TABLE dbo.t (id int PRIMARY KEY, v nvarchar(100)); INSERT dbo.t VALUES (1, N'a'), (2, N'b');", in: database)
            // The server parameterizes a literal in a WHERE this simple and keeps that text (`(@1 tinyint)SELECT [v] FROM
            // [dbo].[t] WHERE [id]=@1`); with a variable, Query Store keeps the statement as written.
            for _ in 0..<15 {
                _ = try await session.execute("DECLARE @id int = 1; SELECT v FROM dbo.t WHERE id = @id; SELECT COUNT(*) FROM dbo.t;", in: database)
            }
            try await SQLServerQueryStore.run(SQLServerQueryStore.flushSQL(), in: database, action: "flush Query Store", session: session)
            let top = try await SQLServerQueryStore.topQueries(in: database, metric: .duration, statistic: .total, range: .lastHour, session: session)
            let query = try #require(top.first { $0.text.contains("dbo.t WHERE id") })
            #expect(query.executions >= 15 && query.planCount >= 1 && query.total >= query.maximum)
            _ = try await SQLServerQueryStore.topQueries(in: database, metric: .logicalReads, statistic: .average, session: session)
            _ = try await SQLServerQueryStore.topQueries(in: database, metric: .waitTime, statistic: .total, session: session)
            _ = try await SQLServerQueryStore.highVariationQueries(in: database, metric: .cpuTime, session: session)
            _ = try await SQLServerQueryStore.regressedQueries(in: database, metric: .duration, session: session)
            #expect(try await !SQLServerQueryStore.intervals(in: database, range: .lastDay, session: session).isEmpty)
            let categories = try await SQLServerQueryStore.waitCategories(in: database, range: .lastDay, session: session)
            if let category = categories.first { _ = try await SQLServerQueryStore.queries(waitingIn: category.category, in: database, session: session) }
            let points = try await SQLServerQueryStore.planSummary(of: query.queryID, in: database, range: .lastHour, session: session)
            #expect(!points.isEmpty)
            let plan = try #require(try await SQLServerQueryStore.plans(of: query.queryID, in: database, session: session).first)
            #expect(try await SQLServerQueryStore.planXML(plan.planID, in: database, session: session)?.contains("ShowPlanXML") == true)
            #expect(try await SQLServerQueryStore.queryText(query.queryID, in: database, session: session)?.contains("dbo.t") == true)
            #expect(try await SQLServerQueryStore.findQueries(containing: "dbo.t WHERE", in: database, session: session).contains { $0.queryID == query.queryID })
            try await SQLServerQueryStore.run(SQLServerQueryStore.forcePlanSQL(query: query.queryID, plan: plan.planID, server: session.server), in: database,
                                              action: "force the plan", session: session)
            #expect(try await SQLServerQueryStore.forcedPlans(in: database, session: session).first?.plan.planID == plan.planID)
            try await SQLServerQueryStore.run(SQLServerQueryStore.unforcePlanSQL(query: query.queryID, plan: plan.planID), in: database, action: "unforce the plan", session: session)
            #expect(try await SQLServerQueryStore.forcedPlans(in: database, session: session).isEmpty)
            if SQLServerQueryStore.hintsUnavailableReason(server: session.server) == nil {
                try await SQLServerQueryStore.run(SQLServerQueryStore.setHintsSQL(query: query.queryID, hints: "OPTION(RECOMPILE)"), in: database, action: "set hints",
                                                  session: session)
                #expect(try await SQLServerQueryStore.hints(in: database, session: session).first?.hints == "OPTION(RECOMPILE)")
                try await SQLServerQueryStore.run(SQLServerQueryStore.clearHintsSQL(query: query.queryID), in: database, action: "clear hints", session: session)
            }
            try await SQLServerQueryStore.purge(database: database, session: session)
            #expect(try await SQLServerQueryStore.topQueries(in: database, metric: .duration, session: session).isEmpty)
        }
    }
}
