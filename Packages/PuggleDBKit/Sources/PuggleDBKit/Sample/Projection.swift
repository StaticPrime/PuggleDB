import Foundation

/// A projection, parsed once and applied per document: find's `projection` (and `findAndModify`'s `fields`), or the
/// `$project` stage.
///
/// Inclusion (`{ name: 1 }`) and exclusion (`{ notes: 0 }`) projections with nested paths (`"a.b"` or `{ a: { b: 1 } }`)
/// that go through arrays of documents; `_id` is kept unless excluded and may be excluded from an inclusion. Mixing
/// inclusion and exclusion fails with MongoDB's errors (31253, 31254), and so do path collisions (31249, 31250). Values
/// other than numbers and booleans are expressions (`{ total: { $add: ["$a", "$b"] } }`, `{ label: "$name" }`), which
/// make the projection an inclusion. In find projections, `$slice` (a count, or `[skip, limit]`), `$elemMatch` and the
/// positional `"field.$"` also work.
public struct QueryProjection: Sendable {
    enum Flavor: Sendable {
        /// find, findAndModify: `$slice`, `$elemMatch` and the positional operator.
        case find
        /// `$project`: expressions only.
        case aggregation
    }

    enum IDRule: Sendable {
        case include
        case exclude
        case computed(AggregationExpression)
    }

    let flavor: Flavor
    let root: ProjectionNode
    let idRule: IDRule
    let isInclusion: Bool
    /// An empty find projection, which returns documents whole.
    let isIdentity: Bool
    /// Whether the projection has a positional `"field.$"`, which needs the query's match position.
    let usesPositionalOperator: Bool

    /// Parses a find projection. Throws `ServerError` with MongoDB's code and message when it's invalid.
    public init(_ specification: BSONDocument) throws(ServerError) {
        try self.init(specification, flavor: .find)
    }

    init(_ specification: BSONDocument, flavor: Flavor) throws(ServerError) {
        self.flavor = flavor
        if specification.isEmpty {
            if flavor == .aggregation {
                throw .location(51272, "Invalid $project :: caused by :: projection specification must have at least one field")
            }
            root = ProjectionNode()
            idRule = .include
            isInclusion = false
            isIdentity = true
            usesPositionalOperator = false
            return
        }
        var parser = Parser(flavor: flavor)
        for element in specification {
            try parser.parse(element.key, element.value)
        }
        root = parser.root
        idRule = parser.idRule
        isIdentity = false
        usesPositionalOperator = parser.sawPositional
        switch parser.mode {
        case .inclusion?: isInclusion = true
        case .exclusion?: isInclusion = false
        case nil:
            // Only `_id`, `$slice` or `$elemMatch` decided nothing: `$elemMatch` and `{ _id: 1 }` project like an
            // inclusion, `$slice` and `{ _id: 0 }` like an exclusion.
            if parser.sawElemMatch {
                isInclusion = true
            } else if case .include = parser.idRule, parser.idExplicit, !parser.sawSlice {
                isInclusion = true
            } else {
                isInclusion = false
            }
        }
    }

    /// The projected document. `$$NOW` is the current time.
    public func apply(to document: BSONDocument) throws(ServerError) -> BSONDocument {
        try apply(to: document, position: nil, now: BSONDate(Date()))
    }

    /// - Parameters:
    ///   - position: where the query matched in the array a positional `"field.$"` names.
    ///   - now: `$$NOW` for expressions.
    func apply(to document: BSONDocument, position: Int?, now: BSONDate) throws(ServerError) -> BSONDocument {
        guard !isIdentity else { return document }
        let scope = ExpressionScope(document, now: now)
        if isInclusion {
            return try include(root, in: document, isTop: true, scope: scope, position: position)
        }
        return try exclude(root, in: document, isTop: true, scope: scope)
    }

    // MARK: Inclusion

