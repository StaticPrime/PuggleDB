import AuroraStandIn
import Foundation
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The local Redshift stand-in's fake AWS endpoint and test identity providers, started in the test process around an
/// in-memory host (no fronts, no container), with PuggleDB's AWS requests sent to it.
enum RedshiftStandInAWSTestSupport {
    /// A configuration whose clusters and workgroups change state in `delay` seconds. Its backend is never reached.
    static func configuration(delay: Double = 0.3, clusters: [RedshiftStandInConfiguration.Cluster]? = nil,
                              iamRoles: [String]? = nil) -> RedshiftStandInConfiguration {
        var configuration = RedshiftStandInConfiguration(backend: RedshiftStandInConfiguration.Backend(password: "unused"), identity: nil,
                                                         stateDelaySeconds: delay)
        if let clusters { configuration.clusters = clusters }
        if let iamRoles { configuration.iamRoles = iamRoles }
        return configuration
    }

    /// Runs `body` with a stand-in started for `configuration` and every AWS request PuggleDB sends going to it, while
    /// this test alone holds the AWS test hooks; stops the stand-in afterwards.
    static func withStandIn<T: Sendable>(_ configuration: RedshiftStandInConfiguration = configuration(),
                                         _ body: (RedshiftStandInAWS, RedshiftStandInAWSMemoryHost) async throws -> T) async throws -> T {
        let host = RedshiftStandInAWSMemoryHost()
        let standIn = try await RedshiftStandInAWS(configuration: configuration, host: host, tickInterval: .milliseconds(50))
        defer { standIn.stop() }
        return try await AWSTestHooks.withOverrides(aws: URL(string: standIn.endpoints.awsURL)) {
            try await body(standIn, host)
        }
    }

    /// Sends AWS requests on the real clock (the stand-in checks signatures against it), trying again at once.
    static var http: AWSHTTPClient {
        var client = AWSHTTPClient()
        client.retryDelays = [.zero]
        return client
    }

    /// PuggleDB's Amazon Redshift client for the stand-in's region, with the test keys unless `credentials` says.
    static func client(_ standIn: RedshiftStandInAWS, credentials: AWSCredentials? = nil) -> RedshiftAWSClient {
        var client = RedshiftAWSClient(region: standIn.configuration.region, credentials: credentials ?? standIn.configuration.credentials)
        client.http = http
        return client
    }

    /// PuggleDB's AWS STS client, sending quickly.
    static var sts: AWSSecurityTokenService {
        var sts = AWSSecurityTokenService()
        sts.http = http
        return sts
    }

