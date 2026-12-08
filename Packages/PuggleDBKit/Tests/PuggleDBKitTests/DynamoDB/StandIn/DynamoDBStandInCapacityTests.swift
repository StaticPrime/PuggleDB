import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
@testable import PuggleDBKit
import Testing

@Suite("DynamoDB stand-in metrics and auto scaling")
struct DynamoDBStandInCapacityTests {
    typealias Support = DynamoDBStandInProtectionTestSupport

    // MARK: Helpers

    /// Sends a CloudWatch action over AWS JSON 1.0.
    static func cloudWatch(_ standIn: DynamoDBStandIn, _ action: String, _ body: DynamoDBStandInJSON) async throws -> DynamoDBStandInTestSupport.Reply {
        try await DynamoDBStandInTestSupport.send(standIn.awsURL, target: "GraniteServiceVersion20100801." + action, body: body.data,
                                                  credentials: DynamoDBStandInTestSupport.keys, service: "monitoring",
                                                  signedHost: "monitoring.us-east-1.amazonaws.com")
    }

    /// Sends a CloudWatch action over the Query protocol.
    static func cloudWatchQuery(_ standIn: DynamoDBStandIn, _ form: String) async throws -> DynamoDBStandInTestSupport.Reply {
        try await DynamoDBStandInTestSupport.send(standIn.awsURL, target: nil, body: Data(form.utf8), credentials: DynamoDBStandInTestSupport.keys,
                                                  service: "monitoring", signedHost: "monitoring.us-east-1.amazonaws.com")
    }

    /// Sends an Application Auto Scaling action.
    static func autoScaling(_ standIn: DynamoDBStandIn, _ action: String, _ body: DynamoDBStandInJSON, region: String = "us-east-1") async throws
        -> DynamoDBStandInTestSupport.Reply {
        try await DynamoDBStandInTestSupport.send(standIn.awsURL, target: "AnyScaleFrontendService." + action, body: body.data,
                                                  credentials: DynamoDBStandInTestSupport.keys, region: region, service: "application-autoscaling",
                                                  signedHost: "application-autoscaling.\(region).amazonaws.com")
    }

