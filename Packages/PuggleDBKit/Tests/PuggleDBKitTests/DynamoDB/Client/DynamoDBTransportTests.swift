import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// A DynamoDB connection's way to its endpoint, end to end with in-process servers: an SSH tunnel to DynamoDB local on
/// the SSH server, a SOCKS5 proxy to DynamoDB local on a machine only the proxy reaches, and TLS checked by the
/// connection's own settings. Behind each is a scripted endpoint that checks every signature against the `Host` the
/// request came with.
@Suite("DynamoDB transport", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBTransportTests {
    static let keys = AuroraTestSupport.credentials
    static let secrets = ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey)

    /// An endpoint that answers ListTables with one table, taking only `keys`, signed for the host each request names.
    static func endpoint() async throws -> ScriptedAWSEndpoint {
        try await ScriptedAWSEndpoint.start(credentials: [keys], checksSentHost: true) { call in
            call.action == "ListTables" ? AWSReplies.json10(#"{"TableNames":["orders"]}"#) : AWSReplies.json10Error("UnknownOperationException", "")
        }
    }

    /// A profile of `deployment` at `url`, signed with `keys`, trying each request once.
    static func profile(_ deployment: DynamoDBDeployment, _ url: String, tls: TLSSettings = TLSSettings()) -> DynamoDBProfile {
        DynamoDBProfile(name: "Transport", deployment: deployment, region: "us-east-1", endpointURL: url,
                        aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: keys.accessKeyID)), tls: tls, maxAttempts: 1)
    }

    /// Opens a session on `profile`, lists the tables and closes it.
    static func listTables(_ profile: DynamoDBProfile, secrets: ConnectionSecrets = secrets,
                           connector: DynamoDBConnector = DynamoDBConnector()) async throws -> [String] {
        let session = try await connector.connect(profile: profile, secrets: secrets)
        do {
            let names = try await session.client.send(DynamoDBListTablesRequest()).tableNames
            await session.close()
            return names
        } catch {
            await session.close()
            throw error
        }
    }

    @Test("Through an SSH tunnel, DynamoDB local on the SSH server answers requests signed for the address sent; the tunnel closes with the session")
    func sshTunnel() async throws {
        let endpoint = try await Self.endpoint()
        defer { endpoint.stop() }
        let servers = LockedValue<[TestSSHServer]>([])
        let port = endpoint.port
        var behavior = SSHHarness.behavior()
        behavior.targets = { _, target in target == Int(port) ? PGBridgeTarget(port: port) : nil }
        let configured = behavior
        var connector = DynamoDBConnector(sshHostKeys: RecordingHostKeyVerifier())
        connector.sshOptions.openStream = { _, _, _, _ in
            let (server, stream) = TestSSHServer.start(configured)
            servers.withLock { $0.append(server) }
            return stream
        }
        var profile = Self.profile(.local, "http://localhost:\(port)")
        profile.transport = .ssh
        profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy")
        var secrets = Self.secrets
        secrets.sshPassword = SSHHarness.password

        #expect(try await Self.listTables(profile, secrets: secrets, connector: connector) == ["orders"])
        let call = try #require(endpoint.calls.first)
        #expect(call.signatureMatches && call.service == "dynamodb" && call.region == "us-east-1")
        // URLSession goes past its proxy for this Mac's own names, so it's given the front's name for localhost instead,
        // and the request is signed for the name it carries.
        #expect(call.headers["host"] == SnowflakeSSHFront.alias(of: "localhost") + ":\(port)")
        let ssh = try #require(servers.value.first)
        #expect(await ssh.signedInUser == "deploy")
        #expect(await ssh.openedTargets == ["localhost:\(port)"])
        for _ in 0..<100 where await !ssh.disconnectReceived { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await ssh.disconnectReceived)
    }

    @Test("Through a SOCKS5 proxy with a password, DynamoDB local on a machine only the proxy reaches answers; a wrong password gets nothing through")
    func socksProxy() async throws {
        let endpoint = try await Self.endpoint()
        defer { endpoint.stop() }
        let proxy = try await ScriptedSOCKSProxy.start(targetPort: endpoint.port, credentials: ("puggle", "proxy-secret"), waitsForTarget: false)
        defer { proxy.stop() }
        // A name under .invalid resolves nowhere, so only the proxy can take the request there.
        var profile = Self.profile(.local, "http://dynamodb-local.invalid:8000")
        profile.proxy = ProxySettings(kind: .socks5, host: "127.0.0.1", port: Int(proxy.port), username: "puggle")
        var secrets = Self.secrets
        secrets.proxyPassword = "proxy-secret"

        #expect(try await Self.listTables(profile, secrets: secrets) == ["orders"])
        #expect(proxy.requests == ["dynamodb-local.invalid:8000"])
        #expect(proxy.methods.first?.contains(2) == true)
        let call = try #require(endpoint.calls.first)
        #expect(call.signatureMatches && call.headers["host"] == "dynamodb-local.invalid:8000")

        secrets.proxyPassword = "wrong"
        let refused = await #expect(throws: DynamoDBError.self) { _ = try await Self.listTables(profile, secrets: secrets) }
        #expect(refused?.code.hasPrefix(DynamoDBError.ownPrefix) == true)
        #expect(endpoint.calls.count == 1)
    }

    @Test("Over TLS, certificates no trusted CA or another CA signed are refused, saying why; the connection's CA or allowing any lets them in")
    func trust() async throws {
        let endpoint = try await Self.endpoint()
        defer { endpoint.stop() }
        // A relay of its own for each check, so no check can ride on a TLS session another one left.
        func list(_ tls: TLSSettings) async throws -> [String] {
            let relay = try await DynamoDBTestTLSRelay.start(targetPort: endpoint.port)
            defer { relay.stop() }
            return try await Self.listTables(Self.profile(.customEndpoint, "https://localhost:\(relay.port)", tls: tls))
        }

        let untrusted = await #expect(throws: DynamoDBError.self) { _ = try await list(TLSSettings()) }
        #expect(untrusted?.code == DynamoDBError.ownPrefix + "Unreachable")
        #expect(untrusted?.localizedDescription.hasPrefix("PuggleDB couldn’t reach Amazon DynamoDB at localhost: The server’s certificate isn’t "
            + "trusted: it isn’t signed by a certificate authority this Mac trusts.") == true)
        let otherCA = TLSSettings(caCertificate: try RedisTestTLS.ca("other-ca.pem"))
        let otherAuthority = await #expect(throws: DynamoDBError.self) { _ = try await list(otherCA) }
        #expect(otherAuthority?.localizedDescription.contains("it isn’t signed by the CA certificate in the TLS settings") == true)
        #expect(endpoint.calls.isEmpty)

        #expect(try await list(TLSSettings(caCertificate: try RedisTestTLS.ca())) == ["orders"])
        #expect(try await list(TLSSettings(allowsInvalidCertificates: true)) == ["orders"])
        #expect(endpoint.calls.count == 2 && endpoint.calls.allSatisfy(\.signatureMatches))
    }

    @Test("A server that asks for a client certificate gets the connection's own; without one it refuses the connection")
    func clientCertificate() async throws {
        let endpoint = try await Self.endpoint()
        defer { endpoint.stop() }
        let relay = try await DynamoDBTestTLSRelay.start(targetPort: endpoint.port, requiresClientCertificate: true)
        defer { relay.stop() }
        let profile = Self.profile(.customEndpoint, "https://localhost:\(relay.port)", tls: TLSSettings(caCertificate: try RedisTestTLS.ca(),
                                                                                                        usesClientCertificate: true))
        var secrets = Self.secrets
        secrets.clientCertificate = try RedisTestTLS.data("client.p12")
        secrets.clientCertificatePassword = RedisTestTLS.password
        #expect(try await Self.listTables(profile, secrets: secrets) == ["orders"])
        #expect(relay.clientCertificatesPresented >= 1)

        let other = try await DynamoDBTestTLSRelay.start(targetPort: endpoint.port, requiresClientCertificate: true)
        defer { other.stop() }
        let without = Self.profile(.customEndpoint, "https://localhost:\(other.port)", tls: TLSSettings(caCertificate: try RedisTestTLS.ca()))
        await #expect(throws: DynamoDBError.self) { _ = try await Self.listTables(without) }
        #expect(endpoint.calls.count == 1)
    }
}

