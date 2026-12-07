import Foundation

/// The catalog's reads of `pg_catalog` and Redshift's system views, each naming its columns as SHOW names them so one
/// reader reads them all.
///
/// The `pg_catalog` reads see only the database the connection reaches, run on the leader node, and use leader-only
/// functions (`format_type`, `pg_get_viewdef`, `pg_get_constraintdef`) on catalog tables alone.
enum RedshiftCatalogStatements {
    /// A schema's tables and views (or one of them) from `pg_class`, as SHOW TABLES names its columns.
    static func catalogTables(schema: String, table: String?, sql: RedshiftCatalogSQL) -> String {
        "SELECT c.relname AS table_name, CASE c.relkind WHEN 'v' THEN 'VIEW' ELSE 'TABLE' END AS table_type, u.usename AS owner,"
            + " d.description AS remarks FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace"
            + " LEFT JOIN pg_user u ON u.usesysid = c.relowner LEFT JOIN pg_description d ON d.objoid = c.oid AND d.objsubid = 0"
            + " WHERE n.nspname = " + sql.literal(schema) + (table.map { " AND c.relname = " + sql.literal($0) } ?? "")
            + " AND c.relkind IN ('r', 'v') ORDER BY c.relname"
    }

    /// The columns of a schema's tables and views (or of one of them) from `pg_attribute`, as SHOW COLUMNS names them.
    static func catalogColumns(schema: String, table: String?, sql: RedshiftCatalogSQL) -> String {
        "SELECT c.relname AS table_name, a.attname AS column_name, a.attnum AS ordinal_position,"
            + " format_type(a.atttypid, a.atttypmod) AS data_type, CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END AS is_nullable"
            + " FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace"
            + " WHERE n.nspname = " + sql.literal(schema) + (table.map { " AND c.relname = " + sql.literal($0) } ?? "")
            + " AND c.relkind IN ('r', 'v') AND a.attnum > 0 AND NOT a.attisdropped ORDER BY c.relname, a.attnum"
    }

    /// A schema's functions and procedures (or those of one name) from `pg_proc`, as SVV_REDSHIFT_FUNCTIONS names its
    /// columns, with each one's language.
    static func catalogRoutines(schema: String, name: String?, sql: RedshiftCatalogSQL) -> String {
        "SELECT p.proname AS function_name, oidvectortypes(p.proargtypes) AS argument_type, format_type(p.prorettype, NULL) AS result_type,"
            + " l.lanname AS language FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_language l ON l.oid = p.prolang"
            + " WHERE n.nspname = " + sql.literal(schema) + (name.map { " AND p.proname = " + sql.literal($0) } ?? "") + " ORDER BY p.proname"
    }

    /// A routine's parameters from PG_PROC_INFO, PG_PROC with Redshift's modes (dg/r_PG_PROC_INFO.html): the names of
    /// all of them, OUT ones included, their modes (NULL when every one is IN), and the input types that tell overloads
    /// apart.
    static func routineParameters(schema: String, name: String, procedure: Bool, sql: RedshiftCatalogSQL) -> String {
        "SELECT p.proargnames AS argument_names, p.proargmodes AS argument_modes, oidvectortypes(p.proargtypes) AS argument_type"
            + " FROM pg_proc_info p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = " + sql.literal(schema)
            + " AND p.proname = " + sql.literal(name) + " AND p.prokind " + (procedure ? "= 'p'" : "<> 'p'")
    }

    /// One function's definition from `pg_proc`: its argument types and names, result, volatility, language and code.
    static func functionSource(schema: String, name: String, sql: RedshiftCatalogSQL) -> String {
        "SELECT p.proname AS function_name, oidvectortypes(p.proargtypes) AS argument_type, array_to_string(p.proargnames, ',') AS argument_names,"
            + " format_type(p.prorettype, NULL) AS result_type, p.provolatile AS volatility, l.lanname AS language, p.prosrc AS source"
            + " FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_language l ON l.oid = p.prolang"
            + " WHERE n.nspname = " + sql.literal(schema) + " AND p.proname = " + sql.literal(name)
    }

    /// A table's constraints from `pg_constraint`, with their names: what SHOW CONSTRAINTS leaves out (UNIQUE keys).
    static func catalogConstraints(schema: String, table: String, sql: RedshiftCatalogSQL) -> String {
        "SELECT con.conname AS constraint_name, con.contype AS constraint_type, pg_get_constraintdef(con.oid) AS definition"
            + " FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace"
            + " WHERE n.nspname = " + sql.literal(schema) + " AND c.relname = " + sql.literal(table) + " ORDER BY con.conname"
    }

    /// A materialized view's definition from `pg_get_viewdef`, which writes its CREATE MATERIALIZED VIEW
    /// (dg/materialized-view-create-sql-command.html).
    static func viewDefinition(schema: String, name: String, sql: RedshiftCatalogSQL) -> String {
        "SELECT pg_get_viewdef(c.oid, true) AS definition FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace"
            + " WHERE n.nspname = " + sql.literal(schema) + " AND c.relname = " + sql.literal(name)
    }

    /// Materialized views with their state from SVV_MV_INFO: a database's, a schema's, or one.
    static func materializedViews(database: String, schema: String?, name: String?, sql: RedshiftCatalogSQL) -> String {
        "SELECT * FROM svv_mv_info WHERE database_name = " + sql.literal(database)
            + (schema.map { " AND schema_name = " + sql.literal($0) } ?? "") + (name.map { " AND name = " + sql.literal($0) } ?? "")
            + " ORDER BY schema_name, name"
    }

    /// A table's distribution, sort key, encoding, rows and size from SVV_TABLE_INFO: the only place Redshift says a
    /// table's sort key and encodings are AUTO. Superusers see every table; it lists only tables with rows. It reads
    /// the compute nodes' block lists, so it isn't part of browsing, and a Serverless workgroup bills it.
    static func tableInfo(_ ref: RelationalObjectRef, sql: RedshiftCatalogSQL) -> String {
        "SELECT diststyle, sortkey1, sortkey_num, encoded, tbl_rows, size FROM svv_table_info WHERE \"database\" = " + sql.literal(ref.database)
            + " AND \"schema\" = " + sql.literal(ref.schema) + " AND \"table\" = " + sql.literal(ref.name)
    }
}
