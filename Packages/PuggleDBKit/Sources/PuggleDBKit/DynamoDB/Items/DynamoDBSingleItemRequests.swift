import Foundation

// MARK: GetItem

/// GetItem: one item by its whole primary key.
public struct DynamoDBGetItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "GetItem"

    public var tableName: String
    /// The whole primary key.
    public var key: DynamoDBItem
    /// A strongly consistent read (twice the read capacity); nil for DynamoDB's default, eventually consistent.
    public var consistentRead: Bool?
    /// The attributes to return ("#n0, #n1.#n2"); nil for all.
    public var projectionExpression: String?
    /// The names the projection's placeholders stand for.
    public var expressionAttributeNames: [String: String]
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(tableName: String, key: DynamoDBItem, consistentRead: Bool? = nil, projectionExpression: String? = nil,
                expressionAttributeNames: [String: String] = [:], returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.tableName = tableName
        self.key = key
        self.consistentRead = consistentRead
        self.projectionExpression = projectionExpression
        self.expressionAttributeNames = expressionAttributeNames
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Key", key)
        object.set("ConsistentRead", consistentRead)
        object.set("ProjectionExpression", projectionExpression)
        object.set("ExpressionAttributeNames", names: expressionAttributeNames)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBGetItemReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBGetItemReply(item: try DynamoDBWire.item(json.wireMember("Item"), operation: operation),
                                    consumedCapacity: DynamoDBConsumedCapacity.one(json.wireMember("ConsumedCapacity")))
    }
}

/// GetItem's reply.
public struct DynamoDBGetItemReply: Hashable, Sendable {
    /// The item; nil when there's none with that key.
    public var item: DynamoDBItem?
    public var consumedCapacity: DynamoDBConsumedCapacity?

    public init(item: DynamoDBItem?, consumedCapacity: DynamoDBConsumedCapacity? = nil) {
        self.item = item
        self.consumedCapacity = consumedCapacity
    }
}

/// What a write (PutItem, UpdateItem, DeleteItem) sends back.
public struct DynamoDBWriteItemReply: Hashable, Sendable {
    /// The item's attributes as `ReturnValues` asked; nil when it asked for none.
    public var attributes: DynamoDBItem?
    public var consumedCapacity: DynamoDBConsumedCapacity?
    public var itemCollectionMetrics: DynamoDBItemCollectionMetrics?

    public init(attributes: DynamoDBItem? = nil, consumedCapacity: DynamoDBConsumedCapacity? = nil,
                itemCollectionMetrics: DynamoDBItemCollectionMetrics? = nil) {
        self.attributes = attributes
        self.consumedCapacity = consumedCapacity
        self.itemCollectionMetrics = itemCollectionMetrics
    }

    static func read(_ data: Data, operation: String) throws -> DynamoDBWriteItemReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBWriteItemReply(attributes: try DynamoDBWire.item(json.wireMember("Attributes"), operation: operation),
                                      consumedCapacity: DynamoDBConsumedCapacity.one(json.wireMember("ConsumedCapacity")),
                                      itemCollectionMetrics: try DynamoDBItemCollectionMetrics.read(json.wireMember("ItemCollectionMetrics"),
                                                                                                     operation: operation))
    }
}

/// The settings every single-item write shares: its condition, the expression's placeholders, and what it reports.
public struct DynamoDBWriteOptions: Hashable, Sendable {
    /// The condition the item must meet for the write to happen; nil for none.
    public var conditionExpression: String?
    /// The placeholders of the condition (and of the update expression).
    public var expressionAttributes: DynamoDBExpressionAttributes
    /// What to send back of the item.
    public var returnValues: DynamoDBReturnValues?
    /// Sends the item as it was back with a failed condition (`ReturnValuesOnConditionCheckFailure: ALL_OLD`).
    public var returnsItemOnConditionFailure: Bool
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?
    public var returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics?

    public init(conditionExpression: String? = nil, expressionAttributes: DynamoDBExpressionAttributes = DynamoDBExpressionAttributes(),
                returnValues: DynamoDBReturnValues? = nil, returnsItemOnConditionFailure: Bool = false,
                returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil, returnItemCollectionMetrics: DynamoDBReturnItemCollectionMetrics? = nil) {
        self.conditionExpression = conditionExpression
        self.expressionAttributes = expressionAttributes
        self.returnValues = returnValues
        self.returnsItemOnConditionFailure = returnsItemOnConditionFailure
        self.returnConsumedCapacity = returnConsumedCapacity
        self.returnItemCollectionMetrics = returnItemCollectionMetrics
    }

    func write(into object: inout DynamoDBWireObject) {
        object.set("ConditionExpression", conditionExpression)
        expressionAttributes.write(into: &object)
        object.set("ReturnValues", returnValues?.rawValue)
        object.set("ReturnValuesOnConditionCheckFailure", returnsItemOnConditionFailure ? "ALL_OLD" : nil)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        object.set("ReturnItemCollectionMetrics", returnItemCollectionMetrics?.rawValue)
    }
}

// MARK: PutItem

/// PutItem: writes a whole item, replacing the one with its key.
public struct DynamoDBPutItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "PutItem"

    public var tableName: String
    public var item: DynamoDBItem
    /// The condition, placeholders and what comes back (`returnValues` takes `none` and `allOld`).
    public var options: DynamoDBWriteOptions

    public init(tableName: String, item: DynamoDBItem, options: DynamoDBWriteOptions = DynamoDBWriteOptions()) {
        self.tableName = tableName
        self.item = item
        self.options = options
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Item", item)
        options.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBWriteItemReply {
        try DynamoDBWriteItemReply.read(data, operation: operation)
    }
}

// MARK: UpdateItem

/// UpdateItem: changes an item's attributes with an update expression, making the item when there's none (unless the
/// condition says it must exist).
public struct DynamoDBUpdateItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "UpdateItem"

    public var tableName: String
    /// The whole primary key.
    public var key: DynamoDBItem
    /// "SET #n0 = :v0 REMOVE #n1"; nil changes nothing but still makes a missing item.
    public var updateExpression: String?
    /// The condition, placeholders and what comes back (all five `returnValues`).
    public var options: DynamoDBWriteOptions

    public init(tableName: String, key: DynamoDBItem, updateExpression: String?, options: DynamoDBWriteOptions = DynamoDBWriteOptions()) {
        self.tableName = tableName
        self.key = key
        self.updateExpression = updateExpression
        self.options = options
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Key", key)
        object.set("UpdateExpression", updateExpression)
        options.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBWriteItemReply {
        try DynamoDBWriteItemReply.read(data, operation: operation)
    }
}

// MARK: DeleteItem

/// DeleteItem: deletes one item by its whole primary key; deleting an item that isn't there succeeds.
public struct DynamoDBDeleteItemRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "DeleteItem"

    public var tableName: String
    /// The whole primary key.
    public var key: DynamoDBItem
    /// The condition, placeholders and what comes back (`returnValues` takes `none` and `allOld`).
    public var options: DynamoDBWriteOptions

    public init(tableName: String, key: DynamoDBItem, options: DynamoDBWriteOptions = DynamoDBWriteOptions()) {
        self.tableName = tableName
        self.key = key
        self.options = options
    }

    public var isWrite: Bool { true }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Key", key)
        options.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBWriteItemReply {
        try DynamoDBWriteItemReply.read(data, operation: operation)
    }
}
