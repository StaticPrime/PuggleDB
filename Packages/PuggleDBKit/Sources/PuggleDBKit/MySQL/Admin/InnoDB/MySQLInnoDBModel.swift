import Foundation

// MARK: InnoDB status

/// `SHOW ENGINE INNODB STATUS`, read into its sections, the latest deadlock and the numbers worth showing at a glance.
/// The whole text stays in `text` for reading as the server wrote it.
public struct MySQLInnoDBStatus: Hashable, Sendable {
    /// The status as the server wrote it.
    public var text: String
    /// The first line: when the monitor wrote it, in the server’s own time zone (“2026-12-01 12:00:00 0x7f3c…”).
    public var header: String?
    /// The seconds the per-second averages cover.
    public var averagingSeconds: Int?
    /// Each section in order: “BACKGROUND THREAD”, “SEMAPHORES”, “LATEST DETECTED DEADLOCK”, “TRANSACTIONS”, “FILE
    /// I/O”, “LOG”, “BUFFER POOL AND MEMORY”, “ROW OPERATIONS”…
    public var sections: [MySQLInnoDBStatusSection]
    /// The latest deadlock InnoDB detected since the server started; nil when there has been none.
    public var latestDeadlock: MySQLInnoDBDeadlock?
    /// The latest foreign key error, as InnoDB wrote it; nil when there has been none.
    public var latestForeignKeyError: String?
    /// Undo records waiting to be purged (`History list length`): a large, growing number means a long transaction
    /// holds back purging.
    public var historyListLength: Int?
    /// Transactions active now (`---TRANSACTION …, ACTIVE` lines).
    public var activeTransactions: Int
    /// The buffer pool’s pages: all of them, free, holding data, and changed but not yet written.
    public var bufferPoolPages: Int?
    public var freeBuffers: Int?
    public var databasePages: Int?
    public var modifiedPages: Int?
    /// The share of page reads the buffer pool answered over the averaging period, in percent; nil when nothing was
    /// read.
    public var bufferPoolHitRate: Double?
    /// Threads inside InnoDB and waiting to enter.
    public var queriesInsideInnoDB: Int?
    public var queriesInQueue: Int?
    /// Read views open inside InnoDB.
    public var readViewsOpen: Int?
    /// The redo log’s sequence number and last checkpoint (Amazon Aurora leaves these out).
    public var logSequenceNumber: UInt64?
    public var lastCheckpoint: UInt64?
    /// Rows read, inserted, updated and deleted per second over the averaging period.
    public var readsPerSecond: Double?
    public var insertsPerSecond: Double?
    public var updatesPerSecond: Double?
    public var deletesPerSecond: Double?

    public init(text: String, header: String? = nil, averagingSeconds: Int? = nil, sections: [MySQLInnoDBStatusSection] = [],
                latestDeadlock: MySQLInnoDBDeadlock? = nil, latestForeignKeyError: String? = nil, historyListLength: Int? = nil, activeTransactions: Int = 0,
                bufferPoolPages: Int? = nil, freeBuffers: Int? = nil, databasePages: Int? = nil, modifiedPages: Int? = nil, bufferPoolHitRate: Double? = nil,
                queriesInsideInnoDB: Int? = nil, queriesInQueue: Int? = nil, readViewsOpen: Int? = nil, logSequenceNumber: UInt64? = nil,
                lastCheckpoint: UInt64? = nil, readsPerSecond: Double? = nil, insertsPerSecond: Double? = nil, updatesPerSecond: Double? = nil,
                deletesPerSecond: Double? = nil) {
        self.text = text
        self.header = header
        self.averagingSeconds = averagingSeconds
        self.sections = sections
        self.latestDeadlock = latestDeadlock
        self.latestForeignKeyError = latestForeignKeyError
        self.historyListLength = historyListLength
        self.activeTransactions = activeTransactions
        self.bufferPoolPages = bufferPoolPages
        self.freeBuffers = freeBuffers
        self.databasePages = databasePages
        self.modifiedPages = modifiedPages
        self.bufferPoolHitRate = bufferPoolHitRate
        self.queriesInsideInnoDB = queriesInsideInnoDB
        self.queriesInQueue = queriesInQueue
        self.readViewsOpen = readViewsOpen
        self.logSequenceNumber = logSequenceNumber
        self.lastCheckpoint = lastCheckpoint
        self.readsPerSecond = readsPerSecond
        self.insertsPerSecond = insertsPerSecond
        self.updatesPerSecond = updatesPerSecond
        self.deletesPerSecond = deletesPerSecond
    }

