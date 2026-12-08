import Foundation

/// A test on a sort key in the builder: none (the whole partition), a comparison, a range, or a prefix.
public enum DynamoDBSortKeyTest: String, Hashable, Sendable, CaseIterable {
    case none, equal, less, lessOrEqual, greater, greaterOrEqual, between, beginsWith

    /// The menu's wording.
    public var title: String {
        switch self {
        case .none: "any"
        case .equal: "="
        case .less: "<"
        case .lessOrEqual: "≤"
        case .greater: ">"
        case .greaterOrEqual: "≥"
        case .between: "between"
        case .beginsWith: "begins with"
        }
    }

    var comparator: DynamoDBComparator? {
        switch self {
        case .equal: .equal
        case .less: .less
        case .lessOrEqual: .lessOrEqual
        case .greater: .greater
        case .greaterOrEqual: .greaterOrEqual
        default: nil
        }
    }

    static func comparison(_ comparator: DynamoDBComparator) -> DynamoDBSortKeyTest {
        switch comparator {
        case .equal, .notEqual: .equal
        case .less: .less
        case .lessOrEqual: .lessOrEqual
        case .greater: .greater
        case .greaterOrEqual: .greaterOrEqual
        }
    }
}

/// A sort key's test as typed: the test, its value, and a range's upper end.
public struct DynamoDBSortKeyDraft: Hashable, Sendable {
    public var test: DynamoDBSortKeyTest
    public var value: String
    public var upper: String

    public init(test: DynamoDBSortKeyTest = .none, value: String = "", upper: String = "") {
        self.test = test
        self.value = value
        self.upper = upper
    }
}

/// One attribute of the builder's projection.
public struct DynamoDBProjectionField: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The path as `DynamoDBPathText` writes it.
    public var path: String
    /// Off leaves the attribute out of the projection.
    public var isEnabled: Bool

    public init(id: UUID = UUID(), path: String, isEnabled: Bool = true) {
        self.id = id
        self.path = path
        self.isEnabled = isEnabled
    }
}

/// The key attributes of a table or one of its indexes, for building and checking a request against them.
public struct DynamoDBReadTarget: Hashable, Sendable {
    public var tableName: String
    /// The index read; nil for the table.
    public var indexName: String?
    /// Whether the index is a global secondary index, which doesn't take strongly consistent reads.
    public var isGlobalIndex: Bool
    /// The partition and sort key attributes, with their types.
    public var keys: DynamoDBExpressionKeys

    /// The table's keys, or the index's when `indexName` names one; nil when the table has no key schema or the index
    /// isn't there.
    public init?(table: DynamoDBTableDescription, indexName: String? = nil) {
        let index = indexName.flatMap { $0.isEmpty ? nil : table.index(named: $0) }
        if let indexName, !indexName.isEmpty, index == nil { return nil }
        let schema = index?.keySchema ?? table.keySchema
        let partition = schema.filter { $0.keyType == .hash }.map { DynamoDBExpressionKeys.Key($0.attributeName, table.type(ofAttribute: $0.attributeName)) }
        let sort = schema.filter { $0.keyType == .range }.map { DynamoDBExpressionKeys.Key($0.attributeName, table.type(ofAttribute: $0.attributeName)) }
        guard !partition.isEmpty else { return nil }
        tableName = table.tableName
        self.indexName = index?.indexName
        isGlobalIndex = index.map { found in table.globalSecondaryIndexes.contains { $0.indexName == found.indexName } } ?? false
        keys = DynamoDBExpressionKeys(partition: partition, sort: sort)
    }

    /// Whether `ConsistentRead` may be true: on the table and its local indexes.
    public var allowsConsistentRead: Bool { !isGlobalIndex }

    /// A key attribute's type (S, N or B); string when the table doesn't say.
    public func type(ofKey name: String) -> DynamoDBValueType {
        (keys.partition + keys.sort).first { $0.name == name }?.type ?? .string
    }
}

