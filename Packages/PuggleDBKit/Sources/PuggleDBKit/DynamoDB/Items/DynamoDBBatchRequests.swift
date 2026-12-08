import Foundation

// MARK: BatchGetItem

/// The keys to read of one table in a BatchGetItem, and how (`KeysAndAttributes`).
public struct DynamoDBKeysAndAttributes: Hashable, Sendable {
    /// Whole primary keys, at most 100 in a batch.
    public var keys: [DynamoDBItem]
    public var consistentRead: Bool?
    public var projectionExpression: String?
    public var expressionAttributeNames: [String: String]

    public init(keys: [DynamoDBItem], consistentRead: Bool? = nil, projectionExpression: String? = nil, expressionAttributeNames: [String: String] = [:]) {
        self.keys = keys
        self.consistentRead = consistentRead
        self.projectionExpression = projectionExpression
        self.expressionAttributeNames = expressionAttributeNames
    }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("Keys", RelationalJSONValue.array(keys.map { DynamoDBJSON.json($0) }))
        object.set("ConsistentRead", consistentRead)
        object.set("ProjectionExpression", projectionExpression)
        object.set("ExpressionAttributeNames", names: expressionAttributeNames)
        return object.json
    }

    static func read(_ json: RelationalJSONValue, operation: String) throws -> DynamoDBKeysAndAttributes {
        var names: [String: String] = [:]
        for member in json.wireMember("ExpressionAttributeNames")?.wireMembers ?? [] {
            if let name = member.value.wireString { names[member.key] = name }
        }
        return DynamoDBKeysAndAttributes(keys: try DynamoDBWire.items(json.wireMember("Keys"), operation: operation),
                                         consistentRead: json.wireMember("ConsistentRead")?.wireBool,
                                         projectionExpression: json.wireMember("ProjectionExpression")?.wireString, expressionAttributeNames: names)
    }
}

/// BatchGetItem: up to 100 items by key from one or more tables. What DynamoDB didn't get to comes back as
/// `unprocessedKeys`, to ask for again after a wait (`DynamoDBBatches.getAll`).
public struct DynamoDBBatchGetItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "BatchGetItem"
    /// The most keys one request may ask for.
    public static let maxKeys = 100

    /// Table name → the keys to read there.
    public var requestItems: [String: DynamoDBKeysAndAttributes]
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(requestItems: [String: DynamoDBKeysAndAttributes], returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.requestItems = requestItems
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        let tables = requestItems.sorted { $0.key < $1.key }.map { RelationalJSONMember(key: $0.key, value: $0.value.json) }
        object.set("RequestItems", RelationalJSONValue.object(tables))
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBatchGetItemReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        var responses: [String: [DynamoDBItem]] = [:]
        for member in json.wireMember("Responses")?.wireMembers ?? [] {
            responses[member.key] = try DynamoDBWire.items(member.value, operation: operation)
        }
        var unprocessed: [String: DynamoDBKeysAndAttributes] = [:]
        for member in json.wireMember("UnprocessedKeys")?.wireMembers ?? [] {
            let keys = try DynamoDBKeysAndAttributes.read(member.value, operation: operation)
            if !keys.keys.isEmpty { unprocessed[member.key] = keys }
        }
        return DynamoDBBatchGetItemReply(responses: responses, unprocessedKeys: unprocessed,
                                         consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")))
    }
}

/// BatchGetItem's reply.
public struct DynamoDBBatchGetItemReply: Hashable, Sendable {
    /// Table name → the items found, in no particular order. Keys with no item are left out.
    public var responses: [String: [DynamoDBItem]]
    /// The keys DynamoDB didn't get to, as they'd be asked for again.
    public var unprocessedKeys: [String: DynamoDBKeysAndAttributes]
    public var consumedCapacity: [DynamoDBConsumedCapacity]

    public init(responses: [String: [DynamoDBItem]] = [:], unprocessedKeys: [String: DynamoDBKeysAndAttributes] = [:],
                consumedCapacity: [DynamoDBConsumedCapacity] = []) {
        self.responses = responses
        self.unprocessedKeys = unprocessedKeys
        self.consumedCapacity = consumedCapacity
    }
}

