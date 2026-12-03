import Foundation
import Testing
@testable import PuggleDBKit

/// The standard reports against a real server: each one runs on a scratch database and gives its tables.
@Suite("Live: SQL Server reports", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerReportsLiveTests {
    @Test("Every report runs against SQL Server and gives tables with named columns: catches a report query the server refuses")
    func everyReport() async throws {
        try await ServerAdminLive.withScratch("reports") { session, database in
            try await ServerAdminLive.makeOrders(rows: 1_000, in: database, session: session)
            for report in SQLServerReport.allCases {
                let result = try await SQLServerReports.run(report, database: database, session: session)
                #expect(!result.sections.isEmpty, "\(report)")
                for section in result.sections where !section.table.rows.isEmpty {
                    #expect(section.table.columns.allSatisfy { !$0.name.isEmpty }, "\(report): \(section.title)")
                }
            }
            let dashboard = try await SQLServerReports.run(.serverDashboard, session: session)
            #expect(dashboard.sections[0].table.rows.count == 1)
            let disk = try await SQLServerReports.run(.diskUsageByTopTables, database: database, session: session)
            #expect(disk.sections[0].table.rows.contains { $0[1] == "orders" })
        }
    }
}
