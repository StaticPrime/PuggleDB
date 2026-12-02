import Foundation
import Network
import os
import PuggleDBKit

/// The running stand-in behind `AuroraStandIn`: its listeners, its clusters’ states, its sessions and its fake AWS
/// endpoint.
final class StandInCore: Sendable {
    let configuration: AuroraStandInConfiguration
    let now: @Sendable () -> Date
    private let sink: @Sendable (AuroraStandInEvent) -> Void
    private let keeper: StandInBackendKeeper
    private let token = StandInBackendKeeper.randomToken()
    private let madeAt = Date()
    private let state: OSAllocatedUnfairLock<State>

    private struct State: Sendable {
        var clusters: [StandInClusterState]
        var sessions: [Int: StandInFrontSession] = [:]
        var nextSession = 1
        var isStopped = false
        var listeners: [StandInListener] = []
        var aws: StandInHTTPServer?
        var ticker: Task<Void, Never>?
        var endpoints: AuroraStandInEndpoints?
        /// The users whose caching_sha2 passwords the stand-in has seen, by cluster.
        var cachedPasswords: Set<String> = []
        var events: [AuroraStandInEvent] = []
    }

    init(configuration: AuroraStandInConfiguration, now: @escaping @Sendable () -> Date = { Date() }, sink: @escaping @Sendable (AuroraStandInEvent) -> Void) {
        self.configuration = configuration
        self.now = now
        self.sink = sink
        keeper = StandInBackendKeeper(configuration: configuration)
        let start = now()
        state = OSAllocatedUnfairLock(initialState: State(clusters: configuration.clusters.map { StandInClusterState(cluster: $0, now: start) }))
    }

    // MARK: Events

    func emit(_ event: AuroraStandInEvent) {
        state.withLock { $0.events.append(event) }
        sink(event)
    }

    /// Every event so far, in order.
    var events: [AuroraStandInEvent] { state.withLock { $0.events } }

    // MARK: Names

    /// The schema of the cluster at `index` in its backend.
    func schema(_ index: Int) -> String {
        StandInBackendKeeper.schemaName(madeAt: madeAt, token: token, clusterIndex: index)
    }

    /// Every endpoint the stand-in answers on.
    var endpointList: [StandInEndpoint] {
        configuration.clusters.enumerated().flatMap { index, cluster in
            [StandInEndpoint(name: configuration.writerEndpoint(of: cluster), clusterIndex: index, role: .writer),
             StandInEndpoint(name: configuration.readerEndpoint(of: cluster), clusterIndex: index, role: .reader)]
                + cluster.customEndpoints.map { StandInEndpoint(name: configuration.endpoint(of: $0), clusterIndex: index, role: .custom($0.name)) }
                + cluster.instances.map { StandInEndpoint(name: configuration.endpoint(of: $0), clusterIndex: index, role: .instance($0.identifier)) }
        }
    }

    func clusterIndex(_ identifier: String) -> Int? {
        configuration.clusters.firstIndex { $0.identifier == identifier }
    }

    /// The writer of the cluster at `index` now.
    func writer(ofClusterAt index: Int) -> String {
        state.withLock { $0.clusters[index].writer }
    }

    /// The state of the cluster at `index` now.
    func clusterState(_ index: Int) -> StandInClusterState {
        state.withLock { $0.clusters[index] }
    }

    // MARK: Starting and stopping

