#if DEBUG
import AppKit
import CryptoKit
import Network
import os
import PuggleDBKit

/// Snowflake's sign-ins that need the person, end to end through the app's own prompts (`SnowflakeSignInPrompts`) and
/// the real connector, against a made-up account on this Mac whose replies are scripted (`SnowflakeSelfTestAccount`):
/// MFA with a passcode (a wrong one asked for again with Snowflake's reason) and with a push (the sheet that waits for
/// the phone, and a denied push said in a sentence), single sign-on in the browser and OAuth with PKCE (the self-test
/// plays the browser, coming back to PuggleDB's listener), Cancel while the browser is waited for, and Test
/// Connection's advice when nothing takes connections at the account's address. Check names start "snowflake sign-in".
extension SelfTest {
    static func checkSnowflakeSignIns(app: AppModel) async {
        guard let account = await SnowflakeSelfTestAccount.start() else {
            check("snowflake sign-in: the made-up account starts on this Mac", false)
            return
        }
        SnowflakeSignInPrompter.selfTestOpened = []
        SnowflakeSignInPrompter.selfTestKept = []
        defer {
            account.stop()
            SnowflakeSignInPrompter.selfTestPasscode = nil
            SnowflakeSignInPrompter.selfTestProblems = []
            SnowflakeSignInPrompter.selfTestWaits = []
            SnowflakeSignInPrompter.selfTestOpened = nil
            SnowflakeSignInPrompter.selfTestKept = nil
        }
        await checkSnowflakeMFASignIns(account)
        await checkSnowflakeBrowserSignIn(account)
        await checkSnowflakeOAuthSignIn(account)
        await checkSnowflakeSignInCancel(account)
        await checkSnowflakeTestAdvice(app: app)
    }

    // MARK: MFA

    private static func checkSnowflakeMFASignIns(_ account: SnowflakeSelfTestAccount) async {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        account.on(SnowflakeSelfTestAccount.loginPath) { request in
            let data = request.loginData
            guard data["AUTHENTICATOR"] as? String == "USERNAME_PASSWORD_MFA", data["PASSWORD"] as? String == "Biscuit-s3cret" else {
                return SnowflakeSelfTestAccount.failure("390100", "Incorrect username or password was specified.")
            }
            switch data["EXT_AUTHN_DUO_METHOD"] as? String {
            case "passcode":
                // The first passcode is refused, as a mistyped one would be.
                let attempt = attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                return attempt == 1 ? SnowflakeSelfTestAccount.failure("390127", "Incorrect passcode was specified.")
                    : data["PASSCODE"] as? String == "246810" ? SnowflakeSelfTestAccount.login() : SnowflakeSelfTestAccount.failure("390127", "Incorrect passcode.")
            case "push":
                return data["LOGIN_NAME"] as? String == "JANE" ? SnowflakeSelfTestAccount.login()
                    : SnowflakeSelfTestAccount.failure("390120", "MFA authentication failed: the request was denied.")
            default:
                return SnowflakeSelfTestAccount.failure("390100", "Incorrect username or password was specified.")
            }
        }
        let secrets = ConnectionSecrets(password: "Biscuit-s3cret")
        SnowflakeSignInPrompter.selfTestPasscode = "246810"
        SnowflakeSignInPrompter.selfTestProblems = []
        let passcode = await signIn(account.profile(.passwordWithMFA(.passcode)), secrets: secrets)
        check("snowflake sign-in: MFA asks for the passcode, asks again with Snowflake’s reason when it’s wrong, and signs in",
              passcode.error == nil && SnowflakeSignInPrompter.selfTestProblems == [nil, "Snowflake refused the passcode: it’s wrong or it expired."]
                  && account.requests(to: SnowflakeSelfTestAccount.loginPath).count == 2,
              "\(passcode.error.map(OpenConnection.message) ?? "signed in") \(SnowflakeSignInPrompter.selfTestProblems)")

        SnowflakeSignInPrompter.selfTestWaits = []
        let push = await signIn(account.profile(.passwordWithMFA(.push)), secrets: secrets)
        let pushWaits = SnowflakeSignInPrompter.selfTestWaits
        var denied = account.profile(.passwordWithMFA(.push))
        denied.user = "BOB"
        let refused = await signIn(denied, secrets: secrets)
        let deniedMessage = refused.error.map(OpenConnection.message) ?? "signed in"
        check("snowflake sign-in: an MFA push waits for the phone with its sheet, then signs in; a denied push is said in a sentence",
              push.error == nil && pushWaits == [.push, nil] && deniedMessage.contains("The sign-in was denied on the phone"),
              "\(push.error.map(OpenConnection.message) ?? "signed in") \(pushWaits) \(deniedMessage)")
    }

