import Foundation

/// An aggregation pipeline, parsed once and run over documents in memory.
///
/// Stages: `$match`, `$project`, `$addFields`/`$set`, `$unset`, `$sort`, `$skip`, `$limit`, `$count`, `$group`
/// (`_id` expression; `$sum`, `$avg`, `$min`, `$max`, `$first`, `$last`, `$push`, `$addToSet`, `$count`,
/// `$mergeObjects`), `$unwind` (a path, or `{ path, includeArrayIndex, preserveNullAndEmptyArrays }`), `$sortByCount`,
/// `$sample` (a fixed seed, so results repeat), `$lookup` (`localField`/`foreignField`, `let` and `pipeline`, or both;
/// same database), `$facet`,
/// `$replaceRoot`/`$replaceWith`, `$unionWith` and `$documents`. The server also answers `$collStats`, `$indexStats`
/// and `$currentOp` as a first stage. Other stages, `$out` and `$merge` among them, fail with the server's errors.
public struct AggregationPipeline: Sendable {
    let stages: [AggregationStage]

    /// Parses a pipeline. Throws `ServerError` with MongoDB's code and message for an invalid or unsupported stage.
    public init(_ stages: [BSONDocument]) throws(ServerError) {
        self.stages = try stages.enumerated().map { index, stage throws(ServerError) in
            try AggregationStage.parse(stage, isFirst: index == 0)
        }
    }

    /// Runs the pipeline over `documents`. `$lookup` and `$unionWith` find nothing, having no database to look in.
    public func run(_ documents: [BSONDocument]) throws(ServerError) -> [BSONDocument] {
        try run(documents, context: AggregationContext(now: BSONDate(Date()), seed: 0x5EED) { _ throws(ServerError) in [] })
    }

    func run(_ documents: [BSONDocument], context: AggregationContext) throws(ServerError) -> [BSONDocument] {
        var current = documents
        for stage in stages {
            current = try stage.run(current, context: context)
        }
        return current
    }

    /// The leading `$match` stages' filters: what explain shows the query layer doing.
    var leadingFilters: [BSONDocument] {
        var filters: [BSONDocument] = []
        for stage in stages {
            guard case .match(_, let filter) = stage else { break }
            filters.append(filter)
        }
        return filters
    }
}

/// What a pipeline needs from outside: the time, a seed for `$sample`, and the database's other collections.
struct AggregationContext {
    var now: BSONDate
    var seed: UInt64
    /// A collection's (or view's) documents in the pipeline's database; empty when there's no such collection.
    var collection: (String) throws(ServerError) -> [BSONDocument]
}

