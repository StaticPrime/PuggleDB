import Foundation

/// What a connection's sign-ins share in this run of PuggleDB, so a window's other sessions, a console's own session and
/// a window opened later don't send the person to the browser again:
/// - kept only in memory, each until a minute before it expires: the database password GetClusterCredentials or
///   GetCredentials gave, the IAM role's temporary credentials that got it, the ID token or access token the identity
///   provider gave, IAM Identity Center's registration, the IAM role the person chose, the endpoint AWS gave for a
///   connection with no host, and why Redshift refused a pasted token;
/// - the refresh token the identity provider gave in this run (the interaction also keeps it in the keychain), or that
///   the kept one was refused, so a stale copy in the secrets isn't tried again.
///
/// Everything belongs to one connection's endpoint, database, user and sign-in settings: when those change (Test
/// Connection with edited settings), what was kept for the old ones is forgotten. Only one sign-in of a connection asks
/// the person at a time (`takingTurn`); one that waited finds what the other was given, or fails as it did.
struct RedshiftSignInTokens: Sendable {
    /// How long before something expires it stops being used: a minute.
    static let margin: TimeInterval = 60

    private struct Expiring<Value: Sendable>: Sendable {
        var value: Value
        var expiry: Date
    }

    private struct Entry: Sendable {
        var fingerprint: String
        var login: Expiring<RedshiftPasswordCredential>?
        var federation: Expiring<RedshiftSignInFederation>?
        var idToken: Expiring<String>?
        var accessToken: Expiring<String>?
        var role: RedshiftSAMLRole?
        var registration: RedshiftIdentityCenterRegistration?
        /// Where the cluster or workgroup takes connections, as AWS gave it with the role's credentials.
        var endpoint: (host: String, port: Int)?
        /// Why Redshift refused the token pasted last.
        var pastedProblem: String?
        /// The refresh token given in this run; `.some(nil)` when the kept one was refused.
        var refreshToken: String??
    }

    private static let entries = LockedValue<[ConnectionProfile.ID: Entry]>([:])
    private static let turns = LockedValue<[ConnectionProfile.ID: RedshiftSignInTurns]>([:])

    let connectionID: ConnectionProfile.ID
    private let fingerprint: String
    /// The refresh token kept in the keychain when the sign-in started.
    private let keptRefreshToken: String?
    /// The time expiries are checked against.
    var now: @Sendable () -> Date = { Date() }