/// The table tab's request as the builder holds it: a Query or a Scan of the table or an index, the key condition's
/// values as typed, the filter's rows and groups, the projection's attributes, and how to read. It reads a request's
/// text (`reading(_:target:previous:)`) and writes one (`savedRequest(target:)`), so the text fields and the builder
/// stay in step both ways.
public struct DynamoDBRequestBuilder: Hashable, Sendable {
    public var operation: DynamoDBSavedRequest.Operation
    public var indexName: String?
    /// Each partition key attribute's value, as typed.
    public var partitionValues: [String: String]
    /// Each sort key attribute's test, as typed.
    public var sortKeys: [String: DynamoDBSortKeyDraft]
    public var filter: DynamoDBFilterGroup
    /// Off leaves the filter out.
    public var isFilterEnabled: Bool
    public var projection: [DynamoDBProjectionField]
    /// Off leaves the projection out.
    public var isProjectionEnabled: Bool
    public var consistentRead: Bool
    /// A Query's order: true ascending (DynamoDB's default), false descending.
    public var scanIndexForward: Bool
    /// The most items read per page; nil for DynamoDB's limit of 1 MB.
    public var limit: Int?

    public init(operation: DynamoDBSavedRequest.Operation = .scan, indexName: String? = nil, partitionValues: [String: String] = [:],
                sortKeys: [String: DynamoDBSortKeyDraft] = [:], filter: DynamoDBFilterGroup = DynamoDBFilterGroup(), isFilterEnabled: Bool = true,
                projection: [DynamoDBProjectionField] = [], isProjectionEnabled: Bool = true, consistentRead: Bool = false,
                scanIndexForward: Bool = true, limit: Int? = nil) {
        self.operation = operation
        self.indexName = indexName
        self.partitionValues = partitionValues
        self.sortKeys = sortKeys
        self.filter = filter
        self.isFilterEnabled = isFilterEnabled
        self.projection = projection
        self.isProjectionEnabled = isProjectionEnabled
        self.consistentRead = consistentRead
        self.scanIndexForward = scanIndexForward
        self.limit = limit
    }

    /// Whether the builder has nothing in it beyond how to read.
    public var isEmpty: Bool {
        partitionValues.values.allSatisfy(\.isEmpty) && sortKeys.values.allSatisfy { $0.test == .none } && filter.items.isEmpty
            && projection.isEmpty
    }

    // MARK: Building

    /// The key condition: each partition key equal to its value, then the sort keys' tests left to right, stopping at
    /// the first without one. Fails, saying what to type, when a partition key has no value or a value doesn't read.
    public func keyCondition(target: DynamoDBReadTarget) -> Result<DynamoDBCondition, DynamoDBValueError> {
        var parts: [DynamoDBCondition] = []
        for key in target.keys.partition {
            let text = partitionValues[key.name] ?? ""
            guard !text.isEmpty else {
                return .failure(DynamoDBValueError("A Query needs the partition key’s value: type a value for \(key.name)."))
            }
            switch DynamoDBValueText.parse(text, as: key.type ?? .string) {
            case .success(let value): parts.append(.comparison(.path(DynamoDBAttributePath(key.name)), .equal, .value(value)))
            case .failure(let error): return .failure(DynamoDBValueError("\(key.name): \(error.message)"))
            }
        }
        for key in target.keys.sort {
            guard let draft = sortKeys[key.name], draft.test != .none else { break }
            let type = key.type ?? .string
            func value(_ text: String) -> Result<DynamoDBValue, DynamoDBValueError> {
                DynamoDBValueText.parse(text, as: type).mapError { DynamoDBValueError("\(key.name): \($0.message)") }
            }
            let path = DynamoDBOperand.path(DynamoDBAttributePath(key.name))
            let part: Result<DynamoDBCondition, DynamoDBValueError>
            switch draft.test {
            case .none:
                continue
            case .between:
                part = value(draft.value).flatMap { low in value(draft.upper).map { high in .between(path, lower: .value(low), upper: .value(high)) } }
            case .beginsWith:
                part = value(draft.value).map { .beginsWith(path, .value($0)) }
            default:
                let comparator = draft.test.comparator ?? .equal
                part = value(draft.value).map { .comparison(path, comparator, .value($0)) }
            }
            switch part {
            case .success(let condition): parts.append(condition)
            case .failure(let error): return .failure(error)
            }
            if draft.test != .equal { break }
        }
        return .success(DynamoDBCondition.all(parts) ?? .attributeExists(DynamoDBAttributePath("")))
    }

