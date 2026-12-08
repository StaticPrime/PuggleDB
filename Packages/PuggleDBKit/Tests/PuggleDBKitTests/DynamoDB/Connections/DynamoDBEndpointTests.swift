import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB endpoints")
struct DynamoDBEndpointTests {
    private func host(_ service: DynamoDBService, _ region: String, fips: Bool = false, dualStack: Bool = false, account: String? = nil) -> String {
        DynamoDBEndpoints.host(for: service, region: region, usesFIPS: fips, usesDualStack: dualStack, accountID: account)
    }

    @Test("Hosts for every partition and variant: regional, FIPS, dual-stack, both, account-based, China, GovCloud, the European Sovereign Cloud and the isolated partitions: catches a host AWS doesn't have")
    func hosts() {
        #expect(host(.dynamoDB, "us-east-1") == "dynamodb.us-east-1.amazonaws.com")
        #expect(host(.dynamoDB, "us-east-2", fips: true) == "dynamodb-fips.us-east-2.amazonaws.com")
        #expect(host(.dynamoDB, "eu-west-1", dualStack: true) == "dynamodb.eu-west-1.api.aws")
        #expect(host(.dynamoDB, "ca-west-1", fips: true, dualStack: true) == "dynamodb-fips.ca-west-1.api.aws")
        #expect(host(.dynamoDB, "us-east-1", account: "123456789012") == "123456789012.ddb.us-east-1.amazonaws.com")
        #expect(host(.dynamoDB, "us-east-1", dualStack: true, account: "123456789012") == "123456789012.ddb.us-east-1.api.aws")
        #expect(host(.dynamoDB, "us-east-1", fips: true, account: "123456789012") == "dynamodb-fips.us-east-1.amazonaws.com")
        #expect(host(.dynamoDB, "cn-north-1") == "dynamodb.cn-north-1.amazonaws.com.cn")
        #expect(host(.dynamoDB, "cn-northwest-1", dualStack: true) == "dynamodb.cn-northwest-1.api.amazonwebservices.com.cn")
        #expect(host(.dynamoDB, "us-gov-west-1", fips: true) == "dynamodb.us-gov-west-1.amazonaws.com")
        #expect(host(.dynamoDB, "us-gov-east-1", fips: true, dualStack: true) == "dynamodb-fips.us-gov-east-1.api.aws")
        #expect(host(.dynamoDB, "eusc-de-east-1") == "dynamodb.eusc-de-east-1.amazonaws.eu")
        #expect(host(.dynamoDB, "us-iso-east-1") == "dynamodb.us-iso-east-1.c2s.ic.gov")
        #expect(host(.dynamoDB, "us-isob-east-1") == "dynamodb.us-isob-east-1.sc2s.sgov.gov")
        #expect(host(.dynamoDB, "eu-isoe-west-1") == "dynamodb.eu-isoe-west-1.cloud.adc-e.uk")
        #expect(host(.dynamoDB, "us-isof-south-1") == "dynamodb.us-isof-south-1.csp.hci.ic.gov")
        #expect(host(.dynamoDB, "ap-southeast-7") == "dynamodb.ap-southeast-7.amazonaws.com")
    }

    @Test("DynamoDB Streams' hosts have a dot when regional and a hyphen when dual-stack, and the other services their own: catches streams-dynamodb.us-east-1.amazonaws.com")
    func otherServices() {
        #expect(host(.streams, "us-east-1") == "streams.dynamodb.us-east-1.amazonaws.com")
        #expect(host(.streams, "us-east-1", dualStack: true) == "streams-dynamodb.us-east-1.api.aws")
        #expect(host(.streams, "us-west-2", fips: true) == "streams.dynamodb-fips.us-west-2.amazonaws.com")
        #expect(host(.streams, "us-west-2", fips: true, dualStack: true) == "streams-dynamodb-fips.us-west-2.api.aws")
        #expect(host(.streams, "cn-north-1") == "streams.dynamodb.cn-north-1.amazonaws.com.cn")
        #expect(host(.streams, "us-east-1", account: "123456789012") == "streams.dynamodb.us-east-1.amazonaws.com")
        #expect(host(.cloudWatch, "eu-central-1") == "monitoring.eu-central-1.amazonaws.com")
        #expect(host(.cloudWatch, "us-east-1", fips: true) == "monitoring-fips.us-east-1.amazonaws.com")
        #expect(host(.applicationAutoScaling, "cn-north-1") == "application-autoscaling.cn-north-1.amazonaws.com.cn")
        #expect(host(.kms, "us-east-1", dualStack: true) == "kms.us-east-1.api.aws")
        #expect(host(.kinesis, "us-west-1", fips: true) == "kinesis-fips.us-west-1.amazonaws.com")
        #expect(host(.daxManagement, "us-east-1", fips: true) == "dax.us-east-1.amazonaws.com")
        #expect(host(.applicationAutoScaling, "us-gov-west-1", fips: true) == "application-autoscaling.us-gov-west-1.amazonaws.com")
    }

