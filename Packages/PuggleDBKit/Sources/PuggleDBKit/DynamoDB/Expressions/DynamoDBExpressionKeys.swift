import Foundation

/// The key attributes a request's expressions are checked against: the partition and sort keys of the table, or of the
/// index a Query reads. A table and a local index have one partition key and at most one sort key; a global index may
/// have up to four of each (multi-attribute keys).
///
/// With keys, the checks DynamoDB makes against the key schema run before sending: a key condition names the partition
/// key with `=` and at most a sort key condition, on key attributes only, with values of the keys' types; a Query's
/// filter names no key attribute; an update changes no key attribute
/// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Query.KeyConditionExpressions.html,
/// GSI.DesignPattern.MultiAttributeKeys.html).
public struct DynamoDBExpressionKeys: Hashable, Sendable {
    /// One key attribute: its name, and its type (S, N or B) when known.
    public struct Key: Hashable, Sendable {
        public var name: String
        public var type: DynamoDBValueType?

        public init(_ name: String, _ type: DynamoDBValueType? = nil) {
            self.name = name
            self.type = type
        }
    }

    /// The partition key attributes, in the schema's order.
    public var partition: [Key]
    /// The sort key attributes, in the schema's order.
    public var sort: [Key]

    /// A table's or an index's keys: one partition key and an optional sort key.
    public init(partition: Key, sort: Key? = nil) {
        self.partition = [partition]
        self.sort = sort.map { [$0] } ?? []
    }

    /// Keys of several attributes each, as a global index with multi-attribute keys has.
    public init(partition: [Key], sort: [Key]) {
        self.partition = partition
        self.sort = sort
    }

    /// Every key attribute's name, partition keys first.
    public var names: [String] { (partition + sort).map(\.name) }

    /// The key attribute named `name`.
    func key(named name: String) -> Key? {
        (partition + sort).first { $0.name == name }
    }
}

/// A Query's key condition in parts, for building and showing one: `=` on each partition key attribute, then conditions
/// on sort key attributes left to right, where every one but the last is `=` (a table or a local index has one sort
/// key, so one condition).
public struct DynamoDBKeyCondition: Hashable, Sendable {
    /// A test on a sort key attribute.
    public enum SortTest: Hashable, Sendable {
        /// `sk = v`, `sk < v`, `sk <= v`, `sk > v` or `sk >= v` (not `<>`).
        case comparison(DynamoDBComparator, DynamoDBValue)
        /// `sk BETWEEN low AND high`.
        case between(DynamoDBValue, DynamoDBValue)
        /// `begins_with(sk, prefix)`: strings and binary values only.
        case beginsWith(DynamoDBValue)
    }

    /// A sort key attribute and its test.
    public struct SortCondition: Hashable, Sendable {
        public var name: String
        public var test: SortTest

        public init(_ name: String, _ test: SortTest) {
            self.name = name
            self.test = test
        }
    }

    /// The value each partition key attribute must equal.
    public var partition: [DynamoDBAttribute]
    /// The sort key conditions, left to right.
    public var sort: [SortCondition]

    public init(partition: [DynamoDBAttribute], sort: [SortCondition] = []) {
        self.partition = partition
        self.sort = sort
    }

    /// `partitionKey = value`, and the sort key's test when there is one.
    public init(partitionKey: String, value: DynamoDBValue, sortKey: String? = nil, test: SortTest? = nil) {
        partition = [DynamoDBAttribute(name: partitionKey, value: value)]
        if let sortKey, let test { sort = [SortCondition(sortKey, test)] } else { sort = [] }
    }

    /// The parts of `condition` against `keys`; nil when it isn't a key condition DynamoDB would take for them.
    public init?(_ condition: DynamoDBCondition, keys: DynamoDBExpressionKeys) {
        guard (try? keys.check(keyCondition: condition)) != nil else { return nil }
        var tests: [String: (value: DynamoDBValue?, test: SortTest)] = [:]
        for conjunct in condition.conjuncts {
            guard let part = Self.part(conjunct) else { return nil }
            tests[part.name] = (part.equal, part.test)
        }
        partition = keys.partition.compactMap { key in
            tests[key.name]?.value.map { DynamoDBAttribute(name: key.name, value: $0) }
        }
        sort = keys.sort.compactMap { key in tests[key.name].map { SortCondition(key.name, $0.test) } }
    }

