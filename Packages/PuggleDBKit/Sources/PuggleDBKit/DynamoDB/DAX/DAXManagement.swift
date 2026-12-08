import Foundation

// The DAX management API: AWS JSON 1.1 at `dax.<region>.amazonaws.com`, `X-Amz-Target: AmazonDAXV3.<Operation>`, signed
// for `dax`. A DAX connection's client (`DynamoDBSession.client`) sends these as it sends DynamoDB's own requests; they
// find clusters (Choose Cluster…), show a cluster's status, nodes, settings and events, and add, remove or restart
// nodes. Its actions can't be limited to one cluster in IAM: a policy grants them on every resource or not at all.

// MARK: Clusters

/// DescribeClusters: every cluster in the region, or the ones named, a page at a time.
public struct DAXDescribeClustersRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "DescribeClusters"

    /// The clusters to describe; empty for all of them.
    public var clusterNames: [String]
    /// 20 to 100 a page; nil for DAX's own.
    public var maxResults: Int?
    /// Where the page starts: the previous page's `nextToken`.
    public var nextToken: String?

    public init(clusterNames: [String] = [], maxResults: Int? = nil, nextToken: String? = nil) {
        self.clusterNames = clusterNames
        self.maxResults = maxResults
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        if !clusterNames.isEmpty { object.set("ClusterNames", RelationalJSONValue.array(clusterNames.map { .string($0) })) }
        object.set("MaxResults", maxResults)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DAXClusterPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return DAXClusterPage(clusters: (json.wireMember("Clusters")?.wireArray ?? []).map(DAXClusterDescription.init),
                              nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of DescribeClusters.
public struct DAXClusterPage: Hashable, Sendable {
    public var clusters: [DAXClusterDescription]
    /// Where the next page starts; nil on the last.
    public var nextToken: String?

    public init(clusters: [DAXClusterDescription], nextToken: String? = nil) {
        self.clusters = clusters
        self.nextToken = nextToken
    }
}

/// An address DAX gives for a cluster's discovery endpoint or one of its nodes: the host, the port and, from newer
/// clusters, the whole URL (`dax://…` or `daxs://…`).
public struct DAXManagedEndpoint: Hashable, Sendable {
    public var address: String
    public var port: Int?
    public var url: String?

    public init(address: String, port: Int? = nil, url: String? = nil) {
        self.address = address
        self.port = port
        self.url = url
    }

    init?(_ json: RelationalJSONValue?) {
        guard let json, let address = json.wireMember("Address")?.wireString, !address.isEmpty else { return nil }
        self.init(address: address, port: json.wireMember("Port")?.wireInt, url: json.wireMember("URL")?.wireString)
    }

    /// The endpoint as a connection names it: its URL when DAX gave one, else `dax://` or `daxs://`, the host and the
    /// port.
    public func connectionText(usesTLS: Bool) -> String {
        if let url, url.contains("://") { return url }
        let scheme = usesTLS ? "daxs://" : "dax://"
        return scheme + address + (port.map { ":\($0)" } ?? "")
    }
}

/// One of a cluster's nodes, as the management API describes it.
public struct DAXManagedNode: Hashable, Sendable, Identifiable {
    /// "my-cluster-a".
    public var nodeID: String
    public var endpoint: DAXManagedEndpoint?
    public var createdAt: Date?
    public var availabilityZone: String?
    /// "available", "creating", "rebooting", "deleting"…
    public var status: String?
    /// Whether the node runs with its parameter group's settings: "in-sync", or "pending-reboot" after a change.
    public var parameterGroupStatus: String?

    public var id: String { nodeID }

    public init(nodeID: String, endpoint: DAXManagedEndpoint? = nil, createdAt: Date? = nil, availabilityZone: String? = nil, status: String? = nil,
                parameterGroupStatus: String? = nil) {
        self.nodeID = nodeID
        self.endpoint = endpoint
        self.createdAt = createdAt
        self.availabilityZone = availabilityZone
        self.status = status
        self.parameterGroupStatus = parameterGroupStatus
    }

    init(_ json: RelationalJSONValue) {
        self.init(nodeID: json.wireMember("NodeId")?.wireString ?? "", endpoint: DAXManagedEndpoint(json.wireMember("Endpoint")),
                  createdAt: json.wireMember("NodeCreateTime")?.wireDate, availabilityZone: json.wireMember("AvailabilityZone")?.wireString,
                  status: json.wireMember("NodeStatus")?.wireString, parameterGroupStatus: json.wireMember("ParameterGroupStatus")?.wireString)
    }
}

/// A DAX cluster as DescribeClusters (and the changes, which answer with the cluster) describe it.
public struct DAXClusterDescription: Hashable, Sendable, Identifiable {
    /// A security group on the cluster's nodes, and its status ("active").
    public struct SecurityGroup: Hashable, Sendable {
        public var id: String
        public var status: String?

        public init(id: String, status: String? = nil) {
            self.id = id
            self.status = status
        }
    }

    public var name: String
    public var description: String?
    public var arn: String?
    /// The nodes it has or will have.
    public var totalNodes: Int?
    /// The nodes available now.
    public var activeNodes: Int?
    /// "dax.r5.large".
    public var nodeType: String?
    /// "available", "creating", "modifying", "deleting"…
    public var status: String?
    /// Where clients start: the cluster endpoint.
    public var discoveryEndpoint: DAXManagedEndpoint?
    /// Nodes on their way out, after a change took the node count down.
    public var nodeIDsToRemove: [String]
    public var nodes: [DAXManagedNode]
    /// "sun:05:00-sun:06:00".
    public var preferredMaintenanceWindow: String?
    public var notificationTopicARN: String?
    public var notificationTopicStatus: String?
    public var subnetGroup: String?
    /// The security groups and their status ("active").
    public var securityGroups: [SecurityGroup]
    public var iamRoleARN: String?
    /// The parameter group, whether its settings are applied ("in-sync", "pending-reboot"), and the nodes to restart
    /// for them.
    public var parameterGroup: String?
    public var parameterApplyStatus: String?
    public var nodeIDsToReboot: [String]
    /// Encryption at rest: "ENABLED", "DISABLED", "ENABLING", "DISABLING".
    public var encryptionAtRest: String?
    /// "TLS" or "NONE": whether clients connect with TLS (`daxs://`, port 9111) or without (`dax://`, 8111).
    public var endpointEncryption: String?
    /// "ipv4", "ipv6" or "dual_stack".
    public var networkType: String?

    public var id: String { name }

    public init(name: String, description: String? = nil, arn: String? = nil, totalNodes: Int? = nil, activeNodes: Int? = nil, nodeType: String? = nil,
                status: String? = nil, discoveryEndpoint: DAXManagedEndpoint? = nil, nodeIDsToRemove: [String] = [], nodes: [DAXManagedNode] = [],
                preferredMaintenanceWindow: String? = nil, notificationTopicARN: String? = nil, notificationTopicStatus: String? = nil,
                subnetGroup: String? = nil, securityGroups: [SecurityGroup] = [], iamRoleARN: String? = nil, parameterGroup: String? = nil,
                parameterApplyStatus: String? = nil, nodeIDsToReboot: [String] = [], encryptionAtRest: String? = nil, endpointEncryption: String? = nil,
                networkType: String? = nil) {
        self.name = name
        self.description = description
        self.arn = arn
        self.totalNodes = totalNodes
        self.activeNodes = activeNodes
        self.nodeType = nodeType
        self.status = status
        self.discoveryEndpoint = discoveryEndpoint
        self.nodeIDsToRemove = nodeIDsToRemove
        self.nodes = nodes
        self.preferredMaintenanceWindow = preferredMaintenanceWindow
        self.notificationTopicARN = notificationTopicARN
        self.notificationTopicStatus = notificationTopicStatus
        self.subnetGroup = subnetGroup
        self.securityGroups = securityGroups
        self.iamRoleARN = iamRoleARN
        self.parameterGroup = parameterGroup
        self.parameterApplyStatus = parameterApplyStatus
        self.nodeIDsToReboot = nodeIDsToReboot
        self.encryptionAtRest = encryptionAtRest
        self.endpointEncryption = endpointEncryption
        self.networkType = networkType
    }

    init(_ json: RelationalJSONValue) {
        let parameterGroup = json.wireMember("ParameterGroup")
        let notification = json.wireMember("NotificationConfiguration")
        self.init(name: json.wireMember("ClusterName")?.wireString ?? "", description: json.wireMember("Description")?.wireString,
                  arn: json.wireMember("ClusterArn")?.wireString, totalNodes: json.wireMember("TotalNodes")?.wireInt,
                  activeNodes: json.wireMember("ActiveNodes")?.wireInt, nodeType: json.wireMember("NodeType")?.wireString,
                  status: json.wireMember("Status")?.wireString, discoveryEndpoint: DAXManagedEndpoint(json.wireMember("ClusterDiscoveryEndpoint")),
                  nodeIDsToRemove: json.wireMember("NodeIdsToRemove")?.wireStrings ?? [],
                  nodes: (json.wireMember("Nodes")?.wireArray ?? []).map(DAXManagedNode.init),
                  preferredMaintenanceWindow: json.wireMember("PreferredMaintenanceWindow")?.wireString,
                  notificationTopicARN: notification?.wireMember("TopicArn")?.wireString,
                  notificationTopicStatus: notification?.wireMember("TopicStatus")?.wireString, subnetGroup: json.wireMember("SubnetGroup")?.wireString,
                  securityGroups: (json.wireMember("SecurityGroups")?.wireArray ?? []).compactMap { group in
                      group.wireMember("SecurityGroupIdentifier")?.wireString.map { SecurityGroup(id: $0, status: group.wireMember("Status")?.wireString) }
                  },
                  iamRoleARN: json.wireMember("IamRoleArn")?.wireString, parameterGroup: parameterGroup?.wireMember("ParameterGroupName")?.wireString,
                  parameterApplyStatus: parameterGroup?.wireMember("ParameterApplyStatus")?.wireString,
                  nodeIDsToReboot: parameterGroup?.wireMember("NodeIdsToReboot")?.wireStrings ?? [],
                  encryptionAtRest: json.wireMember("SSEDescription")?.wireMember("Status")?.wireString,
                  endpointEncryption: json.wireMember("ClusterEndpointEncryptionType")?.wireString,
                  networkType: json.wireMember("NetworkType")?.wireString)
    }

    /// Whether clients connect with TLS: the cluster says TLS, or its endpoint's URL is a `daxs://` one.
    public var usesTLS: Bool {
        if let url = discoveryEndpoint?.url?.lowercased(), url.hasPrefix("daxs://") { return true }
        if let url = discoveryEndpoint?.url?.lowercased(), url.hasPrefix("dax://") { return false }
        return endpointEncryption?.uppercased() == "TLS"
    }

    /// The settings a connection to the cluster takes: its endpoint (as a `dax://` or `daxs://` URL), TLS, and its
    /// name; nil while it has no endpoint yet (it's still being made).
    public var connectionSettings: DynamoDBDAXSettings? {
        guard let endpoint = discoveryEndpoint else { return nil }
        let tls = usesTLS
        return DynamoDBDAXSettings(clusterEndpoint: endpoint.connectionText(usesTLS: tls), usesTLS: tls, clusterName: name)
    }

    /// Whether it's ready for changes: DAX takes a change only while the cluster is available.
    public var isAvailable: Bool { status?.lowercased() == "available" }
}

// MARK: Parameters

/// DescribeParameters: a parameter group's settings (the item cache's and the query cache's TTLs, among others).
public struct DAXDescribeParametersRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "DescribeParameters"

    public var parameterGroupName: String
    /// "user" or "system"; nil for both.
    public var source: String?
    public var maxResults: Int?
    public var nextToken: String?

    public init(parameterGroupName: String, source: String? = nil, maxResults: Int? = nil, nextToken: String? = nil) {
        self.parameterGroupName = parameterGroupName
        self.source = source
        self.maxResults = maxResults
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ParameterGroupName", parameterGroupName)
        object.set("Source", source)
        object.set("MaxResults", maxResults)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DAXParameterPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return DAXParameterPage(parameters: (json.wireMember("Parameters")?.wireArray ?? []).map(DAXClusterParameter.init),
                                nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of DescribeParameters.
public struct DAXParameterPage: Hashable, Sendable {
    public var parameters: [DAXClusterParameter]
    public var nextToken: String?

    public init(parameters: [DAXClusterParameter], nextToken: String? = nil) {
        self.parameters = parameters
        self.nextToken = nextToken
    }
}

/// One of a parameter group's settings.
public struct DAXClusterParameter: Hashable, Sendable, Identifiable {
    /// The item cache's TTL in milliseconds.
    public static let itemTTL = "record-ttl-millis"
    /// The query cache's TTL in milliseconds.
    public static let queryTTL = "query-ttl-millis"

    /// "record-ttl-millis".
    public var name: String
    public var value: String?
    public var description: String?
    /// "user" or "system".
    public var source: String?
    /// "integer", "string"…
    public var dataType: String?
    public var allowedValues: String?
    /// "TRUE", "FALSE" or "CONDITIONAL".
    public var isModifiable: String?
    /// "IMMEDIATE" or "REQUIRES_REBOOT".
    public var changeType: String?

    public var id: String { name }

    public init(name: String, value: String? = nil, description: String? = nil, source: String? = nil, dataType: String? = nil,
                allowedValues: String? = nil, isModifiable: String? = nil, changeType: String? = nil) {
        self.name = name
        self.value = value
        self.description = description
        self.source = source
        self.dataType = dataType
        self.allowedValues = allowedValues
        self.isModifiable = isModifiable
        self.changeType = changeType
    }

    init(_ json: RelationalJSONValue) {
        var value = json.wireMember("ParameterValue")?.wireString
        if value == nil, let specific = json.wireMember("NodeTypeSpecificValues")?.wireArray, !specific.isEmpty {
            value = specific.compactMap { entry -> String? in
                guard let type = entry.wireMember("NodeType")?.wireString, let value = entry.wireMember("Value")?.wireString else { return nil }
                return type + ": " + value
            }.joined(separator: ", ")
        }
        self.init(name: json.wireMember("ParameterName")?.wireString ?? "", value: value, description: json.wireMember("Description")?.wireString,
                  source: json.wireMember("Source")?.wireString, dataType: json.wireMember("DataType")?.wireString,
                  allowedValues: json.wireMember("AllowedValues")?.wireString, isModifiable: json.wireMember("IsModifiable")?.wireString,
                  changeType: json.wireMember("ChangeType")?.wireString)
    }

    /// A TTL in milliseconds as people read it: "5 minutes", "300 ms", "0 (nothing is cached)".
    public static func durationText(milliseconds text: String?) -> String? {
        guard let text, let milliseconds = Int(text.trimmingCharacters(in: .whitespaces)) else { return text }
        if milliseconds == 0 { return "0 (nothing is cached)" }
        if milliseconds % 3_600_000 == 0 { return Self.count(milliseconds / 3_600_000, "hour") }
        if milliseconds % 60000 == 0 { return Self.count(milliseconds / 60000, "minute") }
        if milliseconds % 1000 == 0 { return Self.count(milliseconds / 1000, "second") }
        return "\(milliseconds) ms"
    }

    private static func count(_ number: Int, _ unit: String) -> String {
        "\(number) \(unit)" + (number == 1 ? "" : "s")
    }
}

// MARK: Subnet groups

/// DescribeSubnetGroups: the VPC a cluster's nodes are in, and its subnets.
public struct DAXDescribeSubnetGroupsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "DescribeSubnetGroups"

    public var subnetGroupNames: [String]
    public var maxResults: Int?
    public var nextToken: String?

    public init(subnetGroupNames: [String] = [], maxResults: Int? = nil, nextToken: String? = nil) {
        self.subnetGroupNames = subnetGroupNames
        self.maxResults = maxResults
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        if !subnetGroupNames.isEmpty { object.set("SubnetGroupNames", RelationalJSONValue.array(subnetGroupNames.map { .string($0) })) }
        object.set("MaxResults", maxResults)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> [DAXSubnetGroup] {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        return (json.wireMember("SubnetGroups")?.wireArray ?? []).map { group in
            DAXSubnetGroup(name: group.wireMember("SubnetGroupName")?.wireString ?? "", description: group.wireMember("Description")?.wireString,
                           vpcID: group.wireMember("VpcId")?.wireString,
                           subnets: (group.wireMember("Subnets")?.wireArray ?? []).compactMap { subnet in
                               subnet.wireMember("SubnetIdentifier")?.wireString.map {
                                   DAXSubnetGroup.Subnet(id: $0, availabilityZone: subnet.wireMember("SubnetAvailabilityZone")?.wireString)
                               }
                           })
        }
    }
}

/// A subnet group: the VPC and the subnets a cluster's nodes are placed in.
public struct DAXSubnetGroup: Hashable, Sendable {
    public struct Subnet: Hashable, Sendable {
        public var id: String
        public var availabilityZone: String?

        public init(id: String, availabilityZone: String? = nil) {
            self.id = id
            self.availabilityZone = availabilityZone
        }
    }

    public var name: String
    public var description: String?
    public var vpcID: String?
    public var subnets: [Subnet]

    public init(name: String, description: String? = nil, vpcID: String? = nil, subnets: [Subnet] = []) {
        self.name = name
        self.description = description
        self.vpcID = vpcID
        self.subnets = subnets
    }
}

// MARK: Events

/// DescribeEvents: what happened to a cluster (nodes added, restarted, settings applied), newest first.
public struct DAXDescribeEventsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "DescribeEvents"

    /// The cluster (or parameter or subnet group); nil for every source.
    public var sourceName: String?
    /// "CLUSTER", "PARAMETER_GROUP" or "SUBNET_GROUP".
    public var sourceType: String?
    public var startTime: Date?
    public var endTime: Date?
    /// The minutes before now to cover, when there's no start time.
    public var durationMinutes: Int?
    public var maxResults: Int?
    public var nextToken: String?

    public init(sourceName: String? = nil, sourceType: String? = nil, startTime: Date? = nil, endTime: Date? = nil, durationMinutes: Int? = nil,
                maxResults: Int? = nil, nextToken: String? = nil) {
        self.sourceName = sourceName
        self.sourceType = sourceType
        self.startTime = startTime
        self.endTime = endTime
        self.durationMinutes = durationMinutes
        self.maxResults = maxResults
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("SourceName", sourceName)
        object.set("SourceType", sourceType)
        object.set("StartTime", startTime.map { RelationalJSONValue.number(String(Int($0.timeIntervalSince1970))) })
        object.set("EndTime", endTime.map { RelationalJSONValue.number(String(Int($0.timeIntervalSince1970))) })
        object.set("Duration", durationMinutes)
        object.set("MaxResults", maxResults)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DAXEventPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let events = (json.wireMember("Events")?.wireArray ?? []).map { event in
            DAXClusterEvent(sourceName: event.wireMember("SourceName")?.wireString ?? "", sourceType: event.wireMember("SourceType")?.wireString,
                            message: event.wireMember("Message")?.wireString ?? "", date: event.wireMember("Date")?.wireDate)
        }
        return DAXEventPage(events: events, nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of DescribeEvents.
public struct DAXEventPage: Hashable, Sendable {
    public var events: [DAXClusterEvent]
    public var nextToken: String?

    public init(events: [DAXClusterEvent], nextToken: String? = nil) {
        self.events = events
        self.nextToken = nextToken
    }
}

/// One event.
public struct DAXClusterEvent: Hashable, Sendable {
    public var sourceName: String
    public var sourceType: String?
    public var message: String
    public var date: Date?

    public init(sourceName: String, sourceType: String? = nil, message: String, date: Date? = nil) {
        self.sourceName = sourceName
        self.sourceType = sourceType
        self.message = message
        self.date = date
    }
}

// MARK: Tags

/// ListTags: a cluster's tags, by its ARN.
public struct DAXListTagsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "ListTags"

    /// The cluster's ARN.
    public var resourceName: String
    public var nextToken: String?

    public init(resourceName: String, nextToken: String? = nil) {
        self.resourceName = resourceName
        self.nextToken = nextToken
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ResourceName", resourceName)
        object.set("NextToken", nextToken)
        return object.data
    }

    public static func response(from data: Data) throws -> DAXTagPage {
        let json = try DynamoDBWire.object(data, operation: operation, service: service)
        let tags = (json.wireMember("Tags")?.wireArray ?? []).compactMap { tag -> (key: String, value: String)? in
            guard let key = tag.wireMember("Key")?.wireString else { return nil }
            return (key, tag.wireMember("Value")?.wireString ?? "")
        }
        return DAXTagPage(tags: tags.map { DAXTagPage.Tag(key: $0.key, value: $0.value) }, nextToken: json.wireMember("NextToken")?.wireString)
    }
}

/// A page of a cluster's tags.
public struct DAXTagPage: Hashable, Sendable {
    public struct Tag: Hashable, Sendable {
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public var tags: [Tag]
    public var nextToken: String?

    public init(tags: [Tag], nextToken: String? = nil) {
        self.tags = tags
        self.nextToken = nextToken
    }
}

// MARK: Changes

/// IncreaseReplicationFactor: adds nodes, so the cluster has `newReplicationFactor` in all (the leader counted). The
/// cluster is "modifying" until they're ready.
public struct DAXIncreaseReplicationFactorRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "IncreaseReplicationFactor"

    public var clusterName: String
    /// The nodes in all, after the change.
    public var newReplicationFactor: Int
    /// The Availability Zones the new nodes go in, one each; empty for DAX's choice.
    public var availabilityZones: [String]

    public init(clusterName: String, newReplicationFactor: Int, availabilityZones: [String] = []) {
        self.clusterName = clusterName
        self.newReplicationFactor = newReplicationFactor
        self.availabilityZones = availabilityZones
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ClusterName", clusterName)
        object.set("NewReplicationFactor", newReplicationFactor)
        if !availabilityZones.isEmpty { object.set("AvailabilityZones", RelationalJSONValue.array(availabilityZones.map { .string($0) })) }
        return object.data
    }

    public static func response(from data: Data) throws -> DAXClusterDescription {
        try DAXManagement.cluster(in: data, operation: operation)
    }
}

/// DecreaseReplicationFactor: removes nodes, so the cluster has `newReplicationFactor` in all, taking the nodes named
/// (or DAX's choice).
public struct DAXDecreaseReplicationFactorRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "DecreaseReplicationFactor"

    public var clusterName: String
    public var newReplicationFactor: Int
    /// The nodes to remove; empty for DAX's choice.
    public var nodeIDsToRemove: [String]

    public init(clusterName: String, newReplicationFactor: Int, nodeIDsToRemove: [String] = []) {
        self.clusterName = clusterName
        self.newReplicationFactor = newReplicationFactor
        self.nodeIDsToRemove = nodeIDsToRemove
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ClusterName", clusterName)
        object.set("NewReplicationFactor", newReplicationFactor)
        if !nodeIDsToRemove.isEmpty { object.set("NodeIdsToRemove", RelationalJSONValue.array(nodeIDsToRemove.map { .string($0) })) }
        return object.data
    }

    public static func response(from data: Data) throws -> DAXClusterDescription {
        try DAXManagement.cluster(in: data, operation: operation)
    }
}

/// RebootNode: restarts one node. Its cache is emptied, and the clients on it move to the other nodes meanwhile.
public struct DAXRebootNodeRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.daxManagement
    public static let operation = "RebootNode"

    public var clusterName: String
    public var nodeID: String

    public init(clusterName: String, nodeID: String) {
        self.clusterName = clusterName
        self.nodeID = nodeID
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("ClusterName", clusterName)
        object.set("NodeId", nodeID)
        return object.data
    }

    public static func response(from data: Data) throws -> DAXClusterDescription {
        try DAXManagement.cluster(in: data, operation: operation)
    }
}

// MARK: Reading everything

/// Reads every page of the management API's lists.
public enum DAXManagement {
    /// The most nodes a cluster may have, the leader counted.
    public static let maximumNodes = 11

    /// Every cluster in the client's region, by name.
    public static func clusters(_ client: DynamoDBClient) async throws -> [DAXClusterDescription] {
        var clusters: [DAXClusterDescription] = []
        var token: String?
        var pages = 0
        repeat {
            let page = try await client.send(DAXDescribeClustersRequest(maxResults: 100, nextToken: token))
            clusters += page.clusters
            token = page.nextToken
            pages += 1
        } while token != nil && pages < 100
        return clusters.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// One cluster, by name. Throws DAX's ClusterNotFoundFault when there's none.
    public static func cluster(named name: String, client: DynamoDBClient) async throws -> DAXClusterDescription {
        let page = try await client.send(DAXDescribeClustersRequest(clusterNames: [name]))
        guard let cluster = page.clusters.first(where: { $0.name == name }) ?? page.clusters.first else {
            throw DynamoDBError(code: "ClusterNotFoundFault", message: "Cluster \(name) not found.", status: 400, service: .daxManagement,
                                operation: DAXDescribeClustersRequest.operation, region: client.profile.effectiveRegion)
        }
        return cluster
    }

    /// Every setting of a parameter group, by name.
    public static func parameters(group: String, client: DynamoDBClient) async throws -> [DAXClusterParameter] {
        var parameters: [DAXClusterParameter] = []
        var token: String?
        var pages = 0
        repeat {
            let page = try await client.send(DAXDescribeParametersRequest(parameterGroupName: group, maxResults: 100, nextToken: token))
            parameters += page.parameters
            token = page.nextToken
            pages += 1
        } while token != nil && pages < 100
        return parameters.sorted { $0.name < $1.name }
    }

    /// A cluster's events over the last `days` days (DAX keeps 14), newest first, at most `limit`.
    public static func events(cluster: String, days: Int = 14, limit: Int = 200, client: DynamoDBClient) async throws -> [DAXClusterEvent] {
        var events: [DAXClusterEvent] = []
        var token: String?
        repeat {
            let page = try await client.send(DAXDescribeEventsRequest(sourceName: cluster, sourceType: "CLUSTER", durationMinutes: max(1, days) * 1440,
                                                                      maxResults: 100, nextToken: token))
            events += page.events
            token = page.nextToken
        } while token != nil && events.count < limit
        return Array(events.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }.prefix(limit))
    }

    /// Every tag of a cluster, by its ARN.
    public static func tags(arn: String, client: DynamoDBClient) async throws -> [DAXTagPage.Tag] {
        var tags: [DAXTagPage.Tag] = []
        var token: String?
        var pages = 0
        repeat {
            let page = try await client.send(DAXListTagsRequest(resourceName: arn, nextToken: token))
            tags += page.tags
            token = page.nextToken
            pages += 1
        } while token != nil && pages < 100
        return tags
    }

    /// The `Cluster` a change answers with.
    static func cluster(in data: Data, operation: String) throws -> DAXClusterDescription {
        let json = try DynamoDBWire.object(data, operation: operation, service: .daxManagement)
        guard let cluster = json.wireMember("Cluster") else {
            throw DynamoDBError.unreadableReply(service: .daxManagement, operation: operation, region: nil, status: 200, detail: "it has no cluster.")
        }
        return DAXClusterDescription(cluster)
    }
}
