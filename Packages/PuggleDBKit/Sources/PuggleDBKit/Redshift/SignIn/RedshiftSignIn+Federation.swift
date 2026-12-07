import Foundation

// Federation through IAM: the identity provider signs the person in, AWS STS turns what it gives into an IAM role's
// temporary credentials, and those get the database user a temporary password.
extension RedshiftSignIn {
    // MARK: SAML

    /// SAML federation: the identity provider's sign-in page posts its SAML response to the listener, the person (or
    /// the connection) picks one of the IAM roles it offers, AWS STS gives the role's credentials for it
    /// (AssumeRoleWithSAML), and GetClusterCredentials or GetCredentials gives the password, for the database user and
    /// groups the response names unless the connection names its own.
    func samlSignIn(_ settings: RedshiftSSOSettings, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        if let login = try await keptFederationLogin(tokens) { return login }
        let region = try federationRegion()
        guard let loginURL = try RedshiftSignInError.address(settings.loginURL, named: "identity provider’s sign-in address") else {
            throw RedshiftSignInError.configuration("Enter the identity provider’s sign-in address for its AWS app: the page that signs you in to AWS.")
        }
        let interaction = try person()
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds, expecting: .samlResponse,
                                               interaction: interaction) { _ in loginURL }
        guard let posted = received.samlResponse else {
            throw RedshiftSignInError(.invalidReply, "The identity provider sent the browser back without a SAML response.")
        }
        let response = try RedshiftSAMLResponse(posted: posted)
        let request = try RedshiftDatabaseLoginRequest(target: target, settings: settings, saml: response, tokenUser: nil)
        let role = try await chooseRole(from: response.roles, settings: settings, tokens: tokens, interaction: interaction)
        let credentials = try await sts.assumeRoleWithSAML(roleARN: role.roleARN, principalARN: role.principalARN, assertion: response.encoded,
                                                           region: region)
        tokens.setRole(role)
        let federation = RedshiftSignInFederation(credentials: credentials, request: request, roleARN: role.roleARN)
        tokens.setFederation(federation)
        return try await databaseLogin(federation, tokens: tokens)
    }

    /// The IAM role to sign in with: the one the connection names (by ARN, or by name when only one role has it), the
    /// only one offered, the one the person chose earlier in this run, or the one the person chooses now.
    func chooseRole(from roles: [RedshiftSAMLRole], settings: RedshiftSSOSettings, tokens: RedshiftSignInTokens,
                    interaction: any RedshiftSignInInteraction) async throws -> RedshiftSAMLRole {
        if let preferred = Self.cleaned(settings.preferredRole) {
            if let role = roles.first(where: { $0.roleARN == preferred })
                ?? roles.first(where: { $0.roleARN.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return role
            }
            let named = roles.filter { $0.name == preferred }
            if named.count == 1 { return named[0] }
            let offered = roles.map(\.roleARN).joined(separator: ", ")
            throw RedshiftSignInError.configuration("The identity provider doesn’t offer the IAM role \(preferred) to you. It offers \(offered). Choose one of those in the connection’s settings, or leave the role empty to choose when you sign in.")
        }
        if roles.count == 1 { return roles[0] }
        if let chosen = tokens.role, roles.contains(chosen) { return chosen }
        return try await interaction.chooseRole(from: roles, for: target.subject)
    }

    // MARK: OpenID Connect

    /// OpenID Connect federation: the identity provider signs the person in with an authorization code and PKCE (or a
    /// kept refresh token skips that), AWS STS gives the IAM role's credentials for its ID token
    /// (AssumeRoleWithWebIdentity), and GetClusterCredentials or GetCredentials gives the password, for the
    /// connection's database user, else the person the ID token names.
    func openIDConnectSignIn(_ settings: RedshiftSSOSettings, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        if let login = try await keptFederationLogin(tokens) { return login }
        let region = try federationRegion()
        guard let roleARN = Self.cleaned(settings.roleARN) else {
            throw RedshiftSignInError.configuration("Enter the ARN of the IAM role the identity provider’s users take on, like arn:aws:iam::123456789012:role/Analyst.")
        }
        let idToken = try await openIDConnectToken(settings, tokens: tokens)
        let person = RedshiftJWTClaims(idToken)?.person
        let request = try RedshiftDatabaseLoginRequest(target: target, settings: settings, saml: nil, tokenUser: person)
        let sessionName = Self.cleaned(settings.roleSessionName) ?? person ?? Self.cleaned(target.user) ?? "PuggleDB"
        let credentials: AWSTemporaryCredentials
        do {
            credentials = try await sts.assumeRoleWithWebIdentity(roleARN: roleARN, sessionName: sessionName, token: idToken, region: region)
        } catch let error as AWSServiceError where ["ExpiredToken", "ExpiredTokenException", "InvalidIdentityToken"].contains(error.code) {
            // A token AWS STS won't take isn't offered to it again.
            tokens.setIDToken(nil)
            throw error
        }
        let federation = RedshiftSignInFederation(credentials: credentials, request: request, roleARN: roleARN)
        tokens.setFederation(federation)
        return try await databaseLogin(federation, tokens: tokens)
    }

    /// An ID token for the person: the one kept while it's good, one a kept refresh token gets, or one from a sign-in
    /// in the browser.
    func openIDConnectToken(_ settings: RedshiftSSOSettings, tokens: RedshiftSignInTokens) async throws -> String {
        if let kept = tokens.idToken { return kept }
        var client = try await RedshiftOAuthClient.openIDConnect(settings, clientSecret: Self.cleaned(secrets.clientSecret),
                                                                  port: UInt16(clamping: settings.listenPort), http: http, timeout: timeout)
        if let given = try await refreshedTokens(client, tokens: tokens), let idToken = given.idToken {
            tokens.setIDToken(idToken)
            return idToken
        }
        let interaction = try person()
        let pkce = RedshiftPKCE()
        let state = RedshiftPKCE.randomText()
        let nonce = RedshiftPKCE.randomText()
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds,
                                               expecting: .authorizationCode(state: state, path: RedshiftOAuthClient.redirectPath),
                                               interaction: interaction) { port in
            client.redirectURI = RedshiftOAuthClient.redirectURI(port: port)
            return client.authorizationAddress(state: state, challenge: pkce.challenge, nonce: nonce)
        }
        let code = try Self.code(in: received, from: client.providerName)
        let given = try await client.tokens(forCode: code, verifier: pkce.verifier, over: http, timeout: timeout)
        guard let idToken = given.idToken else {
            throw RedshiftSignInError(.invalidReply, "The identity provider gave no ID token. The scope must include openid.")
        }
        if let claimed = RedshiftJWTClaims(idToken)?.string("nonce"), claimed != nonce {
            throw RedshiftSignInError(.refused, "The identity provider’s ID token belongs to another sign-in, so PuggleDB didn’t use it. Sign in again.")
        }
        await keepRefreshToken(given.refreshToken, from: client, tokens: tokens)
        tokens.setIDToken(idToken)
        return idToken
    }

    // MARK: The database password

    /// The password for the role's credentials kept in this run; nil when none are kept, or when AWS no longer takes
    /// them (then they're forgotten, and the person signs in again).
    func keptFederationLogin(_ tokens: RedshiftSignInTokens) async throws -> RedshiftCredential? {
        guard let federation = tokens.federation else { return nil }
        do {
            return try await databaseLogin(federation, tokens: tokens)
        } catch let error as AWSServiceError where error.isCredentialFailure {
            tokens.setFederation(nil)
            return nil
        }
    }

    /// The database user's temporary password, with the role's credentials, kept until it expires.
    func databaseLogin(_ federation: RedshiftSignInFederation, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        let login: RedshiftPasswordCredential
        do {
            login = try await databaseLogins.databaseLogin(federation.request, using: federation.credentials.credentials)
        } catch {
            throw federation.request.refusal(error, role: federation.roleARN)
        }
        tokens.setLogin(login, fallback: TimeInterval(federation.request.durationSeconds ?? RedshiftSSOSettings.defaultDurationSeconds))
        return .password(login)
    }

    // MARK: The endpoint

    /// Where the cluster or workgroup takes connections, for a connection that names no host: asked of AWS
    /// (DescribeClusters or GetWorkgroup) with the IAM role's credentials the sign-in kept, then kept for the run. Nil
    /// when the connection doesn't sign in through IAM, or holds no role credentials now. Throws AWS's sentence when the
    /// cluster or workgroup can't take connections or isn't there, and one for someone without AWS keys when the role
    /// may not ask.
    func endpoint() async throws -> (host: String, port: Int)? {
        guard case .singleSignOn(let settings) = method, settings.signsInThroughIAM else { return nil }
        let tokens = tokens
        if let kept = tokens.endpoint { return kept }
        guard let federation = tokens.federation else { return nil }
        var client = RedshiftAWSClient(region: target.region, credentials: federation.credentials.credentials)
        client.http = aws
        let found: (host: String, port: Int)
        do {
            found = try await client.endpoint(of: federation.request.awsTarget)
        } catch let error as AWSServiceError where error.isAccessDenied {
            throw federation.request.lookupRefusal(error, role: federation.roleARN)
        }
        tokens.setEndpoint(found)
        return found
    }

    /// The region AWS STS and the database password are asked for in: the cluster's or workgroup's.
    func federationRegion() throws -> String {
        guard let region = Self.cleaned(target.region) else {
            throw RedshiftSignInError.configuration("Enter the AWS region of the cluster or workgroup, like us-west-2: signing in through IAM asks AWS there.")
        }
        return region
    }
}