    private func include(_ node: ProjectionNode, in document: BSONDocument, isTop: Bool, scope: ExpressionScope, position: Int?) throws(ServerError) -> BSONDocument {
        var output = BSONDocument()
        if isTop, case .computed(let expression) = idRule, let value = try expression.evaluate(scope) {
            output.append("_id", value)
        }
        for element in document {
            if isTop, element.key == "_id" {
                if case .include = idRule { output.append(element.key, element.value) }
                continue
            }
            guard let rule = node.rule(named: element.key) else { continue }
            switch rule {
            case .include:
                output.append(element.key, element.value)
            case .node(let child):
                if let value = try includeValue(element.value, child, scope: scope, position: position) {
                    output.append(element.key, value)
                }
            case .slice(let skip, let limit):
                output.append(element.key, Self.slice(element.value, skip: skip, limit: limit))
            case .positional:
                guard case .array(let elements) = element.value, let position, elements.indices.contains(position) else {
                    throw .location(51246, "positional operator '.$' couldn't find a matching element in the array")
                }
                output.append(element.key, .array([elements[position]]))
            case .exclude, .computed, .elemMatch:
                break
            }
        }
        // Computed fields come after the included ones, in the projection's order.
        for (name, rule) in node.children {
            switch rule {
            case .computed(let expression):
                if let value = try expression.evaluate(scope) { output[name] = value }
            case .elemMatch(let matcher):
                if let value = Self.firstMatchingElement(of: name, in: document, matcher: matcher) { output.append(name, value) }
            case .node(let child) where document[name] == nil && child.hasComputedFields:
                output.append(name, .document(try include(child, in: [:], isTop: false, scope: scope, position: position)))
            case .positional where document[name] == nil:
                throw .location(51246, "positional operator '.$' couldn't find a matching element in the array")
            default:
                break
            }
        }
        return output
    }

    private func includeValue(_ value: BSONValue, _ node: ProjectionNode, scope: ExpressionScope, position: Int?) throws(ServerError) -> BSONValue? {
        switch value {
        case .document(let document):
            return .document(try include(node, in: document, isTop: false, scope: scope, position: position))
        case .array(let elements):
            var output: [BSONValue] = []
            for element in elements {
                switch element {
                case .document(let document):
                    output.append(.document(try include(node, in: document, isTop: false, scope: scope, position: position)))
                case .array:
                    if let projected = try includeValue(element, node, scope: scope, position: position) { output.append(projected) }
                default:
                    if node.hasComputedFields {
                        output.append(.document(try include(node, in: [:], isTop: false, scope: scope, position: position)))
                    }
                }
            }
            return .array(output)
        default:
            guard node.hasComputedFields else { return nil }
            return .document(try include(node, in: [:], isTop: false, scope: scope, position: position))
        }
    }

    // MARK: Exclusion

    private func exclude(_ node: ProjectionNode, in document: BSONDocument, isTop: Bool, scope: ExpressionScope) throws(ServerError) -> BSONDocument {
        var output = BSONDocument()
        for element in document {
            if isTop, element.key == "_id" {
                if case .exclude = idRule { continue }
                output.append(element.key, element.value)
                continue
            }
            guard let rule = node.rule(named: element.key) else {
                output.append(element.key, element.value)
                continue
            }
            switch rule {
            case .exclude, .elemMatch:
                continue
            case .node(let child):
                output.append(element.key, excludeValue(element.value, child, scope: scope))
            case .slice(let skip, let limit):
                output.append(element.key, Self.slice(element.value, skip: skip, limit: limit))
            case .include, .computed, .positional:
                output.append(element.key, element.value)
            }
        }
        for (name, rule) in node.children {
            if case .elemMatch(let matcher) = rule, let value = Self.firstMatchingElement(of: name, in: document, matcher: matcher) {
                output.append(name, value)
            }
        }
        return output
    }

