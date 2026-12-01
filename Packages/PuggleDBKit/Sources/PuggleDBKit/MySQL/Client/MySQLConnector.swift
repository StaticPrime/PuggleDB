import Foundation

/// What a connection is doing while it connects, for the connecting sheet and the explorer’s status line.
public enum MySQLConnectProgress: Hashable, Sendable {
    /// Reading the user name and password from AWS Secrets Manager.
    case readingSecret
    /// Making the IAM token that signs in in place of a password.
    case makingToken
    /// Looking up the host’s addresses.
    case resolving(host: String)
    /// Connecting to an address.
    case connecting(host: String, port: Int)
    /// A serverless instance that was paused is waking up: the connection waits (15 to 45 seconds, longer after a day
    /// asleep) up to a limit, and says so rather than failing.
    case waitingForServer(elapsed: Duration)
    /// Starting TLS.
    case securing
    /// Signing in as an account.
    case signingIn(user: String)
    /// Connected and signed in.
    case ready

    /// What the connecting sheet says: "Waking the database up (20 seconds so far)…".
    public var sentence: String {
        switch self {
        case .readingSecret: "Reading the user name and password from AWS Secrets Manager…"
        case .makingToken: "Making an IAM sign-in token…"
        case .resolving(let host): "Looking up \(host)…"
        case .connecting(let host, let port): "Connecting to \(host.contains(":") ? "[\(host)]" : host):\(port)…"
        case .waitingForServer(let elapsed): "Waking the database up (\(elapsed.wholeSecondsText) so far)…"
        case .securing: "Securing the connection…"
        case .signingIn(let user): "Signing in as \(user)…"
        case .ready: "Connected."
        }
    }
}

/// PuggleDB’s own MySQL client: the MySQL protocol over Network.framework, with TLS, `caching_sha2_password`,
/// `mysql_native_password` and IAM tokens (`mysql_clear_password`, only over TLS), AWS Secrets Manager, SSH tunnels and
/// proxies, for Amazon Aurora MySQL 3 and 8.4 and MySQL 8.0 and 8.4. It’s the app’s `RelationalConnecting` for Amazon
/// Aurora MySQL and MySQL connections.
///
/// - A paused serverless instance is waited for (`MySQLConnectProgress.waitingForServer`) rather than given up on.
/// - After a failover (a lost connection, or a write refused as read-only on what should be the writer;
///   `AuroraFailover`), connections are opened again to the cluster’s writer.
/// - A refused sign-in throws `DatabaseError.configuration` with a sentence; an unreachable or busy server throws
///   `DatabaseError.connection`.
public struct MySQLConnector: RelationalConnecting {
    /// PuggleDB’s version, sent with the connection attributes.
    public let appVersion: String
    /// Checks SSH servers' host keys (the app’s known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?

    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
    }

    /// Connects with settings that may not be saved yet, reporting each step as it goes (`tunneling`, the AWS steps
    /// `awsCredentials`, `awsSecret` and `iamToken` when the sign-in needs them, `connecting` with TLS,
    /// `authenticating`, `serverVersion`, `listingDatabases`; steps that don’t apply are skipped), and disconnects.
    /// Throws the failing step’s error after reporting it.
    public func test(_ profile: MySQLProfile, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        fatalError("MySQLConnector isn't built yet")
    }

    /// A live session, reporting what it’s doing to `progress`. Throws `DatabaseError` with a sentence when the server
    /// can’t be reached or refuses the sign-in (or AWS refuses the keys), and the server’s error for anything it refuses
    /// later.
    public func connect(_ profile: MySQLProfile, secrets: ConnectionSecrets, progress: (@Sendable (MySQLConnectProgress) -> Void)? = nil) async throws
        -> any MySQLSession {
        fatalError("MySQLConnector isn't built yet")
    }

    public func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await test(try Self.profile(of: saved), secrets: secrets, progress: progress)
    }

    public func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await connect(try Self.profile(of: saved), secrets: secrets)
    }

    /// A saved connection’s MySQL settings, or a sentence for one of another kind.
    private static func profile(of saved: SavedConnection) throws -> MySQLProfile {
        guard let profile = saved.mySQL else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t an Amazon Aurora MySQL or MySQL connection.")
        }
        return profile
    }
}
