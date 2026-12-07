import Foundation
import Network

/// Who PuggleDB says it is to Snowflake: its own name and version, never another client's.
enum SnowflakeClientInfo {
    /// `CLIENT_APP_ID`.
    static let appID = "PuggleDB"

    /// `CLIENT_APP_VERSION`: the app's version.
    static let appVersion: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return version.isEmpty ? "0.1.0" : version
    }()

    /// The Mac's version: "26.2".
    static let osVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion == 0 ? "" : ".\(version.patchVersion)")
    }()

    /// "PuggleDB/1.0 (macOS 26.2)".
    static let userAgent = "\(appID)/\(appVersion) (macOS \(osVersion))"
}

/// One request to Snowflake: a path on the account's host (with its query), or a whole URL (a result chunk in cloud
/// storage).
struct SnowflakeHTTPRequest: Sendable {
    var method = "POST"
    /// A path on the account's host, "/queries/v1/query-request", or a whole URL.
    var path: String
    var query: [(name: String, value: String)] = []
    var headers: [(name: String, value: String)] = []
    var body: Data?
    /// How long it may wait for the reply, in seconds.
    var timeout: TimeInterval = 120
}

/// A reply: its status, headers (names in lower case) and body.
struct SnowflakeHTTPReply: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
}

/// HTTPS to one Snowflake account with URLSession: an ephemeral session (no cookies, cache or stored credentials), no
/// redirects followed (a redirect comes back as the reply), the profile's proxy or SSH tunnel, and the host name checked
/// by TLS. Plain HTTP goes only to a host on this Mac (or on the SSH server). Every request of a signed-in account goes
/// through one client, so connections are kept and reused.
final class SnowflakeHTTPClient: Sendable {
    /// The account's address: `https://myorg-myaccount.snowflakecomputing.com`.
    let baseURL: URL
    private let session: URLSession
    /// Whether the client was let go of: no request may start after (URLSession refuses a task on a session it let go of).
    private let isInvalidated = LockedValue(false)
    /// The TLS version the last reply came over ("TLS 1.3"), for Test Connection; nil before any, or over plain HTTP.
    let lastTLSVersion = LockedValue<String?>(nil)
    /// The SSH tunnel's front every request goes through, which the client stops once it's let go of.
    let front: SnowflakeSSHFront?

