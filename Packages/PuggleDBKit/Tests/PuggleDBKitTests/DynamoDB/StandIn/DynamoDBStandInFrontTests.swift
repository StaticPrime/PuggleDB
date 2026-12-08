@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The local DynamoDB stand-in's front over a fake DynamoDB local: signatures checked the way AWS checks them, requests
/// passed on for the caller's account and region with DynamoDB local's ARNs written both ways, DynamoDB local's errors
/// in AWS's shape, operations nobody plays refused in the stand-in's words, and the headers and events every reply gets.
@Suite("DynamoDB stand-in front", .serialized, .timeLimit(.minutes(1)))
struct DynamoDBStandInFrontTests {
    typealias Support = DynamoDBStandInTestSupport

    static let localTable = """
        {"Table":{"TableName":"Music","TableArn":"arn:aws:dynamodb:ddblocal:000000000000:table/Music","TableStatus":"ACTIVE",\
        "LatestStreamArn":"arn:aws:dynamodb:ddblocal:000000000000:table/Music/stream/2026-12-07T22:00:00.010"}}
        """

    @Test("A request signed with the test keys reaches DynamoDB local signed for the account's partition (P<account>) in the region it was signed for, and the reply's ARNs name that region and account: catches one shared partition or ddblocal ARNs leaking out")
    func partitions() async throws {
        try await Support.withFront(answer: { _, _ in (200, Self.localTable) }) { standIn, local in
            let reply = try await Support.send(standIn.awsURL, "DescribeTable", ["TableName": "Music"], credentials: Support.keys)
            #expect(reply.status == 200)
            #expect(reply.json["Table"]?["TableArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music")
            #expect(reply.json["Table"]?["LatestStreamArn"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music/stream/2026-12-07T22:00:00.010")
            let other = try await Support.send(standIn.awsURL, "DescribeTable", ["TableName": "Music"], credentials: Support.extraKeys, region: "eu-west-1")
            #expect(other.json["Table"]?["TableArn"]?.string == "arn:aws:dynamodb:eu-west-1:210987654321:table/Music")
            let china = try await Support.send(standIn.awsURL, "DescribeTable", ["TableName": "Music"], credentials: Support.keys, region: "cn-north-1")
            #expect(china.json["Table"]?["TableArn"]?.string == "arn:aws-cn:dynamodb:cn-north-1:123456789012:table/Music")
            let seen = local.received.map { "\($0.accessKeyID) \($0.region) \($0.target)" }
            #expect(seen == ["P123456789012 us-east-1 DynamoDB_20120810.DescribeTable", "P210987654321 eu-west-1 DynamoDB_20120810.DescribeTable",
                             "P123456789012 cn-north-1 DynamoDB_20120810.DescribeTable"])
        }
    }

    @Test("ARNs of the caller's own region and account in a request reach DynamoDB local in its ddblocal form, item data is passed on byte for byte otherwise, and stream records name the request's region: catches ARNs DynamoDB local refuses and rewritten item values")
    func requestARNs() async throws {
        let record = #"{"Records":[{"awsRegion":"ddblocal","eventName":"INSERT","eventSourceARN":"arn:aws:dynamodb:ddblocal:000000000000:table/Music/stream/x"}]}"#
        try await Support.withFront(answer: { target, _ in target.hasSuffix("GetRecords") ? (200, record) : (200, "{}") }) { standIn, local in
            let item = #"{"TableName":"arn:aws:dynamodb:us-east-1:123456789012:table/Music","Item":{"pk":{"S":"a"},"n":{"N":"12345678901234567890123456789012345678"},"note":{"S":"see arn:aws:dynamodb:us-east-1:123456789012:table/Music"}}}"#
            let put = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: Data(item.utf8), credentials: Support.keys)
            #expect(put.status == 200)
            let sent = try #require(local.received.last)
            #expect(sent.text == #"{"ReturnConsumedCapacity":"INDEXES","# + item.dropFirst().replacingOccurrences(
                of: #""arn:aws:dynamodb:us-east-1:123456789012:table/Music""#, with: #""arn:aws:dynamodb:ddblocal:000000000000:table/Music""#))
            let iterator = "arn:aws:dynamodb:us-east-1:123456789012:table/Music/stream/x|001|abc"
            let records = try await Support.send(standIn.awsURL, "GetRecords", ["ShardIterator": .string(iterator)], credentials: Support.keys,
                                                 prefix: "DynamoDBStreams_20120810")
            #expect(local.received.last?.json["ShardIterator"]?.string == "arn:aws:dynamodb:ddblocal:000000000000:table/Music/stream/x|001|abc")
            #expect(records.json["Records"]?.array?.first?["awsRegion"]?.string == "us-east-1")
            #expect(records.json["Records"]?.array?.first?["eventSourceARN"]?.string == "arn:aws:dynamodb:us-east-1:123456789012:table/Music/stream/x")
        }
    }

    @Test("A table named by the ARN of another account is refused with AccessDeniedException, and one of another region as not found, before DynamoDB local sees either: catches the caller's own table of that name answering instead")
    func otherResources() async throws {
        try await Support.withFront { standIn, local in
            let otherAccount = try await Support.send(standIn.awsURL, "GetItem", ["TableName": "arn:aws:dynamodb:us-east-1:210987654321:table/Music",
                                                                                  "Key": ["pk": ["S": "a"]]], credentials: Support.keys)
            #expect(otherAccount.status == 400 && otherAccount.code == "AccessDeniedException")
            #expect(otherAccount.message == "User: arn:aws:iam::123456789012:user/puggledb-dynamodb-tester is not authorized to perform: dynamodb:GetItem "
                + "on resource: arn:aws:dynamodb:us-east-1:210987654321:table/Music because no resource-based policy allows the dynamodb:GetItem action")
            let otherRegion = try await Support.send(standIn.awsURL, "BatchGetItem",
                                                     ["RequestItems": ["arn:aws:dynamodb:us-west-2:123456789012:table/Music": ["Keys": [["pk": ["S": "a"]]]]]],
                                                     credentials: Support.keys)
            #expect(otherRegion.status == 400 && otherRegion.code == "ResourceNotFoundException")
            let transaction = try await Support.send(standIn.awsURL, "TransactGetItems",
                                                     ["TransactItems": [["Get": ["TableName": "arn:aws:dynamodb:eu-west-1:123456789012:table/Music",
                                                                                 "Key": ["pk": ["S": "a"]]]]]], credentials: Support.keys)
            #expect(transaction.code == "ResourceNotFoundException")
            #expect(local.received.isEmpty)
        }
    }

    @Test("DynamoDB local's errors keep their __type and status, their Message becomes AWS's message, and their other members stay: catches clients that only read one spelling")
    func localErrors() async throws {
        let canceled = #"{"__type":"com.amazonaws.dynamodb.v20120810#TransactionCanceledException","CancellationReasons":[{"Code":"ConditionalCheckFailed","Message":"The conditional request failed."},{"Code":"None"}],"Message":"Transaction cancelled, please refer cancellation reasons for specific reasons [ConditionalCheckFailed, None]"}"#
        let missing = #"{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","Message":"Cannot do operations on a non-existent table"}"#
        try await Support.withFront(answer: { target, _ in target.hasSuffix("TransactWriteItems") ? (400, canceled) : (400, missing) }) { standIn, _ in
            let get = try await Support.send(standIn.awsURL, "GetItem", ["TableName": "Nope", "Key": ["pk": ["S": "a"]]], credentials: Support.keys)
            #expect(get.status == 400 && get.type == "com.amazonaws.dynamodb.v20120810#ResourceNotFoundException")
            #expect(get.message == "Cannot do operations on a non-existent table" && get.json["Message"] == nil)
            let write = try await Support.send(standIn.awsURL, "TransactWriteItems", ["TransactItems": []], credentials: Support.keys)
            #expect(write.code == "TransactionCanceledException" && write.message?.hasPrefix("Transaction cancelled") == true)
            #expect(write.json["CancellationReasons"]?.array?.first?["Message"]?.string == "The conditional request failed.")
        }
    }

    @Test("Every reply carries a 52-character request ID, the decimal CRC-32 of its body and DynamoDB's content type, and DynamoDB local's Server header is gone: catches replies a client's checksum check refuses")
    func headers() async throws {
        try await Support.withFront(answer: { _, _ in (200, #"{"TableNames":["Music"]}"#) }) { standIn, _ in
            for reply in [try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys),
                          try await Support.send(standIn.awsURL, "TagResource", credentials: Support.keys),
                          try await Support.unsigned(standIn.awsURL, target: "DynamoDB_20120810.ListTables")] {
                let id = try #require(reply.headers["x-amzn-requestid"])
                #expect(id.count == 52 && id.allSatisfy { $0.isUppercase || $0.isNumber })
                #expect(reply.headers["x-amz-crc32"] == String(RedisDecompressChecksum.crc32(reply.body)))
                #expect(reply.headers["content-type"] == "application/x-amz-json-1.0")
                #expect(reply.headers["server"] == nil)
            }
            #expect(DynamoDBStandInRewrite.crc32(Data(#"{"TableNames":[]}"#.utf8)) == "1315925753")
        }
    }

    @Test("Operations nobody plays yet are refused with UnknownOperationException in the stand-in's words and a gap event, and never reach DynamoDB local; DescribeEndpoints answers the host the request was signed for: catches DynamoDB local's own refusals leaking out")
    func gapsAndEndpoints() async throws {
        try await Support.withFront { standIn, local in
            let vectors = try await Support.send(standIn.awsURL, "SearchVectors", ["TableName": "Music"], credentials: Support.keys)
            #expect(vectors.status == 400 && vectors.code == "UnknownOperationException"
                && vectors.message == "The local DynamoDB stand-in doesn't support vector search.")
            let bulk = try await Support.send(standIn.awsURL, "StartBulkPutItems", ["TableName": "Music"], credentials: Support.keys)
            #expect(bulk.message == "The local DynamoDB stand-in doesn't support bulk operations.")
            #expect(standIn.events.recorded.filter { $0.name == "gap" }.compactMap { $0.text("what") }
                == ["The local DynamoDB stand-in doesn't support vector search.", "The local DynamoDB stand-in doesn't support bulk operations."])
            let endpoints = try await Support.send(standIn.awsURL, "DescribeEndpoints", credentials: Support.keys,
                                                   signedHost: "dynamodb-fips.us-east-1.amazonaws.com")
            #expect(endpoints.json == ["Endpoints": [["Address": "dynamodb-fips.us-east-1.amazonaws.com", "CachePeriodInMinutes": 1440]]])
            #expect(local.received.isEmpty)
            let ssm = try await Support.send(standIn.awsURL, target: "AmazonSSM.GetParameter", body: Data("{}".utf8), credentials: Support.keys,
                                             service: "ssm", signedHost: "ssm.us-east-1.amazonaws.com")
            #expect(ssm.status == 400 && ssm.code == "UnknownOperationException" && ssm.message == "The local DynamoDB stand-in doesn't answer ssm.")
            #expect(ssm.headers["content-type"] == "application/x-amz-json-1.1")
        }
    }

    @Test("A request without a signature, with the wrong secret, an unknown key, a date past the window, or a session token no one issued is refused in AWS's shape with com.amazon.coral.service, and recorded: catches a front that takes any keys, as DynamoDB local does")
    func refusals() async throws {
        try await Support.withFront { standIn, local in
            let unsigned = try await Support.unsigned(standIn.awsURL, target: "DynamoDB_20120810.ListTables")
            #expect(unsigned.status == 400 && unsigned.type == "com.amazon.coral.service#MissingAuthenticationTokenException")
            #expect(unsigned.message == "Request must contain a valid (registered) AWS Access Key ID.")
            let wrongSecret = AWSCredentials(accessKeyID: Support.keys.accessKeyID, secretAccessKey: "not-the-secret")
            let mismatch = try await Support.send(standIn.awsURL, "ListTables", credentials: wrongSecret)
            #expect(mismatch.type == "com.amazon.coral.service#InvalidSignatureException" && mismatch.message?.hasPrefix("The request signature we calculated") == true)
            let unknown = try await Support.send(standIn.awsURL, "ListTables", credentials: AWSCredentials(accessKeyID: "AKIAPUGGLEDBUNKNOWN1", secretAccessKey: "x"))
            #expect(unknown.type == "com.amazon.coral.service#UnrecognizedClientException")
            let token = try await Support.send(standIn.awsURL, "ListTables",
                                               credentials: AWSCredentials(accessKeyID: "ASIAPUGGLEDBNOBODY01", secretAccessKey: "x", sessionToken: "IQoJ-nobody"))
            #expect(token.code == "UnrecognizedClientException" && token.message == "The security token included in the request is invalid.")
            let old = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, date: Date().addingTimeInterval(-16 * 60))
            #expect(old.code == "InvalidSignatureException" && old.message?.hasPrefix("Signature expired:") == true && old.message?.hasSuffix("- 15 min.)") == true)
            #expect(local.received.isEmpty)
            #expect(standIn.events.recorded.filter { $0.name == "refused" }.compactMap { $0.text("reason") }
                == ["MissingAuthenticationTokenException", "InvalidSignatureException", "UnrecognizedClientException", "UnrecognizedClientException",
                    "InvalidSignatureException"])
        }
    }

    @Test("The window follows --signature-window: a request 6 minutes old passes the default 15 and is refused under 5: catches a fixed window")
    func window() async throws {
        let old = Date().addingTimeInterval(-6 * 60)
        try await Support.withFront { standIn, _ in
            let accepted = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, date: old)
            #expect(accepted.status == 200)
        }
        try await Support.withFront({ $0.signatureWindowSeconds = 300 }) { standIn, _ in
            let refused = try await Support.send(standIn.awsURL, "ListTables", credentials: Support.keys, date: old)
            #expect(refused.code == "InvalidSignatureException" && refused.message?.hasSuffix("- 5 min.)") == true)
        }
    }

    @Test("Malformed JSON, a missing or unknown X-Amz-Target and a GET are answered with 400 in AWS's shape (DynamoDB local answers 500), and an unsigned GET / says the endpoint is healthy: catches a client retrying what can't succeed")
    func requestShape() async throws {
        try await Support.withFront { standIn, local in
            let malformed = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.PutItem", body: Data("{not json".utf8), credentials: Support.keys)
            #expect(malformed.status == 400 && malformed.code == "SerializationException")
            let noTarget = try await Support.send(standIn.awsURL, target: nil, body: Data("{}".utf8), credentials: Support.keys)
            #expect(noTarget.status == 400 && noTarget.code == "UnknownOperationException")
            let unknown = try await Support.send(standIn.awsURL, "Frobnicate", credentials: Support.keys, prefix: "Nonsense_20120810")
            #expect(unknown.status == 400 && unknown.message == "An unknown operation was requested.")
            let get = try await Support.send(standIn.awsURL, target: "DynamoDB_20120810.ListTables", body: Data(), credentials: Support.keys, method: "GET")
            #expect(get.status == 400 && get.code == "UnknownOperationException")
            let health = try await Support.unsigned(standIn.awsURL, target: nil, method: "GET")
            #expect(health.status == 200 && health.text == "healthy: dynamodb.us-east-1.amazonaws.com ")
            #expect(local.received.isEmpty)
        }
    }

    @Test("Each awsRequest event names the service, action, status, the host the signature was made for and what it is, the region, account and table: catches tests that can't tell which endpoint PuggleDB signed for")
    func events() async throws {
        try await Support.withFront { standIn, _ in
            _ = try await Support.send(standIn.awsURL, "GetItem", ["TableName": "Music", "Key": ["pk": ["S": "a"]]], credentials: Support.keys,
                                       signedHost: "123456789012.ddb.us-east-1.amazonaws.com")
            _ = try await Support.send(standIn.awsURL, "DescribeTable", ["TableName": "arn:aws:dynamodb:us-west-2:210987654321:table/Songs"],
                                       credentials: Support.extraKeys, region: "us-west-2", signedHost: "dynamodb-fips.us-west-2.amazonaws.com")
            let events = Support.requests(standIn)
            #expect(events.count == 2)
            #expect(events[0].text("action") == "GetItem" && events[0].number("status") == 200 && events[0].text("host") == "123456789012.ddb.us-east-1.amazonaws.com")
            #expect(events[0].text("hostKind") == "account" && events[0].text("account") == "123456789012" && events[0].text("table") == "Music")
            #expect(events[1].text("hostKind") == "fips" && events[1].text("region") == "us-west-2" && events[1].text("table") == "Songs")
            #expect(events[1].text("account") == "210987654321" && events[1].text("service") == "dynamodb")
            #expect(events[0].jsonLine.hasPrefix(#"{"account":"123456789012","action":"GetItem","event":"awsRequest""#))
        }
    }
}
