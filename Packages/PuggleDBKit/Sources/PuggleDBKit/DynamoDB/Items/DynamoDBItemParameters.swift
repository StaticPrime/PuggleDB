import Foundation

/// What a write sends back of the item (`ReturnValues`): PutItem and DeleteItem take `none` and `allOld`, UpdateItem
/// all five.
public enum DynamoDBReturnValues: String, Hashable, Sendable, Codable, CaseIterable {
    case none = "NONE"
    case allOld = "ALL_OLD"
    case updatedOld = "UPDATED_OLD"
    case allNew = "ALL_NEW"
    case updatedNew = "UPDATED_NEW"
}

/// How much of the capacity a request used DynamoDB reports (`ReturnConsumedCapacity`): none, the total, or the total
/// with each table's and index's share. TransactGetItems takes `none` and `total`.
public enum DynamoDBReturnConsumedCapacity: String, Hashable, Sendable, Codable, CaseIterable {
    case none = "NONE"
    case total = "TOTAL"
    case indexes = "INDEXES"
}

/// Whether a write to a table with a local secondary index reports its item collection's size
/// (`ReturnItemCollectionMetrics`).
public enum DynamoDBReturnItemCollectionMetrics: String, Hashable, Sendable, Codable, CaseIterable {
    case none = "NONE"
    case size = "SIZE"
}

/// What a Query or Scan returns of each item (`Select`).
public enum DynamoDBSelect: String, Hashable, Sendable, Codable, CaseIterable {
    case allAttributes = "ALL_ATTRIBUTES"
    case allProjectedAttributes = "ALL_PROJECTED_ATTRIBUTES"
    case specificAttributes = "SPECIFIC_ATTRIBUTES"
    case count = "COUNT"
}

/// The read or write capacity a request used of one table or index.
public struct DynamoDBCapacity: Hashable, Sendable {
    public var capacityUnits: Double?
    public var readCapacityUnits: Double?
    public var writeCapacityUnits: Double?

    public init(capacityUnits: Double? = nil, readCapacityUnits: Double? = nil, writeCapacityUnits: Double? = nil) {
        self.capacityUnits = capacityUnits
        self.readCapacityUnits = readCapacityUnits
        self.writeCapacityUnits = writeCapacityUnits
    }

    init(_ json: RelationalJSONValue) {
        capacityUnits = json.wireMember("CapacityUnits")?.wireDouble
        readCapacityUnits = json.wireMember("ReadCapacityUnits")?.wireDouble
        writeCapacityUnits = json.wireMember("WriteCapacityUnits")?.wireDouble
    }
}

/// The capacity a request used (`ConsumedCapacity`): in all, of the table, and of each index, when the request asked.
public struct DynamoDBConsumedCapacity: Hashable, Sendable {
    public var tableName: String
    /// In all, as `capacityUnits`, and split into reads and writes when DynamoDB says.
    public var total: DynamoDBCapacity
    /// The table's share.
    public var table: DynamoDBCapacity?
    /// Each local secondary index's share, by name.
    public var localSecondaryIndexes: [String: DynamoDBCapacity]
    /// Each global secondary index's share, by name.
    public var globalSecondaryIndexes: [String: DynamoDBCapacity]

    public init(tableName: String, total: DynamoDBCapacity, table: DynamoDBCapacity? = nil, localSecondaryIndexes: [String: DynamoDBCapacity] = [:],
                globalSecondaryIndexes: [String: DynamoDBCapacity] = [:]) {
        self.tableName = tableName
        self.total = total
        self.table = table
        self.localSecondaryIndexes = localSecondaryIndexes
        self.globalSecondaryIndexes = globalSecondaryIndexes
    }

    init(_ json: RelationalJSONValue) {
        tableName = json.wireMember("TableName")?.wireString ?? ""
        total = DynamoDBCapacity(json)
        table = json.wireMember("Table").map(DynamoDBCapacity.init)
        localSecondaryIndexes = Self.indexes(json.wireMember("LocalSecondaryIndexes"))
        globalSecondaryIndexes = Self.indexes(json.wireMember("GlobalSecondaryIndexes"))
    }

