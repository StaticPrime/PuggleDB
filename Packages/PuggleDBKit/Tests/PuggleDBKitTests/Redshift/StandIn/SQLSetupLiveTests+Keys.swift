import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Redshift's informational keys, ADD PRIMARY KEY and ADD UNIQUE over rows that already break them, TRUNCATE and schema
/// quotas, on the live run's server, with the functions called the way the rewriter calls them.
extension RedshiftStandInSetupSQLLiveTests {
    /// `statement`, which makes a foreign key to the tables `referenced` names, wrapped the way the rewriter wraps it.
    static func referencing(_ referenced: [String], _ statement: String) -> String {
        let names = referenced.map(RedshiftStandInSQLText.dollarQuoted).joined(separator: ", ")
        return """
            DO $d$ BEGIN
                PERFORM pg_standin.reference_keys(ARRAY[\(names)], true);
                EXECUTE \(RedshiftStandInSQLText.dollarQuoted(statement));
                PERFORM pg_standin.reference_keys(ARRAY[\(names)], false);
            END $d$
            """
    }

    // MARK: Informational keys

    @Test("Primary keys and unique constraints take rows that break them, in every session, and still read as keys")
    func informationalKeys() async throws {
        _ = try await Self.rows("""
            CREATE TABLE sql_keys (id int PRIMARY KEY, code varchar(10) UNIQUE, note varchar(20));
            INSERT INTO sql_keys VALUES (1, 'a', 'first'), (1, 'a', 'again'), (2, 'b', 'second')
            """)
        #expect(try await Self.rows("""
            SELECT c.relname, i.indisunique, i.indisprimary, i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
             WHERE i.indrelid = 'sql_keys'::regclass ORDER BY 1
            """) == [["sql_keys_code_key", "f", "f", "t"], ["sql_keys_pkey", "f", "t", "t"]])
        // Made and filled in one transaction block, and a temporary table's.
        _ = try await Self.rows("""
            BEGIN; CREATE TABLE sql_keys_block (id int PRIMARY KEY); INSERT INTO sql_keys_block VALUES (1), (1); COMMIT;
            CREATE TEMP TABLE sql_keys_temp (id int PRIMARY KEY); INSERT INTO sql_keys_temp VALUES (1), (1)
            """)
        #expect(try await Self.value("SELECT count(*) FROM sql_keys_temp") == "2")
        // A session opened afterwards reads them the same way.
        let later = try await Self.fixture().open(.user)
        do {
            _ = try await later.run("INSERT INTO sql_keys VALUES (2, 'b', 'later'); INSERT INTO sql_keys_block VALUES (1)")
        } catch {
            await later.close()
            throw error
        }
        await later.close()
        #expect(try await Self.rows("SELECT (SELECT count(*) FROM sql_keys), (SELECT count(*) FROM sql_keys_block)") == [["4", "3"]])
        // The catalog still lists them as keys, as Redshift's does.
        #expect(try await Self.rows("""
            SELECT constraint_name, constraint_type FROM information_schema.table_constraints
             WHERE table_name = 'sql_keys' AND constraint_type IN ('PRIMARY KEY', 'UNIQUE') ORDER BY 1
            """) == [["sql_keys_code_key", "UNIQUE"], ["sql_keys_pkey", "PRIMARY KEY"]])
        #expect(try await Self.rows("SELECT column_name, key_seq, pk_name FROM pg_standin.show_primary_keys(NULL, 'public', 'sql_keys', NULL)")
                == [["id", "1", "sql_keys_pkey"]])
        // The stand-in's own tables keep their keys enforced.
        #expect(try await Self.value("SELECT bool_and(indisunique) FROM pg_index WHERE indrelid = 'pg_standin.table_attributes'::regclass",
                                     as: .superuser) == "t")
        _ = try await Self.rows("DROP TABLE sql_keys, sql_keys_block, sql_keys_temp")
    }

    @Test("A foreign key made the rewriter's way takes orphans, lets referenced rows go, and counts as validated")
    func foreignKeys() async throws {
        let fixture = try Self.fixture()
        _ = try await Self.rows("""
            CREATE TABLE sql_fk_parent (id int PRIMARY KEY, code varchar(10) UNIQUE);
            INSERT INTO sql_fk_parent VALUES (1, 'a'), (1, 'a'), (2, 'b')
            """)
        // PostgreSQL alone won't reference columns whose index isn't unique; with no columns named, it finds the key.
        #expect(try await Self.refusal("CREATE TABLE sql_fk_plain (parent int REFERENCES sql_fk_parent (id))")?.value("C") == "42830")
        _ = try await Self.rows("CREATE TABLE sql_fk_bare (parent int REFERENCES sql_fk_parent)")
        _ = try await Self.rows(Self.referencing(["sql_fk_parent"], """
            CREATE TABLE sql_fk_child (id int, parent int REFERENCES sql_fk_parent (id), code varchar(10) REFERENCES sql_fk_parent (code))
            """))
        // Orphans go in, and referenced rows are deleted and changed under them.
        _ = try await Self.rows("""
            INSERT INTO sql_fk_child VALUES (1, 999, 'zzz'), (2, 1, 'a'), (3, NULL, NULL);
            INSERT INTO sql_fk_bare VALUES (888);
            DELETE FROM sql_fk_parent WHERE id = 2;
            UPDATE sql_fk_parent SET id = 7 WHERE id = 1
            """)
        #expect(try await Self.rows("""
            SELECT (SELECT count(*) FROM sql_fk_child), (SELECT count(*) FROM sql_fk_bare),
                   (SELECT string_agg(id || code, ',' ORDER BY id) FROM sql_fk_parent)
            """) == [["3", "1", "7a,7a"]])
        // The keys' indexes are informational again; every trigger of the foreign keys is disabled; each counts as validated.
        #expect(try await Self.rows("""
            SELECT (SELECT bool_or(indisunique) FROM pg_index WHERE indrelid = 'sql_fk_parent'::regclass),
                   (SELECT string_agg(DISTINCT t.tgenabled::text, ',') FROM pg_trigger t JOIN pg_constraint k ON k.oid = t.tgconstraint
                     WHERE k.confrelid = 'sql_fk_parent'::regclass),
                   (SELECT count(*) FROM pg_trigger t JOIN pg_constraint k ON k.oid = t.tgconstraint WHERE k.confrelid = 'sql_fk_parent'::regclass),
                   (SELECT bool_and(convalidated) FROM pg_constraint WHERE confrelid = 'sql_fk_parent'::regclass)
            """) == [["f", "D", "12", "t"]])
        #expect(try await Self.rows("""
            SELECT pk_table_name, pk_column_name, fk_table_name, fk_column_name FROM pg_standin.show_foreign_keys(NULL, 'public', 'sql_fk_child', false, NULL)
             ORDER BY 2
            """) == [["sql_fk_parent", "code", "sql_fk_child", "code"], ["sql_fk_parent", "id", "sql_fk_child", "parent"]])
        // ALTER TABLE … ADD FOREIGN KEY checks the rows already there unless it's NOT VALID, as the rewriter writes it.
        _ = try await Self.rows("CREATE TABLE sql_fk_later (parent int); INSERT INTO sql_fk_later VALUES (12345)")
        #expect(try await Self.refusal(Self.referencing(["sql_fk_parent"], """
            ALTER TABLE sql_fk_later ADD FOREIGN KEY (parent) REFERENCES sql_fk_parent (id)
            """))?.value("C") == "23503")
        _ = try await Self.rows(Self.referencing(["sql_fk_parent"], """
            ALTER TABLE sql_fk_later ADD CONSTRAINT sql_fk_later_parent FOREIGN KEY (parent) REFERENCES sql_fk_parent (id) NOT VALID
            """))
        _ = try await Self.rows("INSERT INTO sql_fk_later VALUES (54321)")
        #expect(try await Self.rows("SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'sql_fk_later'::regclass")
                == [["sql_fk_later_parent", "t"]])
        #expect(try await Self.value("SELECT bool_or(indisunique) FROM pg_index WHERE indrelid = 'sql_fk_parent'::regclass") == "f")
        // A table that references itself, made in one statement.
        _ = try await Self.rows("""
            CREATE TABLE sql_fk_self (id int PRIMARY KEY, parent int REFERENCES sql_fk_self (id));
            INSERT INTO sql_fk_self VALUES (1, NULL), (1, 5), (2, 99)
            """)
        #expect(try await Self.value("SELECT count(*) FROM sql_fk_self") == "3")
        // Names that aren't tables are left for the statement to report.
        _ = try await Self.rows("SELECT pg_standin.reference_keys(ARRAY['public.sql_fk_none', 'sql_fk_nowhere.t'], true)")
        // Another user makes the keys enforced for a statement only with REFERENCES on the table, and never informational.
        let denied = try #require(try await Self.refusal("SELECT pg_standin.reference_keys(ARRAY['public.sql_fk_parent'], true)", as: .other))
        #expect(denied.value("C") == "42501")
        #expect(denied.value("M") == "permission denied for table sql_fk_parent")
        #expect(try await Self.refusal("SELECT pg_standin.make_keys_informational('public.sql_fk_parent')", as: .other)?.value("C") == "42501")
        _ = try await Self.rows("GRANT REFERENCES ON sql_fk_parent TO \(fixture.other)")
        _ = try await Self.rows(Self.referencing(["public.sql_fk_parent"], "CREATE TABLE sql_fk_other (parent int REFERENCES public.sql_fk_parent (id))"),
                                as: .other)
        #expect(try await Self.value("SELECT count(*) FROM pg_constraint WHERE conrelid = 'sql_fk_other'::regclass", as: .other) == "1")
        #expect(try await Self.value("SELECT bool_or(indisunique) FROM pg_index WHERE indrelid = 'sql_fk_parent'::regclass") == "f")
        _ = try await Self.rows("DROP TABLE sql_fk_other", as: .other)
        _ = try await Self.rows("DROP TABLE sql_fk_self, sql_fk_later, sql_fk_child, sql_fk_bare, sql_fk_parent")
    }

    // MARK: ADD PRIMARY KEY and ADD UNIQUE

    @Test("add_key makes a primary key or unique constraint over rows that already break it, under PostgreSQL's own names")
    func addKey() async throws {
        let fixture = try Self.fixture()
        _ = try await Self.rows("""
            CREATE TABLE sql_add (id int, code text, other int);
            INSERT INTO sql_add VALUES (1, 'a', 1), (1, 'a', 2), (2, NULL, 3), (3, NULL, 3)
            """)
        // PostgreSQL's own statement refuses rows that break the key.
        #expect(try await Self.refusal("ALTER TABLE sql_add ADD PRIMARY KEY (id)")?.value("C") == "23505")
        _ = try await Self.rows("""
            SELECT pg_standin.add_key('sql_add', NULL, 'PRIMARY KEY', ARRAY['id']);
            SELECT pg_standin.add_key('sql_add', NULL, 'unique', ARRAY['code']);
            SELECT pg_standin.add_key('sql_add', 'sql_add_id_code', ' Unique ', ARRAY['id', 'code'])
            """)
        #expect(try await Self.rows("""
            SELECT k.conname, k.contype, pg_get_constraintdef(k.oid), i.indisunique, i.indisprimary, i.indisvalid
              FROM pg_constraint k JOIN pg_index i ON i.indexrelid = k.conindid WHERE k.conrelid = 'sql_add'::regclass ORDER BY 1
            """) == [["sql_add_code_key", "u", "UNIQUE (code)", "f", "f", "t"],
                     ["sql_add_id_code", "u", "UNIQUE (id, code)", "f", "f", "t"],
                     ["sql_add_pkey", "p", "PRIMARY KEY (id)", "f", "t", "t"]])
        // The primary key's column is NOT NULL; no plain index is left; rows that break the keys still go in.
        #expect(try await Self.rows("SELECT attname, attnotnull FROM pg_attribute WHERE attrelid = 'sql_add'::regclass AND attnum > 0 ORDER BY attnum")
                == [["id", "t"], ["code", "f"], ["other", "f"]])
        _ = try await Self.rows("INSERT INTO sql_add VALUES (1, 'a', 4)")
        #expect(try await Self.rows("""
            SELECT (SELECT count(*) FROM sql_add),
                   (SELECT count(*) FROM pg_index i WHERE i.indrelid = 'sql_add'::regclass
                       AND NOT EXISTS (SELECT FROM pg_constraint k WHERE k.conindid = i.indexrelid))
            """) == [["5", "0"]])
        // Without rows that break it, it's PostgreSQL's own statement.
        _ = try await Self.rows("""
            CREATE TABLE sql_add_clean (id int, code text);
            INSERT INTO sql_add_clean VALUES (1, 'a'), (2, 'b');
            SELECT pg_standin.add_key('sql_add_clean', NULL, 'PRIMARY KEY', ARRAY['id'])
            """)
        #expect(try await Self.rows("""
            SELECT k.conname, i.indisunique FROM pg_constraint k JOIN pg_index i ON i.indexrelid = k.conindid
             WHERE k.conrelid = 'sql_add_clean'::regclass
            """) == [["sql_add_clean_pkey", "f"]])
        // Names PostgreSQL quotes, shortens and numbers, with and without rows that break the key.
        _ = try await Self.rows("""
            CREATE TABLE "Sql Add Odd" ("Key Col" int);
            INSERT INTO "Sql Add Odd" VALUES (1), (1);
            SELECT pg_standin.add_key('"Sql Add Odd"', NULL, 'PRIMARY KEY', ARRAY['Key Col']);
            CREATE TABLE a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_xx (a_column_with_a_long_name_as_well int);
            INSERT INTO a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_xx VALUES (1), (1);
            SELECT pg_standin.add_key('a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_xx', NULL, 'UNIQUE', ARRAY['a_column_with_a_long_name_as_well']);
            CREATE TABLE a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_yy (a_column_with_a_long_name_as_well int);
            SELECT pg_standin.add_key('a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_yy', NULL, 'UNIQUE', ARRAY['a_column_with_a_long_name_as_well'])
            """)
        #expect(try await Self.rows("""
            SELECT k.conname, pg_get_constraintdef(k.oid) FROM pg_constraint k
             WHERE k.conrelid IN ('"Sql Add Odd"'::regclass, 'a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_xx'::regclass,
                                  'a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_yy'::regclass) ORDER BY 1
            """) == [["Sql Add Odd_pkey", #"PRIMARY KEY ("Key Col")"#],
                     ["a_table_with_a_rather_long_na_a_column_with_a_long_name_as__key", "UNIQUE (a_column_with_a_long_name_as_well)"],
                     ["a_table_with_a_rather_long_na_a_column_with_a_long_name_as_key1", "UNIQUE (a_column_with_a_long_name_as_well)"]])
        // Its own errors, and PostgreSQL's, with nothing left behind.
        _ = try await Self.rows("""
            CREATE TABLE sql_add_nulls (id int);
            INSERT INTO sql_add_nulls VALUES (1), (1), (NULL);
            CREATE VIEW sql_add_view AS SELECT * FROM sql_add
            """)
        let errors: [(sql: String, code: String)] = [
            ("SELECT pg_standin.add_key('sql_add', NULL, 'PRIMARY KEY', ARRAY['other'])", "42P16"),
            ("SELECT pg_standin.add_key('sql_add', NULL, 'UNIQUE', ARRAY['nope'])", "42703"),
            ("SELECT pg_standin.add_key('sql_add', 'sql_add_pkey', 'UNIQUE', ARRAY['other'])", "42P07"),
            ("SELECT pg_standin.add_key('sql_add', NULL, 'CHECK', ARRAY['other'])", "22023"),
            ("SELECT pg_standin.add_key('sql_add', NULL, 'UNIQUE', ARRAY[]::text[])", "42601"),
            ("SELECT pg_standin.add_key('sql_add_view', NULL, 'UNIQUE', ARRAY['id'])", "42809"),
            ("SELECT pg_standin.add_key('sql_add_nulls', NULL, 'PRIMARY KEY', ARRAY['id'])", "23502"),
            ("SELECT pg_standin.add_key('public.sql_add', 'sql_add_by_other', 'UNIQUE', ARRAY['other'])", "42501"),
        ]
        for error in errors {
            let role: Role = error.code == "42501" ? .other : .user
            #expect(try await Self.refusal(error.sql, as: role)?.value("C") == error.code, "\(error.sql)")
        }
        #expect(try await Self.refusal("SELECT pg_standin.add_key('public.sql_add', 'sql_add_by_other', 'UNIQUE', ARRAY['other'])", as: .other)?
                    .value("M") == "must be owner of table sql_add")
        #expect(try await Self.value("SELECT count(*) FROM pg_index WHERE indrelid = 'sql_add_nulls'::regclass") == "0")
        // A rolled-back transaction keeps nothing.
        _ = try await Self.rows("BEGIN; SELECT pg_standin.add_key('sql_add', 'sql_add_rolled_back', 'UNIQUE', ARRAY['other']); ROLLBACK")
        #expect(try await Self.value("SELECT count(*) FROM pg_class WHERE relname = 'sql_add_rolled_back'") == "0")
        // A holder of the ALTER TABLE permission (sys:dba has it) and a superuser may; the key is the table owner's.
        _ = try await Self.rows("GRANT \"sys:dba\" TO \(fixture.other)", as: .superuser)
        var holderError: (any Error)?
        do {
            _ = try await Self.rows("SELECT pg_standin.add_key('public.sql_add', 'sql_add_by_dba', 'UNIQUE', ARRAY['other'])", as: .other)
        } catch {
            holderError = error
        }
        _ = try await Self.rows("REVOKE \"sys:dba\" FROM \(fixture.other)", as: .superuser)
        if let holderError { throw holderError }
        _ = try await Self.rows("SELECT pg_standin.add_key('public.sql_add', 'sql_add_by_admin', 'UNIQUE', ARRAY['other', 'id'])", as: .admin)
        #expect(try await Self.rows("""
            SELECT c.relname, c.relowner = '\(fixture.user)'::regrole, i.indisunique FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
             WHERE c.relname IN ('sql_add_by_dba', 'sql_add_by_admin') ORDER BY 1
            """) == [["sql_add_by_admin", "t", "f"], ["sql_add_by_dba", "t", "f"]])
        _ = try await Self.rows("""
            DROP VIEW sql_add_view;
            DROP TABLE sql_add, sql_add_clean, sql_add_nulls, "Sql Add Odd", a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_xx,
                       a_table_with_a_rather_long_name_that_goes_on_and_on_and_on_yy
            """)
    }

    // MARK: TRUNCATE

    @Test("TRUNCATE empties a table, deleting the rows of one that foreign keys reference, and a rollback brings them back")
    func truncate() async throws {
        _ = try await Self.rows("""
            CREATE TABLE sql_trunc_parent (id int PRIMARY KEY);
            INSERT INTO sql_trunc_parent VALUES (1), (1), (2);
            CREATE TABLE sql_trunc_plain (id int);
            INSERT INTO sql_trunc_plain VALUES (1), (2)
            """)
        _ = try await Self.rows(Self.referencing(["sql_trunc_parent"], "CREATE TABLE sql_trunc_child (parent int REFERENCES sql_trunc_parent (id))"))
        _ = try await Self.rows("INSERT INTO sql_trunc_child VALUES (1), (999)")
        // PostgreSQL's own TRUNCATE refuses a table another table's foreign key references, triggers disabled or not.
        #expect(try await Self.refusal("TRUNCATE sql_trunc_parent")?.value("C") == "0A000")
        _ = try await Self.rows("SELECT pg_standin.truncate('sql_trunc_parent'); SELECT pg_standin.truncate('sql_trunc_child')")
        #expect(try await Self.rows("SELECT (SELECT count(*) FROM sql_trunc_parent), (SELECT count(*) FROM sql_trunc_child)") == [["0", "0"]])
        // In a transaction block, a rollback brings the rows back.
        _ = try await Self.rows("BEGIN; SELECT pg_standin.truncate('sql_trunc_plain'); ROLLBACK")
        #expect(try await Self.value("SELECT count(*) FROM sql_trunc_plain") == "2")
        // Another user needs the privilege PostgreSQL asks for.
        #expect(try await Self.refusal("SELECT pg_standin.truncate('public.sql_trunc_plain')", as: .other)?.value("C") == "42501")
        _ = try await Self.rows("SELECT pg_standin.truncate('sql_trunc_plain')")
        #expect(try await Self.value("SELECT count(*) FROM sql_trunc_plain") == "0")
        _ = try await Self.rows("DROP TABLE sql_trunc_child, sql_trunc_parent, sql_trunc_plain")
    }

    // MARK: Schema quotas

    @Test("A superuser sets any schema's quota; a user only the quota of a schema their transaction made; SVV_SCHEMA_QUOTA_STATE shows them")
    func schemaQuotas() async throws {
        let fixture = try Self.fixture()
        let state = "SELECT trim(schema_name), quota FROM svv_schema_quota_state WHERE schema_name LIKE 'sql_quota_%' ORDER BY 1"
        _ = try await Self.rows("""
            CREATE SCHEMA sql_quota_a;
            SELECT pg_standin.set_schema_quota('sql_quota_a', 2048);
            CREATE TABLE sql_quota_a.big AS SELECT g, repeat('x', 1000) AS filler FROM generate_series(1, 5000) AS g
            """, as: .admin)
        // The table's 6,064 kB on disk, in megabytes rounded up, and as a share of the quota.
        #expect(try await Self.rows("""
            SELECT trim(schema_name), schema_owner > 0, quota, disk_usage, disk_usage_pct FROM svv_schema_quota_state
             WHERE schema_name LIKE 'sql_quota_%'
            """, as: .admin) == [["sql_quota_a", "t", "2048", "6", "0.29"]])
        // A regular user sees the schemas they own or may use.
        #expect(try await Self.rows(state).isEmpty)
        _ = try await Self.rows("GRANT USAGE ON SCHEMA sql_quota_a TO \(fixture.user)", as: .admin)
        #expect(try await Self.rows(state) == [["sql_quota_a", "2048"]])
        // A user gives a schema they make its quota in the same transaction, and only then.
        _ = try await Self.rows("GRANT CREATE ON DATABASE \(fixture.database) TO \(fixture.user)", as: .superuser)
        _ = try await Self.rows("BEGIN; CREATE SCHEMA sql_quota_b; SELECT pg_standin.set_schema_quota('sql_quota_b', 100); COMMIT")
        let later = try #require(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_b', 200)"))
        #expect(later.value("C") == "42501")
        #expect(later.value("M") == "must be superuser to change the quota of schema sql_quota_b")
        #expect(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_b', NULL)")?.value("C") == "42501")
        #expect(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_a', 1)")?.value("C") == "42501")
        // CREATE SCHEMA IF NOT EXISTS … QUOTA: only a schema that's new takes it.
        _ = try await Self.rows("SELECT pg_standin.set_schema_quota('sql_quota_b', 300, true)")
        _ = try await Self.rows("BEGIN; CREATE SCHEMA IF NOT EXISTS sql_quota_c; SELECT pg_standin.set_schema_quota('sql_quota_c', 10, true); COMMIT")
        // Writing the schema's own row doesn't make it new; a savepoint released or an exception block does count.
        #expect(try await Self.refusal("BEGIN; ALTER SCHEMA sql_quota_b RENAME TO sql_quota_br; SELECT pg_standin.set_schema_quota('sql_quota_br', 999)")?
                    .value("C") == "42501")
        _ = try await Self.rows("ROLLBACK")
        _ = try await Self.rows("""
            BEGIN; SAVEPOINT made; CREATE SCHEMA sql_quota_d; RELEASE SAVEPOINT made; SELECT pg_standin.set_schema_quota('sql_quota_d', 40); COMMIT;
            DO $d$ BEGIN
                BEGIN
                    EXECUTE 'CREATE SCHEMA sql_quota_e';
                EXCEPTION WHEN duplicate_schema THEN NULL;
                END;
                PERFORM pg_standin.set_schema_quota('sql_quota_e', 50, true);
            END $d$
            """)
        #expect(try await Self.rows(state) == [["sql_quota_a", "2048"], ["sql_quota_b", "100"], ["sql_quota_c", "10"], ["sql_quota_d", "40"],
                                              ["sql_quota_e", "50"]])
        // Users can't write the quotas or the notes themselves.
        #expect(try await Self.refusal("INSERT INTO pg_standin.schema_quotas VALUES ('sql_quota_b'::regnamespace, 1)")?.value("C") == "42501")
        #expect(try await Self.refusal("INSERT INTO pg_standin.schemas_made VALUES ('sql_quota_b'::regnamespace, pg_current_xact_id())")?
                    .value("C") == "42501")
        // A superuser's errors and limits; UNLIMITED takes the quota away, and a dropped schema's goes with it.
        #expect(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_none', 10)", as: .admin)?.value("C") == "3F000")
        #expect(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_a', -1)", as: .admin)?.value("M") == "invalid quota -1")
        #expect(try await Self.refusal("SELECT pg_standin.set_schema_quota('sql_quota_a', 2147483648)", as: .admin)?.value("C") == "22023")
        _ = try await Self.rows("""
            SELECT pg_standin.set_schema_quota('sql_quota_a', 2147483647);
            SELECT pg_standin.set_schema_quota('sql_quota_b', NULL);
            SELECT pg_standin.set_schema_quota('sql_quota_c', 0)
            """, as: .admin)
        #expect(try await Self.rows("""
            SELECT trim(schema_name), quota, disk_usage_pct FROM svv_schema_quota_state WHERE schema_name IN ('sql_quota_a', 'sql_quota_b', 'sql_quota_c')
             ORDER BY 1
            """, as: .admin) == [["sql_quota_a", "2147483647", "0"], ["sql_quota_c", "0", nil]])
        _ = try await Self.rows("DROP SCHEMA sql_quota_a CASCADE", as: .admin)
        #expect(try await Self.value("""
            SELECT count(*) FROM pg_standin.schema_quotas q WHERE NOT EXISTS (SELECT FROM pg_namespace n WHERE n.oid = q.schema_id)
            """, as: .superuser) == "0")
        _ = try await Self.rows("DROP SCHEMA sql_quota_b, sql_quota_c, sql_quota_d, sql_quota_e CASCADE")
        _ = try await Self.rows("REVOKE CREATE ON DATABASE \(fixture.database) FROM \(fixture.user)", as: .superuser)
        #expect(try await Self.value("SELECT count(*) FROM pg_standin.schemas_made m WHERE NOT EXISTS (SELECT FROM pg_namespace n WHERE n.oid = m.schema_id)",
                                     as: .superuser) == "0")
    }
}
