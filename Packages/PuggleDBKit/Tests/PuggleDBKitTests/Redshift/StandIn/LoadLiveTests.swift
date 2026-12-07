import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The run's stand-in (`redshift-standin`, started by `rs-run.sh`): its Amazon S3 at the fake AWS endpoint, and what
/// rs-run.sh exports for it.
@Suite("Live: Redshift stand-in Amazon S3", .enabled(if: RedshiftLive.awsURL != nil && RedshiftLive.credentials != nil), .timeLimit(.minutes(3)))
struct RedshiftStandInS3LiveTests {
    typealias S3 = RedshiftStandInAWSS3Tests

    @Test("The run's stand-in serves Amazon S3 at its fake AWS endpoint with the test keys: an object put under the test location is listed, read back and deleted; rs-run.sh exports the test location and the COPY role, which the JSON line carries too")
    func objects() async throws {
        let url = try #require(RedshiftLive.awsURL)
        let credentials = try #require(RedshiftLive.credentials)
        let aws = try #require(RedshiftLive.aws)
        let environment = ProcessInfo.processInfo.environment
        #expect(environment["PUGGLEDB_LIVE_REDSHIFT_S3"] == "s3://puggledb-test-data/puggledb/")
        #expect(environment["PUGGLEDB_LIVE_REDSHIFT_COPY_ROLE"] == "arn:aws:iam::123456789012:role/puggledb-copy")
        #expect(aws.s3Location == environment["PUGGLEDB_LIVE_REDSHIFT_S3"] && aws.copyRoleARN == environment["PUGGLEDB_LIVE_REDSHIFT_COPY_ROLE"])
        let key = "puggledb/live-s3-\(UUID().uuidString.lowercased()).csv"
        let path = "/\(RedshiftStandInS3Store.testBucket)/\(key)"
        let put = try await S3.s3(at: url, "PUT", path, body: Data("1,one\n".utf8), credentials: credentials, region: aws.region)
        #expect(put.status == 200)
        let list = try await S3.s3(at: url, "GET", "/\(RedshiftStandInS3Store.testBucket)", query: [("list-type", "2"), ("prefix", key)],
                                   credentials: credentials, region: aws.region)
        #expect(S3.values("Key", in: list.text) == [key])
        let get = try await S3.s3(at: url, "GET", path, credentials: credentials, region: aws.region)
        #expect(get.status == 200 && get.text == "1,one\n")
        let delete = try await S3.s3(at: url, "DELETE", path, credentials: credentials, region: aws.region)
        #expect(delete.status == 204)
        let gone = try await S3.s3(at: url, "HEAD", path, credentials: credentials, region: aws.region)
        #expect(gone.status == 404)
        let denied = try await S3.s3(at: url, "GET", "/\(RedshiftStandInS3Store.privateBucket)", query: [("list-type", "2")], credentials: credentials,
                                     region: aws.region)
        #expect(denied.status == 403 && S3.values("Code", in: denied.text) == ["AccessDenied"])
    }
}

// MARK: - The loader against the run's PostgreSQL

/// The loader in the test process over the run's PostgreSQL server (`PUGGLEDB_LIVE_REDSHIFT_BACKEND`), as the fronts
/// run it: COPY and UNLOAD on a session's own connection, signed in as a login role of the test's own that isn't a
/// superuser, in the session's transaction; Amazon S3 in memory; the load history written as the server's superuser.
@Suite("Live: Redshift stand-in loader", .enabled(if: RedshiftLive.hasBackend), .serialized, .timeLimit(.minutes(5)))
struct RedshiftStandInLoaderLiveTests {
    typealias Support = RedshiftStandInLoadTestSupport

    /// One test's session: its role, its tables in dev, its connection, and a loader over an in-memory Amazon S3.
    final class World: Sendable {
        /// What a COPY or UNLOAD gave: its result, or the client's refusal.
        struct Outcome: Sendable {
            var queryID: Int64
            var result: RedshiftStandInLoadResult?
            var refusal: RedshiftStandInRefusal?
        }

