import Foundation

// The fake AWS endpoint’s answers, written from the services’ documented shapes: the RDS API and STS in the AWS Query
// protocol (XML), AWS Secrets Manager in JSON 1.1.

// MARK: XML

/// Builds an XML document element by element, escaping text.
package struct StandInXML {
    package private(set) var text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"

    package init() {}

    package mutating func open(_ name: String, namespace: String? = nil) {
        text += namespace.map { "<\(name) xmlns=\"\($0)\">" } ?? "<\(name)>"
    }

    package mutating func close(_ name: String) {
        text += "</\(name)>"
    }

    /// An element holding text; nothing when the value is nil.
    package mutating func element(_ name: String, _ value: String?) {
        guard let value else { return }
        text += "<\(name)>\(Self.escape(value))</\(name)>"
    }

    package mutating func element(_ name: String, _ value: Bool) {
        element(name, value ? "true" : "false")
    }

    package mutating func element(_ name: String, _ value: Int) {
        element(name, String(value))
    }

    /// An element holding a list of elements named `item`.
    package mutating func list(_ name: String, item: String, _ values: [String]) {
        open(name)
        for value in values { element(item, value) }
        close(name)
    }

    /// An element around whatever `body` writes.
    package mutating func group(_ name: String, _ body: (inout StandInXML) -> Void) {
        open(name)
        body(&self)
        close(name)
    }

    package static func escape(_ text: String) -> String {
        var escaped = ""
        for character in text {
            switch character {
            case "&": escaped += "&amp;"
            case "<": escaped += "&lt;"
            case ">": escaped += "&gt;"
            case "\"": escaped += "&quot;"
            case "'": escaped += "&apos;"
            default: escaped.append(character)
            }
        }
        return escaped
    }
}

// MARK: Shared

/// What the RDS API shows of one cluster at a moment: its configuration, its engine, its writer and its statuses.
struct StandInClusterView: Sendable {
    var cluster: AuroraStandInConfiguration.Cluster
    /// "aurora-mysql" for the clusters the stand-in plays; another engine for the ones it only lists.
    var engine: String
    var port: Int
    var writer: String
    var status: String
    var instanceStatuses: [String: String]
    /// Whether the stand-in only lists it (no endpoint answers for it).
    var isListedOnly: Bool

    init(cluster: AuroraStandInConfiguration.Cluster, engine: String = "aurora-mysql", port: Int = 3306, writer: String, status: String = "available",
         instanceStatuses: [String: String] = [:], isListedOnly: Bool = false) {
        self.cluster = cluster
        self.engine = engine
        self.port = port
        self.writer = writer
        self.status = status
        self.instanceStatuses = instanceStatuses
        self.isListedOnly = isListedOnly
    }

    /// The clusters AWS would also list without an engine filter: an Aurora PostgreSQL cluster and a Neptune cluster.
    static func otherEngines() -> [StandInClusterView] {
        let postgres = AuroraStandInConfiguration.Cluster(
            identifier: "puggledb-orders-pg", resourceID: "cluster-PUGGLEDBORDERSPG000001", engineVersion: "16.6", auroraVersion: "16.6",
            instances: [.init(identifier: "puggledb-orders-pg-instance-1", promotionTier: 1, isWriter: true, instanceClass: "db.r7g.large")],
            masterUsername: "postgres", iamAuthenticationEnabled: false)
        let graph = AuroraStandInConfiguration.Cluster(
            identifier: "puggledb-graph", resourceID: "cluster-PUGGLEDBGRAPH0000000001", engineVersion: "1.4.5.0", auroraVersion: "1.4.5.0",
            instances: [.init(identifier: "puggledb-graph-instance-1", promotionTier: 1, isWriter: true, instanceClass: "db.r6g.large")],
            masterUsername: "", iamAuthenticationEnabled: false)
        return [
            StandInClusterView(cluster: postgres, engine: "aurora-postgresql", port: 5432, writer: "puggledb-orders-pg-instance-1", isListedOnly: true),
            StandInClusterView(cluster: graph, engine: "neptune", port: 8182, writer: "puggledb-graph-instance-1", isListedOnly: true),
        ]
    }
}

