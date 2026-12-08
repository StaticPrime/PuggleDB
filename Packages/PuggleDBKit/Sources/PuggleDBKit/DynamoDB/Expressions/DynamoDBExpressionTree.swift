import Foundation

// One tree for all five kinds of DynamoDB expression: condition, filter and key-condition expressions are a
// `DynamoDBCondition`, an update expression is a `DynamoDBUpdate` and a projection expression a `DynamoDBProjectionPaths`.
// Names in the tree are real attribute names and values are real values: there are no `#name` or `:value`
// placeholders in it. `DynamoDBExpressionParser` builds a tree from text and its placeholder maps, the builder builds one
// from its fields, `DynamoDBExpressionWriter` turns one back into text with every name and value aliased, and DAX
// compiles one into its own binary form. The grammar is DynamoDB's
// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Expressions.OperatorsAndFunctions.html and
// Expressions.UpdateExpressions.html).

/// A comparator between two operands.
public enum DynamoDBComparator: String, Hashable, Sendable, CaseIterable {
    case equal = "="
    case notEqual = "<>"
    case less = "<"
    case lessOrEqual = "<="
    case greater = ">"
    case greaterOrEqual = ">="

    /// Whether the comparator orders its operands (`<`, `<=`, `>`, `>=`), which DynamoDB allows only on strings,
    /// numbers and binary values.
    public var orders: Bool { self != .equal && self != .notEqual }
}

/// Something a condition compares, or a SET action's operand: an attribute, a value, or a function that gives one.
public indirect enum DynamoDBOperand: Hashable, Sendable {
    /// The attribute at a path.
    case path(DynamoDBAttributePath)
    /// A value, written as a `:value` placeholder.
    case value(DynamoDBValue)
    /// `size(path)`: a string's length, a binary value's bytes, or how many elements a set, list or map has. Conditions
    /// only, and only as an operand.
    case size(DynamoDBAttributePath)
    /// `if_not_exists(path, operand)`: the attribute, or `operand` when it's missing. Update expressions only.
    case ifNotExists(DynamoDBAttributePath, DynamoDBOperand)
    /// `list_append(first, second)`: the two lists joined. Update expressions only.
    case listAppend(DynamoDBOperand, DynamoDBOperand)
}

/// A condition, filter or key-condition expression.
///
/// AND and OR take two conditions; a chain nests to the left, the way DynamoDB reads `a AND b AND c` as
/// `(a AND b) AND c`. `all(_:)` and `any(_:)` build chains.
public indirect enum DynamoDBCondition: Hashable, Sendable {
    /// `a <comparator> b`.
    case comparison(DynamoDBOperand, DynamoDBComparator, DynamoDBOperand)
    /// `a BETWEEN lower AND upper`, both ends included.
    case between(DynamoDBOperand, lower: DynamoDBOperand, upper: DynamoDBOperand)
    /// `a IN (b, c, …)`: at most 100 operands in the list.
    case `in`(DynamoDBOperand, [DynamoDBOperand])
    /// `attribute_exists(path)`.
    case attributeExists(DynamoDBAttributePath)
    /// `attribute_not_exists(path)`.
    case attributeNotExists(DynamoDBAttributePath)
    /// `attribute_type(path, type)`: the type is a string value, one of S, SS, N, NS, B, BS, BOOL, NULL, L and M.
    case attributeType(DynamoDBAttributePath, DynamoDBOperand)
    /// `begins_with(a, prefix)`.
    case beginsWith(DynamoDBOperand, DynamoDBOperand)
    /// `contains(a, b)`: a substring of a string, or an element of a set or list.
    case contains(DynamoDBOperand, DynamoDBOperand)
    /// `a AND b`.
    case and(DynamoDBCondition, DynamoDBCondition)
    /// `a OR b`.
    case or(DynamoDBCondition, DynamoDBCondition)
    /// `NOT a`.
    case not(DynamoDBCondition)

    /// The conditions joined with AND, nested to the left; nil when there are none.
    public static func all(_ conditions: [DynamoDBCondition]) -> DynamoDBCondition? {
        guard var result = conditions.first else { return nil }
        for condition in conditions.dropFirst() { result = .and(result, condition) }
        return result
    }

    /// The conditions joined with OR, nested to the left; nil when there are none.
    public static func any(_ conditions: [DynamoDBCondition]) -> DynamoDBCondition? {
        guard var result = conditions.first else { return nil }
        for condition in conditions.dropFirst() { result = .or(result, condition) }
        return result
    }

    /// The conditions an AND chain joins, in order, however it nests; the condition itself when it isn't an AND.
    public var conjuncts: [DynamoDBCondition] {
        operands { if case .and(let left, let right) = $0 { (left, right) } else { nil } }
    }

    /// The conditions an OR chain joins, in order, however it nests; the condition itself when it isn't an OR.
    public var disjuncts: [DynamoDBCondition] {
        operands { if case .or(let left, let right) = $0 { (left, right) } else { nil } }
    }

    /// The operands of a chain whose links `split` takes apart, in order, gathered in a loop rather than by recursion
    /// so a chain of hundreds needs no deep stack.
    private func operands(
        _ split: (DynamoDBCondition) -> (DynamoDBCondition, DynamoDBCondition)?
    ) -> [DynamoDBCondition] {
        var result: [DynamoDBCondition] = []
        var pending = [self]
        while let node = pending.popLast() {
            if let (left, right) = split(node) {
                pending.append(right)
                pending.append(left)
            } else {
                result.append(node)
            }
        }
        return result
    }
}

