import Foundation

// MARK: The public side

/// Microsoft Entra ID access tokens for SQL Server and Azure SQL Database connections, kept in memory for this run of
/// PuggleDB and never written anywhere: the ones PuggleDB gets when someone signs in (reused until they’re about to
/// expire, then renewed with their refresh token), and the ones people paste.
public enum SQLServerEntraTokens {
    /// Keeps a pasted access token for a connection until PuggleDB quits; nil or an empty token forgets it. Connections
    /// that sign in with `.entraAccessToken` send it.
    public static func setPastedToken(_ token: String?, for connection: SQLServerProfile.ID) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        pasted.withLock { tokens in
            if trimmed.isEmpty { tokens[connection] = nil } else { tokens[connection] = OIDCToken(trimmed) }
        }
    }

    /// Whether a connection has a pasted token this run.
    public static func hasPastedToken(for connection: SQLServerProfile.ID) -> Bool {
        pasted.value[connection] != nil
    }

    /// Forgets a connection’s tokens, pasted ones too, so its next Microsoft Entra ID sign-in starts afresh.
    public static func forget(_ connection: SQLServerProfile.ID) {
        pasted.withLock { _ = $0.removeValue(forKey: connection) }
        TDSEntraTokenCache.shared.forget(connection)
    }

    /// Forgets every token.
    public static func forgetAll() {
        pasted.withLock { $0 = [:] }
        TDSEntraTokenCache.shared.forgetAll()
    }

    static func pastedToken(for connection: SQLServerProfile.ID) -> OIDCToken? {
        pasted.value[connection]
    }

    private static let pasted = LockedValue<[SQLServerProfile.ID: OIDCToken]>([:])

    /// What PuggleDB says when it has no application (client) ID for the browser and device code sign-ins.
    static let notSetUpMessage = "Signing in with Microsoft Entra ID in the browser or with a code needs PuggleDB’s application (client) ID, and this copy of PuggleDB doesn’t have one. Whoever built it sets it with the PUGGLEDB_ENTRA_CLIENT_ID build setting or environment variable. A service principal or an access token signs in without it."
}

// MARK: FEDAUTH on the wire

/// Microsoft Entra ID in TDS: LOGIN7’s FEDAUTH feature, the server’s FEDAUTHINFO, and the token message.
enum TDSFedAuth {
    /// FEDAUTH’s libraries: an access token in LOGIN7, or the server naming its authority first.
    static let securityTokenLibrary: UInt8 = 0x01
    static let msalLibrary: UInt8 = 0x02
    /// The workflow byte for the MSAL library: one for every sign-in PuggleDB runs itself, as other clients send.
    static let interactiveWorkflow: UInt8 = 0x03

    /// Where the server’s accounts sign in, and the resource its tokens are for, from FEDAUTHINFO.
    struct Info: Hashable, Sendable {
        /// The authority: `https://login.microsoftonline.com/<tenant>`, as the server wrote it.
        var stsURL: String
        /// The resource: `https://database.windows.net/` in Azure’s public cloud.
        var spn: String
    }

