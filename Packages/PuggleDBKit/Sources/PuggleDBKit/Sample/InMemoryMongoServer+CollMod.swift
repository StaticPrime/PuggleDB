import Foundation

/// `collMod`, as MongoDB 8.0 runs it for what the app changes: a collection's validation rules (`validator`, where
/// `{}` takes the rules away, `validationLevel`, `validationAction`), a view's `viewOn` and `pipeline`, and an index's
/// `hidden` and `expireAfterSeconds`, the index named by `name` or `keyPattern`. Replies report what an index change
/// did (`hidden_old`/`hidden_new`, `expireAfterSeconds_old`/`expireAfterSeconds_new`), and `listCollections` and
/// `listIndexes` show the changes. Errors are 8.0's: NamespaceNotFound, IndexNotFound, InvalidOptions, and the
/// validator's own. Its other options (converting an index to unique, pre- and post-images, a capped collection's
/// size, time series settings) aren't supported.
extension InMemoryMongoServer {
    /// Fields a `collMod` may carry that aren't options: the generic ones drivers add.
    private static let genericFields: Set<String> = [
        "collMod", "$db", "lsid", "$clusterTime", "$readPreference", "comment", "maxTimeMS", "writeConcern", "apiVersion",
        "apiStrict", "apiDeprecationErrors", "txnNumber", "$audit", "readConcern",
    ]

    /// MongoDB's other `collMod` options, which the sample server doesn't run.
    private static let unsupportedOptions: Set<String> = [
        "changeStreamPreAndPostImages", "expireAfterSeconds", "timeseries", "cappedSize", "cappedMax", "recordIdsReplicated",
        "dryRun", "collectionUUID", "timeseriesBucketsMayHaveMixedSchemaData",
    ]

    func collMod(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let name = try CommandFields(command).collectionName()
        for element in command where !Self.genericFields.contains(element.key) {
            switch element.key {
            case "validator", "validationLevel", "validationAction", "index", "viewOn", "pipeline": continue
            case let key where Self.unsupportedOptions.contains(key): throw .unsupported("collMod's '\(key)'")
            default:
                throw ServerError(code: 40415, codeName: "IDLUnknownField", message: "BSON field 'collMod.\(element.key)' is an unknown field.")
            }
        }
        guard var target = collection(database, name) else { throw .namespaceNotFound("ns does not exist") }
        if target.kind == .view {
            for option in ["index", "validator", "validationLevel", "validationAction"] where command[option] != nil {
                throw .invalidOptions("option not supported on a view: \(option)")
            }
            try modifyView(&target, command)
            storage[database]?.collections[name] = target
            updateSystemViews(database: database)
            return ["ok": .double(1)]
        }
        for option in ["pipeline", "viewOn"] where command[option] != nil {
            throw .invalidOptions("option only supported on a view: \(option)")
        }
        var rules = BSONDocument()
        for option in ["validator", "validationLevel", "validationAction"] {
            if let value = command[option] { rules.append(option, value) }
        }
        try DocumentValidation.checkOptions(rules, command: "collMod")
        var reply = BSONDocument()
        if case .document(let index)? = command["index"] {
            reply = try modifyIndex(&target, index, namespace: "\(database).\(name)")
        } else if let index = command["index"] {
            throw .typeMismatch("BSON field 'collMod.index' is the wrong type '\(index.type.queryAlias)', expected type 'object'")
        }
        if case .document(let validator)? = rules["validator"] {
            if validator.isEmpty {
                target.options["validator"] = nil
            } else {
                target.options["validator"] = .document(validator)
                // Setting rules makes their level and action explicit, as MongoDB lists them afterwards.
                if target.options["validationLevel"] == nil { target.options["validationLevel"] = .string("strict") }
                if target.options["validationAction"] == nil { target.options["validationAction"] = .string("error") }
            }
        }
        for option in ["validationLevel", "validationAction"] {
            if let value = rules[option] { target.options[option] = value }
        }
        storage[database]?.collections[name] = target
        reply.append("ok", .double(1))
        return reply
    }

    private func modifyView(_ view: inout StoredCollection, _ command: BSONDocument) throws(ServerError) {
        let fields = CommandFields(command)
        if let viewOn = command["viewOn"] {
            guard case .string(let source) = viewOn else {
                throw .typeMismatch("BSON field 'collMod.viewOn' is the wrong type '\(viewOn.type.queryAlias)', expected type 'string'")
            }
            view.options["viewOn"] = .string(source)
        }
        if let stageValues = try fields.array("pipeline") {
            var stages: [BSONDocument] = []
            for value in stageValues {
                guard case .document(let stage) = value else { throw .typeMismatch("Each element of the 'pipeline' array must be an object") }
                stages.append(stage)
            }
            _ = try AggregationPipeline(stages)
            view.options["pipeline"] = .array(stageValues)
        }
    }