/// An HTTPS endpoint in front of a plain one: a TLS listener on 127.0.0.1 with the RedisTLS fixture's server certificate
/// (for localhost, signed by its `ca.pem`) that carries each connection's bytes to a port on 127.0.0.1 and back. It keeps
/// no TLS sessions, so every connection's certificate is checked afresh.
final class DynamoDBTestTLSRelay: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let presented: LockedValue<Int>

    private init(listener: NWListener, port: UInt16, presented: LockedValue<Int>) {
        self.listener = listener
        self.port = port
        self.presented = presented
    }

    /// How many connections presented a client certificate.
    var clientCertificatesPresented: Int { presented.value }

    /// A relay to `targetPort` listening on a free port; `requiresClientCertificate` refuses connections without one.
    static func start(targetPort: UInt16, requiresClientCertificate: Bool = false) async throws -> DynamoDBTestTLSRelay {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if let identity = sec_identity_create(try RedisTestTLS.identity("server")) {
            sec_protocol_options_set_local_identity(security, identity)
        }
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        let presented = LockedValue(0)
        if requiresClientCertificate {
            sec_protocol_options_set_peer_authentication_required(security, true)
            sec_protocol_options_set_verify_block(security, { _, _, complete in
                presented.withLock { $0 += 1 }
                complete(true)
            }, DispatchQueue.global())
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "DynamoDBTestTLSRelay")
        listener.newConnectionHandler = { client in
            // From a free local port of its own (`LoopbackConnection`), not one the system remembers for the target.
            let target = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: targetPort) ?? .any,
                                      using: LoopbackConnection.ownLocalPort(.tcp))
            client.start(queue: queue)
            target.start(queue: queue)
            pump(from: client, to: target)
            pump(from: target, to: client)
        }
        let resumed = LockedValue(false)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed.withLock({ done in defer { done = true }; return done }) {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    if !resumed.withLock({ done in defer { done = true }; return done }) { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return DynamoDBTestTLSRelay(listener: listener, port: port, presented: presented)
    }

    func stop() {
        listener.cancel()
    }

    /// Carries `source`'s bytes to `destination` until `source` ends, then ends `destination` once they're sent.
    private static func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                destination.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { _ in destination.cancel() })
                source.cancel()
                return
            }
            pump(from: source, to: destination)
        }
    }
}

