import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB global tables")
struct DynamoDBGlobalTableTests {
    private let regional = #"{"TableName":"orders","TableArn":"arn:aws:dynamodb:us-east-1:123456789012:table/orders","TableStatus":"ACTIVE","#
        + #""BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"}}"#
    private let global = #"{"TableName":"orders","TableArn":"arn:aws:dynamodb:us-east-1:123456789012:table/orders","TableStatus":"ACTIVE","#
        + #""GlobalTableVersion":"2019.11.21","Replicas":[{"RegionName":"us-east-1","ReplicaStatus":"ACTIVE"},"#
        + #"{"RegionName":"eu-west-1","ReplicaStatus":"ACTIVE","KMSMasterKeyId":"arn:aws:kms:eu-west-1:123456789012:key/k","#
        + #""OnDemandThroughputOverride":{"MaxReadRequestUnits":200},"ReplicaTableClassSummary":{"TableClass":"STANDARD_INFREQUENT_ACCESS"},"#
        + #""GlobalSecondaryIndexes":[{"IndexName":"status-index","OnDemandThroughputOverride":{"MaxReadRequestUnits":50}}]},"#
        + #"{"RegionName":"ap-south-1","ReplicaStatus":"CREATING","ReplicaStatusPercentProgress":"45"}]}"#
    private let strong = #"{"TableName":"orders","TableArn":"arn:aws:dynamodb:us-east-1:123456789012:table/orders","TableStatus":"ACTIVE","#
        + #""GlobalTableVersion":"2019.11.21","MultiRegionConsistency":"STRONG","Replicas":[{"RegionName":"us-east-1","ReplicaStatus":"ACTIVE"},"#
        + #"{"RegionName":"us-east-2","ReplicaStatus":"ACTIVE"}],"GlobalTableWitnesses":[{"RegionName":"us-west-2","WitnessStatus":"ACTIVE"}]}"#

    @Test("A global table's description gives its version, replicas with their own settings and progress, consistency and witness")
    func facts() throws {
        let table = try DynamoDBOpsTest.table(global)
        #expect(table.globalTable.isGlobal)
        #expect(table.globalTable.version == "2019.11.21")
        #expect(table.globalTable.replicas.map(\.regionName) == ["us-east-1", "eu-west-1", "ap-south-1"])
        let europe = table.globalTable.replicas[1]
        #expect(europe.maxReadRequestUnitsOverride == 200)
        #expect(europe.tableClass == "STANDARD_INFREQUENT_ACCESS")
        #expect(europe.indexes == [DynamoDBReplicaIndexSettings(indexName: "status-index", maxReadRequestUnits: 50)])
        #expect(europe.kmsKeyID == "arn:aws:kms:eu-west-1:123456789012:key/k")
        #expect(table.globalTable.replicas[2].isChanging)
        #expect(table.globalTable.replicas[2].statusWords == "Creating (45%)")
        #expect(!table.isSettled)
        let strongTable = try DynamoDBOpsTest.table(strong)
        #expect(strongTable.globalTable.consistency == .strong)
        #expect(strongTable.globalTable.witnesses == [DynamoDBGlobalTableWitness(regionName: "us-west-2", status: "ACTIVE")])
        #expect(try !DynamoDBOpsTest.table(regional).globalTable.isGlobal)
    }

