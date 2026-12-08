@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Tags, encryption, table classes, warm throughput and AWS KMS, against a fake DynamoDB local that keeps tables'
/// descriptions: what's kept, what DynamoDB local never sees, and what's refused.
@Suite("DynamoDB stand-in tags, encryption and KMS")
struct DynamoDBStandInSecurityTests {
    typealias Support = DynamoDBStandInTestSupport
    typealias Tables = DynamoDBStandInTableStatusTests.Tables

    static let arn = "arn:aws:dynamodb:us-east-1:123456789012:table/"

    /// Runs `body` with a stand-in over a fake DynamoDB local that keeps tables.
    static func withTables(_ configure: @escaping (inout DynamoDBStandInConfiguration) -> Void = { _ in },
                           _ body: (DynamoDBStandIn, Support.FakeLocal) async throws -> Void) async throws {
        let tables = Tables()
        try await Support.withFront(configure, answer: { tables.answer($0, $1) }) { standIn, local in
            try await body(standIn, local)
        }
    }

    static func create(_ standIn: DynamoDBStandIn, _ table: String, _ extra: [String: DynamoDBStandInJSON] = [:]) async throws -> Support.Reply {
        var body: [String: DynamoDBStandInJSON] = [
            "TableName": .string(table), "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
        ]
        body.merge(extra) { _, new in new }
        return try await Support.send(standIn.awsURL, "CreateTable", .object(body), credentials: Support.keys)
    }

    static func kms(_ standIn: DynamoDBStandIn, _ operation: String, _ body: DynamoDBStandInJSON = [:], region: String = "us-east-1",
                    keys: AWSCredentials = Support.keys) async throws -> Support.Reply {
        try await Support.send(standIn.awsURL, target: "TrentService." + operation, body: body.data, credentials: keys, region: region, service: "kms",
                               signedHost: "kms.\(region).amazonaws.com")
    }

    @Test("TagResource, UntagResource and ListTagsOfResource keep a table's tags without DynamoDB local: a key set again takes the new value, ListTagsOfResource pages 10 at a time, and deleting the table forgets them; CreateTable's Tags are kept and never reach DynamoDB local: catches tags lost, or DynamoDB local refusing the table")
    func tags() async throws {
        try await Self.withTables { standIn, local in
            let url = standIn.awsURL
            let made = try await Self.create(standIn, "Music", ["Tags": [["Key": "team", "Value": "audio"], ["Key": "stage", "Value": "test"]]])
            #expect(made.status == 200, "\(made.text)")
            #expect(local.received.first { $0.target.hasSuffix(".CreateTable") }?.json["Tags"] == nil)
            func list(_ token: String? = nil) async throws -> Support.Reply {
                var body: [String: DynamoDBStandInJSON] = ["ResourceArn": .string(Self.arn + "Music")]
                body["NextToken"] = token.map(DynamoDBStandInJSON.string)
                return try await Support.send(url, "ListTagsOfResource", .object(body), credentials: Support.keys)
            }
            #expect(try await list().json == ["Tags": [["Key": "team", "Value": "audio"], ["Key": "stage", "Value": "test"]]])

            let tagged = try await Support.send(url, "TagResource", ["ResourceArn": .string(Self.arn + "Music"), "Tags": .array(
                [["Key": "stage", "Value": "prod"]] + (0..<10).map { ["Key": .string("k\($0)"), "Value": .string("v\($0)")] })], credentials: Support.keys)
            #expect(tagged.status == 200 && tagged.body.isEmpty)
            let first = try await list()
            #expect(first.json["Tags"]?.array?.count == 10 && first.json["Tags"]?.array?[1] == ["Key": "stage", "Value": "prod"])
            let next = try #require(first.json["NextToken"]?.string)
            let second = try await list(next)
            #expect(second.json["Tags"]?.array?.map { $0["Key"] ?? .null } == ["k8", "k9"] && second.json["NextToken"] == nil)
            #expect(try await list("99").code == "ValidationException")

            let untagged = try await Support.send(url, "UntagResource", ["ResourceArn": .string(Self.arn + "Music"),
                                                                        "TagKeys": .array((0..<10).map { .string("k\($0)") } + ["nope"])],
                                                  credentials: Support.keys)
            #expect(untagged.status == 200)
            #expect(try await list().json["Tags"]?.array?.count == 2)
            #expect(!local.received.contains { $0.target.contains("Tag") })

            _ = try await Support.send(url, "DeleteTable", ["TableName": "Music"], credentials: Support.keys)
            _ = try await Self.create(standIn, "Music")
            #expect(try await list().json == ["Tags": []])
        }
    }

