import Foundation

/// Where a sign-in signs in to, as the connection says: what the AWS calls and the identity providers need to know.
struct RedshiftSignInTarget: Hashable, Sendable {
    /// What the connection reaches.
    enum Deployment: Hashable, Sendable {
        /// A provisioned cluster, by its identifier ("examplecluster"); empty when only a custom domain names it.
        case cluster(String)
        /// A Serverless workgroup, by its name ("analytics"); empty when only a custom domain names it.
        case workgroup(String)
    }

    var connectionID: ConnectionProfile.ID
    /// The connection's name, or one made from its host, for what the person sees.
    var connectionName: String
    /// The endpoint's host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com".
    var host: String
    var port: Int
    /// The database the session opens: "dev".
    var database: String
    /// The connection's database user; empty when the identity provider says who signs in.
    var user: String
    var deployment: Deployment
    /// The cluster's or workgroup's AWS region: "us-west-2".
    var region: String
    /// A custom domain the cluster or workgroup answers at, which GetClusterCredentials and GetCredentials take instead of
    /// an identifier; nil when the host is AWS's own.
    var customDomainName: String?
    /// The server as the connection list names it, for what the person reads: the endpoint, or "examplecluster in
    /// us-west-2" for a connection whose endpoint is found through AWS.
    var listedServer: String

    /// - Parameters:
    ///   - listedServer: the server as the connection list names it; nil names it by `host`.
    init(connectionID: ConnectionProfile.ID, connectionName: String, host: String, port: Int, database: String, user: String,
         deployment: Deployment, region: String, customDomainName: String? = nil, listedServer: String? = nil) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.host = host
        self.port = port
        self.database = database
        self.user = user
        self.deployment = deployment
        self.region = region
        self.customDomainName = customDomainName
        self.listedServer = listedServer ?? host
    }

    /// Whether it's a Serverless workgroup.
    var isServerless: Bool {
        if case .workgroup = deployment { true } else { false }
    }

    /// Who is signing in, for what the person sees.
    var subject: RedshiftSignInSubject {
        RedshiftSignInSubject(connectionID: connectionID, connectionName: connectionName, host: host,
                              user: user.trimmingCharacters(in: .whitespacesAndNewlines), server: listedServer)
    }
}

extension RedshiftSignInTarget {
    /// What a profile signs in to: its cluster's identifier or workgroup's name and its region (the profile's, else the
    /// host's), its database and user, its host as a custom domain when nothing else names the cluster or workgroup, and
    /// the server as the connection list names it.
    init(profile: RedshiftProfile) {
        let host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let deployment: Deployment = profile.deployment == .serverless ? .workgroup(profile.effectiveWorkgroupName)
            : .cluster(profile.effectiveClusterIdentifier)
        let unnamed = switch deployment {
        case .cluster(let identifier): identifier.isEmpty
        case .workgroup(let workgroup): workgroup.isEmpty
        }
        self.init(connectionID: profile.id, connectionName: name.isEmpty ? profile.suggestedName : name, host: host, port: profile.port,
                  database: profile.effectiveDatabase, user: profile.user.trimmingCharacters(in: .whitespacesAndNewlines), deployment: deployment,
                  region: profile.effectiveRegion, customDomainName: unnamed && profile.endpoint == nil && !host.isEmpty ? host : nil,
                  listedServer: profile.listedServer)
    }
}

extension RedshiftIdentityProviderToken {
    /// `idp_type` for Redshift's native identity provider integration, whose only kind is Microsoft Entra ID's: a
    /// protocol value Redshift expects.
    static let azureADType = "AzureAD"
    /// `idp_type` for IAM Identity Center's tokens: a protocol value Redshift expects.
    static let identityCenterType = "AwsIdc"
    /// `token_type` for an access token IAM Identity Center gave.
    static let accessTokenType = "ACCESS_TOKEN"
    /// `token_type` for a JSON Web Token from an issuer IAM Identity Center trusts.
    static let externalJWTType = "EXT_JWT"
}