    private func excludeValue(_ value: BSONValue, _ node: ProjectionNode, scope: ExpressionScope) -> BSONValue {
        switch value {
        case .document(let document):
            return .document((try? exclude(node, in: document, isTop: false, scope: scope)) ?? document)
        case .array(let elements):
            return .array(elements.map { element in
                switch element {
                case .document, .array: excludeValue(element, node, scope: scope)
                default: element
                }
            })
        default:
            return value
        }
    }

    // MARK: Operators

    static func slice(_ value: BSONValue, skip: Int?, limit: Int) -> BSONValue {
        guard case .array(let elements) = value else { return value }
        let count = elements.count
        guard let skip else {
            if limit >= 0 { return .array(Array(elements.prefix(limit))) }
            return .array(Array(elements.suffix(Int(min(limit.magnitude, UInt(count))))))
        }
        let start = skip >= 0 ? min(skip, count) : count - Int(min(skip.magnitude, UInt(count)))
        let end = limit >= count - start ? count : start + limit
        return .array(Array(elements[start..<end]))
    }

    /// `$elemMatch`'s result: the first matching element, as a one-element array; nil when none matches.
    private static func firstMatchingElement(of name: String, in document: BSONDocument, matcher: QueryMatcher) -> BSONValue? {
        guard case .array(let elements)? = document[name] else { return nil }
        var position: Int?
        guard matcher.matches(document, position: &position), let position, elements.indices.contains(position) else { return nil }
        return .array([elements[position]])
    }

    // MARK: Parsing

    private enum Mode {
        case inclusion, exclusion
    }

    private struct Parser {
        let flavor: Flavor
        var root = ProjectionNode()
        var idRule: IDRule = .include
        var idExplicit = false
        var mode: Mode?
        var sawSlice = false
        var sawElemMatch = false
        var sawPositional = false

        init(flavor: Flavor) {
            self.flavor = flavor
        }

        mutating func parse(_ key: String, _ value: BSONValue) throws(ServerError) {
            if key == "_id" {
                idExplicit = true
                if let flag = Self.flag(value) {
                    idRule = flag ? .include : .exclude
                } else {
                    idRule = .computed(try AggregationExpression.parse(value, in: "$project"))
                    try mark(.inclusion, path: "_id")
                }
                return
            }
            if flavor == .find, key.hasSuffix(".$") {
                let path = DocumentPath.components(String(key.dropLast(2)))
                guard !sawPositional else {
                    throw .location(31276, "Cannot specify more than one positional projection per query.")
                }
                sawPositional = true
                try mark(.inclusion, path: key)
                try insert(path[...], .positional, into: &root, full: path)
                return
            }
            if key.hasPrefix("$") {
                throw .location(16410, "FieldPath field names may not start with '$'. Consider using $getField or $setField.")
            }
            try parseValue(value, path: DocumentPath.components(key))
        }

        private mutating func parseValue(_ value: BSONValue, path: [String]) throws(ServerError) {
            let dotted = path.joined(separator: ".")
            if let flag = Self.flag(value) {
                try mark(flag ? .inclusion : .exclusion, path: dotted)
                try insert(path[...], flag ? .include : .exclude, into: &root, full: path)
                return
            }
            if case .document(let document) = value {
                guard let first = document.keys.first else {
                    throw .location(51270, "An empty sub-projection is not a valid value. Found empty object at path")
                }
                if first.hasPrefix("$") {
                    if flavor == .find, document.count == 1, try parseFindOperator(first, document.elements[0].value, path: path) {
                        return
                    }
                    if first == "$meta" { throw .unsupported("$meta") }
                } else {
                    for element in document {
                        try parseValue(element.value, path: path + DocumentPath.components(element.key))
                    }
                    return
                }
            }
            try mark(.inclusion, path: dotted)
            try insert(path[...], .computed(try AggregationExpression.parse(value, in: "$project")), into: &root, full: path)
        }

