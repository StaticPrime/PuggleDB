import Foundation

/// The catalog’s queries on `information_schema`, each one statement (PuggleDB sends MySQL statements one at a time),
/// filtered by database (and table) so a database with thousands of tables is read in a handful of queries. Names go in
/// as literals (`MySQLCatalogText.literal`); every column gets a lower-case alias, since MySQL 8 returns
/// `information_schema`’s own column names in upper case.
enum MySQLCatalogSQL {
    typealias Text = MySQLCatalogText

    // MARK: Databases

    /// Every database the account can see, with its defaults.
    static func databases(server: MySQLServerInfo?) -> String {
        let encryption = server.map { $0.isAtLeast(8, 0, 16) } ?? true ? "DEFAULT_ENCRYPTION" : "NULL"
        return """
            SELECT SCHEMA_NAME AS name, DEFAULT_CHARACTER_SET_NAME AS character_set, DEFAULT_COLLATION_NAME AS collation, \(encryption) AS encryption
            FROM information_schema.SCHEMATA ORDER BY SCHEMA_NAME
            """
    }

    // MARK: Objects

    /// A database’s tables and views (or only `tableType`’s), with their engines, row estimates, sizes, options and
    /// comments, in name order. The figures are the server’s cached statistics.
    static func objects(in database: String, tableTypes: [String]? = nil) -> String {
        var filter = "TABLE_SCHEMA = \(Text.literal(database))"
        if let tableTypes { filter += " AND TABLE_TYPE IN (" + tableTypes.map(Text.literal).joined(separator: ", ") + ")" }
        return """
            SELECT TABLE_NAME AS name, TABLE_TYPE AS table_type, ENGINE AS engine, TABLE_ROWS AS row_count, DATA_LENGTH AS data_length,
                   INDEX_LENGTH AS index_length, CREATE_OPTIONS AS create_options, TABLE_COMMENT AS comment
            FROM information_schema.TABLES WHERE \(filter) ORDER BY TABLE_NAME
            """
    }

    /// One table’s or view’s row of `information_schema.TABLES`, with every statistic and option.
    static func table(_ ref: RelationalObjectRef) -> String {
        """
        SELECT TABLE_NAME AS name, TABLE_TYPE AS table_type, ENGINE AS engine, ROW_FORMAT AS row_format, TABLE_ROWS AS row_count,
               AVG_ROW_LENGTH AS avg_row_length, DATA_LENGTH AS data_length, INDEX_LENGTH AS index_length, DATA_FREE AS data_free,
               AUTO_INCREMENT AS auto_increment, CREATE_TIME AS create_time, UPDATE_TIME AS update_time, TABLE_COLLATION AS collation,
               CREATE_OPTIONS AS create_options, TABLE_COMMENT AS comment
        FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name))
        """
    }

    /// Makes the session’s next reads of table statistics fresh rather than cached (and back with `DEFAULT`).
    static func statisticsExpiry(_ fresh: Bool) -> String {
        "SET SESSION information_schema_stats_expiry = " + (fresh ? "0" : "DEFAULT")
    }

    // MARK: Columns

    /// Columns in order: one table’s or view’s, or (without `table`) every table’s and view’s in the database. MariaDB’s
    /// are read its own way (`MariaDBCatalogSQL.columns`).
    static func columns(in database: String, table: String? = nil, server: MySQLServerInfo? = nil) -> String {
        if isMariaDBServer(server) { return MariaDBCatalogSQL.columns(in: database, table: table) }
        var filter = "TABLE_SCHEMA = \(Text.literal(database))"
        if let table { filter += " AND TABLE_NAME = \(Text.literal(table))" }
        return """
            SELECT TABLE_NAME AS table_name, COLUMN_NAME AS name, ORDINAL_POSITION AS position, COLUMN_DEFAULT AS column_default,
                   IS_NULLABLE AS is_nullable, DATA_TYPE AS data_type, COLUMN_TYPE AS column_type, COLUMN_KEY AS column_key, EXTRA AS extra,
                   CHARACTER_SET_NAME AS character_set, COLLATION_NAME AS collation, COLUMN_COMMENT AS comment,
                   GENERATION_EXPRESSION AS generation_expression, SRS_ID AS srs_id
            FROM information_schema.COLUMNS WHERE \(filter) ORDER BY TABLE_NAME, ORDINAL_POSITION
            """
    }

    // MARK: Keys, indexes and constraints

