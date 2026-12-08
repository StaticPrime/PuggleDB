import Foundation

/// Whether a PartiQL statement changes something: anything but a SELECT (after any comments and white space).
enum DynamoDBStatementKind {
    static func isWrite(_ statement: String) -> Bool {
        var text = Substring(statement)
        while true {
            text = text.drop { $0.isWhitespace }
            if text.hasPrefix("--") {
                text = text.drop { $0 != "\n" }
            } else if text.hasPrefix("/*"), let end = text.range(of: "*/") {
                text = text[end.upperBound...]
            } else {
                break
            }
        }
        let word = text.prefix { $0.isLetter }.uppercased()
        return word != "SELECT"
    }
}

// MARK: ExecuteStatement

/// ExecuteStatement: one PartiQL statement, its `?` parameters bound in order. A SELECT comes back a page at a time;
/// the next page is the same statement and parameters with the last page's `nextToken`.
public struct DynamoDBExecuteStatementRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ExecuteStatement"

    /// The statement: 1 to 8192 characters.
    public var statement: String
    /// The `?` placeholders' values, in order; left out when empty.
    public var parameters: [DynamoDBValue]
    public var consistentRead: Bool?
    /// Where this page starts: the last page's `nextToken`.
    public var nextToken: String?
    /// The most items to read (before filtering) on this page.
    public var limit: Int?
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?
    /// Sends the item as it was back with a failed condition.
    public var returnsItemOnConditionFailure: Bool
    /// Whether the statement changes something; read from its first word unless set.
    public var isWrite: Bool

    public init(statement: String, parameters: [DynamoDBValue] = [], consistentRead: Bool? = nil, nextToken: String? = nil, limit: Int? = nil,
                returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil, returnsItemOnConditionFailure: Bool = false, isWrite: Bool? = nil) {
        self.statement = statement
        self.parameters = parameters
        self.consistentRead = consistentRead
        self.nextToken = nextToken
        self.limit = limit
        self.returnConsumedCapacity = returnConsumedCapacity
        self.returnsItemOnConditionFailure = returnsItemOnConditionFailure
        self.isWrite = isWrite ?? DynamoDBStatementKind.isWrite(statement)
    }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("Statement", statement)
        if !parameters.isEmpty { object.set("Parameters", RelationalJSONValue.array(parameters.map { DynamoDBJSON.json($0) })) }
        object.set("ConsistentRead", consistentRead)
        object.set("NextToken", nextToken)
        object.set("Limit", limit)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        object.set("ReturnValuesOnConditionCheckFailure", returnsItemOnConditionFailure ? "ALL_OLD" : nil)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBExecuteStatementReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        return DynamoDBExecuteStatementReply(items: try DynamoDBWire.items(json.wireMember("Items"), operation: operation),
                                             nextToken: json.wireMember("NextToken")?.wireString,
                                             lastEvaluatedKey: try DynamoDBWire.item(json.wireMember("LastEvaluatedKey"), operation: operation),
                                             consumedCapacity: DynamoDBConsumedCapacity.one(json.wireMember("ConsumedCapacity")))
    }
}

/// ExecuteStatement's reply.
public struct DynamoDBExecuteStatementReply: Hashable, Sendable {
    public var items: [DynamoDBItem]
    /// Where the next page starts; nil on the last page. A page may be empty and still have one.
    public var nextToken: String?
    /// Where the read stopped, for showing; paging goes by `nextToken`.
    public var lastEvaluatedKey: DynamoDBItem?
    public var consumedCapacity: DynamoDBConsumedCapacity?

    public init(items: [DynamoDBItem] = [], nextToken: String? = nil, lastEvaluatedKey: DynamoDBItem? = nil,
                consumedCapacity: DynamoDBConsumedCapacity? = nil) {
        self.items = items
        self.nextToken = nextToken
        self.lastEvaluatedKey = lastEvaluatedKey
        self.consumedCapacity = consumedCapacity
    }
}

// MARK: BatchExecuteStatement

/// One statement of a batch or a transaction, with its parameters.
public struct DynamoDBParameterizedStatement: Hashable, Sendable {
    public var statement: String
    public var parameters: [DynamoDBValue]
    /// For a batch's SELECT only.
    public var consistentRead: Bool?
    public var returnsItemOnConditionFailure: Bool

    public init(statement: String, parameters: [DynamoDBValue] = [], consistentRead: Bool? = nil, returnsItemOnConditionFailure: Bool = false) {
        self.statement = statement
        self.parameters = parameters
        self.consistentRead = consistentRead
        self.returnsItemOnConditionFailure = returnsItemOnConditionFailure
    }

    var json: RelationalJSONValue {
        var object = DynamoDBWireObject()
        object.set("Statement", statement)
        if !parameters.isEmpty { object.set("Parameters", RelationalJSONValue.array(parameters.map { DynamoDBJSON.json($0) })) }
        object.set("ConsistentRead", consistentRead)
        object.set("ReturnValuesOnConditionCheckFailure", returnsItemOnConditionFailure ? "ALL_OLD" : nil)
        return object.json
    }
}

