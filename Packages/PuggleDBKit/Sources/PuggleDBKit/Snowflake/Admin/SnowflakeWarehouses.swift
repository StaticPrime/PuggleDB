import Foundation

/// A warehouse's size, as SQL writes it (`WAREHOUSE_SIZE = XSMALL`) and SHOW WAREHOUSES lists it ("X-Small").
public enum SnowflakeWarehouseSize: String, CaseIterable, Hashable, Sendable {
    case xSmall = "XSMALL", small = "SMALL", medium = "MEDIUM", large = "LARGE", xLarge = "XLARGE", xxLarge = "XXLARGE", xxxLarge = "XXXLARGE"
    case x4Large = "X4LARGE", x5Large = "X5LARGE", x6Large = "X6LARGE"

    /// As SHOW WAREHOUSES lists it: "X-Small", "2X-Large".
    public var title: String {
        switch self {
        case .xSmall: "X-Small"
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .xLarge: "X-Large"
        case .xxLarge: "2X-Large"
        case .xxxLarge: "3X-Large"
        case .x4Large: "4X-Large"
        case .x5Large: "5X-Large"
        case .x6Large: "6X-Large"
        }
    }

    /// The credits a standard warehouse of this size uses an hour while it runs, for each running cluster (Snowflake's
    /// published rate: X-Small 1, doubling with each size).
    public var standardCreditsPerHour: Int {
        1 << (Self.allCases.firstIndex(of: self) ?? 0)
    }

    /// A size as SHOW WAREHOUSES lists it or SQL writes it: "X-Small", "XSMALL", "X-SMALL", "2X-Large", "XXLARGE", "X2LARGE"…
    public init?(listed text: String) {
        let key = text.uppercased().filter { $0.isLetter || $0.isNumber }
        let aliases: [String: SnowflakeWarehouseSize] = [
            "XSMALL": .xSmall, "SMALL": .small, "MEDIUM": .medium, "LARGE": .large, "XLARGE": .xLarge,
            "XXLARGE": .xxLarge, "X2LARGE": .xxLarge, "2XLARGE": .xxLarge, "XXXLARGE": .xxxLarge, "X3LARGE": .xxxLarge, "3XLARGE": .xxxLarge,
            "X4LARGE": .x4Large, "4XLARGE": .x4Large, "X5LARGE": .x5Large, "5XLARGE": .x5Large, "X6LARGE": .x6Large, "6XLARGE": .x6Large,
        ]
        guard let size = aliases[key] else { return nil }
        self = size
    }
}

/// A warehouse's type.
public enum SnowflakeWarehouseType: String, CaseIterable, Hashable, Sendable {
    case standard = "STANDARD"
    case snowparkOptimized = "SNOWPARK-OPTIMIZED"

    public var title: String {
        switch self {
        case .standard: "Standard"
        case .snowparkOptimized: "Snowpark-optimized"
        }
    }

    /// As SQL writes it: `STANDARD`, `'SNOWPARK-OPTIMIZED'`.
    var sql: String { self == .standard ? rawValue : SnowflakeNames.literal(rawValue) }

    public init?(listed text: String) {
        let key = text.uppercased().replacingOccurrences(of: "_", with: "-").trimmingCharacters(in: .whitespaces)
        guard let type = Self(rawValue: key) else { return nil }
        self = type
    }
}

/// How a multi-cluster warehouse starts and stops its clusters.
public enum SnowflakeWarehouseScalingPolicy: String, CaseIterable, Hashable, Sendable {
    case standard = "STANDARD"
    case economy = "ECONOMY"

    public var title: String { self == .standard ? "Standard" : "Economy" }
}

/// A warehouse as SHOW WAREHOUSES lists it (which needs no warehouse).
public struct SnowflakeWarehouse: Hashable, Sendable, Identifiable {
    /// What it's doing: started (running, using credits), suspended, resizing, or another word Snowflake gave.
    public enum State: Hashable, Sendable {
        case started, suspended, resizing
        case other(String)

        /// A state as SHOW WAREHOUSES words it ("STARTED", "SUSPENDED").
        public init(_ text: String) {
            switch text.uppercased() {
            case "STARTED": self = .started
            case "SUSPENDED": self = .suspended
            case "RESIZING": self = .resizing
            default: self = .other(text)
            }
        }

