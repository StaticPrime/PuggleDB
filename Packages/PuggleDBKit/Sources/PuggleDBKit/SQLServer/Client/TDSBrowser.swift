import Darwin
import Foundation
import Network
import os

/// The SQL Server Browser ([MC-SQLR]): a service on UDP port 1434 that tells clients which TCP port each named instance
/// of SQL Server listens on, since a named instance usually gets a new port at every restart.
enum TDSBrowser {
    static let defaultPort: UInt16 = 1434
    /// How long one question waits for its answer (MC-SQLR 3.2.2 says a second); a question goes twice, since a UDP
    /// datagram can be lost.
    static let answerTimeout = Duration.seconds(1)
    static let attempts = 2

    /// One instance as the Browser describes it.
    struct Instance: Hashable, Sendable {
        var serverName: String
        var instanceName: String
        var version: String
        /// The TCP port, when TCP is on for the instance.
        var tcpPort: Int?
    }

    /// CLNT_UCAST_INST: 0x04, then the instance’s name and a NUL.
    static func request(instance: String) -> [UInt8] {
        [0x04] + Array(instance.utf8.filter { $0 != 0 }.prefix(32)) + [0]
    }

    /// Reads an SVR_RESP datagram (0x05, its length, then `ServerName;…;InstanceName;…;tcp;1433;;` for each instance).
    /// Throws when it isn’t one.
    static func parse(_ datagram: [UInt8]) throws(TDSProtocolError) -> [Instance] {
        guard datagram.count >= 3, datagram[0] == 0x05 else { throw TDSProtocolError("an answer that isn’t the SQL Server Browser’s") }
        let size = Int(datagram[1]) | Int(datagram[2]) << 8
        guard size == datagram.count - 3 else { throw TDSProtocolError("a SQL Server Browser answer of the wrong length") }
        let text = String(decoding: datagram[3...], as: UTF8.self)
        var instances: [Instance] = []
        for record in text.components(separatedBy: ";;") where !record.isEmpty {
            let parts = record.components(separatedBy: ";")
            var values: [String: String] = [:]
            var index = 0
            while index + 1 < parts.count {
                let key = parts[index].lowercased()
                if values[key] == nil { values[key] = parts[index + 1] }
                index += 2
            }
            guard let name = values["instancename"] else { continue }
            instances.append(Instance(serverName: values["servername"] ?? "", instanceName: name, version: values["version"] ?? "",
                                      tcpPort: values["tcp"].flatMap { Int($0) }.flatMap { (1...65_535).contains($0) ? $0 : nil }))
        }
        return instances
    }

    /// The TCP port of `instance` on `host`: asks the Browser at each of the host’s addresses at once when `parallel`
    /// (MultiSubnetFailover), else at the host, and takes the first answer that names the instance. Throws
    /// `DatabaseError` with a sentence when no answer comes or the instance has no TCP port.
    static func port(of instance: String, host: String, browserPort: UInt16 = defaultPort, parallel: Bool,
                     answerTimeout: Duration = answerTimeout) async throws -> Int {
        let addresses = parallel ? (try? await TDSAddresses.resolve(host)) ?? [host] : [host]
        let found = try await withThrowingTaskGroup(of: Instance?.self) { group -> Instance? in
            for address in addresses {
                group.addTask {
                    try await ask(address, instance: instance, browserPort: browserPort, answerTimeout: answerTimeout)
                }
            }
            defer { group.cancelAll() }
            for try await answer in group {
                if let answer { return answer }
            }
            return nil
        }
        guard let found else {
            throw DatabaseError.connection(
                message: "The SQL Server Browser on \(host) didn’t answer for the instance \(instance): the instance doesn’t exist, the SQL Server Browser isn’t running, or UDP port \(browserPort) is blocked. Enter the instance’s port instead."
            )
        }
        guard let port = found.tcpPort else {
            throw DatabaseError.configuration(
                message: "The instance \(instance) on \(host) doesn’t take TCP connections: turn on TCP/IP for it in SQL Server’s network configuration."
            )
        }
        return port
    }

