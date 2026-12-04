import Foundation

// MARK: Roles and privileges

/// A role (`pg_roles`): a user when it can log in, a group otherwise.
public struct PGRole: Hashable, Sendable, Identifiable {
    /// The name as it's written. It's held by its scalars (`id`), so two roles are equal only when their names are the
    /// same scalar by scalar: a role whose name is retyped only in how an accent is written is a changed role, which
    /// what shows it sees.
    public var name: String {
        get { id.text }
        set { id = ScalarName(newValue) }
    }
    public var oid: UInt32
    public var canLogin: Bool
    public var isSuperuser: Bool
    public var canCreateDatabases: Bool
    public var canCreateRoles: Bool
    public var inherits: Bool
    public var canReplicate: Bool
    public var bypassesRowSecurity: Bool
    /// -1 for no limit.
    public var connectionLimit: Int
    public var validUntil: Date?
    /// The roles it's a member of, as their names are written. They're held by their scalars (`groups`), so two roles are
    /// equal only when they're members of the same groups scalar by scalar: one moved from a group to another whose name
    /// differs from it only in how an accent is written (two roles) is a changed role, which what shows it sees.
    public var memberOf: [String] {
        get { groups.map(\.text) }
        set { groups = newValue.map(ScalarName.init) }
    }
    /// The groups it's a member of, by their names' scalars.
    private var groups: [ScalarName]
    public var comment: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public private(set) var id: ScalarName

    public init(name: String, oid: UInt32 = 0, canLogin: Bool = false, isSuperuser: Bool = false, canCreateDatabases: Bool = false,
                canCreateRoles: Bool = false, inherits: Bool = true, canReplicate: Bool = false, bypassesRowSecurity: Bool = false,
                connectionLimit: Int = -1, validUntil: Date? = nil, memberOf: [String] = [], comment: String? = nil) {
        id = ScalarName(name)
        self.oid = oid
        self.canLogin = canLogin
        self.isSuperuser = isSuperuser
        self.canCreateDatabases = canCreateDatabases
        self.canCreateRoles = canCreateRoles
        self.inherits = inherits
        self.canReplicate = canReplicate
        self.bypassesRowSecurity = bypassesRowSecurity
        self.connectionLimit = connectionLimit
        self.validUntil = validUntil
        groups = memberOf.map(ScalarName.init)
        self.comment = comment
    }

    /// The built-in roles (`pg_read_all_data`, `pg_monitor`…), which the roles list keeps apart.
    public var isPredefined: Bool { name.hasPrefix("pg_") }
}

/// A privilege granted on an object, from its access control list.
public struct PGGrant: Hashable, Sendable, Identifiable {
    /// The role, or "PUBLIC".
    public var grantee: String
    /// "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN", "USAGE", "CREATE",
    /// "CONNECT", "TEMPORARY", "EXECUTE".
    public var privilege: String
    public var isGrantable: Bool
    public var grantor: String

    /// The grantee by its scalars, and the privilege: two grantees whose names differ only in how an accent is written
    /// are two rows.
    public var id: ScalarName { ScalarName(grantee + "/" + privilege) }

    public init(grantee: String, privilege: String, isGrantable: Bool = false, grantor: String = "") {
        self.grantee = grantee
        self.privilege = privilege
        self.isGrantable = isGrantable
        self.grantor = grantor
    }
}

/// Roles and privileges: what the server has, read on the session's pooled connections, and the statements that
/// change it, for the caller to run. Each works on PostgreSQL 12 and later.
public enum PGRoles {
    /// Every role, with what it's a member of, in name order (as people read names: without regard to case, numbers
    /// by value). A password valid until `infinity` has no `validUntil`, like one that never expires.
    public static func roles(session: any PostgresSession) async throws -> [PGRole] {
        try await PGRoleStatements.roles(session: session)
    }

    /// CREATE ROLE for a new role with every attribute written out (with its password as an encrypted literal when
    /// given), then GRANTs for its memberships and COMMENT ON for its comment. The password goes as its
    /// SCRAM-SHA-256 secret, computed here with a random salt as PostgreSQL's client library computes it, so the
    /// password itself never reaches the server or its logs; an empty one is no password.
    public static func createSQL(_ role: PGRole, password: String?) -> [String] {
        PGRoleStatements.createSQL(role, password: password)
    }

