import AppKit
import PuggleDBKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var app: AppModel!

    func applicationWillFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        #if DEBUG
        // The Aurora and Redshift stand-ins' endpoints (`-DBHostMap`, `-DBAWSEndpoint`, `-DBAuroraStandIn`,
        // `-DBRedshiftStandIn`), before anything connects.
        DebugLaunchOptions.applyNetworkOverrides()
        #endif
        app = makeAppModel()
        NSApp.mainMenu = MenuBuilder.makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "DBDark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if UserDefaults.standard.bool(forKey: "DBLight") { NSApp.appearance = NSAppearance(named: .aqua) }
        #endif
        // The splash screen and the update check come first; the window waits for them (see UpdateController), so an
        // update that restarts PuggleDB as it opens doesn't cut anything off as it starts.
        let updates = UpdateController.shared
        updates.onLaunch = { [weak self] in self?.finishOpening() }
        updates.onHandoff = { [weak self] handoff in
            if let handoff = LaunchHandoff(handoff) { self?.perform(handoff) }
        }
        updates.settleBeforeRestart = { [weak self] ready in
            self?.app.disconnectAll()
            ready(true)
        }
        updates.start()
        stopOpeningAtLogin()
    }

    /// PuggleDB never opens by itself when you log in: if it was ever added to the apps that open at login, it's taken
    /// back out. (Sample runs leave the Mac's login items alone.)
    private func stopOpeningAtLogin() {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return }
        #endif
        Task.detached(priority: .utility) {
            let service = SMAppService.mainApp
            guard service.status == .enabled || service.status == .requiresApproval else { return }
            try? await service.unregister()
        }
    }

    /// What opening PuggleDB does once the splash screen is gone: a window of the kind used last opens, with the
    /// Connection Manager in front of it when nothing is connected yet.
    private func finishOpening() {
        var kind = app.settings.lastWindowKind
        #if DEBUG
        if let debugKind = DebugLaunchOptions.windowKind { kind = debugKind }
        #endif
        let window = app.showFrontmostWindow(opening: kind)
        #if DEBUG
        DebugLaunchOptions.runIfRequested(self)
        SelfTest.runIfRequested(self)
        SelfTest.runPostgresIfRequested(self)
        SelfTest.runRedisIfRequested(self)
        SelfTest.runSQLServerIfRequested(self)
        SelfTest.runMySQLIfRequested(self)
        SelfTest.runAuroraIfRequested(self)
        SelfTest.runMySQLWorkflowIfRequested(self)
        SelfTest.runMariaDBIfRequested(self)
        SelfTest.runSnowflakeLiveIfRequested(self)
        SelfTest.runRedshiftLiveIfRequested(self)
        SelfTest.runDynamoDBLiveIfRequested(self)
        if DebugLaunchOptions.isAutomated { return }
        #endif
        if app.settings.showsConnectionManagerAtLaunch {
            window.showConnectionManager(nil)
        }
        // Scheduled tasks run while PuggleDB is open; one missed while it was closed runs now.
        app.tasks.startScheduler()
    }

    /// The saved connections with the real servers and keychain, or (in debug runs that ask for them) the sample
    /// connections and the in-memory sample server.
    private func makeAppModel() -> AppModel {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.makeSampleAppModel() }
        #endif
        return AppModel(store: ConnectionLibraryStore(fileURL: ConnectionLibraryStore.defaultFileURL()),
                        secrets: KeychainSecretStore(service: "com.pugglesoft.PuggleDB.connections"),
                        connector: AppModel.liveConnector(),
                        defaults: .standard,
                        queries: .onDisk(),
                        tasks: .onDisk())
    }

    // MARK: Windows

    /// Window ▸ PuggleDB (and the Dock icon): the database window in front comes forward, or one opens.
    @objc func showMainWindow(_ sender: Any?) {
        // Not while PuggleDB is still opening (or updating as it opens): the window opens once it has.
        guard UpdateController.shared.hasLaunched else { return }
        app.showFrontmostWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow(nil) }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Never while macOS's installer is changing PuggleDB (see UpdateController).
        if UpdateController.shared.isInstalling { return .terminateCancel }
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return .terminateNow }
        #endif
        // Consoles with transactions open lose them, table tabs their changes that haven't been submitted, and SQL
        // windows' structure tabs their changes that haven't been applied; Redis windows' Pub/Sub subscriptions and
        // Profilers stop, and SQL Server windows' Query Profilers; Extended Events sessions keep running on the server.
        // MySQL windows' tools ask what they need to.
        if PostgresConsoleModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if PostgresTableModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if RedisWorkspaceModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if RelationalConsoleModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if RelationalTableModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if RelationalStructureModel.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if SQLServerWindowController.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        if MySQLWindowController.confirmQuitting(app) == .terminateCancel { return .terminateCancel }
        let running = app.operations.running
        guard !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = running.count == 1 ? "“\(running[0].title)” is still running." : "\(running.count) operations are still running."
        alert.informativeText = "Quitting stops them where they are: an import or copy keeps what it has written so far, and an export leaves no file."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        app.disconnectAll()
    }

    // MARK: Links

    /// The link schemes PuggleDB opens (its Info.plist's URL types).
    static let connectionSchemes: Set<String> = ["mongodb", "mongodb+srv", "postgresql", "postgres", "redis", "rediss", "sqlserver", "mssql", "mysql", "mariadb",
                                                   "snowflake", "redshift", "dynamodb"]

    /// `mongodb://`, `mongodb+srv://`, `postgresql://`, `postgres://`, `redis://`, `rediss://`, `sqlserver://`,
    /// `mssql://`, `mysql://`, `mariadb://`, `snowflake://`, `redshift://` and `dynamodb://` links from other apps open
    /// a new connection with those settings, in the editor for its kind (a `mysql://` link to an Amazon RDS host opens
    /// Amazon Aurora MySQL's, a `mariadb://` link MariaDB's, a `postgresql://` link to an Amazon Redshift endpoint
    /// Redshift's), once PuggleDB has opened (in the new version, without its password, should PuggleDB restart to
    /// finish updating first). Nothing connects, and no password is saved, until the person says so in the editor.
    ///
    /// SQLite database files from Finder (Open With, or dragged onto the Dock icon) open in a SQLite window, through
    /// their saved connection or a new one named after the file (`SQLiteFileOpening`).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where Self.connectionSchemes.contains(url.scheme?.lowercased() ?? "") {
            let handoff = LaunchHandoff.connectionString(url.absoluteString)
            UpdateController.shared.whenLaunched(handoff: handoff.forNewCopy) { [weak self] in self?.perform(handoff) }
        }
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty {
            // Bookmarks are made now, while PuggleDB may reach the files: a restart to finish updating hands them over.
            let handoff = LaunchHandoff.databaseFiles(files.map(SQLiteFileOpening.GivenFile.init))
            UpdateController.shared.whenLaunched(handoff: handoff.forNewCopy) { [weak self] in self?.perform(handoff) }
        }
    }

    /// Opens what a link asked for, here or in the copy before this one, which handed it over: the Connection Manager,
    /// over the window in front, where connecting sends the connection to a window of its kind.
    private func perform(_ handoff: LaunchHandoff) {
        switch handoff {
        case let .connectionString(text):
            guard UpdateController.shared.hasLaunched else { return }
            app.showFrontmostWindow().newConnection(fromConnectionString: text)
        case let .databaseFiles(files):
            guard UpdateController.shared.hasLaunched else { return }
            Task { await SQLiteFileOpening.open(files, in: app) }
        }
    }

    // MARK: SQLite's database files

    /// File ▸ Open…: SQLite database files chosen in an open panel, each in a SQLite window.
    @objc func openDatabaseFile(_ sender: Any?) {
        guard UpdateController.shared.hasLaunched else { return }
        SQLiteFileOpening.chooseAndOpen(in: app)
    }

    /// File ▸ New SQLite Database…: a new, empty database where the person chooses, in a SQLite window.
    @objc func newSQLiteDatabase(_ sender: Any?) {
        guard UpdateController.shared.hasLaunched else { return }
        SQLiteFileOpening.createAndOpen(in: app)
    }

    @objc func showAboutWindow(_ sender: Any?) { AboutWindowController.show() }

    /// PuggleDB ▸ Check for Updates…: what it finds shows on the window in front.
    @objc func checkForUpdates(_ sender: Any?) {
        // The database's window, not a panel or popover that has the keyboard just now.
        UpdateController.shared.checkForUpdates(in: NSApp.mainWindow ?? NSApp.keyWindow)
    }

    @objc func showSettings(_ sender: Any?) { SettingsWindowController.show(app) }
}

