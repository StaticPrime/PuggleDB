import Foundation
import Testing
@testable import PuggleDBKit

/// Server Status against real servers: readings and rates, a real blocking chain whose sleeping head is stopped, waits,
/// file I/O, the plan cache and Query Store.
@Suite("Live: SQL Server server status", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerServerStatusLiveTests {
    @Test("Two readings make rates, waits and file I/O on SQL Server 2022 and 2025: catches a DMV column one version lacks",
          arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func readingsAndRates(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        try await ServerAdminLive.withScratch("status_rates", on: server) { session, database in
            let first = try await SQLServerServerStatus.sample(session: session)
            let waits = try await SQLServerServerStatus.waits(session: session)
            let files = try await SQLServerServerStatus.fileIO(session: session)
            try await Task.sleep(for: .milliseconds(1_200))
            let second = try await SQLServerServerStatus.sample(session: session)
            let laterWaits = try await SQLServerServerStatus.waits(session: session)
            let laterFiles = try await SQLServerServerStatus.fileIO(session: session)
            let rates = try #require(SQLServerServerStatus.rates(from: first, to: second))
            #expect((rates.processorTime ?? -1) >= 0 && rates.interval > 1 && (second.processorCount ?? 0) > 0 && second.batchRequests != nil)
            #expect(second.serverStart != nil && second.userSessions >= 1)
            #expect(SQLServerServerStatus.waitRates(from: waits, to: laterWaits) != nil && !laterWaits.finished.isEmpty)
            let fileRates = try #require(SQLServerServerStatus.fileIORates(from: files, to: laterFiles))
            #expect(fileRates.contains { $0.file.database == database && $0.file.logicalName != nil })
            let processes = try await SQLServerServerStatus.processes(session: session)
            #expect(processes.contains { $0.isOwnSession } && processes.contains { !$0.isUserProcess })
        }
    }

    @Test("A sleeping session holding a lock heads a real blocking chain, its waiter shows the lock it waits for, and stopping the head frees it: catches a head blocker missed because it runs nothing")
    func blockingChain() async throws {
        try await ServerAdminLive.withScratch("status_blocking") { session, database in
            try await ServerAdminLive.run("CREATE TABLE dbo.t (id int PRIMARY KEY, v int NOT NULL); INSERT dbo.t VALUES (1, 0);", in: database, session: session)
            let holder = try await session.openConnection(database: database)
            let waiter = try await session.openConnection(database: database)
            let holderID = holder.processID
            let waiterID = waiter.processID
            _ = try await holder.execute("BEGIN TRANSACTION; UPDATE dbo.t SET v = 1 WHERE id = 1;")
            let waiting = Task { try? await waiter.execute("SET LOCK_TIMEOUT 60000; UPDATE dbo.t SET v = 2 WHERE id = 1;") }
            var processes: [SQLServerProcess] = []
            for _ in 0..<60 {
                processes = try await SQLServerServerStatus.processes(session: session)
                if processes.contains(where: { $0.sessionID == waiterID && $0.blockedBy == holderID }) { break }
                try await Task.sleep(for: .milliseconds(250))
            }
            let holderRow = processes.first { $0.sessionID == holderID }
            let head = try #require(holderRow)
            // It’s this test’s own, or another session, whose number it has by now, would be stopped.
            try #require(head.isHeadBlocker && head.openTransactionCount >= 1 && head.blockedSessionCount == 1 && head.status == "sleeping")
            let chains = SQLServerServerStatus.blockingChains(in: processes)
            #expect(chains.contains { $0.process.sessionID == holderID && $0.waiters.contains { $0.process.sessionID == waiterID } })
            let locks = try await SQLServerServerStatus.locks(session: session)
            #expect(locks.contains { $0.sessionID == waiterID && $0.isWaiting })
            #expect(locks.contains { $0.sessionID == holderID && $0.mode == "X" && $0.resourceType == "KEY" })
            let details = try await SQLServerServerStatus.details(of: holderID, session: session)
            #expect(details.lastBatch != nil && details.locks.contains { $0.mode == "X" })
            try await SQLServerServerStatus.stop(head, session: session)
            _ = await waiting.value
            let after = try await ServerAdminLive.run("SELECT v FROM dbo.t WHERE id = 1", in: database, session: session)
            #expect(after.last?.rows.first?.first == "2")
            await holder.close()
            await waiter.close()
        }
    }

    @Test("The plan cache shows a query run between two readings with its text and plan, and Query Store is the source where it’s on: catches expensive queries without their statements")
    func expensiveQueries() async throws {
        try await ServerAdminLive.withScratch("status_queries") { session, database in
            try await ServerAdminLive.makeOrders(rows: 2_000, in: database, session: session)
            let before = try await SQLServerServerStatus.planCacheSnapshot(session: session)
            for _ in 0..<20 {
                try await ServerAdminLive.run("SELECT COUNT(*) FROM dbo.orders WHERE total > 10 AND note = 'x'", in: database, session: session)
            }
            try await Task.sleep(for: .milliseconds(1_100))
            let after = try await SQLServerServerStatus.planCacheSnapshot(session: session)
            let recent = try #require(SQLServerServerStatus.recentExpensiveQueries(from: before, to: after, limit: 200))
            let filled = try await SQLServerServerStatus.expensiveQueryTexts(recent, session: session)
            let ours = try #require(filled.first { $0.statement?.contains("dbo.orders WHERE total > 10") == true })
            #expect(ours.executionsPerMinute > 0 && ours.database == database && ours.planHandle != nil)
            let plan = try await SQLServerServerStatus.queryPlan(planHandle: ours.planHandle ?? "", statementStart: ours.statementStart,
                                                                 statementEnd: ours.statementEnd, session: session)
            #expect(plan?.contains("ShowPlanXML") == true)
            if case .queryStore = try await SQLServerServerStatus.expensiveQuerySource(for: database, session: session) {
                let rows = try await SQLServerServerStatus.queryStoreExpensiveQueries(in: database, session: session)
                #expect(rows.allSatisfy { $0.source == .queryStore(database: database) })
            }
            _ = try await SQLServerServerStatus.activeQueries(session: session)
            #expect(try await SQLServerServerStatus.livePlan(of: 32_000, session: session) == nil)
        }
    }
}
