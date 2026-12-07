import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// COPY from Amazon S3 and UNLOAD to it at the run's fronts, end to end: the stand-in's SQL hands each to the front's
/// loader, which runs it on the session's own server connection and in its transaction, by simple query and through
/// the extended protocol. The files are in the run's Amazon S3, put and read at the fake AWS endpoint with the test keys.
@Suite("Live: Redshift stand-in COPY and UNLOAD at the fronts",
       .enabled(if: RedshiftLive.isAvailable && RedshiftLive.awsURL != nil && RedshiftLive.credentials != nil), .timeLimit(.minutes(3)))
struct RedshiftStandInFrontLoadLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Rewriter = RedshiftStandInRewriterLiveTests
    typealias Client = RedshiftStandInTestClient

    /// The role attached to the run's cluster and namespace, which reads and writes the test bucket.
    static let role = "arn:aws:iam::123456789012:role/puggledb-copy"
    /// The bucket every test's folder is in.
    static let bucket = RedshiftStandInS3Store.testBucket

    /// A test's own table of puggle's in dev, `(a integer, b varchar(10))`, and folder in the test bucket.
    struct Place: Sendable {
        let table: String
        let folder: String

        /// The key of `path` in the folder.
        func key(_ path: String) -> String {
            folder + path
        }

        /// The `s3://` location of `path` in the folder.
        func location(_ path: String) -> String {
            "s3://\(RedshiftStandInFrontLoadLiveTests.bucket)/" + key(path)
        }
    }

    /// Runs `body` with puggle signed in to `endpoint` (its greeting too) and a place of the test's own, which is dropped
    /// afterwards with every object in its folder, however the test ends.
    static func with(_ endpoint: String = Front.cluster, _ body: (Client, Place, Client.Greeting) async throws -> Void) async throws {
        let (client, greeting) = try await Front.signedIn(endpoint)
        defer { client.close() }
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        let place = Place(table: "load_live_\(id)", folder: "puggledb/front-load-\(id)/")
        let made = try await client.query("CREATE TABLE \(place.table) (a integer, b varchar(10))")
        try #require(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
        do {
            try await body(client, place, greeting)
        } catch {
            await clean(place, client)
            throw error
        }
        await clean(place, client)
    }

    /// Drops a test's table, after a ROLLBACK of anything it left open, and deletes the objects in its folder.
    private static func clean(_ place: Place, _ client: Client) async {
        _ = try? await client.query("ROLLBACK")
        _ = try? await client.query("DROP TABLE IF EXISTS \(place.table)")
        for key in (try? await keys(in: place.folder)) ?? [] {
            _ = try? await s3("DELETE", "/\(bucket)/\(key)")
        }
    }

    // MARK: Amazon S3

    /// A request to the run's Amazon S3, signed with the test keys.
    static func s3(_ method: String, _ path: String, query: [(name: String, value: String)] = [], body: Data = Data()) async throws
        -> RedshiftStandInAWSTestSupport.Reply {
        let aws = try #require(RedshiftLive.aws)
        return try await RedshiftStandInAWSS3Tests.s3(at: try #require(RedshiftLive.awsURL), method, path, query: query, body: body,
                                                      credentials: try #require(RedshiftLive.credentials), region: aws.region)
    }

    /// Puts `text` at `key` in the test bucket.
    static func put(_ text: String, at key: String) async throws {
        let put = try await s3("PUT", "/\(bucket)/\(key)", body: Data(text.utf8))
        try #require(put.status == 200, "PUT \(key): \(put.status) \(put.text)")
    }

    /// The keys in the test bucket under `prefix`, in S3's order.
    static func keys(in prefix: String) async throws -> [String] {
        let list = try await s3("GET", "/\(bucket)", query: [("list-type", "2"), ("prefix", prefix)])
        return RedshiftStandInAWSS3Tests.values("Key", in: list.text)
    }

    /// The object at `key` in the test bucket, as text; nil when there's none.
    static func object(_ key: String) async throws -> String? {
        let get = try await s3("GET", "/\(bucket)/\(key)")
        return get.status == 200 ? get.text : nil
    }

    // MARK: Helpers

    /// The statement events of the test's own session `session` whose texts start with `prefix`, once `count` of them
    /// are in the stand-in's events (it writes them a moment after), or all there are after five seconds.
    static func statements(of session: Int32, startingWith prefix: String, count: Int) async -> [[String: String]] {
        let deadline = Date().addingTimeInterval(5)
        var found: [[String: String]] = []
        repeat {
            found = RedshiftLive.events(named: "statement").filter { $0["session"] == String(session) && $0["text"]?.hasPrefix(prefix) == true }
            if found.count >= count { break }
            try? await Task.sleep(for: .milliseconds(50))
        } while Date() < deadline
        return found
    }

    /// What the front did with each of those statements: `forward`, `load`, `gap`…
    static func actions(of session: Int32, startingWith prefix: String, count: Int) async -> [String] {
        await statements(of: session, startingWith: prefix, count: count).map { $0["action"] ?? "" }
    }

    /// The table's rows, in order of `a`.
    static func rows(_ client: Client, _ place: Place) async throws -> [[String?]] {
        try await Front.rows(client, "SELECT a, b FROM \(place.table) ORDER BY a")
    }

    /// Parse, Bind and Execute of `sql` as the unnamed statement and portal, without Sync.
    static func run(_ sql: String) -> [RedshiftStandInWireMessage] {
        [RedshiftStandInWire.parse(name: "", sql: sql, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
         RedshiftStandInWire.execute(portal: "")]
    }

    // MARK: Tests

    @Test("A COPY alone in its text runs in the loader by simple query: Redshift's INFO and tag, the rows in the table, pg_last_copy_id() naming it with pg_last_copy_count() its rows; an UNLOAD writes them back to Amazon S3 as Redshift names its files, with pg_last_unload_count()")
    func simpleQuery() async throws {
        try await Self.with { client, place, greeting in
            try await Self.put("1,one\n2,two\n", at: place.key("rows/part_0.csv"))
            try await Self.put("3,three\n", at: place.key("rows/part_1.csv"))
            let text = "COPY \(place.table) FROM '\(place.location("rows/"))' IAM_ROLE '\(Self.role)' CSV"
            let copy = try await client.query(text)
            #expect(copy.map(\.kind) == ["N", "C", "Z"], "\(copy.compactMap(\.notice).map(\.message))")
            #expect(Rewriter.infos(copy) == ["Load into table '\(place.table)' completed, 3 record(s) loaded successfully."])
            #expect(copy.compactMap(\.tag) == ["COPY"] && Rewriter.status(copy) == "I")
            #expect(try await Front.row(client, "SELECT pg_last_copy_id() = pg_last_query_id(), pg_last_copy_count()") == ["t", "3"])
            #expect(try await Self.rows(client, place) == [["1", "one"], ["2", "two"], ["3", "three"]])
            #expect(await Self.actions(of: greeting.processID, startingWith: text, count: 1) == ["load"])

            let unload = try await client.query("UNLOAD ('SELECT a, b FROM \(place.table) WHERE b <> ''two'' ORDER BY a') TO '\(place.location("out/rows_"))' "
                                                + "IAM_ROLE default CSV PARALLEL OFF")
            #expect(Rewriter.error(unload) == nil, "\(Rewriter.error(unload)?.message ?? "")")
            #expect(Rewriter.infos(unload) == ["UNLOAD completed, 2 record(s) unloaded successfully."] && unload.compactMap(\.tag) == ["UNLOAD"])
            let files = try await Self.keys(in: place.key("out/"))
            #expect(files == [place.key("out/rows_000")])
            #expect(try await Self.object(place.key("out/rows_000")) == "1,one\n3,three\n")
            #expect(try await Front.row(client, "SELECT pg_last_unload_id() = pg_last_query_id(), pg_last_unload_count(), pg_last_copy_count()")
                    == ["t", "2", "3"])

            let again = try await client.query("UNLOAD ('SELECT a FROM \(place.table)') TO '\(place.location("out/rows_"))' IAM_ROLE default PARALLEL OFF")
            #expect(Rewriter.error(again)?.value("C") == "XX000"
                    && Rewriter.error(again)?.message.hasPrefix("Specified unload destination on S3 is not empty.") == true,
                    "\(Rewriter.error(again)?.message ?? "")")
            #expect(try await Self.object(place.key("out/rows_000")) == "1,one\n3,three\n")
        }
    }

    @Test("A COPY inside a transaction block loads in it: a ROLLBACK takes its rows away, and pg_last_copy_count() still counts them; in a failed block it's refused as any statement is and leaves pg_last_copy_id() alone; one that fails fails the block")
    func transactionBlocks() async throws {
        try await Self.with { client, place, _ in
            try await Self.put("1,one\n2,two\n", at: place.key("rows.csv"))
            let copy = "COPY \(place.table) FROM '\(place.location("rows.csv"))' IAM_ROLE default FORMAT AS CSV"
            _ = try await client.query("BEGIN")
            let loaded = try await client.query(copy)
            #expect(loaded.compactMap(\.tag) == ["COPY"] && Rewriter.status(loaded) == "T", "\(Rewriter.error(loaded)?.message ?? "")")
            #expect(try await Self.rows(client, place).count == 2)
            let rolledBack = try await client.query("ROLLBACK")
            #expect(Rewriter.status(rolledBack) == "I")
            #expect(try await Self.rows(client, place).isEmpty)
            #expect(try await Front.row(client, "SELECT pg_last_copy_count()") == ["2"])
            let copyID = try await Front.row(client, "SELECT pg_last_copy_id()")

            _ = try await client.query("BEGIN")
            let failing = try await client.query("SELECT 1/0")
            #expect(Rewriter.status(failing) == "E")
            let ignored = try await client.query(copy)
            #expect(Rewriter.error(ignored)?.value("C") == "25P02" && Rewriter.status(ignored) == "E", "\(Rewriter.error(ignored)?.message ?? "")")
            _ = try await client.query("ROLLBACK")
            #expect(try await Front.row(client, "SELECT pg_last_copy_id()") == copyID)

            _ = try await client.query("BEGIN")
            let missing = try await client.query("COPY \(place.table) FROM '\(place.location("nothing/"))' IAM_ROLE default CSV")
            #expect(Rewriter.error(missing)?.message == "The specified S3 prefix '\(place.key("nothing/"))' does not exist" && Rewriter.status(missing) == "E")
            let after = try await client.query("SELECT 1")
            #expect(Rewriter.error(after)?.value("C") == "25P02")
            _ = try await client.query("ROLLBACK")
            #expect(try await Front.row(client, "SELECT pg_last_copy_id() <> \(copyID.first.flatMap { $0 } ?? "0"), pg_last_copy_count()") == ["t", "0"])
        }
    }

    @Test("Through the extended protocol a COPY is parsed, bound and described as NoData by the front and runs in the loader at Execute; a pipelined BEGIN before it holds its rows for a ROLLBACK; one that fails skips the batch's other messages until Sync; one after a failed statement never runs")
    func extendedProtocol() async throws {
        try await Self.with { client, place, _ in
            try await Self.put("1,one\n2,two\n", at: place.key("rows.csv"))
            let copy = "COPY \(place.table) FROM '\(place.location("rows.csv"))' IAM_ROLE '\(Self.role)' CSV"
            let replies = try await RedshiftStandInFrontRewriteLiveTests.extended(client, copy, describesStatement: true)
            #expect(replies.map(\.kind) == ["1", "t", "n", "2", "n", "N", "C", "Z"], "\(replies.map(\.kind)) \(replies.compactMap(\.notice).map(\.message))")
            #expect(replies.compactMap(\.tag) == ["COPY"] && Rewriter.infos(replies).count == 1 && Rewriter.status(replies) == "I")
            #expect(try await Self.rows(client, place).count == 2)

            // A driver's BEGIN, sent with the COPY before the server has answered it.
            try await client.send(Self.run("BEGIN") + Self.run(copy) + [RedshiftStandInWire.sync])
            let pipelined = try await client.readUntilReady()
            #expect(pipelined.compactMap(\.tag) == ["BEGIN", "COPY"] && Rewriter.status(pipelined) == "T", "\(pipelined.map(\.kind))")
            #expect(try await Self.rows(client, place).count == 4)
            _ = try await client.query("ROLLBACK")
            #expect(try await Self.rows(client, place).count == 2)

            let missing = "COPY \(place.table) FROM '\(place.location("nothing/"))' IAM_ROLE '\(Self.role)' CSV"
            try await client.send(Self.run(missing) + Self.run("SELECT 1") + [RedshiftStandInWire.sync])
            let failed = try await client.readUntilReady()
            #expect(failed.map(\.kind) == ["1", "2", "E", "Z"] && Rewriter.status(failed) == "I", "\(failed.map(\.kind))")
            #expect(Rewriter.error(failed)?.message == "The specified S3 prefix '\(place.key("nothing/"))' does not exist")

            // Division by zero at Execute (a constant one fails the Bind).
            try await client.send(Self.run("SELECT 1/count(*) FROM \(place.table) WHERE a < 0") + Self.run(copy) + [RedshiftStandInWire.sync])
            let skipped = try await client.readUntilReady()
            #expect(skipped.map(\.kind) == ["1", "2", "E", "Z"] && Rewriter.error(skipped)?.value("C") == "22012", "\(skipped.map(\.kind))")
            #expect(try await Self.rows(client, place).count == 2)
            #expect(try await Front.row(client, "SELECT 1") == ["1"])
        }
    }

    @Test("What the loader refuses comes back in Redshift's words: a value its column can't take, with its row in STL_LOAD_ERRORS for pg_last_copy_id() and a count of 0; a role the cluster doesn't have; the private bucket; COPY or UNLOAD among other statements in the stand-in's; COPY from the client as before")
    func refusals() async throws {
        try await Self.with { client, place, greeting in
            try await Self.put("1,one\nx,two\n", at: place.key("bad.csv"))
            let bad = try await client.query("COPY \(place.table) FROM '\(place.location("bad.csv"))' IAM_ROLE default CSV")
            #expect(Rewriter.error(bad)?.message == "Load into table '\(place.table)' failed.  Check 'stl_load_errors' system table for details.",
                    "\(Rewriter.error(bad)?.message ?? "")")
            #expect(Rewriter.status(bad) == "I")
            #expect(try await Front.row(client, "SELECT pg_last_copy_id() = pg_last_query_id(), pg_last_copy_count()") == ["t", "0"])
            #expect(try await Self.rows(client, place).isEmpty)
            #expect(try await Front.rows(client, "SELECT line_number, TRIM(colname), err_code FROM stl_load_errors WHERE query = pg_last_copy_id()")
                    == [["2", "a", "1207"]])

            let stranger = "arn:aws:iam::123456789012:role/puggledb-stranger"
            let role = try await client.query("COPY \(place.table) FROM '\(place.location("bad.csv"))' IAM_ROLE '\(stranger)' CSV")
            #expect(Rewriter.error(role)?.message.hasPrefix("User arn:aws:redshift:") == true
                    && Rewriter.error(role)?.message.hasSuffix(" is not authorized to assume IAM Role \(stranger)") == true, "\(Rewriter.error(role)?.message ?? "")")
            let hidden = try await client.query("COPY \(place.table) FROM 's3://\(RedshiftStandInS3Store.privateBucket)/puggledb/rows' IAM_ROLE default CSV")
            #expect(Rewriter.error(hidden)?.message.hasPrefix("S3ServiceException:Access Denied,Status 403,Error AccessDenied") == true,
                    "\(Rewriter.error(hidden)?.message ?? "")")

            let several = try await client.query("SELECT 1; COPY \(place.table) FROM '\(place.location("bad.csv"))' IAM_ROLE default CSV")
            #expect(several.map(\.kind) == ["T", "D", "C", "E", "Z"], "\(several.map(\.kind))")
            #expect(Rewriter.error(several)?.message == "The local Redshift stand-in doesn't support COPY with other statements in the same query.")
            let unloads = try await client.query("UNLOAD ('SELECT 1') TO '\(place.location("x_"))' IAM_ROLE default; SELECT 1")
            #expect(Rewriter.error(unloads)?.message == "The local Redshift stand-in doesn't support UNLOAD with other statements in the same query.")
            #expect(try await Self.keys(in: place.key("x_")).isEmpty)
            let stdin = try await client.query("COPY \(place.table) FROM STDIN")
            #expect(Rewriter.error(stdin)?.value("C") == "XX000" && stdin.allSatisfy { $0.kind != "G" })
            // The COPY alone ran in the loader; the one after SELECT 1 was refused as a gap.
            let prefix = "COPY \(place.table) FROM '\(place.location("bad.csv"))' IAM_ROLE default"
            #expect(await Self.actions(of: greeting.processID, startingWith: prefix, count: 2) == ["load", "gap"])
        }
    }

    @Test("On the Serverless workgroup a COPY with IAM_ROLE default loads through the namespace's role, and one that fails names SYS_LOAD_ERROR_DETAIL")
    func workgroup() async throws {
        try await Self.with(Front.workgroup) { client, place, _ in
            try await Self.put("1,one\n2,two\n", at: place.key("rows.csv"))
            let copy = try await client.query("COPY \(place.table) FROM '\(place.location("rows.csv"))' IAM_ROLE default CSV")
            #expect(copy.compactMap(\.tag) == ["COPY"] && Rewriter.infos(copy).count == 1, "\(Rewriter.error(copy)?.message ?? "")")
            #expect(try await Self.rows(client, place) == [["1", "one"], ["2", "two"]])
            try await Self.put("y,three\n", at: place.key("bad.csv"))
            let bad = try await client.query("COPY \(place.table) FROM '\(place.location("bad.csv"))' IAM_ROLE default CSV")
            #expect(Rewriter.error(bad)?.message == "Load into table '\(place.table)' failed.  Check 'sys_load_error_detail' system table for details.",
                    "\(Rewriter.error(bad)?.message ?? "")")
        }
    }

    @Test("A cancel request while the loader inserts a COPY's rows stops it on the server, and the client hears Redshift's sentence with the COPY's query ID; with CANCEL from another session, the message CANCEL gave; nothing is loaded either time")
    func cancel() async throws {
        try await Self.with { client, place, greeting in
            // The server's superuser makes each INSERT into the table wait, so the loader is still inserting when the cancel comes.
            let function = "\(place.table)_waits"
            try await Front.onServer("CREATE FUNCTION public.\(function)() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(30); RETURN NULL; END $$; "
                                     + "CREATE TRIGGER waits BEFORE INSERT ON public.\(place.table) FOR EACH STATEMENT EXECUTE FUNCTION public.\(function)()")
            do {
                try await Self.put("1,one\n", at: place.key("rows.csv"))
                let copy = "COPY \(place.table) FROM '\(place.location("rows.csv"))' IAM_ROLE default CSV"
                let started = Date()
                try await client.send(RedshiftStandInWire.query(copy))
                try await Task.sleep(for: .milliseconds(700))
                let canceller = try await Front.client()
                try await canceller.send(RedshiftStandInWire.cancelRequest(processID: greeting.processID, key: greeting.key))
                canceller.close()
                let cancelled = try await client.readUntilReady(timeout: 20)
                let sentence = Rewriter.error(cancelled)?.message ?? ""
                let loads = await Self.statements(of: greeting.processID, startingWith: copy, count: 1)
                let id = try #require(loads.last { $0["action"] == "load" }?["query"])
                #expect(Rewriter.error(cancelled)?.value("C") == "57014" && sentence == "Query (\(id)) cancelled on user's request", "\(sentence)")
                #expect(Date().timeIntervalSince(started) < 15 && Rewriter.status(cancelled) == "I")
                #expect(try await Front.row(client, "SELECT pg_last_copy_id(), pg_last_copy_count()") == [id, "0"])

                try await client.send(RedshiftStandInWire.query(copy))
                try await Task.sleep(for: .milliseconds(700))
                let other = try await Front.signedIn().client
                let stopped = try await other.query("CANCEL \(greeting.processID) 'The test stopped the load.'")
                other.close()
                #expect(Rewriter.error(stopped) == nil, "\(Rewriter.error(stopped)?.message ?? "")")
                let withMessage = try await client.readUntilReady(timeout: 20)
                #expect(Rewriter.error(withMessage)?.value("C") == "57014" && Rewriter.error(withMessage)?.message == "The test stopped the load.",
                        "\(Rewriter.error(withMessage)?.message ?? "")")
                #expect(try await Self.rows(client, place).isEmpty)
            } catch {
                _ = try? await Front.onServer("DROP FUNCTION IF EXISTS public.\(function)() CASCADE")
                throw error
            }
            try await Front.onServer("DROP FUNCTION IF EXISTS public.\(function)() CASCADE")
        }
    }
}
