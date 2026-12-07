import Foundation

/// Tokens an identity provider's token endpoint gave.
struct RedshiftOAuthTokens: Hashable, Sendable {
    var accessToken: String
    /// OpenID Connect's ID token, when the scope asked for one (`openid`).
    var idToken: String?
    /// Given where the client may have one and the scope asked for it (`offline_access`).
    var refreshToken: String?
    /// How long the access token is good for, in seconds.
    var lifetime: Int?
}

/// A refresh token as the keychain keeps it, with the token endpoint and client it belongs to, so it's only sent back
/// where it came from: not to another identity provider after the connection's settings change.
struct RedshiftOAuthGrant: Hashable, Sendable, Codable {
    var refreshToken: String
    var tokenURL: String
    var clientID: String

    init(refreshToken: String, tokenURL: String, clientID: String) {
        self.refreshToken = refreshToken
        self.tokenURL = tokenURL
        self.clientID = clientID
    }

    init(refreshToken: String, client: RedshiftOAuthClient) {
        self.init(refreshToken: refreshToken, tokenURL: client.tokenURL.absoluteString, clientID: client.clientID)
    }

    /// The grant kept as `text`; nil when it isn't one (IAM Identity Center's grant, say).
    init?(kept text: String) {
        guard let grant = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)), !grant.refreshToken.isEmpty else { return nil }
        self = grant
    }

    /// The JSON kept.
    var keptText: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Whether it was given to `client`.
    func belongs(to client: RedshiftOAuthClient) -> Bool {
        tokenURL == client.tokenURL.absoluteString && clientID == client.clientID
    }
}

/// A sign-in with an authorization code and PKCE at an identity provider: where the browser authorizes, where the code
/// becomes tokens, who the client is, what it asks for and where the browser comes back. OpenID Connect federation
/// finds the endpoints in the issuer's discovery document; Microsoft Entra ID's are under its tenant.
struct RedshiftOAuthClient: Sendable {
    var authorizationURL: URL
    var tokenURL: URL
    var clientID: String
    /// The client's secret, for an identity provider that gave the app one; nil for a public client.
    var clientSecret: String?
    /// The scopes, separated by spaces.
    var scope: String
    /// Where the browser comes back: `http://localhost:<port>/redshift/`.
    var redirectURI: String
    /// "form_post" to have the browser POST the code back; nil for the query of a GET.
    var responseMode: String?
    /// What the person's identity provider is called in sentences: "The identity provider", "Microsoft Entra ID".
    var providerName = "The identity provider"

    /// The path the browser comes back to.
    static let redirectPath = "/redshift/"

    /// `http://localhost:<port>/redshift/`: the redirect address for a listener on `port`.
    static func redirectURI(port: UInt16) -> String {
        "http://localhost:\(port)" + redirectPath
    }

    /// Microsoft Entra ID's client for the connection's token settings: the tenant's endpoints under the authority, the
    /// app's client ID, its API scope with `openid` and `offline_access`, and the form-post redirect Redshift's native
    /// identity provider sign-in uses.
    static func entra(_ settings: RedshiftTokenSettings, clientSecret: String?, port: UInt16) throws -> RedshiftOAuthClient {
        let tenant = settings.tenantID.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientID = settings.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = settings.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tenant.isEmpty else { throw RedshiftSignInError.configuration("Enter the directory (tenant) ID of the organization’s Microsoft Entra ID.") }
        guard tenant.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else {
            throw RedshiftSignInError.configuration("\(tenant) isn’t a directory (tenant) ID: it’s a GUID or a domain name, like contoso.onmicrosoft.com.")
        }
        guard !clientID.isEmpty else { throw RedshiftSignInError.configuration("Enter the application (client) ID of the app registered for Redshift in Microsoft Entra ID.") }
        guard !scope.isEmpty else {
            throw RedshiftSignInError.configuration("Enter the scope of the app’s API that Redshift’s identity provider expects, like api://\(clientID)/jdbc_login.")
        }
        let authorityText = settings.authority.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let authority = try RedshiftSignInError.address(authorityText.isEmpty ? RedshiftTokenSettings.defaultAuthority : authorityText,
                                                              named: "Microsoft Entra ID sign-in address") else {
            throw RedshiftSignInError.configuration("Enter where Microsoft Entra ID signs people in, like https://login.microsoftonline.com.")
        }
        let base = authority.appending(path: tenant).appending(path: "oauth2/v2.0")
        let given = scope.split(separator: " ").map(String.init)
        let scopes = ["openid", "offline_access"].filter { !given.contains($0) } + given
        return RedshiftOAuthClient(authorizationURL: base.appending(path: "authorize"), tokenURL: base.appending(path: "token"), clientID: clientID,
                                   clientSecret: clientSecret, scope: scopes.joined(separator: " "), redirectURI: redirectURI(port: port),
                                   responseMode: "form_post", providerName: "Microsoft Entra ID")
    }