    @Test("Each service speaks its own protocol version, target and signing name: catches CloudWatch sent as JSON 1.1 or Streams signed as its own service")
    func services() {
        #expect(DynamoDBService.dynamoDB.contentType == "application/x-amz-json-1.0")
        #expect(DynamoDBService.dynamoDB.target("GetItem") == "DynamoDB_20120810.GetItem")
        #expect(DynamoDBService.streams.target("GetRecords") == "DynamoDBStreams_20120810.GetRecords")
        #expect(DynamoDBService.streams.signingName == "dynamodb")
        #expect(DynamoDBService.cloudWatch.contentType == "application/x-amz-json-1.0")
        #expect(DynamoDBService.cloudWatch.target("GetMetricData") == "GraniteServiceVersion20100801.GetMetricData")
        #expect(DynamoDBService.cloudWatch.signingName == "monitoring")
        #expect(DynamoDBService.applicationAutoScaling.contentType == "application/x-amz-json-1.1")
        #expect(DynamoDBService.applicationAutoScaling.target("DescribeScalableTargets") == "AnyScaleFrontendService.DescribeScalableTargets")
        #expect(DynamoDBService.applicationAutoScaling.signingName == "application-autoscaling")
        #expect(DynamoDBService.kms.target("ListAliases") == "TrentService.ListAliases")
        #expect(DynamoDBService.kinesis.target("ListStreams") == "Kinesis_20131202.ListStreams")
        #expect(DynamoDBService.daxManagement.target("DescribeClusters") == "AmazonDAXV3.DescribeClusters")
        #expect(DynamoDBService.daxManagement.signingName == "dax")
    }

    @Test("A profile's endpoint by deployment: the region's host signed for itself, DynamoDB local and a custom endpoint signed for the host and port actually sent, the other services of a custom endpoint at their regional hosts")
    func profileEndpoints() async throws {
        // Without the test hook another suite may be holding, which would send the request to its stand-in.
        let aws = try await AWSTestHooks.exclusive { try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(region: "eu-west-1")) }
        #expect(aws.url.absoluteString == "https://dynamodb.eu-west-1.amazonaws.com")
        #expect(aws.signedHost == "dynamodb.eu-west-1.amazonaws.com")
        #expect(aws.signingRegion == "eu-west-1")

