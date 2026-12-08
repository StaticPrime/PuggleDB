import Foundation
import PuggleDBKit

/// What the explorer reads from DynamoDB: every table's name (ListTables, page by page) and a table's description
/// (DescribeTable). Both go to the connection's regional DynamoDB endpoint (`DynamoDBSession.client`), DAX or not.
enum DynamoDBExplorerReads {
    /// How many names one ListTables page asks for: DynamoDB's most.
    static let pageSize = 100

    /// Every table's name, in ListTables's order (by name), following `LastEvaluatedTableName` to the last page.
    static func tableNames(_ session: DynamoDBSession) async throws -> [String] {
        var names: [String] = []
        var start: String?
        repeat {
            try Task.checkCancellation()
            let page = try await session.client.send(DynamoDBListTablesRequest(exclusiveStartTableName: start, limit: pageSize))
            names += page.tableNames
            start = page.lastEvaluatedTableName
        } while start != nil
        return names
    }

    /// A table's description: its keys, indexes, status, billing, stream and approximate size.
    static func describe(_ table: String, session: DynamoDBSession) async throws -> DynamoDBTableDescription {
        try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
    }
}

/// What the explorer and its summary show of a table, read from its description: the explorer's own words for it, in
/// one place.
struct DynamoDBTableFacts: Equatable {
    /// A key attribute: its name and its type ("S", "N" or "B").
    struct Key: Equatable {
        var name: String
        var type: String

        /// "customerId (String)".
        var words: String { name + " (" + DynamoDBTableFacts.typeName(type) + ")" }
    }

    /// A global or local secondary index.
    struct Index: Equatable {
        var name: String
        var isGlobal: Bool
        var partitionKey: Key?
        var sortKey: Key?
        /// "ALL", "KEYS_ONLY" or "INCLUDE", with the attributes INCLUDE names.
        var projection: String
        var projectedAttributes: [String]
        /// A global index's status ("ACTIVE", "CREATING", "UPDATING", "DELETING"); empty for a local one.
        var status: String
        /// Whether a global index is still being filled from the table.
        var isBackfilling: Bool
        var itemCount: Int?
        var sizeBytes: Int?

        /// "GSI" or "LSI".
        var shortKind: String { isGlobal ? "GSI" : "LSI" }
    }

    var name: String
    var arn: String
    /// "ACTIVE", "CREATING", "UPDATING", "DELETING", "ARCHIVING", "ARCHIVED", "INACCESSIBLE_ENCRYPTION_CREDENTIALS".
    var status: String
    var partitionKey: Key?
    var sortKey: Key?
    var indexes: [Index]
    /// DynamoDB's approximate count, updated about every six hours.
    var itemCount: Int?
    var sizeBytes: Int?
    /// "PAY_PER_REQUEST" or "PROVISIONED"; empty when DynamoDB doesn't say (DynamoDB local, a table that was never
    /// switched).
    var billingMode: String
    var readCapacity: Int?
    var writeCapacity: Int?
    /// The stream's view type ("NEW_AND_OLD_IMAGES"…) when the table has a stream turned on.
    var streamViewType: String?
    var deletionProtection: Bool
    /// "STANDARD" or "STANDARD_INFREQUENT_ACCESS"; empty when DynamoDB doesn't say.
    var tableClass: String
    var created: Date?