/// One stage of a pipeline.
indirect enum AggregationStage: Sendable {
    case match(QueryMatcher, BSONDocument)
    case project(QueryProjection)
    case addFields([AddedField])
    case sort(SortSpecification)
    case skip(Int)
    case limit(Int)
    case count(String)
    case group(GroupSpecification)
    case unwind(path: [String], includeArrayIndex: String?, preserveNullAndEmptyArrays: Bool)
    case sortByCount(AggregationExpression)
    case sample(Int)
    case lookup(from: String, localField: [String], foreignField: [String], as: [String])
    case lookupPipeline(LookupPipeline)
    case facet([(name: String, pipeline: [AggregationStage])])
    case replaceRoot(AggregationExpression)
    case unionWith(collection: String, pipeline: [AggregationStage])
    case documents([BSONDocument])

    /// MongoDB stages the sample server doesn't run.
    private static let unsupported: Set<String> = [
        "$out", "$merge", "$geoNear", "$graphLookup", "$bucket", "$bucketAuto", "$redact", "$setWindowFields", "$densify",
        "$fill", "$search", "$searchMeta", "$vectorSearch", "$listSessions", "$listLocalSessions", "$planCacheStats",
        "$changeStream", "$changeStreamSplitLargeEvent", "$listSearchIndexes", "$listSampledQueries", "$shardedDataDistribution",
        "$queryStats", "$querySettings", "$listClusterCatalog", "$rankFusion", "$score",
    ]

    static func parse(_ stage: BSONDocument, isFirst: Bool) throws(ServerError) -> AggregationStage {
        guard stage.count == 1 else {
            throw .location(40323, "A pipeline stage specification object must contain exactly one field.")
        }
        let name = stage.elements[0].key
        let operand = stage.elements[0].value
        switch name {
        case "$match":
            guard case .document(let filter) = operand else { throw .location(15959, "the match filter must be an expression in an object") }
            if filter.keys.contains("$where") { throw .badValue("$where is not allowed in this context") }
            return .match(try QueryMatcher(filter), filter)
        case "$project":
            guard case .document(let specification) = operand else {
                throw .location(15969, "$project specification must be an object")
            }
            return .project(try QueryProjection(specification, flavor: .aggregation))
        case "$addFields", "$set":
            guard case .document(let specification) = operand else {
                throw .location(40272, "\(name) specification stage must be an object, got \(ServerText.typeName(operand))")
            }
            return .addFields(try AddedField.parse(specification, path: [], stage: name))
        case "$unset":
            let fields: [String]
            switch operand {
            case .string(let field): fields = [field]
            case .array(let values) where !values.isEmpty:
                fields = try values.map { value throws(ServerError) in
                    guard case .string(let field) = value else {
                        throw .location(31120, "$unset specification must be a string or an array containing only string values")
                    }
                    return field
                }
            default:
                throw .location(31119, "$unset specification must be a string or an array with at least one field")
            }
            let specification = BSONDocument(elements: fields.map { BSONElement(key: $0, value: .int32(0)) })
            return .project(try QueryProjection(specification, flavor: .aggregation))
        case "$sort":
            guard case .document(let specification) = operand else { throw .location(15973, "the $sort key specification must be an object") }
            guard !specification.isEmpty else { throw .location(15976, "$sort stage must have at least one sort key") }
            return .sort(try SortSpecification(specification))
        case "$skip":
            guard let number = NumericValue(operand), let skip = QueryMatcher.truncatedInteger(number), number.doubleValue == Double(skip), skip >= 0 else {
                throw .location(5107200, "invalid argument to $skip stage: Expected a non-negative number in: $skip: \(ServerText.value(operand))")
            }
            return .skip(Int(clamping: skip))
        case "$limit":
            guard let number = NumericValue(operand), let limit = QueryMatcher.truncatedInteger(number), number.doubleValue == Double(limit) else {
                throw .location(15957, "the limit must be specified as a number")
            }
            guard limit > 0 else { throw .location(15958, "the limit must be positive") }
            return .limit(Int(clamping: limit))
        case "$count":
            guard case .string(let field) = operand, !field.isEmpty else { throw .location(40157, "the count field must be a non-empty string") }
            guard !field.hasPrefix("$") else { throw .location(40158, "the count field cannot be a $-prefixed path") }
            guard !field.contains(".") else { throw .location(40160, "the count field cannot contain '.'") }
            return .count(field)
        case "$group":
            guard case .document(let specification) = operand else { throw .location(15947, "a group's fields must be specified in an object") }
            return .group(try GroupSpecification(specification))
        case "$unwind":
            return try parseUnwind(operand)
        case "$sortByCount":
            switch operand {
            case .string(let path) where path.hasPrefix("$"):
                return .sortByCount(try AggregationExpression.parse(operand, in: name))
            case .document(let expression) where expression.keys.first?.hasPrefix("$") == true:
                return .sortByCount(try AggregationExpression.parse(.document(expression), in: name))
            default:
                throw .location(40148, "the sortByCount field must be defined as a $-prefixed path or an expression inside an object")
            }
        case "$sample":
            guard case .document(let specification) = operand else { throw .location(28745, "the $sample stage specification must be an object") }
            guard let sizeValue = specification["size"] else { throw .location(28749, "$sample stage must specify a size") }
            guard let size = sizeValue.exactInteger else { throw .location(28746, "size argument to $sample must be a number") }
            guard size >= 0 else { throw .location(28747, "size argument to $sample must not be negative") }
            return .sample(size)
        case "$lookup":
            return try parseLookup(operand)
        case "$facet":
            guard case .document(let specification) = operand, !specification.isEmpty else {
                throw .location(40169, "the $facet specification must be a non-empty object")
            }
            var facets: [(name: String, pipeline: [AggregationStage])] = []
            for element in specification {
                guard case .array(let stageValues) = element.value else {
                    throw .location(40170, "arguments to $facet must be arrays, \(element.key) is type \(element.value.type.queryAlias)")
                }
                var pipeline: [AggregationStage] = []
                for stageValue in stageValues {
                    guard case .document(let subStage) = stageValue else { throw .location(40171, "subpipeline stages must be objects") }
                    if let subName = subStage.keys.first, ["$facet", "$out", "$merge", "$collStats", "$indexStats", "$currentOp"].contains(subName) {
                        throw .location(40600, "\(subName) is not allowed to be used within a $facet stage")
                    }
                    pipeline.append(try parse(subStage, isFirst: false))
                }
                facets.append((element.key, pipeline))
            }
            return .facet(facets)
        case "$replaceRoot":
            guard case .document(let specification) = operand, let newRoot = specification["newRoot"] else {
                throw .location(40231, "no newRoot specified for the $replaceRoot stage")
            }
            return .replaceRoot(try AggregationExpression.parse(newRoot, in: name))
        case "$replaceWith":
            return .replaceRoot(try AggregationExpression.parse(operand, in: name))
        case "$unionWith":
            switch operand {
            case .string(let collection):
                return .unionWith(collection: collection, pipeline: [])
            case .document(let specification):
                guard case .string(let collection)? = specification["coll"] else {
                    throw .failedToParse("BSON field '$unionWith.coll' is missing but a required field")
                }
                var pipeline: [AggregationStage] = []
                if case .array(let stageValues)? = specification["pipeline"] {
                    for stageValue in stageValues {
                        guard case .document(let subStage) = stageValue else { throw .location(40171, "subpipeline stages must be objects") }
                        pipeline.append(try parse(subStage, isFirst: false))
                    }
                }
                return .unionWith(collection: collection, pipeline: pipeline)
            default:
                throw .failedToParse("the $unionWith stage specification must be an object or string, but found \(operand.type.queryAlias)")
            }
        case "$documents":
            guard isFirst else { throw .location(40602, "$documents is only valid as the first stage in a pipeline") }
            guard case .array(let values) = operand else { throw .location(5858203, "error during $documents: an array is expected") }
            return .documents(try values.map { value throws(ServerError) in
                guard case .document(let document) = value else { throw .location(5858203, "error during $documents: an array of objects is expected") }
                return document
            })
        case "$collStats", "$indexStats", "$currentOp":
            throw .location(40602, "\(name) is only valid as the first stage in a pipeline")
        default:
            if unsupported.contains(name) { throw .unsupported(name) }
            throw .location(40324, "Unrecognized pipeline stage name: '\(name)'")
        }
    }

    private static func parseUnwind(_ operand: BSONValue) throws(ServerError) -> AggregationStage {
        var pathText: String
        var includeArrayIndex: String?
        var preserve = false
        switch operand {
        case .string(let path):
            pathText = path
        case .document(let specification):
            guard case .string(let path)? = specification["path"] else {
                throw .location(28812, "no path specified to $unwind stage")
            }
            pathText = path
            for element in specification where element.key != "path" {
                switch element.key {
                case "includeArrayIndex":
                    guard case .string(let field) = element.value else {
                        throw .location(28810, "expected a non-empty string for the includeArrayIndex option to $unwind stage")
                    }
                    guard !field.hasPrefix("$") else {
                        throw .location(28822, "includeArrayIndex option to $unwind stage should not be prefixed with a '$': \(field)")
                    }
                    includeArrayIndex = field
                case "preserveNullAndEmptyArrays":
                    guard case .bool(let flag) = element.value else {
                        throw .location(28809, "expected a boolean for the preserveNullAndEmptyArrays option to $unwind stage")
                    }
                    preserve = flag
                default:
                    throw .location(28811, "unrecognized option to $unwind stage: \(element.key)")
                }
            }
        default:
            throw .location(15981, "expected either a string or an object as specification for $unwind stage, got \(operand.type.queryAlias)")
        }
        guard pathText.hasPrefix("$") else {
            throw .location(28818, "path option to $unwind stage should be prefixed with a '$': \(pathText)")
        }
        return .unwind(path: DocumentPath.components(String(pathText.dropFirst())), includeArrayIndex: includeArrayIndex,
                       preserveNullAndEmptyArrays: preserve)
    }

    private static func parseLookup(_ operand: BSONValue) throws(ServerError) -> AggregationStage {
        guard case .document(let specification) = operand else { throw .failedToParse("the $lookup specification must be an Object") }
        if specification["pipeline"] != nil || specification["let"] != nil {
            return .lookupPipeline(try LookupPipeline(specification))
        }
        guard case .string(let from)? = specification["from"] else { throw .failedToParse("must specify 'from' field for a $lookup") }
        guard case .string(let local)? = specification["localField"] else { throw .failedToParse("must specify 'localField' field for a $lookup") }
        guard case .string(let foreign)? = specification["foreignField"] else { throw .failedToParse("must specify 'foreignField' field for a $lookup") }
        guard case .string(let output)? = specification["as"] else { throw .failedToParse("must specify 'as' field for a $lookup") }
        return .lookup(from: from, localField: DocumentPath.components(local), foreignField: DocumentPath.components(foreign),
                       as: DocumentPath.components(output))
    }

    // MARK: Running

    func run(_ documents: [BSONDocument], context: AggregationContext) throws(ServerError) -> [BSONDocument] {
        switch self {
        case .match(let matcher, _):
            // `$expr` sees the pipeline's `$$NOW`.
            return try AggregationVariables.binding(AggregationVariables.bound, now: context.now) { () throws(ServerError) in
                documents.filter { matcher.matches($0) }
            }
        case .project(let projection):
            return try documents.map { document throws(ServerError) in try projection.apply(to: document, position: nil, now: context.now) }
        case .addFields(let fields):
            return try documents.map { document throws(ServerError) in
                try AddedField.apply(fields, to: document, scope: ExpressionScope(document, now: context.now))
            }
        case .sort(let specification):
            return specification.sorted(documents)
        case .skip(let count):
            return Array(documents.dropFirst(count))
        case .limit(let count):
            return Array(documents.prefix(count))
        case .count(let field):
            return documents.isEmpty ? [] : [[field: .integer(documents.count)]]
        case .group(let specification):
            return try specification.run(documents, now: context.now)
        case .unwind(let path, let includeArrayIndex, let preserve):
            return Self.unwind(documents, path: path, includeArrayIndex: includeArrayIndex, preserve: preserve)
        case .sortByCount(let expression):
            let grouped = try GroupSpecification(id: expression, accumulators: [("count", .count)]).run(documents, now: context.now)
            return SortSpecification(keys: [(["count"], false)]).sorted(grouped)
        case .sample(let size):
            var generator = SampleRandom(seed: context.seed ^ UInt64(truncatingIfNeeded: documents.count))
            var shuffled = documents
            if shuffled.count > 1 {
                for index in stride(from: shuffled.count - 1, to: 0, by: -1) {
                    shuffled.swapAt(index, generator.integer(in: 0...index))
                }
            }
            return Array(shuffled.prefix(size))
        case .lookup(let from, let localField, let foreignField, let output):
            let foreign = try context.collection(from)
            return documents.map { document in
                let matched = LookupPipeline.matching(document, localField: localField, foreignField: foreignField, in: foreign)
                return document.settingPath(output, to: .array(matched.map(BSONValue.document)))
            }
        case .lookupPipeline(let lookup):
            return try lookup.run(documents, context: context)
        case .facet(let facets):
            var result = BSONDocument()
            for facet in facets {
                var current = documents
                for stage in facet.pipeline { current = try stage.run(current, context: context) }
                result.append(facet.name, .array(current.map(BSONValue.document)))
            }
            return [result]
        case .replaceRoot(let expression):
            return try documents.map { document throws(ServerError) in
                let value = try expression.evaluate(ExpressionScope(document, now: context.now))
                guard case .document(let root)? = value else {
                    throw .location(40228, "'newRoot' expression must evaluate to an object, but resulting value was: \(value.map(ServerText.value) ?? "MISSING"). Type of resulting value: '\(ServerText.typeName(value))'. Input document: \(ServerText.compactDocument(document))")
                }
                return root
            }
        case .unionWith(let collection, let pipeline):
            var other = try context.collection(collection)
            for stage in pipeline { other = try stage.run(other, context: context) }
            return documents + other
        case .documents(let literal):
            return literal
        }
    }

    private static func unwind(_ documents: [BSONDocument], path: [String], includeArrayIndex: String?, preserve: Bool) -> [BSONDocument] {
        var output: [BSONDocument] = []
        for document in documents {
            let value = DocumentPath.plainValue(path, in: document)
            switch value {
            case .array(let elements)? where !elements.isEmpty:
                for (index, element) in elements.enumerated() {
                    var unwound = document.settingPath(path, to: element)
                    if let includeArrayIndex { unwound = unwound.settingPath(DocumentPath.components(includeArrayIndex), to: .int64(Int64(index))) }
                    output.append(unwound)
                }
            case nil, .null?, .array?:
                guard preserve else { continue }
                var kept = document
                if case .array? = value { kept = kept.removingPath(path) }
                if let includeArrayIndex { kept = kept.settingPath(DocumentPath.components(includeArrayIndex), to: .null) }
                output.append(kept)
            default:
                var kept = document
                if let includeArrayIndex { kept = kept.settingPath(DocumentPath.components(includeArrayIndex), to: .null) }
                output.append(kept)
            }
        }
        return output
    }
}

