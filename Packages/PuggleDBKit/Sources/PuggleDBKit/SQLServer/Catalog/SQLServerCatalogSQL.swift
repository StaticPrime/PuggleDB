import Foundation

/// The catalog reader’s queries, for SQL Server 2017 to 2025, Azure SQL Database and Managed Instance. Columns that
/// only some servers have are asked for only when the server has them (`SQLServerCatalogFeatures`); names come in as
/// parameters (`@name` as `[schema].[name]` for `OBJECT_ID`, `@schema` for a schema), never as text in the statement.
/// Reads that need a permission many logins lack (sizes from DMVs, index usage) are guarded with `HAS_PERMS_BY_NAME`,
/// so a login without it gets the rest rather than an error. Nothing here writes, sets options or makes temporary
/// tables, so every query also runs on a read-only connection.
enum SQLServerCatalogSQL {
    // MARK: Pieces

    /// `1` for objects that the server or its tools made: shipped with the server, or marked as a tool’s own
    /// (`microsoft_database_tools_support`, which diagrams’ table and procedures carry).
    static func isToolsObject(_ object: String = "o") -> String {
        """
        CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.extended_properties AS tp WHERE tp.class = 1 AND tp.major_id = \(object).object_id \
        AND tp.minor_id = 0 AND tp.name = N'microsoft_database_tools_support') THEN 1 ELSE 0 END AS bit)
        """
    }

    /// An object’s MS_Description, joined as `alias`.
    static func description(_ alias: String, objectClass: Int, major: String, minor: String = "0") -> String {
        """
        LEFT JOIN sys.extended_properties AS \(alias) ON \(alias).class = \(objectClass) AND \(alias).major_id = \(major) \
        AND \(alias).minor_id = \(minor) AND \(alias).name = N'MS_Description'
        """
    }

    /// The join from partitions to their allocation units (LOB data belongs to the partition, the rest to its heap or
    /// B-tree).
    static let allocationJoin = "JOIN sys.allocation_units AS au ON au.container_id = CASE au.type WHEN 2 THEN p.partition_id ELSE p.hobt_id END"

    /// The condition for reading DMVs that need server or database state: VIEW SERVER STATE on SQL Server and Managed
    /// Instance, VIEW DATABASE STATE on Azure SQL Database.
    static func canViewState(isAzureSQLDatabase: Bool) -> String {
        isAzureSQLDatabase ? "HAS_PERMS_BY_NAME(NULL, N'DATABASE', N'VIEW DATABASE STATE') = 1" : "HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') = 1"
    }

    /// The type columns `SQLServerCatalogTypes.columnType` reads, for `sys.columns` or `sys.parameters` as `c` joined to
    /// `sys.types` as `ut`.
    static func typeColumns(_ c: String = "c", features: SQLServerCatalogFeatures, vector: Bool = true) -> String {
        let vectorColumns = vector && features.vectorColumns
            ? "\(c).vector_dimensions, \(c).vector_base_type_desc AS vector_base_type"
            : "CAST(NULL AS int) AS vector_dimensions, CAST(NULL AS nvarchar(60)) AS vector_base_type"
        return """
            TYPE_NAME(\(c).user_type_id) AS type_name, TYPE_NAME(\(c).system_type_id) AS system_type_name, \
            ut.is_user_defined AS type_is_user_defined, ut.is_assembly_type AS type_is_assembly, ut.is_table_type AS type_is_table, \
            SCHEMA_NAME(ut.schema_id) AS type_schema, \(c).max_length, \(c).precision, \(c).scale, \(vectorColumns)
            """
    }

    // MARK: Schemas

    static let schemas = """
        SELECT s.schema_id, s.name, USER_NAME(s.principal_id) AS owner, CAST(ep.value AS nvarchar(max)) AS comment
        FROM sys.schemas AS s
        \(description("ep", objectClass: 3, major: "s.schema_id"))
        ORDER BY s.name
        """

    // MARK: Objects

    /// What an object list reads besides each object’s identity and kind.
    struct ObjectOptions: Hashable, Sendable {
        /// System objects too (`sys.all_objects`), rather than only those in user schemas (`sys.objects`).
        var includesSystem = true
        /// The `sys.objects.type` codes to list.
        var types = ["U", "ET", "V", "SN", "SO"]
        /// More conditions, ANDed with the types; "" for none.
        var filter = ""
        /// Row estimates from `sys.partitions`.
        var rows = true
        /// Reserved bytes from `sys.allocation_units`.
        var sizes = false
        var comments = true
        var order = "s.name, o.name"
    }

