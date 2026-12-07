#if DEBUG
import AppKit
import PuggleDBKit

/// Cancel Query… and Terminate Session… live, against the local Redshift stand-in: a statement left waiting for a lock
/// that another session of the check's own holds is canceled from Running Queries (by STV_RECENTS' process on a cluster,
/// SYS_QUERY_HISTORY's session on a workgroup), then the session holding the lock is ended from Locks and Transactions.
/// Each tool reads once the statement has had time to start waiting, as a person clicking Refresh would; only a
/// cluster's list is read again, while it doesn't show the statement yet.
///
/// Every wait has a limit (`redshiftLiveStopLimit`), and a check that runs out says what it waited for. Whatever happens,
/// the check ends by rolling the holder's transaction back, which frees a statement still waiting, closing both sessions
/// of its own and dropping its table, so nothing stays locked for the areas after it.
extension SelfTest {
    /// How long, in seconds, the stop check waits for any one statement, review or list before it gives up on it.
    private static let redshiftLiveStopLimit = 10.0

    /// Part of the live ops checks (`checkRedshiftLiveOps`), once the stand-in runs Redshift's CANCEL.
    static func checkRedshiftLiveOpsStops(_ run: RedshiftLiveRun) async {
        let session = run.session
        let database = session.profile.database
        let limit = redshiftLiveStopLimit
        let table = "puggledb_ops_app_\(UInt32.random(in: 1...UInt32.max))"
        var holder: (any RedshiftConnection)?
        var waiter: (any RedshiftConnection)?
        let made = await redshiftOpsWithin(limit) {
            (try? await session.execute("CREATE TABLE public.\(table) (id integer)", in: session.defaultDatabase)) != nil
        }
        if made == true {
            holder = await redshiftOpsWithin(limit) { try? await session.openRedshiftConnection(to: database) } ?? nil
            waiter = await redshiftOpsWithin(limit) { try? await session.openRedshiftConnection(to: database) } ?? nil
        }
        var waiting: Task<String, Never>?
        if let holder, let waiter {
            waiting = await redshiftLiveStopsHold(holder: holder, waiter: waiter, table: table)
            if let waiting {
                await checkRedshiftLiveOpsCancel(run, waiter: waiter, waiting: waiting, table: table)
                await checkRedshiftLiveOpsTerminate(run, holder: holder)
            }
        } else {
            let why = made == nil ? "CREATE TABLE hadn’t come back after \(Int(limit)) s"
                : made == false ? "CREATE TABLE failed" : "a session of its own couldn’t be opened within \(Int(limit)) s"
            check("redshift live ops: a table and two sessions of the check’s own, for Cancel and Terminate", false, why)
        }
        await redshiftLiveStopsCleanUp(run, table: table, holder: holder, waiter: waiter, waiting: waiting)
    }

