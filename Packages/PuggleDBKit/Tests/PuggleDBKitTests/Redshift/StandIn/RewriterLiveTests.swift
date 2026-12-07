import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's SQL rewriter at the run's fronts, over its PostgreSQL server: settings, TRUNCATE's commits, statements
/// that can't run in a transaction block, PostgreSQL's own commands and syntax, Redshift's functions, leader-node
/// refusals, and the views a Serverless workgroup doesn't have, with the statements PuggleDB itself sends a workgroup.
@Suite("Live: Redshift stand-in rewriter", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftStandInRewriterLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Client = RedshiftStandInTestClient

    /// puggle signed in to an endpoint's front (the cluster's unless told otherwise).
    static func signedIn(_ endpoint: String = Front.cluster) async throws -> Client {
        try await Front.signedIn(endpoint).client
    }

    /// The ErrorResponse a text ended with.
    static func error(_ messages: [RedshiftStandInWireMessage]) -> RedshiftStandInWireNotice? {
        messages.first { $0.kind == "E" }?.notice
    }

    /// The INFO notices before a text's results.
    static func infos(_ messages: [RedshiftStandInWireMessage]) -> [String] {
        messages.compactMap(\.notice).filter { $0.severity == "INFO" }.map(\.message)
    }

    /// The columns of a text's first RowDescription.
    static func columns(_ messages: [RedshiftStandInWireMessage]) throws -> [RedshiftStandInTestColumn] {
        try RedshiftStandInTestColumn.read(try #require(messages.first { $0.kind == "T" }), level: 0)
    }

    /// The transaction status of a text's ReadyForQuery.
    static func status(_ messages: [RedshiftStandInWireMessage]) -> Character? {
        guard let ready = messages.last, ready.kind == "Z", let byte = ready.body.first else { return nil }
        return Character(Unicode.Scalar(byte))
    }

    /// A table of puggle's own in dev's public schema, with an integer column `a` holding `rows`.
    static func table(_ client: Client, rows: [Int]) async throws -> String {
        let name = "rw_live_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        let made = try await client.query("CREATE TABLE \(name) (a integer)")
        try #require(error(made) == nil, "\(error(made)?.message ?? "")")
        try await fill(client, name, rows: rows)
        return name
    }

    static func fill(_ client: Client, _ table: String, rows: [Int]) async throws {
        guard !rows.isEmpty else { return }
        let filled = try await client.query("INSERT INTO \(table) VALUES " + rows.map { "(\($0))" }.joined(separator: ", "))
        try #require(error(filled) == nil, "\(error(filled)?.message ?? "")")
    }

    static func count(_ client: Client, _ table: String) async throws -> String? {
        try await Front.row(client, "SELECT count(*) FROM \(table)").first ?? nil
    }

    @Test("SET, SHOW and RESET of Redshift's parameters: values kept and shown in a column named after them, values Redshift refuses refused, RESET ALL back to the defaults; quoted names keep their case only while enable_case_sensitive_identifier is on")
    func settings() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let set = try await client.query("SET query_group TO 'live-rewriter'")
        #expect(Self.error(set) == nil && set.compactMap(\.tag) == ["SET"])
        let shown = try await client.query("SHOW query_group")
        #expect(try Self.columns(shown).map(\.name) == ["query_group"] && shown.compactMap(\.values) == [["live-rewriter"]])
        #expect(shown.compactMap(\.tag) == ["SHOW"])
        #expect(try await Front.row(client, "SELECT current_setting('query_group')") == ["live-rewriter"])
        #expect(try await Front.row(client, "SET analyze_threshold_percent TO 0.5; SHOW analyze_threshold_percent") == ["0.5"])

        let range = try await client.query("SET wlm_query_slot_count TO 51")
        #expect(Self.error(range)?.value("C") == "22023")
        #expect(Self.error(range)?.message == "51 is outside the valid range for parameter \"wlm_query_slot_count\" (1 .. 50)")
        let unknown = try await client.query("SHOW foo")
        #expect(Self.error(unknown)?.value("C") == "42704" && Self.error(unknown)?.message == "unrecognized configuration parameter \"foo\"")

        let reset = try await client.query("RESET ALL")
        #expect(Self.error(reset) == nil && reset.compactMap(\.tag) == ["RESET"])
        #expect(try await Front.row(client, "SHOW query_group") == ["unset"])
        let all = try await Front.rows(client, "SHOW ALL")
        #expect(all.count == RedshiftStandInRules.parameters.count && all.contains(["query_group", "unset"]) && all.contains(["analyze_threshold_percent", "10"]))

        _ = try await client.query("SET enable_case_sensitive_identifier TO on")
        #expect(Self.error(try await client.query("CREATE TEMP TABLE \"LiveCase\" (a integer)")) == nil)
        #expect(try await Front.row(client, "SELECT count(*) FROM pg_class WHERE relname = 'LiveCase'") == ["1"])
        _ = try await client.query("SET enable_case_sensitive_identifier TO off")
        #expect(Self.error(try await client.query("CREATE TEMP TABLE \"LiveFold\" (a integer)")) == nil)
        #expect(try await Front.row(client, "SELECT count(*) FROM pg_class WHERE relname = 'livefold'") == ["1"])
    }

    @Test("TRUNCATE commits the transaction it runs in: after it, a ROLLBACK undoes neither it nor the rows inserted before it, in a block, in a text of several statements and in the extended protocol")
    func truncateCommits() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = try await Self.table(client, rows: [1, 2, 3])

        _ = try await client.query("BEGIN")
        _ = try await client.query("INSERT INTO \(table) VALUES (4)")
        let truncated = try await client.query("TRUNCATE \(table)")
        #expect(truncated.map(\.kind) == ["C", "Z"] && truncated.first?.tag == "TRUNCATE TABLE")
        _ = try await client.query("ROLLBACK")
        #expect(try await Self.count(client, table) == "0")

        try await Self.fill(client, table, rows: [1, 2, 3])
        let several = try await client.query("INSERT INTO \(table) VALUES (5); TRUNCATE \(table); INSERT INTO \(table) VALUES (6); SELECT 1/0")
        #expect(Self.error(several)?.value("C") == "22012")
        #expect(several.compactMap(\.tag) == ["INSERT 0 1", "TRUNCATE TABLE", "INSERT 0 1"])
        #expect(try await Self.count(client, table) == "0")

        try await Self.fill(client, table, rows: [1, 2, 3])
        _ = try await client.query("BEGIN")
        _ = try await client.query("INSERT INTO \(table) VALUES (9)")
        try await client.send(RedshiftStandInWire.parse(name: "", sql: "TRUNCATE \(table)", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                              RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
        let extended = try await client.readUntilReady()
        #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"] && extended.compactMap(\.tag) == ["TRUNCATE TABLE"])
        _ = try await client.query("ROLLBACK")
        #expect(try await Self.count(client, table) == "0")
        _ = try await client.query("DROP TABLE \(table)")
    }

    @Test("VACUUM of a table of the user's own runs in Redshift's forms, quietly, and is refused inside a transaction block or a text of several statements; PostgreSQL's own commands are refused in Redshift's words")
    func commands() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = try await Self.table(client, rows: [3, 1, 2])

        for form in ["SORT ONLY \(table) TO 75 PERCENT", "FULL \(table)", "DELETE ONLY \(table) BOOST", "REINDEX \(table) FORCE",
                     "\(table) TO 100 PERCENT BOOST FORCE"] {
            let vacuumed = try await client.query("VACUUM " + form)
            #expect(vacuumed.map(\.kind) == ["C", "Z"] && vacuumed.first?.tag == "VACUUM", "\(form): \(vacuumed.compactMap(\.notice).map(\.message))")
        }
        // The page's example of a VACUUM that fails.
        let reindex = "vacuum reindex \(table) to 75 percent"
        let threshold = try await client.query(reindex)
        #expect(Self.error(threshold)?.value("C") == "42601" && Self.error(threshold)?.message == "syntax error at or near \"to\"")
        #expect(Self.error(threshold)?.value("P") == String(reindex.count - "to 75 percent".count + 1) && Self.status(threshold) == "I")

        _ = try await client.query("BEGIN")
        let inBlock = try await client.query("VACUUM \(table)")
        #expect(Self.error(inBlock)?.value("C") == "25001" && Self.error(inBlock)?.message == "VACUUM cannot run inside a transaction block")
        #expect(Self.status(inBlock) == "E")
        _ = try await client.query("ROLLBACK")
        let several = try await client.query("SELECT 1; VACUUM \(table)")
        #expect(several.compactMap(\.values) == [["1"]] && several.compactMap(\.tag) == ["SELECT"], "\(several.map(\.kind))")
        #expect(Self.error(several)?.value("C") == "25001" && Self.status(several) == "I")

        let index = try await client.query("CREATE INDEX rw_index ON \(table) (a)")
        #expect(Self.error(index)?.value("C") == "0A000" && Self.error(index)?.message == "CREATE INDEX is not supported")
        #expect(Self.error(index)?.value("W") == nil)
        let later = try await client.query("SELECT 1; CREATE EXTENSION hstore")
        #expect(later.map(\.kind) == ["E", "Z"])
        #expect(Self.error(later)?.value("C") == "42601" && Self.error(later)?.message == "syntax error at or near \"EXTENSION\"")
        #expect(Self.error(later)?.value("P") == "18")
        let copy = try await client.query("COPY \(table) FROM 's3://puggledb-test-data/puggledb/none.csv' IAM_ROLE 'arn:aws:iam::123456789012:role/puggledb-copy' CSV")
        #expect(Self.error(copy)?.value("C") == "XX000" && Self.error(copy)?.message == "The specified S3 prefix 'puggledb/none.csv' does not exist")
        let stdin = try await client.query("COPY \(table) FROM STDIN")
        #expect(Self.error(stdin)?.value("C") == "XX000")
        _ = try await client.query("DROP TABLE \(table)")
    }

    @Test("Redshift's functions run as Redshift's: NVL, NVL2, DECODE matching NULL, CONVERT, LISTAGG, DATEDIFF and DATEADD with bare date parts, SYSDATE and GETDATE as timestamps, integer AVG, TOP, MINUS and # temporary tables, with Redshift's column names")
    func functions() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = try await Self.table(client, rows: [1, 2, 3])

        let nvl = try await client.query("SELECT NVL(NULL, 2), DECODE(NULL, NULL, 'null matched', 'no'), NVL2(NULL, 'set', 'unset'), CONVERT(integer, '42') + 1")
        #expect(Self.error(nvl) == nil)
        #expect(try Self.columns(nvl).prefix(2).map(\.name) == ["coalesce", "case"])
        #expect(nvl.compactMap(\.values) == [["2", "null matched", "unset", "43"]])
        let dates = try await client.query("SELECT SYSDATE, GETDATE()")
        #expect(try Self.columns(dates).map(\.name) == ["timestamp", "timestamp"] && Self.columns(dates).map(\.typeOID) == [1114, 1114])
        #expect(try await Front.row(client, "SELECT DATEDIFF(day, '2026-01-01'::date, '2026-01-31'::date)") == ["30"])
        #expect(try await Front.row(client, "SELECT DATEADD(day, 1, '2026-01-01'::date)").first??.hasPrefix("2026-01-02") == true)
        #expect(try await Front.row(client, "SELECT LISTAGG(x, ',') WITHIN GROUP (ORDER BY x) FROM (SELECT 'b' AS x UNION ALL SELECT 'a') s") == ["a,b"])
        #expect(try await Front.row(client, "SELECT AVG(a) FROM \(table)") == ["2"])
        #expect(try await Front.rows(client, "SELECT TOP 2 a FROM \(table) ORDER BY a") == [["1"], ["2"]])
        #expect(try await Front.rows(client, "SELECT a FROM \(table) MINUS SELECT a FROM \(table) WHERE a > 1") == [["1"]])
        #expect(try await Front.row(client, "SELECT version()").first??.contains("Redshift") == true)
        let temporary = try await client.query("CREATE TEMP TABLE #rw_stage (a integer); INSERT INTO #rw_stage VALUES (7); SELECT a FROM #rw_stage")
        #expect(Self.error(temporary) == nil && temporary.compactMap(\.values) == [["7"]])
        _ = try await client.query("DROP TABLE \(table)")
    }

    @Test("A query on user tables refuses leader-node-only functions with an INFO per function and Redshift's error, SUBSTR with its hint and IS DISTINCT FROM; alone they run; syntax PostgreSQL added later is refused")
    func refusals() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = try await Self.table(client, rows: [1])

        let schema = try await client.query("SELECT current_schema(), a FROM \(table)")
        #expect(Self.infos(schema) == ["Function \"current_schema()\" not supported."])
        #expect(Self.error(schema)?.value("C") == "0A000")
        #expect(Self.error(schema)?.message == "Specified types or functions (one per INFO message) not supported on Redshift tables.")
        #expect(Self.error(schema)?.value("W") == nil && Self.error(schema)?.value("q") == nil)
        let now = try await client.query("INSERT INTO \(table) VALUES (extract(day from now()))")
        #expect(Self.infos(now) == ["Function \"now()\" not supported."] && Self.error(now)?.value("C") == "0A000")
        #expect(try await Front.row(client, "SELECT current_schema()") == ["public"])

        let substr = try await client.query("SELECT SUBSTR('redshift', 1, 3), a FROM \(table)")
        #expect(Self.error(substr)?.message == "SUBSTR() function is not supported (Hint: use SUBSTRING instead)")
        #expect(try await Front.row(client, "SELECT SUBSTRING('redshift', 1, 3), a FROM \(table)") == ["red", "1"])
        let distinct = try await client.query("SELECT a FROM \(table) WHERE a IS DISTINCT FROM 2")
        #expect(Self.error(distinct)?.message == "IS DISTINCT FROM is not supported")

        let returning = try await client.query("INSERT INTO \(table) VALUES (2) RETURNING a")
        #expect(Self.error(returning)?.value("C") == "42601" && Self.error(returning)?.message == "syntax error at or near \"RETURNING\"")
        #expect(try await Self.count(client, table) == "1")
        _ = try await client.query("DROP TABLE \(table)")
    }

    @Test("SHOW's commands for objects read the stand-in's functions, tagged SHOW: a table, its columns and the statement that makes it; a syntax error, a LIMIT out of range and a gap in their words; another database's schemas read there when the SHOW is alone, refused beside other statements")
    func showCommands() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = try await Self.table(client, rows: [1])
        let tables = try await client.query("SHOW TABLES FROM SCHEMA dev.public LIKE '\(table)'")
        #expect(Self.error(tables) == nil && tables.compactMap(\.tag) == ["SHOW"])
        #expect(try Self.columns(tables).map(\.name).prefix(6) == ["database_name", "schema_name", "table_name", "table_type", "table_acl", "remarks"])
        #expect(tables.compactMap(\.values).map { Array($0.prefix(4)) } == [["dev", "public", table, "TABLE"]])
        let columns = try await Front.rows(client, "show columns from table public.\(table)")
        #expect(columns.map { Array($0.prefix(5)) } == [["dev", "public", table, "a", "1"]])
        let made = try await Front.row(client, "SHOW TABLE \(table)")
        #expect(made.first??.hasPrefix("CREATE TABLE public.\(table) (") == true, "\(made)")
        let grants = try await client.query("SHOW GRANTS ON TABLE public.\(table) FOR puggle")
        #expect(Self.error(grants) == nil && grants.compactMap(\.tag) == ["SHOW"], "\(Self.error(grants)?.message ?? "")")
        #expect(try await Front.rows(client, "SHOW DATABASES LIKE 'dev'").map { $0.first ?? nil } == ["dev"])

        let syntax = try await client.query("SHOW TABLES FROM public")
        #expect(Self.error(syntax)?.value("C") == "42601" && Self.error(syntax)?.message == "syntax error at or near \"public\"")
        #expect(Self.error(syntax)?.value("P") == "18" && Self.status(syntax) == "I")
        let limit = try await client.query("SHOW DATABASES LIMIT 10001")
        #expect(Self.error(limit)?.value("C") == "22023" && limit.compactMap(\.values).isEmpty)
        let gap = try await client.query("SHOW MODEL ALL")
        #expect(Self.error(gap)?.value("C") == "0A000" && Self.error(gap)?.message == "The local Redshift stand-in doesn't support SHOW MODEL.")
        _ = try await client.query("DROP TABLE \(table)")

        let database = "puggledb_t_show_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        try await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("CREATE DATABASE \(database)")
        do {
            let schemas = try await client.query("SHOW SCHEMAS FROM DATABASE \(database) LIKE 'public'")
            #expect(Self.error(schemas) == nil && schemas.compactMap(\.tag) == ["SHOW"], "\(Self.error(schemas)?.message ?? "")")
            #expect(schemas.compactMap(\.values).map { Array($0.prefix(2)) } == [[database, "public"]])
            let besides = try await client.query("SELECT 1; SHOW SCHEMAS FROM DATABASE \(database)")
            #expect(Self.error(besides)?.value("C") == "0A000")
            #expect(Self.error(besides)?.message == "The local Redshift stand-in doesn't support reading database \"\(database)\" from a connection to database \"dev\".")
            let missing = try await client.query("SHOW SCHEMAS FROM DATABASE \(database)_missing")
            #expect(Self.error(missing)?.value("C") == "3D000" && Self.status(missing) == "I", "\(Self.error(missing)?.message ?? "")")
        } catch {
            try? await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
            throw error
        }
        try await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
    }

    @Test("A Serverless workgroup has no STL, STV, SVL or SVCS views, nor the SVV views AWS marks provisioned-only, while the cluster has them; the statements PuggleDB sends a workgroup still run there")
    func serverlessViews() async throws {
        let workgroup = try await Self.signedIn(Front.workgroup)
        defer { workgroup.close() }
        for view in ["stl_query", "stl_load_errors", "stl_vacuum", "stv_node_storage_capacity", "stv_recents", "svl_qlog", "svv_vacuum_progress",
                     "svv_vacuum_summary"] {
            let messages = try await workgroup.query("SELECT count(*) FROM \(view)")
            #expect(Self.error(messages)?.value("C") == "42P01" && Self.error(messages)?.message == "relation \"\(view)\" does not exist", "\(view)")
        }
        let puggleDB = [
            RedshiftS3Runs.loadErrorsSQL(for: .serverless), RedshiftS3Runs.lastCopyCountSQL, RedshiftHealthStorage.serverlessDaysSQL,
            RedshiftHealthStorage.serverlessStorageSQL, RedshiftHealthVacuum.historySQL(), RedshiftHealthTables.listSQL(), RedshiftHealthAnalyze.historySQL(),
            RedshiftHealthRecommendations.listSQL, RedshiftOpsLocks.transactionsSQL, RedshiftOpsRunning.queriesSQL(), RedshiftOpsRunning.historySessionsSQL,
            RedshiftOpsViewer.sql, "SELECT count(*) FROM sys_query_history", "SELECT count(*) FROM svv_table_info",
        ]
        for sql in puggleDB {
            let messages = try await workgroup.query(sql)
            #expect(Self.error(messages) == nil, "\(sql): \(Self.error(messages)?.message ?? "")")
        }

        let cluster = try await Self.signedIn()
        defer { cluster.close() }
        for view in ["stl_query", "stv_recents", "svl_qlog", "svv_vacuum_summary"] {
            let messages = try await cluster.query("SELECT count(*) FROM \(view)")
            #expect(Self.error(messages) == nil, "\(view): \(Self.error(messages)?.message ?? "")")
        }
    }
}
