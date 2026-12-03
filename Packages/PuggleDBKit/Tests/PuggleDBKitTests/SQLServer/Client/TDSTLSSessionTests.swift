import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// TLS sessions never carry one SQL Server connection’s trust to another: no connection resumes one (see
/// `TDSTLSPlan.options`). Tried with strict connections against a scripted server that picks TLS 1.2 and hands out
/// sessions, and under TLS 1.3; and with TDS 7.x’s encryption, which always is TLS 1.2.
@Suite("SQL Server TLS sessions", .timeLimit(.minutes(1)))
struct TDSTLSSessionTests {
    private static let advice = " For a server with its own self-signed certificate, pin that certificate or trust the server certificate in the connection’s settings."
    private static let notPinned = "The server’s certificate isn’t the one pinned in the connection’s settings. If the server has a new certificate, pin that one."

    /// A strict server with the RedisTLS fixture’s certificate, for localhost and redis.test and signed by its `ca.pem`.
    private static func strictServer(_ version: tls_protocol_version_t) async throws -> ScriptedTDSServer {
        try await ScriptedTDSServer.start { settings in
            settings.strict = true
            settings.tlsMaximumVersion = version
            settings.tlsIdentity = (name: "server", folder: "Fixtures/RedisTLS")
        }
    }

    /// A server that encrypts as TDS 7.x does, with the same certificate.
    private static func encryptingServer() async throws -> ScriptedTDSServer {
        try await ScriptedTDSServer.start { settings in
            settings.encrypts = true
            settings.tlsIdentity = (name: "server", folder: "Fixtures/RedisTLS")
        }
    }

    /// A profile that reaches the server as localhost, encrypted, without a pinned certificate unless `configure` pins one.
    private static func profile(_ server: ScriptedTDSServer, _ configure: (inout SQLServerProfile) -> Void) -> SQLServerProfile {
        server.profile { profile in
            profile.host = "localhost"
            profile.serverCertificate = nil
            if server.settings.encrypts { profile.encryption = .mandatory }
            configure(&profile)
        }
    }

    /// One strict connection, which the server answers: its TLS version.
    private static func connect(_ server: ScriptedTDSServer, _ configure: (inout SQLServerProfile) -> Void) async throws -> String? {
        let plan = try TDSTLSPlan(profile: profile(server, configure))
        let stream = try await TDSNetworkStream.open(host: "localhost", port: Int(server.port),
                                                     options: TDSStreamOptions(connectTimeout: .seconds(30), mode: .strict(plan: plan)))
        defer { stream.close() }
        try await stream.send(TDSPackets.split(TDSPrelogin.request(encryption: .notSupported), type: .prelogin, size: TDSPackets.initialSize)[0])
        _ = try await stream.receive()
        return stream.tlsVersion
    }

