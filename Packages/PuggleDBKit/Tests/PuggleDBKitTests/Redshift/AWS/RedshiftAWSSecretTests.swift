import Foundation
import Testing
@testable import PuggleDBKit

/// Amazon Redshift's secrets in AWS Secrets Manager: what's read from them, which region they're read in, and the
/// sentences for secrets PuggleDB can't sign in with. Every request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("Redshift secrets in AWS Secrets Manager", .timeLimit(.minutes(1)))
struct RedshiftAWSSecretTests {
    typealias Support = RedshiftAWSTestSupport

    /// A `GetSecretValue` reply holding `secretString`.
    static func secretReply(_ secretString: String, arn: String = "arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf") -> TestHTTPServer.Response {
        let object: [String: Any] = ["ARN": arn, "Name": "prod", "SecretString": secretString, "VersionId": "v1", "VersionStages": ["AWSCURRENT"]]
        return AWSReplies.json(String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self))
    }

    @Test("A provisioned cluster's secret gives its user, password, host, port, database and cluster, and a full ARN is read in its own region: catches a secret in us-west-2 asked for in us-east-1")
    func provisionedSecret() async throws {
        let text = #"{"engine": "redshift", "host": " examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com ", "username": "awsuser", "#
            + #""password": "p@ss\\word ", "dbname": "sales", "dbClusterIdentifier": "examplecluster", "port": "5440"}"#
        let (secret, calls) = try await ScriptedAWSEndpoint.with({ _ in Self.secretReply(text) }) { endpoint in
            (try await Support.client(region: "us-east-1").secret(" arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf "), endpoint.calls)
        }
        let call = try #require(calls.first)
        #expect(call.service == "secretsmanager" && call.region == "us-west-2" && call.target == "secretsmanager.GetSecretValue" && call.signatureMatches)
        #expect(call.json == .object(["SecretId": .string("arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf")]))
        #expect(secret == RedshiftAWSSecret(username: "awsuser", password: "p@ss\\word ", host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com",
                                            port: 5440, databaseName: "sales", clusterIdentifier: "examplecluster", engine: "redshift"))
        #expect(!String(describing: secret).contains("p@ss") && !String(reflecting: secret).contains("p@ss"))
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("p@ss"))
    }

    @Test("A Serverless namespace's secret gives its namespace, a name is read in the client's region, and SecretBinary is read too: catches secrets kept as binary refused")
    func serverlessSecret() async throws {
        let text = #"{"username": "admin", "password": "pw", "namespaceName": "default-namespace", "port": 5439}"#
        let binary = Data(text.utf8).base64EncodedString()
        let (secret, calls) = try await ScriptedAWSEndpoint.with({ _ in
            AWSReplies.json(#"{"ARN": "arn:aws:secretsmanager:eu-west-1:123456789012:secret:sls-AbCdEf", "Name": "sls", "SecretBinary": "\#(binary)"}"#)
        }) { endpoint in
            (try await Support.client(region: "eu-west-1").secret("sls"), endpoint.calls)
        }
        #expect(calls.first?.region == "eu-west-1" && calls.first?.json == .object(["SecretId": .string("sls")]))
        #expect(secret.namespaceName == "default-namespace" && secret.port == 5439 && secret.host == nil && secret.username == "admin")
    }

    @Test("Secrets PuggleDB can't sign in with say why without the password, and a missing secret names itself and the region: catches a password shown in an error")
    func unusableSecrets() async throws {
        try await ScriptedAWSEndpoint.with({ call in
            switch call.json?.string("SecretId") {
            case "no-password": Self.secretReply(#"{"username": "awsuser", "pass": "hunter2"}"#)
            case "not-json": Self.secretReply("hunter2")
            default: AWSReplies.jsonError("ResourceNotFoundException", "Secrets Manager can't find the specified secret.", status: 400)
            }
        }) { endpoint in
            let client = Support.client()
            let noPassword = await #expect(throws: AWSServiceError.self) { try await client.secret("no-password") }
            #expect(noPassword?.errorDescription == "The secret “no-password” has no “password”, so PuggleDB can’t sign in with it.")
            let notJSON = await #expect(throws: AWSServiceError.self) { try await client.secret("not-json") }
            #expect(notJSON?.errorDescription?.hasPrefix("The secret “not-json” isn’t JSON") == true && notJSON?.errorDescription?.contains("hunter2") == false)
            let missing = await #expect(throws: AWSServiceError.self) { try await client.secret("prod") }
            #expect(missing?.errorDescription?.hasPrefix("AWS Secrets Manager has no secret “prod” in us-east-1.") == true)
            let empty = await #expect(throws: AWSServiceError.self) { try await client.secret("  ") }
            #expect(empty?.errorDescription == "Enter the name or ARN of the secret in AWS Secrets Manager.")
            #expect(endpoint.calls.count == 3)
        }
    }
}
