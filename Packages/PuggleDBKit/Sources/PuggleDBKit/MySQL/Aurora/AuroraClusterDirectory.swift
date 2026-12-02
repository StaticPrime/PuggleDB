import Foundation

/// The Aurora MySQL clusters an AWS account has in a region, from the RDS API (the AWS Query protocol: form-encoded
/// `POST /` requests, XML replies, `Marker` pages), and the actions on them PuggleDB offers: a failover and an instance’s
/// reboot. Only `aurora-mysql` clusters are listed (the API also lists clusters of AWS’s other engines). It calls AWS
/// only when the person asks.
///
/// Keys whose IAM policy names only some clusters still work: when listing every instance or custom endpoint at once
/// is denied, each cluster’s are asked for by its identifier, and each instance by its own; what still can’t be read is
/// left out rather than failing the whole list.
public struct AuroraClusterDirectory: Sendable {
    /// Sends the requests (tests shorten its waits).
    var http = AWSHTTPClient()
    /// How many records a page asks for: the RDS API’s most.
    var pageSize = 100

    public init() {}

    // MARK: Clusters

    /// Every Aurora MySQL cluster in the region, with its members (the writer first), custom endpoints and instances,
    /// in identifier order: `DescribeDBClusters` filtered to the `aurora-mysql` engine, then the region’s Aurora MySQL
    /// instances (`DescribeDBInstances`) and custom endpoints (`DescribeDBClusterEndpoints`), every page of each.
    /// Throws `AWSServiceError` with a sentence for keys AWS refuses or permissions they lack.
    public func clusters(region: String, credentials: AWSCredentials) async throws -> [AuroraCluster] {
        let region = AWSRegion.named(region).code
        let listed = try await describeAll("DescribeDBClusters", list: "DBClusters",
                                           parameters: RDSQuery.filters([("engine", [RDSQuery.auroraMySQLEngine])]), region: region,
                                           credentials: credentials)
        var clusters = listed.map(RDSQuery.cluster(from:)).filter { $0.engine == RDSQuery.auroraMySQLEngine && !$0.identifier.isEmpty }
        guard !clusters.isEmpty else { return [] }
        let instances = try await instancesByCluster(clusters, region: region, credentials: credentials)
        let endpoints = try await customEndpointsByCluster(clusters, region: region, credentials: credentials)
        for index in clusters.indices {
            let id = clusters[index].identifier
            clusters[index].instances = instances[id] ?? []
            if let described = endpoints[id] { clusters[index].customEndpoints = described }
        }
        return clusters.sorted { $0.identifier < $1.identifier }
    }

    /// One cluster, by identifier or ARN (an ARN is asked for in its own region, whatever `region` says), with its
    /// members, custom endpoints and instances. Throws `AWSServiceError` with a sentence when there’s no such cluster
    /// (`DBClusterNotFoundFault`) or it isn’t Aurora MySQL (`PuggleDB.NotAuroraMySQL`), and before asking AWS when the
    /// identifier is empty.
    public func cluster(_ identifier: String, region: String, credentials: AWSCredentials) async throws -> AuroraCluster {
        let (identifier, name, region) = try Self.target(identifier, region: region, missing: "Enter the cluster’s identifier.")
        let listed: [AWSXMLElement]
        do {
            listed = try await describeAll("DescribeDBClusters", list: "DBClusters", parameters: [("DBClusterIdentifier", identifier)], region: region,
                                           credentials: credentials)
        } catch var error as AWSServiceError where error.isNotFound {
            error.resourceName = name
            throw error
        }
        guard let element = listed.first else {
            throw AWSServiceError(code: "DBClusterNotFoundFault", message: "", status: 404, action: "rds:DescribeDBClusters", region: region,
                                  resourceName: name)
        }
        var cluster = RDSQuery.cluster(from: element)
        guard cluster.engine == RDSQuery.auroraMySQLEngine else {
            throw AWSServiceError(code: AWSServiceError.ownPrefix + "NotAuroraMySQL",
                                  message: "“\(cluster.identifier.isEmpty ? name : cluster.identifier)” isn’t an Aurora MySQL cluster.", status: 200,
                                  action: "rds:DescribeDBClusters", region: region, resourceName: name)
        }
        cluster.instances = try await instances(of: cluster, region: region, credentials: credentials)
        if let described = try await customEndpoints(of: cluster, region: region, credentials: credentials) {
            cluster.customEndpoints = described
        }
        return cluster
    }

    // MARK: Actions

