#if DEBUG
import AppKit
import PuggleDBKit

/// The Plans area's self-test checks: `checkSQLServerPlans` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerPlansOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver plans: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`).
extension SelfTest {
    static func checkSQLServerPlans(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session, let support = connection.planSupport else {
            check("sqlserver plans: the real server's connection shows plans", false)
            return
        }
        let workspace = controller.workspace
        let plans = workspace.plans
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let intervalBefore = plans.liveInterval
        plans.liveInterval = .milliseconds(400)
        let table = "dbo.puggledb_t_plans"
        let storeDatabase = "puggledb_t_plans_qs"
        defer {
            plans.liveInterval = intervalBefore
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            workspace.treeSelection = .connection(connection.id)
        }
        do {
            _ = try await session.execute("""
                IF OBJECT_ID(N'\(table)') IS NOT NULL DROP TABLE \(table);
                CREATE TABLE \(table) (id int IDENTITY PRIMARY KEY, grp int NOT NULL, amount decimal(10,2) NOT NULL, note nvarchar(100) NULL);
                INSERT INTO \(table) (grp, amount, note)
                SELECT TOP (20000) ABS(CHECKSUM(NEWID())) % 50, ABS(CHECKSUM(NEWID())) % 10000 / 100.0, N'x'
                FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
                """, in: "tempdb")
        } catch {
            check("sqlserver plans: a table for the plans' checks is made in tempdb", false, error.localizedDescription)
            return
        }
        defer { Task { _ = try? await session.execute("IF OBJECT_ID(N'\(table)') IS NOT NULL DROP TABLE \(table);", in: "tempdb") } }
        let console = workspace.openConsole(in: connection, database: "tempdb")
        guard let own = try? await session.openConnection(to: "tempdb") else {
            check("sqlserver plans: a console's own connection opens on the real server", false)
            return
        }
        defer { Task { await own.close() } }

        // MARK: Estimated and actual plans
        let select = "SELECT grp, SUM(amount) AS total FROM \(table) WHERE grp = 7 GROUP BY grp"
        let estimated = await plans.explain(select, analyze: false, for: console, on: own)
        let statement = estimated.plan?.statements.first
        let reads = statement?.nodes.contains { $0.object?.contains("puggledb_t_plans") == true } == true
        check("sqlserver plans: the real server's estimated plan of a query reads its table, and doesn't run it",
              estimated.phase == .made && !estimated.isActual && reads && statement?.nodes.allSatisfy { $0.actualRows == nil } == true,
              "\(estimated.phase)")
        if let missing = statement?.missingIndexes.first {
            check("sqlserver plans: the index the real plan misses comes with a named CREATE INDEX",
                  missing.createStatement.hasPrefix("CREATE NONCLUSTERED INDEX [IX_puggledb_t_plans_grp] ON [dbo].[puggledb_t_plans] ([grp])"),
                  missing.createStatement)
        }
        let actual = await plans.explain(select, analyze: true, for: console, on: own)
        check("sqlserver plans: the real server's actual plan has each operator's rows and time, and was rolled back",
              actual.phase == .made && actual.isActual && actual.rolledBack && actual.plan?.root?.actualRows != nil
                  && actual.plan?.statements.first?.executionTime != nil,
              "\(actual.phase)")
        let update = "UPDATE \(table) SET note = N'changed' WHERE id = 1"
        let changed = await plans.explain(update, analyze: true, for: console, on: own)
        let note = (try? await session.query("SELECT note FROM \(table) WHERE id = 1", in: "tempdb"))?.rows.first?.first ?? nil
        let status = await own.transactionStatus
        check("sqlserver plans: an UPDATE's actual plan changes nothing, and leaves the console's connection out of a transaction",
              changed.phase == .made && changed.plan?.statements.first?.kind == "UPDATE" && note == "x" && status == .idle,
              "\(changed.phase), note \(note ?? "nil"), \(status)")

        // MARK: A temporary table
        // SQL Server 2022 and later plan the statements on a temporary table the batch makes, without making it; older
        // servers refuse, and the failure offers the actual plan instead (`SQLServerShowplan.problem(with:sql:)`).
        let temp = "CREATE TABLE #puggledb_t_recent (id int PRIMARY KEY); INSERT INTO #puggledb_t_recent (id) SELECT TOP (10) id FROM \(table); SELECT COUNT(*) FROM #puggledb_t_recent"
        let tempPlan = await plans.explain(temp, analyze: false, for: console, on: own)
        let plansTemporaryTables = (connection.sqlServerInfo?.majorVersion ?? 0) >= 16
        let kinds = tempPlan.plan?.statements.map(\.kind) ?? []
        var offers = false
        if case .failed(let message, let offered) = tempPlan.phase { offers = offered && message.contains("#puggledb_t_recent") }
        let planned = tempPlan.phase == .made && !tempPlan.isActual && kinds == ["CREATE TABLE", "INSERT", "SELECT"]
            && tempPlan.plan?.statements.dropFirst().allSatisfy { $0.root != nil } == true
        check("sqlserver plans: the real server's estimated plan of a batch that makes its own temporary table plans the statements that use it "
              + "(SQL Server 2022 and later), or offers the actual plan instead",
              plansTemporaryTables ? planned : offers, "\(tempPlan.phase), \(kinds)")
        // The actual plan, made again in place: until it's made, the document still holds the estimated one.
        tempPlan.makeAgain(analyze: true)
        let recovered = await waitFor(30) {
            if case .failed = tempPlan.phase { return true }
            return tempPlan.phase == .made && tempPlan.isActual
        }
        let gone = (try? await own.query("SELECT OBJECT_ID(N'tempdb..#puggledb_t_recent') AS id"))?.rows.first?.first ?? nil
        check("sqlserver plans: …whose actual plan runs in a transaction that's rolled back, taking the temporary table with it",
              recovered && tempPlan.phase == .made && tempPlan.rolledBack && tempPlan.plan?.statements.contains { $0.kind == "SELECT" } == true && gone == nil,
              "\(tempPlan.phase), \(tempPlan.plan?.statements.map(\.kind) ?? []), table \(gone ?? "gone")")

        // MARK: A run with its actual plan, and the plan cache
        plans.setIncludesActualPlan(true, for: console)
        let around = plans.batchesAroundRun(for: console)
        var results: [RelationalResult] = []
        do {
            for batch in around.before { _ = try await own.execute(batch) }
            plans.runStarted(for: console, on: own, batch: select)
            results = try await own.execute(select)
            for batch in around.after { _ = try await own.execute(batch) }
        } catch {
            check("sqlserver plans: a run with Include Actual Plan runs on the real server", false, error.localizedDescription)
        }
        let rest = await plans.runFinished(for: console, results: results)
        check("sqlserver plans: a real run's actual plan is taken out of its results and becomes the console's plan",
              results.count == 2 && rest.count == 1 && plans.plan(for: console)?.isActual == true && plans.plan(for: console)?.rolledBack == false,
              "\(results.count) results")
        plans.setIncludesActualPlan(false, for: console)
        let cachedRow = try? await session.query("""
            SELECT TOP (1) CONVERT(varchar(130), s.plan_handle, 1) AS handle, s.statement_start_offset, s.statement_end_offset
            FROM sys.dm_exec_query_stats AS s CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
            CROSS APPLY sys.dm_exec_text_query_plan(s.plan_handle, s.statement_start_offset, s.statement_end_offset) AS p
            WHERE t.text LIKE N'%puggledb_t_plans%' AND t.text LIKE N'%GROUP BY%grp%' AND t.text NOT LIKE N'%dm_exec_query_stats%'
              AND p.query_plan LIKE N'%<RelOp%'
            ORDER BY s.last_execution_time DESC
            """, in: "tempdb")
        if let row = cachedRow?.rows.first, let handle = cachedRow?.value("handle", in: row) {
            let start = cachedRow?.value("statement_start_offset", in: row).flatMap { Int($0) } ?? 0
            let end = cachedRow?.value("statement_end_offset", in: row).flatMap { Int($0) } ?? -1
            let cached = try? await SQLServerPlanSources.cachedPlan(handle: handle, statementStart: start, statementEnd: end, in: "tempdb", session: session)
            check("sqlserver plans: the plan cache's plan of the query is read by its plan handle", cached?.root != nil)
        } else {
            check("sqlserver plans: the plan cache's plan of the query is read by its plan handle", false, "the query isn’t in the plan cache")
        }

        // MARK: Files and comparing
        if let plan = actual.plan {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB live self-test \(UUID().uuidString).sqlplan")
            defer { try? FileManager.default.removeItem(at: url) }
            let saved = RelationalPlanDocument(title: "Live Self-Test", plan: plan, support: support, connection: connection)
            try? controller.savePlan(saved, to: url)
            let reopened = try? support.plan(fromFile: (try? Data(contentsOf: url)) ?? Data())
            check("sqlserver plans: a real plan saved as a .sqlplan file opens again the same",
                  reopened?.statements.count == plan.statements.count && reopened?.nodes.count == plan.nodes.count && reopened?.isActual == true)
        }
        _ = try? await session.execute("CREATE INDEX puggledb_t_plans_grp ON \(table) (grp) INCLUDE (amount);", in: "tempdb")
        let scan = await plans.explain("SELECT grp, SUM(amount) AS total FROM \(table) WITH (INDEX(1)) WHERE grp = 7 GROUP BY grp", analyze: false, for: console, on: own).plan
        let seek = await plans.explain(select, analyze: false, for: console, on: own).plan
        if let left = scan?.statements.first, let right = seek?.statements.first {
            let matches = support.compare(left, right, ignoringDatabase: true)
            check("sqlserver plans: two real plans of a query, a scan and a seek, match where they read the same table",
                  !matches.isEmpty && right.nodes.contains { $0.physicalOperation == "Index Seek" }, "\(matches)")
        } else {
            check("sqlserver plans: two real plans of a query, a scan and a seek, match where they read the same table", false)
        }

        // MARK: Live Query Statistics
        // A query that runs until it's stopped: the condition on every row keeps the optimizer from counting the cross
        // join by multiplying each side's count, which answers at once.
        let slow = "SELECT COUNT_BIG(*) AS n FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b CROSS JOIN sys.all_objects AS c "
            + "WHERE CHECKSUM(a.object_id, b.object_id, c.object_id) <> 0 OPTION (MAXDOP 1)"
        plans.setIncludesLiveStatistics(true, for: console)
        plans.runStarted(for: console, on: own, batch: slow)
        let running = Task { try? await own.execute(slow) }
        let live = plans.plan(for: console)
        let watched = await waitFor(30) { live?.live?.state == .running && live?.plan != nil && (live?.live?.operators.values.contains { $0.actualRows > 0 } ?? false) }
        check("sqlserver plans: Live Query Statistics reads the real server's running query on a second connection, its operators' rows growing",
              watched, "\(String(describing: live?.live))")
        await own.cancel()
        _ = await running.value
        _ = await plans.runFinished(for: console, results: [])
        check("sqlserver plans: …and stops when the run ends", live?.live?.isWatching == false)
        plans.setIncludesLiveStatistics(false, for: console)

        if let other = try? await session.openConnection(to: "tempdb"), let sessionID = support.sessionID(of: other) {
            let busy = Task { try? await other.execute(slow) }
            try? await Task.sleep(for: .milliseconds(300))
            let tab = controller.watchLivePlan(sessionID: sessionID, database: "tempdb", in: connection)
            let seen = await waitFor(30) { tab?.document.live?.state == .running && tab?.document.plan != nil }
            check("sqlserver plans: another session's running query is watched live in a tab of its own", seen, "\(String(describing: tab?.document.live))")
            if let tab { workspace.closeTab(workspace.tab(of: tab)?.id ?? UUID()) }
            await other.cancel()
            _ = await busy.value
            await other.close()
        }

        // MARK: Query Store
        do {
            _ = try await session.execute("""
                IF DB_ID(N'\(storeDatabase)') IS NOT NULL BEGIN ALTER DATABASE [\(storeDatabase)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [\(storeDatabase)]; END;
                CREATE DATABASE [\(storeDatabase)];
                """, in: "master")
            _ = try await session.execute("ALTER DATABASE [\(storeDatabase)] SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);", in: "master")
            _ = try await session.execute("""
                CREATE TABLE dbo.puggledb_t_kept (id int PRIMARY KEY, grp int NOT NULL);
                INSERT INTO dbo.puggledb_t_kept (id, grp) SELECT TOP (500) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 1 FROM sys.all_columns;
                """, in: storeDatabase)
            _ = try await session.execute("SELECT COUNT(*) FROM dbo.puggledb_t_kept WHERE grp = 1", in: storeDatabase)
            _ = try await session.execute("EXEC sys.sp_query_store_flush_db;", in: storeDatabase)
            let queries = try await support.storedQueries(matching: "puggledb_t_kept", in: storeDatabase, session: session)
            var kept: [RelationalStoredPlan] = []
            var plan: RelationalPlan?
            for query in queries where kept.isEmpty {
                kept = try await support.storedPlans(of: query.id, in: storeDatabase, session: session)
            }
            if let first = kept.first { plan = try await support.storedPlan(first.id, in: storeDatabase, session: session) }
            check("sqlserver plans: Query Store's queries, their plans and a plan's showplan are read", !queries.isEmpty && !kept.isEmpty && plan?.root != nil,
                  "\(queries.count) queries, \(kept.count) plans")
        } catch {
            check("sqlserver plans: Query Store's queries, their plans and a plan's showplan are read", false, error.localizedDescription)
        }
        _ = try? await session.execute("""
            IF DB_ID(N'\(storeDatabase)') IS NOT NULL BEGIN ALTER DATABASE [\(storeDatabase)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [\(storeDatabase)]; END;
            """, in: "master")
    }

