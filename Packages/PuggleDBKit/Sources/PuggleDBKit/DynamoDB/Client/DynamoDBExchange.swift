import Foundation

/// One signed request as it would go on the wire, for a `DynamoDBExchange` to answer.
public struct DynamoDBExchangeRequest: Sendable {
    public var service: DynamoDBService
    /// The operation: "ListTables".
    public var operation: String
    /// `X-Amz-Target`: "DynamoDB_20120810.ListTables".
    public var target: String
    /// Where it would go.
    public var url: URL
    /// The headers as signed and sent, names in lower case (`authorization`, `x-amz-date`, `content-type`…).
    public var headers: [String: String]
    /// The JSON body.
    public var body: Data

    public init(service: DynamoDBService, operation: String, target: String, url: URL, headers: [String: String], body: Data) {
        self.service = service
        self.operation = operation
        self.target = target
        self.url = url
        self.headers = headers
        self.body = body
    }

    /// The body as text.
    public var bodyText: String { String(decoding: body, as: UTF8.self) }
}

/// The reply a `DynamoDBExchange` gives: as a reply off the wire, its status, headers (names in lower case) and body.
public struct DynamoDBExchangeReply: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int = 200, headers: [String: String] = [:], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// A reply of JSON text, with DynamoDB's content type.
    public static func json(_ text: String, status: Int = 200) -> DynamoDBExchangeReply {
        DynamoDBExchangeReply(status: status, headers: ["content-type": "application/x-amz-json-1.0"], body: Data(text.utf8))
    }

    /// An error reply as DynamoDB sends one: `{"__type":"com.amazonaws.dynamodb.v20120810#<code>","message":"…"}`.
    public static func error(_ code: String, _ message: String, status: Int = 400) -> DynamoDBExchangeReply {
        var object = DynamoDBWireObject()
        object.set("__type", "com.amazonaws.dynamodb.v20120810#" + code)
        object.set("message", message)
        return DynamoDBExchangeReply(status: status, headers: ["content-type": "application/x-amz-json-1.0"], body: object.data)
    }
}

/// Answers a connection's requests in place of the network: the app's made-up account for its offline self-test, and
/// tests. A connection given one signs each request as ever, then hands it here instead of sending it, so every part of
/// PuggleDB above the wire runs as it would against AWS.
public protocol DynamoDBExchange: Sendable {
    /// The reply to one request. Throwing is a request that got no reply (the endpoint out of reach).
    func answer(_ request: DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply
}

/// An exchange that answers with a closure.
public struct DynamoDBClosureExchange: DynamoDBExchange {
    private let respond: @Sendable (DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply

    public init(_ respond: @escaping @Sendable (DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply) {
        self.respond = respond
    }

    public func answer(_ request: DynamoDBExchangeRequest) async throws -> DynamoDBExchangeReply {
        try await respond(request)
    }
}