/// BatchExecuteStatement: up to 25 statements, all reads or all writes, each succeeding or failing on its own. HTTP 200
/// even when some fail: each response says.
public struct DynamoDBBatchExecuteStatementRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "BatchExecuteStatement"
    /// The most statements one batch may hold.
    public static let maxStatements = 25

    public var statements: [DynamoDBParameterizedStatement]
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(statements: [DynamoDBParameterizedStatement], returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.statements = statements
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    public var isWrite: Bool { statements.contains { DynamoDBStatementKind.isWrite($0.statement) } }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("Statements", RelationalJSONValue.array(statements.map(\.json)))
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBBatchExecuteStatementReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        var responses: [DynamoDBBatchStatementResponse] = []
        for entry in json.wireMember("Responses")?.wireArray ?? [] {
            let error = try entry.wireMember("Error").map { error in
                DynamoDBBatchStatementError(code: error.wireMember("Code")?.wireString ?? "", message: error.wireMember("Message")?.wireString ?? "",
                                            item: try DynamoDBWire.item(error.wireMember("Item"), operation: operation))
            }
            responses.append(DynamoDBBatchStatementResponse(tableName: entry.wireMember("TableName")?.wireString,
                                                            item: try DynamoDBWire.item(entry.wireMember("Item"), operation: operation), error: error))
        }
        return DynamoDBBatchExecuteStatementReply(responses: responses,
                                                  consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")))
    }
}

/// Why one statement of a batch failed.
public struct DynamoDBBatchStatementError: Hashable, Sendable {
    /// "ConditionalCheckFailed", "DuplicateItem", "ValidationError", "ResourceNotFound"…
    public var code: String
    public var message: String
    /// The item as it was, when the statement asked for it on a failed condition.
    public var item: DynamoDBItem?

    public init(code: String, message: String, item: DynamoDBItem? = nil) {
        self.code = code
        self.message = message
        self.item = item
    }
}

/// One statement's outcome in a batch.
public struct DynamoDBBatchStatementResponse: Hashable, Sendable {
    public var tableName: String?
    /// A SELECT's item.
    public var item: DynamoDBItem?
    /// Why it failed; nil when it succeeded.
    public var error: DynamoDBBatchStatementError?

    public init(tableName: String? = nil, item: DynamoDBItem? = nil, error: DynamoDBBatchStatementError? = nil) {
        self.tableName = tableName
        self.item = item
        self.error = error
    }
}

/// BatchExecuteStatement's reply.
public struct DynamoDBBatchExecuteStatementReply: Hashable, Sendable {
    /// One per statement, in request order.
    public var responses: [DynamoDBBatchStatementResponse]
    public var consumedCapacity: [DynamoDBConsumedCapacity]

    public init(responses: [DynamoDBBatchStatementResponse] = [], consumedCapacity: [DynamoDBConsumedCapacity] = []) {
        self.responses = responses
        self.consumedCapacity = consumedCapacity
    }
}

// MARK: ExecuteTransaction

/// ExecuteTransaction: up to 100 statements done together or not at all, all reads or all writes (EXISTS checks
/// beside writes). With a `clientRequestToken`, sending it again within 10 minutes does nothing more.
public struct DynamoDBExecuteTransactionRequest: DynamoDBRequest, Hashable {
    public static let service = DynamoDBService.dynamoDB
    public static let operation = "ExecuteTransaction"
    /// The most statements one transaction may hold.
    public static let maxStatements = 100

    public var transactStatements: [DynamoDBParameterizedStatement]
    public var clientRequestToken: String?
    public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

    public init(transactStatements: [DynamoDBParameterizedStatement], clientRequestToken: String? = UUID().uuidString,
                returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
        self.transactStatements = transactStatements
        self.clientRequestToken = clientRequestToken
        self.returnConsumedCapacity = returnConsumedCapacity
    }

    public var isWrite: Bool { transactStatements.contains { DynamoDBStatementKind.isWrite($0.statement) && !Self.isExistsCheck($0.statement) } }

    public var isIdempotent: Bool { !isWrite || clientRequestToken != nil }

    /// Whether a statement is an `EXISTS(…)` check, which reads.
    static func isExistsCheck(_ statement: String) -> Bool {
        statement.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("EXISTS")
    }

    public func body() throws -> Data {
        var object = DynamoDBWireObject()
        object.set("TransactStatements", RelationalJSONValue.array(transactStatements.map { statement in
            var plain = statement
            plain.consistentRead = nil
            return plain.json
        }))
        object.set("ClientRequestToken", clientRequestToken)
        object.set("ReturnConsumedCapacity", returnConsumedCapacity?.rawValue)
        return object.data
    }

    public static func response(from data: Data) throws -> DynamoDBExecuteTransactionReply {
        let json = try DynamoDBWire.object(data, operation: operation)
        var items: [DynamoDBItem?] = []
        for entry in json.wireMember("Responses")?.wireArray ?? [] {
            items.append(try DynamoDBWire.item(entry.wireMember("Item"), operation: operation))
        }
        return DynamoDBExecuteTransactionReply(items: items, consumedCapacity: DynamoDBConsumedCapacity.list(json.wireMember("ConsumedCapacity")))
    }
}

/// ExecuteTransaction's reply.
public struct DynamoDBExecuteTransactionReply: Hashable, Sendable {
    /// For a transaction of reads, one per statement in order: the item, or nil.
    public var items: [DynamoDBItem?]
    public var consumedCapacity: [DynamoDBConsumedCapacity]

    public init(items: [DynamoDBItem?] = [], consumedCapacity: [DynamoDBConsumedCapacity] = []) {
        self.items = items
        self.consumedCapacity = consumedCapacity
    }
}