/// A fresh request ID, as AWS gives each request.
package func standInRequestID() -> String {
    UUID().uuidString.lowercased()
}

// MARK: The RDS API

/// The RDS API’s answers (version 2014-10-31): `DescribeDBClusters`, `DescribeDBInstances`, `DescribeDBClusterEndpoints`,
/// and the XML of `FailoverDBCluster` and `RebootDBInstance`, which the stand-in carries out itself. Lists take
/// `Filters`, `MaxRecords` (20 to 100) and `Marker`.
struct StandInRDSAPI: Sendable {
    static let namespace = "http://rds.amazonaws.com/doc/2014-10-31/"

    let configuration: AuroraStandInConfiguration
    /// The region the request is signed for; the clusters exist only in the configuration’s.
    let region: String
    let views: [StandInClusterView]

    init(configuration: AuroraStandInConfiguration, region: String, views: [StandInClusterView]) {
        self.configuration = configuration
        self.region = region
        self.views = region == configuration.region ? views.sorted { $0.cluster.identifier < $1.cluster.identifier } : []
    }

    // MARK: Requests

    /// The value of a request parameter.
    static func value(_ name: String, in parameters: [(name: String, value: String)]) -> String? {
        parameters.first { $0.name == name }?.value
    }

    /// The request’s `Filters`: each filter’s name and values, whether written `Filters.Filter.1.Name` (with
    /// `Values.Value.1`), `Filters.member.1.Name` or `Filters.1.Name`.
    static func filters(in parameters: [(name: String, value: String)]) -> [(name: String, values: [String])] {
        var names: [Int: String] = [:]
        var values: [Int: [(Int, String)]] = [:]
        for parameter in parameters where parameter.name.hasPrefix("Filters.") {
            var parts = parameter.name.split(separator: ".").map(String.init).dropFirst()
            if parts.first == "Filter" || parts.first == "member" { parts = parts.dropFirst() }
            guard let index = parts.first.flatMap({ Int($0) }) else { continue }
            parts = parts.dropFirst()
            if parts.first == "Name" {
                names[index] = parameter.value
            } else if parts.first == "Values" {
                parts = parts.dropFirst()
                if parts.first == "Value" || parts.first == "member" { parts = parts.dropFirst() }
                let position = parts.first.flatMap { Int($0) } ?? 0
                values[index, default: []].append((position, parameter.value))
            }
        }
        return names.keys.sorted().compactMap { index in
            guard let name = names[index] else { return nil }
            return (name, (values[index] ?? []).sorted { $0.0 < $1.0 }.map(\.1))
        }
    }

    /// The page of `items` a request asks for (`MaxRecords`, `Marker`), and the marker of the next page when there is
    /// one.
    func page<Item>(_ items: [Item], parameters: [(name: String, value: String)]) throws(StandInAWSError) -> ([Item], String?) {
        var size = 100
        if let text = Self.value("MaxRecords", in: parameters) {
            guard let requested = Int(text), (20...100).contains(requested) else {
                throw StandInAWSError(code: "InvalidParameterValue", message: "Invalid value \(text) for MaxRecords. Must be between 20 and 100")
            }
            size = requested
        }
        size = max(1, min(size, configuration.rdsPageSize))
        var start = 0
        if let marker = Self.value("Marker", in: parameters), !marker.isEmpty {
            guard let decoded = Data(base64Encoded: marker).map({ String(decoding: $0, as: UTF8.self) }), decoded.hasPrefix("standin:"),
                  let offset = Int(decoded.dropFirst("standin:".count)), (0...items.count).contains(offset) else {
                throw StandInAWSError(code: "InvalidParameterValue", message: "The marker \(marker) isn’t one this endpoint gave.")
            }
            start = offset
        }
        let end = min(items.count, start + size)
        let next = end < items.count ? Data("standin:\(end)".utf8).base64EncodedString() : nil
        return (Array(items[start..<end]), next)
    }

