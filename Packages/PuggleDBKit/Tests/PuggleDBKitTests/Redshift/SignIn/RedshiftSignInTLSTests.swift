import Foundation
import Testing
@testable import PuggleDBKit

/// IAM's temporary passwords and identity providers' sign-ins without TLS: refused to a host that isn't this Mac before
/// anything is sent or asked, as the editor refuses them; to this Mac, IAM's go on and a token still needs TLS; a
/// password follows the SSL mode.
@Suite("Redshift sign-ins without TLS", .timeLimit(.minutes(1)))
struct RedshiftSignInTLSTests {
    static let remote = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
    static let iamSentence = "PuggleDB sends IAM’s temporary password only over TLS, unless Redshift is on this Mac. Choose the SSL mode require, "
        + "verify-ca or verify-full in the connection’s TLS settings."
    static let ssoSentence = "PuggleDB sends the temporary password single sign-on gets from IAM only over TLS, unless Redshift is on this Mac. "
        + "Choose the SSL mode require, verify-ca or verify-full in the connection’s TLS settings."
    static let tokenSentence = "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. Choose the SSL mode "
        + "require, verify-ca or verify-full."

    /// A sign-in kind: its name for messages, its method, and what it gets without TLS to a host that isn't this Mac,
    /// and with disable or allow to this Mac (nil: nothing).
    struct Kind: Sendable, CustomTestStringConvertible {
        var name: String
        var authentication: RedshiftAuthentication
        var remote: String?
        var loopback: String?

        var testDescription: String { name }
    }

