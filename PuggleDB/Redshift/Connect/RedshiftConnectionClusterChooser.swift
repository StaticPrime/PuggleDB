import AppKit
import PuggleDBKit
import SwiftUI

/// A provisioned cluster or a Serverless workgroup chosen with Choose Cluster…, which fills in the editor
/// (`RedshiftConnectionDraft.adopt(_:)`).
enum RedshiftConnectionClusterChoice: Equatable {
    case cluster(RedshiftAWSCluster)
    case workgroup(RedshiftAWSWorkgroup)

    /// The cluster's identifier or the workgroup's name.
    var name: String {
        switch self {
        case .cluster(let cluster): cluster.identifier
        case .workgroup(let workgroup): workgroup.name
        }
    }

    /// The endpoint's host, where it takes connections; nil while AWS gives none (it's still being made).
    var address: String? {
        let address = switch self {
        case .cluster(let cluster): cluster.address
        case .workgroup(let workgroup): workgroup.address
        }
        return address.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The endpoint's port, when AWS gives one.
    var port: Int? {
        switch self {
        case .cluster(let cluster): cluster.port
        case .workgroup(let workgroup): workgroup.port
        }
    }

    /// Its status, as AWS words it: "available", "paused", "AVAILABLE"…
    var status: String {
        switch self {
        case .cluster(let cluster): cluster.status
        case .workgroup(let workgroup): workgroup.status
        }
    }
}

/// Choose Cluster…: the provisioned clusters and Serverless workgroups in the connection's AWS Region, as AWS lists them
/// for its AWS keys (`RedshiftAWSClient.directory()`, asked only now, when the person asks), the keys and the Region found
/// as an IAM sign-in finds them (`RedshiftAWSSettings.client(in:)`): each cluster with its status, node type, endpoint and
/// database, each workgroup with its namespace, status and endpoint. One with an endpoint fills in the editor; a paused
/// or unavailable one is listed with its state, and what that means for connecting is said when it's chosen.
@Observable
final class RedshiftConnectionClusterChooserModel {
    /// Lists the clusters and workgroups with the AWS settings, secrets and AWS folder a sign-in has: AWS's, unless a
    /// self-test gives its own.
    typealias Loader = @Sendable (RedshiftSignInContext) async throws -> RedshiftAWSDirectory

    enum State: Equatable {
        case loading
        case loaded
        /// Why nothing could be listed, in a sentence.
        case failed(String)
    }

    private(set) var state: State = .loading
    /// What AWS listed: nothing until it answers.
    private(set) var directory: RedshiftAWSDirectory
    /// The cluster chosen in its list (its identifier). Choosing one chooses no workgroup.
    var selectedClusterID: String? {
        didSet { if selectedClusterID != nil, selectedWorkgroupName != nil { selectedWorkgroupName = nil } }
    }
    /// The workgroup chosen in its list (its name). Choosing one chooses no cluster.
    var selectedWorkgroupName: String? {
        didSet { if selectedWorkgroupName != nil, selectedClusterID != nil { selectedClusterID = nil } }
    }
    @ObservationIgnored private let context: RedshiftSignInContext
    @ObservationIgnored private let refusal: String?
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var task: Task<Void, Never>?

    /// A chooser for the settings and secrets in `context`, listing through `loader`; with a `refusal` (no AWS keys, no
    /// Region), it says that and asks AWS nothing.
    init(context: RedshiftSignInContext, refusal: String? = nil, loader: Loader? = nil) {
        self.context = context
        self.refusal = refusal
        self.loader = loader ?? Self.awsLoader
        directory = RedshiftAWSDirectory(region: context.profile.effectiveRegion)
    }

    /// AWS's lists, asked with the keys and in the Region the connection's AWS settings give.
    static let awsLoader: Loader = { context in
        guard let aws = context.profile.aws else { throw DatabaseError.configuration(message: noKeys) }
        return try await aws.client(in: context).directory()
    }

    /// The sentence for settings without AWS keys.
    nonisolated static let noKeys = "Choose where the AWS keys come from on the AWS tab: Choose Cluster… lists the clusters and workgroups those keys may see."

    /// Lists the region's clusters and workgroups (again).
    func load() {
        task?.cancel()
        if let refusal {
            state = .failed(refusal)
            return
        }
        state = .loading
        let loader = loader, context = context
        task = Task {
            do {
                let found = try await loader(context)
                guard !Task.isCancelled else { return }
                directory = found
                if found.listedNothing {
                    state = .failed(found.problem ?? "AWS listed neither the clusters nor the workgroups.")
                    return
                }
                state = .loaded
                selectCurrentOrFirst()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(OpenConnection.message(error))
            }
        }
    }

