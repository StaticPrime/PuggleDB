import Foundation

/// The family a wait type belongs to, as Query Store groups waits: what Server Status’s Waits list adds up. The
/// numbers are Query Store’s own (`sys.query_store_wait_stats.wait_category`).
public enum SQLServerWaitCategory: Int, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    case unknown = 0
    case cpu = 1
    case workerThread = 2
    case lock = 3
    case latch = 4
    case bufferLatch = 5
    case bufferIO = 6
    case compilation = 7
    case sqlCLR = 8
    case mirroring = 9
    case transaction = 10
    case idle = 11
    case preemptive = 12
    case serviceBroker = 13
    case transactionLogIO = 14
    case networkIO = 15
    case parallelism = 16
    case memory = 17
    case userWait = 18
    case tracing = 19
    case fullTextSearch = 20
    case otherDiskIO = 21
    case replication = 22
    case logRateGovernor = 23

    public var id: Int { rawValue }

    /// What the list calls it: “Buffer I/O”, “Tran Log I/O”.
    public var displayName: String {
        switch self {
        case .unknown: "Other"
        case .cpu: "CPU"
        case .workerThread: "Worker Thread"
        case .lock: "Lock"
        case .latch: "Latch"
        case .bufferLatch: "Buffer Latch"
        case .bufferIO: "Buffer I/O"
        case .compilation: "Compilation"
        case .sqlCLR: "SQL CLR"
        case .mirroring: "Mirroring"
        case .transaction: "Transaction"
        case .idle: "Idle"
        case .preemptive: "Preemptive"
        case .serviceBroker: "Service Broker"
        case .transactionLogIO: "Tran Log I/O"
        case .networkIO: "Network I/O"
        case .parallelism: "Parallelism"
        case .memory: "Memory"
        case .userWait: "User Wait"
        case .tracing: "Tracing"
        case .fullTextSearch: "Full Text Search"
        case .otherDiskIO: "Other Disk I/O"
        case .replication: "Replication"
        case .logRateGovernor: "Log Rate Governor"
        }
    }

    /// Waits that are background sleeps or a session waiting on purpose (WAITFOR), which would fill the list:
    /// hidden unless the person asks to see them.
    public var isHiddenByDefault: Bool { self == .idle || self == .userWait }

    /// The category of a wait type (`PAGEIOLATCH_SH` → Buffer I/O). Exact names are matched before patterns, so
    /// `BROKER_RECEIVE_WAITFOR` is a user wait rather than Service Broker, and `HADR_THROTTLE_LOG_RATE_GOVERNOR` the
    /// log rate governor rather than replication. Unknown types are `.unknown`.
    public static func category(of waitType: String) -> SQLServerWaitCategory {
        let name = waitType.uppercased()
        if let category = exact[name] { return category }
        for (prefix, category) in prefixes where name.hasPrefix(prefix) {
            return category
        }
        return .unknown
    }

    /// Wait types named exactly.
    private static let exact: [String: SQLServerWaitCategory] = {
        var map: [String: SQLServerWaitCategory] = [:]
        func add(_ category: SQLServerWaitCategory, _ names: [String]) {
            for name in names { map[name] = category }
        }
        add(.cpu, ["SOS_SCHEDULER_YIELD"])
        add(.workerThread, ["THREADPOOL"])
        add(.compilation, ["RESOURCE_SEMAPHORE_QUERY_COMPILE"])
        add(.transaction, ["TRANSACTION_MUTEX"])
        add(.idle, ["LAZYWRITER_SLEEP", "SQLTRACE_BUFFER_FLUSH", "SQLTRACE_INCREMENTAL_FLUSH_SLEEP", "SQLTRACE_WAIT_ENTRIES", "FT_IFTS_SCHEDULER_IDLE_WAIT",
                    "XE_DISPATCHER_WAIT", "REQUEST_FOR_DEADLOCK_SEARCH", "LOGMGR_QUEUE", "ONDEMAND_TASK_QUEUE", "CHECKPOINT_QUEUE", "XE_TIMER_EVENT"])
        add(.transactionLogIO, ["LOGMGR", "LOGBUFFER", "LOGMGR_RESERVE_APPEND", "LOGMGR_FLUSH", "LOGMGR_PMM_LOG", "CHKPT", "WRITELOG"])
        add(.networkIO, ["ASYNC_NETWORK_IO", "NET_WAITFOR_PACKET", "PROXY_NETWORK_IO", "EXTERNAL_SCRIPT_NETWORK_IOF"])
        add(.parallelism, ["CXCONSUMER", "CXPACKET", "CXSYNC_CONSUMER", "CXSYNC_PORT", "EXCHANGE"])
        add(.memory, ["RESOURCE_SEMAPHORE", "CMEMTHREAD", "CMEMPARTITIONED", "EE_PMOLOCK", "MEMORY_ALLOCATION_EXT", "RESERVED_MEMORY_ALLOCATION_EXT",
                      "MEMORY_GRANT_UPDATE"])
        add(.userWait, ["WAITFOR", "WAIT_FOR_RESULTS", "BROKER_RECEIVE_WAITFOR"])
        add(.tracing, ["TRACEWRITE", "SQLTRACE_LOCK", "SQLTRACE_FILE_BUFFER", "SQLTRACE_FILE_WRITE_IO_COMPLETION", "SQLTRACE_FILE_READ_IO_COMPLETION",
                       "SQLTRACE_PENDING_BUFFER_WRITERS", "SQLTRACE_SHUTDOWN", "QUERY_TRACEOUT", "TRACE_EVTNOTIFF"])
        add(.fullTextSearch, ["FT_RESTART_CRAWL", "FULLTEXT GATHERER", "MSSEARCH", "FT_METADATA_MUTEX", "FT_IFTSHC_MUTEX", "FT_IFTSISM_MUTEX", "FT_IFTS_RWLOCK",
                              "FT_COMPROWSET_RWLOCK", "FT_MASTER_MERGE", "FT_PROPERTYLIST_CACHE", "FT_MASTER_MERGE_COORDINATOR",
                              "PWAIT_RESOURCE_SEMAPHORE_FT_PARALLEL_QUERY_SYNC"])
        add(.otherDiskIO, ["ASYNC_IO_COMPLETION", "IO_COMPLETION", "BACKUPIO", "WRITE_COMPLETION", "IO_QUEUE_LIMIT", "IO_RETRY"])
        add(.replication, ["REPLICA_WRITES", "FCB_REPLICA_WRITE", "FCB_REPLICA_READ", "PWAIT_HADRSIM"])
        add(.logRateGovernor, ["LOG_RATE_GOVERNOR", "POOL_LOG_RATE_GOVERNOR", "HADR_THROTTLE_LOG_RATE_GOVERNOR", "INSTANCE_LOG_RATE_GOVERNOR"])
        return map
    }()

    /// Wait type patterns, in the order they’re tried; the first that starts the name wins, so a particular prefix
    /// comes before a shorter one that would also match (`SQLCLR` before `CLR`, `RBIO_RG_` before the rest).
    private static let prefixes: [(String, SQLServerWaitCategory)] = [
        ("LCK_M_", .lock),
        ("PAGEIOLATCH_", .bufferIO),
        ("PAGELATCH_", .bufferLatch),
        ("LATCH_", .latch),
        ("SQLCLR", .sqlCLR),
        ("CLR", .sqlCLR),
        ("DBMIRROR", .mirroring),
        ("TRAN_MARKLATCH_", .transaction),
        ("MSQL_XACT_", .transaction),
        ("XACT", .transaction),
        ("DTC", .transaction),
        ("SLEEP_", .idle),
        ("PREEMPTIVE_", .preemptive),
        ("BROKER_", .serviceBroker),
        ("RBIO_RG_", .logRateGovernor),
        ("PWAIT_HADR_", .replication),
        ("SE_REPL_", .replication),
        ("REPL_", .replication),
        ("HADR_", .replication),
        ("HT", .parallelism),
        ("BMP", .parallelism),
        ("BP", .parallelism),
    ]
}
