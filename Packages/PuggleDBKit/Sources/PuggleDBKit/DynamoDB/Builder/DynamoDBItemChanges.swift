import Foundation

/// One pending change in a table tab: an item added, an item edited, or an item deleted.
public struct DynamoDBItemChange: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case add, edit, delete
    }

    public var id: UUID
    public var kind: Kind
    /// The item as it was read; nil for an added item.
    public var original: DynamoDBItem?
    /// The item as it will be; nil for a deleted one.
    public var edited: DynamoDBItem?
    /// Whether `original` is the whole item, not one cut by a projection or an index's projected attributes. Batch writes
    /// and key changes put whole items, so they need it.
    public var originalIsWhole: Bool

    public init(id: UUID = UUID(), kind: Kind, original: DynamoDBItem?, edited: DynamoDBItem?, originalIsWhole: Bool = true) {
        self.id = id
        self.kind = kind
        self.original = original
        self.edited = edited
        self.originalIsWhole = originalIsWhole
    }
}

/// How pending changes are sent.
public enum DynamoDBSubmitMode: String, Hashable, Sendable, CaseIterable {
    /// One TransactWriteItems: every change or none, each guarded by a condition.
    case transaction
    /// BatchWriteItem requests of up to 25 whole-item puts and deletes: no conditions, each write on its own.
    case batch

    public var title: String {
        switch self {
        case .transaction: "Transaction"
        case .batch: "Batch"
        }
    }
}

/// A table tab's pending changes: what was added, edited and deleted, checked against the table before sending, and
/// planned as the requests that send them, a transaction or batches.
public struct DynamoDBItemChanges: Hashable, Sendable {
    /// The table's key attributes, partition key first.
    public var keyNames: [String]
    public private(set) var changes: [DynamoDBItemChange] = []

    public init(keyNames: [String]) {
        self.keyNames = keyNames
    }

    public var isEmpty: Bool { changes.isEmpty }
    public var count: Int { changes.count }

    /// The key attributes of an item.
    public func key(of item: DynamoDBItem) -> DynamoDBItem {
        item.only(keyNames)
    }

    /// The change with this ID.
    public func change(_ id: UUID) -> DynamoDBItemChange? {
        changes.first { $0.id == id }
    }

    /// The edit or delete of the item read with this key.
    public func change(forOriginalKey key: DynamoDBItem) -> DynamoDBItemChange? {
        changes.first { change in change.original.map { self.key(of: $0) == key } ?? false }
    }

    // MARK: Recording

    /// Adds a new item, and returns its change's ID.
    @discardableResult
    public mutating func add(_ item: DynamoDBItem) -> UUID {
        let change = DynamoDBItemChange(kind: .add, original: nil, edited: item)
        changes.append(change)
        return change.id
    }

    /// Records an edit of an item as it was read. An item edited before keeps its first original; an edit back to the
    /// original drops the change.
    public mutating func edit(original: DynamoDBItem, to edited: DynamoDBItem, originalIsWhole: Bool = true) {
        let key = key(of: original)
        if let index = changes.firstIndex(where: { $0.original.map { self.key(of: $0) == key } ?? false }) {
            if changes[index].original == edited {
                changes.remove(at: index)
            } else {
                changes[index].kind = .edit
                changes[index].edited = edited
            }
            return
        }
        guard original != edited else { return }
        changes.append(DynamoDBItemChange(kind: .edit, original: original, edited: edited, originalIsWhole: originalIsWhole))
    }

    /// Changes an added item before it's sent.
    public mutating func editAdded(_ id: UUID, to edited: DynamoDBItem) {
        guard let index = changes.firstIndex(where: { $0.id == id }), changes[index].kind == .add else { return }
        changes[index].edited = edited
    }

    /// Records deleting an item as it was read; deleting an added item just drops it.
    public mutating func delete(original: DynamoDBItem, originalIsWhole: Bool = true) {
        let key = key(of: original)
        if let index = changes.firstIndex(where: { $0.original.map { self.key(of: $0) == key } ?? false }) {
            changes[index].kind = .delete
            changes[index].edited = nil
            return
        }
        changes.append(DynamoDBItemChange(kind: .delete, original: original, edited: nil, originalIsWhole: originalIsWhole))
    }

    /// Drops one change: an added item goes, an edited or deleted one is as it was read.
    public mutating func revert(_ id: UUID) {
        changes.removeAll { $0.id == id }
    }

    /// Drops the changes with these IDs, after they've been sent.
    public mutating func remove(_ ids: Set<UUID>) {
        changes.removeAll { ids.contains($0.id) }
    }