    /// A client for a profile's account, through `front` when the profile uses an SSH tunnel, else `proxy`. Throws
    /// `SnowflakeError` (`.configuration`) when the profile names no account or host, or asks for plain HTTP to a host
    /// that isn't this Mac.
    init(profile: SnowflakeProfile, secrets: ConnectionSecrets, proxy: SnowflakeProxyRoute? = nil, front: SnowflakeSSHFront? = nil) throws {
        let baseURL = try Self.address(of: profile)
        self.baseURL = baseURL
        self.front = front
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 32
        // Snowflake takes TLS 1.2 (with strong cipher suites) or 1.3, and nothing older.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        if let front {
            front.route.apply(to: configuration)
            // The front stops once what's in flight has finished.
            session = URLSession(configuration: configuration, delegate: SnowflakeFrontStopper(front: front), delegateQueue: nil)
        } else {
            if let proxy { proxy.apply(to: configuration) }
            session = URLSession(configuration: configuration)
        }
    }

    deinit {
        invalidate()
    }

    /// The account's address for a profile. Throws `SnowflakeError` (`.configuration`) when the profile names no account
    /// or host, or asks for plain HTTP to a host that isn't this Mac.
    static func address(of profile: SnowflakeProfile) throws -> URL {
        guard let baseURL = profile.baseURL else {
            throw SnowflakeError.configuration("Enter the Snowflake account identifier, like myorg-myaccount or xy12345.us-east-2.aws.")
        }
        guard profile.usesTLS || profile.isLoopbackHost else {
            throw SnowflakeError.configuration(
                "PuggleDB connects to \(profile.effectiveHost) only over HTTPS. Plain HTTP is for a Snowflake stand-in on this Mac (127.0.0.1 or localhost); turn TLS back on.")
        }
        guard (1...65535).contains(profile.port) else {
            throw SnowflakeError.configuration("The port must be a number from 1 to 65535.")
        }
        return baseURL
    }

    /// Lets go of the client's connections once what's in flight has finished (and then of its SSH tunnel).
    func invalidate() {
        isInvalidated.withLock { invalidated in
            guard !invalidated else { return }
            invalidated = true
            session.finishTasksAndInvalidate()
        }
    }

    /// The URL a request goes to.
    func url(for request: SnowflakeHTTPRequest) -> URL? {
        if request.path.hasPrefix("https://") || request.path.hasPrefix("http://") {
            guard var components = URLComponents(string: request.path) else { return nil }
            if !request.query.isEmpty {
                let added = request.query.map { PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value) }.joined(separator: "&")
                components.percentEncodedQuery = [components.percentEncodedQuery, added].compactMap { $0 }.joined(separator: "&")
            }
            return components.url
        }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var path = request.path
        var givenQuery: String?
        if let mark = path.firstIndex(of: "?") {
            givenQuery = String(path[path.index(after: mark)...])
            path = String(path[..<mark])
        }
        components.percentEncodedPath = path.hasPrefix("/") ? path : "/" + path
        let added = request.query.map { PercentEncoding.encode($0.name) + "=" + PercentEncoding.encode($0.value) }
        let query = ([givenQuery].compactMap { $0 } + added).joined(separator: "&")
        components.percentEncodedQuery = query.isEmpty ? nil : query
        return components.url
    }

    /// Sends a request and returns the reply, whatever its status. Throws `SnowflakeError` (`.unreachable`) with a
    /// sentence when no reply came, and `CancellationError` when the task was cancelled.
    func send(_ request: SnowflakeHTTPRequest) async throws -> SnowflakeHTTPReply {
        try Task.checkCancellation()
        guard let url = url(for: request) else {
            throw SnowflakeError(.invalidReply, message: "PuggleDB couldn’t make an address of \(request.path).")
        }
        // Through an SSH tunnel, a host on the SSH server itself goes by the front's name for it; sentences keep the host.
        var urlRequest = URLRequest(url: front?.routed(url) ?? url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for header in request.headers {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        if urlRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            urlRequest.setValue(SnowflakeClientInfo.userAgent, forHTTPHeaderField: "User-Agent")
        }
        let delegate = SnowflakeTaskDelegate()
        do {
            let (data, response) = try await perform(urlRequest, delegate: delegate)
            guard let http = response as? HTTPURLResponse else {
                throw SnowflakeError(.unreachable, message: "Snowflake’s reply from \(url.host ?? "the account") wasn’t an HTTP reply.")
            }
            if let version = delegate.tlsVersion.value { lastTLSVersion.set(version) }
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                headers[String(describing: name).lowercased()] = String(describing: value)
            }
            return SnowflakeHTTPReply(status: http.statusCode, headers: headers, body: data)
        } catch let error as SnowflakeError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // Through an SSH tunnel, the front knows when the SSH server couldn't connect, or the tunnel closed.
            if let front, let explained = await front.explanation(forHost: url.host ?? "") {
                throw SnowflakeError(.unreachable, message: explained)
            }
            if let error = error as? URLError {
                throw Self.unreachable(error, host: url.host ?? "", port: url.port ?? (url.scheme == "http" ? 80 : 443))
            }
            throw SnowflakeError(.unreachable, message: "PuggleDB couldn’t reach Snowflake at \(url.host ?? "the account"): \(error.localizedDescription)")
        }
    }

    /// Runs a request's task, started only while the client is open, and cancelled with the calling task.
    private func perform(_ request: URLRequest, delegate: SnowflakeTaskDelegate) async throws -> (Data, URLResponse) {
        let started = LockedValue<URLSessionDataTask?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), any Error>) in
                let task = isInvalidated.withLock { invalidated -> URLSessionDataTask? in
                    guard !invalidated else { return nil }
                    let task = session.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let response {
                            continuation.resume(returning: (data ?? Data(), response))
                        } else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                    task.delegate = delegate
                    return task
                }
                guard let task else {
                    continuation.resume(throwing: SnowflakeSessionLink.closedError)
                    return
                }
                started.set(task)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            started.value?.cancel()
        }
    }

    /// What a URLSession failure means, in a sentence.
    static func unreachable(_ error: URLError, host: String, port: Int = 443) -> SnowflakeError {
        let message: String
        switch error.code {
        case .cannotConnectToHost where error.userInfo["_kCFStreamErrorCodeKey"] as? Int == Int(ECONNREFUSED):
            // As every kind says it, so Test Connection can say what to check.
            message = "Couldn’t reach \(HostAddress(host: host, port: port).displayString): connection refused."
        case .cannotFindHost, .dnsLookupFailed:
            message = "PuggleDB couldn’t find \(host). Check the account identifier (like myorg-myaccount, or xy12345.us-east-2.aws with its region), and the network."
        case .timedOut:
            message = "Snowflake at \(host) didn’t answer in time. Check the network, and the proxy if the connection uses one."
        case .cannotConnectToHost:
            message = "PuggleDB couldn’t connect to \(host). Check the host, the port and the network."
        case .notConnectedToInternet:
            message = "The Mac isn’t connected to the internet, so PuggleDB couldn’t reach \(host)."
        case .networkConnectionLost:
            message = "The connection to \(host) was lost. Try again."
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
             .secureConnectionFailed, .clientCertificateRejected:
            message = "PuggleDB couldn’t make a secure connection to \(host): its certificate isn’t one the Mac trusts for that name. Check the host; a proxy that inspects HTTPS needs its certificate trusted in Keychain Access."
        case .appTransportSecurityRequiresSecureConnection:
            message = "PuggleDB connects to \(host) only over HTTPS."
        default:
            var reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reason.hasSuffix(".") { reason += "." }
            message = "PuggleDB couldn’t reach Snowflake at \(host): \(reason)"
        }
        return SnowflakeError(.unreachable, message: message)
    }
}

