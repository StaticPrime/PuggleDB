#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for items, as DynamoDB does: Query and Scan (key conditions, filters, projections,
/// indexes, `Limit` with LastEvaluatedKey, `Select` COUNT, parallel segments, consistent reads refused on a global
/// index), GetItem, PutItem, UpdateItem and DeleteItem (conditions, return values), BatchGetItem, BatchWriteItem, and
/// TransactGetItems and TransactWriteItems (canceled with a reason for each action). Expressions are read and run with
/// the Kit's own reader and evaluator, so what DynamoDB refuses is refused in its words. Every answer says what capacity
/// it used when asked.
///
/// A table whose TableStatus is CREATING answers its item operations with ResourceNotFoundException, and a global
/// index that's CREATING or backfilling refuses Query and Scan, as DynamoDB does.
///
/// `items.batchLeftovers` in `areaState` makes the next BatchWriteItem leave that many writes unprocessed (sent back,
/// as DynamoDB does under load).
nonisolated extension SampleDynamoDB {
    /// The answer to an item request, or nil for a request that isn't one.
    static func itemsAnswer(service: DynamoDBService, target: String, body: Data, state: inout SampleDynamoDBState) -> Data? {
        guard service == .dynamoDB else { return nil }
        let request = json(body)
        switch operation(target) {
        case "Query": return SampleDynamoDBItems.read(request, isQuery: true, state: state)
        case "Scan": return SampleDynamoDBItems.read(request, isQuery: false, state: state)
        case "GetItem": return SampleDynamoDBItems.getItem(request, state: state)
        case "PutItem", "UpdateItem", "DeleteItem": return SampleDynamoDBItems.write(operation(target), request, state: &state)
        case "BatchGetItem": return SampleDynamoDBItems.batchGet(request, state: state)
        case "BatchWriteItem": return SampleDynamoDBItems.batchWrite(request, state: &state)
        case "TransactGetItems": return SampleDynamoDBItems.transactGet(request, state: state)
        case "TransactWriteItems": return SampleDynamoDBItems.transactWrite(request, state: &state)
        default: return nil
        }
    }
}