    /// Objects with what decides their kind, traits and place in the explorer: the table flags, ledger kinds, the
    /// temporal table a history table belongs to, encrypted views, partitioning, a synonym’s target and a sequence’s
    /// type.
    static func objects(_ options: ObjectOptions, features: SQLServerCatalogFeatures) -> String {
        let ledger = features.ledger
            ? "t.ledger_type, t.is_dropped_ledger_table, v.ledger_view_type, v.is_dropped_ledger_view"
            : "CAST(NULL AS tinyint) AS ledger_type, CAST(0 AS bit) AS is_dropped_ledger_table, CAST(NULL AS tinyint) AS ledger_view_type, CAST(0 AS bit) AS is_dropped_ledger_view"
        let types = options.types.map { "'\($0)'" }.joined(separator: ", ")
        var joins = """
            LEFT JOIN sys.tables AS t ON t.object_id = o.object_id
            LEFT JOIN sys.tables AS h ON h.object_id = t.history_table_id
            LEFT JOIN sys.tables AS hp ON hp.history_table_id = o.object_id
            LEFT JOIN sys.views AS v ON v.object_id = o.object_id
            LEFT JOIN sys.all_sql_modules AS m ON m.object_id = o.object_id
            LEFT JOIN sys.synonyms AS sn ON sn.object_id = o.object_id
            LEFT JOIN sys.sequences AS sq ON sq.object_id = o.object_id
            """
        if options.rows {
            joins += "\nLEFT JOIN (SELECT p.object_id, SUM(p.rows) AS row_count FROM sys.partitions AS p WHERE p.index_id IN (0, 1) GROUP BY p.object_id) AS r ON r.object_id = o.object_id"
        }
        if options.sizes {
            joins += "\nLEFT JOIN (SELECT p.object_id, SUM(au.total_pages) AS total_pages FROM sys.partitions AS p \(allocationJoin) GROUP BY p.object_id) AS z ON z.object_id = o.object_id"
        }
        if options.comments {
            joins += "\n" + description("ep", objectClass: 1, major: "o.object_id")
        }
        return """
            SELECT o.object_id, s.name AS schema_name, o.name, RTRIM(o.type) AS type, o.create_date, o.modify_date,
                   USER_NAME(COALESCE(o.principal_id, s.principal_id)) AS owner, o.is_ms_shipped, \(isToolsObject()) AS is_tools_object,
                   t.is_memory_optimized, t.durability_desc, t.temporal_type, t.is_external, t.is_node, t.is_edge, t.is_filetable, \(ledger),
                   SCHEMA_NAME(h.schema_id) AS history_schema, h.name AS history_name,
                   SCHEMA_NAME(hp.schema_id) AS history_parent_schema, hp.name AS history_parent_name,
                   CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.indexes AS pi JOIN sys.partition_schemes AS ps ON ps.data_space_id = pi.data_space_id
                                          WHERE pi.object_id = o.object_id AND pi.index_id IN (0, 1)) THEN 1 ELSE 0 END AS bit) AS is_partitioned,
                   sn.base_object_name, TYPE_NAME(sq.user_type_id) AS sequence_type,
                   \(options.rows ? "r.row_count" : "CAST(NULL AS bigint) AS row_count"),
                   \(options.sizes ? "z.total_pages * CAST(8192 AS bigint) AS total_size" : "CAST(NULL AS bigint) AS total_size"),
                   \(options.comments ? "CAST(ep.value AS nvarchar(max)) AS comment" : "CAST(NULL AS nvarchar(max)) AS comment")
            FROM \(options.includesSystem ? "sys.all_objects" : "sys.objects") AS o
            JOIN sys.schemas AS s ON s.schema_id = o.schema_id
            \(joins)
            WHERE o.type IN (\(types))\(options.filter.isEmpty ? "" : " AND " + options.filter)
            ORDER BY \(options.order)
            """
    }

    // MARK: Columns

