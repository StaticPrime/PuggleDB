import Foundation

/// The queries DDL is written from. They run with `search_path` empty, so every name the server writes back
/// (`format_type`, `pg_get_expr`, `pg_get_viewdef`…) is schema-qualified unless it's in `pg_catalog`.
enum PGDDLSQL {
    /// The tables a relation's DDL needs: kind, persistence, partitioning, inheritance, storage, row security.
    static func relation(version: Int) -> String {
        """
        SELECT c.oid, n.nspname AS schema, c.relname AS name, c.relkind AS kind, c.relpersistence AS persistence,
               pg_catalog.pg_get_userbyid(c.relowner) AS owner, c.reloptions::pg_catalog.text[] AS options,
               ts.spcname AS tablespace, am.amname AS access_method,
               CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END AS partition_key,
               CASE WHEN c.relispartition THEN pg_catalog.pg_get_expr(c.relpartbound, c.oid) END AS partition_bound,
               (SELECT pg_catalog.quote_ident(pn.nspname) || '.' || pg_catalog.quote_ident(p.relname)
                FROM pg_catalog.pg_inherits AS i JOIN pg_catalog.pg_class AS p ON p.oid = i.inhparent
                JOIN pg_catalog.pg_namespace AS pn ON pn.oid = p.relnamespace
                WHERE i.inhrelid = c.oid AND c.relispartition) AS partition_parent,
               ARRAY(SELECT pg_catalog.quote_ident(pn.nspname) || '.' || pg_catalog.quote_ident(p.relname)
                     FROM pg_catalog.pg_inherits AS i JOIN pg_catalog.pg_class AS p ON p.oid = i.inhparent
                     JOIN pg_catalog.pg_namespace AS pn ON pn.oid = p.relnamespace
                     WHERE i.inhrelid = c.oid AND NOT c.relispartition ORDER BY i.inhseqno) AS inherits,
               CASE WHEN c.reloftype <> 0 THEN pg_catalog.format_type(c.reloftype, NULL) END AS of_type,
               c.relrowsecurity AS row_security, c.relforcerowsecurity AS force_row_security, c.relreplident AS replica_identity,
               (SELECT pg_catalog.quote_ident(ri.relname) FROM pg_catalog.pg_index AS x JOIN pg_catalog.pg_class AS ri ON ri.oid = x.indexrelid
                WHERE x.indrelid = c.oid AND x.indisreplident) AS replica_index,
               CASE WHEN c.relkind IN ('v', 'm') THEN pg_catalog.pg_get_viewdef(c.oid, true) END AS view_definition,
               c.relispopulated AS populated,
               fs.srvname AS foreign_server, ft.ftoptions AS foreign_options,
               pg_catalog.obj_description(c.oid, 'pg_class') AS comment
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_tablespace AS ts ON ts.oid = c.reltablespace
        LEFT JOIN pg_catalog.pg_am AS am ON am.oid = c.relam
        LEFT JOIN pg_catalog.pg_foreign_table AS ft ON ft.ftrelid = c.oid
        LEFT JOIN pg_catalog.pg_foreign_server AS fs ON fs.oid = ft.ftserver
        WHERE c.oid = $1::pg_catalog.regclass
        """
    }

    static let columns = """
        SELECT a.attnum AS position, a.attname AS name, pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
               a.attnotnull AS not_null, pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS default_expression,
               a.attidentity AS identity, a.attgenerated AS generated, a.attislocal AS is_local, a.attinhcount AS inherited_count,
               CASE WHEN a.attcollation <> t.typcollation
                    THEN pg_catalog.quote_ident(cn.nspname) || '.' || pg_catalog.quote_ident(co.collname) END AS collation,
               a.attfdwoptions AS foreign_options,
               pg_catalog.col_description(a.attrelid, a.attnum) AS comment
        FROM pg_catalog.pg_attribute AS a
        JOIN pg_catalog.pg_type AS t ON t.oid = a.atttypid
        LEFT JOIN pg_catalog.pg_attrdef AS d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
        LEFT JOIN pg_catalog.pg_collation AS co ON co.oid = a.attcollation
        LEFT JOIN pg_catalog.pg_namespace AS cn ON cn.oid = co.collnamespace
        WHERE a.attrelid = $1 AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY a.attnum
        """

