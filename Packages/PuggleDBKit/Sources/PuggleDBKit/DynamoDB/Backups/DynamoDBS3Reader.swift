import CryptoKit
import Foundation

/// A place in Amazon S3: a bucket, and a key or a key prefix in it.
public struct DynamoDBS3Location: Hashable, Sendable, Codable {
    public var bucket: String
    /// The key or prefix, without a leading slash; empty for the whole bucket.
    public var key: String

    public init(bucket: String, key: String = "") {
        self.bucket = bucket
        self.key = key.hasPrefix("/") ? String(key.dropFirst()) : key
    }

    /// A location typed as `s3://bucket/prefix` or `bucket/prefix`; nil for text that names no bucket.
    public init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.lowercased().hasPrefix("s3://") { rest = rest.dropFirst(5) }
        let bucket = rest.prefix { $0 != "/" }
        guard !bucket.isEmpty else { return nil }
        self.init(bucket: String(bucket), key: String(rest.dropFirst(bucket.count + 1)))
    }

    /// `s3://bucket/key`.
    public var url: String { "s3://\(bucket)/\(key)" }

    /// The same bucket with `name` after this key, as a folder: `s3://b/exports/` + `AWSDynamoDB/…`.
    public func appending(_ name: String) -> DynamoDBS3Location {
        guard !key.isEmpty else { return DynamoDBS3Location(bucket: bucket, key: name) }
        return DynamoDBS3Location(bucket: bucket, key: (key.hasSuffix("/") ? key : key + "/") + name)
    }

    /// What's wrong with a bucket's name by Amazon S3's rules (3 to 63 lower-case letters, digits, dots and hyphens,
    /// starting and ending with a letter or digit), or nil.
    public static func problem(withBucket bucket: String) -> String? {
        guard (3...63).contains(bucket.count) else { return "A bucket’s name is 3 to 63 characters long." }
        let allowed = bucket.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" }
        guard allowed else { return "A bucket’s name has only lower-case letters, digits, dots (.) and hyphens (-)." }
        guard let first = bucket.unicodeScalars.first, let last = bucket.unicodeScalars.last,
              CharacterSet.alphanumerics.contains(first), CharacterSet.alphanumerics.contains(last) else {
            return "A bucket’s name starts and ends with a letter or a digit."
        }
        return nil
    }
}

/// An object ListObjectsV2 lists.
public struct DynamoDBS3Object: Hashable, Sendable, Identifiable {
    public var key: String
    public var size: Int
    public var lastModified: Date?
    public var eTag: String?

    public init(key: String, size: Int = 0, lastModified: Date? = nil, eTag: String? = nil) {
        self.key = key
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
    }

    public var id: String { key }
}

/// A page of ListObjectsV2.
public struct DynamoDBS3ListPage: Hashable, Sendable {
    public var objects: [DynamoDBS3Object]
    /// The "folders" under the prefix, when a delimiter was given.
    public var commonPrefixes: [String]
    /// Where the next page starts; nil on the last page.
    public var nextContinuationToken: String?

    public init(objects: [DynamoDBS3Object] = [], commonPrefixes: [String] = [], nextContinuationToken: String? = nil) {
        self.objects = objects
        self.commonPrefixes = commonPrefixes
        self.nextContinuationToken = nextContinuationToken
    }
}

/// Reads objects from Amazon S3 with a DynamoDB connection's keys, over its transport: the export manifests and data
/// files that ExportTableToPointInTime writes, and the folders an import reads. Only GetObject and ListObjectsV2 are
/// sent, both GET requests with no body.
///
/// The host comes from the connection's endpoints (`client.endpoint(for: .s3)`), so FIPS, dual-stack, the SSH tunnel's
/// name for a host and the test hook's address come out as they do for DynamoDB. A bucket goes in front of the host
/// (`bucket.s3.us-east-1.amazonaws.com`) when its name allows and the request goes to the real host, and in the path
/// otherwise (`/bucket/key`). Each request is signed with Signature Version 4 for "s3", with `x-amz-content-sha256`.
///
/// A bucket in another region answers with the region it's in (`x-amz-bucket-region`, or `<Region>` in the error), and
/// the request is sent again there, once. Throttling and faults on AWS's side are tried again with the connection's
/// waits; keys AWS refuses are fetched again once.
public struct DynamoDBS3Reader: Sendable {
    /// The operation names the exchange sees.
    public static let getObject = "GetObject"
    public static let listObjectsV2 = "ListObjectsV2"

