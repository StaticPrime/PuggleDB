import Foundation
import Testing
@testable import PuggleDBKit

/// PostgreSQL through a real SSH server to servers only it can reach (`PUGGLEDB_LIVE_PG_SSH`).
@Suite("Live: PostgreSQL through SSH tunnels", .enabled(if: PGLiveServers.hasSSH), .inPGTurns, .timeLimit(.minutes(3)))
struct LivePostgresSSHTests {
    private func request(_ uri: String, _ configure: (inout PostgresProfile) -> Void = { _ in }) throws -> PostgresConnectionRequest {
        let server = try #require(PGLiveServers.sshServer())
        var request = try PGLiveServers.request(uri) { profile in
            profile.transport = .ssh
            profile.ssh = SSHSettings(host: server.host, port: server.port, username: server.user)
            configure(&profile)
        }
        request.secrets.sshPassword = server.password
        return request
    }

    private var connector: PostgresClientConnector {
        PostgresClientConnector(appVersion: "0.0.0-tests", sshHostKeys: RecordingHostKeyVerifier())
    }

    @Test("Test Connection opens the tunnel first, then reaches the server behind it")
    func testConnection() async throws {
        let server = try #require(PGLiveServers.sshServer())
        let steps = StepLog()
        let result = try await connector.test(try request(PGLiveServers.sshTargetURI ?? "")) { steps.append($0) }
        #expect(steps.entries.first == ConnectionTestStep(kind: .tunneling, outcome: .running, detail: "Connecting to \(HostAddress(host: server.host, port: server.port).displayString)…"))
        #expect(steps.entries[1].detail.hasPrefix("Signed in to \(server.host) as \(server.user), host key SHA256:"))
        #expect(result.databases.contains("postgres"))
        let target = try PostgresConnectionString.parse(PGLiveServers.sshTargetURI ?? "").profile.hosts[0]
        #expect(steps.entries.contains { $0.kind == .connecting && $0.outcome == .succeeded && $0.detail.hasPrefix("Connected to \(target.displayString)") })
    }

    @Test("A session's statements, streams, COPY and cancel requests all go through the tunnel, and disconnecting closes it")
    func session() async throws {
        let session = try await connector.connect(try request(PGLiveServers.sshTargetURI ?? ""))
        let connection = try await session.openConnection(to: "postgres")
        let count = LockedValue(0)
        _ = try await connection.stream("SELECT g FROM generate_series(1, 100000) g", parameters: [], batchSize: 2_000, columns: { _ in },
                                        rows: { rows in count.withLock { $0 += rows.count } })
        #expect(count.value == 100_000)
        let data = LockedValue(Data())
        _ = try await connection.copyOut("COPY (SELECT g FROM generate_series(1, 1000) g) TO STDOUT") { chunk in data.withLock { $0.append(chunk) } }
        #expect(String(decoding: data.value, as: UTF8.self).split(separator: "\n").count == 1_000)
        let task = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 { group.addTask { _ = try await session.query("SELECT \(index)", in: "postgres") } }
            try await group.waitForAll()
        }
        let tunnel = try #require((session as? PGClientSession)?.tunnel)
        await session.disconnect()
        #expect(await tunnel.connection.endReason == .closedByClient)
    }

    @Test("TLS through the tunnel checks the server's real name", .enabled(if: PGLiveServers.sshTLSTargetURI != nil && PGLiveServers.tlsCAPath != nil))
    func tls() async throws {
        let ca = try PGLiveServers.ca(PGLiveServers.tlsCAPath)
        let steps = StepLog()
        let result = try await connector.test(try request(PGLiveServers.sshTLSTargetURI ?? "") { profile in
            profile.sslMode = .verifyFull
            profile.tls.caCertificate = ca
        }) { steps.append($0) }
        #expect(result.tlsVersion == "TLS 1.3")
        #expect(steps.entries.contains { $0.detail.hasSuffix("with SCRAM-SHA-256 and channel binding.") })
    }

    @Test("Through a SOCKS5 or HTTP proxy, the proxy carries the SSH connection",
          .enabled(if: PGLiveServers.proxySSHServer != nil && (PGLiveServers.socks != nil || PGLiveServers.httpProxy != nil)))
    func throughProxies() async throws {
        let sshServer = try #require(HostAddress(hostPort: PGLiveServers.proxySSHServer ?? ""))
        for (kind, address) in [(ProxySettings.Kind.socks5, PGLiveServers.socks), (.httpConnect, PGLiveServers.httpProxy)] {
            guard let address, let proxy = HostAddress(hostPort: address) else { continue }
            let result = try await connector.test(try request(PGLiveServers.sshTargetURI ?? "") { profile in
                // A name only the proxy's network knows: the SSH server can only be reached through the proxy.
                profile.ssh?.host = sshServer.host
                profile.ssh?.port = sshServer.effectivePort
                profile.proxy = ProxySettings(kind: kind, host: proxy.host, port: proxy.effectivePort)
            }) { _ in }
            #expect(result.databases.contains("postgres"))
        }
    }

    @Test("A host the SSH server can't reach fails naming it")
    func unreachable() async throws {
        let server = try #require(PGLiveServers.sshServer())
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await connector.connect(try request("postgresql://postgres@no-such-host.invalid:5432/postgres"))
        }
        let name = server.port == SSHSettings.defaultPort ? server.host : HostAddress(host: server.host, port: server.port).displayString
        #expect(error?.errorDescription?.hasPrefix("The SSH server \(name) couldn’t connect to no-such-host.invalid:5432") == true)
    }
}

