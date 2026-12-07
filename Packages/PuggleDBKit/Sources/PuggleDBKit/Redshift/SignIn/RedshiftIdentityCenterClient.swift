import Foundation

/// PuggleDB's registration with an IAM Identity Center instance: a public client allowed the scope `redshift:connect`
/// and one redirect address. Its secret goes with every token request, and a refresh token works only with the
/// registration it was given to, so both are kept together (`RedshiftIdentityCenterGrant`).
struct RedshiftIdentityCenterRegistration: Hashable, Sendable, Codable {
    var clientID: String
    var clientSecret: String
    /// When the registration stops working.
    var expiresAt: Date
    /// What it was registered for: the instance's issuer URL, its region and the redirect address.
    var issuerURL: String
    var region: String
    var redirectURI: String
    /// Whether it may use refresh tokens.
    var refreshes: Bool

    /// Whether it's still good for another `margin` seconds.
    func isValid(at now: Date, margin: TimeInterval = 300) -> Bool {
        expiresAt.timeIntervalSince(now) > margin
    }

    /// Whether it was made for this instance and region (and, when given, this redirect address).
    func matches(issuerURL: String, region: String, redirectURI: String? = nil) -> Bool {
        self.issuerURL == issuerURL && self.region == region && (redirectURI == nil || self.redirectURI == redirectURI)
    }
}

/// What a connection keeps in the keychain for IAM Identity Center (`ConnectionSecrets.oauthRefreshToken`): the refresh
/// token and the registration it belongs to, as JSON.
struct RedshiftIdentityCenterGrant: Hashable, Sendable, Codable {
    var refreshToken: String
    var registration: RedshiftIdentityCenterRegistration

    init(refreshToken: String, registration: RedshiftIdentityCenterRegistration) {
        self.refreshToken = refreshToken
        self.registration = registration
    }

    /// The grant kept as `text`; nil when it isn't one (a refresh token kept for another sign-in method, say).
    init?(kept text: String) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let grant = try? decoder.decode(Self.self, from: Data(text.utf8)), !grant.refreshToken.isEmpty else { return nil }
        self = grant
    }

    /// The JSON kept.
    var keptText: String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Tokens IAM Identity Center gave.
struct RedshiftIdentityCenterTokens: Hashable, Sendable {
    var accessToken: String
    var refreshToken: String?
    /// How long the access token is good for, in seconds.
    var lifetime: Int?
}

/// IAM Identity Center's OIDC service for one instance (`https://oidc.<region>.amazonaws.com`, or the test hook's
/// address): RegisterClient, the browser's authorization address, and CreateToken for an authorization code with PKCE
/// or for a refresh token. Its calls go unsigned through `AWSHTTPClient`, since whoever signs in this way has no AWS keys.
struct RedshiftIdentityCenterClient: Sendable {
    /// The scope Redshift's IAM Identity Center application grants.
    static let scope = "redshift:connect"

    /// Sends the calls (tests shorten its waits).
    var aws: AWSHTTPClient
    /// The instance's region: "us-east-1".
    let region: String
    /// The instance's issuer URL.
    let issuerURL: String
    /// The name PuggleDB registers itself with.
    let displayName: String
    /// The time the replies are read at.
    var now: @Sendable () -> Date = { Date() }

    /// The service's address in the region, or the test hook's: the browser signs in at its `/authorize`.
    var baseURL: URL { AWSServiceEndpoints.url(prefix: "oidc", region: region) }

    /// Registers PuggleDB as a public client for the redirect address. Asks to use refresh tokens too, unless
    /// `refreshes` is false; an instance that won't allow them gets a registration without.
    func register(redirectURI: String, refreshes: Bool = true) async throws -> RedshiftIdentityCenterRegistration {
        let request = RegisterRequest(clientName: displayName, scopes: [Self.scope], issuerUrl: issuerURL, redirectUris: [redirectURI],
                                      grantTypes: refreshes ? ["authorization_code", "refresh_token"] : ["authorization_code"])
        let reply: AWSJSONValue
        do {
            reply = try await call(.register, request)
        } catch let error as AWSServiceError {
            if refreshes, ["UnsupportedGrantTypeException", "InvalidClientMetadataException"].contains(Self.code(of: error)) {
                return try await register(redirectURI: redirectURI, refreshes: false)
            }
            throw Self.refusal(error, during: .register, issuerURL: issuerURL, region: region)
        }
        guard let clientID = reply.string("clientId"), let secret = reply.string("clientSecret") else {
            throw RedshiftSignInError(.invalidReply, "IAM Identity Center’s answer to PuggleDB’s registration had no client in it.")
        }
        let expires = reply.date("clientSecretExpiresAt") ?? now().addingTimeInterval(3600)
        return RedshiftIdentityCenterRegistration(clientID: clientID, clientSecret: secret, expiresAt: expires, issuerURL: issuerURL, region: region,
                                                  redirectURI: redirectURI, refreshes: refreshes)
    }

