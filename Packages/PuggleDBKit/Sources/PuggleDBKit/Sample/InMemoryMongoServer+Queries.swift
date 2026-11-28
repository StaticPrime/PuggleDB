import Foundation

/// find, getMore, killCursors, count, distinct and aggregate.
extension InMemoryMongoServer {
    /// A find's results, with what explain reports about getting them.
    struct FindOutcome {
        var documents: [BSONDocument]
        /// Documents the filter was tried on.
        var examined: Int
        /// Documents the filter matched, before skip and limit.
        var matched: Int
    }

    func find(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let namespace = "\(database).\(name)"
        let skip = try fields.nonNegative("skip") ?? 0
        let limit = try fields.nonNegative("limit") ?? 0
        let batchSize = try fields.nonNegative("batchSize")
        let singleBatch = try fields.bool("singleBatch") ?? false
        if try fields.bool("tailable") == true { throw .unsupported("tailable cursors") }
        try checkHint(command["hint"], database: database, collection: name)
        let filter = try fields.document("filter") ?? [:]
        let sort = try fields.document("sort")
        let outcome = try runFind(
            database: database, collection: name, filter: filter,
            projection: try fields.document("projection"), sort: sort, skip: skip, limit: limit
        )
        recordIndexUse(database: database, collection: name, filter: filter, sort: sort, hint: command["hint"])
        return cursorReply(outcome.documents, namespace: namespace, batchSize: batchSize ?? 101, singleBatch: singleBatch)
    }

    func runFind(
        database: String, collection name: String, filter: BSONDocument, projection: BSONDocument?, sort: BSONDocument?,
        skip: Int, limit: Int
    ) throws(ServerError) -> FindOutcome {
        let namespace = "\(database).\(name)"
        let matcher = try QueryMatcher(filter)
        let projector = try projection.map { projection throws(ServerError) in try QueryProjection(projection, flavor: .find) }
        let source = try readableDocuments(database, name)
        var matched: [(document: BSONDocument, position: Int?)] = []
        for document in source {
            var position: Int?
            if matcher.matches(document, position: &position) { matched.append((document, position)) }
        }
        let matchedCount = matched.count
        if let sort, !sort.isEmpty {
            if let natural = sort["$natural"] {
                if let direction = NumericValue(natural)?.doubleValue, direction < 0 { matched.reverse() }
            } else {
                matched = try SortSpecification(sort).sorted(matched) { $0.document }
            }
        }
        var window = matched.dropFirst(skip)
        if limit > 0 { window = window.prefix(limit) }
        let now = now
        let documents = try window.map { item throws(ServerError) -> BSONDocument in
            guard let projector else { return item.document }
            do throws(ServerError) {
                return try projector.apply(to: item.document, position: item.position, now: now)
            } catch {
                throw error.prefixed("Executor error during find command: \(namespace) :: caused by :: ")
            }
        }
        return FindOutcome(documents: documents, examined: source.count, matched: matchedCount)
    }

    /// A `hint` must name an existing index (by name or key pattern), or `$natural`.
    func checkHint(_ hint: BSONValue?, database: String, collection name: String) throws(ServerError) {
        guard let hint, let collection = collection(database, name), collection.kind != .view else { return }
        if hintedIndex(hint, in: collection) == nil, !Self.isNaturalHint(hint) {
            throw .badValue("error processing query: ns=\(database).\(name) planner returned error :: caused by :: hint provided does not correspond to an existing index")
        }
    }

    static func isNaturalHint(_ hint: BSONValue) -> Bool {
        if case .document(let document) = hint, document.keys.first == "$natural" { return true }
        return false
    }

    /// The index a hint names; a hidden index can't be hinted, as the planner doesn't see it.
    func hintedIndex(_ hint: BSONValue, in collection: StoredCollection) -> BSONDocument? {
        let visible = allIndexes(collection).filter { $0["hidden"]?.isTruthyQueryFlag != true }
        switch hint {
        case .string(let name): return visible.first { $0["name"]?.stringValue == name }
        case .document(let key) where !key.isEmpty:
            return visible.first { $0["key"].map { $0.isEquivalent(to: .document(key)) } == true }
        default: return nil
        }
    }

