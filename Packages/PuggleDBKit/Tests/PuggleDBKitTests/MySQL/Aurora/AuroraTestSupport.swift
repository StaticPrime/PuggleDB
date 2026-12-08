import CryptoKit
import Foundation
@testable import PuggleDBKit

// Shared by the AWS and Aurora suites (the HTTP client, the cluster directory, Secrets Manager, IAM tokens).

/// The test keys, date and HTTP client the AWS and Aurora unit suites share. The keys are fake, and every request goes
/// to `AuroraAWSStub` on 127.0.0.1: inside `withStub`, the stub of the test's own; otherwise wherever
/// `AWSServiceEndpoints.override` sends it.
enum AuroraTestSupport {
    /// The access key the fake endpoint takes: the stand-in’s test key.
    static let credentials = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")
    /// Temporary credentials with a session token full of characters that need encoding.
    static let temporaryCredentials = AWSCredentials(accessKeyID: "ASIAPUGGLEDBTEST0002", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000002",
                                                     sessionToken: "IQoJb3JpZ2luX2VjE+/pug==tango")
    /// 2026-12-01 12:00:00 UTC.
    static let date = Date(timeIntervalSince1970: 1_796_126_400)
    /// The endpoint names’ suffix in the test account.
    static let suffix = "c0ffee123abc.us-east-1.rds.amazonaws.com"

    /// The stub of the test that's running (`withStub`), which `http` sends to; nil outside one.
    @TaskLocal private static var stubEndpoint: URL?

    /// An HTTP client that signs at `date` and tries again without waiting: to the test's stub inside `withStub`.
    static var http: AWSHTTPClient {
        var client = AWSHTTPClient()
        client.retryDelays = [.zero, .zero, .zero]
        client.now = { date }
        client.endpoint = stubEndpoint
        return client
    }

    /// A directory that uses `http`.
    static var directory: AuroraClusterDirectory {
        var directory = AuroraClusterDirectory()
        directory.http = http
        return directory
    }

    /// A Secrets Manager client that uses `http`.
    static var secretsManager: AWSSecretsManager {
        var manager = AWSSecretsManager()
        manager.http = http
        return manager
    }

    /// Runs `body` with a fake AWS endpoint answering with `respond`, which the clients `body` makes from `http`
    /// (`directory`, `secretsManager`) send to. The stub stops afterwards, however `body` ends.
    ///
    /// The stub is the test's own, so the test doesn't hold the process-wide AWS test hooks (`AWSTestHooks`) and doesn't
    /// wait behind the other suites that do: a wait that would count against its time limit on a busy Mac. Code that
    /// makes AWS clients of its own (a connector) doesn't use `http`, and needs `AWSTestHooks.withOverrides` instead.
    static func withStub<T: Sendable>(credentials: AWSCredentials = credentials, _ respond: @escaping AuroraAWSStub.Respond,
                                      _ body: (AuroraAWSStub) async throws -> T) async throws -> T {
        let stub = try await AuroraAWSStub.start(credentials: credentials, respond: respond)
        do {
            let result = try await $stubEndpoint.withValue(stub.url) { try await body(stub) }
            stub.stop()
            return result
        } catch {
            stub.stop()
            throw error
        }
    }
}

// MARK: The fake AWS endpoint

/// A fake AWS endpoint on 127.0.0.1 for the unit suites: it reads each request as AWS would (the service and region
/// from the credential scope, the action from the RDS form or the `X-Amz-Target` header), checks its Signature
/// Version 4 signature against the service’s real host with the test keys, records it, and answers with what the test
/// scripts. A request signed with another access key gets AWS’s unknown-key error, and a wrong signature AWS’s
/// signature error, in each protocol’s shape, before the script sees it.
final class AuroraAWSStub: Sendable {
    /// One request, as the stub read it.
    struct Call: Sendable {
        /// "rds", "secretsmanager", from the credential scope.
        var service: String
        /// "us-east-1", from the credential scope.
        var region: String
        /// "DescribeDBClusters" (the form’s `Action`) or "secretsmanager.GetSecretValue" (`X-Amz-Target`).
        var action: String
        /// The RDS form’s parameters, decoded.
        var form: [String: String]
        /// The JSON body’s string values.
        var json: [String: String]
        /// The headers, names in lower case.
        var headers: [String: String]
        var body: Data
        /// The header names the signature covers, in order.
        var signedHeaders: [String]
        var accessKeyID: String
        /// The `Authorization` header as sent.
        var authorization: String
        /// Whether the signature is the one AWS would compute for the real host.
        var signatureMatches: Bool
    }

