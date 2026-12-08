import Foundation
import Network
import os
@testable import PuggleDBKit

/// Collects what a connect reports.
final class MySQLProgressRecorder: Sendable {
    private let events = OSAllocatedUnfairLock<[MySQLConnectProgress]>(initialState: [])

    var progress: @Sendable (MySQLConnectProgress) -> Void {
        { [events] event in events.withLock { $0.append(event) } }
    }

    var all: [MySQLConnectProgress] { events.withLock { $0 } }

    /// The longest wait for a waking server it reported.
    var longestWait: Duration? {
        all.compactMap { if case .waitingForServer(let elapsed) = $0 { elapsed } else { nil } }.max()
    }
}

/// Collects Test Connection’s steps, keeping each step’s last report.
final class MySQLStepRecorder: Sendable {
    private let steps = OSAllocatedUnfairLock<[ConnectionTestStep]>(initialState: [])

    var progress: @Sendable (ConnectionTestStep) -> Void {
        { [steps] step in steps.withLock { $0.append(step) } }
    }

    /// Every report, in order.
    var all: [ConnectionTestStep] { steps.withLock { $0 } }

    /// The last report of `kind`.
    func last(_ kind: ConnectionTestStep.Kind) -> ConnectionTestStep? {
        all.last { $0.kind == kind }
    }

    /// Each step’s final outcome, in the order the steps first reported.
    var outcomes: [(ConnectionTestStep.Kind, ConnectionTestStep.Outcome)] {
        var order: [ConnectionTestStep.Kind] = []
        for step in all where !order.contains(step.kind) { order.append(step.kind) }
        return order.compactMap { kind in last(kind).map { (kind, $0.outcome) } }
    }
}

enum MySQLClientTestSupport {
    /// Waits until `condition` holds, checking every 50 ms, for up to `limit`; returns whether it held.
    static func eventually(within limit: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    /// The connect timeout of tests where it has to run out on what follows the sign-in, a profile's init statement: room
    /// for the sign-in, which with thousands of tests starting at once on a busy Mac has taken longer than ten seconds.
    static let connectTimeoutPastSignInSeconds = 20

    /// The connect timeout of the tests where a paused instance holds the greeting (`wakingGreetingDelay`). Each sign-in
    /// has it too, the session's own connection's included, and with thousands of tests starting at once on a busy Mac
    /// a sign-in has taken longer than ten seconds.
    static let wakingConnectTimeoutSeconds = 20
    /// How long a waking instance holds the greeting in those tests: past the connect timeout, so a greeting limit cut
    /// to the connect timeout fails, and past the three seconds after which the wait is reported.
    static let wakingGreetingDelay = Duration.milliseconds(21_500)

    /// The test AWS keys the Aurora stand-in and the scripted server know.
    static let keys = AWSCredentials(accessKeyID: "AKIAPUGGLEDBTEST0001", secretAccessKey: "PuggleDBTestSecretAccessKey0000000000001")

    /// A fake cluster endpoint, under AWS’s domain (so the test map must send it somewhere).
    static let clusterHost = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"
}

/// Carries an SSH tunnel channel’s bytes to a port on 127.0.0.1 and back, connecting as soon as the channel opens:
/// a MySQL server speaks first, so the bridge can’t wait for the client’s bytes.
final class MySQLBridgeTarget: SSHTestTarget, @unchecked Sendable {
    private let port: UInt16
    private let lock = NSLock()
    private var connection: NWConnection?

    init(port: UInt16) {
        self.port = port
    }

    func opened(reply: @escaping @Sendable ([UInt8]) async -> Void) async {
        _ = connect(reply)
    }

    func received(_ bytes: [UInt8], reply: @escaping @Sendable ([UInt8]) async -> Void) async {
        connect(reply).send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func connect(_ reply: @escaping @Sendable ([UInt8]) async -> Void) -> NWConnection {
        lock.withLock {
            if let connection { return connection }
            // From a free local port of its own, so a port an SSH tunnel's connection asked for can't refuse it.
            let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any, using: LoopbackConnection.ownLocalPort(.tcp))
            connection.start(queue: DispatchQueue(label: "MySQLBridgeTarget"))
            self.connection = connection
            Self.pump(connection, reply)
            return connection
        }
    }

    private static func pump(_ connection: NWConnection, _ reply: @escaping @Sendable ([UInt8]) async -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            guard let data, !data.isEmpty else {
                if !isComplete, error == nil { pump(connection, reply) }
                return
            }
            Task {
                await reply([UInt8](data))
                pump(connection, reply)
            }
        }
    }
}

