import AppKit
import Observation
import PuggleDBKit

/// The Tips pane's state (Tools area): each connection's tips, and which were read, hidden or snoozed. One per window
/// (`RedisInspectorModel.tips`); the lists themselves are kept on this Mac per connection (`RedisToolsStorage.tips`),
/// so every window shows the same ones and they outlast quitting.
///
/// Tips come from four places:
/// - connecting: each new session's INFO is checked once (`RedisRecommendations.checkConnection`);
/// - Database Analysis: a report's tips are added as it's saved (`add(_:to:)`);
/// - the Browser, as it shows things: `noteKeyList(on:database:totalKeys:keys:types:)` for a page of the key list,
///   `noteKey(_:on:)` for a key opened or a value loaded (`RedisRecommendationEvent.keyOpened`, `.sortedSetLoaded`,
///   `.stringLoaded`), `noteDatabaseSwitch(on:from:to:)`;
/// - the CLI: `noteCommand(_:inCLI:on:)` for each command run.
///
/// A tip shows once per connection (unless snoozed and back), unread until the list is read: when the Tips pane stops
/// showing a connection's list (it closes, another pane shows, another connection comes in front), every tip on it is
/// marked read. The toolbar's Tips button carries the count of unread tips of the connection in front (`unreadCount`).
@Observable
final class RedisTipsModel {
    /// How long Snooze takes a tip off the list, unless the context menu says otherwise.
    static let snoozeDuration: TimeInterval = 7 * 24 * 3600

    weak var inspector: RedisInspectorModel? {
        didSet { follow() }
    }
    /// Whether hidden tips are listed too.
    var showsHidden = false
    /// Bumped when any connection's list changes.
    private(set) var revision = 0
    /// Why a list couldn't be saved.
    private(set) var saveProblem: String?

    @ObservationIgnored private let store: RedisTipsStore
    @ObservationIgnored private var states: [ConnectionProfile.ID: RedisRecommendationState] = [:]
    /// Sessions whose INFO was checked already.
    @ObservationIgnored private var checkedSessions: Set<ObjectIdentifier> = []
    /// The connection whose list the pane shows now, marked read once it stops showing it.
    @ObservationIgnored private var readingConnection: ConnectionProfile.ID?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var isClosed = false

    init(store: RedisTipsStore = RedisToolsStorage.tips) {
        self.store = store
    }

    /// The connection in front, whose tips the pane lists.
    var connection: RedisOpenConnection? { inspector?.connection }

    /// A connection's list, read from its file the first time.
    func state(of id: ConnectionProfile.ID) -> RedisRecommendationState {
        _ = revision
        if let state = states[id] { return state }
        let loaded = store.load(id)
        states[id] = loaded
        return loaded
    }

    /// The tips to list for the connection in front, newest first (hidden ones only with `showsHidden`).
    var entries: [RedisRecommendationState.Entry] {
        guard let connection else { return [] }
        return state(of: connection.id).visibleEntries(showingHidden: showsHidden)
    }

    /// Unread tips of the connection in front: the number on the toolbar's Tips button.
    var unreadCount: Int {
        guard let connection, connection.session != nil else { return 0 }
        return state(of: connection.id).unreadCount
    }

    /// Whether the connection in front has hidden tips (so Show Hidden is worth offering).
    var hasHiddenEntries: Bool {
        guard let connection else { return false }
        return state(of: connection.id).hasHiddenEntries
    }

    private func change(_ id: ConnectionProfile.ID, _ body: (inout RedisRecommendationState) -> Void) {
        var state = self.state(of: id)
        body(&state)
        states[id] = state
        do {
            try store.save(state, for: id)
            saveProblem = nil
        } catch {
            saveProblem = "The tips couldn’t be saved: \(OpenConnection.message(error))"
        }
        revision &+= 1
    }

    // MARK: Adding tips

    /// Adds the tips not on a connection's list yet, unread; returns those added.
    @discardableResult
    func add(_ recommendations: [RedisRecommendation], to connection: RedisOpenConnection) -> [RedisRecommendation] {
        guard !recommendations.isEmpty else { return [] }
        var added: [RedisRecommendation] = []
        change(connection.id) { added = $0.add(recommendations) }
        return added
    }

