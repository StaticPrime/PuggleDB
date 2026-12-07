import CryptoKit
import Foundation

/// Tokens an OAuth token endpoint gave.
struct SnowflakeOAuthTokens: Sendable, Hashable {
    var accessToken: String
    /// Given only where the client may have one, and the person agreed (Snowflake OAuth's `refresh_token` scope).
    var refreshToken: String?
    /// How long the access token is good for, in seconds.
    var lifetime: Int?
}

/// The token endpoint refused the grant: the code or the refresh token expired, was used or was revoked.
struct SnowflakeOAuthGrantRefused: Error {
    var detail: String?
}

/// An OAuth sign-in's client: where the browser authorizes it and where it gets tokens, who it is, what it asks for, and
/// where the browser comes back (a listener on 127.0.0.1).
struct SnowflakeOAuthClient: Sendable {
    /// Snowflake OAuth's client for local applications, built into accounts (`SNOWFLAKE$LOCAL_APPLICATION`): its ID and
    /// secret are both this.
    static let localApplication = "LOCAL_APPLICATION"

    var authorizationURL: URL
    var tokenURL: URL
    var clientID: String
    var clientSecret: String?
    var scope: String
    /// The redirect address as given, or nil for `http://127.0.0.1:<a free port>`.
    var redirectURI: String?
    var redirectPort: UInt16
    var redirectPath: String
    var usesLocalApplication: Bool