    /// The identifier in an identifier or an ARN (`arn:aws:rds:us-east-1:123456789012:cluster:puggledb-test`).
    static func identifier(_ text: String) -> String {
        text.hasPrefix("arn:") ? String(text.split(separator: ":").last ?? "") : text
    }

    // MARK: Actions

    /// `DescribeDBClusters`: by `DBClusterIdentifier`, filtered by `db-cluster-id`, `engine`, `db-cluster-resource-id`,
    /// `clone-group-id` or `domain`, in pages.
    func describeClusters(_ parameters: [(name: String, value: String)]) throws(StandInAWSError) -> String {
        var selected = views
        if let wanted = Self.value("DBClusterIdentifier", in: parameters).map(Self.identifier) {
            selected = views.filter { $0.cluster.identifier == wanted }
            guard !selected.isEmpty else { throw StandInAWSError(code: "DBClusterNotFoundFault", message: "DBCluster \(wanted) not found.", status: 404) }
        }
        for filter in Self.filters(in: parameters) {
            switch filter.name {
            case "db-cluster-id": selected = selected.filter { filter.values.map(Self.identifier).contains($0.cluster.identifier) }
            case "engine": selected = selected.filter { filter.values.contains($0.engine) }
            case "db-cluster-resource-id": selected = selected.filter { filter.values.contains($0.cluster.resourceID) }
            case "clone-group-id", "domain": selected = []
            default: throw StandInAWSError(code: "InvalidParameterValue", message: "Unrecognized filter name: \(filter.name)")
            }
        }
        let (page, marker) = try page(selected, parameters: parameters)
        return document("DescribeDBClusters") { xml in
            xml.group("DBClusters") { xml in
                for view in page { cluster(view, into: &xml) }
            }
            xml.element("Marker", marker)
        }
    }

    /// `DescribeDBInstances`: by `DBInstanceIdentifier`, filtered by `db-cluster-id`, `db-instance-id`,
    /// `dbi-resource-id`, `engine` or `domain`, in pages.
    func describeInstances(_ parameters: [(name: String, value: String)]) throws(StandInAWSError) -> String {
        var selected = views.flatMap { view in view.cluster.instances.map { (view, $0) } }
        if let wanted = Self.value("DBInstanceIdentifier", in: parameters).map(Self.identifier) {
            selected = selected.filter { $0.1.identifier == wanted }
            guard !selected.isEmpty else { throw StandInAWSError(code: "DBInstanceNotFound", message: "DBInstance \(wanted) not found.", status: 404) }
        }
        for filter in Self.filters(in: parameters) {
            switch filter.name {
            case "db-cluster-id": selected = selected.filter { filter.values.map(Self.identifier).contains($0.0.cluster.identifier) }
            case "db-instance-id": selected = selected.filter { filter.values.map(Self.identifier).contains($0.1.identifier) }
            case "dbi-resource-id": selected = selected.filter { filter.values.contains(Self.resourceID(of: $0.1)) }
            case "engine": selected = selected.filter { filter.values.contains($0.0.engine) }
            case "domain": selected = []
            default: throw StandInAWSError(code: "InvalidParameterValue", message: "Unrecognized filter name: \(filter.name)")
            }
        }
        let (page, marker) = try page(selected, parameters: parameters)
        return document("DescribeDBInstances") { xml in
            xml.group("DBInstances") { xml in
                for (view, instance) in page { self.instance(instance, of: view, into: &xml) }
            }
            xml.element("Marker", marker)
        }
    }