// MARK: - $lookup with a pipeline

/// A `$lookup` that runs a pipeline on the other collection for each document, with `let`'s variables bound to the
/// document's values; with `localField` and `foreignField` too, on the documents they match.
struct LookupPipeline: Sendable {
    let from: String
    let equality: (localField: [String], foreignField: [String])?
    let variables: [(name: String, expression: AggregationExpression)]
    let pipeline: [AggregationStage]
    let output: [String]

    init(_ specification: BSONDocument) throws(ServerError) {
        guard case .string(let from)? = specification["from"] else { throw .failedToParse("must specify 'from' field for a $lookup") }
        guard case .string(let output)? = specification["as"] else { throw .failedToParse("must specify 'as' field for a $lookup") }
        switch (specification["localField"], specification["foreignField"]) {
        case (nil, nil):
            equality = nil
        case (.string(let local)?, .string(let foreign)?):
            equality = (DocumentPath.components(local), DocumentPath.components(foreign))
        default:
            throw .failedToParse("$lookup requires both or neither of 'localField' and 'foreignField' to be specified")
        }
        var variables: [(name: String, expression: AggregationExpression)] = []
        if let definitions = specification["let"] {
            guard case .document(let document) = definitions else {
                throw .failedToParse("$lookup argument 'let' must be an object, is type \(definitions.type.queryAlias)")
            }
            for element in document {
                try Self.checkVariableName(element.key)
                variables.append((element.key, try AggregationExpression.parse(element.value, in: "$lookup")))
            }
        }
        let stageValues: [BSONValue]
        switch specification["pipeline"] {
        case nil: stageValues = []
        case .array(let values)?: stageValues = values
        case let other?: throw .failedToParse("$lookup argument 'pipeline' must be an array, is type \(other.type.queryAlias)")
        }
        pipeline = try AggregationVariables.defining(variables.map(\.name)) { () throws(ServerError) in
            var stages: [AggregationStage] = []
            for (index, value) in stageValues.enumerated() {
                guard case .document(let stage) = value else { throw .location(40171, "subpipeline stages must be objects") }
                if let name = stage.keys.first, ["$out", "$merge"].contains(name) {
                    throw .location(51047, "\(name) is not allowed within a $lookup's sub-pipeline")
                }
                stages.append(try AggregationStage.parse(stage, isFirst: index == 0))
            }
            return stages
        }
        self.from = from
        self.variables = variables
        self.output = DocumentPath.components(output)
    }