    /// The projection's paths, enabled ones only; nil when there are none or it's off.
    public func projectionPaths() -> Result<DynamoDBProjectionPaths?, DynamoDBValueError> {
        guard isProjectionEnabled else { return .success(nil) }
        var paths: [DynamoDBAttributePath] = []
        for field in projection where field.isEnabled {
            guard let path = DynamoDBPathText.path(field.path) else {
                if field.path.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                return .failure(DynamoDBValueError("“\(field.path)” isn’t an attribute path."))
            }
            if !paths.contains(path) { paths.append(path) }
        }
        return .success(paths.isEmpty ? nil : DynamoDBProjectionPaths(paths))
    }

    /// The request's expressions as trees, checked as DynamoDB checks them. Fails with what to fix, in DynamoDB's
    /// words when it's DynamoDB's rule.
    public func expressions(target: DynamoDBReadTarget) -> Result<DynamoDBExpressions, DynamoDBValueError> {
        var expressions = DynamoDBExpressions()
        if operation == .query {
            switch keyCondition(target: target) {
            case .success(let condition): expressions.keyCondition = condition
            case .failure(let error): return .failure(error)
            }
        }
        if isFilterEnabled {
            if let row = firstIncompleteRow(in: filter), let problem = row.problem {
                let name = row.path.isEmpty ? "A filter row" : row.path
                return .failure(DynamoDBValueError("\(name): \(problem)"))
            }
            expressions.filter = filter.condition
        }
        switch projectionPaths() {
        case .success(let paths): expressions.projection = paths
        case .failure(let error): return .failure(error)
        }
        do {
            try expressions.validate(keys: operation == .query ? target.keys : nil)
        } catch {
            return .failure(DynamoDBValueError(error.description))
        }
        return .success(expressions)
    }

    private func firstIncompleteRow(in group: DynamoDBFilterGroup) -> DynamoDBFilterCondition? {
        guard group.isEnabled else { return nil }
        for item in group.items {
            switch item {
            case .condition(let row): if row.isEnabled, !row.isComplete { return row }
            case .group(let inner): if let row = firstIncompleteRow(in: inner) { return row }
            }
        }
        return nil
    }

    /// The request as text, placeholders named after their attributes, ready to save or send.
    public func savedRequest(target: DynamoDBReadTarget) -> Result<DynamoDBSavedRequest, DynamoDBValueError> {
        expressions(target: target).map { expressions in
            let texts = DynamoDBReadableExpressions.texts(expressions)
            return DynamoDBSavedRequest(
                tableName: target.tableName, indexName: target.indexName, operation: operation,
                keyConditionExpression: texts.keyCondition ?? "", filterExpression: texts.filter ?? "",
                projectionExpression: texts.projection ?? "", names: texts.names, values: DynamoDBReadableExpressions.valuesText(texts),
                consistentRead: consistentRead && target.allowsConsistentRead, scanIndexForward: scanIndexForward, limit: limit
            )
        }
    }

    // MARK: Reading

