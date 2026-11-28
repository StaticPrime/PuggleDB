import CryptoKit
import Foundation
import Security

/// Why signing in with an identity provider failed. Messages name the provider and say what to do; none quotes a
/// token, an authorization code or the PKCE verifier.
enum OIDCFlowError: Error, Hashable, Sendable {
    /// The person said no when asked to sign in with the provider.
    case declined
    case insecureIssuer(String)
    case insecureEndpoint(String)
    case discoveryFailed(issuer: String, reason: String)
    case issuerMismatch(expected: String, found: String)
    case redirectPortInUse(UInt16)
    case listenerFailed(String)
    case timedOut(Duration)
    /// The provider sent the browser back with an error (`access_denied` when the person cancelled).
    case providerRefused(error: String, description: String?)
    /// The token endpoint refused the code or the refresh token.
    case tokenRefused(error: String, description: String?)
    case malformedTokenResponse(String)
    case unreachable(String)

    var databaseError: DatabaseError {
        switch self {
        case .declined:
            .configuration(message: "Signing in with the identity provider was cancelled.")
        case .insecureIssuer(let issuer):
            .configuration(message: "The identity provider’s address \(issuer) doesn’t use HTTPS, so PuggleDB won’t sign in with it.")
        case .insecureEndpoint(let issuer):
            .configuration(message: "The identity provider at \(issuer) gives addresses that don’t use HTTPS, so PuggleDB won’t sign in with it.")
        case let .discoveryFailed(issuer, reason):
            .connection(message: "Couldn’t read the identity provider’s settings from \(issuer): \(reason).")
        case let .issuerMismatch(expected, found):
            .configuration(message: "The identity provider at \(expected) says it’s \(found), so PuggleDB stopped signing in.")
        case .redirectPortInUse(let port):
            .connection(
                message: "PuggleDB couldn’t wait for the browser on localhost port \(port): another app is using it. "
                    + "Quit that app or finish its sign-in, then try again."
            )
        case .listenerFailed(let reason):
            .connection(message: "PuggleDB couldn’t wait for the browser to finish signing in: \(reason).")
        case .timedOut(let limit):
            .connection(message: "The sign-in didn’t finish within \(limit.wholeMinutesText). Try again, and finish signing in in the browser.")
        case let .providerRefused(error, description):
            .connection(message: "The identity provider didn’t sign you in: \(Self.reason(error, description)).")
        case let .tokenRefused(error, description):
            .connection(message: "The identity provider refused to give PuggleDB a token: \(Self.reason(error, description)).")
        case .malformedTokenResponse(let reason):
            .connection(message: "The identity provider’s answer couldn’t be read: \(reason).")
        case .unreachable(let reason):
            .connection(message: "Couldn’t reach the identity provider: \(reason.hasSuffix(".") ? reason : reason + ".")")
        }
    }

    /// The provider's description, else its error code; both are cut short, since a provider writes them.
    private static func reason(_ error: String, _ description: String?) -> String {
        let text = description.flatMap { $0.isEmpty ? nil : $0 } ?? error
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
    }
}

/// PuggleDB's MONGODB-OIDC human callback: signs the person in through the browser with the authorization code flow and
/// PKCE (S256), and refreshes tokens with the refresh token.
///
/// 1. Asks the app once per provider, client ID and connection whether to sign in (`OIDCSignIn.confirm`).
/// 2. Reads the provider's settings from `issuer/.well-known/openid-configuration`; the issuer there must match.
/// 3. Listens on 127.0.0.1:27097, opens the provider's sign-in page in the browser with a random `state` and the
///    challenge of a random verifier, and waits for the redirect to `http://localhost:27097/redirect` (5 minutes at most).
/// 4. Exchanges the code and the verifier at the token endpoint.
///
/// Requests go through an ephemeral session that keeps no cookies or cache and follows no redirects, so tokens never
/// reach the disk or another host.
struct OIDCBrowserFlow: OIDCHumanFlow {
    /// The redirect address registered with identity providers for MongoDB's tools: `http://localhost:27097/redirect`.
    static let defaultRedirectPort: UInt16 = 27097
    /// How long the person has to sign in: the spec's human callback timeout.
    static let defaultTimeout = Duration.seconds(300)

    let signIn: any OIDCSignIn
    let sessions: OIDCSessions
    let connectionID: ConnectionProfile.ID
    let connectionName: String
    var redirectPort = Self.defaultRedirectPort
    var timeout = Self.defaultTimeout

