import AppKit
import PuggleDBKit
import SwiftUI

/// The DAX Cluster tab of a DAX connection: the nodes the connection found (their roles, addresses and Availability
/// Zones), the cluster as DAX's management API describes it (status, node type, endpoint, encryption, network, the
/// parameter group's cache TTLs, the last two weeks of events, tags), with Add Nodes…, Remove Nodes… and Reboot Node…
/// in its header and the window's Connection ▸ DAX Cluster menu. It shows the connection's `DynamoDBDAXCluster`, which
/// the explorer's DAX Cluster row shows too.
@Observable
final class DynamoDBDAXClusterTab: DynamoDBTabModel {
    static let identity = "dax-cluster"

    let cluster: DynamoDBDAXCluster
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The change whose sheet is showing.
    var sheet: DynamoDBDAXChange?

    init(cluster: DynamoDBDAXCluster) {
        self.cluster = cluster
    }

    var connection: DynamoDBOpenConnection { cluster.connection }
    var tabTitle: String { "DAX Cluster" }
    var tabSymbol: String { "bolt.horizontal.circle" }

    func refresh() { cluster.load() }

    func close() {
        sheet = nil
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(DynamoDBDAXClusterView(tab: self))
    }

    /// Shows a change's sheet (to reboot `node`, when one is named); says why not when the change can't be made now.
    func begin(_ change: DynamoDBDAXChange.Kind, node: String? = nil) {
        cluster.loadIfNeeded()
        if let refusal = cluster.refusal(of: change) {
            cluster.note = (refusal, true)
            return
        }
        let made = DynamoDBDAXChange(kind: change, cluster: cluster)
        if let node { made.nodeToReboot = node }
        sheet = made
    }
}

/// The tab's content.
struct DynamoDBDAXClusterView: View {
    @Bindable var tab: DynamoDBDAXClusterTab

