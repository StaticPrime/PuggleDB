import Foundation

/// What a DynamoDB connection's sign-ins share in this run of PuggleDB, so its window, its consoles, Test Connection and
/// a window opened later don't each ask AWS or the person again:
/// - kept only in memory, each until shortly before it expires: the keys the connection signs with (after the role it
///   takes on, when it takes one), the keys of the source under that role, IAM Identity Center's access token and
///   registration, OpenID Connect's ID token, the IAM role or the account and role the person chose;
/// - the refresh token given in this run (the interaction also keeps it in the keychain), or that the kept one was
///   refused, so a stale copy in the secrets isn't tried again.
///
/// Everything belongs to one connection's AWS settings, region and endpoints: when those change (Test Connection with
/// edited settings), what was kept for the old ones is forgotten. Only one sign-in of a connection runs at a time
/// (`takingTurn`); one that waited finds what the other was given, or fails as it did. MFA codes are never kept.
struct DynamoDBSignInMemory: Sendable {
    /// How long before an access or ID token expires it stops being used: a minute.
    static let margin: TimeInterval = 60

    private struct Expiring<Value: Sendable>: Sendable {
        var value: Value
        var expiry: Date
    }

    private struct Entry: Sendable {
        var fingerprint: String
        var keys: AWSTemporaryCredentials?
        var baseKeys: AWSTemporaryCredentials?
        /// When the last refresh before the keys ran out failed.
        var quietRefreshFailedAt: Date?
        /// IAM Identity Center's access tokens, by instance (`instanceKey`).
        var accessTokens: [String: Expiring<String>] = [:]
        var idToken: Expiring<String>?
        var registration: AWSIdentityCenterRegistration?
        var samlRole: AWSSAMLRole?
        var assignment: AWSIdentityCenterAssignment?
        /// The refresh token given in this run; `.some(nil)` when the kept one was refused.
        var refreshToken: String??
    }

    private static let entries = LockedValue<[ConnectionProfile.ID: Entry]>([:])
    private static let turns = LockedValue<[ConnectionProfile.ID: AWSSignInTurns]>([:])

    let connectionID: ConnectionProfile.ID
    private let fingerprint: String
    /// The refresh token kept in the keychain when the sign-in started.
    private let keptRefreshToken: String?
    /// The time expiries are checked against.
    var now: @Sendable () -> Date = { Date() }