    /// Where the browser signs in: `/authorize` with the code flow's parameters, the scope and PKCE's challenge.
    func authorizationAddress(_ registration: RedshiftIdentityCenterRegistration, state: String, challenge: String) -> URL {
        let items = [("response_type", "code"), ("client_id", registration.clientID), ("redirect_uri", registration.redirectURI), ("state", state),
                     ("scopes", Self.scope), ("code_challenge", challenge), ("code_challenge_method", RedshiftPKCE.method)]
        var components = URLComponents(url: baseURL.appending(path: "authorize"), resolvingAgainstBaseURL: false) ?? URLComponents()
        components.percentEncodedQuery = items.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        return components.url ?? baseURL
    }

    /// The tokens for the code the browser brought back.
    func tokens(forCode code: String, verifier: String, registration: RedshiftIdentityCenterRegistration) async throws -> RedshiftIdentityCenterTokens {
        let request = TokenRequest(clientId: registration.clientID, clientSecret: registration.clientSecret, grantType: "authorization_code", code: code,
                                   codeVerifier: verifier, redirectUri: registration.redirectURI)
        do {
            return try Self.tokens(in: try await call(.token, request))
        } catch let error as AWSServiceError {
            guard ["InvalidGrantException", "ExpiredTokenException"].contains(Self.code(of: error)) else {
                throw Self.refusal(error, during: .token, issuerURL: issuerURL, region: region)
            }
            throw RedshiftSignInError(.refused, "IAM Identity Center refused the code the browser brought back: it expired or was used already. Sign in again.",
                                      detail: Self.said(error))
        }
    }

    /// New tokens for a refresh token. Throws `RedshiftGrantRefused` when the refresh token or the registration no
    /// longer works.
    func refreshed(_ refreshToken: String, registration: RedshiftIdentityCenterRegistration) async throws -> RedshiftIdentityCenterTokens {
        let request = TokenRequest(clientId: registration.clientID, clientSecret: registration.clientSecret, grantType: "refresh_token",
                                   refreshToken: refreshToken)
        do {
            return try Self.tokens(in: try await call(.token, request))
        } catch let error as AWSServiceError {
            guard Self.refusedGrantCodes.contains(Self.code(of: error)) else {
                throw Self.refusal(error, during: .token, issuerURL: issuerURL, region: region)
            }
            throw RedshiftGrantRefused(detail: Self.said(error))
        }
    }

    // MARK: Calls

    /// Which call it is.
    enum Call {
        case register, token

        var path: String {
            switch self {
            case .register: "/client/register"
            case .token: "/token"
            }
        }

        /// As IAM names it.
        var action: String {
            switch self {
            case .register: "sso-oauth:RegisterClient"
            case .token: "sso-oauth:CreateToken"
            }
        }
    }

    /// The codes that mean a refresh token, or the registration it belongs to, no longer works.
    static let refusedGrantCodes: Set<String> = ["InvalidGrantException", "ExpiredTokenException", "InvalidClientException",
                                                 "UnauthorizedClientException", "AccessDeniedException"]

    /// RegisterClient's request.
    private struct RegisterRequest: Encodable {
        var clientName: String
        var clientType = "public"
        var scopes: [String]
        var issuerUrl: String
        var redirectUris: [String]
        var grantTypes: [String]
    }

    /// CreateToken's request; the members a grant doesn't use are left out.
    private struct TokenRequest: Encodable {
        var clientId: String
        var clientSecret: String
        var grantType: String
        var code: String?
        var codeVerifier: String?
        var redirectUri: String?
        var refreshToken: String?
    }

