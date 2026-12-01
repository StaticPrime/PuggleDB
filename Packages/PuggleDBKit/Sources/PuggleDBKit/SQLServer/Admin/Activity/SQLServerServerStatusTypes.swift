import Foundation

// MARK: Overview

/// One reading of the server’s counters, for Server Status’s charts: two readings make the rates
/// (`SQLServerServerStatus.rates(from:to:)`). On Azure SQL Database the counters are the database’s own, and the
/// processor share comes from `resourceStatistics` instead.
public struct SQLServerActivitySample: Hashable, Sendable {
    /// The server’s clock (UTC) when it was read.
    public var time: Date
    /// The server’s millisecond tick count (`ms_ticks`), which only goes forward; nil on Azure SQL Database.
    public var ticks: Int64?
    /// Processors SQL Server can use; nil on Azure SQL Database.
    public var processorCount: Int?
    /// Milliseconds of processor time SQL Server’s threads have used since it started, kernel and user, on every
    /// processor; nil on Azure SQL Database.
    public var processorMilliseconds: Int64?
    /// Tasks waiting for a processor, I/O, memory or a lock now. Idle background waits and waits a session asked for
    /// (WAITFOR) aren’t counted.
    public var waitingTasks: Int
    /// Bytes read and written since start, on every database file (the database’s own files on Azure SQL Database).
    public var ioBytes: Int64
    /// The same bytes by database ID, on SQL Server and Managed Instance; empty on Azure SQL Database. A database
    /// dropped, detached or taken offline takes its bytes out of `ioBytes`, so rates compare databases by these.
    public var ioBytesByDatabase: [Int: Int64]
    /// The server’s batch count since start (the `Batch Requests/sec` counter, which counts up).
    public var batchRequests: Int64?
    /// User sessions connected now, and those running a request.
    public var userSessions: Int
    public var activeRequests: Int
    /// When SQL Server started; a different start between two readings means it restarted.
    public var serverStart: Date?

    public init(time: Date, ticks: Int64? = nil, processorCount: Int? = nil, processorMilliseconds: Int64? = nil, waitingTasks: Int = 0, ioBytes: Int64 = 0,
                ioBytesByDatabase: [Int: Int64] = [:], batchRequests: Int64? = nil, userSessions: Int = 0, activeRequests: Int = 0, serverStart: Date? = nil) {
        self.time = time
        self.ticks = ticks
        self.processorCount = processorCount
        self.processorMilliseconds = processorMilliseconds
        self.waitingTasks = waitingTasks
        self.ioBytes = ioBytes
        self.ioBytesByDatabase = ioBytesByDatabase
        self.batchRequests = batchRequests
        self.userSessions = userSessions
        self.activeRequests = activeRequests
        self.serverStart = serverStart
    }
}

/// What happened between two readings, per second: Server Status’s four charts.
public struct SQLServerActivityRates: Hashable, Sendable {
    /// The share of the processors SQL Server used, 0–100; nil on Azure SQL Database.
    public var processorTime: Double?
    /// Tasks waiting at the later reading (a point value, not a rate).
    public var waitingTasks: Int
    /// Megabytes read and written per second, on every database file.
    public var databaseIO: Double
    /// Batches the server received per second; nil when the counter can’t be read.
    public var batchRequests: Double?
    /// Seconds between the readings.
    public var interval: TimeInterval

    public init(processorTime: Double? = nil, waitingTasks: Int = 0, databaseIO: Double = 0, batchRequests: Double? = nil, interval: TimeInterval = 0) {
        self.processorTime = processorTime
        self.waitingTasks = waitingTasks
        self.databaseIO = databaseIO
        self.batchRequests = batchRequests
        self.interval = interval
    }
}

/// Azure SQL Database’s use of its limits over 15 seconds (`sys.dm_db_resource_stats`, which keeps about an hour):
/// each value a share of the database’s limit, 0–100.
public struct SQLServerResourceStatistic: Hashable, Sendable, Identifiable {
    /// When the 15 seconds ended.
    public var end: Date
    public var cpuPercent: Double
    public var dataIOPercent: Double
    public var logWritePercent: Double
    public var memoryPercent: Double
    /// In-memory OLTP storage; nil when the database has none.
    public var inMemoryStoragePercent: Double?
    public var workersPercent: Double
    public var sessionsPercent: Double
    /// The processor share of the whole SQL instance that hosts the database, other databases included.
    public var instanceCPUPercent: Double?
    public var instanceMemoryPercent: Double?
    /// The database’s limits: DTUs for the DTU tiers, vCores for the vCore tiers.
    public var dtuLimit: Int?
    public var cpuLimit: Double?

