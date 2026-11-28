import AppKit
import Observation
import PuggleDBKit

/// Everything PuggleDB has open: the saved connections, the servers it's connected to with their tabs, and its
/// settings. One per app.
@Observable
final class AppModel {
    let library: LibraryModel
    let connector: any MongoConnector
    let settings: AppSettings
    /// The connection tree and the tabs: what the main window shows.
    let workspace: WorkspaceModel
    /// Saved queries (finds, aggregations, shell scripts) and the history of what ran.
    let queries: QueryLibraryModel
    /// Imports, exports, copies and GridFS transfers running in the background.
    let operations = OperationsModel()
    /// Saved tasks, their runs and the scheduler.
    let tasks: TaskLibraryModel

    init(store: ConnectionLibraryStore?, secrets: any SecretStore, connector: any MongoConnector, defaults: UserDefaults,
         initialLibrary: ConnectionLibrary = ConnectionLibrary(), queries: QueryLibraryModel? = nil, tasks: TaskLibraryModel? = nil) {
        library = LibraryModel(store: store, secrets: secrets, initial: initialLibrary)
        self.connector = connector
        settings = AppSettings(defaults: defaults)
        self.queries = queries ?? QueryLibraryModel(libraryStore: nil, historyStore: nil)
        self.tasks = tasks ?? TaskLibraryModel(store: nil)
        workspace = WorkspaceModel()
        workspace.app = self
        self.tasks.app = self
    }

    /// Closes every connection, as PuggleDB quits.
    func disconnectAll() {
        tasks.stopScheduler()
        operations.stopAll()
        for connection in workspace.connections { connection.disconnect() }
        queries.flush()
    }

    /// The real servers: MongoDB over the network, with the system's DNS for `mongodb+srv` connections.
    static func liveConnector() -> any MongoConnector {
        MongoClientConnector(transportFactory: NetworkTransportFactory(), dnsResolver: SystemDNSResolver(),
                             appVersion: AboutView.shortVersion, sshHostKeys: KnownHosts.shared, oidcSignIn: BrowserSignIn())
    }
}
