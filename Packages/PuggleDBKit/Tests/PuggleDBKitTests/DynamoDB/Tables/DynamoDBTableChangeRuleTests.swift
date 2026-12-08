import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB table change rules")
struct DynamoDBTableChangeRuleTests {
    private typealias F = DynamoDBTablesFixture
    private let now = DynamoDBTablesFixture.noon

    private func capacity(_ read: Int, _ write: Int, index: (Int, Int)? = nil) -> DynamoDBTableChange {
        .capacity(DynamoDBCapacityChange(billingMode: .provisioned, table: DynamoDBCapacityUnits(read: read, write: write),
                                         indexes: index.map { ["by-status": DynamoDBCapacityUnits(read: $0.0, write: $0.1)] } ?? [:]))
    }

    @Test("A table that isn't ACTIVE takes no change, and says why in its status's words")
    func busyTable() {
        #expect(DynamoDBTableChangeRules.refusal(of: .deletionProtection(true), to: F.provisioned(status: "CREATING"), now: now)?.contains("still creating") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .deletionProtection(true), to: F.provisioned(status: "UPDATING"), now: now)?.contains("one change at a time") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .deletionProtection(true), to: F.provisioned(), now: now) == nil)
    }

    @Test("Indexes are made and deleted one at a time; an index still being set up can't be deleted, one filling can; capacity waits for the set-up: catches a second index sent while one is CREATING")
    func indexesOneAtATime() {
        let index = DynamoDBGlobalIndexDefinition(name: "by-day", partitionKey: F.attribute("day"))
        let settingUp = F.provisioned(indexStatus: "CREATING")
        let filling = F.provisioned(indexStatus: "CREATING", backfilling: true)
        #expect(DynamoDBTableChangeRules.refusal(of: .createIndex(index), to: settingUp, now: now)?.contains("one index of a table at a time") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .createIndex(index), to: filling, now: now)?.contains("“by-status” is still being made") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .deleteIndex("by-status"), to: settingUp, now: now)?.contains("still setting up") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .deleteIndex("by-status"), to: filling, now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(20, 20), to: settingUp, now: now)?.contains("takes no capacity changes") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .createIndex(index), to: F.provisioned(), now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: .createIndex(DynamoDBGlobalIndexDefinition(name: "by-status", partitionKey: F.attribute("x"))),
                                                 to: F.provisioned(), now: now)?.contains("already has an index") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .deleteIndex("by-total"), to: F.provisioned(), now: now)?.contains("local secondary index") == true)
    }

    @Test("Decreases: 4 at the start of a UTC day, then one an hour, 27 in all, for the table and each index apart; increases always: catches a fifth decrease sent within the hour")
    func decreases() {
        let fourRecent = F.provisioned(decreases: 4, lastDecrease: now.addingTimeInterval(-20 * 60))
        let refusal = DynamoDBTableChangeRules.refusal(of: capacity(5, 10), to: fourRecent, now: now)
        #expect(refusal == "After a day’s first 4 decreases of provisioned capacity, DynamoDB allows one an hour, and “orders” was decreased 20 minutes ago. "
            + "Decrease it again in about 40 minutes, or raise it now.")
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(20, 20), to: fourRecent, now: now) == nil)
        let fourOld = F.provisioned(decreases: 4, lastDecrease: now.addingTimeInterval(-61 * 60))
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(5, 10), to: fourOld, now: now) == nil)
        let threeRecent = F.provisioned(decreases: 3, lastDecrease: now.addingTimeInterval(-60))
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(5, 10), to: threeRecent, now: now) == nil)
        let yesterday = F.provisioned(decreases: 27, lastDecrease: now.addingTimeInterval(-13 * 3_600))
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(5, 10), to: yesterday, now: now) == nil)
        let all = F.provisioned(decreases: 27, lastDecrease: now.addingTimeInterval(-2 * 3_600))
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(5, 10), to: all, now: now)?.contains("27 decreases") == true)
        // The index counts apart: its own decrease is free while the table's are used up.
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(10, 10, index: (1, 1)), to: fourRecent, now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(10, 10), to: F.provisioned(), now: now)?.contains("That’s the capacity") == true)
    }

    @Test("Switching to on-demand: 4 times in 24 hours, counting the log and DescribeTable's last switch once; switching to provisioned needs every index's capacity")
    func billingSwitches() {
        let table = F.provisioned(lastSwitchToOnDemand: now.addingTimeInterval(-3_600))
        var log = DynamoDBTableChangeLog()
        let key = DynamoDBTableChangeRules.logKey(of: table)
        #expect(key == "arn:aws:dynamodb:us-west-2:123456789012:table/orders")
        for hours in [20.0, 10, 5] { log.record(.switchToOnDemand, on: key, at: now.addingTimeInterval(-hours * 3_600)) }
        log.record(.switchToOnDemand, on: key, at: now.addingTimeInterval(-3_600 + 30))
        let toOnDemand = DynamoDBTableChange.capacity(DynamoDBCapacityChange(billingMode: .onDemand))
        #expect(DynamoDBTableChangeRules.refusal(of: toOnDemand, to: table, log: log, now: now)?.contains("4 times in 24 hours, and “orders” has switched 4 times. It can switch again in about 4 hours") == true)
        var shorter = DynamoDBTableChangeLog()
        shorter.record(.switchToOnDemand, on: key, at: now.addingTimeInterval(-20 * 3_600))
        #expect(DynamoDBTableChangeRules.refusal(of: toOnDemand, to: table, log: shorter, now: now) == nil)
        let local = F.localOnDemand()
        #expect(DynamoDBTableChangeRules.refusal(of: toOnDemand, to: local, now: now) == "“events” is already on-demand.")
        #expect(DynamoDBTableChangeRules.refusal(of: capacity(5, 5), to: local, now: now) == nil)
    }

    @Test("Table class: 2 changes in 30 days, the last one from DescribeTable; the encryption key: 4 in 24 hours, then one after 6 quiet hours, the AWS owned key always")
    func classAndKey() {
        let changed = F.provisioned(extra: #","TableClassSummary":{"TableClass":"STANDARD_INFREQUENT_ACCESS","LastUpdateDateTime":\#(now.timeIntervalSince1970 - 86_400)}"#)
        var log = DynamoDBTableChangeLog()
        let key = DynamoDBTableChangeRules.logKey(of: changed)
        log.record(.tableClass, on: key, at: now.addingTimeInterval(-10 * 86_400))
        #expect(DynamoDBTableChangeRules.refusal(of: .tableClass(.standard), to: changed, log: log, now: now)?.contains("in about 20 days") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .tableClass(.standard), to: changed, now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: .tableClass(.standardInfrequentAccess), to: changed, now: now)?.contains("already") == true)
        var keys = DynamoDBTableChangeLog()
        for hours in [20.0, 12, 8, 2] { keys.record(.encryption, on: key, at: now.addingTimeInterval(-hours * 3_600)) }
        let table = F.provisioned()
        #expect(DynamoDBTableChangeRules.refusal(of: .encryption(.awsManaged), to: table, log: keys, now: now)?.contains("in about 4 hours") == true)
        let encrypted = F.provisioned(extra: #","SSEDescription":{"Status":"ENABLED","SSEType":"KMS","KMSMasterKeyArn":"arn:k"}"#)
        #expect(DynamoDBTableChangeRules.refusal(of: .encryption(.awsOwned), to: encrypted, log: keys, now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: .encryption(.awsOwned), to: table, now: now)?.contains("already encrypted with the AWS owned key") == true)
        var quiet = DynamoDBTableChangeLog()
        for hours in [23.0, 22, 21, 7] { quiet.record(.encryption, on: key, at: now.addingTimeInterval(-hours * 3_600)) }
        #expect(DynamoDBTableChangeRules.refusal(of: .encryption(.awsManaged), to: table, log: quiet, now: now) == nil)
    }

    @Test("Streams: a view type can't be changed in place; time to live once an hour and not while ENABLING; a policy 15 seconds after the last")
    func streamsTTLAndPolicies() {
        let streaming = F.provisioned(extra: #","StreamSpecification":{"StreamEnabled":true,"StreamViewType":"KEYS_ONLY"}"#)
        #expect(DynamoDBTableChangeRules.refusal(of: .stream(.newImage), to: streaming, now: now)?.contains("can’t change a stream’s view type") == true)
        #expect(DynamoDBTableChangeRules.refusal(of: .stream(nil), to: streaming, now: now) == nil)
        #expect(DynamoDBTableChangeRules.refusal(of: .stream(nil), to: F.provisioned(), now: now) == "The stream is already off.")
        let table = F.provisioned()
        var log = DynamoDBTableChangeLog()
        log.record(.timeToLive, on: DynamoDBTableChangeRules.logKey(of: table), at: now.addingTimeInterval(-15 * 60))
        #expect(DynamoDBTableChangeRules.refusalOfTimeToLive(enable: true, attribute: "expiresAt", table: table, current: DynamoDBTimeToLive(status: "DISABLED"),
                                                             log: log, now: now)?.contains("in about 45 minutes") == true)
        #expect(DynamoDBTableChangeRules.refusalOfTimeToLive(enable: false, attribute: "expiresAt", table: table,
                                                             current: DynamoDBTimeToLive(status: "ENABLING", attributeName: "expiresAt"), now: now)?.contains("still turning") == true)
        #expect(DynamoDBTableChangeRules.refusalOfTimeToLive(enable: true, attribute: "expiresAt", table: table, current: DynamoDBTimeToLive(status: "DISABLED"), now: now) == nil)
        var policies = DynamoDBTableChangeLog()
        policies.record(.resourcePolicy, on: "arn:t", at: now.addingTimeInterval(-5))
        #expect(DynamoDBTableChangeRules.refusalOfPolicyChange(on: "arn:t", log: policies, now: now) == "DynamoDB takes another change to a resource-based policy 15 seconds after the last one. Try again in 10 seconds.")
        #expect(DynamoDBTableChangeRules.refusalOfPolicyChange(on: "arn:t", log: policies, now: now.addingTimeInterval(11)) == nil)
    }

    @Test("Delete Table is refused with deletion protection on, while the table is CREATING or an index is being made")
    func deleteRefusals() {
        #expect(DynamoDBTableChangeRules.refusalOfDelete(F.provisioned(extra: #","DeletionProtectionEnabled":true"#))?.contains("Deletion protection is on") == true)
        #expect(DynamoDBTableChangeRules.refusalOfDelete(F.provisioned(status: "CREATING"))?.contains("still creating") == true)
        #expect(DynamoDBTableChangeRules.refusalOfDelete(F.provisioned(indexStatus: "CREATING", backfilling: true))?.contains("still making the index") == true)
        #expect(DynamoDBTableChangeRules.refusalOfDelete(F.provisioned()) == nil)
    }
}

