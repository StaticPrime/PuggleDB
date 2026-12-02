import Foundation
import Testing
@testable import PuggleDBKit

/// Reading sign-in secrets from AWS Secrets Manager: the request, the managed master secret’s shape and the shape of
/// secrets people make, the region an ARN names, and refusals that never show the password.
@Suite("Aurora secrets", .timeLimit(.minutes(1)))
struct AWSSecretsManagerTests {
    static let managedARN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-puggledb-test-0001-PuG0x1"

    /// Reads `id` from a stub answering with `reply`.
    static func read(_ id: String, region: String = "us-east-1", reply: @escaping AuroraAWSStub.Respond) async throws -> (RDSSecret, [AuroraAWSStub.Call]) {
        try await AuroraTestSupport.withStub(reply) { stub in
            (try await AuroraTestSupport.secretsManager.secret(id, region: region, credentials: AuroraTestSupport.credentials), stub.calls)
        }
    }

    /// The error reading `id` from a stub answering with `reply`.
    static func failure(_ id: String, reply: @escaping AuroraAWSStub.Respond) async throws -> AWSServiceError? {
        try await AuroraTestSupport.withStub(reply) { _ in
            await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.secretsManager.secret(id, region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
        }
    }

    @Test("A managed master secret is read with GetSecretValue and gives its user name and password: catches the secret asked for in the wrong protocol")
    func managedSecret() async throws {
        let (secret, calls) = try await Self.read(Self.managedARN) { _ in
            AuroraFixtures.secret(#"{"username":"admin","password":"Zebra-28-characters-long-pw!"}"#, arn: Self.managedARN)
        }
        #expect(secret == RDSSecret(username: "admin", password: "Zebra-28-characters-long-pw!"))
        let call = try #require(calls.first)
        #expect(calls.count == 1 && call.signatureMatches && call.service == "secretsmanager" && call.region == "us-east-1")
        #expect(call.action == "secretsmanager.GetSecretValue" && call.headers["content-type"] == "application/x-amz-json-1.1")
        #expect(call.json == ["SecretId": Self.managedARN] && String(decoding: call.body, as: UTF8.self) == #"{"SecretId":"\#(Self.managedARN)"}"#)
    }

    @Test("A secret someone made gives its host, port (a number or text) and engine too: catches a secret’s endpoint ignored")
    func madeSecret() async throws {
        let (numbered, _) = try await Self.read("prod/aurora/app") { _ in
            AuroraFixtures.secret(#"{"engine":"mysql","host":"puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com","username":"app","#
                + #""password":"p@ss \"quoted\" ü","dbname":"pugshop","port":3306,"dbClusterIdentifier":"puggledb-test"}"#)
        }
        #expect(numbered == RDSSecret(username: "app", password: #"p@ss "quoted" ü"#, host: "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com",
                                      port: 3306, engine: "mysql"))
        let (texted, _) = try await Self.read("prod/aurora/app") { _ in
            AuroraFixtures.secret(#"{"username":"app","password":"","host":"  ","port":" 3307 ","engine":""}"#)
        }
        #expect(texted == RDSSecret(username: "app", password: "", host: nil, port: 3307, engine: nil))
    }

    @Test("A secret’s full ARN is read in its own region whatever the connection’s region says: catches a cross-region secret not found")
    func arnRegion() async throws {
        let arn = "arn:aws:secretsmanager:eu-west-1:123456789012:secret:prod-db-AbCdEf"
        let (_, calls) = try await Self.read(arn, region: "us-east-1") { _ in AuroraFixtures.secret(#"{"username":"a","password":"b"}"#, arn: arn) }
        #expect(calls.first?.region == "eu-west-1" && calls.first?.signatureMatches == true)
        let (_, named) = try await Self.read("arn-like-name", region: "ap-southeast-2") { _ in AuroraFixtures.secret(#"{"username":"a","password":"b"}"#) }
        #expect(named.first?.region == "ap-southeast-2")
    }

    @Test("A binary secret holding the same JSON is read too, and other binary data is refused: catches a secret kept as SecretBinary refused")
    func binarySecret() async throws {
        @Sendable func reply(_ bytes: Data) -> TestHTTPServer.Response {
            let object: [String: Any] = ["ARN": "arn:aws:secretsmanager:us-east-1:123456789012:secret:bin-AbCdEf", "Name": "bin",
                                         "SecretBinary": bytes.base64EncodedString()]
            return TestHTTPServer.Response(status: 200, body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
        }
        let (secret, _) = try await Self.read("bin") { _ in reply(Data(#"{"username":"bin","password":"ary"}"#.utf8)) }
        #expect(secret.username == "bin" && secret.password == "ary")
        let error = try await Self.failure("bin") { _ in reply(Data([0xde, 0xad, 0xbe, 0xef])) }
        #expect(error?.errorDescription == "The secret “bin” holds binary data, not a user name and password.")
    }

    @Test("A secret without a user name and password says what’s missing and never shows the password: catches a password in an alert")
    func unusableSecrets() async throws {
        let plain = try await Self.failure("plain") { _ in AuroraFixtures.secret("zebra-password-text") }
        #expect(plain?.code == "PuggleDB.UnusableSecret" && plain?.errorDescription == "The secret “plain” isn’t JSON, so it holds no user name and password "
            + "PuggleDB can sign in with. Database secrets keep them as JSON, with “username” and “password”, as Amazon RDS does.")
        let noUser = try await Self.failure("half") { _ in AuroraFixtures.secret(#"{"user":"admin","password":"zebra-secret"}"#) }
        #expect(noUser?.errorDescription == "The secret “half” has no “username”, so PuggleDB can’t sign in with it.")
        let neither = try await Self.failure("empty") { _ in AuroraFixtures.secret(#"{"note":"zebra"}"#) }
        #expect(neither?.errorDescription == "The secret “empty” has no “username” and “password”, so PuggleDB can’t sign in with it.")
        for error in [plain, noUser, neither] {
            var dumped = ""
            dump(error, to: &dumped)
            #expect(!(error?.errorDescription ?? "").contains("zebra") && !dumped.contains("zebra-password") && !dumped.contains("zebra-secret"))
        }
    }

    @Test("A missing secret, a denied one and one KMS won’t decrypt are sentences naming the secret or the permission: catches AWS’s raw exception names")
    func refusals() async throws {
        let missing = try await Self.failure(Self.managedARN) { _ in
            AuroraFixtures.jsonError("ResourceNotFoundException", "Secrets Manager can't find the specified secret.", status: 400)
        }
        #expect(missing?.errorDescription == "AWS Secrets Manager has no secret “rds!cluster-puggledb-test-0001-PuG0x1” in us-east-1. Check its name or ARN "
            + "and the region; a secret in another AWS account needs its full ARN.")
        let denied = try await Self.failure("prod/db") { _ in
            AuroraFixtures.jsonError("AccessDeniedException", "User: arn:aws:iam::123456789012:user/puggle is not authorized to perform: "
                + "secretsmanager:GetSecretValue on resource: prod/db because no identity-based policy allows the secretsmanager:GetSecretValue action",
                status: 400)
        }
        #expect(denied?.errorDescription == "These AWS keys aren’t allowed to call secretsmanager:GetSecretValue. Ask whoever manages the AWS account to "
            + "allow secretsmanager:GetSecretValue for the user or role the keys belong to.")
        let undecryptable = try await Self.failure("prod/db") { _ in
            AuroraFixtures.jsonError("DecryptionFailure", "Secrets Manager can't decrypt the protected secret text using the provided KMS key.", status: 400)
        }
        #expect(undecryptable?.errorDescription?.hasPrefix("AWS Secrets Manager couldn’t decrypt the secret.") == true)
        let expired = try await Self.failure("prod/db") { _ in
            AuroraFixtures.jsonError("ExpiredTokenException", "The security token included in the request is expired", status: 400)
        }
        #expect(expired?.isCredentialFailure == true && expired?.errorDescription?.hasPrefix("The temporary AWS credentials have expired") == true)
    }

    @Test("An empty secret name is refused before anything is sent: catches a request for the secret “”")
    func emptyName() async throws {
        let (error, calls) = try await AuroraTestSupport.withStub({ _ in AuroraFixtures.secret("{}") }) { stub in
            let error = await #expect(throws: AWSServiceError.self) {
                try await AuroraTestSupport.secretsManager.secret("  ", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            }
            return (error, stub.calls)
        }
        #expect(calls.isEmpty && error?.errorDescription == "Enter the name or ARN of the secret in AWS Secrets Manager.")
    }
}