    public var id: Date { end }

    public init(end: Date, cpuPercent: Double = 0, dataIOPercent: Double = 0, logWritePercent: Double = 0, memoryPercent: Double = 0,
                inMemoryStoragePercent: Double? = nil, workersPercent: Double = 0, sessionsPercent: Double = 0, instanceCPUPercent: Double? = nil,
                instanceMemoryPercent: Double? = nil, dtuLimit: Int? = nil, cpuLimit: Double? = nil) {
        self.end = end
        self.cpuPercent = cpuPercent
        self.dataIOPercent = dataIOPercent
        self.logWritePercent = logWritePercent
        self.memoryPercent = memoryPercent
        self.inMemoryStoragePercent = inMemoryStoragePercent
        self.workersPercent = workersPercent
        self.sessionsPercent = sessionsPercent
        self.instanceCPUPercent = instanceCPUPercent
        self.instanceMemoryPercent = instanceMemoryPercent
        self.dtuLimit = dtuLimit
        self.cpuLimit = cpuLimit
    }
}

// MARK: Processes

/// A session on the server, with what it’s running and what it waits for: one row of Server Status’s Processes list.
/// Its identity (`id`) is its session ID together with when it signed in, so a row stays the same row across refreshes
/// and a new session that reuses an ID is a new row.
public struct SQLServerProcess: Hashable, Sendable, Identifiable {
    /// Why a session is shown as blocked by something that isn’t a session (SQL Server’s negative blocker IDs).
    public enum SpecialBlocker: Int, Hashable, Sendable, Codable {
        /// An orphaned distributed transaction holds the resource (-2).
        case orphanedDistributedTransaction = -2
        /// A transaction that recovery deferred holds it (-3).
        case deferredRecoveryTransaction = -3
        /// A latch’s owner couldn’t be told (-4).
        case unknownLatchOwner = -4
        /// The latch’s owner couldn’t be told because it moved (-5).
        case latchOwnerMoved = -5

        /// The sentence a Processes list shows for it.
        public var displayName: String {
            switch self {
            case .orphanedDistributedTransaction: "An orphaned distributed transaction"
            case .deferredRecoveryTransaction: "A deferred recovery transaction"
            case .unknownLatchOwner: "A latch whose owner isn’t known"
            case .latchOwnerMoved: "A latch whose owner moved"
            }
        }
    }

    public var sessionID: Int
    /// When the session signed in, as the server wrote it (ISO 8601 text, UTC), which makes `id` exact.
    public var loginTimeText: String
    public var loginTime: Date?
    /// A person’s or an application’s session, rather than one of SQL Server’s own.
    public var isUserProcess: Bool
    public var login: String
    /// The database the session (or its request) works in.
    public var database: String?
    /// The request’s task state: “RUNNING”, “RUNNABLE”, “SUSPENDED”…; nil without a request.
    public var taskState: String?
    /// What the request runs: “SELECT”, “BACKUP DATABASE”, “AWAITING COMMAND”…
    public var command: String?
    public var application: String
    public var hostName: String?
    /// The client’s network address; nil for a local connection or one SQL Server made itself.
    public var clientAddress: String?
    /// How long it has waited, in milliseconds; 0 when it isn’t waiting.
    public var waitTimeMilliseconds: Int64
    public var waitType: String?
    /// What it waits for: “KEY: 5:72057594043039744 (8194443284a0)”.
    public var waitResource: String?
    /// The session it waits on; nil when it isn’t blocked (a parallel query waiting on itself isn’t blocked).
    public var blockedBy: Int?
    /// What it waits on when that isn’t a session.
    public var specialBlocker: SpecialBlocker?
    /// It blocks others and isn’t blocked itself: the head of a blocking chain. Sleeping sessions with an open
    /// transaction can be heads too, though they run nothing.
    public var isHeadBlocker: Bool
    /// Sessions waiting on it, directly or further down its chain.
    public var blockedSessionCount: Int
    /// Memory the session uses, in KB.
    public var memoryKB: Int64
    /// Its Resource Governor workload group; nil on Azure SQL Database.
    public var workloadGroup: String?
    /// “running”, “sleeping”, “dormant” or “preconnect”.
    public var status: String
    /// Transactions it holds open; a sleeping session with one can block others.
    public var openTransactionCount: Int
    /// How far a BACKUP, RESTORE, DBCC or rollback has got, 0–100.
    public var percentComplete: Double?
    /// Processor milliseconds, physical reads, writes and logical reads: the request’s while one runs, else the
    /// session’s totals.
    public var cpuMilliseconds: Int64
    public var reads: Int64
    public var writes: Int64
    public var logicalReads: Int64
    public var requestStart: Date?
    public var lastRequestStart: Date?
    public var lastRequestEnd: Date?
    /// The session reading the list, PuggleDB’s own, which can’t be stopped from here.
    public var isOwnSession: Bool

