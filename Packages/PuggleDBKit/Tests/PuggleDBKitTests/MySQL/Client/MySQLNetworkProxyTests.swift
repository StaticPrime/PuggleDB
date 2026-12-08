import Foundation
import Network
import os
import Testing
@testable import PuggleDBKit

/// PuggleDB’s own SOCKS5 handshake (`SOCKS5Handshake`), which MySQL connections and their SSH tunnels use: its messages,
/// and whole sessions through a scripted proxy that sends the server’s greeting in the same write as its own reply, the
/// order in which Network.framework’s SOCKS5 support loses the greeting.
@Suite("MySQL SOCKS5 proxies", .timeLimit(.minutes(1)))
struct MySQLNetworkProxyTests {
    private static func options(user: String = "", password: String? = nil, port: Int = 1080) throws -> ProxyOptions {
        try ProxyOptions(settings: ProxySettings(kind: .socks5, host: "127.0.0.1", port: port, username: user), secrets: ConnectionSecrets(proxyPassword: password))
    }

    @Test("The handshake offers no sign-in, adds a user name and password when there are credentials, and asks for a name, an IPv4 or an IPv6 address as RFC 1928 writes them: catches a malformed request")
    func messages() throws {
        let anonymous = SOCKS5Handshake(target: HostAddress(host: "db.example.test", port: 3306), proxy: try Self.options())
        #expect(anonymous.methodRequest == [5, 1, 0])
        #expect(anonymous.connectRequest == [5, 1, 0, 3, 15] + Array("db.example.test".utf8) + [0x0C, 0xEA])
        let signedIn = SOCKS5Handshake(target: HostAddress(host: "10.1.2.3", port: 13_306), proxy: try Self.options(user: "pug", password: "pass"))
        #expect(signedIn.methodRequest == [5, 2, 0, 2])
        #expect(signedIn.credentialsRequest == [1, 3] + Array("pug".utf8) + [4] + Array("pass".utf8))
        #expect(signedIn.connectRequest == [5, 1, 0, 1, 10, 1, 2, 3, 0x33, 0xFA])
        let six = SOCKS5Handshake(target: HostAddress(host: "::1", port: 3306), proxy: try Self.options())
        #expect(six.connectRequest == [5, 1, 0, 4] + [UInt8](repeating: 0, count: 15) + [1, 0x0C, 0xEA])
    }

