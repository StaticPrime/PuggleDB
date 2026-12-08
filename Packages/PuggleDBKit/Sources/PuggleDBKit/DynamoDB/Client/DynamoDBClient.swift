import Foundation

/// How often and how long a DynamoDB connection tries a request again: AWS's retry rules for DynamoDB, full jitter on
/// an exponential wait, with a longer base after throttling than after a fault.
public struct DynamoDBRetryPolicy: Hashable, Sendable {
    /// How many tries in all, the first included.
    public var maxAttempts: Int
    /// The base of the wait after a fault or a conflict: 25 ms, as AWS's rules give DynamoDB.
    public var transientBase: Duration
    /// The base of the wait after throttling: 1 s.
    public var throttlingBase: Duration
    /// The longest one wait may be.
    public var maxDelay: Duration

    public init(maxAttempts: Int = DynamoDBProfile.defaultMaxAttempts, transientBase: Duration = .milliseconds(25), throttlingBase: Duration = .seconds(1),
                maxDelay: Duration = .seconds(20)) {
        self.maxAttempts = maxAttempts
        self.transientBase = transientBase
        self.throttlingBase = throttlingBase
        self.maxDelay = maxDelay
    }

    /// The wait before try `attempt + 1`, after `attempt` tries (from 1): a random share of base × 2^(attempt − 1),
    /// capped at `maxDelay`.
    public func delay(afterAttempt attempt: Int, throttled: Bool, random: Double = Double.random(in: 0...1)) -> Duration {
        let base = throttled ? throttlingBase : transientBase
        let grown = base * Double(1 << min(max(attempt - 1, 0), 20))
        return min(grown, maxDelay) * random
    }
}

