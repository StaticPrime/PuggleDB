import AppKit
import PuggleDBKit
import SwiftUI

/// The DAX area of a DynamoDB window: DynamoDB Accelerator. A DAX connection's items go through the cluster
/// (`DAXDataPlane`, the connection's `session.dataPlane`); this area shows the cluster itself:
/// - in the explorer, a DAX Cluster row under the connection (its status and nodes), with a row for each node the
///   connection found (its role and Availability Zone); double-clicking either opens the DAX Cluster tab
///   (`DynamoDBDAXClusterTab`);
/// - Connection ▸ DAX Cluster: Show DAX Cluster, Choose DAX Cluster… (another cluster in the region for this
///   connection; on a connection to a region, Connect Through DAX…, which saves and connects a DAX connection beside
///   it), Find Nodes Again, and Add Nodes…, Remove Nodes… and Reboot Node…, which open the tab and its sheet;
/// - the same commands in the rows' context menus, with Copy Endpoint and Copy Address.
///
/// Changes go through DAX's management API with the connection's keys; a read-only connection offers none.
extension DynamoDBWindowController {
    typealias DAXArea = DynamoDBWindowController

    /// The area's name in explorer selections.
    static let daxArea = "dax"
    /// The DAX Cluster row's ID.
    static let daxClusterRow = "cluster"