    /// The statements that turn `old` into `new`: ALTER ROLE for attributes, the password and renaming, GRANT and
    /// REVOKE for memberships, COMMENT ON. Empty when nothing changed. Renaming comes first, and the rest names the
    /// role by its new name. Only changed attributes are written, since naming even an unchanged one can need a
    /// privilege the change doesn't. A nil password keeps the role's, an empty one removes it (`PASSWORD NULL`), and
    /// any other is sent as `createSQL` sends it. Taking away `validUntil` writes `infinity`.
    public static func alterSQL(from old: PGRole, to new: PGRole, password: String?) -> [String] {
        PGRoleStatements.alterSQL(from: old, to: new, password: password)
    }

    public static func dropSQL(_ role: String) -> String {
        PGRoleStatements.dropSQL(role)
    }

    /// What's granted on `object` (tables, views, sequences, schemas, databases, functions and types), from its ACL,
    /// or what its kind grants by default when the ACL is NULL (the owner everything, and PUBLIC a database's CONNECT
    /// and TEMPORARY, a function's EXECUTE, a type's USAGE). A privilege granted by several roles is one grant, which
    /// names its grantors together. PUBLIC comes first, then roles in name order. Empty for an object that's gone
    /// and for kinds without privileges.
    public static func grants(on object: PGObjectRef, session: any PostgresSession) async throws -> [PGGrant] {
        try await PGPrivilegeStatements.grants(on: object, session: session)
    }

    /// The privileges an object of this kind can be granted, in the order GRANT lists them. Not knowing more, it takes
    /// a relation for a table on the newest servers: `privileges(for:kind:version:)` gives a sequence's, and leaves out
    /// MAINTAIN before PostgreSQL 17. Empty for kinds without privileges.
    public static func privileges(for object: PGObjectRef) -> [String] {
        PGPrivilegeStatements.privileges(for: object, kind: nil, version: nil)
    }

    /// The privileges an object of this kind can be granted on a server of `version`, in the order GRANT lists them:
    /// a sequence's (USAGE, SELECT, UPDATE) when `kind` says the relation is one, and a table's otherwise, with
    /// MAINTAIN from PostgreSQL 17.
    public static func privileges(for object: PGObjectRef, kind: PGRelationKind?, version: PGServerVersion) -> [String] {
        PGPrivilegeStatements.privileges(for: object, kind: kind, version: version)
    }

    /// GRANT or REVOKE statements that take `object`'s grants from `old` to `new`, to run in the object's database:
    /// REVOKEs first (whole privileges, then grant options alone, `REVOKE GRANT OPTION FOR`), then GRANTs (those with
    /// the grant option, `WITH GRANT OPTION`, in a statement of their own), role by role. A privilege a role keeps
    /// isn't touched. `PGObjectRef` knows functions and types only by OID, so their statements are DO blocks that have
    /// the server name the object (`regprocedure`, `regtype`); `grantSQL(on:from:to:)` with a `PGFunction` names it
    /// plainly. Empty for kinds without privileges.
    public static func grantSQL(on object: PGObjectRef, from old: [PGGrant], to new: [PGGrant]) -> [String] {
        guard let target = PGPrivilegeStatements.target(of: object) else { return [] }
        return PGPrivilegeStatements.grantSQL(on: target, order: PGPrivilegeStatements.allPrivileges, from: old, to: new)
    }

    /// GRANT or REVOKE statements for a function, procedure or aggregate, as `grantSQL(on:from:to:)` writes them, naming
    /// it by its signature: `GRANT EXECUTE ON FUNCTION sales.total(customer_id integer) TO app`. An ordered-set
    /// aggregate, whose signature GRANT can't take, is named by OID.
    public static func grantSQL(on function: PGFunction, from old: [PGGrant], to new: [PGGrant]) -> [String] {
        PGPrivilegeStatements.grantSQL(on: PGPrivilegeStatements.target(of: function), order: PGPrivilegeStatements.routinePrivileges,
                                       from: old, to: new)
    }
}

