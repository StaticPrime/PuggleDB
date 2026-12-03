import Foundation
import Network
import os

/// The bytes an SSH connection runs over: TCP to the SSH server (`SSHNetworkStream`), or an in-memory pipe in tests.
/// Sends are queued in order and never block; a failed send surfaces at the next receive.
protocol SSHByteStream: AnyObject, Sendable {
    /// Queues `bytes` to send after everything queued before.
    func send(_ bytes: [UInt8])
    /// The next bytes received. Throws `DatabaseError` (naming the server) when the stream failed or closed.
    func receive() async throws -> [UInt8]
    /// Returns once fewer than `limit` queued bytes are still waiting to go out, or the stream has closed.
    func waitForSendCapacity(limit: Int) async
    /// Closes at once; receives in flight fail. Safe to call more than once.
    func close()
    /// Sends what's queued (a DISCONNECT), then closes; receives in flight fail.
    func closeAfterSending()
}

/// TCP to an SSH server through Network.framework, directly or through a proxy. TCP_NODELAY is on, since SSH's
/// small packets (window adjustments, keepalives) shouldn't wait.
final class SSHNetworkStream: SSHByteStream {
    /// Receives read at most this much at once.
    static let receiveChunk = 256 * 1024

    /// "the SSH server bastion.example.com:22", for errors, and the same starting a sentence.
    let place: String
    private var subject: String { place.prefix(1).uppercased() + place.dropFirst() }
    private let connection: NWConnection
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var queued = 0
        var failure: DatabaseError?
        var waiters: [(limit: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var isClosed = false
    }

    private init(connection: NWConnection, place: String) {
        self.connection = connection
        self.place = place
    }

    deinit {
        connection.forceCancel()
    }

    /// Connects to `host:port` within `timeout`, through `proxy` when there is one. With `ownSOCKS`, a SOCKS5 proxy’s
    /// handshake is PuggleDB’s own (`SOCKS5Handshake`), which keeps the server’s version line when it follows the
    /// proxy’s reply at once, as Network.framework’s handshake sometimes doesn’t.
    static func open(host: String, port: Int, proxy: ProxyOptions?, timeout: Duration?, ownSOCKS: Bool = false) async throws -> SSHNetworkStream {
        try Task.checkCancellation()
        let address = HostAddress(host: host, port: port)
        let place = "the SSH server \(address.displayString)"
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DatabaseError.configuration(message: "\(port) isn’t a valid port for the SSH server \(host). Use a number from 1 to 65535.")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = NetworkTransport.keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        if let timeout {
            tcp.connectionTimeout = max(1, Int(timeout.inSeconds.rounded(.up)))
        }
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let connection: NWConnection
        var socks: SOCKS5Handshake?
        if ownSOCKS, let proxy, proxy.kind == .socks5 {
            let handshake = SOCKS5Handshake(target: address, proxy: proxy)
            handshake.install(in: parameters)
            socks = handshake
            connection = NWConnection(to: handshake.endpoint, using: parameters)
        } else {
            proxy?.apply(to: parameters)
            connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        }
        let queue = DispatchQueue(label: "PuggleDB.ssh")
        do {
            try await NetworkTransport.start(connection, queue: queue, timeout: timeout)
        } catch {
            if let refusal = socks?.error(place: place) { throw refusal }
            switch error {
            case .cancelled:
                throw CancellationError()
            case .timedOut(let limit):
                throw await NetworkTransport.describeOpenFailure(timeout: limit, place: place, target: HostAddress(host: host, port: port), trustFailure: TrustFailure(),
                                                                proxy: proxy)
            case .network(let failure):
                throw NetworkTransport.describeOpenFailure(failure, place: place, host: host, trustFailure: TrustFailure(), proxy: proxy)
            }
        }
        return SSHNetworkStream(connection: connection, place: place)
    }

    func send(_ bytes: [UInt8]) {
        let count = bytes.count
        let accepted = state.withLock { state -> Bool in
            guard !state.isClosed else { return false }
            state.queued += count
            return true
        }
        guard accepted else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            self?.sent(count, error: error)
        })
    }

    private func sent(_ count: Int, error: NWError?) {
        let place = place
        let ready: [CheckedContinuation<Void, Never>] = state.withLock { state in
            state.queued -= count
            if let error, state.failure == nil {
                state.failure = NetworkTransport.describeTransferFailure(error, place: place, subject: subject)
            }
            let queued = state.queued
            let failed = state.failure != nil
            let ready = state.waiters.filter { queued < $0.limit || failed }
            state.waiters.removeAll { queued < $0.limit || failed }
            return ready.map(\.continuation)
        }
        for waiter in ready { waiter.resume() }
        if error != nil { connection.forceCancel() }
    }

    func receive() async throws -> [UInt8] {
        if let failure = state.withLock({ $0.failure }) { throw failure }
        let place = place, subject = subject
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: Self.receiveChunk) { [weak self] data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: Array(data))
                } else if let failure = self?.state.withLock({ $0.failure }) {
                    continuation.resume(throwing: failure)
                } else if let error {
                    continuation.resume(throwing: NetworkTransport.describeTransferFailure(error, place: place, subject: subject))
                } else if isComplete {
                    continuation.resume(throwing: DatabaseError.connection(message: "\(subject) closed the connection."))
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func waitForSendCapacity(limit: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state -> Bool in
                if state.queued < limit || state.failure != nil || state.isClosed { return true }
                state.waiters.append((limit, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func close() {
        markClosed()
        connection.forceCancel()
    }

    func closeAfterSending() {
        markClosed()
        // Sends are processed in order: once this last, empty one is, the DISCONNECT before it has gone out, and the
        // FIN with it. A peer that never takes the data doesn't hold the connection open for long.
        let connection = connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            connection.forceCancel()
        }
    }

    private func markClosed() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.isClosed = true
            defer { state.waiters = [] }
            return state.waiters.map(\.continuation)
        }
        for waiter in waiters { waiter.resume() }
    }
}
