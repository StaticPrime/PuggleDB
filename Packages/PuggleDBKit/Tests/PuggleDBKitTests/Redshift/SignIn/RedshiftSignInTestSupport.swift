import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the Redshift sign-in suites: made-up SAML responses and JSON Web Tokens, a free port for the browser to
// come back to, a person who plays the browser's part without opening one, and scripted AWS answers.

enum RedshiftSignInTestSupport {
    static let stsNamespace = "https://sts.amazonaws.com/doc/2011-06-15/"
    static let analyst = RedshiftSAMLRole(roleARN: "arn:aws:iam::123456789012:role/Analyst",
                                          principalARN: "arn:aws:iam::123456789012:saml-provider/PuggleIdP")
    static let admin = RedshiftSAMLRole(roleARN: "arn:aws:iam::123456789012:role/data/Admin",
                                        principalARN: "arn:aws:iam::123456789012:saml-provider/PuggleIdP")

    // MARK: SAML

    /// A SAML response, base64 as an identity provider posts it, offering `roles` (each "role,provider" unless
    /// `providerFirst`) with `attributes` (by full name), and the status `status`.
    static func samlResponse(roles: [RedshiftSAMLRole] = [analyst], providerFirst: Bool = false, attributes: [String: [String]] = [:],
                             status: String = RedshiftSAMLResponse.successStatus, statusMessage: String? = nil, encrypted: Bool = false) -> String {
        var all = attributes
        if !roles.isEmpty {
            all[RedshiftSAMLResponse.roleAttribute] = roles.map { providerFirst ? $0.principalARN + "," + $0.roleARN : $0.roleARN + "," + $0.principalARN }
        }
        let statements = all.sorted { $0.key < $1.key }.map { name, values in
            "<saml2:Attribute Name=\"\(name)\" NameFormat=\"urn:oasis:names:tc:SAML:2.0:attrname-format:uri\">"
                + values.map { "<saml2:AttributeValue xsi:type=\"xs:string\">\(escaped($0))</saml2:AttributeValue>" }.joined()
                + "</saml2:Attribute>"
        }.joined()
        let message = statusMessage.map { "<saml2p:StatusMessage>\(escaped($0))</saml2p:StatusMessage>" } ?? ""
        let nested = status == RedshiftSAMLResponse.successStatus ? "" : "<saml2p:StatusCode Value=\"urn:oasis:names:tc:SAML:2.0:status:AuthnFailed\"/>"
        let assertion = encrypted ? "<saml2:EncryptedAssertion><xenc:EncryptedData xmlns:xenc=\"http://www.w3.org/2001/04/xmlenc#\"/></saml2:EncryptedAssertion>"
            : """
            <saml2:Assertion ID="a1" IssueInstant="2026-12-07T10:00:00Z" Version="2.0">
              <saml2:Issuer>http://idp.example.test</saml2:Issuer>
              <saml2:Subject><saml2:NameID>alice@example.test</saml2:NameID></saml2:Subject>
              <saml2:AttributeStatement>\(statements)</saml2:AttributeStatement>
            </saml2:Assertion>
            """
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <saml2p:Response xmlns:saml2p="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml2="urn:oasis:names:tc:SAML:2.0:assertion" \
            xmlns:xs="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" \
            Destination="https://signin.aws.amazon.com/saml" ID="r1" IssueInstant="2026-12-07T10:00:00Z" Version="2.0">
              <saml2:Issuer>http://idp.example.test</saml2:Issuer>
              <saml2p:Status><saml2p:StatusCode Value="\(status)">\(nested)</saml2p:StatusCode>\(message)</saml2p:Status>
              \(assertion)
            </saml2p:Response>
            """
        return Data(xml.utf8).base64EncodedString()
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: JSON Web Tokens

    /// An unsigned JSON Web Token with `claims` (expiring an hour from now unless they say).
    static func jwt(_ claims: [String: Any]) -> String {
        var claims = claims
        if claims["exp"] == nil { claims["exp"] = Int(Date().addingTimeInterval(3600).timeIntervalSince1970) }
        func part(_ object: [String: Any]) -> String {
            RedshiftPKCE.base64URL((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
        }
        return part(["alg": "RS256", "typ": "JWT"]) + "." + part(claims) + ".c2lnbmF0dXJl"
    }

    // MARK: Ports

    /// Where this run's ports start: a random place in 20000–44999, so two runs on the Mac at once start apart.
    private static let firstPort = Int.random(in: 20_000..<45_000)
    /// How many ports this run has handed out.
    private static let portsHandedOut = LockedValue(0)

    /// A port of 127.0.0.1 nothing listens on right now, as a connection's settings would name one, for a sign-in's
    /// listener to take later. It's below 49152, where the system hands out ports by itself (to listeners on port 0 and
    /// to outgoing connections), so the sockets of the suites running alongside can't take it before the listener does;
    /// and no two tests in a run get the same one.
    static func freePort() throws -> Int {
        for _ in 0..<500 {
            let port = portsHandedOut.withLock { count -> Int in
                count += 1
                return firstPort + count
            }
            guard port < 49_152 else { break }
            if isFree(port) { return port }
        }
        throw POSIXError(.EADDRINUSE)
    }

    /// Runs `body` with a port from `freePort()`, and again with another when the port turns out to be taken by the time
    /// something binds it (another process on the Mac got there between the check and the bind): the sign-in's sentence
    /// saying so, or a bind's EADDRINUSE. Gives up after five ports, throwing the last error.
    static func withFreePort<Value>(_ body: (Int) async throws -> Value) async throws -> Value {
        var tries = 0
        while true {
            tries += 1
            let port = try freePort()
            do {
                return try await body(port)
            } catch let error where tries < 5 && isTaken(port, by: error) {
                continue
            }
        }
    }

    /// Whether `error` says `port` is taken: the sign-in's sentence for it, or a bind's EADDRINUSE.
    static func isTaken(_ port: Int, by error: any Error) -> Bool {
        if let error = error as? RedshiftSignInError { return error.message.contains("Port \(port) on this Mac is taken") }
        if let error = error as? POSIXError { return error.code == .EADDRINUSE }
        return false
    }

    /// Whether a listener could take `port` of 127.0.0.1 and ::1 now, binding them as the sign-in's listener does: free
    /// on both, or on 127.0.0.1 where this Mac has no ::1. A port another socket has on ::1 isn't free.
    private static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let isFreeOnIPv4 = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard isFreeOnIPv4 else { return false }
        do {
            close(try boundToIPv6Loopback(port: port).fd)
            return true
        } catch let error as POSIXError where error.code == .EADDRINUSE {
            return false
        } catch {
            // This Mac has no ::1, so nothing can take the port there.
            return true
        }
    }

    /// A socket of the test's own bound to `port` of ::1 (0 for a free one), listening when asked, as another app's
    /// would be, with SO_REUSEADDR and SO_REUSEPORT when asked; the caller closes it. Throws the bind's error.
    static func boundToIPv6Loopback(port: Int = 0, listens: Bool = false, reuses: Bool = false) throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if reuses {
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = UInt16(port).bigEndian
        address.sin6_addr = in6addr_loopback
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 }
        }
        guard bound, !listens || listen(fd, 4) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(code)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return (fd, Int(UInt16(bigEndian: address.sin6_port)))
    }

    // MARK: HTTP

    /// An ephemeral session for the person's browser.
    static let browser: URLSession = URLSession(configuration: .ephemeral)

    /// Sends what a browser sends: a GET of `url`, or a POST of `form` to it. Returns the status and the page.
    @discardableResult
    static func visit(_ url: URL, form: [(String, String)]? = nil) async throws -> (status: Int, page: String) {
        var request = URLRequest(url: url)
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(form.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&").utf8)
        }
        let (data, response) = try await browser.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    /// The query of an address, by name.
    static func query(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: AWS

    /// The role's credentials `assumed` gives, for a scripted endpoint to take requests signed with them.
    static let roleCredentials = AWSCredentials(accessKeyID: "ASIAPUGGLEDBROLE0003", secretAccessKey: "PuggleDBRoleSecret/0000+0000000000000003",
                                                sessionToken: "FwoGZXIvYXdzEJr//////////wEaDpug+token==")

    /// AWS STS's answer to `action` with a role's credentials for an hour.
    static func assumed(_ action: String, accessKeyID: String = roleCredentials.accessKeyID) -> TestHTTPServer.Response {
        let expiration = Date().addingTimeInterval(3600).formatted(Date.ISO8601FormatStyle())
        return AWSReplies.query(action, """
            <Credentials>
              <AccessKeyId>\(accessKeyID)</AccessKeyId>
              <SecretAccessKey>\(roleCredentials.secretAccessKey)</SecretAccessKey>
              <SessionToken>\(roleCredentials.sessionToken ?? "")</SessionToken>
              <Expiration>\(expiration)</Expiration>
            </Credentials>
            <AssumedRoleUser><AssumedRoleId>AROAPUGGLE:alice</AssumedRoleId><Arn>arn:aws:sts::123456789012:assumed-role/Analyst/alice</Arn></AssumedRoleUser>
            """, namespace: stsNamespace)
    }

    /// An error from IAM Identity Center's OIDC service, as AWS sends it: the exception's name in `x-amzn-ErrorType` and
    /// OAuth's error in the body.
    static func identityCenterError(_ type: String, _ error: String, _ description: String, status: Int = 400) -> TestHTTPServer.Response {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": error, "error_description": description], options: [.sortedKeys])) ?? Data()
        return TestHTTPServer.Response(status: status, headers: ["Content-Type": "application/json", "x-amzn-ErrorType": type + ":http://internal.amazon.com/coral/"],
                                       body: body)
    }

    /// An HTTP client for the sign-in that tries again without waiting.
    static var aws: AWSHTTPClient {
        var client = AWSHTTPClient()
        client.retryDelays = [.zero]
        return client
    }

    /// A target: the provisioned cluster "examplecluster" in us-west-2 at its endpoint unless said otherwise (an empty
    /// `host` for a connection that names none), with a new connection ID.
    static func target(user: String = "", serverless: Bool = false, region: String = "us-west-2",
                       host: String = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com") -> RedshiftSignInTarget {
        RedshiftSignInTarget(connectionID: ConnectionProfile.ID(UUID()), connectionName: "Warehouse", host: host, port: 5439, database: "dev", user: user,
                             deployment: serverless ? .workgroup("analytics") : .cluster("examplecluster"), region: region)
    }

    /// A sign-in with the test person, scripted database passwords and quick AWS retries.
    static func signIn(_ target: RedshiftSignInTarget, _ method: RedshiftSignIn.Method, person: RedshiftSignInTestPerson?,
                       logins: RedshiftScriptedDatabaseLogins = RedshiftScriptedDatabaseLogins(), secrets: ConnectionSecrets = ConnectionSecrets()) -> RedshiftSignIn {
        var signIn = RedshiftSignIn(target: target, method: method, secrets: secrets, interaction: person, databaseLogins: logins)
        signIn.aws = aws
        return signIn
    }
}

// MARK: The person

/// The person at the Mac, scripted: picks a role, pastes tokens, and plays the browser's part when the sign-in opens it
/// (`browser`), never opening a real one. Records what the sign-in showed, opened and kept.
final class RedshiftSignInTestPerson: RedshiftSignInInteraction, Sendable {
    /// What "opening" an address does: the identity provider's part, then the browser's.
    typealias Browser = @Sendable (URL) async throws -> Void

    private let browser: Browser
    private let choose: @Sendable ([RedshiftSAMLRole]) -> RedshiftSAMLRole?
    private let pastes = LockedValue<[String]>([])
    private let log = LockedValue(Log())

    struct Log: Sendable {
        var waits: [RedshiftSignInWait?] = []
        var opened: [URL] = []
        var offeredRoles: [[RedshiftSAMLRole]] = []
        var problems: [String?] = []
        var kept: [(token: String?, kind: SecretKind)] = []
    }

    init(browser: @escaping Browser = { _ in }, choose: @escaping @Sendable ([RedshiftSAMLRole]) -> RedshiftSAMLRole? = { $0.last },
         pastes: [String] = []) {
        self.browser = browser
        self.choose = choose
        self.pastes.set(pastes)
    }

    var waits: [RedshiftSignInWait?] { log.value.waits }
    var opened: [URL] { log.value.opened }
    var offeredRoles: [[RedshiftSAMLRole]] { log.value.offeredRoles }
    var problems: [String?] { log.value.problems }
    var kept: [(token: String?, kind: SecretKind)] { log.value.kept }

    /// The OpenID Connect or Microsoft Entra ID refresh tokens kept, read back from what the keychain was given, with
    /// the token endpoint each belongs to.
    var keptRefreshTokens: [(token: String, tokenURL: String)?] {
        kept.map { $0.token.flatMap(RedshiftOAuthGrant.init(kept:)).map { ($0.refreshToken, $0.tokenURL) } }
    }

    func signInWaiting(_ wait: RedshiftSignInWait?, for subject: RedshiftSignInSubject) async {
        log.withLock { $0.waits.append(wait) }
    }

    func openInBrowser(_ url: URL, for subject: RedshiftSignInSubject) async throws {
        log.withLock { $0.opened.append(url) }
        try await browser(url)
    }

    func chooseRole(from roles: [RedshiftSAMLRole], for subject: RedshiftSignInSubject) async throws -> RedshiftSAMLRole {
        log.withLock { $0.offeredRoles.append(roles) }
        guard let role = choose(roles) else { throw CancellationError() }
        return role
    }

    func pastedToken(_ kind: RedshiftPastedTokenKind, for subject: RedshiftSignInSubject, problem: String?) async throws -> String {
        log.withLock { $0.problems.append(problem) }
        guard let token = pastes.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { throw CancellationError() }
        return token
    }

    func keep(_ token: String?, as kind: SecretKind, for subject: RedshiftSignInSubject) async {
        log.withLock { $0.kept.append((token, kind)) }
    }
}

extension RedshiftSignInTestPerson {
    /// A browser where the identity provider signs the person in and posts `response` to the listener on `port`.
    static func postingSAML(_ response: String, port: Int) -> Browser {
        { _ in
            try await RedshiftSignInTestSupport.visit(URL(string: "http://127.0.0.1:\(port)/redshift/")!, form: [("SAMLResponse", response), ("RelayState", "")])
        }
    }

    /// A browser where the identity provider signs the person in and sends the browser back to the authorization
    /// request's `redirect_uri` with `code` and its `state` (POSTed for `response_mode=form_post`), or with `error`.
    static func redirecting(code: String = "code-1", error: String? = nil, check: @escaping @Sendable (URL) -> Void = { _ in }) -> Browser {
        { url in
            check(url)
            let query = RedshiftSignInTestSupport.query(of: url)
            guard let redirect = query["redirect_uri"], var back = URLComponents(string: redirect), let state = query["state"] else { return }
            // localhost may mean ::1 first; the listener is on 127.0.0.1.
            if back.host == "localhost" { back.host = "127.0.0.1" }
            let fields = error.map { [("error", $0), ("error_description", "The user declined."), ("state", state)] } ?? [("code", code), ("state", state)]
            if query["response_mode"] == "form_post" {
                try await RedshiftSignInTestSupport.visit(back.url!, form: fields)
            } else {
                back.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
                try await RedshiftSignInTestSupport.visit(back.url!)
            }
        }
    }
}

// MARK: Database passwords

/// GetClusterCredentials and GetCredentials, scripted: records each request and the keys it came with, and answers
/// with `reply`.
final class RedshiftScriptedDatabaseLogins: RedshiftDatabaseLoginIssuer, Sendable {
    private let reply: @Sendable (RedshiftDatabaseLoginRequest) throws -> RedshiftPasswordCredential
    private let log = LockedValue<[(request: RedshiftDatabaseLoginRequest, keyID: String)]>([])

    init(reply: @escaping @Sendable (RedshiftDatabaseLoginRequest) throws -> RedshiftPasswordCredential = { request in
        RedshiftPasswordCredential(user: "IAM:" + (request.dbUser ?? "role"), password: "temporary-password", expiration: Date().addingTimeInterval(900))
    }) {
        self.reply = reply
    }

    var requests: [(request: RedshiftDatabaseLoginRequest, keyID: String)] { log.value }

    func databaseLogin(_ request: RedshiftDatabaseLoginRequest, using credentials: AWSCredentials) async throws -> RedshiftPasswordCredential {
        log.withLock { $0.append((request, credentials.accessKeyID)) }
        return try reply(request)
    }
}
