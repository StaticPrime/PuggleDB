import Foundation

/// Reads database secrets from AWS Secrets Manager (`GetSecretValue`, awsJson1_1), only when a connection that signs in
/// with a secret connects or is tested. It reads secrets kept as Amazon RDS keeps them: JSON with `username` and
/// `password`, and in secrets people made themselves often `host`, `port` and `engine` as well.
public struct AWSSecretsManager: Sendable {
    /// Sends the requests (tests shorten its waits).
    var http = AWSHTTPClient()

    public init() {}

    /// The secret’s current value (`AWSCURRENT`), by name or ARN; a full ARN is read in its own region, whatever
    /// `region` says. Throws `AWSServiceError` with a sentence when the secret isn’t there, the keys may not read it (or
    /// decrypt it), or it holds no user name and password (codes starting “PuggleDB.”). No sentence ever holds the
    /// password.
    public func secret(_ id: String, region: String, credentials: AWSCredentials) async throws -> RDSSecret {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let arn = AWSARN(id).flatMap { $0.service == "secretsmanager" ? $0 : nil }
        let region = AWSRegion.named(arn.map { $0.region.isEmpty ? region : $0.region } ?? region).code
        let name = arn?.resourceName ?? id
        guard !id.isEmpty else {
            throw AWSServiceError(code: AWSServiceError.ownPrefix + "NoSecret", message: "Enter the name or ARN of the secret in AWS Secrets Manager.",
                                  status: 0, action: Self.action, region: region)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(["SecretId": id])
        let reply: (status: Int, headers: [String: String], body: Data)
        do {
            reply = try await http.send(service: "secretsmanager", region: region, credentials: credentials,
                                        headers: [("content-type", "application/x-amz-json-1.1"), ("x-amz-target", "secretsmanager.GetSecretValue")],
                                        body: body, action: Self.action)
        } catch var error as AWSServiceError {
            if error.resourceName == nil { error.resourceName = name }
            throw error
        }
        return try RDSSecret(getSecretValueReply: reply.body, secretName: name, region: region)
    }

    /// The call as IAM policies name it.
    static let action = "secretsmanager:GetSecretValue"
}

extension RDSSecret {
    /// The secret in a `GetSecretValue` reply: its `SecretString`, or a `SecretBinary` holding the same JSON. Throws
    /// `AWSServiceError` (codes starting “PuggleDB.”) when the reply can’t be read or the secret holds no user name and
    /// password.
    init(getSecretValueReply data: Data, secretName: String, region: String? = nil) throws {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AWSServiceError.unreadableReply(action: AWSSecretsManager.action, status: 200, region: region)
        }
        if let text = reply["SecretString"] as? String {
            try self.init(secretString: text, secretName: secretName, region: region)
        } else if let encoded = reply["SecretBinary"] as? String, let bytes = Data(base64Encoded: encoded) {
            guard let text = String(data: bytes, encoding: .utf8), (try? JSONSerialization.jsonObject(with: bytes)) is [String: Any] else {
                throw Self.unusable("The secret “\(secretName)” holds binary data, not a user name and password.", region: region)
            }
            try self.init(secretString: text, secretName: secretName, region: region)
        } else {
            throw AWSServiceError.unreadableReply(action: AWSSecretsManager.action, status: 200, region: region)
        }
    }

    /// The secret in a `SecretString`: JSON with `username` and `password` (names as Amazon RDS writes them), and
    /// `host`, `port` (a number, or a number in quotes) and `engine` when it has them. Throws `AWSServiceError` when
    /// it isn’t JSON or lacks the user name or password.
    init(secretString text: String, secretName: String, region: String? = nil) throws {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw Self.unusable("The secret “\(secretName)” isn’t JSON, so it holds no user name and password PuggleDB can sign in with. Database "
                + "secrets keep them as JSON, with “username” and “password”, as Amazon RDS does.", region: region)
        }
        let username = (object["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let password = object["password"] as? String
        guard let username, let password else {
            let missing = [username == nil ? "“username”" : nil, password == nil ? "“password”" : nil].compactMap { $0 }.joined(separator: " and ")
            throw Self.unusable("The secret “\(secretName)” has no \(missing), so PuggleDB can’t sign in with it.", region: region)
        }
        let host = (object["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var port: Int?
        if let number = object["port"] as? Int {
            port = number
        } else if let text = object["port"] as? String {
            port = Int(text.trimmingCharacters(in: .whitespaces))
        }
        let engine = (object["engine"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.init(username: username, password: password, host: host.flatMap { $0.isEmpty ? nil : $0 }, port: port, engine: engine)
    }

    /// An error for a secret PuggleDB can’t sign in with.
    private static func unusable(_ sentence: String, region: String?) -> AWSServiceError {
        AWSServiceError(code: AWSServiceError.ownPrefix + "UnusableSecret", message: sentence, status: 200, action: AWSSecretsManager.action, region: region)
    }
}
