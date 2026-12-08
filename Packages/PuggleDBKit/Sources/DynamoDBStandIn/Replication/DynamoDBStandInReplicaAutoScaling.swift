import Foundation

/// DynamoDB's DescribeTableReplicaAutoScaling and UpdateTableReplicaAutoScaling: a global table's auto scaling in
/// every replica's region at once, read from and written to Application Auto Scaling's targets and policies.
///
/// Write capacity scales the same in every region, so a write update goes to every replica's target; read capacity
/// is each replica's own. A table that has no replicas is its own one replica.
package enum DynamoDBStandInReplicaAutoScaling {
    /// The operations, by X-Amz-Target.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeTableReplicaAutoScaling": { call in try await describe(call) },
        DynamoDBStandInRouter.dynamoDBPrefix + ".UpdateTableReplicaAutoScaling": { call in try await update(call) },
    ]

    /// The regions a table's replicas are in, the caller's first, each with its replica status.
    static func replicas(of table: String, call: DynamoDBStandInCall) async -> [(region: String, status: String)] {
        await DynamoDBStandInGlobalTables.advance(DynamoDBStandInGlobalTables.Key(account: call.account, table: table), front: call.front)
        return DynamoDBStandInGlobalTables.replicas(of: table, call: call)
    }

    // MARK: Operations

    /// DescribeTableReplicaAutoScaling [describe].
    static func describe(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let table = try tableName(call)
        return .json(["TableAutoScalingDescription": try await description(of: table, call: call)])
    }

    /// UpdateTableReplicaAutoScaling: every change is checked first, then made [update].
    static func update(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInReply {
        let table = try tableName(call)
        let body = call.body
        let own = try await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)["Table"] ?? [:]
        let indexes = Set((own["GlobalSecondaryIndexes"]?.array ?? []).compactMap { $0["IndexName"]?.string })
        let regions = await replicas(of: table, call: call).map(\.region)
        func key(_ region: String, index: String?, read: Bool) -> DynamoDBStandInAutoScaling.TargetKey {
            DynamoDBStandInAutoScaling.TargetKey(account: call.account, region: region,
                                                 resourceID: "table/" + table + (index.map { "/index/" + $0 } ?? ""),
                                                 dimension: "dynamodb:\(index == nil ? "table" : "index"):\(read ? "Read" : "Write")CapacityUnits")
        }
        func index(_ entry: DynamoDBStandInJSON) throws(DynamoDBStandInError) -> String {
            guard let name = entry["IndexName"]?.string else { throw invalid("Each index update needs IndexName.") }
            guard indexes.contains(name) else { throw invalid("The table \(table) has no global secondary index \(name).") }
            return name
        }
        var changes: [(key: DynamoDBStandInAutoScaling.TargetKey, update: DynamoDBStandInJSON)] = []
        if let write = body["ProvisionedWriteCapacityAutoScalingUpdate"] {
            changes += regions.map { (key: key($0, index: nil, read: false), update: write) }
        }
        for entry in body["GlobalSecondaryIndexUpdates"]?.array ?? [] {
            let name = try index(entry)
            if let write = entry["ProvisionedWriteCapacityAutoScalingUpdate"] {
                changes += regions.map { (key: key($0, index: name, read: false), update: write) }
            }
        }
        for replica in body["ReplicaUpdates"]?.array ?? [] {
            guard let region = replica["RegionName"]?.string else { throw invalid("Each replica update needs RegionName.") }
            guard regions.contains(region) else { throw invalid("The table \(table) has no replica in \(region).") }
            if let read = replica["ReplicaProvisionedReadCapacityAutoScalingUpdate"] {
                changes.append((key: key(region, index: nil, read: true), update: read))
            }
            for entry in replica["ReplicaGlobalSecondaryIndexUpdates"]?.array ?? [] {
                let name = try index(entry)
                if let read = entry["ProvisionedReadCapacityAutoScalingUpdate"] {
                    changes.append((key: key(region, index: name, read: true), update: read))
                }
            }
        }
        for change in changes {
            try check(change.update, key: change.key, front: call.front)
        }
        for change in changes {
            try apply(change.update, to: change.key, front: call.front)
        }
        return .json(["TableAutoScalingDescription": try await description(of: table, call: call)])
    }

    // MARK: Changes

    /// Checks one auto scaling update before anything changes.
    static func check(_ update: DynamoDBStandInJSON, key: DynamoDBStandInAutoScaling.TargetKey,
                      front: DynamoDBStandInFront) throws(DynamoDBStandInError) {
        if update["AutoScalingDisabled"]?.bool == true { return }
        let existing = front.replication.withStorage { $0.targets[key] }
        let low = update["MinimumUnits"]?.int ?? existing?.minimum
        let high = update["MaximumUnits"]?.int ?? existing?.maximum
        guard let low, let high else {
            throw invalid("MinimumUnits and MaximumUnits are required to turn on auto scaling of \(key.resourceID)'s \(key.isRead ? "reads" : "writes").")
        }
        guard low >= 1, high >= low else { throw invalid("MinimumUnits (\(low)) must be at least 1 and at most MaximumUnits (\(high)).") }
        if let policy = update["ScalingPolicyUpdate"], DynamoDBStandInMetrics.number(policy["TargetTrackingScalingPolicyConfiguration"]?["TargetValue"]) == nil {
            throw invalid("ScalingPolicyUpdate needs TargetTrackingScalingPolicyConfiguration with TargetValue.")
        }
    }

    /// Makes one checked update: turns auto scaling off (the target and its policies go), or registers the target
    /// with the new limits and puts the policy, named `DynamoDB<Read|Write>CapacityUtilization:<resource>` unless the
    /// update names it.
    static func apply(_ update: DynamoDBStandInJSON, to key: DynamoDBStandInAutoScaling.TargetKey,
                      front: DynamoDBStandInFront) throws(DynamoDBStandInError) {
        if update["AutoScalingDisabled"]?.bool == true {
            DynamoDBStandInAutoScaling.removeTarget(key, front: front)
            return
        }
        let metric = key.isRead ? "DynamoDBReadCapacityUtilization" : "DynamoDBWriteCapacityUtilization"
        do {
            _ = try DynamoDBStandInAutoScaling.saveTarget(key, minimum: update["MinimumUnits"]?.int, maximum: update["MaximumUnits"]?.int,
                                                          roleARN: update["AutoScalingRoleArn"]?.string, suspended: nil, front: front)
            if let policy = update["ScalingPolicyUpdate"] {
                var configuration = policy["TargetTrackingScalingPolicyConfiguration"] ?? [:]
                configuration["PredefinedMetricSpecification"] = ["PredefinedMetricType": .string(metric)]
                let name = policy["PolicyName"]?.string ?? metric + ":" + key.resourceID
                _ = try DynamoDBStandInAutoScaling.savePolicy(.init(target: key, name: name), configuration: configuration, front: front)
            }
        } catch {
            throw invalid(error.message)
        }
    }

    // MARK: Descriptions

    /// The TableAutoScalingDescription of `table`.
    static func description(of table: String, call: DynamoDBStandInCall) async throws(DynamoDBStandInError) -> DynamoDBStandInJSON {
        let own = try await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: call.region)["Table"] ?? [:]
        var entries: [DynamoDBStandInJSON] = []
        for (region, status) in await replicas(of: table, call: call) {
            var described = own
            if region != call.region {
                described = (try? await call.front.local("DescribeTable", ["TableName": .string(table)], account: call.account, region: region))?["Table"] ?? own
            }
            func settings(_ index: String?, read: Bool) -> DynamoDBStandInJSON {
                let key = DynamoDBStandInAutoScaling.TargetKey(account: call.account, region: region,
                                                               resourceID: "table/" + table + (index.map { "/index/" + $0 } ?? ""),
                                                               dimension: "dynamodb:\(index == nil ? "table" : "index"):\(read ? "Read" : "Write")CapacityUnits")
                return Self.settings(of: key, front: call.front)
            }
            let indexes: [DynamoDBStandInJSON] = (described["GlobalSecondaryIndexes"]?.array ?? []).compactMap { index in
                guard let name = index["IndexName"]?.string else { return nil }
                return ["IndexName": .string(name), "IndexStatus": index["IndexStatus"] ?? "ACTIVE",
                        "ProvisionedReadCapacityAutoScalingSettings": settings(name, read: true),
                        "ProvisionedWriteCapacityAutoScalingSettings": settings(name, read: false)]
            }
            entries.append(["RegionName": .string(region), "ReplicaStatus": .string(status), "GlobalSecondaryIndexes": .array(indexes),
                             "ReplicaProvisionedReadCapacityAutoScalingSettings": settings(nil, read: true),
                             "ReplicaProvisionedWriteCapacityAutoScalingSettings": settings(nil, read: false)])
        }
        return ["TableName": .string(table), "TableStatus": own["TableStatus"] ?? "ACTIVE", "Replicas": .array(entries)]
    }

    /// One target's AutoScalingSettingsDescription: its limits, role and policies, or AutoScalingDisabled alone when
    /// it isn't registered.
    static func settings(of key: DynamoDBStandInAutoScaling.TargetKey, front: DynamoDBStandInFront) -> DynamoDBStandInJSON {
        let (target, policies) = front.replication.withStorage { storage in
            (storage.targets[key], storage.policies.values.filter { $0.key.target == key }.sorted { $0.key.name < $1.key.name })
        }
        guard let target else { return ["AutoScalingDisabled": true] }
        return ["MinimumUnits": .number(String(target.minimum)), "MaximumUnits": .number(String(target.maximum)), "AutoScalingDisabled": false,
                "AutoScalingRoleArn": .string(target.roleARN),
                "ScalingPolicies": .array(policies.map { policy in
                    var configuration: DynamoDBStandInJSON = [:]
                    for member in ["DisableScaleIn", "ScaleInCooldown", "ScaleOutCooldown", "TargetValue"] {
                        if let value = policy.configuration[member] { configuration[member] = value }
                    }
                    return ["PolicyName": .string(policy.key.name), "TargetTrackingScalingPolicyConfiguration": configuration]
                })]
    }

    // MARK: Requests

    /// The request's table name, from a name or an ARN.
    static func tableName(_ call: DynamoDBStandInCall) throws(DynamoDBStandInError) -> String {
        let text = try DynamoDBStandInProtection.required("TableName", in: call.body, as: "tableName")
        return DynamoDBStandInRewrite.ARN(text)?.table ?? text
    }

    static func invalid(_ reason: String) -> DynamoDBStandInError {
        validation.error(["reason": reason])
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [settingsRule, validation]

    /// How the settings are read and written.
    static let settingsRule = DynamoDBStandInRule(
        "replica-autoscaling.settings",
        sources: [DynamoDBStandInRules.apiPage("DescribeTableReplicaAutoScaling"), DynamoDBStandInRules.apiPage("UpdateTableReplicaAutoScaling")],
        summary: "DescribeTableReplicaAutoScaling gives each replica's (a table without replicas is its own one replica) and each global "
            + "secondary index's read and write settings from Application Auto Scaling's targets and target tracking policies in that "
            + "region, or AutoScalingDisabled alone where there's no target. UpdateTableReplicaAutoScaling checks every change first, "
            + "sends write updates to every replica's region and read updates to the replica's own, registers targets (a new one needs "
            + "MinimumUnits and MaximumUnits), puts policies named DynamoDB<Read|Write>CapacityUtilization:<resource> unless named, and "
            + "deregisters a target for AutoScalingDisabled.", runSheet: "q28")

    /// An update the stand-in refuses, in its own words.
    static let validation = DynamoDBStandInRule(
        "replica-autoscaling.validation", sources: [DynamoDBStandInRules.apiPage("UpdateTableReplicaAutoScaling")],
        summary: "An update naming an index the table doesn't have or a region it has no replica in, missing limits, limits out of order, or "
            + "a policy without TargetValue is refused with ValidationException in the stand-in's words, before anything changes.",
        code: "ValidationException", message: "{reason}", runSheet: "q28")
}