    // MARK: On the sample

    static func checkSQLServerPlansOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session, let support = connection.planSupport, let nsWindow = controller.window else {
            check("sqlserver plans: the sample connection shows plans", false)
            return
        }
        let workspace = controller.workspace
        let plans = workspace.plans
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let intervalBefore = plans.liveInterval
        plans.liveInterval = .milliseconds(120)
        defer {
            plans.liveInterval = intervalBefore
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            workspace.treeSelection = .connection(connection.id)
        }
        check("sqlserver plans: a SQL Server connection's dialect shows plans, saved as .sqlplan files",
              support.planFileExtension == "sqlplan" && support.planSourceName == "XML" && support.storedPlansName == "Query Store")
        checkPlanSymbols()

        // MARK: A console's estimated and actual plans
        let console = workspace.openConsole(in: connection, database: "pugshop", script: SampleSQLServerPlans.joinSQL)
        guard let own = try? await session.openConnection(to: "pugshop") else {
            check("sqlserver plans: a console's own connection opens", false)
            return
        }
        defer { Task { await own.close() } }
        let ownID = support.sessionID(of: own) ?? -1
        /// What the console's own connection was sent since the recorder was cleared.
        func sent() -> [String] { SampleSQLServer.recorder.requests.filter { $0.processID == ownID }.map(\.sql) }
        SampleSQLServer.recorder.clear()
        let estimated = await plans.explain(SampleSQLServerPlans.joinSQL, analyze: false, for: console, on: own)
        let join = estimated.plan?.statements.first
        check("sqlserver plans: Show Estimated Plan makes a console's plan on its own connection: SHOWPLAN_XML on, the batch, off",
              estimated.phase == .made && estimated.isActual == false && join?.root?.operation == "Sort" && plans.plan(for: console) === estimated
                  && sent().map(SampleSQLServerData.key) == ["set showplan_xml on", SampleSQLServerData.key(SampleSQLServerPlans.joinSQL), "set showplan_xml off"],
              "\(estimated.phase) · " + sent().joined(separator: " | "))
        let missing = join?.missingIndexes.first
        check("sqlserver plans: …with the index it misses, named, keys before INCLUDE columns",
              join?.missingIndexes.count == 1 && missing?.createStatement == "CREATE NONCLUSTERED INDEX [IX_Orders_Total] ON [dbo].[Orders] ([Total]) INCLUDE ([CustomerID], [OrderedAt]);",
              missing?.createStatement ?? "none")
        if let missing {
            let script = support.missingIndexScript(missing)
            controller.openMissingIndex(missing, from: estimated)
            check("sqlserver plans: Open in Console puts the missing index's script in a new console on its database",
                  workspace.selectedTab?.console?.database == "pugshop" && workspace.selectedTab?.console?.script == script && script.contains("61.8%"),
                  workspace.selectedTab?.console?.script ?? "")
            workspace.selectedTab.map { workspace.removeTab($0.id) }
        }