    /// The client for a profile's OAuth settings. Throws `.configuration` with a sentence for settings that can't work.
    init(settings: SnowflakeOAuthSettings, profile: SnowflakeProfile, secrets: ConnectionSecrets) throws {
        let clientID = settings.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secrets.clientSecret.flatMap { $0.isEmpty ? nil : $0 }
        switch settings.provider {
        case .snowflake:
            guard let base = profile.baseURL else {
                throw SnowflakeError.configuration("Enter the Snowflake account identifier, like myorg-myaccount or xy12345.us-east-2.aws.")
            }
            authorizationURL = try Self.endpoint(settings.authorizationURL, named: "authorization endpoint") ?? base.appending(path: "oauth/authorize")
            tokenURL = try Self.endpoint(settings.tokenURL, named: "token endpoint") ?? base.appending(path: "oauth/token-request")
            usesLocalApplication = clientID.isEmpty
            self.clientID = clientID.isEmpty ? Self.localApplication : clientID
            clientSecret = clientID.isEmpty ? Self.localApplication : secret
            let given = settings.scope.trimmingCharacters(in: .whitespacesAndNewlines)
            // A refresh token comes only with the `refresh_token` scope.
            scope = given.isEmpty ? ((Self.roleScope(profile.role).map { [$0] } ?? []) + ["refresh_token"]).joined(separator: " ") : given
        case .external:
            guard let authorization = try Self.endpoint(settings.authorizationURL, named: "authorization endpoint") else {
                throw SnowflakeError.configuration("Enter the identity provider’s authorization endpoint for External OAuth.")
            }
            guard let token = try Self.endpoint(settings.tokenURL, named: "token endpoint") else {
                throw SnowflakeError.configuration("Enter the identity provider’s token endpoint for External OAuth.")
            }
            guard !clientID.isEmpty else { throw SnowflakeError.configuration("Enter the OAuth client ID the identity provider gave PuggleDB’s sign-in.") }
            authorizationURL = authorization
            tokenURL = token
            self.clientID = clientID
            clientSecret = secret
            usesLocalApplication = false
            scope = settings.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let redirect = settings.redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        if redirect.isEmpty {
            redirectURI = nil
            redirectPort = 0
            redirectPath = "/"
        } else {
            guard let components = URLComponents(string: redirect), components.scheme?.lowercased() == "http",
                  let host = components.host?.lowercased(), host == "127.0.0.1" || host == "localhost", components.query == nil else {
                throw SnowflakeError.configuration("The OAuth redirect address must be on this Mac over HTTP, like http://127.0.0.1:8001 or http://127.0.0.1:8001/callback.")
            }
            if usesLocalApplication, host != "127.0.0.1" {
                throw SnowflakeError.configuration("Snowflake’s built-in OAuth client takes only redirects to http://127.0.0.1, with any port and path.")
            }
            let port = components.port ?? 80
            guard (1...65_535).contains(port) else { throw SnowflakeError.configuration("The OAuth redirect address’s port must be from 1 to 65535.") }
            redirectURI = redirect
            redirectPort = UInt16(port)
            redirectPath = components.path.isEmpty ? "/" : components.path
        }
    }

    /// An endpoint the profile gives, read: HTTPS, or plain HTTP on this Mac; nil when it's empty.
    private static func endpoint(_ text: String, named name: String) throws -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed), SnowflakeSignIn.mayOpen(url) else {
            throw SnowflakeError.configuration("The OAuth \(name) must be an https:// address: \(trimmed) isn’t one.")
        }
        return url
    }

    /// Snowflake OAuth's scope for starting in a role: `session:role:ANALYST`, or `session:role-encoded:…` for a role whose
    /// name has other characters; nil without a role.
    static func roleScope(_ role: String) -> String? {
        let name = SnowflakeNames.resolved(role.trimmingCharacters(in: .whitespaces))
        guard !name.isEmpty else { return nil }
        let plain = name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "$" }
        return plain ? "session:role:" + name : "session:role-encoded:" + PercentEncoding.encode(name)
    }

    /// The redirect address sent to the authorization and token endpoints, for a listener on `port`.
    func redirectAddress(port: UInt16) -> String {
        redirectURI ?? "http://127.0.0.1:\(port)"
    }

    /// Where the browser authorizes: the endpoint with the code flow's parameters and PKCE's challenge (S256).
    func authorizationAddress(redirectURI: String, state: String, challenge: String) -> URL {
        var items = [("response_type", "code"), ("client_id", clientID), ("redirect_uri", redirectURI), ("state", state),
                     ("code_challenge", challenge), ("code_challenge_method", "S256")]
        if !scope.isEmpty { items.append(("scope", scope)) }
        var components = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let added = items.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        components.percentEncodedQuery = [components.percentEncodedQuery, added].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        return components.url ?? authorizationURL
    }

    /// The tokens for the code the browser brought back.
    func tokens(forCode code: String, verifier: String, redirectURI: String, over http: SnowflakeHTTPClient, timeout: TimeInterval) async throws
        -> SnowflakeOAuthTokens {
        try await requestTokens([("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", verifier)],
                                over: http, timeout: timeout)
    }

    /// New tokens for a refresh token. Throws `SnowflakeOAuthGrantRefused` when the refresh token no longer works.
    func refreshed(_ refreshToken: String, over http: SnowflakeHTTPClient, timeout: TimeInterval) async throws -> SnowflakeOAuthTokens {
        var form = [("grant_type", "refresh_token"), ("refresh_token", refreshToken)]
        if !scope.isEmpty { form.append(("scope", scope)) }
        return try await requestTokens(form, over: http, timeout: timeout)
    }

    /// Asks the token endpoint, the client signing in with its secret (HTTP Basic) when it has one.
    private func requestTokens(_ form: [(String, String)], over http: SnowflakeHTTPClient, timeout: TimeInterval) async throws -> SnowflakeOAuthTokens {
        var fields = form
        var headers = [("Content-Type", "application/x-www-form-urlencoded;charset=UTF-8"), ("Accept", "application/json")]
        if let clientSecret {
            let credentials = PercentEncoding.encode(clientID) + ":" + PercentEncoding.encode(clientSecret)
            headers.append(("Authorization", "Basic " + Data(credentials.utf8).base64EncodedString()))
        } else {
            fields.append(("client_id", clientID))
        }
        let body = fields.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        let reply = try await http.send(SnowflakeHTTPRequest(method: "POST", path: tokenURL.absoluteString, headers: headers, body: Data(body.utf8),
                                                             timeout: timeout))
        let object = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] ?? [:]
        if (200..<300).contains(reply.status), let access = object["access_token"] as? String, !access.isEmpty {
            let lifetime = (object["expires_in"] as? NSNumber)?.intValue ?? (object["expires_in"] as? String).flatMap { Int($0) }
            let refresh = (object["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return SnowflakeOAuthTokens(accessToken: access, refreshToken: refresh, lifetime: lifetime)
        }
        let error = object["error"] as? String
        let said = [object["error_description"] as? String, object["message"] as? String].compactMap { $0 }.first { !$0.isEmpty }
        let detail = said.map { "The OAuth server said: " + $0 + (error.map { " (" + $0 + ")" } ?? "") } ?? error.map { "The OAuth server said: " + $0 }
        if error == "invalid_grant" { throw SnowflakeOAuthGrantRefused(detail: detail) }
        let host = tokenURL.host ?? "the OAuth server"
        let message: String
        switch error {
        case "invalid_client" where usesLocalApplication:
            message = "Snowflake refused its built-in OAuth client for local applications: the account may have turned it off (SNOWFLAKE$LOCAL_APPLICATION). Enter the client ID and secret of a security integration."
        case "invalid_client", "unauthorized_client":
            message = "\(host) refused the OAuth client: check the client ID and secret."
        case "invalid_scope":
            message = "\(host) refused the OAuth scope \(scope.isEmpty ? "asked for" : "“" + scope + "”"). Check the scope, and the role."
        case .some:
            message = "\(host) refused to give an OAuth token."
        case nil:
            message = object.isEmpty ? "\(host) answered the OAuth token request with HTTP \(reply.status). Check the token endpoint." : "\(host) refused to give an OAuth token."
        }
        throw SnowflakeError(.signInRefused, message: message, detail: detail)
    }
}

