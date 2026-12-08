import Foundation

/// Compiles expression trees into what DAX takes in their place: DAX never sees expression text, `#names` or `:values`.
///
/// - A condition, filter, key condition or update is `[1, expression, [values…]]`, where names are written out in
///   paths and each value is a variable numbered from 0 in the order the expression first uses it.
/// - A projection is `[1, [paths…]]`.
///
/// An expression is `[code, operands…]`: a path `[18, element…]` (a name as text, a list index tagged 3324), a variable
/// `[17, number]`, a comparison `[0…5, a, b]` (=, <>, <, >=, >, <=), AND `[6, a, b]`, OR `[7, a, b]`, NOT `[8, a]`,
/// BETWEEN `[9, a, low, high]`, IN `[10, a, [b…]]`, the functions `[11…16, …]` (attribute_exists, attribute_not_exists,
/// attribute_type, begins_with, contains, size), and in updates SET `[19, path, value]`, ADD `[20, …]`, DELETE
/// `[21, …]`, REMOVE `[22, path]`, if_not_exists `[23, path, value]`, list_append `[24, a, b]`, `+` `[25, a, b]` and
/// `-` `[26, a, b]`. An update is the list of its actions in the order they were written.
///
/// Compiling walks the tree with a list of work rather than recursion: each piece writes its head and leaves its
/// operands to come next, so a chain of 300 ANDs takes no stack.
struct DAXExpressionCompiler {
    /// The encoding version every compiled expression starts with.
    static let version = 1

    private var writer = DAXCBORWriter()
    private var variables: [DynamoDBValue] = []
    private var variableNumbers: [DynamoDBValue: Int] = [:]

    private init() {}

    /// A condition, filter or key condition, compiled.
    static func compile(_ condition: DynamoDBCondition) -> [UInt8] {
        var compiler = DAXExpressionCompiler()
        compiler.run([.condition(condition)])
        return compiler.finished()
    }

    /// An update, compiled: its actions in their order.
    static func compile(_ update: DynamoDBUpdate) -> [UInt8] {
        var compiler = DAXExpressionCompiler()
        compiler.writer.arrayHeader(update.actions.count)
        compiler.run(update.actions.reversed().map { .action($0) })
        return compiler.finished()
    }

    /// A projection, compiled.
    static func compile(_ projection: DynamoDBProjectionPaths) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.arrayHeader(2)
        writer.int(version)
        writer.arrayHeader(projection.paths.count)
        for path in projection.paths { write(path, to: &writer) }
        return writer.bytes
    }

    /// `[1, expression, [values…]]`.
    private func finished() -> [UInt8] {
        var outer = DAXCBORWriter()
        outer.arrayHeader(3)
        outer.int(Self.version)
        outer.raw(writer.bytes)
        outer.arrayHeader(variables.count)
        for value in variables { DAXAttributeValues.write(value, to: &outer) }
        return outer.bytes
    }

    // MARK: The walk

    private enum Work {
        case condition(DynamoDBCondition)
        case operand(DynamoDBOperand)
        case operands([DynamoDBOperand])
        case path(DynamoDBAttributePath)
        case setValue(DynamoDBSetValue)
        case action(DynamoDBUpdate.Action)
    }

    /// Writes each piece of work in turn; a piece's operands are pushed last first, so they come out in order.
    private mutating func run(_ initial: [Work]) {
        var pending = initial
        while let work = pending.popLast() {
            switch work {
            case .condition(let condition):
                switch condition {
                case .comparison(let left, let comparator, let right):
                    head(3, Self.code(comparator))
                    pending += [.operand(right), .operand(left)]
                case .between(let operand, let lower, let upper):
                    head(4, 9)
                    pending += [.operand(upper), .operand(lower), .operand(operand)]
                case .in(let operand, let list):
                    head(3, 10)
                    pending += [.operands(list), .operand(operand)]
                case .attributeExists(let path):
                    head(2, 11)
                    pending.append(.path(path))
                case .attributeNotExists(let path):
                    head(2, 12)
                    pending.append(.path(path))
                case .attributeType(let path, let type):
                    head(3, 13)
                    pending += [.operand(type), .path(path)]
                case .beginsWith(let operand, let prefix):
                    head(3, 14)
                    pending += [.operand(prefix), .operand(operand)]
                case .contains(let operand, let element):
                    head(3, 15)
                    pending += [.operand(element), .operand(operand)]
                case .and(let left, let right):
                    head(3, 6)
                    pending += [.condition(right), .condition(left)]
                case .or(let left, let right):
                    head(3, 7)
                    pending += [.condition(right), .condition(left)]
                case .not(let inner):
                    head(2, 8)
                    pending.append(.condition(inner))
                }
            case .operand(let operand):
                switch operand {
                case .path(let path):
                    Self.write(path, to: &writer)
                case .value(let value):
                    head(2, 17)
                    writer.int(number(for: value))
                case .size(let path):
                    head(2, 16)
                    pending.append(.path(path))
                case .ifNotExists(let path, let fallback):
                    head(3, 23)
                    pending += [.operand(fallback), .path(path)]
                case .listAppend(let first, let second):
                    head(3, 24)
                    pending += [.operand(second), .operand(first)]
                }
            case .operands(let list):
                writer.arrayHeader(list.count)
                pending += list.reversed().map { .operand($0) }
            case .path(let path):
                Self.write(path, to: &writer)
            case .setValue(let value):
                switch value {
                case .operand(let operand):
                    pending.append(.operand(operand))
                case .plus(let left, let right):
                    head(3, 25)
                    pending += [.operand(right), .operand(left)]
                case .minus(let left, let right):
                    head(3, 26)
                    pending += [.operand(right), .operand(left)]
                }
            case .action(let action):
                switch action {
                case .set(let path, let value):
                    head(3, 19)
                    pending += [.setValue(value), .path(path)]
                case .add(let path, let value):
                    head(3, 20)
                    pending += [.operand(.value(value)), .path(path)]
                case .delete(let path, let value):
                    head(3, 21)
                    pending += [.operand(.value(value)), .path(path)]
                case .remove(let path):
                    head(2, 22)
                    pending.append(.path(path))
                }
            }
        }
    }

    /// An array of `count` items whose first is `code`.
    private mutating func head(_ count: Int, _ code: Int) {
        writer.arrayHeader(count)
        writer.int(code)
    }

    /// The variable a value is: the number it was first given, or the next one.
    private mutating func number(for value: DynamoDBValue) -> Int {
        if let known = variableNumbers[value] { return known }
        let next = variables.count
        variables.append(value)
        variableNumbers[value] = next
        return next
    }

    /// `[18, element…]`.
    static func write(_ path: DynamoDBAttributePath, to writer: inout DAXCBORWriter) {
        writer.arrayHeader(1 + path.elements.count)
        writer.int(18)
        for element in path.elements {
            switch element {
            case .name(let name):
                writer.text(name)
            case .index(let index):
                writer.tag(DAXAttributeValues.listIndexTag)
                writer.int(index)
            }
        }
    }

    /// =, <>, <, >=, >, <= are 0 to 5.
    static func code(_ comparator: DynamoDBComparator) -> Int {
        switch comparator {
        case .equal: 0
        case .notEqual: 1
        case .less: 2
        case .greaterOrEqual: 3
        case .greater: 4
        case .lessOrEqual: 5
        }
    }
}
