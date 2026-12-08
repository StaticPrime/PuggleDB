@testable import AuroraStandIn
import Foundation
import Network
@testable import PuggleDBKit
@testable import RedshiftStandIn
import Testing

/// Connections to 127.0.0.1 that each get a free local port of their own, after another connection to the same port
/// was made from a port it asked for, as an SSH tunnel's connections are.
@Suite("Connections to 127.0.0.1 from a local port of their own", .timeLimit(.minutes(1)))
struct LoopbackConnectionTests {
    /// A listener on a port of 127.0.0.1 that takes every connection and keeps it.
    static func listener() async throws -> (listener: NWListener, port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let accepted = LockedValue<[NWConnection]>([])
        listener.newConnectionHandler = { connection in
            accepted.withLock { $0.append(connection) }
            connection.start(queue: DispatchQueue(label: "LoopbackConnectionTests.accepted"))
        }
        let ready = LockedValue<CheckedContinuation<UInt16, any Error>?>(nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.set(continuation)
            let take: @Sendable () -> CheckedContinuation<UInt16, any Error>? = {
                ready.withLock { value in
                    defer { value = nil }
                    return value
                }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: take()?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): take()?.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "LoopbackConnectionTests.listener"))
        }
        return (listener, port)
    }

    /// A port of 127.0.0.1 no socket holds now.
    static func freePort() throws -> UInt16 {
        try SSHTunnelListener.freePort()
    }

    /// The local port `connection` was made from.
    static func localPort(of connection: NWConnection) -> UInt16? {
        guard case .hostPort(_, let port)? = connection.currentPath?.localEndpoint else { return nil }
        return port.rawValue
    }

    @Test("After a connection to a port was made from a port it asked for, and while it holds that port, connections to the same port are each made from a free port of their own: catches them made from the first one's port and refused with EADDRINUSE")
    func ownPorts() async throws {
        let (target, targetPort) = try await Self.listener()
        defer { target.cancel() }
        let queue = DispatchQueue(label: "LoopbackConnectionTests.client")

        // As an SSH tunnel's connection to its listener: from a port it asks for, with plain TCP's options.
        let asked = try Self.freePort()
        let first = NWParameters.tcp
        first.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: asked)))
        let tunnelled = NWConnection(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: targetPort)), using: first)
        try await LoopbackConnection.ready(tunnelled, queue: queue, timeout: .seconds(20))
        defer { tunnelled.cancel() }
        #expect(Self.localPort(of: tunnelled) == asked)

        var ports: [UInt16] = []
        for _ in 0..<3 {
            let connection = try await LoopbackConnection.connect(to: targetPort, queue: queue, timeout: .seconds(20))
            defer { connection.cancel() }
            ports.append(try #require(Self.localPort(of: connection)))
        }
        #expect(!ports.contains(asked) && Set(ports).count == 3, "\(ports), the first from \(asked)")
    }

    /// A connection to `port` on 127.0.0.1 from a free port it asks for, with `parameters`, as an SSH tunnel's
    /// connection to its listener is made; ready.
    static func fromAskedPort(to port: UInt16, using parameters: NWParameters) async throws -> (connection: NWConnection, asked: UInt16) {
        let asked = try Self.freePort()
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: asked)))
        let connection = NWConnection(host: .ipv4(.loopback), port: try #require(NWEndpoint.Port(rawValue: port)), using: parameters)
        try await LoopbackConnection.ready(connection, queue: DispatchQueue(label: "LoopbackConnectionTests.asked"), timeout: .seconds(20))
        return (connection, asked)
    }

    /// A scripted MySQL server, and a connection to it from a port it asked for, with the options the stand-ins'
    /// connections have (TCP without delay), held while `body` runs.
    static func afterAskedPort(_ body: (_ port: Int, _ asked: UInt16) async throws -> Void) async throws {
        let backend = try await StandInScriptedBackend.start()
        defer { backend.stop() }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let (tunnelled, asked) = try await Self.fromAskedPort(to: UInt16(backend.port), using: NWParameters(tls: nil, tcp: tcp))
        defer { tunnelled.cancel() }
        try await body(backend.port, asked)
    }

    @Test("The Aurora stand-in's connections to 127.0.0.1, its tests' clients' among them, are made from ports of their own after one was made to the same port from a port it asked for: catches them refused with EADDRINUSE")
    func auroraStandIn() async throws {
        try await Self.afterAskedPort { port, asked in
            for _ in 0..<2 {
                let client = try await StandInMySQLClient.open(host: "127.0.0.1", port: port, tls: nil)
                defer { client.close() }
                #expect(!client.greeting.serverVersion.isEmpty, "the first was from \(asked)")
            }
        }
    }

    @Test("The Redshift stand-in's connections to 127.0.0.1, to its backends and its tests' clients', are made from ports of their own after one was made to the same port from a port it asked for: catches them refused with EADDRINUSE")
    func redshiftStandIn() async throws {
        try await Self.afterAskedPort { port, asked in
            for _ in 0..<2 {
                let connection = try await RedshiftStandInNetwork.connect(host: "127.0.0.1", port: port, timeout: 20, label: "LoopbackConnectionTests.redshift")
                defer { connection.cancel() }
                #expect(Self.localPort(of: connection) != asked)
            }
        }
    }

    @Test("Only connections to a loopback address ask for a local endpoint, on that address with any port")
    func onlyLoopback() {
        #expect(LoopbackConnection.ownLocalPort(.tcp).requiredLocalEndpoint == .hostPort(host: .ipv4(.loopback), port: .any))
        #expect(LoopbackConnection.ownLocalPort(.tcp, to: "127.0.0.1").requiredLocalEndpoint == .hostPort(host: .ipv4(.loopback), port: .any))
        #expect(LoopbackConnection.ownLocalPort(.tcp, to: "::1").requiredLocalEndpoint == .hostPort(host: .ipv6(.loopback), port: .any))
        #expect(LoopbackConnection.ownLocalPort(.tcp, to: "localhost").requiredLocalEndpoint == nil)
        #expect(LoopbackConnection.ownLocalPort(.tcp, to: "10.0.0.8").requiredLocalEndpoint == nil)
        #expect(LoopbackConnection.ownLocalPort(.tcp, to: "db.example.com").requiredLocalEndpoint == nil)
    }
}