// MARK: Activity and statistics

/// A server process (`pg_stat_activity`). The server shows a user without `pg_read_all_stats` little of other users'
/// processes: their state, query, type, times and client are hidden.
public struct PGActivity: Hashable, Sendable, Identifiable {
    public var processID: Int32
    public var database: String?
    public var user: String?
    public var application: String
    /// "192.0.2.7:52144", "[2001:db8::7]:52144"; nil for a local socket, a background process, or a hidden one.
    public var clientAddress: String?
    /// "active", "idle", "idle in transaction", "idle in transaction (aborted)"…; nil for background processes and
    /// hidden ones.
    public var state: String?
    /// The statement running, or for an idle connection the last one; "<insufficient privilege>" for a hidden process.
    public var query: String
    /// "client backend", "autovacuum worker", "checkpointer"…; empty for a hidden process.
    public var backendType: String
    public var backendStart: Date?
    public var transactionStart: Date?
    /// When the statement running (or the last one) started.
    public var queryStart: Date?
    /// "Lock: relation", "IO: DataFileRead"…
    public var waitEvent: String?
    /// The processes this one is waiting on (`pg_blocking_pids`).
    public var blockedBy: [Int32]

    public var id: Int32 { processID }

    public init(processID: Int32, database: String? = nil, user: String? = nil, application: String = "", clientAddress: String? = nil, state: String? = nil,
                query: String = "", backendType: String = "client backend", backendStart: Date? = nil, transactionStart: Date? = nil,
                queryStart: Date? = nil, waitEvent: String? = nil, blockedBy: [Int32] = []) {
        self.processID = processID
        self.database = database
        self.user = user
        self.application = application
        self.clientAddress = clientAddress
        self.state = state
        self.query = query
        self.backendType = backendType
        self.backendStart = backendStart
        self.transactionStart = transactionStart
        self.queryStart = queryStart
        self.waitEvent = waitEvent
        self.blockedBy = blockedBy
    }
}

/// A lock held or awaited (`pg_locks`, with the relation's name).
public struct PGLock: Hashable, Sendable, Identifiable {
    /// 0 for a prepared transaction's lock, which no process holds.
    public var processID: Int32
    /// "relation", "transactionid", "virtualxid", "tuple", "advisory"…
    public var lockType: String
    /// "AccessShareLock", "RowExclusiveLock", "AccessExclusiveLock"…
    public var mode: String
    public var isGranted: Bool
    /// For locks on a relation (or a page or row of one): "public.orders", quoted as SQL needs, or its OID when its
    /// database can't be read.
    public var relation: String?
    /// Nil for locks on a transaction and on the shared catalogs.
    public var database: String?

    /// By its scalars: locks on two tables whose names differ only in how an accent is written are two rows.
    public var id: ScalarName { ScalarName("\(processID)/\(lockType)/\(mode)/\(relation ?? "")") }

    public init(processID: Int32, lockType: String, mode: String, isGranted: Bool, relation: String? = nil, database: String? = nil) {
        self.processID = processID
        self.lockType = lockType
        self.mode = mode
        self.isGranted = isGranted
        self.relation = relation
        self.database = database
    }
}

/// One reading of the server's cumulative statistics, for the Server Status charts.
public struct PGServerSample: Hashable, Sendable {
    /// The server's clock when it was read.
    public var time: Date
    /// Summed over every database (`pg_stat_database`).
    public var commits: Int64
    public var rollbacks: Int64
    public var blocksRead: Int64
    public var blocksHit: Int64
    /// Rows sequential scans read and index entries index scans returned (`tup_returned`).
    public var rowsReturned: Int64
    /// Rows fetched through indexes (`tup_fetched`).
    public var rowsFetched: Int64
    public var rowsInserted: Int64
    public var rowsUpdated: Int64
    public var rowsDeleted: Int64
    public var deadlocks: Int64
    public var tempBytes: Int64
    /// Client connections by state, now: "active", "idle", "idle in transaction"…, and "unknown" for those whose state
    /// the server doesn't show this user (other users', to a user without `pg_read_all_stats`). The server's own
    /// background processes aren't connections.
    public var connectionsByState: [String: Int]
    public var maxConnections: Int
    /// When the statistics were last reset (the latest of any database's reset), to notice a reset between samples.
    public var statsReset: Date?

