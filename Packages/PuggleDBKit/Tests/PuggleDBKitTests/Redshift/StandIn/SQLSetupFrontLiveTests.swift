import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The setup SQL's views as signed-in Redshift users read them through the run's fronts, with the stand-in's SQL rules
/// in between: every view on the cluster and on the workgroup, SVV_TABLE_INFO's counts around a DELETE and a VACUUM,
/// the VACUUM and ANALYZE histories, the unload and load views, schema quotas, informational keys, and the sessions and
/// statements of the run's users as they run. Each test makes its own objects in dev, or in a database of its own when
/// what it counts moves with other suites' sessions there, takes them away and signs out however it ends.
///
/// From Packages/PuggleDBKit:
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter RedshiftStandInSetupSQLFrontLiveTests`
@Suite("Live: Redshift stand-in setup SQL through a front", .enabled(if: RedshiftLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct RedshiftStandInSetupSQLFrontLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Client = RedshiftStandInTestClient

    /// Where a test signs in: an endpoint and a seeded user.
    struct Seat: Sendable, CustomTestStringConvertible {
        var workgroup: Bool
        var user: String

        var endpoint: String { workgroup ? Front.workgroup : Front.cluster }
        var testDescription: String { "\(user) on the \(workgroup ? "workgroup" : "cluster")" }
    }

    /// A name for a test's own object in dev.
    static func name(_ stem: String) -> String {
        "sql_front_\(stem)_" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
    }

    /// The database the running test signs in to: dev, or one of its own (`Front.withDatabase`).
    @TaskLocal static var database = "dev"

    /// Runs `body` signed in as `user` to the test's database on the cluster (or the workgroup), signing out however it
    /// ends. A body of `#expect` lines alone spells out `async throws`, as the compiler doesn't count a `try` inside a macro.
    static func signedIn<Value>(as user: String = "puggle", workgroup: Bool = false, _ body: (Client) async throws -> Value) async throws -> Value {
        let client = try await Front.signedIn(workgroup ? Front.workgroup : Front.cluster, user: user, database: database).client
        defer { client.close() }
        return try await body(client)
    }

    /// A simple query's rows and its error, if it ended with one.
    static func run(_ client: Client, _ sql: String) async throws -> (rows: [[String?]], error: RedshiftStandInWireNotice?) {
        let messages = try await client.query(sql)
        return (messages.compactMap(\.values), messages.first { $0.kind == "E" }?.notice)
    }

    /// A simple query's rows, recording an issue when it fails.
    static func rows(_ client: Client, _ sql: String) async throws -> [[String?]] {
        let result = try await run(client, sql)
        if let error = result.error { Issue.record("\(sql): \(error.value("C") ?? "") \(error.value("M") ?? "")") }
        return result.rows
    }

    /// The rows of `sql` run in dev as the server's superuser, outside the fronts.
    static func onServer(_ sql: String) async throws -> [[String?]] {
        let url = try #require(RedshiftLive.backendURL)
        let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
        do {
            let rows = try await backend.withLink(to: "dev") { link in try await link.run(sql).last?.rows ?? [] }
            await backend.close()
            return rows
        } catch {
            await backend.close()
            throw error
        }
    }

    /// A table of puggle's in dev's public schema, made through a front with `rows` rows of an id and a 150-character
    /// note (wide enough that a scan prunes deleted rows), dropped after `body` however it ends.
    static func withTable<Value>(_ stem: String, rows count: Int, _ body: (String) async throws -> Value) async throws -> Value {
        let table = name(stem)
        let filler = String(repeating: "x", count: 150)
        try await signedIn { client in
            _ = try await rows(client, "CREATE TABLE \(table) (id integer, note varchar(200))")
            if count > 0 {
                _ = try await rows(client, "INSERT INTO \(table) VALUES " + (1...count).map { "(\($0), '\(filler)')" }.joined(separator: ", "))
            }
        }
        do {
            let value = try await body(table)
            try await signedIn { client in _ = try await rows(client, "DROP TABLE \(table)") }
            return value
        } catch {
            _ = try? await signedIn { client in try await run(client, "DROP TABLE IF EXISTS \(table)") }
            throw error
        }
    }

    // MARK: Every view

    @Test("Every catalog and system view selects through a front; the workgroup has none of the provisioned-only ones",
          arguments: [Seat(workgroup: false, user: "puggle"), Seat(workgroup: false, user: "puggle_admin"),
                      Seat(workgroup: true, user: "puggle"), Seat(workgroup: true, user: "puggle_admin")])
    func everyView(seat: Seat) async throws {
        let views = RedshiftStandInSetupSQLLiveTests.views
        #expect(views.count > 100)
        try await Self.signedIn(as: seat.user, workgroup: seat.workgroup) { client in
            for view in views {
                let name = String(view.dropFirst("pg_catalog.".count))
                let error = try await Self.run(client, "SELECT * FROM \(name) LIMIT 5").error
                if seat.workgroup && RedshiftStandInRules.isProvisionedOnly(name) {
                    #expect(error?.value("C") == "42P01", "\(name)")
                } else {
                    #expect(error == nil, "\(name): \(error?.value("C") ?? "") \(error?.value("M") ?? "")")
                }
            }
        }
    }

    // MARK: Storage

    @Test("SVV_TABLE_INFO and STV_TBL_PERM count a DELETE's rows from its commit until VACUUM for a superuser, through a front")
    func deletedRows() async throws {
        // In a database of its own: another suite's open snapshot in dev would keep the VACUUM from reclaiming the rows.
        try await Front.withDatabase("deleted") { database in
            try await Self.$database.withValue(database) {
                try await Self.withTable("rows", rows: 200) { table in
                    try await Self.signedIn { client in _ = try await Self.rows(client, "DELETE FROM \(table) WHERE id <= 50") }
                    let info = "SELECT tbl_rows, estimated_visible_rows FROM svv_table_info WHERE \"table\" = '\(table)'"
                    let perm = "SELECT rows FROM stv_tbl_perm WHERE trim(name) = '\(table)'"
                    try await Self.signedIn(as: "puggle_admin") { admin async throws in
                        #expect(try await Self.rows(admin, info) == [["200", "150"]])
                        #expect(try await Self.rows(admin, perm) == [["200"]])
                    }
                    try await Self.signedIn { client in
                        #expect(try await Self.rows(client, "SELECT count(*) FROM \(table)") == [["150"]])
                        // A regular user is refused or sees no row for the table.
                        let seen = try await Self.run(client, info)
                        #expect(seen.rows.isEmpty)
                        if let error = seen.error { #expect(error.value("C") == "42501") }
                    }
                    try await Self.signedIn(as: "puggle_admin") { admin async throws in #expect(try await Self.rows(admin, info) == [["200", "150"]]) }
                    try await Self.signedIn { client in _ = try await Self.rows(client, "VACUUM \(table)") }
                    try await Self.signedIn(as: "puggle_admin") { admin async throws in
                        #expect(try await Self.rows(admin, info) == [["150", "150"]])
                        #expect(try await Self.rows(admin, perm) == [["150"]])
                    }
                }
            }
        }
    }

    // MARK: VACUUM and ANALYZE

    @Test("A VACUUM and an ANALYZE run through a front show in the VACUUM and ANALYZE views, the STL ones to superusers only")
    func maintenanceHistory() async throws {
        try await Self.withTable("maintained", rows: 20) { table in
            try await Self.signedIn { client in
                _ = try await Self.rows(client, "VACUUM \(table)")
                _ = try await Self.rows(client, "ANALYZE \(table)")
                #expect(try await Self.rows(client, """
                    SELECT trim(vacuum_type), trim(status), is_automatic FROM sys_vacuum_history WHERE table_name = '\(table)'
                    """) == [["Full", "Complete", "f"]])
                #expect(try await Self.rows(client, """
                    SELECT (SELECT count(*) FROM stl_vacuum), (SELECT count(*) FROM stl_analyze), (SELECT count(*) FROM sys_analyze_history)
                    """) == [["0", "0", "0"]])
            }
            try await Self.signedIn(as: "puggle_admin") { admin async throws in
                #expect(try await Self.rows(admin, """
                    SELECT trim(status) FROM stl_vacuum WHERE table_id = (SELECT table_id FROM svv_table_info WHERE "table" = '\(table)')
                     ORDER BY status DESC
                    """) == [["Started"], ["Finished"]])
                #expect(try await Self.rows(admin, """
                    SELECT trim(status), rows FROM stl_analyze WHERE table_name = '\(table)'
                    """) == [["Full", "20"]])
                #expect(try await Self.rows(admin, "SELECT trim(status) FROM sys_analyze_history WHERE table_name = '\(table)'") == [["Full"]])
            }
        }
    }

    // MARK: Unloads and loads

    @Test("The unload and load views show a user their own UNLOADs and COPYs, a superuser everyone's, through a front")
    func unloadsAndLoads() async throws {
        // Query IDs far from the run's own.
        let base = 900_000_000 + Int.random(in: 0..<1_000) * 100
        let (first, second, other, load) = (base + 1, base + 2, base + 3, base + 11)
        _ = try await Self.onServer("""
            INSERT INTO pg_standin.unload_history VALUES
              (\(first), 111, 'puggle', 'dev', 's3://bucket/unload/a_', 'CSV', 'GZIP', 10, 2, 300, 'completed', '2026-12-01 10:00:00', '2026-12-01 10:00:02', NULL),
              (\(second), 111, 'puggle', 'dev', 's3://bucket/unload/c_', 'parquet', NULL, 5, NULL, NULL, NULL, '2026-12-01 10:05:00', NULL, NULL),
              (\(other), 112, 'puggle_admin', 'dev', 's3://bucket/unload/e_', 'JSON', 'zstd', 0, 0, 0, 'failed', '2026-12-01 10:06:00', '2026-12-01 10:06:01',
               'S3 access denied');
            INSERT INTO pg_standin.unload_files VALUES
              (\(first), 's3://bucket/unload/a_0000_part_00.gz', 6, 180, '2026-12-01 10:00:01', '2026-12-01 10:00:02', 'CSV'),
              (\(first), 's3://bucket/unload/a_0001_part_00.gz', 4, 120, '2026-12-01 10:00:01', '2026-12-01 10:00:02', 'CSV'),
              (\(second), 's3://bucket/unload/c_0000_part_00.parquet', 5, 77, NULL, NULL, NULL);
            INSERT INTO pg_standin.load_history (query_id, session_id, user_name, database_name, table_oid, table_name, data_source, file_format, status,
                                                 loaded_rows, loaded_bytes, source_file_count, error_count, start_time, end_time) VALUES
              (\(load), 111, 'puggle', 'dev', NULL, 'l_target', 's3://bucket/load/', 'CSV', 'success', 9, 900, 2, 1, '2026-12-01 11:00:00', '2026-12-01 11:00:03');
            INSERT INTO pg_standin.load_files VALUES (\(load), 's3://bucket/load/part1.csv', 6, 600), (\(load), 's3://bucket/load/part2.csv', 4, 300)
            """)
        let range = "BETWEEN \(base) AND \(base + 99)"
        do {
            try await Self.signedIn { client async throws in
                #expect(try await Self.rows(client, """
                    SELECT query_id, status, file_format, unloaded_rows, unloaded_files_count, unloaded_files_size FROM sys_unload_history
                     WHERE query_id \(range) ORDER BY query_id
                    """) == [[String(first), "completed", "CSV", "10", "2", "300"], [String(second), "running", "Parquet", "5", "1", "77"]])
                #expect(try await Self.rows(client, """
                    SELECT query_id, trim(file_name), line_count FROM sys_unload_detail WHERE query_id \(range) ORDER BY query_id, file_name
                    """) == [[String(first), "s3://bucket/unload/a_0000_part_00.gz", "6"], [String(first), "s3://bucket/unload/a_0001_part_00.gz", "4"],
                             [String(second), "s3://bucket/unload/c_0000_part_00.parquet", "5"]])
                #expect(try await Self.rows(client, "SELECT count(*) FROM stl_unload_log WHERE query \(range)") == [["3"]])
                #expect(try await Self.rows(client, """
                    SELECT query_id, trim(file_name), lines_scanned FROM sys_load_detail WHERE query_id \(range) ORDER BY file_name
                    """) == [[String(load), "s3://bucket/load/part1.csv", "6"], [String(load), "s3://bucket/load/part2.csv", "4"]])
                #expect(try await Self.rows(client, "SELECT count(*) FROM stl_load_commits WHERE query \(range)") == [["2"]])
            }
            try await Self.signedIn(as: "puggle_limited") { client async throws in
                #expect(try await Self.rows(client, """
                    SELECT (SELECT count(*) FROM sys_unload_history WHERE query_id \(range)), (SELECT count(*) FROM sys_unload_detail WHERE query_id \(range)),
                           (SELECT count(*) FROM sys_load_detail WHERE query_id \(range))
                    """) == [["0", "0", "0"]])
            }
            try await Self.signedIn(as: "puggle_admin") { admin async throws in
                #expect(try await Self.rows(admin, """
                    SELECT status, compression_type, error_message FROM sys_unload_history WHERE query_id = \(other)
                    """) == [["aborted", "ZSTD", "S3 access denied"]])
            }
            // The workgroup has SYS_UNLOAD_HISTORY but not STL_UNLOAD_LOG.
            try await Self.signedIn(workgroup: true) { client async throws in
                #expect(try await Self.rows(client, "SELECT count(*) FROM sys_unload_history WHERE query_id \(range)") == [["2"]])
                #expect(try await Self.run(client, "SELECT count(*) FROM stl_unload_log").error?.value("C") == "42P01")
            }
        } catch {
            _ = try? await Self.removeUnloadsAndLoads(range)
            throw error
        }
        try await Self.removeUnloadsAndLoads(range)
    }

    /// Takes away the rows `unloadsAndLoads` gave dev's unload and load tables.
    static func removeUnloadsAndLoads(_ range: String) async throws {
        _ = try await onServer("""
            DELETE FROM pg_standin.unload_history WHERE query_id \(range);
            DELETE FROM pg_standin.unload_files WHERE query_id \(range);
            DELETE FROM pg_standin.load_files WHERE query_id \(range);
            DELETE FROM pg_standin.load_history WHERE query_id \(range)
            """)
    }

    // MARK: Schema quotas

    @Test("SVV_SCHEMA_QUOTA_STATE shows a schema's quota to a superuser on the cluster, through a front; the workgroup hasn't the view")
    func schemaQuota() async throws {
        let schema = Self.name("quota")
        _ = try await Self.onServer("CREATE SCHEMA \(schema); SELECT pg_standin.set_schema_quota('\(schema)', 2048)")
        do {
            let state = "SELECT trim(schema_name), quota, disk_usage, disk_usage_pct FROM svv_schema_quota_state WHERE schema_name = '\(schema)'"
            try await Self.signedIn(as: "puggle_admin") { admin async throws in #expect(try await Self.rows(admin, state) == [[schema, "2048", "0", "0"]]) }
            try await Self.signedIn { client async throws in #expect(try await Self.rows(client, state).isEmpty) }
            try await Self.signedIn(as: "puggle_admin", workgroup: true) { admin async throws in
                #expect(try await Self.run(admin, state).error?.value("C") == "42P01")
            }
        } catch {
            _ = try? await Self.onServer("DROP SCHEMA IF EXISTS \(schema) CASCADE")
            throw error
        }
        _ = try await Self.onServer("DROP SCHEMA \(schema) CASCADE")
        #expect(try await Self.onServer("SELECT count(*) FROM pg_standin.schema_quotas q WHERE NOT EXISTS (SELECT FROM pg_namespace n WHERE n.oid = q.schema_id)")
                == [["0"]])
    }

    // MARK: Informational keys

    @Test("A table made through a front takes rows that break its primary key and unique constraint, which still read as keys")
    func informationalKeys() async throws {
        let table = Self.name("keys")
        try await Self.signedIn { client in
            do {
                _ = try await Self.rows(client, "CREATE TABLE \(table) (id integer PRIMARY KEY, code varchar(10) UNIQUE)")
                _ = try await Self.rows(client, "INSERT INTO \(table) VALUES (1, 'a'), (1, 'a'), (2, 'b')")
                #expect(try await Self.rows(client, "SELECT count(*) FROM \(table)") == [["3"]])
                #expect(try await Self.rows(client, """
                    SELECT constraint_type FROM information_schema.table_constraints WHERE table_name = '\(table)'
                       AND constraint_type IN ('PRIMARY KEY', 'UNIQUE') ORDER BY 1
                    """) == [["PRIMARY KEY"], ["UNIQUE"]])
            } catch {
                _ = try? await Self.run(client, "DROP TABLE IF EXISTS \(table)")
                throw error
            }
            _ = try await Self.rows(client, "DROP TABLE \(table)")
        }
    }

    // MARK: Sessions and statements

    @Test("A front's sessions and statements show as they run, a superuser's in the superuser query group in the superuser queue, and a regular user's own to them alone")
    func sessionsAndStatements() async throws {
        let (sleeper, greeting) = try await Front.signedIn(user: "puggle")
        defer { sleeper.close() }
        let pid = String(greeting.processID)
        let sleep = "SELECT pg_sleep(8) AS \(Self.name("sleep"))", marked = "SELECT 1 AS \(Self.name("queue"))"
        try await sleeper.send(RedshiftStandInWire.query(sleep))
        try await Self.signedIn(as: "puggle_admin") { admin in
            // The running statement, once the front has logged it, in every view of running statements.
            var running: [[String?]] = []
            for _ in 0..<30 where running.isEmpty {
                running = try await Self.rows(admin, "SELECT trim(status), trim(user_name), pid FROM stv_recents WHERE trim(query) = '\(sleep)'")
                if running.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            }
            #expect(running == [["Running", "puggle", pid]])
            #expect(try await Self.rows(admin, "SELECT trim(text), pid FROM stv_inflight WHERE pid = \(pid)") == [[sleep, pid]])
            #expect(try await Self.rows(admin, """
                SELECT service_class, trim(state) FROM stv_wlm_query_state WHERE query = (SELECT query FROM stv_inflight WHERE pid = \(pid))
                """) == [["100", "Running"]])
            #expect(try await Self.rows(admin, "SELECT trim(status), service_class_id FROM sys_query_history WHERE trim(query_text) = '\(sleep)'")
                    == [["running", "100"]])
            #expect(try await Self.rows(admin, "SELECT trim(user_name), trim(db_name) FROM stv_sessions WHERE process = \(pid)") == [["puggle", "dev"]])
            // A superuser's statement in the superuser query group runs in the superuser queue.
            _ = try await Self.rows(admin, "SET query_group TO 'superuser'")
            _ = try await Self.rows(admin, marked)
            _ = try await Self.rows(admin, "RESET query_group")
            #expect(try await Self.rows(admin, """
                SELECT trim(query_label), service_class_id, trim(service_class_name) FROM sys_query_history WHERE trim(query_text) = '\(marked)'
                """) == [["superuser", "5", "Service class for super user"]])
            #expect(try await Self.rows(admin, """
                SELECT w.service_class, trim(w.service_class_name) FROM stl_wlm_query w JOIN stl_query q ON q.query = w.query
                 WHERE trim(q.querytxt) = '\(marked)'
                """) == [["5", "Service class for super user"]])
        }
        // The statement ends, done to its own user, who doesn't see the superuser's.
        let ended = try await sleeper.readUntilReady(timeout: 20)
        #expect(ended.contains { $0.kind == "C" })
        try await Self.signedIn { client async throws in
            #expect(try await Self.rows(client, "SELECT trim(status) FROM sys_query_history WHERE trim(query_text) = '\(sleep)'") == [["success"]])
            #expect(try await Self.rows(client, "SELECT trim(status), pid FROM stv_recents WHERE trim(query) = '\(sleep)'") == [["Done", "-1"]])
            #expect(try await Self.rows(client, "SELECT count(*) FROM sys_query_history WHERE trim(query_text) = '\(marked)'") == [["0"]])
        }
    }

    @Test("An open transaction through a front shows in SVV_TRANSACTIONS and STV_LOCKS while it holds its write lock, its statement in SYS_TRANSACTION_HISTORY once committed, and its session in SYS_SESSION_HISTORY, closed once it signs out")
    func transactionsAndLocks() async throws {
        try await Self.withTable("locks", rows: 1) { table in
            let (writer, greeting) = try await Front.signedIn(user: "puggle")
            let pid = String(greeting.processID)
            let insert = "INSERT INTO \(table) (id) VALUES (2)"
            do {
                _ = try await Self.rows(writer, "BEGIN")
                _ = try await Self.rows(writer, insert)
                try await Self.signedIn(as: "puggle_admin") { admin async throws in
                    #expect(try await Self.rows(admin, """
                        SELECT trim(lock_status), lock_owner_pid FROM stv_locks WHERE table_id = '\(table)'::regclass::oid::bigint
                        """) == [["Holding write lock", pid]])
                    #expect(try await Self.rows(admin, """
                        SELECT txn_owner, lock_mode, lockable_object_type, relation = '\(table)'::regclass::oid::integer, granted
                          FROM svv_transactions WHERE pid = \(pid) ORDER BY lockable_object_type DESC
                        """) == [["puggle", "ExclusiveLock", "transactionid", nil, "t"], ["puggle", "ShareRowExclusiveLock", "relation", "t", "t"]])
                }
                _ = try await Self.rows(writer, "COMMIT")
            } catch {
                _ = try? await Self.run(writer, "ROLLBACK")
                writer.close()
                throw error
            }
            writer.close()
            try await Self.signedIn(as: "puggle_admin") { admin in
                #expect(try await Self.rows(admin, "SELECT count(*) FROM stv_locks WHERE table_id = '\(table)'::regclass::oid::bigint") == [["0"]])
                #expect(try await Self.rows(admin, """
                    SELECT trim(h.status) FROM sys_transaction_history h JOIN sys_query_history q ON q.transaction_id = h.transaction_id
                     WHERE trim(q.query_text) = '\(insert)'
                    """) == [["committed"]])
                // The session closes once the front lets its server session go.
                var closed: [[String?]] = []
                for _ in 0..<50 where closed.isEmpty {
                    closed = try await Self.rows(admin, """
                        SELECT trim(status), trim(database_name) FROM sys_session_history WHERE session_id = \(pid) AND trim(status) = 'closed'
                        """)
                    if closed.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                }
                #expect(closed == [["closed", "dev"]])
            }
        }
    }
}
