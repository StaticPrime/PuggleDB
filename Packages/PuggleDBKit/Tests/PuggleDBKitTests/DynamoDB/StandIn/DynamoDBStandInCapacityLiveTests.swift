@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// Capacity enforcement over the run's DynamoDB local, with a stand-in of the test's own that enforces it (the run's
/// stand-in doesn't): DynamoDB local's own ConsumedCapacity is what comes off the buckets.
@Suite("Live: DynamoDB stand-in capacity enforcement over DynamoDB local", .enabled(if: DynamoDBLive.hasLocal && DynamoDBLive.isAvailable),
       .serialized, .timeLimit(.minutes(2)))
struct DynamoDBStandInCapacityLiveTests {
    typealias Support = DynamoDBStandInTestSupport

    @Test("A table with 1 read and 1 write capacity unit takes one strongly consistent read and one small write, throttles the next of each with ProvisionedThroughputExceededException naming the table, and takes them again a second later; DynamoDB local's ConsumedCapacity is what's charged, and the caller sees none it didn't ask for: catches enforcement that never meets DynamoDB local's real replies")
    func provisioned() async throws {
        guard let standIn = try await DynamoDBLive.startStandIn({ configuration in
            configuration.enforcesCapacity = true
            configuration.runsTLS = false
        }) else { return }
        let keys = Support.keys
        let url = standIn.awsURL
        let table = DynamoDBLive.tableName("capacity")
        do {
            let created = try await Support.send(url, "CreateTable", [
                "TableName": .string(table), "BillingMode": "PROVISIONED", "ProvisionedThroughput": ["ReadCapacityUnits": 1, "WriteCapacityUnits": 1],
                "AttributeDefinitions": [["AttributeName": "pk", "AttributeType": "S"]], "KeySchema": [["AttributeName": "pk", "KeyType": "HASH"]],
            ], credentials: keys)
            #expect(created.status == 200, "\(created.text)")
            func put(_ key: String) async throws -> Support.Reply {
                try await Support.send(url, "PutItem", ["TableName": .string(table), "Item": ["pk": ["S": .string(key)]]], credentials: keys)
            }
            func get() async throws -> Support.Reply {
                try await Support.send(url, "GetItem", ["TableName": .string(table), "Key": ["pk": ["S": "a"]], "ConsistentRead": true], credentials: keys)
            }
            let first = try await put("a")
            #expect(first.status == 200 && first.json["ConsumedCapacity"] == nil, "\(first.text)")
            let throttled = try await put("b")
            #expect(throttled.code == "ProvisionedThroughputExceededException", "\(throttled.text)")
            #expect(throttled.json["ThrottlingReasons"] == .array([["reason": "TableWriteProvisionedThroughputExceeded",
                                                                    "resource": .string("arn:aws:dynamodb:us-east-1:123456789012:table/\(table)")]]))
            #expect(try await get().status == 200)
            let readThrottled = try await get()
            #expect(readThrottled.json["ThrottlingReasons"]?.array?.first?["reason"] == "TableReadProvisionedThroughputExceeded", "\(readThrottled.text)")
            try await Task.sleep(for: .milliseconds(1100))
            #expect(try await put("b").status == 200)
            #expect(try await get().json["Item"]?["pk"]?["S"] == "a")
            _ = try await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
        } catch {
            _ = try? await Support.send(url, "DeleteTable", ["TableName": .string(table)], credentials: keys)
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }
}