/// The value a SET action gives its path: an operand, or two operands added or subtracted (numbers only). DynamoDB takes
/// at most one `+` or `-` in a SET action.
public enum DynamoDBSetValue: Hashable, Sendable {
    /// The operand as it is.
    case operand(DynamoDBOperand)
    /// `a + b`.
    case plus(DynamoDBOperand, DynamoDBOperand)
    /// `a - b`.
    case minus(DynamoDBOperand, DynamoDBOperand)
}

/// An update expression: its actions in the order they were written. DynamoDB reads every action against the item as
/// it was before the update, so the order changes nothing; the writer groups them into SET, REMOVE, ADD and DELETE
/// clauses, keeping their order within each clause.
public struct DynamoDBUpdate: Hashable, Sendable {
    /// One action.
    public enum Action: Hashable, Sendable {
        /// `SET path = value`.
        case set(DynamoDBAttributePath, DynamoDBSetValue)
        /// `REMOVE path`.
        case remove(DynamoDBAttributePath)
        /// `ADD path value`: adds to a number (a missing one counts as 0) or adds elements to a set.
        case add(DynamoDBAttributePath, DynamoDBValue)
        /// `DELETE path subset`: takes elements out of a set.
        case delete(DynamoDBAttributePath, DynamoDBValue)

        /// The path the action changes.
        public var path: DynamoDBAttributePath {
            switch self {
            case .set(let path, _), .remove(let path), .add(let path, _), .delete(let path, _): path
            }
        }

        /// The clause the action belongs to.
        public var clause: Clause {
            switch self {
            case .set: .set
            case .remove: .remove
            case .add: .add
            case .delete: .delete
            }
        }
    }

    /// An update expression's four clauses, in the order the writer writes them.
    public enum Clause: String, Hashable, Sendable, CaseIterable {
        case set = "SET"
        case remove = "REMOVE"
        case add = "ADD"
        case delete = "DELETE"
    }

    /// The actions.
    public var actions: [Action]

    public init(_ actions: [Action]) {
        self.actions = actions
    }

    /// The actions of one clause, in order.
    public func actions(in clause: Clause) -> [Action] {
        actions.filter { $0.clause == clause }
    }
}

/// A projection expression: the attributes a read returns. Nested paths come back inside their parents, and list
/// elements as shorter lists.
public struct DynamoDBProjectionPaths: Hashable, Sendable {
    /// The paths, in order.
    public var paths: [DynamoDBAttributePath]

    public init(_ paths: [DynamoDBAttributePath]) {
        self.paths = paths
    }
}