extension SnowflakeSignIn {
    /// OAuth's authorization code with PKCE, in the browser: Snowflake OAuth (the account's own endpoints, with its
    /// built-in client for local applications unless the profile names a security integration's) or External OAuth (the
    /// identity provider's endpoints). The access token is kept in memory while it's good and tried first; then a kept
    /// refresh token gets a new one; only then the browser. Refresh tokens the server gives are kept.
    func signInWithOAuth(_ settings: SnowflakeOAuthSettings, _ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult {
        let client = try SnowflakeOAuthClient(settings: settings, profile: profile, secrets: secrets)
        if let result = try await signInWithKeptOAuthTokens(client, request) { return result }
        guard let interaction else {
            throw SnowflakeError(.signInRefused, message: "This connection signs in with OAuth in the browser, which needs someone at the Mac: it can’t sign in here.")
        }
        return try await tokens.takingTurn {
            if let result = try await signInWithKeptOAuthTokens(client, request) { return result }
            let fresh = try await authorizeInBrowser(client, request, interaction: interaction)
            await remember(fresh)
            return try Self.result(of: try await login(fields: ["AUTHENTICATOR": "OAUTH", "TOKEN": fresh.accessToken], request))
        }
    }

    /// The sign-in with the access token kept in memory, else with one the kept refresh token gets; nil when there's
    /// neither or the server refuses them (a refused refresh token is forgotten).
    private func signInWithKeptOAuthTokens(_ client: SnowflakeOAuthClient, _ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult? {
        if let access = tokens.accessToken {
            let reply = try await loginReply(fields: ["AUTHENTICATOR": "OAUTH", "TOKEN": access], request)
            if reply.success, let data = reply.data, data.token?.isEmpty == false { return try Self.result(of: data) }
            tokens.setAccessToken(nil, lifetime: nil)
            // A refusal that isn't the token's own (invalid or expired: 390303, 390318) is said as it is.
            if !reply.success, let code = reply.codeNumber, ![390303, 390318].contains(code) {
                throw Self.refusal(code: code, message: reply.message, authentication: profile.authentication, user: request.user)
            }
        }
        guard let refresh = tokens.token(.oauthRefreshToken) else { return nil }
        let fresh: SnowflakeOAuthTokens
        do {
            fresh = try await client.refreshed(refresh, over: request.http, timeout: loginTimeout)
        } catch is SnowflakeOAuthGrantRefused {
            await keep(nil, as: .oauthRefreshToken)
            return nil
        }
        await remember(fresh)
        return try Self.result(of: try await login(fields: ["AUTHENTICATOR": "OAUTH", "TOKEN": fresh.accessToken], request))
    }

    /// Keeps new tokens: the access token in memory, a new refresh token in the keychain too.
    private func remember(_ fresh: SnowflakeOAuthTokens) async {
        tokens.setAccessToken(fresh.accessToken, lifetime: fresh.lifetime)
        if let refresh = fresh.refreshToken, refresh != tokens.token(.oauthRefreshToken) { await keep(refresh, as: .oauthRefreshToken) }
    }

    /// The browser part: a listener for the redirect, the authorization address opened with a fresh state and PKCE
    /// verifier, and the code it brings back exchanged for tokens.
    private func authorizeInBrowser(_ client: SnowflakeOAuthClient, _ request: SnowflakeLoginRequest, interaction: any SnowflakeSignInInteraction) async throws
        -> SnowflakeOAuthTokens {
        let state = Self.randomText()
        let verifier = Self.randomText()
        let challenge = SnowflakeKeyPair.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let listener = SnowflakeRedirectListener(port: client.redirectPort, expecting: .code(state: state, path: client.redirectPath))
        defer { listener.stop() }
        let port = try await listener.start()
        let redirect = client.redirectAddress(port: port)
        let address = client.authorizationAddress(redirectURI: redirect, state: state, challenge: challenge)
        let received = try await waitForBrowser(at: address, listener: listener, interaction: interaction)
        guard let code = received.code, !code.isEmpty, received.error == nil else {
            let said = [received.errorDescription, received.error].compactMap { $0 }.filter { !$0.isEmpty }
            throw SnowflakeError(.signInRefused, message: received.error == "access_denied" ? "The OAuth sign-in was declined in the browser."
                                                             : "The OAuth sign-in in the browser didn’t work.",
                                 detail: said.isEmpty ? nil : "The OAuth server said: " + said.joined(separator: " – "))
        }
        do {
            return try await client.tokens(forCode: code, verifier: verifier, redirectURI: redirect, over: request.http, timeout: loginTimeout)
        } catch let refused as SnowflakeOAuthGrantRefused {
            throw SnowflakeError(.signInRefused, message: "The OAuth server refused the code the browser brought back. Sign in again.", detail: refused.detail)
        }
    }

    /// 32 random bytes as URL-safe text (43 characters): a state, or a PKCE verifier.
    static func randomText() -> String {
        var generator = SystemRandomNumberGenerator()
        return SnowflakeKeyPair.base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }
}