        SampleSQLServer.recorder.clear()
        let actual = await plans.explain(SampleSQLServerPlans.joinSQL, analyze: true, for: console, on: own)
        let joinActual = actual.plan
        check("sqlserver plans: Show Actual Plan runs the batch in a transaction that's rolled back, with each operator's counters",
              actual.phase == .made && actual.isActual && actual.rolledBack && joinActual?.root?.actualRows == 380 && actual === estimated
                  && sent().first == "BEGIN TRANSACTION" && sent().last == "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION",
              sent().joined(separator: " | "))
        _ = try? await own.execute("BEGIN TRANSACTION")
        SampleSQLServer.recorder.clear()
        let kept = await plans.explain(SampleSQLServerPlans.joinSQL, analyze: true, for: console, on: own)
        var keptProblem = ""
        if case .failed(let message, _) = kept.phase { keptProblem = message }
        let stillOpen = await own.transactionStatus == .inTransaction
        check("sqlserver plans: an actual plan inside a console's open transaction runs behind a savepoint it rolls back to, and the transaction stays open",
              kept.phase == .made && kept.rolledBack && kept.plan?.root?.actualRows == 380 && stillOpen
                  && sent().contains("SAVE TRANSACTION puggledb_plan") && sent().last == "ROLLBACK TRANSACTION puggledb_plan",
              keptProblem + " · " + sent().joined(separator: " | "))
        _ = try? await own.execute("ROLLBACK TRANSACTION")

