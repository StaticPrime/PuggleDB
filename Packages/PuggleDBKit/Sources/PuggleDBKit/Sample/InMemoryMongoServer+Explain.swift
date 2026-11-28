import CryptoKit
import Foundation

/// `explain` for find, aggregate, count and distinct, shaped like MongoDB 8.0's classic plans: a COLLSCAN, or a FETCH
/// over an IXSCAN when an index's leading field is in the filter (or hinted), with SORT, SKIP, LIMIT and PROJECTION
/// stages around it; executionStats when the verbosity asks, from actually running the query.
extension InMemoryMongoServer {
    func explain(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        guard case .document(let inner)? = command["explain"], let name = inner.keys.first else {
            throw .typeMismatch("BSON field 'explain.explain' is the wrong type '\(command["explain"]?.type.queryAlias ?? "missing")', expected type 'object'")
        }
        let verbosityValue = command["verbosity"] ?? .string(ExplainVerbosity.allPlansExecution.rawValue)
        guard case .string(let verbosityName) = verbosityValue, let verbosity = ExplainVerbosity(rawValue: verbosityName) else {
            throw .badValue("Enumeration value '\(ServerText.value(verbosityValue))' for field 'explain.verbosity' is not a valid value.")
        }
        var described = inner
        described["$db"] = .string(database)
        switch name {
        case "find":
            return try explainFind(inner, database: database, verbosity: verbosity, described: described)
        case "aggregate":
            let fields = CommandFields(inner)
            let collectionName = try fields.collectionName()
            var stages: [BSONDocument] = []
            for value in try fields.array("pipeline") ?? [] {
                guard case .document(let stage) = value else { throw .typeMismatch("Each element of the 'pipeline' array must be an object") }
                stages.append(stage)
            }
            return try explainAggregate(described, stages: stages, database: database, collection: collectionName, verbosity: verbosity)
        case "count":
            return try explainCount(inner, database: database, verbosity: verbosity, described: described)
        case "distinct":
            return try explainDistinct(inner, database: database, verbosity: verbosity, described: described)
        case "update", "delete", "findAndModify", "findandmodify":
            throw .unsupported("explain for \(name)")
        default:
            throw ServerError(code: 59, codeName: "CommandNotFound", message: "Explain failed due to unknown command: \(name)")
        }
    }

    /// `explain` on the aggregate command (`{ aggregate, pipeline, explain: true }`).
    func explainAggregate(_ command: BSONDocument, stages: [BSONDocument], database: String, collection: String) throws(ServerError) -> BSONDocument {
        var described = command
        described["explain"] = nil
        described["$db"] = .string(database)
        return try explainAggregate(described, stages: stages, database: database, collection: collection, verbosity: .queryPlanner)
    }

    // MARK: find

