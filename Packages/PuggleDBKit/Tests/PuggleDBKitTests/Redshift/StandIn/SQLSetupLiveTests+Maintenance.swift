import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// ANALYZE, ANALYZE COMPRESSION, the VACUUM records and the unload and load views on the live run's server, with the
/// functions called the way the rewriter and the front call them.
extension RedshiftStandInSetupSQLLiveTests {
    // MARK: ANALYZE

    @Test("ANALYZE skips a table whose changes are under the threshold, analyzes its predicate or listed columns, and is recorded for superusers")
    func analyze() async throws {
        let fixture = try Self.fixture()
        _ = try await Self.rows("""
            CREATE TABLE sql_an_plain (id integer, note varchar(20)) WITH (autovacuum_enabled = false);
            INSERT INTO sql_an_plain SELECT g, 'n' || g FROM generate_series(1, 100) g;
            CREATE TABLE sql_an_keyed (id integer, region varchar(10), amount integer) WITH (autovacuum_enabled = false);
            SELECT pg_standin.set_table_layout('sql_an_keyed', '{"distkey": "region", "sortkey": ["id"]}', false);
            INSERT INTO sql_an_keyed SELECT g, 'r' || (g % 5), g * 3 FROM generate_series(1, 200) g
            """)
        func analyze(_ table: String, _ columns: String = "NULL", predicate: Bool = false, verbose: Bool = false, as role: Role = .user) async throws
            -> String? {
            try await Self.value("SELECT pg_standin.analyze('\(table)', \(columns), \(predicate), \(verbose))", as: role)
        }
        // Never analyzed, then unchanged, then 5 rows of 105 changed (under 10 percent), then 20 of 120.
        #expect(try await analyze("sql_an_plain") == "ANALYZE")
        #expect(try await analyze("sql_an_plain") == "ANALYZE SKIP")
        _ = try await Self.rows("INSERT INTO sql_an_plain SELECT g, 'm' FROM generate_series(101, 105) g")
        #expect(try await analyze("sql_an_plain") == "ANALYZE SKIP")
        _ = try await Self.rows("INSERT INTO sql_an_plain SELECT g, 'm' FROM generate_series(106, 120) g")
        #expect(try await analyze("sql_an_plain") == "ANALYZE")
        // A threshold of 0 never skips.
        _ = try await Self.rows("SET pg_standin.analyze_threshold_percent = '0'")
        #expect(try await analyze("sql_an_plain") == "ANALYZE")
        // PREDICATE COLUMNS: the distribution and sort key columns; then a column list.
        #expect(try await analyze("sql_an_keyed", predicate: true) == "ANALYZE")
        #expect(try await Self.value("SELECT string_agg(attname::text, ',' ORDER BY attname) FROM pg_stats WHERE tablename = 'sql_an_keyed'") == "id,region")
        #expect(try await analyze("sql_an_keyed", "ARRAY['amount']") == "ANALYZE")
        #expect(try await Self.value("SELECT string_agg(attname::text, ',' ORDER BY attname) FROM pg_stats WHERE tablename = 'sql_an_keyed'")
                == "amount,id,region")
        #expect(try await analyze("sql_an_keyed", verbose: true) == "ANALYZE")
        // A view is passed over; a materialized view is analyzed, but not by columns; an unknown column is refused.
        _ = try await Self.rows("""
            CREATE VIEW sql_an_view AS SELECT * FROM sql_an_plain;
            CREATE MATERIALIZED VIEW sql_an_mv AS SELECT id FROM sql_an_plain
            """)
        #expect(try await analyze("sql_an_view") == "ANALYZE")
        #expect(try await analyze("sql_an_mv") == "ANALYZE")
        #expect(try await Self.refusal("SELECT pg_standin.analyze('sql_an_mv', ARRAY['id'], false, false)")?.value("C") == "0A000")
        #expect(try await Self.refusal("SELECT pg_standin.analyze('sql_an_plain', ARRAY['nope'], false, false)")?.value("C") == "42703")
        // Inside a transaction block.
        #expect(try await Self.rows("BEGIN; SELECT pg_standin.analyze('sql_an_plain', NULL, false, false); COMMIT").isEmpty)
        _ = try await Self.rows("RESET pg_standin.analyze_threshold_percent")
        // Another user's table is passed over, unless the user holds the ANALYZE permission through a role. The suite's
        // role is seeded here as well as in the seeds test, which may run later; seeding it again changes nothing.
        #expect(try await analyze("public.sql_an_plain", as: .other) == "ANALYZE")
        _ = try await Self.rows("SELECT pg_standin.seed_principal('\(fixture.role)', 'role', ARRAY[]::text[])", as: .superuser)
        _ = try await Self.rows("SELECT pg_standin.set_system_privilege('\(fixture.role)', 'ANALYZE', true)", as: .admin)
        _ = try await Self.rows("GRANT \(fixture.role) TO \(fixture.other)", as: .superuser)
        var holderError: (any Error)?
        do {
            _ = try await Self.rows("SET pg_standin.analyze_threshold_percent = '0'", as: .other)
            #expect(try await analyze("public.sql_an_plain", as: .other) == "ANALYZE")
            _ = try await Self.rows("RESET pg_standin.analyze_threshold_percent", as: .other)
        } catch {
            holderError = error
        }
        _ = try await Self.rows("REVOKE \(fixture.role) FROM \(fixture.other)", as: .superuser)
        _ = try await Self.rows("SELECT pg_standin.set_system_privilege('\(fixture.role)', 'ANALYZE', false)", as: .admin)
        if let holderError { throw holderError }
        // What STL_ANALYZE and SYS_ANALYZE_HISTORY show a superuser; a regular user sees neither.
        #expect(try await Self.rows("""
            SELECT rtrim(status), rows, modified_rows, threshold_percent FROM stl_analyze WHERE table_name = 'sql_an_plain' ORDER BY starttime LIMIT 5
            """, as: .admin) == [["Full", "100", "100", "10"], ["Skipped", "100", "0", "10"], ["Skipped", "105", "5", "10"],
                                 ["Full", "120", "20", "10"], ["Full", "120", "0", "0"]])
        #expect(try await Self.rows("""
            SELECT rtrim(status), num_predicate_cols FROM stl_analyze WHERE table_name = 'sql_an_keyed' ORDER BY starttime LIMIT 1
            """, as: .admin) == [["PredicateColumn", "2"]])
        #expect(try await Self.rows("""
            SELECT (SELECT rolname FROM pg_roles WHERE oid = userid), count(*) FROM stl_analyze WHERE table_name = 'sql_an_plain' GROUP BY 1 ORDER BY 1
            """, as: .admin) == [[fixture.other, "1"], [fixture.user, "6"]])
        #expect(try await Self.value("SELECT count(*) FROM stl_analyze WHERE table_name IN ('sql_an_view', 'sql_an_mv')", as: .admin) == "1")
        #expect(try await Self.value("""
            SELECT (SELECT count(*) FROM sys_analyze_history WHERE table_name LIKE 'sql_an_%') = (SELECT count(*) FROM stl_analyze WHERE table_name LIKE 'sql_an_%')
            """, as: .admin) == "t")
        #expect(try await Self.rows("SELECT (SELECT count(*) FROM stl_analyze), (SELECT count(*) FROM sys_analyze_history)") == [["0", "0"]])
        // The server's own ANALYZE, not through the function, shows as a full one by the table's owner.
        _ = try await Self.rows("""
            CREATE TABLE sql_an_direct (id integer) WITH (autovacuum_enabled = false);
            INSERT INTO sql_an_direct VALUES (1), (2), (3)
            """)
        _ = try await Self.rows("ANALYZE sql_an_direct")
        #expect(try await Self.rows("""
            SELECT rtrim(status), rows, (SELECT rolname FROM pg_roles WHERE oid = userid) FROM stl_analyze WHERE table_name = 'sql_an_direct'
            """, as: .admin) == [["Full", "3", fixture.user]])
        _ = try await Self.rows("DROP VIEW sql_an_view; DROP MATERIALIZED VIEW sql_an_mv; DROP TABLE sql_an_plain, sql_an_keyed, sql_an_direct")
    }

    @Test("SVV_TABLE_INFO's stats_off counts the rows changed since the last ANALYZE as ANALYZE's threshold counts them, after the counts reach the server too")
    func statsOff() async throws {
        func statsOff() async throws -> String? {
            try await Self.value("SELECT stats_off FROM svv_table_info WHERE \"table\" = 'sql_so'", as: .admin)
        }
        do {
            _ = try await Self.rows("""
                CREATE TABLE sql_so (id integer) WITH (autovacuum_enabled = false);
                INSERT INTO sql_so SELECT generate_series(1, 100)
                """, as: .admin)
            // These reach the server's statistics before the ANALYZE.
            _ = try await Self.rows("SELECT pg_stat_force_next_flush()", as: .admin)
            #expect(try await statsOff() == "100.00")
            // Rows inserted in the same Query as the ANALYZE haven't reached the server's statistics when it runs.
            #expect(try await Self.value("""
                INSERT INTO sql_so SELECT generate_series(101, 200);
                SELECT pg_standin.analyze('sql_so', NULL, false, false)
                """, as: .admin) == "ANALYZE")
            #expect(try await statsOff() == "0.00")
            // They reach it after the ANALYZE reset the server's own count, which counts them again; the ANALYZE had.
            _ = try await Self.rows("SELECT pg_stat_force_next_flush()", as: .admin)
            #expect(try await Self.value("SELECT n_mod_since_analyze FROM pg_stat_all_tables WHERE relid = 'sql_so'::regclass", as: .admin) == "100")
            #expect(try await statsOff() == "0.00")
            // 10 rows inserted, then 15 deleted: 25 changes against 195 rows, though the count is only 5 short.
            _ = try await Self.rows("INSERT INTO sql_so SELECT generate_series(201, 210)", as: .admin)
            #expect(try await statsOff() == "4.76")
            _ = try await Self.rows("DELETE FROM sql_so WHERE id <= 15", as: .admin)
            #expect(try await statsOff() == "12.82")
            _ = try await Self.rows("DROP TABLE sql_so", as: .admin)
        } catch {
            _ = try? await Self.rows("DROP TABLE IF EXISTS sql_so", as: .admin)
            throw error
        }
    }

    // MARK: ANALYZE COMPRESSION

    @Test("ANALYZE COMPRESSION recommends an encoding for each column with its estimated reduction, and records what it analyzed")
    func analyzeCompression() async throws {
        _ = try await Self.rows("""
            CREATE TABLE sql_cmp (id integer, small smallint, amount numeric(10,2), day date, stamp timestamp, code varchar(10), note varchar(200),
                                  flag boolean, ratio double precision, big bigint, wide numeric(30,4), chars char(8), whole numeric)
                WITH (autovacuum_enabled = false);
            SELECT pg_standin.set_table_layout('sql_cmp', '{"sortkey": ["id"]}', false);
            INSERT INTO sql_cmp
            SELECT g, (g % 100)::smallint, (g % 1000) / 4.0, date '2024-01-01' + (g % 365), timestamp '2024-01-01' + g * interval '1 minute',
                   'code' || (g % 7), md5(g::text), g % 2 = 0, g / 3.0, g::bigint * 1000, g * 1.5, 'c' || (g % 3), g
              FROM generate_series(1, 2000) g;
            CREATE TABLE sql_cmp_empty (id integer, v varchar(10));
            CREATE MATERIALIZED VIEW sql_cmp_mv AS SELECT id FROM sql_cmp
            """)
        let report = try await Self.rows("""
            SELECT "Table", "Column", "Encoding", "Est_reduction_pct" FROM pg_standin.analyze_compression('sql_cmp', NULL, NULL)
            """)
        #expect(report.map { $0[0] } == Array(repeating: "sql_cmp", count: 13))
        #expect(report.map { "\($0[1] ?? "")=\($0[2] ?? "")/\($0[3] ?? "")" } == [
            "id=raw/0.00", "small=az64/56.25", "amount=az64/76.56", "day=az64/71.88", "stamp=az64/42.19", "code=bytedict/88.54", "note=zstd/55.56",
            "flag=raw/0.00", "ratio=raw/0.00", "big=az64/67.19", "wide=az64/80.47", "chars=zstd/94.40", "whole=az64/82.81",
        ])
        // The same table gives the same report; a column list leaves the others out; an empty table keeps its encodings.
        #expect(try await Self.rows("""
            SELECT * FROM pg_standin.analyze_compression('sql_cmp', NULL, NULL) EXCEPT SELECT * FROM pg_standin.analyze_compression('sql_cmp', NULL, NULL)
            """).isEmpty)
        #expect(try await Self.rows("""
            SELECT "Column", "Encoding", "Est_reduction_pct" FROM pg_standin.analyze_compression('sql_cmp', ARRAY['small', 'id'], NULL) LIMIT 3
            """) == [["id", "raw", "0.00"], ["small", "az64", "56.25"], ["amount", "N/A", "0.00"]])
        #expect(try await Self.rows("""
            SELECT "Column", "Encoding", "Est_reduction_pct" FROM pg_standin.analyze_compression('sql_cmp_empty', NULL, NULL)
            """) == [["id", "az64", "0.00"], ["v", "lzo", "0.00"]])
        #expect(try await Self.value("SELECT count(*) FROM pg_standin.analyze_compression('sql_cmp', NULL, 5000)") == "13")
        let errors: [(sql: String, code: String)] = [
            ("SELECT * FROM pg_standin.analyze_compression(NULL, NULL, 5000)", "42601"),
            ("SELECT * FROM pg_standin.analyze_compression('sql_cmp', NULL, 999)", "22023"),
            ("SELECT * FROM pg_standin.analyze_compression('sql_cmp', NULL, 1000000001)", "22023"),
            ("SELECT * FROM pg_standin.analyze_compression('sql_cmp', ARRAY['nope'], NULL)", "42703"),
            ("SELECT * FROM pg_standin.analyze_compression('sql_cmp_mv', NULL, NULL)", "0A000"),
        ]
        for error in errors {
            #expect(try await Self.refusal(error.sql)?.value("C") == error.code, "\(error.sql)")
        }
        // Another user's table gives no rows.
        #expect(try await Self.value("SELECT count(*) FROM pg_standin.analyze_compression('public.sql_cmp', NULL, NULL)", as: .other) == "0")
        // SYS_ANALYZE_COMPRESSION_HISTORY: the user's own columns, a sort key column left out; another user sees none.
        #expect(try await Self.rows("""
            SELECT column_position, rtrim(old_encoding), rtrim(new_encoding), rtrim(mode) FROM sys_analyze_compression_history
             WHERE rtrim(table_name) = 'sql_cmp' AND column_position = 5 ORDER BY start_time DESC LIMIT 1
            """) == [["5", "lzo", "bytedict", "ANALYZE ONLY"]])
        #expect(try await Self.value("SELECT count(*) FROM sys_analyze_compression_history WHERE rtrim(table_name) = 'sql_cmp' AND column_position = 0") == "0")
        #expect(try await Self.value("SELECT count(*) FROM sys_analyze_compression_history", as: .other) == "0")
        // It locks each table it analyzes to the end of the transaction, so meanwhile another session can't read it.
        let fixture = try Self.fixture()
        let holder = try await fixture.open(.user)
        let reader: RedshiftStandInBackendLink
        do {
            reader = try await fixture.open(.admin)
        } catch {
            await holder.close()
            throw error
        }
        do {
            _ = try await holder.run("BEGIN; SELECT count(*) FROM pg_standin.analyze_compression('sql_cmp', ARRAY['id'], NULL)", timeout: 20)
            _ = try await reader.run("SET lock_timeout = '300ms'", timeout: 5)
            var code: String?
            do {
                _ = try await reader.run("SELECT count(*) FROM sql_cmp", timeout: 5)
            } catch let refusal as RedshiftStandInBackendRefusal {
                code = refusal.notice.value("C")
            }
            #expect(code == "55P03")
            _ = try await holder.run("ROLLBACK", timeout: 5)
            #expect(try await reader.run("SELECT count(*) FROM sql_cmp", timeout: 5).last?.rows == [["2000"]])
        } catch {
            await holder.close()
            await reader.close()
            throw error
        }
        await holder.close()
        await reader.close()
        _ = try await Self.rows("DROP MATERIALIZED VIEW sql_cmp_mv; DROP TABLE sql_cmp, sql_cmp_empty")
    }

    // MARK: VACUUM

    @Test("A VACUUM the front records shows its kind in STL_VACUUM, SYS_VACUUM_HISTORY and SVV_VACUUM_SUMMARY; one nobody records shows as FULL")
    func vacuumRecords() async throws {
        let fixture = try Self.fixture()
        let process = try #require(try await Self.value("SELECT pg_backend_pid()"))
        func record(_ table: String, _ kind: String, schema: String = "NULL", threshold: String = "NULL", boost: Bool = false,
                    user: String? = nil) async throws {
            _ = try await Self.rows("""
                SELECT pg_standin.record_vacuum('\(user ?? fixture.user)', \(schema), '\(table)', '\(kind)', \(threshold), \(boost), \(process))
                """, as: .superuser)
        }
        _ = try await Self.rows("""
            CREATE TABLE sql_vac_keyed (id integer, note varchar(20)) WITH (autovacuum_enabled = false);
            SELECT pg_standin.set_table_layout('sql_vac_keyed', '{"sortkey": ["id"]}', false);
            INSERT INTO sql_vac_keyed SELECT g, 'n' FROM generate_series(1, 50) g;
            DELETE FROM sql_vac_keyed WHERE id <= 10;
            CREATE TABLE sql_vac_plain (id integer) WITH (autovacuum_enabled = false);
            INSERT INTO sql_vac_plain SELECT generate_series(1, 20)
            """)
        _ = try await Self.rows("VACUUM sql_vac_keyed")
        try await record("sql_vac_keyed", "full")
        #expect(try await Self.rows("""
            SELECT rtrim(vacuum_type), rtrim(status), rows_before_vacuum, is_automatic, sortedrows_before_vacuum, query_id
              FROM sys_vacuum_history WHERE table_name = 'sql_vac_keyed'
            """) == [["Full", "Complete", "40", "f", "40", nil]])
        // FULL of a table with a sort key, which counts as sorted, does only its delete phase.
        #expect(try await Self.rows("""
            SELECT rtrim(status), rows, sortedrows FROM stl_vacuum WHERE table_id = 'sql_vac_keyed'::regclass::oid::integer ORDER BY eventtime, status DESC
            """, as: .admin) == [["Started Delete Only (Sorted >=", "40", "40"], ["Finished", "40", "40"]])
        // DELETE ONLY (TO 80 PERCENT BOOST), SORT ONLY, RECLUSTER and REINDEX.
        _ = try await Self.rows("VACUUM sql_vac_plain")
        try await record("sql_vac_plain", "DELETE", schema: "'public'", threshold: "80", boost: true)
        _ = try await Self.rows("VACUUM sql_vac_keyed")
        try await record("sql_vac_keyed", "Sort")
        try await record("sql_vac_plain", "Recluster")
        try await record("sql_vac_plain", "reindex")
        #expect(try await Self.value("""
            SELECT string_agg(rtrim(status) || ':' || is_recluster, ',' ORDER BY status DESC, is_recluster) FROM stl_vacuum
             WHERE table_id = 'sql_vac_plain'::regclass::oid::integer
            """, as: .admin) == "Started Reindex:0,Started Delete Only:0,Started:1,Finished:0,Finished:0,Finished:1")
        #expect(try await Self.value("""
            SELECT string_agg(rtrim(status), ',' ORDER BY eventtime, status DESC) FROM stl_vacuum WHERE table_id = 'sql_vac_keyed'::regclass::oid::integer
            """, as: .admin) == "Started Delete Only (Sorted >=,Finished,Skipped (sort only)")
        #expect(try await Self.value("""
            SELECT string_agg(table_name || ':' || rtrim(vacuum_type) || ':' || rtrim(status), ',' ORDER BY record_time, table_name, vacuum_type)
              FROM sys_vacuum_history WHERE table_name LIKE 'sql_vac_%'
            """) == "sql_vac_keyed:Full:Complete,sql_vac_plain:Delete:Complete,sql_vac_keyed:Sort:Skipped,sql_vac_plain:Recluster:Complete,sql_vac_plain:Reindex:Complete")
        // SVV_VACUUM_SUMMARY leaves the skipped one out.
        #expect(try await Self.value("SELECT count(*) FROM svv_vacuum_summary WHERE table_name = 'sql_vac_keyed'", as: .admin) == "1")
        // A FULL or DELETE ONLY TO 0 PERCENT never sorts and never reclaims space: the front runs no VACUUM, and the
        // table is skipped.
        try await record("sql_vac_plain", "Full", threshold: "0")
        try await record("sql_vac_plain", "Delete", threshold: "0")
        #expect(try await Self.value("""
            SELECT string_agg(rtrim(status), ',' ORDER BY eventtime) FROM stl_vacuum
             WHERE table_id = 'sql_vac_plain'::regclass::oid::integer AND status LIKE 'Skipped%'
            """, as: .admin) == "Skipped,Skipped (delete only)")
        #expect(try await Self.value("""
            SELECT string_agg(rtrim(vacuum_type) || ':' || rtrim(status), ',' ORDER BY record_time) FROM sys_vacuum_history
             WHERE table_name = 'sql_vac_plain' AND rtrim(status) = 'Skipped'
            """) == "Full:Skipped,Delete:Skipped")
        #expect(try await Self.value("SELECT count(*) FROM svv_vacuum_summary WHERE table_name = 'sql_vac_plain'", as: .admin) == "3")
        // A regular user sees no STL_VACUUM or SVV_VACUUM_SUMMARY rows, nor another user's vacuums, and can't record one.
        #expect(try await Self.rows("SELECT (SELECT count(*) FROM stl_vacuum), (SELECT count(*) FROM svv_vacuum_summary)") == [["0", "0"]])
        #expect(try await Self.value("SELECT count(*) FROM sys_vacuum_history WHERE table_name LIKE 'sql_vac_%'", as: .other) == "0")
        #expect(try await Self.refusal("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, 'sql_vac_plain', 'Full', NULL, false, 1)")?
                    .value("C") == "42501")
        // Errors, and a table the user may not vacuum, which isn't recorded.
        let errors: [(sql: String, code: String)] = [
            ("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, 'sql_vac_none', 'Sort', NULL, false, 1)", "42P01"),
            ("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, 'sql_vac_none', 'Recluster', NULL, false, 1)", "42P01"),
            ("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, 'sql_vac_plain', 'Bogus', NULL, false, 1)", "22023"),
            ("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, 'sql_vac_plain', 'Full', 101, false, 1)", "22023"),
            ("SELECT pg_standin.record_vacuum('sql_vac_nobody', NULL, 'sql_vac_plain', 'Full', NULL, false, 1)", "42704"),
        ]
        for error in errors {
            #expect(try await Self.refusal(error.sql, as: .superuser)?.value("C") == error.code, "\(error.sql)")
        }
        _ = try await Self.rows("CREATE TABLE sql_vac_admin (id integer)", as: .admin)
        try await record("sql_vac_admin", "Full", schema: "'public'")
        #expect(try await Self.value("SELECT count(*) FROM pg_standin.vacuum_log WHERE table_name = 'sql_vac_admin'", as: .superuser) == "0")
        // A SORT ONLY of the whole database, for which the front runs no VACUUM, skips each table the user may vacuum.
        _ = try await Self.rows("SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, NULL, 'sort', NULL, false, \(process))", as: .superuser)
        #expect(try await Self.value("""
            SELECT string_agg(table_name || ':' || n, ',' ORDER BY table_name)
              FROM (SELECT table_name, count(*) AS n FROM pg_standin.vacuum_log
                     WHERE table_name LIKE 'sql_vac_%' AND kind = 'Sort' AND start_status = 'Skipped (sort only)' GROUP BY table_name) s
            """, as: .superuser) == "sql_vac_keyed:2,sql_vac_plain:1")
        // A VACUUM nobody recorded.
        _ = try await Self.rows("""
            CREATE TABLE sql_vac_unrecorded (id integer) WITH (autovacuum_enabled = false);
            INSERT INTO sql_vac_unrecorded VALUES (1)
            """)
        _ = try await Self.rows("VACUUM sql_vac_unrecorded")
        #expect(try await Self.rows("""
            SELECT rtrim(vacuum_type), rtrim(status), query_id, transaction_id FROM sys_vacuum_history WHERE table_name = 'sql_vac_unrecorded'
            """) == [["Full", "Complete", nil, "0"]])
        #expect(try await Self.rows("""
            SELECT (SELECT string_agg(rtrim(status), ',' ORDER BY status DESC) FROM stl_vacuum WHERE table_id = 'sql_vac_unrecorded'::regclass::oid::integer),
                   (SELECT count(*) FROM svv_vacuum_summary WHERE table_name = 'sql_vac_unrecorded')
            """, as: .admin) == [["Started,Finished", "1"]])
        _ = try await Self.rows("DROP TABLE sql_vac_admin", as: .admin)
        _ = try await Self.rows("DROP TABLE sql_vac_keyed, sql_vac_plain, sql_vac_unrecorded")
    }

    @Test("A RECLUSTER is recorded for a table in any schema; a VACUUM that ran records nothing for a table it passed over or can't find")
    func vacuumLookups() async throws {
        let fixture = try Self.fixture()
        let process = try #require(try await Self.value("SELECT pg_backend_pid()"))
        func record(_ table: String, _ kind: String) async throws {
            _ = try await Self.rows("""
                SELECT pg_standin.record_vacuum('\(fixture.user)', NULL, '\(table)', '\(kind)', NULL, false, \(process))
                """, as: .superuser)
        }
        let cleanup = """
            DROP SCHEMA IF EXISTS sql_vl_away CASCADE;
            DELETE FROM pg_standin.vacuum_log WHERE starts_with(table_name, 'sql_vl_')
            """
        do {
            _ = try await Self.rows("""
                CREATE SCHEMA sql_vl_away AUTHORIZATION \(fixture.user);
                CREATE TABLE sql_vl_away.sql_vl_mine (id integer);
                ALTER TABLE sql_vl_away.sql_vl_mine OWNER TO \(fixture.user);
                CREATE TABLE sql_vl_away.sql_vl_theirs (id integer)
                """, as: .superuser)
            // RECLUSTER runs nothing on the server, so the table is looked for in every schema, and recorded as complete
            // when it's recorded.
            try await record("sql_vl_mine", "Recluster")
            #expect(try await Self.rows("""
                SELECT schema_name, kind, status, start_status, end_time >= record_time FROM pg_standin.vacuum_log WHERE table_name = 'sql_vl_mine'
                """, as: .superuser) == [["sql_vl_away", "Recluster", "Complete", "Started", "t"]])
            // A FULL the server ran passed over a table the user may not vacuum outside public and the user's own
            // schema, and one that isn't there would have failed it: neither is recorded, and neither is refused.
            try await record("sql_vl_theirs", "Full")
            try await record("sql_vl_gone", "Full")
            #expect(try await Self.value("SELECT count(*) FROM pg_standin.vacuum_log WHERE table_name IN ('sql_vl_theirs', 'sql_vl_gone')",
                                         as: .superuser) == "0")
            _ = try await Self.rows(cleanup, as: .superuser)
        } catch {
            _ = try? await Self.rows(cleanup, as: .superuser)
            throw error
        }
    }

    // MARK: Unloads and loads

    @Test("SYS_UNLOAD_HISTORY, SYS_UNLOAD_DETAIL, STL_UNLOAD_LOG, SYS_LOAD_DETAIL and STL_LOAD_COMMITS show what the front records")
    func unloadsAndLoads() async throws {
        let fixture = try Self.fixture()
        let (user, admin, database) = (fixture.user, fixture.admin, fixture.database)
        let start = Date(timeIntervalSince1970: 1_764_583_200)
        _ = try await Self.rows("""
            INSERT INTO pg_standin.unload_history VALUES
              (7001, 111, '\(user)', '\(database)', 's3://bucket/unload/a_', 'CSV', 'GZIP', 10, 2, 300, 'completed', '2026-12-01 10:00:00', '2026-12-01 10:00:02', NULL),
              (7003, 111, '\(user)', '\(database)', 's3://bucket/unload/c_', 'parquet', NULL, 5, NULL, NULL, NULL, '2026-12-01 10:05:00', NULL, NULL),
              (7005, 112, '\(admin)', '\(database)', 's3://bucket/unload/e_', 'JSON', 'zstd', 0, 0, 0, 'failed', '2026-12-01 10:06:00', '2026-12-01 10:06:01',
               'S3 access denied');
            INSERT INTO pg_standin.unload_files VALUES
              (7001, 's3://bucket/unload/a_0000_part_00.gz', 6, 180, '2026-12-01 10:00:01', '2026-12-01 10:00:02', 'CSV'),
              (7001, 's3://bucket/unload/a_0001_part_00.gz', 4, 120, '2026-12-01 10:00:01', '2026-12-01 10:00:02', 'CSV'),
              (7003, 's3://bucket/unload/c_0000_part_00.parquet', 5, 77, NULL, NULL, NULL),
              (7004, 's3://bucket/unload/d_0000_part_00', 3, 30, '2026-12-01 10:07:00', '2026-12-01 10:07:01', 'Text');
            INSERT INTO pg_standin.load_history (query_id, session_id, user_name, database_name, table_oid, table_name, data_source, file_format, status,
                                                 loaded_rows, loaded_bytes, source_file_count, error_count, start_time, end_time) VALUES
              (8001, 111, '\(user)', '\(database)', NULL, 'l_target', 's3://bucket/load/', 'CSV', 'success', 9, 900, 2, 1, '2026-12-01 11:00:00', '2026-12-01 11:00:03'),
              (8002, 111, '\(user)', '\(database)', NULL, 'l_target', 's3://bucket/load/one.txt', 'Text', 'success', 4, 40, 1, 0, '2026-12-01 11:01:00',
               '2026-12-01 11:01:01'),
              (8003, 111, '\(user)', '\(database)', NULL, 'l_target', 's3://bucket/load/run/', 'Parquet', 'running', 0, 0, 0, 0, '2026-12-01 11:02:00', NULL);
            INSERT INTO pg_standin.load_files VALUES (8001, 's3://bucket/load/part1.csv', 6, 600), (8001, 's3://bucket/load/part2.csv', 4, 300)
            """, as: .superuser)
        // Two UNLOADs only the query log knows, one of them on the Serverless workgroup.
        let logged = [
            RedshiftStandInQueryRecord(id: 7002, session: 111, user: user, database: database,
                                       text: "UNLOAD ('select 1') TO 's3://bucket/unload/b_' IAM_ROLE default FORMAT AS JSON", deployment: .provisioned,
                                       label: nil, startedAt: start, endedAt: start.addingTimeInterval(1), status: .success, rows: 1, error: nil),
            RedshiftStandInQueryRecord(id: 7004, session: 113, user: user, database: database,
                                       text: "UNLOAD ('select 2') TO 's3://bucket/unload/d_' IAM_ROLE default", deployment: .serverless, label: nil,
                                       startedAt: start.addingTimeInterval(420), endedAt: start.addingTimeInterval(421), status: .success, rows: 3, error: nil),
        ]
        _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL(logged, replace: false), as: .superuser)
        do {
            #expect(try await Self.value("""
                SELECT string_agg(query_id || ':' || status || ':' || file_format || ':' || compression_type || ':' || unloaded_rows || ':' ||
                                  unloaded_files_count || ':' || unloaded_files_size, ',' ORDER BY query_id)
                  FROM sys_unload_history WHERE query_id BETWEEN 7001 AND 7005
                """) == "7001:completed:CSV:GZIP:10:2:300,7002:completed:JSON::1:0:0,7003:running:Parquet::5:1:77,7004:completed:Text::3:1:30")
            #expect(try await Self.rows("""
                SELECT duration, unloaded_location, session_id, transaction_id FROM sys_unload_history WHERE query_id = 7001
                """) == [["2000000", "s3://bucket/unload/a_", "111", "7001"]])
            #expect(try await Self.rows("""
                SELECT query_id, rtrim(file_name), line_count, transfer_size, rtrim(file_format), session_id FROM sys_unload_detail
                 WHERE query_id BETWEEN 7001 AND 7005 ORDER BY query_id, file_name
                """) == [["7001", "s3://bucket/unload/a_0000_part_00.gz", "6", "180", "CSV", "111"],
                         ["7001", "s3://bucket/unload/a_0001_part_00.gz", "4", "120", "CSV", "111"],
                         ["7003", "s3://bucket/unload/c_0000_part_00.parquet", "5", "77", "Parquet", "111"],
                         ["7004", "s3://bucket/unload/d_0000_part_00", "3", "30", "Text", "113"]])
            // STL_UNLOAD_LOG: the provisioned cluster's files, each on slice 0 with its UNLOAD's times.
            #expect(try await Self.rows("""
                SELECT query, slice, pid, start_time, end_time FROM stl_unload_log WHERE query BETWEEN 7001 AND 7005 ORDER BY query, path
                """) == [["7001", "0", "111", "2026-12-01 10:00:00", "2026-12-01 10:00:02"], ["7001", "0", "111", "2026-12-01 10:00:00", "2026-12-01 10:00:02"],
                         ["7003", "0", "111", "2026-12-01 10:05:00", nil]])
            // Another regular user sees none; a superuser sees every UNLOAD, an aborted one with its error.
            #expect(try await Self.rows("""
                SELECT (SELECT count(*) FROM sys_unload_history WHERE query_id BETWEEN 7001 AND 7005),
                       (SELECT count(*) FROM sys_unload_detail WHERE query_id BETWEEN 7001 AND 7005),
                       (SELECT count(*) FROM stl_unload_log WHERE query BETWEEN 7001 AND 7005)
                """, as: .other) == [["0", "0", "0"]])
            #expect(try await Self.rows("""
                SELECT count(*), max(status || '/' || compression_type || '/' || error_message) FILTER (WHERE query_id = 7005)
                  FROM sys_unload_history WHERE query_id BETWEEN 7001 AND 7005
                """, as: .admin) == [["5", "aborted/ZSTD/S3 access denied"]])
            // Loads: each file, or the load as one file; STL_LOAD_COMMITS only the finished loads.
            #expect(try await Self.rows("""
                SELECT query_id, rtrim(file_name), lines_scanned, bytes_scanned FROM sys_load_detail WHERE query_id BETWEEN 8001 AND 8003
                 ORDER BY query_id, file_name
                """) == [["8001", "s3://bucket/load/part1.csv", "6", "600"], ["8001", "s3://bucket/load/part2.csv", "4", "300"],
                         ["8002", "s3://bucket/load/one.txt", "4", "40"], ["8003", "s3://bucket/load/run/", "0", "0"]])
            #expect(try await Self.rows("""
                SELECT query, rtrim(filename), lines_scanned FROM stl_load_commits WHERE query BETWEEN 8001 AND 8003 ORDER BY query, filename
                """) == [["8001", "s3://bucket/load/part1.csv", "6"], ["8001", "s3://bucket/load/part2.csv", "4"], ["8002", "s3://bucket/load/one.txt", "4"]])
        } catch {
            try await Self.removeUnloadsAndLoads()
            throw error
        }
        try await Self.removeUnloadsAndLoads()
    }

    /// Takes away the rows `unloadsAndLoads` gave the front's tables and the query log.
    static func removeUnloadsAndLoads() async throws {
        _ = try await rows("""
            DELETE FROM pg_standin.unload_history WHERE query_id BETWEEN 7001 AND 7005;
            DELETE FROM pg_standin.unload_files WHERE query_id BETWEEN 7001 AND 7005;
            DELETE FROM pg_standin.load_files WHERE query_id BETWEEN 8001 AND 8003;
            DELETE FROM pg_standin.load_history WHERE query_id BETWEEN 8001 AND 8003;
            DELETE FROM pg_standin.query_log WHERE query_id IN (7002, 7004)
            """, as: .superuser)
    }
}
