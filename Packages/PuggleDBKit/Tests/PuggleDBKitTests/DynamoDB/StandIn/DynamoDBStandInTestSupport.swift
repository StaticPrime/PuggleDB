import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit

/// Raw signed requests to a local DynamoDB stand-in (or to DynamoDB local), and a fake DynamoDB local for the front's
/// own tests, so they run without Docker.
enum DynamoDBStandInTestSupport {
    /// A reply as it came: status, headers by lower-case name, body.
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data

        var text: String { String(decoding: body, as: UTF8.self) }
        var json: DynamoDBStandInJSON { DynamoDBStandInJSON(data: body) ?? .null }
        /// The error's code: `__type` after its last `#`.
        var code: String? { json["__type"]?.string.map { String($0.split(separator: "#").last ?? "") } }
        /// The error's `__type` as sent.
        var type: String? { json["__type"]?.string }
        var message: String? { json["message"]?.string }
    }

    /// One ephemeral session, never through a proxy.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    /// Posts `body` to `url` as `target`, signed with Signature Version 4 by `credentials` for `region`, `service` and
    /// the host `signedHost` (the request itself goes to `url`, as `AWSServiceEndpoints.override` sends it), dated
    /// `date`. `extraHeaders` are sent and signed too.
    static func send(_ url: String, target: String?, body: Data, credentials: AWSCredentials, region: String = "us-east-1", service: String = "dynamodb",
                     signedHost: String = "dynamodb.us-east-1.amazonaws.com", date: Date = Date(), extraHeaders: [(String, String)] = [],
                     method: String = "POST") async throws -> Reply {
        var headers: [(name: String, value: String)] = [("content-type", "application/x-amz-json-1.0"), ("host", signedHost),
                                                        ("x-amz-date", AWSSignatureV4.amzDate(date))]
        if let target { headers.append(("x-amz-target", target)) }
        if let token = credentials.sessionToken { headers.append(("x-amz-security-token", token)) }
        headers += extraHeaders.map { (name: $0.0.lowercased(), value: $0.1) }
        let signing = AWSSignatureV4.Request(method: method, headers: headers, body: Array(body))
        let authorization = AWSSignatureV4.authorization(for: signing, accessKeyID: credentials.accessKeyID, secretAccessKey: credentials.secretAccessKey,
                                                         scope: AWSSignatureV4.Scope(date: date, region: region, service: service))
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        for header in headers where header.name != "host" { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if method == "POST" { request.httpBody = body }
        return try await transfer(request)
    }

    /// Posts JSON `body` as DynamoDB's `operation`.
    static func send(_ url: String, _ operation: String, _ body: DynamoDBStandInJSON = [:], credentials: AWSCredentials, region: String = "us-east-1",
                     signedHost: String? = nil, prefix: String = "DynamoDB_20120810", date: Date = Date()) async throws -> Reply {
        try await send(url, target: prefix + "." + operation, body: body.data, credentials: credentials, region: region,
                       signedHost: signedHost ?? "dynamodb.\(region).\(DynamoDBStandInHosts.domain(ofRegion: region))", date: date)
    }

    /// Sends `request` as it is.
    static func transfer(_ request: URLRequest) async throws -> Reply {
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        var fields: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
        }
        return Reply(status: http?.statusCode ?? 0, headers: fields, body: data)
    }

    /// Sends a request without a signature.
    static func unsigned(_ url: String, target: String?, body: Data = Data("{}".utf8), method: String = "POST") async throws -> Reply {
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        if let target { request.setValue(target, forHTTPHeaderField: "X-Amz-Target") }
        if method == "POST" {
            request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return try await transfer(request)
    }

    // MARK: A fake DynamoDB local

    /// A fake DynamoDB local on 127.0.0.1: it answers ListTables with no tables (so a stand-in starts over it) and
    /// everything else with `answer`, and keeps every request it got.
    final class FakeLocal: Sendable {
        /// One request it got: the target, the access key ID and region it was signed with, and the body.
        struct Received: Sendable {
            var target: String
            var accessKeyID: String
            var region: String
            var body: Data

            var json: DynamoDBStandInJSON { DynamoDBStandInJSON(data: body) ?? .null }
            var text: String { String(decoding: body, as: UTF8.self) }
        }

        let server: StandInHTTPServer
        private let log: LockedValue<[Received]>

        var url: String { "http://127.0.0.1:\(server.port)" }
        /// Every request but the stand-in's readiness checks, in order.
        var received: [Received] { log.value.filter { $0.accessKeyID != DynamoDBStandInLocalLink.scratchAccessKeyID } }

        private init(server: StandInHTTPServer, log: LockedValue<[Received]>) {
            self.server = server
            self.log = log
        }

        /// Starts one that answers with `answer` (target and body → status and body).
        static func start(_ answer: @escaping @Sendable (String, DynamoDBStandInJSON) -> (Int, String) = { _, _ in (200, "{}") }) async throws -> FakeLocal {
            let log = LockedValue<[Received]>([])
            let server = try await StandInHTTPServer.start(label: "fake-dynamodb-local") { request in
                let target = request.header("X-Amz-Target") ?? ""
                let scope = (request.header("Authorization") ?? "").components(separatedBy: "Credential=").last?.split(separator: "/") ?? []
                let received = Received(target: target, accessKeyID: scope.first.map(String.init) ?? "", region: scope.count > 2 ? String(scope[2]) : "",
                                        body: request.body)
                log.withLock { $0.append(received) }
                let (status, body) = target.hasSuffix(".ListTables") && received.accessKeyID == DynamoDBStandInLocalLink.scratchAccessKeyID
                    ? (200, "{\"TableNames\":[]}") : answer(target, received.json)
                return StandInHTTPServer.Response(status: status, headers: [("Content-Type", "application/x-amz-json-1.0"), ("Server", "Jetty(12.1.14)")],
                                                  body: Data(body.utf8))
            }
            return FakeLocal(server: server, log: log)
        }
    }

    /// Runs `body` with a stand-in started over a fake DynamoDB local that answers with `answer`; stops both after.
    static func withFront<T: Sendable>(_ configure: (inout DynamoDBStandInConfiguration) -> Void = { _ in },
                                       answer: @escaping @Sendable (String, DynamoDBStandInJSON) -> (Int, String) = { _, _ in (200, "{}") },
                                       _ body: (DynamoDBStandIn, FakeLocal) async throws -> T) async throws -> T {
        let local = try await FakeLocal.start(answer)
        defer { local.server.stop() }
        var configuration = DynamoDBStandInConfiguration(localURL: local.url)
        configure(&configuration)
        let standIn = try await DynamoDBStandIn.start(configuration: configuration, localTimeout: .seconds(5))
        do {
            let result = try await body(standIn, local)
            await standIn.stop()
            return result
        } catch {
            await standIn.stop()
            throw error
        }
    }

    /// The `awsRequest` events the stand-in recorded.
    static func requests(_ standIn: DynamoDBStandIn) -> [DynamoDBStandInEvent] {
        standIn.events.recorded.filter { $0.name == "awsRequest" }
    }

    /// The first account's test keys.
    static let keys = DynamoDBStandInConfiguration.Account.main.credentials
    /// The second account's.
    static let extraKeys = DynamoDBStandInConfiguration.Account.extra.credentials
}
