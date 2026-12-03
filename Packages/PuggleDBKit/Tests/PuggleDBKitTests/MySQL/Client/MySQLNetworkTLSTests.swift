import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s own certificate checks (`MySQLCertificateCheck`, `MySQLCertificateNames`): the names a certificate lists, and
/// Verify CA and Verify Identity against the scripted server’s self-signed certificate, which is valid for a century as
/// a fresh MySQL install’s own certificates are valid for ten years, so macOS’s rules for web servers would refuse it.
@Suite("MySQL TLS certificate checks", .timeLimit(.minutes(1)))
struct MySQLNetworkTLSTests {
    /// Made for these tests (EC P-256, self-signed, a century long): subject alternative names DNS:localhost,
    /// DNS:*.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com, DNS:DB.Example.TEST., IP:127.0.0.1 and IP:::1.
    static let named = """
        -----BEGIN CERTIFICATE-----
        MIICCDCCAa+gAwIBAgIUEvrJikQHTmwFLR1S1fvi+WsRjuEwCgYIKoZIzj0EAwIw
        HjEcMBoGA1UEAwwTcHVnZ2xlZGItdGVzdC1uYW1lczAgFw0yNjEyMDIxNDQ4NTVa
        GA8yMTI2MTEwODE0NDg1NVowHjEcMBoGA1UEAwwTcHVnZ2xlZGItdGVzdC1uYW1l
        czBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABJXRhdb5Qrhqcb0Ivdu8iCRvSf4x
        xe+SC2/oiEfXSnLAHRQsHBx/kK7mZIsloz8XdA+culzz/frDviFB0u+ifh2jgcgw
        gcUwHQYDVR0OBBYEFOMs4O5rDeDgXebcEOPlBAUTzsnsMB8GA1UdIwQYMBaAFOMs
        4O5rDeDgXebcEOPlBAUTzsnsMA8GA1UdEwEB/wQFMAMBAf8wcgYDVR0RBGswaYIJ
        bG9jYWxob3N0gjIqLmNsdXN0ZXItYzBmZmVlMTIzYWJjLnVzLWVhc3QtMS5yZHMu
        YW1hem9uYXdzLmNvbYIQREIuRXhhbXBsZS5URVNULocEfwAAAYcQAAAAAAAAAAAA
        AAAAAAAAATAKBggqhkjOPQQDAgNHADBEAiA4GpMOOI2boZj8VjgoR19IwfvjgUM1
        7H+8DHvl8maAsQIgGWpoWe5RhefMLwdzph7VubT5VbS+Az6pbLIlLpoK/cI=
        -----END CERTIFICATE-----
        """

    /// Made for these tests: only a common name, localhost, as MySQL’s own certificates have only theirs.
    static let unnamed = """
        -----BEGIN CERTIFICATE-----
        MIIBfzCCASWgAwIBAgIURybx+EvB51mEwAAGZXaWMYiz3FEwCgYIKoZIzj0EAwIw
        FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIwMjE0NDg1NVoYDzIxMjYxMTA4
        MTQ0ODU1WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
        PQMBBwNCAASZJJDBAr4ZjzOxeD+FjTikAD5fYh6e4XG7N7kHenT1ViD0sddfXE7i
        qS8n24ToQziuIBgq2a5zMEBAPy2uKKL3o1MwUTAdBgNVHQ4EFgQULUagRwkSrxn4
        RGbrAqQtt+ssJIYwHwYDVR0jBBgwFoAULUagRwkSrxn4RGbrAqQtt+ssJIYwDwYD
        VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiEAvMqK7HF5t3naT7mNHflu
        l6tzq4ML9exqWpTACAlRWu0CIBNH5MUGtZcJVq8DAcLnBVhjRNzCmyPtQz7PBGst
        yWp7
        -----END CERTIFICATE-----
        """

