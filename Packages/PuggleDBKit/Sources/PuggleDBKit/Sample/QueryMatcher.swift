import Foundation

/// A query filter, parsed once and then matched against documents with MongoDB's semantics.
///
/// Supported: implicit equality (documents and arrays compare whole, in field order), `$eq` `$ne` `$gt` `$gte` `$lt`
/// `$lte` `$in` `$nin` `$exists` `$type` (names, numbers, "number", arrays of them) `$regex`/`$options` and regex
/// literals, `$not`, `$and` `$or` `$nor`, `$all`, `$size`, `$elemMatch` (on values or documents), `$mod`,
/// `$comment` and `$jsonSchema` (`JSONSchema`, at the top level and inside `$and`, `$or`, `$nor` and `$elemMatch` as
/// MongoDB allows it), and `$expr` (`AggregationExpression`; one that fails to evaluate doesn't match, where MongoDB
/// fails the query). Dotted paths go through arrays as MongoDB's do: `{ "items.sku": "A" }` matches when any element
/// of `items` has that sku, `{ tags: "x" }` matches when `tags` is `"x"` or an array holding it (or equal to it), and
/// `{ field: null }` also matches documents without the field. Numbers compare by value across types.
///
/// Operators the sample server can't run (`$where`, `$text`, geospatial and bitwise operators) make `init`
/// throw a BadValue error, as do malformed filters, with MongoDB's own messages.
public struct QueryMatcher: Sendable {
    let root: MatchNode

    /// Parses a filter. Throws `ServerError` with MongoDB's code and message when the filter is invalid or uses an
    /// operator the sample server doesn't support.
    public init(_ filter: BSONDocument) throws(ServerError) {
        root = try Self.parseFilter(filter)
    }

    /// Whether the document matches the filter.
    public func matches(_ document: BSONDocument) -> Bool {
        var position: Int?
        return root.matches(document, position: &position)
    }

    /// Whether the document matches, and where: the position in the first array that a matching condition went
    /// through, which the positional `$` operator of updates and projections uses (nil when no array was involved).
    func matches(_ document: BSONDocument, position: inout Int?) -> Bool {
        root.matches(document, position: &position)
    }

    // MARK: Parsing

    /// Top-level operators that exist in MongoDB but that the sample server doesn't run.
    private static let unsupportedTopLevel: Set<String> = ["$where", "$text", "$sampleRate", "$alwaysTrue", "$alwaysFalse"]

    /// Field operators that exist in MongoDB but that the sample server doesn't run.
    private static let unsupportedFieldOperators: Set<String> = [
        "$geoWithin", "$geoIntersects", "$near", "$nearSphere", "$within", "$box", "$center", "$centerSphere", "$polygon",
        "$geometry", "$maxDistance", "$minDistance", "$bitsAllSet", "$bitsAnySet", "$bitsAllClear", "$bitsAnyClear",
        "$_internalSchemaType", "$expr", "$text",
    ]

    static func parseFilter(_ filter: BSONDocument) throws(ServerError) -> MatchNode {
        var nodes: [MatchNode] = []
        for element in filter {
            let key = element.key
            if key.hasPrefix("$") {
                switch key {
                case "$and", "$or", "$nor":
                    let name = String(key)
                    guard case .array(let entries) = element.value, !entries.isEmpty else {
                        throw .badValue("\(name) argument must be a non-empty array")
                    }
                    var children: [MatchNode] = []
                    for entry in entries {
                        guard case .document(let document) = entry else { throw .badValue("\(name) argument's entries must be objects") }
                        children.append(try parseFilter(document))
                    }
                    switch key {
                    case "$and": nodes.append(.and(children))
                    case "$or": nodes.append(.or(children))
                    default: nodes.append(.nor(children))
                    }
                case "$comment":
                    continue
                case "$jsonSchema":
                    nodes.append(.schema(try JSONSchema(element.value)))
                case "$expr":
                    nodes.append(.expr(try AggregationExpression.parse(element.value, in: "")))
                default:
                    if unsupportedTopLevel.contains(key) { throw .unsupported(key) }
                    throw .badValue("unknown top level operator: \(key). If you have a field name that starts with a '$' symbol, consider using $getField or $setField.")
                }
            } else {
                nodes.append(try parseField(DocumentPath.components(key), element.value))
            }
        }
        return nodes.count == 1 ? nodes[0] : .and(nodes)
    }