    /// The connection's client: its profile, keys, transport and retry rules.
    public let client: DynamoDBClient
    /// The regions buckets were found in, by bucket.
    private let bucketRegions = LockedValue<[String: String]>([:])

    public init(client: DynamoDBClient) {
        self.client = client
    }

    /// The SHA-256 of an empty body, which every request here has.
    static let emptyPayloadHash = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()

    // MARK: Reading

    /// One page of the objects under `location`'s key. Throws `DynamoDBError` with Amazon S3's code (NoSuchBucket,
    /// AccessDenied…) and `DatabaseError.configuration` for a connection with no Amazon S3 (DynamoDB local).
    public func list(_ location: DynamoDBS3Location, delimiter: String? = nil, continuationToken: String? = nil,
                     maxKeys: Int? = nil) async throws -> DynamoDBS3ListPage {
        var query: [(name: String, value: String)] = [("list-type", "2")]
        if !location.key.isEmpty { query.append(("prefix", location.key)) }
        if let delimiter { query.append(("delimiter", delimiter)) }
        if let continuationToken { query.append(("continuation-token", continuationToken)) }
        if let maxKeys { query.append(("max-keys", String(maxKeys))) }
        let data = try await get(bucket: location.bucket, key: "", query: query, operation: Self.listObjectsV2)
        guard let root = AWSXMLElement.parse(data), root.name == "ListBucketResult" else {
            throw DynamoDBError.unreadableReply(service: .s3, operation: Self.listObjectsV2, region: nil, status: 200, detail: "it isn’t a listing.")
        }
        let objects = root.children.filter { $0.name == "Contents" }.map { entry in
            DynamoDBS3Object(key: entry.string("Key") ?? "", size: entry.int("Size") ?? 0, lastModified: entry.string("LastModified").flatMap(Self.date),
                             eTag: entry.string("ETag")?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        let prefixes = root.children.filter { $0.name == "CommonPrefixes" }.compactMap { $0.string("Prefix") }
        let token = root.bool("IsTruncated") == true ? root.string("NextContinuationToken") : nil
        return DynamoDBS3ListPage(objects: objects, commonPrefixes: prefixes, nextContinuationToken: token)
    }

    /// Every object under `location`'s key, up to `limit`.
    public func listAll(_ location: DynamoDBS3Location, limit: Int = 10_000) async throws -> [DynamoDBS3Object] {
        var objects: [DynamoDBS3Object] = []
        var token: String?
        repeat {
            let page = try await list(location, continuationToken: token)
            objects += page.objects
            token = page.nextContinuationToken
        } while token != nil && objects.count < limit
        return Array(objects.prefix(limit))
    }

    /// The object at `location`, whole. Throws `DynamoDBError` (NoSuchKey, AccessDenied…).
    public func object(_ location: DynamoDBS3Location) async throws -> Data {
        try await get(bucket: location.bucket, key: location.key, query: [], operation: Self.getObject)
    }

    // MARK: Sending

    /// A GET of `key` (empty for the bucket itself) in `bucket`, in the bucket's region once it's known.
    func get(bucket: String, key: String, query: [(name: String, value: String)], operation: String) async throws -> Data {
        guard client.profile.deployment != .local else {
            throw DatabaseError.configuration(message: "DynamoDB local has no Amazon S3, so PuggleDB can’t read s3://\(bucket)/\(key) through it.")
        }
        var region = bucketRegions.value[bucket] ?? client.profile.effectiveRegion
        var movedRegion = false
        while true {
            do {
                return try await deliver(bucket: bucket, key: key, query: query, operation: operation, region: region)
            } catch let error as DynamoDBError {
                guard !movedRegion, let elsewhere = Self.bucketRegion(in: error), elsewhere != region else { throw error }
                movedRegion = true
                region = elsewhere
                bucketRegions.withLock { $0[bucket] = elsewhere }
            }
        }
    }

    /// One request, tried again as the connection's rules say.
    private func deliver(bucket: String, key: String, query: [(name: String, value: String)], operation: String, region: String) async throws -> Data {
        let regional = DynamoDBTransferRegions.client(client, inRegion: region)
        var attempt = 1
        var refetchedKeys = false
        while true {
            try Task.checkCancellation()
            let keys = try await client.credentials.credentials()
            let endpoint = try await regional.endpoint(for: .s3)
            let (request, exchange) = signedRequest(endpoint: endpoint, bucket: bucket, key: key, query: query, operation: operation, keys: keys)
            let failure: DynamoDBError
            do {
                let reply = try await client.transport.transfer(request, exchangeRequest: exchange)
                if (200..<300).contains(reply.status) { return reply.body }
                failure = Self.error(status: reply.status, headers: reply.headers, body: reply.body, operation: operation, region: endpoint.signingRegion)
            } catch let unreachable as DynamoDBTransport.Unreachable {
                failure = .unreachable(unreachable.description, host: unreachable.host, isTransient: unreachable.isTransient, service: .s3,
                                       operation: operation, region: endpoint.signingRegion)
                guard unreachable.isTransient else { throw failure }
            }
            if failure.isCredentialFailure, !refetchedKeys {
                refetchedKeys = true
                await client.credentials.refused()
                continue
            }
            guard failure.isRetryable || failure.code == "SlowDown", attempt < client.retryPolicy.maxAttempts else { throw failure }
            try await client.sleep(client.retryPolicy.delay(afterAttempt: attempt, throttled: failure.isThrottling || failure.code == "SlowDown"))
            attempt += 1
        }
    }

    /// The signed GET, and the same as the exchange sees it.
    func signedRequest(endpoint: DynamoDBEndpoint, bucket: String, key: String, query: [(name: String, value: String)], operation: String,
                       keys: AWSCredentials) -> (URLRequest, DynamoDBExchangeRequest) {
        let date = client.now()
        let routed = client.transport.routed(endpoint.url)
        let realHost = routed == endpoint.url && endpoint.url.host?.lowercased() == endpoint.signedHost.lowercased()
        let virtualHosted = realHost && Self.isVirtualHostable(bucket)
        let path = virtualHosted ? "/" + key : "/" + bucket + (key.isEmpty ? "" : "/" + key)
        let signedHost: String
        var components = URLComponents(url: routed, resolvingAgainstBaseURL: false) ?? URLComponents()
        if virtualHosted {
            signedHost = bucket + "." + endpoint.signedHost
            components.host = bucket + "." + (components.host ?? endpoint.signedHost)
        } else {
            signedHost = routed == endpoint.url ? endpoint.signedHost : DynamoDBEndpoints.hostHeader(of: routed)
        }
        let basePath = components.percentEncodedPath.hasSuffix("/") ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = basePath + path.split(separator: "/", omittingEmptySubsequences: false)
            .map { PercentEncoding.encode(String($0)) }.joined(separator: "/")
        components.percentEncodedQuery = query.isEmpty ? nil
            : query.map { PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value) }.joined(separator: "&")
        let url = components.url ?? routed

        var headers: [(name: String, value: String)] = [
            ("accept-encoding", "identity"),
            ("host", signedHost),
            ("x-amz-content-sha256", Self.emptyPayloadHash),
            ("x-amz-date", AWSSignatureV4.amzDate(date)),
        ]
        if let token = keys.sessionToken, !token.isEmpty { headers.append(("x-amz-security-token", token)) }
        let toSign = AWSSignatureV4.Request(method: "GET", path: basePath.removingPercentEncoding.map { $0 + path } ?? path, query: query,
                                            headers: headers)
        let scope = AWSSignatureV4.Scope(date: date, region: endpoint.signingRegion, service: endpoint.signingName)
        let authorization = AWSSignatureV4.authorization(for: toSign, accessKeyID: keys.accessKeyID, secretAccessKey: keys.secretAccessKey, scope: scope)

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: TimeInterval(max(1, client.profile.requestTimeoutSeconds)))
        request.httpMethod = "GET"
        var sent: [String: String] = [:]
        for header in headers where header.name != "host" {
            request.setValue(header.value, forHTTPHeaderField: header.name)
            sent[header.name] = header.value
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("PuggleDB", forHTTPHeaderField: "User-Agent")
        sent["authorization"] = authorization
        sent["user-agent"] = "PuggleDB"
        sent["host"] = signedHost
        let exchange = DynamoDBExchangeRequest(service: .s3, operation: operation,
                                               target: Self.exchangeTarget(operation: operation, bucket: bucket, key: key, query: query), url: url,
                                               headers: sent, body: Data())
        return (request, exchange)
    }

    /// What an exchange (the made-up account) sees as an Amazon S3 request's target, since S3 sends no `X-Amz-Target`:
    /// the operation, then the bucket and key, then the query, whichever way the URL names the bucket:
    /// "GetObject pug-exports/exports/manifest-summary.json", "ListObjectsV2 pug-exports/?list-type=2&prefix=exports%2F".
    public static func exchangeTarget(operation: String, bucket: String, key: String, query: [(name: String, value: String)]) -> String {
        let encoded = query.map { PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value) }.joined(separator: "&")
        return operation + " " + bucket + "/" + key + (encoded.isEmpty ? "" : "?" + encoded)
    }