    /// The session ID and its sign-in time: a stable identity across refreshes.
    public var id: String { "\(sessionID)@\(loginTimeText)" }

    /// Whether it waits on another session or on something SQL Server can’t name.
    public var isBlocked: Bool { blockedBy != nil || specialBlocker != nil }

    public init(sessionID: Int, loginTimeText: String = "", loginTime: Date? = nil, isUserProcess: Bool = true, login: String = "", database: String? = nil,
                taskState: String? = nil, command: String? = nil, application: String = "", hostName: String? = nil, clientAddress: String? = nil,
                waitTimeMilliseconds: Int64 = 0, waitType: String? = nil, waitResource: String? = nil, blockedBy: Int? = nil,
                specialBlocker: SpecialBlocker? = nil, isHeadBlocker: Bool = false, blockedSessionCount: Int = 0, memoryKB: Int64 = 0,
                workloadGroup: String? = nil, status: String = "sleeping", openTransactionCount: Int = 0, percentComplete: Double? = nil,
                cpuMilliseconds: Int64 = 0, reads: Int64 = 0, writes: Int64 = 0, logicalReads: Int64 = 0, requestStart: Date? = nil,
                lastRequestStart: Date? = nil, lastRequestEnd: Date? = nil, isOwnSession: Bool = false) {
        self.sessionID = sessionID
        self.loginTimeText = loginTimeText
        self.loginTime = loginTime
        self.isUserProcess = isUserProcess
        self.login = login
        self.database = database
        self.taskState = taskState
        self.command = command
        self.application = application
        self.hostName = hostName
        self.clientAddress = clientAddress
        self.waitTimeMilliseconds = waitTimeMilliseconds
        self.waitType = waitType
        self.waitResource = waitResource
        self.blockedBy = blockedBy
        self.specialBlocker = specialBlocker
        self.isHeadBlocker = isHeadBlocker
        self.blockedSessionCount = blockedSessionCount
        self.memoryKB = memoryKB
        self.workloadGroup = workloadGroup
        self.status = status
        self.openTransactionCount = openTransactionCount
        self.percentComplete = percentComplete
        self.cpuMilliseconds = cpuMilliseconds
        self.reads = reads
        self.writes = writes
        self.logicalReads = logicalReads
        self.requestStart = requestStart
        self.lastRequestStart = lastRequestStart
        self.lastRequestEnd = lastRequestEnd
        self.isOwnSession = isOwnSession
    }
}

/// A blocking chain: a session that blocks others, with the sessions waiting on it, each with those waiting on them.
public struct SQLServerBlockingChain: Hashable, Sendable, Identifiable {
    public var process: SQLServerProcess
    /// The sessions waiting on `process` directly, each with its own waiters, the longest-waiting first.
    public var waiters: [SQLServerBlockingChain]

    public var id: String { process.id }

    public init(process: SQLServerProcess, waiters: [SQLServerBlockingChain] = []) {
        self.process = process
        self.waiters = waiters
    }

    /// Every session below `process`, at any depth.
    public var blockedCount: Int {
        waiters.reduce(0) { $0 + 1 + $1.blockedCount }
    }

    /// The longest wait anywhere below `process`, in milliseconds.
    public var longestWaitMilliseconds: Int64 {
        waiters.reduce(0) { max($0, $1.process.waitTimeMilliseconds, $1.longestWaitMilliseconds) }
    }
}