    /// Posts a control command with the run's token.
    static func control(_ standIn: DynamoDBStandIn, _ command: String, _ body: DynamoDBStandInJSON = [:]) async throws -> DynamoDBStandInTestSupport.Reply {
        let summary = standIn.summary
        let base = try #require(summary.controlURL)
        var request = URLRequest(url: try #require(URL(string: base + "/" + command)))
        request.httpMethod = "POST"
        request.setValue(summary.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
        request.httpBody = body.data
        return try await DynamoDBStandInTestSupport.transfer(request)
    }

    /// One MetricStat query of Music's `name`, with `dimensions` added to TableName.
    static func query(_ id: String, _ name: String, stat: String, period: Int = 60, extra: [(String, String)] = []) -> DynamoDBStandInJSON {
        let dimensions: [DynamoDBStandInJSON] = [["Name": "TableName", "Value": "Music"]] + extra.map { ["Name": .string($0.0), "Value": .string($0.1)] }
        return ["Id": .string(id), "MetricStat": ["Metric": ["Namespace": "AWS/DynamoDB", "MetricName": .string(name), "Dimensions": .array(dimensions)],
                                                  "Period": .number(String(period)), "Stat": .string(stat)]]
    }

    /// The values of each result of a GetMetricData reply, by Id.
    static func values(_ reply: DynamoDBStandInTestSupport.Reply) -> [String: [Double]] {
        var values: [String: [Double]] = [:]
        for result in reply.json["MetricDataResults"]?.array ?? [] {
            values[result["Id"]?.string ?? ""] = (result["Values"]?.array ?? []).compactMap(\.double)
        }
        return values
    }

    // MARK: Metrics and CloudWatch

    @Test("Answered requests record consumed capacity by table and global secondary index, latency, returned items, conditional check failures and user errors, and GetMetricData over JSON gives each statistic by period, provisioned capacity from the table's description, and InternalError for metric math: catches charts that stay empty against the stand-in")
    func metrics() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 3, billing: "PROVISIONED")
            for index in 0..<2 {
                let got = try await Support.send(standIn, "GetItem", ["TableName": "Music",
                                                                      "Key": ["Artist": ["S": "Artist 0"], "SongTitle": .object(["S": .string("Song \(index)")])]])
                #expect(got.status == 200 && got.json["ConsumedCapacity"] == nil)
            }
            let scanned = try await Support.send(standIn, "Scan", ["TableName": "Music"])
            #expect(scanned.json["Count"]?.int == 2)
            let refused = try await Support.send(standIn, "PutItem", ["TableName": "Music", "ConditionExpression": "attribute_not_exists(Artist)",
                                                                      "Item": ["Artist": ["S": "Artist 0"], "SongTitle": ["S": "Song 0"]]])
            #expect(refused.code == "ConditionalCheckFailedException")
            _ = try await Support.send(standIn, "DescribeTable", ["TableName": "Nowhere"])
            let start = clock.now.addingTimeInterval(-600)
            let end = clock.now.addingTimeInterval(60)
            let errors: DynamoDBStandInJSON = ["Id": "errors", "MetricStat": ["Metric": ["Namespace": "AWS/DynamoDB", "MetricName": "UserErrors"],
                                                                              "Period": 60, "Stat": "Sum"]]
            let queries: [DynamoDBStandInJSON] = [
                Self.query("writes", "ConsumedWriteCapacityUnits", stat: "Sum"),
                Self.query("indexwrites", "ConsumedWriteCapacityUnits", stat: "Sum", extra: [("GlobalSecondaryIndexName", "GenreIndex")]),
                Self.query("reads", "ConsumedReadCapacityUnits", stat: "Sum"),
                Self.query("puts", "SuccessfulRequestLatency", stat: "SampleCount", extra: [("Operation", "PutItem")]),
                Self.query("median", "SuccessfulRequestLatency", stat: "p50", extra: [("Operation", "GetItem")]),
                Self.query("returned", "ReturnedItemCount", stat: "Sum", extra: [("Operation", "Scan")]),
                Self.query("conditions", "ConditionalCheckFailedRequests", stat: "Sum"),
                errors,
                Self.query("provisioned", "ProvisionedReadCapacityUnits", stat: "Average", period: 300),
                Self.query("hidden", "ConsumedReadCapacityUnits", stat: "Maximum").adding(["ReturnData": false]),
                ["Id": "math", "Expression": "writes * 2"],
            ]
            let reply = try await Self.cloudWatch(standIn, "GetMetricData", [
                "StartTime": DynamoDBStandInProtection.epoch(start), "EndTime": DynamoDBStandInProtection.epoch(end), "MetricDataQueries": .array(queries),
            ])
            #expect(reply.status == 200, "\(reply.text)")
            #expect(reply.headers["content-type"] == "application/x-amz-json-1.0")
            let values = Self.values(reply)
            #expect(values["writes"] == [3] && values["indexwrites"] == [3] && values["reads"] == [1.5])
            #expect(values["puts"] == [3] && values["returned"] == [2] && values["conditions"] == [1] && values["errors"] == [1])
            #expect(values["median"]?.count == 1 && (values["median"]?.first ?? -1) >= 0)
            #expect(values["hidden"] == nil)
            let provisioned = values["provisioned"] ?? []
            #expect(!provisioned.isEmpty && provisioned.allSatisfy { $0 == 5 })
            let results = reply.json["MetricDataResults"]?.array ?? []
            let times = (results.first { $0["Id"] == "provisioned" }?["Timestamps"]?.array ?? []).compactMap(\.double)
            #expect(times == times.sorted(by: >) && times.allSatisfy { Int($0) % 300 == 0 })
            let math = results.first { $0["Id"] == "math" }
            #expect(math?["StatusCode"] == "InternalError" && math?["Values"] == [])
            #expect(math?["Messages"]?.array?.first?["Value"]?.string == "The local DynamoDB stand-in doesn't support CloudWatch metric math.")
            #expect(results.first { $0["Id"] == "writes" }?["StatusCode"] == "Complete")
            let minute = Double(Int(clock.now.timeIntervalSince1970) / 60 * 60)
            #expect(results.first { $0["Id"] == "writes" }?["Timestamps"] == [.number(String(Int(minute)))])
        }
    }

    @Test("ListMetrics lists the metrics recorded and the provisioned capacity of provisioned tables and their indexes, filtered by name and dimensions; the Query protocol answers GetMetricData in XML with ISO 8601 times; refusals name CloudWatch's codes in each protocol: catches a metrics browser that can't find a table's metrics")
    func listAndProtocols() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, _ in
            try await Support.makeMusic(standIn, count: 2, billing: "PROVISIONED")
            let listed = try await Self.cloudWatch(standIn, "ListMetrics", ["Namespace": "AWS/DynamoDB", "Dimensions": [["Name": "TableName", "Value": "Music"]]])
            #expect(listed.status == 200, "\(listed.text)")
            let names = (listed.json["Metrics"]?.array ?? []).map { metric in
                let dimensions = (metric["Dimensions"]?.array ?? []).compactMap { $0["Name"]?.string }
                return (metric["MetricName"]?.string ?? "") + (dimensions.contains("GlobalSecondaryIndexName") ? "/index" : "")
            }
            #expect(Set(names).isSuperset(of: ["ConsumedWriteCapacityUnits", "ConsumedWriteCapacityUnits/index", "ProvisionedReadCapacityUnits",
                                               "ProvisionedReadCapacityUnits/index", "ProvisionedWriteCapacityUnits", "SuccessfulRequestLatency"]))
            let byName = try await Self.cloudWatch(standIn, "ListMetrics", ["MetricName": "ConsumedWriteCapacityUnits",
                                                                            "Dimensions": [["Name": "GlobalSecondaryIndexName"]]])
            #expect(byName.json["Metrics"] == [["Namespace": "AWS/DynamoDB", "MetricName": "ConsumedWriteCapacityUnits",
                                                "Dimensions": [["Name": "GlobalSecondaryIndexName", "Value": "GenreIndex"], ["Name": "TableName", "Value": "Music"]]]])
            let other = try await Self.cloudWatch(standIn, "ListMetrics", ["Namespace": "AWS/EC2"])
            #expect(other.json["Metrics"] == [])

            let start = clock.now.addingTimeInterval(-300).formatted(Date.ISO8601FormatStyle())
            let end = clock.now.addingTimeInterval(60).formatted(Date.ISO8601FormatStyle())
            let form = "Action=GetMetricData&Version=2010-08-01&StartTime=\(start)&EndTime=\(end)&ScanBy=TimestampAscending"
                + "&MetricDataQueries.member.1.Id=w&MetricDataQueries.member.1.MetricStat.Metric.Namespace=AWS%2FDynamoDB"
                + "&MetricDataQueries.member.1.MetricStat.Metric.MetricName=ConsumedWriteCapacityUnits"
                + "&MetricDataQueries.member.1.MetricStat.Metric.Dimensions.member.1.Name=TableName"
                + "&MetricDataQueries.member.1.MetricStat.Metric.Dimensions.member.1.Value=Music"
                + "&MetricDataQueries.member.1.MetricStat.Period=60&MetricDataQueries.member.1.MetricStat.Stat=Sum"
            let xml = try await Self.cloudWatchQuery(standIn, form.replacingOccurrences(of: ":", with: "%3A"))
            #expect(xml.status == 200 && xml.headers["content-type"] == "text/xml", "\(xml.text)")
            let minute = Date(timeIntervalSince1970: Double(Int(clock.now.timeIntervalSince1970) / 60 * 60)).formatted(Date.ISO8601FormatStyle())
            #expect(xml.text.hasPrefix(#"<GetMetricDataResponse xmlns="http://monitoring.amazonaws.com/doc/2010-08-01/"><GetMetricDataResult>"#))
            #expect(xml.text.contains("<member><Id>w</Id><Label>ConsumedWriteCapacityUnits</Label><StatusCode>Complete</StatusCode>"
                + "<Timestamps><member>\(minute)</member></Timestamps><Values><member>2</member></Values></member>"))
            #expect(xml.text.contains("<ResponseMetadata><RequestId>"))

            let missing = try await Self.cloudWatch(standIn, "GetMetricData", ["MetricDataQueries": [Self.query("w", "UserErrors", stat: "Sum")]])
            #expect(missing.status == 400 && missing.type == "com.amazonaws.cloudwatch#MissingRequiredParameterException")
            #expect(missing.message == "The parameter StartTime is required." && missing.headers["x-amzn-query-error"] == "MissingParameter;Sender")
            let badPeriod = try await Self.cloudWatchQuery(standIn, form.replacingOccurrences(of: ":", with: "%3A")
                .replacingOccurrences(of: "Period=60", with: "Period=90"))
            #expect(badPeriod.status == 400 && badPeriod.text.contains("<Code>InvalidParameterValue</Code>"))
            let repeated = try await Self.cloudWatch(standIn, "GetMetricData", [
                "StartTime": 1, "EndTime": 2, "MetricDataQueries": [Self.query("w", "UserErrors", stat: "Sum"), Self.query("w", "UserErrors", stat: "Sum")]])
            #expect(repeated.code == "InvalidParameterValueException" && repeated.message == "The values for parameter id in MetricDataQueries are not unique.")
            let unknown = try await Self.cloudWatch(standIn, "PutMetricAlarm", [:])
            #expect(unknown.status == 400 && unknown.message == "The local DynamoDB stand-in doesn't support CloudWatch's PutMetricAlarm.")
        }
    }

    // MARK: Application Auto Scaling

    @Test("Application Auto Scaling registers targets for tables and indexes, takes target tracking policies with four alarms, and the autoscale control scales out on recorded traffic, in after it stops, or to a capacity asked for, through UpdateTable, recording each activity; refusals use ValidationException and ObjectNotFoundException: catches a capacity editor that can't see or change auto scaling")
    func autoScaling() async throws {
        let clock = Support.TestClock()
        try await Support.withStandIn(clock: clock) { standIn, local in
            try await Support.makeMusic(standIn, count: 0, billing: "PROVISIONED")
            let write: DynamoDBStandInJSON = ["ServiceNamespace": "dynamodb", "ResourceId": "table/Music", "ScalableDimension": "dynamodb:table:WriteCapacityUnits"]
            let read = write.adding(["ScalableDimension": "dynamodb:table:ReadCapacityUnits"])
            let early = try await Self.autoScaling(standIn, "PutScalingPolicy", write.adding([
                "PolicyName": "w", "PolicyType": "TargetTrackingScaling",
                "TargetTrackingScalingPolicyConfiguration": ["TargetValue": 50, "PredefinedMetricSpecification": ["PredefinedMetricType": "DynamoDBWriteCapacityUtilization"]],
            ]))
            #expect(early.code == "ObjectNotFoundException" && early.message
                == "No scalable target registered for service namespace: dynamodb, resource ID: table/Music, scalable dimension: dynamodb:table:WriteCapacityUnits")
            let noLimits = try await Self.autoScaling(standIn, "RegisterScalableTarget", write)
            #expect(noLimits.code == "ValidationException")
            let noTable = try await Self.autoScaling(standIn, "RegisterScalableTarget", write.adding(["ResourceId": "table/Nowhere", "MinCapacity": 1, "MaxCapacity": 5]))
            #expect(noTable.code == "ValidationException" && noTable.message == "The table Nowhere doesn't exist.")
            let mismatched = try await Self.autoScaling(standIn, "RegisterScalableTarget",
                                                        write.adding(["ScalableDimension": "dynamodb:index:ReadCapacityUnits", "MinCapacity": 1, "MaxCapacity": 5]))
            #expect(mismatched.code == "ValidationException")
            let noNamespace = try await Self.autoScaling(standIn, "DescribeScalableTargets", [:])
            #expect(noNamespace.message == "1 validation error detected: Value null at 'serviceNamespace' failed to satisfy constraint: Member must not be null")

            let registered = try await Self.autoScaling(standIn, "RegisterScalableTarget", write.adding(["MinCapacity": 1, "MaxCapacity": 20]))
            #expect(registered.status == 200 && registered.headers["content-type"] == "application/x-amz-json-1.1", "\(registered.text)")
            let arn = registered.json["ScalableTargetARN"]?.string ?? ""
            #expect(arn.wholeMatch(of: /arn:aws:application-autoscaling:us-east-1:123456789012:scalable-target\/[0-9a-f]{36}/) != nil, "\(arn)")
            _ = try await Self.autoScaling(standIn, "RegisterScalableTarget", read.adding(["MinCapacity": 2, "MaxCapacity": 10]))
            let again = try await Self.autoScaling(standIn, "RegisterScalableTarget", write.adding(["MaxCapacity": 30]))
            #expect(again.json["ScalableTargetARN"]?.string == arn)
            let targets = try await Self.autoScaling(standIn, "DescribeScalableTargets", ["ServiceNamespace": "dynamodb", "ResourceIds": ["table/Music"]])
            let described = targets.json["ScalableTargets"]?.array ?? []
            #expect(described.count == 2 && described.last?["MinCapacity"] == 1 && described.last?["MaxCapacity"] == 30)
            #expect(described.last?["RoleARN"]?.string?.hasSuffix(
                ":role/aws-service-role/dynamodb.application-autoscaling.amazonaws.com/AWSServiceRoleForApplicationAutoScaling_DynamoDBTable") == true)

            let policy = try await Self.autoScaling(standIn, "PutScalingPolicy", write.adding([
                "PolicyName": "w", "PolicyType": "TargetTrackingScaling",
                "TargetTrackingScalingPolicyConfiguration": ["TargetValue": 50, "PredefinedMetricSpecification": ["PredefinedMetricType": "DynamoDBWriteCapacityUtilization"]],
            ]))
            #expect(policy.status == 200, "\(policy.text)")
            let policyARN = policy.json["PolicyARN"]?.string ?? ""
            #expect(policyARN.wholeMatch(of: /arn:aws:autoscaling:us-east-1:123456789012:scalingPolicy:[0-9a-f-]{36}:resource\/dynamodb\/table\/Music:policyName\/w/) != nil)
            let alarms = (policy.json["Alarms"]?.array ?? []).compactMap { $0["AlarmName"]?.string }
            #expect(alarms.count == 4 && alarms[0].hasPrefix("TargetTracking-table/Music-AlarmHigh-") && alarms[3].hasPrefix("TargetTracking-table/Music-ProvisionedCapacityLow-"))
            let wrongMetric = try await Self.autoScaling(standIn, "PutScalingPolicy", read.adding([
                "PolicyName": "r", "PolicyType": "TargetTrackingScaling",
                "TargetTrackingScalingPolicyConfiguration": ["TargetValue": 50, "PredefinedMetricSpecification": ["PredefinedMetricType": "DynamoDBWriteCapacityUtilization"]],
            ]))
            #expect(wrongMetric.code == "ValidationException")
            let step = try await Self.autoScaling(standIn, "PutScalingPolicy", write.adding(["PolicyName": "s", "PolicyType": "StepScaling"]))
            #expect(step.code == "ValidationException")
            let policies = try await Self.autoScaling(standIn, "DescribeScalingPolicies", ["ServiceNamespace": "dynamodb"])
            #expect(policies.json["ScalingPolicies"]?.array?.map { $0["PolicyARN"]?.string } == [policyARN])

            DynamoDBStandInMetrics.add(300, "ConsumedWriteCapacityUnits", [DynamoDBStandInMetrics.Dimension("TableName", "Music")],
                                       account: "123456789012", region: "us-east-1", front: standIn.front)
            let out = try await Self.control(standIn, "autoscale")
            #expect(out.json["activities"]?.array?.compactMap { $0["Description"]?.string } == ["Setting write capacity units to 10."], "\(out.text)")
            func throughput() async throws -> DynamoDBStandInJSON? {
                try await Support.send(standIn, "DescribeTable", ["TableName": "Music"]).json["Table"]?["ProvisionedThroughput"]
            }
            #expect(try await throughput()?["WriteCapacityUnits"] == 10)
            #expect(try await Self.control(standIn, "autoscale").json["activities"] == [])
            clock.advance(20 * 60)
            let into = try await Self.control(standIn, "autoscale")
            #expect(into.json["activities"]?.array?.compactMap { $0["Description"]?.string } == ["Setting write capacity units to 1."])
            let asked = try await Self.control(standIn, "autoscale", ["ResourceId": "table/Music", "ScalableDimension": "dynamodb:table:ReadCapacityUnits", "Capacity": 70])
            #expect(asked.json["activities"]?.array?.first?["Description"] == "Setting read capacity units to 10.")
            #expect(try await throughput()?["ReadCapacityUnits"] == 10 && local.received.filter { $0.operation == "UpdateTable" }.count == 3)
            let activities = try await Self.autoScaling(standIn, "DescribeScalingActivities", ["ServiceNamespace": "dynamodb", "ResourceId": "table/Music"])
            let listed = activities.json["ScalingActivities"]?.array ?? []
            #expect(listed.map { $0["Description"]?.string ?? "" }
                == ["Setting read capacity units to 10.", "Setting write capacity units to 1.", "Setting write capacity units to 10."])
            #expect(listed.allSatisfy { $0["StatusCode"] == "Successful" })
            #expect(listed.last?["Cause"]?.string?.hasPrefix("monitor alarm TargetTracking-table/Music-AlarmHigh-") == true)

            let noPolicy = try await Self.autoScaling(standIn, "DeleteScalingPolicy", write.adding(["PolicyName": "nope"]))
            #expect(noPolicy.code == "ObjectNotFoundException" && noPolicy.message == "No scaling policy found for service namespace: dynamodb, resource ID: "
                + "table/Music, scalable dimension: dynamodb:table:WriteCapacityUnits, policy name: nope")
            #expect(try await Self.autoScaling(standIn, "DeregisterScalableTarget", write).status == 200)
            #expect(try await Self.autoScaling(standIn, "DescribeScalingPolicies", ["ServiceNamespace": "dynamodb"]).json["ScalingPolicies"] == [])
            #expect(try await Self.autoScaling(standIn, "DeregisterScalableTarget", write).code == "ObjectNotFoundException")
            let otherService = try await Self.autoScaling(standIn, "RegisterScalableTarget", ["ServiceNamespace": "ecs", "ResourceId": "service/a/b",
                                                                                            "ScalableDimension": "ecs:service:DesiredCount"])
            #expect(otherService.message == "The local DynamoDB stand-in doesn't support Application Auto Scaling for the ecs namespace.")
        }
    }

    @Test("DescribeTableReplicaAutoScaling shows each replica's and index's settings from Application Auto Scaling, and UpdateTableReplicaAutoScaling registers targets and policies with DynamoDB's default policy names, turns auto scaling off, and refuses a bad update before changing anything: catches global table capacity settings that don't stick")
    func replicaAutoScaling() async throws {
        try await Support.withStandIn { standIn, _ in
            try await Support.makeMusic(standIn, count: 0, billing: "PROVISIONED")
            let before = try await Support.send(standIn, "DescribeTableReplicaAutoScaling", ["TableName": "Music"])
            #expect(before.status == 200, "\(before.text)")
            let replica = before.json["TableAutoScalingDescription"]?["Replicas"]?.array?.first
            #expect(before.json["TableAutoScalingDescription"]?["TableStatus"] == "ACTIVE" && replica?["RegionName"] == "us-east-1")
            #expect(replica?["ReplicaProvisionedReadCapacityAutoScalingSettings"] == ["AutoScalingDisabled": true])
            #expect(replica?["GlobalSecondaryIndexes"]?.array?.first?["IndexName"] == "GenreIndex")

            let policy: DynamoDBStandInJSON = ["TargetTrackingScalingPolicyConfiguration": ["TargetValue": 60, "ScaleInCooldown": 30]]
            let updated = try await Support.send(standIn, "UpdateTableReplicaAutoScaling", [
                "TableName": "Music",
                "ProvisionedWriteCapacityAutoScalingUpdate": ["MinimumUnits": 2, "MaximumUnits": 30, "ScalingPolicyUpdate": policy],
                "ReplicaUpdates": [["RegionName": "us-east-1",
                                    "ReplicaProvisionedReadCapacityAutoScalingUpdate": ["MinimumUnits": 1, "MaximumUnits": 10],
                                    "ReplicaGlobalSecondaryIndexUpdates": [["IndexName": "GenreIndex", "ProvisionedReadCapacityAutoScalingUpdate":
                                                                                ["MinimumUnits": 1, "MaximumUnits": 5, "ScalingPolicyUpdate": policy.adding(["PolicyName": "genre"])]]]]],
            ])
            #expect(updated.status == 200, "\(updated.text)")
            let shown = updated.json["TableAutoScalingDescription"]?["Replicas"]?.array?.first
            let expected: DynamoDBStandInJSON = [
                "MinimumUnits": 2, "MaximumUnits": 30, "AutoScalingDisabled": false,
                "AutoScalingRoleArn": .string(DynamoDBStandInAutoScaling.serviceLinkedRole(account: "123456789012")),
                "ScalingPolicies": [["PolicyName": "DynamoDBWriteCapacityUtilization:table/Music",
                                     "TargetTrackingScalingPolicyConfiguration": ["TargetValue": 60, "ScaleInCooldown": 30]]],
            ]
            #expect(shown?["ReplicaProvisionedWriteCapacityAutoScalingSettings"] == expected)
            #expect(shown?["ReplicaProvisionedReadCapacityAutoScalingSettings"]?["ScalingPolicies"] == [])
            let index = shown?["GlobalSecondaryIndexes"]?.array?.first
            #expect(index?["ProvisionedReadCapacityAutoScalingSettings"]?["ScalingPolicies"]?.array?.first?["PolicyName"] == "genre")
            #expect(index?["ProvisionedWriteCapacityAutoScalingSettings"] == ["AutoScalingDisabled": true])
            let policies = try await Self.autoScaling(standIn, "DescribeScalingPolicies", ["ServiceNamespace": "dynamodb", "ResourceId": "table/Music"])
            #expect(policies.json["ScalingPolicies"]?.array?.first?["TargetTrackingScalingPolicyConfiguration"]?["PredefinedMetricSpecification"]
                == ["PredefinedMetricType": "DynamoDBWriteCapacityUtilization"])

            let refusals: [(body: DynamoDBStandInJSON, message: String)] = [
                (["ReplicaUpdates": [["RegionName": "eu-west-1", "ReplicaProvisionedReadCapacityAutoScalingUpdate": ["AutoScalingDisabled": true]]]],
                 "The table Music has no replica in eu-west-1."),
                (["GlobalSecondaryIndexUpdates": [["IndexName": "Nope", "ProvisionedWriteCapacityAutoScalingUpdate": ["MinimumUnits": 1, "MaximumUnits": 2]]]],
                 "The table Music has no global secondary index Nope."),
                (["ProvisionedWriteCapacityAutoScalingUpdate": ["AutoScalingDisabled": true],
                  "GlobalSecondaryIndexUpdates": [["IndexName": "GenreIndex", "ProvisionedWriteCapacityAutoScalingUpdate": ["MinimumUnits": 3]]]],
                 "MinimumUnits and MaximumUnits are required to turn on auto scaling of table/Music/index/GenreIndex's writes."),
            ]
            for (body, message) in refusals {
                let refused = try await Support.send(standIn, "UpdateTableReplicaAutoScaling", body.adding(["TableName": "Music"]))
                #expect(refused.code == "ValidationException" && refused.message == message, "\(refused.text)")
            }
            let kept = try await Support.send(standIn, "DescribeTableReplicaAutoScaling", ["TableName": "Music"])
            #expect(kept.json["TableAutoScalingDescription"]?["Replicas"]?.array?.first?["ReplicaProvisionedWriteCapacityAutoScalingSettings"]?["MinimumUnits"] == 2)
            let off = try await Support.send(standIn, "UpdateTableReplicaAutoScaling", [
                "TableName": "Music", "ProvisionedWriteCapacityAutoScalingUpdate": ["AutoScalingDisabled": true]])
            #expect(off.json["TableAutoScalingDescription"]?["Replicas"]?.array?.first?["ReplicaProvisionedWriteCapacityAutoScalingSettings"]
                == ["AutoScalingDisabled": true])
            let missing = try await Support.send(standIn, "DescribeTableReplicaAutoScaling", ["TableName": "Nowhere"])
            #expect(missing.code == "ResourceNotFoundException")
        }
    }

    @Test("Every replication and capacity rule names its AWS pages and what it does, every error has its code and words, and every rule whose words or timing aren't AWS's own names the live round's question: catches rules the run sheet can't find")
    func rules() {
        let rules = DynamoDBStandInRules.replicationRules
        #expect(Set(rules.map(\.id)).count == rules.count)
        #expect(Set(DynamoDBStandInRules.table.map(\.id)).count == DynamoDBStandInRules.table.count)
        for rule in rules {
            #expect(!rule.sources.isEmpty && rule.sources.allSatisfy { $0.hasPrefix("https://docs.aws.amazon.com/") }, "\(rule.id)")
            #expect(!rule.summary.isEmpty, "\(rule.id)")
            if rule.code != nil { #expect(rule.message != nil, "\(rule.id)") }
            if !rule.isDocumentedText { #expect(rule.runSheet != nil, "\(rule.id)") }
        }
    }
}

extension DynamoDBStandInJSON {
    /// The object with `other`'s members added, `other` winning.
    func adding(_ other: [String: DynamoDBStandInJSON]) -> DynamoDBStandInJSON {
        guard case .object(var members) = self else { return self }
        members.merge(other) { _, new in new }
        return .object(members)
    }
}
