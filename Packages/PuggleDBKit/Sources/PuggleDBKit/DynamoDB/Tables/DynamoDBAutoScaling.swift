import Foundation

/// One side of a provisioned table's or global index's capacity that Application Auto Scaling can scale: its reads or
/// its writes. Application Auto Scaling knows it by `ServiceNamespace` "dynamodb", a resource ID ("table/orders",
/// "table/orders/index/by-status") and a scalable dimension ("dynamodb:table:ReadCapacityUnits").
public struct DynamoDBScalingTarget: Hashable, Sendable {
    public var table: String
    /// The global index; nil for the table itself.
    public var index: String?
    public var isRead: Bool

    public init(table: String, index: String? = nil, isRead: Bool) {
        self.table = table
        self.index = index
        self.isRead = isRead
    }

    public var resourceID: String { "table/" + table + (index.map { "/index/" + $0 } ?? "") }

    public var scalableDimension: String {
        "dynamodb:" + (index == nil ? "table" : "index") + ":" + (isRead ? "ReadCapacityUnits" : "WriteCapacityUnits")
    }

    /// The metric its target tracking policy follows.
    public var predefinedMetric: String { isRead ? "DynamoDBReadCapacityUtilization" : "DynamoDBWriteCapacityUtilization" }

    /// The name PuggleDB gives its policy: the metric and the resource, "DynamoDBReadCapacityUtilization:table/orders".
    public var policyName: String { predefinedMetric + ":" + resourceID }

    /// "reads of “orders”", "writes of the index “by-status”".
    public var words: String {
        (isRead ? "reads" : "writes") + " of " + (index.map { "the index “\($0)”" } ?? "“\(table)”")
    }

    /// The table's or index's targets: reads and writes.
    public static func pair(table: String, index: String? = nil) -> [DynamoDBScalingTarget] {
        [DynamoDBScalingTarget(table: table, index: index, isRead: true), DynamoDBScalingTarget(table: table, index: index, isRead: false)]
    }

    init?(resourceID: String, dimension: String) {
        let parts = resourceID.components(separatedBy: "/")
        guard parts.count >= 2, parts[0] == "table" else { return nil }
        table = parts[1]
        index = parts.count >= 4 && parts[2] == "index" ? parts[3] : nil
        isRead = dimension.hasSuffix("ReadCapacityUnits")
    }
}

/// Auto scaling of one target: its range of capacity units and the utilization (20 to 90 percent) it keeps.
public struct DynamoDBAutoScalingSetting: Hashable, Sendable {
    public var minimum: Int
    public var maximum: Int
    /// The consumed share of provisioned capacity it aims for, in percent: 70 is DynamoDB's recommendation.
    public var targetUtilization: Double
    /// Scale out only, never in.
    public var disablesScaleIn: Bool
    /// Seconds to wait after scaling in or out before scaling again; nil for Application Auto Scaling's 0.
    public var scaleInCooldown: Int?
    public var scaleOutCooldown: Int?
    /// The policy's name, as read; PuggleDB names a new one `DynamoDBScalingTarget.policyName`.
    public var policyName: String?

    public init(minimum: Int, maximum: Int, targetUtilization: Double = 70, disablesScaleIn: Bool = false, scaleInCooldown: Int? = nil,
                scaleOutCooldown: Int? = nil, policyName: String? = nil) {
        self.minimum = minimum
        self.maximum = maximum
        self.targetUtilization = targetUtilization
        self.disablesScaleIn = disablesScaleIn
        self.scaleInCooldown = scaleInCooldown
        self.scaleOutCooldown = scaleOutCooldown
        self.policyName = policyName
    }

    /// Why it wouldn't work: a minimum under 1, a maximum under the minimum, a target outside DynamoDB's 20 to 90
    /// percent, a negative cooldown; and over the table's quota from DescribeLimits, when it's known.
    public func problems(tableMaximum: Int? = nil) -> [String] {
        var problems: [String] = []
        if minimum < 1 { problems.append("The minimum is at least 1 capacity unit.") }
        if maximum < minimum { problems.append("The maximum is at least the minimum.") }
        if let tableMaximum, maximum > tableMaximum {
            problems.append("The maximum is over the account’s \(tableMaximum.formatted()) capacity units a table can have in this region.")
        }
        if !(20...90).contains(targetUtilization) { problems.append("DynamoDB’s target utilization is 20 to 90 percent.") }
        if [scaleInCooldown, scaleOutCooldown].contains(where: { ($0 ?? 0) < 0 }) { problems.append("A cooldown is 0 seconds or more.") }
        return problems
    }
}