/// What a session last sent and what it runs now: Server Status’s process details.
public struct SQLServerProcessDetails: Hashable, Sendable {
    public var sessionID: Int
    /// The last batch the client sent (`sys.dm_exec_input_buffer`), or the procedure it called; nil when the server
    /// doesn’t show it.
    public var lastBatch: String?
    /// “Language Event” for a batch, “RPC Event” for a procedure call, “No Event”.
    public var lastBatchKind: String?
    /// The statement the request runs now, and the whole batch or module it’s in; nil without a request.
    public var runningStatement: String?
    public var runningBatch: String?
    /// The procedure, function or trigger the statement is in: “shop.dbo.usp_orders”.
    public var runningObject: String?
    /// The locks the session holds or waits for.
    public var locks: [SQLServerLock]

    public init(sessionID: Int, lastBatch: String? = nil, lastBatchKind: String? = nil, runningStatement: String? = nil, runningBatch: String? = nil,
                runningObject: String? = nil, locks: [SQLServerLock] = []) {
        self.sessionID = sessionID
        self.lastBatch = lastBatch
        self.lastBatchKind = lastBatchKind
        self.runningStatement = runningStatement
        self.runningBatch = runningBatch
        self.runningObject = runningObject
        self.locks = locks
    }
}

// MARK: Waits

/// One wait type’s totals since start, from `sys.dm_os_wait_stats` (`sys.dm_db_wait_stats` on Azure SQL Database).
public struct SQLServerWaitCounter: Hashable, Sendable {
    public var waitingTasks: Int64
    /// Milliseconds spent in finished waits, signal waits included.
    public var waitTimeMilliseconds: Int64
    /// The part spent waiting for a processor after the resource came free.
    public var signalWaitMilliseconds: Int64

    public init(waitingTasks: Int64 = 0, waitTimeMilliseconds: Int64 = 0, signalWaitMilliseconds: Int64 = 0) {
        self.waitingTasks = waitingTasks
        self.waitTimeMilliseconds = waitTimeMilliseconds
        self.signalWaitMilliseconds = signalWaitMilliseconds
    }
}

/// A wait type’s waits still going on: how many tasks wait and for how long so far.
public struct SQLServerCurrentWaits: Hashable, Sendable {
    public var tasks: Int
    public var waitMilliseconds: Int64

    public init(tasks: Int = 0, waitMilliseconds: Int64 = 0) {
        self.tasks = tasks
        self.waitMilliseconds = waitMilliseconds
    }
}

/// One reading of the server’s waits: finished waits by type, and the waits going on now, which the finished totals
/// don’t have until they end.
public struct SQLServerWaitSample: Hashable, Sendable {
    public var time: Date
    /// The server’s millisecond ticks; nil on Azure SQL Database.
    public var ticks: Int64?
    /// Finished waits by wait type.
    public var finished: [String: SQLServerWaitCounter]
    /// Waits going on, by wait type.
    public var current: [String: SQLServerCurrentWaits]

    public init(time: Date, ticks: Int64? = nil, finished: [String: SQLServerWaitCounter] = [:], current: [String: SQLServerCurrentWaits] = [:]) {
        self.time = time
        self.ticks = ticks
        self.finished = finished
        self.current = current
    }
}

/// One category of waits between two readings: a row of Server Status’s Waits list.
public struct SQLServerWaitRate: Hashable, Sendable, Identifiable {
    public var category: SQLServerWaitCategory
    /// Milliseconds of waiting per second in the interval, waits still going on included.
    public var waitTimePerSecond: Double
    /// The same, smoothed over recent readings (each reading weighs 0.3).
    public var recentWaitTimePerSecond: Double
    /// Tasks waiting at a typical moment in the interval.
    public var averageWaiters: Double
    /// Tasks waiting at the later reading.
    public var currentWaiters: Int
    /// Seconds of finished waits since start (or since the counters were cleared).
    public var cumulativeSeconds: Double
    /// The category’s wait types that waited in the interval, the longest first.
    public var waitTypes: [String]

    public var id: Int { category.rawValue }

    public init(category: SQLServerWaitCategory, waitTimePerSecond: Double = 0, recentWaitTimePerSecond: Double = 0, averageWaiters: Double = 0,
                currentWaiters: Int = 0, cumulativeSeconds: Double = 0, waitTypes: [String] = []) {
        self.category = category
        self.waitTimePerSecond = waitTimePerSecond
        self.recentWaitTimePerSecond = recentWaitTimePerSecond
        self.averageWaiters = averageWaiters
        self.currentWaiters = currentWaiters
        self.cumulativeSeconds = cumulativeSeconds
        self.waitTypes = waitTypes
    }
}