/// Something PuggleDB was asked to open as it started, kept for the new version should PuggleDB restart to finish
/// updating first (see UpdateController): a connection string to make a connection from, or SQLite database files to open.
enum LaunchHandoff: Codable {
    case connectionString(String)
    /// Database files from Finder, with bookmarks made while this copy could reach them, so the new copy can too.
    case databaseFiles([SQLiteFileOpening.GivenFile])

    var encoded: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    /// What the new copy is given in the defaults, should PuggleDB restart to finish updating before this is opened: the
    /// link's settings as its kind writes them, never its password or another secret, which the defaults would keep on
    /// disk (the person types it in the new copy's editor); nothing for a link that can't be read.
    var forNewCopy: String? {
        switch self {
        case let .connectionString(text): Self.withoutSecrets(text).map { LaunchHandoff.connectionString($0).encoded }
        // A file's path and bookmark: no secrets.
        case .databaseFiles: encoded
        }
    }

    private static func withoutSecrets(_ text: String) -> String? {
        switch ConnectionManagerState.kind(ofConnectionString: text) {
        case .mongoDB?: (try? ConnectionString.parse(text)).map { ConnectionString.format($0) }
        case .postgreSQL?: (try? PostgresConnectionString.parse(text)).map { PostgresConnectionString.format($0.profile) }
        case .redis?: (try? RedisConnectionString.parse(text)).map { RedisConnectionString.format($0.profile) }
        case .sqlServer?, .azureSQL?: (try? SQLServerConnectionString.parse(text)).map { SQLServerConnectionString.format($0.profile) }
        case let kind? where kind.windowKind == .mySQL: (try? MySQLConnectionString.parse(text, kind: kind)).map { MySQLConnectionString.format($0.profile) }
        case .sqlite?: (try? SQLiteConnectionString.parse(text)).map { SQLiteConnectionString.format($0) }
        case .snowflake?: (try? SnowflakeConnectionString.parse(text)).map { SnowflakeConnectionString.format($0.profile) }
        case .redshift?: (try? RedshiftConnectionString.parse(text)).map { RedshiftConnectionString.format($0.profile) }
        // A link's settings; pasted keys' secret and session token are left behind.
        case .dynamoDB?: (try? DynamoDBConnectionString.parse(text)).map { DynamoDBConnectionString.format($0.profile) }
        default: nil
        }
    }

    init?(_ encoded: String) {
        guard let handoff = try? JSONDecoder().decode(LaunchHandoff.self, from: Data(encoded.utf8)) else { return nil }
        self = handoff
    }
}
