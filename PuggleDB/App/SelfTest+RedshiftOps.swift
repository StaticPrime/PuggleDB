#if DEBUG
import AppKit
import PuggleDBKit

/// The Ops area's checks: running queries and sessions with Cancel and Terminate, locks, query history and WLM.
///
/// Offline, against the made-up account's activity (`SampleRedshiftOps`): the made-up answers themselves; the menu bar's
/// and a database's context menu's commands; Running Queries on a provisioned cluster (the views it reads, each
/// statement's session, WLM state and queue, the sessions, the automatic refresh that's off until chosen); Cancel
/// Query… and Terminate Session… with their reviews, the superuser queue, a stop whose session has ended, and the list's
/// own session refused; Locks and Transactions (who waits on whom, an idle transaction, STV_LOCKS' table update); Query
/// History (its filters, a failed statement, the result cache, a statement read whole from SYS_QUERY_TEXT, a cluster's
/// own queries, Open Query in New Console); Workload's queues; Set Query Group…; then a Serverless connection (no STV_
/// view, no automatic refresh, a stop that doesn't read again, the workgroup's queues from its settings, and no AWS
/// access) and a regular user's (only their own rows, and lists that say so).
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift ops".
    static func checkRedshiftOps(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        checkRedshiftOpsAnswers()
        checkRedshiftOpsMenuBar()
        checkRedshiftOpsExplorer(controller, open: open)
        let tabsBefore = Set(controller.workspace.tabs.map(\.id))
        await checkRedshiftOpsRunning(controller, open: open)
        await checkRedshiftOpsLocks(controller, open: open)
        await checkRedshiftOpsHistory(controller, open: open)
        await checkRedshiftOpsWorkload(controller, open: open)
        await checkRedshiftOpsQueryGroup(controller, open: open)
        await redshiftOpsCloseSheets(controller.window)
        for tab in controller.workspace.tabs where !tabsBefore.contains(tab.id) { controller.workspace.removeTab(tab.id) }
        await checkRedshiftOpsServerless(controller)
        await checkRedshiftOpsRegularUser(controller)
        controller.workspace.treeSelection = .connection(open.id)
        MenuBuilder.follow(.redshift)
    }

    // MARK: Helpers

    /// The review showing now, once one titled `title` shows.
    private static func redshiftOpsReview(titled title: String) async -> RelationalChangeState? {
        _ = await waitFor(10) { RelationalChangeState.shown?.title == title }
        guard let review = RelationalChangeState.shown, review.title == title else { return nil }
        return review
    }

    private static func redshiftOpsCloseSheets(_ window: NSWindow?) async {
        if let review = RelationalChangeState.shown { review.close() }
        if let sheet = RedshiftOpsQueryGroupSheet.shown { sheet.close() }
        while let window, let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor { window?.attachedSheet == nil }
    }

    /// What the made-up sessions were sent since `start`, each without the semicolon a review ends its statements with.
    private static func redshiftOpsSent(since start: Int) -> [String] {
        SampleRedshift.recorder.sentSQL.dropFirst(start).map { sql in
            var statement = sql.trimmingCharacters(in: .whitespacesAndNewlines)
            if statement.hasSuffix(";") { statement.removeLast() }
            return statement
        }
    }

    /// Whether `list` holds `wanted` in order, with anything between.
    private static func redshiftOpsHolds(_ list: [String], inOrder wanted: [String]) -> Bool {
        var rest = wanted[...]
        for item in list where item == rest.first { rest = rest.dropFirst() }
        return rest.isEmpty
    }

    /// Lets a moment pass, for checks that nothing more happens.
    private static func redshiftOpsPause(_ seconds: Double = 0.5) async {
        _ = await waitFor(seconds) { false }
    }

    /// A connection saved to the library and signed in in the window beside the window's own, once the window has fallen
    /// quiet (`waitForRedshiftQuiet`: the explorer has read what it reads by itself for it, its Databases folder among it,
    /// and the made-up sessions have been sent nothing for a moment), so a check counting every statement sent afterwards
    /// sees what it asked for and what the app sent on its own since, never the tail of the sign-in. Nil when it couldn't
    /// sign in.
    private static func redshiftOpsConnect(_ saved: SavedConnection, in controller: RedshiftWindowController) async -> RelationalOpenConnection? {
        let name = "redshift ops: “\(saved.displayName)” signs in beside the window’s connection, and the window finishes reading what it reads by itself"
        try? await controller.workspace.app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        let before = SampleRedshift.recorder.sentSQL.count
        let open = controller.workspace.connect(saved)
        guard await waitFor(15, { open.redshiftSession != nil && open.databases != nil }) else {
            check(name, false, "\(open.state)")
            return nil
        }
        let quiet = await waitForRedshiftQuiet(controller, "redshift ops", "once “\(saved.displayName)” signed in")
        check(name, quiet,
              "explorer \(open.explorerRoots.map { $0.map(\.title).joined(separator: ", ") } ?? "unread"), loading \(open.loadingNodes.sorted()); sent "
                  + "since signing in: " + redshiftOpsSent(since: before).joined(separator: " | "))
        return open
    }

    private static func redshiftOpsDisconnect(_ saved: SavedConnection, in controller: RedshiftWindowController) async {
        await redshiftOpsCloseSheets(controller.window)
        controller.workspace.disconnect(saved.id)
        await controller.workspace.app.library.delete([saved.id])
    }

    // MARK: The made-up answers

    private static func checkRedshiftOpsAnswers() {
        var state = SampleRedshiftSessionState(database: "dev", user: SampleRedshift.user, deployment: .provisioned, processID: 1_073_911_001)
        func answer(_ sql: String) -> [RelationalEvent] { SampleRedshiftData.answer(to: sql, state: &state) }
        func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
            events.flatMap { event -> [RelationalRow] in
                if case .rows(let batch) = event { return batch.rows }
                return []
            }
        }
        func failure(_ events: [RelationalEvent]) -> RelationalMessage? {
            for event in events {
                if case .message(let message) = event, message.severity == .error { return message }
            }
            return nil
        }

        let users = rows(answer(RedshiftOpsViewer.sql))
        let current = users.filter { $0.last == "1" }
        let pieces = rows(answer(RedshiftOpsQueryText.piecesSQL(queryID: SampleRedshiftOps.longStatementID)))
        let whole = RedshiftOpsQueryText.assembled(pieces.compactMap { row -> (sequence: Int, text: String)? in
            guard row.count == 2, let sequence = row[0].flatMap({ Int($0) }) else { return nil }
            return (sequence: sequence, text: row[1] ?? "")
        })
        check("redshift ops sample: PG_USER marks the signed-in user, and SYS_QUERY_TEXT’s pieces of a long statement make it whole again",
              users.count == SampleRedshiftData.users.count && current.count == 1 && current.first?[1] == "puggle" && current.first?[2] == "t"
                  && pieces.count == 2 && whole == SampleRedshiftOps.longStatement,
              "\(current) \(pieces.count) \(whole.count)/\(SampleRedshiftOps.longStatement.count)")

        let missing = failure(answer("CANCEL \(SampleRedshiftOps.missingSession)"))
        let canceled = answer("CANCEL \(SampleRedshiftOps.reportSession)")
        state.deployment = .serverless
        let noSessions = failure(answer(RedshiftOpsRunning.clusterSessionsSQL))
        state.deployment = .provisioned
        state.user = "analyst"
        let othersRefused = failure(answer("SELECT PG_TERMINATE_BACKEND(\(SampleRedshiftOps.loadSession))"))
        let own = rows(answer("SELECT PG_TERMINATE_BACKEND(\(SampleRedshiftOps.idleSession))"))
        let noLocks = rows(answer(RedshiftOpsLocks.tableLocksSQL))
        let sentence = missing.map { RedshiftOpsStop.failure(RelationalStatementError($0), action: .cancel) } ?? ""
        check("redshift ops sample: CANCEL of a session that isn’t there fails, a workgroup has no STV_ views, and a regular user stops only their own "
                  + "sessions and sees none of STV_LOCKS",
              missing?.code == "XX000" && sentence.hasPrefix("That session has ended") && failure(canceled) == nil && noSessions?.code == "42P01"
                  && othersRefused?.code == "42501" && own == [["1"]] && noLocks.isEmpty,
              "\(sentence) | \(noSessions?.message ?? "nil") | \(othersRefused?.message ?? "nil") | \(own) | \(noLocks.count)")
    }

    // MARK: Menus

    private static func checkRedshiftOpsMenuBar() {
        typealias W = RedshiftWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.redshift)
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func holder(_ action: Selector) -> String? { menuItem(action)?.menu?.title }
        let named: [(Selector, String, String)] = [
            (#selector(W.showRedshiftRunningQueries(_:)), "Running Queries", "Connection"),
            (#selector(W.showRedshiftLocks(_:)), "Locks and Transactions", "Connection"),
            (#selector(W.showRedshiftQueryHistory(_:)), "Query History", "Connection"),
            (#selector(W.showRedshiftWorkload(_:)), "Workload", "Connection"),
            (#selector(W.openRedshiftSelectedQuery(_:)), "Open Query in New Console", "Tools"),
            (#selector(W.cancelRedshiftRunningQuery(_:)), "Cancel Query…", "Tools"),
            (#selector(W.terminateRedshiftSelectedSession(_:)), "Terminate Session…", "Tools"),
            (#selector(W.setRedshiftQueryGroup(_:)), "Set Query Group…", "Tools"),
        ]
        let wrong = named.filter { menuItem($0.0)?.title != $0.1 || menuItem($0.0)?.isHidden != false || holder($0.0) != $0.2 }
            .map { "\($0.1) in \(holder($0.0) ?? "nothing")" }
        check("redshift ops: the menu bar has Running Queries, Locks and Transactions, Query History and Workload in Connection, and Open Query in "
                  + "New Console, Cancel Query…, Terminate Session… and Set Query Group… in Tools",
              wrong.isEmpty, wrong.joined(separator: ", "))
        MenuBuilder.follow(.mongoDB)
        check("redshift ops: …which leave the menu bar in other kinds’ windows", named.allSatisfy { menuItem($0.0)?.isHidden == true })
        MenuBuilder.follow(.redshift)
    }

    private static func checkRedshiftOpsExplorer(_ controller: RedshiftWindowController, open: RelationalOpenConnection) {
        typealias W = RedshiftWindowController
        let node = RelationalExplorerNode(id: "redshift-ops-check:analytics", kind: RedshiftExplorerKind.database.rawValue, title: "analytics",
                                          symbol: RedshiftExplorerKind.database.symbol, database: "analytics")
        let menu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftOpsItems(for: node, connection: open, to: menu)
        let history = menu.items.first { $0.action == #selector(W.showRedshiftQueryHistory(_:)) }
        check("redshift ops: a database’s context menu opens its query history, Running Queries, and Locks and Transactions",
              history?.representedObject as? String == "analytics" && menu.contains(#selector(W.showRedshiftRunningQueries(_:)))
                  && menu.contains(#selector(W.showRedshiftLocks(_:))),
              menu.items.map(\.title).joined(separator: ", "))
    }

    // MARK: Running Queries, Cancel and Terminate

    private static func checkRedshiftOpsRunning(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        typealias W = RedshiftWindowController
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        let start = SampleRedshift.recorder.sentSQL.count
        controller.showRedshiftRunningQueries(nil)
        guard let model = workspace.selectedTab?.model as? RedshiftOpsRunningModel else {
            check("redshift ops: Connection ▸ Running Queries opens its tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let read = await waitFor(10) { model.snapshot != nil }
        let sent = redshiftOpsSent(since: start)
        let ids = model.snapshot?.queries.compactMap(\.queryID) ?? []
        check("redshift ops: Running Queries reads SYS_QUERY_HISTORY’s running and queued statements, with STV_RECENTS, STV_WLM_QUERY_STATE and "
                  + "STV_SESSIONS on a provisioned cluster, leaving out the one reading them",
              read && ids == [9_101, 9_102, 9_103, 9_104] && sent.contains(RedshiftOpsViewer.sql) && sent.contains { $0.contains("FROM sys_query_history") }
                  && sent.contains { $0.contains("FROM stv_recents") } && sent.contains(RedshiftOpsWorkload.queryStateSQL)
                  && sent.contains(RedshiftOpsRunning.clusterSessionsSQL) && !sent.contains { $0.contains("sys_session_history") },
              "\(ids) / " + (model.reading.problem ?? sent.joined(separator: " | ")))
        guard let snapshot = model.snapshot else { return }

        let report = snapshot.queries.first { $0.queryID == 9_101 }
        let queued = snapshot.queries.first { $0.queryID == 9_103 }
        let system = snapshot.queries.first { $0.queryID == 9_104 }
        check("redshift ops: …each with its session’s process, its query on the cluster, WLM’s state and queue, and Redshift’s own marked",
              report?.live?.processID == SampleRedshiftOps.reportSession && report?.live?.clusterQueryID == 41_101 && report?.live?.serviceClass == 100
                  && report?.user == "analyst" && report?.label == "reports" && report?.text.contains("\nFROM public.orders o") == true
                  && queued?.status == "queued" && queued?.live?.wlmState == "QueuedWaiting" && queued?.user == "IAM:jane"
                  && system?.isSystem == true && report?.isSystem == false,
              "\(String(describing: report?.live)) \(String(describing: queued?.live))")
        let sessions = Set(snapshot.sessions.map(\.sessionID))
        let reader = snapshot.readerSessionID ?? 0
        check("redshift ops: …and the sessions signed in, the list’s own among them, with no note that only some show to a superuser",
              sessions == Set(SampleRedshiftOps.sessions.map(\.id) + [reader]) && reader != 0 && !snapshot.queriesMayBeOwnOnly
                  && !model.notes.contains(RedshiftOpsViewer.ownRowsNote(.queries)),
              "\(sessions.sorted()) \(model.notes)")

        let offered = model.autoRefresh.isOffered && model.autoRefresh.intervals == [10, 30, 60] && model.autoRefresh.interval == nil
            && !model.autoRefresh.isRunning
        model.autoRefresh.interval = 10
        let started = model.autoRefresh.isRunning
        model.autoRefresh.interval = nil
        check("redshift ops: on a provisioned cluster the list reads by itself only once an interval is chosen, and stops when it’s turned off",
              offered && started && !model.autoRefresh.isRunning, model.autoRefresh.holdReason ?? "")

        // Open Query in New Console: the statement, ready to run.
        model.pane = .queries
        model.querySelection = ["q9101"]
        let tabs = workspace.tabs.count
        controller.openRedshiftSelectedQuery(nil)
        let console = workspace.selectedTab?.console
        check("redshift ops: Open Query in New Console puts the selected statement in a new console on its database, not run",
              workspace.tabs.count == tabs + 1 && console?.script == report?.text && console?.database == "dev", console?.script ?? "no console")
        if let tab = workspace.selectedTab, tab.console != nil { workspace.removeTab(tab.id) }
        workspace.selectedTabID = workspace.tab(of: model)?.id

        await checkRedshiftOpsCancel(controller, open: open, model: model)
        await checkRedshiftOpsTerminate(controller, open: open, model: model)
    }

    private static func checkRedshiftOpsCancel(_ controller: RedshiftWindowController, open: RelationalOpenConnection,
                                               model: RedshiftOpsRunningModel) async {
        typealias W = RedshiftWindowController
        let session = SampleRedshiftOps.reportSession
        model.pane = .queries
        model.querySelection = ["q9101"]
        let canCancel = controller.canPerformRedshiftOpsCommand(#selector(W.cancelRedshiftRunningQuery(_:))) == true && model.cancelRefusal == nil
        let before = SampleRedshift.recorder.sentSQL.count
        let opened = SampleRedshift.recorder.openedDatabases.count
        controller.cancelRedshiftRunningQuery(nil)
        if let review = await redshiftOpsReview(titled: "Cancel the query in session \(session)?") {
            let plain = review.change
            let offered = review.options.map(\.id) == [RedshiftOpsReviews.superuserQueueOption] && review.options.first?.isOn == false
            check("redshift ops: Cancel Query… is a destructive review of CANCEL with the session’s process ID, which shows the statement and says its "
                      + "transaction stays open",
                  canCancel && review.isDestructive && plain.statements == ["CANCEL \(session)"] && !plain.usesOwnConnection
                      && review.notes.contains(RedshiftOpsStop.cancelLeavesTransactionNote) && review.message.contains("SUM(o.total)") && offered,
                  plain.statements.joined(separator: "; ") + " / " + review.notes.joined(separator: " | "))
            if !review.options.isEmpty { review.options[0].isOn = true }
            let queued = review.change
            let ran = await review.run()
            let told = await waitFor(10) { model.notice?.text == RedshiftOpsStop.success(.cancel, processID: session) }
            let sent = redshiftOpsSent(since: before)
            let statements = ["SET query_group TO 'superuser'", "CANCEL \(session)", "RESET query_group"]
            check("redshift ops: …a superuser may send it through the superuser queue, on a connection of its own, and the list then says what Redshift "
                      + "was asked and reads again",
                  queued.statements == statements && queued.usesOwnConnection && ran && told && redshiftOpsHolds(sent, inOrder: statements)
                      && SampleRedshift.recorder.openedDatabases.count > opened,
                  (review.problem ?? model.notice?.text ?? "nothing") + " / " + sent.joined(separator: " | "))
        } else {
            check("redshift ops: Cancel Query… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)

        // A stop whose session has ended stays on its review, saying so.
        let gone = RedshiftOpsQuery(queryID: 1, sessionID: SampleRedshiftOps.missingSession, status: "running", text: "SELECT 1")
        controller.cancelRedshiftQuery(gone, on: open)
        if let review = await redshiftOpsReview(titled: "Cancel the query in session \(SampleRedshiftOps.missingSession)?") {
            let ran = await review.run()
            check("redshift ops: a stop whose session has ended stays on its review, which says so and to refresh",
                  !ran && review.problem?.hasPrefix("That session has ended") == true, review.problem ?? "nothing")
        } else {
            check("redshift ops: Cancel Query… shows its review for any running statement", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)
    }

    private static func checkRedshiftOpsTerminate(_ controller: RedshiftWindowController, open: RelationalOpenConnection,
                                                  model: RedshiftOpsRunningModel) async {
        typealias W = RedshiftWindowController
        let session = SampleRedshiftOps.loadSession
        _ = await waitFor(10) { !model.reading.isReading }
        model.pane = .queries
        model.querySelection = ["q9102"]
        let target = model.terminateTarget
        let canTerminate = controller.canPerformRedshiftOpsCommand(#selector(W.terminateRedshiftSelectedSession(_:))) == true
        controller.terminateRedshiftSelectedSession(nil)
        if let review = await redshiftOpsReview(titled: "Terminate session \(session)?") {
            let start = SampleRedshift.recorder.sentSQL.count
            check("redshift ops: Terminate Session… is a destructive review of PG_TERMINATE_BACKEND that says what the session is running",
                  target == session && canTerminate && review.isDestructive && review.change.statements == ["SELECT PG_TERMINATE_BACKEND(\(session))"]
                      && review.message.contains("INSERT INTO public.events"),
                  review.change.statements.joined(separator: "; ") + " / " + review.message)
            let ran = await review.run()
            let told = await waitFor(10) { model.notice?.text == RedshiftOpsStop.success(.terminate, processID: session) }
            check("redshift ops: …and once it ran, the list says the session was ended",
                  ran && told && redshiftOpsSent(since: start).contains("SELECT PG_TERMINATE_BACKEND(\(session))"),
                  review.problem ?? model.notice?.text ?? "nothing")
        } else {
            check("redshift ops: Terminate Session… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)

        _ = await waitFor(10) { !model.reading.isReading }
        model.pane = .sessions
        model.sessionSelection = model.snapshot?.readerSessionID.map { [$0] } ?? []
        check("redshift ops: the session a list was read on can’t be terminated from it",
              model.terminateRefusal == "That’s the session this list was read on."
                  && controller.canPerformRedshiftOpsCommand(#selector(W.terminateRedshiftSelectedSession(_:))) == false,
              model.terminateRefusal ?? "allowed")
        model.pane = .queries
    }

    // MARK: Locks and Transactions

    private static func checkRedshiftOpsLocks(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        controller.showRedshiftLocks(nil)
        guard let locks = workspace.selectedTab?.model as? RedshiftOpsLocksModel else {
            check("redshift ops: Connection ▸ Locks and Transactions opens its tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let read = await waitFor(10) { locks.snapshot != nil }
        let snapshot = locks.snapshot
        let ids = snapshot?.transactions.map(\.transactionID) ?? []
        let wait = snapshot?.waits.first
        check("redshift ops: Locks and Transactions reads SVV_TRANSACTIONS, leaving out its own, and says who waits on whom: loader’s INSERT waits for "
                  + "the write lock analyst’s open transaction holds on public.events",
              read && ids == [70_010, 70_001, 70_002, 70_003, 70_004] && snapshot?.waits.count == 1 && wait?.waiter.transactionID == 70_002
                  && wait?.lock.tableName == "public.events" && wait?.holders.map(\.transaction.transactionID) == [70_010]
                  && wait?.holders.first?.confidence == .likely,
              "\(ids) \(String(describing: wait))" + (locks.reading.problem ?? ""))
        let idle = snapshot?.transactions.first { $0.transactionID == 70_010 }
        let working = snapshot?.transactions.first { $0.transactionID == 70_001 }
        let reportText: String = SampleRedshiftOps.statements.first(where: { $0.id == 9_101 }).map(\.text) ?? ""
        let update = snapshot?.tableLocks.first
        check("redshift ops: …a transaction whose session runs nothing is idle, one running a statement says which, and a superuser sees STV_LOCKS’ "
                  + "table update",
              idle?.activity == .idle && working?.activity == .running(reportText) && snapshot?.tableLocksVisibility == .shown
                  && snapshot?.tableLocks.count == 1 && update?.tableName == "public.events" && update?.ownerProcessID == SampleRedshiftOps.idleSession
                  && !locks.autoRefresh.isRunning,
              "\(String(describing: idle?.activity)) \(String(describing: working?.activity)) \(String(describing: snapshot?.tableLocksVisibility))")

        locks.pane = .transactions
        locks.selection = ["70010-\(SampleRedshiftOps.idleSession)"]
        controller.terminateRedshiftSelectedSession(nil)
        if let review = await redshiftOpsReview(titled: "Terminate session \(SampleRedshiftOps.idleSession)?") {
            check("redshift ops: Terminate Session… ends the selected transaction’s session",
                  review.change.statements == ["SELECT PG_TERMINATE_BACKEND(\(SampleRedshiftOps.idleSession))"], review.change.statements.joined(separator: "; "))
        } else {
            check("redshift ops: Terminate Session… shows its review for a transaction", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)
    }

    // MARK: Query History

    private static func checkRedshiftOpsHistory(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        typealias W = RedshiftWindowController
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        let start = SampleRedshift.recorder.sentSQL.count
        controller.showRedshiftQueryHistory(nil)
        guard let history = workspace.selectedTab?.model as? RedshiftOpsHistoryModel else {
            check("redshift ops: Connection ▸ Query History opens its tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let read = await waitFor(10) { history.page != nil && !history.reading.isReading }
        let ids = history.page?.queries.compactMap(\.queryID) ?? []
        let sent = redshiftOpsSent(since: start).last { $0.contains("FROM sys_query_history") } ?? ""
        check("redshift ops: Query History reads the last 24 hours of SYS_QUERY_HISTORY, newest first, without Redshift’s own statements",
              read && ids == [9_199, 9_103, 9_102, 9_101, 9_005, 9_010, 9_004, 9_003, 9_002, 9_001] && sent.contains("user_id > 1")
                  && sent.hasSuffix("LIMIT 501") && history.page?.hasMore == false,
              "\(ids) " + (history.page?.problem ?? history.reading.problem ?? sent))
        let failed = history.page?.queries.first { $0.queryID == 9_003 }
        let cached = history.page?.queries.first { $0.queryID == 9_002 }
        let long = history.page?.queries.first { $0.queryID == SampleRedshiftOps.longStatementID }
        check("redshift ops: …with a failed COPY’s error, a result taken from the cache and the statement it came from, a statement cut at 4,000 "
                  + "characters, and how long Redshift keeps it all",
              failed?.status == "failed" && failed?.errorMessage.contains("sys_load_error_detail") == true && cached?.usedResultCache == true
                  && cached?.resultCacheSourceQueryID == 9_001 && long?.textMayBeCut == true && history.notes.contains(RedshiftOpsHistory.keptForNote),
              history.notes.joined(separator: " | "))

        // The whole statement, and a provisioned cluster's own queries for one.
        if let long {
            history.loadFullText(of: long)
            let whole = await waitFor(10) { history.fullTexts[SampleRedshiftOps.longStatementID] != nil }
            check("redshift ops: a statement the history cut is read whole from SYS_QUERY_TEXT, its newlines and backslashes as they were",
                  whole && history.text(of: long) == SampleRedshiftOps.longStatement && long.text.count < SampleRedshiftOps.longStatement.count,
                  "\(history.text(of: long).count)/\(SampleRedshiftOps.longStatement.count)")
            history.selection = [long.id]
            controller.openRedshiftSelectedQuery(nil)
            let console = workspace.selectedTab?.console
            check("redshift ops: …and Open Query in New Console opens it whole", console?.script == SampleRedshiftOps.longStatement,
                  "\(console?.script.count ?? 0)")
            if let tab = workspace.selectedTab, tab.console != nil { workspace.removeTab(tab.id) }
            workspace.selectedTabID = workspace.tab(of: history)?.id
        }
        if let first = history.page?.queries.first(where: { $0.queryID == 9_001 }) {
            _ = await waitFor(10) { !history.reading.isReading }
            history.loadClusterQueries(of: first)
            let found = await waitFor(10) { history.clusterQueries[9_001] != nil }
            let queries = history.clusterQueries[9_001] ?? []
            check("redshift ops: a provisioned cluster’s own queries for a statement come from STL_QUERY, with their queue and times",
                  found && queries.map(\.query) == [88_001, 88_002] && queries.first?.serviceClass == 100 && queries.first?.wasAborted == false,
                  "\(queries.map(\.query))")
        }

        // The filters.
        func reread(_ change: () -> Void) async -> [Int64] {
            _ = await waitFor(10) { !history.reading.isReading }
            let before = history.page?.readAt
            change()
            history.refresh()
            _ = await waitFor(10) { history.page?.readAt != before && !history.reading.isReading }
            return history.page?.queries.compactMap(\.queryID) ?? []
        }
        let failedOnly = await reread { history.status = .failed }
        let jane = await reread {
            history.status = .any
            history.user = "IAM:jane"
        }
        _ = await reread { history.user = "nobody" }
        let nobody = history.page?.problem ?? ""
        let week = await reread {
            history.user = ""
            history.rangeChoice = .last7Days
            history.includesSystem = true
        }
        let analytics = await reread { history.database = "analytics" }
        let customers = await reread {
            history.database = ""
            history.includesSystem = false
            history.text = "customers"
        }
        check("redshift ops: the history’s filters: a status, a user by name (and one PG_USER doesn’t list), seven days with Redshift’s own, a "
                  + "database, and words in the statement",
              failedOnly == [9_003] && jane == [9_103, 9_004] && nobody == "No user named “nobody” is listed in PG_USER."
                  && Set(week) == Set(SampleRedshiftOps.statements.map(\.id) + [9_199]) && analytics == [9_007]
                  && [9_101, 9_002, 9_001].allSatisfy(customers.contains) && !customers.contains(9_003),
              "\(failedOnly) \(jane) \(nobody) \(week.count) \(analytics) \(customers)")
        _ = await reread { history.text = "" }
        let before = history.page?.readAt
        history.showSession(SampleRedshiftOps.reportSession)
        _ = await waitFor(10) { history.page?.readAt != before && !history.reading.isReading }
        let session = history.page?.queries.compactMap(\.queryID) ?? []
        let databaseItem = NSMenuItem(title: "Query History", action: #selector(W.showRedshiftQueryHistory(_:)), keyEquivalent: "")
        databaseItem.representedObject = "analytics"
        let beforeDatabase = history.page?.readAt
        history.sessionID = ""
        controller.showRedshiftQueryHistory(databaseItem)
        _ = await waitFor(10) { history.page?.readAt != beforeDatabase && !history.reading.isReading }
        check("redshift ops: one session’s statements, and a database’s from its context menu, in the same tab",
              session == [9_101] && workspace.selectedTab?.model === history && history.page?.queries.compactMap(\.queryID) == [9_007],
              "\(session) \(history.page?.queries.compactMap(\.queryID) ?? [])")
        history.database = ""
        history.rangeChoice = .last24Hours
    }

    // MARK: Workload

    private static func checkRedshiftOpsWorkload(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        controller.showRedshiftWorkload(nil)
        guard let workload = workspace.selectedTab?.model as? RedshiftOpsWorkloadModel else {
            check("redshift ops: Connection ▸ Workload opens its tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let read = await waitFor(10) { workload.snapshot != nil }
        let queues = workload.snapshot?.queues ?? []
        let standard = queues.first { $0.serviceClass == 100 }
        let loads = queues.first { $0.serviceClass == 101 }
        check("redshift ops: Workload reads a provisioned cluster’s WLM: automatic WLM’s queues, how full each is, what sends queries to it, its rules "
                  + "and its queries, shown and not changed",
              read && queues.map(\.serviceClass) == [5, 14, 15, 100, 101] && workload.snapshot?.isAutomatic == true && standard?.name == "Default queue"
                  && standard?.queries.count == 2 && standard?.waitingCount == 1 && loads?.rules.map(\.name) == ["stuck_loads"]
                  && loads?.conditions.contains("(user group: etl)") == true && workload.notes.contains { $0.contains("parameter group") }
                  && workload.workgroup == nil,
              "\(queues.map(\.serviceClass)) \(workload.notes) " + (workload.reading.problem ?? ""))
    }

    // MARK: Set Query Group…

    private static func checkRedshiftOpsQueryGroup(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        typealias W = RedshiftWindowController
        let workspace = controller.workspace
        let console = workspace.openConsole(in: open)
        let canSet = controller.canPerformRedshiftOpsCommand(#selector(W.setRedshiftQueryGroup(_:))) == true
        guard console.support != nil else {
            check("redshift ops: Set Query Group… waits for consoles that keep session options, and says why",
                  !canSet && RedshiftOpsQueryGroupSheet.refusal(for: console) == "This console doesn’t keep session options, so it can’t keep a query group.",
                  RedshiftOpsQueryGroupSheet.refusal(for: console) ?? "allowed")
            if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
            return
        }
        controller.setRedshiftQueryGroup(nil)
        _ = await waitFor(10) { RedshiftOpsQueryGroupSheet.shown != nil }
        guard let sheet = RedshiftOpsQueryGroupSheet.shown else {
            check("redshift ops: Set Query Group… shows its sheet", false)
            if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
            return
        }
        sheet.label = "reports"
        let start = SampleRedshift.recorder.sentSQL.count
        let applied = await sheet.apply()
        let kept = RedshiftConsoleOptions.queryGroupName(in: console.sessionOptions)
        check("redshift ops: Set Query Group… keeps the console’s query group as one of its session options, sent as SET query_group",
              canSet && applied && kept == "reports" && redshiftOpsSent(since: start).contains("SET query_group TO 'reports'"),
              (kept ?? "none kept") + " / " + redshiftOpsSent(since: start).joined(separator: " | ") + (sheet.problem ?? ""))
        await redshiftOpsCloseSheets(controller.window)

        // Cleared, the group stays among the options as none, so that reconnecting resets it too.
        controller.setRedshiftQueryGroup(nil)
        _ = await waitFor(10) { RedshiftOpsQueryGroupSheet.shown.map { $0 !== sheet } ?? false }
        if let again = RedshiftOpsQueryGroupSheet.shown, again !== sheet {
            let shownLabel = again.label
            again.label = ""
            let resetStart = SampleRedshift.recorder.sentSQL.count
            let cleared = await again.apply()
            check("redshift ops: …which shows the group in effect, and cleared, sends RESET query_group and keeps none among the options",
                  shownLabel == "reports" && cleared && RedshiftConsoleOptions.queryGroupName(in: console.sessionOptions) == ""
                      && redshiftOpsSent(since: resetStart).contains("RESET query_group"),
                  shownLabel + " / " + redshiftOpsSent(since: resetStart).joined(separator: " | ") + (again.problem ?? ""))
        } else {
            check("redshift ops: Set Query Group… shows its sheet again", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)
        if let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
    }

    // MARK: Serverless

    private static func checkRedshiftOpsServerless(_ controller: RedshiftWindowController) async {
        let saved = SampleRedshift.connection("Self-Test Redshift Ops Serverless", deployment: .serverless)
        guard let open = await redshiftOpsConnect(saved, in: controller) else {
            await redshiftOpsDisconnect(saved, in: controller)
            return
        }
        let session = SampleRedshiftOps.reportSession
        var start = SampleRedshift.recorder.sentSQL.count
        let running = controller.openRedshiftRunningQueries(on: open)
        let read = await waitFor(10) { running.snapshot != nil }
        var sent = redshiftOpsSent(since: start)
        check("redshift ops serverless: Running Queries on Serverless reads SYS_QUERY_HISTORY and SYS_SESSION_HISTORY and no STV_ view, offers no "
                  + "automatic refresh, and says each read is billed",
              read && running.snapshot?.queries.compactMap(\.queryID) == [9_101, 9_102, 9_103, 9_104] && sent.contains { $0.contains("FROM sys_session_history") }
                  && !sent.contains { $0.lowercased().contains("stv_") } && !running.autoRefresh.isOffered && running.notes.contains(RedshiftOpsRefresh.serverlessNote)
                  && running.snapshot?.sessions.count == SampleRedshiftOps.sessions.count + 1,
              sent.joined(separator: " | ") + (running.reading.problem ?? ""))

        running.pane = .queries
        running.querySelection = ["q9101"]
        controller.cancelRedshiftRunningQuery(nil)
        if let review = await redshiftOpsReview(titled: "Cancel the query in session \(session)?") {
            let statements = review.change.statements
            // Whatever the window was reading before the CANCEL lands first: from here every statement counts.
            let quiet = await waitForRedshiftQuiet(controller, "redshift ops", "before Cancel Query…’s CANCEL")
            let sessions = redshiftWindowSessions(in: controller)
            start = SampleRedshift.recorder.sentSQL.count
            let ran = await review.run()
            let told = await waitFor(10) { running.notice?.text == RedshiftOpsStop.success(.cancel, processID: session) + " Refresh to see the lists now." }
            await redshiftOpsPause()
            let again = redshiftSignedInAgain(since: sessions, in: controller)
            check("redshift ops serverless: Cancel Query… on Serverless cancels by SYS’s session ID, offers no superuser queue, and then the app sends "
                      + "nothing on its own, neither the list again nor anything else",
                  quiet && again.isEmpty && statements == ["CANCEL \(session)"] && review.options.isEmpty && ran && told
                      && redshiftOpsSent(since: start) == ["CANCEL \(session)"],
                  (again.isEmpty ? "" : "lost or signed in again after the CANCEL, which reads the explorer again: " + again.joined(separator: ", ") + " / ")
                      + (quiet ? "" : "the window wasn’t quiet before the CANCEL / ")
                      + redshiftOpsSent(since: start).joined(separator: " | ") + (review.problem ?? ""))
        } else {
            check("redshift ops serverless: Cancel Query… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await redshiftOpsCloseSheets(controller.window)

        start = SampleRedshift.recorder.sentSQL.count
        let locks = controller.openRedshiftLocks(on: open)
        let locksRead = await waitFor(10) { locks.snapshot != nil }
        sent = redshiftOpsSent(since: start)
        check("redshift ops serverless: Locks and Transactions on Serverless reads SVV_TRANSACTIONS, and says a workgroup has no STV_LOCKS",
              locksRead && locks.snapshot?.tableLocksVisibility == .notOnServerless && locks.snapshot?.waits.count == 1
                  && !sent.contains { $0.contains("stv_locks") },
              sent.joined(separator: " | "))

        let plane = SampleRedshiftControlPlane.shared
        plane.clearCalls()
        let quiet = await waitForRedshiftQuiet(controller, "redshift ops", "before Workload opened")
        start = SampleRedshift.recorder.sentSQL.count
        let workload = controller.openRedshiftWorkload(on: open)
        let shown = await waitFor(10) { workload.workgroup != nil || workload.workgroupProblem != nil }
        let workgroup = workload.workgroup
        check("redshift ops serverless: Workload on Serverless runs no query, and reads the workgroup’s queues, query limits and query group from its "
                  + "settings through the AWS API",
              quiet && shown && redshiftOpsSent(since: start).isEmpty && workgroup?.queues.map(\.name) == ["dashboards", "etl"]
                  && workgroup?.queues.first?.rules.first?.summary == "query_execution_time > 120 → abort" && workgroup?.queues.last?.queryGroupWildcard == true
                  && workgroup?.limits.map(\.key) == ["max_query_execution_time"] && workgroup?.queryGroup == "default"
                  && plane.calls == ["GetWorkgroup pugshop"] && workload.serverlessNotes == RedshiftOpsWorkload.serverlessExplanation,
              (quiet ? "" : "the window wasn’t quiet before Workload opened / ")
                  + (workload.workgroupProblem ?? "") + " \(plane.calls) \(String(describing: workgroup)) sent: " + redshiftOpsSent(since: start).joined(separator: " | "))
        plane.answers = false
        plane.clearCalls()
        let asked = workload.shownAt
        workload.refresh()
        let said = await waitFor(10) { workload.shownAt != asked && !workload.isReadingWorkgroup }
        check("redshift ops serverless: …and without AWS settings it says what to add",
              said && workload.workgroupProblem == RedshiftOpsWorkloadModel.noAWSSettings && workload.workgroup == nil && plane.calls.isEmpty,
              workload.workgroupProblem ?? "nothing")
        plane.reset()
        await redshiftOpsDisconnect(saved, in: controller)
    }

    // MARK: A regular user

    private static func checkRedshiftOpsRegularUser(_ controller: RedshiftWindowController) async {
        let saved = SavedConnection(redshift: RedshiftProfile(name: "Self-Test Redshift Ops Analyst", color: .red, deployment: .provisioned,
                                                              host: SampleRedshift.clusterHost, database: "dev", user: "analyst",
                                                              authentication: .password))
        guard let open = await redshiftOpsConnect(saved, in: controller) else {
            await redshiftOpsDisconnect(saved, in: controller)
            return
        }
        let running = controller.openRedshiftRunningQueries(on: open)
        let read = await waitFor(10) { running.snapshot != nil }
        let reader = running.snapshot?.readerSessionID ?? 0
        check("redshift ops analyst: a regular user’s Running Queries shows only their own, and says so rather than that nothing else runs",
              read && running.snapshot?.queries.compactMap(\.queryID) == [9_101] && running.snapshot?.queriesMayBeOwnOnly == true
                  && running.notes.contains(RedshiftOpsViewer.ownRowsNote(.queries))
                  && Set(running.snapshot?.sessions.map(\.sessionID) ?? []) == [SampleRedshiftOps.reportSession, SampleRedshiftOps.idleSession, reader],
              running.notes.joined(separator: " | "))

        running.pane = .queries
        running.querySelection = ["q9101"]
        controller.cancelRedshiftRunningQuery(nil)
        let review = await redshiftOpsReview(titled: "Cancel the query in session \(SampleRedshiftOps.reportSession)?")
        check("redshift ops analyst: a regular user may cancel their own statement, without the superuser queue",
              review?.options.isEmpty == true && review?.change.statements == ["CANCEL \(SampleRedshiftOps.reportSession)"],
              RelationalChangeState.shown?.title ?? "none")
        await redshiftOpsCloseSheets(controller.window)

        let locks = controller.openRedshiftLocks(on: open)
        let locksRead = await waitFor(10) { locks.snapshot != nil }
        check("redshift ops analyst: …their own transactions, saying so, and that STV_LOCKS shows only to superusers",
              locksRead && locks.snapshot?.transactions.map(\.transactionID) == [70_010, 70_001] && locks.snapshot?.tableLocksVisibility == .superuserOnly
                  && locks.snapshot?.transactionsMayBeOwnOnly == true && locks.notes.contains(RedshiftOpsViewer.ownRowsNote(.transactions))
                  && !RedshiftOpsLocks.TableLocksVisibility.superuserOnly.note.isEmpty,
              locks.notes.joined(separator: " | "))

        let history = controller.openRedshiftQueryHistory(on: open)
        let historyRead = await waitFor(10) { history.page != nil && !history.reading.isReading }
        check("redshift ops analyst: …and their own history, which says so",
              historyRead && history.page?.queries.compactMap(\.queryID) == [9_199, 9_101, 9_010, 9_002] && history.page?.mayBeOwnOnly == true
                  && history.notes.contains(RedshiftOpsViewer.ownRowsNote(.queries)),
              "\(history.page?.queries.compactMap(\.queryID) ?? []) " + history.notes.joined(separator: " | "))
        await redshiftOpsDisconnect(saved, in: controller)
    }

    // MARK: Live

    /// What `operation` gives if it finishes within `seconds`; nil when it hasn't by then, and it goes on by itself. A
    /// live check never waits on the server without a limit: a statement that never comes back fails the check that sent
    /// it, rather than holding up the run.
    static func redshiftOpsWithin<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async -> T) async -> T? {
        let (results, continuation) = AsyncStream<T>.makeStream()
        Task {
            continuation.yield(await operation())
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            continuation.finish()
        }
        defer { timer.cancel() }
        for await result in results { return result }
        return nil
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "ops" or isn't given (SelfTest+RedshiftLive.swift): each tool reads what the
    /// stand-in's views hold, leaving out the reader's own session, and the history finds a statement just run; then Cancel
    /// Query… and Terminate Session… stop a statement and a session of the check's own (SelfTest+RedshiftOpsStops.swift).
    /// Each wait has a limit. Check names start "redshift live ops".
    static func checkRedshiftLiveOps(_ run: RedshiftLiveRun) async {
        let controller = run.controller
        let open = run.open
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let deployment = RedshiftOpsTools.deployment(of: open)

        let running = controller.openRedshiftRunningQueries(on: open)
        let read = await waitFor(30) { running.snapshot != nil || running.reading.problem != nil }
        let reader = running.snapshot?.readerSessionID
        check("redshift live ops: Running Queries reads the stand-in’s running statements and sessions, leaving out its own statement",
              read && running.reading.problem == nil && reader != nil
                  && running.snapshot?.queries.allSatisfy { $0.sessionID != reader } == true && running.snapshot?.problems.isEmpty == true,
              (running.reading.problem ?? running.snapshot?.problems.joined(separator: " | ") ?? "nothing read"))

        let locks = controller.openRedshiftLocks(on: open)
        let locksRead = await waitFor(30) { locks.snapshot != nil || locks.reading.problem != nil }
        check("redshift live ops: Locks and Transactions reads the stand-in’s SVV_TRANSACTIONS" + (deployment == .provisioned ? " and STV_LOCKS" : ""),
              locksRead && locks.reading.problem == nil && locks.snapshot?.problems.isEmpty == true,
              locks.reading.problem ?? locks.snapshot?.problems.joined(separator: " | ") ?? "nothing read")

        let marker = "puggledb ops live check \(Int(Date().timeIntervalSince1970))"
        let session = run.session
        let ran = await redshiftOpsWithin(30) {
            (try? await session.query("SELECT \(RedshiftLiterals.string(marker)) AS marker", in: session.defaultDatabase)) != nil
        } == true
        let history = controller.openRedshiftQueryHistory(on: open)
        _ = await waitFor(30) { (history.page != nil || history.reading.problem != nil) && !history.reading.isReading }
        let before = history.page?.readAt
        history.rangeChoice = .lastHour
        history.text = marker
        history.refresh()
        let found = await waitFor(30) { history.page?.readAt != before && !history.reading.isReading }
        check("redshift live ops: Query History finds a statement just run by words in it",
              ran && found && history.reading.problem == nil
                  && history.page?.queries.contains { $0.text.contains("AS marker") && $0.status == "success" } == true,
              history.reading.problem ?? history.page?.problem ?? "\(history.page?.queries.map(\.text) ?? [])")

        let workload = controller.openRedshiftWorkload(on: open)
        if deployment == .provisioned {
            let queues = await waitFor(30) { workload.snapshot != nil || workload.reading.problem != nil }
            check("redshift live ops: Workload reads the stand-in’s WLM queues",
                  queues && workload.reading.problem == nil && workload.snapshot?.queues.isEmpty == false,
                  workload.reading.problem ?? workload.snapshot?.problems.joined(separator: " | ") ?? "nothing read")
        } else {
            let shown = await waitFor(30) { workload.shownAt != nil }
            check("redshift live ops: Workload on Serverless runs no query, and says what it can of the workgroup’s queues",
                  shown && (workload.workgroup != nil || workload.workgroupProblem != nil), workload.workgroupProblem ?? "")
        }
        await redshiftOpsCloseSheets(run.window)
        await checkRedshiftLiveOpsStops(run)
        for tab in workspace.tabs where !tabsBefore.contains(tab.id) { workspace.removeTab(tab.id) }
    }
}
#endif