    static var dynamoDBDAXMenuItems: [MenuBuilder.Extra] {
        let menu = NSMenu(title: "DAX Cluster")
        [MenuBuilder.item("Show DAX Cluster", #selector(DAXArea.showDynamoDBDAXCluster(_:)), symbol: "bolt.horizontal.circle"),
         MenuBuilder.item("Choose DAX Cluster…", #selector(DAXArea.chooseDynamoDBDAXCluster(_:)), symbol: "list.bullet.rectangle"),
         .separator(),
         MenuBuilder.item("Find Nodes Again", #selector(DAXArea.findDynamoDBDAXNodes(_:)), symbol: "point.3.connected.trianglepath.dotted"),
         .separator(),
         MenuBuilder.item("Add Nodes…", #selector(DAXArea.addDynamoDBDAXNodes(_:)), symbol: "plus.circle"),
         MenuBuilder.item("Remove Nodes…", #selector(DAXArea.removeDynamoDBDAXNodes(_:)), symbol: "minus.circle"),
         MenuBuilder.item("Reboot Node…", #selector(DAXArea.rebootDynamoDBDAXNode(_:)), symbol: "arrow.counterclockwise.circle")].forEach(menu.addItem)
        let item = MenuBuilder.item("DAX Cluster", nil, symbol: "bolt.horizontal.circle")
        item.submenu = menu
        return [MenuBuilder.Extra(menu: .connection, item: .separator()), MenuBuilder.Extra(menu: .connection, item: item)]
    }

    var dynamoDBDAXToolbarButtons: [RelationalToolbarButton] { [] }

    /// The connection the area's commands act on: the selected one, when it goes through DAX.
    var selectedDAXConnection: DynamoDBOpenConnection? {
        guard let connection = selectedConnection, connection.profile.deployment == .dax else { return nil }
        return connection
    }

    func canPerformDynamoDBDAXCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showDynamoDBDAXCluster(_:)):
            return selectedDAXConnection != nil
        case #selector(chooseDynamoDBDAXCluster(_:)):
            guard let connection = selectedConnection, connection.session != nil else { return false }
            return [.dax, .aws].contains(connection.profile.deployment)
        case #selector(findDynamoDBDAXNodes(_:)):
            return selectedDAXConnection?.session != nil
        case #selector(addDynamoDBDAXNodes(_:)), #selector(removeDynamoDBDAXNodes(_:)), #selector(rebootDynamoDBDAXNode(_:)):
            guard let connection = selectedDAXConnection else { return false }
            return connection.session != nil && !connection.isReadOnly
        case #selector(copyDynamoDBDAXText(_:)):
            return true
        default:
            return nil
        }
    }

    func updateDynamoDBDAXItem(_ menuItem: NSMenuItem) {
        guard menuItem.action == #selector(chooseDynamoDBDAXCluster(_:)) else { return }
        menuItem.title = selectedConnection?.profile.deployment == .aws ? "Connect Through DAX…" : "Choose DAX Cluster…"
    }

    // MARK: The explorer

    func dynamoDBDAXExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] {
        guard let cluster = DynamoDBDAXClusters.cluster(for: connection) else { return [] }
        switch parent {
        case .connection:
            DispatchQueue.main.async { cluster.loadIfNeeded() }
            let endpoint = connection.profile.dax?.clusterEndpoint ?? ""
            return [DynamoDBExplorerRow(area: Self.daxArea, id: Self.daxClusterRow, title: "DAX Cluster", symbol: "bolt.horizontal.circle",
                                        detail: cluster.summary, toolTip: cluster.name + (endpoint.isEmpty ? "" : "\n" + endpoint),
                                        isExpandable: true, isLoading: cluster.isLoading, dragText: endpoint.isEmpty ? nil : endpoint)]
        case .areaRow(_, nil, Self.daxArea, Self.daxClusterRow):
            return (cluster.discovery?.nodes ?? []).map { node in
                let managed = cluster.managedNode(for: node)
                let words = [DynamoDBDAXCluster.role(node), node.availabilityZone ?? managed?.availabilityZone].compactMap { $0 }
                return DynamoDBExplorerRow(area: Self.daxArea, id: Self.daxNodeRow(node), title: managed?.nodeID ?? node.hostname ?? node.address,
                                           symbol: node.role == .leader ? "star.circle" : "circle.circle", detail: words.joined(separator: " · "),
                                           toolTip: [node.hostname, node.place, managed?.status].compactMap { $0 }.joined(separator: "\n"),
                                           dragText: node.place)
            }
        default:
            return []
        }
    }

    /// A node row's ID: "node:10.0.1.11:8111".
    static func daxNodeRow(_ node: DAXEndpoint) -> String { "node:" + node.place }

    func openDynamoDBDAXNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool {
        guard case .areaRow(_, nil, Self.daxArea, _) = node else { return false }
        openDAXClusterTab(connection)
        return true
    }

    func addDynamoDBDAXItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        guard rows.count == 1, let row = rows.first else { return }
        let isDAX = connection.profile.deployment == .dax
        switch row {
        case .connection:
            if isDAX {
                menu.command("Show DAX Cluster", #selector(showDynamoDBDAXCluster(_:)), symbol: "bolt.horizontal.circle", in: .manage)
                menu.command("Choose DAX Cluster…", #selector(chooseDynamoDBDAXCluster(_:)), symbol: "list.bullet.rectangle", in: .manage)
            } else if connection.profile.deployment == .aws {
                menu.command("Connect Through DAX…", #selector(chooseDynamoDBDAXCluster(_:)), symbol: "bolt.horizontal.circle", in: .manage)
            }
        case .areaRow(_, nil, Self.daxArea, Self.daxClusterRow):
            menu.command("Show DAX Cluster", #selector(showDynamoDBDAXCluster(_:)), symbol: "bolt.horizontal.circle", in: .open)
            menu.command("Find Nodes Again", #selector(findDynamoDBDAXNodes(_:)), symbol: "point.3.connected.trianglepath.dotted", in: .manage)
            menu.command("Add Nodes…", #selector(addDynamoDBDAXNodes(_:)), symbol: "plus.circle", in: .change)
            menu.command("Remove Nodes…", #selector(removeDynamoDBDAXNodes(_:)), symbol: "minus.circle", in: .change)
            menu.command("Choose DAX Cluster…", #selector(chooseDynamoDBDAXCluster(_:)), symbol: "list.bullet.rectangle", in: .manage)
            if let endpoint = connection.profile.dax?.clusterEndpoint, !endpoint.isEmpty {
                menu.command("Copy Endpoint", #selector(copyDynamoDBDAXText(_:)), symbol: "doc.on.doc", in: .copy, representedObject: endpoint)
            }
        case .areaRow(_, nil, Self.daxArea, let id) where id.hasPrefix("node:"):
            let cluster = DynamoDBDAXClusters.cluster(for: connection)
            let node = cluster?.discovery?.nodes.first { Self.daxNodeRow($0) == id }
            menu.command("Show DAX Cluster", #selector(showDynamoDBDAXCluster(_:)), symbol: "bolt.horizontal.circle", in: .open)
            if let node, let managed = cluster?.managedNode(for: node) {
                menu.command("Reboot Node…", #selector(rebootDynamoDBDAXNode(_:)), symbol: "arrow.counterclockwise.circle", in: .change,
                             representedObject: managed.nodeID)
            }
            if let node {
                menu.command("Copy Address", #selector(copyDynamoDBDAXText(_:)), symbol: "doc.on.doc", in: .copy, representedObject: node.place)
            }
        default:
            break
        }
    }

    // MARK: Commands

    /// Opens the DAX Cluster tab of a DAX connection, or brings it forward.
    @discardableResult
    func openDAXClusterTab(_ connection: DynamoDBOpenConnection) -> DynamoDBDAXClusterTab? {
        guard let cluster = DynamoDBDAXClusters.cluster(for: connection) else { return nil }
        return workspace.open(identity: DynamoDBDAXClusterTab.identity, in: connection) { DynamoDBDAXClusterTab(cluster: cluster) }
    }

    @objc func showDynamoDBDAXCluster(_ sender: Any?) {
        guard let connection = selectedDAXConnection else { return }
        openDAXClusterTab(connection)
    }

    @objc func findDynamoDBDAXNodes(_ sender: Any?) {
        guard let connection = selectedDAXConnection, let cluster = DynamoDBDAXClusters.cluster(for: connection) else { return }
        cluster.load(findingNodesAgain: true)
    }

    @objc func addDynamoDBDAXNodes(_ sender: Any?) { beginDAXChange(.addNodes) }

    @objc func removeDynamoDBDAXNodes(_ sender: Any?) { beginDAXChange(.removeNodes) }

    /// Reboot Node…: from a node's row, that node is the one chosen.
    @objc func rebootDynamoDBDAXNode(_ sender: Any?) {
        beginDAXChange(.reboot, node: (sender as? NSMenuItem)?.representedObject as? String)
    }

    /// Copy Endpoint and Copy Address: the text the item carries.
    @objc func copyDynamoDBDAXText(_ sender: Any?) {
        guard let text = (sender as? NSMenuItem)?.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Opens the tab and the change's sheet (or says in the tab why the change can't be made now). The cluster is read
    /// first when it hasn't been, and the sheet waits for it.
    private func beginDAXChange(_ change: DynamoDBDAXChange.Kind, node: String? = nil) {
        guard let connection = selectedDAXConnection, let tab = openDAXClusterTab(connection) else { return }
        if tab.cluster.managed == nil, tab.cluster.managementProblem == nil {
            tab.cluster.loadIfNeeded()
            Task { [weak tab] in
                for _ in 0..<100 where tab?.cluster.isLoading == true { try? await Task.sleep(for: .milliseconds(50)) }
                tab?.begin(change, node: node)
            }
            return
        }
        tab.begin(change, node: node)
    }

    // MARK: Choosing a cluster

    /// Choose DAX Cluster… on a DAX connection: another cluster in the region, saved as the connection's and connected
    /// to. Connect Through DAX… on a connection to a region: a DAX connection to the cluster chosen, saved beside it with
    /// the same keys and settings, and connected in this window.
    @objc func chooseDynamoDBDAXCluster(_ sender: Any?) {
        guard let connection = selectedConnection, let session = connection.session else { return }
        let isDAX = connection.profile.deployment == .dax
        let model = DynamoDBDAXClusterChooserModel(session: session, current: isDAX ? connection.profile.dax?.effectiveClusterName : nil)
        let closer = SheetCloser()
        let finish: (DAXClusterDescription?) -> Void = { [weak self, weak connection] chosen in
            closer.close()
            guard let self, let connection, let chosen else { return }
            Task { await self.use(chosen, for: connection) }
        }
        #if DEBUG
        DynamoDBDAXClusterChooserModel.shown = model
        model.choose = finish
        #endif
        let host = NSHostingController(rootView: DynamoDBDAXClusterChooserView(model: model, actionTitle: isDAX ? "Use This Cluster" : "Connect", finish: finish))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = isDAX ? "Choose DAX Cluster" : "Connect Through DAX"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window = presentingWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// Goes through a chosen cluster: a DAX connection switches to it and connects again; a connection to a region gets a
    /// DAX connection beside it.
    func use(_ chosen: DAXClusterDescription, for connection: DynamoDBOpenConnection) async {
        guard var settings = chosen.connectionSettings, var profile = connection.saved.dynamoDB else { return }
        if connection.profile.deployment == .dax {
            settings.usesTLS = chosen.usesTLS
            profile.dax = settings
            var saved = connection.saved
            saved.dynamoDB = profile
            do {
                try await app.library.save(saved) {}
            } catch {
                alert("The connection couldn’t be saved.", DynamoDBOpenConnection.message(error))
                return
            }
            DynamoDBDAXClusters.cluster(for: connection)?.stop()
            connection.start()
            return
        }
        // A DAX connection beside the region's, with its keys and how it gets there.
        let original = connection.saved
        profile.id = ConnectionProfile.ID(UUID())
        profile.name = original.displayName + " through " + chosen.name
        profile.deployment = .dax
        profile.dax = settings
        profile.endpointURL = ""
        profile.lastConnectedAt = nil
        var saved = original
        saved.dynamoDB = profile
        do {
            let secrets = try await app.library.settingsAndSecrets(for: original.id).secrets
            try await app.library.save(saved, secrets: secrets)
        } catch {
            alert("The DAX connection couldn’t be saved.", DynamoDBOpenConnection.message(error))
            return
        }
        guard let stored = app.library[saved.id] else { return }
        workspace.connect(stored)
    }
}
