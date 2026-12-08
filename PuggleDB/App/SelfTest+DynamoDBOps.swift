#if DEBUG
import AppKit
import PuggleDBKit

/// The Ops area's offline checks, on the made-up account (`SampleDynamoDB+Ops`): the Table menu's items and the
/// explorer's rows; the metrics charts of a table and an index; the stream records viewer, its shard family, a deletion
/// by time to live, following and one shard from a sequence number; Contributor Insights' reports and turning it on and
/// off; adding, changing and deleting a replica, a provisioned table refused, a legacy global table explained, a strong
/// consistency one's limits; and Kinesis destinations turned on, changed and off. Every change is undone after.
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "ops" or isn't
    /// given. Check names start "dynamodb ops".
    static func checkDynamoDBOps(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        await checkDynamoDBOpsMenus(controller, open: open)
        await checkDynamoDBOpsMetrics(controller, open: open)
        await checkDynamoDBOpsStream(controller, open: open)
        await checkDynamoDBOpsInsights(controller, open: open)
        await checkDynamoDBOpsReplicas(controller, open: open)
        await checkDynamoDBOpsKinesis(controller, open: open)
        await checkDynamoDBOpsReadOnly(controller)
        checkDynamoDBOpsLocal()
        controller.workspace.closeTabs { $0.model is DynamoDBMetricsModel || $0.model is DynamoDBStreamModel || $0.model is DynamoDBInsightsModel
            || $0.model is DynamoDBReplicasModel || $0.model is DynamoDBKinesisModel }
        SampleDynamoDB.account.reset()
    }

    // MARK: Menus and the explorer

    private static func checkDynamoDBOpsMenus(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let actions = DynamoDBWindowController.dynamoDBOpsMenuItems.compactMap(\.item.action)
        let titles = DynamoDBWindowController.dynamoDBOpsMenuItems.map(\.item.title)
        controller.workspace.treeSelection = .table(open.id, table: "orders")
        let enabled = actions.allSatisfy { controller.canPerform($0) }
        let item = NSMenuItem(title: "", action: #selector(DynamoDBWindowController.showDynamoDBMetrics(_:)), keyEquivalent: "")
        controller.updateDynamoDBOpsItem(item)
        check("dynamodb ops menus: the Table menu has Metrics, Contributor Insights, Global Table Replicas, Stream Records and Kinesis Data Streams, enabled for a selected table and naming it",
              titles == ["Metrics", "Contributor Insights", "Global Table Replicas", "Stream Records", "Kinesis Data Streams"]
                  && DynamoDBWindowController.dynamoDBOpsMenuItems.allSatisfy { $0.menu == .collection && $0.item.keyEquivalent.isEmpty } && enabled
                  && item.title == "Metrics of “orders”",
              "\(titles) \(enabled) \(item.title)")

        for table in ["events", "orders"] where open.descriptions[table] == nil { await open.describe(table) }
        let eventsRows = controller.dynamoDBOpsExplorerRows(under: .table(open.id, table: "events"), connection: open)
        let ordersRows = controller.dynamoDBOpsExplorerRows(under: .table(open.id, table: "orders"), connection: open)
        let menu = DynamoDBExplorerMenu(window: controller, rows: [.table(open.id, table: "orders")])
        controller.addDynamoDBOpsItems(for: [.table(open.id, table: "orders")], connection: open, to: menu)
        let indexMenu = DynamoDBExplorerMenu(window: controller, rows: [.index(open.id, table: "orders", index: "status-index")])
        controller.addDynamoDBOpsItems(for: [.index(open.id, table: "orders", index: "status-index")], connection: open, to: indexMenu)
        let localMenu = DynamoDBExplorerMenu(window: controller, rows: [.index(open.id, table: "orders", index: "by-total")])
        controller.addDynamoDBOpsItems(for: [.index(open.id, table: "orders", index: "by-total")], connection: open, to: localMenu)
        check("dynamodb ops explorer: a table with a stream has a Stream row; a table’s menu opens each tool, a global index’s its metrics and Contributor Insights, a local index’s nothing",
              eventsRows.map(\.title) == ["Stream"] && eventsRows.first?.detail == "new and old images" && ordersRows.isEmpty
                  && menu.items.map(\.title) == ["Metrics", "Contributor Insights", "Global Table Replicas", "Stream Records", "Kinesis Data Streams"]
                  && indexMenu.items.map(\.title) == ["Index Metrics", "Index Contributor Insights"] && localMenu.items.isEmpty,
              "\(eventsRows.map(\.title)) \(ordersRows.map(\.title)) \(menu.items.map(\.title)) \(indexMenu.items.map(\.title))")

        let opened = controller.openExplorerNode(.areaRow(open.id, table: "events", area: "ops", id: "stream"), connection: open)
        check("dynamodb ops explorer: the Stream row opens the table’s Stream Records tab",
              opened && controller.workspace.selectedTab?.model is DynamoDBStreamModel && controller.workspace.selectedTab?.model.tableName == "events")
    }

    // MARK: Metrics

    private static func checkDynamoDBOpsMetrics(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        SampleDynamoDB.account.clearSent()
        guard let model = controller.openDynamoDBOps(.metrics, table: "orders", on: open) as? DynamoDBMetricsModel else {
            check("dynamodb ops metrics: Metrics opens a tab", false)
            return
        }
        await model.read(again: false)
        let ids = model.drawings.map(\.id)
        let throttles = model.drawings.first { $0.id == "throttles" }
        let read = model.drawings.first { $0.id == "read" }
        let latency = model.drawings.first { $0.id == "latency" }
        let sent = SampleDynamoDB.account.sent
        let throttlePoints = throttles?.lines.first?.points ?? []
        check("dynamodb ops metrics: a table’s charts come from ListMetrics and GetMetricData: capacity per second without a provisioned line on demand, throttles with the quiet minutes drawn as zero, latency by operation",
              ids == ["read", "write", "throttles", "latency", "returned", "conditions"] && model.reading.problem == nil
                  && read?.lines.map(\.label) == ["Consumed"] && (read?.lines.first?.points.allSatisfy { $0.value > 1 && $0.value < 4 } ?? false)
                  && (179...181).contains(throttlePoints.count) && throttlePoints.contains { $0.value == 0 } && throttlePoints.contains { $0.value == 3 }
                  && throttles?.lines.map(\.label) == ["Reads", "Writes"] && latency?.lines.map(\.label) == ["GetItem", "Query", "Scan", "PutItem"]
                  && sent.contains(DynamoDBService.cloudWatch.target("ListMetrics")) && sent.contains(DynamoDBService.cloudWatch.target("GetMetricData")),
              "\(ids) \(model.reading.problem ?? "") \(read?.lines.map(\.label) ?? []) \(throttlePoints.count) \(sent)")

        model.latencyStat = "p99"
        await model.read(again: true)
        let p99 = model.drawings.first { $0.id == "latency" }?.lines.first?.points.first?.value ?? 0
        model.index = "status-index"
        await model.read(again: false)
        let indexIDs = model.drawings.map(\.id)
        let indexDimensions = model.drawings.first?.chart.series.first?.metric.dimension("GlobalSecondaryIndexName")
        model.index = nil
        model.window = .week
        await model.read(again: false)
        let weekPoints = model.drawings.first { $0.id == "read" }?.lines.first?.points.count ?? 0
        check("dynamodb ops metrics: the latency statistic, an index’s own charts and a week’s hourly points",
              p99 > 10 && indexIDs == ["read", "write", "throttles"] && indexDimensions == "status-index" && (168...169).contains(weekPoints)
                  && model.rangeWords.hasPrefix("1-hour points"),
              "\(p99) \(indexIDs) \(weekPoints) \(model.rangeWords)")
        model.window = .threeHours

        guard let customers = controller.openDynamoDBOps(.metrics, table: "customers", on: open) as? DynamoDBMetricsModel else {
            check("dynamodb ops metrics: Metrics opens a tab for “customers”", false)
            return
        }
        await customers.read(again: false)
        let lines = customers.drawings.first { $0.id == "read" }?.lines
        check("dynamodb ops metrics: a provisioned table’s capacity charts have its provisioned line, read in five-minute points",
              lines?.map(\.label) == ["Consumed", "Provisioned"] && (36...37).contains(lines?.last?.points.count ?? 0) && lines?.last?.points.first?.value == 5,
              "\(lines?.map(\.label) ?? []) \(lines?.last?.points.count ?? 0)")
    }

    // MARK: Stream records

    private static func checkDynamoDBOpsStream(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let model = controller.openDynamoDBOps(.stream, table: "events", on: open) as? DynamoDBStreamModel else {
            check("dynamodb ops stream: Stream Records opens a tab", false)
            return
        }
        model.appeared()
        let described = await waitFor(5) { model.stream != nil && model.tree.shards.count == 2 }
        check("dynamodb ops stream: the table’s stream is listed and described, its child shard under its closed parent",
              described && model.streams.map(\.label) == ["2026-06-01T09:00:00.000"] && model.tree.rows.map(\.depth) == [0, 1]
                  && model.tree.rows.first?.shard.id == SampleDynamoDB.parentShard && model.tree.openCount == 1,
              "\(model.streams.map(\.label)) \(model.tree.rows.map(\.id)) \(model.reading.problem ?? "")")

        model.start = .oldest
        model.follows = false
        model.startReading()
        let read = await waitFor(5) { !model.isRunning && model.records.count == 7 }
        let events = model.records.map(\.eventName)
        let shards = model.records.map(\.shardID)
        let ttl = model.records.last
        check("dynamodb ops stream: reading from the oldest record reads the parent shard to its end before its child: five inserts, then a modification and a deletion by TTL",
              read && events == ["INSERT", "INSERT", "INSERT", "INSERT", "INSERT", "MODIFY", "REMOVE"]
                  && shards == Array(repeating: SampleDynamoDB.parentShard, count: 5) + [SampleDynamoDB.childShard, SampleDynamoDB.childShard]
                  && ttl?.eventWords == "Deleted by TTL" && ttl?.isTimeToLiveDeletion == true
                  && model.records.dropFirst(5).first?.changedAttributes == ["kind"]
                  && model.records.first?.keysText.contains("feeder-1") == true && model.records.first?.keysText.contains("1780304400") == true,
              "\(events) \(model.records.map(\.sequenceNumber)) \(model.reading.problem ?? "")")

        model.eventFilter = .remove
        let removals = model.shown.count
        model.eventFilter = .all
        model.search = "door-2"
        let searched = model.shown.count
        model.search = ""
        check("dynamodb ops stream: the list narrows to an event or to keys that match",
              removals == 1 && searched == 3, "\(removals) \(searched)")

        model.follows = true
        model.startReading()
        let caughtUp = await waitFor(5) { model.records.count == 7 && model.isRunning }
        SampleDynamoDB.account.withState { $0.areaState["ops.stream.more"] = "1" }
        let followed = await waitFor(5) { model.records.count == 8 }
        model.stop()
        SampleDynamoDB.account.withState { $0.areaState["ops.stream.more"] = nil }
        check("dynamodb ops stream: Follow keeps reading the open child shard and shows a change made meanwhile",
              caughtUp && followed && model.records.last?.sequenceNumber == "200000000000000000003" && !model.isRunning,
              "\(model.records.count) \(model.records.last?.sequenceNumber ?? "")")

        model.follows = false
        model.shard = SampleDynamoDB.parentShard
        model.start = .atSequence
        model.sequenceText = "100000000000000000003"
        model.startReading()
        let single = await waitFor(5) { !model.isRunning && model.isFinished }
        let singleRecords = model.records.map(\.sequenceNumber)
        model.shard = nil
        let backToOldest = model.start == .oldest
        model.start = .atSequence
        let refusal = model.startRefusal
        model.start = .oldest
        check("dynamodb ops stream: one shard read from a sequence number gives its records from there, and is read to its end; a sequence number needs a shard",
              single && singleRecords == ["100000000000000000003", "100000000000000000004", "100000000000000000005"]
                  && backToOldest && refusal == "A sequence number is a shard’s: choose the shard first.",
              "\(singleRecords) \(model.isFinished) \(refusal ?? "")")

        guard let orders = controller.openDynamoDBOps(.stream, table: "orders", on: open) as? DynamoDBStreamModel else {
            check("dynamodb ops stream: Stream Records opens a tab for “orders”", false)
            return
        }
        orders.appeared()
        let none = await waitFor(5) { orders.reading.hasFinished && !orders.reading.isReading }
        check("dynamodb ops stream: a table without a stream says so", none && orders.streams.isEmpty && orders.startRefusal == "The table has no stream.",
              "\(orders.streams.count) \(orders.startRefusal ?? "")")
    }

    // MARK: Contributor Insights

    private static func checkDynamoDBOpsInsights(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let model = controller.openDynamoDBOps(.insights, table: "orders", on: open) as? DynamoDBInsightsModel else {
            check("dynamodb ops insights: Contributor Insights opens a tab", false)
            return
        }
        await model.read()
        let reported = await waitFor(5) { !model.isReadingReports && model.reports.count == 4 }
        let top = model.current?.rules.first.flatMap { model.reports[$0.name] }?.contributors.first?.keys
        check("dynamodb ops insights: a table with Contributor Insights on shows its four rules’ top keys, the most accessed partition key first",
              reported && model.targets.map(\.indexName) == [nil, "status-index"] && model.current?.isEnabled == true
                  && model.current?.rules.map(\.kind) == [.accessedPartitionKeys, .accessedItems, .throttledPartitionKeys, .throttledItems] && top == ["c-100"],
              "\(model.targets.map(\.statusWords)) \(model.reports.count) \(top ?? [])")

        model.index = "status-index"
        let offRefusal = model.changeRefusal(enable: false)
        model.send(enable: true, mode: .throttledKeys)
        let on = await waitFor(5) { model.current?.isEnabled == true && !model.isWatching && model.reports.count == 2 }
        let mode = model.current?.mode
        model.send(enable: false, mode: nil)
        let off = await waitFor(5) { model.current?.status == "DISABLED" && !model.isWatching }
        check("dynamodb ops insights: an index’s is turned on with throttled keys only (two rules), followed until ENABLED, and off again",
              offRefusal == "It’s off." && on && mode == .throttledKeys && off && model.reports.isEmpty,
              "\(model.current?.status ?? "") \(String(describing: mode)) \(model.reports.count)")
    }

    // MARK: Replicas

    private static func checkDynamoDBOpsReplicas(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let model = controller.openDynamoDBOps(.replicas, table: "orders", on: open) as? DynamoDBReplicasModel else {
            check("dynamodb ops replicas: Global Table Replicas opens a tab", false)
            return
        }
        await model.read()
        check("dynamodb ops replicas: a table of one region says so, and a replica may be added",
              model.shape == .regional && model.replicas.isEmpty && model.addRefusal == nil && model.summary.contains("one region"),
              "\(String(describing: model.shape)) \(model.addRefusal ?? "") \(model.reading.problem ?? "")")
        await checkDynamoDBOpsReplicaChanges(controller, open: open, model: model)

        guard let customers = controller.openDynamoDBOps(.replicas, table: "customers", on: open) as? DynamoDBReplicasModel else {
            check("dynamodb ops replicas: Global Table Replicas opens a tab for “customers”", false)
            return
        }
        await customers.read()
        let refused = await customers.send(DynamoDBReplicaUpdatesRequest(tableName: "customers", changes: [.create(DynamoDBReplicaSettings(regionName: "us-east-1"))]),
                                           done: "")
        check("dynamodb ops replicas: a provisioned table says it needs auto scaling first, and DynamoDB’s refusal comes back in its words",
              customers.hints.first?.contains("auto scaling") == true && refused?.contains("Pay-Per-Request or AutoScaled") == true, refused ?? "")

        SampleDynamoDB.account.withState { $0.areaState["ops.legacy.products"] = "1" }
        guard let products = controller.openDynamoDBOps(.replicas, table: "products", on: open) as? DynamoDBReplicasModel else {
            check("dynamodb ops replicas: Global Table Replicas opens a tab for “products”", false)
            return
        }
        await products.read()
        var isLegacy = false
        if case .legacy? = products.shape { isLegacy = true }
        check("dynamodb ops replicas: a legacy global table (2017.11.29) shows its replicas and how to update it, and changes nothing",
              isLegacy && products.replicas.map(\.regionName) == ["us-west-2", "us-east-1"] && products.addRefusal == DynamoDBGlobalTables.legacyExplanation
                  && products.deleteRefusal("us-east-1") == DynamoDBGlobalTables.legacyExplanation && products.summary.contains("2019.11.21"),
              "\(String(describing: products.shape))")
        SampleDynamoDB.account.withState { $0.areaState["ops.legacy.products"] = nil }

        SampleDynamoDB.account.withState { state in
            state.tables["events"]?.description["GlobalTableVersion"] = "2019.11.21"
            state.tables["events"]?.description["MultiRegionConsistency"] = "STRONG"
            state.tables["events"]?.description["Replicas"] = [["RegionName": "us-west-2", "ReplicaStatus": "ACTIVE"], ["RegionName": "us-east-1", "ReplicaStatus": "ACTIVE"]]
            state.tables["events"]?.description["GlobalTableWitnesses"] = [["RegionName": "us-east-2", "WitnessStatus": "ACTIVE"]]
        }
        guard let events = controller.openDynamoDBOps(.replicas, table: "events", on: open) as? DynamoDBReplicasModel else {
            check("dynamodb ops replicas: Global Table Replicas opens a tab for “events”", false)
            return
        }
        await events.read()
        check("dynamodb ops replicas: a strong consistency global table names its witness and limits, and refuses adding a replica or removing one alone",
              events.summary.contains("strong") && events.addRefusal?.contains("strong") == true && events.deleteRefusal("us-east-1") != nil
                  && (events.opsTable?.globalTable.witnesses.map(\.regionName) ?? []) == ["us-east-2"] && events.hints.isEmpty,
              "\(events.summary) \(events.addRefusal ?? "")")
        SampleDynamoDB.account.withState { $0.tables["events"] = SampleDynamoDBTables.events }
    }

    /// Adds a replica of `orders`, changes it and deletes it. Whatever is missing on the way fails a check and ends these
    /// steps, leaving the other replica checks to run.
    private static func checkDynamoDBOpsReplicaChanges(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection,
                                                       model: DynamoDBReplicasModel) async {
        guard let table = model.opsTable else {
            check("dynamodb ops replicas: Add Replica… has the table read", false, model.reading.problem ?? "not read")
            return
        }
        let form = DynamoDBReplicaForm(table: table, change: .add)
        form.region = "eu-west-1"
        form.reads = "100"
        form.indexReads["status-index"] = "40"
        guard let request = form.request else {
            check("dynamodb ops replicas: Add Replica…’s form makes a request", false, "\(form.settings)")
            return
        }
        let failure = await model.send(request, done: "Adding")
        let creating = model.replicas.first { $0.regionName == "eu-west-1" }?.status
        let added = await waitFor(5) { !model.isWatching && model.replicas.allSatisfy(\.isActive) && model.replicas.count == 2 }
        let rows = controller.dynamoDBOpsExplorerRows(under: .table(open.id, table: "orders"), connection: open)
        let replica = model.replicas.first { $0.regionName == "eu-west-1" }
        check("dynamodb ops replicas: Add Replica sends ReplicaUpdates Create with the replica’s own reads, shows it CREATING, and follows it to ACTIVE; the explorer gets a Replicas row",
              failure == nil && creating == "CREATING" && added && model.replicas.map(\.regionName) == ["us-west-2", "eu-west-1"]
                  && replica?.maxReadRequestUnitsOverride == 100 && replica?.indexes.first?.maxReadRequestUnits == 40
                  && rows.map(\.title) == ["Replicas"] && rows.first?.detail == "2 regions",
              "\(failure ?? "") \(creating ?? "") \(model.replicas.map(\.statusWords)) \(rows.map(\.detail))")
        guard let replica, let global = model.opsTable else {
            check("dynamodb ops replicas: the replica added can be changed and deleted", false,
                  "no replica in eu-west-1: \(model.replicas.map(\.regionName)) \(failure ?? "")")
            return
        }

        let ownRefusal = model.deleteRefusal("us-west-2")
        let change = DynamoDBReplicaForm(table: global, change: .change(replica))
        change.tableClass = "STANDARD_INFREQUENT_ACCESS"
        guard let changeRequest = change.request else {
            check("dynamodb ops replicas: Change Replica…’s form makes a request", false, "\(change.settings)")
            return
        }
        let changeFailure = await model.send(changeRequest, done: "Changing")
        let changed = await waitFor(5) { !model.isWatching && model.replicas.first { $0.regionName == "eu-west-1" }?.tableClass == "STANDARD_INFREQUENT_ACCESS" }
        let deleteFailure = await model.send(DynamoDBReplicaUpdatesRequest(tableName: "orders", changes: [.delete(region: "eu-west-1")]), done: "Deleting")
        let deleted = await waitFor(5) { !model.isWatching && model.shape == .regional }
        check("dynamodb ops replicas: a replica’s settings change, the connection’s own region isn’t deleted here, and deleting the last other replica leaves a table of one region",
              ownRefusal?.contains("own region") == true && changeFailure == nil && changed && deleteFailure == nil && deleted && model.replicas.isEmpty,
              "\(ownRefusal ?? "") \(changeFailure ?? "") \(changed) \(deleteFailure ?? "") \(String(describing: model.shape))")
    }

    // MARK: Kinesis

    private static func checkDynamoDBOpsKinesis(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        guard let model = controller.openDynamoDBOps(.kinesis, table: "orders", on: open) as? DynamoDBKinesisModel, let client = open.session?.client else {
            check("dynamodb ops kinesis: Kinesis Data Streams opens a tab", false)
            return
        }
        await model.read()
        let form = DynamoDBKinesisForm(taken: [])
        await form.load(client: client)
        let empty = model.destinations.isEmpty && model.changeRefusal == nil
        let arn = form.streams.first { $0.name == "orders-changes" }?.arn ?? ""
        model.send(DynamoDBEnableKinesisDestinationRequest(tableName: "orders", streamARN: arn, precision: .millisecond), done: "On")
        let active = await waitFor(5) { model.destinations.first?.status == "ACTIVE" && !model.isWatching }
        if let destination = model.destinations.first { model.setPrecision(.microsecond, of: destination) }
        let precise = await waitFor(5) { model.destinations.first?.precision == .microsecond && model.destinations.first?.status == "ACTIVE" && !model.isWatching }
        model.send(DynamoDBDisableKinesisDestinationRequest(tableName: "orders", streamARN: arn), done: "Off")
        let off = await waitFor(5) { model.destinations.first?.status == "DISABLED" && !model.isWatching }
        check("dynamodb ops kinesis: the region’s data streams are listed by name; writing changes to one is turned on, made precise to the microsecond and turned off, each followed until it settles",
              empty && form.streams.map(\.name) == ["audit-trail", "orders-changes"] && active && precise && off
                  && model.turnOffRefusal(model.destinations.first) == "It’s off.",
              "\(form.streams.map(\.name)) \(model.destinations.map(\.status)) \(model.notice?.text ?? "")")
    }

    // MARK: Read-only

    /// A read-only connection's Ops tabs read, but refuse every change before it's sent.
    private static func checkDynamoDBOpsReadOnly(_ controller: DynamoDBWindowController) async {
        guard let app = controller.workspace.app else { return }
        let saved = SampleDynamoDB.connection("Self-Test Read-Only DynamoDB Ops", readOnly: true)
        try? await app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved)
        _ = await waitFor(10) { open.session != nil && open.tables != nil }
        let insights = controller.openDynamoDBOps(.insights, table: "orders", on: open) as? DynamoDBInsightsModel
        let replicas = controller.openDynamoDBOps(.replicas, table: "orders", on: open) as? DynamoDBReplicasModel
        let kinesis = controller.openDynamoDBOps(.kinesis, table: "orders", on: open) as? DynamoDBKinesisModel
        await insights?.read()
        await replicas?.read()
        await kinesis?.read()
        let sentence = "The connection is read-only: PuggleDB changes nothing on it."
        check("dynamodb ops read-only: a read-only connection’s Contributor Insights, Global Table Replicas and Kinesis Data Streams tabs read the table and refuse every change before it’s sent",
              insights?.current != nil && insights?.changeRefusal(enable: false) == sentence && insights?.changeRefusal(enable: true) == sentence
                  && replicas?.shape == .regional && replicas?.addRefusal == sentence && kinesis?.changeRefusal == sentence,
              "\(insights?.changeRefusal(enable: false) ?? "") | \(replicas?.addRefusal ?? "") | \(kinesis?.changeRefusal ?? "")")
        controller.workspace.closeTabs { $0.model.connection === open }
        controller.workspace.disconnect(open.id)
        await app.library.delete([saved.id])
    }

    // MARK: DynamoDB local

    private static func checkDynamoDBOpsLocal() {
        let local = DynamoDBProfile(deployment: .local, endpointURL: "http://localhost:8000")
        check("dynamodb ops local: DynamoDB local has no metrics, Contributor Insights, Kinesis destinations or replicas, and says why",
              DynamoDBMetricsModel.refusal(local)?.contains("no CloudWatch") == true
                  && DynamoDBContributorInsightsReading.connectionRefusal(local) != nil && DynamoDBKinesisDestinations.connectionRefusal(local) != nil
                  && DynamoDBGlobalTables.connectionRefusal(local)?.contains("DynamoDB local") == true
                  && DynamoDBMetricsModel.refusal(DynamoDBProfile(deployment: .aws, region: "us-west-2")) == nil)
    }
}
#endif
