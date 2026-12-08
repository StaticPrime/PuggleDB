import Foundation

/// Signs and sends one request to an AWS service with URLSession (an ephemeral session: no cookies, no cache, no
/// credentials of its own, no redirects), to the service’s endpoint in the region or to `AWSServiceEndpoints.override`.
/// It’s how `AuroraClusterDirectory`, `AWSSecretsManager` and Amazon Redshift’s AWS calls reach AWS, only for actions
/// the person started. The few calls AWS takes without a signature go through `sendUnsigned`.
///
/// A request AWS throttles is tried again after a short wait, a few times; so is one AWS couldn’t answer (a 5xx reply,
/// a timeout or a dropped connection) when it only reads, never one that changes something, such as a failover AWS may
/// already have started. Other refusals are thrown at once.
struct AWSHTTPClient: Sendable {
    /// The waits before each new try, each about three times the last; their count is how many times a request is tried
    /// again. Each wait is shortened by up to half at random, so requests throttled together don’t all come back at once.
    var retryDelays: [Duration] = [.milliseconds(250), .milliseconds(750), .seconds(2)]
    /// How long one try may wait for AWS’s reply, in seconds.
    var timeout: TimeInterval = 30
    /// The time requests are signed with.
    var now: @Sendable () -> Date = { Date() }
    /// Where requests go instead, signed as ever: a test's own stand-in, so the process-wide override other suites share isn't moved.
    var endpoint: URL?
    /// Signs `endpoint`'s own host (with its port when it isn't the scheme's), the host URLSession sends, instead of the
    /// service's real host: for an endpoint the person named (a VPC endpoint, a FIPS or dual-stack host), which AWS
    /// checks the signature against. Off, `endpoint` is signed as the real host, as tests' stand-ins expect.
    var signsSentHost = false
    /// The URLSession requests go through: a connection's own (its proxy, SSH tunnel and TLS settings); nil for the
    /// shared ephemeral session.
    var session: URLSession?

    init() {}

    /// Sends `method path?query` with `headers` and `body` to `service` ("rds", "secretsmanager") in `region`, signed
    /// with AWS Signature Version 4 for that service and region (with `X-Amz-Security-Token` for temporary
    /// credentials), and returns the status, the headers (names in lower case) and the body of a 2xx reply.
    ///
    /// Every header given is signed, besides `host` (the service’s real host, even when the override sends the request
    /// elsewhere), `x-amz-date` and the session token. `action` names the call as IAM policies do
    /// ("rds:DescribeDBClusters"), so a refusal can say what the keys may not do. `retriesServerErrors` is false for
    /// calls that change something: those are tried again only when AWS throttled them, which means AWS didn’t act.
    ///
    /// Throws `AWSServiceError` for an error AWS sends, `DatabaseError.connection` with a sentence when AWS can’t be
    /// reached, and `CancellationError` when the task is cancelled.
    func send(service: String, region: String, credentials: AWSCredentials, method: String = "POST", path: String = "/",
              query: [(name: String, value: String)] = [], headers: [(name: String, value: String)] = [], body: Data = Data(),
              action: String? = nil, retriesServerErrors: Bool = true) async throws -> (status: Int, headers: [String: String], body: Data) {
        try await deliver(region: region, action: action, retriesServerErrors: retriesServerErrors) {
            signedRequest(service: service, region: region, credentials: credentials, method: method, path: path, query: query, headers: headers,
                          body: body)
        }
    }

