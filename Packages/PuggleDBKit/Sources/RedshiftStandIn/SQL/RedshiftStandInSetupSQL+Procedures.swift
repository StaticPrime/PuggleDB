extension RedshiftStandInSetupSQL {
    /// The functions and procedures the rewriter and the install call: refusals that fail a transaction block the way
    /// Redshift's errors do, CANCEL, and the configuration's groups, roles and identity providers.
    static let procedures = Part(name: "procedures", sql: #"""
    -- MARK: Refusals

    -- Raises a refusal in the backend, after its INFO notices, so a transaction block fails as it would on Redshift.
    -- PL/pgSQL refuses NULL options, so each combination of detail and hint has its own RAISE.
    CREATE OR REPLACE FUNCTION pg_standin.refuse(error_code text, error_message text, error_detail text, error_hint text,
                                                 info_notices text[]) RETURNS void
        LANGUAGE plpgsql
        AS $f$
        DECLARE
            notice text;
        BEGIN
            FOREACH notice IN ARRAY coalesce(info_notices, ARRAY[]::text[]) LOOP
                RAISE INFO USING MESSAGE = notice;
            END LOOP;
            IF error_detail IS NULL AND error_hint IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = error_code, MESSAGE = error_message;
            ELSIF error_hint IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = error_code, MESSAGE = error_message, DETAIL = error_detail;
            ELSIF error_detail IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = error_code, MESSAGE = error_message, HINT = error_hint;
            ELSE
                RAISE EXCEPTION USING ERRCODE = error_code, MESSAGE = error_message, DETAIL = error_detail, HINT = error_hint;
            END IF;
        END
        $f$;

    -- MARK: CANCEL

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CANCEL.html: cancels the statement the session with this process
    -- ID is running. Users cancel their own sessions' statements; superusers and holders of the CANCEL system
    -- privilege anyone's. The stand-in's own connections aren't sessions anyone can see.
    CREATE OR REPLACE PROCEDURE pg_standin.cancel(process integer)
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            owner_name text;
        BEGIN
            SELECT a.usename INTO owner_name FROM pg_stat_activity a
             WHERE a.pid = process AND a.backend_type = 'client backend' AND NOT pg_standin.is_hidden_role(a.usename::text);
            IF owner_name IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = 'XX000',
                    MESSAGE = format('Session %s does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details.', process);
            END IF;
            IF owner_name <> session_user AND NOT pg_standin.has_system_privilege(session_user, 'CANCEL') THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'must be superuser to signal other server processes';
            END IF;
            PERFORM pg_cancel_backend(process);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/PG_CANCEL_BACKEND.html: CANCEL as a function ("functionally
    -- equivalent"), giving 1 once it signalled. STRICT: a NULL argument gives NULL and signals nothing.
    CREATE OR REPLACE FUNCTION pg_standin.pg_cancel_backend(process integer) RETURNS integer
        LANGUAGE plpgsql STRICT SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        BEGIN
            CALL pg_standin.cancel(process);
            RETURN 1;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/PG_TERMINATE_BACKEND.html: ends the session with this process ID,
    -- waiting up to 5 s for it to go, so its transaction has rolled back and its locks are gone when this gives 1. Users
    -- end their own sessions, superusers anyone's; the stand-in's own connections aren't sessions anyone can see.
    -- STRICT: a NULL argument gives NULL and ends nothing.
    CREATE OR REPLACE FUNCTION pg_standin.pg_terminate_backend(process integer) RETURNS integer
        LANGUAGE plpgsql STRICT SECURITY DEFINER SET search_path = pg_catalog SET client_min_messages = error
        AS $f$
        DECLARE
            owner_name text;
        BEGIN
            SELECT a.usename INTO owner_name FROM pg_stat_activity a
             WHERE a.pid = process AND a.backend_type = 'client backend' AND NOT pg_standin.is_hidden_role(a.usename::text);
            IF owner_name IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = 'XX000',
                    MESSAGE = format('Session %s does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details.', process);
            END IF;
            IF owner_name <> session_user AND NOT pg_standin.is_superuser(session_user) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'must be superuser to signal other server processes';
            END IF;
            PERFORM pg_terminate_backend(process, 5000);
            RETURN 1;
        END
        $f$;

    -- MARK: Seeding

    -- Makes a configured group or role, or brings it up to date: a role that can't sign in, marked as what it is to
    -- Redshift, with `members` (users that exist) in it.
    CREATE OR REPLACE FUNCTION pg_standin.seed_principal(principal_name text, kind text, members text[]) RETURNS void
        LANGUAGE plpgsql SET search_path = pg_catalog
        AS $f$
        DECLARE
            member_name text;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = principal_name) THEN
                EXECUTE format('CREATE ROLE %I NOLOGIN', principal_name);
            END IF;
            PERFORM pg_standin.set_role_setting(principal_name, 'principal', kind);
            FOREACH member_name IN ARRAY coalesce(members, ARRAY[]::text[]) LOOP
                IF EXISTS (SELECT FROM pg_roles WHERE rolname = member_name)
                   AND NOT EXISTS (SELECT FROM pg_auth_members m
                                     JOIN pg_roles r ON r.oid = m.roleid JOIN pg_roles u ON u.oid = m.member
                                    WHERE r.rolname = principal_name AND u.rolname = member_name) THEN
                    EXECUTE format('GRANT %I TO %I', principal_name, member_name);
                END IF;
            END LOOP;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.seed_principal(text, text, text[]) FROM PUBLIC;

    -- Adds a configured identity provider ({name, type, namespace, params, enabled}) to the cluster's registry, unless
    -- one of its name is there: an ALTER IDENTITY PROVIDER made since stays.
    CREATE OR REPLACE FUNCTION pg_standin.seed_identity_provider(attributes text) RETURNS void
        LANGUAGE plpgsql SET search_path = pg_catalog
        AS $f$
        DECLARE
            provider jsonb := attributes::jsonb;
            registry jsonb := coalesce(pg_standin.cluster_setting('identity_providers')::jsonb, '[]'::jsonb);
        BEGIN
            IF EXISTS (SELECT FROM jsonb_array_elements(registry) AS p WHERE p->>'name' = provider->>'name') THEN
                RETURN;
            END IF;
            PERFORM pg_standin.set_role_setting('rdsdb', 'identity_providers', (registry || jsonb_build_array(provider))::text);
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.seed_identity_provider(text) FROM PUBLIC;

    -- MARK: What the rewriter records

    -- Each function below goes right after the PostgreSQL statement it completes, in the same Query, and checks its
    -- caller (session_user) itself. A JSON argument's member left out is left as it is; JSON null resets it.

    -- A column of a table by its name, for a layout; 42703 when it isn't there.
    CREATE OR REPLACE FUNCTION pg_standin.layout_column(table_id regclass, column_name text) RETURNS smallint
        LANGUAGE plpgsql STABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
            column_number smallint;
        BEGIN
            SELECT a.attnum INTO column_number FROM pg_attribute a
             WHERE a.attrelid = table_id AND a.attname = column_name AND a.attnum > 0 AND NOT a.attisdropped;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42703', MESSAGE = format('column "%s" does not exist', column_name);
            END IF;
            RETURN column_number;
        END
        $f$;

    -- A column of a table for a layout, given by name (a JSON string) or, for CREATE TABLE AS, by position (a JSON
    -- number, 1 for the first column: https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_TABLE_AS.html gives
    -- DISTKEY "a column name or positional number", and r_CTAS_examples.html writes SORTKEY (1,3) the same way). A
    -- position past the last column is 42P10 (the wording is the stand-in's own; Redshift's isn't documented).
    CREATE OR REPLACE FUNCTION pg_standin.layout_column_ref(table_id regclass, column_ref jsonb) RETURNS smallint
        LANGUAGE plpgsql STABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
            column_number smallint;
            place numeric;
        BEGIN
            IF jsonb_typeof(column_ref) <> 'number' THEN
                RETURN pg_standin.layout_column(table_id, column_ref #>> '{}');
            END IF;
            place := (column_ref #>> '{}')::numeric;
            IF place = trunc(place) AND place BETWEEN 1 AND 1600 THEN
                SELECT a.attnum INTO column_number FROM pg_attribute a
                 WHERE a.attrelid = table_id AND a.attnum > 0 AND NOT a.attisdropped
                 ORDER BY a.attnum OFFSET place::integer - 1 LIMIT 1;
            END IF;
            IF column_number IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = '42P10', MESSAGE = format('column position %s is out of range', column_ref #>> '{}');
            END IF;
            RETURN column_number;
        END
        $f$;

    -- An ENCODE name as stored (lower case), or 22023 when Redshift has no such encoding
    -- (https://docs.aws.amazon.com/redshift/latest/dg/c_Compression_encodings.html).
    CREATE OR REPLACE FUNCTION pg_standin.checked_encoding(encoding_name text) RETURNS text
        LANGUAGE plpgsql IMMUTABLE
        AS $f$
        BEGIN
            IF lower(encoding_name) IS NULL OR lower(encoding_name) NOT IN ('raw', 'az64', 'bytedict', 'delta', 'delta32k', 'lzo', 'mostly8',
                                                                           'mostly16', 'mostly32', 'runlength', 'text255', 'text32k', 'zstd') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid encoding type "%s"', encoding_name);
            END IF;
            RETURN lower(encoding_name);
        END
        $f$;

    -- Whether a user acts as a role: is it, belongs to it, or is a superuser.
    CREATE OR REPLACE FUNCTION pg_standin.caller_acts_as(caller text, role_id oid) RETURNS boolean
        LANGUAGE sql STABLE SET search_path = pg_catalog
        AS $f$
            SELECT CASE WHEN EXISTS (SELECT FROM pg_roles r WHERE r.rolname = caller)
                             AND EXISTS (SELECT FROM pg_roles r WHERE r.oid = role_id)
                        THEN pg_has_role(caller, role_id, 'USAGE') ELSE false END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_TABLE_NEW.html and r_ALTER_TABLE.html: a table's
    -- distribution style and key, sort key, BACKUP and encodings. `layout` members: diststyle (AUTO, EVEN, KEY, ALL),
    -- distkey (a column; makes the style KEY), sortkey_style (AUTO, COMPOUND, INTERLEAVED, NONE; AUTO keeps the sort
    -- key's columns, as ALTER SORTKEY AUTO "preserves the existing sort key", and NONE removes them), sortkey (columns
    -- in order; COMPOUND unless sortkey_style says), backup, encode_auto (the columns keep their encodings: ENCODE AUTO
    -- "preserves the initial encode types that you specify", and ALTER ENCODE AUTO "preserves the existing encoding
    -- type of the columns"), encodings ({column: encoding}; any of them turns ENCODE AUTO off unless encode_auto is
    -- given). A column is a name or, as CREATE TABLE AS takes it, a position (see layout_column_ref). Members it doesn't
    -- know are left alone. The table's owner, a superuser or a holder of ALTER TABLE may set it.
    CREATE OR REPLACE FUNCTION pg_standin.set_table_layout(table_id regclass, layout text, is_alter boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(layout, '{}')::jsonb;
            owner_id oid;
            table_name text;
            is_temporary boolean;
            current_layout pg_standin.table_attributes;
            interleaved boolean;
            style text;
            key_number smallint;
            sort_numbers smallint[];
            entry record;
        BEGIN
            SELECT c.relowner, c.relname, c.relpersistence = 't' INTO owner_id, table_name, is_temporary FROM pg_class c
             WHERE c.oid = table_id AND c.relkind IN ('r', 'p', 'm');
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42809',
                    MESSAGE = format('"%s" is not a table', coalesce((SELECT c.relname FROM pg_class c WHERE c.oid = table_id)::text, table_id::text));
            END IF;
            IF NOT (pg_standin.caller_acts_as(caller, owner_id) OR pg_standin.has_system_privilege(caller, 'ALTER TABLE')) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of relation %s', table_name);
            END IF;
            -- r_ALTER_TABLE.html's limits: ALTER DISTSTYLE ALL or EVEN "is not supported for tables with interleaved sort
            -- keys and temporary tables"; ALTER DISTKEY "is not supported for tables with interleaved sort keys"; ALTER
            -- SORTKEY, AUTO too, "isn't supported for temporary tables", and "you can't alter a compound sort key to an
            -- interleaved sort key" (ALTER takes only [COMPOUND] SORTKEY, AUTO and NONE); ALTER COLUMN … ENCODE can't
            -- give a column the encoding it has, nor change one "in a table with an interleaved sortkey". Redshift's
            -- words for these aren't documented: the messages are the stand-in's own. The distribution checks see the
            -- sort key the same ALTER leaves, as ALTER SORTKEY with ALTER DISTKEY or ALTER DISTSTYLE ALL (combinations the
            -- page lists) changes the sort key too; whether Redshift takes them on an interleaved table is inferred.
            IF is_alter THEN
                current_layout := pg_standin.attributes_of(table_id);
                interleaved := CASE WHEN changes ? 'sortkey' OR changes ? 'sortkey_style'
                                    THEN coalesce(upper(changes ->> 'sortkey_style') = 'INTERLEAVED', false)
                                    ELSE current_layout.sortkey_style = 'INTERLEAVED' END;
                style := upper(changes ->> 'diststyle');
                IF style IN ('ALL', 'EVEN') AND interleaved THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000',
                        MESSAGE = format('ALTER DISTSTYLE %s is not supported for tables with interleaved sort keys', style);
                END IF;
                IF style IN ('ALL', 'EVEN') AND is_temporary THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = format('ALTER DISTSTYLE %s is not supported for temporary tables', style);
                END IF;
                IF (style = 'KEY' OR jsonb_typeof(changes -> 'distkey') IN ('string', 'number')) AND interleaved THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'ALTER DISTKEY is not supported for tables with interleaved sort keys';
                END IF;
                IF (changes ? 'sortkey' OR changes ? 'sortkey_style') AND is_temporary THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'ALTER SORTKEY is not supported for temporary tables';
                END IF;
                IF upper(changes ->> 'sortkey_style') = 'INTERLEAVED' THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000',
                        MESSAGE = 'ALTER SORTKEY can''t make an interleaved sort key: a sort key can become compound, AUTO or NONE';
                END IF;
                IF jsonb_typeof(changes -> 'encodings') = 'object' THEN
                    IF current_layout.sortkey_style = 'INTERLEAVED' THEN
                        RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = 'ALTER COLUMN ENCODE is not supported for tables with interleaved sort keys';
                    END IF;
                    FOR entry IN SELECT e.key, pg_standin.checked_encoding(e.value) AS value FROM jsonb_each_text(changes -> 'encodings') AS e LOOP
                        IF pg_standin.column_encoding(table_id, pg_standin.layout_column(table_id, entry.key)) = entry.value THEN
                            RAISE EXCEPTION USING ERRCODE = '22023',
                                MESSAGE = format('column "%s" is already encoded as %s', entry.key, upper(entry.value));
                        END IF;
                    END LOOP;
                END IF;
            END IF;
            INSERT INTO pg_standin.table_attributes (reloid) VALUES (table_id) ON CONFLICT (reloid) DO NOTHING;
            IF changes ? 'diststyle' THEN
                style := upper(changes ->> 'diststyle');
                IF style IS NULL OR style NOT IN ('AUTO', 'EVEN', 'KEY', 'ALL') THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid distribution style "%s"', changes ->> 'diststyle');
                END IF;
                UPDATE pg_standin.table_attributes
                   SET diststyle = style,
                       effective_diststyle = CASE style WHEN 'AUTO' THEN 'ALL' ELSE style END,
                       distkey = CASE WHEN style = 'KEY' THEN distkey END
                 WHERE reloid = table_id;
            END IF;
            IF changes ? 'distkey' THEN
                IF jsonb_typeof(changes -> 'distkey') = 'null' THEN
                    UPDATE pg_standin.table_attributes
                       SET distkey = NULL,
                           diststyle = CASE WHEN diststyle = 'KEY' THEN 'AUTO' ELSE diststyle END,
                           effective_diststyle = CASE WHEN diststyle = 'KEY' THEN 'ALL' ELSE effective_diststyle END
                     WHERE reloid = table_id;
                ELSE
                    key_number := pg_standin.layout_column_ref(table_id, changes -> 'distkey');
                    UPDATE pg_standin.table_attributes SET distkey = key_number, diststyle = 'KEY', effective_diststyle = 'KEY'
                     WHERE reloid = table_id;
                END IF;
            END IF;
            IF changes ? 'sortkey_style' THEN
                style := upper(changes ->> 'sortkey_style');
                IF style IS NULL OR style NOT IN ('AUTO', 'COMPOUND', 'INTERLEAVED', 'NONE') THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid sort key style "%s"', changes ->> 'sortkey_style');
                END IF;
            ELSE
                style := NULL;
            END IF;
            IF changes ? 'sortkey' AND jsonb_typeof(changes -> 'sortkey') = 'array' THEN
                SELECT coalesce(array_agg(pg_standin.layout_column_ref(table_id, k.element) ORDER BY k.position), '{}')
                  INTO sort_numbers
                  FROM jsonb_array_elements(changes -> 'sortkey') WITH ORDINALITY AS k(element, position);
                UPDATE pg_standin.table_attributes
                   SET sortkey = sort_numbers,
                       sortkey_style = CASE WHEN cardinality(sort_numbers) = 0 THEN coalesce(style, 'NONE')
                                            WHEN style IN ('COMPOUND', 'INTERLEAVED') THEN style ELSE 'COMPOUND' END
                 WHERE reloid = table_id;
                -- r_ALTER_TABLE.html: "When you alter a column to choose it as a sort key, the column's compression is
                -- changed to RAW compression (no compression)."
                IF is_alter THEN
                    UPDATE pg_standin.column_attributes SET encoding = 'raw'
                     WHERE reloid = table_id AND attnum = ANY (sort_numbers) AND encoding <> 'raw';
                END IF;
            ELSIF changes ? 'sortkey' OR style IS NOT NULL THEN
                UPDATE pg_standin.table_attributes
                   SET sortkey_style = coalesce(style, 'NONE'),
                       sortkey = CASE WHEN coalesce(style, 'NONE') = 'NONE' THEN '{}' ELSE sortkey END
                 WHERE reloid = table_id;
            END IF;
            IF changes ? 'backup' THEN
                UPDATE pg_standin.table_attributes SET backup = coalesce((changes ->> 'backup')::boolean, true) WHERE reloid = table_id;
            END IF;
            IF changes ? 'encodings' AND jsonb_typeof(changes -> 'encodings') = 'object' THEN
                FOR entry IN SELECT e.key, pg_standin.checked_encoding(e.value) AS value FROM jsonb_each_text(changes -> 'encodings') AS e LOOP
                    key_number := pg_standin.layout_column(table_id, entry.key);
                    INSERT INTO pg_standin.column_attributes (reloid, attnum, encoding) VALUES (table_id, key_number, entry.value)
                        ON CONFLICT (reloid, attnum) DO UPDATE SET encoding = excluded.encoding;
                END LOOP;
                IF NOT changes ? 'encode_auto' AND EXISTS (SELECT FROM jsonb_object_keys(changes -> 'encodings')) THEN
                    UPDATE pg_standin.table_attributes SET encode_auto = false WHERE reloid = table_id;
                END IF;
            END IF;
            IF changes ? 'encode_auto' THEN
                UPDATE pg_standin.table_attributes SET encode_auto = coalesce((changes ->> 'encode_auto')::boolean, true) WHERE reloid = table_id;
            END IF;
            IF is_alter THEN
                UPDATE pg_standin.table_attributes SET altered_at = pg_standin.now_utc() WHERE reloid = table_id;
            END IF;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_TABLE_NEW.html: "Distribution style, sort keys, BACKUP,
    -- and NULL properties are inherited by LIKE tables", and performing-a-deep-copy.html: "The new table inherits the
    -- encoding, distribution key, sort key, and not-null attributes of the parent table." A table made with LIKE takes
    -- its parent's distribution style and key, sort key (style and columns), BACKUP, ENCODE AUTO and the encodings its
    -- columns were given, columns matched by name. A parent that's gone leaves the defaults.
    CREATE OR REPLACE FUNCTION pg_standin.like_layout(table_id oid, parent_id oid) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            parent pg_standin.table_attributes;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_class c WHERE c.oid = parent_id) THEN
                RETURN;
            END IF;
            parent := pg_standin.attributes_of(parent_id);
            INSERT INTO pg_standin.table_attributes (reloid) VALUES (table_id) ON CONFLICT (reloid) DO NOTHING;
            UPDATE pg_standin.table_attributes
               SET diststyle = parent.diststyle,
                   effective_diststyle = parent.effective_diststyle,
                   distkey = (SELECT c.attnum FROM pg_attribute p
                                JOIN pg_attribute c ON c.attrelid = table_id AND c.attname = p.attname AND c.attnum > 0 AND NOT c.attisdropped
                               WHERE p.attrelid = parent_id AND p.attnum = parent.distkey),
                   sortkey_style = parent.sortkey_style,
                   sortkey = coalesce((SELECT array_agg(c.attnum ORDER BY k.place)
                                         FROM unnest(parent.sortkey) WITH ORDINALITY AS k(attnum, place)
                                         JOIN pg_attribute p ON p.attrelid = parent_id AND p.attnum = k.attnum
                                         JOIN pg_attribute c ON c.attrelid = table_id AND c.attname = p.attname AND c.attnum > 0
                                                            AND NOT c.attisdropped), '{}'),
                   backup = parent.backup,
                   encode_auto = parent.encode_auto
             WHERE reloid = table_id;
            INSERT INTO pg_standin.column_attributes (reloid, attnum, encoding)
            SELECT table_id, c.attnum, e.encoding
              FROM pg_standin.column_attributes e
              JOIN pg_attribute p ON p.attrelid = parent_id AND p.attnum = e.attnum
              JOIN pg_attribute c ON c.attrelid = table_id AND c.attname = p.attname AND c.attnum > 0 AND NOT c.attisdropped
             WHERE e.reloid = parent_id
            ON CONFLICT (reloid, attnum) DO UPDATE SET encoding = excluded.encoding;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.like_layout(oid, oid) FROM PUBLIC;

    -- What the rewriter sets in pg_standin.pending_layout (with set_config, local to the transaction) just before a
    -- CREATE TABLE, CREATE TABLE AS, SELECT INTO or ALTER TABLE … ADD COLUMN it forwards, so the statement keeps its
    -- own error positions and command tag. The ddl_command_end trigger calls this for each table the statement made
    -- or altered, until one takes it; true when it was for `table_id`. `pending` members:
    -- - table, and schema when the statement named one (pg_temp for a temporary table): the table it's for, as stored;
    -- - set_table_layout's members, applied as set_table_layout applies them (is_alter for ALTER TABLE);
    -- - like: the OID of LIKE's parent (a number, or its digits as a string, as json_build_object writes an oid),
    --   whose layout a new table takes (like_layout); null when there's no parent;
    -- - add_column and encoding: ALTER TABLE … ADD COLUMN … ENCODE, the new column's encoding, which leaves ENCODE AUTO
    --   as it is (r_ALTER_TABLE.html: "Adding or dropping a column with an ENCODE setting" doesn't affect it).
    CREATE OR REPLACE FUNCTION pg_standin.apply_pending_layout(table_id oid, pending jsonb, is_alter boolean) RETURNS boolean
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            layout jsonb := pending - ARRAY['table', 'schema', 'like', 'add_column', 'encoding'];
            column_number smallint;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                            WHERE c.oid = table_id AND c.relname = pending ->> 'table'
                              AND (pending ->> 'schema' IS NULL OR n.nspname = pending ->> 'schema'
                                   OR (pending ->> 'schema' = 'pg_temp' AND c.relnamespace = pg_my_temp_schema()))) THEN
                RETURN false;
            END IF;
            IF NOT is_alter AND pending ->> 'like' ~ '^[0-9]+$' THEN
                PERFORM pg_standin.like_layout(table_id, (pending ->> 'like')::oid);
            END IF;
            IF is_alter AND pending ->> 'add_column' IS NOT NULL AND pending ->> 'encoding' IS NOT NULL THEN
                column_number := pg_standin.layout_column(table_id, pending ->> 'add_column');
                INSERT INTO pg_standin.column_attributes (reloid, attnum, encoding)
                VALUES (table_id, column_number, pg_standin.checked_encoding(pending ->> 'encoding'))
                    ON CONFLICT (reloid, attnum) DO UPDATE SET encoding = excluded.encoding;
            END IF;
            IF EXISTS (SELECT FROM jsonb_object_keys(layout)) THEN
                PERFORM pg_standin.set_table_layout(table_id, layout::text, is_alter);
            END IF;
            RETURN true;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.apply_pending_layout(oid, jsonb, boolean) FROM PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_TABLE.html (ALTER COLUMN … TYPE): what Redshift won't
    -- resize, which the rewriter checks before it forwards ALTER COLUMN c TYPE varchar(n) or varbyte(n): a column that
    -- isn't VARCHAR ("This clause only supports altering the size of a VARCHAR data type") or VARBYTE
    -- (r_ALTER_TABLE_examples_basic.html alters a VARBYTE column's size the same way), one encoded BYTEDICT, RUNLENGTH,
    -- TEXT255 or TEXT32K, one with a default value, and one in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint,
    -- informational keys included. Each is 0A000: the first in the words Redshift is reported to give, which aren't on
    -- AWS's pages, the others in the stand-in's own. 42703 when the column isn't there. Whether the data fits the new
    -- size is left to the ALTER itself.
    CREATE OR REPLACE FUNCTION pg_standin.check_varchar_resize(table_id regclass, column_name text) RETURNS void
        LANGUAGE plpgsql STABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
            column_number smallint := pg_standin.layout_column(table_id, column_name);
            column_type oid;
            has_default boolean;
            encoding_name text;
        BEGIN
            SELECT a.atttypid, a.atthasdef INTO column_type, has_default FROM pg_attribute a
             WHERE a.attrelid = table_id AND a.attnum = column_number;
            IF column_type NOT IN ('character varying'::regtype, 'varbyte'::regtype) THEN
                RAISE EXCEPTION USING ERRCODE = '0A000',
                    MESSAGE = format('cannot alter column "%s" of relation "%s"', column_name,
                                     (SELECT c.relname FROM pg_class c WHERE c.oid = table_id));
            END IF;
            encoding_name := pg_standin.column_encoding(table_id, column_number);
            IF encoding_name IN ('bytedict', 'runlength', 'text255', 'text32k') THEN
                RAISE EXCEPTION USING ERRCODE = '0A000',
                    MESSAGE = format('can''t alter column "%s", which is encoded %s', column_name, upper(encoding_name));
            END IF;
            IF has_default THEN
                RAISE EXCEPTION USING ERRCODE = '0A000', MESSAGE = format('can''t alter column "%s", which has a default value', column_name);
            END IF;
            IF EXISTS (SELECT FROM pg_constraint k
                        WHERE k.contype IN ('p', 'u', 'f')
                          AND ((k.conrelid = table_id AND column_number = ANY (k.conkey))
                               OR (k.contype = 'f' AND k.confrelid = table_id AND column_number = ANY (k.confkey)))) THEN
                RAISE EXCEPTION USING ERRCODE = '0A000',
                    MESSAGE = format('can''t alter column "%s", which is in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint', column_name);
            END IF;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_VIEW.html and materialized-view-create-sql-command.html:
    -- what a view keeps beyond PostgreSQL's: late_binding, auto_refresh, backup, diststyle, distkey, sortkey (names),
    -- refreshed (true stamps the refresh). The view's owner or a superuser may set it.
    CREATE OR REPLACE FUNCTION pg_standin.set_view_attributes(view_id regclass, attributes text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(attributes, '{}')::jsonb;
            owner_id oid;
            view_name text;
        BEGIN
            SELECT c.relowner, c.relname INTO owner_id, view_name FROM pg_class c WHERE c.oid = view_id AND c.relkind IN ('v', 'm');
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42809',
                    MESSAGE = format('"%s" is not a view', coalesce((SELECT c.relname FROM pg_class c WHERE c.oid = view_id)::text, view_id::text));
            END IF;
            IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of relation %s', view_name);
            END IF;
            INSERT INTO pg_standin.view_attributes (reloid) VALUES (view_id) ON CONFLICT (reloid) DO NOTHING;
            UPDATE pg_standin.view_attributes
               SET late_binding = CASE WHEN changes ? 'late_binding' THEN coalesce((changes ->> 'late_binding')::boolean, false) ELSE late_binding END,
                   auto_refresh = CASE WHEN changes ? 'auto_refresh' THEN coalesce((changes ->> 'auto_refresh')::boolean, false) ELSE auto_refresh END,
                   backup = CASE WHEN changes ? 'backup' THEN coalesce((changes ->> 'backup')::boolean, true) ELSE backup END,
                   diststyle = CASE WHEN changes ? 'diststyle' THEN upper(changes ->> 'diststyle') ELSE diststyle END,
                   distkey = CASE WHEN changes ? 'distkey' THEN changes ->> 'distkey' ELSE distkey END,
                   sortkey = CASE WHEN changes ? 'sortkey' THEN
                                      CASE WHEN jsonb_typeof(changes -> 'sortkey') = 'array'
                                           THEN ARRAY(SELECT jsonb_array_elements_text(changes -> 'sortkey')) END
                                  ELSE sortkey END,
                   refreshed_at = CASE WHEN coalesce((changes ->> 'refreshed')::boolean, false) THEN pg_standin.now_utc() ELSE refreshed_at END
             WHERE reloid = view_id;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_USER.html and r_ALTER_USER.html: a user's settings
    -- beyond PostgreSQL's. `settings` members: syslog_access (restricted, unrestricted), session_timeout (seconds),
    -- external_id, password (the stored form: md5 and 32 hex digits, sha256|digest|salt, or disabled), renamed (true:
    -- an MD5 password is disabled, since the user's name salts it). Marks the role a user. A superuser, a holder of
    -- ALTER USER or CREATE USER, or the user alone setting their password may set them.
    CREATE OR REPLACE FUNCTION pg_standin.set_user_settings(user_name text, settings text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(settings, '{}')::jsonb;
            user_id oid;
            setting_value text;
        BEGIN
            SELECT r.oid INTO user_id FROM pg_roles r WHERE r.rolname = user_name;
            IF NOT FOUND OR coalesce(pg_standin.role_setting(user_id, 'principal'), 'user') <> 'user' THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('user "%s" does not exist', user_name);
            END IF;
            IF NOT (pg_standin.has_system_privilege(caller, 'ALTER USER') OR pg_standin.has_system_privilege(caller, 'CREATE USER')
                    OR (user_name = caller AND NOT EXISTS (SELECT FROM jsonb_object_keys(changes) AS k WHERE k NOT IN ('password', 'renamed')))) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied';
            END IF;
            IF pg_standin.role_setting(user_id, 'principal') IS NULL THEN
                PERFORM pg_standin.set_role_setting(user_name, 'principal', 'user');
            END IF;
            IF changes ? 'syslog_access' THEN
                setting_value := lower(changes ->> 'syslog_access');
                IF setting_value IS NOT NULL AND setting_value NOT IN ('restricted', 'unrestricted') THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid SYSLOG ACCESS "%s"', changes ->> 'syslog_access');
                END IF;
                PERFORM pg_standin.set_role_setting(user_name, 'syslog_access', nullif(setting_value, 'restricted'));
            END IF;
            IF changes ? 'session_timeout' THEN
                setting_value := changes ->> 'session_timeout';
                IF setting_value IS NOT NULL AND setting_value !~ '^[0-9]+$' THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid SESSION TIMEOUT "%s"', setting_value);
                END IF;
                PERFORM pg_standin.set_role_setting(user_name, 'session_timeout', nullif(setting_value::bigint::text, '0'));
            END IF;
            IF changes ? 'external_id' THEN
                PERFORM pg_standin.set_role_setting(user_name, 'external_id', changes ->> 'external_id');
            END IF;
            IF changes ? 'password' THEN
                setting_value := changes ->> 'password';
                IF setting_value IS NOT NULL AND setting_value !~ '^(md5[0-9a-f]{32}|sha256[|][0-9a-f]{64}[|][0-9a-f]+|disabled)$' THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid stored password form';
                END IF;
                PERFORM pg_standin.set_role_setting(user_name, 'password', setting_value);
            END IF;
            IF coalesce((changes ->> 'renamed')::boolean, false) AND starts_with(coalesce(pg_standin.role_setting(user_id, 'password'), ''), 'md5') THEN
                PERFORM pg_standin.set_role_setting(user_name, 'password', 'disabled');
            END IF;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_GROUP.html, r_CREATE_ROLE.html and r_ALTER_ROLE.html:
    -- what a group or role is beyond PostgreSQL's. `attributes` members: kind (group, role), owner (a user; NULL is
    -- rdsdb), external_id. A superuser may set anything; a holder of CREATE ROLE anything but kind group; a role's owner
    -- its owner and external ID.
    CREATE OR REPLACE FUNCTION pg_standin.set_principal(role_name text, attributes text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(attributes, '{}')::jsonb;
            role_id oid;
            kind text := lower(changes ->> 'kind');
        BEGIN
            SELECT r.oid INTO role_id FROM pg_roles r WHERE r.rolname = role_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('role "%s" does not exist', role_name);
            END IF;
            IF changes ? 'kind' AND (kind IS NULL OR kind NOT IN ('group', 'role')) THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid principal kind "%s"', changes ->> 'kind');
            END IF;
            IF NOT (pg_standin.is_superuser(caller)
                    OR (pg_standin.has_system_privilege(caller, 'CREATE ROLE') AND coalesce(kind, 'role') = 'role')
                    OR (NOT changes ? 'kind' AND coalesce(pg_standin.role_setting(role_id, 'owner') = caller, false))) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied';
            END IF;
            IF changes ? 'kind' THEN
                PERFORM pg_standin.set_role_setting(role_name, 'principal', kind);
            END IF;
            IF changes ? 'owner' THEN
                IF changes ->> 'owner' IS NOT NULL AND NOT EXISTS (SELECT FROM pg_roles r WHERE r.rolname = changes ->> 'owner') THEN
                    RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('user "%s" does not exist', changes ->> 'owner');
                END IF;
                PERFORM pg_standin.set_role_setting(role_name, 'owner', changes ->> 'owner');
            END IF;
            IF changes ? 'external_id' THEN
                PERFORM pg_standin.set_role_setting(role_name, 'external_id', changes ->> 'external_id');
            END IF;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_GRANT.html (system permissions, granted to roles only): adds a
    -- system privilege to a role's list or takes it away. A superuser or a holder of GRANT (REVOKE to take one away)
    -- may; the system-defined roles don't change.
    CREATE OR REPLACE FUNCTION pg_standin.set_system_privilege(role_name text, privilege text, granted boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            privilege_name text := upper(regexp_replace(btrim(coalesce(privilege, '')), '[[:space:]]+', ' ', 'g'));
            role_id oid;
            privileges text[];
        BEGIN
            IF privilege_name !~ '^[A-Z]+( [A-Z]+)*$' THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid system privilege "%s"', privilege);
            END IF;
            SELECT r.oid INTO role_id FROM pg_roles r WHERE r.rolname = role_name;
            IF NOT FOUND OR pg_standin.principal_kind(role_id) <> 'role' THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('role "%s" does not exist', role_name);
            END IF;
            IF NOT pg_standin.has_system_privilege(caller, CASE WHEN granted THEN 'GRANT' ELSE 'REVOKE' END) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied';
            END IF;
            IF coalesce(pg_standin.role_setting(role_id, 'system_role'), 'false') = 'true' THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('cannot alter system-defined role "%s"', role_name);
            END IF;
            privileges := coalesce(string_to_array(pg_standin.role_setting(role_id, 'system_privileges'), ','), ARRAY[]::text[]);
            IF granted AND NOT privilege_name = ANY (privileges) THEN
                privileges := privileges || privilege_name;
            ELSIF NOT granted THEN
                privileges := array_remove(privileges, privilege_name);
            END IF;
            PERFORM pg_standin.set_role_setting(role_name, 'system_privileges', nullif(array_to_string(privileges, ','), ''));
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_DATABASE.html and r_ALTER_DATABASE.html: a database's
    -- isolation (serializable, snapshot), collation (case_sensitive, case_insensitive) and type. Its owner or a superuser
    -- may set them.
    CREATE OR REPLACE FUNCTION pg_standin.set_database_attributes(database_name text, attributes text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(attributes, '{}')::jsonb;
            owner_id oid;
            setting_value text;
        BEGIN
            SELECT d.datdba INTO owner_id FROM pg_database d WHERE d.datname = database_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '3D000', MESSAGE = format('database "%s" does not exist', database_name);
            END IF;
            IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of database %s', database_name);
            END IF;
            IF changes ? 'isolation' THEN
                setting_value := lower(changes ->> 'isolation');
                IF setting_value IS NOT NULL AND setting_value NOT IN ('serializable', 'snapshot') THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid isolation level "%s"', changes ->> 'isolation');
                END IF;
                PERFORM pg_standin.set_database_setting(database_name, 'isolation', setting_value);
            END IF;
            IF changes ? 'collation' THEN
                setting_value := lower(changes ->> 'collation');
                IF setting_value IS NOT NULL AND setting_value NOT IN ('case_sensitive', 'case_insensitive') THEN
                    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid collation "%s"', changes ->> 'collation');
                END IF;
                PERFORM pg_standin.set_database_setting(database_name, 'collation', nullif(setting_value, 'case_sensitive'));
            END IF;
            IF changes ? 'database_type' THEN
                PERFORM pg_standin.set_database_setting(database_name, 'database_type', changes ->> 'database_type');
            END IF;
        END
        $f$;

    -- MARK: Datashares

    -- Whether the caller holds a privilege on a share: granted to them, PUBLIC, or a group or role they belong to.
    CREATE OR REPLACE FUNCTION pg_standin.holds_share_privilege(caller text, share_name text, privileges text[]) RETURNS boolean
        LANGUAGE sql STABLE SET search_path = pg_catalog
        AS $f$
            SELECT EXISTS (SELECT FROM pg_standin.scoped_privileges p
                            WHERE p.scope = 'DATASHARE' AND p.schema_name = share_name AND upper(p.privilege) = ANY (privileges)
                              AND (p.grantee = 0 OR pg_standin.caller_acts_as(caller, p.grantee)))
        $f$;

    -- A share by name; 42704 when it isn't there.
    CREATE OR REPLACE FUNCTION pg_standin.datashare_owner(share_name text) RETURNS oid
        LANGUAGE plpgsql STABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
            owner_id oid;
        BEGIN
            SELECT s.share_owner INTO owner_id FROM pg_standin.datashares s WHERE s.share_name = datashare_owner.share_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('datashare "%s" does not exist', share_name);
            END IF;
            RETURN owner_id;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_DATASHARE.html: a superuser, the database's owner or a
    -- holder of CREATE DATASHARE may make one; the maker owns it.
    CREATE OR REPLACE FUNCTION pg_standin.create_datashare(share_name text, publicly_accessible boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
        BEGIN
            IF NOT (pg_standin.caller_acts_as(caller, (SELECT d.datdba FROM pg_database d WHERE d.datname = current_database()))
                    OR pg_standin.has_system_privilege(caller, 'CREATE DATASHARE')) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for database %s', current_database());
            END IF;
            IF EXISTS (SELECT FROM pg_standin.datashares s WHERE s.share_name = create_datashare.share_name) THEN
                RAISE EXCEPTION USING ERRCODE = '42710', MESSAGE = format('datashare "%s" already exists', share_name);
            END IF;
            INSERT INTO pg_standin.datashares (share_name, share_id, share_owner, publicly_accessible)
            VALUES (share_name, coalesce((SELECT max(s.share_id) FROM pg_standin.datashares s), 100000) + 1,
                    (SELECT r.oid FROM pg_roles r WHERE r.rolname = caller), coalesce(publicly_accessible, false));
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_DATASHARE.html: `change` is {"action": "add" or "remove",
    -- "object_type": "schema", "table", "function", "procedure", "all tables" or "all functions", "objects": [names]}
    -- (an "all …" change names the schema; a function its argument types), {"action": "set", "publicly_accessible":
    -- bool}, or {"action": "set", "include_new": bool, "schema": name} (superusers only). A superuser, the share's owner,
    -- a holder of ALTER DATASHARE, or a user with ALTER or ALL on the share may change it; adding an object takes owning
    -- it or SELECT (EXECUTE for routines) on it, and its schema in the share first.
    CREATE OR REPLACE FUNCTION pg_standin.alter_datashare(share_name text, change text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            changes jsonb := coalesce(change, '{}')::jsonb;
            owner_id oid := pg_standin.datashare_owner(share_name);
            action text := lower(changes ->> 'action');
            kind text := lower(changes ->> 'object_type');
            adding boolean := lower(changes ->> 'action') = 'add';
            item_name text;
            schema_id oid;
            relation record;
            routine record;
        BEGIN
            IF NOT (pg_standin.caller_acts_as(caller, owner_id) OR pg_standin.has_system_privilege(caller, 'ALTER DATASHARE')
                    OR pg_standin.holds_share_privilege(caller, share_name, ARRAY['ALTER', 'ALL'])) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for datashare %s', share_name);
            END IF;
            IF action = 'set' THEN
                IF changes ? 'publicly_accessible' THEN
                    UPDATE pg_standin.datashares s SET publicly_accessible = coalesce((changes ->> 'publicly_accessible')::boolean, false)
                     WHERE s.share_name = alter_datashare.share_name;
                END IF;
                IF changes ? 'include_new' THEN
                    IF NOT pg_standin.is_superuser(caller) THEN
                        RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied';
                    END IF;
                    IF to_regnamespace(quote_ident(changes ->> 'schema')) IS NULL THEN
                        RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = format('schema "%s" does not exist', changes ->> 'schema');
                    END IF;
                    UPDATE pg_standin.datashare_objects o SET include_new = coalesce((changes ->> 'include_new')::boolean, false)
                     WHERE o.share_name = alter_datashare.share_name AND o.object_type = 'schema' AND o.object_name = changes ->> 'schema';
                    IF NOT FOUND THEN
                        RAISE EXCEPTION USING ERRCODE = '42704',
                            MESSAGE = format('schema "%s" is not in datashare "%s"', changes ->> 'schema', share_name);
                    END IF;
                END IF;
                RETURN;
            END IF;
            IF action IS NULL OR action NOT IN ('add', 'remove')
               OR kind IS NULL OR kind NOT IN ('schema', 'table', 'function', 'procedure', 'all tables', 'all functions') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid datashare change %s', change);
            END IF;
            FOR item_name IN SELECT jsonb_array_elements_text(coalesce(changes -> 'objects', '[]')) LOOP
                IF kind IN ('schema', 'all tables', 'all functions') THEN
                    schema_id := to_regnamespace(quote_ident(item_name));
                    IF schema_id IS NULL AND adding THEN
                        RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = format('schema "%s" does not exist', item_name);
                    END IF;
                    IF kind <> 'schema' AND adding AND NOT EXISTS (SELECT FROM pg_standin.datashare_objects o
                                                                    WHERE o.share_name = alter_datashare.share_name
                                                                      AND o.object_type = 'schema' AND o.object_name = item_name) THEN
                        RAISE EXCEPTION USING ERRCODE = '42704',
                            MESSAGE = format('schema "%s" is not in datashare "%s"', item_name, share_name);
                    END IF;
                END IF;
                IF kind = 'schema' THEN
                    IF adding THEN
                        IF NOT (pg_standin.caller_acts_as(caller, (SELECT n.nspowner FROM pg_namespace n WHERE n.oid = schema_id))
                                OR has_schema_privilege(caller, schema_id, 'USAGE')) THEN
                            RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for schema %s', item_name);
                        END IF;
                        INSERT INTO pg_standin.datashare_objects (share_name, object_type, object_name, include_new)
                        VALUES (share_name, 'schema', item_name, false) ON CONFLICT DO NOTHING;
                    ELSE
                        DELETE FROM pg_standin.datashare_objects o
                         WHERE o.share_name = alter_datashare.share_name AND o.object_type = 'schema' AND o.object_name = item_name;
                    END IF;
                ELSIF kind IN ('table', 'all tables') THEN
                    FOR relation IN SELECT c.oid, c.relowner, quote_ident(n.nspname) || '.' || quote_ident(c.relname) AS qualified, n.nspname
                                      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                                     WHERE c.relkind IN ('r', 'p', 'v', 'm') AND NOT c.relispartition
                                       AND CASE WHEN kind = 'table' THEN c.oid = to_regclass(item_name) ELSE n.oid = schema_id END LOOP
                        IF adding THEN
                            IF kind = 'table' AND NOT EXISTS (SELECT FROM pg_standin.datashare_objects o
                                                               WHERE o.share_name = alter_datashare.share_name
                                                                 AND o.object_type = 'schema' AND o.object_name = relation.nspname) THEN
                                RAISE EXCEPTION USING ERRCODE = '42704',
                                    MESSAGE = format('schema "%s" is not in datashare "%s"', relation.nspname, share_name);
                            END IF;
                            IF NOT (pg_standin.caller_acts_as(caller, relation.relowner) OR has_table_privilege(caller, relation.oid, 'SELECT')) THEN
                                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for relation %s', relation.qualified);
                            END IF;
                            INSERT INTO pg_standin.datashare_objects (share_name, object_type, object_name)
                            VALUES (share_name, 'table', relation.qualified) ON CONFLICT DO NOTHING;
                        ELSE
                            DELETE FROM pg_standin.datashare_objects o
                             WHERE o.share_name = alter_datashare.share_name AND o.object_type = 'table' AND o.object_name = relation.qualified;
                        END IF;
                    END LOOP;
                    IF kind = 'table' AND to_regclass(item_name) IS NULL THEN
                        IF adding THEN
                            RAISE EXCEPTION USING ERRCODE = '42P01', MESSAGE = format('relation "%s" does not exist', item_name);
                        END IF;
                        DELETE FROM pg_standin.datashare_objects o
                         WHERE o.share_name = alter_datashare.share_name AND o.object_type = 'table' AND o.object_name = item_name;
                    END IF;
                ELSE
                    FOR routine IN SELECT p.oid, p.proowner, p.prokind, n.nspname,
                                          quote_ident(n.nspname) || '.' || quote_ident(p.proname) || '('
                                              || coalesce((SELECT string_agg(format_type(t.type_id, NULL), ', ' ORDER BY t.position)
                                                             FROM unnest(p.proargtypes::oid[]) WITH ORDINALITY AS t(type_id, position)), '')
                                              || ')' AS qualified
                                     FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                                    WHERE CASE WHEN kind = 'all functions' THEN n.oid = schema_id AND p.prokind = 'f'
                                               ELSE p.oid = to_regprocedure(item_name) END LOOP
                        IF kind = 'function' AND routine.prokind <> 'f' OR kind = 'procedure' AND routine.prokind <> 'p' THEN
                            RAISE EXCEPTION USING ERRCODE = '42809', MESSAGE = format('%s is not a %s', item_name, kind);
                        END IF;
                        IF adding THEN
                            IF kind <> 'all functions' AND NOT EXISTS (SELECT FROM pg_standin.datashare_objects o
                                                                        WHERE o.share_name = alter_datashare.share_name
                                                                          AND o.object_type = 'schema' AND o.object_name = routine.nspname) THEN
                                RAISE EXCEPTION USING ERRCODE = '42704',
                                    MESSAGE = format('schema "%s" is not in datashare "%s"', routine.nspname, share_name);
                            END IF;
                            IF NOT (pg_standin.caller_acts_as(caller, routine.proowner) OR has_function_privilege(caller, routine.oid, 'EXECUTE')) THEN
                                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for function %s', routine.qualified);
                            END IF;
                            INSERT INTO pg_standin.datashare_objects (share_name, object_type, object_name)
                            VALUES (share_name, CASE WHEN routine.prokind = 'p' THEN 'procedure' ELSE 'function' END, routine.qualified)
                            ON CONFLICT DO NOTHING;
                        ELSE
                            DELETE FROM pg_standin.datashare_objects o
                             WHERE o.share_name = alter_datashare.share_name AND o.object_type IN ('function', 'procedure')
                               AND o.object_name = routine.qualified;
                        END IF;
                    END LOOP;
                    IF kind IN ('function', 'procedure') AND to_regprocedure(item_name) IS NULL AND adding THEN
                        RAISE EXCEPTION USING ERRCODE = '42883', MESSAGE = format('%s %s does not exist', kind, item_name);
                    END IF;
                END IF;
            END LOOP;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DROP_DATASHARE.html: the share with its objects, consumers and
    -- grants. A superuser, its owner, the database's owner or a holder of DROP DATASHARE may drop it.
    CREATE OR REPLACE FUNCTION pg_standin.drop_datashare(share_name text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            owner_id oid := pg_standin.datashare_owner(share_name);
        BEGIN
            IF NOT (pg_standin.caller_acts_as(caller, owner_id)
                    OR pg_standin.caller_acts_as(caller, (SELECT d.datdba FROM pg_database d WHERE d.datname = current_database()))
                    OR pg_standin.has_system_privilege(caller, 'DROP DATASHARE')) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for datashare %s', share_name);
            END IF;
            DELETE FROM pg_standin.datashare_objects o WHERE o.share_name = drop_datashare.share_name;
            DELETE FROM pg_standin.datashare_consumers c WHERE c.share_name = drop_datashare.share_name;
            DELETE FROM pg_standin.scoped_privileges p WHERE p.scope = 'DATASHARE' AND p.schema_name = drop_datashare.share_name;
            DELETE FROM pg_standin.datashares s WHERE s.share_name = drop_datashare.share_name;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_GRANT.html (datashare permissions): USAGE to a namespace or an
    -- account makes it a consumer (which takes SHARE on the share); ALTER, SHARE or USAGE to a user, group, role or
    -- PUBLIC is a grant (which takes owning the share). ALL is ALTER and SHARE.
    CREATE OR REPLACE FUNCTION pg_standin.grant_datashare(share_name text, privilege text, grantee_kind text, grantee text,
                                                          granted boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            owner_id oid := pg_standin.datashare_owner(share_name);
            kind text := lower(grantee_kind);
            privilege_name text := upper(btrim(coalesce(privilege, '')));
            grantee_id oid;
            privilege_names text[];
        BEGIN
            IF kind IN ('namespace', 'account') THEN
                IF privilege_name <> 'USAGE' THEN
                    RAISE EXCEPTION USING ERRCODE = '0LP01', MESSAGE = format('%s can''t be granted to a %s', privilege_name, kind);
                END IF;
                IF NOT (pg_standin.caller_acts_as(caller, owner_id) OR pg_standin.holds_share_privilege(caller, share_name, ARRAY['SHARE', 'ALL'])) THEN
                    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for datashare %s', share_name);
                END IF;
                IF granted THEN
                    INSERT INTO pg_standin.datashare_consumers (share_name, consumer_account, consumer_namespace)
                    VALUES (share_name, CASE WHEN kind = 'account' THEN grantee ELSE '' END,
                            CASE WHEN kind = 'namespace' THEN lower(grantee) ELSE '' END)
                    ON CONFLICT DO NOTHING;
                ELSE
                    DELETE FROM pg_standin.datashare_consumers c
                     WHERE c.share_name = grant_datashare.share_name
                       AND CASE WHEN kind = 'account' THEN c.consumer_account = grantee ELSE c.consumer_namespace = lower(grantee) END;
                END IF;
                RETURN;
            END IF;
            IF kind IS NULL OR kind NOT IN ('user', 'group', 'role', 'public') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid grantee kind "%s"', grantee_kind);
            END IF;
            privilege_names := CASE WHEN privilege_name = 'ALL' THEN ARRAY['ALTER', 'SHARE'] ELSE ARRAY[privilege_name] END;
            IF NOT privilege_names <@ ARRAY['ALTER', 'SHARE', 'USAGE'] THEN
                RAISE EXCEPTION USING ERRCODE = '0LP01', MESSAGE = format('invalid privilege type %s for datashare', privilege_name);
            END IF;
            IF kind = 'public' THEN
                grantee_id := 0;
            ELSE
                SELECT r.oid INTO grantee_id FROM pg_roles r WHERE r.rolname = grantee AND pg_standin.principal_kind(r.oid) = kind;
                IF NOT FOUND THEN
                    RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('%s "%s" does not exist', kind, grantee);
                END IF;
            END IF;
            IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for datashare %s', share_name);
            END IF;
            IF granted THEN
                INSERT INTO pg_standin.scoped_privileges (scope, schema_name, object_type, privilege, grantee)
                SELECT 'DATASHARE', share_name, 'DATASHARE', p, grantee_id FROM unnest(privilege_names) AS p
                ON CONFLICT DO NOTHING;
            ELSE
                DELETE FROM pg_standin.scoped_privileges p
                 WHERE p.scope = 'DATASHARE' AND p.schema_name = grant_datashare.share_name AND p.grantee = grantee_id
                   AND upper(p.privilege) = ANY (privilege_names);
            END IF;
        END
        $f$;

    -- MARK: External schemas and tables

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_EXTERNAL_SCHEMA.html: after CREATE SCHEMA, what makes it
    -- external: its source (DATA CATALOG, POSTGRES, MYSQL, REDSHIFT, KAFKA, KINESIS…), the external database, and its
    -- clauses as a JSON object (IAM_ROLE, REGION, URI, PORT, SECRET_ARN, and "eskind" for kinds without a number of their
    -- own). The schema's owner or a superuser may record it.
    CREATE OR REPLACE FUNCTION pg_standin.register_external_schema(schema_name text, source text, external_database text,
                                                                   options text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            schema_id oid;
            owner_id oid;
        BEGIN
            SELECT n.oid, n.nspowner INTO schema_id, owner_id FROM pg_namespace n WHERE n.nspname = schema_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = format('schema "%s" does not exist', schema_name);
            END IF;
            IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of schema %s', schema_name);
            END IF;
            INSERT INTO pg_standin.external_schemas (schema_oid, source, external_database, options)
            VALUES (schema_id, upper(btrim(source)), coalesce(external_database, ''), coalesce(options, '{}')::jsonb)
            ON CONFLICT (schema_oid) DO UPDATE
               SET source = excluded.source, external_database = excluded.external_database, options = excluded.options;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_EXTERNAL_TABLE.html: an external table's definition,
    -- {"columns": [{"name", "type"}], "partition_columns": [...], "location", "input_format", "output_format",
    -- "serialization_lib", "parameters": {...}}, made or replaced; NULL drops it. The external schema's owner or a
    -- superuser may change it.
    CREATE OR REPLACE FUNCTION pg_standin.register_external_table(schema_name text, table_name text, definition text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            details jsonb := definition::jsonb;
            schema_id oid;
            owner_id oid;
        BEGIN
            SELECT n.oid, n.nspowner INTO schema_id, owner_id
              FROM pg_namespace n JOIN pg_standin.external_schemas e ON e.schema_oid = n.oid
             WHERE n.nspname = schema_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = format('external schema "%s" does not exist', schema_name);
            END IF;
            IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of schema %s', schema_name);
            END IF;
            IF details IS NULL THEN
                DELETE FROM pg_standin.external_tables t WHERE t.schema_oid = schema_id AND t.table_name = register_external_table.table_name;
                IF NOT FOUND THEN
                    RAISE EXCEPTION USING ERRCODE = '42P01', MESSAGE = format('relation "%s.%s" does not exist', schema_name, table_name);
                END IF;
                RETURN;
            END IF;
            INSERT INTO pg_standin.external_tables (schema_oid, table_name, columns, partition_columns, location, input_format,
                                                    output_format, serialization_lib, parameters)
            VALUES (schema_id, register_external_table.table_name, coalesce(details -> 'columns', '[]'), coalesce(details -> 'partition_columns', '[]'),
                    coalesce(details ->> 'location', ''), coalesce(details ->> 'input_format', ''), coalesce(details ->> 'output_format', ''),
                    coalesce(details ->> 'serialization_lib', ''), coalesce(details -> 'parameters', '{}'))
            ON CONFLICT ON CONSTRAINT external_tables_pkey DO UPDATE
               SET columns = excluded.columns, partition_columns = excluded.partition_columns, location = excluded.location,
                   input_format = excluded.input_format, output_format = excluded.output_format,
                   serialization_lib = excluded.serialization_lib, parameters = excluded.parameters;
        END
        $f$;

    -- MARK: Informational keys

    -- Sets whether the primary key and unique constraints of tables, by OID, are enforced, for reference_keys. A
    -- superuser, or a user who owns the table or holds REFERENCES on it, may; anyone else gets 42501.
    CREATE OR REPLACE FUNCTION pg_standin.set_keys_enforced(table_ids oid[], enforced boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET allow_system_table_mods = on
        AS $f$
        DECLARE
            caller text := session_user;
            target record;
        BEGIN
            FOR target IN SELECT c.oid, c.relname FROM pg_class c WHERE c.oid = ANY (table_ids) AND c.relkind IN ('r', 'p') LOOP
                IF NOT has_table_privilege(caller, target.oid, 'REFERENCES') THEN
                    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('permission denied for table %s', target.relname);
                END IF;
            END LOOP;
            WITH keys AS (
                UPDATE pg_index i SET indisunique = enforced
                  FROM pg_constraint k
                 WHERE k.conrelid = ANY (table_ids) AND k.contype IN ('p', 'u') AND i.indexrelid = k.conindid
                   AND i.indisunique IS DISTINCT FROM enforced
                RETURNING i.indrelid AS relation_id
            )
            UPDATE pg_class c SET relhastriggers = c.relhastriggers WHERE c.oid IN (SELECT relation_id FROM keys);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/t_Defining_constraints.html: what the rewriter wraps a statement
    -- that makes a foreign key in (CREATE TABLE … REFERENCES, ALTER TABLE … ADD FOREIGN KEY), with the referenced
    -- tables' names as the user typed them, true before and false after: PostgreSQL makes a foreign key only on a unique
    -- index, and a Redshift table's keys are informational. Names are read on the caller's own search path; a name that
    -- isn't a table is left for the statement to report.
    CREATE OR REPLACE FUNCTION pg_standin.reference_keys(table_names text[], enforced boolean) RETURNS void
        LANGUAGE sql
        AS $f$
            SELECT pg_standin.set_keys_enforced(
                ARRAY(SELECT pg_catalog.to_regclass(n)::oid FROM pg_catalog.unnest(table_names) AS n
                       WHERE pg_catalog.to_regclass(n) IS NOT NULL), enforced)
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_TABLE.html and t_Defining_constraints.html: ALTER TABLE …
    -- ADD [CONSTRAINT name] PRIMARY KEY or UNIQUE (columns), which Redshift takes even when the rows already break the
    -- key. PostgreSQL's own statement goes first. When duplicates stop it building its unique index, a plain index is
    -- made under the name it chose, marked unique and taken for the key (which doesn't check the rows again), and the
    -- ddl_command_end trigger makes the key informational. The table's owner, a superuser or a holder of ALTER TABLE
    -- may.
    CREATE OR REPLACE FUNCTION pg_standin.add_key(table_id regclass, key_name text, key_kind text, column_names text[])
        RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET allow_system_table_mods = on
        AS $f$
        DECLARE
            caller text := session_user;
            owner_id oid;
            table_kind text;
            table_name text;
            clause text := upper(btrim(key_kind));
            column_list text;
            index_name text;
        BEGIN
            SELECT c.relowner, c.relkind::text, c.relname INTO owner_id, table_kind, table_name FROM pg_class c WHERE c.oid = table_id;
            IF table_kind IS NULL OR table_kind NOT IN ('r', 'p') THEN
                RAISE EXCEPTION USING ERRCODE = '42809', MESSAGE = format('"%s" is not a table', coalesce(table_name, table_id::text));
            END IF;
            IF NOT (pg_standin.caller_acts_as(caller, owner_id) OR pg_standin.has_system_privilege(caller, 'ALTER TABLE')) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of table %s', table_name);
            END IF;
            IF clause IS NULL OR clause NOT IN ('PRIMARY KEY', 'UNIQUE') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid key kind "%s"', key_kind);
            END IF;
            SELECT string_agg(format('%I', k.column_label), ', ' ORDER BY k.column_position) INTO column_list
              FROM unnest(column_names) WITH ORDINALITY AS k(column_label, column_position);
            IF column_list IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = '42601', MESSAGE = 'a key needs at least one column';
            END IF;
            BEGIN
                EXECUTE format('ALTER TABLE %s ADD %s%s (%s)', table_id,
                               CASE WHEN key_name IS NULL THEN '' ELSE format('CONSTRAINT %I ', key_name) END, clause, column_list);
                RETURN;
            EXCEPTION WHEN unique_violation THEN
                GET STACKED DIAGNOSTICS index_name = CONSTRAINT_NAME;
                IF table_kind <> 'r' OR coalesce(index_name, '') = '' THEN
                    RAISE;
                END IF;
            END;
            EXECUTE format('CREATE INDEX %I ON %s (%s)', index_name, table_id, column_list);
            UPDATE pg_index i SET indisunique = true
              FROM pg_class c
             WHERE c.oid = i.indexrelid AND i.indrelid = table_id AND c.relname = index_name;
            EXECUTE format('ALTER TABLE %s ADD CONSTRAINT %I %s USING INDEX %I', table_id, index_name, clause, index_name);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_TRUNCATE.html: TRUNCATE empties a table even when foreign keys
    -- reference it, since they're informational, but PostgreSQL refuses to truncate a table another table's foreign
    -- key references, so such a table's rows are deleted instead. Runs as the caller, with PostgreSQL's privilege check
    -- for what it runs (DELETE for a referenced table).
    CREATE OR REPLACE FUNCTION pg_standin.truncate(table_id regclass) RETURNS void
        LANGUAGE plpgsql
        AS $f$
        BEGIN
            IF EXISTS (SELECT FROM pg_catalog.pg_constraint k
                        WHERE k.contype = 'f' AND k.confrelid = table_id AND k.conrelid <> table_id) THEN
                EXECUTE pg_catalog.format('DELETE FROM %s', table_id);
            ELSE
                EXECUTE pg_catalog.format('TRUNCATE %s', table_id);
            END IF;
        END
        $f$;

    -- MARK: Schema quotas

    -- Each schema's quota in megabytes; a schema without a row has none (UNLIMITED).
    CREATE TABLE IF NOT EXISTS pg_standin.schema_quotas (
        schema_id oid PRIMARY KEY,
        quota_mb bigint NOT NULL
    );

    -- The transaction that made each schema (its top-level ID), written by the ddl_command_end trigger, so
    -- set_schema_quota knows a schema made in the caller's own transaction. The schema's own row can't tell: ALTER
    -- SCHEMA and GRANT write it again.
    CREATE TABLE IF NOT EXISTS pg_standin.schemas_made (
        schema_id oid PRIMARY KEY,
        made_in xid8 NOT NULL
    );

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_SCHEMA.html and r_ALTER_SCHEMA.html: a schema's QUOTA in
    -- megabytes (the rewriter converts MB, GB and TB); NULL is UNLIMITED. Only a superuser may set or change a quota,
    -- except that a user gives the schema they made in the same transaction its quota (CREATE SCHEMA … QUOTA).
    -- only_if_new leaves a schema made before the transaction as it is (CREATE SCHEMA IF NOT EXISTS … QUOTA). A quota
    -- must fit SVV_SCHEMA_QUOTA_STATE's integer column.
    CREATE OR REPLACE FUNCTION pg_standin.set_schema_quota(schema_name text, megabytes bigint, only_if_new boolean DEFAULT false)
        RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            target_id oid;
            owner_id oid;
            is_new boolean;
        BEGIN
            SELECT n.oid, n.nspowner INTO target_id, owner_id
              FROM pg_namespace n WHERE n.nspname = set_schema_quota.schema_name;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = format('schema "%s" does not exist', schema_name);
            END IF;
            is_new := EXISTS (SELECT FROM pg_standin.schemas_made m
                               WHERE m.schema_id = target_id AND m.made_in = pg_current_xact_id_if_assigned());
            IF only_if_new AND NOT is_new THEN
                RETURN;
            END IF;
            IF NOT (pg_standin.is_superuser(caller) OR (is_new AND pg_standin.caller_acts_as(caller, owner_id))) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be superuser to change the quota of schema %s', schema_name);
            END IF;
            IF megabytes < 0 OR megabytes > 2147483647 THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid quota %s', megabytes);
            END IF;
            IF megabytes IS NULL THEN
                DELETE FROM pg_standin.schema_quotas q WHERE q.schema_id = target_id;
            ELSE
                INSERT INTO pg_standin.schema_quotas AS q (schema_id, quota_mb) VALUES (target_id, megabytes)
                ON CONFLICT ON CONSTRAINT schema_quotas_pkey DO UPDATE SET quota_mb = excluded.quota_mb;
            END IF;
        END
        $f$;

    -- MARK: Identity providers

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_IDENTITY_PROVIDER.html, r_ALTER_IDENTITY_PROVIDER.html and
    -- r_DROP_IDENTITY_PROVIDER.html: a provider's {type, namespace, params, enabled}, merged into the cluster's registry
    -- (a new one is enabled unless told otherwise); NULL drops it. Superusers only.
    CREATE OR REPLACE FUNCTION pg_standin.set_identity_provider(provider_name text, attributes text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            registry jsonb := coalesce(pg_standin.cluster_setting('identity_providers')::jsonb, '[]'::jsonb);
            existing jsonb;
            others jsonb;
        BEGIN
            IF NOT pg_standin.is_superuser(caller) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied';
            END IF;
            SELECT p INTO existing FROM jsonb_array_elements(registry) AS p WHERE p ->> 'name' = provider_name LIMIT 1;
            SELECT coalesce(jsonb_agg(p ORDER BY position), '[]'::jsonb) INTO others
              FROM jsonb_array_elements(registry) WITH ORDINALITY AS r(p, position) WHERE p ->> 'name' IS DISTINCT FROM provider_name;
            IF attributes IS NULL THEN
                IF existing IS NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('identity provider "%s" does not exist', provider_name);
                END IF;
                registry := others;
            ELSIF existing IS NULL THEN
                registry := registry || jsonb_build_array(jsonb_build_object('type', NULL, 'namespace', NULL, 'params', NULL, 'enabled', true)
                                                          || attributes::jsonb || jsonb_build_object('name', provider_name));
            ELSE
                registry := (SELECT jsonb_agg(CASE WHEN p ->> 'name' = provider_name
                                                   THEN p || attributes::jsonb || jsonb_build_object('name', provider_name) ELSE p END
                                              ORDER BY position)
                               FROM jsonb_array_elements(registry) WITH ORDINALITY AS r(p, position));
            END IF;
            PERFORM pg_standin.set_role_setting('rdsdb', 'identity_providers', registry::text);
        END
        $f$;

    -- MARK: ANALYZE

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_ANALYZE.html and SYS_ANALYZE_HISTORY.html: each table an ANALYZE
    -- considered, as the stand-in's ANALYZE records it: who ran it, from which backend process and when the statement
    -- arrived (statement_time, which ties it to the query log), the table, the status (Full, Skipped or PredicateColumn),
    -- the table's rows then, the rows changed since the analyze before (previous_time), the session's
    -- analyze_threshold_percent, the table's predicate columns, and the backend's running count of the rows inserted,
    -- updated and deleted in the table then (change_counter), which the next ANALYZE measures its changes from.
    CREATE TABLE IF NOT EXISTS pg_standin.analyze_log (
        entry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        user_name text NOT NULL,
        session_id integer NOT NULL,
        statement_time timestamp NOT NULL,
        table_id oid NOT NULL,
        schema_name text NOT NULL,
        table_name text NOT NULL,
        status text NOT NULL,
        total_rows double precision NOT NULL,
        modified_rows double precision NOT NULL,
        threshold_percent numeric NOT NULL,
        predicate_count integer NOT NULL DEFAULT 0,
        change_counter bigint NOT NULL DEFAULT 0,
        start_time timestamp NOT NULL,
        end_time timestamp NOT NULL,
        previous_time timestamp
    );
    -- The views that tie a VACUUM's or an ANALYZE's record to its statement look the statement up by session.
    CREATE INDEX IF NOT EXISTS query_log_session_id ON pg_standin.query_log (session_id);

    -- Whether a user may ANALYZE or VACUUM a table (privilege: ANALYZE or VACUUM): a superuser, a holder of that system
    -- privilege, or the table's owner (https://docs.aws.amazon.com/redshift/latest/dg/r_ANALYZE.html and
    -- r_VACUUM_command.html). The database owner a datashare's table is shared to isn't modeled.
    CREATE OR REPLACE FUNCTION pg_standin.may_maintain(role_name text, relation_id oid, privilege text) RETURNS boolean
        LANGUAGE sql STABLE SET search_path = pg_catalog
        AS $f$
            SELECT pg_standin.has_system_privilege(role_name, privilege)
                OR coalesce((SELECT pg_standin.caller_acts_as(role_name, c.relowner) FROM pg_class c WHERE c.oid = relation_id), false)
        $f$;

    -- A column list as ANALYZE takes it, each name quoted, after a space: ' (a, "B")'; '' for none.
    CREATE OR REPLACE FUNCTION pg_standin.analyze_column_list(column_names text[]) RETURNS text
        LANGUAGE sql IMMUTABLE
        AS $f$
            SELECT coalesce(' (' || (SELECT string_agg(quote_ident(u.column_text), ', ' ORDER BY u.place)
                                       FROM unnest(column_names) WITH ORDINALITY AS u(column_text, place)) || ')', '')
        $f$;

    -- What ANALYZE weighs for a table, read as the setup's owner for a session user who may analyze it: its rows now
    -- (counted); the rows changed since its last analyze (changed: the more of the rows inserted, updated and deleted
    -- since then and the difference from the rows that analyze counted; every row and change for a table never
    -- analyzed); the backend's running count of the table's inserted, updated and deleted rows now (counter, this
    -- session's uncounted changes included); when the last analyze was (NULL when the table was never analyzed); and the
    -- table's predicate columns, its distribution key and sort key columns in order (none for a materialized view).
    -- The last analyze is the stand-in's own, or the backend's when that came later (an automatic one, say).
    -- SVV_TABLE_INFO's stats_off measures from the same baseline.
    CREATE OR REPLACE FUNCTION pg_standin.analyze_state(analyzed regclass, OUT counted bigint, OUT changed bigint, OUT counter bigint,
                                                        OUT analyzed_at timestamp, OUT key_names text[])
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            subject oid := $1;
            logged record;
            stats record;
        BEGIN
            IF NOT pg_standin.may_maintain(session_user, subject, 'ANALYZE') THEN
                RAISE EXCEPTION USING ERRCODE = '42501',
                    MESSAGE = format('permission denied for relation %s', (SELECT c.relname FROM pg_class c WHERE c.oid = subject));
            END IF;
            PERFORM pg_stat_clear_snapshot();
            EXECUTE format('SELECT count(*) FROM %s', subject::regclass) INTO counted;
            SELECT coalesce(s.n_mod_since_analyze, 0) AS since_analyze,
                   pg_stat_get_xact_tuples_inserted(c.oid) + pg_stat_get_xact_tuples_updated(c.oid)
                     + pg_stat_get_xact_tuples_deleted(c.oid) AS pending,
                   coalesce(s.n_tup_ins + s.n_tup_upd + s.n_tup_del, 0) AS flushed,
                   greatest(s.last_analyze, s.last_autoanalyze) AT TIME ZONE 'UTC' AS at,
                   greatest(c.reltuples, 0) AS estimate, c.relkind AS relation_kind
              INTO stats
              FROM pg_class c LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
             WHERE c.oid = subject;
            SELECT l.total_rows AS rows_then, l.change_counter AS counter_then, l.end_time AS ended INTO logged
              FROM pg_standin.analyze_log l
             WHERE l.table_id = subject AND l.status <> 'Skipped'
             ORDER BY l.end_time DESC, l.entry_id DESC
             LIMIT 1;
            counter := stats.flushed + stats.pending;
            IF logged.ended IS NOT NULL AND (stats.at IS NULL OR stats.at <= logged.ended) THEN
                changed := greatest(CASE WHEN counter >= logged.counter_then THEN counter - logged.counter_then
                                         ELSE stats.since_analyze + stats.pending END,
                                    abs(counted - logged.rows_then)::bigint);
                analyzed_at := logged.ended;
            ELSIF stats.at IS NOT NULL THEN
                changed := greatest(stats.since_analyze + stats.pending, abs(counted - stats.estimate)::bigint);
                analyzed_at := stats.at;
            ELSE
                changed := greatest(stats.since_analyze + stats.pending, counted);
                analyzed_at := NULL;
            END IF;
            key_names := CASE WHEN stats.relation_kind <> 'r' THEN '{}'::text[] ELSE
                ARRAY(SELECT a.attname::text
                        FROM pg_standin.table_attributes t
                        JOIN pg_attribute a ON a.attrelid = t.reloid AND (a.attnum = t.distkey OR a.attnum = ANY (t.sortkey))
                       WHERE t.reloid = subject AND a.attnum > 0 AND NOT a.attisdropped
                       ORDER BY a.attnum) END;
        END
        $f$;

    -- Records one table an ANALYZE considered (pg_standin.analyze_log), as the setup's owner, for a session user who may
    -- analyze it.
    CREATE OR REPLACE FUNCTION pg_standin.analyze_record(analyzed regclass, outcome text, rows_counted bigint, rows_changed bigint,
                                                         threshold_setting numeric, started timestamp, analyzed_before timestamp,
                                                         key_count integer, changes_counted bigint) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            subject oid := $1;
            ended timestamp := clock_timestamp() AT TIME ZONE 'UTC';
        BEGIN
            IF $2 IS NULL OR $2 NOT IN ('Full', 'Skipped', 'PredicateColumn') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('invalid analyze status "%s"', $2);
            END IF;
            IF NOT pg_standin.may_maintain(session_user, subject, 'ANALYZE') THEN
                RAISE EXCEPTION USING ERRCODE = '42501',
                    MESSAGE = format('permission denied for relation %s', (SELECT c.relname FROM pg_class c WHERE c.oid = subject));
            END IF;
            INSERT INTO pg_standin.analyze_log (user_name, session_id, statement_time, table_id, schema_name, table_name, status,
                                                total_rows, modified_rows, threshold_percent, predicate_count, change_counter,
                                                start_time, end_time, previous_time)
            SELECT session_user, pg_backend_pid(), statement_timestamp() AT TIME ZONE 'UTC', c.oid, n.nspname, c.relname, $2,
                   greatest(coalesce($3, 0), 0), greatest(coalesce($4, 0), 0), greatest(coalesce($5, 10), 0),
                   greatest(coalesce($8, 0), 0), coalesce($9, 0), least(coalesce($6, ended), ended), ended, $7
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE c.oid = subject;
        END
        $f$;

    -- The backend's ANALYZE of a table, run as the setup's owner, for a session user who may analyze it through the
    -- ANALYZE system privilege alone (the backend lets only those it grants MAINTAIN analyze a table).
    CREATE OR REPLACE FUNCTION pg_standin.analyze_for_holder(analyzed regclass, column_names text[]) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            subject oid := $1;
        BEGIN
            IF NOT pg_standin.may_maintain(session_user, subject, 'ANALYZE') THEN
                RAISE EXCEPTION USING ERRCODE = '42501',
                    MESSAGE = format('permission denied for relation %s', (SELECT c.relname FROM pg_class c WHERE c.oid = subject));
            END IF;
            EXECUTE format('ANALYZE %s%s', subject::regclass, pg_standin.analyze_column_list($2));
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ANALYZE.html: ANALYZE [VERBOSE] [table [(columns)]] [PREDICATE
    -- COLUMNS | ALL COLUMNS], which the rewriter writes as a call; its result, ANALYZE or ANALYZE SKIP (when every table
    -- it considered was skipped), is the command tag. No table means every table and materialized view of the current
    -- database the user may analyze, their own temporary tables among them (the system catalog's tables aren't
    -- analyzed). A table analyzed before is skipped when the rows changed since, in percent of its rows, are fewer than
    -- the session's analyze_threshold_percent (10 unless set; 0 analyzes every table); a table never analyzed never is.
    -- The backend's ANALYZE runs as the user (as the setup's owner for a holder of the ANALYZE privilege who doesn't own
    -- the table). Predicate columns are the distribution key and sort key columns, as the stand-in doesn't track the
    -- columns queries filter, join or group on: PREDICATE COLUMNS analyzes those, or every column, saying so, when the
    -- table has none. A materialized view is analyzed whole. VERBOSE reports each table analyzed. A view, or a table the
    -- user may not analyze, gets PostgreSQL 8.0's warning and is passed over. Each table considered is recorded for
    -- STL_ANALYZE and SYS_ANALYZE_HISTORY.
    CREATE OR REPLACE FUNCTION pg_standin.analyze(table_id regclass, columns text[], predicate_columns boolean, verbose boolean)
        RETURNS text
        LANGUAGE plpgsql SET search_path = pg_catalog
        AS $f$
        DECLARE
            wanted_table oid := $1;
            wanted_columns text[] := nullif($2, '{}');
            wants_predicates boolean := coalesce($3, false);
            wants_progress boolean := coalesce($4, false);
            caller text := session_user;
            threshold_text text := btrim(coalesce(current_setting('pg_standin.analyze_threshold_percent', true), ''));
            threshold numeric := 10;
            subject record;
            measured record;
            started timestamp;
            change_percent numeric;
            analyzed_columns text[];
            outcome text;
            considered integer := 0;
            skipped integer := 0;
        BEGIN
            IF threshold_text ~ '^([0-9]+([.][0-9]*)?|[.][0-9]+)$' THEN
                threshold := threshold_text::numeric;
            END IF;
            FOR subject IN
                SELECT c.oid AS relation_id, c.relname::text AS relation_name, n.nspname::text AS schema_text, c.relkind AS relation_kind
                  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                 WHERE CASE WHEN wanted_table IS NOT NULL THEN c.oid = wanted_table
                            ELSE c.relkind IN ('r', 'm') AND n.nspname <> 'information_schema'
                                 AND (NOT starts_with(n.nspname, 'pg_') OR c.relnamespace = pg_my_temp_schema())
                                 AND pg_standin.may_maintain(caller, c.oid, 'ANALYZE') END
                 ORDER BY n.nspname, c.relname
            LOOP
                IF subject.relation_kind NOT IN ('r', 'm') THEN
                    RAISE WARNING 'skipping "%" --- cannot analyze indexes, views, or special system tables', subject.relation_name;
                    CONTINUE;
                END IF;
                IF NOT pg_standin.may_maintain(caller, subject.relation_id, 'ANALYZE') THEN
                    RAISE WARNING 'skipping "%" --- only table or database owner can analyze it', subject.relation_name;
                    CONTINUE;
                END IF;
                IF subject.relation_kind = 'm' AND wanted_columns IS NOT NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000',
                        MESSAGE = format('cannot analyze a column list of materialized view "%s"', subject.relation_name);
                END IF;
                considered := considered + 1;
                started := clock_timestamp() AT TIME ZONE 'UTC';
                SELECT * INTO measured FROM pg_standin.analyze_state(subject.relation_id);
                change_percent := CASE WHEN measured.counted = 0 THEN CASE WHEN measured.changed > 0 THEN 100 ELSE 0 END
                                       ELSE measured.changed * 100.0 / measured.counted END;
                IF measured.analyzed_at IS NOT NULL AND threshold > 0 AND change_percent < threshold THEN
                    outcome := 'Skipped';
                    skipped := skipped + 1;
                ELSE
                    IF wanted_columns IS NOT NULL THEN
                        analyzed_columns := wanted_columns;
                        outcome := 'Full';
                    ELSIF wants_predicates AND cardinality(measured.key_names) > 0 THEN
                        analyzed_columns := measured.key_names;
                        outcome := 'PredicateColumn';
                    ELSE
                        IF wants_predicates AND subject.relation_kind = 'r' THEN
                            RAISE INFO 'No predicate columns found for "%". Analyzing all columns', subject.relation_name;
                        END IF;
                        analyzed_columns := NULL;
                        outcome := 'Full';
                    END IF;
                    IF wants_progress THEN
                        RAISE INFO 'analyzing "%.%"', subject.schema_text, subject.relation_name;
                    END IF;
                    IF has_table_privilege(subject.relation_id, 'MAINTAIN') THEN
                        EXECUTE format('ANALYZE %s%s', subject.relation_id::regclass, pg_standin.analyze_column_list(analyzed_columns));
                    ELSE
                        PERFORM pg_standin.analyze_for_holder(subject.relation_id, analyzed_columns);
                    END IF;
                END IF;
                PERFORM pg_standin.analyze_record(subject.relation_id, outcome, measured.counted, measured.changed, threshold, started,
                                                  measured.analyzed_at, cardinality(measured.key_names), measured.counter);
            END LOOP;
            RETURN CASE WHEN considered > 0 AND skipped = considered THEN 'ANALYZE SKIP' ELSE 'ANALYZE' END;
        END
        $f$;

    -- MARK: ANALYZE COMPRESSION

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SYS_ANALYZE_COMPRESSION_HISTORY.html: each column a compression
    -- analysis recommended an encoding for: ANALYZE COMPRESSION records mode ANALYZE ONLY, with its backend process and
    -- start; a COPY that chooses encodings may be recorded with mode ON or PRESET and its query ID. column_position
    -- counts from 0.
    CREATE TABLE IF NOT EXISTS pg_standin.compression_log (
        entry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        user_name text NOT NULL,
        session_id integer,
        query_id bigint,
        table_id oid NOT NULL,
        table_name text NOT NULL,
        column_position integer NOT NULL,
        old_encoding text NOT NULL,
        new_encoding text NOT NULL,
        mode text NOT NULL DEFAULT 'ANALYZE ONLY',
        start_time timestamp NOT NULL
    );

    -- The encoding ANALYZE COMPRESSION recommends for a column, and its estimated reduction in percent from RAW, made from
    -- a sample of the column (the first sample_rows rows of the table as stored), read as the setup's owner for a session
    -- user who may analyze the table:
    -- - BOOLEAN, REAL, DOUBLE PRECISION, GEOMETRY, GEOGRAPHY and HLLSKETCH: RAW, 0.00;
    -- - SMALLINT, INTEGER, BIGINT, DECIMAL, DATE, TIME, TIMETZ, TIMESTAMP and TIMESTAMPTZ: AZ64, estimated as 1 - b / w,
    --   w being the type's width in bits (16, 32 or 64; DECIMAL 64 up to precision 18, else 128; DATE 32) and b the bits
    --   the sample's span takes (its largest value less its smallest, in the type's smallest step: 1, a day, a
    --   microsecond, the scale's last digit), at least 1;
    -- - CHAR, VARCHAR and TEXT with at most 256 distinct values in the sample: BYTEDICT when a byte for each value and
    --   the distinct values once take no more room than ZSTD would, estimated as 1 - (values + distinct values' bytes) /
    --   bytes;
    -- - other strings, VARBYTE and SUPER: ZSTD, estimated as 1 - H × characters / (8 × bytes), H being the entropy in
    --   bits per character of the first 100,000 characters of the sample's first 1,000 values;
    -- - a value takes its length plus 4 bytes (VARBYTE's hexadecimal digits count half), CHAR(n) n bytes;
    -- - a sample without values keeps the column's encoding, 0.00; estimates are kept between 0 and 99.99.
    -- The sample is read in order, without parallel workers, so the same table gives the same estimate.
    CREATE OR REPLACE FUNCTION pg_standin.compression_estimate(analyzed regclass, column_number smallint, sample_rows bigint,
                                                               OUT recommended text, OUT estimated numeric)
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog SET synchronize_seqscans = off
        SET max_parallel_workers_per_gather = 0
        AS $f$
        DECLARE
            subject oid := $1;
            sample_size bigint := greatest(coalesce($3, 100000), 1);
            described record;
            facts record;
            type_text text;
            width numeric;
            scale_text text;
            span_bits numeric;
            value_bytes text;
            entropy double precision;
            zstd_estimate numeric;
            dictionary_estimate numeric;
        BEGIN
            IF NOT pg_standin.may_maintain(session_user, subject, 'ANALYZE') THEN
                RAISE EXCEPTION USING ERRCODE = '42501',
                    MESSAGE = format('permission denied for relation %s', (SELECT c.relname FROM pg_class c WHERE c.oid = subject));
            END IF;
            SELECT a.attname AS column_text, a.atttypmod AS modifier, format_type(a.atttypid, NULL) AS type_name INTO described
              FROM pg_attribute a
             WHERE a.attrelid = subject AND a.attnum = $2 AND a.attnum > 0 AND NOT a.attisdropped;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42703', MESSAGE = format('column %s of relation %s does not exist', $2, subject::regclass);
            END IF;
            type_text := described.type_name;
            recommended := pg_standin.column_encoding(subject, $2);
            estimated := 0;
            IF type_text IN ('boolean', 'real', 'double precision', 'geometry', 'geography', 'hllsketch') THEN
                recommended := 'raw';
                RETURN;
            ELSIF type_text IN ('smallint', 'integer', 'bigint', 'numeric', 'date', 'time without time zone', 'time with time zone',
                                'timestamp without time zone', 'timestamp with time zone') THEN
                scale_text := CASE WHEN described.modifier >= 4 THEN ((described.modifier - 4) & 65535)::text
                                   ELSE 'coalesce(max(scale(s.v)), 0)' END;
                EXECUTE format('SELECT count(s.v) AS present, %s AS span FROM (SELECT %I AS v FROM %s LIMIT %s) s',
                               CASE type_text
                                   WHEN 'numeric' THEN '(max(s.v) - min(s.v)) * power(10::numeric, ' || scale_text || ')'
                                   WHEN 'date' THEN '(max(s.v) - min(s.v))::numeric'
                                   WHEN 'time with time zone' THEN 'extract(epoch FROM max(s.v::time) - min(s.v::time)) * 1000000'
                                   WHEN 'time without time zone' THEN 'extract(epoch FROM max(s.v) - min(s.v)) * 1000000'
                                   WHEN 'timestamp without time zone' THEN 'extract(epoch FROM max(s.v) - min(s.v)) * 1000000'
                                   WHEN 'timestamp with time zone' THEN 'extract(epoch FROM max(s.v) - min(s.v)) * 1000000'
                                   ELSE 'max(s.v)::numeric - min(s.v)::numeric' END,
                               described.column_text, subject::regclass, sample_size)
                   INTO facts;
                IF facts.present = 0 THEN
                    RETURN;
                END IF;
                width := CASE type_text
                    WHEN 'smallint' THEN 16 WHEN 'integer' THEN 32 WHEN 'date' THEN 32
                    WHEN 'numeric' THEN CASE WHEN described.modifier < 4 OR ((described.modifier - 4) >> 16) <= 18 THEN 64 ELSE 128 END
                    ELSE 64 END;
                span_bits := greatest(1, CASE WHEN facts.span > 0 THEN ceil(log(2::numeric, round(facts.span) + 1)) ELSE 0 END);
                recommended := 'az64';
                estimated := 100 * (1 - span_bits / width);
            ELSIF type_text IN ('character', 'character varying', 'text', 'varbyte', 'super') THEN
                value_bytes := CASE WHEN type_text = 'character' AND described.modifier > 4 THEN (described.modifier - 4)::text
                                    WHEN type_text = 'varbyte' THEN 'octet_length(s.v) / 2 + 4'
                                    ELSE 'octet_length(s.v) + 4' END;
                EXECUTE format($q$
                    WITH sampled AS (SELECT %1$I::text AS v FROM %2$s LIMIT %3$s),
                         valued AS (SELECT s.v, (%4$s)::numeric AS bytes FROM sampled s WHERE s.v IS NOT NULL)
                    SELECT count(*) AS present, count(DISTINCT w.v) AS distinct_values, coalesce(sum(w.bytes), 0) AS bytes,
                           coalesce(sum(char_length(w.v)), 0) AS characters,
                           coalesce((SELECT sum(d.bytes) FROM (SELECT DISTINCT x.v, x.bytes FROM valued x) d), 0) AS dictionary_bytes
                      FROM valued w
                    $q$, described.column_text, subject::regclass, sample_size, value_bytes)
                   INTO facts;
                IF facts.present = 0 OR facts.bytes = 0 THEN
                    RETURN;
                END IF;
                EXECUTE format($q$
                    SELECT coalesce(sum(-f.p * ln(f.p)) / ln(2), 0)
                      FROM (SELECT count(*)::double precision / (sum(count(*)) OVER ())::double precision AS p
                              FROM regexp_split_to_table(left((SELECT string_agg(s.v, '')
                                                                 FROM (SELECT %1$I::text AS v FROM %2$s WHERE %1$I IS NOT NULL LIMIT 1000) s),
                                                              100000), '') AS ch
                             GROUP BY ch) f
                    $q$, described.column_text, subject::regclass)
                   INTO entropy;
                zstd_estimate := 100 * (1 - (entropy * facts.characters)::numeric / (8 * facts.bytes));
                dictionary_estimate := 100 * (1 - (facts.present + facts.dictionary_bytes) / facts.bytes);
                IF type_text IN ('character', 'character varying', 'text') AND facts.distinct_values <= 256
                   AND dictionary_estimate >= zstd_estimate THEN
                    recommended := 'bytedict';
                    estimated := dictionary_estimate;
                ELSE
                    recommended := 'zstd';
                    estimated := zstd_estimate;
                END IF;
            END IF;
            estimated := round(least(greatest(estimated, 0), 99.99), 2);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ANALYZE_COMPRESSION.html: ANALYZE COMPRESSION [table [(columns)]]
    -- [COMPROWS n], which the rewriter writes as a call: a row for each column of each table, in order, with the
    -- encoding pg_standin.compression_estimate recommends and its estimated reduction (two decimals). A sort key column
    -- keeps its encoding (0.00) without being analyzed; a column left out of the list shows N/A (0.00). No table means
    -- every table of the current database the user may analyze. COMPROWS is 1,000 to 1,000,000,000 and needs a table;
    -- fewer rows than the default, 100,000 (the stand-in has one slice), count as the default. Who may run it follows
    -- ANALYZE. Each column analyzed is recorded for SYS_ANALYZE_COMPRESSION_HISTORY. It takes an exclusive lock on each
    -- table it analyzes, held to the end of the transaction, so other sessions can't read or write the table meanwhile.
    CREATE OR REPLACE FUNCTION pg_standin.analyze_compression(table_id regclass, columns text[], comprows bigint)
        RETURNS TABLE ("Table" text, "Column" text, "Encoding" text, "Est_reduction_pct" text)
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            wanted_table oid := $1;
            wanted_columns text[] := nullif($2, '{}');
            caller text := session_user;
            sample_rows bigint;
            missing text;
            subject record;
            attribute record;
            estimate record;
            current_encoding text;
            key_columns smallint[];
            started timestamp := statement_timestamp() AT TIME ZONE 'UTC';
        BEGIN
            IF $3 IS NOT NULL AND wanted_table IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = '42601', MESSAGE = 'COMPROWS requires a table name';
            END IF;
            IF $3 IS NOT NULL AND ($3 < 1000 OR $3 > 1000000000) THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'COMPROWS must be between 1000 and 1000000000';
            END IF;
            sample_rows := greatest(coalesce($3, 100000), 100000);
            IF wanted_table IS NOT NULL AND wanted_columns IS NOT NULL THEN
                SELECT u.column_text INTO missing
                  FROM unnest(wanted_columns) AS u(column_text)
                 WHERE NOT EXISTS (SELECT FROM pg_attribute a
                                    WHERE a.attrelid = wanted_table AND a.attname = u.column_text AND a.attnum > 0 AND NOT a.attisdropped)
                 LIMIT 1;
                IF missing IS NOT NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '42703',
                        MESSAGE = format('column "%s" of relation "%s" does not exist', missing,
                                         (SELECT c.relname FROM pg_class c WHERE c.oid = wanted_table));
                END IF;
            END IF;
            FOR subject IN
                SELECT c.oid AS relation_id, c.relname::text AS relation_name, c.relkind AS relation_kind
                  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                 WHERE CASE WHEN wanted_table IS NOT NULL THEN c.oid = wanted_table
                            ELSE c.relkind = 'r' AND n.nspname <> 'information_schema'
                                 AND (NOT starts_with(n.nspname, 'pg_') OR c.relnamespace = pg_my_temp_schema())
                                 AND pg_standin.may_maintain(caller, c.oid, 'ANALYZE') END
                 ORDER BY n.nspname, c.relname
            LOOP
                IF subject.relation_kind = 'm' THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000',
                        MESSAGE = format('cannot analyze compression of materialized view "%s"', subject.relation_name);
                END IF;
                IF subject.relation_kind <> 'r' THEN
                    RAISE WARNING 'skipping "%" --- cannot analyze indexes, views, or special system tables', subject.relation_name;
                    CONTINUE;
                END IF;
                IF NOT pg_standin.may_maintain(caller, subject.relation_id, 'ANALYZE') THEN
                    RAISE WARNING 'skipping "%" --- only table or database owner can analyze it', subject.relation_name;
                    CONTINUE;
                END IF;
                EXECUTE format('LOCK TABLE %s IN ACCESS EXCLUSIVE MODE', subject.relation_id::regclass);
                key_columns := (pg_standin.attributes_of(subject.relation_id)).sortkey;
                FOR attribute IN
                    SELECT a.attnum AS column_number, a.attname::text AS column_text
                      FROM pg_attribute a
                     WHERE a.attrelid = subject.relation_id AND a.attnum > 0 AND NOT a.attisdropped
                     ORDER BY a.attnum
                LOOP
                    "Table" := subject.relation_name;
                    "Column" := attribute.column_text;
                    IF wanted_columns IS NOT NULL AND NOT attribute.column_text = ANY (wanted_columns) THEN
                        "Encoding" := 'N/A';
                        "Est_reduction_pct" := '0.00';
                    ELSIF attribute.column_number = ANY (key_columns) THEN
                        "Encoding" := pg_standin.column_encoding(subject.relation_id, attribute.column_number);
                        "Est_reduction_pct" := '0.00';
                    ELSE
                        current_encoding := pg_standin.column_encoding(subject.relation_id, attribute.column_number);
                        SELECT * INTO estimate FROM pg_standin.compression_estimate(subject.relation_id, attribute.column_number, sample_rows);
                        "Encoding" := estimate.recommended;
                        "Est_reduction_pct" := to_char(estimate.estimated, 'FM9990.00');
                        INSERT INTO pg_standin.compression_log (user_name, session_id, table_id, table_name, column_position,
                                                                old_encoding, new_encoding, mode, start_time)
                        VALUES (caller, pg_backend_pid(), subject.relation_id, subject.relation_name, attribute.column_number - 1,
                                current_encoding, estimate.recommended, 'ANALYZE ONLY', started);
                    END IF;
                    RETURN NEXT;
                END LOOP;
            END LOOP;
        END
        $f$;

    -- MARK: VACUUM

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_VACUUM_HISTORY.html and r_STL_VACUUM.html: each table a VACUUM
    -- worked on, as pg_standin.record_vacuum records it: who ran it from which backend process, the table, the kind
    -- (Full, Sort, Delete, Recluster or Reindex), TO … PERCENT (threshold) and BOOST, how it ended (Complete or
    -- Skipped) and STL_VACUUM's first status, the backend's end of the table's vacuum, when it was recorded (the same
    -- for every table of one VACUUM), and the table's rows, sorted rows and 1 MB blocks after it.
    CREATE TABLE IF NOT EXISTS pg_standin.vacuum_log (
        entry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        user_name text NOT NULL,
        session_id integer,
        table_id oid NOT NULL,
        schema_name text NOT NULL,
        table_name text NOT NULL,
        kind text NOT NULL,
        threshold integer NOT NULL,
        boost boolean NOT NULL DEFAULT false,
        status text NOT NULL,
        start_status text NOT NULL,
        end_time timestamp NOT NULL,
        record_time timestamp NOT NULL,
        total_rows bigint NOT NULL DEFAULT 0,
        sorted_rows bigint NOT NULL DEFAULT 0,
        blocks integer NOT NULL DEFAULT 0
    );

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_VACUUM_command.html: records what a VACUUM did, for STL_VACUUM,
    -- SYS_VACUUM_HISTORY and SVV_VACUUM_SUMMARY. The front calls it on its superuser link once the VACUUM's
    -- CommandComplete arrives, with the session's user and backend process, the table as the VACUUM named it, the kind
    -- (Full, Sort, Delete, Recluster or Reindex), TO … PERCENT (95 when NULL) and BOOST. The stand-in keeps every table
    -- sorted, so a FULL vacuum of a table with a sort key does only its delete phase ("Started Delete Only (Sorted >=
    -- nn%)"). SORT ONLY skips the table ("Skipped (sort only)"), and so do a FULL ("Skipped") and a DELETE ONLY
    -- ("Skipped (delete only)") TO 0 PERCENT, which never sort and never reclaim space: the front runs no VACUUM for
    -- these, nor for RECLUSTER, which finds every table sorted and is recorded as complete. A table without a schema is
    -- looked for among the user's temporary tables, then in the schema named after the user, then in public, then in
    -- any schema the session's search path may have named it from: for a VACUUM that ran, one the backend vacuumed in
    -- the last minute comes first, and only such a one is taken outside those three. A table that isn't found is an
    -- error (42P01) for the forms that run nothing; after a VACUUM that ran, it's one the backend passed over, as a
    -- table the user may not vacuum, and nothing is recorded. No table means each table the user may vacuum that the
    -- backend vacuumed in the last minute, or for SORT ONLY, which runs nothing, each table the user may vacuum. A
    -- table the user may not vacuum isn't recorded, as Redshift's VACUUM has no effect on it. Revoked from PUBLIC.
    CREATE OR REPLACE FUNCTION pg_standin.record_vacuum(user_name text, schema_name text, table_name text, kind text, threshold integer,
                                                        boost boolean, process integer) RETURNS void
        LANGUAGE plpgsql SET search_path = pg_catalog
        AS $f$
        DECLARE
            vacuum_user text := $1;
            wanted_schema text := nullif($2, '');
            wanted_table text := nullif($3, '');
            vacuum_kind text := initcap(btrim($4));
            sort_threshold integer := coalesce($5, 95);
            boosted boolean := coalesce($6, false);
            vacuum_session integer := $7;
            recorded timestamp := now() AT TIME ZONE 'UTC';
            target_id oid;
            vacuumed record;
            ended timestamp;
            outcome text;
            first_status text;
            skips boolean;
            runs_nothing boolean;
        BEGIN
            IF vacuum_kind IS NULL OR vacuum_kind NOT IN ('Full', 'Sort', 'Delete', 'Recluster', 'Reindex') THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('unknown vacuum kind "%s"', $4);
            END IF;
            IF sort_threshold < 0 OR sort_threshold > 100 THEN
                RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'threshold must be an integer between 0 and 100';
            END IF;
            IF vacuum_user IS NULL OR NOT EXISTS (SELECT FROM pg_roles r WHERE r.rolname = vacuum_user) THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('user "%s" does not exist', vacuum_user);
            END IF;
            skips := vacuum_kind = 'Sort' OR (sort_threshold = 0 AND vacuum_kind IN ('Full', 'Delete'));
            runs_nothing := skips OR vacuum_kind = 'Recluster';
            IF wanted_table IS NOT NULL THEN
                SELECT c.oid INTO target_id
                  FROM pg_class c
                  JOIN pg_namespace n ON n.oid = c.relnamespace
                  LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid
                 WHERE c.relname = wanted_table AND c.relkind IN ('r', 'm')
                   AND CASE WHEN wanted_schema IS NOT NULL THEN n.nspname = wanted_schema
                            ELSE (c.relpersistence = 't' AND pg_standin.caller_acts_as(vacuum_user, c.relowner))
                                 OR n.nspname IN (vacuum_user, 'public')
                                 OR (c.relpersistence <> 't' AND s.last_vacuum >= now() - interval '1 minute')
                                 OR (runs_nothing AND c.relpersistence <> 't' AND NOT starts_with(n.nspname, 'pg_')
                                     AND n.nspname <> 'information_schema') END
                 ORDER BY (NOT runs_nothing AND coalesce(s.last_vacuum >= now() - interval '1 minute', false)) DESC,
                          CASE WHEN c.relpersistence = 't' THEN 0 WHEN n.nspname = vacuum_user THEN 1 WHEN n.nspname = 'public' THEN 2 ELSE 3 END,
                          s.last_vacuum DESC NULLS LAST, n.nspname
                 LIMIT 1;
                IF target_id IS NULL AND NOT runs_nothing THEN
                    RETURN;
                END IF;
                IF target_id IS NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '42P01',
                        MESSAGE = format('relation "%s" does not exist', concat_ws('.', wanted_schema, wanted_table));
                END IF;
            END IF;
            FOR vacuumed IN
                SELECT t.table_id AS relation_id, t.schema_name AS schema_text, t.table_name AS table_text, t.sortkey_count AS key_count,
                       t.blocks AS block_count, t.measured_rows AS row_count, t.last_vacuum AS vacuumed_at
                  FROM pg_standin.sys_tables() t
                 WHERE CASE WHEN target_id IS NOT NULL THEN t.table_id = target_id
                            WHEN runs_nothing THEN NOT t.is_temporary OR pg_standin.caller_acts_as(vacuum_user, t.owner_id)
                            ELSE t.last_vacuum >= recorded - interval '1 minute' END
                   AND pg_standin.may_maintain(vacuum_user, t.table_id, 'VACUUM')
                 ORDER BY t.last_vacuum, t.schema_name, t.table_name
            LOOP
                ended := CASE WHEN NOT runs_nothing AND vacuumed.vacuumed_at >= recorded - interval '1 minute' THEN vacuumed.vacuumed_at
                              ELSE clock_timestamp() AT TIME ZONE 'UTC' END;
                IF skips THEN
                    outcome := 'Skipped';
                    first_status := CASE vacuum_kind WHEN 'Sort' THEN 'Skipped (sort only)' WHEN 'Delete' THEN 'Skipped (delete only)'
                                                     ELSE 'Skipped' END;
                ELSE
                    outcome := 'Complete';
                    first_status := CASE vacuum_kind
                        WHEN 'Full' THEN CASE WHEN vacuumed.key_count > 0 THEN format('Started Delete Only (Sorted >= %s%%)', sort_threshold)
                                              ELSE 'Started' END
                        WHEN 'Delete' THEN 'Started Delete Only'
                        WHEN 'Reindex' THEN 'Started Reindex'
                        ELSE 'Started' END;
                END IF;
                INSERT INTO pg_standin.vacuum_log (user_name, session_id, table_id, schema_name, table_name, kind, threshold, boost,
                                                   status, start_status, end_time, record_time, total_rows, sorted_rows, blocks)
                VALUES (vacuum_user, vacuum_session, vacuumed.relation_id, vacuumed.schema_text, vacuumed.table_text, vacuum_kind,
                        sort_threshold, boosted, outcome, first_status, ended, recorded, vacuumed.row_count,
                        CASE WHEN vacuumed.key_count > 0 THEN vacuumed.row_count ELSE 0 END, vacuumed.block_count);
            END LOOP;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.record_vacuum(text, text, text, text, integer, boolean, integer) FROM PUBLIC;

    -- MARK: Unloads and loads

    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_UNLOAD_HISTORY.html: each UNLOAD, written by the front as the
    -- superuser, in the database the UNLOAD ran in. file_format is Text, CSV, JSON or Parquet; compression_type '',
    -- GZIP, BZIP2 or ZSTD; status running, completed or aborted.
    CREATE TABLE IF NOT EXISTS pg_standin.unload_history (
        query_id bigint PRIMARY KEY,
        session_id integer,
        user_name text,
        database_name text,
        location text,
        file_format text,
        compression_type text,
        unloaded_rows bigint,
        unloaded_files_count bigint,
        unloaded_files_size bigint,
        status text,
        start_time timestamp,
        end_time timestamp,
        error_message text
    );
    -- https://docs.aws.amazon.com/redshift/latest/dg/SYS_UNLOAD_DETAIL.html and r_STL_UNLOAD_LOG.html: each file an UNLOAD
    -- wrote: its path, rows and bytes, its times and format.
    CREATE TABLE IF NOT EXISTS pg_standin.unload_files (
        query_id bigint,
        path text,
        line_count bigint,
        transfer_size bigint,
        start_time timestamp,
        end_time timestamp,
        file_format text
    );
    CREATE INDEX IF NOT EXISTS unload_files_query_id ON pg_standin.unload_files (query_id);
    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STL_LOAD_COMMITS.html and SYS_LOAD_DETAIL.html: each file a COPY in
    -- pg_standin.load_history read, with the lines scanned and its bytes; a load without files shows as one file, its
    -- data source.
    CREATE TABLE IF NOT EXISTS pg_standin.load_files (
        query_id bigint,
        file_name text,
        lines_scanned bigint,
        bytes bigint
    );
    CREATE INDEX IF NOT EXISTS load_files_query_id ON pg_standin.load_files (query_id);
    """#)
}