    @Test("Each failure reads as a sentence naming the server and the proxy, credentials as the settings’ to fix: catches a raw SOCKS code")
    func sentences() throws {
        let handshake = SOCKS5Handshake(target: HostAddress(host: "db", port: 3306), proxy: try Self.options())
        #expect(handshake.error(place: "db:3306") == nil)
        handshake.record(.refused(5))
        #expect(handshake.error(place: "db:3306") == .connection(message: "Couldn’t reach db:3306 through the SOCKS5 proxy 127.0.0.1:1080: the server refused the proxy’s connection."))
        let needed = SOCKS5Handshake(target: HostAddress(host: "db", port: 3306), proxy: try Self.options())
        needed.record(.credentialsNeeded)
        #expect(needed.error(place: "db:3306") == .configuration(message: "Couldn’t reach db:3306: the SOCKS5 proxy 127.0.0.1:1080 asks for a user name and password. Enter them in the connection’s proxy settings."))
        #expect(needed.isFinished)
        for code in UInt8(1)...9 { #expect(!SOCKS5Handshake.reason(code).isEmpty) }
    }

    @Test("A session goes through a proxy that sends the server’s greeting with its own reply, signing in to the proxy and asking it for the server by name, and so do the side connections that stop statements: catches a greeting lost after the proxy’s reply")
    func sessionThroughProxy() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.respond = { request in
                request.sql == "SELECT SLEEP(30)" ? .delay(.seconds(30), then: .text(["s"], [["0"]])) : .text(["one"], [["1"]])
            }
        }
        defer { server.stop() }
        let proxy = try await ScriptedSOCKSProxy.start(targetPort: server.port, credentials: ("pug", "pass"))
        defer { proxy.stop() }
        let profile = server.profile(host: "db.socks.test") { profile in
            profile.proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port), username: "pug")
        }
        var secrets = server.secrets
        secrets.proxyPassword = "pass"
        let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: secrets)
        #expect(try await session.query("SELECT 1", in: "").rows == [["1"]])
        let running = Task { try await session.query("SELECT SLEEP(30)", in: "") }
        try await Task.sleep(for: .milliseconds(300))
        running.cancel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(server.events.contains { if case .kill = $0 { true } else { false } }, "KILL QUERY went through the proxy")
        await session.disconnect()
        #expect(proxy.requests.allSatisfy { $0 == "db.socks.test:\(server.port)" } && proxy.requests.count >= 2, "\(proxy.requests)")
        #expect(proxy.methods.first == [0, 2])
    }

    @Test("TLS starts above the proxy’s handshake, checking the server under the name the profile gives, many connections at once: catches TLS that stalls or checks the proxy")
    func tlsThroughProxy() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let proxy = try await ScriptedSOCKSProxy.start(targetPort: server.port)
        defer { proxy.stop() }
        let authority = try ScriptedMySQLServer.certificateAuthority()
        let profile = server.profile(host: "localhost", tlsMode: .verifyIdentity) { profile in
            profile.certificateAuthorities = .custom(authority)
            profile.proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port))
        }
        let secrets = server.secrets
        let versions = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: secrets)
                    let version = session.server.tlsVersion
                    _ = try await session.query("SELECT 1", in: "")
                    await session.disconnect()
                    return version
                }
            }
            var versions: [String?] = []
            for try await version in group { versions.append(version) }
            return versions
        }
        #expect(versions.count == 20 && versions.allSatisfy { $0 != nil })
        #expect(proxy.requests.allSatisfy { $0 == "localhost:\(server.port)" })
    }

    @Test("A proxy that wants credentials the profile lacks, refuses the password, or can’t reach the server fails the connect with the proxy’s sentence: catches a proxy refusal shown as a lost connection")
    func refusals() async throws {
        let server = try await ScriptedMySQLServer.start()
        defer { server.stop() }
        let strict = try await ScriptedSOCKSProxy.start(targetPort: server.port, credentials: ("pug", "pass"))
        defer { strict.stop() }
        let unreachable = try await ScriptedSOCKSProxy.start(targetPort: server.port, reply: 4)
        defer { unreachable.stop() }
        func failure(_ proxy: ScriptedSOCKSProxy, user: String = "", password: String? = nil) async -> String? {
            let profile = server.profile(host: "db.socks.test") { profile in
                profile.proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port), username: user)
            }
            var secrets = server.secrets
            secrets.proxyPassword = password
            do {
                let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: secrets)
                await session.disconnect()
                return nil
            } catch {
                return (error as? DatabaseError)?.errorDescription
            }
        }
        let place = "db.socks.test:\(server.port)"
        #expect(await failure(strict) == "Couldn’t reach \(place): the SOCKS5 proxy 127.0.0.1:\(strict.port) asks for a user name and password. Enter them in the connection’s proxy settings.")
        #expect(await failure(strict, user: "pug", password: "wrong") == "Couldn’t reach \(place): the SOCKS5 proxy 127.0.0.1:\(strict.port) refused the user name or password.")
        #expect(await failure(unreachable) == "Couldn’t reach \(place) through the SOCKS5 proxy 127.0.0.1:\(unreachable.port): the proxy can’t reach the host, or couldn’t find its name.")
        #expect(server.signIns.isEmpty, "nothing reached the server")
    }

    /// What connecting through a proxy fails with, and how long it took; a connect still going after 20 seconds is
    /// cancelled.
    private static func failure(through proxy: ProxySettings, timeoutSeconds: Int = 30) async -> (message: String, took: Duration) {
        var profile = MySQLProfile(host: "db.proxy.test", port: 3306, authentication: .password(user: "admin"))
        profile.proxy = proxy
        profile.connectTimeoutSeconds = timeoutSeconds
        let started = ContinuousClock.now
        let connect = Task { [profile] in try await MySQLConnector(appVersion: "test").connect(profile, secrets: ConnectionSecrets(password: "x")) }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { connect.cancel() }
        }
        defer { watchdog.cancel() }
        do {
            let session = try await connect.value
            await session.disconnect()
            return ("connected", started.duration(to: .now))
        } catch {
            return ((error as? DatabaseError)?.errorDescription ?? "\(error)", started.duration(to: .now))
        }
    }

    @Test("A proxy that takes the connection and never answers ends the connect at the connect timeout, SOCKS5 and HTTP alike: catches a connect that waits for good")
    func silentProxies() async throws {
        let silent = try await MySQLRawServer.start(.silent)
        defer { silent.stop() }
        for (kind, sentence) in [(ProxySettings.Kind.httpConnect, "Couldn’t reach db.proxy.test:3306 through the HTTP proxy 127.0.0.1:\(silent.port) within 2 seconds: the server didn’t answer."),
                                 (.socks5, "Couldn’t reach db.proxy.test:3306 through the SOCKS5 proxy 127.0.0.1:\(silent.port) within 2 seconds: the proxy didn’t finish connecting to it.")] {
            let outcome = await Self.failure(through: ProxySettings(kind: kind, host: "127.0.0.1", port: Int(silent.port)), timeoutSeconds: 2)
            #expect(outcome.message == sentence)
            #expect(outcome.took < .seconds(15), "\(kind): \(outcome.took)")
        }
    }

    @Test("An HTTP proxy that answers CONNECT with 407 when the profile has no user name is said to ask for one, which macOS doesn’t say: catches a connect that blames the server for the proxy’s question")
    func httpProxyWantingCredentials() async throws {
        let reply = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"test\"\r\nContent-Length: 0\r\n\r\n"
        let wanting = try await MySQLRawServer.start(.answers(Array(reply.utf8)))
        defer { wanting.stop() }
        let outcome = await Self.failure(through: ProxySettings(kind: .httpConnect, host: "127.0.0.1", port: Int(wanting.port)), timeoutSeconds: 2)
        #expect(outcome.message == "Couldn’t reach db.proxy.test:3306: the HTTP proxy 127.0.0.1:\(wanting.port) asks for a user name and password. Enter them in the connection’s proxy settings.")
        #expect(outcome.took < .seconds(10), "\(outcome.took)")

        // The question itself: only an HTTP proxy is asked, only without a user name, and only 407 counts.
        let target = HostAddress(host: "db.proxy.test", port: 3306)
        func proxy(_ kind: ProxySettings.Kind, _ port: UInt16, user: String = "") throws -> ProxyOptions {
            try ProxyOptions(settings: ProxySettings(kind: kind, host: "127.0.0.1", port: Int(port), username: user),
                             secrets: ConnectionSecrets(proxyPassword: user.isEmpty ? nil : "pass"))
        }
        let asked = wanting.received.count
        // The check answers as soon as the proxy does; the room is for a busy Mac, where its three seconds have run out
        // before the 407 was read. Its time limit is the silent proxy's, below.
        let room = Duration.seconds(30)
        #expect(await NetworkTransport.httpProxyWantsCredentials(try proxy(.httpConnect, wanting.port), target: target, limit: room))
        #expect(wanting.received.dropFirst(asked).first.map { String(decoding: $0, as: UTF8.self) }
            == "CONNECT db.proxy.test:3306 HTTP/1.1\r\nHost: db.proxy.test:3306\r\n\r\n")
        #expect(await NetworkTransport.httpProxyWantsCredentials(try proxy(.httpConnect, wanting.port), target: HostAddress(host: "::1", port: 3306), limit: room))
        #expect(!(await NetworkTransport.httpProxyWantsCredentials(try proxy(.httpConnect, wanting.port, user: "pug"), target: target)))
        #expect(!(await NetworkTransport.httpProxyWantsCredentials(try proxy(.socks5, wanting.port), target: target)))
        let open = try await MySQLRawServer.start(.answers(Array("HTTP/1.1 200 Connection established\r\n\r\n".utf8)))
        defer { open.stop() }
        #expect(!(await NetworkTransport.httpProxyWantsCredentials(try proxy(.httpConnect, open.port), target: target)))
        let silent = try await MySQLRawServer.start(.silent)
        defer { silent.stop() }
        let started = ContinuousClock.now
        #expect(!(await NetworkTransport.httpProxyWantsCredentials(try proxy(.httpConnect, silent.port), target: target, limit: .seconds(1))))
        #expect(started.duration(to: .now) < .seconds(3))
    }

    @Test("A refusal is read from the proxy’s code whatever address comes with it, and from four bytes before a close: catches a refusal shown as an answer that isn’t SOCKS5’s, or waited out")
    func oddRefusals() async throws {
        for reply: [UInt8] in [[5, 5, 0, 0], [5, 5, 0, 0, 0, 0, 0, 0, 0, 0], [5, 5, 0, 9, 1, 2], [5, 5, 0, 1]] {
            let proxy = try await ScriptedSOCKSProxy.start(targetPort: 1, rawReply: reply)
            defer { proxy.stop() }
            let outcome = await Self.failure(through: ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port)), timeoutSeconds: 10)
            #expect(outcome.message == "Couldn’t reach db.proxy.test:3306 through the SOCKS5 proxy 127.0.0.1:\(proxy.port): the server refused the proxy’s connection.", "\(reply)")
            #expect(outcome.took < .seconds(8), "\(reply): \(outcome.took)")
        }
    }

    @Test("A server or a proxy that closes the connection before the greeting, after a SOCKS5 proxy reached it or before, is noticed at once: catches a connect that waits out the greeting’s limit")
    func closesBeforeTheGreeting() async throws {
        let reached = try await ScriptedSOCKSProxy.start(targetPort: 1, rawReply: [5, 0, 0, 1, 127, 0, 0, 1, 0, 1])
        defer { reached.stop() }
        let first = await Self.failure(through: ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(reached.port)))
        #expect(first.message == "db.proxy.test:3306 closed the connection before greeting PuggleDB. Check that a MySQL server is running there: a forwarded port or a load balancer may have nothing behind it.")
        #expect(first.took < .seconds(10), "\(first.took)")
        let closing = try await MySQLRawServer.start(.closes(after: []))
        defer { closing.stop() }
        let second = await Self.failure(through: ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(closing.port)))
        #expect(second.message == "Couldn’t reach db.proxy.test:3306 through the SOCKS5 proxy 127.0.0.1:\(closing.port): the proxy closed the connection.")
        #expect(second.took < .seconds(10), "\(second.took)")
    }
}

