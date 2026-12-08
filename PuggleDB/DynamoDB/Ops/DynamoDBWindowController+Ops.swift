import AppKit
import PuggleDBKit

/// The Ops area of a DynamoDB window: a table's metrics, Contributor Insights, global table replicas, DynamoDB Streams
/// records and Kinesis Data Streams destinations, each in a tab of its own (`DynamoDBMetricsModel`,
/// `DynamoDBInsightsModel`, `DynamoDBReplicasModel`, `DynamoDBStreamModel`, `DynamoDBKinesisModel`).
///
/// They open from the Table menu (Metrics, Contributor Insights, Global Table Replicas, Stream Records, Kinesis Data
/// Streams) for the table selected in the explorer or shown in the tab in front, and from a table's context menu; an
/// index's context menu opens its metrics and Contributor Insights. A table with a stream has a Stream row under it in
/// the explorer, and a global table a Replicas row, which open those tabs.
extension DynamoDBWindowController {
    static var dynamoDBOpsMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Metrics", #selector(showDynamoDBMetrics(_:)), symbol: DynamoDBOpsTool.metrics.symbol)),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Contributor Insights", #selector(showDynamoDBContributorInsights(_:)),
                                                                        symbol: DynamoDBOpsTool.insights.symbol)),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Global Table Replicas", #selector(showDynamoDBReplicas(_:)),
                                                                        symbol: DynamoDBOpsTool.replicas.symbol)),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Stream Records", #selector(showDynamoDBStreamRecords(_:)),
                                                                        symbol: DynamoDBOpsTool.stream.symbol)),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Kinesis Data Streams", #selector(showDynamoDBKinesisDestinations(_:)),
                                                                        symbol: DynamoDBOpsTool.kinesis.symbol)),
        ]
    }

    var dynamoDBOpsToolbarButtons: [RelationalToolbarButton] { [] }

    func canPerformDynamoDBOpsCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showDynamoDBMetrics(_:)), #selector(showDynamoDBContributorInsights(_:)), #selector(showDynamoDBReplicas(_:)),
             #selector(showDynamoDBStreamRecords(_:)), #selector(showDynamoDBKinesisDestinations(_:)):
            return opsTarget(nil) != nil
        default:
            return nil
        }
    }

    /// The items name the table they open for: "Metrics of “orders”".
    func updateDynamoDBOpsItem(_ menuItem: NSMenuItem) {
        let tool: DynamoDBOpsTool
        switch menuItem.action {
        case #selector(showDynamoDBMetrics(_:)): tool = .metrics
        case #selector(showDynamoDBContributorInsights(_:)): tool = .insights
        case #selector(showDynamoDBReplicas(_:)): tool = .replicas
        case #selector(showDynamoDBStreamRecords(_:)): tool = .stream
        case #selector(showDynamoDBKinesisDestinations(_:)): tool = .kinesis
        default: return
        }
        guard menuItem.representedObject == nil else { return }
        menuItem.title = opsTarget(nil).map { "\(tool.menuTitle) of “\($0.table)”" } ?? tool.menuTitle
    }

    /// A Stream row under a table with a stream, and a Replicas row under a global table, from the descriptions the
    /// explorer has read.
    func dynamoDBOpsExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] {
        guard case .table(_, let table) = parent, let description = connection.descriptions[table] else { return [] }
        let facts = DynamoDBOpsTable(description, connectionRegion: connection.profile.effectiveRegion)
        var rows: [DynamoDBExplorerRow] = []
        if facts.globalTable.isGlobal {
            let regions = facts.globalTable.replicasWithOwn(region: facts.region, status: facts.status).count
            rows.append(DynamoDBExplorerRow(area: "ops", id: DynamoDBOpsTool.replicas.rawValue, title: "Replicas", symbol: DynamoDBOpsTool.replicas.symbol,
                                            detail: DynamoDBOpsText.count(regions, "region"),
                                            toolTip: "A global table of version \(facts.globalTable.version ?? DynamoDBGlobalTables.currentVersion)"))
        }
        if let stream = facts.stream, stream.isEnabled {
            rows.append(DynamoDBExplorerRow(area: "ops", id: DynamoDBOpsTool.stream.rawValue, title: "Stream", symbol: DynamoDBOpsTool.stream.symbol,
                                            detail: DynamoDBOpsStream.words(stream.viewType),
                                            toolTip: "Its changes for the last 24 hours" + (stream.latestLabel.map { ", since \($0)" } ?? "")))
        }
        return rows
    }

    func openDynamoDBOpsNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool {
        guard case .areaRow(_, let table?, "ops", let id) = node, let tool = DynamoDBOpsTool(rawValue: id) else { return false }
        openDynamoDBOps(tool, table: table, on: connection)
        return true
    }

    func addDynamoDBOpsItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        guard rows.count == 1, let row = rows.first else { return }
        switch row {
        case .table:
            for (tool, action) in Self.opsCommands {
                menu.command(tool.menuTitle, action, symbol: tool.symbol, in: .manage, representedObject: row)
            }
        case .index(_, let table, let index):
            let isGlobal = connection.descriptions[table].map { DynamoDBOpsTable($0, connectionRegion: connection.profile.effectiveRegion) }?
                .globalIndexNames.contains(index) ?? true
            guard isGlobal else { return }
            menu.command("Index Metrics", #selector(showDynamoDBMetrics(_:)), symbol: DynamoDBOpsTool.metrics.symbol, in: .manage, representedObject: row)
            menu.command("Index Contributor Insights", #selector(showDynamoDBContributorInsights(_:)), symbol: DynamoDBOpsTool.insights.symbol, in: .manage,
                         representedObject: row)
        case .areaRow(_, _?, "ops", let id):
            guard let tool = DynamoDBOpsTool(rawValue: id), let action = Self.opsCommands.first(where: { $0.0 == tool })?.1 else { return }
            menu.command("Open \(tool.title)", action, symbol: tool.symbol, in: .open, representedObject: row)
        default:
            break
        }
    }

    // MARK: Commands

    private static var opsCommands: [(DynamoDBOpsTool, Selector)] {
        [
            (.metrics, #selector(showDynamoDBMetrics(_:))), (.insights, #selector(showDynamoDBContributorInsights(_:))),
            (.replicas, #selector(showDynamoDBReplicas(_:))), (.stream, #selector(showDynamoDBStreamRecords(_:))),
            (.kinesis, #selector(showDynamoDBKinesisDestinations(_:))),
        ]
    }

    /// Table ▸ Metrics: the selected table's charts (an index's, from its context menu).
    @objc func showDynamoDBMetrics(_ sender: Any?) { openOps(.metrics, sender) }
    /// Table ▸ Contributor Insights.
    @objc func showDynamoDBContributorInsights(_ sender: Any?) { openOps(.insights, sender) }
    /// Table ▸ Global Table Replicas.
    @objc func showDynamoDBReplicas(_ sender: Any?) { openOps(.replicas, sender) }
    /// Table ▸ Stream Records.
    @objc func showDynamoDBStreamRecords(_ sender: Any?) { openOps(.stream, sender) }
    /// Table ▸ Kinesis Data Streams.
    @objc func showDynamoDBKinesisDestinations(_ sender: Any?) { openOps(.kinesis, sender) }

    private func openOps(_ tool: DynamoDBOpsTool, _ sender: Any?) {
        guard let target = opsTarget(sender) else { return }
        openDynamoDBOps(tool, table: target.table, index: target.index, on: target.connection)
    }

    /// What an Ops command acts on: the explorer row it came from (a context menu's), else the selected table (and
    /// index) on the selected connection.
    func opsTarget(_ sender: Any?) -> (connection: DynamoDBOpenConnection, table: String, index: String?)? {
        if let row = (sender as? NSMenuItem)?.representedObject as? DynamoDBTreeSelection, let connection = workspace.connection(row.connectionID),
           let table = row.table {
            return (connection, table, row.index)
        }
        guard let connection = selectedConnection, let table = selectedTable else { return nil }
        let index = workspace.treeSelection?.connectionID == connection.id ? workspace.treeSelection?.index : nil
        return (connection, table, index)
    }

    /// Opens (or brings forward) a table's Ops tab; a metrics or Contributor Insights tab turns to `index` when given.
    @discardableResult
    func openDynamoDBOps(_ tool: DynamoDBOpsTool, table: String, index: String? = nil, on connection: DynamoDBOpenConnection) -> any DynamoDBTabModel {
        let identity = tool.identity(table: table)
        switch tool {
        case .metrics:
            let model = workspace.open(identity: identity, in: connection) { DynamoDBMetricsModel(connection: connection, table: table, index: index) }
            if let index, model.index != index { model.index = index }
            return model
        case .insights:
            let model = workspace.open(identity: identity, in: connection) { DynamoDBInsightsModel(connection: connection, table: table, index: index) }
            if let index, model.index != index { model.index = index }
            return model
        case .replicas:
            return workspace.open(identity: identity, in: connection) { DynamoDBReplicasModel(connection: connection, table: table) }
        case .stream:
            return workspace.open(identity: identity, in: connection) { DynamoDBStreamModel(connection: connection, table: table) }
        case .kinesis:
            return workspace.open(identity: identity, in: connection) { DynamoDBKinesisModel(connection: connection, table: table) }
        }
    }
}