    /// Hides or shows an index, or changes its TTL; the reply's fields say what it was and is.
    private func modifyIndex(_ collection: inout StoredCollection, _ specification: BSONDocument, namespace: String) throws(ServerError) -> BSONDocument {
        for element in specification where !["name", "keyPattern", "hidden", "expireAfterSeconds", "unique", "prepareUnique"].contains(element.key) {
            throw ServerError(code: 40415, codeName: "IDLUnknownField", message: "BSON field 'collMod.index.\(element.key)' is an unknown field.")
        }
        let name = specification["name"]
        let keyPattern = specification["keyPattern"]
        if name != nil, keyPattern != nil { throw .invalidOptions("Cannot specify both key pattern and name.") }
        let position: Int?
        switch (name, keyPattern) {
        case (.string(let indexName)?, _):
            position = allIndexes(collection).firstIndex { $0["name"]?.stringValue == indexName }
            if position == nil { throw ServerError(code: 27, codeName: "IndexNotFound", message: "cannot find index \(indexName) for ns \(namespace)") }
        case (_, .document(let key)?):
            position = allIndexes(collection).firstIndex { $0["key"].map { $0.isEquivalent(to: .document(key)) } == true }
            if position == nil {
                throw ServerError(code: 27, codeName: "IndexNotFound", message: "cannot find index \(ServerText.spacedDocument(key)) for ns \(namespace)")
            }
        default:
            throw .invalidOptions("Must specify either index name or key pattern.")
        }
        let hidden = specification["hidden"]
        let expiry = specification["expireAfterSeconds"]
        if specification["unique"] != nil || specification["prepareUnique"] != nil { throw .unsupported("collMod's 'index.unique' and 'index.prepareUnique'") }
        guard hidden != nil || expiry != nil else { throw .invalidOptions("no expireAfterSeconds, hidden, unique, or prepareUnique field") }
        // The `_id_` index comes first in `allIndexes` and isn't among `indexes`.
        let isIDIndex = collection.kind == .collection && position == 0
        var index = isIDIndex ? Self.idIndex : collection.indexes[(position ?? 0) - (collection.kind == .collection ? 1 : 0)]
        var reply = BSONDocument()
        if let expiry {
            guard expiry.isNumber, let number = NumericValue(expiry) else {
                throw .typeMismatch("BSON field 'collMod.index.expireAfterSeconds' is the wrong type '\(expiry.type.queryAlias)', expected types '[long, double, int, decimal']")
            }
            if isIDIndex { throw .invalidOptions("the _id field does not support TTL indexes") }
            let seconds = Int64(Swift.min(Swift.max(QueryMatcher.truncatedInteger(number) ?? 0, Int64(Int32.min)), Int64(Int32.max)))
            guard seconds >= 0 else { throw .invalidOptions("TTL index 'expireAfterSeconds' option cannot be less than 0") }
            if let old = index["expireAfterSeconds"]?.exactInteger { reply.append("expireAfterSeconds_old", .int64(Int64(old))) }
            reply.append("expireAfterSeconds_new", .int64(seconds))
            Self.set(&index, "expireAfterSeconds", .int32(Int32(seconds)), after: ["v", "key", "name", "unique", "sparse", "hidden", "partialFilterExpression"])
        }
        if let hidden {
            if isIDIndex { throw .badValue("can't hide _id index") }
            let old = index["hidden"]?.isTruthyQueryFlag == true
            let new = hidden.isTruthyQueryFlag
            if old != new {
                reply.append("hidden_old", .bool(old))
                reply.append("hidden_new", .bool(new))
                if new {
                    Self.set(&index, "hidden", .bool(true), after: ["v", "key", "name", "unique", "sparse"])
                } else {
                    index["hidden"] = nil
                }
            }
        }
        if !isIDIndex { collection.indexes[(position ?? 0) - (collection.kind == .collection ? 1 : 0)] = index }
        return reply
    }

    /// Sets a field in place, or adds it after the last of `preceding` the document has, as MongoDB orders an index's
    /// options.
    private static func set(_ document: inout BSONDocument, _ key: String, _ value: BSONValue, after preceding: [String]) {
        if document[key] != nil {
            document[key] = value
            return
        }
        var elements = document.elements
        let position = (elements.lastIndex { preceding.contains($0.key) }).map { $0 + 1 } ?? elements.endIndex
        elements.insert(BSONElement(key: key, value: value), at: position)
        document = BSONDocument(elements: elements)
    }
}
