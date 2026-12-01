import Foundation

/// Signs and sends one request to an AWS service with URLSession (an ephemeral session: no cookies, no cache, no
/// credentials of its own), to the service’s endpoint in the region or to `AWSServiceEndpoints.override`. It’s how
/// `AuroraClusterDirectory` and `AWSSecretsManager` reach AWS, only for actions the person started.
struct AWSHTTPClient: Sendable {
    init() {}

    /// Sends `method path?query` with `headers` and `body` to `service` ("rds", "secretsmanager") in `region`, signed
    /// with AWS Signature Version 4 for that service and region (with `X-Amz-Security-Token` for temporary
    /// credentials), and returns the status, the headers (names in lower case) and the body. Throws `AWSServiceError`
    /// for an error AWS sends, and `DatabaseError.connection` with a sentence when AWS can’t be reached.
    func send(service: String, region: String, credentials: AWSCredentials, method: String = "POST", path: String = "/",
              query: [(name: String, value: String)] = [], headers: [(name: String, value: String)] = [], body: Data = Data()) async throws
        -> (status: Int, headers: [String: String], body: Data) {
        fatalError("AWSHTTPClient isn't built yet")
    }
}

/// An error an AWS service sent back: its code ("ExpiredToken", "AccessDenied", "DBClusterNotFoundFault",
/// "ResourceNotFoundException"), its message and the request’s ID, which AWS support asks for.
public struct AWSServiceError: LocalizedError, Sendable, Hashable {
    /// AWS’s code for the error.
    public var code: String
    /// AWS’s own message.
    public var message: String
    /// The request’s ID (`x-amzn-RequestId`, or the reply’s `RequestId`), when AWS gave one.
    public var requestID: String?
    /// The HTTP status: 400 for most mistakes, 403 for keys AWS refuses, 404 for something that isn’t there.
    public var status: Int

    public init(code: String, message: String, requestID: String? = nil, status: Int) {
        self.code = code
        self.message = message
        self.requestID = requestID
        self.status = status
    }

    /// What went wrong in a sentence: AWS’s own message for now, with plain advice for the common codes (expired or
    /// invalid keys, access denied, throttling, not found) to come.
    public var errorDescription: String? {
        message.isEmpty ? "AWS refused the request (\(code))." : message
    }
}
