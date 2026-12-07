import Foundation
import Testing
@testable import PuggleDBKit

/// A scripted Snowflake account on 127.0.0.1 for unit tests: sign-ins, statements, polls, chunks and the rest answered by
/// a handler per path, and every request kept. Signing in, heartbeats, renewals, abort requests and signing out succeed
/// until a test scripts them otherwise; statements answer 404 until one is scripted. Connect with `profile`.
final class SnowflakeScriptedServer: Sendable {
    typealias Request = TestHTTPServer.Request
    typealias Response = TestHTTPServer.Response
    typealias Handler = @Sendable (Request) async -> Response

    static let loginPath = "/session/v1/login-request"
    static let queryPath = "/queries/v1/query-request"
    static let abortPath = "/queries/v1/abort-request"
    static let renewPath = "/session/token-request"
    static let heartbeatPath = "/session/heartbeat"
    static let sessionPath = "/session"

    let server: TestHTTPServer
    private let handlers: LockedValue<[String: Handler]>
    private let kept: LockedValue<[Request]>

    private init(server: TestHTTPServer, handlers: LockedValue<[String: Handler]>, kept: LockedValue<[Request]>) {
        self.server = server
        self.handlers = handlers
        self.kept = kept
    }

    static func start() async throws -> SnowflakeScriptedServer {
        let handlers = LockedValue<[String: Handler]>([
            loginPath: { _ in login() },
            heartbeatPath: { _ in success([:]) },
            abortPath: { _ in success([:]) },
            sessionPath: { _ in success([:]) },
            renewPath: { _ in
                success(["sessionToken": "session-renewed", "validityInSecondsST": 3600, "masterToken": "master-1", "validityInSecondsMT": 14_400])
            },
        ])
        let kept = LockedValue<[Request]>([])
        let server = try await TestHTTPServer.start { request in
            kept.withLock { $0.append(request) }
            guard let handler = handlers.value[request.path] else { return .notFound }
            return await handler(request)
        }
        return SnowflakeScriptedServer(server: server, handlers: handlers, kept: kept)
    }

    func stop() {
        server.stop()
    }

    /// Answers requests to `path` (without its query) with `handler` from now on.
    func on(_ path: String, _ handler: @escaping Handler) {
        handlers.withLock { $0[path] = handler }
    }

    /// The requests to `path` so far, in order.
    func requests(to path: String) -> [Request] {
        kept.value.filter { $0.path == path }
    }

    /// The statements sent so far (`sqlText`), in order.
    var statements: [String] {
        requests(to: Self.queryPath).compactMap { Self.json($0)["sqlText"] as? String }
    }

    /// A password sign-in to this server's account.
    func profile(authentication: SnowflakeAuthentication = .password, keepsSessionAlive: Bool = false) -> SnowflakeProfile {
        SnowflakeProfile(name: "Scripted", account: "puggle", host: "127.0.0.1", port: Int(server.port), usesTLS: false, user: "alice",
                         authentication: authentication, keepsSessionAlive: keepsSessionAlive)
    }

    var baseURL: String { server.baseURL }

    // MARK: Replies

    static func reply(_ object: [String: Any], status: Int = 200) -> Response {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return Response(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    static func success(_ data: [String: Any]) -> Response {
        reply(["data": data, "success": true, "code": NSNull(), "message": NSNull()])
    }

    static func failure(_ code: String, _ message: String, data: [String: Any] = [:]) -> Response {
        reply(["data": data, "success": false, "code": code, "message": message])
    }

    /// A sign-in's reply: `token` as the session token, in database SALES, schema PUBLIC, warehouse WH, role ANALYST.
    static func login(token: String = "session-1", extra: [String: Any] = [:]) -> Response {
        var data: [String: Any] = [
            "token": token, "masterToken": "master-1", "validityInSeconds": 3600, "masterValidityInSeconds": 14_400, "sessionId": 1,
            "serverVersion": "9.40.1", "parameters": [["name": "TIMEZONE", "value": "UTC"]],
            "sessionInfo": ["databaseName": "SALES", "schemaName": "PUBLIC", "warehouseName": "WH", "roleName": "ANALYST"],
        ]
        data.merge(extra) { _, new in new }
        return success(data)
    }

    static func column(_ name: String, _ type: String, precision: Int? = nil, scale: Int? = nil, length: Int? = nil) -> [String: Any] {
        var column: [String: Any] = ["name": name, "type": type, "nullable": true]
        if let precision { column["precision"] = precision }
        if let scale { column["scale"] = scale }
        if let length { column["length"] = length }
        return column
    }

    /// A statement's result: its columns, rows and whatever else the reply carries.
    static func rows(_ columns: [[String: Any]], _ rows: [[String?]], queryID: String = "q-1", type: Int = 0x1000, extra: [String: Any] = [:]) -> Response {
        var data: [String: Any] = [
            "rowtype": columns, "rowset": rows.map { $0.map { $0.map { $0 as Any } ?? NSNull() } }, "total": rows.count, "returned": rows.count,
            "queryId": queryID, "statementTypeId": type, "queryResultFormat": "json",
            "finalDatabaseName": "SALES", "finalSchemaName": "PUBLIC", "finalWarehouseName": "WH", "finalRoleName": "ANALYST",
        ]
        data.merge(extra) { _, new in new }
        return success(data)
    }

    /// A statement still running, whose result is polled at `/queries/<id>/result`.
    static func running(_ queryID: String, code: String = "333333") -> Response {
        failure(code, "Asynchronous execution in progress.", data: ["queryId": queryID, "getResultUrl": "/queries/\(queryID)/result"])
    }

    /// A request's JSON body.
    static func json(_ request: Request) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
    }

    /// A sign-in request's `data`.
    static func loginData(_ request: Request) -> [String: Any] {
        json(request)["data"] as? [String: Any] ?? [:]
    }
}

/// The person's side of a sign-in, scripted: passcodes typed in turn, and what PuggleDB asked and kept.
final class SnowflakeScriptedInteraction: SnowflakeSignInInteraction {
    private let passcodes: LockedValue<[String]>
    let problems = LockedValue<[String?]>([])
    let waits = LockedValue<[SnowflakeSignInWait?]>([])
    let kept = LockedValue<[String]>([])

    init(passcodes: [String] = []) {
        self.passcodes = LockedValue(passcodes)
    }

    func passcode(for context: SnowflakeSignInContext, problem: String?) async throws -> String {
        problems.withLock { $0.append(problem) }
        return passcodes.withLock { $0.isEmpty ? "" : $0.removeFirst() }
    }

    func signInWaiting(_ wait: SnowflakeSignInWait?, for context: SnowflakeSignInContext) async {
        waits.withLock { $0.append(wait) }
    }

    func openInBrowser(_ url: URL, for context: SnowflakeSignInContext) async throws {}

    func keep(_ token: String?, as kind: SecretKind, for context: SnowflakeSignInContext) async {
        kept.withLock { $0.append("\(kind.rawValue)=\(token ?? "nil")") }
    }
}
