import Foundation

/// An update, parsed once and applied to each matched document with MongoDB's semantics.
///
/// - A replacement document replaces the whole document but keeps its `_id` (changing it fails with ImmutableField).
/// - Operators: `$set`, `$unset`, `$setOnInsert`, `$inc`, `$mul`, `$min`, `$max`, `$rename`, `$currentDate` (date or
///   timestamp), `$push` (with `$each`, `$position`, `$slice`, `$sort`), `$addToSet` (with `$each`), `$pull` (a value or
///   a condition), `$pullAll` and `$pop`. Paths may be dotted, name array positions (`"items.0.qty"`, padding a short
///   array with nulls), or use `$` (the position the query matched), `$[]` (every element) and `$[name]` (elements
///   matching `arrayFilters`). Fields are updated in the order of their names, as MongoDB 5.0 and later do.
/// - A pipeline of `$addFields`/`$set`, `$project`, `$unset`, `$replaceRoot` and `$replaceWith` stages.
///
/// Errors (an unknown operator, conflicting paths, changing `_id`, `$inc` on a string, …) carry MongoDB's codes and
/// messages.
public struct UpdateApplier: Sendable {
    enum Kind: Sendable {
        case replacement(BSONDocument)
        case operators([UpdateOperation])
        case pipeline(AggregationPipeline)
    }

    let kind: Kind
    let arrayFilters: [String: MatchNode]

    /// Parses a replacement document or a document of update operators.
    public init(_ update: BSONDocument) throws(ServerError) {
        try self.init(update: .document(update), arrayFilters: nil)
    }

    /// Parses an update statement's `u`: a document (replacement or operators) or an array (a pipeline).
    init(update: BSONValue, arrayFilters filters: [BSONValue]?) throws(ServerError) {
        switch update {
        case .document(let document):
            if let first = document.keys.first, first.hasPrefix("$") {
                kind = .operators(try Self.parseOperators(document))
            } else {
                if let dollar = document.keys.first(where: { $0.hasPrefix("$") }) {
                    throw ServerError(code: 52, codeName: "DollarPrefixedFieldName", message: "The dollar ($) prefixed field '\(dollar)' in '\(dollar)' is not allowed in the context of an update's replacement document. Consider using an aggregation pipeline with $replaceWith.")
                }
                kind = .replacement(document)
            }
        case .array(let stages):
            var parsed: [BSONDocument] = []
            for stage in stages {
                guard case .document(let document) = stage else {
                    throw .failedToParse("Each element of the 'pipeline' array must be an object")
                }
                let name = document.keys.first ?? ""
                guard ["$addFields", "$set", "$project", "$unset", "$replaceRoot", "$replaceWith"].contains(name) else {
                    throw .invalidOptions("\(name) is not allowed to be used within an update")
                }
                parsed.append(document)
            }
            kind = .pipeline(try AggregationPipeline(parsed))
        default:
            throw .failedToParse("Update argument must be either an object or an array")
        }
        if case .pipeline = kind, !(filters ?? []).isEmpty {
            throw .failedToParse("arrayFilters may not be specified for pipeline-style updates")
        }
        arrayFilters = try Self.parseArrayFilters(filters ?? [], kind: kind, update: update)
    }

    var isReplacement: Bool {
        if case .replacement = kind { return true }
        return false
    }

    // MARK: Applying

    /// The updated document. `$currentDate` uses the current time.
    public func apply(to document: BSONDocument) throws(ServerError) -> BSONDocument {
        let now = Date()
        return try apply(to: document, position: nil, isInsert: false, now: BSONDate(now),
                         timestamp: BSONTimestamp(seconds: UInt32(clamping: Int64(now.timeIntervalSince1970)), increment: 1))
    }