// MARK: File I/O

/// One database file’s I/O totals since start (`sys.dm_io_virtual_file_stats`).
public struct SQLServerFileIOCounter: Hashable, Sendable, Identifiable {
    public var databaseID: Int
    public var fileID: Int
    public var database: String?
    /// The file’s logical name, and its path on the server; nil when the login can’t see the server’s files
    /// (`sys.master_files` needs VIEW ANY DEFINITION, CREATE DATABASE or ALTER ANY DATABASE).
    public var logicalName: String?
    public var path: String?
    /// “ROWS”, “LOG”, “FILESTREAM”, “FULLTEXT”.
    public var kind: String?
    public var reads: Int64
    public var bytesRead: Int64
    public var readStallMilliseconds: Int64
    public var writes: Int64
    public var bytesWritten: Int64
    public var writeStallMilliseconds: Int64
    public var sizeOnDiskBytes: Int64
    /// The server’s millisecond ticks when it was read.
    public var sampleMilliseconds: Int64

    public var id: String { "\(databaseID)/\(fileID)" }

    public init(databaseID: Int, fileID: Int, database: String? = nil, logicalName: String? = nil, path: String? = nil, kind: String? = nil, reads: Int64 = 0,
                bytesRead: Int64 = 0, readStallMilliseconds: Int64 = 0, writes: Int64 = 0, bytesWritten: Int64 = 0, writeStallMilliseconds: Int64 = 0,
                sizeOnDiskBytes: Int64 = 0, sampleMilliseconds: Int64 = 0) {
        self.databaseID = databaseID
        self.fileID = fileID
        self.database = database
        self.logicalName = logicalName
        self.path = path
        self.kind = kind
        self.reads = reads
        self.bytesRead = bytesRead
        self.readStallMilliseconds = readStallMilliseconds
        self.writes = writes
        self.bytesWritten = bytesWritten
        self.writeStallMilliseconds = writeStallMilliseconds
        self.sizeOnDiskBytes = sizeOnDiskBytes
        self.sampleMilliseconds = sampleMilliseconds
    }
}

/// One database file between two readings: a row of Server Status’s File I/O list.
public struct SQLServerFileIORate: Hashable, Sendable, Identifiable {
    /// The file, as the later reading saw it.
    public var file: SQLServerFileIOCounter
    public var readMegabytesPerSecond: Double
    public var writtenMegabytesPerSecond: Double
    /// The average time a read or write took in the interval, in milliseconds; 0 without I/O.
    public var responseTimeMilliseconds: Double

    public var id: String { file.id }

    public init(file: SQLServerFileIOCounter, readMegabytesPerSecond: Double = 0, writtenMegabytesPerSecond: Double = 0, responseTimeMilliseconds: Double = 0) {
        self.file = file
        self.readMegabytesPerSecond = readMegabytesPerSecond
        self.writtenMegabytesPerSecond = writtenMegabytesPerSecond
        self.responseTimeMilliseconds = responseTimeMilliseconds
    }
}

// MARK: Expensive queries

/// Where expensive queries’ numbers come from.
public enum SQLServerQueryStatsSource: Hashable, Sendable {
    /// The plan cache (`sys.dm_exec_query_stats`): every database, but a query leaves it when its plan is evicted, and
    /// it’s emptied when SQL Server restarts.
    case planCache
    /// A database’s Query Store, which keeps its numbers per interval and through restarts.
    case queryStore(database: String)

    /// The sentence that says which: “From the plan cache, which loses a query when its plan is evicted.”
    public var explanation: String {
        switch self {
        case .planCache: "From the plan cache, which loses a query when its plan is evicted or SQL Server restarts."
        case .queryStore(let database): "From \(database)’s Query Store, which keeps its numbers through restarts."
        }
    }
}

/// One query’s totals in a plan-cache reading: the plan cache’s numbers for its query hash, plus what its requests
/// running now have done so far.
public struct SQLServerQueryTotals: Hashable, Sendable {
    public var executions: Int64
    /// Microseconds of processor time.
    public var workerTimeMicroseconds: Int64
    public var physicalReads: Int64
    public var logicalWrites: Int64
    public var logicalReads: Int64
    /// Microseconds from start to end, added over executions.
    public var elapsedMicroseconds: Int64
    /// Plans cached for the query hash.
    public var planCount: Int
    public var lastExecution: Date?

