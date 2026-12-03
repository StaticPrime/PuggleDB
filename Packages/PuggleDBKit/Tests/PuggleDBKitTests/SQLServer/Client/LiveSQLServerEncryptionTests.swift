import Foundation
import Testing
@testable import PuggleDBKit

/// Encryption against real servers: a server that forces encryption with the test CA’s certificate (name checks,
/// HostNameInCertificate, pinning, the profile’s CA), a strict-only server (TDS 8.0), and Optional encryption.
@Suite("Live: SQL Server encryption", .enabled(if: SQLServerLive.isAvailable || SQLServerLive.isTLSAvailable || SQLServerLive.isStrictAvailable),
       .oneAtATime, .timeLimit(.minutes(15)))
struct LiveSQLServerEncryptionTests {
    private func connects(_ profile: SQLServerProfile) async throws -> SQLServerServerInfo {
        let session = try await SQLServerLive.connector().connect(profile, secrets: SQLServerLive.secrets)
        let server = session.server
        _ = try await session.query("SELECT 1", in: session.defaultDatabase)
        await session.disconnect()
        return server
    }

    private func refusal(_ profile: SQLServerProfile) async -> String {
        do {
            _ = try await connects(profile)
            return ""
        } catch {
            return (error as? DatabaseError)?.errorDescription ?? error.localizedDescription
        }
    }

    @Test("With the test CA, the certificate’s name is checked against the host (an IP address it lists), HostNameInCertificate replaces it, and a name it doesn’t list fails: catches a name check that never runs")
    func certificateNames() async throws {
        guard SQLServerLive.isTLSAvailable else { return }
        let checked = SQLServerLive.profile(for: .tls)
        #expect(try await connects(checked).isEncrypted)
        var named = checked
        named.hostNameInCertificate = "localhost"
        #expect(try await connects(named).isEncrypted)
        var wrong = checked
        wrong.hostNameInCertificate = "db.example.com"
        #expect(await refusal(wrong).contains("isn’t valid for db.example.com"))
    }

    @Test("Without the CA the self-signed chain is refused with advice, trusting the certificate connects, and a pinned certificate connects only when it’s the server’s: catches a pin that accepts any certificate")
    func trustAndPinning() async throws {
        guard SQLServerLive.isTLSAvailable, let serverPEM = SQLServerLive.serverCertificatePEM, let caPath = SQLServerLive.caPath else { return }
        var bare = SQLServerLive.profile(for: .tls)
        bare.tls.caCertificate = nil
        let refused = await refusal(bare)
        #expect(refused.contains("isn’t trusted") && refused.contains("pin that certificate"))
        var trusting = bare
        trusting.trustServerCertificate = true
        #expect(try await connects(trusting).isEncrypted)
        var pinned = bare
        pinned.serverCertificate = CACertificate(fileName: "server.pem", pem: serverPEM)
        pinned.hostNameInCertificate = "not-checked.example.com"
        #expect(try await connects(pinned).isEncrypted)
        var wrongPin = bare
        wrongPin.serverCertificate = CACertificate(fileName: "ca.pem", pem: try String(contentsOfFile: caPath, encoding: .utf8))
        #expect(await refusal(wrongPin).contains("isn’t the one pinned"))
    }

    @Test("Strict encryption speaks TDS 8.0 inside TLS from the first byte, and Mandatory against a strict-only server says to choose Strict: catches a strict login sent the TDS 7 way")
    func strict() async throws {
        guard SQLServerLive.isStrictAvailable else { return }
        let server = try await connects(SQLServerLive.profile(for: .strict))
        #expect(server.tdsVersion == "8.0" || server.tdsVersion == "7.4")
        #expect(server.isEncrypted && server.majorVersion == 17)
        var mandatory = SQLServerLive.profile(for: .strict)
        mandatory.encryption = .mandatory
        mandatory.connectTimeoutSeconds = 4
        let refused = await refusal(mandatory)
        #expect(refused.contains("Strict"))
    }

    @Test("Optional encryption still encrypts a server that doesn’t force it, without checking its self-signed certificate, and checks one that does: catches Optional sent unencrypted")
    func optional() async throws {
        if SQLServerLive.isAvailable {
            var optional = SQLServerLive.profile(for: .sql2022)
            optional.encryption = .optional
            optional.trustServerCertificate = false
            #expect(try await connects(optional).isEncrypted)
            // The second connection asks for encryption at once.
            #expect(try await connects(optional).isEncrypted)
        }
        if SQLServerLive.isTLSAvailable {
            var forced = SQLServerLive.profile(for: .tls)
            forced.encryption = .optional
            forced.tls.caCertificate = nil
            #expect(await refusal(forced).contains("isn’t trusted"))
        }
    }

    @Test("Strict encryption against SQL Server 2022 either connects with TDS 8.0 or says the server needs a certificate for it: catches a hang on a server that drops the handshake")
    func strictAgainstOlder() async throws {
        guard SQLServerLive.isAvailable else { return }
        var strict = SQLServerLive.profile(for: .sql2022)
        strict.encryption = .strict
        strict.trustServerCertificate = false
        strict.connectTimeoutSeconds = 20
        let started = ContinuousClock.now
        let refused = await refusal(strict)
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(!refused.isEmpty)
    }
}
