import Foundation

/// The tokens a connection's sign-ins share in this run of PuggleDB, so a window's other sessions, a console's own
/// session and a window opened later don't ask the person again:
/// - what Snowflake gave since (an MFA token, an ID token, an OAuth refresh token; the interaction also keeps those in
///   the keychain), and which kept tokens Snowflake refused, so a stale copy in the secrets isn't tried again;
/// - the OAuth access token, kept only in memory, until shortly before it expires.
///
/// Tokens belong to one connection's host, user and sign-in: when those change (Test Connection with edited settings),
/// what was kept for the old ones is forgotten. Only one sign-in of a connection asks the person at a time
/// (`takingTurn`); one that waited finds what the other was given.
struct SnowflakeSignInTokens: Sendable {
    private struct Entry: Sendable {
        var fingerprint: String
        /// Tokens given in this run by kind; a nil value is one Snowflake refused.
        var tokens: [SecretKind: String?] = [:]
        var accessToken: String?
        var accessTokenExpiry: Date?
    }

    private static let entries = LockedValue<[SnowflakeProfile.ID: Entry]>([:])
    private static let turns = LockedValue<[SnowflakeProfile.ID: SnowflakeTurns]>([:])

    let connectionID: SnowflakeProfile.ID
    private let fingerprint: String
    private let secrets: ConnectionSecrets
    /// The time access tokens are checked against.
    var now: @Sendable () -> Date = { Date() }

    init(profile: SnowflakeProfile, secrets: ConnectionSecrets) {
        connectionID = profile.id
        fingerprint = [profile.effectiveHost.lowercased(), String(profile.port), profile.user.trimmingCharacters(in: .whitespaces).uppercased(),
                       String(describing: profile.authentication)].joined(separator: "\u{0}")
        self.secrets = secrets
    }

    /// The token of `kind` to sign in with: the one Snowflake gave in this run, else the secrets' unless Snowflake
    /// refused it; nil when there's none.
    func token(_ kind: SecretKind) -> String? {
        let given = Self.entries.withLock { entries -> String?? in
            guard let entry = entries[connectionID], entry.fingerprint == fingerprint else { return .none }
            return entry.tokens[kind]
        }
        let token: String? = switch given {
        case .some(let kept): kept
        case .none: secrets.snowflakeKeptToken(kind)
        }
        guard let token, !token.isEmpty else { return nil }
        return token
    }

    /// Notes a token Snowflake gave, or (nil) that it refused the kept one.
    func set(_ token: String?, as kind: SecretKind) {
        update { $0.tokens[kind] = .some(token) }
    }

    /// The OAuth access token while it's good for 30 seconds more; nil when there's none.
    var accessToken: String? {
        Self.entries.withLock { entries -> String? in
            guard let entry = entries[connectionID], entry.fingerprint == fingerprint, let token = entry.accessToken else { return nil }
            if let expiry = entry.accessTokenExpiry, expiry.timeIntervalSince(now()) < 30 { return nil }
            return token
        }
    }

    /// Keeps an OAuth access token for `lifetime` seconds (10 minutes when the server doesn't say), or forgets it (nil).
    func setAccessToken(_ token: String?, lifetime: Int?) {
        let expiry = now().addingTimeInterval(TimeInterval(lifetime ?? 600))
        update { entry in
            entry.accessToken = token
            entry.accessTokenExpiry = token == nil ? nil : expiry
        }
    }

    private func update(_ change: @Sendable (inout Entry) -> Void) {
        Self.entries.withLock { entries in
            var entry = entries[connectionID].flatMap { $0.fingerprint == fingerprint ? $0 : nil } ?? Entry(fingerprint: fingerprint)
            change(&entry)
            entries[connectionID] = entry
        }
    }

    /// Runs `body` once no other sign-in of the connection is asking the person (a passcode, a push, the browser), in
    /// the order they asked. Throws `CancellationError` when the task is cancelled while it waits.
    func takingTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let turns = Self.turns.withLock { turns -> SnowflakeTurns in
            if let existing = turns[connectionID] { return existing }
            let created = SnowflakeTurns()
            turns[connectionID] = created
            return created
        }
        try await turns.acquire()
        defer { turns.release() }
        return try await body()
    }

    /// Forgets every connection's tokens of this run, for tests.
    static func forgetAll() {
        entries.withLock { $0 = [:] }
    }
}

extension ConnectionSecrets {
    /// The secret of `kind` among the tokens a Snowflake sign-in keeps.
    fileprivate func snowflakeKeptToken(_ kind: SecretKind) -> String? {
        switch kind {
        case .mfaToken: mfaToken
        case .idToken: idToken
        case .oauthRefreshToken: oauthRefreshToken
        default: nil
        }
    }
}