        static let password = "Load-Test-1"
        static let bucket = RedshiftStandInS3Store.testBucket

        let backend: RedshiftStandInBackend
        let link: RedshiftStandInBackendLink
        let role: String
        let suffix: String
        let host: RedshiftStandInAWSMemoryHost
        let loader: RedshiftStandInLoader
        private let state = OSAllocatedUnfairLock(initialState: (status: UInt8(ascii: "I"), queries: [Int64](), tables: [String]()))

        private init(backend: RedshiftStandInBackend, link: RedshiftStandInBackendLink, role: String, suffix: String, host: RedshiftStandInAWSMemoryHost,
                     loader: RedshiftStandInLoader) {
            self.backend = backend
            self.link = link
            self.role = role
            self.suffix = suffix
            self.host = host
            self.loader = loader
        }

        /// Makes a login role of the test's own and signs it in to dev.
        static func make() async throws -> World {
            let server = try #require(RedshiftLive.backendURL.flatMap(RedshiftStandInConfiguration.Backend.init(url:)))
            let configuration = try #require(RedshiftLive.standInConfiguration())
            let backend = RedshiftStandInBackend(server: server)
            let suffix = String(UInt32.random(in: 0 ... .max), radix: 36)
            let role = "puggledb_t_load_" + suffix
            do {
                try await backend.withLink(to: "dev") { _ = try await $0.run("CREATE ROLE \(role) LOGIN PASSWORD '\(password)'") }
                let link = try await RedshiftStandInBackendLink.open(host: server.host, port: server.port, user: role, password: password, database: "dev")
                let host = RedshiftStandInAWSMemoryHost(controlPlane: RedshiftStandInControlPlane(configuration: configuration))
                return World(backend: backend, link: link, role: role, suffix: suffix, host: host,
                             loader: RedshiftStandInLoader(configuration: configuration, host: host))
            } catch {
                _ = try? await backend.withLink(to: "dev") { try await $0.run("DROP ROLE IF EXISTS \(role)") }
                await backend.close()
                throw error
            }
        }

        /// Runs `body` in a world of its own, dropping it afterwards whatever happened.
        static func with(_ body: (World) async throws -> Void) async throws {
            let world = try await make()
            do {
                try await body(world)
            } catch {
                await world.close()
                throw error
            }
            await world.close()
        }

        /// A table's name in this test: `puggledb_t_<name>_<suffix>`.
        func name(_ table: String) -> String {
            "puggledb_t_\(table)_\(suffix)"
        }

        /// The key of `path` under this test's place in the test bucket.
        func key(_ path: String) -> String {
            "puggledb/live-load-\(suffix)/\(path)"
        }

        /// `path`'s `s3://` location.
        func location(_ path: String) -> String {
            "s3://\(Self.bucket)/" + key(path)
        }

        /// Puts `text` at `path`, GZIP-compressed when asked.
        func put(_ text: String, at path: String, gzip: Bool = false) {
            let data = Data(text.utf8)
            host.objectStore.put(gzip ? RedshiftStandInGzip.gzip(data) : data, bucket: Self.bucket, key: key(path))
        }

        /// The object at `path` as text; nil when there's none.
        func object(_ path: String) -> String? {
            host.objectStore.object(bucket: Self.bucket, key: key(path)).map { String(decoding: $0.data, as: UTF8.self) }
        }

        /// The paths of the objects whose paths start with `path`.
        func paths(_ path: String) -> [String] {
            host.objectStore.keys(bucket: Self.bucket, prefix: key(path)).map { String($0.dropFirst(key("").count)) }
        }

        /// Runs SQL as the server's superuser in dev.
        @discardableResult
        func onServer(_ sql: String) async throws -> [RedshiftStandInRows] {
            try await backend.withLink(to: "dev") { try await $0.run(sql) }
        }

        /// Makes the table `table` (`columns` its definition, `rows` its first VALUES) as the superuser, which the
        /// test's role may read and write unless `grant` says not.
        func table(_ table: String, _ columns: String, rows: String? = nil, grant: Bool = true) async throws {
            let name = name(table)
            state.withLock { $0.tables.append(name) }
            var sql = "CREATE TABLE \(name) (\(columns))"
            if grant { sql += "; GRANT SELECT, INSERT, UPDATE, DELETE ON \(name) TO \(role)" }
            if let rows { sql += "; INSERT INTO \(name) VALUES \(rows)" }
            try await onServer(sql)
        }