    /// One field's condition: an operator document, a regex literal, or a value it must equal.
    static func parseField(_ path: [String], _ value: BSONValue) throws(ServerError) -> MatchNode {
        if case .document(let document) = value, isOperatorDocument(document) {
            return .path(path, try parseOperators(document))
        }
        if case .regex(let regex) = value {
            return .path(path, .regex(try CompiledRegex(regex)))
        }
        try checkComparable(value)
        return .path(path, .equal(value))
    }

    /// Whether a field's value is a document of operators (`{ $gt: 1 }`) rather than one to compare with. DBRefs
    /// (`{ $ref, $id }`) are documents to compare with.
    static func isOperatorDocument(_ document: BSONDocument) -> Bool {
        guard let first = document.keys.first, first.hasPrefix("$") else { return false }
        return !["$ref", "$id", "$db"].contains(first)
    }

    private static func checkComparable(_ value: BSONValue) throws(ServerError) {
        if case .undefined = value { throw .badValue("cannot compare to undefined") }
    }

    static func parseOperators(_ document: BSONDocument) throws(ServerError) -> PathCondition {
        var conditions: [PathCondition] = []
        var regexPattern: BSONValue?
        var regexOptions: String?
        for element in document {
            let operand = element.value
            switch element.key {
            case "$eq":
                try checkComparable(operand)
                conditions.append(.equal(operand))
            case "$ne":
                try checkComparable(operand)
                if case .regex = operand { throw .badValue("Can't have regex as arg to $ne.") }
                conditions.append(.not(.equal(operand)))
            case "$gt", "$gte", "$lt", "$lte":
                try checkComparable(operand)
                if case .regex = operand { throw .badValue("Can't have RegEx as arg to predicate over field.") }
                let comparison: Comparison = switch element.key {
                case "$gt": .greaterThan
                case "$gte": .greaterThanOrEqual
                case "$lt": .lessThan
                default: .lessThanOrEqual
                }
                conditions.append(.compare(comparison, operand))
            case "$in", "$nin":
                guard case .array(let values) = operand else { throw .badValue("\(element.key) needs an array") }
                let condition = PathCondition.oneOf(try values.map { value throws(ServerError) in try InValue(value) })
                conditions.append(element.key == "$in" ? condition : .not(condition))
            case "$exists":
                conditions.append(.exists(operand.isTruthyQueryFlag))
            case "$type":
                conditions.append(.type(try parseTypes(operand)))
            case "$regex":
                regexPattern = operand
            case "$options":
                guard case .string(let options) = operand else { throw .badValue("$options has to be a string") }
                regexOptions = options
            case "$not":
                switch operand {
                case .regex(let regex):
                    conditions.append(.not(.regex(try CompiledRegex(regex))))
                case .document(let inner):
                    guard !inner.isEmpty else { throw .badValue("$not argument must be a non-empty object") }
                    guard let first = inner.keys.first, first.hasPrefix("$") else { throw .badValue("unknown operator: \(inner.keys[0])") }
                    conditions.append(.not(try parseOperators(inner)))
                default:
                    throw .badValue("$not argument must be a regex or an object")
                }
            case "$size":
                conditions.append(.size(try parseSize(operand)))
            case "$all":
                guard case .array(let values) = operand else { throw .badValue("$all needs an array") }
                var parts: [PathCondition] = []
                for value in values {
                    switch value {
                    case .regex(let regex):
                        parts.append(.regex(try CompiledRegex(regex)))
                    case .document(let inner) where inner.keys.first == "$elemMatch":
                        guard inner.count == 1, case .document(let spec) = inner.elements[0].value else {
                            throw .badValue("$all/$elemMatch has to be consistent")
                        }
                        parts.append(try parseElemMatch(spec))
                    default:
                        try checkComparable(value)
                        parts.append(.equal(value))
                    }
                }
                conditions.append(.all(parts))
            case "$elemMatch":
                guard case .document(let spec) = operand else { throw .badValue("$elemMatch needs an Object") }
                conditions.append(try parseElemMatch(spec))
            case "$mod":
                conditions.append(try parseMod(operand))
            case "$where":
                throw .badValue("$where cannot be applied to a field")
            default:
                if unsupportedFieldOperators.contains(element.key) { throw .unsupported(element.key) }
                throw .badValue("unknown operator: \(element.key)")
            }
        }
        if let regexPattern {
            conditions.append(.regex(try CompiledRegex(pattern: regexPattern, options: regexOptions)))
        } else if regexOptions != nil {
            throw .badValue("$options needs a $regex")
        }
        return conditions.count == 1 ? conditions[0] : .and(conditions)
    }