    /// Sends a request AWS takes without a signature, for someone who may have no AWS keys yet: AWS STS’s
    /// `AssumeRoleWithSAML` and `AssumeRoleWithWebIdentity`, IAM Identity Center’s OIDC calls (`RegisterClient`,
    /// `CreateToken`) and its portal’s `GetRoleCredentials`, which carries its own bearer token in a header. It goes to
    /// the endpoint whose host starts with `endpoint` ("sts", "oidc", "portal.sso") in `region`, or to the override,
    /// with `headers` (no `Authorization`, date or session token) and `body`, and is tried again as `send` tries.
    ///
    /// Returns the status, the headers (names in lower case) and the body of a 2xx reply. Throws `AWSServiceError` for
    /// an error AWS sends (in the Query protocol’s XML or in JSON, an OAuth `error` included), `DatabaseError.connection`
    /// with a sentence when AWS can’t be reached, and `CancellationError` when the task is cancelled.
    func sendUnsigned(endpoint: String, region: String, method: String = "POST", path: String = "/", query: [(name: String, value: String)] = [],
                      headers: [(name: String, value: String)] = [], body: Data = Data(), action: String? = nil,
                      retriesServerErrors: Bool = true) async throws -> (status: Int, headers: [String: String], body: Data) {
        try await deliver(region: region, action: action, retriesServerErrors: retriesServerErrors) {
            unsignedRequest(endpoint: endpoint, region: region, method: method, path: path, query: query, headers: headers, body: body)
        }
    }

    /// Sends the request `makeRequest` makes for each try (a signed one is signed again each time), trying again after
    /// throttling, and after a server fault or a dropped connection when `retriesServerErrors`, with growing waits.
    private func deliver(region: String, action: String?, retriesServerErrors: Bool,
                         _ makeRequest: () -> URLRequest) async throws -> (status: Int, headers: [String: String], body: Data) {
        let regionCode = AWSRegion.named(region).code
        var tries = 0
        while true {
            try Task.checkCancellation()
            let request = makeRequest()
            let failure: any Error
            do {
                let reply = try await Self.transfer(request, session: session ?? Self.session)
                if (200..<300).contains(reply.status) { return reply }
                var error = AWSServiceError(status: reply.status, headers: reply.headers, body: reply.body, action: action, region: regionCode)
                error.body = reply.body
                guard error.isThrottled || (retriesServerErrors && error.isServerFault) else { throw error }
                failure = error
            } catch let unreachable as Unreachable {
                guard retriesServerErrors && unreachable.isTransient else { throw unreachable.databaseError }
                failure = unreachable.databaseError
            }
            guard tries < retryDelays.count else { throw failure }
            try await Task.sleep(for: Self.jittered(retryDelays[tries]))
            tries += 1
        }
    }

    // MARK: Signing

