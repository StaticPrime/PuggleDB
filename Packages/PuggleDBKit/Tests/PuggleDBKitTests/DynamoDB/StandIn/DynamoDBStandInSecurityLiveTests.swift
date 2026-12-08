@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Tags, encryption at rest, table classes, warm throughput, AWS KMS and resource-based policies on the run's stand-in,
/// over DynamoDB local: what the stand-in takes off CreateTable and UpdateTable has to leave a request DynamoDB local
/// carries out, and another account's request a policy allows has to reach the owner's table.
@Suite("Live: DynamoDB stand-in tags, encryption, AWS KMS and resource-based policies over DynamoDB local", .enabled(if: DynamoDBLive.isAvailable),
       .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInSecurityLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    /// Sends an AWS KMS action to the front, signed for AWS KMS's regional host.
    static func kms(_ operation: String, _ body: DynamoDBStandInJSON = [:]) async throws -> Support.Reply {
        let url = try #require(DynamoDBLive.awsURL)
        let keys = try #require(DynamoDBLive.credentials)
        return try await Support.send(url, target: "TrentService." + operation, body: body.data, credentials: keys, region: DynamoDBLive.region,
                                      service: "kms", signedHost: "kms.\(DynamoDBLive.region).amazonaws.com")
    }

    /// Sends a DynamoDB action to the front with the account's test keys.
    static func send(_ operation: String, _ body: DynamoDBStandInJSON) async throws -> Support.Reply {
        let url = try #require(DynamoDBLive.awsURL)
        let keys = try #require(DynamoDBLive.credentials)
        return try await Support.send(url, operation, body, credentials: keys, region: DynamoDBLive.region)
    }

    @Test("A table made with tags, a customer managed AWS KMS key by its alias, the Standard-Infrequent Access class and warm throughput is made by DynamoDB local, takes items, and is described with the key's ARN as AWS KMS gives it, its class and its warm throughput; its tags are kept, changed and paged; changing its class alone is UPDATING until it's ACTIVE again, and a change with throughput too reaches DynamoDB local; made again after it's deleted, it has no tags and AWS's owned key: catches CreateTable and UpdateTable members DynamoDB local refuses, and settings lost between requests or kept past the table")
    func settings() async throws {
        let account = try #require(DynamoDBLive.account)
        let table = DynamoDBLive.tableName("security")
        let arn = "arn:aws:dynamodb:\(DynamoDBLive.region):\(account):table/\(table)"
        let key = try await Self.kms("DescribeKey", ["KeyId": "alias/puggledb-test"])
        let keyARN = try #require(key.json["KeyMetadata"]?["Arn"]?.string, "\(key.text)")
        #expect(key.json["KeyMetadata"]?["KeyManager"] == "CUSTOMER" && key.json["KeyMetadata"]?["KeyState"] == "Enabled")

        let made = try await DynamoDBLive.createTable([
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"], ["AttributeName": "n", "AttributeType": "S"]],
            "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
            "GlobalSecondaryIndexes": [["IndexName": "ByN", "KeySchema": [["AttributeName": "n", "KeyType": "HASH"]], "Projection": ["ProjectionType": "ALL"],
                                        "WarmThroughput": ["ReadUnitsPerSecond": 13000]]],
            "Tags": [["Key": "team", "Value": "audio"]],
            "SSESpecification": ["Enabled": true, "SSEType": "KMS", "KMSMasterKeyId": "alias/puggledb-test"],
            "TableClass": "STANDARD_INFREQUENT_ACCESS", "WarmThroughput": ["ReadUnitsPerSecond": 15000, "WriteUnitsPerSecond": 5000],
        ])
        do {
            #expect(made.json["TableDescription"]?["SSEDescription"]?["KMSMasterKeyArn"] == .string(keyARN))
            #expect(try await Self.send("PutItem", ["TableName": .string(table), "Item": ["pk": ["S": "a"], "n": ["S": "x"]]]).status == 200)
            let described = try await Self.send("DescribeTable", ["TableName": .string(table)]).json["Table"]
            #expect(described?["SSEDescription"] == ["Status": "ENABLED", "SSEType": "KMS", "KMSMasterKeyArn": .string(keyARN)])
            #expect(described?["TableClassSummary"]?["TableClass"] == "STANDARD_INFREQUENT_ACCESS")
            #expect(described?["WarmThroughput"] == ["ReadUnitsPerSecond": 15000, "WriteUnitsPerSecond": 5000, "Status": "ACTIVE"])
            #expect(described?["GlobalSecondaryIndexes"]?.array?.first?["WarmThroughput"]
                == ["ReadUnitsPerSecond": 13000, "WriteUnitsPerSecond": 4000, "Status": "ACTIVE"])

            let more = DynamoDBStandInJSON.array((0..<11).map { ["Key": .string("k\($0)"), "Value": .string("v\($0)")] })
            #expect(try await Self.send("TagResource", ["ResourceArn": .string(arn), "Tags": more]).status == 200)
            let page = try await Self.send("ListTagsOfResource", ["ResourceArn": .string(arn)])
            #expect(page.json["Tags"]?.array?.first == ["Key": "team", "Value": "audio"] && page.json["Tags"]?.array?.count == 10)
            let token = try #require(page.json["NextToken"]?.string)
            let rest = try await Self.send("ListTagsOfResource", ["ResourceArn": .string(arn), "NextToken": .string(token)])
            #expect(rest.json["Tags"]?.array?.map { $0["Key"] ?? .null } == ["k9", "k10"])
            #expect(try await Self.send("UntagResource", ["ResourceArn": .string(arn), "TagKeys": ["team"]]).status == 200)

            let changed = try await Self.send("UpdateTable", ["TableName": .string(table), "TableClass": "STANDARD"])
            #expect(changed.status == 200 && changed.json["TableDescription"]?["TableStatus"] == "UPDATING", "\(changed.text)")
            try await DynamoDBLive.waitUntilActive(table: table)
            let after = try await Self.send("DescribeTable", ["TableName": .string(table)]).json["Table"]?["TableClassSummary"]
            #expect(after?["TableClass"] == "STANDARD" && after?["LastUpdateDateTime"] != nil)

            let both = try await Self.send("UpdateTable", ["TableName": .string(table), "BillingMode": "PROVISIONED",
                                                           "ProvisionedThroughput": ["ReadCapacityUnits": 5, "WriteCapacityUnits": 5],
                                                           "GlobalSecondaryIndexUpdates": [["Update": ["IndexName": "ByN", "ProvisionedThroughput":
                                                               ["ReadCapacityUnits": 5, "WriteCapacityUnits": 5]]]],
                                                           "WarmThroughput": ["ReadUnitsPerSecond": 16000]])
            #expect(both.status == 200, "\(both.text)")
            try await DynamoDBLive.waitUntilActive(table: table)
            let provisioned = try await Self.send("DescribeTable", ["TableName": .string(table)]).json["Table"]
            #expect(provisioned?["BillingModeSummary"]?["BillingMode"] == "PROVISIONED")
            #expect(provisioned?["WarmThroughput"] == ["ReadUnitsPerSecond": 16000, "WriteUnitsPerSecond": 5000, "Status": "ACTIVE"])
            #expect(try await Self.send("GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "a"]]]).json["Item"]?["n"]?["S"] == "x")
        } catch {
            _ = try? await Self.send("DeleteTable", ["TableName": .string(table)])
            throw error
        }
        #expect(try await Self.send("DeleteTable", ["TableName": .string(table)]).status == 200)
        try await DynamoDBLive.waitUntilGone(table: table)
        _ = try await DynamoDBLive.createTable([
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ])
        #expect(try await Self.send("ListTagsOfResource", ["ResourceArn": .string(arn)]).json == ["Tags": []])
        let again = try await Self.send("DescribeTable", ["TableName": .string(table)]).json["Table"]
        #expect(again?["SSEDescription"] == nil && again?["TableClassSummary"]?["TableClass"] == "STANDARD")
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
    }

    @Test("Another account's keys read a table by its ARN from the owner's tables in DynamoDB local only once the table's resource-based policy allows them, while the same name alone still reads their own table; GetResourcePolicy gives the policy back, a write it doesn't allow is refused, and the policy goes with the table: catches cross-account browsing that reads the caller's own table of the same name, or works without a policy")
    func crossAccount() async throws {
        let account = try #require(DynamoDBLive.account)
        let extraKeys = try #require(DynamoDBLive.extraCredentials)
        let url = try #require(DynamoDBLive.awsURL)
        let table = DynamoDBLive.tableName("policy")
        let arn = DynamoDBStandInJSON.string("arn:aws:dynamodb:\(DynamoDBLive.region):\(account):table/\(table)")
        func other(_ operation: String, _ body: DynamoDBStandInJSON) async throws -> Support.Reply {
            try await Support.send(url, operation, body, credentials: extraKeys, region: DynamoDBLive.region)
        }
        let schema: DynamoDBStandInJSON = [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ]
        try await DynamoDBLive.createTable(schema)
        try await DynamoDBLive.createTable(schema, credentials: extraKeys)
        let key: DynamoDBStandInJSON = ["pk": ["S": "a"]]
        do {
            #expect(try await Self.send("PutItem", ["TableName": .string(table), "Item": ["pk": ["S": "a"], "owner": ["S": "first"]]]).status == 200)
            #expect(try await other("PutItem", ["TableName": .string(table), "Item": ["pk": ["S": "a"], "owner": ["S": "second"]]]).status == 200)
            let refused = try await other("GetItem", ["TableName": arn, "Key": key])
            #expect(refused.code == "AccessDeniedException", "\(refused.text)")

            let policy = DynamoDBStandInJSON.object(["Version": "2012-10-17", "Statement": [[
                "Effect": "Allow", "Principal": ["AWS": .string("arn:aws:iam::\(DynamoDBLive.extraAccount ?? ""):root")],
                "Action": ["dynamodb:GetItem", "dynamodb:Query", "dynamodb:DescribeTable"], "Resource": arn,
            ]]]).text
            let put = try await Self.send("PutResourcePolicy", ["ResourceArn": arn, "Policy": .string(policy)])
            let revision = try #require(put.json["RevisionId"]?.string, "\(put.text)")
            #expect(try await Self.send("GetResourcePolicy", ["ResourceArn": arn]).json == ["Policy": .string(policy), "RevisionId": .string(revision)])

            let read = try await other("GetItem", ["TableName": arn, "Key": key])
            #expect(read.json["Item"]?["owner"] == ["S": "first"], "\(read.text)")
            #expect(try await other("GetItem", ["TableName": .string(table), "Key": key]).json["Item"]?["owner"] == ["S": "second"])
            let described = try await other("DescribeTable", ["TableName": arn])
            #expect(described.json["Table"]?["TableArn"] == arn, "\(described.text)")
            #expect(try await other("PutItem", ["TableName": arn, "Item": key]).code == "AccessDeniedException")
            #expect(try await Self.send("DeleteResourcePolicy", ["ResourceArn": arn]).json == ["RevisionId": .string(revision)])
            #expect(try await other("GetItem", ["TableName": arn, "Key": key]).code == "AccessDeniedException")
            #expect(try await Self.send("PutResourcePolicy", ["ResourceArn": arn, "Policy": .string(policy)]).status == 200)
        } catch {
            _ = try? await Self.send("DeleteTable", ["TableName": .string(table)])
            _ = try? await other("DeleteTable", ["TableName": .string(table)])
            throw error
        }
        #expect(try await Self.send("DeleteTable", ["TableName": .string(table)]).status == 200)
        #expect(try await other("DeleteTable", ["TableName": .string(table)]).status == 200)
        try await DynamoDBLive.waitUntilGone(table: table)
        try await DynamoDBLive.createTable(schema)
        #expect(try await Self.send("GetResourcePolicy", ["ResourceArn": arn]).code == "PolicyNotFoundException")
        _ = try await Self.send("DeleteTable", ["TableName": .string(table)])
    }

    /// AWS KMS's ListAliases, as a key picker sends it.
    struct ListAliases: DynamoDBRequest {
        static let service = DynamoDBService.kms
        static let operation = "ListAliases"
        var isWrite: Bool { false }
        func body() throws -> Data { Data("{}".utf8) }
        static func response(from data: Data) throws -> [String: String] {
            let aliases = DynamoDBStandInJSON(data: data)?["Aliases"]?.array ?? []
            return Dictionary(aliases.compactMap { alias in alias["AliasName"]?.string.map { ($0, alias["TargetKeyId"]?.string ?? "") } },
                              uniquingKeysWith: { first, _ in first })
        }
    }

    @Test("PuggleDB's client reaches AWS KMS by its regional name through the stand-in's proxy, after a request by a VPC endpoint's name showed the proxy carries it, and lists the account's aliases: the test key, the disabled one and DynamoDB's AWS managed key: catches a key picker whose requests can't reach AWS KMS's host or read its reply")
    func clientListsAliases() async throws {
        try await AWSTestHooks.exclusive {
            guard DynamoDBLive.proxyAddress != nil else { return }
            let profile = try DynamoDBStandInTLSLiveTests.configured(DynamoDBStandInTLSLiveTests.vpcProfile)
            guard try await DynamoDBStandInTLSLiveTests.proxyCarries(profile) else {
                Issue.record("The VPC endpoint's request didn't go through the stand-in's proxy")
                return
            }
            let session = try await DynamoDBStandInTLSLiveTests.connect(profile)
            defer { session.client.transport.close() }
            let aliases = try await session.client.send(ListAliases())
            #expect(Set(aliases.keys).isSuperset(of: ["alias/puggledb-test", "alias/puggledb-disabled", "alias/aws/dynamodb"]), "\(aliases)")
            #expect(aliases["alias/puggledb-test"]?.isEmpty == false)
            let host = "kms.\(DynamoDBLive.region).amazonaws.com"
            let connects = await DynamoDBStandInTLSLiveTests.connects("\(host):443", in: { DynamoDBLive.events() })
            #expect(connects.last?.flag("allowed") == true)
        }
    }
}