    /// Made for these tests, each with an extended key usage of its own: server and client authentication; only client
    /// authentication (critical); only email; any purpose.
    static let serverAndClientPurpose = """
        -----BEGIN CERTIFICATE-----
        MIIBtzCCAVygAwIBAgIUM0XDDQhK6nn+8SlY13NiX2BAAccwCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVcHVnZ2xlZGItdGVzdC1wdXJwb3NlMCAXDTI2MTIwMjE4NDk1
        N1oYDzIxMjYxMTA4MTg0OTU3WjAgMR4wHAYDVQQDDBVwdWdnbGVkYi10ZXN0LXB1
        cnBvc2UwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASfTVeIcJLlQM3VolbnZfHi
        VV8ALq6Xh6lgCmd+oNNEL7Of1odhY+MYibT01BYwZs1ZsvSubJIpsMVgbym2e0j7
        o3IwcDAdBgNVHQ4EFgQU2GzVeMHdRdQluH1lJXYexYo7OdwwHwYDVR0jBBgwFoAU
        2GzVeMHdRdQluH1lJXYexYo7OdwwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHSUEFjAU
        BggrBgEFBQcDAQYIKwYBBQUHAwIwCgYIKoZIzj0EAwIDSQAwRgIhANJl2v4DyHve
        zuVZ0pnEGN57mmiMwqkKv3ph/3ssAeBRAiEA4mLSE3ZRBGihi2GiWXGQSKKuzXF9
        ytJ2SBCsXRwRhYM=
        -----END CERTIFICATE-----
        """
    static let clientPurpose = """
        -----BEGIN CERTIFICATE-----
        MIIBrzCCAVWgAwIBAgIUTivbsRKhRIZzClxiBc+QLuZOT7IwCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVcHVnZ2xlZGItdGVzdC1wdXJwb3NlMCAXDTI2MTIwMjE4NDk1
        N1oYDzIxMjYxMTA4MTg0OTU3WjAgMR4wHAYDVQQDDBVwdWdnbGVkYi10ZXN0LXB1
        cnBvc2UwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATbRnc9k3M7Y3YfiqVMLS5u
        r5UEFGKdzmG6oLMkc9NgtYHgozLaD39UVaTxVdvpnL3imaATvx3xJ2oAt7kM53R8
        o2swaTAdBgNVHQ4EFgQUN0MUcZWl6Dm/nW86UsoVpagUiW8wHwYDVR0jBBgwFoAU
        N0MUcZWl6Dm/nW86UsoVpagUiW8wDwYDVR0TAQH/BAUwAwEB/zAWBgNVHSUBAf8E
        DDAKBggrBgEFBQcDAjAKBggqhkjOPQQDAgNIADBFAiBQYcRXphQQmn5lY5ls0CBV
        u/E4K7IC4IWjMXpa0mHdkgIhAO2uwd0AGIApher5oxcAaRHGSNlccdGQIOcBn6CD
        wNiO
        -----END CERTIFICATE-----
        """
    static let emailPurpose = """
        -----BEGIN CERTIFICATE-----
        MIIBrDCCAVKgAwIBAgIUI8Jc1OcoKBYwpSeSzNnFsDfQJxUwCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVcHVnZ2xlZGItdGVzdC1wdXJwb3NlMCAXDTI2MTIwMjE4NDk1
        N1oYDzIxMjYxMTA4MTg0OTU3WjAgMR4wHAYDVQQDDBVwdWdnbGVkYi10ZXN0LXB1
        cnBvc2UwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASjPW8dYKCjES/E05CSCe5Q
        q+OcOF9pgiILYwyPkZh/JowZUgXn2rZtfhMe7J+W7R7D5gxgLA+WYp+fNUpD3kc2
        o2gwZjAdBgNVHQ4EFgQU/c7MAELMZplcJhY3z5GsDON0IpkwHwYDVR0jBBgwFoAU
        /c7MAELMZplcJhY3z5GsDON0IpkwDwYDVR0TAQH/BAUwAwEB/zATBgNVHSUEDDAK
        BggrBgEFBQcDBDAKBggqhkjOPQQDAgNIADBFAiBk2vMjFEUz0/rx+rkjIvsiQA5g
        iF6gcLEmE3/E10oWMwIhAJTHWWrdDfuk9F6yMWr+WnMKPiR4M7nC5P1BmDjaqd4O
        -----END CERTIFICATE-----
        """
    static let anyPurpose = """
        -----BEGIN CERTIFICATE-----
        MIIBqDCCAU6gAwIBAgIUZANMKUoeoQED3zKnUqAY69a0SH8wCgYIKoZIzj0EAwIw
        IDEeMBwGA1UEAwwVcHVnZ2xlZGItdGVzdC1wdXJwb3NlMCAXDTI2MTIwMjE4NDk1
        N1oYDzIxMjYxMTA4MTg0OTU3WjAgMR4wHAYDVQQDDBVwdWdnbGVkYi10ZXN0LXB1
        cnBvc2UwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQlOdFGqlHaaoync7InuV9l
        Fh48BorZuRnipdAWUhuN73BXs/LKiUOXAZVlyoALBQvmaqpdiJQmRfJH03WbH8zg
        o2QwYjAdBgNVHQ4EFgQUwBwyF91E3OQ+G93GCf2k/wbD/nMwHwYDVR0jBBgwFoAU
        wBwyF91E3OQ+G93GCf2k/wbD/nMwDwYDVR0TAQH/BAUwAwEB/zAPBgNVHSUECDAG
        BgRVHSUAMAoGCCqGSM49BAMCA0gAMEUCIQDPKSozus0r8Jbb7VTVg5lf+Z7+fTrk
        B9RcmfseYgibUgIgcaF9YlJM6kEeT69voC5IuX8XJAyA1RdVa0ymBm3sue8=
        -----END CERTIFICATE-----
        """