    /// `DescribeDBClusterEndpoints`: each cluster’s writer and reader endpoints and its custom endpoints, by
    /// `DBClusterIdentifier` and `DBClusterEndpointIdentifier`, filtered by `db-cluster-endpoint-type`,
    /// `db-cluster-endpoint-custom-type`, `db-cluster-endpoint-id` or `db-cluster-endpoint-status`, in pages.
    func describeEndpoints(_ parameters: [(name: String, value: String)]) throws(StandInAWSError) -> String {
        var selected = views
        if let wanted = Self.value("DBClusterIdentifier", in: parameters).map(Self.identifier) {
            selected = views.filter { $0.cluster.identifier == wanted }
            guard !selected.isEmpty else { throw StandInAWSError(code: "DBClusterNotFoundFault", message: "DBCluster \(wanted) not found.", status: 404) }
        }
        var entries: [Endpoint] = selected.flatMap(endpoints(of:))
        if let wanted = Self.value("DBClusterEndpointIdentifier", in: parameters) {
            entries = entries.filter { $0.identifier == wanted }
            guard !entries.isEmpty else {
                throw StandInAWSError(code: "DBClusterEndpointNotFoundFault", message: "DBClusterEndpoint \(wanted) not found.", status: 400)
            }
        }
        for filter in Self.filters(in: parameters) {
            let values = filter.values.map { $0.lowercased() }
            switch filter.name {
            case "db-cluster-endpoint-type": entries = entries.filter { values.contains($0.type.lowercased()) }
            case "db-cluster-endpoint-custom-type": entries = entries.filter { values.contains(($0.customType ?? "").lowercased()) }
            case "db-cluster-endpoint-id": entries = entries.filter { filter.values.contains($0.identifier ?? "") }
            case "db-cluster-endpoint-status": if !values.contains("available") { entries = [] }
            default: throw StandInAWSError(code: "InvalidParameterValue", message: "Unrecognized filter name: \(filter.name)")
            }
        }
        let (page, marker) = try page(entries, parameters: parameters)
        return document("DescribeDBClusterEndpoints") { xml in
            xml.group("DBClusterEndpoints") { xml in
                for entry in page { endpoint(entry, into: &xml) }
            }
            xml.element("Marker", marker)
        }
    }

    /// `FailoverDBCluster`’s reply: the cluster as it is now.
    func failoverReply(_ view: StandInClusterView) -> String {
        document("FailoverDBCluster") { xml in cluster(view, into: &xml) }
    }

    /// `RebootDBInstance`’s reply: the instance as it is now.
    func rebootReply(_ instance: AuroraStandInConfiguration.Instance, of view: StandInClusterView) -> String {
        document("RebootDBInstance") { xml in self.instance(instance, of: view, into: &xml) }
    }

    /// An error reply: `<ErrorResponse><Error><Type>…</Type><Code>…</Code><Message>…</Message></Error><RequestId>…`.
    static func errorDocument(_ error: StandInAWSError, namespace: String = StandInRDSAPI.namespace, requestID: String) -> String {
        var xml = StandInXML()
        xml.open("ErrorResponse", namespace: namespace)
        xml.group("Error") { xml in
            xml.element("Type", error.status >= 500 ? "Receiver" : "Sender")
            xml.element("Code", error.code)
            xml.element("Message", error.message)
        }
        xml.element("RequestId", requestID)
        xml.close("ErrorResponse")
        return xml.text
    }

    // MARK: Documents

    /// `<ActionResponse xmlns=…><ActionResult>…</ActionResult><ResponseMetadata><RequestId>…`.
    private func document(_ action: String, requestID: String = standInRequestID(), _ body: (inout StandInXML) -> Void) -> String {
        var xml = StandInXML()
        xml.open(action + "Response", namespace: Self.namespace)
        xml.group(action + "Result", body)
        xml.group("ResponseMetadata") { $0.element("RequestId", requestID) }
        xml.close(action + "Response")
        return xml.text
    }

    private var account: String { configuration.accountID }

    private func arn(_ kind: String, _ name: String) -> String {
        "arn:aws:rds:\(configuration.region):\(account):\(kind):\(name)"
    }

