import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Who may call the local Redshift stand-in's fake AWS endpoint: Signature Version 4 as AWS checks it, AWS STS's role
/// sessions and their expiry, the role Redshift takes on for COPY, AWS Secrets Manager's secrets, and the AWS profiles
/// PuggleDB reads (a role taken on with a source profile's keys, and an IAM Identity Center sign-in).
@Suite("Redshift stand-in AWS: keys, roles and secrets", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSSecurityTests {
    typealias Support = RedshiftStandInAWSTestSupport

    static let samlRole = "arn:aws:iam::123456789012:role/puggledb-saml"
    static let copyRole = "arn:aws:iam::123456789012:role/puggledb-copy"

    @Test("Requests signed with the wrong secret, an unknown key or no signature at all are refused in each protocol's words, and every request is recorded: catches a stand-in that takes any keys")
    func signatures() async throws {
        try await Support.withStandIn { standIn, host in
            let configuration = standIn.configuration
            let wrongSecret = Support.client(standIn, credentials: AWSCredentials(accessKeyID: configuration.accessKeyID, secretAccessKey: "not-the-secret"))
            let mismatch = await Support.awsError { try await wrongSecret.clusters() }
            #expect(mismatch?.code == "SignatureDoesNotMatch" && mismatch?.status == 403 && mismatch?.isCredentialFailure == true)
            let unknown = Support.client(standIn, credentials: AWSCredentials(accessKeyID: "AKIAPUGGLEDBUNKNOWN1", secretAccessKey: "whatever"))
            #expect(await Support.awsError { try await unknown.clusters() }?.code == "InvalidClientTokenId")
            #expect(await Support.awsError { try await unknown.workgroups() }?.code == "UnrecognizedClientException")
            #expect(await Support.awsError { try await wrongSecret.secret(RedshiftStandInSecretsAPI.clusterSecretName) }?.code == "InvalidSignatureException")
            let unsigned = try await Support.post(standIn.endpoints.awsURL, form: [("Action", "DescribeClusters"), ("Version", "2012-12-01")])
            #expect(unsigned.status == 403 && unsigned.text.contains("<Code>MissingAuthenticationToken</Code>"))
            let index = try await Support.send(standIn.endpoints.awsURL)
            #expect(index.status == 200 && index.text.contains("fake AWS endpoint"))
            #expect(await Support.requests(host) == ["redshift DescribeClusters 403", "redshift DescribeClusters 403", "redshift-serverless ListWorkgroups 400",
                                                     "secretsmanager GetSecretValue 400", "redshift DescribeClusters 403", "standin Index 200"])
        }
    }

    @Test("AWS STS: the test keys' identity, a role taken on with them whose keys and token sign Redshift's calls as the role, and those keys refused as expired once everything expires; a role outside the account or too long a session is refused: catches role sessions the endpoint can't check")
    func assumeRole() async throws {
        try await Support.withStandIn { standIn, host in
            let region = standIn.configuration.region
            let me = try await Support.sts.callerIdentity(region: region, credentials: standIn.configuration.credentials)
            #expect(me.account == "123456789012" && me.arn == "arn:aws:iam::123456789012:user/puggledb-tester")
            let role = try await Support.sts.assumeRole(roleARN: Self.samlRole, sessionName: "puggle-tests", durationSeconds: 900, region: region,
                                                        credentials: standIn.configuration.credentials)
            #expect(role.credentials.accessKeyID.hasPrefix("ASIA") && role.credentials.sessionToken != nil)
            #expect(role.assumedRoleARN == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/puggle-tests")
            #expect(abs(role.expiration.timeIntervalSinceNow - 900) < 30)
            let asRole = try await Support.sts.callerIdentity(region: region, credentials: role.credentials)
            #expect(asRole.arn == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/puggle-tests")
            let client = Support.client(standIn, credentials: role.credentials)
            #expect(try await client.clusters().count == 2)
            let login = try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .iamIdentity)
            #expect(login.user == "IAMR:puggledb-saml")
            #expect(await host.credentials.last?.requestedBy == "arn:aws:sts::123456789012:assumed-role/puggledb-saml/puggle-tests")
            standIn.expireEverything()
            let expired = await Support.awsError { try await client.clusters() }
            #expect(expired?.code == "ExpiredToken" && expired?.isCredentialFailure == true)
            let outside = await Support.awsError {
                try await Support.sts.assumeRole(roleARN: "arn:aws:iam::123456789012:role/puggledb-nobody", sessionName: "x1", region: region,
                                                 credentials: standIn.configuration.credentials)
            }
            #expect(outside?.code == "AccessDenied" && outside?.status == 403)
            let tooLong = await Support.awsError {
                try await Support.sts.assumeRole(roleARN: Self.samlRole, sessionName: "x1", durationSeconds: 7200, region: region,
                                                 credentials: standIn.configuration.credentials)
            }
            #expect(tooLong?.code == "ValidationError")
        }
    }

    @Test("The role Redshift takes on for COPY may describe nothing, get no database password and read no secret, each refused as AWS words it: catches PuggleDB sentences for AccessDenied never tried against a real refusal")
    func copyRole() async throws {
        try await Support.withStandIn { standIn, _ in
            let role = try await Support.sts.assumeRole(roleARN: Self.copyRole, sessionName: "copy-check", region: standIn.configuration.region,
                                                        credentials: standIn.configuration.credentials)
            let client = Support.client(standIn, credentials: role.credentials)
            let describe = await Support.awsError { try await client.clusters() }
            #expect(describe?.code == "AccessDenied" && describe?.isAccessDenied == true)
            #expect(describe?.message.contains("is not authorized to perform: redshift:DescribeClusters") == true)
            let password = await Support.awsError { try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .databaseUser("puggle")) }
            #expect(password?.code == "AccessDenied" && password?.message.contains("dbuser:puggledb-test/puggle") == true)
            #expect(await Support.awsError { try await client.workgroups() }?.code == "AccessDeniedException")
            #expect(await Support.awsError { try await client.secret(RedshiftStandInSecretsAPI.clusterSecretName) }?.code == "AccessDeniedException")
        }
    }

    @Test("AWS Secrets Manager holds the seeded user puggle's secrets for the cluster and the workgroup, shaped as Redshift's, and the admin passwords Redshift manages, by name or ARN: catches the secret sign-in reading fields the stand-in doesn't send")
    func secrets() async throws {
        try await Support.withStandIn { standIn, _ in
            let client = Support.client(standIn)
            let cluster = try await client.secret(RedshiftStandInSecretsAPI.clusterSecretName)
            #expect(cluster.username == "puggle" && cluster.password == "Puggle-Test-1" && cluster.engine == "redshift" && cluster.port == 5439)
            #expect(cluster.host == standIn.configuration.host(ofCluster: "puggledb-test") && cluster.clusterIdentifier == "puggledb-test")
            #expect(cluster.databaseName == "dev")
            let workgroup = try await client.secret(RedshiftStandInSecretsAPI.serverlessSecretName)
            #expect(workgroup.namespaceName == "puggledb-ns" && workgroup.host == standIn.configuration.host(ofWorkgroup: "puggledb-wg"))
            let arn = try #require(try await client.cluster("puggledb-test").adminPasswordSecretARN)
            let admin = try await client.secret(arn)
            #expect(admin.username == "puggle_admin" && admin.password == "Puggle-Admin-1")
            #expect(try await client.secret("redshift!puggledb-ns-puggle_admin").username == "puggle_admin")
            let missing = await Support.awsError { try await client.secret("puggledb/nope") }
            #expect(missing?.code == "ResourceNotFoundException" && missing?.isNotFound == true)
        }
    }

    @Test("A secret changed in place, as a rotation changes it, gives its new password under a new version while the old value stays as AWSPREVIOUS, by name or either form of its ARN; an unknown secret changes nothing: catches the secret sign-in's reading again after a refusal never tried")
    func rotatedSecret() async throws {
        try await Support.withStandIn { standIn, _ in
            let client = Support.client(standIn)
            let name = RedshiftStandInSecretsAPI.clusterSecretName
            func value(_ stage: String, of id: String = name) async throws -> AWSJSONValue {
                try await client.http.json(service: "secretsmanager", target: "secretsmanager", operation: "GetSecretValue",
                                           ["SecretId": id, "VersionStage": stage], region: client.region, credentials: client.credentials)
            }
            let before = try await value("AWSCURRENT")
            #expect(await Support.awsError { try await value("AWSPREVIOUS") }?.code == "ResourceNotFoundException")
            #expect(standIn.rotateSecret(named: name, to: "Puggle-Rotated-2"))
            let rotated = try await client.secret(name)
            #expect(rotated.password == "Puggle-Rotated-2" && rotated.username == "puggle" && rotated.port == 5439 && rotated.clusterIdentifier == "puggledb-test")
            let current = try await value("AWSCURRENT")
            let previous = try await value("AWSPREVIOUS")
            #expect(current.string("VersionId") != before.string("VersionId") && previous.string("VersionId") == before.string("VersionId"))
            #expect(previous.string("SecretString")?.contains("\"password\":\"Puggle-Test-1\"") == true)
            let arn = try #require(current.string("ARN"))
            #expect(standIn.rotateSecret(named: arn, to: "Puggle-Rotated-3"))
            #expect(try await client.secret(arn).password == "Puggle-Rotated-3")
            #expect(try await value("AWSPREVIOUS").string("SecretString")?.contains("Puggle-Rotated-2") == true)
            #expect(standIn.rotateSecret(named: String(arn.dropLast(7)), to: "Puggle-Rotated-4"))
            #expect(try await client.secret(name).password == "Puggle-Rotated-4")
            #expect(!standIn.rotateSecret(named: "puggledb/nope", to: "x"))
            #expect(try await client.secret(RedshiftStandInSecretsAPI.serverlessSecretName).password == "Puggle-Test-1")
        }
    }

    @Test("rs-aws's AWS profiles against the stand-in: a role taken on with a source profile's keys, and an IAM Identity Center profile whose kept sign-in the portal turns into the permission set's keys; both describe clusters: catches profile paths only scripted replies ever answered")
    func profiles() async throws {
        try await Support.withStandIn { standIn, host in
            let configuration = standIn.configuration
            let config = """
                [profile standin-role]
                role_arn = \(Self.samlRole)
                source_profile = standin-keys
                region = \(configuration.region)
                [profile standin-sso]
                sso_session = corp
                sso_account_id = \(configuration.account)
                sso_role_name = \(standIn.endpoints.identityCenterRoleName)
                region = \(configuration.region)
                [sso-session corp]
                sso_start_url = https://puggledb-test.awsapps.com/start
                sso_region = \(configuration.region)
                """
            let keys = "[standin-keys]\naws_access_key_id = \(configuration.accessKeyID)\naws_secret_access_key = \(configuration.secretAccessKey)\n"
            let token = standIn.identityProviders.identityCenterAccessToken(for: .bob)
            let expires = AWSTimestamp.text(Date().addingTimeInterval(3600))
            // The cache file's name is the SHA-1 of the sso-session's name, "corp".
            let signIn = #"{"startUrl": "https://puggledb-test.awsapps.com/start", "region": "\#(configuration.region)", "accessToken": "\#(token)", "expiresAt": "\#(expires)"}"#
            let files = RedshiftStandInAWSMemoryProfileFiles(config: config, credentials: keys, ssoCache: ["ee0bfd2552fbd840c02cc48b6e823320543c450f.json": signIn])
            for name in ["standin-role", "standin-sso"] {
                let profile = RedshiftProfile(host: configuration.host(ofCluster: "puggledb-test"), clusterIdentifier: "puggledb-test", region: "",
                                              aws: RedshiftAWSSettings(credentials: .profile(name: name)))
                let context = RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(), environment: [:], awsProfileFiles: files)
                let client = try await RedshiftAWSSettings(credentials: .profile(name: name)).client(in: context, regionHint: nil, http: Support.http,
                                                                                                     keyCache: RedshiftAWSKeyCache())
                #expect(client.credentials.accessKeyID.hasPrefix("ASIA") && client.region == configuration.region)
                #expect(try await client.cluster("puggledb-test").isAvailable)
                let login = try await client.databaseCredentials(for: .cluster("puggledb-test"), as: .iamIdentity)
                #expect(login.user == (name == "standin-role" ? "IAMR:puggledb-saml" : "IAMR:AWSReservedSSO_PuggleDBRedshiftAccess_"
                    + String(RedshiftStandInDigest.hex(RedshiftStandInDigest.sha256(Array("permission-set|PuggleDBRedshiftAccess".utf8))).prefix(16))))
            }
            let requests = await Support.requests(host)
            #expect(requests.contains("sts AssumeRole 200") && requests.contains("portal.sso GetRoleCredentials 200"))
            #expect(await host.credentials.last?.requestedBy.hasSuffix("/bob@puggledb.test") == true)
        }
    }
}
