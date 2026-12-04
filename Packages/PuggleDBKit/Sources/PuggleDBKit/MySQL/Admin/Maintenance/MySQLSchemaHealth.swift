import Foundation

// MARK: Findings

/// An index nothing has read since the server started (`sys.schema_unused_indexes`).
public struct MySQLUnusedIndex: Hashable, Sendable, Identifiable {
    public var database: String
    public var table: String
    public var index: String
    /// A unique index: dropping it also drops the rule that keeps its values unique.
    public var isUnique: Bool

    public init(database: String, table: String, index: String, isUnique: Bool = false) {
        self.database = database
        self.table = table
        self.index = index
        self.isUnique = isUnique
    }

    public var id: String { database + "." + table + "." + index }
}

/// An index another index makes redundant: its columns start the other’s (`sys.schema_redundant_indexes`).
public struct MySQLRedundantIndex: Hashable, Sendable, Identifiable {
    public var database: String
    public var table: String
    public var index: String
    /// Its columns, as the sys schema lists them (“customer_id,created_at”).
    public var columns: String
    public var isUnique: Bool
    /// The index that covers it.
    public var dominantIndex: String
    public var dominantColumns: String
    public var dominantIsUnique: Bool
    /// One of the indexes uses only a prefix of a column, so the cover may not be exact.
    public var hasPrefixParts: Bool
    /// The sys schema’s statement to drop it.
    public var dropStatement: String?

    public init(database: String, table: String, index: String, columns: String, isUnique: Bool = false, dominantIndex: String, dominantColumns: String,
                dominantIsUnique: Bool = false, hasPrefixParts: Bool = false, dropStatement: String? = nil) {
        self.database = database
        self.table = table
        self.index = index
        self.columns = columns
        self.isUnique = isUnique
        self.dominantIndex = dominantIndex
        self.dominantColumns = dominantColumns
        self.dominantIsUnique = dominantIsUnique
        self.hasPrefixParts = hasPrefixParts
        self.dropStatement = dropStatement
    }

    public var id: String { database + "." + table + "." + index + "/" + dominantIndex }
}

/// A base table without a primary key: InnoDB then clusters rows on a hidden key (or the first unique key with no
/// NULL columns), and row-based replication and some online changes work less well.
public struct MySQLTableWithoutPrimaryKey: Hashable, Sendable, Identifiable {
    public var database: String
    public var table: String
    public var engine: String?
    /// InnoDB’s estimate of its rows.
    public var estimatedRows: Int64?
    /// It has a unique key whose columns are all NOT NULL, which InnoDB uses as its clustered index.
    public var hasUniqueNotNullKey: Bool

    public init(database: String, table: String, engine: String? = nil, estimatedRows: Int64? = nil, hasUniqueNotNullKey: Bool = false) {
        self.database = database
        self.table = table
        self.engine = engine
        self.estimatedRows = estimatedRows
        self.hasUniqueNotNullKey = hasUniqueNotNullKey
    }

    public var id: String { database + "." + table }
}

/// A table’s size on disk and its free space (`information_schema.TABLES`).
public struct MySQLTableSize: Hashable, Sendable, Identifiable {
    public var database: String
    public var table: String
    public var engine: String?
    public var rowFormat: String?
    /// InnoDB’s estimate of its rows.
    public var estimatedRows: Int64?
    public var dataBytes: Int64
    public var indexBytes: Int64
    /// Space allocated but unused, which OPTIMIZE TABLE can reclaim (for InnoDB, the tablespace’s free space).
    public var freeBytes: Int64
    /// The next AUTO_INCREMENT value; nil for tables without one.
    public var autoIncrement: UInt64?
    public var created: Date?
    public var updated: Date?

    public init(database: String, table: String, engine: String? = nil, rowFormat: String? = nil, estimatedRows: Int64? = nil, dataBytes: Int64 = 0,
                indexBytes: Int64 = 0, freeBytes: Int64 = 0, autoIncrement: UInt64? = nil, created: Date? = nil, updated: Date? = nil) {
        self.database = database
        self.table = table
        self.engine = engine
        self.rowFormat = rowFormat
        self.estimatedRows = estimatedRows
        self.dataBytes = dataBytes
        self.indexBytes = indexBytes
        self.freeBytes = freeBytes
        self.autoIncrement = autoIncrement
        self.created = created
        self.updated = updated
    }

