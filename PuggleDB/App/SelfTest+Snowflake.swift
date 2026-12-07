#if DEBUG
import AppKit
import PuggleDBKit

/// Snowflake's checks, against the made-up account (`SampleSnowflake`), with no real one: the kind and its links, pasted
/// strings, New Connection's tile and Snowflake's editor (each way of signing in, its secrets, Test Connection), the
/// sign-in prompts, then a Snowflake window: the explorer, a console, the session pickers, Snowflake's "No active
/// warehouse" error, a table's page with an edit submitted, a table without a primary key, a structure change's SQL,
/// Parameter Info and the menu bar. Part of the main self-test (`-DBSelfTest YES`, or `-DBSelfTestOnly snowflake`);
/// check names start "snowflake".
extension SelfTest {
    static func checkSnowflakeOffline(app: AppModel, from mongoWindow: MainWindowController) async {
        checkSnowflakeKind(app: app)
        checkSnowflakeStrings()
        await checkSnowflakeEditor(app: app)
        await checkSnowflakeSignInPrompts()
        await checkSnowflakeSignIns(app: app)
        await checkSnowflakeWindow(app: app, from: mongoWindow)
        await checkSnowflakeMenus(app: app, from: mongoWindow)
        await checkSnowflakeOps(app: app, from: mongoWindow)
    }

    // MARK: The kind, its links and strings

    private static func checkSnowflakeKind(app: AppModel) {
        let kind = DatabaseKind.snowflake
        check("snowflake: Snowflake is offered in New Connection, with its logo, and opens in Snowflake windows through its connector",
              DatabaseKind.offered.contains(kind) && kind.isSupported && kind.windowKind == .snowflake && (NSImage(named: kind.logoName)?.size.width ?? 0) > 0
                  && app.relationalConnector(for: kind) != nil && DatabaseWindowController.frameAutosaveName(for: kind) == "PuggleDBSnowflakeWindow")
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let transport = Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
        check("snowflake: snowflake:// links open a new connection, and plain HTTP may reach only this Mac (a local Snowflake stand-in)",
              schemes.contains("snowflake") && AppDelegate.connectionSchemes.contains("snowflake") && transport?["NSAllowsLocalNetworking"] as? Bool == true
                  && transport?["NSAllowsArbitraryLoads"] == nil, schemes.joined(separator: ", "))
        let password = "Biscuit-s3cret"
        let kept = LaunchHandoff.connectionString("snowflake://JANE:\(password)@myorg-myaccount/SHOP/PUBLIC?warehouse=COMPUTE_WH").forNewCopy
            .flatMap(LaunchHandoff.init)
        let text = if case let .connectionString(text)? = kept { text } else { "" }
        check("links: a Snowflake link kept for the copy an update opens has its account and user, never its password",
              text.lowercased().contains("myorg-myaccount") && text.contains("JANE") && !text.contains(password), text)
    }

    private static func checkSnowflakeStrings() {
        let ours = ["snowflake://JANE@myorg-myaccount/SHOP", "jdbc:snowflake://myorg-myaccount.snowflakecomputing.com/?user=JANE",
                    "https://myorg-myaccount.snowflakecomputing.com", "myorg-myaccount.snowflakecomputing.com"]
        let kinds = ours.map { ConnectionManagerState.kind(ofConnectionString: $0) }
        check("snowflake: snowflake:// and jdbc:snowflake:// links and an account’s address are taken as Snowflake’s, and other kinds’ strings aren’t",
              kinds.allSatisfy { $0 == .snowflake } && ConnectionManagerState.kind(ofConnectionString: "mysql://root@db.example.com/shop") == .mySQL
                  && ConnectionManagerState.kind(ofConnectionString: "postgresql://pug@db.example.com/shop") == .postgreSQL
                  && ConnectionManagerState.pasteForms(for: .snowflake).contains("snowflake://"),
              kinds.map { $0?.rawValue ?? "nil" }.joined(separator: ", "))
    }

    // MARK: The editor

