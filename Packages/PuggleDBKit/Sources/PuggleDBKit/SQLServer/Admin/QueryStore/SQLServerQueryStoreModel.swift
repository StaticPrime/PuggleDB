import Foundation

// MARK: Settings

/// Query Store’s settings for a database, as its settings sheet edits them.
public struct SQLServerQueryStoreSettings: Hashable, Sendable {
    /// Whether Query Store collects, keeps what it has without collecting, or is off.
    public enum Mode: String, Hashable, Sendable, CaseIterable {
        case off = "OFF"
        case readOnly = "READ_ONLY"
        case readWrite = "READ_WRITE"
    }

    /// Which queries it captures.
    public enum CaptureMode: String, Hashable, Sendable, CaseIterable {
        case all = "ALL"
        /// Those that ran often enough or cost enough (SQL Server’s choice).
        case auto = "AUTO"
        /// No new queries.
        case none = "NONE"
        /// Those that meet `capturePolicy` (SQL Server 2019 and later).
        case custom = "CUSTOM"
    }

    /// When a custom capture mode captures a query.
    public struct CapturePolicy: Hashable, Sendable {
        /// Executions after which a query is captured.
        public var executionCount: Int
        /// Hours a query is watched for before it’s captured or forgotten: 1 to 168 (seven days).
        public var staleThresholdHours: Int
        /// Compile CPU milliseconds after which a query is captured.
        public var totalCompileCPUms: Int
        /// Execution CPU milliseconds after which a query is captured.
        public var totalExecutionCPUms: Int

        public init(executionCount: Int = 30, staleThresholdHours: Int = 24, totalCompileCPUms: Int = 1000, totalExecutionCPUms: Int = 100) {
            self.executionCount = executionCount
            self.staleThresholdHours = staleThresholdHours
            self.totalCompileCPUms = totalCompileCPUms
            self.totalExecutionCPUms = totalExecutionCPUms
        }
    }

    /// The minutes a statistics interval may last: 1, 5, 10, 15, 30, 60 or 1440.
    public static let intervalLengths = [1, 5, 10, 15, 30, 60, 1440]

    /// Whether it collects, keeps what it has, or is off.
    public var mode: Mode
    /// How often what’s in memory is written to disk.
    public var flushIntervalMinutes: Int
    /// Minutes each statistics interval covers.
    public var intervalLengthMinutes: Int
    /// The most space it may use, in megabytes.
    public var maxSizeMB: Int
    /// The most plans kept for one query.
    public var maxPlansPerQuery: Int
    /// Which queries it captures.
    public var captureMode: CaptureMode
    /// Cleans up the oldest data as it nears its maximum size (SIZE_BASED_CLEANUP_MODE = AUTO).
    public var cleansUpBySize: Bool
    /// Days a query no longer run is kept.
    public var staleQueryThresholdDays: Int
    /// Collects wait statistics per query.
    public var capturesWaitStatistics: Bool
    /// When a custom capture mode captures a query.
    public var capturePolicy: CapturePolicy?

    public init(mode: Mode = .readWrite, flushIntervalMinutes: Int = 15, intervalLengthMinutes: Int = 60, maxSizeMB: Int = 1000, maxPlansPerQuery: Int = 200,
                captureMode: CaptureMode = .auto, cleansUpBySize: Bool = true, staleQueryThresholdDays: Int = 30, capturesWaitStatistics: Bool = true,
                capturePolicy: CapturePolicy? = nil) {
        self.mode = mode
        self.flushIntervalMinutes = flushIntervalMinutes
        self.intervalLengthMinutes = intervalLengthMinutes
        self.maxSizeMB = maxSizeMB
        self.maxPlansPerQuery = maxPlansPerQuery
        self.captureMode = captureMode
        self.cleansUpBySize = cleansUpBySize
        self.staleQueryThresholdDays = staleQueryThresholdDays
        self.capturesWaitStatistics = capturesWaitStatistics
        self.capturePolicy = capturePolicy
    }
}