/// Signs and sends a DynamoDB connection's requests to every service it talks to, with the connection's keys, over
/// its transport (its own URLSession through its SSH tunnel or proxy, or the made-up account's exchange).
///
/// Each request is signed with Signature Version 4 for the host it's actually sent to (or, through the test hook
/// `AWSServiceEndpoints.override`, for the real host), with `Accept-Encoding: identity` so the reply's `x-amz-crc32`
/// can be checked against the bytes as they came. Errors are read by their `__type`, never by the status. Throttling,
/// conflicts, faults on AWS's side and damaged replies are tried again with AWS's waits, up to the profile's number of
/// tries; a write is tried again after a fault only when it's idempotent. Keys AWS refuses are fetched again once.
public struct DynamoDBClient: Sendable {
    /// The connection's settings.
    public let profile: DynamoDBProfile
    /// Where the keys come from.
    public let credentials: any AWSCredentialsProviding
    let transport: DynamoDBTransport
    /// The retry rules; tests shorten the waits.
    public var retryPolicy: DynamoDBRetryPolicy
    /// The time requests are signed with; tests fix it.
    var now: @Sendable () -> Date = { Date() }
    /// Waits between tries; tests skip the waits.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public init(profile: DynamoDBProfile, credentials: any AWSCredentialsProviding, transport: DynamoDBTransport) {
        self.profile = profile
        self.credentials = credentials
        self.transport = transport
        retryPolicy = DynamoDBRetryPolicy(maxAttempts: max(1, profile.maxAttempts))
    }

    /// The endpoint a service's requests go to on this connection.
    public func endpoint(for service: DynamoDBService) async throws -> DynamoDBEndpoint {
        try DynamoDBEndpoints.endpoint(for: service, profile: profile, accountID: await credentials.accountID())
    }

    /// Sends one request and reads its reply. Throws `DynamoDBError` (AWS's, or PuggleDB's own: a read-only
    /// connection, an endpoint out of reach, a damaged reply), `DatabaseError.configuration` for settings that name no
    /// endpoint, the key source's errors, and `CancellationError` when the task is cancelled.
    public func send<Request: DynamoDBRequest>(_ request: Request) async throws -> Request.Response {
        let service = Request.service
        let operation = Request.operation
        if profile.isReadOnly, request.isWrite {
            throw DynamoDBError(code: DynamoDBError.ownPrefix + "ReadOnly",
                                message: "The connection is read-only, so PuggleDB didn’t send \(operation), which changes something.",
                                service: service, operation: operation)
        }
        let body: Data
        do {
            body = try request.body()
        } catch let error as DynamoDBError {
            throw error
        } catch {
            throw DynamoDBError(code: DynamoDBError.ownPrefix + "UnwritableRequest",
                                message: "PuggleDB couldn’t write the \(operation) request: " + error.localizedDescription, service: service,
                                operation: operation)
        }
        let reply = try await deliver(service: service, operation: operation, body: body, isWrite: request.isWrite, isIdempotent: request.isIdempotent)
        do {
            return try Request.response(from: reply.body)
        } catch let error as DynamoDBError {
            var error = error
            error.region = error.region ?? profile.effectiveRegion
            error.requestID = error.requestID ?? reply.headers["x-amzn-requestid"]
            throw error
        }
    }

    /// Sends a body, trying again as the rules say, and returns the 2xx reply.
    func deliver(service: DynamoDBService, operation: String, body: Data, isWrite: Bool, isIdempotent: Bool) async throws -> DynamoDBTransport.Reply {
        var attempt = 1
        var refetchedKeys = false
        while true {
            try Task.checkCancellation()
            let keys = try await credentials.credentials()
            let endpoint = try await self.endpoint(for: service)
            let (urlRequest, exchangeRequest) = signedRequest(endpoint: endpoint, operation: operation, body: body, keys: keys)
            let failure: DynamoDBError
            do {
                let reply = try await transport.transfer(urlRequest, exchangeRequest: exchangeRequest)
                if (200..<300).contains(reply.status) {
                    if Self.checksumMatches(reply) { return reply }
                    failure = .damagedReply(service: service, operation: operation, region: endpoint.signingRegion, status: reply.status,
                                            requestID: reply.headers["x-amzn-requestid"])
                } else if !Self.checksumMatches(reply) {
                    failure = .damagedReply(service: service, operation: operation, region: endpoint.signingRegion, status: reply.status,
                                            requestID: reply.headers["x-amzn-requestid"])
                } else {
                    failure = DynamoDBError(status: reply.status, headers: reply.headers, body: reply.body, service: service, operation: operation,
                                            region: endpoint.signingRegion)
                }
            } catch let unreachable as DynamoDBTransport.Unreachable {
                failure = .unreachable(unreachable.description, host: unreachable.host, isTransient: unreachable.isTransient, service: service,
                                       operation: operation, region: endpoint.signingRegion)
                // A request that never left can't have been applied; one whose connection dropped may have been.
                guard unreachable.isTransient else { throw failure }
            }
            if failure.isCredentialFailure, !refetchedKeys {
                refetchedKeys = true
                await credentials.refused()
                continue
            }
            let mayRetry = failure.isRetryable && (!failure.isServerFault || !isWrite || isIdempotent)
            guard mayRetry, attempt < retryPolicy.maxAttempts else { throw failure }
            try await sleep(retryPolicy.delay(afterAttempt: attempt, throttled: failure.isThrottling))
            attempt += 1
        }
    }

    /// The request for one try, signed at `now()` for the host it's sent to, and the same as the exchange sees it.
    func signedRequest(endpoint: DynamoDBEndpoint, operation: String, body: Data, keys: AWSCredentials) -> (URLRequest, DynamoDBExchangeRequest) {
        let date = now()
        let target = endpoint.service.target(operation)
        // Through an SSH tunnel, a host on this Mac goes by the tunnel front's name for it, which is the host sent.
        let url = transport.routed(endpoint.url)
        let signedHost = url == endpoint.url ? endpoint.signedHost : DynamoDBEndpoints.hostHeader(of: url)
        var headers: [(name: String, value: String)] = [
            ("accept-encoding", "identity"),
            ("content-type", endpoint.service.contentType),
            ("host", signedHost),
            ("x-amz-date", AWSSignatureV4.amzDate(date)),
            ("x-amz-target", target),
        ]
        if let token = keys.sessionToken, !token.isEmpty { headers.append(("x-amz-security-token", token)) }
        let toSign = AWSSignatureV4.Request(method: "POST", path: "/", query: [], headers: headers, body: Array(body))
        let scope = AWSSignatureV4.Scope(date: date, region: endpoint.signingRegion, service: endpoint.signingName)
        let authorization = AWSSignatureV4.authorization(for: toSign, accessKeyID: keys.accessKeyID, secretAccessKey: keys.secretAccessKey, scope: scope)

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: TimeInterval(max(1, profile.requestTimeoutSeconds)))
        request.httpMethod = "POST"
        request.httpBody = body
        var sent: [String: String] = [:]
        // URLSession writes the Host header itself, from the URL: the signed host's, unless the test hook sends it elsewhere.
        for header in headers where header.name != "host" {
            request.setValue(header.value, forHTTPHeaderField: header.name)
            sent[header.name] = header.value
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("PuggleDB", forHTTPHeaderField: "User-Agent")
        sent["authorization"] = authorization
        sent["user-agent"] = "PuggleDB"
        sent["host"] = signedHost
        let exchange = DynamoDBExchangeRequest(service: endpoint.service, operation: operation, target: target, url: url, headers: sent, body: body)
        return (request, exchange)
    }

    /// Whether a reply's `x-amz-crc32` (a decimal CRC-32 of the body as it came) matches its body; true when it has
    /// none.
    static func checksumMatches(_ reply: DynamoDBTransport.Reply) -> Bool {
        guard let header = reply.headers["x-amz-crc32"]?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return true }
        guard let expected = UInt32(header) else { return false }
        var crc = CRC32()
        crc.update(Array(reply.body))
        return crc.value == expected
    }
}
