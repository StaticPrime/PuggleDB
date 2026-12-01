import Foundation

/// Reads database secrets from AWS Secrets Manager (`GetSecretValue`, awsJson1_1), only when a connection that signs in
/// with a secret connects or is tested.
public struct AWSSecretsManager: Sendable {
    public init() {}

    /// The secret’s current value (`AWSCURRENT`), by name or ARN; a full ARN is read in its own region, whatever
    /// `region` says. Throws `AWSServiceError` with a sentence when the secret isn’t there, the keys may not read it (or
    /// decrypt it), or it holds no user name and password.
    public func secret(_ id: String, region: String, credentials: AWSCredentials) async throws -> RDSSecret {
        fatalError("AWSSecretsManager isn't built yet")
    }
}