    /// Drops every change.
    public mutating func removeAll() {
        changes.removeAll()
    }

    // MARK: Checking

    /// What's wrong with each change, by change ID: what DynamoDB would refuse, said plainly. Empty when every change
    /// can be sent.
    public func problems(table: DynamoDBTableDescription, mode: DynamoDBSubmitMode) -> [UUID: String] {
        var problems: [UUID: String] = [:]
        var keysSeen: [DynamoDBItem: UUID] = [:]
        for change in changes {
            if let edited = change.edited, let problem = Self.problem(with: edited, table: table) {
                problems[change.id] = problem
                continue
            }
            if change.kind == .edit, let original = change.original, let edited = change.edited, key(of: original) != key(of: edited),
               !change.originalIsWhole {
                problems[change.id] = "Changing a key puts the whole item under the new key, and this item was read in part (by a projection "
                    + "or an index). Open it from the table without a projection to change its key."
                continue
            }
            if mode == .batch, change.kind == .edit, !change.originalIsWhole {
                problems[change.id] = "A batch puts whole items, and this item was read in part (by a projection or an index). Submit it as "
                    + "a transaction instead."
                continue
            }
            for item in [change.original, change.edited].compactMap(\.self) {
                let itemKey = key(of: item)
                if let other = keysSeen[itemKey], other != change.id {
                    problems[change.id] = "Another change writes the item with this key. DynamoDB takes one write per item in a request."
                }
                keysSeen[itemKey] = change.id
            }
        }
        return problems
    }

    /// What's wrong with an item DynamoDB would refuse to write to the table, or nil.
    public static func problem(with item: DynamoDBItem, table: DynamoDBTableDescription) -> String? {
        // The table's key attributes: there, of their types, not empty, not too long.
        for element in table.keySchema {
            let name = element.attributeName
            let type = table.type(ofAttribute: name) ?? .string
            guard let value = item[name] else {
                return "The item needs its \(element.keyType == .hash ? "partition" : "sort") key, \(name)."
            }
            guard value.type == type else {
                return "The key \(name) is \(type.displayName.lowercased()) (\(type.rawValue)), not \(value.type.displayName.lowercased()) "
                    + "(\(value.type.rawValue))."
            }
            if let problem = keyValueProblem(value, name: name, limit: element.keyType == .hash ? 2048 : 1024) { return problem }
        }
        // An index's key attributes, when the item has them: of their types, not empty.
        for index in table.globalSecondaryIndexes + table.localSecondaryIndexes {
            for element in index.keySchema {
                let name = element.attributeName
                guard let value = item[name], let type = table.type(ofAttribute: name) else { continue }
                guard value.type == type else {
                    return "\(name) is a key of the index \(index.indexName), so it must be \(type.displayName.lowercased()) "
                        + "(\(type.rawValue)), not \(value.type.displayName.lowercased()) (\(value.type.rawValue))."
                }
                if let problem = keyValueProblem(value, name: name, limit: element.keyType == .hash ? 2048 : 1024) {
                    return problem + " It’s a key of the index \(index.indexName)."
                }
            }
        }
        if let problem = valueProblem(.map(item), path: "") { return problem }
        if item.storedSize > DynamoDBItem.maxStoredSize {
            return "The item is \(ByteCountFormatter.string(fromByteCount: Int64(item.storedSize), countStyle: .binary)), and DynamoDB keeps "
                + "items up to 400 KB."
        }
        return nil
    }

    private static func keyValueProblem(_ value: DynamoDBValue, name: String, limit: Int) -> String? {
        let size: Int
        switch value {
        case .string(let string): size = string.utf8.count
        case .binary(let data): size = data.count
        default: return nil
        }
        if size == 0 { return "The key \(name) is empty. Key attributes can’t be empty strings or empty binary values." }
        if size > limit { return "The key \(name) is \(size) bytes long; DynamoDB takes at most \(limit)." }
        return nil
    }