    private var cluster: DynamoDBDAXCluster { tab.cluster }

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: cluster.connection, item: (symbol: "bolt.horizontal.circle", name: cluster.name), tool: "DAX Cluster") {
                headerButtons
            }
            Divider()
            if let following = cluster.following {
                followBar(following)
                Divider()
            }
            if let note = cluster.note {
                noteBar(note)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    nodesSection
                    managementSections
                }
                .padding(16)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.surface)
        .onAppear { cluster.loadIfNeeded() }
        .sheet(item: $tab.sheet) { change in
            DynamoDBDAXChangeSheet(change: change) { tab.sheet = nil }
        }
    }

    // MARK: The header

    @ViewBuilder private var headerButtons: some View {
        changeButton(.addNodes, title: "Add Nodes…", symbol: "plus.circle", help: "Add read replicas: DAX spreads reads over every node")
        changeButton(.removeNodes, title: "Remove Nodes…", symbol: "minus.circle", help: "Remove nodes the cluster doesn’t need")
        changeButton(.reboot, title: "Reboot Node…", symbol: "arrow.counterclockwise.circle", help: "Restart a node: its cache starts empty")
        BarDivider()
        BarButton(symbol: "point.3.connected.trianglepath.dotted", help: "Find the cluster’s nodes again through its endpoint",
                  isDisabled: cluster.dataPlane == nil) {
            cluster.load(findingNodesAgain: true)
        }
        BarButton(symbol: "arrow.clockwise", help: "Ask the cluster and AWS again (Refresh)") { cluster.load() }
    }

    private func changeButton(_ change: DynamoDBDAXChange.Kind, title: String, symbol: String, help: String) -> some View {
        let refusal = cluster.refusal(of: change)
        return BarButton(title: title, symbol: symbol, help: refusal ?? help, isDisabled: refusal != nil) { tab.begin(change) }
    }

    private func followBar(_ words: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(words).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
            Text(cluster.managed?.status.map { "DAX says “\($0)”" } ?? "").font(.db(12)).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            Text("PuggleDB asks DAX now and then until it’s done.").font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.accent.opacity(0.08))
    }

    private func noteBar(_ note: (text: String, isFailure: Bool)) -> some View {
        HStack(spacing: 8) {
            Image(systemName: note.isFailure ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(note.isFailure ? Theme.danger : Theme.success)
                .accessibilityHidden(true)
            Text(note.text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9) { cluster.note = nil }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((note.isFailure ? Theme.danger : Theme.success).opacity(0.08))
    }

    // MARK: The nodes

    @ViewBuilder private var nodesSection: some View {
        let source = cluster.discovery.map { "Found through the cluster endpoint at \(DynamoDBDAXText.clock($0.listedAt)); requests go to these nodes." }
            ?? "Found through the cluster endpoint once the connection connects."
        DynamoDBDAXSection(title: "Nodes", symbol: "circle.grid.cross", source: source) {
            if let discovery = cluster.discovery {
                VStack(alignment: .leading, spacing: 10) {
                    if discovery.isSingleEndpoint {
                        Text("PuggleDB can’t reach the nodes one by one (through an SSH tunnel, a proxy, or from outside the cluster’s VPC), so every request goes to the cluster endpoint, which hands it to a node. Writes still reach the primary.")
                            .foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
                        GridRow {
                            ForEach(["Node", "Role", "Address", "Zone", "Status"], id: \.self) { title in
                                Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                        ForEach(discovery.nodes, id: \.self) { node in
                            let managed = cluster.managedNode(for: node)
                            GridRow {
                                Text(managed?.nodeID ?? node.hostname ?? node.address).font(.code(12)).textSelection(.enabled).lineLimit(1)
                                    .truncationMode(.middle)
                                Text(DynamoDBDAXCluster.role(node)).foregroundStyle(node.role == .leader ? Theme.textPrimary : Theme.textSecondary)
                                Text(node.place).font(.code(12)).textSelection(.enabled)
                                Text(node.availabilityZone ?? managed?.availabilityZone ?? "—")
                                DynamoDBDAXStatus(status: managed?.status)
                            }
                        }
                    }
                }
            } else if cluster.connection.session == nil {
                Text("Connect to find the cluster’s nodes.").foregroundStyle(Theme.textSecondary)
            } else if cluster.dataPlane == nil {
                Text("This connection doesn’t go through DAX.").foregroundStyle(Theme.textSecondary)
            } else {
                DynamoDBDAXLoading(text: "Finding the cluster’s nodes…")
            }
        }
    }

    // MARK: What DAX's management API says

    @ViewBuilder private var managementSections: some View {
        if let managed = cluster.managed {
            clusterSection(managed)
            settingsSection(managed)
            eventsSection
            if !cluster.tags.isEmpty || cluster.partProblems["Tags"] != nil { tagsSection }
        } else if let problem = cluster.managementProblem {
            DynamoDBDAXSection(title: "Cluster", symbol: "bolt.horizontal.circle", source: "DAX’s management API couldn’t describe the cluster.") {
                VStack(alignment: .leading, spacing: 8) {
                    DynamoDBDAXProblem(text: problem)
                    Button("Try Again") { cluster.load() }
                }
            }
        } else if cluster.connection.session != nil {
            DynamoDBDAXSection(title: "Cluster", symbol: "bolt.horizontal.circle", source: "Asked of DAX’s management API with the connection’s AWS keys.") {
                DynamoDBDAXLoading(text: "Asking DAX about the cluster…")
            }
        }
    }

    /// "From DAX’s management API (DescribeClusters), read at 04:12:09."
    private func source(_ calls: String) -> String {
        "From DAX’s management API (\(calls))" + (cluster.loadedAt.map { ", read at \(DynamoDBDAXText.clock($0))" } ?? "") + "."
    }

    private func clusterSection(_ managed: DAXClusterDescription) -> some View {
        DynamoDBDAXSection(title: "Cluster", symbol: "bolt.horizontal.circle", source: source("DescribeClusters, DescribeSubnetGroups")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                DynamoDBDAXFact(label: "Status") { DynamoDBDAXStatus(status: managed.status) }
                DynamoDBDAXFact(label: "Name") { Text(managed.name).font(.code(12, .semibold)).textSelection(.enabled) }
                if let text = managed.description, !text.isEmpty {
                    DynamoDBDAXFact(label: "Description") { Text(text).textSelection(.enabled) }
                }
                DynamoDBDAXFact(label: "Nodes") { Text(DynamoDBDAXText.nodes(managed)) }
                if let endpoint = managed.discoveryEndpoint {
                    DynamoDBDAXFact(label: "Endpoint") { DynamoDBDAXCopyable(text: endpoint.connectionText(usesTLS: managed.usesTLS)) }
                }
                DynamoDBDAXFact(label: "Encryption") { Text(DynamoDBDAXText.encryption(managed)) }
                if let subnet = cluster.subnetGroup ?? managed.subnetGroup.map({ DAXSubnetGroup(name: $0) }) {
                    DynamoDBDAXFact(label: "Network") { Text(DynamoDBDAXText.network(subnet, managed: managed)).textSelection(.enabled) }
                }
                if !managed.securityGroups.isEmpty {
                    DynamoDBDAXFact(label: "Security groups") {
                        Text(managed.securityGroups.map { $0.id + ($0.status.map { " (\($0))" } ?? "") }.joined(separator: ", ")).textSelection(.enabled)
                    }
                }
                if let role = managed.iamRoleARN {
                    DynamoDBDAXFact(label: "IAM role") { Text(role).font(.code(11.5)).textSelection(.enabled).lineLimit(1).truncationMode(.middle) }
                }
                if let window = managed.preferredMaintenanceWindow {
                    DynamoDBDAXFact(label: "Maintenance") { Text(window + " UTC") }
                }
                if let topic = managed.notificationTopicARN {
                    DynamoDBDAXFact(label: "Notifications") {
                        Text(topic + (managed.notificationTopicStatus.map { " (\($0))" } ?? "")).font(.code(11.5)).textSelection(.enabled).lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if !managed.nodeIDsToRemove.isEmpty {
                    DynamoDBDAXFact(label: "Being removed") { Text(managed.nodeIDsToRemove.joined(separator: ", ")).font(.code(12)) }
                }
                if !managed.nodeIDsToReboot.isEmpty {
                    DynamoDBDAXFact(label: "To reboot") {
                        Text(managed.nodeIDsToReboot.joined(separator: ", ") + ": a parameter change waits for them to restart").font(.db(12))
                    }
                }
                if let problem = cluster.partProblems["Subnet group"] {
                    DynamoDBDAXFact(label: "") { DynamoDBDAXProblem(text: problem) }
                }
            }
        }
    }

    private func settingsSection(_ managed: DAXClusterDescription) -> some View {
        let group = managed.parameterGroup ?? "default.dax1.0"
        let status = managed.parameterApplyStatus.map { " (\($0))" } ?? ""
        return DynamoDBDAXSection(title: "Cache Settings", symbol: "timer", source: source("DescribeParameters, parameter group \(group)\(status)")) {
            if let problem = cluster.partProblems["Settings"] {
                DynamoDBDAXProblem(text: problem)
            } else if cluster.parameters.isEmpty {
                Text("The parameter group has no settings PuggleDB could read.").foregroundStyle(Theme.textSecondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                    ForEach(cluster.parameters) { parameter in
                        DynamoDBDAXFact(label: DynamoDBDAXText.parameterTitle(parameter.name)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(DynamoDBDAXText.parameterValue(parameter)).textSelection(.enabled)
                                if let description = parameter.description, !description.isEmpty {
                                    Text(description).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var eventsSection: some View {
        DynamoDBDAXSection(title: "Events", symbol: "list.bullet.rectangle", source: source("DescribeEvents, the last 14 days")) {
            if let problem = cluster.partProblems["Events"] {
                DynamoDBDAXProblem(text: problem)
            } else if cluster.events.isEmpty {
                Text("Nothing happened to the cluster in the last 14 days.").foregroundStyle(Theme.textSecondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(Array(cluster.events.prefix(50).enumerated()), id: \.offset) { _, event in
                        GridRow {
                            Text(event.date.map(DynamoDBDAXText.dateTime) ?? "—").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            Text(event.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private var tagsSection: some View {
        DynamoDBDAXSection(title: "Tags", symbol: "tag", source: source("ListTags")) {
            if let problem = cluster.partProblems["Tags"] {
                DynamoDBDAXProblem(text: problem)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    ForEach(cluster.tags, id: \.self) { tag in
                        DynamoDBDAXFact(label: tag.key) { Text(tag.value).textSelection(.enabled) }
                    }
                }
            }
        }
    }
}

// MARK: Words

/// How the DAX area writes what it shows.
enum DynamoDBDAXText {
    static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    static func dateTime(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    /// "3 × dax.r5.large (3 active)".
    static func nodes(_ managed: DAXClusterDescription) -> String {
        let total = managed.totalNodes ?? managed.nodes.count
        var text = "\(total) × " + (managed.nodeType ?? "node")
        if let active = managed.activeNodes, active != total { text += " (\(active) active)" }
        return text
    }

    /// "In transit with TLS; at rest".
    static func encryption(_ managed: DAXClusterDescription) -> String {
        let transit = managed.endpointEncryption?.uppercased() == "TLS" ? "In transit with TLS" : "Not in transit"
        let rest = managed.encryptionAtRest?.uppercased() == "ENABLED" ? "at rest" : "not at rest"
        return transit + "; " + rest
    }

    /// "pugshop-subnets in vpc-0a1b2c (subnet-1 in us-west-2a, subnet-2 in us-west-2b); IPv4".
    static func network(_ group: DAXSubnetGroup, managed: DAXClusterDescription) -> String {
        var text = group.name
        if let vpc = group.vpcID { text += " in " + vpc }
        if !group.subnets.isEmpty {
            text += " (" + group.subnets.map { $0.id + ($0.availabilityZone.map { " in " + $0 } ?? "") }.joined(separator: ", ") + ")"
        }
        if let type = managed.networkType { text += "; " + (type.lowercased() == "dual_stack" ? "IPv4 and IPv6" : type.lowercased() == "ipv6" ? "IPv6" : "IPv4") }
        return text
    }

    /// A parameter's name as people read it: the TTLs named for what they do.
    static func parameterTitle(_ name: String) -> String {
        switch name {
        case DAXClusterParameter.itemTTL: "Item cache TTL"
        case DAXClusterParameter.queryTTL: "Query cache TTL"
        default: name
        }
    }

    /// A parameter's value: the TTLs as durations.
    static func parameterValue(_ parameter: DAXClusterParameter) -> String {
        switch parameter.name {
        case DAXClusterParameter.itemTTL, DAXClusterParameter.queryTTL:
            DAXClusterParameter.durationText(milliseconds: parameter.value) ?? "—"
        default:
            parameter.value ?? "—"
        }
    }
}

// MARK: Parts

/// A section of the tab: its title, where its details come from, and the details on a card.
struct DynamoDBDAXSection<Content: View>: View {
    let title: String
    let symbol: String
    let source: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(title).font(.db(13.5, .semibold)).foregroundStyle(Theme.textPrimary)
            }
            Text(source).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            content()
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.canvas))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
        }
    }
}

/// A label and its value, in a section's grid.
struct DynamoDBDAXFact<Value: View>: View {
    let label: String
    @ViewBuilder var value: () -> Value

    var body: some View {
        GridRow {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
            value().font(.db(12))
        }
    }
}

/// A status with a dot: green when available, orange while it changes, red when in trouble.
struct DynamoDBDAXStatus: View {
    let status: String?

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(status ?? "—")
        }
    }

    private var color: Color {
        switch status?.lowercased() ?? "" {
        case "available": Theme.success
        case "creating", "modifying", "rebooting", "rebooting dax cluster nodes", "adding", "removing": Theme.warning
        case "deleting", "deleted", "failed": Theme.danger
        default: Theme.textTertiary
        }
    }
}

/// Text in code type with a Copy button.
struct DynamoDBDAXCopyable: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.code(12)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy \(text)")
            .accessibilityLabel("Copy \(text)")
        }
    }
}

/// What went wrong, in red.
struct DynamoDBDAXProblem: View {
    let text: String

    var body: some View {
        Label {
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }
}

/// A spinner with what's being asked.
struct DynamoDBDAXLoading: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary)
        }
    }
}
