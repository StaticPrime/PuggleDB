import Foundation

// MARK: Sessions

/// Where an event session lives: on the server, or in one database (Azure SQL Database’s only kind; Managed Instance has
/// both).
public enum SQLServerXEScope: String, Hashable, Sendable, Codable, CaseIterable {
    case server
    case database

    /// "SERVER" or "DATABASE", as `ON …` writes it.
    var keyword: String { self == .server ? "SERVER" : "DATABASE" }

    /// The scope sessions have on this server: database-scoped on Azure SQL Database, server-scoped elsewhere.
    public static func `default`(for server: SQLServerServerInfo) -> SQLServerXEScope {
        server.isAzureSQLDatabase ? .database : .server
    }
}

/// An event session as the sessions list shows it.
public struct SQLServerXESession: Hashable, Sendable, Identifiable {
    /// The session’s name.
    public var name: String
    /// Where it lives.
    public var scope: SQLServerXEScope
    /// It runs now.
    public var isRunning: Bool
    /// Starts with the server (STARTUP_STATE = ON).
    public var startsWithServer: Bool
    /// How many events it collects.
    public var eventCount: Int
    /// Its targets’ names: "event_file", "ring_buffer"…
    public var targets: [String]
    /// When it was started, in the server’s time, while it runs.
    public var started: Date?
    /// Events and buffers it dropped since it started, while it runs.
    public var droppedEvents: Int?
    /// Buffers it dropped since it started, while it runs.
    public var droppedBuffers: Int?

    /// Its identity: its scope and name.
    public var id: String { scope.rawValue + ":" + name }

    public init(name: String, scope: SQLServerXEScope = .server, isRunning: Bool = false, startsWithServer: Bool = false, eventCount: Int = 0, targets: [String] = [],
                started: Date? = nil, droppedEvents: Int? = nil, droppedBuffers: Int? = nil) {
        self.name = name
        self.scope = scope
        self.isRunning = isRunning
        self.startsWithServer = startsWithServer
        self.eventCount = eventCount
        self.targets = targets
        self.started = started
        self.droppedEvents = droppedEvents
        self.droppedBuffers = droppedBuffers
    }

    /// One of the sessions SQL Server ships and uses itself (system_health, AlwaysOn_health, telemetry…), which are best
    /// left as they are.
    public var isBuiltIn: Bool {
        ["system_health", "alwayson_health", "telemetry_events", "telemetry_xevents", "hkenginexesession", "sp_server_diagnostics session"].contains(name.lowercased())
    }

    /// One PuggleDB made for itself (the Query Profiler’s), named `puggledb_…`.
    public var isPuggleDB: Bool { name.lowercased().hasPrefix("puggledb_") }

    /// Whether its events can be watched live: it has a ring_buffer or event_file target.
    public var canBeWatched: Bool { targets.contains("ring_buffer") || targets.contains("event_file") }
}

