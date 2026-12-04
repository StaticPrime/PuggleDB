import AppKit
import Observation
import PuggleDBKit

/// Follows a MySQL window's Amazon Aurora connections through what Aurora does to them (one per window,
/// `MySQLWorkspaceModel.follower`):
/// - **Failovers.** When a connection is lost, or a write is refused as read-only on a connection meant for the
///   writer (the session's `MySQLSessionEvent.failoverSign`), or the person starts a failover from the cluster view,
///   PuggleDB reconnects by itself: every 2 seconds for up to 90 (`AuroraFailover`), and again while the writer
///   endpoint still reaches the old writer (stale DNS) until the new writer answers. Then a notice over the tabs says
///   what happened and that PuggleDB reconnected to the new writer, the consoles that had an open transaction say it
///   was rolled back, the consoles connect again, and the badge and the cluster view show the new writer.
/// - **Wake-ups.** While one of a session's later connections (a console's first run, a pool's) waits for a paused
///   serverless instance, the notice and the toolbar's badge say Aurora is waking the database up, and for how long.
///
/// It never asks anything of the server on its own: it reads only after something already happened to a connection.
@Observable
final class AuroraFailoverFollower {
    /// Why a connection is being followed.
    enum Cause: Equatable {
        /// The connection was lost (Aurora may have failed over, or the instance restarted).
        case lostConnection
        /// A write was refused as read-only on a connection meant for the writer: it reached the old writer.
        case readOnlyWrite
        /// The person started a failover (from the cluster view, or a reboot with failover), to this reader when known.
        case failover(target: String?)
    }

    @ObservationIgnored private weak var workspace: RelationalWorkspaceModel?
    @ObservationIgnored private weak var mySQL: MySQLWorkspaceModel?
    /// Each connection's later connections that are opening, by the session's number for the open: their latest step.
    private(set) var openings: [ConnectionProfile.ID: [Int: MySQLConnectProgress]] = [:]
    /// The connections being followed through a failover, and since when.
    private(set) var following: [ConnectionProfile.ID: Date] = [:]
    /// What the last follow of each connection found, for the self-test and the cluster view: the writer it reached.
    private(set) var lastFollowed: [ConnectionProfile.ID: (writer: String, date: Date)] = [:]
    /// The sessions whose events are heard, by connection (held weakly: a new session may take a gone one's address, so
    /// identity is checked on the session itself).
    @ObservationIgnored private var heard: [ConnectionProfile.ID: HeardSession] = [:]
    /// The writer each connection last knew, to say which instance took over.
    @ObservationIgnored private var knownWriters: [ConnectionProfile.ID: String] = [:]
    /// The causes of each follow in progress (a refused write may join a lost connection).
    @ObservationIgnored private var causes: [ConnectionProfile.ID: [Cause]] = [:]
    /// The notice each connection's wake-up posted, so it's taken down only while it's still the one shown.
    @ObservationIgnored private var wakingNotices: [ConnectionProfile.ID: Date] = [:]
    @ObservationIgnored private var followTasks: [ConnectionProfile.ID: Task<Void, Never>] = [:]

    func attach(workspace: RelationalWorkspaceModel, mySQL: MySQLWorkspaceModel) {
        self.workspace = workspace
        self.mySQL = mySQL
    }

    // MARK: Following the window's connections

    /// Follows the window's connections (the window model calls it whenever they change): has each connection remember
    /// what its server said it is, hears each Aurora session's events, follows a connection that was lost, and lets go of
    /// connections that went.
    func connectionsChanged() {
        guard let workspace else { return }
        let present = Set(workspace.connections.map(\.id))
        for id in Set(heard.keys).union(openings.keys).union(following.keys).subtracting(present) { forget(id) }
        for connection in workspace.connections {
            switch connection.state {
            case .connected(let session):
                guard let session = session as? any MySQLSession else { continue }
                connection.noteMySQLServer(session.server)
                guard session.server.isAurora || connection.kind == .auroraMySQL else { continue }
                if heard[connection.id]?.session !== session { listen(to: session, of: connection) }
                if knownWriters[connection.id] == nil, let instance = mySQL?.auroraInstance(of: connection) {
                    knownWriters[connection.id] = Self.writer(in: instance)
                }
            case .failed:
                heard[connection.id] = nil
                openings[connection.id] = nil
                // Lost (rather than disconnected or never connected): Aurora may be failing over.
                if connection.wasLost, connection.isAurora, following[connection.id] == nil { follow(connection, cause: .lostConnection) }
            case .connecting:
                heard[connection.id] = nil
            }
        }
    }

