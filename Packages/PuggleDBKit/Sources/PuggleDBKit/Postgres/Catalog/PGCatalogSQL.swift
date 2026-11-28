import Foundation

/// The catalog queries, all of them for PostgreSQL 12 and later. Names come in as parameters, never as text in the
/// statement; a relation is named by its qualified name cast to `regclass`, so a missing one fails with the server's
/// own "relation … does not exist" (42P01).
enum PGCatalogSQL {
    /// Column names for a list of attribute numbers of a relation, in the list's order (`conkey`, `confkey`).
    static func columnNames(_ attributeNumbers: String, of relation: String) -> String {
        """
        ARRAY(SELECT a.attname FROM pg_catalog.unnest(\(attributeNumbers)) WITH ORDINALITY AS k(attnum, ordinal) \
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = \(relation) AND a.attnum = k.attnum ORDER BY k.ordinal)
        """
    }

    // MARK: Schemas

    static let schemas = """
        SELECT n.nspname AS name, pg_catalog.pg_get_userbyid(n.nspowner) AS owner,
               pg_catalog.obj_description(n.oid, 'pg_namespace') AS comment
        FROM pg_catalog.pg_namespace AS n
        ORDER BY n.nspname
        """

    // MARK: Relations

    /// The planner's row estimate: -1 when unknown. Views, foreign tables and sequences have none; a partitioned
    /// table's is its partitions' sum. Before PostgreSQL 14 a table never analyzed has 0 rows and 0 pages, which reads
    /// as unknown too.
    static func estimatedRows(version: Int, relation c: String = "c") -> String {
        let known = version >= 140_000 ? "l.reltuples >= 0" : "l.reltuples >= 0 AND NOT (l.reltuples = 0 AND l.relpages = 0)"
        let own = version >= 140_000
            ? "\(c).reltuples::bigint"
            : "CASE WHEN \(c).reltuples = 0 AND \(c).relpages = 0 THEN -1 ELSE \(c).reltuples::bigint END"
        return """
            CASE WHEN \(c).relkind IN ('v', 'f', 'S') THEN -1
                 WHEN \(c).relkind = 'p' THEN coalesce((SELECT sum(l.reltuples)::bigint FROM pg_catalog.pg_partition_tree(\(c).oid) AS t \
            JOIN pg_catalog.pg_class AS l ON l.oid = t.relid WHERE t.isleaf AND \(known)), -1)
                 ELSE \(own) END
            """
    }

    /// Table, indexes and TOAST in bytes; a partitioned table's partitions summed; nil for views and foreign tables.
    static func totalSize(relation c: String = "c") -> String {
        """
        CASE WHEN \(c).relkind IN ('r', 'm', 'S') THEN pg_catalog.pg_total_relation_size(\(c).oid)
             WHEN \(c).relkind = 'p' THEN (SELECT sum(pg_catalog.pg_total_relation_size(t.relid))::bigint
                                          FROM pg_catalog.pg_partition_tree(\(c).oid) AS t)
        END
        """
    }

    /// The relations `filter` picks (a WHERE condition on `n` and `c`), with or without sizes.
    static func relations(version: Int, filter: String, sizes: Bool) -> String {
        """
        SELECT n.nspname AS schema, c.oid, c.relname AS name, c.relkind AS kind, pg_catalog.pg_get_userbyid(c.relowner) AS owner,
               \(estimatedRows(version: version)) AS estimated_rows,
               \(sizes ? totalSize() : "NULL::bigint") AS total_size,
               pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
               pn.nspname AS parent_schema, pc.relname AS parent_name
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_inherits AS i ON c.relispartition AND i.inhrelid = c.oid
        LEFT JOIN pg_catalog.pg_class AS pc ON pc.oid = i.inhparent
        LEFT JOIN pg_catalog.pg_namespace AS pn ON pn.oid = pc.relnamespace
        WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND \(filter)
        ORDER BY n.nspname, c.relname
        """
    }

