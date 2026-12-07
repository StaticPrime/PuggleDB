import Foundation

/// Open transactions, the locks they hold and want, who waits on whom, and (on a provisioned cluster) the table updates
/// STV_LOCKS lists.
///
/// **SVV_TRANSACTIONS** has a row for each lock a transaction holds or waits for: on a table (`relation`) or on the
/// transaction itself (`transactionid`, which a transaction holds while it's open). AWS's pages disagree on whether a
/// regular user sees others' rows there (dg/r_SVV_TRANSACTIONS.html, dg/cm_chap_system-tables.html), so a regular
/// user's list is said to be possibly only their own. **STV_LOCKS** shows only to superusers (and to users granted
/// SELECT on it), and exists only on provisioned clusters (dg/r_STV_LOCKS.html).
///
/// **Who blocks whom.** A wait on a table is blocked by the other sessions that hold a lock on it. LOCK takes ACCESS
/// EXCLUSIVE, which waits for every other lock and makes every other wait (dg/r_LOCK.html), so a holder is certain when
/// either side is ACCESS EXCLUSIVE. Redshift publishes no table of which other modes conflict, and its snapshot
/// isolation lets INSERT and COPY share a lock (dg/c_write_readwrite.html); other holders are named as likely when the
/// lock modes' usual conflict table says they conflict, and as possible when none does. A wait on a transaction doesn't
/// say which one, so its holders aren't known.
public enum RedshiftOpsLocks {
    /// Every lock SVV_TRANSACTIONS shows, oldest transaction first.
    public static let transactionsSQL = "SELECT txn_owner, txn_db, xid, pid, DATE_PART('epoch', txn_start) AS start_epoch, lock_mode, "
        + "lockable_object_type, relation, granted FROM svv_transactions ORDER BY txn_start, xid"

    /// Provisioned clusters: the table updates STV_LOCKS shows, the latest first.
    public static let tableLocksSQL = "SELECT table_id, DATE_PART('epoch', last_commit) AS last_commit_epoch, DATE_PART('epoch', last_update) "
        + "AS last_update_epoch, lock_owner, lock_owner_pid, DATE_PART('epoch', lock_owner_start_ts) AS owner_start_epoch, "
        + "DATE_PART('epoch', lock_owner_end_ts) AS owner_end_epoch, lock_status FROM stv_locks ORDER BY last_update DESC"

    /// The schema and name of tables by number, in the connected database. PG_CLASS and PG_NAMESPACE are catalogs the
    /// leader node answers on its own, so they're read in a statement of their own; nil for no numbers.
    public static func tableNamesSQL(_ ids: [Int64]) -> String? {
        let unique = Array(Set(ids)).sorted()
        guard !unique.isEmpty else { return nil }
        return "SELECT c.oid, n.nspname, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid IN ("
            + unique.map(String.init).joined(separator: ", ") + ")"
    }

    /// The sessions running a statement, for telling a transaction that's working from one left open and idle.
    public static var busySessionsSQL: String {
        "SELECT session_id, user_id, query_text FROM sys_query_history WHERE status IN (\(RedshiftOpsRunning.runningStatusList)) ORDER BY start_time"
    }

    /// A transaction and its locks.
    public struct Transaction: Hashable, Sendable, Identifiable {
        public var transactionID: Int64
        /// The session it's in: what PG_TERMINATE_BACKEND takes.
        public var processID: Int
        public var owner: String
        public var database: String
        public var startTime: Date?
        public var locks: [Lock]
        public var activity: Activity

        public init(transactionID: Int64, processID: Int, owner: String = "", database: String = "", startTime: Date? = nil, locks: [Lock] = [],
                    activity: Activity = .unknown) {
            self.transactionID = transactionID
            self.processID = processID
            self.owner = owner
            self.database = database
            self.startTime = startTime
            self.locks = locks
            self.activity = activity
        }

        public var id: String { "\(transactionID)-\(processID)" }

