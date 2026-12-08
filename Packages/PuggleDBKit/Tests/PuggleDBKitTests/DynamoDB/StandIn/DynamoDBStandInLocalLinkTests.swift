@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The stand-in's way to DynamoDB local: table changes sent again when DynamoDB local fails them without making them, and
/// no request after the stand-in has stopped.
@Suite("DynamoDB stand-in: its link to DynamoDB local", .timeLimit(.minutes(1)))
struct DynamoDBStandInLocalLinkTests {
    @Test("A closed link answers every later request with Unreachable instead of starting it, as an index change still waiting for DynamoDB local asks when its stand-in stops: catches a request started in an invalidated session, which ends the process")
    func closed() async throws {
        // Nothing listens on the discard port, and nothing is sent there.
        let link = DynamoDBStandInLocalLink(baseURL: try #require(URL(string: "http://127.0.0.1:9")))
        link.close()
        for _ in 0..<2 {
            do {
                _ = try await link.send(target: "DynamoDB_20120810.DescribeTable", body: Data(#"{"TableName":"orders"}"#.utf8), account: "123456789012",
                                        region: "us-east-1")
                Issue.record("A closed link sent a request")
            } catch {
                #expect(error.reason == "the stand-in has stopped")
            }
        }
    }

    /// A DynamoDB local that fails the first `operation` (CreateTable or UpdateTable) with a 500, doing it first when
    /// `makes`, and describes the table as made so far: not there before it's created, its capacity raised once it's
    /// changed. Counts how many of `operation` it got.
    static func failingOnce(_ operation: String, makes: Bool) async throws -> (server: TestHTTPServer, sent: LockedValue<Int>) {
        let sent = LockedValue(0)
        let made = LockedValue(false)
        let server = try await TestHTTPServer.start { request in
            if request.headers["x-amz-target"] == "DynamoDB_20120810." + operation {
                let count = sent.withLock { count -> Int in
                    count += 1
                    return count
                }
                guard count > 1 else {
                    if makes { made.withLock { $0 = true } }
                    return .json(#"{"__type":"com.amazonaws.dynamodb.v20120810#InternalFailure","message":"The request processing has failed because of an unknown error, exception or failure."}"#, status: 500)
                }
                made.withLock { $0 = true }
                return .json(#"{"TableDescription":{"TableName":"Music","TableStatus":"ACTIVE"}}"#)
            }
            if operation == "CreateTable", !made.value {
                return .json(#"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","message":"Cannot do operations on a non-existent table"}"#, status: 400)
            }
            let capacity = made.value && operation == "UpdateTable" ? #"{"ReadCapacityUnits":8,"WriteCapacityUnits":4}"# : #"{"ReadCapacityUnits":2,"WriteCapacityUnits":2}"#
            return .json(#"{"Table":{"TableName":"Music","TableStatus":"ACTIVE","ProvisionedThroughput":\#(capacity)}}"#)
        }
        return (server, sent)
    }

    @Test("A table DynamoDB local fails to create with a 500 is created again while DynamoDB local says it isn't there, and not once it is: catches a busy DynamoDB local's 500 passed on for a table it never made, and a table it made created twice")
    func tableCreatedAgain() async throws {
        for makes in [false, true] {
            let (server, creates) = try await Self.failingOnce("CreateTable", makes: makes)
            defer { server.stop() }
            let events = DynamoDBStandInEvents()
            let link = DynamoDBStandInLocalLink(baseURL: try #require(URL(string: server.baseURL)), events: events)
            defer { link.close() }
            let create = #"{"TableName":"Music","KeySchema":[{"AttributeName":"pk","KeyType":"HASH"}],"AttributeDefinitions":[{"AttributeName":"pk","AttributeType":"S"}],"BillingMode":"PAY_PER_REQUEST"}"#
            let reply = try await link.send(target: "DynamoDB_20120810.CreateTable", body: Data(create.utf8), account: "123456789012", region: "us-east-1")
            #expect(reply.status == (makes ? 500 : 200), "made by the failed try: \(makes)")
            #expect(creates.value == (makes ? 1 : 2), "made by the failed try: \(makes)")
            #expect(events.recorded.contains(.localResent(operation: "CreateTable", table: "Music", attempt: 2)) == !makes)
        }
    }

    @Test("A capacity change DynamoDB local fails with a 500 is sent again while its description still shows the old capacity, and not once it shows the new: catches a busy DynamoDB local's 500 passed on for a change it never made, and a change it made sent twice")
    func capacityChangeSentAgain() async throws {
        for makes in [false, true] {
            let (server, updates) = try await Self.failingOnce("UpdateTable", makes: makes)
            defer { server.stop() }
            let events = DynamoDBStandInEvents()
            let link = DynamoDBStandInLocalLink(baseURL: try #require(URL(string: server.baseURL)), events: events)
            defer { link.close() }
            let raise = #"{"TableName":"Music","ProvisionedThroughput":{"ReadCapacityUnits":8,"WriteCapacityUnits":4}}"#
            let reply = try await link.send(target: "DynamoDB_20120810.UpdateTable", body: Data(raise.utf8), account: "123456789012", region: "us-east-1")
            #expect(reply.status == (makes ? 500 : 200), "made by the failed try: \(makes)")
            #expect(updates.value == (makes ? 1 : 2), "made by the failed try: \(makes)")
            #expect(events.recorded.contains(.localResent(operation: "UpdateTable", table: "Music", attempt: 2)) == !makes)
        }
    }
}