    /// Stops listing: the sheet is closing.
    func stop() {
        task?.cancel()
        task = nil
    }

    /// The Region the lists are of, as the sheet names it.
    var regionTitle: String {
        directory.region.isEmpty ? "the connection’s AWS Region" : AWSRegion.named(directory.region).title
    }

    /// The cluster or workgroup chosen in the lists.
    var selection: RedshiftConnectionClusterChoice? {
        if let id = selectedClusterID, let cluster = directory.clusters.first(where: { $0.identifier == id }) { return .cluster(cluster) }
        if let name = selectedWorkgroupName, let workgroup = directory.workgroups.first(where: { $0.name == name }) { return .workgroup(workgroup) }
        return nil
    }

    /// What the button fills in the editor with: the one chosen, once AWS gives it an endpoint.
    var choice: RedshiftConnectionClusterChoice? {
        selection.flatMap { $0.address == nil ? nil : $0 }
    }

    /// What to know of the one chosen before using it: that it has no endpoint yet, or why it may take no connections now
    /// (a paused cluster, one being resized, a workgroup being changed), in AWS's words; nil when it's available.
    var selectionNote: String? {
        guard let selection else { return nil }
        if selection.address == nil {
            let what = if case .cluster = selection { "the cluster" } else { "the workgroup" }
            return "AWS gives \(what) “\(selection.name)” no endpoint yet (its status is “\(selection.status)”). Refresh once it’s available."
        }
        switch selection {
        case .cluster(let cluster): return cluster.unavailableSentence
        case .workgroup(let workgroup): return workgroup.unavailableSentence
        }
    }

    /// The button's title for the one chosen.
    var useTitle: String {
        if case .workgroup = selection { "Use This Workgroup" } else { "Use This Cluster" }
    }

    /// Chooses the cluster or workgroup the settings are for when AWS listed it, else the first of the settings'
    /// deployment, else the first listed: what Return then uses.
    private func selectCurrentOrFirst() {
        if let id = selectedClusterID, directory.clusters.contains(where: { $0.identifier == id }) { return }
        if let name = selectedWorkgroupName, directory.workgroups.contains(where: { $0.name == name }) { return }
        let profile = context.profile
        let host = profile.host.lowercased()
        func isHost(_ address: String?) -> Bool { !host.isEmpty && address?.lowercased() == host }
        if let cluster = directory.clusters.first(where: { isHost($0.address) || $0.identifier == profile.effectiveClusterIdentifier }) {
            selectedClusterID = cluster.identifier
        } else if let workgroup = directory.workgroups.first(where: { isHost($0.address) || $0.name == profile.effectiveWorkgroupName }) {
            selectedWorkgroupName = workgroup.name
        } else if profile.deployment == .serverless, let first = directory.workgroups.first {
            selectedWorkgroupName = first.name
        } else if let first = directory.clusters.first {
            selectedClusterID = first.identifier
        } else {
            selectedWorkgroupName = directory.workgroups.first?.name
        }
    }

    /// A cluster's nodes: "ra3.xlplus × 2", "dc2.large".
    static func nodes(of cluster: RedshiftAWSCluster) -> String {
        cluster.numberOfNodes > 1 ? "\(cluster.nodeType) × \(cluster.numberOfNodes)" : cluster.nodeType
    }

    /// An endpoint as the lists show it: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5439", or "None yet".
    static func endpoint(_ address: String?, port: Int?) -> String {
        guard let address, !address.isEmpty else { return "None yet" }
        return HostAddress(host: address, port: port ?? RedshiftProfile.defaultPort).displayString
    }
}

extension RedshiftConnectionClusterChooserModel: Identifiable {
    /// One chooser at a time: the sheet shows while there's one.
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

/// The Choose Cluster… sheet: the clusters and the workgroups in two lists, what couldn't be listed and why, and Use This
/// Cluster (or Workgroup).
struct RedshiftConnectionClusterChooserView: View {
    @Bindable var model: RedshiftConnectionClusterChooserModel
    /// Called with the cluster or workgroup chosen, or nil when cancelled.
    let finish: (RedshiftConnectionClusterChoice?) -> Void

    private typealias Model = RedshiftConnectionClusterChooserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a Cluster or Workgroup").font(.db(15, .bold))
            Text("The Amazon Redshift clusters and Serverless workgroups in \(model.regionTitle), as AWS lists them for the connection’s AWS keys. "
                 + "Choose one to fill in its endpoint.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            content
            HStack {
                if case .loaded = model.state {
                    Button("Refresh") { model.load() }
                        .help("Ask AWS for the region’s clusters and workgroups again")
                }
                Spacer()
                Button("Cancel") {
                    model.stop()
                    finish(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button(model.useTitle) {
                    guard let choice = model.choice else { return }
                    model.stop()
                    finish(choice)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.choice == nil)
            }
        }
        .padding(20)
        .frame(width: 760)
        .fitsSheetHeightLimit()
        .onAppear { if case .loading = model.state { model.load() } }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Asking AWS for the region’s clusters and workgroups…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12.5)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { model.load() }
            }
            .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
        case .loaded where model.directory.clusters.isEmpty && model.directory.workgroups.isEmpty && model.directory.problem == nil:
            Text("There are no Amazon Redshift clusters or Serverless workgroups in \(model.regionTitle) that these keys may see. Check the AWS Region on the "
                 + "Connection tab, or the AWS keys on the AWS tab.")
                .font(.db(12.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 240, alignment: .topLeading)
        case .loaded:
            lists
        }
    }

    private var lists: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Provisioned clusters").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
            if model.directory.clusters.isEmpty {
                Text(model.directory.clustersFailure == nil ? "None in this Region." : "Not listed.")
                    .font(.db(12)).foregroundStyle(Theme.textTertiary)
            } else {
                clusterTable
            }
            Text("Serverless workgroups").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary).padding(.top, 4)
            if model.directory.workgroups.isEmpty {
                Text(model.directory.workgroupsFailure == nil ? "None in this Region." : "Not listed.")
                    .font(.db(12)).foregroundStyle(Theme.textTertiary)
            } else {
                workgroupTable
            }
            if let problem = model.directory.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12)).foregroundStyle(Theme.warning).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let note = model.selectionNote {
                Text(note).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var clusterTable: some View {
        Table(model.directory.clusters, selection: $model.selectedClusterID) {
            TableColumn("Cluster") { cluster in Text(cluster.identifier).font(.code(12)).help(cluster.identifier) }
                .width(min: 110, ideal: 150)
            TableColumn("Status") { cluster in
                Text(cluster.status).foregroundStyle(cluster.isAvailable ? Theme.textPrimary : Theme.warning)
                    .help(cluster.availability.map { "AWS says the cluster is \($0.lowercased()) for queries." } ?? cluster.status)
            }
            .width(min: 70, ideal: 90)
            TableColumn("Node Type") { cluster in Text(Model.nodes(of: cluster)) }
                .width(min: 90, ideal: 110)
            TableColumn("Endpoint") { cluster in
                let endpoint = Model.endpoint(cluster.address, port: cluster.port)
                Text(endpoint).font(.code(11.5)).foregroundStyle(cluster.address == nil ? Theme.textTertiary : Theme.textPrimary).help(endpoint)
            }
            .width(min: 200, ideal: 300)
            TableColumn("Database") { cluster in Text(cluster.databaseName ?? "").font(.code(12)) }
                .width(min: 60, ideal: 80)
        }
        .frame(height: 128)
    }

    private var workgroupTable: some View {
        Table(model.directory.workgroups, selection: $model.selectedWorkgroupName) {
            TableColumn("Workgroup") { workgroup in Text(workgroup.name).font(.code(12)).help(workgroup.name) }
                .width(min: 110, ideal: 150)
            TableColumn("Namespace") { workgroup in Text(workgroup.namespaceName).font(.code(12)).help(workgroup.namespaceName) }
                .width(min: 90, ideal: 130)
            TableColumn("Status") { workgroup in
                Text(workgroup.status).foregroundStyle(workgroup.isAvailable ? Theme.textPrimary : Theme.warning)
            }
            .width(min: 70, ideal: 90)
            TableColumn("Endpoint") { workgroup in
                let endpoint = Model.endpoint(workgroup.address, port: workgroup.port)
                Text(endpoint).font(.code(11.5)).foregroundStyle(workgroup.address == nil ? Theme.textTertiary : Theme.textPrimary).help(endpoint)
            }
            .width(min: 200, ideal: 320)
        }
        .frame(height: 104)
    }
}
