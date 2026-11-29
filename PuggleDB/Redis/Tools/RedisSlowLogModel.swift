import AppKit
import Observation
import PuggleDBKit

/// A Slow Log tab's state (Tools area): the commands the server logged as slow (`SLOWLOG GET`), newest first and merged
/// across a cluster's primaries, and the settings that decide what's logged (`CONFIG GET slowlog*`).
///
/// It reads up to 10, 25, 50 (unless changed) or 100 entries from each server, or all it keeps; again on Refresh, and
/// every few seconds while Auto-Refresh is on and the tab shows. Configure changes the threshold and how many entries
/// are kept on every primary (asking first on production); Clear empties every server's log, once asked.
@Observable
final class RedisSlowLogModel: RedisTabModel {
    let connection: RedisOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    /// The entries, newest first.
    private(set) var entries: [RedisSlowLogEntry] = []
    /// Bumped whenever `entries` changes.
    private(set) var revision = 0
    /// Servers that couldn't be read.
    private(set) var problems: [RedisMonitorNodeProblem] = []
    /// Each primary's slow log settings.
    private(set) var settings: [RedisSlowLogNodeSettings] = []
    /// Why the settings couldn't be read (managed services often refuse CONFIG).
    private(set) var settingsProblem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    /// Why the log couldn't be read, or cleared.
    var problem: String?
    /// What was just done ("The slow log was cleared.").
    var notice: String?
    /// Entries read from each server.
    var count = RedisSlowLogCount.defaultCount {
        didSet { if count != oldValue { load() } }
    }
    /// The unit durations are shown in.
    var unit = RedisToolPreferences.slowLogUnit {
        didSet {
            RedisToolPreferences.slowLogUnit = unit
            revision &+= 1
        }
    }
    /// Whether the log is read again every `interval` seconds while the tab shows.
    var autoRefresh = false {
        didSet { updateRepeater() }
    }
    var interval: TimeInterval = 5 {
        didSet { updateRepeater() }
    }
    /// The entries selected, by ID.
    var selection: Set<String> = []

    @ObservationIgnored private let repeater = RedisRepeater()
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(connection: RedisOpenConnection) {
        self.connection = connection
    }

    var isCluster: Bool { connection.isCluster }

    /// Whether the settings can be changed and the log cleared: connected, and not read-only.
    var canChange: Bool { connection.session != nil && !connection.isReadOnly }

    /// The first primary's settings, for the header.
    var currentSettings: RedisSlowLogSettings? { settings.compactMap(\.settings).first }

    /// "Commands slower than 10 ms are logged; the newest 128 are kept." (per node in a cluster).
    var settingsSummary: String? {
        guard let current = currentSettings else { return nil }
        let differs = settings.compactMap(\.settings).contains { $0 != current }
        if differs { return "The primaries have different slow log settings." }
        return current.summary(in: unit) + (current.isOff ? "" : " The newest \(RedisToolFormat.count(current.maxLength)) are kept.")
    }

    // MARK: Reading

    /// Reads the log and the settings again.
    func load() {
        guard let session = connection.session else { return }
        loadTask?.cancel()
        isLoading = true
        let count = count
        loadTask = Task {
            defer { isLoading = false }
            do {
                let result = try await RedisSlowLog.entries(count: count, session: session)
                guard !Task.isCancelled else { return }
                entries = result.entries
                problems = result.problems
                problem = nil
                revision &+= 1
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = RedisToolError.message(error)
            }
            hasLoaded = true
            await loadSettings(session)
        }
    }

    private func loadSettings(_ session: any RedisSession) async {
        do {
            settings = try await RedisSlowLog.settings(session: session)
            settingsProblem = nil
        } catch is CancellationError {
        } catch {
            settings = []
            settingsProblem = RedisToolError.message(error)
        }
    }

    // MARK: Changing

    /// Changes the threshold and the number of entries kept on every primary (asking first on production), then reads
    /// the log again. Returns each node's settings afterwards, or throws why nothing changed.
    func apply(slowerThan: Int64, maxLength: Int64) async throws -> [RedisSlowLogNodeSettings]? {
        guard let session = connection.session else { return nil }
        let scope = isCluster ? "every primary of “\(connection.name)”" : "“\(connection.name)”"
        guard await confirmChange(.edit, title: "Change the slow log settings of a production server?",
                                  message: "The new settings apply to \(scope) at once, for every client.", action: "Change Settings") else { return nil }
        let results = try await RedisSlowLog.apply(slowerThan: slowerThan, maxLength: maxLength, session: session)
        settings = results
        settingsProblem = nil
        notice = results.contains { $0.problem != nil } ? nil : "The slow log settings were changed."
        load()
        return results
    }

    /// Empties every server’s slow log, once asked.
    func clear() {
        guard canChange else { return }
        let window = hostWindow
        let name = connection.name
        Task {
            guard await ask("Clear the slow log of “\(name)”?",
                            "Every entry is removed from the server\(isCluster ? "’s primaries" : ""), for everyone who reads it. This can’t be undone.",
                            action: "Clear Slow Log", destructive: true, over: window) else { return }
            await reset()
        }
    }

    /// Empties every server’s slow log (Clear, once answered), then reads it again.
    func reset() async {
        guard canChange, let session = connection.session else { return }
        do {
            let refused = try await RedisSlowLog.reset(session: session)
            if refused.isEmpty {
                notice = "The slow log was cleared."
                problem = nil
            } else {
                problem = refused.map { "\($0.node.address): \($0.message)" }.joined(separator: " ")
            }
            load()
        } catch is CancellationError {
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedisToolError.message(error)
        }
    }

    // MARK: The tab

    /// The tab shows: the log is read, and auto-refresh carries on.
    func appear() {
        isVisible = true
        if !hasLoaded { load() }
        updateRepeater()
    }

    /// The tab is hidden: auto-refresh waits.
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