        /// Runs SQL on the session's connection, keeping its transaction status as ReadyForQuery reports it.
        @discardableResult
        func sql(_ text: String) async throws -> [RedshiftStandInRows] {
            do {
                let rows = try await link.run(text)
                let word = text.split(separator: " ").first?.uppercased() ?? ""
                state.withLock { state in
                    if ["BEGIN", "START"].contains(word) { state.status = UInt8(ascii: "T") }
                    if ["COMMIT", "ROLLBACK", "END", "ABORT"].contains(word) { state.status = UInt8(ascii: "I") }
                }
                return rows
            } catch {
                failBlock()
                throw error
            }
        }

        /// The rows of a query on the session's connection.
        func rows(_ text: String) async throws -> [[String?]] {
            try await sql(text).last?.rows ?? []
        }

        private func failBlock() {
            state.withLock { if $0.status != UInt8(ascii: "I") { $0.status = UInt8(ascii: "E") } }
        }

        /// Runs a COPY or an UNLOAD as a front runs it, with a query ID of its own.
        func load(_ statement: RedshiftStandInLoadStatement, deployment: RedshiftDeployment = .provisioned) async throws -> Outcome {
            let queryID = Int64.random(in: 1_000_000_000..<2_000_000_000)
            var session = RedshiftStandInSQLSession(user: role, database: "dev", deployment: deployment, processID: link.processID)
            session.transactionStatus = state.withLock { state in
                state.queries.append(queryID)
                return state.status
            }
            let link = link
            do {
                let result = try await loader.run(statement, session: session, target: deployment == .serverless ? "puggledb-wg" : "puggledb-test",
                                                  queryID: queryID, backend: backend, connection: { try await link.run($0) })
                return Outcome(queryID: queryID, result: result)
            } catch let refusal as RedshiftStandInRefusal {
                failBlock()
                return Outcome(queryID: queryID, refusal: refusal)
            }
        }

        /// A COPY into this test's `table` from `path`, with IAM_ROLE `role`.
        func copy(_ table: String, columns: [String]? = nil, from path: String, role: String = "default",
                  options: [RedshiftStandInLoadOption] = []) -> RedshiftStandInLoadStatement {
            RedshiftStandInLoadStatement(kind: .copy, table: name(table), columns: columns, location: location(path),
                                         authorization: [Support.option("IAM_ROLE", role)], options: options, logText: "COPY \(name(table))")
        }

        /// An UNLOAD of `query` to `path`, with IAM_ROLE `role`.
        func unload(_ query: String, to path: String, role: String = "default", options: [RedshiftStandInLoadOption] = []) -> RedshiftStandInLoadStatement {
            RedshiftStandInLoadStatement(kind: .unload, query: query, location: location(path), authorization: [Support.option("IAM_ROLE", role)],
                                         options: options, logText: "UNLOAD")
        }

        /// Drops what the test made: its history, its tables and its role.
        func close() async {
            let (queries, tables) = state.withLock { ($0.queries, $0.tables) }
            await link.close()
            var cleanup: [String] = []
            if !queries.isEmpty {
                let list = queries.map(String.init).joined(separator: ", ")
                cleanup += ["DELETE FROM pg_standin.load_errors WHERE query_id IN (\(list))", "DELETE FROM pg_standin.load_history WHERE query_id IN (\(list))"]
                for table in ["pg_standin.load_files", "pg_standin.unload_history", "pg_standin.unload_files"] {
                    cleanup.append(RedshiftStandInLoadSQL.ifTableExists(table, "DELETE FROM \(table) WHERE query_id IN (\(list))"))
                }
            }
            cleanup += tables.map { "DROP TABLE IF EXISTS \($0)" } + ["DROP OWNED BY \(role)", "DROP ROLE IF EXISTS \(role)"]
            for sql in cleanup { _ = try? await onServer(sql) }
            await backend.close()
        }
    }

