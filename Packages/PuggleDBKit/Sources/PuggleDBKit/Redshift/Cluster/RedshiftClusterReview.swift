import Foundation

/// What the cluster and workgroup tools show before they ask AWS to change something: what AWS will do, what it
/// interrupts, what it costs (in plain words, without prices), and the request itself as AWS's API names it, for the
/// person to read and copy. Actions that end sessions are confirmed by typing the cluster's identifier.
public struct RedshiftClusterReview: Hashable, Sendable {
    /// The sheet's title: "Pause the cluster “pugshop”?"
    public var title: String
    /// The button that sends it: "Pause Cluster".
    public var actionTitle: String
    /// What AWS will do, and how long it takes.
    public var summary: String
    /// What it interrupts.
    public var interruption: String
    /// What it costs, or saves; nil when it changes nothing billed.
    public var cost: String?
    /// The service the request goes to ("Amazon Redshift", "Redshift Serverless") and its region.
    public var service: String
    public var region: String
    /// The requests PuggleDB sends, one a line: a provisioned cluster's as the Query API's form ("Action=PauseCluster",
    /// then each parameter), a Serverless one's as its operation and JSON body.
    public var request: String
    /// What to type to confirm, for actions that end sessions; nil when a click is enough.
    public var confirmName: String?
    /// Whether it ends sessions or may cancel queries: its button is marked as one that does.
    public var isDisruptive: Bool

    public init(title: String, actionTitle: String, summary: String, interruption: String, cost: String?, service: String, region: String,
                request: String, confirmName: String?, isDisruptive: Bool) {
        self.title = title
        self.actionTitle = actionTitle
        self.summary = summary
        self.interruption = interruption
        self.cost = cost
        self.service = service
        self.region = region
        self.request = request
        self.confirmName = confirmName
        self.isDisruptive = isDisruptive
    }

    static let provisioned = "Amazon Redshift"
    static let serverless = "Redshift Serverless"

    // MARK: Provisioned clusters

    /// Pausing a cluster: AWS takes a snapshot, ends every session and stops its compute billing; its storage is still
    /// billed.
    public static func pause(_ cluster: RedshiftAWSCluster, region: String) -> RedshiftClusterReview {
        let name = cluster.identifier
        return RedshiftClusterReview(
            title: "Pause the cluster “\(name)”?", actionTitle: "Pause Cluster",
            summary: "AWS takes a snapshot of “\(name)”, ends its sessions and pauses it. Pausing usually takes several minutes, up to about 15, and "
                + "can’t be cancelled once it starts. Resume the cluster to use it again.",
            interruption: "Every session on it ends and its running queries stop, this window’s connections to it included. Nothing can connect "
                + "until it’s resumed, and its scheduled actions, snapshots and maintenance wait.",
            cost: "While it’s paused, AWS stops billing its compute by the hour. Its storage and backups are still billed.",
            service: provisioned, region: region, request: query("PauseCluster", [("ClusterIdentifier", name)]), confirmName: name,
            isDisruptive: true)
    }

    /// Resuming a paused cluster.
    public static func resume(_ cluster: RedshiftAWSCluster, region: String) -> RedshiftClusterReview {
        let name = cluster.identifier
        return RedshiftClusterReview(
            title: "Resume the cluster “\(name)”?", actionTitle: "Resume Cluster",
            summary: "AWS resumes “\(name)”. It takes connections again after several minutes, depending on its size, and its first queries may be "
                + "slower while its data is brought back. If a new version is due, AWS may update it as it resumes.",
            interruption: "Nothing is running on it to interrupt.",
            cost: "AWS bills its compute by the hour again from when it resumes.",
            service: provisioned, region: region, request: query("ResumeCluster", [("ClusterIdentifier", name)]), confirmName: nil,
            isDisruptive: false)
    }

