import Foundation
import Observation
import PuggleDBKit

/// What the Workbench, the CLI and the Command Helper know about each connected server, read once per session and
/// shared by every Redis window: its commands and their documentation (`COMMAND` and `COMMAND DOCS`, from the server
/// itself, so commands it lacks never appear), the commands it calls dangerous (for production confirmations), and its
/// search indexes' fields, read as completion asks for them. A reconnected connection has a new session, so it's read
/// again.
@Observable
final class RedisCommandKnowledge {
    static let shared = RedisCommandKnowledge()

    /// What's known about one connection's server, for the session it was read from.
    struct Entry {
        var session: ObjectIdentifier
        var catalog: RedisCommandCatalog?
        var catalogError: String?
        var isLoadingCatalog = false
        var dangerous: Set<String>?
        /// Each search index's fields, by index name.
        var indexFields: [String: [RedisCompletionField]] = [:]
        var loadingFields: Set<String> = []
        var asksForIndexNames = false
    }

    private(set) var entries: [ConnectionProfile.ID: Entry] = [:]
    @ObservationIgnored private var catalogTasks: [ConnectionProfile.ID: Task<RedisCommandCatalog?, Never>] = [:]

    /// The entry for the connection's current session, made when there's none (or the session changed).
    private func currentEntry(for connection: RedisOpenConnection) -> Entry? {
        guard let session = connection.session else { return nil }
        let id = ObjectIdentifier(session)
        if let entry = entries[connection.id], entry.session == id { return entry }
        let entry = Entry(session: id)
        entries[connection.id] = entry
        catalogTasks[connection.id] = nil
        return entry
    }

    /// The entry, only when it's for the connection's current session (no side effects: views read it).
    private func existingEntry(for connection: RedisOpenConnection) -> Entry? {
        guard let session = connection.session, let entry = entries[connection.id], entry.session == ObjectIdentifier(session) else { return nil }
        return entry
    }

    // MARK: Commands

    /// The server's commands, once read (`loadCatalog`).
    func catalog(for connection: RedisOpenConnection) -> RedisCommandCatalog? { existingEntry(for: connection)?.catalog }

    /// Why the server's commands couldn't be read.
    func catalogError(for connection: RedisOpenConnection) -> String? { existingEntry(for: connection)?.catalogError }

    func isLoadingCatalog(for connection: RedisOpenConnection) -> Bool { existingEntry(for: connection)?.isLoadingCatalog ?? false }

    /// Reads the server's commands, once per session (from the Kit's cache when a server of the same version and modules
    /// was read already); calls made meanwhile wait for the same read. Nil when it couldn't be read: the reason is in
    /// `catalogError`, and a later call tries again.
    @discardableResult
    func loadCatalog(for connection: RedisOpenConnection) async -> RedisCommandCatalog? {
        guard let session = connection.session, let entry = currentEntry(for: connection) else { return nil }
        if let catalog = entry.catalog { return catalog }
        if let task = catalogTasks[connection.id] { return await task.value }
        let id = connection.id
        entries[id]?.isLoadingCatalog = true
        entries[id]?.catalogError = nil
        let sessionID = entry.session
        let task = Task { [weak self, weak connection] () -> RedisCommandCatalog? in
            let result: Result<RedisCommandCatalog, any Error> = await Task.detached(priority: .userInitiated) {
                do { return .success(try await RedisCommandCatalog.load(from: session)) } catch { return .failure(error) }
            }.value
            guard let self, self.entries[id]?.session == sessionID else { return nil }
            self.entries[id]?.isLoadingCatalog = false
            self.catalogTasks[id] = nil
            switch result {
            case .success(let catalog):
                self.entries[id]?.catalog = catalog
                return catalog
            case .failure(let error):
                if error is CancellationError { return nil }
                if connection?.noteFailure(error) == true { return nil }
                self.entries[id]?.catalogError = OpenConnection.message(error)
                return nil
            }
        }
        catalogTasks[id] = task
        return await task.value
    }

    /// The commands the server calls dangerous (`ACL CAT dangerous`, or PuggleDB's own list before Redis 6), read once
    /// per session.
    func dangerousCommands(for connection: RedisOpenConnection) async -> Set<String> {
        guard let session = connection.session, let entry = currentEntry(for: connection) else { return RedisCommandTraits.builtInDangerousCommands }
        if let dangerous = entry.dangerous { return dangerous }
        let dangerous = await Task.detached(priority: .userInitiated) {
            await RedisCommandTraits.dangerousCommands(using: session.runner(database: 0), server: session.server)
        }.value
        if entries[connection.id]?.session == entry.session { entries[connection.id]?.dangerous = dangerous }
        return dangerous
    }

    // MARK: Search indexes

    /// The search indexes in database 0 (the only one they read), as the explorer listed them; the first time it's
    /// asked, they're listed when they haven't been. Empty without search.
    func indexNames(for connection: RedisOpenConnection) -> [String] {
        guard connection.capabilities.search else { return [] }
        if let names = connection.searchIndexes[0] { return names }
        if let entry = existingEntry(for: connection), !entry.asksForIndexNames {
            entries[connection.id]?.asksForIndexNames = true
            Task { await connection.loadSearchIndexes(in: 0) }
        }
        return []
    }

    /// An index's fields, when they've been read (`loadIndexFields`).
    func indexFields(_ index: String, for connection: RedisOpenConnection) -> [RedisCompletionField]? {
        existingEntry(for: connection)?.indexFields[index]
    }

    /// Reads an index's fields (`FT.INFO`), once per session; nil when it can't be read.
    @discardableResult
    func loadIndexFields(_ index: String, for connection: RedisOpenConnection) async -> [RedisCompletionField]? {
        guard connection.capabilities.search, let session = connection.session, let entry = currentEntry(for: connection) else { return nil }
        if let fields = entry.indexFields[index] { return fields }
        guard !entry.loadingFields.contains(index) else { return nil }
        entries[connection.id]?.loadingFields.insert(index)
        let info = await Task.detached(priority: .userInitiated) { try? await RedisIndexes.info(index, session: session) }.value
        guard entries[connection.id]?.session == entry.session else { return nil }
        entries[connection.id]?.loadingFields.remove(index)
        guard let info else { return nil }
        let fields = info.fields.map { RedisCompletionField(name: $0.alias ?? $0.identifier, type: $0.type.rawValue) }
        entries[connection.id]?.indexFields[index] = fields
        return fields
    }

    /// Forgets what was read about a connection's server: it was disconnected.
    func forget(_ id: ConnectionProfile.ID) {
        catalogTasks[id]?.cancel()
        catalogTasks[id] = nil
        entries[id] = nil
    }
}
