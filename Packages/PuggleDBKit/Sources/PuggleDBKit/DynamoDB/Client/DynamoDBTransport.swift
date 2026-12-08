import Foundation
import Network
import Security

/// How one DynamoDB connection's requests travel: its own URLSession (an ephemeral one: no cookies, cache or stored
/// credentials, no redirects followed, TLS 1.2 at least, the connection's TLS settings), through its SSH tunnel or its
/// proxy, or a `DynamoDBExchange` that answers in place of the network. Every request of a connection goes through one
/// transport, so its HTTP connections are kept and reused.
///
/// Through an SSH tunnel, URLSession goes through a SOCKS5 front on 127.0.0.1 that opens a channel of the tunnel for
/// each connection; TLS runs inside it, from URLSession to the host, so certificates are checked as without SSH. A
/// host on this Mac (localhost, 127.0.0.1) then means the SSH server's own (a DynamoDB local running there), and goes
/// by a name only the front knows (`routed(_:)`), which is the host requests are signed for.
public final class DynamoDBTransport: Sendable {
    /// What carries the requests.
    enum Route: Sendable {
        case session(URLSession)
        case exchange(any DynamoDBExchange)
    }

    let route: Route
    /// The SSH tunnel's front, when the connection uses one.
    private let front: SnowflakeSSHFront?
    /// Why the last certificate check refused a server, for the request's error.
    private let trustFailure: TrustFailure
    /// How the connection's TLS settings go past the CAs this Mac trusts, if they do.
    private let ownTrust: OwnTrust
    /// Whether the transport was let go of.
    private let isClosed = LockedValue(false)

    init(route: Route, front: SnowflakeSSHFront? = nil, trustFailure: TrustFailure = TrustFailure(), ownTrust: OwnTrust = .none) {
        self.route = route
        self.front = front
        self.trustFailure = trustFailure
        self.ownTrust = ownTrust
    }

    /// How a connection's TLS settings accept certificates the Mac's own trust wouldn't.
    enum OwnTrust: Sendable {
        /// The CAs this Mac trusts, as macOS checks them.
        case none
        /// The CA certificate in the TLS settings.
        case caCertificate
        /// No check at all (invalid certificates allowed).
        case anyCertificate

        init(_ tls: TLSOptions) {
            self = tls.allowsInvalidCertificates ? .anyCertificate : tls.trustedCertificates != nil ? .caCertificate : .none
        }
    }

    deinit {
        close()
    }

    /// A transport that hands every request to `exchange`.
    public static func exchange(_ exchange: any DynamoDBExchange) -> DynamoDBTransport {
        DynamoDBTransport(route: .exchange(exchange))
    }

    /// What opening an SSH tunnel takes besides the profile; tests replace the defaults.
    struct SSHOptions: Sendable {
        /// The version the SSH client names itself with.
        var appVersion = DynamoDBTransport.bundleVersion
        var algorithms = SSHAlgorithmPreferences()
        var openStream: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
        var frontLimits = SnowflakeSSHFront.Limits()
    }

