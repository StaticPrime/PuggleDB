import AuroraStandIn
import CryptoKit
import Foundation
import os
import PuggleDBKit

/// The local Redshift stand-in's Amazon S3: buckets of objects kept in memory. The fake AWS endpoint serves them
/// path-style (`RedshiftStandInS3API`), and the fronts' COPY and UNLOAD read and write them.
///
/// It starts with two buckets in the account's region:
/// - `puggledb-test-data`, empty, which the test keys and the COPY role (`…/puggledb-copy`) may read and write;
/// - `puggledb-private`, which refuses everyone, so a test can see S3's Access Denied.
///
/// Tests put and read objects here directly, or over HTTP with the test keys.
public final class RedshiftStandInS3Store: Sendable {
    /// One object, as S3 keeps it.
    public struct Object: Sendable, Hashable {
        public var data: Data
        public var lastModified: Date
        /// The ETag S3 gives it, quotes included: the MD5 of its bytes in hex.
        public var etag: String
        public var contentType: String
        /// Its user metadata (`x-amz-meta-…`), by name in lower case without the prefix.
        public var metadata: [String: String]

        public init(data: Data, lastModified: Date = Date(), contentType: String = "binary/octet-stream", metadata: [String: String] = [:]) {
            self.data = data
            self.lastModified = lastModified
            etag = "\"" + Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
            self.contentType = contentType
            self.metadata = metadata
        }
    }

    /// Who reads or writes, as the buckets see them.
    enum Principal: Sendable, Hashable {
        /// The IAM user the test keys belong to.
        case testUser
        /// A session of the role with this name.
        case role(String)
    }

    /// One page of a bucket's listing.
    struct Listing: Sendable {
        var objects: [(key: String, object: Object)] = []
        var commonPrefixes: [String] = []
        /// Where the next page starts when there's one: after this key, or after every key under this common prefix.
        var next: Marker?
    }

    /// Where a listing goes on from.
    enum Marker: Sendable, Hashable {
        /// After this key.
        case key(String)
        /// After every key that starts with this common prefix.
        case commonPrefix(String)
    }

    private struct Bucket: Sendable {
        var created: Date
        var objects: [String: Object] = [:]
    }

    /// The bucket tests keep their objects in, which COPY and UNLOAD may read and write.
    public static let testBucket = "puggledb-test-data"
    /// The bucket that refuses everyone.
    public static let privateBucket = "puggledb-private"
    /// Where tests keep their objects: "s3://puggledb-test-data/puggledb/".
    public static let testLocation = "s3://\(testBucket)/puggledb/"

    private let buckets: OSAllocatedUnfairLock<[String: Bucket]>
    /// Whether every role session gets in where the test user does (the DynamoDB stand-in's roles), not only the COPY
    /// role's.
    package let admitsEveryRole: Bool

    /// A store holding the two buckets, empty, made a month before `date`.
    public convenience init(at date: Date = Date()) {
        self.init(at: date, admitsEveryRole: false)
    }

    /// A store holding the two buckets, empty, made a month before `date`, that lets every role session in with
    /// `admitsEveryRole`.
    package init(at date: Date = Date(), admitsEveryRole: Bool) {
        let created = date.addingTimeInterval(-30 * 86_400)
        buckets = OSAllocatedUnfairLock(initialState: [Self.testBucket: Bucket(created: created), Self.privateBucket: Bucket(created: created)])
        self.admitsEveryRole = admitsEveryRole
    }

    // MARK: Objects

    /// The buckets' names, in S3's order.
    public var bucketNames: [String] {
        buckets.withLock { Array($0.keys) }.sorted(by: Self.precedes)
    }

    /// Whether there's a bucket named `name`.
    public func hasBucket(_ name: String) -> Bool {
        buckets.withLock { $0[name] != nil }
    }

    /// When a bucket was made; nil when there's no such bucket.
    func creationDate(of bucket: String) -> Date? {
        buckets.withLock { $0[bucket]?.created }
    }

    /// Stores `data` as `key` in `bucket`, replacing what was there. Returns the object, or nil (storing nothing) when
    /// there's no such bucket.
    @discardableResult
    public func put(_ data: Data, bucket: String, key: String, contentType: String = "binary/octet-stream", metadata: [String: String] = [:],
                    at date: Date = Date()) -> Object? {
        let object = Object(data: data, lastModified: date, contentType: contentType, metadata: metadata)
        return buckets.withLock { buckets in
            guard buckets[bucket] != nil else { return nil }
            buckets[bucket]?.objects[key] = object
            return object
        }
    }

    /// The object `key` in `bucket`; nil when there's none.
    public func object(bucket: String, key: String) -> Object? {
        buckets.withLock { $0[bucket]?.objects[key] }
    }

    /// Deletes `key` from `bucket`. Returns whether it was there.
    @discardableResult
    public func delete(bucket: String, key: String) -> Bool {
        buckets.withLock { $0[bucket]?.objects.removeValue(forKey: key) != nil }
    }