    /// The sequences a relation's columns own: serial columns' (`a`) and identity columns' (`i`).
    static let ownedSequences = """
        SELECT a.attname AS column, d.deptype AS dependency, sn.nspname AS schema, s.relname AS name,
               pg_catalog.format_type(q.seqtypid, NULL) AS type, q.seqstart AS start, q.seqincrement AS increment,
               q.seqmin AS minimum, q.seqmax AS maximum, q.seqcache AS cache, q.seqcycle AS cycle,
               pg_catalog.pg_get_userbyid(s.relowner) AS owner, pg_catalog.obj_description(s.oid, 'pg_class') AS comment
        FROM pg_catalog.pg_depend AS d
        JOIN pg_catalog.pg_class AS s ON s.oid = d.objid AND s.relkind = 'S'
        JOIN pg_catalog.pg_namespace AS sn ON sn.oid = s.relnamespace
        JOIN pg_catalog.pg_sequence AS q ON q.seqrelid = s.oid
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
        WHERE d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass
          AND d.refobjid = $1 AND d.deptype IN ('a', 'i')
        ORDER BY a.attnum, s.relname
        """

    /// A sequence by itself, and the column that owns it, if any.
    static let sequence = """
        SELECT n.nspname AS schema, s.relname AS name, pg_catalog.format_type(q.seqtypid, NULL) AS type, q.seqstart AS start,
               q.seqincrement AS increment, q.seqmin AS minimum, q.seqmax AS maximum, q.seqcache AS cache, q.seqcycle AS cycle,
               pg_catalog.pg_get_userbyid(s.relowner) AS owner, pg_catalog.obj_description(s.oid, 'pg_class') AS comment,
               d.deptype AS dependency,
               pg_catalog.quote_ident(tn.nspname) || '.' || pg_catalog.quote_ident(t.relname) AS owner_table, a.attname AS owner_column,
               a.attidentity AS identity
        FROM pg_catalog.pg_class AS s
        JOIN pg_catalog.pg_namespace AS n ON n.oid = s.relnamespace
        JOIN pg_catalog.pg_sequence AS q ON q.seqrelid = s.oid
        LEFT JOIN pg_catalog.pg_depend AS d
               ON d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.objid = s.oid
              AND d.refclassid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.deptype IN ('a', 'i')
        LEFT JOIN pg_catalog.pg_class AS t ON t.oid = d.refobjid
        LEFT JOIN pg_catalog.pg_namespace AS tn ON tn.oid = t.relnamespace
        LEFT JOIN pg_catalog.pg_attribute AS a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
        WHERE s.oid = $1
        """

    /// A relation's constraints, the inherited ones and those a partition gets from its parent marked.
    static let constraints = """
        SELECT con.conname AS name, con.contype AS kind, pg_catalog.pg_get_constraintdef(con.oid) AS definition,
               con.convalidated AS validated, con.conislocal AS is_local, con.conparentid <> 0 AS from_parent,
               pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
        FROM pg_catalog.pg_constraint AS con
        WHERE con.conrelid = $1 AND con.contype IN ('p', 'u', 'f', 'c', 'x', 'n')
        ORDER BY CASE con.contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 WHEN 'c' THEN 2 WHEN 'x' THEN 3 WHEN 'f' THEN 4 ELSE 5 END, con.conname
        """

