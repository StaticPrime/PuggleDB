import AuroraStandIn
import Foundation
import PuggleDBKit

/// DAX's management API (JSON 1.1, X-Amz-Target `AmazonDAXV3.<operation>`, signing name `dax`) for the DAX front's
/// clusters, which are the configuration's account's in its region: another account or region has none.
///
/// It answers DescribeClusters, DescribeParameterGroups, DescribeParameters, DescribeSubnetGroups, DescribeEvents,
/// ListTags, TagResource, UntagResource, IncreaseReplicationFactor, DecreaseReplicationFactor and RebootNode, with
/// DAX's faults (ClusterNotFoundFault, NodeNotFoundFault, InvalidClusterStateFault, InvalidParameterValueException…).
/// The rest (making, changing and deleting clusters, parameter and subnet groups) is a gap: refused with the gap
/// sentence and recorded.
enum DynamoDBStandInDAXManagement {
    /// The X-Amz-Target prefix.
    static let targetPrefix = "AmazonDAXV3"
    /// The one parameter group.
    static let parameterGroup = "default.dax1.0"
    /// The one subnet group.
    static let subnetGroup = "default"

    static func answer(_ call: DynamoDBStandInCall) async -> StandInHTTPServer.Response {
        let target = call.request.header("X-Amz-Target")
        do {
            guard call.prefix == targetPrefix else {
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException", message: "Unknown operation " + (target ?? ""))
            }
            let clusters = call.front.state(DynamoDBStandInDAXState.self).clusters.filter { $0.account == call.account && $0.region == call.region }
            let result: DynamoDBStandInJSON
            switch call.operation {
            case "DescribeClusters": result = try describeClusters(call.body, clusters: clusters)
            case "DescribeParameterGroups": result = try describeParameterGroups(call.body)
            case "DescribeParameters": result = try describeParameters(call.body)
            case "DescribeSubnetGroups": result = try describeSubnetGroups(call.body, region: call.region)
            case "DescribeEvents": result = describeEvents(call.body, clusters: clusters)
            case "ListTags": result = try listTags(call.body, clusters: clusters)
            case "TagResource": result = try tagResource(call.body, clusters: clusters)
            case "UntagResource": result = try untagResource(call.body, clusters: clusters)
            case "IncreaseReplicationFactor":
                let cluster = try named(call.body["ClusterName"]?.string, in: clusters)
                try cluster.increase(to: try replicationFactor(call.body), zones: (call.body["AvailabilityZones"]?.array ?? []).compactMap(\.string))
                result = ["Cluster": describe(cluster)]
            case "DecreaseReplicationFactor":
                let cluster = try named(call.body["ClusterName"]?.string, in: clusters)
                try cluster.decrease(to: try replicationFactor(call.body), removing: (call.body["NodeIdsToRemove"]?.array ?? []).compactMap(\.string))
                result = ["Cluster": describe(cluster)]
            case "RebootNode":
                let cluster = try named(call.body["ClusterName"]?.string, in: clusters)
                guard let node = call.body["NodeId"]?.string, !node.isEmpty else { throw missing("NodeId") }
                try cluster.reboot(node)
                result = ["Cluster": describe(cluster)]
            default:
                call.front.events.record(.gap(what: "DAX " + call.operation))
                throw DynamoDBStandInServiceRefusal(code: "UnknownOperationException", message: DynamoDBStandInRules.gapSentence("DAX's \(call.operation)"))
            }
            return StandInHTTPServer.Response(status: 200, headers: [("x-amzn-RequestId", call.requestID), ("Content-Type", "application/x-amz-json-1.1")],
                                              body: result.data)
        } catch let refusal as DynamoDBStandInServiceRefusal {
            return DynamoDBStandInFront.serviceError(code: refusal.code, message: refusal.message, status: refusal.status, target: target,
                                                     requestID: call.requestID)
        } catch {
            return DynamoDBStandInFront.serviceError(code: "InternalFailure", message: String(describing: error), status: 500, target: target,
                                                     requestID: call.requestID)
        }
    }

