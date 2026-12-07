import AuroraStandIn
import Foundation

/// The test identity providers' pages and endpoints, on their own port of 127.0.0.1 over plain HTTP. Every sign-in
/// finishes with no one at the browser: the provider signs in the test person at once and hands PuggleDB's listener
/// the answer, with a redirect (OpenID Connect) or by posting it from here (SAML, and the Entra-like tenant's
/// `form_post`), falling back to a page that posts it from the browser when the listener can't be reached from here.
///
/// Who signs in:
/// - the person `/as/<user>/` names, before any path ("/as/bob/saml/start"), else the query's `user`, else the
///   default person (alice, unless `/standin/sign-in-as` changed it);
/// - nobody, after `/deny/` or `/standin/refuse-next`: the provider says the sign-in failed, as it does when a person
///   cancels.
///
/// Paths:
/// - `/saml/start?port=N`: SAML for the AWS app, posting a response to `http://127.0.0.1:N/redshift/`; also `roles`
///   (role names or ARNs, comma-separated), `provider` (the SAML provider the Role attribute names), `lifetime`
///   (seconds the assertion lasts, at most 300), `RelayState` and `deliver=browser` (post from the browser);
/// - `/.well-known/openid-configuration`, `/oauth2/authorize`, `/oauth2/token` and `/oauth2/keys`: the OpenID Connect
///   provider for IAM federation, whose issuer is the base URL;
/// - `/<tenant>/v2.0/.well-known/openid-configuration`, `/<tenant>/oauth2/v2.0/authorize`, `/<tenant>/oauth2/v2.0/token`
///   and `/<tenant>/discovery/v2.0/keys`: the Entra-like tenant, under any tenant ID or domain;
/// - `/standin/sign-in-as?user=`, `/standin/refuse-next`, `/standin/expire` and `/standin/token?kind=entra|oidc|idc&user=`:
///   hooks for tests.
final class RedshiftStandInIdentityProviderServer: Sendable {
    let configuration: RedshiftStandInConfiguration
    let identityProviders: RedshiftStandInIdentityProviders
    /// Expires everything issued so far, the fake AWS endpoint's role sessions included.
    let expireEverything: @Sendable (Date) -> Void
    /// Posts answers to PuggleDB's listener, never through a proxy.
    private let poster: URLSession

    /// The default port PuggleDB's sign-in listens on.
    static let defaultListenerPort = 7890

    init(configuration: RedshiftStandInConfiguration, identityProviders: RedshiftStandInIdentityProviders,
         expireEverything: @escaping @Sendable (Date) -> Void) {
        self.configuration = configuration
        self.identityProviders = identityProviders
        self.expireEverything = expireEverything
        let settings = URLSessionConfiguration.ephemeral
        settings.connectionProxyDictionary = [:]
        settings.timeoutIntervalForRequest = 10
        poster = URLSession(configuration: settings)
    }

    // MARK: Routing

    /// A request's path once a `/as/<user>/` or `/deny/` prefix is taken off.
    struct Route: Sendable, Hashable {
        var path: String
        var user: String?
        var denies = false

        init(_ path: String) {
            self.path = path
            if path == "/deny" || path.hasPrefix("/deny/") {
                denies = true
                self.path = String(path.dropFirst("/deny".count))
            } else if path.hasPrefix("/as/") {
                let parts = path.dropFirst("/as/".count).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                user = parts.first.map { String($0).removingPercentEncoding ?? String($0) }.flatMap { $0.isEmpty ? nil : $0 }
                self.path = parts.count > 1 ? "/" + parts[1] : "/"
            }
            if self.path.isEmpty { self.path = "/" }
        }
    }

