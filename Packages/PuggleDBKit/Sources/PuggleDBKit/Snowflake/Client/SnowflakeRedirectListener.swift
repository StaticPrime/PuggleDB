import Foundation
import Network

/// Listens on 127.0.0.1 for the browser coming back from a sign-in, and answers it with a short page saying the window
/// can be closed:
/// - single sign-on: Snowflake sends the sign-in's token to `http://localhost:<port>/?token=…`, or its page POSTs it (a
///   form, or JSON saying whether the person agreed to keep an ID token) after asking with OPTIONS whether it may, which
///   only the account's own pages may;
/// - OAuth: the authorization server sends its code (or its error) to the redirect address with the sign-in's `state`;
///   only a redirect carrying that state counts.
/// Anything else is answered and ignored, so another page can't end or hijack the sign-in.
///
/// `@unchecked Sendable`: its mutable state is read and written only on `queue`.
final class SnowflakeRedirectListener: @unchecked Sendable {
    /// What the browser brings.
    enum Expected: Sendable {
        /// Single sign-on's token; a POST must come from a page of `accountOrigin` (the account's address).
        case token(accountOrigin: URL?)
        /// OAuth's code, at `path` with `state`.
        case code(state: String, path: String)
    }

    /// What the browser brought.
    struct Received: Hashable, Sendable {
        var token: String?
        /// Whether the person agreed to keep an ID token (single sign-on's page may say no).
        var consents = true
        var code: String?
        var error: String?
        var errorDescription: String?
    }

    /// The most a request may take, headers and body, before the connection is dropped.
    private static let maxRequestSize = 256 * 1024

    private let queue = DispatchQueue(label: "PuggleDB.SnowflakeRedirectListener")
    private let requestedPort: UInt16
    private let expected: Expected
    private var listener: NWListener?
    private var started: CheckedContinuation<UInt16, any Error>?
    private var waiter: CheckedContinuation<Received, any Error>?
    private var received: Received?
    private var failure: (any Error)?
    private var isStopped = false

    /// - Parameters:
    ///   - port: the redirect's port; 0 picks a free one.
    init(port: UInt16 = 0, expecting expected: Expected) {
        requestedPort = port
        self.expected = expected
    }

