import Foundation

// Federation through IAM: the identity provider signs the person in, and AWS STS turns what it gives into an IAM role's
// temporary keys.
extension DynamoDBSignInFlow {
    // MARK: SAML

    /// The identity provider's sign-in page for its AWS app. Throws a sentence when there's none, or it isn't HTTPS.
    func samlLoginURL(_ settings: AWSSAMLFederationSettings) throws -> URL {
        guard let url = try AWSSignInError.address(settings.loginURL, named: "identity provider’s sign-in address") else {
            throw AWSSignInError.configuration("Enter the identity provider’s sign-in address for its AWS app: the page that signs you in to AWS.")
        }
        return url
    }

    /// The path the identity provider posts its SAML response to, as the listener reads it: "/saml/".
    static func samlListenPath(_ settings: AWSSAMLFederationSettings) -> String {
        guard let path = cleaned(settings.listenPath) else { return AWSSAMLFederationSettings.defaultListenPath }
        return path.hasPrefix("/") ? path : "/" + path
    }

    /// SAML federation: the identity provider's sign-in page posts its SAML response to the listener, the connection
    /// (or the person) picks one of the IAM roles it offers, and AWS STS gives the role's keys for it
    /// (AssumeRoleWithSAML), for as long as the settings ask and the response's SessionDuration allows.
    func samlKeys(_ settings: AWSSAMLFederationSettings) async throws -> AWSTemporaryCredentials {
        let loginURL = try samlLoginURL(settings)
        let region = try stsRegion()
        let interaction = try person()
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds,
                                               expecting: .samlPost(path: Self.samlListenPath(settings)), interaction: interaction) { _ in loginURL }
        guard let posted = received.samlResponse else {
            throw AWSSignInError(.invalidReply, "The identity provider sent the browser back without a SAML response.")
        }
        let response = try AWSSAMLResponse(posted: posted)
        let role = try await chooseRole(from: response.roles, settings: settings, interaction: interaction)
        var duration = settings.durationSeconds
        if let allowed = response.sessionDuration { duration = min(duration ?? allowed, allowed) }
        let keys = try await securityTokenService(signed: false).assumeRoleWithSAML(roleARN: role.roleARN, principalARN: role.principalARN,
                                                                                    assertion: response.encoded, durationSeconds: duration, region: region)
        memory.setSAMLRole(role)
        return keys
    }

    /// The IAM role to take on: the one the settings name (by ARN, or by name when only one role has it), the only one
    /// offered, the one the person chose earlier in this run, or the one the person chooses now.
    func chooseRole(from roles: [AWSSAMLRole], settings: AWSSAMLFederationSettings, interaction: any DynamoDBSignInInteraction) async throws
        -> AWSSAMLRole {
        if let preferred = Self.cleaned(settings.preferredRole) {
            if let role = roles.first(where: { $0.roleARN == preferred })
                ?? roles.first(where: { $0.roleARN.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return role
            }
            let named = roles.filter { $0.name == preferred }
            if named.count == 1 { return named[0] }
            let offered = roles.map(\.roleARN).joined(separator: ", ")
            throw AWSSignInError.configuration("The identity provider doesn’t offer the IAM role \(preferred) to you. It offers \(offered). Choose "
                + "one of those in the connection’s settings, or leave the role empty to choose when you sign in.")
        }
        if roles.count == 1 { return roles[0] }
        if let chosen = memory.samlRole, roles.contains(chosen) { return chosen }
        return try await interaction.chooseRole(from: roles, for: subject)
    }

    // MARK: OpenID Connect

    /// The path the browser comes back to after an OpenID Connect sign-in.
    static let openIDConnectRedirectPath = "/dynamodb/"

    /// `http://localhost:<port>/dynamodb/`: the redirect address for a listener on `port`, which the identity
    /// provider's app must allow.
    static func openIDConnectRedirectURI(port: UInt16) -> String {
        "http://localhost:\(port)" + openIDConnectRedirectPath
    }

    /// The IAM role the identity provider's users take on. Throws a sentence when the settings name none.
    func webIdentityRole(_ settings: AWSWebIdentitySettings) throws -> String {
        guard let roleARN = Self.cleaned(settings.roleARN) else {
            throw AWSSignInError.configuration("Enter the ARN of the IAM role the identity provider’s users take on, like "
                + "arn:aws:iam::123456789012:role/Analyst.")
        }
        return roleARN
    }

    /// OpenID Connect federation: the identity provider signs the person in with an authorization code and PKCE (or a
    /// kept refresh token skips that), and AWS STS gives the IAM role's keys for its ID token
    /// (AssumeRoleWithWebIdentity), tried once more when AWS STS couldn't reach the identity provider.
    func webIdentityKeys(_ settings: AWSWebIdentitySettings) async throws -> AWSTemporaryCredentials {
        let roleARN = try webIdentityRole(settings)
        let region = try stsRegion()
        let idToken = try await openIDConnectToken(settings)
        let sessionName = Self.cleaned(settings.roleSessionName) ?? AWSJWTClaims(idToken)?.person ?? "PuggleDB"
        let sts = securityTokenService(signed: false)
        var triedAgain = false
        while true {
            do {
                return try await sts.assumeRoleWithWebIdentity(roleARN: roleARN, sessionName: sessionName, token: idToken,
                                                               durationSeconds: settings.durationSeconds, region: region)
            } catch let error as AWSServiceError where error.code == "IDPCommunicationError" && !triedAgain {
                // AWS STS calls this often transient.
                triedAgain = true
            } catch let error as AWSServiceError where ["ExpiredToken", "ExpiredTokenException", "InvalidIdentityToken"].contains(error.code) {
                // A token AWS STS won't take isn't offered to it again.
                memory.setIDToken(nil)
                throw error
            }
        }
    }

    /// An ID token for the person: the one kept while it's good, one a kept refresh token gets, or one from a sign-in
    /// in the browser.
    func openIDConnectToken(_ settings: AWSWebIdentitySettings) async throws -> String {
        if let kept = memory.idToken { return kept }
        var client = try await AWSOAuthClient.openIDConnect(issuerURL: settings.issuerURL, authorizationURL: settings.authorizationURL,
                                                            tokenURL: settings.tokenURL, clientID: settings.clientID,
                                                            clientSecret: Self.cleaned(secrets.clientSecret), scope: settings.scope,
                                                            defaultScopes: ["openid", "offline_access"],
                                                            redirectURI: Self.openIDConnectRedirectURI(port: UInt16(clamping: settings.listenPort)),
                                                            http: http, timeout: timeout)
        if let kept = memory.refreshToken.flatMap(AWSOAuthGrant.init(kept:)), kept.belongs(to: client) {
            do {
                let given = try await client.refreshed(kept.refreshToken, over: http, timeout: timeout)
                if let rotated = given.refreshToken, rotated != kept.refreshToken {
                    await keepRefreshToken(AWSOAuthGrant(refreshToken: rotated, client: client).keptText)
                }
                if let idToken = given.idToken {
                    memory.setIDToken(idToken)
                    return idToken
                }
            } catch is AWSGrantRefused {
                await forgetRefreshToken()
            }
        }
        let interaction = try person()
        let pkce = AWSPKCE()
        let state = AWSPKCE.randomText()
        let nonce = AWSPKCE.randomText()
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds,
                                               expecting: .authorizationCode(state: state, path: Self.openIDConnectRedirectPath),
                                               interaction: interaction) { port in
            client.redirectURI = Self.openIDConnectRedirectURI(port: port)
            return client.authorizationAddress(state: state, challenge: pkce.challenge, nonce: nonce)
        }
        let code = try AWSBrowserSignIn.code(in: received, from: client.providerName)
        let given = try await client.tokens(forCode: code, verifier: pkce.verifier, over: http, timeout: timeout)
        guard let idToken = given.idToken else {
            throw AWSSignInError(.invalidReply, "The identity provider gave no ID token. The scope must include openid.")
        }
        if let claimed = AWSJWTClaims(idToken)?.string("nonce"), claimed != nonce {
            throw AWSSignInError(.refused, "The identity provider’s ID token belongs to another sign-in, so PuggleDB didn’t use it. Sign in again.")
        }
        if let refreshToken = given.refreshToken, !refreshToken.isEmpty {
            await keepRefreshToken(AWSOAuthGrant(refreshToken: refreshToken, client: client).keptText)
        }
        memory.setIDToken(idToken)
        return idToken
    }
}
