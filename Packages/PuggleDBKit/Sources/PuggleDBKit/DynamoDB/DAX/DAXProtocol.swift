import Foundation

/// DAX's wire protocol: after a five-item preamble, each request is the service number 1, a method number and the
/// method's arguments, all CBOR, and each reply is an empty array and the method's values, or an error.
enum DAXProtocol {
    /// The first item of every connection.
    static let magic = "J7yne5G"
    /// The service every method is on.
    static let service = 1
    /// The user agent PuggleDB sends: free text naming the app, nothing about the person.
    static let userAgent = "PuggleDB-DAX/1.0"

    /// The preamble a connection opens with, before any request: the magic, layering 0, the session (decimal text),
    /// a header map with the user agent, and client mode 0. Nothing comes back.
    static func preamble(session: Int64, userAgent: String = userAgent) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.text(magic)
        writer.int(0)
        writer.text(String(session))
        writer.mapHeader(1)
        writer.text("UserAgent")
        writer.text(userAgent)
        writer.int(0)
        return writer.bytes
    }

    /// A request's bytes: 1, the method, then its arguments as written.
    static func request(_ method: DAXMethod, arguments: [UInt8]) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.int(service)
        writer.int(method.rawValue)
        writer.raw(arguments)
        return writer.bytes
    }
}

/// DAX's methods and their numbers.
enum DAXMethod: Int64, Hashable, Sendable, CaseIterable {
    case authorizeConnection = 1_489_122_155
    case defineAttributeList = 670_678_385
    case defineAttributeListId = -1_230_579_644
    case defineKeySchema = -742_646_399
    case endpoints = 455_855_874
    case getItem = 263_244_906
    case putItem = -2_106_490_455
    case deleteItem = 1_013_539_361
    case updateItem = 1_425_579_023
    case query = -931_250_863
    case scan = -1_875_390_620
    case batchGetItem = -697_851_100
    case batchWriteItem = 116_217_951
    case transactGetItems = 1_866_287_579
    case transactWriteItems = -1_160_037_738

    /// DynamoDB's name for the operation: "GetItem".
    var operation: String {
        switch self {
        case .authorizeConnection: "AuthorizeConnection"
        case .defineAttributeList: "DefineAttributeList"
        case .defineAttributeListId: "DefineAttributeListId"
        case .defineKeySchema: "DefineKeySchema"
        case .endpoints: "Endpoints"
        case .getItem: "GetItem"
        case .putItem: "PutItem"
        case .deleteItem: "DeleteItem"
        case .updateItem: "UpdateItem"
        case .query: "Query"
        case .scan: "Scan"
        case .batchGetItem: "BatchGetItem"
        case .batchWriteItem: "BatchWriteItem"
        case .transactGetItems: "TransactGetItems"
        case .transactWriteItems: "TransactWriteItems"
        }
    }

    /// Whether it changes items, and so goes to the cluster's primary node.
    var isWrite: Bool {
        switch self {
        case .putItem, .deleteItem, .updateItem, .batchWriteItem, .transactWriteItems: true
        default: false
        }
    }

    /// How many values a successful reply carries after its empty array.
    var replyShape: DAXReplyShape {
        switch self {
        case .authorizeConnection: .none
        case .batchGetItem: .batchGet
        case .batchWriteItem: .three
        default: .one
        }
    }
}

/// How many values follow a successful reply's empty array.
enum DAXReplyShape: Hashable, Sendable {
    /// None: `authorizeConnection` has no reply of its own.
    case none
    /// One value (null or a map, for most methods).
    case one
    /// BatchGetItem's: an array header saying 2 and then three values in all, or a single null.
    case batchGet
    /// BatchWriteItem's three bare values.
    case three
}

/// The keys of a request's optional parameters (its last argument, a map).
enum DAXParameter: Int, Hashable, Sendable {
    case projectionExpression = 0
    case consistentRead = 2
    case returnConsumedCapacity = 3
    case conditionExpression = 4
    case returnItemCollectionMetrics = 6
    case returnValues = 7
    case updateExpression = 8
    case exclusiveStartKey = 9
    case filterExpression = 10
    case indexName = 11
    case limit = 13
    case scanIndexForward = 14
    case select = 15
    case segment = 16
    case totalSegments = 17
    case clientRequestToken = 19
}

/// The numbers DAX uses for DynamoDB's request settings.
enum DAXCodes {
    static func returnConsumedCapacity(_ value: DynamoDBReturnConsumedCapacity?) -> Int? {
        switch value {
        case .total?: 1
        case .indexes?: 2
        default: nil
        }
    }

    static func returnItemCollectionMetrics(_ value: DynamoDBReturnItemCollectionMetrics?) -> Int? {
        switch value {
        case .size?: 1
        default: nil
        }
    }

    static func returnValues(_ value: DynamoDBReturnValues?) -> Int? {
        switch value {
        case .allOld?: 2
        case .updatedOld?: 3
        case .allNew?: 4
        case .updatedNew?: 5
        default: nil
        }
    }

    /// Select: ALL_ATTRIBUTES is DAX's default and never sent.
    static func select(_ value: DynamoDBSelect?) -> Int? {
        switch value {
        case .allProjectedAttributes?: 2
        case .count?: 3
        case .specificAttributes?: 4
        default: nil
        }
    }

    /// A transaction's operations.
    enum TransactOperation: Int {
        case put = 2
        case delete = 7
        case partialUpdate = 9
        case check = 12
    }

    /// A transaction action's ReturnValuesOnConditionCheckFailure: NONE 1, ALL_OLD 2.
    static func returnOnConditionFailure(_ returnsItem: Bool) -> Int { returnsItem ? 2 : 1 }
}

/// A request's optional parameters, written as a map in the order they were set; empty ones are written as null.
struct DAXParameters {
    private var entries: [(DAXParameter, (inout DAXCBORWriter) -> Void)] = []

    var isEmpty: Bool { entries.isEmpty }

    mutating func set(_ key: DAXParameter, bytes: [UInt8]?) {
        guard let bytes else { return }
        entries.append((key, { $0.byteString(bytes) }))
    }

    mutating func set(_ key: DAXParameter, int: Int?) {
        guard let int else { return }
        entries.append((key, { $0.int(int) }))
    }

    mutating func set(_ key: DAXParameter, bool: Bool?) {
        guard let bool else { return }
        entries.append((key, { $0.bool(bool) }))
    }

    mutating func set(_ key: DAXParameter, text: String?) {
        guard let text else { return }
        entries.append((key, { $0.text(text) }))
    }

    func write(to writer: inout DAXCBORWriter) {
        guard !entries.isEmpty else {
            writer.null()
            return
        }
        writer.indefiniteMapStart()
        for (key, write) in entries {
            writer.int(key.rawValue)
            write(&writer)
        }
        writer.end()
    }
}
