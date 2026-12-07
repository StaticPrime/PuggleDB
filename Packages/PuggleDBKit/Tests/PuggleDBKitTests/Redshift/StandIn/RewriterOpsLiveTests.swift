import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// CANCEL, PG_CANCEL_BACKEND, PG_TERMINATE_BACKEND, PG_BACKEND_PID, the superuser queue, LOCK and statement_timeout at
/// the run's fronts, over its PostgreSQL server: a statement waiting for another session's LOCK is the running
/// statement each test stops. Each test makes a table of its own in dev's public schema and drops it afterwards.
@Suite("Live: Redshift stand-in CANCEL, the backend functions and LOCK", .enabled(if: RedshiftLive.isAvailable), .serialized,
       .timeLimit(.minutes(3)))
struct RedshiftStandInRewriterOpsLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Rewriter = RedshiftStandInRewriterLiveTests
    typealias Client = RedshiftStandInTestClient

    static let missingSession = "does not exist. The session PID might have changed. Check the stl_restarted_sessions system table for details."

    /// Runs `body` with a new table of puggle's in the endpoint's dev, dropped afterwards from a session of its own
    /// whatever happened. The body closes its clients first, which rolls back what they left open.
    static func withTable(_ endpoint: String = Front.cluster, _ body: (String) async throws -> Void) async throws {
        let table = "ops_live_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        let maker = try await Front.signedIn(endpoint).client
        let made = try await maker.query("CREATE TABLE \(table) (a integer)")
        maker.close()
        try #require(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
        do {
            try await body(table)
        } catch {
            await drop(table, endpoint)
            throw error
        }
        await drop(table, endpoint)
    }

    static func drop(_ table: String, _ endpoint: String) async {
        guard let client = try? await Front.signedIn(endpoint).client else { return }
        _ = try? await client.query("DROP TABLE IF EXISTS \(table) CASCADE")
        client.close()
    }

    /// Waits up to ten seconds until the session with `processID` waits for a lock, as pg_locks shows `client`.
    static func waitsForLock(_ processID: Int32, on client: Client) async throws -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try await Front.row(client, "SELECT count(*) FROM pg_locks WHERE pid = \(processID) AND NOT granted") != ["0"] { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// The query ID in "Query (N) cancelled on user's request" or "Query (N) canceled on user's request", or nil.
    static func queryID(in sentence: String?, spelled cancelled: String) -> String? {
        guard let sentence, sentence.hasPrefix("Query ("), sentence.hasSuffix(") \(cancelled) on user's request") else { return nil }
        return String(sentence.dropFirst("Query (".count).dropLast(") \(cancelled) on user's request".count))
    }

    // MARK: CANCEL

    @Test("On the cluster a superuser's CANCEL through the superuser queue stops another user's statement, tagged CANCEL: the statement fails with Redshift's sentence naming it by STV_INFLIGHT's query, its transaction left open and failed until ROLLBACK, and SVL_TERMINATE has the CANCEL; with a message the statement fails with just the message; and a superuser's statement in the superuser queue is in service class 5 in SYS_QUERY_HISTORY")
    func cancel() async throws {
        try await Self.withTable { table in
            let (holder, _) = try await Front.signedIn()
            let (waiter, greeting) = try await Front.signedIn()
            let (admin, adminGreeting) = try await Front.signedIn(user: "puggle_admin")
            defer { for client in [holder, waiter, admin] { client.close() } }
            let processID = greeting.processID
            #expect(try await Front.row(waiter, "SELECT PG_BACKEND_PID()") == [String(processID)])

            _ = try await holder.query("BEGIN")
            let locked = try await holder.query("LOCK \(table)")
            #expect(locked.map(\.kind) == ["C", "Z"] && locked.first?.tag == "LOCK TABLE" && Rewriter.status(locked) == "T")
            _ = try await waiter.query("BEGIN")
            try await waiter.send(RedshiftStandInWire.query("SELECT count(*) FROM \(table)"))
            try #require(try await Self.waitsForLock(processID, on: admin), "The statement never waited for the lock.")
            let query = try #require(try await Front.row(admin, "SELECT query FROM stv_inflight WHERE pid = \(processID)").first ?? nil)

            // The superuser queue, as gsg/cancel_query.html runs it.
            let queue = try await admin.query("SET query_group TO 'superuser'")
            #expect(Rewriter.error(queue) == nil)
            let cancelled = try await admin.query("CANCEL \(processID)")
            #expect(cancelled.map(\.kind) == ["C", "Z"] && cancelled.first?.tag == "CANCEL")
            #expect(Rewriter.error(try await admin.query("RESET query_group")) == nil)
            #expect(await RedshiftLive.waitForEvent(named: "statement") { event in
                event["text"] == "SET query_group TO 'superuser'" && event["session"] == String(adminGreeting.processID)
                    && (event["rules"] ?? "").contains("ops.superuser-queue")
            })

            let lost = try await waiter.readUntilReady(timeout: 10)
            let notice = try #require(Rewriter.error(lost))
            #expect(notice.value("C") == "57014" && notice.message == "Query (\(query)) cancelled on user's request")
            #expect(Rewriter.status(lost) == "E")
            let ignored = try await waiter.query("SELECT 1")
            #expect(Rewriter.error(ignored)?.value("C") == "25P02" && Rewriter.status(ignored) == "E")
            #expect(Rewriter.error(try await waiter.query("ROLLBACK")) == nil)
            #expect(try await Front.rows(admin, "SELECT trim(type) FROM svl_terminate WHERE pid = \(processID)").contains(["CANCEL"]))

            // With a message, outside a transaction block.
            try await waiter.send(RedshiftStandInWire.query("SELECT count(*) FROM \(table)"))
            try #require(try await Self.waitsForLock(processID, on: admin), "The statement never waited for the lock.")
            let withMessage = try await admin.query("CANCEL \(processID) 'Long-running query'")
            #expect(withMessage.map(\.kind) == ["C", "Z"] && withMessage.first?.tag == "CANCEL")
            let second = try await waiter.readUntilReady(timeout: 10)
            #expect(Rewriter.error(second)?.value("C") == "57014" && Rewriter.error(second)?.message == "Long-running query")
            #expect(Rewriter.status(second) == "I")
            _ = try await holder.query("ROLLBACK")

            // A superuser's statement in the superuser query group runs in the superuser queue, service class 5
            // (dg/cm-c-wlm-system-tables-and-views.html).
            _ = try await admin.query("SET query_group TO 'superuser'")
            _ = try await admin.query("SELECT count(*) FROM \(table)")
            let counted = try #require(try await Front.row(admin, "SELECT pg_last_query_id()").first ?? nil)
            #expect(try await Front.row(admin, "SELECT service_class_id, trim(service_class_name) FROM sys_query_history WHERE query_id = \(counted)")
                        == ["5", "Service class for super user"])
            _ = try await admin.query("RESET query_group")
        }
    }

    @Test("A user cancels their own sessions' statements, PG_CANCEL_BACKEND giving 1 in a column named after it; another user's take a superuser or the CANCEL privilege, and ending another user's session a superuser (42501 otherwise); a process ID no session has, and the stand-in's own connections even for a superuser, give the missing session's sentence (XX000)")
    func whoMaySignal() async throws {
        try await Self.withTable { table in
            let (owner, _) = try await Front.signedIn()
            let (holder, _) = try await Front.signedIn()
            let (waiter, greeting) = try await Front.signedIn()
            let (limited, _) = try await Front.signedIn(user: "puggle_limited")
            let (admin, _) = try await Front.signedIn(user: "puggle_admin")
            defer { for client in [owner, holder, waiter, limited, admin] { client.close() } }
            let processID = greeting.processID

            _ = try await holder.query("BEGIN")
            _ = try await holder.query("LOCK \(table)")
            try await waiter.send(RedshiftStandInWire.query("SELECT count(*) FROM \(table)"))
            try #require(try await Self.waitsForLock(processID, on: admin), "The statement never waited for the lock.")
            for text in ["CANCEL \(processID)", "SELECT PG_CANCEL_BACKEND(\(processID))", "select pg_terminate_backend(\(processID))"] {
                let refused = try await limited.query(text)
                #expect(Rewriter.error(refused)?.value("C") == "42501" && Rewriter.error(refused)?.message == "must be superuser to signal other server processes",
                        "\(text): \(Rewriter.error(refused)?.message ?? "")")
            }
            #expect(try await Self.waitsForLock(processID, on: admin), "Another user's refused calls stopped the statement.")

            let own = try await owner.query("SELECT PG_CANCEL_BACKEND(\(processID))")
            #expect(try Rewriter.columns(own).map(\.name) == ["pg_cancel_backend"] && own.compactMap(\.values) == [["1"]])
            let lost = try await waiter.readUntilReady(timeout: 10)
            #expect(Rewriter.error(lost)?.value("C") == "57014" && Self.queryID(in: Rewriter.error(lost)?.message, spelled: "cancelled") != nil,
                    "\(Rewriter.error(lost)?.message ?? "")")
            _ = try await holder.query("ROLLBACK")

            for text in ["CANCEL 2147483647", "SELECT PG_CANCEL_BACKEND(2147483647)", "SELECT PG_TERMINATE_BACKEND(2147483647)"] {
                let missing = try await admin.query(text)
                #expect(Rewriter.error(missing)?.value("C") == "XX000" && Rewriter.error(missing)?.message == "Session 2147483647 \(Self.missingSession)",
                        "\(text): \(Rewriter.error(missing)?.message ?? "")")
            }
            #expect(try await Front.row(owner, "SELECT PG_CANCEL_BACKEND(NULL)") == [nil])

            // The stand-in's own connection to the server is no session, even to a superuser.
            let url = try #require(RedshiftLive.backendURL)
            let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
            do {
                try await backend.withLink(to: "dev") { link in
                    let hidden = try #require(try await link.value("SELECT pg_backend_pid()"))
                    for text in ["CANCEL \(hidden)", "SELECT PG_TERMINATE_BACKEND(\(hidden))"] {
                        let refused = try await admin.query(text)
                        #expect(Rewriter.error(refused)?.value("C") == "XX000" && Rewriter.error(refused)?.message == "Session \(hidden) \(Self.missingSession)",
                                "\(text): \(Rewriter.error(refused)?.message ?? "")")
                    }
                    #expect(try await link.value("SELECT 1") == "1")
                }
            } catch {
                await backend.close()
                throw error
            }
            await backend.close()
        }
    }

    // MARK: PG_TERMINATE_BACKEND

    @Test("PG_TERMINATE_BACKEND ends a user's own session, its transaction rolled back and its lock gone when it returns, giving 1 in a column named after it; a NULL argument gives NULL; a superuser ends another user's session; PostgreSQL's two-argument form is refused")
    func terminate() async throws {
        try await Self.withTable { table in
            let (owner, _) = try await Front.signedIn()
            let (holder, holderGreeting) = try await Front.signedIn()
            let (limited, limitedGreeting) = try await Front.signedIn(user: "puggle_limited")
            let (admin, _) = try await Front.signedIn(user: "puggle_admin")
            defer { for client in [owner, holder, limited, admin] { client.close() } }

            _ = try await holder.query("BEGIN")
            _ = try await holder.query("INSERT INTO \(table) VALUES (1)")
            _ = try await holder.query("LOCK \(table)")
            let ended = try await owner.query("SELECT PG_TERMINATE_BACKEND(\(holderGreeting.processID))")
            #expect(try Rewriter.columns(ended).map(\.name) == ["pg_terminate_backend"] && ended.compactMap(\.values) == [["1"]])
            // Gone at once: the lock with it, and the row it inserted.
            #expect(try await Front.row(owner, "SET statement_timeout TO 2000; SELECT count(*) FROM \(table)") == ["0"])
            _ = try await owner.query("RESET statement_timeout")
            let after = try? await holder.query("SELECT 1")
            #expect(after.map { Rewriter.error($0) != nil } ?? true, "The ended session still runs statements.")
            #expect(try await Front.row(owner, "SELECT PG_TERMINATE_BACKEND(NULL)") == [nil])

            let refused = try await owner.query("SELECT PG_TERMINATE_BACKEND(\(limitedGreeting.processID))")
            #expect(Rewriter.error(refused)?.value("C") == "42501")
            #expect(try await Front.row(limited, "SELECT 1") == ["1"])
            #expect(try await Front.row(admin, "SELECT PG_TERMINATE_BACKEND(\(limitedGreeting.processID))") == ["1"])
            let gone = try? await limited.query("SELECT 1")
            #expect(gone.map { Rewriter.error($0) != nil } ?? true, "The ended session still runs statements.")

            let two = try await owner.query("SELECT PG_TERMINATE_BACKEND(\(limitedGreeting.processID), 5000)")
            #expect(Rewriter.error(two)?.value("C") == "42883" && Rewriter.error(two)?.message == "function pg_terminate_backend(integer, integer) does not exist")
        }
    }

    // MARK: LOCK and statement_timeout

    @Test("LOCK holds an ACCESS EXCLUSIVE lock to the end of the transaction block, by simple query and through the extended protocol: another session's read waits, and statement_timeout stops it with the page's sentence naming its query ID; outside a block LOCK runs and holds nothing; a view is refused before anything is locked; PostgreSQL's lock modes are syntax errors; a temporary table locks by its # name")
    func lock() async throws {
        try await Self.withTable { table in
            let (owner, ownerGreeting) = try await Front.signedIn()
            let (other, _) = try await Front.signedIn()
            defer { for client in [owner, other] { client.close() } }
            _ = try await owner.query("CREATE VIEW \(table)_v AS SELECT a FROM \(table)")

            _ = try await owner.query("BEGIN")
            let locked = try await owner.query("LOCK TABLE \(table)")
            #expect(locked.map(\.kind) == ["C", "Z"] && locked.first?.tag == "LOCK TABLE" && Rewriter.status(locked) == "T")
            #expect(try await Front.rows(other, "SELECT mode, granted FROM pg_locks WHERE relation = '\(table)'::regclass AND pid = \(ownerGreeting.processID)")
                    == [["AccessExclusiveLock", "t"]])
            _ = try await other.query("SET statement_timeout TO 500")
            let started = Date()
            let timedOut = try await other.query("SELECT count(*) FROM \(table)")
            #expect(Date().timeIntervalSince(started) < 5)
            let notice = try #require(Rewriter.error(timedOut))
            let query = Self.queryID(in: notice.message, spelled: "canceled")
            #expect(notice.value("C") == "57014" && query != nil, "\(notice.message)")
            #expect(try await Front.row(other, "SELECT pg_last_query_id()") == [query])
            _ = try await other.query("RESET statement_timeout")
            _ = try await owner.query("ROLLBACK")
            #expect(try await Front.row(other, "SELECT count(*) FROM \(table)") == ["0"])

            // Through the extended protocol, then outside a block, where it holds nothing.
            _ = try await owner.query("BEGIN")
            let extended = try await RedshiftStandInFrontRewriteLiveTests.extended(owner, "LOCK \(table)")
            #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"] && extended.compactMap(\.tag) == ["LOCK TABLE"])
            // Only the owner's session's locks count: another suite's catalog read can lock any table for a moment.
            #expect(try await Front.row(other, "SELECT count(*) FROM pg_locks WHERE relation = '\(table)'::regclass AND pid = \(ownerGreeting.processID)")
                    == ["1"])
            _ = try await owner.query("ROLLBACK")
            let alone = try await owner.query("LOCK \(table)")
            #expect(alone.map(\.kind) == ["C", "Z"] && alone.first?.tag == "LOCK TABLE" && Rewriter.status(alone) == "I")
            #expect(try await Front.row(other, "SELECT count(*) FROM pg_locks WHERE relation = '\(table)'::regclass AND pid = \(ownerGreeting.processID)")
                    == ["0"])

            // A view, before anything is locked; PostgreSQL's lock modes; a missing table.
            _ = try await owner.query("BEGIN")
            let view = try await owner.query("LOCK \(table), \(table)_v")
            #expect(Rewriter.error(view)?.value("C") == "42809" && Rewriter.error(view)?.message == "\"\(table)_v\" is not a table" && Rewriter.status(view) == "E")
            _ = try await owner.query("ROLLBACK")
            let mode = try await owner.query("LOCK \(table) IN ACCESS SHARE MODE")
            #expect(Rewriter.error(mode)?.value("C") == "42601" && Rewriter.error(mode)?.message == "syntax error at or near \"IN\"" && Rewriter.status(mode) == "I")
            let missing = try await owner.query("LOCK ops_live_nosuch")
            #expect(Rewriter.error(missing)?.value("C") == "42P01" && Rewriter.error(missing)?.message == "relation \"ops_live_nosuch\" does not exist")

            // A temporary table, by its # name.
            #expect(Rewriter.error(try await owner.query("CREATE TABLE #ops_live_temp (a integer)")) == nil)
            let temp = try await owner.query("BEGIN; LOCK #ops_live_temp; SELECT count(*) FROM #ops_live_temp; COMMIT")
            #expect(Rewriter.error(temp) == nil && temp.compactMap(\.tag) == ["BEGIN", "LOCK TABLE", "SELECT", "COMMIT"])
        }
    }

    // MARK: The workgroup

    @Test("On the workgroup PG_BACKEND_PID() is SYS_QUERY_HISTORY's session_id, and CANCEL by it stops a user's own statement, naming it by SYS_QUERY_HISTORY's query_id")
    func workgroupCancel() async throws {
        let endpoint = Front.workgroup
        try #require(!endpoint.isEmpty, "The run has no workgroup.")
        try await Self.withTable(endpoint) { table in
            let (owner, _) = try await Front.signedIn(endpoint)
            let (holder, _) = try await Front.signedIn(endpoint)
            let (waiter, greeting) = try await Front.signedIn(endpoint)
            defer { for client in [owner, holder, waiter] { client.close() } }
            let processID = greeting.processID
            #expect(try await Front.row(waiter, "SELECT PG_BACKEND_PID()") == [String(processID)])

            _ = try await holder.query("BEGIN")
            _ = try await holder.query("LOCK \(table)")
            try await waiter.send(RedshiftStandInWire.query("SELECT count(*) FROM \(table)"))
            try #require(try await Self.waitsForLock(processID, on: owner), "The statement never waited for the lock.")
            let query = try #require(try await Front.row(owner, "SELECT query_id FROM sys_query_history WHERE session_id = \(processID) AND status = 'running'")
                .first ?? nil)
            let cancelled = try await owner.query("CANCEL \(processID)")
            #expect(cancelled.map(\.kind) == ["C", "Z"] && cancelled.first?.tag == "CANCEL")
            let lost = try await waiter.readUntilReady(timeout: 10)
            #expect(Rewriter.error(lost)?.value("C") == "57014" && Rewriter.error(lost)?.message == "Query (\(query)) cancelled on user's request")
            _ = try await holder.query("ROLLBACK")
        }
    }
}
