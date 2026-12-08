#if DEBUG
import AppKit
import PuggleDBKit

/// Launch arguments for checking the app without clicking through it, all starting with `DB`:
/// `-DBSampleData YES` uses made-up sample connections to PuggleDB's in-memory sample server instead of the saved
/// connections, the keychain and real servers; `-DBSnapshot <file name>` writes a PNG of the window to the app's
/// temporary folder (and with `-DBSnapshotPrint YES` prints it as base64) and quits. The rest set up what the snapshot
/// shows (see `setUp`).
enum DebugLaunchOptions {
    static var defaults: UserDefaults { .standard }

    /// A launch argument's text exactly as given. (Through UserDefaults, `-DBQuery '{ a: 1 }'` would be read as a
    /// property list, not text.)
    static func rawArgument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-" + name), arguments.indices.contains(index + 1) else {
            // The MariaDB self-test runs MySQL's checks too: they sign in again with MariaDB's password.
            if name == "DBMySQLPassword", defaults.bool(forKey: "DBSelfTestMariaDB") { return rawArgument("DBMariaDBPassword") }
            return nil
        }
        return arguments[index + 1]
    }

    /// Snapshots and the self-test always use the sample data, so automated runs never touch real connections, the
    /// keychain or any server.
    static var usesSampleData: Bool {
        defaults.bool(forKey: "DBSampleData") || isAutomated
    }

    /// A self-test or a snapshot: no Connection Manager at launch, no splash.
    static var isAutomated: Bool {
        defaults.bool(forKey: "DBSelfTest") || defaults.bool(forKey: "DBSelfTestPostgres") || defaults.bool(forKey: "DBSelfTestRedis")
            || defaults.bool(forKey: "DBSelfTestSQLServer") || defaults.bool(forKey: "DBSelfTestMySQL") || defaults.bool(forKey: "DBSelfTestAurora")
            || defaults.bool(forKey: "DBSelfTestMySQLWorkflow") || defaults.bool(forKey: "DBSelfTestMariaDB") || defaults.bool(forKey: "DBSelfTestSnowflake")
            || defaults.bool(forKey: "DBSelfTestRedshift") || defaults.bool(forKey: "DBSelfTestDynamoDB")
            || defaults.string(forKey: "DBSnapshot") != nil
    }

    /// `-DBWindowKind postgresql` (or `mongodb`, `redis`, `sqlserver`, `mysql`, `snowflake`, `redshift` or `dynamodb`): the kind of window
    /// PuggleDB opens with, whatever was used last.
    static var windowKind: DatabaseKind? {
        defaults.string(forKey: "DBWindowKind").flatMap { DatabaseKind(rawValue: $0.lowercased()) }
    }

    /// The sample PostgreSQL connection's port: 55432, or `-DBPostgresPort` for a server of one's own.
    static var samplePostgresPort: Int {
        let port = defaults.integer(forKey: "DBPostgresPort")
        return port > 0 ? port : 55432
    }

    /// The made-up PostgreSQL server (`SamplePostgres`) in place of PuggleDB's PostgreSQL client: for the self-test,
    /// and for a PostgreSQL window's sample connections (`-DBWindowKind postgresql -DBConnect …`). Other sample runs
    /// reach the sample PostgreSQL connection's server on this Mac.
    static var usesSamplePostgres: Bool {
        // `-DBLivePostgres YES` keeps PuggleDB's PostgreSQL client, for screenshots against a real server (the sample
        // connection's 127.0.0.1:55432, or `-DBPostgresPort`'s).
        if defaults.bool(forKey: "DBLivePostgres") { return false }
        return defaults.bool(forKey: "DBSelfTest") || (windowKind == .postgreSQL && defaults.string(forKey: "DBConnect") != nil)
    }

    /// The sample Redis connection's port: 56379, or `-DBRedisPort` for a server of one's own.
    static var sampleRedisPort: Int {
        let port = defaults.integer(forKey: "DBRedisPort")
        return port > 0 ? port : 56379
    }

    /// The sample Redis server (`SampleRedis`) in place of PuggleDB's Redis client: for the main self-test, and for a
    /// Redis window's sample connections (`-DBWindowKind redis -DBConnect …`). Other sample runs, and the Redis self-test,
    /// reach the sample Redis connection's server on this Mac.
    static var usesSampleRedis: Bool {
        // `-DBLiveRedis YES` keeps PuggleDB's Redis client, for screenshots against a real server (the sample
        // connection's 127.0.0.1:56379, or `-DBRedisPort`'s).
        if defaults.bool(forKey: "DBLiveRedis") { return false }
        return defaults.bool(forKey: "DBSelfTest") || (windowKind == .redis && defaults.string(forKey: "DBConnect") != nil)
    }

    /// The sample SQL Server connection's port: 51433, or `-DBSQLServerPort` for a server of one's own (the SQL Server
    /// self-test's).
    static var sampleSQLServerPort: Int {
        let port = defaults.integer(forKey: "DBSQLServerPort")
        return port > 0 ? port : 51_433
    }

    /// The made-up SQL Server (`SampleSQLServer`) in place of PuggleDB's SQL Server client: for the main self-test, and
    /// for a SQL Server window's sample connections (`-DBWindowKind sqlserver -DBConnect …`). Other sample runs, and the
    /// SQL Server self-test, reach the sample SQL Server connection's server on this Mac.
    static var usesSampleSQLServer: Bool {
        // `-DBLiveSQLServer YES` keeps PuggleDB's SQL Server client, for screenshots against a real server (the sample
        // connection's 127.0.0.1:51433, or `-DBSQLServerPort`'s, signing in as `-DBSQLServerUser` (sa) with
        // `-DBSQLServerPassword`).
        if defaults.bool(forKey: "DBLiveSQLServer") { return false }
        return defaults.bool(forKey: "DBSelfTest") || (windowKind?.windowKind == .sqlServer && defaults.string(forKey: "DBConnect") != nil)
    }

    /// The sample SQL Server connection: "Pug Shop (SQL Server)" at 127.0.0.1:`sampleSQLServerPort`, database `pugshop`,
    /// as `-DBSQLServerUser` (sa); an Azure SQL Database one with `-DBSQLServerAzure YES`. The made-up server answers it
    /// whatever its settings; a real one needs `-DBSQLServerPassword`.
    static var sampleSQLServerConnection: SavedConnection {
        let user = defaults.string(forKey: "DBSQLServerUser").flatMap { $0.isEmpty ? nil : $0 } ?? "sa"
        return SavedConnection(sqlServer: SQLServerProfile(id: SQLServerProfile.ID(UUID()), name: "Pug Shop (SQL Server)", color: .yellow,
                                                           kind: defaults.bool(forKey: "DBSQLServerAzure") ? .azureSQL : .sqlServer, host: "127.0.0.1",
                                                           port: sampleSQLServerPort, database: "pugshop", authentication: .sqlLogin(user: user),
                                                           trustServerCertificate: true))
    }

    /// A fresh folder for what sample runs keep (downloaded updates), so the real ones are never touched.
    static let sampleStorage = FileManager.default.temporaryDirectory
        .appendingPathComponent("PuggleDB Sample \(UUID().uuidString)", isDirectory: true)

    /// Settings for sample runs, emptied at launch so every run starts the same way.
    static let sampleDefaults: UserDefaults = {
        let name = "com.pugglesoft.PuggleDB.sample"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    /// The sample connections, all to the in-memory sample server: one as it is, one read-only (as production should
    /// be), and one in a folder; then one to PostgreSQL on this Mac (127.0.0.1:55432: a throwaway server in Docker, say),
    /// one to Redis on this Mac (127.0.0.1:56379, database 0) and one to SQL Server on this Mac (127.0.0.1:51433,
    /// `pugshop`); and for the MySQL self-test and MySQL windows, one to MySQL or Amazon Aurora MySQL (a MySQL server on
    /// this Mac, see `sampleMySQLConnection`).
    static func makeSampleAppModel() -> AppModel {
        // `-DBLiveURI mongodb://…`: one connection to a real server instead (a throwaway one in Docker, say), with the
        // sample settings and nothing saved.
        if let uri = rawArgument("DBLiveURI"), let components = try? ConnectionString.parse(uri) {
            var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Live Test", color: .blue)
            profile.apply(components)
            let library = ConnectionLibrary(connections: [SavedConnection(mongoDB: profile)])
            let secrets = MemorySecretStore()
            if let password = components.password {
                Task { try? await secrets.setSecrets(ConnectionSecrets(password: password), for: profile.id) }
            }
            return AppModel(store: nil, secrets: secrets, connector: AppModel.liveConnector(), defaults: sampleDefaults, initialLibrary: library)
        }
        let server = SampleData.makeServer()
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(),
                                             appVersion: AboutView.shortVersion)
        let folder = ConnectionFolder(name: "Staging")
        func profile(_ name: String, _ host: String, _ color: ConnectionColor, readOnly: Bool = false, port: Int? = nil) -> ConnectionProfile {
            var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: name, color: color, isReadOnly: readOnly,
                                            endpoint: .hosts([HostAddress(host: host, port: port)]))
            profile.lastConnectedAt = Date().addingTimeInterval(-3600 * 26)
            return profile
        }
        let library = ConnectionLibrary(folders: [folder], connections: [
            SavedConnection(mongoDB: profile("Pug Shop (local)", "localhost", .green)),
            SavedConnection(mongoDB: profile("Pug Shop (production)", "db.pugshop.example", .red, readOnly: true)),
            SavedConnection(mongoDB: profile("Analytics", "analytics.example", .purple, port: 27018), folderID: folder.id),
            SavedConnection(postgreSQL: PostgresProfile(id: PostgresProfile.ID(UUID()), name: "Pug Shop (PostgreSQL)", color: .blue,
                                                        hosts: [PostgresHost(host: "127.0.0.1", port: samplePostgresPort)], database: "pugshop",
                                                        username: "postgres")),
            SavedConnection(redis: RedisProfile(id: RedisProfile.ID(UUID()), name: "Pug Cache (Redis)", color: .orange,
                                                hosts: [RedisHost(host: "127.0.0.1", port: sampleRedisPort)], database: 0)),
            sampleSQLServerConnection,
        ] + (usesSampleMySQL ? [sampleMySQLConnection] : []) + (usesSampleMariaDB ? [sampleMariaDBConnection] : [])
            + (usesSampleSnowflakeWindow ? [sampleSnowflakeConnection] : []) + (usesSampleRedshiftWindow ? [sampleRedshiftConnection] : [])
            + (usesSampleDynamoDBWindow ? sampleDynamoDBConnections : []))
        let secrets = MemorySecretStore()
        // A real SQL Server's password (`-DBSQLServerPassword`), kept in memory only.
        if let password = rawArgument("DBSQLServerPassword"), let sqlServer = library.connections.first(where: { $0.kind.windowKind == .sqlServer }) {
            Task { try? await secrets.setSecrets(ConnectionSecrets(password: password), for: sqlServer.id) }
        }
        // The made-up DynamoDB account's secret access key, kept in memory only.
        for dynamoDB in library.connections where dynamoDB.kind == .dynamoDB {
            Task { try? await secrets.setSecrets(SampleDynamoDB.secrets, for: dynamoDB.id) }
        }
        // A real MySQL server's password (`-DBMySQLPassword`), kept in memory only.
        if let password = rawArgument("DBMySQLPassword"), let mySQL = library.connections.first(where: { $0.kind.windowKind == .mySQL }) {
            Task { try? await secrets.setSecrets(ConnectionSecrets(password: password), for: mySQL.id) }
        }
        var relationalConnectors: [DatabaseKind: any RelationalConnecting] = [:]
        if usesSampleSQLServer { relationalConnectors[.sqlServer] = SampleSQLServer.connector }
        if usesSampleSnowflake { relationalConnectors[.snowflake] = SampleSnowflake.connector }
        if usesSampleRedshift { relationalConnectors[.redshift] = SampleRedshift.connector }
        // The main self-test's MySQL connections never connect (but for those its checks give a made-up server), and never
        // reach PuggleDB's MySQL client. With `-DBMySQLSample`, everything MySQL goes through that made-up connector (the
        // editor's Test Connection too: `-DBManager mysql-edit -DBTest YES -DBMySQLSample mariadb` shows the refusal).
        if defaults.bool(forKey: "DBSelfTest") {
            relationalConnectors[.mySQL] = MadeUpMySQLConnector(behavior: .unreachable)
        } else if let madeUp = madeUpMySQLConnector {
            relationalConnectors[.mySQL] = madeUp
        }
        return AppModel(store: nil, secrets: secrets, connector: connector, defaults: sampleDefaults, initialLibrary: library,
                        queries: sampleQueries(connection: library.connections[0]),
                        postgresConnector: usesSamplePostgres ? SamplePostgres.connector : nil,
                        postgresCatalog: usesSamplePostgres ? SamplePostgres.catalog : .live,
                        redisConnector: usesSampleRedis ? SampleRedis.connector : nil,
                        relationalConnectors: relationalConnectors,
                        dynamoDBConnector: usesSampleDynamoDB ? SampleDynamoDB.connector : nil)
    }

    /// A few saved queries and some history on the sample connection, kept in memory only.
    private static func sampleQueries(connection: SavedConnection) -> QueryLibraryModel {
        let model = QueryLibraryModel(libraryStore: nil, historyStore: nil)
        func target(_ database: String, _ collection: String? = nil) -> QueryTarget {
            QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database, collection: collection)
        }
        model.edit { library in
            let reports = library.addFolder(named: "Reports")
            let clinic = library.addFolder(named: "Pet Clinic")
            library.save(SavedQuery(name: "Gold and Platinum customers", body: .find(QueryText(filter: #"{ "loyalty.tier": { $in: ["Gold", "Platinum"] } }"#,
                                                                                                sort: #"{ "loyalty.points": -1 }"#)),
                                    target: target("shop", "customers")))
            library.save(SavedQuery(name: "Revenue by month", folderID: reports.id, body: .aggregation(AggregationQuery(stages: [
                PipelineStage(operatorName: "$match", body: "{\n  status: \"delivered\"\n}"),
                PipelineStage(operatorName: "$group", body: "{\n  _id: { $dateToString: { format: \"%Y-%m\", date: \"$orderedAt\" } },\n  revenue: { $sum: \"$total\" },\n  orders: { $sum: 1 }\n}"),
                PipelineStage(operatorName: "$sort", body: "{\n  _id: 1\n}"),
            ])), target: target("shop", "orders")))
            library.save(SavedQuery(name: "Pugs due a checkup", folderID: clinic.id, body: .find(QueryText(filter: #"{ breed: "Pug" }"#, sort: "{ name: 1 }")),
                                    target: target("petclinic", "pets")))
            library.save(SavedQuery(name: "Collection sizes", body: .script("db.getCollectionNames().forEach(name => {\n  print(name, db.getCollection(name).countDocuments())\n})"),
                                    target: target("shop")))
        }
        model.record(.find(QueryText(filter: #"{ vip: true }"#)), target: target("shop", "customers"))
        model.record(.find(QueryText(filter: #"{ "address.city": "Portland" }"#, sort: "{ createdAt: -1 }")), target: target("shop", "customers"))
        return model
    }

    static func runIfRequested(_ delegate: AppDelegate) {
        guard let name = defaults.string(forKey: "DBSnapshot") else {
            if usesSampleData, !defaults.bool(forKey: "DBSelfTest") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { setUp(delegate) } }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { setUp(delegate) }
        if let labels = defaults.string(forKey: "DBClickSegments") {
            Task { @MainActor in await clickSegments(labels.split(separator: ",").map(String.init)) }
        }
        let delay = defaults.double(forKey: "DBSnapshotDelay") > 0 ? defaults.double(forKey: "DBSnapshotDelay") : 2.6
        // A timer in the common modes fires while a menu is open, too.
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { snapshot(name, delegate: delegate) } }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// `-DBConnect 1` connects to a sample connection (1-based; `all` for every one); `-DBOpen shop.orders` opens a
    /// collection; `-DBView tree|table|json` picks its view; `-DBQuery '{ … }'`, `-DBProjection`, `-DBSort` set the query
    /// bar before it runs; `-DBBuilder YES` shows the visual query builder (with conditions, if a query was given);
    /// `-DBStepInto items` steps the table into a field; `-DBExpand YES` opens the tree's first document;
    /// `-DBSelectRow 2` selects a document; `-DBExplain YES` runs Explain; `-DBManager YES` (or `new`, `paste`,
    /// `editor`, `edit`, `mongodb-paste`; for PostgreSQL `postgres-new`, `postgres-edit` (the sample connection),
    /// `postgres-string` and `postgres-paste`; for Redis `redis-new`, `redis-edit` and `redis-paste`; for SQL Server
    /// `sqlserver-new`, `azure-new`, `sqlserver-edit` (the sample connection), `sqlserver-paste` and `kinds`; for MySQL
    /// `mysql-new`, `mysql-edit` (the sample connection, a MySQL one) and `mysql-paste`; for Amazon Aurora MySQL
    /// `aurora-new`, `aurora-edit` (the sample connection, with `-DBWindowKind mysql`) and `aurora-paste`; see
    /// `setUpMySQLEditor`; for Amazon Redshift `redshift-new`, see `setUpRedshiftEditor`) shows the Connection Manager on a page; `-DBEditorTab authentication|tls|ssh|proxy|advanced` picks
    /// the editor's tab (`-DBEditorFill YES` fills in sample SSH and proxy settings, with `-DBEditorKey path` and `-DBEditorPassphrase` for a key,
    /// and in PostgreSQL's editor a second server, certificates and the advanced settings too; `-DBEditorAuth` picks PostgreSQL's sign-in method:
    /// `password`, `none`, `clientCertificate`, `kerberos`, `awsIAM`); `-DBTest YES` runs its Test Connection; `-DBInsert YES`, `-DBEdit YES`, `-DBFieldSheet edit|add|rename`,
    /// `-DBUpdateDialog YES` and `-DBIndexes YES` open those sheets; `-DBSettings YES` (or a pane), `-DBShowAbout YES`,
    /// `-DBShortcuts YES`; `-DBWindowWidth`/`-DBWindowHeight` size the window. `-DBTool` opens a tool on the opened
    /// collection, its database or its connection: `indexes`, `index-editor`, `validation`, `users`, `user-editor`,
    /// `roles`, `role-editor`, `status`, `operations`, `info`, `gridfs`, `export`, `export-csv`, `import`, `paste`,
    /// `stats`, `dbstats`, `jobs` (runs an export and shows Operations), `sql`, `sql-group`, `sql-join`, `schema` (with
    /// `-DBField path`), `compare`, `profiler` or `tasks`. With `-DBWindowKind postgresql` the window is a PostgreSQL
    /// one, empty; `-DBConnect` connects it to the made-up sample server instead (see `connectSamplePostgres`). With
    /// `-DBWindowKind redis` it's a Redis one; `-DBConnect` connects it to the sample Redis (see `connectSampleRedis`).
    /// With `-DBWindowKind sqlserver` it's a SQL Server one; `-DBConnect` connects it to the made-up SQL Server (see
    /// `connectSampleSQLServer`). With `-DBWindowKind mysql` it's a MySQL one; `-DBConnect` connects its sample
    /// connection (see `connectSampleMySQL`). With `-DBWindowKind snowflake` it's a Snowflake one; `-DBConnect` signs its
    /// sample connection in to the made-up account (see `connectSampleSnowflake`). With `-DBWindowKind redshift` it's an
    /// Amazon Redshift one; `-DBConnect` signs its sample connection in to the made-up cluster (see `connectSampleRedshift`).
    /// With `-DBWindowKind dynamodb` it's an Amazon DynamoDB one; `-DBConnect` connects its sample connections to the made-up
    /// account (see `connectSampleDynamoDB`).
    static func setUp(_ delegate: AppDelegate) {
        guard let app = delegate.app, let front = app.frontmostWindow, let window = front.window else { return }
        if let width = Double(defaults.string(forKey: "DBWindowWidth") ?? ""),
           let height = Double(defaults.string(forKey: "DBWindowHeight") ?? "") ?? Optional(window.frame.height) {
            window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: width, height: height), display: true)
        }
        if defaults.bool(forKey: "DBShowAbout") { AboutWindowController.show() }
        if defaults.bool(forKey: "DBShortcuts") { front.showKeyboardShortcuts(nil) }
        if let pane = defaults.string(forKey: "DBSettings") {
            SettingsWindowController.show(app, pane: SettingsWindowController.Pane.allCases.first { $0.title.lowercased() == pane.lowercased() })
        }
        if let page = defaults.string(forKey: "DBManager") {
            switch page {
            case "new": ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
            case "paste": ConnectionManager.show(app: app, over: window, startingWith: .connectionString(
                "mongodb+srv://pug@cluster0.pugshop.example/shop?retryWrites=true&w=majority&appName=PugShop"))
            case "editor", "edit":
                if let first = app.library.connections.first {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(first.id))
                }
            case "postgres-string": ConnectionManager.show(app: app, over: window, startingWith: .connectionString(
                "postgresql://pug@db.pugshop.example:6432/pugshop?sslmode=verify-full&application_name=Pug%20Shop&keepalives_idle=30"))
            case "mongodb-paste", "postgres-paste":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.choosePasteOrManual(page == "postgres-paste" ? .postgreSQL : .mongoDB)
            case "postgres-new":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.page = .postgresEditor(PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true))
            case "postgres-edit", "postgres":
                if let sample = app.library.connections.first(where: { $0.kind == .postgreSQL }) {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(sample.id))
                }
            case "redis-paste":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.choosePasteOrManual(.redis)
            case "redis-new":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.page = .redisEditor(RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true))
            case "redis-edit", "redis":
                if let sample = app.library.connections.first(where: { $0.kind == .redis }) {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(sample.id))
                }
            case "kinds":
                ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
            case "sqlserver-paste":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.choosePasteOrManual(.sqlServer)
            case "sqlserver-new", "azure-new":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.page = .sqlServerEditor(SQLServerConnectionEditorState(
                    app: app, draft: SQLServerConnectionDraft(kind: page == "azure-new" ? .azureSQL : .sqlServer), isNew: true))
            case "sqlserver-edit", "sqlserver":
                if let sample = app.library.connections.first(where: { $0.kind.windowKind == .sqlServer }) {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(sample.id))
                }
            case "aurora-paste", "mysql-paste":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.choosePasteOrManual(page == "mysql-paste" ? .mySQL : .auroraMySQL)
            case "aurora-new", "mysql-new":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.page = .mySQLEditor(MySQLConnectionEditorState(
                    app: app, draft: MySQLConnectionDraft(kind: page == "mysql-new" ? .mySQL : .auroraMySQL), isNew: true))
            case "aurora-edit", "aurora":
                if let sample = app.library.connections.first(where: { $0.kind.windowKind == .mySQL }) {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(sample.id))
                }
            case "mysql-edit":
                if let sample = app.library.connections.first(where: { $0.kind == .mySQL }) {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(sample.id))
                }
            case "redshift-new":
                ConnectionManager.show(app: app, over: window)
                ConnectionManager.shownState?.page = .redshiftEditor(RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true))
            default: ConnectionManager.show(app: app, over: window)
            }
            if case .sqlServerEditor(let editor)? = ConnectionManager.shownState?.page, defaults.bool(forKey: "DBTest") {
                editor.test()
            }
            if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page {
                setUpMySQLEditor(editor)
            }
            if case .redshiftEditor(let editor)? = ConnectionManager.shownState?.page {
                setUpRedshiftEditor(editor)
            }
            if case .redisEditor(let editor)? = ConnectionManager.shownState?.page, defaults.bool(forKey: "DBTest") {
                editor.test()
            }
            if case .postgresEditor(let editor)? = ConnectionManager.shownState?.page {
                setUpPostgresEditor(editor)
            }
            if case .editor(let editor)? = ConnectionManager.shownState?.page {
                if let name = defaults.string(forKey: "DBEditorTab"),
                   let tab = ConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
                    editor.tab = tab
                }
                if defaults.bool(forKey: "DBEditorFill") {
                    // Sample SSH and proxy settings, to see those tabs filled in.
                    editor.draft.profile.transport = .ssh
                    editor.draft.profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy", authMethod: .privateKey)
                    editor.draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080, username: "puggle")
                    // `-DBEditorKey path` (a file in the app's container) as the private key, with `-DBEditorPassphrase`; after
                    // the editor has read the saved secrets, which would replace them.
                    if let path = defaults.string(forKey: "DBEditorKey"), let key = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                        Task {
                            try? await Task.sleep(for: .milliseconds(500))
                            editor.draft.sshPrivateKey = key
                            editor.draft.profile.ssh?.privateKeyFileName = URL(fileURLWithPath: path).lastPathComponent
                            editor.draft.sshPrivateKeyPassphrase = defaults.string(forKey: "DBEditorPassphrase") ?? ""
                        }
                    }
                }
                if defaults.bool(forKey: "DBTest") { editor.test() }
            }
        }
        guard let connect = defaults.string(forKey: "DBConnect") else { return }
        if let postgres = front as? PostgresWindowController {
            connectSamplePostgres(connect, in: postgres, app: app)
            return
        }
        if let redis = front as? RedisWindowController {
            connectSampleRedis(connect, in: redis, app: app)
            return
        }
        if let sqlServer = front as? SQLServerWindowController {
            connectSampleSQLServer(connect, in: sqlServer, app: app)
            return
        }
        if let mySQL = front as? MySQLWindowController {
            connectSampleMySQL(connect, in: mySQL, app: app)
            return
        }
        if let snowflake = front as? SnowflakeWindowController {
            connectSampleSnowflake(connect, in: snowflake, app: app)
            return
        }
        if let redshift = front as? RedshiftWindowController {
            connectSampleRedshift(connect, in: redshift, app: app)
            return
        }
        if let dynamoDB = front as? DynamoDBWindowController {
            connectSampleDynamoDB(connect, in: dynamoDB, app: app)
            return
        }
        guard let controller = front as? MainWindowController else { return }
        let workspace = controller.workspace
        let samples = app.library.connections.filter { $0.kind == .mongoDB }
        let targets = connect == "all" ? samples : Int(connect).flatMap { index in
            samples.indices.contains(index - 1) ? [samples[index - 1]] : nil
        } ?? []
        for saved in targets { workspace.connect(saved) }
        guard let first = targets.first else { return }
        Task { @MainActor in
            // Wait for the connection and its databases.
            for _ in 0..<50 where workspace.connection(first.id)?.databases == nil {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard let open = workspace.connection(first.id) else { return }
            for database in open.databases ?? [] where database.name == "shop" || database.name == "petclinic" {
                await database.loadCollections()
            }
            guard let target = defaults.string(forKey: "DBOpen"), let dot = target.firstIndex(of: ".") else { return }
            let namespace = CollectionNamespace(database: String(target[..<dot]), collection: String(target[target.index(after: dot)...]))
            workspace.treeSelection = .collection(open.id, namespace)
            guard let model = workspace.openCollection(namespace, in: open) else { return }
            if let view = defaults.string(forKey: "DBView").flatMap(ResultView.init(rawValue:)) { model.view = view }
            if let query = rawArgument("DBQuery") { model.query.filter = query }
            if let projection = rawArgument("DBProjection") { model.query.projection = projection }
            if let sort = rawArgument("DBSort") { model.query.sort = sort }
            model.expandsFirstDocument = defaults.bool(forKey: "DBExpand")
            model.run()
            if defaults.bool(forKey: "DBBuilder") {
                model.readQueryBarIntoBuilder()
                model.showsBuilder = true
            }
            for _ in 0..<50 where model.page == nil { try? await Task.sleep(for: .milliseconds(40)) }
            if let field = defaults.string(forKey: "DBStepInto") { model.tableScope = TableScope(path: FieldPath(dotted: field)) }
            if let row = Int(defaults.string(forKey: "DBSelectRow") ?? ""), model.documents.indices.contains(row - 1) {
                model.selectedDocuments = [model.documents[row - 1]]
                model.selectedField = .init(documentIndex: row - 1, path: FieldPath(["name"]))
            }
            if defaults.bool(forKey: "DBExplain") { model.explain() }
            if defaults.bool(forKey: "DBInsert") { model.requestInsert() }
            if defaults.bool(forKey: "DBEdit"), let document = model.documents.first {
                DocumentEditorWindow.edit(document, of: model, over: window)
            }
            if let operation = defaults.string(forKey: "DBFieldSheet"), let document = model.documents.first {
                let cell = ResultCell(documentIndex: 0, path: FieldPath(["name"]), value: document["name"] ?? .null)
                let kind: FieldOperationSheet.Operation = switch operation {
                case "add": .addField
                case "rename": .renameField
                case "remove": .removeField
                default: .editValue
                }
                FieldOperationSheet.show(kind, cell: kind == .addField ? ResultCell(documentIndex: 0, path: FieldPath([]), value: .document(document)) : cell,
                                         model: model, over: window)
            }
            if defaults.bool(forKey: "DBUpdateDialog") { UpdateDialog.show(.update, model: model, over: window) }
            if defaults.bool(forKey: "DBIndexes") { controller.showIndexes(nil) }
            if let tool = defaults.string(forKey: "DBTool") { await openTool(tool, model: model, connection: open, app: app, controller: controller) }
            if let pipeline = rawArgument("DBAggregate") {
                let query = (try? AggregationQuery.parse(pipeline).query) ?? AggregationQuery()
                if let aggregation = workspace.openAggregation(namespace, in: open, query: query) {
                    if let stage = Int(defaults.string(forKey: "DBStage") ?? ""), aggregation.query.stages.indices.contains(stage - 1) {
                        aggregation.selectedStageID = aggregation.query.stages[stage - 1].id
                        aggregation.runSelectedStage()
                    } else {
                        aggregation.run()
                    }
                    switch defaults.string(forKey: "DBPane") {
                    case "code": aggregation.lowerPane = .queryCode
                    case "explain": aggregation.explain()
                    default: break
                    }
                }
            }
            if let script = rawArgument("DBShell") {
                let shell = workspace.openShell(in: open, database: namespace.database, script: script.replacingOccurrences(of: "\\n", with: "\n"))
                if defaults.bool(forKey: "DBRunScript") { shell?.runScript() }
            }
            if defaults.string(forKey: "DBPane") == "code", workspace.selectedTab?.collection === model { model.lowerTab = .queryCode }
            if defaults.bool(forKey: "DBQueries") { QueryManagerWindowController.show(app) }
            if defaults.bool(forKey: "DBSaveQuery") { controller.saveQuery(nil) }
        }
    }

    /// `-DBConnect` in a PostgreSQL window: the sample PostgreSQL connections (1-based, or `all`), to the made-up server
    /// (`usesSamplePostgres`): "Pug Shop (PostgreSQL)", then "Analytics Warehouse", added for this run, which shows only
    /// its own database. With `-DBExpand YES`, the first one's database opens down to its tables, and a table, its
    /// structure and a console open in tabs.
    private static func connectSamplePostgres(_ connect: String, in controller: PostgresWindowController, app: AppModel) {
        Task { @MainActor in
            let warehouse = SamplePostgres.connection("Analytics Warehouse", database: "analytics", color: .purple, showsAllDatabases: false)
            try? await app.library.save(warehouse, secrets: ConnectionSecrets())
            let samples = app.library.connections.filter { $0.kind == .postgreSQL }
            let targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            guard let first = targets.first else { return }
            for saved in targets { controller.workspace.connect(saved) }
            // `-DBConsole`: a console set up for a screenshot (see PostgresConsoleDebug).
            if PostgresConsoleDebug.isRequested { return await PostgresConsoleDebug.setUp(controller, connectionID: first.id) }
            if let table = rawArgument("DBPostgresTable") {
                await openSampleTable(table, connection: first.id, in: controller)
                return
            }
            // `-DBTool` opens one of the PostgreSQL window's tools (see DebugLaunchOptions+PostgresAdmin.swift).
            if let tool = defaults.string(forKey: "DBTool") {
                await openPostgresTool(tool, connectionID: first.id, controller: controller, app: app)
                return
            }
            guard defaults.bool(forKey: "DBExpand") else { return }
            let workspace = controller.workspace
            for _ in 0..<50 where workspace.connection(first.id)?.databases == nil { try? await Task.sleep(for: .milliseconds(40)) }
            guard let open = workspace.connection(first.id), let shop = open.database(open.profile.initialDatabase) else { return }
            await shop.loadSchemas()
            await shop.schema("public")?.loadObjects()
            try? await Task.sleep(for: .milliseconds(100))
            controller.explorer.reveal(.database(open.id, shop.name))
            controller.explorer.reveal(.schema(open.id, database: shop.name, schema: "public"))
            controller.explorer.reveal(.folder(open.id, database: shop.name, schema: "public", .tables))
            workspace.treeSelection = .relation(open.id, PGRelationRef(database: shop.name, schema: "public", name: "orders"))
            if let screen = defaults.string(forKey: "DBExplorer") {
                await showExplorerScreen(screen, in: controller, connection: open, database: shop.name)
                controller.window?.toolbar?.validateVisibleItems()
                return
            }
            if let orders = workspace.treeSelection?.relation {
                workspace.openTable(orders, in: open)
                workspace.openStructure(orders, in: open)
                workspace.openConsole(in: open, database: shop.name)
                workspace.selectedTabID = workspace.tabs.first?.id
            }
            // Nothing happens in an automated run to make the toolbar check its buttons again.
            controller.window?.toolbar?.validateVisibleItems()
        }
    }

    /// `-DBPostgresTable public.orders` (with `-DBConnect 1`): the table opens in a tab, the explorer showing it, with
    /// `-DBPostgresWhere` and `-DBPostgresOrderBy` in its filter bar. `-DBBuilder YES` shows the query builder,
    /// `-DBSelectRow 2` and `-DBPostgresColumn name` select a cell, `-DBPostgresEdits YES` leaves changes waiting (cells
    /// edited and set to NULL, a row to delete, a new row), `-DBPostgresView record` shows the record view,
    /// `-DBPostgresValue YES` opens the selected cell in the value editor, `-DBPostgresPreview YES` shows the changes'
    /// SQL, `-DBPostgresHide a,b` hides columns, and `-DBPostgresMenu cell` (or `header`) opens the selected cell's
    /// context menu (or its column header's).
    private static func openSampleTable(_ name: String, connection id: ConnectionProfile.ID, in controller: PostgresWindowController) async {
        let workspace = controller.workspace
        for _ in 0..<150 where workspace.connection(id)?.databases == nil { try? await Task.sleep(for: .milliseconds(40)) }
        guard let open = workspace.connection(id), open.session != nil else { return }
        let parts = name.split(separator: ".").map(String.init)
        let relation = PGRelationRef(database: open.profile.initialDatabase, schema: parts.count > 1 ? parts[0] : "public", name: parts.last ?? name)
        if let database = open.database(relation.database) {
            await database.loadSchemas()
            await database.schema(relation.schema)?.loadObjects()
            try? await Task.sleep(for: .milliseconds(100))
            controller.explorer.reveal(.database(open.id, database.name))
            controller.explorer.reveal(.schema(open.id, database: database.name, schema: relation.schema))
            controller.explorer.reveal(.folder(open.id, database: database.name, schema: relation.schema, .tables))
        }
        workspace.treeSelection = .relation(open.id, relation)
        guard let table = workspace.openTable(relation, in: open, whereClause: rawArgument("DBPostgresWhere") ?? "").table else { return }
        if let orderBy = rawArgument("DBPostgresOrderBy") {
            table.orderByText = orderBy
            table.readBarIntoBuilder()
        }
        if defaults.bool(forKey: "DBBuilder") {
            table.readBarIntoBuilder()
            table.showsBuilder = true
        }
        for _ in 0..<150 where table.ranQuery == nil || table.isRunning { try? await Task.sleep(for: .milliseconds(40)) }
        let grid = table.grid
        if let hidden = rawArgument("DBPostgresHide") {
            for name in hidden.split(separator: ",") {
                if let column = grid.columnIndex(named: String(name)) { grid.controller.setHidden(true, column: column) }
            }
        }
        let column = rawArgument("DBPostgresColumn").flatMap(grid.columnIndex(named:))
        if let row = Int(defaults.string(forKey: "DBSelectRow") ?? ""), grid.rows.indices.contains(row - 1) {
            grid.select(rows: [row - 1], column: column)
        }
        if defaults.bool(forKey: "DBPostgresEdits"), grid.rows.count > 4 {
            let editable = grid.columns.indices.filter { grid.columns[$0].isEditable && grid.columns[$0].type.category == .text }
            if let text = editable.first {
                grid.setValue("Ring twice, please: the pug is shy.", row: 1, column: text)
                if grid.columns[text].isNullable { grid.setValue(nil, row: 2, column: text) }
            }
            if let number = grid.columns.indices.first(where: { grid.columns[$0].isEditable && grid.columns[$0].type.category == .integer
                && !grid.columns[$0].isPrimaryKey && grid.columns[$0].foreignKey == nil }) {
                grid.setValue(String((Int(grid.value(row: 0, column: number) ?? "") ?? 0) + 100), row: 0, column: number)
            }
            grid.delete(rows: [3])
            let added = grid.addRow()
            if let text = editable.first { grid.setValue("A new row, not submitted yet", row: added, column: text) }
            grid.select(rows: [added], column: editable.first)
        }
        if rawArgument("DBPostgresView") == "record" { table.view = .record }
        if defaults.bool(forKey: "DBPostgresValue"), let (row, column) = grid.selectedCells.first {
            grid.openValueEditor(row: row, column: column)
        }
        if defaults.bool(forKey: "DBPostgresPreview") { table.showPreview() }
        controller.window?.toolbar?.validateVisibleItems()
        if let menu = rawArgument("DBPostgresMenu") {
            // After the snapshot's timer is set: the menu's tracking keeps running it.
            try? await Task.sleep(for: .milliseconds(300))
            grid.controller.showContextMenu(forHeader: menu == "header")
        }
    }

    /// PostgreSQL's editor as the editor options ask: a tab, a sign-in method, sample settings, Test Connection.
    private static func setUpPostgresEditor(_ editor: PostgresConnectionEditorState) {
        if let name = defaults.string(forKey: "DBEditorTab"),
           let tab = PostgresConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
            editor.tab = tab
        }
        if let method = defaults.string(forKey: "DBEditorAuth").flatMap(PostgresAuthMethod.init(rawValue:)) {
            editor.draft.profile.auth = method
        }
        if defaults.bool(forKey: "DBEditorFill") {
            // Something on every tab: a standby, a certificate authority, SSH and a proxy, the advanced settings and other
            // parameters (one of them a certificate file).
            editor.draft.hosts.append(HostRow(host: "standby.pugshop.example", port: ""))
            editor.draft.profile.targetSession = .primary
            editor.draft.profile.sslMode = .verifyFull
            editor.draft.profile.tls.caCertificate = CACertificate(fileName: "pugshop-ca.pem", pem: "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n")
            editor.draft.profile.transport = .ssh
            editor.draft.profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy", authMethod: .privateKey)
            editor.draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080, username: "puggle")
            editor.draft.profile.applicationName = "Pug Shop reports"
            editor.draft.profile.connectTimeoutSeconds = 5
            editor.draft.profile.statementTimeoutSeconds = 30
            editor.draft.profile.searchPath = "shop, public"
            editor.draft.profile.kerberosServiceName = "postgres"
            editor.draft.profile.awsRegion = "us-east-1"
            editor.draft.parameters = [ParameterRow(key: "keepalives_idle", value: "30"), ParameterRow(key: "sslrootcert", value: "/etc/ssl/pugshop-ca.pem")]
            // After the editor has read the saved secrets, which would replace them.
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                editor.draft.clientCertificate = Data("sample".utf8)
                editor.draft.clientCertificateName = "pug.p12"
                editor.draft.password = "sample"
            }
        }
        if defaults.bool(forKey: "DBTest") { editor.test() }
    }

    /// `-DBTool`: a tool open on the collection tab's collection, database or connection, for screenshots.
    private static func openTool(_ tool: String, model: CollectionTabModel, connection: OpenConnection, app: AppModel, controller: MainWindowController) async {
        let namespace = model.namespace
        let window = controller.window
        let workspace = controller.workspace
        switch tool {
        case "indexes", "index-editor":
            let manager = workspace.openIndexes(namespace, in: connection)
            if tool == "index-editor" {
                for _ in 0..<50 where manager?.indexes.isEmpty != false { try? await Task.sleep(for: .milliseconds(40)) }
                if let index = manager?.indexes.first(where: { $0.name != "_id_" }) { manager?.edit(index) } else { manager?.add() }
            }
        case "validation":
            ValidationRulesSheet.show(namespace, connection: connection, app: app, over: window)
        case "users", "user-editor":
            let users = workspace.openUsers(namespace.database, in: connection)
            if tool == "user-editor" { users?.add() }
        case "roles", "role-editor":
            let roles = workspace.openRoles(namespace.database, in: connection)
            if tool == "role-editor" { roles?.add() }
        case "status":
            workspace.openServerStatus(in: connection)?.interval = 1
        case "operations":
            let status = workspace.openServerStatus(in: connection, pane: .operations)
            status?.filter.includesIdle = true
            status?.refreshOperations()
        case "info":
            workspace.openServerStatus(in: connection, pane: .info)
        case "gridfs":
            workspace.openGridFS("fs", database: namespace.database, in: connection)
        case "export", "export-csv":
            controller.exportTab(model)
        case "import":
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("adoptions.csv")
            try? Data("""
            name,breed,age,adopted,adoptedOn,owner.name,owner.city,tags.0,tags.1
            Biscuit,Pug,3,true,2024-03-01,Ann Lee,Portland,snores,friendly
            Waffles,Puggle,2,false,,,,energetic,
            Noodle,Pug,7,true,2023-11-18,Sam Ortiz,Austin,calm,senior
            """.utf8).write(to: url)
            ImportSheet.show(connection: connection, database: namespace.database, collection: nil, url: url, app: app, over: window)
        case "paste":
            PasteCollectionsSheet.show(CollectionClipboard(connection: connection, namespaces: [namespace]), into: connection, database: "analytics",
                                       app: app, over: window)
        case "tree":
            await connection.database(namespace.database)?.loadIndexes(namespace.collection)
            controller.revealIndexes(of: namespace, in: connection)
            try? await Task.sleep(for: .milliseconds(300))
            controller.revealIndexes(of: namespace, in: connection)
        case "sql", "sql-group", "sql-join":
            let script = switch tool {
            case "sql-group": "SELECT address.city AS city, COUNT(*) AS customers, AVG(loyalty.points) AS points\nFROM customers\nGROUP BY address.city\nHAVING COUNT(*) > 1\nORDER BY customers DESC"
            case "sql-join": "SELECT o.orderNumber, o.total, c.name, c.email\nFROM orders o\nLEFT JOIN customers c ON o.customerId = c._id\nWHERE o.status = 'delivered'\nORDER BY o.total DESC\nLIMIT 20"
            default: "SELECT name, email, address.city, loyalty.tier\nFROM customers\nWHERE vip = true AND name LIKE 'A%' OR loyalty.points BETWEEN 500 AND 2000\nORDER BY name\nLIMIT 50"
            }
            let sql = workspace.openSQL(in: connection, database: namespace.database, script: script)
            sql?.runStatement(selection: NSRange(location: 0, length: 0))
            if defaults.string(forKey: "DBPane") == "code" {
                for _ in 0..<50 where sql?.results?.page == nil { try? await Task.sleep(for: .milliseconds(40)) }
                sql?.results?.lowerTab = .queryCode
            }
        case "schema":
            let schema = workspace.openSchema(namespace, in: connection)
            schema?.run()
            for _ in 0..<100 where schema?.analysis == nil { try? await Task.sleep(for: .milliseconds(40)) }
            if let field = defaults.string(forKey: "DBField") { schema?.selectedPath = field; schema?.selectedType = schema?.selectedField?.types.first?.type }
        case "compare":
            guard let session = connection.session else { return }
            let copy = CollectionNamespace(database: namespace.database, collection: namespace.collection + "_backup")
            _ = try? await CollectionCopy(source: .collection(namespace), target: copy).run(from: session, to: session)
            if let documents = try? await session.page(of: copy, spec: QuerySpec(sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 6)).documents,
               documents.count == 6 {
                for document in documents.prefix(3) {
                    guard let id = document["_id"] else { continue }
                    _ = try? await session.update([UpdateStatement(filter: ["_id": id], update: .operators(["$set": .document(["vip": .bool(true)]), "$inc": .document(["loyalty.points": .int32(250)])]))],
                                                  in: copy, options: WriteOptions())
                }
                if let id = documents[4]["_id"] { _ = try? await session.delete([DeleteStatement(filter: ["_id": id], limit: .one)], in: copy, options: WriteOptions()) }
            }
            await connection.database(namespace.database)?.loadCollections()
            let compare = workspace.openCompare(CompareModel.Side(connectionID: connection.id, namespace: namespace),
                                                    target: CompareModel.Side(connectionID: connection.id, namespace: copy))
            compare?.run()
        case "profiler":
            guard let session = connection.session else { return }
            try? await session.setProfiler(ProfilerStatus(level: 2), of: namespace.database)
            for city in ["Portland", "Seattle", "Austin", "Denver"] {
                _ = try? await session.page(of: namespace, spec: QuerySpec(filter: ["address.city": .string(city)]), window: PageWindow(skip: 0, limit: 20))
            }
            _ = try? await session.page(of: CollectionNamespace(database: namespace.database, collection: "orders"),
                                        spec: QuerySpec(filter: ["status": .string("delivered")], sort: ["total": .int32(-1)]), window: PageWindow(skip: 0, limit: 50))
            _ = try? await session.aggregate(CollectionNamespace(database: namespace.database, collection: "orders"),
                                             pipeline: [["$group": .document(["_id": .string("$status"), "n": .document(["$sum": .int32(1)])])]], limit: 10)
            workspace.openProfiler(namespace.database, in: connection)
        case "tasks":
            let now = Date()
            let tasks: [TaskDefinition] = [
                TaskDefinition(name: "Nightly orders export", job: .script(ScriptTask(connectionID: connection.id, database: "shop", script: "db.orders.countDocuments()")),
                               schedule: TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: now)),
                TaskDefinition(name: "Customers to analytics", job: .copy(CopyTask(sourceConnectionID: connection.id, targetConnectionID: connection.id,
                                                                                   sources: [namespace], targetDatabase: "analytics")),
                               schedule: TaskSchedule(recurrence: .weekly(weekdays: [2, 5], hour: 21, minute: 30), start: now)),
                TaskDefinition(name: "Pet clinic counts", job: .script(ScriptTask(connectionID: connection.id, database: "petclinic",
                                                                                  script: "db.getCollectionNames().forEach(n => print(n, db.getCollection(n).countDocuments()))"))),
            ]
            for task in tasks { app.tasks.save(task) }
            app.tasks.run(tasks[2])
            for _ in 0..<100 where app.tasks.library.lastRun(of: tasks[2].id) == nil { try? await Task.sleep(for: .milliseconds(40)) }
            TasksWindowController.show(app.tasks, selecting: tasks[2].id)
        case "stats":
            controller.showCollectionStatistics(nil)
        case "dbstats":
            workspace.treeSelection = .database(connection.id, namespace.database)
            controller.showDatabaseStatistics(nil)
        case "jobs":
            let session = model.session
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(namespace.collection).json")
            app.operations.start("Export \(namespace.collection)", detail: "to \(url.lastPathComponent)", symbol: "square.and.arrow.up") { stop, progress in
                try await ExportJob(source: .collection(namespace), format: .json(JSONExportOptions()), destination: .file(url))
                    .run(session: session, stop: stop, progress: progress)
            }
            controller.showOperations(nil)
        default:
            break
        }
    }

    /// `-DBClickSegments SQL,CSV`: once a sheet with a segmented control shows (an export sheet's formats, say), clicks
    /// those segments in turn, as a person would, with mouse events sent to the sheet itself, half a second apart. Before
    /// the first click and after each one it prints the control's width, the width its segments would like, and the
    /// width of the view it's in, so a control that grows past its room after a click shows up.
    static func clickSegments(_ labels: [String]) async {
        var found: (NSWindow, NSSegmentedControl)?
        for _ in 0..<200 where found == nil {
            try? await Task.sleep(for: .milliseconds(50))
            found = NSApp.windows.lazy.compactMap { window in window.attachedSheet }
                .compactMap { sheet in segmentedControl(in: sheet.contentView).map { (sheet, $0) } }.first
        }
        guard let (sheet, control) = found else { return }
        try? await Task.sleep(for: .milliseconds(600))
        func describe(_ when: String) {
            print("DBClickSegments \(when): width \(Int(control.frame.width)), would like \(Int(control.intrinsicContentSize.width)), in \(Int(control.superview?.frame.width ?? -1))")
            fflush(stdout)
        }
        describe("before")
        for label in labels {
            guard let segment = (0..<control.segmentCount).first(where: { control.label(forSegment: $0) == label }) else { continue }
            clickSegment(segment, of: control, in: sheet)
            try? await Task.sleep(for: .milliseconds(500))
            describe("after \(label)")
        }
    }

    static func segmentedControl(in view: NSView?) -> NSSegmentedControl? {
        guard let view else { return nil }
        if let control = view as? NSSegmentedControl { return control }
        return view.subviews.lazy.compactMap { segmentedControl(in: $0) }.first
    }

    /// A mouse down and up in the middle of a segment, where the control's accessibility says the segment is.
    static func clickSegment(_ segment: Int, of control: NSSegmentedControl, in window: NSWindow) {
        let elements = control.accessibilityChildren() ?? []
        let screenFrame: NSRect
        if elements.indices.contains(segment), let frame = (elements[segment] as? NSAccessibilityElementProtocol)?.accessibilityFrame(), frame.width > 0 {
            screenFrame = frame
        } else {
            // Equal segments, if accessibility doesn't say.
            let width = control.bounds.width / CGFloat(control.segmentCount)
            let local = NSRect(x: width * CGFloat(segment), y: 0, width: width, height: control.bounds.height)
            screenFrame = window.convertToScreen(control.convert(local, to: nil))
        }
        let point = window.convertPoint(fromScreen: NSPoint(x: screenFrame.midX, y: screenFrame.midY))
        // Both go in the queue: the control's mouse down tracks the mouse until it takes the mouse up from there.
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func snapshot(_ name: String, delegate: AppDelegate) {
        let windows = NSApp.windows.filter { $0.isVisible && $0.frame.width > 1 }
        let main = delegate.app?.frontmostWindow?.window
        let update = windows.first { $0.windowController is UpdateWindowController }
        let about = windows.first { $0.windowController is AboutWindowController }
        let settings = windows.first { $0.identifier?.rawValue == "PuggleDBSettings" }
        let tasks = windows.first { $0.identifier?.rawValue == "PuggleDBTasks" }
        guard let base = update ?? about ?? settings ?? tasks ?? main else {
            print("DBSnapshot: no window")
            exit(1)
        }
        // The window, then every window of PuggleDB's over it (sheets, popovers, menus), each drawn where it is.
        let others = base === main
            ? windows.filter { $0 !== base && $0.frame.intersects(base.frame) && $0 !== about && $0 !== settings && $0 !== update && $0 !== tasks } : []
        let scale = base.backingScaleFactor
        let size = NSSize(width: base.frame.width * scale, height: base.frame.height * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for window in [base] + others.sorted(by: { $0.level.rawValue < $1.level.rawValue }) {
            guard let image = windowImage(window) else { continue }
            let origin = NSPoint(x: (window.frame.minX - base.frame.minX) * scale, y: (window.frame.minY - base.frame.minY) * scale)
            image.draw(in: NSRect(x: origin.x, y: origin.y, width: window.frame.width * scale, height: window.frame.height * scale))
        }
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? png?.write(to: url)
        print("DBSnapshot: \(url.path)")
        if defaults.bool(forKey: "DBSnapshotPrint"), let png { print("DBSnapshotData: " + png.base64EncodedString()) }
        fflush(stdout)
        exit(0)
    }

    /// One window as the window server draws it, whatever is in front of it (through `CGWindowListCreateImage`,
    /// looked up at run time: it's deprecated, but a debug build may still use it), else drawn by its views.
    /// `-DBSnapshotViews YES` always draws the views: the window server's images are blank while the screen is locked.
    static func windowImage(_ window: NSWindow) -> NSImage? {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if !defaults.bool(forKey: "DBSnapshotViews"), let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            let create = unsafeBitCast(symbol, to: Create.self)
            if let image = create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue() {
                return NSImage(cgImage: image, size: window.frame.size)
            }
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
// MARK: The PostgreSQL explorer's screens

extension DebugLaunchOptions {
    /// `-DBExplorer <screen>`, with `-DBWindowKind postgresql -DBConnect 1 -DBExpand YES` against a server loaded with
    /// Tools/postgres-sample.sql (`-DBLivePostgres YES -DBPostgresPort …`): the explorer's screens, on public.orders or
    /// `-DBTable name`. `tree` opens its columns, keys and indexes; `menu` opens a row's context menu (`-DBMenuRow
    /// connection|database|schema|folder|table|view|matview|function|column|index`); `structure` (`-DBSection
    /// columns|constraints|indexes|triggers|references|definition`) and `ddl` (`-DBObject
    /// table|function|index|schema|database`) open those tabs. `new-table`, `new-schema`, `new-database`, `rename`,
    /// `add-column`, `edit-column`, `add-index`, `add-foreign-key`, `add-check` and `add-unique` open those sheets
    /// filled in (`-DBReview YES` goes on to the Review SQL page); `drop-table`, `truncate`, `drop-column`,
    /// `drop-index`, `drop-schema`, `drop-database` and `vacuum` open their reviews.
    static func showExplorerScreen(_ screen: String, in controller: PostgresWindowController, connection: PostgresOpenConnection,
                                   database: String) async {
        let workspace = controller.workspace
        let explorer = controller.explorer
        let id = connection.id
        let table = PGRelationRef(database: database, schema: "public", name: defaults.string(forKey: "DBTable") ?? "orders")
        let schema = connection.database(database)?.schema("public")
        await schema?.loadDetails(of: table.name)
        func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
        func structure() async -> PostgresStructureModel? {
            let model = workspace.openStructure(table, in: connection).structure
            for _ in 0..<100 where model?.details == nil { try? await Task.sleep(for: .milliseconds(30)) }
            return model
        }
        func form<Form>(_ type: Form.Type) async -> Form? {
            for _ in 0..<50 where !(PostgresFormFlow.shown?.form is Form) { try? await Task.sleep(for: .milliseconds(30)) }
            return PostgresFormFlow.shown?.form as? Form
        }
        func treeChild(of parent: PostgresTreeItem?, _ matches: (PostgresTreeItem.Kind) -> Bool) -> PostgresTreeItem? {
            parent.flatMap { explorer.children(of: $0).first { matches($0.kind) } }
        }
        func folder(_ folder: PostgresRelationFolder) -> PostgresTreeItem? {
            treeChild(of: explorer.treeItem(for: .relation(id, table))) { kind in
                if case .relationFolder(_, _, folder) = kind { true } else { false }
            }
        }
        await settle()
        switch screen {
        case "tree", "menu":
            for shown in [PostgresRelationFolder.columns, .constraints, .indexes] { explorer.revealFolder(shown, of: table, in: id) }
            await settle()
            let column = treeChild(of: folder(.columns)) { kind in if case .column(_, _, let column, _) = kind { column.name == "customer_id" } else { false } }
            guard screen == "menu" else {
                if let column { explorer.select(column) }
                return
            }
            var item: PostgresTreeItem?
            switch defaults.string(forKey: "DBMenuRow") ?? "table" {
            case "connection": item = explorer.treeItem(for: .connection(id))
            case "database": item = explorer.treeItem(for: .database(id, database))
            case "schema": item = explorer.treeItem(for: .schema(id, database: database, schema: "public"))
            case "folder": item = explorer.treeItem(for: .folder(id, database: database, schema: "public", .tables))
            case "view":
                item = explorer.treeItem(for: .relation(id, PGRelationRef(database: database, schema: "public", name: "big_spenders")))
            case "matview":
                await connection.database(database)?.schema("analytics")?.loadObjects()
                explorer.reveal(.folder(id, database: database, schema: "analytics", .materializedViews))
                await settle()
                item = explorer.treeItem(for: .relation(id, PGRelationRef(database: database, schema: "analytics", name: "daily_sales")))
            case "function":
                explorer.reveal(.folder(id, database: database, schema: "public", .functions))
                if let function = schema?.functions?.first(where: { $0.name == "customer_lifetime_value" }) {
                    item = explorer.treeItem(for: .function(id, database: database, schema: "public", oid: function.oid))
                }
            case "column": item = column
            case "index":
                item = treeChild(of: folder(.indexes)) { kind in if case .index(_, _, let index) = kind { index.name == "orders_open_idx" } else { false } }
            default: item = explorer.treeItem(for: .relation(id, table))
            }
            await settle()
            if let item { explorer.popUpMenu(for: item) }
        case "structure":
            let model = await structure()
            if let name = defaults.string(forKey: "DBSection"), let section = PostgresStructureModel.Section.allCases.first(where: { "\($0)" == name }) {
                model?.section = section
            }
            model?.selectedColumn = ScalarName("customer_id")
        case "ddl":
            switch defaults.string(forKey: "DBObject") ?? "table" {
            case "function":
                if let function = schema?.functions?.first(where: { $0.name == "top_products" }) {
                    workspace.openDDL(.function(database: database, oid: function.oid), named: function.name, schema: "public", in: connection)
                }
            case "index": workspace.openDDL(.index(table, name: "orders_open_idx"), named: "orders_open_idx", schema: "public", in: connection)
            case "schema": workspace.openDDL(.schema(database: database, name: "public"), named: "public", schema: nil, in: connection)
            case "database": workspace.openDDL(.database(database), named: database, schema: nil, in: connection)
            default: workspace.openDDL(.relation(table), named: table.name, schema: table.schema, in: connection)
            }
        case "new-table":
            workspace.treeSelection = .schema(id, database: database, schema: "public")
            controller.newTable(nil)
            if let form = await form(PostgresNewTableForm.self) {
                form.name = "pets"
                form.comment = "The customers’ pugs."
                form.rows = [
                    .init(column: .init(name: "id", type: "bigint", identity: .always, isPrimaryKey: true)),
                    .init(column: .init(name: "name", type: "text", isNotNull: true)),
                    .init(column: .init(name: "owner_id", type: "integer", isNotNull: true)),
                    .init(column: .init(name: "born", type: "date")),
                    .init(column: .init(name: "adopted_at", type: "timestamptz", isNotNull: true, defaultExpression: "now()")),
                ]
            }
        case "new-schema":
            workspace.treeSelection = .database(id, database)
            controller.newSchema(nil)
            if let form = await form(PostgresNewSchemaForm.self) {
                form.name = "reports"
                form.comment = "Queries the shop runs every month."
            }
        case "new-database":
            controller.addDatabase(nil)
            if let form = await form(PostgresNewDatabaseForm.self) { form.name = "pugshop_archive" }
        case "rename":
            controller.renameRelation(nil)
            if let form = await form(PostgresRenameForm.self) { form.name = "orders_2026" }
        case "add-column":
            await structure()?.addColumn()
            if let form = await form(PostgresColumnForm.self) {
                form.name = "gift_message"
                form.type = "varchar(280)"
                form.defaultExpression = "''"
                form.isNotNull = true
                form.comment = "Written on the card, if it’s a gift."
            }
        case "edit-column":
            await structure()?.editColumn("note")
            if let form = await form(PostgresColumnForm.self) {
                form.name = "delivery_note"
                form.type = "varchar(500)"
                form.comment = "What the courier should know."
            }
        case "add-index":
            await structure()?.addIndex()
            if let form = await form(PostgresIndexForm.self) {
                form.keys = [.init(text: "customer_id"), .init(text: "ordered_at", isDescending: true)]
                form.usesCondition = true
                form.condition = "status <> 'cancelled'"
                form.concurrently = true
            }
        case "add-foreign-key":
            await structure()?.addForeignKey(on: "customer_id")
            if let form = await form(PostgresForeignKeyForm.self) {
                for _ in 0..<50 where form.targets.isEmpty { try? await Task.sleep(for: .milliseconds(30)) }
                await form.choose(PGRelationRef(database: database, schema: "public", name: "customers"))
                form.onDelete = .restrict
            }
        case "add-check":
            await structure()?.addConstraint(.check)
            if let form = await form(PostgresConstraintForm.self) {
                form.name = "orders_shipped_after_ordered"
                form.expression = "shipped_at IS NULL OR shipped_at >= ordered_at"
            }
        case "add-unique":
            await structure()?.addConstraint(.unique)
            if let form = await form(PostgresConstraintForm.self) {
                form.columns = [.init(name: "customer_id"), .init(name: "ordered_at")]
            }
        case "drop-table": controller.dropRelation(nil)
        case "truncate": controller.truncateTable(nil)
        case "vacuum": controller.vacuumTable(nil)
        case "drop-column": await structure()?.dropColumn("note")
        case "drop-index":
            let model = await structure()
            model?.section = .indexes
            model?.dropIndex("orders_open_idx")
        case "drop-schema":
            workspace.treeSelection = .schema(id, database: database, schema: "public")
            controller.dropSchema(nil)
        case "drop-database":
            workspace.treeSelection = .database(id, database)
            controller.dropDatabase(nil)
        default:
            break
        }
        if defaults.bool(forKey: "DBReview") {
            await settle()
            PostgresFormFlow.shown?.showReview()
        }
    }
}
#endif
