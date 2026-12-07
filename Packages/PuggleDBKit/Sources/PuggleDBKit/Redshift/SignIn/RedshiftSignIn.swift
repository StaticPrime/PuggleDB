import Foundation

/// Signs a Redshift connection in through an identity provider, and gives the wire client what to sign in with:
/// - single sign-on in the browser: SAML or OpenID Connect federation through IAM, where an IAM role's temporary
///   credentials get the database user a temporary password, or IAM Identity Center, whose access token Redshift reads
///   itself;
/// - an identity provider's token for Redshift's native identity provider integration: Microsoft Entra ID's, from a
///   sign-in in the browser, or one the person pastes.
///
/// What each step gives is kept for the connection (`RedshiftSignInTokens`): in memory until shortly before it expires,
/// and a refresh token in the keychain, so the connection's other sessions, its consoles and windows opened later don't
/// send the person to the browser again. Only one sign-in of a connection asks the person at a time, and one that waited
/// takes what the other got, or fails as it did (the browser not back in time, a refusal) rather than asking again.
/// When there's nobody to ask (a task on a schedule), a sign-in that needs the person fails with a sentence saying so.
struct RedshiftSignIn: Sendable {
    /// How the connection signs in.
    enum Method: Hashable, Sendable {
        case singleSignOn(RedshiftSSOSettings)
        case identityProviderToken(RedshiftTokenSettings)
    }

    let target: RedshiftSignInTarget
    let method: Method
    let secrets: ConnectionSecrets
    /// The person; nil when there's nobody to ask.
    let interaction: (any RedshiftSignInInteraction)?
    /// Gets the database user's temporary password with an IAM role's credentials.
    let databaseLogins: any RedshiftDatabaseLoginIssuer
    /// Sends the requests to identity providers.
    var http: any RedshiftSignInHTTP = RedshiftURLSessionHTTP()
    /// Sends AWS STS's and IAM Identity Center's requests, unsigned (tests shorten its waits).
    var aws = AWSHTTPClient()
    /// How long a request to an identity provider may wait for its reply, in seconds.
    var timeout: TimeInterval = 30
    /// The time expiries are checked against.
    var now: @Sendable () -> Date = { Date() }

    init(target: RedshiftSignInTarget, method: Method, secrets: ConnectionSecrets, interaction: (any RedshiftSignInInteraction)?,
         databaseLogins: any RedshiftDatabaseLoginIssuer) {
        self.target = target
        self.method = method
        self.secrets = secrets
        self.interaction = interaction
        self.databaseLogins = databaseLogins
    }

    /// What the connection's sign-ins share in this run, for these settings.
    var tokens: RedshiftSignInTokens {
        var tokens = RedshiftSignInTokens(target: target, settings: settingsText, secrets: secrets)
        tokens.now = now
        return tokens
    }

    /// The settings as text: what was kept for other settings isn't used for these.
    private var settingsText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data? = switch method {
        case .singleSignOn(let settings): try? encoder.encode(settings)
        case .identityProviderToken(let settings): try? encoder.encode(settings)
        }
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// AWS STS, sending through `aws`.
    var sts: AWSSecurityTokenService {
        var sts = AWSSecurityTokenService()
        sts.http = aws
        return sts
    }

    // MARK: Signing in

    /// What the wire client signs in with: what was kept while it's good, else what a new sign-in gives. Throws
    /// `RedshiftSignInError` with a sentence, AWS's refusal (`AWSServiceError`), `DatabaseError.connection` when AWS
    /// can't be reached, or `CancellationError` when the person cancels.
    func credentials() async throws -> RedshiftCredential {
        let tokens = tokens
        if let kept = kept(tokens) { return kept }
        return try await tokens.takingTurn {
            if let kept = kept(tokens) { return kept }
            return try await signIn(tokens)
        }
    }

    /// Redshift refused what the sign-in gave last, so it's forgotten: the next sign-in asks AWS for another password,
    /// or the identity provider for another token, or the person for another pasted token, saying why (`problem`, in
    /// Redshift's words when it gave them).
    func refused(problem: String? = nil) {
        let tokens = tokens
        switch method {
        case .singleSignOn(let settings):
            if settings.signsInThroughIAM {
                tokens.setLogin(nil, fallback: 0)
            } else {
                tokens.setAccessToken(nil, lifetime: nil)
            }
        case .identityProviderToken(let settings):
            switch settings.source {
            case .browser:
                tokens.setAccessToken(nil, lifetime: nil)
            case .pasted:
                RedshiftPastedTokens.forget(target.connectionID)
                tokens.setPastedProblem(Self.cleaned(problem) ?? "Redshift refused the token pasted last. Paste a new one.")
            }
        }
    }

    /// What was kept for the connection, while it's good.
    private func kept(_ tokens: RedshiftSignInTokens) -> RedshiftCredential? {
        switch method {
        case .singleSignOn(let settings):
            if settings.signsInThroughIAM { return tokens.login.map { .password($0) } }
            return tokens.accessToken.map { identityCenterCredentials($0.token, expiration: $0.expiration, settings: settings) }
        case .identityProviderToken(let settings):
            switch settings.source {
            case .browser:
                return tokens.accessToken.map { entraCredentials($0.token, expiration: $0.expiration, settings: settings) }
            case .pasted:
                guard let token = RedshiftPastedTokens.pastedToken(for: target.connectionID) else { return nil }
                if let expiration = RedshiftJWTClaims(token)?.expiration, expiration <= now() {
                    RedshiftPastedTokens.forget(target.connectionID)
                    tokens.setPastedProblem("The token pasted last has expired. Paste a new one.")
                    return nil
                }
                return pastedCredentials(token, settings: settings)
            }
        }
    }