    func getMore(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        guard case .int64(let id)? = command["getMore"] else {
            throw .typeMismatch("BSON field 'getMore.getMore' is the wrong type '\(command["getMore"]?.type.queryAlias ?? "missing")', expected type 'long'")
        }
        guard let collectionName = try fields.string("collection") else {
            throw .location(40414, "BSON field 'getMore.collection' is missing but a required field")
        }
        let batchSize = try fields.nonNegative("batchSize")
        guard var cursor = cursors[id] else {
            throw ServerError(code: 43, codeName: "CursorNotFound", message: "cursor id \(id) not found")
        }
        let namespace = "\(database).\(collectionName)"
        guard cursor.namespace == namespace else {
            throw .unauthorized("Requested getMore on namespace '\(namespace)', but cursor belongs to a different namespace \(cursor.namespace)")
        }
        let (batch, rest) = Self.batch(cursor.remaining, size: batchSize.flatMap { $0 > 0 ? $0 : nil })
        var replyID = id
        if rest.isEmpty {
            cursors[id] = nil
            replyID = 0
        } else {
            cursor.remaining = rest
            cursors[id] = cursor
        }
        let reply: BSONDocument = ["nextBatch": .array(batch.map(BSONValue.document)), "id": .int64(replyID), "ns": .string(namespace)]
        return ["cursor": .document(reply), "ok": .double(1)]
    }

    func killCursors(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        guard let values = try fields.array("cursors") else {
            throw .location(40414, "BSON field 'killCursors.cursors' is missing but a required field")
        }
        let namespace = "\(database).\(name)"
        var killed: [BSONValue] = []
        var notFound: [BSONValue] = []
        for value in values {
            guard case .int64(let id) = value else {
                throw .typeMismatch("BSON field 'killCursors.cursors' is the wrong type '\(value.type.queryAlias)', expected type 'long'")
            }
            if let cursor = cursors[id], cursor.namespace == namespace {
                cursors[id] = nil
                killed.append(.int64(id))
            } else {
                notFound.append(.int64(id))
            }
        }
        return [
            "cursorsKilled": .array(killed), "cursorsNotFound": .array(notFound), "cursorsAlive": .array([]),
            "cursorsUnknown": .array([]), "ok": .double(1),
        ]
    }

    func count(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        let filter = try fields.document("query") ?? [:]
        let skip = try fields.integer("skip") ?? 0
        guard skip >= 0 else { throw .badValue("skip value is negative in count query") }
        let limit = Int(clamping: (try fields.integer("limit") ?? 0).magnitude)
        try checkHint(command["hint"], database: database, collection: name)
        let matcher = try QueryMatcher(filter)
        var count = try readableDocuments(database, name).reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
        recordIndexUse(database: database, collection: name, filter: filter, hint: command["hint"])
        count = max(count - skip, 0)
        if limit > 0 { count = min(count, limit) }
        return ["n": .integer(count), "ok": .double(1)]
    }

    func distinct(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try fields.collectionName()
        guard let key = try fields.string("key") else {
            throw .location(40414, "BSON field 'distinct.key' is missing but a required field")
        }
        let query = try fields.document("query") ?? [:]
        let matcher = try QueryMatcher(query)
        recordIndexUse(database: database, collection: name, filter: query)
        let path = DocumentPath.components(key)
        var seen: Set<BSONEquivalenceKey> = []
        var values: [BSONValue] = []
        for document in try readableDocuments(database, name) where matcher.matches(document) {
            for value in DocumentPath.distinctValues(path, in: document) where seen.insert(BSONEquivalenceKey(value)).inserted {
                values.append(value)
            }
        }
        values.sort { BSONValue.compare($0, $1) == .orderedAscending }
        return ["values": .array(values), "ok": .double(1)]
    }