/// A filter on an event (an event session’s WHERE), as a tree the editor builds and writes as T-SQL. A predicate read
/// from the server is kept as its text (`.raw`).
public indirect enum SQLServerXEPredicate: Hashable, Sendable {
    /// How a field is compared with a value.
    public enum Comparison: String, Hashable, Sendable, CaseIterable {
        case equal = "="
        case notEqual = "<>"
        case greater = ">"
        case greaterOrEqual = ">="
        case less = "<"
        case lessOrEqual = "<="
    }

    /// A value to compare with.
    public enum Value: Hashable, Sendable {
        /// A number, written as it is.
        case number(String)
        case text(String)
        case bool(Bool)

        var sql: String {
            switch self {
            case .number(let text): "(" + text + ")"
            case .text(let text): AdminDataSQL.literal(text)
            case .bool(let value): value ? "(1)" : "(0)"
            }
        }
    }

    /// A field compared with a value: an event’s own field ("duration") or a global field ("sqlserver.is_system").
    case compare(field: String, Comparison, Value)
    /// A comparator from the event library applied to a field and a value:
    /// `sqlserver.like_i_sql_unicode_string(sqlserver.sql_text, N'%orders%')`.
    case function(String, field: String, Value)
    case and([SQLServerXEPredicate])
    case or([SQLServerXEPredicate])
    case not(SQLServerXEPredicate)
    /// T-SQL as the server keeps it.
    case raw(String)

    /// The predicate as T-SQL for an event’s WHERE: `([duration] > (1000000) AND [sqlserver].[is_system] = (0))`.
    public var sql: String {
        switch self {
        case .compare(let field, let comparison, let value):
            return Self.fieldSQL(field) + " " + comparison.rawValue + " " + value.sql
        case .function(let name, let field, let value):
            return Self.fieldSQL(name) + "(" + Self.fieldSQL(field) + ", " + value.sql + ")"
        case .and(let parts):
            return parts.count == 1 ? parts[0].sql : "(" + parts.map(\.sql).joined(separator: " AND ") + ")"
        case .or(let parts):
            return parts.count == 1 ? parts[0].sql : "(" + parts.map(\.sql).joined(separator: " OR ") + ")"
        case .not(let part):
            return "NOT (" + part.sql + ")"
        case .raw(let text):
            return text
        }
    }

    /// "duration" as `[duration]`, "sqlserver.is_system" as `[sqlserver].[is_system]`.
    static func fieldSQL(_ field: String) -> String {
        field.split(separator: ".", maxSplits: 1).map { AdminDataSQL.name(String($0)) }.joined(separator: ".")
    }

    /// The text values it compares with, at every level (not those inside `.raw`, which is written as it is).
    var textValues: [String] {
        switch self {
        case .compare(_, _, .text(let text)), .function(_, _, .text(let text)): [text]
        case .compare, .function, .raw: []
        case .and(let parts), .or(let parts): parts.flatMap(\.textValues)
        case .not(let part): part.textValues
        }
    }
}

/// An event an event session collects, with the global fields (actions) it adds, its filter and the fields it sets.
public struct SQLServerXEEventSpec: Hashable, Sendable, Identifiable {
    /// The event’s package: “sqlserver”, “sqlos”.
    public var package: String
    /// The event’s name.
    public var name: String
    /// Global fields added to each event: "sqlserver.client_app_name", "package0.event_sequence".
    public var actions: [String]
    /// Its filter (WHERE); nil keeps every event.
    public var predicate: SQLServerXEPredicate?
    /// Customizable fields set for the event: `collect_batch_text = 1`.
    public var fields: [String: String]

    /// “package.name”.
    public var id: String { package + "." + name }

    public init(package: String = "sqlserver", name: String, actions: [String] = [], predicate: SQLServerXEPredicate? = nil, fields: [String: String] = [:]) {
        self.package = package
        self.name = name
        self.actions = actions
        self.predicate = predicate
        self.fields = fields
    }

    /// `sqlserver.sql_batch_completed (SET … ACTION (…) WHERE …)`.
    var sql: String {
        var parts: [String] = []
        if !fields.isEmpty { parts.append("SET " + fields.sorted { $0.key < $1.key }.map { "\($0.key) = \(SQLServerXETarget.valueSQL($0.value))" }.joined(separator: ", ")) }
        if !actions.isEmpty { parts.append("ACTION (" + actions.joined(separator: ", ") + ")") }
        if let predicate { parts.append("WHERE " + (predicate.sql.hasPrefix("(") ? predicate.sql : "(" + predicate.sql + ")")) }
        return "\(package).\(name)" + (parts.isEmpty ? "" : " (\n        " + parts.joined(separator: "\n        ") + ")")
    }
}