    private static func checkSnowflakeEditor(app: AppModel) async {
        let state = ConnectionManagerState(app: app)
        state.choose(.snowflake)
        let pastes = if case .pasteOrManual(.snowflake) = state.page { true } else { false }
        state.pastedString = "snowflake://JANE@myorg-myaccount/SALES/PUBLIC?warehouse=REPORTING_WH&role=ANALYST"
        state.continueFromPaste(.snowflake)
        if case .snowflakeEditor(let editor) = state.page {
            let profile = editor.draft.makeProfile()
            check("snowflake editor: the Snowflake tile takes a pasted snowflake:// link, filling in the account, user, database, schema, warehouse and role",
                  pastes && editor.isNew && profile.account == "myorg-myaccount" && profile.user == "JANE" && profile.database == "SALES" && profile.schema == "PUBLIC"
                      && profile.warehouse == "REPORTING_WH" && profile.role == "ANALYST", SnowflakeConnectionString.format(profile))
        } else {
            check("snowflake editor: the Snowflake tile takes a pasted snowflake:// link", false, "\(state.page)")
        }
        state.choose(.snowflake)
        state.pastedString = "mysql://root@db.example.com:3306/shop"
        state.continueFromPaste(.snowflake)
        check("snowflake editor: …and turns away another kind’s string, naming its kind", state.pasteProblem?.contains("MySQL") == true, state.pasteProblem ?? "none")

        // What's missing, on its tab.
        let blank = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
        let missingAccount = blank.validation(connecting: false)?.tab
        blank.draft.typeAccount("https://myorg-myaccount.snowflakecomputing.com")
        let fromURL = blank.draft.profile.account
        blank.draft.profile.account = "not an account!"
        let badAccount = blank.validation(connecting: false)?.tab
        blank.draft.profile.account = "myorg-myaccount"
        let missingUser = blank.validation(connecting: false)?.tab
        blank.draft.profile.user = "JANE"
        let savable = blank.validation(connecting: false) == nil
        let missingPassword = blank.validation(connecting: true)?.tab
        blank.draft.profile.usesTLS = false
        let plainHTTP = blank.validation(connecting: false)?.tab
        blank.draft.profile.host = "localhost"
        let standIn = blank.validation(connecting: false) == nil
        check("snowflake editor: it asks for the account (a pasted URL fills it in), the user, and the password to sign in, and sends plain HTTP only to this Mac",
              missingAccount == .account && fromURL == "myorg-myaccount" && badAccount == .account && missingUser == .authentication && savable
                  && missingPassword == .authentication && plainHTTP == .account && standIn,
              "\(String(describing: missingAccount)) \(fromURL) \(String(describing: badAccount)) \(String(describing: missingUser)) \(savable) \(String(describing: missingPassword))")

        // Each way of signing in, and its secrets.
        var draft = SnowflakeConnectionDraft()
        draft.profile.account = "myorg-myaccount"
        draft.profile.user = "JANE"
        draft.password = "not kept"
        let key = Data("-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIF\n-----END ENCRYPTED PRIVATE KEY-----\n".utf8)
        draft.signIn = .keyPair
        draft.privateKey = key
        draft.keyFileName = "rsa_key.p8"
        draft.privateKeyPassphrase = "s3cret"
        let keyed = draft
        draft.signIn = .externalOAuth
        draft.oauth.clientID = "puggle"
        draft.clientSecret = "client-s3cret"
        let externalMissingURLs = SnowflakeConnectionEditorState(app: app, draft: draft, isNew: true).validation(connecting: false)?.tab
        draft.oauth.authorizationURL = "https://login.example.com/authorize"
        draft.oauth.tokenURL = "https://login.example.com/token"
        let oauth = draft.secrets
        check("snowflake editor: every way of signing in is offered, each keeping only its own secrets: a key pair its key and passphrase, OAuth its client secret",
              SnowflakeSignInMethod.allCases.count == 9 && keyed.makeProfile().authentication == .keyPair(keyFileName: "rsa_key.p8")
                  && keyed.secrets.privateKey == key && keyed.secrets.privateKeyPassphrase == "s3cret" && keyed.secrets.password == nil
                  && oauth.clientSecret == "client-s3cret" && oauth.privateKey == nil && oauth.password == nil && externalMissingURLs == .authentication
                  && SnowflakeSignInMethod.allCases.map(\.title).contains("Password and MFA (Push)"))

        // Saved: the key pair's secrets in the keychain, read again when the connection is edited.
        let keyEditor = SnowflakeConnectionEditorState(app: app, draft: keyed, isNew: true, connector: SampleSnowflake.connector)
        keyEditor.draft.profile.name = "Self-Test Snowflake Key Pair"
        var made: [ConnectionProfile.ID] = []
        if let saved = await keyEditor.save() {
            made.append(saved.id)
            let stored = try? await app.library.secrets(for: saved.id)
            let reopened = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(saved: saved), isNew: false)
            _ = await waitFor(5) { !reopened.isReadingSecrets }
            check("snowflake editor: a key pair’s key and passphrase are saved in the keychain, and read back when the connection is edited",
                  stored?.privateKey == key && stored?.privateKeyPassphrase == "s3cret" && stored?.password == nil
                      && app.library[saved.id]?.snowflake?.authentication == .keyPair(keyFileName: "rsa_key.p8")
                      && reopened.draft.privateKey == key && reopened.draft.keyFileName == "rsa_key.p8" && !reopened.hasChanges)
        } else {
            check("snowflake editor: a key pair connection is saved", false, keyEditor.problem ?? "")
        }
        var pasted = SnowflakeConnectionDraft()
        pasted.profile.account = "myorg-myaccount"
        pasted.profile.name = "Self-Test Snowflake Token"
        pasted.signIn = .oauthAccessToken
        pasted.accessToken = "eyJ-not-a-real-token"
        let tokenEditor = SnowflakeConnectionEditorState(app: app, draft: pasted, isNew: true)
        if let saved = await tokenEditor.save() {
            made.append(saved.id)
            let stored = try? await app.library.secrets(for: saved.id)
            check("snowflake editor: a pasted OAuth access token is kept in memory for this run, never in the keychain",
                  SnowflakeAccessTokens.hasPastedToken(for: saved.id) && stored == ConnectionSecrets())
            SnowflakeAccessTokens.forget(saved.id)
        } else {
            check("snowflake editor: an access token connection is saved", false, tokenEditor.problem ?? "")
        }
        await app.library.delete(made)

