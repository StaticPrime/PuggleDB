import Foundation

/// Makes one side of a comparison like the other, a document or a field at a time, then reads both sides back to say
/// what differs now.
///
/// Both sides are read by the difference's match values with `find` commands that go to the primary, so what's read
/// back is what was just written, whatever the connection's read preference. A document is looked up by match
/// values equal as MongoDB compares them, the same way the comparison paired them, and the comparison's filter
/// doesn't apply: these are the documents the difference is about.
struct CompareSync {
    let result: CompareResult
    let sourceSession: any MongoSession
    let targetSession: any MongoSession

    /// Documents looked up for one key: more than one is already too many to pick from.
    static let lookupLimit = 101

    private struct Side {
        let session: any MongoSession
        let namespace: CollectionNamespace
    }

    private var source: Side { Side(session: sourceSession, namespace: result.source) }
    private var target: Side { Side(session: targetSession, namespace: result.target) }
    private var fields: [String] { DataCompare.keyFields(result.options) }

    // MARK: Syncing

    func copyDocument(_ difference: DocumentDifference, _ direction: DataCompare.Direction) async throws -> DocumentDifference? {
        let (from, to) = direction == .toTarget ? (source, target) : (target, source)
        try refuseIfReadOnly(to)
        let document = try await onlyDocument(difference.key, on: from, missing: "There’s no document in \(from.namespace) with \(keyText(difference.key)) to copy. "
            + "Compare again to see what’s there now.")
        if fields == ["_id"], let id = document["_id"] {
            let replacement = UpdateStatement(filter: ["_id": id], update: .replacement(try EncodedDocument(document)), upsert: true)
            try check(try await to.session.update([replacement], in: to.namespace, options: WriteOptions()), on: to)
        } else {
            let existing = try await documents(difference.key, on: to)
            switch existing.count {
            case 0:
                let inserted = try await to.session.insert(try RawDocumentBatch([document]), into: to.namespace, options: WriteOptions())
                try check(inserted, on: to)
            case 1:
                guard let id = existing[0]["_id"] else { throw DataCompareError("The document in \(to.namespace) has no _id, so it can’t be replaced.") }
                var replacement = document
                // The changed side keeps its own _id: the one field of the document that isn't copied.
                if replacement["_id"] != nil {
                    replacement["_id"] = id
                } else {
                    replacement = BSONDocument(elements: [BSONElement(key: "_id", value: id)] + replacement.elements)
                }
                let statement = UpdateStatement(filter: ["_id": id], update: .replacement(try EncodedDocument(replacement)))
                try check(try await to.session.update([statement], in: to.namespace, options: WriteOptions()), on: to)
            default:
                throw several(difference.key, on: to)
            }
        }
        return try await current(difference.key)
    }

    func deleteDocument(_ difference: DocumentDifference, from side: DataCompare.Direction) async throws -> DocumentDifference? {
        let (from, document) = side == .toTarget ? (target, difference.target) : (source, difference.source)
        try refuseIfReadOnly(from)
        guard let id = document?["_id"] else { throw DataCompareError("There’s no document in \(from.namespace) to delete.") }
        let deleted = try await from.session.delete([DeleteStatement(filter: ["_id": id], limit: .one)], in: from.namespace, options: WriteOptions())
        try check(deleted, on: from)
        return try await current(difference.key)
    }