    // MARK: Browser

    private static func checkSnowflakeBrowserSignIn(_ account: SnowflakeSelfTestAccount) async {
        let base = account.baseURL
        account.on(SnowflakeSelfTestAccount.authenticatorPath) { request in
            guard let port = request.loginData["BROWSER_MODE_REDIRECT_PORT"] as? String else {
                return SnowflakeSelfTestAccount.failure("390190", "There was an error related to the SAML Identity Provider account parameter.")
            }
            return SnowflakeSelfTestAccount.success(["ssoUrl": base + "/sso?port=" + port, "proofKey": "proof-1"])
        }
        account.on(SnowflakeSelfTestAccount.loginPath) { request in
            let data = request.loginData
            return data["AUTHENTICATOR"] as? String == "EXTERNALBROWSER" && data["TOKEN"] as? String == "sso-token" && data["PROOF_KEY"] as? String == "proof-1"
                ? SnowflakeSelfTestAccount.login(extra: ["idToken": "id-1"]) : SnowflakeSelfTestAccount.failure("390100", "Incorrect username or password was specified.")
        }
        SnowflakeSignInPrompter.selfTestWaits = []
        SnowflakeSignInPrompter.selfTestKept = []
        let opened = SnowflakeSignInPrompter.selfTestOpened?.count ?? 0
        let result = await signIn(account.profile(.browserSSO)) { url in
            guard let port = item("port", of: url), let back = URL(string: "http://127.0.0.1:\(port)/?token=sso-token") else { return nil }
            return await fetch(back)
        }
        let address = SnowflakeSignInPrompter.selfTestOpened?.dropFirst(opened).first
        check("snowflake sign-in: single sign-on opens the browser where Snowflake says, comes back to PuggleDB with the token, and keeps the ID token",
              result.error == nil && address?.path == "/sso" && result.pages.first?.contains("You can close this window") == true
                  && SnowflakeSignInPrompter.selfTestWaits == [address.map { SnowflakeSignInWait.browser($0) }, nil]
                  && SnowflakeSignInPrompter.selfTestKept == ["idToken=id-1"],
              "\(result.error.map(OpenConnection.message) ?? "signed in") \(address?.absoluteString ?? "nothing opened") \(SnowflakeSignInPrompter.selfTestKept ?? [])")
    }

    // MARK: OAuth