    /// Empty sets, repeated set elements, numbers DynamoDB can't keep, empty names and nesting past 32 levels.
    static func valueProblem(_ value: DynamoDBValue, path: String, depth: Int = 0) -> String? {
        let place = path.isEmpty ? "The item" : "“\(path)”"
        if depth > 32 { return "\(place) is nested more than 32 levels deep, which DynamoDB doesn’t take." }
        switch value {
        case .number(let number):
            if let problem = number.problem { return "\(place): \(problem)" }
        case .stringSet(let set):
            if set.isEmpty { return "\(place) is an empty set. DynamoDB doesn’t keep empty sets: remove the attribute instead." }
            if Set(set).count != set.count { return "\(place) has the same string twice. A set’s elements are all different." }
        case .numberSet(let set):
            if set.isEmpty { return "\(place) is an empty set. DynamoDB doesn’t keep empty sets: remove the attribute instead." }
            if Set(set).count != set.count { return "\(place) has the same number twice. A set’s elements are all different." }
            if let problem = set.lazy.compactMap(\.problem).first { return "\(place): \(problem)" }
        case .binarySet(let set):
            if set.isEmpty { return "\(place) is an empty set. DynamoDB doesn’t keep empty sets: remove the attribute instead." }
            if Set(set).count != set.count { return "\(place) has the same binary value twice. A set’s elements are all different." }
        case .map(let map):
            for attribute in map.attributes {
                if attribute.name.isEmpty { return "\(place) has an attribute with no name. Every attribute needs a name." }
                let childPath = path.isEmpty ? attribute.name : path + "." + attribute.name
                if let problem = valueProblem(attribute.value, path: childPath, depth: path.isEmpty ? depth : depth + 1) { return problem }
            }
        case .list(let list):
            for (index, element) in list.enumerated() {
                if let problem = valueProblem(element, path: path + "[\(index)]", depth: depth + 1) { return problem }
            }
        default:
            break
        }
        return nil
    }

    // MARK: Planning

    /// A planned write and the change it sends.
    public struct PlannedWrite: Hashable, Sendable {
        public var changeID: UUID
        public var write: DynamoDBTransactWrite
    }

    /// The transaction's actions, one or two per change in order (a key change deletes the old item and puts the new
    /// one), each guarded:
    /// - an added item is put only if no item has its key;
    /// - an edit updates only the attributes that changed (SET and REMOVE), only if the item is still there, and, with
    ///   `onlyIfUnchanged`, only if those attributes still hold what was read;
    /// - a deleted item is deleted only if it's still there (and, with `onlyIfUnchanged`, still as it was read).
    public func transactionPlan(tableName: String, onlyIfUnchanged: Bool) -> [PlannedWrite] {
        var writes: [PlannedWrite] = []
        let partitionKey = keyNames.first ?? ""
        let exists = DynamoDBCondition.attributeExists(DynamoDBAttributePath(partitionKey))
        let missing = DynamoDBCondition.attributeNotExists(DynamoDBAttributePath(partitionKey))
        for change in changes {
            switch change.kind {
            case .add:
                guard let item = change.edited else { continue }
                writes.append(PlannedWrite(changeID: change.id, write: Self.put(tableName, item, condition: missing)))
            case .delete:
                guard let original = change.original else { continue }
                let guarded = onlyIfUnchanged && change.originalIsWhole ? unchangedCondition(original, exists: exists) : exists
                writes.append(PlannedWrite(changeID: change.id, write: Self.delete(tableName, key(of: original), condition: guarded)))
            case .edit:
                guard let original = change.original, let edited = change.edited else { continue }
                if key(of: original) != key(of: edited) {
                    let guarded = onlyIfUnchanged ? unchangedCondition(original, exists: exists) : exists
                    writes.append(PlannedWrite(changeID: change.id, write: Self.delete(tableName, key(of: original), condition: guarded)))
                    writes.append(PlannedWrite(changeID: change.id, write: Self.put(tableName, edited, condition: missing)))
                } else {
                    writes.append(PlannedWrite(changeID: change.id, write: update(tableName, original: original, edited: edited,
                                                                                  exists: exists, onlyIfUnchanged: onlyIfUnchanged)))
                }
            }
        }
        return writes
    }

    /// The batch's writes, in order: whole items put, keys deleted, a key change as a delete and a put. No conditions.
    public func batchPlan() -> [(changeID: UUID, write: DynamoDBWriteRequest)] {
        var writes: [(changeID: UUID, write: DynamoDBWriteRequest)] = []
        for change in changes {
            switch change.kind {
            case .add:
                if let item = change.edited { writes.append((change.id, .put(item: item))) }
            case .delete:
                if let original = change.original { writes.append((change.id, .delete(key: key(of: original)))) }
            case .edit:
                guard let original = change.original, let edited = change.edited else { continue }
                if key(of: original) != key(of: edited) { writes.append((change.id, .delete(key: key(of: original)))) }
                writes.append((change.id, .put(item: edited)))
            }
        }
        return writes
    }