/// A scaling activity Application Auto Scaling records (the last six weeks): "Setting write capacity units to 10."
public struct DynamoDBScalingActivity: Hashable, Sendable {
    public var target: DynamoDBScalingTarget?
    public var description: String
    public var cause: String
    /// "Pending", "InProgress", "Successful", "Overridden", "Unfulfilled", "Failed".
    public var status: String
    public var statusMessage: String?
    public var start: Date?
    public var end: Date?
}

/// Reading and changing a table's auto scaling with Application Auto Scaling (AWS JSON 1.1,
/// `AnyScaleFrontendService`): a scalable target per side (reads, writes) of the table and of each global index, with
/// one target tracking policy each. DescribeTable says nothing about auto scaling; deleting a table leaves its targets
/// behind. The first target in an account makes the service-linked role
/// `AWSServiceRoleForApplicationAutoScaling_DynamoDBTable`.
public enum DynamoDBAutoScaling {
    /// The service namespace for DynamoDB.
    static let namespace = "dynamodb"

    /// Each target's auto scaling, for the table and the global indexes named; a target without auto scaling is left out.
    /// A target with several policies (made elsewhere) gives the first target tracking one.
    public static func read(table: String, indexes: [String] = [], client: DynamoDBClient) async throws -> [DynamoDBScalingTarget: DynamoDBAutoScalingSetting] {
        let resources = ["table/" + table] + indexes.map { "table/\(table)/index/\($0)" }
        var ranges: [DynamoDBScalingTarget: (Int, Int)] = [:]
        for chunk in stride(from: 0, to: resources.count, by: 50).map({ Array(resources[$0..<min($0 + 50, resources.count)]) }) {
            var token: String?
            repeat {
                let page = try await client.send(DynamoDBDescribeScalableTargetsRequest(resourceIDs: chunk, nextToken: token))
                for target in page.targets { ranges[target.target] = (target.minimum, target.maximum) }
                token = page.nextToken
            } while token != nil
        }
        var settings: [DynamoDBScalingTarget: DynamoDBAutoScalingSetting] = [:]
        for (target, range) in ranges {
            settings[target] = DynamoDBAutoScalingSetting(minimum: range.0, maximum: range.1)
        }
        for resource in Set(ranges.keys.map(\.resourceID)).sorted() {
            var token: String?
            repeat {
                let page = try await client.send(DynamoDBDescribeScalingPoliciesRequest(resourceID: resource, nextToken: token))
                for policy in page.policies {
                    guard var setting = settings[policy.target], setting.policyName == nil else { continue }
                    setting.policyName = policy.name
                    setting.targetUtilization = policy.targetValue ?? setting.targetUtilization
                    setting.disablesScaleIn = policy.disablesScaleIn
                    setting.scaleInCooldown = policy.scaleInCooldown
                    setting.scaleOutCooldown = policy.scaleOutCooldown
                    settings[policy.target] = setting
                }
                token = page.nextToken
            } while token != nil
        }
        return settings
    }

    /// Turns auto scaling on for a target, or changes it: registers the target with its range, then puts its target
    /// tracking policy (by the name it has, else PuggleDB's).
    public static func apply(_ setting: DynamoDBAutoScalingSetting, to target: DynamoDBScalingTarget, client: DynamoDBClient) async throws {
        _ = try await client.send(DynamoDBRegisterScalableTargetRequest(target: target, minimum: setting.minimum, maximum: setting.maximum))
        _ = try await client.send(DynamoDBPutScalingPolicyRequest(target: target, setting: setting))
    }

    /// Turns auto scaling off for a target: deregistering it deletes its policies and their alarms. The capacity stays
    /// where it is.
    public static func remove(_ target: DynamoDBScalingTarget, client: DynamoDBClient) async throws {
        do {
            _ = try await client.send(DynamoDBDeregisterScalableTargetRequest(target: target))
        } catch let error as DynamoDBError where error.code == "ObjectNotFoundException" {
            // Already gone.
        }
    }
}