        /// "Started", "Suspended", "Resizing".
        public var title: String {
            switch self {
            case .started: "Started"
            case .suspended: "Suspended"
            case .resizing: "Resizing"
            case .other(let text): text.isEmpty ? "" : text.prefix(1).uppercased() + text.dropFirst().lowercased()
            }
        }

        /// Running (and so using credits): started or resizing.
        public var isRunning: Bool { self == .started || self == .resizing }
    }

    public var name: String
    public var state: State
    /// The type as listed ("STANDARD", "SNOWPARK-OPTIMIZED").
    public var typeText: String
    /// The size as listed ("X-Small").
    public var sizeText: String
    public var minClusterCount: Int?
    public var maxClusterCount: Int?
    public var startedClusters: Int?
    /// Statements running on it now, and waiting for it.
    public var running: Int
    public var queued: Int
    public var isDefault: Bool
    public var isCurrent: Bool
    /// Seconds without queries before it suspends itself; nil when it never does.
    public var autoSuspendSeconds: Int?
    public var autoResume: Bool
    public var scalingPolicy: String
    /// Nil when it has none (SHOW lists the word `null`).
    public var resourceMonitor: String?
    public var owner: String
    public var comment: String
    public var enableQueryAcceleration: Bool
    public var queryAccelerationMaxScaleFactor: Int?
    /// SHOW's `resource_constraint`, when it has one (a Snowpark-optimized warehouse's memory, a generation).
    public var resourceConstraint: String?
    public var createdOn: String
    public var resumedOn: String

    public var id: String { name }

    public var size: SnowflakeWarehouseSize? { SnowflakeWarehouseSize(listed: sizeText) }
    public var type: SnowflakeWarehouseType? { SnowflakeWarehouseType(listed: typeText) }

    /// Whether it can run more than one cluster.
    public var isMultiCluster: Bool { (maxClusterCount ?? 1) > 1 }

    /// "1–3", or "1" for a single cluster; empty when SHOW didn't say.
    public var clustersText: String {
        guard let min = minClusterCount, let max = maxClusterCount else { return "" }
        return min == max ? String(min) : "\(min)–\(max)"
    }

    /// "10 min", "45 s", "Never".
    public var autoSuspendText: String { SnowflakeWarehouses.durationText(autoSuspendSeconds) }

    public init(name: String, state: State = .suspended, typeText: String = "STANDARD", sizeText: String = "X-Small", minClusterCount: Int? = 1,
                maxClusterCount: Int? = 1, startedClusters: Int? = 0, running: Int = 0, queued: Int = 0, isDefault: Bool = false, isCurrent: Bool = false,
                autoSuspendSeconds: Int? = 600, autoResume: Bool = true, scalingPolicy: String = "STANDARD", resourceMonitor: String? = nil,
                owner: String = "", comment: String = "", enableQueryAcceleration: Bool = false, queryAccelerationMaxScaleFactor: Int? = 8,
                resourceConstraint: String? = nil, createdOn: String = "", resumedOn: String = "") {
        self.name = name
        self.state = state
        self.typeText = typeText
        self.sizeText = sizeText
        self.minClusterCount = minClusterCount
        self.maxClusterCount = maxClusterCount
        self.startedClusters = startedClusters
        self.running = running
        self.queued = queued
        self.isDefault = isDefault
        self.isCurrent = isCurrent
        self.autoSuspendSeconds = autoSuspendSeconds
        self.autoResume = autoResume
        self.scalingPolicy = scalingPolicy
        self.resourceMonitor = resourceMonitor
        self.owner = owner
        self.comment = comment
        self.enableQueryAcceleration = enableQueryAcceleration
        self.queryAccelerationMaxScaleFactor = queryAccelerationMaxScaleFactor
        self.resourceConstraint = resourceConstraint
        self.createdOn = createdOn
        self.resumedOn = resumedOn
    }

