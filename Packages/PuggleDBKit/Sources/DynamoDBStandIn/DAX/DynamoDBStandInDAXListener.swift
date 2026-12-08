import Foundation
import Network
import os
import PuggleDBKit
import Security

/// One DAX endpoint of the stand-in: a TCP listener on a free port of 127.0.0.1, with TLS when the cluster has it,
/// whose connections each speak DAX's protocol to a `DAXServer`'s node. A cluster has one for its discovery endpoint
/// and one for each node.
///
/// A listener that isn't accepting (its node is rebooting) closes each new connection at once; `closeConnections()`
/// ends the ones it has, as a node that goes away or restarts does.
final class DynamoDBStandInDAXListener: Sendable {
    /// The port it listens on.
    let port: UInt16
    private let listener: NWListener
    private let connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>
    private let accepting: OSAllocatedUnfairLock<Bool>

    private init(listener: NWListener, port: UInt16, connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>,
                 accepting: OSAllocatedUnfairLock<Bool>) {
        self.listener = listener
        self.port = port
        self.connections = connections
        self.accepting = accepting
    }

    /// Starts listening (with TLS showing `identity` when given) and returns once the port is open. Each connection is
    /// served by the server and node `serve` gives at the time; nil closes it. Throws when the port can't be opened.
    static func start(identity: DynamoDBStandInDAXIdentity?, label: String, serve: @escaping @Sendable () -> (DAXServer, DAXEndpoint)?) async throws
        -> DynamoDBStandInDAXListener {
        let connections = OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>(initialState: [:])
        let accepting = OSAllocatedUnfairLock(initialState: true)
        let queue = DispatchQueue(label: label + ".connections")
        let listener = try NWListener(using: parameters(identity: identity))
        listener.newConnectionHandler = { connection in
            guard accepting.withLock({ $0 }), let (server, node) = serve() else {
                connection.cancel()
                return
            }
            let key = ObjectIdentifier(connection)
            connections.withLock { $0[key] = connection }
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed, .cancelled: connections.withLock { _ = $0.removeValue(forKey: key) }
                default: break
                }
            }
            connection.start(queue: queue)
            let served = server.connection(to: node, output: { bytes in
                connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
            }, close: {
                connection.cancel()
            })
            Task {
                while let chunk = await receive(connection) {
                    await served.receive(chunk)
                }
                connection.cancel()
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ result: Result<UInt16, any Error>) {
                guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): finish(.failure(error))
                case .cancelled: finish(.failure(DynamoDBStandInStartError(message: "The DAX listener \(label) closed while opening.")))
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: label))
        }
        return DynamoDBStandInDAXListener(listener: listener, port: port, connections: connections, accepting: accepting)
    }

    /// The next bytes a connection sent; nil once it's closed.
    private static func receive(_ connection: NWConnection) async -> [UInt8]? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else if isComplete || error != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// TCP (and TLS 1.2 or later showing `identity`) on a free port of 127.0.0.1.
    private static func parameters(identity: DynamoDBStandInDAXIdentity?) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        var tls: NWProtocolTLS.Options?
        if let identity {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            if let secIdentity = sec_identity_create(identity.identity) {
                sec_protocol_options_set_local_identity(options.securityProtocolOptions, secIdentity)
            }
            tls = options
        }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    /// Whether new connections are taken (false while the node restarts).
    func setAccepting(_ isAccepting: Bool) {
        accepting.withLock { $0 = isAccepting }
    }

    /// Ends every connection it has.
    func closeConnections() {
        for connection in connections.withLock({ Array($0.values) }) { connection.forceCancel() }
    }

    /// Stops listening and ends every connection.
    func stop() {
        listener.cancel()
        closeConnections()
    }
}

/// The TLS identity the stand-in's TLS cluster shows: the run's PKCS #12 file read into memory only (never into a
/// keychain), as the HTTP front's TLS listener reads it.
///
/// `@unchecked Sendable`: it holds a `SecIdentity`, an immutable Core Foundation object that the Security framework
/// allows using from any thread, in a `let`.
final class DynamoDBStandInDAXIdentity: @unchecked Sendable {
    let identity: SecIdentity

    private init(identity: SecIdentity) {
        self.identity = identity
    }

    /// Reads the configuration's identity file. Throws a sentence when it can't.
    static func load(_ configuration: DynamoDBStandInConfiguration.Identity) throws -> DynamoDBStandInDAXIdentity {
        let url = URL(fileURLWithPath: (configuration.pkcs12Path as NSString).expandingTildeInPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DynamoDBStandInStartError(message: "The DAX front's identity file \(url.path) couldn't be read: \(error.localizedDescription)")
        }
        guard #available(macOS 15, *) else {
            throw DynamoDBStandInStartError(message: "The DAX front's TLS cluster needs macOS 15 or later, which reads TLS identities into memory.")
        }
        let options: [String: Any] = [kSecImportExportPassphrase as String: configuration.password, kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
            throw DynamoDBStandInStartError(message: "\(url.lastPathComponent) couldn't be opened as a PKCS #12 file (\(reason)).")
        }
        guard let entries = items as? [[String: Any]],
              let entry = entries.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let value = entry[kSecImportItemIdentity as String] as CFTypeRef?,
              CFGetTypeID(value) == SecIdentityGetTypeID() else {
            throw DynamoDBStandInStartError(message: "\(url.lastPathComponent) holds no certificate with its private key.")
        }
        // Checked just above: the value's Core Foundation type is SecIdentity.
        return DynamoDBStandInDAXIdentity(identity: unsafeDowncast(value, to: SecIdentity.self))
    }
}