    static func der(_ pem: String) throws -> [UInt8] {
        let block = try #require(CertificateList.pemBlocks(pem).first)
        return [UInt8](try #require(Data(base64Encoded: block, options: .ignoreUnknownCharacters)))
    }

    @Test("A certificate’s names are its subject alternative names, DNS names and IP addresses, never its common name, and bytes that aren’t a certificate are refused: catches names read from the wrong place")
    func names() throws {
        let names = try MySQLCertificateNames(der: Self.der(Self.named))
        #expect(names.dnsNames == ["localhost", "*.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", "DB.Example.TEST."])
        #expect(names.ipAddresses == [[127, 0, 0, 1], [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]])
        let unnamed = try MySQLCertificateNames(der: Self.der(Self.unnamed))
        #expect(unnamed == MySQLCertificateNames())
        #expect(!unnamed.matches("localhost"), "a common name isn’t one of the names")
        #expect(throws: (any Error).self) { try MySQLCertificateNames(der: [0x30, 0x03, 0x02, 0x01, 0x00]) }
        #expect(throws: (any Error).self) { try MySQLCertificateNames(der: Array("not a certificate".utf8)) }
    }

    @Test("A host matches a DNS name in any case and with or without a closing dot, a wildcard only as one whole first label, and an IP address only an iPAddress entry: catches a name check that’s too loose or too strict")
    func matching() throws {
        let names = try MySQLCertificateNames(der: Self.der(Self.named))
        let expectations: [(String, Bool)] = [
            ("localhost", true), ("LOCALHOST", true), ("localhost.", true), ("db.example.test", true), ("DB.EXAMPLE.TEST.", true),
            ("puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", true),
            ("PUGGLEDB-TEST.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", true),
            ("cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", false), ("a.b.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", false),
            ("127.0.0.1", true), ("::1", true), ("[::1]", true), ("0:0:0:0:0:0:0:1", true),
            ("127.0.0.2", false), ("::2", false), ("localhost.localdomain", false), ("example.test", false), ("", false), ("*", false),
        ]
        for (host, expected) in expectations {
            #expect(names.matches(host) == expected, "\(host)")
        }
        let tricky = MySQLCertificateNames(dnsNames: ["127.0.0.1", "*.test", "*", "db*.example.test", "*.*.example.test"])
        for host in ["127.0.0.1", "example.test", "anything", "db1.example.test", "a.b.example.test"] {
            #expect(!tricky.matches(host), "\(host): an IP address as a DNS name, a wildcard over one label, and partial or double wildcards never match")
        }
    }

    @Test("Verify CA takes a certificate its authority signed even when it’s valid for a century, Verify Identity takes it for a name it lists and refuses another with the sentence that suggests Verify CA, and another authority is refused: catches macOS’s rules for web servers refusing MySQL’s own certificates")
    func scriptedServer() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let authority = try ScriptedMySQLServer.certificateAuthority()
        let connector = MySQLConnector(appVersion: "test")
        func profile(host: String, mode: MySQLTLSMode, authorities: MySQLCertificateAuthorities = .custom(authority)) -> MySQLProfile {
            server.profile(host: host, tlsMode: mode) { $0.certificateAuthorities = authorities }
        }
        for (host, mode) in [("127.0.0.1", MySQLTLSMode.verifyCA), ("localhost", .verifyCA), ("localhost", .verifyIdentity)] {
            let session = try await connector.connect(profile(host: host, mode: mode), secrets: server.secrets)
            #expect(session.server.tlsVersion != nil, "\(mode.displayName) as \(host)")
            await session.disconnect()
        }
        await #expect {
            _ = try await connector.connect(profile(host: "127.0.0.1", mode: .verifyIdentity), secrets: server.secrets)
        } throws: { error in
            guard case .configuration(let message) = error as? DatabaseError else { return false }
            return message.hasPrefix("The server’s certificate isn’t valid for 127.0.0.1.") && message.contains("use the TLS mode Verify CA")
        }
        let other = CACertificate(fileName: "other.pem", pem: String(decoding: try PGTestTLS.data("ca.pem", subdirectory: "Fixtures/RedisTLS"), as: UTF8.self))
        for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
            await #expect {
                _ = try await connector.connect(profile(host: "localhost", mode: mode, authorities: .custom(other)), secrets: server.secrets)
            } throws: { error in
                guard case .configuration(let message) = error as? DatabaseError else { return false }
                return message == "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."
            }
        }
    }

    @Test("A certificate may be a server’s when its extended key usage lists server authentication or any purpose, or it has none, as MySQL’s own have none: catches a client’s certificate taken for a server’s, or MySQL’s own refused")
    func purposes() throws {
        for (certificate, expected, name) in [(Self.serverAndClientPurpose, true, "server and client"), (Self.anyPurpose, true, "any"), (Self.unnamed, true, "none"),
                                              (Self.clientPurpose, false, "client"), (Self.emailPurpose, false, "email")] {
            #expect(try MySQLCertificateCheck.isForServers(der: Self.der(certificate)) == expected, "\(name)")
        }
        #expect(throws: (any Error).self) { try MySQLCertificateCheck.isForServers(der: Array("not a certificate".utf8)) }
    }

    @Test("Verify CA and Verify Identity refuse a server that presents a client’s certificate, though their authority signed it, and nothing signs in; Required takes it unchecked: catches anyone with a client certificate of the same authority posing as the server")
    func clientCertificateAsServer() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.offersTLS = true
            settings.tlsIdentity = ("client", "Fixtures/RedisTLS")
        }
        defer { server.stop() }
        let authority = CACertificate(fileName: "ca.pem", pem: String(decoding: try PGTestTLS.data("ca.pem", subdirectory: "Fixtures/RedisTLS"), as: UTF8.self))
        for mode in [MySQLTLSMode.verifyCA, .verifyIdentity] {
            await #expect {
                _ = try await MySQLConnector(appVersion: "test").connect(server.profile(host: "localhost", tlsMode: mode) { $0.certificateAuthorities = .custom(authority) },
                                                                         secrets: server.secrets)
            } throws: { error in
                (error as? DatabaseError) == .configuration(
                    message: "The server’s certificate isn’t trusted: the purposes it’s issued for (its extended key usage) don’t include a server’s. It may be a client’s certificate, which someone posing as the server could have.")
            }
        }
        #expect(server.signIns.isEmpty)
        let required = try await MySQLConnector(appVersion: "test").connect(server.profile(host: "localhost", tlsMode: .required), secrets: server.secrets)
        await required.disconnect()
    }

    @Test("Names compare byte for byte: a DNS name or a host with a character that isn’t ASCII never matches its look-alike: catches a Kelvin sign read as a K")
    func lookAlikeNames() {
        #expect(!MySQLCertificateNames(dnsNames: ["db.ban\u{212A}"]).matches("db.bank"))
        #expect(!MySQLCertificateNames(dnsNames: ["db.bank"]).matches("db.ban\u{212A}"))
        #expect(!MySQLCertificateNames(dnsNames: ["*.ban\u{212A}.test"]).matches("db.bank.test"))
        #expect(!MySQLCertificateNames(dnsNames: ["cafe\u{301}.test"]).matches("caf\u{E9}.test"))
        #expect(MySQLCertificateNames(dnsNames: ["db.BANK", "xn--caf-dma.test"]).matches("DB.bank"))
        #expect(MySQLCertificateNames(dnsNames: ["xn--caf-dma.test"]).matches("XN--caf-dma.test."))
    }

    @Test("Network.framework’s TLS options come only with TLS on, and a plan carries the newest TLS version it was given: catches TLS started for Disabled or a version limit dropped")
    func networkOptions() throws {
        let profile = MySQLProfile(host: "localhost", authentication: .password(user: "admin"), tlsMode: .disabled)
        let disabled = try MySQLTLSPlan(profile: profile, secrets: ConnectionSecrets())
        #expect(disabled.networkOptions(host: "localhost", queue: .main, trustFailure: TrustFailure()) == nil)
        var verifying = profile
        verifying.tlsMode = .verifyIdentity
        let plan = try MySQLTLSPlan(profile: verifying, secrets: ConnectionSecrets(), maximumVersion: .TLSv12)
        #expect(plan.maximumVersion == .TLSv12)
        #expect(plan.networkOptions(host: "localhost", queue: .main, trustFailure: TrustFailure()) != nil)
    }
}