    public var id: String { database + "." + table }

    /// Data and indexes together.
    public var totalBytes: Int64 { dataBytes + indexBytes }

    /// Free space as a share of the table’s size, in percent.
    public var freePercent: Double {
        let size = totalBytes + freeBytes
        return size > 0 ? 100 * Double(freeBytes) / Double(size) : 0
    }
}

/// How much of an AUTO_INCREMENT column’s range is used: when it runs out, inserts fail.
public struct MySQLAutoIncrementUsage: Hashable, Sendable, Identifiable {
    public var database: String
    public var table: String
    public var column: String
    /// “int”, “bigint”, “smallint”…
    public var dataType: String
    public var isUnsigned: Bool
    /// The largest value the column’s type holds.
    public var maximum: UInt64
    /// The next value the table hands out.
    public var nextValue: UInt64

    public init(database: String, table: String, column: String, dataType: String, isUnsigned: Bool, maximum: UInt64, nextValue: UInt64) {
        self.database = database
        self.table = table
        self.column = column
        self.dataType = dataType
        self.isUnsigned = isUnsigned
        self.maximum = maximum
        self.nextValue = nextValue
    }

    public var id: String { database + "." + table + "." + column }

    /// The share of the range used, in percent.
    public var usedPercent: Double {
        maximum > 0 ? 100 * Double(nextValue > 0 ? nextValue - 1 : 0) / Double(maximum) : 0
    }

    /// Values left before inserts fail.
    public var remaining: UInt64 {
        nextValue > maximum ? 0 : maximum - nextValue + 1
    }

    /// The largest value a MySQL integer type holds, signed or not; nil for other types.
    public static func maximum(of dataType: String, unsigned: Bool) -> UInt64? {
        switch dataType.lowercased() {
        case "tinyint": unsigned ? 255 : 127
        case "smallint": unsigned ? 65_535 : 32_767
        case "mediumint": unsigned ? 16_777_215 : 8_388_607
        case "int", "integer": unsigned ? 4_294_967_295 : 2_147_483_647
        case "bigint": unsigned ? UInt64.max : UInt64(Int64.max)
        default: nil
        }
    }
}

// MARK: Schema health

/// Schema health: indexes nothing reads and indexes others make redundant (from the sys schema), tables without a
/// primary key, sizes and free space, and how much of each AUTO_INCREMENT range is used. Each looks at one database, or
/// at every database but the system ones. Index use is counted since the server started (or the Performance Schema’s
/// counters were cleared), so a short uptime can make an index look unused.
public enum MySQLSchemaHealth {
    typealias Admin = MySQLServerAdmin

    /// Indexes nothing has read since the server started, primary keys aside, by database and table. Needs the sys
    /// schema and the Performance Schema.
    public static func unusedIndexes(in database: String? = nil, session: any MySQLSession) async throws -> [MySQLUnusedIndex] {
        let server = session.server
        try Admin.require(Admin.performanceSchemaRefusal("index use", server: server))
        let sql = """
            SELECT u.object_schema AS db, u.object_name AS table_name, u.index_name AS index_name, MIN(s.NON_UNIQUE) AS non_unique
            FROM sys.schema_unused_indexes u
            LEFT JOIN information_schema.STATISTICS s ON s.TABLE_SCHEMA = u.object_schema AND s.TABLE_NAME = u.object_name AND s.INDEX_NAME = u.index_name
            WHERE \(Admin.databaseFilter("u.object_schema", database: database, server: server))
            GROUP BY u.object_schema, u.object_name, u.index_name ORDER BY u.object_schema, u.object_name, u.index_name
            """
        let rows = try await sysRows(sql, session: session)
        return rows.map { row in
            MySQLUnusedIndex(database: row.string("db"), table: row.string("table_name"), index: row.string("index_name"), isUnique: row.int("non_unique") == 0)
        }
    }