/// Where an event session keeps what it collects.
public enum SQLServerXETarget: Hashable, Sendable {
    /// Files on the server (`.xel`; on Azure, a blob URL), rolled over as they fill.
    case eventFile(path: String, maxFileSizeMB: Int? = nil, maxRolloverFiles: Int? = nil)
    /// The newest events in memory, lost when the session stops.
    case ringBuffer(maxMemoryKB: Int? = nil, maxEvents: Int? = nil)
    /// Counts per distinct value of an event field or global field.
    case histogram(source: String, sourceIsAction: Bool = true, filteringEvent: String? = nil, slots: Int? = nil)
    /// Counts per event.
    case eventCounter
    /// Any other target, with its fields: pair_matching, etw_classic_sync_target.
    case other(package: String, name: String, fields: [String: String])

    /// "event_file", "ring_buffer", "histogram", "event_counter"…
    public var name: String {
        switch self {
        case .eventFile: "event_file"
        case .ringBuffer: "ring_buffer"
        case .histogram: "histogram"
        case .eventCounter: "event_counter"
        case .other(_, let name, _): name
        }
    }

    /// The target’s package: “package0” for the built-in ones.
    public var package: String {
        if case .other(let package, _, _) = self { return package }
        return "package0"
    }

    /// The fields it sets, as the server takes them.
    public var fields: [String: String] {
        switch self {
        case .eventFile(let path, let size, let files):
            var fields = ["filename": path]
            if let size { fields["max_file_size"] = String(size) }
            if let files { fields["max_rollover_files"] = String(files) }
            return fields
        case .ringBuffer(let memory, let events):
            var fields: [String: String] = [:]
            if let memory { fields["max_memory"] = String(memory) }
            if let events { fields["max_events_limit"] = String(events) }
            return fields
        case .histogram(let source, let isAction, let event, let slots):
            var fields = ["source": source, "source_type": isAction ? "1" : "0"]
            if let event { fields["filtering_event_name"] = event }
            if let slots { fields["slots"] = String(slots) }
            return fields
        case .eventCounter:
            return [:]
        case .other(_, _, let fields):
            return fields
        }
    }

    /// A target from its package, name and fields, as the server lists them.
    public init(package: String, name: String, fields: [String: String]) {
        switch name.lowercased() {
        case "event_file" where fields["filename"] != nil:
            self = .eventFile(path: fields["filename"]!, maxFileSizeMB: fields["max_file_size"].flatMap { Int($0) }, maxRolloverFiles: fields["max_rollover_files"].flatMap { Int($0) })
        case "ring_buffer":
            self = .ringBuffer(maxMemoryKB: fields["max_memory"].flatMap { Int($0) }, maxEvents: fields["max_events_limit"].flatMap { Int($0) })
        case "histogram" where fields["source"] != nil:
            self = .histogram(source: fields["source"]!, sourceIsAction: fields["source_type"] != "0", filteringEvent: fields["filtering_event_name"],
                              slots: fields["slots"].flatMap { Int($0) })
        case "event_counter":
            self = .eventCounter
        default:
            self = .other(package: package, name: name, fields: fields)
        }
    }

    /// `package0.event_file (SET filename = N'…', max_file_size = (100))`.
    var sql: String {
        let set = fields.sorted { $0.key < $1.key }.map { "\($0.key) = \(Self.valueSQL($0.value))" }
        return "\(package).\(name)" + (set.isEmpty ? "" : " (SET " + set.joined(separator: ", ") + ")")
    }

    /// A field’s value as T-SQL: numbers in parentheses, everything else as N'…'.
    static func valueSQL(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-") }), trimmed.dropFirst().allSatisfy(\.isNumber) { return "(" + trimmed + ")" }
        return AdminDataSQL.literal(value)
    }
}

/// An event session’s own options.
public struct SQLServerXESessionOptions: Hashable, Sendable {
    /// What the session may lose under load.
    public enum Retention: String, Hashable, Sendable, CaseIterable {
        case singleEventLoss = "ALLOW_SINGLE_EVENT_LOSS"
        case multipleEventLoss = "ALLOW_MULTIPLE_EVENT_LOSS"
        /// Never loses an event, which can slow the server down.
        case noEventLoss = "NO_EVENT_LOSS"
    }

