import Foundation
import Observation
import PuggleDBKit

/// The saved connections and their folders, as the Connection Manager shows them: every change is saved at once,
/// with passwords and certificates going to the keychain (or, in sample runs, to memory) and never to the file.
@Observable
final class LibraryModel {
    private(set) var library: ConnectionLibrary
    /// Set when the saved connections couldn't be read (the file was kept aside): shown once in the Connection Manager.
    var loadProblem: String?
    /// Set when a change couldn't be saved.
    var saveProblem: String?

    let secrets: any SecretStore
    private let store: ConnectionLibraryStore?

    /// - Parameter store: where the library is saved, or nil to keep it in memory only (sample runs).
    init(store: ConnectionLibraryStore?, secrets: any SecretStore, initial: ConnectionLibrary = ConnectionLibrary()) {
        self.store = store
        self.secrets = secrets
        if let store {
            let result = store.load()
            library = result.library
            loadProblem = result.problem
        } else {
            library = initial
        }
    }

    var connections: [SavedConnection] { library.connections }
    var folders: [ConnectionFolder] { library.folders }

    subscript(id: ConnectionProfile.ID) -> SavedConnection? { library[id] }

    // MARK: Connections

    /// Saves a connection and, when given, its secrets.
    func save(_ connection: SavedConnection, secrets newSecrets: ConnectionSecrets?) async throws {
        if let newSecrets { try await secrets.setSecrets(newSecrets, for: connection.id) }
        library.save(connection)
        persist()
    }

    /// Deletes connections and their secrets.
    func delete(_ ids: [ConnectionProfile.ID]) async {
        for id in ids {
            library.remove(id)
            try? await secrets.deleteSecrets(for: id)
        }
        persist()
    }

    /// A copy of a connection, with the same secrets, in the same folder: "<Name> Copy".
    @discardableResult
    func duplicate(_ id: ConnectionProfile.ID) async throws -> SavedConnection? {
        guard let original = library[id] else { return nil }
        var copy = original
        copy.mongoDB = original.mongoDB.duplicate(id: ConnectionProfile.ID(UUID()))
        try await secrets.copySecrets(from: original.id, to: copy.id)
        library.save(copy)
        persist()
        return copy
    }

    func move(_ ids: [ConnectionProfile.ID], to folderID: UUID?) {
        for id in ids {
            guard var connection = library[id] else { continue }
            connection.folderID = folderID
            library.save(connection)
        }
        persist()
    }

    /// Notes when a connection last connected, for the Connection Manager's Last Accessed column.
    func markConnected(_ id: ConnectionProfile.ID, at date: Date = Date()) {
        guard var connection = library[id] else { return }
        connection.mongoDB.lastConnectedAt = date
        library.save(connection)
        persist()
    }

    func secrets(for id: ConnectionProfile.ID) async throws -> ConnectionSecrets {
        try await secrets.secrets(for: id)
    }

    // MARK: Folders

    @discardableResult
    func addFolder(named name: String, in parentID: UUID?) -> ConnectionFolder {
        let folder = ConnectionFolder(name: name, parentID: parentID)
        library.folders.append(folder)
        persist()
        return folder
    }

    func renameFolder(_ id: UUID, to name: String) {
        guard let index = library.folders.firstIndex(where: { $0.id == id }) else { return }
        library.folders[index].name = name
        persist()
    }

    func moveFolder(_ id: UUID, to parentID: UUID?) {
        guard let index = library.folders.firstIndex(where: { $0.id == id }), !library.folder(parentID, isInside: id) else { return }
        library.folders[index].parentID = parentID
        persist()
    }

    func removeFolder(_ id: UUID) {
        library.removeFolder(id)
        persist()
    }

    // MARK: Saving

    private func persist() {
        guard let store else { return }
        do {
            try store.save(library)
            saveProblem = nil
        } catch {
            saveProblem = "Your connections couldn’t be saved: \(error.localizedDescription)"
        }
    }
}