        /// `$slice` and `$elemMatch` in a find projection. False when the value is an expression after all.
        private mutating func parseFindOperator(_ name: String, _ operand: BSONValue, path: [String]) throws(ServerError) -> Bool {
            switch name {
            case "$slice":
                if let count = operand.exactInteger {
                    sawSlice = true
                    try insert(path[...], .slice(skip: nil, limit: count), into: &root, full: path)
                    return true
                }
                if case .array(let parts) = operand, parts.count == 2, let skip = parts[0].exactInteger, let limit = parts[1].exactInteger {
                    guard limit > 0 else {
                        throw .location(28724, "First argument to $slice must be an array, but is of type: int")
                    }
                    sawSlice = true
                    try insert(path[...], .slice(skip: skip, limit: limit), into: &root, full: path)
                    return true
                }
                if case .array = operand { return false }
                throw .location(28667, "Invalid $slice syntax. The given syntax { $slice: \(ServerText.value(operand)) } did not match the find() syntax because :: Location31273: $slice only supports numbers and [skip, limit] arrays")
            case "$elemMatch":
                guard path.count == 1 else { throw .location(31275, "Cannot use $elemMatch projection on a nested field.") }
                guard case .document = operand else { throw .badValue("elemMatch: Invalid argument, object required, but got \(ServerText.typeName(operand))") }
                sawElemMatch = true
                let matcher = try QueryMatcher([path[0]: .document(["$elemMatch": operand])])
                try insert(path[...], .elemMatch(matcher), into: &root, full: path)
                return true
            default:
                return false
            }
        }

        private mutating func mark(_ newMode: Mode, path: String) throws(ServerError) {
            switch (mode, newMode) {
            case (.inclusion?, .exclusion):
                throw .location(31254, "Cannot do exclusion on field \(path) in inclusion projection")
            case (.exclusion?, .inclusion):
                throw .location(31253, "Cannot do inclusion on field \(path) in exclusion projection")
            default:
                mode = newMode
            }
        }

        private func insert(_ path: ArraySlice<String>, _ rule: ProjectionRule, into node: inout ProjectionNode, full: [String]) throws(ServerError) {
            let name = path[path.startIndex]
            let rest = path.dropFirst()
            if rest.isEmpty {
                guard node.rule(named: name) == nil else { throw .location(31250, "Path collision at \(full.joined(separator: "."))") }
                node.children.append((name, rule))
                return
            }
            if let index = node.children.firstIndex(where: { $0.name == name }) {
                guard case .node(var child) = node.children[index].rule else {
                    throw .location(31249, "Path collision at \(full.joined(separator: ".")) remaining portion \(rest.joined(separator: "."))")
                }
                try insert(rest, rule, into: &child, full: full)
                node.children[index].rule = .node(child)
            } else {
                var child = ProjectionNode()
                try insert(rest, rule, into: &child, full: full)
                node.children.append((name, .node(child)))
            }
        }

        /// A number or boolean as an inclusion (true) or exclusion (false) flag; nil for anything else.
        private static func flag(_ value: BSONValue) -> Bool? {
            switch value {
            case .bool(let bool): bool
            case .int32, .int64, .double, .decimal128: !BSONArithmetic.isZero(value)
            default: nil
            }
        }
    }
}

/// A level of a parsed projection: its fields in the projection's order.
struct ProjectionNode: Sendable {
    var children: [(name: String, rule: ProjectionRule)] = []

    func rule(named name: String) -> ProjectionRule? {
        children.first { $0.name == name }?.rule
    }

    var hasComputedFields: Bool {
        children.contains { child in
            switch child.rule {
            case .computed: true
            case .node(let node): node.hasComputedFields
            default: false
            }
        }
    }
}

indirect enum ProjectionRule: Sendable {
    case include
    case exclude
    case computed(AggregationExpression)
    case node(ProjectionNode)
    case slice(skip: Int?, limit: Int)
    case elemMatch(QueryMatcher)
    case positional
}