    /// How the session’s buffers are split.
    public enum Partitioning: String, Hashable, Sendable, CaseIterable {
        case none = "NONE"
        case perNode = "PER_NODE"
        case perCPU = "PER_CPU"
    }

    /// Memory for the session’s buffers, in kilobytes (4 MB by default).
    public var maxMemoryKB: Int
    /// What the session may lose under load.
    public var retention: Retention
    /// Seconds before buffered events reach the targets; nil to wait until the buffers fill (INFINITE).
    public var maxDispatchLatencySeconds: Int?
    /// The largest event, in kilobytes; 0 lets the server decide.
    public var maxEventSizeKB: Int
    /// How its buffers are split.
    public var partitioning: Partitioning
    /// Relates events to each other (TRACK_CAUSALITY).
    public var tracksCausality: Bool
    /// Starts with the server (STARTUP_STATE).
    public var startsWithServer: Bool
    /// Stops the session after this many seconds (SQL Server 2025, Azure SQL Database and Managed Instance); nil for no
    /// limit.
    public var maxDurationSeconds: Int?

    public init(maxMemoryKB: Int = 4096, retention: Retention = .singleEventLoss, maxDispatchLatencySeconds: Int? = 30, maxEventSizeKB: Int = 0,
                partitioning: Partitioning = .none, tracksCausality: Bool = false, startsWithServer: Bool = false, maxDurationSeconds: Int? = nil) {
        self.maxMemoryKB = maxMemoryKB
        self.retention = retention
        self.maxDispatchLatencySeconds = maxDispatchLatencySeconds
        self.maxEventSizeKB = maxEventSizeKB
        self.partitioning = partitioning
        self.tracksCausality = tracksCausality
        self.startsWithServer = startsWithServer
        self.maxDurationSeconds = maxDurationSeconds
    }

    /// `WITH (MAX_MEMORY = 4096 KB, …)`, every option written out.
    var sql: String {
        var items = ["MAX_MEMORY = \(max(maxMemoryKB, 0)) KB", "EVENT_RETENTION_MODE = \(retention.rawValue)",
                     "MAX_DISPATCH_LATENCY = " + (maxDispatchLatencySeconds.map { "\(max($0, 1)) SECONDS" } ?? "INFINITE"),
                     "MAX_EVENT_SIZE = \(max(maxEventSizeKB, 0)) KB", "MEMORY_PARTITION_MODE = \(partitioning.rawValue)",
                     "TRACK_CAUSALITY = " + (tracksCausality ? "ON" : "OFF"), "STARTUP_STATE = " + (startsWithServer ? "ON" : "OFF")]
        if let maxDurationSeconds { items.append("MAX_DURATION = \(max(maxDurationSeconds, 1)) SECONDS") }
        return "WITH (" + items.joined(separator: ", ") + ")"
    }

    /// The options without the start-up state, which a running session can change.
    var withoutStartup: SQLServerXESessionOptions {
        var copy = self
        copy.startsWithServer = false
        return copy
    }
}

/// An event session as it’s defined: what the session editor edits, and what it writes as CREATE or ALTER EVENT
/// SESSION.
public struct SQLServerXESessionDefinition: Hashable, Sendable {
    /// The session’s name.
    public var name: String
    /// Where it lives.
    public var scope: SQLServerXEScope
    /// The events it collects.
    public var events: [SQLServerXEEventSpec]
    /// Where it keeps them.
    public var targets: [SQLServerXETarget]
    /// Its options.
    public var options: SQLServerXESessionOptions

    public init(name: String, scope: SQLServerXEScope = .server, events: [SQLServerXEEventSpec] = [], targets: [SQLServerXETarget] = [],
                options: SQLServerXESessionOptions = SQLServerXESessionOptions()) {
        self.name = name
        self.scope = scope
        self.events = events
        self.targets = targets
        self.options = options
    }

