import Foundation
@testable import PuggleDBKit
import Testing

@Suite("DynamoDB connection strings")
struct DynamoDBConnectionStringTests {
    @Test("A dynamodb:// link names a region, DynamoDB local or a custom endpoint, with its options: catches localhost read as a region's host or a VPC endpoint read as a region")
    func links() throws {
        let region = try DynamoDBConnectionString.parse("dynamodb://us-east-1?profile=analytics&fips=true&account_id=123456789012").profile
        #expect(region.deployment == .aws && region.region == "us-east-1" && region.usesFIPS && region.accountID == "123456789012")
        #expect(region.aws.keys == .profile(name: "analytics"))

        let local = try DynamoDBConnectionString.parse("dynamodb://localhost:8000?access_key_id=pugshop").profile
        #expect(local.deployment == .local && local.endpointURL.isEmpty && local.effectiveEndpointURL?.absoluteString == "http://localhost:8000")
        #expect(local.aws.keys == .localPlaceholder(accessKeyID: "pugshop"))

        let other = try DynamoDBConnectionString.parse("dynamodb://127.0.0.1:8001").profile
        #expect(other.deployment == .local && other.endpointURL == "http://127.0.0.1:8001")

        let vpce = try DynamoDBConnectionString.parse("dynamodb://vpce-0abc-1def.dynamodb.us-east-1.vpce.amazonaws.com?region=us-east-1").profile
        #expect(vpce.deployment == .customEndpoint && vpce.endpointURL == "https://vpce-0abc-1def.dynamodb.us-east-1.vpce.amazonaws.com")
        #expect(vpce.region == "us-east-1")
    }

    @Test("An endpoint's address says the region, FIPS, dual-stack, the account and China's domain: catches a FIPS host read as a custom endpoint")
    func addresses() throws {
        let plain = try DynamoDBConnectionString.parse("https://dynamodb.eu-west-1.amazonaws.com").profile
        #expect(plain.deployment == .aws && plain.region == "eu-west-1" && !plain.usesFIPS && !plain.usesDualStack)
        let fips = try DynamoDBConnectionString.parse("https://dynamodb-fips.us-east-2.amazonaws.com/").profile
        #expect(fips.deployment == .aws && fips.region == "us-east-2" && fips.usesFIPS)
        let dual = try DynamoDBConnectionString.parse("dynamodb.ap-southeast-2.api.aws").profile
        #expect(dual.deployment == .aws && dual.region == "ap-southeast-2" && dual.usesDualStack)
        let account = try DynamoDBConnectionString.parse("https://123456789012.ddb.us-west-2.amazonaws.com").profile
        #expect(account.deployment == .aws && account.region == "us-west-2" && account.accountID == "123456789012")
        let china = try DynamoDBConnectionString.parse("https://dynamodb.cn-north-1.amazonaws.com.cn").profile
        #expect(china.deployment == .aws && china.region == "cn-north-1")
        let local = try DynamoDBConnectionString.parse("http://localhost:8000").profile
        #expect(local.deployment == .local)
        let custom = try DynamoDBConnectionString.parse("https://dynamo.example.com:8443/base").profile
        #expect(custom.deployment == .customEndpoint && custom.endpointURL == "https://dynamo.example.com:8443/base")
        #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("http://dynamo.example.com:8000") }
    }

    @Test("DAX endpoints keep TLS or not, the cluster's name and its region; a table's ARN gives the region, account and table")
    func daxAndARNs() throws {
        let tls = try DynamoDBConnectionString.parse("daxs://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com").profile
        #expect(tls.deployment == .dax && tls.region == "us-east-1" && tls.dax?.usesTLS == true && tls.dax?.clusterName == "my-cluster")
        #expect(tls.dax?.clusterEndpoint == "my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com")
        let plain = try DynamoDBConnectionString.parse("dax://my-cluster.abc123.dax-clusters.eu-west-1.amazonaws.com:8111").profile
        #expect(plain.dax?.usesTLS == false && plain.dax?.clusterEndpoint.hasSuffix(":8111") == true && plain.region == "eu-west-1")

        let arn = try DynamoDBConnectionString.parse("arn:aws:dynamodb:us-west-2:123456789012:table/Orders/stream/2026-01-01T00:00:00.000")
        #expect(arn.profile.region == "us-west-2" && arn.profile.accountID == "123456789012" && arn.table == "Orders")
        #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("arn:aws:s3:::bucket") }
    }

