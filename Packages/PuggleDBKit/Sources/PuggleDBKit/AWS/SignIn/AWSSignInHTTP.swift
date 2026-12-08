import Foundation

/// One HTTP request of a sign-in: to the identity provider's endpoints, IAM Identity Center's OIDC service or AWS STS.
struct AWSSignInHTTPRequest: Sendable {
    var method: String
    var url: URL
    /// Headers as sent.
    var headers: [(name: String, value: String)]
    var body: Data
    /// How long the reply may take, in seconds.
    var timeout: TimeInterval

    init(method: String = "POST", url: URL, headers: [(name: String, value: String)] = [], body: Data = Data(), timeout: TimeInterval = 30) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    /// A POST of a form (`application/x-www-form-urlencoded`), asking for JSON or XML back.
    static func form(_ url: URL, _ fields: [(String, String)], accept: String = "application/json", timeout: TimeInterval = 30) -> AWSSignInHTTPRequest {
        AWSSignInHTTPRequest(url: url, headers: [("Content-Type", "application/x-www-form-urlencoded; charset=utf-8"), ("Accept", accept)],
                             body: Data(formEncoded(fields).utf8), timeout: timeout)
    }

    /// A POST of a JSON object.
    static func json(_ url: URL, _ object: [String: Any], timeout: TimeInterval = 30) throws -> AWSSignInHTTPRequest {
        AWSSignInHTTPRequest(url: url, headers: [("Content-Type", "application/json"), ("Accept", "application/json")],
                             body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), timeout: timeout)
    }

    /// `name=value` pairs joined with `&`, every character outside RFC 3986's unreserved set percent-encoded.
    static func formEncoded(_ fields: [(String, String)]) -> String {
        fields.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
    }
}

/// The reply to a sign-in's request, whatever its status.
struct AWSSignInHTTPReply: Sendable {
    var status: Int
    /// Header names in lower case.
    var headers: [String: String]
    var body: Data

    init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// The body as a JSON object; nil when it isn't one.
    var jsonObject: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

/// Sends a sign-in's requests. The app sends them over the network (`AWSURLSessionSignInHTTP`); tests script the
/// replies.
protocol AWSSignInHTTP: Sendable {
    /// The reply, whatever its status. Throws `AWSSignInError` (`.unreachable`) with a sentence when no reply came,
    /// and `CancellationError` when the task is cancelled.
    func send(_ request: AWSSignInHTTPRequest) async throws -> AWSSignInHTTPReply
}

/// Sends a sign-in's requests through an ephemeral URLSession: no cookies, no cache, nothing written to disk, and no
/// redirects, so a token or an assertion never goes on to an address that wasn't asked for. While a test hook sends
/// AWS's services elsewhere (`AWSServiceEndpoints.override`, `NetworkHostOverrides`), requests to AWS's own hosts are
/// refused, so a test can never reach AWS.
struct AWSURLSessionSignInHTTP: AWSSignInHTTP {
    /// The URLSession requests go through: a connection's own (its proxy, SSH tunnel and TLS settings); nil for the
    /// shared ephemeral session.
    var session: URLSession?

    func send(_ request: AWSSignInHTTPRequest) async throws -> AWSSignInHTTPReply {
        let host = request.url.host ?? ""
        if AWSServiceEndpoints.override != nil || NetworkHostOverrides.isActive,
           NetworkHostOverrides.awsDomains.contains(where: { host.lowercased() == $0 || host.lowercased().hasSuffix("." + $0) }) {
            throw AWSSignInError(.unreachable, "PuggleDB won’t send the sign-in to \(host): while test addresses are set, it never reaches AWS itself.")
        }
        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        urlRequest.httpMethod = request.method
        for header in request.headers {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        urlRequest.setValue("PuggleDB", forHTTPHeaderField: "User-Agent")
        if request.method.uppercased() != "GET" { urlRequest.httpBody = request.body }
        do {
            let (data, response) = try await (session ?? Self.session).data(for: urlRequest, delegate: AWSSignInNoRedirects())
            guard let http = response as? HTTPURLResponse else {
                throw AWSSignInError(.invalidReply, "\(host) didn’t answer with HTTP.")
            }
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields {
                headers[String(describing: name).lowercased()] = String(describing: value)
            }
            return AWSSignInHTTPReply(status: http.statusCode, headers: headers, body: data)
        } catch let error as AWSSignInError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            var reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reason.hasSuffix(".") { reason += "." }
            throw AWSSignInError(.unreachable, "PuggleDB couldn’t reach \(host.isEmpty ? "the sign-in’s server" : host): \(reason)")
        }
    }

    /// An ephemeral session that keeps no cookies, cache or credentials, so tokens and assertions never reach the disk.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
}

/// Refuses redirects, so the redirect reply itself comes back as the request's reply.
private final class AWSSignInNoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

extension AWSSignInError {
    /// Whether an address may be sent tokens or opened in the browser: HTTPS, or plain HTTP to this Mac itself (an
    /// identity provider run locally for testing).
    static func isSecure(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "http":
            let host = (url.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
            return host == "localhost" || host == "::1" || host.hasPrefix("127.")
        default: return false
        }
    }

    /// The address a setting gives, read: HTTPS, or plain HTTP on this Mac; nil when it's empty. Throws a sentence naming
    /// the setting when it's something else.
    static func address(_ text: String, named name: String) throws -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed), url.host?.isEmpty == false, isSecure(url) else {
            throw AWSSignInError.configuration("The \(name) must be an https:// address: \(trimmed) isn’t one.")
        }
        return url
    }
}