    /// MongoDB's rule: a user variable starts with a lowercase letter or a non-ASCII character, and holds only letters,
    /// digits and `_`.
    private static func checkVariableName(_ name: String) throws(ServerError) {
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first) || !first.isASCII else {
            throw .failedToParse("'\(name)' starts with an invalid character for a user variable name")
        }
        for scalar in name.unicodeScalars where scalar.isASCII && !(scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "_") {
            throw .failedToParse("'\(name)' contains an invalid character for a variable name: '\(scalar)'")
        }
    }

    func run(_ documents: [BSONDocument], context: AggregationContext) throws(ServerError) -> [BSONDocument] {
        let foreign = try context.collection(from)
        var results: [BSONDocument] = []
        for document in documents {
            let scope = ExpressionScope(document, now: context.now)
            var bindings = scope.variables
            for (name, expression) in variables { bindings[name] = try expression.evaluate(scope) }
            var candidates = foreign
            if let equality {
                candidates = Self.matching(document, localField: equality.localField, foreignField: equality.foreignField, in: foreign)
            }
            let matched = try AggregationVariables.binding(bindings, now: context.now) { () throws(ServerError) in
                for stage in pipeline { candidates = try stage.run(candidates, context: context) }
                return candidates
            }
            results.append(document.settingPath(output, to: .array(matched.map(BSONValue.document))))
        }
        return results
    }

    /// The documents of `foreign` whose `foreignField` equals the document's `localField`, or one of its elements; a
    /// missing field counts as null, as MongoDB's `$lookup` has it.
    static func matching(_ document: BSONDocument, localField: [String], foreignField: [String], in foreign: [BSONDocument]) -> [BSONDocument] {
        let local = DocumentPath.aggregationValue(localField[...], in: document)
        let values: [BSONValue]
        if case .array(let elements)? = local { values = elements } else { values = [local ?? .null] }
        let node = MatchNode.or(values.map { .path(foreignField, .equal($0)) })
        return foreign.filter { candidate in
            var position: Int?
            return !values.isEmpty && node.matches(candidate, position: &position)
        }
    }
}