    private static func checkSnowflakeOAuthSignIn(_ account: SnowflakeSelfTestAccount) async {
        account.on(SnowflakeSelfTestAccount.tokenPath) { request in
            let form = request.form
            return form["grant_type"] == "authorization_code" && form["code"] == "code-1"
                ? SnowflakeSelfTestAccount.json(["access_token": "access-1", "refresh_token": "refresh-1", "expires_in": 600, "token_type": "Bearer"])
                : SnowflakeSelfTestAccount.json(["error": "invalid_grant"], status: 400)
        }
        account.on(SnowflakeSelfTestAccount.loginPath) { request in
            let data = request.loginData
            return data["AUTHENTICATOR"] as? String == "OAUTH" && data["TOKEN"] as? String == "access-1"
                ? SnowflakeSelfTestAccount.login() : SnowflakeSelfTestAccount.failure("390303", "Invalid OAuth access token.")
        }
        SnowflakeSignInPrompter.selfTestKept = []
        var profile = account.profile(.oauth(SnowflakeOAuthSettings()))
        profile.role = "analyst"
        let opened = SnowflakeSignInPrompter.selfTestOpened?.count ?? 0
        let result = await signIn(profile) { url in
            guard let redirect = item("redirect_uri", of: url), let state = item("state", of: url),
                  var back = URLComponents(string: redirect) else { return nil }
            if back.path.isEmpty { back.path = "/" }
            back.queryItems = [URLQueryItem(name: "code", value: "code-1"), URLQueryItem(name: "state", value: state)]
            guard let address = back.url else { return nil }
            return await fetch(address)
        }
        let address = SnowflakeSignInPrompter.selfTestOpened?.dropFirst(opened).first
        let exchange = account.requests(to: SnowflakeSelfTestAccount.tokenPath).first?.form ?? [:]
        let challenge = Data(SHA256.hash(data: Data((exchange["code_verifier"] ?? "").utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        check("snowflake sign-in: OAuth opens the account’s authorization page with PKCE and the role’s scope, comes back with a code, and keeps the refresh token",
              result.error == nil && address?.path == "/oauth/authorize" && address.flatMap { item("scope", of: $0) } == "session:role:ANALYST refresh_token"
                  && address.flatMap { item("client_id", of: $0) } == "LOCAL_APPLICATION" && address.flatMap { item("code_challenge", of: $0) } == challenge
                  && result.pages.first?.contains("You can close this window") == true && SnowflakeSignInPrompter.selfTestKept == ["oauthRefreshToken=refresh-1"],
              "\(result.error.map(OpenConnection.message) ?? "signed in") \(address?.absoluteString ?? "nothing opened") \(SnowflakeSignInPrompter.selfTestKept ?? [])")
    }

    // MARK: Cancel

    /// Cancel on the sheet that waits for the browser stops the sign-in (here, a test of the connection's settings).
    private static func checkSnowflakeSignInCancel(_ account: SnowflakeSelfTestAccount) async {
        let profile = account.profile(.browserSSO)
        let connector = SnowflakeConnector(interaction: SnowflakeSignInPrompts())
        SnowflakeSignInPrompter.selfTestWaits = []
        let opened = SnowflakeSignInPrompter.selfTestOpened?.count ?? 0
        let task = Task.detached { () -> (any Error)? in
            do {
                let session = try await connector.open(profile, secrets: ConnectionSecrets())
                await session.disconnect()
                return nil
            } catch {
                return error
            }
        }
        SnowflakeSignInPrompter.testCancellers[profile.id] = { task.cancel() }
        defer { SnowflakeSignInPrompter.testCancellers[profile.id] = nil }
        for _ in 0..<250 where (SnowflakeSignInPrompter.selfTestOpened?.count ?? 0) == opened {
            try? await Task.sleep(for: .milliseconds(20))
        }
        SnowflakeSignInPrompter.cancel(profile.id)
        let error = await task.value
        check("snowflake sign-in: Cancel while the browser is waited for stops the sign-in, and the waiting sheet closes",
              error is CancellationError && SnowflakeSignInPrompter.selfTestWaits.count == 2 && SnowflakeSignInPrompter.selfTestWaits.last == .some(nil),
              "\(error.map { "\($0)" } ?? "signed in") \(SnowflakeSignInPrompter.selfTestWaits)")
    }

    // MARK: Test Connection's advice

    /// Nothing at the account's address: Test Connection says it as every kind does, and what to check; not through a proxy.
    private static func checkSnowflakeTestAdvice(app: AppModel) async {
        guard let port = SnowflakeSelfTestAccount.closedPort() else {
            check("snowflake sign-in: a port on this Mac that nothing listens on is found", false)
            return
        }
        let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true,
                                                    connector: SnowflakeConnector(interaction: SnowflakeSignInPrompts()))
        editor.draft.profile.account = SnowflakeSelfTestAccount.accountName
        editor.draft.profile.host = "127.0.0.1"
        editor.draft.port = String(port)
        editor.draft.profile.usesTLS = false
        editor.draft.profile.user = "JANE"
        editor.draft.password = "Biscuit-s3cret"
        editor.test()
        for _ in 0..<500 where editor.isTesting { try? await Task.sleep(for: .milliseconds(20)) }
        let failure = editor.testFailure ?? "no failure"
        let advice = editor.testAdvice
        editor.draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.pugshop.example", port: 1080)
        let throughProxy = editor.testAdvice
        editor.close()
        check("snowflake sign-in: Test Connection to an address nothing listens on says so, and what to check, unless a proxy is in the way",
              failure == "Couldn’t reach 127.0.0.1:\(port): connection refused." && advice?.hasPrefix("Nothing takes connections there.") == true && throughProxy == nil,
              "\(failure) | \(advice ?? "no advice")")
    }

    // MARK: Helpers

    /// Signs in to `profile` with the app's prompts and signs out, while `browser` plays the person's browser with each
    /// address PuggleDB opens (giving the page it came back to); what the sign-in threw, if anything, and those pages.
    private static func signIn(_ profile: SnowflakeProfile, secrets: ConnectionSecrets = ConnectionSecrets(),
                               browser: ((URL) async -> String?)? = nil) async -> (error: (any Error)?, pages: [String]) {
        let connector = SnowflakeConnector(interaction: SnowflakeSignInPrompts())
        let finished = OSAllocatedUnfairLock(initialState: false)
        let task = Task.detached { () -> (any Error)? in
            defer { finished.withLock { $0 = true } }
            do {
                let session = try await connector.open(profile, secrets: secrets)
                await session.disconnect()
                return nil
            } catch {
                return error
            }
        }
        var pages: [String] = []
        var seen = SnowflakeSignInPrompter.selfTestOpened?.count ?? 0
        for _ in 0..<1_000 where !finished.withLock({ $0 }) {
            let opened = SnowflakeSignInPrompter.selfTestOpened ?? []
            if let browser, opened.count > seen {
                let address = opened[seen]
                seen += 1
                if let page = await browser(address) { pages.append(page) }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !finished.withLock({ $0 }) { task.cancel() }
        return (await task.value, pages)
    }

    /// A query item of an address.
    private static func item(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    /// The page an address answers with, as the browser would fetch it.
    private static func fetch(_ url: URL) async -> String? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, _) = try? await session.data(from: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A made-up Snowflake account on this Mac for the sign-in checks: plain HTTP on 127.0.0.1, as a local stand-in would
/// be, answering each path with the reply a check scripts, and keeping what it was sent.
nonisolated final class SnowflakeSelfTestAccount: Sendable {
    static let accountName = "puggle-shop"
    static let loginPath = "/session/v1/login-request"
    static let authenticatorPath = "/session/authenticator-request"
    static let tokenPath = "/oauth/token-request"

    struct Request: Sendable {
        var method: String
        var path: String
        var body: Data

        /// A sign-in's `data`.
        var loginData: [String: Any] {
            ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["data"] as? [String: Any] ?? [:]
        }

        /// A form's fields.
        var form: [String: String] {
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
            return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        }
    }

    struct Reply: Sendable {
        var status = 200
        var body = Data()
    }

    typealias Handler = @Sendable (Request) -> Reply

    let port: UInt16
    private let listener: NWListener
    private let handlers: OSAllocatedUnfairLock<[String: Handler]>
    private let kept: OSAllocatedUnfairLock<[Request]>

    private init(listener: NWListener, port: UInt16, handlers: OSAllocatedUnfairLock<[String: Handler]>, kept: OSAllocatedUnfairLock<[Request]>) {
        self.listener = listener
        self.port = port
        self.handlers = handlers
        self.kept = kept
    }

    /// The account, listening; nil when no port could be opened.
    static func start() async -> SnowflakeSelfTestAccount? {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let queue = DispatchQueue(label: "PuggleDB.selftest-snowflake-account")
        let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [
            "/session": { _ in success([:]) },
            "/session/heartbeat": { _ in success([:]) },
        ])
        let kept = OSAllocatedUnfairLock(initialState: [Request]())
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<UInt16?, Never>?>(initialState: nil)
        let port: UInt16? = await withCheckedContinuation { continuation in
            waiting.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let resume = { (value: UInt16?) in
                    waiting.withLock { pending in
                        pending?.resume(returning: value)
                        pending = nil
                    }
                }
                switch state {
                case .ready: resume(listener.port?.rawValue)
                case .failed, .cancelled: resume(nil)
                default: break
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                Self.read(connection, buffered: Data(), handlers: handlers, kept: kept)
            }
            listener.start(queue: queue)
        }
        guard let port else { return nil }
        return SnowflakeSelfTestAccount(listener: listener, port: port, handlers: handlers, kept: kept)
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    /// A connection to the account signing in as JANE with `authentication`.
    func profile(_ authentication: SnowflakeAuthentication) -> SnowflakeProfile {
        SnowflakeProfile(name: "Self-Test Sign-In", account: Self.accountName, host: "127.0.0.1", port: Int(port), usesTLS: false, user: "JANE",
                         authentication: authentication)
    }

    func on(_ path: String, _ handler: @escaping Handler) {
        handlers.withLock { $0[path] = handler }
    }

    func requests(to path: String) -> [Request] {
        kept.withLock { $0 }.filter { $0.path == path }
    }

    func stop() {
        listener.cancel()
    }

    /// A port of 127.0.0.1 that nothing listens on now.
    static func closedPort() -> UInt16? {
        let socketDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else { return nil }
        defer { close(socketDescriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketDescriptor, $0, &length) }
        }
        return named == 0 ? UInt16(bigEndian: address.sin_port) : nil
    }

    // MARK: Replies

    static func json(_ object: [String: Any], status: Int = 200) -> Reply {
        Reply(status: status, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }

    static func success(_ data: [String: Any]) -> Reply {
        json(["data": data, "success": true, "code": NSNull(), "message": NSNull()])
    }

    static func failure(_ code: String, _ message: String) -> Reply {
        json(["data": [String: Any](), "success": false, "code": code, "message": message])
    }

    /// A sign-in's reply, in SHOP.PUBLIC with COMPUTE_WH as SYSADMIN.
    static func login(extra: [String: Any] = [:]) -> Reply {
        var data: [String: Any] = [
            "token": "session-1", "masterToken": "master-1", "validityInSeconds": 3600, "masterValidityInSeconds": 14_400, "sessionId": 1,
            "serverVersion": "9.40.1", "parameters": [["name": "TIMEZONE", "value": "UTC"]],
            "sessionInfo": ["databaseName": "SHOP", "schemaName": "PUBLIC", "warehouseName": "COMPUTE_WH", "roleName": "SYSADMIN"],
        ]
        data.merge(extra) { _, new in new }
        return success(data)
    }

    // MARK: Serving

    private static func read(_ connection: NWConnection, buffered: Data, handlers: OSAllocatedUnfairLock<[String: Handler]>,
                             kept: OSAllocatedUnfairLock<[Request]>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            var buffer = buffered
            if let data { buffer.append(data) }
            if let request = parse(buffer) {
                kept.withLock { $0.append(request) }
                let handler = handlers.withLock { $0[request.path] }
                let reply = handler?(request) ?? Reply(status: 404)
                let head = "HTTP/1.1 \(reply.status) Status\r\nContent-Type: application/json\r\nContent-Length: \(reply.body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + reply.body, completion: .contentProcessed { _ in connection.cancel() })
            } else if error != nil || isComplete {
                connection.cancel()
            } else {
                read(connection, buffered: buffer, handlers: handlers, kept: kept)
            }
        }
    }

    /// The request once its head and its body (by Content-Length) are in, else nil.
    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { return nil }
        var length = 0
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "content-length" else { continue }
            length = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        let path = URLComponents(string: "http://127.0.0.1" + requestLine[1])?.path ?? ""
        return Request(method: String(requestLine[0]), path: path, body: Data(body.prefix(length)))
    }
}
#endif
