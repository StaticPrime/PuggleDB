import Foundation

/// MariaDB’s locks. It has no `performance_schema.data_locks` or `data_lock_waits`: InnoDB’s locks come from
/// `information_schema.INNODB_LOCKS` and `INNODB_LOCK_WAITS` (which list only the locks in a wait: the one waited for and
/// those in its way), with the connections from `INNODB_TRX`, all needing PROCESS. Metadata locks come from the
/// METADATA_LOCK_INFO plug-in’s table, which lists the held ones, when the plug-in is installed.
enum MariaDBInnoDB {
    typealias Admin = MySQLServerAdmin

    static func locks(limit: Int, session: any MySQLSession) async throws -> [MySQLDataLock] {
        let rows = try await Admin.rows(locksQuery(limit: limit), session: session, refusal: Admin.refusal("Reading locks", needs: "the PROCESS privilege"))
        return rows.map(lock(from:))
    }

    static func locksQuery(limit: Int) -> String {
        """
        SELECT l.lock_id AS lock_id, l.lock_trx_id AS trx_id, x.trx_mysql_thread_id AS process_id, l.lock_table AS lock_table, l.lock_index AS index_name,
        l.lock_type AS lock_type, l.lock_mode AS lock_mode, l.lock_data AS lock_data, x.trx_requested_lock_id = l.lock_id AS waiting
        FROM information_schema.INNODB_LOCKS l LEFT JOIN information_schema.INNODB_TRX x ON x.trx_id = l.lock_trx_id
        ORDER BY waiting DESC, l.lock_table, l.lock_trx_id LIMIT \(max(limit, 1))
        """
    }

    /// A lock from a row of `locksQuery` (or `MariaDBActivity.locksQuery`).
    static func lock(from row: Admin.Row) -> MySQLDataLock {
        let table = tableName(row.string("lock_table"))
        return MySQLDataLock(lockID: row.string("lock_id"), transactionID: row.string("trx_id"), processID: row.uint64("process_id"), database: table.database,
                             table: table.table, partition: table.partition, index: row.trimmed("index_name"), lockType: row.string("lock_type"),
                             lockMode: row.string("lock_mode"), isGranted: !row.flag("waiting"), lockData: row.text("lock_data"))
    }

    /// The database, table and partition in INNODB_LOCKS’ `lock_table`: `` `shop`.`orders` ``, with `` /* Partition `p1` */ ``
    /// after a partition’s.
    static func tableName(_ text: String) -> (database: String?, table: String?, partition: String?) {
        var names: [String] = []
        var current: String?
        var scalars = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar?
        while let scalar = pending ?? scalars.next() {
            pending = nil
            if var name = current {
                if scalar == "`" {
                    if let next = scalars.next() {
                        if next == "`" {
                            name.unicodeScalars.append(next)
                            current = name
                            continue
                        }
                        pending = next
                    }
                    names.append(name)
                    current = nil
                } else {
                    name.unicodeScalars.append(scalar)
                    current = name
                }
            } else if scalar == "`" {
                current = ""
            }
        }
        guard names.count >= 2 else { return (nil, text.isEmpty ? nil : text, nil) }
        return (names[0], names[1], names.count > 2 ? names[2] : nil)
    }

    static func lockWaits(session: any MySQLSession) async throws -> [MySQLLockWait] {
        let rows = try await Admin.rows(lockWaitsQuery(server: session.server), session: session,
                                        refusal: Admin.refusal("Reading lock waits", needs: "the PROCESS privilege"))
        return rows.map(lockWait(from:))
    }

    /// The waits with both sides’ connections, statements and lock modes, each row saying which server read it.
    static func lockWaitsQuery(server: MySQLServerInfo) -> String {
        """
        SELECT w.requesting_trx_id AS waiting_trx, w.blocking_trx_id AS blocking_trx, rx.trx_mysql_thread_id AS waiting_pid,
        bx.trx_mysql_thread_id AS blocking_pid, rl.lock_table AS lock_table, rl.lock_index AS index_name, rl.lock_type AS lock_type,
        rl.lock_mode AS waiting_mode, bl.lock_mode AS blocking_mode, rl.lock_data AS lock_data,
        COALESCE(rp.INFO, rx.trx_query) AS waiting_query, COALESCE(bp.INFO, bx.trx_query) AS blocking_query,
        UNIX_TIMESTAMP(rx.trx_wait_started) AS wait_started, \(MySQLServerActivity.identityColumns(server: server))
        FROM information_schema.INNODB_LOCK_WAITS w
        JOIN information_schema.INNODB_LOCKS rl ON rl.lock_id = w.requested_lock_id
        JOIN information_schema.INNODB_LOCKS bl ON bl.lock_id = w.blocking_lock_id
        LEFT JOIN information_schema.INNODB_TRX rx ON rx.trx_id = w.requesting_trx_id
        LEFT JOIN information_schema.INNODB_TRX bx ON bx.trx_id = w.blocking_trx_id
        LEFT JOIN information_schema.PROCESSLIST rp ON rp.ID = rx.trx_mysql_thread_id
        LEFT JOIN information_schema.PROCESSLIST bp ON bp.ID = bx.trx_mysql_thread_id
        ORDER BY rx.trx_wait_started
        """
    }

