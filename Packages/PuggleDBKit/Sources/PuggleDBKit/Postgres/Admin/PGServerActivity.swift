import Foundation

/// Server Activity: the server's processes, stopping one, and the locks they hold and wait for.
enum PGServerActivity {
    /// Every process but the one answering. Those running a statement come first, from the one that started longest
    /// ago (a transaction left open counts from its start), then idle connections, then background processes. Only a
    /// process waiting for a lock can be blocked, so only those ask `pg_blocking_pids`, which briefly holds the lock
    /// manager.
    static let activityQuery = """
        SELECT a.pid, a.datname, a.usename, a.application_name, pg_catalog.host(a.client_addr) AS client_addr, a.client_port,
               a.state, a.query, a.backend_type, extract(epoch FROM a.backend_start) AS backend_start,
               extract(epoch FROM a.xact_start) AS xact_start, extract(epoch FROM a.query_start) AS query_start,
               a.wait_event_type, a.wait_event,
               CASE WHEN a.wait_event_type = 'Lock' THEN pg_catalog.to_json(pg_catalog.pg_blocking_pids(a.pid)) END AS blocked_by
        FROM pg_catalog.pg_stat_activity a
        WHERE a.pid <> pg_catalog.pg_backend_pid()
        ORDER BY CASE WHEN a.state IN ('active', 'fastpath function call') THEN a.query_start
                      WHEN a.state LIKE 'idle in transaction%' THEN a.xact_start END NULLS LAST,
                 a.state IS NULL, a.backend_start, a.pid
        """

    static func activity(session: any PostgresSession) async throws -> [PGActivity] {
        let result = try await session.query(activityQuery, in: session.profile.initialDatabase)
        return try PGNamedRows(result).all.map(activity(from:))
    }

    static func activity(from row: PGNamedRow) throws -> PGActivity {
        let processID = try row.required("pid")
        guard let pid = Int32(processID) else { throw DatabaseError.invalidReply(InvalidReplyError(field: "pid")) }
        return PGActivity(
            processID: pid,
            database: row.text("datname"),
            user: row.text("usename"),
            application: row.text("application_name") ?? "",
            clientAddress: clientAddress(row.text("client_addr"), port: row.int("client_port")),
            state: row.text("state"),
            query: row.text("query") ?? "",
            backendType: row.text("backend_type") ?? "",
            backendStart: row.date("backend_start"),
            transactionStart: row.date("xact_start"),
            queryStart: row.date("query_start"),
            waitEvent: waitEvent(type: row.text("wait_event_type"), event: row.text("wait_event")),
            blockedBy: row.processIDs("blocked_by")
        )
    }

    /// "192.0.2.7:52144", "[2001:db8::7]:52144"; nil without an address (a local socket, a background process).
    static func clientAddress(_ address: String?, port: Int?) -> String? {
        guard let address, !address.isEmpty else { return nil }
        let host = address.contains(":") ? "[\(address)]" : address
        guard let port, port > 0 else { return address }
        return "\(host):\(port)"
    }

    /// "Lock: relation", "IO: DataFileRead"; the event alone when it has no type.
    static func waitEvent(type: String?, event: String?) -> String? {
        guard let event, !event.isEmpty else { return nil }
        guard let type, !type.isEmpty else { return event }
        return "\(type): \(event)"
    }

    // MARK: Stopping

    static func stop(_ processID: Int32, terminating: Bool, session: any PostgresSession) async throws -> Bool {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        let function = terminating ? "pg_terminate_backend" : "pg_cancel_backend"
        let result = try await session.query("SELECT pg_catalog.\(function)($1) AS stopped", parameters: [String(processID)],
                                             in: session.profile.initialDatabase)
        return PGNamedRows(result).all.first?.flag("stopped") ?? false
    }

    // MARK: Locks

    /// Every lock but those of the process answering, the waiting ones first. Relations are named from the catalog
    /// of the database the query runs in, which also has the shared catalogs (`database` 0); `oid` is for naming the
    /// rest.
    static let locksQuery = """
        SELECT l.pid, l.locktype, l.mode, l.granted, l.relation::int8 AS oid, d.datname, n.nspname, c.relname
        FROM pg_catalog.pg_locks l
        LEFT JOIN pg_catalog.pg_database d ON d.oid = l.database
        LEFT JOIN pg_catalog.pg_class c ON c.oid = l.relation
             AND l.database IN (0, (SELECT oid FROM pg_catalog.pg_database WHERE datname = pg_catalog.current_database()))
        LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE l.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
        ORDER BY l.granted, l.pid, l.locktype, n.nspname, c.relname, l.mode
        """

    /// The names of relations by OID, for locks in another database: run there.
    static let relationNamesQuery = """
        SELECT c.oid::int8 AS oid, n.nspname, c.relname
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE c.oid = ANY ($1::oid[])
        """

    static func locks(session: any PostgresSession) async throws -> [PGLock] {
        let initialDatabase = session.profile.initialDatabase
        let rows = PGNamedRows(try await session.query(locksQuery, in: initialDatabase)).all
        // By database name, scalar by scalar: two databases whose names differ only in how an accent is written are two.
        var elsewhere: [ScalarName: Set<Int64>] = [:]
        for row in rows where row.text("relname") == nil {
            guard let oid = row.int64("oid"), let database = row.text("datname"), !ScalarName.same(database, initialDatabase) else { continue }
            elsewhere[ScalarName(database), default: []].insert(oid)
        }
        var names: [ScalarName: [Int64: String]] = [:]
        for (database, oids) in elsewhere {
            names[database] = await relationNames(oids, in: database.text, session: session)
        }
        var seen: Set<PGLock.ID> = []
        var locks: [PGLock] = []
        for row in rows {
            let lock = try lock(from: row, names: names)
            if seen.insert(lock.id).inserted { locks.append(lock) }
        }
        return locks
    }

    /// Relation names in `database`, by OID; none when the database can't be read (no CONNECT privilege, or it
    /// doesn't allow connections), so its locks show OIDs.
    static func relationNames(_ oids: Set<Int64>, in database: String, session: any PostgresSession) async -> [Int64: String] {
        let list = "{" + oids.sorted().map(String.init).joined(separator: ",") + "}"
        guard let result = try? await session.query(relationNamesQuery, parameters: [list], in: database) else { return [:] }
        var names: [Int64: String] = [:]
        for row in PGNamedRows(result).all {
            guard let oid = row.int64("oid"), let schema = row.text("nspname"), let name = row.text("relname") else { continue }
            names[oid] = PostgresSQL.quoteIdentifier(schema) + "." + PostgresSQL.quoteIdentifier(name)
        }
        return names
    }

    /// A `locksQuery` row. A relation whose name can't be read is its OID, as `regclass` writes one it can't find; a
    /// prepared transaction's lock, which no process holds, is process 0.
    static func lock(from row: PGNamedRow, names: [ScalarName: [Int64: String]]) throws -> PGLock {
        let pid = row.text("pid").flatMap { Int32($0) } ?? 0
        var relation: String?
        if let schema = row.text("nspname"), let name = row.text("relname") {
            relation = PostgresSQL.quoteIdentifier(schema) + "." + PostgresSQL.quoteIdentifier(name)
        } else if let oid = row.int64("oid") {
            relation = row.text("datname").flatMap { names[ScalarName($0)]?[oid] } ?? String(oid)
        }
        return PGLock(processID: pid, lockType: try row.required("locktype"), mode: try row.required("mode"), isGranted: row.flag("granted"),
                      relation: relation, database: row.text("datname"))
    }
}
