import Foundation

/// `$out` and `$merge`: an aggregation's last stage writing its results to a collection, as MongoDB 8.0 does it.
extension InMemoryMongoServer {
    /// Splits off a pipeline's writing stage. `$out` and `$merge` must come last, as on a real server.
    static func writingStage(_ stages: [BSONDocument]) throws(ServerError) -> (stages: [BSONDocument], write: BSONDocument?) {
        for (index, stage) in stages.enumerated() {
            guard let name = stage.keys.first, name == "$out" || name == "$merge" else { continue }
            guard index == stages.count - 1 else { throw .location(40601, "\(name) can only be the final stage in the pipeline") }
            return (Array(stages.dropLast()), stage)
        }
        return (stages, nil)
    }

    /// Writes an aggregation's results with its `$out` or `$merge` stage.
    func write(_ results: [BSONDocument], with stage: BSONDocument, database: String) throws(ServerError) {
        guard let name = stage.keys.first, let value = stage[name] else { return }
        if name == "$out" {
            try out(results, value, database: database)
        } else {
            try merge(results, value, database: database)
        }
    }

    /// The collection a writing stage names: `"name"` (in the aggregation's database) or `{ db, coll }`.
    private static func target(_ value: BSONValue, database: String, stage: String) throws(ServerError) -> (database: String, collection: String) {
        switch value {
        case .string(let name):
            return (database, name)
        case .document(let target):
            guard case .string(let name)? = target["coll"] else {
                throw .failedToParse("\(stage) needs a 'coll' field naming the collection to write to")
            }
            if let other = target["db"], case .string(let targetDatabase) = other { return (targetDatabase, name) }
            return (database, name)
        default:
            throw .location(16990, "\(stage) only supports a string or object argument, but found \(value.type.queryAlias)")
        }
    }