    /// FEDAUTH with an access token (the UTF-16 of the JWT); `echo` repeats the server’s PRELOGIN FEDAUTHREQUIRED.
    static func tokenFeature(_ token: String, echo: Bool) -> (id: UInt8, data: [UInt8]) {
        let bytes = TDSWireText.utf16Bytes(token)
        var data: [UInt8] = [securityTokenLibrary << 1 | (echo ? 1 : 0)]
        data += (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8 * $0)) }
        data += bytes
        return (TDSLogin.Feature.fedAuth.rawValue, data)
    }

    /// FEDAUTH asking the server for its authority and resource (FEDAUTHINFO) before the token.
    static func workflowFeature(echo: Bool) -> (id: UInt8, data: [UInt8]) {
        (TDSLogin.Feature.fedAuth.rawValue, [msalLibrary << 1 | (echo ? 1 : 0), interactiveWorkflow])
    }

    /// Reads FEDAUTHINFO’s body (from CountOfInfoIDs on): STSURL and SPN, each Unicode text at an offset counted from
    /// the body’s start. Throws for offsets outside it or a missing STSURL.
    static func info(_ body: [UInt8]) throws(TDSProtocolError) -> Info {
        var reader = TDSByteReader(body)
        let count = Int(try reader.uint32())
        guard count <= 16 else { throw TDSProtocolError("a FEDAUTHINFO token with \(count) entries") }
        var stsURL: String?
        var spn: String?
        for _ in 0..<count {
            let id = try reader.uint8()
            let length = Int(try reader.uint32())
            let offset = Int(try reader.uint32())
            guard offset + length <= body.count, length % 2 == 0 else { throw TDSProtocolError("a FEDAUTHINFO entry outside the token") }
            let text = TDSWireText.utf16(body[offset..<offset + length])
            switch id {
            case 0x01: stsURL = text
            case 0x02: spn = text
            default: break
            }
        }
        guard let stsURL, !stsURL.isEmpty else { throw TDSProtocolError("a FEDAUTHINFO token without the authority") }
        return Info(stsURL: stsURL, spn: spn.flatMap { $0.isEmpty ? nil : $0 } ?? "https://database.windows.net/")
    }

    /// The Federated Authentication Token message’s payload: its length, the token’s length and the token’s UTF-16.
    static func tokenMessage(_ token: String) -> [UInt8] {
        let bytes = TDSWireText.utf16Bytes(token)
        var writer = TDSWriter(capacity: bytes.count + 8)
        writer.uint32(UInt32(bytes.count + 4))
        writer.uint32(UInt32(bytes.count))
        writer.raw(bytes)
        return writer.bytes
    }
}

/// The authorities and resources servers named, per server, for this run, so only a server’s first Microsoft Entra ID
/// connection asks it (a short sign-in that stops at FEDAUTHINFO).
enum TDSFedAuthInfoCache {
    private static let infos = LockedValue<[String: TDSFedAuth.Info]>([:])

    static func info(for place: String) -> TDSFedAuth.Info? { infos.value[place.lowercased()] }

    static func remember(_ info: TDSFedAuth.Info, for place: String) {
        infos.withLock { $0[place.lowercased()] = info }
    }
}

// MARK: Signing in

/// Microsoft Entra ID’s sign-in for one connection: the access token its LOGIN7 carries, from the person’s pasted
/// token, or from Microsoft Entra ID through the browser (authorization code with PKCE), a device code or a service
/// principal’s secret. Tokens are kept in memory for the app’s run (`TDSEntraTokenCache`).
///
/// It only ever talks to Microsoft Entra ID’s own sign-in hosts: a server naming any other authority is refused,
/// so a server can’t send a secret or a sign-in elsewhere.
struct TDSEntraSignIn: Sendable {
    enum Flow: Hashable, Sendable {
        case interactive(loginHint: String?)
        case deviceCode
        case servicePrincipal(clientID: String, tenantID: String, secret: String)
        case accessToken
    }

    let flow: Flow
    let connection: SQLServerProfile.ID
    let hooks: SQLServerSignInHooks
    var http: any TDSEntraHTTP = TDSEntraURLSession()
    /// Hosts the authority may be on; tests add their own.
    var authorityHosts = TDSEntraSignIn.microsoftAuthorityHosts
    /// How long the browser sign-in may take.
    var browserTimeout = Duration.seconds(300)
    var cache = TDSEntraTokenCache.shared

    /// Microsoft Entra ID’s sign-in hosts, in Azure’s public, government and China clouds.
    static let microsoftAuthorityHosts: Set<String> = [
        "login.microsoftonline.com", "login.windows.net", "login.microsoft.com", "sts.windows.net", "login.microsoftonline.us",
        "login.usgovcloudapi.net", "login.chinacloudapi.cn", "login.partner.microsoftonline.cn", "login.microsoftonline.de",
    ]

    /// Whether signing in needs the server’s FEDAUTHINFO first: everything but a pasted token does.
    var needsServerInfo: Bool { flow != .accessToken }

    /// What the sign-in is called in steps and sentences.
    var description: String {
        switch flow {
        case .interactive: "Microsoft Entra ID in the browser"
        case .deviceCode: "Microsoft Entra ID with a device code"
        case .servicePrincipal: "Microsoft Entra ID as a service principal"
        case .accessToken: "a Microsoft Entra ID access token"
        }
    }