        // MARK: A temporary table, and a batch's statements
        let temp = await plans.explain(SampleSQLServerPlans.tempTableSQL, analyze: false, for: console, on: own)
        var offers = false
        var message = ""
        if case .failed(let text, let offered) = temp.phase {
            offers = offered
            message = text
        }
        check("sqlserver plans: an estimated plan of a batch that makes its own temporary table says why it fails, and offers the actual plan",
              offers && message.contains("#recent") && temp.canMakeAgain, message)
        temp.makeAgain(analyze: true)
        check("sqlserver plans: …whose actual plan, rolled back, has the INSERT's and the SELECT's statements",
              await waitFor(5) { temp.phase == .made } && temp.plan?.statements.map(\.kind) == ["INSERT", "SELECT"] && temp.rolledBack,
              "\(temp.phase)")

        let batch = await plans.explain(SampleSQLServerPlans.batchSQL, analyze: false, for: console, on: own)
        let shares = batch.plan?.statements.compactMap(\.costShare) ?? []
        check("sqlserver plans: a batch's plan has every statement, each with its share of the estimated cost, and opens on the first with a plan",
              batch.plan?.statements.count == 3 && batch.plan?.statements.first?.root == nil && batch.statementIndex == 1 && shares.count == 2
                  && abs(shares.reduce(0, +) - 1) < 0.001 && (shares.first ?? 0) > 0.5,
              "\(shares)")

        // MARK: The diagram's layout and labels
        await checkPlanLayout(estimated: join, actual: joinActual?.statements.first, support: support)
        checkPlanCanvas(support: support, connection: connection, plan: joinActual)