    typealias Respond = @Sendable (Call) async -> TestHTTPServer.Response

    private let server: TestHTTPServer
    private let log: LockedValue<[Call]>

    private init(server: TestHTTPServer, log: LockedValue<[Call]>) {
        self.server = server
        self.log = log
    }

    /// A stub listening on a free port, taking `credentials`.
    static func start(credentials: AWSCredentials = AuroraTestSupport.credentials, respond: @escaping Respond) async throws -> AuroraAWSStub {
        let log = LockedValue<[Call]>([])
        let server = try await TestHTTPServer.start { request in
            let call = read(request, credentials: credentials)
            log.withLock { $0.append(call) }
            if call.accessKeyID != credentials.accessKeyID {
                return call.service == "secretsmanager"
                    ? AuroraFixtures.jsonError("UnrecognizedClientException", "The security token included in the request is invalid.", status: 400)
                    : AuroraFixtures.xmlError("InvalidClientTokenId", "The security token included in the request is invalid.", status: 403)
            }
            guard call.signatureMatches else {
                return call.service == "secretsmanager"
                    ? AuroraFixtures.jsonError("InvalidSignatureException", "The request signature we calculated does not match the signature you provided.",
                                               status: 400)
                    : AuroraFixtures.xmlError("SignatureDoesNotMatch", "The request signature we calculated does not match the signature you provided.",
                                              status: 403)
            }
            return await respond(call)
        }
        return AuroraAWSStub(server: server, log: log)
    }

    /// Where the stub listens: what `AWSServiceEndpoints.override` takes.
    var url: URL { URL(string: server.baseURL) ?? URL(fileURLWithPath: "/") }

    /// Every request, in order.
    var calls: [Call] { log.value }

    func stop() {
        server.stop()
    }

    /// A request read as AWS reads it, its signature checked with `credentials`.
    private static func read(_ request: TestHTTPServer.Request, credentials: AWSCredentials) -> Call {
        let authorization = request.headers["authorization"] ?? ""
        var credential: [Substring] = []
        var signedHeaders: [String] = []
        for part in authorization.dropFirst("AWS4-HMAC-SHA256 ".count).split(separator: ",") {
            let field = part.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("Credential=") { credential = field.dropFirst("Credential=".count).split(separator: "/") }
            if field.hasPrefix("SignedHeaders=") { signedHeaders = field.dropFirst("SignedHeaders=".count).split(separator: ";").map(String.init) }
        }
        let accessKeyID = credential.first.map(String.init) ?? ""
        let region = credential.count > 2 ? String(credential[2]) : ""
        let service = credential.count > 3 ? String(credential[3]) : ""
        var json: [String: String] = [:]
        if let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            for (key, value) in object { if let text = value as? String { json[key] = text } }
        }
        let form = service == "rds" ? request.form : [:]
        let action = service == "rds" ? form["Action"] ?? "" : request.headers["x-amz-target"] ?? ""

        var matches = false
        if let date = request.headers["x-amz-date"].flatMap(AWSRequestSignature.date(fromAMZDate:)), !service.isEmpty {
            let headers: [(name: String, value: String)] = signedHeaders.map { name in
                (name, name == "host" ? AWSServiceEndpoints.realHost(service: service, region: region) : request.headers[name] ?? "")
            }
            let expected = AWSRequestSignature.authorization(method: request.method, path: request.path, query: request.query.map { ($0.key, $0.value) },
                                                             headers: headers, body: request.body, credentials: credentials, region: region,
                                                             service: service, date: date)
            matches = expected == authorization
        }
        return Call(service: service, region: region, action: action, form: form, json: json, headers: request.headers, body: request.body,
                    signedHeaders: signedHeaders, accessKeyID: accessKeyID, authorization: authorization, signatureMatches: matches)
    }
}

// MARK: Replies

/// Hand-written replies shaped like the RDS API’s and AWS Secrets Manager’s, for the stub to answer with.
enum AuroraFixtures {
    static let namespace = "http://rds.amazonaws.com/doc/2014-10-31/"

