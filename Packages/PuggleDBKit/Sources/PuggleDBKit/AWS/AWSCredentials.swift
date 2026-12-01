import Foundation

/// AWS credentials: an access key ID, its secret access key and, for temporary credentials, a session token. They sign
/// MONGODB-AWS sign-ins, IAM database authentication tokens and requests to AWS’s own services (the RDS API, AWS Secrets
/// Manager). Only the access key ID may be shown, and only its first characters: printing or dumping the credentials
/// never shows the secret access key or the session token.
public struct AWSCredentials: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The access key ID: "AKIA…" for an IAM user’s long-term key, "ASIA…" for temporary credentials.
    public var accessKeyID: String
    /// The secret access key, which signs requests and never leaves the Mac.
    public var secretAccessKey: String
    /// The session token that goes with temporary credentials; nil for a long-term key.
    public var sessionToken: String?

    public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.sessionToken = sessionToken
    }

    /// The access key ID’s first four characters, which say what kind of key it is ("AKIA…" for a user’s, "ASIA…" for
    /// temporary credentials).
    public var shortAccessKeyID: String { String(accessKeyID.prefix(4)) + "…" }

    /// The credentials AWS’s own tools read from the environment: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and
    /// `AWS_SESSION_TOKEN`. Nil unless both of the first two are set. A Mac app sees them only when it’s opened from a
    /// shell that sets them, such as Terminal.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> AWSCredentials? {
        Self.environment(environment)
    }

    /// The credentials in `variables`, as `fromEnvironment` reads them.
    static func environment(_ variables: [String: String]) -> AWSCredentials? {
        guard let id = variables["AWS_ACCESS_KEY_ID"], !id.isEmpty, let secret = variables["AWS_SECRET_ACCESS_KEY"], !secret.isEmpty else {
            return nil
        }
        let token = variables["AWS_SESSION_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
    }

    /// "AWSCredentials(accessKeyID: AKIA…, secretAccessKey: ****, sessionToken: none)".
    public var description: String {
        let mark = ConnectionString.redactionMark
        return "AWSCredentials(accessKeyID: \(shortAccessKeyID), secretAccessKey: \(mark), sessionToken: \(sessionToken == nil ? "none" : mark))"
    }

    /// The same as `description`, so `debugPrint` and string interpolation in logs never show a secret.
    public var debugDescription: String { description }

    /// A mirror with only the redacted description, so `dump` never shows a secret.
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// Where MONGODB-AWS sign-in takes its credentials from.
enum AWSCredentialSource: Hashable, Sendable {
    /// The connection's: the access key ID as the user name, the secret access key as the password, and the session
    /// token from the keychain.
    case connection(AWSCredentials)
    /// The environment's, read again at each sign-in, for a connection that leaves all three empty. A Mac app sees
    /// them only when it's started from a shell that sets them.
    case environment
}