    /// Answers one request.
    func answer(_ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let route = Route(request.path)
        let date = Date()
        let query = RedshiftStandInQueryParameters(request.query)
        let parts = route.path.split(separator: "/").map(String.init)
        switch (request.method, route.path) {
        case ("GET", "/"):
            return index()
        case ("GET", "/saml/start"):
            return await samlStart(query, route: route, at: date)
        case ("GET", "/.well-known/openid-configuration"):
            return Self.json(openIDConfiguration())
        case ("GET", "/oauth2/authorize"):
            return await authorize(query, route: route, tenant: nil, at: date)
        case ("POST", "/oauth2/token"):
            return token(RedshiftStandInQueryParameters(request.form), tenant: nil, at: date)
        case ("GET", "/oauth2/keys"):
            return Self.json(identityProviders.key.jwks)
        case (_, let path) where path.hasPrefix("/standin/"):
            return hook(String(path.dropFirst("/standin/".count)), query, at: date)
        default:
            break
        }
        // The Entra-like tenant: /<tenant>/…
        if parts.count >= 2, let tenant = parts.first, Self.isTenant(tenant) {
            switch (request.method, Array(parts.dropFirst())) {
            case ("GET", ["v2.0", ".well-known", "openid-configuration"]):
                return Self.json(entraConfiguration(tenant: tenant))
            case ("GET", ["oauth2", "v2.0", "authorize"]):
                return await authorize(query, route: route, tenant: tenant, at: date)
            case ("POST", ["oauth2", "v2.0", "authorize"]):
                return await authorize(RedshiftStandInQueryParameters(request.form), route: route, tenant: tenant, at: date)
            case ("POST", ["oauth2", "v2.0", "token"]):
                return token(RedshiftStandInQueryParameters(request.form), tenant: tenant, at: date)
            case ("GET", ["discovery", "v2.0", "keys"]):
                return Self.json(identityProviders.key.jwks)
            default:
                break
            }
        }
        return RedshiftStandInAWSFormat.htmlPage("Not found", ["The test identity providers have nothing at \(request.path)."], status: 404)
    }