    public init(executions: Int64 = 0, workerTimeMicroseconds: Int64 = 0, physicalReads: Int64 = 0, logicalWrites: Int64 = 0, logicalReads: Int64 = 0,
                elapsedMicroseconds: Int64 = 0, planCount: Int = 0, lastExecution: Date? = nil) {
        self.executions = executions
        self.workerTimeMicroseconds = workerTimeMicroseconds
        self.physicalReads = physicalReads
        self.logicalWrites = logicalWrites
        self.logicalReads = logicalReads
        self.elapsedMicroseconds = elapsedMicroseconds
        self.planCount = planCount
        self.lastExecution = lastExecution
    }
}

/// A reading of the plan cache’s query statistics, to compare with the next one (`recentExpensiveQueries`).
public struct SQLServerPlanCacheSnapshot: Hashable, Sendable {
    /// The server’s clock (UTC) when it was read.
    public var time: Date
    /// Totals by query hash (“0x1A2B…”).
    public var queries: [String: SQLServerQueryTotals]

    public init(time: Date, queries: [String: SQLServerQueryTotals] = [:]) {
        self.time = time
        self.queries = queries
    }
}

/// A query that cost the server the most recently: a row of Server Status’s Expensive Queries list.
public struct SQLServerExpensiveQuery: Hashable, Sendable, Identifiable {
    /// The query hash (“0x1A2B…”) for the plan cache, “query 42” for Query Store.
    public var id: String
    public var source: SQLServerQueryStatsSource
    /// The query hash, “0x” and 16 hex digits.
    public var queryHash: String?
    /// Query Store’s query ID.
    public var queryID: Int64?
    /// The statement’s text, once read (`expensiveQueryTexts` fills it for the plan cache).
    public var statement: String?
    public var database: String?
    public var executionsPerMinute: Double
    /// Processor milliseconds per second.
    public var cpuPerSecond: Double
    public var physicalReadsPerSecond: Double
    public var logicalWritesPerSecond: Double
    public var logicalReadsPerSecond: Double
    /// Milliseconds per execution in the interval; nil when none finished.
    public var averageDurationMilliseconds: Double?
    /// Plans for the query; many suggest it should be parameterized.
    public var planCount: Int
    public var lastExecution: Date?
    /// The cached plan, for `queryPlan` (plan cache only): the plan handle as hex, and the statement’s place in it.
    public var planHandle: String?
    public var statementStart: Int?
    public var statementEnd: Int?

    public init(id: String, source: SQLServerQueryStatsSource, queryHash: String? = nil, queryID: Int64? = nil, statement: String? = nil, database: String? = nil,
                executionsPerMinute: Double = 0, cpuPerSecond: Double = 0, physicalReadsPerSecond: Double = 0, logicalWritesPerSecond: Double = 0,
                logicalReadsPerSecond: Double = 0, averageDurationMilliseconds: Double? = nil, planCount: Int = 0, lastExecution: Date? = nil,
                planHandle: String? = nil, statementStart: Int? = nil, statementEnd: Int? = nil) {
        self.id = id
        self.source = source
        self.queryHash = queryHash
        self.queryID = queryID
        self.statement = statement
        self.database = database
        self.executionsPerMinute = executionsPerMinute
        self.cpuPerSecond = cpuPerSecond
        self.physicalReadsPerSecond = physicalReadsPerSecond
        self.logicalWritesPerSecond = logicalWritesPerSecond
        self.logicalReadsPerSecond = logicalReadsPerSecond
        self.averageDurationMilliseconds = averageDurationMilliseconds
        self.planCount = planCount
        self.lastExecution = lastExecution
        self.planHandle = planHandle
        self.statementStart = statementStart
        self.statementEnd = statementEnd
    }
}

/// A request running now, the most expensive first: a row of Server Status’s Active Queries list.
public struct SQLServerActiveQuery: Hashable, Sendable, Identifiable {
    public var sessionID: Int
    public var requestID: Int
    public var start: Date?
    public var database: String?
    /// The statement running, cut from its batch.
    public var statement: String?
    public var command: String?
    public var elapsedMilliseconds: Int64
    public var cpuMilliseconds: Int64
    public var physicalReads: Int64
    public var logicalWrites: Int64
    public var logicalReads: Int64
    public var rowCount: Int64
    /// The memory grant, in KB: asked for, granted, in use, the least the query needs, and what would be ideal.
    public var requestedMemoryKB: Int64?
    public var grantedMemoryKB: Int64?
    public var usedMemoryKB: Int64?
    public var requiredMemoryKB: Int64?
    public var idealMemoryKB: Int64?
    public var waitType: String?
    public var waitTimeMilliseconds: Int64
    public var blockedBy: Int?
    public var percentComplete: Double?
    /// The plan handle and query hash as hex.
    public var planHandle: String?
    public var queryHash: String?