        // MARK: Include Actual Plan and runs
        if let consoleTab = workspace.tab(of: console) { workspace.selectedTabID = consoleTab.id }
        check("sqlserver plans: Include Actual Plan and Include Live Query Statistics work on the console in front",
              isEnabled(#selector(RelationalWindowController.toggleActualPlan(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.toggleLiveQueryStatistics(_:)), in: nsWindow))
        _ = (nsWindow.firstResponder ?? nsWindow).tryToPerform(#selector(RelationalWindowController.toggleActualPlan(_:)), with: nil)
        let item = NSMenuItem(title: "Include Actual Plan", action: #selector(RelationalWindowController.toggleActualPlan(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(item)
        let around = plans.batchesAroundRun(for: console)
        check("sqlserver plans: …Include Actual Plan is checked for that console, which then runs SET STATISTICS XML around its runs",
              plans.includesActualPlan(console) && item.state == .on && around.before == ["SET STATISTICS XML ON"] && around.after == ["SET STATISTICS XML OFF"],
              "\(around)")
        _ = try? await own.execute("SET STATISTICS XML ON")
        let results = (try? await own.execute(SampleSQLServerPlans.joinSQL)) ?? []
        _ = try? await own.execute("SET STATISTICS XML OFF")
        plans.runStarted(for: console, on: own, batch: SampleSQLServerPlans.joinSQL)
        let rest = await plans.runFinished(for: console, results: results)
        let runPlan = plans.plan(for: console)
        check("sqlserver plans: a run's plans are taken out of its results and become the console's actual plan",
              results.count == 2 && plans.isPlanResult(results.last?.columns ?? [], for: console) && rest.count == 1 && rest.first?.rows.count == 3
                  && runPlan?.isActual == true && runPlan?.plan?.root?.actualRows == 380 && runPlan?.canMakeAgain == true,
              "\(results.count) results, \(rest.count) left")
        controller.toggleActualPlan(nil)
        check("sqlserver plans: …and Include Actual Plan turns off again", !plans.includesActualPlan(console) && plans.batchesAroundRun(for: console).before.isEmpty)

        // MARK: Live Query Statistics
        controller.toggleLiveQueryStatistics(nil)
        plans.runStarted(for: console, on: own, batch: SampleSQLServerPlans.parallelSQL)
        let live = plans.plan(for: console)
        let running = await waitFor(5) { live?.live?.state == .running && live?.plan?.root?.operation == "Parallelism (Gather Streams)" }
        check("sqlserver plans: Include Live Query Statistics reads the running query on a second connection, and its plan shows how far each operator has got",
              running && (live?.live?.operators[7]?.actualRows ?? 0) > 0 && live?.live?.operators[7]?.state == .running && live?.live?.overallProgress != nil,
              "\(String(describing: live?.live))")
        let finished = await waitFor(5) { live?.live?.isWatching == false }
        check("sqlserver plans: …until the query ends, when every operator is done",
              finished && live?.live?.state == .finished && live?.live?.operators.values.allSatisfy { $0.state == .finished } == true,
              "\(String(describing: live?.live?.state))")
        _ = await plans.runFinished(for: console, results: [])
        controller.toggleLiveQueryStatistics(nil)
        check("sqlserver plans: …and turns off again", !plans.includesLiveStatistics(console))

        // MARK: The console's ways in
        if let joinActual {
            let opened = workspace.openPlan(joinActual, title: "Actual Plan", in: connection, rolledBack: true, batch: SampleSQLServerPlans.joinSQL,
                                            database: "pugshop")
            check("sqlserver plans: openPlan opens a plan a console made in a tab of its own, rolled back, which can make it again",
                  workspace.selectedTab?.model === opened && opened.tabTitle == "Actual Plan" && opened.plan.isActual && opened.document.rolledBack
                      && opened.document.phase == .made && opened.document.canMakeAgain && opened.document.database == "pugshop")
        }
        let bare = workspace.openPlan(RelationalPlan(statements: [RelationalPlanStatement(id: 1, text: "SET NOCOUNT ON", kind: "SET")]), title: "Bare Plan",
                                      in: connection)
        check("sqlserver plans: …a plan without operators or the server's text opens too, and can't be saved or made again",
              bare.document.phase == .made && bare.document.statement?.root == nil && bare.document.fileData == nil && !bare.document.canMakeAgain)
        if let consoleTab = workspace.tab(of: console) { workspace.selectedTabID = consoleTab.id }
        let shown = await plans.showPlan(of: SampleSQLServerPlans.joinSQL, analyze: false, for: console, on: own)
        let shownAgain = await plans.showPlan(of: SampleSQLServerPlans.joinSQL, analyze: true, for: console, on: own)
        check("sqlserver plans: a console can show its plan in one tab of its own, made again there the next time",
              shown != nil && shown === shownAgain && shownAgain?.document === plans.plan(for: console) && shownAgain?.document.isActual == true
                  && shownAgain?.document.live == nil && workspace.selectedTab?.model === shownAgain)

        // MARK: Plan tabs, the inspector and the menus
        let fresh = await plans.explain(SampleSQLServerPlans.joinSQL, analyze: false, for: console, on: own)
        guard let tab = controller.openInNewTab(fresh) else {
            check("sqlserver plans: a console's plan opens in a tab of its own", false)
            return
        }
        let document = tab.document
        check("sqlserver plans: a console's plan opens in a tab of its own, a copy that can be made again",
              workspace.selectedTab?.model === tab && document !== fresh && document.plan == fresh.plan && document.canMakeAgain
                  && plans.frontDocument === document)
        check("sqlserver plans: the inspector has a Plan pane", workspace.inspector.panes.contains { $0.id == RelationalPlansArea.propertiesPaneID })
        document.selectedNodeID = 1
        check("sqlserver plans: choosing an operator gives the inspector its properties and what it does",
              document.selectedNode?.operation == "Hash Match (Inner Join)" && support.operatorDescription(of: document.selectedNode!)?.isEmpty == false
                  && document.selectedNode?.properties.contains { $0.name == "Hash Keys Probe" } == true)
        let probe = document.selectedNode?.properties.filter { RelationalPlanProperties.matches($0, "customerid") }.map(\.name) ?? []
        check("sqlserver plans: the inspector's search finds properties by their values", probe.contains("Hash Keys Build") && probe.contains("Hash Keys Probe"),
              probe.joined(separator: ", "))
        _ = (nsWindow.firstResponder ?? nsWindow).tryToPerform(#selector(RelationalWindowController.showPlanTree(_:)), with: nil)
        let treeItem = NSMenuItem(title: "", action: #selector(RelationalWindowController.showPlanTree(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(treeItem)
        check("sqlserver plans: View ▸ Show Plan as Tree shows the plan in front as a tree, and says so", document.mode == .tree && treeItem.state == .on)
        controller.showPlanSource(nil)
        document.prepareSource()
        check("sqlserver plans: View ▸ Show Plan XML lays out the plan's XML an element a line",
              await waitFor(5) { document.readableSource != nil } && document.readableSource?.contains("\n  <BatchSequence>") == true)
        controller.showPlanDiagram(nil)
        check("sqlserver plans: a plan tab makes its plan again with Show Estimated Plan and Show Actual Plan",
              isEnabled(#selector(RelationalWindowController.explainQuery(_:)), in: nsWindow) && isEnabled(#selector(RelationalWindowController.explainAnalyze(_:)), in: nsWindow)
                  && isEnabled(#selector(RelationalWindowController.savePlanFile(_:)), in: nsWindow) && isEnabled(#selector(RelationalWindowController.comparePlans(_:)), in: nsWindow))
        controller.explainAnalyze(nil)
        check("sqlserver plans: …Show Actual Plan in the tab runs it again for its actual plan",
              await waitFor(5) { document.phase == .made && document.isActual } && document.rolledBack, "\(document.phase)")

        // MARK: Plan files
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB self-test \(UUID().uuidString).sqlplan")
        defer { try? FileManager.default.removeItem(at: url) }
        let standalone = RelationalPlanDocument(title: "Self-Test Plan", plan: document.plan, support: support, connection: connection)
        do {
            try controller.savePlan(standalone, to: url)
            let saved = try String(contentsOf: url, encoding: .utf8)
            check("sqlserver plans: Save Plan As… writes a .sqlplan file other tools open", saved.hasPrefix("<?xml version=\"1.0\" encoding=\"utf-8\"?>")
                  && saved.contains("<ShowPlanXML") && standalone.fileURL == url)
        } catch {
            check("sqlserver plans: Save Plan As… writes a .sqlplan file other tools open", false, error.localizedDescription)
        }
        let tabsBeforeOpening = workspace.tabs.count
        controller.openPlanFile(at: url, in: connection)
        let opened = await waitFor(5) { workspace.tabs.count == tabsBeforeOpening + 1 }
        let fileTab = workspace.selectedTab?.model as? RelationalPlanTabModel
        check("sqlserver plans: Open Plan File… opens a saved plan in a tab named after its file",
              opened && fileTab?.title == url.lastPathComponent && fileTab?.document.plan?.isActual == true && fileTab?.document.plan?.statements.count == 1,
              fileTab?.title ?? "none")
        controller.openPlanFile(at: url, in: connection)
        try? await Task.sleep(for: .milliseconds(200))
        check("sqlserver plans: …and opening it again brings its tab forward", workspace.tabs.count == tabsBeforeOpening + 1)
        let utf16 = (try? support.plan(fromFile: Data([0xFF, 0xFE]) + (SampleSQLServerPlans.joinPlan(actual: false).data(using: .utf16LittleEndian) ?? Data())))
        check("sqlserver plans: plan files saved as UTF-16 open too", utf16?.root?.operation == "Sort")
        var garbage = ""
        do { _ = try support.plan(fromText: "<html>not a plan</html>") } catch { garbage = error.localizedDescription }
        check("sqlserver plans: text that isn't a plan says so in a sentence", garbage.hasPrefix("This isn’t a SQL Server plan"), garbage)

        // MARK: Comparing, Query Store and the plan cache
        await checkPlanComparison(controller: controller, connection: connection, support: support, session: session)
        let cached = try? await SQLServerPlanSources.cachedPlan(handle: SampleSQLServerPlans.cachedPlanHandle, in: "pugshop", session: session)
        check("sqlserver plans: a cached plan is read by its plan handle", cached?.root?.operation == "Sort")
        controller.openCachedPlan(handle: SampleSQLServerPlans.cachedPlanHandle, database: "pugshop", in: connection)
        check("sqlserver plans: …and opens in a tab of its own",
              await waitFor(5) { (workspace.selectedTab?.model as? RelationalPlanTabModel)?.title == "Cached Plan" })
        controller.openPlan(text: SampleSQLServerPlans.seekPlan, title: "Pasted Plan", in: connection, database: "pugshop")
        check("sqlserver plans: a showplan from a result's cell opens in a tab of its own",
              await waitFor(5) { (workspace.selectedTab?.model as? RelationalPlanTabModel)?.title == "Pasted Plan" })

        // MARK: A running session's plan
        if let watched = controller.watchLivePlan(sessionID: SampleSQLServerPlans.screenshotSessionID, database: "pugshop", in: connection) {
            check("sqlserver plans: a running session's plan is watched live in a tab of its own",
                  await waitFor(5) { watched.document.live?.state == .running && watched.document.plan != nil } && watched.tabSymbol == "waveform.path.ecg")
            workspace.closeTab(workspace.tab(of: watched)?.id ?? UUID())
            check("sqlserver plans: …and closing the tab stops watching", watched.document.live?.isWatching == false)
        } else {
            check("sqlserver plans: a running session's plan is watched live in a tab of its own", false)
        }
    }

    /// Every SF Symbol the plan views draw exists.
    private static func checkPlanSymbols() {
        let names = Set(SQLServerDialect.icons.values).union(["doc.text.magnifyingglass", "square.and.pencil", "arrow.triangle.branch",
                                                               "chevron.left.forwardslash.chevron.right", "exclamationmark.triangle.fill",
                                                               "exclamationmark.octagon.fill", "arrow.left.arrow.right.circle.fill", "waveform.path.ecg",
                                                               "minus.magnifyingglass", "plus.magnifyingglass", "1.magnifyingglass",
                                                               "arrow.up.left.and.down.right.magnifyingglass", "macwindow.badge.plus", "rectangle.split.2x1",
                                                               "rectangle.split.1x2", "square.and.arrow.down", "lightbulb.fill", "stopwatch",
                                                               "list.bullet.indent", "point.3.connected.trianglepath.dotted", "arrow.uturn.backward.circle.fill"])
        let missing = names.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }.sorted()
        check("sqlserver plans: every operator's icon and every badge is an SF Symbol this Mac has", missing.isEmpty, missing.joined(separator: ", "))
    }

    /// The diagram reads right to left, inputs below one another, arrows as wide as their rows; and its labels.
    private static func checkPlanLayout(estimated: RelationalPlanStatement?, actual: RelationalPlanStatement?, support: any RelationalPlanSupport) async {
        guard let estimated, let actual else {
            check("sqlserver plans: the diagram lays out the join's plan", false)
            return
        }
        let layout = RelationalPlanLayout(statement: estimated, lines: 3)
        let statementNode = layout.node(RelationalPlanLayout.statementNodeID)
        let sort = layout.node(0)
        let hash = layout.node(1)
        let customers = layout.node(2)
        let orders = layout.node(3)
        check("sqlserver plans: the diagram reads right to left: the statement, then each operator's inputs to its right, the first on its row",
              layout.nodes.count == 5 && layout.edges.count == 4 && (statementNode?.frame.minX ?? 1) < (sort?.frame.minX ?? 0)
                  && (sort?.frame.minX ?? 1) < (hash?.frame.minX ?? 0) && (hash?.frame.minX ?? 1) < (customers?.frame.minX ?? 0)
                  && customers?.frame.minX == orders?.frame.minX && customers?.frame.minY == hash?.frame.minY && (orders?.frame.minY ?? 0) > (customers?.frame.minY ?? 0)
                  && layout.size.width >= (orders?.frame.maxX ?? 0) && layout.size.height >= (orders?.frame.maxY ?? 0))
        let arrow = layout.edges.first { $0.from == 3 }
        check("sqlserver plans: arrows run from an input's icon into the icon of the operator it feeds",
              arrow?.to == 1 && arrow?.points.first?.x == orders?.iconFrame.minX && (arrow?.points.last?.x ?? 0) > (hash?.iconFrame.maxX ?? 1) - 1
                  && (arrow?.points.last?.x ?? 99) <= (hash?.iconFrame.maxX ?? 0) + 2)
        check("sqlserver plans: an arrow is wider the more rows it carries, from 1 point to at most 9",
              RelationalPlanNodeText.arrowWidth(rows: 0) == 1 && RelationalPlanNodeText.arrowWidth(rows: 400) < RelationalPlanNodeText.arrowWidth(rows: 250_000)
                  && RelationalPlanNodeText.arrowWidth(rows: 1e12) == 9)
        let hashNode = estimated.nodes.first { $0.id == 1 }
        let customersNode = estimated.nodes.first { $0.id == 2 }
        let share = hashNode.flatMap { RelationalPlanNodeText.costShare($0, of: estimated.root?.estimatedCost) }
        check("sqlserver plans: an operator is labeled with its name, what it reads (or its logical operation) and its share of the cost",
              hashNode.map(RelationalPlanNodeText.title) == "Hash Match" && hashNode.flatMap(RelationalPlanNodeText.subtitle) == "(Inner Join)"
                  && customersNode.flatMap(RelationalPlanNodeText.subtitle) == "Customers.PK_Customers" && RelationalPlanNodeText.cost(share) == "Cost: 62%",
              RelationalPlanNodeText.cost(share))
        let actualHash = actual.nodes.first { $0.id == 1 }
        check("sqlserver plans: in an actual plan an operator shows its rows found of those expected, and its own time",
              actualHash.flatMap { RelationalPlanNodeText.actualOfEstimated($0, live: nil) } == "380 of 420 (90%)"
                  && actualHash.flatMap { RelationalPlanNodeText.time($0, live: nil) } != nil,
              actualHash.flatMap { RelationalPlanNodeText.actualOfEstimated($0, live: nil) } ?? "none")
        check("sqlserver plans: SQL Server's operators have SF Symbols, by their icon keys",
              actual.nodes.compactMap { support.iconName(of: $0) }.count == actual.nodes.count && support.iconName(of: actualHash!) == "number")
    }

    /// The canvas draws, lets VoiceOver press every operator, and moves its choice with the arrow keys.
    private static func checkPlanCanvas(support: any RelationalPlanSupport, connection: RelationalOpenConnection, plan: RelationalPlan?) {
        guard let plan else { return }
        let document = RelationalPlanDocument(title: "Self-Test", plan: plan, support: support, connection: connection)
        let canvas = RelationalPlanCanvas(document: document)
        canvas.start()
        defer { canvas.stop() }
        let elements = canvas.accessibilityChildren() ?? []
        let labels = elements.compactMap { ($0 as? NSAccessibilityElement).flatMap { accessibilityText("accessibilityLabel", of: $0) } }
        check("sqlserver plans: each operator in the diagram is an accessibility element VoiceOver can press, labeled as drawn",
              elements.count == 5 && labels.contains { $0.hasPrefix("Hash Match, (Inner Join), Cost: 62%") }, labels.joined(separator: " | "))
        func press(_ key: NSEvent.SpecialKey, code: UInt16) {
            let character = String(Character(UnicodeScalar(UInt16(key.rawValue))!))
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: character,
                                            charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) {
                canvas.keyDown(with: event)
            }
        }
        press(.rightArrow, code: 124)
        let first = document.selectedNodeID
        press(.rightArrow, code: 124)
        press(.rightArrow, code: 124)
        let input = document.selectedNodeID
        press(.downArrow, code: 125)
        let below = document.selectedNodeID
        press(.leftArrow, code: 123)
        check("sqlserver plans: the arrow keys move along the diagram: → to an operator's first input, ↓ down its column, ← to what it feeds",
              first == 0 && input == 2 && below == 3 && document.selectedNodeID == 1, "\(String(describing: first)), \(String(describing: input)), \(String(describing: below))")
        let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)
        if let rep { canvas.cacheDisplay(in: canvas.bounds, to: rep) }
        check("sqlserver plans: the diagram draws the whole plan", rep != nil && canvas.bounds.width > 600 && canvas.bounds.height > 150, "\(canvas.bounds)")
    }

    /// Two plans compared: their matching regions colored alike, a choice on one side choosing its match on the other.
    private static func checkPlanComparison(controller: SQLServerWindowController, connection: RelationalOpenConnection, support: any RelationalPlanSupport,
                                            session: any RelationalSession) async {
        let workspace = controller.workspace
        let queries = (try? await support.storedQueries(matching: "OrderedAt DESC", in: "pugshop", session: session)) ?? []
        let stored = (try? await support.storedPlans(of: SampleSQLServerPlans.storedQueryID, in: "pugshop", session: session)) ?? []
        check("sqlserver plans: Query Store's queries and their plans are listed for choosing one to compare",
              queries.first?.id == SampleSQLServerPlans.storedQueryID && queries.first?.planCount == 2 && stored.map(\.id) == [9171, 9172]
                  && stored.last?.isForced == true,
              "\(queries.count) queries, \(stored.count) plans")
        controller.compareStoredPlans(SampleSQLServerPlans.storedPlanIDs.first, SampleSQLServerPlans.storedPlanIDs.second, in: "pugshop", connection: connection)
        guard await waitFor(5, { workspace.selectedTab?.model is RelationalPlanComparisonTabModel }),
              let comparison = (workspace.selectedTab?.model as? RelationalPlanComparisonTabModel)?.comparison else {
            check("sqlserver plans: Compare Plans opens two Query Store plans side by side", false)
            return
        }
        check("sqlserver plans: Compare Plans matches the plans by their shapes: the same tables read, however they're read, are colored alike",
              comparison.matches.count == 2 && comparison.left.matchGroups[2] != nil && comparison.left.matchGroups[3] != nil
                  && comparison.left.matchGroups[2] != comparison.left.matchGroups[3] && comparison.left.matchGroups[1] == nil
                  && comparison.right.matchGroups[2] == comparison.left.matchGroups[3],
              "\(comparison.matches)")
        comparison.left.selectedNodeID = 3
        check("sqlserver plans: …choosing an operator on one side chooses its match on the other, and the inspector marks what differs",
              await waitFor(5) { comparison.right.selectedNodeID == 2 } && comparison.focused == .left && comparison.differences.contains("Physical Operation")
                  && workspace.plans.frontDocument === comparison.left,
              "\(String(describing: comparison.right.selectedNodeID)) · \(comparison.differences.sorted())")
        comparison.ignoresDatabase = false
        check("sqlserver plans: …and matching can count database names", comparison.matches.count == 2)
    }
}
#endif
