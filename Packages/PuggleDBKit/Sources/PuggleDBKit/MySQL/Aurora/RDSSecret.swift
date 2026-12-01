import Foundation

/// A database secret from AWS Secrets Manager, as Amazon RDS and its rotation keep them: always a user name and
/// password, and in secrets people made themselves often the host, port and engine. Printing or dumping it never shows
/// the password.
public struct RDSSecret: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// `username`.
    public var username: String
    /// `password`.
    public var password: String
    /// `host`, when the secret has it; a cluster’s managed master secret doesn’t, so its host comes from the cluster.
    public var host: String?
    /// `port`, when the secret has it.
    public var port: Int?
    /// `engine` ("mysql"), when the secret has it.
    public var engine: String?

    public init(username: String, password: String, host: String? = nil, port: Int? = nil, engine: String? = nil) {
        self.username = username
        self.password = password
        self.host = host
        self.port = port
        self.engine = engine
    }

    /// "RDSSecret(username: admin, password: ****, host: none, port: none, engine: mysql)".
    public var description: String {
        "RDSSecret(username: \(username), password: \(ConnectionString.redactionMark), host: \(host ?? "none"), "
            + "port: \(port.map(String.init) ?? "none"), engine: \(engine ?? "none"))"
    }

    /// The same as `description`, so `debugPrint` and string interpolation in logs never show the password.
    public var debugDescription: String { description }

    /// A mirror with only the redacted description, so `dump` never shows the password.
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