    /// Columns with every property: their types, nullability, defaults (named, or bound with `sp_bindefault`), identity,
    /// computation, row version, generated-always kind, hidden, sparse, column set, ROWGUIDCOL, FILESTREAM, XML schema,
    /// masking, Always Encrypted, graph and ledger kinds, collation, description, primary key membership and
    /// single-column foreign keys. `filter` picks the rows (a condition on `c` and `o`). Graph tables’ internal columns
    /// are left out (their `$node_id`, `$from_id` and `$to_id` columns stay), and so are ledger columns that were
    /// dropped.
    static func columns(filter: String, features: SQLServerCatalogFeatures) -> String {
        let ledger = features.ledger
            ? "c.ledger_view_column_type, c.is_dropped_ledger_column"
            : "CAST(NULL AS tinyint) AS ledger_view_column_type, CAST(0 AS bit) AS is_dropped_ledger_column"
        return """
            SELECT o.name AS object_name, c.column_id, c.name, \(typeColumns(features: features)),
                   c.collation_name, c.is_nullable, c.is_identity, c.is_computed, c.is_sparse, c.is_column_set, c.is_rowguidcol, c.is_filestream,
                   c.is_xml_document, SCHEMA_NAME(xc.schema_id) AS xml_collection_schema, xc.name AS xml_collection,
                   c.generated_always_type, c.is_hidden, c.is_masked, mc.masking_function, c.encryption_type_desc, cek.name AS encryption_key,
                   c.encryption_algorithm_name, c.graph_type, \(ledger),
                   dc.name AS default_name, dc.definition AS default_definition,
                   CASE WHEN dc.object_id IS NULL AND c.default_object_id <> 0
                        THEN OBJECT_SCHEMA_NAME(c.default_object_id) + N'.' + OBJECT_NAME(c.default_object_id) END AS bound_default,
                   CASE WHEN dc.object_id IS NULL AND c.default_object_id <> 0 THEN OBJECT_DEFINITION(c.default_object_id) END AS bound_default_definition,
                   CASE WHEN c.rule_object_id <> 0 THEN OBJECT_SCHEMA_NAME(c.rule_object_id) + N'.' + OBJECT_NAME(c.rule_object_id) END AS bound_rule,
                   cc.definition AS computed_definition, cc.is_persisted,
                   CAST(ic.seed_value AS decimal(38, 0)) AS identity_seed, CAST(ic.increment_value AS decimal(38, 0)) AS identity_increment,
                   CAST(ic.last_value AS decimal(38, 0)) AS identity_last_value, ic.is_not_for_replication AS identity_not_for_replication,
                   CAST(ep.value AS nvarchar(max)) AS comment,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.index_columns AS pic
                                          JOIN sys.indexes AS pix ON pix.object_id = pic.object_id AND pix.index_id = pic.index_id
                                          WHERE pix.is_primary_key = 1 AND pic.object_id = c.object_id AND pic.column_id = c.column_id
                                            AND pic.key_ordinal > 0) THEN 1 ELSE 0 END AS bit) AS in_primary_key,
                   CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_key_columns AS anyfk
                                          WHERE anyfk.parent_object_id = c.object_id AND anyfk.parent_column_id = c.column_id)
                             THEN 1 ELSE 0 END AS bit) AS in_foreign_key,
                   fk.referenced_schema, fk.referenced_table, fk.referenced_column
            FROM sys.all_columns AS c
            JOIN sys.all_objects AS o ON o.object_id = c.object_id
            JOIN sys.types AS ut ON ut.user_type_id = c.user_type_id
            LEFT JOIN sys.xml_schema_collections AS xc ON xc.xml_collection_id = c.xml_collection_id AND c.xml_collection_id <> 0
            LEFT JOIN sys.default_constraints AS dc ON dc.object_id = c.default_object_id
            LEFT JOIN sys.computed_columns AS cc ON cc.object_id = c.object_id AND cc.column_id = c.column_id
            LEFT JOIN sys.identity_columns AS ic ON ic.object_id = c.object_id AND ic.column_id = c.column_id
            LEFT JOIN sys.masked_columns AS mc ON mc.object_id = c.object_id AND mc.column_id = c.column_id
            LEFT JOIN sys.column_encryption_keys AS cek ON cek.column_encryption_key_id = c.column_encryption_key_id
            \(description("ep", objectClass: 1, major: "c.object_id", minor: "c.column_id"))
            OUTER APPLY (SELECT TOP (1) SCHEMA_NAME(rt.schema_id) AS referenced_schema, rt.name AS referenced_table,
                                COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
                         FROM sys.foreign_key_columns AS fkc
                         JOIN sys.foreign_keys AS f ON f.object_id = fkc.constraint_object_id
                         JOIN sys.objects AS rt ON rt.object_id = fkc.referenced_object_id
                         WHERE fkc.parent_object_id = c.object_id AND fkc.parent_column_id = c.column_id
                           AND NOT EXISTS (SELECT 1 FROM sys.foreign_key_columns AS other
                                           WHERE other.constraint_object_id = fkc.constraint_object_id AND other.constraint_column_id > 1)
                         ORDER BY f.name) AS fk
            WHERE \(filter) AND ISNULL(c.graph_type, 0) NOT IN (1, 3, 4, 6, 7)\(features.ledger ? " AND c.is_dropped_ledger_column = 0" : "")
            ORDER BY o.name, c.column_id
            """
    }

    /// One object’s columns: `@name` names it; a synonym stands for the object it names in this database. The first
    /// result says whether the object is there (`object_id`) and whose columns follow (`column_object_id`, nil for a
    /// synonym of something elsewhere).
    static func objectColumns(features: SQLServerCatalogFeatures) -> String {
        """
        DECLARE @id int = OBJECT_ID(@name);
        DECLARE @columns_of int = @id;
        IF EXISTS (SELECT 1 FROM sys.synonyms AS sn WHERE sn.object_id = @id)
            SELECT @columns_of = CASE WHEN PARSENAME(sn.base_object_name, 4) IS NULL
                                       AND (PARSENAME(sn.base_object_name, 3) IS NULL OR PARSENAME(sn.base_object_name, 3) = DB_NAME())
                                      THEN OBJECT_ID(sn.base_object_name) END
            FROM sys.synonyms AS sn WHERE sn.object_id = @id;
        SELECT @id AS object_id, @columns_of AS column_object_id;
        \(columns(filter: "c.object_id = @columns_of", features: features));
        """
    }

    // MARK: Details

    /// The result sets of `details`, in order.
    enum DetailsResult: Int, CaseIterable {
        case object, columns, indexes, indexColumns, keyConstraints, foreignKeys, foreignKeyColumns, checks, defaults, edgeConstraints, edgeClauses
        case triggers, triggerEvents, referencedBy, referencedByColumns, indexUsage, sizes, memorySizes, periods, external, changeTracking
    }

