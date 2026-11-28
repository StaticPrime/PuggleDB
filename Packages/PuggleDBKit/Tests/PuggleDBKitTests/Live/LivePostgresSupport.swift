import Foundation
@testable import PuggleDBKit

/// The PostgreSQL client's live suites run only when environment variables name servers (each a `postgresql://` URI
/// whose password is used as the secret), so plain `swift test` passes anywhere. With Docker and `postgres:17-alpine`:
///
/// - `PUGGLEDB_LIVE_PG_URI`: a superuser on a server without TLS (see `PGLive`), `postgresql://postgres:pug@127.0.0.1:55400/postgres`.
/// - `PUGGLEDB_LIVE_PG_SCRAM_URI`, `PUGGLEDB_LIVE_PG_MD5_URI`, `PUGGLEDB_LIVE_PG_TRUST_URI`: users of that server who sign in
///   with SCRAM, with an MD5 password (made after `SET password_encryption = md5`, with an `md5` line in pg_hba.conf), and
///   with a `trust` line.
/// - `PUGGLEDB_LIVE_PG_TLS_URI` with `PUGGLEDB_LIVE_PG_TLS_CA` (the CA's PEM file): a server with `ssl = on` whose
///   certificate, signed by that CA, names `localhost`, and whose pg_hba.conf has `hostssl … cert` for the client
///   certificate's user, `hostnossl … reject` and `hostssl … scram-sha-256`. Optional: `PUGGLEDB_LIVE_PG_TLS_WRONG_CA`
///   (another CA's PEM), `PUGGLEDB_LIVE_PG_TLS_CLIENT_P12` with `PUGGLEDB_LIVE_PG_TLS_CLIENT_P12_PASSWORD` and
///   `PUGGLEDB_LIVE_PG_TLS_CLIENT_USER` (a client certificate the CA signed, for that user).
/// - `PUGGLEDB_LIVE_PG_READONLY_URI`: a second server started with `default_transaction_read_only = on`, for
///   target_session_attrs.
/// - SSH: `PUGGLEDB_LIVE_PG_SSH` (`user:password@host:port`, a server that allows TCP forwarding) and
///   `PUGGLEDB_LIVE_PG_SSH_TARGET_URI`, the plain server as the SSH server reaches it (a name only its network knows);
///   optional `PUGGLEDB_LIVE_PG_SSH_TLS_TARGET_URI`, the TLS server as the SSH server reaches it, by a name its
///   certificate lists.
/// - Proxies: `PUGGLEDB_LIVE_PG_SOCKS` and `PUGGLEDB_LIVE_PG_HTTP_PROXY` (`host:port`), and the same with `_AUTH` for
///   proxies that need `user:password@host:port`, with `PUGGLEDB_LIVE_PG_PROXY_TARGET_URI`, the plain server as the
///   proxies reach it. Optional: `PUGGLEDB_LIVE_PG_PROXY_SSH_SERVER`, the SSH server as the proxies reach it
///   (`host:port`), to carry the SSH connection through them.
enum PGLiveServers {
    static let environment = ProcessInfo.processInfo.environment

    static var scramURI: String? { environment["PUGGLEDB_LIVE_PG_SCRAM_URI"] }
    static var md5URI: String? { environment["PUGGLEDB_LIVE_PG_MD5_URI"] }
    static var trustURI: String? { environment["PUGGLEDB_LIVE_PG_TRUST_URI"] }
    static var tlsURI: String? { environment["PUGGLEDB_LIVE_PG_TLS_URI"] }
    static var tlsCAPath: String? { environment["PUGGLEDB_LIVE_PG_TLS_CA"] }
    static var tlsWrongCAPath: String? { environment["PUGGLEDB_LIVE_PG_TLS_WRONG_CA"] }
    static var tlsClientP12Path: String? { environment["PUGGLEDB_LIVE_PG_TLS_CLIENT_P12"] }
    static var tlsClientP12Password: String? { environment["PUGGLEDB_LIVE_PG_TLS_CLIENT_P12_PASSWORD"] }
    static var tlsClientUser: String? { environment["PUGGLEDB_LIVE_PG_TLS_CLIENT_USER"] }
    static var readOnlyURI: String? { environment["PUGGLEDB_LIVE_PG_READONLY_URI"] }
    static var ssh: String? { environment["PUGGLEDB_LIVE_PG_SSH"] }
    static var sshTargetURI: String? { environment["PUGGLEDB_LIVE_PG_SSH_TARGET_URI"] }
    static var sshTLSTargetURI: String? { environment["PUGGLEDB_LIVE_PG_SSH_TLS_TARGET_URI"] }
    static var socks: String? { environment["PUGGLEDB_LIVE_PG_SOCKS"] }
    static var socksWithCredentials: String? { environment["PUGGLEDB_LIVE_PG_SOCKS_AUTH"] }
    static var httpProxy: String? { environment["PUGGLEDB_LIVE_PG_HTTP_PROXY"] }
    static var httpProxyWithCredentials: String? { environment["PUGGLEDB_LIVE_PG_HTTP_PROXY_AUTH"] }
    static var proxyTargetURI: String? { environment["PUGGLEDB_LIVE_PG_PROXY_TARGET_URI"] }
    static var proxySSHServer: String? { environment["PUGGLEDB_LIVE_PG_PROXY_SSH_SERVER"] }

    static var hasTLS: Bool { tlsURI != nil && tlsCAPath != nil }
    static var hasSSH: Bool { ssh != nil && sshTargetURI != nil }

    static let connector = PostgresClientConnector(appVersion: "0.0.0-tests")

    /// A request for `uri` with its password as the secret; `configure` changes the profile after.
    static func request(_ uri: String, secrets: ConnectionSecrets? = nil, _ configure: (inout PostgresProfile) -> Void = { _ in }) throws -> PostgresConnectionRequest {
        var (profile, password) = try PostgresConnectionString.parse(uri)
        profile.name = "Live test"
        profile.connectTimeoutSeconds = profile.connectTimeoutSeconds ?? 10
        configure(&profile)
        var allSecrets = secrets ?? ConnectionSecrets()
        if allSecrets.password == nil { allSecrets.password = password }
        return PostgresConnectionRequest(profile: profile, secrets: allSecrets)
    }

    static func connect(_ uri: String, _ configure: (inout PostgresProfile) -> Void = { _ in }) async throws -> any PostgresSession {
        try await connector.connect(try request(uri, configure))
    }

    static func ca(_ path: String?) throws -> CACertificate {
        try Live.pem(at: path ?? "")
    }

    /// `user:password@host:port`, split.
    static func sshServer() -> (host: String, port: Int, user: String, password: String)? {
        guard let text = ssh, let at = text.lastIndex(of: "@") else { return nil }
        let credentials = text[..<at]
        guard let colon = credentials.firstIndex(of: ":"), let address = HostAddress(hostPort: String(text[text.index(after: at)...])) else { return nil }
        return (address.host, address.effectivePort, String(credentials[..<colon]), String(credentials[credentials.index(after: colon)...]))
    }
}