    /// One table’s index parts, PRIMARY first. `EXPRESSION` (functional parts) needs 8.0.13.
    static func indexes(_ ref: RelationalObjectRef, server: MySQLServerInfo?) -> String {
        if isMariaDBServer(server) { return MariaDBCatalogSQL.indexes(ref) }
        let expression = server.map(\.supportsFunctionalIndexes) ?? true ? "EXPRESSION" : "NULL"
        return """
            SELECT INDEX_NAME AS index_name, NON_UNIQUE AS non_unique, SEQ_IN_INDEX AS seq, COLUMN_NAME AS column_name, COLLATION AS collation,
                   SUB_PART AS sub_part, INDEX_TYPE AS index_type, IS_VISIBLE AS is_visible, \(expression) AS expression, INDEX_COMMENT AS comment,
                   CARDINALITY AS cardinality
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name))
            ORDER BY INDEX_NAME = 'PRIMARY' DESC, INDEX_NAME, SEQ_IN_INDEX
            """
    }

    /// Foreign keys’ columns with where they point and what they do: one table’s, or (without `table`) every table’s in
    /// the database.
    static func foreignKeys(in database: String, table: String? = nil) -> String {
        var filter = "k.TABLE_SCHEMA = \(Text.literal(database))"
        if let table { filter += " AND k.TABLE_NAME = \(Text.literal(table))" }
        return """
            SELECT k.TABLE_NAME AS table_name, k.CONSTRAINT_NAME AS name, k.COLUMN_NAME AS column_name, k.ORDINAL_POSITION AS position,
                   k.REFERENCED_TABLE_SCHEMA AS referenced_schema, k.REFERENCED_TABLE_NAME AS referenced_table,
                   k.REFERENCED_COLUMN_NAME AS referenced_column, r.UPDATE_RULE AS update_rule, r.DELETE_RULE AS delete_rule
            FROM information_schema.KEY_COLUMN_USAGE AS k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS AS r
              ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME AND r.TABLE_NAME = k.TABLE_NAME
            WHERE \(filter) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """
    }

    /// The foreign keys in any database that point at a table.
    static func referencingKeys(_ ref: RelationalObjectRef) -> String {
        """
        SELECT TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name, CONSTRAINT_NAME AS name, COLUMN_NAME AS column_name,
               REFERENCED_COLUMN_NAME AS referenced_column, ORDINAL_POSITION AS position
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE REFERENCED_TABLE_SCHEMA = \(Text.literal(ref.database)) AND REFERENCED_TABLE_NAME = \(Text.literal(ref.name))
        ORDER BY TABLE_SCHEMA, TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
        """
    }

    /// One table’s CHECK constraints (8.0.16), with whether each is enforced; MariaDB’s its own way
    /// (`MariaDBCatalogSQL.checks`).
    static func checks(_ ref: RelationalObjectRef, server: MySQLServerInfo? = nil) -> String {
        if isMariaDBServer(server) { return MariaDBCatalogSQL.checks(ref) }
        return """
        SELECT t.CONSTRAINT_NAME AS name, t.ENFORCED AS enforced, c.CHECK_CLAUSE AS check_clause
        FROM information_schema.TABLE_CONSTRAINTS AS t
        JOIN information_schema.CHECK_CONSTRAINTS AS c ON c.CONSTRAINT_SCHEMA = t.CONSTRAINT_SCHEMA AND c.CONSTRAINT_NAME = t.CONSTRAINT_NAME
        WHERE t.TABLE_SCHEMA = \(Text.literal(ref.database)) AND t.TABLE_NAME = \(Text.literal(ref.name)) AND t.CONSTRAINT_TYPE = 'CHECK'
        ORDER BY t.CONSTRAINT_NAME
        """
    }

    /// Triggers in firing order: one table’s, or (without `table`) every table’s in the database.
    static func triggers(in database: String, table: String? = nil) -> String {
        var filter = "TRIGGER_SCHEMA = \(Text.literal(database))"
        if let table { filter += " AND EVENT_OBJECT_TABLE = \(Text.literal(table))" }
        return """
            SELECT TRIGGER_NAME AS name, EVENT_OBJECT_TABLE AS table_name, EVENT_MANIPULATION AS event, ACTION_TIMING AS timing,
                   ACTION_ORDER AS action_order, ACTION_STATEMENT AS body, DEFINER AS definer, SQL_MODE AS sql_mode, CREATED AS created
            FROM information_schema.TRIGGERS WHERE \(filter)
            ORDER BY EVENT_OBJECT_TABLE, ACTION_TIMING DESC, FIELD(EVENT_MANIPULATION, 'INSERT', 'UPDATE', 'DELETE'), ACTION_ORDER
            """
    }