    /// Why the server wouldn’t take the session, as sentences; empty when it would.
    public func problems(server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Give the session a name.") }
        if events.isEmpty { problems.append("Add at least one event.") }
        let ids = events.map { $0.id.lowercased() }
        if Set(ids).count < ids.count { problems.append("An event can be added once to a session.") }
        let targetNames = targets.map { $0.package + "." + $0.name }
        if Set(targetNames).count < targetNames.count { problems.append("A target can be added once to a session.") }
        for target in targets {
            if case .eventFile(let path, _, _) = target {
                let lower = path.lowercased()
                if server.engineEdition.isCloud, !lower.hasPrefix("https://") {
                    problems.append("In Azure an event file goes to Azure Blob Storage: give its URL (https://…/file.xel).")
                } else if !lower.hasSuffix(".xel") {
                    problems.append("An event file’s name must end in .xel.")
                }
            }
        }
        if server.isAzureSQLDatabase, scope == .server { problems.append("Azure SQL Database has only database-scoped event sessions.") }
        if !server.engineEdition.isCloud, scope == .database { problems.append("SQL Server has only server-scoped event sessions.") }
        if options.maxDurationSeconds != nil, !server.engineEdition.isCloud, server.majorVersion < 17 {
            problems.append("A maximum duration needs SQL Server 2025 or later.")
        }
        return problems + quotedOnlyProblems
    }

    /// What the session holds that SQL Server takes only as quoted text (its filters’ values, its events’ and targets’
    /// settings) but one literal can’t hold, each in a sentence; empty when there’s none.
    public var quotedOnlyProblems: [String] {
        var problems: [String] = []
        for event in events {
            for value in event.predicate?.textValues ?? [] {
                if let problem = TSQLText.quotedOnlyProblem(value, "A value in the filter of the event “\(event.name)”", takes: "the values in an event’s filter") {
                    problems.append(problem)
                }
            }
            for (field, value) in event.fields.sorted(by: { $0.key < $1.key }) {
                if let problem = TSQLText.quotedOnlyProblem(value, "The value of “\(field)” for the event “\(event.name)”", takes: "an event’s settings") {
                    problems.append(problem)
                }
            }
        }
        for target in targets {
            for (field, value) in target.fields.sorted(by: { $0.key < $1.key }) {
                if let problem = TSQLText.quotedOnlyProblem(value, "The value of “\(field)” for the target “\(target.name)”", takes: "a target’s settings") {
                    problems.append(problem)
                }
            }
        }
        return problems
    }
}

// MARK: The event library

/// An event in the library, with its category and channel.
public struct SQLServerXEEventInfo: Hashable, Sendable, Identifiable {
    /// The event’s package.
    public var package: String
    /// The event’s name.
    public var name: String
    /// What it is, as the server describes it.
    public var description: String
    /// Its category ("execution", "errors"…), from its keyword.
    public var category: String?
    /// "Admin", "Operational", "Analytic" or "Debug".
    public var channel: String?

    /// “package.name”.
    public var id: String { package + "." + name }

    public init(package: String, name: String, description: String = "", category: String? = nil, channel: String? = nil) {
        self.package = package
        self.name = name
        self.description = description
        self.category = category
        self.channel = channel
    }
}

/// An action (global field), target, comparator or predicate source in the library.
public struct SQLServerXEObject: Hashable, Sendable, Identifiable {
    /// Its package.
    public var package: String
    /// Its name.
    public var name: String
    /// What it is, as the server describes it.
    public var description: String

    /// “package.name”.
    public var id: String { package + "." + name }

    public init(package: String, name: String, description: String = "") {
        self.package = package
        self.name = name
        self.description = description
    }
}

/// A field of an event or a target’s parameter.
public struct SQLServerXEColumn: Hashable, Sendable, Identifiable {
    /// What the column is.
    public enum Kind: String, Hashable, Sendable {
        /// A field every event carries.
        case data
        /// A field the session may set: an event’s optional field (`collect_batch_text`), a target’s parameter.
        case customizable
    }

