import AppKit
import PuggleDBKit
import SwiftUI

/// Choose Cluster…: the Aurora MySQL clusters in the connection's region, as AWS lists them for the connection's keys
/// (`AuroraClusterDirectory`, called only now, when the person asks), with each one's status, version, capacity and
/// whether it takes IAM sign-ins; then one of the chosen cluster's endpoints (its writer, its readers, a custom endpoint,
/// an instance's own), which fills in the editor (`MySQLConnectionDraft.adopt(cluster:endpoint:)`).
@Observable
final class AuroraClusterChooserModel {
    /// Lists a region's clusters with a set of AWS keys: AWS's, unless a self-test gives its own.
    typealias Loader = @Sendable (_ region: String, _ credentials: AWSCredentials) async throws -> [AuroraCluster]

    enum State: Equatable {
        case loading
        case loaded
        /// Why the clusters couldn't be listed, in a sentence.
        case failed(String)
    }

    /// The region asked about.
    let region: AWSRegion
    private(set) var state: State = .loading
    /// The region's Aurora MySQL clusters, in identifier order.
    private(set) var clusters: [AuroraCluster] = []
    /// The cluster chosen in the list (its identifier).
    var selectedClusterID: String? {
        didSet {
            guard selectedClusterID != oldValue else { return }
            endpoint = .writer
        }
    }
    /// The chosen cluster's endpoint the connection goes to.
    var endpoint: AuroraEndpointChoice = .writer
    @ObservationIgnored private let credentials: Result<AWSCredentials, any Error>
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var task: Task<Void, Never>?

    /// A chooser for the region, with the keys the editor's settings give (or why they can't be had), listing through
    /// `loader`.
    init(region: String, credentials: Result<AWSCredentials, any Error>, loader: Loader? = nil) {
        self.region = AWSRegion.named(region)
        self.credentials = credentials
        self.loader = loader ?? { region, credentials in try await AuroraClusterDirectory().clusters(region: region, credentials: credentials) }
    }

    /// Lists the region's clusters (again).
    func load() {
        task?.cancel()
        state = .loading
        let credentials: AWSCredentials
        switch self.credentials {
        case .success(let keys): credentials = keys
        case .failure(let error):
            state = .failed(OpenConnection.message(error))
            return
        }
        let loader = loader
        let region = region.code
        task = Task {
            do {
                let found = try await loader(region, credentials)
                guard !Task.isCancelled else { return }
                clusters = found.sorted { $0.identifier.localizedStandardCompare($1.identifier) == .orderedAscending }
                state = .loaded
                if selectedClusterID == nil || !clusters.contains(where: { $0.identifier == selectedClusterID }) { selectedClusterID = clusters.first?.identifier }
            } catch is CancellationError {
                return
            } catch {
                state = .failed(OpenConnection.message(error))
            }
        }
    }

    /// Stops listing: the sheet is closing.
    func stop() {
        task?.cancel()
        task = nil
    }

    /// The cluster chosen in the list.
    var selectedCluster: AuroraCluster? { clusters.first { $0.identifier == selectedClusterID } }

    /// One of a cluster's endpoints, as the chooser lists it.
    struct EndpointRow: Identifiable, Hashable {
        let choice: AuroraEndpointChoice
        let title: String
        let address: String
        /// What it reaches, in a few words.
        let detail: String
        var id: String { title }
    }

    /// A cluster's endpoints: the writer (cluster) endpoint, the reader endpoint, its custom endpoints and each
    /// instance's own.
    static func endpoints(of cluster: AuroraCluster) -> [EndpointRow] {
        var rows = [EndpointRow(choice: .writer, title: "Writer (cluster endpoint)", address: cluster.endpoint,
                                detail: "Always reaches the writer, whichever instance it is after a failover.")]
        if let reader = cluster.readerEndpoint {
            rows.append(EndpointRow(choice: .reader, title: "Reader endpoint", address: reader,
                                    detail: "Spreads connections over the readers, or reaches the writer when there are none."))
        }
        for custom in cluster.customEndpoints {
            let reaches = custom.isReaderOnly ? "Reaches only the readers it lists." : "Reaches the instances it lists."
            rows.append(EndpointRow(choice: .custom(name: custom.name), title: "Custom endpoint " + custom.name, address: custom.address,
                                    detail: custom.status == "available" ? reaches : reaches + " It’s \(custom.status) now."))
        }
        for instance in cluster.instances {
            guard let address = instance.endpoint else { continue }
            let isWriter = cluster.members.first { $0.instanceID == instance.id }?.isWriter == true
            var detail = isWriter ? "The writer now; a failover can make it a reader." : "A reader now; a failover can make it the writer."
            if instance.status != "available" { detail += " It’s \(instance.status)." }
            rows.append(EndpointRow(choice: .instance(id: instance.id), title: "Instance " + instance.id, address: address, detail: detail))
        }
        return rows
    }

