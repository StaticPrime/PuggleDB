#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the DAX area: DAX's management API for two clusters in us-west-2,
/// `pugshop-cache` (three nodes, no TLS, the cluster the sample DAX connections use) and `orders-dax` (one node, TLS):
/// DescribeClusters, DescribeParameters, DescribeSubnetGroups, DescribeEvents and ListTags, and the changes
/// IncreaseReplicationFactor, DecreaseReplicationFactor and RebootNode, after which the cluster is "modifying" for two
/// DescribeClusters and then available with its new nodes.
///
/// A DAX connection's items go through the in-process cluster the Kit makes for an answering exchange, which asks the
/// account for them as DynamoDB requests. The Items area answers those; while `areaState["dax.items"]` is "1" (the
/// self-test's DAX checks), GetItem, PutItem, DeleteItem and Scan of the made-up tables are answered here too, simply,
/// for a window without the Items area.
nonisolated extension SampleDynamoDB {
    /// The sample DAX cluster's endpoint.
    static let daxEndpoint = "dax://pugshop-cache.abc123.dax-clusters.\(region).amazonaws.com"

    /// The answer to one of the area's requests (see `SampleDynamoDB.answer`), or nil for a request that isn't its.
    static func daxAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        switch service {
        case .daxManagement:
            return daxManagementAnswer(operation(target), json(body), state: &state)
        case .dynamoDB where state.areaState["dax.items"] == "1":
            return daxItemAnswer(operation(target), json(body), state: &state)
        default:
            return nil
        }
    }

    // MARK: The management API

    /// The made-up clusters, by name.
    private static let daxClusters = ["orders-dax", "pugshop-cache"]

    /// A DAX management error: `{"__type":"com.amazonaws.dax.v20170419#Code","message":"…"}`.
    private static func daxError(_ code: String, _ message: String) -> Data {
        reply(["__type": "com.amazonaws.dax.v20170419#" + code, "message": message])
    }

    private static func daxManagementAnswer(_ operation: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Data? {
        switch operation {
        case "DescribeClusters":
            let names = request["ClusterNames"] as? [String] ?? []
            if let unknown = names.first(where: { !daxClusters.contains($0) }) {
                return daxError("ClusterNotFoundFault", "Cluster \(unknown) not found.")
            }
            for name in names.isEmpty ? daxClusters : names { advanceDAXChange(name, state: &state) }
            let clusters = (names.isEmpty ? daxClusters : names).map { daxCluster($0, state: state) }
            return reply(["Clusters": clusters])
        case "DescribeParameters":
            guard request["ParameterGroupName"] as? String == "default.dax1.0" else {
                return daxError("ParameterGroupNotFoundFault", "Parameter group \(request["ParameterGroupName"] as? String ?? "") not found.")
            }
            func parameter(_ name: String, _ value: String, _ description: String) -> [String: Any] {
                ["ParameterName": name, "ParameterType": "DEFAULT", "ParameterValue": value, "Description": description, "Source": "user",
                 "DataType": "integer", "AllowedValues": "0-", "IsModifiable": "TRUE", "ChangeType": "IMMEDIATE"]
            }
            return reply(["Parameters": [
                parameter("query-ttl-millis", "300000", "The query cache's TTL in milliseconds."),
                parameter("record-ttl-millis", "300000", "The item cache's TTL in milliseconds."),
            ]])
        case "DescribeSubnetGroups":
            let group: [String: Any] = [
                "SubnetGroupName": "pugshop-subnets", "Description": "Pug Shop's private subnets", "VpcId": "vpc-0a1b2c3d4e5f60718",
                "Subnets": ["a", "b", "c"].map { ["SubnetIdentifier": "subnet-0pugshop" + $0, "SubnetAvailabilityZone": region + $0] },
            ]
            return reply(["SubnetGroups": [group]])
        case "DescribeEvents":
            let name = request["SourceName"] as? String ?? "pugshop-cache"
            func event(_ message: String, _ date: Double) -> [String: Any] {
                ["SourceName": name, "SourceType": "CLUSTER", "Message": message, "Date": date]
            }
            var events = [event("Cluster created", 1_780_304_400), event("Node \(name)-c added", 1_780_308_000)]
            if let latest = state.areaState["dax.events." + name] { events.append(event(latest, 1_796_601_600)) }
            return reply(["Events": events])
        case "ListTags":
            return reply(["Tags": [["Key": "team", "Value": "pugshop"], ["Key": "stage", "Value": "production"]]])
        case "IncreaseReplicationFactor", "DecreaseReplicationFactor":
            guard let name = request["ClusterName"] as? String, daxClusters.contains(name) else {
                return daxError("ClusterNotFoundFault", "Cluster \(request["ClusterName"] as? String ?? "") not found.")
            }
            let total = daxNodeCount(name, state: state)
            let wanted = request["NewReplicationFactor"] as? Int ?? 0
            let increases = operation == "IncreaseReplicationFactor"
            if state.areaState["dax.pending." + name] != nil {
                return daxError("InvalidClusterStateFault", "Cluster \(name) is not in available state.")
            }
            guard increases ? (wanted > total && wanted <= 11) : (wanted < total && wanted >= 1) else {
                return daxError("InvalidParameterValueException", "The new replication factor \(wanted) must be "
                                + (increases ? "greater than the current one, \(total), and at most 11." : "less than the current one, \(total), and at least 1."))
            }
            state.areaState["dax.target." + name] = String(wanted)
            state.areaState["dax.pending." + name] = "2"
            state.areaState["dax.events." + name] = increases ? "Adding \(wanted - total) node(s)" : "Removing \(total - wanted) node(s)"
            return reply(["Cluster": daxCluster(name, state: state)])
        case "RebootNode":
            guard let name = request["ClusterName"] as? String, daxClusters.contains(name) else {
                return daxError("ClusterNotFoundFault", "Cluster \(request["ClusterName"] as? String ?? "") not found.")
            }
            let node = request["NodeId"] as? String ?? ""
            guard daxNodeIDs(name, count: daxNodeCount(name, state: state)).contains(node) else {
                return daxError("NodeNotFoundFault", "Node \(node) not found.")
            }
            state.areaState["dax.pending." + name] = "2"
            state.areaState["dax.rebooting." + name] = node
            state.areaState["dax.events." + name] = "Rebooting node \(node)"
            return reply(["Cluster": daxCluster(name, state: state)])
        default:
            return nil
        }
    }

    /// How many nodes a cluster has now.
    private static func daxNodeCount(_ name: String, state: SampleDynamoDBState) -> Int {
        state.areaState["dax.nodes." + name].flatMap(Int.init) ?? (name == "orders-dax" ? 1 : 3)
    }

    /// A cluster's node IDs: "pugshop-cache-a", "-b"…
    private static func daxNodeIDs(_ name: String, count: Int) -> [String] {
        (0..<count).map { name + "-" + String(UnicodeScalar(UInt8(97 + $0))) }
    }

    /// Counts a change down; when it's done, the cluster has its new nodes and is available again.
    private static func advanceDAXChange(_ name: String, state: inout SampleDynamoDBState) {
        guard let pending = state.areaState["dax.pending." + name].flatMap(Int.init) else { return }
        if pending > 1 {
            state.areaState["dax.pending." + name] = String(pending - 1)
            return
        }
        state.areaState["dax.pending." + name] = nil
        state.areaState["dax.rebooting." + name] = nil
        if let target = state.areaState.removeValue(forKey: "dax.target." + name) { state.areaState["dax.nodes." + name] = target }
    }

    /// A cluster as DescribeClusters describes it. Its nodes' host names are those the in-process cluster gives them
    /// (`DAXServer.madeUpNodes`), so the window can tell which is which.
    private static func daxCluster(_ name: String, state: SampleDynamoDBState) -> [String: Any] {
        let isPending = state.areaState["dax.pending." + name] != nil
        let tls = name == "orders-dax"
        let host = "\(name).abc123.dax-clusters.\(region).amazonaws.com"
        let count = daxNodeCount(name, state: state)
        let rebooting = state.areaState["dax.rebooting." + name]
        let nodes: [[String: Any]] = daxNodeIDs(name, count: count).enumerated().map { index, id in
            ["NodeId": id, "Endpoint": ["Address": "\(id).abc123.nodes.dax-clusters.\(region).amazonaws.com", "Port": tls ? 9111 : 8111] as [String: Any],
             "NodeCreateTime": 1_780_304_400.0, "AvailabilityZone": region + ["a", "b", "c"][index % 3],
             "NodeStatus": id == rebooting ? "rebooting" : "available", "ParameterGroupStatus": "in-sync"]
        }
        var cluster: [String: Any] = [
            "ClusterName": name, "Description": name == "orders-dax" ? "Orders cache" : "Pug Shop's item cache",
            "ClusterArn": "arn:aws:dax:\(region):\(accountID):cache/\(name)",
            "TotalNodes": count, "ActiveNodes": count, "NodeType": "dax.r5.large", "Status": isPending ? "modifying" : "available",
            "ClusterDiscoveryEndpoint": ["Address": host, "Port": tls ? 9111 : 8111, "URL": (tls ? "daxs://" : "dax://") + host] as [String: Any],
            "Nodes": nodes, "PreferredMaintenanceWindow": "sun:05:00-sun:06:00",
            "SubnetGroup": "pugshop-subnets", "SecurityGroups": [["SecurityGroupIdentifier": "sg-0pugshop", "Status": "active"]],
            "IamRoleArn": "arn:aws:iam::\(accountID):role/DAXServiceRole",
            "ParameterGroup": ["ParameterGroupName": "default.dax1.0", "ParameterApplyStatus": "in-sync", "NodeIdsToReboot": [] as [String]] as [String: Any],
            "SSEDescription": ["Status": "ENABLED"], "ClusterEndpointEncryptionType": tls ? "TLS" : "NONE", "NetworkType": "ipv4",
        ]
        if let target = state.areaState["dax.target." + name].flatMap(Int.init) {
            cluster["TotalNodes"] = max(count, target)
            if target < count { cluster["NodeIdsToRemove"] = Array(daxNodeIDs(name, count: count).suffix(count - target)) }
        }
        return cluster
    }

    // MARK: Items, simply

    /// GetItem, PutItem, DeleteItem and Scan of the made-up tables, as the in-process cluster asks for them.
    private static func daxItemAnswer(_ operation: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Data? {
        guard ["GetItem", "PutItem", "DeleteItem", "Scan"].contains(operation) else { return nil }
        guard let name = request["TableName"] as? String, var table = state.tables[name] else {
            return error("ResourceNotFoundException", "Requested resource not found")
        }
        let keyNames = (table.description["KeySchema"] as? [[String: Any]] ?? []).compactMap { $0["AttributeName"] as? String }
        func matches(_ item: [String: Any], _ key: [String: Any]) -> Bool {
            keyNames.allSatisfy { name in
                guard let left = item[name], let right = key[name] else { return false }
                return NSDictionary(dictionary: ["v": left]).isEqual(to: ["v": right])
            }
        }
        switch operation {
        case "GetItem":
            let key = request["Key"] as? [String: Any] ?? [:]
            guard let item = table.items.first(where: { matches($0, key) }) else { return reply([:]) }
            return reply(["Item": item])
        case "PutItem":
            let item = request["Item"] as? [String: Any] ?? [:]
            let old = table.items.firstIndex { matches($0, item) }
            let before = old.map { table.items[$0] }
            if let old { table.items[old] = item } else { table.items.append(item) }
            state.tables[name] = table
            return reply(request["ReturnValues"] as? String == "ALL_OLD" ? before.map { ["Attributes": $0] } ?? [:] : [:])
        case "DeleteItem":
            let key = request["Key"] as? [String: Any] ?? [:]
            let old = table.items.firstIndex { matches($0, key) }
            let before = old.map { table.items.remove(at: $0) }
            state.tables[name] = table
            return reply(request["ReturnValues"] as? String == "ALL_OLD" ? before.map { ["Attributes": $0] } ?? [:] : [:])
        default:
            return reply(["Items": table.items, "Count": table.items.count, "ScannedCount": table.items.count])
        }
    }
}
#endif