/// What a refused sign-in or a refused client certificate says about TLS (`MySQLTLSPlan.refusedPasswordAdvice`,
/// `MySQLNetworkStream.clientCertificateRefusal`).
@Suite("MySQL sign-in advice about TLS", .timeLimit(.minutes(1)))
struct MySQLNetworkSignInAdviceTests {
    private func refusal(_ server: ScriptedMySQLServer, mode: MySQLTLSMode, certificate: Bool) async throws -> String {
        let profile = server.profile(tlsMode: mode) { $0.tls.usesClientCertificate = certificate }
        var secrets = ConnectionSecrets(password: "not-the-password")
        if certificate {
            secrets.clientCertificate = try PGTestTLS.data("client.p12")
            secrets.clientCertificatePassword = PGTestTLS.password
        }
        do {
            let session = try await MySQLConnector(appVersion: "test").connect(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("A refused password says the account may need TLS when TLS is off, or another client certificate when one went, and nothing more otherwise: catches advice on every wrong password, or none where it helps")
    func refusedPassword() async throws {
        let server = try await ScriptedMySQLServer.start { $0.offersTLS = true }
        defer { server.stop() }
        let place = "127.0.0.1:\(server.port)"
        let plain = try await refusal(server, mode: .disabled, certificate: false)
        #expect(plain == "\(place) refused the sign-in as admin: the password is wrong, or the account can’t sign in from this Mac. If the account requires TLS (REQUIRE SSL or X509), choose a TLS mode other than Disabled.")
        let withCertificate = try await refusal(server, mode: .required, certificate: true)
        #expect(withCertificate.hasSuffix("If it requires a particular client certificate (REQUIRE SUBJECT or ISSUER), check that it’s the one in the TLS settings."))
        let usual = try await refusal(server, mode: .required, certificate: false)
        #expect(usual == "\(place) refused the sign-in as admin: the password is wrong, or the account can’t sign in from this Mac.")
    }

    @Test("TLS alerts that refuse the client certificate read as sentences about it, and other TLS failures are left to the shared words: catches “unknown Cert Authority” shown raw")
    func clientCertificateAlerts() {
        let place = "db.example.test:3306"
        #expect(MySQLNetworkStream.clientCertificateRefusal(.tls(errSSLPeerUnknownCA), place: place) == .configuration(
            message: "The secure connection to db.example.test:3306 failed: the server doesn’t trust the client certificate in the TLS settings, since no certificate authority it trusts signed it."))
        #expect(MySQLNetworkStream.clientCertificateRefusal(.tls(errSSLPeerCertExpired), place: place)?.errorDescription?.hasSuffix("it has expired.") == true)
        #expect(MySQLNetworkStream.clientCertificateRefusal(.tls(errSSLPeerBadCert), place: place) != nil)
        #expect(MySQLNetworkStream.clientCertificateRefusal(.tls(errSSLProtocol), place: place) == nil)
        #expect(MySQLNetworkStream.clientCertificateRefusal(.posix(.ECONNRESET), place: place) == nil)
    }
}