    /// Starts listening; returns the port. A port another app holds fails with a sentence.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
            throw SnowflakeError.configuration("\(requestedPort) isn’t a port the browser can come back to.")
        }
        // Only this Mac can reach the listener.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = false
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw Self.listenerFailed(error.localizedDescription)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
                queue.async { [self] in
                    guard !isStopped else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.listener = listener
                    started = continuation
                    listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    listener.start(queue: queue)
                }
            }
        } onCancel: {
            stop()
        }
    }

    /// Waits for what the browser brings, at most `timeout`. Cancelling the task stops the listener.
    func received(within timeout: Duration) async throws -> Received {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.fail(SnowflakeError(.signInRefused, message: "The sign-in in the browser didn’t finish within \(Self.text(timeout)). Sign in again."))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Received, any Error>) in
                queue.async { [self] in
                    if let received {
                        continuation.resume(returning: received)
                    } else if let failure {
                        continuation.resume(throwing: failure)
                    } else if isStopped {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waiter = continuation
                    }
                }
            }
        } onCancel: {
            stop()
        }
    }

    /// Stops listening. A wait still running ends with `CancellationError`.
    func stop() {
        queue.async { [self] in
            guard !isStopped else { return }
            isStopped = true
            listener?.cancel()
            listener = nil
            started?.resume(throwing: CancellationError())
            started = nil
            waiter?.resume(throwing: CancellationError())
            waiter = nil
        }
    }

    /// "5 minutes", "1 minute", "90 seconds".
    static func text(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        guard seconds >= 60, seconds.isMultiple(of: 60) else { return duration.wholeSecondsText }
        return seconds == 60 ? "1 minute" : "\(seconds / 60) minutes"
    }

    private static func listenerFailed(_ reason: String) -> SnowflakeError {
        SnowflakeError.configuration("PuggleDB couldn’t listen on this Mac for the browser to come back: \(reason)")
    }

    // MARK: On the queue

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            started?.resume(returning: listener?.port?.rawValue ?? requestedPort)
            started = nil
        case .failed(let error), .waiting(let error):
            // Network reports a port another socket holds as EADDRINUSE, and sometimes as EINVAL.
            let busy = error == .posix(.EADDRINUSE) || error == .posix(.EINVAL)
            let failure = busy
                ? SnowflakeError.configuration("Port \(requestedPort) on this Mac is taken by another app, so the browser can’t come back to PuggleDB there. Quit that app, or use another redirect port.")
                : Self.listenerFailed(error.localizedDescription)
            listener?.cancel()
            listener = nil
            started?.resume(throwing: failure)
            started = nil
            fail(failure)
        default:
            break
        }
    }

    private func fail(_ error: any Error) {
        queue.async { [self] in
            guard received == nil, failure == nil else { return }
            failure = error
            waiter?.resume(throwing: error)
            waiter = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffered: Data())
    }

    /// Reads a request's head, then as much body as its Content-Length says.
    private func read(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var request = buffered
            if let data { request.append(data) }
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let head = Self.head(request[..<end.lowerBound])
                let length = Int(head.headers["content-length"] ?? "0") ?? -1
                let body = request[end.upperBound...]
                if length < 0 || end.upperBound + length > Self.maxRequestSize {
                    return self.respond(on: connection, status: "413 Content Too Large", page: "That’s more than PuggleDB expected.")
                }
                if body.count >= length {
                    return self.answer(head, body: Data(body.prefix(length)), on: connection)
                }
            }
            if error != nil || isComplete || request.count > Self.maxRequestSize {
                connection.cancel()
            } else {
                self.read(connection, buffered: request)
            }
        }
    }

    private struct Head {
        var method = ""
        var target = ""
        /// Header names in lower case.
        var headers: [String: String] = [:]
    }

    private static func head(_ bytes: Data) -> Head {
        // Bytes, not Characters: Swift reads "\r\n" as one Character.
        let lines = bytes.split(separator: UInt8(ascii: "\n")).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        var head = Head()
        let requestLine = lines.first?.split(separator: " ") ?? []
        if requestLine.count == 3 {
            head.method = String(requestLine[0]).uppercased()
            head.target = String(requestLine[1])
        }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            head.headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return head
    }

    /// Answers one request: what the sign-in waits for ends the wait; anything else gets an answer and changes nothing.
    private func answer(_ head: Head, body: Data, on connection: NWConnection) {
        guard let components = URLComponents(string: "http://localhost" + head.target) else {
            return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let origin = head.headers["origin"]
        let waiting = !isStopped && received == nil && failure == nil
        switch expected {
        case .token(let accountOrigin):
            switch head.method {
            case "OPTIONS":
                // A page asks whether it may POST the token: only the account's own may, with only a Content-Type.
                guard let origin, Self.origin(origin, matches: accountOrigin), head.headers["access-control-request-method"]?.uppercased() == "POST",
                      Self.asksOnlyForContentType(head.headers["access-control-request-headers"]) else {
                    return respond(on: connection, status: "403 Forbidden", page: "This page may not sign in to PuggleDB.")
                }
                respond(on: connection, status: "200 OK", headers: [
                    ("Access-Control-Allow-Methods", "POST"), ("Access-Control-Allow-Headers", "Content-Type"), ("Access-Control-Max-Age", "86400"),
                    ("Access-Control-Allow-Origin", origin), ("Vary", "Origin"),
                ], body: Data(), contentType: nil)
            case "GET":
                guard let token = value("token"), !token.isEmpty else {
                    return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
                }
                guard origin == nil || origin == "null" else {
                    return respond(on: connection, status: "403 Forbidden", page: "This page may not sign in to PuggleDB.")
                }
                guard waiting else {
                    return respond(on: connection, status: "410 Gone", page: "This sign-in has already ended. You can close this window.")
                }
                respond(on: connection, status: "200 OK", page: "You’re signed in to Snowflake. You can close this window and go back to PuggleDB.")
                deliver(Received(token: token))
            case "POST":
                guard let origin, Self.origin(origin, matches: accountOrigin) else {
                    return respond(on: connection, status: "403 Forbidden", page: "This page may not sign in to PuggleDB.")
                }
                guard let posted = Self.postedToken(body, contentType: head.headers["content-type"]) else {
                    return respond(on: connection, status: "400 Bad Request", page: "The sign-in’s token is missing.")
                }
                guard waiting else {
                    return respond(on: connection, status: "410 Gone", page: "This sign-in has already ended. You can close this window.")
                }
                let reply = (try? JSONSerialization.data(withJSONObject: ["consent": posted.consents])) ?? Data()
                respond(on: connection, status: "200 OK", headers: [("Access-Control-Allow-Origin", origin), ("Vary", "Accept-Encoding, Origin")], body: reply,
                        contentType: "application/json")
                deliver(posted)
            default:
                respond(on: connection, status: "405 Method Not Allowed", page: "There’s nothing here.")
            }
        case .code(let state, let path):
            guard head.method == "GET", components.path == path || (path == "/" && components.path.isEmpty) else {
                return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
            }
            guard waiting else {
                return respond(on: connection, status: "410 Gone", page: "This sign-in has already ended. You can close this window.")
            }
            guard let given = value("state"), Self.constantTimeEqual(given, state) else {
                return respond(on: connection, status: "400 Bad Request", page: "This sign-in link has expired. Sign in again from PuggleDB.")
            }
            let redirect = Received(code: value("code"), error: value("error"), errorDescription: value("error_description"))
            if redirect.code?.isEmpty == false, redirect.error == nil {
                respond(on: connection, status: "200 OK", page: "You’re signed in. You can close this window and go back to PuggleDB.")
            } else {
                respond(on: connection, status: "200 OK", page: "The sign-in didn’t work. You can close this window; PuggleDB says why.")
            }
            deliver(redirect)
        }
    }

    /// Ends the wait with what the browser brought, and stops taking connections.
    private func deliver(_ value: Received) {
        received = value
        waiter?.resume(returning: value)
        waiter = nil
        listener?.cancel()
        listener = nil
    }

    private func respond(on connection: NWConnection, status: String, page message: String) {
        let page = """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8"><title>PuggleDB</title>
            <style>body{font:16px -apple-system,sans-serif;margin:4em auto;max-width:32em;padding:0 1em}</style></head>
            <body><p>\(Self.escapedHTML(message))</p></body></html>
            """
        respond(on: connection, status: status, headers: [], body: Data(page.utf8), contentType: "text/html; charset=utf-8")
    }

    private func respond(on connection: NWConnection, status: String, headers: [(String, String)], body: Data, contentType: String?) {
        var head = "HTTP/1.1 \(status)\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: Checks

    /// Whether a page's `Origin` is the account's own address: the same scheme, host (in any case) and port, and nothing
    /// else.
    static func origin(_ origin: String, matches account: URL?) -> Bool {
        guard let account, let components = URLComponents(string: origin), let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), components.user == nil, components.password == nil,
              components.path.isEmpty || components.path == "/", components.query == nil, components.fragment == nil,
              scheme == account.scheme?.lowercased(), host == account.host?.lowercased() else { return false }
        func port(_ given: Int?, scheme: String) -> Int { given ?? (scheme == "https" ? 443 : 80) }
        return port(components.port, scheme: scheme) == port(account.port, scheme: scheme)
    }

    /// Whether a preflight asks to send no header but Content-Type.
    private static func asksOnlyForContentType(_ requested: String?) -> Bool {
        guard let requested else { return true }
        return requested.split(separator: ",").allSatisfy { $0.trimmingCharacters(in: .whitespaces).lowercased() == "content-type" }
    }

    /// The token a page POSTed: JSON `{"token": …, "consent": …}` or a form's `token=…`.
    private static func postedToken(_ body: Data, contentType: String?) -> Received? {
        if contentType?.lowercased().contains("json") == true || body.first == UInt8(ascii: "{") {
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let token = object["token"] as? String, !token.isEmpty else {
                return nil
            }
            return Received(token: token, consents: object["consent"] as? Bool ?? true)
        }
        var fields: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (text: Substring) in text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(text) }
            fields[decode(parts[0])] = parts.count > 1 ? decode(parts[1]) : ""
        }
        guard let token = fields["token"], !token.isEmpty else { return nil }
        return Received(token: token, consents: fields["consent"].map { $0.lowercased() != "false" } ?? true)
    }

    private static func escapedHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Compares without stopping at the first difference, so timing doesn't reveal the state.
    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
