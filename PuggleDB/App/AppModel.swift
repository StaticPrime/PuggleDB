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
         redisConnector: (any RedisConnector)? = nil) {
        library = LibraryModel(store: store, secrets: secrets, initial: initialLibrary)
        self.connector = connector
        self.postgresConnector = postgresConnector ?? AppModel.livePostgresConnector()
        self.postgresCatalog = postgresCatalog
        self.redisConnector = redisConnector ?? AppModel.liveRedisConnector()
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
    }

    /// PostgreSQL over the network, with the app's known SSH hosts.
    static func livePostgresConnector() -> any PostgresConnector {
        PostgresClientConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared)
    }

    /// Redis over the network, with the app's known SSH hosts.
    static func liveRedisConnector() -> any RedisConnector {
        RedisClientConnector(appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared)
    }

    /// The real servers: MongoDB over the network, with the system's DNS for `mongodb+srv` connections.
    static func liveConnector() -> any MongoConnector {
        MongoClientConnector(transportFactory: NetworkTransportFactory(), dnsResolver: SystemDNSResolver(),
                             appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared, oidcSignIn: BrowserSignIn())
    }
}