@Suite("DynamoDB table waiter")
struct DynamoDBTableWaiterTests {
    private typealias F = DynamoDBTablesFixture

    private func waiter(_ exchange: DynamoDBScriptedExchange, clock: LockedValue<TimeInterval> = LockedValue(0),
                        sleeps: LockedValue<[Duration]> = LockedValue([])) -> DynamoDBTableWaiter {
        var waiter = DynamoDBTableWaiter(client: DynamoDBUnitTest.client(exchange))
        waiter.now = { Date(timeIntervalSince1970: 1_796_601_600 + clock.value) }
        waiter.sleep = { duration in
            sleeps.withLock { $0.append(duration) }
            clock.withLock { $0 += Double(duration.components.seconds) }
        }
        return waiter
    }

    private static func described(_ status: String, index: String? = nil, backfilling: Bool = false) -> DynamoDBExchangeReply {
        let indexes = index.map { #","GlobalSecondaryIndexes":[{"IndexName":"by-day","IndexStatus":"\#($0)","Backfilling":\#(backfilling),"KeySchema":[{"AttributeName":"day","KeyType":"HASH"}]}]"# } ?? ""
        return .checked(#"{"Table":{"TableName":"events","TableStatus":"\#(status)","KeySchema":[{"AttributeName":"id","KeyType":"HASH"}]\#(indexes)}}"#)
    }

    @Test("A wait for ACTIVE reads CREATING, then a new index setting up and filling, then ACTIVE, with what it waits for each time and slower reads: catches a wait that ends while an index is still filling")
    func waitsForActive() async throws {
        let exchange = DynamoDBScriptedExchange([Self.described("CREATING"), Self.described("UPDATING", index: "CREATING"),
                                                 Self.described("ACTIVE", index: "CREATING", backfilling: true), Self.described("ACTIVE", index: "ACTIVE")])
        let reports = LockedValue<[DynamoDBTableProgress]>([])
        let sleeps = LockedValue<[Duration]>([])
        let table = try await waiter(exchange, sleeps: sleeps).wait(for: "events", until: .active) { report in reports.withLock { $0.append(report) } }
        #expect(table?.isActive == true)
        #expect(exchange.operations == Array(repeating: "DescribeTable", count: 4))
        #expect(reports.value.map(\.waitingFor) == [["the table is CREATING"], ["the table is UPDATING", "the index “by-day” is being set up"],
                                                    ["the index “by-day” is filling from the table"], []])
        #expect(reports.value.last?.isDone == true)
        #expect(reports.value.last?.summary == "Done after 4 s.")
        #expect(reports.value[1].summary == "The table is UPDATING (and 1 more) · 1 s")
        #expect(sleeps.value == [.seconds(1), .seconds(1), .seconds(2)])
    }