    init(_ description: DynamoDBTableDescription) {
        func key(_ elements: [DynamoDBKeyElement], _ type: DynamoDBKeyElement.KeyType) -> Key? {
            guard let element = elements.first(where: { $0.keyType == type }) else { return nil }
            return Key(name: element.attributeName, type: description.type(ofAttribute: element.attributeName)?.rawValue ?? "")
        }
        func index(_ index: DynamoDBIndexDescription, isGlobal: Bool) -> Index {
            Index(name: index.indexName, isGlobal: isGlobal, partitionKey: key(index.keySchema, .hash), sortKey: key(index.keySchema, .range),
                  projection: index.projection?.projectionType.rawValue ?? "", projectedAttributes: index.projection?.nonKeyAttributes ?? [],
                  status: isGlobal ? index.indexStatus ?? "" : "", isBackfilling: isGlobal && index.isBackfilling, itemCount: index.itemCount,
                  sizeBytes: index.indexSizeBytes)
        }
        name = description.tableName
        arn = description.tableARN ?? ""
        status = description.tableStatus
        partitionKey = key(description.keySchema, .hash)
        sortKey = key(description.keySchema, .range)
        indexes = (description.globalSecondaryIndexes.map { index($0, isGlobal: true) } + description.localSecondaryIndexes.map { index($0, isGlobal: false) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        itemCount = description.itemCount
        sizeBytes = description.tableSizeBytes
        billingMode = description.billingMode ?? ""
        readCapacity = description.provisionedThroughput?.readCapacityUnits
        writeCapacity = description.provisionedThroughput?.writeCapacityUnits
        // The stream's and the table class's settings aren't among the description's parts: they're read from the
        // description as it came.
        let raw = (try? JSONSerialization.jsonObject(with: description.raw)) as? [String: Any] ?? [:]
        let stream = raw["StreamSpecification"] as? [String: Any]
        streamViewType = stream?["StreamEnabled"] as? Bool == true ? stream?["StreamViewType"] as? String : nil
        deletionProtection = description.deletionProtectionEnabled
        tableClass = (raw["TableClassSummary"] as? [String: Any])?["TableClass"] as? String ?? ""
        created = description.creationDateTime
    }

    /// The index named so.
    func index(_ name: String) -> Index? { indexes.first { $0.name == name } }

    /// Whether DynamoDB is doing something to the table now: anything but ACTIVE.
    var isBusy: Bool { !status.isEmpty && status != "ACTIVE" }

    // MARK: In words

    /// "String", "Number", "Binary".
    static func typeName(_ type: String) -> String {
        switch type {
        case "S": "String"
        case "N": "Number"
        case "B": "Binary"
        default: type
        }
    }

    /// A status in a few words: "Active", "Creating", "Archived", "Key not available".
    static func statusWords(_ status: String) -> String {
        switch status {
        case "": "—"
        case "ACTIVE": "Active"
        case "CREATING": "Creating"
        case "UPDATING": "Updating"
        case "DELETING": "Deleting"
        case "ARCHIVING": "Archiving"
        case "ARCHIVED": "Archived"
        case "INACCESSIBLE_ENCRYPTION_CREDENTIALS": "Key not available"
        default: status.capitalized
        }
    }

    /// "On-demand", "Provisioned (5 read, 5 write)"; "Provisioned" when DynamoDB doesn't say and the table has
    /// capacity.
    var billingWords: String {
        let capacity = [readCapacity.map { "\($0) read" }, writeCapacity.map { "\($0) write" }].compactMap { $0 }.joined(separator: ", ")
        switch billingMode {
        case "PAY_PER_REQUEST": return "On-demand"
        case "PROVISIONED": return capacity.isEmpty ? "Provisioned" : "Provisioned (" + capacity + ")"
        default: return capacity.isEmpty ? "—" : "Provisioned (" + capacity + ")"
        }
    }

    /// "≈ 1,234 items" (DynamoDB updates its count about every six hours).
    static func approximateCount(_ count: Int?) -> String {
        guard let count else { return "—" }
        return "≈ " + count.formatted() + (count == 1 ? " item" : " items")
    }

    /// "≈ 12.3 MB".
    static func approximateSize(_ bytes: Int?) -> String {
        guard let bytes else { return "—" }
        return "≈ " + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// "ALL", "KEYS_ONLY" or "INCLUDE (a, b)" in words.
    static func projectionWords(_ index: Index) -> String {
        switch index.projection {
        case "ALL": "All attributes"
        case "KEYS_ONLY": "Keys only"
        case "INCLUDE": "Keys and " + index.projectedAttributes.joined(separator: ", ")
        case "": "—"
        default: index.projection
        }
    }

    /// "NEW_AND_OLD_IMAGES" in words.
    static func streamWords(_ viewType: String?) -> String {
        switch viewType {
        case nil: "Off"
        case "KEYS_ONLY": "On, keys only"
        case "NEW_IMAGE": "On, new images"
        case "OLD_IMAGE": "On, old images"
        case "NEW_AND_OLD_IMAGES": "On, new and old images"
        case let other?: "On, " + other
        }
    }

    /// "Standard", "Standard-IA".
    var tableClassWords: String {
        switch tableClass {
        case "", "STANDARD": "Standard"
        case "STANDARD_INFREQUENT_ACCESS": "Standard-IA"
        default: tableClass
        }
    }

    /// The table's keys in a line: "customerId (String) + orderDate (String)".
    var keyWords: String {
        [partitionKey?.words, sortKey?.words].compactMap { $0 }.joined(separator: " + ")
    }
}

extension DynamoDBTableFacts.Index {
    /// The index's keys in a line: "status (String) + orderDate (String)".
    var keyWords: String {
        [partitionKey?.words, sortKey?.words].compactMap { $0 }.joined(separator: " + ")
    }
}

extension DynamoDBOpenConnection {
    /// What the explorer shows of a table described so far; nil until it's described.
    func facts(of table: String) -> DynamoDBTableFacts? {
        descriptions[table].map(DynamoDBTableFacts.init)
    }
}