    /// Whether one of a connection's later connections is waiting for a paused serverless instance to wake up.
    func isWakingUp(_ connection: RelationalOpenConnection) -> Bool {
        openings[connection.id]?.values.contains { if case .waitingForServer = $0 { true } else { false } } == true
    }

    /// How long a connection's later connection has waited for the wake-up, in a sentence.
    func wakingSentence(of connection: RelationalOpenConnection) -> String? {
        let waits = (openings[connection.id] ?? [:]).values.compactMap { step -> Duration? in
            if case .waitingForServer(let elapsed) = step { elapsed } else { nil }
        }
        guard let longest = waits.max() else { return nil }
        return MySQLConnectProgress.waitingForServer(elapsed: longest).sentence
    }

    /// Whether a connection is being followed through a failover now.
    func isFollowing(_ connection: RelationalOpenConnection) -> Bool { following[connection.id] != nil }

    /// What a read of a connection's Aurora instance found (the window model tells it): the writer it knows of, unless
    /// a failover is being followed.
    func noteInstance(_ info: AuroraInstanceInfo, of connection: RelationalOpenConnection) {
        guard following[connection.id] == nil else { return }
        let writer = Self.writer(in: info)
        if !writer.isEmpty { knownWriters[connection.id] = writer }
    }

    /// The person started a failover of the connection's cluster (`target` the reader asked for, nil when Aurora
    /// picks): follow it now, without waiting for the connection to notice.
    func expectFailover(of connection: RelationalOpenConnection, to target: String?) {
        if following[connection.id] != nil {
            causes[connection.id, default: []].append(.failover(target: target))
        } else {
            follow(connection, cause: .failover(target: target))
        }
    }

    private func listen(to session: any MySQLSession, of connection: RelationalOpenConnection) {
        let id = connection.id
        let heard = HeardSession(session)
        self.heard[id] = heard
        openings[id] = nil
        session.setEventHandler { [weak self, weak heard] event in
            Task { @MainActor in
                guard let self, let heard, self.heard[id] === heard else { return }
                self.hear(event, connection: id)
            }
        }
    }

    private func hear(_ event: MySQLSessionEvent, connection id: ConnectionProfile.ID) {
        guard let connection = workspace?.connection(id) else { return }
        switch event {
        case .opening(let open, let step):
            openings[id, default: [:]][open] = step
            if case .waitingForServer = step, following[id] == nil, let sentence = wakingSentence(of: connection) {
                let date = wakingNotices[id] ?? Date()
                wakingNotices[id] = date
                workspace?.notices[id] = RelationalConnectionNotice(
                    text: "Aurora is waking the database up for “\(connection.name)”: \(sentence.prefix(1).lowercased() + sentence.dropFirst()) "
                        + "A paused serverless instance takes about 15 seconds, and 30 or more after a day asleep.",
                    style: .progress, date: date)
            }
        case .opened(let open):
            openings[id]?[open] = nil
            if openings[id]?.isEmpty == true { openings[id] = nil }
            if !isWakingUp(connection), let date = wakingNotices[id] {
                wakingNotices[id] = nil
                if workspace?.notices[id]?.date == date { workspace?.notices[id] = nil }
            }
        case .failoverSign(let readOnly):
            if following[id] != nil {
                causes[id, default: []].append(readOnly ? .readOnlyWrite : .lostConnection)
            } else {
                follow(connection, cause: readOnly ? .readOnlyWrite : .lostConnection)
            }
        }
    }

    // MARK: Following a failover

    /// Reconnects a connection to its cluster's writer (or its reader endpoint's readers) after a failover's sign, then
    /// says what happened.
    private func follow(_ connection: RelationalOpenConnection, cause: Cause) {
        let id = connection.id
        guard following[id] == nil else { return }
        let started = Date()
        following[id] = started
        causes[id] = [cause]
        wakingNotices[id] = nil
        let before = knownWriters[id] ?? mySQL?.auroraInstance(of: connection).map(Self.writer(in:))
        // The consoles' transactions are lost with their connections; they're told once PuggleDB has reconnected.
        let consoles = self.consoles(on: connection).filter { $0.hasOpenTransaction && !$0.isBusy }
        postProgress(for: connection, cause: cause, since: started)
        followTasks[id]?.cancel()
        followTasks[id] = Task { [weak self] in
            await self?.reconnect(connection, before: before, consoles: consoles, started: started)
        }
    }