    private func explainFind(_ command: BSONDocument, database: String, verbosity: ExplainVerbosity, described: BSONDocument) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let filter = try fields.document("filter") ?? [:]
        let projection = try fields.document("projection")
        let sort = try fields.document("sort")
        let skip = try fields.nonNegative("skip") ?? 0
        let limit = try fields.nonNegative("limit") ?? 0
        if let view = collection(database, name), view.kind == .view {
            var stages: [BSONDocument] = [["$match": .document(filter)]]
            if let sort, !sort.isEmpty { stages.append(["$sort": .document(sort)]) }
            if skip > 0 { stages.append(["$skip": .integer(skip)]) }
            if limit > 0 { stages.append(["$limit": .integer(limit)]) }
            if let projection, !projection.isEmpty { stages.append(["$project": .document(projection)]) }
            return try explainAggregate(described, stages: stages, database: database, collection: name, verbosity: verbosity)
        }
        try checkHint(command["hint"], database: database, collection: name)
        let target = collection(database, name)
        let access = accessPlan(filter: filter, hint: command["hint"], collection: target)
        let clock = ContinuousClock()
        let started = clock.now
        let outcome = try runFind(database: database, collection: name, filter: filter, projection: projection, sort: sort, skip: skip, limit: limit)
        let elapsed = clock.now - started
        let scan = scanStatistics(access, filter: filter, collection: target, matched: outcome.matched)
        var layers = baseLayers(access, filter: filter, collection: target, scan: scan)
        var returned = outcome.matched
        let sorts = sort.map { !$0.isEmpty && $0["$natural"] == nil } ?? false
        if sorts, let sort {
            let kept = limit > 0 ? min(returned, skip + limit) : returned
            var sortFields: BSONDocument = ["sortPattern": .document(sort), "memLimit": .int32(104_857_600)]
            if limit > 0 { sortFields.append("limitAmount", .integer(skip + limit)) }
            sortFields.append("type", .string("simple"))
            layers.append(PlanLayer(stage: "SORT", fields: sortFields, returned: kept, works: returned + kept + 2,
                                    statistics: ["totalDataSizeSorted": .integer(outcome.documents.reduce(0) { $0 + BSONSize.of($1) }),
                                                 "usedDisk": .bool(false), "spills": .int32(0)]))
            returned = kept
        }
        if skip > 0 {
            returned = max(returned - skip, 0)
            layers.append(PlanLayer(stage: "SKIP", fields: ["skipAmount": .integer(skip)], returned: returned, works: scan.works))
        }
        if limit > 0, !sorts {
            returned = min(returned, limit)
            layers.append(PlanLayer(stage: "LIMIT", fields: ["limitAmount": .integer(limit)], returned: returned, works: scan.works))
        }
        if let projection, !projection.isEmpty {
            let simple = projection.allSatisfy { !$0.key.contains(".") && ($0.value.isNumber || $0.value.type == .bool) }
            layers.append(PlanLayer(stage: simple ? "PROJECTION_SIMPLE" : "PROJECTION_DEFAULT", fields: ["transformBy": .document(projection)],
                                    returned: outcome.documents.count, works: scan.works))
        }
        var reply: BSONDocument = ["explainVersion": .string("1")]
        reply.append("queryPlanner", .document(queryPlanner(namespace: "\(database).\(name)", filter: filter, layers: layers)))
        if verbosity != .queryPlanner {
            reply.append("executionStats", .document(executionStats(layers: layers, returned: outcome.documents.count, elapsed: elapsed,
                                                                      scan: scan, verbosity: verbosity)))
        }
        appendTrailer(to: &reply, filter: filter, described: described)
        return reply
    }

    // MARK: aggregate

    private func explainAggregate(_ described: BSONDocument, stages: [BSONDocument], database: String, collection: String,
                                  verbosity: ExplainVerbosity) throws(ServerError) -> BSONDocument {
        // A view's pipeline runs before the stages given.
        var name = collection
        var allStages = stages
        var depth = 0
        while let view = self.collection(database, name), view.kind == .view, depth < 20 {
            let (source, _) = try viewDefinition(view)
            var viewStages: [BSONDocument] = []
            if case .array(let values)? = view.options["pipeline"] {
                for value in values { if case .document(let stage) = value { viewStages.append(stage) } }
            }
            allStages = viewStages + allStages
            name = source
            depth += 1
        }
        let pipeline = try AggregationPipeline(allStages)
        let filters = pipeline.leadingFilters
        let filter: BSONDocument = filters.count == 1 ? filters[0] : (filters.isEmpty ? [:] : ["$and": .array(filters.map(BSONValue.document))])
        let remaining = Array(pipeline.stages.dropFirst(filters.count))
        let remainingSpecifications = Array(allStages.dropFirst(filters.count))
        let target = self.collection(database, name)
        let access = accessPlan(filter: filter, hint: described["hint"], collection: target)
        let source = try readableDocuments(database, name)
        let matcher = try QueryMatcher(filter)
        let matched = source.filter { matcher.matches($0) }
        let scan = scanStatistics(access, filter: filter, collection: target, matched: matched.count)
        let layers = baseLayers(access, filter: filter, collection: target, scan: scan)
        var cursor: BSONDocument = ["queryPlanner": .document(queryPlanner(namespace: "\(database).\(name)", filter: filter, layers: layers))]
        if verbosity != .queryPlanner {
            cursor.append("executionStats", .document(executionStats(layers: layers, returned: matched.count, elapsed: .zero, scan: scan, verbosity: verbosity)))
        }
        var cursorStage: BSONDocument = ["$cursor": .document(cursor)]
        if verbosity != .queryPlanner {
            cursorStage.append("nReturned", .integer(matched.count))
            cursorStage.append("executionTimeMillisEstimate", .int32(0))
        }
        var entries = [BSONValue.document(cursorStage)]
        var current = matched
        let context = aggregationContext(database)
        for (stage, specification) in zip(remaining, remainingSpecifications) {
            var entry = specification
            if verbosity != .queryPlanner {
                do {
                    current = try stage.run(current, context: context)
                } catch {
                    throw error.prefixed("PlanExecutor error during aggregation :: caused by :: ")
                }
                entry.append("nReturned", .integer(current.count))
                entry.append("executionTimeMillisEstimate", .int32(0))
            }
            entries.append(.document(entry))
        }
        var reply: BSONDocument = ["explainVersion": .string("1"), "stages": .array(entries)]
        appendTrailer(to: &reply, filter: filter, described: described)
        return reply
    }

    // MARK: count and distinct

    private func explainCount(_ command: BSONDocument, database: String, verbosity: ExplainVerbosity, described: BSONDocument) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let filter = try fields.document("query") ?? [:]
        let skip = try fields.integer("skip") ?? 0
        let limit = Int(clamping: (try fields.integer("limit") ?? 0).magnitude)
        let target = collection(database, name)
        let matcher = try QueryMatcher(filter)
        let source = try readableDocuments(database, name)
        let matched = source.reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
        var counted = max(matched - skip, 0)
        if limit > 0 { counted = min(counted, limit) }
        let fast = filter.isEmpty && skip == 0 && limit == 0 && target != nil && target?.kind != .view
        let access = accessPlan(filter: filter, hint: command["hint"], collection: target)
        let scan = fast ? ScanStatistics(keys: 0, documents: 0, works: 1) : scanStatistics(access, filter: filter, collection: target, matched: matched)
        var layers = fast ? [PlanLayer(stage: "RECORD_STORE_FAST_COUNT", fields: [:], returned: 0, works: 1,
                                       statistics: ["nCounted": .integer(counted), "nSkipped": .int32(0)])]
            : baseLayers(access, filter: filter, collection: target, scan: scan)
        if !fast {
            layers.append(PlanLayer(stage: "COUNT", fields: [:], returned: 0, works: scan.works,
                                    statistics: ["nCounted": .integer(counted), "nSkipped": .integer(min(skip, matched))]))
        }
        var reply: BSONDocument = ["explainVersion": .string("1")]
        reply.append("queryPlanner", .document(queryPlanner(namespace: "\(database).\(name)", filter: filter, layers: layers)))
        if verbosity != .queryPlanner {
            reply.append("executionStats", .document(executionStats(layers: layers, returned: 0, elapsed: .zero, scan: scan, verbosity: verbosity)))
        }
        appendTrailer(to: &reply, filter: filter, described: described)
        return reply
    }

    private func explainDistinct(_ command: BSONDocument, database: String, verbosity: ExplainVerbosity, described: BSONDocument) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let key = try fields.string("key") ?? ""
        let filter = try fields.document("query") ?? [:]
        let target = collection(database, name)
        let matcher = try QueryMatcher(filter)
        let matched = try readableDocuments(database, name).reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
        let access = accessPlan(filter: filter, hint: nil, collection: target)
        let scan = scanStatistics(access, filter: filter, collection: target, matched: matched)
        var layers = baseLayers(access, filter: filter, collection: target, scan: scan)
        layers.append(PlanLayer(stage: "PROJECTION_DEFAULT", fields: ["transformBy": .document([key: .int32(1), "_id": .int32(0)])],
                                returned: matched, works: scan.works))
        var reply: BSONDocument = ["explainVersion": .string("1")]
        reply.append("queryPlanner", .document(queryPlanner(namespace: "\(database).\(name)", filter: filter, layers: layers)))
        if verbosity != .queryPlanner {
            reply.append("executionStats", .document(executionStats(layers: layers, returned: matched, elapsed: .zero, scan: scan, verbosity: verbosity)))
        }
        appendTrailer(to: &reply, filter: filter, described: described)
        return reply
    }

    // MARK: Plans

    enum Access {
        case collectionScan
        case indexScan(index: BSONDocument, bounds: BSONDocument)
        case endOfFile
    }

    struct ScanStatistics {
        var keys: Int
        var documents: Int
        var works: Int
    }

    struct PlanLayer {
        var stage: String
        var fields: BSONDocument
        var returned: Int
        var works: Int
        /// Fields only executionStats shows.
        var statistics: BSONDocument = [:]
    }

    /// The index the planner would use: a hinted one, else the one whose leading fields the filter constrains most.
    /// Hidden indexes aren't considered.
    func accessPlan(filter: BSONDocument, hint: BSONValue?, collection: StoredCollection?) -> Access {
        guard let collection, collection.kind != .view else { return .endOfFile }
        if let hint, Self.isNaturalHint(hint) { return .collectionScan }
        let conditions = Self.indexableConditions(filter)
        var chosen: BSONDocument?
        if let hint, let index = hintedIndex(hint, in: collection) {
            chosen = index
        } else {
            var best = 0
            for index in allIndexes(collection) where index["hidden"]?.isTruthyQueryFlag != true {
                guard case .document(let key)? = index["key"] else { continue }
                var score = 0
                for field in key.keys {
                    guard conditions[field] != nil else { break }
                    score += 1
                }
                if score > best {
                    best = score
                    chosen = index
                }
            }
        }
        guard let index = chosen, case .document(let key)? = index["key"] else { return .collectionScan }
        var bounds = BSONDocument()
        for element in key {
            let descending = NumericValue(element.value).map { $0.doubleValue < 0 } ?? false
            bounds.append(element.key, .array(Self.bounds(for: conditions[element.key], descending: descending).map(BSONValue.string)))
        }
        return .indexScan(index: index, bounds: bounds)
    }

    /// Top-level fields (and those in a top-level `$and`) that an index can seek on: equality, ranges and `$in`.
    static func indexableConditions(_ filter: BSONDocument) -> [String: BSONValue] {
        var result: [String: BSONValue] = [:]
        for element in filter {
            if element.key == "$and", case .array(let parts) = element.value {
                for case .document(let part) in parts {
                    result.merge(indexableConditions(part)) { first, _ in first }
                }
                continue
            }
            guard !element.key.hasPrefix("$"), result[element.key] == nil else { continue }
            switch element.value {
            case .document(let operators) where QueryMatcher.isOperatorDocument(operators):
                if operators.keys.contains(where: { ["$eq", "$gt", "$gte", "$lt", "$lte", "$in", "$all"].contains($0) }) {
                    result[element.key] = element.value
                }
            case .regex(let regex):
                if regex.pattern.hasPrefix("^") { result[element.key] = element.value }
            default:
                result[element.key] = element.value
            }
        }
        return result
    }

    /// An index field's bounds as explain prints them: `["[5, 5]"]`, `["(0, inf.0]"]`, `["[MinKey, MaxKey]"]`.
    static func bounds(for condition: BSONValue?, descending: Bool) -> [String] {
        typealias Interval = (low: String, lowInclusive: Bool, high: String, highInclusive: Bool)
        func point(_ value: BSONValue) -> Interval {
            let text = ServerText.value(value)
            return (text, true, text, true)
        }
        var intervals: [Interval]
        switch condition {
        case nil:
            intervals = [("MinKey", true, "MaxKey", true)]
        case .document(let operators)? where QueryMatcher.isOperatorDocument(operators):
            if case .array(let values)? = operators["$in"] {
                intervals = values.sorted { BSONValue.compare($0, $1) == .orderedAscending }.map(point)
            } else if let value = operators["$eq"] {
                intervals = [point(value)]
            } else {
                let sample = operators.first { ["$gt", "$gte", "$lt", "$lte"].contains($0.key) }?.value ?? .null
                var interval: Interval = sample.isNumber ? ("-inf.0", true, "inf.0", true)
                    : (sample.type == .string ? ("\"\"", true, "{}", false) : ("MinKey", true, "MaxKey", true))
                for element in operators {
                    switch element.key {
                    case "$gt": interval.low = ServerText.value(element.value); interval.lowInclusive = false
                    case "$gte": interval.low = ServerText.value(element.value); interval.lowInclusive = true
                    case "$lt": interval.high = ServerText.value(element.value); interval.highInclusive = false
                    case "$lte": interval.high = ServerText.value(element.value); interval.highInclusive = true
                    default: break
                    }
                }
                intervals = [interval]
            }
        case .regex(let regex)?:
            let prefix = String(regex.pattern.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" })
            intervals = [("\"\(prefix)\"", true, "{}", false), point(.regex(regex))]
        case let value?:
            intervals = [point(value)]
        }
        if descending { intervals = intervals.reversed().map { ($0.high, $0.highInclusive, $0.low, $0.lowInclusive) } }
        return intervals.map { ($0.lowInclusive ? "[" : "(") + $0.low + ", " + $0.high + ($0.highInclusive ? "]" : ")") }
    }

    private func scanStatistics(_ access: Access, filter: BSONDocument, collection: StoredCollection?, matched: Int) -> ScanStatistics {
        let documents = collection?.documents ?? []
        switch access {
        case .endOfFile:
            return ScanStatistics(keys: 0, documents: 0, works: 1)
        case .collectionScan:
            return ScanStatistics(keys: 0, documents: documents.count, works: documents.count + 1)
        case .indexScan(let index, _):
            // The keys in bounds: documents whose leading indexed field passes its condition.
            let conditions = Self.indexableConditions(filter)
            guard case .document(let key)? = index["key"], let field = key.keys.first, let condition = conditions[field],
                  let matcher = try? QueryMatcher([field: condition]) else {
                return ScanStatistics(keys: documents.count, documents: documents.count, works: documents.count + 1)
            }
            let inBounds = documents.reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
            return ScanStatistics(keys: inBounds, documents: inBounds, works: inBounds + 1)
        }
    }

    /// The scan, and the FETCH above an index scan.
    private func baseLayers(_ access: Access, filter: BSONDocument, collection: StoredCollection?, scan: ScanStatistics) -> [PlanLayer] {
        let parsed = Self.parsedQuery(filter)
        let matched: Int
        if let collection, let matcher = try? QueryMatcher(filter) {
            matched = collection.documents.reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
        } else {
            matched = 0
        }
        switch access {
        case .endOfFile:
            return [PlanLayer(stage: "EOF", fields: [:], returned: 0, works: 1)]
        case .collectionScan:
            var fields = BSONDocument()
            if !parsed.isEmpty { fields.append("filter", .document(parsed)) }
            fields.append("direction", .string("forward"))
            return [PlanLayer(stage: "COLLSCAN", fields: fields, returned: matched, works: scan.works,
                              statistics: ["docsExamined": .integer(scan.documents)])]
        case .indexScan(let index, let bounds):
            let key = index["key"]?.documentValue ?? [:]
            let scanFields: BSONDocument = [
                "keyPattern": .document(key),
                "indexName": index["name"] ?? .string(""),
                "isMultiKey": .bool(false),
                "multiKeyPaths": .document(BSONDocument(elements: key.keys.map { BSONElement(key: $0, value: .array([])) })),
                "isUnique": .bool(index["unique"]?.isTruthyQueryFlag == true || index["name"] == .string("_id_")),
                "isSparse": .bool(index["sparse"]?.isTruthyQueryFlag == true),
                "isPartial": .bool(index["partialFilterExpression"] != nil),
                "indexVersion": .int32(2),
                "direction": .string("forward"),
                "indexBounds": .document(bounds),
            ]
            let indexScan = PlanLayer(stage: "IXSCAN", fields: scanFields, returned: scan.keys, works: scan.works,
                                      statistics: ["keysExamined": .integer(scan.keys), "seeks": .int32(1), "dupsTested": .int32(0), "dupsDropped": .int32(0)])
            var fetchFields = BSONDocument()
            let covered = Set(key.keys)
            if filter.keys.contains(where: { !covered.contains($0) }) || filter.values.contains(where: { value in
                if case .document(let operators) = value, QueryMatcher.isOperatorDocument(operators) { return true }
                return false
            }) {
                if !parsed.isEmpty { fetchFields.append("filter", .document(parsed)) }
            }
            let fetch = PlanLayer(stage: "FETCH", fields: fetchFields, returned: matched, works: scan.works,
                                  statistics: ["docsExamined": .integer(scan.documents), "alreadyHasObj": .int32(0)])
            return [indexScan, fetch]
        }
    }

    /// Nests layers (innermost first) into explain's `inputStage` tree.
    private func nest(_ layers: [PlanLayer], withStatistics: Bool) -> BSONDocument {
        var current: BSONDocument?
        for layer in layers {
            var stage: BSONDocument = ["stage": .string(layer.stage)]
            for element in layer.fields { stage.append(element.key, element.value) }
            if withStatistics {
                stage.append("nReturned", .integer(layer.returned))
                stage.append("executionTimeMillisEstimate", .int32(0))
                stage.append("works", .integer(layer.works))
                stage.append("advanced", .integer(layer.returned))
                stage.append("needTime", .integer(max(layer.works - layer.returned - 1, 0)))
                stage.append("needYield", .int32(0))
                stage.append("saveState", .int32(0))
                stage.append("restoreState", .int32(0))
                stage.append("isEOF", .int32(1))
                for element in layer.statistics { stage.append(element.key, element.value) }
            }
            if let current { stage.append("inputStage", .document(current)) }
            current = stage
        }
        guard var outermost = current else { return [:] }
        outermost = BSONDocument(elements: [BSONElement(key: "isCached", value: .bool(false))] + outermost.elements)
        return outermost
    }

    private func queryPlanner(namespace: String, filter: BSONDocument, layers: [PlanLayer]) -> BSONDocument {
        let shape = Self.shapeText(filter)
        return [
            "namespace": .string(namespace),
            "parsedQuery": .document(Self.parsedQuery(filter)),
            "indexFilterSet": .bool(false),
            "queryHash": .string(Self.shortHash(shape)),
            "planCacheShapeHash": .string(Self.shortHash(shape)),
            "planCacheKey": .string(Self.shortHash(namespace + shape)),
            "optimizationTimeMillis": .int32(0),
            "maxIndexedOrSolutionsReached": .bool(false),
            "maxIndexedAndSolutionsReached": .bool(false),
            "maxScansToExplodeReached": .bool(false),
            "prunedSimilarIndexes": .bool(false),
            "winningPlan": .document(nest(layers, withStatistics: false)),
            "rejectedPlans": .array([]),
        ]
    }

    private func executionStats(layers: [PlanLayer], returned: Int, elapsed: Duration, scan: ScanStatistics, verbosity: ExplainVerbosity) -> BSONDocument {
        let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        var stats: BSONDocument = [
            "executionSuccess": .bool(true),
            "nReturned": .integer(returned),
            "executionTimeMillis": .int32(Int32(clamping: milliseconds)),
            "totalKeysExamined": .integer(scan.keys),
            "totalDocsExamined": .integer(scan.documents),
            "executionStages": .document(nest(layers, withStatistics: true)),
        ]
        if verbosity == .allPlansExecution { stats.append("allPlansExecution", .array([])) }
        return stats
    }

    private func appendTrailer(to reply: inout BSONDocument, filter: BSONDocument, described: BSONDocument?) {
        reply.append("queryShapeHash", .string(HexCoding.encode(SHA256.hash(data: Data(Self.shapeText(filter).utf8))).uppercased()))
        if let described { reply.append("command", .document(described)) }
        reply.append("serverInfo", .document([
            "host": .string(configuration.hostName), "port": .integer(configuration.port),
            "version": .string(Self.version), "gitVersion": .string("puggledb-sample"),
        ]))
        reply.append("serverParameters", .document([
            "internalQueryFacetBufferSizeBytes": .int32(104_857_600),
            "internalQueryFacetMaxOutputDocSizeBytes": .int32(104_857_600),
            "internalLookupStageIntermediateDocumentMaxSizeBytes": .int32(104_857_600),
            "internalDocumentSourceGroupMaxMemoryBytes": .int32(104_857_600),
            "internalQueryMaxBlockingSortMemoryUsageBytes": .int32(104_857_600),
            "internalQueryProhibitBlockingMergeOnMongoS": .int32(0),
            "internalQueryMaxAddToSetBytes": .int32(104_857_600),
            "internalDocumentSourceSetWindowFieldsMaxMemoryBytes": .int32(104_857_600),
            "internalQueryFrameworkControl": .string("trySbeRestricted"),
        ]))
        reply.append("ok", .double(1))
    }

    /// The filter as the planner restates it: each condition as `{ field: { $op: value } }`, several under `$and`.
    static func parsedQuery(_ filter: BSONDocument) -> BSONDocument {
        var clauses: [BSONDocument] = []
        for element in filter where element.key != "$comment" {
            switch element.key {
            case "$and":
                for case .document(let part) in element.value.arrayValue ?? [] {
                    let parsed = parsedQuery(part)
                    if case .array(let nested)? = parsed["$and"], parsed.count == 1 {
                        clauses += nested.compactMap(\.documentValue)
                    } else if !parsed.isEmpty {
                        clauses.append(parsed)
                    }
                }
            case "$or", "$nor":
                let parts = (element.value.arrayValue ?? []).compactMap(\.documentValue).map { BSONValue.document(parsedQuery($0)) }
                clauses.append([element.key: .array(parts)])
            default:
                if case .document(let operators) = element.value, QueryMatcher.isOperatorDocument(operators) {
                    for operation in operators where operation.key != "$options" {
                        if operation.key == "$regex", let options = operators["$options"] {
                            clauses.append([element.key: .document(["$regex": operation.value, "$options": options])])
                        } else {
                            clauses.append([element.key: .document([operation.key: operation.value])])
                        }
                    }
                } else if case .regex = element.value {
                    clauses.append([element.key: .document(["$regex": element.value])])
                } else {
                    clauses.append([element.key: .document(["$eq": element.value])])
                }
            }
        }
        if clauses.count == 1 { return clauses[0] }
        return clauses.isEmpty ? [:] : ["$and": .array(clauses.map(BSONValue.document))]
    }

    /// The filter's shape: its fields and operators, without values.
    private static func shapeText(_ filter: BSONDocument) -> String {
        func shape(_ value: BSONValue) -> String {
            switch value {
            case .document(let document): "{" + document.map { "\($0.key):\(shape($0.value))" }.joined(separator: ",") + "}"
            case .array(let elements): "[" + elements.map(shape).joined(separator: ",") + "]"
            default: "?"
            }
        }
        return shape(.document(filter))
    }

    /// Eight hex digits (FNV-1a), like a plan cache hash.
    private static func shortHash(_ text: String) -> String {
        var hash: UInt32 = 0x811C_9DC5
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        return HexCoding.encode([UInt8(hash >> 24), UInt8(hash >> 16 & 0xFF), UInt8(hash >> 8 & 0xFF), UInt8(hash & 0xFF)]).uppercased()
    }
}

extension BSONDocument {
    /// The documents' values, in order.
    fileprivate var values: [BSONValue] { elements.map(\.value) }
}
