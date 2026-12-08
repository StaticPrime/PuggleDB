import AppKit
import Observation
import PuggleDBKit

/// Everything PuggleDB has open: the saved connections, the windows with the servers they're connected to and their
/// tabs, and its settings. One per app.
@Observable
final class AppModel {
    let library: LibraryModel
    let connector: any MongoConnector
    /// PostgreSQL servers: PuggleDB's own client.
    let postgresConnector: any PostgresConnector
    /// What the PostgreSQL explorer reads from a server's catalog.
    let postgresCatalog: PostgresExplorerCatalog
    /// Redis servers: PuggleDB's own client.
    let redisConnector: any RedisConnector
    /// The SQL databases after PostgreSQL, each kind's connector by its window kind (`DatabaseKind.windowKind`): SQL
    /// Server's (which Azure SQL Database connections use too) and MySQL's (Amazon Aurora MySQL's too) are PuggleDB's own
    /// clients. The SQL windows, tasks and Test Connection reach every kind through it (`relationalConnector(for:)`).
    let relationalConnectors: [DatabaseKind: any RelationalConnecting]
    /// Amazon DynamoDB: PuggleDB's own client, signing in as each connection's AWS settings say (`liveDynamoDBConnector`).
    let dynamoDBConnector: any DynamoDBConnecting
    let settings: AppSettings
    /// The database windows, each with its connections and tabs, the one in front first. They open, come forward and
    /// close through `AppModel+Windows`, which decides where a new connection goes.
    private(set) var windows: [DatabaseWindowController] = []
    /// Saved queries (finds, aggregations, shell scripts) and the history of what ran.
    let queries: QueryLibraryModel
    /// Imports, exports, copies and GridFS transfers running in the background.
    let operations = OperationsModel()
    /// Saved tasks, their runs and the scheduler.
    let tasks: TaskLibraryModel

    init(store: ConnectionLibraryStore?, secrets: any SecretStore, connector: any MongoConnector, defaults: UserDefaults,
         initialLibrary: ConnectionLibrary = ConnectionLibrary(), queries: QueryLibraryModel? = nil, tasks: TaskLibraryModel? = nil,
         postgresConnector: (any PostgresConnector)? = nil, postgresCatalog: PostgresExplorerCatalog = .live,
         redisConnector: (any RedisConnector)? = nil, relationalConnectors: [DatabaseKind: any RelationalConnecting] = [:],
         dynamoDBConnector: (any DynamoDBConnecting)? = nil) {
        library = LibraryModel(store: store, secrets: secrets, initial: initialLibrary)
        self.connector = connector
        self.postgresConnector = postgresConnector ?? AppModel.livePostgresConnector()
        self.postgresCatalog = postgresCatalog
        self.redisConnector = redisConnector ?? AppModel.liveRedisConnector()
        self.relationalConnectors = AppModel.liveRelationalConnectors().merging(relationalConnectors) { _, given in given }
        self.dynamoDBConnector = dynamoDBConnector ?? AppModel.liveDynamoDBConnector()
        settings = AppSettings(defaults: defaults)
        self.queries = queries ?? QueryLibraryModel(libraryStore: nil, historyStore: nil)
        self.tasks = tasks ?? TaskLibraryModel(store: nil)
        self.tasks.app = self
    }

    /// Puts a window first in `windows` (adding it, when it's new): it's in front.
    func moveToFront(_ window: DatabaseWindowController) {
        guard windows.first !== window else { return }
        windows.removeAll { $0 === window }
        windows.insert(window, at: 0)
    }

    /// Takes a closed window out of `windows`.
    func forget(_ window: DatabaseWindowController) {
        windows.removeAll { $0 === window }
    }

    /// Closes every connection, in every window, as PuggleDB quits.
    func disconnectAll() {
        tasks.stopScheduler()
        operations.stopAll()
        for window in windows { window.disconnectAll() }
        queries.flush()
        // What MySQL still runs for a closing window is stopped there first: its server would run it on, and commit it.
        MySQLConnector.stopRunningStatements(within: .seconds(2))
    }

    /// PostgreSQL over the network, with the app's known SSH hosts.
    static func livePostgresConnector() -> any PostgresConnector {
        PostgresClientConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared)
    }

    /// Redis over the network, with the app's known SSH hosts.
    static func liveRedisConnector() -> any RedisConnector {
        RedisClientConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared)
    }

    /// The connector for a kind of SQL database (Azure SQL Database's is SQL Server's); nil for a kind PuggleDB can't
    /// connect to this way.
    func relationalConnector(for kind: DatabaseKind) -> (any RelationalConnecting)? {
        relationalConnectors[kind.windowKind]
    }

    /// The SQL databases' connectors over the network: SQL Server's, for SQL Server and Azure SQL Database, which asks a
    /// window's connection for a new password when the login's has expired (`SQLServerPasswordChangingConnector`); and
    /// MySQL's, for MySQL and Amazon Aurora MySQL, which tells the windows what a connection is doing while it connects
    /// (`MySQLWindowConnector`). SQLite's opens database files on this Mac, asking for a file or its folder when the
    /// sandbox needs the person to pick it (`SQLiteWindowConnector`). Snowflake's and Amazon Redshift's sign in with the
    /// app's known SSH hosts, asking in the browser and in prompts for the sign-ins that need the person
    /// (`SnowflakeSignInPrompts`, `RedshiftSignInPrompts`).
    static func liveRelationalConnectors() -> [DatabaseKind: any RelationalConnecting] {
        #if DEBUG
        // The Aurora workflow self-test: Aurora's own authorities reach the stand-in too (`standInAuthority`).
        let mySQL = MySQLWindowConnector(base: liveMySQLConnector(), standInAuthority: DebugLaunchOptions.auroraTestCA)
        #else
        let mySQL = MySQLWindowConnector(base: liveMySQLConnector())
        #endif
        return [.sqlServer: SQLServerPasswordChangingConnector(base: liveSQLServerConnector()), .mySQL: mySQL,
                .sqlite: SQLiteWindowConnector(base: SQLiteConnector()),
                .snowflake: SnowflakeConnector(interaction: SnowflakeSignInPrompts(), files: SnowflakeFilePanelAccess(),
                                               sshHostKeys: KnownHosts.shared),
                .redshift: liveRedshiftConnector()]
    }

    /// MySQL and Amazon Aurora MySQL over the network, with the app's known SSH hosts.
    static func liveMySQLConnector() -> MySQLConnector {
        var connector = MySQLConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared)
        #if DEBUG
        // The Aurora workflow self-test lets a serverless instance pause while a window stays connected: pooled
        // connections close after a moment idle rather than two minutes.
        if let seconds = Int(DebugLaunchOptions.rawArgument("DBMySQLPoolIdleSeconds") ?? ""), seconds > 0 {
            connector.idleLimit = .seconds(seconds)
            connector.sweepInterval = .seconds(1)
        }
        #endif
        return connector
    }

    /// SQL Server over the network, with the app's known SSH hosts, and Microsoft Entra ID sign-in that asks before
    /// opening the browser (`SQLServerEntraSignIn`).
    static func liveSQLServerConnector() -> SQLServerConnector {
        SQLServerConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared, signInHooks: SQLServerEntraSignIn.hooks())
    }

    /// The real servers: MongoDB over the network, with the system's DNS for `mongodb+srv` connections.
    static func liveConnector() -> any MongoConnector {
        MongoClientConnector(transportFactory: NetworkTransportFactory(), dnsResolver: SystemDNSResolver(),
                             appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared, oidcSignIn: BrowserSignIn())
    }
}
