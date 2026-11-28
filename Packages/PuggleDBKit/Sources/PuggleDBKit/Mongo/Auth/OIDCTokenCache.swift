import Foundation

/// A token from an identity provider: an access token (a JWT the server checks) or a refresh token. Printing or
/// dumping one shows `****`, so a token never lands in a log or an error.
struct OIDCToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String

    init(_ value: String) {
        self.value = value
    }

    var description: String { ConnectionString.redactionMark }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["value": ConnectionString.redactionMark]) }
}

/// What signing in with an identity provider gives: an access token, and a refresh token when the provider issues one.
struct OIDCTokens: Hashable, Sendable {
    var accessToken: OIDCToken
    var refreshToken: OIDCToken?
    /// How long the provider says the access token lasts. The authentication spec doesn't use it for caching; the
    /// server says when a token has expired (ReauthenticationRequired).
    var expiresIn: Duration?
    /// True when the tokens come from the refresh token and the provider sent no new one, so the old one still works
    /// (OAuth 2.0). Tokens from signing in replace it, with none when the provider sent none.
    var keepsRefreshToken = false
}

/// Gets tokens for MONGODB-OIDC: the authentication spec's human callback. PuggleDB's (`OIDCBrowserFlow`) signs the person
/// in through the browser.
protocol OIDCHumanFlow: Sendable {
    /// Tokens from `provider`: from `refreshToken` when there's one the provider still takes, else by signing the
    /// person in.
    func tokens(for provider: OIDCProviderInfo, refreshToken: OIDCToken?) async throws -> OIDCTokens
}

/// One connection's MONGODB-OIDC tokens for the app's run, shared by every connection its sessions open, so a pool of
/// connections signs the person in once: the authentication spec's client cache. Kept in memory only.
///
/// Only one call to the identity provider runs at a time; one that waits for another finds the token it left. The
/// conversations with the server run outside that turn, as the spec requires.
actor OIDCTokenCache {
    /// The spec's shortest gap between two calls to the identity provider.
    static let callSpacing = Duration.milliseconds(100)

    private(set) var accessToken: OIDCToken?
    private var refreshToken: OIDCToken?
    /// The identity provider the tokens came from.
    private(set) var provider: OIDCProviderInfo?
    private var lastCall: ContinuousClock.Instant?
    private var isCalling = false
    private var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
    private var nextWaiterID = 0

    init() {}

    /// Forgets `token` if it's still the cached access token; a newer one another connection got stays.
    func invalidate(_ token: OIDCToken) {
        if accessToken == token { accessToken = nil }
    }

    /// Forgets the refresh token after the server refused what it gave (the spec's refresh step failing with 18).
    func dropRefreshToken() {
        refreshToken = nil
    }

    /// A new access token from the cached refresh token, or nil when there's no refresh token. When another
    /// connection's call left an access token while this one waited its turn, that's the answer.
    func refreshedAccessToken(using flow: any OIDCHumanFlow) async throws -> OIDCToken? {
        try await beginCall()
        defer { endCall() }
        try Task.checkCancellation()
        if let accessToken { return accessToken }
        guard let refreshToken, let provider else { return nil }
        try await spaceCall()
        let tokens = try await flow.tokens(for: provider, refreshToken: refreshToken)
        store(tokens, from: provider)
        return tokens.accessToken
    }

    /// An access token from `provider`, which this connection's principal step named: the one another connection got
    /// from the same provider while this one waited, or a new sign-in. A new sign-in never uses the cached refresh
    /// token (authentication spec, two-step conversation).
    func signedIn(with provider: OIDCProviderInfo, using flow: any OIDCHumanFlow) async throws -> OIDCToken {
        try await beginCall()
        defer { endCall() }
        try Task.checkCancellation()
        if let accessToken, self.provider == provider { return accessToken }
        try await spaceCall()
        let tokens = try await flow.tokens(for: provider, refreshToken: nil)
        store(tokens, from: provider)
        return tokens.accessToken
    }

    private func store(_ tokens: OIDCTokens, from provider: OIDCProviderInfo) {
        accessToken = tokens.accessToken
        if let refreshed = tokens.refreshToken {
            refreshToken = refreshed
        } else if !tokens.keepsRefreshToken || self.provider != provider {
            refreshToken = nil
        }
        self.provider = provider
    }

    // MARK: One call at a time

    private func beginCall() async throws {
        guard isCalling else {
            isCalling = true
            return
        }
        nextWaiterID += 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiting(id) }
        }
        // `endCall` handed the turn over: `isCalling` is still true.
    }

    private func endCall() {
        if waiting.isEmpty {
            isCalling = false
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiting(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// Waits until the last call is at least `callSpacing` ago, then counts this one.
    private func spaceCall() async throws {
        let clock = ContinuousClock()
        if let lastCall {
            let wait = Self.callSpacing - lastCall.duration(to: clock.now)
            if wait > .zero { try await Task.sleep(for: wait) }
        }
        lastCall = clock.now
    }
}

/// The MONGODB-OIDC state of one connector, which the app keeps for its run: each connection's token cache, and the
/// identity providers the person agreed to sign in with, per connection.
final class OIDCSessions: Sendable {
    /// Whose tokens a cache holds. A connection whose hosts or user change gets new ones, so a token is never sent to a
    /// deployment it wasn't got for.
    struct CacheKey: Hashable, Sendable {
        var connection: ConnectionProfile.ID
        var endpoint: Endpoint
        var principal: String
    }

    /// An agreement to sign in: with this provider and client, for this connection.
    struct Consent: Hashable, Sendable {
        var issuer: String
        var clientID: String
        var connection: ConnectionProfile.ID
    }

    private let caches = LockedValue<[CacheKey: OIDCTokenCache]>([:])
    private let consents = LockedValue<Set<Consent>>([])

    init() {}

    func cache(for key: CacheKey) -> OIDCTokenCache {
        caches.withLock { caches in
            if let cache = caches[key] { return cache }
            let cache = OIDCTokenCache()
            caches[key] = cache
            return cache
        }
    }

    func hasConsent(_ consent: Consent) -> Bool {
        consents.withLock { $0.contains(consent) }
    }

    func recordConsent(_ consent: Consent) {
        consents.withLock { _ = $0.insert(consent) }
    }
}
