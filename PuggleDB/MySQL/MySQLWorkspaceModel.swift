import AppKit
import Observation
import PuggleDBKit

/// What a MySQL window keeps beyond the shared SQL window's workspace (`RelationalWorkspaceModel`, which holds its
/// connections, tabs and panels): the Aurora instance each Aurora connection reached (the toolbar's badge says writer
/// or reader), what each connection is doing while it connects (from `MySQLConnectActivity`), and the window's own
/// tools (`MySQLToolKind`: the administration areas' tabs and the Aurora cluster view), opened through `openTool`.
/// One per MySQL window (`MySQLWindowController.mySQL`).
@Observable
final class MySQLWorkspaceModel {
    /// The shared workspace: the window's connections and tabs.
    @ObservationIgnored private(set) weak var workspace: RelationalWorkspaceModel?
    /// The Aurora instance each connected Aurora connection reached, by connection, as last read: writer or reader,
    /// its identifier, the cluster's topology as it saw it. Read once a connection connects, again on
    /// `refreshAurora(of:)`; gone when it disconnects or is lost.
    private(set) var auroraInstances: [ConnectionProfile.ID: AuroraInstanceInfo] = [:]
    /// Why the Aurora instance couldn't be read, by connection.
    private(set) var auroraErrors: [ConnectionProfile.ID: String] = [:]
    /// The session each connection's instance was read on, so a connection that connects again is read again.
    @ObservationIgnored private var readSessions: [ConnectionProfile.ID: ObjectIdentifier] = [:]
    /// The connections whose instance is being read.
    @ObservationIgnored private var reading: Set<ConnectionProfile.ID> = []

    /// Follows the window's Aurora connections through failovers and wake-ups (Aurora area).
    let follower = AuroraFailoverFollower()

    /// Attaches the window's shared workspace (the window does, once both exist).
    func attach(to workspace: RelationalWorkspaceModel) {
        self.workspace = workspace
        follower.attach(workspace: workspace, mySQL: self)
    }

    // MARK: Connecting

    /// What a connection is doing while it connects (its connector's latest step); nil once it's connected or has
    /// failed, and for a connection that isn't connecting.
    func connectProgress(of connection: RelationalOpenConnection) -> MySQLConnectProgress? {
        guard case .connecting = connection.state else { return nil }
        return MySQLConnectActivity.shared.progress[connection.id]
    }

    /// Whether a connection is waiting for a paused serverless Aurora instance to wake up: as it connects, or once
    /// connected, for one of its later connections (a console's first run).
    func isWakingUp(_ connection: RelationalOpenConnection) -> Bool {
        if case .waitingForServer? = connectProgress(of: connection) { return true }
        return connection.session != nil && follower.isWakingUp(connection)
    }

    /// How long a connection has waited for a paused serverless instance to wake up, in a sentence; nil when it isn't
    /// waiting.
    func wakingSentence(of connection: RelationalOpenConnection) -> String? {
        if let progress = connectProgress(of: connection), case .waitingForServer = progress { return progress.sentence }
        return connection.session != nil ? follower.wakingSentence(of: connection) : nil
    }

    // MARK: Aurora

    /// The Aurora instance a connection reached, as last read; nil until it's read, and for a server that isn't Aurora.
    func auroraInstance(of connection: RelationalOpenConnection) -> AuroraInstanceInfo? {
        auroraInstances[connection.id]
    }

    /// Follows the window's connections (the window calls it whenever they change): each Aurora connection that has
    /// connected (again) has its instance read; what was read for connections that went is let go of.
    func connectionsChanged() {
        guard let workspace else { return }
        follower.connectionsChanged()
        let present = Set(workspace.connections.map(\.id))
        for id in Array(auroraInstances.keys) + Array(auroraErrors.keys) where !present.contains(id) { forget(id) }
        for connection in workspace.connections {
            guard let session = connection.mySQLSession else {
                forget(connection.id)
                continue
            }
            guard session.server.isAurora, readSessions[connection.id] != ObjectIdentifier(session), !reading.contains(connection.id) else { continue }
            Task { await readAurora(of: connection, session: session) }
        }
    }

    /// Reads the Aurora instance a connection reached again (after a failover, say), asking the server afresh.
    func refreshAurora(of connection: RelationalOpenConnection) async {
        guard let session = connection.mySQLSession, session.server.isAurora else { return }
        await readAurora(of: connection, session: session, refreshing: true)
    }

    private func readAurora(of connection: RelationalOpenConnection, session: any MySQLSession, refreshing: Bool = false) async {
        let id = connection.id
        reading.insert(id)
        defer { reading.remove(id) }
        do {
            if refreshing { try await session.refreshAurora() }
            let info = await session.aurora
            // The connection may have been lost, or connected again with another session, meanwhile.
            guard connection.session === session else { return }
            readSessions[id] = ObjectIdentifier(session)
            auroraInstances[id] = info
            auroraErrors[id] = nil
            if let info { follower.noteInstance(info, of: connection) }
        } catch is CancellationError {
            return
        } catch {
            guard connection.session === session else { return }
            if connection.noteFailure(error) { return }
            readSessions[id] = ObjectIdentifier(session)
            auroraErrors[id] = OpenConnection.message(error)
        }
    }

    /// An Aurora instance a connection's session read elsewhere (the cluster view's refresh, a failover followed),
    /// for the badge.
    func adopt(_ info: AuroraInstanceInfo, for connection: RelationalOpenConnection) {
        guard let session = connection.mySQLSession else { return }
        readSessions[connection.id] = ObjectIdentifier(session)
        auroraInstances[connection.id] = info
        auroraErrors[connection.id] = nil
        follower.noteInstance(info, of: connection)
    }

    private func forget(_ id: ConnectionProfile.ID) {
        if auroraInstances[id] != nil { auroraInstances[id] = nil }
        if auroraErrors[id] != nil { auroraErrors[id] = nil }
        readSessions[id] = nil
    }
}