    /// - Parameters:
    ///   - position: where the query matched, for the positional `$`.
    ///   - isInsert: an upsert's insert, which applies `$setOnInsert` too.
    func apply(to document: BSONDocument, position: Int?, isInsert: Bool, now: BSONDate, timestamp: BSONTimestamp) throws(ServerError) -> BSONDocument {
        let originalID = document["_id"]
        var updated: BSONDocument
        switch kind {
        case .replacement(let replacement):
            if let originalID, let newID = replacement["_id"], !newID.isEquivalent(to: originalID) {
                throw .immutableField("After applying the update, the (immutable) field '_id' was found to have been altered to _id: \(ServerText.value(newID))")
            }
            updated = replacement
            if let originalID, replacement["_id"] == nil { updated = BSONDocument(elements: [BSONElement(key: "_id", value: originalID)] + replacement.elements) }
        case .operators(let operations):
            var context = UpdateContext(position: position, arrayFilters: arrayFilters, now: now, timestamp: timestamp,
                                        documentID: originalID)
            updated = document
            for operation in operations {
                if case .setOnInsert = operation.action, !isInsert { continue }
                updated = try operation.apply(to: updated, context: &context)
            }
        case .pipeline(let pipeline):
            let context = AggregationContext(now: now, seed: 0) { _ throws(ServerError) in [] }
            guard let result = try pipeline.run([document], context: context).first else { return document }
            if let originalID, result["_id"].map({ !$0.isEquivalent(to: originalID) }) ?? true {
                throw .immutableField("After applying the update, the (immutable) field '_id' was found to have been altered to _id: \(result["_id"].map(ServerText.value) ?? "missing")")
            }
            updated = result
        }
        if let originalID, let newID = updated["_id"], !newID.isEquivalent(to: originalID) {
            throw .immutableField("Performing an update on the path '_id' would modify the immutable field '_id'")
        }
        if originalID != nil, updated["_id"] == nil {
            throw .immutableField("Performing an update on the path '_id' would modify the immutable field '_id'")
        }
        return Self.movingIDToFront(updated)
    }

    static func movingIDToFront(_ document: BSONDocument) -> BSONDocument {
        guard let index = document.elements.firstIndex(where: { $0.key == "_id" }), index > 0 else { return document }
        var elements = document.elements
        let id = elements.remove(at: index)
        elements.insert(id, at: 0)
        return BSONDocument(elements: elements)
    }

    /// The document an upsert inserts when nothing matched: for operators and pipelines, the filter's equality
    /// conditions (`{ a: 1 }`, `{ a: { $eq: 1 } }`, inside `$and` too) with the update applied, `$setOnInsert`
    /// included; for a replacement, the replacement with the filter's `_id` when it names one. Without an `_id`, the
    /// caller adds one.
    func upsertDocument(filter: QueryMatcher, now: BSONDate, timestamp: BSONTimestamp) throws(ServerError) -> BSONDocument {
        let equalities = filter.root.equalityFields
        if case .replacement(let replacement) = kind {
            if replacement["_id"] == nil, let id = equalities.first(where: { $0.path == ["_id"] })?.value {
                return BSONDocument(elements: [BSONElement(key: "_id", value: id)] + replacement.elements)
            }
            return Self.movingIDToFront(replacement)
        }
        var seed = BSONDocument()
        for (path, value) in equalities where !path.contains(where: { $0.hasPrefix("$") }) {
            if case .regex = value { continue }
            seed = seed.settingPath(path, to: value)
        }
        seed = Self.movingIDToFront(seed)
        switch kind {
        case .operators(let operations):
            var context = UpdateContext(position: nil, arrayFilters: arrayFilters, now: now, timestamp: timestamp, documentID: seed["_id"])
            var document = seed
            for operation in operations {
                document = try operation.apply(to: document, context: &context)
            }
            if let id = seed["_id"], let newID = document["_id"], !newID.isEquivalent(to: id) {
                throw .immutableField("Performing an update on the path '_id' would modify the immutable field '_id'")
            }
            return Self.movingIDToFront(document)
        case .pipeline:
            return try apply(to: seed, position: nil, isInsert: true, now: now, timestamp: timestamp)
        case .replacement:
            return seed
        }
    }

    // MARK: Parsing

    private static let operatorNames: Set<String> = [
        "$set", "$unset", "$setOnInsert", "$inc", "$mul", "$min", "$max", "$rename", "$currentDate", "$push",
        "$addToSet", "$pull", "$pullAll", "$pop", "$bit",
    ]

