import Foundation

/// A database user name and password kept in AWS Secrets Manager for Amazon Redshift, as AWS's own rotation keeps them:
/// JSON with `username` and `password`, and often `host`, `port`, `dbname`, `engine` ("redshift"), and the cluster's
/// identifier (`dbClusterIdentifier`) or the Serverless namespace's name (`namespaceName`). The secret Redshift makes to
/// manage an admin password has at least the user name and password. Printing or dumping it never shows the password.
public struct RedshiftAWSSecret: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var username: String
    public var password: String
    /// `host`, when the secret has it.
    public var host: String?
    /// `port`, when the secret has it (5439 when it doesn't, as AWS's rotation assumes).
    public var port: Int?
    /// `dbname`, when the secret has it.
    public var databaseName: String?
    /// `dbClusterIdentifier`, for a provisioned cluster's secret.
    public var clusterIdentifier: String?
    /// `namespaceName`, for a Serverless namespace's secret.
    public var namespaceName: String?
    /// `engine` ("redshift"), when the secret has it.
    public var engine: String?

    public init(username: String, password: String, host: String? = nil, port: Int? = nil, databaseName: String? = nil,
                clusterIdentifier: String? = nil, namespaceName: String? = nil, engine: String? = nil) {
        self.username = username
        self.password = password
        self.host = host
        self.port = port
        self.databaseName = databaseName
        self.clusterIdentifier = clusterIdentifier
        self.namespaceName = namespaceName
        self.engine = engine
    }

    /// The secret in a `SecretString`. Throws `AWSServiceError` with a sentence when it isn't JSON or lacks the user name
    /// or password; the sentence never holds the password.
    init(secretString text: String, secretName: String, region: String) throws {
        guard let object = AWSJSONValue.parse(Data(text.utf8)), case .object = object else {
            throw Self.unusable("The secret “\(secretName)” isn’t JSON, so it holds no user name and password PuggleDB can sign in with. Amazon "
                + "Redshift’s secrets keep them as JSON, with “username” and “password”.", region: region)
        }
        // A password is used exactly as kept, even when it's empty or ends in spaces.
        var password: String?
        if case .string(let text)? = object["password"] { password = text }
        guard let username = object.string("username"), let password else {
            let missing = [object.string("username") == nil ? "“username”" : nil, password == nil ? "“password”" : nil].compactMap { $0 }
            throw Self.unusable("The secret “\(secretName)” has no \(missing.joined(separator: " and ")), so PuggleDB can’t sign in with it.",
                                region: region)
        }
        self.init(username: username, password: password, host: object.string("host").map { RedshiftAWSClient.trimmed($0) },
                  port: object.int("port"), databaseName: object.string("dbname"), clusterIdentifier: object.string("dbClusterIdentifier"),
                  namespaceName: object.string("namespaceName"), engine: object.string("engine"))
    }

    /// "RedshiftAWSSecret(username: awsuser, password: ****, host: …, port: 5439, dbname: dev)".
    public var description: String {
        "RedshiftAWSSecret(username: \(username), password: \(ConnectionString.redactionMark), host: \(host ?? "none"), "
            + "port: \(port.map(String.init) ?? "none"), dbname: \(databaseName ?? "none"))"
    }

    /// The same as `description`, so `debugPrint` and string interpolation in logs never show the password.
    public var debugDescription: String { description }

    /// A mirror with only the redacted description, so `dump` never shows the password.
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }

    /// An error for a secret PuggleDB can't sign in with.
    private static func unusable(_ sentence: String, region: String) -> AWSServiceError {
        AWSServiceError(code: AWSServiceError.ownPrefix + "UnusableSecret", message: sentence, status: 200, action: RedshiftAWSClient.secretAction,
                        region: region)
    }
}

extension RedshiftAWSClient {
    /// What IAM policies call reading a secret.
    static let secretAction = "secretsmanager:GetSecretValue"

    /// A secret's current value (`GetSecretValue`), by name or ARN. A full ARN is read in its own region, whatever the
    /// client's is. Throws `AWSServiceError` with a sentence when the secret isn't there, the keys may not read (or
    /// decrypt) it, or it holds no user name and password. No sentence ever holds the password.
    public func secret(_ id: String) async throws -> RedshiftAWSSecret {
        let id = Self.trimmed(id)
        guard !id.isEmpty else {
            throw ownError("NoSecret", "Enter the name or ARN of the secret in AWS Secrets Manager.", action: Self.secretAction)
        }
        let arn = AWSARN(id).flatMap { $0.service == "secretsmanager" ? $0 : nil }
        var client = self
        if let arn, !arn.region.isEmpty { client.region = AWSRegion.named(arn.region).code }
        let name = arn?.resourceName ?? id
        let reply: AWSJSONValue
        do {
            reply = try await client.http.json(service: "secretsmanager", target: "secretsmanager", operation: "GetSecretValue", ["SecretId": id],
                                               region: client.region, credentials: credentials)
        } catch var error as AWSServiceError {
            if error.resourceName == nil { error.resourceName = name }
            throw error
        }
        if let text = reply.string("SecretString") {
            return try RedshiftAWSSecret(secretString: text, secretName: name, region: client.region)
        }
        if let encoded = reply.string("SecretBinary"), let bytes = Data(base64Encoded: encoded), let text = String(data: bytes, encoding: .utf8) {
            return try RedshiftAWSSecret(secretString: text, secretName: name, region: client.region)
        }
        throw AWSServiceError.unreadableReply(action: Self.secretAction, status: 200, region: client.region)
    }
}
