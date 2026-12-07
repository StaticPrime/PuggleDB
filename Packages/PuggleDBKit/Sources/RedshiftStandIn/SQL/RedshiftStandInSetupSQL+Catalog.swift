extension RedshiftStandInSetupSQL {
    /// Redshift's catalog views, made in `pg_catalog` with the columns and types their pages list
    /// (https://docs.aws.amazon.com/redshift/latest/dg/): databases, schemas, tables and columns (SVV_REDSHIFT_*,
    /// SVV_ALL_*, SVV_TABLES, SVV_COLUMNS, PG_TABLE_DEF, PG_CLASS_INFO, PG_ATTRIBUTE_INFO), external schemas, tables
    /// and columns (SVV_EXTERNAL_*), functions (SVV_REDSHIFT_FUNCTIONS, PG_PROC_INFO), materialized views (SVV_MV_INFO,
    /// SVV_MV_DEPENDENCY), datashares (SVV_DATASHARE*) and CURRENT_NAMESPACE, users, groups and roles (SVV_USER_INFO,
    /// PG_USER_INFO, SVL_USER_INFO, SVV_ROLES, SVV_USER_GRANTS, SVV_ROLE_GRANTS, and pg_user and pg_group, which list
    /// Redshift's users and groups only), privileges (SVV_*_PRIVILEGES, SVV_DEFAULT_PRIVILEGES), identity providers,
    /// and the functions PG_GET_COLS and PG_GET_LATE_BINDING_VIEW_COLS; with them, the helpers the SHOW functions share
    /// (r_SHOW_TABLE.html and the other r_SHOW_* pages).
    ///
    /// Databases and their privileges are listed for the whole cluster; everything else is the current database's (the
    /// front runs a question about another database on a connection to it). Each user sees what Redshift shows them
    /// (cm_chap_system-tables.html): the superuser-visible views nothing of others', the user-visible views their own
    /// rows (all with SYSLOG ACCESS UNRESTRICTED), the privilege views the identities they have or own, the metadata
    /// views what they own or hold privileges on, and PG_TABLE_DEF every table on their search path. The views
    /// read the stand-in's tables with their owner's rights; the SHOW functions, which run as their caller, read the
    /// same facts through the SECURITY DEFINER `relation_*` helpers here.
    ///
    /// Roles the server keeps for itself (PostgreSQL's built-in roles and the superuser the stand-in runs as) show as
    /// rdsdb, which Redshift has own the system schemas and databases.
    static let catalogViews = Part(name: "catalogViews", sql: #"""
    -- MARK: Helpers

    -- Whether the catalog views list a schema: not the stand-in's own, PostgreSQL's TOAST schemas or another session's
    -- temporary schema.
    CREATE OR REPLACE FUNCTION pg_standin.is_listed_schema(schema_id oid, schema_name name) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT schema_name <> 'pg_standin' AND NOT starts_with(schema_name::text, 'pg_toast')
               AND (NOT starts_with(schema_name::text, 'pg_temp_') OR schema_id = pg_catalog.pg_my_temp_schema())
        $f$;

    -- Whether the catalog views list a database: not a template, nor the server's own postgres database.
    CREATE OR REPLACE FUNCTION pg_standin.is_listed_database(database_name name, is_template boolean, allows_connections boolean) RETURNS boolean
        LANGUAGE sql IMMUTABLE
        AS $f$ SELECT NOT is_template AND allows_connections AND database_name <> 'postgres' $f$;

    -- The role a catalog row names, as Redshift shows it: the server's own roles show as rdsdb.
    CREATE OR REPLACE FUNCTION pg_standin.shown_role_id(role_id oid) RETURNS oid
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN coalesce(pg_standin.is_hidden_role((SELECT r.rolname::text FROM pg_catalog.pg_roles r WHERE r.oid = role_id)), false)
                        THEN coalesce((SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = 'rdsdb'), role_id)
                        ELSE role_id END
        $f$;

    -- A role's name as the catalog views show it: public for PUBLIC (0), rdsdb for the server's own roles.
    CREATE OR REPLACE FUNCTION pg_standin.shown_role_name(role_id oid) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN role_id = 0 THEN 'public'
                        ELSE (SELECT CASE WHEN pg_standin.is_hidden_role(r.rolname::text) THEN 'rdsdb' ELSE r.rolname::text END
                                FROM pg_catalog.pg_roles r WHERE r.oid = role_id) END
        $f$;

    -- What a grantee is to Redshift (identity_type): public, user, group or role; rdsdb is a user.
    CREATE OR REPLACE FUNCTION pg_standin.identity_type(role_id oid) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN role_id = 0 THEN 'public'
                        WHEN pg_standin.shown_role_name(role_id) = 'rdsdb' THEN 'user'
                        ELSE pg_standin.principal_kind(role_id) END
        $f$;

    -- Whether the current user holds an identity's grants: it's PUBLIC, the user, or a group or role they belong to.
    CREATE OR REPLACE FUNCTION pg_standin.holds_identity(role_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN role_id = 0 THEN true
                        WHEN NOT EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.oid = role_id) THEN false
                        ELSE pg_catalog.pg_has_role(role_id, 'MEMBER') END
        $f$;

    -- Whether a user without ACCESS SYSTEM TABLE sees a row about an identity: one they have (PUBLIC, themselves, their
    -- groups and roles) or a role they own (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ROLE_GRANTS.html).
    CREATE OR REPLACE FUNCTION pg_standin.sees_identity(role_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_standin.holds_identity(role_id)
                OR (role_id <> 0 AND coalesce(pg_standin.role_setting(role_id, 'owner') = current_user::text, false))
        $f$;

    -- Whether the current user acts as a role (owns what it owns): it's the user, or a role they belong to.
    CREATE OR REPLACE FUNCTION pg_standin.acts_as(role_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN NOT EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.oid = role_id) THEN false
                        ELSE pg_catalog.pg_has_role(role_id, 'USAGE') END
        $f$;

    -- Whether the current user sees a schema in the metadata views and SHOW: they own it or may use it
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_SCHEMAS.html).
    CREATE OR REPLACE FUNCTION pg_standin.can_see_schema(schema_id oid, owner_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$ SELECT pg_catalog.pg_has_role(owner_id, 'USAGE') OR pg_catalog.has_schema_privilege(schema_id, 'USAGE') $f$;

    -- Whether the current user sees a table or view: they own it, or may use its schema and select from it or one of
    -- its columns (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html).
    CREATE OR REPLACE FUNCTION pg_standin.can_see_relation(relation_id oid, owner_id oid, schema_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_catalog.pg_has_role(owner_id, 'USAGE')
                OR (pg_catalog.has_schema_privilege(schema_id, 'USAGE') AND pg_catalog.has_any_column_privilege(relation_id, 'SELECT'))
        $f$;

    -- Whether the current user sees a column: they own its table, or may use its schema and select from the table or
    -- the column (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_COLUMNS.html).
    CREATE OR REPLACE FUNCTION pg_standin.can_see_column(relation_id oid, owner_id oid, schema_id oid, column_number smallint) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_catalog.pg_has_role(owner_id, 'USAGE')
                OR (pg_catalog.has_schema_privilege(schema_id, 'USAGE')
                    AND coalesce(pg_catalog.has_column_privilege(relation_id, column_number, 'SELECT'), false))
        $f$;

    -- Whether the current user sees a function or procedure: they own it, or may use its schema and run it
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_FUNCTIONS.html).
    CREATE OR REPLACE FUNCTION pg_standin.can_see_routine(routine_id oid, owner_id oid, schema_id oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_catalog.pg_has_role(owner_id, 'USAGE')
                OR (pg_catalog.has_schema_privilege(schema_id, 'USAGE') AND pg_catalog.has_function_privilege(routine_id, 'EXECUTE'))
        $f$;

    -- A CHAR, VARCHAR or VARBYTE column's declared length; -1 when none was kept (routine arguments).
    CREATE OR REPLACE FUNCTION pg_standin.type_length(type_id oid, type_mod integer) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN type_id IN ('pg_catalog.bpchar'::regtype::oid, 'pg_catalog.varchar'::regtype::oid)
                             OR pg_catalog.format_type(type_id, NULL) = 'varbyte'
                        THEN CASE WHEN type_mod >= 4 THEN type_mod - 4 ELSE -1 END END
        $f$;

    -- A numeric type's precision: bits for the integer and floating-point types, digits for DECIMAL.
    CREATE OR REPLACE FUNCTION pg_standin.type_precision(type_id oid, type_mod integer) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE type_id
                       WHEN 'pg_catalog.int2'::regtype::oid THEN 16 WHEN 'pg_catalog.int4'::regtype::oid THEN 32
                       WHEN 'pg_catalog.int8'::regtype::oid THEN 64 WHEN 'pg_catalog.float4'::regtype::oid THEN 24
                       WHEN 'pg_catalog.float8'::regtype::oid THEN 53
                       WHEN 'pg_catalog.numeric'::regtype::oid THEN CASE WHEN type_mod >= 4 THEN ((type_mod - 4) >> 16) & 65535 END
                   END
        $f$;

    -- A numeric type's scale: 0 for the integer types, DECIMAL's declared scale.
    CREATE OR REPLACE FUNCTION pg_standin.type_scale(type_id oid, type_mod integer) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN type_id IN ('pg_catalog.int2'::regtype::oid, 'pg_catalog.int4'::regtype::oid, 'pg_catalog.int8'::regtype::oid) THEN 0
                        WHEN type_id = 'pg_catalog.numeric'::regtype::oid THEN CASE WHEN type_mod >= 4 THEN (type_mod - 4) & 65535 END
                   END
        $f$;

    -- The base of a numeric type's precision (SVV_COLUMNS.numeric_precision_radix).
    CREATE OR REPLACE FUNCTION pg_standin.type_precision_radix(type_id oid) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN type_id IN ('pg_catalog.int2'::regtype::oid, 'pg_catalog.int4'::regtype::oid, 'pg_catalog.int8'::regtype::oid,
                                         'pg_catalog.float4'::regtype::oid, 'pg_catalog.float8'::regtype::oid) THEN 2
                        WHEN type_id = 'pg_catalog.numeric'::regtype::oid THEN 10 END
        $f$;

    -- A date or time type's fractional-second digits (SVV_COLUMNS.datetime_precision).
    CREATE OR REPLACE FUNCTION pg_standin.type_datetime_precision(type_id oid, type_mod integer) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN type_id = 'pg_catalog.date'::regtype::oid THEN 0
                        WHEN type_id IN ('pg_catalog.time'::regtype::oid, 'pg_catalog.timetz'::regtype::oid,
                                         'pg_catalog.timestamp'::regtype::oid, 'pg_catalog.timestamptz'::regtype::oid)
                        THEN CASE WHEN type_mod >= 0 THEN type_mod ELSE 6 END END
        $f$;

    -- An identity column's seed and step, as IDENTITY(seed,step) gives them: "1,1".
    CREATE OR REPLACE FUNCTION pg_standin.identity_options(table_id oid, column_number smallint) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT s.seqstart::text || ',' || s.seqincrement::text
              FROM pg_catalog.pg_depend d
              JOIN pg_catalog.pg_sequence s ON s.seqrelid = d.objid
             WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.refclassid = 'pg_catalog.pg_class'::regclass
               AND d.refobjid = table_id AND d.refobjsubid = column_number AND d.deptype IN ('i', 'a')
             LIMIT 1
        $f$;

    -- A column's default as Redshift's catalogs write it: the expression, or an identity column's generator,
    -- "identity"(table, column index, 'seed,step'::text) for IDENTITY(seed, step) and
    -- default_identity(table, column index, 'seed,step'::text) for GENERATED BY DEFAULT AS IDENTITY(seed, step).
    CREATE OR REPLACE FUNCTION pg_standin.column_default_text(table_id oid, column_number smallint) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN a.attidentity IN ('a', 'd')
                        THEN CASE a.attidentity WHEN 'a' THEN '"identity"(' ELSE 'default_identity(' END
                             || table_id::text || ', ' || (column_number - 1)::text || ', '''
                             || coalesce(pg_standin.identity_options(table_id, column_number), '1,1') || '''::text)'
                        WHEN a.atthasdef
                        THEN (SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid) FROM pg_catalog.pg_attrdef d
                               WHERE d.adrelid = table_id AND d.adnum = column_number) END
              FROM pg_catalog.pg_attribute a
             WHERE a.attrelid = table_id AND a.attnum = column_number
        $f$;

    -- A column's encoding: the one given, or its type's default (raw for sort-key columns and temporary tables).
    CREATE OR REPLACE FUNCTION pg_standin.encoding_of(given text, type_id oid, in_sort_key boolean, is_temporary boolean) RETURNS text
        LANGUAGE sql STABLE
        AS $f$ SELECT lower(coalesce(given, pg_standin.default_encoding(pg_catalog.format_type(type_id, NULL), in_sort_key, is_temporary))) $f$;

    -- An encoding as PG_TABLE_DEF and SVV_REDSHIFT_COLUMNS write it: none for raw.
    CREATE OR REPLACE FUNCTION pg_standin.encoding_label(encoding text) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$ SELECT CASE WHEN lower(encoding) = 'raw' THEN 'none' ELSE lower(encoding) END $f$;

    -- A column's place in a sort key: its position, negative at odd positions of an interleaved key (-1, 2, -3…, as
    -- https://docs.aws.amazon.com/redshift/latest/dg/r_PG_TABLE_DEF.html and r_SHOW_COLUMNS.html show), 0 outside it.
    CREATE OR REPLACE FUNCTION pg_standin.sort_position(sortkey smallint[], sortkey_style text, column_number smallint) RETURNS integer
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE WHEN p IS NULL THEN 0 WHEN sortkey_style = 'INTERLEAVED' AND p % 2 = 1 THEN -p ELSE p END
              FROM (SELECT array_position(sortkey, column_number) AS p) AS x
        $f$;

    -- Whether a column is its table's distribution key (DISTSTYLE KEY, or AUTO that chose KEY).
    CREATE OR REPLACE FUNCTION pg_standin.is_distkey(diststyle text, effective_diststyle text, distkey smallint, column_number smallint) RETURNS boolean
        LANGUAGE sql IMMUTABLE
        AS $f$ SELECT coalesce(distkey = column_number AND (diststyle = 'KEY' OR (diststyle = 'AUTO' AND effective_diststyle = 'KEY')), false) $f$;

    -- pg_class's reldiststyle on Redshift (0 EVEN, 1 KEY, 8 ALL, 9 AUTO) or, effective, PG_CLASS_INFO's
    -- releffectivediststyle (AUTO as 10 ALL, 11 EVEN, 12 KEY) (https://docs.aws.amazon.com/redshift/latest/dg/r_PG_CLASS_INFO.html).
    CREATE OR REPLACE FUNCTION pg_standin.diststyle_number(diststyle text, effective_diststyle text, effective boolean) RETURNS integer
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE diststyle WHEN 'EVEN' THEN 0 WHEN 'KEY' THEN 1 WHEN 'ALL' THEN 8
                       ELSE CASE WHEN NOT effective THEN 9 WHEN effective_diststyle = 'EVEN' THEN 11
                                 WHEN effective_diststyle = 'KEY' THEN 12 ELSE 10 END END
        $f$;

    -- The letters of one ACL entry in Redshift's order (arwdRxtXUCTDPA), * after those held WITH GRANT OPTION:
    -- TRUNCATE is P, and holding every table privilege also holds RULE, DROP and ALTER (R, D, A), as GRANT ALL does on
    -- Redshift; PostgreSQL's CONNECT, MAINTAIN and SET have no letter (https://docs.aws.amazon.com/redshift/latest/dg/r_PG_DEFAULT_ACL.html).
    CREATE OR REPLACE FUNCTION pg_standin.acl_letters(privileges text[], grantable boolean[]) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            WITH given AS (
                SELECT CASE p.privilege WHEN 'INSERT' THEN 'a' WHEN 'SELECT' THEN 'r' WHEN 'UPDATE' THEN 'w'
                                        WHEN 'DELETE' THEN 'd' WHEN 'REFERENCES' THEN 'x' WHEN 'TRIGGER' THEN 't'
                                        WHEN 'EXECUTE' THEN 'X' WHEN 'USAGE' THEN 'U' WHEN 'CREATE' THEN 'C'
                                        WHEN 'TEMPORARY' THEN 'T' WHEN 'TRUNCATE' THEN 'P' END AS letter,
                       p.grantable
                  FROM unnest(privileges, grantable) AS p(privilege, grantable)
            ), letters AS (
                SELECT g.letter, g.grantable FROM given g WHERE g.letter IS NOT NULL
                UNION ALL
                SELECT x.letter, (SELECT bool_and(g.grantable) FROM given g WHERE g.letter IS NOT NULL)
                  FROM unnest(ARRAY['R', 'D', 'A']) AS x(letter)
                 WHERE (SELECT count(DISTINCT g.letter) FROM given g WHERE g.letter IN ('a', 'r', 'w', 'd', 'x', 't', 'P')) = 7
            )
            SELECT string_agg(l.letter || CASE WHEN l.grantable THEN '*' ELSE '' END, '' ORDER BY strpos('arwdRxtXUCTDPA', l.letter))
              FROM letters l
        $f$;

    -- An ACL as Redshift's *_acl columns write it: grantee=letters/grantor entries joined with ~, PUBLIC's grantee
    -- empty, a group's written "group name"; NULL when nothing was granted (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html).
    CREATE OR REPLACE FUNCTION pg_standin.redshift_acl(acl aclitem[]) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT string_agg(entries.entry, '~' ORDER BY entries.position)
              FROM (SELECT i.position,
                           CASE WHEN e.grantee = 0 THEN ''
                                WHEN pg_standin.identity_type(e.grantee) = 'group' THEN 'group ' || pg_standin.shown_role_name(e.grantee)
                                ELSE pg_standin.shown_role_name(e.grantee) END
                           || '=' || pg_standin.acl_letters(array_agg(e.privilege_type), array_agg(e.is_grantable))
                           || '/' || pg_standin.shown_role_name(e.grantor) AS entry
                      FROM unnest(acl) WITH ORDINALITY AS i(item, position)
                      CROSS JOIN LATERAL pg_catalog.aclexplode(ARRAY[i.item]) AS e
                     GROUP BY i.position, e.grantee, e.grantor) AS entries
             WHERE entries.entry IS NOT NULL
        $f$;

    -- The privileges an ACL grants, one row each, as the SVV_*_PRIVILEGES views and SHOW GRANTS list them: what an owner
    -- holds by owning isn't a grant, TEMPORARY is TEMP, holding every table privilege also holds RULE, DROP and ALTER,
    -- and only users hold a grant option (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_RELATION_PRIVILEGES.html).
    CREATE OR REPLACE FUNCTION pg_standin.acl_privileges(acl aclitem[], owner_id oid, is_relation boolean)
        RETURNS TABLE (privilege_type text, identity_id integer, identity_name text, identity_type text, admin_option boolean,
                       grantor_name text, grantee oid)
        LANGUAGE sql STABLE
        AS $f$
            WITH entries AS (
                SELECT e.grantee, e.grantor, e.privilege_type, e.is_grantable
                  FROM pg_catalog.aclexplode(acl) AS e
                 WHERE NOT (e.grantee = owner_id AND e.grantor = owner_id)
                   AND e.privilege_type NOT IN ('CONNECT', 'MAINTAIN', 'SET', 'ALTER SYSTEM')
            ), granted AS (
                SELECT e.grantee, e.grantor, CASE e.privilege_type WHEN 'TEMPORARY' THEN 'TEMP' ELSE e.privilege_type END AS privilege_type,
                       e.is_grantable
                  FROM entries e
                UNION ALL
                SELECT f.grantee, f.grantor, x.privilege_type, f.is_grantable
                  FROM (SELECT e.grantee, e.grantor, bool_and(e.is_grantable) AS is_grantable
                          FROM entries e
                         WHERE is_relation AND e.privilege_type IN ('INSERT', 'SELECT', 'UPDATE', 'DELETE', 'REFERENCES', 'TRIGGER', 'TRUNCATE')
                         GROUP BY e.grantee, e.grantor
                        HAVING count(DISTINCT e.privilege_type) = 7) AS f
                 CROSS JOIN unnest(ARRAY['RULE', 'DROP', 'ALTER']) AS x(privilege_type)
            )
            SELECT g.privilege_type, g.grantee::integer, pg_standin.shown_role_name(g.grantee), pg_standin.identity_type(g.grantee),
                   g.is_grantable AND pg_standin.identity_type(g.grantee) = 'user', pg_standin.shown_role_name(g.grantor), g.grantee
              FROM granted g
        $f$;

    -- The order SHOW GRANTS lists a grantee's privileges in: Redshift's ACL letter order.
    CREATE OR REPLACE FUNCTION pg_standin.privilege_rank(privilege_type text) RETURNS integer
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT coalesce(array_position(ARRAY['INSERT', 'SELECT', 'UPDATE', 'DELETE', 'RULE', 'REFERENCES', 'TRIGGER', 'EXECUTE',
                                                 'USAGE', 'CREATE', 'TEMP', 'DROP', 'TRUNCATE', 'ALTER', 'SHARE'], upper(privilege_type)), 99)
        $f$;

    -- An external schema's kind (SVV_EXTERNAL_SCHEMAS.eskind): 1 DATA CATALOG, 3 POSTGRES, 4 a database of this
    -- cluster (FROM REDSHIFT); other sources keep their number in the schema's options as "eskind"
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_SCHEMAS.html).
    CREATE OR REPLACE FUNCTION pg_standin.eskind(source text, options jsonb) RETURNS smallint
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT (CASE upper(source) WHEN 'DATA CATALOG' THEN 1 WHEN 'POSTGRES' THEN 3 WHEN 'REDSHIFT' THEN 4
                         ELSE CASE WHEN options ->> 'eskind' ~ '^[0-9]+$' THEN (options ->> 'eskind')::integer ELSE 1 END END)::smallint
        $f$;

    -- A JSON object as Redshift writes options and parameters: {"KEY":"value",…}, without spaces.
    CREATE OR REPLACE FUNCTION pg_standin.options_text(document jsonb) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE WHEN document IS NULL THEN NULL
                        WHEN jsonb_typeof(document) <> 'object' THEN document::text
                        ELSE '{' || coalesce((SELECT string_agg(to_json(e.key)::text || ':' || e.value::text, ',' ORDER BY e.key)
                                                FROM jsonb_each(document) AS e), '') || '}' END
        $f$;

    -- A JSON array, or an empty one in place of anything else.
    CREATE OR REPLACE FUNCTION pg_standin.json_array_or_empty(document jsonb) RETURNS jsonb
        LANGUAGE sql IMMUTABLE
        AS $f$ SELECT CASE WHEN jsonb_typeof(document) = 'array' THEN document ELSE '[]'::jsonb END $f$;

    -- A table's Redshift attributes (defaults when none were kept), for the SHOW functions, which run as their caller
    -- and so can't read the stand-in's tables: the facts pg_class and PG_CLASS_INFO show every user.
    CREATE OR REPLACE FUNCTION pg_standin.relation_attributes(table_id oid) RETURNS pg_standin.table_attributes
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$ SELECT * FROM pg_standin.attributes_of(table_id) $f$;

    -- A view's late-binding and materialized-view attributes (all NULL for a view without them), for the SHOW functions.
    CREATE OR REPLACE FUNCTION pg_standin.relation_view_attributes(view_id oid) RETURNS pg_standin.view_attributes
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$ SELECT * FROM pg_standin.view_attributes v WHERE v.reloid = view_id $f$;

    -- A table column's encoding, lower case, for the SHOW functions.
    CREATE OR REPLACE FUNCTION pg_standin.relation_column_encoding(table_id oid, column_number smallint) RETURNS text
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$ SELECT lower(pg_standin.column_encoding(table_id, column_number)) $f$;

    -- The late-binding views' OIDs, for PG_GET_LATE_BINDING_VIEW_COLS (their columns are in pg_attribute).
    CREATE OR REPLACE FUNCTION pg_standin.late_binding_views() RETURNS SETOF oid
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$ SELECT v.reloid FROM pg_standin.view_attributes v WHERE v.late_binding $f$;

    -- MARK: Databases and schemas

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_REDSHIFT_DATABASES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_redshift_databases AS
    SELECT d.datname::varchar(128) AS database_name,
           pg_standin.shown_role_id(d.datdba)::integer AS database_owner,
           coalesce(pg_standin.database_setting(d.oid, 'database_type'), 'local')::varchar(32) AS database_type,
           pg_standin.redshift_acl(d.datacl)::varchar(128) AS database_acl,
           NULL::varchar(128) AS database_options, -- CREATE DATABASE's options aren't kept
           (CASE pg_standin.database_setting(d.oid, 'isolation') WHEN 'serializable' THEN 'Serializable'
                 ELSE 'Snapshot Isolation' END)::varchar(128) AS database_isolation_level
      FROM pg_catalog.pg_database d
     WHERE pg_standin.is_listed_database(d.datname, d.datistemplate, d.datallowconn);
    GRANT SELECT ON pg_catalog.svv_redshift_databases TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_SCHEMAS.html
    CREATE OR REPLACE VIEW pg_catalog.svv_external_schemas AS
    SELECT n.oid AS esoid,
           pg_standin.eskind(e.source, e.options) AS eskind,
           n.nspname AS schemaname,
           pg_standin.shown_role_id(n.nspowner)::integer AS esowner,
           e.external_database AS databasename,
           pg_standin.options_text(e.options - 'eskind') AS esoptions
      FROM pg_standin.external_schemas e
      JOIN pg_catalog.pg_namespace n ON n.oid = e.schema_oid
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_external_schemas TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_DATABASES.html (the external databases that DATA
    -- CATALOG schemas name; their location and parameters aren't kept)
    CREATE OR REPLACE VIEW pg_catalog.svv_external_databases AS
    SELECT DISTINCT ON (s.databasename)
           s.eskind::integer AS eskind, s.esoptions, s.databasename, ''::text AS location, '{}'::text AS parameters
      FROM pg_catalog.svv_external_schemas s
     WHERE s.eskind IN (1, 2) AND s.databasename <> ''
     ORDER BY s.databasename, s.esoid;
    GRANT SELECT ON pg_catalog.svv_external_databases TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ALL_SCHEMAS.html
    CREATE OR REPLACE VIEW pg_catalog.svv_all_schemas AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           pg_standin.shown_role_id(n.nspowner)::integer AS schema_owner,
           (CASE WHEN e.schema_oid IS NULL THEN 'local' ELSE 'external' END)::varchar(128) AS schema_type,
           pg_standin.redshift_acl(n.nspacl)::varchar(128) AS schema_acl,
           e.external_database::varchar(128) AS source_database,
           pg_standin.options_text(e.options - 'eskind')::varchar(256) AS schema_option
      FROM pg_catalog.pg_namespace n
      LEFT JOIN pg_standin.external_schemas e ON e.schema_oid = n.oid
     WHERE pg_standin.is_listed_schema(n.oid, n.nspname) AND pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_all_schemas TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_REDSHIFT_SCHEMAS.html
    CREATE OR REPLACE VIEW pg_catalog.svv_redshift_schemas AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           pg_standin.shown_role_id(n.nspowner)::integer AS schema_owner,
           'local'::varchar(16) AS schema_type,
           pg_standin.redshift_acl(n.nspacl)::varchar(128) AS schema_acl,
           NULL::varchar(128) AS schema_option -- local schemas have none
      FROM pg_catalog.pg_namespace n
     WHERE pg_standin.is_listed_schema(n.oid, n.nspname) AND pg_standin.can_see_schema(n.oid, n.nspowner)
       AND NOT EXISTS (SELECT FROM pg_standin.external_schemas e WHERE e.schema_oid = n.oid);
    GRANT SELECT ON pg_catalog.svv_redshift_schemas TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_SCHEMA_QUOTA_STATE.html (provisioned clusters only): each
    -- schema with a quota, the disk space its tables and materialized views take with their indexes (in megabytes,
    -- rounded up), and that space as a percentage of the quota. Superusers see every schema, other users the schemas
    -- they own or may use.
    CREATE OR REPLACE VIEW pg_catalog.svv_schema_quota_state AS
    SELECT n.oid::integer AS schema_id, n.nspname::character(128) AS schema_name,
           pg_standin.shown_role_id(n.nspowner)::integer AS schema_owner, q.quota_mb::integer AS quota, u.disk_usage,
           round(u.disk_usage::numeric * 100 / nullif(q.quota_mb, 0), 2)::double precision AS disk_usage_pct
      FROM pg_standin.schema_quotas q
      JOIN pg_catalog.pg_namespace n ON n.oid = q.schema_id
     CROSS JOIN LATERAL (SELECT ceil(coalesce(sum(pg_catalog.pg_total_relation_size(c.oid)), 0) / 1048576.0)::integer AS disk_usage
                           FROM pg_catalog.pg_class c WHERE c.relnamespace = n.oid AND c.relkind IN ('r', 'p', 'm')) AS u
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_schema_quota_state TO PUBLIC;

    -- MARK: External tables

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_TABLES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_external_tables AS
    SELECT current_database()::text AS redshift_database_name,
           n.nspname::text AS schemaname,
           t.table_name AS tablename,
           'EXTERNAL TABLE'::text AS tabletype,
           t.location,
           t.input_format,
           t.output_format,
           t.serialization_lib,
           pg_standin.options_text(t.serde_parameters) AS serde_parameters,
           0 AS compressed,
           pg_standin.options_text(t.parameters) AS parameters
      FROM pg_standin.external_tables t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.schema_oid
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_external_tables TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_COLUMNS.html (columns, then the partition
    -- columns, from the JSON arrays of {"name", "type"} the stand-in keeps)
    CREATE OR REPLACE VIEW pg_catalog.svv_external_columns AS
    SELECT current_database()::text AS redshift_database_name,
           n.nspname::text AS schemaname,
           t.table_name AS tablename,
           coalesce(c.item ->> 'name', c.item ->> 0) AS columnname,
           coalesce(c.item ->> 'type', c.item ->> 1) AS external_type,
           c.position::integer AS columnnum,
           0 AS part_key,
           'true'::text AS is_nullable
      FROM pg_standin.external_tables t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.schema_oid
     CROSS JOIN LATERAL jsonb_array_elements(pg_standin.json_array_or_empty(t.columns)) WITH ORDINALITY AS c(item, position)
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner)
    UNION ALL
    SELECT current_database()::text, n.nspname::text, t.table_name,
           coalesce(p.item ->> 'name', p.item ->> 0), coalesce(p.item ->> 'type', p.item ->> 1),
           (jsonb_array_length(pg_standin.json_array_or_empty(t.columns)) + p.position)::integer, p.position::integer, 'true'::text
      FROM pg_standin.external_tables t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.schema_oid
     CROSS JOIN LATERAL jsonb_array_elements(pg_standin.json_array_or_empty(t.partition_columns)) WITH ORDINALITY AS p(item, position)
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_external_columns TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_PARTITIONS.html (the partitions ALTER TABLE … ADD
    -- PARTITION gave each external table, in the order they came; values is a JSON list in the partition columns'
    -- order)
    CREATE OR REPLACE VIEW pg_catalog.svv_external_partitions AS
    SELECT n.nspname::text AS schemaname, t.table_name AS tablename,
           (SELECT '[' || coalesce(string_agg(to_json(v.value)::text, ',' ORDER BY v.position), '') || ']'
              FROM jsonb_array_elements_text(pg_standin.json_array_or_empty(p.item -> 'values')) WITH ORDINALITY AS v(value, position)) AS "values",
           p.item ->> 'location' AS location, p.item ->> 'input_format' AS input_format, p.item ->> 'output_format' AS output_format,
           p.item ->> 'serialization_lib' AS serialization_lib,
           pg_standin.options_text(coalesce(p.item -> 'serde_parameters', '{}')) AS serde_parameters, 0 AS compressed,
           pg_standin.options_text(coalesce(p.item -> 'parameters', '{}')) AS parameters
      FROM pg_standin.external_tables t
      JOIN pg_catalog.pg_namespace n ON n.oid = t.schema_oid
     CROSS JOIN LATERAL jsonb_array_elements(pg_standin.json_array_or_empty(t.partitions)) WITH ORDINALITY AS p(item, position)
     WHERE pg_standin.can_see_schema(n.oid, n.nspowner);
    GRANT SELECT ON pg_catalog.svv_external_partitions TO PUBLIC;

    -- MARK: Tables

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_REDSHIFT_TABLES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_redshift_tables AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           c.relname::varchar(128) AS table_name,
           (CASE WHEN c.relkind IN ('v', 'm') THEN 'VIEW' ELSE 'TABLE' END)::varchar(128) AS table_type,
           pg_standin.redshift_acl(c.relacl)::varchar(128) AS table_acl,
           pg_catalog.obj_description(c.oid, 'pg_class')::varchar(128) AS remarks,
           pg_standin.shown_role_name(c.relowner)::varchar(128) AS table_owner
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace);
    GRANT SELECT ON pg_catalog.svv_redshift_tables TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ALL_TABLES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_all_tables AS
    SELECT t.database_name, t.schema_name, t.table_name, t.table_acl, t.table_type, t.remarks::varchar(256) AS remarks
      FROM pg_catalog.svv_redshift_tables t
    UNION ALL
    SELECT current_database()::varchar(128), x.schemaname::varchar(128), x.tablename::varchar(128), NULL::varchar(128),
           'EXTERNAL TABLE'::varchar(128), NULL::varchar(256)
      FROM pg_catalog.svv_external_tables x;
    GRANT SELECT ON pg_catalog.svv_all_tables TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TABLES.html (information_schema's table types)
    CREATE OR REPLACE VIEW pg_catalog.svv_tables AS
    SELECT current_database()::text AS table_catalog,
           n.nspname::text AS table_schema,
           c.relname::text AS table_name,
           CASE WHEN c.relkind IN ('v', 'm') THEN 'VIEW' WHEN c.relpersistence = 't' THEN 'LOCAL TEMPORARY' ELSE 'BASE TABLE' END AS table_type,
           pg_catalog.obj_description(c.oid, 'pg_class') AS remarks
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace)
    UNION ALL
    SELECT x.redshift_database_name, x.schemaname, x.tablename, 'EXTERNAL TABLE', NULL::text
      FROM pg_catalog.svv_external_tables x;
    GRANT SELECT ON pg_catalog.svv_tables TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_PG_CLASS_INFO.html (pg_class's columns, oid as reloid, then
    -- Redshift's reldiststyle and PG_CLASS_INFO's own; distribution styles only for user tables, 0 for the rest)
    CREATE OR REPLACE VIEW pg_catalog.pg_class_info AS
    SELECT c.oid AS reloid, c.relname, c.relnamespace, c.reltype, c.reloftype, c.relowner, c.relam, c.relfilenode,
           c.reltablespace, c.relpages, c.reltuples, c.relallvisible, c.reltoastrelid, c.relhasindex, c.relisshared,
           c.relpersistence, c.relkind, c.relnatts, c.relchecks, c.relhasrules, c.relhastriggers, c.relhassubclass,
           c.relrowsecurity, c.relforcerowsecurity, c.relispopulated, c.relreplident, c.relispartition, c.relrewrite,
           c.relfrozenxid, c.relminmxid, c.relacl, c.reloptions, c.relpartbound,
           CASE WHEN k.user_table THEN pg_standin.diststyle_number(coalesce(ta.diststyle, 'AUTO'), coalesce(ta.effective_diststyle, 'ALL'), false)
                ELSE 0 END AS reldiststyle,
           coalesce(ta.created_at, va.created_at) AS relcreationtime,
           CASE WHEN k.user_table THEN pg_standin.diststyle_number(coalesce(ta.diststyle, 'AUTO'), coalesce(ta.effective_diststyle, 'ALL'), true)
                ELSE 0 END AS releffectivediststyle
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     CROSS JOIN LATERAL (SELECT c.relkind IN ('r', 'p', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_standin')
                                AND NOT starts_with(n.nspname::text, 'pg_toast') AS user_table) AS k
      LEFT JOIN pg_standin.table_attributes ta ON ta.reloid = c.oid
      LEFT JOIN pg_standin.view_attributes va ON va.reloid = c.oid;
    GRANT SELECT ON pg_catalog.pg_class_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_MV_INFO.html (user-visible: each user's own materialized
    -- views; stale when not populated or a base table changed since the last refresh; the interval kept for AUTO
    -- REFRESH is the cluster's default, 300 seconds)
    CREATE OR REPLACE VIEW pg_catalog.svv_mv_info AS
    SELECT current_database()::character(128) AS database_name,
           n.nspname::character(128) AS schema_name,
           pg_standin.shown_role_name(c.relowner)::character(128) AS user_name,
           c.relname::character(128) AS name,
           (CASE WHEN NOT c.relispopulated OR EXISTS (
                     SELECT FROM pg_catalog.pg_rewrite w
                       JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_rewrite'::regclass AND d.objid = w.oid
                       JOIN pg_standin.table_attributes b ON b.reloid = d.refobjid
                      WHERE w.ev_class = c.oid AND d.refobjid <> c.oid
                        AND b.modified_at > coalesce(va.refreshed_at, va.created_at))
                 THEN 't' ELSE 'f' END)::character(1) AS is_stale,
           1 AS state, -- incremental, what Redshift reports for the simple queries MVs usually hold
           't'::character(1) AS autorewrite,
           (CASE WHEN coalesce(va.auto_refresh, false) THEN 't' ELSE 'f' END)::character(1) AS autorefresh,
           (CASE WHEN coalesce(va.auto_refresh, false) THEN 300 END)::integer AS autorefresh_interval,
           (CASE WHEN coalesce(va.auto_refresh, false) THEN 't' ELSE 'f' END)::character(1) AS has_default_autorefresh_interval
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_standin.view_attributes va ON va.reloid = c.oid
     WHERE c.relkind = 'm' AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'user')) OR pg_standin.acts_as(c.relowner));
    GRANT SELECT ON pg_catalog.svv_mv_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_MV_DEPENDENCY.html (user-visible: each user's own materialized
    -- views; name is the materialized view and dependent_* the materialized view it reads, as the page's example shows)
    CREATE OR REPLACE VIEW pg_catalog.svv_mv_dependency AS
    SELECT DISTINCT current_database()::character(128) AS database_name,
           mn.nspname::character(128) AS schema_name,
           m.relname::character(128) AS name,
           current_database()::character(128) AS dependent_database_name,
           un.nspname::character(128) AS dependent_schema_name,
           u.relname::character(128) AS dependent_name
      FROM pg_catalog.pg_class m
      JOIN pg_catalog.pg_namespace mn ON mn.oid = m.relnamespace
      JOIN pg_catalog.pg_rewrite w ON w.ev_class = m.oid
      JOIN pg_catalog.pg_depend d ON d.classid = 'pg_catalog.pg_rewrite'::regclass AND d.objid = w.oid
                                 AND d.refclassid = 'pg_catalog.pg_class'::regclass
      JOIN pg_catalog.pg_class u ON u.oid = d.refobjid AND u.oid <> m.oid AND u.relkind = 'm'
      JOIN pg_catalog.pg_namespace un ON un.oid = u.relnamespace
     WHERE m.relkind = 'm' AND pg_standin.is_listed_schema(mn.oid, mn.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'user')) OR pg_standin.acts_as(m.relowner));
    GRANT SELECT ON pg_catalog.svv_mv_dependency TO PUBLIC;

    -- MARK: Columns

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_PG_ATTRIBUTE_INFO.html (pg_attribute's columns with attacl last)
    CREATE OR REPLACE VIEW pg_catalog.pg_attribute_info AS
    SELECT a.attrelid, a.attname, a.atttypid, a.attlen, a.attnum, a.attcacheoff, a.atttypmod, a.attndims, a.attbyval,
           a.attalign, a.attstorage, a.attcompression, a.attnotnull, a.atthasdef, a.atthasmissing, a.attidentity,
           a.attgenerated, a.attisdropped, a.attislocal, a.attinhcount, a.attcollation, a.attstattarget, a.attoptions,
           a.attfdwoptions, a.attacl
      FROM pg_catalog.pg_attribute a;
    GRANT SELECT ON pg_catalog.pg_attribute_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_PG_TABLE_DEF.html (every table visible on the search_path,
    -- whatever the user's privileges on it, as the page describes)
    CREATE OR REPLACE VIEW pg_catalog.pg_table_def AS
    SELECT n.nspname AS schemaname,
           c.relname AS tablename,
           a.attname AS "column",
           pg_catalog.format_type(a.atttypid, a.atttypmod) AS type,
           pg_standin.encoding_label(pg_standin.encoding_of(ca.encoding, a.atttypid, a.attnum = ANY (coalesce(ta.sortkey, '{}'::smallint[])),
                                                            c.relpersistence = 't'))::character(32) AS encoding,
           pg_standin.is_distkey(ta.diststyle, ta.effective_diststyle, ta.distkey, a.attnum) AS distkey,
           pg_standin.sort_position(ta.sortkey, ta.sortkey_style, a.attnum) AS sortkey,
           a.attnotnull AS "notnull"
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      LEFT JOIN pg_standin.table_attributes ta ON ta.reloid = c.oid
      LEFT JOIN pg_standin.column_attributes ca ON ca.reloid = c.oid AND ca.attnum = a.attnum
     WHERE c.relkind IN ('r', 'p') AND pg_catalog.pg_table_is_visible(c.oid) AND pg_standin.is_listed_schema(n.oid, n.nspname);
    GRANT SELECT ON pg_catalog.pg_table_def TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_REDSHIFT_COLUMNS.html (here and in SVV_ALL_COLUMNS and
    -- SVV_COLUMNS, the columns of tables the user owns and the columns they may select; views' columns have encoding
    -- none)
    CREATE OR REPLACE VIEW pg_catalog.svv_redshift_columns AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           c.relname::varchar(128) AS table_name,
           a.attname::varchar(128) AS column_name,
           a.attnum::integer AS ordinal_position,
           pg_catalog.format_type(a.atttypid, NULL)::varchar(32) AS data_type,
           pg_standin.column_default_text(c.oid, a.attnum)::varchar(4000) AS column_default,
           (CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END)::varchar(3) AS is_nullable,
           (CASE WHEN c.relkind = 'v' THEN 'none'
                 ELSE pg_standin.encoding_label(pg_standin.encoding_of(ca.encoding, a.atttypid,
                                                                       a.attnum = ANY (coalesce(ta.sortkey, '{}'::smallint[])), c.relpersistence = 't'))
            END)::varchar(128) AS encoding,
           pg_standin.is_distkey(ta.diststyle, ta.effective_diststyle, ta.distkey, a.attnum) AS distkey,
           pg_standin.sort_position(ta.sortkey, ta.sortkey_style, a.attnum) AS sortkey,
           pg_standin.redshift_acl(a.attacl)::varchar(128) AS column_acl,
           pg_catalog.col_description(c.oid, a.attnum)::varchar(256) AS remarks
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      LEFT JOIN pg_standin.table_attributes ta ON ta.reloid = c.oid AND c.relkind <> 'v'
      LEFT JOIN pg_standin.column_attributes ca ON ca.reloid = c.oid AND ca.attnum = a.attnum
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_column(c.oid, c.relowner, c.relnamespace, a.attnum);
    GRANT SELECT ON pg_catalog.svv_redshift_columns TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ALL_COLUMNS.html
    CREATE OR REPLACE VIEW pg_catalog.svv_all_columns AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           c.relname::varchar(128) AS table_name,
           a.attname::varchar(128) AS column_name,
           a.attnum::integer AS ordinal_position,
           pg_standin.column_default_text(c.oid, a.attnum)::varchar(4000) AS column_default,
           (CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END)::varchar(3) AS is_nullable,
           pg_catalog.format_type(a.atttypid, NULL)::varchar(128) AS data_type,
           pg_standin.type_length(a.atttypid, a.atttypmod) AS character_maximum_length,
           pg_standin.type_precision(a.atttypid, a.atttypmod) AS numeric_precision,
           pg_standin.type_scale(a.atttypid, a.atttypmod) AS numeric_scale,
           pg_catalog.col_description(c.oid, a.attnum)::varchar(256) AS remarks
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_column(c.oid, c.relowner, c.relnamespace, a.attnum)
    UNION ALL
    SELECT current_database()::varchar(128), x.schemaname::varchar(128), x.tablename::varchar(128), x.columnname::varchar(128),
           x.columnnum, NULL::varchar(4000), 'YES'::varchar(3), x.external_type::varchar(128), NULL::integer, NULL::integer,
           NULL::integer, NULL::varchar(256)
      FROM pg_catalog.svv_external_columns x;
    GRANT SELECT ON pg_catalog.svv_all_columns TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_COLUMNS.html (tables, views including late-binding views,
    -- and external tables of the current database)
    CREATE OR REPLACE VIEW pg_catalog.svv_columns AS
    SELECT current_database()::text AS table_catalog,
           n.nspname::text AS table_schema,
           c.relname::text AS table_name,
           a.attname::text AS column_name,
           a.attnum::integer AS ordinal_position,
           pg_standin.column_default_text(c.oid, a.attnum) AS column_default,
           CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END::text AS is_nullable,
           pg_catalog.format_type(a.atttypid, NULL) AS data_type,
           pg_standin.type_length(a.atttypid, a.atttypmod) AS character_maximum_length,
           pg_standin.type_precision(a.atttypid, a.atttypmod) AS numeric_precision,
           pg_standin.type_precision_radix(a.atttypid) AS numeric_precision_radix,
           pg_standin.type_scale(a.atttypid, a.atttypmod) AS numeric_scale,
           pg_standin.type_datetime_precision(a.atttypid, a.atttypmod) AS datetime_precision,
           NULL::text AS interval_type,
           NULL::text AS interval_precision,
           NULL::text AS character_set_catalog,
           NULL::text AS character_set_schema,
           NULL::text AS character_set_name,
           CASE WHEN co.collname = 'case_insensitive' THEN current_database()::text END AS collation_catalog,
           CASE WHEN co.collname = 'case_insensitive' THEN 'pg_catalog'::text END AS collation_schema,
           CASE WHEN co.collname = 'case_insensitive' THEN 'case_insensitive'::text END AS collation_name,
           NULL::text AS domain_name,
           pg_catalog.col_description(c.oid, a.attnum) AS remarks
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_column(c.oid, c.relowner, c.relnamespace, a.attnum)
    UNION ALL
    SELECT x.redshift_database_name, x.schemaname, x.tablename, x.columnname, x.columnnum, NULL::text, 'YES'::text,
           x.external_type, NULL::integer, NULL::integer, NULL::integer, NULL::integer, NULL::integer, NULL::text, NULL::text,
           NULL::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text, NULL::text
      FROM pg_catalog.svv_external_columns x;
    GRANT SELECT ON pg_catalog.svv_columns TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_INTERLEAVED_COLUMNS.html (superusers only; no skew is
    -- measured, so every key column reports 1.00)
    CREATE OR REPLACE VIEW pg_catalog.svv_interleaved_columns AS
    SELECT ta.reloid::integer AS tbl, (k.attnum - 1)::integer AS col, 1.00::numeric(19,2) AS interleaved_skew,
           NULL::timestamp AS last_reindex
      FROM pg_standin.table_attributes ta
      JOIN pg_catalog.pg_class c ON c.oid = ta.reloid
     CROSS JOIN LATERAL unnest(ta.sortkey) AS k(attnum)
     WHERE ta.sortkey_style = 'INTERLEAVED' AND (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser'));
    GRANT SELECT ON pg_catalog.svv_interleaved_columns TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/PG_GET_LATE_BINDING_VIEW_COLS.html (call it with a column
    -- definition list: cols(view_schema name, view_name name, col_name name, col_type varchar, col_num int))
    CREATE OR REPLACE FUNCTION pg_catalog.pg_get_late_binding_view_cols() RETURNS SETOF record
        LANGUAGE sql STABLE
        AS $f$
            SELECT n.nspname, c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod)::varchar, a.attnum::integer
              FROM pg_standin.late_binding_views() AS v(reloid)
              JOIN pg_catalog.pg_class c ON c.oid = v.reloid
              JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
              JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
             WHERE pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace)
             ORDER BY n.nspname, c.relname, a.attnum
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/PG_GET_COLS.html (a table's or view's columns; call it with
    -- cols(view_schema name, view_name name, col_name name, col_type varchar, col_num int))
    CREATE OR REPLACE FUNCTION pg_catalog.pg_get_cols(relation_name text) RETURNS SETOF record
        LANGUAGE sql STABLE
        AS $f$
            SELECT n.nspname, c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod)::varchar, a.attnum::integer
              FROM pg_catalog.pg_class c
              JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
              JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
             WHERE c.oid = relation_name::regclass
             ORDER BY a.attnum
        $f$;

    -- MARK: Functions

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_REDSHIFT_FUNCTIONS.html (user schemas; a procedure's
    -- result_type lists its OUT and INOUT types)
    CREATE OR REPLACE VIEW pg_catalog.svv_redshift_functions AS
    SELECT current_database()::varchar(128) AS database_name,
           n.nspname::varchar(128) AS schema_name,
           p.proname::varchar(128) AS function_name,
           (CASE p.prokind WHEN 'p' THEN 'STORED PROCEDURE' WHEN 'a' THEN 'AGGREGATE FUNCTION' ELSE 'REGULAR FUNCTION' END)::varchar(128) AS function_type,
           (SELECT string_agg(pg_catalog.format_type(t.type_id, NULL), ', ' ORDER BY t.position)
              FROM unnest(coalesce(p.proallargtypes, p.proargtypes::oid[])) WITH ORDINALITY AS t(type_id, position)
             WHERE coalesce(p.proargmodes[t.position], 'i') IN ('i', 'b', 'v'))::varchar(512) AS argument_type,
           (CASE WHEN p.prokind = 'p'
                 THEN (SELECT string_agg(pg_catalog.format_type(t.type_id, NULL), ', ' ORDER BY t.position)
                         FROM unnest(p.proallargtypes) WITH ORDINALITY AS t(type_id, position)
                        WHERE p.proargmodes[t.position] IN ('o', 'b'))
                 ELSE pg_catalog.format_type(p.prorettype, NULL) END)::varchar(128) AS result_type
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND pg_standin.can_see_routine(p.oid, p.proowner, p.pronamespace);
    GRANT SELECT ON pg_catalog.svv_redshift_functions TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_PG_PROC_INFO.html (PG_PROC with its oid called prooid;
    -- PostgreSQL 17's pg_proc already has prokind, proargmodes and proallargtypes, and proargnames names every argument).
    -- Its proargtypes and pronargs hold a stored procedure's IN and INOUT arguments only, in their order, as
    -- PostgreSQL 8.1's pg_proc has them ("This includes only input arguments (including INOUT arguments), and thus
    -- represents the call signature of the function", https://www.postgresql.org/docs/8.1/catalog-pg-proc.html), while
    -- proallargtypes, proargmodes and proargnames keep every argument, as the AWS page says. The AWS page doesn't say
    -- what proargtypes holds for a procedure, so that's inferred: for the account round.
    CREATE OR REPLACE VIEW pg_catalog.pg_proc_info AS
    SELECT p.oid AS prooid, p.proname, p.pronamespace, p.proowner, p.prolang, p.procost, p.prorows, p.provariadic,
           p.prosupport, p.prokind, p.prosecdef, p.proleakproof, p.proisstrict, p.proretset, p.provolatile, p.proparallel,
           p.pronargs, p.pronargdefaults, p.prorettype, p.proargtypes, p.proallargtypes, p.proargmodes, p.proargnames,
           p.proargdefaults, p.protrftypes, p.prosrc, p.probin, p.prosqlbody, p.proconfig, p.proacl
      FROM pg_catalog.pg_proc p;
    GRANT SELECT ON pg_catalog.pg_proc_info TO PUBLIC;

    -- MARK: Datashares

    -- CURRENT_NAMESPACE (https://docs.aws.amazon.com/redshift/latest/dg/r_CURRENT_NAMESPACE.html), which the front
    -- writes for the bare word: the session's pg_standin.namespace setting, which the front sets for the cluster or
    -- workgroup a session signed in to; else the cluster setting namespace_id; else a GUID made from the server's
    -- system identifier, the same in every database. Always a lower-case GUID.
    CREATE OR REPLACE FUNCTION pg_standin.current_namespace() RETURNS character varying
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT lower(coalesce(nullif(current_setting('pg_standin.namespace', true), ''),
                                  nullif(pg_standin.cluster_setting('namespace_id'), ''),
                                  (SELECT substr(h, 1, 8) || '-' || substr(h, 9, 4) || '-' || substr(h, 13, 4) || '-'
                                          || substr(h, 17, 4) || '-' || substr(h, 21, 12)
                                     FROM (SELECT md5('namespace ' || c.system_identifier::text) AS h
                                             FROM pg_catalog.pg_control_system() AS c) AS x)))::character varying
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATASHARES.html (the shares this database produces: seen by
    -- superusers, their owners and users granted ALTER or USAGE on them, kept as scoped privileges with scope
    -- DATASHARE and the share's name; the account is the cluster setting account_id, the namespace CURRENT_NAMESPACE's.
    -- The cluster and the workgroup share the database, so each namespace's own shares are OUTBOUND to it, and those
    -- another namespace granted it are INBOUND, seen by superusers, without owner, source database or creation date, as
    -- the page's example shows them; consumer_database is the database CREATE DATABASE … FROM DATASHARE made, while it
    -- lasts)
    CREATE OR REPLACE VIEW pg_catalog.svv_datashares AS
    SELECT s.share_name::varchar(128) AS share_name,
           s.share_id AS share_id,
           pg_standin.shown_role_id(s.share_owner)::integer AS share_owner,
           current_database()::varchar(128) AS source_database,
           NULL::varchar(128) AS consumer_database,
           'OUTBOUND'::varchar(8) AS share_type,
           s.created_at AS createdate,
           s.publicly_accessible AS is_publicaccessible,
           NULL::varchar(256) AS share_acl, -- not kept
           pg_standin.cluster_setting('account_id')::varchar(16) AS producer_account,
           pg_standin.current_namespace()::varchar(64) AS producer_namespace,
           s.managed_by::varchar(64) AS managed_by
      FROM pg_standin.datashares s
     WHERE ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.acts_as(s.share_owner)
        OR EXISTS (SELECT FROM pg_standin.scoped_privileges p
                    WHERE upper(p.scope) = 'DATASHARE' AND p.schema_name = s.share_name AND upper(p.privilege) IN ('ALTER', 'USAGE')
                      AND pg_standin.holds_identity(p.grantee)))
       AND coalesce(s.producer_namespace, pg_standin.current_namespace()) = pg_standin.current_namespace()
    UNION ALL
    SELECT s.share_name::varchar(128), NULL::integer, NULL::integer, NULL::varchar(128),
           (SELECT d.datname FROM pg_catalog.pg_database d WHERE d.datname = c.consumer_database)::varchar(128),
           'INBOUND'::varchar(8), NULL::timestamp, false, NULL::varchar(256),
           pg_standin.cluster_setting('account_id')::varchar(16), s.producer_namespace::varchar(64), s.managed_by::varchar(64)
      FROM pg_standin.datashares s
      JOIN pg_standin.datashare_consumers c ON c.share_name = s.share_name
     WHERE c.consumer_namespace = pg_standin.current_namespace() AND s.producer_namespace <> c.consumer_namespace
       AND (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser'));
    GRANT SELECT ON pg_catalog.svv_datashares TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATASHARE_OBJECTS.html (a table added to a share shows as
    -- what it is: table, view, late binding view or materialized view; include_new only on an outbound share's schemas;
    -- an inbound share's objects are its producer's)
    CREATE OR REPLACE VIEW pg_catalog.svv_datashare_objects AS
    SELECT s.share_type,
           o.share_name::varchar(128) AS share_name,
           (CASE WHEN lower(o.object_type) = 'table'
                 THEN coalesce((SELECT CASE c.relkind WHEN 'm' THEN 'materialized view'
                                                      WHEN 'v' THEN CASE WHEN coalesce(va.late_binding, false)
                                                                         THEN 'late binding view' ELSE 'view' END
                                                      ELSE 'table' END
                                  FROM pg_catalog.pg_class c
                                  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                                  LEFT JOIN pg_standin.view_attributes va ON va.reloid = c.oid
                                 -- By name, not to_regclass, which refuses a user without USAGE on the schema.
                                 WHERE n.nspname = (pg_catalog.parse_ident(o.object_name, false))[1]
                                   AND c.relname = (pg_catalog.parse_ident(o.object_name, false))[2]), 'table')
                 WHEN lower(o.object_type) = 'procedure' THEN 'stored procedure'
                 ELSE lower(o.object_type) END)::varchar(64) AS object_type,
           o.object_name::varchar(512) AS object_name,
           s.producer_account,
           s.producer_namespace,
           CASE WHEN lower(o.object_type) = 'schema' AND s.share_type = 'OUTBOUND' THEN coalesce(o.include_new, false) END AS include_new
      FROM pg_standin.datashare_objects o
      JOIN pg_catalog.svv_datashares s ON s.share_name = o.share_name;
    GRANT SELECT ON pg_catalog.svv_datashare_objects TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATASHARE_CONSUMERS.html
    CREATE OR REPLACE VIEW pg_catalog.svv_datashare_consumers AS
    SELECT c.share_name::varchar(128) AS share_name,
           c.consumer_account::varchar(16) AS consumer_account,
           c.consumer_namespace::varchar(64) AS consumer_namespace,
           c.granted_at AS share_date
      FROM pg_standin.datashare_consumers c
      JOIN pg_catalog.svv_datashares s ON s.share_name = c.share_name AND s.share_type = 'OUTBOUND';
    GRANT SELECT ON pg_catalog.svv_datashare_consumers TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATASHARE_PRIVILEGES.html (scoped privileges with scope
    -- DATASHARE and the share's name)
    CREATE OR REPLACE VIEW pg_catalog.svv_datashare_privileges AS
    SELECT p.schema_name AS datashare_name,
           upper(p.privilege) AS privilege_type,
           p.grantee::integer AS identity_id,
           pg_standin.shown_role_name(p.grantee) AS identity_name,
           pg_standin.identity_type(p.grantee) AS identity_type,
           p.admin_option AND pg_standin.identity_type(p.grantee) = 'user' AS admin_option
      FROM pg_standin.scoped_privileges p
     WHERE upper(p.scope) = 'DATASHARE'
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee));
    GRANT SELECT ON pg_catalog.svv_datashare_privileges TO PUBLIC;

    -- MARK: Users, groups and roles

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_USER_INFO.html (a regular user sees their own row; the
    -- time of a user's last DDL isn't kept)
    CREATE OR REPLACE VIEW pg_catalog.svv_user_info AS
    SELECT r.rolname::text AS user_name,
           r.oid::integer AS user_id,
           r.rolcreatedb AS createdb,
           r.rolsuper AS superuser,
           r.rolname = 'rdsdb' AS catalog_update,
           CASE WHEN r.rolconnlimit < 0 THEN 'UNLIMITED' ELSE r.rolconnlimit::text END AS connection_limit,
           upper(coalesce(pg_standin.role_setting(r.oid, 'syslog_access'), 'restricted')) AS syslog_access,
           NULL::timestamp AS last_ddl_timestamp,
           coalesce(pg_standin.role_setting(r.oid, 'session_timeout')::integer, 0) AS session_timeout,
           pg_standin.role_setting(r.oid, 'external_id') AS external_user_id
      FROM pg_catalog.pg_roles r
     WHERE (pg_standin.principal_kind(r.oid) = 'user' OR r.rolname = 'rdsdb') AND NOT pg_standin.is_hidden_role(r.rolname::text)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'user')) OR r.rolname = current_user);
    GRANT SELECT ON pg_catalog.svv_user_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/pg_user_info.html (superusers only; valuntil is a timestamp with
    -- time zone, as PostgreSQL 17 has no abstime)
    CREATE OR REPLACE VIEW pg_catalog.pg_user_info AS
    SELECT r.rolname AS usename,
           r.oid::integer AS usesysid,
           r.rolcreatedb AS usecreatedb,
           r.rolsuper AS usesuper,
           r.rolname = 'rdsdb' AS usecatupd,
           '********'::text AS passwd,
           r.rolvaliduntil AS valuntil,
           nullif(ARRAY(SELECT x FROM unnest(r.rolconfig) AS x WHERE NOT starts_with(x, 'pg_standin.')), '{}'::text[]) AS useconfig,
           CASE WHEN r.rolconnlimit < 0 THEN 'UNLIMITED' ELSE r.rolconnlimit::text END AS useconnlimit
      FROM pg_catalog.pg_roles r
     WHERE (pg_standin.principal_kind(r.oid) = 'user' OR r.rolname = 'rdsdb') AND NOT pg_standin.is_hidden_role(r.rolname::text)
       AND (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser'));
    GRANT SELECT ON pg_catalog.pg_user_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_USER_INFO.html (superusers only)
    CREATE OR REPLACE VIEW pg_catalog.svl_user_info AS
    SELECT u.user_name AS usename, u.user_id AS usesysid, u.createdb AS usecreatedb, u.superuser AS usesuper,
           u.catalog_update AS usecatupd, u.connection_limit AS useconnlimit, u.syslog_access AS syslogaccess,
           u.last_ddl_timestamp AS last_ddl_ts, u.session_timeout AS sessiontimeout, u.external_user_id AS external_id
      FROM pg_catalog.svv_user_info u
     WHERE (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser'));
    GRANT SELECT ON pg_catalog.svl_user_info TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ROLES.html (a role's owner is its owner setting, else rdsdb)
    CREATE OR REPLACE VIEW pg_catalog.svv_roles AS
    SELECT r.oid::integer AS role_id,
           r.rolname::text AS role_name,
           coalesce(pg_standin.role_setting(r.oid, 'owner'), 'rdsdb') AS role_owner,
           pg_standin.role_setting(r.oid, 'external_id') AS external_id
      FROM pg_catalog.pg_roles r
     WHERE pg_standin.principal_kind(r.oid) = 'role' AND r.rolname <> 'rdsdb' AND NOT pg_standin.is_hidden_role(r.rolname::text);
    GRANT SELECT ON pg_catalog.svv_roles TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_USER_GRANTS.html (others see the roles granted to them, and
    -- who holds the roles they own)
    CREATE OR REPLACE VIEW pg_catalog.svv_user_grants AS
    SELECT u.oid::integer AS user_id,
           u.rolname::text AS user_name,
           r.oid::integer AS role_id,
           r.rolname::text AS role_name,
           bool_or(m.admin_option) AS admin_option
      FROM pg_catalog.pg_auth_members m
      JOIN pg_catalog.pg_roles u ON u.oid = m.member
      JOIN pg_catalog.pg_roles r ON r.oid = m.roleid
     WHERE pg_standin.principal_kind(r.oid) = 'role' AND pg_standin.principal_kind(u.oid) = 'user'
       AND NOT pg_standin.is_hidden_role(u.rolname::text) AND NOT pg_standin.is_hidden_role(r.rolname::text)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR u.rolname = current_user
            OR coalesce(pg_standin.role_setting(r.oid, 'owner') = current_user::text, false))
     GROUP BY u.oid, u.rolname, r.oid, r.rolname;
    GRANT SELECT ON pg_catalog.svv_user_grants TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ROLE_GRANTS.html (others see the roles they hold or own)
    CREATE OR REPLACE VIEW pg_catalog.svv_role_grants AS
    SELECT mr.oid::integer AS role_id,
           mr.rolname::text AS role_name,
           gr.oid::integer AS granted_role_id,
           gr.rolname::text AS granted_role_name
      FROM pg_catalog.pg_auth_members m
      JOIN pg_catalog.pg_roles mr ON mr.oid = m.member
      JOIN pg_catalog.pg_roles gr ON gr.oid = m.roleid
     WHERE pg_standin.principal_kind(mr.oid) = 'role' AND pg_standin.principal_kind(gr.oid) = 'role'
       AND NOT pg_standin.is_hidden_role(mr.rolname::text) AND NOT pg_standin.is_hidden_role(gr.rolname::text)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(mr.oid))
     GROUP BY mr.oid, mr.rolname, gr.oid, gr.rolname;
    GRANT SELECT ON pg_catalog.svv_role_grants TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_SYSTEM_PRIVILEGES.html (the roles' system_privileges
    -- settings; others see themselves and the roles they hold or own)
    CREATE OR REPLACE VIEW pg_catalog.svv_system_privileges AS
    SELECT btrim(p.privilege) AS system_privilege,
           r.oid::integer AS identity_id,
           r.rolname::text AS identity_name,
           pg_standin.identity_type(r.oid) AS identity_type
      FROM pg_catalog.pg_roles r
     CROSS JOIN LATERAL unnest(string_to_array(pg_standin.role_setting(r.oid, 'system_privileges'), ',')) AS p(privilege)
     WHERE NOT pg_standin.is_hidden_role(r.rolname::text) AND btrim(p.privilege) <> ''
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(r.oid));
    GRANT SELECT ON pg_catalog.svv_system_privileges TO PUBLIC;

    -- https://www.postgresql.org/docs/17/view-pg-group.html, limited to Redshift's groups
    -- (https://docs.aws.amazon.com/redshift/latest/dg/c_join_PG.html lists pg_group).
    CREATE OR REPLACE VIEW pg_catalog.pg_group AS
    SELECT r.rolname AS groname,
           r.oid AS grosysid,
           ARRAY(SELECT m.member FROM pg_catalog.pg_auth_members m WHERE m.roleid = r.oid ORDER BY m.member) AS grolist
      FROM pg_catalog.pg_roles r
     WHERE pg_standin.principal_kind(r.oid) = 'group';
    GRANT SELECT ON pg_catalog.pg_group TO PUBLIC;

    -- https://www.postgresql.org/docs/17/view-pg-user.html, limited to Redshift's users and rdsdb
    -- (https://docs.aws.amazon.com/redshift/latest/dg/c_join_PG.html lists pg_user), with Redshift's usecatupd
    -- (https://docs.aws.amazon.com/redshift/latest/dg/pg_user_info.html) after PostgreSQL's columns. rdsdb's password
    -- never expires; the stand-in's own settings aren't shown in useconfig.
    CREATE OR REPLACE VIEW pg_catalog.pg_user AS
    SELECT r.rolname AS usename,
           r.oid AS usesysid,
           r.rolcreatedb AS usecreatedb,
           r.rolsuper AS usesuper,
           r.rolreplication AS userepl,
           r.rolbypassrls AS usebypassrls,
           '********'::text AS passwd,
           CASE WHEN r.rolname = 'rdsdb' THEN 'infinity'::timestamptz ELSE r.rolvaliduntil END AS valuntil,
           nullif(ARRAY(SELECT x FROM unnest(r.rolconfig) AS x WHERE NOT starts_with(x, 'pg_standin.')), '{}'::text[]) AS useconfig,
           r.rolname = 'rdsdb' AS usecatupd
      FROM pg_catalog.pg_roles r
     WHERE (pg_standin.principal_kind(r.oid) = 'user' OR r.rolname = 'rdsdb') AND NOT pg_standin.is_hidden_role(r.rolname::text);
    GRANT SELECT ON pg_catalog.pg_user TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_IDENTITY_PROVIDERS.html (superusers only; the cluster's
    -- identity_providers registry, a JSON array of {name, type, namespace, params, enabled})
    CREATE OR REPLACE VIEW pg_catalog.svv_identity_providers AS
    SELECT p.position::integer AS uid,
           p.item ->> 'name' AS name,
           p.item ->> 'type' AS type,
           p.item ->> 'instanceid' AS instanceid,
           p.item ->> 'namespace' AS namespc,
           p.item ->> 'params' AS params,
           coalesce((p.item ->> 'enabled')::boolean, true) AS enabled
      FROM (SELECT pg_standin.json_array_or_empty(pg_standin.cluster_setting('identity_providers')::jsonb) AS registry) AS s
     CROSS JOIN LATERAL jsonb_array_elements(s.registry) WITH ORDINALITY AS p(item, position)
     WHERE (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser'));
    GRANT SELECT ON pg_catalog.svv_identity_providers TO PUBLIC;

    -- MARK: Privileges

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATABASE_PRIVILEGES.html (every database's own grants, then
    -- this database's scoped grants: scoped privileges with scope DATABASE, their object type the privilege_scope)
    CREATE OR REPLACE VIEW pg_catalog.svv_database_privileges AS
    SELECT d.datname::text AS database_name, p.privilege_type, p.identity_id, p.identity_name, p.identity_type, p.admin_option,
           'DATABASE'::text AS privilege_scope
      FROM pg_catalog.pg_database d
     CROSS JOIN LATERAL pg_standin.acl_privileges(coalesce(d.datacl, pg_catalog.acldefault('d', d.datdba)), d.datdba, false) AS p
     WHERE pg_standin.is_listed_database(d.datname, d.datistemplate, d.datallowconn)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee))
    UNION ALL
    SELECT current_database()::text, upper(s.privilege), s.grantee::integer, pg_standin.shown_role_name(s.grantee),
           pg_standin.identity_type(s.grantee), s.admin_option AND pg_standin.identity_type(s.grantee) = 'user', upper(s.object_type)
      FROM pg_standin.scoped_privileges s
     WHERE upper(s.scope) = 'DATABASE'
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(s.grantee));
    GRANT SELECT ON pg_catalog.svv_database_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_SCHEMA_PRIVILEGES.html (schemas' own grants, then scoped
    -- privileges with scope SCHEMA, their object type the privilege_scope)
    CREATE OR REPLACE VIEW pg_catalog.svv_schema_privileges AS
    SELECT n.nspname::text AS namespace_name, p.privilege_type, p.identity_id, p.identity_name, p.identity_type, p.admin_option,
           'SCHEMA'::text AS privilege_scope
      FROM pg_catalog.pg_namespace n
     CROSS JOIN LATERAL pg_standin.acl_privileges(n.nspacl, n.nspowner, false) AS p
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee))
    UNION ALL
    SELECT s.schema_name, upper(s.privilege), s.grantee::integer, pg_standin.shown_role_name(s.grantee),
           pg_standin.identity_type(s.grantee), s.admin_option AND pg_standin.identity_type(s.grantee) = 'user', upper(s.object_type)
      FROM pg_standin.scoped_privileges s
     WHERE upper(s.scope) = 'SCHEMA'
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(s.grantee));
    GRANT SELECT ON pg_catalog.svv_schema_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_RELATION_PRIVILEGES.html (superusers and SYSLOG ACCESS
    -- UNRESTRICTED see every grant; others the grants they hold)
    CREATE OR REPLACE VIEW pg_catalog.svv_relation_privileges AS
    SELECT n.nspname::text AS namespace_name, c.relname::text AS relation_name, p.privilege_type, p.identity_id,
           p.identity_name, p.identity_type, p.admin_option
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     CROSS JOIN LATERAL pg_standin.acl_privileges(c.relacl, c.relowner, true) AS p
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
       AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'user')) OR pg_standin.sees_identity(p.grantee));
    GRANT SELECT ON pg_catalog.svv_relation_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_COLUMN_PRIVILEGES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_column_privileges AS
    SELECT n.nspname::text AS namespace_name, c.relname::text AS relation_name, a.attname::text AS column_name,
           p.privilege_type, p.identity_id, p.identity_name, p.identity_type
      FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attacl IS NOT NULL
     CROSS JOIN LATERAL pg_standin.acl_privileges(a.attacl, c.relowner, false) AS p
     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
       AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee));
    GRANT SELECT ON pg_catalog.svv_column_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_FUNCTION_PRIVILEGES.html (functions and procedures in user schemas)
    CREATE OR REPLACE VIEW pg_catalog.svv_function_privileges AS
    SELECT n.nspname::text AS namespace_name,
           f.proname::text AS function_name,
           (SELECT string_agg(pg_catalog.format_type(t.type_id, NULL), ', ' ORDER BY t.position)
              FROM unnest(coalesce(f.proallargtypes, f.proargtypes::oid[])) WITH ORDINALITY AS t(type_id, position)
             WHERE coalesce(f.proargmodes[t.position], 'i') IN ('i', 'b', 'v')) AS argument_types,
           p.privilege_type, p.identity_id, p.identity_name, p.identity_type, p.admin_option
      FROM pg_catalog.pg_proc f
      JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
     CROSS JOIN LATERAL pg_standin.acl_privileges(f.proacl, f.proowner, false) AS p
     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_standin.is_listed_schema(n.oid, n.nspname)
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee));
    GRANT SELECT ON pg_catalog.svv_function_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_LANUGAGE_PRIVILEGES.html
    CREATE OR REPLACE VIEW pg_catalog.svv_language_privileges AS
    SELECT l.lanname::text AS language_name, p.privilege_type, p.identity_id, p.identity_name, p.identity_type, p.admin_option
      FROM pg_catalog.pg_language l
     CROSS JOIN LATERAL pg_standin.acl_privileges(l.lanacl, l.lanowner, false) AS p
     WHERE (SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.sees_identity(p.grantee);
    GRANT SELECT ON pg_catalog.svv_language_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ML_MODEL_PRIVILEGES.html (empty: the stand-in has no models)
    CREATE OR REPLACE VIEW pg_catalog.svv_ml_model_privileges AS
    SELECT NULL::text AS namespace_name, NULL::text AS model_name, NULL::integer AS model_version, NULL::text AS privilege_type,
           NULL::integer AS identity_id, NULL::text AS identity_name, NULL::text AS identity_type, NULL::boolean AS admin_option
     WHERE false;
    GRANT SELECT ON pg_catalog.svv_ml_model_privileges TO PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DEFAULT_PRIVILEGES.html (ALTER DEFAULT PRIVILEGES for
    -- tables and for functions and procedures, without PUBLIC's EXECUTE, which every new function gets anyway; others
    -- see the defaults granted to them)
    CREATE OR REPLACE VIEW pg_catalog.svv_default_privileges AS
    SELECT n.nspname::text AS schema_name,
           CASE d.defaclobjtype WHEN 'r' THEN 'RELATION' ELSE 'FUNCTION' END::text AS object_type,
           pg_standin.shown_role_id(d.defaclrole)::integer AS owner_id,
           pg_standin.shown_role_name(d.defaclrole) AS owner_name,
           pg_standin.identity_type(d.defaclrole) AS owner_type,
           p.privilege_type,
           p.identity_id AS grantee_id,
           p.identity_name AS grantee_name,
           p.identity_type AS grantee_type,
           p.admin_option
      FROM pg_catalog.pg_default_acl d
      LEFT JOIN pg_catalog.pg_namespace n ON n.oid = d.defaclnamespace
     CROSS JOIN LATERAL pg_standin.acl_privileges(d.defaclacl, d.defaclrole, d.defaclobjtype = 'r') AS p
     WHERE d.defaclobjtype IN ('r', 'f') AND NOT (d.defaclobjtype = 'f' AND p.grantee = 0 AND p.privilege_type = 'EXECUTE')
       AND ((SELECT pg_standin.sees_all_rows(current_user::text, 'superuser')) OR pg_standin.holds_identity(p.grantee));
    GRANT SELECT ON pg_catalog.svv_default_privileges TO PUBLIC;
    """#)
}
