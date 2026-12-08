import Foundation

/// One operation of a service a DynamoDB connection talks to, typed: what's sent and what comes back. Every area adds
/// its own request types beside its code; `DynamoDBClient.send(_:)` signs, sends and retries any of them.
///
/// ```swift
/// struct DynamoDBDescribeLimitsRequest: DynamoDBRequest {
///     static let service = DynamoDBService.dynamoDB
///     static let operation = "DescribeLimits"
///     var isWrite: Bool { false }
///     func body() throws -> Data { Data("{}".utf8) }
///     static func response(from data: Data) throws -> DynamoDBLimits { … }
/// }
/// ```
public protocol DynamoDBRequest: Sendable {
    associatedtype Response: Sendable

    /// The service it goes to.
    static var service: DynamoDBService { get }
    /// The operation, as `X-Amz-Target` names it after the service's prefix: "GetItem".
    static var operation: String { get }

    /// Whether it changes something. A read-only connection refuses it before it's sent, and it's tried again only
    /// when AWS certainly didn't act on it (throttling, a conflict), unless it's idempotent.
    var isWrite: Bool { get }

    /// Whether sending it twice does what sending it once does, so it may be tried again after a reply that was lost
    /// or a fault on AWS's side: every read, and a write with an idempotency token (TransactWriteItems with a
    /// `ClientRequestToken`). Defaults to `!isWrite`.
    var isIdempotent: Bool { get }

    /// The JSON body. Throws `DynamoDBError` or `DynamoDBValueError` for a request that can't be written.
    func body() throws -> Data

    /// The reply's body read as the response. Throws `DynamoDBError` (`PuggleDB.UnreadableReply`) for one that
    /// doesn't read.
    static func response(from data: Data) throws -> Response
}

extension DynamoDBRequest {
    public var isIdempotent: Bool { !isWrite }
}