    private func writerEndpoint(_ view: StandInClusterView) -> String { configuration.writerEndpoint(of: view.cluster) }
    private func readerEndpoint(_ view: StandInClusterView) -> String { configuration.readerEndpoint(of: view.cluster) }

    /// A stable made-up resource ID for an instance: "db-" and 26 capitals and digits.
    static func resourceID(of instance: AuroraStandInConfiguration.Instance) -> String {
        let letters = instance.identifier.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return "db-" + String((letters + String(repeating: "0", count: 26)).prefix(26))
    }

    private func parameterGroupFamily(_ view: StandInClusterView) -> String {
        switch view.engine {
        case "aurora-mysql": view.cluster.majorLine >= 8 ? "aurora-mysql8.4" : "aurora-mysql8.0"
        case "aurora-postgresql": "aurora-postgresql16"
        default: "neptune1.4"
        }
    }

    private func zones(_ view: StandInClusterView) -> [String] {
        Array(Set(view.cluster.instances.map(\.availabilityZone))).sorted()
    }

    private func cluster(_ view: StandInClusterView, into xml: inout StandInXML) {
        let cluster = view.cluster
        xml.group("DBCluster") { xml in
            xml.element("AllocatedStorage", 1)
            xml.list("AvailabilityZones", item: "AvailabilityZone", zones(view))
            xml.element("BackupRetentionPeriod", 1)
            xml.element("DBClusterIdentifier", cluster.identifier)
            xml.element("DBClusterParameterGroup", "default." + parameterGroupFamily(view))
            xml.element("DBSubnetGroup", "default")
            xml.element("Status", view.status)
            xml.element("EarliestRestorableTime", "2026-11-30T07:00:00.000Z")
            xml.element("Endpoint", writerEndpoint(view))
            xml.element("ReaderEndpoint", readerEndpoint(view))
            xml.list("CustomEndpoints", item: "member", cluster.customEndpoints.map(configuration.endpoint(of:)))
            xml.element("MultiAZ", zones(view).count > 1)
            xml.element("Engine", view.engine)
            xml.element("EngineVersion", cluster.engineVersion)
            xml.element("LatestRestorableTime", "2026-12-01T11:55:00.000Z")
            xml.element("Port", view.port)
            if !cluster.masterUsername.isEmpty { xml.element("MasterUsername", cluster.masterUsername) }
            xml.element("PreferredBackupWindow", "07:00-07:30")
            xml.element("PreferredMaintenanceWindow", "sun:08:00-sun:08:30")
            xml.group("ReadReplicaIdentifiers") { _ in }
            xml.group("DBClusterMembers") { xml in
                for instance in cluster.instances {
                    xml.group("DBClusterMember") { xml in
                        xml.element("DBInstanceIdentifier", instance.identifier)
                        xml.element("IsClusterWriter", instance.identifier == view.writer)
                        xml.element("DBClusterParameterGroupStatus", "in-sync")
                        xml.element("PromotionTier", instance.promotionTier)
                    }
                }
            }
            xml.group("VpcSecurityGroups") { xml in
                xml.group("VpcSecurityGroupMembership") { xml in
                    xml.element("VpcSecurityGroupId", "sg-0c0ffee0puggled01")
                    xml.element("Status", "active")
                }
            }
            xml.element("HostedZoneId", "Z2R2ITUGPM61AM")
            xml.element("StorageEncrypted", true)
            xml.element("KmsKeyId", "arn:aws:kms:\(configuration.region):\(account):key/0c0ffee0-0000-4000-8000-00000000d0d0")
            xml.element("DbClusterResourceId", cluster.resourceID)
            xml.element("DBClusterArn", arn("cluster", cluster.identifier))
            xml.group("AssociatedRoles") { _ in }
            xml.element("IAMDatabaseAuthenticationEnabled", cluster.iamAuthenticationEnabled)
            xml.element("ClusterCreateTime", "2026-11-30T12:00:00.000Z")
            xml.element("EngineMode", "provisioned")
            xml.element("DeletionProtection", false)
            xml.element("HttpEndpointEnabled", false)
            xml.element("CopyTagsToSnapshot", false)
            xml.element("CrossAccountClone", false)
            xml.group("DomainMemberships") { _ in }
            xml.group("TagList") { _ in }
            if let scaling = cluster.serverless {
                xml.group("ServerlessV2ScalingConfiguration") { xml in
                    xml.element("MinCapacity", String(format: "%.1f", scaling.minCapacity))
                    xml.element("MaxCapacity", String(format: "%.1f", scaling.maxCapacity))
                    if scaling.pausesWhenIdle { xml.element("SecondsUntilAutoPause", scaling.secondsUntilAutoPause ?? 300) }
                }
                xml.element("ServerlessV2PlatformVersion", "3")
            }
            if let secret = cluster.managedSecretARN {
                xml.group("MasterUserSecret") { xml in
                    xml.element("SecretArn", secret)
                    xml.element("SecretStatus", "active")
                    xml.element("KmsKeyId", "arn:aws:kms:\(configuration.region):\(account):key/0c0ffee0-0000-4000-8000-00000000d0d1")
                }
            }
            xml.element("NetworkType", "IPV4")
            if view.engine == "aurora-mysql" { xml.element("EngineLifecycleSupport", "open-source-rds-extended-support") }
        }
    }