    /// Everything about one table or view in one batch, `@name` naming it: the object with its storage, columns,
    /// indexes and their columns, keys, foreign keys, checks, defaults, edge constraints, triggers, the foreign keys
    /// that point at it, index use, sizes, the temporal period, an external table’s source and change tracking.
    static func details(features: SQLServerCatalogFeatures, isAzureSQLDatabase: Bool) -> String {
        let ledger = features.ledger
            ? "t.ledger_type, t.is_dropped_ledger_table, v.ledger_view_type, OBJECT_SCHEMA_NAME(t.ledger_view_id) AS ledger_view_schema, OBJECT_NAME(t.ledger_view_id) AS ledger_view_name"
            : "CAST(NULL AS tinyint) AS ledger_type, CAST(0 AS bit) AS is_dropped_ledger_table, CAST(NULL AS tinyint) AS ledger_view_type, CAST(NULL AS sysname) AS ledger_view_schema, CAST(NULL AS sysname) AS ledger_view_name"
        let sequentialKey = features.sequentialKey ? "i.optimize_for_sequential_key" : "CAST(0 AS bit) AS optimize_for_sequential_key"
        let vectorIndex = features.vectorIndexes ? "vi.vector_index_type, vi.distance_metric" : "CAST(NULL AS nvarchar(60)) AS vector_index_type, CAST(NULL AS nvarchar(60)) AS distance_metric"
        let jsonIndex = features.jsonIndexes ? "ji.optimize_for_array_search" : "CAST(NULL AS bit) AS optimize_for_array_search"
        var indexJoins = ""
        if features.vectorIndexes { indexJoins += "\nLEFT JOIN sys.vector_indexes AS vi ON vi.object_id = i.object_id AND vi.index_id = i.index_id" }
        if features.jsonIndexes { indexJoins += "\nLEFT JOIN sys.json_indexes AS ji ON ji.object_id = i.object_id AND ji.index_id = i.index_id" }
        let orderedColumnstore = features.orderedColumnstore ? "ic.column_store_order_ordinal" : "CAST(0 AS tinyint) AS column_store_order_ordinal"
        let edges = features.edgeConstraints
            ? """
              SELECT ec.object_id, ec.name, ec.is_disabled, ec.is_not_trusted, ec.delete_referential_action_desc, CAST(ep.value AS nvarchar(max)) AS comment
              FROM sys.edge_constraints AS ec
              \(description("ep", objectClass: 1, major: "ec.object_id"))
              WHERE ec.parent_object_id = @id
              ORDER BY ec.name;
              SELECT ecc.object_id, ecc.clause_number, SCHEMA_NAME(f.schema_id) AS from_schema, f.name AS from_name,
                     SCHEMA_NAME(dst.schema_id) AS to_schema, dst.name AS to_name
              FROM sys.edge_constraint_clauses AS ecc
              JOIN sys.edge_constraints AS ec ON ec.object_id = ecc.object_id
              JOIN sys.objects AS f ON f.object_id = ecc.from_object_id
              JOIN sys.objects AS dst ON dst.object_id = ecc.to_object_id
              WHERE ec.parent_object_id = @id
              ORDER BY ecc.object_id, ecc.clause_number;
              """
            : """
              SELECT CAST(NULL AS int) AS object_id, CAST(NULL AS sysname) AS name, CAST(0 AS bit) AS is_disabled, CAST(0 AS bit) AS is_not_trusted,
                     CAST(NULL AS nvarchar(60)) AS delete_referential_action_desc, CAST(NULL AS nvarchar(max)) AS comment WHERE 1 = 0;
              SELECT CAST(NULL AS int) AS object_id, CAST(NULL AS int) AS clause_number, CAST(NULL AS sysname) AS from_schema, CAST(NULL AS sysname) AS from_name,
                     CAST(NULL AS sysname) AS to_schema, CAST(NULL AS sysname) AS to_name WHERE 1 = 0;
              """
        let external = isAzureSQLDatabase || features.engineEdition == .sqlDatabase
            ? "SELECT et.location, ds.name AS data_source, CAST(NULL AS sysname) AS file_format FROM sys.external_tables AS et LEFT JOIN sys.external_data_sources AS ds ON ds.data_source_id = et.data_source_id WHERE et.object_id = @id;"
            : """
              SELECT et.location, ds.name AS data_source, ff.name AS file_format
              FROM sys.external_tables AS et
              LEFT JOIN sys.external_data_sources AS ds ON ds.data_source_id = et.data_source_id
              LEFT JOIN sys.external_file_formats AS ff ON ff.file_format_id = et.file_format_id
              WHERE et.object_id = @id;
              """
        return """
            DECLARE @id int = OBJECT_ID(@name);
            SELECT o.object_id, s.name AS schema_name, o.name, RTRIM(o.type) AS type, o.create_date, o.modify_date,
                   USER_NAME(COALESCE(o.principal_id, s.principal_id)) AS owner, o.is_ms_shipped, \(isToolsObject()) AS is_tools_object,
                   t.is_memory_optimized, t.durability_desc, t.temporal_type, t.is_external, t.is_node, t.is_edge, t.is_filetable, \(ledger),
                   SCHEMA_NAME(h.schema_id) AS history_schema, h.name AS history_name,
                   SCHEMA_NAME(hp.schema_id) AS history_parent_schema, hp.name AS history_parent_name,
                   t.history_retention_period, t.history_retention_period_unit_desc, t.lock_escalation_desc, t.is_tracked_by_cdc, t.is_replicated,
                   t.text_in_row_limit, t.large_value_types_out_of_row,
                   m.definition AS view_definition, CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
                   m.is_schema_bound, v.with_check_option, OBJECTPROPERTY(o.object_id, 'IsIndexed') AS is_indexed,
                   ds.name AS data_space, ds.type AS data_space_type, pc.name AS partition_column, lob.name AS lob_data_space,
                   fs.name AS filestream_data_space, (SELECT COUNT(*) FROM sys.partitions AS pp WHERE pp.object_id = o.object_id AND pp.index_id IN (0, 1)) AS partition_count,
                   (SELECT TOP (1) pp.data_compression_desc FROM sys.partitions AS pp WHERE pp.object_id = o.object_id AND pp.index_id IN (0, 1)
                    ORDER BY pp.partition_number) AS data_compression,
                   (SELECT COUNT(DISTINCT pp.data_compression) FROM sys.partitions AS pp WHERE pp.object_id = o.object_id AND pp.index_id IN (0, 1)) AS compression_kinds,
                   (SELECT SUM(pp.rows) FROM sys.partitions AS pp WHERE pp.object_id = o.object_id AND pp.index_id IN (0, 1)) AS row_count,
                   CAST(DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS nvarchar(128)) AS database_collation,
                   CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.all_objects AS o
            JOIN sys.schemas AS s ON s.schema_id = o.schema_id
            LEFT JOIN sys.tables AS t ON t.object_id = o.object_id
            LEFT JOIN sys.tables AS h ON h.object_id = t.history_table_id
            LEFT JOIN sys.tables AS hp ON hp.history_table_id = o.object_id
            LEFT JOIN sys.views AS v ON v.object_id = o.object_id
            LEFT JOIN sys.all_sql_modules AS m ON m.object_id = o.object_id
            LEFT JOIN sys.indexes AS bi ON bi.object_id = o.object_id AND bi.index_id IN (0, 1)
            LEFT JOIN sys.data_spaces AS ds ON ds.data_space_id = bi.data_space_id
            LEFT JOIN sys.index_columns AS pic ON pic.object_id = bi.object_id AND pic.index_id = bi.index_id AND pic.partition_ordinal = 1
            LEFT JOIN sys.all_columns AS pc ON pc.object_id = pic.object_id AND pc.column_id = pic.column_id
            LEFT JOIN sys.data_spaces AS lob ON lob.data_space_id = t.lob_data_space_id
            LEFT JOIN sys.data_spaces AS fs ON fs.data_space_id = t.filestream_data_space_id
            \(description("ep", objectClass: 1, major: "o.object_id"))
            WHERE o.object_id = @id;
            \(columns(filter: "c.object_id = @id", features: features));
            SELECT i.index_id, i.name, i.type, i.type_desc, i.is_unique, i.is_primary_key, i.is_unique_constraint, i.is_disabled, i.has_filter,
                   i.filter_definition, i.fill_factor, i.is_padded, i.ignore_dup_key, i.allow_row_locks, i.allow_page_locks, \(sequentialKey),
                   i.compression_delay, ds.name AS data_space, ds.type AS data_space_type, xi.xml_index_type, xi.secondary_type_desc,
                   pxi.name AS primary_xml_index, hi.bucket_count, si.tessellation_scheme, \(vectorIndex), \(jsonIndex),
                   (SELECT TOP (1) pp.data_compression_desc FROM sys.partitions AS pp WHERE pp.object_id = i.object_id AND pp.index_id = i.index_id
                    ORDER BY pp.partition_number) AS data_compression,
                   (SELECT COUNT(DISTINCT pp.data_compression) FROM sys.partitions AS pp WHERE pp.object_id = i.object_id AND pp.index_id = i.index_id) AS compression_kinds,
                   sz.used_pages * CAST(8192 AS bigint) AS size, CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.indexes AS i
            LEFT JOIN sys.data_spaces AS ds ON ds.data_space_id = i.data_space_id
            LEFT JOIN sys.xml_indexes AS xi ON xi.object_id = i.object_id AND xi.index_id = i.index_id
            LEFT JOIN sys.indexes AS pxi ON pxi.object_id = xi.object_id AND pxi.index_id = xi.using_xml_index_id
            LEFT JOIN sys.hash_indexes AS hi ON hi.object_id = i.object_id AND hi.index_id = i.index_id
            LEFT JOIN sys.spatial_indexes AS si ON si.object_id = i.object_id AND si.index_id = i.index_id\(indexJoins)
            LEFT JOIN (SELECT p.index_id, SUM(au.used_pages) AS used_pages FROM sys.partitions AS p \(allocationJoin)
                       WHERE p.object_id = @id GROUP BY p.index_id) AS sz ON sz.index_id = i.index_id
            \(description("ep", objectClass: 7, major: "i.object_id", minor: "i.index_id"))
            WHERE i.object_id = @id AND i.index_id > 0 AND i.is_hypothetical = 0
            ORDER BY CASE WHEN i.index_id = 1 THEN 0 ELSE 1 END, i.name;
            SELECT ic.index_id, ic.index_column_id, ic.key_ordinal, ic.partition_ordinal, ic.is_descending_key, ic.is_included_column,
                   \(orderedColumnstore), c.name AS column_name
            FROM sys.index_columns AS ic
            JOIN sys.all_columns AS c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            WHERE ic.object_id = @id
            ORDER BY ic.index_id, ic.key_ordinal, ic.index_column_id;
            SELECT kc.object_id, kc.name, RTRIM(kc.type) AS type, kc.unique_index_id, kc.is_system_named, CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.key_constraints AS kc
            \(description("ep", objectClass: 1, major: "kc.object_id"))
            WHERE kc.parent_object_id = @id;
            SELECT fk.object_id, fk.name, SCHEMA_NAME(rt.schema_id) AS referenced_schema, rt.name AS referenced_table,
                   fk.delete_referential_action_desc, fk.update_referential_action_desc, fk.is_disabled, fk.is_not_trusted, fk.is_not_for_replication,
                   fk.is_system_named, CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS rt ON rt.object_id = fk.referenced_object_id
            \(description("ep", objectClass: 1, major: "fk.object_id"))
            WHERE fk.parent_object_id = @id
            ORDER BY fk.name;
            SELECT fkc.constraint_object_id, fkc.constraint_column_id, COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name,
                   COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
            FROM sys.foreign_key_columns AS fkc
            WHERE fkc.parent_object_id = @id
            ORDER BY fkc.constraint_object_id, fkc.constraint_column_id;
            SELECT cc.object_id, cc.name, cc.definition, cc.is_disabled, cc.is_not_trusted, cc.is_not_for_replication, cc.is_system_named,
                   COL_NAME(cc.parent_object_id, cc.parent_column_id) AS column_name, CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.check_constraints AS cc
            \(description("ep", objectClass: 1, major: "cc.object_id"))
            WHERE cc.parent_object_id = @id
            ORDER BY cc.name;
            SELECT dc.object_id, dc.name, dc.definition, dc.is_system_named, COL_NAME(dc.parent_object_id, dc.parent_column_id) AS column_name,
                   CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.default_constraints AS dc
            \(description("ep", objectClass: 1, major: "dc.object_id"))
            WHERE dc.parent_object_id = @id
            ORDER BY dc.name;
            \(edges)
            SELECT tr.object_id, tr.name, RTRIM(tr.type) AS type, tr.is_disabled, tr.is_instead_of_trigger, tr.is_not_for_replication,
                   tr.create_date, tr.modify_date, m.definition,
                   CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
                   CAST(ep.value AS nvarchar(max)) AS comment
            FROM sys.triggers AS tr
            LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
            \(description("ep", objectClass: 1, major: "tr.object_id"))
            WHERE tr.parent_class = 1 AND tr.parent_id = @id
            ORDER BY tr.name;
            SELECT te.object_id, te.type_desc, te.is_first, te.is_last
            FROM sys.trigger_events AS te
            JOIN sys.triggers AS tr ON tr.object_id = te.object_id
            WHERE tr.parent_class = 1 AND tr.parent_id = @id
            ORDER BY te.object_id, te.type;
            SELECT fk.object_id, fk.name, SCHEMA_NAME(pt.schema_id) AS referencing_schema, pt.name AS referencing_table
            FROM sys.foreign_keys AS fk
            JOIN sys.objects AS pt ON pt.object_id = fk.parent_object_id
            WHERE fk.referenced_object_id = @id
            ORDER BY SCHEMA_NAME(pt.schema_id), pt.name, fk.name;
            SELECT fkc.constraint_object_id, fkc.constraint_column_id, COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name,
                   COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
            FROM sys.foreign_key_columns AS fkc
            WHERE fkc.referenced_object_id = @id
            ORDER BY fkc.constraint_object_id, fkc.constraint_column_id;
            IF \(canViewState(isAzureSQLDatabase: isAzureSQLDatabase))
                SELECT us.index_id, us.user_seeks + us.user_scans + us.user_lookups AS reads
                FROM sys.dm_db_index_usage_stats AS us
                WHERE us.database_id = DB_ID() AND us.object_id = @id;
            ELSE
                SELECT CAST(NULL AS int) AS index_id, CAST(NULL AS bigint) AS reads WHERE 1 = 0;
            SELECT SUM(CASE WHEN p.index_id IN (0, 1) THEN CASE au.type WHEN 1 THEN au.data_pages ELSE au.used_pages END ELSE 0 END) AS data_pages,
                   SUM(au.used_pages) AS used_pages, SUM(au.total_pages) AS total_pages
            FROM sys.partitions AS p \(allocationJoin)
            WHERE p.object_id = @id;
            IF HAS_PERMS_BY_NAME(NULL, N'DATABASE', N'VIEW DATABASE STATE') = 1
                SELECT ms.memory_used_by_table_kb, ms.memory_used_by_indexes_kb
                FROM sys.dm_db_xtp_table_memory_stats AS ms
                WHERE ms.object_id = @id;
            ELSE
                SELECT CAST(NULL AS bigint) AS memory_used_by_table_kb, CAST(NULL AS bigint) AS memory_used_by_indexes_kb WHERE 1 = 0;
            SELECT COL_NAME(pr.object_id, pr.start_column_id) AS start_column, COL_NAME(pr.object_id, pr.end_column_id) AS end_column
            FROM sys.periods AS pr
            WHERE pr.object_id = @id;
            \(external)
            SELECT ct.is_track_columns_updated_on
            FROM sys.change_tracking_tables AS ct
            WHERE ct.object_id = @id;
            """
    }

