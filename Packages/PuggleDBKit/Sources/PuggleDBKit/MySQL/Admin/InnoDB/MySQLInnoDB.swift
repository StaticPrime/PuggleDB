import Foundation

/// InnoDB: its status report (`SHOW ENGINE INNODB STATUS`, read into sections with the latest deadlock), the locks it
/// holds and the waits between connections (`performance_schema.data_locks` and `data_lock_waits`), metadata locks, and
/// open transactions. Everything works on MySQL 8.0 and 8.4 and on Amazon Aurora MySQL 3 and 8.4; the status needs
/// PROCESS (Aurora’s master user has it), and the lock tables need the Performance Schema.
public enum MySQLInnoDB {
    typealias Admin = MySQLServerAdmin

    // MARK: Status

    /// InnoDB’s status report, read into its sections, the latest deadlock and its main numbers.
    public static func status(session: any MySQLSession) async throws -> MySQLInnoDBStatus {
        let rows = try await Admin.rows("SHOW ENGINE INNODB STATUS", session: session,
                                        refusal: Admin.refusal("Reading InnoDB’s status", needs: "the PROCESS privilege"))
        return parse(rows.first?.text("Status") ?? "")
    }

    /// InnoDB’s status read from its text: sections by their dashed headings, the latest deadlock with each transaction,
    /// its statement and its locks, and the numbers of the transactions, buffer pool, log and row operations sections.
    /// Parts a server leaves out (Amazon Aurora has no LOG numbers) are nil.
    public static func parse(_ text: String) -> MySQLInnoDBStatus {
        let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var status = MySQLInnoDBStatus(text: text)
        var sections: [MySQLInnoDBStatusSection] = []
        var title: String?
        var body: [String] = []
        func isRule(_ line: String) -> Bool {
            line.count >= 3 && line.allSatisfy { $0 == "-" || $0 == "=" }
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if isRule(line), index + 2 < lines.count, isRule(lines[index + 2]), !lines[index + 1].isEmpty, !isRule(lines[index + 1]) {
                let heading = lines[index + 1].trimmingCharacters(in: .whitespaces)
                if let title { sections.append(MySQLInnoDBStatusSection(title: title, body: body.joined(separator: "\n").trimmingCharacters(in: .newlines))) }
                if heading.hasPrefix("END OF INNODB MONITOR OUTPUT") {
                    title = nil
                } else if heading.contains("INNODB MONITOR OUTPUT") {
                    status.header = heading
                    title = nil
                } else {
                    title = heading
                }
                body = []
                index += 3
                continue
            }
            if title == nil, line.hasPrefix("Per second averages calculated from the last") {
                status.averagingSeconds = firstNumber(in: line).map { Int($0) }
            } else if title != nil {
                body.append(line)
            }
            index += 1
        }
        if let title { sections.append(MySQLInnoDBStatusSection(title: title, body: body.joined(separator: "\n").trimmingCharacters(in: .newlines))) }
        status.sections = sections

        if let deadlock = status.section("LATEST DETECTED DEADLOCK") { status.latestDeadlock = parseDeadlock(deadlock.body) }
        status.latestForeignKeyError = status.section("LATEST FOREIGN KEY ERROR")?.body
        if let transactions = status.section("TRANSACTIONS")?.body {
            for line in transactions.components(separatedBy: "\n") {
                if line.hasPrefix("History list length") { status.historyListLength = firstNumber(in: line).map { Int($0) } }
                if line.hasPrefix("---TRANSACTION"), line.contains(", ACTIVE") { status.activeTransactions += 1 }
            }
        }
        if let buffer = status.section("BUFFER POOL AND MEMORY")?.body {
            for line in buffer.components(separatedBy: "\n") {
                if line.hasPrefix("Buffer pool size ") { status.bufferPoolPages = firstNumber(in: line).map { Int($0) } }
                if line.hasPrefix("Free buffers") { status.freeBuffers = firstNumber(in: line).map { Int($0) } }
                if line.hasPrefix("Database pages") { status.databasePages = firstNumber(in: line).map { Int($0) } }
                if line.hasPrefix("Modified db pages") { status.modifiedPages = firstNumber(in: line).map { Int($0) } }
                if line.hasPrefix("Buffer pool hit rate"), let rate = firstNumber(in: line) { status.bufferPoolHitRate = rate / 10 }
            }
        }
        if let rows = status.section("ROW OPERATIONS")?.body {
            for line in rows.components(separatedBy: "\n") {
                if line.contains("queries inside InnoDB") {
                    let numbers = allNumbers(in: line)
                    status.queriesInsideInnoDB = numbers.first.map { Int($0) }
                    status.queriesInQueue = numbers.count > 1 ? Int(numbers[1]) : nil
                }
                if line.contains("read views open inside InnoDB") { status.readViewsOpen = firstNumber(in: line).map { Int($0) } }
                if line.contains("inserts/s"), line.contains("reads/s") {
                    let numbers = allNumbers(in: line)
                    if numbers.count >= 4 {
                        status.insertsPerSecond = numbers[0]
                        status.updatesPerSecond = numbers[1]
                        status.deletesPerSecond = numbers[2]
                        status.readsPerSecond = numbers[3]
                    }
                }
            }
        }
        if let log = status.section("LOG")?.body {
            for line in log.components(separatedBy: "\n") {
                if line.hasPrefix("Log sequence number") { status.logSequenceNumber = firstWholeNumber(in: line) }
                if line.hasPrefix("Last checkpoint at") { status.lastCheckpoint = firstWholeNumber(in: line) }
            }
        }
        return status
    }

