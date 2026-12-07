import Foundation

/// A change the person started from the cluster or workgroup tool, which the tool follows by asking AWS now and then
/// until AWS describes it done: the only time the tools ask AWS on their own. Each kind of change is asked about at a
/// gentle pace that slows as it goes on, and for a limited time, after which the tool stops asking and says how to look
/// again.
public struct RedshiftClusterFollow: Hashable, Sendable {
    public enum Change: Hashable, Sendable {
        case pause, resume, reboot
        case resize(classic: Bool)
        case cancelResize
        /// A workgroup's capacity: the base and maximum it's being set to (nil for one left as it was).
        case capacity(base: Int?, max: Int?)
        /// A snapshot being taken, by its name.
        case snapshot(String)
    }

    public var change: Change
    /// When AWS took the request.
    public var started: Date
    /// Whether AWS has described the cluster or workgroup as busy with it since it started: until it has, a description
    /// that already looks settled may be from before AWS began.
    public private(set) var hasSeenItUnderWay = false

    public init(_ change: Change, started: Date = Date()) {
        self.change = change
        self.started = started
    }

    /// How long a description that looks settled is doubted, when AWS hasn't yet described the change under way.
    static let doubtFor: TimeInterval = 60

    /// Whether the cluster, as AWS describes it now (with the resize's progress, when it was read), shows the change
    /// done: paused, available again, or the resize over; or AWS says the cluster failed (`ClusterAvailabilityStatus`
    /// "Failed"), which following it longer won't change. Any state but available is the change under way, whatever
    /// AWS's free-form status calls it ("pausing", "rebooting", a status AWS adds later). Notes what it sees, for later
    /// descriptions.
    public mutating func isSettled(by cluster: RedshiftAWSCluster, resize: RedshiftAWSResizeProgress? = nil, at now: Date = Date()) -> Bool {
        let failed = cluster.availability?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "failed"
        let settled: Bool
        switch change {
        case .pause:
            if cluster.isPaused { return true }
            if !cluster.isAvailable { hasSeenItUnderWay = true }
            // Available again once AWS has been at it: it didn't pause.
            settled = cluster.isAvailable
        case .resume, .reboot:
            if !cluster.isAvailable { hasSeenItUnderWay = true }
            settled = cluster.isAvailable
        case .resize:
            if !cluster.isAvailable || cluster.isResizing || resize?.isInProgress == true { hasSeenItUnderWay = true }
            settled = cluster.isAvailable && !cluster.isResizing && resize?.isInProgress != true
        case .cancelResize:
            if !cluster.isAvailable || cluster.isResizing { hasSeenItUnderWay = true }
            settled = cluster.isAvailable && !cluster.isResizing
        case .capacity, .snapshot:
            return false
        }
        if failed { return true }
        return settled && (hasSeenItUnderWay || now.timeIntervalSince(started) >= Self.doubtFor)
    }

    /// Whether the workgroup, as AWS describes it now, shows a capacity change done: available, with the capacities it
    /// was set to.
    public mutating func isSettled(by workgroup: RedshiftAWSWorkgroup, at now: Date = Date()) -> Bool {
        guard case .capacity(let base, let max) = change else { return false }
        if !workgroup.isAvailable { hasSeenItUnderWay = true }
        let values = (base == nil || workgroup.baseCapacity == base) && (max == nil || workgroup.maxCapacity == max)
        return workgroup.isAvailable && values && (hasSeenItUnderWay || now.timeIntervalSince(started) >= Self.doubtFor)
    }

    /// Whether a snapshot being taken is done, as AWS describes it now: no longer being made (taken, or failed). Nil
    /// when it isn't listed, which counts as not done yet.
    public func isSettled(bySnapshotStatus status: String?) -> Bool {
        guard case .snapshot = change, let status else { return false }
        return !["creating", "copying"].contains(status.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// How long to wait before asking AWS again, when the change has been under way for `elapsed`: more slowly the
    /// longer it takes.
    public func interval(after elapsed: TimeInterval) -> Duration {
        let minutes = elapsed / 60
        switch change {
        case .pause, .resume:
            return minutes < 2 ? .seconds(10) : minutes < 10 ? .seconds(20) : .seconds(30)
        case .reboot, .capacity:
            return minutes < 5 ? .seconds(10) : .seconds(30)
        case .resize(let classic):
            if classic { return minutes < 30 ? .seconds(60) : .seconds(120) }
            return minutes < 5 ? .seconds(20) : minutes < 30 ? .seconds(30) : .seconds(60)
        case .cancelResize:
            return minutes < 10 ? .seconds(20) : .seconds(60)
        case .snapshot:
            return minutes < 10 ? .seconds(20) : .seconds(60)
        }
    }

    /// How long the change is followed at most; after that the tool stops asking, and says it's still under way.
    public var limit: TimeInterval {
        switch change {
        case .pause, .resume: 45 * 60
        case .reboot, .capacity: 20 * 60
        case .resize(let classic): classic ? 24 * 3600 : 2 * 3600
        case .cancelResize: 2 * 3600
        case .snapshot: 3 * 3600
        }
    }

    /// What's under way, for the tool's banner: "Pausing…", "Resizing (classic)…".
    public var title: String {
        switch change {
        case .pause: "Pausing…"
        case .resume: "Resuming…"
        case .reboot: "Rebooting…"
        case .resize(let classic): classic ? "Resizing (classic)…" : "Resizing (elastic)…"
        case .cancelResize: "Cancelling the resize…"
        case .capacity: "Changing capacity…"
        case .snapshot(let name): "Creating the snapshot “\(name)”…"
        }
    }

    /// What the tool says once it stops asking before the change is done.
    public var stillGoingSentence: String {
        "AWS still describes it as under way, so PuggleDB has stopped asking. Choose Refresh to see how it’s going."
    }
}
