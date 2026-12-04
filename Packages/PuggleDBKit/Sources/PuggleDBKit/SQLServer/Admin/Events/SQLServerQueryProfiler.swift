import Foundation

/// A row of the Query Profiler: one event, with the columns a trace shows.
public struct SQLServerProfilerEvent: Hashable, Sendable, Identifiable {
    /// The event’s identity within the profiler.
    public var id: String
    /// What happened, in words: "Batch completed", "RPC starting", "Login".
    public var eventClass: String
    /// The event’s name: "sql_batch_completed".
    public var eventName: String
    /// The batch’s text, the procedure call, or a login’s options.
    public var text: String?
    /// The client application.
    public var application: String?
    /// The login that sent it.
    public var login: String?
    /// The client’s host name.
    public var host: String?
    /// The client’s process ID.
    public var clientProcessID: Int?
    /// The server session it came from.
    public var sessionID: Int?
    /// The database it ran in.
    public var database: String?
    /// Milliseconds, for events that finish something.
    public var durationMS: Double?
    /// Milliseconds of CPU it used.
    public var cpuMS: Double?
    /// Pages it read from memory.
    public var logicalReads: Int64?
    /// Pages it wrote.
    public var writes: Int64?
    /// Rows it returned or changed.
    public var rowCount: Int64?
    /// "OK", "Error" or "Abort", for events that finish something.
    public var result: String?
    /// When the event happened (it finished, for events that finish something).
    public var timestamp: Date?
    /// When what it finished started: its timestamp less its duration.
    public var started: Date?

    public init(id: String, eventClass: String, eventName: String, text: String? = nil, application: String? = nil, login: String? = nil, host: String? = nil,
                clientProcessID: Int? = nil, sessionID: Int? = nil, database: String? = nil, durationMS: Double? = nil, cpuMS: Double? = nil,
                logicalReads: Int64? = nil, writes: Int64? = nil, rowCount: Int64? = nil, result: String? = nil, timestamp: Date? = nil, started: Date? = nil) {
        self.id = id
        self.eventClass = eventClass
        self.eventName = eventName
        self.text = text
        self.application = application
        self.login = login
        self.host = host
        self.clientProcessID = clientProcessID
        self.sessionID = sessionID
        self.database = database
        self.durationMS = durationMS
        self.cpuMS = cpuMS
        self.logicalReads = logicalReads
        self.writes = writes
        self.rowCount = rowCount
        self.result = result
        self.timestamp = timestamp
        self.started = started
    }

    /// The row for a captured event.
    public init(_ event: SQLServerXEEvent) {
        func number(_ name: String) -> Double? { event.fields.first { $0.name == name }.flatMap { Double($0.value) } }
        func count(_ name: String) -> Int64? { event.fields.first { $0.name == name }.flatMap { Int64($0.value) } }
        let duration = number("duration").map { $0 / 1000 }
        let finishes = event.name.hasSuffix("_completed") || event.name == "logout"
        self.init(id: event.id, eventClass: Self.className(event.name), eventName: event.name,
                  text: event.value("batch_text") ?? event.value("statement") ?? event.value("options_text") ?? event.value("sql_text"),
                  application: event.value("client_app_name"), login: event.value("server_principal_name") ?? event.value("username") ?? event.value("nt_username"),
                  host: event.value("client_hostname"), clientProcessID: event.value("client_pid").flatMap { Int($0) },
                  sessionID: event.value("session_id").flatMap { Int($0) }, database: event.value("database_name"), durationMS: duration,
                  cpuMS: number("cpu_time").map { $0 / 1000 }, logicalReads: count("logical_reads"), writes: count("writes"), rowCount: count("row_count"),
                  result: finishes ? event.value("result") : nil, timestamp: event.timestamp,
                  started: finishes ? event.timestamp.flatMap { time in duration.map { time.addingTimeInterval(-$0 / 1000) } } : event.timestamp)
    }

