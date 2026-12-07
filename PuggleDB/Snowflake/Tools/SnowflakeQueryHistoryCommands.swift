import AppKit
import PuggleDBKit

/// Query History and Running Queries in a Snowflake window: Connection ▸ Query History and Running Queries, and the
/// Tools menu's Open Query in New Console, Show Query Profile, Copy Query ID and Cancel Query…, which act on the query
/// selected in either tab. A warehouse's Show Query History (the explorer, the Warehouses tab) opens the history of
/// that warehouse.
extension SnowflakeWindowController {
    static var snowflakeQueryHistoryMenuItems: [MenuBuilder.Extra] {
        typealias F = SnowflakeWindowController
        return [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Query History", #selector(F.showSnowflakeQueryHistory(_:)), symbol: "clock.arrow.circlepath")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Running Queries", #selector(F.showSnowflakeRunningQueries(_:)),
                                                                        symbol: "bolt.horizontal.circle")),
            MenuBuilder.Extra(menu: .tools, item: .separator()),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Open Query in New Console", #selector(F.openSnowflakeQueryText(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Show Query Profile", #selector(F.showSnowflakeQueryPlan(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Copy Query ID", #selector(F.copySnowflakeQueryID(_:)))),
            MenuBuilder.Extra(menu: .tools, item: MenuBuilder.item("Cancel Query…", #selector(F.cancelSnowflakeRunningQuery(_:)))),
        ]
    }

    func canPerformSnowflakeQueryHistoryCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showSnowflakeQueryHistory(_:)), #selector(showSnowflakeRunningQueries(_:)):
            return snowflakeOpsConnection != nil
        case #selector(openSnowflakeQueryText(_:)):
            return snowflakeFrontQuery.map { !$0.record.text.isEmpty } == true
        case #selector(showSnowflakeQueryPlan(_:)):
            return snowflakeFrontQuery.map { !$0.record.isRunning && $0.connection.snowflakeSession != nil } == true
        case #selector(copySnowflakeQueryID(_:)):
            return snowflakeFrontQuery != nil
        case #selector(cancelSnowflakeRunningQuery(_:)):
            return snowflakeFrontQuery.map { $0.record.isRunning && !$0.connection.isReadOnly && $0.connection.snowflakeSession != nil } == true
        default:
            return nil
        }
    }

    /// The query selected in the Query History or Running Queries tab in front.
    var snowflakeFrontQuery: (connection: RelationalOpenConnection, record: SnowflakeQueryRecord)? {
        let model = workspace.selectedTab?.model
        if let history = model as? SnowflakeQueryHistoryModel, let record = history.selected { return (history.connection, record) }
        if let running = model as? SnowflakeRunningQueriesModel, let record = running.selected { return (running.connection, record) }
        return nil
    }

    /// Connection ▸ Query History, and a warehouse's Show Query History (its name the item's `representedObject`).
    @objc func showSnowflakeQueryHistory(_ sender: Any?) {
        if let name = (sender as? NSMenuItem)?.representedObject as? String, let target = snowflakeWarehouseTarget(sender) {
            openSnowflakeQueryHistory(on: target.connection, warehouse: name)
            return
        }
        guard let connection = snowflakeOpsConnection else { return }
        openSnowflakeQueryHistory(on: connection)
    }

    /// Opens the history (or brings it forward), its filters set to one warehouse's or one session's queries when
    /// given. It reads only when asked, or at once while the session's warehouse is running.
    @discardableResult
    func openSnowflakeQueryHistory(on connection: RelationalOpenConnection, warehouse: String? = nil, session: String? = nil) -> SnowflakeQueryHistoryModel {
        let model = workspace.openTool(SnowflakeQueryHistoryModel.identity, in: connection) { SnowflakeQueryHistoryModel(connection: connection) }
        if let warehouse { model.showWarehouse(warehouse) }
        if let session {
            model.sessionID = session
            model.user = ""
            model.warehouse = ""
            model.refresh()
        }
        return model
    }

    @objc func showSnowflakeRunningQueries(_ sender: Any?) {
        guard let connection = snowflakeOpsConnection else { return }
        openSnowflakeRunningQueries(on: connection)
    }

    @discardableResult
    func openSnowflakeRunningQueries(on connection: RelationalOpenConnection) -> SnowflakeRunningQueriesModel {
        workspace.openTool(SnowflakeRunningQueriesModel.identity, in: connection) { SnowflakeRunningQueriesModel(connection: connection) }
    }

    @objc func openSnowflakeQueryText(_ sender: Any?) {
        guard let (connection, record) = snowflakeFrontQuery else { return }
        openSnowflakeQueryInConsole(record, on: connection)
    }

    @objc func showSnowflakeQueryPlan(_ sender: Any?) {
        guard let (connection, record) = snowflakeFrontQuery else { return }
        showSnowflakeQueryProfile(record, on: connection)
    }

    @objc func copySnowflakeQueryID(_ sender: Any?) {
        guard let (_, record) = snowflakeFrontQuery else { return }
        SnowflakeOpsText.copy(record.queryID)
    }

    @objc func cancelSnowflakeRunningQuery(_ sender: Any?) {
        guard let (connection, record) = snowflakeFrontQuery, record.isRunning else { return }
        cancelSnowflakeQuery(record, on: connection)
    }

    // MARK: What they do

    /// A query's text in a new console on its database, ready to run (not run).
    func openSnowflakeQueryInConsole(_ record: SnowflakeQueryRecord, on connection: RelationalOpenConnection) {
        guard !record.text.isEmpty else { return }
        workspace.openConsole(in: connection, database: record.database.isEmpty ? nil : record.database, script: record.text)
    }

    /// A past query's profile, from GET_QUERY_OPERATOR_STATS (it runs on the session's warehouse), as a plan in a tab.
    func showSnowflakeQueryProfile(_ record: SnowflakeQueryRecord, on connection: RelationalOpenConnection) {
        guard let session = connection.snowflakeSession else { return }
        let (id, text, elapsed) = (record.queryID, record.text, record.elapsedMs)
        Task {
            do {
                let plan = try await session.withConnection(to: "") { connection in
                    try await SnowflakeExplain.profile(ofQuery: id, sql: text, elapsedMs: elapsed, on: connection)
                }
                workspace.openPlan(plan, title: "Profile " + String(id.prefix(8)), in: connection)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The profile of query \(id) couldn’t be read.",
                     SnowflakeWords.isNoWarehouse(error) ? SnowflakeWords.noWarehouse : OpenConnection.message(error), over: presentingWindow)
            }
        }
    }

    /// Cancel Query…: SYSTEM$CANCEL_QUERY after a review; what Snowflake answered shows in Running Queries.
    func cancelSnowflakeQuery(_ record: SnowflakeQueryRecord, on connection: RelationalOpenConnection) {
        guard !connection.isReadOnly else { return }
        var who = [String]()
        if !record.user.isEmpty { who.append("by \(record.user)") }
        if !record.warehouse.isEmpty { who.append("on \(record.warehouse)") }
        SnowflakeOpsReview.present(title: "Cancel Query", message: "Stop query \(record.queryID)" + (who.isEmpty ? "" : ", " + who.joined(separator: " ")) + ".",
                                   action: "Cancel Query", statements: [SnowflakeQueryHistory.cancelSQL(queryID: record.queryID)],
                                   notes: ["Its session gets an error saying it was cancelled."],
                                   isDestructive: true, on: connection, over: presentingWindow) { [weak self] runner in
            guard let self else { return }
            let answer = runner.lastAnswer
            if let running = workspace.tab(SnowflakeRunningQueriesModel.identity, in: connection)?.model as? SnowflakeRunningQueriesModel {
                running.cancelled(answer)
            }
            if let history = workspace.tab(SnowflakeQueryHistoryModel.identity, in: connection)?.model as? SnowflakeQueryHistoryModel {
                history.notice = ((answer ?? "").isEmpty ? "Snowflake was asked to stop the query." : answer ?? "", false)
            }
        }
    }
}