    /// The request for one try, signed at `now()`.
    func signedRequest(service: String, region: String, credentials: AWSCredentials, method: String, path: String,
                       query: [(name: String, value: String)], headers: [(name: String, value: String)], body: Data) -> URLRequest {
        let date = now()
        let regionCode = AWSRegion.named(region).code
        var signed = headers
        if signsSentHost, let endpoint {
            signed.append(("host", AWSServiceEndpoints.hostHeader(of: endpoint)))
        } else {
            signed.append(("host", AWSServiceEndpoints.realHost(service: service, region: regionCode)))
        }
        signed.append(("x-amz-date", AWSSignatureV4.amzDate(date)))
        if let token = credentials.sessionToken, !token.isEmpty { signed.append(("x-amz-security-token", token)) }
        let toSign = AWSSignatureV4.Request(method: method, path: path, query: query, headers: signed, body: Array(body))
        let scope = AWSSignatureV4.Scope(date: date, region: regionCode, service: service)
        let authorization = AWSSignatureV4.authorization(for: toSign, accessKeyID: credentials.accessKeyID,
                                                         secretAccessKey: credentials.secretAccessKey, scope: scope)

        let url = endpoint.map { Self.url(base: $0, path: path, query: query) } ?? Self.url(service: service, region: regionCode, path: path, query: query)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if method.uppercased() != "GET" { request.httpBody = body }
        // URLSession writes the Host header itself, from the URL: the real host’s name when the request goes to AWS.
        for header in signed where header.name.lowercased() != "host" {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("PuggleDB", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The request for one try of a call that isn’t signed: the caller’s headers (never `Host` or `Authorization`) and
    /// PuggleDB’s `User-Agent`, nothing else.
    func unsignedRequest(endpoint: String, region: String, method: String, path: String, query: [(name: String, value: String)],
                         headers: [(name: String, value: String)], body: Data) -> URLRequest {
        let regionCode = AWSRegion.named(region).code
        let url = self.endpoint.map { Self.url(base: $0, path: path, query: query) }
            ?? Self.url(endpoint: endpoint, region: regionCode, path: path, query: query)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if method.uppercased() != "GET" { request.httpBody = body }
        for header in headers where !["host", "authorization"].contains(header.name.lowercased()) {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        request.setValue("PuggleDB", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The URL a request goes to: the service’s endpoint (or the override) with the path and the query, encoded as
    /// they’re signed.
    static func url(service: String, region: String, path: String, query: [(name: String, value: String)]) -> URL {
        url(base: AWSServiceEndpoints.url(service: service, region: region), path: path, query: query)
    }

    /// The URL an unsigned request goes to: the endpoint whose host starts with `endpoint` (or the override) with the
    /// path and the query.
    static func url(endpoint: String, region: String, path: String, query: [(name: String, value: String)]) -> URL {
        url(base: AWSServiceEndpoints.url(prefix: endpoint, region: region), path: path, query: query)
    }

    /// `base` with the path after its own and the query, each part percent-encoded as AWS signs it.
    private static func url(base: URL, path: String, query: [(name: String, value: String)]) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map { PercentEncoding.encode(String($0)) }
        let encodedPath = segments.joined(separator: "/")
        components.percentEncodedPath = basePath + (encodedPath.hasPrefix("/") ? encodedPath : "/" + encodedPath)
        if !query.isEmpty {
            components.percentEncodedQuery = query.map { PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value) }.joined(separator: "&")
        }
        return components.url ?? base
    }

    // MARK: Sending

    /// HTTPS through an ephemeral session that keeps no cookies, cache or credentials, so keys, secrets and replies never
    /// reach the disk.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// One try: the reply’s status, headers (names in lower case) and body, whatever the status. Throws `Unreachable`
    /// when no reply came, and `CancellationError` when the task was cancelled.
    private static func transfer(_ request: URLRequest, session: URLSession) async throws -> (status: Int, headers: [String: String], body: Data) {
        do {
            let (data, response) = try await session.data(for: request, delegate: AWSNoRedirects())
            guard let http = response as? HTTPURLResponse else {
                throw Unreachable(code: .badServerResponse, host: request.url?.host, description: "The reply wasn’t an HTTP reply.")
            }
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                headers[String(describing: name).lowercased()] = String(describing: value)
            }
            return (http.statusCode, headers, data)
        } catch let error as Unreachable {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw Unreachable(code: error.code, host: request.url?.host, description: error.localizedDescription)
        } catch {
            throw Unreachable(code: .unknown, host: request.url?.host, description: error.localizedDescription)
        }
    }

    /// A try that got no reply.
    private struct Unreachable: Error {
        /// What URLSession said went wrong.
        var code: URLError.Code
        /// The host the request went to.
        var host: String?
        /// URLSession’s sentence for it.
        var description: String

        /// A timeout or a dropped connection, which another try may get past.
        var isTransient: Bool { code == .timedOut || code == .networkConnectionLost }

        /// The sentence the caller sees.
        var databaseError: DatabaseError {
            var reason = description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reason.hasSuffix(".") { reason += "." }
            return .connection(message: "PuggleDB couldn’t reach AWS at \(host ?? "its endpoint"): \(reason)")
        }
    }

    /// The wait before a try: `delay`, shortened by up to half at random.
    private static func jittered(_ delay: Duration) -> Duration {
        delay * Double.random(in: 0.5...1)
    }
}

/// Refuses redirects, so a signed request is never sent on to an address AWS didn’t publish.
private final class AWSNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    /// Declines every redirect, so the redirect reply itself comes back as the request’s reply.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

// MARK: Errors

/// An error an AWS service sent back: its code ("ExpiredToken", "AccessDenied", "DBClusterNotFoundFault",
/// "ResourceNotFoundException"), its message and the request’s ID, which AWS support asks for. Its description is a
/// sentence in PuggleDB’s words, with advice: expired, unknown or mistyped keys, a clock that’s off, a permission the
/// keys lack (naming the action), throttling, something that isn’t there, a cluster that’s busy, a problem on AWS’s
/// side. Errors PuggleDB finds in AWS’s replies itself have codes starting “PuggleDB.” and say their message.
public struct AWSServiceError: LocalizedError, Sendable, Hashable {
    /// AWS’s code for the error.
    public var code: String
    /// AWS’s own message.
    public var message: String
    /// The request’s ID (`x-amzn-RequestId`, or the reply’s `RequestId`), when AWS gave one.
    public var requestID: String?
    /// The HTTP status: 400 for most mistakes, 403 for keys AWS refuses, 404 for something that isn’t there.
    public var status: Int
    /// The call that was refused, as IAM policies name it: "rds:DescribeDBClusters", "secretsmanager:GetSecretValue".
    public var action: String?
    /// The region the request went to: "us-east-1".
    public var region: String?
    /// What the request named, for sentences such as “There’s no Aurora cluster “puggledb-test” in us-east-1.”: a
    /// cluster’s or instance’s identifier, or a secret’s name or ARN.
    public var resourceName: String?
    /// The reply's body as AWS sent it, for what an error carries besides its code and message; nil for errors
    /// PuggleDB made itself.
    public var body: Data?

    public init(code: String, message: String, requestID: String? = nil, status: Int, action: String? = nil, region: String? = nil,
                resourceName: String? = nil, body: Data? = nil) {
        self.code = code
        self.message = message
        self.requestID = requestID
        self.status = status
        self.action = action
        self.region = region
        self.resourceName = resourceName
        self.body = body
    }

    /// What went wrong, in a sentence with advice.
    public var errorDescription: String? {
        if code.hasPrefix(Self.ownPrefix) { return Self.sentence(message) }
        if let federation = federationSentence { return federation }
        if isClockSkew {
            return "AWS refused the request because the Mac’s clock is more than a few minutes off. Turn on “Set time and date automatically” in "
                + "System Settings, then try again."
        }
        if Self.expiredCodes.contains(code) {
            return "The temporary AWS credentials have expired, so AWS refused them. Get new ones (an access key ID, secret access key and "
                + "session token) and enter them in the connection’s settings."
        }
        if Self.unknownKeyCodes.contains(code) {
            let regionAdvice = region.map { ", and that the AWS account has the region \($0) turned on" } ?? ""
            return "AWS doesn’t recognize the access key ID. Check that it’s typed correctly and still active\(regionAdvice)."
        }
        if Self.wrongSignatureCodes.contains(code) {
            return "AWS refused the request’s signature: the secret access key doesn’t belong to the access key ID. Enter the secret access key again."
        }
        if isAccessDenied {
            guard let deniedAction else {
                return "These AWS keys aren’t allowed to do that. Ask whoever manages the AWS account for the permission" + Self.quoted(message) + "."
            }
            return "These AWS keys aren’t allowed to call \(deniedAction). Ask whoever manages the AWS account to allow \(deniedAction) for the user "
                + "or role the keys belong to."
        }
        if isThrottled {
            return "AWS is turning away requests from these keys for a moment because there were too many. Wait a little, then try again."
        }
        if code == "DecryptionFailure" {
            return "AWS Secrets Manager couldn’t decrypt the secret. The keys need kms:Decrypt on the KMS key the secret is encrypted with."
        }
        if let notFound = notFoundSentence { return notFound }
        if let redshift = redshiftSentence { return redshift }
        if Self.invalidStateCodes.contains(code) {
            return "The cluster isn’t ready for that right now" + Self.quoted(message) + ". Wait until its status is “available”, then try again."
        }
        if isServerFault {
            return "AWS couldn’t answer just now (\(code)). Try again in a moment."
        }
        if message.isEmpty { return "AWS refused the request (\(code))." }
        return "AWS refused the request: " + Self.sentence(message)
    }

    // MARK: Kinds

    /// AWS refused the keys themselves: an access key ID it doesn’t know, a secret access key that doesn’t match,
    /// temporary credentials that have expired, or a request dated too far from AWS’s clock.
    public var isCredentialFailure: Bool {
        isClockSkew || Self.expiredCodes.contains(code) || Self.unknownKeyCodes.contains(code) || Self.wrongSignatureCodes.contains(code)
    }

    /// The keys are good but lack a permission.
    public var isAccessDenied: Bool { Self.accessDeniedCodes.contains(code) }

    /// AWS is limiting how often the keys may call it; trying again after a wait works.
    public var isThrottled: Bool { status == 429 || Self.throttlingCodes.contains(code) }

    /// The cluster, instance, endpoint or secret named isn’t there (in that region, for those keys).
    public var isNotFound: Bool { Self.notFoundCodes.contains(code) }

    /// AWS had a problem on its side; trying again later may work.
    var isServerFault: Bool { (500..<600).contains(status) || Self.serverFaultCodes.contains(code) }

    /// The request’s date was too far from AWS’s clock.
    private var isClockSkew: Bool {
        if Self.clockSkewCodes.contains(code) { return true }
        guard Self.wrongSignatureCodes.contains(code) || code == "AuthFailure" else { return false }
        return message.localizedCaseInsensitiveContains("signature expired") || message.localizedCaseInsensitiveContains("signature not yet current")
    }

    /// The action AWS says was denied ("is not authorized to perform: rds:DescribeDBClusters on resource…"), else
    /// kms:Decrypt when AWS says KMS refused, else the request’s own action.
    private var deniedAction: String? {
        if let range = message.range(of: "perform: ") {
            let named = message[range.upperBound...].prefix { !$0.isWhitespace && $0 != "," }
            let trimmed = named.trimmingCharacters(in: CharacterSet(charactersIn: ".;"))
            if trimmed.contains(":") { return trimmed }
        }
        if message.localizedCaseInsensitiveContains("KMS") { return "kms:Decrypt" }
        return action
    }

    /// The sentence for something that isn’t there, by what the request was about; nil for other errors.
    private var notFoundSentence: String? {
        guard isNotFound else { return nil }
        let name = resourceName.map { "“\($0)”" }
        let place = region.map { " in \($0)" } ?? ""
        switch code {
        case "DBClusterNotFoundFault":
            return "There’s no Aurora cluster \(name ?? "by that identifier")\(place). Check the cluster’s identifier and the region."
        case "DBInstanceNotFoundFault":
            return "There’s no database instance \(name ?? "by that identifier")\(place). Check the instance’s identifier and the region."
        case "DBClusterEndpointNotFoundFault":
            return "There’s no cluster endpoint \(name ?? "by that name")\(place). Check the endpoint’s name and the region."
        case "ClusterNotFound":
            return "There’s no Amazon Redshift cluster \(name ?? "by that identifier")\(place). Check the cluster’s identifier and the region."
        case "ClusterSnapshotNotFound":
            return "There’s no cluster snapshot \(name ?? "by that identifier")\(place). Check the snapshot’s identifier and the region."
        case "ResizeNotFound":
            return "The Amazon Redshift cluster" + (name.map { " " + $0 } ?? "") + " has no resize to show or cancel."
        case "CustomDomainAssociationNotFoundFault":
            return "No Amazon Redshift cluster\(place) uses " + (name.map { "the custom domain " + $0 } ?? "that custom domain")
                + ". Check the host name and the region."
        default:
            if action?.hasPrefix("secretsmanager:") == true {
                return "AWS Secrets Manager has no secret \(name ?? "by that name")\(place). Check its name or ARN and the region; a secret in "
                    + "another AWS account needs its full ARN."
            }
            if let action, action.hasPrefix("redshift-serverless:") {
                let thing = Self.serverlessNamespaceActions.contains(action) ? "namespace" : Self.serverlessSnapshotActions.contains(action)
                    ? "snapshot" : "workgroup"
                return "There’s no Redshift Serverless \(thing) \(name ?? "by that name")\(place). Check the \(thing)’s name and the region."
            }
            return "AWS couldn’t find \(name ?? "what the request named")\(place)."
        }
    }

    /// The sentence for a refusal of a federated sign-in, where no AWS keys sign anything: an identity provider’s
    /// sign-in AWS STS refuses, or an IAM Identity Center sign-in that has expired; nil for other errors.
    private var federationSentence: String? {
        guard let action else { return nil }
        if action.hasPrefix("sts:AssumeRoleWith") {
            switch code {
            case "ExpiredToken", "ExpiredTokenException":
                return "The identity provider’s sign-in has expired, so AWS STS refused it. Sign in again."
            case "IDPRejectedClaim", "InvalidIdentityToken":
                return "AWS STS refused the identity provider’s sign-in" + Self.quoted(message) + ". Check that the IAM role trusts this identity "
                    + "provider and that the sign-in is meant for the role."
            case "IDPCommunicationError":
                return "AWS STS couldn’t reach the identity provider to check the sign-in. Try again in a moment."
            default:
                guard isAccessDenied else { return nil }
                return "The IAM role doesn’t let this identity provider’s users take it on" + Self.quoted(message) + ". Ask whoever manages the AWS "
                    + "account to check the role’s trust policy."
            }
        }
        if action.hasPrefix("sso-oauth:") || action.hasPrefix("sso:") {
            guard Self.expiredCodes.contains(code) || ["UnauthorizedException", "InvalidGrantException", "invalid_grant"].contains(code) else { return nil }
            return "The IAM Identity Center sign-in has expired. Sign in again."
        }
        return nil
    }

    /// The sentence for Amazon Redshift’s and Redshift Serverless’s refusals that aren’t about keys or something
    /// missing: no capacity in the region, a name already taken, a quota reached, a workgroup that’s busy; nil for
    /// other errors.
    private var redshiftSentence: String? {
        let place = region.map { " in \($0)" } ?? ""
        switch code {
        case "InsufficientClusterCapacity", "InsufficientCapacityException":
            return "AWS doesn’t have the capacity for that\(place) right now" + Self.quoted(message) + ". Try again later."
        case "ClusterSnapshotAlreadyExists":
            return "There’s already a snapshot \(resourceName.map { "named “\($0)”" } ?? "by that name")\(place). Choose another name."
        case "ClusterSnapshotQuotaExceeded", "NumberOfNodesQuotaExceeded", "NumberOfNodesPerClusterLimitExceeded", "ServiceQuotaExceededException":
            return "That’s more than the AWS account’s quota allows" + Self.quoted(message) + ". Make room, or ask AWS for a higher quota."
        case "ConflictException" where action?.hasPrefix("redshift-serverless:") == true:
            return "Redshift Serverless can’t do that right now" + Self.quoted(message) + ". Wait until the workgroup and its namespace are "
                + "available, then try again."
        default:
            return nil
        }
    }

    /// What the codes of errors PuggleDB finds itself start with.
    static let ownPrefix = "PuggleDB."
    /// Codes for a request dated too far from AWS’s clock.
    private static let clockSkewCodes: Set<String> = ["RequestExpired", "RequestTimeTooSkewed", "RequestInTheFuture"]
    /// Codes for expired temporary credentials.
    private static let expiredCodes: Set<String> = ["ExpiredToken", "ExpiredTokenException", "TokenRefreshRequired"]
    /// Codes for an access key ID AWS doesn’t know.
    private static let unknownKeyCodes: Set<String> = ["InvalidClientTokenId", "UnrecognizedClientException", "InvalidAccessKeyId", "AuthFailure"]
    /// Codes for a signature that doesn’t match: the wrong secret access key.
    private static let wrongSignatureCodes: Set<String> = ["SignatureDoesNotMatch", "InvalidSignatureException", "IncompleteSignature"]
    /// Codes for a permission the keys lack.
    private static let accessDeniedCodes: Set<String> = ["AccessDenied", "AccessDeniedException", "UnauthorizedOperation", "NotAuthorized",
                                                         "AuthorizationError", "UnauthorizedException"]
    /// Codes for throttling, which AWS’s own clients try again after.
    private static let throttlingCodes: Set<String> = ["Throttling", "ThrottlingException", "ThrottledException", "RequestThrottledException",
                                                       "TooManyRequestsException", "ProvisionedThroughputExceededException", "RequestLimitExceeded",
                                                       "BandwidthLimitExceeded", "RequestThrottled", "SlowDown", "PriorRequestNotComplete",
                                                       "EC2ThrottledException"]
    /// Codes for a cluster, instance, endpoint, snapshot, workgroup or secret that isn’t there.
    private static let notFoundCodes: Set<String> = ["DBClusterNotFoundFault", "DBInstanceNotFoundFault", "DBClusterEndpointNotFoundFault",
                                                     "ResourceNotFoundException", "ClusterNotFound", "ClusterSnapshotNotFound", "ResizeNotFound",
                                                     "CustomDomainAssociationNotFoundFault"]
    /// Codes for a cluster or instance that can’t do it in its current state.
    private static let invalidStateCodes: Set<String> = ["InvalidDBClusterStateFault", "InvalidDBInstanceStateFault",
                                                         "InvalidDBClusterEndpointStateFault", "InvalidClusterState"]
    /// Redshift Serverless calls about a namespace, whose missing resource is a namespace.
    private static let serverlessNamespaceActions: Set<String> = ["redshift-serverless:GetNamespace", "redshift-serverless:ListSnapshots",
                                                                  "redshift-serverless:CreateSnapshot"]
    /// Redshift Serverless calls about one snapshot.
    private static let serverlessSnapshotActions: Set<String> = ["redshift-serverless:GetSnapshot"]
    /// Codes for a problem on AWS’s side.
    private static let serverFaultCodes: Set<String> = ["InternalFailure", "InternalError", "InternalServiceError", "ServiceUnavailable",
                                                        "ServiceUnavailableException", "RequestTimeout", "RequestTimeoutException"]

    /// “ (AWS said: “…”)”, or nothing for an empty message.
    private static func quoted(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let short = trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
        return " (AWS said: “\(short)”)"
    }

    /// The text trimmed, ending with a period.
    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        return ".!?…”".contains(last) ? trimmed : trimmed + "."
    }

    // MARK: Reading replies

    /// The error in a reply that isn’t 2xx: the code and message from an XML body (the AWS Query protocol’s
    /// `<ErrorResponse><Error><Code>…`) or a JSON one (`{"__type": "…#Code", "message": "…"}`, or the
    /// `x-amzn-ErrorType` header, or OAuth’s `{"error": "…", "error_description": "…"}` as IAM Identity Center’s OIDC
    /// endpoint sends it), and the request ID from the `x-amzn-RequestId` header or the body. A reply without a code gets
    /// one from its status.
    init(status: Int, headers: [String: String], body: Data, action: String?, region: String?) {
        var code = ""
        var message = ""
        var oauthError: String?
        var requestID = headers["x-amzn-requestid"] ?? headers["x-amz-request-id"]
        let start = body.first { !Character(UnicodeScalar($0)).isWhitespace }
        if start == UInt8(ascii: "<"), let root = AWSXMLElement.parse(body) {
            code = root.first("Code")?.trimmedText ?? ""
            message = root.first("Message")?.trimmedText ?? ""
            if requestID == nil { requestID = (root.first("RequestId") ?? root.first("RequestID"))?.trimmedText }
        } else if start == UInt8(ascii: "{"), let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            code = Self.cleanedCode(object["__type"] as? String ?? object["code"] as? String ?? object["Code"] as? String ?? "")
            message = object["message"] as? String ?? object["Message"] as? String ?? object["error_description"] as? String ?? ""
            oauthError = object["error"] as? String
        }
        if code.isEmpty, let type = headers["x-amzn-errortype"] { code = Self.cleanedCode(type) }
        if code.isEmpty, let oauthError { code = Self.cleanedCode(oauthError) }
        if code.isEmpty { code = Self.code(forStatus: status) }
        self.init(code: code, message: message, requestID: requestID.flatMap { $0.isEmpty ? nil : $0 }, status: status, action: action, region: region)
    }

    /// "ResourceNotFoundException" from "com.amazonaws.secretsmanager#ResourceNotFoundException" or
    /// "ResourceNotFoundException:http://internal.amazon.com/…".
    static func cleanedCode(_ text: String) -> String {
        var code = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let hash = code.lastIndex(of: "#") { code = code[code.index(after: hash)...] }
        if let colon = code.firstIndex(of: ":") { code = code[..<colon] }
        return String(code)
    }

    /// A code for a reply that didn’t give one.
    private static func code(forStatus status: Int) -> String {
        switch status {
        case 403: "AccessDenied"
        case 404: "NotFound"
        case 429: "TooManyRequestsException"
        case 500..<600: "ServiceUnavailable"
        default: "HTTP\(status)"
        }
    }

    /// An error for a reply PuggleDB couldn’t read.
    static func unreadableReply(action: String?, status: Int, region: String?) -> AWSServiceError {
        let call = action.map { " to \($0)" } ?? ""
        return AWSServiceError(code: ownPrefix + "UnreadableReply", message: "AWS’s reply\(call) couldn’t be read.", status: status, action: action,
                               region: region)
    }
}

// MARK: XML

/// An element of an AWS XML reply, with its text and its child elements, as `XMLParser` reads it. The RDS API’s
/// replies and the AWS Query protocol’s errors are read this way.
struct AWSXMLElement: Hashable, Sendable {
    /// The element’s name without any namespace prefix: "DBCluster".
    var name: String
    /// The element’s own text (an element with children has only the whitespace between them).
    var text: String
    /// The child elements, in order.
    var children: [AWSXMLElement]