    /// The condition: the partition key equalities, then the sort key conditions, joined with AND.
    public var condition: DynamoDBCondition {
        var parts: [DynamoDBCondition] = partition.map {
            .comparison(.path(DynamoDBAttributePath($0.name)), .equal, .value($0.value))
        }
        for sortCondition in sort {
            let path = DynamoDBOperand.path(DynamoDBAttributePath(sortCondition.name))
            switch sortCondition.test {
            case .comparison(let comparator, let value): parts.append(.comparison(path, comparator, .value(value)))
            case .between(let low, let high): parts.append(.between(path, lower: .value(low), upper: .value(high)))
            case .beginsWith(let prefix): parts.append(.beginsWith(path, .value(prefix)))
            }
        }
        // A key condition always has a partition key, so there's at least one part.
        return DynamoDBCondition.all(parts) ?? .attributeExists(DynamoDBAttributePath(""))
    }

    /// One key condition part: the attribute it tests, the value when the test is `=`, and the test.
    static func part(_ condition: DynamoDBCondition) -> (name: String, equal: DynamoDBValue?, test: SortTest)? {
        switch condition {
        case .comparison(let left, let comparator, let right):
            if case .path(let path) = left, path.isTopLevel, case .value(let value) = right {
                return (path.attributeName, comparator == .equal ? value : nil, .comparison(comparator, value))
            }
            if case .value(let value) = left, case .path(let path) = right, path.isTopLevel {
                let flipped: DynamoDBComparator = switch comparator {
                case .less: .greater
                case .lessOrEqual: .greaterOrEqual
                case .greater: .less
                case .greaterOrEqual: .lessOrEqual
                case .equal, .notEqual: comparator
                }
                return (path.attributeName, flipped == .equal ? value : nil, .comparison(flipped, value))
            }
            return nil
        case .between(.path(let path), .value(let low), .value(let high)) where path.isTopLevel:
            return (path.attributeName, nil, .between(low, high))
        case .beginsWith(.path(let path), .value(let prefix)) where path.isTopLevel:
            return (path.attributeName, nil, .beginsWith(prefix))
        default:
            return nil
        }
    }
}

extension DynamoDBExpressionKeys {
    typealias Failure = DynamoDBExpressionError

    /// DynamoDB's checks of a key condition: only AND between parts; each part a key attribute compared with `=`, `<`,
    /// `<=`, `>`, `>=`, BETWEEN or begins_with against values; the partition keys with `=`; sort keys left to right,
    /// all but the last with `=`; one part per key; values of the keys' types.
    func check(keyCondition condition: DynamoDBCondition) throws(Failure) {
        let parts = try Self.checkShape(keyCondition: condition)
        let allowed = partition.count + sort.count
        if parts.count > max(allowed, 2) {
            throw keyFailure(allowed <= 2 ? "Conditions can be of length 1 or 2 only" : "Query key condition not supported")
        }
        var byName: [String: (equal: DynamoDBValue?, test: DynamoDBKeyCondition.SortTest)] = [:]
        for part in parts {
            if byName[part.name] != nil {
                throw keyFailure("KeyConditionExpressions must only contain one condition per key")
            }
            byName[part.name] = (part.equal, part.test)
        }
        let unknown = byName.keys.contains { key(named: $0) == nil }
        if let missing = partition.first(where: { byName[$0.name] == nil }) {
            throw keyFailure("Query condition missed key schema element: \(missing.name)")
        }
        if unknown {
            let missing = sort.first { byName[$0.name] == nil }
            throw keyFailure(missing.map { "Query condition missed key schema element: \($0.name)" }
                ?? "Query key condition not supported")
        }
        for key in partition where byName[key.name]?.equal == nil {
            throw keyFailure("Query key condition not supported")
        }
        // Sort keys are used from the left with none skipped, and only the last one used may be a range.
        let used = sort.prefix { byName[$0.name] != nil }
        if sort.dropFirst(used.count).contains(where: { byName[$0.name] != nil }) {
            throw keyFailure("Query condition missed key schema element: \(sort[used.count].name)")
        }
        for key in used.dropLast() where byName[key.name]?.equal == nil {
            throw keyFailure("Query key condition not supported")
        }
        for (name, part) in byName {
            guard let key = key(named: name) else { continue }
            let values: [DynamoDBValue] = switch part.test {
            case .comparison(_, let value), .beginsWith(let value): [value]
            case .between(let low, let high): [low, high]
            }
            if case .beginsWith = part.test, key.type == .number {
                throw Failure(
                    .operandType, kind: .keyCondition,
                    detail: "Incorrect operand type for operator or function; operator or function: begins_with, "
                        + "operand type: N"
                )
            }
            if let type = key.type, values.contains(where: { $0.type != type }) {
                throw Self.typeMismatch
            }
        }
    }