    /// One relation with its sizes and, for a view, its definition.
    static func relation(version: Int) -> String {
        """
        SELECT n.nspname AS schema, c.oid, c.relname AS name, c.relkind AS kind, pg_catalog.pg_get_userbyid(c.relowner) AS owner,
               \(estimatedRows(version: version)) AS estimated_rows,
               \(totalSize()) AS total_size,
               pg_catalog.obj_description(c.oid, 'pg_class') AS comment,
               pn.nspname AS parent_schema, pc.relname AS parent_name,
               CASE WHEN c.relkind IN ('v', 'm') THEN pg_catalog.pg_get_viewdef(c.oid, true) END AS view_definition,
               CASE WHEN c.relkind IN ('r', 'm') THEN pg_catalog.pg_table_size(c.oid)
                    WHEN c.relkind = 'p' THEN (SELECT sum(pg_catalog.pg_table_size(t.relid))::bigint FROM pg_catalog.pg_partition_tree(c.oid) AS t)
               END AS table_size,
               CASE WHEN c.relkind IN ('r', 'm') THEN pg_catalog.pg_indexes_size(c.oid)
                    WHEN c.relkind = 'p' THEN (SELECT sum(pg_catalog.pg_indexes_size(t.relid))::bigint FROM pg_catalog.pg_partition_tree(c.oid) AS t)
               END AS indexes_size
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_inherits AS i ON c.relispartition AND i.inhrelid = c.oid
        LEFT JOIN pg_catalog.pg_class AS pc ON pc.oid = i.inhparent
        LEFT JOIN pg_catalog.pg_namespace AS pn ON pn.oid = pc.relnamespace
        WHERE c.oid = $1::pg_catalog.regclass
        """
    }

    // MARK: Columns

    /// The columns of the relations `filter` picks (a WHERE condition on `c`), with their types, defaults, identity,
    /// generation, collation, comments, primary key membership and single-column foreign keys.
    static func columns(filter: String) -> String {
        """
        SELECT c.relname AS relation, a.attname AS name, a.attnum AS position, a.atttypid AS type_oid,
               pg_catalog.format_type(a.atttypid, a.atttypmod) AS type_name, a.attnotnull AS not_null,
               CASE WHEN a.attgenerated = '' THEN pg_catalog.pg_get_expr(d.adbin, d.adrelid) END AS default_expression,
               a.attidentity AS identity,
               CASE WHEN a.attgenerated <> '' THEN pg_catalog.pg_get_expr(d.adbin, d.adrelid) END AS generated_expression,
               CASE WHEN a.attcollation <> t.typcollation THEN co.collname END AS collation,
               pg_catalog.col_description(a.attrelid, a.attnum) AS comment,
               EXISTS (SELECT FROM pg_catalog.pg_constraint AS pk
                       WHERE pk.conrelid = a.attrelid AND pk.contype = 'p' AND a.attnum = ANY (pk.conkey)) AS primary_key,
               fk.schema AS references_schema, fk.relation AS references_relation, fk.column AS references_column
        FROM pg_catalog.pg_attribute AS a
        JOIN pg_catalog.pg_class AS c ON c.oid = a.attrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_type AS t ON t.oid = a.atttypid
        LEFT JOIN pg_catalog.pg_attrdef AS d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        LEFT JOIN pg_catalog.pg_collation AS co ON co.oid = a.attcollation
        LEFT JOIN LATERAL (
            SELECT fn.nspname AS schema, fc.relname AS relation, fa.attname AS column
            FROM pg_catalog.pg_constraint AS f
            JOIN pg_catalog.pg_class AS fc ON fc.oid = f.confrelid
            JOIN pg_catalog.pg_namespace AS fn ON fn.oid = fc.relnamespace
            JOIN pg_catalog.pg_attribute AS fa ON fa.attrelid = f.confrelid AND fa.attnum = f.confkey[1]
            WHERE f.conrelid = a.attrelid AND f.contype = 'f' AND f.conkey = ARRAY[a.attnum]
            ORDER BY f.conname
            LIMIT 1
        ) AS fk ON true
        WHERE a.attnum > 0 AND NOT a.attisdropped AND \(filter)
        ORDER BY c.relname, a.attnum
        """
    }

    /// Types by OID, domains followed down to their base types: names, kinds, categories, array elements and enum
    /// labels.
    static let types = """
        WITH RECURSIVE chain AS (
            SELECT t.oid AS requested, t.oid AS current, 0 AS depth
            FROM pg_catalog.pg_type AS t
            WHERE t.oid = ANY ($1::pg_catalog.oid[])
          UNION ALL
            SELECT chain.requested, t.typbasetype, chain.depth + 1
            FROM chain
            JOIN pg_catalog.pg_type AS t ON t.oid = chain.current
            WHERE t.typtype = 'd'
        )
        SELECT DISTINCT ON (chain.requested)
               chain.requested AS oid, pg_catalog.format_type(chain.requested, NULL) AS name,
               b.oid AS base_oid, b.typtype AS base_kind, b.typcategory AS base_category,
               CASE WHEN b.typelem <> 0 AND e.typarray = b.oid THEN b.typelem END AS element_oid,
               CASE WHEN b.typtype = 'e' THEN
                   ARRAY(SELECT l.enumlabel FROM pg_catalog.pg_enum AS l WHERE l.enumtypid = b.oid ORDER BY l.enumsortorder)
               END AS labels
        FROM chain
        JOIN pg_catalog.pg_type AS b ON b.oid = chain.current
        LEFT JOIN pg_catalog.pg_type AS e ON e.oid = b.typelem
        ORDER BY chain.requested, chain.depth DESC
        """