    // MARK: Replies

    /// Whether a bucket can go in front of the host: a name that's a valid host label, without dots (which TLS
    /// certificates for `*.s3.…` don't cover).
    static func isVirtualHostable(_ bucket: String) -> Bool {
        DynamoDBS3Location.problem(withBucket: bucket) == nil && !bucket.contains(".") && !bucket.contains("--")
    }

    /// Amazon S3's XML error as a `DynamoDBError`: its code and message, the request's ID and the region named.
    static func error(status: Int, headers: [String: String], body: Data, operation: String, region: String?) -> DynamoDBError {
        let root = AWSXMLElement.parse(body)
        var code = root?.string("Code") ?? ""
        if code.isEmpty {
            code = switch status {
            case 301: "PermanentRedirect"
            case 403: "AccessDenied"
            case 404: operation == getObject ? "NoSuchKey" : "NoSuchBucket"
            case 503: "SlowDown"
            case 500..<600: "InternalError"
            default: "HTTP\(status)"
            }
        }
        var message = root?.string("Message") ?? ""
        let bucketRegion = headers["x-amz-bucket-region"] ?? root?.string("Region")
        if let bucketRegion, message.isEmpty || code == "PermanentRedirect" || code == "AuthorizationHeaderMalformed" {
            message = (message.isEmpty ? "" : message + " ") + "The bucket is in \(bucketRegion)."
        }
        if message.isEmpty, code == "NoSuchKey" { message = "The object isn’t there." }
        if message.isEmpty, code == "NoSuchBucket" { message = "The bucket isn’t there." }
        let requestID = root?.string("RequestId") ?? headers["x-amz-request-id"]
        return DynamoDBError(code: code, message: message, status: status, requestID: requestID, service: .s3, operation: operation, region: region,
                             body: body)
    }

