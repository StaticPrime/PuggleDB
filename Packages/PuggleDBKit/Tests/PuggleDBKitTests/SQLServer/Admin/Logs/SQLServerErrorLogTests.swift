import Foundation
import Testing
@testable import PuggleDBKit

/// The error logs: pages newest first with the search and range on the server, the cursor that continues them, the
/// fallback for servers that refuse that form, archives, and where there’s no log.
@Suite("SQL Server error log", .timeLimit(.minutes(1)))
struct SQLServerErrorLogTests {
    private static let offset = ServerAdminTest.rows(["utc_offset_seconds"], [["3600"]])

    private static func log(_ rows: [RelationalRow]) -> [RelationalEvent] {
        ServerAdminTest.rows(["LogDate", "ProcessInfo", "Text"], rows)
    }

    @Test("A page reads newest first in the server’s time made UTC, with the search and range sent to SQL Server, and stops when it’s full: catches a 50 MB log read whole for 500 lines")
    func firstPage() async throws {
        let session = ServerAdminSession(replies: [("sys.xp_readerrorlog", Self.offset + Self.log([
            ["2026-11-29 14:00:03.120", "Logon", "Login failed for user 'app'."],
            ["2026-11-29 14:00:01.000", "Logon", "Login failed for user 'bo'."],
            ["2026-11-29 14:00:01.000", "Logon", "Login failed for user 'cy'."],
            ["2026-11-29 13:59:00.000", "spid51", "Something older."],
        ]))])
        let query = SQLServerLogQuery(search: ["Login failed", "O'Brien", "ignored"], from: ServerAdminTest.utc("2026-11-29T00:00:00"), pageSize: 2)
        let page = try await SQLServerErrorLog.entries(query, session: session)
        #expect(page.entries.map(\.message) == ["Login failed for user 'app'.", "Login failed for user 'bo'."])
        #expect(page.entries[0].date == ServerAdminTest.utc("2026-11-29T13:00:03.120") && page.entries[0].source == "Logon" && page.entries[1].position == 1)
        #expect(page.next == SQLServerLogCursor(before: ServerAdminTest.utc("2026-11-29T13:00:01"), skip: 1, position: 2))
        let sql = session.sentSQL[0]
        #expect(sql.contains("EXEC sys.xp_readerrorlog 0, 1, N'Login failed', N'O''Brien', @start, @end, N'desc';"))
        #expect(sql.contains("@start datetime = DATEADD(second, @offset, CONVERT(datetime2, '2026-11-29T00:00:00.000', 126)), @end datetime = NULL"))
    }