    private func instance(_ instance: AuroraStandInConfiguration.Instance, of view: StandInClusterView, into xml: inout StandInXML) {
        xml.group("DBInstance") { xml in
            xml.element("DBInstanceIdentifier", instance.identifier)
            xml.element("DBInstanceClass", instance.instanceClass)
            xml.element("Engine", view.engine)
            xml.element("DBInstanceStatus", view.instanceStatuses[instance.identifier] ?? "available")
            if !view.cluster.masterUsername.isEmpty { xml.element("MasterUsername", view.cluster.masterUsername) }
            xml.group("Endpoint") { xml in
                xml.element("Address", configuration.endpoint(of: instance))
                xml.element("Port", view.port)
                xml.element("HostedZoneId", "Z2R2ITUGPM61AM")
            }
            xml.element("AllocatedStorage", 1)
            xml.element("InstanceCreateTime", "2026-11-30T12:10:00.000Z")
            xml.element("PreferredBackupWindow", "07:00-07:30")
            xml.element("BackupRetentionPeriod", 1)
            xml.group("DBSecurityGroups") { _ in }
            xml.group("VpcSecurityGroups") { xml in
                xml.group("VpcSecurityGroupMembership") { xml in
                    xml.element("VpcSecurityGroupId", "sg-0c0ffee0puggled01")
                    xml.element("Status", "active")
                }
            }
            xml.group("DBParameterGroups") { xml in
                xml.group("DBParameterGroup") { xml in
                    xml.element("DBParameterGroupName", "default." + parameterGroupFamily(view))
                    xml.element("ParameterApplyStatus", "in-sync")
                }
            }
            xml.element("AvailabilityZone", instance.availabilityZone)
            xml.group("DBSubnetGroup") { xml in
                xml.element("DBSubnetGroupName", "default")
                xml.element("DBSubnetGroupDescription", "default")
                xml.element("VpcId", "vpc-0c0ffee0puggledb")
                xml.element("SubnetGroupStatus", "Complete")
            }
            xml.element("PreferredMaintenanceWindow", "sun:08:00-sun:08:30")
            xml.group("PendingModifiedValues") { _ in }
            xml.element("MultiAZ", false)
            xml.element("EngineVersion", view.cluster.engineVersion)
            xml.element("AutoMinorVersionUpgrade", true)
            xml.group("ReadReplicaDBInstanceIdentifiers") { _ in }
            xml.element("LicenseModel", view.engine == "aurora-postgresql" ? "postgresql-license" : "general-public-license")
            xml.group("OptionGroupMemberships") { xml in
                xml.group("OptionGroupMembership") { xml in
                    xml.element("OptionGroupName", "default:" + view.engine + "-" + (view.cluster.engineVersion.split(separator: ".").prefix(2).joined(separator: "-")))
                    xml.element("Status", "in-sync")
                }
            }
            xml.element("PubliclyAccessible", true)
            xml.element("StorageType", "aurora")
            xml.element("DbInstancePort", 0)
            xml.element("DBClusterIdentifier", view.cluster.identifier)
            xml.element("StorageEncrypted", true)
            xml.element("KmsKeyId", "arn:aws:kms:\(configuration.region):\(account):key/0c0ffee0-0000-4000-8000-00000000d0d0")
            xml.element("DbiResourceId", Self.resourceID(of: instance))
            xml.element("CACertificateIdentifier", "rds-ca-rsa2048-g1")
            xml.group("DomainMemberships") { _ in }
            xml.element("CopyTagsToSnapshot", false)
            xml.element("MonitoringInterval", 0)
            xml.element("PromotionTier", instance.promotionTier)
            xml.element("DBInstanceArn", arn("db", instance.identifier))
            xml.element("IAMDatabaseAuthenticationEnabled", view.cluster.iamAuthenticationEnabled)
            xml.element("PerformanceInsightsEnabled", false)
            xml.element("DeletionProtection", false)
            xml.group("AssociatedRoles") { _ in }
            xml.group("TagList") { _ in }
            xml.group("CertificateDetails") { xml in
                xml.element("CAIdentifier", "rds-ca-rsa2048-g1")
                xml.element("ValidTill", "2027-11-30T12:00:00Z")
            }
            xml.element("NetworkType", "IPV4")
            xml.element("DedicatedLogVolume", false)
            if view.engine == "aurora-mysql" { xml.element("EngineLifecycleSupport", "open-source-rds-extended-support") }
        }
    }