    // MARK: Routines

    /// The routine types: procedures (T-SQL, CLR, replication filter, extended), scalar and table-valued functions
    /// (T-SQL and CLR), and CLR aggregates.
    static let routineTypes = "'P', 'PC', 'RF', 'X', 'FN', 'FS', 'IF', 'TF', 'FT', 'AF'"

    /// A schema’s routines (`@schema`), their parameters, and table-valued functions’ columns: three results. A T-SQL
    /// routine with parameters comes with the start of its text, where its parameters’ defaults are written.
    static func routines(filter: String, features: SQLServerCatalogFeatures) -> String {
        """
        SELECT o.object_id, s.name AS schema_name, o.name, RTRIM(o.type) AS type, o.create_date, o.modify_date, o.is_ms_shipped,
               CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
               m.uses_native_compilation, CAST(ep.value AS nvarchar(max)) AS comment,
               CASE WHEN o.is_ms_shipped = 0 AND EXISTS (SELECT 1 FROM sys.all_parameters AS hp WHERE hp.object_id = o.object_id AND hp.parameter_id > 0)
                    THEN SUBSTRING(m.definition, 1, 4000) END AS header
        FROM sys.all_objects AS o
        JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        LEFT JOIN sys.all_sql_modules AS m ON m.object_id = o.object_id
        \(description("ep", objectClass: 1, major: "o.object_id"))
        WHERE o.type IN (\(routineTypes)) AND \(filter)
        ORDER BY o.name;
        SELECT pr.object_id, pr.parameter_id, pr.name, \(typeColumns("pr", features: features, vector: false)),
               pr.is_output, pr.is_readonly, pr.has_default_value, CAST(pr.default_value AS nvarchar(4000)) AS default_value
        FROM sys.all_parameters AS pr
        JOIN sys.types AS ut ON ut.user_type_id = pr.user_type_id
        JOIN sys.all_objects AS o ON o.object_id = pr.object_id
        JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        WHERE o.type IN (\(routineTypes)) AND \(filter)
        ORDER BY pr.object_id, pr.parameter_id;
        SELECT c.object_id, c.column_id, c.name, \(typeColumns(features: features))
        FROM sys.all_columns AS c
        JOIN sys.types AS ut ON ut.user_type_id = c.user_type_id
        JOIN sys.all_objects AS o ON o.object_id = c.object_id
        JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        WHERE o.type IN ('IF', 'TF', 'FT') AND \(filter)
        ORDER BY c.object_id, c.column_id;
        """
    }