// MARK: - $addFields

/// One field `$addFields` sets: a path and the expression for its value.
struct AddedField: Sendable {
    var path: [String]
    var expression: AggregationExpression

    /// Nested documents without operators add fields inside the existing document, as dotted paths do.
    static func parse(_ specification: BSONDocument, path: [String], stage: String) throws(ServerError) -> [AddedField] {
        var fields: [AddedField] = []
        for element in specification {
            if element.key.hasPrefix("$") {
                throw .location(16410, "Invalid \(stage) :: caused by :: FieldPath field names may not start with '$'. Consider using $getField or $setField.")
            }
            let fieldPath = path + DocumentPath.components(element.key)
            if case .document(let nested) = element.value, !nested.isEmpty, !QueryMatcher.isOperatorDocument(nested) {
                fields += try parse(nested, path: fieldPath, stage: stage)
            } else {
                fields.append(AddedField(path: fieldPath, expression: try AggregationExpression.parse(element.value, in: stage)))
            }
        }
        return fields
    }

    static func apply(_ fields: [AddedField], to document: BSONDocument, scope: ExpressionScope) throws(ServerError) -> BSONDocument {
        var output = document
        for field in fields {
            let value = try field.expression.evaluate(scope)
            output = output.addingField(field.path[...], value: value)
        }
        return output
    }
}