    /// The parts of a key condition, checked for shape alone (any keys): AND between parts, and each part an attribute
    /// tested against values with an operator a key condition takes.
    static func checkShape(
        keyCondition condition: DynamoDBCondition
    ) throws(Failure) -> [(name: String, equal: DynamoDBValue?, test: DynamoDBKeyCondition.SortTest)] {
        var parts: [(name: String, equal: DynamoDBValue?, test: DynamoDBKeyCondition.SortTest)] = []
        for conjunct in condition.conjuncts {
            let refused: String? = switch conjunct {
            case .or: "OR"
            case .not: "NOT"
            case .in: "IN"
            case .contains: "contains"
            case .attributeExists: "attribute_exists"
            case .attributeNotExists: "attribute_not_exists"
            case .attributeType: "attribute_type"
            case .comparison(_, .notEqual, _): "<>"
            case .comparison(.size, _, _), .comparison(_, _, .size), .between(.size, _, _): "size"
            case .beginsWith(.size, _): "size"
            default: nil
            }
            if let refused {
                throw Failure(
                    .keyCondition, kind: .keyCondition,
                    detail: "Invalid operator used in KeyConditionExpression: \(refused)"
                )
            }
            guard let part = DynamoDBKeyCondition.part(conjunct) else {
                throw Failure(
                    .keyCondition, kind: .keyCondition, detail: "Query key condition not supported",
                    namesExpression: false
                )
            }
            let values: [DynamoDBValue] = switch part.test {
            case .comparison(_, let value), .beginsWith(let value): [value]
            case .between(let low, let high): [low, high]
            }
            if values.contains(where: { !($0.type == .string || $0.type == .number || $0.type == .binary) }) {
                throw typeMismatch
            }
            parts.append(part)
        }
        if parts.count > 8 {
            throw Failure(
                .keyCondition, kind: .keyCondition, detail: "Query key condition not supported", namesExpression: false
            )
        }
        return parts
    }

    /// A Query's filter may not name the keys it reads by.
    func check(filter condition: DynamoDBCondition) throws(Failure) {
        let keyNames = Set(names)
        if let name = Self.attributeNames(in: condition).first(where: keyNames.contains) {
            throw Failure(
                .keyAttributeInFilter, kind: .filter,
                detail: "Filter Expression can only contain non-primary key attributes: Primary key attribute: \(name)"
            )
        }
    }

    /// An update may not change a key attribute.
    func check(update: DynamoDBUpdate) throws(Failure) {
        let keyNames = Set(names)
        if let action = update.actions.first(where: { keyNames.contains($0.path.attributeName) }) {
            throw Failure(
                .keyAttributeInUpdate, kind: .update,
                detail: "Cannot update attribute \(action.path.attributeName). This attribute is part of the key"
            )
        }
    }

    private func keyFailure(_ detail: String) -> Failure {
        Failure(.keyCondition, kind: .keyCondition, detail: detail, namesExpression: false)
    }

    private static var typeMismatch: Failure {
        Failure(
            .keyCondition, kind: .keyCondition,
            detail: "One or more parameter values were invalid: Condition parameter type does not match schema type",
            namesExpression: false
        )
    }

    /// The top-level attributes a condition names, in order of first appearance.
    static func attributeNames(in condition: DynamoDBCondition) -> [String] {
        var names: [String] = []
        func add(_ path: DynamoDBAttributePath) {
            if !names.contains(path.attributeName) { names.append(path.attributeName) }
        }
        func add(_ operand: DynamoDBOperand) {
            switch operand {
            case .path(let path), .size(let path): add(path)
            case .value: break
            case .ifNotExists(let path, let fallback):
                add(path)
                add(fallback)
            case .listAppend(let first, let second):
                add(first)
                add(second)
            }
        }
        // In a loop, in the order written, so long chains need no deep stack.
        var pending = [condition]
        while let node = pending.popLast() {
            switch node {
            case .comparison(let left, _, let right), .beginsWith(let left, let right), .contains(let left, let right):
                add(left)
                add(right)
            case .between(let operand, let lower, let upper):
                for side in [operand, lower, upper] { add(side) }
            case .in(let operand, let list):
                add(operand)
                for element in list { add(element) }
            case .attributeExists(let path), .attributeNotExists(let path):
                add(path)
            case .attributeType(let path, let type):
                add(path)
                add(type)
            case .and(let left, let right), .or(let left, let right):
                pending.append(right)
                pending.append(left)
            case .not(let inner):
                pending.append(inner)
            }
        }
        return names
    }
}
