#if DEBUG
import AppKit
import PuggleDBKit

/// The Snowflake live self-test, against a local Snowflake stand-in: `-DBSelfTestSnowflake YES -DBSnowflakeURL <its base
/// URL>` (DebugLaunchOptions+SnowflakeLive.swift) makes a scratch database there (`PUGGLEDB_T_<hex>`: SHOP's customers,
/// orders, events and a view, OTHER's things, and a second database), signs in to it in a Snowflake window through the
/// profile's host override, with plain HTTP to this Mac, and checks each area as a person uses it: the window, the
/// explorer, consoles (results, errors, Stop, USE and Settings), the session pickers with a console in front and without
/// one, table tabs (pages, filters, changes by key, the exactly-one-row rule, a table without a primary key), structure
/// changes, several tables selected in the sidebar, saved queries and history, and Save as Task (SelfTest+SnowflakeLiveData.swift),
/// and export, import, dumps, Run SQL File… and pasted tables (SelfTest+SnowflakeLiveTransfer.swift).
/// `-DBSelfTestSnowflakeAreas console,table` runs only those areas.
///
/// The stand-in runs on another engine: where its answers aren't Snowflake's (its error codes, what it keeps of warehouses
/// and roles, the DDL it lacks), only PuggleDB's side is checked. It needs nothing in front, so it runs behind other apps.
/// Check names start "snowflake live <area>: ".
///
///     PuggleDB -DBSelfTestSnowflake YES -DBSnowflakeURL "$PUGGLEDB_LIVE_SNOWFLAKE" -ApplePersistenceIgnoreState YES
extension SelfTest {
    /// Whether this run is the Snowflake live self-test.
    static let runsSnowflakeLive = UserDefaults.standard.bool(forKey: "DBSelfTestSnowflake")

    /// The areas `-DBSelfTestSnowflakeAreas` names, or every area.
    static let snowflakeLiveAreas: Set<String> = UserDefaults.standard.string(forKey: "DBSelfTestSnowflakeAreas").map { list in
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    } ?? ["window", "explorer", "console", "pickers", "table", "structure", "multiselect", "transfer", "queries", "tasks"]