    private static func indexes(_ json: RelationalJSONValue?) -> [String: DynamoDBCapacity] {
        var result: [String: DynamoDBCapacity] = [:]
        for member in json?.wireMembers ?? [] { result[member.key] = DynamoDBCapacity(member.value) }
        return result
    }

    /// A reply's `ConsumedCapacity` when it's one object.
    static func one(_ json: RelationalJSONValue?) -> DynamoDBConsumedCapacity? {
        guard let json, json.wireMembers != nil else { return nil }
        return DynamoDBConsumedCapacity(json)
    }

    /// A reply's `ConsumedCapacity` when it's a list (batches and transactions).
    static func list(_ json: RelationalJSONValue?) -> [DynamoDBConsumedCapacity] {
        (json?.wireArray ?? []).map(DynamoDBConsumedCapacity.init)
    }
}

/// The size of an item collection (the items with one partition key in a table with a local secondary index), when a
/// write asked for it.
public struct DynamoDBItemCollectionMetrics: Hashable, Sendable {
    /// The partition key.
    public var itemCollectionKey: DynamoDBItem
    /// The estimated size in GB, as a low and a high bound.
    public var sizeEstimateRangeGB: [Double]

    public init(itemCollectionKey: DynamoDBItem, sizeEstimateRangeGB: [Double]) {
        self.itemCollectionKey = itemCollectionKey
        self.sizeEstimateRangeGB = sizeEstimateRangeGB
    }

    static func read(_ json: RelationalJSONValue?, operation: String) throws -> DynamoDBItemCollectionMetrics? {
        guard let json, json.wireMembers != nil else { return nil }
        return DynamoDBItemCollectionMetrics(itemCollectionKey: try DynamoDBWire.item(json.wireMember("ItemCollectionKey"), operation: operation) ?? [:],
                                             sizeEstimateRangeGB: (json.wireMember("SizeEstimateRangeGB")?.wireArray ?? []).compactMap(\.wireDouble))
    }

    /// A batch's or transaction's `ItemCollectionMetrics`: table name → metrics.
    static func byTable(_ json: RelationalJSONValue?, operation: String) throws -> [String: [DynamoDBItemCollectionMetrics]] {
        var result: [String: [DynamoDBItemCollectionMetrics]] = [:]
        for member in json?.wireMembers ?? [] {
            var metrics: [DynamoDBItemCollectionMetrics] = []
            for entry in member.value.wireArray ?? [] {
                if let read = try read(entry, operation: operation) { metrics.append(read) }
            }
            result[member.key] = metrics
        }
        return result
    }
}

/// The parts of an expression every item request may carry: `ExpressionAttributeNames` (`#n0` → a name) and
/// `ExpressionAttributeValues` (`:v0` → a value). Only the placeholders the request's expressions use may be given:
/// DynamoDB refuses the rest.
public struct DynamoDBExpressionAttributes: Hashable, Sendable {
    public var names: [String: String]
    public var values: [String: DynamoDBValue]

    public init(names: [String: String] = [:], values: [String: DynamoDBValue] = [:]) {
        self.names = names
        self.values = values
    }

    public var isEmpty: Bool { names.isEmpty && values.isEmpty }

    /// Writes both maps into a request object, each left out when empty.
    func write(into object: inout DynamoDBWireObject) {
        object.set("ExpressionAttributeNames", names: names)
        object.set("ExpressionAttributeValues", values: values)
    }

    /// The maps from a saved request object.
    static func read(_ json: RelationalJSONValue, operation: String) throws -> DynamoDBExpressionAttributes {
        var result = DynamoDBExpressionAttributes()
        for member in json.wireMember("ExpressionAttributeNames")?.wireMembers ?? [] {
            if let name = member.value.wireString { result.names[member.key] = name }
        }
        for member in json.wireMember("ExpressionAttributeValues")?.wireMembers ?? [] {
            result.values[member.key] = try DynamoDBWire.value(member.value, operation: operation)
        }
        return result
    }
}
