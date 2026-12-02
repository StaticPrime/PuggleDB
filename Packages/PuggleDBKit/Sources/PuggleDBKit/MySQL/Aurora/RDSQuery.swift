import Foundation

/// The RDS API’s AWS Query protocol (version 2014-10-31): requests are form-encoded `POST /` bodies naming the action,
/// lists are numbered (`Filters.Filter.1.Name`), and replies are XML, `<ActionResponse><ActionResult>…`. This reads
/// the replies into Aurora’s data types.
enum RDSQuery {
    /// The API version every request names.
    static let version = "2014-10-31"
    /// The engine of Aurora MySQL clusters and instances (3 and 8.4 alike).
    static let auroraMySQLEngine = "aurora-mysql"
    /// The content type of every request.
    static let contentType = "application/x-www-form-urlencoded; charset=utf-8"

    // MARK: Requests

    /// The body for `action` with `parameters`: `Action=…&Version=2014-10-31&…`, every name and value RFC 3986-encoded.
    static func form(_ action: String, _ parameters: [(name: String, value: String)]) -> Data {
        let pairs = [("Action", action), ("Version", version)] + parameters
        return Data(pairs.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&").utf8)
    }

    /// Filters as the protocol numbers them: `Filters.Filter.1.Name=engine&Filters.Filter.1.Values.Value.1=aurora-mysql`.
    static func filters(_ filters: [(name: String, values: [String])]) -> [(name: String, value: String)] {
        var parameters: [(name: String, value: String)] = []
        for (filterIndex, filter) in filters.enumerated() {
            let prefix = "Filters.Filter.\(filterIndex + 1)."
            parameters.append((prefix + "Name", filter.name))
            for (valueIndex, value) in filter.values.enumerated() {
                parameters.append((prefix + "Values.Value.\(valueIndex + 1)", value))
            }
        }
        return parameters
    }

    // MARK: Replies

    /// The `<ActionResult>` element of a reply to `action`; nil when the reply isn’t one (not XML, or another shape).
    static func result(_ action: String, in data: Data) -> AWSXMLElement? {
        guard let root = AWSXMLElement.parse(data), root.name == action + "Response" else { return nil }
        return root.child(action + "Result") ?? AWSXMLElement(name: action + "Result")
    }

    /// A `<DBCluster>`: its identity, state, endpoints, engine, sign-in settings, serverless scaling and members. Its
    /// custom endpoints are only addresses here (`CustomEndpoints`), named by their first label with no type or status,
    /// until `DescribeDBClusterEndpoints` describes them; its instances come from `DescribeDBInstances`.
    static func cluster(from element: AWSXMLElement) -> AuroraCluster {
        var serverless: AuroraServerlessScaling?
        if let scaling = element.child("ServerlessV2ScalingConfiguration"), let minimum = scaling.double("MinCapacity"),
           let maximum = scaling.double("MaxCapacity") {
            serverless = AuroraServerlessScaling(minCapacity: minimum, maxCapacity: maximum, secondsUntilAutoPause: scaling.int("SecondsUntilAutoPause"))
        }
        let members = element.items("DBClusterMembers").compactMap { member -> AuroraClusterMember? in
            guard let id = member.string("DBInstanceIdentifier") else { return nil }
            return AuroraClusterMember(instanceID: id, isWriter: member.bool("IsClusterWriter") ?? false, promotionTier: member.int("PromotionTier") ?? 1)
        }
        let customEndpoints = element.items("CustomEndpoints").compactMap { item -> AuroraEndpoint? in
            let address = item.trimmedText
            guard !address.isEmpty else { return nil }
            return AuroraEndpoint(name: firstLabel(of: address), address: address, type: "", status: "")
        }
        return AuroraCluster(identifier: element.string("DBClusterIdentifier") ?? "",
                             resourceID: element.string("DbClusterResourceId") ?? "",
                             engine: element.string("Engine") ?? "",
                             engineVersion: element.string("EngineVersion") ?? "",
                             engineMode: element.string("EngineMode") ?? "provisioned",
                             status: element.string("Status") ?? "",
                             endpoint: element.string("Endpoint") ?? "",
                             readerEndpoint: element.string("ReaderEndpoint"),
                             port: element.int("Port") ?? MySQLProfile.defaultPort,
                             masterUsername: element.string("MasterUsername") ?? "",
                             masterUserSecretARN: element.child("MasterUserSecret")?.string("SecretArn"),
                             iamAuthenticationEnabled: element.bool("IAMDatabaseAuthenticationEnabled") ?? false,
                             serverless: serverless,
                             members: sortedMembers(members),
                             customEndpoints: customEndpoints.sorted { $0.name < $1.name })
    }

    /// A `<DBInstance>`, and the cluster it belongs to (`DBClusterIdentifier`).
    static func instance(from element: AWSXMLElement) -> (instance: AuroraInstance, clusterID: String?) {
        let endpoint = element.child("Endpoint")
        let instance = AuroraInstance(id: element.string("DBInstanceIdentifier") ?? "",
                                      instanceClass: element.string("DBInstanceClass") ?? "",
                                      status: element.string("DBInstanceStatus") ?? "",
                                      endpoint: endpoint?.string("Address"),
                                      port: endpoint?.int("Port"),
                                      availabilityZone: element.string("AvailabilityZone"),
                                      publiclyAccessible: element.bool("PubliclyAccessible") ?? false)
        return (instance, element.string("DBClusterIdentifier"))
    }

    /// A `<DBClusterEndpoint>` (listed as `<DBClusterEndpointList>` items): the endpoint, the cluster it belongs to,
    /// and its kind (`WRITER`, `READER` or `CUSTOM`).
    static func endpoint(from element: AWSXMLElement) -> (endpoint: AuroraEndpoint, clusterID: String?, kind: String) {
        let address = element.string("Endpoint") ?? ""
        let endpoint = AuroraEndpoint(name: element.string("DBClusterEndpointIdentifier") ?? firstLabel(of: address), address: address,
                                      type: element.string("CustomEndpointType") ?? "", status: element.string("Status") ?? "")
        return (endpoint, element.string("DBClusterIdentifier"), (element.string("EndpointType") ?? "").uppercased())
    }

    /// The members with the writer first, then by identifier.
    static func sortedMembers(_ members: [AuroraClusterMember]) -> [AuroraClusterMember] {
        members.sorted { lhs, rhs in lhs.isWriter != rhs.isWriter ? lhs.isWriter : lhs.instanceID < rhs.instanceID }
    }

    /// "puggledb-analytics" in "puggledb-analytics.cluster-custom-c0ffee123abc.us-east-1.rds.amazonaws.com".
    static func firstLabel(of address: String) -> String {
        String(address.prefix { $0 != "." })
    }
}

/// The parts of an Amazon Resource Name, `arn:<partition>:<service>:<region>:<account>:<resource>`: a cluster’s
/// (`arn:aws:rds:us-east-1:123456789012:cluster:puggledb-test`) or a secret’s
/// (`arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-…`).
struct AWSARN: Hashable, Sendable {
    /// "aws", "aws-cn", "aws-us-gov".
    var partition: String
    /// "rds", "secretsmanager".
    var service: String
    /// "us-east-1"; empty for resources that have none.
    var region: String
    /// The account’s 12 digits.
    var account: String
    /// "cluster:puggledb-test", "secret:rds!cluster-….".
    var resource: String

    /// The ARN’s parts; nil for text that isn’t an ARN.
    init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == "arn", !parts[2].isEmpty, !parts[5].isEmpty else { return nil }
        partition = String(parts[1])
        service = String(parts[2])
        region = String(parts[3])
        account = String(parts[4])
        resource = String(parts[5])
    }

    /// The resource’s name after its type: "puggledb-test" in "cluster:puggledb-test".
    var resourceName: String {
        guard let colon = resource.firstIndex(of: ":") ?? resource.firstIndex(of: "/") else { return resource }
        return String(resource[resource.index(after: colon)...])
    }
}
