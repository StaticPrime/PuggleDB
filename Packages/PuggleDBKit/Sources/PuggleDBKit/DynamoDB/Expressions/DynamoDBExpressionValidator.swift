import Foundation

/// Checks an expression tree against DynamoDB's rules that don't depend on how the text was written, in DynamoDB's
/// words (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Constraints.html#limits-expression-parameters
/// and the expression pages):
/// - at most 300 operators and functions per expression (comparators, AND, OR, NOT, BETWEEN, IN, every function, and an
///   update's `+` and `-`; a SET action's `=` doesn't count), "operator count: 301" whatever the real count;
/// - at most 100 operands in an IN list;
/// - at most 32 dereferences in a path;
/// - functions only where they belong: `size` in conditions, `if_not_exists` and `list_append` in SET values;
/// - value operands of the types each operator takes: S, N or B for ordering comparators, BETWEEN and key conditions; S
///   or B for begins_with; a type name for attribute_type; N for `+` and `-`; L for list_append; N or a set for ADD; a
///   set for DELETE; BETWEEN's bounds of one type, the lower not above the upper;
/// - no two update or projection paths that overlap or conflict.
///
/// Key rules (a key condition's shape, key attributes in a Query's filter or in an update) are in `DynamoDBExpressionKeys`.
struct DynamoDBExpressionValidator {
    typealias Failure = DynamoDBExpressionError

    /// DynamoDB's limit on operators and functions in one expression.
    static let maximumOperators = 300
    /// DynamoDB's limit on the operands of IN.
    static let maximumInOperands = 100
    /// How deeply PuggleDB reads parentheses, NOT and function arguments nested in each other. DynamoDB states no such
    /// limit; this one keeps every tree shallow enough to walk on any thread's stack, and no expression a person writes
    /// comes near it. AND and OR chains don't nest, however long.
    static let maximumNesting = 32

    let kind: DynamoDBExpressionKind
    private var operators = 0

    init(kind: DynamoDBExpressionKind) {
        self.kind = kind
    }

    // MARK: Conditions

    /// Checks a condition. AND and OR chains are walked in a loop, not by recursion, so a chain of 300 operators
    /// needs no deeper stack than one comparison; only nesting (parentheses, NOT, function arguments) goes deeper, and
    /// that is refused past `maximumNesting`.
    mutating func check(_ condition: DynamoDBCondition) throws(Failure) {
        // Conditions still to check, with how deeply each is nested; popped in the order they're written.
        var pending: [(condition: DynamoDBCondition, nesting: Int)] = [(condition, 0)]
        while let next = pending.popLast() {
            let (node, nesting) = next
            try requireNesting(nesting)
            try count()
            switch node {
            case .and(let left, let right), .or(let left, let right):
                let parenthesized = DynamoDBExpressionWriter.parentheses(around: left, right, in: node)
                pending.append((right, nesting + (parenthesized.right ? 1 : 0)))
                pending.append((left, nesting + (parenthesized.left ? 1 : 0)))
            case .not(let inner):
                pending.append((inner, nesting + 1))
            default:
                try checkTest(node, nesting: nesting)
            }
        }
    }

    /// A condition that isn't AND, OR or NOT: a comparison, BETWEEN, IN or a function.
    private mutating func checkTest(_ condition: DynamoDBCondition, nesting: Int) throws(Failure) {
        switch condition {
        case .comparison(let left, let comparator, let right):
            try check(left, nesting: nesting)
            try check(right, nesting: nesting)
            if comparator.orders {
                try requireScalar(left, for: comparator.rawValue)
                try requireScalar(right, for: comparator.rawValue)
            }
        case .between(let operand, let lower, let upper):
            for bound in [operand, lower, upper] {
                try check(bound, nesting: nesting)
                try requireScalar(bound, for: "BETWEEN")
            }
            if case .value(let low) = lower, case .value(let high) = upper { try checkBounds(low, high) }
        case .in(let operand, let list):
            try check(operand, nesting: nesting)
            try checkList(list)
            for element in list { try check(element, nesting: nesting) }
        case .attributeExists(let path), .attributeNotExists(let path):
            try requireNesting(nesting + 1)
            try check(path)
        case .attributeType(let path, let type):
            try requireNesting(nesting + 1)
            try check(path)
            try check(type, nesting: nesting + 1)
            if case .value(let value) = type { try checkTypeName(value) }
        case .beginsWith(let operand, let prefix):
            for side in [operand, prefix] {
                try check(side, nesting: nesting + 1)
                if case .value(let value) = side, value.type != .string, value.type != .binary {
                    throw operandType("begins_with", value.type.rawValue)
                }
            }
        case .contains(let operand, let element):
            try check(operand, nesting: nesting + 1)
            try check(element, nesting: nesting + 1)
        case .and, .or, .not:
            break
        }
    }