    /// The section with this title (without regard to case), if the status has it.
    public func section(_ title: String) -> MySQLInnoDBStatusSection? {
        sections.first { $0.title.caseInsensitiveCompare(title) == .orderedSame }
    }
}

/// One section of InnoDB’s status: its title and the lines under it.
public struct MySQLInnoDBStatusSection: Hashable, Sendable, Identifiable {
    public var title: String
    public var body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    public var id: String { title }
}

/// The latest deadlock InnoDB detected: the transactions in it, what each held and waited for, and the one InnoDB rolled
/// back.
public struct MySQLInnoDBDeadlock: Hashable, Sendable {
    /// When it happened, as InnoDB wrote it, in the server’s own time zone.
    public var timeText: String?
    public var transactions: [MySQLDeadlockTransaction]
    /// The number of the transaction InnoDB rolled back (“WE ROLL BACK TRANSACTION (2)”).
    public var rolledBackTransaction: Int?
    /// The section as InnoDB wrote it.
    public var text: String

    public init(timeText: String? = nil, transactions: [MySQLDeadlockTransaction] = [], rolledBackTransaction: Int? = nil, text: String = "") {
        self.timeText = timeText
        self.transactions = transactions
        self.rolledBackTransaction = rolledBackTransaction
        self.text = text
    }

    /// The transaction InnoDB rolled back.
    public var victim: MySQLDeadlockTransaction? {
        transactions.first { $0.number == rolledBackTransaction }
    }
}

/// One transaction in a deadlock.
public struct MySQLDeadlockTransaction: Hashable, Sendable, Identifiable {
    /// Its number in the report: 1, 2…
    public var number: Int
    /// InnoDB’s transaction ID.
    public var transactionID: String?
    public var activeSeconds: Int?
    /// What it was doing: “starting index read”, “inserting”.
    public var state: String?
    public var tablesInUse: Int?
    public var tablesLocked: Int?
    public var lockStructs: Int?
    public var rowLocks: Int?
    public var undoLogEntries: Int?
    /// The connection’s ID (`MySQL thread id`), which the process list calls its ID.
    public var processID: UInt64?
    public var host: String?
    public var user: String?
    /// The statement it was running.
    public var query: String?
    /// The locks it held, and those it waited for.
    public var holds: [MySQLDeadlockLock]
    public var waitsFor: [MySQLDeadlockLock]

    public init(number: Int, transactionID: String? = nil, activeSeconds: Int? = nil, state: String? = nil, tablesInUse: Int? = nil, tablesLocked: Int? = nil,
                lockStructs: Int? = nil, rowLocks: Int? = nil, undoLogEntries: Int? = nil, processID: UInt64? = nil, host: String? = nil, user: String? = nil,
                query: String? = nil, holds: [MySQLDeadlockLock] = [], waitsFor: [MySQLDeadlockLock] = []) {
        self.number = number
        self.transactionID = transactionID
        self.activeSeconds = activeSeconds
        self.state = state
        self.tablesInUse = tablesInUse
        self.tablesLocked = tablesLocked
        self.lockStructs = lockStructs
        self.rowLocks = rowLocks
        self.undoLogEntries = undoLogEntries
        self.processID = processID
        self.host = host
        self.user = user
        self.query = query
        self.holds = holds
        self.waitsFor = waitsFor
    }

    public var id: Int { number }
}

/// A lock in a deadlock report: a record lock on an index, or a table lock.
public struct MySQLDeadlockLock: Hashable, Sendable {
    /// The line as InnoDB wrote it: “RECORD LOCKS space id 2 page no 4 n bits 72 index PRIMARY of table `shop`.`t` trx
    /// id 1234 lock_mode X locks rec but not gap”.
    public var description: String
    /// A record lock on index rows, rather than a table lock.
    public var isRecordLock: Bool
    /// The table, as `database.table`.
    public var table: String?
    public var index: String?
    /// The lock’s mode as InnoDB words it: “X locks rec but not gap”, “IX”, “S waiting”.
    public var mode: String?

    public init(description: String, isRecordLock: Bool, table: String? = nil, index: String? = nil, mode: String? = nil) {
        self.description = description
        self.isRecordLock = isRecordLock
        self.table = table
        self.index = index
        self.mode = mode
    }
}

// MARK: Locks