    /// Whether a path's first part can be a tenant: a GUID or a domain name, as Entra ID takes them.
    static func isTenant(_ text: String) -> Bool {
        !text.isEmpty && !["saml", "oauth2", "standin", "as", "deny", ".well-known"].contains(text)
            && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }
    }

    // MARK: Who signs in

    /// Who a sign-in at the browser signs in, or why nobody is.
    enum Signer: Sendable {
        case person(RedshiftStandInIdentityProviders.Person)
        case refused(String)
    }

    /// The person `route` and the query name, else the default person; a refusal after `/deny/` or a refuse-next.
    func signer(_ route: Route, _ query: RedshiftStandInQueryParameters) -> Signer {
        let refusesNext = identityProviders.withState { state -> Bool in
            defer { state.refusesNextSignIn = false }
            return state.refusesNextSignIn
        }
        if route.denies || refusesNext { return .refused("The user declined to sign in.") }
        if let named = route.user ?? query.text("user") {
            guard let person = RedshiftStandInIdentityProviders.person(matching: named) else {
                return .refused("There's no test user named \(named).")
            }
            return .person(person)
        }
        if let hint = query.text("login_hint"), let person = RedshiftStandInIdentityProviders.person(matching: hint) { return .person(person) }
        return .person(identityProviders.withState { $0.defaultPerson })
    }

    // MARK: SAML

    /// `/saml/start`: signs the person in and posts the SAML response for the AWS app to PuggleDB's listener.
    private func samlStart(_ query: RedshiftStandInQueryParameters, route: Route, at date: Date) async -> StandInHTTPServer.Response {
        let title = "Test SAML identity provider"
        let portText = query.text("port") ?? String(Self.defaultListenerPort)
        guard let port = Int(portText), (1...65_535).contains(port) else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["\(portText) isn't a port PuggleDB can listen on."], status: 400)
        }
        let roles = samlRoles(query.text("roles"))
        guard !roles.isEmpty else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["The stand-in's account has no IAM role to offer."], status: 400)
        }
        let provider = query.text("provider").map { $0.hasPrefix("arn:") ? $0 : "arn:aws:iam::\(configuration.account):saml-provider/\($0)" }
            ?? configuration.samlProvider
        let lifetime = min(max(Double(query.text("lifetime") ?? "") ?? RedshiftStandInSAML.assertionLifetime, 0), RedshiftStandInSAML.assertionLifetime)
        let issuer = identityProviders.samlIssuer
        let encoded: String
        let outcome: String
        switch signer(route, query) {
        case .refused(let reason):
            encoded = RedshiftStandInSAML.refusal(reason, issuer: issuer, at: date)
            outcome = "The sign-in failed: " + reason
        case .person(let person):
            let made = RedshiftStandInSAML.response(for: person, roles: roles, provider: provider, issuer: issuer, at: date)
            let assertion = RedshiftStandInIdentityProviders.SAMLAssertion(person: person, roles: roles, issuedAt: date,
                                                                           expiresAt: date.addingTimeInterval(lifetime), isUsed: false)
            identityProviders.withState { $0.assertions[made.assertionID] = assertion }
            encoded = made.encoded
            outcome = "Signed in as \(person.userName), offering " + roles.joined(separator: " and ") + "."
        }
        let fields = [("SAMLResponse", encoded), ("RelayState", query.string("RelayState") ?? "")]
        let destination = "http://127.0.0.1:\(port)/redshift/"
        if query.text("deliver") == "browser" { return Self.postingPage(fields, to: destination, title: title, note: outcome) }
        return await post(fields, to: destination, title: title, outcome: outcome)
    }

    /// The roles a SAML response offers: those `names` lists (role names or ARNs, comma-separated; a name is a role in
    /// the stand-in's account, which may not trust the provider), else `…/puggledb-saml`, else every role but the one
    /// Redshift takes on for COPY.
    func samlRoles(_ names: String?) -> [String] {
        guard let names else {
            let saml = configuration.iamRoles.filter { $0.hasSuffix("/puggledb-saml") }
            return saml.isEmpty ? configuration.iamRoles.filter { !$0.hasSuffix("/" + RedshiftStandInAWSSessions.copyRoleName) } : saml
        }
        var roles: [String] = []
        for name in names.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            let arn = name.hasPrefix("arn:") ? name : "arn:aws:iam::\(configuration.account):role/\(name)"
            if !roles.contains(arn) { roles.append(arn) }
        }
        return roles
    }

    // MARK: OpenID Connect and the Entra-like tenant

    /// The OpenID Connect provider's discovery document.
    private func openIDConfiguration() -> [String: Any] {
        let base = identityProviders.oidcIssuer
        return ["issuer": base, "authorization_endpoint": base + "/oauth2/authorize", "token_endpoint": base + "/oauth2/token",
                "jwks_uri": base + "/oauth2/keys", "response_types_supported": ["code"], "response_modes_supported": ["query", "form_post"],
                "grant_types_supported": ["authorization_code", "refresh_token"], "subject_types_supported": ["public"],
                "id_token_signing_alg_values_supported": ["RS256"], "scopes_supported": ["openid", "email", "profile", "offline_access"],
                "token_endpoint_auth_methods_supported": ["none", "client_secret_post"], "code_challenge_methods_supported": ["S256"],
                "claims_supported": ["sub", "email", "email_verified", "name", "preferred_username", "groups", "nonce"]]
    }

    /// The Entra-like tenant's discovery document (v2.0). Its issuer is always the tenant's ID, whatever `tenant` the
    /// path names.
    private func entraConfiguration(tenant: String) -> [String: Any] {
        let base = identityProviders.baseURL + "/" + tenant
        return ["issuer": identityProviders.entraIssuer(), "authorization_endpoint": base + "/oauth2/v2.0/authorize",
                "token_endpoint": base + "/oauth2/v2.0/token", "jwks_uri": base + "/discovery/v2.0/keys",
                "response_types_supported": ["code"], "response_modes_supported": ["query", "form_post"],
                "subject_types_supported": ["pairwise"], "id_token_signing_alg_values_supported": ["RS256"],
                "scopes_supported": ["openid", "profile", "email", "offline_access"], "tenant_region_scope": "NA",
                "token_endpoint_auth_methods_supported": ["client_secret_post", "private_key_jwt", "client_secret_basic"],
                "code_challenge_methods_supported": ["S256"]]
    }

    /// The authorization endpoint (`tenant` nil for the OpenID Connect provider): signs the person in at once and sends
    /// the browser back to the redirect URI with a code, or with an error. A client or redirect URI it doesn't know gets
    /// a page instead, as a browser can't be sent somewhere unknown.
    private func authorize(_ query: RedshiftStandInQueryParameters, route: Route, tenant: String?,
                           at date: Date) async -> StandInHTTPServer.Response {
        let title = tenant == nil ? "Test OpenID Connect provider" : "Test Entra-like tenant"
        let expectedClient = tenant == nil ? RedshiftStandInIdentityProviders.oidcClientID : RedshiftStandInIdentityProviders.entraClientID
        let clientID = query.text("client_id") ?? ""
        guard clientID == expectedClient else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["There's no application with the client ID \(clientID). It's \(expectedClient)."], status: 400)
        }
        guard let redirect = query.text("redirect_uri"), RedshiftStandInIdentityCenterAPI.isLoopback(redirect) else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["The redirect URI must come back to this Mac: http://localhost:<port>/… or http://127.0.0.1:<port>/…."],
                                                     status: 400)
        }
        let mode = query.text("response_mode") ?? "query"
        guard mode == "query" || mode == "form_post" else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["The response mode \(mode) isn't supported: use query or form_post."], status: 400)
        }
        let state = query.string("state")
        func back(_ fields: [(String, String)], outcome: String) async -> StandInHTTPServer.Response {
            let all = fields + (state.map { [("state", $0)] } ?? [])
            if mode == "form_post" { return await post(all, to: redirect, title: title, outcome: outcome) }
            return RedshiftStandInAWSFormat.redirect(RedshiftStandInAWSFormat.url(redirect, adding: all))
        }
        func refuse(_ error: String, _ description: String) async -> StandInHTTPServer.Response {
            await back([("error", error), ("error_description", description)], outcome: "The sign-in failed: " + description)
        }
        guard query.text("response_type") == "code" else {
            return await refuse("unsupported_response_type", "Only response_type=code is supported.")
        }
        let scopes = (query.text("scope") ?? "").split(separator: " ").map(String.init)
        if tenant != nil {
            let resource = scopes.filter { $0.hasPrefix("api://") }
            guard !resource.isEmpty else {
                return await refuse("invalid_scope", "The scope must ask for the Redshift app's API: \(RedshiftStandInIdentityProviders.entraScope).")
            }
            if let other = resource.first(where: { !$0.hasPrefix(RedshiftStandInIdentityProviders.entraAudience + "/") }) {
                return await refuse("invalid_resource", "The resource \(other) wasn't found in the tenant.")
            }
        }
        guard let challenge = query.text("code_challenge"), (query.text("code_challenge_method") ?? "plain") == "S256" else {
            return await refuse("invalid_request", "The client is public, so PKCE is required: a code_challenge with code_challenge_method S256.")
        }
        let person: RedshiftStandInIdentityProviders.Person
        switch signer(route, query) {
        case .refused(let reason): return await refuse("access_denied", reason)
        case .person(let signed): person = signed
        }
        let lifetime = Double(query.text("lifetime") ?? "").map { max($0, 0) } ?? RedshiftStandInIdentityProviders.tokenLifetime
        let code = RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(32))
        let issued = RedshiftStandInIdentityProviders.AuthorizationCode(person: person, clientID: clientID, redirectURI: redirect, codeChallenge: challenge,
                                                                        scopes: scopes, nonce: query.string("nonce"),
                                                                        issuer: tenant == nil ? identityProviders.oidcIssuer : identityProviders.entraIssuer(),
                                                                        tenant: tenant, expiresAt: date.addingTimeInterval(300), lifetime: lifetime)
        identityProviders.withState { $0.codes[code] = issued }
        return await back([("code", code)], outcome: "Signed in as \(person.userName).")
    }

    /// The token endpoint (`tenant` nil for the OpenID Connect provider): a code with PKCE's verifier, or a refresh
    /// token, for an access token, an ID token when the scope has `openid`, and a refresh token when it has
    /// `offline_access`.
    private func token(_ form: RedshiftStandInQueryParameters, tenant: String?, at date: Date) -> StandInHTTPServer.Response {
        let expectedClient = tenant == nil ? RedshiftStandInIdentityProviders.oidcClientID : RedshiftStandInIdentityProviders.entraClientID
        let issuer = tenant == nil ? identityProviders.oidcIssuer : identityProviders.entraIssuer()
        let clientID = form.text("client_id") ?? ""
        guard clientID == expectedClient else {
            return Self.oauthError("invalid_client", "There's no application with the client ID \(clientID).", status: 401)
        }
        let person: RedshiftStandInIdentityProviders.Person
        let scopes: [String]
        var nonce: String?
        var lifetime = RedshiftStandInIdentityProviders.tokenLifetime
        switch form.text("grant_type") ?? "" {
        case "authorization_code":
            let code = form.text("code") ?? ""
            guard let issued = identityProviders.withState({ $0.codes.removeValue(forKey: code) }), issued.clientID == clientID, issued.issuer == issuer,
                  date < issued.expiresAt else {
                return Self.oauthError("invalid_grant", "The authorization code is invalid, was used already or has expired.")
            }
            guard form.text("redirect_uri") == issued.redirectURI else {
                return Self.oauthError("invalid_grant", "The redirect_uri isn't the one the authorization request named.")
            }
            guard RedshiftStandInIdentityProviders.verifies(form.text("code_verifier"), challenge: issued.codeChallenge) else {
                return Self.oauthError("invalid_grant", "The code_verifier doesn't match the code_challenge.")
            }
            person = issued.person
            scopes = issued.scopes
            nonce = issued.nonce
            lifetime = issued.lifetime
        case "refresh_token":
            let given = form.text("refresh_token") ?? ""
            let cutoff = identityProviders.withState { $0.expiredBefore }
            guard let issued = identityProviders.withState({ $0.refreshTokens[given] }), issued.clientID == clientID, date < issued.expiresAt,
                  cutoff.map({ issued.issuedAt >= $0 }) ?? true else {
                return Self.oauthError("invalid_grant", "The refresh token is invalid or has expired.")
            }
            person = issued.person
            scopes = issued.scopes
        case let grant:
            return Self.oauthError("unsupported_grant_type", "The grant type \(grant) isn't supported.")
        }
        var reply: [String: Any] = ["token_type": "Bearer", "expires_in": Int(lifetime)]
        let issuedAt = Int(date.timeIntervalSince1970)
        if tenant != nil {
            reply["access_token"] = identityProviders.signedToken(identityProviders.entraClaims(for: person, audience: RedshiftStandInIdentityProviders.entraAudience,
                                                                                                tenant: RedshiftStandInIdentityProviders.tenantID,
                                                                                                scopes: ["jdbc_login"], lifetime: lifetime, at: date),
                                                                  idClaim: "uti", at: date)
            reply["ext_expires_in"] = Int(lifetime)
            reply["scope"] = scopes.filter { $0.hasPrefix("api://") }.joined(separator: " ")
            if scopes.contains("openid") {
                var claims: [String: Any] = ["iss": identityProviders.entraIssuer(), "aud": clientID, "iat": issuedAt, "nbf": issuedAt,
                                             "exp": issuedAt + Int(lifetime), "sub": person.objectID, "oid": person.objectID,
                                             "tid": RedshiftStandInIdentityProviders.tenantID, "name": person.displayName,
                                             "preferred_username": person.userName, "email": person.userName, "ver": "2.0"]
                if let nonce { claims["nonce"] = nonce }
                reply["id_token"] = identityProviders.signedToken(claims, idClaim: "uti", at: date)
            }
        } else {
            reply["access_token"] = "oat" + RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(32))
            reply["scope"] = scopes.joined(separator: " ")
            if scopes.contains("openid") {
                reply["id_token"] = identityProviders.oidcIDToken(for: person, clientID: clientID, nonce: nonce, lifetime: lifetime, at: date)
            }
        }
        if scopes.contains("offline_access") {
            let refreshToken = "ort" + RedshiftStandInJWT.base64URL(RedshiftStandInDigest.randomBytes(32))
            let issued = RedshiftStandInIdentityProviders.IssuedToken(person: person, clientID: clientID, scopes: scopes, issuedAt: date,
                                                                      expiresAt: date.addingTimeInterval(14 * 86_400))
            identityProviders.withState { $0.refreshTokens[refreshToken] = issued }
            reply["refresh_token"] = refreshToken
        }
        return Self.json(reply)
    }

    // MARK: Hooks for tests

    /// `/standin/…`: change who signs in, refuse the next sign-in, expire everything, or mint a token to paste.
    private func hook(_ name: String, _ query: RedshiftStandInQueryParameters, at date: Date) -> StandInHTTPServer.Response {
        switch name {
        case "sign-in-as":
            guard let named = query.text("user"), let person = RedshiftStandInIdentityProviders.person(matching: named) else {
                return Self.text("There's no test user named \(query.text("user") ?? "").", status: 404)
            }
            identityProviders.signInByDefault(as: person)
            return Self.text("Sign-ins that don't name anyone sign in \(person.userName).")
        case "refuse-next":
            identityProviders.refuseNextSignIn()
            return Self.text("The next sign-in is refused.")
        case "expire":
            expireEverything(date)
            return Self.text("Every token, code, assertion and role session issued so far has expired.")
        case "token":
            let named = query.text("user") ?? identityProviders.withState { $0.defaultPerson.userName }
            guard let person = RedshiftStandInIdentityProviders.person(matching: named) else {
                return Self.text("There's no test user named \(named).", status: 404)
            }
            let lifetime = Double(query.text("lifetime") ?? "") ?? RedshiftStandInIdentityProviders.tokenLifetime
            switch query.text("kind") ?? "entra" {
            case "entra": return Self.text(identityProviders.entraAccessToken(for: person, lifetime: lifetime, at: date))
            case "oidc": return Self.text(identityProviders.oidcIDToken(for: person, lifetime: lifetime, at: date))
            case "idc": return Self.text(identityProviders.identityCenterAccessToken(for: person, lifetime: lifetime, at: date))
            case let kind: return Self.text("There's no token kind \(kind): use entra, oidc or idc.", status: 400)
            }
        default:
            return Self.text("There's no hook named \(name).", status: 404)
        }
    }

    // MARK: Pages

    /// The front page: what the providers are and how to use them.
    private func index() -> StandInHTTPServer.Response {
        let base = identityProviders.baseURL
        let people = RedshiftStandInIdentityProviders.people.map { "\($0.userName) (database user \($0.databaseUser))" }.joined(separator: ", ")
        return RedshiftStandInAWSFormat.htmlPage("The local Redshift stand-in's test identity providers", [
            "They sign in made-up people at once, with no password: \(people). Add /as/<user>/ before a path to choose one, or /deny/ to refuse.",
            "SAML for the AWS app: \(base)/saml/start?port=7890 posts an unsigned response to http://127.0.0.1:7890/redshift/.",
            "OpenID Connect: the issuer is \(base), and the client \(RedshiftStandInIdentityProviders.oidcClientID).",
            "Entra-like tenant: authority \(base), tenant \(RedshiftStandInIdentityProviders.tenantID), client \(RedshiftStandInIdentityProviders.entraClientID), "
                + "scope \(RedshiftStandInIdentityProviders.entraScope).",
            "Hooks: /standin/sign-in-as?user=, /standin/refuse-next, /standin/expire and /standin/token?kind=entra|oidc|idc.",
        ])
    }

    /// Posts `fields` to `address` from here, as the browser would; localhost is read as 127.0.0.1, where PuggleDB
    /// listens. When nothing answers there, the page posts them from the browser instead.
    private func post(_ fields: [(String, String)], to address: String, title: String, outcome: String) async -> StandInHTTPServer.Response {
        guard var components = URLComponents(string: address), RedshiftStandInIdentityCenterAPI.isLoopback(address) else {
            return RedshiftStandInAWSFormat.htmlPage(title, ["\(address) isn't on this Mac, so the test identity provider won't send a sign-in there."],
                                                     status: 400)
        }
        if components.host == "localhost" { components.host = "127.0.0.1" }
        guard let url = components.url else { return RedshiftStandInAWSFormat.htmlPage(title, ["\(address) isn't an address."], status: 400) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = RedshiftStandInAWSFormat.form(fields)
        let status: Int
        do {
            let (_, response) = try await poster.data(for: request)
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            return Self.postingPage(fields, to: url.absoluteString, title: title,
                                    note: outcome + " PuggleDB didn't answer at \(url.absoluteString) from here, so this page sends it from the browser.")
        }
        guard (200..<300).contains(status) else {
            return RedshiftStandInAWSFormat.htmlPage(title, [outcome, "PuggleDB's sign-in at \(url.absoluteString) answered HTTP \(status): it may have ended already. Sign in again from PuggleDB."],
                                                     status: 502)
        }
        return RedshiftStandInAWSFormat.htmlPage(title, [outcome, "PuggleDB has the answer. You can close this tab."])
    }

    /// A page whose form posts `fields` to `address` from the browser as soon as it loads (a button does without
    /// scripts).
    static func postingPage(_ fields: [(String, String)], to address: String, title: String, note: String) -> StandInHTTPServer.Response {
        let inputs = fields.map { "<input type=\"hidden\" name=\"\(StandInXML.escape($0.0))\" value=\"\(StandInXML.escape($0.1))\">" }.joined()
        let body = "<p>\(StandInXML.escape(note))</p><form method=\"post\" action=\"\(StandInXML.escape(address))\">\(inputs)"
            + "<button type=\"submit\">Continue to PuggleDB</button></form><script>document.forms[0].submit()</script>"
        return RedshiftStandInAWSFormat.html(title, body: body)
    }

    /// A JSON reply, never cached.
    static func json(_ object: [String: Any], status: Int = 200) -> StandInHTTPServer.Response {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return StandInHTTPServer.Response(status: status, headers: [("Content-Type", "application/json; charset=utf-8"), ("Cache-Control", "no-store")],
                                          body: body)
    }

    /// OAuth's error reply: `{"error": …, "error_description": …}`.
    static func oauthError(_ error: String, _ description: String, status: Int = 400) -> StandInHTTPServer.Response {
        json(["error": error, "error_description": description], status: status)
    }

    /// A plain-text reply.
    static func text(_ text: String, status: Int = 200) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: status, headers: [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store")],
                                   body: Data(text.utf8))
    }
}
