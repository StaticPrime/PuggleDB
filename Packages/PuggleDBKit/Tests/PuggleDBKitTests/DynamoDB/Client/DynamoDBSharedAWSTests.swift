import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB's additions to the shared AWS client")
struct DynamoDBSharedAWSTests {
    @Test("The shared AWS client can sign the host it sends to, go through a connection's own session, speak JSON 1.0 and keep an error's body; by default it signs the real host as before: catches a seam that changed Aurora's or Redshift's requests")
    func seams() async throws {
        let keys = DynamoDBUnitTest.keys
        let endpoint = try await ScriptedAWSEndpoint.start(credentials: [keys], checksSentHost: true) { call in
            call.action == "DescribeLimits" ? AWSReplies.json10(#"{"AccountMaxReadCapacityUnits":80000}"#)
                : AWSReplies.json10Error("TransactionCanceledException", "Cancelled", extra: #","CancellationReasons":[{"Code":"None"}]"#)
        }
        defer { endpoint.stop() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        var client = AWSHTTPClient()
        client.endpoint = endpoint.url
        client.signsSentHost = true
        client.session = session
        let reply = try await client.json(service: "dynamodb", target: "DynamoDB_20120810", operation: "DescribeLimits", [String: String](),
                                          region: "us-east-1", credentials: keys, contentType: AWSJSONProtocol.contentType10)
        #expect(reply["AccountMaxReadCapacityUnits"] != nil)
        let call = try #require(endpoint.calls.first)
        #expect(call.signatureMatches && call.headers["content-type"] == "application/x-amz-json-1.0")

        do {
            _ = try await client.json(service: "dynamodb", target: "DynamoDB_20120810", operation: "TransactWriteItems", [String: String](),
                                      region: "us-east-1", credentials: keys, changes: true, contentType: AWSJSONProtocol.contentType10)
            Issue.record("The request went through.")
        } catch let error as AWSServiceError {
            #expect(error.code == "TransactionCanceledException")
            #expect(String(decoding: error.body ?? Data(), as: UTF8.self).contains("CancellationReasons"))
        }

        var unchanged = AWSHTTPClient()
        unchanged.endpoint = endpoint.url
        _ = try? await unchanged.json(service: "dynamodb", target: "DynamoDB_20120810", operation: "DescribeLimits", [String: String](),
                                      region: "us-east-1", credentials: keys)
        let last = try #require(endpoint.calls.last)
        #expect(!last.signatureMatches)
        #expect(last.headers["content-type"] == "application/x-amz-json-1.1")
        #expect(AWSServiceError(code: "X", message: "", status: 400).body == nil)
    }
}