    /// Indexes whose columns start another index’s, by database and table, from the sys schema.
    public static func redundantIndexes(in database: String? = nil, session: any MySQLSession) async throws -> [MySQLRedundantIndex] {
        let sql = """
            SELECT table_schema, table_name, redundant_index_name, redundant_index_columns, redundant_index_non_unique, dominant_index_name,
            dominant_index_columns, dominant_index_non_unique, subpart_exists, sql_drop_index
            FROM sys.schema_redundant_indexes WHERE \(Admin.databaseFilter("table_schema", database: database, server: session.server))
            ORDER BY table_schema, table_name, redundant_index_name
            """
        let rows = try await sysRows(sql, session: session)
        return rows.map { row in
            MySQLRedundantIndex(database: row.string("table_schema"), table: row.string("table_name"), index: row.string("redundant_index_name"),
                                columns: row.string("redundant_index_columns"), isUnique: row.int("redundant_index_non_unique") == 0,
                                dominantIndex: row.string("dominant_index_name"), dominantColumns: row.string("dominant_index_columns"),
                                dominantIsUnique: row.int("dominant_index_non_unique") == 0, hasPrefixParts: row.flag("subpart_exists"),
                                dropStatement: row.trimmed("sql_drop_index"))
        }
    }

    /// Base tables without a primary key, with whether InnoDB can use a unique NOT NULL key instead.
    public static func tablesWithoutPrimaryKey(in database: String? = nil, session: any MySQLSession) async throws -> [MySQLTableWithoutPrimaryKey] {
        let sql = """
            SELECT t.TABLE_SCHEMA AS db, t.TABLE_NAME AS table_name, t.ENGINE AS engine, t.TABLE_ROWS AS row_estimate,
            EXISTS (SELECT 1 FROM information_schema.STATISTICS s WHERE s.TABLE_SCHEMA = t.TABLE_SCHEMA AND s.TABLE_NAME = t.TABLE_NAME AND s.NON_UNIQUE = 0
            GROUP BY s.INDEX_NAME HAVING SUM(s.NULLABLE = 'YES') = 0) AS has_unique_key
            FROM information_schema.TABLES t
            WHERE \(baseTables("t.TABLE_TYPE", server: session.server)) AND \(Admin.databaseFilter("t.TABLE_SCHEMA", database: database, server: session.server))
            AND NOT EXISTS (SELECT 1 FROM information_schema.TABLE_CONSTRAINTS c WHERE c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
            AND c.CONSTRAINT_TYPE = 'PRIMARY KEY')
            ORDER BY t.TABLE_SCHEMA, t.TABLE_NAME
            """
        let rows = try await Admin.rows(sql, session: session)
        return rows.map { row in
            MySQLTableWithoutPrimaryKey(database: row.string("db"), table: row.string("table_name"), engine: row.text("engine"),
                                        estimatedRows: row.int64("row_estimate"), hasUniqueNotNullKey: row.flag("has_unique_key"))
        }
    }

    /// Base tables’ sizes and free space, the largest first. MySQL caches these numbers for a day
    /// (`information_schema_stats_expiry`); `fresh` reads them anew on a connection of its own (slower on big
    /// databases).
    public static func tableSizes(in database: String? = nil, fresh: Bool = false, session: any MySQLSession) async throws -> [MySQLTableSize] {
        let sql = """
            SELECT TABLE_SCHEMA AS db, TABLE_NAME AS table_name, ENGINE AS engine, ROW_FORMAT AS row_format, TABLE_ROWS AS row_estimate,
            DATA_LENGTH AS data_bytes, INDEX_LENGTH AS index_bytes, DATA_FREE AS free_bytes, AUTO_INCREMENT AS auto_increment,
            UNIX_TIMESTAMP(CREATE_TIME) AS created, UNIX_TIMESTAMP(UPDATE_TIME) AS updated
            FROM information_schema.TABLES WHERE \(baseTables("TABLE_TYPE", server: session.server)) AND \(Admin.databaseFilter("TABLE_SCHEMA", database: database, server: session.server))
            ORDER BY DATA_LENGTH + INDEX_LENGTH DESC, TABLE_SCHEMA, TABLE_NAME
            """
        let rows = fresh ? try await freshRows(sql, session: session) : try await Admin.rows(sql, session: session)
        return rows.map { row in
            MySQLTableSize(database: row.string("db"), table: row.string("table_name"), engine: row.text("engine"), rowFormat: row.text("row_format"),
                           estimatedRows: row.int64("row_estimate"), dataBytes: row.int64("data_bytes") ?? 0, indexBytes: row.int64("index_bytes") ?? 0,
                           freeBytes: row.int64("free_bytes") ?? 0, autoIncrement: row.uint64("auto_increment"), created: row.date("created"),
                           updated: row.date("updated"))
        }
    }