/// What a connection says when macOS refuses a certificate that its own TLS settings let through.
@Suite("DynamoDB transport: certificates macOS refuses")
struct DynamoDBSystemTrustTests {
    @Test("A host name refused after the connection's own CA or 'allow invalid certificates' passed it says macOS checks the Mac's trusted CAs too, and how to trust the CA: catches a bare 'A TLS error caused the secure connection to fail' for a VPC endpoint behind a proxy that inspects TLS")
    func namedHosts() throws {
        let name = "vpce-0abc-1234.dynamodb.us-east-1.vpce.amazonaws.com"
        let byCA = try #require(DynamoDBTransport.systemTrustRefusal(.secureConnectionFailed, host: name, ownTrust: .caCertificate))
        #expect(byCA.hasPrefix("macOS refused \(name)’s certificate: PuggleDB checked it against the CA certificate in the TLS settings"))
        #expect(byCA.contains("Keychain Access"))
        let byAny = try #require(DynamoDBTransport.systemTrustRefusal(.serverCertificateUntrusted, host: name, ownTrust: .anyCertificate))
        #expect(byAny.contains("the TLS settings allow invalid certificates"))
    }

    @Test("Nothing is said in its place when the Mac's own trust was used, the error isn't about the certificate, or the host is one macOS leaves to the app (an IP address, a name without a dot, a .local name): catches advice about Keychain Access where it can't help")
    func otherCases() {
        let name = "dynamodb.us-east-1.amazonaws.com"
        #expect(DynamoDBTransport.systemTrustRefusal(.secureConnectionFailed, host: name, ownTrust: .none) == nil)
        #expect(DynamoDBTransport.systemTrustRefusal(.timedOut, host: name, ownTrust: .caCertificate) == nil)
        #expect(DynamoDBTransport.systemTrustRefusal(.cannotConnectToHost, host: name, ownTrust: .anyCertificate) == nil)
        for local in ["127.0.0.1", "10.0.4.17", "::1", "[fd00::17]", "localhost", "dynamodb-local", "builder.local", "Builder.LOCAL."] {
            #expect(DynamoDBTransport.systemTrustRefusal(.secureConnectionFailed, host: local, ownTrust: .caCertificate) == nil, "\(local)")
        }
    }
}
