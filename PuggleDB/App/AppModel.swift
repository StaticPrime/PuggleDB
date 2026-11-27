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

    init(store: ConnectionLibraryStore?, secrets: any SecretStore, connector: any MongoConnector, defaults: UserDefaults,
         initialLibrary: ConnectionLibrary = ConnectionLibrary()) {
        library = LibraryModel(store: store, secrets: secrets, initial: initialLibrary)
        self.connector = connector
        settings = AppSettings(defaults: defaults)
        workspace = WorkspaceModel()
        workspace.app = self
    }

    /// Closes every connection, as PuggleDB quits.
    func disconnectAll() {
        for connection in workspace.connections { connection.disconnect() }
    }

    /// The real servers: MongoDB over the network, with the system's DNS for `mongodb+srv` connections.
    static func liveConnector() -> any MongoConnector {
        MongoClientConnector(transportFactory: NetworkTransportFactory(), dnsResolver: SystemDNSResolver(),
                             appVersion: AboutView.shortVersion)
    }
}
