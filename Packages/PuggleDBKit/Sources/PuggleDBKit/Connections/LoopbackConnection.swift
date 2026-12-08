import Foundation
import Network
import os

/// Connections to a port of 127.0.0.1 that each get a free local port of their own.
///
/// Network.framework remembers the local port a connection to an address and port was made from when that connection
/// asked for the port, as an SSH tunnel's connections to its listener do (the listener tells them apart by their source
/// ports). It makes later connections to the same address and port, with the same protocol options, from that local
/// port too, unless they ask for a local endpoint themselves, and forgets after a minute or so. On a busy Mac
/// listeners' ports come and go, so a stand-in's front, a test's server or a relay can be given a port that an SSH
/// tunnel's listener had just before. Every connection to it is then made from the tunnel connection's old port, and
/// while one of them holds that port, or the old connection does in its last 30 seconds, the others are refused with
/// EADDRINUSE. A connection that asks for a local endpoint on 127.0.0.1 with any port is given a free port each time,
/// so the stand-ins and the tests' own clients and relays make their connections to 127.0.0.1 that way.
package enum LoopbackConnection {
    /// `parameters`, asking for a local endpoint with any port on the loopback address when `host` is one, so the
    /// connection gets a free local port of its own. Other hosts are left as they are.
    @discardableResult
    package static func ownLocalPort(_ parameters: NWParameters, to host: NWEndpoint.Host = .ipv4(.loopback)) -> NWParameters {
        switch host {
        case .ipv4(let address) where address.isLoopback:
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        case .ipv6(let address) where address.isLoopback:
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv6(.loopback), port: .any)
        default:
            break
        }
        return parameters
    }

    /// A TCP connection to `port` on 127.0.0.1 with `parameters` (plain TCP unless given), from a free local port of its
    /// own, started on `queue` and ready. Throws the error it fails or is left waiting with (a refused port, say), or
    /// `Timeout` when it isn't ready within `timeout`; the connection is cancelled then.
    package static func connect(to port: UInt16, using parameters: NWParameters = .tcp, queue: DispatchQueue,
                                timeout: Duration = .seconds(30)) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw POSIXError(.EINVAL) }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: ownLocalPort(parameters))
        try await ready(connection, queue: queue, timeout: timeout)
        return connection
    }

    /// Starts `connection` on `queue` and waits until it's ready, as `connect(to:using:queue:timeout:)` does.
    package static func ready(_ connection: NWConnection, queue: DispatchQueue, timeout: Duration) async throws {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: nil)
        let finish: @Sendable (Result<Void, any Error>) -> Void = { result in
            let continuation = waiting.withLock { value in
                defer { value = nil }
                return value
            }
            continuation?.resume(with: result)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiting.withLock { $0 = continuation }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        finish(.success(()))
                    case .failed(let error), .waiting(let error):
                        connection.cancel()
                        finish(.failure(error))
                    case .cancelled:
                        finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                let components = timeout.components
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(components.seconds) * 1_000_000_000 + Int(components.attoseconds / 1_000_000_000))) {
                    guard waiting.withLock({ $0 != nil }) else { return }
                    connection.cancel()
                    finish(.failure(Timeout(seconds: Double(components.seconds))))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// A connection that wasn't ready in time.
    package struct Timeout: Error, CustomStringConvertible {
        package var seconds: Double
        package var description: String { "The connection wasn’t ready within \(Int(seconds)) seconds." }
    }
}