    /// Every integer AUTO_INCREMENT column with how much of its type’s range is used, the fullest first. `fresh` reads
    /// the next values anew, as `tableSizes` does.
    public static func autoIncrementUsage(in database: String? = nil, fresh: Bool = false, session: any MySQLSession) async throws -> [MySQLAutoIncrementUsage] {
        let sql = """
            SELECT c.TABLE_SCHEMA AS db, c.TABLE_NAME AS table_name, c.COLUMN_NAME AS column_name, c.DATA_TYPE AS data_type, c.COLUMN_TYPE AS column_type,
            t.AUTO_INCREMENT AS next_value
            FROM information_schema.COLUMNS c JOIN information_schema.TABLES t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME
            WHERE c.EXTRA LIKE '%auto_increment%' AND \(baseTables("t.TABLE_TYPE", server: session.server)) AND \(Admin.databaseFilter("c.TABLE_SCHEMA", database: database, server: session.server))
            ORDER BY c.TABLE_SCHEMA, c.TABLE_NAME
            """
        let rows = fresh ? try await freshRows(sql, session: session) : try await Admin.rows(sql, session: session)
        return rows.compactMap { row -> MySQLAutoIncrementUsage? in
            let dataType = row.string("data_type").lowercased()
            let unsigned = row.string("column_type").lowercased().contains("unsigned")
            guard let maximum = MySQLAutoIncrementUsage.maximum(of: dataType, unsigned: unsigned) else { return nil }
            return MySQLAutoIncrementUsage(database: row.string("db"), table: row.string("table_name"), column: row.string("column_name"), dataType: dataType,
                                           isUnsigned: unsigned, maximum: maximum, nextValue: row.uint64("next_value") ?? 1)
        }.sorted { $0.usedPercent > $1.usedPercent }
    }

    /// `ALTER TABLE … DROP INDEX …`, as a change to show before it runs.
    public static func dropIndex(_ index: String, table: String, database: String, server: MySQLServerInfo) -> MySQLServerAdminChange {
        MySQLServerAdminChange(statements: ["ALTER TABLE \(Admin.quote(database: database, name: table)) DROP INDEX \(Admin.quote(index))"],
                         notes: ["Queries that used the index read the table another way; if it was unique, its values may repeat from now on."],
                         privilegeAdvice: "Dropping an index needs INDEX (or ALTER) on the table, which this account doesn’t have.")
    }

    // MARK: Reading

    /// The condition that keeps base tables: on MariaDB, system-versioned ones too.
    private static func baseTables(_ column: String, server: MySQLServerInfo) -> String {
        server.isMariaDB ? MariaDBMaintenance.baseTables(column) : "\(column) = 'BASE TABLE'"
    }

    /// Rows from the sys schema, with a sentence when the server doesn’t have it.
    private static func sysRows(_ sql: String, session: any MySQLSession) async throws -> [Admin.Row] {
        do {
            return try await Admin.rows(sql, session: session, refusal: Admin.refusal("Reading the sys schema", needs: "SELECT on sys and performance_schema"))
        } catch let error as any RelationalServerError where [Admin.unknownDatabaseError, Admin.missingTableError].contains(error.serverMessage.number) {
            throw DatabaseError.configuration(message: "The sys schema isn’t on this server, so PuggleDB can’t look for unused and redundant indexes.")
        }
    }

    /// Rows read on a connection of its own with `information_schema_stats_expiry` at 0, so sizes and AUTO_INCREMENT
    /// values are read anew; the connection is closed afterwards.
    private static func freshRows(_ sql: String, session: any MySQLSession) async throws -> [Admin.Row] {
        // MariaDB reads them anew each time.
        if session.server.isMariaDB { return try await Admin.rows(sql, session: session) }
        let connection = try await session.openConnection(database: "")
        do {
            _ = try await connection.execute("SET SESSION information_schema_stats_expiry = 0")
            let result = try await connection.query(sql)
            await connection.close()
            return Admin.Rows(result).all
        } catch {
            await connection.close()
            throw error
        }
    }
}
