import Foundation
import Testing
@testable import PuggleDBKit

/// The Query Profiler: its sessions’ events and filters, starting on a connection of its own with an owner-tagged name,
/// rows from events, stopping, and cleaning up after a crash without touching another PuggleDB’s session.
@Suite("SQL Server Query Profiler", .timeLimit(.minutes(1)))
struct SQLServerQueryProfilerTests {
    @Test("A profiler’s session collects its kind’s events, leaves its own connection out and filters as asked, with LIKE’s wildcards escaped: catches the profiler capturing its own polling")
    func definitions() {
        let filter = SQLServerQueryProfiler.Filter(database: "shop", minimumDurationMS: 250, textContains: "50%_off")
        let standard = SQLServerQueryProfiler.definition(.standard, filter: filter, name: "puggledb_profiler_52_1", scope: .server, excludingSession: 52)
        #expect(standard.events.map(\.name) == ["existing_connection", "login", "logout", "attention", "rpc_completed", "sql_batch_completed", "sql_batch_starting"])
        let completed = standard.events[5]
        #expect(completed.predicate?.sql == "([sqlserver].[is_system] = (0) AND [sqlserver].[session_id] <> (52) AND [sqlserver].[database_name] = N'shop' AND [duration] >= (250000) AND [sqlserver].[like_i_sql_unicode_string]([batch_text], N'%50[%][_]off%'))")
        #expect(standard.events[6].predicate?.sql.contains("[duration]") == false && standard.events[4].predicate?.sql.contains("[statement]") == true)
        #expect(standard.events[1].fields == ["collect_options_text": "1"] && standard.events[1].predicate?.sql.contains("session_id") == true)
        #expect(standard.targets == [.ringBuffer(maxMemoryKB: 4096, maxEvents: 1000)] && standard.options.maxDispatchLatencySeconds == 1)
        #expect(standard.problems(server: AdminDataTest.sql2022).isEmpty)
        let tsql = SQLServerQueryProfiler.definition(.tsql, name: "p", scope: .database, excludingSession: nil)
        #expect(tsql.events.map(\.name) == ["rpc_starting", "sql_batch_starting"] && tsql.events[0].predicate?.sql == "[sqlserver].[is_system] = (0)")
    }

    @Test("Starting makes and starts the session on a connection of its own, named after that connection’s session and login time: catches two PuggleDBs sharing one profiler session")
    func starting() async throws {
        let session = AdminDataTest.session([
            ("FROM sys.dm_exec_sessions WHERE session_id = @@SPID", AdminDataTest.table([["spid": "51", "login_time": "2026-11-29 20:09:28.123"]])),
            ("CREATE EVENT SESSION", []), ("STATE = START", []), ("DROP EVENT SESSION", []),
            ("t.target_name = N'ring_buffer'", AdminDataTest.table([["target_data": SQLServerXETests.ringBuffer, "dropped_event_count": "0"]])),
        ])
        let profiler = try await SQLServerQueryProfiler.start(.standard, session: session)
        #expect(profiler.sessionName == "puggledb_profiler_51_20261129200928123" && profiler.scope == .server && profiler.kind == .standard)
        #expect(session.sentSQL[1].hasPrefix("CREATE EVENT SESSION [puggledb_profiler_51_20261129200928123] ON SERVER") && session.sentSQL[1].contains("<> (51)"))
        #expect(session.calls.allSatisfy { $0.connection == 1 && $0.isDedicated })
        let reading = try await profiler.read()
        #expect(reading.events.map(\.eventClass) == ["Batch completed", "error_reported"] && reading.isRunning)
        let batch = reading.events[0]
        #expect(batch.text == "SELECT N'<a&b>' AS x;" && batch.application == "PuggleDB" && batch.durationMS == 1.234 && batch.result == "OK")
        #expect(batch.started == AdminDataTest.utc("2026-11-29T20:09:28.854Z").addingTimeInterval(-0.001234))
        await profiler.stop()
        await profiler.stop()
        #expect(session.sentSQL.filter { $0.hasPrefix("DROP EVENT SESSION") }.count == 1 && session.connections[0].isClosed)
        #expect(try await profiler.read().isRunning == false)
    }

