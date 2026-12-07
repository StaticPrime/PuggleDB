#if DEBUG
import AppKit
import os
import PuggleDBKit

/// What every area's live checks are given: the app, and a Redshift window signed in to the local Redshift stand-in.
struct RedshiftLiveRun {
    let app: AppModel
    let controller: RedshiftWindowController
    let window: NSWindow
    let open: RelationalOpenConnection
    let session: any RedshiftSession
    /// The saved connection the window signed in with, and its password.
    let saved: SavedConnection
    let secrets: ConnectionSecrets
    /// Whether the scratch objects the window's and the Session area's checks read were made for this run
    /// (`redshiftScratchSchema`, `redshiftScratchDatabase`).
    let hasScratch: Bool
}

/// The Amazon Redshift live self-test, against a local Redshift stand-in: `-DBSelfTestRedshift YES -DBRedshiftStandIn
/// <the stand-in's line>`, which gives its endpoints, user, fake AWS endpoint, identity providers, test keys and CA, or
/// for the database alone `-DBRedshiftURL <its redshift:// URL>` with `-DBHostMap` sending the endpoint's name to the
/// stand-in's port on this Mac (DebugLaunchOptions+RedshiftLive.swift). It signs in with Redshift's own connector in a
/// Redshift window, then runs each area's live checks (`redshiftLiveAreaChecks`: `checkRedshiftLive<Area>`, in
/// `SelfTest+Redshift<Area>.swift`); `-DBSelfTestRedshiftAreas window,console` runs only those areas. An area is listed
/// exactly when it has live checks: a listed area that checks nothing fails ("redshift live <area>: the area checked
/// something"), and so does an area that checks something without being listed, or one a run names that has nothing to
/// check, so a run never stands for checks that didn't happen and never skips ones that are there. Each area has five
/// minutes (`-DBSelfTestRedshiftAreaSeconds` sets another limit): one still running then fails and is stopped, and the
/// run goes on to the next. The window's own ("window": the window, the explorer and table tabs) and the Session area's
/// read scratch objects made first and dropped at the end: a schema, `app_shop`, and a second database, `app_other`. It
/// needs nothing in front, so it runs behind other apps. Check names start "redshift live".
///
///     PuggleDB -DBSelfTestRedshift YES -DBRedshiftStandIn "$PUGGLEDB_LIVE_REDSHIFT_STANDIN" -ApplePersistenceIgnoreState YES
///     PuggleDB -DBSelfTestRedshift YES -DBRedshiftURL "$PUGGLEDB_LIVE_REDSHIFT" -DBHostMap "$PUGGLEDB_LIVE_REDSHIFT_HOSTS" \
///         -DBRedshiftCA "$(base64 < "$PUGGLEDB_LIVE_REDSHIFT_CA")" -ApplePersistenceIgnoreState YES
extension SelfTest {
    /// Whether this run is the Redshift live self-test.
    static let runsRedshiftLive = UserDefaults.standard.bool(forKey: "DBSelfTestRedshift")

    /// Every area's live checks, in the order the run checks them, and whether the area is listed: an area is
    /// listed exactly when its owner has committed live checks, and its owner lists it with them. A run checks
    /// every area, listed or not (or only those `-DBSelfTestRedshiftAreas` names), and fails a listed one that
    /// checks nothing and one that checks something without being listed.
    private static let redshiftLiveAreaChecks: [(area: String, isListed: Bool, checks: @MainActor (RedshiftLiveRun) async -> Void)] = [
        ("window", true, checkRedshiftLiveWindowArea), ("session", true, checkRedshiftLiveSession), ("console", true, checkRedshiftLiveConsole),
        ("catalog", true, checkRedshiftLiveCatalog), ("ddl", true, checkRedshiftLiveDDL), ("query", true, checkRedshiftLiveQuery),
        ("transfer", true, checkRedshiftLiveTransfer),
        ("ops", true, checkRedshiftLiveOps), ("health", true, checkRedshiftLiveHealth), ("access", true, checkRedshiftLiveAccess),
        ("sharing", true, checkRedshiftLiveSharing), ("cluster", true, checkRedshiftLiveCluster), ("signin", true, checkRedshiftLiveSignIn),
        ("connect", true, checkRedshiftLiveConnect),
    ]

