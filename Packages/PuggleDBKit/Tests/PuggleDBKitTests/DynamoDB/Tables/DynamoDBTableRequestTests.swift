import Foundation
import Testing
@testable import PuggleDBKit

/// Table descriptions and bodies the table suites share.
enum DynamoDBTablesFixture {
    /// 2026-12-07 12:00 UTC.
    static let noon = Date(timeIntervalSince1970: 1_796_644_800)

    static func table(_ json: String) -> DynamoDBTableDescription {
        // The fixtures are written by hand; a broken one fails the test that uses it.
        (try? DynamoDBTableDescription(rawJSON: Data(json.utf8))) ?? DynamoDBTableDescription(tableName: "broken fixture")
    }

    static func attribute(_ name: String, _ type: DynamoDBValueType = .string) -> DynamoDBAttributeDefinition {
        DynamoDBAttributeDefinition(attributeName: name, attributeType: type)
    }

    /// A provisioned table, "orders": pk/sk, the global index "by-status" (5/5) and the local index "by-total".
    static func provisioned(status: String = "ACTIVE", indexStatus: String = "ACTIVE", backfilling: Bool = false, decreases: Int = 0,
                            lastDecrease: Date? = nil, lastSwitchToOnDemand: Date? = nil, extra: String = "") -> DynamoDBTableDescription {
        let decrease = lastDecrease.map { #","LastDecreaseDateTime":\#($0.timeIntervalSince1970)"# } ?? ""
        let switched = lastSwitchToOnDemand.map { #","LastUpdateToPayPerRequestDateTime":\#($0.timeIntervalSince1970)"# } ?? ""
        return table(#"""
        {"TableName":"orders","TableArn":"arn:aws:dynamodb:us-west-2:123456789012:table/orders","TableStatus":"\#(status)",
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
         "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"S"},
                                 {"AttributeName":"status","AttributeType":"S"},{"AttributeName":"total","AttributeType":"N"}],
         "BillingModeSummary":{"BillingMode":"PROVISIONED"\#(switched)},
         "ProvisionedThroughput":{"ReadCapacityUnits":10,"WriteCapacityUnits":10,"NumberOfDecreasesToday":\#(decreases)\#(decrease)},
         "GlobalSecondaryIndexes":[{"IndexName":"by-status","IndexStatus":"\#(indexStatus)","Backfilling":\#(backfilling),
           "KeySchema":[{"AttributeName":"status","KeyType":"HASH"}],"Projection":{"ProjectionType":"KEYS_ONLY"},
           "ProvisionedThroughput":{"ReadCapacityUnits":5,"WriteCapacityUnits":5,"NumberOfDecreasesToday":0}}],
         "LocalSecondaryIndexes":[{"IndexName":"by-total","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"total","KeyType":"RANGE"}],
           "Projection":{"ProjectionType":"INCLUDE","NonKeyAttributes":["customer"]}}]\#(extra)}
        """#)
    }

    /// An on-demand table, "events", as DynamoDB local describes one: no billing mode summary, 0/0 capacity.
    static func localOnDemand() -> DynamoDBTableDescription {
        table(#"""
        {"TableName":"events","TableArn":"arn:aws:dynamodb:ddblocal:000000000000:table/events","TableStatus":"ACTIVE",
         "KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"id","AttributeType":"N"}],
         "ProvisionedThroughput":{"ReadCapacityUnits":0,"WriteCapacityUnits":0,"NumberOfDecreasesToday":0}}
        """#)
    }

    static func same(_ data: Data, _ text: String) -> Bool {
        guard let left = DynamoDBUnitTest.object(data), let right = DynamoDBUnitTest.object(text) else { return false }
        return left == right
    }
}

@Suite("DynamoDB table requests")
struct DynamoDBTableRequestTests {
    private typealias F = DynamoDBTablesFixture

    @Test("CreateTable sends every setting the form has: keys, each key attribute's type once, provisioned capacity for the table and its global index, the local index under the table's partition key, the stream, a customer managed key, the class, deletion protection, tags and the policy")
    func createTableBody() throws {
        let definition = DynamoDBTableDefinition(
            tableName: "orders", partitionKey: F.attribute("pk"), sortKey: F.attribute("sk"), billingMode: .provisioned,
            capacity: DynamoDBCapacityUnits(read: 5, write: 2),
            globalIndexes: [DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: F.attribute("status"), sortKey: F.attribute("sk"),
                                                          projection: DynamoDBProjection(projectionType: .keysOnly),
                                                          capacity: DynamoDBCapacityUnits(read: 1, write: 1))],
            localIndexes: [DynamoDBLocalIndexDefinition(name: "by-total", sortKey: F.attribute("total", .number),
                                                        projection: DynamoDBProjection(projectionType: .include, nonKeyAttributes: ["customer"]))],
            stream: .newAndOldImages, encryption: .customerManaged(" alias/orders-key "), tableClass: .standardInfrequentAccess,
            deletionProtection: true, tags: [DynamoDBTag(key: "team", value: "data")], resourcePolicy: #"{"Version":"2012-10-17","Statement":[]}"#)
        #expect(definition.problems.isEmpty)
        let body = try DynamoDBCreateTableRequest(definition).body()
        #expect(F.same(body, #"""
        {"TableName":"orders",
         "AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"},{"AttributeName":"sk","AttributeType":"S"},
                                 {"AttributeName":"status","AttributeType":"S"},{"AttributeName":"total","AttributeType":"N"}],
         "KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
         "BillingMode":"PROVISIONED","ProvisionedThroughput":{"ReadCapacityUnits":5,"WriteCapacityUnits":2},
         "GlobalSecondaryIndexes":[{"IndexName":"by-status","KeySchema":[{"AttributeName":"status","KeyType":"HASH"},{"AttributeName":"sk","KeyType":"RANGE"}],
                                    "Projection":{"ProjectionType":"KEYS_ONLY"},"ProvisionedThroughput":{"ReadCapacityUnits":1,"WriteCapacityUnits":1}}],
         "LocalSecondaryIndexes":[{"IndexName":"by-total","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"},{"AttributeName":"total","KeyType":"RANGE"}],
                                   "Projection":{"ProjectionType":"INCLUDE","NonKeyAttributes":["customer"]}}],
         "StreamSpecification":{"StreamEnabled":true,"StreamViewType":"NEW_AND_OLD_IMAGES"},
         "SSESpecification":{"Enabled":true,"SSEType":"KMS","KMSMasterKeyId":"alias/orders-key"},
         "TableClass":"STANDARD_INFREQUENT_ACCESS","DeletionProtectionEnabled":true,"Tags":[{"Key":"team","Value":"data"}],
         "ResourcePolicy":"{\"Version\":\"2012-10-17\",\"Statement\":[]}"}
        """#))
    }

    @Test("An on-demand table with the defaults sends only what it must: no capacity, no SSESpecification for the AWS owned key, no class for Standard; the AWS managed key sends SSE without a key ID")
    func createTableDefaults() throws {
        var definition = DynamoDBTableDefinition(tableName: "events", partitionKey: F.attribute("id", .number))
        #expect(F.same(try DynamoDBCreateTableRequest(definition).body(), #"""
        {"TableName":"events","AttributeDefinitions":[{"AttributeName":"id","AttributeType":"N"}],
         "KeySchema":[{"AttributeName":"id","KeyType":"HASH"}],"BillingMode":"PAY_PER_REQUEST"}
        """#))
        definition.encryption = .awsManaged
        definition.onDemandMaximum = DynamoDBOnDemandMaximum(read: 100)
        let body = try #require(DynamoDBUnitTest.object(try DynamoDBCreateTableRequest(definition).body()))
        #expect(body["SSESpecification"] as? NSDictionary == ["Enabled": true, "SSEType": "KMS"])
        #expect(body["OnDemandThroughput"] as? NSDictionary == ["MaxReadRequestUnits": 100])
    }

    @Test("CreateTable's reply reads as the table CREATING, from TableDescription")
    func createTableReply() throws {
        let table = try DynamoDBCreateTableRequest.response(from: Data(#"{"TableDescription":{"TableName":"events","TableStatus":"CREATING","KeySchema":[{"AttributeName":"id","KeyType":"HASH"}]}}"#.utf8))
        #expect(table.tableName == "events")
        #expect(table.tableStatus == "CREATING")
        #expect(table.partitionKey == "id")
    }

    @Test("A definition DynamoDB would refuse says why in sentences: names, key types, sort key equal to the partition key, one type per attribute, capacity, index rules, tags, policy, an empty key")
    func definitionProblems() {
        var definition = DynamoDBTableDefinition(tableName: "ab", partitionKey: F.attribute("pk", .bool), sortKey: F.attribute("pk", .bool))
        definition.billingMode = .provisioned
        definition.globalIndexes = [DynamoDBGlobalIndexDefinition(name: "by status", partitionKey: F.attribute("sk", .number)),
                                    DynamoDBGlobalIndexDefinition(name: "dup", partitionKeys: [], projection: DynamoDBProjection(projectionType: .include))]
        definition.localIndexes = [DynamoDBLocalIndexDefinition(name: "dup", sortKey: F.attribute("sk"))]
        definition.tags = [DynamoDBTag(key: "aws:team", value: "x"), DynamoDBTag(key: "a@b", value: "")]
        definition.resourcePolicy = "[]"
        definition.encryption = .customerManaged(" ")
        let problems = definition.problems
        let expected = ["“ab” can’t be a table’s name", "keys are Strings, Numbers or Binary", "both “pk”", "A provisioned table needs its read",
                        "“by status” can’t be an index’s name", "Two indexes are named “dup”", "partition key of 1 to 4", "name at least one",
                        "is a Number in one key and a String in another", "Tag keys starting “aws:”", "characters tags can’t", "isn’t a JSON object",
                        "customer managed KMS key"]
        for text in expected {
            #expect(problems.contains { $0.contains(text) }, "missing: \(text) in \(problems)")
        }
        let fine = DynamoDBTableDefinition(tableName: "orders.v2_x-1", partitionKey: F.attribute("pk"))
        #expect(fine.problems.isEmpty)
        var noSort = fine
        noSort.localIndexes = [DynamoDBLocalIndexDefinition(name: "by-total", sortKey: F.attribute("total", .number))]
        #expect(noSort.problems == ["Local secondary indexes need a table with a sort key."])
    }

    @Test("A table like another copies its keys, indexes with projections and capacity, billing, stream, class and KMS key, and leaves deletion protection off")
    func definitionLikeTable() throws {
        let source = F.provisioned(extra: #"""
        ,"StreamSpecification":{"StreamEnabled":true,"StreamViewType":"KEYS_ONLY"},"DeletionProtectionEnabled":true,
         "SSEDescription":{"Status":"ENABLED","SSEType":"KMS","KMSMasterKeyArn":"arn:aws:kms:us-west-2:123456789012:key/k-1"},
         "TableClassSummary":{"TableClass":"STANDARD_INFREQUENT_ACCESS"}
        """#)
        let copy = try #require(DynamoDBTableDefinition(like: source, named: "orders-copy"))
        #expect(copy.tableName == "orders-copy")
        #expect(copy.partitionKey == F.attribute("pk"))
        #expect(copy.sortKey == F.attribute("sk"))
        #expect(copy.billingMode == .provisioned)
        #expect(copy.capacity == DynamoDBCapacityUnits(read: 10, write: 10))
        #expect(copy.globalIndexes.map(\.name) == ["by-status"])
        #expect(copy.globalIndexes.first?.capacity == DynamoDBCapacityUnits(read: 5, write: 5))
        #expect(copy.globalIndexes.first?.projection.projectionType == .keysOnly)
        #expect(copy.localIndexes.first?.sortKey == F.attribute("total", .number))
        #expect(copy.localIndexes.first?.projection.nonKeyAttributes == ["customer"])
        #expect(copy.stream == .keysOnly)
        #expect(copy.tableClass == .standardInfrequentAccess)
        #expect(copy.encryption == .customerManaged("arn:aws:kms:us-west-2:123456789012:key/k-1"))
        #expect(copy.deletionProtection == false)
        #expect(copy.problems.isEmpty)
        let local = try #require(DynamoDBTableDefinition(like: F.localOnDemand(), named: "events-copy"))
        #expect(local.billingMode == .onDemand)
        #expect(local.capacity == nil)
        #expect(local.partitionKey == F.attribute("id", .number))
    }

    @Test("UpdateTable sends one kind of change: a new index with its key attributes' types and the table's billing; an index deleted; capacity with an index's; the stream off; the AWS owned key; deletion protection")
    func updateTableBodies() throws {
        let index = DynamoDBGlobalIndexDefinition(name: "by-day", partitionKey: F.attribute("day"), sortKey: F.attribute("at", .number),
                                                  capacity: DynamoDBCapacityUnits(read: 2, write: 3))
        func body(_ change: DynamoDBTableChange, _ billing: DynamoDBBillingMode = .onDemand) throws -> Data {
            try DynamoDBUpdateTableRequest(tableName: "orders", change: change, billingMode: billing).body()
        }
        #expect(F.same(try body(.createIndex(index), .provisioned), #"""
        {"TableName":"orders","AttributeDefinitions":[{"AttributeName":"day","AttributeType":"S"},{"AttributeName":"at","AttributeType":"N"}],
         "GlobalSecondaryIndexUpdates":[{"Create":{"IndexName":"by-day","KeySchema":[{"AttributeName":"day","KeyType":"HASH"},{"AttributeName":"at","KeyType":"RANGE"}],
           "Projection":{"ProjectionType":"ALL"},"ProvisionedThroughput":{"ReadCapacityUnits":2,"WriteCapacityUnits":3}}}]}
        """#))
        let onDemandIndex = try #require(DynamoDBUnitTest.object(try body(.createIndex(index))))
        #expect(((onDemandIndex["GlobalSecondaryIndexUpdates"] as? NSArray)?.firstObject as? NSDictionary).flatMap { ($0["Create"] as? NSDictionary)?["ProvisionedThroughput"] } == nil)
        #expect(F.same(try body(.deleteIndex("by-status")), #"{"TableName":"orders","GlobalSecondaryIndexUpdates":[{"Delete":{"IndexName":"by-status"}}]}"#))
        let capacity = DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: 4, write: 4),
                                              indexes: ["by-status": DynamoDBCapacityUnits(read: 1, write: 2)])
        #expect(F.same(try body(.capacity(capacity)), #"""
        {"TableName":"orders","BillingMode":"PROVISIONED","ProvisionedThroughput":{"ReadCapacityUnits":4,"WriteCapacityUnits":4},
         "GlobalSecondaryIndexUpdates":[{"Update":{"IndexName":"by-status","ProvisionedThroughput":{"ReadCapacityUnits":1,"WriteCapacityUnits":2}}}]}
        """#))
        #expect(F.same(try body(.capacity(DynamoDBCapacityChange(billingMode: .onDemand))), #"{"TableName":"orders","BillingMode":"PAY_PER_REQUEST"}"#))
        #expect(F.same(try body(.stream(nil)), #"{"TableName":"orders","StreamSpecification":{"StreamEnabled":false}}"#))
        #expect(F.same(try body(.encryption(.awsOwned)), #"{"TableName":"orders","SSESpecification":{"Enabled":false}}"#))
        #expect(F.same(try body(.tableClass(.standard)), #"{"TableName":"orders","TableClass":"STANDARD"}"#))
        #expect(F.same(try body(.deletionProtection(false)), #"{"TableName":"orders","DeletionProtectionEnabled":false}"#))
        #expect(F.same(try body(.onDemandMaximum(table: .removed, indexes: ["by-status": DynamoDBOnDemandMaximum(write: 50)])), #"""
        {"TableName":"orders","OnDemandThroughput":{"MaxReadRequestUnits":-1,"MaxWriteRequestUnits":-1},
         "GlobalSecondaryIndexUpdates":[{"Update":{"IndexName":"by-status","OnDemandThroughput":{"MaxWriteRequestUnits":50}}}]}
        """#))
    }

    @Test("Time to live: UpdateTimeToLive sends the specification and reads ENABLING or DISABLING; DescribeTimeToLive reads the attribute")
    func timeToLive() async throws {
        let exchange = DynamoDBScriptedExchange([.checked(#"{"TimeToLiveSpecification":{"Enabled":true,"AttributeName":"expiresAt"}}"#),
                                                 .checked(#"{"TimeToLiveDescription":{"TimeToLiveStatus":"ENABLING","AttributeName":"expiresAt"}}"#)])
        let client = DynamoDBUnitTest.client(exchange)
        let changed = try await client.send(DynamoDBUpdateTimeToLiveRequest(tableName: "orders", isEnabled: true, attributeName: "expiresAt"))
        #expect(changed == DynamoDBTimeToLive(status: "ENABLING", attributeName: "expiresAt"))
        #expect(F.same(exchange.requests[0].body, #"{"TableName":"orders","TimeToLiveSpecification":{"Enabled":true,"AttributeName":"expiresAt"}}"#))
        let read = try await client.send(DynamoDBDescribeTimeToLiveRequest(tableName: "orders"))
        #expect(read.isChanging && read.isOn)
        #expect(read.words == "Turning on (expiresAt)")
    }

    @Test("Tags are listed page by page with NextToken; TagResource and UntagResource send the ARN with the tags or keys")
    func tags() async throws {
        let exchange = DynamoDBScriptedExchange([.checked(#"{"Tags":[{"Key":"a","Value":"1"}],"NextToken":"t-2"}"#),
                                                 .checked(#"{"Tags":[{"Key":"b","Value":"2"}]}"#), .checked("{}")])
        let client = DynamoDBUnitTest.client(exchange)
        let arn = "arn:aws:dynamodb:us-west-2:123456789012:table/orders"
        let tags = try await DynamoDBListTagsRequest.all(resourceARN: arn, client: client)
        #expect(tags == [DynamoDBTag(key: "a", value: "1"), DynamoDBTag(key: "b", value: "2")])
        #expect(F.same(exchange.requests[1].body, #"{"ResourceArn":"\#(arn)","NextToken":"t-2"}"#))
        try await client.send(DynamoDBTagResourceRequest(resourceARN: arn, tags: [DynamoDBTag(key: "team", value: "x")]))
        try await client.send(DynamoDBUntagResourceRequest(resourceARN: arn, tagKeys: ["a"]))
        #expect(exchange.operations == ["ListTagsOfResource", "ListTagsOfResource", "TagResource", "UntagResource"])
        #expect(F.same(exchange.requests[2].body, #"{"ResourceArn":"\#(arn)","Tags":[{"Key":"team","Value":"x"}]}"#))
        #expect(F.same(exchange.requests[3].body, #"{"ResourceArn":"\#(arn)","TagKeys":["a"]}"#))
    }

    @Test("A table without a policy reads as none, not as an error; putting one sends the revision it replaces, or NO_POLICY for a first one")
    func resourcePolicy() async throws {
        let exchange = DynamoDBScriptedExchange([.error("PolicyNotFoundException", "Resource-based policy not found for the provided ResourceArn."),
                                                 .checked(#"{"RevisionId":"r-1"}"#)])
        let client = DynamoDBUnitTest.client(exchange)
        let arn = "arn:aws:dynamodb:us-west-2:123456789012:table/orders"
        #expect(try await DynamoDBGetResourcePolicyRequest.policy(of: arn, client: client) == nil)
        let revision = try await client.send(DynamoDBPutResourcePolicyRequest(resourceARN: arn, policy: "{}", expectedRevisionID: DynamoDBPutResourcePolicyRequest.noPolicy))
        #expect(revision == "r-1")
        #expect(F.same(exchange.requests[1].body, #"{"ResourceArn":"\#(arn)","Policy":"{}","ExpectedRevisionId":"NO_POLICY"}"#))
    }

    @Test("Tag and policy limits are DynamoDB's: 50 tags, 128 and 256 characters, its own characters; 20 KB of policy counted as sent")
    func namingLimits() {
        #expect(DynamoDBNaming.problems(tags: [DynamoDBTag(key: "Cost center", value: "a+b-c=d.e_f:g/h")]).isEmpty)
        #expect(DynamoDBNaming.problems(tags: (0..<51).map { DynamoDBTag(key: "k\($0)", value: "") }).first?.contains("at most 50") == true)
        #expect(DynamoDBNaming.problems(tags: [DynamoDBTag(key: String(repeating: "k", count: 129), value: "")]).first?.contains("128") == true)
        #expect(DynamoDBNaming.problems(tags: [DynamoDBTag(key: "k", value: String(repeating: "v", count: 257))]).first?.contains("256") == true)
        let big = #"{"Statement":""# + String(repeating: "x", count: 20_480) + #""}"#
        #expect(DynamoDBNaming.problem(policy: big)?.contains("20 KB") == true)
        #expect(DynamoDBNaming.minified(policy: "{ \"a\" : [ 1 , 2 ] }") == #"{"a":[1,2]}"#)
        #expect(DynamoDBNaming.problem(tableOrIndexName: "abc", what: "table") == nil)
        #expect(DynamoDBNaming.problem(tableOrIndexName: "a/b", what: "table") != nil)
    }

    @Test("Settings read DescribeTable's other members: billing inferred for DynamoDB local's on-demand tables, the KMS key, the class, an index filling, the stream")
    func settings() {
        let local = DynamoDBTableSettings(F.localOnDemand())
        #expect(local.billingModeText == nil)
        #expect(local.billingMode == .onDemand)
        #expect(local.encryption == nil)
        let table = F.provisioned(indexStatus: "CREATING", backfilling: true, extra: #"""
        ,"StreamSpecification":{"StreamEnabled":true,"StreamViewType":"NEW_IMAGE"},
         "SSEDescription":{"Status":"ENABLED","SSEType":"KMS","KMSMasterKeyArn":"arn:aws:kms:us-west-2:123456789012:key/k-1"},
         "TableClassSummary":{"TableClass":"STANDARD_INFREQUENT_ACCESS","LastUpdateDateTime":1796601600}
        """#)
        let settings = DynamoDBTableSettings(table)
        #expect(settings.billingMode == .provisioned)
        #expect(settings.streamViewType == .newImage)
        #expect(settings.encryption?.kmsKeyARN == "arn:aws:kms:us-west-2:123456789012:key/k-1")
        #expect(settings.tableClass == .standardInfrequentAccess)
        #expect(settings.tableClassChanged == Date(timeIntervalSince1970: 1_796_601_600))
        #expect(settings.index("by-status")?.isBackfilling == true)
        #expect(settings.index("by-status")?.provisionedThroughput?.readCapacityUnits == 5)
        let disabled = DynamoDBTableSettings(F.provisioned(extra: #","SSEDescription":{"Status":"DISABLED"}"#))
        #expect(disabled.encryption == nil)
    }
}