    @Test("A login that may not make event sessions gets a sentence, the half-made session is dropped and the connection closed: catches a session left behind by a refused start")
    func refusedStart() async throws {
        let session = AdminDataTest.session([
            ("FROM sys.dm_exec_sessions WHERE session_id = @@SPID", AdminDataTest.table([["spid": "51", "login_time": "2026-11-29 20:09:28.123"]])),
            ("CREATE EVENT SESSION", []), ("STATE = START", [AdminDataTest.error("User does not have permission to perform this action.", number: 297)]),
            ("DROP EVENT SESSION", []),
        ])
        do {
            _ = try await SQLServerQueryProfiler.start(.tsql, session: session)
            Issue.record("Starting should fail.")
        } catch let error as SQLServerToolsError {
            #expect(error.kind == .notPermitted && error.message.contains("ALTER ANY EVENT SESSION"))
        }
        #expect(session.sentSQL.last?.hasPrefix("DROP EVENT SESSION") == true && session.connections[0].isClosed)
    }

    @Test("Clean-up drops only profiler sessions whose connection is gone, and nothing when the login can’t see every session: catches another PuggleDB’s profiler dropped")
    func cleanUp() async throws {
        let names = AdminDataTest.table([["name": "puggledb_profiler_51_20261129200928123"], ["name": "puggledb_profiler_60_20261128100000000"]])
        let live = AdminDataTest.table([["session_id": "51", "login_time": "2026-11-29 20:09:28.123"], ["session_id": "60", "login_time": "2026-11-29 08:00:00.000"]])
        let session = AdminDataTest.session([("sees_all", AdminDataTest.table([["sees_all": "1"]]) + names + live), ("DROP EVENT SESSION", [])])
        #expect(try await SQLServerQueryProfiler.cleanUpLeftovers(session: session) == ["puggledb_profiler_60_20261128100000000"])
        #expect(session.sentSQL.last == "DROP EVENT SESSION [puggledb_profiler_60_20261128100000000] ON SERVER;")
        let blind = AdminDataTest.session([("sees_all", AdminDataTest.table([["sees_all": "0"]]) + names + live)])
        #expect(try await SQLServerQueryProfiler.cleanUpLeftovers(session: blind).isEmpty && blind.sentSQL.count == 1)
        let azure = AdminDataTest.session(server: AdminDataTest.azure, [("sees_all", AdminDataTest.table([["sees_all": "1"]]) + AdminDataTest.table([]) + live)])
        _ = try await SQLServerQueryProfiler.cleanUpLeftovers(session: azure)
        #expect(azure.sentSQL[0].contains("sys.database_event_sessions") && azure.sentSQL[0].contains("VIEW DATABASE STATE"))
    }

    @Test("Rows read a login’s options, a call’s statement and a logout’s duration from their events: catches a procedure call shown without its text")
    func rows() {
        let call = SQLServerXEEvent(id: "seq:3", name: "rpc_completed", package: "sqlserver", timestamp: AdminDataTest.utc("2026-11-29T20:00:00Z"),
                                    fields: [SQLServerXEValue(name: "statement", value: "exec dbo.orders @id = 1"), SQLServerXEValue(name: "cpu_time", value: "2000"),
                                             SQLServerXEValue(name: "logical_reads", value: "17"), SQLServerXEValue(name: "row_count", value: "1")],
                                    actions: [SQLServerXEValue(name: "session_id", package: "sqlserver", value: "61"),
                                              SQLServerXEValue(name: "server_principal_name", package: "sqlserver", value: "app")])
        let row = SQLServerProfilerEvent(call)
        #expect(row.eventClass == "RPC completed" && row.text == "exec dbo.orders @id = 1" && row.cpuMS == 2 && row.logicalReads == 17 && row.rowCount == 1)
        #expect(row.sessionID == 61 && row.login == "app" && row.durationMS == nil && row.started == nil)
        let login = SQLServerProfilerEvent(SQLServerXEEvent(id: "1", name: "login", package: "sqlserver", timestamp: nil,
                                                            fields: [SQLServerXEValue(name: "options_text", value: "set ansi_nulls on")]))
        #expect(login.eventClass == "Login" && login.text == "set ansi_nulls on" && login.result == nil)
    }

    @Test("The text a profiler looks for matches itself whatever joins its wildcards: catches a filter that lets every statement through")
    func joinedMarks() throws {
        for mark in ["%", "_", "["] {
            for text in ["a" + mark + SQLServerJoinedMarks.accent, "a" + SQLServerJoinedMarks.sign + mark] {
                let session = SQLServerQueryProfiler.definition(.tsql, filter: SQLServerQueryProfiler.Filter(textContains: text), name: "p", scope: .database, excludingSession: nil)
                let escaped = text.unicodeScalars.map { String($0) == mark ? "[" + mark + "]" : String($0) }.joined()
                #expect(session.events[0].predicate?.sql.utf8.contains("N'%\(escaped)%'".utf8) == true, "\(SQLServerJoinedMarks.scalars(text) ?? [])")
            }
        }
    }
}
