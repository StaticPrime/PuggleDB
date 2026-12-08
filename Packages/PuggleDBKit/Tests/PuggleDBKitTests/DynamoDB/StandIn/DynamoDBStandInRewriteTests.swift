@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

/// The stand-in's byte-level ARN rewrites both ways, the ARNs it finds in a request, its JSON writer, and the summary
/// and environment file a live run reads.
@Suite("DynamoDB stand-in rewrites and summary")
struct DynamoDBStandInRewriteTests {
    @Test("Replies get the caller's partition, region and account in every ARN and stream record, and requests give DynamoDB local its own form back, leaving everything else byte for byte: catches item data rewritten or decoded")
    func arns() {
        let reply = Data(#"{"TableArn":"arn:aws:dynamodb:ddblocal:000000000000:table/T","awsRegion":"ddblocal","Item":{"n":{"N":"1.10"}}}"#.utf8)
        #expect(String(decoding: DynamoDBStandInRewrite.toCaller(reply, region: "us-gov-west-1", account: "123456789012"), as: UTF8.self)
            == #"{"TableArn":"arn:aws-us-gov:dynamodb:us-gov-west-1:123456789012:table/T","awsRegion":"us-gov-west-1","Item":{"n":{"N":"1.10"}}}"#)
        let request = Data(#"{"TableName":"arn:aws:dynamodb:us-east-1:123456789012:table/T","x":{"S":"arn:aws:dynamodb:us-east-1:999999999999:table/T"}}"#.utf8)
        #expect(String(decoding: DynamoDBStandInRewrite.toLocal(request, region: "us-east-1", account: "123456789012"), as: UTF8.self)
            == #"{"TableName":"arn:aws:dynamodb:ddblocal:000000000000:table/T","x":{"S":"arn:aws:dynamodb:us-east-1:999999999999:table/T"}}"#)
        let plain = Data(#"{"TableName":"T"}"#.utf8)
        #expect(DynamoDBStandInRewrite.toLocal(plain, region: "us-east-1", account: "123456789012") == plain)
    }

    @Test("The ARNs a request names its tables and streams by are found in every member DynamoDB takes them in: catches another account's table reached through a batch or a transaction")
    func namedARNs() throws {
        let body: DynamoDBStandInJSON = [
            "TableName": "Plain",
            "RequestItems": ["arn:aws:dynamodb:us-east-1:111111111111:table/A": [:]],
            "TransactItems": [["Put": ["TableName": "arn:aws:dynamodb:us-east-1:222222222222:table/B"]]],
            "ShardIterator": "arn:aws:dynamodb:us-east-1:333333333333:table/C/stream/2026|001|xyz",
            "ResourceArn": "arn:aws:dynamodb:eu-west-1:444444444444:table/D/index/ByE",
        ]
        let arns = DynamoDBStandInRewrite.namedARNs(in: body)
        #expect(Set(arns.map(\.account)) == ["111111111111", "222222222222", "333333333333", "444444444444"])
        #expect(Set(arns.compactMap(\.table)) == ["A", "B", "C", "D"])
        let arn = try #require(DynamoDBStandInRewrite.ARN("arn:aws-cn:dynamodb:cn-north-1:123456789012:table/Music/stream/2026-12-07T22:00:00.010"))
        #expect(arn.partition == "aws-cn" && arn.region == "cn-north-1" && arn.table == "Music" && arn.text.hasSuffix(":table/Music/stream/2026-12-07T22:00:00.010"))
        #expect(DynamoDBStandInRewrite.ARN("Music") == nil && DynamoDBStandInRewrite.ARN("arn:aws:s3:::bucket/key") == nil)
        #expect(DynamoDBStandInRewrite.table(in: ["TableName": "arn:aws:dynamodb:us-east-1:123456789012:table/Music"]) == "Music")
    }

    @Test("The JSON writer escapes what JSON needs, keeps numbers as their text and sorts members: catches numbers passed through a Double")
    func json() {
        let value: DynamoDBStandInJSON = ["b": .number("12345678901234567890123456789012345678"), "a": "line\n\"quoted\" \u{01}", "c": [true, nil]]
        #expect(value.text == #"{"a":"line\n\"quoted\" \u0001","b":12345678901234567890123456789012345678,"c":[true,null]}"#)
        #expect(DynamoDBStandInJSON(data: Data(#"{"Limit":25,"ok":true,"s":"x"}"#.utf8)) == ["Limit": 25, "ok": true, "s": "x"])
    }

    @Test("The summary lists the test accounts and keys and leaves out what doesn't run, and the environment file has a line for every variable, the DAX endpoint empty: catches a live run exporting stale or missing values")
    func summary() throws {
        let configuration = DynamoDBStandInConfiguration(localURL: "http://127.0.0.1:16001")
        let summary = DynamoDBStandInSummary(configuration: configuration, awsURL: "http://127.0.0.1:52000", localURL: configuration.localURL)
        let decoded = try JSONDecoder().decode(DynamoDBStandInSummary.self, from: Data(summary.jsonLine.utf8))
        #expect(decoded == summary && !summary.jsonLine.contains("\n"))
        let environment = summary.environment
        #expect(environment["PUGGLEDB_LIVE_DYNAMODB_AWS"] == "http://127.0.0.1:52000")
        #expect(environment["PUGGLEDB_LIVE_DYNAMODB_ACCESS_KEY_ID"] == "AKIAPUGGLEDBDDTEST01" && environment["PUGGLEDB_LIVE_DYNAMODB_ACCOUNT"] == "123456789012")
        #expect(environment["PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCESS_KEY_ID"] == "AKIAPUGGLEDBDDXACC01")
        #expect(environment["PUGGLEDB_LIVE_DYNAMODB_REPLICA_REGIONS"] == "us-west-2,eu-west-1")
        #expect(environment["PUGGLEDB_LIVE_DYNAMODB_DAX"] == "" && environment["PUGGLEDB_LIVE_DYNAMODB_TLS"] == nil)
        let lines = summary.environmentFile.split(separator: "\n")
        #expect(lines.count == environment.count && lines.allSatisfy { $0.hasPrefix("PUGGLEDB_LIVE_DYNAMODB_") && $0.contains("=") })
    }
}
