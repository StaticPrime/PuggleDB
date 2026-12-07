import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The layout the rewriter sets in `pg_standin.pending_layout` just before a CREATE TABLE, CREATE TABLE AS, SELECT INTO
/// or ALTER TABLE … ADD COLUMN, which the ddl_command_end trigger applies to the table the statement names, on the live
/// run's server, with `set_config` sent the way the rewriter sends it; and the limits Redshift's ALTER TABLE puts on a
/// table's layout, on resizing a VARCHAR column and on dropping a column.
extension RedshiftStandInSetupSQLLiveTests {
    /// `sql` as the rewriter sends it: `layout` set for the transaction just before it, in the same Query.
    static func withLayout(_ layout: String, _ sql: String) -> String {
        "SELECT pg_catalog.set_config('pg_standin.pending_layout', '\(layout)', true);\n" + sql
    }

    /// A table's layout as the stand-in keeps it, the `columns` of its attributes: by default its distribution style
    /// (and effective style), distribution key column, sort key style and columns, BACKUP and ENCODE AUTO.
    static func layout(of table: String,
                       _ columns: String = "diststyle, effective_diststyle, distkey, sortkey_style, sortkey::text, backup, encode_auto")
        async throws -> [String?] {
        try await rows("SELECT \(columns) FROM pg_standin.table_attributes WHERE reloid = '\(table)'::regclass").first ?? []
    }

    /// A table's column encodings, as column number and encoding.
    static func encodings(of table: String) async throws -> [[String?]] {
        try await rows("SELECT attnum, encoding FROM pg_standin.column_attributes WHERE reloid = '\(table)'::regclass ORDER BY attnum")
    }