    /// A relation's indexes, with whether a constraint makes them and whether they're a partition of a parent's.
    static let indexes = """
        SELECT i.relname AS name, i.relkind AS kind, pg_catalog.pg_get_indexdef(x.indexrelid) AS definition,
               EXISTS (SELECT FROM pg_catalog.pg_constraint AS con
                       WHERE con.conindid = x.indexrelid AND con.conrelid = x.indrelid AND con.contype IN ('p', 'u', 'x')) AS from_constraint,
               i.relispartition AS from_parent, x.indisclustered AS clustered,
               pg_catalog.obj_description(x.indexrelid, 'pg_class') AS comment
        FROM pg_catalog.pg_index AS x
        JOIN pg_catalog.pg_class AS i ON i.oid = x.indexrelid
        WHERE x.indrelid = $1
        ORDER BY i.relname
        """

    /// A relation's triggers (not the server's own, nor, from PostgreSQL 13, the copies partitions get).
    static func triggers(version: Int) -> String {
        """
        SELECT t.tgname AS name, pg_catalog.pg_get_triggerdef(t.oid) AS definition, t.tgenabled AS enabled,
               \(version >= 130_000 ? "t.tgparentid <> 0" : "false") AS from_parent,
               pg_catalog.obj_description(t.oid, 'pg_trigger') AS comment
        FROM pg_catalog.pg_trigger AS t
        WHERE t.tgrelid = $1 AND NOT t.tgisinternal
        ORDER BY t.tgname
        """
    }

    static let policies = """
        SELECT pol.polname AS name, pol.polpermissive AS permissive, pol.polcmd AS command,
               ARRAY(SELECT CASE WHEN r.oid IS NULL THEN 'PUBLIC' ELSE pg_catalog.quote_ident(r.rolname) END
                     FROM pg_catalog.unnest(pol.polroles) AS role(oid) LEFT JOIN pg_catalog.pg_roles AS r ON r.oid = role.oid
                     ORDER BY 1) AS roles,
               pg_catalog.pg_get_expr(pol.polqual, pol.polrelid) AS using_expression,
               pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid) AS check_expression,
               pg_catalog.obj_description(pol.oid, 'pg_policy') AS comment
        FROM pg_catalog.pg_policy AS pol
        WHERE pol.polrelid = $1
        ORDER BY pol.polname
        """

    /// A view's column defaults (`ALTER VIEW … SET DEFAULT`).
    static let viewDefaults = """
        SELECT a.attname AS name, pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS default_expression
        FROM pg_catalog.pg_attrdef AS d
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
        WHERE d.adrelid = $1
        ORDER BY a.attnum
        """

    // MARK: Indexes, triggers, constraints by name

    static let index = """
        SELECT i.oid, i.relkind AS kind, pg_catalog.pg_get_indexdef(i.oid) AS definition, x.indisclustered AS clustered,
               pg_catalog.obj_description(i.oid, 'pg_class') AS comment
        FROM pg_catalog.pg_class AS i
        JOIN pg_catalog.pg_index AS x ON x.indexrelid = i.oid
        WHERE x.indrelid = $1::pg_catalog.regclass AND i.relname = $2
        """

    static let trigger = """
        SELECT t.tgname AS name, pg_catalog.pg_get_triggerdef(t.oid) AS definition, t.tgenabled AS enabled,
               pg_catalog.obj_description(t.oid, 'pg_trigger') AS comment
        FROM pg_catalog.pg_trigger AS t
        WHERE t.tgrelid = $1::pg_catalog.regclass AND t.tgname = $2
        """

    static let constraint = """
        SELECT con.conname AS name, pg_catalog.pg_get_constraintdef(con.oid) AS definition,
               pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
        FROM pg_catalog.pg_constraint AS con
        WHERE con.conrelid = $1::pg_catalog.regclass AND con.conname = $2
        """

    // MARK: Functions

    static let function = """
        SELECT p.oid, p.prokind AS kind, pg_catalog.quote_ident(n.nspname) || '.' || pg_catalog.quote_ident(p.proname) AS qualified_name,
               pg_catalog.pg_get_function_identity_arguments(p.oid) AS identity_arguments,
               pg_catalog.pg_get_function_arguments(p.oid) AS arguments,
               CASE WHEN p.prokind <> 'a' THEN pg_catalog.pg_get_functiondef(p.oid) END AS definition,
               pg_catalog.pg_get_userbyid(p.proowner) AS owner, p.proparallel AS parallel,
               pg_catalog.obj_description(p.oid, 'pg_proc') AS comment
        FROM pg_catalog.pg_proc AS p
        JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
        WHERE p.oid = $1
        """

