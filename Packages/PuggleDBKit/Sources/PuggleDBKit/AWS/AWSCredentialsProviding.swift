import Foundation

/// Hands out the AWS keys a connection signs its requests with, fetching or refreshing them as their source needs:
/// static keys as they are, temporary keys again before they expire.
public protocol AWSCredentialsProviding: Sendable {
    /// The keys to sign the next request with. Throws with a sentence when they can't be had (a missing secret, a
    /// sign-in the person cancelled), and `CancellationError` when the task is cancelled.
    func credentials() async throws -> AWSCredentials

    /// AWS refused the keys `credentials()` last gave (unknown, expired, a signature that doesn't match): forget them,
    /// so the next call fetches them again where their source can.
    func refused() async

    /// The AWS account the keys belong to, when their source says (a role's ARN, IAM Identity Center's account); nil
    /// when it doesn't. Asking never calls AWS.
    func accountID() async -> String?
}

extension AWSCredentialsProviding {
    public func accountID() async -> String? { nil }
}

/// Keys that never change: an access key with its secret (and a session token for temporary keys, which then expire
/// with no refresh), or DynamoDB local's placeholder key.
public struct AWSStaticCredentialsProvider: AWSCredentialsProviding {
    /// The secret DynamoDB local's placeholder key signs with: DynamoDB local doesn't check signatures.
    public static let localSecretAccessKey = "puggledb-local"

    public let keys: AWSCredentials
    /// The account the keys belong to, when it's known.
    public let account: String?

    public init(_ keys: AWSCredentials, accountID: String? = nil) {
        self.keys = keys
        account = accountID
    }

    /// DynamoDB local's placeholder key: `accessKeyID` (letters and digits, which name DynamoDB local's database file)
    /// with a fixed secret.
    public static func localPlaceholder(accessKeyID: String = AWSKeySource.defaultLocalAccessKeyID) -> AWSStaticCredentialsProvider {
        let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        return AWSStaticCredentialsProvider(AWSCredentials(accessKeyID: id.isEmpty ? AWSKeySource.defaultLocalAccessKeyID : id,
                                                           secretAccessKey: localSecretAccessKey))
    }

    public func credentials() async throws -> AWSCredentials { keys }

    public func refused() async {}

    public func accountID() async -> String? { account }
}