    @Test("A wait for a table to go ends when DescribeTable no longer finds it")
    func waitsForGone() async throws {
        let exchange = DynamoDBScriptedExchange([Self.described("DELETING"), .error("ResourceNotFoundException", "Requested resource not found: Table: events not found")])
        let reports = LockedValue<[DynamoDBTableProgress]>([])
        let table = try await waiter(exchange).wait(for: "events", until: .gone) { report in reports.withLock { $0.append(report) } }
        #expect(table == nil)
        #expect(reports.value.map(\.waitingFor) == [["the table is DELETING"], []])
        #expect(reports.value.last?.isDone == true)
    }

    @Test("A table just made may be missing for a moment; after the grace, missing is an error; DELETING never becomes ACTIVE")
    func missingAndNeverActive() async throws {
        let notFound = DynamoDBExchangeReply.error("ResourceNotFoundException", "Requested resource not found")
        let appears = DynamoDBScriptedExchange([notFound, Self.described("ACTIVE")])
        #expect(try await waiter(appears).wait(for: "events", until: .active)?.tableStatus == "ACTIVE")
        var missing = waiter(DynamoDBScriptedExchange([notFound]))
        missing.appearanceGrace = 5
        await #expect(throws: DynamoDBError.self) { try await missing.wait(for: "events", until: .active) }
        do {
            try await waiter(DynamoDBScriptedExchange([Self.described("DELETING")])).wait(for: "events", until: .active)
            Issue.record("A DELETING table was waited for")
        } catch let error as DynamoDBError {
            #expect(error.code == "PuggleDB.NotBecomingActive")
        }
    }

