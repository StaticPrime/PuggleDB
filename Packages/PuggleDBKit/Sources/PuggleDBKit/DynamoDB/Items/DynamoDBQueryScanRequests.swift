import Foundation

/// One page of a Query or a Scan (or of a PartiQL SELECT): the items DynamoDB read and kept, and where the next page
/// starts. A page may be empty and still have a next one: DynamoDB reads at most `Limit` items or 1 MB, then filters.
public struct DynamoDBItemPage: Hashable, Sendable {
    public var items: [DynamoDBItem]
    /// How many items matched the filter (with `Select: COUNT`, the only answer).
    public var count: Int
    /// How many items DynamoDB read before filtering.
    public var scannedCount: Int
    /// Where the next page starts; nil on the last page.
    public var lastEvaluatedKey: DynamoDBItem?
    public var consumedCapacity: DynamoDBConsumedCapacity?

    public init(items: [DynamoDBItem], count: Int? = nil, scannedCount: Int? = nil, lastEvaluatedKey: DynamoDBItem? = nil,
                consumedCapacity: DynamoDBConsumedCapacity? = nil) {
        self.items = items
        self.count = count ?? items.count
        self.scannedCount = scannedCount ?? count ?? items.count
        self.lastEvaluatedKey = lastEvaluatedKey
        self.consumedCapacity = consumedCapacity
    }

    /// Whether there's a page after this one.
    public var hasMore: Bool { lastEvaluatedKey != nil }

    static func read(_ data: Data, operation: String) throws -> DynamoDBItemPage {
        let json = try DynamoDBWire.object(data, operation: operation)
        let items = try DynamoDBWire.items(json.wireMember("Items"), operation: operation)
        return DynamoDBItemPage(items: items, count: json.wireMember("Count")?.wireInt, scannedCount: json.wireMember("ScannedCount")?.wireInt,
                                lastEvaluatedKey: try DynamoDBWire.item(json.wireMember("LastEvaluatedKey"), operation: operation),
                                consumedCapacity: DynamoDBConsumedCapacity.one(json.wireMember("ConsumedCapacity")))
    }
}

/// The settings a Query and a Scan share: what to read, how, and from where.
public struct DynamoDBReadOptions: Hashable, Sendable {
    /// The index to read instead of the table.
    public var indexName: String?
    /// Which items to keep of those read; nil for all.
    public var filterExpression: String?
    /// Which attributes to return; nil for all (or all projected, on an index).
    public var projectionExpression: String?
    /// The placeholders of the key condition, filter and projection.
    public var expressionAttributes: DynamoDBExpressionAttributes
    public var select: DynamoDBSelect?
    /// The most items to read (before filtering) on this page.
    public var limit: Int?
    /// A strongly consistent read; not on a global secondary index.
    public var consistentRead: Bool?
    /// Where this page starts: the last page's `lastEvaluatedKey`, unchanged.
    public var exclusiveStartKey: DynamoDBItem?
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(indexName: String? = nil, filterExpression: String? = nil, projectionExpression: String? = nil,
                expressionAttributes: DynamoDBExpressionAttributes = DynamoDBExpressionAttributes(), select: DynamoDBSelect? = nil, limit: Int? = nil,
                consistentRead: Bool? = nil, exclusiveStartKey: DynamoDBItem? = nil, returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.indexName = indexName
        self.filterExpression = filterExpression
        self.projectionExpression = projectionExpression
        self.expressionAttributes = expressionAttributes
        self.select = select
        self.limit = limit
        self.consistentRead = consistentRead
        self.exclusiveStartKey = exclusiveStartKey
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    func write(into object: inout DynamoDBWireObject) {
        object.set("IndexName", indexName)
        object.set("FilterExpression", filterExpression)
        object.set("ProjectionExpression", projectionExpression)
        expressionAttributes.write(into: &object)
        object.set("Select", select?.rawValue)
        object.set("Limit", limit)
        object.set("ConsistentRead", consistentRead)
        object.set("ExclusiveStartKey", exclusiveStartKey)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
    }
}

/// A request that reads items a page at a time, from `exclusiveStartKey` on: a Query or a Scan.
public protocol DynamoDBPagedRead: DynamoDBRequest where Response == DynamoDBItemPage {
    var options: DynamoDBReadOptions { get set }
}

// MARK: Query

/// Query: the items with one partition key, in sort-key order, optionally narrowed by a sort key condition.
public struct DynamoDBQueryRequest: DynamoDBPagedRead, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "Query"

    public var tableName: String
    /// "#n0 = :v0 AND begins_with(#n1, :v1)".
    public var keyConditionExpression: String
    /// Sort-key order: true (DynamoDB's default) ascending, false descending.
    public var scanIndexForward: Bool?
    public var options: DynamoDBReadOptions

    public init(tableName: String, keyConditionExpression: String, scanIndexForward: Bool? = nil, options: DynamoDBReadOptions = DynamoDBReadOptions()) {
        self.tableName = tableName
        self.keyConditionExpression = keyConditionExpression
        self.scanIndexForward = scanIndexForward
        self.options = options
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("KeyConditionExpression", keyConditionExpression)
        object.set("ScanIndexForward", scanIndexForward)
        options.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBItemPage {
        try DynamoDBItemPage.read(data, operation: operation)
    }
}

// MARK: Scan

/// Scan: every item of a table or an index, in no particular order, or one segment of a parallel scan.
public struct DynamoDBScanRequest: DynamoDBPagedRead, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "Scan"

    public var tableName: String
    /// This worker's segment of a parallel scan, from 0; given with `totalSegments`.
    public var segment: Int?
    /// How many segments the parallel scan has.
    public var totalSegments: Int?
    public var options: DynamoDBReadOptions

    public init(tableName: String, segment: Int? = nil, totalSegments: Int? = nil, options: DynamoDBReadOptions = DynamoDBReadOptions()) {
        self.tableName = tableName
        self.segment = segment
        self.totalSegments = totalSegments
        self.options = options
    }

    public var isWrite: Bool { false }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TableName", tableName)
        object.set("Segment", segment)
        object.set("TotalSegments", totalSegments)
        options.write(into: &object)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBItemPage {
        try DynamoDBItemPage.read(data, operation: operation)
    }
}