    /// The latest deadlock from its section: the time line, each transaction (`*** (n) TRANSACTION:`) with its facts,
    /// statement and locks, and the transaction rolled back.
    static func parseDeadlock(_ body: String) -> MySQLInnoDBDeadlock? {
        let lines = body.components(separatedBy: "\n")
        guard lines.contains(where: { $0.hasPrefix("*** (") }) else { return nil }
        var deadlock = MySQLInnoDBDeadlock(text: body)
        deadlock.timeText = lines.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("***") }?.trimmingCharacters(in: .whitespaces)
        enum Part { case facts, query, holds, waits, conflicts, none }
        var current: MySQLDeadlockTransaction?
        var part = Part.none
        var queryLines: [String] = []
        var conflicting: [MySQLDeadlockLock] = []
        func finish() {
            guard var transaction = current else { return }
            let query = queryLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if transaction.query == nil, !query.isEmpty { transaction.query = query }
            if let index = deadlock.transactions.firstIndex(where: { $0.number == transaction.number }) {
                deadlock.transactions[index] = transaction
            } else {
                deadlock.transactions.append(transaction)
            }
            current = nil
            queryLines = []
        }
        func transaction(numbered number: Int) -> MySQLDeadlockTransaction {
            deadlock.transactions.first { $0.number == number } ?? MySQLDeadlockTransaction(number: number)
        }
        for line in lines {
            if line.hasPrefix("*** WE ROLL BACK TRANSACTION") {
                finish()
                deadlock.rolledBackTransaction = firstNumber(in: line).map { Int($0) }
                part = .none
                continue
            }
            if line.hasPrefix("*** ("), let close = line.firstIndex(of: ")"), let number = Int(line[line.index(line.startIndex, offsetBy: 5)..<close]) {
                let rest = line[line.index(after: close)...].uppercased()
                if current?.number != number { finish() }
                current = current ?? transaction(numbered: number)
                if rest.contains("TRANSACTION:") {
                    part = .facts
                } else if rest.contains("HOLDS THE LOCK") {
                    if part == .query || part == .facts { flushQuery(&current, &queryLines) }
                    part = .holds
                } else if rest.contains("WAITING FOR THIS LOCK") {
                    if part == .query || part == .facts { flushQuery(&current, &queryLines) }
                    part = .waits
                }
                continue
            }
            if line.hasPrefix(MariaDBInnoDB.waitHeading) || line.hasPrefix(MariaDBInnoDB.conflictHeading), current != nil {
                if part == .query || part == .facts { flushQuery(&current, &queryLines) }
                part = line.hasPrefix(MariaDBInnoDB.waitHeading) ? .waits : .conflicts
                continue
            }
            guard current != nil else { continue }
            switch part {
            case .facts, .query:
                if part == .facts, readFact(line, into: &current) { continue }
                if line.hasPrefix("RECORD LOCKS") || line.hasPrefix("TABLE LOCK") { continue }
                part = .query
                queryLines.append(line)
            case .holds, .waits, .conflicts:
                guard line.hasPrefix("RECORD LOCKS") || line.hasPrefix("TABLE LOCK") else { continue }
                let lock = parseLock(line)
                if part == .conflicts {
                    conflicting.append(lock)
                } else if part == .holds {
                    current?.holds.append(lock)
                } else {
                    current?.waitsFor.append(lock)
                }
            case .none:
                break
            }
        }
        finish()
        MariaDBInnoDB.giveConflictingLocks(conflicting, to: &deadlock.transactions)
        deadlock.transactions.sort { $0.number < $1.number }
        return deadlock
    }

    /// Moves the gathered statement lines into the transaction.
    private static func flushQuery(_ transaction: inout MySQLDeadlockTransaction?, _ lines: inout [String]) {
        let query = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty, transaction?.query == nil { transaction?.query = query }
        lines = []
    }

    /// Reads one of a deadlocked transaction’s fact lines; false when the line isn’t one (so it’s the statement).
    private static func readFact(_ line: String, into transaction: inout MySQLDeadlockTransaction?) -> Bool {
        if line.hasPrefix("TRANSACTION ") {
            // TRANSACTION 1234, ACTIVE 5 sec starting index read
            let parts = line.dropFirst("TRANSACTION ".count).components(separatedBy: ",")
            transaction?.transactionID = parts.first?.trimmingCharacters(in: .whitespaces)
            if parts.count > 1 {
                let rest = parts.dropFirst().joined(separator: ",").trimmingCharacters(in: .whitespaces)
                transaction?.activeSeconds = firstNumber(in: rest).map { Int($0) }
                if let range = rest.range(of: " sec") {
                    let state = rest[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    transaction?.state = state.isEmpty ? nil : state
                }
            }
            return true
        }
        if line.hasPrefix("mysql tables in use") {
            let numbers = allNumbers(in: line)
            transaction?.tablesInUse = numbers.first.map { Int($0) }
            transaction?.tablesLocked = numbers.count > 1 ? Int(numbers[1]) : nil
            return true
        }
        if line.contains("lock struct(s)") {
            // LOCK WAIT 2 lock struct(s), heap size 1128, 1 row lock(s), undo log entries 1
            for part in line.components(separatedBy: ",") {
                if part.contains("lock struct(s)") { transaction?.lockStructs = firstNumber(in: part).map { Int($0) } }
                if part.contains("row lock(s)") { transaction?.rowLocks = firstNumber(in: part).map { Int($0) } }
                if part.contains("undo log entries") { transaction?.undoLogEntries = firstNumber(in: part).map { Int($0) } }
            }
            return true
        }
        if line.hasPrefix("MySQL thread id") || line.hasPrefix("MariaDB thread id") {
            // MySQL thread id 8, OS thread handle 1407, query id 100 172.17.0.1 admin updating (MariaDB says “MariaDB thread id”)
            transaction?.processID = firstWholeNumber(in: line)
            if let range = line.range(of: "query id ") {
                let words = line[range.upperBound...].split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                if words.count > 1 { transaction?.host = words[1] }
                if words.count > 2 { transaction?.user = words[2] }
                if words.count > 3, transaction?.state == nil { transaction?.state = words[3...].joined(separator: " ") }
            }
            return true
        }
        return line.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A lock line: “RECORD LOCKS space id 2 page no 4 n bits 72 index PRIMARY of table `shop`.`t` trx id 1234
    /// lock_mode X locks rec but not gap waiting”, or “TABLE LOCK table `shop`.`t` trx id 1234 lock mode IX”.
    static func parseLock(_ line: String) -> MySQLDeadlockLock {
        let isRecord = line.hasPrefix("RECORD LOCKS")
        var lock = MySQLDeadlockLock(description: line, isRecordLock: isRecord)
        if let range = line.range(of: "table `") {
            let rest = line[range.lowerBound...].dropFirst("table ".count)
            var name = ""
            var inQuotes = false
            for character in rest {
                if character == "`" {
                    inQuotes.toggle()
                    continue
                }
                if !inQuotes, character == " " { break }
                name.append(character)
            }
            lock.table = name
        }
        if isRecord, let range = line.range(of: " index ") {
            let rest = line[range.upperBound...]
            let name = rest.prefix { $0 != " " }
            lock.index = String(name).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        }
        if let range = line.range(of: "lock_mode ") ?? line.range(of: "lock mode ") {
            lock.mode = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return lock
    }

    private static func firstNumber(in text: some StringProtocol) -> Double? {
        allNumbers(in: text).first
    }

    /// The numbers in a line, in order (`12.50`, `1000`).
    private static func allNumbers(in text: some StringProtocol) -> [Double] {
        var numbers: [Double] = []
        var current = ""
        for character in text {
            if character.isASCII, character.isNumber || (character == "." && !current.isEmpty) {
                current.append(character)
            } else {
                if let value = Double(current.hasSuffix(".") ? String(current.dropLast()) : current) { numbers.append(value) }
                current = ""
            }
        }
        if let value = Double(current.hasSuffix(".") ? String(current.dropLast()) : current) { numbers.append(value) }
        return numbers
    }

    /// The first run of digits in a line, exactly (log sequence numbers can pass 2⁵³).
    private static func firstWholeNumber(in text: some StringProtocol) -> UInt64? {
        var digits = ""
        for character in text {
            if character.isASCII, character.isNumber {
                digits.append(character)
            } else if !digits.isEmpty {
                break
            }
        }
        return UInt64(digits)
    }

    // MARK: Locks

    /// InnoDB’s locks, the waited-for first, at most `limit` rows (a busy server can hold millions of row locks).
    public static func locks(limit: Int = 5_000, session: any MySQLSession) async throws -> [MySQLDataLock] {
        if session.server.isMariaDB { return try await MariaDBInnoDB.locks(limit: limit, session: session) }
        try Admin.require(Admin.performanceSchemaRefusal("locks", server: session.server))
        let sql = """
            SELECT l.ENGINE_LOCK_ID AS lock_id, l.ENGINE_TRANSACTION_ID AS trx_id, t.PROCESSLIST_ID AS process_id, l.THREAD_ID AS thread_id,
            l.OBJECT_SCHEMA AS db, l.OBJECT_NAME AS table_name, l.PARTITION_NAME AS partition_name, l.INDEX_NAME AS index_name,
            l.LOCK_TYPE AS lock_type, l.LOCK_MODE AS lock_mode, l.LOCK_STATUS AS lock_status, l.LOCK_DATA AS lock_data
            FROM performance_schema.data_locks l LEFT JOIN performance_schema.threads t ON t.THREAD_ID = l.THREAD_ID
            ORDER BY l.LOCK_STATUS = 'GRANTED', l.OBJECT_SCHEMA, l.OBJECT_NAME, l.ENGINE_TRANSACTION_ID LIMIT \(max(limit, 1))
            """
        let rows = try await Admin.rows(sql, session: session, refusal: Admin.refusal("Reading locks", needs: "SELECT on performance_schema"))
        return rows.map(lock(from:))
    }

    /// A lock from a row of `locks`.
    static func lock(from row: Admin.Row) -> MySQLDataLock {
        MySQLDataLock(lockID: row.string("lock_id"), transactionID: row.string("trx_id"), processID: row.uint64("process_id"), threadID: row.uint64("thread_id"),
                      database: row.text("db"), table: row.text("table_name"), partition: row.text("partition_name"), index: row.text("index_name"),
                      lockType: row.string("lock_type"), lockMode: row.string("lock_mode"), isGranted: row.string("lock_status") == "GRANTED",
                      lockData: row.text("lock_data"))
    }

    /// Every connection waiting for a lock and the one holding it, with both statements, the longest wait first.
    public static func lockWaits(session: any MySQLSession) async throws -> [MySQLLockWait] {
        if session.server.isMariaDB { return try await MariaDBInnoDB.lockWaits(session: session) }
        try Admin.require(Admin.performanceSchemaRefusal("lock waits", server: session.server))
        let rows = try await Admin.rows(lockWaitsQuery(server: session.server), session: session,
                                        refusal: Admin.refusal("Reading lock waits", needs: "SELECT on performance_schema and the PROCESS privilege"))
        return rows.map(lockWait(from:))
    }

    /// The waits with both sides’ connections, statements and lock modes, each saying which server read it
    /// (`MySQLServerActivity.identityColumns`). The statements come from the threads themselves, which are always
    /// current; `INNODB_TRX` (for when the wait began) is a copy InnoDB refreshes only when no one has read it for a tenth
    /// of a second, so it can lag behind while something polls it.
    static func lockWaitsQuery(server: MySQLServerInfo) -> String {
        """
        SELECT w.REQUESTING_ENGINE_TRANSACTION_ID AS waiting_trx, w.BLOCKING_ENGINE_TRANSACTION_ID AS blocking_trx,
        rt.PROCESSLIST_ID AS waiting_pid, bt.PROCESSLIST_ID AS blocking_pid, rl.OBJECT_SCHEMA AS db, rl.OBJECT_NAME AS table_name,
        rl.INDEX_NAME AS index_name, rl.LOCK_TYPE AS lock_type, rl.LOCK_MODE AS waiting_mode, bl.LOCK_MODE AS blocking_mode, rl.LOCK_DATA AS lock_data,
        COALESCE(rt.PROCESSLIST_INFO, rx.trx_query) AS waiting_query, COALESCE(bt.PROCESSLIST_INFO, bx.trx_query) AS blocking_query,
        UNIX_TIMESTAMP(rx.trx_wait_started) AS wait_started, \(MySQLServerActivity.identityColumns(server: server))
        FROM performance_schema.data_lock_waits w
        JOIN performance_schema.data_locks rl ON rl.ENGINE_LOCK_ID = w.REQUESTING_ENGINE_LOCK_ID
        JOIN performance_schema.data_locks bl ON bl.ENGINE_LOCK_ID = w.BLOCKING_ENGINE_LOCK_ID
        LEFT JOIN performance_schema.threads rt ON rt.THREAD_ID = w.REQUESTING_THREAD_ID
        LEFT JOIN performance_schema.threads bt ON bt.THREAD_ID = w.BLOCKING_THREAD_ID
        LEFT JOIN information_schema.INNODB_TRX rx ON rx.trx_id = w.REQUESTING_ENGINE_TRANSACTION_ID
        LEFT JOIN information_schema.INNODB_TRX bx ON bx.trx_id = w.BLOCKING_ENGINE_TRANSACTION_ID
        ORDER BY rx.trx_wait_started
        """
    }

    /// A wait from a row of `lockWaitsQuery`.
    static func lockWait(from row: Admin.Row) -> MySQLLockWait {
        MySQLLockWait(waitingProcessID: row.uint64("waiting_pid"), waitingTransactionID: row.string("waiting_trx"), waitingQuery: row.text("waiting_query"),
                      waitingLockMode: row.text("waiting_mode"), blockingProcessID: row.uint64("blocking_pid"), blockingTransactionID: row.string("blocking_trx"),
                      blockingQuery: row.text("blocking_query"), blockingLockMode: row.text("blocking_mode"), database: row.text("db"),
                      table: row.text("table_name"), index: row.text("index_name"), lockType: row.text("lock_type"), lockData: row.text("lock_data"),
                      waitStarted: row.date("wait_started"), server: MySQLServerActivity.listingServer(of: row))
    }

    /// Metadata locks on tables, schemas and routines (not the server’s own internal ones), the pending first: what a
    /// waiting ALTER TABLE is waiting for. Needs the metadata lock instrument, which MySQL 8 turns on by default.
    public static func metadataLocks(session: any MySQLSession) async throws -> [MySQLMetadataLock] {
        if session.server.isMariaDB { return try await MariaDBInnoDB.metadataLocks(session: session) }
        try Admin.require(Admin.performanceSchemaRefusal("metadata locks", server: session.server))
        let sql = """
            SELECT m.OBJECT_TYPE AS object_type, m.OBJECT_SCHEMA AS db, m.OBJECT_NAME AS name, m.LOCK_TYPE AS lock_type, m.LOCK_DURATION AS duration,
            m.LOCK_STATUS AS lock_status, t.PROCESSLIST_ID AS process_id, m.OWNER_THREAD_ID AS thread_id
            FROM performance_schema.metadata_locks m LEFT JOIN performance_schema.threads t ON t.THREAD_ID = m.OWNER_THREAD_ID
            WHERE m.OBJECT_TYPE IN ('TABLE', 'SCHEMA', 'FUNCTION', 'PROCEDURE', 'TRIGGER', 'EVENT', 'GLOBAL', 'BACKUP LOCK', 'TABLESPACE')
            AND (m.OBJECT_SCHEMA IS NULL OR m.OBJECT_SCHEMA NOT IN ('performance_schema'))
            AND m.OWNER_THREAD_ID <> PS_CURRENT_THREAD_ID()
            ORDER BY m.LOCK_STATUS = 'GRANTED', m.OBJECT_SCHEMA, m.OBJECT_NAME
            LIMIT 5000
            """
        let rows = try await Admin.rows(session.server.isAtLeast(8, 0, 16) ? sql : sql.replacingOccurrences(of: "\nAND m.OWNER_THREAD_ID <> PS_CURRENT_THREAD_ID()", with: ""),
                                        session: session, refusal: Admin.refusal("Reading metadata locks", needs: "SELECT on performance_schema"))
        return rows.map { row in
            MySQLMetadataLock(objectType: row.string("object_type"), database: row.text("db"), name: row.text("name"), lockType: row.string("lock_type"),
                              duration: row.string("duration"), isGranted: row.string("lock_status") == "GRANTED", processID: row.uint64("process_id"),
                              threadID: row.uint64("thread_id"))
        }
    }

    // MARK: Transactions

    /// InnoDB’s open transactions (`information_schema.INNODB_TRX`), the oldest first: long-running ones hold back
    /// purging and keep locks. InnoDB refreshes this view only when no one has read it for a tenth of a second, so it
    /// can lag a moment behind (longer while something polls it faster than that).
    public static func transactions(session: any MySQLSession) async throws -> [MySQLTransactionInfo] {
        let rows = try await Admin.rows(transactionsQuery(where: nil), session: session,
                                        refusal: Admin.refusal("Reading InnoDB’s transactions", needs: "the PROCESS privilege"))
        return rows.map(transaction(from:))
    }

    /// INNODB_TRX’s columns, for all transactions or those matching a condition, each row ending with `columns` when
    /// given.
    static func transactionsQuery(where condition: String?, adding columns: String? = nil) -> String {
        """
        SELECT trx_id, trx_mysql_thread_id, trx_state, UNIX_TIMESTAMP(trx_started) AS started, UNIX_TIMESTAMP(trx_wait_started) AS wait_started,
        trx_isolation_level, trx_rows_locked, trx_rows_modified, trx_tables_locked, trx_query\(columns.map { ", " + $0 } ?? "")
        FROM information_schema.INNODB_TRX\(condition.map { " WHERE " + $0 } ?? "") ORDER BY trx_started
        """
    }

    /// A transaction from a row of `transactionsQuery`.
    static func transaction(from row: Admin.Row) -> MySQLTransactionInfo {
        MySQLTransactionInfo(id: row.string("trx_id"), processID: row.uint64("trx_mysql_thread_id"), state: row.string("trx_state"), started: row.date("started"),
                             waitStarted: row.date("wait_started"), isolationLevel: row.text("trx_isolation_level"), rowsLocked: row.int("trx_rows_locked"),
                             rowsModified: row.int("trx_rows_modified"), tablesLocked: row.int("trx_tables_locked"), query: row.text("trx_query"))
    }
}
