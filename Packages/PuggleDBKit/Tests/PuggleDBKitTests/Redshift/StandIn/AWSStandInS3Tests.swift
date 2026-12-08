import AuroraStandIn
import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The local Redshift stand-in's Amazon S3: its store, its path-style REST API and S3's Signature Version 4.
@Suite("Redshift stand-in AWS: Amazon S3", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSS3Tests {
    typealias Support = RedshiftStandInAWSTestSupport

    static let copyRole = "arn:aws:iam::123456789012:role/puggledb-copy"
    static let samlRole = "arn:aws:iam::123456789012:role/puggledb-saml"
    static let bucket = RedshiftStandInS3Store.testBucket

    /// Sends a path-style S3 request to the stand-in as an S3 client sends it: to the endpoint, signed for S3's own host
    /// (`s3.us-east-1.amazonaws.com`) with `credentials` (the test keys unless given). The payload is signed by its
    /// SHA-256, with PuggleDB's own signer, unless `unsignedPayload` says UNSIGNED-PAYLOAD; `payloadHash` sends another
    /// hash, `omit` leaves headers out after signing, and `sign: false` sends no signature at all.
    static func s3(_ standIn: RedshiftStandInAWS, _ method: String, _ path: String, query: [(name: String, value: String)] = [], body: Data = Data(),
                   headers extra: [(name: String, value: String)] = [], credentials: AWSCredentials? = nil, unsignedPayload: Bool = false,
                   payloadHash: String? = nil, region: String? = nil, omit: Set<String> = [], sign: Bool = true) async throws -> Support.Reply {
        try await s3(at: standIn.endpoints.awsURL, method, path, query: query, body: body, headers: extra, credentials: credentials ?? standIn.configuration.credentials,
                     unsignedPayload: unsignedPayload, payloadHash: payloadHash, region: region ?? standIn.configuration.region, omit: omit, sign: sign)
    }

    /// The same, to the fake AWS endpoint at `awsURL`.
    static func s3(at awsURL: String, _ method: String, _ path: String, query: [(name: String, value: String)] = [], body: Data = Data(),
                   headers extra: [(name: String, value: String)] = [], credentials: AWSCredentials, unsignedPayload: Bool = false,
                   payloadHash: String? = nil, region: String, omit: Set<String> = [], sign: Bool = true) async throws -> Support.Reply {
        let date = Date()
        let amzDate = AWSRequestSignature.amzDate(date)
        let hash = unsignedPayload ? "UNSIGNED-PAYLOAD" : RedshiftStandInS3Signature.hex(SHA256.hash(data: body))
        var headers = extra + [("x-amz-date", amzDate), ("x-amz-content-sha256", payloadHash ?? hash)]
        if let token = credentials.sessionToken { headers.append(("x-amz-security-token", token)) }
        var sent = Dictionary(headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        if sign {
            let signed = [("host", AWSServiceEndpoints.realHost(service: "s3", region: region))] + headers
            if unsignedPayload || payloadHash != nil {
                sent["Authorization"] = RedshiftStandInS3Signature.authorization(method: method, path: path, query: query, headers: signed,
                                                                                 payloadHash: payloadHash ?? hash, credentials: credentials, region: region,
                                                                                 amzDate: amzDate)
            } else {
                sent["Authorization"] = AWSRequestSignature.authorization(method: method, path: path, query: query, headers: signed, body: body,
                                                                          credentials: credentials, region: region, service: "s3", date: date)
            }
        }
        for name in omit { sent[name] = nil }
        let encodedPath = path.split(separator: "/", omittingEmptySubsequences: false).map { RedshiftStandInS3Signature.encode(String($0)) }
            .joined(separator: "/")
        let encodedQuery = query.map { RedshiftStandInS3Signature.encode($0.name) + "=" + RedshiftStandInS3Signature.encode($0.value) }.joined(separator: "&")
        return try await Support.send(awsURL + encodedPath + (encodedQuery.isEmpty ? "" : "?" + encodedQuery), method: method,
                                      headers: sent, body: body.isEmpty ? nil : body)
    }

    /// The text of every `<name>` element in `xml`, in order, entities decoded.
    static func values(_ name: String, in xml: String) -> [String] {
        var values: [String] = []
        var rest = xml[...]
        while let open = rest.range(of: "<\(name)>"), let close = rest[open.upperBound...].range(of: "</\(name)>") {
            values.append(String(rest[open.upperBound..<close.lowerBound]).replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&"))
            rest = rest[close.upperBound...]
        }
        return values
    }

    @Test("AWS's own Signature Version 4 examples for S3 come out as AWS works them out: a GET of an object with a byte range, a PUT of an object whose name holds a dollar sign (encoded once), and a listing by max-keys and prefix (https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html): catches a check that signs S3 as the other services")
    func awsExamples() {
        let secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let host = ("host", "examplebucket.s3.amazonaws.com")
        let date = ("x-amz-date", "20130524T000000Z")
        let get = RedshiftStandInS3Signature.canonicalRequest(method: "GET", path: "/test.txt", query: [],
                                                              headers: [host, ("range", "bytes=0-9"), ("x-amz-content-sha256", empty), date], payloadHash: empty)
        #expect(RedshiftStandInS3Signature.hex(SHA256.hash(data: Data(get.utf8))) == "7344ae5b7ee6c3e7e6b0fe0640412a37625d1fbfff95c48bbb2dc43964946972")
        #expect(RedshiftStandInS3Signature.signature(get, secretAccessKey: secret, amzDate: "20130524T000000Z", region: "us-east-1")
                == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        let body = RedshiftStandInS3Signature.hex(SHA256.hash(data: Data("Welcome to Amazon S3.".utf8)))
        let put = RedshiftStandInS3Signature.canonicalRequest(method: "PUT", path: "/test$file.text", query: [],
                                                              headers: [("date", "Fri, 24 May 2013 00:00:00 GMT"), host, ("x-amz-content-sha256", body), date,
                                                                        ("x-amz-storage-class", "REDUCED_REDUNDANCY")], payloadHash: body)
        #expect(put.split(separator: "\n")[1] == "/test%24file.text")
        #expect(RedshiftStandInS3Signature.signature(put, secretAccessKey: secret, amzDate: "20130524T000000Z", region: "us-east-1")
                == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
        let list = RedshiftStandInS3Signature.canonicalRequest(method: "GET", path: "/", query: [("prefix", "J"), ("max-keys", "2")],
                                                               headers: [host, ("x-amz-content-sha256", empty), date], payloadHash: empty)
        #expect(RedshiftStandInS3Signature.signature(list, secretAccessKey: secret, amzDate: "20130524T000000Z", region: "us-east-1")
                == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
    }

    @Test("The store starts with the test bucket, empty, and the private one; tests put and read objects by bucket and key or by s3:// location, list keys in S3's byte order and delete them; the JSON line and rs-run.sh's variables carry the test location and the COPY role: catches tests that can't seed or read S3")
    func store() async throws {
        try await Support.withStandIn { standIn, host in
            let store = host.objectStore
            #expect(store.bucketNames == ["puggledb-private", "puggledb-test-data"])
            #expect(store.keys(bucket: Self.bucket).isEmpty)
            #expect(store.put(Data("a".utf8), at: "s3://puggledb-test-data/puggledb/Zeta.csv"))
            #expect(store.put(Data("b".utf8), at: "s3://puggledb-test-data/puggledb/alpha.csv"))
            #expect(store.put(Data("é".utf8), bucket: Self.bucket, key: "puggledb/éclair.csv")?.etag == "\"" + Insecure.MD5.hash(data: Data("é".utf8))
                .map { String(format: "%02x", $0) }.joined() + "\"")
            #expect(!store.put(Data("x".utf8), at: "s3://no-such-bucket/x"))
            #expect(!store.put(Data("x".utf8), at: "https://puggledb-test-data/x"))
            #expect(store.keys(bucket: Self.bucket, prefix: "puggledb/") == ["puggledb/Zeta.csv", "puggledb/alpha.csv", "puggledb/éclair.csv"])
            #expect(store.data(at: "s3://puggledb-test-data/puggledb/alpha.csv") == Data("b".utf8))
            #expect(store.delete(bucket: Self.bucket, key: "puggledb/alpha.csv") && !store.delete(bucket: Self.bucket, key: "puggledb/alpha.csv"))
            #expect(store.data(at: "s3://puggledb-test-data/puggledb/alpha.csv") == nil)
            #expect(RedshiftStandInS3Store.split("s3://puggledb-test-data/a/b") ?? ("", "") == ("puggledb-test-data", "a/b"))
            #expect(RedshiftStandInS3Store.split("s3://puggledb-test-data") ?? ("", "x") == ("puggledb-test-data", ""))
            #expect(standIn.endpoints.s3Location == "s3://puggledb-test-data/puggledb/" && standIn.endpoints.copyRoleARN == Self.copyRole)
            #expect(standIn.endpoints.environment["PUGGLEDB_LIVE_REDSHIFT_S3"] == "s3://puggledb-test-data/puggledb/")
            #expect(standIn.endpoints.environment["PUGGLEDB_LIVE_REDSHIFT_COPY_ROLE"] == Self.copyRole)
            let line = try JSONEncoder().encode(standIn.endpoints)
            let decoded = try JSONDecoder().decode(RedshiftStandInAWSEndpoints.self, from: line)
            #expect(decoded.s3Location == standIn.endpoints.s3Location && decoded.copyRoleARN == Self.copyRole)
        }
    }

    @Test("Objects go in and come out over S3's REST API with the test keys: PutObject's ETag is the body's MD5, HeadObject and GetObject give it back (a byte range as 206), ListObjectsV2 pages by prefix, delimiter and continuation token, ListBuckets lists both buckets, DeleteObject removes the object, and each call is an s3 event: catches an object store a client can't use")
    func objects() async throws {
        try await Support.withStandIn { standIn, host in
            let body = Data("id|note\n1|one\n".utf8)
            let put = try await Self.s3(standIn, "PUT", "/\(Self.bucket)/puggledb/rows one.txt", body: body,
                                        headers: [("Content-Type", "text/plain"), ("x-amz-meta-origin", "tests")])
            let md5 = "\"" + Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined() + "\""
            #expect(put.status == 200 && put.headers["etag"] == md5 && put.headers["x-amz-request-id"]?.count == 16)
            #expect(host.objectStore.object(bucket: Self.bucket, key: "puggledb/rows one.txt")?.metadata == ["origin": "tests"])
            let head = try await Self.s3(standIn, "HEAD", "/\(Self.bucket)/puggledb/rows one.txt")
            #expect(head.status == 200 && head.headers["content-length"] == String(body.count) && head.headers["etag"] == md5 && head.body.isEmpty)
            #expect(head.headers["content-type"] == "text/plain" && head.headers["x-amz-meta-origin"] == "tests")
            let get = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/rows one.txt")
            #expect(get.status == 200 && get.body == body && get.headers["last-modified"] != nil)
            let range = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/rows one.txt", headers: [("Range", "bytes=3-6")])
            #expect(range.status == 206 && range.text == "note" && range.headers["content-range"] == "bytes 3-6/\(body.count)")
            for key in ["puggledb/a/1.csv", "puggledb/a/2.csv", "puggledb/b/1.csv", "puggledb/c.csv", "puggledb/status=open/0000_part_00", "other/x.csv"] {
                host.objectStore.put(Data(key.utf8), bucket: Self.bucket, key: key)
            }
            let all = try await Self.s3(standIn, "GET", "/\(Self.bucket)", query: [("list-type", "2"), ("prefix", "puggledb/")])
            #expect(all.status == 200 && Self.values("Key", in: all.text) == ["puggledb/a/1.csv", "puggledb/a/2.csv", "puggledb/b/1.csv", "puggledb/c.csv",
                                                                             "puggledb/rows one.txt", "puggledb/status=open/0000_part_00"])
            #expect(Self.values("KeyCount", in: all.text) == ["6"] && Self.values("IsTruncated", in: all.text) == ["false"])
            #expect(Self.values("ETag", in: all.text).contains(md5) && Self.values("Size", in: all.text).contains(String(body.count)))
            // A page of two at a time, rolled up by "/": the common prefixes count as one each.
            var seen: [String] = []
            var token: String?
            var pages = 0
            repeat {
                var query = [("list-type", "2"), ("prefix", "puggledb/"), ("delimiter", "/"), ("max-keys", "2")]
                if let token { query.append(("continuation-token", token)) }
                let page = try await Self.s3(standIn, "GET", "/\(Self.bucket)", query: query)
                #expect(page.status == 200)
                seen += Self.values("Prefix", in: page.text).filter { $0 != "puggledb/" } + Self.values("Key", in: page.text)
                token = Self.values("NextContinuationToken", in: page.text).first
                pages += 1
            } while token != nil && pages < 10
            #expect(pages == 3)
            #expect(seen.sorted() == ["puggledb/a/", "puggledb/b/", "puggledb/c.csv", "puggledb/rows one.txt", "puggledb/status=open/"])
            let encoded = try await Self.s3(standIn, "GET", "/\(Self.bucket)", query: [("list-type", "2"), ("prefix", "puggledb/rows"), ("encoding-type", "url")])
            #expect(Self.values("Key", in: encoded.text) == ["puggledb/rows%20one.txt"])
            let after = try await Self.s3(standIn, "GET", "/\(Self.bucket)", query: [("list-type", "2"), ("prefix", "puggledb/"), ("start-after", "puggledb/c.csv")])
            #expect(Self.values("Key", in: after.text) == ["puggledb/rows one.txt", "puggledb/status=open/0000_part_00"])
            let buckets = try await Self.s3(standIn, "GET", "/")
            #expect(buckets.status == 200 && Self.values("Name", in: buckets.text) == ["puggledb-private", "puggledb-test-data"])
            let delete = try await Self.s3(standIn, "DELETE", "/\(Self.bucket)/puggledb/rows one.txt")
            #expect(delete.status == 204 && host.objectStore.object(bucket: Self.bucket, key: "puggledb/rows one.txt") == nil)
            let gone = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/rows one.txt")
            #expect(gone.status == 404 && Self.values("Code", in: gone.text) == ["NoSuchKey"] && Self.values("Key", in: gone.text) == ["puggledb/rows one.txt"])
            #expect(Self.values("Message", in: gone.text) == ["The specified key does not exist."])
            let requests = await Support.requests(host)
            #expect(Array(requests.prefix(4)) == ["s3 PutObject 200", "s3 HeadObject 200", "s3 GetObject 200", "s3 GetObject 206"])
            #expect(requests.suffix(3) == ["s3 ListBuckets 200", "s3 DeleteObject 204", "s3 GetObject 404"])
            #expect(requests.filter { $0 == "s3 ListObjectsV2 200" }.count == 6)
        }
    }

    @Test("UNSIGNED-PAYLOAD is taken; a body that doesn't match its x-amz-content-sha256, no x-amz-content-sha256, a wrong secret, an unknown key, no signature at all and a signature for another region are each refused with S3's code and status: catches an S3 that takes any request")
    func signatures() async throws {
        try await Support.withStandIn { standIn, host in
            let path = "/\(Self.bucket)/puggledb/signed.csv"
            let unsigned = try await Self.s3(standIn, "PUT", path, body: Data("1,2\n".utf8), unsignedPayload: true)
            #expect(unsigned.status == 200 && host.objectStore.object(bucket: Self.bucket, key: "puggledb/signed.csv")?.data == Data("1,2\n".utf8))
            let mismatch = try await Self.s3(standIn, "PUT", path, body: Data("changed".utf8), payloadHash: RedshiftStandInS3Signature.hex(SHA256.hash(data: Data("other".utf8))))
            #expect(mismatch.status == 400 && Self.values("Code", in: mismatch.text) == ["XAmzContentSHA256Mismatch"])
            #expect(host.objectStore.object(bucket: Self.bucket, key: "puggledb/signed.csv")?.data == Data("1,2\n".utf8))
            let missing = try await Self.s3(standIn, "GET", path, omit: ["x-amz-content-sha256"])
            #expect(missing.status == 400 && Self.values("Code", in: missing.text) == ["InvalidRequest"])
            #expect(Self.values("Message", in: missing.text) == ["Missing required header for this request: x-amz-content-sha256"])
            let wrongSecret = try await Self.s3(standIn, "GET", path,
                                                credentials: AWSCredentials(accessKeyID: standIn.configuration.accessKeyID, secretAccessKey: "not-the-secret"))
            #expect(wrongSecret.status == 403 && Self.values("Code", in: wrongSecret.text) == ["SignatureDoesNotMatch"])
            let unknown = try await Self.s3(standIn, "GET", path, credentials: AWSCredentials(accessKeyID: "AKIAPUGGLEDBUNKNOWN1", secretAccessKey: "x"))
            #expect(unknown.status == 403 && Self.values("Code", in: unknown.text) == ["InvalidAccessKeyId"])
            let anonymous = try await Self.s3(standIn, "GET", path, sign: false)
            #expect(anonymous.status == 403 && Self.values("Code", in: anonymous.text) == ["AccessDenied"])
            let elsewhere = try await Self.s3(standIn, "GET", path, region: "eu-west-1")
            #expect(elsewhere.status == 400 && Self.values("Code", in: elsewhere.text) == ["AuthorizationHeaderMalformed"]
                    && Self.values("Region", in: elsewhere.text) == ["us-east-1"])
            #expect(Array(await Support.requests(host).suffix(6)) == ["s3 PutObject 400", "s3 GetObject 400", "s3 GetObject 403", "s3 GetObject 403",
                                                                      "s3 GetObject 403", "s3 GetObject 400"])
        }
    }

    @Test("The private bucket refuses the test keys with Access Denied, a bucket that doesn't exist is NoSuchBucket, a HEAD of a missing key is a bare 404, a version 1 listing isn't played; the COPY role's session reads and writes the test bucket while another role's session is refused: catches Access Denied never tried")
    func access() async throws {
        try await Support.withStandIn { standIn, host in
            let denied = try await Self.s3(standIn, "GET", "/\(RedshiftStandInS3Store.privateBucket)", query: [("list-type", "2")])
            #expect(denied.status == 403 && Self.values("Code", in: denied.text) == ["AccessDenied"] && Self.values("Message", in: denied.text) == ["Access Denied"])
            let write = try await Self.s3(standIn, "PUT", "/\(RedshiftStandInS3Store.privateBucket)/x.csv", body: Data("x".utf8))
            #expect(write.status == 403 && host.objectStore.keys(bucket: RedshiftStandInS3Store.privateBucket).isEmpty)
            let nowhere = try await Self.s3(standIn, "GET", "/puggledb-nowhere/x.csv")
            #expect(nowhere.status == 404 && Self.values("Code", in: nowhere.text) == ["NoSuchBucket"]
                    && Self.values("BucketName", in: nowhere.text) == ["puggledb-nowhere"])
            let head = try await Self.s3(standIn, "HEAD", "/\(Self.bucket)/missing.csv")
            #expect(head.status == 404 && head.body.isEmpty)
            let version1 = try await Self.s3(standIn, "GET", "/\(Self.bucket)")
            #expect(version1.status == 501 && Self.values("Code", in: version1.text) == ["NotImplemented"])
            let region = standIn.configuration.region
            let copy = try await Support.sts.assumeRole(roleARN: Self.copyRole, sessionName: "s3-check", region: region,
                                                        credentials: standIn.configuration.credentials)
            let wrote = try await Self.s3(standIn, "PUT", "/\(Self.bucket)/puggledb/by-role.csv", body: Data("1\n".utf8), credentials: copy.credentials)
            #expect(wrote.status == 200)
            let read = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/by-role.csv", credentials: copy.credentials)
            #expect(read.status == 200 && read.text == "1\n")
            let roleDenied = try await Self.s3(standIn, "GET", "/\(RedshiftStandInS3Store.privateBucket)", query: [("list-type", "2")], credentials: copy.credentials)
            #expect(roleDenied.status == 403)
            let saml = try await Support.sts.assumeRole(roleARN: Self.samlRole, sessionName: "s3-check", region: region,
                                                        credentials: standIn.configuration.credentials)
            let other = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/by-role.csv", credentials: saml.credentials)
            #expect(other.status == 403 && Self.values("Code", in: other.text) == ["AccessDenied"])
            var badToken = copy.credentials
            badToken.sessionToken = "not-the-token"
            let token = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/by-role.csv", credentials: badToken)
            #expect(token.status == 400 && Self.values("Code", in: token.text) == ["InvalidToken"])
            standIn.expireEverything()
            let expired = try await Self.s3(standIn, "GET", "/\(Self.bucket)/puggledb/by-role.csv", credentials: copy.credentials)
            #expect(expired.status == 400 && Self.values("Code", in: expired.text) == ["ExpiredToken"])
        }
    }

    @Test("A Range header reads as S3 reads it: a span, an open end, a suffix, past the end (416), and forms S3 doesn't take (the whole object)")
    func byteRanges() {
        #expect(RedshiftStandInS3API.byteRange("bytes=0-9", size: 20) == .part(0..<10))
        #expect(RedshiftStandInS3API.byteRange("bytes=15-", size: 20) == .part(15..<20))
        #expect(RedshiftStandInS3API.byteRange("bytes=-5", size: 20) == .part(15..<20))
        #expect(RedshiftStandInS3API.byteRange("bytes=10-99", size: 20) == .part(10..<20))
        #expect(RedshiftStandInS3API.byteRange("bytes=20-", size: 20) == .unsatisfiable)
        #expect(RedshiftStandInS3API.byteRange("bytes=0-1,4-5", size: 20) == .whole)
        #expect(RedshiftStandInS3API.byteRange("items=0-1", size: 20) == .whole)
    }

    @Test("A request whose Host names one of the store's buckets, as AWS's names reach a stand-in through a proxy or a tunnel, is virtual-hosted: ListObjectsV2 and GetObject take the bucket from the host and the whole path as the key, signed for that host; S3's own name stays path-style, as does a host naming a bucket the store doesn't have: catches DynamoDB's S3 reader, which sends virtual-hosted requests by AWS's names, read as ListBuckets")
    func virtualHosted() async throws {
        let hosts: [(String, String?)] = [
            ("puggledb-test-data.s3.us-east-1.amazonaws.com", "puggledb-test-data"), ("a.b.s3-fips.us-east-1.amazonaws.com", "a.b"),
            ("logs.s3.dualstack.eu-west-1.amazonaws.com:443", "logs"), ("old.s3.amazonaws.com", "old"), ("my.s3.data.s3.us-east-1.amazonaws.com", "my.s3.data"),
            ("data.s3.cn-north-1.amazonaws.com.cn", "data"), ("s3.us-east-1.amazonaws.com", nil), ("s3.amazonaws.com", nil),
            ("dynamodb.us-east-1.amazonaws.com", nil), ("127.0.0.1:4566", nil), ("bucket.s3.example.com", nil),
        ]
        for (host, bucket) in hosts {
            #expect(RedshiftStandInS3Store.bucket(inHost: host) == bucket, "\(host)")
        }
        try await Support.withStandIn { standIn, host in
            #expect(host.objectStore.put(Data("pk\n1\n".utf8), at: "s3://\(Self.bucket)/puggledb/virtual.csv"))
            #expect(host.objectStore.virtualHostedBucket("no-such-bucket.s3.us-east-1.amazonaws.com") == nil)
            let keys = standIn.configuration.credentials
            let region = standIn.configuration.region
            let virtualHost = "\(Self.bucket).s3.\(region).amazonaws.com"
            func get(_ path: String, query: [(name: String, value: String)] = [], host: String) async -> StandInHTTPServer.Response {
                let date = Date()
                let headers = [("x-amz-date", AWSRequestSignature.amzDate(date)), ("x-amz-content-sha256", RedshiftStandInS3Signature.hex(SHA256.hash(data: Data())))]
                let authorization = AWSRequestSignature.authorization(method: "GET", path: path, query: query, headers: [("host", host)] + headers, body: Data(),
                                                                      credentials: keys, region: region, service: "s3", date: date)
                return await standIn.respond(to: StandInHTTPServer.Request(method: "GET", path: path, query: query,
                                                                           headers: [("Host", host)] + headers + [("Authorization", authorization)]))
            }
            let listing = await get("/", query: [("list-type", "2"), ("prefix", "puggledb/virtual")], host: virtualHost)
            let text = String(decoding: listing.body, as: UTF8.self)
            #expect(listing.status == 200 && Self.values("Name", in: text) == [Self.bucket] && Self.values("Key", in: text) == ["puggledb/virtual.csv"], "\(text)")
            let object = await get("/puggledb/virtual.csv", host: virtualHost)
            #expect(object.status == 200 && object.body == Data("pk\n1\n".utf8))
            let pathStyle = await get("/\(Self.bucket)/puggledb/virtual.csv", host: "s3.\(region).amazonaws.com")
            #expect(pathStyle.status == 200 && pathStyle.body == Data("pk\n1\n".utf8))
        }
    }
}