    /// Has `holder` lock the table in a transaction and `waiter` begin one, then has `waiter` count the table's rows, which
    /// waits for that lock: the task running the count, which gives what stopped it. Nil, the check failed, when the lock
    /// couldn't be taken in time.
    private static func redshiftLiveStopsHold(holder: any RedshiftConnection, waiter: any RedshiftConnection, table: String) async
        -> Task<String, Never>? {
        let limit = redshiftLiveStopLimit
        let held = await redshiftOpsWithin(limit) { () async -> Result<Void, any Error> in
            do {
                _ = try await holder.execute("BEGIN")
                _ = try await holder.execute("LOCK public.\(table)")
                _ = try await waiter.execute("BEGIN")
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        let name = "redshift live ops: one session holds a table’s lock while another waits for it"
        switch held {
        case .success?:
            break
        case .failure(let error)?:
            check(name, false, redshiftLiveStopSaid(error))
            return nil
        case nil:
            check(name, false, "BEGIN and LOCK hadn’t come back after \(Int(limit)) s")
            return nil
        }
        let statement = redshiftLiveStopStatement(table)
        let waiting = Task {
            do {
                _ = try await waiter.execute(statement)
                return "it finished"
            } catch {
                return redshiftLiveStopSaid(error)
            }
        }
        _ = await waitFor(1.5) { false }
        return waiting
    }

    /// Cancel Query… from Running Queries, on the statement `waiting` runs on `waiter`.
    private static func checkRedshiftLiveOpsCancel(_ run: RedshiftLiveRun, waiter: any RedshiftConnection, waiting: Task<String, Never>,
                                                   table: String) async {
        let controller = run.controller
        let deployment = RedshiftOpsTools.deployment(of: run.open)
        let limit = redshiftLiveStopLimit
        let waiterID = Int(waiter.processID)
        let statementText = redshiftLiveStopStatement(table)
        let running = controller.openRedshiftRunningQueries(on: run.open)
        let deadline = Date().addingTimeInterval(15)
        var found: RedshiftOpsQuery?
        var read = false
        repeat {
            _ = await waitFor(limit) { !running.reading.isReading }
            let before = running.snapshot?.readAt
            running.refresh()
            read = await waitFor(limit) { running.snapshot?.readAt != before && !running.reading.isReading }
            found = running.snapshot?.queries.first { $0.text.contains(statementText) }
        } while found == nil && deployment == .provisioned && Date() < deadline
        guard let statement = found else {
            check("redshift live ops: Running Queries lists a statement waiting for a lock", false,
                  read ? running.reading.problem ?? running.snapshot?.problems.joined(separator: " | ") ?? "it isn’t listed"
                      : "Running Queries hadn’t read its list \(Int(limit)) s after Refresh")
            return
        }
        running.pane = .queries
        running.querySelection = [statement.id]
        controller.cancelRedshiftRunningQuery(nil)
        guard let review = await redshiftLiveStopReview(titled: "Cancel the query in session \(waiterID)?") else {
            check("redshift live ops: Cancel Query… shows its review", false, RelationalChangeState.shown?.title ?? "none")
            await redshiftLiveStopCloseSheets(run.window)
            return
        }
        let statements = review.change.statements
        let ran = await redshiftOpsWithin(limit) { await review.run() }
        let said = await redshiftOpsWithin(limit) { await waiting.value }
        let told = await waitFor(limit) { running.notice?.text.hasPrefix(RedshiftOpsStop.success(.cancel, processID: waiterID)) == true }
        var status: RelationalTransactionStatus?
        if said != nil { status = await waiter.transactionStatus }
        var waited: [String] = []
        if ran == nil { waited.append("the review hadn’t run \(Int(limit)) s after Run") }
        if said == nil { waited.append("the waiting statement hadn’t stopped \(Int(limit)) s after the CANCEL") }
        if !told { waited.append("Running Queries said nothing of the stop") }
        check("redshift live ops: Cancel Query… sends CANCEL with the waiting statement’s " + (deployment == .provisioned ? "process" : "session")
                  + ", which stops it with Redshift’s words and leaves the session to end its transaction with ROLLBACK",
              statements == ["CANCEL \(waiterID)"] && ran == true && told && said?.hasSuffix("cancelled on user's request") == true && status == .failed,
              (waited.isEmpty ? "" : waited.joined(separator: "; ") + " / ") + statements.joined(separator: "; ") + " / " + (said ?? "") + " / "
                  + (review.problem ?? running.notice?.text ?? ""))
        await redshiftLiveStopCloseSheets(run.window)
        // A statement that stopped leaves its session's transaction for ROLLBACK to end. One still waiting is left to the
        // clean-up, which frees it by ending the holder's transaction first: a ROLLBACK sent now would only wait behind it.
        if said != nil { _ = await redshiftOpsWithin(limit) { _ = try? await waiter.execute("ROLLBACK") } }
    }

    /// Terminate Session… from Locks and Transactions, on the session holding the lock.
    private static func checkRedshiftLiveOpsTerminate(_ run: RedshiftLiveRun, holder: any RedshiftConnection) async {
        let controller = run.controller
        let limit = redshiftLiveStopLimit
        let holderID = Int(holder.processID)
        let locks = controller.openRedshiftLocks(on: run.open)
        _ = await waitFor(limit) { !locks.reading.isReading }
        let before = locks.snapshot?.readAt
        locks.refresh()
        let read = await waitFor(limit) { locks.snapshot?.readAt != before && !locks.reading.isReading }
        guard let holding = locks.snapshot?.transactions.first(where: { $0.processID == holderID }) else {
            check("redshift live ops: Locks and Transactions lists the transaction holding the lock", false,
                  read ? locks.reading.problem ?? locks.snapshot?.problems.joined(separator: " | ") ?? "it isn’t listed"
                      : "Locks and Transactions hadn’t read its lists \(Int(limit)) s after Refresh")
            return
        }
        locks.pane = .transactions
        locks.selection = [holding.id]
        controller.terminateRedshiftSelectedSession(nil)
        guard let review = await redshiftLiveStopReview(titled: "Terminate session \(holderID)?") else {
            check("redshift live ops: Terminate Session… shows its review", false, RelationalChangeState.shown?.title ?? "none")
            await redshiftLiveStopCloseSheets(run.window)
            return
        }
        let statements = review.change.statements
        let ran = await redshiftOpsWithin(limit) { await review.run() }
        _ = await waitFor(0.5) { false }
        let ended = await redshiftOpsWithin(limit) { (try? await holder.execute("SELECT 1")) == nil }
        var waited: [String] = []
        if ran == nil { waited.append("the review hadn’t run \(Int(limit)) s after Run") }
        if ended == nil { waited.append("SELECT 1 on the ended session hadn’t come back after \(Int(limit)) s") }
        check("redshift live ops: Terminate Session… from Locks and Transactions ends the session holding the lock",
              statements == ["SELECT PG_TERMINATE_BACKEND(\(holderID))"] && ran == true && ended == true,
              (waited.isEmpty ? "" : waited.joined(separator: "; ") + " / ") + statements.joined(separator: "; ") + " / "
                  + (review.problem ?? locks.notice?.text ?? ""))
        await redshiftLiveStopCloseSheets(run.window)
    }

    /// Leaves nothing behind, whatever happened before: the holder's transaction rolled back, which frees a statement still
    /// waiting for its lock, and its session closed; the waiter's statement over, its transaction rolled back and its
    /// session closed; and the table dropped on a session of its own whose statements stop after ten seconds, so a lock
    /// left anywhere can't hold the drop up. Fails naming what it couldn't do.
    private static func redshiftLiveStopsCleanUp(_ run: RedshiftLiveRun, table: String, holder: (any RedshiftConnection)?,
                                                 waiter: (any RedshiftConnection)?, waiting: Task<String, Never>?) async {
        let session = run.session
        let database = session.profile.database
        let limit = redshiftLiveStopLimit
        var problems: [String] = []
        if let holder {
            _ = await redshiftOpsWithin(limit) { _ = try? await holder.execute("ROLLBACK") }
            if await redshiftOpsWithin(limit, { await holder.close() }) == nil {
                problems.append("the holder’s session hadn’t closed after \(Int(limit)) s")
            }
        }
        if let waiting, await redshiftOpsWithin(limit, { await waiting.value }) == nil {
            problems.append("the waiting statement was still waiting \(Int(limit)) s after the holder’s transaction ended")
        }
        if let waiter {
            _ = await redshiftOpsWithin(limit) { _ = try? await waiter.execute("ROLLBACK") }
            if await redshiftOpsWithin(limit, { await waiter.close() }) == nil {
                problems.append("the waiter’s session hadn’t closed after \(Int(limit)) s")
            }
        }
        let dropped = await redshiftOpsWithin(limit) { () async -> String? in
            guard let cleaner = try? await session.openRedshiftConnection(to: database) else { return "no session could be opened to drop it" }
            var failure: String?
            do {
                _ = try await cleaner.execute("SET statement_timeout TO 10000")
                _ = try await cleaner.execute("DROP TABLE IF EXISTS public.\(table)")
            } catch {
                failure = redshiftLiveStopSaid(error)
            }
            await cleaner.close()
            return failure
        }
        switch dropped {
        case .some(nil): break
        case .some(let failure?): problems.append("public.\(table) wasn’t dropped: " + failure)
        case nil: problems.append("public.\(table) hadn’t been dropped after \(Int(limit)) s")
        }
        problems += await redshiftLiveStopsLeft(run, table: table, sessions: [holder, waiter].compactMap { $0.map { Int($0.processID) } })
        check("redshift live ops: Cancel and Terminate leave nothing behind: no transaction or session of their own, and no table",
              problems.isEmpty, problems.joined(separator: "; "))
    }

    /// What the server still has of the check once it cleaned up: its own sessions still signed in (a session that's gone
    /// holds no transaction or lock), and its table. A cluster's sessions are read again for up to five seconds, as a
    /// session ends a moment after its connection closes; a workgroup's are read once, a second later, since each read is
    /// billed.
    private static func redshiftLiveStopsLeft(_ run: RedshiftLiveRun, table: String, sessions: [Int]) async -> [String] {
        let session = run.session
        let limit = redshiftLiveStopLimit
        let isCluster = RedshiftOpsTools.deployment(of: run.open) == .provisioned
        var left: [String] = []
        if !sessions.isEmpty {
            let list = sessions.map(String.init).joined(separator: ", ")
            let sql = isCluster ? "SELECT process FROM stv_sessions WHERE process IN (\(list))"
                : "SELECT session_id FROM sys_session_history WHERE status = 'active' AND session_id IN (\(list))"
            let deadline = Date().addingTimeInterval(isCluster ? 5 : 1)
            if !isCluster { _ = await waitFor(1) { false } }
            var open: [String]?
            repeat {
                open = await redshiftOpsWithin(limit) {
                    (try? await session.query(sql, in: session.defaultDatabase))?.rows.compactMap { $0.first ?? nil }
                } ?? nil
                if open?.isEmpty != false || !isCluster || Date() >= deadline { break }
                _ = await waitFor(0.25) { false }
            } while true
            if let open, !open.isEmpty {
                left.append("sessions of its own still signed in: " + open.joined(separator: ", "))
            } else if open == nil {
                left.append("its sessions couldn’t be looked for")
            }
        }
        let tableSQL = "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 'public' AND tablename = " + RedshiftLiterals.string(table)
        let tables = await redshiftOpsWithin(limit) {
            (try? await session.query(tableSQL, in: session.defaultDatabase))?.rows.first?.first ?? nil
        } ?? nil
        if tables != "0" { left.append(tables == nil ? "public.\(table) couldn’t be looked for" : "public.\(table) is still there") }
        return left
    }

    /// The statement the waiter runs, which waits for the holder's lock.
    private static func redshiftLiveStopStatement(_ table: String) -> String {
        "SELECT COUNT(*) FROM public.\(table)"
    }

    /// What the server said in an error; the error's description when it isn't the server's.
    nonisolated private static func redshiftLiveStopSaid(_ error: any Error) -> String {
        (error as? any RelationalServerError)?.serverMessage.message ?? String(describing: error)
    }

    /// The review showing, once one titled `title` shows within `redshiftLiveStopLimit` seconds.
    private static func redshiftLiveStopReview(titled title: String) async -> RelationalChangeState? {
        _ = await waitFor(redshiftLiveStopLimit) { RelationalChangeState.shown?.title == title }
        guard let review = RelationalChangeState.shown, review.title == title else { return nil }
        return review
    }

    /// Closes the review showing, if any, and the sheets left on `window`.
    private static func redshiftLiveStopCloseSheets(_ window: NSWindow) async {
        RelationalChangeState.shown?.close()
        for _ in 0..<5 {
            guard let sheet = window.attachedSheet else { break }
            window.endSheet(sheet)
        }
        _ = await waitFor { window.attachedSheet == nil }
    }
}
#endif
