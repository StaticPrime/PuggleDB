import Foundation

/// A Query or a Scan as a saved query keeps it: the table (and index), the expressions as written, their placeholders,
/// and how to read. Its query target's `collection` is the table's name. Later versions add optional fields only, so
/// older saved queries keep opening.
public struct DynamoDBSavedRequest: Hashable, Sendable, Codable {
    /// Whether it reads one partition (a Query) or everything (a Scan).
    public enum Operation: String, Hashable, Sendable, Codable, CaseIterable {
        case query, scan

        /// "Query", "Scan".
        public var displayName: String {
            switch self {
            case .query: "Query"
            case .scan: "Scan"
            }
        }
    }

    public var tableName: String
    /// The index it reads instead of the table; nil for the table.
    public var indexName: String?
    public var operation: Operation
    /// A Query's "#pk = :pk AND begins_with(#sk, :sk)"; empty for a Scan.
    public var keyConditionExpression: String
    /// Which items to keep; empty for all.
    public var filterExpression: String
    /// Which attributes to return; empty for all.
    public var projectionExpression: String
    /// `ExpressionAttributeNames`: "#pk" → "customerId".
    public var names: [String: String]
    /// `ExpressionAttributeValues` as DynamoDB JSON text, `{":pk": {"S": "C-1"}}`; empty for none. Kept as the person
    /// wrote it, so a value that no longer parses still opens to be fixed.
    public var values: String
    /// A strongly consistent read.
    public var consistentRead: Bool
    /// A Query's sort-key order: true ascending (DynamoDB's default), false descending.
    public var scanIndexForward: Bool
    /// The most items to read per page; nil for DynamoDB's own limit of 1 MB.
    public var limit: Int?
    /// A parallel Scan's `TotalSegments`, every segment read together; nil for a Query or a Scan read as one. Saves
    /// from before it was kept read as nil.
    public var totalSegments: Int?

    public init(tableName: String, indexName: String? = nil, operation: Operation = .query, keyConditionExpression: String = "",
                filterExpression: String = "", projectionExpression: String = "", names: [String: String] = [:], values: String = "",
                consistentRead: Bool = false, scanIndexForward: Bool = true, limit: Int? = nil, totalSegments: Int? = nil) {
        self.tableName = tableName
        self.indexName = indexName
        self.operation = operation
        self.keyConditionExpression = keyConditionExpression
        self.filterExpression = filterExpression
        self.projectionExpression = projectionExpression
        self.names = names
        self.values = values
        self.consistentRead = consistentRead
        self.scanIndexForward = scanIndexForward
        self.limit = limit
        self.totalSegments = totalSegments
    }

    private enum CodingKeys: String, CodingKey {
        case tableName, indexName, operation, keyConditionExpression, filterExpression, projectionExpression, names, values, consistentRead
        case scanIndexForward, limit, totalSegments
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tableName = try container.decodeIfPresent(String.self, forKey: .tableName) ?? ""
        indexName = try container.decodeIfPresent(String.self, forKey: .indexName)
        operation = (try? container.decodeIfPresent(Operation.self, forKey: .operation)) ?? .query
        keyConditionExpression = try container.decodeIfPresent(String.self, forKey: .keyConditionExpression) ?? ""
        filterExpression = try container.decodeIfPresent(String.self, forKey: .filterExpression) ?? ""
        projectionExpression = try container.decodeIfPresent(String.self, forKey: .projectionExpression) ?? ""
        names = try container.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        values = try container.decodeIfPresent(String.self, forKey: .values) ?? ""
        consistentRead = try container.decodeIfPresent(Bool.self, forKey: .consistentRead) ?? false
        scanIndexForward = try container.decodeIfPresent(Bool.self, forKey: .scanIndexForward) ?? true
        limit = try container.decodeIfPresent(Int.self, forKey: .limit)
        totalSegments = try container.decodeIfPresent(Int.self, forKey: .totalSegments)
    }

    /// The placeholders' values, read from `values`. Throws `DynamoDBValueError` with where the text is wrong.
    public func valueMap() throws(DynamoDBValueError) -> [String: DynamoDBValue] {
        let text = values.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [:] }
        var result: [String: DynamoDBValue] = [:]
        for attribute in try DynamoDBJSON.item(from: text).attributes { result[attribute.name] = attribute.value }
        return result
    }

    /// The settings the request reads with, from the first page.
    public func readOptions() throws(DynamoDBValueError) -> DynamoDBReadOptions {
        DynamoDBReadOptions(indexName: indexName.flatMap { $0.isEmpty ? nil : $0 }, filterExpression: filterExpression.isEmpty ? nil : filterExpression,
                            projectionExpression: projectionExpression.isEmpty ? nil : projectionExpression,
                            expressionAttributes: DynamoDBExpressionAttributes(names: names, values: try valueMap()), limit: limit,
                            consistentRead: consistentRead ? true : nil)
    }

    /// The Query it saves; nil for a Scan.
    public func queryRequest() throws(DynamoDBValueError) -> DynamoDBQueryRequest? {
        guard operation == .query else { return nil }
        return DynamoDBQueryRequest(tableName: tableName, keyConditionExpression: keyConditionExpression, scanIndexForward: scanIndexForward ? nil : false,
                                    options: try readOptions())
    }

    /// The Scan it saves; nil for a Query.
    public func scanRequest() throws(DynamoDBValueError) -> DynamoDBScanRequest? {
        guard operation == .scan else { return nil }
        return DynamoDBScanRequest(tableName: tableName, options: try readOptions())
    }

    /// The request as lines, for previews and search: "Query orders (index byCustomer)", then each expression.
    public var text: String {
        var lines = [operation.displayName + " " + tableName + (indexName.map { $0.isEmpty ? "" : " (index \($0))" } ?? "")]
        if operation == .query, !keyConditionExpression.isEmpty { lines.append("key: " + keyConditionExpression) }
        if !filterExpression.isEmpty { lines.append("filter: " + filterExpression) }
        if !projectionExpression.isEmpty { lines.append("projection: " + projectionExpression) }
        for name in names.keys.sorted() { lines.append(name + " = " + (names[name] ?? "")) }
        let values = values.trimmingCharacters(in: .whitespacesAndNewlines)
        if !values.isEmpty { lines.append("values: " + values.replacingOccurrences(of: "\n", with: " ")) }
        if consistentRead { lines.append("consistent read") }
        if operation == .query, !scanIndexForward { lines.append("descending") }
        if let limit { lines.append("limit: \(limit)") }
        if operation == .scan, let totalSegments, totalSegments > 1 { lines.append("segments: \(totalSegments)") }
        return lines.joined(separator: "\n")
    }
}