/// The item answers' workings.
nonisolated enum SampleDynamoDBItems {
    typealias Reply = Data

    /// A reply refusing a request, as a `Result`'s failure.
    struct Refusal: Error {
        var reply: Reply

        init(_ reply: Reply) {
            self.reply = reply
        }
    }

    // MARK: Items and tables

    /// A table with its items as Kit values.
    struct Table {
        var name: String
        var description: DynamoDBTableDescription
        var items: [DynamoDBItem]

        var keyNames: [String] { description.keyAttributeNames }

        func key(of item: DynamoDBItem) -> DynamoDBItem { item.only(keyNames) }

        func index(of key: DynamoDBItem) -> Int? { items.firstIndex { self.key(of: $0) == key } }
    }

    static func table(_ name: String?, in state: SampleDynamoDBState) -> Table? {
        guard let name, let stored = state.tables[name],
              let data = try? JSONSerialization.data(withJSONObject: stored.describe()),
              let description = try? DynamoDBTableDescription(rawJSON: data) else { return nil }
        // A table that's still being created answers its item operations as one that isn't there, as DynamoDB does.
        guard description.tableStatus != "CREATING" else { return nil }
        return Table(name: name, description: description, items: stored.items.compactMap(item))
    }

    static func save(_ table: Table, in state: inout SampleDynamoDBState) {
        state.tables[table.name]?.items = table.items.map(object)
    }

    /// An item from its DynamoDB JSON object.
    static func item(_ json: Any?) -> DynamoDBItem? {
        guard let json, JSONSerialization.isValidJSONObject(json), let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? DynamoDBJSON.item(from: data)
    }

    /// An item's DynamoDB JSON object.
    static func object(_ item: DynamoDBItem) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(DynamoDBJSON.text(item).utf8))) as? [String: Any] ?? [:]
    }

    static func notFound(_ name: String?) -> Reply {
        SampleDynamoDB.error("ResourceNotFoundException", "Requested resource not found")
    }

    /// The request's expressions read as DynamoDB reads them, or its refusal.
    static func expressions(_ request: [String: Any], keys: DynamoDBExpressionKeys?) -> Result<DynamoDBExpressions, Refusal> {
        var values: [String: DynamoDBValue] = [:]
        if let raw = request["ExpressionAttributeValues"] {
            guard let map = item(raw) else { return .failure(Refusal(SampleDynamoDB.validation("ExpressionAttributeValues contains invalid value"))) }
            for attribute in map.attributes { values[attribute.name] = attribute.value }
        }
        let texts = DynamoDBExpressionTexts(
            keyCondition: request["KeyConditionExpression"] as? String, filter: request["FilterExpression"] as? String,
            condition: request["ConditionExpression"] as? String, update: request["UpdateExpression"] as? String,
            projection: request["ProjectionExpression"] as? String, names: request["ExpressionAttributeNames"] as? [String: String] ?? [:],
            values: values
        )
        do {
            return .success(try DynamoDBExpressions.parse(texts, keys: keys))
        } catch {
            return .failure(Refusal(SampleDynamoDB.validation(error.description)))
        }
    }

    /// The key a request names, checked against the table's key schema as DynamoDB checks it.
    static func key(_ raw: Any?, of table: Table) -> Result<DynamoDBItem, Refusal> {
        guard let key = item(raw) else { return .failure(Refusal(SampleDynamoDB.validation("One or more parameter values were invalid: Missing the key"))) }
        guard Set(key.names) == Set(table.keyNames) else {
            return .failure(Refusal(SampleDynamoDB.validation("The provided key element does not match the schema")))
        }
        for name in table.keyNames {
            if let expected = table.description.type(ofAttribute: name), key[name]?.type != expected {
                return .failure(Refusal(SampleDynamoDB.validation("The provided key element does not match the schema")))
            }
        }
        return .success(key)
    }

    /// An item to put, checked as DynamoDB checks one.
    static func check(_ item: DynamoDBItem, in table: Table) -> Reply? {
        for name in table.keyNames {
            guard let value = item[name] else {
                return SampleDynamoDB.validation("One or more parameter values were invalid: Missing the key \(name) in the item")
            }
            if let expected = table.description.type(ofAttribute: name), value.type != expected {
                return SampleDynamoDB.validation("One or more parameter values were invalid: Type mismatch for key \(name) expected: "
                    + "\(expected.rawValue) actual: \(value.type.rawValue)")
            }
            if value == .string("") || value == .binary(Data()) {
                return SampleDynamoDB.validation("One or more parameter values are not valid. The AttributeValue for a key attribute cannot contain an "
                    + "empty \(value.type == .string ? "string" : "binary") value. Key: \(name)")
            }
        }
        for index in table.description.globalSecondaryIndexes + table.description.localSecondaryIndexes {
            for element in index.keySchema {
                guard let value = item[element.attributeName], let expected = table.description.type(ofAttribute: element.attributeName) else { continue }
                if value.type != expected {
                    return SampleDynamoDB.validation("One or more parameter values were invalid: Type mismatch for Index Key "
                        + "\(element.attributeName) Expected: \(expected.rawValue) Actual: \(value.type.rawValue) IndexName: \(index.indexName)")
                }
                if value == .string("") || value == .binary(Data()) {
                    return SampleDynamoDB.validation("One or more parameter values are not valid. A value specified for a secondary index key is not "
                        + "supported. The AttributeValue for a key attribute cannot contain an empty string value. IndexName: \(index.indexName), "
                        + "IndexKey: \(element.attributeName)")
                }
            }
        }
        if let problem = emptySet(in: .map(item)) { return SampleDynamoDB.validation(problem) }
        if item.storedSize > DynamoDBItem.maxStoredSize { return SampleDynamoDB.validation("Item size has exceeded the maximum allowed size") }
        return nil
    }

    private static func emptySet(in value: DynamoDBValue) -> String? {
        switch value {
        case .stringSet(let set) where set.isEmpty: return "One or more parameter values were invalid: An string set  may not be empty"
        case .numberSet(let set) where set.isEmpty: return "One or more parameter values were invalid: An number set  may not be empty"
        case .binarySet(let set) where set.isEmpty: return "One or more parameter values were invalid: Binary sets should not be empty"
        case .map(let map): return map.attributes.lazy.compactMap { emptySet(in: $0.value) }.first
        case .list(let list): return list.lazy.compactMap { emptySet(in: $0) }.first
        default: return nil
        }
    }

    // MARK: Capacity

    /// ConsumedCapacity as DynamoDB reports it, when the request asked: `TOTAL` or `INDEXES`.
    static func capacity(_ request: [String: Any], table: String, units: Double, index: String? = nil, isGlobal: Bool = false) -> [String: Any]? {
        guard let mode = request["ReturnConsumedCapacity"] as? String, mode != "NONE" else { return nil }
        var capacity: [String: Any] = ["TableName": table, "CapacityUnits": units]
        if mode == "INDEXES" {
            if let index {
                capacity[isGlobal ? "GlobalSecondaryIndexes" : "LocalSecondaryIndexes"] = [index: ["CapacityUnits": units]]
                capacity["Table"] = ["CapacityUnits": 0.0]
            } else {
                capacity["Table"] = ["CapacityUnits": units]
            }
        }
        return capacity
    }

    /// Read units for `bytes` read: 4 KB per unit, half for an eventually consistent read.
    static func readUnits(_ bytes: Int, consistent: Bool) -> Double {
        let units = Double(max(1, (bytes + 4095) / 4096))
        return consistent ? units : units / 2
    }

    /// Write units for an item: 1 KB per unit.
    static func writeUnits(_ item: DynamoDBItem?) -> Double {
        Double(max(1, ((item?.storedSize ?? 0) + 1023) / 1024))
    }

    // MARK: Query and Scan

    static func read(_ request: [String: Any], isQuery: Bool, state: SampleDynamoDBState) -> Reply {
        guard let table = table(request["TableName"] as? String, in: state) else { return notFound(request["TableName"] as? String) }
        let indexName = request["IndexName"] as? String
        guard let target = DynamoDBReadTarget(table: table.description, indexName: indexName) else {
            return SampleDynamoDB.validation("The table does not have the specified index: \(indexName ?? "")")
        }
        if let indexName, let index = table.description.globalSecondaryIndexes.first(where: { $0.indexName == indexName }),
           index.indexStatus == "CREATING" || index.isBackfilling {
            return SampleDynamoDB.validation("Cannot read from backfilling global secondary index: \(indexName)")
        }
        let consistent = request["ConsistentRead"] as? Bool ?? false
        if consistent, target.isGlobalIndex {
            return SampleDynamoDB.validation("Consistent reads are not supported on global secondary indexes")
        }
        if isQuery, request["KeyConditionExpression"] == nil {
            return SampleDynamoDB.validation("Either the KeyConditions or KeyConditionExpression parameter must be specified in the request.")
        }
        let expressions: DynamoDBExpressions
        switch self.expressions(request, keys: isQuery ? target.keys : nil) {
        case .success(let parsed): expressions = parsed
        case .failure(let refusal): return refusal.reply
        }
        if let limit = request["Limit"] as? Int, limit < 1 {
            return SampleDynamoDB.validation("1 validation error detected: Value '\(limit)' at 'limit' failed to satisfy constraint: Member must have "
                + "value greater than or equal to 1")
        }
        // The items the read walks, in the order it walks them.
        let indexKeys = target.keys.partition.map(\.name) + target.keys.sort.map(\.name)
        var candidates = table.items.filter { item in indexKeys.allSatisfy { item[$0] != nil } }
        if let keyCondition = expressions.keyCondition {
            candidates = candidates.filter { DynamoDBExpressionEvaluator.matches(keyCondition, item: $0) }
        }
        let orderNames = indexKeys + table.keyNames.filter { !indexKeys.contains($0) }
        candidates.sort { order($0, $1, names: orderNames) == .orderedAscending }
        if isQuery, request["ScanIndexForward"] as? Bool == false { candidates.reverse() }
        if let segment = request["Segment"] as? Int, let total = request["TotalSegments"] as? Int, total > 0 {
            guard (0..<total).contains(segment) else {
                return SampleDynamoDB.validation("The Segment parameter is zero-based and must be less than parameter TotalSegments: Segment: "
                    + "\(segment) is not less than TotalSegments: \(total)")
            }
            let partition = target.keys.partition.first?.name ?? ""
            candidates = candidates.filter { item in
                Int(DynamoDBValueText.cell(item[partition] ?? .null).utf8.reduce(0) { $0 &+ Int($1) }) % total == segment
            }
        }
        if let start = item(request["ExclusiveStartKey"]) {
            let descending = isQuery && request["ScanIndexForward"] as? Bool == false
            candidates = candidates.filter { candidate in
                let comparison = order(candidate, start, names: orderNames)
                return descending ? comparison == .orderedAscending : comparison == .orderedDescending
            }
        }
        let limit = request["Limit"] as? Int ?? Int.max
        let scanned = Array(candidates.prefix(limit))
        let kept = expressions.filter.map { filter in scanned.filter { DynamoDBExpressionEvaluator.matches(filter, item: $0) } } ?? scanned
        let bytes = scanned.reduce(0) { $0 + $1.storedSize }
        var reply: [String: Any] = ["Count": kept.count, "ScannedCount": scanned.count]
        if request["Select"] as? String != "COUNT" {
            let projected: [DynamoDBItem] = kept.map { item in
                if let projection = expressions.projection { return DynamoDBExpressionEvaluator.project(item, projection) }
                if let index = indexName.flatMap(table.description.index(named:)), let projection = index.projection {
                    switch projection.projectionType {
                    case .keysOnly: return item.only(orderNames)
                    case .include: return item.only(orderNames + projection.nonKeyAttributes)
                    case .all: return item
                    }
                }
                return item
            }
            reply["Items"] = projected.map(object)
        }
        if scanned.count == limit, let last = scanned.last {
            reply["LastEvaluatedKey"] = object(last.only(orderNames))
        }
        if let capacity = capacity(request, table: table.name, units: readUnits(bytes, consistent: consistent), index: target.indexName,
                                   isGlobal: target.isGlobalIndex) {
            reply["ConsumedCapacity"] = capacity
        }
        return SampleDynamoDB.reply(reply)
    }

    /// How two items order by the named attributes, in turn.
    static func order(_ left: DynamoDBItem, _ right: DynamoDBItem, names: [String]) -> ComparisonResult {
        for name in names {
            let order = DynamoDBValueText.viewOrder(left[name], right[name])
            if order != .orderedSame { return order }
        }
        return .orderedSame
    }

    // MARK: Single items

    static func getItem(_ request: [String: Any], state: SampleDynamoDBState) -> Reply {
        guard let table = table(request["TableName"] as? String, in: state) else { return notFound(request["TableName"] as? String) }
        let key: DynamoDBItem
        switch self.key(request["Key"], of: table) {
        case .success(let found): key = found
        case .failure(let refusal): return refusal.reply
        }
        let expressions: DynamoDBExpressions
        switch self.expressions(request, keys: nil) {
        case .success(let parsed): expressions = parsed
        case .failure(let refusal): return refusal.reply
        }
        var reply: [String: Any] = [:]
        if let index = table.index(of: key) {
            let found = table.items[index]
            reply["Item"] = object(expressions.projection.map { DynamoDBExpressionEvaluator.project(found, $0) } ?? found)
        }
        let consistent = request["ConsistentRead"] as? Bool ?? false
        if let capacity = capacity(request, table: table.name, units: readUnits(0, consistent: consistent)) { reply["ConsumedCapacity"] = capacity }
        return SampleDynamoDB.reply(reply)
    }

    /// What a PutItem, UpdateItem or DeleteItem would make of a table, or its refusal.
    struct WriteOutcome {
        var table: Table
        var old: DynamoDBItem?
        var new: DynamoDBItem?
    }

    /// One write against a table, checked: its key or item, its expressions, its condition. `operation` is "Put",
    /// "Update", "Delete" or "ConditionCheck".
    static func apply(_ operation: String, _ request: [String: Any], to table: Table) -> Result<WriteOutcome, Refusal> {
        var table = table
        let keys = DynamoDBReadTarget(table: table.description)?.keys
        let expressions: DynamoDBExpressions
        switch self.expressions(request, keys: operation == "Update" ? keys : nil) {
        case .success(let parsed): expressions = parsed
        case .failure(let reply): return .failure(reply)
        }
        let key: DynamoDBItem
        var put: DynamoDBItem?
        if operation == "Put" {
            guard let item = item(request["Item"]) else { return .failure(Refusal(SampleDynamoDB.validation("Item is required"))) }
            if let problem = check(item, in: table) { return .failure(Refusal(problem)) }
            key = table.key(of: item)
            put = item
        } else {
            switch self.key(request["Key"], of: table) {
            case .success(let found): key = found
            case .failure(let reply): return .failure(reply)
            }
        }
        let position = table.index(of: key)
        let old = position.map { table.items[$0] }
        if let condition = expressions.condition, !DynamoDBExpressionEvaluator.matches(condition, item: old ?? DynamoDBItem()) {
            var failure: [String: Any] = ["__type": "com.amazonaws.dynamodb.v20120810#ConditionalCheckFailedException",
                                          "message": "The conditional request failed"]
            if request["ReturnValuesOnConditionCheckFailure"] as? String == "ALL_OLD", let old { failure["Item"] = object(old) }
            return .failure(Refusal(SampleDynamoDB.reply(failure)))
        }
        var new: DynamoDBItem?
        switch operation {
        case "Put":
            new = put
        case "Update":
            guard let update = expressions.update else { return .failure(Refusal(SampleDynamoDB.validation("Update expression is required"))) }
            do {
                new = try DynamoDBExpressionEvaluator.apply(update, to: old ?? key)
            } catch {
                return .failure(Refusal(SampleDynamoDB.validation("Invalid UpdateExpression: " + error.message)))
            }
            if let new, let problem = check(new, in: table) { return .failure(Refusal(problem)) }
        case "Delete":
            new = nil
        default:
            return .success(WriteOutcome(table: table, old: old, new: old))
        }
        if let position {
            if let new { table.items[position] = new } else { table.items.remove(at: position) }
        } else if let new {
            table.items.append(new)
        }
        return .success(WriteOutcome(table: table, old: old, new: new))
    }

    static func write(_ operation: String, _ request: [String: Any], state: inout SampleDynamoDBState) -> Reply {
        guard let table = table(request["TableName"] as? String, in: state) else { return notFound(request["TableName"] as? String) }
        let name = operation.replacingOccurrences(of: "Item", with: "")
        switch apply(name, request, to: table) {
        case .failure(let refusal):
            return refusal.reply
        case .success(let outcome):
            save(outcome.table, in: &state)
            var reply: [String: Any] = [:]
            switch request["ReturnValues"] as? String {
            case "ALL_OLD": if let old = outcome.old { reply["Attributes"] = object(old) }
            case "ALL_NEW", "UPDATED_NEW": if let new = outcome.new { reply["Attributes"] = object(new) }
            default: break
            }
            if let capacity = capacity(request, table: table.name, units: writeUnits(outcome.new ?? outcome.old)) { reply["ConsumedCapacity"] = capacity }
            return SampleDynamoDB.reply(reply)
        }
    }

    // MARK: Batches

    static func batchGet(_ request: [String: Any], state: SampleDynamoDBState) -> Reply {
        let requestItems = request["RequestItems"] as? [String: Any] ?? [:]
        var responses: [String: Any] = [:]
        var capacities: [[String: Any]] = []
        for (name, raw) in requestItems {
            guard let table = table(name, in: state) else { return notFound(name) }
            let entry = raw as? [String: Any] ?? [:]
            var found: [[String: Any]] = []
            for rawKey in entry["Keys"] as? [Any] ?? [] {
                guard case .success(let key) = self.key(rawKey, of: table) else { continue }
                if let index = table.index(of: key) { found.append(object(table.items[index])) }
            }
            responses[name] = found
            if let capacity = capacity(request, table: name, units: Double(max(1, found.count)) / 2) { capacities.append(capacity) }
        }
        var reply: [String: Any] = ["Responses": responses, "UnprocessedKeys": [String: Any]()]
        if !capacities.isEmpty { reply["ConsumedCapacity"] = capacities }
        return SampleDynamoDB.reply(reply)
    }

    static func batchWrite(_ request: [String: Any], state: inout SampleDynamoDBState) -> Reply {
        let requestItems = request["RequestItems"] as? [String: Any] ?? [:]
        let total = requestItems.values.reduce(0) { $0 + (($1 as? [Any])?.count ?? 0) }
        guard total <= 25 else {
            return SampleDynamoDB.validation("1 validation error detected: Value at 'requestItems' failed to satisfy constraint: Map value must "
                + "satisfy constraint: [Member must have length less than or equal to 25, Member must have length greater than or equal to 1]")
        }
        var leftovers = Int(state.areaState["items.batchLeftovers"] ?? "") ?? 0
        state.areaState["items.batchLeftovers"] = nil
        var unprocessed: [String: [Any]] = [:]
        var tables: [String: Table] = [:]
        var capacities: [[String: Any]] = []
        for (name, raw) in requestItems {
            guard var table = table(name, in: state) else { return notFound(name) }
            var seen: Set<DynamoDBItem> = []
            var units = 0.0
            for write in raw as? [Any] ?? [] {
                let entry = write as? [String: Any] ?? [:]
                if leftovers > 0 {
                    leftovers -= 1
                    unprocessed[name, default: []].append(write)
                    continue
                }
                if let put = entry["PutRequest"] as? [String: Any] {
                    guard let item = item(put["Item"]) else { return SampleDynamoDB.validation("Item is required") }
                    if let problem = check(item, in: table) { return problem }
                    let key = table.key(of: item)
                    guard seen.insert(key).inserted else {
                        return SampleDynamoDB.validation("Provided list of item keys contains duplicates")
                    }
                    if let index = table.index(of: key) { table.items[index] = item } else { table.items.append(item) }
                    units += writeUnits(item)
                } else if let delete = entry["DeleteRequest"] as? [String: Any] {
                    guard case .success(let key) = self.key(delete["Key"], of: table) else {
                        return SampleDynamoDB.validation("The provided key element does not match the schema")
                    }
                    guard seen.insert(key).inserted else {
                        return SampleDynamoDB.validation("Provided list of item keys contains duplicates")
                    }
                    if let index = table.index(of: key) { table.items.remove(at: index) }
                    units += 1
                }
            }
            tables[name] = table
            if let capacity = capacity(request, table: name, units: units) { capacities.append(capacity) }
        }
        for table in tables.values { save(table, in: &state) }
        var reply: [String: Any] = ["UnprocessedItems": unprocessed]
        if !capacities.isEmpty { reply["ConsumedCapacity"] = capacities }
        return SampleDynamoDB.reply(reply)
    }

    // MARK: Transactions

    static func transactGet(_ request: [String: Any], state: SampleDynamoDBState) -> Reply {
        var responses: [[String: Any]] = []
        for raw in request["TransactItems"] as? [Any] ?? [] {
            let get = ((raw as? [String: Any])?["Get"] as? [String: Any]) ?? [:]
            guard let table = table(get["TableName"] as? String, in: state) else { return notFound(get["TableName"] as? String) }
            guard case .success(let key) = self.key(get["Key"], of: table) else {
                return SampleDynamoDB.validation("The provided key element does not match the schema")
            }
            responses.append(table.index(of: key).map { ["Item": object(table.items[$0])] } ?? [:])
        }
        return SampleDynamoDB.reply(["Responses": responses])
    }

    static func transactWrite(_ request: [String: Any], state: inout SampleDynamoDBState) -> Reply {
        let actions = request["TransactItems"] as? [Any] ?? []
        guard (1...100).contains(actions.count) else {
            return SampleDynamoDB.validation("1 validation error detected: Value at 'transactItems' failed to satisfy constraint: Member must have "
                + "length less than or equal to 100")
        }
        var tables: [String: Table] = [:]
        var reasons: [[String: Any]] = []
        var failed = false
        var touched: Set<String> = []
        var units: [String: Double] = [:]
        for raw in actions {
            guard let entry = raw as? [String: Any], let (kind, body) = entry.first.map({ ($0.key, $0.value as? [String: Any] ?? [:]) }) else {
                return SampleDynamoDB.validation("TransactItems can only contain one of Check, Put, Update or Delete")
            }
            let name = body["TableName"] as? String ?? ""
            guard let table = tables[name] ?? table(name, in: state) else { return notFound(name) }
            let itemKey = kind == "Put" ? item(body["Item"]).map(table.key(of:)) : item(body["Key"])
            let identity = name + "|" + (itemKey.map { DynamoDBJSON.text($0) } ?? "")
            guard touched.insert(identity).inserted else {
                return SampleDynamoDB.validation("Transaction request cannot include multiple operations on one item")
            }
            let operation = kind == "ConditionCheck" ? "ConditionCheck" : kind
            switch apply(operation, body, to: table) {
            case .success(let outcome):
                tables[name] = outcome.table
                reasons.append(["Code": "None"])
                units[name, default: 0] += 2 * writeUnits(outcome.new ?? outcome.old)
            case .failure(let refusal):
                let error = SampleDynamoDB.json(refusal.reply)
                let code = (error["__type"] as? String)?.split(separator: "#").last.map(String.init) ?? "ValidationError"
                guard code == "ConditionalCheckFailedException" else {
                    // A malformed action refuses the whole request, as DynamoDB does.
                    return refusal.reply
                }
                var reason: [String: Any] = ["Code": "ConditionalCheckFailed", "Message": "The conditional request failed"]
                if let old = error["Item"] { reason["Item"] = old }
                reasons.append(reason)
                failed = true
            }
        }
        if failed {
            let codes = reasons.map { $0["Code"] as? String ?? "None" }.joined(separator: ", ")
            return SampleDynamoDB.reply([
                "__type": "com.amazonaws.dynamodb.v20120810#TransactionCanceledException",
                "Message": "Transaction cancelled, please refer cancellation reasons for specific reasons [\(codes)]",
                "CancellationReasons": reasons,
            ])
        }
        for table in tables.values { save(table, in: &state) }
        var reply: [String: Any] = [:]
        if let mode = request["ReturnConsumedCapacity"] as? String, mode != "NONE" {
            reply["ConsumedCapacity"] = units.keys.sorted().map { ["TableName": $0, "CapacityUnits": units[$0] ?? 0] }
        }
        return SampleDynamoDB.reply(reply)
    }
}
#endif
