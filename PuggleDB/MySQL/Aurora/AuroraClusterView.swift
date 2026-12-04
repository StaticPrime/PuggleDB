import AppKit
import PuggleDBKit
import SwiftUI

/// The Aurora cluster view's tab (`AuroraClusterModel`): the actions in the header; then what the server says (this
/// connection's instance, and the topology with each instance's lag and CPU), and what Amazon RDS says (the cluster,
/// its endpoints with Copy buttons, its instances), each section saying where its details come from; and in the
/// status bar, when each was read.
struct AuroraClusterView: View {
    @Bindable var model: AuroraClusterModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: MySQLToolKind.auroraCluster.title) {
                BarButton(title: "Fail Over…", symbol: "arrow.triangle.swap",
                          help: model.actionUnavailableReason ?? "Hand the writer’s role to a reader (Connection ▸ Fail Over…)",
                          isDisabled: model.actionUnavailableReason != nil || model.failoverTargets.isEmpty) {
                    model.window?.failOverAuroraCluster(nil)
                }
                BarButton(title: "Reboot Instance…", symbol: "arrow.counterclockwise.circle",
                          help: model.actionUnavailableReason ?? "Reboot one of the cluster’s instances (Connection ▸ Reboot Instance…)",
                          isDisabled: model.actionUnavailableReason != nil || model.rebootTargets.isEmpty) {
                    model.window?.rebootAuroraInstance(nil)
                }
                BarButton(symbol: "arrow.clockwise", help: "Read the cluster again, from the server and from Amazon RDS") { model.refresh() }
            }
            Divider()
            if let note = model.actionNote {
                actionBar(note)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionSection
                    topologySection
                    awsSections
                }
                .padding(16)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            statusBar
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    // MARK: Actions

    private func actionBar(_ note: String) -> some View {
        HStack(spacing: 8) {
            if model.action != nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: model.actionFailed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .foregroundStyle(model.actionFailed ? Theme.danger : Theme.success)
                    .accessibilityHidden(true)
            }
            Text(note).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if model.actionProblemIsKeys {
                Button("Edit AWS Keys…") { model.editAWSKeys(problem: note) }.controlSize(.small)
            }
            if model.action == nil {
                IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9) { model.dismissActionNote() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((model.action != nil ? Theme.accent : model.actionFailed ? Theme.danger : Theme.success).opacity(0.08))
    }

    // MARK: From the server

    private var connectionSection: some View {
        AuroraSection(title: "This Connection", symbol: "point.3.filled.connected.trianglepath.dotted",
                      source: "From the server: @@aurora_server_id, @@innodb_read_only and @@aurora_version, read every 5 seconds while this view is shown.") {
            if let instance = model.instance {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                    AuroraFactRow(label: "Instance") {
                        HStack(spacing: 6) {
                            Text(instance.serverID).font(.code(12, .semibold)).textSelection(.enabled)
                            AuroraRoleBadge(isWriter: instance.isWriter)
                        }
                    }
                    AuroraFactRow(label: "Version") {
                        Text("Aurora MySQL \(instance.auroraVersion)" + (model.connection.mySQLServerInfo.map { " (MySQL \($0.version))" } ?? ""))
                    }
                    if let profile = model.connection.mySQLProfile {
                        AuroraFactRow(label: "Endpoint") {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.host).font(.code(12)).textSelection(.enabled)
                                Text(endpointKind(profile)).font(.db(11)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                    if let user = model.connection.mySQLServerInfo?.currentUser, !user.isEmpty {
                        AuroraFactRow(label: "Signed in as") { Text(user).font(.code(12)).textSelection(.enabled) }
                    }
                }
            } else if let problem = model.sqlProblem {
                AuroraProblem(text: problem)
            } else {
                AuroraLoading(text: "Asking the server which instance it is…")
            }
        }
    }

    private func endpointKind(_ profile: MySQLProfile) -> String {
        switch profile.aws?.endpoint ?? .manual {
        case .writer:
            return "The writer endpoint: it always reaches the writer, and after a failover PuggleDB reconnects to the new one."
        case .reader:
            return "The reader endpoint: it reaches one of the readers, or the writer when there are none."
        case .custom(let name):
            return "The custom endpoint \(name): it reaches one of the instances it lists."
        case .instance(let id):
            return "\(id)’s own endpoint: it always reaches that instance, writer or reader."
        case .manual:
            return model.connection.auroraExpectsWriter
                ? "Typed in, and it’s the writer endpoint: after a failover PuggleDB reconnects to the new writer."
                : "Typed in: the instance it names answers, writer or reader."
        }
    }

    private var topologySection: some View {
        AuroraSection(title: "Topology", symbol: "square.stack.3d.up",
                      source: "From the server: information_schema.replica_host_status, where each instance reports its role, replica lag and CPU.") {
            if let topology = model.instance?.topology, !topology.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        ForEach(["Instance", "Role", "Replica Lag", "CPU", "Last Update"], id: \.self) { title in
                            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(topology) { replica in
                        GridRow {
                            HStack(spacing: 5) {
                                Text(replica.serverID).font(.code(12)).textSelection(.enabled)
                                if replica.serverID == model.instance?.serverID {
                                    Text("this connection").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                                }
                            }
                            AuroraRoleBadge(isWriter: replica.isWriter)
                            Text(replica.isWriter ? "—" : AuroraText.lag(replica.replicaLagMs)).monospacedDigit()
                            Text(AuroraText.cpu(replica.cpuPercent)).monospacedDigit()
                            TimelineView(.periodic(from: .now, by: 5)) { context in
                                Text(AuroraText.ago(replica.lastUpdate, now: context.date)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                        .font(.db(12))
                    }
                }
            } else if model.instance != nil {
                Text("The server didn’t list the cluster’s instances (its account may not read information_schema.replica_host_status).")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else if let problem = model.sqlProblem {
                AuroraProblem(text: problem)
            } else {
                AuroraLoading(text: "Reading the topology…")
            }
        }
    }

    // MARK: From Amazon RDS

    @ViewBuilder private var awsSections: some View {
        if let missing = model.missingKeys {
            AuroraSection(title: "From Amazon RDS", symbol: "cloud",
                          source: "Amazon RDS describes the cluster’s status, capacity, endpoints and instances, asked with the connection’s AWS keys.") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Without AWS keys, this view shows only what the server says about itself, and Fail Over… and Reboot Instance… are off. "
                         + missing)
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    if model.isMySQLConnection {
                        // A MySQL connection can't hold AWS keys: it becomes an Aurora connection first.
                        Button(AuroraConnectionSettings.makeAuroraTitle) { model.makeAuroraConnection() }
                            .help("Make “\(model.connection.name)” an Amazon Aurora MySQL connection, with AWS settings in its host’s region, and open its settings at the AWS keys")
                    } else {
                        Button("Add AWS Keys…") { model.editAWSKeys(problem: nil) }
                    }
                }
            }
        } else if let problem = model.awsProblem {
            AuroraSection(title: "From Amazon RDS", symbol: "cloud", source: "Amazon RDS couldn’t describe the cluster.") {
                VStack(alignment: .leading, spacing: 8) {
                    AuroraProblem(text: problem)
                    HStack {
                        if model.awsProblemIsKeys {
                            Button("Edit AWS Keys…") { model.editAWSKeys(problem: problem) }
                        }
                        Button("Try Again") { model.readAWS() }
                    }
                }
            }
        } else if let cluster = model.cluster {
            clusterSection(cluster)
            endpointsSection(cluster)
            instancesSection(cluster)
        } else {
            AuroraSection(title: "From Amazon RDS", symbol: "cloud", source: "Asked with the connection’s AWS keys.") {
                AuroraLoading(text: "Reading the cluster from Amazon RDS…")
            }
        }
    }

    private func readAt(_ action: String) -> String {
        "From Amazon RDS (\(action))" + (model.awsReadAt.map { ", read at \(AuroraText.time($0))" } ?? "") + "."
    }

    private func clusterSection(_ cluster: AuroraCluster) -> some View {
        AuroraSection(title: "Cluster", symbol: "server.rack", source: readAt("DescribeDBClusters")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                AuroraFactRow(label: "Identifier") { Text(cluster.identifier).font(.code(12, .semibold)).textSelection(.enabled) }
                AuroraFactRow(label: "Status") { AuroraStatusText(status: cluster.status) }
                AuroraFactRow(label: "Engine") {
                    Text(AuroraClusterChooserModel.version(of: cluster) + " (" + cluster.engineVersion + ")").textSelection(.enabled)
                }
                AuroraFactRow(label: "Capacity") {
                    Text(cluster.serverless == nil ? AuroraClusterChooserModel.capacity(of: cluster)
                         : "Serverless, " + AuroraClusterChooserModel.capacity(of: cluster) + (cluster.serverless?.pausesWhenIdle == true ? " without connections" : ""))
                }
                AuroraFactRow(label: "IAM sign-in") {
                    HStack(spacing: 8) {
                        Text(cluster.iamAuthenticationEnabled ? "On: database users made for IAM sign in with a token" : "Off: turn on IAM database authentication in Amazon RDS to use it")
                            .foregroundStyle(cluster.iamAuthenticationEnabled ? Theme.textPrimary : Theme.textSecondary)
                        Button("Set Up IAM Sign-In…") { model.window?.setUpAuroraIAMSignIn(nil) }
                            .controlSize(.small)
                    }
                }
                AuroraFactRow(label: "Master user") {
                    Text(cluster.masterUsername + (cluster.masterUserSecretARN != nil ? ", its password kept by Amazon RDS in AWS Secrets Manager" : ""))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func endpointsSection(_ cluster: AuroraCluster) -> some View {
        AuroraSection(title: "Endpoints", symbol: "network", source: readAt("DescribeDBClusters and DescribeDBClusterEndpoints")) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(AuroraClusterChooserModel.endpoints(of: cluster)) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).font(.db(12, .medium))
                            Text(row.address).font(.code(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                .lineLimit(1).truncationMode(.middle)
                            Text(row.detail).font(.db(11)).foregroundStyle(Theme.textTertiary)
                        }
                        Spacer(minLength: 8)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.address, forType: .string)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .controlSize(.small)
                        .help("Copy \(row.address)")
                        .accessibilityLabel("Copy the address of the \(row.title)")
                    }
                }
            }
        }
    }

    private func instancesSection(_ cluster: AuroraCluster) -> some View {
        AuroraSection(title: "Instances", symbol: "cpu", source: readAt("DescribeDBInstances")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    ForEach(["Instance", "Role", "Class", "Zone", "Status", "Promotion Tier"], id: \.self) { title in
                        Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(rows(of: cluster), id: \.id) { row in
                    GridRow {
                        Text(row.id).font(.code(12)).textSelection(.enabled)
                        AuroraRoleBadge(isWriter: row.isWriter)
                        Text(row.instance.map { $0.isServerless ? "Serverless" : $0.instanceClass } ?? "—")
                        Text(row.instance?.availabilityZone ?? "—").foregroundStyle(Theme.textSecondary)
                        AuroraStatusText(status: row.instance?.status ?? "")
                        Text(row.tier.map(String.init) ?? "—").monospacedDigit()
                    }
                    .font(.db(12))
                }
            }
        }
    }

    private func rows(of cluster: AuroraCluster) -> [(id: String, isWriter: Bool, tier: Int?, instance: AuroraInstance?)] {
        let members = cluster.members.map { member in
            (id: member.instanceID, isWriter: member.isWriter, tier: Optional(member.promotionTier), instance: cluster.instances.first { $0.id == member.instanceID })
        }
        let others = cluster.instances.filter { instance in !cluster.members.contains { $0.instanceID == instance.id } }
            .map { (id: $0.id, isWriter: false, tier: Int?.none, instance: Optional($0)) }
        return members + others
    }

    // MARK: Status bar

    private var statusBar: some View {
        RelationalStatusBar {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(serverLine(now: context.date))
            }
            Spacer()
            Text(awsLine)
        }
    }

    private func serverLine(now: Date) -> String {
        if model.isReadingSQL && model.instance == nil { return "Reading the server…" }
        guard let read = model.instance?.readAt else { return "Not read from the server yet." }
        return "Server read \(AuroraText.ago(read, now: now)); again every 5 seconds while shown, which keeps a serverless instance awake."
    }

    private var awsLine: String {
        if model.missingKeys != nil { return "Amazon RDS: no AWS keys" }
        if model.isReadingAWS { return "Reading Amazon RDS…" }
        return model.awsReadAt.map { "Amazon RDS read at \(AuroraText.time($0))" } ?? ""
    }
}

