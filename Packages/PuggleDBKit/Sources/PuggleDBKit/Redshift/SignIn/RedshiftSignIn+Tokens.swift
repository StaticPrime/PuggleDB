import Foundation

// Sign-ins whose token Redshift reads itself: IAM Identity Center's access token, Microsoft Entra ID's through
// Redshift's native identity provider integration, and a pasted token.
extension RedshiftSignIn {
    // MARK: IAM Identity Center

    /// IAM Identity Center: a kept refresh token gets a new access token; otherwise PuggleDB registers itself with the
    /// instance (once per run), the person signs in with an authorization code and PKCE, and CreateToken gives the
    /// access token, which Redshift reads itself (`idp_type` AwsIdc, `token_type` ACCESS_TOKEN).
    func identityCenterSignIn(_ settings: RedshiftSSOSettings, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        guard let issuer = try RedshiftSignInError.address(settings.issuerURL, named: "IAM Identity Center issuer URL") else {
            throw RedshiftSignInError.configuration("Enter the IAM Identity Center instance’s issuer URL, shown in its settings, like https://identitycenter.amazonaws.com/ssoins-1234567890abcdef.")
        }
        guard let region = Self.cleaned(settings.region) ?? Self.cleaned(target.region) else {
            throw RedshiftSignInError.configuration("Enter the IAM Identity Center instance’s region, like us-east-1.")
        }
        let issuerURL = issuer.absoluteString
        var client = RedshiftIdentityCenterClient(aws: aws, region: region, issuerURL: issuerURL, displayName: identityCenterDisplayName(settings))
        client.now = now

        if let kept = tokens.refreshToken.flatMap(RedshiftIdentityCenterGrant.init(kept:)),
           kept.registration.matches(issuerURL: issuerURL, region: region), kept.registration.isValid(at: now()) {
            do {
                let given = try await client.refreshed(kept.refreshToken, registration: kept.registration)
                tokens.setRegistration(kept.registration)
                if let rotated = given.refreshToken, rotated != kept.refreshToken {
                    await keepRefreshToken(RedshiftIdentityCenterGrant(refreshToken: rotated, registration: kept.registration).keptText, tokens: tokens)
                }
                let expiration = tokens.setAccessToken(given.accessToken, lifetime: given.lifetime)
                return identityCenterCredentials(given.accessToken, expiration: expiration, settings: settings)
            } catch is RedshiftGrantRefused {
                await forgetRefreshToken(tokens)
            }
        }

        let interaction = try person()
        let pkce = RedshiftPKCE()
        let state = RedshiftPKCE.randomText()
        var registration: RedshiftIdentityCenterRegistration?
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds,
                                               expecting: .authorizationCode(state: state, path: "/"), interaction: interaction) { port in
            let redirectURI = "http://127.0.0.1:\(port)"
            let current: RedshiftIdentityCenterRegistration
            if let kept = tokens.registration, kept.matches(issuerURL: issuerURL, region: region, redirectURI: redirectURI) {
                current = kept
            } else {
                current = try await client.register(redirectURI: redirectURI)
                tokens.setRegistration(current)
            }
            registration = current
            return client.authorizationAddress(current, state: state, challenge: pkce.challenge)
        }
        guard let registration else {
            throw RedshiftSignInError(.invalidReply, "IAM Identity Center didn’t register PuggleDB.")
        }
        let code = try Self.code(in: received, from: "IAM Identity Center")
        let given = try await client.tokens(forCode: code, verifier: pkce.verifier, registration: registration)
        if registration.refreshes, let refreshToken = given.refreshToken {
            await keepRefreshToken(RedshiftIdentityCenterGrant(refreshToken: refreshToken, registration: registration).keptText, tokens: tokens)
        }
        let expiration = tokens.setAccessToken(given.accessToken, lifetime: given.lifetime)
        return identityCenterCredentials(given.accessToken, expiration: expiration, settings: settings)
    }

    /// The name PuggleDB registers itself with, which Redshift is told too.
    func identityCenterDisplayName(_ settings: RedshiftSSOSettings) -> String {
        Self.cleaned(settings.clientDisplayName) ?? RedshiftSSOSettings.defaultClientDisplayName
    }

    /// IAM Identity Center's access token as Redshift reads it.
    func identityCenterCredentials(_ token: String, expiration: Date?, settings: RedshiftSSOSettings) -> RedshiftCredential {
        .identityProviderToken(RedshiftIdentityProviderToken(token: token, identityProviderType: RedshiftIdentityProviderToken.identityCenterType,
                                                             tokenType: RedshiftIdentityProviderToken.accessTokenType,
                                                             identityNamespace: Self.cleaned(settings.identityNamespace) ?? "",
                                                             clientDisplayName: identityCenterDisplayName(settings), expiration: expiration))
    }

    // MARK: Microsoft Entra ID

    /// Microsoft Entra ID through Redshift's native identity provider integration: a kept refresh token gets a new
    /// access token; otherwise the person signs in with an authorization code and PKCE, the browser posting the code
    /// back. Redshift reads the access token itself (`idp_type` AzureAD), with the identity provider's name in Redshift.
    func entraSignIn(_ settings: RedshiftTokenSettings, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        _ = try identityProviderName(settings)
        var client = try RedshiftOAuthClient.entra(settings, clientSecret: Self.cleaned(secrets.clientSecret), port: UInt16(clamping: settings.listenPort))
        if let given = try await refreshedTokens(client, tokens: tokens) {
            let expiration = tokens.setAccessToken(given.accessToken, lifetime: given.lifetime)
            return entraCredentials(given.accessToken, expiration: expiration, settings: settings)
        }
        let interaction = try person()
        let pkce = RedshiftPKCE()
        let state = RedshiftPKCE.randomText()
        let received = try await browserSignIn(port: settings.listenPort, timeoutSeconds: settings.responseTimeoutSeconds,
                                               expecting: .authorizationCode(state: state, path: RedshiftOAuthClient.redirectPath),
                                               interaction: interaction) { port in
            client.redirectURI = RedshiftOAuthClient.redirectURI(port: port)
            return client.authorizationAddress(state: state, challenge: pkce.challenge, nonce: nil)
        }
        let code = try Self.code(in: received, from: client.providerName)
        let given = try await client.tokens(forCode: code, verifier: pkce.verifier, over: http, timeout: timeout)
        await keepRefreshToken(given.refreshToken, from: client, tokens: tokens)
        let expiration = tokens.setAccessToken(given.accessToken, lifetime: given.lifetime)
        return entraCredentials(given.accessToken, expiration: expiration, settings: settings)
    }

    /// Microsoft Entra ID's access token as Redshift reads it.
    func entraCredentials(_ token: String, expiration: Date?, settings: RedshiftTokenSettings) -> RedshiftCredential {
        .identityProviderToken(RedshiftIdentityProviderToken(token: token, identityProviderType: RedshiftIdentityProviderToken.azureADType,
                                                             providerName: Self.cleaned(settings.providerName) ?? "", expiration: expiration))
    }

    /// The identity provider's name in Redshift; throws a sentence when the connection gives none.
    func identityProviderName(_ settings: RedshiftTokenSettings) throws -> String {
        guard let name = Self.cleaned(settings.providerName) else {
            throw RedshiftSignInError.configuration("Enter the identity provider’s name in Redshift, as CREATE IDENTITY PROVIDER named it.")
        }
        return name
    }

    // MARK: A pasted token

    /// A token the person pastes, kept in memory until PuggleDB quits. Asks for one when there's none this run, or when
    /// Redshift refused the one pasted last (saying why).
    func pastedSignIn(_ settings: RedshiftTokenSettings, tokens: RedshiftSignInTokens) async throws -> RedshiftCredential {
        if settings.pastedKind == .identityProviderJWT { _ = try identityProviderName(settings) }
        guard let interaction else {
            throw RedshiftSignInError(.needsPerson, "“\(target.connectionName)” signs in with a token you paste, and none was pasted since PuggleDB opened. Connect from its window first to paste one.")
        }
        let pasted = try await interaction.pastedToken(settings.pastedKind, for: target.subject, problem: tokens.pastedProblem)
        guard let token = Self.cleaned(pasted) else {
            throw RedshiftSignInError.configuration("Paste the token to sign in with.")
        }
        RedshiftPastedTokens.setPastedToken(token, for: target.connectionID)
        tokens.setPastedProblem(nil)
        return pastedCredentials(token, settings: settings)
    }

    /// A pasted token as Redshift reads it, as the connection says it is.
    func pastedCredentials(_ token: String, settings: RedshiftTokenSettings) -> RedshiftCredential {
        let expiration = RedshiftJWTClaims(token)?.expiration
        switch settings.pastedKind {
        case .identityProviderJWT:
            return .identityProviderToken(RedshiftIdentityProviderToken(token: token, identityProviderType: RedshiftIdentityProviderToken.azureADType,
                                                                        providerName: Self.cleaned(settings.providerName) ?? "", expiration: expiration))
        case .identityCenterAccessToken, .identityCenterJWT:
            let tokenType = settings.pastedKind == .identityCenterAccessToken ? RedshiftIdentityProviderToken.accessTokenType
                : RedshiftIdentityProviderToken.externalJWTType
            return .identityProviderToken(RedshiftIdentityProviderToken(token: token, identityProviderType: RedshiftIdentityProviderToken.identityCenterType,
                                                                        tokenType: tokenType, identityNamespace: Self.cleaned(settings.identityNamespace) ?? "",
                                                                        expiration: expiration))
        }
    }
}
