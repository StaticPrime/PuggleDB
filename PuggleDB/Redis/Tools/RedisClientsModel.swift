import AppKit
import Observation
import PuggleDBKit

/// A client in the Clients tab: a connection to one server (`CLIENT LIST`'s IDs are only unique per server).
struct RedisClientRow: Identifiable, Hashable {
    let client: RedisClientInfo
    /// Whether it's one of PuggleDB's own connections (by its name).
    let isOwn: Bool

    var id: String { (client.node?.address ?? "") + "/" + String(client.id) }
}

/// A Clients tab's state (Tools area): the connections to the server, or to each node of a cluster (`CLIENT LIST`),
/// filtered by what's typed, read again on Refresh and every few seconds while Auto-Refresh is on and the tab shows.
/// Kill Client… closes the selected connections, once asked; it's off on read-only connections.
@Observable
final class RedisClientsModel: RedisTabModel {
    let connection: RedisOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    private(set) var rows: [RedisClientRow] = []
    /// Bumped whenever the rows shown change.
    private(set) var revision = 0
    /// Nodes that couldn't be read.
    private(set) var problems: [RedisMonitorNodeProblem] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var problem: String?
    var notice: String?
    /// Shows only clients whose address, name, user, last command, library or flags hold this.
    var filter = "" {
        didSet { revision &+= 1 }
    }
    var autoRefresh = false {
        didSet { updateRepeater() }
    }
    var interval: TimeInterval = 5 {
        didSet { updateRepeater() }
    }
    /// The clients selected, by ID.
    var selection: Set<String> = []

    @ObservationIgnored private let repeater = RedisRepeater()
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(connection: RedisOpenConnection) {
        self.connection = connection
    }

    var isCluster: Bool { connection.isCluster }

    /// Whether clients can be killed: connected, and not read-only.
    var canKill: Bool { connection.session != nil && !connection.isReadOnly }

    /// The clients the filter lets through.
    var shownRows: [RedisClientRow] {
        let text = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { return rows }
        return rows.filter { row in
            let client = row.client
            return [client.address, client.name, client.user ?? "", client.lastCommand ?? "", client.libraryName ?? "", client.rawFlags,
                    String(client.id), client.database.map { "db\($0)" } ?? ""]
                .contains { $0.lowercased().contains(text) }
        }
    }

    /// The selected clients.
    var selectedRows: [RedisClientRow] { rows.filter { selection.contains($0.id) } }

    // MARK: Reading

    func load() {
        guard let session = connection.session else { return }
        loadTask?.cancel()
        isLoading = true
        let prefixes = RedisToolFormat.ownClientPrefixes(connection.profile)
        loadTask = Task {
            defer { isLoading = false }
            do {
                let result = try await RedisClientList.clients(session: session)
                guard !Task.isCancelled else { return }
                rows = result.clients.map { RedisClientRow(client: $0, isOwn: $0.isNamed(withAnyPrefixOf: prefixes)) }
                problems = result.problems
                problem = nil
                selection = selection.intersection(rows.map(\.id))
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

    // MARK: Killing

    /// Closes the selected clients' connections, once asked.
    func killSelected() {
        kill(selectedRows)
    }

    /// Closes connections, once asked (the question says when one is PuggleDB's own).
    func kill(_ targets: [RedisClientRow]) {
        guard canKill, !targets.isEmpty else { return }
        let window = hostWindow
        let title = targets.count == 1
            ? "Kill the connection from \(targets[0].client.address)\(targets[0].client.name.isEmpty ? "" : " (“\(targets[0].client.name)”)")?"
            : "Kill \(targets.count) connections?"
        var message = "The server closes \(targets.count == 1 ? "it" : "them") at once; whatever \(targets.count == 1 ? "it was" : "they were") doing stops, and \(targets.count == 1 ? "its client has" : "their clients have") to connect again."
        if targets.contains(where: \.isOwn) { message += " One of them is PuggleDB’s own: the window may need to reconnect." }
        Task {
            guard await ask(title, message, action: targets.count == 1 ? "Kill Connection" : "Kill Connections", destructive: true, over: window) else { return }
            await performKill(targets)
        }
    }

    /// Closes connections (Kill Client…, once answered), says how it went, and reads the list again.
    func performKill(_ targets: [RedisClientRow]) async {
        guard canKill, let session = connection.session else { return }
        var killed = 0
        var failures: [String] = []
        for row in targets {
            do {
                if try await RedisClientList.kill(row.client.id, on: row.client.node, session: session) { killed += 1 }
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                failures.append(RedisToolError.message(error))
            }
        }
        if failures.isEmpty {
            notice = killed == targets.count ? (killed == 1 ? "The connection was killed." : "\(killed) connections were killed.")
                : "\(killed) of \(targets.count) connections were killed; the others had closed already."
            problem = nil
        } else {
            problem = failures.first
        }
        load()
    }

    // MARK: The tab

    func appear() {
        isVisible = true
        if !hasLoaded { load() }
        updateRepeater()
    }

    func disappear() {
        isVisible = false
        updateRepeater()
    }

    private func updateRepeater() {
        guard autoRefresh, isVisible else {
            repeater.stop()
            return
        }
        repeater.start(interval: { [weak self] in self?.interval ?? 5 }, window: { [weak self] in self?.hostWindow }) { [weak self] in
            guard let self, !self.isLoading else { return }
            self.load()
        }
    }

    func refresh() {
        load()
    }

    func close() {
        repeater.stop()
        loadTask?.cancel()
    }
}
