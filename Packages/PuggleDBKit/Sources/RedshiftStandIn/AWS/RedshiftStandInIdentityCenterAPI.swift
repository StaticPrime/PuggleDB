import AuroraStandIn
import Foundation
import PuggleDBKit

/// IAM Identity Center as the fake AWS endpoint plays it, unsigned as AWS's own are: its OIDC service (RegisterClient
/// at `POST /client/register`, the browser's `GET /authorize`, which signs the test person in at once and sends the
/// browser back with a code, and CreateToken at `POST /token` for codes with PKCE and refresh tokens), and its portal's
/// GetRoleCredentials (`GET /federation/credentials`), which turns an access token into the permission set's temporary
/// AWS keys.
struct RedshiftStandInIdentityCenterAPI: Sendable {
    /// The permission set an IAM Identity Center sign-in may take on in the stand-in's account.
    static let permissionSet = "PuggleDBRedshiftAccess"
    /// The scopes a client may register for.
    static let scopes: Set<String> = ["redshift:connect", "sso:account:access", "openid"]
    /// The grants a client may register for.
    static let grantTypes: Set<String> = ["authorization_code", "refresh_token"]
    /// How long a client's registration lasts.
    static let registrationLifetime: TimeInterval = 90 * 86_400

    let configuration: RedshiftStandInConfiguration
    let identityProviders: RedshiftStandInIdentityProviders
    let sessions: RedshiftStandInAWSSessions

    /// Answers a request for one of IAM Identity Center's paths; nil when the path isn't one.
    func answer(_ request: StandInHTTPServer.Request, baseURL: String, requestID: String, at date: Date) -> (action: String, response: StandInHTTPServer.Response)? {
        switch (request.method, request.path) {
        case ("POST", "/client/register"):
            do throws(RedshiftStandInAWSError) {
                return ("RegisterClient", try register(request.body, baseURL: baseURL, requestID: requestID, at: date))
            } catch {
                return ("RegisterClient", RedshiftStandInAWSFormat.oauthError(error, requestID: requestID))
            }
        case ("GET", "/authorize"):
            return ("Authorize", authorize(request.query, at: date))
        case ("POST", "/token"):
            do throws(RedshiftStandInAWSError) {
                return ("CreateToken", try token(request.body, requestID: requestID, at: date))
            } catch {
                return ("CreateToken", RedshiftStandInAWSFormat.oauthError(error, requestID: requestID))
            }
        case ("GET", "/federation/credentials"):
            do throws(RedshiftStandInAWSError) {
                return ("GetRoleCredentials", try roleCredentials(request, requestID: requestID, at: date))
            } catch {
                return ("GetRoleCredentials", RedshiftStandInAWSFormat.portalError(error, requestID: requestID))
            }
        default:
            return nil
        }
    }

    // MARK: RegisterClient

