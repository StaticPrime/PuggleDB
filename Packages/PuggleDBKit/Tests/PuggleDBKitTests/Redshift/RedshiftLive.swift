import Foundation
@testable import PuggleDBKit
import RedshiftStandIn

/// The local Redshift stand-in a live run uses, as `rs-run.sh` describes it in its `PUGGLEDB_LIVE_REDSHIFT…` variables.
/// Outside such a run every value is nil, so live suites gate on `isAvailable` (the stand-in's endpoints) or
/// `hasBackend` (the PostgreSQL server under it) with `.enabled(if:)`.
///
/// Live suites run only through `rs-run.sh`, which starts the stand-in over a PostgreSQL container of its own, from
/// `Packages/PuggleDBKit` in a worktree:
/// `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter 'Redshift.*LiveTests|LiveRedshift'`.
/// Live suites are named `Redshift…LiveTests`, except `LiveRedshiftScriptTransactionsTests`; give one suite's name to
/// run only that suite.
///
/// What a run gives:
/// - the provisioned cluster puggledb-test (`url`) and the Serverless workgroup puggledb-wg (`serverlessURL`), signing
///   in as `puggle` (MD5, password Puggle-Test-1) to the database dev, over TLS from the run's own CA (`caPEM`);
/// - each endpoint's front on 127.0.0.1 (`hosts`), which `withOverrides` puts in `NetworkHostOverrides` so connections
///   to the endpoints' names reach them while TLS keeps the names;
/// - the seeded users and passwords, endpoints and statuses (`standIn`);
/// - the fake AWS endpoint and test identity providers (`awsURL`, `identityProviderURL`, everything else a client needs
///   of them in `aws`) with the test keys (`credentials`); `withOverrides` sends AWS requests there;
/// - the stand-in's events as JSON lines (`events()`);
/// - the PostgreSQL server itself (`backendURL`) and the fronts' TLS identity (`identityPath`), for suites that start
///   a stand-in of their own in the test process (`standInConfiguration()`).
enum RedshiftLive {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    private static func value(_ name: String) -> String? {
        guard let value = environment[name], !value.isEmpty else { return nil }
        return value
    }

