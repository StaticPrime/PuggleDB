@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Which host names a DynamoDB request may be signed for: every endpoint form AWS documents for DynamoDB and DynamoDB
/// Streams in the commercial, China and GovCloud partitions, account-based names of the signer's own account only, VPC
/// endpoint names given with --endpoint-host, and the stand-in itself unless --strict-host.
@Suite("DynamoDB stand-in request check", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInRequestCheckTests {
    typealias Support = DynamoDBStandInTestSupport

    static let vpcEndpoint = "vpce-1a2b3c4d-5e6f.dynamodb.us-east-1.vpce.amazonaws.com"

    @Test("Every documented DynamoDB and DynamoDB Streams host form signs, in each partition, and the event says which form it was: catches a client that signs a FIPS, dual-stack or account-based name being refused")
    func hostForms() async throws {
        let accepted: [(region: String, host: String, kind: String)] = [
            ("us-east-1", "dynamodb.us-east-1.amazonaws.com", "regional"),
            ("us-east-1", "dynamodb-fips.us-east-1.amazonaws.com", "fips"),
            ("us-east-1", "dynamodb.us-east-1.api.aws", "dual-stack"),
            ("us-east-1", "dynamodb-fips.us-east-1.api.aws", "fips-dual-stack"),
            ("us-east-1", "123456789012.ddb.us-east-1.amazonaws.com", "account"),
            ("us-east-1", "123456789012.ddb.us-east-1.api.aws", "account"),
            ("us-east-1", "streams.dynamodb.us-east-1.amazonaws.com", "streams"),
            ("us-east-1", "streams.dynamodb-fips.us-east-1.amazonaws.com", "streams"),
            ("us-east-1", "streams-dynamodb.us-east-1.api.aws", "streams"),
            ("us-east-1", "123456789012.streams-ddb.us-east-1.amazonaws.com", "streams"),
            ("us-east-1", Self.vpcEndpoint, "vpc-endpoint"),
            ("us-gov-west-1", "dynamodb.us-gov-west-1.amazonaws.com", "regional"),
            ("us-gov-west-1", "dynamodb-fips.us-gov-west-1.amazonaws.com", "fips"),
            ("cn-north-1", "dynamodb.cn-north-1.amazonaws.com.cn", "regional"),
            ("cn-north-1", "dynamodb.cn-north-1.api.amazonwebservices.com.cn", "dual-stack"),
        ]
        try await Support.withFront({ $0.endpointHosts = [Self.vpcEndpoint] }) { standIn, _ in
            for (region, host, kind) in accepted {
                let reply = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, region: region, signedHost: host)
                #expect(reply.status == 200, "\(host): \(reply.text)")
                #expect(Support.requests(standIn).last?.text("host") == host && Support.requests(standIn).last?.text("hostKind") == kind, "\(host)")
            }
            let local = "127.0.0.1:\(URL(string: standIn.awsURL)?.port ?? 0)"
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, signedHost: local).status == 200)
            #expect(Support.requests(standIn).last?.text("hostKind") == "loopback")
        }
    }

    @Test("Names that don't belong to the request are refused: another account's account-based name, an account-based name in GovCloud, another region's name, a VPC endpoint nobody named, and the stand-in itself with --strict-host: catches a check that takes any host")
    func wrongHosts() async throws {
        let refused: [(region: String, host: String)] = [
            ("us-east-1", "210987654321.ddb.us-east-1.amazonaws.com"),
            ("us-gov-west-1", "123456789012.ddb.us-gov-west-1.amazonaws.com"),
            ("us-east-1", "dynamodb.us-west-2.amazonaws.com"),
            ("us-east-1", Self.vpcEndpoint),
            ("us-east-1", "dynamodb.us-east-1.amazonaws.com.cn"),
        ]
        try await Support.withFront({ $0.acceptsLoopbackHost = false }) { standIn, _ in
            for (region, host) in refused {
                let reply = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, region: region, signedHost: host)
                #expect(reply.code == "InvalidSignatureException", "\(host)")
            }
            let local = "127.0.0.1:\(URL(string: standIn.awsURL)?.port ?? 0)"
            #expect(try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, signedHost: local).code == "InvalidSignatureException")
            let extra = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.extraKeys, signedHost: "210987654321.ddb.us-east-1.amazonaws.com")
            #expect(extra.status == 200)
        }
    }

    @Test("Host names are told apart by form, and partitions and domains follow the region: catches account-based names offered in China or GovCloud")
    func names() {
        #expect(DynamoDBStandInHosts.kind(of: "dynamodb.eu-west-1.amazonaws.com") == .regional)
        #expect(DynamoDBStandInHosts.kind(of: "dynamodb-fips.us-gov-west-1.amazonaws.com") == .fips)
        #expect(DynamoDBStandInHosts.kind(of: "123456789012.streams-ddb-fips.us-east-1.api.aws") == .streams)
        #expect(DynamoDBStandInHosts.kind(of: "vpce-1a2b3c4d-5e6f-us-east-1a.dynamodb.us-east-1.vpce.amazonaws.com") == .vpcEndpoint)
        #expect(DynamoDBStandInHosts.kind(of: "localhost:8000") == .loopback)
        #expect(DynamoDBStandInHosts.kind(of: "[::1]:8000") == .loopback)
        #expect(DynamoDBStandInHosts.kind(of: "kms.us-east-1.amazonaws.com") == .other)
        #expect(DynamoDBStandInHosts.partition(ofRegion: "cn-northwest-1") == "aws-cn")
        #expect(DynamoDBStandInHosts.partition(ofRegion: "us-gov-east-1") == "aws-us-gov")
        #expect(DynamoDBStandInHosts.partition(ofRegion: "eu-central-1") == "aws")
        let china = DynamoDBStandInHosts.dynamoDBHosts(region: "cn-north-1", account: "123456789012", endpointHosts: [])
        #expect(china.contains("dynamodb.cn-north-1.amazonaws.com.cn") && !china.contains { $0.contains(".ddb.") })
        let gov = DynamoDBStandInHosts.dynamoDBHosts(region: "us-gov-west-1", account: "123456789012", endpointHosts: [])
        #expect(!gov.contains { $0.contains(".ddb.") })
        #expect(DynamoDBStandInHosts.serviceHosts(service: "sts", region: "us-east-1").contains("sts.amazonaws.com"))
    }

    @Test("Every rule has an ID of its own, cites an AWS page, and says whether its words are AWS's or which run-sheet question confirms them: catches undocumented wording that never reaches the account round")
    func rules() {
        let ids = DynamoDBStandInRules.table.map(\.id)
        #expect(Set(ids).count == ids.count)
        for rule in DynamoDBStandInRules.table {
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") }, "\(rule.id)")
            #expect(rule.isDocumentedText || rule.runSheet != nil || rule.message?.contains("local DynamoDB stand-in") == true, "\(rule.id)")
        }
        #expect(DynamoDBStandInRules.gap("tags").message == "The local DynamoDB stand-in doesn't support tags.")
        #expect(DynamoDBStandInRules.gap("tags").body == Data(#"{"__type":"com.amazonaws.dynamodb.v20120810#UnknownOperationException","message":"The local DynamoDB stand-in doesn't support tags."}"#.utf8))
    }
}