    /// Every listed area, in the order the live self-test checks them.
    static let redshiftLiveAreaOrder = redshiftLiveAreaChecks.filter(\.isListed).map(\.area)

    /// The areas `-DBSelfTestRedshiftAreas` names (`redshiftNamedAreas`), or every area.
    static let redshiftLiveAreas: Set<String> = redshiftNamedAreas ?? Set(redshiftLiveAreaOrder)

    /// How long, in seconds, one area's live checks may run (`runRedshiftLiveArea`): five minutes, well past a slow
    /// area's sign-ins and reads and short of the whole run's limit, or what `-DBSelfTestRedshiftAreaSeconds` gives.
    static let redshiftLiveAreaLimit: Double = {
        let seconds = UserDefaults.standard.double(forKey: "DBSelfTestRedshiftAreaSeconds")
        return seconds > 0 ? seconds : 300
    }()

    static func runRedshiftLiveIfRequested(_ delegate: AppDelegate) {
        guard runsRedshiftLive else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB Redshift self-test")
        Task { @MainActor in
            await runRedshiftLive(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runRedshiftLive(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let connector = app.relationalConnector(for: .redshift) else {
            check("redshift live window: Redshift connections have a connector", false)
            return
        }
        guard let saved = DebugLaunchOptions.redshiftStandInConnection("Pug Shop (Redshift stand-in)") else {
            check("redshift live window: the self-test is given the stand-in’s line (-DBRedshiftStandIn) or its redshift:// URL (-DBRedshiftURL)", false)
            return
        }
        print("SELFTEST AREAS \(redshiftLiveAreaChecks.map(\.area).filter(redshiftLiveAreas.contains).joined(separator: ","))")
        if redshiftNamedAreas != nil {
            check("redshift live areas: -DBSelfTestRedshiftAreas names only the self-test’s areas", redshiftUnknownAreas.isEmpty,
                  "\(redshiftUnknownAreas.joined(separator: ",")) not among \(redshiftLiveAreaOrder.joined(separator: ","))")
            // An offline area with no live checks at all ("code") has nothing to check here.
            for area in redshiftAreaOrder where redshiftNamedAreas?.contains(area) == true && !redshiftLiveAreaChecks.contains(where: { $0.area == area }) {
                check("redshift live \(area): the area checked something", false, "the area has no live checks")
            }
        }
        let secrets = ConnectionSecrets(password: DebugLaunchOptions.redshiftStandInPassword)
        let areas = redshiftLiveAreas
        // What the window's and the Session area's checks read, made before the window signs in.
        let usesScratch = areas.contains("window") || areas.contains("session")
        var hasScratch = false
        if usesScratch {
            let problem = await redshiftScratchWithin("Making them") { await makeRedshiftScratch(saved, secrets: secrets, connector: connector) }
            check("redshift live window: the scratch schema \(redshiftScratchSchema) and a second database, \(redshiftScratchDatabase), are made on the stand-in",
                  problem == nil, problem ?? "")
            hasScratch = problem == nil
        }
        try? await app.library.save(saved, secrets: secrets)
        await runRedshiftLiveWindow(app: app, saved: saved, secrets: secrets, areas: areas, hasScratch: hasScratch)
        await app.library.delete([saved.id])
        // What the checks made goes at the end, once the window's session has closed every connection it had to the second
        // database (runRedshiftLiveWindow): Redshift drops a database no session is in.
        if usesScratch {
            let problem = await redshiftScratchWithin("Dropping them") { await dropRedshiftScratch(saved, secrets: secrets, connector: connector) }
            check("redshift live window: the scratch schema \(redshiftScratchSchema) and the second database, \(redshiftScratchDatabase), are dropped at the end, "
                      + "and are gone", problem == nil, problem ?? "")
        }
    }

    /// Signs in in a Redshift window, then runs each area's live checks there.
    private static func runRedshiftLiveWindow(app: AppModel, saved: SavedConnection, secrets: ConnectionSecrets, areas: Set<String>, hasScratch: Bool) async {
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? RedshiftWindowController, let window = controller.window,
              let open = controller.workspace.connection(saved.id) else {
            check("redshift live window: the connection opens in a Redshift window", false, "\(app.windows.map(\.kind))")
            return
        }
        let connected = await waitFor(60) { (open.redshiftSession != nil && open.databases != nil) || open.databasesError != nil || isRedshiftFailed(open) }
        let database = saved.redshift?.effectiveDatabase ?? ""
        check("redshift live window: a Redshift connection signs in to the stand-in through its endpoint’s name, and lists its databases",
              connected && open.redshiftSession != nil && open.database(database) != nil, open.databasesError ?? "\(open.state)")
        if connected, let session = open.redshiftSession {
            let run = RedshiftLiveRun(app: app, controller: controller, window: window, open: open, session: session, saved: saved, secrets: secrets,
                                      hasScratch: hasScratch)
            for (area, isListed, checks) in redshiftLiveAreaChecks where redshiftNamedAreas?.contains(area) ?? true {
                let before = passed + failed
                await runRedshiftLiveArea(area, checks, run: run)
                let checked = passed + failed != before
                if checked && !isListed {
                    check("redshift live \(area): an area with live checks is listed, so every run counts on them", false,
                          "it checked something; list it in redshiftLiveAreaChecks")
                } else if !checked && (isListed || areas.contains(area)) {
                    check("redshift live \(area): the area checked something", false, isListed ? "" : "it isn’t listed: it has no live checks yet")
                }
            }
        }
        controller.workspace.closeTabs { _ in true }
        // The window's session closes, and every connection it has with it (a console's, the pickers' and the catalog's, in
        // whichever database), before the run drops the scratch database; the workspace's own disconnect doesn't wait.
        if let session = open.redshiftSession { await session.disconnect() }
        controller.workspace.disconnect(saved.id)
        window.close()
    }

    // MARK: The scratch objects

    /// How long, in seconds, making or dropping the scratch objects may take (`redshiftScratchWithin`).
    private static let redshiftScratchLimit = 120.0

    /// Makes or drops the scratch objects (`work`) for up to `redshiftScratchLimit` seconds: why they couldn't be, in the
    /// server's words, or why it was given up on (it's cancelled), or nil.
    private static func redshiftScratchWithin(_ what: String, _ work: @escaping @MainActor () async -> String?) async -> String? {
        let outcome = OSAllocatedUnfairLock<(done: Bool, problem: String?)>(initialState: (false, nil))
        let task = Task { @MainActor in
            let problem = await work()
            outcome.withLock { $0 = (true, problem) }
        }
        guard await waitFor(redshiftScratchLimit, { outcome.withLock { $0.done } }) else {
            task.cancel()
            return what + " took more than \(Int(redshiftScratchLimit)) s, so it was given up on."
        }
        return outcome.withLock { $0.problem }
    }

    /// The schema the window's and the Session area's checks read, in the connection's database: customers (a key, three
    /// rows), orders (a key, 250 rows) and big_orders (a view of the orders over 300).
    static let redshiftScratchSchema = "app_shop"
    /// The second database, where a console moves: notes (a key, one row).
    static let redshiftScratchDatabase = "app_other"

    /// Makes the scratch objects, on sessions of their own: the schema (the connection's user owns it) and the second
    /// database by the stand-in's superuser (a user can make neither), then their tables and rows by the connection's
    /// user. What an earlier run left is dropped first. Returns why they couldn't be made, in the server's words, or nil.
    private static func makeRedshiftScratch(_ saved: SavedConnection, secrets: ConnectionSecrets, connector: any RelationalConnecting) async -> String? {
        guard let profile = saved.redshift else { return "The connection isn’t to Amazon Redshift." }
        if let problem = await dropRedshiftScratch(saved, secrets: secrets, connector: connector) { return "Dropping what an earlier run left: " + problem }
        let schema = redshiftScratchSchema, other = redshiftScratchDatabase
        let admin = redshiftScratchAdmin(saved, secrets: secrets)
        let orders = (1...250).map { id in String(format: "(%d, %d, %.2f)", id, id % 3 + 1, Double(id) * 1.5) }.joined(separator: ", ")
        let steps: [(saved: SavedConnection, secrets: ConnectionSecrets, statements: [String])] = [
            (admin.saved, admin.secrets, [
                "CREATE SCHEMA \(schema) AUTHORIZATION \(RedshiftDialect().quoteIdentifier(profile.user))", "CREATE DATABASE \(other)",
            ]),
            (saved, secrets, [
                "CREATE TABLE \(schema).customers (id integer NOT NULL, name varchar(40), city varchar(40), PRIMARY KEY (id))",
                "INSERT INTO \(schema).customers VALUES (1, 'Ada', 'Portland'), (2, 'Grace', 'Seattle'), (3, 'Linus', 'Portland')",
                "CREATE TABLE \(schema).orders (id integer NOT NULL, customer_id integer, total decimal(10,2), PRIMARY KEY (id))",
                "INSERT INTO \(schema).orders VALUES " + orders,
                "CREATE VIEW \(schema).big_orders AS SELECT id, total FROM \(schema).orders WHERE total > 300",
            ]),
            (redshiftConnection(saved, database: other), secrets, [
                "CREATE TABLE public.notes (id integer NOT NULL, body varchar(100), PRIMARY KEY (id))",
                "INSERT INTO public.notes VALUES (1, 'elsewhere')",
            ]),
        ]
        for step in steps {
            let place = "as \(step.saved.redshift?.user ?? "") in \(step.saved.redshift?.effectiveDatabase ?? "")"
            let session: any RelationalSession
            do {
                session = try await connector.connect(step.saved, secrets: step.secrets)
            } catch {
                return "Signing in \(place): " + OpenConnection.message(error)
            }
            for statement in step.statements {
                do {
                    _ = try await session.execute(statement, in: "")
                } catch {
                    await session.disconnect()
                    return String(statement.prefix(80)) + " (\(place)): " + OpenConnection.message(error)
                }
            }
            await session.disconnect()
        }
        return nil
    }

    /// Drops the scratch objects as the stand-in's superuser: the schema with what's in it, then the second database, which
    /// no session of the app's is in any more by then, and looks for both afterwards. Returns why one couldn't be dropped
    /// or is still there, in the server's words, or nil.
    private static func dropRedshiftScratch(_ saved: SavedConnection, secrets: ConnectionSecrets, connector: any RelationalConnecting) async -> String? {
        let admin = redshiftScratchAdmin(saved, secrets: secrets)
        let session: any RelationalSession
        do {
            session = try await connector.connect(admin.saved, secrets: admin.secrets)
        } catch {
            return "Signing in as \(admin.saved.redshift?.user ?? ""): " + OpenConnection.message(error)
        }
        var problems: [String] = []
        do {
            _ = try await session.execute("DROP SCHEMA IF EXISTS \(redshiftScratchSchema) CASCADE", in: "")
        } catch {
            problems.append("DROP SCHEMA: " + OpenConnection.message(error))
        }
        // The database is looked for first, so a run with nothing to drop sends no DROP DATABASE.
        let listed = try? await session.query("SELECT datname FROM pg_database WHERE datname = '\(redshiftScratchDatabase)'", in: "")
        if listed?.rows.isEmpty != true {
            // A session that has just closed may take a moment to leave the server: a few tries, half a second apart.
            var refusal: String?
            for attempt in 1...10 {
                do {
                    _ = try await session.execute("DROP DATABASE \(redshiftScratchDatabase)", in: "")
                    refusal = nil
                    break
                } catch {
                    refusal = OpenConnection.message(error)
                    if attempt < 10 { try? await Task.sleep(for: .milliseconds(500)) }
                }
            }
            if let refusal { problems.append("DROP DATABASE: " + refusal) }
        }
        for (name, sql) in [(redshiftScratchSchema, "SELECT nspname FROM pg_namespace WHERE nspname = '\(redshiftScratchSchema)'"),
                            (redshiftScratchDatabase, "SELECT datname FROM pg_database WHERE datname = '\(redshiftScratchDatabase)'")] {
            do {
                if try await !session.query(sql, in: "").rows.isEmpty { problems.append("\(name) is still there") }
            } catch {
                problems.append("Looking for \(name): " + OpenConnection.message(error))
            }
        }
        await session.disconnect()
        return problems.isEmpty ? nil : problems.joined(separator: "; ")
    }

    /// The connection as the stand-in's superuser (its line's puggle_admin), else as itself.
    private static func redshiftScratchAdmin(_ saved: SavedConnection, secrets: ConnectionSecrets) -> (saved: SavedConnection, secrets: ConnectionSecrets) {
        guard let admin = DebugLaunchOptions.redshiftStandIn?.users.first(where: { $0.isSuperuser && !$0.password.isEmpty }) else { return (saved, secrets) }
        return (redshiftConnection(saved, user: admin.name), ConnectionSecrets(password: admin.password))
    }

    /// The connection as another user, or to another database.
    static func redshiftConnection(_ saved: SavedConnection, user: String? = nil, database: String? = nil) -> SavedConnection {
        guard var profile = saved.redshift else { return saved }
        if let user { profile.user = user }
        if let database { profile.database = database }
        var copy = saved
        copy.settings = .redshift(profile)
        return copy
    }

    /// Runs one area's live checks for up to `redshiftLiveAreaLimit` seconds, and notes how long they took. An area still
    /// running then fails, naming itself, and is cancelled; the sheets and tabs it left are closed, and the run goes on to
    /// the next area, so a hang in one area can't use up the whole run's time.
    private static func runRedshiftLiveArea(_ area: String, _ checks: @escaping @MainActor (RedshiftLiveRun) async -> Void,
                                            run: RedshiftLiveRun) async {
        let began = ContinuousClock.now
        let finished = OSAllocatedUnfairLock(initialState: false)
        let task = Task { @MainActor in
            await checks(run)
            finished.withLock { $0 = true }
        }
        let limit = redshiftLiveAreaLimit, checksBefore = passed + failed
        let inTime = await waitFor(limit) { finished.withLock { $0 } }
        let took = (ContinuousClock.now - began).components
        if passed + failed != checksBefore || !inTime {
            print("SELFTEST NOTE redshift live \(area): \(String(format: "%.0f", Double(took.seconds) + Double(took.attoseconds) / 1e18)) s of the "
                + "\(Int(limit)) s allowed")
            fflush(stdout)
        }
        guard !inTime else { return }
        task.cancel()
        check("redshift live \(area): the area’s checks finish within \(Int(limit)) s", false,
              "still running when its time ran out, so it was cancelled and the run went on to the next area")
        for sheet in run.window.sheets.reversed() { run.window.endSheet(sheet) }
        run.controller.workspace.closeTabs { _ in true }
        run.controller.workspace.treeSelections = []
        run.controller.workspace.treeSelection = .connection(run.open.id)
    }

    private static func isRedshiftFailed(_ open: RelationalOpenConnection) -> Bool {
        if case .failed = open.state { true } else { false }
    }

    // MARK: The window

    /// The window's own area: the window, then, in the scratch objects, the explorer and table tabs.
    private static func checkRedshiftLiveWindowArea(_ run: RedshiftLiveRun) async {
        await checkRedshiftLiveWindow(run)
        guard run.hasScratch else { return }
        await checkRedshiftLiveExplorer(run)
        await checkRedshiftLiveTables(run)
    }

    /// The window signed in to Redshift itself: `version()` names Redshift's release, and the session reached the
    /// connection's database as its user. The window keeps a place of its own, its toolbar and Details pane say where it
    /// signed in, and Test Connection in the editor signs in as a person would, with the endpoint's certificate checked.
    private static func checkRedshiftLiveWindow(_ run: RedshiftLiveRun) async {
        let profile = run.saved.redshift
        do {
            let result = try await run.session.query("SELECT version(), current_database(), current_user", in: "")
            let row = result.rows.first ?? []
            let version = row.first.flatMap { $0 } ?? ""
            check("redshift live window: the session is Redshift’s, in the connection’s database, as its user",
                  version.contains("Redshift") && row.count == 3 && row[1] == profile?.effectiveDatabase && row[2] == profile?.user,
                  "\(row)")
        } catch {
            check("redshift live window: the session answers SELECT version()", false, "\(error)")
        }
        check("redshift live window: the window is a Redshift one, whose connection is to one database",
              run.controller.kind == .redshift && run.open.redshiftProfile?.effectiveDatabase == profile?.effectiveDatabase)
        if let line = DebugLaunchOptions.redshiftStandIn {
            let unmapped = line.hostMap.filter { NetworkHostOverrides.lookup($0.key, port: RedshiftProfile.defaultPort)?.port != $0.value.port }.map(\.key)
            check("redshift live window: the stand-in’s line sends its endpoints’ names to its ports and AWS’s requests to its fake endpoint, and connections trust its CA",
                  unmapped.isEmpty && (line.awsURL == nil || AWSServiceEndpoints.override == line.awsURL) && run.app.redshiftConnector != nil
                      && (DebugLaunchOptions.redshiftTestCA == nil || run.app.relationalConnector(for: .redshift) is RedshiftWindowConnector),
                  "\(unmapped) \(AWSServiceEndpoints.override?.absoluteString ?? "no AWS endpoint")")
        }

        let reread = AppSettings(defaults: DebugLaunchOptions.sampleDefaults).lastWindowKind
        check("redshift live window: the connection opens in a Redshift window kept under its own autosave name, and PuggleDB opens with one next time",
              run.window.frameAutosaveName == "PuggleDBRedshiftWindow" && run.app.settings.lastWindowKind == .redshift && reread == .redshift,
              "\(run.window.frameAutosaveName) \(run.app.settings.lastWindowKind) \(reread)")

        // With the explorer in front, the toolbar shows the database the connection signs in to.
        let workspace = run.controller.workspace, model = run.controller.sessionModel
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .connection(run.open.id)
        await model.refresh()
        check("redshift live window: with no tab in front, the toolbar shows the database the connection signs in to, and no schema",
              workspace.frontDatabase == profile?.effectiveDatabase && model.console == nil && model.canChooseDatabase && !model.canChooseSchema
                  && model.schema.isEmpty,
              "\(workspace.frontDatabase ?? "none") \(model.schema)")

        // The connection's Details: Redshift's version, the user signed in, and the endpoint it reaches.
        check("redshift live window: a connection’s details name Redshift’s version, the user signed in and the endpoint it reaches",
              run.open.serverDescription.hasPrefix("Amazon Redshift") && run.open.session?.user == profile?.user
                  && run.open.address == profile?.listedServer && run.open.address.hasSuffix(".redshift.amazonaws.com"),
              "\(run.open.serverDescription) | \(run.open.session?.user ?? "nobody") | \(run.open.address)")

        // A second sign-in, as Test Connection makes it in the editor: through the window's connector, with verify-full.
        let editor = RedshiftConnectionEditorState(app: run.app, draft: RedshiftConnectionDraft(saved: run.open.saved), isNew: false)
        _ = await waitFor(10) { !editor.isReadingSecrets }
        editor.test()
        let tested = await waitFor(60) { !editor.isTesting && (editor.testResult != nil || editor.testFailure != nil) }
        let steps = editor.testSteps.filter { $0.outcome == .succeeded }.map(\.kind)
        check("redshift live window: Test Connection in the editor signs in with the saved password over TLS, the endpoint’s certificate checked, and lists the databases",
              tested && profile?.sslMode == .verifyFull && editor.testResult?.tlsVersion != nil
                  && editor.testResult?.databases.contains(profile?.effectiveDatabase ?? "") == true && steps.contains(.authenticating)
                  && steps.contains(.listingDatabases),
              editor.testFailure ?? editor.testSteps.map { "\($0.kind): \($0.detail)" }.joined(separator: " | "))
        editor.close()
    }

    // MARK: The explorer

    /// A node's children, as the explorer reads them when it's expanded.
    static func redshiftChildren(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// The first node of a kind among nodes, with a title when one is given.
    static func redshiftNode(_ kind: RedshiftExplorerKind, in nodes: [RelationalExplorerNode], titled title: String? = nil) -> RelationalExplorerNode? {
        nodes.first { node in node.kind == kind.rawValue && (title.map { node.title == $0 } ?? true) }
    }

    /// The explorer, as a person reads it: the databases and the cluster, a database's schemas, a schema's folders and
    /// what's in them, a table's columns and key, a table's details, and a table opened from the tree.
    private static func checkRedshiftLiveExplorer(_ run: RedshiftLiveRun) async {
        let open = run.open, workspace = run.controller.workspace, explorer = run.controller.explorer
        let profile = run.saved.redshift
        let database = profile?.effectiveDatabase ?? "dev", schema = redshiftScratchSchema
        await open.loadExplorerRoots()
        let roots = open.explorerRoots ?? []
        let cluster = redshiftNode(.cluster, in: roots)
        check("redshift live explorer: the explorer shows the databases first, and the cluster the window signed in to last",
              roots.first?.title == "Databases" && cluster != nil && roots.last?.id == cluster?.id && cluster?.detail == profile?.effectiveClusterIdentifier,
              roots.map { $0.title + ($0.detail.map { " (\($0))" } ?? "") }.joined(separator: ", "))

        let databases = await redshiftChildren(redshiftNode(.databases, in: roots), in: open)
        let schemas = await redshiftChildren(redshiftNode(.database, in: databases, titled: database), in: open)
        let schemaNames = schemas.filter { $0.kind == RedshiftExplorerKind.schema.rawValue }.map(\.title)
        let firstSystem = schemas.firstIndex { $0.values["system"] == "true" } ?? schemas.endIndex
        check("redshift live explorer: the databases are listed, the window’s marked as current, and a database lists its schemas, Redshift’s own last",
              redshiftNode(.database, in: databases, titled: database)?.values["current"] == "true"
                  && redshiftNode(.database, in: databases, titled: redshiftScratchDatabase) != nil && schemaNames.contains(schema) && schemaNames.contains("public")
                  && schemas[firstSystem...].allSatisfy { $0.values["system"] == "true" || $0.kind == RedshiftExplorerKind.notice.rawValue },
              "\(databases.map(\.title)) \(schemaNames) \(open.explorerErrors.values.joined(separator: " | "))")

        let folders = await redshiftChildren(redshiftNode(.schema, in: schemas, titled: schema), in: open)
        let tables = await redshiftChildren(redshiftNode(.tables, in: folders), in: open)
        let views = await redshiftChildren(redshiftNode(.views, in: folders), in: open)
        check("redshift live explorer: a schema has Tables, Views, Functions and Procedures, and lists its tables and views in them",
              folders.map(\.title) == ["Tables", "Views", "Functions", "Procedures"] && tables.map(\.title).sorted() == ["customers", "orders"]
                  && views.map(\.title) == ["big_orders"],
              "\(folders.map(\.title)) \(tables.map(\.title)) \(views.map(\.title)) \(open.explorerErrors.values.joined(separator: " | "))")
        guard let customers = redshiftNode(.table, in: tables, titled: "customers") else { return }

        let parts = await redshiftChildren(customers, in: open)
        let columns = await redshiftChildren(redshiftNode(.columns, in: parts), in: open)
        let keys = await redshiftChildren(redshiftNode(.keys, in: parts), in: open)
        check("redshift live explorer: a table lists its columns with their types, and its primary key",
              columns.map(\.title) == ["id", "name", "city"] && columns.first?.detail == "integer, not null" && columns.last?.detail == "character varying(40)"
                  && keys.map(\.kind) == [RedshiftExplorerKind.primaryKey.rawValue] && keys.first?.detail == "id",
              columns.map { "\($0.title): \($0.detail ?? "")" }.joined(separator: ", ") + " | " + keys.map { "\($0.title): \($0.detail ?? "")" }.joined(separator: ", "))

        // The Details pane, as the inspector reads it.
        let details = workspace.areaState("explorer.details") { RelationalDetailsModel() }
        let selection = RelationalTreeSelection.node(open.id, customers)
        explorer.select([selection])
        await details.load(selection, connection: open, kind: run.controller, force: true)
        check("redshift live explorer: a table’s details have its columns and its primary key",
              details.details?.object.ref.name == "customers" && details.details?.columns.map(\.name) == ["id", "name", "city"]
                  && details.details?.constraints.contains { $0.kind == .primaryKey } == true,
              details.detailsError ?? "\(details.details?.columns.map(\.name) ?? [])")

        // Return on a table in the tree opens its rows in a tab.
        let revealed = await explorer.reveal(customers, in: open)
        explorer.openSelected()
        let opened = await waitFor(10) { workspace.selectedTab?.table?.object == customers.object }
        check("redshift live explorer: Return on a table in the tree opens its rows in a tab", revealed && opened, "\(revealed) \(workspace.tabs.count) tabs")
        workspace.closeTabs { $0.table != nil }
        workspace.treeSelections = []
        workspace.treeSelection = .connection(open.id)
    }

    // MARK: Table tabs

    /// A table tab's ids, as its grid shows them.
    private static func redshiftIDs(_ table: RelationalTableModel) -> [String] {
        guard let column = table.grid.columnIndex(named: "id") else { return [] }
        return (0..<table.grid.rows.count).compactMap { table.grid.value(row: $0, column: column) }
    }

    /// Runs a table tab's query again with a filter and an order, and waits for its page.
    private static func runRedshiftTable(_ table: RelationalTableModel, where clause: String, orderBy: String = "") async -> Bool {
        table.whereClause = clause
        table.orderBy = orderBy
        table.run()
        try? await Task.sleep(for: .milliseconds(30))
        return await waitFor(30) { !table.isRunning && table.ranQuery?.whereClause == clause && table.ranQuery?.orderBy == orderBy }
    }

    /// Table tabs: a page of a table's rows in its primary key's order, the next page, a filter and an order from the
    /// filter bar, the rows they find counted, a filter Redshift refuses in its words, and a view's rows.
    private static func checkRedshiftLiveTables(_ run: RedshiftLiveRun) async {
        let workspace = run.controller.workspace, open = run.open
        let database = run.saved.redshift?.effectiveDatabase ?? "dev"
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: redshiftScratchSchema, name: name) }
        defer { workspace.closeTabs { $0.table != nil } }

        let orders = workspace.openTable(ref("orders"), in: open)
        let ready = await waitFor(30) { orders.details != nil && !orders.isRunning && orders.ranQuery != nil }
        let size = orders.pagination.pageSize
        let first = redshiftIDs(orders)
        check("redshift live table: a table tab reads a page of a table’s rows in its primary key’s order",
              ready && orders.runError == nil && first.count == min(size, 250) && first.first == "1" && first.last == String(min(size, 250)),
              "\(first.count) rows, page size \(size) \(orders.runError ?? orders.detailsError ?? "")")
        orders.nextPage()
        try? await Task.sleep(for: .milliseconds(30))
        _ = await waitFor(30) { !orders.isRunning && orders.pagination.pageIndex == 1 }
        let second = redshiftIDs(orders)
        check("redshift live table: Next Page reads the rows after them", second.first == String(size + 1) && second.count == min(size, max(250 - size, 0)),
              "\(second.first ?? "none") \(second.count) \(orders.runError ?? "")")
        let filtered = await runRedshiftTable(orders, where: "total > 150")
        let big = redshiftIDs(orders)
        let sorted = await runRedshiftTable(orders, where: "total > 150", orderBy: "total DESC")
        let biggest = redshiftIDs(orders).first
        orders.countRows()
        let counted = await waitFor(30) { orders.exactTotal != nil && !orders.isCounting }
        check("redshift live table: a filter and an order from the filter bar go into the page’s query, and the rows they find are counted",
              filtered && big.first == "101" && big.count == min(size, 150) && sorted && biggest == "250" && counted && orders.exactTotal == 150,
              "\(big.first ?? "none") \(biggest ?? "none") \(orders.exactTotal ?? -1) \(orders.runError ?? "")")
        _ = await runRedshiftTable(orders, where: "no_such_column = 1")
        check("redshift live table: a filter Redshift refuses shows its error in the tab, in Redshift’s words",
              orders.runError?.contains("no_such_column") == true && orders.runError?.contains("Error Domain") == false && orders.grid.rows.isEmpty,
              orders.runError ?? "no error")
        workspace.closeTabs { $0.table === orders }

        let view = workspace.openTable(ref("big_orders"), in: open)
        let viewShown = await waitFor(30) { view.details != nil && !view.isRunning && view.ranQuery != nil }
        let readOnly = if case .none = view.editing { true } else { false }
        check("redshift live table: a view’s rows show, read-only", viewShown && readOnly && view.runError == nil && view.grid.rows.count == min(view.pagination.pageSize, 50),
              "\(view.editing) \(view.grid.rows.count) \(view.runError ?? view.detailsError ?? "")")
    }
}
#endif