    /// The keys in `bucket` that start with `prefix`, in S3's order (by their UTF-8 bytes); empty when there's no such
    /// bucket.
    public func keys(bucket: String, prefix: String = "") -> [String] {
        buckets.withLock { $0[bucket]?.objects.keys.filter { $0.hasPrefix(prefix) } ?? [] }.sorted(by: Self.precedes)
    }

    /// The bytes at an `s3://bucket/key` location; nil when there's nothing there.
    public func data(at location: String) -> Data? {
        guard let (bucket, key) = Self.split(location) else { return nil }
        return object(bucket: bucket, key: key)?.data
    }

    /// Stores `data` at an `s3://bucket/key` location. Returns false, storing nothing, for a location that isn't one or
    /// names a bucket that doesn't exist.
    @discardableResult
    public func put(_ data: Data, at location: String, contentType: String = "binary/octet-stream") -> Bool {
        guard let (bucket, key) = Self.split(location), !key.isEmpty else { return false }
        return put(data, bucket: bucket, key: key, contentType: contentType) != nil
    }

    /// The bucket and key of an `s3://bucket/key` location (the key may be empty, or a prefix); nil for anything else.
    public static func split(_ location: String) -> (bucket: String, key: String)? {
        guard location.lowercased().hasPrefix("s3://") else { return nil }
        let rest = location.dropFirst(5)
        guard let slash = rest.firstIndex(of: "/") else { return rest.isEmpty ? nil : (String(rest), "") }
        let bucket = String(rest[..<slash])
        return bucket.isEmpty ? nil : (bucket, String(rest[rest.index(after: slash)...]))
    }

    /// The store's bucket a virtual-hosted request names in its `Host` (`puggledb-test-data.s3.us-east-1.amazonaws.com`,
    /// and its `s3-fips`, `s3.dualstack` and `s3.amazonaws.com` forms); nil for any other host, so a request to S3's own
    /// name or the stand-in's address stays path-style, and for a bucket the store doesn't have.
    package func virtualHostedBucket(_ host: String?) -> String? {
        guard let bucket = Self.bucket(inHost: host), hasBucket(bucket) else { return nil }
        return bucket
    }

    /// The bucket an Amazon S3 virtual-hosted host name starts with: what comes before its last `s3` or `s3-fips` label,
    /// under AWS's domains, without the port; nil for S3's own names and every other host.
    package static func bucket(inHost host: String?) -> String? {
        guard var name = host?.lowercased(), !name.hasPrefix("[") else { return nil }
        if let colon = name.lastIndex(of: ":") { name = String(name[..<colon]) }
        guard name.hasSuffix(".amazonaws.com") || name.hasSuffix(".amazonaws.com.cn") else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard let s3 = labels.indices.last(where: { $0 > 0 && (labels[$0] == "s3" || labels[$0] == "s3-fips") }) else { return nil }
        let bucket = labels[..<s3].joined(separator: ".")
        return bucket.isEmpty ? nil : bucket
    }

    /// One page of `bucket`'s keys that start with `prefix`, after `marker` and `startAfter`, holding at most `limit`
    /// keys and common prefixes together. With a `delimiter`, keys whose rest after the prefix holds it are rolled up
    /// into one common prefix each, up to and including the delimiter. Nil when there's no such bucket.
    func list(bucket: String, prefix: String = "", delimiter: String? = nil, startAfter: String? = nil, marker: Marker? = nil,
              limit: Int = 1000) -> Listing? {
        guard let objects = buckets.withLock({ $0[bucket]?.objects }) else { return nil }
        var listing = Listing()
        var count = 0
        var lastItem: Marker?
        for key in objects.keys.filter({ $0.hasPrefix(prefix) }).sorted(by: Self.precedes) {
            if let startAfter, !Self.precedes(startAfter, key) { continue }
            switch marker {
            case .key(let after)? where !Self.precedes(after, key): continue
            // The keys under a common prefix sit together in S3's order.
            case .commonPrefix(let rolled)? where key.hasPrefix(rolled) || !Self.precedes(rolled, key): continue
            default: break
            }
            var rolledUp: String?
            if let delimiter, !delimiter.isEmpty, let range = key.dropFirst(prefix.count).range(of: delimiter) {
                rolledUp = prefix + key.dropFirst(prefix.count)[..<range.upperBound]
            }
            if let rolledUp, lastItem == .commonPrefix(rolledUp) { continue }
            // One more item than the page holds: the listing is truncated after the last one shown.
            guard count < limit else {
                listing.next = lastItem
                break
            }
            count += 1
            if let rolledUp {
                listing.commonPrefixes.append(rolledUp)
                lastItem = .commonPrefix(rolledUp)
            } else if let object = objects[key] {
                listing.objects.append((key, object))
                lastItem = .key(key)
            }
        }
        return listing
    }

    /// S3's order of keys: by their UTF-8 bytes.
    static func precedes(_ first: String, _ second: String) -> Bool {
        first.utf8.lexicographicallyPrecedes(second.utf8)
    }

    // MARK: Access