    /// Starts a failover (`FailoverDBCluster`) to `instance`, or to the reader Aurora picks by promotion tier when it’s
    /// nil, and returns the cluster as AWS describes it then (usually "failing-over"), with its members but without its
    /// instances and custom endpoints, which this reply doesn’t describe: keep the ones you have. The failover itself
    /// takes up to a minute. It’s tried again only when AWS throttled it, so it’s never started twice.
    public func failover(cluster identifier: String, to instance: String?, region: String, credentials: AWSCredentials) async throws -> AuroraCluster {
        let (identifier, name, region) = try Self.target(identifier, region: region, missing: "Enter the cluster’s identifier.")
        var parameters: [(name: String, value: String)] = [("DBClusterIdentifier", identifier)]
        let target = instance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !target.isEmpty { parameters.append(("TargetDBInstanceIdentifier", target)) }
        let result: AWSXMLElement
        do {
            result = try await call("FailoverDBCluster", parameters, region: region, credentials: credentials, changes: true)
        } catch var error as AWSServiceError where error.isNotFound {
            error.resourceName = error.code == "DBInstanceNotFoundFault" && !target.isEmpty ? target : name
            throw error
        }
        guard let element = result.child("DBCluster") else {
            throw AWSServiceError.unreadableReply(action: "rds:FailoverDBCluster", status: 200, region: region)
        }
        return RDSQuery.cluster(from: element)
    }

    /// Reboots an instance (`RebootDBInstance`) and returns it as AWS describes it then (usually "rebooting"). With
    /// `forcingFailover`, a writer hands its role to a reader first (`ForceFailover`). It’s tried again only when AWS
    /// throttled it, so it’s never rebooted twice.
    public func rebootInstance(_ identifier: String, forcingFailover: Bool = false, region: String,
                               credentials: AWSCredentials) async throws -> AuroraInstance {
        let (identifier, name, region) = try Self.target(identifier, region: region, missing: "Enter the instance’s identifier.")
        var parameters: [(name: String, value: String)] = [("DBInstanceIdentifier", identifier)]
        if forcingFailover { parameters.append(("ForceFailover", "true")) }
        let result: AWSXMLElement
        do {
            result = try await call("RebootDBInstance", parameters, region: region, credentials: credentials, changes: true)
        } catch var error as AWSServiceError where error.isNotFound {
            error.resourceName = name
            throw error
        }
        guard let element = result.child("DBInstance") else {
            throw AWSServiceError.unreadableReply(action: "rds:RebootDBInstance", status: 200, region: region)
        }
        return RDSQuery.instance(from: element).instance
    }

    // MARK: Instances

    /// The instances of every cluster, by cluster identifier: the region’s Aurora MySQL instances at once, or, when the
    /// keys may not list them all, each cluster’s.
    private func instancesByCluster(_ clusters: [AuroraCluster], region: String, credentials: AWSCredentials) async throws -> [String: [AuroraInstance]] {
        do {
            let listed = try await describeAll("DescribeDBInstances", list: "DBInstances",
                                               parameters: RDSQuery.filters([("engine", [RDSQuery.auroraMySQLEngine])]), region: region,
                                               credentials: credentials)
            var byCluster: [String: [AuroraInstance]] = [:]
            for element in listed {
                let (instance, clusterID) = RDSQuery.instance(from: element)
                guard let clusterID, !instance.id.isEmpty else { continue }
                byCluster[clusterID, default: []].append(instance)
            }
            return byCluster.mapValues { $0.sorted { $0.id < $1.id } }
        } catch let error as AWSServiceError where error.isAccessDenied {
            var byCluster: [String: [AuroraInstance]] = [:]
            for cluster in clusters {
                byCluster[cluster.identifier] = try await instances(of: cluster, region: region, credentials: credentials)
            }
            return byCluster
        }
    }

    /// One cluster’s instances, in identifier order: by the `db-cluster-id` filter, or, when the keys may only describe
    /// instances they name, member by member. An instance the keys may not describe is left out.
    private func instances(of cluster: AuroraCluster, region: String, credentials: AWSCredentials) async throws -> [AuroraInstance] {
        do {
            let listed = try await describeAll("DescribeDBInstances", list: "DBInstances",
                                               parameters: RDSQuery.filters([("db-cluster-id", [cluster.identifier])]), region: region,
                                               credentials: credentials)
            return listed.map { RDSQuery.instance(from: $0).instance }.filter { !$0.id.isEmpty }.sorted { $0.id < $1.id }
        } catch let error as AWSServiceError where error.isAccessDenied {
            var instances: [AuroraInstance] = []
            for member in cluster.members {
                do {
                    let listed = try await describeAll("DescribeDBInstances", list: "DBInstances", parameters: [("DBInstanceIdentifier", member.instanceID)],
                                                       region: region, credentials: credentials)
                    if let element = listed.first { instances.append(RDSQuery.instance(from: element).instance) }
                } catch let error as AWSServiceError where error.isAccessDenied || error.isNotFound {
                    continue
                }
            }
            return instances.sorted { $0.id < $1.id }
        }
    }

    // MARK: Custom endpoints

