import Foundation

/// How the cluster tool shows a provisioned cluster's state: AWS's availability (`ClusterAvailabilityStatus`, whether it
/// runs queries) as the headline, AWS's own status (`ClusterStatus`, free-form: "paused", "available, prep-for-resize")
/// beside it as AWS words it, a tone for the dot, and a sentence about connections when it isn't available.
public struct RedshiftClusterStatus: Hashable, Sendable {
    /// What the status dot shows.
    public enum Tone: String, Hashable, Sendable {
        /// Available: it takes connections and runs queries.
        case ready
        /// A change under way: pausing, resuming, resizing, rebooting, being changed or maintained, being made.
        case changing
        /// Paused: it runs nothing, and only its storage is billed.
        case stopped
        /// Failed, needing attention, or being deleted.
        case trouble
    }

    /// AWS's availability ("Available", "Unavailable", "Maintenance", "Modifying", "Failed"); AWS's status, capitalized,
    /// when it gives no availability.
    public var headline: String
    /// AWS's status as it words it.
    public var awsStatus: String
    public var tone: Tone
    /// What the state means for connections, in a sentence; nil when it's available.
    public var explanation: String?

    public init(_ cluster: RedshiftAWSCluster) {
        let status = cluster.status.trimmingCharacters(in: .whitespacesAndNewlines)
        let availability = cluster.availability?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        awsStatus = status
        headline = availability.isEmpty ? Self.capitalized(status) : availability
        tone = Self.tone(status: status.lowercased(), availability: availability.lowercased())
        explanation = cluster.unavailableSentence
    }

    /// The statuses of a change under way.
    static let changingStatuses: Set<String> = [
        "pausing", "resuming", "resizing", "cancelling-resize", "available, prep-for-resize", "available, resize-cleanup", "rebooting",
        "modifying", "renaming", "rotating-keys", "updating-hsm", "creating",
    ]

    /// The statuses of a cluster that needs attention or is going away.
    static let troubleStatuses: Set<String> = [
        "hardware-failure", "incompatible-hsm", "incompatible-network", "incompatible-parameters", "incompatible-restore", "storage-full",
        "deleting", "final-snapshot",
    ]

    static func tone(status: String, availability: String) -> Tone {
        if status == "paused" { return .stopped }
        if troubleStatuses.contains(status) || status.hasPrefix("incompatible-") { return .trouble }
        if changingStatuses.contains(status) { return .changing }
        switch availability {
        case "available": return .ready
        case "failed": return .trouble
        case "maintenance", "modifying", "unavailable": return .changing
        default: return status == "available" ? .ready : .changing
        }
    }

    static func capitalized(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst()
    }
}

/// How the workgroup tool shows a Serverless workgroup's state: AWS's status in plain words, with AWS's own word
/// beside it.
public struct RedshiftWorkgroupStatus: Hashable, Sendable {
    /// "Available", "Being changed", "Being made", "Being deleted"; AWS's word, capitalized, for any other.
    public var headline: String
    /// AWS's status as it words it: "AVAILABLE", "MODIFYING".
    public var awsStatus: String
    public var tone: RedshiftClusterStatus.Tone
    /// What the state means for connections, in a sentence; nil when it's available.
    public var explanation: String?

    public init(_ workgroup: RedshiftAWSWorkgroup) {
        let status = workgroup.status.trimmingCharacters(in: .whitespacesAndNewlines)
        awsStatus = status
        switch status.uppercased() {
        case "AVAILABLE": (headline, tone) = ("Available", .ready)
        case "MODIFYING": (headline, tone) = ("Being changed", .changing)
        case "CREATING": (headline, tone) = ("Being made", .changing)
        case "DELETING": (headline, tone) = ("Being deleted", .trouble)
        default: (headline, tone) = (RedshiftClusterStatus.capitalized(status.lowercased()), .changing)
        }
        explanation = workgroup.unavailableSentence
    }
}

// MARK: What can be done now

/// What the cluster tool can ask AWS to do to a provisioned cluster.
public enum RedshiftClusterAction: String, Hashable, Sendable, CaseIterable {
    case pause, resume, resize, cancelResize, reboot, createSnapshot

    /// The command's title in menus and on buttons.
    public var title: String {
        switch self {
        case .pause: "Pause Cluster…"
        case .resume: "Resume Cluster…"
        case .resize: "Resize Cluster…"
        case .cancelResize: "Cancel Resize…"
        case .reboot: "Reboot Cluster…"
        case .createSnapshot: "Create Snapshot…"
        }
    }
}

/// What the workgroup tool can ask AWS to do to a Serverless workgroup or its namespace.
public enum RedshiftWorkgroupAction: String, Hashable, Sendable, CaseIterable {
    case changeCapacity, createSnapshot

    public var title: String {
        switch self {
        case .changeCapacity: "Change Capacity…"
        case .createSnapshot: "Create Snapshot…"
        }
    }
}

extension RedshiftAWSCluster {
    /// Why AWS wouldn't take `action` now, as the cluster is described, in a sentence; nil when it would. AWS has the
    /// last word: what it refuses anyway comes back in its own words.
    public func refusal(of action: RedshiftClusterAction) -> String? {
        let name = "“\(identifier)”"
        let state = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let says = "AWS says \(name) is “\(status.trimmingCharacters(in: .whitespacesAndNewlines))”"
        let resumeFirst = isPaused ? " Resume it first." : ""
        switch action {
        case .pause:
            if isPaused { return "\(name) is already paused." }
            if state == "pausing" { return "\(name) is already pausing." }
            if usesHSM { return "AWS can’t pause \(name): it keeps its keys in a hardware security module (HSM)." }
            if automatedSnapshotRetentionDays == 0 {
                return "AWS can’t pause \(name) while its automated snapshots are off. Keep them for at least a day, then pause it."
            }
            if !isAvailable { return "AWS pauses a cluster only while it’s available. \(says)." }
        case .resume:
            if state == "pausing" { return "\(name) is still pausing. Resume it once it’s paused." }
            if state == "resuming" { return "\(name) is already resuming." }
            if !isPaused { return "\(name) isn’t paused." }
        case .resize:
            if isResizing { return "\(name) is already being resized." }
            if !isAvailable { return "AWS resizes a cluster only while it’s available. \(says).\(resumeFirst)" }
        case .cancelResize:
            if state == "cancelling-resize" { return "The resize of \(name) is already being cancelled." }
            if !isResizing { return "\(name) isn’t being resized." }
            if resize?.allowsCancel != true { return "AWS doesn’t allow this resize of \(name) to be cancelled." }
        case .reboot:
            if !isAvailable { return "AWS reboots a cluster only while it’s available. \(says).\(resumeFirst)" }
        case .createSnapshot:
            if !isAvailable { return "AWS takes a snapshot only while the cluster is available. \(says).\(resumeFirst)" }
        }
        return nil
    }
}

extension RedshiftAWSWorkgroup {
    /// Why AWS wouldn't take `action` now, as the workgroup (and its namespace, when it's been read) is described, in a
    /// sentence; nil when it would.
    public func refusal(of action: RedshiftWorkgroupAction, namespace: RedshiftAWSNamespace?) -> String? {
        switch action {
        case .changeCapacity:
            if !isAvailable { return "AWS changes a workgroup only while it’s available. AWS says “\(name)” is “\(status)”." }
        case .createSnapshot:
            if let namespace, !namespace.isAvailable {
                return "AWS takes a snapshot only while the namespace is available. AWS says “\(namespace.name)” is “\(namespace.status)”."
            }
        }
        return nil
    }
}
