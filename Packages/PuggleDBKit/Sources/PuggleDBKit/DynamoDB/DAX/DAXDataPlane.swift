import Foundation

/// A DAX connection's item operations: the ten DynamoDB item operations sent to the cluster's nodes in DAX's own
/// protocol (CBOR over TCP, or TLS for an encrypted cluster), with DynamoDB's replies and errors.
///
/// Expressions are read and checked here, as DynamoDB reads and checks them, and sent compiled (DAX never sees their
/// text). Throttling and the cluster's own failures are tried again with a wait, on another node; a write is tried again
/// after a lost reply or a fault only when it's idempotent. A connection whose authorization the node refused
/// authorizes again once; keys the node refuses again are fetched again once.
public final class DAXDataPlane: DynamoDBClosableDataPlane {
    let cluster: DAXCluster
    let profile: DynamoDBProfile
    private let credentials: any AWSCredentialsProviding
    private let region: String
    private let clusterEndpoint: String
    /// The waits between tries: DAX's 70 ms base, up to the profile's number of tries.
    let retryPolicy: DynamoDBRetryPolicy
    /// Waits between tries; tests skip the waits.
    private let sleep: @Sendable (Duration) async throws -> Void
    /// What closing the data plane also closes (its SSH tunnel).
    private let closers: [@Sendable () async -> Void]
    private let isClosed = LockedValue(false)

    init(cluster: DAXCluster, profile: DynamoDBProfile, credentials: any AWSCredentialsProviding, region: String, clusterEndpoint: String,
         closers: [@Sendable () async -> Void] = [], sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.cluster = cluster
        self.profile = profile
        self.credentials = credentials
        self.region = region
        self.clusterEndpoint = clusterEndpoint
        self.closers = closers
        self.sleep = sleep
        retryPolicy = DynamoDBRetryPolicy(maxAttempts: max(1, profile.maxAttempts), transientBase: .milliseconds(70), throttlingBase: .milliseconds(70))
    }

    /// The cluster's nodes as they are now, and whether every request goes to the cluster endpoint.
    public func status() async -> DAXClusterStatus {
        await cluster.status(clusterEndpoint: clusterEndpoint)
    }

    /// Lists the cluster's nodes again now.
    public func refreshNodes() async {
        await cluster.refresh()
    }

    /// Closes every connection to the cluster, and its SSH tunnel. Closing it again does nothing.
    public func close() async {
        let first = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        await cluster.close()
        for closer in closers { await closer() }
    }

    // MARK: The ten operations

    public func getItem(_ request: DynamoDBGetItemRequest) async throws -> DynamoDBGetItemReply {
        try await perform(.getItem, isIdempotent: true) { try await DAXRequests.getItem(request, on: $0) }
    }

    public func putItem(_ request: DynamoDBPutItemRequest) async throws -> DynamoDBWriteItemReply {
        try await perform(.putItem, isIdempotent: false) { try await DAXRequests.putItem(request, on: $0) }
    }

    public func updateItem(_ request: DynamoDBUpdateItemRequest) async throws -> DynamoDBWriteItemReply {
        try await perform(.updateItem, isIdempotent: false) { try await DAXRequests.updateItem(request, on: $0) }
    }

    public func deleteItem(_ request: DynamoDBDeleteItemRequest) async throws -> DynamoDBWriteItemReply {
        try await perform(.deleteItem, isIdempotent: false) { try await DAXRequests.deleteItem(request, on: $0) }
    }

    public func query(_ request: DynamoDBQueryRequest) async throws -> DynamoDBItemPage {
        try await perform(.query, isIdempotent: true) { try await DAXRequests.query(request, on: $0) }
    }

    public func scan(_ request: DynamoDBScanRequest) async throws -> DynamoDBItemPage {
        try await perform(.scan, isIdempotent: true) { try await DAXRequests.scan(request, on: $0) }
    }

    public func batchGetItem(_ request: DynamoDBBatchGetItemRequest) async throws -> DynamoDBBatchGetItemReply {
        try await perform(.batchGetItem, isIdempotent: true) { try await DAXRequests.batchGetItem(request, on: $0) }
    }

    public func batchWriteItem(_ request: DynamoDBBatchWriteItemRequest) async throws -> DynamoDBBatchWriteItemReply {
        try await perform(.batchWriteItem, isIdempotent: request.isIdempotent) { try await DAXRequests.batchWriteItem(request, on: $0) }
    }

    public func transactGetItems(_ request: DynamoDBTransactGetItemsRequest) async throws -> DynamoDBTransactGetItemsReply {
        try await perform(.transactGetItems, isIdempotent: true) { try await DAXRequests.transactGetItems(request, on: $0) }
    }