    func copyField(_ field: FieldDifference, of difference: DocumentDifference, _ direction: DataCompare.Direction) async throws -> DocumentDifference? {
        let (from, to) = direction == .toTarget ? (source, target) : (target, source)
        try refuseIfReadOnly(to)
        let parts = FieldPath(dotted: field.path).keys
        guard parts.first != "_id" else { throw DataCompareError("A document’s _id can’t be changed, so it can’t be copied.") }
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0.hasPrefix("$") }) else {
            throw DataCompareError("“\(field.path)” can’t be named in an update, so it can only be copied with its document. Copy the whole document instead.")
        }
        let copying = try await onlyDocument(difference.key, on: from, missing: "There’s no document in \(from.namespace) with \(keyText(difference.key)) "
            + "to copy the field from. Compare again to see what’s there now.")
        let receiving = try await onlyDocument(difference.key, on: to, missing: "There’s no document in \(to.namespace) with \(keyText(difference.key)) "
            + "to copy the field into. Copy the whole document instead.")
        guard let id = receiving["_id"] else { throw DataCompareError("The document in \(to.namespace) has no _id, so it can’t be changed.") }
        // An array's item is copied as the whole array: $unset would leave a null in its place, and $set past the end
        // would pad the array with nulls.
        var path = parts
        while path.count > 1 {
            let parent = FieldPath(Array(path.dropLast()))
            guard copying.value(at: parent)?.arrayValue != nil || receiving.value(at: parent)?.arrayValue != nil else { break }
            path = parent.keys
        }
        let dotted = path.joined(separator: ".")
        let update: BSONDocument = if let value = copying.value(at: FieldPath(path)) {
            ["$set": .document([dotted: value])]
        } else {
            ["$unset": .document([dotted: .string("")])]
        }
        let statement = UpdateStatement(filter: ["_id": id], update: .operators(update))
        try check(try await to.session.update([statement], in: to.namespace, options: WriteOptions()), on: to)
        return try await current(difference.key)
    }

    // MARK: Reading back

    /// The difference between the documents each side has with the key now, or nil when they're the same.
    private func current(_ key: BSONDocument) async throws -> DocumentDifference? {
        let sources = try await documents(key, on: source)
        let targets = try await documents(key, on: target)
        for (documents, side) in [(sources, source), (targets, target)] where documents.count > 1 {
            throw DataCompareError("The change was made, but several documents in \(side.namespace) now have \(keyText(key)). Compare again to see them.")
        }
        return DocumentComparison(result.options).difference(key: key, source: sources.first, target: targets.first)
    }

    /// The one document a side has with the key; an error when it has none, or several.
    private func onlyDocument(_ key: BSONDocument, on side: Side, missing: String) async throws -> BSONDocument {
        let found = try await documents(key, on: side)
        guard found.count <= 1 else { throw several(key, on: side) }
        guard let document = found.first else { throw DataCompareError(missing) }
        return document
    }

    /// The documents a side has with the key, read from the primary. The query asks for each match field's value with
    /// `$eq` (or for its absence), which also finds arrays holding the value; those are left out here, so only
    /// documents whose match values equal the key are returned.
    private func documents(_ key: BSONDocument, on side: Side) async throws -> [BSONDocument] {
        var filter = BSONDocument()
        for field in fields {
            filter.append(field, .document(key[field].map { ["$eq": $0] } ?? ["$exists": .bool(false)]))
        }
        var command: BSONDocument = [
            "find": .string(side.namespace.collection),
            "filter": .document(filter),
            "limit": .integer(Self.lookupLimit),
            "singleBatch": .bool(true),
        ]
        if side.session.server.maxWireVersion >= 5 { command.append("collation", .document(["locale": .string("simple")])) }
        command.append("maxTimeMS", .integer(CommandBuilder.defaultFindMaxTimeMS))
        command.append("comment", .string(CommandBuilder.defaultComment))
        let reply = try await side.session.runCommand(command, on: side.namespace.database)
        let found = reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.compactMap(\.documentValue) ?? []
        return found.filter { BSONValue.document(DataCompare.key(of: $0, fields: fields)).isEquivalent(to: .document(key)) }
    }

    // MARK: Checks

    private func refuseIfReadOnly(_ side: Side) throws {
        if side.session.profile.isReadOnly { throw DatabaseError.readOnly }
    }

    /// A write's statement errors and write-concern error, thrown as the server gave them; a duplicate `_id` in words
    /// of its own.
    private func check(_ result: WriteResult, on side: Side) throws {
        if let failure = result.writeErrors.first {
            if failure.isDuplicateID {
                throw DataCompareError("Another document in \(side.namespace) already has this document’s _id, so it can’t be copied there.")
            }
            throw DatabaseError.server(failure.error)
        }
        if let concern = result.writeConcernError {
            throw DatabaseError.server(ServerError(code: concern.code, codeName: concern.codeName,
                                                   message: "The change was made, but the server couldn’t confirm it as the write concern asks: \(concern.message)",
                                                   errorLabels: concern.errorLabels))
        }
    }

    private func several(_ key: BSONDocument, on side: Side) -> DataCompareError {
        DataCompareError("Several documents in \(side.namespace) have \(keyText(key)), so PuggleDB can’t tell which one to change. Compare again to see them.")
    }

    /// "_id 7", "sku "A-1" and region "eu"", "no sku", as messages name a key.
    private func keyText(_ key: BSONDocument) -> String {
        let parts = fields.map { field in key[field].map { "\(field) \(ShellSyntax.format($0))" } ?? "no \(field)" }
        return TransferText.list(parts)
    }
}
