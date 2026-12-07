import Foundation

/// One signed-in Snowflake session's requests: each carries its session token; when Snowflake says the token expired
/// (390112) it's renewed with the master token, once for every request waiting on it, and the request is sent again.
/// Statements are numbered (`sequenceId`) in the order they're sent.
actor SnowflakeSessionLink {
    let http: SnowflakeHTTPClient
    let sessionID: String
    private var sessionToken: String
    private var masterToken: String
    private var sequence = 0
    private var renewal: Task<Void, any Error>?
    private var isClosed = false
    /// When the session last sent a request, for the heartbeat.
    private(set) var lastUsed = ContinuousClock.now

    init(http: SnowflakeHTTPClient, login: SnowflakeLoginResult) {
        self.http = http
        sessionID = login.sessionID
        sessionToken = login.sessionToken
        masterToken = login.masterToken
    }

    /// The next statement's number.
    func nextSequenceID() -> Int {
        sequence += 1
        return sequence
    }

    /// Sends a request with the session token (`Accept` as given), renewing the token once when it expired, and decodes
    /// the reply. Requests that only read (`retries`) are sent again, a few times, when Snowflake is busy (429, 503, 504)
    /// or the connection dropped before a reply came. Throws `SnowflakeError` (`.sessionExpired` when the session ended
    /// for good) and `CancellationError`.
    func send<Payload: Decodable & Sendable>(_ type: Payload.Type, _ request: SnowflakeHTTPRequest, accept: String = "application/snowflake",
                                             retries: Bool = false) async throws -> SnowflakeReply<Payload> {
        guard !isClosed else { throw Self.closedError }
        var renewed = false
        var tries = 0
        while true {
            try Task.checkCancellation()
            var authorized = request
            let token = sessionToken
            authorized.headers += [("Authorization", "Snowflake Token=\"\(token)\""), ("Accept", accept)]
            if authorized.body != nil { authorized.headers.append(("Content-Type", "application/json")) }
            lastUsed = .now
            let reply: SnowflakeHTTPReply
            do {
                reply = try await http.send(authorized)
            } catch let error as SnowflakeError where error.reason == .unreachable && retries && tries < 2 {
                tries += 1
                try await Task.sleep(for: .milliseconds(300 * tries))
                continue
            }
            if [429, 503, 504].contains(reply.status), retries, tries < 2 {
                tries += 1
                try await Task.sleep(for: .milliseconds(500 * tries))
                continue
            }
            let decoded = try Self.decode(type, from: reply, during: "running the request")
            if !decoded.success, decoded.codeNumber == SnowflakeReplyCode.sessionExpired, !renewed {
                try await renew(expired: token)
                renewed = true
                continue
            }
            if !decoded.success, let code = decoded.codeNumber, SnowflakeReplyCode.sessionEnded.contains(code) {
                throw SnowflakeError(.sessionExpired, code: code, message: "The Snowflake session ended, so PuggleDB has to sign in again.",
                                     detail: decoded.message.map { "Snowflake said: " + $0 })
            }
            return decoded
        }
    }

    /// Renews the session token with the master token, once for every request that found `expired` had expired.
    private func renew(expired: String) async throws {
        if sessionToken != expired { return }
        if let renewal { return try await renewal.value }
        let task = Task { try await self.performRenewal() }
        renewal = task
        defer { renewal = nil }
        try await task.value
    }

    private func performRenewal() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["oldSessionToken": sessionToken, "requestType": "RENEW"])
        let request = SnowflakeHTTPRequest(method: "POST", path: "/session/token-request",
                                           query: [("requestId", UUID().uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())],
                                           headers: [("Authorization", "Snowflake Token=\"\(masterToken)\""), ("Accept", "application/json"),
                                                     ("Content-Type", "application/json")],
                                           body: body, timeout: 60)
        let reply = try Self.decode(SnowflakeRenewData.self, from: try await http.send(request), during: "renewing the session")
        guard reply.success, let token = reply.data?.sessionToken, !token.isEmpty else {
            throw SnowflakeError(.sessionExpired, code: reply.codeNumber, message: "The Snowflake session ended, so PuggleDB has to sign in again.",
                                 detail: reply.message.map { "Snowflake said: " + $0 })
        }
        sessionToken = token
        if let master = reply.data?.masterToken, !master.isEmpty { masterToken = master }
    }

    /// Keeps the session alive while it's idle (`/session/heartbeat`).
    func heartbeat() async throws {
        let request = SnowflakeHTTPRequest(method: "POST", path: "/session/heartbeat",
                                           query: [("requestId", UUID().uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())],
                                           timeout: 60)
        let reply = try await send(SnowflakeIgnoredData.self, request, accept: "application/json", retries: true)
        if !reply.success {
            throw SnowflakeError(.sessionExpired, code: reply.codeNumber, message: "The Snowflake session ended, so PuggleDB has to sign in again.")
        }
    }

    /// Asks Snowflake to stop the statement sent with `requestID`. Never throws: a statement that already ended has
    /// nothing to stop.
    func abort(requestID: UUID, sql: String) async {
        guard !isClosed, let body = try? JSONSerialization.data(withJSONObject: ["sqlText": sql, "requestId": requestID.uuidString.lowercased()]) else {
            return
        }
        let request = SnowflakeHTTPRequest(method: "POST", path: "/queries/v1/abort-request",
                                           query: [("requestId", UUID().uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())],
                                           body: body, timeout: 30)
        _ = try? await send(SnowflakeIgnoredData.self, request, accept: "application/json", retries: true)
    }

    /// Ends the session (`/session?delete=true`): an open transaction is rolled back. Never throws.
    func close() async {
        guard !isClosed else { return }
        let request = SnowflakeHTTPRequest(method: "POST", path: "/session",
                                           query: [("delete", "true"), ("requestId", UUID().uuidString.lowercased()),
                                                   ("request_guid", UUID().uuidString.lowercased())],
                                           timeout: 10)
        _ = try? await send(SnowflakeIgnoredData.self, request, accept: "application/json")
        isClosed = true
    }

    /// Whether the session was closed.
    var closed: Bool { isClosed }

    static let closedError = SnowflakeError(.sessionExpired, message: "The Snowflake session was closed.")

    /// A reply's JSON, read; a reply that isn't Snowflake's JSON is a sentence with its HTTP status.
    static func decode<Payload: Decodable & Sendable>(_ type: Payload.Type, from reply: SnowflakeHTTPReply, during action: String) throws
        -> SnowflakeReply<Payload> {
        if let decoded = try? JSONDecoder().decode(SnowflakeReply<Payload>.self, from: reply.body), decoded.success || decoded.code != nil || decoded.message != nil {
            return decoded
        }
        let message: String
        switch reply.status {
        case 200..<300:
            message = "Snowflake’s reply while \(action) couldn’t be read."
            throw SnowflakeError(.invalidReply, message: message)
        case 401, 403:
            message = "Snowflake refused the request (HTTP \(reply.status)). The account’s network policy may not allow this Mac’s address, or the session ended."
        case 404:
            message = "Snowflake answered that there’s nothing at that address (HTTP 404). Check the account identifier and the host."
        case 429:
            message = "Snowflake is busy (HTTP 429). Try again in a moment."
        case 500..<600:
            message = "Snowflake couldn’t answer (HTTP \(reply.status)). Try again in a moment."
        default:
            message = "Snowflake answered with HTTP \(reply.status) while \(action)."
        }
        throw SnowflakeError(.unreachable, message: message)
    }
}

/// Lets one run at a time use a connection, in the order they asked. A task cancelled while it waits leaves the line
/// with `CancellationError`.
final class SnowflakeTurns: Sendable {
    private struct State: Sendable {
        var isTaken = false
        var waiters: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextID = 0
    }

    private let state = LockedValue(State())

    func acquire() async throws {
        try Task.checkCancellation()
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let acquired = state.withLock { state -> Bool in
                    if !state.isTaken {
                        state.isTaken = true
                        return true
                    }
                    state.waiters.append((id, continuation))
                    return false
                }
                if acquired {
                    continuation.resume()
                } else if Task.isCancelled {
                    leave(id)
                }
            }
        } onCancel: {
            leave(id)
        }
    }

    private func leave(_ id: Int) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index).continuation
        }
        waiter?.resume(throwing: CancellationError())
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard !state.waiters.isEmpty else {
                state.isTaken = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
