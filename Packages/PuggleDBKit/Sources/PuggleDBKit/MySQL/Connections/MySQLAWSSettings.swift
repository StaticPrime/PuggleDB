import Foundation

/// An Amazon Aurora MySQL connection’s AWS settings: the region, where the AWS keys come from, and the cluster and
/// endpoint it was made from. They’re used for the cluster list (the RDS API), IAM tokens, AWS Secrets Manager and
/// failovers, and only for actions the person started.
public struct MySQLAWSSettings: Hashable, Sendable, Codable {
    /// The region new settings get when the host doesn’t name one.
    public static let defaultRegion = "us-east-1"

    /// The cluster’s region ("us-east-1"): filled in from the host when it’s an RDS name, and what IAM tokens, the RDS
    /// API and AWS Secrets Manager are signed for.
    public var region: String
    /// Where the AWS keys come from.
    public var credentials: MySQLAWSCredentialSource
    /// The cluster the connection was made from (`DBClusterIdentifier`, "puggledb-test"); nil for a host typed in.
    public var clusterIdentifier: String?
    /// The cluster’s resource ID ("cluster-ABCDEFGHIJKL01234"), which IAM policies name; for display.
    public var clusterResourceID: String?
    /// Which of the cluster’s endpoints the host is.
    public var endpoint: AuroraEndpointChoice
    /// The cluster’s managed master secret (`MasterUserSecret.SecretArn`), when it has one: what “Sign in with the
    /// cluster’s secret” reads.
    public var managedSecretARN: String?

    public init(region: String = MySQLAWSSettings.defaultRegion, credentials: MySQLAWSCredentialSource = .accessKey(accessKeyID: ""),
                clusterIdentifier: String? = nil, clusterResourceID: String? = nil, endpoint: AuroraEndpointChoice = .manual,
                managedSecretARN: String? = nil) {
        self.region = region
        self.credentials = credentials
        self.clusterIdentifier = clusterIdentifier
        self.clusterResourceID = clusterResourceID
        self.endpoint = endpoint
        self.managedSecretARN = managedSecretARN
    }

    private enum CodingKeys: String, CodingKey {
        case region, credentials, clusterIdentifier, clusterResourceID, endpoint, managedSecretARN
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = MySQLAWSSettings()
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? defaults.region
        credentials = try container.decodeIfPresent(MySQLAWSCredentialSource.self, forKey: .credentials) ?? defaults.credentials
        clusterIdentifier = try container.decodeIfPresent(String.self, forKey: .clusterIdentifier)
        clusterResourceID = try container.decodeIfPresent(String.self, forKey: .clusterResourceID)
        endpoint = try container.decodeIfPresent(AuroraEndpointChoice.self, forKey: .endpoint) ?? defaults.endpoint
        managedSecretARN = try container.decodeIfPresent(String.self, forKey: .managedSecretARN)
    }

    /// The AWS keys these settings say to use: the access key ID with the secret access key and session token from
    /// the keychain (`ConnectionSecrets.awsSecretAccessKey`, `.awsSessionToken`), or the environment’s. Throws
    /// `DatabaseError.configuration` with a sentence saying what’s missing.
    public func resolveCredentials(secrets: ConnectionSecrets, environment: [String: String] = ProcessInfo.processInfo.environment) throws
        -> AWSCredentials {
        switch credentials {
        case .accessKey(let accessKeyID):
            let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the AWS access key ID in the connection’s AWS settings.")
            }
            guard let secret = secrets.awsSecretAccessKey, !secret.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the secret access key for \(String(id.prefix(4)))… in the connection’s AWS settings.")
            }
            let token = secrets.awsSessionToken.flatMap { $0.isEmpty ? nil : $0 }
            return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
        case .environment:
            guard let found = AWSCredentials.fromEnvironment(environment) else {
                throw DatabaseError.configuration(message: "PuggleDB found no AWS keys in its environment. AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY "
                    + "are there only when PuggleDB is opened from Terminal with them set; enter an access key in the connection’s AWS settings instead.")
            }
            return found
        }
    }
}

/// Where an Aurora connection’s AWS keys come from.
public enum MySQLAWSCredentialSource: Hashable, Sendable {
    /// An access key: its ID here, and its secret access key (with a session token for temporary keys) in the keychain
    /// as `ConnectionSecrets.awsSecretAccessKey` and `.awsSessionToken`.
    case accessKey(accessKeyID: String)
    /// The environment’s `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`, read again each time
    /// they’re needed; a Mac app sees them only when it’s opened from Terminal with them set.
    case environment

    /// What the editor calls it: "Access Key", "Environment Variables".
    public var displayName: String {
        switch self {
        case .accessKey: "Access Key"
        case .environment: "Environment Variables"
        }
    }
}

/// Which of an Aurora cluster’s endpoints a connection’s host is, so PuggleDB can find it again in the cluster (after a
/// failover, say) and label it.
public enum AuroraEndpointChoice: Hashable, Sendable {
    /// The cluster endpoint, which always reaches the writer.
    case writer
    /// The reader endpoint, which spreads connections over the readers (or reaches the writer when there are none).
    case reader
    /// A custom endpoint, by its name (`DBClusterEndpointIdentifier`).
    case custom(name: String)
    /// One instance’s own endpoint, by its identifier.
    case instance(id: String)
    /// The host as typed, not tied to the cluster’s endpoints.
    case manual

    /// What the editor calls it: "Writer (cluster endpoint)", "Custom endpoint analytics".
    public var displayName: String {
        switch self {
        case .writer: "Writer (cluster endpoint)"
        case .reader: "Reader endpoint"
        case .custom(let name): "Custom endpoint " + name
        case .instance(let id): "Instance " + id
        case .manual: "Host as typed"
        }
    }
}

// MARK: Coding

/// Kept as `{ "kind": "accessKey", "accessKeyID": "AKIA…" }` or `{ "kind": "environment" }`.
extension MySQLAWSCredentialSource: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, accessKeyID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "accessKey": self = .accessKey(accessKeyID: try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? "")
        case "environment": self = .environment
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "AWS keys this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .accessKey(let accessKeyID):
            try container.encode("accessKey", forKey: .kind)
            try container.encode(accessKeyID, forKey: .accessKeyID)
        case .environment:
            try container.encode("environment", forKey: .kind)
        }
    }
}

/// Kept as `{ "kind": "writer" }`, `{ "kind": "custom", "name": "analytics" }` or `{ "kind": "instance", "id": "…" }`.
extension AuroraEndpointChoice: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, name, id
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "writer": self = .writer
        case "reader": self = .reader
        case "custom": self = .custom(name: try container.decodeIfPresent(String.self, forKey: .name) ?? "")
        case "instance": self = .instance(id: try container.decodeIfPresent(String.self, forKey: .id) ?? "")
        case "manual": self = .manual
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An endpoint this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .writer: try container.encode("writer", forKey: .kind)
        case .reader: try container.encode("reader", forKey: .kind)
        case .custom(let name):
            try container.encode("custom", forKey: .kind)
            try container.encode(name, forKey: .name)
        case .instance(let id):
            try container.encode("instance", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .manual: try container.encode("manual", forKey: .kind)
        }
    }
}