    /// The builder for a request's text: its expressions parsed (and checked) as DynamoDB reads them, the key
    /// condition split into the keys' values and tests, the filter into rows and groups (reusing `previous`'s IDs place
    /// by place), and the projection into attributes. Fails with DynamoDB's words when the text doesn't read.
    public static func reading(_ request: DynamoDBSavedRequest, target: DynamoDBReadTarget,
                               previous: DynamoDBRequestBuilder? = nil) -> Result<DynamoDBRequestBuilder, DynamoDBValueError> {
        let values: [String: DynamoDBValue]
        do {
            values = try request.valueMap()
        } catch {
            return .failure(DynamoDBValueError("ExpressionAttributeValues: \(error.message)"))
        }
        let isQuery = request.operation == .query
        let texts = DynamoDBExpressionTexts(
            keyCondition: isQuery && !request.keyConditionExpression.isBlank ? request.keyConditionExpression : nil,
            filter: request.filterExpression.isBlank ? nil : request.filterExpression,
            projection: request.projectionExpression.isBlank ? nil : request.projectionExpression,
            names: request.names, values: values
        )
        let expressions: DynamoDBExpressions
        do {
            expressions = try DynamoDBExpressions.parse(texts, keys: isQuery ? target.keys : nil)
        } catch {
            return .failure(DynamoDBValueError(error.description))
        }
        var builder = DynamoDBRequestBuilder(
            operation: request.operation, indexName: target.indexName, filter: DynamoDBFilterGroup.reading(expressions.filter, previous: previous?.filter),
            isFilterEnabled: true, isProjectionEnabled: true, consistentRead: request.consistentRead,
            scanIndexForward: request.scanIndexForward, limit: request.limit
        )
        if let keyCondition = expressions.keyCondition {
            guard let parts = DynamoDBKeyCondition(keyCondition, keys: target.keys) else {
                return .failure(DynamoDBValueError("Invalid KeyConditionExpression: Query key condition not supported"))
            }
            for attribute in parts.partition { builder.partitionValues[attribute.name] = DynamoDBValueText.editing(attribute.value) }
            for sort in parts.sort {
                switch sort.test {
                case .comparison(let comparator, let value):
                    builder.sortKeys[sort.name] = DynamoDBSortKeyDraft(test: .comparison(comparator), value: DynamoDBValueText.editing(value))
                case .between(let low, let high):
                    builder.sortKeys[sort.name] = DynamoDBSortKeyDraft(test: .between, value: DynamoDBValueText.editing(low),
                                                                       upper: DynamoDBValueText.editing(high))
                case .beginsWith(let prefix):
                    builder.sortKeys[sort.name] = DynamoDBSortKeyDraft(test: .beginsWith, value: DynamoDBValueText.editing(prefix))
                }
            }
        } else if let previous, !isQuery {
            // A Scan keeps the key values typed for a Query, so switching back finds them.
            builder.partitionValues = previous.partitionValues
            builder.sortKeys = previous.sortKeys
        }
        let previousFields = previous?.projection ?? []
        builder.projection = (expressions.projection?.paths ?? []).enumerated().map { offset, path in
            DynamoDBProjectionField(id: offset < previousFields.count ? previousFields[offset].id : UUID(), path: DynamoDBPathText.text(path))
        }
        return .success(builder)
    }

    // MARK: Changing

    /// A key attribute's value dropped in from the results: the partition key takes it, a sort key takes it with `=`
    /// (or keeps its test, when it has one).
    public mutating func setKeyValue(_ name: String, value: DynamoDBValue, target: DynamoDBReadTarget) {
        let text = DynamoDBValueText.editing(value)
        if target.keys.partition.contains(where: { $0.name == name }) {
            partitionValues[name] = text
        } else if target.keys.sort.contains(where: { $0.name == name }) {
            var draft = sortKeys[name] ?? DynamoDBSortKeyDraft()
            if draft.test == .none { draft.test = .equal }
            draft.value = text
            sortKeys[name] = draft
        }
    }

    /// Adds an attribute to the projection; one that's there already is switched on.
    public mutating func project(_ path: String, at index: Int? = nil) {
        if let existing = projection.firstIndex(where: { $0.path == path }) {
            projection[existing].isEnabled = true
            return
        }
        projection.insert(DynamoDBProjectionField(path: path), at: min(max(0, index ?? projection.count), projection.count))
    }

    /// Moves a projection attribute to `index`, counted as if it were already gone from where it was.
    public mutating func moveProjectionField(_ id: UUID, to index: Int) {
        guard let from = projection.firstIndex(where: { $0.id == id }) else { return }
        let field = projection.remove(at: from)
        projection.insert(field, at: min(max(0, index > from ? index - 1 : index), projection.count))
    }

    /// Empties the key values, the filter and the projection, keeping the operation and index.
    public mutating func clear() {
        partitionValues = [:]
        sortKeys = [:]
        filter = DynamoDBFilterGroup(id: filter.id)
        projection = []
        isFilterEnabled = true
        isProjectionEnabled = true
    }
}

fileprivate extension String {
    /// Whether the text is empty or only spaces and line breaks.
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}