    /// The Browser listed a page of keys: with more than a million keys, or a JSON document and no search index, a tip
    /// comes up (asking the server for its search indexes only then).
    func noteKeyList(on connection: RedisOpenConnection, database: Int, totalKeys: Int64?, keys: [RedisKey], types: [RedisKeyType]) {
        guard let session = connection.session else { return }
        run { [weak self] in
            let tips = await RedisRecommendations.checkKeyList(totalKeys: totalKeys, keys: keys, types: types, database: database, session: session)
            guard !Task.isCancelled, connection.session === session else { return }
            self?.add(tips, to: connection)
        }
    }

    /// Something the Browser showed or the user did that can bring up a tip (a key opened, a sorted set's members or a
    /// string loaded, a database switched to, a command run); nothing is sent to the server.
    func noteKey(_ event: RedisRecommendationEvent, on connection: RedisOpenConnection) {
        add(RedisRecommendations.live(event), to: connection)
    }

    /// The user switched logical databases.
    func noteDatabaseSwitch(on connection: RedisOpenConnection, from: Int, to: Int) {
        noteKey(.databaseSwitched(from: from, to: to), on: connection)
    }

    /// A command ran, in the CLI (`inCLI`) or elsewhere.
    func noteCommand(_ arguments: [Data], inCLI: Bool, on connection: RedisOpenConnection) {
        noteKey(.commandRun(arguments: arguments, inCLI: inCLI), on: connection)
    }

    /// Checks a new session's INFO once: cached scripts, connected clients and the server's version.
    private func check(_ connection: RedisOpenConnection, _ session: any RedisSession) {
        run { [weak self] in
            let tips = await RedisRecommendations.checkConnection(session: session)
            guard !Task.isCancelled, connection.session === session else { return }
            self?.add(tips, to: connection)
        }
    }

    private func run(_ body: @escaping @MainActor () async -> Void) {
        guard !isClosed else { return }
        let id = UUID()
        tasks[id] = Task { [weak self] in
            await body()
            self?.tasks[id] = nil
        }
    }

    // MARK: Reading, hiding and snoozing

    /// Marks every tip of a connection read.
    func markAllRead(of id: ConnectionProfile.ID) {
        guard state(of: id).unreadCount > 0 else { return }
        change(id) { $0.markAllRead() }
    }

    /// Hides a tip of the connection in front for good, or shows it again.
    func setHidden(_ hidden: Bool, _ rule: RedisRecommendationRule) {
        guard let connection else { return }
        change(connection.id) { $0.setHidden(hidden, for: rule) }
    }

    /// Takes a tip of the connection in front off the list for a while (a week unless asked otherwise); it can come
    /// back after that, the next time it applies.
    func snooze(_ rule: RedisRecommendationRule, for duration: TimeInterval = RedisTipsModel.snoozeDuration) {
        guard let connection else { return }
        change(connection.id) { $0.snooze(rule, until: Date().addingTimeInterval(duration)) }
    }

    // MARK: Following the window

    private func follow() {
        guard inspector != nil else { return }
        followConnections()
        followReading()
    }

    /// Checks each connection's INFO once per session, as it connects.
    private func followConnections() {
        guard !isClosed else { return }
        let sessions = withObservationTracking {
            (inspector?.workspace?.connections ?? []).compactMap { connection in connection.session.map { (connection, $0) } }
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followConnections() }
        }
        for (connection, session) in sessions where checkedSessions.insert(ObjectIdentifier(session)).inserted {
            check(connection, session)
        }
    }

    /// Marks a list read once the pane stops showing it.
    private func followReading() {
        guard !isClosed else { return }
        let shown = withObservationTracking {
            inspector?.isShowing(.tips) == true ? inspector?.connection?.id : nil
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.followReading() }
        }
        guard shown != readingConnection else { return }
        if let previous = readingConnection { markAllRead(of: previous) }
        readingConnection = shown
    }

    // MARK: Closing

    /// A connection was disconnected: its list, as the pane showed it, counts as read; checks still running for it
    /// stop mattering (their session is gone).
    func disconnected(_ connection: RedisOpenConnection) {
        if readingConnection == connection.id {
            markAllRead(of: connection.id)
            readingConnection = nil
        }
    }

    /// The window is closing: a list showing counts as read, and checks still running stop.
    func close() {
        if let readingConnection { markAllRead(of: readingConnection) }
        readingConnection = nil
        isClosed = true
        for task in tasks.values { task.cancel() }
        tasks = [:]
    }
}