    private static func parseOperators(_ document: BSONDocument) throws(ServerError) -> [UpdateOperation] {
        var operations: [UpdateOperation] = []
        for element in document {
            let name = element.key
            guard operatorNames.contains(name) else {
                throw .failedToParse("Unknown modifier: \(name). Expected a valid update modifier or pipeline-style update specified as an array")
            }
            if name == "$bit" { throw .unsupported("$bit") }
            guard case .document(let fields) = element.value else {
                throw .failedToParse("Modifiers operate on fields but we found type \(element.value.type.queryAlias) instead. For example: {$mod: {<field>: ...}} not {\(name): \(ServerText.value(element.value))}")
            }
            for field in fields {
                let path = DocumentPath.components(field.key)
                if path.contains(where: \.isEmpty) {
                    throw ServerError(code: 56, codeName: "EmptyFieldName", message: "An update path '\(field.key)' contains an empty field name, which is not allowed.")
                }
                operations.append(UpdateOperation(path: path, action: try parseAction(name, field.key, field.value)))
            }
        }
        try checkConflicts(operations)
        return operations.sorted { UpdateOperation.pathPrecedes($0.sortPath, $1.sortPath) }
    }

    private static func parseAction(_ name: String, _ field: String, _ value: BSONValue) throws(ServerError) -> UpdateOperation.Action {
        switch name {
        case "$set": return .set(value)
        case "$setOnInsert": return .setOnInsert(value)
        case "$unset": return .unset
        case "$inc", "$mul":
            guard value.isNumber else {
                throw .typeMismatch("Cannot \(name == "$inc" ? "increment" : "multiply") with non-numeric argument: {\(field): \(ServerText.value(value))}")
            }
            return name == "$inc" ? .inc(value) : .mul(value)
        case "$min": return .min(value)
        case "$max": return .max(value)
        case "$currentDate":
            switch value {
            case .bool: return .currentDate(isTimestamp: false)
            case .document(let specification):
                if case .string(let type)? = specification["$type"], specification.count == 1, type == "date" || type == "timestamp" {
                    return .currentDate(isTimestamp: type == "timestamp")
                }
                throw .badValue("The '$type' string field is required to be 'date' or 'timestamp': {$currentDate: {field : {$type: 'date'}}}")
            default:
                throw .badValue("\(ServerText.value(value)) is not valid type for $currentDate. Please use a boolean ('true') or a $type expression ({$type: 'timestamp/date'}).")
            }
        case "$rename":
            guard case .string(let target) = value else {
                throw .badValue("The 'to' field for $rename must be a string: \(field): \(ServerText.value(value))")
            }
            let source = DocumentPath.components(field)
            let destination = DocumentPath.components(target)
            if source.contains(where: { $0.hasPrefix("$") }) { throw .badValue("The source field for $rename may not be dynamic: \(field)") }
            if destination.contains(where: { $0.hasPrefix("$") }) { throw .badValue("The destination field for $rename may not be dynamic: \(target)") }
            if UpdateOperation.isPrefix(source, of: destination) || UpdateOperation.isPrefix(destination, of: source) {
                throw .badValue("The source and target field for $rename must not be on the same path: \(field): \(ServerText.value(value))")
            }
            return .rename(to: destination)
        case "$push":
            return .push(try PushSpecification(value))
        case "$addToSet":
            if case .document(let modifiers) = value, modifiers.keys.first == "$each" {
                guard case .array(let values)? = modifiers["$each"] else {
                    throw .badValue("The argument to $each in $addToSet must be an array but it was of type \(modifiers["$each"]?.type.queryAlias ?? "missing")")
                }
                guard modifiers.count == 1 else {
                    throw .badValue("Found unexpected fields after $each in $addToSet: \(ServerText.compactDocument(modifiers))")
                }
                return .addToSet(values)
            }
            return .addToSet([value])
        case "$pull":
            return .pull(try PullCondition(value))
        case "$pullAll":
            guard case .array(let values) = value else {
                throw .badValue("$pullAll requires an array argument but was given a \(value.type.queryAlias)")
            }
            return .pullAll(values)
        default:
            guard let number = NumericValue(value), number.doubleValue == 1 || number.doubleValue == -1 else {
                throw .failedToParse("$pop expects 1 or -1, found: \(ServerText.value(value))")
            }
            return .pop(first: number.doubleValue == -1)
        }
    }

    private static func checkConflicts(_ operations: [UpdateOperation]) throws(ServerError) {
        var claimed: [[String]] = []
        for operation in operations {
            var paths = [operation.path]
            if case .rename(let destination) = operation.action { paths.append(destination) }
            for path in paths {
                if let conflict = claimed.first(where: { UpdateOperation.isPrefix($0, of: path) || UpdateOperation.isPrefix(path, of: $0) }) {
                    let shorter = conflict.count <= path.count ? conflict : path
                    throw .conflictingUpdateOperators("Updating the path '\(path.joined(separator: "."))' would create a conflict at '\(shorter.joined(separator: "."))'")
                }
                claimed.append(path)
            }
        }
    }

