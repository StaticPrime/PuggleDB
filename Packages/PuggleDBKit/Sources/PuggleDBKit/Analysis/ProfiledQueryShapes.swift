import CryptoKit
import Foundation

/// What makes profiled operations the same query, and the shape of a query.
///
/// Every grouping leaves out the parts of a command that only say how it was sent (`sentFields`): two finds with the
/// same filter, sort, projection, skip, limit, hint and collation are the same query, from whichever session, with
/// whatever batch size, time limit or comment.
///
/// A shape also replaces each value with a placeholder of its type (`"?string"`, `"?int"`, `"?array"`), keeping field
/// names and operators: in filters (`{ qty: { $gt: "?int" } }`), in projections, sorts, a find's skip and limit, an
/// update's values, and in pipeline stages, where field paths and variables (`"$price"`, `"$$ROOT"`) stay, since they
/// name fields rather than values, and so do the names of collections and fields a stage reads or writes (`$lookup`'s
/// `from`, `localField`, `foreignField` and `as`, `$out`, `$merge`, `$unwind`, `$count`, …). A command's other fields
/// (a distinct's key, `upsert`, `multi`, a hint, a collation) stay as they are.
enum ProfiledQueryShapes {
    /// Fields that say how a command was sent, not what it asks.
    static let sentFields: Set<String> = [
        "lsid", "$db", "$clusterTime", "$readPreference", "$audit", "$client", "$configServerState", "$topologyTime", "$configTime",
        "txnNumber", "autocommit", "startTransaction", "stmtId", "stmtIds", "maxTimeMS", "comment", "readConcern", "writeConcern",
        "apiVersion", "apiStrict", "apiDeprecationErrors", "batchSize", "cursor", "singleBatch", "noCursorTimeout", "allowPartialResults",
        "allowDiskUse", "mayBypassWriteBlocking", "bypassDocumentValidation", "shardVersion", "databaseVersion", "$queryOptions",
    ]

    static func group(_ operations: [ProfiledOperation], by grouping: ProfiledQueryGroup.Grouping) -> [ProfiledQueryGroup] {
        var groups: [ProfiledQueryGroup] = []
        var indexes: [String: Int] = [:]
        for operation in operations {
            let kind = operation.kind
            let source = operation.operation == "getmore" ? operation.originatingCommand ?? operation.command : operation.command
            let command = grouping == .exact ? exact(source) : shape(source)
            let id = identifier(grouping, kind: kind, namespace: operation.namespace, command: command)
            if let index = indexes[id] {
                groups[index].operations.append(operation)
            } else {
                indexes[id] = groups.count
                groups.append(ProfiledQueryGroup(id: id, kind: kind, namespace: operation.namespace, command: command, operations: [operation]))
            }
        }
        for index in groups.indices {
            groups[index].operations = newestFirst(groups[index].operations)
        }
        let latest = groups.map { $0.lastSeen ?? .distantPast }
        return groups.indices.sorted { latest[$0] != latest[$1] ? latest[$0] > latest[$1] : $0 < $1 }.map { groups[$0] }
    }

    private static func newestFirst(_ operations: [ProfiledOperation]) -> [ProfiledOperation] {
        operations.enumerated().sorted { $0.element.time != $1.element.time ? $0.element.time > $1.element.time : $0.offset < $1.offset }.map(\.element)
    }

    /// A group's ID: a hash of the grouping, the kind, the namespace and the command.
    private static func identifier(_ grouping: ProfiledQueryGroup.Grouping, kind: String, namespace: String, command: BSONDocument) -> String {
        let text = [grouping.rawValue, kind, namespace, ExtendedJSON.canonicalString(command)].joined(separator: "\n")
        return HexCoding.encode(Array(SHA256.hash(data: Data(text.utf8)).prefix(12)))
    }

    /// The command without the fields that only say how it was sent.
    static func exact(_ command: BSONDocument) -> BSONDocument {
        BSONDocument(elements: command.elements.filter { !sentFields.contains($0.key) && !$0.key.hasPrefix("$_") })
    }

    // MARK: Shapes

