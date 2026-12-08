import Foundation
@testable import PuggleDBKit

// Shared by the AWS suites that need services besides Aurora’s (AWS STS, Amazon Redshift, Redshift Serverless, AWS
// Secrets Manager) or calls AWS takes unsigned; add to it rather than writing another.

/// A fake AWS endpoint on 127.0.0.1 for unit suites: it reads each request as AWS would — the service and region from
/// the credential scope, the action from a Query form’s `Action`, a JSON request’s `X-Amz-Target` or a REST call’s
/// path — checks a signed request’s Signature Version 4 against the service’s real host with the keys it takes, records
/// it, and answers with what the test scripts. A signed request with keys it doesn’t take gets AWS’s unknown-key error,
/// and a wrong signature AWS’s signature error, in the service’s protocol, before the script sees it. Unsigned requests
/// go to the script as they are.
final class ScriptedAWSEndpoint: Sendable {
    /// One request, as the endpoint read it.
    struct Call: Sendable {
        /// "redshift", "redshift-serverless", "sts", from the credential scope; empty for an unsigned request.
        var service: String
        /// "us-east-1", from the credential scope; empty for an unsigned request.
        var region: String
        /// "GetClusterCredentials" (a Query form’s `Action`), "GetWorkgroup" (from `X-Amz-Target`), or the path of a
        /// REST call ("/client/register").
        var action: String
        /// `X-Amz-Target` as sent: "RedshiftServerless.GetWorkgroup".
        var target: String?
        var method: String
        var path: String
        var query: [String: String]
        /// A Query form’s parameters, decoded.
        var form: [String: String]
        /// A JSON body.
        var json: AWSJSONValue?
        /// The headers, names in lower case.
        var headers: [String: String]
        var body: Data
        /// The header names the signature covers, in order; empty for an unsigned request.
        var signedHeaders: [String]
        var accessKeyID: String
        /// The `Authorization` header as sent; nil for an unsigned request.
        var authorization: String?
        /// Whether the signature is the one AWS would compute for the real host (or, for an endpoint that checks the
        /// host sent, for the `Host` header as it came).
        var signatureMatches: Bool

        /// Whether the request carried a signature.
        var isSigned: Bool { authorization != nil }
    }

    typealias Respond = @Sendable (Call) async -> TestHTTPServer.Response

    private let server: TestHTTPServer
    private let log: LockedValue<[Call]>

    private init(server: TestHTTPServer, log: LockedValue<[Call]>) {
        self.server = server
        self.log = log
    }

    /// The services that speak JSON (1.1, or 1.0 for Amazon DynamoDB, DynamoDB Streams and Amazon CloudWatch), whose
    /// errors are JSON.
    static let jsonServices: Set<String> = ["secretsmanager", "redshift-serverless", "dynamodb", "monitoring", "application-autoscaling", "kms",
                                            "kinesis", "dax"]

    /// The services that speak JSON 1.0, whose errors carry that content type.
    static let json10Services: Set<String> = ["dynamodb", "monitoring"]

    /// An endpoint listening on a free port, taking any of `credentials`. `checksSentHost` checks signatures against the
    /// `Host` header as it came (an endpoint a connection names, signed for itself), not the service's real host.
    static func start(credentials: [AWSCredentials] = [AuroraTestSupport.credentials, AuroraTestSupport.temporaryCredentials], checksSentHost: Bool = false,
                      respond: @escaping Respond) async throws -> ScriptedAWSEndpoint {
        let log = LockedValue<[Call]>([])
        let server = try await TestHTTPServer.start { request in
            let call = read(request, credentials: credentials, checksSentHost: checksSentHost)
            log.withLock { $0.append(call) }
            if call.isSigned {
                let isJSON = jsonServices.contains(call.service)
                let contentType = json10Services.contains(call.service) ? "application/x-amz-json-1.0" : "application/x-amz-json-1.1"
                guard credentials.contains(where: { $0.accessKeyID == call.accessKeyID }) else {
                    return isJSON ? AWSReplies.jsonError("UnrecognizedClientException", "The security token included in the request is invalid.", status: 400,
                                                         contentType: contentType)
                        : AWSReplies.xmlError("InvalidClientTokenId", "The security token included in the request is invalid.", status: 403)
                }
                guard call.signatureMatches else {
                    let message = "The request signature we calculated does not match the signature you provided."
                    return isJSON ? AWSReplies.jsonError("InvalidSignatureException", message, status: 400, contentType: contentType)
                        : AWSReplies.xmlError("SignatureDoesNotMatch", message, status: 403)
                }
            }
            return await respond(call)
        }
        return ScriptedAWSEndpoint(server: server, log: log)
    }

