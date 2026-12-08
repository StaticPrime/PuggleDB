import Foundation

/// Reads compiled expressions (`DAXExpressionCompiler`'s) back into trees, as a DAX server must before it hands a
/// request to DynamoDB, which takes expressions as text: `DynamoDBExpressions.written()` then writes them with every
/// name and value aliased.
///
/// The walk keeps its own list of work rather than recursing, as the compiler does, so a chain of 300 ANDs takes no
/// stack: each piece is visited, its operands after it, then built from the operands' results.
enum DAXExpressionDecompiler {
    /// A compiled expression that can't be read, with what's wrong.
    struct Malformed: Error, Hashable, Sendable {
        var detail: String

        init(_ detail: String) {
            self.detail = detail
        }
    }

    /// A condition, filter or key condition: `[1, expression, [values…]]`.
    static func condition(_ bytes: [UInt8]) throws(Malformed) -> DynamoDBCondition {
        let (expression, values) = try unwrap(bytes)
        let node = try build(expression, values: values)
        guard case .condition(let condition) = node else { throw Malformed("an expression that isn't a condition") }
        return condition
    }

    /// An update: `[1, [action…], [values…]]`.
    static func update(_ bytes: [UInt8]) throws(Malformed) -> DynamoDBUpdate {
        let (expression, values) = try unwrap(bytes)
        guard let actions = expression.array, !actions.isEmpty else { throw Malformed("an update without actions") }
        var result: [DynamoDBUpdate.Action] = []
        for action in actions {
            guard case .action(let built) = try build(action, values: values) else { throw Malformed("an update action that isn't SET, REMOVE, ADD or DELETE") }
            result.append(built)
        }
        return DynamoDBUpdate(result)
    }

    /// A projection: `[1, [path…]]`.
    static func projection(_ bytes: [UInt8]) throws(Malformed) -> DynamoDBProjectionPaths {
        let whole = try read(bytes)
        guard let parts = whole.array, parts.count == 2, parts[0].int == DAXExpressionCompiler.version, let paths = parts[1].array, !paths.isEmpty else {
            throw Malformed("a projection that isn't [1, [paths]]")
        }
        var result: [DynamoDBAttributePath] = []
        for path in paths { result.append(try self.path(path)) }
        return DynamoDBProjectionPaths(result)
    }

    // MARK: Reading

    private static func read(_ bytes: [UInt8]) throws(Malformed) -> DAXCBORItem {
        var reader = DAXCBORReader(bytes, maximumDepth: DAXCBORReader.maximumRequestDepth)
        let item: DAXCBORItem
        do {
            item = try reader.read()
        } catch {
            throw Malformed("an expression that isn't CBOR")
        }
        guard reader.isAtEnd else { throw Malformed("bytes after the expression") }
        return item
    }

    /// The expression and its values.
    private static func unwrap(_ bytes: [UInt8]) throws(Malformed) -> (DAXCBORItem, [DynamoDBValue]) {
        let whole = try read(bytes)
        guard let parts = whole.array, parts.count == 3, parts[0].int == DAXExpressionCompiler.version, let listed = parts[2].array else {
            throw Malformed("an expression that isn't [1, expression, values]")
        }
        var values: [DynamoDBValue] = []
        for item in listed {
            do {
                values.append(try DAXAttributeValues.value(item))
            } catch {
                throw Malformed("an expression value that can't be read: " + error.detail)
            }
        }
        return (parts[1], values)
    }

    /// `[18, element…]`: names as text, list positions tagged 3324.
    static func path(_ item: DAXCBORItem) throws(Malformed) -> DynamoDBAttributePath {
        guard let parts = item.array, parts.first?.int == 18, parts.count > 1 else { throw Malformed("a path that isn't [18, element…]") }
        var elements: [DynamoDBAttributePath.Element] = []
        for part in parts.dropFirst() {
            if let name = part.text {
                elements.append(.name(name))
            } else if case .tag(DAXAttributeValues.listIndexTag, let index) = part, let position = index.int, position >= 0 {
                elements.append(.index(position))
            } else {
                throw Malformed("a path element that isn't a name or a list position")
            }
        }
        guard let path = DynamoDBAttributePath(elements: elements) else { throw Malformed("a path that doesn't start with a name") }
        return path
    }

    // MARK: Building

    /// What a piece of an expression builds into.
    private enum Node {
        case condition(DynamoDBCondition)
        case operand(DynamoDBOperand)
        case path(DynamoDBAttributePath)
        case setValue(DynamoDBSetValue)
        case action(DynamoDBUpdate.Action)
    }

    private enum Work {
        case visit(DAXCBORItem)
        /// Builds a piece from the last `count` results.
        case build(code: Int, count: Int)
    }