    /// The app's version ("1.2.0"); "0.1.0" outside an app.
    static let bundleVersion: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return version.isEmpty ? "0.1.0" : version
    }()

    /// A transport for a profile's connection: through its SSH tunnel (opened here), or its proxy, or direct, with its
    /// TLS settings. Throws `DatabaseError.configuration` for settings that can't work (an SSH tunnel with no server, a
    /// proxy with no host, a CA certificate that can't be read) and the SSH tunnel's errors.
    static func open(profile: DynamoDBProfile, secrets: ConnectionSecrets, sshHostKeys: (any SSHHostKeyVerifier)?,
                     ssh options: SSHOptions = SSHOptions()) async throws -> DynamoDBTransport {
        let tls = try TLSOptions(settings: profile.tls, secrets: secrets)
        let trustFailure = TrustFailure()
        let configuration = sessionConfiguration()
        guard profile.transport == .ssh else {
            if let settings = profile.proxy, !settings.host.trimmingCharacters(in: .whitespaces).isEmpty {
                let proxy = try ProxyOptions(settings: settings, secrets: secrets)
                SnowflakeProxyRoute(kind: proxy.kind == .socks5 ? .socks5 : .httpConnect, host: proxy.host, port: proxy.port,
                                    username: proxy.username.isEmpty ? nil : proxy.username, password: proxy.handshakePassword).apply(to: configuration)
            }
            let delegate = DynamoDBSessionDelegate(tls: tls, trustFailure: trustFailure, front: nil)
            return DynamoDBTransport(route: .session(URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)),
                                     trustFailure: trustFailure, ownTrust: OwnTrust(tls))
        }
        guard let ssh = profile.ssh else {
            throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
        }
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let tunnel = try await SSHTunnel.open(ssh, secrets: secrets, proxy: proxy, hostKeys: sshHostKeys,
                                              connectTimeout: .seconds(max(profile.requestTimeoutSeconds, 5)), appVersion: options.appVersion,
                                              algorithms: options.algorithms, openStream: options.openStream)
        let front: SnowflakeSSHFront
        do {
            front = try await SnowflakeSSHFront.start(tunnel: tunnel, limits: options.frontLimits)
        } catch {
            await tunnel.close()
            if error is CancellationError { throw error }
            throw DatabaseError.connection(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        front.route.apply(to: configuration)
        let delegate = DynamoDBSessionDelegate(tls: tls, trustFailure: trustFailure, front: front)
        return DynamoDBTransport(route: .session(URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)), front: front,
                                 trustFailure: trustFailure, ownTrust: OwnTrust(tls))
    }

    /// An ephemeral configuration that keeps nothing: no cookies, cache or credentials, so keys and items never reach
    /// the disk.
    private static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 32
        // DynamoDB's endpoints take TLS 1.2 and 1.3, nothing older.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    /// Whether the connection goes through an SSH tunnel.
    var usesSSH: Bool { front != nil }

    /// The address a request for `url` is sent to: the same, except that through an SSH tunnel a host on this Mac
    /// means the SSH server's own, and goes by the name only the tunnel's front knows.
    func routed(_ url: URL) -> URL {
        front?.routed(url) ?? url
    }

    /// Lets go of the connections once what's in flight has finished, and then of the SSH tunnel.
    public func close() {
        let first = isClosed.withLock { closed in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        if case .session(let session) = route { session.finishTasksAndInvalidate() }
    }

    /// A reply off the wire: its status, headers (names in lower case) and body.
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
    }

    /// A try that got no reply.
    struct Unreachable: Error {
        var description: String
        var host: String?
        /// A timeout or a dropped connection, which another try may get past, and after which a write may or may not
        /// have been applied.
        var isTransient: Bool
    }

    /// One try: the reply, whatever its status. Throws `Unreachable` when no reply came, and `CancellationError` when
    /// the task was cancelled.
    func transfer(_ request: URLRequest, exchangeRequest: @autoclosure () -> DynamoDBExchangeRequest) async throws -> Reply {
        switch route {
        case .exchange(let exchange):
            do {
                let reply = try await exchange.answer(exchangeRequest())
                return Reply(status: reply.status, headers: Dictionary(reply.headers.map { ($0.key.lowercased(), $0.value) }) { $1 }, body: reply.body)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as Unreachable {
                throw error
            } catch {
                throw Unreachable(description: error.localizedDescription, host: request.url?.host, isTransient: false)
            }
        case .session(let session):
            guard !isClosed.value else { throw CancellationError() }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw Unreachable(description: "The reply wasn’t an HTTP reply.", host: request.url?.host, isTransient: false)
                }
                var headers: [String: String] = [:]
                for (name, value) in http.allHeaderFields {
                    headers[String(describing: name).lowercased()] = String(describing: value)
                }
                return Reply(status: http.statusCode, headers: headers, body: data)
            } catch let error as Unreachable {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled && (Task.isCancelled || trustFailure.message == nil) {
                throw CancellationError()
            } catch let error as URLError {
                throw await unreachable(error, request: request)
            } catch {
                throw Unreachable(description: error.localizedDescription, host: request.url?.host, isTransient: false)
            }
        }
    }

    /// Why a try got no reply, in the words that help most: the certificate check's, the SSH tunnel's, or URLSession's.
    private func unreachable(_ error: URLError, request: URLRequest) async -> Unreachable {
        let host = request.url?.host.map { SnowflakeSSHFront.unaliased($0) }
        if let trust = trustFailure.message {
            return Unreachable(description: trust, host: host, isTransient: false)
        }
        if let host, let refusal = Self.systemTrustRefusal(error.code, host: host, ownTrust: ownTrust) {
            return Unreachable(description: refusal, host: host, isTransient: false)
        }
        if let front, let sentHost = request.url?.host, let explanation = await front.explanation(forHost: SnowflakeSSHFront.unaliased(sentHost)) {
            return Unreachable(description: explanation, host: host, isTransient: false)
        }
        // Whether a request that timed out or lost its connection was applied isn't known; one that never connected wasn't.
        let transient = [.timedOut, .networkConnectionLost].contains(error.code)
        return Unreachable(description: error.localizedDescription, host: host, isTransient: transient)
    }
}