    func start() async throws -> AuroraStandInEndpoints {
        if let endpoints = state.withLock({ $0.endpoints }) { return endpoints }
        guard !configuration.clusters.isEmpty else { throw StandInBackendError(message: "The stand-in’s configuration names no clusters to play.") }
        let identity = try StandInIdentity.load(pkcs12Path: configuration.identity.pkcs12Path, password: configuration.identity.password)
        var caPEM = identity.caPEM
        if caPEM.isEmpty {
            let beside = URL(fileURLWithPath: configuration.identity.pkcs12Path).deletingLastPathComponent().appendingPathComponent("ca.pem")
            caPEM = (try? String(contentsOf: beside, encoding: .utf8)) ?? ""
        }
        for (index, cluster) in configuration.clusters.enumerated() {
            // A backend that isn’t reachable yet is set up at the first connection instead.
            try? await keeper.ensure(cluster, schema: schema(index), writer: { [weak self] in self?.writer(ofClusterAt: index) ?? cluster.initialWriter })
        }
        let tls = StandInFraming.serverTLS(identity: identity.identity)
        var hostMap: [String: Int] = [:]
        var listeners: [StandInListener] = []
        do {
            for endpoint in endpointList {
                let context = StandInServerTLSContext(tls: tls)
                let listener = try await StandInListener.start(parameters: StandInFraming.serverParameters(context: context),
                                                               label: "AuroraStandIn.\(endpoint.name)") { [weak self] connection in
                    guard let self else { return connection.cancel() }
                    Task { await self.handle(connection, endpoint: endpoint, serverTLS: context) }
                }
                listeners.append(listener)
                hostMap[endpoint.name] = Int(listener.port)
            }
        } catch {
            for listener in listeners { listener.stop() }
            throw StandInBackendError(message: "The stand-in couldn’t open a local port: \(error)")
        }
        let aws: StandInHTTPServer
        do {
            aws = try await StandInHTTPServer.start(label: "AuroraStandIn.aws") { [weak self] request in
                guard let self else { return StandInHTTPServer.Response(status: 500) }
                return await self.handleAWS(request)
            }
        } catch {
            for listener in listeners { listener.stop() }
            throw StandInBackendError(message: "The stand-in couldn’t open a local port for its AWS endpoint: \(error)")
        }
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.tick()
            }
        }
        let endpoints = AuroraStandInEndpoints(hostMap: hostMap, awsEndpoint: URL(string: "http://127.0.0.1:\(aws.port)") ?? URL(fileURLWithPath: "/"),
                                               caPEM: caPEM, accessKeyID: configuration.accessKeyID, secretAccessKey: configuration.secretAccessKey,
                                               clusterIdentifiers: configuration.clusters.map(\.identifier))
        let opened = listeners
        state.withLock { state in
            state.listeners = opened
            state.aws = aws
            state.ticker = ticker
            state.endpoints = endpoints
        }
        return endpoints
    }

    func stop() async {
        let (listeners, aws, ticker, sessions) = state.withLock { state in
            state.isStopped = true
            defer {
                state.listeners = []
                state.aws = nil
                state.ticker = nil
            }
            return (state.listeners, state.aws, state.ticker, Array(state.sessions.values))
        }
        ticker?.cancel()
        for listener in listeners { listener.stop() }
        aws?.stop()
        for session in sessions { session.close() }
        await keeper.dropAll()
    }

    // MARK: Connections

    private enum Admission {
        case refuse(String)
        case admit(id: Int, instance: String, isWriter: Bool, wake: StandInClusterState.Wake)
    }

    private func handle(_ connection: NWConnection, endpoint: StandInEndpoint, serverTLS: StandInServerTLSContext) async {
        let index = endpoint.clusterIndex
        let cluster = configuration.clusters[index]
        let arrival = now()
        let admission: Admission = state.withLock { state in
            guard !state.isStopped else { return .refuse("the stand-in is stopping") }
            switch state.clusters[index].route(endpoint.role, now: arrival) {
            case .refused(let reason):
                return .refuse(reason)
            case .instance(let instance, let isWriter):
                let wake = state.clusters[index].connectionOpened(now: arrival, wakeUpDelay: configuration.wakeUpDelaySeconds)
                defer { state.nextSession += 1 }
                return .admit(id: state.nextSession, instance: instance, isWriter: isWriter, wake: wake)
            }
        }
        guard case .admit(let id, let instance, let isWriter, let wake) = admission else {
            if case .refuse(let reason) = admission { emit(.refused(endpoint: endpoint.name, reason: reason)) }
            connection.forceCancel()
            return
        }
        if case .wait(let until, let startedWake) = wake {
            let delay = until.timeIntervalSince(now())
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            state.withLock { $0.clusters[index].wakeFinished(until) }
            if startedWake { emit(.resumed(cluster: cluster.identifier)) }
        }
        emit(.connected(endpoint: endpoint.name, instance: instance))
        let schema = schema(index)
        let context = StandInSessionContext(
            endpoint: endpoint, cluster: cluster, backend: configuration.backend(for: cluster), instance: instance, isWriter: isWriter, schema: schema,
            region: configuration.region, credentials: configuration.credentials, serverTLS: serverTLS,
            ensureSchema: { [keeper, weak self] in
                try await keeper.ensure(cluster, schema: schema, writer: { [weak self] in self?.writer(ofClusterAt: index) ?? cluster.initialWriter })
            },
            isCached: { [weak self] key in self?.state.withLock { $0.cachedPasswords.contains(key) } ?? false },
            cache: { [weak self] key in _ = self?.state.withLock { $0.cachedPasswords.insert(key) } },
            emit: { [weak self] event in self?.emit(event) })
        let session = StandInFrontSession(id: id, client: connection, context: context)
        let registered = state.withLock { state -> Bool in
            guard !state.isStopped else { return false }
            state.sessions[id] = session
            return true
        }
        if registered {
            await session.run()
        } else {
            connection.forceCancel()
        }
        let departure = now()
        state.withLock { state in
            state.sessions[id] = nil
            state.clusters[index].connectionClosed(now: departure)
        }
    }

    /// Pauses idle clusters whose time has come.
    private func tick() {
        let moment = now()
        let paused = state.withLock { state -> [String] in
            var paused: [String] = []
            for index in state.clusters.indices where state.clusters[index].pauseIfIdle(now: moment) {
                paused.append(state.clusters[index].cluster.identifier)
            }
            return paused
        }
        for cluster in paused { emit(.paused(cluster: cluster)) }
    }

    // MARK: Failovers, reboots and pauses

    /// Fails a cluster over; false when the stand-in doesn’t play the cluster or the instance.
    @discardableResult
    func failover(cluster identifier: String, to target: String?) async -> Bool {
        guard let index = clusterIndex(identifier) else { return false }
        let cluster = configuration.clusters[index]
        if let target, !cluster.instances.contains(where: { $0.identifier == target }) { return false }
        let moment = now()
        let (newWriter, wasPaused, sessions) = state.withLock { state in
            let wasPaused = state.clusters[index].isPaused(at: moment)
            let newWriter = state.clusters[index].failover(to: target, now: moment, refusalSeconds: configuration.failoverRefusalSeconds,
                                                           staleConnections: configuration.staleWriterConnections)
            return (newWriter, wasPaused, state.sessions.values.filter { $0.context.endpoint.clusterIndex == index })
        }
        for session in sessions { session.close() }
        if wasPaused { emit(.resumed(cluster: identifier)) }
        emit(.failedOver(cluster: identifier, newWriter: newWriter))
        await keeper.updateTopology(cluster, schema: schema(index), writer: newWriter)
        return true
    }

    /// Reboots an instance: its connections drop and new ones are refused for a moment; with `forceFailover`, a writer
    /// fails over first. False when the stand-in doesn’t play the instance.
    @discardableResult
    func reboot(instance: String, forceFailover: Bool) async -> Bool {
        guard let index = configuration.clusters.firstIndex(where: { $0.instances.contains { $0.identifier == instance } }) else { return false }
        if forceFailover, writer(ofClusterAt: index) == instance {
            await failover(cluster: configuration.clusters[index].identifier, to: nil)
        }
        let moment = now()
        let (wasPaused, sessions) = state.withLock { state in
            let wasPaused = state.clusters[index].isPaused(at: moment)
            state.clusters[index].reboot(instance, now: moment, seconds: configuration.failoverRefusalSeconds)
            return (wasPaused, state.sessions.values.filter { $0.context.endpoint.clusterIndex == index && $0.context.instance == instance })
        }
        for session in sessions { session.close() }
        if wasPaused { emit(.resumed(cluster: configuration.clusters[index].identifier)) }
        return true
    }

    func pause(cluster identifier: String) {
        guard let index = clusterIndex(identifier) else { return }
        if state.withLock({ $0.clusters[index].forcePause() }) { emit(.paused(cluster: identifier)) }
    }

    // MARK: The fake AWS endpoint

    /// What the RDS API shows now: the clusters the stand-in plays, and the others it only lists.
    private func clusterViews(at moment: Date) -> [StandInClusterView] {
        let played = state.withLock { state in
            state.clusters.map { cluster in
                StandInClusterView(cluster: cluster.cluster, writer: cluster.writer, status: cluster.status(at: moment),
                                   instanceStatuses: Dictionary(uniqueKeysWithValues: cluster.instanceIDs.map { ($0, cluster.status(of: $0, at: moment)) }))
            }
        }
        return played + (configuration.listsOtherEngines ? StandInClusterView.otherEngines() : [])
    }

    func handleAWS(_ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let requestID = standInRequestID()
        switch StandInAWSRequestCheck(credentials: configuration.credentials).check(request, now: now()) {
        case .refused(let error, let style):
            emit(.awsRequest(service: Self.service(of: request) ?? (style == .json ? "secretsmanager" : "rds"), action: Self.action(of: request), status: error.status))
            return Self.errorResponse(error, style: style, namespace: Self.service(of: request) == "sts" ? StandInSTSAPI.namespace : StandInRDSAPI.namespace,
                                      requestID: requestID)
        case .accepted(let service, let region):
            let action = Self.action(of: request)
            let style = StandInAWSProtocol(service: service)
            let response: StandInHTTPServer.Response
            do {
                let body: String
                switch service {
                case "rds": body = try await rds(action, form: request.form, region: region)
                case "secretsmanager":
                    guard action == "GetSecretValue" else {
                        throw StandInAWSError(code: "InvalidRequestException", message: "The Aurora stand-in answers only GetSecretValue, not \(action).")
                    }
                    body = try StandInSecretsManagerAPI(configuration: configuration, region: region).getSecretValue(request.body)
                case "sts":
                    guard action == "GetCallerIdentity" else {
                        throw StandInAWSError(code: "InvalidAction", message: "The action \(action) is not valid for this web service.")
                    }
                    body = StandInSTSAPI(configuration: configuration).getCallerIdentity()
                default:
                    throw StandInAWSError(code: "UnknownService", message: "The Aurora stand-in doesn’t play the AWS service \(service).")
                }
                let type = style == .json ? "application/x-amz-json-1.1" : "text/xml"
                response = StandInHTTPServer.Response(status: 200, headers: [("Content-Type", type), ("x-amzn-RequestId", requestID)], body: Data(body.utf8))
            } catch let error as StandInAWSError {
                response = Self.errorResponse(error, style: style, namespace: service == "sts" ? StandInSTSAPI.namespace : StandInRDSAPI.namespace,
                                              requestID: requestID)
            } catch {
                response = Self.errorResponse(StandInAWSError(code: "InternalFailure", message: "\(error)", status: 500), style: style,
                                              namespace: StandInRDSAPI.namespace, requestID: requestID)
            }
            emit(.awsRequest(service: service, action: action, status: response.status))
            return response
        }
    }

    private func rds(_ action: String, form: [(name: String, value: String)], region: String) async throws -> String {
        let api = StandInRDSAPI(configuration: configuration, region: region, views: clusterViews(at: now()))
        switch action {
        case "DescribeDBClusters": return try api.describeClusters(form)
        case "DescribeDBInstances": return try api.describeInstances(form)
        case "DescribeDBClusterEndpoints": return try api.describeEndpoints(form)
        case "FailoverDBCluster": return try await rdsFailover(form, region: region)
        case "RebootDBInstance": return try await rdsReboot(form, region: region)
        default: throw StandInAWSError(code: "InvalidAction", message: "The action \(action) is not valid for this web service.")
        }
    }

    private func rdsFailover(_ form: [(name: String, value: String)], region: String) async throws -> String {
        guard let identifier = StandInRDSAPI.value("DBClusterIdentifier", in: form).map(StandInRDSAPI.identifier), !identifier.isEmpty else {
            throw StandInAWSError(code: "MissingParameter", message: "The request must contain the parameter DBClusterIdentifier.")
        }
        guard region == configuration.region, let index = clusterIndex(identifier) else {
            throw StandInAWSError(code: "DBClusterNotFoundFault", message: "DBCluster \(identifier) not found.", status: 404)
        }
        let current = clusterState(index)
        guard !current.isFailingOver(at: now()) else {
            throw StandInAWSError(code: "InvalidDBClusterStateFault", message: "DB cluster \(identifier) is in the failing-over state, not available.")
        }
        let target = StandInRDSAPI.value("TargetDBInstanceIdentifier", in: form).map(StandInRDSAPI.identifier).flatMap { $0.isEmpty ? nil : $0 }
        if let target {
            guard current.instanceIDs.contains(target) else { throw StandInAWSError(code: "DBInstanceNotFound", message: "DBInstance \(target) not found.", status: 404) }
            guard target != current.writer else {
                throw StandInAWSError(code: "InvalidParameterCombination", message: "The target instance \(target) is already the writer of DB cluster \(identifier).")
            }
        }
        await failover(cluster: identifier, to: target)
        let views = clusterViews(at: now())
        let api = StandInRDSAPI(configuration: configuration, region: region, views: views)
        guard let view = views.first(where: { $0.cluster.identifier == identifier }) else { throw StandInAWSError(code: "InternalFailure", message: "", status: 500) }
        return api.failoverReply(view)
    }

    private func rdsReboot(_ form: [(name: String, value: String)], region: String) async throws -> String {
        guard let identifier = StandInRDSAPI.value("DBInstanceIdentifier", in: form).map(StandInRDSAPI.identifier), !identifier.isEmpty else {
            throw StandInAWSError(code: "MissingParameter", message: "The request must contain the parameter DBInstanceIdentifier.")
        }
        guard region == configuration.region,
              let index = configuration.clusters.firstIndex(where: { $0.instances.contains { $0.identifier == identifier } }) else {
            throw StandInAWSError(code: "DBInstanceNotFound", message: "DBInstance \(identifier) not found.", status: 404)
        }
        guard !clusterState(index).isRebooting(identifier, at: now()) else {
            throw StandInAWSError(code: "InvalidDBInstanceState", message: "DB instance \(identifier) is rebooting, not available.")
        }
        await reboot(instance: identifier, forceFailover: StandInRDSAPI.value("ForceFailover", in: form)?.lowercased() == "true")
        let views = clusterViews(at: now())
        guard let view = views.first(where: { $0.cluster.identifier == configuration.clusters[index].identifier }),
              let instance = view.cluster.instances.first(where: { $0.identifier == identifier }) else {
            throw StandInAWSError(code: "InternalFailure", message: "", status: 500)
        }
        return StandInRDSAPI(configuration: configuration, region: region, views: views).rebootReply(instance, of: view)
    }

    /// The service a request is signed for, from its credential scope.
    static func service(of request: StandInHTTPServer.Request) -> String? {
        guard let authorization = request.header("Authorization"), let range = authorization.range(of: "Credential=") else { return nil }
        let scope = authorization[range.upperBound...].prefix { $0 != "," }.split(separator: "/")
        return scope.count == 5 ? String(scope[3]) : nil
    }

    /// The action a request asks for: `Action` in a form, or the operation in `X-Amz-Target`.
    static func action(of request: StandInHTTPServer.Request) -> String {
        if let target = request.header("X-Amz-Target") { return String(target.split(separator: ".").last ?? "") }
        return StandInRDSAPI.value("Action", in: request.form) ?? StandInRDSAPI.value("Action", in: request.query) ?? ""
    }

    static func errorResponse(_ error: StandInAWSError, style: StandInAWSProtocol, namespace: String, requestID: String) -> StandInHTTPServer.Response {
        switch style {
        case .query:
            return StandInHTTPServer.Response(status: error.status, headers: [("Content-Type", "text/xml"), ("x-amzn-RequestId", requestID)],
                                              body: Data(StandInRDSAPI.errorDocument(error, namespace: namespace, requestID: requestID).utf8))
        case .json:
            return StandInHTTPServer.Response(status: error.status, headers: [("Content-Type", "application/x-amz-json-1.1"), ("x-amzn-RequestId", requestID),
                                                                              ("x-amzn-ErrorType", error.code)],
                                              body: Data(StandInSecretsManagerAPI.errorBody(error).utf8))
        }
    }
}