/// Query Store’s state in a database: its settings, the state it’s really in, and why it went read-only when it did.
public struct SQLServerQueryStoreStatus: Hashable, Sendable {
    /// Its settings.
    public var settings: SQLServerQueryStoreSettings
    /// The mode it’s really in; "ERROR" when it failed.
    public var actualState: String
    /// The server’s `readonly_reason` bits.
    public var readOnlyReason: Int
    /// The space it uses now, in megabytes.
    public var currentSizeMB: Int
    /// The server’s own words on its state, when it adds any.
    public var additionalInfo: String?

    public init(settings: SQLServerQueryStoreSettings, actualState: String, readOnlyReason: Int = 0, currentSizeMB: Int = 0, additionalInfo: String? = nil) {
        self.settings = settings
        self.actualState = actualState
        self.readOnlyReason = readOnlyReason
        self.currentSizeMB = currentSizeMB
        self.additionalInfo = additionalInfo
    }

    /// Whether it collects now.
    public var isCollecting: Bool { actualState == "READ_WRITE" }

    /// Why it’s read-only though asked to collect, in plain words with what to do; empty when it isn’t.
    public var readOnlyReasons: [String] {
        guard settings.mode == .readWrite, actualState != "READ_WRITE" else { return [] }
        let reasons: [(Int, String)] = [
            (1, "The database is read-only."), (2, "The database is in single-user mode."), (4, "The database is in emergency mode."),
            (8, "The database is a secondary replica, where Query Store only reads."),
            (65_536, "Query Store reached its maximum size: raise Max Size, or purge its data."),
            (131_072, "Query Store holds as many different statements as its memory allows: remove queries it doesn’t need, or capture fewer."),
            (262_144, "Too much is waiting in memory to be written: Query Store goes back to collecting once it’s written."),
            (524_288, "The database reached its size limit: make room in it, or raise its limit."),
        ]
        let found = reasons.filter { readOnlyReason & $0.0 != 0 }.map(\.1)
        return found.isEmpty ? ["Query Store isn’t collecting (\(actualState.lowercased().replacingOccurrences(of: "_", with: "-")))."] : found
    }
}

// MARK: Report choices

/// What a Query Store report measures, with its unit as PuggleDB shows it.
public enum SQLServerQueryStoreMetric: String, Hashable, Sendable, CaseIterable {
    case duration
    case cpuTime
    case executionCount
    case logicalReads
    case logicalWrites
    case physicalReads
    /// The memory grant a query used.
    case memory
    case clrTime
    case degreeOfParallelism
    case rowCount
    /// Log space used (SQL Server 2017 and later).
    case logMemory
    /// tempdb space used (SQL Server 2017 and later).
    case tempDBMemory
    /// Time spent waiting (SQL Server 2017 and later).
    case waitTime

    /// "Duration", "CPU Time"…
    public var title: String {
        switch self {
        case .duration: "Duration"
        case .cpuTime: "CPU Time"
        case .executionCount: "Execution Count"
        case .logicalReads: "Logical Reads"
        case .logicalWrites: "Logical Writes"
        case .physicalReads: "Physical Reads"
        case .memory: "Memory Consumption"
        case .clrTime: "CLR Time"
        case .degreeOfParallelism: "DOP"
        case .rowCount: "Row Count"
        case .logMemory: "Log Memory Used"
        case .tempDBMemory: "Temp DB Memory Used"
        case .waitTime: "Wait Time"
        }
    }

    /// "ms", "KB", or empty for counts.
    public var unit: String {
        switch self {
        case .duration, .cpuTime, .clrTime, .waitTime: "ms"
        case .logicalReads, .logicalWrites, .physicalReads, .memory, .logMemory, .tempDBMemory: "KB"
        case .executionCount, .degreeOfParallelism, .rowCount: ""
        }
    }