    private static func parseElemMatch(_ spec: BSONDocument) throws(ServerError) -> PathCondition {
        let logical: Set<String> = ["$and", "$or", "$nor", "$where", "$expr", "$text", "$comment", "$jsonSchema"]
        if spec.keys.contains("$expr") { throw .badValue("$expr can only be applied to the top-level document") }
        if let first = spec.keys.first, first.hasPrefix("$"), !logical.contains(first) {
            return .elemMatchValue(try parseOperators(spec))
        }
        return .elemMatchDocument(try parseFilter(spec))
    }

    private static func parseSize(_ operand: BSONValue) throws(ServerError) -> Int {
        let text = ServerText.value(operand)
        guard operand.isNumber, let number = NumericValue(operand) else {
            throw .badValue("Failed to parse $size. Expected a number in: $size: \(text)")
        }
        let double = number.doubleValue
        guard double == double.rounded(), double.isFinite else {
            throw .badValue("Failed to parse $size. Expected an integer: $size: \(text)")
        }
        guard double >= 0 else { throw .badValue("Failed to parse $size. Expected a non-negative number in: $size: \(text)") }
        return Int(min(double, Double(Int32.max)))
    }

    private static func parseMod(_ operand: BSONValue) throws(ServerError) -> PathCondition {
        guard case .array(let parts) = operand else { throw .badValue("malformed mod, needs to be an array") }
        guard parts.count >= 2 else { throw .badValue("malformed mod, not enough elements") }
        guard parts.count == 2 else { throw .badValue("malformed mod, too many elements") }
        guard let divisor = NumericValue(parts[0]) else { throw .badValue("malformed mod, divisor not a number") }
        guard let remainder = NumericValue(parts[1]) else { throw .badValue("malformed mod, remainder not a number") }
        guard let divisorValue = truncatedInteger(divisor), let remainderValue = truncatedInteger(remainder) else {
            throw .badValue("malformed mod, divisor value is invalid :: caused by :: Out of bounds coercing to integral value")
        }
        guard divisorValue != 0 else { throw .badValue("divisor cannot be 0") }
        return .mod(divisor: divisorValue, remainder: remainderValue)
    }

    static func truncatedInteger(_ number: NumericValue) -> Int64? {
        switch number {
        case .integer(let integer): return integer
        case .double(let double):
            guard double.isFinite, double > -9_223_372_036_854_775_808.0, double < 9_223_372_036_854_775_808.0 else { return nil }
            return Int64(double.rounded(.towardZero))
        }
    }

    private static func parseTypes(_ operand: BSONValue) throws(ServerError) -> [TypeMatch] {
        if case .array(let entries) = operand {
            return try entries.map { entry throws(ServerError) in try parseType(entry) }
        }
        return [try parseType(operand)]
    }

    private static func parseType(_ operand: BSONValue) throws(ServerError) -> TypeMatch {
        switch operand {
        case .string(let name):
            if name == "number" { return .number }
            if name == "missing" {
                throw .badValue("'missing' is not a legal type name. To query for non-existence of a field, use {$exists:false}.")
            }
            guard let type = BSONType.allCases.first(where: { $0.queryAlias == name }) else {
                throw .badValue("Unknown type name alias: \(name)")
            }
            return .type(type)
        default:
            guard let number = NumericValue(operand), let code = truncatedInteger(number) else {
                throw .typeMismatch("type must be represented as a number or a string")
            }
            switch code {
            case -1: return .type(.minKey)
            case 127: return .type(.maxKey)
            default:
                guard let raw = UInt8(exactly: code), let type = BSONType(rawValue: raw), type != .minKey else {
                    throw .badValue("Invalid numerical type code: \(code)")
                }
                return .type(type)
            }
        }
    }
}

// MARK: - The parsed filter