extension BSONDocument {
    /// `$addFields`' way of setting a path: documents on the way are created or extended, arrays of documents get the
    /// field in each element, and a nil value (`$$REMOVE`, a missing field) removes it.
    fileprivate func addingField(_ path: ArraySlice<String>, value: BSONValue?) -> BSONDocument {
        guard let first = path.first else { return self }
        var copy = self
        let rest = path.dropFirst()
        if rest.isEmpty {
            copy[first] = value
            return copy
        }
        switch self[first] {
        case .document(let inner)?:
            copy[first] = .document(inner.addingField(rest, value: value))
        case .array(let elements)?:
            copy[first] = .array(elements.map { element in
                if case .document(let inner) = element { return .document(inner.addingField(rest, value: value)) }
                return .document(BSONDocument().addingField(rest, value: value))
            })
        default:
            guard value != nil else { return copy }
            copy[first] = .document(BSONDocument().addingField(rest, value: value))
        }
        return copy
    }

    /// A copy with the value at a path of documents set, creating documents on the way and replacing anything else.
    func settingPath(_ path: [String], to value: BSONValue) -> BSONDocument {
        guard let first = path.first else { return self }
        var copy = self
        if path.count == 1 {
            copy[first] = value
            return copy
        }
        let inner: BSONDocument
        if case .document(let existing)? = self[first] { inner = existing } else { inner = BSONDocument() }
        copy[first] = .document(inner.settingPath(Array(path.dropFirst()), to: value))
        return copy
    }

    /// A copy without the value at a path of documents.
    func removingPath(_ path: [String]) -> BSONDocument {
        guard let first = path.first else { return self }
        var copy = self
        if path.count == 1 {
            copy[first] = nil
            return copy
        }
        if case .document(let inner)? = self[first] {
            copy[first] = .document(inner.removingPath(Array(path.dropFirst())))
        }
        return copy
    }
}

// MARK: - $sort

/// A sort specification: fields with 1 (ascending) or -1 (descending), compared in MongoDB's order (a field holding
/// an array sorts by its smallest element ascending, its largest descending). Ties keep their original order.
struct SortSpecification: Sendable {
    let keys: [(path: [String], ascending: Bool)]

    init(keys: [(path: [String], ascending: Bool)]) {
        self.keys = keys
    }

    init(_ specification: BSONDocument) throws(ServerError) {
        var keys: [(path: [String], ascending: Bool)] = []
        for element in specification {
            if case .document(let meta) = element.value, meta.keys.first == "$meta" { throw .unsupported("$meta sorts") }
            guard let number = NumericValue(element.value), number.doubleValue == 1 || number.doubleValue == -1 else {
                throw .location(15975, "$sort key ordering must be 1 (for ascending) or -1 (for descending)")
            }
            keys.append((DocumentPath.components(element.key), number.doubleValue == 1))
        }
        self.keys = keys
    }

    func sorted(_ documents: [BSONDocument]) -> [BSONDocument] {
        sorted(documents) { $0 }
    }