    /// The runtime statistics columns’ stem (`avg_duration`…); nil for the execution count and wait time.
    var column: String? {
        switch self {
        case .duration: "duration"
        case .cpuTime: "cpu_time"
        case .logicalReads: "logical_io_reads"
        case .logicalWrites: "logical_io_writes"
        case .physicalReads: "physical_io_reads"
        case .memory: "query_max_used_memory"
        case .clrTime: "clr_time"
        case .degreeOfParallelism: "dop"
        case .rowCount: "rowcount"
        case .logMemory: "log_bytes_used"
        case .tempDBMemory: "tempdb_space_used"
        case .executionCount, .waitTime: nil
        }
    }

    /// What a raw value is multiplied by for its unit: microseconds to milliseconds, 8 KB pages to kilobytes, bytes to
    /// kilobytes.
    var scale: Double {
        switch self {
        case .duration, .cpuTime, .clrTime: 0.001
        case .logicalReads, .logicalWrites, .physicalReads, .memory, .tempDBMemory: 8
        case .logMemory: 1.0 / 1024
        case .executionCount, .degreeOfParallelism, .rowCount, .waitTime: 1
        }
    }
}

/// How a metric is summed up over a report’s time range.
public enum SQLServerQueryStoreStatistic: String, Hashable, Sendable, CaseIterable {
    case total
    case average
    case minimum
    case maximum
    case standardDeviation

    /// “Total”, “Avg”, “Min”, “Max” or “Std Dev”.
    public var title: String {
        switch self {
        case .total: "Total"
        case .average: "Avg"
        case .minimum: "Min"
        case .maximum: "Max"
        case .standardDeviation: "Std Dev"
        }
    }
}

/// A report’s time range. Query Store keeps UTC times; the app shows them in the Mac’s time zone.
public enum SQLServerQueryStoreTimeRange: Hashable, Sendable {
    case lastHour
    case lastDay
    case lastWeek
    case lastMonth
    case custom(DateInterval)

    /// The range’s start and end, counted back from `now`.
    public func interval(now: Date = Date()) -> DateInterval {
        switch self {
        case .lastHour: DateInterval(start: now.addingTimeInterval(-3600), end: now)
        case .lastDay: DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        case .lastWeek: DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now)
        case .lastMonth: DateInterval(start: now.addingTimeInterval(-30 * 86_400), end: now)
        case .custom(let interval): interval
        }
    }
}

// MARK: Report rows

/// A query’s numbers for one metric over a time range: the top resource consuming and high variation reports’ rows.
public struct SQLServerQueryStoreQueryStats: Hashable, Sendable, Identifiable {
    /// Query Store’s ID for the query.
    public var queryID: Int64
    /// The procedure, function or trigger it’s in ("dbo.usp_orders"); nil for a query sent on its own.
    public var objectName: String?
    /// The query’s text.
    public var text: String
    /// How many times it ran in the range.
    public var executions: Double
    /// How many plans it had in the range.
    public var planCount: Int
    /// The statistic the report is ordered by, in the metric’s unit.
    public var value: Double
    /// The metric’s total, in its unit.
    public var total: Double
    /// Its average per execution.
    public var average: Double
    /// Its smallest value.
    public var minimum: Double
    /// Its largest value.
    public var maximum: Double
    /// Its pooled standard deviation.
    public var standardDeviation: Double
    /// When it last ran, by the end of its last statistics interval.
    public var lastRun: Date?

    /// The query’s ID.
    public var id: Int64 { queryID }

    public init(queryID: Int64, objectName: String? = nil, text: String, executions: Double = 0, planCount: Int = 1, value: Double = 0, total: Double = 0,
                average: Double = 0, minimum: Double = 0, maximum: Double = 0, standardDeviation: Double = 0, lastRun: Date? = nil) {
        self.queryID = queryID
        self.objectName = objectName
        self.text = text
        self.executions = executions
        self.planCount = planCount
        self.value = value
        self.total = total
        self.average = average
        self.minimum = minimum
        self.maximum = maximum
        self.standardDeviation = standardDeviation
        self.lastRun = lastRun
    }
}