    /// One entry of `DescribeDBClusterEndpoints`.
    struct Endpoint: Sendable {
        var cluster: String
        /// The custom endpoint’s name; nil for the writer and reader endpoints.
        var identifier: String?
        var address: String
        /// "WRITER", "READER" or "CUSTOM".
        var type: String
        /// "READER" or "ANY", for a custom endpoint.
        var customType: String?
        var members: [String]
    }

    private func endpoints(of view: StandInClusterView) -> [Endpoint] {
        [Endpoint(cluster: view.cluster.identifier, address: writerEndpoint(view), type: "WRITER", members: []),
         Endpoint(cluster: view.cluster.identifier, address: readerEndpoint(view), type: "READER", members: [])]
            + view.cluster.customEndpoints.map { custom in
                Endpoint(cluster: view.cluster.identifier, identifier: custom.name, address: configuration.endpoint(of: custom), type: "CUSTOM",
                         customType: custom.type.uppercased(), members: custom.members)
            }
    }

    private func endpoint(_ entry: Endpoint, into xml: inout StandInXML) {
        xml.group("DBClusterEndpointList") { xml in
            xml.element("DBClusterEndpointIdentifier", entry.identifier)
            xml.element("DBClusterIdentifier", entry.cluster)
            if let identifier = entry.identifier {
                xml.element("DBClusterEndpointResourceIdentifier", "cluster-endpoint-" + identifier.uppercased().filter { $0.isLetter || $0.isNumber })
            }
            xml.element("Endpoint", entry.address)
            xml.element("Status", "available")
            xml.element("EndpointType", entry.type)
            if entry.type == "CUSTOM" {
                xml.element("CustomEndpointType", entry.customType)
                xml.list("StaticMembers", item: "member", entry.members)
                xml.list("ExcludedMembers", item: "member", [])
                xml.element("DBClusterEndpointArn", arn("cluster-endpoint", entry.identifier ?? ""))
            }
        }
    }
}

// MARK: AWS Secrets Manager

/// AWS Secrets Manager’s `GetSecretValue` for the clusters’ managed master secrets (`rds!cluster-…`), by ARN, by
/// partial ARN (without the six-character suffix) or by name. The secret holds the master user’s name and the
/// password of the backend account it plays.
struct StandInSecretsManagerAPI: Sendable {
    let configuration: AuroraStandInConfiguration
    /// The region the request is signed for.
    let region: String