    public func transactWriteItems(_ request: DynamoDBTransactWriteItemsRequest) async throws -> DynamoDBTransactWriteItemsReply {
        // Every try sends the same token, so a transaction tried again after a lost reply isn't made twice.
        var request = request
        if request.clientRequestToken == nil { request.clientRequestToken = UUID().uuidString }
        let sent = request
        return try await perform(.transactWriteItems, isIdempotent: true) { try await DAXRequests.transactWriteItems(sent, on: $0) }
    }

    // MARK: Sending

    /// Prepares the request for a node, sends it and reads the reply, trying again as the rules say.
    func perform<Reply: Sendable>(_ method: DAXMethod, isIdempotent: Bool,
                                  prepare: @Sendable (DAXNode) async throws -> DAXPreparedRequest<Reply>) async throws -> Reply {
        let operation = method.operation
        if profile.isReadOnly, method.isWrite {
            throw DynamoDBError(code: DynamoDBError.ownPrefix + "ReadOnly",
                                message: "The connection is read-only, so PuggleDB didn’t send \(operation), which changes something.",
                                service: .daxManagement, operation: operation)
        }
        var attempt = 1
        var avoiding: DAXNode?
        var reauthorized = false
        var refetchedKeys = false
        while true {
            try Task.checkCancellation()
            let node = await cluster.node(forWrite: method.isWrite, avoiding: avoiding)
            var prepared: DAXPreparedRequest<Reply>?
            let failure: DynamoDBError
            let mayRetry: Bool
            do {
                let request = try await prepare(node)
                prepared = request
                let values = try await node.call(request.method, arguments: request.arguments)
                await cluster.succeeded(node)
                return try await request.read(values, node)
            } catch let error as DAXServerError {
                await cluster.succeeded(node)
                if error.isAuthenticationFailure {
                    // The connection authorizes again on its next request; keys the node refuses twice are fetched again.
                    if !reauthorized {
                        reauthorized = true
                        continue
                    }
                    if !refetchedKeys {
                        refetchedKeys = true
                        await credentials.refused()
                        continue
                    }
                }
                if error.exceptionCode == "ResourceNotFoundException" {
                    for table in Self.tables(in: prepared) { await node.forgetKeySchema(table) }
                }
                var reasons: [DynamoDBCancellationReason] = []
                if !error.cancellationReasons.isEmpty, let read = prepared?.reasons {
                    reasons = (try? await read(error.cancellationReasons, node)) ?? error.cancellationReasons.map {
                        DynamoDBCancellationReason(code: $0.code ?? "None", message: $0.message)
                    }
                }
                failure = error.dynamoDBError(operation: operation, region: region, reasons: reasons)
                if error.isClusterFailure { await cluster.refreshSoon() }
                let faultMayRetry = (error.errorClass == 1 || error.errorClass == 2) && (!method.isWrite || isIdempotent)
                mayRetry = !error.isAmbiguousWrite && (failure.isThrottling || faultMayRetry)
            } catch let error as DAXTransportError {
                await cluster.failed(node)
                failure = error.dynamoDBError(operation: operation, region: region)
                switch error.kind {
                case .notSent: mayRetry = true
                case .lost: mayRetry = !method.isWrite || isIdempotent
                case .unreadable: mayRetry = false
                }
            } catch let error as DAXUnreadableReply {
                throw DynamoDBError.unreadableReply(service: .daxManagement, operation: operation, region: region, status: 0, detail: error.detail)
            } catch var error as DynamoDBError {
                error.region = error.region ?? region
                throw error
            } catch {
                throw error
            }
            guard mayRetry, attempt < retryPolicy.maxAttempts else { throw failure }
            try await sleep(retryPolicy.delay(afterAttempt: attempt, throttled: failure.isThrottling))
            attempt += 1
            avoiding = node
        }
    }

    /// The tables a prepared request names, whose key schemas are forgotten when the node says a table isn't there.
    private static func tables<Reply>(in prepared: DAXPreparedRequest<Reply>?) -> [String] {
        guard let prepared else { return [] }
        var reader = DAXCBORReader(prepared.arguments)
        guard let first = try? reader.read() else { return [] }
        switch first {
        case .bytes(let name): return String(bytes: name, encoding: .utf8).map { [$0] } ?? []
        case .map(let pairs): return pairs.compactMap(\.key.text)
        case .array(let names): return names.compactMap { $0.bytes.flatMap { String(bytes: $0, encoding: .utf8) } }
        default: return []
        }
    }
}