// MARK: BatchWriteItem

/// One write in a BatchWriteItem: a whole item to put, or a key to delete. No conditions.
public enum DynamoDBWriteRequest: Hashable, Sendable {
    case put(item: DynamoDBItem)
    case delete(key: DynamoDBItem)

    var json: RelationalJSONValue {
        switch self {
        case .put(let item):
            .object([RelationalJSONMember(key: "PutRequest", value: .object([RelationalJSONMember(key: "Item", value: DynamoDBJSON.json(item))]))])
        case .delete(let key):
            .object([RelationalJSONMember(key: "DeleteRequest", value: .object([RelationalJSONMember(key: "Key", value: DynamoDBJSON.json(key))]))])
        }
    }

    static func read(_ json: RelationalJSONValue, operation: String) throws -> DynamoDBWriteRequest? {
        if let put = json.wireMember("PutRequest"), let item = try DynamoDBWire.item(put.wireMember("Item"), operation: operation) {
            return .put(item: item)
        }
        if let delete = json.wireMember("DeleteRequest"), let key = try DynamoDBWire.item(delete.wireMember("Key"), operation: operation) {
            return .delete(key: key)
        }
        return nil
    }
}

/// BatchWriteItem: up to 25 puts and deletes in one or more tables, each atomic on its own. What DynamoDB didn't get
/// to comes back as `unprocessedItems`, with HTTP 200, to send again after a wait (`DynamoDBBatches.writeAll`).
public struct DynamoDBBatchWriteItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "BatchWriteItem"
    /// The most writes one request may hold.
    public static let maxWrites = 25

    /// Table name → its writes, in order.
    public var requestItems: [String: [DynamoDBWriteRequest]]
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?
    public var returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics?

    public init(requestItems: [String: [DynamoDBWriteRequest]], returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil,
                returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics? = nil) {
        self.requestItems = requestItems
        self.returnConsumedCapacity = returnConsumedCapacity
        self.returnItemCollectionMetrics = returnItemCollectionMetrics
    }

    public var isWrite: Bool { true }

    /// Puts and deletes set the item to what they say whatever was there, so sending them again does no harm.
    public var isIdempotent: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("RequestItems", RelationalJSONValue.object(requestItems.sorted { $0.key < $1.key }.map { table, writes in
            RelationalJSONMember(key: table, value: .array(writes.map(\.json)))
        }))
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        object.set("ReturnItemCollectionMetrics", returnItemCollectionMetrics?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBatchWriteItemReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        var unprocessed: [String: [DynamoDBWriteRequest]] = [:]
        for member in json.wireMember("UnprocessedItems")?.wireMembers ?? [] {
            var writes: [DynamoDBWriteRequest] = []
            for entry in member.value.wireArray ?? [] {
                if let write = try DynamoDBWriteRequest.read(entry, operation: operation) { writes.append(write) }
            }
            if !writes.isEmpty { unprocessed[member.key] = writes }
        }
        return DynamoDBBatchWriteItemReply(unprocessedItems: unprocessed, consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")),
                                           itemCollectionMetrics: try DynamoDBItemCollectionMetrics.byTable(json.wireMember("ItemCollectionMetrics"),
                                                                                                            operation: operation))
    }
}

/// BatchWriteItem's reply.
public struct DynamoDBBatchWriteItemReply: Hashable, Sendable {
    /// The writes DynamoDB didn't get to, as they'd be sent again.
    public var unprocessedItems: [String: [DynamoDBWriteRequest]]
    public var consumedCapacity: [DynamoDBConsumedCapacity]
    public var itemCollectionMetrics: [String: [DynamoDBItemCollectionMetrics]]

    public init(unprocessedItems: [String: [DynamoDBWriteRequest]] = [:], consumedCapacity: [DynamoDBConsumedCapacity] = [],
                itemCollectionMetrics: [String: [DynamoDBItemCollectionMetrics]] = [:]) {
        self.unprocessedItems = unprocessedItems
        self.consumedCapacity = consumedCapacity
        self.itemCollectionMetrics = itemCollectionMetrics
    }
}
