import Foundation

/// Opens a DAX connection's data plane: the cluster's nodes, found through its endpoint, serving the ten item
/// operations.
enum DAXDataPlaneFactory {
    /// How long opening one connection to a node may take.
    static let connectTimeout: Duration = .seconds(10)

    /// The data plane for a DAX connection: opens the SSH tunnel when the profile uses one, then finds the cluster's
    /// nodes through its endpoint. Throws `DatabaseError.configuration` for settings that can't work, `DynamoDBError`
    /// when the cluster endpoint can't be reached or refuses the keys, and `CancellationError`.
    static func open(_ context: DynamoDBDataPlaneContext) async throws -> any DynamoDBDataPlane {
        let profile = context.profile
        guard let settings = profile.dax, let endpoint = settings.endpoint else {
            throw DatabaseError.configuration(message: "Enter the DAX cluster’s endpoint: its cluster endpoint, such as "
                + "dax://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com, from the cluster’s details in the AWS console.")
        }
        let region = profile.effectiveRegion
        guard !region.isEmpty else {
            throw DatabaseError.configuration(message: "Choose the AWS Region the DAX cluster is in.")
        }
        if case .exchange = context.client.transport.route {
            return try await openInProcess(context, endpoint: endpoint, region: region)
        }
        let tls = endpoint.usesTLS ? try TLSOptions(settings: profile.tls, secrets: context.secrets) : nil
        let proxy = try profile.proxy.map { proxySettings throws(DatabaseError) in try ProxyOptions(settings: proxySettings, secrets: context.secrets) }
        var tunnel: SSHTunnel?
        if profile.usesSSH, let ssh = profile.ssh {
            tunnel = try await SSHTunnel.open(ssh, secrets: context.secrets, proxy: proxy, hostKeys: context.sshHostKeys, connectTimeout: connectTimeout,
                                              appVersion: appVersion)
        }
        let opener = DAXStreamOpener(proxy: tunnel == nil ? proxy : nil, tunnel: tunnel, tls: tls, tlsServerName: endpoint.host)
        let nodeSettings = DAXNodeSettings(opener: opener, credentials: context.credentials, region: region, connectTimeout: connectTimeout,
                                           requestTimeout: .seconds(max(1, profile.requestTimeoutSeconds)))
        let place = HostAddress(host: endpoint.host, port: endpoint.port).displayString
        do {
            let cluster = try await discover(endpoint: endpoint, settings: nodeSettings, place: place, region: region)
            return DAXDataPlane(cluster: cluster, profile: profile, credentials: context.credentials, region: region, clusterEndpoint: place,
                                closers: tunnel.map { tunnel in [{ await tunnel.close() }] } ?? [])
        } catch {
            await tunnel?.close()
            throw error
        }
    }

    /// The data plane of a connection whose requests an exchange answers (the made-up account, tests): a cluster
    /// served in this process (`DAXServer`), which hands each item operation to the connection's client, and so to the
    /// exchange, as DynamoDB's own request. Nothing goes on the network. It has as many nodes as the cluster's
    /// description lists (DescribeClusters through the same client), so Add Nodes and Remove Nodes show when the
    /// nodes are found again; three when there's no description.
    private static func openInProcess(_ context: DynamoDBDataPlaneContext, endpoint: (host: String, port: Int, usesTLS: Bool), region: String) async throws
        -> any DynamoDBDataPlane {
        let nodes = DAXServer.madeUpNodes(clusterEndpoint: endpoint.host, port: endpoint.port, region: region)
        let client = context.client
        let clusterName = context.profile.dax?.effectiveClusterName ?? ""
        let server = DAXServer(region: region, nodes: nodes, backend: client, nodeSource: {
            guard !clusterName.isEmpty, let cluster = try? await DAXManagement.cluster(named: clusterName, client: client) else { return nil }
            let count = cluster.nodes.isEmpty ? (cluster.totalNodes ?? 0) : cluster.nodes.count
            guard count > 0 else { return nil }
            return DAXServer.madeUpNodes(clusterEndpoint: endpoint.host, port: endpoint.port, region: region, count: count)
        })
        let opener = DAXStreamOpener(replacement: { host, _ in
            let nodes = server.nodes
            return DAXLoopbackStream(server: server, node: nodes.first { $0.address == host || $0.hostname == host } ?? nodes[0])
        })
        let settings = DAXNodeSettings(opener: opener, credentials: context.credentials, region: region, connectTimeout: connectTimeout,
                                       requestTimeout: .seconds(max(1, context.profile.requestTimeoutSeconds)))
        let place = HostAddress(host: endpoint.host, port: endpoint.port).displayString
        let cluster = try await discover(endpoint: endpoint, settings: settings, place: place, region: region)
        return DAXDataPlane(cluster: cluster, profile: context.profile, credentials: context.credentials, region: region, clusterEndpoint: place)
    }

    /// Finds the nodes, with the cluster endpoint's errors in DynamoDB's terms.
    private static func discover(endpoint: (host: String, port: Int, usesTLS: Bool), settings: DAXNodeSettings, place: String, region: String) async throws
        -> DAXCluster {
        let operation = DAXMethod.endpoints.operation
        do {
            return try await DAXCluster.discover(host: endpoint.host, port: endpoint.port, usesTLS: endpoint.usesTLS, settings: settings)
        } catch let error as DAXServerError {
            throw error.dynamoDBError(operation: operation, region: region)
        } catch let error as DAXTransportError {
            throw error.dynamoDBError(operation: operation, region: region)
        } catch let error as DAXUnreadableReply {
            throw DynamoDBError.unreadableReply(service: .daxManagement, operation: operation, region: region, status: 0, detail: error.detail)
        }
    }

    /// The app's version, for the SSH server.
    static let appVersion: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return version.isEmpty ? "0.1.0" : version
    }()
}