    init(profile: DynamoDBProfile, secrets: ConnectionSecrets) {
        connectionID = profile.id
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let settings = (try? encoder.encode(profile.aws)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        fingerprint = [String(describing: profile.deployment), profile.effectiveRegion, profile.endpointURL.trimmingCharacters(in: .whitespaces),
                       String(profile.usesFIPS), String(profile.usesDualStack), settings].joined(separator: "\u{0}")
        keptRefreshToken = secrets.oauthRefreshToken.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Keys

    /// The keys the connection signs with, as kept (fresh or not); nil when none are.
    var keys: AWSTemporaryCredentials? { read { $0.keys } }

    func setKeys(_ keys: AWSTemporaryCredentials?) {
        update { entry in
            entry.keys = keys
            entry.quietRefreshFailedAt = nil
        }
    }

    /// When the last refresh that mustn't ask the person failed, while the kept keys still serve; nil when none has
    /// since they were fetched.
    var quietRefreshFailedAt: Date? { read { $0.quietRefreshFailedAt } }

    func setQuietRefreshFailed(at date: Date) {
        update { $0.quietRefreshFailedAt = date }
    }

    /// The source's keys under the role the connection takes on, while they have five minutes to go.
    var baseKeys: AWSTemporaryCredentials? {
        let now = now()
        return read { $0.baseKeys.flatMap { $0.isFresh(at: now) ? $0 : nil } }
    }

    func setBaseKeys(_ keys: AWSTemporaryCredentials?) {
        update { $0.baseKeys = keys }
    }

    // MARK: Tokens

    /// What IAM Identity Center's tokens are kept by: its start URL and region.
    static func instanceKey(startURL: String, region: String) -> String {
        startURL + "\n" + region.lowercased()
    }

    /// IAM Identity Center's access token for the instance (`instanceKey`) while it's good for a minute more.
    func accessToken(for instance: String) -> String? {
        read { $0.accessTokens[instance].flatMap(valid) }
    }

    /// Keeps the instance's access token for `lifetime` seconds (an hour when IAM Identity Center didn't say), or
    /// forgets it (nil).
    func setAccessToken(_ token: String?, lifetime: Int?, for instance: String) {
        let expiring = token.map { Expiring(value: $0, expiry: now().addingTimeInterval(TimeInterval(lifetime ?? 3600))) }
        update { $0.accessTokens[instance] = expiring }
    }

    /// OpenID Connect's ID token while it's good for a minute more.
    var idToken: String? { read { $0.idToken.flatMap(valid) } }

    /// Keeps an ID token until it expires (its `exp`, else 10 minutes), or forgets it (nil).
    func setIDToken(_ token: String?) {
        let expiring = token.map { Expiring(value: $0, expiry: AWSJWTClaims($0)?.expiration ?? now().addingTimeInterval(600)) }
        update { $0.idToken = expiring }
    }

    /// IAM Identity Center's registration from this run, while it's good.
    var registration: AWSIdentityCenterRegistration? {
        let now = now()
        return read { $0.registration.flatMap { $0.isValid(at: now) ? $0 : nil } }
    }

    func setRegistration(_ registration: AWSIdentityCenterRegistration?) {
        update { $0.registration = registration }
    }

    // MARK: Choices

    /// The IAM role the person chose from a SAML response in this run.
    var samlRole: AWSSAMLRole? { read { $0.samlRole } }

    func setSAMLRole(_ role: AWSSAMLRole?) {
        update { $0.samlRole = role }
    }

    /// The account and role the person chose from IAM Identity Center's in this run.
    var assignment: AWSIdentityCenterAssignment? { read { $0.assignment } }

    func setAssignment(_ assignment: AWSIdentityCenterAssignment?) {
        update { $0.assignment = assignment }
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

    /// Forgets the keys AWS refused, and the source's keys under them, so the next request fetches them again.
    func forgetKeys() {
        update { entry in
            entry.keys = nil
            entry.baseKeys = nil
            entry.quietRefreshFailedAt = nil
        }
    }

    // MARK: Turns

    /// Runs `body` once no other sign-in of the connection is running, in the order they asked. A sign-in that waited
    /// while another with the same settings failed (the person cancelling the MFA prompt, the browser not back in time,
    /// AWS refusing) fails the same way without asking again; one that starts afterwards asks again. A sign-in that was
    /// cancelled isn't passed on, nor one that failed for want of someone to ask. Throws `CancellationError` when the
    /// task is cancelled before its turn.
    func takingTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let turns = Self.turns.withLock { turns -> AWSSignInTurns in
            if let existing = turns[connectionID] { return existing }
            let created = AWSSignInTurns()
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
        return (error as? AWSSignInError)?.reason != .needsPerson
    }

    // MARK: Storage

    private func valid<Value>(_ expiring: Expiring<Value>) -> Value? {
        expiring.expiry.timeIntervalSince(now()) > Self.margin ? expiring.value : nil
    }

    private func read<T: Sendable>(_ body: @Sendable (Entry) -> T) -> T {
        let connectionID = connectionID
        let fingerprint = fingerprint
        let entry = Self.entries.withLock { entries -> Entry in
            entries[connectionID].flatMap { $0.fingerprint == fingerprint ? $0 : nil } ?? Entry(fingerprint: fingerprint)
        }
        return body(entry)
    }

    private func update(_ change: @Sendable (inout Entry) -> Void) {
        let connectionID = connectionID
        let fingerprint = fingerprint
        Self.entries.withLock { entries in
            var entry = entries[connectionID].flatMap { $0.fingerprint == fingerprint ? $0 : nil } ?? Entry(fingerprint: fingerprint)
            change(&entry)
            entries[connectionID] = entry
        }
    }

    /// Forgets everything kept for one connection.
    static func forget(_ connectionID: ConnectionProfile.ID) {
        entries.withLock { $0[connectionID] = nil }
    }

    /// Forgets everything kept for every connection: for tests.
    static func forgetAll() {
        entries.set([:])
    }
}