    /// "Batch completed" for "sql_batch_completed"; other names as they are.
    static func className(_ name: String) -> String {
        switch name {
        case "sql_batch_starting": "Batch starting"
        case "sql_batch_completed": "Batch completed"
        case "rpc_starting": "RPC starting"
        case "rpc_completed": "RPC completed"
        case "sql_statement_completed", "sp_statement_completed": "Statement completed"
        case "login": "Login"
        case "logout": "Logout"
        case "existing_connection": "Existing connection"
        case "attention": "Attention"
        default: name
        }
    }
}

/// What one reading of the Query Profiler found.
public struct SQLServerProfilerReading: Hashable, Sendable {
    /// The events new since the last reading, oldest first.
    public var events: [SQLServerProfilerEvent]
    /// Events the server dropped because the profiler’s buffers were full.
    public var droppedEvents: Int?
    /// The ring buffer was too big to read whole, so its oldest events were left out.
    public var isTruncated: Bool
    /// The profiler’s session runs (someone may have stopped or dropped it).
    public var isRunning: Bool

    public init(events: [SQLServerProfilerEvent] = [], droppedEvents: Int? = nil, isTruncated: Bool = false, isRunning: Bool = true) {
        self.events = events
        self.droppedEvents = droppedEvents
        self.isTruncated = isTruncated
        self.isRunning = isRunning
    }
}

/// The Query Profiler: an event session of PuggleDB’s own (`puggledb_profiler_…`) that collects what clients send the
/// server, read every second or two from its ring buffer on a connection of its own, whose statements it leaves out.
/// Stopping drops the session. Its name carries its connection’s session ID and login time, so a session left behind
/// by a crash is found and dropped at the next connection (`cleanUpLeftovers`) without touching another PuggleDB’s.
public final class SQLServerQueryProfiler: Sendable {
    /// Which events it collects.
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        /// Logins, logouts and existing connections, attentions, procedure calls and batches as they finish, and batches
        /// as they start.
        case standard
        /// Logins, logouts and existing connections, and procedure calls and batches as they start: what clients send.
        case tsql