    /// Rebooting a cluster, which applies the changes waiting for a reboot.
    public static func reboot(_ cluster: RedshiftAWSCluster, region: String) -> RedshiftClusterReview {
        let name = cluster.identifier
        let pending = pendingSentence(cluster.pending).map { " " + $0 } ?? ""
        return RedshiftClusterReview(
            title: "Reboot the cluster “\(name)”?", actionTitle: "Reboot Cluster",
            summary: "AWS restarts “\(name)” as soon as it can. It’s unavailable for a minute or two, and changes waiting for a reboot are made."
                + pending,
            interruption: "Every session on it ends and its running queries stop, this window’s connections to it included.",
            cost: nil,
            service: provisioned, region: region, request: query("RebootCluster", [("ClusterIdentifier", name)]), confirmName: name,
            isDisruptive: true)
    }

    /// Resizing a cluster to `resize`'s node type and count, elastic or classic.
    public static func resize(_ cluster: RedshiftAWSCluster, to resize: RedshiftAWSResize, region: String) -> RedshiftClusterReview {
        let name = cluster.identifier
        let nodeType = resize.nodeType ?? cluster.nodeType
        let count = resize.numberOfNodes ?? cluster.numberOfNodes
        let before = nodes(cluster.numberOfNodes, cluster.nodeType)
        let after = nodes(count, nodeType)
        let changesType = nodeType != cluster.nodeType
        let summary: String
        let interruption: String
        if resize.isClassic {
            summary = "A classic resize copies the data in “\(name)” to new nodes, from \(before) to \(after). It can take hours, or longer for a "
                + "lot of data."
            interruption = "It restarts and is unavailable for a few minutes as the resize begins. After that it may be read-only, for longer the "
                + "more data it holds, until the resize is done."
        } else {
            summary = "An elastic resize changes “\(name)” from \(before) to \(after). It usually takes about 10 minutes."
            interruption = changesType
                ? "It’s read-only while AWS copies its data to the new nodes, and every connection is dropped when it moves to them."
                : "Connections are dropped briefly while it moves to the new nodes, and some running queries may fail."
        }
        var cost = changesType
            ? "Compute is billed per node-hour, and \(nodeType) nodes are billed at a different rate than \(cluster.nodeType): compare them for "
                + "\(region) on AWS’s pricing page. Reserved \(cluster.nodeType) nodes aren’t changed to \(nodeType) by a resize."
            : "Compute is billed per node-hour, so \(nodes(count)) \(count == 1 ? "costs" : "cost") \(multiple(count, of: cluster.numberOfNodes)) what "
                + "\(cluster.numberOfNodes) \(cluster.numberOfNodes == 1 ? "does" : "do")."
        if !changesType, count == cluster.numberOfNodes { cost = "It keeps the same number of nodes, so what it costs doesn’t change." }
        var parameters: [(String, String)] = [("ClusterIdentifier", name), ("NodeType", nodeType), ("ClusterType", count == 1 ? "single-node" : "multi-node"),
                                              ("NumberOfNodes", String(count))]
        if resize.isClassic { parameters.append(("Classic", "true")) }
        return RedshiftClusterReview(
            title: "Resize the cluster “\(name)”?", actionTitle: "Resize Cluster", summary: summary, interruption: interruption, cost: cost,
            service: provisioned, region: region, request: query("ResizeCluster", parameters), confirmName: name, isDisruptive: true)
    }

    /// Cancelling the resize under way.
    public static func cancelResize(_ cluster: RedshiftAWSCluster, region: String) -> RedshiftClusterReview {
        let name = cluster.identifier
        return RedshiftClusterReview(
            title: "Cancel the resize of “\(name)”?", actionTitle: "Cancel Resize",
            summary: "AWS stops the resize and puts “\(name)” back as it was, \(nodes(cluster.numberOfNodes, cluster.nodeType)). That can take a "
                + "while, and the cluster stays busy until it’s done.",
            interruption: "It may refuse or drop connections until it’s available again.",
            cost: nil,
            service: provisioned, region: region, request: query("CancelResize", [("ClusterIdentifier", name)]), confirmName: nil,
            isDisruptive: false)
    }