/// A SOCKS5 proxy in the test’s process, on a free port of 127.0.0.1, in front of one port of 127.0.0.1: it reads the
/// client’s methods, signs it in when `credentials` are set, reads CONNECT (recording what it asked for), and either
/// refuses with `reply` or connects to `targetPort`, waits for the target’s first bytes and sends them in the same
/// write as its own reply (or, with `waitsForTarget` off, replies at once, for targets that speak second), then carries
/// bytes both ways.
final class ScriptedSOCKSProxy: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let recorded = OSAllocatedUnfairLock<(methods: [[UInt8]], requests: [String])>(initialState: ([], []))

    /// The methods each client offered.
    var methods: [[UInt8]] { recorded.withLock { $0.methods } }
    /// What each CONNECT asked for: "host:port".
    var requests: [String] { recorded.withLock { $0.requests } }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    /// `rawReply` is sent in answer to CONNECT as it is, and the connection closed after it.
    static func start(targetPort: UInt16, credentials: (user: String, password: String)? = nil, reply: UInt8 = 0, rawReply: [UInt8]? = nil,
                      waitsForTarget: Bool = true) async throws -> ScriptedSOCKSProxy {
        let parameters = NWParameters.tcp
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
            listener.start(queue: DispatchQueue(label: "ScriptedSOCKSProxy"))
        }
        let proxy = ScriptedSOCKSProxy(listener: listener, port: port)
        let user = credentials?.user
        let password = credentials?.password
        listener.newConnectionHandler = { [weak proxy] client in
            guard let proxy else { return client.cancel() }
            client.start(queue: DispatchQueue(label: "ScriptedSOCKSProxy.client"))
            Task {
                await proxy.serve(client, targetPort: targetPort, user: user, password: password, reply: reply, rawReply: rawReply, waitsForTarget: waitsForTarget)
            }
        }
        return proxy
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ client: NWConnection, targetPort: UInt16, user: String?, password: String?, reply: UInt8, rawReply: [UInt8]?,
                       waitsForTarget: Bool) async {
        do {
            let hello = try await Self.read(client, 2)
            let methods = try await Self.read(client, Int(hello[1]))
            recorded.withLock { $0.methods.append(methods) }
            if let user, let password {
                guard methods.contains(2) else {
                    try await Self.write(client, [5, 0xFF])
                    return client.cancel()
                }
                try await Self.write(client, [5, 2])
                let head = try await Self.read(client, 2)
                let name = String(decoding: try await Self.read(client, Int(head[1])), as: UTF8.self)
                let length = try await Self.read(client, 1)
                let secret = String(decoding: try await Self.read(client, Int(length[0])), as: UTF8.self)
                guard name == user, secret == password else {
                    try await Self.write(client, [1, 1])
                    return client.cancel()
                }
                try await Self.write(client, [1, 0])
            } else {
                try await Self.write(client, [5, 0])
            }
            let request = try await Self.read(client, 4)
            let host: String
            switch request[3] {
            case 1: host = (try await Self.read(client, 4)).map(String.init).joined(separator: ".")
            case 3: host = String(decoding: try await Self.read(client, Int(try await Self.read(client, 1)[0])), as: UTF8.self)
            default: host = "type \(request[3])"
            }
            let portBytes = try await Self.read(client, 2)
            recorded.withLock { $0.requests.append("\(host):\(Int(portBytes[0]) << 8 | Int(portBytes[1]))") }
            if let rawReply {
                client.send(content: Data(rawReply), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                return
            }
            guard reply == 0 else {
                try await Self.write(client, [5, reply, 0, 1, 0, 0, 0, 0, 0, 0])
                return client.cancel()
            }
            // From a free local port of its own (`LoopbackConnection`), and ready before the reply.
            let target = try await LoopbackConnection.connect(to: targetPort, queue: DispatchQueue(label: "ScriptedSOCKSProxy.target"))
            let first = waitsForTarget ? try await Self.receive(target) : []
            try await Self.write(client, [5, 0, 0, 1, 127, 0, 0, 1, UInt8(targetPort >> 8), UInt8(targetPort & 0xFF)] + first)
            Self.pump(from: client, to: target)
            Self.pump(from: target, to: client)
        } catch {
            client.cancel()
        }
    }

    private static func read(_ connection: NWConnection, _ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
                }
            }
        }
    }

    private static func receive(_ connection: NWConnection) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: [UInt8](data))
                } else {
                    continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET))
                }
            }
        }
    }

    private static func write(_ connection: NWConnection, _ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                destination.cancel()
                source.cancel()
                return
            }
            pump(from: source, to: destination)
        }
    }
}
