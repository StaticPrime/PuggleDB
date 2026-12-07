#if DEBUG
import AppKit
import PuggleDBKit

/// The Snowflake operations tools' checks, against the made-up account (`SampleSnowflake`): the menu bar's and the
/// explorer's commands; Warehouses (read with SHOW WAREHOUSES only) and each warehouse change's review, with what it
/// costs in credits; Query History, read only when asked or while the session's warehouse runs, its filters, a query
/// in a new console, its ID and its profile; Running Queries, which holds still rather than start a warehouse, and
/// Cancel Query…; Time Travel's dropped objects, UNDROP with the name in use, a clone as it was, a table as it was and
/// its retention; and a session without a warehouse and a read-only connection. Check names start "snowflake ops".
extension SelfTest {
    typealias SnowflakeOpsController = SnowflakeWindowController

    static func checkSnowflakeOps(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let saved = SampleSnowflake.connection("Self-Test Snowflake Ops")
        let bare = SampleSnowflake.connection("Self-Test Snowflake Ops Without a Warehouse", warehouse: "")
        let readOnly = SampleSnowflake.connection("Self-Test Snowflake Ops Read-Only", readOnly: true)
        for connection in [saved, bare, readOnly] { try? await app.library.save(connection, secrets: ConnectionSecrets(password: "pw")) }
        SampleSnowflake.recorder.clear()
        let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SnowflakeWindowController
        if let controller, let nsWindow = controller.window, let open = controller.workspace.connection(saved.id) {
            let connected = await waitFor(15) { open.snowflakeSession != nil && open.explorerRoots != nil }
            check("snowflake ops: the operations tools' Snowflake connection signs in", connected, "\(open.state)")
            if connected {
                checkSnowflakeOpsMenuBar(controller)
                await checkSnowflakeOpsExplorer(controller, open: open)
                await checkSnowflakeWarehousesTab(controller, open: open)
                await checkSnowflakeWarehouseForms(controller, open: open)
                await checkSnowflakeQueryHistoryTab(controller, open: open)
                await checkSnowflakeRunningQueriesTab(controller, open: open)
                await checkSnowflakeTimeTravelTab(controller, open: open)
                await checkSnowflakeTimeTravelForms(controller, open: open)
                await checkSnowflakeOpsLimits(controller, bare: bare, readOnly: readOnly)
            }
            for id in [saved.id, bare.id, readOnly.id] { controller.workspace.disconnect(id) }
            nsWindow.close()
        } else {
            check("snowflake ops: a Snowflake connection opens in a Snowflake window", false, "\(app.windows.map(\.kind))")
        }
        await app.library.delete([saved.id, bare.id, readOnly.id])
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }

    // MARK: Helpers