    @Test("A role's settings come from a link; secrets never do: catches a secret access key read out of a link into the settings")
    func rolesAndSecrets() throws {
        let link = "dynamodb://us-east-1?role_arn=arn:aws:iam::123456789012:role/Analyst&external_id=ext-42&mfa_serial=arn:aws:iam::123456789012:mfa/pug"
            + "&role_session_name=pug&duration_seconds=1800"
        let role = try #require(try DynamoDBConnectionString.parse(link).profile.aws.assumeRole)
        #expect(role == AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:role/Analyst", externalID: "ext-42",
                                              mfaSerial: "arn:aws:iam::123456789012:mfa/pug", roleSessionName: "pug", durationSeconds: 1800))
        for secret in ["secret_access_key=abc", "aws_session_token=abc", "password=abc"] {
            #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("dynamodb://us-east-1?" + secret) }
        }
        #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("dynamodb://key:secret@us-east-1") }
        #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("dynamodb://us-east-1?duration_seconds=60") }
    }

    @Test("Exported AWS keys fill an access key with its secrets, region and expiry, as export lines or a credential process's JSON")
    func pastedKeys() throws {
        let lines = """
            export AWS_ACCESS_KEY_ID=ASIAPUGGLEDBTEST0002
            export AWS_SECRET_ACCESS_KEY="PuggleDBTestSecret"
            export AWS_SESSION_TOKEN=FwoGZXIvYXdzEXAMPLE
            export AWS_CREDENTIAL_EXPIRATION=2026-12-08T10:00:00Z
            export AWS_REGION=eu-central-1
            """
        let exported = try DynamoDBConnectionString.parse(lines)
        #expect(exported.profile.aws.keys == .accessKey(accessKeyID: "ASIAPUGGLEDBTEST0002") && exported.profile.region == "eu-central-1")
        #expect(exported.secrets.awsSecretAccessKey == "PuggleDBTestSecret" && exported.secrets.awsSessionToken == "FwoGZXIvYXdzEXAMPLE")
        #expect(exported.expiration == ISO8601DateFormatter().date(from: "2026-12-08T10:00:00Z"))

        let json = #"{"Version": 1, "AccessKeyId": "AKIAPUGGLEDBTEST0001", "SecretAccessKey": "s3cret", "AccountId": "123456789012"}"#
        let process = try DynamoDBConnectionString.parse(json)
        #expect(process.profile.aws.keys == .accessKey(accessKeyID: "AKIAPUGGLEDBTEST0001") && process.secrets.awsSecretAccessKey == "s3cret")
        #expect(process.profile.accountID == "123456789012" && process.secrets.awsSessionToken == nil)
        #expect(throws: DatabaseError.self) { try DynamoDBConnectionString.parse("export AWS_ACCESS_KEY_ID=AKIAPUGGLEDBTEST0001") }
        #expect(DynamoDBConnectionString.looksLikeConnectionString(lines) && DynamoDBConnectionString.looksLikeConnectionString(json))
    }

    @Test("Each deployment's link reads back to the same settings, and only DynamoDB's text looks like DynamoDB's")
    func roundTrips() throws {
        var aws = DynamoDBProfile(deployment: .aws, region: "us-east-1")
        aws.usesDualStack = true
        aws.accountIDEndpointMode = .required
        aws.aws = AWSConnectionSettings(keys: .profile(name: "analytics"),
                                        assumeRole: AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:role/Analyst", externalID: "x y"))
        var local = DynamoDBProfile(deployment: .local, endpointURL: "http://localhost:8001")
        local.aws.keys = .localPlaceholder(accessKeyID: "pugshop")
        let custom = DynamoDBProfile(deployment: .customEndpoint, region: "us-east-1", endpointURL: "https://vpce-1.dynamodb.us-east-1.vpce.amazonaws.com")
        var dax = DynamoDBProfile(deployment: .dax, region: "us-east-1")
        dax.dax = DynamoDBDAXSettings(clusterEndpoint: "c.abc.dax-clusters.us-east-1.amazonaws.com", usesTLS: true, clusterName: "c")
        dax.aws.keys = .environment
        for profile in [aws, local, custom, dax] {
            let link = DynamoDBConnectionString.format(profile)
            let read = try DynamoDBConnectionString.parse(link).profile
            #expect(read.deployment == profile.deployment, "\(link)")
            #expect(read.region == profile.region && read.endpointURL == profile.endpointURL && read.aws == profile.aws, "\(link)")
            #expect(read.usesDualStack == profile.usesDualStack && read.accountIDEndpointMode == profile.accountIDEndpointMode, "\(link)")
            #expect(read.dax == profile.dax, "\(link)")
            #expect(DynamoDBConnectionString.looksLikeConnectionString(link), "\(link)")
        }
        for other in ["postgresql://localhost/db", "mongodb://localhost", "redshift://cluster", "https://example.com", "jdbc:mysql://x/y"] {
            #expect(!DynamoDBConnectionString.looksLikeConnectionString(other), "\(other)")
        }
    }
}
