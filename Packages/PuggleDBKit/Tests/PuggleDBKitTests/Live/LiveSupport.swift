import Foundation
import Testing
@testable import PuggleDBKit

/// Live suites run only when an environment variable names a server, so plain `swift test` passes
/// on any Mac. Every variable holds a connection string; passwords in it are used as the secret.
///
/// - `PUGGLEDB_LIVE_URI`: a plain standalone, `mongodb://127.0.0.1:27991`
/// - `PUGGLEDB_LIVE_AUTH_URI`: a server with access control, signed in as a root user, `mongodb://root:…@127.0.0.1:27992/?authSource=admin`
/// - `PUGGLEDB_LIVE_RS_URI`: a replica set, `mongodb://127.0.0.1:27993/?replicaSet=rs0`
/// - `PUGGLEDB_LIVE_TLS_URI` with `PUGGLEDB_LIVE_TLS_CA` (the CA's PEM file): a server that requires TLS,
///   addressed by a host name its certificate lists, `mongodb://localhost:27994/?tls=true`. Optional:
///   `PUGGLEDB_LIVE_TLS_WRONG_CA` (another CA's PEM), `PUGGLEDB_LIVE_TLS_CLIENT_P12` and
///   `PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD` (a client certificate the server's CA signed, for X.509).
///
/// SSH tunnels need an SSH server that forwards to a MongoDB server only it can reach:
/// - `PUGGLEDB_LIVE_SSH_HOST`, `PUGGLEDB_LIVE_SSH_PORT` (22 when unset), `PUGGLEDB_LIVE_SSH_USER` and
///   `PUGGLEDB_LIVE_SSH_PASSWORD`: the SSH server and a user that signs in with a password.
/// - `PUGGLEDB_LIVE_SSH_MONGO_URI`: MongoDB as the SSH server reaches it, `mongodb://mongo:27017/?directConnection=true`.
/// - Optional: `PUGGLEDB_LIVE_SSH_KEY` (with `PUGGLEDB_LIVE_SSH_KEY_PASSPHRASE`): a private key the server accepts for
///   the user; `PUGGLEDB_LIVE_SSH_FIXTURE_KEYS=1` when it accepts every key in Fixtures/SSHKeys;
///   `PUGGLEDB_LIVE_SSH_RS_URI`: a replica set whose seed name differs from its members' names, as the SSH server sees
///   it; `PUGGLEDB_LIVE_SSH_TLS_URI` with `PUGGLEDB_LIVE_SSH_TLS_CA`: a server that requires TLS, as the SSH server sees
///   it, whose certificate names that host; `PUGGLEDB_LIVE_SSH_KEYBOARD_USER`: a user (with the same password) the
///   server signs in only with keyboard-interactive; `PUGGLEDB_LIVE_SSH_NO_FORWARDING_USER`: one it doesn't let forward.
///
/// Proxies need a MongoDB server only the proxy can reach (`PUGGLEDB_LIVE_PROXY_MONGO_URI`, as the proxy sees it):
/// - `PUGGLEDB_LIVE_SOCKS`: a SOCKS5 proxy without credentials, `127.0.0.1:1080`; `PUGGLEDB_LIVE_SOCKS_AUTH`: one that
///   requires them, `user:password@127.0.0.1:1081`.
/// - `PUGGLEDB_LIVE_HTTP_PROXY` and `PUGGLEDB_LIVE_HTTP_PROXY_AUTH`: the same for HTTP proxies (CONNECT).
/// - Optional: `PUGGLEDB_LIVE_PROXY_SSH_SERVER`: the SSH server as the proxies reach it (`host:port`), to tunnel through
///   a proxy; `PUGGLEDB_LIVE_PROXY_TLS_URI` with `PUGGLEDB_LIVE_PROXY_TLS_CA`: a server that requires TLS, as the proxies
///   see it.
enum Live {
    static let environment = ProcessInfo.processInfo.environment

    static var plainURI: String? { environment["PUGGLEDB_LIVE_URI"] }
    static var authURI: String? { environment["PUGGLEDB_LIVE_AUTH_URI"] }
    static var replicaSetURI: String? { environment["PUGGLEDB_LIVE_RS_URI"] }
    static var tlsURI: String? { environment["PUGGLEDB_LIVE_TLS_URI"] }
    static var tlsCAPath: String? { environment["PUGGLEDB_LIVE_TLS_CA"] }
    static var tlsWrongCAPath: String? { environment["PUGGLEDB_LIVE_TLS_WRONG_CA"] }
    static var tlsClientP12Path: String? { environment["PUGGLEDB_LIVE_TLS_CLIENT_P12"] }
    static var tlsClientP12Password: String? { environment["PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD"] }