extension DynamoDBTransport {
    /// Why macOS refused a secure connection that the connection's own TLS settings had let through, or nil when that
    /// isn't what happened. For a host name (not an IP address, a name without a dot or a `.local` one), macOS checks the
    /// certificate against the CAs this Mac trusts once PuggleDB's check has passed it, so a CA certificate in the TLS
    /// settings, or allowing invalid certificates, isn't enough there: the CA has to be trusted on this Mac too.
    static func systemTrustRefusal(_ code: URLError.Code, host: String, ownTrust: OwnTrust) -> String? {
        let refusals: [URLError.Code] = [.secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                                         .serverCertificateHasBadDate, .serverCertificateNotYetValid]
        guard ownTrust != .none, refusals.contains(code), !isLocalName(host) else { return nil }
        let allowed = ownTrust == .caCertificate
            ? "PuggleDB checked it against the CA certificate in the TLS settings"
            : "the TLS settings allow invalid certificates"
        return "macOS refused \(host)’s certificate: \(allowed), but for a host name macOS also checks it against the "
            + "certificate authorities this Mac trusts. Add the server’s CA to Keychain Access and trust it for SSL (or ask "
            + "whoever runs this Mac to), then connect again."
    }

    /// Whether macOS leaves `host` to the app's own check: an IP address, a name without a dot, or a `.local` name.
    static func isLocalName(_ host: String) -> Bool {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if IPv4Address(bare) != nil || IPv6Address(bare) != nil { return true }
        let name = bare.hasSuffix(".") ? String(bare.dropLast()) : bare
        return !name.contains(".") || name.lowercased().hasSuffix(".local")
    }
}

/// A DynamoDB connection's URLSession delegate: refuses redirects (so a signed request is never sent on to an address
/// the person didn't name), checks servers' certificates by the connection's TLS settings (its own CA certificate,
/// host names, or no check when the person allowed invalid certificates), presents its client certificate when a
/// server asks, and stops the SSH tunnel's front once the session is let go of.
final class DynamoDBSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let tls: TLSOptions
    private let trustFailure: TrustFailure
    private let front: SnowflakeSSHFront?

    init(tls: TLSOptions, trustFailure: TrustFailure, front: SnowflakeSSHFront?) {
        self.tls = tls
        self.trustFailure = trustFailure
        self.front = front
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            let host = SnowflakeSSHFront.unaliased(challenge.protectionSpace.host)
            return check(trust, host: host) ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity = tls.clientIdentity else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(identity: identity.identity, certificates: nil, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        guard let front else { return }
        Task { await front.stop() }
    }

    /// Whether the server's certificate passes the connection's checks; records why when it doesn't.
    private func check(_ trust: SecTrust, host: String) -> Bool {
        if tls.allowsInvalidCertificates { return true }
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, tls.allowsInvalidHostnames ? nil : host as CFString))
        if let anchors = tls.trustedCertificates {
            SecTrustSetAnchorCertificates(trust, anchors.certificates as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return true }
        trustFailure.record(TrustFailure.message(for: error, host: host, hasCustomCA: tls.trustedCertificates != nil))
        return false
    }
}