    /// A 200 reply to an RDS action: `<ActionResponse><ActionResult>result</ActionResult><ResponseMetadata>…`.
    static func rds(_ action: String, _ result: String, requestID: String = "7f3a1c2e-0000-4000-8000-00000000abcd") -> TestHTTPServer.Response {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <\(action)Response xmlns="\(namespace)">
          <\(action)Result>\(result)</\(action)Result>
          <ResponseMetadata><RequestId>\(requestID)</RequestId></ResponseMetadata>
        </\(action)Response>
        """
        return TestHTTPServer.Response(status: 200, headers: ["Content-Type": "text/xml"], body: Data(xml.utf8))
    }

    /// An AWS Query error: `<ErrorResponse><Error><Type/><Code/><Message/></Error><RequestId/></ErrorResponse>`.
    static func xmlError(_ code: String, _ message: String, status: Int, type: String = "Sender",
                         requestID: String = "b1e2c3d4-0000-4000-8000-0000000000ee") -> TestHTTPServer.Response {
        let xml = """
        <ErrorResponse xmlns="\(namespace)">
          <Error><Type>\(type)</Type><Code>\(code)</Code><Message>\(message)</Message></Error>
          <RequestId>\(requestID)</RequestId>
        </ErrorResponse>
        """
        return TestHTTPServer.Response(status: status, headers: ["Content-Type": "text/xml"], body: Data(xml.utf8))
    }

    /// An awsJson1_1 error, `{"__type": "…", "message": "…"}`, with the request ID in its header.
    static func jsonError(_ type: String, _ message: String, status: Int, requestID: String = "c0ffee00-0000-4000-8000-000000000042") -> TestHTTPServer.Response {
        let object = ["__type": type, "message": message]
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return TestHTTPServer.Response(status: status, headers: ["Content-Type": "application/x-amz-json-1.1", "x-amzn-RequestId": requestID], body: body)
    }

    /// A `GetSecretValue` reply holding `secretString`.
    static func secret(_ secretString: String, arn: String = "arn:aws:secretsmanager:us-east-1:123456789012:secret:puggle-db-AbCdEf",
                       name: String = "puggle-db") -> TestHTTPServer.Response {
        let object: [String: Any] = ["ARN": arn, "Name": name, "VersionId": "11111111-2222-4333-8444-555555555555", "SecretString": secretString,
                                     "VersionStages": ["AWSCURRENT"], "CreatedDate": 1_796_000_000.5]
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return TestHTTPServer.Response(status: 200, headers: ["Content-Type": "application/x-amz-json-1.1"], body: body)
    }

    /// A `<DBCluster>`.
    static func cluster(_ id: String, engine: String = "aurora-mysql", version: String = "8.0.mysql_aurora.3.10.2", status: String = "available",
                        port: Int = 3306, secretARN: String? = nil, iam: Bool = true, serverless: (min: String, max: String, pause: Int?)? = nil,
                        members: [(id: String, writer: Bool, tier: Int)] = [], customEndpoints: [String] = []) -> String {
        var xml = """
        <DBCluster>
          <AllocatedStorage>1</AllocatedStorage>
          <AvailabilityZones><AvailabilityZone>us-east-1a</AvailabilityZone><AvailabilityZone>us-east-1b</AvailabilityZone></AvailabilityZones>
          <DBClusterIdentifier>\(id)</DBClusterIdentifier>
          <DBClusterArn>arn:aws:rds:us-east-1:123456789012:cluster:\(id)</DBClusterArn>
          <Status>\(status)</Status>
          <Engine>\(engine)</Engine>
          <EngineVersion>\(version)</EngineVersion>
          <EngineMode>provisioned</EngineMode>
          <Endpoint>\(id).cluster-\(AuroraTestSupport.suffix)</Endpoint>
          <ReaderEndpoint>\(id).cluster-ro-\(AuroraTestSupport.suffix)</ReaderEndpoint>
          <Port>\(port)</Port>
          <MasterUsername>admin</MasterUsername>
          <IAMDatabaseAuthenticationEnabled>\(iam)</IAMDatabaseAuthenticationEnabled>
          <DbClusterResourceId>cluster-\(id.uppercased().replacingOccurrences(of: "-", with: ""))0001</DbClusterResourceId>
          <StorageEncrypted>true</StorageEncrypted>
        """
        if let secretARN {
            xml += "<MasterUserSecret><SecretArn>\(secretARN)</SecretArn><SecretStatus>active</SecretStatus>"
                + "<KmsKeyId>arn:aws:kms:us-east-1:123456789012:key/00000000-1111-4222-8333-444444444444</KmsKeyId></MasterUserSecret>"
        }
        if let serverless {
            xml += "<ServerlessV2ScalingConfiguration><MinCapacity>\(serverless.min)</MinCapacity><MaxCapacity>\(serverless.max)</MaxCapacity>"
                + (serverless.pause.map { "<SecondsUntilAutoPause>\($0)</SecondsUntilAutoPause>" } ?? "") + "</ServerlessV2ScalingConfiguration>"
        }
        xml += "<DBClusterMembers>"
        for member in members {
            xml += "<DBClusterMember><DBInstanceIdentifier>\(member.id)</DBInstanceIdentifier><IsClusterWriter>\(member.writer)</IsClusterWriter>"
                + "<DBClusterParameterGroupStatus>in-sync</DBClusterParameterGroupStatus><PromotionTier>\(member.tier)</PromotionTier></DBClusterMember>"
        }
        xml += "</DBClusterMembers><CustomEndpoints>"
        for name in customEndpoints {
            xml += "<member>\(name).cluster-custom-\(AuroraTestSupport.suffix)</member>"
        }
        xml += "</CustomEndpoints></DBCluster>"
        return xml
    }

    /// A `<DBInstance>`.
    static func instance(_ id: String, cluster: String, instanceClass: String = "db.serverless", status: String = "available",
                         zone: String = "us-east-1a", isPublic: Bool = true, port: Int = 3306) -> String {
        """
        <DBInstance>
          <DBInstanceIdentifier>\(id)</DBInstanceIdentifier>
          <DBInstanceClass>\(instanceClass)</DBInstanceClass>
          <Engine>aurora-mysql</Engine>
          <DBInstanceStatus>\(status)</DBInstanceStatus>
          <Endpoint><Address>\(id).\(AuroraTestSupport.suffix)</Address><Port>\(port)</Port><HostedZoneId>Z2R2ITUGPM61AM</HostedZoneId></Endpoint>
          <AvailabilityZone>\(zone)</AvailabilityZone>
          <PubliclyAccessible>\(isPublic)</PubliclyAccessible>
          <DBClusterIdentifier>\(cluster)</DBClusterIdentifier>
          <PromotionTier>1</PromotionTier>
          <CACertificateIdentifier>rds-ca-rsa2048-g1</CACertificateIdentifier>
        </DBInstance>
        """
    }

    /// A `<DBClusterEndpointList>` item, as `DescribeDBClusterEndpoints` names its list’s items.
    static func endpoint(_ name: String, cluster: String, kind: String = "CUSTOM", customType: String? = "READER", status: String = "available") -> String {
        let address = kind == "CUSTOM" ? "\(name).cluster-custom-\(AuroraTestSupport.suffix)"
            : kind == "READER" ? "\(cluster).cluster-ro-\(AuroraTestSupport.suffix)" : "\(cluster).cluster-\(AuroraTestSupport.suffix)"
        return """
        <DBClusterEndpointList>
          <DBClusterEndpointIdentifier>\(name)</DBClusterEndpointIdentifier>
          <DBClusterIdentifier>\(cluster)</DBClusterIdentifier>
          <DBClusterEndpointResourceIdentifier>cluster-endpoint-\(name)</DBClusterEndpointResourceIdentifier>
          <Endpoint>\(address)</Endpoint>
          <Status>\(status)</Status>
          <EndpointType>\(kind)</EndpointType>
          \(customType.map { "<CustomEndpointType>\($0)</CustomEndpointType>" } ?? "")
          <StaticMembers><member>\(cluster)-instance-2</member></StaticMembers>
          <ExcludedMembers/>
        </DBClusterEndpointList>
        """
    }

    /// A `DescribeDBClusters` page.
    static func clusters(_ items: [String], marker: String? = nil) -> TestHTTPServer.Response {
        rds("DescribeDBClusters", "<DBClusters>" + items.joined() + "</DBClusters>" + (marker.map { "<Marker>\($0)</Marker>" } ?? ""))
    }

    /// A `DescribeDBInstances` page.
    static func instances(_ items: [String], marker: String? = nil) -> TestHTTPServer.Response {
        rds("DescribeDBInstances", "<DBInstances>" + items.joined() + "</DBInstances>" + (marker.map { "<Marker>\($0)</Marker>" } ?? ""))
    }

    /// A `DescribeDBClusterEndpoints` page.
    static func endpoints(_ items: [String], marker: String? = nil) -> TestHTTPServer.Response {
        rds("DescribeDBClusterEndpoints", "<DBClusterEndpoints>" + items.joined() + "</DBClusterEndpoints>" + (marker.map { "<Marker>\($0)</Marker>" } ?? ""))
    }

    /// AWS’s refusal of an action the keys may not call, naming it as AWS does.
    static func denied(_ action: String) -> TestHTTPServer.Response {
        xmlError("AccessDenied", "User: arn:aws:iam::123456789012:user/puggle is not authorized to perform: rds:\(action) on resource: "
            + "arn:aws:rds:us-east-1:123456789012:cluster:* because no identity-based policy allows the rds:\(action) action", status: 403)
    }
}

// MARK: An independent Signature Version 4

/// Signature Version 4 written again from AWS’s description, separately from the Kit’s, so tests can check what the Kit
/// signs against a second implementation: canonical request, string to sign, the HMAC-SHA256 key chain.
enum IndependentSigV4 {
    /// RFC 3986 encoding: everything but A–Z, a–z, 0–9, `-`, `.`, `_` and `~`, as `%XX` with capital hex digits.
    static func encode(_ text: String) -> String {
        var output = ""
        for byte in text.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E: output.unicodeScalars.append(Unicode.Scalar(byte))
            default: output += String(format: "%%%02X", byte)
            }
        }
        return output
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    /// The signature of `stringToSign` with the key derived from the secret for the date, region and service.
    static func signature(_ stringToSign: String, secretAccessKey: String, dateStamp: String, region: String, service: String) -> String {
        var key = Data(("AWS4" + secretAccessKey).utf8)
        for part in [dateStamp, region, service, "aws4_request"] {
            key = Data(HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: SymmetricKey(data: key)))
        }
        return hex(HMAC<SHA256>.authenticationCode(for: Data(stringToSign.utf8), using: SymmetricKey(data: key)))
    }

    /// An IAM database authentication token as research §3 describes it: `GET /` presigned for `rds-db` with only
    /// `host` (`host:port`) signed, an empty body, and the query `Action=connect`, `DBUser`, the algorithm, credential,
    /// date, `X-Amz-Expires=900`, the signed headers and, for temporary keys, the session token, sorted, then the
    /// signature; no scheme.
    static func connectToken(host: String, port: Int, user: String, region: String, credentials: AWSCredentials, amzDate: String) -> String {
        let dateStamp = String(amzDate.prefix(8))
        let scope = "\(dateStamp)/\(region)/rds-db/aws4_request"
        var parameters = [("Action", "connect"), ("DBUser", user), ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"), ("X-Amz-Credential", "\(credentials.accessKeyID)/\(scope)"),
                          ("X-Amz-Date", amzDate), ("X-Amz-Expires", "900"), ("X-Amz-SignedHeaders", "host")]
        if let token = credentials.sessionToken { parameters.append(("X-Amz-Security-Token", token)) }
        let query = parameters.map { (encode($0.0), encode($0.1)) }.sorted { $0.0 < $1.0 }.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        let canonical = ["GET", "/", query, "host:\(host):\(port)\n", "host", sha256Hex(Data())].joined(separator: "\n")
        let toSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(Data(canonical.utf8))].joined(separator: "\n")
        let signature = signature(toSign, secretAccessKey: credentials.secretAccessKey, dateStamp: dateStamp, region: region, service: "rds-db")
        return "\(host):\(port)/?\(query)&X-Amz-Signature=\(signature)"
    }

    /// The `Authorization` header for a `POST /` with no query, signing exactly `headers` (names in lower case).
    static func authorization(method: String = "POST", headers: [String: String], body: Data, credentials: AWSCredentials, region: String,
                              service: String, amzDate: String) -> String {
        let dateStamp = String(amzDate.prefix(8))
        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let names = headers.keys.map { $0.lowercased() }.sorted()
        let canonicalHeaders = names.map { name in "\(name):\((headers[name] ?? "").trimmingCharacters(in: .whitespaces))\n" }.joined()
        let canonical = [method, "/", "", canonicalHeaders, names.joined(separator: ";"), sha256Hex(body)].joined(separator: "\n")
        let toSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(Data(canonical.utf8))].joined(separator: "\n")
        let signature = signature(toSign, secretAccessKey: credentials.secretAccessKey, dateStamp: dateStamp, region: region, service: service)
        return "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), SignedHeaders=\(names.joined(separator: ";")), Signature=\(signature)"
    }
}

// MARK: Scripted connections

/// Results a scripted MySQL server sends for the topology reader.
enum AuroraScripted {
    /// A MySQL error as the server sends it inside a run: its number, SQLSTATE and message.
    static func error(_ number: Int, _ message: String, sqlState: String = "HY000") -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .error, code: sqlState, number: number, message: message))]
    }

    /// A connection that answers each SQL text with `replies` (exactly as sent), or with an error for anything else,
    /// and records what it was sent.
    static func connection(_ replies: [String: [RelationalEvent]], log: LockedValue<[String]>) -> ScriptedRelationalConnection {
        ScriptedRelationalConnection(database: "") { sql, _, _ in
            log.withLock { $0.append(sql) }
            return replies[sql] ?? error(1064, "Not scripted: \(sql)", sqlState: "42000")
        }
    }
}