    @Test("Stopping the wait's task stops the reads and throws CancellationError; DynamoDB carries on")
    func cancelled() async throws {
        let exchange = DynamoDBScriptedExchange([Self.described("CREATING")])
        var waiter = DynamoDBTableWaiter(client: DynamoDBUnitTest.client(exchange))
        waiter.sleep = { _ in try await Task.sleep(for: .seconds(30)) }
        let task = Task { try await waiter.wait(for: "events", until: .active) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(exchange.operations.count == 1)
    }

    @Test("Durations read as people say them")
    func durations() {
        #expect(DynamoDBTableProgress.duration(4) == "4 s")
        #expect(DynamoDBTableProgress.duration(125) == "2 min 5 s")
        #expect(DynamoDBTableProgress.duration(3_780) == "1 h 3 min")
    }
}

@Suite("DynamoDB auto scaling and KMS keys")
struct DynamoDBAutoScalingTests {
    private typealias F = DynamoDBTablesFixture

    @Test("Targets are Application Auto Scaling's resource IDs and dimensions for a table and a global index, and PuggleDB names its policies after them")
    func targets() {
        let table = DynamoDBScalingTarget(table: "orders", isRead: true)
        #expect(table.resourceID == "table/orders")
        #expect(table.scalableDimension == "dynamodb:table:ReadCapacityUnits")
        #expect(table.policyName == "DynamoDBReadCapacityUtilization:table/orders")
        let index = DynamoDBScalingTarget(table: "orders", index: "by-status", isRead: false)
        #expect(index.resourceID == "table/orders/index/by-status")
        #expect(index.scalableDimension == "dynamodb:index:WriteCapacityUnits")
        #expect(index.predefinedMetric == "DynamoDBWriteCapacityUtilization")
        #expect(DynamoDBScalingTarget(resourceID: "table/orders/index/by-status", dimension: "dynamodb:index:WriteCapacityUnits") == index)
        #expect(DynamoDBAutoScalingSetting(minimum: 5, maximum: 100).problems().isEmpty)
        #expect(DynamoDBAutoScalingSetting(minimum: 0, maximum: 100, targetUtilization: 95).problems().count == 2)
        #expect(DynamoDBAutoScalingSetting(minimum: 5, maximum: 50_000).problems(tableMaximum: 40_000).first?.contains("40,000") == true)
    }

