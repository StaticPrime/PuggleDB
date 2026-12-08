#if DEBUG
import AppKit
import PuggleDBKit

/// The Tables area's offline checks, on the made-up account (`SampleDynamoDB`, whose answers are in
/// SampleDynamoDB+Tables.swift): the Table menu's commands and the context menus; Create Table…'s form, its refusals and
/// the wait for the new table; the settings tab's reads; DynamoDB's limits refused before anything is sent (capacity
/// decreases, a second index, time to live, policies); a new index waited out through its filling; Stop Waiting; tags,
/// policies, auto scaling (a global table's across its replicas too) and the KMS key picker; deletion protection; and
/// Delete Table… with its question and its wait.
extension SelfTest {
    /// Checks the area in a DynamoDB window on the made-up account (`SampleDynamoDB`), as part of
    /// `-DBSelfTestOnly dynamodb` (SelfTest+DynamoDB.swift) when `-DBSelfTestDynamoDBAreas` names "tables" or isn't
    /// given. Check names start "dynamodb tables". The account is reset afterwards.
    static func checkDynamoDBTables(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        await checkDynamoDBTablesMenus(controller, open: open)
        await checkDynamoDBTablesCreate(controller, open: open)
        await checkDynamoDBTablesSettings(controller, open: open)
        await checkDynamoDBTablesIndexes(controller, open: open)
        await checkDynamoDBTablesSideServices(controller, open: open)
        await checkDynamoDBTablesDelete(controller, open: open)
        await checkDynamoDBTablesReadOnly(controller)
        // Leave the account and the window as the other areas expect them.
        for tab in controller.workspace.tabs where tab.model is DynamoDBTableSettingsModel { controller.workspace.removeTab(tab.id) }
        SampleDynamoDB.account.reset()
        DynamoDBTablesArea.changeLog = DynamoDBTableChangeLog()
        await open.listTables()
    }

    private typealias D = DynamoDBWindowController