    /// Taking a manual snapshot of a cluster, kept `retentionDays` (nil: until it's deleted).
    public static func clusterSnapshot(of cluster: RedshiftAWSCluster, name: String, retentionDays: Int?, region: String) -> RedshiftClusterReview {
        var parameters = [("SnapshotIdentifier", name), ("ClusterIdentifier", cluster.identifier)]
        if let retentionDays { parameters.append(("ManualSnapshotRetentionPeriod", String(retentionDays))) }
        return RedshiftClusterReview(
            title: "Create a snapshot of “\(cluster.identifier)”?", actionTitle: "Create Snapshot",
            summary: "AWS takes a manual snapshot of “\(cluster.identifier)” named “\(name)”, \(kept(retentionDays)). It can take a while for a lot "
                + "of data; the snapshot can be restored as a new cluster.",
            interruption: "Nothing is interrupted: queries keep running while AWS takes it.",
            cost: "A manual snapshot is billed as backup storage for as long as it’s kept.",
            service: provisioned, region: region, request: query("CreateClusterSnapshot", parameters), confirmName: nil, isDisruptive: false)
    }

    // MARK: Serverless

    /// Setting a workgroup's base and maximum capacity, in RPUs; nil leaves one as it is. The requests come in the
    /// order AWS takes them: the maximum first when the new base is above the old maximum.
    public static func capacity(of workgroup: RedshiftAWSWorkgroup, base: Int?, max: Int?, region: String) -> RedshiftClusterReview {
        let name = workgroup.name
        let newBase = base.flatMap { $0 == workgroup.baseCapacity ? nil : $0 }
        let newMax = max.flatMap { $0 == workgroup.maxCapacity ? nil : $0 }
        var changes: [String] = []
        var requests: [String] = []
        func describe(_ what: String, from old: Int?, to new: Int) -> String {
            old.map { "its \(what) from \($0) to \(new) RPUs" } ?? "its \(what) to \(new) RPUs"
        }
        let baseChange = newBase.map { ("baseCapacity", $0, describe("base capacity", from: workgroup.baseCapacity, to: $0)) }
        let maxChange = newMax.map { ("maxCapacity", $0, describe("maximum capacity", from: workgroup.maxCapacity, to: $0)) }
        var ordered = [baseChange, maxChange].compactMap { $0 }
        if let newBase, newMax != nil, newBase > workgroup.maxCapacity ?? Int.max { ordered.reverse() }
        for (key, value, words) in ordered {
            changes.append(words)
            requests.append("UpdateWorkgroup " + json([("workgroupName", .text(name)), (key, .number(value))]))
        }
        let steps = ordered.count > 1
            ? " AWS takes one change at a time, so the second is sent once the workgroup is available again after the first."
            : ""
        var interruption = "Changing the maximum usually doesn’t disturb running queries."
        if newBase != nil { interruption = "Changing the base capacity may cancel some running queries." }
        return RedshiftClusterReview(
            title: "Change the capacity of “\(name)”?", actionTitle: "Change Capacity",
            summary: "AWS sets " + (changes.isEmpty ? "nothing new" : changes.joined(separator: " and ")) + " for the workgroup “\(name)”. It’s being "
                + "changed for a few minutes after each change." + steps,
            interruption: interruption,
            cost: rpuHourSentence(region: region),
            service: serverless, region: region, request: requests.joined(separator: "\n"), confirmName: nil, isDisruptive: newBase != nil)
    }

    /// Taking a snapshot of a Serverless namespace, kept `retentionDays` (nil: until it's deleted).
    public static func serverlessSnapshot(of namespace: String, workgroup: String?, name: String, retentionDays: Int?, region: String)
        -> RedshiftClusterReview {
        var body: [(String, JSONItem)] = [("namespaceName", .text(namespace)), ("snapshotName", .text(name))]
        if let retentionDays { body.append(("retentionPeriod", .number(retentionDays))) }
        let serves = workgroup.map { " (the databases the workgroup “\($0)” serves)" } ?? ""
        return RedshiftClusterReview(
            title: "Create a snapshot of “\(namespace)”?", actionTitle: "Create Snapshot",
            summary: "AWS takes a snapshot of the namespace “\(namespace)”\(serves) named “\(name)”, \(kept(retentionDays)). It can be restored "
                + "to a namespace, or to a provisioned cluster.",
            interruption: "Nothing is interrupted: queries keep running while AWS takes it.",
            cost: "A snapshot is billed as backup storage for as long as it’s kept.",
            service: serverless, region: region, request: "CreateSnapshot " + json(body), confirmName: nil, isDisruptive: false)
    }