    init(name: String, text: String = "", children: [AWSXMLElement] = []) {
        self.name = name
        self.text = text
        self.children = children
    }

    /// The text without the whitespace around it.
    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The first child named `name`.
    func child(_ name: String) -> AWSXMLElement? {
        children.first { $0.name == name }
    }

    /// The trimmed text of the first child named `name`; nil when there’s no such child or it’s empty.
    func string(_ name: String) -> String? {
        guard let text = child(name)?.trimmedText, !text.isEmpty else { return nil }
        return text
    }

    /// The first child named `name` as a whole number; nil when it’s missing or not a number.
    func int(_ name: String) -> Int? {
        string(name).flatMap { Int($0) ?? Double($0).map { Int($0) } }
    }

    /// The first child named `name` as a number with a fraction (`0.5`); nil when it’s missing or not a number.
    func double(_ name: String) -> Double? {
        string(name).flatMap { Double($0) }
    }

    /// The first child named `name` as a yes or no (`true`/`false`); nil when it’s missing.
    func bool(_ name: String) -> Bool? {
        string(name).map { $0.lowercased() == "true" || $0 == "1" }
    }

    /// The items of the list in the first child named `name`, whatever the items are called (`<member>`,
    /// `<DBCluster>`); empty when there’s no such child.
    func items(_ name: String) -> [AWSXMLElement] {
        child(name)?.children ?? []
    }

