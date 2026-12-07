import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Redshift's maintenance statements at the run's fronts, over its PostgreSQL server: VACUUM's kinds, the rows
/// SVV_TABLE_INFO counts after each and its record in SYS_VACUUM_HISTORY, the tables RECLUSTER refuses, a VACUUM without
/// effect for a user who may not vacuum; ANALYZE skipping a table by analyze_threshold_percent and its records in
/// STL_ANALYZE and SYS_ANALYZE_HISTORY; and ANALYZE COMPRESSION's suggestions and lock. Each test runs in a database of
/// its own (`RedshiftStandInFrontLiveTests.withDatabase`), dropped whichever way the test ends, so no other suite's open
/// snapshot keeps a VACUUM from reclaiming its rows and no whole database's VACUUM reaches another suite's tables; it
/// makes its tables in that database's public schema and changes few enough rows that the server's autovacuum leaves them
/// alone. The tests run one at a time, as a whole database's VACUUM records every table of its user.
///
/// From Packages/PuggleDBKit:
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter RedshiftStandInMaintenanceLive`
@Suite("Live: Redshift stand-in maintenance", .serialized, .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftStandInMaintenanceLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Rewriter = RedshiftStandInRewriterLiveTests
    typealias Client = RedshiftStandInTestClient

    /// The rows each table starts with, fewer than the 50 changed rows after which the server analyzes a table itself.
    static let rowCount = 40

    /// The database the running test has to itself (`inOwnDatabase`).
    @TaskLocal static var database = "dev"

    /// Runs a test's `body` in a database of its own, which its sign-ins and its tables use.
    static func inOwnDatabase(_ body: () async throws -> Void) async throws {
        try await Front.withDatabase("maint") { database in
            try await $database.withValue(database) { try await body() }
        }
    }

    /// A client signed in to the cluster as `user`, to the test's own database.
    static func signedIn(_ user: String = "puggle") async throws -> Client {
        try await Front.signedIn(Front.cluster, user: user, database: database).client
    }

    /// Runs `body` with a new table of the client's user in its database's public schema, holding `rowCount` rows of (id, name,
    /// placed); then drops it, and what depends on it, whichever way `body` ends. `layout` is the distribution, sort key
    /// and encodings CREATE TABLE would give it, in pg_standin.set_table_layout's JSON, set by the server's superuser:
    /// without it, the table has Redshift's AUTO distribution (ALL, for a table this small) and sort key.
    static func withTable(_ client: Client, layout: String? = nil, _ body: (String) async throws -> Void) async throws {
        let name = "maint_live_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        do {
            let made = try await client.query("CREATE TABLE public.\(name) (id integer, name varchar(40), placed date)")
            try #require(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
            if let layout {
                try await Front.onServer("SELECT pg_standin.set_table_layout('public.\(name)', '\(layout)', false)", database: database)
            }
            let values = (1...rowCount).map { row in
                "(\(row), 'customer \(row % 7)', '2026-\(String(format: "%02d", row % 12 + 1))-\(String(format: "%02d", row % 28 + 1))')"
            }
            let filled = try await client.query("INSERT INTO public.\(name) VALUES " + values.joined(separator: ", "))
            try #require(Rewriter.error(filled) == nil, "\(Rewriter.error(filled)?.message ?? "")")
            try await body(name)
        } catch {
            await drop(name)
            throw error
        }
        await drop(name)
    }

    /// Drops a table and what depends on it on the server, outside the fronts, on a task of its own so it still goes when
    /// the test's task was cancelled, waiting at most 20 seconds for a lock a client left behind.
    static func drop(_ name: String) async {
        let database = database
        await Task {
            try? await Front.onServer("SET lock_timeout TO '20s'; DROP TABLE IF EXISTS public.\(name) CASCADE", database: database)
        }.value
    }

    /// A table's OID, which the system views name it by.
    static func oid(_ client: Client, _ table: String) async throws -> String {
        try #require(try await Front.row(client, "SELECT oid FROM pg_class WHERE relname = '\(table)'").first ?? nil)
    }

    /// SVV_TABLE_INFO's tbl_rows, unsorted, vacuum_sort_benefit and stats_off for a table.
    static func tableInfo(_ admin: Client, _ table: String) async throws -> [String?] {
        try await Front.row(admin, "SELECT tbl_rows, unsorted, vacuum_sort_benefit, stats_off FROM svv_table_info WHERE \"table\" = '\(table)'")
    }

    /// SYS_VACUUM_HISTORY's rows for a table as the client's user sees them: "vacuum_type status is_automatic" each.
    static func vacuums(_ client: Client, _ oid: String) async throws -> [String] {
        try await Front.rows(client, "SELECT vacuum_type, status, is_automatic FROM sys_vacuum_history WHERE table_id = \(oid)")
            .map { $0.map { $0 ?? "NULL" }.joined(separator: " ") }
    }

    /// The tag of a statement the front completed without notices, or nil (an issue recorded) for anything else.
    static func quietTag(_ messages: [RedshiftStandInWireMessage], _ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> String? {
        guard messages.map(\.kind) == ["C", "Z"] else {
            Issue.record("\(text): \(messages.map(\.kind)) \(messages.compactMap(\.notice).map(\.message))", sourceLocation: sourceLocation)
            return nil
        }
        return messages.first?.tag
    }

    // MARK: VACUUM

    @Test("Each kind of VACUUM of a table with deleted rows: SORT ONLY, a threshold of 0 and RECLUSTER leave the rows SVV_TABLE_INFO counts, DELETE ONLY and FULL reclaim them; SYS_VACUUM_HISTORY has each, skipped or complete, as the VACUUM returns")
    func vacuumKinds() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let admin = try await Self.signedIn("puggle_admin")
            defer { admin.close() }
            try await Self.withTable(client, layout: #"{"diststyle": "EVEN", "sortkey": ["placed"]}"#) { table in
                let oid = try await Self.oid(client, table)
                #expect(try await client.query("DELETE FROM \(table) WHERE id <= 8").compactMap(\.tag) == ["DELETE 8"])
                #expect(try await Self.tableInfo(admin, table).prefix(3) == ["40", "0.00", "0.00"])

                let kinds = [
                    ("SORT ONLY \(table) TO 99 PERCENT BOOST", "Sort Skipped f", "40"), ("public.\(table) TO 0 PERCENT", "Full Skipped f", "40"),
                    ("DELETE ONLY \(table) TO 0 PERCENT", "Delete Skipped f", "40"), ("RECLUSTER public.\(table)", "Recluster Complete f", "40"),
                    ("DELETE ONLY \(table) TO 90 PERCENT BOOST", "Delete Complete f", "32"),
                ]
                for (form, record, rows) in kinds {
                    let before = try await Self.vacuums(client, oid)
                    #expect(Self.quietTag(try await client.query("VACUUM " + form), form) == "VACUUM")
                    let after = try await Self.vacuums(client, oid)
                    #expect(after.filter { $0 == record }.count == before.filter { $0 == record }.count + 1, "\(form): \(after)")
                    #expect(try await Self.tableInfo(admin, table).first == rows, "\(form)")
                }
                #expect(try await client.query("DELETE FROM \(table) WHERE id <= 12").compactMap(\.tag) == ["DELETE 4"])
                #expect(try await Self.tableInfo(admin, table).first == "32")
                let before = try await Self.vacuums(client, oid)
                #expect(Self.quietTag(try await client.query("VACUUM FULL \(table) TO 99 PERCENT BOOST"), "FULL") == "VACUUM")
                #expect(try await Self.vacuums(client, oid).filter { $0 == "Full Complete f" }.count == before.filter { $0 == "Full Complete f" }.count + 1)
                #expect(try await Self.tableInfo(admin, table).prefix(3) == ["28", "0.00", "0.00"])
                // The superuser sees the same records in STL_VACUUM, the skipped ones by what they skipped.
                let statuses = try await Front.rows(admin, "SELECT trim(status) FROM stl_vacuum WHERE table_id = \(oid)").compactMap { $0.first ?? nil }
                #expect(["Skipped (sort only)", "Skipped (delete only)", "Skipped"].allSatisfy(statuses.contains), "\(statuses)")
            }
        }
    }

    @Test("VACUUM REINDEX of a table with an interleaved sort key reclaims its deleted rows and is recorded as a reindex; one of a temporary table too")
    func vacuumReindex() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let admin = try await Self.signedIn("puggle_admin")
            defer { admin.close() }
            try await Self.withTable(client, layout: #"{"sortkey_style": "INTERLEAVED", "sortkey": ["id", "placed"]}"#) { table in
                let oid = try await Self.oid(client, table)
                _ = try await client.query("DELETE FROM \(table) WHERE id > 35")
                #expect(Self.quietTag(try await client.query("VACUUM REINDEX public.\(table)"), "REINDEX") == "VACUUM")
                #expect(try await Self.vacuums(client, oid).contains("Reindex Complete f"))
                #expect(try await Self.tableInfo(admin, table).first == "35")
            }
            // A #name is the session's temporary table, which only the session itself can vacuum.
            let made = try await client.query("CREATE TABLE #maint_temp (a integer); INSERT INTO #maint_temp VALUES (1), (2), (3); DELETE FROM #maint_temp WHERE a = 1")
            #expect(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
            let temporary = try #require(try await Front.row(client, "SELECT oid FROM pg_class WHERE relname = 'maint_temp' AND relpersistence = 't'").first ?? nil)
            #expect(Self.quietTag(try await client.query("VACUUM DELETE ONLY #maint_temp"), "#maint_temp") == "VACUUM")
            #expect(try await Self.vacuums(client, temporary).contains("Delete Complete f"))
            #expect(Self.quietTag(try await client.query("VACUUM SORT ONLY #maint_temp"), "#maint_temp") == "VACUUM")
            #expect(try await Self.vacuums(client, temporary).contains("Sort Skipped f"))
        }
    }

    @Test("VACUUM RECLUSTER refuses ALL distribution, an automatic one included, an interleaved sort key and a materialized view; a table that doesn't exist fails as for any VACUUM; neither leaves a record")
    func vacuumRefusals() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let refusals: [(String?, String)] = [
                (nil, "tables with ALL distribution style"), (#"{"diststyle": "ALL"}"#, "tables with ALL distribution style"),
                (#"{"diststyle": "EVEN", "sortkey_style": "INTERLEAVED", "sortkey": ["id", "placed"]}"#, "tables with interleaved sort keys"),
            ]
            for (layout, object) in refusals {
                try await Self.withTable(client, layout: layout) { table in
                    let refused = try await client.query("VACUUM RECLUSTER \(table)")
                    #expect(Rewriter.error(refused)?.value("C") == "0A000" && Rewriter.error(refused)?.message == "VACUUM RECLUSTER isn't supported on \(object)",
                            "\(layout ?? "AUTO"): \(Rewriter.error(refused)?.message ?? "")")
                    #expect(Rewriter.error(refused)?.value("P") == nil && Rewriter.error(refused)?.value("W") == nil && Rewriter.status(refused) == "I")
                    #expect(try await Self.vacuums(client, try await Self.oid(client, table)).isEmpty)
                }
            }
            try await Self.withTable(client, layout: #"{"diststyle": "EVEN"}"#) { table in
                let view = try await client.query("CREATE MATERIALIZED VIEW \(table)_mv AS SELECT id, name FROM \(table)")
                try #require(Rewriter.error(view) == nil, "\(Rewriter.error(view)?.message ?? "")")
                let refused = try await client.query("VACUUM RECLUSTER \(table)_mv")
                #expect(Rewriter.error(refused)?.message == "VACUUM RECLUSTER isn't supported on materialized views", "\(Rewriter.error(refused)?.message ?? "")")
                #expect(Self.quietTag(try await client.query("VACUUM RECLUSTER \(table)"), "RECLUSTER") == "VACUUM")
            }
            for form in ["SORT ONLY maint_live_missing", "maint_live_missing TO 0 PERCENT", "RECLUSTER maint_live_missing", "DELETE ONLY maint_live_missing"] {
                let missing = try await client.query("VACUUM " + form)
                #expect(Rewriter.error(missing)?.value("C") == "42P01" && Rewriter.error(missing)?.message == "relation \"maint_live_missing\" does not exist",
                        "\(form): \(Rewriter.error(missing)?.message ?? "")")
                #expect(Rewriter.error(missing)?.value("P") == nil && Rewriter.status(missing) == "I", "\(form)")
            }
        }
    }

    @Test("A user who may not vacuum a table gets a VACUUM's success without effect, without a word of the tables it skipped: no rows reclaimed, no record, no RECLUSTER refusal; the whole database too")
    func vacuumWithoutPermission() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let other = try await Self.signedIn("puggle_limited")
            defer { other.close() }
            let admin = try await Self.signedIn("puggle_admin")
            defer { admin.close() }
            try await Self.withTable(client) { table in
                let oid = try await Self.oid(client, table)
                _ = try await client.query("DELETE FROM \(table) WHERE id <= 5")
                for form in ["DELETE ONLY public.\(table)", "RECLUSTER public.\(table)", "SORT ONLY public.\(table)", "FULL public.\(table) TO 0 PERCENT"] {
                    #expect(Self.quietTag(try await other.query("VACUUM " + form), form) == "VACUUM")
                }
                // A whole database's VACUUM by a user who owns none of its tables skips every one, quietly.
                #expect(Self.quietTag(try await other.query("VACUUM"), "VACUUM") == "VACUUM")
                #expect(try await Self.tableInfo(admin, table).first == "40")
                #expect(try await Self.vacuums(admin, oid).isEmpty)
                // Its owner's VACUUM still reclaims them.
                #expect(Self.quietTag(try await client.query("VACUUM DELETE ONLY \(table)"), "owner's") == "VACUUM")
                #expect(try await Self.tableInfo(admin, table).first == "35")
            }
        }
    }

    @Test("A whole database's SORT ONLY touches no table and records each of the user's tables as skipped; VACUUM refused in a transaction block or a text of several statements records nothing")
    func vacuumDatabase() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            try await Self.withTable(client) { table in
                let oid = try await Self.oid(client, table)
                _ = try await client.query("DELETE FROM \(table) WHERE id <= 2")
                #expect(Self.quietTag(try await client.query("VACUUM SORT ONLY"), "SORT ONLY") == "VACUUM")
                #expect(try await Self.vacuums(client, oid) == ["Sort Skipped f"])
                #expect(try await Front.row(client, "SELECT count(*) FROM \(table)") == ["38"])

                _ = try await client.query("BEGIN")
                let inBlock = try await client.query("VACUUM DELETE ONLY \(table)")
                #expect(Rewriter.error(inBlock)?.value("C") == "25001" && Rewriter.status(inBlock) == "E")
                _ = try await client.query("ROLLBACK")
                let several = try await client.query("SELECT 1; VACUUM SORT ONLY \(table)")
                #expect(Rewriter.error(several)?.message == "VACUUM cannot run inside a transaction block")
                #expect(try await Self.vacuums(client, oid) == ["Sort Skipped f"])
            }
        }
    }

    // MARK: ANALYZE

    @Test("ANALYZE analyzes a table never analyzed, with every column for want of predicate columns, then skips it until 10% of its rows change, or always analyzes it at a threshold of 0, in a block too; STL_ANALYZE and SYS_ANALYZE_HISTORY have each; stats_off falls")
    func analyzeThreshold() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let admin = try await Self.signedIn("puggle_admin")
            defer { admin.close() }
            try await Self.withTable(client) { table in
                let oid = try await Self.oid(client, table)
                // The server adds a session's changed rows to its counts when the session next waits for a statement at least a
                // second after it last added them; let the client's rows go in before the ANALYZE, which starts the count again.
                try await Task.sleep(for: .milliseconds(1_100))
                _ = try await client.query("SELECT 1")
                #expect(try await Self.tableInfo(admin, table).last == "100.00")
                let first = try await client.query("ANALYZE VERBOSE \(table) PREDICATE COLUMNS")
                #expect(first.compactMap(\.tag) == ["ANALYZE"] && !first.contains { $0.kind == "T" || $0.kind == "D" } && Rewriter.error(first) == nil)
                #expect(Rewriter.infos(first).contains("No predicate columns found for \"\(table)\". Analyzing all columns"), "\(Rewriter.infos(first))")
                #expect(Rewriter.infos(first).count >= 2, "VERBOSE: \(Rewriter.infos(first))")
                #expect(try await Self.tableInfo(admin, table).last != "100.00")

                #expect(Self.quietTag(try await client.query("ANALYZE \(table)"), "again") == "ANALYZE SKIP")
                // 3 of 40 rows changed is under 10%; 3 more, 15%, isn't.
                _ = try await client.query("UPDATE \(table) SET name = 'changed' WHERE id <= 3")
                #expect(Self.quietTag(try await client.query("ANALYZE \(table) ALL COLUMNS"), "3 changed") == "ANALYZE SKIP")
                _ = try await client.query("UPDATE \(table) SET name = 'changed' WHERE id > 37")
                #expect(Self.quietTag(try await client.query("ANALYZE public.\(table)"), "6 changed") == "ANALYZE")

                let block = try await client.query("SET analyze_threshold_percent TO 0; BEGIN; ANALYZE \(table) (id, name); COMMIT")
                #expect(block.compactMap(\.tag) == ["SET", "BEGIN", "ANALYZE", "COMMIT"] && Rewriter.error(block) == nil)
                _ = try await client.query("RESET analyze_threshold_percent")

                let history = try await Front.rows(admin, """
                    SELECT trim(status), is_automatic, analyze_threshold_percent FROM sys_analyze_history
                    WHERE table_id = \(oid) AND is_automatic = 'f' ORDER BY start_time
                    """)
                #expect(history.map { $0.first ?? nil } == ["Full", "Skipped", "Skipped", "Full", "Full"], "\(history)")
                #expect(history.map { $0.last ?? nil } == ["10", "10", "10", "10", "0"], "\(history)")
                let logged = try await Front.rows(admin, "SELECT trim(status) FROM stl_analyze WHERE table_id = \(oid) AND is_background = 'f' ORDER BY starttime")
                #expect(logged.map { $0.first ?? nil } == ["Full", "Skipped", "Skipped", "Full", "Full"], "\(logged)")
                // SYS_ANALYZE_HISTORY is visible only to superusers: the user who analyzed the table sees none of it.
                #expect(try await Front.rows(client, "SELECT status FROM sys_analyze_history WHERE table_id = \(oid)").isEmpty)
            }
        }
    }

    @Test("ANALYZE PREDICATE COLUMNS of a table with a sort key analyzes those columns without a word; a table that doesn't exist fails without a position")
    func analyzePredicates() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            let admin = try await Self.signedIn("puggle_admin")
            defer { admin.close() }
            try await Self.withTable(client, layout: #"{"distkey": "id", "sortkey": ["placed"]}"#) { table in
                let analyzed = try await client.query("ANALYZE \(table) PREDICATE COLUMNS")
                #expect(Self.quietTag(analyzed, "predicate") == "ANALYZE")
                let history = try await Front.rows(admin, "SELECT trim(status) FROM sys_analyze_history WHERE table_id = \(try await Self.oid(client, table))")
                #expect(history.compactMap { $0.first ?? nil } == ["PredicateColumn"], "\(history)")
            }
            let missing = try await client.query("ANALYZE maint_live_missing")
            #expect(Rewriter.error(missing)?.value("C") == "42P01" && Rewriter.error(missing)?.message == "relation \"maint_live_missing\" does not exist")
            #expect(Rewriter.error(missing)?.value("P") == nil && Rewriter.error(missing)?.value("W") == nil && Rewriter.status(missing) == "I")
            let syntax = try await client.query("ANALYZE maint_live_missing PREDICATE")
            #expect(Rewriter.error(syntax)?.value("C") == "42601" && Rewriter.error(syntax)?.value("P") == "28")
        }
    }

    // MARK: ANALYZE COMPRESSION

    @Test("ANALYZE COMPRESSION suggests an encoding and its estimated reduction for each column, N/A for a column left out, tagged ANALYZE COMPRESSION; COMPROWS needs a table and its range; in a block it locks the table to the end of the transaction")
    func analyzeCompression() async throws {
        try await Self.inOwnDatabase {
            let client = try await Self.signedIn()
            defer { client.close() }
            try await Self.withTable(client, layout: #"{"encodings": {"id": "raw", "name": "raw", "placed": "raw"}}"#) { table in
                let suggested = try await client.query("ANALYZE COMPRESSION public.\(table) COMPROWS 1000")
                #expect(try Rewriter.columns(suggested).map(\.name) == ["Table", "Column", "Encoding", "Est_reduction_pct"])
                let rows = suggested.compactMap(\.values)
                #expect(rows.map { $0[1] } == ["id", "name", "placed"] && rows.allSatisfy { $0[0] == table }, "\(rows)")
                #expect(rows.allSatisfy { ["az64", "bytedict", "zstd", "lzo", "raw", "runlength", "delta", "delta32k", "mostly8", "mostly16", "mostly32", "text255", "text32k"]
                        .contains($0[2] ?? "") }, "\(rows)")
                #expect(rows.allSatisfy { ($0[3] ?? "").range(of: #"^\d{1,2}\.\d{2}$"#, options: .regularExpression) != nil }, "\(rows)")
                #expect(suggested.compactMap(\.tag) == ["ANALYZE COMPRESSION"] && Rewriter.status(suggested) == "I")

                let chosen = try await client.query("ANALYZE COMPRESSION \(table) (name)").compactMap(\.values)
                #expect(chosen.map { [$0[1], $0[2], $0[3]] } .filter { $0[0] != "name" } == [["id", "N/A", "0.00"], ["placed", "N/A", "0.00"]], "\(chosen)")

                let noTable = try await client.query("ANALYZE COMPRESSION COMPROWS 1000")
                #expect(Rewriter.error(noTable)?.value("C") == "42601" && Rewriter.error(noTable)?.message == "COMPROWS requires a table name")
                let range = try await client.query("ANALYZE COMPRESSION \(table) COMPROWS 999")
                #expect(Rewriter.error(range)?.value("C") == "22023" && Rewriter.error(range)?.message == "COMPROWS must be between 1000 and 1000000000")

                // Inside a block the table stays locked until COMMIT: another session's read waits for it.
                let locked = try await client.query("BEGIN; ANALYZE COMPRESSION \(table)")
                #expect(Rewriter.error(locked) == nil && Rewriter.status(locked) == "T")
                let reader = try await Self.signedIn("puggle_admin")
                defer { reader.close() }
                let waited = try await reader.query("SET statement_timeout TO 1000; SELECT count(*) FROM public.\(table)")
                #expect(Rewriter.error(waited)?.value("C") == "57014", "\(Rewriter.error(waited)?.message ?? "the read didn't wait")")
                _ = try await client.query("COMMIT")
                #expect(try await Front.row(reader, "SET statement_timeout TO 0; SELECT count(*) FROM public.\(table)") == ["40"])
            }
        }
    }
}