    /// - Parameters:
    ///   - settings: what the sign-in's tokens depend on: its settings, as text.
    init(target: RedshiftSignInTarget, settings: String, secrets: ConnectionSecrets) {
        connectionID = target.connectionID
        fingerprint = [target.host.lowercased(), String(target.port), target.database, target.user.trimmingCharacters(in: .whitespaces).lowercased(),
                       target.region.lowercased(), String(describing: target.deployment), settings].joined(separator: "\u{0}")
        keptRefreshToken = secrets.oauthRefreshToken.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: In memory

    /// The database password while it's good for a minute more.
    var login: RedshiftPasswordCredential? { read { $0.login.flatMap(valid) } }

    /// Keeps a database password until it expires (or for `fallback` seconds when AWS didn't say), or forgets it (nil).
    func setLogin(_ login: RedshiftPasswordCredential?, fallback: TimeInterval) {
        let expiring = login.map { Expiring(value: $0, expiry: $0.expiration ?? now().addingTimeInterval(fallback)) }
        update { $0.login = expiring }
    }

    /// The IAM role's temporary credentials, with what they ask AWS for, while they're good for a minute more.
    var federation: RedshiftSignInFederation? { read { $0.federation.flatMap(valid) } }

    /// Keeps a role's temporary credentials until they expire, or forgets them (nil).
    func setFederation(_ federation: RedshiftSignInFederation?) {
        let expiring = federation.map { Expiring(value: $0, expiry: $0.credentials.expiration) }
        update { $0.federation = expiring }
    }

    /// The OpenID Connect ID token while it's good for a minute more.
    var idToken: String? { read { $0.idToken.flatMap(valid) } }

    /// Keeps an ID token until it expires (its `exp`, else 10 minutes), or forgets it (nil).
    func setIDToken(_ token: String?) {
        let expiring = token.map { Expiring(value: $0, expiry: RedshiftJWTClaims($0)?.expiration ?? now().addingTimeInterval(600)) }
        update { $0.idToken = expiring }
    }

    /// The access token, and when it expires, while it's good for a minute more.
    var accessToken: (token: String, expiration: Date)? {
        let now = now()
        guard let kept = read({ $0.accessToken }), kept.expiry.timeIntervalSince(now) > Self.margin else { return nil }
        return (kept.value, kept.expiry)
    }

    /// Keeps an access token for `lifetime` seconds (until its `exp`, else for 15 minutes, when the server didn't say),
    /// or forgets it (nil). Returns when it expires.
    @discardableResult
    func setAccessToken(_ token: String?, lifetime: Int?) -> Date? {
        let expiring = token.map { token in
            let expiry = lifetime.map { now().addingTimeInterval(TimeInterval($0)) } ?? RedshiftJWTClaims(token)?.expiration
                ?? now().addingTimeInterval(900)
            return Expiring(value: token, expiry: expiry)
        }
        update { $0.accessToken = expiring }
        return expiring?.expiry
    }

    /// The IAM role the person chose in this run.
    var role: RedshiftSAMLRole? { read { $0.role } }

    func setRole(_ role: RedshiftSAMLRole?) {
        update { $0.role = role }
    }

    /// IAM Identity Center's registration from this run, while it's good.
    var registration: RedshiftIdentityCenterRegistration? {
        let now = now()
        return read { $0.registration.flatMap { $0.isValid(at: now) ? $0 : nil } }
    }

    func setRegistration(_ registration: RedshiftIdentityCenterRegistration?) {
        update { $0.registration = registration }
    }

    /// Where the cluster or workgroup takes connections, as AWS gave it in this run for a connection with no host.
    var endpoint: (host: String, port: Int)? { read { $0.endpoint } }

    func setEndpoint(_ endpoint: (host: String, port: Int)?) {
        update { $0.endpoint = endpoint }
    }

    /// Why Redshift refused the token pasted last, for the next prompt; nil before any was refused.
    var pastedProblem: String? { read { $0.pastedProblem } }

    func setPastedProblem(_ problem: String?) {
        update { $0.pastedProblem = problem }
    }

    // MARK: Refresh tokens

    /// The refresh token to try: the one given in this run, else the keychain's unless it was refused; nil when there's
    /// none.
    var refreshToken: String? {
        let given = read { $0.refreshToken }
        let token: String? = switch given {
        case .some(let kept): kept
        case .none: keptRefreshToken
        }
        guard let token, !token.isEmpty else { return nil }
        return token
    }

    /// Notes a refresh token given in this run, or (nil) that the kept one was refused.
    func setRefreshToken(_ token: String?) {
        update { $0.refreshToken = .some(token) }
    }

    /// Forgets everything kept for the connection in this run but a refresh token.
    func forgetMemory() {
        update { entry in
            entry = Entry(fingerprint: fingerprint, refreshToken: entry.refreshToken)
        }
    }

    // MARK: Turns

    /// Runs `body` once no other sign-in of the connection is asking the person, in the order they asked. A sign-in that
    /// waited while another with the same settings failed (the browser not back in time, the identity provider or AWS
    /// refusing) fails the same way without asking, so the person isn't sent to the browser once more for each session
    /// that was waiting; a sign-in that starts afterwards asks again. A sign-in that was cancelled isn't passed on (the
    /// person's Cancel stops every sign-in it was meant for), nor one that failed for want of someone to ask. Throws
    /// `CancellationError` when the task is cancelled before its turn.
    func takingTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let turns = Self.turns.withLock { turns -> RedshiftSignInTurns in
            if let existing = turns[connectionID] { return existing }
            let created = RedshiftSignInTurns()
            turns[connectionID] = created
            return created
        }
        let ticket = try await turns.acquire()
        if let failure = turns.failure(since: ticket, for: fingerprint) {
            turns.release(failure: nil)
            throw failure
        }
        do {
            try Task.checkCancellation()
            let result = try await body()
            turns.release(failure: nil)
            return result
        } catch {
            turns.release(failure: Self.isPassedOn(error) ? (fingerprint, error) : nil)
            throw error
        }
    }

    /// Whether the sign-ins that waited through a failed one fail the same way: not when it was cancelled, or when there
    /// was nobody to ask (a sign-in that waited may have someone).
    private static func isPassedOn(_ error: any Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        return (error as? RedshiftSignInError)?.reason != .needsPerson
    }

    /// Signs connections out (every one when `connections` is nil): forgets what their sign-ins kept in this run, and
    /// the refresh tokens they were given or started with, so each one's next sign-in goes to the identity provider
    /// again. Their keychain copies are the app's to delete.
    static func signOut(_ connections: Set<ConnectionProfile.ID>?) {
        entries.withLock { entries in
            for (id, entry) in entries where connections?.contains(id) ?? true {
                entries[id] = Entry(fingerprint: entry.fingerprint, refreshToken: .some(nil))
            }
        }
    }

    /// Forgets every connection's tokens of this run, for tests.
    static func forgetAll() {
        entries.withLock { $0 = [:] }
    }

    // MARK: Storage

    private func valid<Value>(_ item: Expiring<Value>) -> Value? {
        item.expiry.timeIntervalSince(now()) > Self.margin ? item.value : nil
    }

    private func read<T: Sendable>(_ body: @Sendable (Entry) -> T?) -> T? {
        let fingerprint = fingerprint
        guard let entry = Self.entries.withLock({ entries -> Entry? in
            guard let entry = entries[connectionID], entry.fingerprint == fingerprint else { return nil }
            return entry
        }) else { return nil }
        return body(entry)
    }

    private func update(_ change: @Sendable (inout Entry) -> Void) {
        let fingerprint = fingerprint
        Self.entries.withLock { entries in
            var entry = entries[connectionID].flatMap { $0.fingerprint == fingerprint ? $0 : nil } ?? Entry(fingerprint: fingerprint)
            change(&entry)
            entries[connectionID] = entry
        }
    }
}