        /// It waits for a lock it hasn't been granted.
        public var isWaiting: Bool { locks.contains { !$0.isGranted } }

        /// The tables it holds a lock on.
        public var heldTables: [Lock] { locks.filter { $0.isGranted && $0.isTable } }
    }

    /// What a transaction's session is doing.
    public enum Activity: Hashable, Sendable {
        /// Running a statement (its text).
        case running(String)
        /// Running nothing: the transaction was left open, holding its locks.
        case idle
        /// Not known: the signed-in user can't see that session's statements.
        case unknown
    }

    /// A lock a transaction holds or wants.
    public struct Lock: Hashable, Sendable {
        /// AccessShareLock, ShareRowExclusiveLock, AccessExclusiveLock, ExclusiveLock…
        public var mode: String
        /// relation (a table) or transactionid (the transaction's own).
        public var objectType: String
        public var tableID: Int64?
        /// "public.sales"; "table 108312" when it isn't in the connected database.
        public var tableName: String
        public var isGranted: Bool

        public init(mode: String, objectType: String = "relation", tableID: Int64? = nil, tableName: String = "", isGranted: Bool = true) {
            self.mode = mode
            self.objectType = objectType
            self.tableID = tableID
            self.tableName = tableName
            self.isGranted = isGranted
        }

        public var isTable: Bool { objectType.lowercased() == "relation" && tableID != nil }

        /// The mode in words: "Access Exclusive", "Share Row Exclusive".
        public var modeTitle: String { RedshiftOpsLocks.modeTitle(mode) }
    }

    /// A transaction waiting for a lock, and who holds what it waits for.
    public struct Wait: Hashable, Sendable, Identifiable {
        public var waiter: Transaction
        public var lock: Lock
        public var holders: [Holder]

        public init(waiter: Transaction, lock: Lock, holders: [Holder] = []) {
            self.waiter = waiter
            self.lock = lock
            self.holders = holders
        }

        public var id: String { waiter.id + "-" + lock.mode + "-" + (lock.tableID.map(String.init) ?? lock.objectType) }
    }

    /// A session holding a lock a wait is for.
    public struct Holder: Hashable, Sendable {
        public var transaction: Transaction
        public var mode: String
        public var confidence: Confidence

        public init(transaction: Transaction, mode: String, confidence: Confidence) {
            self.transaction = transaction
            self.mode = mode
            self.confidence = confidence
        }
    }

    /// How sure it is that a holder blocks a wait.
    public enum Confidence: Int, Hashable, Sendable, Comparable {
        /// The lock modes' usual conflict table says they don't conflict, and no holder does: listed as all there is.
        case possible
        /// The usual conflict table says they conflict.
        case likely
        /// One side is ACCESS EXCLUSIVE, which conflicts with everything.
        case certain

        public static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// A table update STV_LOCKS lists.
    public struct TableLock: Hashable, Sendable, Identifiable {
        public var tableID: Int64
        public var tableName: String
        public var lastCommit: Date?
        public var lastUpdate: Date?
        public var ownerTransactionID: Int64?
        public var ownerProcessID: Int?
        public var ownerStart: Date?
        public var ownerEnd: Date?
        /// "Holding write lock", "Holding delete lock", "Holding insert lock"…, as Redshift writes it.
        public var status: String

        public init(tableID: Int64, tableName: String = "", lastCommit: Date? = nil, lastUpdate: Date? = nil, ownerTransactionID: Int64? = nil,
                    ownerProcessID: Int? = nil, ownerStart: Date? = nil, ownerEnd: Date? = nil, status: String = "") {
            self.tableID = tableID
            self.tableName = tableName
            self.lastCommit = lastCommit
            self.lastUpdate = lastUpdate
            self.ownerTransactionID = ownerTransactionID
            self.ownerProcessID = ownerProcessID
            self.ownerStart = ownerStart
            self.ownerEnd = ownerEnd
            self.status = status
        }

        public var id: String { "\(tableID)-\(ownerTransactionID ?? 0)" }
    }