    /// Where the endpoint listens: what `AWSServiceEndpoints.override` takes.
    var url: URL { URL(string: server.baseURL) ?? URL(fileURLWithPath: "/") }

    /// The port it listens on, on 127.0.0.1.
    var port: UInt16 { server.port }

    /// Every request, in order.
    var calls: [Call] { log.value }

    func stop() {
        server.stop()
    }

    /// Runs `body` with an endpoint answering with `respond`, while this test alone holds the AWS test hooks and every
    /// AWS request goes to the endpoint. The endpoint stops afterwards, however `body` ends.
    static func with<T: Sendable>(credentials: [AWSCredentials] = [AuroraTestSupport.credentials, AuroraTestSupport.temporaryCredentials],
                                  _ respond: @escaping Respond, _ body: (ScriptedAWSEndpoint) async throws -> T) async throws -> T {
        let endpoint = try await start(credentials: credentials, respond: respond)
        do {
            let result = try await AWSTestHooks.withOverrides(aws: endpoint.url) { try await body(endpoint) }
            endpoint.stop()
            return result
        } catch {
            endpoint.stop()
            throw error
        }
    }

    /// A request read as AWS reads it, a signature checked with the matching keys.
    private static func read(_ request: TestHTTPServer.Request, credentials: [AWSCredentials], checksSentHost: Bool) -> Call {
        let authorization = request.headers["authorization"]
        var credential: [Substring] = []
        var signedHeaders: [String] = []
        for part in (authorization ?? "").dropFirst("AWS4-HMAC-SHA256 ".count).split(separator: ",") {
            let field = part.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("Credential=") { credential = field.dropFirst("Credential=".count).split(separator: "/") }
            if field.hasPrefix("SignedHeaders=") { signedHeaders = field.dropFirst("SignedHeaders=".count).split(separator: ";").map(String.init) }
        }
        let accessKeyID = credential.first.map(String.init) ?? ""
        let region = credential.count > 2 ? String(credential[2]) : ""
        let service = credential.count > 3 ? String(credential[3]) : ""
        let target = request.headers["x-amz-target"]
        let isForm = request.headers["content-type"]?.hasPrefix("application/x-www-form-urlencoded") == true
        let form = isForm ? request.form : [:]
        let action: String
        if let target {
            action = String(target.split(separator: ".").last ?? "")
        } else if let named = form["Action"] {
            action = named
        } else {
            action = request.path
        }

        var matches = false
        if authorization != nil, let date = request.headers["x-amz-date"].flatMap(AWSRequestSignature.date(fromAMZDate:)), !service.isEmpty,
           let keys = credentials.first(where: { $0.accessKeyID == accessKeyID }) {
            let headers: [(name: String, value: String)] = signedHeaders.map { name in
                let host = checksSentHost ? request.headers["host"] ?? "" : AWSServiceEndpoints.realHost(service: service, region: region)
                return (name, name == "host" ? host : request.headers[name] ?? "")
            }
            let expected = AWSRequestSignature.authorization(method: request.method, path: request.path, query: request.query.map { ($0.key, $0.value) },
                                                             headers: headers, body: request.body, credentials: keys, region: region, service: service,
                                                             date: date)
            matches = expected == authorization
        }
        return Call(service: service, region: region, action: action, target: target, method: request.method, path: request.path, query: request.query,
                    form: form, json: AWSJSONValue.parse(request.body), headers: request.headers, body: request.body, signedHeaders: signedHeaders,
                    accessKeyID: accessKeyID, authorization: authorization, signatureMatches: matches)
    }
}