    /// A new sign-in, as the method says.
    private func signIn(_ tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        switch method {
        case .singleSignOn(let settings):
            switch settings.kind {
            case .saml: try await samlSignIn(settings, tokens: tokens)
            case .oidc: try await openIDConnectSignIn(settings, tokens: tokens)
            case .identityCenter: try await identityCenterSignIn(settings, tokens: tokens)
            }
        case .identityProviderToken(let settings):
            switch settings.source {
            case .browser: try await entraSignIn(settings, tokens: tokens)
            case .pasted: try await pastedSignIn(settings, tokens: tokens)
            }
        }
    }

    // MARK: The person

    /// The person, for what only they can do; throws a sentence saying so when there's nobody to ask.
    func person() throws -> any RedshiftSignInInteraction {
        guard let interaction else {
            throw RedshiftSignInError(.needsPerson, "“\(target.connectionName)” signs in through the browser, which needs someone at the Mac. Connect from its window first; PuggleDB then reuses the sign-in until it expires.")
        }
        return interaction
    }

    /// Sends the person to the browser, at the address `address` makes for the listener's port, shows that the sign-in
    /// waits for them, and returns what the browser brought back to the listener on 127.0.0.1. The wait ends after
    /// `timeoutSeconds` (at least 10), or with `CancellationError` when the person cancels.
    func browserSignIn(port: Int, timeoutSeconds: Int, expecting expected: RedshiftSignInListener.Expected, interaction: any RedshiftSignInInteraction,
                       address: (UInt16) async throws -> URL) async throws -> RedshiftSignInListener.Received {
        guard let requested = UInt16(exactly: port) else {
            throw RedshiftSignInError.configuration("\(port) isn’t a port the browser can come back to. Use one from 1024 to 65535.")
        }
        let listener = RedshiftSignInListener(port: requested, expecting: expected)
        defer { listener.stop() }
        let url = try await address(try await listener.start())
        let subject = target.subject
        await interaction.signInWaiting(.browser(url), for: subject)
        do {
            try await interaction.openInBrowser(url, for: subject)
            let timeout = max(timeoutSeconds, RedshiftSSOSettings.minimumResponseTimeoutSeconds)
            let received = try await listener.received(within: .seconds(timeout))
            await interaction.signInWaiting(nil, for: subject)
            return received
        } catch {
            await interaction.signInWaiting(nil, for: subject)
            throw error
        }
    }

    /// The code the browser brought back; the identity provider's refusal in a sentence when it sent an error instead.
    static func code(in received: RedshiftSignInListener.Received, from provider: String) throws -> String {
        if let error = received.error {
            let said = cleaned(received.errorDescription)
            let detail = "\(provider) said: " + (said.map { $0 + " (\(error))" } ?? error)
            switch error {
            case "access_denied":
                throw RedshiftSignInError(.refused, "\(provider) didn’t sign you in: the sign-in was declined, or this account may not use the app.", detail: detail)
            case "consent_required", "interaction_required", "login_required":
                throw RedshiftSignInError(.refused, "\(provider) needs more from you before it signs you in. Sign in again and finish every step in the browser.",
                                          detail: detail)
            default:
                throw RedshiftSignInError(.refused, "\(provider) didn’t sign you in.", detail: detail)
            }
        }
        guard let code = received.code else {
            throw RedshiftSignInError(.invalidReply, "\(provider) sent the browser back without a sign-in code.")
        }
        return code
    }

    // MARK: Refresh tokens

    /// Keeps a refresh token the identity provider gave, as the keychain keeps it (with what it belongs to): for this
    /// run, and in the keychain through the interaction.
    func keepRefreshToken(_ kept: String?, tokens: RedshiftSignInTokens) async {
        guard let kept, !kept.isEmpty else { return }
        tokens.setRefreshToken(kept)
        await interaction?.keep(kept, as: .oauthRefreshToken, for: target.subject)
    }

    /// Keeps a refresh token `client`'s identity provider gave, with the token endpoint and client it belongs to.
    func keepRefreshToken(_ token: String?, from client: RedshiftOAuthClient, tokens: RedshiftSignInTokens) async {
        guard let token, !token.isEmpty else { return }
        await keepRefreshToken(RedshiftOAuthGrant(refreshToken: token, client: client).keptText, tokens: tokens)
    }

    /// Forgets the refresh token that was refused, here and in the keychain, so it isn't tried again.
    func forgetRefreshToken(_ tokens: RedshiftSignInTokens) async {
        tokens.setRefreshToken(nil)
        await interaction?.keep(nil, as: .oauthRefreshToken, for: target.subject)
    }

    /// New tokens from an identity provider for the kept refresh token; nil when there's none for `client`, or when the
    /// identity provider refused it (then it's forgotten).
    func refreshedTokens(_ client: RedshiftOAuthClient, tokens: RedshiftSignInTokens) async throws -> RedshiftOAuthTokens? {
        guard let kept = tokens.refreshToken.flatMap(RedshiftOAuthGrant.init(kept:)), kept.belongs(to: client) else { return nil }
        do {
            let given = try await client.refreshed(kept.refreshToken, over: http, timeout: timeout)
            if let rotated = given.refreshToken, rotated != kept.refreshToken { await keepRefreshToken(rotated, from: client, tokens: tokens) }
            return given
        } catch is RedshiftGrantRefused {
            await forgetRefreshToken(tokens)
            return nil
        }
    }

    // MARK: Support

    /// The text trimmed; nil when that leaves nothing.
    static func cleaned(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