        /// “Standard” or “T-SQL”.
        public var title: String {
            switch self {
            case .standard: "Standard"
            case .tsql: "T-SQL"
            }
        }
    }

    /// What the profiler keeps; every condition given must hold.
    public struct Filter: Hashable, Sendable {
        /// Only what runs in this database.
        public var database: String?
        /// Only what this application sends.
        public var application: String?
        /// Only what this login sends.
        public var login: String?
        /// Events that finish something, only when they took at least this long; others are kept.
        public var minimumDurationMS: Int?
        /// Batches and procedure calls whose text holds this, without regard to case.
        public var textContains: String?

        public init(database: String? = nil, application: String? = nil, login: String? = nil, minimumDurationMS: Int? = nil, textContains: String? = nil) {
            self.database = database
            self.application = application
            self.login = login
            self.minimumDurationMS = minimumDurationMS
            self.textContains = textContains
        }
    }

    /// What its sessions’ names start with.
    public static let namePrefix = "puggledb_profiler_"

    /// Its event session’s name: `puggledb_profiler_<session ID>_<login time>`.
    public let sessionName: String
    /// Where its session lives.
    public let scope: SQLServerXEScope
    /// Which events it collects.
    public let kind: Kind
    private let connection: any SQLServerConnection
    private let reader: SQLServerXELiveReader
    private let stopped = LockedValue(false)

    private init(sessionName: String, scope: SQLServerXEScope, kind: Kind, connection: any SQLServerConnection) {
        self.sessionName = sessionName
        self.scope = scope
        self.kind = kind
        self.connection = connection
        reader = SQLServerXELiveReader(sessionName: sessionName, scope: scope, source: .ringBuffer)
    }

    /// The session a profiler of `kind` makes, named `name`, leaving out the statements of session `processID` (its own
    /// connection’s). On Azure SQL Database (database scope) only batches, procedure calls and attentions are
    /// collected.
    public static func definition(_ kind: Kind, filter: Filter = Filter(), name: String, scope: SQLServerXEScope, excludingSession processID: Int?) -> SQLServerXESessionDefinition {
        var common: [SQLServerXEPredicate] = []
        if let processID { common.append(.compare(field: "sqlserver.session_id", .notEqual, .number(String(processID)))) }
        if let database = filter.database, !database.isEmpty { common.append(.compare(field: "sqlserver.database_name", .equal, .text(database))) }
        if let application = filter.application, !application.isEmpty { common.append(.compare(field: "sqlserver.client_app_name", .equal, .text(application))) }
        if let login = filter.login, !login.isEmpty { common.append(.compare(field: "sqlserver.server_principal_name", .equal, .text(login))) }
        let notSystem = SQLServerXEPredicate.compare(field: "sqlserver.is_system", .equal, .bool(false))
        let actions = kind == .standard
            ? ["package0.event_sequence", "sqlserver.client_app_name", "sqlserver.client_hostname", "sqlserver.client_pid", "sqlserver.database_name",
               "sqlserver.nt_username", "sqlserver.query_hash", "sqlserver.server_principal_name", "sqlserver.session_id"]
            : ["package0.event_sequence", "sqlserver.client_app_name", "sqlserver.client_hostname", "sqlserver.database_name", "sqlserver.server_principal_name",
               "sqlserver.session_id"]
        func predicate(_ parts: [SQLServerXEPredicate]) -> SQLServerXEPredicate? {
            parts.isEmpty ? nil : parts.count == 1 ? parts[0] : .and(parts)
        }
        func work(_ name: String, textField: String, finishes: Bool) -> SQLServerXEEventSpec {
            var parts = [notSystem] + common
            if finishes, let minimum = filter.minimumDurationMS, minimum > 0 { parts.append(.compare(field: "duration", .greaterOrEqual, .number(String(minimum * 1000)))) }
            if let text = filter.textContains, !text.isEmpty {
                let pattern = "%" + SQLServerConditionWriter.escapedForLike(text) + "%"
                parts.append(.function("sqlserver.like_i_sql_unicode_string", field: textField, .text(pattern)))
            }
            return SQLServerXEEventSpec(name: name, actions: actions, predicate: predicate(parts))
        }
        func connection(_ name: String, collectsOptions: Bool) -> SQLServerXEEventSpec {
            SQLServerXEEventSpec(name: name, actions: actions, predicate: predicate(common), fields: collectsOptions ? ["collect_options_text": "1"] : [:])
        }
        var events: [SQLServerXEEventSpec] = []
        if scope == .server {
            events += [connection("existing_connection", collectsOptions: true), connection("login", collectsOptions: true), connection("logout", collectsOptions: false)]
        }
        switch kind {
        case .standard:
            events += [SQLServerXEEventSpec(name: "attention", actions: actions, predicate: predicate([notSystem] + common)),
                       work("rpc_completed", textField: "statement", finishes: true), work("sql_batch_completed", textField: "batch_text", finishes: true),
                       work("sql_batch_starting", textField: "batch_text", finishes: false)]
        case .tsql:
            events += [work("rpc_starting", textField: "statement", finishes: false), work("sql_batch_starting", textField: "batch_text", finishes: false)]
        }
        return SQLServerXESessionDefinition(name: name, scope: scope, events: events, targets: [.ringBuffer(maxMemoryKB: 4096, maxEvents: 1000)],
                                            options: SQLServerXESessionOptions(maxMemoryKB: 8192, maxDispatchLatencySeconds: 1))
    }

    /// Starts a profiler: a connection of its own, a session named after that connection, made and started on it. A
    /// login that may not make event sessions gets a sentence saying what it needs.
    public static func start(_ kind: Kind, filter: Filter = Filter(), session: any SQLServerSession) async throws -> SQLServerQueryProfiler {
        let scope = SQLServerXEScope.default(for: session.server)
        // The filter’s text goes in the session’s WHERE, which takes only quoted text: checked before anything opens.
        if let problem = definition(kind, filter: filter, name: namePrefix, scope: scope, excludingSession: nil).quotedOnlyProblems.first {
            throw SQLServerToolsError(.invalid, problem)
        }
        let connection = try await session.openConnection(database: AdminDataSQL.serverDatabase(session))
        do {
            let identity = try await connection.query("""
                SELECT @@SPID AS spid, CONVERT(varchar(23), login_time, 121) AS login_time FROM sys.dm_exec_sessions WHERE session_id = @@SPID
                """)
            guard let row = AdminDataRows(identity).all.first, let spid = row.int("spid") else {
                throw SQLServerToolsError(.failed, "PuggleDB couldn’t read its connection’s session, so the Query Profiler can’t start.")
            }
            let name = namePrefix + "\(spid)_" + row.string("login_time").filter(\.isNumber)
            let definition = definition(kind, filter: filter, name: name, scope: scope, excludingSession: spid)
            let permission = scope == .server ? "allowed ALTER ANY EVENT SESSION" : "allowed ALTER ANY DATABASE EVENT SESSION"
            do {
                _ = try await connection.execute(SQLServerXESessions.createSQL(definition))
                _ = try await connection.execute(SQLServerXESessions.stateSQL(name, scope: scope, start: true))
            } catch let error as any RelationalServerError where !error.isTimeout {
                _ = try? await connection.execute(SQLServerXESessions.dropSQL(name, scope: scope))
                throw AdminDataFailure.sentence(for: error.serverMessage, action: "start the Query Profiler", permission: permission)
            }
            return SQLServerQueryProfiler(sessionName: name, scope: scope, kind: kind, connection: connection)
        } catch {
            await connection.close()
            throw error
        }
    }

    /// The events since the last reading, oldest first.
    public func read() async throws -> SQLServerProfilerReading {
        guard !stopped.value else { return SQLServerProfilerReading(isRunning: false) }
        let reading = try await reader.read(on: connection)
        return SQLServerProfilerReading(events: reading.events.map(SQLServerProfilerEvent.init), droppedEvents: reading.droppedEvents,
                                        isTruncated: reading.isTruncated, isRunning: reading.isRunning)
    }

    /// Stops the profiler: drops its session and closes its connection. Never throws; a session it couldn’t drop is
    /// cleaned up at the next connection.
    public func stop() async {
        let wasStopped = stopped.withLock { stopped in
            defer { stopped = true }
            return stopped
        }
        guard !wasStopped else { return }
        _ = try? await connection.execute(SQLServerXESessions.dropSQL(sessionName, scope: scope))
        await connection.close()
    }

    /// Drops profiler sessions a crash left behind: those whose connection (by session ID and login time in their name)
    /// is gone. Nothing is dropped when the login can’t see every session, so another PuggleDB’s profiler is never
    /// touched. Returns the names dropped.
    @discardableResult
    public static func cleanUpLeftovers(session: any SQLServerSession) async throws -> [String] {
        let scope = SQLServerXEScope.default(for: session.server)
        let views = SQLServerXESessions.Views(scope)
        let state = scope == .server ? "VIEW SERVER STATE" : "VIEW DATABASE STATE"
        let check = scope == .server ? "HAS_PERMS_BY_NAME(NULL, NULL, N'\(state)')" : "HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'\(state)')"
        let results = try await session.execute("""
            SELECT \(check) AS sees_all;
            SELECT name FROM \(views.sessions) WHERE name LIKE N'puggledb[_]profiler[_]%';
            SELECT session_id, CONVERT(varchar(23), login_time, 121) AS login_time FROM sys.dm_exec_sessions;
            """, in: AdminDataSQL.serverDatabase(session))
        guard results.count >= 3, AdminDataRows(results[0]).all.first?.flag("sees_all") == true else { return [] }
        let live = Set(AdminDataRows(results[2]).all.map { "\($0.string("session_id"))_" + $0.string("login_time").filter(\.isNumber) })
        let leftovers = AdminDataRows(results[1]).all.map { $0.string("name") }.filter { name in
            let owner = String(name.dropFirst(namePrefix.count))
            return name.hasPrefix(namePrefix) && !live.contains(owner)
        }
        for name in leftovers {
            _ = try? await session.execute(SQLServerXESessions.dropSQL(name, scope: scope), in: AdminDataSQL.serverDatabase(session))
        }
        return leftovers
    }
}
