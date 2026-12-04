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
    /// How many times each connection's settings (with its secrets, or alone) have been saved since PuggleDB opened, so
    /// an open connection can tell that they've changed since it last tried them.
    @ObservationIgnored private(set) var revisions: [ConnectionProfile.ID: Int] = [:]
    /// The connections being saved now, by how many saves of each are under way.
    @ObservationIgnored private var saving: [ConnectionProfile.ID: Int] = [:]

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

    /// Saves a connection and, when given, its secrets: those it has are stored, and the kinds it has none of are removed,
    /// but for those in `keeping`, which stay in the keychain as they are: an editor's, for the kinds it never showed.
    /// The secrets go as one change: when the keychain refuses one, those changed before it are put back, the settings
    /// aren't saved, and the error (`SecretsNotSaved`) says so.
    func save(_ connection: SavedConnection, secrets newSecrets: ConnectionSecrets?, keeping unseen: Set<SecretKind> = []) async throws {
        try await save(connection) {
            guard let newSecrets else { return }
            try await secrets.replaceSecrets(newSecrets, keeping: unseen, for: connection.id)
        }
    }

    /// Saves a connection once `storeSecrets` has stored those of its secrets that change.
    func save(_ connection: SavedConnection, storeSecrets: () async throws -> Void) async throws {
        let id = connection.id
        saving[id, default: 0] += 1
        defer {
            saving[id] = saving[id].flatMap { $0 > 1 ? $0 - 1 : nil }
            revisions[id, default: 0] += 1
        }
        try await storeSecrets()
        library.save(connection)
        persist()
    }

    /// A connection's settings (nil when it isn't saved) with the secrets saved with them, and which save they're from.
    /// A save stores the secrets before the settings, so one under way is waited for: a new password is never read beside
    /// the old settings.
    func settingsAndSecrets(for id: ConnectionProfile.ID) async throws -> (saved: SavedConnection?, secrets: ConnectionSecrets, revision: Int) {
        while true {
            while saving[id] != nil { try await Task.sleep(for: .milliseconds(20)) }
            let revision = revisions[id] ?? 0
            let read = try await secrets.secrets(for: id)
            if saving[id] == nil, revisions[id] ?? 0 == revision { return (library[id], read, revision) }
        }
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
        let copy = original.duplicate(id: ConnectionProfile.ID(UUID()))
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
        connection.lastConnectedAt = date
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
