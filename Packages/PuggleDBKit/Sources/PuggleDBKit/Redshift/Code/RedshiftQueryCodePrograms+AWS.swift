import Foundation

/// The AWS calls the programs on PostgreSQL drivers make for the user name and password they sign in with: IAM's
/// temporary credentials, or an AWS Secrets Manager secret.
extension RedshiftQueryCodePrograms {
    /// An AWS call, with its members named as the API names them.
    struct AWSCall {
        enum Service {
            case redshift, redshiftServerless, secretsManager
        }

        enum Value {
            case string(String)
            case bool(Bool)
            case strings([String])
        }

        var service: Service
        /// "GetClusterCredentials", "GetCredentials", "GetSecretValue".
        var operation: String
        var arguments: [(name: String, value: Value)]
        /// The region the client asks in; empty for the AWS SDK's.
        var region: String
        /// The reply's members holding the user name and password; nil for a secret, whose JSON holds them.
        var reply: (user: String, password: String)?

        /// The service's client as each SDK names it.
        var clientName: String {
            switch service {
            case .redshift: "Redshift"
            case .redshiftServerless: "RedshiftServerless"
            case .secretsManager: "SecretsManager"
            }
        }
    }

    /// The AWS call that gets the credentials; nil for a password.
    static func awsCall(_ input: Input, _ credentials: Credentials) -> AWSCall? {
        switch credentials {
        case .password:
            return nil
        case .secret(let id, let region):
            return AWSCall(service: .secretsManager, operation: "GetSecretValue", arguments: [("SecretId", .string(id))], region: region, reply: nil)
        case .iam(let call):
            switch call.action {
            case .clusterCredentials(let user, let autoCreate, let groups):
                var arguments = clusterTarget(call)
                arguments += [("DbUser", .string(user)), ("DbName", .string(input.database))]
                if autoCreate { arguments.append(("AutoCreate", .bool(true))) }
                if !groups.isEmpty { arguments.append(("DbGroups", .strings(groups))) }
                return AWSCall(service: .redshift, operation: "GetClusterCredentials", arguments: arguments, region: input.region,
                               reply: ("DbUser", "DbPassword"))
            case .clusterCredentialsWithIAM:
                return AWSCall(service: .redshift, operation: "GetClusterCredentialsWithIAM",
                               arguments: clusterTarget(call) + [("DbName", .string(input.database))], region: input.region,
                               reply: ("DbUser", "DbPassword"))
            case .serverlessCredentials:
                let target: (name: String, value: AWSCall.Value) = if let domain = call.customDomain, call.name.isEmpty {
                    ("customDomainName", .string(domain))
                } else {
                    ("workgroupName", .string(call.name))
                }
                return AWSCall(service: .redshiftServerless, operation: "GetCredentials", arguments: [target, ("dbName", .string(input.database))],
                               region: input.region, reply: ("dbUser", "dbPassword"))
            }
        }
    }

    /// The cluster a cluster action asks about: by its identifier, else by its custom domain name.
    private static func clusterTarget(_ call: Input.IAMCall) -> [(name: String, value: AWSCall.Value)] {
        if let domain = call.customDomain, call.name.isEmpty { return [("CustomDomainName", .string(domain))] }
        return [("ClusterIdentifier", .string(call.name))]
    }

    /// A name as Ruby's and Rust's SDKs write it, a run of capitals as one word: `ClusterIdentifier` →
    /// `cluster_identifier`, `GetClusterCredentialsWithIAM` → `get_cluster_credentials_with_iam`.
    static func snakeCase(_ name: String) -> String {
        let scalars = Array(name.unicodeScalars)
        func isUpper(_ index: Int) -> Bool { index >= 0 && index < scalars.count && ("A"..."Z").contains(scalars[index]) }
        var result = ""
        for index in scalars.indices {
            if isUpper(index), index > 0, !isUpper(index - 1) || (index + 1 < scalars.count && !isUpper(index + 1)) { result += "_" }
            result += String(scalars[index]).lowercased()
        }
        return result
    }

    /// A member's name as the C# and Go SDKs write it: `workgroupName` → `WorkgroupName`.
    static func pascalCase(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }
}
