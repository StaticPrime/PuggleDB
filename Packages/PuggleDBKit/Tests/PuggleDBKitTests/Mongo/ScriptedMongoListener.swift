import Foundation
import Network
import Security
import os
@testable import PuggleDBKit

/// A `ScriptedServer` on a port of 127.0.0.1, for tests that go through the network: each connection’s wire messages go
/// to it, over TLS when `tls` says so.
final class ScriptedMongoListener: Sendable {
    /// TLS with the RedisTLS fixture’s certificate, for localhost and redis.test and signed by its `ca.pem`.
    struct TLS: Sendable {
        /// The newest TLS version it takes; nil for the newest the Mac has. Under TLS 1.2 it hands out sessions.
        var maximumVersion: tls_protocol_version_t?
        /// Takes only clients that present a certificate (any one).
        var requiresClientCertificate = false

        func options() throws -> NWProtocolTLS.Options {
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
            if let maximumVersion { sec_protocol_options_set_max_tls_protocol_version(security, maximumVersion) }
            if let identity = sec_identity_create(try RedisTestTLS.identity("server")) { sec_protocol_options_set_local_identity(security, identity) }
            sec_protocol_options_set_tls_resumption_enabled(security, true)
            sec_protocol_options_set_tls_tickets_enabled(security, true)
            if requiresClientCertificate {
                sec_protocol_options_set_peer_authentication_required(security, true)
                sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, DispatchQueue(label: "ScriptedMongoListener.tls"))
            }
            return tls
        }
    }

    let port: UInt16
    let server: ScriptedServer
    private let listener: NWListener
    private let connections = LockedValue<[NWConnection]>([])

    private init(listener: NWListener, port: UInt16, server: ScriptedServer) {
        self.listener = listener
        self.port = port
        self.server = server
    }

    static func start(_ server: ScriptedServer = ScriptedServer(), tls: TLS? = nil) async throws -> ScriptedMongoListener {
        let parameters = NWParameters(tls: try tls?.options(), tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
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
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: DispatchQueue(label: "ScriptedMongoListener"))
        }
        let scripted = ScriptedMongoListener(listener: listener, port: port, server: server)
        listener.newConnectionHandler = { [weak scripted] connection in
            guard let scripted else { return connection.cancel() }
            scripted.serve(connection)
        }
        return scripted
    }

    func stop() {
        listener.cancel()
        for connection in connections.value { connection.forceCancel() }
    }

    private func serve(_ connection: NWConnection) {
        connections.withLock { $0.append(connection) }
        connection.start(queue: DispatchQueue(label: "ScriptedMongoListener.connection"))
        let target = MongoWireTarget(handler: server, address: HostAddress(host: "127.0.0.1", port: Int(port)))
        Task {
            while let bytes = await Self.receive(connection) {
                await target.received(bytes) { reply in
                    connection.send(content: Data(reply), completion: .contentProcessed { _ in })
                }
            }
            connection.cancel()
        }
    }

    /// The next bytes, or nil once the connection has ended.
    private static func receive(_ connection: NWConnection) async -> [UInt8]? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(returning: isComplete || error != nil ? nil : [])
                }
            }
        }
    }
}