    private func checkList(_ list: [DynamoDBOperand]) throws(Failure) {
        if list.count > Self.maximumInOperands {
            throw Failure(
                .tooManyOperands, kind: kind,
                detail: "The IN operator is provided with too many operands; number of operands: \(list.count)"
            )
        }
        if list.isEmpty {
            throw Failure(
                .operandCount, kind: kind,
                detail: "Incorrect number of operands for operator or function; operator or function: IN, "
                    + "number of operands: 0"
            )
        }
    }

    /// attribute_type's type: a string naming one of the ten types.
    private func checkTypeName(_ value: DynamoDBValue) throws(Failure) {
        guard case .string(let name) = value else { throw operandType("attribute_type", value.type.rawValue) }
        guard DynamoDBValueType(rawValue: name) == nil else { return }
        throw Failure(
            .operandType, kind: kind, detail: "Invalid attribute type name found in type condition; attribute type: \(name)"
        )
    }

    /// An operand of a condition: only `size` may be a function there.
    private mutating func check(_ operand: DynamoDBOperand, nesting: Int) throws(Failure) {
        switch operand {
        case .path(let path):
            try check(path)
        case .value:
            break
        case .size(let path):
            try requireNesting(nesting + 1)
            try count()
            try check(path)
        case .ifNotExists:
            throw misplaced("if_not_exists")
        case .listAppend:
            throw misplaced("list_append")
        }
    }

    // MARK: Updates

    mutating func check(_ update: DynamoDBUpdate) throws(Failure) {
        guard !update.actions.isEmpty else {
            throw Failure(.empty, kind: kind, detail: "The expression can not be empty;")
        }
        for action in update.actions {
            try check(action.path)
            switch action {
            case .set(_, let value):
                switch value {
                case .operand(let operand):
                    try checkUpdate(operand, nesting: 0)
                case .plus(let left, let right), .minus(let left, let right):
                    try count()
                    let symbol = if case .plus = value { "+" } else { "-" }
                    for side in [left, right] {
                        try checkUpdate(side, nesting: 0)
                        if case .value(let number) = side, number.type != .number {
                            throw operandType(symbol, number.type.rawValue)
                        }
                    }
                }
            case .remove:
                break
            case .add(_, let value):
                guard value.type == .number || value.type.isSet else {
                    throw Failure(
                        .operandType, kind: kind,
                        detail: "Incorrect operand type for operator or function; operator: ADD, operand type: "
                            + Self.typeWord(value.type) + ", typeSet: ALLOWED_FOR_ADD_OPERAND"
                    )
                }
            case .delete(_, let value):
                guard value.type.isSet else {
                    throw Failure(
                        .operandType, kind: kind,
                        detail: "Incorrect operand type for operator or function; operator: DELETE, operand type: "
                            + Self.typeWord(value.type) + ", typeSet: ALLOWED_FOR_DELETE_OPERAND"
                    )
                }
            }
        }
        try checkOverlaps(update.actions.map(\.path))
    }