// MARK: Requests

/// RegisterScalableTarget: a table's or index's reads or writes scaled between a minimum and a maximum.
public struct DynamoDBRegisterScalableTargetRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "RegisterScalableTarget"

    public var target: DynamoDBScalingTarget
    public var minimum: Int
    public var maximum: Int

    public init(target: DynamoDBScalingTarget, minimum: Int, maximum: Int) {
        self.target = target
        self.minimum = minimum
        self.maximum = maximum
    }

    public var isWrite: Bool { true }
    /// Registering again with the same range changes nothing.
    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceId", target.resourceID)
        object.set("ScalableDimension", target.scalableDimension)
        object.set("MinCapacity", minimum)
        object.set("MaxCapacity", maximum)
        return object.data
    }

    public static func response(from data: Data) throws -> String? {
        try DynamoDBWire.object(data, operation: operation, service: service).wireMember("ScalableTargetARN")?.wireString
    }
}

/// PutScalingPolicy: a target tracking policy that keeps the target's utilization near a percentage.
public struct DynamoDBPutScalingPolicyRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "PutScalingPolicy"

    public var target: DynamoDBScalingTarget
    public var setting: DynamoDBAutoScalingSetting

    public init(target: DynamoDBScalingTarget, setting: DynamoDBAutoScalingSetting) {
        self.target = target
        self.setting = setting
    }

    public var isWrite: Bool { true }
    /// A policy is put by name: putting it again leaves the same policy.
    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var metric = DynamoDBWireObject()
        metric.set("PredefinedMetricType", target.predefinedMetric)
        var configuration = DynamoDBWireObject()
        configuration.set("TargetValue", RelationalJSONValue.number(DynamoDBAutoScalingText.number(setting.targetUtilization)))
        configuration.set("PredefinedMetricSpecification", metric.json)
        configuration.set("ScaleInCooldown", setting.scaleInCooldown)
        configuration.set("ScaleOutCooldown", setting.scaleOutCooldown)
        if setting.disablesScaleIn { configuration.set("DisableScaleIn", true) }
        var object = DynamoDBWireObject()
        object.set("PolicyName", setting.policyName ?? target.policyName)
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceId", target.resourceID)
        object.set("ScalableDimension", target.scalableDimension)
        object.set("PolicyType", "TargetTrackingScaling")
        object.set("TargetTrackingScalingPolicyConfiguration", configuration.json)
        return object.data
    }

    /// The policy's ARN.
    public static func response(from data: Data) throws -> String? {
        try DynamoDBWire.object(data, operation: operation, service: service).wireMember("PolicyARN")?.wireString
    }
}

/// DeregisterScalableTarget: auto scaling off for a target, with its policies and alarms.
public struct DynamoDBDeregisterScalableTargetRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "DeregisterScalableTarget"

    public var target: DynamoDBScalingTarget

    public init(target: DynamoDBScalingTarget) {
        self.target = target
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceId", target.resourceID)
        object.set("ScalableDimension", target.scalableDimension)
        return object.data
    }

    public static func response(from data: Data) throws {}
}

/// A scalable target as DescribeScalableTargets lists it.
public struct DynamoDBScalableTargetDescription: Hashable, Sendable {
    public var target: DynamoDBScalingTarget
    public var minimum: Int
    public var maximum: Int
}

/// A page of DescribeScalableTargets.
public struct DynamoDBScalableTargetPage: Hashable, Sendable {
    public var targets: [DynamoDBScalableTargetDescription]
    public var nextToken: String?
}