    /// The command with its values replaced by placeholders, field by field. An update or delete statement
    /// (`{ q, u, multi, upsert }`, `{ q, limit }`) keeps its flags and its limit, which say whether it changes one
    /// document or many.
    static func shape(_ command: BSONDocument) -> BSONDocument {
        let isStatement = command.keys.first == "q"
        var shaped = BSONDocument()
        for (index, element) in exact(command).enumerated() {
            let value = element.value
            let kept: BSONValue
            switch element.key {
            case _ where index == 0 && !isStatement:
                // The command's name and the collection it's on.
                kept = value
            case "limit" where isStatement:
                kept = value
            case "filter", "query", "q":
                kept = value.documentValue.map { .document(filter($0)) } ?? placeholder(value)
            case "pipeline":
                kept = value.arrayValue.map { .array(stages($0)) } ?? placeholder(value)
            case "u", "update":
                kept = update(value)
            case "projection", "fields", "sort", "let":
                kept = value.documentValue.map { .document(expressionFields($0)) } ?? placeholder(value)
            case "updates", "deletes":
                kept = .array((value.arrayValue ?? []).map { statement in statement.documentValue.map { .document(shape($0)) } ?? placeholder(statement) })
            case "arrayFilters":
                kept = .array((value.arrayValue ?? []).map { part in part.documentValue.map { .document(filter($0)) } ?? placeholder(part) })
            case "limit", "skip", "documents", "ntoreturn", "min", "max":
                kept = placeholder(value)
            default:
                kept = value
            }
            shaped.append(element.key, kept)
        }
        return shaped
    }

    /// `"?string"`, `"?int"`, `"?object"`: a value's type, for its value.
    static func placeholder(_ value: BSONValue) -> BSONValue {
        .string("?" + value.type.queryAlias)
    }

    /// A query filter: field names, operators and the filters nested in `$and`, `$or`, `$nor` and `$elemMatch` kept;
    /// each value a placeholder; `$expr` as an aggregation expression.
    static func filter(_ filter: BSONDocument) -> BSONDocument {
        BSONDocument(elements: filter.map { element in
            let value = element.value
            let kept: BSONValue
            switch element.key {
            case "$and", "$or", "$nor":
                kept = .array((value.arrayValue ?? []).map { part in part.documentValue.map { .document(Self.filter($0)) } ?? placeholder(part) })
            case "$expr":
                kept = expression(value)
            case "$jsonSchema":
                kept = value
            case let key where key.hasPrefix("$"):
                kept = placeholder(value)
            default:
                if case .document(let operators) = value, operators.keys.first?.hasPrefix("$") == true {
                    kept = .document(self.operators(operators))
                } else {
                    kept = placeholder(value)
                }
            }
            return BSONElement(key: element.key, value: kept)
        })
    }

    /// A field's operators: `$elemMatch` and `$not` look inside; every other operator's value is a placeholder.
    private static func operators(_ operators: BSONDocument) -> BSONDocument {
        BSONDocument(elements: operators.map { element in
            let value = element.value
            let kept: BSONValue
            switch (element.key, value) {
            case ("$elemMatch", .document(let inner)):
                kept = .document(inner.keys.first?.hasPrefix("$") == true && !["$and", "$or", "$nor", "$expr"].contains(inner.keys.first ?? "")
                    ? self.operators(inner) : filter(inner))
            case ("$not", .document(let inner)):
                kept = .document(self.operators(inner))
            default:
                kept = placeholder(value)
            }
            return BSONElement(key: element.key, value: kept)
        })
    }

    /// An update: operators keep their field names, with each value a placeholder (in an update, `"$price"` is text,
    /// not a field); a replacement keeps its field names; a pipeline is shaped stage by stage.
    private static func update(_ value: BSONValue) -> BSONValue {
        switch value {
        case .document(let document) where document.keys.first?.hasPrefix("$") == true:
            return .document(BSONDocument(elements: document.map { element in
                let fields = element.value.documentValue.map { BSONValue.document(BSONDocument(elements: $0.map { BSONElement(key: $0.key, value: placeholder($0.value)) })) }
                return BSONElement(key: element.key, value: fields ?? placeholder(element.value))
            }))
        case .document(let document):
            return .document(BSONDocument(elements: document.map { BSONElement(key: $0.key, value: placeholder($0.value)) }))
        case .array(let stages):
            return .array(self.stages(stages))
        default:
            return placeholder(value)
        }
    }