/// A node of a parsed filter: a logical operator, one path's condition, or a `$jsonSchema` the whole document must
/// pass.
indirect enum MatchNode: Sendable {
    case and([MatchNode])
    case or([MatchNode])
    case nor([MatchNode])
    case path([String], PathCondition)
    case schema(JSONSchema)
    /// `$expr`: an aggregation expression that must be true. Its `$$NOW` is the pipeline's time in a `$match`, and the
    /// current time in a find.
    case expr(AggregationExpression)

    func matches(_ document: BSONDocument, position: inout Int?) -> Bool {
        switch self {
        case .and(let children):
            for child in children where !child.matches(document, position: &position) { return false }
            return true
        case .or(let children):
            for child in children {
                var childPosition: Int?
                if child.matches(document, position: &childPosition) {
                    if childPosition != nil { position = childPosition }
                    return true
                }
            }
            return false
        case .nor(let children):
            var ignored: Int?
            return !children.contains { $0.matches(document, position: &ignored) }
        case .path(let path, let condition):
            var candidates = CandidateSet(path: path, document: document)
            return condition.matches(&candidates, position: &position)
        case .schema(let schema):
            return schema.matches(.document(document))
        case .expr(let expression):
            let scope = ExpressionScope(document, now: AggregationVariables.now ?? BSONDate(Date()))
            return ((try? expression.evaluate(scope)) ?? nil).isTruthyExpressionValue
        }
    }

    /// The paths this filter compares for equality at its top level (directly or inside `$and`), with their values:
    /// what an upsert copies into the document it inserts.
    var equalityFields: [(path: [String], value: BSONValue)] {
        switch self {
        case .and(let children):
            return children.flatMap(\.equalityFields)
        case .path(let path, let condition):
            return condition.equalityValues.map { (path, $0) }
        case .or(let children) where children.count == 1:
            return children[0].equalityFields
        default:
            return []
        }
    }
}

/// The values a path reaches in one document, computed once for all of the path's operators.
struct CandidateSet {
    let path: [String]
    let document: BSONDocument
    /// Candidates of a single value already in hand (inside `$elemMatch` on values): no path to follow.
    private var fixedValue: BSONValue??
    private var expandedCache: [PathCandidate]?
    private var unexpandedCache: [PathCandidate]?

    init(path: [String], document: BSONDocument) {
        self.path = path
        self.document = document
    }

    init(value: BSONValue) {
        path = []
        document = [:]
        fixedValue = .some(value)
    }

    /// With arrays at the end of the path expanded into their elements (then the array itself).
    mutating func expanded() -> [PathCandidate] {
        if let fixedValue { return [PathCandidate(value: fixedValue, arrayIndex: nil)] }
        if let expandedCache { return expandedCache }
        let computed = DocumentPath.candidates(path, in: document, expandingLeafArrays: true)
        expandedCache = computed
        return computed
    }

    /// With arrays at the end of the path left whole.
    mutating func unexpanded() -> [PathCandidate] {
        if let fixedValue { return [PathCandidate(value: fixedValue, arrayIndex: nil)] }
        if let unexpandedCache { return unexpandedCache }
        let computed = DocumentPath.candidates(path, in: document, expandingLeafArrays: false)
        unexpandedCache = computed
        return computed
    }
}

enum Comparison: Sendable {
    case greaterThan, greaterThanOrEqual, lessThan, lessThanOrEqual
}

enum TypeMatch: Sendable {
    case number
    case type(BSONType)

    func matches(_ value: BSONValue) -> Bool {
        switch self {
        case .number: value.isNumber
        case .type(let type): value.type == type
        }
    }
}

/// One `$in` value: matched by equality, or as a regular expression.
struct InValue: Sendable {
    let value: BSONValue
    let regex: CompiledRegex?

    init(_ value: BSONValue) throws(ServerError) {
        self.value = value
        if case .regex(let regex) = value {
            self.regex = try CompiledRegex(regex)
        } else {
            if case .document(let document) = value, QueryMatcher.isOperatorDocument(document) {
                throw .badValue("cannot nest $ under $in")
            }
            if case .undefined = value { throw .badValue("InMatchExpression equality cannot be undefined") }
            regex = nil
        }
    }
}