    /// The OpenID Connect client for the connection's single sign-on settings: the endpoints it names, else those the
    /// issuer's discovery document names.
    static func openIDConnect(_ settings: RedshiftSSOSettings, clientSecret: String?, port: UInt16, http: any RedshiftSignInHTTP,
                              timeout: TimeInterval = 30) async throws -> RedshiftOAuthClient {
        let clientID = settings.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { throw RedshiftSignInError.configuration("Enter the client ID the identity provider gave PuggleDB’s sign-in.") }
        var authorization = try RedshiftSignInError.address(settings.authorizationURL, named: "authorization endpoint")
        var token = try RedshiftSignInError.address(settings.tokenURL, named: "token endpoint")
        if authorization == nil || token == nil {
            guard let issuer = try RedshiftSignInError.address(settings.issuerURL, named: "issuer") else {
                throw RedshiftSignInError.configuration("Enter the identity provider’s issuer, like https://login.example.com.")
            }
            let found = try await discover(issuer, http: http, timeout: timeout)
            authorization = authorization ?? found.authorization
            token = token ?? found.token
        }
        guard let authorization, let token else {
            throw RedshiftSignInError.configuration("Enter the identity provider’s issuer, like https://login.example.com.")
        }
        let given = settings.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        var scopes = given.isEmpty ? ["openid", "email", "profile", "offline_access"] : given.split(separator: " ").map(String.init)
        if !scopes.contains("openid") { scopes.insert("openid", at: scopes.startIndex) }
        return RedshiftOAuthClient(authorizationURL: authorization, tokenURL: token, clientID: clientID, clientSecret: clientSecret,
                                   scope: scopes.joined(separator: " "), redirectURI: redirectURI(port: port), responseMode: nil)
    }

