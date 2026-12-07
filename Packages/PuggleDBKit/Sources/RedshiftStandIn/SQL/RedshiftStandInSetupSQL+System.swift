extension RedshiftStandInSetupSQL {
    /// Redshift's monitoring views (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_system-tables.html), made in
    /// `pg_catalog` with their documented columns, in order, of their documented types:
    /// - the query log's views (SYS_QUERY_HISTORY, SYS_QUERY_TEXT, STL_QUERY, STL_QUERYTEXT, STL_DDLTEXT,
    ///   STL_UTILITYTEXT, SVL_STATEMENTTEXT, SVL_QLOG, STV_RECENTS, STV_INFLIGHT, the WLM query views, the closed
    ///   sessions of SYS_SESSION_HISTORY, SYS_TRANSACTION_HISTORY, SVL_TERMINATE, SYS_UNLOAD_HISTORY), built on
    ///   `pg_standin.query_log`, which the front brings up to date before a statement that reads one. Logged text writes a
    ///   newline as `\n` and a backslash as `\\`; a statement's transaction ID is its query ID; the STL, STV and SVL views
    ///   show the provisioned cluster's statements, the SYS views every deployment's. They read a row's logged text, its
    ///   STL view and the kind read from its text from the row's own columns, which the log keeps, rather than working
    ///   them out for every row they read.
    /// - sessions, transactions and locks, from the backend's own activity;
    /// - automatic WLM's default configuration
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/cm-c-wlm-system-tables-and-views.html);
    /// - table health and storage, in the stand-in's model of Redshift's 1 MB blocks on one slice
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TABLE_INFO.html);
    /// - vacuums and analyzes, from what the stand-in records (`pg_standin.vacuum_log`, which the front writes through
    ///   `pg_standin.record_vacuum` after each VACUUM; `pg_standin.analyze_log` and `pg_standin.compression_log`, which
    ///   `pg_standin.analyze` and `pg_standin.analyze_compression` write), tied to their statements in the query log, and
    ///   from the backend's table statistics for the vacuums and analyzes it didn't record;
    /// - loads and unloads, from `pg_standin.load_history`, `pg_standin.load_files`, `pg_standin.load_errors`,
    ///   `pg_standin.unload_history` and `pg_standin.unload_files` (which the front writes) and the query log.
    /// Views Redshift keeps for superusers show their rows to superusers, users holding ACCESS SYSTEM TABLE and users
    /// granted SELECT on the view; SVV_TRANSACTIONS and STV_DB_ISOLATION_LEVEL show every row to every user; the others
    /// show everyone's rows to superusers and users holding ACCESS SYSTEM TABLE or SYSLOG ACCESS UNRESTRICTED, and each
    /// other user their own. Plan and step views are empty; what the stand-in can't know is a neutral value, said so
    /// beside it.
    static let systemViews = Part(name: "systemViews", sql: #"""
    -- MARK: Helpers

    -- Microseconds from one time to a later one (0 when it isn't later), as the views count durations.
    CREATE OR REPLACE FUNCTION pg_standin.sys_microseconds(started timestamp, ended timestamp) RETURNS bigint
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT greatest(0, round(extract(epoch FROM ended - started) * 1000000))::bigint $f$;

    -- A statement's text as Redshift's logs keep it: a newline is written as the two characters \n, a backslash as \\.
    CREATE OR REPLACE FUNCTION pg_standin.sys_logged_text(query_text text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT replace(replace(query_text, E'\\', E'\\\\'), E'\n', E'\\n') $f$;

    -- A logged text cut into numbered pieces of a view's width (sequence from 0), as STL_QUERYTEXT and SYS_QUERY_TEXT
    -- keep it.
    CREATE OR REPLACE FUNCTION pg_standin.sys_text_pieces(whole text, width integer) RETURNS TABLE (sequence integer, piece text)
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT n - 1, substr(whole, (n - 1) * width + 1, width)
              FROM generate_series(1, greatest(1, (length(whole) + width - 1) / width)) AS n
        $f$;

    -- Which STL view a logged statement goes to: QUERY (STL_QUERY), DDL (STL_DDLTEXT: CREATE, ALTER and DROP of schemas,
    -- tables, views and other objects) or UTILITY (STL_UTILITYTEXT: transactions, SET, SHOW, EXPLAIN, GRANT, REVOKE,
    -- COMMENT, TRUNCATE, VACUUM, ANALYZE, CANCEL, CALL, users and databases).
    CREATE OR REPLACE FUNCTION pg_standin.sys_statement_kind(query_text text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT CASE
                WHEN s.lead ~ E'^(SHOW|EXPLAIN)\\M' THEN 'UTILITY'
                WHEN s.kind IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE', 'COPY', 'UNLOAD', 'CTAS') THEN 'QUERY'
                WHEN s.lead ~ E'^(CREATE|ALTER|DROP)\\s+(DATABASE|USER)\\M' THEN 'UTILITY'
                WHEN s.lead ~ E'^(CREATE|ALTER|DROP)\\M' THEN 'DDL'
                ELSE 'UTILITY'
            END
              FROM (SELECT pg_standin.query_type(query_text) AS kind,
                           upper(coalesce(substring(regexp_replace(query_text, E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*', '')
                                                    from E'^[A-Za-z]+(?:\\s+[A-Za-z]+)?'), '')) AS lead) s
        $f$;

    -- The columns the query log keeps of each row's text (pg_standin.put_queries), worked out again for rows an earlier
    -- setup logged, or logged when these functions answered otherwise, so every view reads what the functions give now.
    UPDATE pg_standin.query_log q
       SET statement_kind = d.statement_kind, logged_text = d.logged_text, text_query_type = d.text_query_type
      FROM (SELECT l.query_id, pg_standin.sys_statement_kind(l.query_text) AS statement_kind,
                   pg_standin.sys_logged_text(l.query_text) AS logged_text, pg_standin.query_type(l.query_text) AS text_query_type
              FROM pg_standin.query_log l) d
     WHERE d.query_id = q.query_id
       AND (q.statement_kind, q.logged_text, q.text_query_type) IS DISTINCT FROM (d.statement_kind, d.logged_text, d.text_query_type);

    -- A query's UUID, made from its ID so that every view gives the same one.
    CREATE OR REPLACE FUNCTION pg_standin.sys_query_uuid(query_id bigint) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT md5('query ' || query_id::text)::uuid::text $f$;

    -- SYS_QUERY_HISTORY's query hashes: of the text as run, or (generic) with its literals taken out, so that the same
    -- statement run with other values hashes alike.
    CREATE OR REPLACE FUNCTION pg_standin.sys_query_hash(query_text text, generic boolean) RETURNS text
        LANGUAGE sql STABLE PARALLEL SAFE
        AS $f$
            SELECT encode(substr(sha256(convert_to(
                       CASE WHEN generic
                            THEN regexp_replace(regexp_replace(query_text, E'''(?:[^'']|'''')*''', '?', 'g'),
                                                E'\\m[0-9]+(?:\\.[0-9]+)?\\M', '?', 'g')
                            ELSE query_text END, 'UTF8')), 1, 30), 'base64')
        $f$;

    -- An UNLOAD statement's destination and the options after it (upper case).
    CREATE OR REPLACE FUNCTION pg_standin.sys_unload_parts(query_text text, OUT location text, OUT options text)
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT replace(s.m[1], '''''', ''''), upper(s.m[2])
              FROM (SELECT regexp_match(regexp_replace(query_text, E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*', ''),
                                        E'(?i)^unload\\s*\\(\\s*''(?:[^''\\\\]|''''|\\\\.)*''\\s*\\)\\s*to\\s*''((?:[^'']|'''')*)''(.*)$') AS m) s
        $f$;

    -- Whether the current user may read a view Redshift keeps for superusers: superusers and users holding ACCESS SYSTEM
    -- TABLE may, and so may a user granted SELECT on the view
    -- (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_system-tables.html). Every user reads the views through
    -- PUBLIC's grant, which doesn't count.
    CREATE OR REPLACE FUNCTION pg_standin.sys_sees_view(view_name text) RETURNS boolean
        LANGUAGE sql STABLE
        AS $f$
            SELECT pg_standin.sees_all_rows(current_user, 'superuser')
                OR EXISTS (SELECT FROM pg_catalog.pg_class c, pg_catalog.aclexplode(c.relacl) AS g
                            WHERE c.relnamespace = 'pg_catalog'::regnamespace AND c.relname = view_name
                              AND g.privilege_type = 'SELECT' AND g.grantee <> 0 AND g.grantee <> c.relowner
                              AND pg_catalog.pg_has_role(current_user, g.grantee, 'MEMBER'))
        $f$;

    -- The client sessions open now, read from the backend's activity view as the setup's owner (other users' details
    -- aren't readable there): process, user, database, when the session and its open transaction began, and that
    -- transaction's ID (its own, or one made from its virtual ID while it has written nothing). The stand-in's own
    -- sessions are left out, and no statement text is returned.
    CREATE OR REPLACE FUNCTION pg_standin.sys_sessions()
        RETURNS TABLE (process integer, user_name text, database_name text, start_time timestamp, transaction_start timestamp,
                       transaction_id bigint, application_name text)
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT a.pid, a.usename::text, a.datname::text, a.backend_start AT TIME ZONE 'UTC', a.xact_start AT TIME ZONE 'UTC',
                   CASE WHEN a.xact_start IS NOT NULL THEN
                       coalesce(a.backend_xid::text::bigint,
                                (SELECT split_part(l.virtualxid, '/', 1)::bigint * 4294967296 + split_part(l.virtualxid, '/', 2)::bigint
                                   FROM pg_locks l
                                  WHERE l.locktype = 'virtualxid' AND l.pid = a.pid AND l.mode = 'ExclusiveLock' AND l.granted
                                  LIMIT 1))
                   END,
                   coalesce(a.application_name, '')
              FROM pg_stat_activity a
             WHERE a.backend_type = 'client backend' AND a.usename IS NOT NULL AND NOT pg_standin.is_hidden_role(a.usename)
        $f$;

    -- A table's size on disk, its data alone and with its indexes and long values, read without waiting for a lock
    -- another session holds (the backend's last page count stands in then, at least a page when it has counted rows).
    CREATE OR REPLACE FUNCTION pg_standin.sys_table_size(table_id oid, OUT main_bytes bigint, OUT total_bytes bigint)
        LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog SET lock_timeout = '50ms'
        AS $f$
        BEGIN
            main_bytes := coalesce(pg_relation_size(table_id), 0);
            total_bytes := coalesce(pg_total_relation_size(table_id), 0);
        EXCEPTION WHEN OTHERS THEN
            SELECT coalesce(max(greatest(c.relpages, CASE WHEN greatest(c.reltuples, s.n_live_tup) > 0 THEN 1 ELSE 0 END)), 0)::bigint * 8192
              INTO main_bytes
              FROM pg_class c LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
             WHERE c.oid = table_id;
            total_bytes := main_bytes;
        END
        $f$;

    -- A table's exact row count, counted as the setup's owner for a session user who may read the table; otherwise, or
    -- when another session's lock or temporary table keeps it from being read now, the backend's latest estimate (its
    -- running count of live rows when the table hasn't been vacuumed or analyzed yet).
    CREATE OR REPLACE FUNCTION pg_standin.sys_row_count(table_id oid) RETURNS bigint
        LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog SET lock_timeout = '50ms'
        AS $f$
        DECLARE
            counted bigint;
        BEGIN
            IF pg_standin.is_superuser(session_user) OR coalesce(has_table_privilege(session_user, table_id, 'SELECT'), false) THEN
                BEGIN
                    EXECUTE format('SELECT count(*) FROM %s', table_id::regclass) INTO counted;
                    RETURN counted;
                EXCEPTION WHEN OTHERS THEN
                    NULL;
                END;
            END IF;
            RETURN (SELECT CASE WHEN c.reltuples >= 0 THEN c.reltuples::bigint ELSE coalesce(s.n_live_tup, 0) END
                      FROM pg_class c LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
                     WHERE c.oid = table_id);
        END
        $f$;

    -- The rows a table holds on disk, deleted ones not yet vacuumed among them
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TABLE_INFO.html, tbl_rows), counted from its pages' line
    -- pointers as the setup's owner: each that holds a row version (live, deleted, updated away, or written by a
    -- transaction still running or rolled back), and each a scan pruned to a dead pointer, which only VACUUM frees. So
    -- a DELETE's rows count from its commit until VACUUM, whatever the backend's statistics have caught up with and
    -- whatever scans have pruned. NULL for a session user who may not read the table, or when another session's lock or
    -- temporary table keeps it from being read now.
    CREATE OR REPLACE FUNCTION pg_standin.sys_row_versions(table_id oid) RETURNS bigint
        LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog SET lock_timeout = '50ms'
        AS $f$
        DECLARE
            page_count bigint;
            versions bigint;
        BEGIN
            IF NOT (pg_standin.is_superuser(session_user) OR coalesce(has_table_privilege(session_user, table_id, 'SELECT'), false)) THEN
                RETURN NULL;
            END IF;
            BEGIN
                page_count := pg_relation_size(table_id::regclass, 'main') / current_setting('block_size')::bigint;
                -- Line pointer flags: 1 holds a row version, 3 is a pruned dead row (0 is unused, 2 redirects).
                SELECT count(*) INTO versions
                  FROM generate_series(0, page_count - 1) AS b(page_number)
                 CROSS JOIN LATERAL pg_standin.heap_page_items(pg_standin.get_raw_page(table_id::regclass::text, 'main', b.page_number)) AS i
                 WHERE i.lp_flags IN (1, 3);
                RETURN versions;
            EXCEPTION WHEN OTHERS THEN
                RETURN NULL;
            END;
        END
        $f$;

    -- The current database's tables and materialized views as the storage views see them, read as the setup's owner
    -- (the tables' Redshift attributes aren't readable by every user). Sizes follow the stand-in's model of Redshift's
    -- 1 MB blocks on one slice: a table that holds data gives each of its columns, and each of Redshift's three hidden
    -- ones, an equal share of its size on disk, at least one block.
    CREATE OR REPLACE FUNCTION pg_standin.sys_tables()
        RETURNS TABLE (table_id oid, schema_name text, table_name text, owner_id oid, is_temporary boolean, column_count integer,
                       blocks_per_column integer, blocks integer, diststyle text, dist_style integer, sortkey_count integer,
                       sortkey1 text, sortkey1_encoding text, encoded boolean, max_varchar integer, backup boolean,
                       created_at timestamp, live_rows bigint, dead_rows bigint, modified_rows bigint, measured_rows bigint,
                       last_vacuum timestamp, last_autovacuum timestamp, last_analyze timestamp, last_autoanalyze timestamp)
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT c.oid, n.nspname::text, c.relname::text, c.relowner, c.relpersistence = 't', cols.n,
                   b.per_column, b.per_column * (cols.n + 3),
                   pg_standin.diststyle_text(c.oid), pg_standin.diststyle_code(c.oid, true),
                   cardinality(a.sortkey),
                   CASE WHEN a.sortkey_style = 'AUTO' AND cardinality(a.sortkey) = 0 THEN 'AUTO(SORTKEY)'
                        WHEN a.sortkey_style = 'AUTO' THEN 'AUTO(SORTKEY(' || k.attname || '))'
                        ELSE k.attname::text END,
                   CASE WHEN cardinality(a.sortkey) > 0 THEN pg_standin.column_encoding(c.oid, a.sortkey[1]) END,
                   cols.encoded, cols.max_varchar, a.backup, a.created_at,
                   coalesce(s.n_live_tup, 0), coalesce(s.n_dead_tup, 0), coalesce(s.n_mod_since_analyze, 0),
                   CASE WHEN c.reltuples >= 0 THEN c.reltuples::bigint ELSE coalesce(s.n_live_tup, 0) END,
                   s.last_vacuum AT TIME ZONE 'UTC', s.last_autovacuum AT TIME ZONE 'UTC',
                   s.last_analyze AT TIME ZONE 'UTC', s.last_autoanalyze AT TIME ZONE 'UTC'
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
             CROSS JOIN LATERAL pg_standin.attributes_of(c.oid) a
              LEFT JOIN pg_attribute k ON k.attrelid = c.oid AND k.attnum = a.sortkey[1]
              LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
             CROSS JOIN LATERAL (SELECT count(*)::integer AS n,
                                        coalesce(bool_or(pg_standin.column_encoding(c.oid, t.attnum) <> 'raw'), false) AS encoded,
                                        coalesce(max(t.atttypmod - 4) FILTER (WHERE t.atttypid = 'varchar'::regtype AND t.atttypmod > 4), 0) AS max_varchar
                                   FROM pg_attribute t
                                  WHERE t.attrelid = c.oid AND t.attnum > 0 AND NOT t.attisdropped) cols
             CROSS JOIN LATERAL pg_standin.sys_table_size(c.oid) z
             CROSS JOIN LATERAL (SELECT CASE WHEN z.main_bytes = 0 THEN 0
                                             ELSE greatest(1, ceil(z.total_bytes / 1048576.0 / (cols.n + 3)))::integer END AS per_column) b
             WHERE c.relkind IN ('r', 'm')
               AND (NOT starts_with(n.nspname, 'pg_') OR starts_with(n.nspname, 'pg_temp_'))
               AND n.nspname <> 'information_schema'
        $f$;

    -- The vacuums running now in the current database, read as the setup's owner.
    CREATE OR REPLACE FUNCTION pg_standin.sys_vacuums() RETURNS TABLE (table_id oid, phase text)
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$ SELECT p.relid, p.phase FROM pg_stat_progress_vacuum p WHERE p.datname = current_database() $f$;

    -- The stand-in's storage, in 1 MB blocks: what its databases take on disk (read as the setup's owner), against the
    -- capacity it reports for its one node, 8 TB.
    CREATE OR REPLACE FUNCTION pg_standin.sys_storage_used() RETURNS integer
        LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
            SELECT coalesce(ceil(sum(pg_database_size(d.oid)) / 1048576.0), 0)::integer
              FROM pg_database d
             WHERE NOT d.datistemplate AND d.datallowconn AND d.datname <> 'postgres'
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin.sys_storage_capacity() RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT 8388608 $f$;

    -- MARK: Queries

    -- A WLM service class's name: the superuser queue's (5) as STV_WLM_SERVICE_CLASS_CONFIG's example writes it
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_SERVICE_CLASS_CONFIG.html), short query
    -- acceleration's (14) and automatic WLM's default queue's (100).
    CREATE OR REPLACE FUNCTION pg_standin.wlm_service_class_name(service_class integer) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT CASE service_class WHEN 5 THEN 'Service class for super user' WHEN 14 THEN 'Short query queue' ELSE 'Default queue' END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_QUERY_HISTORY.html: every logged statement, running (its end
    -- time now) or done, on a provisioned cluster in the WLM queue the log gave it.
    CREATE OR REPLACE VIEW pg_catalog.sys_query_history AS
    SELECT coalesce(u.oid::integer, -1) AS user_id,
           q.query_id,
           coalesce(nullif(q.label, ''), 'default')::character(320) AS query_label,
           q.query_id AS transaction_id,                                      -- the log keeps no transaction ID
           q.session_id,
           q.database_name::character(128) AS database_name,
           coalesce(q.query_type, q.text_query_type)::character(32) AS query_type,
           q.status::character(10) AS status,
           false AS result_cache_hit,                                         -- the stand-in has no result cache
           q.start_time,
           coalesce(q.end_time, v.now) AS end_time,
           pg_standin.sys_microseconds(q.start_time, coalesce(q.end_time, v.now)) AS elapsed_time,
           0::bigint AS queue_time,                                           -- no queue
           CASE WHEN q.status = 'running' THEN 0
                ELSE pg_standin.sys_microseconds(q.start_time, coalesce(q.end_time, v.now)) END AS execution_time,
           coalesce(q.error_message, '')::character(512) AS error_message,
           coalesce(q.returned_rows, 0) AS returned_rows,
           0::bigint AS returned_bytes,                                       -- not measured
           q.logged_text::character(4000) AS query_text,
           v.build::character(256) AS redshift_version,
           ''::character(150) AS usage_limit,
           (CASE WHEN q.deployment = 'serverless' THEN '' ELSE 'primary' END)::character varying(32) AS compute_type,
           0::bigint AS compile_time,                                         -- not measured
           0::bigint AS planning_time,                                        -- not measured
           0::bigint AS lock_wait_time,                                       -- not measured
           CASE WHEN q.deployment = 'serverless' THEN -1 ELSE coalesce(q.service_class, 100) END AS service_class_id,
           (CASE WHEN q.deployment = 'serverless' THEN ''
                 ELSE pg_standin.wlm_service_class_name(coalesce(q.service_class, 100)) END)::character(64) AS service_class_name,
           (CASE WHEN q.deployment = 'serverless' THEN '' ELSE 'normal' END)::character(20) AS query_priority,
           (CASE WHEN q.deployment = 'serverless' THEN '' ELSE 'false' END)::character(10) AS short_query_accelerated,
           pg_standin.sys_query_hash(q.query_text, false)::character(40) AS user_query_hash,
           pg_standin.sys_query_hash(q.query_text, true)::character(40) AS generic_query_hash,
           1 AS query_hash_version,
           0 AS result_cache_query_id,
           q.user_name::character(128) AS username,
           pg_standin.sys_query_uuid(q.query_id)::character(36) AS query_uuid
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now,
                        coalesce(pg_standin.cluster_setting('build'), '') AS build OFFSET 0) v
     WHERE v.everyone OR q.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_QUERY_TEXT.html: each logged statement's text in pieces of 4,000 characters.
    CREATE OR REPLACE VIEW pg_catalog.sys_query_text AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, q.query_id, q.query_id AS transaction_id, q.session_id, q.start_time,
           p.sequence, p.piece::character(4000) AS text, pg_standin.sys_query_uuid(q.query_id)::character(36) AS query_uuid
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 4000) p
     WHERE v.everyone OR q.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_CHILD_QUERY_TEXT.html: each query runs as itself, its one child query.
    CREATE OR REPLACE VIEW pg_catalog.sys_child_query_text AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, q.query_id, 1 AS child_query_sequence, p.sequence,
           p.piece::character(200) AS text, pg_standin.sys_query_uuid(q.query_id)::character(36) AS query_uuid
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 200) p
     WHERE (v.everyone OR q.user_name = current_user) AND q.statement_kind = 'QUERY';

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_QUERY_DETAIL.html: the stand-in keeps no steps, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.sys_query_detail AS
    SELECT NULL::integer AS user_id, NULL::bigint AS query_id, NULL::integer AS child_query_sequence, NULL::integer AS stream_id,
           NULL::integer AS segment_id, NULL::integer AS step_id, NULL::text AS step_name, NULL::integer AS table_id,
           NULL::character(136) AS table_name, NULL::character(1) AS is_rrscan, NULL::timestamp AS start_time,
           NULL::timestamp AS end_time, NULL::bigint AS duration, NULL::text AS alert, NULL::bigint AS input_bytes,
           NULL::bigint AS input_rows, NULL::bigint AS output_bytes, NULL::bigint AS output_rows, NULL::bigint AS blocks_read,
           NULL::bigint AS blocks_write, NULL::bigint AS local_read_io, NULL::bigint AS remote_read_io, NULL::text AS source,
           NULL::integer AS data_skewness, NULL::integer AS time_skewness, NULL::character(1) AS is_active,
           NULL::bigint AS spilled_block_local_disk, NULL::bigint AS spilled_block_remote_disk,
           NULL::character(64) AS step_attribute, NULL::character(64) AS metrics_level, NULL::integer AS plan_parent_id,
           NULL::integer AS plan_node_id, NULL::character(36) AS query_uuid
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_QUERY_EXPLAIN.html: the stand-in keeps no plans, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.sys_query_explain AS
    SELECT NULL::integer AS userid, NULL::bigint AS query_id, NULL::integer AS child_query_sequence, NULL::integer AS plan_node_id,
           NULL::integer AS plan_parent_id, NULL::character(400) AS plan_node, NULL::character(400) AS plan_info,
           NULL::character(36) AS query_uuid
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_QUERY.html: the provisioned cluster's finished queries (not DDL or utility statements).
    CREATE OR REPLACE VIEW pg_catalog.stl_query AS
    SELECT coalesce(u.oid::integer, -1) AS userid, q.query_id::integer AS query,
           coalesce(nullif(q.label, ''), 'default')::character(320) AS label,
           q.query_id AS xid,                                                 -- the log keeps no transaction ID
           q.session_id AS pid, q.database_name::character(32) AS database,
           q.logged_text::character(4000) AS querytxt, q.start_time AS starttime,
           coalesce(q.end_time, q.start_time) AS endtime, CASE WHEN q.status = 'success' THEN 0 ELSE 1 END AS aborted,
           0 AS insert_pristine, 0 AS concurrency_scaling_status
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status <> 'running'
       AND q.statement_kind = 'QUERY';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_QUERYTEXT.html: STL_QUERY's queries' text in pieces of 200 characters.
    CREATE OR REPLACE VIEW pg_catalog.stl_querytext AS
    SELECT coalesce(u.oid::integer, -1) AS userid, q.query_id AS xid, q.session_id AS pid, q.query_id::integer AS query,
           p.sequence, p.piece::character(200) AS text, q.query_id AS user_query_id, 1 AS child_query_sequence,
           pg_standin.sys_query_uuid(q.query_id)::character(36) AS query_uuid
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 200) p
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status <> 'running'
       AND q.statement_kind = 'QUERY';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_DDLTEXT.html: the provisioned cluster's finished DDL in pieces of 200 characters.
    CREATE OR REPLACE VIEW pg_catalog.stl_ddltext AS
    SELECT coalesce(u.oid::integer, -1) AS userid, q.query_id AS xid, q.session_id AS pid, coalesce(q.label, '')::character(320) AS label,
           q.start_time AS starttime, coalesce(q.end_time, q.start_time) AS endtime, p.sequence, p.piece::character(200) AS text
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 200) p
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status <> 'running'
       AND q.statement_kind = 'DDL';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_UTILITYTEXT.html: the provisioned cluster's finished utility statements in pieces of 200 characters.
    CREATE OR REPLACE VIEW pg_catalog.stl_utilitytext AS
    SELECT coalesce(u.oid::integer, -1) AS userid, q.query_id AS xid, q.session_id AS pid, coalesce(q.label, '')::character(320) AS label,
           q.start_time AS starttime, coalesce(q.end_time, q.start_time) AS endtime, p.sequence, p.piece::character(200) AS text
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 200) p
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status <> 'running'
       AND q.statement_kind = 'UTILITY';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_STATEMENTTEXT.html: every finished statement of the provisioned cluster, typed QUERY, DDL or UTILITY.
    CREATE OR REPLACE VIEW pg_catalog.svl_statementtext AS
    SELECT coalesce(u.oid::integer, -1) AS userid, q.query_id AS xid, q.session_id AS pid, coalesce(q.label, '')::character(320) AS label,
           q.start_time AS starttime, coalesce(q.end_time, q.start_time) AS endtime, p.sequence,
           q.statement_kind::character varying(10) AS type, p.piece::character(200) AS text
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     CROSS JOIN LATERAL pg_standin.sys_text_pieces(q.logged_text, 200) p
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status <> 'running';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_QLOG.html: STL_QUERY's queries, with their first 60 characters.
    CREATE OR REPLACE VIEW pg_catalog.svl_qlog AS
    SELECT q.userid, q.query, q.xid, q.pid, q.starttime, q.endtime, pg_standin.sys_microseconds(q.starttime, q.endtime) AS elapsed,
           q.aborted, q.label,
           (CASE WHEN length(q.querytxt) > 60 THEN left(q.querytxt, 57) || '...' ELSE q.querytxt::text END)::character(60) AS substring,
           NULL::integer AS source_query,                                     -- no result cache
           'Ran on the main cluster'::text AS concurrency_scaling_status_txt,
           NULL::integer AS from_sp_call                                      -- the log doesn't link a procedure's statements
      FROM pg_catalog.stl_query q;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_RECENTS.html: the provisioned cluster's statements, running or done (pid -1).
    CREATE OR REPLACE VIEW pg_catalog.stv_recents AS
    SELECT coalesce(u.oid::integer, -1) AS userid,
           (CASE WHEN q.status = 'running' THEN 'Running' ELSE 'Done' END)::character(20) AS status, q.start_time AS starttime,
           least(pg_standin.sys_microseconds(q.start_time, coalesce(q.end_time, v.now)), 2147483647)::integer AS duration,
           q.user_name::character(50) AS user_name, q.database_name::character(50) AS db_name,
           q.logged_text::character(600) AS query,
           CASE WHEN q.status = 'running' THEN q.session_id ELSE -1 END AS pid
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now OFFSET 0) v
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_INFLIGHT.html: the provisioned cluster's running statements, on slice 0.
    CREATE OR REPLACE VIEW pg_catalog.stv_inflight AS
    SELECT coalesce(u.oid::integer, -1) AS userid, 0 AS slice, q.query_id::integer AS query,
           coalesce(q.label, '')::character(320) AS label,
           q.query_id AS xid, q.session_id AS pid, q.start_time AS starttime,
           q.logged_text::character(100) AS text, 0 AS suspended, 0 AS insert_pristine,
           0 AS concurrency_scaling_status
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status = 'running';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_ERROR.html: the stand-in has no internal errors to log, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stl_error AS
    SELECT NULL::integer AS userid, NULL::character(12) AS process, NULL::timestamp AS recordtime, NULL::integer AS pid,
           NULL::integer AS errcode, NULL::character(90) AS file, NULL::integer AS linenum, NULL::character(100) AS context,
           NULL::character(512) AS error
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_EXPLAIN.html: the stand-in keeps no plans, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stl_explain AS
    SELECT NULL::integer AS userid, NULL::integer AS query, NULL::integer AS nodeid, NULL::integer AS parentid,
           NULL::character(400) AS plannode, NULL::character(400) AS info, NULL::bigint AS user_query_id,
           NULL::integer AS child_query_sequence, NULL::character(36) AS query_uuid
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_PLAN_INFO.html: the stand-in keeps no plans, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stl_plan_info AS
    SELECT NULL::integer AS userid, NULL::integer AS query, NULL::integer AS nodeid, NULL::integer AS segment,
           NULL::integer AS step, NULL::integer AS locus, NULL::integer AS plannode, NULL::double precision AS startupcost,
           NULL::double precision AS totalcost, NULL::bigint AS rows, NULL::bigint AS bytes
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_QUERY_SUMMARY.html: the stand-in keeps no steps, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svl_query_summary AS
    SELECT NULL::integer AS userid, NULL::integer AS query, NULL::integer AS stm, NULL::integer AS seg, NULL::integer AS step,
           NULL::bigint AS maxtime, NULL::bigint AS avgtime, NULL::bigint AS rows, NULL::bigint AS bytes,
           NULL::double precision AS rate_row, NULL::double precision AS rate_byte, NULL::text AS label,
           NULL::character(1) AS is_diskbased, NULL::bigint AS workmem, NULL::character(1) AS is_rrscan,
           NULL::character(1) AS is_delayed_scan, NULL::bigint AS rows_pre_filter
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_QUERY_REPORT.html: the stand-in keeps no steps, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svl_query_report AS
    SELECT NULL::integer AS userid, NULL::integer AS query, NULL::integer AS slice, NULL::integer AS segment,
           NULL::integer AS step, NULL::timestamp AS start_time, NULL::timestamp AS end_time, NULL::bigint AS elapsed_time,
           NULL::bigint AS rows, NULL::bigint AS bytes, NULL::character(256) AS label, NULL::character(1) AS is_diskbased,
           NULL::bigint AS workmem, NULL::character(1) AS is_rrscan, NULL::character(1) AS is_delayed_scan,
           NULL::bigint AS rows_pre_filter
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_QUERY_METRICS_SUMMARY.html: the stand-in measures no query metrics, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svl_query_metrics_summary AS
    SELECT NULL::integer AS userid, NULL::integer AS query, NULL::integer AS service_class, NULL::bigint AS query_cpu_time,
           NULL::bigint AS query_blocks_read, NULL::bigint AS query_execution_time, NULL::numeric(38,2) AS query_cpu_usage_percent,
           NULL::bigint AS query_temp_blocks_to_disk, NULL::bigint AS segment_execution_time, NULL::numeric(38,2) AS cpu_skew,
           NULL::numeric(38,2) AS io_skew, NULL::bigint AS scan_row_count, NULL::bigint AS join_row_count,
           NULL::bigint AS nested_loop_join_row_count, NULL::bigint AS return_row_count, NULL::bigint AS spectrum_scan_row_count,
           NULL::bigint AS spectrum_scan_size_mb, NULL::bigint AS query_queue_time
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html: the stand-in refuses such statements before they run, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svl_multi_statement_violations AS
    SELECT NULL::integer AS userid, NULL::character(32) AS database, NULL::character(20) AS cmdname, NULL::bigint AS xid,
           NULL::integer AS pid, NULL::character(320) AS label, NULL::timestamp AS starttime, NULL::timestamp AS endtime,
           NULL::integer AS sequence, NULL::character varying(10) AS type, NULL::character(200) AS text
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_TERMINATE.html: the provisioned cluster's CANCEL, PG_CANCEL_BACKEND and PG_TERMINATE_BACKEND statements that succeeded.
    CREATE OR REPLACE VIEW pg_catalog.svl_terminate AS
    SELECT t.m[2]::integer AS pid, coalesce(q.end_time, q.start_time) AS eventtime, coalesce(u.oid::integer, -1) AS userid,
           t.m[1]::character(10) AS type
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
     CROSS JOIN LATERAL (SELECT upper(regexp_replace(q.query_text, E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*', '')) AS s) x
     CROSS JOIN LATERAL (SELECT coalesce(regexp_match(x.s, E'PG_(CANCEL|TERMINATE)_BACKEND\\s*\\(\\s*([0-9]{1,9})\\s*\\)'),
                                         regexp_match(x.s, E'^(CANCEL)\\s+([0-9]{1,9})\\M')) AS m) t
     WHERE t.m IS NOT NULL AND q.status = 'success' AND q.deployment = 'provisioned'
       AND pg_standin.sys_sees_view('svl_terminate');

    -- MARK: Sessions, transactions and locks

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_SESSIONS.html: the sessions open now; a user without SESSION TIMEOUT has Redshift's default, 14,400 seconds.
    CREATE OR REPLACE VIEW pg_catalog.stv_sessions AS
    SELECT s.start_time AS starttime, s.process, s.user_name::character(50) AS user_name, s.database_name::character(50) AS db_name,
           coalesce((SELECT t.session_timeout FROM pg_standin.user_settings(s.user_name) t), 14400) AS timeout_sec
      FROM pg_standin.sys_sessions() s
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR s.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_SESSION_HISTORY.html: sessions open now ('active') and the log's sessions that have closed, from their first statement to their last.
    CREATE OR REPLACE VIEW pg_catalog.sys_session_history AS
    SELECT coalesce(u.oid::text, '-1')::character(50) AS user_id, a.session_id, a.database_name::character(50) AS database_name,
           a.status::bpchar AS status,
           coalesce((SELECT t.session_timeout FROM pg_standin.user_settings(a.user_name) t), 14400) AS session_timeout,
           a.start_time, a.end_time
      FROM (SELECT s.process AS session_id, s.user_name, s.database_name, 'active' AS status, s.start_time,
                   NULL::timestamp AS end_time
              FROM pg_standin.sys_sessions() s
            UNION ALL
            SELECT q.session_id, min(q.user_name), min(q.database_name), 'closed', min(q.start_time),
                   max(coalesce(q.end_time, q.start_time))
              FROM pg_standin.query_log q
             WHERE NOT EXISTS (SELECT FROM pg_standin.sys_sessions() s WHERE s.process = q.session_id)
             GROUP BY q.session_id) a
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = a.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR a.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_LOCKS.html: the current database's tables that open transactions hold or wait for a write lock on.
    CREATE OR REPLACE VIEW pg_catalog.stv_locks AS
    SELECT DISTINCT l.relation::bigint AS table_id,
           NULL::timestamp AS last_commit,                                    -- not kept
           s.transaction_start AS last_update, s.transaction_id AS lock_owner, s.process::bigint AS lock_owner_pid,
           s.transaction_start AS lock_owner_start_ts, NULL::timestamp AS lock_owner_end_ts,
           (CASE WHEN l.granted THEN 'Holding write lock' ELSE 'Waiting for write lock' END)::character(22) AS lock_status
      FROM pg_catalog.pg_locks l
      JOIN pg_standin.sys_sessions() s ON s.process = l.pid
      JOIN pg_catalog.pg_class c ON c.oid = l.relation
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     WHERE l.locktype = 'relation' AND l.database = (SELECT d.oid FROM pg_catalog.pg_database d WHERE d.datname = current_database())
       AND l.mode IN ('RowExclusiveLock', 'ShareUpdateExclusiveLock', 'ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock',
                      'AccessExclusiveLock')
       AND c.relkind IN ('r', 'm') AND (NOT starts_with(n.nspname, 'pg_') OR starts_with(n.nspname, 'pg_temp_'))
       AND n.nspname <> 'information_schema' AND s.transaction_start IS NOT NULL
       AND pg_standin.sys_sees_view('stv_locks');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TRANSACTIONS.html: each open transaction's lock on itself, and the locks it holds or waits for on the current database's tables and views; superusers and users with SYSLOG ACCESS UNRESTRICTED or ACCESS SYSTEM TABLE see every row, other users their own.
    CREATE OR REPLACE VIEW pg_catalog.svv_transactions AS
    SELECT * FROM (
    SELECT s.user_name AS txn_owner, s.database_name AS txn_db, s.transaction_id AS xid, s.process AS pid,
           s.transaction_start AS txn_start, 'ExclusiveLock'::text AS lock_mode, 'transactionid'::text AS lockable_object_type,
           NULL::integer AS relation, true AS granted
      FROM pg_standin.sys_sessions() s
     WHERE s.transaction_start IS NOT NULL
    UNION ALL
    SELECT DISTINCT s.user_name, s.database_name, s.transaction_id, s.process, s.transaction_start,
           CASE WHEN l.mode IN ('AccessShareLock', 'RowShareLock') THEN 'AccessShareLock'
                WHEN l.mode = 'AccessExclusiveLock' THEN 'AccessExclusiveLock'
                ELSE 'ShareRowExclusiveLock' END,
           'relation', l.relation::integer, l.granted
      FROM pg_catalog.pg_locks l
      JOIN pg_standin.sys_sessions() s ON s.process = l.pid
      JOIN pg_catalog.pg_class c ON c.oid = l.relation
      JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
     WHERE l.locktype = 'relation' AND l.database = (SELECT d.oid FROM pg_catalog.pg_database d WHERE d.datname = current_database())
       AND c.relkind IN ('r', 'm', 'v') AND (NOT starts_with(n.nspname, 'pg_') OR starts_with(n.nspname, 'pg_temp_'))
       AND n.nspname <> 'information_schema' AND s.transaction_start IS NOT NULL
    ) AS t
     WHERE pg_standin.sees_all_rows(current_user, 'user') OR t.txn_owner = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_TR_CONFLICT.html: the backend waits on conflicting writes instead of stopping a transaction, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stl_tr_conflict AS
    SELECT NULL::bigint AS xact_id, NULL::bigint AS process_id, NULL::timestamp AS xact_start_ts, NULL::timestamp AS abort_time,
           NULL::bigint AS table_id
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_TRANSACTION_HISTORY.html: each finished statement in the log as its own transaction; blocks committed aren't measured.
    CREATE OR REPLACE VIEW pg_catalog.sys_transaction_history AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, q.query_id AS transaction_id,
           CASE WHEN i.isolation = 'serializable' THEN 'Serializable' ELSE 'Snapshot Isolation' END AS isolation_level,
           CASE WHEN q.status = 'success' THEN 'committed' ELSE 'rolledback' END AS status,
           q.start_time AS transaction_start_time, coalesce(q.end_time, q.start_time) AS commit_start_time,
           coalesce(q.end_time, q.start_time) AS commit_end_time, 0::bigint AS blocks_committed,
           -1::bigint AS undo_transaction_id
      FROM pg_standin.query_log q
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = q.user_name
      LEFT JOIN (SELECT d.datname, pg_standin.database_setting(d.oid, 'isolation') AS isolation FROM pg_catalog.pg_database d) i
             ON i.datname = q.database_name
     WHERE q.status <> 'running' AND pg_standin.sys_sees_view('sys_transaction_history');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_DB_ISOLATION_LEVEL.html: every database, SNAPSHOT unless it was made or altered SERIALIZABLE.
    CREATE OR REPLACE VIEW pg_catalog.stv_db_isolation_level AS
    SELECT d.datname::character(128) AS db_name,
           (CASE WHEN pg_standin.database_setting(d.oid, 'isolation') = 'serializable' THEN 'Serializable'
                 ELSE 'Snapshot Isolation' END)::character(20) AS isolation_level
      FROM pg_catalog.pg_database d
     WHERE NOT d.datistemplate AND d.datallowconn AND d.datname <> 'postgres';

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_CONNECTION_LOG.html: each open session's sign-in; the client's address, port, method and encryption aren't known here.
    CREATE OR REPLACE VIEW pg_catalog.sys_connection_log AS
    SELECT e.event::character(50) AS event, s.start_time AS record_time, ''::character(45) AS remote_host,
           ''::character(32) AS remote_port, s.process AS session_id, s.database_name::character(50) AS database_name,
           s.user_name::character(50) AS user_name, ''::character(32) AS auth_method, 0 AS duration,
           ''::character(50) AS ssl_version, ''::character(128) AS ssl_cipher, 0 AS mtu, ''::character(64) AS ssl_compression,
           ''::character(64) AS ssl_expansion, ''::character(36) AS iam_auth_guid, s.application_name::character(250) AS application_name,
           ''::character(64) AS driver_version, ''::character(64) AS os_version, ''::character(32) AS plugin_name,
           0 AS protocol_version,
           md5('session ' || s.process::text || ' ' || s.start_time::text)::uuid::text::character(36) AS global_session_id,
           ''::character(128) AS associated_identity
      FROM pg_standin.sys_sessions() s
     CROSS JOIN (VALUES (1, 'authenticated'), (2, 'initiating session')) AS e(step, event)
     WHERE pg_standin.sys_sees_view('sys_connection_log');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_CONNECTION_LOG.html: each open session's sign-in; the client's address, port, method and encryption aren't known here.
    CREATE OR REPLACE VIEW pg_catalog.stl_connection_log AS
    SELECT e.event::character(50) AS event, s.start_time AS recordtime, ''::character(45) AS remotehost,
           ''::character(32) AS remoteport, s.process AS pid, s.database_name::character(50) AS dbname,
           s.user_name::character(50) AS username, ''::character(32) AS authmethod, 0 AS duration,
           ''::character(50) AS sslversion, ''::character(128) AS sslcipher, 0 AS mtu, ''::character(64) AS sslcompression,
           ''::character(64) AS sslexpansion, ''::character(36) AS iamauthguid, s.application_name::character(250) AS application_name,
           ''::character(64) AS os_version, ''::character(64) AS driver_version, ''::character(32) AS plugin_name,
           0 AS protocol_version,
           md5('session ' || s.process::text || ' ' || s.start_time::text)::uuid::text::character(36) AS sessionid,
           ''::character(16) AS compression, ''::character(64) AS sslgroup, ''::character(128) AS associated_identity
      FROM pg_standin.sys_sessions() s
     CROSS JOIN (VALUES (1, 'authenticated'), (2, 'initiating session')) AS e(step, event)
     WHERE pg_standin.sys_sees_view('stl_connection_log');

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_USERLOG.html: the stand-in doesn't log changes to users, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.sys_userlog AS
    SELECT NULL::integer AS user_id, NULL::character(50) AS user_name, NULL::character(50) AS original_user_name,
           NULL::character(10) AS action, NULL::integer AS has_create_db_privs, NULL::integer AS is_superuser,
           NULL::integer AS has_update_catalog_privs, NULL::timestamp AS password_expiration, NULL::integer AS session_id,
           NULL::bigint AS transaction_id, NULL::timestamp AS record_time
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_USERLOG.html: the stand-in doesn't log changes to users, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stl_userlog AS
    SELECT NULL::integer AS userid, NULL::character(50) AS username, NULL::character(50) AS oldusername,
           NULL::character(10) AS action, NULL::integer AS usecreatedb, NULL::integer AS usesuper, NULL::integer AS usecatupd,
           NULL::timestamp AS valuntil, NULL::integer AS pid, NULL::bigint AS xid, NULL::timestamp AS recordtime
     WHERE false;

    -- MARK: Workload management

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_QUERY_STATE.html: the provisioned cluster's running
    -- queries, each in the queue the log gave it: the superuser queue (service class 5) or automatic WLM's default
    -- queue (service class 100).
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_query_state AS
    SELECT q.query_id::integer AS xid, q.query_id::integer AS task, q.query_id::integer AS query,
           coalesce(q.service_class, 100) AS service_class,
           1 AS slot_count, q.start_time AS wlm_start_time, 'Running'::character(16) AS state,
           0::bigint AS queue_time,                                           -- no queue
           pg_standin.sys_microseconds(q.start_time, v.now) AS exec_time, 'normal'::character(20) AS query_priority
      FROM pg_standin.query_log q
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now OFFSET 0) v
     WHERE (v.everyone OR q.user_name = current_user) AND q.deployment = 'provisioned' AND q.status = 'running'
       AND q.statement_kind = 'QUERY';

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_QUERY_QUEUE_STATE.html: nothing waits in a queue, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_query_queue_state AS
    SELECT NULL::integer AS service_class, NULL::integer AS position, NULL::integer AS task, NULL::integer AS query,
           NULL::integer AS slot_count, NULL::timestamp AS start_time, NULL::bigint AS queue_time
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_SERVICE_CLASS_CONFIG.html: automatic WLM's default service classes: the superuser queue, short query acceleration and the default queue.
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_service_class_config AS
    SELECT c.service_class, ''::character(32) AS queueing_strategy, c.slots AS num_query_tasks, c.slots AS target_num_query_tasks,
           'false'::character(8) AS evictable, 0::bigint AS eviction_threshold, -1 AS query_working_mem,
           -1 AS target_query_working_mem, 0 AS min_step_mem, n.name::character(64) AS name, 0::bigint AS max_execution_time,
           false AS user_group_wild_card, false AS query_group_wild_card, 'off'::character(20) AS concurrency_scaling,
           'normal'::character(20) AS query_priority, false AS user_role_wild_card
      FROM (VALUES (5, 1), (14, -1), (100, -1)) AS c(service_class, slots)
     CROSS JOIN LATERAL (SELECT pg_standin.wlm_service_class_name(c.service_class) AS name) n
     WHERE pg_standin.sys_sees_view('stv_wlm_service_class_config');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_SERVICE_CLASS_STATE.html: the superuser queue and the
    -- default queue each count the provisioned cluster's logged queries the log gave them.
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_service_class_state AS
    SELECT c.service_class, 0 AS num_queued_queries,
           coalesce(s.executing, 0) AS num_executing_queries,
           coalesce(s.serviced, 0) AS num_serviced_queries,
           coalesce(s.executed, 0) AS num_executed_queries,
           0 AS num_evicted_queries, 0 AS num_concurrency_scaling_queries
      FROM (VALUES (5), (14), (100)) AS c(service_class)
      LEFT JOIN (SELECT coalesce(q.service_class, 100) AS service_class,
                        (count(*) FILTER (WHERE q.status = 'running'))::integer AS executing, count(*)::integer AS serviced,
                        (count(*) FILTER (WHERE q.status <> 'running'))::integer AS executed
                   FROM pg_standin.query_log q
                  WHERE q.deployment = 'provisioned' AND q.statement_kind = 'QUERY'
                  GROUP BY 1) s ON s.service_class = c.service_class
     WHERE pg_standin.sys_sees_view('stv_wlm_service_class_state');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_CLASSIFICATION_CONFIG.html: automatic WLM's default rules.
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_classification_config AS
    SELECT c.id, c.condition::character(128) AS condition, 0 AS action_seq, 'assign'::character(64) AS action,
           c.service_class AS action_service_class
      FROM (VALUES (1, '(super user) and (query group: superuser)', 5), (2, '(querytype: any)', 100)) AS c(id, condition, service_class)
     WHERE pg_standin.sys_sees_view('stv_wlm_classification_config');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_WLM_QMR_CONFIG.html: the default configuration has no query monitoring rules, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.stv_wlm_qmr_config AS
    SELECT NULL::integer AS service_class, NULL::character(256) AS rule_name, NULL::character(256) AS action,
           NULL::character(256) AS metric_name, NULL::character(256) AS metric_operator, NULL::double precision AS metric_value,
           NULL::character(256) AS action_value
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_WLM_QUERY.html: STL_QUERY's queries, run without waiting in
    -- the queue the log gave them.
    CREATE OR REPLACE VIEW pg_catalog.stl_wlm_query AS
    SELECT q.userid, q.query AS xid, q.query AS task, q.query, coalesce(l.service_class, 100) AS service_class, 1 AS slot_count,
           q.starttime AS service_class_start_time, q.starttime AS queue_start_time, q.starttime AS queue_end_time,
           0::bigint AS total_queue_time, q.starttime AS exec_start_time, q.endtime AS exec_end_time,
           pg_standin.sys_microseconds(q.starttime, q.endtime) AS total_exec_time, q.endtime AS service_class_end_time,
           'Completed'::character(16) AS final_state,
           0::bigint AS est_peak_mem,                                         -- not measured
           'normal'::character(20) AS query_priority,
           pg_standin.wlm_service_class_name(coalesce(l.service_class, 100))::character(64) AS service_class_name
      FROM pg_catalog.stl_query q
      LEFT JOIN pg_standin.query_log l ON l.query_id = q.xid;

    -- MARK: Tables and storage

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TABLE_INFO.html: the current database's tables that hold
    -- rows; none is unsorted or skewed. encoded is Y when a column has an encoding other than RAW, N otherwise, with
    -- ", AUTO(ENCODE)" after it for a table with ENCODE AUTO, as diststyle and sortkey1 show AUTO: the form AWS's
    -- articles on automatic table optimization read, not the page's own sample, so inferred. stats_off is the share of
    -- the rows changed since the last analyze, measured as the stand-in's ANALYZE measures them for its threshold
    -- (pg_standin.analyze_state): from the backend's running count of the rows inserted, updated and deleted, this
    -- session's uncounted changes included, against the count its last ANALYZE recorded, so changes counted before that
    -- ANALYZE don't come back when they reach the server's statistics.
    CREATE OR REPLACE VIEW pg_catalog.svv_table_info AS
    SELECT current_database()::text AS database, t.schema_name AS schema, t.table_id, t.table_name AS "table",
           CASE WHEN t.encoded THEN 'Y' ELSE 'N' END
             || CASE WHEN (pg_standin.attributes_of(t.table_id)).encode_auto THEN ', AUTO(ENCODE)' ELSE '' END AS encoded,
           t.diststyle, t.sortkey1, t.max_varchar,
           t.sortkey1_encoding::character(32) AS sortkey1_enc, t.sortkey_count AS sortkey_num, t.blocks::bigint AS size,
           round(t.blocks * 100.0 / pg_standin.sys_storage_capacity(), 4)::numeric(10,4) AS pct_used, 0::bigint AS empty,
           (CASE WHEN t.sortkey_count > 0 THEN 0 END)::numeric(5,2) AS unsorted,
           (CASE WHEN a.ended IS NOT NULL AND coalesce(greatest(t.last_analyze, t.last_autoanalyze) <= a.ended, true)
                 THEN least(100, round(greatest(CASE WHEN m.counter >= a.counter_then THEN m.counter - a.counter_then
                                                     ELSE t.modified_rows + m.pending END,
                                                abs(r.counted - a.rows_then::bigint)) * 100.0 / greatest(r.counted, 1), 2))
                 WHEN t.last_analyze IS NULL AND t.last_autoanalyze IS NULL THEN 100
                 ELSE least(100, round(greatest(t.modified_rows + m.pending, abs(r.counted - t.measured_rows)) * 100.0
                                       / greatest(r.counted, 1), 2)) END)::numeric(5,2) AS stats_off,
           r.stored::numeric(38,0) AS tbl_rows,
           (CASE WHEN t.sortkey_count > 0 THEN 1 END)::numeric(19,2) AS skew_sortkey1,
           (CASE WHEN t.dist_style IN (1, 12) THEN 1 END)::numeric(19,2) AS skew_rows,
           r.counted::numeric(38,0) AS estimated_visible_rows, NULL::text AS risk_event,
           (CASE WHEN t.sortkey_count > 0 THEN 0 END)::numeric(12,2) AS vacuum_sort_benefit, t.created_at AS create_time
      FROM pg_standin.sys_tables() t
     CROSS JOIN LATERAL (SELECT c.counted, coalesce(pg_standin.sys_row_versions(t.table_id), c.counted + t.dead_rows) AS stored
                           FROM (SELECT pg_standin.sys_row_count(t.table_id) AS counted) c) r
     CROSS JOIN LATERAL (SELECT f.flushed + f.pending AS counter, f.pending
                           FROM (SELECT pg_stat_get_tuples_inserted(t.table_id) + pg_stat_get_tuples_updated(t.table_id)
                                          + pg_stat_get_tuples_deleted(t.table_id) AS flushed,
                                        pg_stat_get_xact_tuples_inserted(t.table_id) + pg_stat_get_xact_tuples_updated(t.table_id)
                                          + pg_stat_get_xact_tuples_deleted(t.table_id) AS pending) f) m
      LEFT JOIN LATERAL (SELECT l.total_rows AS rows_then, l.change_counter AS counter_then, l.end_time AS ended
                           FROM pg_standin.analyze_log l
                          WHERE l.table_id = t.table_id AND l.status <> 'Skipped'
                          ORDER BY l.end_time DESC, l.entry_id DESC
                          LIMIT 1) a ON true
     WHERE r.stored > 0 AND pg_standin.sys_sees_view('svv_table_info');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_ALTER_TABLE_RECOMMENDATIONS.html: the stand-in makes no recommendations, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svv_alter_table_recommendations AS
    SELECT NULL::character(30) AS type, NULL::character(128) AS database, NULL::integer AS table_id, NULL::integer AS group_id,
           NULL::character(1024) AS ddl, NULL::character(1) AS auto_eligible
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_TABLES_SPACE_USAGE.html: the one node's capacity and the current database's tables' blocks.
    CREATE OR REPLACE VIEW pg_catalog.svv_tables_space_usage AS
    SELECT 0 AS node, pg_standin.sys_storage_capacity()::bigint AS capacity,
           coalesce(sum(t.blocks) FILTER (WHERE NOT t.is_temporary), 0)::bigint AS local_perm_tables_space_used,
           coalesce(sum(t.blocks) FILTER (WHERE t.is_temporary), 0)::bigint AS local_temp_tables_space_used,
           0::bigint AS datasharing_tables_space_used
      FROM pg_standin.sys_tables() t
     WHERE pg_standin.sys_sees_view('svv_tables_space_usage')
    HAVING pg_standin.sys_sees_view('svv_tables_space_usage');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_PARTITIONS.html: the one node's one disk; reads, writes and seeks aren't counted.
    CREATE OR REPLACE VIEW pg_catalog.stv_partitions AS
    SELECT 0 AS owner, 0 AS host, 0 AS diskno, 0::bigint AS part_begin,
           pg_standin.sys_storage_capacity()::bigint * 1048576 AS part_end, pg_standin.sys_storage_used() AS used, 0 AS tossed,
           pg_standin.sys_storage_capacity() AS capacity, 0::bigint AS reads, 0::bigint AS writes, 0 AS seek_forward,
           0 AS seek_back, 0 AS is_san, 0 AS failed, 0 AS mbps, ''::character(256) AS mount
     WHERE pg_standin.sys_sees_view('stv_partitions');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_NODE_STORAGE_CAPACITY.html: the one node's storage, in 1 MB blocks.
    CREATE OR REPLACE VIEW pg_catalog.stv_node_storage_capacity AS
    SELECT 0 AS node, pg_standin.sys_storage_used() AS used, pg_standin.sys_storage_capacity() AS capacity
     WHERE pg_standin.sys_sees_view('stv_node_storage_capacity');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_TBL_PERM.html: the current database's tables, each on slice 0.
    CREATE OR REPLACE VIEW pg_catalog.stv_tbl_perm AS
    SELECT 0 AS slice, t.table_id::integer AS id, t.table_name::character(72) AS name, r.stored AS rows,
           CASE WHEN t.sortkey_count > 0 THEN r.stored ELSE 0 END AS sorted_rows,
           CASE WHEN t.is_temporary THEN 1 ELSE 0 END AS temp, d.oid::integer AS db_id, 0 AS insert_pristine,
           0 AS delete_pristine, CASE WHEN t.backup THEN 1 ELSE 0 END AS backup, t.dist_style, t.blocks AS block_count
      FROM pg_standin.sys_tables() t
     CROSS JOIN LATERAL (SELECT coalesce(pg_standin.sys_row_versions(t.table_id), pg_standin.sys_row_count(t.table_id) + t.dead_rows) AS stored) r
     CROSS JOIN (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) d
     WHERE pg_standin.sys_sees_view('stv_tbl_perm');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STV_BLOCKLIST.html: the current database's tables' blocks, on slice 0; values, ranges and flags aren't kept.
    CREATE OR REPLACE VIEW pg_catalog.stv_blocklist AS
    SELECT 0 AS slice, b.col, t.table_id::integer AS tbl, b.blocknum,
           least(t.live_rows / greatest(t.blocks_per_column, 1), 2147483647)::integer AS num_values, 0 AS extended_limits,
           0::bigint AS minvalue, 0::bigint AS maxvalue, 0 AS sb_pos, 0 AS pinned, 1 AS on_disk, 0 AS modified, 0 AS hdr_modified,
           0 AS unsorted, 0 AS tombstone, 0 AS preferred_diskno, CASE WHEN t.is_temporary THEN 1 ELSE 0 END AS temporary,
           0 AS newblock, 0 AS num_readers, 0 AS flags
      FROM pg_standin.sys_tables() t
     CROSS JOIN LATERAL (SELECT c AS col, k AS blocknum
                           FROM generate_series(0, t.column_count + 2) AS c, generate_series(0, t.blocks_per_column - 1) AS k) b
     WHERE pg_standin.sys_sees_view('stv_blocklist');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DISKUSAGE.html: the current database's tables' blocks, on slice 0; values and ranges aren't kept.
    CREATE OR REPLACE VIEW pg_catalog.svv_diskusage AS
    SELECT d.oid::integer AS db_id, t.table_name::character(72) AS name, 0 AS slice, b.col, t.table_id::integer AS tbl,
           b.blocknum, least(t.live_rows / greatest(t.blocks_per_column, 1), 2147483647)::integer AS num_values,
           0::bigint AS minvalue, 0::bigint AS maxvalue, 0 AS sb_pos, 0 AS pinned, 1 AS on_disk, 0 AS modified, 0 AS hdr_modified,
           0 AS unsorted, 0 AS tombstone, 0 AS preferred_diskno, CASE WHEN t.is_temporary THEN 1 ELSE 0 END AS temporary,
           0 AS newblock
      FROM pg_standin.sys_tables() t
     CROSS JOIN LATERAL (SELECT c AS col, k AS blocknum
                           FROM generate_series(0, t.column_count + 2) AS c, generate_series(0, t.blocks_per_column - 1) AS k) b
     CROSS JOIN (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) d
     WHERE pg_standin.sys_sees_view('svv_diskusage');

    -- MARK: Vacuum and analyze

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_VACUUM_PROGRESS.html: the vacuum running in the current database, or else the last one done.
    CREATE OR REPLACE VIEW pg_catalog.svv_vacuum_progress AS
    SELECT p.table_name, p.status,
           ''::text AS time_remaining_estimate                                -- not estimated
      FROM (SELECT t.table_name, CASE WHEN r.phase = 'initializing' THEN 'Initialize' ELSE 'Delete' END AS status, 0 AS rank,
                   NULL::timestamp AS at
              FROM pg_standin.sys_vacuums() r
              JOIN pg_standin.sys_tables() t ON t.table_id = r.table_id
            UNION ALL
            SELECT t.table_name, 'Complete', 1, greatest(t.last_vacuum, t.last_autovacuum)
              FROM pg_standin.sys_tables() t
             WHERE greatest(t.last_vacuum, t.last_autovacuum) IS NOT NULL
             ORDER BY 3, 4 DESC
             LIMIT 1) p
     WHERE pg_standin.sys_sees_view('svv_vacuum_progress');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_VACUUM_SUMMARY.html: each vacuum pg_standin.record_vacuum recorded that didn't skip its table,
    -- with its elapsed time, and each table's last vacuum and last automatic vacuum the record doesn't cover; sorting, merging and what the vacuum changed aren't kept.
    -- Times and transaction IDs as in SYS_VACUUM_HISTORY.
    CREATE OR REPLACE VIEW pg_catalog.svv_vacuum_summary AS
    WITH logged AS (
        SELECT l.table_name, coalesce(m.query_id, 0) AS xid, l.status,
               least(coalesce(l.previous_end, m.start_time, l.end_time), l.end_time) AS start_time, l.end_time
          FROM (SELECT v.*, lag(v.end_time) OVER (PARTITION BY v.session_id, v.record_time ORDER BY v.end_time, v.entry_id) AS previous_end,
                       max(v.end_time) OVER (PARTITION BY v.session_id, v.record_time) AS group_end
                  FROM pg_standin.vacuum_log v) l
          LEFT JOIN LATERAL (SELECT q.query_id, q.start_time
                               FROM pg_standin.query_log q
                              WHERE q.session_id = l.session_id
                                AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*vacuum\\M'
                                AND coalesce(q.end_time, q.start_time) BETWEEN l.group_end - interval '1 hour' AND l.group_end + interval '1 hour'
                              ORDER BY abs(extract(epoch FROM coalesce(q.end_time, q.start_time) - l.group_end)), q.query_id DESC
                              LIMIT 1) m ON true)
    SELECT r.table_name, r.xid, 0::bigint AS sort_partitions, 0::bigint AS merge_increments, r.elapsed_time,
           0::bigint AS row_delta, 0::bigint AS sortedrow_delta, 0 AS block_delta, 0 AS max_merge_partitions
      FROM (SELECT l.table_name, l.xid, pg_standin.sys_microseconds(l.start_time, l.end_time) AS elapsed_time
              FROM logged l
             WHERE l.status <> 'Skipped'
            UNION ALL
            SELECT t.table_name, 0::bigint, 0::bigint
              FROM pg_standin.sys_tables() t
             CROSS JOIN LATERAL (VALUES (t.last_vacuum, false), (t.last_autovacuum, true)) AS v(at, automatic)
             WHERE v.at IS NOT NULL
               AND (v.automatic OR NOT EXISTS (SELECT FROM pg_standin.vacuum_log c WHERE c.table_id = t.table_id AND c.end_time >= v.at))) r
     WHERE pg_standin.sys_sees_view('svv_vacuum_summary');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_VACUUM.html: each vacuum pg_standin.record_vacuum recorded, as its first status (at its start) and
    -- Finished (at its end), or a Skipped row alone; and each table's last vacuum the record doesn't cover (by its owner) and last automatic vacuum ([VacuumBG]),
    -- started and finished at once. rows, sortedrows and blocks are the table's after the vacuum in both rows; times and transaction IDs as in SYS_VACUUM_HISTORY.
    CREATE OR REPLACE VIEW pg_catalog.stl_vacuum AS
    WITH logged AS (
        SELECT l.user_name, l.table_id, l.kind, l.status, l.start_status, l.end_time, l.total_rows, l.sorted_rows, l.blocks,
               coalesce(m.query_id, 0) AS xid, least(coalesce(l.previous_end, m.start_time, l.end_time), l.end_time) AS start_time
          FROM (SELECT v.*, lag(v.end_time) OVER (PARTITION BY v.session_id, v.record_time ORDER BY v.end_time, v.entry_id) AS previous_end,
                       max(v.end_time) OVER (PARTITION BY v.session_id, v.record_time) AS group_end
                  FROM pg_standin.vacuum_log v) l
          LEFT JOIN LATERAL (SELECT q.query_id, q.start_time
                               FROM pg_standin.query_log q
                              WHERE q.session_id = l.session_id
                                AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*vacuum\\M'
                                AND coalesce(q.end_time, q.start_time) BETWEEN l.group_end - interval '1 hour' AND l.group_end + interval '1 hour'
                              ORDER BY abs(extract(epoch FROM coalesce(q.end_time, q.start_time) - l.group_end)), q.query_id DESC
                              LIMIT 1) m ON true)
    SELECT coalesce(u.oid::integer, -1) AS userid, r.xid, r.table_id::integer AS table_id, r.status::character(30) AS status,
           r.total_rows AS rows, least(r.sorted_rows, 2147483647)::integer AS sortedrows, r.blocks, 0 AS max_merge_partitions,
           r.eventtime, 0::bigint AS reclaimable_rows, 0::bigint AS reclaimable_space_mb, 0::bigint AS cutoff_xid, r.is_recluster
      FROM (SELECT l.user_name, l.xid, l.table_id, e.status, l.total_rows, l.sorted_rows, l.blocks, e.at AS eventtime,
                   CASE WHEN l.kind = 'Recluster' THEN 1 ELSE 0 END AS is_recluster
              FROM logged l
             CROSS JOIN LATERAL (VALUES (1, l.start_status, l.start_time), (2, 'Finished'::text, l.end_time)) AS e(step, status, at)
             WHERE l.status <> 'Skipped' OR e.step = 1
            UNION ALL
            SELECT o.rolname::text, 0::bigint, t.table_id, e.status, t.measured_rows,
                   CASE WHEN t.sortkey_count > 0 THEN t.measured_rows ELSE 0 END, t.blocks, v.at, 0
              FROM pg_standin.sys_tables() t
             CROSS JOIN LATERAL (VALUES (t.last_vacuum, false), (t.last_autovacuum, true)) AS v(at, automatic)
             CROSS JOIN LATERAL (VALUES (1, CASE WHEN v.automatic THEN '[VacuumBG] Started Delete Only' ELSE 'Started' END),
                                        (2, CASE WHEN v.automatic THEN '[VacuumBG] Finished' ELSE 'Finished' END)) AS e(step, status)
              LEFT JOIN pg_catalog.pg_roles o ON o.oid = CASE WHEN v.automatic THEN (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb')
                                                              ELSE t.owner_id END
             WHERE v.at IS NOT NULL
               AND (v.automatic OR NOT EXISTS (SELECT FROM pg_standin.vacuum_log c WHERE c.table_id = t.table_id AND c.end_time >= v.at))) r
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = r.user_name
     WHERE pg_standin.sys_sees_view('stl_vacuum');

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_VACUUM_HISTORY.html: each vacuum pg_standin.record_vacuum recorded, of the kind that ran; and each
    -- table's last vacuum the record doesn't cover (FULL, by its owner) and last automatic vacuum (DELETE ONLY, by rdsdb). A recorded vacuum's query and
    -- transaction IDs are the VACUUM's in the query log (0 and NULL when the log doesn't have it), it starts when the VACUUM did or, in a VACUUM of several
    -- tables, when the table before it ended, and ends at the backend's end of the table's vacuum. Rows and blocks are the table's after it; what it reclaimed
    -- isn't kept.
    CREATE OR REPLACE VIEW pg_catalog.sys_vacuum_history AS
    WITH logged AS (
        SELECT l.user_name, l.table_id, l.schema_name, l.table_name, l.kind, l.status, l.end_time, l.record_time, l.total_rows,
               l.sorted_rows, l.blocks, m.query_id, least(coalesce(l.previous_end, m.start_time, l.end_time), l.end_time) AS start_time
          FROM (SELECT v.*, lag(v.end_time) OVER (PARTITION BY v.session_id, v.record_time ORDER BY v.end_time, v.entry_id) AS previous_end,
                       max(v.end_time) OVER (PARTITION BY v.session_id, v.record_time) AS group_end
                  FROM pg_standin.vacuum_log v) l
          LEFT JOIN LATERAL (SELECT q.query_id, q.start_time
                               FROM pg_standin.query_log q
                              WHERE q.session_id = l.session_id
                                AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*vacuum\\M'
                                AND coalesce(q.end_time, q.start_time) BETWEEN l.group_end - interval '1 hour' AND l.group_end + interval '1 hour'
                              ORDER BY abs(extract(epoch FROM coalesce(q.end_time, q.start_time) - l.group_end)), q.query_id DESC
                              LIMIT 1) m ON true)
    SELECT coalesce(u.oid::integer, -1) AS user_id, r.transaction_id, r.query_id, current_database()::text AS database_name,
           r.schema_name, r.table_name, r.table_id::integer AS table_id, r.vacuum_type::bpchar AS vacuum_type, r.is_automatic,
           r.status::bpchar AS status, r.start_time, r.end_time, r.record_time,
           least(pg_standin.sys_microseconds(r.start_time, r.end_time), 2147483647)::integer AS duration,
           r.total_rows AS rows_before_vacuum, r.blocks AS size_before_vacuum, 0::bigint AS reclaimable_rows,
           0::bigint AS reclaimed_rows, 0::bigint AS reclaimed_blocks,
           least(r.sorted_rows, 2147483647)::integer AS sortedrows_before_vacuum, 0 AS sortedrows_after_vacuum
      FROM (SELECT l.user_name, coalesce(l.query_id, 0) AS transaction_id, l.query_id, l.schema_name, l.table_name, l.table_id,
                   l.kind AS vacuum_type, false AS is_automatic, l.status, l.start_time, l.end_time, l.record_time, l.total_rows,
                   l.blocks, l.sorted_rows
              FROM logged l
            UNION ALL
            SELECT o.rolname::text, 0::bigint, NULL::bigint, t.schema_name, t.table_name, t.table_id,
                   CASE WHEN v.automatic THEN 'Delete' ELSE 'Full' END, v.automatic, 'Complete', v.at, v.at, v.at, t.measured_rows,
                   t.blocks, CASE WHEN t.sortkey_count > 0 THEN t.measured_rows ELSE 0 END
              FROM pg_standin.sys_tables() t
             CROSS JOIN LATERAL (VALUES (t.last_vacuum, false), (t.last_autovacuum, true)) AS v(at, automatic)
              LEFT JOIN pg_catalog.pg_roles o ON o.oid = CASE WHEN v.automatic THEN (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb')
                                                              ELSE t.owner_id END
             WHERE v.at IS NOT NULL
               AND (v.automatic OR NOT EXISTS (SELECT FROM pg_standin.vacuum_log c WHERE c.table_id = t.table_id AND c.end_time >= v.at))) r
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = r.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) x
     WHERE x.everyone OR r.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_ANALYZE.html: each table an ANALYZE considered (pg_standin.analyze_log), and each table's last
    -- analyze the log doesn't cover (by its owner) and last automatic analyze. A logged analyze's transaction ID is the ANALYZE's query ID in the query log
    -- (0 when the log doesn't have it); the others' details aren't kept.
    CREATE OR REPLACE VIEW pg_catalog.stl_analyze AS
    WITH logged AS (
        SELECT l.user_name, l.table_id, l.schema_name, l.table_name, l.status, l.total_rows, l.modified_rows, l.threshold_percent,
               l.start_time, l.end_time, l.previous_time, l.predicate_count, coalesce(m.query_id, 0) AS xid,
               greatest(0, l.predicate_count - coalesce(lag(l.predicate_count) OVER (PARTITION BY l.table_id ORDER BY l.entry_id), 0)) AS new_predicates
          FROM pg_standin.analyze_log l
          LEFT JOIN LATERAL (SELECT q.query_id
                               FROM pg_standin.query_log q
                              WHERE q.session_id = l.session_id
                                AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*analyze\\M'
                                AND q.query_text !~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*analyze\\s+compression\\M'
                                AND q.start_time BETWEEN l.statement_time - interval '1 hour' AND l.statement_time + interval '1 hour'
                              ORDER BY abs(extract(epoch FROM q.start_time - l.statement_time)), q.query_id DESC
                              LIMIT 1) m ON true)
    SELECT coalesce(u.oid::integer, -1) AS userid, r.xid, current_database()::character(30) AS database,
           r.table_id::integer AS table_id, r.status::character(15) AS status, r.total_rows AS rows, r.modified_rows,
           r.threshold_percent, r.automatic::character(1) AS is_auto, r.starttime, r.endtime, r.prevtime,
           r.num_predicate_cols, r.num_new_predicate_cols, r.automatic::character(1) AS is_background,
           ''::character(100) AS auto_analyze_phase, r.schema_name::character(128) AS schema_name,
           r.table_name::character(136) AS table_name
      FROM (SELECT l.user_name, l.xid, l.table_id, l.status, l.total_rows, l.modified_rows,
                   trunc(l.threshold_percent)::integer AS threshold_percent, 'f'::text AS automatic, l.start_time AS starttime,
                   l.end_time AS endtime, coalesce(l.previous_time, '2000-01-01 00:00:00'::timestamp) AS prevtime,
                   l.predicate_count AS num_predicate_cols, l.new_predicates AS num_new_predicate_cols, l.schema_name, l.table_name
              FROM logged l
            UNION ALL
            SELECT o.rolname::text, 0::bigint, t.table_id, 'Full'::text, t.measured_rows::double precision, 0::double precision, 10,
                   CASE WHEN v.automatic THEN 't' ELSE 'f' END, v.at, v.at, '2000-01-01 00:00:00'::timestamp, 0, 0, t.schema_name,
                   t.table_name
              FROM pg_standin.sys_tables() t
             CROSS JOIN LATERAL (VALUES (t.last_analyze, false), (t.last_autoanalyze, true)) AS v(at, automatic)
              LEFT JOIN pg_catalog.pg_roles o ON o.oid = CASE WHEN v.automatic THEN (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb')
                                                              ELSE t.owner_id END
             WHERE v.at IS NOT NULL
               AND (v.automatic OR NOT EXISTS (SELECT FROM pg_standin.analyze_log c
                                                WHERE c.table_id = t.table_id AND c.status <> 'Skipped' AND c.end_time >= v.at))) r
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = r.user_name
     WHERE pg_standin.sys_sees_view('stl_analyze');

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_ANALYZE_HISTORY.html: STL_ANALYZE's rows in SYS_ANALYZE_HISTORY's columns: each table an ANALYZE
    -- considered, and each table's last analyze the log doesn't cover and last automatic analyze.
    CREATE OR REPLACE VIEW pg_catalog.sys_analyze_history AS
    WITH logged AS (
        SELECT l.user_name, l.table_id, l.schema_name, l.table_name, l.status, l.total_rows, l.modified_rows, l.threshold_percent,
               l.start_time, l.end_time, l.previous_time, l.predicate_count, coalesce(m.query_id, 0) AS xid,
               greatest(0, l.predicate_count - coalesce(lag(l.predicate_count) OVER (PARTITION BY l.table_id ORDER BY l.entry_id), 0)) AS new_predicates
          FROM pg_standin.analyze_log l
          LEFT JOIN LATERAL (SELECT q.query_id
                               FROM pg_standin.query_log q
                              WHERE q.session_id = l.session_id
                                AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*analyze\\M'
                                AND q.query_text !~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*analyze\\s+compression\\M'
                                AND q.start_time BETWEEN l.statement_time - interval '1 hour' AND l.statement_time + interval '1 hour'
                              ORDER BY abs(extract(epoch FROM q.start_time - l.statement_time)), q.query_id DESC
                              LIMIT 1) m ON true)
    SELECT coalesce(u.oid::integer, -1) AS user_id, r.xid AS transaction_id, current_database()::character(30) AS database_name,
           r.table_name::character(30) AS table_name, r.table_id::integer AS table_id, r.automatic::character(1) AS is_automatic,
           r.status::character(15) AS status, r.starttime AS start_time, r.endtime AS end_time, r.total_rows AS rows,
           r.modified_rows, r.threshold_percent AS analyze_threshold_percent, r.prevtime AS last_analyze_time
      FROM (SELECT l.user_name, l.xid, l.table_id, l.status, l.total_rows, l.modified_rows,
                   trunc(l.threshold_percent)::integer AS threshold_percent, 'f'::text AS automatic, l.start_time AS starttime,
                   l.end_time AS endtime, coalesce(l.previous_time, '2000-01-01 00:00:00'::timestamp) AS prevtime,
                   l.predicate_count AS num_predicate_cols, l.new_predicates AS num_new_predicate_cols, l.schema_name, l.table_name
              FROM logged l
            UNION ALL
            SELECT o.rolname::text, 0::bigint, t.table_id, 'Full'::text, t.measured_rows::double precision, 0::double precision, 10,
                   CASE WHEN v.automatic THEN 't' ELSE 'f' END, v.at, v.at, '2000-01-01 00:00:00'::timestamp, 0, 0, t.schema_name,
                   t.table_name
              FROM pg_standin.sys_tables() t
             CROSS JOIN LATERAL (VALUES (t.last_analyze, false), (t.last_autoanalyze, true)) AS v(at, automatic)
              LEFT JOIN pg_catalog.pg_roles o ON o.oid = CASE WHEN v.automatic THEN (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'rdsdb')
                                                              ELSE t.owner_id END
             WHERE v.at IS NOT NULL
               AND (v.automatic OR NOT EXISTS (SELECT FROM pg_standin.analyze_log c
                                                WHERE c.table_id = t.table_id AND c.status <> 'Skipped' AND c.end_time >= v.at))) r
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = r.user_name
     WHERE pg_standin.sys_sees_view('sys_analyze_history');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SYS_ANALYZE_COMPRESSION_HISTORY.html: each column a compression analysis recommended an encoding for
    -- (pg_standin.compression_log). The transaction ID is the recorded query ID or else the ANALYZE COMPRESSION's in the query log (0 when the log doesn't have it).
    CREATE OR REPLACE VIEW pg_catalog.sys_analyze_compression_history AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, c.start_time, coalesce(c.query_id, m.query_id, 0) AS transaction_id,
           c.table_id::integer AS table_id, c.table_name::character(128) AS table_name, c.column_position,
           c.old_encoding::character(15) AS old_encoding, c.new_encoding::character(15) AS new_encoding, c.mode::character(14) AS mode
      FROM pg_standin.compression_log c
      LEFT JOIN LATERAL (SELECT q.query_id
                           FROM pg_standin.query_log q
                          WHERE c.query_id IS NULL AND q.session_id = c.session_id
                            AND q.query_text ~* E'^(\\s+|--[^\\n]*(\\n|$)|/\\*([^*]|\\*+[^*/])*\\*+/)*analyze\\s+compression\\M'
                            AND q.start_time BETWEEN c.start_time - interval '1 hour' AND c.start_time + interval '1 hour'
                          ORDER BY abs(extract(epoch FROM q.start_time - c.start_time)), q.query_id DESC
                          LIMIT 1) m ON true
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = c.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR c.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_AUTO_WORKER_ACTION.html: the stand-in doesn't change tables' keys by itself, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.svl_auto_worker_action AS
    SELECT NULL::integer AS table_id, NULL::character(32) AS type, NULL::character(128) AS status, NULL::timestamp AS eventtime,
           NULL::integer AS sequence, NULL::character(200) AS previous_state
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SYS_AUTO_TABLE_OPTIMIZATION.html: the stand-in doesn't change tables' keys by itself, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.sys_auto_table_optimization AS
    SELECT NULL::bigint AS transaction_id, NULL::integer AS session_id, NULL::integer AS table_id,
           NULL::character(32) AS alter_table_type, NULL::character(128) AS status, NULL::timestamp AS event_time,
           NULL::character(200) AS alter_from
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_AUTOMATIC_OPTIMIZATION.html: each table's last automatic vacuum (VacuumDelete) and analyze (Analyze), completed.
    CREATE OR REPLACE VIEW pg_catalog.sys_automatic_optimization AS
    SELECT 0 AS session_id, current_database()::character(128) AS database_name, 'table'::character(30) AS object_type,
           t.table_id::text::character(512) AS object_ids, v.task::character(100) AS task_type, 'Completed'::character(50) AS event,
           v.at AS event_time, 'Task completed successfully'::character(512) AS status, ''::character(100) AS compute_type,
           ''::character(512) AS task_details
      FROM pg_standin.sys_tables() t
     CROSS JOIN LATERAL (VALUES ('VacuumDelete', t.last_autovacuum), ('Analyze', t.last_autoanalyze)) AS v(task, at)
     WHERE v.at IS NOT NULL AND pg_standin.sys_sees_view('sys_automatic_optimization');

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_SERVERLESS_USAGE.html: the current minute, with the storage in use; compute isn't metered.
    CREATE OR REPLACE VIEW pg_catalog.sys_serverless_usage AS
    SELECT date_trunc('minute', pg_standin.now_utc()) AS start_time,
           date_trunc('minute', pg_standin.now_utc()) + interval '1 minute' AS end_time, 0::double precision AS compute_seconds,
           0::double precision AS compute_capacity, pg_standin.sys_storage_used()::bigint AS data_storage,
           0::bigint AS cross_region_transferred_data, 0::bigint AS charged_seconds,
           0::bigint AS charged_extra_compute_for_automatic_optimization_seconds
     WHERE pg_standin.sys_sees_view('sys_serverless_usage');

    -- MARK: Loads and unloads

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_LOAD_ERRORS.html: the errors of the stand-in's loads, on slice 0.
    CREATE OR REPLACE VIEW pg_catalog.stl_load_errors AS
    SELECT coalesce(u.oid::integer, -1) AS userid, 0 AS slice, coalesce(e.table_oid::integer, 0) AS tbl,
           coalesce(h.start_time, e.start_time) AS starttime,
           e.session_id AS session, e.query_id::integer AS query, e.file_name::character(256) AS filename, e.line_number,
           e.column_name::character(127) AS colname, e.column_type::character(10) AS type,
           e.column_length::character(10) AS col_length, e.position, e.raw_line::character(1024) AS raw_line,
           e.raw_field_value::character(1024) AS raw_field_value, e.error_code AS err_code,
           e.error_message::character(100) AS err_reason, 0 AS is_partial, 0::bigint AS start_offset, 0::bigint AS copy_job_id
      FROM pg_standin.load_errors e
      LEFT JOIN pg_standin.load_history h ON h.query_id = e.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = e.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR e.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_LOAD_ERROR_DETAIL.html: the errors of the stand-in's loads.
    CREATE OR REPLACE VIEW pg_catalog.sys_load_error_detail AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, e.query_id, e.query_id AS transaction_id, e.session_id,
           coalesce(h.database_name, current_database())::character(64) AS database_name,
           coalesce(e.table_oid::integer, 0) AS table_id, coalesce(h.start_time, e.start_time) AS start_time,
           e.file_name::character(256) AS file_name, e.line_number,
           e.column_name::character(127) AS column_name, e.column_type::character(10) AS column_type,
           e.column_length::character(10) AS column_length, e.position, e.error_code,
           e.error_message::character(512) AS error_message
      FROM pg_standin.load_errors e
      LEFT JOIN pg_standin.load_history h ON h.query_id = e.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = e.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR e.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_LOAD_HISTORY.html: the stand-in's loads, each from its one source.
    CREATE OR REPLACE VIEW pg_catalog.sys_load_history AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, h.query_id, h.query_id AS transaction_id, h.session_id, h.database_name,
           CASE WHEN h.status = 'running' THEN 'running'
                WHEN h.status IN ('success', 'completed', 'complete') THEN 'completed'
                ELSE 'aborted' END AS status,
           h.table_name, h.start_time, h.end_time,
           pg_standin.sys_microseconds(h.start_time, coalesce(h.end_time, v.now)) AS duration, h.data_source,
           CASE WHEN lower(h.file_format) = 'text' THEN 'txt' ELSE lower(h.file_format) END AS file_format,
           h.loaded_rows, h.loaded_bytes, h.source_file_count, h.loaded_bytes AS source_file_bytes,
           h.source_file_count AS file_count_scanned, h.loaded_bytes AS file_bytes_scanned, h.error_count::bigint AS error_count,
           0::bigint AS copy_job_id
      FROM pg_standin.load_history h
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = h.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now OFFSET 0) v
     WHERE v.everyone OR h.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_LOAD_DETAIL.html: each file of the stand-in's loads (pg_standin.load_files), or a load without files
    -- as one file, its data source; ETags and modification times aren't known.
    CREATE OR REPLACE VIEW pg_catalog.sys_load_detail AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, h.query_id::integer AS query_id,
           (CASE WHEN f.query_id IS NULL THEN h.data_source ELSE coalesce(f.file_name, '') END)::character(256) AS file_name,
           least(CASE WHEN f.query_id IS NULL THEN h.loaded_bytes ELSE coalesce(f.bytes, 0) END, 2147483647)::integer AS bytes_scanned,
           least(CASE WHEN f.query_id IS NULL THEN h.loaded_rows + h.error_count ELSE coalesce(f.lines_scanned, 0) END,
                 2147483647)::integer AS lines_scanned,
           coalesce(h.end_time, v.now) AS record_time, 1 AS splits_scanned, h.start_time, h.end_time, ''::character(256) AS file_etag,
           NULL::timestamp AS file_last_modified
      FROM pg_standin.load_history h
      LEFT JOIN pg_standin.load_files f ON f.query_id = h.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = h.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now OFFSET 0) v
     WHERE v.everyone OR h.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_LOAD_COMMITS.html: each file of the stand-in's finished loads (pg_standin.load_files), or a finished
    -- load without files as one file, its data source, on slice 0.
    CREATE OR REPLACE VIEW pg_catalog.stl_load_commits AS
    SELECT coalesce(u.oid::integer, -1) AS userid, h.query_id::integer AS query, 0 AS slice, ''::character(256) AS name,
           (CASE WHEN f.query_id IS NULL THEN h.data_source ELSE coalesce(f.file_name, '') END)::character(256) AS filename,
           0 AS byte_offset,
           least(CASE WHEN f.query_id IS NULL THEN h.loaded_rows + h.error_count ELSE coalesce(f.lines_scanned, 0) END,
                 2147483647)::integer AS lines_scanned,
           0 AS errors, coalesce(h.end_time, h.start_time) AS curtime, 0 AS status,
           (CASE lower(h.file_format) WHEN 'avro' THEN 'Avro' WHEN 'json' THEN 'JSON' WHEN 'orc' THEN 'ORC'
                                      WHEN 'parquet' THEN 'Parquet' ELSE 'Text' END)::character(16) AS file_format, 0 AS is_partial,
           0::bigint AS start_offset, 0::bigint AS copy_job_id
      FROM pg_standin.load_history h
      LEFT JOIN pg_standin.load_files f ON f.query_id = h.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = h.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE (v.everyone OR h.user_name = current_user) AND h.status IN ('success', 'completed', 'complete');

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_COPY_JOB.html: the stand-in runs no COPY jobs, so it's empty.
    CREATE OR REPLACE VIEW pg_catalog.sys_copy_job AS
    SELECT NULL::bigint AS job_id, NULL::character(128) AS job_name, NULL::character(128) AS iam_role,
           NULL::character(256) AS job_text, NULL::integer AS is_auto, NULL::integer AS on_error_suspend
     WHERE false;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_UNLOAD_HISTORY.html: each UNLOAD the front recorded (pg_standin.unload_history; files counted from
    -- pg_standin.unload_files when it gave no count), then the log's other UNLOAD statements, with the destination and format they name and the files
    -- pg_standin.unload_files holds for them.
    CREATE OR REPLACE VIEW pg_catalog.sys_unload_history AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, r.query_id, r.query_id AS transaction_id, r.session_id, r.database_name, r.status,
           r.start_time, r.end_time, pg_standin.sys_microseconds(r.start_time, coalesce(r.end_time, v.now)) AS duration,
           r.file_format, r.compression_type, r.unloaded_location, r.unloaded_rows, r.unloaded_files_count, r.unloaded_files_size,
           r.error_message
      FROM (SELECT h.query_id, h.session_id, h.user_name, coalesce(h.database_name, current_database()) AS database_name,
                   CASE WHEN lower(h.status) = 'running' THEN 'running'
                        WHEN lower(h.status) IN ('completed', 'complete', 'success', 'succeeded') THEN 'completed'
                        WHEN lower(h.status) IN ('aborted', 'failed', 'failure', 'error', 'canceled', 'cancelled') THEN 'aborted'
                        WHEN h.status IS NULL THEN CASE WHEN coalesce(h.error_message, '') <> '' THEN 'aborted'
                                                        WHEN h.end_time IS NULL THEN 'running' ELSE 'completed' END
                        ELSE 'unknown' END AS status,
                   h.start_time, h.end_time,
                   CASE lower(h.file_format) WHEN 'csv' THEN 'CSV' WHEN 'json' THEN 'JSON' WHEN 'parquet' THEN 'Parquet' ELSE 'Text' END AS file_format,
                   upper(coalesce(h.compression_type, '')) AS compression_type, coalesce(h.location, '') AS unloaded_location,
                   coalesce(h.unloaded_rows, 0) AS unloaded_rows, coalesce(h.unloaded_files_count, f.files, 0) AS unloaded_files_count,
                   coalesce(h.unloaded_files_size, f.bytes, 0) AS unloaded_files_size, coalesce(h.error_message, '') AS error_message
              FROM pg_standin.unload_history h
              LEFT JOIN LATERAL (SELECT nullif(count(*), 0) AS files, sum(x.transfer_size)::bigint AS bytes
                                   FROM pg_standin.unload_files x WHERE x.query_id = h.query_id) f ON true
            UNION ALL
            SELECT q.query_id, q.session_id, q.user_name, q.database_name,
                   CASE q.status WHEN 'running' THEN 'running' WHEN 'success' THEN 'completed' ELSE 'aborted' END,
                   q.start_time, q.end_time,
                   CASE WHEN p.options ~ E'\\mPARQUET\\M' THEN 'Parquet' WHEN p.options ~ E'\\mJSON\\M' THEN 'JSON'
                        WHEN p.options ~ E'\\mCSV\\M' THEN 'CSV' ELSE 'Text' END,
                   coalesce(substring(p.options from E'\\m(GZIP|BZIP2|ZSTD)\\M'), ''), coalesce(p.location, ''),
                   coalesce(q.returned_rows, 0), coalesce(f.files, 0), coalesce(f.bytes, 0), coalesce(q.error_message, '')
              FROM pg_standin.query_log q
             CROSS JOIN LATERAL pg_standin.sys_unload_parts(q.query_text) p
              LEFT JOIN LATERAL (SELECT count(*) AS files, sum(x.transfer_size)::bigint AS bytes
                                   FROM pg_standin.unload_files x WHERE x.query_id = q.query_id) f ON true
             WHERE q.text_query_type = 'UNLOAD'
               AND NOT EXISTS (SELECT FROM pg_standin.unload_history h WHERE h.query_id = q.query_id)) r
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = r.user_name
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone, pg_standin.now_utc() AS now OFFSET 0) v
     WHERE v.everyone OR r.user_name = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_UNLOAD_DETAIL.html: each file the stand-in's UNLOADs wrote (pg_standin.unload_files), with the
    -- UNLOAD's session and times (the file's own when the front didn't record the UNLOAD).
    CREATE OR REPLACE VIEW pg_catalog.sys_unload_detail AS
    SELECT coalesce(u.oid::integer, -1) AS user_id, f.query_id::integer AS query_id, coalesce(h.session_id, q.session_id) AS session_id,
           f.query_id AS transaction_id, coalesce(f.path, '')::character(1280) AS file_name,
           coalesce(h.start_time, f.start_time, q.start_time) AS start_time, coalesce(h.end_time, f.end_time, q.end_time) AS end_time,
           coalesce(f.line_count, 0) AS line_count, coalesce(f.transfer_size, 0) AS transfer_size,
           (CASE lower(coalesce(f.file_format, h.file_format)) WHEN 'csv' THEN 'CSV' WHEN 'json' THEN 'JSON' WHEN 'parquet' THEN 'Parquet'
                                                               ELSE 'Text' END)::character(10) AS file_format
      FROM pg_standin.unload_files f
      LEFT JOIN pg_standin.unload_history h ON h.query_id = f.query_id
      LEFT JOIN pg_standin.query_log q ON q.query_id = f.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = coalesce(h.user_name, q.user_name)
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE v.everyone OR coalesce(h.user_name, q.user_name) = current_user;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_UNLOAD_LOG.html: SYS_UNLOAD_DETAIL's files on slice 0, for the provisioned cluster's UNLOADs (those
    -- the query log doesn't place on Serverless).
    CREATE OR REPLACE VIEW pg_catalog.stl_unload_log AS
    SELECT coalesce(u.oid::integer, -1) AS userid, f.query_id::integer AS query, 0 AS slice, coalesce(h.session_id, q.session_id, 0) AS pid,
           coalesce(f.path, '')::character(1280) AS path, coalesce(h.start_time, f.start_time, q.start_time) AS start_time,
           coalesce(h.end_time, f.end_time, q.end_time) AS end_time, coalesce(f.line_count, 0) AS line_count,
           coalesce(f.transfer_size, 0) AS transfer_size,
           (CASE lower(coalesce(f.file_format, h.file_format)) WHEN 'csv' THEN 'CSV' WHEN 'json' THEN 'JSON' WHEN 'parquet' THEN 'Parquet'
                                                               ELSE 'Text' END)::character(10) AS file_format,
           f.query_id AS user_query_id, f.query_id AS transaction_id
      FROM pg_standin.unload_files f
      LEFT JOIN pg_standin.unload_history h ON h.query_id = f.query_id
      LEFT JOIN pg_standin.query_log q ON q.query_id = f.query_id
      LEFT JOIN pg_catalog.pg_roles u ON u.rolname = coalesce(h.user_name, q.user_name)
     CROSS JOIN (SELECT pg_standin.sees_all_rows(current_user, 'user') AS everyone OFFSET 0) v
     WHERE (v.everyone OR coalesce(h.user_name, q.user_name) = current_user) AND coalesce(q.deployment, 'provisioned') = 'provisioned';
    GRANT SELECT ON pg_catalog.sys_unload_detail, pg_catalog.stl_unload_log TO PUBLIC;

    -- MARK: Grants

    GRANT SELECT ON pg_catalog.sys_query_history, pg_catalog.sys_query_text, pg_catalog.sys_child_query_text,
                    pg_catalog.sys_query_detail, pg_catalog.sys_query_explain, pg_catalog.stl_query, pg_catalog.stl_querytext,
                    pg_catalog.stl_ddltext, pg_catalog.stl_utilitytext, pg_catalog.svl_statementtext, pg_catalog.svl_qlog,
                    pg_catalog.stv_recents, pg_catalog.stv_inflight, pg_catalog.stl_error, pg_catalog.stl_explain,
                    pg_catalog.stl_plan_info, pg_catalog.svl_query_summary, pg_catalog.svl_query_report,
                    pg_catalog.svl_query_metrics_summary, pg_catalog.svl_multi_statement_violations, pg_catalog.svl_terminate,
                    pg_catalog.stv_sessions, pg_catalog.sys_session_history, pg_catalog.stv_locks, pg_catalog.svv_transactions,
                    pg_catalog.stl_tr_conflict, pg_catalog.sys_transaction_history, pg_catalog.stv_db_isolation_level,
                    pg_catalog.sys_connection_log, pg_catalog.stl_connection_log, pg_catalog.sys_userlog, pg_catalog.stl_userlog,
                    pg_catalog.stv_wlm_query_state, pg_catalog.stv_wlm_query_queue_state, pg_catalog.stv_wlm_service_class_config,
                    pg_catalog.stv_wlm_service_class_state, pg_catalog.stv_wlm_classification_config,
                    pg_catalog.stv_wlm_qmr_config, pg_catalog.stl_wlm_query, pg_catalog.svv_table_info,
                    pg_catalog.svv_alter_table_recommendations, pg_catalog.svv_tables_space_usage, pg_catalog.stv_partitions,
                    pg_catalog.stv_node_storage_capacity, pg_catalog.stv_tbl_perm, pg_catalog.stv_blocklist,
                    pg_catalog.svv_diskusage, pg_catalog.svv_vacuum_progress, pg_catalog.svv_vacuum_summary,
                    pg_catalog.stl_vacuum, pg_catalog.sys_vacuum_history, pg_catalog.stl_analyze, pg_catalog.sys_analyze_history,
                    pg_catalog.sys_analyze_compression_history, pg_catalog.svl_auto_worker_action,
                    pg_catalog.sys_auto_table_optimization, pg_catalog.sys_automatic_optimization, pg_catalog.sys_serverless_usage,
                    pg_catalog.stl_load_errors, pg_catalog.sys_load_error_detail, pg_catalog.sys_load_history,
                    pg_catalog.sys_load_detail, pg_catalog.stl_load_commits, pg_catalog.sys_copy_job, pg_catalog.sys_unload_history
          TO PUBLIC;
    """#)
}
