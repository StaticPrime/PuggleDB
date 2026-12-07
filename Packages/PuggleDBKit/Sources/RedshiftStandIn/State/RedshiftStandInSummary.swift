import Foundation
import PuggleDBKit

/// An endpoint a front listens for.
public struct RedshiftStandInListeningEndpoint: Codable, Sendable, Hashable {
    /// The endpoint's host name ("puggledb-test.c0ffee123abc.us-east-1.redshift.amazonaws.com").
    public var host: String
    /// The front's port on 127.0.0.1.
    public var port: Int
    /// The cluster identifier or workgroup name.
    public var target: String
    public var deployment: RedshiftDeployment
    /// Its status as AWS spells it ("available", "paused", "AVAILABLE").
    public var status: String

    public init(host: String, port: Int, target: String, deployment: RedshiftDeployment, status: String) {
        self.host = host
        self.port = port
        self.target = target
        self.deployment = deployment
        self.status = status
    }
}

/// What `redshift-standin` prints as its one JSON line, and `rs-run.sh` exports in base64 as `PUGGLEDB_LIVE_REDSHIFT_STANDIN`.
public struct RedshiftStandInSummary: Codable, Sendable, Hashable {
    /// A seeded database user and the password tests sign in with.
    public struct User: Codable, Sendable, Hashable {
        public var name: String
        /// Empty for a user whose password is disabled.
        public var password: String
        /// "md5", "sha256" or "disabled".
        public var passwordForm: String
        public var isSuperuser: Bool
    }

    public var endpoints: [RedshiftStandInListeningEndpoint]
    /// Each endpoint's name to "127.0.0.1:port", as `-DBHostMap` takes it.
    public var hostMap: [String: String]
    /// The fake AWS endpoint ("http://127.0.0.1:P"), when it runs.
    public var awsURL: String?
    /// The test identity providers ("http://127.0.0.1:P"), when they run.
    public var identityProviderURL: String?
    /// Everything about the fake AWS endpoint and identity providers a client needs, when they run: their addresses, the
    /// identity providers' issuers, clients and roles, and the secrets' names.
    public var aws: RedshiftStandInAWSEndpoints?
    public var caPEM: String
    public var region: String
    public var account: String
    public var accessKeyID: String
    public var secretAccessKey: String
    /// The database every cluster and workgroup has: "dev".
    public var database: String
    /// The release `version()` reports.
    public var build: String
    public var users: [User]
    public var identityProviders: [RedshiftStandInConfiguration.IdentityProvider]

    /// The summary as one line of JSON, keys sorted.
    public var jsonLine: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