    private static func opsNodes(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// The explorer's rows the checks use: the Databases and Warehouses folders, SHOP, PUBLIC, INFORMATION_SCHEMA, the
    /// tables and views, and the warehouses.
    private static func opsTree(_ open: RelationalOpenConnection) async -> [String: RelationalExplorerNode] {
        var found: [String: RelationalExplorerNode] = [:]
        let roots = open.explorerRoots ?? []
        found["Databases"] = roots.first { $0.title == "Databases" }
        found["Warehouses"] = roots.first { $0.title == "Warehouses" }
        let shop = await opsNodes(found["Databases"], in: open).first { $0.title == "SHOP" }
        found["SHOP"] = shop
        let schemas = await opsNodes(shop, in: open)
        found["PUBLIC"] = schemas.first { $0.title == "PUBLIC" }
        found["INFORMATION_SCHEMA"] = schemas.first { $0.title == "INFORMATION_SCHEMA" }
        let folders = await opsNodes(found["PUBLIC"], in: open)
        for node in await opsNodes(folders.first { $0.title == "Tables" }, in: open) + opsNodes(folders.first { $0.title == "Views" }, in: open) {
            found[node.title] = node
        }
        for node in await opsNodes(found["Warehouses"], in: open) { found[node.title] = node }
        return found
    }

    /// The review sheet showing now, once it shows.
    private static func opsReview(titled title: String) async -> RelationalChangeState? {
        _ = await waitFor(10) { RelationalChangeState.shown?.title == title }
        guard let review = RelationalChangeState.shown, review.title == title else { return nil }
        return review
    }

    /// The form sheet showing now with a form of `type`, once it shows.
    private static func opsForm<Form: AnyObject>(_ type: Form.Type) async -> (flow: RelationalFormFlow, form: Form)? {
        _ = await waitFor(10) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    private static func opsCloseSheets(_ window: NSWindow?) async {
        if let review = RelationalChangeState.shown { review.close() }
        if let flow = RelationalFormFlow.shown { flow.close() }
        while let window, let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor { window?.attachedSheet == nil }
    }

    private static func opsSent(since start: Int) -> [String] {
        Array(SampleSnowflake.recorder.sentSQL.dropFirst(start))
    }

    // MARK: Menus

    private static func checkSnowflakeOpsMenuBar(_ controller: SnowflakeWindowController) {
        typealias F = SnowflakeOpsController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.snowflake)
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func holder(_ action: Selector) -> String? { menuItem(action)?.menu?.title }
        let named: [(Selector, String, String)] = [
            (#selector(F.showSnowflakeWarehouses(_:)), "Warehouses", "Connection"), (#selector(F.resumeSnowflakeWarehouse(_:)), "Resume Warehouse", "Warehouse"),
            (#selector(F.suspendSnowflakeWarehouse(_:)), "Suspend Warehouse", "Warehouse"), (#selector(F.resizeSnowflakeWarehouse(_:)), "Resize Warehouse…", "Warehouse"),
            (#selector(F.changeSnowflakeWarehouse(_:)), "Change Warehouse…", "Warehouse"),
            (#selector(F.abortSnowflakeWarehouseQueries(_:)), "Abort All Queries…", "Warehouse"), (#selector(F.newSnowflakeWarehouse(_:)), "New Warehouse…", "Warehouse"),
            (#selector(F.dropSnowflakeWarehouse(_:)), "Drop Warehouse…", "Warehouse"), (#selector(F.showSnowflakeQueryHistory(_:)), "Query History", "Connection"),
            (#selector(F.showSnowflakeRunningQueries(_:)), "Running Queries", "Connection"), (#selector(F.showSnowflakeTimeTravel(_:)), "Time Travel", "Connection"),
            (#selector(F.cloneSnowflakeObject(_:)), "Clone…", "Table"), (#selector(F.querySnowflakeTableAsOf(_:)), "Query As Of…", "Table"),
            (#selector(F.showSnowflakeRetention(_:)), "Data Retention…", "Table"), (#selector(F.openSnowflakeQueryText(_:)), "Open Query in New Console", "Tools"),
            (#selector(F.showSnowflakeQueryPlan(_:)), "Show Query Profile", "Tools"), (#selector(F.copySnowflakeQueryID(_:)), "Copy Query ID", "Tools"),
            (#selector(F.cancelSnowflakeRunningQuery(_:)), "Cancel Query…", "Tools"), (#selector(F.undropSnowflakeObject(_:)), "Restore Dropped Object…", "Tools"),
        ]
        let wrong = named.filter { menuItem($0.0)?.title != $0.1 || menuItem($0.0)?.isHidden != false || holder($0.0) != $0.2 }
            .map { "\($0.1) in \(holder($0.0) ?? "nothing")" }
        check("snowflake ops: the menu bar has Warehouses, Warehouse ▸, Query History, Running Queries and Time Travel in Connection, Clone…, Query As Of… "
                  + "and Data Retention… in Table, and the query and restore commands in Tools", wrong.isEmpty, wrong.joined(separator: ", "))
        let warehouseMenu = menuItem(#selector(F.resumeSnowflakeWarehouse(_:)))?.menu
        let warehouseItem = all.first { $0.submenu != nil && $0.submenu === warehouseMenu }
        let shownBefore = warehouseItem?.isHidden == false
        MenuBuilder.follow(.mongoDB)
        check("snowflake ops: …which leave the menu bar in other kinds' windows, Warehouse ▸ with them",
              shownBefore && warehouseItem?.isHidden == true && named.allSatisfy { menuItem($0.0)?.isHidden == true })
        MenuBuilder.follow(.snowflake)
    }

    private static func checkSnowflakeOpsExplorer(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        typealias F = SnowflakeOpsController
        let tree = await opsTree(open)
        func menu(_ name: String) -> RelationalExplorerMenu? {
            guard let node = tree[name] else { return nil }
            let menu = RelationalExplorerMenu(window: controller)
            controller.addExplorerItems(for: .node(open.id, node), connection: open, to: menu)
            return menu
        }
        let compute = menu("COMPUTE_WH"), reporting = menu("REPORTING_WH")
        let warehouseCommands: [Selector] = [#selector(F.resizeSnowflakeWarehouse(_:)), #selector(F.changeSnowflakeWarehouse(_:)),
                                             #selector(F.abortSnowflakeWarehouseQueries(_:)), #selector(F.dropSnowflakeWarehouse(_:)),
                                             #selector(F.showSnowflakeQueryHistory(_:))]
        check("snowflake ops: a warehouse's context menu has Resume while it's suspended and Suspend while it runs, with Resize…, Change…, Abort All "
                  + "Queries…, Drop Warehouse… and Show Query History",
              compute?.contains(#selector(F.resumeSnowflakeWarehouse(_:))) == true && compute?.contains(#selector(F.suspendSnowflakeWarehouse(_:))) == false
                  && reporting?.contains(#selector(F.suspendSnowflakeWarehouse(_:))) == true
                  && reporting?.contains(#selector(F.resumeSnowflakeWarehouse(_:))) == false
                  && warehouseCommands.allSatisfy { compute?.contains($0) == true && reporting?.contains($0) == true }
                  && menu("Warehouses")?.contains(#selector(F.newSnowflakeWarehouse(_:))) == true,
              (compute?.items.map(\.title) ?? []).joined(separator: ", "))
        let timeTravel: [Selector] = [#selector(F.cloneSnowflakeObject(_:)), #selector(F.showSnowflakeRetention(_:))]
        let shop = menu("SHOP"), schema = menu("PUBLIC"), table = menu("CUSTOMERS")
        check("snowflake ops: databases, schemas and tables offer Clone… and Data Retention…, databases and schemas Show Dropped Objects, tables Query As "
                  + "Of…, and Databases Show Dropped Databases; INFORMATION_SCHEMA and views offer none",
              [shop, schema, table].allSatisfy { menu in timeTravel.allSatisfy { menu?.contains($0) == true } }
                  && shop?.contains(#selector(F.showSnowflakeTimeTravel(_:))) == true && schema?.contains(#selector(F.showSnowflakeTimeTravel(_:))) == true
                  && table?.contains(#selector(F.querySnowflakeTableAsOf(_:))) == true && table?.contains(#selector(F.showSnowflakeTimeTravel(_:))) == false
                  && menu("Databases")?.contains(#selector(F.showSnowflakeTimeTravel(_:))) == true
                  && menu("INFORMATION_SCHEMA")?.contains(#selector(F.cloneSnowflakeObject(_:))) == false
                  && menu("OPEN_ORDERS")?.contains(#selector(F.cloneSnowflakeObject(_:))) == false,
              (table?.items.map(\.title) ?? []).joined(separator: ", "))
    }

    // MARK: Warehouses

    private static func checkSnowflakeWarehousesTab(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        let start = SampleSnowflake.recorder.sentSQL.count
        controller.showSnowflakeWarehouses(nil)
        guard let model = workspace.selectedTab?.model as? SnowflakeWarehousesModel else {
            check("snowflake ops: Connection ▸ Warehouses opens the Warehouses tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        _ = await waitFor(10) { model.warehouses.count == 2 && !model.sessionWarehouse.isEmpty }
        let compute = model.warehouses.first { $0.name == "COMPUTE_WH" }, reporting = model.warehouses.first { $0.name == "REPORTING_WH" }
        check("snowflake ops: Warehouses lists each warehouse's state, size, statements running, clusters, auto-suspend, scaling, monitor and comment, "
                  + "marking the sessions' warehouse",
              compute?.state == .suspended && compute?.size == .xSmall && compute?.autoSuspendText == "1 min" && compute?.comment == "Everyday queries"
                  && reporting?.state == .started && reporting?.running == 1 && reporting?.clustersText == "1–2" && reporting?.scalingPolicy == "ECONOMY"
                  && reporting?.resourceMonitor == "MONTHLY_LIMIT" && compute?.resourceMonitor == nil && model.sessionWarehouse == "COMPUTE_WH"
                  && model.tabTitle == "Warehouses" && model.polling.interval == 10,
              "\(model.warehouses.map { "\($0.name) \($0.state.title) \($0.sizeText) \($0.clustersText)" }) \(model.reading.problem ?? "")")
        let sent = opsSent(since: start)
        check("snowflake ops: …reading SHOW WAREHOUSES only, so it never wakes a warehouse", !sent.isEmpty && sent.allSatisfy { $0.hasPrefix("SHOW ") },
              sent.joined(separator: " | "))

        // Resume, from the tab: the review says what it costs; running it reads the list (and the explorer's) again.
        model.selection = ["COMPUTE_WH"]
        let refusals = (model.resumeRefusal, model.suspendRefusal)
        let before = SampleSnowflake.recorder.sentSQL.count
        controller.resumeSnowflakeWarehouse(nil)
        if let review = await opsReview(titled: "Resume Warehouse") {
            check("snowflake ops: Resume Warehouse shows ALTER WAREHOUSE … RESUME IF SUSPENDED, saying plainly that it uses credits and how many",
                  review.change.statements == ["ALTER WAREHOUSE COMPUTE_WH RESUME IF SUSPENDED"] && !review.isDestructive
                      && review.warning?.hasPrefix("Uses credits: COMPUTE_WH starts, and uses 1 credit an hour (X-Small) while it runs") == true
                      && refusals.0 == nil && refusals.1 != nil,
                  review.change.statements.joined(separator: "; ") + " / " + (review.warning ?? "no warning"))
            let ran = await review.run()
            let reread = await waitFor(10) { opsSent(since: before).dropFirst().contains { $0.hasPrefix("SHOW WAREHOUSES") } }
            check("snowflake ops: …runs it, then reads the warehouses again", ran && reread, (review.problem ?? "") + " " + opsSent(since: before).joined(separator: " | "))
        } else {
            check("snowflake ops: Resume Warehouse shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await opsCloseSheets(controller.window)

        // Suspend and Abort All Queries on the running one; Drop asks for its name.
        guard let reportingWarehouse = reporting, let computeWarehouse = compute else { return }
        model.perform(.suspend, on: reportingWarehouse)
        let suspend = await opsReview(titled: "Suspend Warehouse")
        check("snowflake ops: Suspend Warehouse shows ALTER WAREHOUSE … SUSPEND, uses no credits, and says auto-resume starts it again",
              suspend?.change.statements == ["ALTER WAREHOUSE REPORTING_WH SUSPEND"] && suspend?.warning == nil
                  && suspend?.notes.contains { $0.contains("Auto-resume is on") } == true, suspend?.notes.joined(separator: " ") ?? "none")
        await opsCloseSheets(controller.window)
        model.perform(.abortAllQueries, on: reportingWarehouse)
        let abort = await opsReview(titled: "Abort All Queries")
        check("snowflake ops: Abort All Queries… is a destructive review of ABORT ALL QUERIES, counting what was running",
              abort?.change.statements == ["ALTER WAREHOUSE REPORTING_WH ABORT ALL QUERIES"] && abort?.isDestructive == true
                  && abort?.notes.first == "1 statement was running or queued on it when the list was read.", abort?.notes.first ?? "none")
        await opsCloseSheets(controller.window)
        model.perform(.drop, on: computeWarehouse)
        if let drop = await opsReview(titled: "Drop Warehouse") {
            let waits = !drop.canRun
            drop.typedName = "COMPUTE_WH"
            check("snowflake ops: Drop Warehouse… shows DROP WAREHOUSE and runs only once the warehouse's name is typed",
                  drop.change.statements == ["DROP WAREHOUSE COMPUTE_WH"] && drop.isDestructive && drop.confirmName == "COMPUTE_WH" && waits && drop.canRun)
        } else {
            check("snowflake ops: Drop Warehouse… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await opsCloseSheets(controller.window)
    }

    private static func checkSnowflakeWarehouseForms(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        guard let model = controller.workspace.tab(SnowflakeWarehousesModel.identity, in: open)?.model as? SnowflakeWarehousesModel,
              let compute = model.warehouses.first(where: { $0.name == "COMPUTE_WH" }),
              let reporting = model.warehouses.first(where: { $0.name == "REPORTING_WH" }) else {
            check("snowflake ops: the warehouse forms have the Warehouses tab's warehouses", false)
            return
        }

        // Resize: a bigger size while it runs uses more credits, said in the review.
        model.perform(.resize, on: reporting)
        if let (flow, form) = await opsForm(SnowflakeWarehouseResizeForm.self) {
            let unchanged = form.problem
            form.size = .large
            form.waits = true
            flow.showReview()
            check("snowflake ops: Resize… goes to another size (waiting for it if asked), and its review says the bigger size uses more credits",
                  unchanged != nil && flow.review?.change.statements == ["ALTER WAREHOUSE REPORTING_WH SET WAREHOUSE_SIZE = LARGE WAIT_FOR_COMPLETION = TRUE"]
                      && flow.review?.warning?.hasPrefix("Uses more credits: from now on REPORTING_WH uses 8 credits an hour (Large)") == true,
                  (flow.review?.change.statements.joined(separator: "; ") ?? "no review") + " / " + (flow.review?.warning ?? ""))
        } else {
            check("snowflake ops: Resize… shows its form", false)
        }
        await opsCloseSheets(controller.window)

        // Change: the timeouts are read first; only what changed is written, an own timeout taken away with UNSET.
        let before = SampleSnowflake.recorder.sentSQL.count
        model.perform(.change, on: compute)
        if let (flow, form) = await opsForm(SnowflakeWarehouseForm.self) {
            let read = form.hasStatementTimeout && form.statementTimeout == "3600" && !form.hasQueuedTimeout && form.problem == "Nothing has changed yet."
                && opsSent(since: before).contains("SHOW PARAMETERS IN WAREHOUSE COMPUTE_WH")
            form.autoSuspend = "300"
            form.comment = "Nightly loads"
            form.hasStatementTimeout = false
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("snowflake ops: Change… reads the warehouse's own timeouts, then writes only what changed: SET what's given, UNSET what's taken away",
                  read && statements == ["ALTER WAREHOUSE COMPUTE_WH SET AUTO_SUSPEND = 300\n  COMMENT = 'Nightly loads'",
                                         "ALTER WAREHOUSE COMPUTE_WH UNSET STATEMENT_TIMEOUT_IN_SECONDS"],
                  statements.joined(separator: "; ") + " / " + (form.problem ?? ""))
            let ran = await flow.review?.run() ?? false
            let sent = opsSent(since: before)
            check("snowflake ops: …and runs each statement on its own", ran && sent.contains(statements.first ?? "-") && sent.contains(statements.last ?? "-"),
                  flow.review?.problem ?? "")
        } else {
            check("snowflake ops: Change… shows its form", false)
        }
        await opsCloseSheets(controller.window)

        // New Warehouse…: made running when asked, which uses credits at once.
        controller.workspace.treeSelection = .connection(open.id)
        controller.newSnowflakeWarehouse(nil)
        if let (flow, form) = await opsForm(SnowflakeWarehouseForm.self), form.isNew {
            let unnamed = form.problem
            form.name = "LOAD_WH"
            form.size = .medium
            form.initiallySuspended = false
            flow.showReview()
            let sql = flow.review?.change.statements.first ?? ""
            check("snowflake ops: New Warehouse… writes CREATE WAREHOUSE with every setting, and says a warehouse made running uses credits at once",
                  unnamed == "Type a name for the warehouse." && sql.hasPrefix("CREATE WAREHOUSE LOAD_WH\n  WAREHOUSE_TYPE = STANDARD\n  WAREHOUSE_SIZE = MEDIUM")
                      && sql.contains("INITIALLY_SUSPENDED = FALSE") && flow.review?.warning?.hasPrefix("Uses credits: LOAD_WH starts as soon as it's made") == true,
                  sql + " / " + (flow.review?.warning ?? ""))
        } else {
            check("snowflake ops: New Warehouse… shows its form", false)
        }
        await opsCloseSheets(controller.window)
    }

    // MARK: Queries

    private static func checkSnowflakeQueryHistoryTab(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        typealias F = SnowflakeOpsController
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        let start = SampleSnowflake.recorder.sentSQL.count
        controller.showSnowflakeQueryHistory(nil)
        guard let tab = workspace.selectedTab, let model = tab.model as? SnowflakeQueryHistoryModel else {
            check("snowflake ops: Connection ▸ Query History opens the Query History tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let waits = await waitFor(10) { model.waiting != nil }
        check("snowflake ops: Query History doesn't read as it opens while the session's warehouse is suspended: it says the warehouse would start",
              waits && model.records.isEmpty && model.waiting?.contains("COMPUTE_WH, which is suspended now") == true
                  && !opsSent(since: start).contains { $0.contains("QUERY_HISTORY") },
              (model.waiting ?? model.reading.problem ?? "nothing") + " / " + opsSent(since: start).joined(separator: " | "))

        model.refresh()
        let read = await waitFor(10) { model.records.count == 3 }
        let sql = opsSent(since: start).last { $0.contains("QUERY_HISTORY") } ?? ""
        check("snowflake ops: Show History reads the account's history through a database's INFORMATION_SCHEMA, newest first",
              read && sql.contains("FROM TABLE(SHOP.INFORMATION_SCHEMA.QUERY_HISTORY(END_TIME_RANGE_START => DATEADD('HOUR', -24, CURRENT_TIMESTAMP()), "
                  + "RESULT_LIMIT => 100))") && sql.contains("ORDER BY START_TIME DESC") && model.waiting == nil && model.lastRead?.warehouse == "COMPUTE_WH",
              sql + " " + (model.reading.problem ?? ""))

        model.warehouse = "REPORTING_WH"
        model.status = .failed
        model.refresh()
        let filtered = await waitFor(10) { model.records.count == 1 }
        let filteredSQL = opsSent(since: start).last { $0.contains("QUERY_HISTORY") } ?? ""
        let failed = model.records.first
        check("snowflake ops: its filters read one warehouse's history (QUERY_HISTORY_BY_WAREHOUSE) and only the failed queries, with why they failed",
              filtered && filteredSQL.contains("QUERY_HISTORY_BY_WAREHOUSE(WAREHOUSE_NAME => 'REPORTING_WH'")
                  && filteredSQL.contains("UPPER(EXECUTION_STATUS) IN ('FAILED_WITH_ERROR', 'FAILED_WITH_INCIDENT')")
                  && failed?.hasFailed == true && failed?.errorMessage.contains("ORDRES") == true, filteredSQL)

        guard let failed else { return }
        model.selection = [failed.queryID]
        let pasteboard = NSPasteboard.general
        let canCopy = controller.canPerformSnowflakeOpsCommand(#selector(F.copySnowflakeQueryID(_:))) == true
        let cannotCancel = controller.canPerformSnowflakeOpsCommand(#selector(F.cancelSnowflakeRunningQuery(_:))) == false
        controller.copySnowflakeQueryID(nil)
        let copied = pasteboard.string(forType: .string) == failed.queryID
        pasteboard.clearContents()
        controller.openSnowflakeQueryText(nil)
        let console = workspace.selectedTab?.console
        check("snowflake ops: a query's ID copies, and its text opens in a new console, not run (Cancel Query… only for running ones)",
              canCopy && cannotCancel && copied && console?.script == failed.text && console?.lastRun == nil, console?.script ?? "no console")

        // A finished query's profile, from its operator statistics, opens in the shared plan view.
        workspace.selectedTabID = tab.id
        model.warehouse = ""
        model.status = .succeeded
        model.refresh()
        _ = await waitFor(10) { model.records.count == 1 && model.records.first?.status == "SUCCESS" }
        guard let succeeded = model.records.first else { return }
        model.selection = [succeeded.queryID]
        let before = SampleSnowflake.recorder.sentSQL.count
        controller.showSnowflakeQueryPlan(nil)
        let opened = await waitFor(10) { workspace.selectedTab?.model is RelationalPlanTabModel }
        let plan = (workspace.selectedTab?.model as? RelationalPlanTabModel)?.document
        let scanned = plan?.plan?.nodes.compactMap(\.object) ?? []
        check("snowflake ops: Show Query Profile reads the query's operator statistics and opens them as an actual plan",
              opened && plan?.title == "Profile " + String(succeeded.queryID.prefix(8)) && plan?.plan?.isActual == true && plan?.plan?.root != nil
                  && scanned.contains { $0.contains("ORDERS") } && !scanned.contains { $0.contains("CUSTOMERS") }
                  && opsSent(since: before).contains { $0.contains("GET_QUERY_OPERATOR_STATS('\(succeeded.queryID)')") },
              (plan?.title ?? "no plan") + " " + scanned.joined(separator: ", ") + " " + opsSent(since: before).joined(separator: " | "))

        // A warehouse's Show Query History with the tab open already: that warehouse's filter, and what other filters showed goes.
        let again = controller.openSnowflakeQueryHistory(on: open, warehouse: "REPORTING_WH")
        let reset = await waitFor(10) { again.records.isEmpty && again.waiting != nil }
        check("snowflake ops: a warehouse's Show Query History brings the tab forward with that warehouse's filter, clearing what other filters showed",
              again === model && (workspace.selectedTab?.model as? SnowflakeQueryHistoryModel) === model && model.warehouse == "REPORTING_WH" && reset,
              model.waiting ?? "\(model.records.count) queries shown")
    }

    private static func checkSnowflakeRunningQueriesTab(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        typealias F = SnowflakeOpsController
        let workspace = controller.workspace
        workspace.treeSelection = .connection(open.id)
        let start = SampleSnowflake.recorder.sentSQL.count
        controller.showSnowflakeRunningQueries(nil)
        guard let model = workspace.selectedTab?.model as? SnowflakeRunningQueriesModel else {
            check("snowflake ops: Connection ▸ Running Queries opens its tab", false, workspace.selectedTab?.title ?? "none")
            return
        }
        let held = await waitFor(10) { model.holding != nil }
        check("snowflake ops: Running Queries asks SHOW WAREHOUSES first, and holds still rather than start the session's suspended warehouse",
              held && model.busyCount == 1 && model.records.isEmpty && model.holding?.contains("COMPUTE_WH, which is suspended now") == true
                  && !opsSent(since: start).contains { $0.contains("QUERY_HISTORY") } && model.polling.interval == 10,
              (model.holding ?? model.reading.problem ?? "nothing") + " / " + opsSent(since: start).joined(separator: " | "))

        model.refresh()
        let read = await waitFor(10) { model.records.count == 1 }
        let running = model.records.first
        check("snowflake ops: …Refresh reads the queries running, leaving out the one reading them",
              read && running?.queryID == SampleSnowflakeData.queryID(903) && running?.isRunning == true && model.holding == nil,
              model.records.map(\.queryID).joined(separator: ", "))

        guard let running else { return }
        model.selection = [running.queryID]
        let canCancel = controller.canPerformSnowflakeOpsCommand(#selector(F.cancelSnowflakeRunningQuery(_:))) == true && model.cancelRefusal == nil
        controller.cancelSnowflakeRunningQuery(nil)
        if let review = await opsReview(titled: "Cancel Query") {
            check("snowflake ops: Cancel Query… is a destructive review of SYSTEM$CANCEL_QUERY",
                  canCancel && review.isDestructive && review.change.statements == ["SELECT SYSTEM$CANCEL_QUERY('\(running.queryID)')"],
                  review.change.statements.joined(separator: "; "))
            let ran = await review.run()
            let told = await waitFor(10) { model.notice?.text == "query [\(running.queryID)] terminated." }
            check("snowflake ops: …and shows what Snowflake answered", ran && told, model.notice?.text ?? review.problem ?? "nothing")
        } else {
            check("snowflake ops: Cancel Query… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await opsCloseSheets(controller.window)

        // While the session's warehouse runs, a refresh on its own reads the queries.
        await controller.sessionModel.use(.warehouse, "REPORTING_WH")
        let before = SampleSnowflake.recorder.sentSQL.count
        await model.tick(asked: false)
        check("snowflake ops: …and refreshing on its own reads them while the session's warehouse is running already",
              model.holding == nil && model.records.count == 1 && opsSent(since: before).contains { $0.contains("QUERY_HISTORY") },
              (model.holding ?? "") + " " + opsSent(since: before).joined(separator: " | "))
        await controller.sessionModel.use(.warehouse, "COMPUTE_WH")
    }

    // MARK: Time Travel

    private static func checkSnowflakeTimeTravelTab(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        typealias F = SnowflakeOpsController
        let start = SampleSnowflake.recorder.sentSQL.count
        let model = controller.openSnowflakeTimeTravel(on: open, database: "SHOP")
        _ = await waitFor(10) { model.lastRead != nil && model.retention != nil }
        let names = model.listing.dropped.map(\.target.displayName)
        let orders = model.listing.dropped.first { $0.target.name == "ORDERS" }
        let archive = model.listing.dropped.first { $0.target.name == "ARCHIVE_2025" }
        check("snowflake ops: Time Travel lists the dropped tables, schemas and databases in reach, newest first, with the retention they're kept for",
              names == ["SHOP.PUBLIC.ORDERS", "SHOP.STAGING", "OLD_SHOP", "SHOP.PUBLIC.ARCHIVE_2025"] && model.retention?.days == 1
                  && orders?.isRestorable() == true && archive?.isRestorable() == false && model.tabTitle == "Time Travel – SHOP",
              names.joined(separator: ", ") + " " + (model.reading.problem ?? ""))
        let sent = opsSent(since: start)
        check("snowflake ops: …read with SHOW … HISTORY and SHOW PARAMETERS only, so it never wakes a warehouse",
              sent.contains("SHOW TABLES HISTORY IN DATABASE SHOP LIMIT 10000") && sent.allSatisfy { $0.hasPrefix("SHOW ") }, sent.joined(separator: " | "))

        guard let orders, let archive else { return }
        model.selection = [archive.id]
        let refused = model.restoreRefusal?.contains("retention") == true
            && controller.canPerformSnowflakeOpsCommand(#selector(F.undropSnowflakeObject(_:))) == false
        model.selection = [orders.id]
        let before = SampleSnowflake.recorder.sentSQL.count
        controller.undropSnowflakeObject(nil)
        if let review = await opsReview(titled: "Restore Dropped Table") {
            let renaming = review.change.statements
            let renamingNotes = review.notes
            if let index = review.options.firstIndex(where: { $0.id == "rename" }) { review.options[index].isOn = false }
            let plain = review.change.statements
            let plainNotes = review.notes
            if let index = review.options.firstIndex(where: { $0.id == "rename" }) { review.options[index].isOn = true }
            check("snowflake ops: Restore… on a table whose name is taken offers renaming the one there first, in the review, on to begin with",
                  refused && renaming == ["ALTER TABLE SHOP.PUBLIC.ORDERS RENAME TO SHOP.PUBLIC.ORDERS_BEFORE_UNDROP", "UNDROP TABLE SHOP.PUBLIC.ORDERS"]
                      && plain == ["UNDROP TABLE SHOP.PUBLIC.ORDERS"] && review.notes.contains { $0.contains("needs no warehouse") },
                  renaming.joined(separator: "; ") + " / " + plain.joined(separator: "; "))
            check("snowflake ops: …and its notes follow the rename: renamed first while it's on, UNDROP failing on the name in use once it's off",
                  renamingNotes.contains("The table named ORDERS now is renamed first, as UNDROP can't take a name in use.")
                      && !renamingNotes.contains { $0.contains("fails unless") }
                      && plainNotes.contains("A table named ORDERS is there now: UNDROP fails unless it's renamed first.")
                      && !plainNotes.contains { $0.contains("is renamed first") } && review.notes == renamingNotes,
                  renamingNotes.joined(separator: " ") + " / " + plainNotes.joined(separator: " "))
            let ran = await review.run()
            let back = await waitFor(10) { model.notice?.text == "SHOP.PUBLIC.ORDERS is back." && opsSent(since: before).contains { $0.hasPrefix("SHOW TABLES HISTORY") } }
            check("snowflake ops: …runs both, says the table is back, and reads the list again", ran && back
                      && opsSent(since: before).contains("UNDROP TABLE SHOP.PUBLIC.ORDERS"), opsSent(since: before).joined(separator: " | "))
        } else {
            check("snowflake ops: Restore… shows its review", false, RelationalChangeState.shown?.title ?? "none")
        }
        await opsCloseSheets(controller.window)
    }

    private static func checkSnowflakeTimeTravelForms(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let tree = await opsTree(open)
        guard let customers = tree["CUSTOMERS"], let orders = tree["ORDERS"] else {
            check("snowflake ops: the explorer has the tables Time Travel's forms use", false)
            return
        }
        let workspace = controller.workspace

        // Clone…: now, or as the table was ten minutes ago, with its grants.
        workspace.treeSelection = .node(open.id, customers)
        controller.cloneSnowflakeObject(nil)
        if let (flow, form) = await opsForm(SnowflakeTimeTravelCloneForm.self) {
            let now = form.statement
            form.point.when = .at
            form.point.reference = .offset
            form.point.secondsAgo = "600"
            form.copyGrants = true
            flow.showReview()
            check("snowflake ops: Clone… makes a clone now, or as it was (AT an offset, a time or a statement), with COPY GRANTS when asked",
                  now == "CREATE TABLE SHOP.PUBLIC.CUSTOMERS_CLONE CLONE SHOP.PUBLIC.CUSTOMERS"
                      && flow.review?.change.statements == ["CREATE TABLE SHOP.PUBLIC.CUSTOMERS_CLONE CLONE SHOP.PUBLIC.CUSTOMERS AT(OFFSET => -600) COPY GRANTS"]
                      && flow.review?.warning == nil, (now ?? "nil") + " / " + (flow.review?.change.statements.joined(separator: "; ") ?? "no review"))
            let ran = await flow.review?.run() ?? false
            check("snowflake ops: …and runs it", ran, flow.review?.problem ?? "")
        } else {
            check("snowflake ops: Clone… shows its form", false)
        }
        await opsCloseSheets(controller.window)

        // Query As Of…: the sheet, and its SELECT … AT(…) run in a new console.
        controller.querySnowflakeTableAsOf(nil)
        let sheet = await waitFor(5) { controller.window?.attachedSheet != nil }
        await opsCloseSheets(controller.window)
        let asOf = SnowflakeTimeTravelAsOfForm(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS"))
        asOf.point.reference = .offset
        let sql = asOf.sql ?? ""
        controller.runSnowflakeAsOf(sql, on: open, database: "SHOP")
        let console = workspace.selectedTab?.console
        let ran = await waitFor(10) { console?.lastRun != nil && console?.isBusy == false }
        check("snowflake ops: Query As Of… reads the table as it was with SELECT … AT(…) in a new console, run at once",
              sheet && sql == "SELECT * FROM SHOP.PUBLIC.CUSTOMERS AT(OFFSET => -3600) LIMIT 1000" && ran && console?.results.first?.rows.count == 3,
              sql + " " + (console?.messages.map(\.text).joined(separator: " | ") ?? "no console"))

        // Data Retention…: read first (no warehouse), changed through a review, or taken away with UNSET.
        workspace.treeSelection = .node(open.id, orders)
        controller.showSnowflakeRetention(nil)
        if let (flow, form) = await opsForm(SnowflakeTimeTravelRetentionForm.self) {
            let read = form.current?.days == 7 && form.current?.isSetOn(.table) == true && form.ownDays && form.problem == "Nothing has changed yet."
            form.days = "3"
            flow.showReview()
            let shorter = flow.review?.change.statements ?? []
            let warned = flow.review?.notes.contains { $0.hasPrefix("Data older than 3 days leaves Time Travel") } == true
            flow.review = nil
            form.ownDays = false
            flow.showReview()
            check("snowflake ops: Data Retention… shows the table's own 7 days, and sets fewer (saying what leaves Time Travel) or takes its own away with UNSET",
                  read && shorter == ["ALTER TABLE SHOP.PUBLIC.ORDERS SET DATA_RETENTION_TIME_IN_DAYS = 3"] && warned
                      && flow.review?.change.statements == ["ALTER TABLE SHOP.PUBLIC.ORDERS UNSET DATA_RETENTION_TIME_IN_DAYS"],
                  shorter.joined(separator: "; ") + " / " + (flow.review?.change.statements.joined(separator: "; ") ?? ""))
        } else {
            check("snowflake ops: Data Retention… shows its form", false)
        }
        await opsCloseSheets(controller.window)
    }

    // MARK: Without a warehouse, and read-only

    private static func checkSnowflakeOpsLimits(_ controller: SnowflakeWindowController, bare: SavedConnection, readOnly: SavedConnection) async {
        typealias F = SnowflakeOpsController
        let workspace = controller.workspace
        workspace.connect(bare)
        workspace.connect(readOnly)
        guard let bareOpen = workspace.connection(bare.id), let readOnlyOpen = workspace.connection(readOnly.id),
              await waitFor(15, { bareOpen.snowflakeSession != nil && readOnlyOpen.snowflakeSession != nil }) else {
            check("snowflake ops: a connection without a warehouse and a read-only one sign in", false)
            return
        }
        let start = SampleSnowflake.recorder.sentSQL.count
        let history = controller.openSnowflakeQueryHistory(on: bareOpen)
        let offered = await waitFor(10) { history.reading.needsWarehouse }
        history.refresh()
        try? await Task.sleep(for: .milliseconds(200))
        check("snowflake ops: Query History in a session without a warehouse says so, offers the warehouse picker, and sends nothing",
              offered && history.reading.problem == SnowflakeWords.noWarehouse && history.reading.needsWarehouse
                  && !opsSent(since: start).contains { $0.contains("QUERY_HISTORY") },
              history.reading.problem ?? "no problem")

        let warehouses = controller.openSnowflakeWarehouses(on: readOnlyOpen)
        _ = await waitFor(10) { warehouses.warehouses.count == 2 }
        warehouses.selection = ["COMPUTE_WH"]
        workspace.treeSelection = .connection(readOnlyOpen.id)
        let refusedReview = SnowflakeOpsReview.present(title: "Suspend Warehouse", message: "", action: "Suspend", statements: ["ALTER WAREHOUSE COMPUTE_WH SUSPEND"],
                                                       on: readOnlyOpen, over: controller.window) == nil
        check("snowflake ops: a read-only connection lists its warehouses but offers no change, and refuses a review before anything is sent",
              warehouses.changeRefusal?.contains("read-only") == true && refusedReview && RelationalChangeState.shown?.title != "Suspend Warehouse"
                  && controller.canPerformSnowflakeOpsCommand(#selector(F.newSnowflakeWarehouse(_:))) == false
                  && controller.canPerformSnowflakeOpsCommand(#selector(F.showSnowflakeWarehouses(_:))) == true,
              warehouses.changeRefusal ?? "no refusal")
        await opsCloseSheets(controller.window)
    }
}
#endif