    private func register(_ body: Data, baseURL: String, requestID: String, at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        guard let input = RedshiftStandInAWSFormat.object(body) else { throw Self.error("InvalidRequestException", "The request body isn't JSON.") }
        guard let name = RedshiftStandInServerlessAPI.text(input["clientName"]) else { throw Self.error("InvalidRequestException", "clientName is required.") }
        guard let type = RedshiftStandInServerlessAPI.text(input["clientType"]) else { throw Self.error("InvalidRequestException", "clientType is required.") }
        guard type == "public" else { throw Self.error("InvalidClientMetadataException", "Invalid client type: \(type).") }
        if let issuer = RedshiftStandInServerlessAPI.text(input["issuerUrl"]), issuer != RedshiftStandInIdentityProviders.identityCenterIssuer {
            throw Self.error("InvalidRequestException", "The issuer URL \(issuer) isn't this IAM Identity Center instance's.")
        }
        let scopes = (input["scopes"] as? [String]) ?? []
        if let scope = scopes.first(where: { !Self.scopes.contains($0) }) { throw Self.error("InvalidScopeException", "Invalid scope requested: \(scope).") }
        let grants = (input["grantTypes"] as? [String]) ?? ["authorization_code"]
        if let grant = grants.first(where: { !Self.grantTypes.contains($0) }) {
            throw Self.error("UnsupportedGrantTypeException", "Unsupported grant type: \(grant).")
        }
        let redirects = (input["redirectUris"] as? [String]) ?? []
        if grants.contains("authorization_code"), redirects.isEmpty {
            throw Self.error("InvalidRequestException", "redirectUris is required for the authorization_code grant.")
        }
        if let redirect = redirects.first(where: { !Self.isLoopback($0) }) {
            throw Self.error("InvalidRedirectUriException", "Invalid redirect URI: \(redirect). A public client may come back only to 127.0.0.1 or localhost.")
        }
        let clientID = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(24))
        let secret = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(64))
        let expires = date.addingTimeInterval(Self.registrationLifetime)
        let client = RedshiftStandInIdentityProviders.RegisteredClient(name: name, secret: secret, redirectURIs: redirects, grantTypes: grants,
                                                                      scopes: scopes, issuedAt: date, expiresAt: expires)
        identityProviders.withState { $0.clients[clientID] = client }
        return RedshiftStandInAWSFormat.json(["clientId": clientID, "clientSecret": secret, "clientIdIssuedAt": Int(date.timeIntervalSince1970),
                                              "clientSecretExpiresAt": Int(expires.timeIntervalSince1970), "authorizationEndpoint": baseURL + "/authorize",
                                              "tokenEndpoint": baseURL + "/token"],
                                             contentType: "application/json", requestID: requestID)
    }

    // MARK: The browser's sign-in

    /// `GET /authorize`: signs in the test person (`user`, else the default one) at once and sends the browser back to the
    /// client's redirect URI with a code and the state, or with an error. A client or redirect URI it doesn't know gets a
    /// page instead, as a browser can't be sent somewhere unknown.
    private func authorize(_ query: [(name: String, value: String)], at date: Date) -> StandInHTTPServer.Response {
        let parameters = RedshiftStandInQueryParameters(query)
        let clientID = parameters.text("client_id") ?? ""
        guard let client = identityProviders.withState({ $0.clients[clientID] }), date < client.expiresAt else {
            return RedshiftStandInAWSFormat.htmlPage("IAM Identity Center", ["The client \(clientID) isn't registered, or its registration has expired."],
                                                     status: 400)
        }
        guard let redirect = parameters.text("redirect_uri"), client.redirectURIs.contains(redirect) else {
            return RedshiftStandInAWSFormat.htmlPage("IAM Identity Center", ["The redirect URI isn't one the client registered."], status: 400)
        }
        let state = parameters.string("state")
        func back(_ fields: [(String, String)]) -> StandInHTTPServer.Response {
            RedshiftStandInAWSFormat.redirect(RedshiftStandInAWSFormat.url(redirect, adding: fields + (state.map { [("state", $0)] } ?? [])))
        }
        guard parameters.text("response_type") == "code" else {
            return back([("error", "unsupported_response_type"), ("error_description", "Only response_type=code is supported.")])
        }
        let scopes = (parameters.text("scopes") ?? parameters.text("scope") ?? "").split(separator: " ").map(String.init)
        if let scope = scopes.first(where: { !client.scopes.contains($0) }) {
            return back([("error", "invalid_scope"), ("error_description", "The client didn't register the scope \(scope).")])
        }
        guard let challenge = parameters.text("code_challenge"), (parameters.text("code_challenge_method") ?? "S256") == "S256" else {
            return back([("error", "invalid_request"), ("error_description", "A code_challenge with code_challenge_method S256 is required.")])
        }
        let refused = identityProviders.withState { state -> Bool in
            defer { state.refusesNextSignIn = false }
            return state.refusesNextSignIn
        }
        let named = parameters.text("user")
        let person: RedshiftStandInIdentityProviders.Person? = if let named {
            RedshiftStandInIdentityProviders.person(matching: named)
        } else {
            identityProviders.withState { $0.defaultPerson }
        }
        guard !refused, let person else {
            return back([("error", "access_denied"), ("error_description", named != nil && !refused ? "There's no test user named \(named ?? "")."
                : "The user isn't assigned to Redshift's IAM Identity Center application.")])
        }
        let code = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(32))
        let issued = RedshiftStandInIdentityProviders.AuthorizationCode(person: person, clientID: clientID, redirectURI: redirect, codeChallenge: challenge,
                                                                        scopes: scopes, nonce: nil, issuer: RedshiftStandInIdentityProviders.identityCenterIssuer,
                                                                        tenant: nil, expiresAt: date.addingTimeInterval(300))
        identityProviders.withState { $0.codes[code] = issued }
        return back([("code", code)])
    }

    // MARK: CreateToken

    private func token(_ body: Data, requestID: String, at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        guard let input = RedshiftStandInAWSFormat.object(body) else { throw Self.error("InvalidRequestException", "The request body isn't JSON.") }
        let clientID = RedshiftStandInServerlessAPI.text(input["clientId"]) ?? ""
        guard let client = identityProviders.withState({ $0.clients[clientID] }),
              RedshiftStandInServerlessAPI.text(input["clientSecret"]) == client.secret else {
            throw RedshiftStandInAWSError(code: "InvalidClientException", message: "Invalid client provided", status: 401)
        }
        guard date < client.expiresAt else { throw RedshiftStandInAWSError(code: "InvalidClientException", message: "The client has expired.", status: 401) }
        let grant = RedshiftStandInServerlessAPI.text(input["grantType"]) ?? ""
        guard client.grantTypes.contains(grant) else {
            throw Self.error(Self.grantTypes.contains(grant) ? "UnauthorizedClientException" : "UnsupportedGrantTypeException",
                             "The client may not use the grant type \(grant).")
        }
        let person: RedshiftStandInIdentityProviders.Person
        let scopes: [String]
        var refreshToken = RedshiftStandInServerlessAPI.text(input["refreshToken"])
        if grant == "authorization_code" {
            let code = RedshiftStandInServerlessAPI.text(input["code"]) ?? ""
            guard let issued = identityProviders.withState({ $0.codes.removeValue(forKey: code) }), issued.clientID == clientID,
                  issued.issuer == RedshiftStandInIdentityProviders.identityCenterIssuer, date < issued.expiresAt,
                  RedshiftStandInServerlessAPI.text(input["redirectUri"]) == issued.redirectURI,
                  RedshiftStandInIdentityProviders.verifies(RedshiftStandInServerlessAPI.text(input["codeVerifier"]), challenge: issued.codeChallenge) else {
                throw Self.error("InvalidGrantException", "Invalid grant provided")
            }
            person = issued.person
            scopes = issued.scopes
            refreshToken = nil
        } else {
            guard let given = refreshToken, let issued = identityProviders.withState({ $0.refreshTokens[given] }), issued.clientID == clientID,
                  date < issued.expiresAt else {
                throw Self.error("InvalidGrantException", "Invalid grant provided")
            }
            person = issued.person
            scopes = issued.scopes
        }
        let lifetime = RedshiftStandInIdentityProviders.tokenLifetime
        let accessToken = identityProviders.identityCenterAccessToken(for: person, clientID: clientID, scopes: scopes, lifetime: lifetime, at: date)
        var reply: [String: Any] = ["accessToken": accessToken, "tokenType": "Bearer", "expiresIn": Int(lifetime)]
        if client.grantTypes.contains("refresh_token") {
            let token = refreshToken ?? ("aor" + RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(48)))
            if refreshToken == nil {
                let issued = RedshiftStandInIdentityProviders.IssuedToken(person: person, clientID: clientID, scopes: scopes, issuedAt: date,
                                                                          expiresAt: date.addingTimeInterval(Self.registrationLifetime))
                identityProviders.withState { $0.refreshTokens[token] = issued }
            }
            reply["refreshToken"] = token
        }
        return RedshiftStandInAWSFormat.json(reply, contentType: "application/json", requestID: requestID)
    }

    // MARK: The portal

    private func roleCredentials(_ request: StandInHTTPServer.Request, requestID: String,
                                 at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let unauthorized = RedshiftStandInAWSError(code: "UnauthorizedException", message: "Session token not found or invalid", status: 401)
        guard let token = request.header("x-amz-sso_bearer_token")?.trimmingCharacters(in: .whitespaces), !token.isEmpty,
              let issued = identityProviders.withState({ $0.identityCenterTokens[token] }), date < issued.expiresAt else { throw unauthorized }
        let parameters = RedshiftStandInQueryParameters(request.query)
        guard let account = parameters.text("account_id"), let role = parameters.text("role_name") else {
            throw RedshiftStandInAWSError(code: "InvalidRequestException", message: "account_id and role_name are required.")
        }
        guard account == configuration.account, role == Self.permissionSet else {
            throw RedshiftStandInAWSError(code: "ForbiddenException", message: "No access", status: 403)
        }
        let suffix = RedshiftStandInDigest.hex(RedshiftStandInDigest.sha256(Array(("permission-set|" + role).utf8))).prefix(16)
        let roleARN = "arn:aws:iam::\(account):role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_\(role)_\(suffix)"
        let session = sessions.issue(roleARN: roleARN, sessionName: RedshiftStandInSTSAPI.sessionNameOrFallback(issued.person.userName),
                                     duration: 3600, at: date)
        let credentials: [String: Any] = ["accessKeyId": session.credentials.accessKeyID, "secretAccessKey": session.credentials.secretAccessKey,
                                          "sessionToken": session.credentials.sessionToken ?? "",
                                          "expiration": Int((session.expiration.timeIntervalSince1970 * 1000).rounded())]
        return RedshiftStandInAWSFormat.json(["roleCredentials": credentials], contentType: "application/json", requestID: requestID)
    }

    // MARK: Parts

    /// An IAM Identity Center OIDC error: 400 unless it's about the client.
    private static func error(_ code: String, _ message: String) -> RedshiftStandInAWSError {
        RedshiftStandInAWSError(code: code, message: message)
    }

    /// Whether `uri` comes back to this Mac: `http://127.0.0.1…` or `http://localhost…`.
    static func isLoopback(_ uri: String) -> Bool {
        guard let components = URLComponents(string: uri), components.scheme == "http" else { return false }
        return ["127.0.0.1", "localhost", "[::1]", "::1"].contains(components.host ?? "")
    }
}