/// A condition on the values one path reaches.
indirect enum PathCondition: Sendable {
    case and([PathCondition])
    case not(PathCondition)
    case equal(BSONValue)
    case compare(Comparison, BSONValue)
    case oneOf([InValue])
    case exists(Bool)
    case type([TypeMatch])
    case regex(CompiledRegex)
    case size(Int)
    case all([PathCondition])
    case elemMatchValue(PathCondition)
    case elemMatchDocument(MatchNode)
    case mod(divisor: Int64, remainder: Int64)

    /// The values an upsert takes from this condition: implicit equality and `$eq`.
    var equalityValues: [BSONValue] {
        switch self {
        case .equal(let value): [value]
        case .and(let conditions): conditions.flatMap(\.equalityValues)
        default: []
        }
    }

    func matches(_ candidates: inout CandidateSet, position: inout Int?) -> Bool {
        switch self {
        case .and(let conditions):
            for condition in conditions where !condition.matches(&candidates, position: &position) { return false }
            return true
        case .not(let condition):
            var ignored: Int?
            return !condition.matches(&candidates, position: &ignored)
        case .all(let conditions):
            guard !conditions.isEmpty else { return false }
            for condition in conditions where !condition.matches(&candidates, position: &position) { return false }
            return true
        case .exists(let exists):
            let found = candidates.expanded().contains { $0.value != nil }
            return found == exists
        case .size(let size):
            return firstMatch(in: candidates.unexpanded(), position: &position) { value in
                if case .array(let elements)? = value { return elements.count == size }
                return false
            }
        case .elemMatchValue(let condition):
            return elementMatch(in: candidates.unexpanded(), position: &position) { element in
                var single = CandidateSet(value: element)
                var ignored: Int?
                return condition.matches(&single, position: &ignored)
            }
        case .elemMatchDocument(let node):
            return elementMatch(in: candidates.unexpanded(), position: &position) { element in
                let document: BSONDocument
                switch element {
                case .document(let inner): document = inner
                case .array(let elements):
                    document = BSONDocument(elements: elements.enumerated().map { BSONElement(key: String($0.offset), value: $0.element) })
                default: return false
                }
                var ignored: Int?
                return node.matches(document, position: &ignored)
            }
        default:
            return firstMatch(in: candidates.expanded(), position: &position) { matchesValue($0) }
        }
    }

    private func firstMatch(in candidates: [PathCandidate], position: inout Int?, _ predicate: (BSONValue?) -> Bool) -> Bool {
        for candidate in candidates where predicate(candidate.value) {
            if let index = candidate.arrayIndex { position = index }
            return true
        }
        return false
    }

    /// Whether some array the path reaches has an element passing `predicate`.
    private func elementMatch(in candidates: [PathCandidate], position: inout Int?, _ predicate: (BSONValue) -> Bool) -> Bool {
        for candidate in candidates {
            guard case .array(let elements)? = candidate.value else { continue }
            if let index = elements.firstIndex(where: predicate) {
                position = candidate.arrayIndex ?? index
                return true
            }
        }
        return false
    }

    /// The leaf conditions, applied to one value the path reaches (nil: missing).
    private func matchesValue(_ value: BSONValue?) -> Bool {
        switch self {
        case .equal(let expected):
            return Self.equals(value, expected)
        case .compare(let comparison, let bound):
            return Self.compare(value, comparison, bound)
        case .oneOf(let values):
            return values.contains { entry in
                if let regex = entry.regex { return regex.matches(value) }
                return Self.equals(value, entry.value)
            }
        case .type(let types):
            guard let value else { return false }
            return types.contains { $0.matches(value) }
        case .regex(let regex):
            return regex.matches(value)
        case .mod(let divisor, let remainder):
            guard let value, value.isNumber, let number = NumericValue(value), let integer = QueryMatcher.truncatedInteger(number) else {
                return false
            }
            return integer.remainderReportingOverflow(dividingBy: divisor).partialValue == remainder
        default:
            return false
        }
    }

    /// Equality as the query language has it: null also matches a missing field.
    static func equals(_ value: BSONValue?, _ expected: BSONValue) -> Bool {
        guard let value else {
            if case .null = expected { return true }
            return false
        }
        return value.canonicalTypeRank == expected.canonicalTypeRank && BSONValue.compare(value, expected) == .orderedSame
    }

    /// `$gt`, `$gte`, `$lt` and `$lte`: only values of the bound's type compare, except that MinKey and MaxKey bound
    /// everything (missing fields too), null bounds include missing fields, and NaN is only equal to NaN.
    static func compare(_ value: BSONValue?, _ comparison: Comparison, _ bound: BSONValue) -> Bool {
        let inclusive = comparison == .greaterThanOrEqual || comparison == .lessThanOrEqual
        let upward = comparison == .greaterThan || comparison == .greaterThanOrEqual
        let rank = value?.canonicalTypeRank
        switch bound {
        case .minKey where rank != bound.canonicalTypeRank:
            return upward
        case .maxKey where rank != bound.canonicalTypeRank:
            return !upward
        case .null:
            return rank == nil || rank == bound.canonicalTypeRank ? inclusive : false
        default:
            break
        }
        guard let value, rank == bound.canonicalTypeRank else { return false }
        if value.isNumber, isNaN(value) || isNaN(bound) {
            return inclusive && isNaN(value) && isNaN(bound)
        }
        switch (comparison, BSONValue.compare(value, bound)) {
        case (.greaterThan, .orderedDescending), (.lessThan, .orderedAscending): return true
        case (.greaterThanOrEqual, .orderedDescending), (.greaterThanOrEqual, .orderedSame): return true
        case (.lessThanOrEqual, .orderedAscending), (.lessThanOrEqual, .orderedSame): return true
        default: return false
        }
    }

    private static func isNaN(_ value: BSONValue) -> Bool {
        if case .double(let double)? = NumericValue(value) { return double.isNaN }
        return false
    }
}