    static let sales = "id bigint, note varchar(256), amount decimal(18,2), flag boolean, born date"
    static let salesRows = "(1, 'it''s', 12.50, true, '2024-03-01'), (2, E'back\\\\slash é', -0.25, false, '1999-12-31'), (3, NULL, NULL, NULL, NULL)"

    @Test("UNLOAD writes a table as CSV with a header and a manifest: NULL empty, booleans t and f, decimals and dates as the server writes them, quotes only where CSV needs them; COPY reads it back through the manifest with IGNOREHEADER and EMPTYASNULL, NOLOAD first, and the tables match (dg/r_UNLOAD.html, dg/r_COPY.html, dg/loading-data-files-using-manifest.html)")
    func unloadAndCopyBack() async throws {
        try await World.with { world in
            try await world.table("src", Self.sales, rows: Self.salesRows + ", (4, 'a,b \"c\"', 0, true, '2000-01-01')")
            try await world.table("dst", Self.sales)
            let columns = "id, note, amount, flag, born"
            let unloaded = try await world.load(world.unload("SELECT \(columns) FROM \(world.name("src")) ORDER BY id", to: "csv/rows_",
                                                             options: [Support.option("CSV"), Support.option("HEADER"), Support.option("MANIFEST")]))
            let result = try #require(unloaded.result, "\(unloaded.refusal?.message ?? "")")
            #expect(result.commandTag == "UNLOAD" && result.rowCount == 4)
            #expect(result.notices.map(\.message) == ["UNLOAD completed, 4 record(s) unloaded successfully."])
            #expect(world.paths("csv/") == ["csv/rows_0000_part_00", "csv/rows_manifest"])
            let file = "id,note,amount,flag,born\n1,it's,12.50,t,2024-03-01\n2,back\\slash é,-0.25,f,1999-12-31\n3,,,,\n4,\"a,b \"\"c\"\"\",0.00,t,2000-01-01\n"
            #expect(world.object("csv/rows_0000_part_00") == file)
            let manifest = RedshiftStandInLoadSQL.unloadManifest([(world.location("csv/rows_0000_part_00"), file.utf8.count)])
            #expect(world.object("csv/rows_manifest") == String(decoding: manifest, as: UTF8.self))

            let options = [Support.option("CSV"), Support.option("IGNOREHEADER", "1"), Support.option("EMPTYASNULL"), Support.option("MANIFEST")]
            let checked = try await world.load(world.copy("dst", from: "csv/rows_manifest", options: options + [Support.option("NOLOAD")]))
            #expect(checked.result?.rowCount == 0, "\(checked.refusal?.message ?? "")")
            #expect(try await world.rows("SELECT count(*) FROM \(world.name("dst"))") == [["0"]])
            let copied = try await world.load(world.copy("dst", from: "csv/rows_manifest", options: options))
            #expect(copied.result?.commandTag == "COPY" && copied.result?.rowCount == 4, "\(copied.refusal?.message ?? "")")
            #expect(copied.result?.notices.map(\.message) == ["Load into table '\(world.name("dst"))' completed, 4 record(s) loaded successfully."])
            let copiedRows = try await world.rows("SELECT \(columns) FROM \(world.name("dst")) ORDER BY id")
            let sourceRows = try await world.rows("SELECT \(columns) FROM \(world.name("src")) ORDER BY id")
            #expect(copiedRows == sourceRows)
            #expect(copiedRows.count == 4 && copiedRows[2] == ["3", nil, nil, nil, nil])
            let history = try await world.rows("SELECT status, loaded_rows, file_format, source_file_count, error_count FROM sys_load_history "
                                               + "WHERE query_id = \(copied.queryID)")
            #expect(history == [["completed", "4", "csv", "1", "0"]])
        }
    }

