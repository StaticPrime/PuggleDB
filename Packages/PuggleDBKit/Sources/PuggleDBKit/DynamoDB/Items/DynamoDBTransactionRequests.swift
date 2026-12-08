import Foundation

// MARK: TransactGetItems

/// One read of a TransactGetItems.
public struct DynamoDBTransactGet: Hashable, Sendable {
    public var tableName: String
    /// The whole primary key.
    public var key: DynamoDBItem
    public var projectionExpression: String?
    public var expressionAttributeNames: [String: String]

    public init(tableName: String, key: DynamoDBItem, projectionExpression: String? = nil, expressionAttributeNames: [String: String] = [:]) {
        self.tableName = tableName
        self.key = key
        self.projectionExpression = projectionExpression
        self.expressionAttributeNames = expressionAttributeNames
    }

    var json: RelationalJSONValue {
        var get = DynamoDBWireObject()
        get.set("TableName", tableName)
        get.set("Key", key)
        get.set("ProjectionExpression", projectionExpression)
        get.set("ExpressionAttributeNames", names: expressionAttributeNames)
        return .object([RelationalJSONMember(key: "Get", value: get.json)])
    }
}

/// TransactGetItems: up to 100 items read together, as they were at one moment.
public struct DynamoDBTransactGetItemsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "TransactGetItems"
    /// The most reads one transaction may hold.
    public static let maxItems = 100

    public var transactItems: [DynamoDBTransactGet]
    /// `none` or `total`.
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(transactItems: [DynamoDBTransactGet], returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.transactItems = transactItems
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TransactItems", RelationalJSONValue.array(transactItems.map(\.json)))
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTransactGetItemsReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        var items: [DynamoDBItem?] = []
        for entry in json.wireMember("Responses")?.wireArray ?? [] {
            items.append(try DynamoDBWire.item(entry.wireMember("Item"), operation: operation))
        }
        return DynamoDBTransactGetItemsReply(items: items, consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")))
    }
}

/// TransactGetItems' reply.
public struct DynamoDBTransactGetItemsReply: Hashable, Sendable {
    /// One per read, in request order: the item, or nil when there's none with that key.
    public var items: [DynamoDBItem?]
    public var consumedCapacity: [DynamoDBConsumedCapacity]

    public init(items: [DynamoDBItem?], consumedCapacity: [DynamoDBConsumedCapacity] = []) {
        self.items = items
        self.consumedCapacity = consumedCapacity
    }
}

// MARK: TransactWriteItems

/// One action of a TransactWriteItems: a condition to check, or a put, update or delete with an optional condition.
public enum DynamoDBTransactWrite: Hashable, Sendable {
    case conditionCheck(tableName: String, key: DynamoDBItem, conditionExpression: String, expressionAttributes: DynamoDBExpressionAttributes = .init(),
                        returnsItemOnConditionFailure: Bool = false)
    case put(tableName: String, item: DynamoDBItem, conditionExpression: String? = nil, expressionAttributes: DynamoDBExpressionAttributes = .init(),
             returnsItemOnConditionFailure: Bool = false)
    case update(tableName: String, key: DynamoDBItem, updateExpression: String, conditionExpression: String? = nil,
                expressionAttributes: DynamoDBExpressionAttributes = .init(), returnsItemOnConditionFailure: Bool = false)
    case delete(tableName: String, key: DynamoDBItem, conditionExpression: String? = nil, expressionAttributes: DynamoDBExpressionAttributes = .init(),
                returnsItemOnConditionFailure: Bool = false)

    /// The table it acts on.
    public var tableName: String {
        switch self {
        case .conditionCheck(let table, _, _, _, _), .put(let table, _, _, _, _), .update(let table, _, _, _, _, _), .delete(let table, _, _, _, _): table
        }
    }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        let name: String
        switch self {
        case .conditionCheck(let table, let key, let condition, let attributes, let returnsItem):
            name = "ConditionCheck"
            object.set("TableName", table)
            object.set("Key", key)
            object.set("ConditionExpression", condition)
            attributes.write(into: &object)
            object.set("ReturnValuesOnConditionCheckFailure", returnsItem ? "ALL_OLD" : nil)
        case .put(let table, let item, let condition, let attributes, let returnsItem):
            name = "Put"
            object.set("TableName", table)
            object.set("Item", item)
            object.set("ConditionExpression", condition)
            attributes.write(into: &object)
            object.set("ReturnValuesOnConditionCheckFailure", returnsItem ? "ALL_OLD" : nil)
        case .update(let table, let key, let update, let condition, let attributes, let returnsItem):
            name = "Update"
            object.set("TableName", table)
            object.set("Key", key)
            object.set("UpdateExpression", update)
            object.set("ConditionExpression", condition)
            attributes.write(into: &object)
            object.set("ReturnValuesOnConditionCheckFailure", returnsItem ? "ALL_OLD" : nil)
        case .delete(let table, let key, let condition, let attributes, let returnsItem):
            name = "Delete"
            object.set("TableName", table)
            object.set("Key", key)
            object.set("ConditionExpression", condition)
            attributes.write(into: &object)
            object.set("ReturnValuesOnConditionCheckFailure", returnsItem ? "ALL_OLD" : nil)
        }
        return .object([RelationalJSONMember(key: name, value: object.json)])
    }
}

/// TransactWriteItems: up to 100 actions done together or not at all. With a `clientRequestToken`, sending it again
/// within 10 minutes does nothing more, so it's tried again after a lost reply or a fault.
public struct DynamoDBTransactWriteItemsRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "TransactWriteItems"
    /// The most actions one transaction may hold.
    public static let maxItems = 100

    public var transactItems: [DynamoDBTransactWrite]
    /// 1 to 36 characters, the same for every try of the same transaction; nil for none.
    public var clientRequestToken: String?
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?
    public var returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics?

    public init(transactItems: [DynamoDBTransactWrite], clientRequestToken: String? = UUID().uuidString,
                returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil, returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics? = nil) {
        self.transactItems = transactItems
        self.clientRequestToken = clientRequestToken
        self.returnConsumedCapacity = returnConsumedCapacity
        self.returnItemCollectionMetrics = returnItemCollectionMetrics
    }

    public var isWrite: Bool { true }

    public var isIdempotent: Bool { clientRequestToken != nil }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TransactItems", RelationalJSONValue.array(transactItems.map(\.json)))
        object.set("ClientRequestToken", clientRequestToken)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        object.set("ReturnItemCollectionMetrics", returnItemCollectionMetrics?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBTransactWriteItemsReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBTransactWriteItemsReply(consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")),
                                               itemCollectionMetrics: try DynamoDBItemCollectionMetrics.byTable(json.wireMember("ItemCollectionMetrics"),
                                                                                                                operation: operation))
    }
}

/// TransactWriteItems' reply.
public struct DynamoDBTransactWriteItemsReply: Hashable, Sendable {
    public var consumedCapacity: [DynamoDBConsumedCapacity]
    public var itemCollectionMetrics: [String: [DynamoDBItemCollectionMetrics]]

    public init(consumedCapacity: [DynamoDBConsumedCapacity] = [], itemCollectionMetrics: [String: [DynamoDBItemCollectionMetrics]] = [:]) {
        self.consumedCapacity = consumedCapacity
        self.itemCollectionMetrics = itemCollectionMetrics
    }
}
