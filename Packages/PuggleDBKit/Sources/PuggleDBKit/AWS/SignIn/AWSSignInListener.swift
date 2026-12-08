import Foundation
import Network

/// Listens on 127.0.0.1 for the browser coming back from a sign-in, and answers it with a short page saying the window
/// can be closed:
/// - SAML: the identity provider's page posts its response as a form (`SAMLResponse`) to the path its AWS app was set
///   up with (or anything under it): `/redshift/` for Amazon Redshift (`http://localhost:<port>/redshift/`), or the one a
///   connection names;
/// - an authorization code: the identity provider (or IAM Identity Center) sends the code, or the error that came
///   instead, to the redirect address with the sign-in's `state`, in the query of a GET or as a POSTed form
///   (`response_mode=form_post`). Only a request carrying that state counts.
/// Anything else is answered and ignored, so another page can't end the sign-in or slip in a code of its own.
///
/// Those addresses say localhost, as AWS's guides set an identity provider's AWS app up and as Microsoft Entra ID takes
/// plain HTTP only for localhost, and a browser may try ::1 for localhost before 127.0.0.1. So while it listens, it also
/// holds the port on ::1, bound without listening there (Network listens on one of the two only): no other app on this
/// Mac can take the port there to catch the SAML response or code, and a browser that tries ::1 goes on to 127.0.0.1. A
/// port another app holds on either address stops the sign-in with a sentence saying so.
///
/// `@unchecked Sendable`: its mutable state is read and written only on `queue`.
final class AWSSignInListener: @unchecked Sendable {
    /// What the browser brings.
    enum Expected: Sendable {
        /// A SAML response posted to `/redshift/` or below it.
        case samlResponse
        /// A SAML response posted to `path` ("/saml/") or below it.
        case samlPost(path: String)
        /// An authorization code with `state`, at `path` ("/" or "/redshift/").
        case authorizationCode(state: String, path: String)

        /// The path a SAML response is posted under: "/redshift" for `samlResponse`.
        var samlPath: String {
            switch self {
            case .samlResponse: "/redshift"
            case .samlPost(let path): path
            case .authorizationCode(_, let path): path
            }
        }
    }

    /// What the browser brought.
    struct Received: Hashable, Sendable {
        /// The SAML response as posted: base64 text.
        var samlResponse: String?
        var code: String?
        /// The OAuth error that came instead of a code: "access_denied".
        var error: String?
        var errorDescription: String?
    }

    /// The most a request may take, head and body, before the connection is dropped: SAML responses with signatures and
    /// many groups run to tens of kilobytes.
    static let maxRequestSize = 1024 * 1024

    private let queue = DispatchQueue(label: "PuggleDB.AWSSignInListener")
    private let requestedPort: UInt16
    private let expected: Expected
    private var listener: NWListener?
    /// The socket holding the port on ::1 while the listener runs; -1 when none is held.
    private var hold: Int32 = -1
    private var started: CheckedContinuation<UInt16, any Error>?
    private var waiter: CheckedContinuation<Received, any Error>?
    private var received: Received?
    private var failure: (any Error)?
    private var isStopped = false

    /// - Parameters:
    ///   - port: the port the browser comes back to; 0 picks a free one (for tests).
    init(port: UInt16, expecting expected: Expected) {
        requestedPort = port
        self.expected = expected
    }

    deinit {
        if hold >= 0 { close(hold) }
    }

    /// Starts listening on 127.0.0.1 and holds the port on ::1; returns the port. A port another app holds on either
    /// address fails with a sentence; with port 0, another free port is tried instead.
    func start() async throws -> UInt16 {
        var tries = 0
        while true {
            tries += 1
            let port = try await listen()
            switch Self.holdIPv6Loopback(port: port) {
            case .held(let socket):
                queue.async { [self] in
                    if isStopped { close(socket) } else { hold = socket }
                }
                return port
            case .unavailable:
                // This Mac has no ::1 (or won't bind it), so no browser goes there either.
                return port
            case .taken:
                if requestedPort == 0, tries < 5 {
                    queue.async { [self] in
                        listener?.cancel()
                        listener = nil
                    }
                    continue
                }
                stop()
                throw Self.portTaken(port)
            }
        }
    }

    /// What became of holding the port on ::1.
    private enum Hold {
        /// Held by this socket.
        case held(Int32)
        /// Another socket has it.
        case taken
        /// This Mac has no ::1, or wouldn't bind it.
        case unavailable
    }

