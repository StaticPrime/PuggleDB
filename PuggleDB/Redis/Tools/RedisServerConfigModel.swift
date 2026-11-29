import AppKit
import Observation
import PuggleDBKit

/// A Server Configuration tab's state (Tools area): the server's settings (`CONFIG GET *`), each node's in a cluster,
/// with a search; changing one (`CONFIG SET`, on the node shown or every primary), asking first on production and off on
/// read-only connections; and Rewrite Configuration File (`CONFIG REWRITE`), once asked. Passwords are never shown.
@Observable
final class RedisServerConfigModel: RedisTabModel {
    /// Where a change goes in a cluster.
    enum Scope: String, CaseIterable, Identifiable {
        case node, everyPrimary
        var id: Self { self }
    }

    let connection: RedisOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// Each node's settings.
    private(set) var snapshots: [RedisServerConfigSnapshot] = []
    /// The node shown, by address; the first when nil.
    var nodeAddress: String?
    /// Shows only settings whose name or value holds this.
    var search = "" {
        didSet { revision &+= 1 }
    }
    /// The settings selected, by name.
    var selection: Set<String> = []
    /// Bumped whenever the settings shown change.
    private(set) var revision = 0
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var problem: String?
    var notice: String?

    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(connection: RedisOpenConnection) {
        self.connection = connection
    }

    var isCluster: Bool { connection.isCluster }

    /// Whether settings can be changed: connected, and not read-only.
    var canChange: Bool { connection.session != nil && !connection.isReadOnly }

    /// The node shown's settings.
    var snapshot: RedisServerConfigSnapshot? {
        snapshots.first { $0.node.address == nodeAddress } ?? snapshots.first
    }

    /// The settings the search lets through, in name order.
    var entries: [RedisServerConfigEntry] {
        let entries = snapshot?.entries ?? []
        let text = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(text) || (!$0.isSensitive && $0.value.lowercased().contains(text)) }
    }

    /// The selected setting.
    var selectedEntry: RedisServerConfigEntry? {
        guard selection.count == 1, let name = selection.first else { return nil }
        return snapshot?.entries.first { $0.name == name }
    }

    // MARK: Reading

    func load() {
        guard let session = connection.session else { return }
        loadTask?.cancel()
        isLoading = true
        loadTask = Task {
            defer { isLoading = false }
            do {
                let snapshots = try await RedisServerConfig.read(session: session)
                guard !Task.isCancelled else { return }
                self.snapshots = snapshots
                problem = snapshot?.problem
                revision &+= 1
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = RedisToolError.message(error)
            }
            hasLoaded = true
        }
    }

    // MARK: Changing

    /// Changes a setting on the node shown, or every primary of a cluster, asking first on production. Throws why the
    /// server refused; false when the question was declined.
    @discardableResult
    func set(_ name: String, to value: String, scope: Scope = .node) async throws -> Bool {
        guard canChange, let session = connection.session else { return false }
        let entry = snapshot?.entries.first { $0.name == name }
        let shown = entry?.isSensitive == true ? "a new value" : "“\(value)”"
        let place = scope == .everyPrimary ? "every primary of “\(connection.name)”" : isCluster ? (snapshot?.node.address ?? "the node") : "“\(connection.name)”"
        guard await confirmChange(.edit, title: "Change \(name) on a production server?",
                                  message: "\(name) becomes \(shown) on \(place) at once, for every client, until the server restarts (unless the configuration file is rewritten).",
                                  action: "Change Setting") else { return false }
        if scope == .everyPrimary {
            let refused = try await RedisServerConfig.setOnEveryPrimary(name, to: value, session: session)
            if !refused.isEmpty {
                problem = refused.map { "\($0.node.address): \($0.message)" }.joined(separator: " ")
            } else {
                notice = "\(name) was changed on every primary."
            }
        } else {
            try await RedisServerConfig.set(name, to: value, on: snapshot?.node, session: session)
            notice = "\(name) was changed."
        }
        load()
        return true
    }

    /// Writes the node's settings as they are now into its configuration file, once asked.
    func rewrite() {
        guard canChange, let session = connection.session else { return }
        let node = snapshot?.node
        let window = hostWindow
        let place = isCluster ? (node?.address ?? "the node") : "“\(connection.name)”"
        Task {
            guard await ask("Rewrite the configuration file of \(place)?",
                            "The server’s settings as they are now replace those in its configuration file, so they outlast a restart. Comments and the file’s layout are kept where the server can keep them.",
                            action: "Rewrite File", over: window) else { return }
            do {
                try await RedisServerConfig.rewrite(on: node, session: session)
                notice = "The configuration file was rewritten."
                problem = nil
            } catch is CancellationError {
            } catch {
                if connection.noteFailure(error) { return }
                problem = Self.rewriteProblem(error)
            }
        }
    }

    /// Why a rewrite failed, as a sentence: a server started without a configuration file says so in its own words.
    static func rewriteProblem(_ error: any Error) -> String {
        let text = OpenConnection.message(error)
        if text.lowercased().contains("without a config file") {
            return "The server was started without a configuration file, so there’s none to rewrite. Its settings last until it restarts."
        }
        return text
    }

    // MARK: The tab

    func refresh() {
        load()
    }

    func close() {
        loadTask?.cancel()
    }
}