    /// Whether STV_LOCKS' table updates could be shown.
    public enum TableLocksVisibility: Hashable, Sendable {
        case shown
        /// Serverless has no STV_LOCKS.
        case notOnServerless
        /// STV_LOCKS shows its rows only to superusers and users granted SELECT on it.
        case superuserOnly
        /// Reading it failed (what Redshift said).
        case failed(String)

        /// The sentence a tool shows in place of the list; empty when it's shown.
        public var note: String {
            switch self {
            case .shown: ""
            case .notOnServerless: "Amazon Redshift Serverless has no STV_LOCKS, so table updates can’t be listed. The locks come from SVV_TRANSACTIONS."
            case .superuserOnly: "Only a superuser, or a user granted SELECT on STV_LOCKS, can see the tables being updated, so they aren’t listed here."
            case .failed(let said): "STV_LOCKS couldn’t be read: " + said
            }
        }
    }

    /// One read of the locks.
    public struct Snapshot: Hashable, Sendable {
        public var deployment: RedshiftDeployment
        public var transactions: [Transaction]
        public var waits: [Wait]
        public var tableLocks: [TableLock]
        public var tableLocksVisibility: TableLocksVisibility
        public var viewer: RedshiftOpsViewer
        /// The session that read the lists, left out of them.
        public var readerSessionID: Int?
        public var readAt: Date
        public var problems: [String]

        public init(deployment: RedshiftDeployment, transactions: [Transaction] = [], waits: [Wait] = [], tableLocks: [TableLock] = [],
                    tableLocksVisibility: TableLocksVisibility = .shown, viewer: RedshiftOpsViewer = RedshiftOpsViewer(), readerSessionID: Int? = nil,
                    readAt: Date = Date(), problems: [String] = []) {
            self.deployment = deployment
            self.transactions = transactions
            self.waits = waits
            self.tableLocks = tableLocks
            self.tableLocksVisibility = tableLocksVisibility
            self.viewer = viewer
            self.readerSessionID = readerSessionID
            self.readAt = readAt
            self.problems = problems
        }

        /// The transactions may be only the signed-in user's own.
        public var transactionsMayBeOwnOnly: Bool {
            viewer.seesOnlyOwnRows(userIDs: [], userNames: transactions.map(\.owner))
        }

        /// The transactions holding locks that others wait for: the ones to look at first.
        public var blockingTransactions: [Transaction] {
            var seen = Set<String>()
            return waits.flatMap { $0.holders.filter { $0.confidence >= .likely }.map(\.transaction) }.filter { seen.insert($0.id).inserted }
        }
    }

    /// Reads the locks on one pooled connection to `database` (the session's default when it's empty), where the tables'
    /// names are looked up. Throws when SVV_TRANSACTIONS can't be read; anything else that fails is named in the
    /// snapshot's problems.
    public static func read(on session: any RelationalSession, deployment: RedshiftDeployment, viewer known: RedshiftOpsViewer? = nil,
                            in database: String = "") async throws -> Snapshot {
        try await session.withConnection(to: RedshiftOpsSQL.database(database, on: session)) { connection in
            try await read(on: connection, deployment: deployment, viewer: known)
        }
    }