    /// Reads `issuer/.well-known/openid-configuration` (OpenID Connect Discovery), whose `issuer` must be the one given
    /// and whose endpoints must be HTTPS like it.
    static func discover(_ issuer: URL, http: any RedshiftSignInHTTP, timeout: TimeInterval) async throws -> (authorization: URL, token: URL) {
        var text = issuer.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        guard issuer.query == nil, issuer.fragment == nil, let url = URL(string: text + "/.well-known/openid-configuration") else {
            throw RedshiftSignInError.configuration("\(issuer.absoluteString) isn’t an issuer: it has a query or a fragment.")
        }
        let reply = try await http.send(RedshiftSignInHTTPRequest(method: "GET", url: url, headers: [("Accept", "application/json")], timeout: timeout))
        let host = issuer.host ?? text
        guard reply.status == 200 else {
            throw RedshiftSignInError(.configuration, "\(host) has no OpenID Connect discovery document at \(url.absoluteString) (HTTP \(reply.status)). Check the issuer, or enter the authorization and token endpoints.")
        }
        guard let object = reply.jsonObject else {
            throw RedshiftSignInError(.invalidReply, "\(host)’s OpenID Connect discovery document isn’t JSON.")
        }
        var named = object["issuer"] as? String ?? ""
        while named.hasSuffix("/") { named.removeLast() }
        guard named == text else {
            throw RedshiftSignInError(.configuration, "\(host)’s discovery document names another issuer (\(named.isEmpty ? "none" : named)). Enter the issuer it names.")
        }
        guard let authorization = (object["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (object["token_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw RedshiftSignInError(.invalidReply, "\(host)’s discovery document names no authorization or token endpoint.")
        }
        guard RedshiftSignInError.isSecure(authorization), RedshiftSignInError.isSecure(token) else {
            throw RedshiftSignInError(.configuration, "\(host)’s discovery document names endpoints that aren’t https:// addresses, so PuggleDB won’t send them a sign-in.")
        }
        return (authorization, token)
    }

    /// Where the browser authorizes: the endpoint with the code flow's parameters, PKCE's challenge and, for OpenID
    /// Connect, a nonce the ID token must carry.
    func authorizationAddress(state: String, challenge: String, nonce: String?) -> URL {
        var items = [("response_type", "code"), ("client_id", clientID), ("redirect_uri", redirectURI), ("scope", scope), ("state", state),
                     ("code_challenge", challenge), ("code_challenge_method", RedshiftPKCE.method)]
        if let responseMode { items.append(("response_mode", responseMode)) }
        if let nonce { items.append(("nonce", nonce)) }
        var components = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        let added = items.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        components.percentEncodedQuery = [components.percentEncodedQuery, added].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        return components.url ?? authorizationURL
    }

    /// The tokens for the code the browser brought back.
    func tokens(forCode code: String, verifier: String, over http: any RedshiftSignInHTTP, timeout: TimeInterval) async throws -> RedshiftOAuthTokens {
        do {
            return try await requestTokens([("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI),
                                             ("code_verifier", verifier)], over: http, timeout: timeout)
        } catch let refused as RedshiftGrantRefused {
            throw RedshiftSignInError(.refused, "\(providerName) refused the code the browser brought back: it expired or was used already. Sign in again.",
                                      detail: refused.detail)
        }
    }

    /// New tokens for a refresh token. Throws `RedshiftGrantRefused` when the refresh token no longer works.
    func refreshed(_ refreshToken: String, over http: any RedshiftSignInHTTP, timeout: TimeInterval) async throws -> RedshiftOAuthTokens {
        try await requestTokens([("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("scope", scope)], over: http, timeout: timeout)
    }

    /// Asks the token endpoint, with the client's ID (and its secret, when it has one) in the form.
    private func requestTokens(_ form: [(String, String)], over http: any RedshiftSignInHTTP, timeout: TimeInterval) async throws -> RedshiftOAuthTokens {
        var fields = form + [("client_id", clientID)]
        if let clientSecret, !clientSecret.isEmpty { fields.append(("client_secret", clientSecret)) }
        let reply = try await http.send(.form(tokenURL, fields, timeout: timeout))
        let object = reply.jsonObject ?? [:]
        if (200..<300).contains(reply.status), let access = object["access_token"] as? String, !access.isEmpty {
            func text(_ key: String) -> String? { (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let lifetime = (object["expires_in"] as? NSNumber)?.intValue ?? (object["expires_in"] as? String).flatMap { Int($0) }
            return RedshiftOAuthTokens(accessToken: access, idToken: text("id_token"), refreshToken: text("refresh_token"), lifetime: lifetime)
        }
        let error = object["error"] as? String
        let said = (object["error_description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let detail = said.map { "\(providerName) said: " + $0 + (error.map { " (" + $0 + ")" } ?? "") } ?? error.map { "\(providerName) said: " + $0 }
        if error == "invalid_grant" { throw RedshiftGrantRefused(detail: detail) }
        let message: String
        switch error {
        case "invalid_client", "unauthorized_client":
            message = "\(providerName) refused PuggleDB’s sign-in as its client: check the client ID, and the client secret if the app has one."
        case "invalid_scope":
            message = "\(providerName) refused the scope “\(scope)”."
        case .some:
            message = "\(providerName) refused to give a token."
        case nil:
            message = (200..<300).contains(reply.status) ? "\(providerName)’s answer had no access token in it."
                : "\(providerName) answered the token request with HTTP \(reply.status). Check the token endpoint."
        }
        throw RedshiftSignInError(.refused, message, detail: detail)
    }
}

/// What PuggleDB reads in a JSON Web Token without checking its signature (whoever takes the token checks it): who it's
/// about, when it expires, and the nonce it carries.
struct RedshiftJWTClaims: Sendable {
    private let claims: [String: any Sendable]

    /// The token's claims; nil when it isn't a JSON Web Token.
    init?(_ token: String) {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = RedshiftPKCE.decodeBase64URL(parts[1]),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var claims: [String: any Sendable] = [:]
        for (key, value) in object {
            switch value {
            case let text as String: claims[key] = text
            case let number as NSNumber: claims[key] = number.doubleValue
            default: break
            }
        }
        self.claims = claims
    }

    /// A claim that's text.
    func string(_ name: String) -> String? {
        (claims[name] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// When it expires (`exp`).
    var expiration: Date? {
        (claims["exp"] as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    /// Who it's about, as a person would read it: the email address, else the preferred user name, else the subject.
    var person: String? {
        string("email") ?? string("preferred_username") ?? string("upn") ?? string("sub")
    }
}
