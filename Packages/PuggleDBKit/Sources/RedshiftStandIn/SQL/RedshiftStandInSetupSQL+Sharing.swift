extension RedshiftStandInSetupSQL {
    /// What the sharing area's statements run (`RedshiftStandInRules+Sharing.swift`): external tables made, changed and
    /// dropped, the external databases DROP SCHEMA … DROP EXTERNAL DATABASE drops, and databases made from the datashares
    /// other namespaces grant this one. Each function runs right after (or in place of) the client's statement and checks
    /// its caller (session_user) itself.
    static let sharing = Part(name: "sharing", sql: #"""
    -- MARK: Datashares

    -- A datashare's producer is the namespace whose session made it: the cluster and the workgroup share a database,
    -- and each sees only its own shares as OUTBOUND (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_DATASHARES.html).
    ALTER TABLE pg_standin.datashares ALTER COLUMN producer_namespace SET DEFAULT pg_standin.current_namespace();

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_DATABASE.html (CREATE DATABASE … FROM DATASHARE … OF
    -- [ACCOUNT 'a'] NAMESPACE 'n'): records the database as the one made from a datashare another namespace grants this
    -- one, which SVV_DATASHARES gives as the inbound share's consumer_database; the front makes the database itself once
    -- this has run. A superuser or a user with CREATEDB may make it, and only one database to a datashare: "You can't
    -- create multiple consumer databases referring to the same datashare" (the error's words are the stand-in's).
    CREATE OR REPLACE FUNCTION pg_standin.create_datashare_database(database_name text, share_name text, account_id text,
                                                                    namespace_id text, with_permissions boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            consumer text := pg_standin.current_namespace();
            existing text;
        BEGIN
            IF NOT EXISTS (SELECT FROM pg_roles r WHERE r.rolname = caller AND (r.rolsuper OR r.rolcreatedb)) THEN
                RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'permission denied to create database';
            END IF;
            IF EXISTS (SELECT FROM pg_database d WHERE d.datname = database_name) THEN
                RAISE EXCEPTION USING ERRCODE = '42P04', MESSAGE = format('database "%s" already exists', database_name);
            END IF;
            -- The share must be another namespace's of this account, granted to this namespace.
            IF (account_id IS NOT NULL AND account_id IS DISTINCT FROM pg_standin.cluster_setting('account_id'))
               OR NOT EXISTS (SELECT FROM pg_standin.datashares s
                                JOIN pg_standin.datashare_consumers c ON c.share_name = s.share_name
                               WHERE s.share_name = create_datashare_database.share_name
                                 AND s.producer_namespace = lower(namespace_id) AND s.producer_namespace <> consumer
                                 AND c.consumer_namespace = consumer) THEN
                RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('datashare "%s" does not exist', share_name);
            END IF;
            SELECT d.datname INTO existing
              FROM pg_standin.datashare_consumers c JOIN pg_database d ON d.datname = c.consumer_database
             WHERE c.share_name = create_datashare_database.share_name AND c.consumer_namespace = consumer;
            IF FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42710',
                    MESSAGE = format('datashare "%s" already has a consumer database "%s"', share_name, existing);
            END IF;
            UPDATE pg_standin.datashare_consumers c SET consumer_database = database_name
             WHERE c.share_name = create_datashare_database.share_name AND c.consumer_namespace = consumer;
        END
        $f$;

    -- MARK: External tables

    -- The external schema an external table is in, by name, with its owner; 3F000 when there's no such external schema,
    -- 42501 when the caller neither owns it nor is a superuser
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_EXTERNAL_TABLE.html: "To create external tables, you
    -- must be the owner of the external schema or a superuser").
    CREATE OR REPLACE FUNCTION pg_standin.owned_external_schema(caller text, schema_name text) RETURNS oid
        LANGUAGE plpgsql STABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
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
            RETURN schema_id;
        END
        $f$;
    REVOKE ALL ON FUNCTION pg_standin.owned_external_schema(text, text) FROM PUBLIC;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_EXTERNAL_TABLE.html: an external table, {"columns":
    -- [{"name", "type"}], "partition_columns": [...], "location", "input_format", "output_format", "serialization_lib",
    -- "serde_parameters": {...}, "parameters": {...}}. Its name may not be taken by another table there.
    CREATE OR REPLACE FUNCTION pg_standin.create_external_table(schema_name text, table_name text, definition text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            details jsonb := coalesce(definition, '{}')::jsonb;
            schema_id oid := pg_standin.owned_external_schema(session_user, schema_name);
        BEGIN
            IF EXISTS (SELECT FROM pg_standin.external_tables t
                        WHERE t.schema_oid = schema_id AND t.table_name = create_external_table.table_name)
               OR EXISTS (SELECT FROM pg_class c WHERE c.relnamespace = schema_id AND c.relname = create_external_table.table_name) THEN
                RAISE EXCEPTION USING ERRCODE = '42P07', MESSAGE = format('relation "%s" already exists', table_name);
            END IF;
            INSERT INTO pg_standin.external_tables (schema_oid, table_name, columns, partition_columns, location, input_format,
                                                    output_format, serialization_lib, serde_parameters, parameters)
            VALUES (schema_id, create_external_table.table_name, coalesce(details -> 'columns', '[]'),
                    coalesce(details -> 'partition_columns', '[]'), coalesce(details ->> 'location', ''),
                    coalesce(details ->> 'input_format', ''), coalesce(details ->> 'output_format', ''),
                    coalesce(details ->> 'serialization_lib', ''), coalesce(details -> 'serde_parameters', '{}'),
                    coalesce(details -> 'parameters', '{}'));
        END
        $f$;

    -- A partition's values in the table's partition-column order, from [[column, value], …] as ALTER TABLE names them;
    -- 42703 for a column that isn't a partition column, 42601 when one is left out or named twice.
    CREATE OR REPLACE FUNCTION pg_standin.external_partition_values(partition_columns jsonb, named jsonb, table_name text)
        RETURNS jsonb
        LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog
        AS $f$
        DECLARE
            keys text[] := ARRAY(SELECT c.item ->> 'name'
                                   FROM jsonb_array_elements(pg_standin.json_array_or_empty(partition_columns)) WITH ORDINALITY AS c(item, position)
                                  ORDER BY c.position);
            pair jsonb;
            found_values text[] := array_fill(NULL::text, ARRAY[cardinality(keys)]);
            place integer;
        BEGIN
            IF cardinality(keys) = 0 THEN
                RAISE EXCEPTION USING ERRCODE = '42809', MESSAGE = format('table "%s" is not partitioned', table_name);
            END IF;
            FOR pair IN SELECT jsonb_array_elements(pg_standin.json_array_or_empty(named)) LOOP
                place := array_position(keys, pair ->> 0);
                IF place IS NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '42703',
                        MESSAGE = format('column "%s" is not a partition column of %s', pair ->> 0, table_name);
                END IF;
                IF found_values[place] IS NOT NULL THEN
                    RAISE EXCEPTION USING ERRCODE = '42601', MESSAGE = format('partition column "%s" specified more than once', pair ->> 0);
                END IF;
                found_values[place] := pair ->> 1;
            END LOOP;
            IF array_position(found_values, NULL) IS NOT NULL THEN
                RAISE EXCEPTION USING ERRCODE = '42601',
                    MESSAGE = format('a partition of %s needs a value for each partition column: %s', table_name, array_to_string(keys, ', '));
            END IF;
            RETURN to_jsonb(found_values);
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_TABLE.html (an external table's clauses): `change` is
    -- {"location"}, {"file_format", "input_format", "output_format", "serialization_lib"}, {"parameters": {...}} (set
    -- over the table's own), {"add_partitions": [{"values": [[column, value], …], "location"}], "if_not_exists"},
    -- {"drop_partition": [[column, value], …]} or {"partition": [[column, value], …], "partition_location"}. A partition
    -- takes the table's formats and SerDe as they are when it's added
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SVV_EXTERNAL_PARTITIONS.html).
    CREATE OR REPLACE FUNCTION pg_standin.alter_external_table(schema_name text, table_name text, change text) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            changes jsonb := coalesce(change, '{}')::jsonb;
            schema_id oid := pg_standin.owned_external_schema(session_user, schema_name);
            external pg_standin.external_tables;
            qualified text := schema_name || '.' || table_name;
            item jsonb;
            wanted jsonb;
            kept jsonb;
        BEGIN
            SELECT * INTO external FROM pg_standin.external_tables t
             WHERE t.schema_oid = schema_id AND t.table_name = alter_external_table.table_name
               FOR UPDATE;
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42P01', MESSAGE = format('relation "%s" does not exist', qualified);
            END IF;
            IF changes ? 'location' THEN
                external.location := changes ->> 'location';
            END IF;
            IF changes ? 'file_format' THEN
                external.input_format := changes ->> 'input_format';
                external.output_format := changes ->> 'output_format';
                external.serialization_lib := changes ->> 'serialization_lib';
            END IF;
            IF changes ? 'parameters' THEN
                external.parameters := coalesce(external.parameters, '{}') || coalesce(changes -> 'parameters', '{}');
            END IF;
            IF changes ? 'add_partitions' THEN
                FOR item IN SELECT jsonb_array_elements(pg_standin.json_array_or_empty(changes -> 'add_partitions')) LOOP
                    wanted := pg_standin.external_partition_values(external.partition_columns, item -> 'values', qualified);
                    IF EXISTS (SELECT FROM jsonb_array_elements(pg_standin.json_array_or_empty(external.partitions)) AS p(present)
                                WHERE p.present -> 'values' = wanted) THEN
                        IF coalesce((changes ->> 'if_not_exists')::boolean, false) THEN
                            CONTINUE;
                        END IF;
                        RAISE EXCEPTION USING ERRCODE = '42710', MESSAGE = format('partition %s of %s already exists', wanted::text, qualified);
                    END IF;
                    external.partitions := pg_standin.json_array_or_empty(external.partitions) || jsonb_build_array(jsonb_build_object(
                        'values', wanted, 'location', item ->> 'location', 'input_format', external.input_format,
                        'output_format', external.output_format, 'serialization_lib', external.serialization_lib,
                        'serde_parameters', coalesce(external.serde_parameters, '{}'), 'parameters', '{}'::jsonb));
                END LOOP;
            END IF;
            IF changes ? 'drop_partition' OR changes ? 'partition' THEN
                wanted := pg_standin.external_partition_values(external.partition_columns,
                                                               coalesce(changes -> 'drop_partition', changes -> 'partition'), qualified);
                SELECT coalesce(jsonb_agg(CASE WHEN changes ? 'partition' AND p.present -> 'values' = wanted
                                               THEN jsonb_set(p.present, '{location}', to_jsonb(changes ->> 'partition_location'))
                                               ELSE p.present END ORDER BY p.position)
                                    FILTER (WHERE changes ? 'partition' OR p.present -> 'values' <> wanted), '[]')
                  INTO kept
                  FROM jsonb_array_elements(pg_standin.json_array_or_empty(external.partitions)) WITH ORDINALITY AS p(present, position);
                IF NOT EXISTS (SELECT FROM jsonb_array_elements(pg_standin.json_array_or_empty(external.partitions)) AS p(present)
                                WHERE p.present -> 'values' = wanted) THEN
                    RAISE EXCEPTION USING ERRCODE = '42704', MESSAGE = format('partition %s of %s does not exist', wanted::text, qualified);
                END IF;
                external.partitions := kept;
            END IF;
            UPDATE pg_standin.external_tables t
               SET location = external.location, input_format = external.input_format, output_format = external.output_format,
                   serialization_lib = external.serialization_lib, parameters = external.parameters, partitions = external.partitions
             WHERE t.schema_oid = schema_id AND t.table_name = alter_external_table.table_name;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DROP_TABLE.html: before DROP TABLE runs, the external tables among
    -- `tables` ({"tables": [[schema, table], …]}) go, each swapped for an empty table of the caller's that the DROP
    -- TABLE then drops, so the statement drops what it names in one transaction and its errors stay PostgreSQL's.
    -- Inside a transaction block an external table is refused, as Redshift refuses DROP EXTERNAL TABLE there
    -- (https://docs.aws.amazon.com/redshift/latest/dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html).
    CREATE OR REPLACE FUNCTION pg_standin.drop_external_tables(tables text, in_block boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            caller text := session_user;
            item jsonb;
            schema_id oid;
            owner_id oid;
        BEGIN
            FOR item IN SELECT jsonb_array_elements(pg_standin.json_array_or_empty(coalesce(tables, '{}')::jsonb -> 'tables')) LOOP
                SELECT n.oid, n.nspowner INTO schema_id, owner_id
                  FROM pg_namespace n JOIN pg_standin.external_tables t ON t.schema_oid = n.oid
                 WHERE n.nspname = item ->> 0 AND t.table_name = item ->> 1;
                CONTINUE WHEN NOT FOUND;
                IF in_block THEN
                    RAISE EXCEPTION USING ERRCODE = '25001', MESSAGE = 'DROP EXTERNAL TABLE cannot run inside a transaction block';
                END IF;
                IF NOT pg_standin.caller_acts_as(caller, owner_id) THEN
                    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = format('must be owner of relation %s', item ->> 1);
                END IF;
                DELETE FROM pg_standin.external_tables t WHERE t.schema_oid = schema_id AND t.table_name = item ->> 1;
                IF to_regclass(quote_ident(item ->> 0) || '.' || quote_ident(item ->> 1)) IS NULL THEN
                    EXECUTE format('CREATE TABLE %I.%I ()', item ->> 0, item ->> 1);
                    EXECUTE format('ALTER TABLE %I.%I OWNER TO %I', item ->> 0, item ->> 1, caller);
                END IF;
            END LOOP;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DROP_SCHEMA.html (DROP SCHEMA … DROP EXTERNAL DATABASE): before
    -- the schemas in {"schemas": [names]} go, the external databases they name go too, with the tables of every DATA
    -- CATALOG schema over them: a database with tables only with CASCADE. A Hive metastore's database is refused, and a
    -- schema without an external database gets a notice. Local schemas and missing ones are left to DROP SCHEMA.
    CREATE OR REPLACE FUNCTION pg_standin.drop_external_databases(schemas text, with_cascade boolean) RETURNS void
        LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog
        AS $f$
        DECLARE
            wanted text;
            external record;
        BEGIN
            FOR wanted IN SELECT jsonb_array_elements_text(pg_standin.json_array_or_empty(coalesce(schemas, '{}')::jsonb -> 'schemas')) LOOP
                SELECT e.source, e.external_database INTO external
                  FROM pg_namespace n JOIN pg_standin.external_schemas e ON e.schema_oid = n.oid
                 WHERE n.nspname = wanted;
                CONTINUE WHEN NOT FOUND;
                IF upper(external.source) = 'HIVE METASTORE' THEN
                    RAISE EXCEPTION USING ERRCODE = '0A000',
                        MESSAGE = 'DROP EXTERNAL DATABASE doesn''t support external databases stored in a HIVE metastore';
                END IF;
                IF upper(external.source) <> 'DATA CATALOG' OR external.external_database = '' THEN
                    RAISE NOTICE 'no external database exists for schema "%"', wanted;
                    CONTINUE;
                END IF;
                IF NOT with_cascade AND EXISTS (SELECT FROM pg_standin.external_tables t
                                             JOIN pg_standin.external_schemas e ON e.schema_oid = t.schema_oid
                                            WHERE upper(e.source) = 'DATA CATALOG' AND e.external_database = external.external_database) THEN
                    RAISE EXCEPTION USING ERRCODE = '2BP01',
                        MESSAGE = format('cannot drop external database %s because other objects depend on it', external.external_database),
                        HINT = 'Use DROP ... CASCADE to drop the dependent objects too.';
                END IF;
                DELETE FROM pg_standin.external_tables t USING pg_standin.external_schemas e
                 WHERE e.schema_oid = t.schema_oid AND upper(e.source) = 'DATA CATALOG' AND e.external_database = external.external_database;
            END LOOP;
        END
        $f$;
    """#)
}