    /// The TLS version Test Connection gets, or the sentence it fails with.
    private static func outcome(_ server: ScriptedTDSServer, _ configure: (inout SQLServerProfile) -> Void = { _ in }) async -> String {
        do {
            return try await SQLServerConnector(appVersion: "9.9.9").test(profile(server, configure), secrets: server.secrets) { _ in }.tlsVersion ?? "no TLS"
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("After a strict connection that trusts the server’s own authority or pins its certificate, one with the Mac’s authorities, another authority, another pinned certificate or another name still refuses it, and nothing signs in: catches a TLS session that carries one profile’s trust to another",
          arguments: TLSSessionSupport.versions)
    func otherTrust(_ version: tls_protocol_version_t) async throws {
        let server = try await Self.strictServer(version)
        defer { server.stop() }
        let authority = try RedisTestTLS.ca(), other = try RedisTestTLS.ca("other-ca.pem")
        let own = CACertificate(fileName: "server.pem", pem: try #require(server.certificatePEM))
        for pins in [false, true] {
            let trust: (inout SQLServerProfile) -> Void = { profile in
                if pins { profile.serverCertificate = own } else { profile.tls.caCertificate = authority }
            }
            let others: [(sentence: String, configure: (inout SQLServerProfile) -> Void)] = [
                (TLSSessionSupport.untrusted, { _ in }),
                (TLSSessionSupport.otherAuthority, { $0.tls.caCertificate = other }),
                (Self.notPinned, { $0.serverCertificate = other }),
                (TrustFailure.message(for: CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecHostNameMismatch), nil), host: "wrong.example", hasCustomCA: true,
                                      wording: .sqlServer), {
                    $0.tls.caCertificate = authority
                    $0.hostNameInCertificate = "wrong.example"
                }),
            ]
            for other in others {
                #expect(try await Self.connect(server, trust) == TLSSessionSupport.name(version))
                let logins = server.logins.count
                #expect(await Self.outcome(server, other.configure) == other.sentence, "after the server’s \(pins ? "pinned certificate" : "authority")")
                #expect(server.logins.count == logins, "nothing signed in unchecked: \(other.sentence)")
            }
            #expect(await Self.outcome(server, trust) == TLSSessionSupport.name(version))
        }
    }

    @Test("A strict connection is refused when it resumed a session made without the check elsewhere in the process, by PuggleDB’s other clients or anything else: catches a connection that counts as checked without the check",
          arguments: [false, true])
    func sessionMadeElsewhere(byAnotherClient: Bool) async throws {
        let server = try await Self.strictServer(.TLSv12)
        defer { server.stop() }
        if byAnotherClient {
            let lax = try TLSOptions(settings: TLSSettings(isEnabled: true, allowsInvalidCertificates: true), secrets: ConnectionSecrets())
            let transport = try await NetworkTransport.open(HostAddress(host: "localhost", port: Int(server.port)),
                                                            options: TransportOptions(connectTimeout: .seconds(30), tls: lax))
            #expect(transport.tlsVersion == "TLS 1.2")
            try await transport.send(TDSPackets.split(TDSPrelogin.request(encryption: .notSupported), type: .prelogin, size: TDSPackets.initialSize)[0])
            try await Task.sleep(for: .milliseconds(200))
            transport.close()
        } else {
            try await TLSSessionSupport.leaveSession(port: server.port)
        }
        let refused = await Self.outcome(server)
        #expect([TLSSessionSupport.unchecked(port: server.port), TLSSessionSupport.untrusted].contains(refused), "\(refused)")
        #expect(server.logins.isEmpty, "nothing signed in unchecked")
    }

    @Test("A TDS 7.x connection that checks is refused when it resumed a session made without the check elsewhere in the process, and one that doesn’t check connects: catches an encrypted connection that counts as checked without the check")
    func preloginSessionMadeElsewhere() async throws {
        let server = try await Self.encryptingServer()
        defer { server.stop() }
        func leaveSession() async throws {
            let negotiation = TDSNegotiation(sent: .on, setting: .mandatory, trustsCertificate: true, place: "localhost")
            negotiation.tlsOptions = TLSSessionSupport.tlsKeepingSessions()
            sec_protocol_options_set_max_tls_protocol_version(negotiation.tlsOptions.securityProtocolOptions, .TLSv12)
            let framer = NWProtocolFramer.Options(definition: TDSPreloginFramer.definition)
            framer[TDSPreloginFramer.negotiationKey] = negotiation
            let parameters = NWParameters(tls: nil, tcp: TLSSessionSupport.tcp())
            parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
            try await TLSSessionSupport.leaveSession(port: server.port, parameters)
        }
        try await leaveSession()
        let refused = await Self.outcome(server)
        #expect([TLSSessionSupport.unchecked(port: server.port), TLSSessionSupport.untrusted + Self.advice].contains(refused), "\(refused)")
        #expect(server.logins.isEmpty, "nothing signed in unchecked")
        try await leaveSession()
        #expect(await Self.outcome(server) { $0.trustServerCertificate = true } == "TLS 1.2")
    }

    @Test("TDS 7.x’s encryption checks the certificate before anything signs in: it takes one it trusts, pins or is told to trust, and refuses the others: catches an encrypted connection refused although it was checked, or used although it wasn’t")
    func encryptedPrelogin() async throws {
        let server = try await Self.encryptingServer()
        defer { server.stop() }
        let authority = try RedisTestTLS.ca(), other = try RedisTestTLS.ca("other-ca.pem")
        let own = CACertificate(fileName: "server.pem", pem: try #require(server.certificatePEM))
        #expect(await Self.outcome(server) { $0.trustServerCertificate = true } == "TLS 1.2")
        #expect(await Self.outcome(server) { $0.tls.caCertificate = authority } == "TLS 1.2")
        #expect(await Self.outcome(server) { $0.serverCertificate = own } == "TLS 1.2")
        #expect(await Self.outcome(server) {
            $0.encryption = .optional
            $0.tls.caCertificate = authority
        } == "TLS 1.2")
        let logins = server.logins.count
        #expect(await Self.outcome(server) == TLSSessionSupport.untrusted + Self.advice)
        #expect(await Self.outcome(server) { $0.tls.caCertificate = other } == TLSSessionSupport.otherAuthority + Self.advice)
        #expect(await Self.outcome(server) {
            $0.trustServerCertificate = true
            $0.serverCertificate = other
        } == Self.notPinned)
        #expect(server.logins.count == logins, "nothing signed in unchecked")
    }
}
