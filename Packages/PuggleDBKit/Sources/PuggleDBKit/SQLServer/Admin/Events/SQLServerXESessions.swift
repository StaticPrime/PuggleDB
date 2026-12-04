import Foundation

/// Extended Events sessions: listing them, reading one’s definition and the event library, writing CREATE, ALTER, DROP,
/// START and STOP for the session editor, and reading a target’s data. Server-scoped sessions on SQL Server, database
/// ones on Azure SQL Database, and both on Managed Instance.
///
/// A database’s sessions are its own: what reads or changes them runs on a connection to that database (`database`,
/// the session’s own database when nil), as Azure SQL Database has no `USE` to reach another. The server’s run where
/// server-level reads do (`AdminDataSQL.serverDatabase`).
public enum SQLServerXESessions {
    /// Why event sessions of `scope` aren’t available here, as a sentence; nil when they are.
    public static func unavailableReason(scope: SQLServerXEScope, server: SQLServerServerInfo) -> String? {
        if scope == .server, server.isAzureSQLDatabase { return "Azure SQL Database has only database-scoped event sessions." }
        if scope == .database, !server.engineEdition.isCloud { return "SQL Server has only server-scoped event sessions." }
        return nil
    }

    // MARK: Reading

    /// Every session of `scope` (the server’s default when nil), in name order, with whether it runs, its events and
    /// targets, and what it dropped; a database’s, of `database`.
    public static func sessions(scope: SQLServerXEScope? = nil, clock: SQLServerServerClock? = nil, database: String? = nil,
                                session: any SQLServerSession) async throws -> [SQLServerXESession] {
        let scope = scope ?? .default(for: session.server)
        if let reason = unavailableReason(scope: scope, server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let views = Views(scope)
        let result = try await AdminDataFailure.explaining("list the event sessions", permission: "allowed VIEW SERVER STATE") {
            try await session.query("""
                SELECT s.event_session_id, s.name, CASE WHEN r.name IS NULL THEN 0 ELSE 1 END AS is_running, \(AdminDataSQL.flag("s.startup_state")) AS startup_state,
                       (SELECT COUNT(*) FROM \(views.events) AS e WHERE e.event_session_id = s.event_session_id) AS event_count,
                       (SELECT STRING_AGG(t.name, N',') FROM \(views.targets) AS t WHERE t.event_session_id = s.event_session_id) AS targets,
                       \(AdminDataSQL.localTime("r.create_time")) AS create_time, r.dropped_event_count, r.dropped_buffer_count
                FROM \(views.sessions) AS s
                LEFT JOIN \(views.running) AS r ON r.name = s.name
                ORDER BY s.name
                """, in: place(scope, database, session: session))
        }
        return AdminDataRows(result).all.map { row in
            let running = row.flag("is_running")
            return SQLServerXESession(name: row.string("name"), scope: scope, isRunning: running, startsWithServer: row.flag("startup_state"),
                                      eventCount: row.int("event_count") ?? 0,
                                      targets: (row.text("targets") ?? "").split(separator: ",").map { String($0) }.sorted(),
                                      started: running ? row.text("create_time").flatMap(clock.date(fromServerTime:)) : nil,
                                      droppedEvents: running ? row.int("dropped_event_count") : nil, droppedBuffers: running ? row.int("dropped_buffer_count") : nil)
        }
    }

    /// A session’s definition: its events with their global fields, filters and set fields, its targets with their
    /// fields, and its options; a database’s session, of `database`.
    public static func definition(of name: String, scope: SQLServerXEScope? = nil, database: String? = nil,
                                  session: any SQLServerSession) async throws -> SQLServerXESessionDefinition {
        let scope = scope ?? .default(for: session.server)
        if let reason = unavailableReason(scope: scope, server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let views = Views(scope)
        let results = try await AdminDataFailure.explaining("read the event session") {
            try await session.execute("""
                DECLARE @id int = (SELECT event_session_id FROM \(views.sessions) WHERE name = \(AdminDataSQL.literal(name)));
                SELECT name, event_retention_mode_desc, max_dispatch_latency, max_memory, max_event_size, memory_partition_mode_desc,
                       \(AdminDataSQL.flag("track_causality")) AS track_causality, \(AdminDataSQL.flag("startup_state")) AS startup_state
                FROM \(views.sessions) WHERE event_session_id = @id;
                SELECT event_id, package, name, predicate FROM \(views.events) WHERE event_session_id = @id ORDER BY event_id;
                SELECT event_id, package, name FROM \(views.actions) WHERE event_session_id = @id ORDER BY event_id, package, name;
                SELECT target_id, package, name FROM \(views.targets) WHERE event_session_id = @id ORDER BY target_id;
                SELECT object_id, name, CONVERT(nvarchar(4000), value) AS value FROM \(views.fields) WHERE event_session_id = @id;
                """, in: place(scope, database, session: session))
        }
        guard results.count >= 5, let row = AdminDataRows(results[0]).all.first else {
            throw SQLServerToolsError(.notFound, "There’s no event session “\(name)” any more.")
        }
        var fieldsByObject: [Int: [String: String]] = [:]
        for field in AdminDataRows(results[4]).all {
            guard let object = field.int("object_id") else { continue }
            fieldsByObject[object, default: [:]][field.string("name")] = field.string("value")
        }
        var actionsByEvent: [Int: [String]] = [:]
        for action in AdminDataRows(results[2]).all {
            guard let event = action.int("event_id") else { continue }
            actionsByEvent[event, default: []].append(action.string("package") + "." + action.string("name"))
        }
        let events = AdminDataRows(results[1]).all.map { event in
            let id = event.int("event_id") ?? 0
            return SQLServerXEEventSpec(package: event.string("package"), name: event.string("name"), actions: actionsByEvent[id] ?? [],
                                        predicate: event.nonEmpty("predicate").map { .raw($0) }, fields: fieldsByObject[id] ?? [:])
        }
        let targets = AdminDataRows(results[3]).all.map { target in
            SQLServerXETarget(package: target.string("package"), name: target.string("name"), fields: fieldsByObject[target.int("target_id") ?? -1] ?? [:])
        }
        let latency = row.int("max_dispatch_latency") ?? 30_000
        let options = SQLServerXESessionOptions(
            maxMemoryKB: row.int("max_memory") ?? 4096,
            retention: SQLServerXESessionOptions.Retention(rawValue: row.string("event_retention_mode_desc")) ?? .singleEventLoss,
            maxDispatchLatencySeconds: latency <= 0 || latency >= 2_147_483_647 ? nil : max(latency / 1000, 1), maxEventSizeKB: row.int("max_event_size") ?? 0,
            partitioning: SQLServerXESessionOptions.Partitioning(rawValue: row.string("memory_partition_mode_desc")) ?? .none,
            tracksCausality: row.flag("track_causality"), startsWithServer: row.flag("startup_state"))
        return SQLServerXESessionDefinition(name: row.string("name"), scope: scope, events: events, targets: targets, options: options)
    }

    /// The event library: events with their categories and channels, global fields, targets with their parameters,
    /// comparators and predicate sources, private ones left out; read in `database` when one is given (a database’s
    /// sessions’ sheet).
    public static func library(database: String? = nil, session: any SQLServerSession) async throws -> SQLServerXELibrary {
        let visible = "(o.capabilities_desc IS NULL OR o.capabilities_desc NOT LIKE N'%private%') AND (p.capabilities_desc IS NULL OR p.capabilities_desc NOT LIKE N'%private%')"
        let results = try await AdminDataFailure.explaining("read the event library", permission: "allowed VIEW SERVER STATE") {
            try await session.execute("""
                SELECT p.name AS package, o.name, o.description, kw.map_value AS category, ch.map_value AS channel
                FROM sys.dm_xe_objects AS o
                JOIN sys.dm_xe_packages AS p ON p.guid = o.package_guid
                LEFT JOIN sys.dm_xe_object_columns AS kc ON kc.object_name = o.name AND kc.object_package_guid = o.package_guid AND kc.name = N'KEYWORD'
                LEFT JOIN sys.dm_xe_map_values AS kw ON kw.object_package_guid = o.package_guid AND kw.name = N'keyword_map'
                                                    AND CONVERT(nvarchar(20), kw.map_key) = kc.column_value
                LEFT JOIN sys.dm_xe_object_columns AS cc ON cc.object_name = o.name AND cc.object_package_guid = o.package_guid AND cc.name = N'CHANNEL'
                LEFT JOIN (SELECT DISTINCT map_key, map_value FROM sys.dm_xe_map_values WHERE name = N'etw_channel') AS ch
                       ON CONVERT(nvarchar(20), ch.map_key) = cc.column_value
                WHERE o.object_type = N'event' AND \(visible)
                ORDER BY p.name, o.name;
                SELECT p.name AS package, o.name, o.description, o.object_type
                FROM sys.dm_xe_objects AS o JOIN sys.dm_xe_packages AS p ON p.guid = o.package_guid
                WHERE o.object_type IN (N'action', N'target', N'pred_compare', N'pred_source') AND \(visible)
                ORDER BY o.object_type, p.name, o.name;
                SELECT p.name AS package, c.object_name, c.name, c.type_name, c.column_value, c.description, c.capabilities_desc
                FROM sys.dm_xe_object_columns AS c
                JOIN sys.dm_xe_objects AS o ON o.name = c.object_name AND o.package_guid = c.object_package_guid AND o.object_type = N'target'
                JOIN sys.dm_xe_packages AS p ON p.guid = c.object_package_guid
                WHERE c.column_type = N'customizable'
                ORDER BY c.object_name, c.column_id;
                """, in: database ?? AdminDataSQL.serverDatabase(session))
        }
        guard results.count >= 3 else { throw SQLServerToolsError(.failed, "PuggleDB couldn’t read the event library.") }
        let events = AdminDataRows(results[0]).all.map { row in
            SQLServerXEEventInfo(package: row.string("package"), name: row.string("name"), description: row.string("description"),
                                 category: row.nonEmpty("category"), channel: row.nonEmpty("channel"))
        }
        let objects = AdminDataRows(results[1]).all
        func kind(_ type: String) -> [SQLServerXEObject] {
            objects.filter { $0.string("object_type") == type }.map { SQLServerXEObject(package: $0.string("package"), name: $0.string("name"),
                                                                                         description: $0.string("description")) }
        }
        var parameters: [String: [SQLServerXEColumn]] = [:]
        for row in AdminDataRows(results[2]).all {
            let key = row.string("package") + "." + row.string("object_name")
            parameters[key, default: []].append(column(row, kind: .customizable))
        }
        let targets = kind("target").map { SQLServerXETargetInfo(package: $0.package, name: $0.name, description: $0.description, parameters: parameters[$0.id] ?? []) }
        return SQLServerXELibrary(events: events, actions: kind("action"), targets: targets, comparators: kind("pred_compare"), predicateSources: kind("pred_source"))
    }

    /// An event’s fields: those it always carries, then those a session may set, each with its type and description;
    /// read in `database` when one is given.
    public static func columns(of event: SQLServerXEEventInfo, database: String? = nil, session: any SQLServerSession) async throws -> [SQLServerXEColumn] {
        let result = try await AdminDataFailure.explaining("read the event’s fields") {
            try await session.query("""
                SELECT c.name, c.type_name, c.column_type, c.column_value, c.description, c.capabilities_desc
                FROM sys.dm_xe_object_columns AS c
                JOIN sys.dm_xe_packages AS p ON p.guid = c.object_package_guid
                WHERE c.object_name = \(AdminDataSQL.literal(event.name)) AND p.name = \(AdminDataSQL.literal(event.package))
                  AND c.column_type IN (N'data', N'customizable')
                ORDER BY CASE c.column_type WHEN N'data' THEN 0 ELSE 1 END, c.name
                """, in: database ?? AdminDataSQL.serverDatabase(session))
        }
        return AdminDataRows(result).all.map { column($0, kind: $0.string("column_type") == "customizable" ? .customizable : .data) }
    }

    /// The names a map gives its values (`wait_types`, `keyword_map`…), in key order: what a predicate on a mapped field
    /// compares with; read in `database` when one is given.
    public static func mapValues(_ map: String, package: String? = nil, database: String? = nil,
                                 session: any SQLServerSession) async throws -> [(key: Int, value: String)] {
        let filter = package.map { " AND p.name = \(AdminDataSQL.literal($0))" } ?? ""
        let result = try await AdminDataFailure.explaining("read the event map’s values") {
            try await session.query("""
                SELECT DISTINCT m.map_key, m.map_value
                FROM sys.dm_xe_map_values AS m JOIN sys.dm_xe_packages AS p ON p.guid = m.object_package_guid
                WHERE m.name = \(AdminDataSQL.literal(map))\(filter)
                ORDER BY m.map_key
                """, in: database ?? AdminDataSQL.serverDatabase(session))
        }
        return AdminDataRows(result).all.compactMap { row in row.int("map_key").map { ($0, row.string("map_value")) } }
    }

    // MARK: Writing

    /// `CREATE EVENT SESSION [name] ON SERVER ADD EVENT …, ADD EVENT … ADD TARGET …, ADD TARGET … WITH (…);`.
    public static func createSQL(_ definition: SQLServerXESessionDefinition) -> String {
        var sql = "CREATE EVENT SESSION \(AdminDataSQL.name(definition.name)) ON \(definition.scope.keyword)\n"
        sql += definition.events.map { "ADD EVENT " + $0.sql }.joined(separator: ",\n")
        if !definition.targets.isEmpty { sql += "\n" + definition.targets.map { "ADD TARGET " + $0.sql }.joined(separator: ",\n") }
        return sql + "\n" + definition.options.sql + ";"
    }

    /// The statements that turn session `old` into `new`: events and targets dropped, then added (a changed one is
    /// dropped and added again, as there’s no ALTER for them), then the options. A running session is stopped first and
    /// started again after when options other than the start-up state change, which the server refuses while it runs.
    /// Renaming isn’t possible: the session is dropped and created under the new name.
    public static func alterSQL(from old: SQLServerXESessionDefinition, to new: SQLServerXESessionDefinition, isRunning: Bool) -> [String] {
        guard old.name == new.name, old.scope == new.scope else {
            return [dropSQL(old.name, scope: old.scope), createSQL(new)] + (isRunning ? [stateSQL(new.name, scope: new.scope, start: true)] : [])
        }
        let session = "ALTER EVENT SESSION \(AdminDataSQL.name(new.name)) ON \(new.scope.keyword)"
        var statements: [String] = []
        let oldEvents = Dictionary(old.events.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let newEvents = Dictionary(new.events.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        for event in old.events where newEvents[event.id.lowercased()] != event {
            statements.append("\(session) DROP EVENT \(event.id);")
        }
        for event in new.events where oldEvents[event.id.lowercased()] != event {
            statements.append("\(session) ADD EVENT \(event.sql);")
        }
        let oldTargets = Dictionary(old.targets.map { ($0.package + "." + $0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let newTargets = Dictionary(new.targets.map { ($0.package + "." + $0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for target in old.targets where newTargets[target.package + "." + target.name] != target {
            statements.append("\(session) DROP TARGET \(target.package).\(target.name);")
        }
        for target in new.targets where oldTargets[target.package + "." + target.name] != target {
            statements.append("\(session) ADD TARGET \(target.sql);")
        }
        let optionsChanged = old.options != new.options
        if optionsChanged { statements.append("\(session) \(new.options.sql);") }
        if isRunning, optionsChanged, old.options.withoutStartup != new.options.withoutStartup {
            statements.insert(stateSQL(new.name, scope: new.scope, start: false), at: 0)
            statements.append(stateSQL(new.name, scope: new.scope, start: true))
        }
        return statements
    }

    /// `DROP EVENT SESSION [name] ON SERVER;`.
    public static func dropSQL(_ name: String, scope: SQLServerXEScope) -> String {
        "DROP EVENT SESSION \(AdminDataSQL.name(name)) ON \(scope.keyword);"
    }

    /// `ALTER EVENT SESSION [name] ON SERVER STATE = START;` (or STOP).
    public static func stateSQL(_ name: String, scope: SQLServerXEScope, start: Bool) -> String {
        "ALTER EVENT SESSION \(AdminDataSQL.name(name)) ON \(scope.keyword) STATE = \(start ? "START" : "STOP");"
    }

    /// Makes a session (`createSQL`), starting it when asked, after checking the definition; a database’s, in `database`.
    public static func create(_ definition: SQLServerXESessionDefinition, starting: Bool = false, database: String? = nil,
                              session: any SQLServerSession) async throws {
        if let problem = definition.problems(server: session.server).first { throw SQLServerToolsError(.invalid, problem) }
        try await run([createSQL(definition)] + (starting ? [stateSQL(definition.name, scope: definition.scope, start: true)] : []),
                      action: "make the event session", in: place(definition.scope, database, session: session), session: session)
    }

    /// Changes a session (`alterSQL`), after checking the new definition; nothing is sent when nothing changed. A
    /// database’s session is changed in `database`.
    public static func save(_ new: SQLServerXESessionDefinition, over old: SQLServerXESessionDefinition, isRunning: Bool, database: String? = nil,
                            session: any SQLServerSession) async throws {
        if let problem = new.problems(server: session.server).first { throw SQLServerToolsError(.invalid, problem) }
        try await run(alterSQL(from: old, to: new, isRunning: isRunning), action: "change the event session", in: place(new.scope, database, session: session),
                      session: session)
    }

    /// Starts or stops a session; a database’s, in `database`.
    public static func setRunning(_ name: String, scope: SQLServerXEScope, _ running: Bool, database: String? = nil, session: any SQLServerSession) async throws {
        try await run([stateSQL(name, scope: scope, start: running)], action: running ? "start the event session" : "stop the event session",
                      in: place(scope, database, session: session), session: session)
    }

    /// Drops a session; a database’s, in `database`.
    public static func drop(_ name: String, scope: SQLServerXEScope, database: String? = nil, session: any SQLServerSession) async throws {
        try await run([dropSQL(name, scope: scope)], action: "drop the event session", in: place(scope, database, session: session), session: session)
    }

    // MARK: Target data

    /// What one of a running session’s targets holds now: a ring buffer’s or pair-matching target’s events, a
    /// histogram’s buckets, an event counter’s counts, or an event file’s file and buffers; a database’s session’s, read
    /// in `database`.
    public static func targetData(of name: String, target: String, scope: SQLServerXEScope? = nil, database: String? = nil,
                                  session: any SQLServerSession) async throws -> SQLServerXETargetData {
        let scope = scope ?? .default(for: session.server)
        let views = Views(scope)
        let result = try await AdminDataFailure.explaining("read the target’s data", permission: "allowed VIEW SERVER STATE") {
            try await session.query("""
                SELECT CONVERT(nvarchar(max), t.target_data) AS target_data
                FROM \(views.running) AS s JOIN \(views.runningTargets) AS t ON t.event_session_address = s.address
                WHERE s.name = \(AdminDataSQL.literal(name)) AND t.target_name = \(AdminDataSQL.literal(target))
                """, in: place(scope, database, session: session))
        }
        guard let xml = AdminDataRows(result).all.first?.text("target_data") else {
            throw SQLServerToolsError(.notFound, "“\(name)” isn’t running, or has no \(target) target: start it to read what it holds.")
        }
        return SQLServerXEParsing.targetData(xml)
    }

    // MARK: Pieces

    /// The catalog views and DMVs for a scope.
    struct Views {
        let sessions, events, actions, targets, fields, running, runningTargets: String

        init(_ scope: SQLServerXEScope) {
            let prefix = scope == .server ? "sys.server_event_session" : "sys.database_event_session"
            sessions = prefix + "s"
            events = prefix + "_events"
            actions = prefix + "_actions"
            targets = prefix + "_targets"
            fields = prefix + "_fields"
            running = scope == .server ? "sys.dm_xe_sessions" : "sys.dm_xe_database_sessions"
            runningTargets = scope == .server ? "sys.dm_xe_session_targets" : "sys.dm_xe_database_session_targets"
        }
    }

    static func column(_ row: AdminDataRow, kind: SQLServerXEColumn.Kind) -> SQLServerXEColumn {
        SQLServerXEColumn(name: row.string("name"), type: row.string("type_name"), kind: kind,
                          defaultValue: row.nonEmpty("column_value").flatMap { $0.uppercased() == "NULL" ? nil : $0 }, description: row.string("description"),
                          isMandatory: row.string("capabilities_desc").lowercased().contains("mandatory"))
    }

    /// The database statements about a scope’s sessions run in: a database’s sessions, in `database` (the session’s own
    /// when nil); the server’s, where server-level reads run (`AdminDataSQL.serverDatabase`), whatever `database` says.
    static func place(_ scope: SQLServerXEScope, _ database: String?, session: any SQLServerSession) -> String {
        guard scope == .database, let database, !database.isEmpty else { return AdminDataSQL.serverDatabase(session) }
        return database
    }

    /// Runs statements one after another in `database`, turning the server’s refusal into a sentence about `action`.
    static func run(_ statements: [String], action: String, in database: String, session: any SQLServerSession) async throws {
        for statement in statements {
            do {
                _ = try await session.execute(statement, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(60)))
            } catch let error as any RelationalServerError where !error.isTimeout {
                throw AdminDataFailure.sentence(for: error.serverMessage, action: action, permission: "allowed ALTER ANY EVENT SESSION")
            }
        }
    }
}