        let local = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(deployment: .local))
        #expect(local.url.absoluteString == "http://localhost:8000")
        #expect(local.signedHost == "localhost:8000")
        #expect(local.signingRegion == "us-east-1")
        #expect(local.isPlainHTTP)
        let localStreams = try DynamoDBEndpoints.endpoint(for: .streams, profile: DynamoDBProfile(deployment: .local, region: "eu-west-2"))
        #expect(localStreams.url.absoluteString == "http://localhost:8000")
        #expect(localStreams.signingRegion == "eu-west-2")

        let vpce = DynamoDBProfile(deployment: .customEndpoint, endpointURL: "vpce-0abc-1def.dynamodb.eu-west-1.vpce.amazonaws.com:443")
        let custom = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: vpce)
        #expect(custom.url.absoluteString == "https://vpce-0abc-1def.dynamodb.eu-west-1.vpce.amazonaws.com:443")
        #expect(custom.signedHost == "vpce-0abc-1def.dynamodb.eu-west-1.vpce.amazonaws.com")
        #expect(custom.signingRegion == "eu-west-1")
        #expect(try DynamoDBEndpoints.endpoint(for: .cloudWatch, profile: vpce).signedHost == "monitoring.eu-west-1.amazonaws.com")
        #expect(try DynamoDBEndpoints.endpoint(for: .streams, profile: vpce).signedHost == "streams.dynamodb.eu-west-1.amazonaws.com")

        let ipv6 = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(deployment: .local, endpointURL: "http://[::1]:8001"))
        #expect(ipv6.signedHost == "[::1]:8001")
        #expect(DynamoDBEndpoints.hostHeader(of: try #require(URL(string: "https://Example.com:443/"))) == "example.com")
        #expect(DynamoDBEndpoints.hostHeader(of: try #require(URL(string: "http://example.com:80"))) == "example.com")
    }

    @Test("Settings that name no endpoint say what to enter: no region, a region that isn't a code, FIPS where DynamoDB has none, plain HTTP to another Mac, no custom endpoint: catches a request sent to a host that can't be right")
    func refusals() {
        let cases: [(DynamoDBProfile, String)] = [
            (DynamoDBProfile(), "Choose the AWS Region"),
            (DynamoDBProfile(region: "Virginia"), "isn’t an AWS Region’s code"),
            (DynamoDBProfile(region: "eu-west-1", usesFIPS: true), "no FIPS endpoint in eu-west-1"),
            (DynamoDBProfile(deployment: .customEndpoint, region: "us-east-1", endpointURL: "http://10.0.0.5:8000"), "plain HTTP"),
            (DynamoDBProfile(deployment: .customEndpoint, region: "us-east-1"), "custom endpoint’s address"),
            (DynamoDBProfile(deployment: .customEndpoint, endpointURL: "https://dynamo.example.com"), "Enter the AWS Region"),
            (DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .required), "Enter the account ID"),
            (DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .required, accountID: "12345"), "isn’t an AWS account ID"),
            (DynamoDBProfile(region: "us-east-1", usesFIPS: true, accountIDEndpointMode: .required, accountID: "123456789012"), "no FIPS form"),
        ]
        for (profile, words) in cases {
            #expect {
                _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: profile)
            } throws: { error in
                guard case DatabaseError.configuration(let message) = error else { return false }
                return message.contains(words)
            }
        }
        #expect(throws: Never.self) {
            _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(deployment: .customEndpoint, region: "us-east-1",
                                                                                        endpointURL: "http://127.0.0.1:4566"))
            _ = try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(deployment: .local, endpointURL: "http://dynamodb-local.lan:8000"))
        }
    }

    @Test("The account-based endpoint only when asked: never by default, from the profile's account or the keys' when preferred, not outside AWS's commercial partition or with FIPS, and always when required")
    func accountEndpoints() throws {
        func signedHost(_ profile: DynamoDBProfile, keysAccount: String? = nil) throws -> String {
            try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: profile, accountID: keysAccount).signedHost
        }
        #expect(try signedHost(DynamoDBProfile(region: "us-east-1", accountID: "123456789012")) == "dynamodb.us-east-1.amazonaws.com")
        #expect(try signedHost(DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .preferred, accountID: "123456789012"))
            == "123456789012.ddb.us-east-1.amazonaws.com")
        #expect(try signedHost(DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .preferred), keysAccount: "210987654321")
            == "210987654321.ddb.us-east-1.amazonaws.com")
        #expect(try signedHost(DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .preferred)) == "dynamodb.us-east-1.amazonaws.com")
        #expect(try signedHost(DynamoDBProfile(region: "cn-north-1", accountIDEndpointMode: .preferred, accountID: "123456789012"))
            == "dynamodb.cn-north-1.amazonaws.com.cn")
        #expect(try signedHost(DynamoDBProfile(region: "me-south-1", usesDualStack: true, accountIDEndpointMode: .preferred, accountID: "123456789012"))
            == "dynamodb.me-south-1.api.aws")
        #expect(try signedHost(DynamoDBProfile(region: "us-west-2", usesFIPS: true, accountIDEndpointMode: .preferred, accountID: "123456789012"))
            == "dynamodb-fips.us-west-2.amazonaws.com")
        #expect(try signedHost(DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .required), keysAccount: "210987654321")
            == "210987654321.ddb.us-east-1.amazonaws.com")
        #expect(try DynamoDBEndpoints.endpoint(for: .streams, profile: DynamoDBProfile(region: "us-east-1", accountIDEndpointMode: .required,
                                                                                       accountID: "123456789012")).signedHost
            == "streams.dynamodb.us-east-1.amazonaws.com")
    }

    @Test("Under the test hook requests go to the stand-in but are signed for the region's real host, as AWS's tests expect")
    func override() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:9"))
        let endpoint = try await AWSTestHooks.withOverrides(aws: url) {
            try DynamoDBEndpoints.endpoint(for: .dynamoDB, profile: DynamoDBProfile(region: "us-west-2"))
        }
        #expect(endpoint.url == url)
        #expect(endpoint.signedHost == "dynamodb.us-west-2.amazonaws.com")
    }

    @Test("Hosts name their region: regional, VPC endpoint, account-based and dual-stack hosts, and none for a host that names none")
    func regionsInHosts() {
        #expect(DynamoDBEndpoints.region(inHost: "dynamodb.us-east-1.amazonaws.com") == "us-east-1")
        #expect(DynamoDBEndpoints.region(inHost: "vpce-0abc-1def.dynamodb.eu-west-1.vpce.amazonaws.com") == "eu-west-1")
        #expect(DynamoDBEndpoints.region(inHost: "vpce-0abc-1def-us-east-1a.dynamodb.us-east-1.vpce.amazonaws.com") == "us-east-1")
        #expect(DynamoDBEndpoints.region(inHost: "123456789012.ddb.us-west-2.api.aws") == "us-west-2")
        #expect(DynamoDBEndpoints.region(inHost: "dynamodb.us-gov-west-1.amazonaws.com") == "us-gov-west-1")
        #expect(DynamoDBEndpoints.region(inHost: "dynamo.example.com") == nil)
        #expect(DynamoDBEndpoints.isLoopback("localhost") && DynamoDBEndpoints.isLoopback("127.0.0.2") && DynamoDBEndpoints.isLoopback("[::1]"))
        #expect(!DynamoDBEndpoints.isLoopback("10.0.0.1"))
    }
}