    private static func parseArrayFilters(_ filters: [BSONValue], kind: Kind, update: BSONValue) throws(ServerError) -> [String: MatchNode] {
        var parsed: [String: MatchNode] = [:]
        for filter in filters {
            guard case .document(let document) = filter, let firstKey = document.keys.first else {
                throw .failedToParse("Cannot use an expression without a top-level field name in arrayFilters")
            }
            let identifier = DocumentPath.components(firstKey)[0]
            guard let first = identifier.unicodeScalars.first, first.properties.isLowercase,
                  identifier.unicodeScalars.allSatisfy({ $0.properties.isAlphabetic || ("0"..."9").contains($0) }) else {
                throw .badValue("The top-level field name must be an alphanumeric string beginning with a lowercase letter, found '\(identifier)'")
            }
            for key in document.keys where DocumentPath.components(key)[0] != identifier {
                throw .failedToParse("Error parsing array filter :: caused by :: Expected a single top-level field name, found '\(identifier)' and '\(DocumentPath.components(key)[0])'")
            }
            guard parsed[identifier] == nil else {
                throw .failedToParse("Found multiple array filters with the same top-level field name \(identifier)")
            }
            parsed[identifier] = try QueryMatcher.parseFilter(document)
        }
        // Every filter must be used, and every `$[name]` must have a filter.
        var used: Set<String> = []
        if case .operators(let operations) = kind {
            for operation in operations {
                for component in operation.path where component.hasPrefix("$[") && component != "$[]" {
                    let name = String(component.dropFirst(2).dropLast())
                    guard parsed[name] != nil else {
                        throw .badValue("No array filter found for identifier '\(name)' in path '\(operation.path.joined(separator: "."))'")
                    }
                    used.insert(name)
                }
            }
        }
        if let unused = parsed.keys.sorted().first(where: { !used.contains($0) }) {
            let described = update.documentValue.map(ServerText.spacedDocument) ?? ServerText.value(update)
            throw .failedToParse("The array filter for identifier '\(unused)' was not used in the update \(described)")
        }
        return parsed
    }
}

/// What applying operators needs to know: the query's match position, the array filters, the time.
struct UpdateContext {
    var position: Int?
    var arrayFilters: [String: MatchNode]
    var now: BSONDate
    var timestamp: BSONTimestamp
    /// The document's `_id`, for error messages ("{_id: 1} has the field 'a' of non-numeric type string").
    var documentID: BSONValue?

    var documentDescription: String {
        documentID.map { "{_id: \(ServerText.value($0))}" } ?? "{}"
    }
}

/// One field of an operator update.
struct UpdateOperation: Sendable {
    enum Action: Sendable {
        case set(BSONValue)
        case setOnInsert(BSONValue)
        case unset
        case inc(BSONValue)
        case mul(BSONValue)
        case min(BSONValue)
        case max(BSONValue)
        case currentDate(isTimestamp: Bool)
        case rename(to: [String])
        case push(PushSpecification)
        case addToSet([BSONValue])
        case pull(PullCondition)
        case pullAll([BSONValue])
        case pop(first: Bool)

        /// Whether a missing path is created (set-like operators) or left alone (removals).
        var createsPath: Bool {
            switch self {
            case .unset, .pull, .pullAll, .pop, .rename: false
            default: true
            }
        }
    }

    var path: [String]
    var action: Action

    /// Where the operation falls in MongoDB's processing order: renames by their destination.
    var sortPath: [String] {
        if case .rename(let destination) = action { return destination }
        return path
    }

    static func isPrefix(_ prefix: [String], of path: [String]) -> Bool {
        prefix.count <= path.count && zip(prefix, path).allSatisfy { $0 == $1 }
    }

    /// Field names in lexicographic order, numeric names numerically.
    static func pathPrecedes(_ lhs: [String], _ rhs: [String]) -> Bool {
        for (left, right) in zip(lhs, rhs) where left != right {
            if let leftNumber = DocumentPath.arrayIndex(left), let rightNumber = DocumentPath.arrayIndex(right) {
                return leftNumber < rightNumber
            }
            return BSONValue.compareUTF8(left, right) == .orderedAscending
        }
        return lhs.count < rhs.count
    }