    private func reconnect(_ connection: RelationalOpenConnection, before: String?, consoles: [RelationalConsoleModel], started: Date) async {
        let id = connection.id
        let clock = ContinuousClock()
        let deadline = clock.now + AuroraFailover.reconnectLimit
        let expectsWriter = connection.auroraExpectsWriter
        var lastProblem: String?
        defer {
            following[id] = nil
            followTasks[id] = nil
        }
        while clock.now < deadline {
            guard !Task.isCancelled, workspace?.connection(id) === connection else { return }
            postProgress(for: connection, cause: causes[id]?.first ?? .lostConnection, since: started)
            switch connection.state {
            case .connecting:
                try? await Task.sleep(for: .milliseconds(250))
            case .failed(let message):
                // Disconnected by the person meanwhile: nothing more to follow.
                guard connection.wasLost else {
                    clearNotice(of: connection)
                    return
                }
                lastProblem = message
                connection.start()
                while case .connecting = connection.state, clock.now < deadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                if case .failed(let message) = connection.state {
                    lastProblem = message
                    try? await Task.sleep(for: AuroraFailover.retryInterval)
                }
            case .connected(let session):
                guard let session = session as? any MySQLSession else { return }
                do {
                    try await session.refreshAurora()
                    guard let info = await session.aurora else {
                        clearNotice(of: connection)
                        return
                    }
                    let writer = Self.writer(in: info)
                    if expectsWriter, !info.isWriter {
                        // The writer endpoint still reaches the old writer, a reader now (stale DNS): connect again.
                        lastProblem = "The writer endpoint still reached \(info.serverID), which is a reader now."
                        try? await Task.sleep(for: AuroraFailover.retryInterval)
                        guard workspace?.connection(id) === connection, connection.session === session else { continue }
                        restart(connection, because: lastProblem ?? "")
                        continue
                    }
                    if causes[id]?.contains(where: { if case .failover = $0 { true } else { false } }) == true, let before, writer == before,
                       clock.now < deadline {
                        // The failover the person started hasn't happened yet: Aurora takes up to a minute.
                        lastProblem = "\(before) is still the writer."
                        try? await Task.sleep(for: AuroraFailover.retryInterval)
                        continue
                    }
                    finish(connection, info: info, before: before, consoles: consoles)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    lastProblem = OpenConnection.message(error)
                    if AuroraFailover.isLostConnection(error) || AuroraFailover.shouldReconnect(after: error, expectingWriter: expectsWriter) {
                        guard connection.session === session else { continue }
                        restart(connection, because: lastProblem ?? "")
                    } else {
                        try? await Task.sleep(for: AuroraFailover.retryInterval)
                    }
                }
            }
        }
        guard workspace?.connection(id) === connection else { return }
        let seconds = Int(AuroraFailover.reconnectLimit.components.seconds)
        workspace?.notices[id] = RelationalConnectionNotice(
            text: "PuggleDB couldn’t reach the cluster’s writer again within \(seconds) seconds"
                + (lastProblem.map { ": \($0.hasSuffix(".") ? String($0.dropLast()) : $0)." } ?? ".")
                + " Check the cluster in Amazon RDS, then reconnect.",
            style: .warning)
    }

    /// Closes a connection's session and connects it again with a new one (its tabs stay).
    private func restart(_ connection: RelationalOpenConnection, because reason: String) {
        if connection.session != nil {
            connection.noteFailure(DatabaseError.connection(message: reason))
        }
        connection.start()
    }