    func tokens(for provider: OIDCProviderInfo, refreshToken: OIDCToken?) async throws -> OIDCTokens {
        if let refreshToken {
            do {
                return try await refresh(provider, refreshToken: refreshToken)
            } catch OIDCFlowError.tokenRefused("invalid_grant", _) {
                // The refresh token expired or was revoked: sign in again.
            }
        }
        return try await authorize(provider)
    }

    // MARK: Signing in

    private func authorize(_ provider: OIDCProviderInfo) async throws -> OIDCTokens {
        guard let clientID = provider.clientID else { throw OIDCAuthenticationError.noClientID }
        // Refused before the person is asked: an issuer without HTTPS would see the sign-in in the clear.
        guard Self.isSecure(provider.issuer), provider.issuer.query == nil, provider.issuer.fragment == nil else {
            throw OIDCFlowError.insecureIssuer(provider.issuer.absoluteString)
        }
        let consent = OIDCSessions.Consent(issuer: provider.issuer.absoluteString, clientID: clientID, connection: connectionID)
        if !sessions.hasConsent(consent) {
            guard await signIn.confirm(provider, connectionName: connectionName) else { throw OIDCFlowError.declined }
            sessions.recordConsent(consent)
        }
        try Task.checkCancellation()
        let metadata = try await Self.discover(provider.issuer)
        let verifier = Self.randomURLSafeString()
        let state = Self.randomURLSafeString()
        let listener = OIDCRedirectListener(port: redirectPort, state: state)
        defer { listener.stop() }
        let port = try await listener.start()
        let redirectURI = "http://localhost:\(port)\(OIDCRedirectListener.path)"
        let url = Self.authorizationURL(
            metadata.authorizationEndpoint, clientID: clientID, redirectURI: redirectURI, scopes: Self.scopes(provider, metadata: metadata),
            state: state, challenge: Self.challenge(for: verifier)
        )
        await signIn.open(url)
        let redirect = try await listener.redirect(timeout: timeout)
        if let error = redirect.error { throw OIDCFlowError.providerRefused(error: error, description: redirect.errorDescription) }
        guard let code = redirect.code, !code.isEmpty else {
            throw OIDCFlowError.providerRefused(error: "no authorization code", description: nil)
        }
        return try await Self.requestTokens(at: metadata.tokenEndpoint, form: [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientID),
            ("code_verifier", verifier),
        ])
    }

    private func refresh(_ provider: OIDCProviderInfo, refreshToken: OIDCToken) async throws -> OIDCTokens {
        guard let clientID = provider.clientID else { throw OIDCAuthenticationError.noClientID }
        let metadata = try await Self.discover(provider.issuer)
        var tokens = try await Self.requestTokens(at: metadata.tokenEndpoint, form: [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken.value),
            ("client_id", clientID),
        ])
        tokens.keepsRefreshToken = tokens.refreshToken == nil
        return tokens
    }

    /// The scopes to ask for: `openid`, the server's, and `offline_access` (for a refresh token) when the provider
    /// lists it.
    static func scopes(_ provider: OIDCProviderInfo, metadata: ProviderMetadata) -> [String] {
        var scopes = ["openid"]
        for scope in provider.scopes where !scopes.contains(scope) { scopes.append(scope) }
        if metadata.scopesSupported.contains("offline_access"), !scopes.contains("offline_access") { scopes.append("offline_access") }
        return scopes
    }

    static func authorizationURL(_ endpoint: URL, clientID: String, redirectURI: String, scopes: [String], state: String, challenge: String) -> URL {
        let parameters = [
            ("response_type", "code"),
            ("client_id", clientID),
            ("redirect_uri", redirectURI),
            ("scope", scopes.joined(separator: " ")),
            ("state", state),
            ("code_challenge", challenge),
            ("code_challenge_method", "S256"),
        ]
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { return endpoint }
        // A provider's endpoint may carry a query of its own (a policy, a tenant); the sign-in's parameters follow it.
        let existing = components.percentEncodedQuery.map { $0.isEmpty ? "" : $0 + "&" } ?? ""
        components.percentEncodedQuery = existing + formEncoded(parameters)
        return components.url ?? endpoint
    }

    // MARK: PKCE

    /// 32 random bytes in unpadded base64url: a PKCE verifier (43 characters) or a `state`.
    static func randomURLSafeString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return base64URL(bytes)
    }

    /// The S256 challenge: the verifier's SHA-256 in unpadded base64url (RFC 7636).
    static func challenge(for verifier: String) -> String {
        base64URL(Array(SHA256.hash(data: Array(verifier.utf8))))
    }

    static func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: The provider's endpoints

    /// What OIDC discovery says about the provider.
    struct ProviderMetadata: Hashable, Sendable {
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var scopesSupported: [String]
    }

    /// Reads `issuer/.well-known/openid-configuration` (OpenID Connect Discovery), whose `issuer` must be the one the
    /// server named, and whose endpoints must use HTTPS like the issuer.
    static func discover(_ issuer: URL) async throws -> ProviderMetadata {
        let issuerText = issuer.absoluteString
        guard isSecure(issuer), issuer.query == nil, issuer.fragment == nil else { throw OIDCFlowError.insecureIssuer(issuerText) }
        let base = issuerText.hasSuffix("/") ? String(issuerText.dropLast()) : issuerText
        guard let url = URL(string: base + "/.well-known/openid-configuration") else {
            throw OIDCFlowError.discoveryFailed(issuer: issuerText, reason: "its address isn’t valid")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, status) = try await send(request)
        guard status == 200 else { throw OIDCFlowError.discoveryFailed(issuer: issuerText, reason: "it answered with HTTP status \(status)") }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw OIDCFlowError.discoveryFailed(issuer: issuerText, reason: "its answer isn’t JSON")
        }
        guard let found = json["issuer"] as? String else { throw OIDCFlowError.discoveryFailed(issuer: issuerText, reason: "it names no issuer") }
        guard found == issuerText else { throw OIDCFlowError.issuerMismatch(expected: issuerText, found: found) }
        guard let authorization = (json["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (json["token_endpoint"] as? String).flatMap(URL.init(string:))
        else {
            throw OIDCFlowError.discoveryFailed(issuer: issuerText, reason: "it has no authorization or token endpoint")
        }
        guard isSecure(authorization), isSecure(token) else { throw OIDCFlowError.insecureEndpoint(issuerText) }
        return ProviderMetadata(authorizationEndpoint: authorization, tokenEndpoint: token, scopesSupported: json["scopes_supported"] as? [String] ?? [])
    }

    /// Posts a form to the token endpoint and reads the tokens it gives.
    static func requestTokens(at endpoint: URL, form: [(String, String)]) async throws -> OIDCTokens {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(formEncoded(form).utf8)
        let (data, status) = try await send(request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let error = json?["error"] as? String ?? "HTTP status \(status)"
            throw OIDCFlowError.tokenRefused(error: error, description: json?["error_description"] as? String)
        }
        guard let json else { throw OIDCFlowError.malformedTokenResponse("it isn’t JSON") }
        guard let access = json["access_token"] as? String, !access.isEmpty else { throw OIDCFlowError.malformedTokenResponse("it has no access token") }
        let refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : OIDCToken($0) }
        let expiresIn = (json["expires_in"] as? NSNumber).map { Duration.seconds($0.doubleValue) }
        return OIDCTokens(accessToken: OIDCToken(access), refreshToken: refresh, expiresIn: expiresIn)
    }

    // MARK: HTTP

    private static let requestTimeout: TimeInterval = 30

    /// An ephemeral session: no cookies, no cache, nothing written to disk.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects())
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw OIDCFlowError.unreachable(error.localizedDescription)
        }
    }

    /// HTTPS, or plain HTTP to this Mac itself (a provider run locally for testing).
    static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return ["localhost", "127.0.0.1", "::1"].contains(url.host?.lowercased() ?? "")
        default: return false
        }
    }

    /// `name=value` pairs joined with `&`, every character outside RFC 3986's unreserved set percent-encoded.
    static func formEncoded(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(PercentEncoding.encode($0.0))=\(PercentEncoding.encode($0.1))" }.joined(separator: "&")
    }
}

/// Refuses to follow redirects, so a token request is never re-sent to an address the provider didn't publish.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

extension Duration {
    /// "5 minutes", "1 minute"; whole seconds below a minute.
    var wholeMinutesText: String {
        let seconds = components.seconds
        guard seconds >= 60 else { return wholeSecondsText }
        let minutes = seconds / 60
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}