    /// Sorts items by the documents they carry.
    func sorted<Item>(_ items: [Item], by document: (Item) -> BSONDocument) -> [Item] {
        guard !keys.isEmpty, items.count > 1 else { return items }
        let decorated = items.enumerated().map { index, item in
            let source = document(item)
            return (index: index, keys: keys.map { DocumentPath.sortKey($0.path, in: source, ascending: $0.ascending) }, item: item)
        }
        return decorated.sorted { lhs, rhs in
            for (position, key) in keys.enumerated() {
                let order = BSONValue.compare(lhs.keys[position], rhs.keys[position])
                if order != .orderedSame { return key.ascending ? order == .orderedAscending : order == .orderedDescending }
            }
            return lhs.index < rhs.index
        }.map(\.item)
    }
}

// MARK: - $group

/// A `$group` stage: the `_id` expression and the accumulators.
struct GroupSpecification: Sendable {
    enum Accumulator: Sendable {
        case sum(AggregationExpression)
        case avg(AggregationExpression)
        case min(AggregationExpression)
        case max(AggregationExpression)
        case first(AggregationExpression)
        case last(AggregationExpression)
        case push(AggregationExpression)
        case addToSet(AggregationExpression)
        case mergeObjects(AggregationExpression)
        case count
    }

    let id: AggregationExpression
    let accumulators: [(name: String, accumulator: Accumulator)]

    private static let unsupported: Set<String> = [
        "$stdDevPop", "$stdDevSamp", "$top", "$bottom", "$topN", "$bottomN", "$firstN", "$lastN", "$maxN", "$minN",
        "$median", "$percentile", "$accumulator", "$concatArrays", "$setUnion",
    ]

    init(id: AggregationExpression, accumulators: [(name: String, accumulator: Accumulator)]) {
        self.id = id
        self.accumulators = accumulators
    }

    init(_ specification: BSONDocument) throws(ServerError) {
        var id: AggregationExpression?
        var accumulators: [(name: String, accumulator: Accumulator)] = []
        for element in specification {
            if element.key == "_id" {
                id = try AggregationExpression.parse(element.value, in: "$group")
                continue
            }
            guard !element.key.contains(".") else { throw .location(40235, "The field name '\(element.key)' cannot contain '.'") }
            guard !element.key.hasPrefix("$") else { throw .location(40236, "The field name '\(element.key)' cannot be an operator name") }
            guard case .document(let accumulator) = element.value, accumulator.count == 1 else {
                throw .location(40234, "The field '\(element.key)' must be an accumulator object")
            }
            let name = accumulator.elements[0].key
            let operand = accumulator.elements[0].value
            if name == "$count" {
                guard case .document(let empty) = operand, empty.isEmpty else {
                    throw .location(9, "$count takes no arguments, i.e. $count:{}")
                }
                accumulators.append((element.key, .count))
                continue
            }
            if case .array = operand, name != "$push", name != "$addToSet" {
                throw .location(40237, "The \(name) accumulator is a unary operator")
            }
            let expression = try AggregationExpression.parse(operand, in: "$group")
            let parsed: Accumulator
            switch name {
            case "$sum": parsed = .sum(expression)
            case "$avg": parsed = .avg(expression)
            case "$min": parsed = .min(expression)
            case "$max": parsed = .max(expression)
            case "$first": parsed = .first(expression)
            case "$last": parsed = .last(expression)
            case "$push": parsed = .push(expression)
            case "$addToSet": parsed = .addToSet(expression)
            case "$mergeObjects": parsed = .mergeObjects(expression)
            default:
                if Self.unsupported.contains(name) { throw .unsupported(name) }
                throw .location(15952, "unknown group operator '\(name)'")
            }
            accumulators.append((element.key, parsed))
        }
        guard let id else { throw .location(15955, "a group specification must include an _id") }
        self.id = id
        self.accumulators = accumulators
    }

    /// One group's running state for one accumulator.
    private enum State {
        case total(NumericTotal)
        case extreme(BSONValue?)
        case first(BSONValue?, seen: Bool)
        case last(BSONValue?)
        case values([BSONValue])
        case set([BSONValue], Set<BSONEquivalenceKey>)
        case merged(BSONDocument)
        case count(Int)
    }

