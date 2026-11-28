import Foundation

/// A SELECT statement as written, read by `SQLParser` and turned into a query by `SQLTranslator`.
struct SQLSelect: Sendable {
    var isDistinct = false
    var items: [SQLSelectItem] = []
    var from: SQLTable
    var joins: [SQLJoin] = []
    var filter: SQLExpression?
    var groupBy: [SQLExpression] = []
    var having: SQLExpression?
    var orderBy: [SQLOrdering] = []
    var limit: SQLCount?
    var offset: SQLCount?
}

/// One entry of the select list.
struct SQLSelectItem: Sendable {
    enum Kind: Sendable {
        /// `*`.
        case all
        /// `c.*`: every field of one collection.
        case allOf(SQLName)
        case expression(SQLExpression, alias: SQLName?)
    }

    var kind: Kind
    var range: NSRange
}

/// A name as written: a word or quoted name, or an array position in a path (`0` in `items.0.sku`).
struct SQLName: Sendable, Equatable {
    var text: String
    var range: NSRange
    var isQuoted = false
    var isIndex = false

    /// Names are the same when they say the same, wherever they're written.
    static func == (lhs: SQLName, rhs: SQLName) -> Bool {
        lhs.text == rhs.text && lhs.isQuoted == rhs.isQuoted && lhs.isIndex == rhs.isIndex
    }
}

/// A collection in FROM or JOIN, with its alias.
struct SQLTable: Sendable {
    /// The collection's name; dots in a bare name are part of it (`fs.files`).
    var name: SQLName
    var alias: SQLName?
}

struct SQLJoin: Sendable {
    enum Kind: Sendable {
        case inner
        case left
        case cross
        /// `FROM a, b`: a cross join until WHERE relates the collections.
        case comma
    }

    var kind: Kind
    var table: SQLTable
    var condition: SQLExpression?
    /// The JOIN keywords' range (or the comma's).
    var range: NSRange
}

struct SQLOrdering: Sendable {
    var expression: SQLExpression
    var isDescending: Bool
}

/// LIMIT's or OFFSET's number, and where it is.
struct SQLCount: Sendable {
    var value: Int
    var range: NSRange
}

/// One part of a field's path: a field's name, or an array position.
enum SQLPathPart: Hashable, Sendable {
    case field(String)
    case index(Int)
}

/// A field of one of the statement's collections: which one (0 is FROM's, then each joined one in order) and the path
/// in its documents.
struct SQLField: Hashable, Sendable {
    var source: Int
    var path: [SQLPathPart]

    /// The path as MongoDB writes it in queries and stages, `items.0.sku`.
    var dotted: String {
        path.map { part in
            switch part {
            case .field(let name): name
            case .index(let index): String(index)
            }
        }.joined(separator: ".")
    }

    /// Whether every part is a name that can go in a dotted path: no array positions, no dots in a name, and no name
    /// starting with `$` or empty.
    var isPlainPath: Bool {
        path.allSatisfy { part in
            guard case .field(let name) = part else { return false }
            return SQLField.isPlainName(name)
        }
    }

    /// Whether the parts can go in a query's dotted path, where MongoDB reads a number as a position or a name.
    var isQueryPath: Bool {
        path.allSatisfy { part in
            if case .field(let name) = part { return SQLField.isPlainName(name) }
            return true
        }
    }

    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains(".") && !name.hasPrefix("$") && !name.utf8.contains(0)
    }
}