    // MARK: Deadlocks

    /// MariaDB’s heading for the lock a deadlocked transaction waits for: without the transaction’s number, which MySQL
    /// writes (“*** (1) WAITING FOR THIS LOCK TO BE GRANTED:”).
    static let waitHeading = "*** WAITING FOR THIS LOCK TO BE GRANTED"

    /// MariaDB’s heading for the locks in that wait’s way, which other transactions hold; MySQL lists what each transaction
    /// holds (“*** (1) HOLDS THE LOCK(S):”) instead.
    static let conflictHeading = "*** CONFLICTING WITH"

    /// Gives each lock under MariaDB’s “CONFLICTING WITH” to the transaction its `trx id` names, as one it holds.
    static func giveConflictingLocks(_ locks: [MySQLDeadlockLock], to transactions: inout [MySQLDeadlockTransaction]) {
        for lock in locks {
            guard let range = lock.description.range(of: " trx id ") else { continue }
            let owner = String(lock.description[range.upperBound...].prefix { $0 != " " })
            guard let index = transactions.firstIndex(where: { $0.transactionID == owner }), !transactions[index].holds.contains(lock) else { continue }
            transactions[index].holds.append(lock)
        }
    }

    static func lockWait(from row: Admin.Row) -> MySQLLockWait {
        let table = tableName(row.string("lock_table"))
        return MySQLLockWait(waitingProcessID: row.uint64("waiting_pid"), waitingTransactionID: row.string("waiting_trx"), waitingQuery: row.text("waiting_query"),
                             waitingLockMode: row.text("waiting_mode"), blockingProcessID: row.uint64("blocking_pid"),
                             blockingTransactionID: row.string("blocking_trx"), blockingQuery: row.text("blocking_query"),
                             blockingLockMode: row.text("blocking_mode"), database: table.database, table: table.table, index: row.trimmed("index_name"),
                             lockType: row.text("lock_type"), lockData: row.text("lock_data"), waitStarted: row.date("wait_started"),
                             server: MySQLServerActivity.listingServer(of: row))
    }

    // MARK: Metadata locks

    /// Whether the METADATA_LOCK_INFO plug-in is active.
    static let metadataLockPluginQuery = "SELECT PLUGIN_STATUS AS status FROM information_schema.PLUGINS WHERE PLUGIN_NAME = 'METADATA_LOCK_INFO'"

    static let metadataLocksQuery = """
        SELECT THREAD_ID AS process_id, LOCK_MODE AS lock_mode, LOCK_DURATION AS duration, LOCK_TYPE AS object_type, TABLE_SCHEMA AS db, TABLE_NAME AS name
        FROM information_schema.METADATA_LOCK_INFO WHERE THREAD_ID <> CONNECTION_ID()
        ORDER BY TABLE_SCHEMA, TABLE_NAME LIMIT 5000
        """

    /// The sentence for metadata locks without the plug-in.
    static func metadataLockRefusal(_ server: MySQLServerInfo) -> String {
        let installed = "MariaDB lists metadata locks only with its METADATA_LOCK_INFO plug-in, which isn’t installed on this "
        return server.isAmazonRDS ? installed + "instance."
            : installed + "server. INSTALL SONAME 'metadata_lock_info' adds it, for an account with INSERT on mysql.plugin."
    }

    static func metadataLocks(session: any MySQLSession) async throws -> [MySQLMetadataLock] {
        let status = try await Admin.rows(metadataLockPluginQuery, session: session).first?.string("status")
        try Admin.require(status?.uppercased() == "ACTIVE" ? nil : metadataLockRefusal(session.server))
        let rows = try await Admin.rows(metadataLocksQuery, session: session, refusal: Admin.refusal("Reading metadata locks", needs: "the PROCESS privilege"))
        return rows.map(metadataLock(from:))
    }

    /// A held metadata lock from a row of `metadataLocksQuery`, in the words MySQL’s list uses: `MDL_SHARED_WRITE` as
    /// SHARED_WRITE, “Table metadata lock” as TABLE.
    static func metadataLock(from row: Admin.Row) -> MySQLMetadataLock {
        func plain(_ text: String) -> String { text.hasPrefix("MDL_") ? String(text.dropFirst(4)) : text }
        let kind = row.string("object_type")
        let objectType: String
        switch kind.lowercased() {
        case "table metadata lock": objectType = "TABLE"
        case "schema metadata lock": objectType = "SCHEMA"
        case "stored function metadata lock": objectType = "FUNCTION"
        case "stored procedure metadata lock": objectType = "PROCEDURE"
        case "stored package body metadata lock": objectType = "PACKAGE BODY"
        case "trigger metadata lock": objectType = "TRIGGER"
        case "event metadata lock": objectType = "EVENT"
        case "global read lock": objectType = "GLOBAL"
        case "backup lock": objectType = "BACKUP LOCK"
        case "user lock": objectType = "USER LEVEL LOCK"
        default: objectType = kind.uppercased()
        }
        return MySQLMetadataLock(objectType: objectType, database: row.trimmed("db"), name: row.trimmed("name"), lockType: plain(row.string("lock_mode")),
                                 duration: plain(row.string("duration")), isGranted: true, processID: row.uint64("process_id"), threadID: nil)
    }
}
