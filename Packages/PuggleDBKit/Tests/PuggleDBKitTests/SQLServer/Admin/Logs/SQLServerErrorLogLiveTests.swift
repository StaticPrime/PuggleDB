import Foundation
import Testing
@testable import PuggleDBKit

/// The error logs against real servers: archives, pages newest first that join without gaps or repeats, a search,
/// Agent’s log, and an integrity check found in the log.
@Suite("Live: SQL Server error log", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerErrorLogLiveTests {
    @Test("Pages of the current log run newest first and the next page starts where the last ended, on SQL Server 2022 and 2025: catches the log’s dates read in the wrong time zone or order",
          arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func paging(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        let session = try await SQLServerLive.session(for: server, database: "master")
        let archives = try await SQLServerErrorLog.archives(session: session)
        #expect(archives.first?.number == 0 && archives.allSatisfy { $0.date != nil })
        let first = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 25), session: session)
        #expect(first.entries.count == 25 && first.next != nil)
        #expect(zip(first.entries, first.entries.dropFirst()).allSatisfy { $0.date >= $1.date })
        #expect(first.entries.allSatisfy { $0.date > Date().addingTimeInterval(-86_400 * 365) && $0.date < Date().addingTimeInterval(3_600) })
        // Other suites write to the log while this runs, so the pages are checked against each other, not a later read.
        let second = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 25), after: first.next, session: session)
        let last = try #require(first.entries.last)
        #expect(second.entries.allSatisfy { $0.date <= last.date } && second.entries.first?.position == 25)
        let shown = Set(first.entries.map { "\($0.date.timeIntervalSince1970)|\($0.source)|\($0.message)" })
        #expect(second.entries.filter { shown.contains("\($0.date.timeIntervalSince1970)|\($0.source)|\($0.message)") }.isEmpty)
        let found = try await SQLServerErrorLog.entries(SQLServerLogQuery(search: ["Server"], pageSize: 10), session: session)
        #expect(!found.entries.isEmpty && found.entries.allSatisfy { $0.message.localizedCaseInsensitiveContains("Server") })
        let agent = try await SQLServerErrorLog.entries(SQLServerLogQuery(kind: .agent, pageSize: 5), session: session)
        #expect(agent.entries.allSatisfy { ["Error", "Warning", "Information"].contains($0.source) })
        await session.disconnect()
    }

    @Test("An integrity check of a scratch database is found in the error log by its name: catches a database’s checks missed by the search")
    func integrityCheckInTheLog() async throws {
        try await ServerAdminLive.withScratch("logs_checkdb") { session, database in
            _ = try await SQLServerHealth.checkIntegrity(of: database, session: session)
            let entries = try await SQLServerErrorLog.integrityCheckEntries(for: database, session: session)
            #expect(entries.contains { $0.message.contains("DBCC CHECKDB (\(database))") })
        }
    }
}
