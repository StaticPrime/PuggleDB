/// How often an index has been used, as `$indexStats` reports it in `accesses`.
struct IndexUsage: Sendable {
    var operations: Int64 = 0
    /// Since when: the index's creation, or the server's start for the indexes it started with (and `_id_`).
    var since: BSONDate
}

/// What `$indexStats` counts. An operation uses at most one index, the one a planner would pick: the index its `hint`
/// names; otherwise the index whose leading fields its filter constrains most (equality, ranges, `$in`, prefix
/// regular expressions, at the top level or in a top-level `$and`), the first in listing order on a tie, as explain
/// picks it; otherwise, for a find or an aggregation, an index whose first field is the sort's first field; failing
/// those, a wildcard index covering a filtered field. Hidden indexes are never used, and partial, sparse, text and
/// geospatial ones only when hinted, since only a filter that implies them (or their own operators) may use them.
///
/// Finds, counts, distincts, aggregations (their leading `$match` and `$sort` stages), and the filters of updates,
/// deletes and findAndModify count, as on a real server; explain doesn't.
extension InMemoryMongoServer {
    func recordIndexUse(database: String, collection name: String, filter: BSONDocument, sort: BSONDocument? = nil, hint: BSONValue? = nil) {
        guard var stored = collection(database, name), stored.kind != .view,
              let index = indexUsed(filter: filter, sort: sort, hint: hint, in: stored),
              let indexName = index["name"]?.stringValue else { return }
        var usage = stored.indexUsage[indexName] ?? IndexUsage(since: BSONDate(startDate))
        usage.operations += 1
        stored.indexUsage[indexName] = usage
        storage[database]?.collections[name] = stored
    }

    /// A pipeline's leading `$match` filters, and its sort when a `$sort` comes before anything else does.
    static func leadingQuery(_ stages: [BSONDocument]) -> (filter: BSONDocument, sort: BSONDocument?) {
        var filters: [BSONDocument] = []
        var sort: BSONDocument?
        for stage in stages {
            guard stage.count == 1 else { break }
            if case .document(let filter)? = stage["$match"] {
                filters.append(filter)
                continue
            }
            if case .document(let order)? = stage["$sort"] { sort = order }
            break
        }
        let filter: BSONDocument = filters.count == 1 ? filters[0] : filters.isEmpty ? [:] : ["$and": .array(filters.map(BSONValue.document))]
        return (filter, sort)
    }

    private func indexUsed(filter: BSONDocument, sort: BSONDocument?, hint: BSONValue?, in collection: StoredCollection) -> BSONDocument? {
        if let hint {
            return Self.isNaturalHint(hint) ? nil : hintedIndex(hint, in: collection)
        }
        let candidates = allIndexes(collection).filter(Self.isPlannable)
        let conditions = Self.indexableConditions(filter)
        var best: (index: BSONDocument, score: Int)?
        for index in candidates {
            guard case .document(let key)? = index["key"] else { continue }
            var score = 0
            for field in key.keys {
                guard conditions[field] != nil else { break }
                score += 1
            }
            if score > (best?.score ?? 0) { best = (index, score) }
        }
        if let best { return best.index }
        if let first = sort?.keys.first, !first.hasPrefix("$") {
            if let index = candidates.first(where: { $0["key"]?.documentValue?.keys.first == first }) { return index }
        }
        return allIndexes(collection).first { index in
            guard index["hidden"]?.isTruthyQueryFlag != true, let path = index["key"]?.documentValue?.keys.first,
                  IndexDefinition.isWildcardPath(path) else { return false }
            let prefix = String(path.dropLast(3))
            return conditions.keys.contains { $0 != "_id" && (prefix.isEmpty || $0.hasPrefix(prefix)) }
        }
    }

    /// Whether the planner may pick the index for any filter: it isn't hidden, partial or sparse, and its fields are
    /// plain ones (ascending, descending or hashed).
    private static func isPlannable(_ index: BSONDocument) -> Bool {
        guard index["hidden"]?.isTruthyQueryFlag != true, index["partialFilterExpression"] == nil,
              index["sparse"]?.isTruthyQueryFlag != true, case .document(let key)? = index["key"] else { return false }
        return key.allSatisfy { element in
            if case .string(let kind) = element.value { return kind == "hashed" }
            return !IndexDefinition.isWildcardPath(element.key)
        }
    }
}