    /// The custom endpoints of every cluster, by cluster identifier, as `DescribeDBClusterEndpoints` describes them; a
    /// cluster with none described has an empty list. Empty when the keys may not describe endpoints: the clusters keep
    /// the addresses their own descriptions list.
    private func customEndpointsByCluster(_ clusters: [AuroraCluster], region: String, credentials: AWSCredentials) async throws
        -> [String: [AuroraEndpoint]] {
        do {
            let listed = try await describeAll("DescribeDBClusterEndpoints", list: "DBClusterEndpoints",
                                               parameters: RDSQuery.filters([("db-cluster-endpoint-type", ["custom"])]), region: region,
                                               credentials: credentials)
            var byCluster: [String: [AuroraEndpoint]] = [:]
            for cluster in clusters { byCluster[cluster.identifier] = [] }
            for element in listed {
                let (endpoint, clusterID, kind) = RDSQuery.endpoint(from: element)
                guard kind == "CUSTOM", let clusterID, byCluster[clusterID] != nil, !endpoint.address.isEmpty else { continue }
                byCluster[clusterID, default: []].append(endpoint)
            }
            return byCluster.mapValues { $0.sorted { $0.name < $1.name } }
        } catch let error as AWSServiceError where error.isAccessDenied {
            var byCluster: [String: [AuroraEndpoint]] = [:]
            for cluster in clusters {
                if let described = try await customEndpoints(of: cluster, region: region, credentials: credentials) {
                    byCluster[cluster.identifier] = described
                }
            }
            return byCluster
        }
    }

    /// One cluster’s custom endpoints, in name order; nil when the keys may not describe its endpoints, so the cluster
    /// keeps the addresses its own description lists.
    private func customEndpoints(of cluster: AuroraCluster, region: String, credentials: AWSCredentials) async throws -> [AuroraEndpoint]? {
        do {
            let parameters = [("DBClusterIdentifier", cluster.identifier)] + RDSQuery.filters([("db-cluster-endpoint-type", ["custom"])])
            let listed = try await describeAll("DescribeDBClusterEndpoints", list: "DBClusterEndpoints", parameters: parameters, region: region,
                                               credentials: credentials)
            return listed.map(RDSQuery.endpoint(from:)).filter { $0.kind == "CUSTOM" && !$0.endpoint.address.isEmpty }.map(\.endpoint)
                .sorted { $0.name < $1.name }
        } catch let error as AWSServiceError where error.isAccessDenied {
            return nil
        }
    }

    // MARK: Calls

    /// An identifier as typed (trimmed), its name for sentences (an ARN’s resource name), and the region to ask in: an
    /// ARN’s own, else `region`, as its code. Throws `missing` as a sentence for an empty identifier, which
    /// `DescribeDBClusters` would take as “every cluster”.
    private static func target(_ identifier: String, region: String, missing: String) throws -> (identifier: String, name: String, region: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let arn = AWSARN(trimmed)
        let code = AWSRegion.named(arn.map { $0.region.isEmpty ? region : $0.region } ?? region).code
        guard !trimmed.isEmpty else {
            throw AWSServiceError(code: AWSServiceError.ownPrefix + "NoIdentifier", message: missing, status: 0, region: code)
        }
        return (trimmed, arn?.resourceName ?? trimmed, code)
    }

    /// Every item of a `Describe…` action’s list, page by page (`MaxRecords`, then `Marker` until there’s none).
    private func describeAll(_ action: String, list: String, parameters: [(name: String, value: String)], region: String,
                             credentials: AWSCredentials) async throws -> [AWSXMLElement] {
        var items: [AWSXMLElement] = []
        var marker: String?
        var seen: Set<String> = []
        repeat {
            var page = parameters
            page.append(("MaxRecords", String(pageSize)))
            if let marker { page.append(("Marker", marker)) }
            let result = try await call(action, page, region: region, credentials: credentials)
            items += result.items(list)
            marker = result.string("Marker")
            // A marker seen before would only bring the same page back.
            if let next = marker, !seen.insert(next).inserted { break }
        } while marker != nil
        return items
    }

    /// Sends one action and returns its `<ActionResult>`. `changes` marks an action that changes something (a failover,
    /// a reboot), tried again only when AWS throttled it.
    private func call(_ action: String, _ parameters: [(name: String, value: String)], region: String, credentials: AWSCredentials,
                      changes: Bool = false) async throws -> AWSXMLElement {
        let reply = try await http.send(service: "rds", region: region, credentials: credentials, headers: [("content-type", RDSQuery.contentType)],
                                        body: RDSQuery.form(action, parameters), action: "rds:" + action, retriesServerErrors: !changes)
        guard let result = RDSQuery.result(action, in: reply.body) else {
            throw AWSServiceError.unreadableReply(action: "rds:" + action, status: reply.status, region: region)
        }
        return result
    }
}