    /// The region an error says the bucket is in, when it's a bucket elsewhere.
    static func bucketRegion(in error: DynamoDBError) -> String? {
        guard error.service == .s3, [301, 307, 400, 403].contains(error.status) || error.code == "PermanentRedirect" else { return nil }
        let root = error.body.flatMap(AWSXMLElement.parse)
        if let region = root?.string("Region"), error.code == "AuthorizationHeaderMalformed" || error.code == "PermanentRedirect" {
            return region.lowercased()
        }
        guard let range = error.message.range(of: "The bucket is in ") else { return nil }
        let region = error.message[range.upperBound...].prefix { $0 != "." }
        return region.isEmpty ? nil : String(region).lowercased()
    }

    /// ListObjectsV2's times: ISO 8601, with or without fractions of a second.
    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

/// Requests in another region of the same connection.
enum DynamoDBTransferRegions {
    /// The client of the same connection in `region`: the same keys and transport, with requests signed for and sent to
    /// the region's endpoints. DynamoDB local and a custom endpoint have one region, so they stay as they are.
    static func client(_ client: DynamoDBClient, inRegion region: String) -> DynamoDBClient {
        let region = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard client.profile.deployment == .aws || client.profile.deployment == .dax, !region.isEmpty,
              region != client.profile.effectiveRegion else { return client }
        var moved = client.profile
        moved.region = region
        if moved.usesFIPS, !DynamoDBEndpoints.fipsRegions.contains(region) { moved.usesFIPS = false }
        var regional = DynamoDBClient(profile: moved, credentials: client.credentials, transport: client.transport)
        regional.retryPolicy = client.retryPolicy
        regional.now = client.now
        regional.sleep = client.sleep
        return regional
    }
}