    /// Every text field's words in `view` and the views inside it.
    private static func tablesTexts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { tablesTexts(in: $0) }
    }

    private static func sent(_ service: DynamoDBService, _ operation: String) -> Int {
        SampleDynamoDB.account.sent.filter { $0 == service.target(operation) }.count
    }

    /// The menu bar's Table menu and the explorer's context menus.
    private static func checkDynamoDBTablesMenus(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let id = open.id
        let workspace = controller.workspace
        workspace.treeSelection = .table(id, table: "customers")
        let enabled = [#selector(D.addCollection(_:)), #selector(D.dropCollection(_:)), #selector(D.showIndexes(_:)),
                       #selector(D.showDynamoDBTableSettings(_:)), #selector(D.createDynamoDBIndex(_:))].filter { !controller.canPerform($0) }
        check("dynamodb tables menus: with a table selected, Create Table…, Delete Table…, Indexes, Table Settings and Create Index… can run",
              enabled.isEmpty && !controller.canPerform(#selector(D.deleteDynamoDBIndex(_:))), "\(enabled)")
        MenuBuilder.follow(.dynamoDB)
        let titles = NSApp.mainMenu?.items.first { $0.title == "Table" }?.submenu?.items.filter { !$0.isHidden }.map(\.title) ?? []
        check("dynamodb tables menus: the Table menu names them in DynamoDB’s words",
              ["Create Table…", "Delete Table…", "Indexes", "Table Settings", "Create Index…", "Delete Index…"].allSatisfy(titles.contains),
              titles.joined(separator: " | "))

        func menuTitles(_ rows: [DynamoDBTreeSelection]) -> [String] {
            let menu = DynamoDBExplorerMenu(window: controller, rows: rows)
            controller.addDynamoDBTablesItems(for: rows, connection: open, to: menu)
            return menu.items.map(\.title)
        }
        await open.describe("orders")
        let connectionMenu = menuTitles([.connection(id)])
        let tableMenu = menuTitles([.table(id, table: "orders")])
        let indexMenu = menuTitles([.index(id, table: "orders", index: "status-index")])
        let localIndexMenu = menuTitles([.index(id, table: "orders", index: "by-total")])
        workspace.treeSelections = [.table(id, table: "customers"), .table(id, table: "events")]
        workspace.treeSelection = .table(id, table: "events")
        let severalMenu = menuTitles(workspace.selectedTreeRows)
        let severalTitle: String = {
            let item = NSMenuItem(title: "Drop Collection…", action: #selector(D.dropCollection(_:)), keyEquivalent: "")
            controller.updateDynamoDBTablesItem(item)
            return item.title
        }()
        check("dynamodb tables menus: a connection offers Create Table…; a table Table Settings, Create Index… and Delete Table…; a global index Delete Index…, a local one not; two tables Delete 2 Tables…",
              connectionMenu == ["Create Table…"] && tableMenu.contains("Delete Table…") && tableMenu.contains("Table Settings") && tableMenu.contains("Create Index…")
                  && indexMenu.contains("Delete Index…") && !localIndexMenu.contains("Delete Index…") && severalMenu == ["Delete 2 Tables…"]
                  && severalTitle == "Delete 2 Tables…" && controller.tablesToDelete == ["customers", "events"],
              "\(connectionMenu) \(tableMenu) \(indexMenu) \(localIndexMenu) \(severalMenu) \(severalTitle)")
        workspace.treeSelections = []
        workspace.treeSelection = .table(id, table: "customers")
    }

    /// Create Table…: the form's refusals, the request, the new table's wait in its settings tab.
    private static func checkDynamoDBTablesCreate(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let state = DynamoDBCreateTableState(connection: open)
        state.tableName = "orders"
        state.partitionName = "pugId"
        let taken = state.problems.first ?? ""
        state.tableName = "pugs"
        state.hasSortKey = true
        state.sortName = "pugId"
        let sameKeys = state.problems.first ?? ""
        state.sortName = "born"
        state.sortType = .number
        state.localIndexes = [.init(name: "by-weight", sortName: "weight", sortType: .number)]
        var index = DynamoDBCreateTableState.GlobalIndexRow()
        index.name = "by-name"
        index.partitionName = "name"
        state.globalIndexes = [index]
        state.tagRows = [.init(key: "team", value: "pugs")]
        state.keyPicker.choice = .customerManaged
        state.keyPicker.customerKey = "alias/pug-shop"
        state.billingMode = .provisioned
        state.readUnits = 0
        let noCapacity = state.problems.first ?? ""
        state.readUnits = 4
        state.writeUnits = 2
        let request = state.requestText
        check("dynamodb tables create: the form refuses a name that’s taken, a sort key that’s the partition key and capacity under 1, and shows the CreateTable request",
              taken.contains("already has a table named “orders”") && sameKeys.contains("both “pugId”") && noCapacity.contains("at least 1 read")
                  && state.problems.isEmpty && request.hasPrefix("DynamoDB_20120810.CreateTable") && request.contains("\"KMSMasterKeyId\": \"alias/pug-shop\"")
                  && request.contains("\"LocalSecondaryIndexes\""),
              "\(taken) | \(sameKeys) | \(noCapacity) | \(state.problems) | \(request.prefix(120))")

        SampleDynamoDB.account.clearSent()
        state.created = { [weak controller] table in controller?.tableCreated(table, on: open) }
        DynamoDBCreateTableSheet.present(state, over: controller.window)
        let shown = DynamoDBCreateTableState.shown === state
        await state.go()
        let closed = await waitFor(3) { DynamoDBCreateTableState.shown == nil && controller.window?.attachedSheet == nil }
        let model = controller.workspace.models(DynamoDBTableSettingsModel.self, in: open).first { $0.table == "pugs" }
        let waiting = model?.isWaiting == true
        var sawCreating = false
        let active = await waitFor(20) {
            if model?.progress?.waitingFor.contains("the table is CREATING") == true { sawCreating = true }
            return model?.isWaiting == false && model?.description?.tableStatus == "ACTIVE"
        }
        let listed = await waitFor(5) { open.tables?.contains("pugs") == true }
        let encrypted = model.flatMap { $0.settings?.encryption?.kmsKeyARN } ?? ""
        check("dynamodb tables create: Create Table sends CreateTable, opens the table’s settings tab waiting for it, shows it CREATING, then ACTIVE, and the explorer lists it",
              shown && closed && waiting && sawCreating && active && listed && sent(.dynamoDB, "CreateTable") == 1
                  && encrypted == SampleDynamoDBTablesAnswers.keyARN(SampleDynamoDBTablesAnswers.keys[1].id)
                  && model?.note?.text.contains("Done: create the table") == true
                  && controller.workspace.treeSelection == .table(open.id, table: "pugs"),
              "\(shown) \(closed) \(waiting) \(sawCreating) \(active) \(listed) \(encrypted) \(model?.note?.text ?? "") \(SampleDynamoDB.account.sent)")
        let tags = await waitFor(5) { model?.tags == [DynamoDBTag(key: "team", value: "pugs")] }
        check("dynamodb tables create: the table’s tags are read in its settings tab", tags, "\(model?.tags ?? [])")
    }

    /// The settings tab's reads, and DynamoDB's limits on capacity refused before anything is sent.
    private static func checkDynamoDBTablesSettings(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let model = DynamoDBTableCommands.openSettings("customers", connection: open, in: controller.workspace)
        await model.read()
        check("dynamodb tables settings: the tab reads the table, its time to live, tags, policy and auto scaling",
              model.description?.tableName == "customers" && model.timeToLive?.status == "DISABLED" && model.tags == [] && model.policyRead
                  && model.policy == nil && model.autoScaling == [:] && model.settings?.billingMode == .provisioned && model.tabTitle == "customers Settings",
              "\(model.loadError ?? "") \(model.sectionErrors)")

        // A fifth decrease within the hour of the fourth: refused before UpdateTable is sent.
        SampleDynamoDB.account.withState { state in
            guard var table = state.tables["customers"] else { return }
            table.description["ProvisionedThroughput"] = ["ReadCapacityUnits": 5, "WriteCapacityUnits": 5, "NumberOfDecreasesToday": 4,
                                                          "LastDecreaseDateTime": Date().timeIntervalSince1970 - 600]
            state.tables["customers"] = table
        }
        await model.read()
        guard let description = model.description else { return }
        let form = DynamoDBTableChangeState(form: .capacity, model: model, table: description)
        form.readUnits = 3
        let formProblem = form.problem ?? ""
        SampleDynamoDB.account.clearSent()
        let refusal = await model.apply(.capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 3, write: 5))))
        check("dynamodb tables settings: a fifth capacity decrease within the hour is refused before it’s sent, naming DynamoDB’s rule",
              formProblem.contains("allows one an hour") && refusal?.contains("allows one an hour") == true && sent(.dynamoDB, "UpdateTable") == 0,
              "\(formProblem) | \(refusal ?? "")")

        // An increase goes, and the tab waits for UPDATING to end.
        form.readUnits = 10
        let increaseProblem = form.problem
        await form.go()
        let waited = await waitFor(15) { !model.isWaiting && model.description?.tableStatus == "ACTIVE" }
        check("dynamodb tables settings: an increase is sent as UpdateTable, and the tab waits for the table to be ACTIVE again",
              increaseProblem == nil && form.refusal == nil && sent(.dynamoDB, "UpdateTable") == 1 && waited
                  && model.description?.provisionedThroughput?.readCapacityUnits == 10,
              "\(increaseProblem ?? "") \(form.refusal ?? "") \(SampleDynamoDB.account.sent)")

        // Stop Waiting stops the reads; DynamoDB carries on.
        _ = await model.apply(.capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 12, write: 5))))
        let wasWaiting = model.isWaiting
        model.stopWaiting()
        let readsBefore = sent(.dynamoDB, "DescribeTable")
        try? await Task.sleep(for: .milliseconds(1_500))
        check("dynamodb tables settings: Stop Waiting stops reading the table and says DynamoDB carries on",
              wasWaiting && !model.isWaiting && model.note?.text.contains("Stopped waiting") == true && sent(.dynamoDB, "DescribeTable") == readsBefore,
              "\(wasWaiting) \(model.note?.text ?? "")")
        // Let the change settle for the checks after.
        for _ in 0..<10 where model.description?.tableStatus != "ACTIVE" {
            try? await Task.sleep(for: .milliseconds(500))
            await model.read()
        }
    }

    /// A new global index: created, waited out through its set-up and filling, a second refused meanwhile, then deleted.
    private static func checkDynamoDBTablesIndexes(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let model = DynamoDBTableCommands.openSettings("orders", connection: open, in: controller.workspace, focus: .indexes)
        await model.read()
        guard let description = model.description else { return }
        let form = DynamoDBTableChangeState(form: .createIndex, model: model, table: description)
        form.indexName = "by-total-gsi"
        form.partitionName = "total"
        form.partitionType = .string
        let mismatch = form.problem ?? ""
        form.partitionType = .number
        SampleDynamoDB.account.clearSent()
        await form.go()
        var sawFilling = false
        var secondRefusal = ""
        let filling = await waitFor(10) {
            if model.progress?.waitingFor.contains(where: { $0.contains("“by-total-gsi” is filling from the table") }) == true { sawFilling = true }
            return sawFilling
        }
        if filling {
            secondRefusal = await model.apply(.createIndex(DynamoDBGlobalIndexDefinition(name: "by-gift", partitionKey: .init(attributeName: "gift", attributeType: .string))))
                ?? ""
        }
        let active = await waitFor(15) { !model.isWaiting && model.description?.globalSecondaryIndexes.allSatisfy { $0.indexStatus == "ACTIVE" } == true }
        check("dynamodb tables indexes: a key attribute’s type must match the table’s; a new index is waited out as DynamoDB sets it up and fills it, and a second one meanwhile is refused",
              mismatch.contains("“total” is a Number") && form.refusal == nil && filling && active && secondRefusal.contains("one index of a table at a time")
                  && sent(.dynamoDB, "UpdateTable") == 1 && model.description?.index(named: "by-total-gsi") != nil,
              "\(mismatch) | \(form.refusal ?? "") | \(filling) \(active) | \(secondRefusal)")

        let deleted = await model.apply(.deleteIndex("by-total-gsi"))
        let gone = await waitFor(15) { !model.isWaiting && model.description?.index(named: "by-total-gsi") == nil }
        let local = await model.apply(.deleteIndex("by-total"))
        check("dynamodb tables indexes: a global index is deleted and waited out until it’s gone; a local one can’t be",
              deleted == nil && gone && local?.contains("local secondary index") == true, "\(deleted ?? "") \(gone) \(local ?? "")")
    }

    /// Time to live, tags, policies, auto scaling and the KMS key picker.
    private static func checkDynamoDBTablesSideServices(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let model = DynamoDBTableCommands.openSettings("customers", connection: open, in: controller.workspace)
        await model.read()
        SampleDynamoDB.account.clearSent()
        let on = await model.setTimeToLive(enabled: true, attribute: "expiresAt")
        let turning = model.timeToLive?.status
        let again = await model.setTimeToLive(enabled: false, attribute: "expiresAt")
        check("dynamodb tables ttl: time to live turns on (ENABLING), and another change within the hour is refused before it’s sent",
              on == nil && turning == "ENABLING" && again?.contains("still turning time to live on") == true && sent(.dynamoDB, "UpdateTimeToLive") == 1,
              "\(on ?? "") \(turning ?? "") \(again ?? "")")
        await model.read()
        let later = await model.setTimeToLive(enabled: false, attribute: "expiresAt")
        check("dynamodb tables ttl: once ENABLED, turning it off within the hour is refused naming DynamoDB’s hourly limit",
              model.timeToLive?.status == "ENABLED" && later?.contains("one time to live change to a table an hour") == true, later ?? "")

        let tagged = await model.saveTags([DynamoDBTag(key: "team", value: "shop"), DynamoDBTag(key: "env", value: "test")])
        let retagged = await model.saveTags([DynamoDBTag(key: "team", value: "pugs")])
        let badTag = await model.saveTags([DynamoDBTag(key: "aws:owner", value: "x")])
        check("dynamodb tables tags: tags are added, changed and taken away; AWS’s own prefix is refused",
              tagged == nil && retagged == nil && model.tags == [DynamoDBTag(key: "team", value: "pugs")] && badTag?.contains("aws:") == true
                  && sent(.dynamoDB, "UntagResource") == 1,
              "\(tagged ?? "") \(retagged ?? "") \(badTag ?? "") \(model.tags ?? [])")

        guard let table = model.description else { return }
        let policy = DynamoDBTableChangeState.policyTemplate(table)
        let saved = await model.savePolicy(policy)
        let tooSoon = await model.savePolicy(policy)
        check("dynamodb tables policy: a policy is saved as the first revision (NO_POLICY), and another change within 15 seconds is refused before it’s sent",
              saved == nil && model.policy?.revisionID.isEmpty == false && tooSoon?.contains("15 seconds") == true && sent(.dynamoDB, "PutResourcePolicy") == 1,
              "\(saved ?? "") \(tooSoon ?? "")")

        let target = DynamoDBScalingTarget(table: "customers", isRead: true)
        let scaled = await model.setAutoScaling(DynamoDBAutoScalingSetting(minimum: 5, maximum: 50, targetUtilization: 70), for: target)
        let setting = model.autoScaling?[target]
        let unscaled = await model.setAutoScaling(nil, for: target)
        check("dynamodb tables auto scaling: auto scaling registers the target and puts a target tracking policy, then deregisters it",
              scaled == nil && setting?.minimum == 5 && setting?.maximum == 50 && setting?.policyName == "DynamoDBReadCapacityUtilization:table/customers"
                  && unscaled == nil && model.autoScaling?[target] == nil
                  && sent(.applicationAutoScaling, "RegisterScalableTarget") == 1 && sent(.applicationAutoScaling, "DeregisterScalableTarget") == 1,
              "\(scaled ?? "") \(unscaled ?? "") \(String(describing: setting))")

        await checkDynamoDBTablesReplicaScaling(model)

        let picker = DynamoDBKeyPickerState(canList: true)
        picker.choice = .customerManaged
        picker.load(open)
        let listed = await waitFor(5) { picker.choices != nil }
        let described = SampleDynamoDB.account.withState { $0.areaState["tables.kms.awsAliasDescribed"] }
        check("dynamodb tables kms: the key picker lists the enabled customer key by its alias, knows the AWS managed key, and never describes an AWS alias",
              listed && picker.choices?.customerKeys.map(\.displayName) == ["pug-shop"]
                  && picker.choices?.awsManagedKeyARN == SampleDynamoDBTablesAnswers.keyARN(SampleDynamoDBTablesAnswers.keys[0].id)
                  && picker.customerKey == SampleDynamoDBTablesAnswers.keyARN(SampleDynamoDBTablesAnswers.keys[1].id) && described == nil,
              "\(String(describing: picker.choices)) \(described ?? "")")

        guard let current = model.description else { return }
        SampleDynamoDB.account.clearSent()
        let encryption = DynamoDBTableChangeState(form: .encryption, model: model, table: current)
        encryption.keyPicker.choice = .awsManaged
        let encryptionProblem = encryption.problem
        await encryption.go()
        // The tab reads the table's settings again once the wait is over, AWS KMS's word on the key among them.
        let waited = await waitFor(15) { !model.isWaiting && model.keyManager == "AWS" }
        check("dynamodb tables kms: the key changes to the AWS managed key, which the tab then names",
              encryptionProblem == nil && encryption.refusal == nil && waited && sent(.dynamoDB, "UpdateTable") == 1 && model.keyManager == "AWS"
                  && model.settings?.encryption?.kmsKeyARN != nil,
              "\(encryptionProblem ?? "") \(encryption.refusal ?? "") \(model.keyManager ?? "") \(String(describing: model.settings?.encryption)) "
                  + "\(model.sectionErrors) \(SampleDynamoDB.account.sent)")
    }

    /// A global table's auto scaling across its replicas: writes the same in every region, reads in one.
    private static func checkDynamoDBTablesReplicaScaling(_ model: DynamoDBTableSettingsModel) async {
        SampleDynamoDB.account.withState { state in
            state.tables["customers"]?.description["Replicas"] = [["RegionName": SampleDynamoDB.region, "ReplicaStatus": "ACTIVE"],
                                                                   ["RegionName": "eu-west-1", "ReplicaStatus": "ACTIVE"]]
        }
        await model.read()
        let read = model.replicaAutoScaling?.replicas.map(\.region) == [SampleDynamoDB.region, "eu-west-1"] && model.replicaAutoScaling?.write == nil

        SampleDynamoDB.account.clearSent()
        guard let table = model.description else { return }
        let writes = DynamoDBTableChangeState(form: .replicaAutoScaling(DynamoDBReplicaScalingSide()), model: model, table: table)
        writes.scalingMinimum = 5
        writes.scalingMaximum = 30
        writes.scalingTarget = 60
        let writesRequest = writes.requestText
        await writes.go()
        let reads = DynamoDBTableChangeState(form: .replicaAutoScaling(DynamoDBReplicaScalingSide(region: "eu-west-1")), model: model, table: table)
        reads.scalingMinimum = 2
        reads.scalingMaximum = 0
        let badRange = reads.problem ?? ""
        reads.scalingMaximum = 12
        await reads.go()
        let scaling = model.replicaAutoScaling
        check("dynamodb tables replica auto scaling: a global table’s writes are set once for every region and one replica’s reads in its own, with UpdateTableReplicaAutoScaling",
              read && writesRequest.hasPrefix("DynamoDB_20120810.UpdateTableReplicaAutoScaling") && writesRequest.contains("ProvisionedWriteCapacityAutoScalingUpdate")
                  && writes.refusal == nil && reads.refusal == nil && badRange.contains("at least the minimum")
                  && scaling?.replicas.allSatisfy({ $0.write?.maximum == 30 && $0.write?.targetUtilization == 60 }) == true
                  && scaling?.replica(in: "eu-west-1")?.read?.maximum == 12 && scaling?.replica(in: SampleDynamoDB.region)?.read == nil
                  && model.autoScaling?[DynamoDBScalingTarget(table: "customers", isRead: false)]?.maximum == 30
                  && sent(.dynamoDB, "UpdateTableReplicaAutoScaling") == 2,
              "\(read) \(writes.refusal ?? "") \(reads.refusal ?? "") \(badRange) \(String(describing: scaling))")

        let off = DynamoDBTableChangeState(form: .replicaAutoScaling(DynamoDBReplicaScalingSide()), model: model, table: table)
        off.scalingOn = false
        let offRequest = off.requestText
        await off.go()
        check("dynamodb tables replica auto scaling: turning writes off sends AutoScalingDisabled and takes them off in every region",
              offRequest.contains("\"AutoScalingDisabled\": true") && off.refusal == nil && model.replicaAutoScaling?.replicas.allSatisfy({ $0.write == nil }) == true
                  && model.replicaAutoScaling?.replica(in: "eu-west-1")?.read != nil,
              "\(off.refusal ?? "") \(offRequest)")
        SampleDynamoDB.account.withState { state in state.tables["customers"]?.description["Replicas"] = nil }
        await model.read()
    }

    /// Deletion protection, Delete Table…'s question, and the delete's wait.
    private static func checkDynamoDBTablesDelete(_ controller: DynamoDBWindowController, open: DynamoDBOpenConnection) async {
        let protected = await DynamoDBTableCommands.deleteRefusals(["products"], connection: open)
        check("dynamodb tables delete: a table with deletion protection on is refused before DeleteTable is sent",
              protected.first?.contains("Deletion protection is on for “products”") == true, "\(protected)")

        // Delete Table… asks first; Cancel deletes nothing.
        guard let window = controller.window else { return }
        controller.workspace.treeSelection = .table(open.id, table: "pugs")
        SampleDynamoDB.account.clearSent()
        controller.dropCollection(nil)
        var question = ""
        if await waitFor(5, { window.attachedSheet != nil }), let sheet = window.attachedSheet {
            question = tablesTexts(in: sheet.contentView).joined(separator: " ")
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            _ = await waitFor(2) { window.attachedSheet == nil }
        }
        try? await Task.sleep(for: .milliseconds(200))
        check("dynamodb tables delete: Delete Table… asks first, saying it can’t be undone; Cancel deletes nothing",
              question.contains("Delete the table “pugs”?") && question.contains("can’t be undone") && sent(.dynamoDB, "DeleteTable") == 0, question)

        // Confirmed: deleted, its tabs closed, waited out until it's gone.
        let settings = DynamoDBTableCommands.openSettings("pugs", connection: open, in: controller.workspace)
        await controller.deleteTables(["pugs"], on: open, confirmed: true)
        let shown = DynamoDBDeleteTablesState.shown != nil
        let gone = await waitFor(20) { DynamoDBDeleteTablesState.shown == nil && open.tables?.contains("pugs") == false }
        check("dynamodb tables delete: a confirmed delete sends DeleteTable, closes the table’s tabs, waits until the table is gone and the explorer drops it",
              shown && gone && sent(.dynamoDB, "DeleteTable") == 1 && controller.workspace.tab(of: settings) == nil
                  && SampleDynamoDB.account.withState({ $0.tables["pugs"] }) == nil,
              "\(shown) \(gone) \(SampleDynamoDB.account.sent)")

        // Deletion protection turned off once the table is ACTIVE, whatever earlier checks left it doing. One describe
        // then has to give the connection the table as it is now, even when the explorer is reading it already (the
        // delete above lists the tables again) and that read began before the change.
        let products = DynamoDBTableCommands.openSettings("products", connection: open, in: controller.workspace)
        for _ in 0..<75 {
            await products.read()
            if !products.isWaiting, products.description?.tableStatus == "ACTIVE" { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        let off = await products.apply(.deletionProtection(false))
        let settled = await waitFor(15) {
            !products.isWaiting && products.description?.tableStatus == "ACTIVE" && products.description?.deletionProtectionEnabled == false
        }
        await open.describe("products")
        let known = open.descriptions["products"]
        let allowed = await DynamoDBTableCommands.deleteRefusals(["products"], connection: open)
        check("dynamodb tables delete: with deletion protection turned off, the table may be deleted",
              off == nil && settled && known?.tableStatus == "ACTIVE" && known?.deletionProtectionEnabled == false && allowed.isEmpty,
              "\(off ?? "") settled \(settled); the connection has \(known?.tableStatus ?? "nothing"), protection \(known?.deletionProtectionEnabled == true ? "on" : "off") \(allowed)")
    }

    /// A read-only connection: nothing that changes a table can run.
    private static func checkDynamoDBTablesReadOnly(_ controller: DynamoDBWindowController) async {
        let saved = SampleDynamoDB.connection("Self-Test DynamoDB Read-Only", readOnly: true)
        try? await controller.app.library.save(saved, secrets: SampleDynamoDB.secrets)
        let open = controller.workspace.connect(saved, using: SampleDynamoDB.connector)
        if await waitFor(10, { open.tables != nil }) {
            controller.workspace.treeSelection = .table(open.id, table: "orders")
            let menu = DynamoDBExplorerMenu(window: controller, rows: [.table(open.id, table: "orders")])
            controller.addDynamoDBTablesItems(for: [.table(open.id, table: "orders")], connection: open, to: menu)
            check("dynamodb tables read-only: a read-only connection can’t create or delete tables or indexes, but shows their settings",
                  !controller.canPerform(#selector(D.addCollection(_:))) && !controller.canPerform(#selector(D.dropCollection(_:)))
                      && !controller.canPerform(#selector(D.createDynamoDBIndex(_:))) && controller.canPerform(#selector(D.showDynamoDBTableSettings(_:)))
                      && menu.items.map(\.title) == ["Table Settings"] && !DynamoDBCreateTableState(connection: open).problems.isEmpty,
                  menu.items.map(\.title).joined(separator: " | "))
        } else {
            check("dynamodb tables read-only: the read-only connection lists its tables", false, "\(open.state)")
        }
        controller.workspace.disconnect(saved.id)
        await controller.app.library.delete([saved.id])
    }
}
#endif
