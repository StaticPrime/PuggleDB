import Foundation

/// SQLite's own maintenance, on one database of a session (`main`, `temp` or an attached one): integrity checks, the
/// foreign key check with the rows that break each key, VACUUM, ANALYZE, REINDEX, PRAGMA optimize, and WAL checkpoints.
/// (VACUUM INTO a file and copies with SQLite's backup API are `SQLiteBackup`'s.)
///
/// Each runs on one of the session's pooled connections, outside any transaction. What changes the file is refused
/// before anything is sent when the session is read-only. A long one stops when its task is cancelled.
public enum SQLiteMaintenance {
    // MARK: Checks

    /// SQLite's two checks of a database file.
    public enum Check: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
        /// `PRAGMA integrity_check`: every page, every index against its table, constraints (NOT NULL, CHECK, a STRICT
        /// table's types). Slow on a big database.
        case integrity
        /// `PRAGMA quick_check`: the same without comparing indexes with their tables, so much faster.
        case quick

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .integrity: "Integrity Check"
            case .quick: "Quick Check"
            }
        }

        var pragma: String {
            switch self {
            case .integrity: "integrity_check"
            case .quick: "quick_check"
            }
        }
    }

    /// What a check found.
    public struct CheckResult: Hashable, Sendable {
        /// SQLite's words for each problem; none when the database is fine.
        public var problems: [String]
        /// The check stopped at its limit of problems, so there may be more.
        public var reachedLimit: Bool

        public init(problems: [String], reachedLimit: Bool = false) {
            self.problems = problems
            self.reachedLimit = reachedLimit
        }

        /// SQLite found nothing wrong ("ok").
        public var isOK: Bool { problems.isEmpty }
    }

    /// The most problems a check lists unless asked otherwise: SQLite's own default.
    public static let defaultProblemLimit = 100

    /// The check's statement: `PRAGMA "main".integrity_check(100)`, or for one table (with its indexes) and SQLite's
    /// default limit, `PRAGMA "main".integrity_check('orders')`.
    public static func statement(_ check: Check, schema: String = "main", table: String? = nil, limit: Int = defaultProblemLimit) -> String {
        let argument = table.map(SQLiteNames.literal) ?? String(max(limit, 1))
        return "PRAGMA " + SQLiteNames.alwaysQuoted(schema) + "." + check.pragma + "(" + argument + ")"
    }

    /// Checks a database, or one table and its indexes, listing up to `limit` problems.
    public static func check(_ check: Check, schema: String = "main", table: String? = nil, limit: Int = defaultProblemLimit,
                             session: any SQLiteSession) async throws -> CheckResult {
        let rows = try await session.query(statement(check, schema: schema, table: table, limit: limit), in: schema).rows
        let lines = rows.compactMap { $0.first ?? nil }
        if lines == ["ok"] { return CheckResult(problems: []) }
        return CheckResult(problems: lines, reachedLimit: table == nil && lines.count >= max(limit, 1))
    }

    // MARK: Foreign keys

    /// A row whose foreign key finds no row in the table it refers to.
    public struct ForeignKeyProblem: Hashable, Sendable, Identifiable {
        /// The table the row is in, and its rowid (nil in a WITHOUT ROWID table).
        public var table: String
        public var rowID: Int64?
        /// The table the key refers to, and the key's number among the table's foreign keys (`foreign_key_list`'s id).
        public var parent: String
        public var keyNumber: Int
        /// The key's columns, and the columns of the parent they refer to (empty for its primary key).
        public var columns: [String]
        public var parentColumns: [String]
        /// The row's values in the key's columns, as the shared model writes them; empty when they couldn't be read.
        public var values: [String?]

        public init(table: String, rowID: Int64?, parent: String, keyNumber: Int, columns: [String] = [], parentColumns: [String] = [],
                    values: [String?] = []) {
            self.table = table
            self.rowID = rowID
            self.parent = parent
            self.keyNumber = keyNumber
            self.columns = columns
            self.parentColumns = parentColumns
            self.values = values
        }

        public var id: String { table + "/" + (rowID.map(String.init) ?? "-") + "/" + String(keyNumber) }
    }

    /// What the foreign key check found.
    public struct ForeignKeyCheckResult: Hashable, Sendable {
        public var problems: [ForeignKeyProblem]
        /// More rows broke their keys than were listed.
        public var reachedLimit: Bool

        public init(problems: [ForeignKeyProblem], reachedLimit: Bool = false) {
            self.problems = problems
            self.reachedLimit = reachedLimit
        }
    }

    /// `PRAGMA "main".foreign_key_check`, or for one table `PRAGMA "main".foreign_key_check('orders')`.
    public static func foreignKeyStatement(schema: String = "main", table: String? = nil) -> String {
        "PRAGMA " + SQLiteNames.alwaysQuoted(schema) + ".foreign_key_check" + (table.map { "(" + SQLiteNames.literal($0) + ")" } ?? "")
    }

    /// Lists the rows whose foreign keys find no parent row (in a table, or in every table), up to `limit` of them, each
    /// with its key's columns and its values in them. SQLite checks every key whether or not the connection enforces
    /// foreign keys.
    public static func foreignKeyCheck(schema: String = "main", table: String? = nil, limit: Int = 1000,
                                       session: any SQLiteSession) async throws -> ForeignKeyCheckResult {
        try await session.withConnection(to: schema) { connection in
            let limit = max(limit, 1)
            let found = try await connection.query("SELECT * FROM pragma_foreign_key_check(?1, ?2) LIMIT \(limit + 1)", parameters: [
                RelationalParameter(value: table), RelationalParameter(value: schema),
            ]).rows
            var problems = found.prefix(limit).filter { $0.count >= 4 }.map { row in
                ForeignKeyProblem(table: row[0] ?? "", rowID: row[1].flatMap { Int64($0) }, parent: row[2] ?? "", keyNumber: row[3].flatMap { Int($0) } ?? 0)
            }
            let reachedLimit = found.count > limit
            // Each key's columns, then each listed row's values in them.
            var keys: [String: [Int: (columns: [String], parentColumns: [String])]] = [:]
            for name in Set(problems.map(\.table)) {
                let rows = try await connection.query("SELECT id, \"from\", \"to\" FROM pragma_foreign_key_list(?1, ?2) ORDER BY id, seq",
                                                      parameters: [RelationalParameter(value: name), RelationalParameter(value: schema)]).rows
                var list: [Int: (columns: [String], parentColumns: [String])] = [:]
                for row in rows {
                    guard let id = row[0].flatMap({ Int($0) }) else { continue }
                    list[id, default: ([], [])].columns.append(row[1] ?? "")
                    if let to = row[2] { list[id, default: ([], [])].parentColumns.append(to) }
                }
                keys[name] = list
            }
            for index in problems.indices {
                let problem = problems[index]
                guard let key = keys[problem.table]?[problem.keyNumber] else { continue }
                problems[index].columns = key.columns
                problems[index].parentColumns = key.parentColumns
                guard let rowID = problem.rowID, !key.columns.isEmpty else { continue }
                let sql = "SELECT " + key.columns.map(SQLiteNames.alwaysQuoted).joined(separator: ", ") + " FROM "
                    + SQLiteNames.qualified(schema, problem.table) + " WHERE _rowid_ = ?1"
                if let row = try? await connection.query(sql, parameters: [RelationalParameter(value: String(rowID))]).rows.first {
                    problems[index].values = row
                }
            }
            return ForeignKeyCheckResult(problems: problems, reachedLimit: reachedLimit)
        }
    }

    // MARK: Changes

    /// What ANALYZE and REINDEX work on.
    public enum Target: Hashable, Sendable, Codable {
        /// The whole database.
        case database
        /// A table, with its indexes.
        case table(String)
        /// One index.
        case index(String)
    }

    /// A change SQLite makes to a database file.
    public enum Operation: Hashable, Sendable, Codable {
        /// VACUUM: rebuilds the file, leaving out free pages and putting each table's pages together. Needs room for a
        /// copy of the database while it works, and every other connection to wait.
        case vacuum
        /// ANALYZE: gathers statistics on tables' indexes (`sqlite_stat1`) for the query planner.
        case analyze(Target)
        /// REINDEX: rebuilds indexes from their tables, after a collation's order changed or to mend an index. For the
        /// whole database, every database of the connection's indexes are rebuilt.
        case reindex(Target)
        /// PRAGMA optimize: ANALYZE for the tables whose statistics are out of date, as SQLite advises running now and
        /// then and before closing a connection.
        case optimize
        /// PRAGMA incremental_vacuum: gives free pages back to the file system, for a database with auto_vacuum set to
        /// INCREMENTAL (all of them without a count).
        case incrementalVacuum(pages: Int?)

        public var displayName: String {
            switch self {
            case .vacuum: "VACUUM"
            case .analyze: "ANALYZE"
            case .reindex: "REINDEX"
            case .optimize: "Optimize"
            case .incrementalVacuum: "Incremental VACUUM"
            }
        }
    }

    /// The statement for an operation on a database: `VACUUM "main"`, `ANALYZE "main"."orders"`, `REINDEX "main"`,
    /// `PRAGMA "main".optimize`, `PRAGMA "main".incremental_vacuum(100)`.
    public static func statement(_ operation: Operation, schema: String = "main") -> String {
        let database = SQLiteNames.alwaysQuoted(schema)
        func target(_ target: Target) -> String {
            switch target {
            case .database: database
            case .table(let name), .index(let name): database + "." + SQLiteNames.alwaysQuoted(name)
            }
        }
        switch operation {
        case .vacuum: return "VACUUM " + database
        case .analyze(let what): return "ANALYZE " + target(what)
        // REINDEX takes no database's name: on its own it rebuilds every index of every database.
        case .reindex(.database): return "REINDEX"
        case .reindex(let what): return "REINDEX " + target(what)
        case .optimize: return "PRAGMA " + database + ".optimize"
        case .incrementalVacuum(let pages): return "PRAGMA " + database + ".incremental_vacuum" + (pages.map { "(\(max($0, 0)))" } ?? "")
        }
    }

    /// Runs an operation on a database of the session. Refused on a read-only session.
    public static func run(_ operation: Operation, schema: String = "main", session: any SQLiteSession) async throws {
        if session.isReadOnly { throw DatabaseError.readOnly }
        _ = try await session.execute(statement(operation, schema: schema), in: schema)
    }

    // MARK: Checkpoints

    /// How a WAL checkpoint treats the connections reading and writing the database.
    public enum CheckpointMode: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
        /// Copies as much of the log into the database as it can without waiting for anyone.
        case passive = "PASSIVE"
        /// Waits for writers, then copies the whole log, waiting for readers of it.
        case full = "FULL"
        /// As FULL, then waits for readers to finish so the next writer starts the log from its beginning.
        case restart = "RESTART"
        /// As RESTART, and empties the log file too.
        case truncate = "TRUNCATE"

        public var id: Self { self }
    }

    /// What a checkpoint did.
    public struct CheckpointResult: Hashable, Sendable {
        /// The database isn't in WAL mode, so there was no log to copy.
        public var isWAL: Bool
        /// It couldn't finish: another connection kept it from going all the way (FULL, RESTART and TRUNCATE).
        public var wasBlocked: Bool
        /// Frames in the log, and how many of them are in the database now.
        public var logFrames: Int
        public var checkpointedFrames: Int

        public init(isWAL: Bool, wasBlocked: Bool, logFrames: Int, checkpointedFrames: Int) {
            self.isWAL = isWAL
            self.wasBlocked = wasBlocked
            self.logFrames = logFrames
            self.checkpointedFrames = checkpointedFrames
        }

        /// "Copied 120 of 120 frames of the log into the database." or why nothing was.
        public var summary: String {
            guard isWAL else { return "The database isn’t in WAL mode, so it has no log to copy." }
            let frames = logFrames == 1 ? "1 frame" : "\(logFrames.formatted()) frames"
            let copied = "Copied \(checkpointedFrames.formatted()) of \(frames) of the log into the database."
            return wasBlocked ? copied + " Another connection kept the checkpoint from finishing." : copied
        }
    }

    /// `PRAGMA "main".wal_checkpoint(TRUNCATE)`.
    public static func checkpointStatement(_ mode: CheckpointMode, schema: String = "main") -> String {
        "PRAGMA " + SQLiteNames.alwaysQuoted(schema) + ".wal_checkpoint(" + mode.rawValue + ")"
    }

    /// Copies a WAL database's log into the database file. Refused on a read-only session.
    public static func checkpoint(_ mode: CheckpointMode, schema: String = "main", session: any SQLiteSession) async throws -> CheckpointResult {
        if session.isReadOnly { throw DatabaseError.readOnly }
        let row = try await session.query(checkpointStatement(mode, schema: schema), in: schema).rows.first ?? []
        func number(_ index: Int) -> Int { index < row.count ? row[index].flatMap { Int($0) } ?? -1 : -1 }
        let log = number(1)
        return CheckpointResult(isWAL: log >= 0, wasBlocked: number(0) == 1, logFrames: max(log, 0), checkpointedFrames: max(number(2), 0))
    }
}
