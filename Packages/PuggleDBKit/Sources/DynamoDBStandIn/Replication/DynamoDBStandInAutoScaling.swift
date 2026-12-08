import AuroraStandIn
import Foundation

/// Application Auto Scaling for DynamoDB tables and global secondary indexes, over AWS JSON 1.1
/// (`AnyScaleFrontendService.<Action>`): scalable targets, target tracking scaling policies with the four CloudWatch
/// alarms AWS makes for each, and scaling activities.
///
/// The stand-in keeps targets and policies; it doesn't watch the alarms by itself. The control endpoint's
/// `POST /_puggledb/autoscale` plays what the alarms would set off: it works out each policy's capacity from the
/// consumed capacity the metrics recorder has, or sets the capacity a test asks for, changes the table through
/// UpdateTable, and records the scaling activity.
package enum DynamoDBStandInAutoScaling {
    /// The JSON protocol's X-Amz-Target prefix.
    static let targetPrefix = "AnyScaleFrontendService"
    /// The only service namespace the stand-in scales.
    static let namespace = "dynamodb"
    /// The scalable dimensions of DynamoDB, by whether they're an index's and whether they read.
    static let dimensions: Set<String> = ["dynamodb:table:ReadCapacityUnits", "dynamodb:table:WriteCapacityUnits",
                                          "dynamodb:index:ReadCapacityUnits", "dynamodb:index:WriteCapacityUnits"]

    /// One scalable target: an account's table or index in a region, and the dimension that scales.
    package struct TargetKey: Sendable, Hashable, Comparable {
        package var account: String
        package var region: String
        /// "table/Music" or "table/Music/index/GenreIndex".
        package var resourceID: String
        /// "dynamodb:table:ReadCapacityUnits".
        package var dimension: String

        package init(account: String, region: String, resourceID: String, dimension: String) {
            self.account = account
            self.region = region
            self.resourceID = resourceID
            self.dimension = dimension
        }

        package static func < (lhs: TargetKey, rhs: TargetKey) -> Bool {
            (lhs.resourceID, lhs.dimension) < (rhs.resourceID, rhs.dimension)
        }

        /// The table's name.
        package var table: String { resourceID.split(separator: "/").dropFirst().first.map(String.init) ?? "" }
        /// The index's name, for an index's target.
        package var index: String? { resourceID.components(separatedBy: "/index/").dropFirst().first }
        /// Whether it scales reads.
        package var isRead: Bool { dimension.hasSuffix("ReadCapacityUnits") }
    }

    /// A registered scalable target.
    package struct Target: Sendable {
        package var key: TargetKey
        package var minimum: Int
        package var maximum: Int
        package var roleARN: String
        package var arn: String
        package var created: Date
        package var suspended: DynamoDBStandInJSON?
    }

    /// One scaling policy: its target and name.
    package struct PolicyKey: Sendable, Hashable {
        package var target: TargetKey
        package var name: String
    }

    /// A target tracking scaling policy.
    package struct Policy: Sendable {
        package var key: PolicyKey
        package var arn: String
        package var configuration: DynamoDBStandInJSON
        package var alarms: [DynamoDBStandInJSON]
        package var created: Date

        /// The utilization it keeps, in percent.
        var targetValue: Double { DynamoDBStandInMetrics.number(configuration["TargetValue"]) ?? 70 }
        var disablesScaleIn: Bool { configuration["DisableScaleIn"]?.bool ?? false }
    }

    /// A scaling activity.
    package struct Activity: Sendable {
        package var id: String
        package var target: TargetKey
        package var description: String
        package var cause: String
        package var start: Date
        package var end: Date
        package var status: String
        package var message: String

        var json: DynamoDBStandInJSON {
            ["ActivityId": .string(id), "ServiceNamespace": .string(namespace), "ResourceId": .string(target.resourceID),
             "ScalableDimension": .string(target.dimension), "Description": .string(description), "Cause": .string(cause),
             "StartTime": DynamoDBStandInProtection.epoch(start), "EndTime": DynamoDBStandInProtection.epoch(end), "StatusCode": .string(status),
             "StatusMessage": .string(message)]
        }
    }

    // MARK: Answering

    /// The response to an Application Auto Scaling request.
    static func answer(_ call: DynamoDBStandInCall) async -> StandInHTTPServer.Response {
        let target = call.request.header("X-Amz-Target")
        do {
            guard call.prefix == targetPrefix else {
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException", message: "Unknown operation " + (target ?? ""))
            }
            let result: DynamoDBStandInJSON
            switch call.operation {
            case "RegisterScalableTarget": result = try await register(call)
            case "DescribeScalableTargets": result = try describeTargets(call)
            case "DeregisterScalableTarget": result = try deregister(call)
            case "PutScalingPolicy": result = try putPolicy(call)
            case "DescribeScalingPolicies": result = try describePolicies(call)
            case "DeleteScalingPolicy": result = try deletePolicy(call)
            case "DescribeScalingActivities": result = try describeActivities(call)
            default:
                call.front.events.record(.gap(what: "Application Auto Scaling " + call.operation))
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException",
                                                    message: DynamoDBStandInRules.gapSentence("Application Auto Scaling's \(call.operation)"))
            }
            return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "application/x-amz-json-1.1")],
                                              body: result.data)
        } catch let refusal as DynamoDBStandInServiceRefusal {
            return DynamoDBStandInFront.serviceError(code: refusal.code, message: refusal.message, status: refusal.status, target: target,
                                                     requestID: call.requestID)
        } catch {
            return DynamoDBStandInFront.serviceError(code: "InternalServiceException", message: String(describing: error), status: 500, target: target,
                                                     requestID: call.requestID)
        }
    }

    // MARK: Scalable targets

    /// RegisterScalableTarget: a new target, or new limits for one already registered [register].
    static func register(_ call: DynamoDBStandInCall) async throws -> DynamoDBStandInJSON {
        let key = try targetKey(call.body, call: call)
        if call.front.replication.withStorage({ $0.targets[key] }) == nil {
            try await requireResource(key, call: call)
        }
        let target = try saveTarget(key, minimum: call.body["MinCapacity"]?.int, maximum: call.body["MaxCapacity"]?.int,
                                    roleARN: call.body["RoleARN"]?.string, suspended: call.body["SuspendedState"], front: call.front)
        return ["ScalableTargetARN": .string(target.arn)]
    }

    /// Registers `key`, or changes its limits: what isn't given stays as it was; a new target needs both limits.
    static func saveTarget(_ key: TargetKey, minimum: Int?, maximum: Int?, roleARN: String?, suspended: DynamoDBStandInJSON?,
                           front: DynamoDBStandInFront) throws(DynamoDBStandInServiceRefusal) -> Target {
        let state = front.replication
        let date = state.now
        let arnPrefix = "arn:\(DynamoDBStandInHosts.partition(ofRegion: key.region)):application-autoscaling:\(key.region):\(key.account):"
        let fresh = "scalable-target/" + hexID(36)
        let saved = state.withStorage { storage -> Result<Target, DynamoDBStandInServiceRefusal> in
            let existing = storage.targets[key]
            guard existing != nil || (minimum != nil && maximum != nil) else {
                return .failure(refusal(validation, ["reason": "MinCapacity and MaxCapacity are required to register a new scalable target."]))
            }
            let low = minimum ?? existing?.minimum ?? 1
            let high = maximum ?? existing?.maximum ?? 1
            guard low >= 0, high >= low else {
                return .failure(refusal(validation, ["reason": "MinCapacity (\(low)) can't be more than MaxCapacity (\(high))."]))
            }
            let target = Target(key: key, minimum: low, maximum: high, roleARN: roleARN ?? existing?.roleARN ?? serviceLinkedRole(account: key.account),
                                arn: existing?.arn ?? arnPrefix + fresh, created: existing?.created ?? date, suspended: suspended ?? existing?.suspended)
            storage.targets[key] = target
            return .success(target)
        }
        return try saved.get()
    }

    /// Copies `table`'s targets and policies (its own and its indexes') from one region to another, as a new replica
    /// starts with the source's auto scaling.
    static func copyTargets(table: String, account: String, from source: String, to target: String, front: DynamoDBStandInFront) {
        let resource = "table/" + table
        @Sendable func moved(_ text: String) -> String { text.replacingOccurrences(of: ":\(source):", with: ":\(target):") }
        front.replication.withStorage { storage in
            for (key, value) in storage.targets where key.account == account && key.region == source
                && (key.resourceID == resource || key.resourceID.hasPrefix(resource + "/index/")) {
                var copy = value
                copy.key.region = target
                copy.arn = moved(value.arn)
                storage.targets[copy.key] = copy
                for (policyKey, policy) in storage.policies where policyKey.target == key {
                    var copied = policy
                    copied.key.target = copy.key
                    copied.arn = moved(policy.arn)
                    copied.alarms = policy.alarms.map { alarm in
                        var alarm = alarm
                        alarm["AlarmARN"] = alarm["AlarmARN"]?.string.map { .string(moved($0)) }
                        return alarm
                    }
                    storage.policies[copied.key] = copied
                }
            }
        }
    }

    /// Deregisters `key` and its policies; false when it wasn't registered.
    @discardableResult
    static func removeTarget(_ key: TargetKey, front: DynamoDBStandInFront) -> Bool {
        front.replication.withStorage { storage in
            let removed = storage.targets.removeValue(forKey: key)
            if removed != nil { storage.policies = storage.policies.filter { $0.key.target != key } }
            return removed != nil
        }
    }

    /// DescribeScalableTargets: the region's targets, filtered by resource and dimension.
    static func describeTargets(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let filter = try filters(call)
        let targets = call.front.replication.withStorage { Array($0.targets.values) }.filter { filter($0.key) }.sorted { $0.key < $1.key }
        return ["ScalableTargets": .array(targets.map { target in
            var json: DynamoDBStandInJSON = [
                "ServiceNamespace": .string(namespace), "ResourceId": .string(target.key.resourceID), "ScalableDimension": .string(target.key.dimension),
                "MinCapacity": .number(String(target.minimum)), "MaxCapacity": .number(String(target.maximum)), "RoleARN": .string(target.roleARN),
                "CreationTime": DynamoDBStandInProtection.epoch(target.created), "ScalableTargetARN": .string(target.arn),
                "SuspendedState": ["DynamicScalingInSuspended": false, "DynamicScalingOutSuspended": false, "ScheduledScalingSuspended": false],
            ]
            if let suspended = target.suspended?.object {
                for (name, value) in suspended { json["SuspendedState"]?[name] = value }
            }
            return json
        })]
    }

    /// DeregisterScalableTarget: the target and its policies are gone.
    static func deregister(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let key = try targetKey(call.body, call: call)
        guard removeTarget(key, front: call.front) else { throw notRegistered(key) }
        return [:]
    }

    // MARK: Scaling policies

    /// PutScalingPolicy: a target tracking policy on a registered target, with its four alarms [policy].
    static func putPolicy(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let body = call.body
        let key = try targetKey(body, call: call)
        guard let name = body["PolicyName"]?.string, !name.isEmpty else { throw missing("policyName") }
        let type = body["PolicyType"]?.string ?? "StepScaling"
        guard type == "TargetTrackingScaling" else {
            throw refusal(validation, ["reason": "DynamoDB scales only with TargetTrackingScaling policies, not \(type)."])
        }
        guard let configuration = body["TargetTrackingScalingPolicyConfiguration"] else {
            throw missing("targetTrackingScalingPolicyConfiguration")
        }
        guard DynamoDBStandInMetrics.number(configuration["TargetValue"]) != nil else {
            throw missing("targetTrackingScalingPolicyConfiguration.targetValue")
        }
        let expected = key.isRead ? "DynamoDBReadCapacityUtilization" : "DynamoDBWriteCapacityUtilization"
        if let metric = configuration["PredefinedMetricSpecification"]?["PredefinedMetricType"]?.string, metric != expected {
            throw refusal(validation, ["reason": "The predefined metric type \(metric) doesn't go with the scalable dimension \(key.dimension); use \(expected)."])
        } else if configuration["PredefinedMetricSpecification"] == nil, configuration["CustomizedMetricSpecification"] == nil {
            throw refusal(validation, ["reason": "A target tracking policy needs PredefinedMetricSpecification or CustomizedMetricSpecification."])
        }
        let policy = try savePolicy(PolicyKey(target: key, name: name), configuration: configuration, front: call.front)
        return ["PolicyARN": .string(policy.arn), "Alarms": .array(policy.alarms)]
    }

    /// Puts a target tracking policy on a registered target: a new one gets its ARN and four alarms, one put again
    /// keeps them.
    static func savePolicy(_ policyKey: PolicyKey, configuration: DynamoDBStandInJSON,
                           front: DynamoDBStandInFront) throws(DynamoDBStandInServiceRefusal) -> Policy {
        let key = policyKey.target
        let state = front.replication
        let date = state.now
        let partition = DynamoDBStandInHosts.partition(ofRegion: key.region)
        let freshID = UUID().uuidString.lowercased()
        let freshAlarms: [DynamoDBStandInJSON] = ["AlarmHigh", "AlarmLow", "ProvisionedCapacityHigh", "ProvisionedCapacityLow"].map { kind in
            let alarm = "TargetTracking-\(key.resourceID)-\(kind)-\(UUID().uuidString.lowercased())"
            return ["AlarmName": .string(alarm), "AlarmARN": .string("arn:\(partition):cloudwatch:\(key.region):\(key.account):alarm:\(alarm)")]
        }
        let saved = state.withStorage { storage -> Result<Policy, DynamoDBStandInServiceRefusal> in
            guard storage.targets[key] != nil else { return .failure(notRegistered(key)) }
            let existing = storage.policies[policyKey]
            let id = existing.map { String($0.arn.split(separator: ":")[6]) } ?? freshID
            let arn = "arn:\(partition):autoscaling:\(key.region):\(key.account):scalingPolicy:\(id):resource/\(namespace)/\(key.resourceID)"
                + ":policyName/\(policyKey.name)"
            let policy = Policy(key: policyKey, arn: arn, configuration: configuration, alarms: existing?.alarms ?? freshAlarms,
                                created: existing?.created ?? date)
            storage.policies[policyKey] = policy
            return .success(policy)
        }
        return try saved.get()
    }

    /// DescribeScalingPolicies: the region's policies, filtered by name, resource and dimension.
    static func describePolicies(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let filter = try filters(call)
        let names = call.body["PolicyNames"]?.array?.compactMap(\.string)
        let policies = call.front.replication.withStorage { Array($0.policies.values) }
            .filter { policy in filter(policy.key.target) && (names?.contains(policy.key.name) ?? true) }
            .sorted { ($0.key.target, $0.key.name) < ($1.key.target, $1.key.name) }
        return ["ScalingPolicies": .array(policies.map { policy in
            ["PolicyARN": .string(policy.arn), "PolicyName": .string(policy.key.name), "ServiceNamespace": .string(namespace),
             "ResourceId": .string(policy.key.target.resourceID), "ScalableDimension": .string(policy.key.target.dimension),
             "PolicyType": "TargetTrackingScaling", "TargetTrackingScalingPolicyConfiguration": policy.configuration,
             "Alarms": .array(policy.alarms), "CreationTime": DynamoDBStandInProtection.epoch(policy.created)]
        })]
    }

    /// DeleteScalingPolicy: the policy and its alarms are gone.
    static func deletePolicy(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let key = try targetKey(call.body, call: call)
        guard let name = call.body["PolicyName"]?.string else { throw missing("policyName") }
        let removed = call.front.replication.withStorage { $0.policies.removeValue(forKey: PolicyKey(target: key, name: name)) }
        guard removed != nil else {
            throw refusal(policyNotFound, ["namespace": namespace, "resource": key.resourceID, "dimension": key.dimension, "policy": name])
        }
        return [:]
    }

    /// DescribeScalingActivities: the region's activities, newest first.
    static func describeActivities(_ call: DynamoDBStandInCall) throws -> DynamoDBStandInJSON {
        let filter = try filters(call)
        let activities = call.front.replication.withStorage { $0.activities }.filter { filter($0.target) }.reversed()
        return ["ScalingActivities": .array(activities.map(\.json))]
    }

    // MARK: The autoscale control

    /// `POST /_puggledb/autoscale`: plays the alarms of every target that has a policy, or of the targets the body
    /// names (`Account`, `Region`, `ResourceId`, `ScalableDimension`), and with `Capacity` sets that capacity instead.
    /// Replies with the activities it recorded.
    static func control(_ front: DynamoDBStandInFront, _ request: StandInHTTPServer.Request) async -> StandInHTTPServer.Response {
        let body = DynamoDBStandInJSON(data: request.body) ?? [:]
        let capacity = body["Capacity"]?.int
        func matches(_ member: String, _ value: String) -> Bool {
            guard let wanted = body[member]?.string else { return true }
            return wanted == value
        }
        let targets = front.replication.withStorage { Array($0.targets.values) }.filter { target in
            let key = target.key
            return matches("Account", key.account) && matches("Region", key.region) && matches("ResourceId", key.resourceID)
                && matches("ScalableDimension", key.dimension)
        }.sorted { ($0.key.account, $0.key.region, $0.key) < ($1.key.account, $1.key.region, $1.key) }
        var recorded: [DynamoDBStandInJSON] = []
        for target in targets {
            if let activity = await scale(target, to: capacity, front: front) {
                recorded.append(activity.json)
            }
        }
        return DynamoDBStandInFront.controlReply(["activities": .array(recorded)])
    }

    /// Scales one target: to `capacity` when given, else to what its policy's alarms would set off; nil when nothing
    /// changes.
    static func scale(_ target: Target, to capacity: Int?, front: DynamoDBStandInFront) async -> Activity? {
        let key = target.key
        let policy = front.replication.withStorage { storage in storage.policies.values.filter { $0.key.target == key }.min { $0.key.name < $1.key.name } }
        guard capacity != nil || policy != nil else { return nil }
        let description: DynamoDBStandInJSON
        do {
            description = try await front.local("DescribeTable", ["TableName": .string(key.table)], account: key.account, region: key.region)["Table"] ?? [:]
        } catch {
            return nil
        }
        let throughput = key.index.flatMap { index in
            description["GlobalSecondaryIndexes"]?.array?.first { $0["IndexName"]?.string == index }?["ProvisionedThroughput"]
        } ?? description["ProvisionedThroughput"]
        let current = throughput?[key.isRead ? "ReadCapacityUnits" : "WriteCapacityUnits"]?.int ?? 0
        var wanted: Int
        var cause: String
        if let capacity {
            wanted = capacity
            cause = "the stand-in's autoscale control asked for \(capacity)"
        } else if let policy {
            let busiest = { (minutes: Int) -> Double in Self.busiestMinute(of: key, minutes: minutes, front: front) / 60 }
            let ratio = policy.targetValue / 100
            let out = Int((busiest(2) / ratio).rounded(.up))
            let into = Int((busiest(15) / ratio).rounded(.up))
            if out > current {
                wanted = out
                cause = "monitor alarm \(policy.alarms.first?["AlarmName"]?.string ?? "") in state ALARM triggered policy \(policy.key.name)"
            } else if into < current, !policy.disablesScaleIn {
                wanted = into
                cause = "monitor alarm \(policy.alarms.dropFirst().first?["AlarmName"]?.string ?? "") in state ALARM triggered policy \(policy.key.name)"
            } else {
                return nil
            }
        } else {
            return nil
        }
        wanted = min(max(wanted, target.minimum), target.maximum)
        guard wanted != current else { return nil }
        let side = key.isRead ? "read" : "write"
        var units: [String: DynamoDBStandInJSON] = ["ReadCapacityUnits": throughput?["ReadCapacityUnits"] ?? 1,
                                                    "WriteCapacityUnits": throughput?["WriteCapacityUnits"] ?? 1]
        units[key.isRead ? "ReadCapacityUnits" : "WriteCapacityUnits"] = .number(String(wanted))
        var update: DynamoDBStandInJSON = ["TableName": .string(key.table)]
        if let index = key.index {
            update["GlobalSecondaryIndexUpdates"] = [["Update": ["IndexName": .string(index), "ProvisionedThroughput": .object(units)]]]
        } else {
            update["ProvisionedThroughput"] = .object(units)
        }
        let start = front.replication.now
        var status = "Successful"
        var message = "Successfully set \(side) capacity units to \(wanted). Change successfully fulfilled by dynamodb."
        do {
            _ = try await front.local("UpdateTable", update, account: key.account, region: key.region)
        } catch {
            status = "Failed"
            message = "Failed to set \(side) capacity units to \(wanted). Reason: \(error.message ?? error.code)"
        }
        let activity = Activity(id: UUID().uuidString.lowercased(), target: key, description: "Setting \(side) capacity units to \(wanted).",
                                cause: cause, start: start, end: front.replication.now, status: status, message: message)
        front.replication.withStorage { $0.activities.append(activity) }
        return activity
    }

    /// The most capacity a target's table or index consumed in one minute of the last `minutes`.
    static func busiestMinute(of key: TargetKey, minutes: Int, front: DynamoDBStandInFront) -> Double {
        var dimensions = [DynamoDBStandInMetrics.Dimension("TableName", key.table)]
        if let index = key.index { dimensions.append(DynamoDBStandInMetrics.Dimension("GlobalSecondaryIndexName", index)) }
        let metric = DynamoDBStandInMetrics.Key(account: key.account, region: key.region,
                                                name: key.isRead ? "ConsumedReadCapacityUnits" : "ConsumedWriteCapacityUnits", dimensions: dimensions)
        let now = Int64((front.replication.now.timeIntervalSince1970 / 60).rounded(.down)) * 60
        let recorded = front.replication.withStorage { $0.metrics[metric] } ?? [:]
        return recorded.filter { $0.key > now - Int64(minutes) * 60 }.map(\.value.sum).max() ?? 0
    }

    // MARK: Requests

    /// The target a request names, checked: the namespace, the resource and the dimension that goes with it.
    static func targetKey(_ body: DynamoDBStandInJSON, call: DynamoDBStandInCall) throws(DynamoDBStandInServiceRefusal) -> TargetKey {
        guard let space = body["ServiceNamespace"]?.string else { throw missing("serviceNamespace") }
        guard space == namespace else {
            throw DynamoDBStandInServiceRefusal(code: "ValidationException",
                                                message: DynamoDBStandInRules.gapSentence("Application Auto Scaling for the \(space) namespace"))
        }
        guard let resource = body["ResourceId"]?.string else { throw missing("resourceId") }
        guard let dimension = body["ScalableDimension"]?.string else { throw missing("scalableDimension") }
        let parts = resource.split(separator: "/", omittingEmptySubsequences: false)
        let isIndex = parts.count == 4 && parts[0] == "table" && parts[2] == "index" && !parts[3].isEmpty
        guard (parts.count == 2 && parts[0] == "table" && !parts[1].isEmpty) || isIndex else {
            throw refusal(validation, ["reason": "Unsupported resource ID \(resource); DynamoDB's are table/<table> and table/<table>/index/<index>."])
        }
        guard dimensions.contains(dimension), dimension.hasPrefix(isIndex ? "dynamodb:index:" : "dynamodb:table:") else {
            throw refusal(validation, ["reason": "Unsupported scalable dimension \(dimension) for the resource \(resource)."])
        }
        return TargetKey(account: call.account, region: call.region, resourceID: resource, dimension: dimension)
    }

    /// A Describe request's filter on the region's targets: by ResourceIds (or ResourceId) and ScalableDimension.
    static func filters(_ call: DynamoDBStandInCall) throws(DynamoDBStandInServiceRefusal) -> @Sendable (TargetKey) -> Bool {
        guard let space = call.body["ServiceNamespace"]?.string else { throw missing("serviceNamespace") }
        let resources = call.body["ResourceIds"]?.array?.compactMap(\.string) ?? call.body["ResourceId"]?.string.map { [$0] }
        let dimension = call.body["ScalableDimension"]?.string
        let account = call.account
        let region = call.region
        return { key in
            space == namespace && key.account == account && key.region == region && resources.map { $0.contains(key.resourceID) } ?? true
                && dimension.map { $0 == key.dimension } ?? true
        }
    }

    /// Refuses a target whose table or index isn't there.
    static func requireResource(_ key: TargetKey, call: DynamoDBStandInCall) async throws(DynamoDBStandInServiceRefusal) {
        let description: DynamoDBStandInJSON
        do {
            description = try await call.front.local("DescribeTable", ["TableName": .string(key.table)], account: key.account, region: key.region)["Table"] ?? [:]
        } catch {
            throw refusal(validation, ["reason": "The table \(key.table) doesn't exist."])
        }
        if let index = key.index, description["GlobalSecondaryIndexes"]?.array?.contains(where: { $0["IndexName"]?.string == index }) != true {
            throw refusal(validation, ["reason": "The table \(key.table) has no global secondary index \(index)."])
        }
    }

    /// The service-linked role Application Auto Scaling uses for DynamoDB.
    static func serviceLinkedRole(account: String) -> String {
        "arn:aws:iam::\(account):role/aws-service-role/dynamodb.application-autoscaling.amazonaws.com/AWSServiceRoleForApplicationAutoScaling_DynamoDBTable"
    }

    /// `count` random hex digits.
    static func hexID(_ count: Int) -> String {
        String((0..<count).map { _ in "0123456789abcdef".randomElement() ?? "0" })
    }

    static func missing(_ member: String) -> DynamoDBStandInServiceRefusal {
        refusal(validationNull, ["member": member])
    }

    static func notRegistered(_ key: TargetKey) -> DynamoDBStandInServiceRefusal {
        refusal(notFound, ["namespace": namespace, "resource": key.resourceID, "dimension": key.dimension])
    }

    static func refusal(_ rule: DynamoDBStandInRule, _ values: [String: String]) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: rule.code ?? "ValidationException", message: rule.message(values), status: rule.status)
    }

    // MARK: Rules

    /// This file's rules.
    static let rules: [DynamoDBStandInRule] = [targets, policies, activities, validation, validationNull, notFound, policyNotFound]

    static func apiPage(_ action: String) -> String {
        "https://docs.aws.amazon.com/autoscaling/application/APIReference/API_\(action).html"
    }

    static let dynamoDBPage = "https://docs.aws.amazon.com/autoscaling/application/userguide/services-that-can-integrate-dynamodb.html"
    static let namespaceName = "com.amazonaws.applicationautoscaling"

    /// Scalable targets.
    static let targets = DynamoDBStandInRule(
        "autoscaling.targets", sources: [apiPage("RegisterScalableTarget"), apiPage("DescribeScalableTargets"), apiPage("DeregisterScalableTarget"), dynamoDBPage],
        summary: "RegisterScalableTarget takes the dynamodb namespace's table/<t> and table/<t>/index/<i> with the dimension that goes with "
            + "each, needs MinCapacity and MaxCapacity the first time and an existing table or index, and answers a ScalableTargetARN "
            + "(scalable-target/ and 36 hex digits); a target registered again keeps what isn't given. RoleARN defaults to the "
            + "AWSServiceRoleForApplicationAutoScaling_DynamoDBTable service-linked role. Deregistering removes the target's policies. "
            + "Registering doesn't scale a table outside the new limits; the autoscale control does.", runSheet: "q28")

    /// Scaling policies.
    static let policies = DynamoDBStandInRule(
        "autoscaling.policies", sources: [apiPage("PutScalingPolicy"), apiPage("DescribeScalingPolicies"), apiPage("DeleteScalingPolicy"), dynamoDBPage],
        summary: "PutScalingPolicy takes TargetTrackingScaling policies on a registered target with the predefined metric that goes with its "
            + "dimension, and answers a PolicyARN (arn:aws:autoscaling:R:A:scalingPolicy:<uuid>:resource/dynamodb/<resource>:policyName/<name>) "
            + "and four alarms named TargetTracking-<resource>-AlarmHigh-, -AlarmLow-, -ProvisionedCapacityHigh- and "
            + "-ProvisionedCapacityLow- with a UUID; putting it again keeps its ARN and alarms.", runSheet: "q28")

    /// What the autoscale control plays.
    static let activities = DynamoDBStandInRule(
        "autoscaling.activities", sources: [apiPage("DescribeScalingActivities"), DynamoDBStandInRules.guidePage("AutoScaling")],
        summary: "The control endpoint's POST autoscale plays the alarms: a policy scales out to the busiest of the last 2 minutes' consumed "
            + "capacity per second over its TargetValue, and in (unless DisableScaleIn) to the busiest of the last 15 minutes', within the "
            + "target's limits and with no cooldowns; with Capacity it sets that. The change goes through UpdateTable and is recorded as "
            + "an activity (\"Setting read capacity units to N.\", Successful or Failed); DescribeScalingActivities lists them newest first.",
        runSheet: "q28")

    /// A request that breaks a rule of Application Auto Scaling's, in the stand-in's words.
    static let validation = DynamoDBStandInRule(
        "autoscaling.validation", sources: [apiPage("RegisterScalableTarget"), apiPage("PutScalingPolicy")],
        summary: "A bad resource ID or dimension, missing limits on a new target, limits out of order, a missing table or index, or a policy "
            + "that isn't target tracking with the right metric is refused with ValidationException in the stand-in's words; another "
            + "service namespace gets the stand-in's gap sentence.",
        code: "ValidationException", namespace: namespaceName, message: "{reason}", runSheet: "q28")

    /// A missing member, in the words AWS's request validation uses.
    static let validationNull = DynamoDBStandInRule(
        "autoscaling.validation-null", sources: [apiPage("RegisterScalableTarget")],
        summary: "A missing required member is refused with ValidationException in the words AWS's request validation uses.",
        code: "ValidationException", namespace: namespaceName,
        message: "1 validation error detected: Value null at '{member}' failed to satisfy constraint: Member must not be null", runSheet: "q28")

    /// A target that isn't registered.
    static let notFound = DynamoDBStandInRule(
        "autoscaling.not-found", sources: [apiPage("DeregisterScalableTarget"), apiPage("PutScalingPolicy")],
        summary: "Deregistering, or putting a policy on, a target that isn't registered is refused with ObjectNotFoundException.",
        code: "ObjectNotFoundException", namespace: namespaceName,
        message: "No scalable target registered for service namespace: {namespace}, resource ID: {resource}, scalable dimension: {dimension}",
        runSheet: "q28")

    /// A policy that isn't there.
    static let policyNotFound = DynamoDBStandInRule(
        "autoscaling.policy-not-found", sources: [apiPage("DeleteScalingPolicy")],
        summary: "Deleting a policy that isn't there is refused with ObjectNotFoundException.",
        code: "ObjectNotFoundException", namespace: namespaceName,
        message: "No scaling policy found for service namespace: {namespace}, resource ID: {resource}, scalable dimension: {dimension}, "
            + "policy name: {policy}", runSheet: "q28")
}

/// A refusal in another service's shape: its code, words and status.
package struct DynamoDBStandInServiceRefusal: Error, Sendable {
    package var code: String
    package var message: String
    package var status: Int

    package init(code: String, message: String, status: Int = 400) {
        self.code = code
        self.message = message
        self.status = status
    }
}