    // MARK: Clusters

    static func describeClusters(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInJSON {
        let names = (body["ClusterNames"]?.array ?? []).compactMap(\.string)
        var chosen = clusters
        if !names.isEmpty {
            chosen = try names.map { try named($0, in: clusters) }
        }
        let (page, next) = try paged(chosen, body: body)
        var result: DynamoDBStandInJSON = ["Clusters": .array(page.map(describe))]
        if let next { result["NextToken"] = .string(next) }
        return result
    }

    /// A cluster as DescribeClusters describes it.
    static func describe(_ cluster: DynamoDBStandInDAXCluster) -> DynamoDBStandInJSON {
        let now = cluster.description
        let port = cluster.port
        let nodes: [DynamoDBStandInJSON] = now.nodes.map { entry in
            var node: DynamoDBStandInJSON = [
                "NodeId": .string(entry.node.id), "NodeCreateTime": time(entry.node.createdAt), "AvailabilityZone": .string(entry.node.zone),
                "NodeStatus": .string(entry.node.status), "ParameterGroupStatus": "in-sync",
            ]
            if let nodePort = entry.port {
                node["Endpoint"] = ["Address": .string(DynamoDBStandInDAXCluster.hostname(entry.node.id)), "Port": .number(String(nodePort))]
            }
            return node
        }
        let active = now.nodes.filter { $0.node.status == "available" }.count
        var described: DynamoDBStandInJSON = [
            "ClusterName": .string(cluster.name), "Description": .string(cluster.usesTLS ? "PuggleDB's DAX cluster with TLS" : "PuggleDB's DAX cluster"),
            "ClusterArn": .string(cluster.arn), "TotalNodes": .number(String(now.target ?? now.nodes.count)), "ActiveNodes": .number(String(active)),
            "NodeType": "dax.t3.small", "Status": .string(now.status),
            "ClusterDiscoveryEndpoint": ["Address": "127.0.0.1", "Port": .number(String(port)), "URL": .string(cluster.endpoint)],
            "Nodes": .array(nodes), "PreferredMaintenanceWindow": "sun:05:00-sun:06:00", "SubnetGroup": .string(subnetGroup),
            "SecurityGroups": [["SecurityGroupIdentifier": "sg-0puggledbdax00001", "Status": "active"]],
            "IamRoleArn": .string("arn:aws:iam::\(cluster.account):role/puggledb-dax"),
            "ParameterGroup": ["ParameterGroupName": .string(parameterGroup), "ParameterApplyStatus": "in-sync", "NodeIdsToReboot": []],
            "SSEDescription": ["Status": "ENABLED"], "ClusterEndpointEncryptionType": .string(cluster.usesTLS ? "TLS" : "NONE"), "NetworkType": "ipv4",
        ]
        if !now.toRemove.isEmpty { described["NodeIdsToRemove"] = .array(now.toRemove.map { .string($0) }) }
        return described
    }

    /// The cluster named `name`; ClusterNotFoundFault when there's none.
    static func named(_ name: String?, in clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInDAXCluster {
        guard let name, !name.isEmpty else { throw missing("ClusterName") }
        guard let cluster = clusters.first(where: { $0.name == name }) else {
            throw DynamoDBStandInServiceRefusal(code: "ClusterNotFoundFault", message: "Cluster \(name) not found.")
        }
        return cluster
    }

    static func replicationFactor(_ body: DynamoDBStandInJSON) throws -> Int {
        guard let count = body["NewReplicationFactor"]?.int else { throw missing("NewReplicationFactor") }
        return count
    }

    // MARK: Settings

    static func describeParameterGroups(_ body: DynamoDBStandInJSON) throws -> DynamoDBStandInJSON {
        let names = (body["ParameterGroupNames"]?.array ?? []).compactMap(\.string)
        if let unknown = names.first(where: { $0 != parameterGroup }) {
            throw DynamoDBStandInServiceRefusal(code: "ParameterGroupNotFoundFault", message: "Parameter group \(unknown) not found.")
        }
        return ["ParameterGroups": [["ParameterGroupName": .string(parameterGroup), "Description": "Default parameter group for dax1.0"]]]
    }

    static func describeParameters(_ body: DynamoDBStandInJSON) throws -> DynamoDBStandInJSON {
        guard let name = body["ParameterGroupName"]?.string, !name.isEmpty else { throw missing("ParameterGroupName") }
        guard name == parameterGroup else {
            throw DynamoDBStandInServiceRefusal(code: "ParameterGroupNotFoundFault", message: "Parameter group \(name) not found.")
        }
        func parameter(_ name: String, _ value: String, _ description: String) -> DynamoDBStandInJSON {
            ["ParameterName": .string(name), "ParameterType": "DEFAULT", "ParameterValue": .string(value), "Description": .string(description),
             "Source": "system", "DataType": "integer", "AllowedValues": "0-", "IsModifiable": "TRUE", "ChangeType": "IMMEDIATE"]
        }
        let parameters: [DynamoDBStandInJSON] = [
            parameter("query-ttl-millis", "300000", "Duration in milliseconds for queries to remain cached"),
            parameter("record-ttl-millis", "300000", "Duration in milliseconds for records to remain valid in cache"),
        ]
        if let source = body["Source"]?.string, source != "system" { return ["Parameters": []] }
        return ["Parameters": .array(parameters)]
    }

    static func describeSubnetGroups(_ body: DynamoDBStandInJSON, region: String) throws -> DynamoDBStandInJSON {
        let names = (body["SubnetGroupNames"]?.array ?? []).compactMap(\.string)
        if let unknown = names.first(where: { $0 != subnetGroup }) {
            throw DynamoDBStandInServiceRefusal(code: "SubnetGroupNotFoundFault", message: "Subnet group \(unknown) not found.")
        }
        let subnets: [DynamoDBStandInJSON] = ["a", "b", "c"].map { zone in
            ["SubnetIdentifier": .string("subnet-0puggledbdax0000" + zone), "SubnetAvailabilityZone": .string(region + zone)]
        }
        return ["SubnetGroups": [["SubnetGroupName": .string(subnetGroup), "Description": "Default subnet group", "VpcId": "vpc-0puggledbdax00001",
                                  "Subnets": .array(subnets)]]]
    }

    // MARK: Events

    static func describeEvents(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) -> DynamoDBStandInJSON {
        let now = Date()
        let sourceName = body["SourceName"]?.string
        let sourceType = body["SourceType"]?.string
        let end = seconds(body["EndTime"]).map(Date.init(timeIntervalSince1970:)) ?? now
        let start = seconds(body["StartTime"]).map(Date.init(timeIntervalSince1970:))
            ?? end.addingTimeInterval(-60 * Double(body["Duration"]?.int ?? 60))
        var events: [(date: Date, source: String, message: String)] = []
        if sourceType == nil || sourceType == "CLUSTER" {
            for cluster in clusters where sourceName == nil || sourceName == cluster.name {
                events += cluster.recordedEvents.filter { $0.date >= start && $0.date <= end }.map { ($0.date, cluster.name, $0.message) }
            }
        }
        events.sort { $0.date > $1.date }
        let limit = max(1, min(body["MaxResults"]?.int ?? 100, 100))
        let offset = body["NextToken"]?.string.flatMap(Int.init) ?? 0
        let page = events.dropFirst(offset).prefix(limit)
        var result: DynamoDBStandInJSON = ["Events": .array(page.map { event in
            ["SourceName": .string(event.source), "SourceType": "CLUSTER", "Message": .string(event.message), "Date": time(event.date)]
        })]
        if offset + page.count < events.count { result["NextToken"] = .string(String(offset + page.count)) }
        return result
    }

    // MARK: Tags

    static func listTags(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInJSON {
        let cluster = try tagged(body, clusters: clusters)
        return ["Tags": tagList(cluster.tags)]
    }

    static func tagResource(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInJSON {
        let cluster = try tagged(body, clusters: clusters)
        let tags = (body["Tags"]?.array ?? []).compactMap { tag -> (String, String)? in
            guard let key = tag["Key"]?.string else { return nil }
            return (key, tag["Value"]?.string ?? "")
        }
        guard !tags.isEmpty else { throw missing("Tags") }
        cluster.setTags { current in
            for (key, value) in tags { current[key] = value }
        }
        return ["Tags": tagList(cluster.tags)]
    }

    static func untagResource(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInJSON {
        let cluster = try tagged(body, clusters: clusters)
        let keys = (body["TagKeys"]?.array ?? []).compactMap(\.string)
        guard !keys.isEmpty else { throw missing("TagKeys") }
        if let unknown = keys.first(where: { cluster.tags[$0] == nil }) {
            throw DynamoDBStandInServiceRefusal(code: "TagNotFoundFault", message: "The tag \(unknown) isn't on \(cluster.arn).")
        }
        cluster.setTags { current in
            for key in keys { current[key] = nil }
        }
        return ["Tags": tagList(cluster.tags)]
    }

    /// The cluster a tag request's ResourceName (its ARN) names: InvalidARNFault for one that isn't a DAX cluster's ARN,
    /// ClusterNotFoundFault for a cluster the account doesn't have.
    static func tagged(_ body: DynamoDBStandInJSON, clusters: [DynamoDBStandInDAXCluster]) throws -> DynamoDBStandInDAXCluster {
        guard let arn = body["ResourceName"]?.string, !arn.isEmpty else { throw missing("ResourceName") }
        let fields = arn.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard fields.count == 6, fields[0] == "arn", fields[2] == "dax", fields[5].hasPrefix("cache/") else {
            throw DynamoDBStandInServiceRefusal(code: "InvalidARNFault", message: "\(arn) is not a valid DAX cluster ARN.")
        }
        guard let cluster = clusters.first(where: { $0.arn == arn }) else {
            throw DynamoDBStandInServiceRefusal(code: "ClusterNotFoundFault", message: "Cluster \(fields[5].dropFirst("cache/".count)) not found.")
        }
        return cluster
    }

    static func tagList(_ tags: [String: String]) -> DynamoDBStandInJSON {
        .array(tags.sorted { $0.key < $1.key }.map { ["Key": .string($0.key), "Value": .string($0.value)] })
    }

    // MARK: Helpers

    /// A page of `items` by MaxResults (20 to 100, 100 when not given) and NextToken (where the page starts).
    static func paged<Item>(_ items: [Item], body: DynamoDBStandInJSON) throws -> ([Item], String?) {
        let limit = body["MaxResults"]?.int ?? 100
        guard (20...100).contains(limit) else {
            throw DynamoDBStandInServiceRefusal(code: "InvalidParameterValueException", message: "MaxResults must be between 20 and 100.")
        }
        let offset: Int
        if let token = body["NextToken"]?.string {
            guard let start = Int(token), start >= 0, start <= items.count else {
                throw DynamoDBStandInServiceRefusal(code: "InvalidParameterValueException", message: "The NextToken isn't one this API gave.")
            }
            offset = start
        } else {
            offset = 0
        }
        let page = Array(items.dropFirst(offset).prefix(limit))
        return (page, offset + page.count < items.count ? String(offset + page.count) : nil)
    }

    /// A time as the API writes it: seconds since 1970.
    static func time(_ date: Date) -> DynamoDBStandInJSON {
        .number(String(format: "%.3f", date.timeIntervalSince1970))
    }

    /// A time the request gave, in seconds since 1970.
    static func seconds(_ value: DynamoDBStandInJSON?) -> Double? {
        switch value {
        case .number(let text)?, .string(let text)?: Double(text)
        default: nil
        }
    }

    static func missing(_ member: String) -> DynamoDBStandInServiceRefusal {
        DynamoDBStandInServiceRefusal(code: "MissingParameterValueException", message: "\(member) is required.")
    }
}
