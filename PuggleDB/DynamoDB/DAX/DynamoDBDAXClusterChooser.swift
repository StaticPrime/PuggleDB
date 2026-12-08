import AppKit
import PuggleDBKit
import SwiftUI

/// Choose DAX Cluster…: the DAX clusters in a region, as DAX's management API lists them for the connection's keys
/// (DescribeClusters, every page), with each one's status, nodes, node type, encryption and endpoint. The cluster chosen
/// gives the connection its settings (`DAXClusterDescription.connectionSettings`: the endpoint as a `dax://` or `daxs://`
/// URL, TLS, and the cluster's name).
///
/// A DynamoDB window offers it on a connection (Connection ▸ DAX Cluster ▸ Choose DAX Cluster…, or Connect Through DAX…
/// on a connection to a region); a connection editor can present the view with a loader of its own (keys not yet saved,
/// listing through a client it makes).
@Observable
final class DynamoDBDAXClusterChooserModel: Identifiable {
    /// Lists the region's clusters.
    typealias Loader = @Sendable () async throws -> [DAXClusterDescription]

    enum State: Equatable {
        case loading
        case loaded
        /// Why the clusters couldn't be listed, in a sentence.
        case failed(String)
    }

    let id = UUID()
    /// The region asked about.
    let region: String
    private(set) var state: State = .loading
    /// The region's clusters, by name.
    private(set) var clusters: [DAXClusterDescription] = []
    /// The cluster chosen in the list, by name.
    var selectedName: String?
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var task: Task<Void, Never>?

    #if DEBUG
    /// The chooser showing now, for the self-test.
    static weak var shown: DynamoDBDAXClusterChooserModel?
    /// What the shown chooser does with a cluster, for the self-test.
    @ObservationIgnored var choose: ((DAXClusterDescription?) -> Void)?
    #endif

    /// A chooser for a region, starting on the cluster named `current` when it's listed.
    init(region: String, current: String? = nil, loader: @escaping Loader) {
        self.region = region
        self.loader = loader
        selectedName = current
    }

    /// A chooser listing through a connected session's client.
    convenience init(session: DynamoDBSession, current: String? = nil) {
        let client = session.client
        self.init(region: client.profile.effectiveRegion, current: current) { try await DAXManagement.clusters(client) }
    }

    /// Lists the region's clusters (again).
    func load() {
        task?.cancel()
        state = .loading
        let loader = loader
        task = Task {
            do {
                let found = try await loader()
                guard !Task.isCancelled else { return }
                clusters = found
                state = .loaded
                if selectedName == nil || !found.contains(where: { $0.name == selectedName }) { selectedName = found.first?.name }
            } catch is CancellationError {
                return
            } catch {
                state = .failed(DynamoDBDAXCluster.problem(error))
            }
        }
    }

    /// Stops listing: the sheet is closing.
    func stop() {
        task?.cancel()
        task = nil
    }

    var selectedCluster: DAXClusterDescription? { clusters.first { $0.name == selectedName } }

    /// Why the chosen cluster can't be used yet; nil when it can.
    var problem: String? {
        guard let cluster = selectedCluster else { return nil }
        if cluster.connectionSettings == nil { return "DAX is still making “\(cluster.name)”: it has no endpoint yet." }
        return nil
    }
}

/// The Choose DAX Cluster… sheet: the clusters in a table and Use This Cluster.
struct DynamoDBDAXClusterChooserView: View {
    @Bindable var model: DynamoDBDAXClusterChooserModel
    /// "Use This Cluster", or "Connect" for a new connection through it.
    var actionTitle = "Use This Cluster"
    /// Called with the cluster chosen, or nil when cancelled.
    let finish: (DAXClusterDescription?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a DAX Cluster").font(.db(15, .bold))
            Text("The DAX clusters in \(model.region), as DAX lists them for the connection’s AWS keys. Items read and written through the cluster are cached by it; tables, backups and the rest still go to DynamoDB.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            content
            if let problem = model.problem {
                Text(problem).font(.db(12)).foregroundStyle(Theme.warning)
            }
            HStack {
                if case .loaded = model.state {
                    Button("Refresh") { model.load() }.help("Ask DAX for the region’s clusters again")
                }
                Spacer()
                Button("Cancel") {
                    model.stop()
                    finish(nil)
                }
                .keyboardShortcut(.cancelAction)
                Button(actionTitle) {
                    guard let cluster = model.selectedCluster else { return }
                    model.stop()
                    finish(cluster)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.selectedCluster == nil || model.problem != nil)
            }
        }
        .padding(20)
        .frame(width: 720)
        .onAppear { if case .loading = model.state { model.load() } }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Asking DAX for the region’s clusters…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12.5)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { model.load() }
            }
            .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
        case .loaded where model.clusters.isEmpty:
            Text("There are no DAX clusters in \(model.region). Check the connection’s region, and that its keys may list clusters (dax:DescribeClusters).")
                .font(.db(12.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
        case .loaded:
            Table(model.clusters, selection: $model.selectedName) {
                TableColumn("Cluster") { cluster in Text(cluster.name).font(.code(12)).help(cluster.description ?? cluster.name) }
                    .width(min: 120, ideal: 160)
                TableColumn("Status") { cluster in DynamoDBDAXStatus(status: cluster.status) }
                    .width(90)
                TableColumn("Nodes") { cluster in Text(DynamoDBDAXText.nodes(cluster)) }
                    .width(min: 120, ideal: 150)
                TableColumn("TLS") { cluster in
                    Text(cluster.usesTLS ? "On" : "Off").foregroundStyle(cluster.usesTLS ? Theme.success : Theme.textSecondary)
                        .help(cluster.usesTLS ? "Clients connect with TLS (daxs://)." : "Clients connect without TLS (dax://).")
                }
                .width(36)
                TableColumn("Endpoint") { cluster in
                    let text = cluster.discoveryEndpoint.map { $0.connectionText(usesTLS: cluster.usesTLS) } ?? "—"
                    Text(text).font(.code(11.5)).help(text)
                }
                .width(min: 200, ideal: 280)
            }
            .frame(height: 200)
        }
    }
}