    @Test("Adding a replica sends UpdateTable with ReplicaUpdates Create, its own settings, and the consistency when the table becomes global; deleting sends Delete with the region alone: catches a write-capacity override, which DynamoDB refuses")
    func replicaUpdatesBody() throws {
        let create = DynamoDBReplicaUpdatesRequest(tableName: "orders", changes: [.create(DynamoDBReplicaSettings(
            regionName: "eu-west-1", kmsMasterKeyID: "alias/orders", maxReadRequestUnits: 100, tableClass: "STANDARD",
            indexes: [DynamoDBReplicaIndexSettings(indexName: "status-index", maxReadRequestUnits: 40), DynamoDBReplicaIndexSettings(indexName: "plain")]))],
            consistency: .eventual)
        #expect(DynamoDBUnitTest.object(try create.body()) == DynamoDBUnitTest.object(#"""
            {"TableName":"orders","ReplicaUpdates":[{"Create":{"RegionName":"eu-west-1","KMSMasterKeyId":"alias/orders",
            "OnDemandThroughputOverride":{"MaxReadRequestUnits":100},"GlobalSecondaryIndexes":[{"IndexName":"status-index",
            "OnDemandThroughputOverride":{"MaxReadRequestUnits":40}}],"TableClassOverride":"STANDARD"}}],"MultiRegionConsistency":"EVENTUAL"}
            """#))
        let delete = DynamoDBReplicaUpdatesRequest(tableName: "orders", changes: [.delete(region: "eu-west-1")])
        #expect(DynamoDBUnitTest.object(try delete.body()) == DynamoDBUnitTest.object(#"{"TableName":"orders","ReplicaUpdates":[{"Delete":{"RegionName":"eu-west-1"}}]}"#))
        let update = DynamoDBReplicaUpdatesRequest(tableName: "orders", changes: [.update(DynamoDBReplicaSettings(regionName: "eu-west-1", readCapacityUnits: 7))])
        #expect(DynamoDBUnitTest.object(try update.body()) == DynamoDBUnitTest.object(#"""
            {"TableName":"orders","ReplicaUpdates":[{"Update":{"RegionName":"eu-west-1","ProvisionedThroughputOverride":{"ReadCapacityUnits":7}}}]}
            """#))
        #expect(create.isWrite)
    }

    @Test("DescribeGlobalTable tells a legacy global table from a table of one region (GlobalTableNotFoundException); a current one is known from its description without asking: catches a regional table taken for a legacy one")
    func shapes() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { request in
            if DynamoDBOpsTest.body(request)["GlobalTableName"] as? String == "legacy" {
                return .json(#"{"GlobalTableDescription":{"GlobalTableName":"legacy","GlobalTableStatus":"ACTIVE","ReplicationGroup":[{"RegionName":"us-east-1"},{"RegionName":"eu-west-1"}]}}"#)
            }
            return .error("GlobalTableNotFoundException", "Global table not found")
        }
        let current = try await DynamoDBGlobalTables.shape(of: try DynamoDBOpsTest.table(global), client: client)
        guard case .current(let facts) = current.shape else { Issue.record("not current"); return }
        #expect(facts.replicas.count == 3)
        #expect(exchange.operations.isEmpty)
        let alone = try await DynamoDBGlobalTables.shape(of: try DynamoDBOpsTest.table(regional), client: client)
        #expect(alone.shape == .regional)
        var legacyTable = try DynamoDBOpsTest.table(regional)
        legacyTable.name = "legacy"
        let legacy = try await DynamoDBGlobalTables.shape(of: legacyTable, client: client)
        guard case .legacy(let old) = legacy.shape else { Issue.record("not legacy"); return }
        #expect(old.replicationGroup.map(\.regionName) == ["us-east-1", "eu-west-1"])
        #expect(exchange.operations == ["DescribeGlobalTable", "DescribeGlobalTable"])
    }

    @Test("Keys that may not call DescribeGlobalTable leave the table regional with a note; DynamoDB local isn't asked")
    func shapeWithoutPermission() async throws {
        let (client, _) = DynamoDBOpsTest.client { _ in .error("AccessDeniedException", "User is not authorized to perform: dynamodb:DescribeGlobalTable") }
        let answer = try await DynamoDBGlobalTables.shape(of: try DynamoDBOpsTest.table(regional), client: client)
        #expect(answer.shape == .regional)
        #expect(answer.note?.contains("dynamodb:DescribeGlobalTable") == true)
        let exchange = DynamoDBScriptedExchange([.json("{}")])
        let local = try await DynamoDBGlobalTables.shape(of: try DynamoDBOpsTest.table(regional), client: DynamoDBUnitTest.client(exchange))
        #expect(local.shape == .regional)
        #expect(exchange.operations.isEmpty)
    }

    @Test("Replica changes are refused as DynamoDB would: on DynamoDB local, a read-only connection, a legacy table, while a replica changes, for strong consistency (adding, or removing one alone), and the connection's own region: catches a change sent that DynamoDB refuses")
    func refusals() throws {
        let profile = DynamoDBOpsTest.awsProfile()
        let busy = try DynamoDBOpsTest.table(global)
        #expect(DynamoDBGlobalTables.addRefusal(busy, shape: .current(busy.globalTable), profile: profile)?.contains("ap-south-1") == true)
        var settled = busy
        settled.globalTable.replicas.removeLast()
        #expect(DynamoDBGlobalTables.addRefusal(settled, shape: .current(settled.globalTable), profile: profile) == nil)
        #expect(DynamoDBGlobalTables.deleteRefusal(settled, region: "eu-west-1", shape: .current(settled.globalTable), profile: profile) == nil)
        #expect(DynamoDBGlobalTables.deleteRefusal(settled, region: "us-east-1", shape: .current(settled.globalTable), profile: profile)?
            .contains("own region") == true)
        #expect(DynamoDBGlobalTables.updateRefusal(settled, region: "eu-west-1", shape: .current(settled.globalTable), profile: profile) == nil)
        let strongTable = try DynamoDBOpsTest.table(strong)
        #expect(DynamoDBGlobalTables.addRefusal(strongTable, shape: .current(strongTable.globalTable), profile: profile)?.contains("strong") == true)
        #expect(DynamoDBGlobalTables.deleteRefusal(strongTable, region: "us-east-2", shape: .current(strongTable.globalTable), profile: profile) != nil)
        let regionalTable = try DynamoDBOpsTest.table(regional)
        let legacy = DynamoDBLegacyGlobalTable(RelationalJSONValue.object([]))
        #expect(DynamoDBGlobalTables.addRefusal(regionalTable, shape: .legacy(legacy), profile: profile) == DynamoDBGlobalTables.legacyExplanation)
        #expect(DynamoDBGlobalTables.addRefusal(regionalTable, shape: .regional, profile: DynamoDBUnitTest.localProfile())?.contains("DynamoDB local") == true)
        #expect(DynamoDBGlobalTables.addRefusal(regionalTable, shape: .regional, profile: DynamoDBOpsTest.awsProfile(isReadOnly: true))?.contains("read-only") == true)
        #expect(DynamoDBGlobalTables.legacyExplanation.contains("2017.11.29"))
        #expect(DynamoDBGlobalTables.legacyExplanation.contains("2019.11.21"))
    }

    @Test("A replica may go to the regions of the table's partition it hasn't a replica or witness in; strong consistency only where it's offered: catches a China region offered for a table in us-east-1")
    func replicaRegions() throws {
        let table = try DynamoDBOpsTest.table(global)
        let codes = DynamoDBGlobalTables.regions(forReplicaOf: table).map(\.code)
        #expect(!codes.contains("us-east-1"))
        #expect(!codes.contains("eu-west-1"))
        #expect(codes.contains("us-west-2"))
        #expect(!codes.contains { $0.hasPrefix("cn-") || $0.hasPrefix("us-gov-") })
        let strongCodes = DynamoDBGlobalTables.regions(forReplicaOf: try DynamoDBOpsTest.table(regional), strongConsistency: true).map(\.code)
        #expect(Set(strongCodes).isSubset(of: DynamoDBGlobalTables.strongConsistencyRegions))
        #expect(!strongCodes.contains("sa-east-1"))
    }

    @Test("Waiting reads the table again, with growing waits, until its replicas are ACTIVE")
    func waitsUntilSettled() async throws {
        let calls = LockedValue(0)
        let exchange = DynamoDBScriptedExchange { _ in
            let call = calls.withLock { value -> Int in
                value += 1
                return value
            }
            let status = call < 3 ? "CREATING" : "ACTIVE"
            return .json(#"{"Table":{"TableName":"orders","TableStatus":"ACTIVE","Replicas":[{"RegionName":"eu-west-1","ReplicaStatus":""# + status + #""}]}}"#)
        }
        let waits = LockedValue<[Duration]>([])
        let client = DynamoDBUnitTest.client(exchange, profile: DynamoDBOpsTest.awsProfile(), waits: waits)
        let table = try await DynamoDBGlobalTables.waitUntilSettled("orders", client: client)
        #expect(table.isSettled)
        #expect(exchange.operations == ["DescribeTable", "DescribeTable", "DescribeTable"])
        #expect(waits.value == [.milliseconds(500), .seconds(1)])
    }

    @Test("Another region of the connection is reached at its own endpoints, signed for it, with FIPS dropped where it has none; DynamoDB local stays where it is")
    func otherRegion() async throws {
        try await AWSTestHooks.exclusive {
            let (client, exchange) = DynamoDBOpsTest.client(profile: DynamoDBOpsTest.awsProfile(region: "us-east-1", fips: true)) { _ in .json(#"{"TableNames":[]}"#) }
            let europe = client.inRegion("eu-west-1")
            #expect(europe.profile.effectiveRegion == "eu-west-1")
            #expect(!europe.profile.usesFIPS)
            _ = try await europe.send(DynamoDBListTablesRequest())
            #expect(exchange.requests.first?.url.host == "dynamodb.eu-west-1.amazonaws.com")
            #expect(exchange.requests.first?.headers["authorization"]?.contains("/eu-west-1/dynamodb/") == true)
            #expect(client.inRegion("us-west-2").profile.usesFIPS)
            let local = DynamoDBUnitTest.client(DynamoDBScriptedExchange([.json("{}")]))
            #expect(!local.reachesOtherRegions)
            #expect(local.inRegion("eu-west-1").profile.effectiveRegion == local.profile.effectiveRegion)
        }
    }
}