// MARK: Parts

/// A section of the cluster view: its title, where its details come from, and the details on a card.
private struct AuroraSection<Content: View>: View {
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
private struct AuroraFactRow<Value: View>: View {
    let label: String
    @ViewBuilder var value: () -> Value

    var body: some View {
        GridRow {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
            value().font(.db(12))
        }
    }
}

/// Writer or Reader, in a capsule.
struct AuroraRoleBadge: View {
    let isWriter: Bool

    var body: some View {
        RelationalBadge(text: isWriter ? "Writer" : "Reader", color: isWriter ? Theme.accentText : Theme.textSecondary,
                        symbol: isWriter ? "pencil" : "book")
    }
}

/// A status from Amazon RDS, with a dot: green when available, orange while it changes.
private struct AuroraStatusText: View {
    let status: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(AuroraText.status(status))
        }
    }

    private var color: Color {
        switch status {
        case "available": Theme.success
        case "": Theme.textTertiary
        case "failed", "inaccessible-encryption-credentials", "incompatible-parameters", "storage-full": Theme.danger
        default: Theme.warning
        }
    }
}

/// What went wrong, in red.
private struct AuroraProblem: View {
    let text: String

    var body: some View {
        Label {
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }
}

/// A spinner with what's being read.
private struct AuroraLoading: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary)
        }
    }
}