// MARK: - Regular expressions

/// A MongoDB regular expression compiled for matching. Patterns run on the system's engine rather than MongoDB's, which agrees on
/// everything but the rarest constructs. Options: i (case-insensitive), m (multiline anchors), s (dot matches
/// newlines), x (extended), u (accepted; always Unicode).
struct CompiledRegex: Sendable {
    let source: BSONRegex
    private let expression: NSRegularExpression

    init(_ regex: BSONRegex) throws(ServerError) {
        try self.init(pattern: regex.pattern, options: regex.options)
    }

    init(pattern operand: BSONValue, options extraOptions: String?) throws(ServerError) {
        switch operand {
        case .string(let pattern):
            try self.init(pattern: pattern, options: extraOptions ?? "")
        case .regex(let regex):
            if let extraOptions, !extraOptions.isEmpty, !regex.options.isEmpty {
                throw .location(51075, "options set in both $regex and $options")
            }
            try self.init(pattern: regex.pattern, options: regex.options + (extraOptions ?? ""))
        default:
            throw .badValue("$regex has to be a string")
        }
    }

    init(pattern: String, options: String) throws(ServerError) {
        var flags: NSRegularExpression.Options = []
        for option in options {
            switch option {
            case "i": flags.insert(.caseInsensitive)
            case "m": flags.insert(.anchorsMatchLines)
            case "s": flags.insert(.dotMatchesLineSeparators)
            case "x": flags.insert(.allowCommentsAndWhitespace)
            case "u", "l": break
            default: throw .location(51108, "invalid flag in regex options: \(option)")
            }
        }
        guard !pattern.utf8.contains(0) else { throw .location(51109, "Regular expression cannot contain an embedded null byte") }
        do {
            expression = try NSRegularExpression(pattern: pattern, options: flags)
        } catch {
            throw .location(51091, "Regular expression is invalid: \(error.localizedDescription)")
        }
        source = BSONRegex(pattern: pattern, options: options)
    }

    /// Strings and symbols match by the pattern; a stored regular expression matches when it's the same one.
    func matches(_ value: BSONValue?) -> Bool {
        switch value {
        case .string(let string)?, .symbol(let string)?:
            return matches(string)
        case .regex(let regex)?:
            return regex == source
        default:
            return false
        }
    }

    func matches(_ string: String) -> Bool {
        expression.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) != nil
    }
}

extension BSONValue {
    /// How `$exists`, `upsert`, `multi` and similar flags read a value: false, 0 and null are false; anything else true.
    var isTruthyQueryFlag: Bool {
        switch self {
        case .bool(let bool): bool
        case .int32(let int): int != 0
        case .int64(let int): int != 0
        case .double(let double): double != 0
        case .decimal128(let decimal): (Double(decimal.description) ?? 1) != 0
        case .null, .undefined: false
        default: true
        }
    }
}