    static let aggregate = """
        SELECT a.aggkind AS kind, a.aggtransfn::pg_catalog.regproc::pg_catalog.text AS transition,
               pg_catalog.format_type(a.aggtranstype, NULL) AS state_type, a.aggtransspace AS state_space,
               NULLIF(a.aggfinalfn, 0)::pg_catalog.regproc::pg_catalog.text AS final, a.aggfinalextra AS final_extra,
               a.aggfinalmodify AS final_modify,
               NULLIF(a.aggcombinefn, 0)::pg_catalog.regproc::pg_catalog.text AS combine,
               NULLIF(a.aggserialfn, 0)::pg_catalog.regproc::pg_catalog.text AS serialize,
               NULLIF(a.aggdeserialfn, 0)::pg_catalog.regproc::pg_catalog.text AS deserialize,
               a.agginitval AS initial,
               NULLIF(a.aggmtransfn, 0)::pg_catalog.regproc::pg_catalog.text AS moving_transition,
               NULLIF(a.aggminvtransfn, 0)::pg_catalog.regproc::pg_catalog.text AS moving_inverse,
               CASE WHEN a.aggmtranstype <> 0 THEN pg_catalog.format_type(a.aggmtranstype, NULL) END AS moving_state_type,
               a.aggmtransspace AS moving_state_space,
               NULLIF(a.aggmfinalfn, 0)::pg_catalog.regproc::pg_catalog.text AS moving_final, a.aggmfinalextra AS moving_final_extra,
               a.aggminitval AS moving_initial,
               NULLIF(a.aggsortop, 0)::pg_catalog.regoperator::pg_catalog.text AS sort_operator
        FROM pg_catalog.pg_aggregate AS a
        WHERE a.aggfnoid = $1
        """

    // MARK: Types