    @Test("The next page starts at the cursor’s time and skips the entries already shown there: catches the same line on two pages, or a line lost between them")
    func nextPage() async throws {
        let session = ServerAdminSession { sql, _ in
            guard sql.contains("'2026-11-29T13:00:01.000'") else { return ServerAdminTest.error("Unexpected range: \(sql)") }
            return Self.offset + Self.log([
                ["2026-11-29 14:00:01.000", "Logon", "Login failed for user 'bo'."],
                ["2026-11-29 14:00:01.000", "Logon", "Login failed for user 'cy'."],
                ["2026-11-29 13:59:00.000", "spid51", "Something older."],
            ])
        }
        let cursor = SQLServerLogCursor(before: ServerAdminTest.utc("2026-11-29T13:00:01"), skip: 1, position: 2)
        let page = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 5), after: cursor, session: session)
        #expect(page.entries.map(\.message) == ["Login failed for user 'cy'.", "Something older."] && page.next == nil)
        #expect(page.entries.map(\.position) == [2, 3])
    }

    @Test("A page of one time carries the skip forward, so a burst of same-second lines pages through: catches paging stuck on a busy second")
    func samesecondBurst() async throws {
        let burst = (0..<5).map { ["2026-11-29 14:00:00.000", "spid9", "Line \($0)"] as RelationalRow }
        let session = ServerAdminSession(replies: [("sys.xp_readerrorlog", Self.offset + Self.log(burst))])
        let first = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 2), session: session)
        #expect(first.entries.map(\.message) == ["Line 0", "Line 1"] && first.next?.skip == 2)
        let second = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 2), after: first.next, session: session)
        #expect(second.entries.map(\.message) == ["Line 2", "Line 3"] && second.next?.skip == 4)
        let third = try await SQLServerErrorLog.entries(SQLServerLogQuery(pageSize: 2), after: second.next, session: session)
        #expect(third.entries.map(\.message) == ["Line 4"] && third.next == nil)
    }

    @Test("When the server refuses the long form, the log is read whole, filtered and turned newest first here: catches an empty Logs tab on a server that rejects the range")
    func fallback() async throws {
        let session = ServerAdminSession(replies: [
            ("sys.xp_readerrorlog", ServerAdminTest.error("Error executing extended stored procedure: Invalid Parameter Type", number: 22004)),
            ("sys.sp_readerrorlog", Self.offset + Self.log([
                ["2026-11-28 09:00:00.000", "Server", "Too old."],
                ["2026-11-29 09:00:00.000", "Server", "First."],
                ["2026-11-29 10:00:00.000", "Server", "Second."],
                ["2026-11-29 11:00:00.000", "Server", "Third."],
            ])),
        ])
        let query = SQLServerLogQuery(search: ["Server"], from: ServerAdminTest.utc("2026-11-29T00:00:00"), pageSize: 2)
        let page = try await SQLServerErrorLog.entries(query, session: session)
        #expect(page.entries.map(\.message) == ["Third.", "Second."] && page.next?.before == ServerAdminTest.utc("2026-11-29T09:00:00"))
        #expect(session.sentSQL[1].contains("EXEC sys.sp_readerrorlog 0, 1, N'Server', NULL;"))
        let rest = try await SQLServerErrorLog.entries(query, after: page.next, session: session)
        #expect(rest.entries.map(\.message) == ["First."] && rest.next == nil)
    }

    @Test("Without the permission the log needs, the sentence names it, and the fallback isn’t tried: catches a raw “EXECUTE permission denied”")
    func refused() async throws {
        let session = ServerAdminSession(replies: [("sys.xp_readerrorlog", ServerAdminTest.error("The EXECUTE permission was denied on the object 'xp_readerrorlog'.",
                                                                                                    number: 229, level: 14))])
        do {
            _ = try await SQLServerErrorLog.entries(session: session)
            Issue.record("A refused read went through.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("VIEW ANY ERROR LOG") == true)
        }
        #expect(session.calls.count == 1)
    }

    @Test("Agent’s log reads its error levels as words, and archives list with their dates in UTC: catches Agent entries labeled 1, 2 and 3")
    func agentLogAndArchives() async throws {
        let session = ServerAdminSession(replies: [
            ("sys.xp_readerrorlog 0, 2", Self.offset + ServerAdminTest.rows(["LogDate", "ErrorLevel", "Text"], [
                ["2026-11-29 14:00:00.000", "1", "Job failed."], ["2026-11-29 13:00:00.000", "3", "Agent started."]])),
            ("sys.xp_enumerrorlogs 1", Self.offset + ServerAdminTest.rows(["Archive #", "Date", "Log File Size (Byte)"], [
                ["1", "2026-11-28 23:59:00.000", "40960"], ["0", "2026-11-29 14:00:00.000", "8192"]])),
        ])
        let agent = try await SQLServerErrorLog.entries(SQLServerLogQuery(kind: .agent), session: session)
        #expect(agent.entries.map(\.source) == ["Error", "Information"] && agent.entries.allSatisfy { $0.kind == .agent })
        let archives = try await SQLServerErrorLog.archives(session: session)
        #expect(archives == [SQLServerLogArchive(number: 0, date: ServerAdminTest.utc("2026-11-29T13:00:00"), sizeBytes: 8192),
                             SQLServerLogArchive(number: 1, date: ServerAdminTest.utc("2026-11-28T22:59:00"), sizeBytes: 40_960)])
        #expect(archives[1].displayName == "Archive #1")
        let readOnly = ServerAdminSession(isReadOnly: true, replies: [])
        #expect(try await SQLServerErrorLog.archives(session: readOnly) == [SQLServerLogArchive(number: 0)] && readOnly.calls.isEmpty)
    }

    @Test("Archive dates read as the server lists them, month first with or without seconds or AM/PM, and the current log is listed even when the server leaves it out: catches every archive dated nothing")
    func archiveDates() async throws {
        let session = ServerAdminSession(replies: [
            ("sys.xp_enumerrorlogs 1", Self.offset + ServerAdminTest.rows(["Archive #", "Date", "Log File Size (Byte)"], [
                ["2", "11/28/2026  09:05", "100"], ["1", "11/29/2026 11:30:15 PM", "200"]])),
        ])
        let archives = try await SQLServerErrorLog.archives(session: session)
        #expect(archives == [SQLServerLogArchive(number: 0), SQLServerLogArchive(number: 1, date: ServerAdminTest.utc("2026-11-29T22:30:15"), sizeBytes: 200),
                             SQLServerLogArchive(number: 2, date: ServerAdminTest.utc("2026-11-28T08:05:00"), sizeBytes: 100)])
        #expect(SQLServerErrorLogReading.logFileDate("12/01/2026  00:20", offsetSeconds: 0) == ServerAdminTest.utc("2026-12-01T00:20:00"))
        #expect(SQLServerErrorLogReading.logFileDate("12/01/2026 12:20 AM", offsetSeconds: 0) == ServerAdminTest.utc("2026-12-01T00:20:00"))
        #expect(SQLServerErrorLogReading.logFileDate("2026-12-01 00:20:00.000", offsetSeconds: -18_000) == ServerAdminTest.utc("2026-12-01T05:20:00"))
        #expect(SQLServerErrorLogReading.logFileDate("13/01/2026 00:20", offsetSeconds: 0) == nil && SQLServerErrorLogReading.logFileDate("soon", offsetSeconds: 0) == nil)
    }

    @Test("Azure SQL Database has no error log and an edition without Agent has no Agent log, each said in a sentence: catches a raw error from a missing log")
    func whereThereIsNoLog() async throws {
        #expect(SQLServerErrorLog.unavailableReason(server: ServerAdminTest.azure) != nil)
        #expect(SQLServerErrorLog.unavailableReason(.agent, server: ServerAdminTest.express2019)?.contains("Express") == true)
        #expect(SQLServerErrorLog.unavailableReason(.agent, server: ServerAdminTest.sql2022) == nil)
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerErrorLog.entries(session: azure) }
        await #expect(throws: DatabaseError.self) { try await SQLServerErrorLog.archives(session: azure) }
        #expect(azure.calls.isEmpty)
        #expect(SQLServerErrorLog.cycle().batches == ["EXEC sys.sp_cycle_errorlog"] && SQLServerErrorLog.cycle(.agent).batches == ["EXEC msdb.dbo.sp_cycle_agent_errorlog"])
    }

    @Test("A database’s integrity checks are found in the log by its name: catches every database’s checks shown for one")
    func integrityCheckEntries() async throws {
        let session = ServerAdminSession(replies: [("sys.xp_readerrorlog", Self.offset + Self.log([
            ["2026-11-29 02:00:00.000", "spid60", "DBCC CHECKDB (shop) WITH no_infomsgs executed by sa found 0 errors and repaired 0 errors. Elapsed time: 0 hours 0 minutes 3 seconds."],
        ]))])
        let entries = try await SQLServerErrorLog.integrityCheckEntries(for: "shop", session: session)
        #expect(entries.count == 1 && session.sentSQL[0].contains("N'DBCC CHECKDB', N'(shop)'"))
    }
}