    // MARK: Pipelines

    /// Stage keys whose values name collections or fields, which stay.
    private static let namingKeys: [String: Set<String>] = [
        "$lookup": ["from", "localField", "foreignField", "as"],
        "$graphLookup": ["from", "connectFromField", "connectToField", "as", "depthField"],
        "$unwind": ["path", "includeArrayIndex", "preserveNullAndEmptyArrays"],
        "$geoNear": ["distanceField", "includeLocs", "key", "spherical"],
        "$unionWith": ["coll"],
        "$merge": ["into", "on", "whenMatched", "whenNotMatched"],
        "$out": ["db", "coll", "timeseries"],
    ]

    /// Stages kept whole: they name what they read or write, with nothing to vary.
    private static let wholeStages: Set<String> = [
        "$count", "$out", "$unset", "$indexStats", "$collStats", "$currentOp", "$listSessions", "$listLocalSessions", "$planCacheStats",
        "$changeStream", "$listSearchIndexes", "$sortByCount",
    ]

    static func stages(_ stages: [BSONValue]) -> [BSONValue] {
        stages.map { stage in
            guard case .document(let document) = stage, let name = document.keys.first, let value = document[name], document.count == 1 else {
                return placeholder(stage)
            }
            return .document([name: self.stage(name, value)])
        }
    }

    private static func stage(_ name: String, _ value: BSONValue) -> BSONValue {
        if wholeStages.contains(name) { return value }
        switch name {
        case "$match":
            return value.documentValue.map { .document(filter($0)) } ?? placeholder(value)
        case "$limit", "$skip", "$sample", "$documents":
            return value.documentValue.map { .document(BSONDocument(elements: $0.map { BSONElement(key: $0.key, value: placeholder($0.value)) })) } ?? placeholder(value)
        case "$sort":
            return value.documentValue.map { .document(BSONDocument(elements: $0.map { BSONElement(key: $0.key, value: placeholder($0.value)) })) } ?? placeholder(value)
        case "$facet":
            return value.documentValue.map { facets in
                .document(BSONDocument(elements: facets.map { BSONElement(key: $0.key, value: $0.value.arrayValue.map { .array(stages($0)) } ?? placeholder($0.value)) }))
            } ?? placeholder(value)
        case "$unionWith" where value.stringValue != nil, "$unwind" where value.stringValue != nil, "$merge" where value.stringValue != nil:
            return value
        default:
            guard case .document(let specification) = value else { return expression(value) }
            let naming = namingKeys[name] ?? []
            return .document(BSONDocument(elements: specification.map { element in
                let kept: BSONValue
                switch element.key {
                case _ where naming.contains(element.key):
                    kept = element.value
                case "pipeline":
                    kept = element.value.arrayValue.map { .array(stages($0)) } ?? placeholder(element.value)
                case "query", "restrictSearchWithMatch":
                    kept = element.value.documentValue.map { .document(filter($0)) } ?? placeholder(element.value)
                default:
                    kept = expression(element.value)
                }
                return BSONElement(key: element.key, value: kept)
            }))
        }
    }

    /// Projection, sort and `let` values: each as an aggregation expression, so 1 becomes `"?int"` and `"$price"` stays.
    private static func expressionFields(_ document: BSONDocument) -> BSONDocument {
        BSONDocument(elements: document.map { BSONElement(key: $0.key, value: expression($0.value)) })
    }

    /// An aggregation expression: field paths and variables (`"$price"`, `"$$NOW"`) and operators stay; `$literal`s
    /// and other values become placeholders.
    static func expression(_ value: BSONValue) -> BSONValue {
        switch value {
        case .string(let text) where text.hasPrefix("$"):
            return value
        case .document(let document):
            if document.count == 1, let name = document.keys.first, name.hasPrefix("$"), let argument = document[name] {
                return .document([name: name == "$literal" ? placeholder(argument) : expression(argument)])
            }
            return .document(BSONDocument(elements: document.map { BSONElement(key: $0.key, value: expression($0.value)) }))
        case .array(let items):
            return .array(items.map(expression))
        default:
            return placeholder(value)
        }
    }
}
