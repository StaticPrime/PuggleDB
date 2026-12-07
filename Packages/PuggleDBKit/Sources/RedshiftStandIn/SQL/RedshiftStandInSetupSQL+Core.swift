extension RedshiftStandInSetupSQL {
    /// The hidden `pg_standin` schema: its tables, the helpers every view uses (who's a superuser, who may see every
    /// row, a role's and a database's Redshift settings), and the event triggers that keep the tables in step with the
    /// catalog.
    ///
    /// Cluster-wide facts live in role and database settings (`pg_db_role_setting` is shared by every database), all
    /// named `pg_standin.<name>`:
    /// - on a role: `principal` (`group` or `role`; a login role is a user), `syslog_access`, `session_timeout`
    ///   (seconds), `external_id`, `system_privileges` (a comma-separated list), `system_role`;
    /// - on a database (with no role): `isolation` (`serializable` or `snapshot`), `collation`, `database_type`;
    /// - on the role `rdsdb`: `build`, `backend_superuser` and `identity_providers` (a JSON array).
    /// Per-database facts live in the schema's tables, keyed by the catalog's OIDs.
    static let core = Part(name: "core", sql: #"""
    CREATE SCHEMA IF NOT EXISTS pg_standin;
    GRANT USAGE ON SCHEMA pg_standin TO PUBLIC;
    -- https://docs.aws.amazon.com/redshift/latest/dg/r_Privileges.html: by default all users have CREATE and USAGE on
    -- the public schema.
    GRANT USAGE, CREATE ON SCHEMA public TO PUBLIC;

    -- MARK: Tables

    -- A table's distribution style and key, sort key and the other CREATE TABLE attributes PostgreSQL has no place for.
    -- A table with no row has the defaults: DISTSTYLE AUTO (ALL while small), SORTKEY AUTO, ENCODE AUTO, BACKUP YES.
    CREATE TABLE IF NOT EXISTS pg_standin.table_attributes (
        reloid oid PRIMARY KEY,
        diststyle text NOT NULL DEFAULT 'AUTO',
        effective_diststyle text NOT NULL DEFAULT 'ALL',
        distkey smallint,
        sortkey_style text NOT NULL DEFAULT 'AUTO',
        sortkey smallint[] NOT NULL DEFAULT '{}',
        backup boolean NOT NULL DEFAULT true,
        encode_auto boolean NOT NULL DEFAULT true,
        created_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
        altered_at timestamp,
        modified_at timestamp
    );
    -- A column's ENCODE, when it was given or changed; other columns have their type's default encoding.
    CREATE TABLE IF NOT EXISTS pg_standin.column_attributes (
        reloid oid NOT NULL,
        attnum smallint NOT NULL,
        encoding text NOT NULL,
        PRIMARY KEY (reloid, attnum)
    );
    -- Late-binding views and materialized views.
    CREATE TABLE IF NOT EXISTS pg_standin.view_attributes (
        reloid oid PRIMARY KEY,
        late_binding boolean NOT NULL DEFAULT false,
        auto_refresh boolean NOT NULL DEFAULT false,
        backup boolean NOT NULL DEFAULT true,
        diststyle text,
        distkey text,
        sortkey text[],
        created_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
        refreshed_at timestamp
    );
    -- The attributes are public, as PG_CLASS_INFO and PG_TABLE_DEF show them to every user; only the stand-in writes them.
    GRANT SELECT ON pg_standin.table_attributes, pg_standin.column_attributes, pg_standin.view_attributes TO PUBLIC;
    -- Datashares this database produces (https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_DATASHARE.html).
    CREATE TABLE IF NOT EXISTS pg_standin.datashares (
        share_name text PRIMARY KEY,
        share_id integer NOT NULL,
        share_owner oid NOT NULL,
        publicly_accessible boolean NOT NULL DEFAULT false,
        managed_by text,
        created_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC')
    );
    CREATE TABLE IF NOT EXISTS pg_standin.datashare_objects (
        share_name text NOT NULL,
        object_type text NOT NULL,
        object_name text NOT NULL,
        include_new boolean,
        added_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
        PRIMARY KEY (share_name, object_type, object_name)
    );
    CREATE TABLE IF NOT EXISTS pg_standin.datashare_consumers (
        share_name text NOT NULL,
        consumer_account text NOT NULL DEFAULT '',
        consumer_namespace text NOT NULL DEFAULT '',
        consumer_region text NOT NULL DEFAULT '',
        granted_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
        PRIMARY KEY (share_name, consumer_account, consumer_namespace, consumer_region)
    );
    -- External schemas: each is an empty PostgreSQL schema plus this row
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_EXTERNAL_SCHEMA.html).
    CREATE TABLE IF NOT EXISTS pg_standin.external_schemas (
        schema_oid oid PRIMARY KEY,
        source text NOT NULL,
        external_database text NOT NULL DEFAULT '',
        options jsonb NOT NULL DEFAULT '{}',
        created_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC')
    );
    -- External tables' definitions; their data stays outside, which the stand-in doesn't read.
    CREATE TABLE IF NOT EXISTS pg_standin.external_tables (
        schema_oid oid NOT NULL,
        table_name text NOT NULL,
        columns jsonb NOT NULL DEFAULT '[]',
        partition_columns jsonb NOT NULL DEFAULT '[]',
        location text NOT NULL DEFAULT '',
        input_format text NOT NULL DEFAULT '',
        output_format text NOT NULL DEFAULT '',
        serialization_lib text NOT NULL DEFAULT '',
        parameters jsonb NOT NULL DEFAULT '{}',
        created_at timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC'),
        PRIMARY KEY (schema_oid, table_name)
    );
    -- What the sharing area keeps (RedshiftStandInSetupSQL+Sharing.swift): the namespace that made a datashare, the
    -- database a consumer made from it, and an external table's SERDEPROPERTIES and partitions
    -- ([{"values": [...], "location", "input_format", "output_format", "serialization_lib", "serde_parameters", "parameters"}]).
    ALTER TABLE pg_standin.datashares ADD COLUMN IF NOT EXISTS producer_namespace text;
    ALTER TABLE pg_standin.datashare_consumers ADD COLUMN IF NOT EXISTS consumer_database text;
    ALTER TABLE pg_standin.external_tables ADD COLUMN IF NOT EXISTS serde_parameters jsonb NOT NULL DEFAULT '{}';
    ALTER TABLE pg_standin.external_tables ADD COLUMN IF NOT EXISTS partitions jsonb NOT NULL DEFAULT '[]';
    -- The stand-in's query log, written by the front (`RedshiftStandInSetupSQL.queryLogSQL`). Every database's copy
    -- holds the queries of all databases, as Redshift's system views are cluster-wide. label is the session's query
    -- group; query_type, when the front knows it, wins over the one read from the text; service_class is the WLM queue
    -- the query was given when the log first took it (pg_standin.put_queries). statement_kind, logged_text and
    -- text_query_type are what the setup's functions read from query_text (pg_standin.sys_statement_kind,
    -- pg_standin.sys_logged_text and pg_standin.query_type), kept with the row when the log takes it and made again when
    -- a different setup installs, so the views don't call the functions for every row they read.
    CREATE TABLE IF NOT EXISTS pg_standin.query_log (
        query_id bigint PRIMARY KEY,
        session_id integer NOT NULL,
        user_name text NOT NULL,
        database_name text NOT NULL,
        query_text text NOT NULL,
        deployment text NOT NULL,
        start_time timestamp NOT NULL,
        end_time timestamp,
        status text NOT NULL,
        returned_rows bigint,
        error_message text,
        label text,
        query_type text,
        service_class integer,
        statement_kind text,
        logged_text text,
        text_query_type text
    );
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS label text;
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS query_type text;
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS service_class integer;
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS statement_kind text;
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS logged_text text;
    ALTER TABLE pg_standin.query_log ADD COLUMN IF NOT EXISTS text_query_type text;
    -- Loads and their errors (COPY), when the stand-in runs one.
    CREATE TABLE IF NOT EXISTS pg_standin.load_history (
        query_id bigint PRIMARY KEY,
        session_id integer NOT NULL,
        user_name text NOT NULL,
        database_name text NOT NULL,
        table_oid oid,
        table_name text NOT NULL,
        data_source text NOT NULL DEFAULT '',
        file_format text NOT NULL DEFAULT 'Text',
        status text NOT NULL,
        loaded_rows bigint NOT NULL DEFAULT 0,
        loaded_bytes bigint NOT NULL DEFAULT 0,
        source_file_count integer NOT NULL DEFAULT 0,
        error_count integer NOT NULL DEFAULT 0,
        start_time timestamp NOT NULL,
        end_time timestamp
    );
    CREATE TABLE IF NOT EXISTS pg_standin.load_errors (
        query_id bigint NOT NULL,
        session_id integer NOT NULL,
        user_name text NOT NULL,
        table_oid oid,
        table_name text NOT NULL,
        file_name text NOT NULL DEFAULT '',
        line_number bigint NOT NULL DEFAULT 0,
        column_name text NOT NULL DEFAULT '',
        column_type text NOT NULL DEFAULT '',
        column_length text NOT NULL DEFAULT '',
        position integer NOT NULL DEFAULT 0,
        raw_line text NOT NULL DEFAULT '',
        raw_field_value text NOT NULL DEFAULT '',
        error_code integer NOT NULL,
        error_message text NOT NULL,
        start_time timestamp NOT NULL DEFAULT (statement_timestamp() AT TIME ZONE 'UTC')
    );
    -- Redshift's scoped grants (FOR TABLES IN SCHEMA …), which PostgreSQL has no form of, and the default privileges
    -- PostgreSQL doesn't keep for groups' and roles' scopes.
    CREATE TABLE IF NOT EXISTS pg_standin.scoped_privileges (
        scope text NOT NULL,
        schema_name text NOT NULL DEFAULT '',
        object_type text NOT NULL,
        privilege text NOT NULL,
        grantee oid NOT NULL,
        admin_option boolean NOT NULL DEFAULT false,
        PRIMARY KEY (scope, schema_name, object_type, privilege, grantee)
    );

    -- MARK: Helpers

    -- Now, in UTC, as Redshift's system views keep times.
    CREATE OR REPLACE FUNCTION pg_standin.now_utc() RETURNS timestamp
        LANGUAGE sql STABLE PARALLEL SAFE
        AS $f$ SELECT statement_timestamp() AT TIME ZONE 'UTC' $f$;

    -- A role's Redshift setting (pg_standin.<name>), or NULL.
    CREATE OR REPLACE FUNCTION pg_standin.role_setting(role_id oid, setting_name text) RETURNS text
        LANGUAGE sql STABLE STRICT SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT substr(entry, length(setting_name) + 13)
              FROM pg_db_role_setting s, unnest(s.setconfig) AS entry
             WHERE s.setrole = role_id AND s.setdatabase = 0
               AND starts_with(entry, 'pg_standin.' || setting_name || '=')
             LIMIT 1
        $f$;

    -- A database's Redshift setting (pg_standin.<name>), or NULL.
    CREATE OR REPLACE FUNCTION pg_standin.database_setting(database_id oid, setting_name text) RETURNS text
        LANGUAGE sql STABLE STRICT SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT substr(entry, length(setting_name) + 13)
              FROM pg_db_role_setting s, unnest(s.setconfig) AS entry
             WHERE s.setdatabase = database_id AND s.setrole = 0
               AND starts_with(entry, 'pg_standin.' || setting_name || '=')
             LIMIT 1
        $f$;

    -- Sets or (with NULL) clears a role's Redshift setting.
    CREATE OR REPLACE FUNCTION pg_standin.set_role_setting(role_name text, setting_name text, setting_value text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        BEGIN
            IF setting_name !~ '^[a-z_]+$' THEN
                RAISE EXCEPTION 'invalid setting name %', setting_name;
            END IF;
            IF setting_value IS NULL THEN
                EXECUTE format('ALTER ROLE %I RESET pg_standin.%I', role_name, setting_name);
            ELSE
                EXECUTE format('ALTER ROLE %I SET pg_standin.%I = %L', role_name, setting_name, setting_value);
            END IF;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.set_role_setting(text, text, text) FROM PUBLIC;

    -- Sets or (with NULL) clears a database's Redshift setting.
    CREATE OR REPLACE FUNCTION pg_standin.set_database_setting(database_name text, setting_name text, setting_value text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        BEGIN
            IF setting_name !~ '^[a-z_]+$' THEN
                RAISE EXCEPTION 'invalid setting name %', setting_name;
            END IF;
            IF setting_value IS NULL THEN
                EXECUTE format('ALTER DATABASE %I RESET pg_standin.%I', database_name, setting_name);
            ELSE
                EXECUTE format('ALTER DATABASE %I SET pg_standin.%I = %L', database_name, setting_name, setting_value);
            END IF;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.set_database_setting(text, text, text) FROM PUBLIC;

    -- A cluster-wide setting, kept on the role rdsdb.
    CREATE OR REPLACE FUNCTION pg_standin.cluster_setting(setting_name text) RETURNS text
        LANGUAGE sql STABLE STRICT
        AS $f$ SELECT pg_standin.role_setting((SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb'), setting_name) $f$;

    -- Whether the user is a superuser (CREATEUSER).
    CREATE OR REPLACE FUNCTION pg_standin.is_superuser(role_name text) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$ SELECT coalesce((SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = role_name), false) $f$;

    -- What a role is to Redshift: 'user', 'group' or 'role'.
    CREATE OR REPLACE FUNCTION pg_standin.principal_kind(role_id oid) RETURNS text
        LANGUAGE sql STABLE STRICT
        AS $f$
            SELECT coalesce(pg_standin.role_setting(r.oid, 'principal'), CASE WHEN r.rolcanlogin THEN 'user' ELSE 'role' END)
              FROM pg_catalog.pg_roles r WHERE r.oid = role_id
        $f$;

    -- Whether a role is the server's own rather than Redshift's: PostgreSQL's built-in roles, and the superuser the
    -- stand-in sets the server up as. They're left out of Redshift's views of users, groups and roles.
    CREATE OR REPLACE FUNCTION pg_standin.is_hidden_role(role_name text) RETURNS boolean
        LANGUAGE sql STABLE STRICT
        AS $f$
            SELECT starts_with(role_name, 'pg_')
                OR role_name = coalesce(pg_standin.cluster_setting('backend_superuser'), 'postgres')
        $f$;

    -- Whether the user holds a system privilege (https://docs.aws.amazon.com/redshift/latest/dg/r_roles-default.html):
    -- superusers hold them all; others through the roles granted to them.
    CREATE OR REPLACE FUNCTION pg_standin.has_system_privilege(role_name text, privilege text) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_standin.is_superuser(role_name)
                OR EXISTS (SELECT FROM pg_catalog.pg_roles u, pg_catalog.pg_roles r
                            WHERE u.rolname = role_name AND r.oid <> u.oid
                              AND pg_catalog.pg_has_role(u.oid, r.oid, 'MEMBER')
                              AND upper(privilege) = ANY (string_to_array(pg_standin.role_setting(r.oid, 'system_privileges'), ',')))
        $f$;

    -- Whether the user sees every row of a system view, by the view's class: 'superuser' views show their rows to
    -- superusers (and ACCESS SYSTEM TABLE); 'user' views show everyone's rows to superusers, users with SYSLOG ACCESS
    -- UNRESTRICTED and ACCESS SYSTEM TABLE, and others their own.
    CREATE OR REPLACE FUNCTION pg_standin.sees_all_rows(role_name text, visibility text) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_standin.is_superuser(role_name)
                OR pg_standin.has_system_privilege(role_name, 'ACCESS SYSTEM TABLE')
                OR (visibility = 'user' AND coalesce((SELECT pg_standin.role_setting(oid, 'syslog_access') FROM pg_catalog.pg_roles
                                                       WHERE rolname = role_name), 'restricted') = 'unrestricted')
        $f$;

    -- A Redshift user's settings, read by the front at sign-in: no row for a role that isn't there.
    CREATE OR REPLACE FUNCTION pg_standin.user_settings(role_name text)
        RETURNS TABLE (session_timeout integer, syslog_access text, external_id text, valid_until timestamptz,
                       connection_limit integer, is_superuser boolean)
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT pg_standin.role_setting(r.oid, 'session_timeout')::integer,
                   coalesce(pg_standin.role_setting(r.oid, 'syslog_access'), 'restricted'),
                   pg_standin.role_setting(r.oid, 'external_id'),
                   r.rolvaliduntil,
                   r.rolconnlimit,
                   r.rolsuper
              FROM pg_authid r
             WHERE r.rolname = role_name
        $f$;

    -- The encoding a column gets when CREATE TABLE gives none
    -- (https://docs.aws.amazon.com/redshift/latest/dg/c_Compression_encodings.html): RAW for sort-key columns, temporary
    -- tables, BOOLEAN, REAL, DOUBLE PRECISION, GEOMETRY and GEOGRAPHY; AZ64 for integers, DECIMAL and the date and time
    -- types; LZO for CHAR, VARCHAR and VARBYTE; ZSTD for SUPER.
    CREATE OR REPLACE FUNCTION pg_standin.default_encoding(type_name text, in_sort_key boolean, is_temporary boolean) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT CASE
                WHEN in_sort_key OR is_temporary THEN 'raw'
                WHEN type_name IN ('smallint', 'integer', 'bigint', 'numeric', 'date', 'time without time zone',
                                   'time with time zone', 'timestamp without time zone', 'timestamp with time zone') THEN 'az64'
                WHEN type_name IN ('character', 'character varying', 'varbyte', 'text', 'bpchar') THEN 'lzo'
                WHEN type_name = 'super' THEN 'zstd'
                ELSE 'raw'
            END
        $f$;

    -- A table's attributes, with the defaults for one that has no row.
    CREATE OR REPLACE FUNCTION pg_standin.attributes_of(table_id oid) RETURNS pg_standin.table_attributes
        LANGUAGE sql STABLE
        AS $f$
            SELECT coalesce((SELECT a FROM pg_standin.table_attributes a WHERE a.reloid = table_id),
                            ROW(table_id, 'AUTO', 'ALL', NULL, 'AUTO', '{}', true, true,
                                pg_standin.now_utc(), NULL, NULL)::pg_standin.table_attributes)
        $f$;

    -- A column's encoding: the one given, or its type's default.
    CREATE OR REPLACE FUNCTION pg_standin.column_encoding(table_id oid, column_number smallint) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT coalesce(
                (SELECT encoding FROM pg_standin.column_attributes WHERE reloid = table_id AND attnum = column_number),
                (SELECT pg_standin.default_encoding(format_type(a.atttypid, NULL),
                                                    column_number = ANY ((pg_standin.attributes_of(table_id)).sortkey),
                                                    c.relpersistence = 't')
                   FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
                  WHERE a.attrelid = table_id AND a.attnum = column_number))
        $f$;

    -- A column's place in the sort key as Redshift reports it: its position for a compound key, alternating in sign
    -- for an interleaved one (-1, 2, -3…, as PG_TABLE_DEF's example shows), 0 when it's not in the key.
    CREATE OR REPLACE FUNCTION pg_standin.sortkey_position(table_id oid, column_number smallint) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT coalesce((SELECT CASE WHEN a.sortkey_style = 'INTERLEAVED' AND k.position % 2 = 1 THEN -k.position::integer
                                         ELSE k.position::integer END
                               FROM pg_standin.attributes_of(table_id) a,
                                    unnest(a.sortkey) WITH ORDINALITY AS k(attnum, position)
                              WHERE k.attnum = column_number), 0)
        $f$;

    -- A table's distribution style as SVV_TABLE_INFO and SHOW TABLES write it: EVEN, KEY(col), ALL, AUTO(ALL),
    -- AUTO(EVEN) or AUTO(KEY(col)).
    CREATE OR REPLACE FUNCTION pg_standin.diststyle_text(table_id oid) RETURNS text
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE
                WHEN a.diststyle = 'KEY' THEN 'KEY(' || coalesce(k.attname::text, '') || ')'
                WHEN a.diststyle = 'AUTO' AND a.effective_diststyle = 'KEY' THEN 'AUTO(KEY(' || coalesce(k.attname::text, '') || '))'
                WHEN a.diststyle = 'AUTO' THEN 'AUTO(' || a.effective_diststyle || ')'
                ELSE a.diststyle
            END
              FROM pg_standin.attributes_of(table_id) a
              LEFT JOIN pg_catalog.pg_attribute k ON k.attrelid = table_id AND k.attnum = a.distkey
        $f$;

    -- pg_class's reldiststyle on Redshift: 0 EVEN, 1 KEY, 8 ALL, 9 AUTO; and PG_CLASS_INFO's releffectivediststyle:
    -- 0 EVEN, 1 KEY, 8 ALL, 10 AUTO(ALL), 11 AUTO(EVEN), 12 AUTO(KEY).
    CREATE OR REPLACE FUNCTION pg_standin.diststyle_code(table_id oid, effective boolean) RETURNS integer
        LANGUAGE sql STABLE
        AS $f$
            SELECT CASE a.diststyle
                WHEN 'EVEN' THEN 0 WHEN 'KEY' THEN 1 WHEN 'ALL' THEN 8
                ELSE CASE WHEN NOT effective THEN 9
                          WHEN a.effective_diststyle = 'EVEN' THEN 11
                          WHEN a.effective_diststyle = 'KEY' THEN 12
                          ELSE 10 END
            END
              FROM pg_standin.attributes_of(table_id) a
        $f$;

    -- The kind of statement a query-log row holds, as SYS_QUERY_HISTORY's query_type says it. (Every session reads
    -- '…' strings with backslash escapes, so patterns with backslashes are written E'…', doubled.)
    CREATE OR REPLACE FUNCTION pg_standin.query_type(query_text text) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            WITH words AS (
                SELECT upper(coalesce(substring(regexp_replace(query_text, E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*', '')
                                                from E'^[A-Za-z]+(?: +[A-Za-z]+)?(?: +[A-Za-z]+)?'), '')) AS lead,
                       upper(query_text) AS whole
            )
            SELECT CASE
                WHEN lead ~ E'^SELECT\\M' AND whole ~ E'\\mINTO\\M' THEN 'CTAS'
                WHEN lead ~ E'^(SELECT|WITH|SHOW|EXPLAIN|FETCH|VALUES)\\M' THEN 'SELECT'
                WHEN lead ~ E'^INSERT\\M' THEN 'INSERT'
                WHEN lead ~ E'^(UPDATE|MERGE)\\M' THEN 'UPDATE'
                WHEN lead ~ E'^DELETE\\M' THEN 'DELETE'
                WHEN lead ~ E'^COPY\\M' THEN 'COPY'
                WHEN lead ~ E'^UNLOAD\\M' THEN 'UNLOAD'
                WHEN lead ~ E'^CREATE( +TEMP| +TEMPORARY| +LOCAL)? +TABLE\\M' AND whole ~ E'\\mAS\\s*(\\(\\s*)?(SELECT|WITH)\\M' THEN 'CTAS'
                WHEN lead ~ E'^(CREATE|ALTER|DROP|TRUNCATE|GRANT|REVOKE|COMMENT)\\M' THEN 'DDL'
                WHEN lead ~ E'^(SET|RESET|BEGIN|START|COMMIT|END|ROLLBACK|ABORT|VACUUM|ANALYZE|LOCK|CANCEL|CALL|DEALLOCATE|PREPARE|EXECUTE|DECLARE|CLOSE)\\M' THEN 'UTILITY'
                ELSE 'OTHER'
            END
              FROM words
        $f$;

    -- Writes the front's query log into this database (RedshiftStandInSetupSQL.queryLogSQL). A query is given its WLM
    -- queue when the log first takes it, and keeps it when the front writes it again: the superuser queue, service
    -- class 5 (https://docs.aws.amazon.com/redshift/latest/dg/cm-c-wlm-system-tables-and-views.html), for a superuser's
    -- query in the superuser query group, as cm-c-defining-query-queues.html has it ("a user must be logged in as a
    -- superuser, and must run the query using the predefined superuser query group"); automatic WLM's default queue,
    -- service class 100, for every other query. The columns read from a query's text are worked out here, once.
    CREATE OR REPLACE FUNCTION pg_standin.put_queries(records text, replace_all boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            changed bigint;
        BEGIN
            IF replace_all THEN
                DELETE FROM pg_standin.query_log;
            END IF;
            INSERT INTO pg_standin.query_log AS q (query_id, session_id, user_name, database_name, query_text, deployment,
                                                   start_time, end_time, status, returned_rows, error_message, label, query_type,
                                                   service_class, statement_kind, logged_text, text_query_type)
            SELECT r.id, r.session, r."user", r.database, r.text, r.deployment,
                   to_timestamp(r.started) AT TIME ZONE 'UTC', to_timestamp(r.ended) AT TIME ZONE 'UTC',
                   r.status, r.rows, r.error, r.label, r.type,
                   CASE WHEN r.label = 'superuser' AND pg_standin.is_superuser(r."user") THEN 5 ELSE 100 END,
                   pg_standin.sys_statement_kind(r.text), pg_standin.sys_logged_text(r.text), pg_standin.query_type(r.text)
              FROM json_to_recordset(records::json) AS r(id bigint, session integer, "user" text, database text, text text,
                                                         deployment text, started double precision, ended double precision,
                                                         status text, rows bigint, error text, label text, type text)
            ON CONFLICT (query_id) DO UPDATE
               SET session_id = excluded.session_id, user_name = excluded.user_name, database_name = excluded.database_name,
                   query_text = excluded.query_text, deployment = excluded.deployment, start_time = excluded.start_time,
                   end_time = excluded.end_time, status = excluded.status, returned_rows = excluded.returned_rows,
                   error_message = excluded.error_message, label = excluded.label, query_type = excluded.query_type,
                   service_class = coalesce(q.service_class, excluded.service_class), statement_kind = excluded.statement_kind,
                   logged_text = excluded.logged_text, text_query_type = excluded.text_query_type;
            -- Without statistics the planner takes a log just filled for one row, and a join of two of its views for a
            -- loop that reads the whole log once for each row; so the log is analyzed when a push brings in many rows, or
            -- when it never was.
            GET DIAGNOSTICS changed = ROW_COUNT;
            IF changed > 0 AND (replace_all OR changed >= 500
                                OR NOT EXISTS (SELECT FROM pg_stats s WHERE s.schemaname = 'pg_standin' AND s.tablename = 'query_log')) THEN
                ANALYZE pg_standin.query_log;
            END IF;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.put_queries(text, boolean) FROM PUBLIC;

    -- MARK: Event triggers

    -- https://docs.aws.amazon.com/redshift/latest/dg/t_Defining_constraints.html: Redshift doesn't enforce primary key,
    -- unique or foreign key constraints; they only inform the planner, and rows that break them go in. A table's
    -- primary key and unique constraints keep their indexes, marked not unique, and every foreign key the table has or
    -- is referenced by keeps its triggers, disabled, and counts as validated. Idempotent: what's already informational
    -- isn't written again. A table's cached description doesn't follow its triggers' and keys' rows, so a change also
    -- touches the table's own row, which makes every session read it again.
    CREATE OR REPLACE FUNCTION pg_standin.make_keys_informational(table_id regclass) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET allow_system_table_mods = on
        AS $f$
        BEGIN
            WITH keys AS (
                UPDATE pg_index i SET indisunique = false
                  FROM pg_constraint k
                 WHERE k.conrelid = table_id AND k.contype IN ('p', 'u') AND i.indexrelid = k.conindid AND i.indisunique
                RETURNING i.indrelid AS relation_id
            ), triggers AS (
                UPDATE pg_trigger t SET tgenabled = 'D'
                  FROM pg_constraint k
                 WHERE k.contype = 'f' AND (k.conrelid = table_id OR k.confrelid = table_id) AND t.tgconstraint = k.oid
                   AND t.tgenabled <> 'D'
                RETURNING t.tgrelid AS relation_id
            ), validated AS (
                UPDATE pg_constraint k SET convalidated = true
                 WHERE k.contype = 'f' AND k.conrelid = table_id AND NOT k.convalidated
                RETURNING k.conrelid AS relation_id
            )
            UPDATE pg_class c SET relhastriggers = c.relhastriggers
             WHERE c.oid IN (SELECT relation_id FROM keys UNION SELECT relation_id FROM triggers UNION SELECT relation_id FROM validated);
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.make_keys_informational(regclass) FROM PUBLIC;

    -- Every table, materialized view and view made gets its row (so its creation time is kept); ALTER TABLE stamps
    -- the change. A table made or altered gets informational keys. A schema made notes its transaction, for
    -- set_schema_quota. The layout the rewriter set for the statement (pg_standin.pending_layout) goes to the table it
    -- names (apply_pending_layout), and is cleared whatever the statement made, so it never reaches a later one. It's
    -- cleared for the session, not just the transaction, so the clearing holds whatever this function's own SET clause
    -- restores when it returns.
    CREATE OR REPLACE FUNCTION pg_standin.on_ddl_command_end() RETURNS event_trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            command record;
            pending jsonb := nullif(current_setting('pg_standin.pending_layout', true), '')::jsonb;
        BEGIN
            IF pending IS NOT NULL THEN
                PERFORM set_config('pg_standin.pending_layout', '', false);
            END IF;
            FOR command IN SELECT * FROM pg_event_trigger_ddl_commands()
                            WHERE schema_name IS DISTINCT FROM 'pg_standin' AND schema_name IS DISTINCT FROM 'pg_catalog' LOOP
                IF command.object_type IN ('table', 'materialized view')
                   AND command.command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO', 'CREATE MATERIALIZED VIEW') THEN
                    INSERT INTO pg_standin.table_attributes (reloid) VALUES (command.objid) ON CONFLICT (reloid) DO NOTHING;
                    IF command.object_type = 'materialized view' THEN
                        INSERT INTO pg_standin.view_attributes (reloid) VALUES (command.objid) ON CONFLICT (reloid) DO NOTHING;
                    END IF;
                ELSIF command.object_type = 'view' AND command.command_tag = 'CREATE VIEW' THEN
                    INSERT INTO pg_standin.view_attributes (reloid) VALUES (command.objid) ON CONFLICT (reloid) DO NOTHING;
                ELSIF command.object_type IN ('table', 'table column') AND command.command_tag = 'ALTER TABLE' THEN
                    UPDATE pg_standin.table_attributes SET altered_at = pg_standin.now_utc() WHERE reloid = command.objid;
                ELSIF command.object_type = 'schema' AND command.command_tag = 'CREATE SCHEMA' THEN
                    INSERT INTO pg_standin.schemas_made (schema_id, made_in) VALUES (command.objid, pg_current_xact_id())
                    ON CONFLICT (schema_id) DO UPDATE SET made_in = excluded.made_in;
                END IF;
                IF command.object_type IN ('table', 'table column') AND command.command_tag IN ('CREATE TABLE', 'ALTER TABLE') THEN
                    PERFORM pg_standin.make_keys_informational(command.objid);
                END IF;
                IF pending IS NOT NULL AND command.object_type IN ('table', 'table column')
                   AND command.command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO', 'ALTER TABLE') THEN
                    IF pg_standin.apply_pending_layout(command.objid, pending, command.command_tag = 'ALTER TABLE') THEN
                        pending := NULL;
                    END IF;
                END IF;
            END LOOP;
        END
        $f$;

    -- What goes with a dropped table, view or column. Redshift's DROP COLUMN refuses a table's distribution key, its
    -- sort key's columns and its last column, which the rewriter checks before the ALTER; a column dropped at the server
    -- otherwise leaves the keys without it: a table whose distribution key goes is AUTO again, and one whose last sort
    -- key column goes has none.
    CREATE OR REPLACE FUNCTION pg_standin.on_sql_drop() RETURNS event_trigger
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            dropped record;
        BEGIN
            FOR dropped IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP
                IF dropped.object_type IN ('table', 'view', 'materialized view') THEN
                    DELETE FROM pg_standin.table_attributes WHERE reloid = dropped.objid;
                    DELETE FROM pg_standin.column_attributes WHERE reloid = dropped.objid;
                    DELETE FROM pg_standin.view_attributes WHERE reloid = dropped.objid;
                ELSIF dropped.object_type = 'table column' THEN
                    DELETE FROM pg_standin.column_attributes WHERE reloid = dropped.objid AND attnum = dropped.objsubid;
                    UPDATE pg_standin.table_attributes
                       SET sortkey = array_remove(sortkey, dropped.objsubid::smallint),
                           sortkey_style = CASE WHEN sortkey = ARRAY[dropped.objsubid::smallint] AND sortkey_style IN ('COMPOUND', 'INTERLEAVED')
                                                THEN 'NONE' ELSE sortkey_style END,
                           distkey = CASE WHEN distkey = dropped.objsubid THEN NULL ELSE distkey END,
                           diststyle = CASE WHEN distkey = dropped.objsubid THEN 'AUTO' ELSE diststyle END,
                           effective_diststyle = CASE WHEN distkey = dropped.objsubid THEN 'ALL' ELSE effective_diststyle END
                     WHERE reloid = dropped.objid;
                ELSIF dropped.object_type = 'schema' THEN
                    DELETE FROM pg_standin.external_schemas WHERE schema_oid = dropped.objid;
                    DELETE FROM pg_standin.external_tables WHERE schema_oid = dropped.objid;
                    DELETE FROM pg_standin.schema_quotas WHERE schema_id = dropped.objid;
                    DELETE FROM pg_standin.schemas_made WHERE schema_id = dropped.objid;
                END IF;
            END LOOP;
        END
        $f$;

    DROP EVENT TRIGGER IF EXISTS pg_standin_ddl_command_end;
    CREATE EVENT TRIGGER pg_standin_ddl_command_end ON ddl_command_end EXECUTE FUNCTION pg_standin.on_ddl_command_end();
    DROP EVENT TRIGGER IF EXISTS pg_standin_sql_drop;
    CREATE EVENT TRIGGER pg_standin_sql_drop ON sql_drop EXECUTE FUNCTION pg_standin.on_sql_drop();
    """#)
}