    func apply(to document: BSONDocument, context: inout UpdateContext) throws(ServerError) -> BSONDocument {
        if case .rename(let destination) = action {
            return try rename(document, to: destination, context: &context)
        }
        let resolved = try resolvePositional(path, context: context)
        switch try visit(.document(document), resolved[...], parentKey: nil, context: &context) {
        case .set(.document(let updated)): return updated
        default: return document
        }
    }

    private func resolvePositional(_ path: [String], context: UpdateContext) throws(ServerError) -> [String] {
        try path.map { component throws(ServerError) in
            guard component == "$" else { return component }
            guard let position = context.position else {
                throw .badValue("The positional operator did not find the match needed from the query.")
            }
            return String(position)
        }
    }

    private enum Change {
        case unchanged
        case set(BSONValue)
        case remove
    }

    /// Applies the action at the end of `path`, below `current` (nil when missing).
    private func visit(_ current: BSONValue?, _ path: ArraySlice<String>, parentKey: String?, context: inout UpdateContext) throws(ServerError) -> Change {
        guard let component = path.first else {
            return try applyLeaf(current, field: parentKey ?? "", context: &context)
        }
        let rest = path.dropFirst()
        switch current {
        case .document(var document)?:
            let child = document[component]
            switch try visit(child, rest, parentKey: component, context: &context) {
            case .unchanged:
                return .unchanged
            case .set(let value):
                document[component] = value
                return .set(.document(document))
            case .remove:
                guard child != nil else { return .unchanged }
                document[component] = nil
                return .set(.document(document))
            }
        case .array(var elements)?:
            if component.hasPrefix("$[") {
                var changed = false
                let identifier = component == "$[]" ? nil : String(component.dropFirst(2).dropLast())
                for index in elements.indices {
                    if let identifier {
                        var ignored: Int?
                        guard let filter = context.arrayFilters[identifier],
                              filter.matches([identifier: elements[index]], position: &ignored) else { continue }
                    }
                    switch try visit(elements[index], rest, parentKey: String(index), context: &context) {
                    case .unchanged: break
                    case .set(let value):
                        elements[index] = value
                        changed = true
                    case .remove:
                        elements[index] = .null
                        changed = true
                    }
                }
                return changed ? .set(.array(elements)) : .unchanged
            }
            guard let index = DocumentPath.arrayIndex(component) else {
                guard action.createsPath else { return .unchanged }
                throw .pathNotViable("Cannot create field '\(component)' in element {\(parentKey ?? ""): \(ServerText.value(.array(elements)))}")
            }
            if index < elements.count {
                switch try visit(elements[index], rest, parentKey: component, context: &context) {
                case .unchanged: return .unchanged
                case .set(let value): elements[index] = value
                case .remove: elements[index] = .null
                }
                return .set(.array(elements))
            }
            guard action.createsPath else { return .unchanged }
            guard index - elements.count <= 1_500_000 else {
                throw .badValue("can't backfill array to larger than 1500000 elements")
            }
            guard case .set(let value) = try visit(nil, rest, parentKey: component, context: &context) else { return .unchanged }
            elements.append(contentsOf: Array(repeating: .null, count: index - elements.count))
            elements.append(value)
            return .set(.array(elements))
        case nil:
            if component.hasPrefix("$[") {
                throw .badValue("The path '\(parentKey ?? "")' must exist in the document in order to apply array updates.")
            }
            guard action.createsPath else { return .unchanged }
            guard case .set(let value) = try visit(nil, rest, parentKey: component, context: &context) else { return .unchanged }
            return .set(.document([component: value]))
        case let value?:
            if component.hasPrefix("$[") {
                throw .badValue("Cannot apply array updates to non-array element \(parentKey ?? ""): \(ServerText.value(value))")
            }
            guard action.createsPath else { return .unchanged }
            throw .pathNotViable("Cannot create field '\(component)' in element {\(parentKey ?? ""): \(ServerText.value(value))}")
        }
    }

