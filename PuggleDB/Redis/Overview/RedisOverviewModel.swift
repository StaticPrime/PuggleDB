import AppKit
import Observation
import PuggleDBKit

/// The overview strip's state (Tools area): the metrics of the connection in front, read again every few seconds while
/// the window shows. One per window (`RedisWorkspaceModel.overview`).
///
/// Each session has its own sampler (`RedisOverviewSampler`), kept while the session lasts, so its history (the
/// popover's sparklines) and its nodes' `io-threads` survive switching between connections. Readings stop while the
/// window is minimized or hidden behind others; when it shows again the sampler starts its CPU figure over (CPU use
/// takes two readings, so the strip says "Calculating…" for one interval). With no metric to show (the user may not run
/// INFO), readings stop until asked again.
@Observable
final class RedisOverviewModel {
    /// A session being read, and its connection.
    private struct Target: Equatable {
        let connectionID: ConnectionProfile.ID
        let session: ObjectIdentifier
    }

    weak var workspace: RedisWorkspaceModel? {
        didSet { follow() }
    }
    /// The latest reading of the connection in front; nil before the first, or with nothing in front.
    private(set) var overview: RedisOverview?
    /// The readings of the connection in front so far, oldest first, for the sparklines.
    private(set) var history: [RedisMetricsPoint] = []
    /// The connection `overview` describes.
    private(set) var connectionID: ConnectionProfile.ID?
    /// Why the latest reading failed.
    private(set) var problem: String?
    /// Whether a reading is under way.
    private(set) var isReading = false
    /// Whether readings stopped because the server gave nothing to show (INFO refused): `refresh()` tries again.
    private(set) var stoppedForNoMetrics = false
    /// Whether the window shows; readings wait while it doesn't.
    private(set) var isWindowVisible = true
    /// Whether the strip's details (its popover) show.
    var showsDetails = false
    /// How often the strip reads the server, in seconds (1, 2, 5, 10 or 30), the same for every window.
    var interval: TimeInterval = RedisToolPreferences.overviewInterval {
        didSet {
            guard interval != oldValue else { return }
            RedisToolPreferences.overviewInterval = interval
            restartPolling()
        }
    }

    @ObservationIgnored private var samplers: [ObjectIdentifier: (connectionID: ConnectionProfile.ID, sampler: RedisOverviewSampler)] = [:]
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var isClosed = false

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            let window = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.windowChanged(window) }
        })
    }

    /// The connection in front, when it's connected.
    var connection: RedisOpenConnection? {
        guard let id = connectionID else { return nil }
        return workspace?.connection(id)
    }

    /// Keys in the logical database in front, outside a cluster.
    var keysInFrontDatabase: Int64? {
        guard let overview, overview.mode != .cluster, let database = workspace?.frontDatabase else { return nil }
        return Int64(overview.keyspace.first { $0.database == database }?.keys ?? 0)
    }

    // MARK: Following the connection in front

    /// Reads the connection in front, and follows it as it changes (another tab, another selection, a reconnect).
    private func follow() {
        guard !isClosed, let workspace else { return }
        withObservationTracking {
            _ = workspace.frontConnection?.session
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.follow() }
        }
        retarget()
    }

    private func retarget() {
        let connection = workspace?.frontConnection
        let session = connection?.session
        let next = connection.flatMap { connection in session.map { Target(connectionID: connection.id, session: ObjectIdentifier($0)) } }
        guard next != target else { return }
        target = next
        task?.cancel()
        task = nil
        if connectionID != connection?.id {
            overview = nil
            problem = nil
        }
        stoppedForNoMetrics = false
        connectionID = session == nil ? nil : connection?.id
        guard let connection, let session else {
            overview = nil
            history = []
            return
        }
        let sampler = sampler(for: session, connection: connection)
        history = sampler.history
        startPolling(connection, sampler)
    }

    /// The session's sampler, made the first time; samplers of the connection's earlier sessions go.
    private func sampler(for session: any RedisSession, connection: RedisOpenConnection) -> RedisOverviewSampler {
        let key = ObjectIdentifier(session)
        if let existing = samplers[key] { return existing.sampler }
        samplers = samplers.filter { $0.value.connectionID != connection.id }
        let sampler = RedisOverviewSampler(session: session, database: connection.profile.database)
        samplers[key] = (connection.id, sampler)
        return sampler
    }

    // MARK: Polling

    private func startPolling(_ connection: RedisOpenConnection, _ sampler: RedisOverviewSampler) {
        task?.cancel()
        guard isWindowVisible, !isClosed else {
            task = nil
            return
        }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let model = self else { return }
                let keepsGoing = await model.read(connection, sampler)
                guard keepsGoing, !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(model.interval))
            }
        }
    }

    /// Takes one reading; false when polling should stop (the connection was lost, or there's nothing to show).
    private func read(_ connection: RedisOpenConnection, _ sampler: RedisOverviewSampler) async -> Bool {
        isReading = true
        defer { isReading = false }
        do {
            let reading = try await sampler.sample()
            guard !Task.isCancelled, connection.id == connectionID else { return false }
            overview = reading
            history = sampler.history
            problem = nil
            if !reading.hasMetrics {
                stoppedForNoMetrics = true
                return false
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            if connection.noteFailure(error) { return false }
            problem = RedisToolError.message(error)
            return true
        }
    }

    /// Reads at once, then carries on at the interval: the popover's Refresh, and after a change of interval.
    func refresh() {
        stoppedForNoMetrics = false
        restartPolling()
    }

    /// Starts the readings over, the CPU figure too (it says "Calculating…" again for one interval), as when the window
    /// shows again.
    func startOver() {
        if let target, let entry = samplers[target.session] { entry.sampler.reset() }
        stoppedForNoMetrics = false
        restartPolling()
    }

    private func restartPolling() {
        guard let target, let entry = samplers[target.session], let connection = workspace?.connection(target.connectionID) else { return }
        startPolling(connection, entry.sampler)
    }

    /// The window was minimized, hidden or shown again: readings stop, or start over (the CPU figure too).
    private func windowChanged(_ id: ObjectIdentifier?) {
        guard let window = workspace?.hostWindow, id == ObjectIdentifier(window) else { return }
        let visible = RedisWindowVisibility.isVisible(window)
        guard visible != isWindowVisible else { return }
        isWindowVisible = visible
        if visible {
            startOver()
        } else {
            task?.cancel()
            task = nil
        }
    }

    // MARK: Closing

    /// A connection was disconnected: the overview stops reading it and forgets its history.
    func disconnected(_ connection: RedisOpenConnection) {
        samplers = samplers.filter { $0.value.connectionID != connection.id }
        if target?.connectionID == connection.id {
            task?.cancel()
            task = nil
            target = nil
            overview = nil
            history = []
            connectionID = nil
        }
    }

    /// The window is closing: the overview stops reading.
    func close() {
        isClosed = true
        task?.cancel()
        task = nil
        samplers = [:]
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
}