/// A TCP server in the test’s process that isn’t MySQL’s, on a free port of 127.0.0.1: it takes connections and says
/// nothing, sends a few bytes and closes, or answers what it’s sent.
final class MySQLRawServer: Sendable {
    enum Behavior: Sendable {
        /// Keeps the connection, without a word.
        case silent
        /// Sends these bytes (none at all, perhaps), then closes the connection in order (a FIN, not a reset).
        case closes(after: [UInt8])
        /// Sends these bytes once the client has sent something, and keeps the connection.
        case answers([UInt8])
    }

    let port: UInt16
    private let listener: NWListener
    private let connections: OSAllocatedUnfairLock<[NWConnection]>
    private let receivedBytes: OSAllocatedUnfairLock<[[UInt8]]>

    /// What each connection sent first, for `answers`.
    var received: [[UInt8]] { receivedBytes.withLock { $0 } }

    private init(listener: NWListener, port: UInt16, connections: OSAllocatedUnfairLock<[NWConnection]>, received: OSAllocatedUnfairLock<[[UInt8]]>) {
        self.listener = listener
        self.port = port
        self.connections = connections
        self.receivedBytes = received
    }

    static func start(_ behavior: Behavior) async throws -> MySQLRawServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        let received = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])
        listener.newConnectionHandler = { connection in
            connections.withLock { $0.append(connection) }
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                switch behavior {
                case .silent:
                    break
                case .closes(let bytes):
                    connection.send(content: bytes.isEmpty ? nil : Data(bytes), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                case .answers(let bytes):
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                        guard let data, !data.isEmpty else { return }
                        received.withLock { $0.append([UInt8](data)) }
                        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
                    }
                }
            }
            connection.start(queue: DispatchQueue(label: "MySQLRawServer"))
        }
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.start(queue: DispatchQueue(label: "MySQLRawServer.listener"))
        }
        return MySQLRawServer(listener: listener, port: port, connections: connections, received: received)
    }

    func stop() {
        listener.cancel()
        for connection in connections.withLock({ $0 }) { connection.forceCancel() }
    }
}

/// Carries connections to one port of 127.0.0.1 on to others, as a name or a load balancer that spreads connections over
/// several servers does: the first to `routes[0]`, the second to `routes[1]`… and all the later ones to the last.
final class MySQLSpreadingRelay: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let connections: OSAllocatedUnfairLock<[NWConnection]>
    private let accepted: OSAllocatedUnfairLock<Int>

    /// How many connections it has carried.
    var count: Int { accepted.withLock { $0 } }

    private init(listener: NWListener, port: UInt16, connections: OSAllocatedUnfairLock<[NWConnection]>, accepted: OSAllocatedUnfairLock<Int>) {
        self.listener = listener
        self.port = port
        self.connections = connections
        self.accepted = accepted
    }

    static func start(routes: [UInt16]) async throws -> MySQLSpreadingRelay {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        let accepted = OSAllocatedUnfairLock(initialState: 0)
        listener.newConnectionHandler = { client in
            let index = accepted.withLock { count -> Int in
                count += 1
                return count - 1
            }
            let server = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: routes[min(index, routes.count - 1)]) ?? .any, using: .tcp)
            connections.withLock { $0 += [client, server] }
            client.start(queue: DispatchQueue(label: "MySQLSpreadingRelay.client"))
            server.start(queue: DispatchQueue(label: "MySQLSpreadingRelay.server"))
            pump(from: client, to: server)
            pump(from: server, to: client)
        }
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting = ready.withLock { value -> CheckedContinuation<UInt16, any Error>? in
                    defer { value = nil }
                    return value
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: if let waiting { ready.withLock { $0 = waiting } }
                }
            }
            listener.start(queue: DispatchQueue(label: "MySQLSpreadingRelay.listener"))
        }
        return MySQLSpreadingRelay(listener: listener, port: port, connections: connections, accepted: accepted)
    }

    func stop() {
        listener.cancel()
        for connection in connections.withLock({ $0 }) { connection.forceCancel() }
    }

    private static func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty { destination.send(content: data, completion: .contentProcessed { _ in }) }
            if isComplete || error != nil {
                destination.cancel()
                source.cancel()
                return
            }
            pump(from: source, to: destination)
        }
    }
}