    /// Reconnected: the window learns the new writer, the consoles hear about their transactions, the notice says what
    /// happened.
    private func finish(_ connection: RelationalOpenConnection, info: AuroraInstanceInfo, before: String?, consoles: [RelationalConsoleModel]) {
        let id = connection.id
        let causes = causes[id] ?? []
        self.causes[id] = nil
        let writer = Self.writer(in: info)
        knownWriters[id] = writer
        lastFollowed[id] = (writer, Date())
        mySQL?.adopt(info, for: connection)
        let changed = before.map { $0 != writer } ?? causes.contains { if case .failover = $0 { true } else { false } }
        var text: String
        if !connection.auroraExpectsWriter {
            text = "The connection to “\(connection.name)” was lost"
                + (changed ? ", as Aurora failed over (\(writer) is the cluster’s writer now)" : "")
                + ". PuggleDB reconnected, to \(info.serverID)."
        } else if changed {
            text = "Aurora failed over: \(writer) is the cluster’s writer now" + (before.map { " (it was \($0))" } ?? "")
                + ", and PuggleDB reconnected to it."
        } else {
            text = "The connection to “\(connection.name)” was lost, and PuggleDB reconnected to the cluster’s writer, \(writer)."
        }
        if causes.contains(.readOnlyWrite) {
            text += " The write the old writer refused didn’t change anything: run it again."
        }
        // The consoles that had a transaction open lost it with their connection.
        let rolledBack = consoles.filter { !$0.isClosed }
        if !rolledBack.isEmpty {
            text += rolledBack.count == 1 ? " A console’s open transaction was rolled back." : " \(rolledBack.count) consoles’ open transactions were rolled back."
        }
        for console in rolledBack {
            let why = changed ? "Aurora failed over" : "The connection was lost"
            console.connectionLost("\(why), so the console’s connection closed.")
            console.problem = "\(why), so this console’s open transaction was rolled back: nothing in it was committed. "
                + "The console runs on \(info.serverID) from now on."
        }
        // Every console on the connection connects again, so its next run goes to the new writer.
        for console in self.consoles(on: connection) where !console.isBusy && !console.isClosed {
            console.reconnect()
        }
        workspace?.notices[id] = RelationalConnectionNotice(text: text, style: causes.contains(.readOnlyWrite) || !rolledBack.isEmpty ? .warning : .info)
        // The cluster view reads the cluster again.
        if let tab = workspace?.tab(MySQLToolKind.auroraCluster.identity(), in: connection), let model = tab.model as? AuroraClusterModel {
            model.followedFailover(to: info)
        }
    }

    // MARK: Notices

    private func postProgress(for connection: RelationalOpenConnection, cause: Cause, since started: Date) {
        let seconds = max(0, Int(Date().timeIntervalSince(started)))
        let elapsed = seconds < 2 ? "" : " (\(seconds) seconds so far)"
        let text: String
        switch cause {
        case .failover(let target):
            text = "Aurora is failing over" + (target.map { " to \($0)" } ?? "") + ": PuggleDB reconnects to the new writer once it’s ready\(elapsed)…"
        case .readOnlyWrite:
            text = "The old writer refused a write as read-only, so Aurora has failed over: PuggleDB is reconnecting to the new writer\(elapsed)…"
        case .lostConnection:
            text = connection.auroraExpectsWriter
                ? "The connection to “\(connection.name)” was lost, so Aurora may be failing over: PuggleDB is reconnecting to the cluster’s writer\(elapsed)…"
                : "The connection to “\(connection.name)” was lost, so Aurora may be failing over: PuggleDB is reconnecting\(elapsed)…"
        }
        workspace?.notices[connection.id] = RelationalConnectionNotice(text: text, style: .progress, date: following[connection.id] ?? Date())
    }

    private func clearNotice(of connection: RelationalOpenConnection) {
        if workspace?.notices[connection.id]?.style == .progress { workspace?.notices[connection.id] = nil }
    }

    // MARK: Helpers

    /// The window's consoles on a connection.
    private func consoles(on connection: RelationalOpenConnection) -> [RelationalConsoleModel] {
        workspace?.tabs.compactMap(\.console).filter { $0.connection === connection } ?? []
    }

    /// The cluster's writer as an instance read saw it: the topology's writer, else the instance itself when it's the
    /// writer.
    static func writer(in info: AuroraInstanceInfo) -> String {
        info.writer?.serverID ?? (info.isWriter ? info.serverID : "")
    }

    private func forget(_ id: ConnectionProfile.ID) {
        heard[id] = nil
        openings[id] = nil
        knownWriters[id] = nil
        causes[id] = nil
        wakingNotices[id] = nil
        followTasks[id]?.cancel()
        followTasks[id] = nil
        following[id] = nil
        workspace?.notices[id] = nil
    }
}

/// A session whose events a follower hears, held weakly.
private final class HeardSession {
    weak var session: (any MySQLSession)?

    init(_ session: any MySQLSession) {
        self.session = session
    }
}

extension RelationalOpenConnection {
    /// Whether the connection is meant for the cluster's writer: through the writer (cluster) endpoint, or a host typed
    /// in that is one. Through the reader endpoint, a custom endpoint or an instance's own, any instance may answer.
    var auroraExpectsWriter: Bool {
        guard let profile = mySQLProfile else { return false }
        switch profile.aws?.endpoint ?? .manual {
        case .writer: return true
        case .reader, .custom, .instance: return false
        case .manual:
            let host = profile.host.lowercased()
            return host.contains(".cluster-") && !host.contains(".cluster-ro-") && !host.contains(".cluster-custom-")
        }
    }
}