    public var id: String { "\(sessionID)/\(requestID)" }

    public init(sessionID: Int, requestID: Int = 0, start: Date? = nil, database: String? = nil, statement: String? = nil, command: String? = nil,
                elapsedMilliseconds: Int64 = 0, cpuMilliseconds: Int64 = 0, physicalReads: Int64 = 0, logicalWrites: Int64 = 0, logicalReads: Int64 = 0,
                rowCount: Int64 = 0, requestedMemoryKB: Int64? = nil, grantedMemoryKB: Int64? = nil, usedMemoryKB: Int64? = nil,
                requiredMemoryKB: Int64? = nil, idealMemoryKB: Int64? = nil, waitType: String? = nil, waitTimeMilliseconds: Int64 = 0, blockedBy: Int? = nil,
                percentComplete: Double? = nil, planHandle: String? = nil, queryHash: String? = nil) {
        self.sessionID = sessionID
        self.requestID = requestID
        self.start = start
        self.database = database
        self.statement = statement
        self.command = command
        self.elapsedMilliseconds = elapsedMilliseconds
        self.cpuMilliseconds = cpuMilliseconds
        self.physicalReads = physicalReads
        self.logicalWrites = logicalWrites
        self.logicalReads = logicalReads
        self.rowCount = rowCount
        self.requestedMemoryKB = requestedMemoryKB
        self.grantedMemoryKB = grantedMemoryKB
        self.usedMemoryKB = usedMemoryKB
        self.requiredMemoryKB = requiredMemoryKB
        self.idealMemoryKB = idealMemoryKB
        self.waitType = waitType
        self.waitTimeMilliseconds = waitTimeMilliseconds
        self.blockedBy = blockedBy
        self.percentComplete = percentComplete
        self.planHandle = planHandle
        self.queryHash = queryHash
    }
}

// MARK: Locks

/// A lock a session holds or waits for (`sys.dm_tran_locks`); identical lock requests of one session are one row with
/// their `count`.
public struct SQLServerLock: Hashable, Sendable, Identifiable {
    public var sessionID: Int
    /// “OBJECT”, “PAGE”, “KEY”, “RID”, “DATABASE”, “HOBT”, “ALLOCATION_UNIT”, “APPLICATION”, “METADATA”…
    public var resourceType: String
    public var resourceSubtype: String?
    public var database: String?
    /// The table or other object the lock is on, `schema.name`, when the server can name it (objects anywhere; pages,
    /// keys and rows of the database the query ran in).
    public var object: String?
    /// The server’s own description of the resource: a page, a key hash, a row.
    public var resourceDescription: String?
    /// The resource’s ID (an object ID, a HoBT ID…).
    public var entityID: Int64?
    /// “S”, “X”, “IX”, “Sch-M”, “RangeS-S”…
    public var mode: String
    /// “GRANT”, “WAIT” or “CONVERT”.
    public var status: String
    /// “TRANSACTION”, “SESSION”, “CURSOR”, “SHARED_TRANSACTION_WORKSPACE”…
    public var ownerType: String?
    public var count: Int

    /// The session waits for it rather than holding it.
    public var isWaiting: Bool { status != "GRANT" }

    public var id: String {
        "\(sessionID)/\(resourceType)/\(database ?? "")/\(entityID.map(String.init) ?? "")/\(resourceDescription ?? "")/\(mode)/\(status)/\(ownerType ?? "")"
    }

    public init(sessionID: Int, resourceType: String, resourceSubtype: String? = nil, database: String? = nil, object: String? = nil,
                resourceDescription: String? = nil, entityID: Int64? = nil, mode: String, status: String = "GRANT", ownerType: String? = nil, count: Int = 1) {
        self.sessionID = sessionID
        self.resourceType = resourceType
        self.resourceSubtype = resourceSubtype
        self.database = database
        self.object = object
        self.resourceDescription = resourceDescription
        self.entityID = entityID
        self.mode = mode
        self.status = status
        self.ownerType = ownerType
        self.count = count
    }
}