    /// An operand of a SET value: `if_not_exists` and `list_append` may be functions there, `size` may not.
    private mutating func checkUpdate(_ operand: DynamoDBOperand, nesting: Int) throws(Failure) {
        switch operand {
        case .path(let path):
            try check(path)
        case .value:
            break
        case .size:
            throw misplaced("size")
        case .ifNotExists(let path, let fallback):
            try requireNesting(nesting + 1)
            try count()
            try check(path)
            try checkUpdate(fallback, nesting: nesting + 1)
        case .listAppend(let first, let second):
            try requireNesting(nesting + 1)
            try count()
            for side in [first, second] {
                try checkUpdate(side, nesting: nesting + 1)
                if case .value(let list) = side, list.type != .list {
                    throw operandType("list_append", list.type.rawValue)
                }
            }
        }
    }

    // MARK: Projections

    func check(_ projection: DynamoDBProjectionPaths) throws(Failure) {
        guard !projection.paths.isEmpty else {
            throw Failure(.empty, kind: kind, detail: "The expression can not be empty;")
        }
        for path in projection.paths { try check(path) }
        try checkOverlaps(projection.paths)
    }

    // MARK: Shared checks

    private func check(_ path: DynamoDBAttributePath) throws(Failure) {
        if path.dereferenceCount > DynamoDBAttributePath.maximumDereferences {
            throw Failure(
                .invalidPath, kind: kind,
                detail: "The document path has too many nesting levels; nesting levels: \(path.dereferenceCount)"
            )
        }
        for element in path.elements {
            switch element {
            case .name(let name) where name.isEmpty:
                throw Failure(.invalidPath, kind: kind, detail: "Empty attribute name in the document path")
            case .index(let index) where index < 0:
                throw Failure(
                    .invalidPath, kind: kind, detail: "List index is not within the allowable range; index: [\(index)]"
                )
            default:
                break
            }
        }
    }

    /// Refuses nesting past `maximumNesting`.
    func requireNesting(_ nesting: Int) throws(Failure) {
        guard nesting > Self.maximumNesting else { return }
        throw Self.tooDeep(kind: kind)
    }

    /// The error for nesting past `maximumNesting`, in PuggleDB's words: DynamoDB has none for it.
    static func tooDeep(kind: DynamoDBExpressionKind) -> Failure {
        Failure(
            .nestedTooDeeply, kind: kind,
            detail: "The expression nests parentheses, NOT and functions more than \(maximumNesting) levels deep, more "
                + "than PuggleDB reads."
        )
    }

    /// Counts one operator or function, and refuses the 301st.
    private mutating func count() throws(Failure) {
        operators += 1
        guard operators > Self.maximumOperators else { return }
        throw Failure(
            .tooManyOperators, kind: kind,
            detail: "The expression contains too many operators; operator count: \(Self.maximumOperators + 1)"
        )
    }

    /// Refuses a value operand that isn't a string, a number or binary, as ordering comparators, BETWEEN and key
    /// conditions need.
    private func requireScalar(_ operand: DynamoDBOperand, for name: String) throws(Failure) {
        guard case .value(let value) = operand else { return }
        switch value.type {
        case .string, .number, .binary: return
        default: throw operandType(name, value.type.rawValue)
        }
    }

    /// BETWEEN's bounds must have one type, and the lower must not be above the upper.
    private func checkBounds(_ lower: DynamoDBValue, _ upper: DynamoDBValue) throws(Failure) {
        let bounds = "lower bound operand: AttributeValue: \(Self.messageForm(lower)), "
            + "upper bound operand: AttributeValue: \(Self.messageForm(upper))"
        guard lower.type == upper.type else {
            throw Failure(
                .betweenBounds, kind: kind,
                detail: "The BETWEEN operator requires same data type for lower and upper bounds; " + bounds
            )
        }
        if Self.isAbove(lower, upper) {
            throw Failure(
                .betweenBounds, kind: kind,
                detail: "The BETWEEN operator requires upper bound to be greater than or equal to lower bound; "
                    + bounds
            )
        }
    }