    /// A cluster's capacity in a few words: "0–2 ACU; pauses after 5 minutes", "db.r7g.large".
    static func capacity(of cluster: AuroraCluster) -> String {
        if let serverless = cluster.serverless {
            func units(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1))) }
            var text = "\(units(serverless.minCapacity))–\(units(serverless.maxCapacity)) ACU"
            if serverless.pausesWhenIdle {
                let minutes = (serverless.secondsUntilAutoPause ?? 300) / 60
                text += "; pauses after \(minutes) minute\(minutes == 1 ? "" : "s")"
            }
            return text
        }
        let classes = Set(cluster.instances.map(\.instanceClass)).sorted()
        return classes.isEmpty ? "Provisioned" : classes.joined(separator: ", ")
    }

    /// A cluster's version: "Aurora MySQL 3.10.2", or its engine version when it names no Aurora version.
    static func version(of cluster: AuroraCluster) -> String {
        cluster.auroraVersion.map { "Aurora MySQL " + $0 } ?? cluster.engineVersion
    }
}

/// The Choose Cluster… sheet: the clusters in a table, the chosen one's endpoints to pick from, and Use This Endpoint.
struct AuroraClusterChooserView: View {
    @Bindable var model: AuroraClusterChooserModel
    /// Called with the cluster and endpoint chosen, or nil when cancelled.
    let finish: ((cluster: AuroraCluster, endpoint: AuroraEndpointChoice)?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose an Aurora Cluster").font(.db(15, .bold))
            Text("The Aurora MySQL clusters in \(model.region.title), as AWS lists them for the connection’s keys. Choose one, then the endpoint to connect to.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            content
            HStack {
                if case .loaded = model.state {
                    Button("Refresh") { model.load() }
                        .help("Ask AWS for the region’s clusters again")
                }
                Spacer()
                Button("Cancel") {
                    model.stop()
                    finish(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button("Use This Endpoint") {
                    guard let cluster = model.selectedCluster else { return }
                    model.stop()
                    finish((cluster, model.endpoint))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.selectedCluster == nil)
            }
        }
        .padding(20)
        .frame(width: 720)
        .fitsSheetHeightLimit()
        .onAppear { if case .loading = model.state { model.load() } }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Asking AWS for the region’s clusters…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 200)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12.5)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { model.load() }
            }
            .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        case .loaded where model.clusters.isEmpty:
            Text("There are no Aurora MySQL clusters in \(model.region.title). Check the region on the Cluster tab, and that the keys may list clusters (rds:DescribeDBClusters).")
                .font(.db(12.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        case .loaded:
            clusterTable
            if let cluster = model.selectedCluster { endpointPicker(cluster).scrollsWhenShort() }
        }
    }

    private var clusterTable: some View {
        Table(model.clusters, selection: $model.selectedClusterID) {
            TableColumn("Cluster") { cluster in Text(cluster.identifier).font(.code(12)).help(cluster.identifier) }
                .width(min: 120, ideal: 160)
            TableColumn("Status") { cluster in
                Text(cluster.status).foregroundStyle(cluster.status == "available" ? Theme.textPrimary : Theme.warning)
            }
            .width(70)
            TableColumn("Aurora Version") { cluster in
                Text(cluster.auroraVersion ?? cluster.engineVersion).help(cluster.engineVersion)
            }
            .width(96)
            TableColumn("Capacity") { cluster in
                let capacity = AuroraClusterChooserModel.capacity(of: cluster)
                Text(capacity).help(capacity)
            }
            .width(min: 180, ideal: 236)
            TableColumn("IAM") { cluster in
                Text(cluster.iamAuthenticationEnabled ? "On" : "Off").foregroundStyle(cluster.iamAuthenticationEnabled ? Theme.success : Theme.textSecondary)
                    .help(cluster.iamAuthenticationEnabled ? "The cluster takes IAM sign-ins." : "The cluster doesn’t take IAM sign-ins.")
            }
            .width(44)
        }
        .frame(height: 170)
    }

    private func endpointPicker(_ cluster: AuroraCluster) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Connect to").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
            Picker("Connect to", selection: $model.endpoint) {
                ForEach(AuroraClusterChooserModel.endpoints(of: cluster)) { row in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.title).font(.db(12.5))
                        Text(row.address).font(.code(11)).foregroundStyle(Theme.textSecondary)
                        Text(row.detail).font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                    .padding(.vertical, 2)
                    .tag(row.choice)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if !cluster.iamAuthenticationEnabled {
                Text("This cluster doesn’t take IAM sign-ins: sign in with a password or AWS Secrets Manager, or turn IAM database authentication on for the cluster.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