    /// Settings that can’t work, found before anything is sent; nil when they’re fine.
    func problem() -> String? {
        switch flow {
        case .interactive, .deviceCode:
            let clientID = hooks.entraClientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return clientID.isEmpty ? SQLServerEntraTokens.notSetUpMessage : nil
        case .servicePrincipal(let clientID, _, let secret):
            if clientID.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the service principal’s application (client) ID." }
            if secret.isEmpty { return "Enter the service principal’s client secret." }
            return nil
        case .accessToken:
            return SQLServerEntraTokens.pastedToken(for: connection) == nil
                ? "Paste a Microsoft Entra ID access token for this connection first. Access tokens aren’t saved, so one is needed each time PuggleDB starts."
                : nil
        }
    }

    /// The access token for a server; `info` is its FEDAUTHINFO (nil only for a pasted token). Reuses the run’s token
    /// while it has more than five minutes left, renews it with its refresh token, and otherwise signs in.
    func token(for info: TDSFedAuth.Info?, place: String) async throws -> String {
        if flow == .accessToken {
            guard let token = SQLServerEntraTokens.pastedToken(for: connection) else {
                throw DatabaseError.configuration(message: problem() ?? "Paste a Microsoft Entra ID access token for this connection first.")
            }
            return token.value
        }
        if let problem = problem() { throw DatabaseError.configuration(message: problem) }
        guard let info else { throw DatabaseError.connection(message: "\(place) didn’t say where its Microsoft Entra ID accounts sign in.") }
        let authority = try authority(from: info, place: place)
        let scope = Self.scope(for: info.spn)
        let key = TDSEntraTokenCache.Key(connection: connection, flow: flowKey, authority: authority.absoluteString.lowercased(), scope: scope)
        let flow = flow
        return try await cache.token(for: key) { refreshToken in
            try await acquire(flow, authority: authority, scope: scope, refreshToken: refreshToken)
        }.value
    }

    /// Tells the run’s cache a token was refused, so the next sign-in gets a new one.
    func refused(_ token: String) async {
        guard flow != .accessToken else { return }
        cache.invalidate(token)
    }

    private var flowKey: String {
        switch flow {
        case .interactive(let hint): "interactive:" + (hint ?? "").lowercased()
        case .deviceCode: "deviceCode"
        case .servicePrincipal(let clientID, let tenantID, _): "servicePrincipal:" + clientID.lowercased() + "@" + tenantID.lowercased()
        case .accessToken: "accessToken"
        }
    }

    /// The scope for a resource: its `.default` scope, written as SQL Server’s other clients write it (the resource and
    /// `/.default`, so `https://database.windows.net//.default`).
    static func scope(for resource: String) -> String {
        resource.hasSuffix("/.default") ? resource : resource + "/.default"
    }

