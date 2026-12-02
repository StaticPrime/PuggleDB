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
            let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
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