/// An expression or condition, with where it's written. Two are equal when they say the same thing, wherever they
/// are: GROUP BY's keys are matched to the select list's columns that way.
struct SQLExpression: Sendable, Equatable {
    indirect enum Kind: Sendable, Equatable {
        /// A column as written, before it's matched to a collection: `c.address.city` is c, address, city.
        case column([SQLName])
        /// A column matched to a collection.
        case field(SQLField)
        case literal(BSONValue)
        /// A MongoDB query document, `{ status: "A" }`.
        case document(BSONDocument)
        /// Unary minus of something that isn't a number written out.
        case negative(SQLExpression)
        case arithmetic(SQLArithmetic, SQLExpression, SQLExpression)
        /// `||`.
        case concatenation(SQLExpression, SQLExpression)
        case comparison(SQLComparison, SQLExpression, SQLExpression)
        case and(SQLExpression, SQLExpression)
        case or(SQLExpression, SQLExpression)
        case not(SQLExpression)
        case isNull(SQLExpression, negated: Bool)
        case inList(SQLExpression, [SQLExpression], negated: Bool)
        case between(SQLExpression, low: SQLExpression, high: SQLExpression, negated: Bool)
        case like(SQLExpression, pattern: SQLExpression, escape: SQLExpression?, negated: Bool)
        case function(SQLFunctionCall)
        case caseWhen(SQLCase)
        /// CAST's value and `$convert`'s name for the type.
        case cast(SQLExpression, type: String)
    }

    var kind: Kind
    var range: NSRange

    static func == (lhs: SQLExpression, rhs: SQLExpression) -> Bool {
        lhs.kind == rhs.kind
    }
}

enum SQLArithmetic: String, Sendable, Equatable {
    case add = "+", subtract = "-", multiply = "*", divide = "/", modulo = "%"

    var mongoOperator: String {
        switch self {
        case .add: "$add"
        case .subtract: "$subtract"
        case .multiply: "$multiply"
        case .divide: "$divide"
        case .modulo: "$mod"
        }
    }
}

enum SQLComparison: String, Sendable, Equatable {
    case equal = "=", notEqual = "<>", less = "<", lessOrEqual = "<=", greater = ">", greaterOrEqual = ">="

    /// What's true exactly when this is false, both sides being values: `<` and `>=`.
    var inverted: SQLComparison {
        switch self {
        case .equal: .notEqual
        case .notEqual: .equal
        case .less: .greaterOrEqual
        case .lessOrEqual: .greater
        case .greater: .lessOrEqual
        case .greaterOrEqual: .less
        }
    }

    /// The same comparison with its sides swapped: `5 < x` is `x > 5`.
    var swapped: SQLComparison {
        switch self {
        case .equal, .notEqual: self
        case .less: .greater
        case .lessOrEqual: .greaterOrEqual
        case .greater: .less
        case .greaterOrEqual: .lessOrEqual
        }
    }

    /// The query operator, and the aggregation expression operator of the same name.
    var mongoOperator: String {
        switch self {
        case .equal: "$eq"
        case .notEqual: "$ne"
        case .less: "$lt"
        case .lessOrEqual: "$lte"
        case .greater: "$gt"
        case .greaterOrEqual: "$gte"
        }
    }
}

struct SQLFunctionCall: Sendable, Equatable {
    /// In capitals, as `SQLVocabulary` lists it.
    var name: String
    var nameRange: NSRange
    var arguments: [SQLExpression]
    /// `COUNT(DISTINCT x)`.
    var isDistinct = false
    /// `COUNT(*)`.
    var isStar = false

    var isAggregate: Bool { SQLVocabulary.function(named: name)?.isAggregate ?? false }

    static func == (lhs: SQLFunctionCall, rhs: SQLFunctionCall) -> Bool {
        lhs.name == rhs.name && lhs.arguments == rhs.arguments && lhs.isDistinct == rhs.isDistinct && lhs.isStar == rhs.isStar
    }
}

struct SQLCase: Sendable, Equatable {
    struct Branch: Sendable, Equatable {
        var condition: SQLExpression
        var result: SQLExpression
    }

    /// The value a simple CASE compares (`CASE status WHEN 'A' THEN …`); nil for a searched CASE.
    var operand: SQLExpression?
    var branches: [Branch]
    var otherwise: SQLExpression?
}

extension SQLExpression {
    /// Calls `visit` on this expression and every one inside it, outermost first, without going into the arguments
    /// of aggregates when `enteringAggregates` is false.
    func forEach(enteringAggregates: Bool = true, _ visit: (SQLExpression) throws(SQLError) -> Void) throws(SQLError) {
        try visit(self)
        for child in children(enteringAggregates: enteringAggregates) {
            try child.forEach(enteringAggregates: enteringAggregates, visit)
        }
    }

