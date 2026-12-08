import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB Contributor Insights and Kinesis destinations")
struct DynamoDBInsightsKinesisTests {
    @Test("DescribeContributorInsights gives the status, mode and rules by kind, and why turning it on failed")
    func describeInsights() throws {
        let insights = try DynamoDBDescribeContributorInsightsRequest.response(from: Data(#"""
            {"TableName":"orders","ContributorInsightsStatus":"ENABLED","ContributorInsightsMode":"ACCESSED_AND_THROTTLED_KEYS",
            "ContributorInsightsRuleList":["DynamoDBContributorInsights-SKT-orders-1","DynamoDBContributorInsights-PKC-orders-1","Other-rule"],
            "LastUpdateDateTime":1796601600}
            """#.utf8))
        #expect(insights.isEnabled)
        #expect(insights.mode == .accessedAndThrottledKeys)
        #expect(insights.rules.map(\.kind) == [.accessedPartitionKeys, .throttledItems])
        #expect(insights.lastUpdated == Date(timeIntervalSince1970: 1_796_601_600))
        let failed = try DynamoDBDescribeContributorInsightsRequest.response(from: Data(#"""
            {"TableName":"orders","IndexName":"status-index","ContributorInsightsStatus":"FAILED","FailureException":{"ExceptionName":"LimitExceeded","ExceptionDescription":"Too many rules"}}
            """#.utf8))
        #expect(failed.failure == "LimitExceeded: Too many rules")
        #expect(failed.statusWords == "Failed")
        #expect(failed.indexName == "status-index")
    }

    @Test("Turning it on sends ENABLE with the mode; off sends DISABLE alone")
    func updateBodies() throws {
        let on = DynamoDBUpdateContributorInsightsRequest(tableName: "orders", indexName: "status-index", enable: true, mode: .throttledKeys)
        #expect(DynamoDBUnitTest.object(try on.body()) == DynamoDBUnitTest.object(
            #"{"TableName":"orders","IndexName":"status-index","ContributorInsightsAction":"ENABLE","ContributorInsightsMode":"THROTTLED_KEYS"}"#))
        let off = DynamoDBUpdateContributorInsightsRequest(tableName: "orders", enable: false, mode: .throttledKeys)
        #expect(DynamoDBUnitTest.object(try off.body()) == DynamoDBUnitTest.object(#"{"TableName":"orders","ContributorInsightsAction":"DISABLE"}"#))
    }

    @Test("Reading Contributor Insights asks for the table and each global index, leaving out an index DynamoDB doesn't find")
    func readEveryIndex() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { request in
            let index = DynamoDBOpsTest.body(request)["IndexName"] as? String
            if index == "gone" { return .error("ResourceNotFoundException", "Requested resource not found") }
            return .json(#"{"TableName":"orders","ContributorInsightsStatus":"DISABLED"}"#)
        }
        let all = try await DynamoDBContributorInsightsReading.read(table: "orders", indexes: ["status-index", "gone"], client: client)
        #expect(all.map(\.indexName) == [nil, "status-index"])
        #expect(exchange.operations == ["DescribeContributorInsights", "DescribeContributorInsights", "DescribeContributorInsights"])
    }

    @Test("GetInsightRuleReport goes to CloudWatch with the rule, times, period and how many contributors, and gives each key's total and points, most first")
    func ruleReport() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { _ in
            .json(#"""
                {"KeyLabels":["PartitionKey"],"AggregationStatistic":"Sum","AggregateValue":30,"ApproximateUniqueCount":2,
                "Contributors":[{"Keys":["c-101"],"ApproximateAggregateValue":10,"Datapoints":[{"Timestamp":1796601540,"ApproximateValue":10}]},
                {"Keys":["c-100"],"ApproximateAggregateValue":20,"Datapoints":[]}],
                "MetricDatapoints":[{"Timestamp":1796601540,"Sum":30}]}
                """#)
        }
        let rule = try #require(DynamoDBContributorInsightsRule(name: "DynamoDBContributorInsights-PKC-orders-1"))
        let answer = try await DynamoDBContributorInsightsReading.reports([rule], window: .hour, top: 5, now: Date(timeIntervalSince1970: 1_796_601_600),
                                                                          client: client)
        let report = try #require(answer.reports[rule.name])
        #expect(report.contributors.map(\.keys) == [["c-100"], ["c-101"]])
        #expect(report.keyLabels == ["PartitionKey"])
        #expect(report.points.map(\.value) == [30])
        let request = try #require(exchange.requests.first)
        #expect(request.target == "GraniteServiceVersion20100801.GetInsightRuleReport")
        #expect(DynamoDBOpsTest.body(request) == DynamoDBUnitTest.object(#"""
            {"RuleName":"DynamoDBContributorInsights-PKC-orders-1","StartTime":1796598000,"EndTime":1796601600,"Period":60,
            "MaxContributorCount":5,"OrderBy":"Sum"}
            """#))
    }

    @Test("A table's Kinesis destinations are read with their status and precision; turning one on sends the stream and precision")
    func kinesisDestinations() throws {
        let destinations = try DynamoDBDescribeKinesisDestinationsRequest.response(from: Data(#"""
            {"TableName":"orders","KinesisDataStreamDestinations":[{"StreamArn":"arn:aws:kinesis:us-east-1:123456789012:stream/orders-changes",
            "DestinationStatus":"ACTIVE","ApproximateCreationDateTimePrecision":"MICROSECOND"},
            {"StreamArn":"arn:aws:kinesis:us-east-1:123456789012:stream/old","DestinationStatus":"DISABLED","DestinationStatusDescription":"Turned off"}]}
            """#.utf8))
        try #require(destinations.map(\.streamName) == ["orders-changes", "old"])
        #expect(destinations[0].precision == .microsecond)
        #expect(destinations[0].isOn)
        #expect(!destinations[1].isOn)
        let enable = DynamoDBEnableKinesisDestinationRequest(tableName: "orders", streamARN: "arn:s", precision: .millisecond)
        #expect(DynamoDBUnitTest.object(try enable.body()) == DynamoDBUnitTest.object(
            #"{"TableName":"orders","StreamArn":"arn:s","EnableKinesisStreamingConfiguration":{"ApproximateCreationDateTimePrecision":"MILLISECOND"}}"#))
        let update = DynamoDBUpdateKinesisDestinationRequest(tableName: "orders", streamARN: "arn:s", precision: .microsecond)
        #expect(DynamoDBUnitTest.object(try update.body()) == DynamoDBUnitTest.object(
            #"{"TableName":"orders","StreamArn":"arn:s","UpdateKinesisStreamingConfiguration":{"ApproximateCreationDateTimePrecision":"MICROSECOND"}}"#))
    }

    @Test("Kinesis's data streams are listed in JSON 1.1 at Kinesis's host, every page while it has more, by name")
    func kinesisStreams() async throws {
        try await AWSTestHooks.exclusive {
            let (client, exchange) = DynamoDBOpsTest.client { request in
                if DynamoDBOpsTest.body(request)["NextToken"] == nil {
                    return .json(#"{"StreamNames":["b"],"HasMoreStreams":true,"NextToken":"t","StreamSummaries":[{"StreamName":"b","StreamARN":"arn:b","StreamStatus":"ACTIVE","StreamModeDetails":{"StreamMode":"ON_DEMAND"}}]}"#)
                }
                return .json(#"{"StreamNames":["a"],"HasMoreStreams":false,"StreamSummaries":[{"StreamName":"a","StreamARN":"arn:a","StreamStatus":"CREATING"}]}"#)
            }
            let streams = try await DynamoDBKinesisDestinations.streams(client: client)
            #expect(streams.map(\.name) == ["a", "b"])
            #expect(streams.last?.modeWords == "On-demand")
            let request = try #require(exchange.requests.first)
            #expect(request.url.host == "kinesis.us-east-1.amazonaws.com")
            #expect(request.target == "Kinesis_20131202.ListStreams")
            #expect(request.headers["content-type"] == "application/x-amz-json-1.1")
            #expect(exchange.operations == ["ListStreams", "ListStreams"])
        }
    }

    @Test("DynamoDB local has no Contributor Insights or Kinesis destinations, and says so")
    func localRefusals() {
        #expect(DynamoDBContributorInsightsReading.connectionRefusal(DynamoDBUnitTest.localProfile()) != nil)
        #expect(DynamoDBKinesisDestinations.connectionRefusal(DynamoDBUnitTest.localProfile()) != nil)
        #expect(DynamoDBContributorInsightsReading.connectionRefusal(DynamoDBOpsTest.awsProfile()) == nil)
    }
}