    func run(_ documents: [BSONDocument], now: BSONDate) throws(ServerError) -> [BSONDocument] {
        var order: [BSONEquivalenceKey] = []
        var groups: [BSONEquivalenceKey: (id: BSONValue, states: [State])] = [:]
        for document in documents {
            let scope = ExpressionScope(document, now: now)
            let idValue = try id.evaluate(scope) ?? .null
            let key = BSONEquivalenceKey(idValue)
            var group = groups[key] ?? (idValue, accumulators.map { Self.initialState($0.accumulator) })
            if groups[key] == nil { order.append(key) }
            for (index, entry) in accumulators.enumerated() {
                group.states[index] = try Self.accumulate(group.states[index], entry.accumulator, scope: scope)
            }
            groups[key] = group
        }
        return order.compactMap { key in
            guard let group = groups[key] else { return nil }
            var output: BSONDocument = ["_id": group.id]
            for (index, entry) in accumulators.enumerated() {
                output.append(entry.name, Self.result(group.states[index], entry.accumulator))
            }
            return output
        }
    }

    private static func initialState(_ accumulator: Accumulator) -> State {
        switch accumulator {
        case .sum, .avg: .total(NumericTotal())
        case .min, .max: .extreme(nil)
        case .first: .first(nil, seen: false)
        case .last: .last(nil)
        case .push: .values([])
        case .addToSet: .set([], [])
        case .mergeObjects: .merged([:])
        case .count: .count(0)
        }
    }

    private static func accumulate(_ state: State, _ accumulator: Accumulator, scope: ExpressionScope) throws(ServerError) -> State {
        switch (state, accumulator) {
        case (.total(var total), .sum(let expression)), (.total(var total), .avg(let expression)):
            // Non-numbers, arrays included, are skipped.
            if let value = try expression.evaluate(scope) { total.add(value) }
            return .total(total)
        case (.extreme(let best), .min(let expression)), (.extreme(let best), .max(let expression)):
            guard let value = try expression.evaluate(scope), value != .null, value != .undefined else { return state }
            guard let best else { return .extreme(value) }
            let order = BSONValue.compare(value, best)
            if case .min = accumulator, order == .orderedAscending { return .extreme(value) }
            if case .max = accumulator, order == .orderedDescending { return .extreme(value) }
            return state
        case (.first(_, let seen), .first(let expression)):
            guard !seen else { return state }
            return .first(try expression.evaluate(scope) ?? .null, seen: true)
        case (.last, .last(let expression)):
            return .last(try expression.evaluate(scope) ?? .null)
        case (.values(var values), .push(let expression)):
            if let value = try expression.evaluate(scope) { values.append(value) }
            return .values(values)
        case (.set(var values, var keys), .addToSet(let expression)):
            if let value = try expression.evaluate(scope), keys.insert(BSONEquivalenceKey(value)).inserted { values.append(value) }
            return .set(values, keys)
        case (.merged(var merged), .mergeObjects(let expression)):
            guard let value = try expression.evaluate(scope), value != .null, value != .undefined else { return state }
            guard case .document(let document) = value else {
                throw .location(40400, "$mergeObjects requires object inputs, but input \(ServerText.value(value)) is of type \(value.type.queryAlias)")
            }
            for element in document { merged[element.key] = element.value }
            return .merged(merged)
        case (.count(let count), .count):
            return .count(count + 1)
        default:
            return state
        }
    }

    private static func result(_ state: State, _ accumulator: Accumulator) -> BSONValue {
        switch state {
        case .total(let total):
            if case .avg = accumulator { return total.average }
            return total.total
        case .extreme(let value): return value ?? .null
        case .first(let value, _): return value ?? .null
        case .last(let value): return value ?? .null
        case .values(let values): return .array(values)
        case .set(let values, _): return .array(values)
        case .merged(let document): return .document(document)
        case .count(let count): return .integer(count)
        }
    }
}

/// A value as a dictionary key that treats equivalent values alike (`1`, `1.0`, `NumberLong(1)`), as `$group`,
/// `$addToSet`, `distinct` and unique indexes compare.
struct BSONEquivalenceKey: Hashable {
    let value: BSONValue

    init(_ value: BSONValue) {
        self.value = value
    }

    static func == (lhs: BSONEquivalenceKey, rhs: BSONEquivalenceKey) -> Bool {
        lhs.value.isEquivalent(to: rhs.value)
    }

    func hash(into hasher: inout Hasher) {
        value.hashEquivalent(into: &hasher)
    }
}

/// A small, fixed pseudo-random generator (SplitMix64), so the sample server's "random" results are the same on every
/// run and every machine.
struct SampleRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in the range (by rejection, so no value is favored).
    mutating func integer(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        let limit = UInt64.max - UInt64.max % span
        var value = next()
        while value >= limit { value = next() }
        return range.lowerBound + Int(value % span)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }

    mutating func chance(_ probability: Double) -> Bool {
        unit() < probability
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[integer(in: 0...(values.count - 1))]
    }
}
