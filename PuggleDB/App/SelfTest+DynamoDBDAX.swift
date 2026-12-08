#if DEBUG
import AppKit
import PuggleDBKit

/// The DAX area's offline checks, on the made-up account: a DAX connection to `pugshop-cache` goes through the Kit's
/// in-process cluster (which asks the made-up account for the items, as DAX asks DynamoDB), and DAX's management API is
/// the made-up one in `SampleDynamoDB+DAX.swift`.
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "dax" or isn't
    /// given. Check names start "dynamodb dax".
    static func checkDynamoDBDAX(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let app = controller.app
        let workspace = controller.workspace
        SampleDynamoDB.account.withState { $0.areaState["dax.items"] = "1" }
        DynamoDBDAXCluster.followInterval = .milliseconds(100)
        let saved = daxConnection("Self-Test DAX")
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let dax = workspace.connect(saved, using: SampleDynamoDB.connector)
        let connected = await waitFor(15) { dax.session != nil && dax.tables != nil && !dax.isListingTables }
        let plane = dax.session?.dataPlane as? DAXDataPlane
        check("dynamodb dax: a DAX connection connects through the cluster, finds its nodes through the cluster endpoint, and lists the tables through DynamoDB",
              connected && dax.session?.usesDAX == true && plane != nil && dax.tables == ["customers", "events", "orders", "products"]
                  && DynamoDBConnectionPlace.long(dax.profile) == "DAX cluster pugshop-cache · us-west-2",
              "\(dax.state) \(dax.tables ?? [])")
        if connected, let plane {
            await checkDynamoDBDAXItems(plane)
            await checkDynamoDBDAXExplorer(controller, dax: dax)
            await checkDynamoDBDAXTab(controller, dax: dax)
            await checkDynamoDBDAXChanges(controller, dax: dax)
            await checkDynamoDBDAXReadOnly(controller, app: app)
            await checkDynamoDBDAXChoosing(controller, app: app, dax: dax, region: open)
        }
        workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
        DynamoDBDAXCluster.followInterval = .seconds(5)
        SampleDynamoDB.account.withState { $0.areaState["dax.items"] = nil }
    }

    /// A DAX connection to the made-up `pugshop-cache` cluster, signing with the made-up access key.
    private static func daxConnection(_ name: String, readOnly: Bool = false) -> SavedConnection {
        SavedConnection(dynamoDB: DynamoDBProfile(name: name, color: .purple, deployment: .dax, region: SampleDynamoDB.region,
                                                  dax: DynamoDBDAXSettings(clusterEndpoint: SampleDynamoDB.daxEndpoint, usesTLS: false),
                                                  aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: SampleDynamoDB.accessKeyID)),
                                                  isReadOnly: readOnly))
    }

    /// Items read and written through the cluster: the primary first among the nodes, GetItem, PutItem, DeleteItem and
    /// Scan, each asked of DynamoDB by the cluster.
    private static func checkDynamoDBDAXItems(_ plane: DAXDataPlane) async {
        let status = await plane.status()
        check("dynamodb dax: the cluster’s three nodes are found, the primary first, each in its Availability Zone",
              status.nodes.count == 3 && status.nodes.first?.role == .leader && !status.isSingleEndpoint
                  && status.nodes.map { $0.availabilityZone ?? "" } == ["us-west-2a", "us-west-2b", "us-west-2c"],
              "\(status.nodes)")
        SampleDynamoDB.account.clearSent()
        let key: DynamoDBItem = ["customerId": .string("c-100"), "orderDate": .string("2026-05-02T10:15:00Z")]
        let read = try? await plane.getItem(DynamoDBGetItemRequest(tableName: "orders", key: key))
        let sent = SampleDynamoDB.account.sent
        check("dynamodb dax: GetItem through the cluster reads the item, the cluster asking DynamoDB for the table’s keys and the item",
              read?.item?["status"] == .string("SHIPPED") && read?.item?["total"] == .number(DynamoDBNumber("42.50")!)
                  && sent.contains(DynamoDBService.dynamoDB.target("GetItem")) && sent.contains(DynamoDBService.dynamoDB.target("DescribeTable")),
              "\(String(describing: read?.item)) \(sent)")
        let customer: DynamoDBItem = ["customerId": .string("c-dax"), "name": .string("Waffles"), "visits": .number(DynamoDBNumber(3))]
        var wrote = true
        do {
            _ = try await plane.putItem(DynamoDBPutItemRequest(tableName: "customers", item: customer))
        } catch {
            wrote = false
        }
        let back = try? await plane.getItem(DynamoDBGetItemRequest(tableName: "customers", key: ["customerId": .string("c-dax")]))
        let scan = try? await plane.scan(DynamoDBScanRequest(tableName: "customers"))
        var deleted = true
        do {
            _ = try await plane.deleteItem(DynamoDBDeleteItemRequest(tableName: "customers", key: ["customerId": .string("c-dax")]))
        } catch {
            deleted = false
        }
        let gone = try? await plane.getItem(DynamoDBGetItemRequest(tableName: "customers", key: ["customerId": .string("c-dax")]))
        check("dynamodb dax: PutItem, Scan and DeleteItem go through the cluster too",
              wrote && back?.item?["name"] == .string("Waffles") && scan?.items.contains { $0["customerId"] == .string("c-dax") } == true
                  && deleted && gone != nil && gone?.item == nil,
              "\(wrote) \(String(describing: back?.item)) \(scan?.count ?? -1) \(deleted) \(String(describing: gone?.item))")
    }

    /// The explorer: a DAX Cluster row under the connection with its status and nodes, a row for each node, and their
    /// context menus.
    private static func checkDynamoDBDAXExplorer(_ controller: DynamoDBWindowController, dax: DynamoDBOpenConnection) async {
        let explorer = controller.explorer
        let id = dax.id
        let clusterRow = DynamoDBTreeSelection.areaRow(id, table: nil, area: "dax", id: "cluster")
        func row(_ selection: DynamoDBTreeSelection) -> DynamoDBExplorerRow? {
            if case .areaRow(_, _, let row)? = explorer.treeItem(for: selection)?.kind { row } else { nil }
        }
        func nodeTitles() -> [String] {
            explorer.children(of: clusterRow).compactMap { item in if case .areaRow(_, _, let row) = item.kind { row.title } else { nil } }
        }
        let shown = await waitFor(10) { row(clusterRow)?.detail == "available · 3 nodes" && nodeTitles().count == 3 }
        check("dynamodb dax explorer: the connection has a DAX Cluster row with the cluster’s status and nodes, and a row for each node by its ID",
              shown && nodeTitles() == ["pugshop-cache-a", "pugshop-cache-b", "pugshop-cache-c"],
              "\(row(clusterRow)?.detail ?? "no row") \(nodeTitles())")
        let nodeRows = explorer.children(of: clusterRow).compactMap { item -> DynamoDBExplorerRow? in
            if case .areaRow(_, _, let row) = item.kind { row } else { nil }
        }
        check("dynamodb dax explorer: each node’s row says its role and Availability Zone, and drags out as its address",
              nodeRows.map(\.detail) == ["primary · us-west-2a", "replica · us-west-2b", "replica · us-west-2c"]
                  && nodeRows.first?.dragText == "10.0.1.11:8111" && nodeRows.first?.symbol == "star.circle",
              "\(nodeRows.map(\.detail)) \(nodeRows.first?.dragText ?? "")")
        func titles(_ selection: DynamoDBTreeSelection) -> [String] {
            guard let item = explorer.treeItem(for: selection) else { return [] }
            let menu = NSMenu()
            explorer.build(menu, for: item)
            return menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        }
        let clusterMenu = titles(clusterRow)
        let nodeMenu = titles(.areaRow(id, table: nil, area: "dax", id: "node:10.0.2.12:8111"))
        let connectionMenu = titles(.connection(id))
        check("dynamodb dax explorer: the rows’ menus show the cluster, find the nodes again, add, remove and reboot nodes, and copy the endpoint or address",
              ["Show DAX Cluster", "Find Nodes Again", "Add Nodes…", "Remove Nodes…", "Choose DAX Cluster…", "Copy Endpoint"].allSatisfy(clusterMenu.contains)
                  && ["Show DAX Cluster", "Reboot Node…", "Copy Address"].allSatisfy(nodeMenu.contains)
                  && ["Show DAX Cluster", "Choose DAX Cluster…"].allSatisfy(connectionMenu.contains),
              "\(clusterMenu) | \(nodeMenu) | \(connectionMenu)")
        controller.workspace.treeSelection = clusterRow
        let opened = controller.openExplorerNode(clusterRow, connection: dax)
        let tab = controller.workspace.selectedTab?.model as? DynamoDBDAXClusterTab
        check("dynamodb dax explorer: double-clicking the DAX Cluster row opens the DAX Cluster tab",
              opened && tab != nil && controller.workspace.selectedTab?.title == "DAX Cluster",
              "\(controller.workspace.tabs.map(\.title))")
        if let selected = controller.workspace.selectedTab { controller.workspace.removeTab(selected.id) }
    }

    /// The DAX Cluster tab: what DAX's management API says about the cluster.
    private static func checkDynamoDBDAXTab(_ controller: DynamoDBWindowController, dax: DynamoDBOpenConnection) async {
        controller.workspace.treeSelection = .connection(dax.id)
        check("dynamodb dax tab: Connection ▸ DAX Cluster’s commands are on for a DAX connection",
              [#selector(DynamoDBWindowController.showDynamoDBDAXCluster(_:)), #selector(DynamoDBWindowController.chooseDynamoDBDAXCluster(_:)),
               #selector(DynamoDBWindowController.findDynamoDBDAXNodes(_:)), #selector(DynamoDBWindowController.addDynamoDBDAXNodes(_:)),
               #selector(DynamoDBWindowController.removeDynamoDBDAXNodes(_:)), #selector(DynamoDBWindowController.rebootDynamoDBDAXNode(_:))]
                  .allSatisfy(controller.canPerform)
                  && DynamoDBWindowController.dynamoDBDAXMenuItems.contains { $0.menu == .connection && $0.item.title == "DAX Cluster" })
        controller.showDynamoDBDAXCluster(nil)
        guard let tab = controller.workspace.selectedTab?.model as? DynamoDBDAXClusterTab else {
            check("dynamodb dax tab: Show DAX Cluster opens the tab", false)
            return
        }
        let cluster = tab.cluster
        cluster.load()
        let read = await waitFor(10) { !cluster.isLoading && cluster.managed != nil && !cluster.events.isEmpty }
        let managed = cluster.managed
        check("dynamodb dax tab: the cluster as DAX describes it: available, three dax.r5.large nodes, its endpoint, no TLS, encrypted at rest",
              read && managed?.status == "available" && managed.map(DynamoDBDAXText.nodes) == "3 × dax.r5.large"
                  && managed?.discoveryEndpoint?.connectionText(usesTLS: false) == SampleDynamoDB.daxEndpoint
                  && managed.map(DynamoDBDAXText.encryption) == "Not in transit; at rest",
              "\(String(describing: managed))")
        let ttl = cluster.parameters.first { $0.name == DAXClusterParameter.itemTTL }
        check("dynamodb dax tab: the cache settings name the item and query TTLs as durations",
              ttl.map(DynamoDBDAXText.parameterValue) == "5 minutes" && DynamoDBDAXText.parameterTitle(DAXClusterParameter.queryTTL) == "Query cache TTL",
              "\(cluster.parameters) \(cluster.partProblems)")
        check("dynamodb dax tab: the subnet group with its VPC and subnets, the events and the tags",
              cluster.subnetGroup?.vpcID == "vpc-0a1b2c3d4e5f60718" && cluster.subnetGroup?.subnets.count == 3
                  && cluster.events.first?.message == "Node pugshop-cache-c added" && cluster.tags.map(\.key) == ["team", "stage"]
                  && cluster.partProblems.isEmpty,
              "\(String(describing: cluster.subnetGroup)) \(cluster.events.map(\.message)) \(cluster.tags) \(cluster.partProblems)")
        let nodes = cluster.discovery?.nodes ?? []
        check("dynamodb dax tab: each node the connection found is matched to DAX’s node, with its status",
              nodes.compactMap { cluster.managedNode(for: $0)?.nodeID } == ["pugshop-cache-a", "pugshop-cache-b", "pugshop-cache-c"]
                  && nodes.compactMap { cluster.managedNode(for: $0)?.status } == ["available", "available", "available"],
              "\(nodes)")
    }

    /// Add Nodes…, Remove Nodes… and Reboot Node…: the sheet, the request, and the cluster followed until it's
    /// available again.
    private static func checkDynamoDBDAXChanges(_ controller: DynamoDBWindowController, dax: DynamoDBOpenConnection) async {
        controller.workspace.treeSelection = .connection(dax.id)
        controller.addDynamoDBDAXNodes(nil)
        guard let tab = controller.workspace.selectedTab?.model as? DynamoDBDAXClusterTab else {
            check("dynamodb dax changes: Add Nodes… opens the DAX Cluster tab", false)
            return
        }
        let cluster = tab.cluster
        _ = await waitFor(5) { tab.sheet != nil }
        let add = tab.sheet
        check("dynamodb dax changes: Add Nodes… opens its sheet at one node more, up to DAX’s eleven",
              add?.kind == .addNodes && add?.newTotal == 4 && add?.choices == 4...11 && add?.actionTitle == "Add 1 Node",
              "\(String(describing: add?.newTotal)) \(String(describing: add?.choices))")
        SampleDynamoDB.account.clearSent()
        await add?.submit()
        tab.sheet = nil
        let followed = await waitFor(1) { cluster.following != nil || cluster.managed?.status == "modifying" }
        let added = await waitFor(10) { cluster.following == nil && cluster.managed?.status == "available" && cluster.managed?.totalNodes == 4 }
        check("dynamodb dax changes: Add Nodes sends IncreaseReplicationFactor, and the tab follows the cluster while it’s modifying until it has four nodes",
              followed && added && SampleDynamoDB.account.sent.contains(DynamoDBService.daxManagement.target("IncreaseReplicationFactor"))
                  && cluster.note?.isFailure == false,
              "\(String(describing: cluster.managed?.status)) \(String(describing: cluster.managed?.totalNodes)) \(SampleDynamoDB.account.sent)")

        controller.workspace.treeSelection = .connection(dax.id)
        controller.findDynamoDBDAXNodes(nil)
        let foundFour = await waitFor(10) { !cluster.isLoading && cluster.discovery?.nodes.count == 4 }
        let fourIDs = (cluster.discovery?.nodes ?? []).compactMap { cluster.managedNode(for: $0)?.nodeID }
        check("dynamodb dax changes: Find Nodes Again then finds the fourth node, matched to the cluster’s pugshop-cache-d",
              foundFour && fourIDs == ["pugshop-cache-a", "pugshop-cache-b", "pugshop-cache-c", "pugshop-cache-d"], "\(fourIDs)")

        controller.removeDynamoDBDAXNodes(nil)
        _ = await waitFor(5) { tab.sheet?.kind == .removeNodes }
        let remove = tab.sheet
        let removable = remove?.removableNodes.map(\.nodeID) ?? []
        remove?.nodesToRemove = ["pugshop-cache-c", "pugshop-cache-d"]
        let tooMany = remove?.problem
        remove?.nodesToRemove = ["pugshop-cache-d"]
        check("dynamodb dax changes: Remove Nodes… offers the replicas, and wants as many checked as it removes, or none",
              remove?.newTotal == 3 && removable == ["pugshop-cache-b", "pugshop-cache-c", "pugshop-cache-d"]
                  && tooMany == "Check 1 node, or none to let DAX choose." && remove?.problem == nil,
              "\(removable) \(tooMany ?? "")")
        SampleDynamoDB.account.clearSent()
        await remove?.submit()
        tab.sheet = nil
        let removed = await waitFor(10) { cluster.following == nil && cluster.managed?.status == "available" && cluster.managed?.totalNodes == 3 }
        check("dynamodb dax changes: Remove Nodes sends DecreaseReplicationFactor with the node named, and the cluster ends with three",
              removed && SampleDynamoDB.account.sent.contains(DynamoDBService.daxManagement.target("DecreaseReplicationFactor")),
              "\(String(describing: cluster.managed?.totalNodes)) \(SampleDynamoDB.account.sent)")

        let item = NSMenuItem(title: "Reboot Node…", action: #selector(DynamoDBWindowController.rebootDynamoDBDAXNode(_:)), keyEquivalent: "")
        item.representedObject = "pugshop-cache-b"
        controller.rebootDynamoDBDAXNode(item)
        _ = await waitFor(5) { tab.sheet?.kind == .reboot }
        let reboot = tab.sheet
        check("dynamodb dax changes: Reboot Node… from a node’s row chooses that node",
              reboot?.nodeToReboot == "pugshop-cache-b" && reboot?.actionTitle == "Reboot Node", "\(String(describing: reboot?.nodeToReboot))")
        SampleDynamoDB.account.clearSent()
        await reboot?.submit()
        tab.sheet = nil
        let rebooted = await waitFor(10) { cluster.following == nil && cluster.managed?.status == "available" }
        check("dynamodb dax changes: Reboot Node sends RebootNode, and the tab follows the cluster until it’s available again",
              rebooted && SampleDynamoDB.account.sent.contains(DynamoDBService.daxManagement.target("RebootNode")),
              "\(SampleDynamoDB.account.sent)")
        if let selected = controller.workspace.tab(of: tab) { controller.workspace.removeTab(selected.id) }
    }

    /// A read-only DAX connection offers no changes, and the Kit refuses one sent anyway.
    private static func checkDynamoDBDAXReadOnly(_ controller: DynamoDBWindowController, app: AppModel) async {
        let saved = daxConnection("Self-Test DAX (read-only)", readOnly: true)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved, using: SampleDynamoDB.connector)
        let connected = await waitFor(15) { open.session != nil }
        controller.workspace.treeSelection = .connection(open.id)
        let cluster = DynamoDBDAXClusters.cluster(for: open)
        cluster?.load()
        _ = await waitFor(10) { cluster?.managed != nil && cluster?.isLoading == false }
        var refused = ""
        do {
            _ = try await open.session?.client.send(DAXIncreaseReplicationFactorRequest(clusterName: "pugshop-cache", newReplicationFactor: 4))
        } catch let error as DynamoDBError {
            refused = error.code
        } catch {
            refused = "\(error)"
        }
        check("dynamodb dax: a read-only DAX connection shows the cluster but offers no changes, and the Kit refuses one sent anyway",
              connected && controller.canPerform(#selector(DynamoDBWindowController.showDynamoDBDAXCluster(_:)))
                  && !controller.canPerform(#selector(DynamoDBWindowController.addDynamoDBDAXNodes(_:)))
                  && !controller.canPerform(#selector(DynamoDBWindowController.rebootDynamoDBDAXNode(_:)))
                  && cluster?.refusal(of: .addNodes) == "The connection is read-only." && refused == DynamoDBError.ownPrefix + "ReadOnly",
              "\(refused) \(cluster?.refusal(of: .addNodes) ?? "")")
        controller.workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }

    /// Choose DAX Cluster… switches a DAX connection to another cluster; Connect Through DAX… on a connection to a region
    /// saves and connects a DAX connection beside it.
    private static func checkDynamoDBDAXChoosing(_ controller: DynamoDBWindowController, app: AppModel, dax: DynamoDBOpenConnection,
                                                 region: DynamoDBOpenConnection) async {
        let workspace = controller.workspace
        workspace.treeSelection = .connection(dax.id)
        controller.chooseDynamoDBDAXCluster(nil)
        guard let chooser = DynamoDBDAXClusterChooserModel.shown else {
            check("dynamodb dax choose: Choose DAX Cluster… opens its sheet", false)
            return
        }
        chooser.load()
        let listed = await waitFor(10) { chooser.state == .loaded }
        check("dynamodb dax choose: Choose DAX Cluster… lists the region’s clusters, starting on the connection’s",
              listed && chooser.clusters.map(\.name) == ["orders-dax", "pugshop-cache"] && chooser.selectedName == "pugshop-cache",
              "\(chooser.state) \(chooser.clusters.map(\.name))")
        chooser.selectedName = "orders-dax"
        chooser.choose?(chooser.selectedCluster)
        let switched = await waitFor(15) { dax.profile.dax?.effectiveClusterName == "orders-dax" && dax.session?.usesDAX == true }
        let stored = app.library[dax.id]?.dynamoDB?.dax
        check("dynamodb dax choose: the cluster chosen is saved as the connection’s (its daxs:// endpoint, TLS on), and the connection connects to it",
              switched && stored?.clusterEndpoint == "daxs://orders-dax.abc123.dax-clusters.us-west-2.amazonaws.com" && stored?.usesTLS == true
                  && stored?.clusterName == "orders-dax",
              "\(String(describing: stored)) \(dax.state)")
        _ = await waitFor(3) { controller.window?.attachedSheet == nil }

        workspace.treeSelection = .connection(region.id)
        let item = NSMenuItem(title: "Choose DAX Cluster…", action: #selector(DynamoDBWindowController.chooseDynamoDBDAXCluster(_:)), keyEquivalent: "")
        let enabled = controller.validateMenuItem(item)
        check("dynamodb dax choose: on a connection to a region the command is Connect Through DAX…", enabled && item.title == "Connect Through DAX…", item.title)
        controller.chooseDynamoDBDAXCluster(nil)
        guard let through = DynamoDBDAXClusterChooserModel.shown, through !== chooser else {
            check("dynamodb dax choose: Connect Through DAX… opens its sheet", false)
            return
        }
        through.load()
        _ = await waitFor(10) { through.state == .loaded }
        through.selectedName = "pugshop-cache"
        let before = Set(workspace.connections.map(\.id))
        through.choose?(through.selectedCluster)
        let added = await waitFor(15) {
            workspace.connections.contains { !before.contains($0.id) && $0.profile.deployment == .dax && $0.session != nil }
        }
        let new = workspace.connections.first { !before.contains($0.id) }
        check("dynamodb dax choose: Connect Through DAX… saves a DAX connection beside the region’s, with its keys, and connects it in the window",
              added && new?.name == "Self-Test DynamoDB through pugshop-cache" && new?.profile.dax?.clusterEndpoint == SampleDynamoDB.daxEndpoint
                  && new?.profile.region == SampleDynamoDB.region && region.profile.deployment == .aws,
              "\(new?.name ?? "none") \(String(describing: new?.profile.dax))")
        if let new {
            workspace.disconnect(new.id)
            await app.library.delete([new.id])
        }
        _ = await waitFor(3) { controller.window?.attachedSheet == nil }
    }
}
#endif