    public init(time: Date, commits: Int64 = 0, rollbacks: Int64 = 0, blocksRead: Int64 = 0, blocksHit: Int64 = 0, rowsReturned: Int64 = 0,
                rowsFetched: Int64 = 0, rowsInserted: Int64 = 0, rowsUpdated: Int64 = 0, rowsDeleted: Int64 = 0, deadlocks: Int64 = 0, tempBytes: Int64 = 0,
                connectionsByState: [String: Int] = [:], maxConnections: Int = 100, statsReset: Date? = nil) {
        self.time = time
        self.commits = commits
        self.rollbacks = rollbacks
        self.blocksRead = blocksRead
        self.blocksHit = blocksHit
        self.rowsReturned = rowsReturned
        self.rowsFetched = rowsFetched
        self.rowsInserted = rowsInserted
        self.rowsUpdated = rowsUpdated
        self.rowsDeleted = rowsDeleted
        self.deadlocks = deadlocks
        self.tempBytes = tempBytes
        self.connectionsByState = connectionsByState
        self.maxConnections = maxConnections
        self.statsReset = statsReset
    }
}

/// Per second between two samples.
public struct PGServerRates: Hashable, Sendable {
    /// Transactions that ended: committed and rolled back.
    public var transactions: Double
    public var rollbacks: Double
    /// Blocks found in shared buffers, as a share of those asked for (0…1), over the interval; nil when none was.
    public var cacheHitRatio: Double?
    /// Rows returned plus rows fetched.
    public var rowsRead: Double
    /// Rows inserted, updated and deleted.
    public var rowsWritten: Double
    /// Bytes written to temporary files.
    public var tempBytes: Double

    public init(transactions: Double = 0, rollbacks: Double = 0, cacheHitRatio: Double? = nil, rowsRead: Double = 0, rowsWritten: Double = 0, tempBytes: Double = 0) {
        self.transactions = transactions
        self.rollbacks = rollbacks
        self.cacheHitRatio = cacheHitRatio
        self.rowsRead = rowsRead
        self.rowsWritten = rowsWritten
        self.tempBytes = tempBytes
    }
}

/// A table's health (`pg_stat_user_tables` with sizes).
public struct PGTableStatistics: Hashable, Sendable, Identifiable {
    public var table: PGRelationRef
    public var liveRows: Int64
    public var deadRows: Int64
    public var sequentialScans: Int64
    public var indexScans: Int64
    public var rowsInserted: Int64
    public var rowsUpdated: Int64
    public var rowsDeleted: Int64
    public var lastVacuum: Date?
    public var lastAutovacuum: Date?
    public var lastAnalyze: Date?
    public var lastAutoanalyze: Date?
    public var totalSize: Int64

    public var id: PGRelationRef { table }

    public init(table: PGRelationRef, liveRows: Int64 = 0, deadRows: Int64 = 0, sequentialScans: Int64 = 0, indexScans: Int64 = 0, rowsInserted: Int64 = 0,
                rowsUpdated: Int64 = 0, rowsDeleted: Int64 = 0, lastVacuum: Date? = nil, lastAutovacuum: Date? = nil, lastAnalyze: Date? = nil,
                lastAutoanalyze: Date? = nil, totalSize: Int64 = 0) {
        self.table = table
        self.liveRows = liveRows
        self.deadRows = deadRows
        self.sequentialScans = sequentialScans
        self.indexScans = indexScans
        self.rowsInserted = rowsInserted
        self.rowsUpdated = rowsUpdated
        self.rowsDeleted = rowsDeleted
        self.lastVacuum = lastVacuum
        self.lastAutovacuum = lastAutovacuum
        self.lastAnalyze = lastAnalyze
        self.lastAutoanalyze = lastAutoanalyze
        self.totalSize = totalSize
    }
}