    private func applyLeaf(_ current: BSONValue?, field: String, context: inout UpdateContext) throws(ServerError) -> Change {
        switch action {
        case .set(let value), .setOnInsert(let value):
            return .set(value)
        case .unset:
            return current == nil ? .unchanged : .remove
        case .inc(let increment), .mul(let increment):
            let isIncrement: Bool = if case .inc = action { true } else { false }
            let name = isIncrement ? "$inc" : "$mul"
            guard let current else { return .set(isIncrement ? increment : BSONArithmetic.zero(like: increment)) }
            switch BSONArithmetic.apply(isIncrement ? .add : .multiply, current, increment) {
            case .value(let result):
                return .set(result)
            case .longOverflow:
                throw .badValue("Failed to apply \(name) operations to current value ((NumberLong)\(ServerText.value(current))) for document \(context.documentDescription)")
            case .notNumeric:
                throw .typeMismatch("Cannot apply \(name) to a value of non-numeric type. \(context.documentDescription) has the field '\(field)' of non-numeric type \(current.type.queryAlias)")
            }
        case .min(let value), .max(let value):
            guard let current else { return .set(value) }
            let order = BSONValue.compare(value, current)
            if case .min = action { return order == .orderedAscending ? .set(value) : .unchanged }
            return order == .orderedDescending ? .set(value) : .unchanged
        case .currentDate(let isTimestamp):
            if isTimestamp {
                let stamp = context.timestamp
                context.timestamp.increment &+= 1
                return .set(.timestamp(stamp))
            }
            return .set(.date(context.now))
        case .push(let specification):
            let elements: [BSONValue]
            switch current {
            case nil: elements = []
            case .array(let existing)?: elements = existing
            case let other?:
                throw .badValue("The field '\(field)' must be an array but is of type \(other.type.queryAlias) in document \(context.documentDescription)")
            }
            return .set(.array(specification.apply(to: elements)))
        case .addToSet(let values):
            var elements: [BSONValue]
            switch current {
            case nil: elements = []
            case .array(let existing)?: elements = existing
            case let other?:
                throw .badValue("Cannot apply $addToSet to non-array field. Field named '\(field)' has non-array type \(other.type.queryAlias)")
            }
            for value in values where !elements.contains(where: { $0.isEquivalent(to: value) }) {
                elements.append(value)
            }
            return .set(.array(elements))
        case .pull(let condition):
            guard let current else { return .unchanged }
            guard case .array(let elements) = current else { throw .badValue("Cannot apply $pull to a non-array value") }
            return .set(.array(elements.filter { !condition.matches($0) }))
        case .pullAll(let values):
            guard let current else { return .unchanged }
            guard case .array(let elements) = current else { throw .badValue("Cannot apply $pull to a non-array value") }
            return .set(.array(elements.filter { element in !values.contains { $0.isEquivalent(to: element) } }))
        case .pop(let first):
            guard let current else { return .unchanged }
            guard case .array(var elements) = current else {
                throw .typeMismatch("Path '\(path.joined(separator: "."))' contains an element of non-array type '\(current.type.queryAlias)'")
            }
            guard !elements.isEmpty else { return .unchanged }
            if first { elements.removeFirst() } else { elements.removeLast() }
            return .set(.array(elements))
        case .rename:
            return .unchanged
        }
    }

    /// `$rename`: unsets the source and sets the destination to its value; nothing when the source is missing.
    private func rename(_ document: BSONDocument, to destination: [String], context: inout UpdateContext) throws(ServerError) -> BSONDocument {
        var current: BSONValue = .document(document)
        for (index, component) in path.enumerated() {
            switch current {
            case .document(let inner):
                guard let next = inner[component] else { return document }
                current = next
            case .array:
                throw .badValue("The source field cannot be an array element, '\(path.joined(separator: "."))' in doc with \(path[index - 1]) being an array")
            default:
                return document
            }
        }
        let value = current
        var probe: BSONValue = .document(document)
        for component in destination.dropLast() {
            guard case .document(let inner) = probe, let next = inner[component] else { break }
            if case .array = next {
                throw .badValue("The destination field cannot be an array element, '\(destination.joined(separator: "."))' in doc with \(component) being an array")
            }
            probe = next
        }
        let removed = document.removingPath(path)
        let setter = UpdateOperation(path: destination, action: .set(value))
        return try setter.apply(to: removed, context: &context)
    }
}

/// `$push`'s value: one value, or `$each` with `$position`, `$sort` and `$slice`.
struct PushSpecification: Sendable {
    var values: [BSONValue]
    var position: Int?
    var slice: Int?
    var sort: PushSort?

