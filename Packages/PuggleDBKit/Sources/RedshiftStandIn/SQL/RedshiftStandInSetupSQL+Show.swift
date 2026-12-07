extension RedshiftStandInSetupSQL {
    /// The functions behind Redshift's SHOW commands, in `pg_standin`, which the rewriter calls in their place: SHOW
    /// DATABASES, SCHEMAS, TABLES, COLUMNS, CONSTRAINTS, FUNCTIONS, PROCEDURES, PARAMETERS, DATASHARES, TABLE, VIEW,
    /// PROCEDURE, EXTERNAL TABLE, GRANTS and COLUMN GRANTS (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html
    /// and its sibling r_SHOW_* pages), and DESC DATASHARE, each returning the columns its page shows.
    ///
    /// They run as their caller and show what Redshift lets them see: a superuser everything, others what they own or
    /// hold privileges on. A NULL database is the current one, and a named database must be it (the front runs SHOW …
    /// FROM DATABASE other on a connection to that database); a NULL pattern doesn't filter, and LIKE is case-sensitive;
    /// a LIMIT runs from 0 to 10,000, and without one a result of more than 10,000 rows is refused, as Redshift does.
    /// Listing commands return no rows for a schema or table that isn't there; SHOW TABLE, VIEW, PROCEDURE and
    /// EXTERNAL TABLE, and SHOW GRANTS ON an object, report it.
    ///
    /// The listing functions return a row type of their own (`pg_standin.show_*_row`), as their arguments and columns
    /// share names; the DDL functions return one column named as Redshift names it.
    static let showFunctions = Part(name: "showFunctions", sql: #"""
    -- MARK: Row types

    DROP TYPE IF EXISTS pg_standin.show_databases_row CASCADE;
    CREATE TYPE pg_standin.show_databases_row AS (
        database_name varchar, database_owner integer, database_type varchar, database_acl varchar, parameters varchar,
        database_isolation_level varchar);
    DROP TYPE IF EXISTS pg_standin.show_schemas_row CASCADE;
    CREATE TYPE pg_standin.show_schemas_row AS (
        database_name varchar, schema_name varchar, schema_owner integer, schema_type varchar, schema_acl varchar,
        source_database varchar, schema_option varchar);
    DROP TYPE IF EXISTS pg_standin.show_tables_row CASCADE;
    CREATE TYPE pg_standin.show_tables_row AS (
        database_name varchar, schema_name varchar, table_name varchar, table_type varchar, table_acl varchar, remarks varchar,
        owner varchar, last_altered_time timestamp, last_modified_time timestamp, dist_style varchar, table_subtype varchar);
    DROP TYPE IF EXISTS pg_standin.show_columns_row CASCADE;
    CREATE TYPE pg_standin.show_columns_row AS (
        database_name varchar, schema_name varchar, table_name varchar, column_name varchar, ordinal_position integer,
        column_default varchar, is_nullable varchar, data_type varchar, character_maximum_length integer,
        numeric_precision integer, numeric_scale integer, remarks varchar, sort_key_type varchar, sort_key integer,
        dist_key integer, encoding varchar, "collation" varchar);
    DROP TYPE IF EXISTS pg_standin.show_primary_keys_row CASCADE;
    CREATE TYPE pg_standin.show_primary_keys_row AS (
        database_name varchar, schema_name varchar, table_name varchar, pk_name varchar, column_name varchar, key_seq integer);
    DROP TYPE IF EXISTS pg_standin.show_foreign_keys_row CASCADE;
    CREATE TYPE pg_standin.show_foreign_keys_row AS (
        pk_database_name varchar, pk_schema_name varchar, pk_table_name varchar, pk_column_name varchar,
        fk_database_name varchar, fk_schema_name varchar, fk_table_name varchar, fk_column_name varchar, key_seq integer,
        fk_name varchar, pk_name varchar, update_rule integer, delete_rule integer, deferrability integer);
    DROP TYPE IF EXISTS pg_standin.show_functions_row CASCADE;
    CREATE TYPE pg_standin.show_functions_row AS (
        database_name varchar, schema_name varchar, function_name varchar, number_of_arguments integer, argument_list varchar,
        return_type varchar, remarks varchar);
    DROP TYPE IF EXISTS pg_standin.show_procedures_row CASCADE;
    CREATE TYPE pg_standin.show_procedures_row AS (
        database_name varchar, schema_name varchar, procedure_name varchar, number_of_arguments integer, argument_list varchar,
        return_type varchar, remarks varchar);
    DROP TYPE IF EXISTS pg_standin.show_parameters_row CASCADE;
    CREATE TYPE pg_standin.show_parameters_row AS (
        database_name varchar, schema_name varchar, routine_name varchar, parameter_name varchar, ordinal_position integer,
        parameter_type varchar, data_type varchar, character_maximum_length integer, numeric_precision integer,
        numeric_scale integer);
    DROP TYPE IF EXISTS pg_standin.show_datashares_row CASCADE;
    CREATE TYPE pg_standin.show_datashares_row AS (
        share_name varchar, share_owner integer, source_database varchar, consumer_database varchar, share_type varchar,
        createdate timestamp, is_publicaccessible boolean, share_acl varchar, producer_account varchar,
        producer_namespace varchar);
    DROP TYPE IF EXISTS pg_standin.desc_datashare_row CASCADE;
    CREATE TYPE pg_standin.desc_datashare_row AS (
        producer_account varchar, producer_namespace varchar, share_type varchar, share_name varchar, object_type varchar,
        object_name varchar, include_new boolean);
    DROP TYPE IF EXISTS pg_standin.show_grants_on_database_row CASCADE;
    CREATE TYPE pg_standin.show_grants_on_database_row AS (
        database_name varchar, privilege_type varchar, identity_id integer, identity_name varchar, identity_type varchar,
        admin_option boolean, privilege_scope varchar, grantor_name varchar);
    DROP TYPE IF EXISTS pg_standin.show_grants_on_object_row CASCADE;
    CREATE TYPE pg_standin.show_grants_on_object_row AS (
        schema_name varchar, object_name varchar, object_type varchar, privilege_type varchar, identity_id integer,
        identity_name varchar, identity_type varchar, admin_option boolean, privilege_scope varchar, database_name varchar,
        grantor_name varchar);
    DROP TYPE IF EXISTS pg_standin.show_grants_for_row CASCADE;
    CREATE TYPE pg_standin.show_grants_for_row AS (
        database_name varchar, schema_name varchar, object_name varchar, object_type varchar, privilege_type varchar,
        identity_id integer, identity_name varchar, identity_type varchar, privilege_scope varchar, grantor_name varchar);
    DROP TYPE IF EXISTS pg_standin.show_column_grants_row CASCADE;
    CREATE TYPE pg_standin.show_column_grants_row AS (
        database_name varchar, schema_name varchar, table_name varchar, column_name varchar, object_type varchar,
        privilege_type varchar, identity_id integer, identity_name varchar, identity_type varchar, admin_option boolean,
        privilege_scope varchar, grantor_name varchar);

    -- MARK: Shared checks

    -- Checks a SHOW command's LIMIT (0 to 10,000) and returns how many rows to read: one past 10,000 without a LIMIT,
    -- so a longer result can be refused (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html).
    CREATE OR REPLACE FUNCTION pg_standin.show_limit(row_limit integer) RETURNS integer
        LANGUAGE plpgsql IMMUTABLE
        AS $f$
        BEGIN
            IF row_limit IS NULL THEN
                RETURN 10001;
            END IF;
            IF row_limit < 0 OR row_limit > 10000 THEN
                RAISE EXCEPTION 'LIMIT must be between 0 and 10000' USING ERRCODE = '22023';
            END IF;
            RETURN row_limit;
        END
        $f$;

    -- Refuses a SHOW command's result of more than 10,000 rows when it has no LIMIT.
    CREATE OR REPLACE FUNCTION pg_standin.show_rows_check(command text, row_count bigint, row_limit integer) RETURNS void
        LANGUAGE plpgsql IMMUTABLE
        AS $f$
        BEGIN
            IF row_limit IS NULL AND row_count > 10000 THEN
                RAISE EXCEPTION '% returns more than 10000 rows', command
                    USING ERRCODE = '54000', HINT = 'Use LIKE or LIMIT to return fewer rows.';
            END IF;
        END
        $f$;

    -- Checks that a SHOW command names the database it runs in (NULL is the current one) and returns its name.
    CREATE OR REPLACE FUNCTION pg_standin.show_database(database_name text) RETURNS text
        LANGUAGE plpgsql STABLE
        AS $f$
        BEGIN
            IF database_name IS NULL OR database_name = current_database() THEN
                RETURN current_database();
            END IF;
            IF NOT EXISTS (SELECT FROM pg_catalog.pg_database d
                            WHERE d.datname = database_name AND pg_standin.is_listed_database(d.datname, d.datistemplate, d.datallowconn)) THEN
                RAISE EXCEPTION 'database "%" does not exist', database_name USING ERRCODE = '3D000';
            END IF;
            RAISE EXCEPTION 'The local Redshift stand-in doesn''t support reading database "%" from a connection to database "%".',
                database_name, current_database() USING ERRCODE = '0A000';
        END
        $f$;

    -- The table or view a SHOW command names, or NULL: in the schema given, else the first on the search path.
    CREATE OR REPLACE FUNCTION pg_standin.show_relation_id(schema_name text, relation_name text) RETURNS oid
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN schema_name IS NULL THEN pg_catalog.to_regclass(pg_catalog.quote_ident(relation_name))::oid
                        ELSE (SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                               WHERE n.nspname = schema_name AND c.relname = relation_name) END
        $f$;

    -- A type as SHOW compares argument lists: TEXT is VARCHAR.
    CREATE OR REPLACE FUNCTION pg_standin.show_type_family(type_id oid) RETURNS oid
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE WHEN type_id = 'pg_catalog.text'::regtype::oid THEN 'pg_catalog.varchar'::regtype::oid ELSE type_id END
        $f$;

    -- The types of an argument list as a SHOW command gives it ("int, varchar(10)", or with names and modes: "f1 int,
    -- INOUT f2 varchar"); NULL when one of them isn't a type.
    CREATE OR REPLACE FUNCTION pg_standin.show_type_list(type_list text) RETURNS oid[]
        LANGUAGE plpgsql STABLE
        AS $f$
        DECLARE
            item text;
            found oid;
            types oid[] := ARRAY[]::oid[];
        BEGIN
            IF type_list IS NULL THEN
                RETURN NULL;
            END IF;
            IF btrim(type_list) = '' THEN
                RETURN types;
            END IF;
            FOREACH item IN ARRAY regexp_split_to_array(type_list, E',(?![^(]*\\))') LOOP
                item := btrim(item);
                LOOP
                    BEGIN
                        found := pg_catalog.to_regtype(item);
                    EXCEPTION WHEN OTHERS THEN
                        found := NULL;
                    END;
                    EXIT WHEN found IS NOT NULL OR strpos(item, ' ') = 0;
                    item := btrim(substr(item, strpos(item, ' ') + 1));
                END LOOP;
                IF found IS NULL THEN
                    RETURN NULL;
                END IF;
                types := types || pg_standin.show_type_family(found);
            END LOOP;
            RETURN types;
        END
        $f$;

    -- A routine's arguments in order, with their modes as SHOW PARAMETERS names them: IN, OUT or INOUT.
    CREATE OR REPLACE FUNCTION pg_standin.routine_arguments(routine_id oid)
        RETURNS TABLE (ordinal_position integer, parameter_name text, parameter_mode text, type_id oid)
        LANGUAGE sql STABLE
        AS $f$
            SELECT t.position::integer,
                   nullif(p.proargnames[t.position], ''),
                   CASE coalesce(p.proargmodes[t.position], 'i') WHEN 'o' THEN 'OUT' WHEN 't' THEN 'OUT' WHEN 'b' THEN 'INOUT' ELSE 'IN' END,
                   t.type_id
              FROM pg_catalog.pg_proc p
             CROSS JOIN LATERAL unnest(coalesce(p.proallargtypes, p.proargtypes::oid[])) WITH ORDINALITY AS t(type_id, position)
             WHERE p.oid = routine_id
        $f$;

    -- A routine's argument types as show_type_list gives them: its inputs (IN, INOUT, VARIADIC) or every argument.
    CREATE OR REPLACE FUNCTION pg_standin.show_routine_types(routine_id oid, with_outputs boolean) RETURNS oid[]
        LANGUAGE sql STABLE
        AS $f$
            SELECT coalesce(array_agg(pg_standin.show_type_family(a.type_id) ORDER BY a.ordinal_position), ARRAY[]::oid[])
              FROM pg_standin.routine_arguments(routine_id) AS a
             WHERE with_outputs OR a.parameter_mode IN ('IN', 'INOUT')
        $f$;

    -- The functions or procedures a SHOW command names: in the schema given, else those visible on the search path;
    -- with an argument list, those whose inputs, or all of whose arguments, have its types.
    CREATE OR REPLACE FUNCTION pg_standin.show_routines(schema_name text, routine_name text, argument_types text, procedures boolean)
        RETURNS SETOF oid
        LANGUAGE sql STABLE
        AS $f$
            SELECT p.oid
              FROM pg_catalog.pg_proc p
              JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
             CROSS JOIN (SELECT pg_standin.show_type_list(argument_types) AS types) AS given
             WHERE p.proname = routine_name
               AND (p.prokind = 'p') = procedures
               AND CASE WHEN schema_name IS NULL THEN pg_catalog.pg_function_is_visible(p.oid) ELSE n.nspname = schema_name END
               AND (argument_types IS NULL
                    OR given.types = pg_standin.show_routine_types(p.oid, false)
                    OR given.types = pg_standin.show_routine_types(p.oid, true))
             ORDER BY p.oid
        $f$;

    -- A table's distribution style as SHOW TABLES writes it: EVEN, ALL, KEY (col), AUTO (ALL), AUTO (EVEN) or
    -- AUTO (KEY(col)) (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html shows AUTO (ALL)).
    CREATE OR REPLACE FUNCTION pg_standin.show_dist_style(diststyle text, effective_diststyle text, key_name text) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE diststyle
                       WHEN 'KEY' THEN 'KEY (' || coalesce(key_name, '') || ')'
                       WHEN 'AUTO' THEN 'AUTO (' || CASE WHEN effective_diststyle = 'KEY' THEN 'KEY(' || coalesce(key_name, '') || ')'
                                                         ELSE coalesce(effective_diststyle, 'ALL') END || ')'
                       ELSE diststyle END
        $f$;

    -- A table's PRIMARY KEY, UNIQUE and FOREIGN KEY constraints as SHOW TABLE writes them, referenced tables qualified.
    CREATE OR REPLACE FUNCTION pg_standin.show_constraint_definitions(table_id oid) RETURNS text
        LANGUAGE sql STABLE SET search_path = pg_catalog
        AS $f$
            SELECT string_agg(pg_catalog.pg_get_constraintdef(k.oid), ', '
                              ORDER BY CASE k.contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 ELSE 2 END, k.conname)
              FROM pg_catalog.pg_constraint k
             WHERE k.conrelid = table_id AND k.contype IN ('p', 'u', 'f')
        $f$;

    -- Whether SHOW GRANTS shows the current user a grant: superusers every grant, others those to them, to PUBLIC,
    -- and to the groups and roles they hold or own (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_GRANTS.html).
    CREATE OR REPLACE FUNCTION pg_standin.show_grant_visible(grantee oid) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_standin.is_superuser(current_user::text) OR pg_standin.sees_identity(grantee)
                OR (grantee <> 0 AND pg_standin.role_setting(grantee, 'owner') = current_user::text)
        $f$;

    -- Whether a grant goes to the principal of a SHOW GRANTS … FOR clause: 'user' (or NULL) and a user's name, 'role'
    -- and a role's name, or 'public'; no clause (both NULL) takes every grant.
    CREATE OR REPLACE FUNCTION pg_standin.show_principal_matches(grantee oid, principal_kind text, principal_name text) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE WHEN lower(principal_kind) = 'public' THEN grantee = 0
                        WHEN principal_name IS NULL THEN true
                        ELSE grantee <> 0 AND pg_standin.shown_role_name(grantee) = principal_name
                             AND pg_standin.identity_type(grantee) = CASE WHEN lower(principal_kind) = 'role' THEN 'role' ELSE 'user' END END
        $f$;

    -- Checks the principal a SHOW GRANTS command names and returns its OID (0 for PUBLIC or none): a user for 'user'
    -- (or NULL), a role for 'role'.
    CREATE OR REPLACE FUNCTION pg_standin.show_principal_check(principal_kind text, principal_name text) RETURNS oid
        LANGUAGE plpgsql STABLE
        AS $f$
        DECLARE
            kind text := CASE WHEN lower(principal_kind) IN ('public', 'role') THEN lower(principal_kind) ELSE 'user' END;
            role_id oid;
        BEGIN
            IF kind = 'public' OR principal_name IS NULL THEN
                RETURN 0;
            END IF;
            SELECT r.oid INTO role_id FROM pg_catalog.pg_roles r
             WHERE r.rolname = principal_name AND NOT pg_standin.is_hidden_role(r.rolname::text);
            IF role_id IS NULL OR pg_standin.identity_type(role_id) IS DISTINCT FROM kind THEN
                RAISE EXCEPTION '% "%" does not exist', CASE WHEN kind = 'role' THEN 'role' ELSE 'user' END, principal_name
                    USING ERRCODE = '42704';
            END IF;
            RETURN role_id;
        END
        $f$;

    -- MARK: Listings

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_DATABASES.html (SHOW DATABASES [LIKE …] [LIMIT …];
    -- every database is listed, CREATE DATABASE's parameters aren't kept)
    CREATE OR REPLACE FUNCTION pg_standin.show_databases(pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_databases_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT d.datname::varchar, pg_standin.shown_role_id(d.datdba)::integer,
                       coalesce(pg_standin.database_setting(d.oid, 'database_type'), 'local')::varchar,
                       pg_standin.redshift_acl(d.datacl)::varchar,
                       NULL::varchar,
                       (CASE pg_standin.database_setting(d.oid, 'isolation') WHEN 'serializable' THEN 'Serializable'
                             ELSE 'Snapshot Isolation' END)::varchar
                  FROM pg_catalog.pg_database d
                 WHERE pg_standin.is_listed_database(d.datname, d.datistemplate, d.datallowconn)
                   AND (wanted_pattern IS NULL OR d.datname::text LIKE wanted_pattern)
                 ORDER BY d.datname
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW DATABASES', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_SCHEMAS.html (SHOW SCHEMAS FROM DATABASE db [LIKE …] [LIMIT …])
    CREATE OR REPLACE FUNCTION pg_standin.show_schemas(database_name text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_schemas_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT wanted_database::varchar, n.nspname::varchar, pg_standin.shown_role_id(n.nspowner)::integer,
                       (CASE WHEN e.esoid IS NULL THEN 'local' ELSE 'external' END)::varchar,
                       pg_standin.redshift_acl(n.nspacl)::varchar,
                       e.databasename::varchar,
                       e.esoptions::varchar
                  FROM pg_catalog.pg_namespace n
                  LEFT JOIN pg_catalog.svv_external_schemas e ON e.esoid = n.oid
                 WHERE pg_standin.is_listed_schema(n.oid, n.nspname) AND pg_standin.can_see_schema(n.oid, n.nspowner)
                   AND (wanted_pattern IS NULL OR n.nspname::text LIKE wanted_pattern)
                 ORDER BY n.nspname
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW SCHEMAS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLES.html (SHOW TABLES FROM SCHEMA db.schema [LIKE …]
    -- [LIMIT …]; a NULL schema lists every schema's; views have no times or dist_style, as the page shows)
    CREATE OR REPLACE FUNCTION pg_standin.show_tables(database_name text, schema_name text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_tables_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_schema text := schema_name;
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                WITH relations AS MATERIALIZED (
                    SELECT c.oid, n.nspname, c.relname, c.relkind, c.relacl, c.relowner,
                           CASE WHEN c.relkind IN ('r', 'p') THEN pg_standin.relation_attributes(c.oid) END AS attributes,
                           CASE WHEN c.relkind = 'v' THEN pg_standin.relation_view_attributes(c.oid) END AS view_attributes
                      FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                     WHERE c.relkind IN ('r', 'p', 'v', 'm')
                       AND (wanted_schema IS NULL OR n.nspname = wanted_schema)
                       AND (wanted_pattern IS NULL OR c.relname::text LIKE wanted_pattern)
                       AND pg_standin.is_listed_schema(n.oid, n.nspname)
                       AND pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace)
                )
                SELECT wanted_database::varchar, r.nspname::varchar, r.relname::varchar,
                       (CASE WHEN r.relkind IN ('v', 'm') THEN 'VIEW' ELSE 'TABLE' END)::varchar,
                       pg_standin.redshift_acl(r.relacl)::varchar,
                       pg_catalog.obj_description(r.oid, 'pg_class')::varchar,
                       pg_standin.shown_role_name(r.relowner)::varchar,
                       coalesce((r.attributes).altered_at, (r.attributes).created_at), -- CREATE TABLE is its first DDL
                       (r.attributes).modified_at,
                       (CASE WHEN r.relkind IN ('r', 'p')
                             THEN pg_standin.show_dist_style((r.attributes).diststyle, (r.attributes).effective_diststyle, k.attname::text) END)::varchar,
                       (CASE r.relkind WHEN 'm' THEN 'MATERIALIZED VIEW'
                                       WHEN 'v' THEN CASE WHEN coalesce((r.view_attributes).late_binding, false) THEN 'LATE BINDING VIEW'
                                                          ELSE 'REGULAR VIEW' END
                                       ELSE 'REGULAR TABLE' END)::varchar
                  FROM relations r
                  LEFT JOIN pg_catalog.pg_attribute k ON k.attrelid = r.oid AND k.attnum = (r.attributes).distkey
                UNION ALL
                SELECT wanted_database::varchar, x.schemaname::varchar, x.tablename::varchar, 'EXTERNAL TABLE'::varchar, NULL::varchar,
                       NULL::varchar, pg_standin.shown_role_name(n.nspowner)::varchar, NULL::timestamp, NULL::timestamp,
                       NULL::varchar, NULL::varchar
                  FROM pg_catalog.svv_external_tables x
                  JOIN pg_catalog.pg_namespace n ON n.nspname = x.schemaname
                 WHERE (wanted_schema IS NULL OR x.schemaname = wanted_schema)
                   AND (wanted_pattern IS NULL OR x.tablename LIKE wanted_pattern)
                 ORDER BY 2, 3
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW TABLES', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_COLUMNS.html (SHOW COLUMNS FROM TABLE db.schema.table
    -- [LIKE …] [LIMIT …]; a NULL schema or table lists every one's; a user who may select only some columns sees
    -- those, as the page's permissions say)
    CREATE OR REPLACE FUNCTION pg_standin.show_columns(database_name text, schema_name text, table_name text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_columns_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_schema text := schema_name;
            wanted_table text := table_name;
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                WITH relations AS MATERIALIZED (
                    SELECT c.oid, n.nspname, c.relname, c.relkind, c.relowner, c.relnamespace,
                           CASE WHEN c.relkind IN ('r', 'p', 'm') THEN pg_standin.relation_attributes(c.oid) END AS attributes
                      FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                     WHERE c.relkind IN ('r', 'p', 'v', 'm')
                       AND (wanted_schema IS NULL OR n.nspname = wanted_schema)
                       AND (wanted_table IS NULL OR c.relname = wanted_table)
                       AND pg_standin.is_listed_schema(n.oid, n.nspname)
                       AND pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace)
                )
                SELECT wanted_database::varchar, r.nspname::varchar, r.relname::varchar, a.attname::varchar, a.attnum::integer,
                       pg_standin.column_default_text(r.oid, a.attnum)::varchar,
                       (CASE WHEN a.attnotnull THEN 'NO' ELSE 'YES' END)::varchar,
                       pg_catalog.format_type(a.atttypid, NULL)::varchar,
                       pg_standin.type_length(a.atttypid, a.atttypmod),
                       pg_standin.type_precision(a.atttypid, a.atttypmod),
                       pg_standin.type_scale(a.atttypid, a.atttypmod),
                       pg_catalog.col_description(r.oid, a.attnum)::varchar,
                       (CASE WHEN a.attnum = ANY ((r.attributes).sortkey) THEN (r.attributes).sortkey_style END)::varchar,
                       pg_standin.sort_position((r.attributes).sortkey, (r.attributes).sortkey_style, a.attnum),
                       CASE WHEN pg_standin.is_distkey((r.attributes).diststyle, (r.attributes).effective_diststyle, (r.attributes).distkey, a.attnum)
                            THEN 1 END,
                       (CASE WHEN r.relkind <> 'v' THEN pg_standin.relation_column_encoding(r.oid, a.attnum) END)::varchar,
                       (CASE WHEN a.atttypid IN ('pg_catalog.bpchar'::regtype::oid, 'pg_catalog.varchar'::regtype::oid)
                             THEN CASE WHEN co.collname = 'case_insensitive' THEN 'case_insensitive' ELSE 'default' END END)::varchar
                  FROM relations r
                  JOIN pg_catalog.pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
                  LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation
                 WHERE (wanted_pattern IS NULL OR a.attname::text LIKE wanted_pattern)
                   AND pg_standin.can_see_column(r.oid, r.relowner, r.relnamespace, a.attnum)
                UNION ALL
                SELECT wanted_database::varchar, x.schemaname::varchar, x.tablename::varchar, x.columnname::varchar, x.columnnum,
                       NULL::varchar, 'YES'::varchar, x.external_type::varchar, NULL::integer, NULL::integer, NULL::integer,
                       NULL::varchar, NULL::varchar, 0, NULL::integer, NULL::varchar, NULL::varchar
                  FROM pg_catalog.svv_external_columns x
                 WHERE (wanted_schema IS NULL OR x.schemaname = wanted_schema)
                   AND (wanted_table IS NULL OR x.tablename = wanted_table)
                   AND (wanted_pattern IS NULL OR x.columnname LIKE wanted_pattern)
                 ORDER BY 2, 3, 5
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW COLUMNS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_CONSTRAINTS.html (SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE
    -- … [LIMIT …]; a NULL schema finds the table on the search path)
    CREATE OR REPLACE FUNCTION pg_standin.show_primary_keys(database_name text, schema_name text, table_name text, row_limit integer)
        RETURNS SETOF pg_standin.show_primary_keys_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_table oid := pg_standin.show_relation_id(schema_name, table_name);
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT wanted_database::varchar, n.nspname::varchar, c.relname::varchar, k.conname::varchar, a.attname::varchar,
                       u.position::integer
                  FROM pg_catalog.pg_constraint k
                  JOIN pg_catalog.pg_class c ON c.oid = k.conrelid
                  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                 CROSS JOIN LATERAL unnest(k.conkey) WITH ORDINALITY AS u(attnum, position)
                  JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = u.attnum
                 WHERE k.contype = 'p' AND k.conrelid = wanted_table
                   AND pg_standin.can_see_relation(c.oid, c.relowner, c.relnamespace)
                 ORDER BY u.position
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW CONSTRAINTS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_CONSTRAINTS.html (SHOW CONSTRAINTS FOREIGN KEYS [EXPORTED]
    -- FROM TABLE … [LIMIT …]: the table's foreign keys, or with exported those of other tables that reference it;
    -- the rules and deferrability are empty, as Redshift's examples show)
    CREATE OR REPLACE FUNCTION pg_standin.show_foreign_keys(database_name text, schema_name text, table_name text, exported boolean, row_limit integer)
        RETURNS SETOF pg_standin.show_foreign_keys_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_table oid := pg_standin.show_relation_id(schema_name, table_name);
            wanted_exported boolean := coalesce(exported, false);
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT wanted_database::varchar, pn.nspname::varchar, pc.relname::varchar, pa.attname::varchar,
                       wanted_database::varchar, fn.nspname::varchar, fc.relname::varchar, fa.attname::varchar,
                       u.position::integer, k.conname::varchar,
                       (SELECT p.conname FROM pg_catalog.pg_constraint p
                         WHERE p.conrelid = k.confrelid AND p.contype IN ('p', 'u') AND p.conindid = k.conindid LIMIT 1)::varchar,
                       NULL::integer, NULL::integer, NULL::integer
                  FROM pg_catalog.pg_constraint k
                  JOIN pg_catalog.pg_class fc ON fc.oid = k.conrelid
                  JOIN pg_catalog.pg_namespace fn ON fn.oid = fc.relnamespace
                  JOIN pg_catalog.pg_class pc ON pc.oid = k.confrelid
                  JOIN pg_catalog.pg_namespace pn ON pn.oid = pc.relnamespace
                 CROSS JOIN LATERAL unnest(k.conkey, k.confkey) WITH ORDINALITY AS u(fk_attnum, pk_attnum, position)
                  JOIN pg_catalog.pg_attribute fa ON fa.attrelid = fc.oid AND fa.attnum = u.fk_attnum
                  JOIN pg_catalog.pg_attribute pa ON pa.attrelid = pc.oid AND pa.attnum = u.pk_attnum
                 WHERE k.contype = 'f'
                   AND CASE WHEN wanted_exported THEN k.confrelid = wanted_table ELSE k.conrelid = wanted_table END
                   AND pg_standin.can_see_relation(fc.oid, fc.relowner, fc.relnamespace)
                   AND pg_standin.can_see_relation(pc.oid, pc.relowner, pc.relnamespace)
                 ORDER BY fn.nspname, fc.relname, k.conname, u.position
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW CONSTRAINTS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_FUNCTIONS.html (SHOW FUNCTIONS FROM SCHEMA [db.]schema
    -- [LIKE …] [LIMIT …]: functions and aggregates; a NULL schema lists every schema's)
    CREATE OR REPLACE FUNCTION pg_standin.show_functions(database_name text, schema_name text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_functions_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_schema text := schema_name;
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT wanted_database::varchar, n.nspname::varchar, p.proname::varchar,
                       (SELECT count(*) FROM pg_standin.routine_arguments(p.oid) AS a WHERE a.parameter_mode IN ('IN', 'INOUT'))::integer,
                       coalesce((SELECT string_agg(pg_catalog.format_type(a.type_id, NULL), ', ' ORDER BY a.ordinal_position)
                                   FROM pg_standin.routine_arguments(p.oid) AS a WHERE a.parameter_mode IN ('IN', 'INOUT')), '')::varchar,
                       pg_catalog.format_type(p.prorettype, NULL)::varchar,
                       pg_catalog.obj_description(p.oid, 'pg_proc')::varchar
                  FROM pg_catalog.pg_proc p
                  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                 WHERE p.prokind <> 'p'
                   AND (wanted_schema IS NULL OR n.nspname = wanted_schema)
                   AND (wanted_pattern IS NULL OR p.proname::text LIKE wanted_pattern)
                   AND pg_standin.is_listed_schema(n.oid, n.nspname)
                   AND pg_standin.can_see_routine(p.oid, p.proowner, p.pronamespace)
                 ORDER BY 2, 3, 5
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW FUNCTIONS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_PROCEDURES.html (SHOW PROCEDURES FROM SCHEMA [db.]schema
    -- [LIKE …] [LIMIT …]; return_type lists the OUT and INOUT types)
    CREATE OR REPLACE FUNCTION pg_standin.show_procedures(database_name text, schema_name text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_procedures_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_schema text := schema_name;
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT wanted_database::varchar, n.nspname::varchar, p.proname::varchar,
                       (SELECT count(*) FROM pg_standin.routine_arguments(p.oid) AS a WHERE a.parameter_mode IN ('IN', 'INOUT'))::integer,
                       coalesce((SELECT string_agg(pg_catalog.format_type(a.type_id, NULL), ', ' ORDER BY a.ordinal_position)
                                   FROM pg_standin.routine_arguments(p.oid) AS a WHERE a.parameter_mode IN ('IN', 'INOUT')), '')::varchar,
                       (SELECT string_agg(pg_catalog.format_type(a.type_id, NULL), ', ' ORDER BY a.ordinal_position)
                          FROM pg_standin.routine_arguments(p.oid) AS a WHERE a.parameter_mode IN ('OUT', 'INOUT'))::varchar,
                       pg_catalog.obj_description(p.oid, 'pg_proc')::varchar
                  FROM pg_catalog.pg_proc p
                  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                 WHERE p.prokind = 'p'
                   AND (wanted_schema IS NULL OR n.nspname = wanted_schema)
                   AND (wanted_pattern IS NULL OR p.proname::text LIKE wanted_pattern)
                   AND pg_standin.is_listed_schema(n.oid, n.nspname)
                   AND pg_standin.can_see_routine(p.oid, p.proowner, p.pronamespace)
                 ORDER BY 2, 3, 5
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW PROCEDURES', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_PARAMETERS.html (SHOW PARAMETERS OF {FUNCTION | PROCEDURE}
    -- [db.]schema.name(types) [LIKE …]: routine_kind is FUNCTION or PROCEDURE, argument_types the list as written ('' for
    -- none, NULL for every routine of the name); the third column is routine_name, which SHOW calls function_name or
    -- procedure_name; a function's result comes first, as RETURN at position 0; arguments keep no length, precision
    -- or scale, so VARCHAR shows -1 and DECIMAL nothing, as Redshift shows a function's)
    CREATE OR REPLACE FUNCTION pg_standin.show_parameters(routine_kind text, database_name text, schema_name text, routine_name text,
                                                         argument_types text, pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_parameters_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_kind text := upper(routine_kind);
            wanted_schema text := schema_name;
            wanted_routine text := routine_name;
            wanted_types text := argument_types;
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            IF wanted_kind IS NULL OR wanted_kind NOT IN ('FUNCTION', 'PROCEDURE') THEN
                RAISE EXCEPTION 'SHOW PARAMETERS needs FUNCTION or PROCEDURE, not %', coalesce(routine_kind, 'NULL') USING ERRCODE = '22023';
            END IF;
            RETURN QUERY
                WITH routines AS MATERIALIZED (
                    SELECT p.oid, n.nspname, p.proname, p.prokind, p.prorettype
                      FROM pg_standin.show_routines(wanted_schema, wanted_routine, wanted_types, wanted_kind = 'PROCEDURE') AS r(routine_id)
                      JOIN pg_catalog.pg_proc p ON p.oid = r.routine_id
                      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                     WHERE pg_standin.can_see_routine(p.oid, p.proowner, p.pronamespace)
                ), routine_parameters AS (
                    SELECT r.oid, r.nspname, r.proname, NULL::text AS parameter_name, 0 AS ordinal_position, 'RETURN'::text AS parameter_mode,
                           r.prorettype AS type_id
                      FROM routines r
                     WHERE r.prokind <> 'p'
                    UNION ALL
                    SELECT r.oid, r.nspname, r.proname, a.parameter_name, a.ordinal_position, a.parameter_mode, a.type_id
                      FROM routines r
                     CROSS JOIN LATERAL pg_standin.routine_arguments(r.oid) AS a
                )
                SELECT wanted_database::varchar, x.nspname::varchar, x.proname::varchar, x.parameter_name::varchar, x.ordinal_position,
                       x.parameter_mode::varchar, pg_catalog.format_type(x.type_id, NULL)::varchar, pg_standin.type_length(x.type_id, -1),
                       pg_standin.type_precision(x.type_id, -1), pg_standin.type_scale(x.type_id, -1)
                  FROM routine_parameters x
                 WHERE wanted_pattern IS NULL OR x.parameter_name LIKE wanted_pattern
                 ORDER BY x.oid, x.ordinal_position
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW PARAMETERS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_DATASHARES.html (SHOW DATASHARES [LIKE …]: the shares this
    -- database produces, as SVV_DATASHARES shows them, share_type in lower case)
    CREATE OR REPLACE FUNCTION pg_standin.show_datashares(pattern text, row_limit integer)
        RETURNS SETOF pg_standin.show_datashares_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_pattern text := pattern;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            RETURN QUERY
                SELECT s.share_name::varchar, s.share_owner, s.source_database::varchar, s.consumer_database::varchar,
                       lower(s.share_type)::varchar, s.createdate, s.is_publicaccessible, s.share_acl::varchar,
                       s.producer_account::varchar, s.producer_namespace::varchar
                  FROM pg_catalog.svv_datashares s
                 WHERE wanted_pattern IS NULL OR s.share_name::text LIKE wanted_pattern
                 ORDER BY s.share_name
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW DATASHARES', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DESC_DATASHARE.html (DESC DATASHARE name [OF [ACCOUNT 'a']
    -- NAMESPACE 'n']: the objects of a share this namespace produces, or with OF another namespace of the account, of
    -- the share that namespace granted this one, as SVV_DATASHARE_OBJECTS shows them)
    CREATE OR REPLACE FUNCTION pg_standin.desc_datashare(share_name text, account_id text, namespace_id text)
        RETURNS SETOF pg_standin.desc_datashare_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_share text := share_name;
            wanted_type text := CASE WHEN namespace_id IS NOT NULL AND lower(namespace_id) <> pg_standin.current_namespace()
                                     THEN 'INBOUND' ELSE 'OUTBOUND' END;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_catalog.svv_datashares s
                            WHERE s.share_name = wanted_share AND s.share_type = wanted_type
                              AND (wanted_type = 'OUTBOUND' OR s.producer_namespace = lower(namespace_id))
                              AND (account_id IS NULL OR s.producer_account IS NOT DISTINCT FROM account_id)) THEN
                RAISE EXCEPTION 'datashare "%" does not exist', wanted_share USING ERRCODE = '42704';
            END IF;
            RETURN QUERY
                SELECT o.producer_account::varchar, o.producer_namespace::varchar, o.share_type::varchar, o.share_name::varchar,
                       o.object_type::varchar, o.object_name::varchar, o.include_new
                  FROM pg_catalog.svv_datashare_objects o
                 WHERE o.share_name = wanted_share AND o.share_type = wanted_type
                 ORDER BY o.object_type, o.object_name;
        END
        $f$;

    -- MARK: Definitions

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_TABLE.html (SHOW TABLE [schema.]table: columns as
    -- name type [NOT NULL] [DEFAULT … | IDENTITY(seed,step) | GENERATED BY DEFAULT AS IDENTITY(seed,step)] [ENCODE e]
    -- [distkey] [COLLATE case_sensitive|case_insensitive] (ENCODE left out for raw; COLLATE for CHAR, VARCHAR and
    -- SUPER, a SUPER column's being the database's, as the stand-in keeps none for it), constraints after the last
    -- column, then [BACKUP NO ]DISTSTYLE … [[INTERLEAVED ]SORTKEY ( … )];)
    CREATE OR REPLACE FUNCTION pg_standin.show_table(database_name text, schema_name text, table_name text)
        RETURNS TABLE ("Show Table DDL statement" text)
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            table_id oid;
            relation record;
            attributes pg_standin.table_attributes;
            item record;
            column_line text;
            column_lines text[] := ARRAY[]::text[];
            encoding_name text;
            constraints text;
            sort_columns text;
            database_collation text := CASE WHEN lower(coalesce(pg_standin.database_setting(
                                                (SELECT d.oid FROM pg_catalog.pg_database d WHERE d.datname = current_database()), 'collation'), ''))
                                                IN ('case_insensitive', 'ci')
                                            THEN 'case_insensitive' ELSE 'case_sensitive' END;
        BEGIN
            PERFORM pg_standin.show_database(database_name);
            table_id := pg_standin.show_relation_id(schema_name, table_name);
            IF table_id IS NULL THEN
                RAISE EXCEPTION 'relation "%" does not exist', concat_ws('.', schema_name, table_name) USING ERRCODE = '42P01';
            END IF;
            SELECT c.relkind, c.relowner, c.relnamespace, c.relname, n.nspname INTO relation
              FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
             WHERE c.oid = table_id;
            IF relation.relkind NOT IN ('r', 'p') THEN
                RAISE EXCEPTION '"%" is not a table', relation.relname USING ERRCODE = '42809';
            END IF;
            IF NOT pg_standin.can_see_relation(table_id, relation.relowner, relation.relnamespace) THEN
                RAISE EXCEPTION 'permission denied for relation %', relation.relname USING ERRCODE = '42501';
            END IF;
            attributes := pg_standin.relation_attributes(table_id);
            FOR item IN
                SELECT a.attnum, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod) AS type_text, a.atttypid, a.attnotnull,
                       a.attidentity, a.atthasdef, co.collname
                  FROM pg_catalog.pg_attribute a
                  LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation
                 WHERE a.attrelid = table_id AND a.attnum > 0 AND NOT a.attisdropped
                 ORDER BY a.attnum
            LOOP
                column_line := pg_catalog.quote_ident(item.attname) || ' ' || item.type_text;
                IF item.attnotnull THEN
                    column_line := column_line || ' NOT NULL';
                END IF;
                IF item.attidentity = 'a' THEN
                    column_line := column_line || ' IDENTITY(' || coalesce(pg_standin.identity_options(table_id, item.attnum), '1,1') || ')';
                ELSIF item.attidentity = 'd' THEN
                    column_line := column_line || ' GENERATED BY DEFAULT AS IDENTITY('
                        || coalesce(pg_standin.identity_options(table_id, item.attnum), '1,1') || ')';
                ELSIF item.atthasdef THEN
                    column_line := column_line || ' DEFAULT ' || pg_standin.column_default_text(table_id, item.attnum);
                END IF;
                encoding_name := pg_standin.relation_column_encoding(table_id, item.attnum);
                IF encoding_name IS NOT NULL AND encoding_name <> 'raw' THEN
                    column_line := column_line || ' ENCODE ' || encoding_name;
                END IF;
                IF attributes.diststyle = 'KEY' AND attributes.distkey = item.attnum THEN
                    column_line := column_line || ' distkey';
                END IF;
                IF item.atttypid IN ('pg_catalog.bpchar'::regtype::oid, 'pg_catalog.varchar'::regtype::oid) THEN
                    column_line := column_line || ' COLLATE '
                        || CASE WHEN item.collname = 'case_insensitive' THEN 'case_insensitive' ELSE 'case_sensitive' END;
                ELSIF item.atttypid = pg_catalog.to_regtype('pg_catalog.super') THEN
                    column_line := column_line || ' COLLATE ' || database_collation;
                END IF;
                column_lines := column_lines || column_line;
            END LOOP;
            constraints := pg_standin.show_constraint_definitions(table_id);
            IF constraints IS NOT NULL AND cardinality(column_lines) > 0 THEN
                column_lines[cardinality(column_lines)] := column_lines[cardinality(column_lines)] || ', ' || constraints;
            END IF;
            SELECT string_agg(pg_catalog.quote_ident(a.attname), ', ' ORDER BY k.position) INTO sort_columns
              FROM unnest(attributes.sortkey) WITH ORDINALITY AS k(attnum, position)
              JOIN pg_catalog.pg_attribute a ON a.attrelid = table_id AND a.attnum = k.attnum;
            RETURN QUERY SELECT
                'CREATE TABLE ' || pg_catalog.quote_ident(relation.nspname) || '.' || pg_catalog.quote_ident(relation.relname) || ' ('
                || chr(10) || array_to_string(column_lines, ',' || chr(10)) || chr(10) || ')' || chr(10)
                || CASE WHEN attributes.backup THEN '' ELSE 'BACKUP NO ' END
                || 'DISTSTYLE ' || attributes.diststyle
                || CASE WHEN sort_columns IS NULL OR attributes.sortkey_style = 'AUTO' THEN ''
                        ELSE ' ' || CASE WHEN attributes.sortkey_style = 'INTERLEAVED' THEN 'INTERLEAVED ' ELSE '' END
                             || 'SORTKEY ( ' || sort_columns || ' )' END
                || ';';
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_VIEW.html (SHOW VIEW [schema.]view: a view's SELECT, its
    -- lines unindented and WHERE on the FROM line, as the page shows; a materialized view's whole statement, and a
    -- late-binding view's, ending WITH NO SCHEMA BINDING)
    CREATE OR REPLACE FUNCTION pg_standin.show_view(database_name text, schema_name text, view_name text)
        RETURNS TABLE ("Show View DDL statement" text)
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            view_id oid;
            relation record;
            attributes pg_standin.view_attributes;
            body text;
            qualified_name text;
        BEGIN
            PERFORM pg_standin.show_database(database_name);
            view_id := pg_standin.show_relation_id(schema_name, view_name);
            IF view_id IS NULL THEN
                RAISE EXCEPTION 'relation "%" does not exist', concat_ws('.', schema_name, view_name) USING ERRCODE = '42P01';
            END IF;
            SELECT c.relkind, c.relowner, c.relnamespace, c.relname, n.nspname INTO relation
              FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
             WHERE c.oid = view_id;
            IF relation.relkind NOT IN ('v', 'm') THEN
                RAISE EXCEPTION '"%" is not a view', relation.relname USING ERRCODE = '42809';
            END IF;
            IF NOT pg_standin.can_see_relation(view_id, relation.relowner, relation.relnamespace) THEN
                RAISE EXCEPTION 'permission denied for relation %', relation.relname USING ERRCODE = '42501';
            END IF;
            attributes := pg_standin.relation_view_attributes(view_id);
            body := regexp_replace(btrim(pg_catalog.pg_get_viewdef(view_id, false)), chr(10) || ' +', chr(10), 'g');
            body := replace(body, chr(10) || 'WHERE ', ' WHERE ');
            qualified_name := pg_catalog.quote_ident(relation.nspname) || '.' || pg_catalog.quote_ident(relation.relname);
            IF relation.relkind = 'm' THEN
                RETURN QUERY SELECT 'create materialized view ' || qualified_name
                    || CASE WHEN coalesce(attributes.backup, true) THEN '' ELSE ' BACKUP NO' END
                    || CASE WHEN attributes.diststyle IS NULL THEN '' ELSE ' DISTSTYLE ' || attributes.diststyle END
                    || CASE WHEN attributes.distkey IS NULL THEN '' ELSE ' DISTKEY ( ' || attributes.distkey || ' )' END
                    || CASE WHEN coalesce(cardinality(attributes.sortkey), 0) = 0 THEN ''
                            ELSE ' SORTKEY ( ' || array_to_string(attributes.sortkey, ', ') || ' )' END
                    || CASE WHEN coalesce(attributes.auto_refresh, false) THEN ' AUTO REFRESH YES' ELSE '' END
                    || ' as ' || rtrim(body, ';') || ';';
            ELSIF coalesce(attributes.late_binding, false) THEN
                RETURN QUERY SELECT 'CREATE VIEW ' || qualified_name || ' AS ' || rtrim(body, ';') || ' WITH NO SCHEMA BINDING';
            ELSE
                RETURN QUERY SELECT body;
            END IF;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_PROCEDURE.html (SHOW PROCEDURE name [(types)]: the
    -- CREATE OR REPLACE PROCEDURE statement, its arguments as the page writes them (f1 integer, INOUT f2 character
    -- varying, OUT character varying); argument_types as show_type_list reads them, NULL when the name is unique)
    CREATE OR REPLACE FUNCTION pg_standin.show_procedure(database_name text, schema_name text, procedure_name text, argument_types text)
        RETURNS TABLE ("Stored Procedure Definition" text)
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            procedure_ids oid[];
            routine record;
        BEGIN
            PERFORM pg_standin.show_database(database_name);
            procedure_ids := ARRAY(SELECT r.routine_id FROM pg_standin.show_routines(schema_name, procedure_name, argument_types, true) AS r(routine_id));
            IF cardinality(procedure_ids) = 0 THEN
                RAISE EXCEPTION 'procedure %(%) does not exist', concat_ws('.', schema_name, procedure_name), coalesce(argument_types, '')
                    USING ERRCODE = '42883';
            ELSIF cardinality(procedure_ids) > 1 THEN
                RAISE EXCEPTION 'procedure name "%" is not unique', procedure_name
                    USING ERRCODE = '42725', HINT = 'Specify the argument list to select the procedure unambiguously.';
            END IF;
            SELECT p.oid, p.proname, p.proowner, p.pronamespace, p.prosecdef, p.prosrc, n.nspname, l.lanname INTO routine
              FROM pg_catalog.pg_proc p
              JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
              JOIN pg_catalog.pg_language l ON l.oid = p.prolang
             WHERE p.oid = procedure_ids[1];
            IF NOT pg_standin.can_see_routine(routine.oid, routine.proowner, routine.pronamespace) THEN
                RAISE EXCEPTION 'permission denied for procedure %', routine.proname USING ERRCODE = '42501';
            END IF;
            RETURN QUERY SELECT
                'CREATE OR REPLACE PROCEDURE ' || pg_catalog.quote_ident(routine.nspname) || '.' || pg_catalog.quote_ident(routine.proname)
                || '(' || coalesce((SELECT string_agg(CASE WHEN a.parameter_mode = 'IN' THEN '' ELSE a.parameter_mode || ' ' END
                                                      || coalesce(pg_catalog.quote_ident(a.parameter_name) || ' ', '')
                                                      || pg_catalog.format_type(a.type_id, NULL), ', ' ORDER BY a.ordinal_position)
                                      FROM pg_standin.routine_arguments(routine.oid) AS a), '') || ')' || chr(10)
                || 'LANGUAGE ' || routine.lanname || chr(10)
                || CASE WHEN routine.prosecdef THEN 'SECURITY DEFINER' || chr(10) ELSE '' END
                || 'AS $_$' || routine.prosrc || '$_$';
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_EXTERNAL_TABLE.html (SHOW EXTERNAL TABLE schema.table
    -- [PARTITION]: the CREATE EXTERNAL TABLE statement; no partitions are kept, so PARTITION adds no ALTER TABLE lines)
    CREATE OR REPLACE FUNCTION pg_standin.show_external_table(schema_name text, table_name text, with_partitions boolean)
        RETURNS TABLE ("Show External Table DDL statement" text)
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_schema text := schema_name;
            wanted_table text := table_name;
            found record;
            column_list text;
            partition_list text;
            properties text;
        BEGIN
            SELECT x.schemaname, x.tablename, x.location, x.input_format, x.output_format, x.serialization_lib, x.parameters INTO found
              FROM pg_catalog.svv_external_tables x
             WHERE x.tablename = wanted_table
               AND CASE WHEN wanted_schema IS NULL THEN x.schemaname::name = ANY (pg_catalog.current_schemas(false))
                        ELSE x.schemaname = wanted_schema END
             ORDER BY array_position(pg_catalog.current_schemas(false), x.schemaname::name)
             LIMIT 1;
            IF found.tablename IS NULL THEN
                RAISE EXCEPTION 'relation "%" does not exist', concat_ws('.', wanted_schema, wanted_table) USING ERRCODE = '42P01';
            END IF;
            SELECT string_agg('    ' || pg_catalog.quote_ident(c.columnname) || ' ' || c.external_type, ',' || chr(10) ORDER BY c.columnnum)
              INTO column_list
              FROM pg_catalog.svv_external_columns c
             WHERE c.schemaname = found.schemaname AND c.tablename = found.tablename AND c.part_key = 0;
            SELECT string_agg(pg_catalog.quote_ident(c.columnname) || ' ' || c.external_type, ', ' ORDER BY c.part_key)
              INTO partition_list
              FROM pg_catalog.svv_external_columns c
             WHERE c.schemaname = found.schemaname AND c.tablename = found.tablename AND c.part_key > 0;
            SELECT string_agg(pg_catalog.quote_literal(e.key) || '=' || pg_catalog.quote_literal(e.value), ', ' ORDER BY e.key)
              INTO properties
              FROM jsonb_each_text(coalesce(found.parameters, '{}')::jsonb) AS e;
            RETURN QUERY SELECT
                'CREATE EXTERNAL TABLE ' || pg_catalog.quote_ident(found.schemaname) || '.' || pg_catalog.quote_ident(found.tablename) || ' ('
                || chr(10) || coalesce(column_list, '') || chr(10) || ')'
                || CASE WHEN partition_list IS NULL THEN '' ELSE chr(10) || 'PARTITIONED BY (' || partition_list || ')' END
                || CASE WHEN coalesce(found.serialization_lib, '') = '' THEN ''
                        ELSE chr(10) || 'ROW FORMAT SERDE ' || pg_catalog.quote_literal(found.serialization_lib) END
                || CASE WHEN coalesce(found.input_format, '') = '' THEN ''
                        WHEN coalesce(found.output_format, '') = '' THEN chr(10) || 'STORED AS ' || found.input_format
                        ELSE chr(10) || 'STORED AS INPUTFORMAT ' || pg_catalog.quote_literal(found.input_format)
                             || chr(10) || 'OUTPUTFORMAT ' || pg_catalog.quote_literal(found.output_format) END
                || CASE WHEN coalesce(found.location, '') = '' THEN '' ELSE chr(10) || 'LOCATION ' || pg_catalog.quote_literal(found.location) END
                || CASE WHEN properties IS NULL THEN '' ELSE chr(10) || 'TABLE PROPERTIES (' || properties || ')' END
                || ';';
        END
        $f$;

    -- MARK: Grants

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_GRANTS.html (SHOW GRANTS ON DATABASE db [FOR {user | ROLE
    -- role | PUBLIC}] [LIMIT …]: the database's own grants, PUBLIC's default TEMP among them, then its scoped grants
    -- (privilege_scope SCHEMAS, TABLES, FUNCTIONS…), which only the current database's view shows)
    CREATE OR REPLACE FUNCTION pg_standin.show_grants_on_database(database_name text, principal_kind text, principal_name text, row_limit integer)
        RETURNS SETOF pg_standin.show_grants_on_database_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := coalesce(database_name, current_database());
            wanted_principal_kind text := principal_kind;
            wanted_principal_name text := principal_name;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_catalog.pg_database d
                            WHERE d.datname = wanted_database AND pg_standin.is_listed_database(d.datname, d.datistemplate, d.datallowconn)) THEN
                RAISE EXCEPTION 'database "%" does not exist', wanted_database USING ERRCODE = '3D000';
            END IF;
            PERFORM pg_standin.show_principal_check(wanted_principal_kind, wanted_principal_name);
            RETURN QUERY
                SELECT g.database_name::varchar, g.privilege_type::varchar, g.identity_id, g.identity_name::varchar,
                       g.identity_type::varchar, g.admin_option, g.privilege_scope::varchar, g.grantor_name::varchar
                  FROM (SELECT d.datname::text AS database_name, p.privilege_type, p.identity_id, p.identity_name, p.identity_type,
                               p.admin_option, 'DATABASE'::text AS privilege_scope, p.grantor_name, p.grantee, 0 AS scope_rank
                          FROM pg_catalog.pg_database d
                         CROSS JOIN LATERAL pg_standin.acl_privileges(coalesce(d.datacl, pg_catalog.acldefault('d', d.datdba)), d.datdba, false) AS p
                         WHERE d.datname = wanted_database
                        UNION ALL
                        SELECT s.database_name, s.privilege_type, s.identity_id, s.identity_name, s.identity_type, s.admin_option,
                               s.privilege_scope, pg_standin.shown_role_name(d.datdba), s.identity_id::oid, 1
                          FROM pg_catalog.svv_database_privileges s
                          JOIN pg_catalog.pg_database d ON d.datname = s.database_name
                         WHERE s.privilege_scope <> 'DATABASE' AND s.database_name = wanted_database) AS g
                 WHERE pg_standin.show_grant_visible(g.grantee)
                   AND pg_standin.show_principal_matches(g.grantee, wanted_principal_kind, wanted_principal_name)
                 ORDER BY g.scope_rank, g.privilege_scope, g.identity_name, pg_standin.privilege_rank(g.privilege_type)
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW GRANTS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_GRANTS.html (SHOW GRANTS ON {SCHEMA | TABLE | FUNCTION} …
    -- [FOR {user | ROLE role | PUBLIC}] [LIMIT …]: object_kind is SCHEMA (schema_name, or object_name, names it),
    -- TABLE (schema_name NULL finds it on the search path; views too) or FUNCTION (argument_types as show_type_list
    -- reads them, NULL for every function of the name); a schema's scoped grants follow its own)
    CREATE OR REPLACE FUNCTION pg_standin.show_grants_on_object(object_kind text, database_name text, schema_name text, object_name text,
                                                               argument_types text, principal_kind text, principal_name text, row_limit integer)
        RETURNS SETOF pg_standin.show_grants_on_object_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_kind text := upper(object_kind);
            wanted_schema text := schema_name;
            wanted_object text := object_name;
            wanted_types text := argument_types;
            wanted_principal_kind text := principal_kind;
            wanted_principal_name text := principal_name;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            target_ids oid[];
            found_rows bigint;
        BEGIN
            PERFORM pg_standin.show_principal_check(wanted_principal_kind, wanted_principal_name);
            IF wanted_kind = 'SCHEMA' THEN
                target_ids := ARRAY(SELECT n.oid FROM pg_catalog.pg_namespace n WHERE n.nspname = coalesce(wanted_schema, wanted_object));
                IF cardinality(target_ids) = 0 THEN
                    RAISE EXCEPTION 'schema "%" does not exist', coalesce(wanted_schema, wanted_object) USING ERRCODE = '3F000';
                END IF;
                RETURN QUERY
                    SELECT g.schema_name::varchar, g.schema_name::varchar, 'SCHEMA'::varchar, g.privilege_type::varchar, g.identity_id,
                           g.identity_name::varchar, g.identity_type::varchar, g.admin_option, g.privilege_scope::varchar,
                           wanted_database::varchar, g.grantor_name::varchar
                      FROM (SELECT n.nspname::text AS schema_name, p.privilege_type, p.identity_id, p.identity_name, p.identity_type,
                                   p.admin_option, 'SCHEMA'::text AS privilege_scope, p.grantor_name, p.grantee, 0 AS scope_rank
                              FROM pg_catalog.pg_namespace n
                             CROSS JOIN LATERAL pg_standin.acl_privileges(n.nspacl, n.nspowner, false) AS p
                             WHERE n.oid = ANY (target_ids)
                            UNION ALL
                            SELECT s.namespace_name, s.privilege_type, s.identity_id, s.identity_name, s.identity_type, s.admin_option,
                                   s.privilege_scope, pg_standin.shown_role_name(n.nspowner), s.identity_id::oid, 1
                              FROM pg_catalog.svv_schema_privileges s
                              JOIN pg_catalog.pg_namespace n ON n.nspname = s.namespace_name
                             WHERE s.privilege_scope <> 'SCHEMA' AND n.oid = ANY (target_ids)) AS g
                     WHERE pg_standin.show_grant_visible(g.grantee)
                       AND pg_standin.show_principal_matches(g.grantee, wanted_principal_kind, wanted_principal_name)
                     ORDER BY g.scope_rank, g.privilege_scope, g.identity_name, pg_standin.privilege_rank(g.privilege_type)
                     LIMIT wanted_rows;
            ELSIF wanted_kind = 'TABLE' THEN
                target_ids := ARRAY(SELECT c.oid FROM pg_catalog.pg_class c
                                     WHERE c.oid = pg_standin.show_relation_id(wanted_schema, wanted_object) AND c.relkind IN ('r', 'p', 'v', 'm'));
                IF cardinality(target_ids) = 0 THEN
                    RAISE EXCEPTION 'relation "%" does not exist', concat_ws('.', wanted_schema, wanted_object) USING ERRCODE = '42P01';
                END IF;
                RETURN QUERY
                    SELECT n.nspname::varchar, c.relname::varchar, 'TABLE'::varchar, p.privilege_type::varchar, p.identity_id,
                           p.identity_name::varchar, p.identity_type::varchar, p.admin_option, 'TABLE'::varchar, wanted_database::varchar,
                           p.grantor_name::varchar
                      FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                     CROSS JOIN LATERAL pg_standin.acl_privileges(c.relacl, c.relowner, true) AS p
                     WHERE c.oid = ANY (target_ids)
                       AND pg_standin.show_grant_visible(p.grantee)
                       AND pg_standin.show_principal_matches(p.grantee, wanted_principal_kind, wanted_principal_name)
                     ORDER BY p.identity_name, pg_standin.privilege_rank(p.privilege_type)
                     LIMIT wanted_rows;
            ELSIF wanted_kind = 'FUNCTION' THEN
                target_ids := ARRAY(SELECT r.routine_id FROM pg_standin.show_routines(wanted_schema, wanted_object, wanted_types, false) AS r(routine_id));
                IF cardinality(target_ids) = 0 THEN
                    RAISE EXCEPTION 'function %(%) does not exist', concat_ws('.', wanted_schema, wanted_object), coalesce(wanted_types, '')
                        USING ERRCODE = '42883';
                END IF;
                RETURN QUERY
                    SELECT n.nspname::varchar, f.proname::varchar, 'FUNCTION'::varchar, p.privilege_type::varchar, p.identity_id,
                           p.identity_name::varchar, p.identity_type::varchar, p.admin_option, 'FUNCTION'::varchar, wanted_database::varchar,
                           p.grantor_name::varchar
                      FROM pg_catalog.pg_proc f
                      JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
                     CROSS JOIN LATERAL pg_standin.acl_privileges(f.proacl, f.proowner, false) AS p
                     WHERE f.oid = ANY (target_ids)
                       AND pg_standin.show_grant_visible(p.grantee)
                       AND pg_standin.show_principal_matches(p.grantee, wanted_principal_kind, wanted_principal_name)
                     ORDER BY f.oid, p.identity_name, pg_standin.privilege_rank(p.privilege_type)
                     LIMIT wanted_rows;
            ELSE
                RAISE EXCEPTION 'The local Redshift stand-in doesn''t support SHOW GRANTS ON %.', coalesce(object_kind, 'NULL')
                    USING ERRCODE = '0A000';
            END IF;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW GRANTS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_GRANTS.html (SHOW GRANTS FOR {user | ROLE role} [FROM
    -- DATABASE db] [LIMIT …]: principal_kind is 'user' (or NULL) or 'role'; the principal's own grants in this
    -- database: the database's (object_type DATABASE), schemas' (SCHEMA), tables' and views' (TABLE), functions'
    -- (FUNCTION), procedures' (PROCEDURE), languages' (LANGUAGE) and datashares' (DATASHARE); shown to superusers, the
    -- user, and those who hold or own the role)
    CREATE OR REPLACE FUNCTION pg_standin.show_grants_for(principal_kind text, principal_name text, database_name text, row_limit integer)
        RETURNS SETOF pg_standin.show_grants_for_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_rows integer := pg_standin.show_limit(row_limit);
            target_id oid := pg_standin.show_principal_check(coalesce(principal_kind, 'user'), principal_name);
            found_rows bigint;
        BEGIN
            IF principal_name IS NULL AND lower(coalesce(principal_kind, '')) <> 'public' THEN
                RAISE EXCEPTION 'SHOW GRANTS FOR needs a user or role' USING ERRCODE = '22023';
            END IF;
            IF (target_id = 0 OR pg_standin.is_superuser(current_user::text)
                OR target_id = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname = current_user)
                OR pg_standin.role_setting(target_id, 'owner') = current_user::text
                OR pg_catalog.pg_has_role(target_id, 'MEMBER')) IS NOT TRUE THEN
                RAISE EXCEPTION 'permission denied to show grants for %', principal_name USING ERRCODE = '42501';
            END IF;
            RETURN QUERY
                WITH grants AS (
                    SELECT NULL::text AS schema_name, NULL::text AS object_name, 'DATABASE'::text AS object_type, p.privilege_type,
                           p.identity_id, p.identity_name, p.identity_type, 'DATABASE'::text AS privilege_scope, p.grantor_name,
                           p.grantee, 0 AS kind_rank
                      FROM pg_catalog.pg_database d
                     CROSS JOIN LATERAL pg_standin.acl_privileges(coalesce(d.datacl, pg_catalog.acldefault('d', d.datdba)), d.datdba, false) AS p
                     WHERE d.datname = current_database()
                    UNION ALL
                    SELECT NULL, NULL, 'DATABASE', s.privilege_type, s.identity_id, s.identity_name, s.identity_type, s.privilege_scope,
                           pg_standin.shown_role_name((SELECT d.datdba FROM pg_catalog.pg_database d WHERE d.datname = current_database())),
                           s.identity_id::oid, 1
                      FROM pg_catalog.svv_database_privileges s
                     WHERE s.privilege_scope <> 'DATABASE' AND s.database_name = current_database()::text
                    UNION ALL
                    SELECT n.nspname::text, NULL, 'SCHEMA', p.privilege_type, p.identity_id, p.identity_name, p.identity_type, 'SCHEMA',
                           p.grantor_name, p.grantee, 2
                      FROM pg_catalog.pg_namespace n
                     CROSS JOIN LATERAL pg_standin.acl_privileges(n.nspacl, n.nspowner, false) AS p
                     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_standin.is_listed_schema(n.oid, n.nspname)
                    UNION ALL
                    SELECT s.namespace_name, NULL, 'SCHEMA', s.privilege_type, s.identity_id, s.identity_name, s.identity_type,
                           s.privilege_scope, pg_standin.shown_role_name(n.nspowner), s.identity_id::oid, 3
                      FROM pg_catalog.svv_schema_privileges s
                      JOIN pg_catalog.pg_namespace n ON n.nspname = s.namespace_name
                     WHERE s.privilege_scope <> 'SCHEMA'
                    UNION ALL
                    SELECT n.nspname::text, c.relname::text, 'TABLE', p.privilege_type, p.identity_id, p.identity_name, p.identity_type,
                           'TABLE', p.grantor_name, p.grantee, 4
                      FROM pg_catalog.pg_class c
                      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                     CROSS JOIN LATERAL pg_standin.acl_privileges(c.relacl, c.relowner, true) AS p
                     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
                       AND pg_standin.is_listed_schema(n.oid, n.nspname)
                    UNION ALL
                    SELECT n.nspname::text, f.proname::text, CASE WHEN f.prokind = 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END,
                           p.privilege_type, p.identity_id, p.identity_name, p.identity_type,
                           CASE WHEN f.prokind = 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END, p.grantor_name, p.grantee, 5
                      FROM pg_catalog.pg_proc f
                      JOIN pg_catalog.pg_namespace n ON n.oid = f.pronamespace
                     CROSS JOIN LATERAL pg_standin.acl_privileges(f.proacl, f.proowner, false) AS p
                     WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND pg_standin.is_listed_schema(n.oid, n.nspname)
                    UNION ALL
                    SELECT NULL, l.lanname::text, 'LANGUAGE', p.privilege_type, p.identity_id, p.identity_name, p.identity_type,
                           'LANGUAGE', p.grantor_name, p.grantee, 6
                      FROM pg_catalog.pg_language l
                     CROSS JOIN LATERAL pg_standin.acl_privileges(l.lanacl, l.lanowner, false) AS p
                    UNION ALL
                    SELECT NULL, s.datashare_name, 'DATASHARE', s.privilege_type, s.identity_id, s.identity_name, s.identity_type,
                           'DATASHARE', pg_standin.shown_role_name(o.share_owner::oid), s.identity_id::oid, 7
                      FROM pg_catalog.svv_datashare_privileges s
                      LEFT JOIN pg_catalog.svv_datashares o ON o.share_name = s.datashare_name
                )
                SELECT wanted_database::varchar, g.schema_name::varchar, g.object_name::varchar, g.object_type::varchar,
                       g.privilege_type::varchar, g.identity_id, g.identity_name::varchar, g.identity_type::varchar,
                       g.privilege_scope::varchar, g.grantor_name::varchar
                  FROM grants g
                 WHERE g.grantee = target_id
                 ORDER BY g.kind_rank, g.schema_name, g.object_name, g.privilege_scope, pg_standin.privilege_rank(g.privilege_type)
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW GRANTS', found_rows, row_limit);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW_COLUMN_GRANTS.html (SHOW COLUMN GRANTS ON TABLE … [FOR {user
    -- | ROLE role | PUBLIC}] [LIMIT …])
    CREATE OR REPLACE FUNCTION pg_standin.show_column_grants(database_name text, schema_name text, table_name text, principal_kind text,
                                                            principal_name text, row_limit integer)
        RETURNS SETOF pg_standin.show_column_grants_row
        LANGUAGE plpgsql STABLE
        AS $f$
        #variable_conflict use_column
        DECLARE
            wanted_database text := pg_standin.show_database(database_name);
            wanted_table oid := pg_standin.show_relation_id(schema_name, table_name);
            wanted_principal_kind text := principal_kind;
            wanted_principal_name text := principal_name;
            wanted_rows integer := pg_standin.show_limit(row_limit);
            found_rows bigint;
        BEGIN
            IF wanted_table IS NULL THEN
                RAISE EXCEPTION 'relation "%" does not exist', concat_ws('.', schema_name, table_name) USING ERRCODE = '42P01';
            END IF;
            PERFORM pg_standin.show_principal_check(wanted_principal_kind, wanted_principal_name);
            RETURN QUERY
                SELECT wanted_database::varchar, n.nspname::varchar, c.relname::varchar, a.attname::varchar, 'COLUMN'::varchar,
                       p.privilege_type::varchar, p.identity_id, p.identity_name::varchar, p.identity_type::varchar, p.admin_option,
                       'COLUMN'::varchar, p.grantor_name::varchar
                  FROM pg_catalog.pg_class c
                  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                  JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                 CROSS JOIN LATERAL pg_standin.acl_privileges(a.attacl, c.relowner, false) AS p
                 WHERE c.oid = wanted_table
                   AND pg_standin.show_grant_visible(p.grantee)
                   AND pg_standin.show_principal_matches(p.grantee, wanted_principal_kind, wanted_principal_name)
                 ORDER BY a.attnum, p.identity_name, pg_standin.privilege_rank(p.privilege_type)
                 LIMIT wanted_rows;
            GET DIAGNOSTICS found_rows = ROW_COUNT;
            PERFORM pg_standin.show_rows_check('SHOW COLUMN GRANTS', found_rows, row_limit);
        END
        $f$;
    """#)
}
