import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB metrics")
struct DynamoDBMetricTests {
    private let onDemand = #"{"TableName":"orders","TableArn":"arn:aws:dynamodb:us-east-1:123456789012:table/orders","TableStatus":"ACTIVE","#
        + #""BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"},"ProvisionedThroughput":{"ReadCapacityUnits":0,"WriteCapacityUnits":0},"#
        + #""GlobalSecondaryIndexes":[{"IndexName":"status-index","IndexStatus":"ACTIVE","ProvisionedThroughput":{"ReadCapacityUnits":0,"WriteCapacityUnits":0}}]}"#
    private let provisioned = #"{"TableName":"customers","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PROVISIONED"},"#
        + #""ProvisionedThroughput":{"ReadCapacityUnits":5,"WriteCapacityUnits":5},"#
        + #""GlobalSecondaryIndexes":[{"IndexName":"by-city","IndexStatus":"CREATING","Backfilling":true,"ProvisionedThroughput":{"ReadCapacityUnits":2,"WriteCapacityUnits":3}}]}"#

    private func metric(_ name: String, _ dimensions: [(String, String)]) -> DynamoDBMetric {
        DynamoDBMetric(name, dimensions.map { DynamoDBMetricDimension($0.0, $0.1) })
    }

    @Test("GetMetricData goes to CloudWatch in JSON 1.0, signed for monitoring, with each query's metric, period and statistic, the times in seconds and the oldest points first: catches a query CloudWatch would refuse")
    func getMetricDataBody() async throws {
        try await AWSTestHooks.exclusive {
            let (client, exchange) = DynamoDBOpsTest.client { _ in .json(#"{"MetricDataResults":[]}"#) }
            let query = DynamoDBMetricQuery(id: "m_read_0", metric: metric("ConsumedReadCapacityUnits", [("TableName", "orders")]), period: 60, stat: "Sum",
                                            label: "Consumed")
            _ = try await client.send(DynamoDBGetMetricDataRequest(queries: [query], start: Date(timeIntervalSince1970: 1_796_598_000),
                                                                   end: Date(timeIntervalSince1970: 1_796_601_600)))
            let request = try #require(exchange.requests.first)
            #expect(request.url.host == "monitoring.us-east-1.amazonaws.com")
            #expect(request.target == "GraniteServiceVersion20100801.GetMetricData")
            #expect(request.headers["content-type"] == "application/x-amz-json-1.0")
            #expect(request.headers["authorization"]?.contains("/us-east-1/monitoring/aws4_request") == true)
            #expect(DynamoDBOpsTest.body(request) == DynamoDBUnitTest.object(#"""
                {"MetricDataQueries":[{"Id":"m_read_0","MetricStat":{"Metric":{"Namespace":"AWS/DynamoDB","MetricName":"ConsumedReadCapacityUnits",
                "Dimensions":[{"Name":"TableName","Value":"orders"}]},"Period":60,"Stat":"Sum"},"Label":"Consumed","ReturnData":true}],
                "StartTime":1796598000,"EndTime":1796601600,"ScanBy":"TimestampAscending"}
                """#))
        }
    }

    @Test("Every page of GetMetricData is read and each query's points merged in time order; more than 500 queries go in several requests: catches points of a later page lost")
    func pagesAndBatches() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { request in
            let body = DynamoDBOpsTest.body(request)
            let count = (body["MetricDataQueries"] as? [Any])?.count ?? 0
            if body["NextToken"] == nil, count == 500 {
                return .json(#"{"MetricDataResults":[{"Id":"q0","Label":"a","Timestamps":[1796601540],"Values":[4],"StatusCode":"PartialData"}],"NextToken":"two"}"#)
            }
            if body["NextToken"] as? String == "two" {
                return .json(#"{"MetricDataResults":[{"Id":"q0","Label":"a","Timestamps":[1796601480],"Values":[2],"StatusCode":"Complete"}]}"#)
            }
            return .json(#"{"MetricDataResults":[{"Id":"q500","Label":"b","Timestamps":[],"Values":[],"StatusCode":"Forbidden","Messages":[{"Code":"Forbidden","Value":"not allowed"}]}]}"#)
        }
        let queries = (0..<501).map { DynamoDBMetricQuery(id: "q\($0)", metric: metric("ReadThrottleEvents", [("TableName", "t\($0)")]), period: 60, stat: "Sum") }
        let results = try await DynamoDBCloudWatch.metricData(queries, from: Date(timeIntervalSince1970: 1_796_598_000), to: Date(timeIntervalSince1970: 1_796_601_600),
                                                              client: client)
        #expect(exchange.operations == ["GetMetricData", "GetMetricData", "GetMetricData"])
        #expect(results["q0"]?.points.map(\.value) == [2, 4])
        #expect(results["q0"]?.problem == nil)
        #expect(results["q500"]?.isForbidden == true)
        #expect(results["q500"]?.problem?.contains("cloudwatch:GetMetricData") == true)
    }

    @Test("ListMetrics asks for DynamoDB's namespace and the table's dimension, every page: catches metrics of a second page missed")
    func listMetricsPages() async throws {
        let (client, exchange) = DynamoDBOpsTest.client { request in
            if DynamoDBOpsTest.body(request)["NextToken"] == nil {
                return .json(#"{"Metrics":[{"Namespace":"AWS/DynamoDB","MetricName":"SuccessfulRequestLatency","Dimensions":[{"Name":"TableName","Value":"orders"},{"Name":"Operation","Value":"Query"}]}],"NextToken":"n"}"#)
            }
            return .json(#"{"Metrics":[{"Namespace":"AWS/DynamoDB","MetricName":"ReturnedItemCount","Dimensions":[{"Name":"Operation","Value":"Scan"},{"Name":"TableName","Value":"orders"}]}]}"#)
        }
        let metrics = try await DynamoDBCloudWatch.listMetrics(dimensions: [DynamoDBMetricDimensionFilter("TableName", "orders")], client: client)
        try #require(metrics.map(\.name) == ["SuccessfulRequestLatency", "ReturnedItemCount"])
        #expect(metrics[1].dimension("Operation") == "Scan")
        #expect(DynamoDBOpsTest.body(exchange.requests[0]) == DynamoDBUnitTest.object(#"{"Namespace":"AWS/DynamoDB","Dimensions":[{"Name":"TableName","Value":"orders"}]}"#))
        #expect(exchange.requests[0].target == "GraniteServiceVersion20100801.ListMetrics")
    }

    @Test("An on-demand table's charts: capacity without a provisioned line, the throttles, conditions, and a chart per listed operation with its latency statistic; replication only for its replicas' regions: catches a provisioned line drawn for an on-demand table")
    func onDemandCharts() throws {
        let table = try DynamoDBOpsTest.table(onDemand)
        let listed = [
            metric("SuccessfulRequestLatency", [("TableName", "orders"), ("Operation", "Scan")]),
            metric("SuccessfulRequestLatency", [("TableName", "orders"), ("Operation", "GetItem")]),
            metric("SuccessfulRequestLatency", [("TableName", "other"), ("Operation", "Query")]),
            metric("ConsumedWriteCapacityUnits", [("TableName", "orders"), ("Source", "GlobalTable")]),
            metric("ReplicationLatency", [("TableName", "orders"), ("ReceivingRegion", "eu-west-1")]),
            metric("ReadKeyRangeThroughputThrottleEvents", [("TableName", "orders")]),
        ]
        let charts = DynamoDBMetricCatalog.charts(for: .table("orders"), table: table, listed: listed, latencyStat: "p99")
        try #require(charts.map(\.id) == ["read", "write", "throttles", "causes", "latency", "conditions", "replication"])
        #expect(charts[0].series.map(\.label) == ["Consumed"])
        #expect(charts[1].series.map(\.label) == ["Consumed", "Replicated"])
        let latency = try #require(charts.first { $0.id == "latency" })
        #expect(latency.series.map(\.label) == ["GetItem", "Scan"])
        #expect(latency.series.allSatisfy { $0.stat == "p99" })
        #expect(charts.first { $0.id == "causes" }?.series.map(\.label) == ["Reads: a partition’s limit"])
        #expect(charts.first { $0.id == "replication" }?.series.map(\.label) == ["eu-west-1"])
    }

    @Test("A provisioned table's capacity charts have its provisioned line read in five-minute points; an index being built has its progress; an index's metrics carry its name")
    func provisionedAndIndexCharts() throws {
        let table = try DynamoDBOpsTest.table(provisioned)
        let tableCharts = DynamoDBMetricCatalog.charts(for: .table("customers"), table: table, listed: [])
        try #require(tableCharts.first?.series.map(\.label) == ["Consumed", "Provisioned"])
        #expect(tableCharts[0].series[1].period(in: .hour) == 300)
        #expect(tableCharts[0].series[0].period(in: .hour) == 60)
        let indexCharts = DynamoDBMetricCatalog.charts(for: .index(table: "customers", index: "by-city"), table: table, listed: [])
        try #require(indexCharts.map(\.id) == ["read", "write", "throttles", "build"])
        #expect(indexCharts[0].series[0].metric.dimension("GlobalSecondaryIndexName") == "by-city")
        #expect(indexCharts[0].series.map(\.label) == ["Consumed", "Provisioned"])
    }

    @Test("Lines are drawn per second for sums, with missing counts as zero, and break where a value is missing: catches a rate drawn as a total, or a line joined across a gap")
    func drawing() {
        let start = Date(timeIntervalSince1970: 1_796_598_000)
        let end = start.addingTimeInterval(300)
        let consumed = DynamoDBMetricSeries(label: "Consumed", metric: metric("ConsumedReadCapacityUnits", [("TableName", "t")]), stat: "Sum",
                                            perSecond: true, fillsGaps: true)
        let filled = DynamoDBMetricCatalog.line(consumed, points: [DynamoDBMetricPoint(time: start.addingTimeInterval(60), value: 120)], period: 60,
                                                start: start, end: end)
        #expect(filled.points.map(\.value) == [0, 2, 0, 0, 0])
        let latency = DynamoDBMetricSeries(label: "Query", metric: metric("SuccessfulRequestLatency", [("TableName", "t")]), stat: "Average")
        let broken = DynamoDBMetricCatalog.line(latency, points: [
            DynamoDBMetricPoint(time: start, value: 3), DynamoDBMetricPoint(time: start.addingTimeInterval(60), value: 4),
            DynamoDBMetricPoint(time: start.addingTimeInterval(240), value: 5),
        ], period: 60, start: start, end: end)
        #expect(broken.points.map(\.segment) == [0, 0, 1])
        #expect(broken.points.map(\.value) == [3, 4, 5])
    }

    @Test("A window's range ends on a whole period after now and spans the window")
    func windowRange() {
        let now = Date(timeIntervalSince1970: 1_796_601_630)
        let hour = DynamoDBMetricWindow.hour.range(endingAt: now)
        #expect(hour.end.timeIntervalSince1970 == 1_796_601_660)
        #expect(hour.end.timeIntervalSince(hour.start) == 3600)
        let week = DynamoDBMetricWindow.week.range(endingAt: now)
        #expect(week.end.timeIntervalSince1970.truncatingRemainder(dividingBy: 3600) == 0)
    }

    @Test("Reading a table's charts lists its metrics, then asks for every line's points in one request, and draws them by query ID")
    func readCharts() async throws {
        let table = try DynamoDBOpsTest.table(onDemand)
        let (client, exchange) = DynamoDBOpsTest.client { request in
            if request.operation == "ListMetrics" { return .json(#"{"Metrics":[]}"#) }
            let queries = DynamoDBOpsTest.body(request)["MetricDataQueries"] as? [[String: Any]] ?? []
            let results = queries.map { query -> String in
                let id = query["Id"] as? String ?? ""
                return #"{"Id":""# + id + #"","Label":"x","Timestamps":[1796601540],"Values":[60],"StatusCode":"Complete"}"#
            }
            return .json(#"{"MetricDataResults":["# + results.joined(separator: ",") + "]}")
        }
        let reading = try await DynamoDBMetrics.read(.table("orders"), table: table, window: .hour, now: Date(timeIntervalSince1970: 1_796_601_600), client: client)
        #expect(exchange.operations == ["ListMetrics", "GetMetricData"])
        let read = try #require(reading.drawings.first { $0.id == "read" })
        #expect(read.hasData)
        #expect(read.lines.first?.points.contains { $0.value == 1 } == true)
        #expect(reading.end.timeIntervalSince1970 == 1_796_601_600)
    }
}
