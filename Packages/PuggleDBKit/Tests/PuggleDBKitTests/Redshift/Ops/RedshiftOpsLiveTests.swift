import Foundation
import Testing
@testable import PuggleDBKit

/// The Ops area against the local Redshift stand-in `rs-run.sh` starts: a statement waiting for another session's lock,
/// as Running Queries and Locks and Transactions show it; CANCEL by the process STV_RECENTS names on the cluster and by
/// SYS_QUERY_HISTORY's `session_id` on the workgroup; PG_TERMINATE_BACKEND; and the query history, with a statement read
/// whole from SYS_QUERY_TEXT. Each test makes a table of its own in `public` and drops it afterwards. On the workgroup
/// each step reads the views once and never again, as the app does there: Serverless bills every query.
///
/// From `Packages/PuggleDBKit`: `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path
/// ../../../.build-<worktree> --filter RedshiftOpsLiveTests`.
@Suite("Live: Redshift operations", .enabled(if: RedshiftLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct RedshiftOpsLiveTests {
    // MARK: Helpers

    /// A session signed in as `user` (the URL's unless another is named) to the cluster, or to the workgroup when `url`
    /// is `RedshiftLive.serverlessURL`, its TLS checked against the run's CA.
    static func signedIn(_ url: String? = RedshiftLive.url, as user: String? = nil) async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts(of: url), "The run gives no URL for the endpoint.")
        let name = user ?? parts.user
        let password = try #require(name == parts.user ? parts.password : RedshiftLive.password(of: name), "The run gives no password for \(name).")
        var profile = RedshiftProfile(name: "Ops live check", deployment: RedshiftEndpoint(host: parts.host)?.deployment ?? .provisioned,
                                      host: parts.host, port: parts.port, database: parts.database, user: name, authentication: .password)
        profile.tls.caCertificate = CACertificate(fileName: "stand-in-ca.pem", pem: try #require(RedshiftLive.caPEM, "The run gives no CA."))
        return try await RedshiftConnector().open(profile, secrets: ConnectionSecrets(password: password))
    }

    /// A connection of its own on `session`, outside its pool, and the process ID the server gave it when it signed in.
    static func connection(on session: any RedshiftSession) async throws -> (connection: any RedshiftConnection, processID: Int) {
        let connection = try await session.openRedshiftConnection(to: session.profile.database)
        return (connection, Int(connection.processID))
    }

    /// A new table's name, unique to the run.
    static func tableName() -> String {
        "puggledb_ops_\(UInt32.random(in: 1...UInt32.max))"
    }

    /// Runs `sql` on `connection` in a task of its own, for a statement that waits on a lock until something stops it:
    /// the task gives the error that stopped it, nil when it finished.
    static func start(_ sql: String, on connection: any RelationalConnection) -> Task<(any Error)?, Never> {
        Task {
            do {
                _ = try await connection.execute(sql)
                return nil
            } catch {
                return error
            }
        }
    }

    /// The error running `sql` on `connection` ends with; nil when it runs.
    static func failure(of sql: String, on connection: any RelationalConnection) async -> (any Error)? {
        do {
            _ = try await connection.execute(sql)
            return nil
        } catch {
            return error
        }
    }

    /// The SQLSTATE the server gave for `error`; nil for no error, or one that isn't the server's.
    static func code(of error: (any Error)?) -> String? {
        (error as? any RelationalServerError)?.serverMessage.code
    }

    /// What the server said in an error; the error's description when it isn't the server's.
    static func said(_ error: (any Error)?) -> String {
        guard let error else { return "nothing: it finished" }
        return (error as? any RelationalServerError)?.serverMessage.message ?? String(describing: error)
    }

    /// Reads Running Queries on the cluster until it lists a statement whose text holds `text`, for up to ten seconds.
    /// Only on the cluster: a workgroup's test reads once (`waitUntilSent`).
    static func runningStatement(containing text: String, on session: any RedshiftSession) async throws
        -> (snapshot: RedshiftOpsRunning.Snapshot, statement: RedshiftOpsQuery?) {
        let deadline = Date().addingTimeInterval(10)
        while true {
            let snapshot = try await RedshiftOpsRunning.read(on: session, deployment: .provisioned)
            let statement = snapshot.queries.first { $0.text.contains(text) }
            if statement != nil || Date() >= deadline { return (snapshot, statement) }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Waits until a session has sent the stand-in a statement holding `text` (its events, not the workgroup's views), and
    /// a moment more for the statement to reach the lock it waits on; whether it was sent.
    static func waitUntilSent(_ text: String) async -> Bool {
        let sent = await RedshiftLive.waitForEvent(named: "statement", seconds: 10) { ($0["text"] ?? "").contains(text) }
        try? await Task.sleep(for: .milliseconds(500))
        return sent
    }

    /// Ends what a test started, whatever happened: the connections (closing one rolls its transaction back, which lets
    /// a waiting statement finish), a statement still waiting, the table (dropped by the first session, its owner) and the
    /// sessions.
    static func cleanUp(table: String, connections: [any RelationalConnection], waiting: Task<(any Error)?, Never>?,
                        sessions: [any RedshiftSession]) async {
        for connection in connections { await connection.close() }
        _ = await waiting?.value
        if let owner = sessions.first { _ = try? await owner.execute("DROP TABLE IF EXISTS public.\(table)", in: owner.defaultDatabase) }
        for session in sessions { await session.disconnect() }
    }

    // MARK: Cancel

    @Test("On the cluster a statement waiting for another session's lock runs under the process STV_RECENTS names; Locks and Transactions says whose lock it waits for; a superuser's CANCEL through the superuser queue stops it with Redshift's words, after which its session refuses statements (25P02) until ROLLBACK and then works, its locks gone; the history has it as canceled")
    func clusterCancel() async throws {
        try await RedshiftLive.withOverrides {
            let table = Self.tableName()
            let puggle = try await Self.signedIn()
            let admin = try await Self.signedIn(as: "puggle_admin")
            _ = try await puggle.execute("CREATE TABLE public.\(table) (id integer)", in: puggle.defaultDatabase)
            let holder = try await Self.connection(on: puggle)
            let waiter = try await Self.connection(on: puggle)
            var waiting: Task<(any Error)?, Never>?
            do {
                let reported = try await waiter.connection.query("SELECT PG_BACKEND_PID()").rows.first?.first ?? nil
                #expect(reported == String(waiter.processID), "PG_BACKEND_PID() is the process ID the sign-in gave")
                _ = try await holder.connection.execute("BEGIN")
                _ = try await holder.connection.execute("LOCK public.\(table)")
                _ = try await waiter.connection.execute("BEGIN")
                let statementText = "SELECT COUNT(*) FROM public.\(table)"
                waiting = Self.start(statementText, on: waiter.connection)

                // Running Queries: the waiting statement, under the waiter's process, and both sessions.
                let (snapshot, found) = try await Self.runningStatement(containing: statementText, on: admin)
                let statement = try #require(found, "Running Queries doesn't list the waiting statement. \(snapshot.problems)")
                #expect(statement.isRunning && statement.sessionID == waiter.processID && statement.live?.processID == waiter.processID,
                        "\(statement)")
                #expect(RedshiftOpsStop.processID(of: statement, deployment: .provisioned) == waiter.processID)
                #expect(snapshot.problems.isEmpty, "\(snapshot.problems)")
                #expect(snapshot.readerSessionID != nil && snapshot.queries.allSatisfy { $0.sessionID != snapshot.readerSessionID })
                #expect(Set(snapshot.sessions.map(\.sessionID)).isSuperset(of: [holder.processID, waiter.processID]),
                        "\(snapshot.sessions.map(\.sessionID))")

                // Locks and Transactions: the waiter waits for the lock the holder's open transaction has on the table.
                let locks = try await RedshiftOpsLocks.read(on: admin, deployment: .provisioned)
                let wait = locks.waits.first { $0.waiter.processID == waiter.processID }
                #expect(wait?.lock.tableName == "public.\(table)" && wait?.lock.isGranted == false, "\(locks.waits)")
                #expect(wait?.holders.map(\.transaction.processID).contains(holder.processID) == true, "\(locks.waits)")
                #expect(locks.tableLocksVisibility == .shown && locks.problems.isEmpty, "\(locks.problems)")

                // CANCEL through the superuser queue stops the statement, not its transaction.
                try await RedshiftOpsStop.perform(.cancel, processID: waiter.processID, superuserQueue: true, on: admin)
                let error = await waiting?.value ?? nil
                waiting = nil
                let queryID = try #require(statement.queryID)
                // On a cluster Redshift's sentence names the query as the cluster's own views do (STV_INFLIGHT's `query`).
                let clusterQueryID = try #require(statement.live?.clusterQueryID, "STV_INFLIGHT doesn't list the waiting statement.")
                #expect(Self.said(error) == "Query (\(clusterQueryID)) cancelled on user's request")
                // The session's transaction block refuses every statement until ROLLBACK or ABORT (dg/r_CANCEL.html). Whether
                // SVV_TRANSACTIONS lists it meanwhile, AWS's pages don't say, so it isn't checked.
                #expect(await waiter.connection.transactionStatus == .failed)
                #expect(Self.code(of: await Self.failure(of: "SELECT 1", on: waiter.connection)) == "25P02")
                _ = try await waiter.connection.execute("ROLLBACK")
                let works = try await waiter.connection.query("SELECT 1").rows.first?.first ?? nil
                #expect(works == "1", "The session works after ROLLBACK.")
                let closed = try await RedshiftOpsLocks.read(on: admin, deployment: .provisioned)
                #expect(!closed.transactions.contains { $0.processID == waiter.processID }, "The waiter's locks are gone after ROLLBACK.")

                // The history has the statement, canceled.
                let page = try await RedshiftOpsHistory.read(on: admin, filter: RedshiftOpsHistoryFilter(range: .lastHour, status: .canceled,
                                                                                                          text: statementText))
                let logged = page.queries.first { $0.queryID == queryID }
                #expect(logged?.status == "canceled" && logged?.errorMessage.contains("cancelled on user's request") == true,
                        "\(page.queries.map { "\($0.queryID ?? 0) \($0.status) \($0.errorMessage)" })")
            } catch {
                await Self.cleanUp(table: table, connections: [holder.connection, waiter.connection], waiting: waiting, sessions: [puggle, admin])
                throw error
            }
            await Self.cleanUp(table: table, connections: [holder.connection, waiter.connection], waiting: waiting, sessions: [puggle, admin])
        }
    }

    @Test("On the workgroup one read of Running Queries lists the waiting statement under its SYS_QUERY_HISTORY session and the sessions from SYS_SESSION_HISTORY, one read of Locks and Transactions says whose lock it waits for, and CANCEL by that session_id stops a user's own statement, whose session refuses statements (25P02) until ROLLBACK")
    func workgroupCancel() async throws {
        try await RedshiftLive.withOverrides {
            let url = try #require(RedshiftLive.serverlessURL, "The run gives no workgroup.")
            let table = Self.tableName()
            let puggle = try await Self.signedIn(url)
            _ = try await puggle.execute("CREATE TABLE public.\(table) (id integer)", in: puggle.defaultDatabase)
            let holder = try await Self.connection(on: puggle)
            let waiter = try await Self.connection(on: puggle)
            var waiting: Task<(any Error)?, Never>?
            do {
                let reported = try await waiter.connection.query("SELECT PG_BACKEND_PID()").rows.first?.first ?? nil
                #expect(reported == String(waiter.processID), "PG_BACKEND_PID() is the process ID the sign-in gave")
                _ = try await holder.connection.execute("BEGIN")
                _ = try await holder.connection.execute("LOCK public.\(table)")
                _ = try await waiter.connection.execute("BEGIN")
                let statementText = "SELECT COUNT(*) FROM public.\(table)"
                waiting = Self.start(statementText, on: waiter.connection)
                #expect(await Self.waitUntilSent(statementText))

                let snapshot = try await RedshiftOpsRunning.read(on: puggle, deployment: .serverless)
                let statement = try #require(snapshot.queries.first { $0.text.contains(statementText) },
                                             "Running Queries doesn't list the waiting statement. \(snapshot.problems)")
                #expect(statement.isRunning && statement.sessionID == waiter.processID && statement.live == nil, "\(statement)")
                #expect(snapshot.problems.isEmpty, "\(snapshot.problems)")
                #expect(Set(snapshot.sessions.map(\.sessionID)).isSuperset(of: [holder.processID, waiter.processID]),
                        "\(snapshot.sessions.map(\.sessionID))")
                let processID = try #require(RedshiftOpsStop.processID(of: statement, deployment: .serverless))
                #expect(processID == waiter.processID)

                let locks = try await RedshiftOpsLocks.read(on: puggle, deployment: .serverless)
                let wait = locks.waits.first { $0.waiter.processID == waiter.processID }
                #expect(wait?.lock.tableName == "public.\(table)" && wait?.holders.map(\.transaction.processID).contains(holder.processID) == true,
                        "\(locks.waits)")
                #expect(locks.tableLocksVisibility == .notOnServerless && locks.problems.isEmpty, "\(locks.problems)")

                try await RedshiftOpsStop.perform(.cancel, processID: processID, on: puggle)
                let error = await waiting?.value ?? nil
                waiting = nil
                let queryID = try #require(statement.queryID)
                #expect(Self.said(error) == "Query (\(queryID)) cancelled on user's request")
                #expect(await waiter.connection.transactionStatus == .failed)
                #expect(Self.code(of: await Self.failure(of: "SELECT 1", on: waiter.connection)) == "25P02")
                _ = try await waiter.connection.execute("ROLLBACK")
                let works = try await waiter.connection.query("SELECT 1").rows.first?.first ?? nil
                #expect(works == "1", "The session works after ROLLBACK.")
            } catch {
                await Self.cleanUp(table: table, connections: [holder.connection, waiter.connection], waiting: waiting, sessions: [puggle])
                throw error
            }
            await Self.cleanUp(table: table, connections: [holder.connection, waiter.connection], waiting: waiting, sessions: [puggle])
        }
    }

    // MARK: Terminate

    @Test("PG_TERMINATE_BACKEND ends a session of the user's own: its next statement fails and its lock goes with it; another user's session stays, and the error says a superuser can end it")
    func terminate() async throws {
        try await RedshiftLive.withOverrides {
            let table = Self.tableName()
            let puggle = try await Self.signedIn()
            let limited = try await Self.signedIn(as: "puggle_limited")
            _ = try await puggle.execute("CREATE TABLE public.\(table) (id integer)", in: puggle.defaultDatabase)
            let holder = try await Self.connection(on: puggle)
            let checker = try await Self.connection(on: puggle)
            let other = try await Self.connection(on: limited)
            do {
                _ = try await holder.connection.execute("BEGIN")
                _ = try await holder.connection.execute("LOCK public.\(table)")
                try await RedshiftOpsStop.perform(.terminate, processID: holder.processID, on: puggle)
                await #expect(throws: (any Error).self, "The ended session's next statement fails") {
                    _ = try await holder.connection.execute("SELECT 1")
                }

                // The lock went with the session: another reads the table at once (or fails after ten seconds).
                _ = try await checker.connection.execute("SET statement_timeout TO 10000")
                let count = try await checker.connection.query("SELECT COUNT(*) FROM public.\(table)").rows.first?.first ?? nil
                #expect(count == "0")

                // Another user's session is out of an ordinary user's reach.
                do {
                    try await RedshiftOpsStop.perform(.terminate, processID: other.processID, on: puggle)
                    Issue.record("puggle ended puggle_limited's session.")
                } catch {
                    #expect(RedshiftOpsStop.failure(error, action: .terminate).hasSuffix("Terminating another user’s session takes a superuser."),
                            "\(Self.said(error))")
                }
                let alive = try await other.connection.query("SELECT 1").rows.first?.first ?? nil
                #expect(alive == "1")
            } catch {
                await Self.cleanUp(table: table, connections: [holder.connection, checker.connection, other.connection], waiting: nil,
                                   sessions: [puggle, limited])
                throw error
            }
            await Self.cleanUp(table: table, connections: [holder.connection, checker.connection, other.connection], waiting: nil,
                               sessions: [puggle, limited])
        }
    }

    // MARK: History

    @Test("Query History finds a statement just run by words in it, with its user, database, type and status; one longer than 4,000 characters is read whole from SYS_QUERY_TEXT, newline and backslash as sent; STL_QUERY has the cluster's queries for it; another ordinary user doesn't see it and a superuser does")
    func history() async throws {
        try await RedshiftLive.withOverrides {
            let marker = "puggledb ops history \(UInt32.random(in: 1...UInt32.max))"
            let sql = "SELECT '\(marker)' AS marker, -- a back\\slash in a comment\n'\(String(repeating: "x", count: 4_200))' AS filler"
            let puggle = try await Self.signedIn()
            let limited = try await Self.signedIn(as: "puggle_limited")
            let admin = try await Self.signedIn(as: "puggle_admin")
            do {
                _ = try await puggle.query(sql, in: puggle.defaultDatabase)

                let filter = RedshiftOpsHistoryFilter(range: .lastHour, status: .succeeded, user: "puggle", text: marker)
                let page = try await RedshiftOpsHistory.read(on: puggle, filter: filter)
                let statement = try #require(page.queries.first { $0.text.hasPrefix("SELECT '\(marker)'") },
                                             "The history doesn't list the statement: \(page.queries.map(\.text))")
                #expect(statement.user == "puggle" && statement.database == "dev" && statement.queryType == "SELECT" && statement.status == "success",
                        "\(statement)")
                #expect(statement.textMayBeCut && statement.text.count < sql.count)
                #expect(try await RedshiftOpsHistory.fullText(of: statement, on: puggle) == sql)

                let cluster = try await RedshiftOpsHistory.clusterQueries(for: statement, on: puggle)
                #expect(!cluster.isEmpty && cluster.allSatisfy { $0.processID == statement.sessionID }, "\(cluster)")

                let others = try await RedshiftOpsHistory.read(on: limited, filter: RedshiftOpsHistoryFilter(range: .lastHour, text: marker))
                #expect(!others.queries.contains { $0.queryID == statement.queryID } && others.mayBeOwnOnly)
                let everyone = try await RedshiftOpsHistory.read(on: admin, filter: RedshiftOpsHistoryFilter(range: .lastHour, text: marker))
                #expect(everyone.queries.contains { $0.queryID == statement.queryID })
            } catch {
                for session in [puggle, limited, admin] { await session.disconnect() }
                throw error
            }
            for session in [puggle, limited, admin] { await session.disconnect() }
        }
    }
}