    enum PushSort: Sendable {
        case value(ascending: Bool)
        case fields(SortSpecification)
    }

    init(_ value: BSONValue) throws(ServerError) {
        guard case .document(let modifiers) = value, modifiers.keys.first == "$each" else {
            values = [value]
            return
        }
        guard case .array(let each)? = modifiers["$each"] else {
            throw .badValue("The argument to $each in $push must be an array but it was of type: \(modifiers["$each"]?.type.queryAlias ?? "missing")")
        }
        values = each
        for element in modifiers.dropFirst() {
            switch element.key {
            case "$position":
                guard let position = element.value.exactInteger else {
                    throw .badValue("The value for $position must be an integer value, not of type: \(element.value.type.queryAlias)")
                }
                self.position = position
            case "$slice":
                guard let slice = element.value.exactInteger else {
                    throw .badValue("The value for $slice must be an integer value but was given type: \(element.value.type.queryAlias)")
                }
                self.slice = slice
            case "$sort":
                if let number = NumericValue(element.value), number.doubleValue == 1 || number.doubleValue == -1 {
                    sort = .value(ascending: number.doubleValue == 1)
                } else if case .document(let fields) = element.value, !fields.isEmpty {
                    sort = .fields(try SortSpecification(fields))
                } else {
                    throw .badValue("The $sort is invalid: use 1/-1 to sort the whole element, or {field:1/-1} to sort embedded fields")
                }
            default:
                throw .badValue("Unrecognized clause in $push: \(element.key)")
            }
        }
    }

    func apply(to existing: [BSONValue]) -> [BSONValue] {
        var elements = existing
        let insertAt: Int
        if let position {
            insertAt = position >= 0 ? min(position, elements.count) : max(elements.count + position, 0)
        } else {
            insertAt = elements.count
        }
        elements.insert(contentsOf: values, at: insertAt)
        switch sort {
        case .value(let ascending)?:
            elements = elements.enumerated().sorted { lhs, rhs in
                let order = BSONValue.compare(lhs.element, rhs.element)
                if order == .orderedSame { return lhs.offset < rhs.offset }
                return ascending ? order == .orderedAscending : order == .orderedDescending
            }.map(\.element)
        case .fields(let specification)?:
            // Elements that aren't documents sort as documents without the fields.
            let documents = elements.map { element -> BSONDocument in
                if case .document(let document) = element { return document }
                return ["": element]
            }
            let order = specification.sorted(documents)
            elements = order.map { document in
                if document.count == 1, document.keys[0].isEmpty, let value = document[""] { return value }
                return .document(document)
            }
        case nil:
            break
        }
        if let slice {
            elements = slice >= 0 ? Array(elements.prefix(slice)) : Array(elements.suffix(Int(min(slice.magnitude, UInt(elements.count)))))
        }
        return elements
    }
}

/// `$pull`'s condition: a value to remove (equal elements), operators applied to each element, or a filter that
/// document elements must match.
struct PullCondition: Sendable {
    private enum Kind: Sendable {
        case equal(BSONValue)
        case regex(CompiledRegex)
        case operators(PathCondition)
        case filter(MatchNode)
    }

    private let kind: Kind

    init(_ value: BSONValue) throws(ServerError) {
        switch value {
        case .document(let document) where QueryMatcher.isOperatorDocument(document):
            let logical = ["$and", "$or", "$nor"]
            if let first = document.keys.first, logical.contains(first) {
                kind = .filter(try QueryMatcher.parseFilter(document))
            } else {
                kind = .operators(try QueryMatcher.parseOperators(document))
            }
        case .document(let document):
            kind = .filter(try QueryMatcher.parseFilter(document))
        case .regex(let regex):
            kind = .regex(try CompiledRegex(regex))
        default:
            kind = .equal(value)
        }
    }

    func matches(_ element: BSONValue) -> Bool {
        switch kind {
        case .equal(let value):
            return element.isEquivalent(to: value)
        case .regex(let regex):
            return regex.matches(element)
        case .operators(let condition):
            var candidates = CandidateSet(value: element)
            var ignored: Int?
            return condition.matches(&candidates, position: &ignored)
        case .filter(let node):
            guard case .document(let document) = element else { return false }
            var ignored: Int?
            return node.matches(document, position: &ignored)
        }
    }
}