    /// The field’s name.
    public var name: String
    /// "uint64", "unicode_string"…
    public var type: String
    /// What the column is.
    public var kind: Kind
    /// Its default, when it has one.
    public var defaultValue: String?
    /// What it is, as the server describes it.
    public var description: String
    /// A target parameter the session must set (event_file’s filename).
    public var isMandatory: Bool

    /// The field’s name.
    public var id: String { name }

    public init(name: String, type: String, kind: Kind, defaultValue: String? = nil, description: String = "", isMandatory: Bool = false) {
        self.name = name
        self.type = type
        self.kind = kind
        self.defaultValue = defaultValue
        self.description = description
        self.isMandatory = isMandatory
    }
}

/// A target in the library with its parameters.
public struct SQLServerXETargetInfo: Hashable, Sendable, Identifiable {
    /// The target’s package.
    public var package: String
    /// The target’s name.
    public var name: String
    /// What it is, as the server describes it.
    public var description: String
    /// Its parameters, as a session sets them.
    public var parameters: [SQLServerXEColumn]

    /// “package.name”.
    public var id: String { package + "." + name }

    public init(package: String, name: String, description: String = "", parameters: [SQLServerXEColumn] = []) {
        self.package = package
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// What the server offers to build event sessions from.
public struct SQLServerXELibrary: Hashable, Sendable {
    /// Every event the server offers.
    public var events: [SQLServerXEEventInfo]
    /// Global fields an event can add.
    public var actions: [SQLServerXEObject]
    /// Targets, with their parameters.
    public var targets: [SQLServerXETargetInfo]
    /// Functions that compare a field with a value in a predicate: `like_i_sql_unicode_string`, `greater_than_uint64`.
    public var comparators: [SQLServerXEObject]
    /// Global fields a predicate can test without collecting them: `sqlserver.is_system`, `sqlserver.database_name`.
    public var predicateSources: [SQLServerXEObject]

    public init(events: [SQLServerXEEventInfo] = [], actions: [SQLServerXEObject] = [], targets: [SQLServerXETargetInfo] = [],
                comparators: [SQLServerXEObject] = [], predicateSources: [SQLServerXEObject] = []) {
        self.events = events
        self.actions = actions
        self.targets = targets
        self.comparators = comparators
        self.predicateSources = predicateSources
    }
}

// MARK: Captured events

/// A value an event carried: a data field or a global field (action), with a map’s text when the value is a number that
/// names something (a wait type, a result).
public struct SQLServerXEValue: Hashable, Sendable {
    /// The field’s name.
    public var name: String
    /// The package of a global field ("sqlserver"); nil for a data field.
    public var package: String?
    /// Its value as the server wrote it.
    public var value: String
    /// A mapped value’s name: "OK" for result 0.
    public var text: String?

    public init(name: String, package: String? = nil, value: String, text: String? = nil) {
        self.name = name
        self.package = package
        self.value = value
        self.text = text
    }

    /// What to show: the map’s name when there is one, else the value.
    public var display: String { text.map { $0.isEmpty ? value : $0 } ?? value }
}

/// An event an event session captured.
public struct SQLServerXEEvent: Hashable, Sendable, Identifiable {
    /// Its identity within a reading: the session’s sequence number when it has one, else where it was read.
    public var id: String
    /// The event’s name.
    public var name: String
    /// The event’s package.
    public var package: String
    /// When it happened (the server records UTC).
    public var timestamp: Date?
    /// Its data fields.
    public var fields: [SQLServerXEValue]
    /// Its global fields.
    public var actions: [SQLServerXEValue]

    public init(id: String, name: String, package: String, timestamp: Date?, fields: [SQLServerXEValue] = [], actions: [SQLServerXEValue] = []) {
        self.id = id
        self.name = name
        self.package = package
        self.timestamp = timestamp
        self.fields = fields
        self.actions = actions
    }

    /// The value shown for a data field or, when there’s none of that name, a global field: "duration", "client_app_name".
    public func value(_ name: String) -> String? {
        (fields.first { $0.name == name } ?? actions.first { $0.name == name })?.display
    }

    /// The session’s sequence number for it (`package0.event_sequence`), which tells events apart across readings.
    public var sequence: Int64? {
        actions.first { $0.name == "event_sequence" }.flatMap { Int64($0.value) }
    }
}

/// A histogram target’s bucket.
public struct SQLServerXEHistogramSlot: Hashable, Sendable {
    /// The value counted.
    public var value: String
    /// How many times it was seen.
    public var count: Int64

    public init(value: String, count: Int64) {
        self.value = value
        self.count = count
    }
}

/// An event counter target’s count for one event.
public struct SQLServerXEEventCount: Hashable, Sendable {
    /// The event’s package.
    public var package: String
    /// The event’s name.
    public var event: String
    /// How many times it fired.
    public var count: Int64

    public init(package: String, event: String, count: Int64) {
        self.package = package
        self.event = event
        self.count = count
    }
}

/// What a target holds, read from its target data.
public enum SQLServerXETargetData: Hashable, Sendable {
    /// Events (a ring buffer, or a pair-matching target’s unmatched ones), with whether the server cut the list
    /// short and how many it dropped.
    case events([SQLServerXEEvent], isTruncated: Bool, dropped: Int)
    case histogram([SQLServerXEHistogramSlot])
    case counts([SQLServerXEEventCount])
    /// An event file target: the file being written and its buffers.
    case file(path: String?, buffersLogged: Int, buffersDropped: Int)
    /// Target data PuggleDB doesn’t read, as the server sent it.
    case raw(String)
}

// MARK: Templates

/// PuggleDB’s own starting points for event sessions.
public enum SQLServerXETemplate: String, Hashable, Sendable, CaseIterable {
    /// Batches and procedure calls as they finish, with who ran them.
    case queryCompletions
    /// Batches and procedure calls that ran longer than a second, kept in files.
    case slowQueries
    /// Errors of severity 11 and above, with the statement that raised them.
    case errors
    /// Deadlock graphs, kept in files.
    case deadlocks
    /// Sessions blocked longer than the server’s `blocked process threshold` (which must be set).
    case blocking
    /// Logins and logouts.
    case logins
    /// Each statement as it finishes, in batches and in procedures.
    case statements
    /// Waits longer than a second, with what was waited on.
    case waits

    /// "Completed queries", "Slow queries"…
    public var title: String {
        switch self {
        case .queryCompletions: "Completed queries"
        case .slowQueries: "Slow queries"
        case .errors: "Errors"
        case .deadlocks: "Deadlocks"
        case .blocking: "Blocked processes"
        case .logins: "Logins and logouts"
        case .statements: "Statements in detail"
        case .waits: "Long waits"
        }
    }

    /// What it collects, in a sentence.
    public var summary: String {
        switch self {
        case .queryCompletions: "Batches and procedure calls as they finish, with the application, login and database, kept in memory."
        case .slowQueries: "Batches and procedure calls that ran longer than a second, kept in files on the server."
        case .errors: "Errors of severity 11 and above, with the statement that raised them, kept in memory."
        case .deadlocks: "Every deadlock’s graph, kept in files on the server."
        case .blocking: "Sessions blocked longer than the server’s “blocked process threshold”, which must be set for any to be reported."
        case .logins: "Logins and logouts, with the application and host, kept in memory."
        case .statements: "Each statement as it finishes, in batches and in procedures, kept in memory. It collects a lot on a busy server."
        case .waits: "Waits that lasted longer than a second, with what was waited on, kept in memory."
        }
    }

    /// The session this template makes, named `name`, in `scope`; `fileFolder` is where file targets go (a folder on
    /// the server, or a blob container’s URL in Azure).
    public func definition(name: String, scope: SQLServerXEScope = .server, fileFolder: String = "") -> SQLServerXESessionDefinition {
        let who = ["sqlserver.client_app_name", "sqlserver.client_hostname", "sqlserver.database_name", "sqlserver.username", "sqlserver.session_id"]
        let notSystem = SQLServerXEPredicate.compare(field: "sqlserver.is_system", .equal, .bool(false))
        let memory = SQLServerXETarget.ringBuffer(maxMemoryKB: 4096, maxEvents: 5000)
        let file: SQLServerXETarget = {
            let fileName = SQLServerServerPath.safeFileName(name) + ".xel"
            let folder = fileFolder.trimmingCharacters(in: .whitespaces)
            let path = folder.isEmpty ? fileName
                : folder.lowercased().hasPrefix("https://") ? (folder.hasSuffix("/") ? folder + fileName : folder + "/" + fileName)
                : SQLServerServerPath.join(folder, fileName, style: SQLServerPathStyle.of(folder) ?? .posix)
            return .eventFile(path: path, maxFileSizeMB: 100, maxRolloverFiles: 5)
        }()
        func session(_ events: [SQLServerXEEventSpec], _ targets: [SQLServerXETarget]) -> SQLServerXESessionDefinition {
            SQLServerXESessionDefinition(name: name, scope: scope, events: events, targets: targets,
                                         options: SQLServerXESessionOptions(maxDispatchLatencySeconds: 5))
        }
        switch self {
        case .queryCompletions:
            return session([SQLServerXEEventSpec(name: "sql_batch_completed", actions: who + ["sqlserver.query_hash", "package0.event_sequence"], predicate: notSystem),
                            SQLServerXEEventSpec(name: "rpc_completed", actions: who + ["sqlserver.query_hash", "package0.event_sequence"], predicate: notSystem)], [memory])
        case .slowQueries:
            let slow = SQLServerXEPredicate.and([.compare(field: "duration", .greater, .number("1000000")), notSystem])
            return session([SQLServerXEEventSpec(name: "sql_batch_completed", actions: who + ["sqlserver.query_hash", "sqlserver.plan_handle"], predicate: slow),
                            SQLServerXEEventSpec(name: "rpc_completed", actions: who + ["sqlserver.query_hash", "sqlserver.plan_handle"], predicate: slow)], [file])
        case .errors:
            return session([SQLServerXEEventSpec(name: "error_reported", actions: who + ["sqlserver.sql_text", "package0.event_sequence"],
                                                 predicate: .compare(field: "severity", .greaterOrEqual, .number("11")))], [memory])
        case .deadlocks:
            return session([SQLServerXEEventSpec(name: "xml_deadlock_report", actions: ["sqlserver.database_name"])], [file])
        case .blocking:
            return session([SQLServerXEEventSpec(name: "blocked_process_report", actions: ["sqlserver.database_name", "package0.event_sequence"])], [memory])
        case .logins:
            return session([SQLServerXEEventSpec(name: "login", actions: who + ["package0.event_sequence"], fields: ["collect_options_text": "1"]),
                            SQLServerXEEventSpec(name: "logout", actions: who + ["package0.event_sequence"])], [memory])
        case .statements:
            return session([SQLServerXEEventSpec(name: "sql_statement_completed", actions: who + ["package0.event_sequence"], predicate: notSystem),
                            SQLServerXEEventSpec(name: "sp_statement_completed", actions: who + ["sqlserver.sql_text", "package0.event_sequence"], predicate: notSystem)],
                           [memory])
        case .waits:
            return session([SQLServerXEEventSpec(package: "sqlos", name: "wait_completed", actions: who + ["sqlserver.sql_text", "package0.event_sequence"],
                                                 predicate: .and([.compare(field: "duration", .greater, .number("1000")), notSystem]))], [memory])
        }
    }
}