/// A query that got worse: its numbers recently against its history.
public struct SQLServerQueryStoreRegression: Hashable, Sendable, Identifiable {
    /// Query Store’s ID for the query.
    public var queryID: Int64
    /// The procedure, function or trigger it’s in; nil for a query sent on its own.
    public var objectName: String?
    /// The query’s text.
    public var text: String
    /// The statistic recently and over the history, in the metric’s unit.
    public var recentValue: Double
    /// The statistic over the history range, in the metric’s unit.
    public var historyValue: Double
    /// What the regression cost in the recent range: (recent average − history average) × recent executions, in the
    /// metric’s unit; for minimum, maximum and standard deviation, the difference alone.
    public var regression: Double
    /// Executions in the recent range.
    public var recentExecutions: Double
    /// Executions in the history range.
    public var historyExecutions: Double
    /// Plans Query Store keeps for the query.
    public var planCount: Int

    /// The query’s ID.
    public var id: Int64 { queryID }

    public init(queryID: Int64, objectName: String? = nil, text: String, recentValue: Double, historyValue: Double, regression: Double, recentExecutions: Double,
                historyExecutions: Double, planCount: Int) {
        self.queryID = queryID
        self.objectName = objectName
        self.text = text
        self.recentValue = recentValue
        self.historyValue = historyValue
        self.regression = regression
        self.recentExecutions = recentExecutions
        self.historyExecutions = historyExecutions
        self.planCount = planCount
    }
}

/// The database’s totals in one span of time: the overall resource consumption report’s bars.
public struct SQLServerQueryStoreInterval: Hashable, Sendable, Identifiable {
    /// When the span starts.
    public var start: Date
    /// When it ends.
    public var end: Date
    /// Executions in it.
    public var executions: Double
    /// Totals by metric, in each metric’s unit: duration, CPU time, CLR time, reads, writes and rows.
    public var totals: [SQLServerQueryStoreMetric: Double]

    /// When the span starts.
    public var id: Date { start }

    public init(start: Date, end: Date, executions: Double = 0, totals: [SQLServerQueryStoreMetric: Double] = [:]) {
        self.start = start
        self.end = end
        self.executions = executions
        self.totals = totals
    }
}

/// A plan Query Store keeps for a query.
public struct SQLServerQueryStorePlan: Hashable, Sendable, Identifiable {
    /// Query Store’s ID for the plan.
    public var planID: Int64
    /// The query it’s a plan of.
    public var queryID: Int64
    /// The plan is forced.
    public var isForced: Bool
    /// "MANUAL", or "AUTO" when automatic tuning forced it; nil when it isn’t forced.
    public var forcingType: String?
    /// How many times forcing it failed.
    public var forceFailureCount: Int
    /// Why forcing it last failed: "NO_PLAN", "TIME_OUT"…
    public var lastForceFailureReason: String?
    /// A parallel plan.
    public var isParallel: Bool
    /// The compatibility level it was compiled under.
    public var compatibilityLevel: Int?
    /// When it last ran.
    public var lastRun: Date?

    /// The plan’s ID.
    public var id: Int64 { planID }

    public init(planID: Int64, queryID: Int64, isForced: Bool = false, forcingType: String? = nil, forceFailureCount: Int = 0, lastForceFailureReason: String? = nil,
                isParallel: Bool = false, compatibilityLevel: Int? = nil, lastRun: Date? = nil) {
        self.planID = planID
        self.queryID = queryID
        self.isForced = isForced
        self.forcingType = forcingType
        self.forceFailureCount = forceFailureCount
        self.lastForceFailureReason = lastForceFailureReason
        self.isParallel = isParallel
        self.compatibilityLevel = compatibilityLevel
        self.lastRun = lastRun
    }
}