    /// A row of SHOW WAREHOUSES.
    init(_ row: SnowflakeShowRow) {
        func number(_ column: String) -> Int? { row.text(column).flatMap { Int($0) ?? Double($0).map { Int($0) } } }
        func word(_ column: String) -> String? {
            guard let text = row.text(column), text.lowercased() != "null" else { return nil }
            return text
        }
        let suspend = number("auto_suspend")
        self.init(name: row.name, state: State(row.text("state") ?? ""), typeText: row.text("type") ?? "STANDARD", sizeText: row.text("size") ?? "",
                  minClusterCount: number("min_cluster_count"), maxClusterCount: number("max_cluster_count"), startedClusters: number("started_clusters"),
                  running: number("running") ?? 0, queued: number("queued") ?? 0, isDefault: row.flag("is_default"), isCurrent: row.flag("is_current"),
                  autoSuspendSeconds: suspend == 0 ? nil : suspend, autoResume: row.flag("auto_resume"), scalingPolicy: word("scaling_policy") ?? "",
                  resourceMonitor: word("resource_monitor"), owner: row.text("owner") ?? "", comment: row["comment"] ?? "",
                  enableQueryAcceleration: row.flag("enable_query_acceleration"), queryAccelerationMaxScaleFactor: number("query_acceleration_max_scale_factor"),
                  resourceConstraint: word("resource_constraint"), createdOn: row.text("created_on") ?? "", resumedOn: row.text("resumed_on") ?? "")
    }
}

/// A warehouse's settings, as New Warehouse… and Change Warehouse… edit them; `SnowflakeWarehouses.create` and `alter`
/// write the SQL.
public struct SnowflakeWarehouseSettings: Hashable, Sendable {
    public var name: String
    public var size: SnowflakeWarehouseSize = .xSmall
    public var type: SnowflakeWarehouseType = .standard
    /// Seconds without queries before it suspends itself; nil for never.
    public var autoSuspendSeconds: Int? = 600
    public var autoResume = true
    /// A new warehouse starts suspended (using no credits until it's used); for New Warehouse… only.
    public var initiallySuspended = true
    public var minClusterCount = 1
    public var maxClusterCount = 1
    public var scalingPolicy: SnowflakeWarehouseScalingPolicy = .standard
    public var enableQueryAcceleration = false
    public var queryAccelerationMaxScaleFactor = 8
    /// The warehouse's own statement timeouts, in seconds; nil to use the account's.
    public var statementTimeoutSeconds: Int?
    public var statementQueuedTimeoutSeconds: Int?
    /// Empty for none.
    public var resourceMonitor = ""
    public var comment = ""

    public init(name: String) {
        self.name = name
    }

    /// The settings a listed warehouse has, with the statement timeouts SHOW PARAMETERS IN WAREHOUSE gave (only those set
    /// on the warehouse itself; the rest are the account's).
    public init(_ warehouse: SnowflakeWarehouse, parameters: [SnowflakeWarehouseParameter] = []) {
        name = warehouse.name
        size = warehouse.size ?? .xSmall
        type = warehouse.type ?? .standard
        autoSuspendSeconds = warehouse.autoSuspendSeconds
        autoResume = warehouse.autoResume
        initiallySuspended = false
        minClusterCount = warehouse.minClusterCount ?? 1
        maxClusterCount = warehouse.maxClusterCount ?? 1
        scalingPolicy = SnowflakeWarehouseScalingPolicy(rawValue: warehouse.scalingPolicy.uppercased()) ?? .standard
        enableQueryAcceleration = warehouse.enableQueryAcceleration
        queryAccelerationMaxScaleFactor = warehouse.queryAccelerationMaxScaleFactor ?? 8
        resourceMonitor = warehouse.resourceMonitor ?? ""
        comment = warehouse.comment
        let own = { (key: String) in parameters.first { $0.key == key && $0.isSetOnWarehouse }.flatMap { Int($0.value) } }
        statementTimeoutSeconds = own(SnowflakeWarehouseParameter.statementTimeout)
        statementQueuedTimeoutSeconds = own(SnowflakeWarehouseParameter.statementQueuedTimeout)
    }
}

/// One of SHOW PARAMETERS IN WAREHOUSE's rows: a parameter, its value, and where it was set.
public struct SnowflakeWarehouseParameter: Hashable, Sendable {
    public static let statementTimeout = "STATEMENT_TIMEOUT_IN_SECONDS"
    public static let statementQueuedTimeout = "STATEMENT_QUEUED_TIMEOUT_IN_SECONDS"

    public var key: String
    public var value: String
    public var defaultValue: String
    /// Where it's set: "WAREHOUSE", "ACCOUNT", or empty for Snowflake's default.
    public var level: String