/// Stops an SSH tunnel's front when its URLSession is let go of: after the requests in flight finished.
private final class SnowflakeFrontStopper: NSObject, URLSessionDelegate, Sendable {
    let front: SnowflakeSSHFront

    init(front: SnowflakeSSHFront) {
        self.front = front
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        let front = front
        Task { await front.stop() }
    }
}

/// Refuses redirects (the redirect itself comes back as the reply, so a token is never sent to an address Snowflake didn't
/// give), and notes the TLS version a reply came over.
private final class SnowflakeTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let tlsVersion = LockedValue<String?>(nil)

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let version = metrics.transactionMetrics.last?.negotiatedTLSProtocolVersion else { return }
        let name: String? = switch version {
        case .TLSv13: "TLS 1.3"
        case .TLSv12: "TLS 1.2"
        case .TLSv11: "TLS 1.1"
        case .TLSv10: "TLS 1.0"
        default: nil
        }
        tlsVersion.set(name)
    }
}

/// How the requests of a profile reach the internet: through its proxy (SOCKS5 or an HTTP proxy's CONNECT), or a local
/// SOCKS5 front for its SSH tunnel.
struct SnowflakeProxyRoute: Sendable {
    enum Kind: Sendable {
        case socks5
        case httpConnect
    }

    var kind: Kind
    var host: String
    var port: Int
    var username: String?
    var password: String?

    func apply(to configuration: URLSessionConfiguration) {
        guard (1...65535).contains(port), let port = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        var proxy: ProxyConfiguration
        switch kind {
        case .socks5: proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        case .httpConnect: proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        }
        if let username, !username.isEmpty {
            proxy.applyCredential(username: username, password: password ?? "")
        }
        configuration.proxyConfigurations = [proxy]
    }
}