    @Test("Turning auto scaling on registers the target with its range, then puts a target tracking policy on the predefined metric; off deregisters, and a target already gone is fine")
    func applyAndRemove() async throws {
        let exchange = DynamoDBScriptedExchange([.json(#"{"ScalableTargetARN":"arn:t"}"#), .json(#"{"PolicyARN":"arn:p","Alarms":[]}"#), .json("{}"),
                                                 .error("ObjectNotFoundException", "No scalable target registered")])
        let client = DynamoDBUnitTest.client(exchange)
        let target = DynamoDBScalingTarget(table: "orders", index: "by-status", isRead: true)
        try await DynamoDBAutoScaling.apply(DynamoDBAutoScalingSetting(minimum: 5, maximum: 40, targetUtilization: 72.5, scaleInCooldown: 60), to: target, client: client)
        #expect(exchange.requests[0].target == "AnyScaleFrontendService.RegisterScalableTarget")
        #expect(exchange.requests[0].headers["content-type"] == "application/x-amz-json-1.1")
        #expect(F.same(exchange.requests[0].body, #"""
        {"ServiceNamespace":"dynamodb","ResourceId":"table/orders/index/by-status","ScalableDimension":"dynamodb:index:ReadCapacityUnits","MinCapacity":5,"MaxCapacity":40}
        """#))
        #expect(F.same(exchange.requests[1].body, #"""
        {"PolicyName":"DynamoDBReadCapacityUtilization:table/orders/index/by-status","ServiceNamespace":"dynamodb",
         "ResourceId":"table/orders/index/by-status","ScalableDimension":"dynamodb:index:ReadCapacityUnits","PolicyType":"TargetTrackingScaling",
         "TargetTrackingScalingPolicyConfiguration":{"TargetValue":72.5,"PredefinedMetricSpecification":{"PredefinedMetricType":"DynamoDBReadCapacityUtilization"},
           "ScaleInCooldown":60}}
        """#))
        try await DynamoDBAutoScaling.remove(target, client: client)
        try await DynamoDBAutoScaling.remove(target, client: client)
        #expect(exchange.operations == ["RegisterScalableTarget", "PutScalingPolicy", "DeregisterScalableTarget", "DeregisterScalableTarget"])
    }

    @Test("Reading puts each target's range together with its target tracking policy, for the table and its indexes in one DescribeScalableTargets")
    func read() async throws {
        let exchange = DynamoDBScriptedExchange { request in
            switch request.operation {
            case "DescribeScalableTargets":
                return .json(#"""
                {"ScalableTargets":[{"ServiceNamespace":"dynamodb","ResourceId":"table/orders","ScalableDimension":"dynamodb:table:ReadCapacityUnits","MinCapacity":5,"MaxCapacity":50},
                                    {"ServiceNamespace":"dynamodb","ResourceId":"table/orders/index/by-status","ScalableDimension":"dynamodb:index:WriteCapacityUnits","MinCapacity":1,"MaxCapacity":10}]}
                """#)
            default:
                if request.bodyText.contains("index") {
                    return .json(#"{"ScalingPolicies":[{"PolicyName":"mine","ResourceId":"table/orders/index/by-status","ScalableDimension":"dynamodb:index:WriteCapacityUnits","PolicyType":"TargetTrackingScaling","TargetTrackingScalingPolicyConfiguration":{"TargetValue":50.0,"DisableScaleIn":true}}]}"#)
                }
                return .json(#"{"ScalingPolicies":[{"PolicyName":"DynamoDBReadCapacityUtilization:table/orders","ResourceId":"table/orders","ScalableDimension":"dynamodb:table:ReadCapacityUnits","PolicyType":"TargetTrackingScaling","TargetTrackingScalingPolicyConfiguration":{"TargetValue":70.0,"ScaleOutCooldown":30}}]}"#)
            }
        }
        let settings = try await DynamoDBAutoScaling.read(table: "orders", indexes: ["by-status"], client: DynamoDBUnitTest.client(exchange))
        #expect(settings.count == 2)
        let tableRead = try #require(settings[DynamoDBScalingTarget(table: "orders", isRead: true)])
        #expect(tableRead == DynamoDBAutoScalingSetting(minimum: 5, maximum: 50, targetUtilization: 70, scaleOutCooldown: 30, policyName: "DynamoDBReadCapacityUtilization:table/orders"))
        let indexWrite = try #require(settings[DynamoDBScalingTarget(table: "orders", index: "by-status", isRead: false)])
        #expect(indexWrite.disablesScaleIn && indexWrite.targetUtilization == 50 && indexWrite.policyName == "mine")
        #expect(F.same(exchange.requests[0].body, #"{"ServiceNamespace":"dynamodb","ResourceIds":["table/orders","table/orders/index/by-status"]}"#))
        #expect(exchange.operations == ["DescribeScalableTargets", "DescribeScalingPolicies", "DescribeScalingPolicies"])
    }

    @Test("A global table's auto scaling: DescribeTableReplicaAutoScaling reads each replica's reads and writes and its indexes', a disabled side as off; UpdateTableReplicaAutoScaling sends the table's and an index's writes once for every region, each replica's reads under its region, and off as AutoScalingDisabled: catches reads sent for every region")
    func replicas() async throws {
        let description = #"""
        {"TableAutoScalingDescription":{"TableName":"orders","TableStatus":"ACTIVE","Replicas":[
          {"RegionName":"us-west-2","ReplicaStatus":"ACTIVE",
           "ReplicaProvisionedReadCapacityAutoScalingSettings":{"MinimumUnits":5,"MaximumUnits":50,"AutoScalingDisabled":false,
             "ScalingPolicies":[{"PolicyName":"DynamoDBReadCapacityUtilization:table/orders","TargetTrackingScalingPolicyConfiguration":{"TargetValue":70.0,"ScaleInCooldown":60}}]},
           "ReplicaProvisionedWriteCapacityAutoScalingSettings":{"MinimumUnits":5,"MaximumUnits":20,"AutoScalingDisabled":false,
             "ScalingPolicies":[{"PolicyName":"w","TargetTrackingScalingPolicyConfiguration":{"TargetValue":60.0,"DisableScaleIn":true}}]},
           "GlobalSecondaryIndexes":[{"IndexName":"by-status","IndexStatus":"ACTIVE","ProvisionedReadCapacityAutoScalingSettings":{"AutoScalingDisabled":true},
             "ProvisionedWriteCapacityAutoScalingSettings":{"MinimumUnits":1,"MaximumUnits":10,"AutoScalingDisabled":false,"ScalingPolicies":[]}}]},
          {"RegionName":"eu-west-1","ReplicaStatus":"ACTIVE","ReplicaProvisionedReadCapacityAutoScalingSettings":{"AutoScalingDisabled":true},
           "ReplicaProvisionedWriteCapacityAutoScalingSettings":{"MinimumUnits":5,"MaximumUnits":20,"AutoScalingDisabled":false},"GlobalSecondaryIndexes":[]}]}}
        """#
        let exchange = DynamoDBScriptedExchange([.json(description), .json(description)])
        let client = DynamoDBUnitTest.client(exchange)
        let scaling = try await client.send(DynamoDBDescribeTableReplicaAutoScalingRequest(tableName: "orders"))
        #expect(exchange.requests[0].target == "DynamoDB_20120810.DescribeTableReplicaAutoScaling")
        #expect(scaling.replicas.map(\.region) == ["us-west-2", "eu-west-1"])
        let home = try #require(scaling.replica(in: "us-west-2"))
        #expect(home.read == DynamoDBAutoScalingSetting(minimum: 5, maximum: 50, targetUtilization: 70, scaleInCooldown: 60,
                                                        policyName: "DynamoDBReadCapacityUtilization:table/orders"))
        #expect(scaling.write?.targetUtilization == 60 && scaling.write?.disablesScaleIn == true)
        #expect(home.index(named: "by-status")?.read == nil && scaling.write(ofIndex: "by-status")?.maximum == 10)
        #expect(scaling.replica(in: "eu-west-1")?.read == nil)
        #expect(scaling.regionsWithOtherWrites == ["eu-west-1"])

        let update = DynamoDBUpdateTableReplicaAutoScalingRequest(
            tableName: "orders", writes: .on(DynamoDBAutoScalingSetting(minimum: 5, maximum: 40, targetUtilization: 72.5)),
            indexWrites: ["by-status": .off], reads: ["eu-west-1": .on(DynamoDBAutoScalingSetting(minimum: 2, maximum: 30, disablesScaleIn: true))],
            indexReads: ["us-west-2": ["by-status": .on(DynamoDBAutoScalingSetting(minimum: 1, maximum: 5, policyName: "mine"))]])
        #expect(update.problems.isEmpty)
        _ = try await client.send(update)
        #expect(F.same(exchange.requests[1].body, #"""
        {"TableName":"orders",
         "ProvisionedWriteCapacityAutoScalingUpdate":{"MinimumUnits":5,"MaximumUnits":40,"AutoScalingDisabled":false,
           "ScalingPolicyUpdate":{"TargetTrackingScalingPolicyConfiguration":{"TargetValue":72.5}}},
         "GlobalSecondaryIndexUpdates":[{"IndexName":"by-status","ProvisionedWriteCapacityAutoScalingUpdate":{"AutoScalingDisabled":true}}],
         "ReplicaUpdates":[
           {"RegionName":"eu-west-1","ReplicaProvisionedReadCapacityAutoScalingUpdate":{"MinimumUnits":2,"MaximumUnits":30,"AutoScalingDisabled":false,
             "ScalingPolicyUpdate":{"TargetTrackingScalingPolicyConfiguration":{"TargetValue":70,"DisableScaleIn":true}}}},
           {"RegionName":"us-west-2","ReplicaGlobalSecondaryIndexUpdates":[{"IndexName":"by-status","ProvisionedReadCapacityAutoScalingUpdate":
             {"MinimumUnits":1,"MaximumUnits":5,"AutoScalingDisabled":false,
              "ScalingPolicyUpdate":{"PolicyName":"mine","TargetTrackingScalingPolicyConfiguration":{"TargetValue":70}}}}]}]}
        """#))
        #expect(DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: "orders").problems == ["Nothing to change."])
        #expect(DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: "orders", writes: .on(DynamoDBAutoScalingSetting(minimum: 9, maximum: 3))).problems
                    == ["The maximum is at least the minimum."])
    }

    @Test("The key picker lists enabled symmetric customer keys by alias, finds the AWS managed key's ARN from its alias, and never describes an AWS alias: catches a DescribeKey on alias/aws/dynamodb, which can make the key")
    func keyPicker() async throws {
        let exchange = DynamoDBScriptedExchange { request in
            switch request.operation {
            case "ListAliases":
                return .json(#"""
                {"Aliases":[{"AliasName":"alias/aws/dynamodb","AliasArn":"arn:aws:kms:us-west-2:123456789012:alias/aws/dynamodb","TargetKeyId":"aws-1"},
                            {"AliasName":"alias/aws/s3","AliasArn":"arn:aws:kms:us-west-2:123456789012:alias/aws/s3"},
                            {"AliasName":"alias/orders","AliasArn":"arn:aws:kms:us-west-2:123456789012:alias/orders","TargetKeyId":"k-1"},
                            {"AliasName":"alias/off","TargetKeyId":"k-2"}],"Truncated":false}
                """#)
            case "ListKeys":
                return .json(#"{"Keys":[{"KeyId":"aws-1"},{"KeyId":"k-1"},{"KeyId":"k-2"},{"KeyId":"k-3"},{"KeyId":"k-4"}],"Truncated":false}"#)
            default:
                let id = request.bodyText.components(separatedBy: "\"")[3]
                let state = id == "k-2" ? "Disabled" : "Enabled"
                let spec = id == "k-4" ? "RSA_2048" : "SYMMETRIC_DEFAULT"
                return .json(#"{"KeyMetadata":{"KeyId":"\#(id)","Arn":"arn:aws:kms:us-west-2:123456789012:key/\#(id)","KeyManager":"CUSTOMER","KeyState":"\#(state)","KeySpec":"\#(spec)","KeyUsage":"ENCRYPT_DECRYPT"}}"#)
            }
        }
        let choices = try await DynamoDBKMSKeys.choices(client: DynamoDBUnitTest.client(exchange))
        #expect(choices.customerKeys.map(\.displayName) == ["k-3", "orders"])
        #expect(choices.customerKeys.first { $0.keyID == "k-1" }?.aliases == ["alias/orders"])
        #expect(choices.awsManagedKeyARN == "arn:aws:kms:us-west-2:123456789012:key/aws-1")
        #expect(choices.refusal == nil)
        #expect(!exchange.requests.contains { $0.operation == "DescribeKey" && ($0.bodyText.contains("alias/aws") || $0.bodyText.contains("aws-1")) })
        #expect(choices.encryptionKey(forKeyARN: "arn:aws:kms:us-west-2:123456789012:key/aws-1") == .awsManaged)
        #expect(choices.encryptionKey(forKeyARN: "arn:aws:kms:us-west-2:123456789012:key/k-1") == .customerManaged("arn:aws:kms:us-west-2:123456789012:key/k-1"))
        #expect(exchange.requests.first?.target == "TrentService.ListAliases")
        await #expect(throws: DynamoDBError.self) { try await DynamoDBUnitTest.client(exchange).send(DynamoDBDescribeKMSKeyRequest(keyID: "alias/aws/dynamodb")) }
    }

    @Test("Keys that can't be listed leave a sentence in AWS's words, for a key typed in instead")
    func keyPickerRefused() async throws {
        let exchange = DynamoDBScriptedExchange([.error("AccessDeniedException", "User: arn:aws:iam::123456789012:user/u is not authorized to perform: kms:ListAliases")])
        let choices = try await DynamoDBKMSKeys.choices(client: DynamoDBUnitTest.client(exchange))
        #expect(choices.customerKeys.isEmpty)
        #expect(choices.refusal?.contains("kms:ListAliases") == true)
    }
}
