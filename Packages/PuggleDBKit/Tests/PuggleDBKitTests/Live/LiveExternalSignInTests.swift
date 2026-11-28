import Foundation
import Testing
@testable import PuggleDBKit

/// Kerberos, AWS IAM and OpenID Connect against a real server with access control (`PUGGLEDB_LIVE_AUTH_URI`). MongoDB
/// Community offers none of them, so this checks what a real server can: that it reads each mechanism's first message
/// and that its refusal becomes a sentence. Signing in for real needs a deployment set up for the mechanism.
@Suite("Live: Kerberos, AWS and OIDC sign-in", .enabled(if: Live.authURI != nil), .timeLimit(.minutes(2)))
struct LiveExternalSignInTests {
    private func request(mechanism: Authentication.Mechanism, username: String, password: String? = nil) throws -> ConnectionRequest {
        try Live.request(Live.authURI ?? "", secrets: ConnectionSecrets(password: password)) { profile in
            profile.auth = Authentication(mechanism: mechanism, username: username)
        }
    }

    private func refusal(_ request: ConnectionRequest, services: SignInServices = SignInServices(), oidcSignIn: (any OIDCSignIn)? = nil) async throws -> DatabaseError {
        var connector = MongoClientConnector(appVersion: "0.0.0-tests", oidcSignIn: oidcSignIn)
        connector.signInServices = services
        return try await #require(throws: DatabaseError.self) { _ = try await connector.connect(request) }
    }

    @Test("A server without MONGODB-AWS reads the first message and refuses it in a sentence")
    func aws() async throws {
        let error = try await refusal(try request(mechanism: .aws, username: "AKIAIOSFODNN7EXAMPLE", password: "zebraquartzkumquat"))
        #expect(error.serverCode == ErrorMapping.mechanismUnavailableCode, "\(error)")
        #expect(error.errorDescription == "Authentication failed: the server doesn’t offer MONGODB-AWS for this user. Choose another mechanism, or Automatic. (code 334, MechanismUnavailable)")
        #expect(error.errorDescription?.contains("zebraquartz") == false)
    }

    @Test("A server without GSSAPI reads the first Kerberos token and refuses it in a sentence")
    func gssapi() async throws {
        var services = SignInServices()
        services.kerberos = ScriptedKerberos()
        let error = try await refusal(try request(mechanism: .gssapi, username: "alice@EXAMPLE.COM"), services: services)
        #expect(error.serverCode == ErrorMapping.mechanismUnavailableCode, "\(error)")
    }

    @Test("A server without MONGODB-OIDC refuses the principal step, before anyone is asked to sign in")
    func oidc() async throws {
        let browser = ScriptedBrowser()
        let error = try await refusal(try request(mechanism: .oidc, username: "alice"), oidcSignIn: browser)
        #expect(error.serverCode == ErrorMapping.mechanismUnavailableCode, "\(error)")
        #expect(browser.confirmations.isEmpty)
    }
}