/// A server setting (`pg_settings`).
public struct PGSetting: Hashable, Sendable, Identifiable {
    public var name: String
    /// As `pg_settings` has it, counted in `unit`s: "16384" for `shared_buffers` of 8kB blocks.
    public var value: String
    /// "8kB", "ms", "s"…; nil for settings without one.
    public var unit: String?
    /// "Resource Usage / Memory"…
    public var category: String
    /// The server's one-line description.
    public var description: String
    /// "default", "configuration file", "session"…
    public var source: String
    public var pendingRestart: Bool

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, value: String, unit: String? = nil, category: String = "", description: String = "", source: String = "default",
                pendingRestart: Bool = false) {
        self.name = name
        self.value = value
        self.unit = unit
        self.category = category
        self.description = description
        self.source = source
        self.pendingRestart = pendingRestart
    }
}

/// A statement's totals from `pg_stat_statements`: the query profiler's rows.
public struct PGStatementStatistics: Hashable, Sendable, Identifiable {
    /// 0 for the statements of other users that the server doesn't show this user, added up.
    public var queryID: Int64
    /// The normalized statement ($1, $2 in place of constants); "<insufficient privilege>" for query ID 0.
    public var query: String
    /// The database and the user that ran it; nil when several did.
    public var database: String?
    public var user: String?
    public var calls: Int64
    /// Milliseconds spent running it (planning not included), in all, on average and at most.
    public var totalTime: Double
    public var meanTime: Double
    public var maxTime: Double
    /// Rows it returned or changed, in all.
    public var rows: Int64
    public var sharedBlocksHit: Int64
    public var sharedBlocksRead: Int64

    public var id: Int64 { queryID }

    public init(queryID: Int64, query: String, database: String? = nil, user: String? = nil, calls: Int64 = 0, totalTime: Double = 0, meanTime: Double = 0,
                maxTime: Double = 0, rows: Int64 = 0, sharedBlocksHit: Int64 = 0, sharedBlocksRead: Int64 = 0) {
        self.queryID = queryID
        self.query = query
        self.database = database
        self.user = user
        self.calls = calls
        self.totalTime = totalTime
        self.meanTime = meanTime
        self.maxTime = maxTime
        self.rows = rows
        self.sharedBlocksHit = sharedBlocksHit
        self.sharedBlocksRead = sharedBlocksRead
    }
}

/// Server Activity, the Server Status charts, table health, settings and the query profiler. Each call runs on the
/// session's pooled connections, in its first database unless it names one, and works on PostgreSQL 12 and later.
public enum PGMonitoring {
    /// Every server process but the one answering (`pg_backend_pid()`), longest-running first: those running a
    /// statement or holding a transaction open, from the one that started longest ago (an open transaction counts from
    /// its start), then idle connections, then the server's background processes. PuggleDB's other connections are
    /// listed like anyone's.
    public static func activity(session: any PostgresSession) async throws -> [PGActivity] {
        try await PGServerActivity.activity(session: session)
    }

    /// `pg_cancel_backend` (stops the query) or `pg_terminate_backend` (closes the connection). False when the
    /// process was gone. Refused on a read-only connection, before anything is sent. The server lets a user stop the
    /// processes of roles it's a member of, and with `pg_signal_backend` any but a superuser's.
    public static func stop(_ processID: Int32, terminating: Bool, session: any PostgresSession) async throws -> Bool {
        try await PGServerActivity.stop(processID, terminating: terminating, session: session)
    }

    /// Every lock but the answering process's own, the awaited ones first, then by process. Relations in another
    /// database are named from that database's catalog when the user may connect to it, and are their OIDs otherwise.
    /// A process's locks of one kind and mode on no relation (several advisory locks, say) show once.
    public static func locks(session: any PostgresSession) async throws -> [PGLock] {
        try await PGServerActivity.locks(session: session)
    }

    /// The counters summed over every database, client connections by state, `max_connections` and the latest
    /// reset, read in one transaction.
    public static func sample(session: any PostgresSession) async throws -> PGServerSample {
        try await PGServerStatistics.sample(session: session)
    }