    private static func build(_ root: DAXCBORItem, values: [DynamoDBValue]) throws(Malformed) -> Node {
        var work: [Work] = [.visit(root)]
        var results: [Node] = []
        while let next = work.popLast() {
            switch next {
            case .visit(let item):
                guard let parts = item.array, let code = parts.first?.int else { throw Malformed("an expression piece that isn't [code, operands…]") }
                switch code {
                case 17:
                    guard parts.count == 2, let number = parts[1].int, values.indices.contains(number) else {
                        throw Malformed("a variable without its value")
                    }
                    results.append(.operand(.value(values[number])))
                case 18:
                    results.append(.path(try path(item)))
                case 10:
                    guard parts.count == 3, let list = parts[2].array, !list.isEmpty else { throw Malformed("IN without its list") }
                    work.append(.build(code: 10, count: 1 + list.count))
                    for element in list.reversed() { work.append(.visit(element)) }
                    work.append(.visit(parts[1]))
                default:
                    guard let arity = arity(of: code) else { throw Malformed("an expression piece with code \(code)") }
                    guard parts.count == arity + 1 else { throw Malformed("code \(code) with \(parts.count - 1) operands, not \(arity)") }
                    work.append(.build(code: code, count: arity))
                    for operand in parts.dropFirst().reversed() { work.append(.visit(operand)) }
                }
            case .build(let code, let count):
                guard results.count >= count else { throw Malformed("an expression piece without its operands") }
                let operands = Array(results.suffix(count))
                results.removeLast(count)
                results.append(try make(code, operands))
            }
        }
        guard results.count == 1, let node = results.first else { throw Malformed("an expression that isn't one piece") }
        return node
    }

    /// How many operands a code takes; nil for one that isn't DAX's.
    private static func arity(of code: Int) -> Int? {
        switch code {
        case 0...5, 6, 7, 13, 14, 15, 19, 20, 21, 23, 24, 25, 26: 2
        case 8, 11, 12, 16, 22: 1
        case 9: 3
        default: nil
        }
    }

    private static func make(_ code: Int, _ nodes: [Node]) throws(Malformed) -> Node {
        switch code {
        case 0...5:
            let comparators: [DynamoDBComparator] = [.equal, .notEqual, .less, .greaterOrEqual, .greater, .lessOrEqual]
            return .condition(.comparison(try operand(nodes[0]), comparators[code], try operand(nodes[1])))
        case 6:
            return .condition(.and(try condition(nodes[0]), try condition(nodes[1])))
        case 7:
            return .condition(.or(try condition(nodes[0]), try condition(nodes[1])))
        case 8:
            return .condition(.not(try condition(nodes[0])))
        case 9:
            return .condition(.between(try operand(nodes[0]), lower: try operand(nodes[1]), upper: try operand(nodes[2])))
        case 10:
            var list: [DynamoDBOperand] = []
            for node in nodes.dropFirst() { list.append(try operand(node)) }
            return .condition(.in(try operand(nodes[0]), list))
        case 11:
            return .condition(.attributeExists(try path(nodes[0])))
        case 12:
            return .condition(.attributeNotExists(try path(nodes[0])))
        case 13:
            return .condition(.attributeType(try path(nodes[0]), try operand(nodes[1])))
        case 14:
            return .condition(.beginsWith(try operand(nodes[0]), try operand(nodes[1])))
        case 15:
            return .condition(.contains(try operand(nodes[0]), try operand(nodes[1])))
        case 16:
            return .operand(.size(try path(nodes[0])))
        case 19:
            let value: DynamoDBSetValue
            if case .setValue(let arithmetic) = nodes[1] {
                value = arithmetic
            } else {
                value = .operand(try operand(nodes[1]))
            }
            return .action(.set(try path(nodes[0]), value))
        case 20:
            return .action(.add(try path(nodes[0]), try value(nodes[1])))
        case 21:
            return .action(.delete(try path(nodes[0]), try value(nodes[1])))
        case 22:
            return .action(.remove(try path(nodes[0])))
        case 23:
            return .operand(.ifNotExists(try path(nodes[0]), try operand(nodes[1])))
        case 24:
            return .operand(.listAppend(try operand(nodes[0]), try operand(nodes[1])))
        case 25:
            return .setValue(.plus(try operand(nodes[0]), try operand(nodes[1])))
        case 26:
            return .setValue(.minus(try operand(nodes[0]), try operand(nodes[1])))
        default:
            throw Malformed("an expression piece with code \(code)")
        }
    }

    private static func operand(_ node: Node) throws(Malformed) -> DynamoDBOperand {
        switch node {
        case .operand(let operand): return operand
        case .path(let path): return .path(path)
        default: throw Malformed("a condition or an action where a value or a path belongs")
        }
    }

    private static func condition(_ node: Node) throws(Malformed) -> DynamoDBCondition {
        guard case .condition(let condition) = node else { throw Malformed("a value or a path where a condition belongs") }
        return condition
    }

    private static func path(_ node: Node) throws(Malformed) -> DynamoDBAttributePath {
        guard case .path(let path) = node else { throw Malformed("something else where a path belongs") }
        return path
    }

    private static func value(_ node: Node) throws(Malformed) -> DynamoDBValue {
        guard case .operand(.value(let value)) = node else { throw Malformed("something else where a value belongs") }
        return value
    }
}