    public init(key: String, value: String, defaultValue: String = "", level: String = "") {
        self.key = key
        self.value = value
        self.defaultValue = defaultValue
        self.level = level
    }

    public var isSetOnWarehouse: Bool { level.uppercased() == "WAREHOUSE" }
}

/// A change to a warehouse: its statements, and what to know before they run. Changes that start a warehouse or make
/// it use more credits say so in `credits`.
public struct SnowflakeWarehouseChange: Hashable, Sendable {
    public var statements: [String]
    /// What it does to the credits the warehouse uses, in a sentence; nil when it uses none it didn't before.
    public var credits: String?
    /// Other things worth knowing, a sentence each.
    public var notes: [String]

    public init(statements: [String], credits: String? = nil, notes: [String] = []) {
        self.statements = statements
        self.credits = credits
        self.notes = notes
    }
}

/// Snowflake's warehouses: the list (SHOW WAREHOUSES, which needs no warehouse, so it wakes none), and the statements
/// that start, suspend, resize, stop, make, change and drop them, each with what it does to credits.
public enum SnowflakeWarehouses {
    public static let listSQL = "SHOW WAREHOUSES"

    /// The account's warehouses the role can see, in name order.
    public static func list(on session: any RelationalSession) async throws -> [SnowflakeWarehouse] {
        warehouses(from: try await session.query(listSQL, in: ""))
    }

    /// One warehouse, as SHOW WAREHOUSES LIKE lists it; nil when the role can't see it.
    public static func warehouse(named name: String, on session: any RelationalSession) async throws -> SnowflakeWarehouse? {
        warehouses(from: try await session.query(listSQL + " " + SnowflakeShowCommands.like(name), in: "")).first { SnowflakeNames.same($0.name, name) }
    }