    /// `PUGGLEDB_LIVE_REDSHIFT`: redshift://puggle:…@puggledb-test.c0ffee123abc.us-east-1.redshift.amazonaws.com:5439/dev.
    static var url: String? { value("PUGGLEDB_LIVE_REDSHIFT") }
    /// `PUGGLEDB_LIVE_REDSHIFT_SERVERLESS`: the same for puggledb-wg.123456789012.us-east-1.redshift-serverless.amazonaws.com.
    static var serverlessURL: String? { value("PUGGLEDB_LIVE_REDSHIFT_SERVERLESS") }
    /// `PUGGLEDB_LIVE_REDSHIFT_BACKEND`: postgresql://postgres:…@127.0.0.1:P/postgres, the server under the stand-in.
    static var backendURL: String? { value("PUGGLEDB_LIVE_REDSHIFT_BACKEND") }
    /// `PUGGLEDB_LIVE_REDSHIFT_AWS`: the fake AWS endpoint, http://127.0.0.1:P.
    static var awsURL: String? { value("PUGGLEDB_LIVE_REDSHIFT_AWS") }
    /// `PUGGLEDB_LIVE_REDSHIFT_IDP`: the test identity providers, http://127.0.0.1:P.
    static var identityProviderURL: String? { value("PUGGLEDB_LIVE_REDSHIFT_IDP") }
    /// `PUGGLEDB_LIVE_REDSHIFT_AWS_ACCESS_KEY_ID` and `…_SECRET_ACCESS_KEY`: the fake AWS endpoint's test keys.
    static var credentials: AWSCredentials? {
        guard let id = value("PUGGLEDB_LIVE_REDSHIFT_AWS_ACCESS_KEY_ID"), let secret = value("PUGGLEDB_LIVE_REDSHIFT_AWS_SECRET_ACCESS_KEY") else { return nil }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret)
    }
    /// `PUGGLEDB_LIVE_REDSHIFT_CA`: the path of the run's CA certificate (PEM).
    static var caPath: String? { value("PUGGLEDB_LIVE_REDSHIFT_CA") }
    /// The run's CA certificate (PEM), which issued the fronts' certificate.
    static var caPEM: String? { caPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } }
    /// `PUGGLEDB_LIVE_REDSHIFT_IDENTITY`: the fronts' TLS identity (PKCS #12, password puggledb), for stand-ins of a suite's own.
    static var identityPath: String? { value("PUGGLEDB_LIVE_REDSHIFT_IDENTITY") }
    /// `PUGGLEDB_LIVE_REDSHIFT_EVENTS`: the file the stand-in writes its events to while the run lasts.
    static var eventsPath: String? { value("PUGGLEDB_LIVE_REDSHIFT_EVENTS") }

    /// `PUGGLEDB_LIVE_REDSHIFT_HOSTS`: each endpoint's name to its front on 127.0.0.1.
    static var hosts: [String: (host: String, port: Int)] {
        var hosts: [String: (host: String, port: Int)] = [:]
        for entry in (value("PUGGLEDB_LIVE_REDSHIFT_HOSTS") ?? "").split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let colon = parts[1].lastIndex(of: ":"), let port = Int(parts[1][parts[1].index(after: colon)...]) else { continue }
            hosts[String(parts[0])] = (String(parts[1][..<colon]), port)
        }
        return hosts
    }

    /// `PUGGLEDB_LIVE_REDSHIFT_STANDIN`: the stand-in's own description (its JSON line).
    static var standIn: RedshiftStandInSummary? {
        guard let text = value("PUGGLEDB_LIVE_REDSHIFT_STANDIN"), let data = Data(base64Encoded: text) else { return nil }
        return try? JSONDecoder().decode(RedshiftStandInSummary.self, from: data)
    }

    /// The fake AWS endpoint and identity providers: their addresses, the identity providers' issuers, clients and roles,
    /// and the secrets' names (the same values as the `PUGGLEDB_LIVE_REDSHIFT_…` variables `rs-run.sh` exports for them).
    static var aws: RedshiftStandInAWSEndpoints? { standIn?.aws }

    /// The stand-in runs, with its endpoints: what most live suites need.
    static var isAvailable: Bool { url != nil && !hosts.isEmpty }
    /// The PostgreSQL server under the stand-in is there, for suites that start a stand-in of their own.
    static var hasBackend: Bool { backendURL != nil }

    /// An endpoint's front: 127.0.0.1 and its port.
    static func address(of host: String) -> (host: String, port: Int)? {
        hosts[host]
    }

    /// The parts of a `redshift://user:password@host:port/database` URL (`url` unless another is given).
    static func parts(of text: String? = nil) -> (user: String, password: String, host: String, port: Int, database: String)? {
        guard let text = text ?? url, let components = URLComponents(string: text), components.scheme == "redshift", let host = components.host else { return nil }
        let database = String(components.path.drop { $0 == "/" })
        return (components.user ?? "", components.password ?? "", host, components.port ?? 5439, database.isEmpty ? "dev" : database)
    }

    /// The password of a seeded user (`puggle_admin`, `puggle`, `puggle_sha`, `puggle_limited`).
    static func password(of user: String) -> String? {
        standIn?.users.first { $0.name == user }?.password
    }

    // MARK: Overrides

    /// Runs `body` with the run's host map in `NetworkHostOverrides` and, when the fake AWS endpoint runs,
    /// `AWSServiceEndpoints.override` pointing at it, as `-DBHostMap` and `-DBAWSEndpoint` set them in the app:
    /// connections to the endpoints' names reach their fronts, keeping the names for TLS; connections to other AWS names
    /// are refused; AWS requests go to the fake endpoint. Live suites running at once share them, and a test that sets
    /// the hooks alone (an AWS stand-in of its own) waits for them all to finish, or they for it (`AWSTestHooks`).
    static func withOverrides<Result>(fileID: String = #fileID, line: Int = #line, _ body: () async throws -> Result) async throws -> Result {
        try await AWSTestHooks.withShared(aws: awsURL.flatMap(URL.init(string:)), hosts: hosts, fileID: fileID, line: line, body)
    }

    // MARK: Events

    /// The events the stand-in wrote so far, each a JSON object (`{"event":"signIn","user":…}`).
    static func events() -> [[String: Any]] {
        guard let path = eventsPath, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    /// The events named `name` ("signIn", "statement", "sessionEnded"…) so far, with their fields as text.
    static func events(named name: String) -> [[String: String]] {
        events().filter { $0["event"] as? String == name }.map { event in
            event.mapValues { value in
                if let text = value as? String { return text }
                if let number = value as? NSNumber { return number.stringValue }
                if let list = value as? [String] { return list.joined(separator: ",") }
                return "\(value)"
            }
        }
    }

    /// Waits up to `seconds` for an event named `name` that `predicate` accepts, and says whether it came: the stand-in
    /// writes its events a moment after they happen.
    static func waitForEvent(named name: String, seconds: Double = 5, where predicate: ([String: String]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if events(named: name).contains(where: predicate) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return events(named: name).contains(where: predicate)
    }

    // MARK: A stand-in of the suite's own

    /// A configuration for a stand-in started in the test process over the run's PostgreSQL server, with the run's TLS
    /// identity: for suites that change what the stand-in does (paused clusters, protocol levels, profiles). Its fronts
    /// get ports of their own; the run's stand-in keeps running beside it.
    static func standInConfiguration() -> RedshiftStandInConfiguration? {
        guard let backendURL, let backend = RedshiftStandInConfiguration.Backend(url: backendURL) else { return nil }
        return RedshiftStandInConfiguration(backend: backend, identity: identityPath.map { RedshiftStandInConfiguration.Identity(pkcs12Path: $0) })
    }
}
