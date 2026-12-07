import Foundation
import Testing
@testable import PuggleDBKit

/// Signing in to Amazon Redshift with IAM credentials and with AWS Secrets Manager: what each provider asks AWS for,
/// what it hands each connection, and when it asks again. Also the AWS settings' saved form, the cluster or workgroup a
/// profile's AWS calls name, and why a connection failed as AWS tells it. Every request goes to a scripted AWS endpoint
/// on 127.0.0.1.
@Suite("Redshift IAM and Secrets Manager sign-ins", .timeLimit(.minutes(1)))
struct RedshiftAWSSignInTests {
    typealias Support = RedshiftAWSTestSupport

    /// A connection to "examplecluster" in us-east-1 as "alice", whose AWS keys are the test access key.
    static func context(_ authentication: RedshiftAuthentication, deployment: RedshiftDeployment = .provisioned, host: String? = nil,
                        user: String = "alice", region: String = "") -> RedshiftSignInContext {
        let defaultHost = deployment == .provisioned ? "examplecluster.c0ffee123abc.us-east-1.redshift.amazonaws.com"
            : "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com"
        let profile = RedshiftProfile(deployment: deployment, host: host ?? defaultHost, user: user, region: region, authentication: authentication,
                                      aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: AuroraTestSupport.credentials.accessKeyID)))
        return RedshiftSignInContext(profile: profile, secrets: ConnectionSecrets(awsSecretAccessKey: AuroraTestSupport.credentials.secretAccessKey),
                                     environment: [:])
    }

    /// An IAM provider that sends to the scripted endpoint without waiting.
    static func iamProvider(_ settings: RedshiftIAMSettings, _ context: RedshiftSignInContext) throws -> RedshiftAWSIAMCredentialProvider {
        try RedshiftAWSIAMCredentialProvider(settings: settings, context: context, http: AuroraTestSupport.http, keyCache: RedshiftAWSKeyCache())
    }

    /// A `GetClusterCredentials` reply with the password `password`, expiring `expiresIn` seconds from now.
    static func clusterCredentials(_ password: String, user: String = "IAMA:alice", expiresIn seconds: TimeInterval = 900) -> TestHTTPServer.Response {
        Support.redshift("GetClusterCredentials", "<DbUser>\(user)</DbUser><DbPassword>\(password)</DbPassword>"
            + "<Expiration>\(AWSTimestamp.text(Date().addingTimeInterval(seconds)))</Expiration>")
    }

    /// The password of a password credential.
    static func password(_ credential: RedshiftCredential) -> String? {
        guard case .password(let password) = credential else { return nil }
        return password.password
    }

    // MARK: IAM

    @Test("IAM credentials ask for the profile's user with auto-create, groups, duration and the connection's database, and are kept for each database until refused: catches a new GetClusterCredentials for every connection")
    func iamDatabaseUser() async throws {
        let count = LockedValue(0)
        let settings = RedshiftIAMSettings(autoCreate: true, databaseGroups: ["readers", " "], durationSeconds: 1800)
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            Self.clusterCredentials("pw-" + String(count.withLock { $0 += 1; return $0 }))
        }) { endpoint in
            let provider = try Self.iamProvider(settings, Self.context(.iam(settings)))
            let first = try await provider.credential(for: "sales")
            guard case .password(let credential) = first else { throw DatabaseError.configuration(message: "Not a password.") }
            #expect(credential.user == "IAMA:alice" && credential.password == "pw-1")
            #expect(abs((credential.expiration ?? .distantPast).timeIntervalSinceNow - 900) < 60)
            #expect(Self.password(try await provider.credential(for: "sales")) == "pw-1")
            #expect(Self.password(try await provider.credential(for: "dev")) == "pw-2")
            await provider.credentialRefused()
            #expect(Self.password(try await provider.credential(for: "sales")) == "pw-3")
            return endpoint.calls
        }
        #expect(calls.count == 3 && calls.allSatisfy { $0.signatureMatches && $0.region == "us-east-1" })
        #expect(calls[0].form == ["Action": "GetClusterCredentials", "Version": "2012-12-01", "DbUser": "alice", "DbName": "sales",
                                  "DurationSeconds": "1800", "AutoCreate": "true", "DbGroups.DbGroup.1": "readers",
                                  "ClusterIdentifier": "examplecluster"])
        #expect(calls[1].form["DbName"] == "dev" && calls[2].form["DbName"] == "sales")
    }

    @Test("Credentials about to expire are asked for again, and connections asking at once share one request: catches a sign-in with a password that expires mid-handshake")
    func iamRefreshAndSharing() async throws {
        let count = LockedValue(0)
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            let number = count.withLock { $0 += 1; return $0 }
            try? await Task.sleep(for: .milliseconds(200))
            return Self.clusterCredentials("pw-\(number)", expiresIn: number == 1 ? 30 : 900)
        }) { endpoint in
            let settings = RedshiftIAMSettings(databaseUser: "loader")
            let provider = try Self.iamProvider(settings, Self.context(.iam(settings)))
            #expect(Self.password(try await provider.credential(for: "dev")) == "pw-1")
            async let first = provider.credential(for: "dev")
            async let second = provider.credential(for: "dev")
            let both = try await [first, second].map(Self.password)
            #expect(both == ["pw-2", "pw-2"])
            return endpoint.calls
        }
        #expect(calls.count == 2 && calls.allSatisfy { $0.form["DbUser"] == "loader" && $0.form["AutoCreate"] == nil })
    }

    @Test("A workgroup signs in as the IAM identity with Redshift Serverless's GetCredentials, through the public provider: catches the IAM identity's sign-in asking for a user by name")
    func iamIdentityServerless() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            let expiration = Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
            return AWSReplies.json(#"{"dbUser": "IAMR:Analyst", "dbPassword": "sls/pass", "expiration": \#(expiration)}"#)
        }) { endpoint in
            let settings = RedshiftIAMSettings(databaseUser: "ignored", usesIAMIdentity: true)
            let context = Self.context(.iam(settings), deployment: .serverless)
            #expect(try context.profile.authentication.credentialProvider(in: context) is RedshiftAWSIAMCredentialProvider)
            let credential = try await Self.iamProvider(settings, context).credential(for: "dev")
            #expect(credential == .password(RedshiftPasswordCredential(user: "IAMR:Analyst", password: "sls/pass", expiration: credential.expiration)))
            return endpoint.calls
        }
        #expect(calls.count == 1 && calls[0].service == "redshift-serverless" && calls[0].target == "RedshiftServerless.GetCredentials")
        #expect(calls[0].json == AWSJSONValue.parse(Data(#"{"workgroupName": "default-workgroup", "dbName": "dev", "durationSeconds": 900}"#.utf8)))
    }

    @Test("IAM credentials without a user to ask for, or without AWS keys, say what to enter: catches a sign-in sent to AWS with no DbUser")
    func iamMissingSettings() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ _ in Self.clusterCredentials("pw") }) { endpoint in
            let noUser = Self.context(.iam(RedshiftIAMSettings()), user: " ")
            #expect(throws: DatabaseError.configuration(message: "Enter the database user to sign in to Amazon Redshift as with IAM credentials, or "
                + "choose to sign in as the IAM identity.")) {
                try noUser.profile.authentication.credentialProvider(in: noUser)
            }
            var noKeys = Self.context(.iam(RedshiftIAMSettings()))
            noKeys.secrets = ConnectionSecrets()
            let provider = try Self.iamProvider(RedshiftIAMSettings(), noKeys)
            await #expect(throws: DatabaseError.configuration(message: "Enter the secret access key for AKIA… in the connection’s AWS settings.")) {
                try await provider.credential(for: "dev")
            }
            return endpoint.calls
        }
        #expect(calls.isEmpty)
    }

    // MARK: AWS Secrets Manager

    @Test("A secret is read in its ARN's region, its user and password sign in, and it's read again only after a while or a refusal: catches a rotated password kept after Redshift refused it")
    func secretsManager() async throws {
        let count = LockedValue(0)
        let arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf"
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            let number = count.withLock { $0 += 1; return $0 }
            return RedshiftAWSSecretTests.secretReply(#"{"username": "awsuser", "password": "pw-\#(number)"}"#, arn: arn)
        }) { endpoint in
            // A custom domain and no region: the ARN's region serves.
            let settings = RedshiftSecretsManagerSettings(secretID: " " + arn + " ")
            let context = Self.context(.secretsManager(settings), host: "warehouse.example.com")
            #expect(try context.profile.authentication.credentialProvider(in: context) is RedshiftAWSSecretCredentialProvider)
            let provider = try RedshiftAWSSecretCredentialProvider(settings: settings, context: context, http: AuroraTestSupport.http,
                                                                   keyCache: RedshiftAWSKeyCache())
            #expect(try await provider.credential(for: "dev") == .password(RedshiftPasswordCredential(user: "awsuser", password: "pw-1")))
            #expect(Self.password(try await provider.credential(for: "sales")) == "pw-1")
            await provider.credentialRefused()
            #expect(Self.password(try await provider.credential(for: "dev")) == "pw-2")
            return endpoint.calls
        }
        #expect(calls.count == 2 && calls.allSatisfy { $0.service == "secretsmanager" && $0.region == "us-west-2" && $0.signatureMatches })
        #expect(calls[0].json == .object(["SecretId": .string(arn)]))
    }

    @Test("A secret named by its ARN gives the connection's other AWS calls its region too when neither the connection nor its host names one: Test Connection's AWS keys and why a connection failed: catches Test Connection asking for a region the sign-in itself doesn't need")
    func secretRegionForOtherCalls() async throws {
        let arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf"
        var context = Self.context(.secretsManager(RedshiftSecretsManagerSettings(secretID: " " + arn + " ")), host: "10.1.2.3")
        context.profile.clusterIdentifier = "examplecluster"
        #expect(context.profile.effectiveRegion.isEmpty)
        let aws = try #require(context.profile.aws)
        let client = try await aws.client(in: context)
        #expect(client.region == "us-west-2")
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            Support.clusters([Support.cluster("examplecluster", status: "paused", availability: "Unavailable")])
        }) { endpoint in
            let paused = await aws.unreachableExplanation(in: context, http: AuroraTestSupport.http, keyCache: RedshiftAWSKeyCache())
            #expect(paused?.contains("“examplecluster” is paused") == true)
            return endpoint.calls
        }
        #expect(calls.count == 1 && calls[0].region == "us-west-2" && calls[0].form["ClusterIdentifier"] == "examplecluster")

        // A secret's name, another service's ARN and another way of signing in name no region.
        for authentication in [RedshiftAuthentication.secretsManager(RedshiftSecretsManagerSettings(secretID: "prod")),
                               .secretsManager(RedshiftSecretsManagerSettings(secretID: "arn:aws:kms:us-west-2:123456789012:key/prod")),
                               .iam(RedshiftIAMSettings())] {
            var other = context
            other.profile.authentication = authentication
            await #expect(throws: RedshiftAWSSettings.noRegion(for: other.profile)) { try await aws.client(in: other) }
        }
    }

    @Test("Secrets Manager without a secret named says so before anything is sent: catches an empty SecretId sent to AWS")
    func secretMissing() {
        let context = Self.context(.secretsManager(RedshiftSecretsManagerSettings(secretID: "  ")))
        #expect(throws: DatabaseError.configuration(message: "Enter the name or ARN of the secret in AWS Secrets Manager.")) {
            try context.profile.authentication.credentialProvider(in: context)
        }
    }

    // MARK: Why a connection failed

    @Test("A connection that failed hears from AWS that its cluster is paused, and nothing when keys are missing or a profile can't be read: catches a paused cluster reported as a timeout")
    func unreachable() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ _ in
            Support.clusters([Support.cluster("examplecluster", status: "paused", availability: "Unavailable")])
        }) { endpoint in
            let context = Self.context(.password)
            let aws = try #require(context.profile.aws)
            let paused = await aws.unreachableExplanation(in: context, http: AuroraTestSupport.http, keyCache: RedshiftAWSKeyCache())
            #expect(paused?.contains("“examplecluster” is paused") == true)
            var noKeys = context
            noKeys.secrets = ConnectionSecrets()
            #expect(await aws.unreachableExplanation(in: noKeys) == nil)
            let profileKeys = RedshiftAWSSettings(credentials: .profile(name: "analyst"))
            #expect(await profileKeys.unreachableExplanation(for: context.profile, secrets: context.secrets, environment: [:]) == nil)
            return endpoint.calls
        }
        #expect(calls.count == 1 && calls[0].action == "DescribeClusters" && calls[0].form["ClusterIdentifier"] == "examplecluster")
    }

    // MARK: Settings

    @Test("AWS settings are kept as a kind and its fields, and fields or kinds this version doesn't know read as defaults: catches a connection lost to a newer kind of AWS keys")
    func settingsCoding() throws {
        let sources: [RedshiftAWSCredentialSource] = [.accessKey(accessKeyID: "AKIAEXAMPLE"), .environment, .profile(name: "analytics")]
        for source in sources {
            let data = try JSONEncoder().encode(RedshiftAWSSettings(credentials: source))
            #expect(try JSONDecoder().decode(RedshiftAWSSettings.self, from: data) == RedshiftAWSSettings(credentials: source))
        }
        let profile = String(decoding: try JSONEncoder().encode(RedshiftAWSCredentialSource.profile(name: "analytics")), as: UTF8.self)
        #expect(profile == #"{"kind":"profile","name":"analytics"}"# || profile == #"{"name":"analytics","kind":"profile"}"#)
        let unknown = try JSONDecoder().decode(RedshiftAWSSettings.self, from: Data(#"{"credentials": {"kind": "instanceRole"}}"#.utf8))
        #expect(unknown == RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "")))
        #expect(try JSONDecoder().decode(RedshiftIAMSettings.self, from: Data("{}".utf8)) == RedshiftIAMSettings())
        #expect(try JSONDecoder().decode(RedshiftSecretsManagerSettings.self, from: Data("{}".utf8)) == RedshiftSecretsManagerSettings())
        #expect(sources.map(\.displayName) == ["Access Key", "Environment Variables", "AWS Profile"])
        #expect(RedshiftAWSSettings(credentials: .profile(name: "analytics")).secretKinds.isEmpty)
    }

    @Test("A profile's AWS calls name its cluster or workgroup, and its host as a custom domain only when it may be one: catches an IP address sent to AWS as a custom domain")
    func awsTarget() {
        func target(_ deployment: RedshiftDeployment, _ host: String, cluster: String = "", workgroup: String = "") -> RedshiftAWSTarget {
            RedshiftProfile(deployment: deployment, host: host, clusterIdentifier: cluster, workgroupName: workgroup).awsTarget
        }
        #expect(target(.provisioned, "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com") == .cluster("examplecluster"))
        #expect(target(.provisioned, " Warehouse.Example.COM. ") == .cluster("", customDomain: "warehouse.example.com"))
        #expect(target(.provisioned, "warehouse.example.com", cluster: "prod") == .cluster("prod", customDomain: "warehouse.example.com"))
        #expect(target(.serverless, "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com") == .workgroup("default-workgroup"))
        #expect(target(.serverless, "data.example.com") == .workgroup("", customDomain: "data.example.com"))
        #expect(target(.provisioned, "127.0.0.1", cluster: "examplecluster") == .cluster("examplecluster"))
        #expect(target(.provisioned, "localhost") == .cluster("") && target(.provisioned, "::1") == .cluster(""))
        #expect(target(.provisioned, "vpce-0123-abcd.redshift.us-east-1.vpce.amazonaws.com") == .cluster(""))
    }
}