    /// The JSON reply for a request body, or AWS’s error.
    func getSecretValue(_ body: Data) throws(StandInAWSError) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw StandInAWSError(code: "SerializationException", message: "The request body isn’t a JSON object.")
        }
        guard let secretID = object["SecretId"] as? String, !secretID.isEmpty else {
            throw StandInAWSError(code: "ValidationException", message: "1 validation error detected: Value null at ‘secretId’ failed to satisfy constraint: Member must not be null")
        }
        let notFound = StandInAWSError(code: "ResourceNotFoundException", message: "Secrets Manager can’t find the specified secret.")
        guard region == configuration.region || secretID.hasPrefix("arn:aws:secretsmanager:\(configuration.region):"),
              let cluster = configuration.clusters.first(where: { $0.managedSecretARN.map { Self.matches(secretID, arn: $0) } ?? false }),
              let arn = cluster.managedSecretARN else { throw notFound }
        if let stage = object["VersionStage"] as? String, stage != "AWSCURRENT" {
            throw StandInAWSError(code: "ResourceNotFoundException", message: "Secrets Manager can’t find the specified secret value for staging label: \(stage)")
        }
        let versionID = "0c0ffee0-5ec4-4e7a-9d1b-" + String(cluster.resourceID.suffix(12)).lowercased()
        if let wanted = object["VersionId"] as? String, wanted != versionID {
            throw StandInAWSError(code: "ResourceNotFoundException", message: "Secrets Manager can’t find the specified secret value for VersionId: \(wanted)")
        }
        let backend = configuration.backend(for: cluster)
        let secretString = String(decoding: (try? JSONSerialization.data(withJSONObject: ["username": cluster.masterUsername, "password": backend.adminPassword],
                                                                         options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        let reply: [String: Any] = [
            "ARN": arn, "Name": Self.name(of: arn), "VersionId": versionID, "SecretString": secretString, "VersionStages": ["AWSCURRENT"],
            "CreatedDate": 1_764_504_000.0,
        ]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// The secret’s name in its ARN: everything after `secret:`, without the six-character suffix AWS adds.
    static func name(of arn: String) -> String {
        guard let range = arn.range(of: ":secret:") else { return arn }
        let full = arn[range.upperBound...]
        guard let dash = full.lastIndex(of: "-"), full.distance(from: dash, to: full.endIndex) == 7 else { return String(full) }
        return String(full[..<dash])
    }

    /// Whether a `SecretId` names the secret with this ARN.
    static func matches(_ secretID: String, arn: String) -> Bool {
        secretID == arn || secretID == name(of: arn) || (arn.hasPrefix(secretID) && secretID.hasSuffix(name(of: arn)))
    }

    /// The JSON error body.
    static func errorBody(_ error: StandInAWSError) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: ["__type": error.code, "message": error.message], options: [.sortedKeys])) ?? Data(),
               as: UTF8.self)
    }
}

// MARK: STS

/// STS’s `GetCallerIdentity`: who the test keys belong to.
struct StandInSTSAPI: Sendable {
    static let namespace = "https://sts.amazonaws.com/doc/2011-06-15/"
    let configuration: AuroraStandInConfiguration

    func getCallerIdentity() -> String {
        var xml = StandInXML()
        xml.open("GetCallerIdentityResponse", namespace: Self.namespace)
        xml.group("GetCallerIdentityResult") { xml in
            xml.element("Arn", "arn:aws:iam::\(configuration.accountID):user/puggledb-tester")
            xml.element("UserId", "AIDAPUGGLEDBTESTER001")
            xml.element("Account", configuration.accountID)
        }
        xml.group("ResponseMetadata") { $0.element("RequestId", standInRequestID()) }
        xml.close("GetCallerIdentityResponse")
        return xml.text
    }
}