    static let kinds: [Kind] = [
        Kind(name: "password", authentication: .password, remote: nil, loopback: nil),
        Kind(name: "AWS Secrets Manager", authentication: .secretsManager(RedshiftSecretsManagerSettings(secretID: "puggledb-test")), remote: nil,
             loopback: nil),
        Kind(name: "IAM as a database user", authentication: .iam(RedshiftIAMSettings(databaseUser: "alice")), remote: iamSentence, loopback: nil),
        Kind(name: "IAM as the IAM identity", authentication: .iam(RedshiftIAMSettings(usesIAMIdentity: true)), remote: iamSentence, loopback: nil),
        Kind(name: "SAML", authentication: .browserSSO(RedshiftSSOSettings(kind: .saml)), remote: ssoSentence, loopback: nil),
        Kind(name: "OpenID Connect", authentication: .browserSSO(RedshiftSSOSettings(kind: .oidc)), remote: ssoSentence, loopback: nil),
        Kind(name: "IAM Identity Center", authentication: .browserSSO(RedshiftSSOSettings(kind: .identityCenter)), remote: tokenSentence,
             loopback: tokenSentence),
        Kind(name: "Microsoft Entra ID", authentication: .identityProviderToken(RedshiftTokenSettings(source: .browser)), remote: tokenSentence,
             loopback: tokenSentence),
        Kind(name: "a pasted JWT", authentication: .identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT)),
             remote: tokenSentence, loopback: tokenSentence),
        Kind(name: "a pasted IAM Identity Center token",
             authentication: .identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken)),
             remote: tokenSentence, loopback: tokenSentence),
    ]

    static func profile(_ kind: Kind, host: String, sslMode: PostgresSSLMode) -> RedshiftProfile {
        var profile = RedshiftProfile(name: "Warehouse", host: host, user: "alice", authentication: kind.authentication, sslMode: sslMode)
        if host.isEmpty {
            profile.clusterIdentifier = "examplecluster"
            profile.region = "us-west-2"
        }
        return profile
    }

    /// The sentence opening a session fails with, signing in with `credentials`.
    static func failure(_ profile: RedshiftProfile, secrets: ConnectionSecrets = ConnectionSecrets(password: "not-sent"),
                        credentials: any RedshiftCredentialProvider) async -> String {
        do {
            let session = try await RedshiftConnector.scripted(credentials).open(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    @Test("Each sign-in kind without TLS, as the rule reads: a host that isn't this Mac (a name, an address, none for AWS to give, or this Mac through a proxy elsewhere) refuses IAM's and identity providers' sign-ins with disable, allow and prefer; this Mac (localhost, 127.x, ::1, or through an SSH tunnel) takes IAM's with any mode and a token with prefer; require and the verify modes always go; a password always follows its mode: catches IAM's temporary password sent in the clear from a link, a file or a task", arguments: kinds)
    func rule(_ kind: Kind) {
        for mode in [PostgresSSLMode.disable, .allow, .prefer] {
            for host in [Self.remote, "", "10.0.0.5", "localhost.example.com"] {
                #expect(Self.profile(kind, host: host, sslMode: mode).signInTLSProblem == kind.remote, "\(host) \(mode)")
            }
            var proxied = Self.profile(kind, host: "127.0.0.1", sslMode: mode)
            proxied.proxy = ProxySettings(host: "proxy.example.com")
            #expect(proxied.signInTLSProblem == kind.remote, "through a proxy elsewhere, \(mode)")
            let local = mode == .prefer ? nil : kind.loopback
            for host in ["127.0.0.1", "localhost", "::1", "[::1]", "127.0.0.2", " LOCALHOST "] {
                #expect(Self.profile(kind, host: host, sslMode: mode).signInTLSProblem == local, "\(host) \(mode)")
            }
            proxied.proxy = ProxySettings(host: "127.0.0.1")
            #expect(proxied.signInTLSProblem == local, "through a proxy on this Mac, \(mode)")
            var tunneled = Self.profile(kind, host: "127.0.0.1", sslMode: mode)
            tunneled.transport = .ssh
            tunneled.ssh = SSHSettings(host: "bastion.example.com", username: "ec2-user")
            tunneled.proxy = ProxySettings(host: "proxy.example.com")
            #expect(tunneled.signInTLSProblem == local, "through an SSH tunnel, \(mode)")
        }
        for mode in [PostgresSSLMode.require, .verifyCA, .verifyFull] {
            for host in [Self.remote, "", "127.0.0.1"] {
                #expect(Self.profile(kind, host: host, sslMode: mode).signInTLSProblem == nil, "\(host) \(mode)")
            }
        }
    }

    @Test("Through the client, each sign-in kind that may not go without TLS to a host that isn't this Mac is refused before its credential is asked for or anything is sent, and Test Connection fails its connecting step with the sentence; a password goes on to connect: catches a refusal that comes after the browser or AWS", arguments: kinds)
    func refusedFirst(_ kind: Kind) async throws {
        try await AWSTestHooks.withOverrides {
            let credentials = RedshiftTestCredentials([RedshiftTestCredentials.password("not-sent", user: "IAM:alice")])
            let profile = Self.profile(kind, host: Self.remote, sslMode: .disable)
            let sentence = await Self.failure(profile, credentials: credentials)
            if let refused = kind.remote {
                #expect(sentence == refused)
                #expect(await credentials.asked == 0)
                let steps = RedshiftClientTests.Steps()
                await #expect(throws: DatabaseError.configuration(message: refused)) {
                    _ = try await RedshiftConnector.scripted(credentials).test(profile, secrets: ConnectionSecrets()) { steps.record($0) }
                }
                #expect(steps.order == [.connecting] && steps[.connecting]?.outcome == .failed && steps[.connecting]?.detail == refused)
                #expect(await credentials.asked == 0)
            } else {
                // A password isn't held back: it goes on to connect (the test's host map refuses AWS's names), or to read its
                // secret with the connection's AWS settings, here missing.
                #expect(sentence.hasPrefix("PuggleDB won’t connect to \(Self.remote)") || sentence.contains("AWS settings"), "\(sentence)")
            }
        }
    }

    @Test("To this Mac without TLS, IAM credentials, SAML and OpenID Connect sign in to the scripted server, and an identity provider's token is refused before it's asked for, unless the mode is prefer, which goes over TLS: catches a local Redshift stand-in refused, or a token sent in the clear to it")
    func loopback() async throws {
        let server = try await RedshiftScriptedServer.start { $0.auth = .md5(password: "temporary-password") }
        defer { server.stop() }
        let temporary = RedshiftTestCredentials.password("temporary-password", user: "IAM:alice")
        for kind in Self.kinds where kind.remote == Self.iamSentence || kind.remote == Self.ssoSentence {
            var profile = server.profile(user: "alice") { $0.authentication = kind.authentication }
            profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBRSTEST01"))
            profile.region = "us-west-2"
            let secrets = ConnectionSecrets(awsSecretAccessKey: "PuggleDBRedshiftTestSecretAccessKey00001")
            let session = try await RedshiftConnector.scripted(RedshiftTestCredentials([temporary])).open(profile, secrets: secrets)
            #expect((session as? RedshiftClientSession)?.tlsVersion == nil && session is RedshiftClientSession, "\(kind.name)")
            await session.disconnect()
        }

        let tokens = try await RedshiftScriptedServer.start { settings in
            settings.offersTLS = true
            settings.auth = .token("tok-123")
        }
        defer { tokens.stop() }
        let token = RedshiftCredential.identityProviderToken(RedshiftIdentityProviderToken(token: "tok-123", identityProviderType: "AzureAD"))
        for kind in Self.kinds where kind.loopback == Self.tokenSentence {
            for mode in [PostgresSSLMode.disable, .allow] {
                let credentials = RedshiftTestCredentials([token])
                let profile = tokens.profile(user: "", sslMode: mode) { profile in
                    profile.host = "localhost"
                    profile.authentication = kind.authentication
                }
                #expect(await Self.failure(profile, credentials: credentials) == Self.tokenSentence, "\(kind.name) \(mode)")
                #expect(await credentials.asked == 0, "\(kind.name) \(mode)")
            }
            let preferring = tokens.profile(user: "", sslMode: .prefer) { profile in
                profile.host = "localhost"
                profile.authentication = kind.authentication
            }
            let session = try await RedshiftConnector.scripted(RedshiftTestCredentials([token])).open(preferring, secrets: ConnectionSecrets())
            #expect((session as? RedshiftClientSession)?.tlsVersion != nil, "\(kind.name)")
            await session.disconnect()
        }
        #expect(tokens.startups.count == 4)
    }
}