    /// Reads the locks on `connection` (see `read(on:deployment:viewer:in:)`).
    public static func read(on connection: any RelationalConnection, deployment: RedshiftDeployment,
                            viewer known: RedshiftOpsViewer? = nil) async throws -> Snapshot {
        let reader = (connection as? any RedshiftConnection).map { Int($0.processID) }
        let viewer: RedshiftOpsViewer
        if let known {
            viewer = known
        } else {
            viewer = RedshiftOpsViewer.viewer(from: try await connection.query(RedshiftOpsViewer.sql))
        }
        var problems: [String] = []
        let rows = try await connection.query(transactionsSQL)

        var tableLocks: [TableLock] = []
        var visibility = TableLocksVisibility.notOnServerless
        if deployment == .provisioned {
            do {
                tableLocks = Self.tableLocks(from: try await connection.query(tableLocksSQL))
                visibility = tableLocks.isEmpty && !viewer.isSuperuser ? .superuserOnly : .shown
            } catch where RedshiftOpsSQL.isPermissionDenied(error) {
                visibility = .superuserOnly
            } catch {
                visibility = .failed(RedshiftOpsSQL.sentence(error))
            }
        }

        // Which sessions are running a statement. A transaction in a session running nothing was left open; that can be
        // told only for sessions whose statements the signed-in user can see.
        var busy: [Int: String] = [:]
        var busyKnown = true
        var seesOthersStatements = viewer.isSuperuser
        do {
            for row in RedshiftOpsRows(try await connection.query(busySessionsSQL)).all {
                guard let id = row.int("session_id"), id != reader else { continue }
                if busy[id] == nil { busy[id] = RedshiftOpsQueryText.decoded(row.text("query_text")) }
                if let user = row.int("user_id"), let mine = viewer.userID, user != mine { seesOthersStatements = true }
            }
        } catch {
            problems.append("The running statements couldn’t be read, so idle transactions can’t be told apart: " + RedshiftOpsSQL.sentence(error))
            busyKnown = false
        }

        var transactions = Self.transactions(from: rows, excluding: reader)
        let ids = transactions.flatMap { $0.locks.compactMap(\.tableID) } + tableLocks.map(\.tableID)
        var names: [Int64: String] = [:]
        if let sql = tableNamesSQL(ids) {
            do {
                names = tableNames(from: try await connection.query(sql))
            } catch {
                problems.append("The tables’ names couldn’t be read: " + RedshiftOpsSQL.sentence(error))
            }
        }
        transactions = transactions.map { transaction in
            var named = transaction
            named.locks = transaction.locks.map { lock in
                var lock = lock
                if let id = lock.tableID { lock.tableName = names[id] ?? "table \(id)" }
                return lock
            }
            if let text = busy[transaction.processID] {
                named.activity = .running(text)
            } else if busyKnown, seesOthersStatements || (!viewer.userName.isEmpty && transaction.owner == viewer.userName) {
                named.activity = .idle
            }
            return named
        }
        tableLocks = tableLocks.map { lock in
            var named = lock
            named.tableName = names[lock.tableID] ?? "table \(lock.tableID)"
            return named
        }
        return Snapshot(deployment: deployment, transactions: transactions, waits: waits(in: transactions), tableLocks: tableLocks,
                        tableLocksVisibility: visibility, viewer: viewer, readerSessionID: reader, readAt: Date(), problems: problems)
    }

    // MARK: Reading

    /// The transactions in a result of `transactionsSQL`: one per transaction and session, its locks in order.
    static func transactions(from result: RelationalResult, excluding reader: Int? = nil) -> [Transaction] {
        var order: [String] = []
        var byID: [String: Transaction] = [:]
        for row in RedshiftOpsRows(result).all {
            guard let xid = row.int64("xid"), let pid = row.int("pid"), pid != reader else { continue }
            let key = "\(xid)-\(pid)"
            if byID[key] == nil {
                order.append(key)
                byID[key] = Transaction(transactionID: xid, processID: pid, owner: row.name("txn_owner"), database: row.name("txn_db"),
                                        startTime: row.date("start_epoch"))
            }
            let relation = row.int64("relation")
            byID[key]?.locks.append(Lock(mode: row.name("lock_mode"), objectType: row.name("lockable_object_type").lowercased(),
                                         tableID: relation.flatMap { $0 > 0 ? $0 : nil }, isGranted: row.flag("granted") ?? true))
        }
        return order.compactMap { byID[$0] }
    }