    static func type(version: Int) -> String {
        """
        SELECT t.oid, t.typtype AS kind, pg_catalog.format_type(t.oid, NULL) AS qualified_name,
               pg_catalog.pg_get_userbyid(t.typowner) AS owner, pg_catalog.obj_description(t.oid, 'pg_type') AS comment,
               t.typcategory AS category, t.typelem AS element, c.relkind AS relation_kind,
               EXISTS (SELECT FROM pg_catalog.pg_type AS e WHERE e.oid = t.typelem AND e.typarray = t.oid) AS is_array,
               ARRAY(SELECT l.enumlabel FROM pg_catalog.pg_enum AS l WHERE l.enumtypid = t.oid ORDER BY l.enumsortorder) AS labels,
               CASE WHEN t.typtype = 'd' THEN pg_catalog.format_type(t.typbasetype, t.typtypmod) END AS base_type,
               t.typnotnull AS not_null, t.typdefault AS default_value,
               CASE WHEN t.typtype = 'd' AND t.typcollation <> bt.typcollation
                    THEN pg_catalog.quote_ident(cn.nspname) || '.' || pg_catalog.quote_ident(co.collname) END AS collation,
               pg_catalog.format_type(r.rngsubtype, NULL) AS subtype,
               CASE WHEN r.rngsubopc <> 0 AND NOT opc.opcdefault
                    THEN pg_catalog.quote_ident(opcn.nspname) || '.' || pg_catalog.quote_ident(opc.opcname) END AS subtype_opclass,
               CASE WHEN r.rngcollation <> 0 AND r.rngcollation <> st.typcollation
                    THEN pg_catalog.quote_ident(rcn.nspname) || '.' || pg_catalog.quote_ident(rco.collname) END AS range_collation,
               NULLIF(r.rngcanonical, 0)::pg_catalog.regproc::pg_catalog.text AS canonical,
               NULLIF(r.rngsubdiff, 0)::pg_catalog.regproc::pg_catalog.text AS subtype_diff,
               \(version >= 140_000 ? "pg_catalog.format_type(NULLIF(r.rngmultitypid, 0), NULL)" : "NULL::text") AS multirange,
               \(version >= 140_000 ? "mt.typname" : "NULL::name") AS multirange_name,
               t.typname AS name, n.nspname AS schema,
               t.typinput::pg_catalog.regproc::pg_catalog.text AS input, t.typoutput::pg_catalog.regproc::pg_catalog.text AS output,
               NULLIF(t.typreceive, 0)::pg_catalog.regproc::pg_catalog.text AS receive,
               NULLIF(t.typsend, 0)::pg_catalog.regproc::pg_catalog.text AS send,
               NULLIF(t.typmodin, 0)::pg_catalog.regproc::pg_catalog.text AS typmod_in,
               NULLIF(t.typmodout, 0)::pg_catalog.regproc::pg_catalog.text AS typmod_out,
               NULLIF(t.typanalyze, 0)::pg_catalog.regproc::pg_catalog.text AS analyze,
               t.typlen AS length, t.typbyval AS by_value, t.typalign AS alignment, t.typstorage AS storage,
               t.typispreferred AS preferred, t.typdelim AS delimiter, t.typcollation <> 0 AS collatable,
               CASE WHEN t.typelem <> 0 THEN pg_catalog.format_type(t.typelem, NULL) END AS element_type
        FROM pg_catalog.pg_type AS t
        JOIN pg_catalog.pg_namespace AS n ON n.oid = t.typnamespace
        LEFT JOIN pg_catalog.pg_class AS c ON c.oid = t.typrelid
        LEFT JOIN pg_catalog.pg_type AS bt ON bt.oid = t.typbasetype
        LEFT JOIN pg_catalog.pg_collation AS co ON co.oid = t.typcollation
        LEFT JOIN pg_catalog.pg_namespace AS cn ON cn.oid = co.collnamespace
        LEFT JOIN pg_catalog.pg_range AS r ON r.rngtypid = t.oid
        LEFT JOIN pg_catalog.pg_type AS st ON st.oid = r.rngsubtype
        LEFT JOIN pg_catalog.pg_opclass AS opc ON opc.oid = r.rngsubopc
        LEFT JOIN pg_catalog.pg_namespace AS opcn ON opcn.oid = opc.opcnamespace
        LEFT JOIN pg_catalog.pg_collation AS rco ON rco.oid = r.rngcollation
        LEFT JOIN pg_catalog.pg_namespace AS rcn ON rcn.oid = rco.collnamespace
        \(version >= 140_000 ? "LEFT JOIN pg_catalog.pg_type AS mt ON mt.oid = r.rngmultitypid" : "")
        WHERE t.oid = $1
        """
    }

    /// A composite type's attributes.
    static let typeAttributes = """
        SELECT a.attname AS name, pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
               CASE WHEN a.attcollation <> at.typcollation
                    THEN pg_catalog.quote_ident(cn.nspname) || '.' || pg_catalog.quote_ident(co.collname) END AS collation
        FROM pg_catalog.pg_type AS t
        JOIN pg_catalog.pg_attribute AS a ON a.attrelid = t.typrelid
        JOIN pg_catalog.pg_type AS at ON at.oid = a.atttypid
        LEFT JOIN pg_catalog.pg_collation AS co ON co.oid = a.attcollation
        LEFT JOIN pg_catalog.pg_namespace AS cn ON cn.oid = co.collnamespace
        WHERE t.oid = $1 AND a.attnum > 0 AND NOT a.attisdropped
        ORDER BY a.attnum
        """

    /// A domain's constraints: checks, and (from PostgreSQL 17) its named NOT NULL.
    static let domainConstraints = """
        SELECT con.conname AS name, con.contype AS kind, pg_catalog.pg_get_constraintdef(con.oid) AS definition,
               con.convalidated AS validated, pg_catalog.obj_description(con.oid, 'pg_constraint') AS comment
        FROM pg_catalog.pg_constraint AS con
        WHERE con.contypid = $1
        ORDER BY con.conname
        """

