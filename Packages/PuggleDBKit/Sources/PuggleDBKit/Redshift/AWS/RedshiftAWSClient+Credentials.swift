import Foundation

/// Which database user IAM's temporary credentials are for.
public enum RedshiftAWSCredentialRequest: Hashable, Sendable {
    /// A database user by name (`GetClusterCredentials`), made when it doesn't exist if `autoCreate`, and joining
    /// `groups` for the session. Redshift names the user "IAM:name" ("IAMA:name" when `autoCreate`). A Serverless
    /// workgroup takes this through the cluster API, as the cluster `redshift-serverless-<workgroup>`.
    case databaseUser(String, autoCreate: Bool = false, groups: [String] = [])
    /// The database user that the IAM identity signing the request maps to: `GetClusterCredentialsWithIAM` for a
    /// cluster, `GetCredentials` for a workgroup.
    case iamIdentity
}

/// A database user name and temporary password from IAM, and when they stop working. They sign in once, with the
/// user name and password as any database user's are; a connection opened later needs new ones once these expire.
/// Printing them shows `****` in place of the password.
public struct RedshiftAWSDatabaseCredentials: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The database user as Redshift names it: "IAM:alice", "IAMA:alice", or the IAM identity's.
    public var user: String
    public var password: String
    /// When Redshift stops taking the password.
    public var expiration: Date
    /// When AWS suggests asking for new ones (`NextRefreshTime`); nil when it doesn't say.
    public var nextRefresh: Date?

    public init(user: String, password: String, expiration: Date, nextRefresh: Date? = nil) {
        self.user = user
        self.password = password
        self.expiration = expiration
        self.nextRefresh = nextRefresh
    }

    /// Whether they still sign in at `date` with `margin` seconds to spare, and AWS hasn't asked for new ones yet.
    public func isFresh(at date: Date = Date(), margin: TimeInterval = 60) -> Bool {
        if let nextRefresh, nextRefresh <= date { return false }
        return expiration.timeIntervalSince(date) > margin
    }

    public var description: String {
        "RedshiftAWSDatabaseCredentials(user: \(user), password: \(ConnectionString.redactionMark), expiration: \(expiration))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

extension RedshiftAWSClient {
    /// The shortest and longest that IAM's database credentials last, in seconds; AWS's default is the shortest.
    public static let credentialDurations = 900...3600

    /// Temporary credentials to sign in to `database` (nil or empty: any database the IAM policy allows) on `target`,
    /// for the user `request` names, lasting `durationSeconds` (kept within 900 to 3600; nil for AWS's 900).
    ///
    /// - A cluster: `GetClusterCredentials` for a database user, `GetClusterCredentialsWithIAM` for the IAM identity.
    ///   With only a custom domain, AWS is asked by the domain; when it refuses that, the cluster the domain belongs to
    ///   (`DescribeCustomDomainAssociations`) is asked for instead.
    /// - A workgroup: `GetCredentials` for the IAM identity (by the workgroup's name or its custom domain), and
    ///   `GetClusterCredentials` for the cluster `redshift-serverless-<workgroup>` for a database user.
    ///
    /// Throws `AWSServiceError` with a sentence when AWS refuses (the cluster isn't there, the keys may not get
    /// credentials for that user or database) or something needed is missing.
    public func databaseCredentials(for target: RedshiftAWSTarget, as request: RedshiftAWSCredentialRequest, database: String? = nil,
                                    durationSeconds: Int? = nil) async throws -> RedshiftAWSDatabaseCredentials {
        let database = Self.trimmed(database)
        let duration = durationSeconds.map { min(max($0, Self.credentialDurations.lowerBound), Self.credentialDurations.upperBound) }
        switch (target, request) {
        case (.cluster, .databaseUser(let user, let autoCreate, let groups)):
            let parameters = try clusterCredentialParameters(user: user, autoCreate: autoCreate, groups: groups, database: database, duration: duration)
            return try await clusterCredentials("GetClusterCredentials", parameters, target: target)
        case (.cluster, .iamIdentity):
            var parameters: [(name: String, value: String)] = []
            if !database.isEmpty { parameters.append(("DbName", database)) }
            if let duration { parameters.append(("DurationSeconds", String(duration))) }
            return try await clusterCredentials("GetClusterCredentialsWithIAM", parameters, target: target)
        case (.workgroup, .databaseUser(let user, let autoCreate, let groups)):
            guard !target.name.isEmpty else {
                throw ownError("NoWorkgroup", "Enter the Redshift Serverless workgroup’s name to sign in to it as a database user with IAM.",
                               action: "redshift:GetClusterCredentials")
            }
            let parameters = try clusterCredentialParameters(user: user, autoCreate: autoCreate, groups: groups, database: database, duration: duration)
            return try await clusterCredentials("GetClusterCredentials", parameters, target: .cluster(Self.serverlessClusterPrefix + target.name))
        case (.workgroup, .iamIdentity):
            return try await serverlessCredentials(target: target, database: database, duration: duration)
        }
    }

    /// What the cluster API calls a Serverless workgroup when asked for a database user's credentials:
    /// `redshift-serverless-<workgroup>`.
    static let serverlessClusterPrefix = "redshift-serverless-"

    /// `GetClusterCredentials`' parameters besides the cluster. Throws when there's no user name.
    private func clusterCredentialParameters(user: String, autoCreate: Bool, groups: [String], database: String,
                                             duration: Int?) throws -> [(name: String, value: String)] {
        let user = Self.trimmed(user)
        guard !user.isEmpty else {
            throw ownError("NoDatabaseUser", "Enter the database user to sign in as with IAM.", action: "redshift:GetClusterCredentials")
        }
        var parameters: [(name: String, value: String)] = [("DbUser", user)]
        if !database.isEmpty { parameters.append(("DbName", database)) }
        if let duration { parameters.append(("DurationSeconds", String(duration))) }
        if autoCreate { parameters.append(("AutoCreate", AWSQueryProtocol.bool(true))) }
        let groups = groups.map { Self.trimmed($0) }.filter { !$0.isEmpty }
        parameters += AWSQueryProtocol.list("DbGroups", item: "DbGroup", groups)
        return parameters
    }

    /// Sends a cluster credentials action for the cluster `target` names: by its identifier when it has one, else by its
    /// custom domain, then by the identifier the domain's association gives when AWS refuses the domain.
    private func clusterCredentials(_ action: String, _ parameters: [(name: String, value: String)],
                                    target: RedshiftAWSTarget) async throws -> RedshiftAWSDatabaseCredentials {
        if !target.name.isEmpty {
            let result = try await redshift(action, parameters + [("ClusterIdentifier", target.name)], resource: target.name)
            return try Self.databaseCredentials(in: result, action: "redshift:" + action, region: region)
        }
        guard let domain = target.customDomain else {
            throw ownError("NoCluster", "Enter the Amazon Redshift cluster’s identifier to sign in to it with IAM.", action: "redshift:" + action)
        }
        do {
            let result = try await redshift(action, parameters + [("CustomDomainName", domain)], resource: domain)
            return try Self.databaseCredentials(in: result, action: "redshift:" + action, region: region)
        } catch let error as AWSServiceError where Self.mayAskAnotherWay(after: error) {
            guard let identifier = try? await clusterIdentifier(forCustomDomain: domain) else { throw error }
            let result = try await redshift(action, parameters + [("ClusterIdentifier", identifier)], resource: identifier)
            return try Self.databaseCredentials(in: result, action: "redshift:" + action, region: region)
        }
    }

    /// `GetCredentials` for a workgroup's IAM identity: by the workgroup's name when it has one, else by its custom
    /// domain, then by the name the domain's association gives when AWS refuses the domain.
    private func serverlessCredentials(target: RedshiftAWSTarget, database: String, duration: Int?) async throws -> RedshiftAWSDatabaseCredentials {
        var input: [String: JSONInput] = [:]
        if !database.isEmpty { input["dbName"] = .string(database) }
        if let duration { input["durationSeconds"] = .int(duration) }
        if !target.name.isEmpty {
            input["workgroupName"] = .string(target.name)
            let reply = try await serverless("GetCredentials", input, resource: target.name)
            return try Self.databaseCredentials(in: reply, region: region)
        }
        guard let domain = target.customDomain else {
            throw ownError("NoWorkgroup", "Enter the Redshift Serverless workgroup’s name to sign in to it with IAM.",
                           action: "redshift-serverless:GetCredentials")
        }
        do {
            var byDomain = input
            byDomain["customDomainName"] = .string(domain)
            let reply = try await serverless("GetCredentials", byDomain, resource: domain)
            return try Self.databaseCredentials(in: reply, region: region)
        } catch let error as AWSServiceError where Self.mayAskAnotherWay(after: error) {
            guard let name = try? await workgroupName(forCustomDomain: domain) else { throw error }
            input["workgroupName"] = .string(name)
            let reply = try await serverless("GetCredentials", input, resource: name)
            return try Self.databaseCredentials(in: reply, region: region)
        }
    }

    /// Whether a refusal of a request by custom domain may go away when the cluster or workgroup is named instead: not
    /// when AWS refused the keys, turned the request away for now, or failed on its side.
    static func mayAskAnotherWay(after error: AWSServiceError) -> Bool {
        !error.code.hasPrefix(AWSServiceError.ownPrefix) && !error.isCredentialFailure && !error.isThrottled && !error.isServerFault
    }

    /// The credentials in a cluster credentials result (`DbUser`, `DbPassword`, `Expiration`, `NextRefreshTime`).
    static func databaseCredentials(in result: AWSXMLElement, action: String, region: String) throws -> RedshiftAWSDatabaseCredentials {
        guard let user = result.string("DbUser"), let password = result.string("DbPassword") else {
            throw AWSServiceError.unreadableReply(action: action, status: 200, region: region)
        }
        // AWS always says when they expire; failing that, they last AWS's shortest time.
        let expiration = result.date("Expiration") ?? Date().addingTimeInterval(TimeInterval(credentialDurations.lowerBound))
        return RedshiftAWSDatabaseCredentials(user: user, password: password, expiration: expiration, nextRefresh: result.date("NextRefreshTime"))
    }

    /// The credentials in a `GetCredentials` reply (`dbUser`, `dbPassword`, and the times as seconds since 1970).
    static func databaseCredentials(in reply: AWSJSONValue, region: String) throws -> RedshiftAWSDatabaseCredentials {
        guard let user = reply.string("dbUser"), let password = reply.string("dbPassword") else {
            throw AWSServiceError.unreadableReply(action: "redshift-serverless:GetCredentials", status: 200, region: region)
        }
        let expiration = reply.date("expiration") ?? Date().addingTimeInterval(TimeInterval(credentialDurations.lowerBound))
        return RedshiftAWSDatabaseCredentials(user: user, password: password, expiration: expiration, nextRefresh: reply.date("nextRefreshTime"))
    }

    // MARK: Custom domains

    /// The identifier of the cluster a custom domain name reaches (`DescribeCustomDomainAssociations`). Throws
    /// `AWSServiceError` when no cluster in the region uses the domain.
    public func clusterIdentifier(forCustomDomain domain: String) async throws -> String {
        let domain = RedshiftAWSTarget.cluster("", customDomain: domain).customDomain ?? ""
        let action = "redshift:DescribeCustomDomainAssociations"
        guard !domain.isEmpty else { throw ownError("NoCustomDomain", "Enter the custom domain name.", action: action) }
        let associations = try await redshiftList("DescribeCustomDomainAssociations", list: "Associations", [("CustomDomainName", domain)],
                                                  resource: domain)
        let found = associations.flatMap { $0.items("CertificateAssociations") }.first { association in
            association.string("CustomDomainName")?.lowercased() == domain && association.string("ClusterIdentifier") != nil
        }
        guard let identifier = found?.string("ClusterIdentifier") else {
            throw AWSServiceError(code: "CustomDomainAssociationNotFoundFault", message: "", status: 404, action: action, region: region,
                                  resourceName: domain)
        }
        return identifier
    }

    /// The name of the workgroup a custom domain name reaches (`ListCustomDomainAssociations`). Throws
    /// `AWSServiceError` when no workgroup in the region uses the domain.
    public func workgroupName(forCustomDomain domain: String) async throws -> String {
        let domain = RedshiftAWSTarget.workgroup("", customDomain: domain).customDomain ?? ""
        let action = "redshift-serverless:ListCustomDomainAssociations"
        guard !domain.isEmpty else { throw ownError("NoCustomDomain", "Enter the custom domain name.", action: action) }
        let associations = try await serverlessList("ListCustomDomainAssociations", list: "associations", ["customDomainName": .string(domain)],
                                                    resource: domain)
        guard let name = associations.first(where: { $0.string("customDomainName")?.lowercased() == domain })?.string("workgroupName") else {
            throw ownError(Self.customDomainNotFound, "No Redshift Serverless workgroup in \(region) uses the custom domain “\(domain)”. Check the host "
                + "name and the region.", action: action, resource: domain)
        }
        return name
    }

    /// The code (after “PuggleDB.”) of the error for a custom domain no workgroup uses.
    static let customDomainNotFound = "CustomDomainNotFound"

    // MARK: Endpoints

    /// Where `target` takes connections (`DescribeClusters` or `GetWorkgroup`): its endpoint's host and port. Throws
    /// `AWSServiceError` with a sentence when it can't take any now (a paused cluster, one still being made or being
    /// deleted) or AWS has no endpoint for it.
    public func endpoint(of target: RedshiftAWSTarget) async throws -> (host: String, port: Int) {
        let name = try await resolvedName(of: target)
        let address: String?
        let port: Int?
        let blocker: String?
        let action: String
        if target.isServerless {
            let workgroup = try await workgroup(name)
            (address, port, blocker, action) = (workgroup.address, workgroup.port, workgroup.connectionBlocker, "redshift-serverless:GetWorkgroup")
        } else {
            let cluster = try await cluster(name)
            (address, port, blocker, action) = (cluster.address, cluster.port, cluster.connectionBlocker, "redshift:DescribeClusters")
        }
        if let blocker { throw ownError("Unavailable", blocker, action: action, resource: name) }
        guard let address, !address.isEmpty else {
            throw ownError("NoEndpoint", "AWS has no endpoint for " + target.phrase + " yet. Try again when it’s available.", action: action,
                           resource: name)
        }
        return (address, port ?? 5439)
    }

    /// A sentence saying why `target` can't take connections now, as AWS describes it ("The Amazon Redshift cluster
    /// “examplecluster” is paused…"), or that it isn't there; nil when AWS says it's available, or can't tell (the keys
    /// may not ask, AWS can't be reached). Asked only after a connection failed, to say why.
    public func unavailability(of target: RedshiftAWSTarget) async -> String? {
        do {
            let name = try await resolvedName(of: target)
            if target.isServerless { return try await workgroup(name).unavailableSentence }
            return try await cluster(name).unavailableSentence
        } catch let error as AWSServiceError where error.isNotFound || error.code == AWSServiceError.ownPrefix + Self.customDomainNotFound {
            return error.errorDescription
        } catch {
            return nil
        }
    }

    /// The cluster's identifier or the workgroup's name, found by the custom domain when that's all `target` has.
    private func resolvedName(of target: RedshiftAWSTarget) async throws -> String {
        if !target.name.isEmpty { return target.name }
        if target.isServerless { return try await workgroupName(forCustomDomain: target.customDomain ?? "") }
        return try await clusterIdentifier(forCustomDomain: target.customDomain ?? "")
    }
}