/// DescribeScalableTargets: the targets registered for up to 50 resources.
public struct DynamoDBDescribeScalableTargetsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "DescribeScalableTargets"

    public var resourceIDs: [String]
    public var nextToken: String?

    public init(resourceIDs: [String], nextToken: String? = nil) {
        self.resourceIDs = resourceIDs
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceIds", .array(resourceIDs.map { .string($0) }))
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBScalableTargetPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let targets = (json.wireMember("ScalableTargets")?.wireArray ?? []).compactMap { entry -> DynamoDBScalableTargetDescription? in
            guard let resource = entry.wireMember("ResourceId")?.wireString, let dimension = entry.wireMember("ScalableDimension")?.wireString,
                  let target = DynamoDBScalingTarget(resourceID: resource, dimension: dimension) else { return nil }
            return DynamoDBScalableTargetDescription(target: target, minimum: entry.wireMember("MinCapacity")?.wireInt ?? 1,
                                                     maximum: entry.wireMember("MaxCapacity")?.wireInt ?? 1)
        }
        return DynamoDBScalableTargetPage(targets: targets, nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A scaling policy as DescribeScalingPolicies lists it (target tracking ones).
public struct DynamoDBScalingPolicyDescription: Hashable, Sendable {
    public var name: String
    public var target: DynamoDBScalingTarget
    public var targetValue: Double?
    public var disablesScaleIn: Bool
    public var scaleInCooldown: Int?
    public var scaleOutCooldown: Int?
    /// The CloudWatch alarms Application Auto Scaling made for it (never change them).
    public var alarmNames: [String]
}

/// A page of DescribeScalingPolicies.
public struct DynamoDBScalingPolicyPage: Hashable, Sendable {
    public var policies: [DynamoDBScalingPolicyDescription]
    public var nextToken: String?
}

/// DescribeScalingPolicies: a resource's target tracking policies.
public struct DynamoDBDescribeScalingPoliciesRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "DescribeScalingPolicies"

    public var resourceID: String
    public var nextToken: String?

    public init(resourceID: String, nextToken: String? = nil) {
        self.resourceID = resourceID
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceId", resourceID)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBScalingPolicyPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let policies = (json.wireMember("ScalingPolicies")?.wireArray ?? []).compactMap { entry -> DynamoDBScalingPolicyDescription? in
            guard entry.wireMember("PolicyType")?.wireString ?? "TargetTrackingScaling" == "TargetTrackingScaling",
                  let resource = entry.wireMember("ResourceId")?.wireString, let dimension = entry.wireMember("ScalableDimension")?.wireString,
                  let target = DynamoDBScalingTarget(resourceID: resource, dimension: dimension) else { return nil }
            let configuration = entry.wireMember("TargetTrackingScalingPolicyConfiguration")
            return DynamoDBScalingPolicyDescription(name: entry.wireMember("PolicyName")?.wireString ?? "", target: target,
                                                    targetValue: configuration?.wireMember("TargetValue")?.wireDouble,
                                                    disablesScaleIn: configuration?.wireMember("DisableScaleIn")?.wireBool ?? false,
                                                    scaleInCooldown: configuration?.wireMember("ScaleInCooldown")?.wireInt,
                                                    scaleOutCooldown: configuration?.wireMember("ScaleOutCooldown")?.wireInt,
                                                    alarmNames: (entry.wireMember("Alarms")?.wireArray ?? []).compactMap { $0.wireMember("AlarmName")?.wireString })
        }
        return DynamoDBScalingPolicyPage(policies: policies, nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// DescribeScalingActivities: what auto scaling did to a resource lately, newest first.
public struct DynamoDBDescribeScalingActivitiesRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.applicationAutoScaling
    public static let operation = "DescribeScalingActivities"

    public var resourceID: String
    public var maxResults: Int

    public init(resourceID: String, maxResults: Int = 20) {
        self.resourceID = resourceID
        self.maxResults = maxResults
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ServiceNamespace", DynamoDBAutoScaling.namespace)
        object.set("ResourceId", resourceID)
        object.set("MaxResults", maxResults)
        return object.data
    }

    public static func response(from data: Data) throws -> [DynamoDBScalingActivity] {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return (json.wireMember("ScalingActivities")?.wireArray ?? []).map { entry in
            DynamoDBScalingActivity(target: DynamoDBScalingTarget(resourceID: entry.wireMember("ResourceId")?.wireString ?? "",
                                                                  dimension: entry.wireMember("ScalableDimension")?.wireString ?? ""),
                                    description: entry.wireMember("Description")?.wireString ?? "", cause: entry.wireMember("Cause")?.wireString ?? "",
                                    status: entry.wireMember("StatusCode")?.wireString ?? "", statusMessage: entry.wireMember("StatusMessage")?.wireString,
                                    start: entry.wireMember("StartTime")?.wireDate, end: entry.wireMember("EndTime")?.wireDate)
        }
    }
}

enum DynamoDBAutoScalingText {
    /// A percentage as JSON number text: "70", "72.5".
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
    }
}
