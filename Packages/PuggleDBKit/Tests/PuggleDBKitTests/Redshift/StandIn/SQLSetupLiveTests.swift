import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The setup SQL on the live run's PostgreSQL server: installed twice into a database of the suite's own (the second
/// time over an earlier setup, which the refresh replaces), then used as a regular user and as a Redshift superuser
/// made for the suite. It runs with or without the run's stand-in, and leaves nothing behind.
@Suite("Live: Redshift stand-in setup SQL", .enabled(if: RedshiftLive.hasBackend), .serialized, .timeLimit(.minutes(6)),
       RedshiftStandInSetupSQLScope())
struct RedshiftStandInSetupSQLLiveTests {
    typealias Fixture = RedshiftStandInSetupSQLFixture
    typealias Role = RedshiftStandInSetupSQLFixture.Role

    static func fixture() throws -> Fixture {
        try #require(Fixture.current, "The suite's database wasn't set up.")
    }

    /// Every row of `sql`'s last result, run as `role`.
    static func rows(_ sql: String, as role: Role = .user) async throws -> [[String?]] {
        try await fixture().link(role).run(sql).last?.rows ?? []
    }

    /// The first value of `sql`'s last result, run as `role`.
    static func value(_ sql: String, as role: Role = .user) async throws -> String? {
        try await rows(sql, as: role).first?.first ?? nil
    }

    /// The column names of `sql`'s last result, run as `role`.
    static func columns(_ sql: String, as role: Role = .user) async throws -> [String] {
        try await fixture().link(role).run(sql).last?.columns ?? []
    }

    /// The error `sql` gets when run as `role`, or nil when it runs.
    static func refusal(_ sql: String, as role: Role = .user) async throws -> RedshiftStandInWireNotice? {
        do {
            _ = try await fixture().link(role).run(sql)
            return nil
        } catch let refusal as RedshiftStandInBackendRefusal {
            return refusal.notice
        }
    }

    // MARK: Install

    @Test("A second install over an earlier setup makes everything again and leaves this setup's fingerprint")
    func installedTwice() async throws {
        let fixture = try Self.fixture()
        #expect(try await Self.value("SELECT obj_description('pg_standin'::regnamespace, 'pg_namespace')", as: .superuser)
                == RedshiftStandInSetupSQL.fingerprint)
        // Every view the setup makes is there, the server's own PG_USER and PG_GROUP among them, made again in place.
        let names = Set(Self.views.map { String($0.dropFirst("pg_catalog.".count)) })
        let made = try await Self.value("""
            SELECT count(*) FROM pg_class WHERE relnamespace = 'pg_catalog'::regnamespace AND relkind = 'v'
               AND relname IN (\(names.sorted().map { "'\($0)'" }.joined(separator: ", ")))
            """, as: .superuser)
        #expect(made == String(names.count))
        // Two installs made the database; the tests below may have installed again since.
        #expect(fixture.installs >= 2)
        // The same setup again changes nothing: its views keep their OIDs.
        let before = try await Self.value("SELECT 'pg_catalog.svv_table_info'::regclass::oid", as: .superuser)
        try await fixture.betweenSetUps { try await fixture.install() }
        #expect(try await Self.value("SELECT 'pg_catalog.svv_table_info'::regclass::oid", as: .superuser) == before)
    }

    /// Each kind of object a part makes, as its count and a digest of every OID with its row version: the views and
    /// routines past the server's own, the SHOW functions' row types and the event triggers.
    static let objectVersions = """
        SELECT (SELECT count(*) || ':' || md5(string_agg(c.oid || '/' || c.xmin, ',' ORDER BY c.oid)) FROM pg_class c
                 WHERE c.relnamespace = 'pg_catalog'::regnamespace AND c.relkind = 'v' AND c.oid >= 16384),
               (SELECT count(*) || ':' || md5(string_agg(p.oid || '/' || p.xmin, ',' ORDER BY p.oid)) FROM pg_proc p
                 WHERE p.pronamespace IN ('pg_catalog'::regnamespace, 'pg_standin'::regnamespace) AND p.oid >= 16384),
               (SELECT count(*) || ':' || md5(string_agg(t.oid || '/' || t.xmin, ',' ORDER BY t.oid)) FROM pg_type t JOIN pg_class c ON c.oid = t.typrelid
                 WHERE t.typnamespace = 'pg_standin'::regnamespace AND c.relkind = 'c'),
               (SELECT count(*) || ':' || md5(string_agg(e.oid || '/' || e.xmin, ',' ORDER BY e.oid)) FROM pg_event_trigger e
                 JOIN pg_proc p ON p.oid = e.evtfoid WHERE p.pronamespace = 'pg_standin'::regnamespace)
        """

    @Test("Installing the same setup again rewrites nothing: every view, routine, SHOW row type and event trigger keeps its OID and row version")
    func sameSetupRewritesNothing() async throws {
        let fixture = try Self.fixture()
        try await fixture.betweenSetUps {
            let before = try await Self.rows(Self.objectVersions, as: .superuser)
            try await fixture.install()
            let after = try await Self.rows(Self.objectVersions, as: .superuser)
            #expect(after == before)
            let counts = (before.first ?? []).map { value in Int(value?.split(separator: ":").first ?? "") ?? 0 }
            #expect(counts.count == 4)
            if counts.count == 4 {
                #expect(counts[0] > 100 && counts[1] > 100, "views and routines: \(counts)")
                #expect(counts[2] == 15, "SHOW row types: \(counts[2])")
                #expect(counts[3] == 2, "event triggers: \(counts[3])")
            }
        }
    }

    @Test("SHOW and DDL in another session keep working while the same setup is installed again")
    func showAndDDLDuringReinstall() async throws {
        let fixture = try Self.fixture()
        let prefix = "sql_reinstall_\(fixture.suffix)_"
        let session = try await fixture.open(.user)
        let installing = RedshiftStandInLocked(true)
        do {
            let rounds = try await fixture.betweenSetUps {
                try await withThrowingTaskGroup(of: Int.self) { group in
                    group.addTask {
                        defer { installing.withLock { $0 = false } }
                        for _ in 0..<3 {
                            try await fixture.install()
                        }
                        return 0
                    }
                    group.addTask {
                        // At least 20 rounds, and on until the installs are done, within 400. A table made meanwhile
                        // gets its attributes from the ddl_command_end trigger.
                        var round = 0
                        while round < 400 && (round < 20 || installing.withLock({ $0 })) {
                            let table = prefix + String(round)
                            let results = try await session.run("""
                                SELECT count(*) FROM pg_standin.show_tables(NULL, 'public', NULL, NULL);
                                SELECT count(*) FROM pg_standin.show_grants_for('user', '\(fixture.user)', NULL, NULL);
                                CREATE TABLE \(table) (id integer, note varchar(10));
                                SELECT count(*) FROM pg_standin.show_columns(NULL, 'public', '\(table)', NULL, NULL);
                                SELECT count(*) FROM pg_standin.table_attributes WHERE reloid = '\(table)'::regclass
                                """, timeout: 30)
                            #expect(results.last?.rows == [["1"]], "\(table) has its attributes")
                            _ = try await session.run("DROP TABLE \(table)", timeout: 30)
                            round += 1
                        }
                        return round
                    }
                    var rounds = 0
                    for try await count in group {
                        rounds += count
                    }
                    return rounds
                }
            }
            #expect(rounds >= 20)
            await session.close()
        } catch {
            await session.close()
            _ = try? await Self.rows("""
                DO $d$
                DECLARE
                    left_over record;
                BEGIN
                    FOR left_over IN SELECT c.oid::regclass AS name FROM pg_class c WHERE c.relkind = 'r' AND starts_with(c.relname, '\(prefix)') LOOP
                        EXECUTE 'DROP TABLE ' || left_over.name;
                    END LOOP;
                END
                $d$
                """, as: .superuser)
            throw error
        }
    }

    // MARK: Types, casts, operators, collation

    @Test("Redshift's types are base types in pg_catalog, with their casts and operators")
    func types() async throws {
        #expect(try await Self.rows("""
            SELECT typname FROM pg_type WHERE typnamespace = 'pg_catalog'::regnamespace AND typtype = 'b'
               AND typname IN ('super', 'varbyte', 'geometry', 'geography', 'geometryhex', 'hllsketch') ORDER BY 1
            """).map { $0.first ?? nil } == ["geography", "geometry", "geometryhex", "hllsketch", "super", "varbyte"])
        #expect(try await Self.rows(#"SELECT '{"a":1}'::super, 5::super, 'x'::varchar::super, pg_typeof(json_parse('[1]'))"#)
                == [[#"{"a":1}"#, "5", #""x""#, "super"]])
        #expect(try await Self.rows("""
            SELECT pg_standin.varbyte_from_text('abc'), 'abc'::text::varbyte, 'abcdef'::varchar::varbyte(2), from_hex('61') || from_hex('62'),
                   from_hex('ab') < from_hex('b0'), json_parse('1') = json_parse('1'), json_parse('[1]') = json_parse('[2]')
            """) == [["616263", "616263", "6162", "6162", "t", "t", "f"]])
        #expect(try await Self.rows("SELECT 'ABC' = 'abc' COLLATE case_insensitive, 'ABC' = 'abc'") == [["t", "f"]])
    }

    // MARK: Event triggers and table attributes

    @Test("A new table gets its default attributes, dropped with it; an interleaved sort key reads -1, 2, -3")
    func tableAttributes() async throws {
        do {
            _ = try await Self.rows("CREATE TABLE sql_live_attributes (a int, b varchar(10), c date)")
            let table = try #require(try await Self.value("SELECT 'sql_live_attributes'::regclass::oid"))
            #expect(try await Self.rows("SELECT diststyle, sortkey_style, backup, encode_auto FROM pg_standin.table_attributes WHERE reloid = \(table)")
                    == [["AUTO", "AUTO", "t", "t"]])
            // PG_TABLE_DEF's encoding is CHAR(32); a sort key column with ENCODE AUTO is RAW, which it shows as none.
            #expect(try await Self.rows("""
                SELECT "column", rtrim(encoding), sortkey FROM pg_table_def WHERE tablename = 'sql_live_attributes' ORDER BY 1
                """) == [["a", "az64", "0"], ["b", "lzo", "0"], ["c", "az64", "0"]])
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_live_attributes', '{"sortkey_style":"INTERLEAVED","sortkey":["a","b","c"]}', false)"#)
            #expect(try await Self.rows("SELECT \"column\", sortkey, rtrim(encoding) FROM pg_table_def WHERE tablename = 'sql_live_attributes' ORDER BY 1")
                    == [["a", "-1", "none"], ["b", "2", "none"], ["c", "-3", "none"]])
            _ = try await Self.rows(#"SELECT pg_standin.set_table_layout('sql_live_attributes', '{"sortkey":["c","a"],"distkey":"b"}', true)"#)
            #expect(try await Self.rows("""
                SELECT "column", sortkey, distkey, rtrim(encoding) FROM pg_table_def WHERE tablename = 'sql_live_attributes' ORDER BY 1
                """) == [["a", "2", "f", "none"], ["b", "0", "t", "lzo"], ["c", "1", "f", "none"]])
            #expect(try await Self.rows("SELECT diststyle, distkey, sortkey_style, altered_at IS NOT NULL FROM pg_standin.table_attributes WHERE reloid = \(table)")
                    == [["KEY", "2", "COMPOUND", "t"]])
            let other = try #require(try await Self.refusal(#"SELECT pg_standin.set_table_layout('sql_live_attributes', '{"distkey":"nope"}', true)"#))
            #expect(other.value("C") == "42703")
            _ = try await Self.rows("DROP TABLE sql_live_attributes")
            #expect(try await Self.value("SELECT count(*) FROM pg_standin.table_attributes WHERE reloid = \(table)") == "0")
        } catch {
            _ = try? await Self.rows("DROP TABLE IF EXISTS sql_live_attributes")
            throw error
        }
    }

    // MARK: Storage

    @Test("SVV_TABLE_INFO and STV_TBL_PERM count deleted rows from the DELETE's commit until VACUUM, for superusers only",
          arguments: ["sql_live_rows", "sql_live_keyed_rows"])
    func deletedRowsCount(table: String) async throws {
        // Rows wide enough to fill their pages, so a scan prunes the deleted ones; one table with a primary key's index.
        let key = table == "sql_live_keyed_rows" ? " PRIMARY KEY" : ""
        _ = try await Self.rows("""
            CREATE TABLE \(table) (id int\(key), note varchar(200));
            INSERT INTO \(table) SELECT g, repeat('x', 150) FROM generate_series(1, 200) AS g
            """)
        _ = try await Self.rows("DELETE FROM \(table) WHERE id <= 50", as: .admin)
        let info = "SELECT tbl_rows, estimated_visible_rows FROM svv_table_info WHERE \"table\" = '\(table)'"
        let perm = "SELECT rows FROM stv_tbl_perm WHERE rtrim(name) = '\(table)'"
        // At once, without waiting for the backend's statistics.
        #expect(try await Self.rows(info, as: .admin) == [["200", "150"]])
        #expect(try await Self.rows(perm, as: .admin) == [["200"]])
        // After a scan, which prunes the deleted rows' space but not their line pointers.
        #expect(try await Self.value("SELECT count(*) FROM \(table)") == "150")
        #expect(try await Self.rows(info, as: .admin) == [["200", "150"]])
        _ = try await Self.rows("VACUUM \(table)", as: .admin)
        #expect(try await Self.rows(info, as: .admin) == [["150", "150"]])
        #expect(try await Self.rows(perm, as: .admin) == [["150"]])
        // SVV_TABLE_INFO is visible to superusers only; a regular user's count of another's table is withheld.
        #expect(try await Self.rows(info).isEmpty)
        #expect(try await Self.value("SELECT pg_standin.sys_row_versions('\(table)'::regclass)", as: .other) == nil)
        #expect(try await Self.refusal("SELECT pg_standin.get_raw_page('\(table)', 0)")?.value("C") == "42501")
        _ = try await Self.rows("DROP TABLE \(table)")
    }

    // MARK: Settings

    @Test("Role and database settings are kept for the cluster, read by everyone and written only by the superuser")
    func settings() async throws {
        let fixture = try Self.fixture()
        _ = try await Self.rows("""
            SELECT pg_standin.set_role_setting('\(fixture.user)', 'session_timeout', '600'),
                   pg_standin.set_role_setting('\(fixture.user)', 'syslog_access', 'unrestricted')
            """, as: .superuser)
        #expect(try await Self.rows("SELECT session_timeout, syslog_access, is_superuser FROM pg_standin.user_settings('\(fixture.user)')")
                == [["600", "unrestricted", "f"]])
        #expect(try await Self.rows("SELECT * FROM pg_standin.user_settings('nobody_at_all')").isEmpty)
        _ = try await Self.rows("""
            SELECT pg_standin.set_role_setting('\(fixture.user)', 'session_timeout', NULL),
                   pg_standin.set_role_setting('\(fixture.user)', 'syslog_access', NULL),
                   pg_standin.set_database_setting('\(fixture.database)', 'collation', 'case_insensitive')
            """, as: .superuser)
        #expect(try await Self.rows("SELECT session_timeout, syslog_access FROM pg_standin.user_settings('\(fixture.user)')") == [[nil, "restricted"]])
        let database = "(SELECT oid FROM pg_database WHERE datname = '\(fixture.database)')"
        #expect(try await Self.value("SELECT pg_standin.database_setting(\(database), 'collation')") == "case_insensitive")
        _ = try await Self.rows("SELECT pg_standin.set_database_setting('\(fixture.database)', 'collation', NULL)", as: .superuser)
        #expect(try await Self.value("SELECT pg_standin.database_setting(\(database), 'collation')") == nil)
        let refused = try #require(try await Self.refusal("SELECT pg_standin.set_role_setting('\(fixture.user)', 'syslog_access', 'unrestricted')"))
        #expect(refused.value("C") == "42501")
        #expect(try await Self.value("SELECT pg_standin.cluster_setting('build')") == "1.0.12103")
    }

    // MARK: The query log

    @Test("The query log takes the front's records, and a regular user sees only their own")
    func queryLog() async throws {
        let fixture = try Self.fixture()
        let start = Date(timeIntervalSince1970: 1_765_090_000)
        let records = [
            RedshiftStandInQueryRecord(id: 1001, session: 11, user: fixture.user, database: fixture.database, text: "select 'it''s'\n-- done",
                                       deployment: .provisioned, label: "nightly", startedAt: start, endedAt: start.addingTimeInterval(1.5),
                                       status: .success, rows: 1, error: nil),
            RedshiftStandInQueryRecord(id: 1002, session: 12, user: fixture.admin, database: fixture.database, text: "select pg_sleep(60)",
                                       deployment: .provisioned, label: nil, startedAt: start, endedAt: nil, status: .running, rows: nil, error: nil),
            RedshiftStandInQueryRecord(id: 1003, session: 11, user: fixture.user, database: fixture.database, text: "select 1",
                                       deployment: .provisioned, label: nil, queryType: "UTILITY", startedAt: start,
                                       endedAt: start.addingTimeInterval(2), status: .success, rows: 1, error: nil),
        ]
        _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL(records, replace: true), as: .superuser)
        // The kind the front gives wins over the one the text reads as.
        #expect(try await Self.rows("SELECT query_id, query_label, status, query_text, query_type FROM sys_query_history ORDER BY 1").map { row in
            row.map { $0?.trimmingCharacters(in: .whitespaces) }
        } == [["1001", "nightly", "success", "select 'it''s'\\n-- done", "SELECT"], ["1003", "default", "success", "select 1", "UTILITY"]])
        #expect(try await Self.value("SELECT count(*) FROM sys_query_history", as: .admin) == "3")
        #expect(try await Self.value("SELECT status FROM sys_query_history WHERE query_id = 1002", as: .admin)?.trimmingCharacters(in: .whitespaces)
                == "running")
        // A later push updates its rows; a first push into a database replaces what an earlier run left.
        var done = records[1]
        done.status = .canceled
        done.endedAt = start.addingTimeInterval(3)
        _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([done], replace: false), as: .superuser)
        #expect(try await Self.value("SELECT status FROM sys_query_history WHERE query_id = 1002", as: .admin)?.trimmingCharacters(in: .whitespaces)
                == "canceled")
        _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([done], replace: true), as: .superuser)
        #expect(try await Self.value("SELECT count(*) FROM pg_standin.query_log", as: .superuser) == "1")
        #expect(try await Self.refusal("SELECT pg_standin.put_queries('[]', true)")?.value("C") == "42501")
        _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
    }

    @Test("A superuser's queries in the superuser query group run in the superuser queue, service class 5, in every WLM view; others in the default queue")
    func superuserQueue() async throws {
        let fixture = try Self.fixture()
        let start = Date(timeIntervalSince1970: 1_765_090_000)
        func record(_ id: Int64, _ user: String, _ label: String?, running: Bool = false) -> RedshiftStandInQueryRecord {
            RedshiftStandInQueryRecord(id: id, session: 21, user: user, database: fixture.database, text: "select \(id)", deployment: .provisioned,
                                       label: label, startedAt: start, endedAt: running ? nil : start.addingTimeInterval(1),
                                       status: running ? .running : .success, rows: running ? nil : 1, error: nil)
        }
        let records = [record(3001, fixture.admin, "superuser"), record(3002, fixture.admin, "superuser", running: true),
                       record(3003, fixture.user, "superuser"), record(3004, fixture.admin, "Superuser"), record(3005, fixture.admin, nil)]
        do {
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL(records, replace: true), as: .superuser)
            let superuserQueue = ["5", "Service class for super user"], defaultQueue = ["100", "Default queue"]
            #expect(try await Self.rows("""
                SELECT service_class_id, rtrim(service_class_name) FROM sys_query_history WHERE query_id BETWEEN 3001 AND 3005 ORDER BY query_id
                """, as: .admin) == [superuserQueue, superuserQueue, defaultQueue, defaultQueue, defaultQueue])
            #expect(try await Self.rows("""
                SELECT query, service_class, rtrim(service_class_name) FROM stl_wlm_query WHERE query BETWEEN 3001 AND 3005 ORDER BY query
                """, as: .admin) == [["3001"] + superuserQueue, ["3003"] + defaultQueue, ["3004"] + defaultQueue, ["3005"] + defaultQueue])
            #expect(try await Self.rows("SELECT query, service_class FROM stv_wlm_query_state", as: .admin) == [["3002", "5"]])
            #expect(try await Self.rows("""
                SELECT service_class, num_executing_queries, num_serviced_queries, num_executed_queries FROM stv_wlm_service_class_state ORDER BY 1
                """, as: .admin) == [["5", "1", "2", "1"], ["14", "0", "0", "0"], ["100", "0", "3", "3"]])
            #expect(try await Self.rows("""
                SELECT service_class, rtrim(name) FROM stv_wlm_service_class_config ORDER BY 1
                """, as: .admin) == [superuserQueue, ["14", "Short query queue"], defaultQueue])
            // A query keeps the queue it was given when the front writes it again, and one the log takes again later
            // is given its queue again.
            _ = try await Self.rows("ALTER ROLE \(fixture.admin) NOSUPERUSER", as: .superuser)
            var done = records[1]
            done.status = .success
            done.endedAt = start.addingTimeInterval(3)
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([done], replace: false), as: .superuser)
            #expect(try await Self.value("SELECT service_class FROM pg_standin.query_log WHERE query_id = 3002", as: .superuser) == "5")
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([done], replace: true), as: .superuser)
            #expect(try await Self.value("SELECT service_class FROM pg_standin.query_log WHERE query_id = 3002", as: .superuser) == "100")
            _ = try await Self.rows("ALTER ROLE \(fixture.admin) SUPERUSER", as: .superuser)
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
        } catch {
            _ = try? await Self.rows("ALTER ROLE \(fixture.admin) SUPERUSER", as: .superuser)
            _ = try? await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
            throw error
        }
    }

    @Test("STL_WLM_QUERY joined with STL_QUERY answers within two seconds over 3,000 logged statements")
    func queryLogViewsScale() async throws {
        let fixture = try Self.fixture()
        let start = Date(timeIntervalSince1970: 1_765_090_000)
        // 3,000 statements of every kind, some over two lines with a backslash, a seventh in the superuser query group.
        let records = (0..<3000).map { n -> RedshiftStandInQueryRecord in
            let text = switch n % 5 {
            case 0: "select \(n) from sql_scale"
            case 1: "insert into sql_scale values (\(n))"
            case 2: "create table sql_scale_\(n) (id int)"
            case 3: "set query_group to 'g\(n)'"
            default: "select 'line \(n)'\n-- a comment with a backslash \\"
            }
            return RedshiftStandInQueryRecord(id: 50_000 + Int64(n), session: 31, user: n % 2 == 0 ? fixture.user : fixture.admin,
                                              database: fixture.database, text: text, deployment: .provisioned,
                                              label: n % 7 == 0 ? "superuser" : nil, startedAt: start.addingTimeInterval(Double(n)),
                                              endedAt: start.addingTimeInterval(Double(n) + 0.5), status: .success, rows: 1, error: nil)
        }
        do {
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL(records, replace: true), as: .superuser)
            // The fastest of three, so a busy machine's pauses don't count. Read through the setup's functions for every
            // row, on a log the planner had no statistics for, this join ran past a minute here; it takes milliseconds.
            var fastest = Duration.seconds(3600)
            for _ in 0..<3 {
                var answer: [[String?]] = []
                let elapsed = try await ContinuousClock().measure {
                    answer = try await Self.rows("""
                        SELECT w.query, w.service_class, trim(w.service_class_name) FROM stl_wlm_query w JOIN stl_query q ON q.query = w.query
                         WHERE trim(q.querytxt) = 'select 1505 from sql_scale'
                        """, as: .admin)
                }
                #expect(answer == [["51505", "5", "Service class for super user"]])
                fastest = min(fastest, elapsed)
            }
            #expect(fastest < .seconds(2), "the join took \(fastest)")
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
        } catch {
            _ = try? await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
            throw error
        }
    }

    @Test("The query log keeps what the setup's functions read from each row's text, and a different setup works it out again for the rows already logged")
    func queryLogTextColumns() async throws {
        let fixture = try Self.fixture()
        let start = Date(timeIntervalSince1970: 1_765_090_000)
        let texts = ["select 'it''s'\n-- done \\", "create table sql_tc_t (id int)", "set query_group to 'x'", "unload ('select 1') to 's3://b/p'",
                     "create table sql_tc_c as select 1", "grant select on sql_tc_t to public"]
        let records = texts.enumerated().map { n, text in
            RedshiftStandInQueryRecord(id: 60_000 + Int64(n), session: 41, user: fixture.user, database: fixture.database, text: text,
                                       deployment: .provisioned, label: nil, startedAt: start, endedAt: start.addingTimeInterval(1),
                                       status: .success, rows: 0, error: nil)
        }
        let mismatches = """
            SELECT count(*) FROM pg_standin.query_log
             WHERE (statement_kind, logged_text, text_query_type)
                   IS DISTINCT FROM (pg_standin.sys_statement_kind(query_text), pg_standin.sys_logged_text(query_text), pg_standin.query_type(query_text))
            """
        do {
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL(records, replace: true), as: .superuser)
            #expect(try await Self.value(mismatches, as: .superuser) == "0")
            #expect(try await Self.rows("SELECT statement_kind, text_query_type FROM pg_standin.query_log ORDER BY query_id", as: .superuser)
                    == [["QUERY", "SELECT"], ["DDL", "DDL"], ["UTILITY", "UTILITY"], ["QUERY", "UNLOAD"], ["QUERY", "CTAS"], ["UTILITY", "DDL"]])
            // Rows an earlier setup logged, without the columns or with other answers, get them when a different setup
            // installs; the views read them.
            _ = try await Self.rows("""
                UPDATE pg_standin.query_log SET statement_kind = NULL, logged_text = NULL, text_query_type = NULL WHERE query_id IN (60000, 60001);
                UPDATE pg_standin.query_log SET statement_kind = 'DDL', logged_text = 'other' WHERE query_id = 60002
                """, as: .superuser)
            #expect(try await Self.value(mismatches, as: .superuser) == "3")
            try await fixture.betweenSetUps {
                try await fixture.backend.withLink(to: fixture.database) { link in
                    _ = try await link.run("COMMENT ON SCHEMA pg_standin IS 'an earlier setup'")
                }
                try await fixture.install()
            }
            #expect(try await Self.value(mismatches, as: .superuser) == "0")
            #expect(try await Self.rows("SELECT trim(querytxt) FROM stl_query WHERE query = 60000") == [["select 'it''s'\\n-- done \\\\"]])
            #expect(try await Self.rows("SELECT trim(type), count(*) FROM svl_statementtext WHERE xid BETWEEN 60000 AND 60005 GROUP BY 1 ORDER BY 1")
                    == [["DDL", "1"], ["QUERY", "3"], ["UTILITY", "2"]])
            _ = try await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
        } catch {
            _ = try? await Self.rows(RedshiftStandInSetupSQL.queryLogSQL([], replace: true), as: .superuser)
            throw error
        }
    }

    // MARK: Refusals and CANCEL

    @Test("A refusal raises the error with its detail and hint, in the backend", arguments: [
        (nil, nil), ("the detail", nil), (nil, "the hint"), ("the detail", "the hint"),
    ] as [(String?, String?)])
    func refuse(detail: String?, hint: String?) async throws {
        let refusal = RedshiftStandInRefusal(code: "0A000", message: "The local Redshift stand-in doesn't support this.", detail: detail, hint: hint,
                                             notices: [RedshiftStandInNotice(message: "first"), RedshiftStandInNotice(message: "second")],
                                             rule: "test", logText: "")
        let notice = try #require(try await Self.refusal(refusal.backendSQL))
        #expect(notice.value("C") == "0A000")
        #expect(notice.value("M") == "The local Redshift stand-in doesn't support this.")
        #expect(notice.value("D") == detail)
        #expect(notice.value("H") == hint)
    }

    @Test("CANCEL stops a running statement of the user's own; others' need the CANCEL privilege; the stand-in's own are hidden")
    func cancel() async throws {
        let fixture = try Self.fixture()
        let sleeper = try await fixture.open(.user)
        let target = try #require(try await sleeper.value("SELECT pg_backend_pid()"))
        let sleeping = Task { () -> String? in
            do {
                _ = try await sleeper.run("SELECT pg_sleep(30)", timeout: 40)
                return nil
            } catch let refusal as RedshiftStandInBackendRefusal {
                return refusal.notice.value("C")
            }
        }
        // Wait until the statement runs, then cancel it from another session of the same user.
        for _ in 0..<50 {
            if try await Self.value("SELECT state FROM pg_stat_activity WHERE pid = \(target)", as: .superuser) == "active" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let other = try #require(try await Self.refusal("CALL pg_standin.cancel(\(target))", as: .other))
        #expect(other.value("C") == "42501")
        #expect(other.value("M") == "must be superuser to signal other server processes")
        #expect(try await Self.refusal("CALL pg_standin.cancel(\(target))") == nil)
        #expect(try await sleeping.value == "57014")
        await sleeper.close()
        let missing = try #require(try await Self.refusal("CALL pg_standin.cancel(1)"))
        #expect(missing.value("C") == "XX000")
        #expect(missing.value("M") == "Session 1 does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details.")
        let own = try await fixture.link(.superuser).processID
        #expect(try await Self.refusal("CALL pg_standin.cancel(\(own))", as: .admin)?.value("C") == "XX000")
    }

    // MARK: Seeds

    @Test("Seeded groups, roles and identity providers are made once, with the members that exist")
    func seeds() async throws {
        let fixture = try Self.fixture()
        for _ in 0..<2 {
            _ = try await Self.rows("""
                SELECT pg_standin.seed_principal('\(fixture.group)', 'group', ARRAY['\(fixture.user)', 'nobody_\(fixture.suffix)']),
                       pg_standin.seed_principal('\(fixture.role)', 'role', ARRAY[]::text[]),
                       pg_standin.seed_identity_provider('{"enabled":true,"name":"\(fixture.provider)","namespace":"sqlns","params":null,"type":"azure"}')
                """, as: .superuser)
        }
        #expect(try await Self.rows("""
            SELECT groname, array_length(grolist, 1), grolist[1] = (SELECT usesysid FROM pg_user WHERE usename = '\(fixture.user)')
              FROM pg_group WHERE groname = '\(fixture.group)'
            """) == [[fixture.group, "1", "t"]])
        #expect(try await Self.rows("SELECT role_name, role_owner FROM svv_roles WHERE role_name IN ('\(fixture.group)', '\(fixture.role)')")
                == [[fixture.role, "rdsdb"]])
        #expect(try await Self.rows("SELECT name, type, namespc, enabled FROM svv_identity_providers WHERE name = '\(fixture.provider)'", as: .admin)
                == [[fixture.provider, "azure", "sqlns", "t"]])
        #expect(try await Self.rows("SELECT name FROM svv_identity_providers").isEmpty)
    }

    // MARK: SHOW and settings

    @Test("SHOW's parameters read the session's values; SHOW ALL lists them; server_version is for superusers")
    func showSettings() async throws {
        let all = try await Self.rows("SELECT name, setting FROM pg_standin.show_all()")
        #expect(all.count == 27)
        for row in all {
            let name = try #require(row.first ?? nil)
            #expect(try await Self.value("SELECT pg_standin.show_setting('\(name)')") == row[1], "\(name)")
        }
        #expect(try await Self.value("SELECT pg_standin.show_setting('query_group')") == "unset")
        _ = try await Self.rows("SET pg_standin.query_group = 'nightly'")
        #expect(try await Self.value("SELECT pg_standin.show_setting('QUERY_GROUP')") == "nightly")
        _ = try await Self.rows("RESET pg_standin.query_group")
        #expect(try await Self.value("SELECT pg_standin.show_setting('datestyle')") == "ISO, MDY")
        #expect(try await Self.value("SELECT pg_standin.show_setting('search_path')") == "$user, public")
        let unknown = try #require(try await Self.refusal("SELECT pg_standin.show_setting('work_mem')"))
        #expect(unknown.value("C") == "42704")
        #expect(unknown.value("M") == "unrecognized configuration parameter \"work_mem\"")
        let version = try #require(try await Self.refusal("SELECT pg_standin.current_setting('server_version')"))
        #expect(version.value("C") == "42501")
        #expect(version.value("M") == "must be superuser to examine \"server_version\"")
        #expect(try await Self.value("SELECT pg_standin.current_setting('server_version')", as: .admin) == "8.0.2")
        #expect(try await Self.value("SELECT pg_standin.current_setting('wlm_query_slot_count')") == "1")
        #expect(try await Self.value("SELECT pg_standin.current_setting('TimeZone')") == "UTC")
        #expect(try await Self.value("SELECT pg_standin.version()")
                == "PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift 1.0.12103")
    }

    // MARK: Every view and SHOW function

    /// The views the setup makes in pg_catalog.
    static let views: [String] = RedshiftStandInSetupSQL.parts.flatMap { RedshiftStandInSetupSQLTests.statements($0.sql) }
        .compactMap(RedshiftStandInSetupSQLTests.madeObject).filter { $0.hasPrefix("view pg_catalog.") }.map { String($0.dropFirst("view ".count)) }

    @Test("Every catalog and system view selects, for a regular user and for a superuser", arguments: [Role.user, .admin])
    func everyViewSelects(role: Role) async throws {
        _ = try await Self.rows("CREATE TABLE IF NOT EXISTS sql_live_views (id int PRIMARY KEY, note varchar(20))", as: .user)
        let views = Self.views
        #expect(views.count > 100)
        for view in views {
            let refusal = try await Self.refusal("SELECT * FROM \(view) LIMIT 5", as: role)
            #expect(refusal == nil, "\(view): \(refusal?.value("M") ?? "")")
        }
    }

    @Test("Every SHOW function answers, for a regular user and for a superuser", arguments: [Role.user, .admin])
    func everyShowFunctionAnswers(role: Role) async throws {
        let fixture = try Self.fixture()
        _ = try await Self.rows("""
            CREATE TABLE IF NOT EXISTS sql_live_show (id int PRIMARY KEY, parent int REFERENCES sql_live_show (id), note varchar(20));
            CREATE OR REPLACE VIEW sql_live_show_view AS SELECT id FROM sql_live_show;
            CREATE OR REPLACE FUNCTION sql_live_add(a integer, b integer) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT a + b';
            CREATE OR REPLACE PROCEDURE sql_live_touch(n integer) LANGUAGE plpgsql AS 'BEGIN PERFORM n; END';
            GRANT SELECT ON sql_live_show TO \(fixture.admin);
            """, as: .user)
        let calls = [
            "SELECT * FROM pg_standin.show_databases(NULL, NULL)",
            "SELECT * FROM pg_standin.show_schemas(NULL, NULL, NULL)",
            "SELECT * FROM pg_standin.show_tables(NULL, 'public', NULL, NULL)",
            "SELECT * FROM pg_standin.show_columns(NULL, 'public', 'sql_live_show', NULL, NULL)",
            "SELECT * FROM pg_standin.show_primary_keys(NULL, 'public', 'sql_live_show', NULL)",
            "SELECT * FROM pg_standin.show_foreign_keys(NULL, 'public', 'sql_live_show', false, NULL)",
            "SELECT * FROM pg_standin.show_foreign_keys(NULL, 'public', 'sql_live_show', true, NULL)",
            "SELECT * FROM pg_standin.show_functions(NULL, 'public', NULL, NULL)",
            "SELECT * FROM pg_standin.show_procedures(NULL, 'public', NULL, NULL)",
            "SELECT * FROM pg_standin.show_parameters('FUNCTION', NULL, 'public', 'sql_live_add', 'integer, integer', NULL, NULL)",
            "SELECT * FROM pg_standin.show_parameters('PROCEDURE', NULL, 'public', 'sql_live_touch', 'integer', NULL, NULL)",
            "SELECT * FROM pg_standin.show_datashares(NULL, NULL)",
            "SELECT * FROM pg_standin.show_table(NULL, 'public', 'sql_live_show')",
            "SELECT * FROM pg_standin.show_view(NULL, 'public', 'sql_live_show_view')",
            "SELECT * FROM pg_standin.show_procedure(NULL, 'public', 'sql_live_touch', NULL)",
            "SELECT * FROM pg_standin.show_grants_on_database('\(fixture.database)', NULL, NULL, NULL)",
            "SELECT * FROM pg_standin.show_grants_on_object('SCHEMA', NULL, 'public', NULL, NULL, NULL, NULL, NULL)",
            "SELECT * FROM pg_standin.show_grants_on_object('TABLE', NULL, 'public', 'sql_live_show', NULL, NULL, NULL, NULL)",
            "SELECT * FROM pg_standin.show_grants_on_object('FUNCTION', NULL, 'public', 'sql_live_add', 'integer, integer', NULL, NULL, NULL)",
            "SELECT * FROM pg_standin.show_grants_for('user', '\(role == .admin ? fixture.admin : fixture.user)', NULL, NULL)",
            "SELECT * FROM pg_standin.show_column_grants(NULL, 'public', 'sql_live_show', NULL, NULL, NULL)",
        ]
        for call in calls {
            let refusal = try await Self.refusal(call, as: role)
            #expect(refusal == nil, "\(call): \(refusal?.value("M") ?? "")")
        }
        #expect(try await Self.rows("SELECT column_name, ordinal_position FROM pg_standin.show_columns(NULL, 'public', 'sql_live_show', NULL, NULL)",
                                    as: role) == [["id", "1"], ["parent", "2"], ["note", "3"]])
        #expect(try await Self.rows("SELECT column_name, key_seq FROM pg_standin.show_primary_keys(NULL, 'public', 'sql_live_show', NULL)", as: role)
                == [["id", "1"]])
        #expect(try await Self.rows("""
            SELECT pk_table_name, pk_column_name, fk_column_name, fk_name FROM pg_standin.show_foreign_keys(NULL, 'public', 'sql_live_show', false, NULL)
            """, as: role) == [["sql_live_show", "id", "parent", "sql_live_show_parent_fkey"]])
        // What the owner holds by owning isn't a grant; a regular user sees only grants to them, to PUBLIC and to their
        // groups and roles, a superuser every grant.
        #expect(try await Self.rows("""
            SELECT privilege_type, identity_name FROM pg_standin.show_grants_on_object('TABLE', NULL, 'public', 'sql_live_show', NULL, NULL, NULL, NULL)
            """, as: role) == (role == .admin ? [["SELECT", fixture.admin]] : []))
        #expect(try await Self.rows("""
            SELECT privilege_type, identity_type FROM pg_standin.show_grants_on_object('SCHEMA', NULL, 'public', NULL, NULL, NULL, NULL, NULL)
            """, as: role) == [["USAGE", "public"], ["CREATE", "public"]])
        #expect(try await Self.refusal("SELECT * FROM pg_standin.desc_datashare('no_such_share', NULL, NULL)", as: role)?.value("C") == "42704")
        #expect(try await Self.refusal("SELECT * FROM pg_standin.show_tables('elsewhere', 'public', NULL, NULL)", as: role)?.value("C") == "3D000")
        #expect(try await Self.refusal("SELECT * FROM pg_standin.show_tables(NULL, 'public', NULL, 10001)", as: role)?.value("C") == "22023")
    }

    // MARK: Catalog views

    @Test("PG_PROC_INFO gives a stored procedure's IN and INOUT argument types in proargtypes, in order, and every argument in proallargtypes")
    func procedureArguments() async throws {
        _ = try await Self.rows("""
            CREATE PROCEDURE sql_proc_args(a integer, INOUT b varchar(10), OUT c date, d boolean) LANGUAGE plpgsql AS $p$ BEGIN c := current_date; END $p$;
            CREATE PROCEDURE sql_proc_in(a integer, b text) LANGUAGE plpgsql AS $p$ BEGIN END $p$;
            CREATE FUNCTION sql_func_args(a integer, OUT b text) LANGUAGE sql AS $p$ SELECT a::text $p$
            """)
        do {
            // PostgreSQL 17's own pg_proc already leaves a procedure's OUT arguments out of its call signature.
            #expect(try await Self.rows("SELECT pronargs, oidvectortypes(proargtypes) FROM pg_proc WHERE proname = 'sql_proc_args'")
                    == [["3", "integer, character varying, boolean"]])
            #expect(try await Self.rows("""
                SELECT proname, pronargs, oidvectortypes(proargtypes), proallargtypes::regtype[]::text, proargmodes::text, proargnames::text
                  FROM pg_proc_info WHERE proname IN ('sql_proc_args', 'sql_proc_in', 'sql_func_args') ORDER BY 1
                """) == [["sql_func_args", "1", "integer", "{integer,text}", "{i,o}", "{a,b}"],
                         ["sql_proc_args", "3", "integer, character varying, boolean", #"{integer,"character varying",date,boolean}"#, "{i,b,o,i}",
                          "{a,b,c,d}"],
                         ["sql_proc_in", "2", "integer, text", nil, nil, "{a,b}"]])
            _ = try await Self.rows("DROP PROCEDURE sql_proc_args; DROP PROCEDURE sql_proc_in; DROP FUNCTION sql_func_args")
        } catch {
            _ = try? await Self.rows("DROP PROCEDURE IF EXISTS sql_proc_args; DROP PROCEDURE IF EXISTS sql_proc_in; DROP FUNCTION IF EXISTS sql_func_args")
            throw error
        }
    }

    // MARK: Functions

    @Test("AVG gives BIGINT for integers, the argument's scale for decimals and DOUBLE PRECISION for floats")
    func average() async throws {
        #expect(try await Self.rows("""
            SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1::int), (2), (4)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1::smallint), (2::smallint)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1::bigint), (-4::bigint)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1.50::numeric(5,2)), (2.25)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1.5::float8), (2.0)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (1.5::real), (2.0::real)) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES ('1 hour'::interval), ('3 hours')) AS v(x)
            UNION ALL SELECT pg_standin.avg(x)::text, pg_typeof(pg_standin.avg(x))::text FROM (VALUES (NULL::int)) AS v(x)
            """) == [["2", "bigint"], ["1", "bigint"], ["-1", "bigint"], ["1.87", "numeric"], ["1.75", "double precision"],
                     ["1.75", "double precision"], ["02:00:00", "interval"], [nil, "bigint"]])
    }

    @Test("MEDIAN is exact: an odd count's middle value, an even count's mean of the two middle values")
    func median() async throws {
        #expect(try await Self.rows("""
            SELECT median(x)::text FROM (VALUES (1::int), (2), (3), (4)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (2::smallint), (1)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (2::smallint), (2)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (5::bigint), (1), (3)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (1.50::numeric), (2.25)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (1.0::float8), (2.0), (NULL)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (1.0::real), (2.0::real)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES ('2024-01-01'::date), ('2024-01-04'::date)) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES ('2024-01-01'::timestamp), ('2024-01-02'), ('2024-01-09')) AS v(x)
            UNION ALL SELECT median(x)::text FROM (VALUES (NULL::int)) AS v(x)
            """).map { $0.first ?? nil } == ["2.5", "1.5", "2", "3", "1.875", "1.5", "1.5", "2024-01-02", "2024-01-02 00:00:00", nil])
        #expect(try await Self.value("SELECT pg_typeof(median(x))::text FROM (VALUES (1::int)) AS v(x)") == "numeric")
    }

    @Test("LISTAGG joins in the order asked, leaves NULLs out, and refuses a result past its limit")
    func listagg() async throws {
        #expect(try await Self.rows("""
            SELECT listagg(x, ',' ORDER BY x) FROM (VALUES ('b'), ('a'), (NULL), ('c')) AS v(x)
            UNION ALL SELECT listagg(x ORDER BY x) FROM (VALUES ('b'), ('a')) AS v(x)
            UNION ALL SELECT listagg(x, ',') FROM (VALUES (NULL::text)) AS v(x)
            UNION ALL SELECT pg_typeof(listagg(x, ','))::text FROM (VALUES ('b')) AS v(x)
            """).map { $0.first ?? nil } == ["a,b,c", "ab", nil, "character varying"])
        let refusal = try #require(try await Self.refusal("SELECT listagg(repeat('x', 40000), ',') FROM (VALUES (1), (2)) AS v(x)"))
        #expect(refusal.value("M") == "Result size exceeds LISTAGG limit")
    }

    @Test("CONVERT_TIMEZONE converts from UTC or from the zone given, for timestamps and text")
    func convertTimezone() async throws {
        #expect(try await Self.rows("""
            SELECT convert_timezone('UTC', 'America/New_York', '2024-01-01 12:00:00'::timestamp),
                   convert_timezone('America/New_York', '2024-01-01 12:00:00'::timestamp),
                   convert_timezone('UTC', 'America/New_York', '2024-07-01 12:00:00'),
                   convert_timezone('EST', 'UTC', '2024-01-01 12:00:00'::timestamp),
                   convert_timezone('America/New_York', '2024-07-01 12:00:00+00'::timestamptz)
            """) == [["2024-01-01 07:00:00", "2024-01-01 07:00:00", "2024-07-01 08:00:00", "2024-01-01 17:00:00", "2024-07-01 08:00:00"]])
    }

    @Test("SUPER arrays: made, measured, joined, split and sliced")
    func superArrays() async throws {
        #expect(try await Self.rows("""
            SELECT pg_catalog.json_serialize(pg_standin.super_array(1, 2, 3)),
                   pg_catalog.json_serialize(pg_standin.super_array('a'::text, 'b')),
                   get_array_length(json_parse('[1,2,3]')),
                   get_array_length(json_parse('{"a":1}')),
                   pg_catalog.json_serialize(array_concat(json_parse('[1,2]'), json_parse('[3,"x"]'))),
                   pg_catalog.json_serialize(split_to_array('12|345|6789', '|')),
                   pg_catalog.json_serialize(split_to_array('a,b')),
                   pg_catalog.json_serialize(subarray(json_parse('["a","b","c","d"]'), 1, 2))
            """) == [["[1,2,3]", #"["a","b"]"#, "3", nil, #"[1,2,3,"x"]"#, #"["12","345","6789"]"#, #"["a","b"]"#, #"["b","c"]"#]])
        #expect(try await Self.rows("""
            SELECT is_array(json_parse('[1]')), is_object(json_parse('{}')), is_scalar(json_parse('1')), is_varchar(json_parse('"x"')),
                   is_integer(json_parse('5')), is_decimal(json_parse('1.5')), is_boolean(json_parse('true')), json_typeof(json_parse('[1]')),
                   pg_catalog.json_serialize(json_parse('{"b": 1, "a": [1, 2]}'))
            """) == [["t", "t", "t", "t", "t", "t", "t", "array", #"{"b":1,"a":[1,2]}"#]])
        // ARRAY(…) itself, in a column named array: AWS's examples, values of any type but a date or time, and none.
        let array = """
            SELECT pg_standin."array"(pg_standin.super_value(1), pg_standin.super_value(50), pg_standin.super_value(NULL), pg_standin.super_value(100))
            """
        #expect(try await Self.columns(array) == ["array"])
        #expect(try await Self.rows(array) == [["[1,50,null,100]"]])
        #expect(try await Self.rows("""
            SELECT pg_standin."array"(pg_standin.super_value(1), pg_standin.super_value('abc'), pg_standin.super_value(true), pg_standin.super_value(3.14)),
                   pg_standin."array"(pg_standin.super_value(json_parse('{"a":[1,2]}')), pg_standin.super_value('x'::varchar), pg_standin.super_value(7::bigint)),
                   pg_standin."array"(pg_standin.super_value(pg_standin."array"(pg_standin.super_value(1))), pg_standin.super_value(pg_standin."array"())),
                   pg_standin."array"(), get_array_length(pg_standin."array"(pg_standin.super_value('a'), pg_standin.super_value(2)))
            """) == [[#"[1,"abc",true,3.14]"#, #"[{"a":[1,2]},"x",7]"#, "[[1],[]]", "[]", "2"]])
        #expect(try await Self.refusal("SELECT pg_standin.\"array\"(pg_standin.super_value(current_date))")?.value("C") == "42846")
    }

    @Test("DATE_PART gives AWS's examples as DOUBLE PRECISION in a column named pgdate_part, for every date and time type and for strings")
    func datePart() async throws {
        let minute = "SELECT pgdate_part('minute', timestamp '2023-01-04 04:05:06.789')"
        #expect(try await Self.columns(minute) == ["pgdate_part"])
        #expect(try await Self.rows(minute) == [["5"]])
        // https://docs.aws.amazon.com/redshift/latest/dg/r_DATE_PART_function.html and r_Dateparts_for_datetime_functions.html.
        #expect(try await Self.rows("""
            SELECT pgdate_part('week', timestamp '2022-05-02 04:05:06.789'), pgdate_part('day', timestamp '2022-05-02 04:05:06.789'),
                   pgdate_part('dayofweek', timestamp '2022-05-02 04:05:06.789'), pgdate_part('century', timestamp '2022-05-02 04:05:06.789'),
                   pgdate_part('millennium', timestamp '2022-05-02 04:05:06.789'), pgdate_part('microsecond', timestamp '2022-05-02 04:05:06.789'),
                   pgdate_part('month', date '2022-05-02'), pgdate_part('sec', timestamp '2009-09-21 11:10:03.189717'),
                   pgdate_part('w', timestamp '2008-06-17 09:44:54'), pgdate_part('epoch', timestamp '2008-01-01 20:00:00')
            """) == [["18", "2", "1", "21", "3", "789000", "5", "3.189717", "25", "1199217600"]])
        // Milliseconds count the fraction as microseconds do; the other types; a string; the type.
        #expect(try await Self.rows("""
            SELECT pgdate_part('ms', timestamp '2022-05-02 04:05:06.789'), pgdate_part('yr', '2009-01-01'),
                   pgdate_part('hour', timestamptz '2009-01-01 10:00:00+00'), pgdate_part('minute', time '10:11:12'),
                   pgdate_part('timezone_hour', timetz '10:11:12+05'), pgdate_part('day', interval '3 days 4 hours'),
                   pgdate_part('us', interval '-1.5 seconds'), pg_typeof(pgdate_part('y', date '2024-01-01')), pgdate_part(NULL, date '2024-01-01')
            """) == [["789", "2009", "10", "11", "5", "3", "-500000", "double precision", nil]])
        #expect(try await Self.refusal("SELECT pgdate_part('fortnight', timestamp '2022-05-02')")?.value("C") == "22023")
    }

    @Test("Redshift's date, string, JSON and VARBYTE functions give the documented results")
    func scalarFunctions() async throws {
        #expect(try await Self.rows("""
            SELECT dateadd('month', 1, '2024-01-31'::date), datediff('week', '2024-01-01'::date, '2024-01-08'::date),
                   last_day('2024-02-10'::date), add_months('2024-01-31'::date, 1), months_between('2024-03-31'::date, '2024-02-29'::date),
                   next_day('2024-01-01'::date, 'Monday'), date_trunc('month', '2024-02-10'::date), trunc('2024-02-10 12:00:00'::timestamp)
            """) == [["2024-02-29 00:00:00", "1", "2024-02-29", "2024-02-29 00:00:00", "1", "2024-01-08", "2024-02-01 00:00:00", "2024-02-10"]])
        #expect(try await Self.rows("""
            SELECT strtol('ff', 16), sha2('abc', 256), soundex('AWS Amazon'), charindex('dog', 'fish dog'), len('abc  '),
                   len('abc  '::char(5)), pg_standin.regexp_replace('a1b2', '[0-9]', 'X')
            """) == [["255", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "A252", "6", "5", "3", "aXbX"]])
        #expect(try await Self.rows("""
            SELECT json_extract_array_element_text('[111,112,113]', 2), json_array_length('[11,12,13,{"f1":21,"f2":[25,26]},14]'),
                   json_extract_path_text('{"f2":{"f3":1},"f4":{"f5":99,"f6":"star"}}', 'f4', 'f6'), is_valid_json('{"a":2}'),
                   is_valid_json('x'), is_valid_json_array('[1]'), is_valid_json_array('{}'), can_json_parse('[')
            """) == [["113", "5", "star", "t", "f", "t", "f", "f"]])
        #expect(try await Self.rows("""
            SELECT to_hex(pg_standin.varbyte_from_text('abc')), from_varbyte(pg_standin.varbyte_from_text('abc'), 'utf8'), from_hex('616263'),
                   to_varbyte('616263', 'hex'), to_varbyte('abc', 'utf8'), len(from_hex('616263')),
                   pg_catalog.json_serialize_to_varbyte(json_parse('[1]'))
            """) == [["616263", "abc", "616263", "616263", "616263", "3", "5b315d"]])
        #expect(try await Self.rows("SELECT pg_last_query_id(42), last_user_query_id(-1), current_user_id() > 0") == [["42", "-1", "t"]])
    }
}

// MARK: - The suite's database

/// What the live suite works in: a database of its own with the setup installed, a regular user, a second regular user
/// and a Redshift superuser made for it, and the run's server as its superuser.
final class RedshiftStandInSetupSQLFixture: Sendable {
    enum Role: String, Sendable, CustomTestStringConvertible {
        /// The server's superuser, whom the setup hides.
        case superuser
        /// A Redshift superuser (CREATEUSER).
        case admin
        /// A regular user, who owns the suite's tables.
        case user
        /// Another regular user.
        case other

        var testDescription: String { rawValue }
    }

    @TaskLocal static var current: RedshiftStandInSetupSQLFixture?

    let backend: RedshiftStandInBackend
    let configuration: RedshiftStandInConfiguration
    let suffix: String
    let database: String
    let user: String
    let admin: String
    let other: String
    let group: String
    let role: String
    let provider: String
    let password: String
    private let links: RedshiftStandInLocked<[Role: RedshiftStandInBackendLink]>
    private let installCount = RedshiftStandInLocked(0)

    struct Unavailable: Error, CustomStringConvertible {
        var description: String
    }

    private init(backend: RedshiftStandInBackend, configuration: RedshiftStandInConfiguration) {
        self.backend = backend
        self.configuration = configuration
        suffix = String(UInt32.random(in: 0...UInt32.max), radix: 16)
        database = "rs_sql_live_" + suffix
        user = "rs_sql_user_" + suffix
        admin = "rs_sql_admin_" + suffix
        other = "rs_sql_other_" + suffix
        group = "rs_sql_group_" + suffix
        role = "rs_sql_role_" + suffix
        provider = "rs_sql_idp_" + suffix
        password = "Rs-" + UUID().uuidString
        links = RedshiftStandInLocked([:])
    }

    /// How many times the suite installed the setup.
    var installs: Int { installCount.withLock { $0 } }

    /// Makes the roles and the database, then installs the setup into it twice: once fresh, then over an earlier setup.
    static func make() async throws -> RedshiftStandInSetupSQLFixture {
        guard let configuration = RedshiftLive.standInConfiguration() else { throw Unavailable(description: "The run has no backend.") }
        let fixture = RedshiftStandInSetupSQLFixture(backend: RedshiftStandInBackend(server: configuration.backend), configuration: configuration)
        do {
            try await fixture.betweenSetUps {
                try await fixture.backend.withLink(to: "postgres") { link in
                    _ = try await link.run("""
                        CREATE ROLE \(fixture.user) LOGIN PASSWORD '\(fixture.password)';
                        CREATE ROLE \(fixture.other) LOGIN PASSWORD '\(fixture.password)';
                        CREATE ROLE \(fixture.admin) LOGIN SUPERUSER PASSWORD '\(fixture.password)'
                        """)
                    // CREATE DATABASE can't share a Query with other statements.
                    _ = try await link.run("CREATE DATABASE \(fixture.database) TEMPLATE template0")
                }
                try await fixture.install()
                try await fixture.backend.withLink(to: fixture.database) { link in
                    _ = try await link.run("COMMENT ON SCHEMA pg_standin IS 'an earlier setup'")
                }
                try await fixture.install()
            }
            return fixture
        } catch {
            await fixture.remove()
            throw error
        }
    }

    /// Runs `body` holding the stand-ins' setup lock, taken on a connection of its own to `postgres` (an advisory lock
    /// belongs to one database). A stand-in setting the server up lists the databases and installs its SQL into each
    /// under that lock, so the suite makes, installs into and drops its database only between set-ups: two sessions
    /// replacing the same function at once fail, and a database dropped mid-install breaks the set-up. The lock goes
    /// when `body` ends, however it ends, and waiting for it has a time limit.
    func betweenSetUps<Value>(_ body: () async throws -> Value) async throws -> Value {
        let lock = try await backend.open(database: "postgres")
        do {
            _ = try await lock.run("SELECT pg_advisory_lock(\(RedshiftStandInBackend.setupLock))", timeout: 240)
            let value = try await body()
            _ = try? await lock.run("SELECT pg_advisory_unlock(\(RedshiftStandInBackend.setupLock))", timeout: 10)
            await lock.close()
            return value
        } catch {
            _ = try? await lock.run("SELECT pg_advisory_unlock(\(RedshiftStandInBackend.setupLock))", timeout: 10)
            await lock.close()
            throw error
        }
    }

    /// Installs the setup the way the stand-in does, with what it would send to template1 sent to the suite's database.
    func install() async throws {
        let backend = backend
        let target = database
        try await RedshiftStandInSetupSQL.install(configuration: configuration) { database, sql in
            try await backend.withLink(to: database == "template1" ? target : database) { link in
                _ = try await link.run(sql, timeout: 120)
            }
        }
        installCount.withLock { $0 += 1 }
    }

    /// A new connection to the suite's database as `role`.
    func open(_ role: Role) async throws -> RedshiftStandInBackendLink {
        switch role {
        case .superuser: try await backend.open(database: database)
        case .admin: try await backend.open(database: database, user: admin, password: password)
        case .user: try await backend.open(database: database, user: user, password: password)
        case .other: try await backend.open(database: database, user: other, password: password)
        }
    }

    /// The suite's connection as `role`, opened the first time.
    func link(_ role: Role) async throws -> RedshiftStandInBackendLink {
        if let link = links.withLock({ $0[role] }) { return link }
        let link = try await open(role)
        links.withLock { $0[role] = link }
        return link
    }

    /// Closes the connections, then drops the database, the roles and the identity provider the suite made.
    func remove() async {
        let open = links.withLock { links in
            defer { links = [:] }
            return Array(links.values)
        }
        for link in open {
            await link.close()
        }
        // The identity provider is the cluster's, kept on rdsdb; the suite's database has the function that drops it,
        // unless setting it up failed first.
        _ = try? await backend.withLink(to: database) { link in
            _ = try await link.run("""
                SELECT pg_standin.set_identity_provider('\(self.provider)', NULL)
                 WHERE coalesce(pg_standin.cluster_setting('identity_providers'), '[]')::jsonb @> '[{"name":"\(self.provider)"}]'::jsonb
                """)
        }
        await backend.closeIdle(to: database)
        _ = try? await betweenSetUps {
            try await backend.withLink(to: "postgres") { link in
                // DROP DATABASE can't share a Query with other statements.
                _ = try await link.run("DROP DATABASE IF EXISTS \(self.database) WITH (FORCE)")
                _ = try await link.run("DROP ROLE IF EXISTS \(self.user), \(self.other), \(self.admin), \(self.group), \(self.role)")
            }
        }
        await backend.close()
    }
}

/// Gives the live suite its database for the whole run of its tests, and removes it afterwards.
struct RedshiftStandInSetupSQLScope: SuiteTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let fixture = try await RedshiftStandInSetupSQLFixture.make()
        do {
            try await RedshiftStandInSetupSQLFixture.$current.withValue(fixture) {
                try await function()
            }
        } catch {
            await fixture.remove()
            throw error
        }
        await fixture.remove()
    }
}