    /// The authority to sign in at: the server’s STSURL on one of Microsoft Entra ID’s hosts, with its tenant (the
    /// first path segment) or the service principal’s.
    func authority(from info: TDSFedAuth.Info, place: String) throws -> URL {
        guard let url = URL(string: info.stsURL), url.scheme?.lowercased() == "https", var host = url.host?.lowercased() else {
            throw DatabaseError.connection(message: "\(place) named \(info.stsURL) as its sign-in address, which isn’t Microsoft Entra ID, so PuggleDB didn’t sign in there.")
        }
        guard authorityHosts.contains(host) else {
            throw DatabaseError.connection(message: "\(place) asked PuggleDB to sign in at \(host), which isn’t Microsoft Entra ID, so PuggleDB didn’t.")
        }
        if host == "login.windows.net" || host == "sts.windows.net" { host = "login.microsoftonline.com" }
        var tenant = url.pathComponents.first { $0 != "/" } ?? "organizations"
        if case .servicePrincipal(_, let tenantID, _) = flow, !tenantID.trimmingCharacters(in: .whitespaces).isEmpty {
            tenant = tenantID.trimmingCharacters(in: .whitespaces)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = url.port
        components.path = "/" + tenant
        guard let authority = components.url else {
            throw DatabaseError.connection(message: "\(place) named a sign-in address PuggleDB couldn’t read (\(info.stsURL)).")
        }
        return authority
    }

    // MARK: Flows

    private func acquire(_ flow: Flow, authority: URL, scope: String, refreshToken: OIDCToken?) async throws -> TDSEntraTokens {
        switch flow {
        case .interactive(let loginHint):
            let clientID = hooks.entraClientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let refreshToken, let tokens = try await refresh(refreshToken, clientID: clientID, authority: authority, scope: scope) { return tokens }
            return try await browserSignIn(clientID: clientID, authority: authority, scope: scope, loginHint: loginHint)
        case .deviceCode:
            let clientID = hooks.entraClientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let refreshToken, let tokens = try await refresh(refreshToken, clientID: clientID, authority: authority, scope: scope) { return tokens }
            return try await deviceCodeSignIn(clientID: clientID, authority: authority, scope: scope)
        case .servicePrincipal(let clientID, _, let secret):
            return try await requestTokens(authority: authority, form: [
                ("grant_type", "client_credentials"), ("client_id", clientID.trimmingCharacters(in: .whitespaces)), ("client_secret", secret),
                ("scope", scope),
            ])
        case .accessToken:
            throw DatabaseError.configuration(message: "A pasted access token can’t be renewed. Paste a new one.")
        }
    }

    /// The authorization code flow with PKCE: a listener on 127.0.0.1, the sign-in page in the browser (after the app
    /// asks), and the code exchanged for tokens.
    private func browserSignIn(clientID: String, authority: URL, scope: String, loginHint: String?) async throws -> TDSEntraTokens {
        let verifier = OIDCBrowserFlow.randomURLSafeString()
        let state = OIDCBrowserFlow.randomURLSafeString()
        let listener = OIDCRedirectListener(port: 0, state: state, path: "/")
        defer { listener.stop() }
        let port: UInt16
        do {
            port = try await listener.start()
        } catch let error as OIDCFlowError {
            throw Self.sentence(for: error)
        }
        let redirectURI = "http://localhost:\(port)"
        var parameters = [
            ("client_id", clientID), ("response_type", "code"), ("redirect_uri", redirectURI), ("response_mode", "query"),
            ("scope", scope + " offline_access"), ("state", state), ("code_challenge", OIDCBrowserFlow.challenge(for: verifier)),
            ("code_challenge_method", "S256"),
        ]
        if let loginHint, !loginHint.trimmingCharacters(in: .whitespaces).isEmpty {
            parameters.append(("login_hint", loginHint.trimmingCharacters(in: .whitespaces)))
        } else {
            parameters.append(("prompt", "select_account"))
        }
        guard var components = URLComponents(url: authority.appendingPathComponent("oauth2/v2.0/authorize"), resolvingAgainstBaseURL: false) else {
            throw DatabaseError.configuration(message: "PuggleDB couldn’t make Microsoft Entra ID’s sign-in address.")
        }
        components.percentEncodedQuery = OIDCBrowserFlow.formEncoded(parameters)
        guard let url = components.url else { throw DatabaseError.configuration(message: "PuggleDB couldn’t make Microsoft Entra ID’s sign-in address.") }
        guard await hooks.openBrowser(url) else { throw DatabaseError.configuration(message: "Signing in with Microsoft Entra ID was cancelled.") }
        let redirect: OIDCRedirectListener.Redirect
        do {
            redirect = try await listener.redirect(timeout: browserTimeout)
        } catch let error as OIDCFlowError {
            throw Self.sentence(for: error)
        }
        if let error = redirect.error {
            if error == "access_denied" { throw DatabaseError.configuration(message: "Signing in with Microsoft Entra ID was cancelled.") }
            throw DatabaseError.configuration(message: "Microsoft Entra ID didn’t sign you in: \(Self.reason(error, redirect.errorDescription)).")
        }
        guard let code = redirect.code, !code.isEmpty else {
            throw DatabaseError.connection(message: "Microsoft Entra ID sent the browser back without a sign-in code. Try again.")
        }
        return try await requestTokens(authority: authority, form: [
            ("grant_type", "authorization_code"), ("client_id", clientID), ("code", code), ("redirect_uri", redirectURI),
            ("code_verifier", verifier), ("scope", scope + " offline_access"),
        ])
    }

    /// The device code flow (RFC 8628): a code the app shows, then polling until someone signs in with it elsewhere.
    private func deviceCodeSignIn(clientID: String, authority: URL, scope: String) async throws -> TDSEntraTokens {
        let start = try await post(authority.appendingPathComponent("oauth2/v2.0/devicecode"), form: [
            ("client_id", clientID), ("scope", scope + " offline_access"),
        ])
        guard start.status == 200 else { throw Self.refusal(start.json, status: start.status) }
        guard let json = start.json, let deviceCode = json["device_code"] as? String, let userCode = json["user_code"] as? String,
              let address = (json["verification_uri"] as? String).flatMap(URL.init(string:)) else {
            throw DatabaseError.connection(message: "Microsoft Entra ID’s answer for a device code couldn’t be read.")
        }
        let message = json["message"] as? String ?? "To sign in, open \(address.absoluteString) and enter the code \(userCode)."
        var interval = max((json["interval"] as? NSNumber)?.doubleValue ?? 5, 1)
        let lifetime = max((json["expires_in"] as? NSNumber)?.doubleValue ?? 900, 30)
        await hooks.showDeviceCode(message, address, userCode)
        let deadline = ContinuousClock.now + .seconds(lifetime)
        while true {
            try await Task.sleep(for: .seconds(interval))
            guard ContinuousClock.now < deadline else {
                throw DatabaseError.configuration(message: "The device code expired before anyone signed in with it. Connect again for a new code.")
            }
            let answer = try await post(authority.appendingPathComponent("oauth2/v2.0/token"), form: [
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"), ("client_id", clientID), ("device_code", deviceCode),
            ])
            if answer.status == 200 { return try Self.tokens(answer.json) }
            switch answer.json?["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "authorization_declined", "access_denied":
                throw DatabaseError.configuration(message: "Signing in with Microsoft Entra ID was declined on the other device.")
            case "expired_token", "code_expired":
                throw DatabaseError.configuration(message: "The device code expired before anyone signed in with it. Connect again for a new code.")
            default:
                throw Self.refusal(answer.json, status: answer.status)
            }
        }
    }

    /// New tokens from a refresh token, or nil when Microsoft Entra ID no longer takes it (the person signs in again).
    private func refresh(_ refreshToken: OIDCToken, clientID: String, authority: URL, scope: String) async throws -> TDSEntraTokens? {
        let answer = try await post(authority.appendingPathComponent("oauth2/v2.0/token"), form: [
            ("grant_type", "refresh_token"), ("client_id", clientID), ("refresh_token", refreshToken.value), ("scope", scope + " offline_access"),
        ])
        guard answer.status == 200 else { return nil }
        var tokens = try Self.tokens(answer.json)
        if tokens.refreshToken == nil { tokens.refreshToken = refreshToken }
        return tokens
    }

    private func requestTokens(authority: URL, form: [(String, String)]) async throws -> TDSEntraTokens {
        let answer = try await post(authority.appendingPathComponent("oauth2/v2.0/token"), form: form)
        guard answer.status == 200 else { throw Self.refusal(answer.json, status: answer.status) }
        return try Self.tokens(answer.json)
    }

    private func post(_ url: URL, form: [(String, String)]) async throws -> (status: Int, json: [String: Any]?) {
        let (status, body) = try await http.post(url, form: form)
        return (status, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
    }

    // MARK: Answers

    private static func tokens(_ json: [String: Any]?) throws -> TDSEntraTokens {
        guard let json, let access = json["access_token"] as? String, !access.isEmpty else {
            throw DatabaseError.connection(message: "Microsoft Entra ID’s answer had no access token.")
        }
        let lifetime = (json["expires_in"] as? NSNumber)?.doubleValue ?? Double(json["expires_in"] as? String ?? "") ?? 3_600
        let refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : OIDCToken($0) }
        return TDSEntraTokens(accessToken: OIDCToken(access), refreshToken: refresh, expiresAt: Date().addingTimeInterval(lifetime))
    }

    private static func refusal(_ json: [String: Any]?, status: Int) -> DatabaseError {
        let error = json?["error"] as? String ?? "HTTP status \(status)"
        let description = json?["error_description"] as? String
        if error == "invalid_client" {
            return .configuration(message: "Microsoft Entra ID refused the service principal: its client ID or secret is wrong, or the secret has expired (\(reason(error, description))).")
        }
        return .configuration(message: "Microsoft Entra ID refused to give PuggleDB a token: \(reason(error, description)).")
    }

    /// Microsoft Entra ID’s description, else its error code, cut short and without its trace and correlation IDs.
    static func reason(_ error: String, _ description: String?) -> String {
        var text = description.flatMap { $0.isEmpty ? nil : $0 } ?? error
        if let trace = text.range(of: "Trace ID:") { text = String(text[..<trace.lowerBound]) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
    }

    private static func sentence(for error: OIDCFlowError) -> DatabaseError {
        switch error {
        case .timedOut(let limit):
            .connection(message: "The Microsoft Entra ID sign-in didn’t finish within \(limit.wholeMinutesText). Connect again, and finish signing in in the browser.")
        case .listenerFailed(let reason):
            .connection(message: "PuggleDB couldn’t wait for the browser to finish signing in: \(reason).")
        default:
            error.databaseError
        }
    }
}

/// What Microsoft Entra ID gives: an access token, when it expires, and a refresh token for the browser and device code
/// sign-ins.
struct TDSEntraTokens: Hashable, Sendable {
    var accessToken: OIDCToken
    var refreshToken: OIDCToken?
    var expiresAt: Date
}

/// Posts forms to Microsoft Entra ID’s endpoints; tests answer for it.
protocol TDSEntraHTTP: Sendable {
    /// The status and body of a form posted to `url`. Throws `DatabaseError` when the address can’t be reached.
    func post(_ url: URL, form: [(String, String)]) async throws -> (status: Int, body: Data)
}

/// HTTPS through an ephemeral session that keeps no cookies or cache and follows no redirects, so tokens and secrets
/// never reach the disk or another host.
struct TDSEntraURLSession: TDSEntraHTTP {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    func post(_ url: URL, form: [(String, String)]) async throws -> (status: Int, body: Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(OIDCBrowserFlow.formEncoded(form).utf8)
        do {
            let (data, response) = try await Self.session.data(for: request, delegate: TDSEntraNoRedirects())
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DatabaseError.connection(message: "Couldn’t reach Microsoft Entra ID at \(url.host ?? "its sign-in address"): \(error.localizedDescription)")
        }
    }
}

/// Refuses redirects, so a form is never sent on to an address Microsoft Entra ID didn’t publish.
private final class TDSEntraNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

/// The run’s Microsoft Entra ID tokens, per connection, flow, authority and scope. One sign-in runs at a time for each
/// of those, so a pool opening several connections at once signs the person in once.
final class TDSEntraTokenCache: Sendable {
    static let shared = TDSEntraTokenCache()

    struct Key: Hashable, Sendable {
        var connection: SQLServerProfile.ID
        var flow: String
        var authority: String
        var scope: String
    }

    /// A token is renewed when it has less than this left.
    static let renewalMargin: TimeInterval = 300

    private struct State: Sendable {
        var tokens: [Key: TDSEntraTokens] = [:]
        var signingIn: [Key: Task<TDSEntraTokens, any Error>] = [:]
    }

    private let state = LockedValue(State())

    init() {}

    /// The access token for `key`: the cached one while it has time left, else what `acquire` gets (handed the cached
    /// refresh token, if any). A sign-in already running for the key is waited for instead of starting another.
    func token(for key: Key, acquire: @escaping @Sendable (OIDCToken?) async throws -> TDSEntraTokens) async throws -> OIDCToken {
        let (cached, task, started) = state.withLock { state -> (OIDCToken?, Task<TDSEntraTokens, any Error>?, Bool) in
            if let cached = state.tokens[key], cached.expiresAt.timeIntervalSinceNow > Self.renewalMargin { return (cached.accessToken, nil, false) }
            if let running = state.signingIn[key] { return (nil, running, false) }
            let refreshToken = state.tokens[key]?.refreshToken
            let task = Task { try await acquire(refreshToken) }
            state.signingIn[key] = task
            return (nil, task, true)
        }
        if let cached { return cached }
        guard let task else { throw CancellationError() }
        do {
            let fresh = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                // The caller that started the sign-in stops it.
                if started { task.cancel() }
            }
            state.withLock { state in
                state.tokens[key] = fresh
                if state.signingIn[key] == task { state.signingIn[key] = nil }
            }
            return fresh.accessToken
        } catch {
            state.withLock { state in
                if state.signingIn[key] == task { state.signingIn[key] = nil }
            }
            throw error
        }
    }

    /// Forgets an access token a server refused; its refresh token stays for the next sign-in.
    func invalidate(_ token: String) {
        state.withLock { state in
            for (key, value) in state.tokens where value.accessToken.value == token {
                state.tokens[key]?.expiresAt = .distantPast
            }
        }
    }

    func forget(_ connection: SQLServerProfile.ID) {
        state.withLock { $0.tokens = $0.tokens.filter { $0.key.connection != connection } }
    }

    func forgetAll() {
        state.withLock { $0.tokens = [:] }
    }
}