    @Test("The layout set before CREATE TABLE, CREATE TABLE AS, SELECT INTO and ALTER TABLE ADD COLUMN goes to the table it names, then is cleared")
    func pendingLayout() async throws {
        do {
            // CREATE TABLE: distribution key, sort key, encodings and BACKUP; the setting is cleared by the statement.
            #expect(try await Self.rows(Self.withLayout(#"{"table":"sql_pl_a","diststyle":"KEY","distkey":"id","sortkey":["d"],"encodings":{"note":"zstd"},"backup":false}"#, """
                CREATE TABLE sql_pl_a (id integer, d date, note varchar(10));
                SELECT current_setting('pg_standin.pending_layout', true)
                """)) == [[""]])
            #expect(try await Self.layout(of: "sql_pl_a") == ["KEY", "KEY", "1", "COMPOUND", "{2}", "f", "f"])
            #expect(try await Self.encodings(of: "sql_pl_a") == [["3", "zstd"]])
            #expect(try await Self.value("SELECT current_setting('pg_standin.pending_layout', true)") == "")
            // A schema, when given, must be the table's; pg_temp is the session's temporary schema. A layout for
            // another table is cleared all the same.
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_b","schema":"public","diststyle":"EVEN"}"#, "CREATE TABLE public.sql_pl_b (id integer)"))
            #expect(try await Self.layout(of: "sql_pl_b", "diststyle, effective_diststyle") == ["EVEN", "EVEN"])
            #expect(try await Self.rows(Self.withLayout(#"{"table":"sql_pl_c","schema":"elsewhere","diststyle":"EVEN"}"#, """
                CREATE TABLE sql_pl_c (id integer);
                SELECT current_setting('pg_standin.pending_layout', true)
                """)) == [[""]])
            #expect(try await Self.layout(of: "sql_pl_c", "diststyle, effective_diststyle") == ["AUTO", "ALL"])
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_other","diststyle":"EVEN"}"#, "CREATE TABLE sql_pl_d (id integer)"))
            #expect(try await Self.layout(of: "sql_pl_d", "diststyle, effective_diststyle") == ["AUTO", "ALL"])
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_tmp","schema":"pg_temp","diststyle":"EVEN","sortkey":["v"]}"#,
                                                    "CREATE TEMPORARY TABLE sql_pl_tmp (id integer, v integer)"))
            #expect(try await Self.layout(of: "sql_pl_tmp", "diststyle, distkey, sortkey_style, sortkey::text") == ["EVEN", nil, "COMPOUND", "{2}"])
            // CREATE TABLE AS names key columns by position as well as by name; SELECT INTO takes a layout too.
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_ctas","distkey":1,"sortkey":[1,3]}"#,
                                                    "CREATE TABLE sql_pl_ctas AS SELECT id, note, d FROM sql_pl_a"))
            #expect(try await Self.layout(of: "sql_pl_ctas", "diststyle, distkey, sortkey_style, sortkey::text") == ["KEY", "1", "COMPOUND", "{1,3}"])
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_mixed","sortkey_style":"INTERLEAVED","sortkey":[3,"id"]}"#,
                                                    "CREATE TABLE sql_pl_mixed AS SELECT id, note, d FROM sql_pl_a"))
            #expect(try await Self.layout(of: "sql_pl_mixed", "sortkey_style, sortkey::text") == ["INTERLEAVED", "{3,1}"])
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_into","diststyle":"ALL"}"#, "SELECT id, d INTO sql_pl_into FROM sql_pl_a"))
            #expect(try await Self.layout(of: "sql_pl_into", "diststyle, effective_diststyle") == ["ALL", "ALL"])
            // A position past the last column fails the statement, which makes nothing.
            let past = try #require(try await Self.refusal(Self.withLayout(#"{"table":"sql_pl_past","distkey":3}"#,
                                                                           "CREATE TABLE sql_pl_past AS SELECT id, d FROM sql_pl_a")))
            #expect(past.value("C") == "42P10")
            #expect(past.value("M") == "column position 3 is out of range")
            #expect(try await Self.rows("SELECT to_regclass('sql_pl_past') IS NULL, current_setting('pg_standin.pending_layout', true)") == [["t", ""]])
            // CREATE TABLE IF NOT EXISTS over a table that's there leaves it as it is, and clears the layout.
            #expect(try await Self.rows("BEGIN;\n" + Self.withLayout(#"{"table":"sql_pl_a","diststyle":"ALL"}"#, """
                CREATE TABLE IF NOT EXISTS sql_pl_a (id integer);
                SELECT current_setting('pg_standin.pending_layout', true)
                """)) == [[""]])
            _ = try await Self.rows("COMMIT")
            #expect(try await Self.layout(of: "sql_pl_a", "diststyle, effective_diststyle") == ["KEY", "KEY"])
            #expect(try await Self.value("SELECT current_setting('pg_standin.pending_layout', true)") == "")
            // LIKE takes the parent's layout and encodings, columns by name, with the parent's OID as the rewriter
            // computes it: an oid, which json_build_object writes as a string, or a number.
            _ = try await Self.rows("""
                SELECT pg_catalog.set_config('pg_standin.pending_layout', json_build_object('table', 'sql_pl_like', 'like', to_regclass('sql_pl_a')::oid)::text, true);
                CREATE TABLE sql_pl_like (LIKE sql_pl_a)
                """)
            #expect(try await Self.layout(of: "sql_pl_like") == ["KEY", "KEY", "1", "COMPOUND", "{2}", "f", "f"])
            #expect(try await Self.encodings(of: "sql_pl_like") == [["3", "zstd"]])
            _ = try await Self.rows("""
                SELECT pg_catalog.set_config('pg_standin.pending_layout', json_build_object('table', 'sql_pl_like_ctas', 'like', to_regclass('sql_pl_ctas')::oid::bigint)::text, true);
                CREATE TABLE sql_pl_like_ctas (LIKE sql_pl_ctas)
                """)
            #expect(try await Self.layout(of: "sql_pl_like_ctas", "diststyle, distkey, sortkey_style, sortkey::text") == ["KEY", "1", "COMPOUND", "{1,3}"])
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_like_none","like":null}"#, "CREATE TABLE sql_pl_like_none (LIKE sql_pl_a)"))
            #expect(try await Self.layout(of: "sql_pl_like_none", "diststyle, effective_diststyle") == ["AUTO", "ALL"])
            // ALTER TABLE … ADD COLUMN … ENCODE gives the new column its encoding and leaves ENCODE AUTO on.
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_b","add_column":"extra","encoding":"BYTEDICT"}"#,
                                                    "ALTER TABLE sql_pl_b ADD COLUMN extra varchar(5)"))
            #expect(try await Self.encodings(of: "sql_pl_b") == [["2", "bytedict"]])
            #expect(try await Self.layout(of: "sql_pl_b", "encode_auto, altered_at IS NOT NULL") == ["t", "t"])
            // ENCODE AUTO, made or altered, keeps the columns' encodings.
            _ = try await Self.rows(Self.withLayout(#"{"table":"sql_pl_auto","encode_auto":true,"encodings":{"v":"az64"}}"#,
                                                    "CREATE TABLE sql_pl_auto (v integer, w integer)"))
            #expect(try await Self.layout(of: "sql_pl_auto", "encode_auto") == ["t"])
            #expect(try await Self.encodings(of: "sql_pl_auto") == [["1", "az64"]])
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_pl_a', '{"encode_auto":true}', true)"#)
            #expect(try await Self.layout(of: "sql_pl_a", "encode_auto") == ["t"])
            #expect(try await Self.encodings(of: "sql_pl_a") == [["3", "zstd"]])
            // ALTER SORTKEY AUTO keeps the sort key's columns; NONE removes them.
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_pl_a', '{"sortkey_style":"AUTO"}', true)"#)
            #expect(try await Self.layout(of: "sql_pl_a", "sortkey_style, sortkey::text") == ["AUTO", "{2}"])
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_pl_a', '{"sortkey_style":"NONE"}', true)"#)
            #expect(try await Self.layout(of: "sql_pl_a", "sortkey_style, sortkey::text") == ["NONE", "{}"])
            // Only the trigger applies a pending layout.
            #expect(try await Self.refusal("SELECT pg_standin.apply_pending_layout('sql_pl_a'::regclass, '{}', false)")?.value("C") == "42501")
            try await Self.dropLayoutTables()
        } catch {
            _ = try? await Self.rows("ROLLBACK")
            try? await Self.dropLayoutTables()
            throw error
        }
    }

    @Test("ALTER refuses what Redshift's ALTER TABLE rules out for interleaved sort keys, temporary tables and encodings, and makes new sort key columns RAW")
    func alterLimits() async throws {
        do {
            _ = try await Self.rows(#"""
                CREATE TABLE sql_al_inter (a integer, b varchar(10), c integer);
                SELECT pg_standin.set_table_layout('sql_al_inter', '{"sortkey_style":"INTERLEAVED","sortkey":["a","c"]}', false);
                CREATE TEMPORARY TABLE sql_al_temp (a integer, b integer);
                CREATE TABLE sql_al_plain (a integer, b varchar(10), c integer);
                SELECT pg_standin.set_table_layout('sql_al_plain', '{"encodings":{"c":"az64"}}', false)
                """#)
            func alter(_ table: String, _ layout: String) async throws -> RedshiftStandInWireNotice? {
                try await Self.refusal("SELECT pg_standin.set_table_layout('\(table)', '\(layout)', true)")
            }
            // An interleaved sort key: no ALTER DISTSTYLE ALL or EVEN, ALTER DISTKEY or ALTER COLUMN ENCODE.
            for layout in [#"{"diststyle":"ALL"}"#, #"{"diststyle":"EVEN"}"#, #"{"distkey":"a"}"#, #"{"diststyle":"KEY","distkey":"a"}"#,
                           #"{"encodings":{"b":"zstd"}}"#] {
                let refused = try await alter("sql_al_inter", layout)
                #expect(refused?.value("C") == "0A000", "\(layout)")
            }
            #expect(try await alter("sql_al_inter", #"{"diststyle":"ALL"}"#)?.value("M")
                    == "ALTER DISTSTYLE ALL is not supported for tables with interleaved sort keys")
            // An interleaved sort key may become compound, in the same ALTER as ALTER DISTSTYLE ALL, a combination the page
            // lists; a compound one can't become interleaved.
            #expect(try await alter("sql_al_inter", #"{"sortkey":["c"],"diststyle":"ALL"}"#) == nil)
            #expect(try await Self.layout(of: "sql_al_inter", "diststyle, sortkey_style, sortkey::text") == ["ALL", "COMPOUND", "{3}"])
            #expect(try await alter("sql_al_plain", #"{"sortkey_style":"INTERLEAVED","sortkey":["a"]}"#)?.value("C") == "0A000")
            // A temporary table: no ALTER DISTSTYLE ALL or EVEN, and no ALTER SORTKEY of any kind; ALTER DISTKEY goes.
            for layout in [#"{"diststyle":"EVEN"}"#, #"{"diststyle":"ALL"}"#, #"{"sortkey":["a"]}"#, #"{"sortkey_style":"AUTO"}"#,
                           #"{"sortkey_style":"NONE"}"#] {
                let refused = try await alter("sql_al_temp", layout)
                #expect(refused?.value("C") == "0A000", "\(layout)")
            }
            #expect(try await alter("sql_al_temp", #"{"distkey":"b"}"#) == nil)
            #expect(try await Self.layout(of: "sql_al_temp", "diststyle, distkey") == ["KEY", "2"])
            // ALTER COLUMN ENCODE to the encoding the column has (its type's default, LZO for VARCHAR) is refused.
            let same = try #require(try await alter("sql_al_plain", #"{"encodings":{"b":"LZO"}}"#))
            #expect(same.value("C") == "22023")
            #expect(same.value("M") == #"column "b" is already encoded as LZO"#)
            #expect(try await alter("sql_al_plain", #"{"encodings":{"b":"zstd"}}"#) == nil)
            #expect(try await alter("sql_al_plain", #"{"encodings":{"b":"zstd"}}"#)?.value("C") == "22023")
            // A column ALTER SORTKEY puts in the sort key is made RAW.
            #expect(try await alter("sql_al_plain", #"{"sortkey":["c","a"]}"#) == nil)
            #expect(try await Self.encodings(of: "sql_al_plain") == [["2", "zstd"], ["3", "raw"]])
            #expect(try await Self.value("SELECT rtrim(encoding) FROM pg_table_def WHERE tablename = 'sql_al_plain' AND \"column\" = 'c'") == "none")
            _ = try await Self.rows("DROP TABLE sql_al_inter, sql_al_plain; DROP TABLE pg_temp.sql_al_temp")
        } catch {
            _ = try? await Self.rows("DROP TABLE IF EXISTS sql_al_inter, sql_al_plain; DROP TABLE IF EXISTS pg_temp.sql_al_temp")
            throw error
        }
    }

    @Test("check_varchar_resize takes a VARCHAR or VARBYTE column, and refuses one of another type, encoded BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K, with a default or in a key")
    func varcharResize() async throws {
        do {
            _ = try await Self.rows("CREATE TABLE sql_vr_parent (k varchar(10) PRIMARY KEY)")
            _ = try await Self.rows(Self.referencing(["public.sql_vr_parent"], """
                CREATE TABLE sql_vr (v varchar(10), i integer, d varchar(10) DEFAULT 'x', bd varchar(10), rl varchar(10), u varchar(10) UNIQUE,
                                     f varchar(10) REFERENCES sql_vr_parent (k), c char(10), vb varbyte(10))
                """))
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_vr', '{"encodings":{"bd":"bytedict","rl":"runlength"}}', false)"#)
            #expect(try await Self.refusal("SELECT pg_standin.check_varchar_resize('sql_vr', 'v')") == nil)
            #expect(try await Self.refusal("SELECT pg_standin.check_varchar_resize('sql_vr', 'vb')") == nil)
            for (column, message) in [("i", #"cannot alter column "i" of relation "sql_vr""#),
                                      ("c", #"cannot alter column "c" of relation "sql_vr""#),
                                      ("d", #"can't alter column "d", which has a default value"#),
                                      ("bd", #"can't alter column "bd", which is encoded BYTEDICT"#),
                                      ("rl", #"can't alter column "rl", which is encoded RUNLENGTH"#),
                                      ("u", #"can't alter column "u", which is in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint"#),
                                      ("f", #"can't alter column "f", which is in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint"#)] {
                let refused = try await Self.refusal("SELECT pg_standin.check_varchar_resize('sql_vr', '\(column)')")
                #expect(refused?.value("C") == "0A000", "\(column)")
                #expect(refused?.value("M") == message, "\(column)")
            }
            #expect(try await Self.refusal("SELECT pg_standin.check_varchar_resize('sql_vr_parent', 'k')")?.value("C") == "0A000")
            #expect(try await Self.refusal("SELECT pg_standin.check_varchar_resize('sql_vr', 'nope')")?.value("C") == "42703")
            _ = try await Self.rows("DROP TABLE sql_vr, sql_vr_parent")
        } catch {
            _ = try? await Self.rows("DROP TABLE IF EXISTS sql_vr, sql_vr_parent")
            throw error
        }
    }

    @Test("A column dropped at the server takes its encoding, and leaves the distribution key and the sort key without it")
    func droppedColumns() async throws {
        do {
            _ = try await Self.rows(#"""
                CREATE TABLE sql_dc (a integer, b integer, c integer, d integer, e integer);
                SELECT pg_standin.set_table_layout('sql_dc', '{"distkey":"a","sortkey":["b","c"],"encodings":{"d":"zstd"}}', false)
                """#)
            // The rewriter refuses DROP COLUMN of a key column before the ALTER; one that reaches the server is taken.
            _ = try await Self.rows("ALTER TABLE sql_dc DROP COLUMN d; ALTER TABLE sql_dc DROP COLUMN b; ALTER TABLE sql_dc DROP COLUMN a")
            #expect(try await Self.encodings(of: "sql_dc").isEmpty)
            #expect(try await Self.layout(of: "sql_dc", "diststyle, effective_diststyle, distkey, sortkey_style, sortkey::text")
                    == ["AUTO", "ALL", nil, "COMPOUND", "{3}"])
            _ = try await Self.rows("ALTER TABLE sql_dc DROP COLUMN c")
            #expect(try await Self.layout(of: "sql_dc", "sortkey_style, sortkey::text") == ["NONE", "{}"])
            _ = try await Self.rows("DROP TABLE sql_dc")
        } catch {
            _ = try? await Self.rows("DROP TABLE IF EXISTS sql_dc")
            throw error
        }
    }

    /// Drops the tables `pendingLayout` made: the temporary one in the session that made it, then the rest.
    static func dropLayoutTables() async throws {
        _ = try await rows("DROP TABLE IF EXISTS pg_temp.sql_pl_tmp")
        _ = try await rows("""
            DO $d$
            DECLARE
                made record;
            BEGIN
                FOR made IN SELECT c.oid::regclass AS name FROM pg_class c WHERE c.relkind = 'r' AND starts_with(c.relname, 'sql_pl_') LOOP
                    EXECUTE 'DROP TABLE ' || made.name;
                END LOOP;
            END
            $d$
            """, as: .superuser)
    }
}