    /// Rates between two samples; nil when the statistics were reset in between, a counter went backwards (a database
    /// was dropped, or the server lost its statistics) or time didn't move.
    public static func rates(from earlier: PGServerSample, to later: PGServerSample) -> PGServerRates? {
        PGServerStatistics.rates(from: earlier, to: later)
    }

    /// Every table's health in `database` (`pg_stat_user_tables`, with `pg_total_relation_size`), in schema and name
    /// order.
    public static func tableStatistics(in database: String, session: any PostgresSession) async throws -> [PGTableStatistics] {
        try await PGServerStatistics.tableStatistics(in: database, session: session)
    }

    /// Every setting, in name order.
    public static func settings(session: any PostgresSession) async throws -> [PGSetting] {
        try await PGServerStatistics.settings(session: session)
    }

    /// Whether `pg_stat_statements` is installed in `database` (and readable): false too when its library wasn't
    /// loaded at the server's start (`shared_preload_libraries`) or the user may not read its view.
    public static func hasStatementStatistics(in database: String, session: any PostgresSession) async throws -> Bool {
        try await PGStatementStatisticsReading.isAvailable(in: database, session: session)
    }

    /// The statements with the most total time (or calls, or mean time), across the server's databases, read through
    /// the extension in `database`. The extension keeps a statement's totals for each user and database that ran it;
    /// they're added up here, one row per query ID. Throws a sentence when the extension isn't installed there.
    public static func statementStatistics(in database: String, orderedBy order: StatementOrder, limit: Int,
                                           session: any PostgresSession) async throws -> [PGStatementStatistics] {
        try await PGStatementStatisticsReading.statistics(in: database, orderedBy: order, limit: limit, session: session)
    }

    public enum StatementOrder: String, Hashable, Sendable, CaseIterable {
        case totalTime, calls, meanTime, maxTime, rows
    }

    /// Clears every statement's totals (`pg_stat_statements_reset()`), which only superusers may do unless they've
    /// granted it. Refused on a read-only connection, before anything is sent; throws a sentence when the extension
    /// isn't installed in `database`.
    public static func resetStatementStatistics(in database: String, session: any PostgresSession) async throws {
        try await PGStatementStatisticsReading.reset(in: database, session: session)
    }
}

// MARK: Maintenance

/// Statements that look after tables. VACUUM can't run in a transaction, so these run on their own: one statement at
/// a time, outside BEGIN. Names are quoted as SQL needs.
public enum PGMaintenance {
    /// `VACUUM (FULL, FREEZE, VERBOSE, ANALYZE) public.orders`, with only the options chosen (and no parentheses
    /// without any); the whole database without a table.
    public static func vacuumSQL(_ table: PGRelationRef?, full: Bool, analyze: Bool, freeze: Bool = false, verbose: Bool = false) -> String {
        PGMaintenanceStatements.vacuum(table, full: full, analyze: analyze, freeze: freeze, verbose: verbose)
    }

    /// `ANALYZE public.orders`; the whole database without a table.
    public static func analyzeSQL(_ table: PGRelationRef?) -> String {
        PGMaintenanceStatements.analyze(table)
    }

    /// REINDEX of a table (or a materialized view), an index (by name in the table's schema), a schema or a database;
    /// CONCURRENTLY on 12+. Empty for other objects, which have no indexes of their own.
    public static func reindexSQL(_ target: PGObjectRef, concurrently: Bool) -> String {
        PGMaintenanceStatements.reindex(target, concurrently: concurrently)
    }

    /// `TRUNCATE public.orders, public.order_lines RESTART IDENTITY CASCADE`; empty without tables.
    public static func truncateSQL(_ tables: [PGRelationRef], restartIdentity: Bool, cascade: Bool) -> String {
        PGMaintenanceStatements.truncate(tables, restartIdentity: restartIdentity, cascade: cascade)
    }

    /// `REFRESH MATERIALIZED VIEW [CONCURRENTLY] public.daily_totals`. CONCURRENTLY needs a unique index on the view.
    public static func refreshSQL(_ view: PGRelationRef, concurrently: Bool) -> String {
        PGMaintenanceStatements.refresh(view, concurrently: concurrently)
    }
}