    /// Sends one call and returns its JSON. A code or a refresh token works once, so a token request isn't sent again
    /// when IAM Identity Center fails to answer. Throws IAM Identity Center's refusal as `AWSServiceError`, which the
    /// callers put in sentences.
    private func call(_ call: Call, _ request: some Encodable) async throws -> AWSJSONValue {
        let body: Data
        do {
            body = try AWSJSONProtocol.body(request)
        } catch {
            throw RedshiftSignInError(.invalidReply, "PuggleDB couldn’t write its request to IAM Identity Center.")
        }
        let reply = try await aws.sendUnsigned(endpoint: "oidc", region: region, path: call.path,
                                               headers: [("content-type", "application/json"), ("accept", "application/json")], body: body,
                                               action: call.action, retriesServerErrors: call == .register)
        guard let value = AWSJSONValue.parse(reply.body), case .object = value else {
            throw RedshiftSignInError(.invalidReply, "IAM Identity Center’s answer couldn’t be read.")
        }
        return value
    }

    // MARK: Replies

    private static func tokens(in reply: AWSJSONValue) throws -> RedshiftIdentityCenterTokens {
        guard let access = reply.string("accessToken") else {
            throw RedshiftSignInError(.invalidReply, "IAM Identity Center’s answer had no access token in it.")
        }
        return RedshiftIdentityCenterTokens(accessToken: access, refreshToken: reply.string("refreshToken"), lifetime: reply.int("expiresIn"))
    }

    /// The error's code as an exception's name: AWS sends `x-amzn-ErrorType: InvalidGrantException`, and the body's
    /// OAuth error (`invalid_grant`) names the same one when the header is missing.
    static func code(of error: AWSServiceError) -> String {
        guard error.code.contains("_") || error.code == error.code.lowercased() else { return error.code }
        return error.code.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined() + "Exception"
    }

    /// "IAM Identity Center said: …", with its code; nil when it said nothing.
    static func said(_ error: AWSServiceError) -> String? {
        let text = error.message.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = code(of: error)
        if text.isEmpty { return code.isEmpty ? nil : "IAM Identity Center said: \(code)." }
        return "IAM Identity Center said: \(text) (\(code))"
    }

    /// IAM Identity Center's refusal, in a sentence with its words.
    static func refusal(_ error: AWSServiceError, during call: Call, issuerURL: String, region: String) -> RedshiftSignInError {
        let message: String
        switch code(of: error) {
        case "AccessDeniedException":
            message = "IAM Identity Center refused the sign-in: the user isn’t assigned to Redshift’s IAM Identity Center application. Ask whoever manages IAM Identity Center to assign them, or a group they’re in."
        case "InvalidRequestException" where call == .register, "InvalidClientMetadataException":
            message = "IAM Identity Center refused PuggleDB’s registration. Check the issuer URL (\(issuerURL)) and the region (\(region)): they must be the instance’s."
        case "InvalidRedirectUriException":
            message = "IAM Identity Center refused the address the browser comes back to. Use another port for the sign-in, or ask whoever manages IAM Identity Center which ones it allows."
        case "InvalidScopeException":
            message = "IAM Identity Center refused the scope redshift:connect. Redshift’s IAM Identity Center application must be set up for the instance."
        case "InvalidClientException", "UnauthorizedClientException":
            message = "IAM Identity Center no longer takes PuggleDB’s registration. Sign in again."
        case "SlowDownException":
            message = "IAM Identity Center is turning away sign-ins for a moment because there were too many. Wait a little, then try again."
        default:
            if error.isThrottled {
                message = "IAM Identity Center is turning away sign-ins for a moment because there were too many. Wait a little, then try again."
            } else if error.isServerFault {
                message = "IAM Identity Center couldn’t answer just now. Try again in a moment."
            } else {
                message = call == .register ? "IAM Identity Center refused PuggleDB’s registration." : "IAM Identity Center refused to give a token."
            }
        }
        return RedshiftSignInError(.refused, message, detail: said(error))
    }
}

/// An identity provider or IAM Identity Center refused a refresh token (or the registration it belongs to): it expired,
/// was revoked or was used up. The sign-in forgets it and goes to the browser.
struct RedshiftGrantRefused: Error {
    var detail: String?
}