    // MARK: Schemas, extensions, roles, databases

    static let schema = """
        SELECT n.nspname AS name, pg_catalog.pg_get_userbyid(n.nspowner) AS owner, pg_catalog.obj_description(n.oid, 'pg_namespace') AS comment
        FROM pg_catalog.pg_namespace AS n
        WHERE n.nspname = $1
        """

    static let extensionNamed = """
        SELECT e.extname AS name, e.extversion AS version, n.nspname AS schema, pg_catalog.obj_description(e.oid, 'pg_extension') AS comment
        FROM pg_catalog.pg_extension AS e
        JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
        WHERE e.extname = $1
        """

    static let role = """
        SELECT r.oid, r.rolname AS name, r.rolsuper AS superuser, r.rolinherit AS inherit, r.rolcreaterole AS create_role,
               r.rolcreatedb AS create_database, r.rolcanlogin AS login, r.rolreplication AS replication, r.rolbypassrls AS bypass_rls,
               r.rolconnlimit AS connection_limit, r.rolvaliduntil::pg_catalog.text AS valid_until,
               pg_catalog.shobj_description(r.oid, 'pg_authid') AS comment
        FROM pg_catalog.pg_roles AS r
        WHERE r.rolname = $1
        """

    /// The roles a role is a member of, with each grant's options (inherit and set from PostgreSQL 16).
    static func memberships(version: Int) -> String {
        """
        SELECT g.rolname AS role, m.admin_option AS admin,
               \(version >= 160_000 ? "m.inherit_option" : "NULL::boolean") AS inherit,
               \(version >= 160_000 ? "m.set_option" : "NULL::boolean") AS set
        FROM pg_catalog.pg_auth_members AS m
        JOIN pg_catalog.pg_roles AS g ON g.oid = m.roleid
        WHERE m.member = $1
        ORDER BY g.rolname, m.admin_option DESC
        """
    }

    /// Settings a role or a database has (`ALTER ROLE … SET`, `ALTER DATABASE … SET`): for the role everywhere
    /// (`database` NULL) or in one database, or for a database and every role.
    static let roleSettings = """
        SELECT d.datname AS database, s.setconfig AS settings
        FROM pg_catalog.pg_db_role_setting AS s
        LEFT JOIN pg_catalog.pg_database AS d ON d.oid = s.setdatabase
        WHERE s.setrole = $1
        ORDER BY d.datname NULLS FIRST
        """

    static func database(version: Int) -> String {
        let provider = version >= 150_000 ? "d.datlocprovider::pg_catalog.text" : "'c'"
        let locale = version >= 170_000 ? "d.datlocale" : version >= 150_000 ? "d.daticulocale" : "NULL::text"
        let rules = version >= 160_000 ? "d.daticurules" : "NULL::text"
        return """
            SELECT d.datname AS name, pg_catalog.pg_get_userbyid(d.datdba) AS owner, pg_catalog.pg_encoding_to_char(d.encoding) AS encoding,
                   d.datcollate AS lc_collate, d.datctype AS lc_ctype, \(provider) AS locale_provider, \(locale) AS locale, \(rules) AS icu_rules,
                   d.datistemplate AS is_template, d.datallowconn AS allow_connections, d.datconnlimit AS connection_limit,
                   ts.spcname AS tablespace, pg_catalog.shobj_description(d.oid, 'pg_database') AS comment,
                   (SELECT s.setconfig FROM pg_catalog.pg_db_role_setting AS s WHERE s.setdatabase = d.oid AND s.setrole = 0) AS settings
            FROM pg_catalog.pg_database AS d
            LEFT JOIN pg_catalog.pg_tablespace AS ts ON ts.oid = d.dattablespace
            WHERE d.datname = $1
            """
    }
}
