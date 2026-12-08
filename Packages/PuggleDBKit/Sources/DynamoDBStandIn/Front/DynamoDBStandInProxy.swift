import Foundation
import Network
import os
import PuggleDBKit

/// The stand-in's HTTPS proxy on a free port of 127.0.0.1, in front of its TLS listener: a client set to use it reaches
/// the stand-in by AWS's own host names, with TLS checked against the run's CA, and nothing it sends leaves the Mac.
///
/// `CONNECT <host>:443` for a name under AWS's domains (`amazonaws.com`, `amazonaws.com.cn`, `api.aws`,
/// `api.amazonwebservices.com.cn`) or one of the configuration's endpoint hosts opens a tunnel into the TLS listener,
/// which sees the client's own SNI and `Host`; any other name or port gets 403, and any other method 405. With
/// credentials set, a CONNECT without them (`Proxy-Authorization: Basic …`) gets 407. Each CONNECT is recorded as a
/// `proxyConnect` event.
final class DynamoDBStandInProxy: Sendable {
    /// The port it listens on.
    let port: UInt16
    private let listener: NWListener
    private let connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>

    private init(port: UInt16, listener: NWListener, connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>) {
        self.port = port
        self.listener = listener
        self.connections = connections
    }

    /// The domains whose names the proxy takes.
    static let domains = ["amazonaws.com", "amazonaws.com.cn", "api.aws", "api.amazonwebservices.com.cn"]

    /// Whether the proxy tunnels a CONNECT to `host` (a name, no port): under AWS's domains, or one of `endpointHosts`.
    static func admits(_ host: String, endpointHosts: [String]) -> Bool {
        let name = host.lowercased()
        return domains.contains { name.hasSuffix("." + $0) } || endpointHosts.contains { $0.lowercased() == name }
    }

    /// Starts listening; each tunnel goes to 127.0.0.1:`targetPort`.
    static func start(targetPort: UInt16, credentials: String?, endpointHosts: [String], events: DynamoDBStandInEvents) async throws
        -> DynamoDBStandInProxy {
        let parameters = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        let connections = OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>(initialState: [:])
        let queue = DispatchQueue(label: "dynamodb-standin.proxy")
        listener.newConnectionHandler = { client in
            connections.withLock { $0[ObjectIdentifier(client)] = client }
            Task {
                let upstream = await serve(client, queue: queue, targetPort: targetPort, credentials: credentials, endpointHosts: endpointHosts,
                                           events: events, connections: connections)
                client.cancel()
                upstream?.cancel()
                connections.withLock { connections in
                    connections[ObjectIdentifier(client)] = nil
                    if let upstream { connections[ObjectIdentifier(upstream)] = nil }
                }
            }
        }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            @Sendable func finish(_ result: Result<UInt16, any Error>) {
                guard resumed.withLock({ resumed in
                    defer { resumed = true }
                    return !resumed
                }) else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): finish(.failure(error))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return DynamoDBStandInProxy(port: port, listener: listener, connections: connections)
    }

    /// Stops listening and closes every connection and tunnel.
    func stop() {
        listener.cancel()
        for connection in connections.withLock({ Array($0.values) }) { connection.forceCancel() }
    }

    // MARK: One client

    /// Reads the client's CONNECT, answers it, and carries bytes both ways until both sides are done; returns the
    /// connection to the TLS listener it opened, if any.
    private static func serve(_ client: NWConnection, queue: DispatchQueue, targetPort: UInt16, credentials: String?, endpointHosts: [String],
                              events: DynamoDBStandInEvents, connections: OSAllocatedUnfairLock<[ObjectIdentifier: NWConnection]>) async -> NWConnection? {
        client.start(queue: queue)
        let separator: [UInt8] = [13, 10, 13, 10]
        var buffer: [UInt8] = []
        while buffer.firstRange(of: separator) == nil {
            guard buffer.count < 16_384, let more = await receive(client) else { return nil }
            buffer += more
        }
        guard let end = buffer.firstRange(of: separator)?.upperBound else { return nil }
        let head = String(decoding: buffer[..<end], as: UTF8.self)
        let rest = Array(buffer[end...])
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ").map(String.init)
        let target = parts.count > 1 ? parts[1] : ""
        guard parts.first == "CONNECT", parts.count == 3 else {
            events.record(.proxyConnect(host: target, allowed: false))
            _ = await send(client, reply(405, "Method Not Allowed", text: "The stand-in's proxy only tunnels with CONNECT.\n"))
            return nil
        }
        if let credentials {
            let expected = "Basic " + Data(credentials.utf8).base64EncodedString()
            let given = lines.dropFirst().first { $0.lowercased().hasPrefix("proxy-authorization:") }
                .map { String($0.dropFirst("proxy-authorization:".count)).trimmingCharacters(in: .whitespaces) }
            guard given == expected else {
                events.record(.proxyConnect(host: target, allowed: false))
                _ = await send(client, reply(407, "Proxy Authentication Required", headers: ["Proxy-Authenticate: Basic realm=\"dynamodb-standin\""]))
                return nil
            }
        }
        let (host, port) = split(target)
        guard port == 443, admits(host, endpointHosts: endpointHosts) else {
            events.record(.proxyConnect(host: target, allowed: false))
            _ = await send(client, reply(403, "Forbidden", text: "The stand-in's proxy reaches only AWS's own names, on port 443.\n"))
            return nil
        }
        events.record(.proxyConnect(host: target, allowed: true))
        // From a free local port of its own (`LoopbackConnection`), not one the system remembers for this port.
        let upstream = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: targetPort) ?? .https,
                                    using: LoopbackConnection.ownLocalPort(.tcp))
        connections.withLock { $0[ObjectIdentifier(upstream)] = upstream }
        upstream.start(queue: queue)
        guard await send(client, Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) else { return upstream }
        if !rest.isEmpty, !(await send(upstream, rest)) { return upstream }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await pump(from: client, to: upstream) }
            group.addTask { await pump(from: upstream, to: client) }
        }
        return upstream
    }

    /// "host:443" (or "[::1]:443") as its host and port; port 0 when there's none.
    static func split(_ target: String) -> (host: String, port: Int) {
        guard let colon = target.lastIndex(of: ":"), !target.hasSuffix("]") else { return (target, 0) }
        var host = String(target[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host, Int(target[target.index(after: colon)...]) ?? 0)
    }

    /// A reply that ends the exchange: its status line, `headers`, and `text` as a plain-text body.
    private static func reply(_ status: Int, _ reason: String, headers: [String] = [], text: String = "") -> [UInt8] {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for header in headers { head += header + "\r\n" }
        if !text.isEmpty { head += "Content-Type: text/plain\r\n" }
        head += "Content-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n"
        return Array((head + text).utf8)
    }

    /// Carries bytes from `source` to `sink` until `source` is done, then closes `sink`'s sending side.
    private static func pump(from source: NWConnection, to sink: NWConnection) async {
        while let bytes = await receive(source) {
            guard await send(sink, bytes) else { return }
        }
        sink.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// The next bytes from `connection`; nil once it's done or failed.
    private static func receive(_ connection: NWConnection) async -> [UInt8]? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Sends `bytes`; false when the connection failed.
    private static func send(_ connection: NWConnection, _ bytes: [UInt8]) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in continuation.resume(returning: error == nil) })
        }
    }
}