    /// One address’s answer for `instance`, or nil when none came.
    private static func ask(_ address: String, instance: String, browserPort: UInt16, answerTimeout: Duration) async throws -> Instance? {
        guard let port = NWEndpoint.Port(rawValue: browserPort) else { return nil }
        for _ in 0..<attempts {
            try Task.checkCancellation()
            let datagram = try await exchange(request(instance: instance), host: address, port: port, timeout: answerTimeout)
            guard let datagram, let instances = try? parse(datagram) else { continue }
            if let match = instances.first(where: { $0.instanceName.caseInsensitiveCompare(instance) == .orderedSame }) { return match }
        }
        return nil
    }

    /// Sends one datagram and waits for one back, at most `timeout`; nil when none came or the network refused.
    private static func exchange(_ datagram: [UInt8], host: String, port: NWEndpoint.Port, timeout: Duration) async throws -> [UInt8]? {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        let queue = DispatchQueue(label: "PuggleDB.sqlserver.browser")
        let finish = OSAllocatedUnfairLock<CheckedContinuation<[UInt8]?, Never>?>(initialState: nil)
        @Sendable func resolve(_ value: [UInt8]?) {
            let waiting = finish.withLock { continuation -> CheckedContinuation<[UInt8]?, Never>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
        }
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
                finish.withLock { $0 = continuation }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data(datagram), completion: .contentProcessed { error in
                            if error != nil { resolve(nil) }
                        })
                        connection.receiveMessage { data, _, _, _ in
                            resolve(data.map { [UInt8]($0) })
                        }
                    case .failed, .cancelled:
                        resolve(nil)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout.inSeconds) { resolve(nil) }
            }
        } onCancel: {
            resolve(nil)
        }
        connection.forceCancel()
        try Task.checkCancellation()
        return answer
    }
}

/// Ports the SQL Server Browser gave, per host and instance, for this run of the app. A connection the port refuses, or
/// a server there that isn’t the instance, forgets it, so the next connection asks again.
enum TDSInstancePorts {
    private static let ports = LockedValue<[String: Int]>([:])

    static func key(host: String, instance: String) -> String {
        host.lowercased() + "\\" + instance.lowercased()
    }

    static func port(host: String, instance: String) -> Int? {
        ports.value[key(host: host, instance: instance)]
    }

    static func remember(_ port: Int, host: String, instance: String) {
        ports.withLock { $0[key(host: host, instance: instance)] = port }
    }

    static func forget(host: String, instance: String) {
        ports.withLock { _ = $0.removeValue(forKey: key(host: host, instance: instance)) }
    }
}

/// A host’s addresses, for connecting to each at once (MultiSubnetFailover) and for asking each SQL Server Browser.
enum TDSAddresses {
    /// Every address `host` resolves to, IPv4 ones first (as SQL Server’s clients prefer), as numeric text; a literal
    /// address is itself. The lookup blocks, so it runs off Swift’s shared threads. Throws `DatabaseError` when the name
    /// doesn’t resolve.
    static func resolve(_ host: String) async throws -> [String] {
        if NetworkTransport.isIPAddress(host) { return [host] }
        let found = await BlockingWork.run { () -> [String] in
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var results: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &results) == 0 else { return [] }
            defer { freeaddrinfo(results) }
            var addresses: [(family: Int32, text: String)] = []
            var cursor = results
            while let entry = cursor {
                var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if let address = entry.pointee.ai_addr,
                   getnameinfo(address, entry.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !addresses.contains(where: { $0.text == text }) { addresses.append((entry.pointee.ai_family, text)) }
                }
                cursor = entry.pointee.ai_next
            }
            return addresses.filter { $0.family == AF_INET }.map(\.text) + addresses.filter { $0.family != AF_INET }.map(\.text)
        }
        guard !found.isEmpty else { throw DatabaseError.connection(message: "\(host) couldn’t be found. Check the server’s name.") }
        return found
    }
}
