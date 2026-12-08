import Foundation

/// PuggleDB's registration with an IAM Identity Center instance: a public client allowed its scopes (`redshift:connect`
/// for Amazon Redshift, `sso:account:access` for AWS accounts' roles) and one redirect address. Its secret goes with
/// every token request, and a refresh token works only with the registration it was given to, so both are kept together
/// (`AWSIdentityCenterGrant`).
struct AWSIdentityCenterRegistration: Hashable, Sendable, Codable {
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
    /// The scopes it was registered for; nil for Amazon Redshift's, which keeps none (`redshift:connect`).
    var scopes: [String]? = nil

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
struct AWSIdentityCenterGrant: Hashable, Sendable, Codable {
    var refreshToken: String
    var registration: AWSIdentityCenterRegistration

    init(refreshToken: String, registration: AWSIdentityCenterRegistration) {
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
struct AWSIdentityCenterTokens: Hashable, Sendable {
    var accessToken: String
    var refreshToken: String?
    /// How long the access token is good for, in seconds.
    var lifetime: Int?
}

/// IAM Identity Center's OIDC service for one instance (`https://oidc.<region>.amazonaws.com`, or the test hook's
/// address): RegisterClient, the browser's authorization address, and CreateToken for an authorization code with PKCE
/// or for a refresh token. Its calls go unsigned through `AWSHTTPClient`, since whoever signs in this way has no AWS keys.
struct AWSIdentityCenterClient: Sendable {
    /// The sentences for IAM Identity Center's refusals that depend on what the sign-in is for.
    struct Refusals: Sendable {
        /// The user isn't assigned to what the scopes ask for (AccessDeniedException).
        var notAssigned: String
        /// IAM Identity Center refused the scopes (InvalidScopeException).
        var scopeRefused: String
    }

    /// Sends the calls (tests shorten its waits).
    var aws: AWSHTTPClient
    /// The instance's region: "us-east-1".
    let region: String
    /// The instance's issuer URL, or the AWS access portal's start URL.
    let issuerURL: String
    /// The name PuggleDB registers itself with.
    let displayName: String
    /// The scopes PuggleDB registers for and asks for.
    let scopes: [String]
    /// What refusals say.
    let refusals: Refusals
    /// Whether registrations record their scopes (Amazon Redshift's keep none, as they always have).
    var recordsScopes = true
    /// The OIDC service's address in the region; nil for `oidc.<region>.amazonaws.com` (or the test hook's).
    var endpoint: URL?
    /// The time the replies are read at.
    var now: @Sendable () -> Date = { Date() }

    init(aws: AWSHTTPClient, region: String, issuerURL: String, displayName: String, scopes: [String], refusals: Refusals) {
        self.aws = aws
        self.region = region
        self.issuerURL = issuerURL
        self.displayName = displayName
        self.scopes = scopes
        self.refusals = refusals
    }

    /// The service's address in the region, or the test hook's: the browser signs in at its `/authorize`.
    var baseURL: URL {
        if AWSServiceEndpoints.override == nil, let endpoint { return endpoint }
        return AWSServiceEndpoints.url(prefix: "oidc", region: region)
    }

    /// Registers PuggleDB as a public client for the redirect address. Asks to use refresh tokens too, unless
    /// `refreshes` is false; an instance that won't allow them gets a registration without.
    func register(redirectURI: String, refreshes: Bool = true) async throws -> AWSIdentityCenterRegistration {
        let request = RegisterRequest(clientName: displayName, scopes: scopes, issuerUrl: issuerURL, redirectUris: [redirectURI],
                                      grantTypes: refreshes ? ["authorization_code", "refresh_token"] : ["authorization_code"])
        let reply: AWSJSONValue
        do {
            reply = try await call(.register, request)
        } catch let error as AWSServiceError {
            if refreshes, ["UnsupportedGrantTypeException", "InvalidClientMetadataException"].contains(Self.code(of: error)) {
                return try await register(redirectURI: redirectURI, refreshes: false)
            }
            throw refusal(error, during: .register)
        }
        guard let clientID = reply.string("clientId"), let secret = reply.string("clientSecret") else {
            throw AWSSignInError(.invalidReply, "IAM Identity Center’s answer to PuggleDB’s registration had no client in it.")
        }
        let expires = reply.date("clientSecretExpiresAt") ?? now().addingTimeInterval(3600)
        return AWSIdentityCenterRegistration(clientID: clientID, clientSecret: secret, expiresAt: expires, issuerURL: issuerURL, region: region,
                                             redirectURI: redirectURI, refreshes: refreshes, scopes: recordsScopes ? scopes : nil)
    }

    /// Where the browser signs in: `/authorize` with the code flow's parameters, the scope and PKCE's challenge.
    func authorizationAddress(_ registration: AWSIdentityCenterRegistration, state: String, challenge: String) -> URL {
        let items = [("response_type", "code"), ("client_id", registration.clientID), ("redirect_uri", registration.redirectURI), ("state", state),
                     ("scopes", scopes.joined(separator: " ")), ("code_challenge", challenge), ("code_challenge_method", AWSPKCE.method)]
        var components = URLComponents(url: baseURL.appending(path: "authorize"), resolvingAgainstBaseURL: false) ?? URLComponents()
        components.percentEncodedQuery = items.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
        return components.url ?? baseURL
    }

    /// The tokens for the code the browser brought back.
    func tokens(forCode code: String, verifier: String, registration: AWSIdentityCenterRegistration) async throws -> AWSIdentityCenterTokens {
        let request = TokenRequest(clientId: registration.clientID, clientSecret: registration.clientSecret, grantType: "authorization_code", code: code,
                                   codeVerifier: verifier, redirectUri: registration.redirectURI)
        do {
            return try Self.tokens(in: try await call(.token, request))
        } catch let error as AWSServiceError {
            guard ["InvalidGrantException", "ExpiredTokenException"].contains(Self.code(of: error)) else {
                throw refusal(error, during: .token)
            }
            throw AWSSignInError(.refused, "IAM Identity Center refused the code the browser brought back: it expired or was used already. Sign in again.",
                                 detail: Self.said(error))
        }
    }

    /// New tokens for a refresh token. Throws `AWSGrantRefused` when the refresh token or the registration no
    /// longer works.
    func refreshed(_ refreshToken: String, registration: AWSIdentityCenterRegistration) async throws -> AWSIdentityCenterTokens {
        let request = TokenRequest(clientId: registration.clientID, clientSecret: registration.clientSecret, grantType: "refresh_token",
                                   refreshToken: refreshToken)
        do {
            return try Self.tokens(in: try await call(.token, request))
        } catch let error as AWSServiceError {
            guard Self.refusedGrantCodes.contains(Self.code(of: error)) else {
                throw refusal(error, during: .token)
            }
            throw AWSGrantRefused(detail: Self.said(error))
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
            throw AWSSignInError(.invalidReply, "PuggleDB couldn’t write its request to IAM Identity Center.")
        }
        var aws = aws
        if AWSServiceEndpoints.override == nil, let endpoint { aws.endpoint = endpoint }
        let reply = try await aws.sendUnsigned(endpoint: "oidc", region: region, path: call.path,
                                               headers: [("content-type", "application/json"), ("accept", "application/json")], body: body,
                                               action: call.action, retriesServerErrors: call == .register)
        guard let value = AWSJSONValue.parse(reply.body), case .object = value else {
            throw AWSSignInError(.invalidReply, "IAM Identity Center’s answer couldn’t be read.")
        }
        return value
    }

    // MARK: Replies

    private static func tokens(in reply: AWSJSONValue) throws -> AWSIdentityCenterTokens {
        guard let access = reply.string("accessToken") else {
            throw AWSSignInError(.invalidReply, "IAM Identity Center’s answer had no access token in it.")
        }
        return AWSIdentityCenterTokens(accessToken: access, refreshToken: reply.string("refreshToken"), lifetime: reply.int("expiresIn"))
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
    func refusal(_ error: AWSServiceError, during call: Call) -> AWSSignInError {
        let message: String
        switch Self.code(of: error) {
        case "AccessDeniedException":
            message = refusals.notAssigned
        case "InvalidRequestException" where call == .register, "InvalidClientMetadataException":
            message = "IAM Identity Center refused PuggleDB’s registration. Check the issuer URL (\(issuerURL)) and the region (\(region)): they must be the instance’s."
        case "InvalidRedirectUriException":
            message = "IAM Identity Center refused the address the browser comes back to. Use another port for the sign-in, or ask whoever manages IAM Identity Center which ones it allows."
        case "InvalidScopeException":
            message = refusals.scopeRefused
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
        return AWSSignInError(.refused, message, detail: Self.said(error))
    }
}

/// An identity provider or IAM Identity Center refused a refresh token (or the registration it belongs to): it expired,
/// was revoked or was used up. The sign-in forgets it and goes to the browser.
struct AWSGrantRefused: Error {
    var detail: String?
}
