import AppKit
import PuggleDBKit

/// The Ops area of a Redshift window: running queries and sessions, with Cancel and Terminate; locks and
/// transactions; query history, with each query's text and timings; and WLM queues, their state and the query group.
///
/// Connection ▸ Running Queries, Locks and Transactions, Query History and Workload each open a tab of their own, one per
/// connection (`RelationalWorkspaceModel.openTool`); the Tools menu's Open Query in New Console, Cancel Query… and
/// Terminate Session… act on what's selected in the tab in front, and Set Query Group… on the console in front. A
/// database's context menu in the explorer opens the tools too, the history filtered to that database. Every stop shows
/// a review first, which says what it interrupts.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar.
    static var redshiftOpsMenuItems: [MenuBuilder.Extra] {
        typealias W = RedshiftWindowController
        return [
            MenuBuilder.Extra(menu: .connection, item: .separator()),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Running Queries", #selector(W.showRedshiftRunningQueries(_:)),
                                                                        symbol: RedshiftOpsToolKind.runningQueries.symbol)),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Locks and Transactions", #selector(W.showRedshiftLocks(_:)),
                                                                        symbol: RedshiftOpsToolKind.locks.symbol)),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Query History", #selector(W.showRedshiftQueryHistory(_:)),
                                                                        symbol: RedshiftOpsToolKind.queryHistory.symbol)),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Workload", #selector(W.showRedshiftWorkload(_:)),
                                                                        symbol: RedshiftOpsToolKind.workload.symbol)),
            MenuBuilder.Extra(menu: .tools, item: .separator()),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Open Query in New Console", #selector(W.openRedshiftSelectedQuery(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Cancel Query…", #selector(W.cancelRedshiftRunningQuery(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Terminate Session…", #selector(W.terminateRedshiftSelectedSession(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Set Query Group…", #selector(W.setRedshiftQueryGroup(_:)))),
        ]
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftOpsCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showRedshiftRunningQueries(_:)), #selector(showRedshiftLocks(_:)), #selector(showRedshiftQueryHistory(_:)),
             #selector(showRedshiftWorkload(_:)):
            return redshiftOpsConnection != nil
        case #selector(openRedshiftSelectedQuery(_:)):
            return redshiftFrontQuery.map { !$0.query.text.isEmpty } == true
        case #selector(cancelRedshiftRunningQuery(_:)):
            guard let (connection, query) = redshiftFrontQuery else { return false }
            return query.isRunning && !connection.isReadOnly && connection.redshiftSession != nil
                && RedshiftOpsStop.processID(of: query, deployment: RedshiftOpsTools.deployment(of: connection)) != nil
        case #selector(terminateRedshiftSelectedSession(_:)):
            return redshiftFrontSession.map { !$0.connection.isReadOnly && $0.connection.redshiftSession != nil } == true
        case #selector(setRedshiftQueryGroup(_:)):
            return selectedConsole.map { $0.connection.kind == .redshift && RedshiftOpsQueryGroupSheet.refusal(for: $0) == nil } == true
        default:
            return nil
        }
    }

    /// Opens a node the area shows in a tool of its own (the explorer's double-click or Return); true when it did. The
    /// explorer has no nodes of the area's own.
    func openRedshiftOpsNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu: a database's opens the history of its statements, and the other
    /// tools.
    func addRedshiftOpsItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard node.kind == RedshiftExplorerKind.database.rawValue, connection.redshiftSession != nil else { return }
        let database = node.database ?? node.title
        menu.command("Query History", #selector(showRedshiftQueryHistory(_:)), symbol: RedshiftOpsToolKind.queryHistory.symbol, in: .manage,
                     representedObject: database)
        menu.command("Running Queries", #selector(showRedshiftRunningQueries(_:)), symbol: RedshiftOpsToolKind.runningQueries.symbol, in: .manage)
        menu.command("Locks and Transactions", #selector(showRedshiftLocks(_:)), symbol: RedshiftOpsToolKind.locks.symbol, in: .manage)
    }

    // MARK: What the commands act on

    /// The signed-in Redshift connection the tools open on: the explorer's selection's, else the selected tab's, else the
    /// window's only one.
    var redshiftOpsConnection: RelationalOpenConnection? {
        guard let connection = selectedConnection, connection.redshiftSession != nil else { return nil }
        return connection
    }

    /// The statement selected in the Running Queries or Query History tab in front.
    var redshiftFrontQuery: (connection: RelationalOpenConnection, query: RedshiftOpsQuery)? {
        let model = workspace.selectedTab?.model
        if let running = model as? RedshiftOpsRunningModel, let query = running.selectedQuery { return (running.connection, query) }
        if let history = model as? RedshiftOpsHistoryModel, let query = history.selected { return (history.connection, query) }
        return nil
    }

    /// The session Terminate Session… ends: Running Queries' selected session or statement's, the Locks tab's selected
    /// transaction's, or the history's selected statement's while it runs.
    var redshiftFrontSession: (connection: RelationalOpenConnection, processID: Int)? {
        let model = workspace.selectedTab?.model
        if let running = model as? RedshiftOpsRunningModel, running.terminateRefusal == nil, let id = running.terminateTarget {
            return (running.connection, id)
        }
        if let locks = model as? RedshiftOpsLocksModel, let transaction = locks.selected { return (locks.connection, transaction.processID) }
        if let history = model as? RedshiftOpsHistoryModel, let query = history.selected, query.isRunning, let id = query.sessionID {
            return (history.connection, id)
        }
        return nil
    }

    /// Who's signed in on a connection, as the last read of one of the tools said; else the connection's user, with no
    /// superuser's rights assumed.
    func redshiftOpsViewer(on connection: RelationalOpenConnection) -> RedshiftOpsViewer {
        for kind in RedshiftOpsToolKind.allCases {
            guard let tool = workspace.tab(kind.identity, in: connection)?.model else { continue }
            let viewer: RedshiftOpsViewer? = switch tool {
            case let model as RedshiftOpsRunningModel: model.snapshot?.viewer
            case let model as RedshiftOpsLocksModel: model.snapshot?.viewer
            case let model as RedshiftOpsHistoryModel: model.page?.viewer
            case let model as RedshiftOpsWorkloadModel: model.snapshot?.viewer
            default: nil
            }
            if let viewer, viewer.userID != nil { return viewer }
        }
        return RedshiftOpsViewer(userName: connection.redshiftProfile?.user ?? "")
    }

    // MARK: Opening the tools

    @objc func showRedshiftRunningQueries(_ sender: Any?) {
        guard let connection = redshiftOpsConnection else { return }
        openRedshiftRunningQueries(on: connection)
    }

    @discardableResult
    func openRedshiftRunningQueries(on connection: RelationalOpenConnection) -> RedshiftOpsRunningModel {
        workspace.openTool(RedshiftOpsRunningModel.identity, in: connection) { RedshiftOpsRunningModel(connection: connection) }
    }

    @objc func showRedshiftLocks(_ sender: Any?) {
        guard let connection = redshiftOpsConnection else { return }
        openRedshiftLocks(on: connection)
    }

    @discardableResult
    func openRedshiftLocks(on connection: RelationalOpenConnection) -> RedshiftOpsLocksModel {
        workspace.openTool(RedshiftOpsLocksModel.identity, in: connection) { RedshiftOpsLocksModel(connection: connection) }
    }

    /// Connection ▸ Query History, and a database's Query History in the explorer (its name the item's
    /// `representedObject`).
    @objc func showRedshiftQueryHistory(_ sender: Any?) {
        guard let connection = redshiftOpsConnection else { return }
        openRedshiftQueryHistory(on: connection, database: (sender as? NSMenuItem)?.representedObject as? String)
    }

    /// Opens the history (or brings it forward), filtered to one session's or one database's statements when given.
    @discardableResult
    func openRedshiftQueryHistory(on connection: RelationalOpenConnection, session: Int? = nil, database: String? = nil) -> RedshiftOpsHistoryModel {
        var isNew = false
        let model = workspace.openTool(RedshiftOpsHistoryModel.identity, in: connection) { () -> RedshiftOpsHistoryModel in
            isNew = true
            return RedshiftOpsHistoryModel(connection: connection)
        }
        if isNew {
            // Read as it first shows, with these filters.
            if let session { model.sessionID = String(session) }
            if let database { model.database = database }
        } else if let session {
            model.showSession(session)
        } else if let database {
            model.showDatabase(database)
        }
        return model
    }

    @objc func showRedshiftWorkload(_ sender: Any?) {
        guard let connection = redshiftOpsConnection else { return }
        openRedshiftWorkload(on: connection)
    }

    @discardableResult
    func openRedshiftWorkload(on connection: RelationalOpenConnection) -> RedshiftOpsWorkloadModel {
        workspace.openTool(RedshiftOpsWorkloadModel.identity, in: connection) { RedshiftOpsWorkloadModel(connection: connection) }
    }

    // MARK: Acting on what's selected

    @objc func openRedshiftSelectedQuery(_ sender: Any?) {
        guard let (connection, query) = redshiftFrontQuery else { return }
        let known = (workspace.selectedTab?.model as? RedshiftOpsHistoryModel)?.text(of: query)
        openRedshiftQueryInConsole(query, on: connection, text: known)
    }

    @objc func cancelRedshiftRunningQuery(_ sender: Any?) {
        guard let (connection, query) = redshiftFrontQuery, query.isRunning else { return }
        cancelRedshiftQuery(query, on: connection)
    }

    @objc func terminateRedshiftSelectedSession(_ sender: Any?) {
        guard let (connection, processID) = redshiftFrontSession else { return }
        terminateRedshiftSession(processID, on: connection)
    }

    /// Tools ▸ Set Query Group…: the console in front's query group.
    @objc func setRedshiftQueryGroup(_ sender: Any?) {
        guard let console = selectedConsole, console.connection.kind == .redshift else { return }
        RedshiftOpsQueryGroupSheet.present(for: console, viewer: redshiftOpsViewer(on: console.connection), over: presentingWindow)
    }

    // MARK: What they do

    /// A statement in a new console on its database, ready to run (not run). A statement the history cut at 4,000
    /// characters is read whole first, from SYS_QUERY_TEXT, unless `text` gives it already.
    func openRedshiftQueryInConsole(_ query: RedshiftOpsQuery, on connection: RelationalOpenConnection, text: String? = nil) {
        let database = query.database.isEmpty ? nil : query.database
        let known = text ?? query.text
        guard !known.isEmpty else { return }
        guard text == nil, query.textMayBeCut, let session = connection.redshiftSession else {
            workspace.openConsole(in: connection, database: database, script: known)
            return
        }
        Task {
            let whole = (try? await RedshiftOpsHistory.fullText(of: query, on: session)) ?? query.text
            workspace.openConsole(in: connection, database: database, script: whole)
        }
    }

    /// Cancel Query…: CANCEL with the session's process ID, after a review that says the transaction stays open.
    func cancelRedshiftQuery(_ query: RedshiftOpsQuery, on connection: RelationalOpenConnection) {
        guard !connection.isReadOnly, connection.redshiftSession != nil else { return }
        let deployment = RedshiftOpsTools.deployment(of: connection)
        let viewer = redshiftOpsViewer(on: connection)
        guard let processID = RedshiftOpsStop.processID(of: query, deployment: deployment) else { return }
        let ownConsole = RedshiftOpsConsoles.processIDs(on: connection, in: workspace).contains(processID)
        guard let review = RedshiftOpsStop.cancelReview(query, deployment: deployment, viewer: viewer, isOwnConsole: ownConsole) else { return }
        RedshiftOpsReviews.presentStop(review, offersSuperuserQueue: RedshiftOpsStop.offersSuperuserQueue(deployment: deployment, viewer: viewer),
                                       on: connection, over: presentingWindow) { [weak self] in
            self?.redshiftStopped(.cancel, processID: processID, on: connection)
        }
    }

    /// Terminate Session…: PG_TERMINATE_BACKEND, after a review that says what the session was running and that its
    /// transaction is rolled back.
    func terminateRedshiftSession(_ processID: Int, on connection: RelationalOpenConnection) {
        guard !connection.isReadOnly, connection.redshiftSession != nil else { return }
        let deployment = RedshiftOpsTools.deployment(of: connection)
        let viewer = redshiftOpsViewer(on: connection)
        let running = (workspace.tab(RedshiftOpsRunningModel.identity, in: connection)?.model as? RedshiftOpsRunningModel)?.snapshot
        var session = running?.session(processID)
        if session == nil, let locks = (workspace.tab(RedshiftOpsLocksModel.identity, in: connection)?.model as? RedshiftOpsLocksModel)?.snapshot,
           let transaction = locks.transactions.first(where: { $0.processID == processID }) {
            session = RedshiftOpsSession(sessionID: processID, userID: viewer.userID(named: transaction.owner), user: transaction.owner,
                                         database: transaction.database)
        }
        let ownConsole = RedshiftOpsConsoles.processIDs(on: connection, in: workspace).contains(processID)
        let review = RedshiftOpsStop.terminateReview(processID: processID, session: session, running: running?.queries(inSession: processID) ?? [],
                                                     viewer: viewer, isOwnConsole: ownConsole)
        RedshiftOpsReviews.presentStop(review, offersSuperuserQueue: RedshiftOpsStop.offersSuperuserQueue(deployment: deployment, viewer: viewer),
                                       on: connection, over: presentingWindow) { [weak self] in
            self?.redshiftStopped(.terminate, processID: processID, on: connection)
        }
    }

    /// After a stop went through: the tools on the connection say so, and on a provisioned cluster read again.
    private func redshiftStopped(_ action: RedshiftOpsStop.Action, processID: Int, on connection: RelationalOpenConnection) {
        if let running = workspace.tab(RedshiftOpsRunningModel.identity, in: connection)?.model as? RedshiftOpsRunningModel {
            running.stopped(action, processID: processID)
        }
        if action == .terminate, let locks = workspace.tab(RedshiftOpsLocksModel.identity, in: connection)?.model as? RedshiftOpsLocksModel {
            locks.stopped(processID: processID)
        }
        if let history = workspace.tab(RedshiftOpsHistoryModel.identity, in: connection)?.model as? RedshiftOpsHistoryModel {
            history.notice = (RedshiftOpsStop.success(action, processID: processID), false)
        }
    }
}