    // MARK: Details

    static let constraints = """
        SELECT con.conname AS name, con.contype AS kind,
               \(columnNames("con.conkey", of: "con.conrelid")) AS columns,
               pg_catalog.pg_get_constraintdef(con.oid, true) AS definition,
               fn.nspname AS foreign_schema, fc.relname AS foreign_relation,
               \(columnNames("con.confkey", of: "con.confrelid")) AS foreign_columns,
               con.confupdtype AS on_update, con.confdeltype AS on_delete, con.condeferrable AS deferrable, con.convalidated AS validated,
               pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
        FROM pg_catalog.pg_constraint AS con
        LEFT JOIN pg_catalog.pg_class AS fc ON fc.oid = con.confrelid
        LEFT JOIN pg_catalog.pg_namespace AS fn ON fn.oid = fc.relnamespace
        WHERE con.conrelid = $1 AND con.contype IN ('p', 'u', 'f', 'c', 'x', 'n')
        ORDER BY CASE con.contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 WHEN 'f' THEN 2 WHEN 'c' THEN 3 WHEN 'x' THEN 4 ELSE 5 END, con.conname
        """

    static let indexes = """
        SELECT i.relname AS name, am.amname AS method, x.indisunique AS is_unique, x.indisprimary AS is_primary, x.indisvalid AS is_valid,
               pg_catalog.pg_get_expr(x.indpred, x.indrelid, true) AS predicate,
               pg_catalog.pg_get_indexdef(x.indexrelid, 0, true) AS definition,
               ARRAY(SELECT pg_catalog.pg_get_indexdef(x.indexrelid, k, true)
                     FROM pg_catalog.generate_series(1, x.indnkeyatts) AS k ORDER BY k) AS keys,
               CASE WHEN i.relkind = 'I'
                    THEN (SELECT sum(pg_catalog.pg_relation_size(t.relid))::bigint FROM pg_catalog.pg_partition_tree(x.indexrelid) AS t)
                    ELSE pg_catalog.pg_relation_size(x.indexrelid) END AS size,
               s.idx_scan AS scans,
               pg_catalog.obj_description(x.indexrelid, 'pg_class') AS comment,
               con.conname AS constraint_name
        FROM pg_catalog.pg_index AS x
        JOIN pg_catalog.pg_class AS i ON i.oid = x.indexrelid
        JOIN pg_catalog.pg_am AS am ON am.oid = i.relam
        LEFT JOIN pg_catalog.pg_stat_all_indexes AS s ON s.indexrelid = x.indexrelid
        LEFT JOIN pg_catalog.pg_constraint AS con
               ON con.conindid = x.indexrelid AND con.conrelid = x.indrelid AND con.contype IN ('p', 'u', 'x')
        WHERE x.indrelid = $1
        ORDER BY i.relname
        """

    static let triggers = """
        SELECT t.tgname AS name, pg_catalog.pg_get_triggerdef(t.oid, true) AS definition,
               pn.nspname AS function_schema, p.proname AS function_name, t.tgenabled <> 'D' AS enabled,
               pg_catalog.obj_description(t.oid, 'pg_trigger') AS comment
        FROM pg_catalog.pg_trigger AS t
        JOIN pg_catalog.pg_proc AS p ON p.oid = t.tgfoid
        JOIN pg_catalog.pg_namespace AS pn ON pn.oid = p.pronamespace
        WHERE t.tgrelid = $1 AND NOT t.tgisinternal
        ORDER BY t.tgname
        """

    /// Foreign keys elsewhere that point at the relation (the copies the server makes for partitions left out).
    static let referencedBy = """
        SELECT n.nspname AS schema, c.relname AS relation, con.conname AS name,
               \(columnNames("con.conkey", of: "con.conrelid")) AS columns,
               \(columnNames("con.confkey", of: "con.confrelid")) AS referenced_columns
        FROM pg_catalog.pg_constraint AS con
        JOIN pg_catalog.pg_class AS c ON c.oid = con.conrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE con.contype = 'f' AND con.confrelid = $1 AND con.conparentid = 0
        ORDER BY n.nspname, c.relname, con.conname
        """