    /// The batch's writes in requests of at most 25, a change's writes kept in one request.
    public func batchRequests() -> [[(changeID: UUID, write: DynamoDBWriteRequest)]] {
        var requests: [[(changeID: UUID, write: DynamoDBWriteRequest)]] = []
        var current: [(changeID: UUID, write: DynamoDBWriteRequest)] = []
        let plan = batchPlan()
        var start = 0
        while start < plan.count {
            var end = start + 1
            while end < plan.count, plan[end].changeID == plan[start].changeID { end += 1 }
            if current.count + (end - start) > DynamoDBBatchWriteItemRequest.maxWrites {
                requests.append(current)
                current = []
            }
            current += plan[start..<end]
            start = end
        }
        if !current.isEmpty { requests.append(current) }
        return requests
    }

    /// `attribute_exists(pk)` and every attribute still as it was read.
    private func unchangedCondition(_ original: DynamoDBItem, exists: DynamoDBCondition) -> DynamoDBCondition {
        let parts = original.attributes.filter { !keyNames.contains($0.name) }.map { attribute -> DynamoDBCondition in
            .comparison(.path(DynamoDBAttributePath(attribute.name)), .equal, .value(attribute.value))
        }
        let condition = DynamoDBCondition.all([exists] + parts) ?? exists
        return Self.fits(DynamoDBExpressions(condition: condition)) ? condition : exists
    }

    /// The Update of an edit: SET what changed or was added, REMOVE what was taken out.
    private func update(_ tableName: String, original: DynamoDBItem, edited: DynamoDBItem, exists: DynamoDBCondition,
                        onlyIfUnchanged: Bool) -> DynamoDBTransactWrite {
        var actions: [DynamoDBUpdate.Action] = []
        var guards: [DynamoDBCondition] = [exists]
        for attribute in edited.attributes where !keyNames.contains(attribute.name) && original[attribute.name] != attribute.value {
            let path = DynamoDBAttributePath(attribute.name)
            actions.append(.set(path, .operand(.value(attribute.value))))
            if let old = original[attribute.name] {
                guards.append(.comparison(.path(path), .equal, .value(old)))
            } else {
                guards.append(.attributeNotExists(path))
            }
        }
        for attribute in original.attributes where !keyNames.contains(attribute.name) && edited[attribute.name] == nil {
            let path = DynamoDBAttributePath(attribute.name)
            actions.append(.remove(path))
            guards.append(.comparison(.path(path), .equal, .value(attribute.value)))
        }
        let update = DynamoDBUpdate(actions)
        var condition = onlyIfUnchanged ? (DynamoDBCondition.all(guards) ?? exists) : exists
        if !Self.fits(DynamoDBExpressions(condition: condition, update: update)) { condition = exists }
        guard Self.fits(DynamoDBExpressions(condition: condition, update: update)) else {
            // Too many changes for one update expression: the whole item is put instead, still only if it's there.
            return Self.put(tableName, edited, condition: exists)
        }
        let texts = DynamoDBReadableExpressions.texts(DynamoDBExpressions(condition: condition, update: update))
        return .update(tableName: tableName, key: key(of: original), updateExpression: texts.update ?? "", conditionExpression: texts.condition,
                       expressionAttributes: texts.attributes, returnsItemOnConditionFailure: true)
    }

    private static func put(_ tableName: String, _ item: DynamoDBItem, condition: DynamoDBCondition) -> DynamoDBTransactWrite {
        let texts = DynamoDBReadableExpressions.texts(DynamoDBExpressions(condition: condition))
        return .put(tableName: tableName, item: item, conditionExpression: texts.condition, expressionAttributes: texts.attributes,
                    returnsItemOnConditionFailure: true)
    }

    private static func delete(_ tableName: String, _ key: DynamoDBItem, condition: DynamoDBCondition) -> DynamoDBTransactWrite {
        let texts = DynamoDBReadableExpressions.texts(DynamoDBExpressions(condition: condition))
        return .delete(tableName: tableName, key: key, conditionExpression: texts.condition, expressionAttributes: texts.attributes,
                       returnsItemOnConditionFailure: true)
    }

    /// Whether the expressions are within DynamoDB's limits (4 KB each).
    private static func fits(_ expressions: DynamoDBExpressions) -> Bool {
        (try? expressions.validate()) != nil
    }

    // MARK: Showing

    /// Each change's failure, by change ID, from a canceled transaction: the reason of each of its actions that failed,
    /// in DynamoDB's words ("ConditionalCheckFailed: The conditional request failed").
    public static func failures(of plan: [PlannedWrite], reasons: [DynamoDBCancellationReason]) -> [UUID: String] {
        var failures: [UUID: String] = [:]
        for (offset, planned) in plan.enumerated() where offset < reasons.count {
            let reason = reasons[offset]
            guard !reason.isNone else { continue }
            let text = [reason.code, reason.message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            failures[planned.changeID] = failures[planned.changeID].map { $0 + "; " + text } ?? text
        }
        return failures
    }
}