    @Test("COPY of GZIP text with a header: NULL AS, DATEFORMAT, and TIMEFORMAT 'auto' values the server checks; blanks kept in VARCHAR (dg/copy-parameters-data-conversion.html, dg/copy-parameters-file-compression.html)")
    func copyText() async throws {
        try await World.with { world in
            try await world.table("people", "id bigint, note varchar(20), born date, seen timestamp")
            world.put("id|note|born|seen\n1|NA|03/01/2024|2024-03-01 12:34:56\n2|two|NA|NA\n3|  three  |12/31/1999|03/01/2024 13:02:00\n",
                      at: "gz/part_00.gz", gzip: true)
            let outcome = try await world.load(world.copy("people", from: "gz/", options: [
                Support.option("IGNOREHEADER", "1"), Support.option("NULL AS", "NA"), Support.option("DATEFORMAT", "MM/DD/YYYY"),
                Support.option("TIMEFORMAT", "auto"), Support.option("GZIP"),
            ]))
            #expect(outcome.result?.rowCount == 3, "\(outcome.refusal?.message ?? "")")
            #expect(try await world.rows("SELECT id, note, born, seen FROM \(world.name("people")) ORDER BY id") == [
                ["1", nil, "2024-03-01", "2024-03-01 12:34:56"], ["2", "two", nil, nil], ["3", "  three  ", "1999-12-31", "2024-03-01 13:02:00"],
            ])
            let history = try await world.rows("SELECT status, loaded_rows, file_format, source_file_count, trim(data_source) FROM sys_load_history "
                                               + "WHERE query_id = \(outcome.queryID)")
            #expect(history == [["completed", "3", "txt", "1", world.location("gz/")]])
        }
    }

    @Test("COPY that hits MAXERROR fails in Redshift's words, loads nothing, and puts the bad row in STL_LOAD_ERRORS for its user; with MAXERROR 5 it loads the rest; the file is an UNLOAD with PARALLEL OFF (dg/copy-parameters-data-load.html, dg/r_STL_LOAD_ERRORS.html)")
    func maxError() async throws {
        try await World.with { world in
            try await world.table("ids", "seq integer, id varchar(10), note varchar(10)", rows: "(1, '1', 'one'), (2, 'abc', 'two'), (3, '3', 'three')")
            try await world.table("n", "id bigint, note varchar(256)")
            let unloaded = try await world.load(world.unload("SELECT id, note FROM \(world.name("ids")) ORDER BY seq", to: "ids/rows_", role: Support.copyRole,
                                                             options: [Support.option("CSV"), Support.option("PARALLEL", "OFF")]))
            #expect(unloaded.result?.rowCount == 3, "\(unloaded.refusal?.message ?? "")")
            #expect(world.paths("ids/") == ["ids/rows_000"])
            #expect(world.object("ids/rows_000") == "1,one\nabc,two\n3,three\n")

            let table = world.name("n")
            let failed = try await world.load(world.copy("n", from: "ids/rows_", options: [Support.option("CSV")]))
            #expect(failed.refusal?.code == "XX000" && failed.result == nil)
            #expect(failed.refusal?.message == "Load into table '\(table)' failed.  Check 'stl_load_errors' system table for details.")
            #expect(try await world.rows("SELECT count(*) FROM \(table)") == [["0"]])
            let stl = "SELECT trim(filename), line_number, trim(colname), trim(type), trim(col_length), position, err_code, trim(err_reason), trim(raw_line), "
                + "trim(raw_field_value), tbl = '\(table)'::regclass::oid::integer FROM stl_load_errors WHERE query = "
            let row: [String?] = [world.location("ids/rows_000"), "2", "id", "int8", "", "0", "1207", "Invalid digit, Value 'a', Pos 0, Type: Long", "abc,two",
                                  "abc", "t"]
            #expect(try await world.rows(stl + String(failed.queryID)) == [row])

            let tolerated = try await world.load(world.copy("n", from: "ids/rows_", options: [Support.option("CSV"), Support.option("MAXERROR", "5")]))
            #expect(tolerated.result?.rowCount == 2, "\(tolerated.refusal?.message ?? "")")
            #expect(tolerated.result?.notices.map(\.message) == [
                "Load into table '\(table)' completed, 2 record(s) loaded successfully.",
                "Load into table '\(table)' completed, 1 record(s) could not be loaded.  Check 'stl_load_errors' system table for details.",
            ])
            #expect(try await world.rows("SELECT id, note FROM \(table) ORDER BY id") == [["1", "one"], ["3", "three"]])
            #expect(try await world.rows(stl + String(tolerated.queryID)) == [row])
            let history = "SELECT status, loaded_rows, error_count FROM sys_load_history WHERE query_id = "
            #expect(try await world.rows(history + String(failed.queryID)) == [["aborted", "0", "1"]])
            #expect(try await world.rows(history + String(tolerated.queryID)) == [["completed", "2", "1"]])
        }
    }

    @Test("On a workgroup a failed COPY names SYS_LOAD_ERROR_DETAIL, which has the bad row under the session's process ID (dg/SYS_LOAD_ERROR_DETAIL.html)")
    func serverlessErrors() async throws {
        try await World.with { world in
            try await world.table("n", "id bigint, note varchar(256)")
            world.put("1,one\nabc,two\n3,three\n", at: "wg/rows_000")
            let failed = try await world.load(world.copy("n", from: "wg/", options: [Support.option("CSV")]), deployment: .serverless)
            #expect(failed.refusal?.message == "Load into table '\(world.name("n"))' failed.  Check 'sys_load_error_detail' system table for details.")
            let detail = "SELECT session_id = pg_backend_pid(), trim(file_name), line_number, trim(column_name), trim(column_type), position, error_code, "
                + "trim(error_message) FROM sys_load_error_detail WHERE query_id = \(failed.queryID)"
            #expect(try await world.rows(detail) == [["t", world.location("wg/rows_000"), "2", "id", "int8", "0", "1207",
                                                      "Invalid digit, Value 'a', Pos 0, Type: Long"]])
        }
    }

    @Test("UNLOAD refuses a destination that has files unless ALLOWOVERWRITE; ESCAPE and FIXEDWIDTH read the columns' types from the server (dg/r_UNLOAD.html)")
    func unloadDestinations() async throws {
        try await World.with { world in
            try await world.table("src", "id bigint, note varchar(256)", rows: "(1, 'one'), (2, 'a|b'), (3, NULL)")
            let query = "SELECT id, note FROM \(world.name("src")) ORDER BY id"
            let csv = [Support.option("CSV")]
            let first = try await world.load(world.unload(query, to: "dest/rows_", role: Support.copyRole, options: csv))
            #expect(first.result?.rowCount == 3, "\(first.refusal?.message ?? "")")
            #expect(world.object("dest/rows_0000_part_00") == "1,one\n2,a|b\n3,\n")
            let again = try await world.load(world.unload(query, to: "dest/rows_", role: Support.copyRole, options: csv))
            #expect(again.refusal?.code == "XX000")
            #expect(again.refusal?.message.hasPrefix("Specified unload destination on S3 is not empty. Consider using a different bucket") == true)
            let overwritten = try await world.load(world.unload(query, to: "dest/rows_", role: Support.copyRole, options: csv + [Support.option("ALLOWOVERWRITE")]))
            #expect(overwritten.result?.rowCount == 3, "\(overwritten.refusal?.message ?? "")")
            let escaped = try await world.load(world.unload(query, to: "escaped/", options: [Support.option("ESCAPE"), Support.option("NULL AS", "\\N")]))
            #expect(escaped.result?.rowCount == 3, "\(escaped.refusal?.message ?? "")")
            #expect(world.object("escaped/0000_part_00") == "1|one\n2|a\\|b\n3|\\N\n")
            let fixed = try await world.load(world.unload(query, to: "fixed/", options: [Support.option("FIXEDWIDTH", "id:2,note:4")]))
            #expect(fixed.result?.rowCount == 3, "\(fixed.refusal?.message ?? "")")
            #expect(world.object("fixed/0000_part_00") == "1 one \n2 a|b \n3     \n")
        }
    }

    @Test("COPY loads in the session's transaction: ROLLBACK undoes it while its history stays; a refused COPY fails the block; outside a block a COPY of many INSERTs loads all its rows or none (dg/r_COPY.html)")
    func transactions() async throws {
        try await World.with { world in
            try await world.table("pairs", "id bigint, note varchar(10)")
            let pairs = world.name("pairs")
            world.put("1|a\n2|b\n", at: "tx/rows")
            try await world.sql("BEGIN")
            let inBlock = try await world.load(world.copy("pairs", from: "tx/"))
            #expect(inBlock.result?.rowCount == 2, "\(inBlock.refusal?.message ?? "")")
            #expect(try await world.rows("SELECT count(*) FROM \(pairs)") == [["2"]])
            try await world.sql("ROLLBACK")
            #expect(try await world.rows("SELECT count(*) FROM \(pairs)") == [["0"]])
            #expect(try await world.rows("SELECT status, loaded_rows FROM sys_load_history WHERE query_id = \(inBlock.queryID)") == [["completed", "2"]])

            world.put("1|a\nx|b\n", at: "bad/rows")
            try await world.sql("BEGIN")
            let refused = try await world.load(world.copy("pairs", from: "bad/"))
            #expect(refused.refusal?.message == "Load into table '\(pairs)' failed.  Check 'stl_load_errors' system table for details.")
            do {
                try await world.sql("SELECT 1")
                Issue.record("The block went on after the refused COPY")
            } catch let server as RedshiftStandInBackendRefusal {
                #expect(server.notice.sqlState == "25P02")
            }
            try await world.sql("ROLLBACK")

            let padding = String(repeating: "x", count: 40)
            world.put((1...30_000).map { "\($0)|row-\($0)-\(padding)" }.joined(separator: "\n") + "\n", at: "many/rows")
            try await world.table("big", "id bigint, note varchar(64), CONSTRAINT late CHECK (id <> 29999)")
            let big = world.name("big")
            let all = try await world.load(world.copy("big", from: "many/"))
            #expect(all.refusal?.code == "23514")
            #expect(try await world.rows("SELECT count(*) FROM \(big)") == [["0"]])
            try await world.onServer("ALTER TABLE \(big) DROP CONSTRAINT late")
            let loaded = try await world.load(world.copy("big", from: "many/"))
            #expect(loaded.result?.rowCount == 30_000, "\(loaded.refusal?.message ?? "")")
            #expect(try await world.rows("SELECT count(*), min(id), max(id) FROM \(big)") == [["30000", "1", "30000"]])
        }
    }

    @Test("IAM roles and buckets: a role not attached to the cluster is refused in Redshift's words, the private bucket is Access Denied with the table left empty, and an UNLOAD's query runs as the session's user (dg/copy-parameters-authorization.html)")
    func access() async throws {
        try await World.with { world in
            try await world.table("n", "id bigint, note varchar(256)")
            world.put("1,one\n", at: "roles/rows")
            let other = try await world.load(world.copy("n", from: "roles/", role: Support.otherRole, options: [Support.option("CSV")]))
            #expect(other.refusal?.message
                == "User arn:aws:redshift:us-east-1:123456789012:dbuser:puggledb-test/\(world.role) is not authorized to assume IAM Role \(Support.otherRole)")
            let hidden = RedshiftStandInLoadStatement(kind: .copy, table: world.name("n"), location: "s3://puggledb-private/puggledb/rows",
                                                      authorization: [Support.option("IAM_ROLE", Support.copyRole)], options: [Support.option("CSV")])
            let denied = try await world.load(hidden)
            let message = denied.refusal?.message ?? ""
            #expect(message.contains("S3ServiceException") && message.contains("Access Denied"), "\(message)")
            #expect(try await world.rows("SELECT count(*) FROM \(world.name("n"))") == [["0"]])
            try await world.table("secret", "id bigint", grant: false)
            let unreadable = try await world.load(world.unload("SELECT id FROM \(world.name("secret"))", to: "secret/"))
            #expect(unreadable.refusal?.code == "42501" && unreadable.refusal?.message == "permission denied for table \(world.name("secret"))")
            #expect(world.paths("secret/").isEmpty)
        }
    }
}