/// PostgreSQL through real SOCKS5 and HTTP proxies to a server only they can reach (`PUGGLEDB_LIVE_PG_PROXY_TARGET_URI`).
@Suite("Live: PostgreSQL through proxies", .enabled(if: PGLiveServers.proxyTargetURI != nil), .inPGTurns, .timeLimit(.minutes(3)))
struct LivePostgresProxyTests {
    private var uri: String { PGLiveServers.proxyTargetURI ?? "" }

    static var proxies: [(ProxySettings.Kind, String?)] {
        [(.socks5, PGLiveServers.socks), (.socks5, PGLiveServers.socksWithCredentials), (.httpConnect, PGLiveServers.httpProxy),
         (.httpConnect, PGLiveServers.httpProxyWithCredentials)]
    }

    private func request(_ kind: ProxySettings.Kind, _ proxy: LiveProxyTests.ProxyAddress, password: String? = nil,
                         _ configure: (inout PostgresProfile) -> Void = { _ in }) throws -> PostgresConnectionRequest {
        var request = try PGLiveServers.request(uri) { profile in
            profile.proxy = ProxySettings(kind: kind, host: proxy.host.host, port: proxy.host.effectivePort, username: proxy.username)
            configure(&profile)
        }
        request.secrets.proxyPassword = password ?? proxy.password
        return request
    }

    @Test("Without a proxy the server can't be reached at all, so the other tests prove the proxy carried them")
    func unreachableDirectly() async {
        await #expect(throws: DatabaseError.self) { _ = try await PGLiveServers.connect(uri) { $0.connectTimeoutSeconds = 3 } }
    }

    @Test("SOCKS5 and HTTP proxies, with and without credentials, carry sessions, streams and cancel requests")
    func sessions() async throws {
        var tried = 0
        for (kind, address) in Self.proxies {
            guard let proxy = LiveProxyTests.ProxyAddress(address) else { continue }
            tried += 1
            let result = try await PGLiveServers.connector.test(try request(kind, proxy)) { _ in }
            #expect(result.databases.contains("postgres"))
            let session = try await PGLiveServers.connector.connect(try request(kind, proxy))
            let connection = try await session.openConnection(to: "postgres")
            let count = LockedValue(0)
            _ = try await connection.stream("SELECT g FROM generate_series(1, 20000) g", parameters: [], batchSize: 1_000, columns: { _ in },
                                            rows: { rows in count.withLock { $0 += rows.count } })
            #expect(count.value == 20_000)
            let task = Task { try await connection.execute("SELECT pg_sleep(60)") }
            try await Task.sleep(for: .milliseconds(500))
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            #expect(try await connection.query("SELECT 1").rows == [["1"]])
            await connection.close()
            await session.disconnect()
        }
        #expect(tried > 0)
    }

    @Test("A wrong proxy password reads as the proxy refusing it")
    func credentials() async throws {
        if let proxy = LiveProxyTests.ProxyAddress(PGLiveServers.socksWithCredentials) {
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await PGLiveServers.connector.connect(try request(.socks5, proxy, password: "not-the-password"))
            }
            #expect(error?.errorDescription?.contains("the SOCKS5 proxy \(proxy.host.displayString)") == true)
        }
        if let proxy = LiveProxyTests.ProxyAddress(PGLiveServers.httpProxyWithCredentials) {
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await PGLiveServers.connector.connect(try request(.httpConnect, proxy, password: "not-the-password"))
            }
            #expect(error?.errorDescription?.contains("the HTTP proxy \(proxy.host.displayString)") == true)
        }
    }
}