    @Test("Tags are refused as AWS refuses them: no ResourceArn or Tags, an ARN that isn't a table's, a table that isn't there, an aws: key, a key over 128 characters, a value over 256, a character AWS doesn't take, and more than 50 tags, none of them set: catches tags AWS would refuse working locally")
    func tagRefusals() async throws {
        try await Self.withTables { standIn, _ in
            let url = standIn.awsURL
            _ = try await Self.create(standIn, "Music")
            func tag(_ tags: DynamoDBStandInJSON?, arn: String = Self.arn + "Music") async throws -> Support.Reply {
                var body: [String: DynamoDBStandInJSON] = ["ResourceArn": .string(arn)]
                body["Tags"] = tags
                return try await Support.send(url, "TagResource", .object(body), credentials: Support.keys)
            }
            let missingArn = try await Support.send(url, "TagResource", ["Tags": []], credentials: Support.keys)
            #expect(missingArn.type == "com.amazon.coral.validate#ValidationException" && missingArn.message == DynamoDBStandInRules.tagsArnMissing.message())
            #expect(try await tag(nil).message == DynamoDBStandInRules.tagsMissing.message())
            let index = try await tag([], arn: Self.arn + "Music/index/ByName")
            #expect(index.code == "ValidationException" && index.message == "Invalid TableArn: Invalid ResourceArn provided as input \(Self.arn)Music/index/ByName")
            let missing = try await tag([], arn: Self.arn + "Nope")
            #expect(missing.code == "ResourceNotFoundException" && missing.message == "Requested resource not found: ResourcArn: \(Self.arn)Nope not found")
            let other = try await tag([], arn: "arn:aws:dynamodb:us-east-1:210987654321:table/Music")
            #expect(other.code == "AccessDeniedException")
            #expect(try await tag([["Key": "aws:owner", "Value": "x"]]).message == DynamoDBStandInRules.tagReservedPrefix.message())
            #expect(try await tag([["Key": .string(String(repeating: "k", count: 129)), "Value": "x"]]).code == "ValidationException")
            #expect(try await tag([["Key": "k", "Value": .string(String(repeating: "v", count: 257))]]).code == "ValidationException")
            #expect(try await tag([["Key": "k!", "Value": "x"]]).code == "ValidationException")
            #expect(try await tag([["Key": "a b+c-d=e.f_g:h/i", "Value": "ok"]]).status == 200)
            let many = DynamoDBStandInJSON.array((0..<50).map { ["Key": .string("k\($0)"), "Value": "v"] })
            let tooMany = try await tag(many)
            #expect(tooMany.code == "LimitExceededException" && tooMany.message == DynamoDBStandInRules.tagLimit.message())
            let listed = try await Support.send(url, "ListTagsOfResource", ["ResourceArn": .string(Self.arn + "Music")], credentials: Support.keys)
            #expect(listed.json == ["Tags": [["Key": "a b+c-d=e.f_g:h/i", "Value": "ok"]]])
        }
    }