    /// What an RPU-hour is and how a workgroup is billed for them, without prices.
    public static func rpuHourSentence(region: String) -> String {
        "Redshift Serverless bills compute in RPU-hours, at a rate set for each region (see AWS’s pricing for \(region)): an hour at 32 RPUs is "
            + "32 RPU-hours. It’s billed by the second, at least a minute at a time, only while queries run. A higher base capacity gives each "
            + "query more to start with and costs more for each second queries run; the maximum caps how far it scales up, and so the most an "
            + "hour can cost."
    }

    // MARK: Words

    /// "2 ra3.xlplus nodes", "1 ra3.xlplus node".
    static func nodes(_ count: Int, _ nodeType: String) -> String {
        "\(count) \(nodeType) \(count == 1 ? "node" : "nodes")"
    }

    /// "4 nodes", "1 node".
    static func nodes(_ count: Int) -> String {
        "\(count) \(count == 1 ? "node" : "nodes")"
    }

    /// How many times `old` `new` is, in words: "twice", "half", "three quarters", "1.25 times".
    static func multiple(_ new: Int, of old: Int) -> String {
        guard old > 0 else { return "more than" }
        let ratio = Double(new) / Double(old)
        let words: [(Double, String)] = [(0.25, "a quarter of"), (0.5, "half"), (0.75, "three quarters of"), (1, "the same as"),
                                         (1.5, "one and a half times"), (2, "twice"), (3, "three times"), (4, "four times")]
        if let found = words.first(where: { abs($0.0 - ratio) < 0.0001 }) { return found.1 }
        let formatted = String(format: "%.2f", ratio).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return "about \(formatted) times"
    }

    /// "kept for 7 days", "kept until it’s deleted".
    static func kept(_ days: Int?) -> String {
        guard let days else { return "kept until it’s deleted" }
        return days == 1 ? "kept for 1 day" : "kept for \(days.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))) days"
    }

    /// The changes waiting for a reboot, in a sentence; nil when there are none.
    static func pendingSentence(_ pending: RedshiftAWSCluster.PendingChanges) -> String? {
        var parts: [String] = []
        if let nodeType = pending.nodeType { parts.append("node type \(nodeType)") }
        if let count = pending.numberOfNodes { parts.append(nodes(count)) }
        if let version = pending.version { parts.append("version \(version)") }
        if let track = pending.maintenanceTrack { parts.append("the \(track) maintenance track") }
        if let identifier = pending.identifier { parts.append("the new identifier “\(identifier)”") }
        return parts.isEmpty ? nil : "Waiting now: " + parts.joined(separator: ", ") + "."
    }

    // MARK: Requests

    /// A Query API request as a form: the action, then each parameter, a line each.
    static func query(_ action: String, _ parameters: [(String, String)]) -> String {
        (["Action=" + action] + parameters.map { $0.0 + "=" + $0.1 }).joined(separator: "\n")
    }

    enum JSONItem {
        case text(String)
        case number(Int)
    }

    /// A JSON body with its members in order: `{"workgroupName":"pugshop","baseCapacity":32}`.
    static func json(_ members: [(String, JSONItem)]) -> String {
        func quoted(_ text: String) -> String {
            var escaped = ""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": escaped += "\\\""
                case "\\": escaped += "\\\\"
                case "\n": escaped += "\\n"
                default:
                    if scalar.value < 0x20 { escaped += String(format: "\\u%04x", scalar.value) } else { escaped.unicodeScalars.append(scalar) }
                }
            }
            return "\"" + escaped + "\""
        }
        let items = members.map { key, value -> String in
            switch value {
            case .text(let text): quoted(key) + ":" + quoted(text)
            case .number(let number): quoted(key) + ":" + String(number)
            }
        }
        return "{" + items.joined(separator: ",") + "}"
    }
}
