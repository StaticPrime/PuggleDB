import AppKit
import PuggleDBKit
import SwiftUI

/// The Cluster or Workgroup tab's content (`RedshiftClusterModel`): the changes in the header; what's under way and
/// what the last change did; then what AWS says, section by section, each saying which call it comes from. Without
/// AWS access it says how to add it.
struct RedshiftClusterView: View {
    @Bindable var model: RedshiftClusterModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: model.tabTitle) {
                headerButtons
            }
            Divider()
            if let follow = model.follow {
                followBar(follow)
                Divider()
            }
            if let note = model.note {
                noteBar(note)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content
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
    }

    // MARK: The header

    @ViewBuilder private var headerButtons: some View {
        if model.isServerless {
            actionButton(.changeCapacity, symbol: "slider.horizontal.3", help: "Change the workgroup’s base and maximum capacity")
            actionButton(RedshiftWorkgroupAction.createSnapshot, symbol: "camera", help: "Take a snapshot of the workgroup’s namespace")
        } else {
            if model.cluster?.isPaused == true || model.cluster?.status.lowercased() == "pausing" {
                actionButton(.resume, symbol: "play.circle", help: "Resume the cluster: AWS bills its compute again")
            } else {
                actionButton(.pause, symbol: "pause.circle", help: "Pause the cluster: its sessions end, and AWS bills only its storage")
            }
            actionButton(.resize, symbol: "arrow.up.left.and.arrow.down.right", help: "Change the cluster’s node type or number of nodes")
            actionButton(.reboot, symbol: "arrow.counterclockwise.circle", help: "Restart the cluster: its sessions end")
            actionButton(RedshiftClusterAction.createSnapshot, symbol: "camera", help: "Take a manual snapshot of the cluster")
        }
        BarDivider()
        BarButton(symbol: "arrow.clockwise", help: "Ask AWS again (Refresh)") { model.refresh() }
    }

    private func actionButton(_ action: RedshiftClusterAction, symbol: String, help: String) -> some View {
        let refusal = model.refusal(of: action)
        return BarButton(title: action.title, symbol: symbol, help: refusal ?? help, isDisabled: refusal != nil) {
            Task { await model.perform(action) }
        }
    }

    private func actionButton(_ action: RedshiftWorkgroupAction, symbol: String, help: String) -> some View {
        let refusal = model.refusal(of: action)
        return BarButton(title: action.title, symbol: symbol, help: refusal ?? help, isDisabled: refusal != nil) {
            Task { await model.perform(action) }
        }
    }

    // MARK: What's under way

    private func followBar(_ follow: RedshiftClusterFollow) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(follow.title).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("started \(RedshiftClusterText.duration(Int(context.date.timeIntervalSince(follow.started)))) ago" + awsSays)
                    .font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if case .resize = follow.change, model.refusal(of: .cancelResize) == nil {
                Button("Cancel Resize…") { Task { await model.perform(.cancelResize) } }.controlSize(.small)
            }
            Text("PuggleDB asks AWS now and then until it’s done.").font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.accent.opacity(0.08))
    }

    /// "; AWS says “pausing”".
    private var awsSays: String {
        if let cluster = model.cluster { return "; AWS says “\(cluster.status)”" }
        if let workgroup = model.workgroup { return "; AWS says “\(workgroup.status)”" }
        return ""
    }

    private func noteBar(_ note: RedshiftClusterModel.Note) -> some View {
        HStack(spacing: 8) {
            Image(systemName: note.isFailure ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(note.isFailure ? Theme.danger : Theme.success)
                .accessibilityHidden(true)
            Text(note.text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if note.isKeys {
                Button("Edit AWS Settings…") { model.editAWSSettings() }.controlSize(.small)
            }
            if !note.isFailure, model.connection.session == nil, model.cluster?.isAvailable == true || model.workgroup?.isAvailable == true {
                Button("Connect Again") { model.connectAgain() }.controlSize(.small)
            }
            IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9) { model.dismissNote() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((note.isFailure ? Theme.danger : Theme.success).opacity(0.08))
    }

    // MARK: What AWS says

    @ViewBuilder private var content: some View {
        if let noAccess = model.noAccess {
            RedshiftClusterSection(title: "No AWS Access", symbol: "key", source: "The \(model.kindWord)’s status and tools come from AWS, asked with the connection’s AWS keys.") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(noAccess).fixedSize(horizontal: false, vertical: true)
                    Button("Add AWS Access…") { model.editAWSSettings() }
                        .help("Open “\(model.connection.name)”’s settings on the AWS tab")
                }
            }
        } else if let cluster = model.cluster {
            clusterSections(cluster)
        } else if let workgroup = model.workgroup {
            workgroupSections(workgroup)
        } else if let problem = model.problem {
            problemSection(problem)
        } else {
            RedshiftClusterSection(title: model.tabTitle, symbol: model.tabSymbol, source: "Asked with the connection’s AWS keys.") {
                RedshiftClusterLoading(text: model.isServerless ? "Asking Redshift Serverless about the workgroup…" : "Asking Amazon Redshift about the cluster…")
            }
        }
    }

    private func problemSection(_ problem: RedshiftClusterModel.Note) -> some View {
        RedshiftClusterSection(title: model.tabTitle, symbol: model.tabSymbol, source: "AWS couldn’t describe the \(model.kindWord).") {
            VStack(alignment: .leading, spacing: 8) {
                RedshiftClusterProblem(text: problem.text)
                HStack {
                    if problem.isKeys {
                        Button("Edit AWS Settings…") { model.editAWSSettings() }
                    }
                    Button("Try Again") { model.refresh() }
                }
            }
        }
    }

    /// "From Amazon Redshift (DescribeClusters), read at 04:12:09."
    private func source(_ service: String, _ calls: String) -> String {
        "From \(service) (\(calls))" + (model.readAt.map { ", read at \(RedshiftClusterText.clock($0))" } ?? "") + "."
    }

    // MARK: A cluster

    @ViewBuilder private func clusterSections(_ cluster: RedshiftAWSCluster) -> some View {
        if let problem = model.problem {
            RedshiftClusterProblem(text: problem.text)
        }
        clusterStatusSection(cluster)
        if cluster.isResizing || model.resizeProgress != nil {
            resizeSection(cluster)
        }
        maintenanceSection(cluster)
        snapshotsSection
    }

    private func clusterStatusSection(_ cluster: RedshiftAWSCluster) -> some View {
        let status = RedshiftClusterStatus(cluster)
        return RedshiftClusterSection(title: "Cluster", symbol: "server.rack", source: source("Amazon Redshift", "DescribeClusters")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                RedshiftClusterFact(label: "Status") {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            RedshiftClusterDot(tone: status.tone)
                            Text(status.headline).font(.db(12, .semibold))
                            Text("AWS says “\(status.awsStatus)”").font(.db(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        }
                        if let explanation = status.explanation {
                            Text(explanation).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                RedshiftClusterFact(label: "Identifier") { Text(cluster.identifier).font(.code(12, .semibold)).textSelection(.enabled) }
                RedshiftClusterFact(label: "Nodes") {
                    Text(RedshiftClusterText.nodes(cluster.numberOfNodes, cluster.nodeType)
                         + (cluster.storageCapacityMB.map { ", \(RedshiftClusterText.megabytes(Double($0))) of storage" } ?? ""))
                }
                if let address = cluster.address {
                    RedshiftClusterFact(label: "Endpoint") { RedshiftClusterCopyable(text: address + (cluster.port.map { ":\($0)" } ?? "")) }
                }
                if let domain = cluster.customDomainName {
                    RedshiftClusterFact(label: "Custom domain") { RedshiftClusterCopyable(text: domain) }
                }
                if let database = cluster.databaseName {
                    RedshiftClusterFact(label: "Database") {
                        Text(database + (cluster.adminUser.map { ", admin user \($0)" } ?? "")).textSelection(.enabled)
                    }
                }
                if let version = cluster.version {
                    RedshiftClusterFact(label: "Version") {
                        Text(version + (cluster.revision.map { ", revision \($0)" } ?? "")
                             + (cluster.maintenanceTrack.map { ", on the \($0) track" } ?? ""))
                    }
                }
                RedshiftClusterFact(label: "Network") { Text(networkText(cluster)).fixedSize(horizontal: false, vertical: true) }
                if let created = cluster.createdAt {
                    RedshiftClusterFact(label: "Created") { Text(RedshiftClusterText.time(created)) }
                }
            }
        }
    }

    private func networkText(_ cluster: RedshiftAWSCluster) -> String {
        var parts: [String] = []
        if let zone = cluster.availabilityZone { parts.append(cluster.isMultiAZ == true ? "\(zone), Multi-AZ" : zone) }
        parts.append(cluster.isPubliclyAccessible ? "publicly accessible" : "reached only from its VPC")
        if cluster.hasEnhancedVPCRouting { parts.append("enhanced VPC routing") }
        parts.append(cluster.isEncrypted ? "encrypted" : "not encrypted")
        return parts.joined(separator: "; ")
    }

    private func maintenanceSection(_ cluster: RedshiftAWSCluster) -> some View {
        RedshiftClusterSection(title: "Maintenance", symbol: "wrench.and.screwdriver", source: source("Amazon Redshift", "DescribeClusters")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                RedshiftClusterFact(label: "Window") {
                    VStack(alignment: .leading, spacing: 2) {
                        if let text = cluster.maintenanceWindow, let window = RedshiftMaintenanceWindow(text) {
                            Text(window.utcDescription)
                            let local = window.description(in: .current)
                            if local != window.utcDescription {
                                Text(local + " here").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            }
                        } else {
                            Text(cluster.maintenanceWindow ?? "AWS didn’t say").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                if let next = cluster.nextMaintenance {
                    RedshiftClusterFact(label: "Next") { Text(RedshiftClusterText.time(next)) }
                }
                ForEach(cluster.deferredMaintenance, id: \.identifier) { deferred in
                    RedshiftClusterFact(label: "Deferred") {
                        Text("From \(RedshiftClusterText.time(deferred.start)) to \(RedshiftClusterText.time(deferred.end))")
                    }
                }
                RedshiftClusterFact(label: "Waiting") {
                    let waiting = pendingLines(cluster)
                    if waiting.isEmpty {
                        Text("Nothing is waiting for maintenance or a reboot.").foregroundStyle(Theme.textSecondary)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(waiting, id: \.self) { line in Text(line) }
                        }
                    }
                }
                if let automated = cluster.automatedSnapshotRetentionDays {
                    RedshiftClusterFact(label: "Backups") {
                        Text(automated == 0 ? "Automated snapshots are off." : "Automated snapshots are kept \(automated == 1 ? "a day" : "\(automated) days").")
                    }
                }
            }
        }
    }

    /// The changes waiting for the next maintenance window or a reboot, a line each.
    private func pendingLines(_ cluster: RedshiftAWSCluster) -> [String] {
        let pending = cluster.pending
        var lines: [String] = []
        if let nodeType = pending.nodeType { lines.append("Node type: \(nodeType)") }
        if let count = pending.numberOfNodes { lines.append("Nodes: \(count)") }
        if let type = pending.clusterType { lines.append("Cluster type: \(type)") }
        if let version = pending.version { lines.append("Version: \(version)") }
        if let track = pending.maintenanceTrack { lines.append("Maintenance track: \(track)") }
        if let identifier = pending.identifier { lines.append("New identifier: \(identifier)") }
        lines += cluster.pendingActions.map { "Pending: \($0)" }
        return lines
    }

    private func resizeSection(_ cluster: RedshiftAWSCluster) -> some View {
        RedshiftClusterSection(title: "Resize", symbol: "arrow.up.left.and.arrow.down.right", source: source("Amazon Redshift", "DescribeResize")) {
            VStack(alignment: .leading, spacing: 8) {
                if let progress = model.resizeProgress {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                        RedshiftClusterFact(label: "Status") {
                            Text(resizeStatus(progress)).textSelection(.enabled)
                        }
                        if let type = progress.targetNodeType, let count = progress.targetNumberOfNodes {
                            RedshiftClusterFact(label: "To") { Text(RedshiftClusterText.nodes(count, type)) }
                        }
                        if let fraction = resizeFraction(progress) {
                            RedshiftClusterFact(label: "Progress") {
                                VStack(alignment: .leading, spacing: 3) {
                                    ProgressView(value: fraction).frame(width: 260)
                                    Text(resizeDetail(progress)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                        if !progress.tablesDone.isEmpty || !progress.tablesInProgress.isEmpty || !progress.tablesWaiting.isEmpty {
                            RedshiftClusterFact(label: "Tables") {
                                Text("\(progress.tablesDone.count) copied, \(progress.tablesInProgress.count) being copied, \(progress.tablesWaiting.count) waiting")
                            }
                        }
                        if let message = progress.message, !message.isEmpty {
                            RedshiftClusterFact(label: "AWS says") { Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                } else {
                    Text("AWS says “\(cluster.status)”. Refresh to read the resize’s progress.").foregroundStyle(Theme.textSecondary)
                }
                if cluster.isResizing {
                    let refusal = model.refusal(of: .cancelResize)
                    Button("Cancel Resize…") { Task { await model.perform(.cancelResize) } }
                        .disabled(refusal != nil)
                        .help(refusal ?? "Ask AWS to stop the resize and put the cluster back as it was")
                }
            }
        }
    }

    private func resizeStatus(_ progress: RedshiftAWSResizeProgress) -> String {
        let kind = progress.type.map { $0 == "ClassicResize" ? "A classic resize" : $0 == "ElasticResize" ? "An elastic resize" : $0 } ?? "The resize"
        let words: String
        switch progress.status.uppercased() {
        case "IN_PROGRESS": words = "is under way"
        case "SUCCEEDED": words = "is done"
        case "FAILED": words = "didn’t finish"
        case "CANCELLING": words = "is being cancelled"
        default: words = "is “\(progress.status)”"
        }
        return "\(kind) \(words) (AWS says “\(progress.status)”)."
    }

    private func resizeFraction(_ progress: RedshiftAWSResizeProgress) -> Double? {
        if let percent = progress.percentDone { return min(1, max(0, percent / 100)) }
        if let done = progress.progressMB, let total = progress.totalMB, total > 0 { return min(1, max(0, Double(done) / Double(total))) }
        return nil
    }

    private func resizeDetail(_ progress: RedshiftAWSResizeProgress) -> String {
        var parts: [String] = []
        if let done = progress.progressMB, let total = progress.totalMB {
            parts.append("\(RedshiftClusterText.megabytes(Double(done))) of \(RedshiftClusterText.megabytes(Double(total))) copied")
        }
        if let rate = progress.megabytesPerSecond { parts.append("at \(rate.formatted(.number.precision(.fractionLength(0...1)))) MB/s") }
        if let elapsed = progress.elapsedSeconds { parts.append("\(RedshiftClusterText.duration(elapsed)) so far") }
        if let left = progress.estimatedSecondsLeft, progress.isInProgress { parts.append("about \(RedshiftClusterText.duration(left)) left") }
        return parts.joined(separator: ", ")
    }

    // MARK: A workgroup

    @ViewBuilder private func workgroupSections(_ workgroup: RedshiftAWSWorkgroup) -> some View {
        if let problem = model.problem {
            RedshiftClusterProblem(text: problem.text)
        }
        workgroupStatusSection(workgroup)
        capacitySection(workgroup)
        if let namespace = model.namespace {
            namespaceSection(namespace)
        }
        if !workgroup.configParameters.isEmpty {
            settingsSection(workgroup)
        }
        snapshotsSection
    }

    private func workgroupStatusSection(_ workgroup: RedshiftAWSWorkgroup) -> some View {
        let status = RedshiftWorkgroupStatus(workgroup)
        return RedshiftClusterSection(title: "Workgroup", symbol: "cloud", source: source("Redshift Serverless", "GetWorkgroup and GetNamespace")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                RedshiftClusterFact(label: "Status") {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            RedshiftClusterDot(tone: status.tone)
                            Text(status.headline).font(.db(12, .semibold))
                            Text("AWS says “\(status.awsStatus)”").font(.db(11.5)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        }
                        if let explanation = status.explanation {
                            Text(explanation).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let namespace = model.namespace {
                    RedshiftClusterFact(label: "Namespace") {
                        HStack(spacing: 6) {
                            RedshiftClusterDot(tone: namespace.isAvailable ? .ready : .changing)
                            Text(namespace.name).font(.code(12)).textSelection(.enabled)
                            Text("AWS says “\(namespace.status)”").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                RedshiftClusterFact(label: "Name") { Text(workgroup.name).font(.code(12, .semibold)).textSelection(.enabled) }
                if let address = workgroup.address {
                    RedshiftClusterFact(label: "Endpoint") { RedshiftClusterCopyable(text: address + (workgroup.port.map { ":\($0)" } ?? "")) }
                }
                if let domain = workgroup.customDomainName {
                    RedshiftClusterFact(label: "Custom domain") { RedshiftClusterCopyable(text: domain) }
                }
                if let version = workgroup.version {
                    RedshiftClusterFact(label: "Version") {
                        Text(version + (workgroup.patchVersion.map { ", patch \($0)" } ?? "") + (workgroup.track.map { ", on the \($0) track" } ?? "")
                             + (workgroup.pendingTrack.map { " (moving to \($0))" } ?? ""))
                    }
                }
                RedshiftClusterFact(label: "Network") {
                    Text((workgroup.isPubliclyAccessible ? "publicly accessible" : "reached only from its VPC")
                         + (workgroup.hasEnhancedVPCRouting ? "; enhanced VPC routing" : ""))
                }
                if let created = workgroup.createdAt {
                    RedshiftClusterFact(label: "Created") { Text(RedshiftClusterText.time(created)) }
                }
            }
        }
    }

    private func capacitySection(_ workgroup: RedshiftAWSWorkgroup) -> some View {
        RedshiftClusterSection(title: "Capacity", symbol: "gauge.with.dots.needle.33percent", source: source("Redshift Serverless", "GetWorkgroup")) {
            VStack(alignment: .leading, spacing: 9) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                    RedshiftClusterFact(label: "Base") {
                        Text(workgroup.baseCapacity.map { "\($0) RPUs" } ?? "AWS didn’t say")
                    }
                    RedshiftClusterFact(label: "Maximum") {
                        Text(workgroup.maxCapacity.map { "\($0.formatted()) RPUs" } ?? "None set: it scales as far as AWS allows")
                    }
                    if let level = workgroup.pricePerformanceLevel {
                        RedshiftClusterFact(label: "Price-performance target") {
                            Text("Level \(level) of 100: AWS scales the workgroup itself, \(level <= 25 ? "favoring cost" : level >= 75 ? "favoring speed" : "balancing cost and speed")")
                        }
                    }
                }
                Text(RedshiftClusterReview.rpuHourSentence(region: model.region))
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                let refusal = model.refusal(of: RedshiftWorkgroupAction.changeCapacity)
                Button(RedshiftWorkgroupAction.changeCapacity.title) { Task { await model.perform(.changeCapacity) } }
                    .disabled(refusal != nil)
                    .help(refusal ?? "Change the workgroup’s base and maximum capacity")
            }
        }
    }

    private func namespaceSection(_ namespace: RedshiftAWSNamespace) -> some View {
        RedshiftClusterSection(title: "Namespace", symbol: "shippingbox", source: source("Redshift Serverless", "GetNamespace")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                RedshiftClusterFact(label: "Name") { Text(namespace.name).font(.code(12)).textSelection(.enabled) }
                if let id = namespace.namespaceID {
                    RedshiftClusterFact(label: "ID") { Text(id).font(.code(11.5)).textSelection(.enabled) }
                }
                if let database = namespace.databaseName {
                    RedshiftClusterFact(label: "Database") {
                        Text(database + (namespace.adminUser.map { ", admin user \($0)" } ?? "")
                             + (namespace.adminPasswordSecretARN != nil ? ", its password kept in AWS Secrets Manager" : ""))
                    }
                }
                if !namespace.iamRoleARNs.isEmpty {
                    RedshiftClusterFact(label: "IAM roles") {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(namespace.iamRoleARNs, id: \.self) { role in
                                Text(role + (role == namespace.defaultIAMRoleARN ? " (default)" : "")).font(.code(11.5)).textSelection(.enabled)
                            }
                        }
                    }
                }
                if !namespace.logExports.isEmpty {
                    RedshiftClusterFact(label: "Logs exported") { Text(namespace.logExports.joined(separator: ", ")) }
                }
                if let key = namespace.kmsKeyID {
                    RedshiftClusterFact(label: "KMS key") { Text(key).font(.code(11.5)).textSelection(.enabled) }
                }
                if let created = namespace.createdAt {
                    RedshiftClusterFact(label: "Created") { Text(RedshiftClusterText.time(created)) }
                }
            }
        }
    }

    private func settingsSection(_ workgroup: RedshiftAWSWorkgroup) -> some View {
        RedshiftClusterSection(title: "Settings", symbol: "slider.horizontal.3", source: source("Redshift Serverless", "GetWorkgroup’s configParameters")) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(workgroup.configParameters.sorted { $0.key < $1.key }, id: \.key) { parameter in
                    GridRow {
                        Text(parameter.key).font(.code(11.5)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
                        Text(parameter.value).font(.code(11.5)).textSelection(.enabled).lineLimit(parameter.key == "wlm_json_configuration" ? 6 : 2)
                            .help(parameter.value)
                    }
                }
            }
        }
    }

    // MARK: Snapshots

    private var snapshotsSection: some View {
        RedshiftClusterSection(title: "Snapshots", symbol: "camera", source: snapshotsSource) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if model.snapshotsShown {
                        if !model.isServerless {
                            Picker("Snapshots", selection: $model.snapshotKind) {
                                ForEach(RedshiftClusterModel.SnapshotKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 240)
                        }
                        if model.isReadingSnapshots { ProgressView().controlSize(.small) }
                    } else {
                        Button("Show Snapshots") { model.showSnapshots() }
                            .help("Ask AWS for the \(model.isServerless ? "namespace" : "cluster")’s snapshots")
                    }
                    Spacer()
                    snapshotButton
                }
                if let problem = model.snapshotsProblem {
                    RedshiftClusterProblem(text: problem.text)
                }
                if model.snapshotsShown {
                    if model.isServerless {
                        serverlessSnapshotList
                    } else {
                        clusterSnapshotList
                    }
                }
            }
        }
    }

    private var snapshotsSource: String {
        let call = model.isServerless ? "Redshift Serverless (ListSnapshots)" : "Amazon Redshift (DescribeClusterSnapshots)"
        guard model.snapshotsShown else { return "Read from \(call) when you ask for them." }
        return "From \(call)" + (model.snapshotsReadAt.map { ", read at \(RedshiftClusterText.clock($0))" } ?? "") + ", newest first."
    }

    @ViewBuilder private var snapshotButton: some View {
        if model.isServerless {
            let refusal = model.refusal(of: RedshiftWorkgroupAction.createSnapshot)
            Button(RedshiftWorkgroupAction.createSnapshot.title) { Task { await model.perform(RedshiftWorkgroupAction.createSnapshot) } }
                .disabled(refusal != nil)
                .help(refusal ?? "Take a snapshot of the namespace")
        } else {
            let refusal = model.refusal(of: RedshiftClusterAction.createSnapshot)
            Button(RedshiftClusterAction.createSnapshot.title) { Task { await model.perform(RedshiftClusterAction.createSnapshot) } }
                .disabled(refusal != nil)
                .help(refusal ?? "Take a manual snapshot of the cluster")
        }
    }

    @ViewBuilder private var clusterSnapshotList: some View {
        let snapshots = model.shownClusterSnapshots
        if snapshots.isEmpty {
            Text(model.isReadingSnapshots ? "Reading…" : "AWS lists no \(model.snapshotKind == .all ? "" : model.snapshotKind.rawValue.lowercased() + " ")snapshots of it.")
                .foregroundStyle(Theme.textSecondary)
        } else {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                RedshiftSnapshotHeader(titles: ["Name", "Type", "Status", "Created", "Size", "Kept"])
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(snapshots) { snapshot in
                    GridRow {
                        Text(snapshot.identifier).font(.code(11.5)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        Text(snapshot.isManual ? "Manual" : "Automated").foregroundStyle(Theme.textSecondary)
                        RedshiftSnapshotStatus(status: snapshot.status)
                        Text(RedshiftClusterText.time(snapshot.createdAt)).foregroundStyle(Theme.textSecondary)
                        Text(RedshiftClusterText.megabytes(snapshot.totalSizeMB)).monospacedDigit()
                        Text(snapshot.isManual ? RedshiftClusterText.retention(snapshot.retentionDays, remaining: snapshot.remainingDays)
                             : (model.cluster?.automatedSnapshotRetentionDays.map { $0 == 1 ? "1 day" : "\($0) days" } ?? "—"))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .font(.db(12))
                }
            }
        }
    }

    @ViewBuilder private var serverlessSnapshotList: some View {
        if model.serverlessSnapshots.isEmpty {
            Text(model.isReadingSnapshots ? "Reading…" : "AWS lists no snapshots of the namespace.").foregroundStyle(Theme.textSecondary)
        } else {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
                RedshiftSnapshotHeader(titles: ["Name", "Status", "Created", "Size", "Kept"])
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(model.serverlessSnapshots) { snapshot in
                    GridRow {
                        Text(snapshot.name).font(.code(11.5)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        RedshiftSnapshotStatus(status: snapshot.status)
                        Text(RedshiftClusterText.time(snapshot.createdAt)).foregroundStyle(Theme.textSecondary)
                        Text(RedshiftClusterText.megabytes(snapshot.totalSizeMB)).monospacedDigit()
                        Text(RedshiftClusterText.retention(snapshot.retentionDays, remaining: snapshot.remainingDays)).foregroundStyle(Theme.textSecondary)
                    }
                    .font(.db(12))
                }
            }
        }
    }

    // MARK: The status bar

    private var statusBar: some View {
        RelationalStatusBar {
            if model.isReading { ProgressView().controlSize(.small) }
            Text(statusLine)
            Spacer()
            if !model.region.isEmpty { Text(model.region) }
        }
    }

    private var statusLine: String {
        if model.noAccess != nil { return "No AWS access" }
        if model.isReading { return "Asking AWS…" }
        guard let readAt = model.readAt else { return model.problem == nil ? "" : "AWS couldn’t describe the \(model.kindWord)" }
        return "Read from AWS at \(RedshiftClusterText.clock(readAt)); Refresh asks again"
    }
}

// MARK: Parts

/// A section of the tab: its title, where its details come from, and the details on a card.
private struct RedshiftClusterSection<Content: View>: View {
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
private struct RedshiftClusterFact<Value: View>: View {
    let label: String
    @ViewBuilder var value: () -> Value

    var body: some View {
        GridRow {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
            value().font(.db(12))
        }
    }
}

/// The status dot: green when ready, orange while it changes, grey when paused, red when in trouble.
private struct RedshiftClusterDot: View {
    let tone: RedshiftClusterStatus.Tone

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
    }

    private var color: Color {
        switch tone {
        case .ready: Theme.success
        case .changing: Theme.warning
        case .stopped: Theme.textTertiary
        case .trouble: Theme.danger
        }
    }
}

/// Text in code type with a Copy button.
private struct RedshiftClusterCopyable: View {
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
private struct RedshiftClusterProblem: View {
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
private struct RedshiftClusterLoading: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary)
        }
    }
}

/// A snapshot list's column titles.
private struct RedshiftSnapshotHeader: View {
    let titles: [String]

    var body: some View {
        GridRow {
            ForEach(titles, id: \.self) { title in
                Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// A snapshot's status, with a dot: green when it's taken, orange while it's being made.
private struct RedshiftSnapshotStatus: View {
    let status: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(status.isEmpty ? "—" : status.prefix(1).uppercased() + status.dropFirst().lowercased())
        }
    }

    private var color: Color {
        switch status.lowercased() {
        case "available": Theme.success
        case "creating", "copying": Theme.warning
        case "failed", "deleted", "cancelled": Theme.danger
        default: Theme.textTertiary
        }
    }
}