    /// The expressions directly inside this one.
    func children(enteringAggregates: Bool = true) -> [SQLExpression] {
        switch kind {
        case .column, .field, .literal, .document: return []
        case .negative(let inner), .not(let inner), .isNull(let inner, _), .cast(let inner, _): return [inner]
        case .arithmetic(_, let lhs, let rhs), .concatenation(let lhs, let rhs), .comparison(_, let lhs, let rhs),
             .and(let lhs, let rhs), .or(let lhs, let rhs):
            return [lhs, rhs]
        case .inList(let value, let list, _): return [value] + list
        case .between(let value, let low, let high, _): return [value, low, high]
        case .like(let value, let pattern, let escape, _): return [value, pattern] + (escape.map { [$0] } ?? [])
        case .function(let call): return call.isAggregate && !enteringAggregates ? [] : call.arguments
        case .caseWhen(let caseWhen):
            var children: [SQLExpression] = caseWhen.operand.map { [$0] } ?? []
            for branch in caseWhen.branches { children += [branch.condition, branch.result] }
            if let otherwise = caseWhen.otherwise { children.append(otherwise) }
            return children
        }
    }

    /// A copy with `transform` applied to each expression directly inside it.
    func mapChildren(_ transform: (SQLExpression) throws(SQLError) -> SQLExpression) throws(SQLError) -> SQLExpression {
        var copy = self
        switch kind {
        case .column, .field, .literal, .document:
            return self
        case .negative(let inner): copy.kind = .negative(try transform(inner))
        case .not(let inner): copy.kind = .not(try transform(inner))
        case .isNull(let inner, let negated): copy.kind = .isNull(try transform(inner), negated: negated)
        case .cast(let inner, let type): copy.kind = .cast(try transform(inner), type: type)
        case .arithmetic(let operation, let lhs, let rhs): copy.kind = .arithmetic(operation, try transform(lhs), try transform(rhs))
        case .concatenation(let lhs, let rhs): copy.kind = .concatenation(try transform(lhs), try transform(rhs))
        case .comparison(let comparison, let lhs, let rhs): copy.kind = .comparison(comparison, try transform(lhs), try transform(rhs))
        case .and(let lhs, let rhs): copy.kind = .and(try transform(lhs), try transform(rhs))
        case .or(let lhs, let rhs): copy.kind = .or(try transform(lhs), try transform(rhs))
        case .inList(let value, let list, let negated):
            var mapped: [SQLExpression] = []
            for element in list { mapped.append(try transform(element)) }
            copy.kind = .inList(try transform(value), mapped, negated: negated)
        case .between(let value, let low, let high, let negated):
            copy.kind = .between(try transform(value), low: try transform(low), high: try transform(high), negated: negated)
        case .like(let value, let pattern, let escape, let negated):
            copy.kind = .like(try transform(value), pattern: try transform(pattern), escape: try escape.map(transform), negated: negated)
        case .function(var call):
            var arguments: [SQLExpression] = []
            for argument in call.arguments { arguments.append(try transform(argument)) }
            call.arguments = arguments
            copy.kind = .function(call)
        case .caseWhen(var caseWhen):
            caseWhen.operand = try caseWhen.operand.map(transform)
            var branches: [SQLCase.Branch] = []
            for branch in caseWhen.branches {
                branches.append(SQLCase.Branch(condition: try transform(branch.condition), result: try transform(branch.result)))
            }
            caseWhen.branches = branches
            caseWhen.otherwise = try caseWhen.otherwise.map(transform)
            copy.kind = .caseWhen(caseWhen)
        }
        return copy
    }

    /// Whether an aggregate function is in it.
    var containsAggregate: Bool {
        var found = false
        try? forEach { expression throws(SQLError) in
            if case .function(let call) = expression.kind, call.isAggregate { found = true }
        }
        return found
    }

    /// The literal value it is, when it's one written out.
    var literalValue: BSONValue? {
        if case .literal(let value) = kind { return value }
        return nil
    }

    /// Whether it's a value written out that isn't NULL, which a comparison never has to guard against.
    var isNonNullLiteral: Bool {
        guard let value = literalValue else { return false }
        return value != .null && value != .undefined
    }
}