// MARK: Replies

/// Hand-written replies shaped like AWS’s, in each protocol, for scripted endpoints to answer with.
enum AWSReplies {
    /// A 200 reply to a Query-protocol action: `<ActionResponse xmlns=…><ActionResult>result</ActionResult>…`.
    static func query(_ action: String, _ result: String, namespace: String, requestID: String = "5f1c2a3b-0000-4000-8000-00000000beef") -> TestHTTPServer.Response {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <\(action)Response xmlns="\(namespace)">
          <\(action)Result>\(result)</\(action)Result>
          <ResponseMetadata><RequestId>\(requestID)</RequestId></ResponseMetadata>
        </\(action)Response>
        """
        return TestHTTPServer.Response(status: 200, headers: ["Content-Type": "text/xml"], body: Data(xml.utf8))
    }

    /// A Query-protocol error: `<ErrorResponse><Error><Type/><Code/><Message/></Error><RequestId/></ErrorResponse>`.
    static func xmlError(_ code: String, _ message: String, status: Int, type: String = "Sender",
                         requestID: String = "b1e2c3d4-0000-4000-8000-0000000000ee") -> TestHTTPServer.Response {
        let xml = """
        <ErrorResponse xmlns="http://redshift.amazonaws.com/doc/2012-12-01/">
          <Error><Type>\(type)</Type><Code>\(code)</Code><Message>\(message)</Message></Error>
          <RequestId>\(requestID)</RequestId>
        </ErrorResponse>
        """
        return TestHTTPServer.Response(status: status, headers: ["Content-Type": "text/xml"], body: Data(xml.utf8))
    }

    /// A 200 JSON 1.1 reply.
    static func json(_ text: String, requestID: String = "c0ffee00-0000-4000-8000-0000000000aa") -> TestHTTPServer.Response {
        TestHTTPServer.Response(status: 200, headers: ["Content-Type": "application/x-amz-json-1.1", "x-amzn-RequestId": requestID], body: Data(text.utf8))
    }

    /// A JSON 1.1 error, `{"__type": "…", "message": "…"}`, with the request ID in its header (and JSON 1.0's content
    /// type when given).
    static func jsonError(_ type: String, _ message: String, status: Int, requestID: String = "c0ffee00-0000-4000-8000-000000000042",
                          contentType: String = "application/x-amz-json-1.1") -> TestHTTPServer.Response {
        let object = ["__type": type, "message": message]
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return TestHTTPServer.Response(status: status, headers: ["Content-Type": contentType, "x-amzn-RequestId": requestID], body: body)
    }

    /// A JSON 1.0 reply (Amazon DynamoDB's), as DynamoDB sends it: the body as written, its request ID, and the
    /// body’s CRC-32 in `x-amz-crc32` (left out when `crc32` is false).
    static func json10(_ text: String, status: Int = 200, requestID: String = "c0ffee00-0000-4000-8000-0000000000dd",
                       crc32: Bool = true) -> TestHTTPServer.Response {
        let body = Data(text.utf8)
        var headers = ["Content-Type": "application/x-amz-json-1.0", "x-amzn-RequestId": requestID]
        if crc32 {
            var checksum = CRC32()
            checksum.update(Array(body))
            headers["x-amz-crc32"] = String(checksum.value)
        }
        return TestHTTPServer.Response(status: status, headers: headers, body: body)
    }

    /// A JSON 1.0 error, `{"__type": "com.amazonaws.dynamodb.v20120810#…", "message": "…"}`, as DynamoDB sends it:
    /// its type with the namespace, and the body's CRC-32.
    static func json10Error(_ type: String, _ message: String, status: Int = 400, extra: String = "",
                            requestID: String = "c0ffee00-0000-4000-8000-0000000000de") -> TestHTTPServer.Response {
        let escaped = message.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return json10(#"{"__type":"com.amazonaws.dynamodb.v20120810#"# + type + #"","message":""# + escaped + "\"" + extra + "}", status: status,
                      requestID: requestID)
    }
}