    static func runSnowflakeLiveIfRequested(_ delegate: AppDelegate) {
        guard runsSnowflakeLive else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB Snowflake self-test")
        Task { @MainActor in
            await runSnowflakeLive(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runSnowflakeLive(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let connector = app.relationalConnector(for: .snowflake) else {
            check("snowflake live window: Snowflake connections have a connector", false)
            return
        }
        let stamp = String(format: "%08X", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
        let database = "PUGGLEDB_T_" + stamp, other = "PUGGLEDB_T_" + stamp + "_B"
        guard let setUp = DebugLaunchOptions.snowflakeStandInConnection("Self-Test Snowflake Setup") else {
            check("snowflake live window: the self-test is given the stand-in’s address (-DBSnowflakeURL)", false)
            return
        }
        print("SELFTEST AREAS \(snowflakeLiveAreas.sorted().joined(separator: ","))")
        let secrets = ConnectionSecrets(password: DebugLaunchOptions.snowflakeStandInPassword)
        if let problem = await makeSnowflakeScratch(setUp, connector: connector, secrets: secrets, database: database, other: other) {
            check("snowflake live window: the scratch databases are made on the stand-in", false, problem)
            return
        }
        guard let saved = DebugLaunchOptions.snowflakeStandInConnection("Pug Shop (Snowflake stand-in)", database: database, schema: "SHOP") else { return }
        try? await app.library.save(saved, secrets: secrets)
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? SnowflakeWindowController, let window = controller.window,
              let open = controller.workspace.connection(saved.id) else {
            check("snowflake live window: the connection opens in a Snowflake window", false, "\(app.windows.map(\.kind))")
            return
        }
        let connected = await waitFor(60) { (open.snowflakeSession != nil && open.databases != nil) || open.databasesError != nil || isFailed(open) }
        let profile = saved.snowflake
        check("snowflake live window: a Snowflake connection signs in to the stand-in through its host override, with plain HTTP to this Mac, and lists its databases",
              connected && open.snowflakeSession != nil && open.database(database) != nil && open.database(other) != nil && profile?.isLoopbackHost == true
                  && profile?.usesTLS == false, open.databasesError ?? "\(open.state)")
        guard connected, let session = open.snowflakeSession else { return }
        let run = SnowflakeLiveRun(app: app, controller: controller, window: window, open: open, session: session, database: database, other: other)
        let areas = snowflakeLiveAreas
        if areas.contains("window") { await checkSnowflakeLiveWindow(run) }
        if areas.contains("explorer") { await checkSnowflakeLiveExplorer(run) }
        if areas.contains("console") { await checkSnowflakeLiveConsole(run) }
        if areas.contains("pickers") { await checkSnowflakeLivePickers(run) }
        if areas.contains("table") { await checkSnowflakeLiveTables(run) }
        if areas.contains("structure") { await checkSnowflakeLiveStructure(run) }
        if areas.contains("multiselect") { await checkSnowflakeLiveMultiSelect(run) }
        if areas.contains("transfer") { await checkSnowflakeLiveTransfer(run) }
        if areas.contains("queries") { await checkSnowflakeLiveQueries(run) }
        if areas.contains("tasks") { await checkSnowflakeLiveTasks(run) }
        controller.workspace.closeTabs { _ in true }
        // Dropped where Snowflake drops databases (the stand-in keeps them until it stops).
        for name in [other, database] { _ = try? await session.execute("DROP DATABASE IF EXISTS " + name, in: "") }
        controller.workspace.disconnect(saved.id)
        window.close()
    }

    private static func isFailed(_ open: RelationalOpenConnection) -> Bool {
        if case .failed = open.state { true } else { false }
    }

    /// The scratch databases: SHOP's customers (a key), orders (250 rows, a key) and events (no key), a view of the big
    /// orders, OTHER's things, and a second database's notes. Made from a session of their own, before the window signs in
    /// (the stand-in describes a table only in the session's own database). Returns why they couldn't be, or nil.
    private static func makeSnowflakeScratch(_ saved: SavedConnection, connector: any RelationalConnecting, secrets: ConnectionSecrets, database: String,
                                             other: String) async -> String? {
        let orders = (1...250).map { id in
            String(format: "(%d, %d, %.2f, '2026-01-%02d')", id, id % 3 + 1, Double(id) * 1.5, id % 28 + 1)
        }.joined(separator: ", ")
        let statements = [
            "CREATE DATABASE \(database)", "CREATE SCHEMA \(database).SHOP", "CREATE SCHEMA \(database).OTHER",
            "CREATE TABLE \(database).SHOP.CUSTOMERS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(100), CITY VARCHAR(40))",
            "INSERT INTO \(database).SHOP.CUSTOMERS VALUES (1, 'Ada', 'Portland'), (2, 'Grace', 'Seattle'), (3, 'Linus', 'Portland')",
            "CREATE TABLE \(database).SHOP.ORDERS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, CUSTOMER_ID NUMBER(38,0), TOTAL NUMBER(10,2), PLACED DATE)",
            "INSERT INTO \(database).SHOP.ORDERS VALUES " + orders,
            "CREATE TABLE \(database).SHOP.EVENTS (KIND VARCHAR(20), NOTE VARCHAR(100))",
            "INSERT INTO \(database).SHOP.EVENTS VALUES ('open', 'first'), ('close', 'second')",
            "CREATE VIEW \(database).SHOP.BIG_ORDERS AS SELECT ID, TOTAL FROM \(database).SHOP.ORDERS WHERE TOTAL > 100",
            "CREATE TABLE \(database).OTHER.THINGS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, LABEL VARCHAR(40))",
            "INSERT INTO \(database).OTHER.THINGS VALUES (1, 'kept')",
            "CREATE SCHEMA \(database).PILE",
            "CREATE TABLE \(database).PILE.BALLS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(40))",
            "CREATE TABLE \(database).PILE.BONES (ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(40))",
            "CREATE TABLE \(database).PILE.TOYS (ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(40))",
            "INSERT INTO \(database).PILE.BALLS VALUES (1, 'Tennis'), (2, 'Rubber')",
            "INSERT INTO \(database).PILE.BONES VALUES (1, 'Rawhide')",
            "INSERT INTO \(database).PILE.TOYS VALUES (1, 'Squeaky duck'), (2, 'Rope')",
            "CREATE VIEW \(database).PILE.TOY_NAMES AS SELECT NAME FROM \(database).PILE.TOYS",
            "CREATE DATABASE \(other)", "CREATE SCHEMA IF NOT EXISTS \(other).PUBLIC",
            "CREATE TABLE \(other).PUBLIC.NOTES (ID NUMBER(38,0) NOT NULL PRIMARY KEY, BODY VARCHAR(100))",
            "INSERT INTO \(other).PUBLIC.NOTES VALUES (1, 'elsewhere')",
        ]
        let session: any RelationalSession
        do {
            session = try await connector.connect(saved, secrets: secrets)
        } catch {
            return "signing in: " + OpenConnection.message(error)
        }
        var problem: String?
        for statement in statements {
            do {
                _ = try await session.execute(statement, in: "")
            } catch {
                problem = String(statement.prefix(80)) + ": " + OpenConnection.message(error)
                break
            }
        }
        await session.disconnect()
        return problem
    }

    // MARK: The window

    private static func checkSnowflakeLiveWindow(_ run: SnowflakeLiveRun) async {
        let (app, controller, open) = (run.app, run.controller, run.open)
        let profile = open.snowflakeProfile
        let reread = AppSettings(defaults: DebugLaunchOptions.sampleDefaults).lastWindowKind
        check("snowflake live window: the connection opens in a Snowflake window kept under its own autosave name, and PuggleDB opens with one next time",
              controller.kind == .snowflake && run.window.frameAutosaveName == "PuggleDBSnowflakeWindow" && app.settings.lastWindowKind == .snowflake
                  && reread == .snowflake, "\(run.window.frameAutosaveName) \(app.settings.lastWindowKind) \(reread)")

        // The toolbar's pickers show the session the connection starts with, with the explorer in front.
        run.workspace.closeTabs { _ in true }
        run.workspace.treeSelection = .connection(open.id)
        let model = controller.sessionModel
        await model.refresh(force: true)
        check("snowflake live window: with no tab in front, the toolbar shows the database and schema the connection’s sessions start in",
              model.target?.console == nil && model.current(.database) == run.database && model.current(.schema) == "SHOP" && model.canChange,
              "\(model.current(.database)).\(model.current(.schema)) \(model.problem ?? "")")

        // The connection's own row in the explorer: its details name Snowflake's version, the user signed in and the account's
        // address (here the stand-in's, through the host override).
        check("snowflake live window: a connection’s details name Snowflake’s version, the user signed in, the address it reaches and its databases",
              open.serverDescription.hasPrefix("Snowflake") && open.session?.user.uppercased() == (profile?.user ?? "").uppercased()
                  && open.saved.serverDescription == (profile.map { "\($0.host):\($0.port)" } ?? "") && (open.databases?.count ?? 0) >= 2,
              "\(open.serverDescription) | \(open.session?.user ?? "nobody") | \(open.saved.serverDescription) | \(open.databases?.count ?? 0)")

        // A second sign-in, as Test Connection does it, through the editor.
        let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(saved: open.saved), isNew: false)
        _ = await waitFor(10) { !editor.isReadingSecrets }
        editor.test()
        let tested = await waitFor(60) { !editor.isTesting && (editor.testResult != nil || editor.testFailure != nil) }
        let steps = editor.testSteps.filter { $0.outcome == .succeeded }.map(\.kind)
        check("snowflake live window: Test Connection in the editor signs in with the saved password over plain HTTP and lists the stand-in’s databases",
              tested && editor.testResult?.databases.contains(run.database) == true && editor.testResult?.tlsVersion == nil
                  && steps.contains(.authenticating) && steps.contains(.listingDatabases),
              editor.testFailure ?? editor.testSteps.map { "\($0.kind): \($0.detail)" }.joined(separator: " | "))
        editor.close()
    }

    // MARK: The explorer

    static func snowflakeChildren(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// A node of a kind among nodes.
    static func snowflakeNode(_ kind: SnowflakeExplorerKind, in nodes: [RelationalExplorerNode], titled title: String? = nil) -> RelationalExplorerNode? {
        nodes.first { node in node.kind == kind.rawValue && (title.map { node.title == $0 } ?? true) }
    }

    /// SHOP's folders in the explorer, read as the sidebar reads them.
    static func snowflakeShopFolders(_ run: SnowflakeLiveRun) async -> [RelationalExplorerNode] {
        let open = run.open
        if open.explorerRoots == nil { await open.loadExplorerRoots() }
        let databases = await snowflakeChildren(snowflakeNode(.databases, in: open.explorerRoots ?? []), in: open)
        let schemas = await snowflakeChildren(snowflakeNode(.database, in: databases, titled: run.database), in: open)
        return await snowflakeChildren(snowflakeNode(.schema, in: schemas, titled: "SHOP"), in: open)
    }

    private static func checkSnowflakeLiveExplorer(_ run: SnowflakeLiveRun) async {
        let open = run.open
        await open.loadExplorerRoots()
        let roots = open.explorerRoots ?? []
        check("snowflake live explorer: the explorer shows Databases, Warehouses, Roles and Users", roots.map(\.title) == ["Databases", "Warehouses", "Roles", "Users"],
              roots.map(\.title).joined(separator: ", "))
        let databases = await snowflakeChildren(snowflakeNode(.databases, in: roots), in: open)
        let scratch = snowflakeNode(.database, in: databases, titled: run.database)
        let schemas = await snowflakeChildren(scratch, in: open)
        let folders = await snowflakeShopFolders(run)
        let tables = await snowflakeChildren(snowflakeNode(.tables, in: folders), in: open)
        let views = await snowflakeChildren(snowflakeNode(.views, in: folders), in: open)
        check("snowflake live explorer: a database lists its schemas, and a schema its tables and views, by the names Snowflake keeps",
              scratch != nil && databases.contains { $0.title == run.other } && ["SHOP", "OTHER"].allSatisfy { name in schemas.contains { $0.title == name } }
                  && tables.map(\.title).sorted() == ["CUSTOMERS", "EVENTS", "ORDERS"] && views.map(\.title) == ["BIG_ORDERS"],
              "\(databases.map(\.title)) \(schemas.map(\.title)) \(tables.map(\.title)) \(views.map(\.title)) \(open.explorerErrors.values.joined(separator: " | "))")
        guard let orders = tables.first(where: { $0.title == "ORDERS" }), let events = tables.first(where: { $0.title == "EVENTS" }) else { return }
        let parts = await snowflakeChildren(orders, in: open)
        let columns = await snowflakeChildren(snowflakeNode(.columns, in: parts), in: open)
        check("snowflake live explorer: a table lists its columns with their types as SQL writes them",
              columns.map(\.title) == ["ID", "CUSTOMER_ID", "TOTAL", "PLACED"] && columns.first?.detail?.hasPrefix("NUMBER(38,0)") == true,
              columns.map { "\($0.title) \($0.detail ?? "")" }.joined(separator: ", "))

        // Details, as the inspector reads them.
        let shared = run.workspace.areaState("explorer.details") { RelationalDetailsModel() }
        let selection = RelationalTreeSelection.node(open.id, orders)
        run.controller.explorer.select([selection])
        await shared.load(selection, connection: open, kind: run.controller, force: true)
        let details = shared.details
        check("snowflake live explorer: a table’s details are read without a warehouse: a permanent table, its columns and its primary key",
              details?.object.kind == .table && details?.properties["Kind"] == "Permanent" && details?.columns.count == 4
                  && details?.constraints.contains { $0.kind == .primaryKey } == true,
              shared.detailsError ?? "\(details?.properties ?? [:])")
        let eventSelection = RelationalTreeSelection.node(open.id, events)
        run.controller.explorer.select([eventSelection])
        await shared.load(eventSelection, connection: open, kind: run.controller, force: true)
        check("snowflake live explorer: …and a table without a primary key says it has none",
              shared.details?.constraints.contains { $0.kind == .primaryKey } == false && shared.details?.columns.map(\.name) == ["KIND", "NOTE"],
              shared.detailsError ?? "")

        // What the stand-in doesn't keep (roles) shows as a sentence under its folder; the other folders still read.
        let warehouses = snowflakeNode(.warehouses, in: roots), roles = snowflakeNode(.roles, in: roots), users = snowflakeNode(.users, in: roots)
        let listedWarehouses = await snowflakeChildren(warehouses, in: open)
        let listedRoles = await snowflakeChildren(roles, in: open)
        let listedUsers = await snowflakeChildren(users, in: open)
        let said = [warehouses, roles, users].compactMap { $0.flatMap { open.explorerErrors[$0.id] } }
        check("snowflake live explorer: the account’s warehouses, roles and users are read with SHOW, and one the account can’t list says why in a sentence",
              open.session != nil && said.allSatisfy { !$0.isEmpty && !$0.contains("Error Domain") } && listedWarehouses.allSatisfy { $0.kind == SnowflakeExplorerKind.warehouse.rawValue }
                  && listedRoles.allSatisfy { $0.kind == SnowflakeExplorerKind.role.rawValue } && listedUsers.allSatisfy { $0.kind == SnowflakeExplorerKind.user.rawValue },
              "\(listedWarehouses.count) warehouses, \(listedRoles.count) roles, \(listedUsers.count) users; \(said.joined(separator: " | "))")
        run.workspace.treeSelections = []
        run.workspace.treeSelection = .connection(open.id)
    }

    // MARK: Consoles

    /// Runs a console's whole script, and waits for it to end.
    static func runSnowflakeConsole(_ console: RelationalConsoleModel, _ script: String, seconds: Double = 30) async -> Bool {
        console.script = script
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(seconds) { !console.isBusy && console.lastRun != nil }
    }

    /// The text of a console's messages, header first.
    static func snowflakeMessages(_ console: RelationalConsoleModel) -> String {
        console.messages.map { ($0.header.map { $0 + ": " } ?? "") + $0.text }.joined(separator: " | ")
    }

    private static func checkSnowflakeLiveConsole(_ run: SnowflakeLiveRun) async {
        let workspace = run.workspace
        let console = workspace.openConsole(in: run.open, database: run.database)
        defer { workspace.closeTabs { $0.console === console } }
        let ready = await waitFor(30) { console.serverConnection != nil }
        let ran = await runSnowflakeConsole(console, "SELECT ID, NAME, CITY FROM SHOP.CUSTOMERS ORDER BY ID;")
        let result = console.results.first
        check("snowflake live console: a console runs a statement on a Snowflake session of its own, and shows its columns and rows",
              ready && ran && console.lastRun?.outcome == .succeeded && console.serverConnection is any SnowflakeConnection
                  && result?.columns.map(\.name) == ["ID", "NAME", "CITY"] && result?.rows.count == 3 && result?.rows.first == ["1", "Ada", "Portland"],
              snowflakeMessages(console))
        let recorded = run.app.queries.history.entries.first
        check("snowflake live console: …and the history keeps it as a Snowflake query of the console’s database",
              recorded?.body == .snowflake("SELECT ID, NAME, CITY FROM SHOP.CUSTOMERS ORDER BY ID;") && recorded?.target.database == run.database,
              "\(String(describing: recorded?.body))")

        // An error, in Snowflake's words.
        _ = await runSnowflakeConsole(console, "SELECT 1;\nSELECT * FROM SHOP.NO_SUCH_TABLE;\nSELECT 2;")
        let error = console.messages.first { $0.kind == .error }
        check("snowflake live console: a statement Snowflake refuses fails the run with its code and line, and the statements after it don’t run",
              console.lastRun?.outcome == .failed && error?.header?.hasPrefix("Error ") == true && error?.header?.hasSuffix(", Line 2") == true
                  && error?.text.isEmpty == false && console.results.count == 1
                  && console.messages.contains { $0.text.hasPrefix("Statement 2 failed, so the statement after it didn’t run") },
              snowflakeMessages(console))

        // Stop, between statements: the stand-in answers each at once, so the run is stopped as it goes on.
        let many = (1...300).map { "SELECT \($0) AS N;" }.joined(separator: "\n")
        console.script = many
        console.runAll()
        // This run's first result: the last run's output is cleared, and its summary gone, as this one starts.
        _ = await waitFor(30) { console.lastRun == nil && !console.results.isEmpty }
        console.stop()
        _ = await waitFor(30) { !console.isBusy && console.lastRun != nil }
        let stoppedAt = console.results.count
        check("snowflake live console: Stop ends a run part-way, saying it was canceled, and nothing after it runs",
              console.lastRun?.outcome == .stopped && stoppedAt > 0 && stoppedAt < 300 && console.messages.contains { $0.text.hasPrefix("Query was canceled") },
              "\(stoppedAt) results; " + snowflakeMessages(console).suffix(300))
        let after = await runSnowflakeConsole(console, "SELECT COUNT(*) FROM SHOP.ORDERS;")
        check("snowflake live console: …and the console’s session goes on working after it",
              after && console.lastRun?.outcome == .succeeded && console.results.first?.rows.first?.first == "250", snowflakeMessages(console))

        // USE in a script moves the console's own session; the console follows.
        _ = await runSnowflakeConsole(console, "USE SCHEMA OTHER;")
        let schema = await (console.serverConnection as? any SnowflakeConnection)?.context.schema
        let unqualified = await runSnowflakeConsole(console, "SELECT LABEL FROM THINGS;")
        check("snowflake live console: USE SCHEMA moves the console’s own session, where unqualified names are looked for",
              schema == "OTHER" && unqualified && console.results.first?.rows.first?.first == "kept", snowflakeMessages(console))
        _ = await runSnowflakeConsole(console, "USE DATABASE \(run.other);")
        let moved = console.database
        let there = await runSnowflakeConsole(console, "SELECT BODY FROM PUBLIC.NOTES;")
        check("snowflake live console: USE DATABASE moves the console to the other database, and its header follows",
              moved == run.other && there && console.results.first?.rows.first?.first == "elsewhere", "\(moved) " + snowflakeMessages(console))
        let windowContext = await run.session.context
        check("snowflake live console: …leaving the window’s own sessions where they were", windowContext.database == run.database,
              "\(windowContext.database).\(windowContext.schema)")

        await checkSnowflakeLiveSettings(run)
    }

    /// What consoles take from Settings ▸ Results and Queries' Snowflake sections: read from settings of their own, then
    /// a console of the app's following the app's.
    private static func checkSnowflakeLiveSettings(_ run: SnowflakeLiveRun) async {
        let suite = "com.pugglesoft.PuggleDB.SelfTest.SnowflakeConsoleSettings"
        let dialect = SnowflakeDialect()
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = AppSettings(defaults: defaults)
            let fresh = dialect.consolePreferences(in: settings)
            settings.snowflake.resultsAsText = true
            settings.snowflake.valueLimit = 0
            settings.snowflake.copiesHeaders = true
            settings.snowflake.showsCompletionTime = false
            settings.snowflake.continuesAfterError = true
            dialect.keepQueryCodeLanguage("python", in: settings)
            let changed = dialect.consolePreferences(in: AppSettings(defaults: defaults))
            check("snowflake live settings: consoles start as Settings’ Snowflake sections say: grids, values cut at 65,535 characters, the completion time, Run All stopping at a failure",
                  !fresh.resultsAsText && fresh.maxValueLength == 65_535 && !fresh.copiesHeaders && fresh.showsCompletionTime && !fresh.continuesAfterError
                      && fresh.queryCodeLanguage.isEmpty)
            check("snowflake live settings: …and follow them when they change, kept for the next launch",
                  changed.resultsAsText && changed.maxValueLength == nil && changed.copiesHeaders && !changed.showsCompletionTime && changed.continuesAfterError
                      && changed.queryCodeLanguage == "python")
        }

        // The app's own: Run All goes on after a failure, in a console opened since.
        let snowflake = run.app.settings.snowflake
        let kept = (snowflake.continuesAfterError, snowflake.valueLimit)
        defer { (snowflake.continuesAfterError, snowflake.valueLimit) = kept }
        snowflake.continuesAfterError = true
        snowflake.valueLimit = 1_024
        let console = run.workspace.openConsole(in: run.open, database: run.database)
        defer { run.workspace.closeTabs { $0.console === console } }
        let long = String(repeating: "pug ", count: 2_000)
        let ran = await runSnowflakeConsole(console, "SELECT * FROM SHOP.NO_SUCH_TABLE;\nSELECT '\(long)' AS LONG_TEXT;")
        let value = console.results.first?.rows.first?.first ?? nil
        check("snowflake live settings: a console opened after Settings change keeps going after a failing statement, and cuts long values where Settings says, marking them",
              ran && console.keepsGoingAfterErrors && console.lastRun?.outcome == .failed && console.results.count == 1 && (value?.count ?? 0) <= 1_024
                  && (value?.count ?? 0) > 500 && console.results.first?.truncatedCells.contains(RelationalCellIndex(row: 0, column: 0)) == true,
              "\(console.results.count) results, \(value?.count ?? -1) characters; " + snowflakeMessages(console))
        if let result = console.results.first { checkSnowflakeCutValue(in: console, result: result, place: "snowflake live settings") }
    }

    // MARK: The session pickers

    private static func checkSnowflakeLivePickers(_ run: SnowflakeLiveRun) async {
        let workspace = run.workspace, model = run.controller.sessionModel
        let console = workspace.openConsole(in: run.open, database: run.database)
        defer { workspace.closeTabs { $0.console === console } }
        _ = await waitFor(30) { console.serverConnection != nil && model.canChange }
        await model.refresh(force: true)
        func own() async -> SnowflakeSessionContext? { await (console.serverConnection as? any SnowflakeConnection)?.context }

        // With a console in front: its own session.
        await model.use(.database, run.other)
        _ = await waitFor(10) { !console.isBusy && console.database == run.other }
        let movedDatabase = await own()
        check("snowflake live pickers: the Database picker moves the console in front to another database, its header following, and the window’s sessions stay",
              model.target?.console === console && console.database == run.other && movedDatabase?.database == run.other && model.problem == nil
                  && model.current(.database) == run.other,
              "\(console.database) \(movedDatabase?.database ?? "nil") \(model.problem ?? "")")
        await model.use(.schema, "OTHER", inDatabase: run.database)
        _ = await waitFor(10) { !console.isBusy && console.database == run.database }
        let movedSchema = await own()
        check("snowflake live pickers: Use Schema on another database’s schema moves the console there first, then to the schema",
              console.database == run.database && movedSchema?.database == run.database && movedSchema?.schema == "OTHER" && model.current(.schema) == "OTHER",
              "\(console.database) \(movedSchema.map { "\($0.database).\($0.schema)" } ?? "nil") \(model.problem ?? "")")
        let windowContext = await run.session.context
        check("snowflake live pickers: …and the window’s own sessions are where they were", windowContext.database == run.database && windowContext.schema == "SHOP",
              "\(windowContext.database).\(windowContext.schema)")

        // Warehouses and roles: what the account lists, and a sentence when it lists none.
        let warehouses = model.warehouses.map(\.name)
        if let first = warehouses.first {
            await model.use(.warehouse, first)
            let used = await own()
            // Snowflake's replies name the warehouse in use, which the toolbar then shows; the stand-in's name none.
            check("snowflake live pickers: the Warehouse picker lists the account’s warehouses, and uses one on the console’s session",
                  model.problem == nil && (used?.warehouse == first || used?.warehouse.isEmpty == true),
                  "\(warehouses) \(used?.warehouse ?? "nil") \(model.problem ?? "")")
        } else {
            check("snowflake live pickers: the Warehouse picker lists what SHOW WAREHOUSES gives, none here, and says so when it can’t list them",
                  model.choices(for: .warehouse).isEmpty && (model.problem.map { !$0.isEmpty } ?? true), model.problem ?? "")
        }
        model.problem = nil
        if model.roles.isEmpty {
            run.controller.useSnowflakeRole(nil)
            _ = await waitFor(10) { model.problem != nil }
            check("snowflake live pickers: Use Role… with no roles to choose from says so, rather than showing an empty list",
                  model.problem == "There are no roles to choose from." && run.window.attachedSheet == nil, model.problem ?? "nothing said")
        } else {
            check("snowflake live pickers: the Role picker lists the account’s roles", model.choices(for: .role).count == model.roles.count)
        }
        model.problem = nil

        // With a table tab in front: the window's sessions, which new consoles start from.
        let table = workspace.openTable(run.ref("CUSTOMERS"), in: run.open)
        _ = await waitFor(20) { table.details != nil && !table.isRunning }
        await model.refresh(force: true)
        await model.use(.schema, "OTHER")
        let windowMoved = await run.session.context
        table.refresh()
        try? await Task.sleep(for: .milliseconds(30))
        let reread = await waitFor(20) { !table.isRunning }
        check("snowflake live pickers: with a table tab in front, the pickers change the window’s own sessions, and the table tab still reads its rows by their full names",
              model.target?.console == nil && windowMoved.schema == "OTHER" && model.current(.schema) == "OTHER" && reread && table.grid.rows.count == 3
                  && table.runError == nil, "\(windowMoved.database).\(windowMoved.schema) \(table.runError ?? "")")
        let fresh = workspace.openConsole(in: run.open, database: run.database)
        _ = await waitFor(30) { fresh.serverConnection != nil }
        let freshContext = await (fresh.serverConnection as? any SnowflakeConnection)?.context
        check("snowflake live pickers: …and a console opened then starts where the window’s sessions are",
              freshContext?.database == run.database && freshContext?.schema == "OTHER", freshContext.map { "\($0.database).\($0.schema)" } ?? "not connected")
        workspace.closeTabs { $0.console === fresh || $0.table === table }
        workspace.treeSelection = .connection(run.open.id)
        await model.use(.schema, "SHOP")
    }
}

/// What the live areas share: the window, its connection to the stand-in, and the scratch databases' names.
@MainActor
struct SnowflakeLiveRun {
    let app: AppModel
    let controller: SnowflakeWindowController
    let window: NSWindow
    let open: RelationalOpenConnection
    let session: any SnowflakeSession
    /// The scratch database (SHOP, OTHER) and the second one.
    let database: String
    let other: String

    var workspace: RelationalWorkspaceModel { controller.workspace }

    /// An object in the scratch database.
    func ref(_ name: String, schema: String = "SHOP") -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name)
    }

    /// The first value of a query's first row, on one of the window's sessions; nil when it fails.
    func value(_ sql: String) async -> String? {
        (try? await session.query(sql, in: database))?.rows.first.flatMap { $0.first ?? nil }
    }

    /// Runs statements on one of the window's sessions; false when one fails.
    func execute(_ statements: [String]) async -> Bool {
        for statement in statements where (try? await session.execute(statement, in: database)) == nil { return false }
        return true
    }
}
#endif
