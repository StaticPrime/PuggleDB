import Foundation

/// Which of a cluster’s endpoints a listener plays.
enum StandInEndpointRole: Hashable, Sendable {
    /// The cluster (writer) endpoint.
    case writer
    /// The reader endpoint.
    case reader
    /// A custom endpoint, by name.
    case custom(String)
    /// An instance’s own endpoint, by identifier.
    case instance(String)
}

/// Where a new connection goes.
enum StandInRoute: Hashable, Sendable {
    /// To an instance, as the writer or a reader.
    case instance(String, isWriter: Bool)
    /// Nowhere, and why.
    case refused(String)
}

/// One cluster while the stand-in plays it: which instance writes, failovers and reboots in progress, how many client
/// connections it has and whether its serverless instances are paused. Every change takes the time it happens, so tests
/// can drive it with a clock of their own.
struct StandInClusterState: Sendable {
    let cluster: AuroraStandInConfiguration.Cluster
    /// The writer’s identifier.
    private(set) var writer: String
    /// Until when the cluster refuses connections because it’s failing over.
    private(set) var failingOverUntil: Date?
    /// The old writer, which still gets the writer endpoint’s next connections after a failover, and how many.
    private(set) var staleWriter: String?
    private(set) var staleConnectionsLeft = 0
    /// Instances rebooting, and until when.
    private(set) var rebootingUntil: [String: Date] = [:]
    /// The pause, from running to paused to waking and back.
    private(set) var pause = Pause.running
    /// Client connections open now.
    private(set) var connections = 0
    /// Since when the cluster has had no client connections.
    private(set) var idleSince: Date?
    private var readerTurn = 0
    private var customTurns: [String: Int] = [:]

    /// Where the serverless instances are.
    enum Pause: Hashable, Sendable {
        case running
        case paused
        /// Waking for a connection, until the date.
        case waking(until: Date)
    }

    init(cluster: AuroraStandInConfiguration.Cluster, now: Date) {
        self.cluster = cluster
        writer = cluster.initialWriter
        idleSince = now
    }

    /// The instances’ identifiers, as the configuration lists them.
    var instanceIDs: [String] { cluster.instances.map(\.identifier) }

    /// Whether the cluster is failing over at `now`.
    func isFailingOver(at now: Date) -> Bool {
        failingOverUntil.map { now < $0 } ?? false
    }

    /// Whether an instance is rebooting at `now`.
    func isRebooting(_ instance: String, at now: Date) -> Bool {
        rebootingUntil[instance].map { now < $0 } ?? false
    }

    /// Whether an instance is the writer.
    func isWriter(_ instance: String) -> Bool { instance == writer }

    /// The readers, as the configuration lists them.
    var readers: [String] { instanceIDs.filter { $0 != writer } }

    // MARK: Routing

    /// Where a new connection to one of the cluster’s endpoints goes at `now`. The writer endpoint’s first connections
    /// after a failover reach the old writer, which answers as a reader now; the reader endpoint takes the readers in
    /// turn (the writer when there’s none); a custom endpoint takes its members in turn (only readers for a READER
    /// endpoint, while there are some).
    mutating func route(_ role: StandInEndpointRole, now: Date) -> StandInRoute {
        if isFailingOver(at: now) { return .refused("the cluster is failing over") }
        switch role {
        case .writer:
            if let stale = staleWriter, staleConnectionsLeft > 0 {
                staleConnectionsLeft -= 1
                if staleConnectionsLeft == 0 { staleWriter = nil }
                return .instance(stale, isWriter: false)
            }
            return isRebooting(writer, at: now) ? .refused("the writer instance \(writer) is rebooting") : .instance(writer, isWriter: true)
        case .reader:
            let available = readers.filter { !isRebooting($0, at: now) }
            guard !available.isEmpty else {
                return isRebooting(writer, at: now) ? .refused("every instance is rebooting") : .instance(writer, isWriter: true)
            }
            defer { readerTurn += 1 }
            let chosen = available[readerTurn % available.count]
            return .instance(chosen, isWriter: false)
        case .custom(let name):
            guard let endpoint = cluster.customEndpoints.first(where: { $0.name == name }) else { return .refused("the cluster has no custom endpoint \(name)") }
            var members = endpoint.members.filter { instanceIDs.contains($0) && !isRebooting($0, at: now) }
            if endpoint.type.uppercased() == "READER", members.contains(where: { $0 != writer }) { members.removeAll { $0 == writer } }
            guard !members.isEmpty else { return .refused("no member of \(name) is available") }
            let turn = customTurns[name, default: 0]
            customTurns[name] = turn + 1
            let chosen = members[turn % members.count]
            return .instance(chosen, isWriter: chosen == writer)
        case .instance(let id):
            guard instanceIDs.contains(id) else { return .refused("the cluster has no instance \(id)") }
            return isRebooting(id, at: now) ? .refused("the instance \(id) is rebooting") : .instance(id, isWriter: id == writer)
        }
    }

