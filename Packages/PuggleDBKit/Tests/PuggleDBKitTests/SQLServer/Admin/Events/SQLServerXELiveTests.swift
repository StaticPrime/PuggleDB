import Foundation
import Testing
@testable import PuggleDBKit

/// Extended Events against a real server: a `puggledb_t_…` session made from a template, watched live, read back,
/// changed and dropped; the event library; and the Query Profiler from start to clean-up. Every session made is
/// removed (ring buffers only, so no files are left).
@Suite("Live: SQL Server Extended Events", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerXELiveTests {
    private static func drop(_ name: String, session: any SQLServerSession) async {
        guard name.hasPrefix("puggledb_") else { return }
        _ = try? await session.execute("IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = \(AdminDataSQL.literal(name))) DROP EVENT SESSION \(AdminDataSQL.name(name)) ON SERVER;",
                                       in: "master")
    }

    /// The session a profiler’s name says its connection is (`puggledb_profiler_<session ID>_<login time>`).
    private static func owner(of profiler: SQLServerQueryProfiler) throws -> (sessionID: Int, loginTime: String) {
        let parts = profiler.sessionName.dropFirst(SQLServerQueryProfiler.namePrefix.count).split(separator: "_")
        return (try #require(parts.first.flatMap { Int($0) }), String(try #require(parts.last)))
    }

    @Test("A session from a template starts, its new events are read live without repeats, it reads back as defined, changes and drops: catches events watched twice", arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func sessionLife(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        let session = try await SQLServerLive.session(for: server, database: "master")
        let name = AdminDataLive.name("xe")
        do {
            let definition = SQLServerXETemplate.queryCompletions.definition(name: name)
            try await SQLServerXESessions.create(definition, starting: true, session: session)
            let listed = try await SQLServerXESessions.sessions(session: session).first { $0.name == name }
            #expect(listed?.isRunning == true && listed?.targets == ["ring_buffer"] && listed?.eventCount == 2)
            let reader = SQLServerXELiveReader(sessionName: name)
            _ = try await session.query("SELECT 'puggledb live one' AS marker", in: "master")
            let seen = LockedValue<[SQLServerXEEvent]>([])
            #expect(try await AdminDataLive.eventually(within: 30) {
                let reading = try await reader.read(session: session)
                seen.withLock { $0 += reading.events }
                return seen.value.contains { $0.value("batch_text")?.contains("puggledb live one") == true }
            })
            _ = try await session.query("SELECT 'puggledb live two' AS marker", in: "master")
            #expect(try await AdminDataLive.eventually(within: 30) {
                let reading = try await reader.read(session: session)
                seen.withLock { $0 += reading.events }
                return seen.value.contains { $0.value("batch_text")?.contains("puggledb live two") == true }
            })
            let ids = seen.value.map(\.id)
            #expect(Set(ids).count == ids.count && seen.value.filter { $0.value("batch_text")?.contains("puggledb live one") == true && $0.value("batch_text")?.contains("marker") == true }.count >= 1)
            let read = try await SQLServerXESessions.definition(of: name, session: session)
            #expect(read.events.map(\.name) == ["rpc_completed", "sql_batch_completed"] || read.events.map(\.name) == ["sql_batch_completed", "rpc_completed"])
            #expect(read.targets.map(\.name) == ["ring_buffer"] && read.options.maxDispatchLatencySeconds == 5)
            #expect(read.events.allSatisfy { $0.actions.contains("package0.event_sequence") && $0.predicate != nil })
            var changed = read
            changed.events.append(SQLServerXEEventSpec(name: "error_reported", actions: ["package0.event_sequence"],
                                                       predicate: .compare(field: "severity", .greaterOrEqual, .number("16"))))
            changed.options.maxMemoryKB = 8192
            try await SQLServerXESessions.save(changed, over: read, isRunning: true, session: session)
            let after = try await SQLServerXESessions.definition(of: name, session: session)
            #expect(after.events.count == 3 && after.options.maxMemoryKB == 8192)
            if case .events(let events, _, _) = try await SQLServerXESessions.targetData(of: name, target: "ring_buffer", session: session) {
                #expect(!events.isEmpty)
            } else {
                Issue.record("The ring buffer reads as events.")
            }
            try await SQLServerXESessions.setRunning(name, scope: .server, false, session: session)
            #expect(try await reader.read(session: session).isRunning == false)
            try await SQLServerXESessions.drop(name, scope: .server, session: session)
            #expect(try await SQLServerXESessions.sessions(session: session).contains { $0.name == name } == false)
        } catch {
            await Self.drop(name, session: session)
            await session.disconnect()
            throw error
        }
        await Self.drop(name, session: session)
        await session.disconnect()
    }

    @Test("The event library lists events, global fields, targets with their parameters and comparators: catches an empty event picker")
    func library() async throws {
        let session = try await SQLServerLive.session(database: "master")
        let library = try await SQLServerXESessions.library(session: session)
        #expect(library.events.contains { $0.name == "sql_batch_completed" && $0.category != nil && $0.channel != nil })
        #expect(library.actions.contains { $0.name == "client_app_name" } && library.comparators.contains { $0.name == "like_i_sql_unicode_string" })
        #expect(library.targets.first { $0.name == "event_file" }?.parameters.contains { $0.name == "filename" && $0.isMandatory } == true)
        let columns = try await SQLServerXESessions.columns(of: SQLServerXEEventInfo(package: "sqlserver", name: "sql_batch_completed"), session: session)
        #expect(columns.contains { $0.name == "duration" && $0.kind == .data } && columns.contains { $0.name == "collect_batch_text" && $0.kind == .customizable })
        #expect(try await !SQLServerXESessions.mapValues("wait_types", session: session).isEmpty)
        await session.disconnect()
    }

    @Test("The Query Profiler collects what another connection sends but not its own reads, stops cleanly, and a session left behind is cleaned up: catches a profiler session that outlives the app")
    func profiler() async throws {
        let session = try await SQLServerLive.session(database: "master")
        let profiler = try await SQLServerQueryProfiler.start(.standard, session: session)
        let other = try await session.openConnection(database: "master")
        do {
            let otherID = other.processID
            let own = try Self.owner(of: profiler).sessionID
            _ = try await other.query("SELECT 'puggledb profiled' AS marker")
            let rows = LockedValue<[SQLServerProfilerEvent]>([])
            #expect(try await AdminDataLive.eventually(within: 30) {
                let reading = try await profiler.read()
                rows.withLock { $0 += reading.events }
                return rows.value.contains { $0.sessionID == otherID && $0.text?.contains("puggledb profiled") == true && $0.eventName == "sql_batch_completed" }
            })
            // Other profilers’ reads, and whatever else the server is sent meanwhile, may be among them; its own aren’t.
            #expect(!rows.value.contains { $0.sessionID == own })
            await profiler.stop()
            #expect(try await SQLServerXESessions.sessions(session: session).contains { $0.name == profiler.sessionName } == false)
            // A profiler whose connection went away without stopping it, as after a crash. Another connection may have its
            // session’s number by the time it’s killed, so it’s killed by its login time too.
            let orphan = try await SQLServerQueryProfiler.start(.tsql, session: session)
            let orphanName = orphan.sessionName
            let (orphanID, loginTime) = try Self.owner(of: orphan)
            _ = try await session.execute("""
                IF EXISTS (SELECT 1 FROM sys.dm_exec_sessions WHERE session_id = \(orphanID)
                           AND REPLACE(REPLACE(REPLACE(REPLACE(CONVERT(varchar(23), login_time, 121), '-', ''), ' ', ''), ':', ''), '.', '') = '\(loginTime)')
                    EXEC (N'KILL \(orphanID);');
                """, in: "master")
            try await Task.sleep(for: .seconds(1))
            let cleaned = try await SQLServerQueryProfiler.cleanUpLeftovers(session: session)
            #expect(cleaned.contains(orphanName))
            await orphan.stop()
        } catch {
            await profiler.stop()
            await other.close()
            await session.disconnect()
            throw error
        }
        await other.close()
        await session.disconnect()
    }
}
