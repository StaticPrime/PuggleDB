import Foundation
import Testing
@testable import PuggleDBKit

/// Extended Events: sessions written and changed as T-SQL, read back from the catalog, the event library, event XML in
/// every target’s shape, live reading with dedupe, and templates.
@Suite("SQL Server Extended Events", .timeLimit(.minutes(1)))
struct SQLServerXETests {
    static let slowQueries = SQLServerXESessionDefinition(
        name: "slow queries", events: [
            SQLServerXEEventSpec(name: "sql_batch_completed", actions: ["sqlserver.client_app_name", "package0.event_sequence"],
                                 predicate: .and([.compare(field: "duration", .greater, .number("1000000")), .compare(field: "sqlserver.is_system", .equal, .bool(false))]),
                                 fields: ["collect_batch_text": "1"]),
            SQLServerXEEventSpec(name: "rpc_completed"),
        ], targets: [.eventFile(path: "/var/opt/mssql/log/slow.xel", maxFileSizeMB: 100, maxRolloverFiles: 5), .ringBuffer(maxMemoryKB: 1024)],
        options: SQLServerXESessionOptions(maxDispatchLatencySeconds: 5))

    // MARK: Writing

    @Test("A session is written with its events’ fields, actions and filters, then its targets without a comma between, then every option: catches a CREATE the server refuses")
    func create() {
        #expect(SQLServerXESessions.createSQL(Self.slowQueries) == """
            CREATE EVENT SESSION [slow queries] ON SERVER
            ADD EVENT sqlserver.sql_batch_completed (
                    SET collect_batch_text = (1)
                    ACTION (sqlserver.client_app_name, package0.event_sequence)
                    WHERE ([duration] > (1000000) AND [sqlserver].[is_system] = (0))),
            ADD EVENT sqlserver.rpc_completed
            ADD TARGET package0.event_file (SET filename = N'/var/opt/mssql/log/slow.xel', max_file_size = (100), max_rollover_files = (5)),
            ADD TARGET package0.ring_buffer (SET max_memory = (1024))
            WITH (MAX_MEMORY = 4096 KB, EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS, MAX_DISPATCH_LATENCY = 5 SECONDS, MAX_EVENT_SIZE = 0 KB, MEMORY_PARTITION_MODE = NONE, TRACK_CAUSALITY = OFF, STARTUP_STATE = OFF);
            """)
        var database = Self.slowQueries
        database.scope = .database
        database.options = SQLServerXESessionOptions(maxDispatchLatencySeconds: nil, startsWithServer: true, maxDurationSeconds: 3600)
        let sql = SQLServerXESessions.createSQL(database)
        #expect(sql.hasPrefix("CREATE EVENT SESSION [slow queries] ON DATABASE\n") && sql.contains("MAX_DISPATCH_LATENCY = INFINITE") && sql.contains("STARTUP_STATE = ON"))
        #expect(sql.hasSuffix("MAX_DURATION = 3600 SECONDS);"))
        #expect(SQLServerXESessions.stateSQL("s]x", scope: .server, start: true) == "ALTER EVENT SESSION [s]]x] ON SERVER STATE = START;")
        #expect(SQLServerXESessions.dropSQL("s", scope: .database) == "DROP EVENT SESSION [s] ON DATABASE;")
    }

    @Test("Filters are written as the server reads them, comparators and globals included: catches a LIKE filter written as a plain comparison")
    func predicates() {
        let predicate = SQLServerXEPredicate.or([
            .function("sqlserver.like_i_sql_unicode_string", field: "sqlserver.sql_text", .text("%orders%")),
            .not(.compare(field: "sqlserver.database_name", .equal, .text("tempdb"))),
            .raw("([package0].[counter]<=(10))"),
        ])
        #expect(predicate.sql == "([sqlserver].[like_i_sql_unicode_string]([sqlserver].[sql_text], N'%orders%') OR NOT ([sqlserver].[database_name] = N'tempdb') OR ([package0].[counter]<=(10)))")
        #expect(SQLServerXEPredicate.and([.compare(field: "duration", .lessOrEqual, .number("5"))]).sql == "[duration] <= (5)")
    }

    @Test("Changing a session drops and adds only what changed, and stops a running one only for options it can’t change while running: catches a running session dropped for a new event")
    func alter() {
        var new = Self.slowQueries
        new.events[1] = SQLServerXEEventSpec(name: "rpc_completed", actions: ["sqlserver.username"])
        new.events.append(SQLServerXEEventSpec(name: "error_reported"))
        new.targets.removeLast()
        let statements = SQLServerXESessions.alterSQL(from: Self.slowQueries, to: new, isRunning: true)
        #expect(statements == [
            "ALTER EVENT SESSION [slow queries] ON SERVER DROP EVENT sqlserver.rpc_completed;",
            "ALTER EVENT SESSION [slow queries] ON SERVER ADD EVENT sqlserver.rpc_completed (\n        ACTION (sqlserver.username));",
            "ALTER EVENT SESSION [slow queries] ON SERVER ADD EVENT sqlserver.error_reported;",
            "ALTER EVENT SESSION [slow queries] ON SERVER DROP TARGET package0.ring_buffer;",
        ])
        var memory = Self.slowQueries
        memory.options.maxMemoryKB = 8192
        let stopped = SQLServerXESessions.alterSQL(from: Self.slowQueries, to: memory, isRunning: true)
        #expect(stopped.first == "ALTER EVENT SESSION [slow queries] ON SERVER STATE = STOP;" && stopped.last == "ALTER EVENT SESSION [slow queries] ON SERVER STATE = START;")
        #expect(stopped[1].contains("WITH (MAX_MEMORY = 8192 KB"))
        var startup = Self.slowQueries
        startup.options.startsWithServer = true
        #expect(SQLServerXESessions.alterSQL(from: Self.slowQueries, to: startup, isRunning: true).count == 1)
        #expect(SQLServerXESessions.alterSQL(from: Self.slowQueries, to: Self.slowQueries, isRunning: true).isEmpty)
        var renamed = Self.slowQueries
        renamed.name = "slow"
        #expect(SQLServerXESessions.alterSQL(from: Self.slowQueries, to: renamed, isRunning: true).map { $0.prefix(20) }
            == ["DROP EVENT SESSION [", "CREATE EVENT SESSION", "ALTER EVENT SESSION "])
    }

    @Test("What the server wouldn’t take is said before sending: catches an event file without .xel and a server session sent to Azure SQL Database")
    func problems() {
        #expect(Self.slowQueries.problems(server: AdminDataTest.sql2022).isEmpty)
        var empty = SQLServerXESessionDefinition(name: " ")
        #expect(empty.problems(server: AdminDataTest.sql2022) == ["Give the session a name.", "Add at least one event."])
        empty = Self.slowQueries
        empty.events.append(empty.events[0])
        empty.targets = [.eventFile(path: "/x/slow.log"), .eventFile(path: "/x/b.xel")]
        empty.options.maxDurationSeconds = 60
        let problems = empty.problems(server: AdminDataTest.sql2022)
        #expect(problems.contains("An event can be added once to a session.") && problems.contains("A target can be added once to a session.")
                && problems.contains("An event file’s name must end in .xel.") && problems.contains("A maximum duration needs SQL Server 2025 or later."))
        let azure = Self.slowQueries.problems(server: AdminDataTest.azure)
        #expect(azure.contains { $0.contains("Azure Blob Storage") } && azure.contains("Azure SQL Database has only database-scoped event sessions."))
        var cloud = Self.slowQueries
        cloud.scope = .database
        cloud.targets = [.eventFile(path: "https://acct.blob.core.windows.net/xe/slow.xel")]
        #expect(cloud.problems(server: AdminDataTest.azure).isEmpty && cloud.problems(server: AdminDataTest.sql2022) == ["SQL Server has only server-scoped event sessions."])
    }

    // MARK: Reading

    @Test("Sessions list with their state, events and targets, from the database views on Azure SQL Database: catches server views queried where there are none")
    func sessions() async throws {
        let rows = AdminDataTest.table([
            ["event_session_id": "1", "name": "system_health", "is_running": "1", "startup_state": "1", "event_count": "12", "targets": "ring_buffer,event_file",
             "create_time": "2026-11-29T08:00:00", "dropped_event_count": "0", "dropped_buffer_count": "0"],
            ["event_session_id": "2", "name": "puggledb_profiler_52_1", "is_running": "0", "startup_state": "0", "event_count": "3", "targets": nil,
             "create_time": nil, "dropped_event_count": nil, "dropped_buffer_count": nil],
        ])
        let session = AdminDataTest.session([("FROM sys.server_event_sessions AS s", rows)])
        let sessions = try await SQLServerXESessions.sessions(clock: AdminDataTest.newYorkClock, session: session)
        #expect(sessions[0].isRunning && sessions[0].isBuiltIn && sessions[0].targets == ["event_file", "ring_buffer"] && sessions[0].canBeWatched)
        #expect(sessions[0].started == AdminDataTest.local("2026-11-29T08:00:00") && sessions[0].droppedEvents == 0)
        #expect(!sessions[1].isRunning && sessions[1].isPuggleDB && sessions[1].targets.isEmpty && !sessions[1].canBeWatched && sessions[1].started == nil)
        let azure = AdminDataTest.session(server: AdminDataTest.azure, [("FROM sys.database_event_sessions AS s", rows)])
        _ = try await SQLServerXESessions.sessions(clock: AdminDataTest.utcClock, session: azure)
        #expect(azure.sentSQL[0].contains("sys.dm_xe_database_sessions") && azure.calls[0].database == "shop")
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerXESessions.sessions(scope: .server, session: azure) }
    }

    @Test("A session’s definition puts each set field on its event or target by object ID, and reads its options: catches a target’s file name given to an event")
    func definition() async throws {
        let results = AdminDataTest.table([["name": "slow", "event_retention_mode_desc": "ALLOW_MULTIPLE_EVENT_LOSS", "max_dispatch_latency": "5000", "max_memory": "8192",
                                            "max_event_size": "0", "memory_partition_mode_desc": "PER_CPU", "track_causality": "1", "startup_state": "0"]])
            + AdminDataTest.table([["event_id": "1", "package": "sqlserver", "name": "sql_batch_completed", "predicate": "([duration]>(1000000))"],
                                   ["event_id": "4", "package": "sqlserver", "name": "rpc_completed", "predicate": nil]])
            + AdminDataTest.table([["event_id": "1", "package": "sqlserver", "name": "client_app_name"], ["event_id": "1", "package": "package0", "name": "event_sequence"]])
            + AdminDataTest.table([["target_id": "5", "package": "package0", "name": "event_file"], ["target_id": "6", "package": "package0", "name": "ring_buffer"]])
            + AdminDataTest.table([["object_id": "1", "name": "collect_batch_text", "value": "1"], ["object_id": "5", "name": "filename", "value": "/x/slow.xel"],
                                   ["object_id": "5", "name": "max_rollover_files", "value": "3"]])
        let session = AdminDataTest.session([("sys.server_event_session_fields", results)])
        let definition = try await SQLServerXESessions.definition(of: "slow", session: session)
        #expect(definition.events[0] == SQLServerXEEventSpec(name: "sql_batch_completed", actions: ["sqlserver.client_app_name", "package0.event_sequence"],
                                                             predicate: .raw("([duration]>(1000000))"), fields: ["collect_batch_text": "1"]))
        #expect(definition.events[1] == SQLServerXEEventSpec(name: "rpc_completed"))
        #expect(definition.targets == [.eventFile(path: "/x/slow.xel", maxRolloverFiles: 3), .ringBuffer()])
        #expect(definition.options == SQLServerXESessionOptions(maxMemoryKB: 8192, retention: .multipleEventLoss, maxDispatchLatencySeconds: 5, partitioning: .perCPU,
                                                                tracksCausality: true))
        let gone = AdminDataTest.session([("sys.server_event_session_fields", AdminDataTest.table([]) + AdminDataTest.table([]) + AdminDataTest.table([])
                                                                                + AdminDataTest.table([]) + AdminDataTest.table([]))])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerXESessions.definition(of: "gone", session: gone) }
    }

    @Test("The library lists events with their categories and channels, global fields, targets with their parameters, comparators and sources: catches event_file’s mandatory file name missed")
    func library() async throws {
        let results = AdminDataTest.table([["package": "sqlserver", "name": "sql_batch_completed", "description": "Occurs when a batch has completed.",
                                            "category": "execution", "channel": "Analytic"]])
            + AdminDataTest.table([["package": "sqlserver", "name": "client_app_name", "description": "Application name", "object_type": "action"],
                                   ["package": "package0", "name": "event_file", "description": "Files", "object_type": "target"],
                                   ["package": "sqlserver", "name": "like_i_sql_unicode_string", "description": "LIKE", "object_type": "pred_compare"],
                                   ["package": "sqlserver", "name": "is_system", "description": "System", "object_type": "pred_source"]])
            + AdminDataTest.table([["package": "package0", "object_name": "event_file", "name": "filename", "type_name": "unicode_string_ptr", "column_value": "NULL",
                                    "description": "Specifies the location", "capabilities_desc": "mandatory"],
                                   ["package": "package0", "object_name": "event_file", "name": "max_file_size", "type_name": "uint64", "column_value": "1024",
                                    "description": "Maximum file size in MB", "capabilities_desc": nil]])
        let session = AdminDataTest.session([("sys.dm_xe_map_values AS kw", results)])
        let library = try await SQLServerXESessions.library(session: session)
        #expect(library.events == [SQLServerXEEventInfo(package: "sqlserver", name: "sql_batch_completed", description: "Occurs when a batch has completed.",
                                                        category: "execution", channel: "Analytic")])
        #expect(library.actions.map(\.id) == ["sqlserver.client_app_name"] && library.comparators.map(\.name) == ["like_i_sql_unicode_string"])
        #expect(library.predicateSources.map(\.name) == ["is_system"] && library.targets.first?.parameters.map(\.name) == ["filename", "max_file_size"])
        #expect(library.targets.first?.parameters.first?.isMandatory == true && library.targets.first?.parameters.first?.defaultValue == nil)
        #expect(library.targets.first?.parameters.last?.defaultValue == "1024" && session.sentSQL[0].contains("NOT LIKE N'%private%'"))
    }

    @Test("An event’s fields list those it carries before those a session may set, and maps list their names by key: catches a wait type filtered by a guessed number")
    func columnsAndMaps() async throws {
        let session = AdminDataTest.session([
            ("c.column_type IN", AdminDataTest.table([["name": "duration", "type_name": "uint64", "column_type": "data", "column_value": nil, "description": "µs", "capabilities_desc": nil],
                                                     ["name": "collect_batch_text", "type_name": "boolean", "column_type": "customizable", "column_value": "true",
                                                      "description": "Collect", "capabilities_desc": nil]])),
            ("sys.dm_xe_map_values AS m", AdminDataTest.table([["map_key": "0", "map_value": "UNKNOWN"], ["map_key": "1", "map_value": "LCK_M_SCH_S"]])),
        ])
        let columns = try await SQLServerXESessions.columns(of: SQLServerXEEventInfo(package: "sqlserver", name: "sql_batch_completed"), session: session)
        #expect(columns.map(\.kind) == [.data, .customizable] && columns[1].defaultValue == "true")
        let waits = try await SQLServerXESessions.mapValues("wait_types", package: "sqlos", session: session)
        #expect(waits.map(\.value) == ["UNKNOWN", "LCK_M_SCH_S"] && session.sentSQL[1].contains("p.name = N'sqlos'"))
    }

    /// A session that answers everything the events tab, the session sheet and the live tab send, on a server of
    /// `server`; the session `waits` has one event and a ring buffer.
    private static func everywhere(_ server: SQLServerServerInfo) -> AdminDataSession {
        let definition = AdminDataTest.table([["name": "waits", "event_retention_mode_desc": "ALLOW_SINGLE_EVENT_LOSS", "max_dispatch_latency": "5000",
                                               "max_memory": "4096", "max_event_size": "0", "memory_partition_mode_desc": "NONE", "track_causality": "0",
                                               "startup_state": "0"]])
            + AdminDataTest.table([["event_id": "1", "package": "sqlserver", "name": "error_reported", "predicate": nil]]) + AdminDataTest.table([])
            + AdminDataTest.table([["target_id": "2", "package": "package0", "name": "ring_buffer"]]) + AdminDataTest.table([])
        return AdminDataTest.session(server: server, [
            ("_event_sessions AS s", AdminDataTest.table([])),
            ("_event_session_fields", definition),
            ("sys.dm_xe_map_values AS kw", AdminDataTest.table([]) + AdminDataTest.table([]) + AdminDataTest.table([])),
            ("c.column_type IN", AdminDataTest.table([])),
            ("sys.dm_xe_map_values AS m", AdminDataTest.table([])),
            ("AS target_data, s.dropped_event_count", Self.ring([1])),
            ("t.target_data) AS target_data\nFROM", AdminDataTest.table([["target_data": "<RingBufferTarget truncated=\"0\"></RingBufferTarget>"]])),
            ("EVENT SESSION", []),
        ])
    }

    /// Everything the events tab, the session sheet and the live tab do with the session `waits` of `scope` (nine runs),
    /// the tab being for `database`.
    private static func useEverything(scope: SQLServerXEScope, database: String, session: AdminDataSession) async throws {
        _ = try await SQLServerXESessions.sessions(scope: scope, clock: AdminDataTest.utcClock, database: database, session: session)
        let old = try await SQLServerXESessions.definition(of: "waits", scope: scope, database: database, session: session)
        var changed = old
        changed.options.maxDispatchLatencySeconds = 10
        try await SQLServerXESessions.save(changed, over: old, isRunning: false, database: database, session: session)
        let new = SQLServerXESessionDefinition(name: "errors", scope: scope, events: [SQLServerXEEventSpec(name: "error_reported")], targets: [.ringBuffer()])
        try await SQLServerXESessions.create(new, starting: true, database: database, session: session)
        try await SQLServerXESessions.setRunning("waits", scope: scope, false, database: database, session: session)
        try await SQLServerXESessions.drop("waits", scope: scope, database: database, session: session)
        _ = try await SQLServerXESessions.targetData(of: "waits", target: "ring_buffer", scope: scope, database: database, session: session)
        _ = try await SQLServerXELiveReader(sessionName: "waits", scope: scope, database: database).read(session: session)
    }

    @Test("A database’s sessions are listed, read, changed, made, started, stopped, dropped and watched on connections to that database, and the server’s where the server is read: catches another Azure SQL Database’s sessions looked for in the connection’s own")
    func sessionsInTheirDatabase() async throws {
        let azure = Self.everywhere(AdminDataTest.azure)
        try await Self.useEverything(scope: .database, database: "other", session: azure)
        _ = try await SQLServerXESessions.library(database: "other", session: azure)
        _ = try await SQLServerXESessions.columns(of: SQLServerXEEventInfo(package: "sqlserver", name: "error_reported"), database: "other", session: azure)
        _ = try await SQLServerXESessions.mapValues("wait_types", database: "other", session: azure)
        let sent = azure.sentSQL
        #expect(azure.calls.count == 12 && azure.calls.allSatisfy { $0.database == "other" }, "\(azure.calls.map(\.database))")
        #expect(sent.contains { $0.hasPrefix("ALTER EVENT SESSION [waits] ON DATABASE WITH (") } && sent.contains { $0.hasPrefix("CREATE EVENT SESSION [errors] ON DATABASE") }
                    && sent.contains("ALTER EVENT SESSION [errors] ON DATABASE STATE = START;") && sent.contains("ALTER EVENT SESSION [waits] ON DATABASE STATE = STOP;")
                    && sent.contains("DROP EVENT SESSION [waits] ON DATABASE;"), "\(sent)")

        let own = Self.everywhere(AdminDataTest.azure)
        _ = try await SQLServerXESessions.sessions(scope: .database, clock: AdminDataTest.utcClock, session: own)
        _ = try await SQLServerXESessions.library(session: own)
        #expect(own.calls.map(\.database) == ["shop", "shop"])

        let box = Self.everywhere(AdminDataTest.sql2022)
        try await Self.useEverything(scope: .server, database: "other", session: box)
        #expect(box.calls.count == 9 && box.calls.allSatisfy { $0.database == "master" } && box.sentSQL.contains("DROP EVENT SESSION [waits] ON SERVER;"),
                "\(box.calls.map(\.database))")
    }

    // MARK: Event XML

    static let ringBuffer = """
        <RingBufferTarget truncated="0" processingTime="0" totalEventsProcessed="2" eventCount="2" droppedCount="3" memoryUsed="1419">\
        <event name="sql_batch_completed" package="sqlserver" timestamp="2026-11-29T20:09:28.854Z">\
        <data name="duration"><type name="uint64" package="package0"></type><value>1234</value></data>\
        <data name="result"><type name="rpc_return_result" package="sqlserver"></type><value>0</value><text><![CDATA[OK]]></text></data>\
        <data name="batch_text"><type name="unicode_string" package="package0"></type><value><![CDATA[SELECT N'<a&b>' AS x;]]></value></data>\
        <action name="client_app_name" package="sqlserver"><type name="unicode_string" package="package0"></type><value><![CDATA[PuggleDB]]></value></action>\
        <action name="event_sequence" package="package0"><type name="uint64" package="package0"></type><value>7</value></action></event>\
        <event name="error_reported" package="sqlserver" timestamp="2026-11-29T20:09:29Z"><data name="message"><value>Boom &amp; more</value></data>\
        <action name="event_sequence" package="package0"><value>8</value></action></event></RingBufferTarget>
        """

    @Test("Event XML reads names, times in UTC, fields with their maps’ text, CDATA and escapes, and global fields: catches a batch’s text cut at its first angle bracket")
    func parsing() throws {
        let parsed = SQLServerXEParsing.parse(Self.ringBuffer)
        #expect(parsed.events.count == 2 && parsed.dropped == 3 && !parsed.isTruncated)
        let batch = parsed.events[0]
        #expect(batch.name == "sql_batch_completed" && batch.package == "sqlserver" && batch.timestamp == AdminDataTest.utc("2026-11-29T20:09:28.854Z"))
        #expect(batch.value("batch_text") == "SELECT N'<a&b>' AS x;" && batch.value("result") == "OK" && batch.fields[1].value == "0")
        #expect(batch.value("client_app_name") == "PuggleDB" && batch.sequence == 7 && batch.actions[0].package == "sqlserver")
        #expect(parsed.events[1].value("message") == "Boom & more" && parsed.events[1].sequence == 8)
    }

    @Test("Every target’s data reads in its own shape: catches a histogram shown as raw XML")
    func targetShapes() {
        #expect(SQLServerXEParsing.targetData("<HistogramTarget truncated=\"0\" buckets=\"256\"><Slot count=\"5\"><value>shop</value></Slot><Slot count=\"2\"><value>master</value></Slot></HistogramTarget>")
            == .histogram([SQLServerXEHistogramSlot(value: "shop", count: 5), SQLServerXEHistogramSlot(value: "master", count: 2)]))
        #expect(SQLServerXEParsing.targetData("<CounterTarget truncated=\"0\"><Packages><Package name=\"sqlserver\"><Event name=\"sql_batch_completed\" count=\"12\" /></Package></Packages></CounterTarget>")
            == .counts([SQLServerXEEventCount(package: "sqlserver", event: "sql_batch_completed", count: 12)]))
        #expect(SQLServerXEParsing.targetData("<EventFileTarget truncated=\"0\"><Buffers logged=\"2\" dropped=\"1\"/><File name=\"/x/s_0_1.xel\"/></EventFileTarget>")
            == .file(path: "/x/s_0_1.xel", buffersLogged: 2, buffersDropped: 1))
        if case .events(let events, let truncated, let dropped) = SQLServerXEParsing.targetData(Self.ringBuffer) {
            #expect(events.count == 2 && !truncated && dropped == 3)
        } else {
            Issue.record("A ring buffer reads as events.")
        }
        #expect(SQLServerXEParsing.targetData("<Mystery/>") == .raw("<Mystery/>"))
    }

    // MARK: Live reading

    private static func ring(_ sequences: [Int], truncated: Bool = false) -> [RelationalEvent] {
        let events = sequences.map { "<event name=\"sql_batch_completed\" package=\"sqlserver\" timestamp=\"2026-11-29T20:09:28Z\"><action name=\"event_sequence\" package=\"package0\"><value>\($0)</value></action></event>" }
        return AdminDataTest.table([["target_data": "<RingBufferTarget truncated=\"\(truncated ? 1 : 0)\" droppedCount=\"0\">" + events.joined() + "</RingBufferTarget>",
                                     "dropped_event_count": "4"]])
    }

    @Test("A ring buffer read again keeps only events past the last sequence seen, and starts over when the session restarted: catches every poll repeating the whole buffer")
    func ringBufferReading() async throws {
        let replies = LockedValue<[[RelationalEvent]]>([Self.ring([1, 2, 3]), Self.ring([2, 3, 4, 5], truncated: true), Self.ring([1, 2]), AdminDataTest.table([])])
        let session = AdminDataSession(server: AdminDataTest.sql2022) { _, _ in replies.withLock { $0.removeFirst() } }
        let reader = SQLServerXELiveReader(sessionName: "s", source: .ringBuffer)
        let first = try await reader.read(session: session)
        #expect(first.events.map(\.id) == ["seq:1", "seq:2", "seq:3"] && first.droppedEvents == 4 && first.isRunning)
        let second = try await reader.read(session: session)
        #expect(second.events.map(\.id) == ["seq:4", "seq:5"] && second.isTruncated)
        #expect(try await reader.read(session: session).events.map(\.id) == ["seq:1", "seq:2"])
        let stopped = try await reader.read(session: session)
        #expect(!stopped.isRunning && stopped.events.isEmpty && session.sentSQL[0].contains("t.target_name = N'ring_buffer'"))
    }

    @Test("Events without sequence numbers are told apart by what they hold, the same event twice counted twice: catches new events lost or old ones repeated")
    func contentDedupe() async throws {
        func buffer(_ durations: [Int]) -> [RelationalEvent] {
            let events = durations.map { "<event name=\"e\" package=\"p\" timestamp=\"2026-11-29T20:09:28Z\"><data name=\"duration\"><value>\($0)</value></data></event>" }
            return AdminDataTest.table([["target_data": "<RingBufferTarget truncated=\"0\">" + events.joined() + "</RingBufferTarget>", "dropped_event_count": "0"]])
        }
        let replies = LockedValue<[[RelationalEvent]]>([buffer([1, 2, 2]), buffer([2, 2, 3, 3])])
        let session = AdminDataSession(server: AdminDataTest.sql2022) { _, _ in replies.withLock { $0.removeFirst() } }
        let reader = SQLServerXELiveReader(sessionName: "s")
        #expect(try await reader.read(session: session).events.compactMap { $0.value("duration") } == ["1", "2", "2"])
        let second = try await reader.read(session: session)
        #expect(second.events.compactMap { $0.value("duration") } == ["3", "3"] && Set(second.events.map(\.id)).count == 2)
    }

    @Test("Event files are read from the newest events first time, then on from the last file and offset, and again from the newest when that file rolled over: catches a file read from its start every poll")
    func fileReading() async throws {
        func file(_ rows: [(String, Int)]) -> [RelationalEvent] {
            AdminDataTest.table([["running": "1", "dropped_event_count": "0"]]) + AdminDataTest.table(rows.map { file, offset in
                ["object_name": "e", "event_data": "<event name=\"e\" package=\"p\" timestamp=\"2026-11-29T20:09:28Z\"><data name=\"n\"><value>\(offset)</value></data></event>",
                 "file_name": file, "file_offset": String(offset)]
            })
        }
        let sent = LockedValue<[String]>([])
        let replies = LockedValue<[[RelationalEvent]]>([file([("/x/s_0_2.xel", 9000), ("/x/s_0_2.xel", 4096)]), file([("/x/s_0_2.xel", 12000)]),
                                                        [AdminDataTest.error("The file /x/s_0_2.xel was not found.", number: 25718)], file([("/x/s_0_3.xel", 4096)])])
        let session = AdminDataSession(server: AdminDataTest.sql2022) { sql, _ in
            sent.withLock { $0.append(sql) }
            return replies.withLock { $0.removeFirst() }
        }
        let reader = SQLServerXELiveReader(sessionName: "s", source: .eventFile(pattern: "/x/s*.xel"), initialLimit: 50)
        let first = try await reader.read(session: session)
        #expect(first.events.compactMap { $0.value("n") } == ["4096", "9000"] && first.events[0].id == "/x/s_0_2.xel#4096#0" && first.isRunning)
        #expect(sent.value[0].contains("SELECT TOP (50)") && sent.value[0].contains("fn_xe_file_target_read_file(N'/x/s*.xel', NULL, NULL, NULL)"))
        #expect(try await reader.read(session: session).events.compactMap { $0.value("n") } == ["12000"])
        #expect(sent.value[1].contains("fn_xe_file_target_read_file(N'/x/s*.xel', NULL, N'/x/s_0_2.xel', 9000)"))
        #expect(try await reader.read(session: session).events.compactMap { $0.value("n") } == ["4096"])
        #expect(sent.value[2].contains("N'/x/s_0_2.xel', 12000") && sent.value[3].contains("NULL, NULL, NULL"))
    }

    @Test("An event file target’s files match a pattern made from its name or a file it wrote: catches a live view that finds no files")
    func filePatterns() {
        #expect(SQLServerXELiveReader.filePattern(fromFileName: "/var/opt/mssql/log/slow.xel") == "/var/opt/mssql/log/slow*.xel")
        #expect(SQLServerXELiveReader.filePattern(fromFileName: "/var/opt/mssql/log/puggledb_t_admindata_xf_0_134404567938790000.xel")
            == "/var/opt/mssql/log/puggledb_t_admindata_xf*.xel")
        #expect(SQLServerXELiveReader.filePattern(fromFileName: "https://a.blob.core.windows.net/xe/my_file_2.xel") == "https://a.blob.core.windows.net/xe/my_file_2*.xel")
    }

    // MARK: Templates

    @Test("Every template makes a session the server takes, files in the folder given or a container’s URL: catches a template with an event file outside any folder")
    func templates() {
        for template in SQLServerXETemplate.allCases {
            let definition = template.definition(name: "puggledb_t_\(template.rawValue)", fileFolder: "/var/opt/mssql/log")
            #expect(definition.problems(server: AdminDataTest.sql2022).isEmpty, "\(template)")
            #expect(!template.title.isEmpty && template.summary.hasSuffix("."))
        }
        let slow = SQLServerXETemplate.slowQueries.definition(name: "slow", fileFolder: "/var/opt/mssql/log/")
        #expect(slow.targets == [.eventFile(path: "/var/opt/mssql/log/slow.xel", maxFileSizeMB: 100, maxRolloverFiles: 5)])
        let cloud = SQLServerXETemplate.deadlocks.definition(name: "deadlocks", scope: .database, fileFolder: "https://a.blob.core.windows.net/xe")
        #expect(cloud.targets == [.eventFile(path: "https://a.blob.core.windows.net/xe/deadlocks.xel", maxFileSizeMB: 100, maxRolloverFiles: 5)])
        #expect(cloud.problems(server: AdminDataTest.azure).isEmpty)
        #expect(SQLServerXETemplate.queryCompletions.definition(name: "q").events.allSatisfy { $0.actions.contains("package0.event_sequence") })
    }
}
