import Foundation
import Testing
@testable import PuggleDBKit

/// The maintenance task against a real server, through the task runner: a scratch database checked, its indexes
/// maintained and its statistics updated.
@Suite("Live: SQL Server maintenance task", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerMaintenanceTaskLiveTests {
    @Test("A maintenance run checks a scratch database, maintains every index above the thresholds and updates statistics with a full scan: catches a task that fails on a real server")
    func maintenanceRun() async throws {
        try await ServerAdminLive.withScratch("maintenance") { session, database in
            try await ServerAdminLive.makeOrders(rows: 4_000, in: database, session: session)
            try await ServerAdminLive.run("DELETE dbo.orders WHERE id % 2 = 0; UPDATE dbo.orders SET total = total + 1;", in: database, session: session)
            let id = TaskTest.id("live")
            let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session }, calendar: TaskTest.newYork)
            let task = SQLServerMaintenanceTask(connectionID: id, databases: [database], reorganizeAbove: -1, rebuildAbove: 1_000, minimumPageCount: 1,
                                                rebuildsOnline: true, statisticsFullScan: true)
            let run = await runner.run(TaskDefinition(name: "Maintenance", job: .sqlServerMaintenance(task)), scheduled: false)
            #expect(run.outcome == .succeeded && run.failed == 0, "\(run.issues)")
            #expect(run.documents >= 3 && run.output?.contains("DBCC CHECKDB found no problems") == true && run.output?.contains("reorganized 2 indexes") == true)
        }
    }
}