    // MARK: Definitions

    /// A module’s text (`@name` names it), with what else writes it out: whether it’s encrypted, and a CLR module’s
    /// assembly, class and method.
    static let module = """
        SELECT o.object_id, RTRIM(o.type) AS type, s.name AS schema_name, o.name, m.definition,
               CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
               a.name AS assembly_name, am.assembly_class, am.assembly_method, OBJECT_SCHEMA_NAME(o.parent_object_id) AS parent_schema,
               OBJECT_NAME(o.parent_object_id) AS parent_name
        FROM sys.all_objects AS o
        JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        LEFT JOIN sys.all_sql_modules AS m ON m.object_id = o.object_id
        LEFT JOIN sys.assembly_modules AS am ON am.object_id = o.object_id
        LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
        WHERE o.object_id = OBJECT_ID(@name)
        """

    /// A trigger on a table or view, by its name and its table’s (`@name` names the table, `@trigger` the trigger).
    static let tableTrigger = """
        SELECT tr.object_id, RTRIM(tr.type) AS type, m.definition,
               CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
               a.name AS assembly_name, am.assembly_class, am.assembly_method
        FROM sys.triggers AS tr
        LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
        LEFT JOIN sys.assembly_modules AS am ON am.object_id = tr.object_id
        LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
        WHERE tr.parent_class = 1 AND tr.parent_id = OBJECT_ID(@name) AND tr.name = @trigger
        """