    /// Whether `principal` may read and write the objects of `bucket`. Nobody gets into the private bucket. The test
    /// user gets into the others, and so does the COPY role; any other role gets into none.
    static func allows(_ principal: Principal, bucket: String) -> Bool {
        guard bucket != privateBucket else { return false }
        switch principal {
        case .testUser: return true
        case .role(let name): return name == RedshiftStandInAWSSessions.copyRoleName
        }
    }

    /// Whether `principal` may read and write the objects of `bucket` in this store: as `allows` says, or for any role
    /// when the store admits every role.
    func admits(_ principal: Principal, bucket: String) -> Bool {
        Self.allows(principal, bucket: bucket) || (admitsEveryRole && bucket != Self.privateBucket)
    }
}

/// An error in Amazon S3's shape: `<Error><Code/><Message/>…<RequestId/><HostId/></Error>`, with the elements an error
/// names besides (`Key`, `BucketName`, `Region`).
struct RedshiftStandInS3Error: Error, Sendable {
    var code: String
    var message: String
    var status: Int
    var fields: [(name: String, value: String)] = []

    static func noSuchBucket(_ bucket: String) -> Self {
        RedshiftStandInS3Error(code: "NoSuchBucket", message: "The specified bucket does not exist", status: 404, fields: [("BucketName", bucket)])
    }

    static func noSuchKey(_ key: String) -> Self {
        RedshiftStandInS3Error(code: "NoSuchKey", message: "The specified key does not exist.", status: 404, fields: [("Key", key)])
    }

    static let accessDenied = RedshiftStandInS3Error(code: "AccessDenied", message: "Access Denied", status: 403)

    static func notImplemented(_ what: String) -> Self {
        RedshiftStandInS3Error(code: "NotImplemented", message: "The local Redshift stand-in's Amazon S3 doesn't support \(what).", status: 501)
    }
}

/// Amazon S3's Signature Version 4. It differs from the other services' in two ways: each path segment is
/// percent-encoded once rather than twice, and the payload's hash is whatever `x-amz-content-sha256` says, which may be
/// `UNSIGNED-PAYLOAD` (https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html).
enum RedshiftStandInS3Signature {
    /// The canonical request: the method, the path with each segment encoded once, the query encoded and sorted, the
    /// headers given (names in lower case, values trimmed with runs of spaces made one, sorted by name), their names,
    /// and the payload's hash. `path` and the query are as decoded.
    static func canonicalRequest(method: String, path: String, query: [(name: String, value: String)], headers: [(name: String, value: String)],
                                 payloadHash: String) -> String {
        let canonicalPath = path.isEmpty ? "/" : path.split(separator: "/", omittingEmptySubsequences: false).map { encode(String($0)) }.joined(separator: "/")
        let encodedQuery: [(name: String, value: String)] = query.map { (encode($0.name), encode($0.value)) }
        let sortedQuery = encodedQuery.sorted { first, second in first.name == second.name ? first.value < second.value : first.name < second.name }
        let canonicalQuery = sortedQuery.map { $0.name + "=" + $0.value }.joined(separator: "&")
        var values: [String: [String]] = [:]
        for header in headers {
            let value = header.value.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            values[header.name.lowercased(), default: []].append(value)
        }
        let names = values.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(values[$0, default: []].joined(separator: ","))\n" }.joined()
        return [method.uppercased(), canonicalPath, canonicalQuery, canonicalHeaders, names.joined(separator: ";"), payloadHash].joined(separator: "\n")
    }