    // MARK: Functions, types and extensions

    /// Whether the object in `catalog` with this OID belongs to an extension (which stands for it) or was made with
    /// another object and goes with it (a range type's constructor functions, an array type).
    static func isExtensionMemberOrPart(_ oid: String, catalog: String) -> String {
        """
        EXISTS (SELECT FROM pg_catalog.pg_depend AS dep WHERE dep.classid = 'pg_catalog.\(catalog)'::pg_catalog.regclass \
        AND dep.objid = \(oid) AND dep.deptype IN ('e', 'i'))
        """
    }

    static let functions = """
        SELECT p.oid, p.proname AS name, p.prokind AS kind, pg_catalog.pg_get_function_identity_arguments(p.oid) AS arguments,
               CASE WHEN p.prokind = 'p' THEN '' ELSE pg_catalog.pg_get_function_result(p.oid) END AS result,
               l.lanname AS language, pg_catalog.obj_description(p.oid, 'pg_proc') AS comment
        FROM pg_catalog.pg_proc AS p
        JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
        JOIN pg_catalog.pg_language AS l ON l.oid = p.prolang
        WHERE n.nspname = $1 AND NOT \(isExtensionMemberOrPart("p.oid", catalog: "pg_proc"))
        ORDER BY p.proname, arguments, p.oid
        """

    /// A schema's enums, domains, standalone composite types, ranges and base types (not arrays, table row types or
    /// the multiranges ranges make), with what the type tree shows of each.
    static func userTypes(version: Int) -> String {
        """
        SELECT t.oid, t.typname AS name, t.typtype AS kind, pg_catalog.obj_description(t.oid, 'pg_type') AS comment,
               ARRAY(SELECT l.enumlabel FROM pg_catalog.pg_enum AS l WHERE l.enumtypid = t.oid ORDER BY l.enumsortorder) AS labels,
               CASE WHEN t.typtype = 'd' THEN pg_catalog.format_type(t.typbasetype, t.typtypmod) END AS base_type,
               t.typnotnull AS not_null, t.typdefault AS default_value,
               CASE WHEN t.typtype = 'd' AND t.typcollation <> bt.typcollation THEN co.collname END AS collation,
               ARRAY(SELECT pg_catalog.quote_ident(dc.conname) FROM pg_catalog.pg_constraint AS dc
                     WHERE dc.contypid = t.oid AND dc.contype = 'c' ORDER BY dc.conname) AS constraint_names,
               ARRAY(SELECT pg_catalog.pg_get_constraintdef(dc.oid, true) FROM pg_catalog.pg_constraint AS dc
                     WHERE dc.contypid = t.oid AND dc.contype = 'c' ORDER BY dc.conname) AS constraint_definitions,
               ARRAY(SELECT pg_catalog.quote_ident(a.attname) || ' ' || pg_catalog.format_type(a.atttypid, a.atttypmod)
                     FROM pg_catalog.pg_attribute AS a
                     WHERE a.attrelid = t.typrelid AND t.typrelid <> 0 AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum) AS attributes,
               pg_catalog.format_type(r.rngsubtype, NULL) AS subtype,
               \(version >= 140_000 ? "pg_catalog.format_type(r.rngmultitypid, NULL)" : "NULL::text") AS multirange
        FROM pg_catalog.pg_type AS t
        JOIN pg_catalog.pg_namespace AS n ON n.oid = t.typnamespace
        LEFT JOIN pg_catalog.pg_class AS c ON c.oid = t.typrelid
        LEFT JOIN pg_catalog.pg_type AS bt ON bt.oid = t.typbasetype
        LEFT JOIN pg_catalog.pg_collation AS co ON co.oid = t.typcollation
        LEFT JOIN pg_catalog.pg_range AS r ON r.rngtypid = t.oid
        WHERE n.nspname = $1
          AND (t.typtype IN ('e', 'd', 'r') OR (t.typtype = 'c' AND c.relkind = 'c')
               OR (t.typtype = 'b' AND t.typcategory <> 'A' AND NOT EXISTS (
                   SELECT FROM pg_catalog.pg_type AS e WHERE e.oid = t.typelem AND e.typarray = t.oid)))
          AND NOT \(isExtensionMemberOrPart("t.oid", catalog: "pg_type"))
        ORDER BY t.typname
        """
    }

    static let extensions = """
        SELECT e.extname AS name, e.extversion AS version, n.nspname AS schema,
               pg_catalog.obj_description(e.oid, 'pg_extension') AS comment
        FROM pg_catalog.pg_extension AS e
        JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
        ORDER BY e.extname
        """
}