    /// A database DDL trigger (`@trigger`).
    static let databaseTrigger = """
        SELECT tr.object_id, RTRIM(tr.type) AS type, m.definition,
               CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
               CAST(NULL AS sysname) AS assembly_name, CAST(NULL AS nvarchar(4000)) AS assembly_class, CAST(NULL AS nvarchar(4000)) AS assembly_method
        FROM sys.triggers AS tr
        LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
        WHERE tr.parent_class = 0 AND tr.name = @trigger
        """

    /// A server trigger (`@trigger`), read in master.
    static let serverTrigger = """
        SELECT tr.object_id, RTRIM(tr.type) AS type, m.definition,
               CAST(CASE WHEN m.object_id IS NOT NULL AND m.definition IS NULL THEN 1 ELSE 0 END AS bit) AS is_encrypted,
               CAST(NULL AS sysname) AS assembly_name, CAST(NULL AS nvarchar(4000)) AS assembly_class, CAST(NULL AS nvarchar(4000)) AS assembly_method
        FROM sys.server_triggers AS tr
        LEFT JOIN sys.server_sql_modules AS m ON m.object_id = tr.object_id
        WHERE tr.name = @trigger
        """

    /// A sequence (`@name`).
    static let sequence = """
        SELECT s.name AS schema_name, sq.name, TYPE_NAME(sq.user_type_id) AS type_name, TYPE_NAME(sq.system_type_id) AS system_type_name,
               sq.precision, sq.scale, CAST(sq.start_value AS decimal(38, 0)) AS start_value, CAST(sq.increment AS decimal(38, 0)) AS increment,
               CAST(sq.minimum_value AS decimal(38, 0)) AS minimum_value, CAST(sq.maximum_value AS decimal(38, 0)) AS maximum_value,
               sq.is_cycling, sq.is_cached, sq.cache_size
        FROM sys.sequences AS sq
        JOIN sys.schemas AS s ON s.schema_id = sq.schema_id
        WHERE sq.object_id = OBJECT_ID(@name)
        """