    @Test("A table encrypted with a KMS key shows SSEDescription with the key's ARN, one with the AWS owned key none; TableClassSummary and WarmThroughput are shown for the table and its indexes, with the defaults or what was asked for; DynamoDB local never sees SSESpecification, TableClass or WarmThroughput: catches settings DynamoDB local drops")
    func settings() async throws {
        try await Self.withTables { standIn, local in
            let url = standIn.awsURL
            let made = try await Self.create(standIn, "Secret", [
                "SSESpecification": ["Enabled": true, "SSEType": "KMS", "KMSMasterKeyId": "alias/puggledb-test"],
                "TableClass": "STANDARD_INFREQUENT_ACCESS", "WarmThroughput": ["ReadUnitsPerSecond": 15000],
                "GlobalSecondaryIndexes": [["IndexName": "ByName", "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
                                            "Projection": ["ProjectionType": "ALL"], "WarmThroughput": ["WriteUnitsPerSecond": 5000]]],
            ])
            #expect(made.status == 200, "\(made.text)")
            let sent = try #require(local.received.first { $0.target.hasSuffix(".CreateTable") }?.json)
            #expect(sent["SSESpecification"] == nil && sent["TableClass"] == nil && sent["WarmThroughput"] == nil)
            #expect(sent["GlobalSecondaryIndexes"]?.array?.first?["WarmThroughput"] == nil)
            let keys = try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/puggledb-test"])
            let keyARN = try #require(keys.json["KeyMetadata"]?["Arn"]?.string)
            let description = try await Support.send(url, "DescribeTable", ["TableName": "Secret"], credentials: Support.keys).json["Table"]
            #expect(description?["SSEDescription"] == ["Status": "ENABLED", "SSEType": "KMS", "KMSMasterKeyArn": .string(keyARN)])
            #expect(description?["TableClassSummary"] == ["TableClass": "STANDARD_INFREQUENT_ACCESS"])
            #expect(description?["WarmThroughput"] == ["ReadUnitsPerSecond": 15000, "WriteUnitsPerSecond": 4000, "Status": "ACTIVE"])
            #expect(description?["GlobalSecondaryIndexes"]?.array?.first?["WarmThroughput"]
                == ["ReadUnitsPerSecond": 12000, "WriteUnitsPerSecond": 5000, "Status": "ACTIVE"])
            #expect(made.json["TableDescription"]?["SSEDescription"]?["KMSMasterKeyArn"] == .string(keyARN))

            _ = try await Self.create(standIn, "Plain")
            let plain = try await Support.send(url, "DescribeTable", ["TableName": "Plain"], credentials: Support.keys).json["Table"]
            #expect(plain?["SSEDescription"] == nil && plain?["TableClassSummary"] == ["TableClass": "STANDARD"])

            _ = try await Self.create(standIn, "Managed", ["SSESpecification": ["Enabled": true]])
            let managed = try await Support.send(url, "DescribeTable", ["TableName": "Managed"], credentials: Support.keys).json["Table"]
            let aliases = try await Self.kms(standIn, "ListAliases").json["Aliases"]?.array ?? []
            let target = try #require(aliases.first { $0["AliasName"] == "alias/aws/dynamodb" }?["TargetKeyId"]?.string)
            #expect(managed?["SSEDescription"]?["KMSMasterKeyArn"]?.string?.hasSuffix(":key/" + target) == true)

            let again = try await Self.create(standIn, "Secret", ["SSESpecification": ["Enabled": false]])
            #expect(again.code == "ResourceInUseException")
            let kept = try await Support.send(url, "DescribeTable", ["TableName": "Secret"], credentials: Support.keys).json["Table"]
            #expect(kept?["SSEDescription"]?["KMSMasterKeyArn"] == .string(keyARN))
        }
    }

    @Test("UpdateTable that changes only encryption, class or warm throughput is answered without DynamoDB local: the table is UPDATING (and its encryption or warm throughput) until --update-seconds pass or settle, a second change meanwhile is refused, and warm throughput never goes down; an UpdateTable with throughput too sends the rest on: catches settings changes DynamoDB local refuses as nothing to update")
    func updates() async throws {
        let clock = LockedValue(Date(timeIntervalSince1970: 1_765_000_000))
        try await Self.withTables({ $0.updateSeconds = 5 }) { standIn, local in
            standIn.front.registry.setClock { clock.value }
            let url = standIn.awsURL
            _ = try await Self.create(standIn, "Music")
            let changed = try await Support.send(url, "UpdateTable", ["TableName": "Music", "TableClass": "STANDARD_INFREQUENT_ACCESS"],
                                                 credentials: Support.keys)
            #expect(changed.status == 200, "\(changed.text)")
            #expect(changed.json["TableDescription"]?["TableStatus"] == "UPDATING")
            let changedAt = changed.json["TableDescription"]?["TableClassSummary"]?["LastUpdateDateTime"]
            #expect(changedAt.flatMap { if case .number(let text) = $0 { Double(text) } else { nil } } == 1_765_000_000)
            #expect(!local.received.contains { $0.target.hasSuffix(".UpdateTable") })
            let busy = try await Support.send(url, "UpdateTable", ["TableName": "Music", "TableClass": "STANDARD"], credentials: Support.keys)
            #expect(busy.code == "ResourceInUseException" && busy.message == "Attempt to change a resource which is still in use: Table is being updated: Music")
            clock.withLock { $0 += 5 }
            #expect(try await Support.send(url, "DescribeTable", ["TableName": "Music"], credentials: Support.keys).json["Table"]?["TableStatus"] == "ACTIVE")

            let encrypted = try await Support.send(url, "UpdateTable", ["TableName": "Music", "SSESpecification": ["Enabled": true, "KMSMasterKeyId": "alias/puggledb-test"]],
                                                   credentials: Support.keys)
            #expect(encrypted.json["TableDescription"]?["SSEDescription"]?["Status"] == "UPDATING")
            let meanwhile = try await Support.send(url, "UpdateTable", ["TableName": "Music", "WarmThroughput": ["ReadUnitsPerSecond": 20000]],
                                                   credentials: Support.keys)
            #expect(meanwhile.code == "ResourceInUseException")
            await standIn.settle()
            let warm = try await Support.send(url, "UpdateTable", ["TableName": "Music", "WarmThroughput": ["ReadUnitsPerSecond": 20000]],
                                              credentials: Support.keys)
            #expect(warm.json["TableDescription"]?["WarmThroughput"] == ["ReadUnitsPerSecond": 20000, "WriteUnitsPerSecond": 4000, "Status": "UPDATING"])
            #expect(warm.json["TableDescription"]?["SSEDescription"]?["Status"] == "ENABLED")
            await standIn.settle()
            let lower = try await Support.send(url, "UpdateTable", ["TableName": "Music", "WarmThroughput": ["ReadUnitsPerSecond": 13000]], credentials: Support.keys)
            #expect(lower.code == "ValidationException" && lower.message == DynamoDBStandInRules.warmDecrease.message())

            let both = try await Support.send(url, "UpdateTable", ["TableName": "Music", "TableClass": "STANDARD", "BillingMode": "PAY_PER_REQUEST"],
                                              credentials: Support.keys)
            #expect(both.status == 200)
            let sent = try #require(local.received.last { $0.target.hasSuffix(".UpdateTable") }?.json)
            #expect(sent["TableClass"] == nil && sent["BillingMode"] == "PAY_PER_REQUEST")
        }
    }

    @Test("Encryption settings AWS refuses are refused: a key that isn't there, a disabled key, an SSEType other than KMS, a key with encryption off, a table class or warm throughput that isn't one: catches settings the account round would refuse")
    func settingRefusals() async throws {
        try await Self.withTables { standIn, local in
            let cases: [([String: DynamoDBStandInJSON], String)] = [
                (["SSESpecification": ["Enabled": true, "KMSMasterKeyId": "alias/nope"]],
                 "One or more parameter values were invalid: KMS key alias/nope was not found"),
                (["SSESpecification": ["Enabled": true, "KMSMasterKeyId": "alias/puggledb-disabled"]], "is disabled"),
                (["SSESpecification": ["Enabled": true, "SSEType": "AES256"]], "One or more parameter values were invalid: Unsupported SSEType: AES256"),
                (["SSESpecification": ["Enabled": false, "KMSMasterKeyId": "alias/puggledb-test"]], DynamoDBStandInRules.sseKeyWithoutEncryption.message()),
                (["TableClass": "GLACIER"], "1 validation error detected: Value 'GLACIER' at 'tableClass'"),
                (["WarmThroughput": ["ReadUnitsPerSecond": 0]], "One or more parameter values were invalid: ReadUnitsPerSecond must be at least 1"),
                (["WarmThroughput": [:]], "ReadUnitsPerSecond must be at least 1"),
            ]
            for (extra, words) in cases {
                let reply = try await Self.create(standIn, "Refused", extra)
                #expect(reply.code == "ValidationException" && reply.message?.contains(words) == true, "\(extra): \(reply.text)")
            }
            #expect(!local.received.contains { $0.target.hasSuffix(".CreateTable") })
        }
    }

    @Test("AWS KMS lists each account's seeded keys in each region: alias/puggledb-test enabled, alias/puggledb-disabled disabled, and alias/aws/dynamodb without a key until DescribeKey or a table makes it; DescribeKey takes an ID, key ARN, alias or alias ARN and says NotFoundException otherwise; ListKeys and ListAliases page with Limit and Marker: catches the key picker meeting a KMS it can't read")
    func kms() async throws {
        try await Self.withTables { standIn, _ in
            let before = try await Self.kms(standIn, "ListAliases")
            #expect(before.status == 200 && before.headers["content-type"] == "application/x-amz-json-1.1")
            let aliases = try #require(before.json["Aliases"]?.array)
            #expect(aliases.map { $0["AliasName"]?.string ?? "" } == ["alias/aws/dynamodb", "alias/puggledb-disabled", "alias/puggledb-test"])
            #expect(aliases[0]["TargetKeyId"] == nil && aliases[2]["TargetKeyId"] != nil)
            #expect(aliases[2]["AliasArn"] == "arn:aws:kms:us-east-1:123456789012:alias/puggledb-test")
            let keys = try #require(try await Self.kms(standIn, "ListKeys").json["Keys"]?.array)
            #expect(keys.count == 2)

            let test = try #require(try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/puggledb-test"]).json["KeyMetadata"])
            #expect(test["KeyManager"] == "CUSTOMER" && test["KeyState"] == "Enabled" && test["Enabled"] == true && test["KeySpec"] == "SYMMETRIC_DEFAULT")
            let id = try #require(test["KeyId"]?.string)
            let arn = try #require(test["Arn"]?.string)
            #expect(arn == "arn:aws:kms:us-east-1:123456789012:key/" + id)
            for name in [id, arn, "arn:aws:kms:us-east-1:123456789012:alias/puggledb-test"] {
                #expect(try await Self.kms(standIn, "DescribeKey", ["KeyId": .string(name)]).json["KeyMetadata"]?["KeyId"] == .string(id), "\(name)")
            }
            let disabled = try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/puggledb-disabled"]).json["KeyMetadata"]
            #expect(disabled?["KeyState"] == "Disabled" && disabled?["Enabled"] == false)
            let missing = try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/nope"])
            #expect(missing.status == 400 && missing.json["__type"] == "NotFoundException")
            #expect(missing.message == "Alias arn:aws:kms:us-east-1:123456789012:alias/nope is not found.")
            let missingKey = try await Self.kms(standIn, "DescribeKey", ["KeyId": "1234abcd-12ab-34cd-56ef-1234567890ab"])
            #expect(missingKey.message == "Key 'arn:aws:kms:us-east-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab' does not exist")

            let managed = try #require(try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/aws/dynamodb"]).json["KeyMetadata"])
            #expect(managed["KeyManager"] == "AWS")
            let after = try await Self.kms(standIn, "ListAliases").json["Aliases"]?.array?.first
            #expect(after?["TargetKeyId"] == managed["KeyId"])
            let paged = try await Self.kms(standIn, "ListKeys", ["Limit": 2])
            #expect(paged.json["Truncated"] == true && paged.json["Keys"]?.array?.count == 2)
            let rest = try await Self.kms(standIn, "ListKeys", ["Limit": 2, "Marker": .string(paged.json["NextMarker"]?.string ?? "")])
            #expect(rest.json["Truncated"] == false && rest.json["Keys"]?.array?.count == 1)

            let elsewhere = try await Self.kms(standIn, "ListKeys", region: "eu-west-1").json["Keys"]?.array ?? []
            #expect(elsewhere.count == 2 && !elsewhere.contains { $0["KeyId"] == .string(id) })
            let other = try await Self.kms(standIn, "DescribeKey", ["KeyId": "alias/puggledb-test"], keys: Support.extraKeys).json["KeyMetadata"]
            #expect(other?["AWSAccountId"] == "210987654321" && other?["KeyId"] != .string(id))
            let unknown = try await Self.kms(standIn, "Encrypt", ["KeyId": .string(id)])
            #expect(unknown.status == 400 && unknown.json["__type"] == "UnsupportedOperationException")
        }
    }
}