/// A lock InnoDB holds or waits for (`performance_schema.data_locks`).
public struct MySQLDataLock: Hashable, Sendable, Identifiable {
    /// InnoDB’s ID for the lock.
    public var lockID: String
    public var transactionID: String
    /// The connection holding or waiting for it; nil for InnoDB’s own.
    public var processID: UInt64?
    public var threadID: UInt64?
    public var database: String?
    public var table: String?
    public var partition: String?
    public var index: String?
    /// “TABLE” or “RECORD”.
    public var lockType: String
    /// “X”, “S”, “IX”, “X,REC_NOT_GAP”, “X,GAP”, “X,INSERT_INTENTION”, “AUTO_INC”…
    public var lockMode: String
    /// Held (GRANTED) rather than waited for (WAITING).
    public var isGranted: Bool
    /// The locked row’s key values, as InnoDB writes them (“supremum pseudo-record” for the gap after the last row).
    public var lockData: String?

    public init(lockID: String, transactionID: String, processID: UInt64? = nil, threadID: UInt64? = nil, database: String? = nil, table: String? = nil,
                partition: String? = nil, index: String? = nil, lockType: String, lockMode: String, isGranted: Bool, lockData: String? = nil) {
        self.lockID = lockID
        self.transactionID = transactionID
        self.processID = processID
        self.threadID = threadID
        self.database = database
        self.table = table
        self.partition = partition
        self.index = index
        self.lockType = lockType
        self.lockMode = lockMode
        self.isGranted = isGranted
        self.lockData = lockData
    }

    public var id: String { lockID }
}

/// A connection waiting for a lock another connection holds (`performance_schema.data_lock_waits`), with both sides’
/// statements.
public struct MySQLLockWait: Hashable, Sendable, Identifiable {
    public var waitingProcessID: UInt64?
    public var waitingTransactionID: String
    public var waitingQuery: String?
    public var waitingLockMode: String?
    public var blockingProcessID: UInt64?
    public var blockingTransactionID: String
    /// The blocking connection’s statement: often nil, when it holds the lock in an open transaction without running
    /// anything.
    public var blockingQuery: String?
    public var blockingLockMode: String?
    public var database: String?
    public var table: String?
    public var index: String?
    /// “TABLE” or “RECORD”.
    public var lockType: String?
    public var lockData: String?
    /// When the wait began.
    public var waitStarted: Date?
    /// The server that listed it, as `MySQLProcess.server` says it: the connection holding the lock is read again and
    /// stopped only there (`MySQLServerActivity.blockingProcess`). Nil when not known.
    public var server: String?

    public init(waitingProcessID: UInt64? = nil, waitingTransactionID: String, waitingQuery: String? = nil, waitingLockMode: String? = nil,
                blockingProcessID: UInt64? = nil, blockingTransactionID: String, blockingQuery: String? = nil, blockingLockMode: String? = nil,
                database: String? = nil, table: String? = nil, index: String? = nil, lockType: String? = nil, lockData: String? = nil,
                waitStarted: Date? = nil, server: String? = nil) {
        self.waitingProcessID = waitingProcessID
        self.waitingTransactionID = waitingTransactionID
        self.waitingQuery = waitingQuery
        self.waitingLockMode = waitingLockMode
        self.blockingProcessID = blockingProcessID
        self.blockingTransactionID = blockingTransactionID
        self.blockingQuery = blockingQuery
        self.blockingLockMode = blockingLockMode
        self.database = database
        self.table = table
        self.index = index
        self.lockType = lockType
        self.lockData = lockData
        self.waitStarted = waitStarted
        self.server = server
    }

    public var id: String { waitingTransactionID + "/" + blockingTransactionID + "/" + (lockData ?? "") + "/" + (index ?? "") }
}

/// A metadata lock (`performance_schema.metadata_locks`): what DDL waits for while a transaction has a table open.
public struct MySQLMetadataLock: Hashable, Sendable, Identifiable {
    /// “TABLE”, “SCHEMA”, “FUNCTION”, “PROCEDURE”, “GLOBAL”, “BACKUP LOCK”…
    public var objectType: String
    public var database: String?
    public var name: String?
    /// “SHARED_READ”, “SHARED_WRITE”, “EXCLUSIVE”, “SHARED_UPGRADABLE”…
    public var lockType: String
    /// “TRANSACTION”, “STATEMENT”, “EXPLICIT”.
    public var duration: String
    /// Held (GRANTED) rather than waited for (PENDING).
    public var isGranted: Bool
    public var processID: UInt64?
    public var threadID: UInt64?

    public init(objectType: String, database: String? = nil, name: String? = nil, lockType: String, duration: String, isGranted: Bool, processID: UInt64? = nil,
                threadID: UInt64? = nil) {
        self.objectType = objectType
        self.database = database
        self.name = name
        self.lockType = lockType
        self.duration = duration
        self.isGranted = isGranted
        self.processID = processID
        self.threadID = threadID
    }

    public var id: String { "\(threadID ?? 0)/\(objectType)/\(database ?? "")/\(name ?? "")/\(lockType)/\(isGranted)" }
}