    func aggregate(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        guard let pipelineValues = try fields.array("pipeline") else {
            throw .location(40414, "BSON field 'aggregate.pipeline' is missing but a required field")
        }
        var stages: [BSONDocument] = []
        for value in pipelineValues {
            guard case .document(let stage) = value else { throw .typeMismatch("Each element of the 'pipeline' array must be an object") }
            stages.append(stage)
        }
        let explains = try fields.bool("explain") ?? false
        let cursorSpecification = try fields.document("cursor")
        guard explains || cursorSpecification != nil else {
            throw .failedToParse("The 'cursor' option is required, except for aggregate with the explain argument")
        }
        let batchSize = try cursorSpecification.flatMap { cursor throws(ServerError) in try CommandFields(cursor).nonNegative("batchSize") }
        // A last `$out` or `$merge` writes the results instead of returning them.
        let write: BSONDocument?
        (stages, write) = try Self.writingStage(stages)
        let namespace: String
        var input: [BSONDocument]
        switch command["aggregate"] {
        case .string(let name)?:
            namespace = "\(database).\(name)"
            if let first = stages.first?.keys.first, first == "$collStats" || first == "$indexStats" {
                input = try statisticsStage(stages[0], database: database, collection: name)
                stages.removeFirst()
            } else {
                input = try readableDocuments(database, name)
                if !explains {
                    let query = Self.leadingQuery(stages)
                    recordIndexUse(database: database, collection: name, filter: query.filter, sort: query.sort, hint: command["hint"])
                }
            }
            if explains { return try explainAggregate(command, stages: stages, database: database, collection: name) }
        case let value? where value.isNumber && NumericValue(value)?.doubleValue == 1:
            namespace = "\(database).$cmd.aggregate"
            guard stages.first?.keys.first == "$documents" else {
                throw .invalidNamespace("{aggregate: 1} is not valid for '\(stages.first?.keys.first ?? "")'; a collection is required.")
            }
            input = []
        default:
            throw .typeMismatch("Invalid {aggregate: ...} value: must be a string or 1")
        }
        let pipeline = try AggregationPipeline(stages)
        let results: [BSONDocument]
        do {
            results = try pipeline.run(input, context: aggregationContext(database))
        } catch {
            throw error.prefixed("PlanExecutor error during aggregation :: caused by :: ")
        }
        if let write {
            try self.write(results, with: write, database: database)
            return cursorReply([], namespace: namespace, batchSize: batchSize ?? 101)
        }
        return cursorReply(results, namespace: namespace, batchSize: batchSize ?? 101)
    }

    /// `$collStats` and `$indexStats` as a pipeline's first stage: the documents they produce.
    private func statisticsStage(_ stage: BSONDocument, database: String, collection name: String) throws(ServerError) -> [BSONDocument] {
        let namespace = "\(database).\(name)"
        let host = "\(configuration.hostName):\(configuration.port)"
        guard let collection = collection(database, name) else {
            if stage.keys.first == "$indexStats" { return [] }
            throw .namespaceNotFound("Unable to retrieve storageStats in $collStats stage :: caused by :: Collection [\(namespace)] not found.")
        }
        guard collection.kind != .view else { throw .viewNotCollection(namespace) }
        if stage.keys.first == "$indexStats" {
            // Each index's uses since it was made, or since the server started (IndexUsage).
            return allIndexes(collection).map { index in
                let usage = index["name"]?.stringValue.flatMap { collection.indexUsage[$0] } ?? IndexUsage(since: BSONDate(startDate))
                return [
                    "name": index["name"] ?? .string(""), "key": index["key"] ?? .document([:]), "host": .string(host),
                    "accesses": .document(["ops": .int64(usage.operations), "since": .date(usage.since)]), "spec": .document(index),
                ]
            }
        }
        guard case .document(let options)? = stage["$collStats"] else {
            throw .location(5447000, "$collStats must take a nested object but found: \(ServerText.value(stage["$collStats"] ?? .null))")
        }
        var output: BSONDocument = ["ns": .string(namespace), "host": .string(host), "localTime": .date(now)]
        if options["latencyStats"] != nil {
            let empty: BSONDocument = ["latency": .int64(0), "ops": .int64(0)]
            output.append("latencyStats", .document(["reads": .document(empty), "writes": .document(empty), "commands": .document(empty), "transactions": .document(empty)]))
        }
        if case .document(let storageOptions)? = options["storageStats"] {
            let scale = max(storageOptions["scale"]?.exactInteger ?? 1, 1)
            output.append("storageStats", .document(storageStats(collection, namespace: namespace, scale: scale)))
        }
        if options["count"] != nil { output.append("count", .integer(collection.documents.count)) }
        if options["queryExecStats"] != nil {
            output.append("queryExecStats", .document(["collectionScans": .document(["total": .int64(0), "nonTailable": .int64(0)])]))
        }
        return [output]
    }
}