    /// The table updates in a result of `tableLocksSQL`.
    static func tableLocks(from result: RelationalResult) -> [TableLock] {
        RedshiftOpsRows(result).all.compactMap { row in
            guard let id = row.int64("table_id") else { return nil }
            return TableLock(tableID: id, lastCommit: row.date("last_commit_epoch"), lastUpdate: row.date("last_update_epoch"),
                             ownerTransactionID: row.int64("lock_owner"), ownerProcessID: row.int("lock_owner_pid"),
                             ownerStart: row.date("owner_start_epoch"), ownerEnd: row.date("owner_end_epoch"), status: row.name("lock_status"))
        }
    }

    /// "schema.table" by number, from a result of `tableNamesSQL`.
    static func tableNames(from result: RelationalResult) -> [Int64: String] {
        var names: [Int64: String] = [:]
        for row in RedshiftOpsRows(result).all {
            guard let id = row.int64("oid") else { continue }
            let schema = row.name("nspname")
            let name = row.name("relname")
            names[id] = schema.isEmpty ? name : schema + "." + name
        }
        return names
    }

    // MARK: Who blocks whom

    /// The waits among `transactions`, each with the other sessions holding a lock on the same table.
    public static func waits(in transactions: [Transaction]) -> [Wait] {
        var waits: [Wait] = []
        for waiter in transactions {
            for wanted in waiter.locks where !wanted.isGranted {
                guard wanted.isTable, let table = wanted.tableID else {
                    waits.append(Wait(waiter: waiter, lock: wanted))
                    continue
                }
                var holders: [Holder] = []
                for other in transactions where other.processID != waiter.processID {
                    for held in other.locks where held.isGranted && held.isTable && held.tableID == table {
                        holders.append(Holder(transaction: other, mode: held.mode, confidence: confidence(wanted: wanted.mode, held: held.mode)))
                    }
                }
                // When the conflict table says none conflicts, every holder is all there is to go on.
                if holders.contains(where: { $0.confidence >= .likely }) {
                    holders.removeAll { $0.confidence == .possible }
                }
                holders.sort { lhs, rhs in
                    if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
                    return (lhs.transaction.startTime ?? .distantFuture) < (rhs.transaction.startTime ?? .distantFuture)
                }
                waits.append(Wait(waiter: waiter, lock: wanted, holders: holders))
            }
        }
        return waits
    }

    /// How sure it is that a lock held in mode `held` blocks one wanted in mode `wanted`.
    public static func confidence(wanted: String, held: String) -> Confidence {
        let wantedLevel = level(wanted)
        let heldLevel = level(held)
        if wantedLevel == 8 || heldLevel == 8 { return .certain }
        guard let wantedLevel, let heldLevel else { return .possible }
        return conflicts[wantedLevel]?.contains(heldLevel) == true ? .likely : .possible
    }

    /// The table-lock modes, weakest first, by the names Redshift reports.
    private static let levels = ["accesssharelock": 1, "rowsharelock": 2, "rowexclusivelock": 3, "shareupdateexclusivelock": 4, "sharelock": 5,
                                 "sharerowexclusivelock": 6, "exclusivelock": 7, "accessexclusivelock": 8]

    /// Which modes each mode conflicts with: the usual table-lock conflict table.
    private static let conflicts: [Int: Set<Int>] = [1: [8], 2: [7, 8], 3: [5, 6, 7, 8], 4: [4, 5, 6, 7, 8], 5: [3, 4, 6, 7, 8],
                                                     6: [3, 4, 5, 6, 7, 8], 7: [2, 3, 4, 5, 6, 7, 8], 8: [1, 2, 3, 4, 5, 6, 7, 8]]

    private static func level(_ mode: String) -> Int? {
        levels[mode.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "")]
    }

    /// A lock mode in words: "AccessExclusiveLock" is "Access Exclusive".
    public static func modeTitle(_ mode: String) -> String {
        var base = mode.trimmingCharacters(in: .whitespaces)
        if base.hasSuffix("Lock") { base.removeLast(4) }
        var words = ""
        for character in base {
            if character.isUppercase, !words.isEmpty { words.append(" ") }
            words.append(character)
        }
        return words
    }
}