    /// The collection to write into, empty if it doesn't exist yet. Views and time-series collections can't be written
    /// to this way.
    private func writableCollection(_ database: String, _ name: String) throws(ServerError) -> StoredCollection {
        try Self.validateNamespace(database: database, collection: name)
        let namespace = "\(database).\(name)"
        guard let existing = collection(database, name) else {
            return StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: namespace))
        }
        guard existing.kind == .collection else { throw .viewNotCollection(namespace) }
        return existing
    }

    /// `$out` replaces the collection's documents with the results, keeping its indexes, all or nothing.
    private func out(_ results: [BSONDocument], _ value: BSONValue, database: String) throws(ServerError) {
        let (targetDatabase, name) = try Self.target(value, database: database, stage: "$out")
        var target = try writableCollection(targetDatabase, name)
        target.documents = []
        var unique = UniqueIndexes(collection: target, namespace: "\(targetDatabase).\(name)")
        for document in results {
            let prepared = try prepareForInsert(document, into: target)
            do {
                try unique.check(prepared)
            } catch {
                throw error.error
            }
            unique.add(prepared)
            target.documents.append(prepared)
        }
        storage[targetDatabase, default: StoredDatabase()].collections[name] = target
    }

    /// `$merge` puts each result into the collection, matched on `on` (`_id` unless another uniquely indexed field
    /// list is named): matched documents are merged (or replaced, kept, or refused), the others inserted (or
    /// discarded, or refused). Pipelines in `whenMatched` aren't supported.
    private func merge(_ results: [BSONDocument], _ value: BSONValue, database: String) throws(ServerError) {
        let into: BSONValue
        var on = ["_id"]
        var whenMatched = "merge"
        var whenNotMatched = "insert"
        switch value {
        case .string:
            into = value
        case .document(let options):
            guard let target = options["into"] else { throw .location(40414, "BSON field '$merge.into' is missing but a required field") }
            into = target
            switch options["on"] {
            case nil: break
            case .string(let field)?: on = [field]
            case .array(let fields)?:
                on = fields.compactMap(\.stringValue)
                guard !on.isEmpty, on.count == fields.count else { throw .badValue("$merge 'on' array must contain at least one field name, all strings") }
            case let other?:
                throw .typeMismatch("BSON field '$merge.on' is the wrong type '\(other.type.queryAlias)', expected types '[string, array]'")
            }
            switch options["whenMatched"] {
            case nil: break
            case .string(let mode)? where ["replace", "keepExisting", "merge", "fail"].contains(mode): whenMatched = mode
            case .array?: throw .unsupported("$merge with a pipeline in whenMatched")
            case let other?: throw .badValue("Enumeration value '\(ServerText.value(other))' for field 'whenMatched' is not a valid value.")
            }
            switch options["whenNotMatched"] {
            case nil: break
            case .string(let mode)? where ["insert", "discard", "fail"].contains(mode): whenNotMatched = mode
            case let other?: throw .badValue("Enumeration value '\(ServerText.value(other))' for field 'whenNotMatched' is not a valid value.")
            }
        default:
            throw .location(51182, "$merge only supports a string or object argument, but found \(value.type.queryAlias)")
        }
        let (targetDatabase, name) = try Self.target(into, database: database, stage: "$merge")
        var target = try writableCollection(targetDatabase, name)
        let namespace = "\(targetDatabase).\(name)"
        if on != ["_id"] {
            // Matching on other fields needs a unique index on exactly them, so a result matches at most one document.
            let fields = Set(on)
            let indexed = target.indexes.contains { index in
                index["unique"]?.isTruthyQueryFlag == true && Set(index["key"]?.documentValue?.keys ?? []) == fields
            }
            guard indexed else { throw .location(51183, "Cannot find index to verify that join fields will be unique") }
        }
        var unique = UniqueIndexes(collection: target, namespace: namespace)
        for result in results {
            var document = result
            if on == ["_id"], document["_id"] == nil {
                document = BSONDocument(elements: [BSONElement(key: "_id", value: .objectId(makeObjectId()))] + document.elements)
            }
            var keys: [BSONValue] = []
            for field in on {
                guard let key = DocumentPath.plainValue(DocumentPath.components(field), in: document), key != .null, key != .undefined, key.arrayValue == nil else {
                    throw .location(51132, "$merge write error: 'on' field '\(field)' cannot be missing, null, undefined or an array")
                }
                keys.append(key)
            }
            let match = target.documents.firstIndex { existing in
                zip(on, keys).allSatisfy { field, key in
                    DocumentPath.plainValue(DocumentPath.components(field), in: existing).map { BSONValue.compare($0, key) == .orderedSame } ?? false
                }
            }
            if let match {
                let existing = target.documents[match]
                let updated: BSONDocument
                switch whenMatched {
                case "keepExisting":
                    continue
                case "fail":
                    throw ServerError(code: 11000, codeName: "DuplicateKey",
                                      message: "E11000 duplicate key error collection: \(namespace) index: _id_ dup key: { _id: \(ServerText.value(existing["_id"] ?? .null)) }")
                case "replace":
                    updated = UpdateApplier.movingIDToFront(document)
                default:
                    var merged = existing
                    for element in document.elements { merged[element.key] = element.value }
                    updated = merged
                }
                unique.remove(existing)
                let prepared = try prepareForInsert(updated, into: target)
                do {
                    try unique.check(prepared)
                } catch {
                    unique.add(existing)
                    throw error.error
                }
                unique.add(prepared)
                target.documents[match] = prepared
            } else {
                switch whenNotMatched {
                case "discard":
                    continue
                case "fail":
                    throw .location(13113, "$merge could not find a matching document in the target collection for at least one document in the source collection")
                default:
                    let prepared = try prepareForInsert(document, into: target)
                    do {
                        try unique.check(prepared)
                    } catch {
                        throw error.error
                    }
                    unique.add(prepared)
                    target.documents.append(prepared)
                }
            }
        }
        storage[targetDatabase, default: StoredDatabase()].collections[name] = target
    }
}