    /// The first element named `name` here or below, depth first.
    func first(_ name: String) -> AWSXMLElement? {
        if self.name == name { return self }
        for child in children {
            if let found = child.first(name) { return found }
        }
        return nil
    }

    /// The document’s root element; nil when `data` isn’t well-formed XML. External entities are never fetched.
    static func parse(_ data: Data) -> AWSXMLElement? {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        let builder = Builder()
        parser.delegate = builder
        guard parser.parse() else { return nil }
        return builder.root
    }

    /// Builds the element tree as the parser reads it.
    private final class Builder: NSObject, XMLParserDelegate {
        /// The document’s root, once its end tag is read.
        var root: AWSXMLElement?
        /// The elements open now, the innermost last.
        private var stack: [AWSXMLElement] = []

        /// Opens an element.
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            stack.append(AWSXMLElement(name: name))
        }

        /// Adds text to the innermost open element.
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += string
        }

        /// Adds a CDATA section’s text to the innermost open element.
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard !stack.isEmpty else { return }
            stack[stack.count - 1].text += String(decoding: CDATABlock, as: UTF8.self)
        }

        /// Closes the innermost element, adding it to its parent (or making it the root).
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = stack.popLast() else { return }
            if stack.isEmpty {
                root = element
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }
    }
}