/// A forced plan with its query: the queries with forced plans report’s rows.
public struct SQLServerQueryStoreForcedPlan: Hashable, Sendable, Identifiable {
    /// The plan.
    public var plan: SQLServerQueryStorePlan
    /// Its query’s text.
    public var text: String
    /// The procedure, function or trigger its query is in; nil for a query sent on its own.
    public var objectName: String?

    /// The plan’s ID.
    public var id: Int64 { plan.planID }

    public init(plan: SQLServerQueryStorePlan, text: String, objectName: String? = nil) {
        self.plan = plan
        self.text = text
        self.objectName = objectName
    }
}

/// One plan’s numbers in one statistics interval: a point of a query’s plan summary chart.
public struct SQLServerQueryStorePlanPoint: Hashable, Sendable, Identifiable {
    /// The plan.
    public var planID: Int64
    /// The plan is forced.
    public var isForced: Bool
    /// When the interval starts.
    public var start: Date
    /// When it ends.
    public var end: Date
    /// "Regular", "Aborted" or "Exception".
    public var executionType: String
    /// Executions in the interval.
    public var executions: Double
    /// The metric’s average, minimum, maximum and standard deviation in the interval, in its unit.
    public var average: Double
    /// The metric’s smallest value in the interval.
    public var minimum: Double
    /// Its largest value.
    public var maximum: Double
    /// Its standard deviation.
    public var standardDeviation: Double

    /// The plan, interval and kind of execution.
    public var id: String { "\(planID)@\(start.timeIntervalSince1970)/\(executionType)" }

    public init(planID: Int64, isForced: Bool = false, start: Date, end: Date, executionType: String = "Regular", executions: Double = 0, average: Double = 0,
                minimum: Double = 0, maximum: Double = 0, standardDeviation: Double = 0) {
        self.planID = planID
        self.isForced = isForced
        self.start = start
        self.end = end
        self.executionType = executionType
        self.executions = executions
        self.average = average
        self.minimum = minimum
        self.maximum = maximum
        self.standardDeviation = standardDeviation
    }
}

/// Time spent waiting in one category over a time range: the query wait statistics report’s rows.
public struct SQLServerQueryStoreWaitCategory: Hashable, Sendable, Identifiable {
    /// Query Store’s number for the category.
    public var category: Int
    /// "CPU", "Lock", "Buffer IO"…
    public var name: String
    /// Milliseconds waited in all.
    public var totalMS: Double
    /// Milliseconds per execution of the queries that waited.
    public var averageMS: Double
    /// The longest wait, in milliseconds.
    public var maximumMS: Double

    /// The category’s number.
    public var id: Int { category }

    public init(category: Int, name: String, totalMS: Double, averageMS: Double = 0, maximumMS: Double = 0) {
        self.category = category
        self.name = name
        self.totalMS = totalMS
        self.averageMS = averageMS
        self.maximumMS = maximumMS
    }
}

/// A Query Store hint set on a query (SQL Server 2022 and later, Azure).
public struct SQLServerQueryStoreHint: Hashable, Sendable, Identifiable {
    /// Query Store’s ID for the hint.
    public var id: Int64
    /// The query the hints are set on.
    public var queryID: Int64
    /// "OPTION(RECOMPILE, MAXDOP 1)".
    public var hints: String
    /// How many times applying them failed.
    public var failureCount: Int
    /// Why applying them last failed.
    public var lastFailureReason: String?
    /// "User" or "Automatic tuning"…
    public var source: String?

    public init(id: Int64, queryID: Int64, hints: String, failureCount: Int = 0, lastFailureReason: String? = nil, source: String? = nil) {
        self.id = id
        self.queryID = queryID
        self.hints = hints
        self.failureCount = failureCount
        self.lastFailureReason = lastFailureReason
        self.source = source
    }
}
