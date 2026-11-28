import Foundation
import Testing
@testable import PuggleDBKit

/// Secrets of the new sign-in methods never show: not when printed or dumped, and not in the sentences their failures
/// become. Secrets use words no message copy contains, so a piece showing up is a leak, not a coincidence.
@Suite("Sign-in secrets")
struct SignInSecretsTests {
    private static func shows(_ value: Any, _ secrets: [String]) -> Bool {
        var dumped = ""
        dump(value, to: &dumped)
        let texts = [String(describing: value), String(reflecting: value), dumped]
        return texts.contains { text in secrets.contains { ModelTestSupport.text(text, leaks: $0) } }
    }

    @Test("Printing or dumping a connection's secrets never shows the session token or the secret access key")
    func connectionSecrets() {
        let secrets = ConnectionSecrets(password: "zebraquartz/kumquat", awsSessionToken: "tangoyankee+wombat")
        #expect(!Self.shows(secrets, ["zebraquartz/kumquat", "tangoyankee+wombat"]))
        #expect(String(describing: secrets).contains("awsSessionToken: ****"))
        #expect(ConnectionSecrets()[.awsSessionToken] == nil)
        var copy = ConnectionSecrets()
        copy[.awsSessionToken] = Data("tangoyankee+wombat".utf8)
        #expect(copy.awsSessionToken == "tangoyankee+wombat")
    }

    @Test("Printing or dumping an authenticator shows its mechanism and user, never its password or AWS credentials")
    func authenticator() {
        let credentials = AWSCredentials(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "zebraquartz/kumquat", sessionToken: "tangoyankee+wombat")
        let authenticator = Authenticator(
            mechanism: .aws, username: "AKIAIOSFODNN7EXAMPLE", password: "zebraquartz/kumquat", source: "$external",
            aws: AWSSignIn(source: .connection(credentials))
        )
        #expect(!Self.shows(authenticator, ["zebraquartz/kumquat", "tangoyankee+wombat"]))
        #expect(String(describing: authenticator) == "Authenticator(MONGODB-AWS, user: AKIAIOSFODNN7EXAMPLE)")
    }

    struct RefusalCase: Sendable, CustomTestStringConvertible {
        var mechanism: Authentication.Mechanism
        var code: Int
        var message: String
        var testDescription: String { "\(mechanism.rawValue), code \(code)" }
    }

    static let refusals: [RefusalCase] = [
        RefusalCase(
            mechanism: .gssapi, code: 18,
            message: "Authentication failed: the server didn’t accept the Kerberos ticket. Check that $external has a user named after the user principal."
        ),
        RefusalCase(
            mechanism: .aws, code: 18,
            message: "Authentication failed: AWS didn’t accept the credentials, or $external has no user for their IAM ARN. "
                + "Check the access key ID, the secret access key and, for temporary credentials, the session token."
        ),
        RefusalCase(
            mechanism: .oidc, code: 18,
            message: "Authentication failed: the server didn’t accept the identity provider’s token. "
                + "Check that the deployment trusts this identity provider and that your account may use the database."
        ),
        RefusalCase(
            mechanism: .gssapi, code: 11,
            message: "Authentication failed: $external has no user for this identity. Ask the deployment’s administrator to add one."
        ),
        RefusalCase(
            mechanism: .oidc, code: 334,
            message: "Authentication failed: the server doesn’t offer MONGODB-OIDC for this user. Choose another mechanism, or Automatic."
        ),
    ]

    @Test("The server's refusals read as sentences for each mechanism, keeping the server's code", arguments: refusals)
    func refusalSentences(_ testCase: RefusalCase) {
        let refusal = ServerError(code: testCase.code, codeName: "Refused", message: "Authentication failed with tangoyankee+wombat.")
        let mapped = ErrorMapping.authenticationError(refusal, mechanism: testCase.mechanism)
        #expect(mapped == .server(ServerError(code: testCase.code, codeName: "Refused", message: testCase.message)))
        #expect(!ModelTestSupport.text(mapped.errorDescription ?? "", leaks: "tangoyankee+wombat"))
    }

    @Test("Identity provider failures read as sentences that never quote a token")
    func providerFailures() {
        let failures: [OIDCFlowError] = [
            .declined, .insecureIssuer("http://login.example.com"), .insecureEndpoint("https://login.example.com"),
            .discoveryFailed(issuer: "https://login.example.com", reason: "it answered with HTTP status 500"),
            .issuerMismatch(expected: "https://login.example.com", found: "https://other.example.com"), .redirectPortInUse(27097),
            .listenerFailed("no network"), .timedOut(.seconds(300)), .providerRefused(error: "access_denied", description: nil),
            .tokenRefused(error: "invalid_grant", description: "The refresh token expired."), .malformedTokenResponse("it has no access token"),
            .unreachable("The Internet connection appears to be offline."),
        ]
        for failure in failures {
            let text = failure.databaseError.errorDescription ?? ""
            #expect(text.hasSuffix(".") && text.first?.isUppercase == true, "\(text)")
        }
        #expect(OIDCFlowError.timedOut(.seconds(300)).databaseError.errorDescription?.contains("within 5 minutes") == true)
        #expect(OIDCFlowError.providerRefused(error: "access_denied", description: String(repeating: "x", count: 500)).databaseError.errorDescription.map {
            $0.count < 300
        } == true)
    }
}