    static var sshHost: String? { environment["PUGGLEDB_LIVE_SSH_HOST"] }
    static var sshPort: Int { environment["PUGGLEDB_LIVE_SSH_PORT"].flatMap { Int($0) } ?? SSHSettings.defaultPort }
    static var sshUser: String? { environment["PUGGLEDB_LIVE_SSH_USER"] }
    static var sshPassword: String? { environment["PUGGLEDB_LIVE_SSH_PASSWORD"] }
    static var sshKeyPath: String? { environment["PUGGLEDB_LIVE_SSH_KEY"] }
    static var sshKeyPassphrase: String? { environment["PUGGLEDB_LIVE_SSH_KEY_PASSPHRASE"] }
    static var sshAcceptsFixtureKeys: Bool { environment["PUGGLEDB_LIVE_SSH_FIXTURE_KEYS"] == "1" }
    static var sshMongoURI: String? { environment["PUGGLEDB_LIVE_SSH_MONGO_URI"] }
    static var sshReplicaSetURI: String? { environment["PUGGLEDB_LIVE_SSH_RS_URI"] }
    static var sshTLSURI: String? { environment["PUGGLEDB_LIVE_SSH_TLS_URI"] }
    static var sshTLSCAPath: String? { environment["PUGGLEDB_LIVE_SSH_TLS_CA"] }
    static var sshKeyboardUser: String? { environment["PUGGLEDB_LIVE_SSH_KEYBOARD_USER"] }
    static var sshNoForwardingUser: String? { environment["PUGGLEDB_LIVE_SSH_NO_FORWARDING_USER"] }
    /// Whether the SSH suites can run: a server, a user with a password, and MongoDB behind it.
    static var hasSSH: Bool { sshHost != nil && sshUser != nil && sshPassword != nil && sshMongoURI != nil }

    static var socks: String? { environment["PUGGLEDB_LIVE_SOCKS"] }
    static var socksWithCredentials: String? { environment["PUGGLEDB_LIVE_SOCKS_AUTH"] }
    static var httpProxy: String? { environment["PUGGLEDB_LIVE_HTTP_PROXY"] }
    static var httpProxyWithCredentials: String? { environment["PUGGLEDB_LIVE_HTTP_PROXY_AUTH"] }
    static var proxyMongoURI: String? { environment["PUGGLEDB_LIVE_PROXY_MONGO_URI"] }
    /// The SSH server as the proxies reach it (`host:port`), to carry the SSH connection through them.
    static var proxySSHServer: String? { environment["PUGGLEDB_LIVE_PROXY_SSH_SERVER"] }
    /// A server that requires TLS, as the proxies see it, and its CA's PEM file.
    static var proxyTLSURI: String? { environment["PUGGLEDB_LIVE_PROXY_TLS_URI"] }
    static var proxyTLSCAPath: String? { environment["PUGGLEDB_LIVE_PROXY_TLS_CA"] }

    static let connector = MongoClientConnector(appVersion: "0.0.0-tests")

    /// A request for `uri`, with the string's password as the secret; `configure` changes the
    /// profile after.
    static func request(
        _ uri: String,
        secrets: ConnectionSecrets? = nil,
        configure: (inout ConnectionProfile) -> Void = { _ in }
    ) throws -> ConnectionRequest {
        let components = try ConnectionString.parse(uri)
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Live test")
        profile.apply(components)
        profile.connectTimeoutMS = profile.connectTimeoutMS ?? 5_000
        configure(&profile)
        return ConnectionRequest(profile: profile, secrets: secrets ?? ConnectionSecrets(password: components.password))
    }

    static func connect(_ uri: String, configure: (inout ConnectionProfile) -> Void = { _ in }) async throws -> any MongoSession {
        try await connector.connect(try request(uri, configure: configure))
    }

    /// A database name no other test uses.
    static func uniqueDatabase(_ prefix: String = "puggledb_test") -> String {
        prefix + "_" + String(UInt64.random(in: 0 ... .max), radix: 16)
    }

    static func pem(at path: String) throws -> CACertificate {
        CACertificate(fileName: URL(fileURLWithPath: path).lastPathComponent, pem: try String(contentsOfFile: path, encoding: .utf8))
    }

    /// Waits for `condition` to hold, checking every 50 ms, up to `limit`.
    static func eventually(within limit: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    /// Operations in `$currentOp` whose comment is `comment`, as an admin sees them.
    static func runningOperations(comment: String, on session: any MongoSession) async throws -> [BSONDocument] {
        let reply = try await session.runCommand([
            "aggregate": .int32(1),
            "pipeline": .array([
                .document(["$currentOp": .document(["allUsers": .bool(true), "idleCursors": .bool(true)])]),
                .document(["$match": .document(["$or": .array([
                    .document(["command.comment": .string(comment)]),
                    .document(["cursor.originatingCommand.comment": .string(comment)]),
                ])])]),
            ]),
            "cursor": .document([:]),
        ], on: "admin")
        return reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.compactMap(\.documentValue) ?? []
    }
}