        // Test Connection, through the connector.
        let tester = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(saved: SampleSnowflake.connection()), isNew: true,
                                                    connector: SampleSnowflake.connector)
        tester.draft.password = "pw"
        tester.test()
        let tested = await waitFor(10) { !tester.isTesting && (tester.testResult != nil || tester.testFailure != nil) }
        let steps = tester.testSteps.map(\.kind)
        check("snowflake editor: Test Connection signs in step by step and lists the account’s databases",
              tested && tester.testResult?.databases == ["SHOP", "SNOWFLAKE"] && steps.contains(.authenticating) && steps.contains(.listingDatabases)
                  && SnowflakeSignInPrompter.testCancellers.isEmpty, tester.testFailure ?? "")
        tester.draft.profile.host = SampleSnowflake.unreachableHost
        tester.test()
        _ = await waitFor(10) { !tester.isTesting && tester.testFailure != nil }
        check("snowflake editor: …and says why when the account can’t be reached", tester.testFailure?.contains("couldn’t be reached") == true,
              tester.testFailure ?? "none")
        tester.close()
    }

    // MARK: Sign-in prompts

    private static func checkSnowflakeSignInPrompts() async {
        SnowflakeSignInPrompter.selfTestPasscode = "246810"
        SnowflakeSignInPrompter.selfTestOpened = []
        SnowflakeSignInPrompter.selfTestWaits = []
        defer {
            SnowflakeSignInPrompter.selfTestPasscode = nil
            SnowflakeSignInPrompter.selfTestOpened = nil
            SnowflakeSignInPrompter.selfTestWaits = []
        }
        let prompts = SnowflakeSignInPrompts()
        let context = SnowflakeSignInContext(connectionID: SnowflakeProfile.ID(UUID()), connectionName: "Self-Test", account: "MYORG-MYACCOUNT", user: "JANE")
        let passcode = try? await prompts.passcode(for: context, problem: nil)
        await prompts.signInWaiting(.push, for: context)
        await prompts.signInWaiting(nil, for: context)
        let url = URL(string: "https://myorg-myaccount.snowflakecomputing.com/oauth/authorize")
        var opened = false
        if let url { opened = (try? await prompts.openInBrowser(url, for: context)) != nil }
        check("snowflake sign-in: a passcode is asked for, the sign-in waits for the phone with Cancel, and the browser opens for single sign-on and OAuth",
              passcode == "246810" && SnowflakeSignInPrompter.selfTestWaits == [.push, nil] && opened && SnowflakeSignInPrompter.selfTestOpened == url.map { [$0] },
              "\(passcode ?? "nil") \(SnowflakeSignInPrompter.selfTestWaits)")
    }

    // MARK: A Snowflake window

    private static func checkSnowflakeWindow(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let saved = SampleSnowflake.connection("Self-Test Snowflake")
        let bare = SampleSnowflake.connection("Self-Test Snowflake Without a Warehouse", warehouse: "")
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        try? await app.library.save(bare, secrets: ConnectionSecrets(password: "pw"))
        SampleSnowflake.recorder.clear()
        let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SnowflakeWindowController
        if let controller, let nsWindow = controller.window, let open = controller.workspace.connection(saved.id) {
            let connected = await waitFor(15) { open.snowflakeSession != nil && open.explorerRoots != nil }
            check("snowflake window: a Snowflake connection chosen in a MongoDB window signs in in a Snowflake window, its explorer showing Databases, Warehouses, Roles and Users",
                  connected && controller.kind == .snowflake && open.explorerRoots?.map(\.title) == ["Databases", "Warehouses", "Roles", "Users"],
                  "\(open.state) \((open.explorerRoots ?? []).map(\.title))")
            if connected {
                await checkSnowflakeExplorer(controller, open: open)
                await checkSnowflakeConsole(controller, open: open, bare: bare)
                checkSnowflakeCutValueOffline(controller, open: open)
                await checkSnowflakeTables(controller, open: open)
                await checkSnowflakeTools(controller, open: open)
                await checkSnowflakeStages(controller, open: open, bare: bare)
                await checkSnowflakeAccess(controller, open: open)
                await checkSnowflakeFiles(controller, open: open)
            }
            controller.workspace.disconnect(bare.id)
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        } else {
            check("snowflake window: a Snowflake connection opens in a Snowflake window", false, "\(app.windows.map(\.kind))")
        }
        await app.library.delete([saved.id, bare.id])
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }

    private static func children(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    private static func checkSnowflakeExplorer(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let roots = open.explorerRoots ?? []
        let databases = await children(roots.first, in: open)
        let schemas = await children(databases.first { $0.title == "SHOP" }, in: open)
        let folders = await children(schemas.first { $0.title == "PUBLIC" }, in: open)
        let tables = await children(folders.first { $0.title == "Tables" }, in: open)
        let views = await children(folders.first { $0.title == "Views" }, in: open)
        let warehouses = await children(roots.first { $0.title == "Warehouses" }, in: open)
        check("snowflake explorer: SHOP holds PUBLIC, with its tables and views; SNOWFLAKE is with the system databases; warehouses show their state",
              databases.map(\.title) == ["SHOP", "System and Shared Databases"] && schemas.map(\.title) == ["PUBLIC", "INFORMATION_SCHEMA"]
                  && tables.map(\.title) == ["CUSTOMERS", "EVENTS", "ORDERS"] && views.map(\.title) == ["OPEN_ORDERS"]
                  && warehouses.map(\.title) == ["COMPUTE_WH", "REPORTING_WH"] && warehouses.first?.badges.map(\.text).contains("Suspended") == true,
              "\(databases.map(\.title)) \(schemas.map(\.title)) \(tables.map(\.title)) \(warehouses.map(\.title))")
        let sent = SampleSnowflake.recorder.sentSQL
        check("snowflake explorer: browsing reads with SHOW and DESCRIBE only, so it never wakes a warehouse",
              !sent.isEmpty && sent.allSatisfy { $0.hasPrefix("SHOW ") || $0.hasPrefix("DESCRIBE ") }, sent.filter { !$0.hasPrefix("SHOW ") }.joined(separator: " | "))
        guard let customers = tables.first(where: { $0.title == "CUSTOMERS" }), let warehouse = warehouses.first else { return }
        controller.workspace.treeSelection = .node(open.id, warehouse)
        let refused = controller.canPerformSnowflakeExplorerCommand(#selector(RelationalWindowController.dropTable(_:))) == false
        controller.workspace.treeSelection = .node(open.id, customers)
        check("snowflake explorer: DROP and rename name a table as the explorer shows it, and leave warehouses to their own tools",
              controller.ddlTarget(of: customers) == customers.target && customers.target != nil && refused
                  && controller.canPerformSnowflakeExplorerCommand(#selector(RelationalWindowController.dropTable(_:))) == nil)
    }

    private static func checkSnowflakeConsole(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, bare: SavedConnection) async {
        let workspace = controller.workspace
        func run(_ console: RelationalConsoleModel, _ script: String) async -> Bool {
            console.script = script
            console.runAll()
            try? await Task.sleep(for: .milliseconds(30))
            return await waitFor(30) { !console.isBusy && console.lastRun != nil }
        }
        let console = workspace.openConsole(in: open, database: "SHOP")
        let ran = await run(console, "SELECT * FROM CUSTOMERS;")
        check("snowflake console: a console runs a statement on a Snowflake session of its own and shows its rows",
              ran && console.lastRun?.outcome == .succeeded && console.results.first?.rows.count == 3 && console.serverConnection is any SnowflakeConnection,
              console.messages.map(\.text).joined(separator: " | "))

        // The pickers change the console's own session.
        let model = controller.sessionModel
        _ = await waitFor(10) { model.canChange }
        SampleSnowflake.recorder.clear()
        await model.use(.warehouse, "REPORTING_WH")
        let own = await (console.serverConnection as? any SnowflakeConnection)?.context
        let listed = model.warehouses.map(\.title)
        let choices = model.choices(for: .warehouse).map(\.summary)
        check("snowflake pickers: the Warehouse picker runs USE WAREHOUSE on the console’s own session and shows it, listing each warehouse with its state",
              SampleSnowflake.recorder.sentSQL.contains("USE WAREHOUSE REPORTING_WH") && own?.warehouse == "REPORTING_WH" && model.current(.warehouse) == "REPORTING_WH"
                  && listed == ["COMPUTE_WH (Suspended)", "REPORTING_WH (Started)"] && choices == ["Suspended, X-Small", "Started, Small"] && model.problem == nil,
              "\(SampleSnowflake.recorder.sentSQL) \(listed) \(choices) \(own?.warehouse ?? "nil") \(model.current(.warehouse)) \(model.problem ?? "")")
        await model.use(.schema, "INFORMATION_SCHEMA")
        let schema = await (console.serverConnection as? any SnowflakeConnection)?.context.schema
        check("snowflake pickers: …and the Schema picker its schema", schema == "INFORMATION_SCHEMA" && model.current(.schema) == "INFORMATION_SCHEMA",
              schema ?? "nil")

        // Parameter Info.
        let help = (open.dialect as? any RelationalConsoleSupport)?.signatureHelp(in: "SELECT DATEADD(day, 1, ", cursor: 23, catalog: RelationalCompletionCatalog())
        check("snowflake console: Parameter Info shows a Snowflake function’s parameters, the one being typed marked",
              help?.label.hasPrefix("DATEADD(") == true && help?.activeParameter == 2, help?.label ?? "none")
        workspace.closeTabs { $0.console === console }

        // A session without a warehouse.
        workspace.connect(bare)
        guard let bareOpen = workspace.connection(bare.id), await waitFor(15, { bareOpen.snowflakeSession != nil }) else {
            check("snowflake console: a connection without a warehouse signs in", false)
            return
        }
        let cold = workspace.openConsole(in: bareOpen, database: "SHOP")
        _ = await run(cold, "SELECT * FROM ORDERS;")
        let said = cold.messages.first { $0.text == SnowflakeWords.noWarehouse }
        let statementError = RelationalStatementError(SnowflakeError(.noWarehouse, code: 606, sqlState: "57P03", message: "No active warehouse.").serverMessage)
        check("snowflake console: a statement that needs a warehouse, in a session without one, says so and how to choose one",
              cold.lastRun?.outcome == .failed && said?.header?.hasPrefix("Error 000606") == true && OpenConnection.message(statementError) == SnowflakeWords.noWarehouse
                  && OpenConnection.message(RelationalStatementError(RelationalMessage(severity: .error, number: 606, message: "Another kind’s 606."))) != SnowflakeWords.noWarehouse,
              cold.messages.map { ($0.header ?? "") + ": " + $0.text }.joined(separator: " | "))
        workspace.closeTabs { $0.console === cold }
    }

    private static func checkSnowflakeTables(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let customersRef = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CUSTOMERS")
        let customers = workspace.openTable(customersRef, in: open)
        let ready = await waitFor(20) { customers.details != nil && !customers.isRunning && customers.grid.rows.count == 3 }
        check("snowflake table: a table tab shows a page of a table’s rows, which change by its primary key",
              ready && customers.editing == .full, "\(customers.grid.rows.count) \(customers.runError ?? "") \(customers.editing)")
        if ready, let name = customers.grid.columnIndex(named: "NAME") {
            SampleSnowflake.recorder.clear()
            customers.grid.setValue("Biscuit the Second", row: 0, column: name)
            let submitted = await customers.submit()
            let update = SampleSnowflake.recorder.sentSQL.first { $0.hasPrefix("UPDATE SHOP.PUBLIC.CUSTOMERS SET ") }
            check("snowflake table: a changed value is saved with an UPDATE that finds the row by its key",
                  submitted && update?.contains("WHERE") == true && update?.contains("ID") == true, SampleSnowflake.recorder.sentSQL.joined(separator: " | "))
        }
        workspace.closeTabs { $0.table === customers }

        let events = workspace.openTable(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "EVENTS"), in: open)
        _ = await waitFor(20) { events.details != nil && !events.isRunning && events.grid.rows.count == 2 }
        let insertOnly = if case .insertOnly(let why) = events.editing { why.contains("no primary key") } else { false }
        check("snowflake table: a table without a primary key takes new rows but no changes, and says why",
              insertOnly && events.grid.rows.count == 2 && !events.grid.canEdit(row: 0, column: 0), "\(events.editing)")
        workspace.closeTabs { $0.table === events }

        let structure = workspace.openStructure(customersRef, in: open)
        _ = await waitFor(15) { structure.details != nil }
        if let details = structure.details, let kind = structure.structureKind, let session = open.snowflakeSession {
            let plan = try? await kind.plan([.addColumn(RelationalColumnDraft(name: "NICKNAME", type: "VARCHAR(40)"))], for: details, session: session)
            let settings = try? await kind.settings(of: details, session: session)
            check("snowflake structure: a table’s structure has columns, keys, constraints and storage, and a change shows its SQL before it runs",
                  structure.sections == [.columns, .keys, .constraints, .storage] && plan?.statements.first?.hasPrefix("ALTER TABLE SHOP.PUBLIC.CUSTOMERS ADD") == true
                      && plan?.statements.first?.contains("NICKNAME") == true && settings?.storage.contains { $0.title == "Kind" && $0.value == "Permanent" } == true,
                  (plan?.statements ?? []).joined(separator: " | "))
        } else {
            check("snowflake structure: a table’s structure opens", false)
        }
        workspace.closeTabs { $0.structure === structure }
    }

    // MARK: The menu bar

    private static func checkSnowflakeMenus(app: AppModel, from mongoWindow: MainWindowController) async {
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        typealias Q = RelationalWindowController
        typealias F = SnowflakeWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.snowflake)
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func shown(_ action: Selector) -> Bool { menuItem(action)?.isHidden == false }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }
        let names: [(Selector, String)] = [
            (#selector(Q.runQuery(_:)), "Run Statement"), (#selector(Q.runScript(_:)), "Run All"), (#selector(Q.insertDocument(_:)), "Add Row"),
            (#selector(Q.countDocuments(_:)), "Count Rows"), (#selector(Q.clearQuery(_:)), "Clear Filter"),
            (#selector(Q.openSelectedCollection(_:)), "Open Table in New Tab"), (#selector(Q.newConsole(_:)), "New Console"),
            (#selector(F.useSnowflakeWarehouse(_:)), "Use Warehouse…"), (#selector(F.useSnowflakeRole(_:)), "Use Role…"),
            (#selector(F.useSnowflakeDatabase(_:)), "Use Database…"), (#selector(F.useSnowflakeSchema(_:)), "Use Schema…"),
        ]
        let misnamed = names.filter { menuItem($0.0)?.title != $0.1 || !shown($0.0) }.map { menuItem($0.0)?.title ?? "\($0.0)" }
        check("snowflake menus: a Snowflake window’s menu bar has Table and Row menus, names the shared commands as SQL windows do, and has Use Warehouse…, Use Role…, Use Database… and Use Schema… in the Connection menu",
              menuTitle(holding: #selector(Q.showStructure(_:))) == "Table" && menuTitle(holding: #selector(Q.submitChanges(_:))) == "Row"
                  && menuTitle(holding: #selector(F.useSnowflakeWarehouse(_:))) == "Connection" && misnamed.isEmpty, misnamed.joined(separator: ", "))
        let unused: [Selector] = [#selector(Q.runBatch(_:)), #selector(Q.toggleScriptCommands(_:)), #selector(Q.checkSyntax(_:)), #selector(Q.showSessionOptions(_:))]
        check("snowflake menus: …and hides the shared commands Snowflake has no use for", unused.allSatisfy { menuItem($0)?.isHidden != false })
        MenuBuilder.follow(.mongoDB)
        check("snowflake menus: Snowflake’s own commands leave the menu bar in other kinds’ windows", menuItem(#selector(F.useSnowflakeWarehouse(_:)))?.isHidden == true)
    }
}
#endif
