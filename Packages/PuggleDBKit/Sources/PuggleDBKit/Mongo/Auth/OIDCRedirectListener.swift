import Foundation
import Network

/// Listens on 127.0.0.1 for the browser coming back from the identity provider (`http://localhost:27097/redirect`),
/// answers it with a page that says how the sign-in went, and hands over the redirect's query. Only a redirect
/// carrying the sign-in's own `state` counts; anything else is answered and ignored, so another page can't end or
/// hijack the sign-in.
///
/// `@unchecked Sendable`: its mutable state is read and written only on `queue`.
final class OIDCRedirectListener: @unchecked Sendable {
    /// The redirect's query: the authorization code, or the provider's error.
    struct Redirect: Hashable, Sendable {
        var code: String?
        var error: String?
        var errorDescription: String?
    }

    static let path = "/redirect"
    /// The most a request's headers may take before the connection is dropped.
    private static let maxRequestSize = 16 * 1024

    private let queue = DispatchQueue(label: "PuggleDB.OIDCRedirectListener")
    private let requestedPort: UInt16
    private let expectedState: String
    /// The path the redirect comes to.
    private let redirectPath: String
    private var listener: NWListener?
    private var started: CheckedContinuation<UInt16, any Error>?
    private var waiter: CheckedContinuation<Redirect, any Error>?
    private var received: Redirect?
    private var failure: (any Error)?
    private var isStopped = false

    /// - Parameters:
    ///   - port: 27097 in the app; 0 picks a free port, for tests.
    ///   - state: the sign-in's `state`, which the redirect must carry.
    ///   - path: the redirect's path: `/redirect` for MongoDB's tools, `/` for an app registered with `http://localhost`.
    init(port: UInt16, state: String, path: String = OIDCRedirectListener.path) {
        requestedPort = port
        expectedState = state
        redirectPath = path
    }

    /// Starts listening; returns the port. A port another app holds fails with `OIDCFlowError.redirectPortInUse`.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        guard let port = NWEndpoint.Port(rawValue: requestedPort) else { throw OIDCFlowError.listenerFailed("port \(requestedPort) isn’t valid") }
        // Only this Mac can reach the listener.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw OIDCFlowError.listenerFailed(error.localizedDescription)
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

    /// Waits for the redirect, at most `timeout`. Cancelling the task stops the listener.
    func redirect(timeout: Duration) async throws -> Redirect {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.fail(OIDCFlowError.timedOut(timeout))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Redirect, any Error>) in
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

    // MARK: On the queue

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            started?.resume(returning: listener?.port?.rawValue ?? requestedPort)
            started = nil
        case .failed(let error), .waiting(let error):
            // Network reports a port another socket holds as EINVAL, and sometimes as EADDRINUSE.
            let busy = error == .posix(.EADDRINUSE) || error == .posix(.EINVAL)
            let failure: OIDCFlowError = busy ? .redirectPortInUse(requestedPort) : .listenerFailed(error.localizedDescription)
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

    private func read(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestSize) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var request = buffered
            if let data { request.append(data) }
            if request.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.answer(request, on: connection)
            } else if error != nil || isComplete || request.count > Self.maxRequestSize {
                connection.cancel()
            } else {
                self.read(connection, buffered: request)
            }
        }
    }

    /// Answers one request: the redirect with the right state ends the wait; anything else gets a page and changes
    /// nothing.
    private func answer(_ request: Data, on connection: NWConnection) {
        // Bytes, not Characters: Swift reads "\r\n" as one Character.
        let lineEnd = request.firstIndex { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") } ?? request.endIndex
        let requestLine = String(decoding: request[..<lineEnd], as: UTF8.self).split(separator: " ")
        guard requestLine.count == 3, requestLine[0] == "GET", let components = URLComponents(string: "http://localhost" + requestLine[1]),
              components.path == redirectPath || (redirectPath == "/" && components.path.isEmpty)
        else {
            return respond(on: connection, status: "404 Not Found", message: "There’s nothing here.")
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard !isStopped, received == nil, failure == nil else {
            return respond(on: connection, status: "410 Gone", message: "This sign-in has already ended. You can close this window.")
        }
        guard let state = value("state"), Self.constantTimeEqual(state, expectedState) else {
            return respond(on: connection, status: "400 Bad Request", message: "This sign-in link has expired. Start signing in again from PuggleDB.")
        }
        let redirect = Redirect(code: value("code"), error: value("error"), errorDescription: value("error_description"))
        if redirect.code != nil, redirect.error == nil {
            respond(on: connection, status: "200 OK", message: "Signed in to PuggleDB. You can close this window.")
        } else {
            respond(on: connection, status: "200 OK", message: "PuggleDB couldn’t sign in. You can close this window.")
        }
        received = redirect
        waiter?.resume(returning: redirect)
        waiter = nil
        listener?.cancel()
        listener = nil
    }

    private func respond(on connection: NWConnection, status: String, message: String) {
        let body = """
            <!doctype html>
            <html lang="en"><head><meta charset="utf-8"><title>PuggleDB</title>
            <style>body{font:16px -apple-system,sans-serif;margin:4em auto;max-width:32em;padding:0 1em}</style></head>
            <body><p>\(Self.escapedHTML(message))</p></body></html>
            """
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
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
