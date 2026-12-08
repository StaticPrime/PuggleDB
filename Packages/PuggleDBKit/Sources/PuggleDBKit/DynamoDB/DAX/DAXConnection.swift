import Foundation

/// One connection to a DAX node: the preamble once, then one request at a time, each read to its end.
///
/// Before a request the connection authorizes itself when it hasn't yet, when the keys changed, when its
/// authorization is `DAXAuthorization.lifetime` old, or after the node refused it. An error the node sends leaves the
/// connection usable; a connection that failed, timed out or sent something unreadable is closed.
actor DAXConnection {
    /// "10.0.1.15:8111", for errors.
    let place: String
    private let stream: any DAXByteStream
    private var reader = DAXCBORReader([])
    private var authorization: (accessKeyID: String, sessionToken: String?, at: ContinuousClock.Instant)?
    private(set) var isUsable = true
    /// When the last request ended.
    private(set) var lastUsed = ContinuousClock.now
    /// Turns the request's time into the signature's; tests fix it.
    private let now: @Sendable () -> Date

    private init(stream: any DAXByteStream, place: String, now: @escaping @Sendable () -> Date) {
        self.stream = stream
        self.place = place
        self.now = now
    }

    /// Sends the preamble on a new stream. Throws `DAXTransportError` (`.notSent`).
    static func open(stream: any DAXByteStream, place: String, session: Int64, now: @escaping @Sendable () -> Date = { Date() }) async throws
        -> DAXConnection {
        do {
            try await stream.send(DAXProtocol.preamble(session: session))
        } catch {
            stream.close()
            throw DAXTransportError(kind: .notSent, description: Self.sentence(error), place: place)
        }
        return DAXConnection(stream: stream, place: place, now: now)
    }

    /// Whether the connection can take another request: it's usable, its stream hasn't ended and it hasn't been idle
    /// longer than `idleLimit`.
    func isReusable(idleLimit: Duration) -> Bool {
        isUsable && !stream.hasEnded && ContinuousClock.now - lastUsed < idleLimit
    }

    /// Sends a request, authorizing first when needed, and reads its reply's values within `timeout`. Throws
    /// `DAXServerError` for an error the node sent (the connection stays usable), `DAXTransportError` otherwise.
    func call(_ method: DAXMethod, arguments: [UInt8], credentials: AWSCredentials, region: String, timeout: Duration?) async throws -> [DAXCBORItem] {
        guard isUsable, !stream.hasEnded else {
            isUsable = false
            throw DAXTransportError(kind: .notSent, description: "\(place) closed the connection.", place: place)
        }
        var bytes: [UInt8] = []
        let clock = ContinuousClock.now
        if needsAuthorization(credentials, at: clock) {
            bytes += DAXAuthorization.request(credentials: credentials, region: region, date: now())
            authorization = (credentials.accessKeyID, credentials.sessionToken, clock)
        }
        bytes += DAXProtocol.request(method, arguments: arguments)
        defer { lastUsed = ContinuousClock.now }
        let request = bytes
        guard let timeout else { return try await exchange(request, method: method) }
        let stream = stream
        let place = place
        return try await DAXTimeLimit.run(timeout, onTimeout: { stream.close() }, timedOut: {
            DAXTransportError(kind: .lost, description: "\(place) didn’t answer within \(timeout.wholeSecondsText).", place: place)
        }) {
            try await self.exchange(request, method: method)
        }
    }

    /// Closes the connection.
    func close() {
        isUsable = false
        stream.close()
    }

    private func needsAuthorization(_ credentials: AWSCredentials, at clock: ContinuousClock.Instant) -> Bool {
        guard let authorization else { return true }
        return authorization.accessKeyID != credentials.accessKeyID || authorization.sessionToken != credentials.sessionToken
            || clock - authorization.at >= DAXAuthorization.lifetime
    }

    private func exchange(_ bytes: [UInt8], method: DAXMethod) async throws -> [DAXCBORItem] {
        do {
            try await stream.send(bytes)
        } catch {
            fail()
            throw DAXTransportError(kind: .notSent, description: Self.sentence(error), place: place)
        }
        let status = try await readItem()
        guard let codes = status.array else {
            fail()
            throw DAXTransportError(kind: .unreadable, description: "a reply that doesn’t start with its status", place: place)
        }
        if !codes.isEmpty {
            let numbers = codes.compactMap(\.int)
            let message = try await readItem()
            let details = try await readItem()
            let error = DAXServerError(codes: numbers, message: message, details: details)
            if error.isAuthenticationFailure { authorization = nil }
            throw error
        }
        switch method.replyShape {
        case .none:
            return []
        case .one:
            return [try await readItem()]
        case .batchGet:
            let first = try await readItem()
            if first.isNull { return [first] }
            return [first, try await readItem()]
        case .three:
            return [try await readItem(), try await readItem(), try await readItem()]
        }
    }

    /// The next whole item, receiving more bytes as needed.
    private func readItem() async throws -> DAXCBORItem {
        while true {
            do {
                let item = try reader.read()
                reader.discardRead()
                return item
            } catch .incomplete {
                let more: [UInt8]
                do {
                    more = try await stream.receive()
                } catch is CancellationError {
                    fail()
                    throw CancellationError()
                } catch {
                    fail()
                    throw DAXTransportError(kind: .lost, description: Self.sentence(error), place: place)
                }
                reader.append(more)
            } catch .malformed(let detail) {
                fail()
                throw DAXTransportError(kind: .unreadable, description: detail, place: place)
            }
        }
    }

    private func fail() {
        isUsable = false
        stream.close()
    }

    private static func sentence(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Runs work with a time limit: when the limit passes first, `onTimeout` runs (closing what the work waits on) and
/// `timedOut`'s error is thrown once the work has stopped.
enum DAXTimeLimit {
    static func run<T: Sendable>(_ limit: Duration, onTimeout: @escaping @Sendable () -> Void, timedOut: @escaping @Sendable () -> any Error,
                                 _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let expired = LockedValue(false)
        do {
            return try await withThrowingTaskGroup(of: T?.self) { group in
                group.addTask { try await work() }
                group.addTask {
                    try await Task.sleep(for: limit)
                    expired.set(true)
                    onTimeout()
                    return nil
                }
                defer { group.cancelAll() }
                while let next = try await group.next() {
                    if let value = next { return value }
                }
                throw timedOut()
            }
        } catch {
            if expired.value, !(error is CancellationError) || !Task.isCancelled { throw timedOut() }
            throw error
        }
    }
}
