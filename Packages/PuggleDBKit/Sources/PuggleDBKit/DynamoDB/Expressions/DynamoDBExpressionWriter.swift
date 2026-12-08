import Foundation

/// Writes expression trees as DynamoDB text with every name and every value aliased: each attribute name becomes a
/// `#n0`, `#n1`, … placeholder and each value a `:v0`, `:v1`, … placeholder, numbered in the order they're written.
///
/// One writer serves one request: write each of its expressions with the same writer, then send `names` and `values`
/// as the request's ExpressionAttributeNames and ExpressionAttributeValues. A name or a value used twice gets one
/// placeholder, and every placeholder in the maps is used, so DynamoDB never finds one unused. Because every name is
/// aliased, reserved words, dots, dashes and spaces in names need no thought, and the same text works against DynamoDB
/// and DAX.
///
/// Conditions are written with the fewest parentheses that keep the tree's shape (DynamoDB refuses parentheses directly
/// around parentheses); an update writes its SET, REMOVE, ADD and DELETE clauses in that order, each action in the
/// order it had.
public struct DynamoDBExpressionWriter: Sendable {
    /// ExpressionAttributeNames so far: placeholder → attribute name.
    public private(set) var names: [String: String] = [:]
    /// ExpressionAttributeValues so far: placeholder → value.
    public private(set) var values: [String: DynamoDBValue] = [:]
    /// Each name's placeholder.
    private var nameAliases: [String: String] = [:]
    /// Each value's placeholder.
    private var valueAliases: [DynamoDBValue: String] = [:]

    public init() {}

    /// A condition, filter or key condition.
    public mutating func write(_ condition: DynamoDBCondition) -> String {
        switch condition {
        case .comparison(let left, let comparator, let right):
            return write(left) + " " + comparator.rawValue + " " + write(right)
        case .between(let operand, let lower, let upper):
            return write(operand) + " BETWEEN " + write(lower) + " AND " + write(upper)
        case .in(let operand, let list):
            let head = write(operand) + " IN ("
            return head + list.map { write($0) }.joined(separator: ", ") + ")"
        case .attributeExists(let path):
            return "attribute_exists(" + write(path) + ")"
        case .attributeNotExists(let path):
            return "attribute_not_exists(" + write(path) + ")"
        case .attributeType(let path, let type):
            let head = "attribute_type(" + write(path)
            return head + ", " + write(type) + ")"
        case .beginsWith(let operand, let prefix):
            let head = "begins_with(" + write(operand)
            return head + ", " + write(prefix) + ")"
        case .contains(let operand, let element):
            let head = "contains(" + write(operand)
            return head + ", " + write(element) + ")"
        case .and, .or:
            return writeChain(condition)
        case .not(let inner):
            let text = write(inner)
            return "NOT " + (Self.isChain(inner) ? "(" + text + ")" : text)
        }
    }

    /// An AND or OR chain, walked along its left side in a loop so a long chain needs no deep stack: `a AND b AND c`,
    /// with parentheses only around an operand that would otherwise be read differently.
    private mutating func writeChain(_ chain: DynamoDBCondition) -> String {
        var operands: [DynamoDBCondition] = []
        var node = chain
        while true {
            switch (chain, node) {
            case (.and, .and(let left, let right)), (.or, .or(let left, let right)):
                operands.append(right)
                node = left
                continue
            default:
                operands.append(node)
            }
            break
        }
        operands.reverse()
        var parts: [String] = []
        for (offset, operand) in operands.enumerated() {
            let text = write(operand)
            let parenthesized: Bool = switch (chain, operand) {
            // An OR inside an AND, or an operand that keeps its place to the right of its own operator.
            case (.and, .or): true
            case (.and, .and), (.or, .or): offset > 0
            default: false
            }
            parts.append(parenthesized ? "(" + text + ")" : text)
        }
        let separator = if case .and = chain { " AND " } else { " OR " }
        return parts.joined(separator: separator)
    }

    /// Whether `left` and `right`, the operands of the AND or OR `node`, are written in parentheses: an OR inside an
    /// AND, and a right-hand operand of the same operator, which would otherwise read as part of a left-nested chain.
    static func parentheses(
        around left: DynamoDBCondition, _ right: DynamoDBCondition, in node: DynamoDBCondition
    ) -> (left: Bool, right: Bool) {
        switch node {
        case .and: (isOr(left), isChain(right))
        case .or: (false, isOr(right))
        default: (false, false)
        }
    }

    static func isChain(_ condition: DynamoDBCondition) -> Bool {
        switch condition {
        case .and, .or: true
        default: false
        }
    }

    private static func isOr(_ condition: DynamoDBCondition) -> Bool {
        if case .or = condition { true } else { false }
    }

    /// An update expression.
    public mutating func write(_ update: DynamoDBUpdate) -> String {
        var clauses: [String] = []
        for clause in DynamoDBUpdate.Clause.allCases {
            let actions = update.actions(in: clause)
            guard !actions.isEmpty else { continue }
            var written: [String] = []
            for action in actions {
                switch action {
                case .set(let path, let value):
                    let target = write(path)
                    written.append(target + " = " + write(value))
                case .remove(let path):
                    written.append(write(path))
                case .add(let path, let value), .delete(let path, let value):
                    let target = write(path)
                    written.append(target + " " + alias(value))
                }
            }
            clauses.append(clause.rawValue + " " + written.joined(separator: ", "))
        }
        return clauses.joined(separator: " ")
    }

    /// A projection expression.
    public mutating func write(_ projection: DynamoDBProjectionPaths) -> String {
        projection.paths.map { write($0) }.joined(separator: ", ")
    }

    /// A document path: `#n0.#n1[2]`.
    public mutating func write(_ path: DynamoDBAttributePath) -> String {
        var text = ""
        for (offset, element) in path.elements.enumerated() {
            switch element {
            case .name(let name):
                if offset > 0 { text += "." }
                text += alias(name)
            case .index(let index):
                text += "[\(index)]"
            }
        }
        return text
    }

    /// An operand.
    public mutating func write(_ operand: DynamoDBOperand) -> String {
        switch operand {
        case .path(let path):
            return write(path)
        case .value(let value):
            return alias(value)
        case .size(let path):
            return "size(" + write(path) + ")"
        case .ifNotExists(let path, let fallback):
            let head = "if_not_exists(" + write(path)
            return head + ", " + write(fallback) + ")"
        case .listAppend(let first, let second):
            let head = "list_append(" + write(first)
            return head + ", " + write(second) + ")"
        }
    }

    /// A SET action's value.
    public mutating func write(_ value: DynamoDBSetValue) -> String {
        switch value {
        case .operand(let operand):
            return write(operand)
        case .plus(let left, let right):
            let head = write(left) + " + "
            return head + write(right)
        case .minus(let left, let right):
            let head = write(left) + " - "
            return head + write(right)
        }
    }

    /// The name's placeholder, made on first use.
    private mutating func alias(_ name: String) -> String {
        if let alias = nameAliases[name] { return alias }
        let alias = "#n\(nameAliases.count)"
        nameAliases[name] = alias
        names[alias] = name
        return alias
    }

    /// The value's placeholder, made on first use.
    private mutating func alias(_ value: DynamoDBValue) -> String {
        if let alias = valueAliases[value] { return alias }
        let alias = ":v\(valueAliases.count)"
        valueAliases[value] = alias
        values[alias] = value
        return alias
    }
}