    /// One table’s partitions and subpartitions, in order.
    static func partitions(_ ref: RelationalObjectRef) -> String {
        """
        SELECT PARTITION_NAME AS name, SUBPARTITION_NAME AS subpartition, PARTITION_ORDINAL_POSITION AS position,
               SUBPARTITION_ORDINAL_POSITION AS sub_position, PARTITION_METHOD AS method, SUBPARTITION_METHOD AS sub_method,
               PARTITION_EXPRESSION AS expression, SUBPARTITION_EXPRESSION AS sub_expression, PARTITION_DESCRIPTION AS description,
               TABLE_ROWS AS row_count, DATA_LENGTH AS data_length, INDEX_LENGTH AS index_length, PARTITION_COMMENT AS comment
        FROM information_schema.PARTITIONS
        WHERE TABLE_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name)) AND PARTITION_NAME IS NOT NULL
        ORDER BY PARTITION_ORDINAL_POSITION, SUBPARTITION_ORDINAL_POSITION
        """
    }

    /// One view’s row of `information_schema.VIEWS`.
    static func view(_ ref: RelationalObjectRef) -> String {
        """
        SELECT CHECK_OPTION AS check_option, IS_UPDATABLE AS is_updatable, DEFINER AS definer, SECURITY_TYPE AS security_type
        FROM information_schema.VIEWS WHERE TABLE_SCHEMA = \(Text.literal(ref.database)) AND TABLE_NAME = \(Text.literal(ref.name))
        """
    }

    /// The instant changes made to an InnoDB table since its last rebuild (8.0.29; needs PROCESS). The name is matched as
    /// InnoDB keeps it, partitions included, so it’s asked only for plain names.
    static func rowVersions(_ ref: RelationalObjectRef) -> String {
        let name = ref.database + "/" + ref.name
        return """
            SELECT MAX(TOTAL_ROW_VERSIONS) AS row_versions FROM information_schema.INNODB_TABLES
            WHERE NAME = \(Text.literal(name)) OR NAME LIKE \(Text.literal(Text.likeEscaped(name) + "#p#%")) ESCAPE '!'
            """
    }

    /// Each index’s size in bytes, from InnoDB’s persistent statistics (needs SELECT on `mysql.innodb_index_stats`).
    static func indexSizes(_ ref: RelationalObjectRef) -> String {
        """
        SELECT index_name AS index_name, SUM(stat_value) * @@innodb_page_size AS bytes FROM mysql.innodb_index_stats
        WHERE database_name = \(Text.literal(ref.database)) AND stat_name = 'size'
          AND (table_name = \(Text.literal(ref.name)) OR table_name LIKE \(Text.literal(Text.likeEscaped(ref.name) + "#p#%")) ESCAPE '!')
        GROUP BY index_name
        """
    }

    /// How often each index was read since the server’s statistics were reset (the Performance Schema).
    static func indexReads(_ ref: RelationalObjectRef) -> String {
        """
        SELECT INDEX_NAME AS index_name, COUNT_READ AS read_count FROM performance_schema.table_io_waits_summary_by_index_usage
        WHERE OBJECT_SCHEMA = \(Text.literal(ref.database)) AND OBJECT_NAME = \(Text.literal(ref.name)) AND INDEX_NAME IS NOT NULL
        """
    }

    // MARK: Routines and events

    /// A database’s procedures and functions (or only `type`’s), by name.
    static func routines(in database: String, type: String? = nil, name: String? = nil) -> String {
        var filter = "ROUTINE_SCHEMA = \(Text.literal(database))"
        if let type { filter += " AND ROUTINE_TYPE = \(Text.literal(type))" }
        if let name { filter += " AND ROUTINE_NAME = \(Text.literal(name))" }
        return """
            SELECT ROUTINE_NAME AS name, ROUTINE_TYPE AS routine_type, DTD_IDENTIFIER AS returns, ROUTINE_COMMENT AS comment, DEFINER AS definer,
                   SECURITY_TYPE AS security_type, IS_DETERMINISTIC AS is_deterministic, SQL_DATA_ACCESS AS data_access, SQL_MODE AS sql_mode,
                   CREATED AS created, LAST_ALTERED AS last_altered, EXTERNAL_LANGUAGE AS language
            FROM information_schema.ROUTINES WHERE \(filter) ORDER BY ROUTINE_NAME, ROUTINE_TYPE
            """
    }

    /// The parameters of a database’s routines (or one routine’s), in order; a function’s return value is position 0.
    static func parameters(in database: String, routine: String? = nil, type: String? = nil) -> String {
        var filter = "SPECIFIC_SCHEMA = \(Text.literal(database))"
        if let routine { filter += " AND SPECIFIC_NAME = \(Text.literal(routine))" }
        if let type { filter += " AND ROUTINE_TYPE = \(Text.literal(type))" }
        return """
            SELECT SPECIFIC_NAME AS routine, ROUTINE_TYPE AS routine_type, ORDINAL_POSITION AS position, PARAMETER_MODE AS mode,
                   PARAMETER_NAME AS name, DTD_IDENTIFIER AS type
            FROM information_schema.PARAMETERS WHERE \(filter) ORDER BY SPECIFIC_NAME, ROUTINE_TYPE, ORDINAL_POSITION
            """
    }