    /// The signature, in lower-case hex, of `canonicalRequest` made at `amzDate` ("20130524T000000Z") for `region`.
    static func signature(_ canonicalRequest: String, secretAccessKey: String, amzDate: String, region: String, service: String = "s3") -> String {
        let day = String(amzDate.prefix(8))
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let toSign = ["AWS4-HMAC-SHA256", amzDate, scope, hex(SHA256.hash(data: Data(canonicalRequest.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data("AWS4\(secretAccessKey)".utf8))
        for part in [day, region, service, "aws4_request"] {
            key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)))
        }
        return hex(HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: key))
    }

    /// The `Authorization` header for a request signed with `credentials`: what tests and tools that speak S3 send.
    static func authorization(method: String, path: String, query: [(name: String, value: String)] = [], headers: [(name: String, value: String)],
                              payloadHash: String, credentials: AWSCredentials, region: String, amzDate: String) -> String {
        let canonical = canonicalRequest(method: method, path: path, query: query, headers: headers, payloadHash: payloadHash)
        let names = Set(headers.map { $0.name.lowercased() }).sorted().joined(separator: ";")
        let signature = signature(canonical, secretAccessKey: credentials.secretAccessKey, amzDate: amzDate, region: region)
        return "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(amzDate.prefix(8))/\(region)/s3/aws4_request, SignedHeaders=\(names), Signature=\(signature)"
    }

    /// RFC 3986's encoding with upper-case hex: everything but ASCII letters, digits and `-._~`.
    static func encode(_ text: String) -> String {
        var encoded = ""
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                encoded.append(Character(Unicode.Scalar(byte)))
            default:
                encoded += String(format: "%%%02X", byte)
            }
        }
        return encoded
    }

    /// Whether two signatures are the same, compared in time that doesn't depend on where they differ.
    static func matches(_ first: String, _ second: String) -> Bool {
        let (left, right) = (Array(first.utf8), Array(second.utf8))
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A SHA-256 digest in lower-case hex.
    static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Amazon S3's REST API over the stand-in's store, path-style (`/bucket/key`), as far as COPY, UNLOAD and a path
/// picker need it: ListBuckets, ListObjectsV2 (prefix, delimiter, continuation, start-after, url encoding), GetObject
/// (with a byte range), PutObject, HeadObject, DeleteObject, HeadBucket and GetBucketLocation. A request whose `Host`
/// names one of the store's buckets (`puggledb-test-data.s3.us-east-1.amazonaws.com`, as AWS's names reach the
/// stand-in through a proxy or a tunnel) is virtual-hosted: the bucket comes from the host and the key is the whole
/// path.
///
/// Requests are checked with S3's Signature Version 4 against the test keys and the role sessions AWS STS gave out:
/// `x-amz-content-sha256` is required, as S3 requires it, and is either the body's SHA-256 or `UNSIGNED-PAYLOAD`. The
/// `host` signed may be S3's own (`s3.us-east-1.amazonaws.com`, which PuggleDB signs for whatever address it sends
/// to) or the address the request came to. Errors come in S3's XML, with S3's codes.
package struct RedshiftStandInS3API: Sendable {
    let configuration: RedshiftStandInConfiguration
    let store: RedshiftStandInS3Store
    let sessions: RedshiftStandInAWSSessions

    /// S3's XML namespace.
    static let namespace = "http://s3.amazonaws.com/doc/2006-03-01/"
    /// The query parameters a listing reads.
    private static let listingParameters: Set<String> = ["list-type", "prefix", "delimiter", "max-keys", "continuation-token", "start-after",
                                                         "encoding-type", "fetch-owner"]
    /// The query parameters an object's GET or HEAD may carry that change nothing here.
    private static let objectParameters: Set<String> = ["response-content-type", "response-content-language", "response-expires",
                                                        "response-cache-control", "response-content-disposition", "response-content-encoding",
                                                        "x-id"]

    /// Whether a request is S3's: signed for s3, or not signed and naming one of the store's buckets first in its path.
    func claims(_ request: StandInHTTPServer.Request) -> Bool {
        if let service = RedshiftStandInAWSRouter.service(of: request) { return service == "s3" }
        guard request.header("X-Amz-Target") == nil, let first = request.path.split(separator: "/").first else { return false }
        return store.hasBucket(String(first).removingPercentEncoding ?? String(first))
    }

    /// The operation's name, for the record, and S3's reply.
    func answer(_ request: StandInHTTPServer.Request, requestID: String, at date: Date) -> (action: String, response: StandInHTTPServer.Response) {
        guard let path = request.path.removingPercentEncoding else {
            let error = RedshiftStandInS3Error(code: "InvalidURI", message: "Couldn't parse the specified URI.", status: 400)
            return ("", errorReply(error, request: request, requestID: requestID))
        }
        let (bucket, key) = Self.address(path: path, virtualHostedBucket: store.virtualHostedBucket(request.header("Host")))
        let action = Self.action(request, bucket: bucket, key: key)
        do throws(RedshiftStandInS3Error) {
            let caller = try verify(request, path: path, bucket: bucket, at: date)
            let response: StandInHTTPServer.Response
            switch (bucket, key) {
            case (nil, _):
                guard request.method == "GET" else { throw RedshiftStandInS3Error(code: "MethodNotAllowed", message: "The specified method is not allowed against this resource.", status: 405) }
                response = listBuckets(requestID: requestID)
            case (let bucket?, nil):
                response = try bucketRequest(request, action: action, bucket: bucket, caller: caller, requestID: requestID)
            case (let bucket?, let key?):
                response = try objectRequest(request, action: action, bucket: bucket, key: key, caller: caller, requestID: requestID, at: date)
            }
            return (action, response)
        } catch {
            return (action, errorReply(error, request: request, requestID: requestID))
        }
    }

    /// The bucket and key a request's decoded path names: path-style, the bucket first and the key after it; for a
    /// virtual-hosted request, `virtualHostedBucket` and the whole path as the key. Nil for what the path doesn't name.
    package static func address(path: String, virtualHostedBucket: String?) -> (bucket: String?, key: String?) {
        let trimmed = path.drop { $0 == "/" }
        if let virtualHostedBucket { return (virtualHostedBucket, trimmed.isEmpty ? nil : String(trimmed)) }
        let bucket = trimmed.isEmpty ? nil : String(trimmed.prefix { $0 != "/" })
        let key = bucket.flatMap { name -> String? in
            let rest = trimmed.dropFirst(name.count)
            return rest.count > 1 ? String(rest.dropFirst()) : nil
        }
        return (bucket, key)
    }

    /// The operation a request asks for, as S3 names it.
    package static func action(_ request: StandInHTTPServer.Request, bucket: String?, key: String?) -> String {
        let names = Set(request.query.map(\.name))
        switch (request.method, bucket, key) {
        case ("GET", nil, _): return "ListBuckets"
        case ("GET", _?, nil):
            if names.contains("location") { return "GetBucketLocation" }
            return request.query.contains { $0.name == "list-type" && $0.value == "2" } ? "ListObjectsV2" : "ListObjects"
        case ("HEAD", _?, nil): return "HeadBucket"
        case ("PUT", _?, nil): return "CreateBucket"
        case ("DELETE", _?, nil): return "DeleteBucket"
        case ("GET", _?, _?): return "GetObject"
        case ("PUT", _?, _?): return request.header("x-amz-copy-source") != nil ? "CopyObject" : "PutObject"
        case ("HEAD", _?, _?): return "HeadObject"
        case ("DELETE", _?, _?): return "DeleteObject"
        default: return ""
        }
    }

    // MARK: Signature

    /// Checks the request's signature and says who signed it.
    private func verify(_ request: StandInHTTPServer.Request, path: String, bucket: String?, at date: Date) throws(RedshiftStandInS3Error)
        -> RedshiftStandInS3Store.Principal {
        guard let authorization = request.header("Authorization") else { throw .accessDenied }
        let algorithm = "AWS4-HMAC-SHA256 "
        guard authorization.hasPrefix(algorithm) else {
            throw RedshiftStandInS3Error(code: "InvalidArgument", message: "Unsupported Authorization Type", status: 400)
        }
        var parts: [String: String] = [:]
        for piece in authorization.dropFirst(algorithm.count).split(separator: ",") {
            let pair = piece.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { parts[String(pair[0])] = String(pair[1]) }
        }
        let malformed = RedshiftStandInS3Error(code: "AuthorizationHeaderMalformed", message: "The authorization header is malformed; the Credential is mal-formed; expecting \"<YOUR-AKID>/YYYYMMDD/REGION/SERVICE/aws4_request\".", status: 400)
        guard let credential = parts["Credential"], let signedHeaders = parts["SignedHeaders"], let signature = parts["Signature"] else { throw malformed }
        let scope = credential.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard scope.count == 5, scope[3] == "s3", scope[4] == "aws4_request" else { throw malformed }
        let region = scope[2]
        if bucket != nil, region != configuration.region {
            throw RedshiftStandInS3Error(code: "AuthorizationHeaderMalformed",
                                         message: "The authorization header is malformed; the region '\(region)' is wrong; expecting '\(configuration.region)'",
                                         status: 400, fields: [("Region", configuration.region)])
        }
        let token = request.header("X-Amz-Security-Token")
        let secret: String
        let principal: RedshiftStandInS3Store.Principal
        if scope[0] == configuration.accessKeyID, token == nil {
            secret = configuration.secretAccessKey
            principal = .testUser
        } else if let session = sessions.session(scope[0]) {
            guard let token, token == session.credentials.sessionToken else {
                throw RedshiftStandInS3Error(code: "InvalidToken", message: "The provided token is malformed or otherwise invalid.", status: 400)
            }
            guard date < session.expiration else {
                throw RedshiftStandInS3Error(code: "ExpiredToken", message: "The provided token has expired.", status: 400)
            }
            secret = session.credentials.secretAccessKey
            principal = .role(session.caller.roleName ?? session.caller.name)
        } else {
            throw RedshiftStandInS3Error(code: "InvalidAccessKeyId", message: "The AWS Access Key Id you provided does not exist in our records.", status: 403,
                                         fields: [("AWSAccessKeyId", scope[0])])
        }
        guard let stamp = request.header("X-Amz-Date"), let signedAt = AWSRequestSignature.date(fromAMZDate: stamp) else {
            throw RedshiftStandInS3Error(code: "AccessDenied", message: "AWS authentication requires a valid Date or x-amz-date header", status: 403)
        }
        guard abs(date.timeIntervalSince(signedAt)) <= 15 * 60 else {
            throw RedshiftStandInS3Error(code: "RequestTimeTooSkewed", message: "The difference between the request time and the current time is too large.",
                                         status: 403, fields: [("RequestTime", stamp), ("ServerTime", RedshiftStandInAWSFormat.isoSeconds(date))])
        }
        guard let payloadHash = request.header("x-amz-content-sha256") else {
            throw RedshiftStandInS3Error(code: "InvalidRequest", message: "Missing required header for this request: x-amz-content-sha256", status: 400)
        }
        if payloadHash.hasPrefix("STREAMING-") { throw .notImplemented("aws-chunked uploads (\(payloadHash))") }
        guard payloadHash == "UNSIGNED-PAYLOAD" || (payloadHash.count == 64 && payloadHash.allSatisfy(\.isHexDigit)) else {
            throw RedshiftStandInS3Error(code: "InvalidArgument", message: "x-amz-content-sha256 must be UNSIGNED-PAYLOAD, STREAMING-AWS4-HMAC-SHA256-PAYLOAD, or a valid sha256 value.", status: 400)
        }
        let names = signedHeaders.split(separator: ";").map { String($0).lowercased() }
        var hosts = [AWSServiceEndpoints.realHost(service: "s3", region: region)]
        if region == "us-east-1" { hosts.append("s3.amazonaws.com") }
        if let sent = request.header("Host"), !hosts.contains(sent) { hosts.append(sent) }
        for host in hosts {
            var headers: [(name: String, value: String)] = []
            for name in names {
                if name == "host" {
                    headers.append(("host", host))
                } else if let value = request.header(name) {
                    headers.append((name, value))
                } else {
                    throw RedshiftStandInS3Error(code: "AccessDenied", message: "There were headers present in the request which were not signed", status: 403)
                }
            }
            let canonical = RedshiftStandInS3Signature.canonicalRequest(method: request.method, path: path, query: request.query, headers: headers,
                                                                        payloadHash: payloadHash)
            let expected = RedshiftStandInS3Signature.signature(canonical, secretAccessKey: secret, amzDate: stamp, region: region)
            if RedshiftStandInS3Signature.matches(expected, signature.lowercased()) {
                if payloadHash != "UNSIGNED-PAYLOAD", payloadHash.lowercased() != RedshiftStandInS3Signature.hex(SHA256.hash(data: request.body)) {
                    throw RedshiftStandInS3Error(code: "XAmzContentSHA256Mismatch", message: "The provided 'x-amz-content-sha256' header does not match what was computed.",
                                                 status: 400, fields: [("ClientComputedContentSHA256", payloadHash),
                                                                       ("S3ComputedContentSHA256", RedshiftStandInS3Signature.hex(SHA256.hash(data: request.body)))])
                }
                return principal
            }
        }
        throw RedshiftStandInS3Error(code: "SignatureDoesNotMatch",
                                     message: "The request signature we calculated does not match the signature you provided. Check your key and signing method.",
                                     status: 403, fields: [("AWSAccessKeyId", scope[0])])
    }

    // MARK: Buckets

    /// ListBuckets: every bucket, whoever asks.
    private func listBuckets(requestID: String) -> StandInHTTPServer.Response {
        var xml = StandInXML()
        xml.open("ListAllMyBucketsResult", namespace: Self.namespace)
        xml.group("Owner") { owner in
            owner.element("ID", ownerID)
            owner.element("DisplayName", RedshiftStandInAWSNames.testUserName)
        }
        xml.group("Buckets") { list in
            for name in store.bucketNames {
                list.group("Bucket") { item in
                    item.element("Name", name)
                    item.element("CreationDate", store.creationDate(of: name).map(RedshiftStandInAWSFormat.iso))
                }
            }
        }
        xml.close("ListAllMyBucketsResult")
        return reply(xml, requestID: requestID)
    }

    /// A request for a bucket itself: listing it, HeadBucket, GetBucketLocation.
    private func bucketRequest(_ request: StandInHTTPServer.Request, action: String, bucket: String, caller: RedshiftStandInS3Store.Principal,
                               requestID: String) throws(RedshiftStandInS3Error) -> StandInHTTPServer.Response {
        guard store.hasBucket(bucket) else { throw .noSuchBucket(bucket) }
        switch action {
        case "HeadBucket":
            guard store.admits(caller, bucket: bucket) else { throw .accessDenied }
            return StandInHTTPServer.Response(status: 200, headers: headers(requestID) + [("x-amz-bucket-region", configuration.region)])
        case "GetBucketLocation":
            // us-east-1 is an empty constraint.
            guard store.admits(caller, bucket: bucket) else { throw .accessDenied }
            let region = configuration.region == "us-east-1" ? "" : StandInXML.escape(configuration.region)
            let text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<LocationConstraint xmlns=\"\(Self.namespace)\">\(region)</LocationConstraint>"
            return StandInHTTPServer.Response(status: 200, headers: [("Content-Type", "application/xml")] + headers(requestID), body: Data(text.utf8))
        case "ListObjectsV2":
            guard store.admits(caller, bucket: bucket) else { throw .accessDenied }
            return try listObjects(request, bucket: bucket, requestID: requestID)
        case "ListObjects":
            throw .notImplemented("ListObjects (version 1); send list-type=2 for ListObjectsV2")
        default:
            throw .notImplemented(action.isEmpty ? "\(request.method) on a bucket" : action)
        }
    }

    /// ListObjectsV2.
    private func listObjects(_ request: StandInHTTPServer.Request, bucket: String, requestID: String) throws(RedshiftStandInS3Error) -> StandInHTTPServer.Response {
        let parameters = RedshiftStandInQueryParameters(request.query)
        if let unknown = request.query.first(where: { !Self.listingParameters.contains($0.name) }) {
            throw .notImplemented("the \(unknown.name) parameter of ListObjectsV2")
        }
        let prefix = parameters.string("prefix") ?? ""
        let delimiter = parameters.string("delimiter").flatMap { $0.isEmpty ? nil : $0 }
        let startAfter = parameters.string("start-after").flatMap { $0.isEmpty ? nil : $0 }
        var limit = 1000
        if let text = parameters.string("max-keys") {
            guard let value = Int(text), value >= 0 else {
                throw RedshiftStandInS3Error(code: "InvalidArgument", message: "Provided max-keys not an integer or within integer range", status: 400,
                                             fields: [("ArgumentName", "max-keys"), ("ArgumentValue", text)])
            }
            limit = min(value, 1000)
        }
        let encodingType = parameters.string("encoding-type")
        if let encodingType, encodingType != "url" {
            throw RedshiftStandInS3Error(code: "InvalidArgument", message: "Invalid Encoding Method specified in Request", status: 400,
                                         fields: [("ArgumentName", "encoding-type"), ("ArgumentValue", encodingType)])
        }
        let token = parameters.string("continuation-token")
        var marker: RedshiftStandInS3Store.Marker?
        if let token {
            guard let decoded = Data(base64Encoded: token).map({ String(decoding: $0, as: UTF8.self) }), decoded.count > 1 else {
                throw RedshiftStandInS3Error(code: "InvalidArgument", message: "The continuation token provided is incorrect", status: 400,
                                             fields: [("ArgumentName", "continuation-token")])
            }
            marker = decoded.hasPrefix("p") ? .commonPrefix(String(decoded.dropFirst())) : .key(String(decoded.dropFirst()))
        }
        guard let listing = store.list(bucket: bucket, prefix: prefix, delimiter: delimiter, startAfter: startAfter, marker: marker, limit: limit) else {
            throw .noSuchBucket(bucket)
        }
        let fetchOwner = parameters.string("fetch-owner") == "true"
        func shown(_ text: String) -> String { encodingType == nil ? text : RedshiftStandInS3Signature.encode(text).replacingOccurrences(of: "%2F", with: "/") }
        var xml = StandInXML()
        xml.open("ListBucketResult", namespace: Self.namespace)
        xml.element("Name", bucket)
        xml.element("Prefix", shown(prefix))
        if let startAfter { xml.element("StartAfter", shown(startAfter)) }
        xml.element("KeyCount", listing.objects.count + listing.commonPrefixes.count)
        xml.element("MaxKeys", limit)
        if let delimiter { xml.element("Delimiter", shown(delimiter)) }
        xml.element("IsTruncated", listing.next != nil)
        if let token { xml.element("ContinuationToken", token) }
        if let next = listing.next {
            let text: String
            switch next {
            case .key(let key): text = "k" + key
            case .commonPrefix(let rolled): text = "p" + rolled
            }
            xml.element("NextContinuationToken", Data(text.utf8).base64EncodedString())
        }
        if encodingType != nil { xml.element("EncodingType", "url") }
        for (key, object) in listing.objects {
            xml.group("Contents") { item in
                item.element("Key", shown(key))
                item.element("LastModified", RedshiftStandInAWSFormat.iso(object.lastModified))
                item.element("ETag", object.etag)
                item.element("Size", object.data.count)
                if fetchOwner {
                    item.group("Owner") { owner in
                        owner.element("ID", ownerID)
                        owner.element("DisplayName", RedshiftStandInAWSNames.testUserName)
                    }
                }
                item.element("StorageClass", "STANDARD")
            }
        }
        for rolled in listing.commonPrefixes {
            xml.group("CommonPrefixes") { $0.element("Prefix", shown(rolled)) }
        }
        xml.close("ListBucketResult")
        return reply(xml, requestID: requestID)
    }

    // MARK: Objects

    /// GetObject, PutObject, HeadObject and DeleteObject.
    private func objectRequest(_ request: StandInHTTPServer.Request, action: String, bucket: String, key: String, caller: RedshiftStandInS3Store.Principal,
                               requestID: String, at date: Date) throws(RedshiftStandInS3Error) -> StandInHTTPServer.Response {
        guard store.hasBucket(bucket) else { throw .noSuchBucket(bucket) }
        guard ["GetObject", "PutObject", "HeadObject", "DeleteObject"].contains(action) else {
            throw .notImplemented(action.isEmpty ? "\(request.method) on an object" : action)
        }
        if let unknown = request.query.first(where: { !Self.objectParameters.contains($0.name) }) {
            throw .notImplemented("the \(unknown.name) parameter of \(action)")
        }
        guard store.admits(caller, bucket: bucket) else { throw .accessDenied }
        switch action {
        case "PutObject":
            if let md5 = request.header("Content-MD5") {
                guard let sent = Data(base64Encoded: md5), sent == Data(Insecure.MD5.hash(data: request.body)) else {
                    throw RedshiftStandInS3Error(code: "BadDigest", message: "The Content-MD5 you specified did not match what we received.", status: 400)
                }
            }
            var metadata: [String: String] = [:]
            for header in request.headers where header.name.lowercased().hasPrefix("x-amz-meta-") {
                metadata[String(header.name.lowercased().dropFirst("x-amz-meta-".count))] = header.value
            }
            guard let object = store.put(request.body, bucket: bucket, key: key, contentType: request.header("Content-Type") ?? "binary/octet-stream",
                                         metadata: metadata, at: date) else { throw .noSuchBucket(bucket) }
            return StandInHTTPServer.Response(status: 200, headers: headers(requestID) + [("ETag", object.etag)])
        case "DeleteObject":
            store.delete(bucket: bucket, key: key)
            return StandInHTTPServer.Response(status: 204, headers: headers(requestID))
        default:
            guard let object = store.object(bucket: bucket, key: key) else { throw .noSuchKey(key) }
            var sent = headers(requestID) + [("Content-Type", object.contentType), ("ETag", object.etag), ("Accept-Ranges", "bytes"),
                                             ("Last-Modified", StandInHTTPServer.httpDate(object.lastModified))]
            sent += object.metadata.keys.sorted().map { ("x-amz-meta-" + $0, object.metadata[$0] ?? "") }
            let size = object.data.count
            var body = object.data
            var status = 200
            if let range = request.header("Range") {
                switch Self.byteRange(range, size: size) {
                case .whole:
                    break
                case .part(let bounds):
                    body = object.data.subdata(in: bounds)
                    status = 206
                    sent.append(("Content-Range", "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(size)"))
                case .unsatisfiable:
                    throw RedshiftStandInS3Error(code: "InvalidRange", message: "The requested range is not satisfiable", status: 416,
                                                 fields: [("RangeRequested", range), ("ActualObjectSize", String(size))])
                }
            }
            if action == "HeadObject" {
                return StandInHTTPServer.Response(status: status, headers: sent + [("Content-Length", String(body.count))])
            }
            return StandInHTTPServer.Response(status: status, headers: sent, body: body)
        }
    }

    /// What a `Range` header asks of an object.
    enum ByteRange: Sendable, Equatable {
        /// The whole object: a form S3 doesn't take (several ranges, or one it can't read) gets it all, as S3 sends it.
        case whole
        case part(Range<Int>)
        /// A range that starts past the end (or a suffix of an empty object): 416.
        case unsatisfiable
    }

    /// The bytes a `Range` header (`bytes=0-9`, `bytes=5-`, `bytes=-3`) asks for of an object of `size` bytes.
    static func byteRange(_ header: String, size: Int) -> ByteRange {
        let text = header.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("bytes="), !text.contains(",") else { return .whole }
        let spec = text.dropFirst("bytes=".count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard spec.count == 2 else { return .whole }
        if spec[0].isEmpty {
            guard let suffix = Int(spec[1]), suffix > 0 else { return .whole }
            return size > 0 ? .part(max(0, size - suffix)..<size) : .unsatisfiable
        }
        guard let start = Int(spec[0]), start >= 0 else { return .whole }
        guard start < size else { return .unsatisfiable }
        guard !spec[1].isEmpty else { return .part(start..<size) }
        guard let end = Int(spec[1]), end >= start else { return .whole }
        return .part(start..<min(end + 1, size))
    }

    // MARK: Replies

    /// The canonical user ID S3 gives the account's owner.
    private var ownerID: String {
        RedshiftStandInS3Signature.hex(SHA256.hash(data: Data(("owner|" + configuration.account).utf8)))
    }

    /// The headers every reply carries: S3's request ID (16 upper-case hex digits) and extended request ID.
    private func headers(_ requestID: String) -> [(name: String, value: String)] {
        [("x-amz-request-id", Self.shortID(requestID)), ("x-amz-id-2", Self.hostID(requestID))]
    }

    static func shortID(_ requestID: String) -> String {
        String(requestID.uppercased().filter(\.isHexDigit).prefix(16))
    }

    static func hostID(_ requestID: String) -> String {
        Data(SHA256.hash(data: Data(("host|" + requestID).utf8))).base64EncodedString()
    }

    private func reply(_ xml: StandInXML, requestID: String) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: 200, headers: [("Content-Type", "application/xml")] + headers(requestID), body: Data(xml.text.utf8))
    }

    /// An error in S3's XML; a HEAD request's has no body, as S3 sends it.
    private func errorReply(_ error: RedshiftStandInS3Error, request: StandInHTTPServer.Request, requestID: String) -> StandInHTTPServer.Response {
        guard request.method != "HEAD" else { return StandInHTTPServer.Response(status: error.status, headers: headers(requestID)) }
        var xml = StandInXML()
        xml.open("Error")
        xml.element("Code", error.code)
        xml.element("Message", error.message)
        for field in error.fields { xml.element(field.name, field.value) }
        xml.element("RequestId", Self.shortID(requestID))
        xml.element("HostId", Self.hostID(requestID))
        xml.close("Error")
        return StandInHTTPServer.Response(status: error.status, headers: [("Content-Type", "application/xml")] + headers(requestID), body: Data(xml.text.utf8))
    }
}