    /// A synonym (`@name`).
    static let synonym = """
        SELECT s.name AS schema_name, sn.name, sn.base_object_name
        FROM sys.synonyms AS sn
        JOIN sys.schemas AS s ON s.schema_id = sn.schema_id
        WHERE sn.object_id = OBJECT_ID(@name)
        """

    /// A schema and its owner (`@schema`).
    static let schema = "SELECT s.name, USER_NAME(s.principal_id) AS owner FROM sys.schemas AS s WHERE s.name = @schema"

    /// A user-defined type (`@schema`, `@type`): alias, table or CLR.
    static let userType = """
        SELECT t.user_type_id, s.name AS schema_name, t.name, t.is_table_type, t.is_assembly_type, t.is_nullable,
               TYPE_NAME(t.system_type_id) AS system_type_name, t.max_length, t.precision, t.scale,
               a.name AS assembly_name, at.assembly_class, tt.is_memory_optimized,
               OBJECT_SCHEMA_NAME(tt.type_table_object_id) AS table_schema, OBJECT_NAME(tt.type_table_object_id) AS table_name
        FROM sys.types AS t
        JOIN sys.schemas AS s ON s.schema_id = t.schema_id
        LEFT JOIN sys.assembly_types AS at ON at.user_type_id = t.user_type_id
        LEFT JOIN sys.assemblies AS a ON a.assembly_id = at.assembly_id
        LEFT JOIN sys.table_types AS tt ON tt.user_type_id = t.user_type_id
        WHERE t.is_user_defined = 1 AND s.name = @schema AND t.name = @type
        """

    /// An XML schema collection’s schemas as text (`@schema`, `@collection`).
    static let xmlSchemaCollection = "SELECT CAST(XML_SCHEMA_NAMESPACE(@schema, @collection) AS nvarchar(max)) AS content"

    /// A partition function (`@function`) and its boundaries, in two results.
    static let partitionFunction = """
        SELECT pf.function_id, pf.name, pf.boundary_value_on_right, TYPE_NAME(pp.user_type_id) AS type_name, TYPE_NAME(pp.system_type_id) AS system_type_name,
               pp.max_length, pp.precision, pp.scale
        FROM sys.partition_functions AS pf
        JOIN sys.partition_parameters AS pp ON pp.function_id = pf.function_id AND pp.parameter_id = 1
        WHERE pf.name = @function;
        SELECT rv.boundary_id, rv.value
        FROM sys.partition_range_values AS rv
        JOIN sys.partition_functions AS pf ON pf.function_id = rv.function_id
        WHERE pf.name = @function AND rv.parameter_id = 1
        ORDER BY rv.boundary_id;
        """

    /// A partition scheme (`@scheme`) and its filegroups in order, in two results.
    static let partitionScheme = """
        SELECT ps.name, pf.name AS function_name
        FROM sys.partition_schemes AS ps
        JOIN sys.partition_functions AS pf ON pf.function_id = ps.function_id
        WHERE ps.name = @scheme;
        SELECT dds.destination_id, fg.name AS filegroup
        FROM sys.destination_data_spaces AS dds
        JOIN sys.partition_schemes AS ps ON ps.data_space_id = dds.partition_scheme_id
        JOIN sys.filegroups AS fg ON fg.data_space_id = dds.data_space_id
        WHERE ps.name = @scheme
        ORDER BY dds.destination_id;
        """

    /// A database user or role (`@principal`), with a role’s members.
    static let databasePrincipal = """
        SELECT p.principal_id, p.name, RTRIM(p.type) AS type, p.default_schema_name, p.authentication_type_desc, SUSER_SNAME(p.sid) AS login_name,
               USER_NAME(p.owning_principal_id) AS owner
        FROM sys.database_principals AS p
        WHERE p.name = @principal;
        SELECT m.name AS member
        FROM sys.database_role_members AS rm
        JOIN sys.database_principals AS r ON r.principal_id = rm.role_principal_id
        JOIN sys.database_principals AS m ON m.principal_id = rm.member_principal_id
        WHERE r.name = @principal
        ORDER BY m.name;
        """

    /// A login (`@principal`), read in master.
    static let login = """
        SELECT p.principal_id, p.name, RTRIM(p.type) AS type, p.default_database_name, p.default_language_name, p.is_disabled,
               sl.is_policy_checked, sl.is_expiration_checked
        FROM sys.server_principals AS p
        LEFT JOIN sys.sql_logins AS sl ON sl.principal_id = p.principal_id
        WHERE p.name = @principal
        """

    /// A plan guide (`@guide`).
    static let planGuide = """
        SELECT pg.name, pg.scope_type_desc, OBJECT_SCHEMA_NAME(pg.scope_object_id) AS scope_schema, OBJECT_NAME(pg.scope_object_id) AS scope_name,
               pg.scope_batch, pg.query_text, pg.parameters, pg.hints, pg.is_disabled
        FROM sys.plan_guides AS pg
        WHERE pg.name = @guide
        """

    /// The current database’s name and collation, for `CREATE DATABASE`.
    static let database = """
        SELECT d.name, d.collation_name, CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS server_collation
        FROM sys.databases AS d
        WHERE d.name = @database
        """

    // MARK: Counting

    /// Counts a table’s or view’s rows exactly.
    static func exactCount(_ ref: RelationalObjectRef) -> String {
        "SELECT COUNT_BIG(*) AS row_count FROM " + SQLServerCatalogText.qualified(ref)
    }
}