    /// A database’s events (or one), by name.
    static func events(in database: String, name: String? = nil) -> String {
        var filter = "EVENT_SCHEMA = \(Text.literal(database))"
        if let name { filter += " AND EVENT_NAME = \(Text.literal(name))" }
        return """
            SELECT EVENT_NAME AS name, DEFINER AS definer, TIME_ZONE AS time_zone, EVENT_TYPE AS event_type, EXECUTE_AT AS execute_at,
                   INTERVAL_VALUE AS interval_value, INTERVAL_FIELD AS interval_field, STARTS AS starts, ENDS AS ends, STATUS AS status,
                   ON_COMPLETION AS on_completion, EVENT_COMMENT AS comment, EVENT_DEFINITION AS body, LAST_EXECUTED AS last_executed,
                   SQL_MODE AS sql_mode
            FROM information_schema.EVENTS WHERE \(filter) ORDER BY EVENT_NAME
            """
    }

    // MARK: Dependencies

    /// What views use (tables and views) in a database: every view’s, or one view’s, or (with `usedTable`) the views
    /// anywhere that use one table or view (8.0.13).
    static func viewTableUsage(in database: String, view: String? = nil, usedTable: RelationalObjectRef? = nil) -> String {
        var filter: String
        if let usedTable {
            filter = "TABLE_SCHEMA = \(Text.literal(usedTable.database)) AND TABLE_NAME = \(Text.literal(usedTable.name))"
        } else {
            filter = "VIEW_SCHEMA = \(Text.literal(database))"
            if let view { filter += " AND VIEW_NAME = \(Text.literal(view))" }
        }
        return """
            SELECT VIEW_SCHEMA AS view_schema, VIEW_NAME AS view_name, TABLE_SCHEMA AS table_schema, TABLE_NAME AS table_name
            FROM information_schema.VIEW_TABLE_USAGE WHERE \(filter) ORDER BY VIEW_SCHEMA, VIEW_NAME, TABLE_SCHEMA, TABLE_NAME
            """
    }

    /// The functions views use in a database: every view’s, or one view’s, or (with `usedRoutine`) the views anywhere that
    /// use one function (8.0.13).
    static func viewRoutineUsage(in database: String, view: String? = nil, usedRoutine: (database: String, name: String)? = nil) -> String {
        var filter: String
        if let usedRoutine {
            filter = "SPECIFIC_SCHEMA = \(Text.literal(usedRoutine.database)) AND SPECIFIC_NAME = \(Text.literal(usedRoutine.name))"
        } else {
            filter = "TABLE_SCHEMA = \(Text.literal(database))"
            if let view { filter += " AND TABLE_NAME = \(Text.literal(view))" }
        }
        return """
            SELECT TABLE_SCHEMA AS view_schema, TABLE_NAME AS view_name, SPECIFIC_SCHEMA AS routine_schema, SPECIFIC_NAME AS routine_name
            FROM information_schema.VIEW_ROUTINE_USAGE WHERE \(filter) ORDER BY TABLE_SCHEMA, TABLE_NAME
            """
    }

    // MARK: Definitions

    /// `SHOW CREATE TABLE`, `SHOW CREATE VIEW` and the rest, for an object in a database.
    static func showCreate(_ kind: String, database: String, name: String) -> String {
        "SHOW CREATE \(kind) \(Text.qualified(database, name))"
    }

    /// `SHOW CREATE DATABASE`.
    static func showCreateDatabase(_ name: String) -> String {
        "SHOW CREATE DATABASE \(Text.quote(name))"
    }

    /// The exact count of a table’s or view’s rows.
    static func exactCount(_ ref: RelationalObjectRef) -> String {
        "SELECT COUNT(*) AS row_count FROM \(Text.qualified(ref))"
    }

    // MARK: Accounts

    /// Every account with what tells users and roles apart (a role is a locked account with an expired, empty password,
    /// or one granted to someone), read from the `mysql` system schema.
    static let accounts = """
        SELECT u.User AS user, u.Host AS host, u.account_locked AS account_locked, u.password_expired AS password_expired, u.plugin AS plugin,
               u.authentication_string = '' AS empty_password,
               EXISTS (SELECT 1 FROM mysql.role_edges AS e WHERE e.FROM_USER = u.User AND e.FROM_HOST = u.Host) AS is_granted
        FROM mysql.user AS u ORDER BY u.User, u.Host
        """
}