    /// SHOW WAREHOUSES's rows, in name order.
    public static func warehouses(from result: RelationalResult) -> [SnowflakeWarehouse] {
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { SnowflakeWarehouse(SnowflakeShowRow(columns: columns, row: $0)) }.filter { !$0.name.isEmpty }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The warehouse's statement timeouts and the rest of its parameters.
    public static func parametersSQL(of name: String) -> String {
        "SHOW PARAMETERS IN WAREHOUSE " + SnowflakeNames.quoted(name)
    }

    public static func parameters(from result: RelationalResult) -> [SnowflakeWarehouseParameter] {
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { row in
            let show = SnowflakeShowRow(columns: columns, row: row)
            return SnowflakeWarehouseParameter(key: (show["key"] ?? "").uppercased(), value: show["value"] ?? "", defaultValue: show["default"] ?? "",
                                               level: show["level"] ?? "")
        }
    }

    public static func parameters(of name: String, on session: any RelationalSession) async throws -> [SnowflakeWarehouseParameter] {
        parameters(from: try await session.query(parametersSQL(of: name), in: ""))
    }

    // MARK: Starting and stopping

    /// RESUME: the warehouse starts, and uses credits until it suspends.
    public static func resume(_ warehouse: SnowflakeWarehouse) -> SnowflakeWarehouseChange {
        let sql = "ALTER WAREHOUSE \(SnowflakeNames.quoted(warehouse.name)) RESUME IF SUSPENDED"
        if warehouse.state.isRunning {
            return SnowflakeWarehouseChange(statements: [sql], notes: ["\(warehouse.name) is running already: RESUME IF SUSPENDED leaves it as it is."])
        }
        var notes = [suspendNote(warehouse.autoSuspendSeconds, name: warehouse.name)]
        if warehouse.isMultiCluster {
            notes.append("It starts \(warehouse.minClusterCount ?? 1) of its clusters at first, and up to \(warehouse.maxClusterCount ?? 1) when queries queue.")
        }
        return SnowflakeWarehouseChange(statements: [sql], credits: "Uses credits: \(warehouse.name) starts, and " + rateText(warehouse) + " while it runs, "
                                            + billingText, notes: notes)
    }

    /// SUSPEND: the warehouse stops once the statements running on it finish.
    public static func suspend(_ warehouse: SnowflakeWarehouse) -> SnowflakeWarehouseChange {
        var notes = ["Statements running on it finish first; it uses no credits once it has stopped."]
        if warehouse.autoResume { notes.append("Auto-resume is on: the next query sent to \(warehouse.name) starts it again.") }
        if warehouse.state == .suspended { notes.insert("\(warehouse.name) is suspended already: Snowflake says so, and nothing changes.", at: 0) }
        return SnowflakeWarehouseChange(statements: ["ALTER WAREHOUSE \(SnowflakeNames.quoted(warehouse.name)) SUSPEND"], notes: notes)
    }

    /// ABORT ALL QUERIES: every statement running or queued on the warehouse stops.
    public static func abortAllQueries(_ warehouse: SnowflakeWarehouse) -> SnowflakeWarehouseChange {
        var notes = ["Each one's session gets an error saying it was stopped."]
        if warehouse.state.isRunning {
            notes.append("\(warehouse.name) keeps running, and using credits, until it suspends: " + suspendText(warehouse.autoSuspendSeconds) + ".")
        }
        let running = warehouse.running + warehouse.queued
        let what = running == 0 ? "Nothing was running or queued on it when the list was read." : busyText(running) + " running or queued on it when the list was read."
        return SnowflakeWarehouseChange(statements: ["ALTER WAREHOUSE \(SnowflakeNames.quoted(warehouse.name)) ABORT ALL QUERIES"], notes: [what] + notes)
    }

    /// The warehouse at another size; with `waitForCompletion`, the statement ends once the new size is ready.
    public static func resize(_ warehouse: SnowflakeWarehouse, to size: SnowflakeWarehouseSize, waitForCompletion: Bool = false) -> SnowflakeWarehouseChange {
        var sql = "ALTER WAREHOUSE \(SnowflakeNames.quoted(warehouse.name)) SET WAREHOUSE_SIZE = \(size.rawValue)"
        if waitForCompletion, warehouse.state.isRunning { sql += " WAIT_FOR_COMPLETION = TRUE" }
        let from = warehouse.size
        var notes: [String] = []
        var credits: String?
        if warehouse.state.isRunning {
            notes.append("Statements running now finish at the old size; queued and new ones run at the new size.")
            if let from, size.standardCreditsPerHour > from.standardCreditsPerHour {
                credits = "Uses more credits: from now on \(warehouse.name) " + rateText(size: size, type: warehouse.type, constraint: warehouse.resourceConstraint)
                    + " while it runs, rather than at \(from.title)'s."
            }
        } else {
            notes.append("\(warehouse.name) stays suspended: at its new size it uses credits only once it runs, and then "
                + rateText(size: size, type: warehouse.type, constraint: warehouse.resourceConstraint) + ".")
        }
        if warehouse.isMultiCluster { notes.append("The size is each cluster's: each one that runs uses the size's credits.") }
        return SnowflakeWarehouseChange(statements: [sql], credits: credits, notes: notes)
    }

    // MARK: Making, changing and dropping

    /// CREATE WAREHOUSE with every setting written out.
    public static func create(_ settings: SnowflakeWarehouseSettings) -> SnowflakeWarehouseChange {
        var lines = ["CREATE WAREHOUSE \(SnowflakeNames.quoted(settings.name.trimmingCharacters(in: .whitespaces)))",
                     "  WAREHOUSE_TYPE = \(settings.type.sql)", "  WAREHOUSE_SIZE = \(settings.size.rawValue)",
                     "  AUTO_SUSPEND = \(settings.autoSuspendSeconds.map(String.init) ?? "NULL")", "  AUTO_RESUME = \(bool(settings.autoResume))",
                     "  INITIALLY_SUSPENDED = \(bool(settings.initiallySuspended))"]
        if settings.minClusterCount != 1 || settings.maxClusterCount != 1 {
            lines += ["  MIN_CLUSTER_COUNT = \(settings.minClusterCount)", "  MAX_CLUSTER_COUNT = \(settings.maxClusterCount)",
                      "  SCALING_POLICY = \(settings.scalingPolicy.rawValue)"]
        }
        if settings.enableQueryAcceleration {
            lines += ["  ENABLE_QUERY_ACCELERATION = TRUE", "  QUERY_ACCELERATION_MAX_SCALE_FACTOR = \(settings.queryAccelerationMaxScaleFactor)"]
        }
        let monitor = settings.resourceMonitor.trimmingCharacters(in: .whitespaces)
        if !monitor.isEmpty { lines.append("  RESOURCE_MONITOR = \(SnowflakeNames.quoted(monitor))") }
        if let seconds = settings.statementTimeoutSeconds { lines.append("  \(SnowflakeWarehouseParameter.statementTimeout) = \(seconds)") }
        if let seconds = settings.statementQueuedTimeoutSeconds { lines.append("  \(SnowflakeWarehouseParameter.statementQueuedTimeout) = \(seconds)") }
        if !settings.comment.isEmpty { lines.append("  COMMENT = \(SnowflakeNames.literal(settings.comment))") }
        let name = settings.name.trimmingCharacters(in: .whitespaces)
        var notes = [suspendNote(settings.autoSuspendSeconds, name: name)]
        notes += featureNotes(settings)
        let credits = settings.initiallySuspended
            ? nil
            : "Uses credits: \(name) starts as soon as it's made, and " + rateText(size: settings.size, type: settings.type, constraint: nil) + " while it runs, "
                + billingText
        if settings.initiallySuspended {
            notes.insert("It's made suspended: it uses no credits until a query starts it" + (settings.autoResume ? " (auto-resume)" : "") + " or it's resumed.",
                         at: 0)
        }
        notes += creditFeatureNotes(settings, before: nil)
        return SnowflakeWarehouseChange(statements: [lines.joined(separator: "\n")], credits: credits, notes: notes)
    }

    /// What changes between two settings of one warehouse: SET for what's given, UNSET for what's taken away (the
    /// account's timeouts, no resource monitor, no comment), and RENAME TO last. No statements when nothing changed.
    public static func alter(_ old: SnowflakeWarehouseSettings, to new: SnowflakeWarehouseSettings, state: SnowflakeWarehouse.State = .suspended)
        -> SnowflakeWarehouseChange {
        let name = SnowflakeNames.quoted(old.name)
        var set: [String] = []
        var unset: [String] = []
        if new.type != old.type { set.append("WAREHOUSE_TYPE = \(new.type.sql)") }
        if new.size != old.size { set.append("WAREHOUSE_SIZE = \(new.size.rawValue)") }
        if new.autoSuspendSeconds != old.autoSuspendSeconds { set.append("AUTO_SUSPEND = \(new.autoSuspendSeconds.map(String.init) ?? "NULL")") }
        if new.autoResume != old.autoResume { set.append("AUTO_RESUME = \(bool(new.autoResume))") }
        if new.minClusterCount != old.minClusterCount { set.append("MIN_CLUSTER_COUNT = \(new.minClusterCount)") }
        if new.maxClusterCount != old.maxClusterCount { set.append("MAX_CLUSTER_COUNT = \(new.maxClusterCount)") }
        if new.scalingPolicy != old.scalingPolicy { set.append("SCALING_POLICY = \(new.scalingPolicy.rawValue)") }
        if new.enableQueryAcceleration != old.enableQueryAcceleration { set.append("ENABLE_QUERY_ACCELERATION = \(bool(new.enableQueryAcceleration))") }
        if new.queryAccelerationMaxScaleFactor != old.queryAccelerationMaxScaleFactor {
            set.append("QUERY_ACCELERATION_MAX_SCALE_FACTOR = \(new.queryAccelerationMaxScaleFactor)")
        }
        for (key, before, after) in [(SnowflakeWarehouseParameter.statementTimeout, old.statementTimeoutSeconds, new.statementTimeoutSeconds),
                                     (SnowflakeWarehouseParameter.statementQueuedTimeout, old.statementQueuedTimeoutSeconds, new.statementQueuedTimeoutSeconds)]
            where before != after {
            if let after { set.append("\(key) = \(after)") } else { unset.append(key) }
        }
        let monitor = new.resourceMonitor.trimmingCharacters(in: .whitespaces)
        if monitor != old.resourceMonitor.trimmingCharacters(in: .whitespaces) {
            if monitor.isEmpty { unset.append("RESOURCE_MONITOR") } else { set.append("RESOURCE_MONITOR = \(SnowflakeNames.quoted(monitor))") }
        }
        if new.comment != old.comment {
            if new.comment.isEmpty { unset.append("COMMENT") } else { set.append("COMMENT = " + SnowflakeNames.literal(new.comment)) }
        }
        var statements: [String] = []
        if !set.isEmpty { statements.append("ALTER WAREHOUSE \(name) SET " + set.joined(separator: "\n  ")) }
        if !unset.isEmpty { statements.append("ALTER WAREHOUSE \(name) UNSET " + unset.joined(separator: ", ")) }
        let newName = new.name.trimmingCharacters(in: .whitespaces)
        if !newName.isEmpty, !SnowflakeNames.same(newName, old.name) {
            statements.append("ALTER WAREHOUSE \(name) RENAME TO \(SnowflakeNames.quoted(newName))")
        }
        var notes: [String] = []
        if new.type != old.type { notes.append("Snowflake changes a warehouse's type only while it's suspended: suspend it first.") }
        if new.autoSuspendSeconds != old.autoSuspendSeconds { notes.append(suspendNote(new.autoSuspendSeconds, name: newName.isEmpty ? old.name : newName)) }
        if new.autoResume != old.autoResume {
            notes.append(new.autoResume ? "Auto-resume on: a query sent to it while it's suspended starts it, and its credits."
                : "Auto-resume off: a query sent to it while it's suspended fails until someone resumes it.")
        }
        if new.resourceMonitor != old.resourceMonitor { notes.append("Only ACCOUNTADMIN can give a warehouse a resource monitor or take it away.") }
        if !SnowflakeNames.same(newName, old.name), !newName.isEmpty {
            notes.append("Sessions and connections that use it by its old name must be changed.")
        }
        notes += featureNotes(new, before: old)
        notes += creditFeatureNotes(new, before: old)
        var credits: String?
        if new.size != old.size, new.size.standardCreditsPerHour > old.size.standardCreditsPerHour {
            credits = state.isRunning
                ? "Uses more credits: from now on it " + rateText(size: new.size, type: new.type, constraint: nil) + " while it runs."
                : "Uses more credits once it runs: it " + rateText(size: new.size, type: new.type, constraint: nil) + " then."
        }
        return SnowflakeWarehouseChange(statements: statements, credits: credits, notes: notes)
    }

    /// DROP WAREHOUSE.
    public static func drop(_ warehouse: SnowflakeWarehouse) -> SnowflakeWarehouseChange {
        var notes = ["Snowflake can't bring a dropped warehouse back (UNDROP doesn't take warehouses): it would have to be made again."]
        if warehouse.running + warehouse.queued > 0 {
            notes.append(busyText(warehouse.running + warehouse.queued) + " running or queued on it when the list was read.")
        }
        if warehouse.isCurrent || warehouse.isDefault { notes.append("Sessions that use it need another warehouse for their queries.") }
        return SnowflakeWarehouseChange(statements: ["DROP WAREHOUSE \(SnowflakeNames.quoted(warehouse.name))"], notes: notes)
    }

    /// Why settings can't be written yet, in a sentence; nil when they can.
    public static func problem(with settings: SnowflakeWarehouseSettings) -> String? {
        let name = settings.name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Type a name for the warehouse." }
        if name.count > 255 { return "Names are at most 255 characters long." }
        if settings.minClusterCount < 1 { return "A warehouse runs at least one cluster." }
        if settings.maxClusterCount < settings.minClusterCount { return "The most clusters can't be fewer than the fewest." }
        if let seconds = settings.autoSuspendSeconds, seconds < 0 { return "Auto-suspend takes a number of seconds, or never." }
        if !(0...100).contains(settings.queryAccelerationMaxScaleFactor) { return "Query acceleration's scale factor is from 0 to 100." }
        if (settings.statementTimeoutSeconds ?? 0) < 0 || (settings.statementQueuedTimeoutSeconds ?? 0) < 0 { return "Timeouts are seconds: 0 or more." }
        return nil
    }

    // MARK: Words

    /// "10 min", "1 h 30 min", "2 h", "45 s", "Never" (nil or 0 seconds).
    public static func durationText(_ seconds: Int?) -> String {
        guard let seconds, seconds > 0 else { return "Never" }
        if seconds < 60 || seconds % 60 != 0 { return "\(seconds.formatted()) s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) min" }
        if minutes % 60 == 0 { return "\((minutes / 60).formatted()) h" }
        return "\((minutes / 60).formatted()) h \(minutes % 60) min"
    }

    /// "uses 2 credits an hour (Small)" for a standard warehouse; Snowpark-optimized and second-generation warehouses use
    /// more, so their rate is named rather than counted.
    static func rateText(size: SnowflakeWarehouseSize, type: SnowflakeWarehouseType?, constraint: String?) -> String {
        let credits = size.standardCreditsPerHour
        let rate = "\(credits.formatted()) credit\(credits == 1 ? "" : "s") an hour"
        if type == .snowparkOptimized {
            return "uses credits at a Snowpark-optimized \(size.title) warehouse's rate, more than a standard one's \(rate)"
        }
        if let constraint, constraint.uppercased().contains("GEN_2") {
            return "uses credits at a second-generation \(size.title) warehouse's rate, more than a first-generation one's \(rate)"
        }
        return "uses \(rate) (\(size.title))"
    }

    static func rateText(_ warehouse: SnowflakeWarehouse) -> String {
        guard let size = warehouse.size else { return "uses credits" }
        return rateText(size: size, type: warehouse.type, constraint: warehouse.resourceConstraint) + (warehouse.isMultiCluster ? " for each running cluster" : "")
    }

    static let billingText = "billed by the second, with a minute at least each time it starts."

    static func suspendText(_ seconds: Int?) -> String {
        guard let seconds, seconds > 0 else { return "it never suspends itself" }
        return "it suspends itself after \(durationText(seconds)) without queries"
    }

    static func suspendNote(_ seconds: Int?, name: String) -> String {
        guard let seconds, seconds > 0 else { return "Auto-suspend is off: \(name) runs, and uses credits, until someone suspends it." }
        return "Auto-suspend: \(name) suspends itself after \(durationText(seconds)) without queries."
    }

    /// What Enterprise Edition features the settings use.
    static func featureNotes(_ settings: SnowflakeWarehouseSettings, before: SnowflakeWarehouseSettings? = nil) -> [String] {
        let clustersChanged = before.map { $0.maxClusterCount != settings.maxClusterCount || $0.minClusterCount != settings.minClusterCount } ?? true
        let accelerationChanged = before.map { $0.enableQueryAcceleration != settings.enableQueryAcceleration } ?? true
        var features: [String] = []
        if settings.maxClusterCount > 1, clustersChanged { features.append("multi-cluster warehouses") }
        if settings.enableQueryAcceleration, accelerationChanged { features.append("query acceleration") }
        guard !features.isEmpty else { return [] }
        return ["Snowflake offers " + features.joined(separator: " and ") + " on Enterprise Edition and above."]
    }

    /// What the settings' clusters and query acceleration do to credits.
    static func creditFeatureNotes(_ settings: SnowflakeWarehouseSettings, before: SnowflakeWarehouseSettings?) -> [String] {
        var notes: [String] = []
        if settings.maxClusterCount > 1, before.map({ $0.maxClusterCount < settings.maxClusterCount }) ?? true {
            notes.append("Up to \(settings.maxClusterCount) clusters can run at once, each using the size's credits: up to \(settings.maxClusterCount) times as many.")
        }
        if settings.minClusterCount > 1, before.map({ $0.minClusterCount < settings.minClusterCount }) ?? true {
            notes.append("While it runs, at least \(settings.minClusterCount) clusters run, each using the size's credits.")
        }
        if settings.enableQueryAcceleration, before.map({ !$0.enableQueryAcceleration || $0.queryAccelerationMaxScaleFactor < settings.queryAccelerationMaxScaleFactor }) ?? true {
            let factor = settings.queryAccelerationMaxScaleFactor
            notes.append("Query acceleration uses credits of its own when it speeds up a query" + (factor > 0 ? ", up to \(factor) times the warehouse's rate." : "."))
        }
        if let before, let old = before.autoSuspendSeconds, let new = settings.autoSuspendSeconds, new > old {
            notes.append("A longer auto-suspend keeps it running, and using credits, longer after its last query.")
        }
        return notes
    }

    static func bool(_ value: Bool) -> String { value ? "TRUE" : "FALSE" }

    static func count(_ number: Int, _ noun: String) -> String {
        number == 1 ? "1 \(noun)" : "\(number.formatted()) \(noun)s"
    }

    /// "1 statement was", "5 statements were".
    static func busyText(_ number: Int) -> String {
        number == 1 ? "1 statement was" : count(number, "statement") + " were"
    }
}