    /// Reads with `read` until `done` holds, at most `seconds`; returns the last value read.
    static func waitFor<T>(_ read: () async throws -> T, until done: (T) -> Bool, seconds: Double = 10) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let value = try await read()
            if done(value) || Date() > deadline { return value }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    /// The AWS error `body` throws; nil when it throws none, or something else.
    static func awsError(_ body: () async throws -> some Any) async -> AWSServiceError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? AWSServiceError
        }
    }

    /// The events the host recorded for AWS requests: "service action status".
    static func requests(_ host: RedshiftStandInAWSMemoryHost) async -> [String] {
        await host.events.compactMap { event in
            if case .awsRequest(let service, let action, let status) = event { return "\(service) \(action) \(status)" }
            return nil
        }
    }

    /// The states the host recorded: "resource status".
    static func states(_ host: RedshiftStandInAWSMemoryHost) async -> [String] {
        await host.events.compactMap { event in
            if case .stateChanged(let resource, let status) = event { return "\(resource) \(status)" }
            return nil
        }
    }

    // MARK: Plain HTTP

    /// A reply as it came: status, headers by lower-case name, and body.
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data

        var text: String { String(decoding: body, as: UTF8.self) }
        var json: [String: Any] { ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]) ?? [:] }
    }

    /// Sends one request without following redirects.
    static func send(_ url: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) async throws -> Reply {
        var request = URLRequest(url: URL(string: url)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        let (data, response) = try await RedshiftStandInTestBrowser.session.data(for: request, delegate: RedshiftStandInTestBrowser.stopper)
        let http = response as? HTTPURLResponse
        var fields: [String: String] = [:]
        for (name, value) in http?.allHeaderFields ?? [:] {
            if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
        }
        return Reply(status: http?.statusCode ?? 0, headers: fields, body: data)
    }

    /// Posts a form.
    static func post(_ url: String, form: [(String, String)]) async throws -> Reply {
        try await send(url, method: "POST", headers: ["Content-Type": "application/x-www-form-urlencoded"], body: RedshiftStandInAWSFormat.form(form))
    }

    /// Posts JSON.
    static func post(_ url: String, json: [String: Any], headers: [String: String] = [:]) async throws -> Reply {
        try await send(url, method: "POST", headers: headers.merging(["Content-Type": "application/json"]) { first, _ in first },
                       body: try JSONSerialization.data(withJSONObject: json))
    }

    /// The query of a reply's `Location`, by name.
    static func query(ofLocation reply: Reply) -> [String: String] {
        guard let location = reply.headers["location"], let components = URLComponents(string: location) else { return [:] }
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Sign-ins

    /// A sign-in target: the cluster puggledb-test, or the workgroup `workgroup`, in the stand-in's region.
    static func target(_ standIn: RedshiftStandInAWS, workgroup: String? = nil, user: String = "") -> RedshiftSignInTarget {
        let configuration = standIn.configuration
        if let workgroup {
            return RedshiftSignInTarget(connectionID: ConnectionProfile.ID(UUID()), connectionName: "Stand-in workgroup", host: configuration.host(ofWorkgroup: workgroup),
                                        port: 5439, database: "dev", user: user, deployment: .workgroup(workgroup), region: configuration.region)
        }
        return RedshiftSignInTarget(connectionID: ConnectionProfile.ID(UUID()), connectionName: "Stand-in cluster", host: configuration.host(ofCluster: "puggledb-test"),
                                    port: 5439, database: "dev", user: user, deployment: .cluster("puggledb-test"), region: configuration.region)
    }

    /// A sign-in for `target` with `method`, whose database passwords come from the stand-in's AWS as they would from
    /// AWS's, and whose browser is `person`'s.
    static func signIn(_ target: RedshiftSignInTarget, _ method: RedshiftSignIn.Method, person: RedshiftSignInTestPerson?) -> RedshiftSignIn {
        var signIn = RedshiftSignIn(target: target, method: method, secrets: ConnectionSecrets(), interaction: person,
                                    databaseLogins: RedshiftSignInDatabaseLogins(http: http))
        signIn.aws = http
        return signIn
    }

    /// What Redshift's check of an identity provider token makes of `credential`, as a front would see it at sign-in.
    static func verdict(_ credential: RedshiftCredential, standIn: RedshiftStandInAWS) -> RedshiftStandInTokenVerdict? {
        guard case .identityProviderToken(let token) = credential else { return nil }
        let startup = Dictionary(token.startupParameters.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        return standIn.identityProviders.check(token: token.token, startup: startup, user: nil)
    }
}

/// The person's browser in the end-to-end sign-ins: it opens an address and follows the redirects itself, reading
/// localhost as 127.0.0.1 where PuggleDB listens, and keeps what it opened and the page it ended on. Scripts on pages
/// don't run, so a page that posts a form by itself is where it stops.
final class RedshiftStandInTestBrowser: Sendable {
    /// One ephemeral session for every test, never through a proxy.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    /// Stops a task at a redirect, so the browser follows it itself.
    static let stopper = RedirectStopper()

    final class RedirectStopper: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    private let log = LockedValue<[(url: URL, status: Int, page: String)]>([])

    /// Every address it opened, redirects included, in order.
    var visited: [URL] { log.value.map(\.url) }
    /// The last page's status and text.
    var lastPage: (status: Int, page: String)? { log.value.last.map { ($0.status, $0.page) } }

    /// What the test person's browser does: opens `url`.
    var opening: RedshiftSignInTestPerson.Browser {
        { [self] url in try await open(url) }
    }

    /// Opens `url` and follows up to ten redirects.
    func open(_ url: URL) async throws {
        var next = url
        for _ in 0..<10 {
            let (data, response) = try await Self.session.data(for: URLRequest(url: next, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15),
                                                               delegate: Self.stopper)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let page = String(decoding: data, as: UTF8.self)
            let opened = next
            log.withLock { $0.append((opened, status, page)) }
            guard (300..<400).contains(status), let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                  let resolved = URL(string: location, relativeTo: next)?.absoluteURL,
                  var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false) else { return }
            if components.host == "localhost" { components.host = "127.0.0.1" }
            guard let target = components.url else { return }
            next = target
        }
    }
}

/// An AWS folder held in memory: its config and credentials files and the IAM Identity Center sign-ins in sso/cache.
struct RedshiftStandInAWSMemoryProfileFiles: RedshiftAWSProfileFiles {
    var config: String?
    var credentials: String?
    var ssoCache: [String: String] = [:]

    func configFile() -> Data? { config.map { Data($0.utf8) } }
    func credentialsFile() -> Data? { credentials.map { Data($0.utf8) } }
    func ssoCacheFile(named name: String) -> Data? { ssoCache[name].map { Data($0.utf8) } }
}
