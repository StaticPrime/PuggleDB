import Foundation
import Network

/// A TCP listener on a free port of 127.0.0.1 that hands each new connection to `accept`, unstarted.
final class StandInListener: Sendable {
    private let listener: NWListener
    /// The port it listens on.
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    /// Starts listening with `parameters` (which should ask for 127.0.0.1) and returns once the port is open. Throws when
    /// it can’t be opened.
    static func start(parameters: NWParameters, label: String, accept: @escaping @Sendable (NWConnection) -> Void) async throws -> StandInListener {
        let listener = try NWListener(using: parameters)
        let once = StandInOnce<UInt16>()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(with: .success(listener.port?.rawValue ?? 0))
                case .failed(let error): once.resume(with: .failure(error))
                case .cancelled: once.resume(with: .failure(StandInConnectionClosed()))
                default: break
                }
            }
            listener.newConnectionHandler = accept
            listener.start(queue: DispatchQueue(label: label))
        }
        return StandInListener(listener: listener, port: port)
    }

    /// Plain TCP on a free port of 127.0.0.1.
    static func tcpParameters() -> NWParameters {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    /// Stops listening; connections already accepted carry on.
    func stop() {
        listener.cancel()
    }
}
