#if DEBUG
import AppKit
import PuggleDBKit

/// The Health area's checks: Table Health with each table's problems, Redshift's recommendations, VACUUM, ANALYZE and
/// ANALYZE COMPRESSION run in the background with what each did, the history and storage panes, the explorer's and the
/// menu bar's commands, a Serverless workgroup that reads only when asked, and a read-only connection that changes
/// nothing.
extension SelfTest {
    /// The columns of the area's lists found not to sort, as the checks show each list.
    private static var unsortedRedshiftHealthColumns: [String] = []

    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift health".
    static func checkRedshiftHealth(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        unsortedRedshiftHealthColumns = []
        let workspace = controller.workspace
        let selectedTab = workspace.selectedTabID
        checkRedshiftHealthMenus(controller, open: open)
        if let model = await checkRedshiftHealthTables(controller, open: open) {
            await checkRedshiftHealthRecommendations(model, window: controller.window)
            await checkRedshiftHealthVacuum(model, window: controller.window)
            await checkRedshiftHealthAnalyze(model, window: controller.window)
            await checkRedshiftHealthCompression(model, window: controller.window)
            await checkRedshiftHealthPanes(model, window: controller.window)
            await checkRedshiftHealthFailure(model)
            await redshiftHealthCloseSheets(controller.window)
            workspace.closeTabs { $0.model === model }
        }
        await checkRedshiftHealthServerless(controller)
        await checkRedshiftHealthReadOnly(controller)
        check("redshift health lists: every list sorts by a click on any column’s header", unsortedRedshiftHealthColumns.isEmpty,
              unsortedRedshiftHealthColumns.joined(separator: ", "))
        workspace.treeSelection = nil
        workspace.treeSelections = []
        if let selectedTab, workspace.tabs.contains(where: { $0.id == selectedTab }) { workspace.selectedTabID = selectedTab }
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in as a user who isn't a superuser, as
    /// part of `-DBSelfTestRedshift YES` when `-DBSelfTestRedshiftAreas` names "health" or isn't given
    /// (SelfTest+RedshiftLive.swift). Check names start "redshift live health". Table Health opens on the stand-in's
    /// database, knows from pg_user that the user isn't a superuser, and lists SVV_TABLE_INFO's tables saying it may
    /// leave some out, or says why it can't in Redshift's words. Then VACUUM, ANALYZE and ANALYZE COMPRESSION run from
    /// their sheets on a table the check makes, each saying what it did.
    static func checkRedshiftLiveHealth(_ run: RedshiftLiveRun) async {
        let database = run.open.redshiftProfile?.effectiveDatabase ?? ""
        let user = run.saved.redshift?.user ?? ""
        let model = run.controller.openRedshiftHealth(of: database, on: run.open)
        let read = await waitFor(30) { model.access != nil && (model.tables != nil || model.problems[.tables] != nil) }
        let partial = model.tables != nil && model.notes(for: .tables).contains { $0.contains("isn’t a superuser") }
        let refused = model.tables == nil && model.problem(in: .tables)?.lowercased().contains("permission denied") == true
        check("redshift live health: Table Health opens on the stand-in, knows from pg_user that \(user) isn’t a superuser, and lists the tables "
                + "SVV_TABLE_INFO shows, saying it may leave some out, or says in Redshift’s words that it can’t",
              read && model.access == RedshiftHealthAccess(user: user, isSuperuser: false) && (partial || refused),
              "\(model.access.map { "\($0.user) superuser: \($0.isSuperuser)" } ?? "no access") \(model.problem(in: .tables) ?? "") "
                  + "\(model.notes(for: .tables))")

        // A table of the check's own to maintain, which the user owns.
        let name = "puggledb_selftest_health_\(UInt16.random(in: 1...UInt16.max))"
        let table = RelationalObjectRef(database: database, schema: "public", name: name)
        let rows = (1...200).map { "(\($0), 'customer \($0 % 37)')" }.joined(separator: ", ")
        do {
            _ = try await run.session.execute("CREATE TABLE public.\(name) (id INTEGER, name VARCHAR(40))", parameters: [], in: database,
                                              options: redshiftLiveHealthLimit)
            _ = try await run.session.execute("INSERT INTO public.\(name) (id, name) VALUES \(rows)", parameters: [], in: database,
                                              options: redshiftLiveHealthLimit)
        } catch {
            check("redshift live health: the check makes a table of its own to maintain", false, error.localizedDescription)
            await endRedshiftLiveHealth(model, dropping: name, in: database, run: run)
            return
        }

        let vacuum = await runRedshiftLiveHealthSheet(model, window: run.window, problem: { (form: RedshiftHealthVacuumForm) in
            form.problem(isReadOnly: false)
        }) {
            let form = model.showVacuum(for: table)
            _ = await waitFor(15) { form.running != nil }
            return form
        }
        check("redshift live health: VACUUM FULL runs from its sheet in the background, and says what SYS_VACUUM_HISTORY recorded of it",
              vacuum.notice?.isError == false && vacuum.notice?.text.hasPrefix("VACUUM FULL public.\(name): ") == true
                  && vacuum.notice?.text.contains("no record of it") == false && vacuum.statements == ["VACUUM FULL public.\(name)"],
              "\(vacuum.statements) \(vacuum.notice?.text ?? "no notice")")

        let analyze = await runRedshiftLiveHealthSheet(model, window: run.window, problem: { (form: RedshiftHealthAnalyzeForm) in
            form.problem(isReadOnly: false)
        }) {
            let form = model.showAnalyze(for: table)
            form.columnsChoice = .predicate
            return form
        }
        check("redshift live health: ANALYZE of predicate columns runs from its sheet, and says Redshift analyzed every column of a table "
                + "without any",
              analyze.notice?.text == "Analyzed every column of public.\(name): Redshift had no predicate columns for it yet.",
              "\(analyze.statements) \(analyze.notice?.text ?? "no notice")")

        let compression = await runRedshiftLiveHealthSheet(model, window: run.window, problem: { (form: RedshiftHealthCompressionForm) in
            form.problem(isReadOnly: false)
        }) {
            model.showCompression(for: table)
        }
        check("redshift live health: ANALYZE COMPRESSION runs from its sheet, and says how many columns would take less space",
              compression.notice?.isError == false
                  && compression.notice?.text.hasPrefix("ANALYZE COMPRESSION suggested encodings for public.\(name): ") == true,
              "\(compression.statements) \(compression.notice?.text ?? "no notice")")

        await endRedshiftLiveHealth(model, dropping: name, in: database, run: run)
    }

    /// How long each statement the live check sends itself may run.
    private static let redshiftLiveHealthLimit = RelationalExecuteOptions(timeout: .seconds(30))

    /// Ends the live check, whichever way it went: stops Table Health's maintenance and waits up to 15 seconds for it to
    /// end, so the DROP doesn't wait behind its lock, drops the check's table within the statement time limit, and
    /// closes the tab.
    private static func endRedshiftLiveHealth(_ model: RedshiftHealthModel, dropping name: String, in database: String,
                                              run: RedshiftLiveRun) async {
        model.close()
        _ = await waitFor(15) { model.jobs.isEmpty }
        _ = try? await run.session.execute("DROP TABLE IF EXISTS public.\(name)", parameters: [], in: database,
                                           options: redshiftLiveHealthLimit)
        run.controller.workspace.closeTabs { $0.model === model }
    }

    /// Shows the sheet `show` opens, runs its review, and waits up to 2 minutes for the maintenance to end: the
    /// statements it ran, and the notice Table Health left. When the review doesn't show, the form's problem is the
    /// notice; nil when the sheet didn't show or the maintenance didn't end in time, which is then stopped.
    private static func runRedshiftLiveHealthSheet<Form: AnyObject>(_ model: RedshiftHealthModel, window: NSWindow,
                                                                    problem: (Form) -> String? = { _ in nil }, show: () async -> Form) async
        -> (statements: [String], notice: (text: String, isError: Bool)?) {
        let form = await show()
        guard let flow = RelationalFormFlow.shown, flow.form === form else {
            await redshiftHealthCloseSheets(window)
            return ([], nil)
        }
        flow.showReview()
        guard let review = flow.review else {
            let refusal = problem(form) ?? "The review didn’t show."
            await redshiftHealthCloseSheets(window)
            return ([], (refusal, true))
        }
        let statements = review.change.statements
        model.notice = nil
        var ended = false
        if await review.run() { ended = await waitFor(120) { model.jobs.isEmpty && model.notice != nil } }
        if !ended {
            // Maintenance that didn't end in time is stopped, so the next sheet's doesn't wait behind it.
            for job in model.jobs { model.stop(job) }
            _ = await waitFor(15) { model.jobs.isEmpty }
        }
        let notice = ended ? model.notice : review.problem.map { ($0, true) }
        await redshiftHealthCloseSheets(window)
        return (statements, notice)
    }

    // MARK: Menus and the explorer

    /// Rows as Redshift's explorer tree makes them (`RedshiftExplorerTree`) for the made-up cluster's objects.
    private static func redshiftHealthNode(_ kind: RedshiftExplorerKind, _ name: String, database: String = "dev", schema: String? = nil,
                                           object: RelationalObjectKind? = nil, values: [String: String]) -> RelationalExplorerNode {
        let ref = schema.map { RelationalObjectRef(database: database, schema: $0, name: name) }
        let target: RelationalDefinitionTarget? = switch kind {
        case .database: .other(kind: "database", database: name, schema: nil, name: name, parent: nil)
        case .schema: .schema(database: database, name: name)
        default: ref.flatMap { ref in object.map { .object(ref, $0) } }
        }
        return RelationalExplorerNode(id: "self-test/\(database)/\(schema ?? "")/\(name)", kind: kind.rawValue, title: name, symbol: kind.symbol,
                                      database: database, object: object == nil ? nil : ref, target: target, values: values)
    }

    /// The made-up cluster's rows the checks right-click: a database, a database made from a datashare, a schema, a
    /// table, an external table, a materialized view and a view.
    private struct RedshiftHealthNodes {
        let dev = SelfTest.redshiftHealthNode(.database, "dev", database: "dev", values: ["name": "dev", "origin": "local", "system": "false"])
        let share = SelfTest.redshiftHealthNode(.database, "marketing_share", database: "marketing_share",
                                                values: ["name": "marketing_share", "origin": "datashare", "system": "false"])
        let publicSchema = SelfTest.redshiftHealthNode(.schema, "public", values: ["schema": "public", "schemaOrigin": "local", "origin": "local"])
        let orders = SelfTest.redshiftHealthNode(.table, "orders", schema: "public", object: .table,
                                                 values: ["schema": "public", "schemaOrigin": "local", "redshiftKind": "table", "origin": "local"])
        let clicks = SelfTest.redshiftHealthNode(.table, "clicks", schema: "spectrum", object: .externalTable,
                                                 values: ["schema": "spectrum", "schemaOrigin": "external", "redshiftKind": "externalTable",
                                                          "origin": "external"])
        let totals = SelfTest.redshiftHealthNode(.view, "daily_totals", schema: "public", object: .materializedView,
                                                 values: ["schema": "public", "schemaOrigin": "local", "redshiftKind": "materializedView",
                                                          "origin": "local"])
        let openOrders = SelfTest.redshiftHealthNode(.view, "open_orders", schema: "public", object: .view,
                                                     values: ["schema": "public", "schemaOrigin": "local", "redshiftKind": "view", "origin": "local"])
    }

    private static func checkRedshiftHealthMenus(_ controller: RedshiftWindowController, open: RelationalOpenConnection) {
        typealias A = RedshiftWindowController
        let extras = A.kindMenuItems.filter { $0.menu == .collection }.map(\.item.title)
        check("redshift health menus: the Table menu gets Vacuum Table… and Analyze Compression…, and a Redshift window answers Connection ▸ Table "
                + "Health and Table ▸ Analyze Table…",
              extras.contains("Vacuum Table…") && extras.contains("Analyze Compression…") && controller.responds(to: #selector(A.showTableHealth(_:)))
                  && controller.responds(to: #selector(A.analyzeTables(_:))),
              extras.joined(separator: ", "))

        let nodes = RedshiftHealthNodes()
        func titles(_ node: RelationalExplorerNode) -> [String] {
            let menu = RelationalExplorerMenu(window: controller)
            controller.addRedshiftHealthItems(for: node, connection: open, to: menu)
            return menu.items.map(\.title)
        }
        let found = [nodes.dev, nodes.share, nodes.publicSchema, nodes.orders, nodes.clicks, nodes.totals, nodes.openOrders].map { ($0.title, titles($0)) }
        let expected: [[String]] = [["Table Health", "Vacuum Database…", "Analyze Database…"], [], ["Table Health"],
                                    ["Table Health", "Vacuum…", "Analyze…", "Analyze Compression…"], [], ["Vacuum…", "Analyze…"], []]
        check("redshift health explorer: a table’s context menu has Table Health, Vacuum…, Analyze… and Analyze Compression…, a materialized "
                + "view’s Vacuum… and Analyze…, a database’s Table Health, Vacuum Database… and Analyze Database…, a schema’s Table Health, and a "
                + "view’s, an external table’s and a datashare’s database’s none",
              found.map(\.1) == expected, found.map { "\($0.0): \($0.1)" }.joined(separator: "; "))

        let workspace = controller.workspace
        let tab = workspace.selectedTabID
        workspace.selectedTabID = nil
        workspace.treeSelections = []
        func can(_ node: RelationalExplorerNode, _ action: Selector) -> Bool {
            workspace.treeSelection = .node(open.id, node)
            return controller.canPerform(action)
        }
        let table = can(nodes.orders, #selector(A.vacuumRedshiftTable(_:))) && can(nodes.orders, #selector(A.analyzeTables(_:)))
            && can(nodes.orders, #selector(A.analyzeRedshiftCompression(_:))) && can(nodes.orders, #selector(A.showTableHealth(_:)))
        let view = can(nodes.totals, #selector(A.vacuumRedshiftTable(_:))) && !can(nodes.totals, #selector(A.analyzeRedshiftCompression(_:)))
            && !can(nodes.openOrders, #selector(A.vacuumRedshiftTable(_:))) && can(nodes.openOrders, #selector(A.showTableHealth(_:)))
        let database = !can(nodes.dev, #selector(A.vacuumRedshiftTable(_:))) && can(nodes.dev, #selector(A.vacuumRedshiftDatabase(_:)))
            && can(nodes.dev, #selector(A.analyzeRedshiftDatabase(_:))) && !can(nodes.share, #selector(A.showTableHealth(_:)))
        let target = A.redshiftHealthTarget(of: nodes.orders, on: open)
        check("redshift health explorer: the commands follow the row selected: a table’s maintenance for a table, VACUUM and ANALYZE but not "
                + "ANALYZE COMPRESSION for a materialized view, a whole database’s for a database, nothing for a datashare’s database",
              table && view && database && target?.table == RelationalObjectRef(database: "dev", schema: "public", name: "orders")
                  && target?.isMaterializedView == false,
              "table \(table), views \(view), database \(database)")
        workspace.treeSelection = nil
        workspace.selectedTabID = tab
    }

    // MARK: Tables

    private static let redshiftHealthViews = ["svv_alter_table_recommendations", "sys_vacuum_history", "svv_vacuum_progress", "svv_vacuum_summary",
                                              "stl_vacuum", "sys_analyze_history", "stv_node_storage_capacity", "sys_serverless_usage"]

    /// The statements Table Health sent since `start`, of those the recorder kept.
    private static func redshiftHealthSent(since start: Int) -> [String] {
        Array(SampleRedshift.recorder.sentSQL.dropFirst(start))
    }

    /// Whether a statement is one Table Health sends: who the user is, or one of the views it reads.
    private static func isRedshiftHealthRead(_ sql: String) -> Bool {
        let lower = sql.lowercased()
        return sql == RedshiftHealthAccess.sql || lower.contains("svv_table_info") || redshiftHealthViews.contains { lower.contains($0) }
    }

    private static func checkRedshiftHealthTables(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async -> RedshiftHealthModel? {
        let workspace = controller.workspace
        let nodes = RedshiftHealthNodes()
        workspace.selectedTabID = nil
        workspace.treeSelections = []
        workspace.treeSelection = .node(open.id, nodes.orders)
        let start = SampleRedshift.recorder.sentSQL.count
        controller.showTableHealth(nil)
        guard let model = workspace.selectedTab?.model as? RedshiftHealthModel else {
            check("redshift health tables: Connection ▸ Table Health opens Table Health for the table selected", false)
            return nil
        }
        workspace.treeSelection = nil
        let loaded = await waitFor(15) { model.tables != nil && model.access != nil }
        let titles = model.shownTables.map(\.healthTitle)
        let kinds = Dictionary((model.tables ?? []).map { ($0.name, $0.problems.map(\.kind)) }, uniquingKeysWith: { first, _ in first })
        check("redshift health tables: Table Health lists the database’s tables biggest first with each one’s problems (orders skewed, unsorted and "
                + "with stale statistics, customers keeping deleted rows and at risk, regions never analyzed, events fine), the table asked for selected",
              loaded && titles == ["public.events", "public.orders", "public.customers", "sales.regions"] && model.database == "dev"
                  && kinds["orders"] == [.rowSkew, .unsorted, .staleStatistics] && kinds["customers"] == [.deletedRows, .identityRisk]
                  && kinds["regions"] == [.staleStatistics] && kinds["events"] == [] && model.selectedTable?.name == "orders" && model.pane == .tables,
              "\(titles) \(kinds) \(model.selectedTable?.name ?? "none") \(model.problem(in: .tables) ?? "")")
        let sent = redshiftHealthSent(since: start).filter(isRedshiftHealthRead)
        check("redshift health tables: opening it reads who the user is and SVV_TABLE_INFO, and no other pane until it’s shown",
              sent.contains(RedshiftHealthAccess.sql) && sent.contains { $0.lowercased().contains("svv_table_info") }
                  && !sent.contains { sql in redshiftHealthViews.contains { sql.lowercased().contains($0) } } && model.access?.isSuperuser == true
                  && model.notes(for: .tables).isEmpty,
              sent.joined(separator: " | "))
        let orders = model.selectedTable
        let advice = orders?.problems.map(\.advice) ?? []
        check("redshift health tables: each problem says what to do about it, with the command that does it",
              advice.count == 3 && advice.allSatisfy { !$0.isEmpty }
                  && orders?.problems.contains { if case .vacuum(.sortOnly)? = $0.fix { true } else { false } } == true
                  && orders?.problems.contains { $0.fix == .analyze } == true,
              advice.joined(separator: " | "))
        await noteRedshiftHealthSortable("Tables", ["Table", "Problems", "Size", "Rows", "Unsorted", "Stats Off", "Skew", "Distribution", "Sort Key",
                                                    "Encoded"], in: controller.window)
        return model
    }

    // MARK: Recommendations

    private static func checkRedshiftHealthRecommendations(_ model: RedshiftHealthModel, window: NSWindow?) async {
        model.pane = .recommendations
        let read = await waitFor(10) { model.recommendations != nil }
        let rows = model.recommendationRows
        let sortKey = rows.first { $0.tableTitle == "public.orders" && $0.recommendation.kind == .sortKey }
        check("redshift health recommendations: Redshift’s recommendations list with their tables, what they change, why, and whether Redshift "
                + "applies them on its own",
              read && rows.count == 4 && sortKey != nil && sortKey?.changeText.isEmpty == false && sortKey?.recommendation.reason.isEmpty == false
                  && sortKey?.automaticTitle == "No" && rows.first { $0.tableTitle == "public.events" }?.automaticTitle == "Yes",
              rows.map { "\($0.tableTitle) \($0.kindTitle) \($0.changeText)" }.joined(separator: " | "))
        await noteRedshiftHealthSortable("Recommendations", ["Table", "Change", "Kind", "Redshift Applies It", "Group"], in: window)
        guard let sortKey else { return }
        model.recommendationSelection = [sortKey.id]
        let review = model.applyRecommendation(sortKey)
        let statements = review?.change.statements ?? []
        check("redshift health recommendations: Apply… shows Redshift’s own statement for review",
              statements == [#"ALTER TABLE "public"."orders" ALTER COMPOUND SORTKEY ("placed_at", "customer_id")"#] && review?.actionTitle == "Apply",
              statements.joined(separator: "; "))
        let start = SampleRedshift.recorder.sentSQL.count
        let ran = await review?.run() ?? false
        let done = await waitFor(15) { model.jobs.isEmpty && model.notice != nil }
        let reread = await waitFor(10) { redshiftHealthSent(since: start).contains(RedshiftHealthRecommendations.listSQL) }
        check("redshift health recommendations: Run applies it in the background, says so once it’s done, and reads the tables and recommendations again",
              ran && done && model.notice?.text == "Applied the sort key recommendation to public.orders." && model.notice?.isError == false && reread
                  && redshiftHealthSent(since: start).contains(statements.first ?? "-"),
              "\(model.notice?.text ?? "no notice") \(redshiftHealthSent(since: start))")
        await redshiftHealthCloseSheets(window)
    }

    // MARK: VACUUM

    private static func checkRedshiftHealthVacuum(_ model: RedshiftHealthModel, window: NSWindow?) async {
        model.pane = .tables
        let orders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")
        let form = model.showVacuum(for: orders)
        let suggested = form.kind
        form.usesThreshold = true
        form.threshold = 99
        form.boost = true
        let looked = await waitFor(10) { form.running != nil }
        guard let flow = RelationalFormFlow.shown, flow.form === form else {
            check("redshift health vacuum: Vacuum… shows its form", false)
            return
        }
        flow.showReview()
        guard let review = flow.review else {
            check("redshift health vacuum: Review SQL… shows the VACUUM", false, form.problem(isReadOnly: false) ?? "")
            await redshiftHealthCloseSheets(window)
            return
        }
        let statement = review.change.statements.first ?? ""
        check("redshift health vacuum: Vacuum… starts with the kind the table’s problems call for, and its review shows VACUUM SORT ONLY … TO 99 "
                + "PERCENT BOOST, what it locks, how long it may take, and the vacuum of events running now",
              suggested == .sortOnly && looked && review.change.statements.count == 1 && statement.hasPrefix("VACUUM SORT ONLY ")
                  && statement.contains("orders") && statement.hasSuffix(" TO 99 PERCENT BOOST") && review.warning?.contains("BOOST") == true
                  && review.notes.contains { $0.contains("running now on events") } && review.notes.contains { $0.contains("640 MB") }
                  && review.change.mode == .eachOnItsOwn && review.change.usesOwnConnection,
              "\(statement) | \(review.warning ?? "") | \(review.notes)")
        let start = SampleRedshift.recorder.sentSQL.count
        let ran = await review.run()
        let running = model.jobs.first { $0.work.isVacuum }?.title
        let finished = await waitFor(20) { model.jobs.isEmpty && model.notice != nil }
        let sent = redshiftHealthSent(since: start)
        check("redshift health vacuum: Run starts it in the background, on a connection of its own, and once it’s done says what it did from "
                + "SYS_VACUUM_HISTORY: the rows it sorted",
              ran && finished && model.notice?.isError == false
                  && model.notice?.text.hasPrefix("VACUUM SORT ONLY public.orders: Sorted 475,000 rows") == true
                  && sent.contains(statement) && sent.contains { $0.lowercased().contains("sys_vacuum_history where table_id = 108313") },
              "\(running ?? "no job seen") \(model.notice?.text ?? "no notice") \(sent)")
        await redshiftHealthCloseSheets(window)

        // A materialized view takes only the kinds Redshift runs on one.
        let view = model.showVacuum(for: RelationalObjectRef(database: "dev", schema: "public", name: "daily_totals"), isMaterializedView: true)
        view.kind = .reindex
        let refused = view.problem(isReadOnly: false)
        check("redshift health vacuum: a materialized view is offered FULL, SORT ONLY and DELETE ONLY, and REINDEX is refused before review",
              view.kinds == [.full, .sortOnly, .deleteOnly] && refused?.contains("doesn’t work on materialized views") == true, refused ?? "no problem")
        await redshiftHealthCloseSheets(window)
    }

    // MARK: ANALYZE

    /// Runs the Analyze sheet's review for `table` as `set` leaves the form; the notice it ends with, and its statements.
    private static func runRedshiftHealthAnalyze(_ model: RedshiftHealthModel, _ table: RelationalObjectRef, window: NSWindow?,
                                                 set: (RedshiftHealthAnalyzeForm) -> Void) async -> (notice: String?, statements: [String]) {
        let form = model.showAnalyze(for: table)
        set(form)
        guard let flow = RelationalFormFlow.shown, flow.form === form else { return (nil, []) }
        flow.showReview()
        guard let review = flow.review else {
            await redshiftHealthCloseSheets(window)
            return (form.problem(isReadOnly: false), [])
        }
        let statements = review.change.statements
        model.notice = nil
        guard await review.run(), await waitFor(15, { model.jobs.isEmpty && model.notice != nil }) else {
            await redshiftHealthCloseSheets(window)
            return (review.problem ?? model.notice?.text, statements)
        }
        await redshiftHealthCloseSheets(window)
        return (model.notice?.text, statements)
    }

    private static func checkRedshiftHealthAnalyze(_ model: RedshiftHealthModel, window: NSWindow?) async {
        let orders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")
        let customers = RelationalObjectRef(database: "dev", schema: "public", name: "customers")
        let dialect = RedshiftDialect()
        let ordersName = dialect.qualifiedName(RelationalObjectRef(database: "", schema: "public", name: "orders"))
        let customersName = dialect.qualifiedName(RelationalObjectRef(database: "", schema: "public", name: "customers"))

        let predicate = await runRedshiftHealthAnalyze(model, orders, window: window) { $0.columnsChoice = .predicate }
        check("redshift health analyze: ANALYZE VERBOSE of a table’s predicate columns runs in the background and says it analyzed it",
              predicate.statements == ["ANALYZE VERBOSE \(ordersName) PREDICATE COLUMNS"] && predicate.notice == "Analyzed public.orders.",
              "\(predicate.statements) \(predicate.notice ?? "no notice")")

        let skipped = await runRedshiftHealthAnalyze(model, customers, window: window) { _ in }
        check("redshift health analyze: a table few of whose rows changed is skipped, as Redshift says, with how to analyze it anyway",
              skipped.statements == ["ANALYZE VERBOSE \(customersName) ALL COLUMNS"] && skipped.notice?.hasPrefix("Redshift skipped public.customers") == true,
              "\(skipped.statements) \(skipped.notice ?? "no notice")")

        let forced = await runRedshiftHealthAnalyze(model, customers, window: window) { $0.analyzeAll = true }
        check("redshift health analyze: with the threshold at 0, SET analyze_threshold_percent TO 0 runs first, on the same connection, and the "
                + "table is analyzed",
              forced.statements == ["SET analyze_threshold_percent TO 0", "ANALYZE VERBOSE \(customersName) ALL COLUMNS"]
                  && forced.notice == "Analyzed public.customers.",
              "\(forced.statements) \(forced.notice ?? "no notice")")
    }

    // MARK: ANALYZE COMPRESSION

    private static func checkRedshiftHealthCompression(_ model: RedshiftHealthModel, window: NSWindow?) async {
        let customers = RelationalObjectRef(database: "dev", schema: "public", name: "customers")
        let form = model.showCompression(for: customers)
        form.usesSampleRows = true
        form.sampleRows = 200_000
        guard let flow = RelationalFormFlow.shown, flow.form === form else {
            check("redshift health compression: Analyze Compression… shows its form", false)
            return
        }
        flow.showReview()
        guard let review = flow.review else {
            check("redshift health compression: Review SQL… shows ANALYZE COMPRESSION", false, form.problem(isReadOnly: false) ?? "")
            await redshiftHealthCloseSheets(window)
            return
        }
        let statement = review.change.statements.first ?? ""
        let locks = review.warning ?? ""
        model.notice = nil
        let ran = await review.run()
        let done = await waitFor(15) { model.jobs.isEmpty && model.notice != nil }
        let info = model.tableInfo(for: customers)
        let suggestions = info.flatMap { model.compressionFinding(for: $0) }?.suggestions ?? []
        check("redshift health compression: ANALYZE COMPRESSION … COMPROWS says in its review that it locks the table, then keeps Redshift’s "
                + "suggestions with the table and says how many columns would take less space",
              statement.hasPrefix("ANALYZE COMPRESSION ") && statement.hasSuffix(" COMPROWS 200000") && locks.lowercased().contains("lock")
                  && ran && done && model.notice?.text.contains("2 columns would take less space") == true && suggestions.count == 5,
              "\(statement) | \(locks) | \(model.notice?.text ?? "no notice") | \(suggestions.count)")
        await redshiftHealthCloseSheets(window)

        guard let info else { return }
        let refusal = model.encodingsRefusal(for: info)
        let apply = await model.applyEncodings(for: info)
        let statements = apply?.change.statements ?? []
        check("redshift health compression: Apply Encodings… shows an ALTER TABLE … ALTER COLUMN … ENCODE for each column whose encoding "
                + "changes, a column each to leave out",
              refusal == nil && statements.count == 2 && statements.allSatisfy { $0.contains("ALTER COLUMN") && $0.uppercased().hasSuffix("ENCODE ZSTD") }
                  && statements.contains { $0.contains("name") } && statements.contains { $0.contains("email") } && apply?.options.count == 2,
              "\(refusal ?? "") \(statements)")
        if let apply, let first = apply.options.first?.id {
            apply.options = apply.options.map { option in
                var option = option
                option.isOn = option.id != first
                return option
            }
            check("redshift health compression: …and a column left out isn’t changed",
                  apply.change.statements.count == 1 && apply.change.statements.first?.contains(first) == false, apply.change.statements.joined(separator: "; "))
        }
        await redshiftHealthCloseSheets(window)
    }

    // MARK: The other panes

    private static func checkRedshiftHealthPanes(_ model: RedshiftHealthModel, window: NSWindow?) async {
        model.pane = .vacuum
        model.vacuumList = .history
        let history = await waitFor(10) { model.vacuumHistory != nil && model.progress != nil }
        let records = model.vacuumHistory ?? []
        let mine = records.first { $0.table == "orders" && !$0.isAutomatic && $0.kind == .sortOnly }
        let running = records.first { $0.table == "events" && $0.isRunning }
        check("redshift health vacuum pane: History lists Redshift’s vacuums and the person’s, the one running included, and the vacuums running "
                + "now come from SVV_VACUUM_PROGRESS",
              history && mine != nil && mine?.byTitle == "A person" && running?.byTitle == "Redshift" && running?.sentence == "Running: Merge."
                  && model.runningVacuums.map(\.table) == ["events"],
              records.map { "\($0.tableTitle) \($0.type) \($0.status)" }.joined(separator: " | "))
        await noteRedshiftHealthSortable("Vacuum History", ["Table", "Kind", "By", "Status", "Started", "Took", "Reclaimed Rows", "Sorted Rows"],
                                         in: window)

        model.vacuumList = .summary
        let summaries = await waitFor(10) { model.vacuumSummaries != nil }
        await noteRedshiftHealthSortable("Vacuum Summary", ["Table", "Transaction", "Took", "Rows", "Sorted Rows", "Blocks", "Sort Partitions",
                                                            "Merges"], in: window)
        if let mine { model.vacuumSelection = [mine.id] }
        model.vacuumList = .events
        let events = await waitFor(10) { model.vacuumEvents != nil && model.vacuumEventsTableID == 108_313 }
        await noteRedshiftHealthSortable("Vacuum Events", ["Time", "Status", "Rows", "Sorted Rows", "Blocks", "Reclaimable Rows", "Transaction"],
                                         in: window)
        check("redshift health vacuum pane: on a cluster, Summary lists SVV_VACUUM_SUMMARY, and Events the STL_VACUUM rows of the selected "
                + "vacuum’s table",
              summaries && model.shownSummaries.contains { $0.table == "orders" } && events && model.shownEvents.contains { $0.status == "Finished" }
                  && model.eventsTableTitle == "public.orders",
              "\(model.shownSummaries.map(\.table)) \(model.shownEvents.map(\.status))")
        model.vacuumList = .history

        model.pane = .analyze
        let analyzed = await waitFor(10) { model.analyzeHistory != nil }
        let analyzeRecords = model.analyzeHistory ?? []
        check("redshift health analyze pane: SYS_ANALYZE_HISTORY lists Redshift’s own ANALYZEs and the person’s, skipped ones included",
              analyzed && analyzeRecords.contains { $0.table == "orders" && $0.isAutomatic }
                  && analyzeRecords.contains { $0.table == "customers" && !$0.isAutomatic && $0.statusTitle == "Skipped" },
              analyzeRecords.map { "\($0.tableTitle) \($0.status)" }.joined(separator: " | "))
        await noteRedshiftHealthSortable("Analyze", ["Table", "By", "Status", "Started", "Took", "Rows", "Changed", "Threshold", "Analyzed Before"],
                                         in: window)

        model.pane = .storage
        let stored = await waitFor(10) { model.clusterStorage != nil }
        check("redshift health storage: on a cluster, Storage shows each node’s managed storage and each schema’s share of the tables",
              stored && model.shownNodes.map(\.node) == [0, 1] && Set(model.shownSchemas.map(\.schema)) == ["public", "sales"]
                  && model.clusterStorage?.usedMB == 2_120,
              "\(model.shownNodes.map(\.node)) \(model.shownSchemas.map(\.schema)) \(model.problem(in: .storage) ?? "")")
        await noteRedshiftHealthSortable("Storage Nodes", ["Node", "Used", "Capacity", "Used Share"], in: window)
        await noteRedshiftHealthSortable("Storage Schemas", ["Schema", "Size", "Tables", "Rows", "Share of Capacity"], in: window)
        model.pane = .tables
    }

    // MARK: A failure

    private static func checkRedshiftHealthFailure(_ model: RedshiftHealthModel) async {
        let nowhere = RelationalObjectRef(database: "dev", schema: "public", name: "nowhere")
        model.notice = nil
        let started = (try? model.start(.compression(RedshiftHealthCompressionOptions(table: nowhere)), statements: ["ANALYZE COMPRESSION public.nowhere"],
                                        title: "ANALYZE COMPRESSION public.nowhere")) != nil
        let busy = model.jobRefusal(for: nowhere)
        let ended = await waitFor(15) { model.jobs.isEmpty && model.notice != nil }
        check("redshift health: maintenance that fails says so in Redshift’s words, and a second one on the same table waits for the first",
              started && busy != nil && ended && model.notice?.isError == true && model.notice?.text.contains("does not exist") == true,
              model.notice?.text ?? "no notice")
    }

    // MARK: Serverless

    private static func checkRedshiftHealthServerless(_ controller: RedshiftWindowController) async {
        let app = controller.app
        let workspace = controller.workspace
        let saved = SampleRedshift.connection("Self-Test Redshift Serverless Health", deployment: .serverless)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        defer { workspace.disconnect(saved.id) }
        let open = workspace.connect(saved, using: SampleRedshift.connector)
        guard await waitFor(15, { open.redshiftSession != nil }) else {
            check("redshift health serverless: a Serverless workgroup signs in", false, "\(open.state)")
            await app.library.delete([saved.id])
            return
        }
        let start = SampleRedshift.recorder.sentSQL.count
        let model = controller.openRedshiftHealth(of: "dev", on: open)
        let tables = await waitFor(10) { model.tables != nil }
        model.pane = .vacuum
        let history = await waitFor(10) { model.vacuumHistory != nil }
        await noteRedshiftHealthSortable("Vacuum History (Serverless)", ["Table", "Kind", "By", "Status"], in: controller.window)
        model.pane = .storage
        let storage = await waitFor(10) { model.serverlessDays != nil && model.serverlessStorage != nil }
        await noteRedshiftHealthSortable("Serverless Usage", ["Day", "Billed RPU-Hours", "Compute Time", "Average Storage", "Peak Storage"],
                                         in: controller.window)
        let sent = redshiftHealthSent(since: start).filter(isRedshiftHealthRead).map { $0.lowercased() }
        let clusterOnly = ["svv_vacuum_progress", "svv_vacuum_summary", "stl_vacuum", "stv_node_storage_capacity"]
        // Without SVV_VACUUM_PROGRESS, the vacuum running now is the history's row that hasn't ended, named with its schema.
        let running = model.runningVacuums.map(\.table)
        check("redshift health serverless: on a workgroup Table Health reads SYS_VACUUM_HISTORY and SYS_SERVERLESS_USAGE, never a cluster’s own "
                + "views, and shows the RPU-hours billed each day, the storage used and, from the history, the vacuum running now",
              tables && history && storage && !sent.contains { sql in clusterOnly.contains { sql.contains($0) } }
                  && sent.contains { $0.contains("sys_serverless_usage") } && model.shownDays.count == 3 && model.serverlessStorage?.storageMB == 2_010
                  && running == ["public.events"] && model.sections(for: .vacuum) == [.vacuumHistory],
              "days \(model.shownDays.count), storage \(model.serverlessStorage?.storageMB ?? -1), running \(running), "
                  + "sections \(model.sections(for: .vacuum)); sent: " + sent.map { $0.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" }
                  .joined(separator: " | "))

        let quiet = SampleRedshift.recorder.sentSQL.count
        try? await Task.sleep(for: .seconds(4))
        model.pane = .tables
        try? await Task.sleep(for: .milliseconds(300))
        let later = redshiftHealthSent(since: quiet).filter(isRedshiftHealthRead)
        check("redshift health serverless: once its panes are read, Table Health sends nothing more until asked, as each query is billed",
              later.isEmpty, later.joined(separator: " | "))

        let orders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")
        let form = model.showVacuum(for: orders)
        _ = await waitFor(10) { form.running != nil }
        guard let flow = RelationalFormFlow.shown, flow.form === form else {
            check("redshift health serverless: Vacuum… shows its form", false)
            await redshiftHealthCloseSheets(controller.window)
            workspace.closeTabs { $0.model === model }
            await app.library.delete([saved.id])
            return
        }
        flow.showReview()
        let review = flow.review
        let ranFrom = SampleRedshift.recorder.sentSQL.count
        model.notice = nil
        let ran = await review?.run() ?? false
        let done = await waitFor(20) { model.jobs.isEmpty && model.notice != nil }
        try? await Task.sleep(for: .milliseconds(300))
        let afterRun = redshiftHealthSent(since: ranFrom).filter { $0.uppercased().hasPrefix("VACUUM") || isRedshiftHealthRead($0) }
        check("redshift health serverless: a VACUUM reads only its own outcome, and marks the panes it changed as out of date rather than reading "
                + "them again",
              ran && done && review?.notes.contains { $0.contains("Serverless bills") } == true && afterRun.count == 2
                  && afterRun.first?.hasPrefix("VACUUM SORT ONLY") == true && afterRun.last?.lowercased().contains("sys_vacuum_history") == true
                  && model.notes(for: .tables).contains { $0.contains("out of date") } && model.notice?.text.contains("Sorted") == true,
              "\(afterRun) \(model.notes(for: .tables)) \(model.notice?.text ?? "no notice")")
        await redshiftHealthCloseSheets(controller.window)
        workspace.closeTabs { $0.model === model }
        await app.library.delete([saved.id])
    }

    // MARK: Read-only

    private static func checkRedshiftHealthReadOnly(_ controller: RedshiftWindowController) async {
        typealias A = RedshiftWindowController
        let app = controller.app
        let workspace = controller.workspace
        let saved = SampleRedshift.connection("Self-Test Redshift Read-Only Health", readOnly: true)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        defer { workspace.disconnect(saved.id) }
        let open = workspace.connect(saved, using: SampleRedshift.connector)
        guard await waitFor(15, { open.redshiftSession != nil }) else {
            check("redshift health read-only: a read-only connection signs in", false, "\(open.state)")
            await app.library.delete([saved.id])
            return
        }
        let nodes = RedshiftHealthNodes()
        workspace.selectedTabID = nil
        workspace.treeSelections = []
        workspace.treeSelection = .node(open.id, nodes.orders)
        let refused = !controller.canPerform(#selector(A.vacuumRedshiftTable(_:))) && !controller.canPerform(#selector(A.analyzeTables(_:)))
            && !controller.canPerform(#selector(A.analyzeRedshiftCompression(_:))) && controller.canPerform(#selector(A.showTableHealth(_:)))
        workspace.treeSelection = nil
        let model = controller.openRedshiftHealth(of: "dev", on: open)
        let thrown = (try? model.start(.vacuum(RedshiftHealthVacuumOptions()), statements: ["VACUUM FULL"], title: "VACUUM FULL")) == nil
        check("redshift health read-only: on a read-only connection Table Health reads but runs no maintenance, and the menu bar’s commands are off",
              refused && model.changeRefusal?.contains("read-only") == true && thrown && model.jobs.isEmpty,
              model.changeRefusal ?? "no refusal")
        workspace.closeTabs { $0.model === model }
        await app.library.delete([saved.id])
    }

    // MARK: Helpers

    /// The list in `window` whose header starts with `titles`, once it shows (up to 3 seconds).
    private static func redshiftHealthList(_ titles: [String], in window: NSWindow?) async -> NSTableView? {
        func lists(in view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(lists) }
        var found: NSTableView?
        _ = await waitFor(3) {
            found = window?.contentView.flatMap { content in
                lists(in: content).first { $0.headerView != nil && Array($0.tableColumns.map(\.title).prefix(titles.count)) == titles }
            }
            return found != nil
        }
        return found
    }

    /// Notes the columns of the list headed `titles` that a click on the header doesn't sort by.
    private static func noteRedshiftHealthSortable(_ list: String, _ titles: [String], in window: NSWindow?) async {
        guard let table = await redshiftHealthList(titles, in: window) else {
            unsortedRedshiftHealthColumns.append("\(list): no list headed “\(titles.joined(separator: ", "))”")
            return
        }
        unsortedRedshiftHealthColumns += table.tableColumns.filter { !$0.title.isEmpty && $0.sortDescriptorPrototype == nil }.map { "\(list) ▸ \($0.title)" }
    }

    /// Closes the review and form sheets left open.
    private static func redshiftHealthCloseSheets(_ window: NSWindow?) async {
        if let review = RelationalChangeState.shown { review.close() }
        if let flow = RelationalFormFlow.shown { flow.close() }
        while let window, let sheet = window.attachedSheet { window.endSheet(sheet) }
        _ = await waitFor { window?.attachedSheet == nil }
    }
}
#endif