    /// Refuses two paths where one is the other or inside it ("overlap"), or where one goes into a map and the other
    /// into a list at the same place ("conflict").
    private func checkOverlaps(_ paths: [DynamoDBAttributePath]) throws(Failure) {
        // Paths that can clash start at the same attribute.
        let byAttribute = Dictionary(grouping: paths.indices, by: { paths[$0].attributeName })
        for indices in byAttribute.values where indices.count > 1 {
            for (offset, first) in indices.enumerated() {
                for second in indices[(offset + 1)...] {
                    try checkPair(paths[first], paths[second])
                }
            }
        }
    }

    private func checkPair(_ one: DynamoDBAttributePath, _ two: DynamoDBAttributePath) throws(Failure) {
        let paths = "must remove or rewrite one of these paths; path one: \(one.messageForm), "
            + "path two: \(two.messageForm)"
        if one.isPrefix(of: two) || two.isPrefix(of: one) {
            throw Failure(.overlappingPaths, kind: kind, detail: "Two document paths overlap with each other; " + paths)
        }
        for (first, second) in zip(one.elements, two.elements) where first != second {
            switch (first, second) {
            case (.name, .index), (.index, .name):
                throw Failure(
                    .overlappingPaths, kind: kind, detail: "Two document paths conflict with each other; " + paths
                )
            default:
                return
            }
        }
    }

    private func operandType(_ function: String, _ type: String) -> Failure {
        Failure(
            .operandType, kind: kind,
            detail: "Incorrect operand type for operator or function; operator or function: \(function), "
                + "operand type: \(type)"
        )
    }

    private func misplaced(_ function: String) -> Failure {
        let detail = kind == .update
            ? "The function is not allowed in an update expression; function: \(function)"
            : "The function is not allowed to be used this way in an expression; function: \(function)"
        return Failure(.misplacedFunction, kind: kind, detail: detail)
    }

    // MARK: Values in messages

    /// A value as DynamoDB's messages show it: `{N:5}`, `{S:abc}`.
    static func messageForm(_ value: DynamoDBValue) -> String {
        let content: String
        switch value {
        case .string(let text): content = text
        case .number(let number): content = number.text
        case .binary(let data): content = data.base64EncodedString()
        case .bool(let flag): content = flag ? "true" : "false"
        case .null: content = "true"
        case .stringSet(let texts): content = "[" + texts.joined(separator: ", ") + "]"
        case .numberSet(let numbers): content = "[" + numbers.map(\.text).joined(separator: ", ") + "]"
        case .binarySet(let items): content = "[" + items.map { $0.base64EncodedString() }.joined(separator: ", ") + "]"
        case .list(let list): content = "[" + list.map(messageForm).joined(separator: ", ") + "]"
        case .map(let map):
            content = "{" + map.attributes.map { $0.name + "=" + messageForm($0.value) }.joined(separator: ", ") + "}"
        }
        return "{\(value.type.rawValue):\(content)}"
    }

    /// The type's name in DynamoDB's ADD and DELETE messages: STRING, NUMBER, BINARY, BOOLEAN, NULL, LIST, MAP and the
    /// set types.
    static func typeWord(_ type: DynamoDBValueType) -> String {
        switch type {
        case .string: "STRING"
        case .number: "NUMBER"
        case .binary: "BINARY"
        case .stringSet: "STRING_SET"
        case .numberSet: "NUMBER_SET"
        case .binarySet: "BINARY_SET"
        case .map: "MAP"
        case .list: "LIST"
        case .null: "NULL"
        case .bool: "BOOLEAN"
        }
    }

    /// Whether `lower` sorts above `upper`, as DynamoDB orders S (UTF-8 bytes), N (by value) and B (bytes).
    static func isAbove(_ lower: DynamoDBValue, _ upper: DynamoDBValue) -> Bool {
        switch (lower, upper) {
        case (.string(let low), .string(let high)): high.utf8.lexicographicallyPrecedes(low.utf8)
        case (.number(let low), .number(let high)): high < low
        case (.binary(let low), .binary(let high)): high.lexicographicallyPrecedes(low)
        default: false
        }
    }
}