    /// Binds a socket to `port` of ::1 without listening on it, so no other app can take the port there while it's held,
    /// and a connection to it goes nowhere.
    private static func holdIPv6Loopback(port: UInt16) -> Hold {
        let socket = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { return .unavailable }
        var on: Int32 = 1
        _ = setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        address.sin6_addr = in6addr_loopback
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 }
        }
        guard bound else {
            let code = errno
            close(socket)
            return code == EADDRINUSE ? .taken : .unavailable
        }
        return .held(socket)
    }

    /// Starts the listener on 127.0.0.1; returns its port.
    private func listen() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
            throw AWSSignInError.configuration("\(requestedPort) isn’t a port the browser can come back to.")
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
            self?.fail(AWSSignInError(.timedOut, "The sign-in in the browser didn’t finish within \(timeout.wholeMinutesText). Sign in again."))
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
            releaseHold()
            started?.resume(throwing: CancellationError())
            started = nil
            waiter?.resume(throwing: CancellationError())
            waiter = nil
        }
    }

    private static func listenerFailed(_ reason: String) -> AWSSignInError {
        AWSSignInError.configuration("PuggleDB couldn’t listen on this Mac for the browser to come back: \(reason)")
    }

    private static func portTaken(_ port: UInt16) -> AWSSignInError {
        AWSSignInError.configuration("Port \(port) on this Mac is taken by another app, so the browser can’t come back to PuggleDB there. Quit that app, or use another port for the sign-in; the identity provider must send the browser back to that port too.")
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
            let failure = busy ? Self.portTaken(requestedPort) : Self.listenerFailed(error.localizedDescription)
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
                let head = Self.head(request[request.startIndex..<end.lowerBound])
                let length = Int(head.headers["content-length"] ?? "0") ?? -1
                let bodyStart = end.upperBound
                if length < 0 || bodyStart - request.startIndex + length > Self.maxRequestSize {
                    return self.respond(on: connection, status: "413 Content Too Large", page: "That’s more than PuggleDB expected.")
                }
                if request.endIndex - bodyStart >= length {
                    return self.answer(head, body: Data(request[bodyStart..<bodyStart + length]), on: connection)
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
        let lines = bytes.split(separator: UInt8(ascii: "\n")).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        }
        var head = Head()
        let requestLine = lines.first?.split(separator: " ") ?? []
        if requestLine.count == 3 {
            head.method = String(requestLine[0]).uppercased()
            head.target = String(requestLine[1])
        }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            head.headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return head
    }

    /// Answers one request: what the sign-in waits for ends the wait; anything else gets an answer and changes nothing.
    private func answer(_ head: Head, body: Data, on connection: NWConnection) {
        guard head.target.hasPrefix("/"), let components = URLComponents(string: "http://localhost" + head.target) else {
            return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
        }
        let waiting = !isStopped && received == nil && failure == nil
        let path = components.path.isEmpty ? "/" : components.path
        switch expected {
        case .samlResponse, .samlPost:
            guard Self.isUnder(path, expected.samlPath) else {
                return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
            }
            guard head.method == "POST" else {
                return respond(on: connection, status: "405 Method Not Allowed", page: "There’s nothing here.")
            }
            let fields = Self.formFields(body)
            guard let response = fields["SAMLResponse"], !response.isEmpty else {
                return respond(on: connection, status: "400 Bad Request", page: "The identity provider’s answer had no SAML response in it.")
            }
            guard waiting else {
                return respond(on: connection, status: "410 Gone", page: "This sign-in has already ended. You can close this window.")
            }
            respond(on: connection, status: "200 OK", page: "PuggleDB has the sign-in. You can close this window and go back to PuggleDB.")
            deliver(Received(samlResponse: response))
        case .authorizationCode(let state, let expectedPath):
            guard Self.samePath(path, expectedPath) else {
                return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
            }
            let fields: [String: String]
            switch head.method {
            case "GET": fields = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
            case "POST": fields = Self.formFields(body)
            default: return respond(on: connection, status: "405 Method Not Allowed", page: "There’s nothing here.")
            }
            guard fields["code"] != nil || fields["error"] != nil else {
                return respond(on: connection, status: "404 Not Found", page: "There’s nothing here.")
            }
            guard waiting else {
                return respond(on: connection, status: "410 Gone", page: "This sign-in has already ended. You can close this window.")
            }
            guard let given = fields["state"], Self.constantTimeEqual(given, state) else {
                return respond(on: connection, status: "400 Bad Request", page: "This sign-in link has expired. Sign in again from PuggleDB.")
            }
            let redirect = Received(code: fields["code"].flatMap { $0.isEmpty ? nil : $0 }, error: fields["error"].flatMap { $0.isEmpty ? nil : $0 },
                                    errorDescription: fields["error_description"])
            if redirect.code != nil, redirect.error == nil {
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
        releaseHold()
    }

    /// Lets the port on ::1 go.
    private func releaseHold() {
        guard hold >= 0 else { return }
        close(hold)
        hold = -1
    }

    private func respond(on connection: NWConnection, status: String, page message: String) {
        let page = """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8"><title>PuggleDB</title>
            <style>body{font:16px -apple-system,sans-serif;margin:4em auto;max-width:32em;padding:0 1em}</style></head>
            <body><p>\(Self.escapedHTML(message))</p></body></html>
            """
        let body = Data(page.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: Reading

    /// The fields of a form (`application/x-www-form-urlencoded`): `+` is a space, and the rest is percent-decoded. The
    /// first of a repeated name counts.
    static func formFields(_ body: Data) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (text: Substring) in
                let spaced = text.replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            let name = decode(parts[0])
            guard fields[name] == nil else { continue }
            fields[name] = parts.count > 1 ? decode(parts[1]) : ""
        }
        return fields
    }

    /// Whether `path` is `base` or below it, a final slash aside: "/saml", "/saml/" and "/saml/x" are under "/saml/".
    static func isUnder(_ path: String, _ base: String) -> Bool {
        var base = base
        while base.count > 1, base.hasSuffix("/") { base.removeLast() }
        if !base.hasPrefix("/") { base = "/" + base }
        return base == "/" || path == base || path.hasPrefix(base + "/")
    }

    /// Whether two paths are the same, a final slash aside.
    private static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        func trimmed(_ path: String) -> String {
            var path = path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return path.isEmpty ? "/" : path
        }
        return trimmed(lhs) == trimmed(rhs)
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