    // MARK: Failovers and reboots

    /// The instance a failover promotes when none is named: the reader with the best (lowest) promotion tier, the
    /// first listed among equals; the writer itself when there’s no reader (it’s recovered in place).
    var failoverTarget: String {
        let readers = cluster.instances.filter { $0.identifier != writer }
        let best = readers.enumerated().min { lhs, rhs in
            (lhs.element.promotionTier, lhs.offset) < (rhs.element.promotionTier, rhs.offset)
        }
        return best?.element.identifier ?? writer
    }

    /// Fails over to `target` (or `failoverTarget`): the roles swap, connections are refused for `refusalSeconds`, the
    /// old writer still gets the writer endpoint’s next `staleConnections` connections, and paused instances wake.
    /// Returns the new writer.
    @discardableResult
    mutating func failover(to target: String?, now: Date, refusalSeconds: Double, staleConnections: Int) -> String {
        let newWriter = target ?? failoverTarget
        let oldWriter = writer
        writer = newWriter
        failingOverUntil = now.addingTimeInterval(refusalSeconds)
        if newWriter != oldWriter, staleConnections > 0 {
            staleWriter = oldWriter
            staleConnectionsLeft = staleConnections
        } else {
            staleWriter = nil
            staleConnectionsLeft = 0
        }
        if pause != .running { pause = .running }
        return newWriter
    }

    /// Reboots an instance: its connections are refused for `seconds`, and paused instances wake.
    mutating func reboot(_ instance: String, now: Date, seconds: Double) {
        rebootingUntil[instance] = now.addingTimeInterval(seconds)
        if pause != .running { pause = .running }
    }

    // MARK: Connections and pauses

    /// What a new connection must do about the pause.
    enum Wake: Hashable, Sendable {
        /// Nothing: the instances are running.
        case none
        /// Wait until the date; `startedWake` for the connection that woke the cluster.
        case wait(until: Date, startedWake: Bool)
    }

    /// Counts a new client connection, and says whether it must wait for the instances to wake: any connection attempt
    /// wakes a paused cluster, which takes `wakeUpDelay`, and connections arriving meanwhile wait for the same wake.
    mutating func connectionOpened(now: Date, wakeUpDelay: Double) -> Wake {
        connections += 1
        idleSince = nil
        switch pause {
        case .running:
            return .none
        case .paused:
            let until = now.addingTimeInterval(wakeUpDelay)
            pause = .waking(until: until)
            return .wait(until: until, startedWake: true)
        case .waking(let until):
            if now >= until {
                pause = .running
                return .none
            }
            return .wait(until: until, startedWake: false)
        }
    }

    /// Marks the wake that ended at `until` done.
    mutating func wakeFinished(_ until: Date) {
        if case .waking(let current) = pause, current <= until { pause = .running }
    }

    /// Counts a client connection that ended.
    mutating func connectionClosed(now: Date) {
        connections = max(0, connections - 1)
        if connections == 0 { idleSince = now }
    }

    /// Pauses the cluster when it pauses when idle and has had no client connections for `secondsUntilAutoPause`.
    /// Returns whether it paused just now.
    mutating func pauseIfIdle(now: Date) -> Bool {
        guard cluster.pausesWhenIdle, pause == .running, connections == 0, let idleSince else { return false }
        let seconds = Double(cluster.serverless?.secondsUntilAutoPause ?? 300)
        guard now.timeIntervalSince(idleSince) >= seconds else { return false }
        pause = .paused
        return true
    }

    /// Pauses the cluster now, whatever its connections, when it pauses when idle. Returns whether it paused just now.
    mutating func forcePause() -> Bool {
        guard cluster.pausesWhenIdle, pause != .paused else { return false }
        pause = .paused
        return true
    }

    /// Whether the serverless instances are paused (or still waking) at `now`.
    func isPaused(at now: Date) -> Bool {
        switch pause {
        case .running: false
        case .paused: true
        case .waking(let until): now < until
        }
    }

    // MARK: What the RDS API shows

    /// The cluster’s status: "failing-over" during a failover’s refusals, else "available" (a paused cluster says
    /// "available" too).
    func status(at now: Date) -> String {
        isFailingOver(at: now) ? "failing-over" : "available"
    }

    /// An instance’s status: "rebooting" while it reboots, else "available".
    func status(of instance: String, at now: Date) -> String {
        isRebooting(instance, at: now) ? "rebooting" : "available"
    }
}
