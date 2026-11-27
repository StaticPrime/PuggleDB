/// Write replies. The `ok` check has passed by now; a write's per-statement failures are
/// inside the successful reply, and are read here.
extension CommandReplies {
    /// The statement command a reply answers, which decides what its `n` counts.
    public enum WriteKind: Sendable {
        case insert, update, delete

        /// The kind a statement command's body is, by its name (its first key).
        public init?(command body: BSONDocument) {
            switch body.keys.first {
            case "insert": self = .insert
            case "update": self = .update
            case "delete": self = .delete
            default: return nil
            }
        }
    }

    public static func writeResult(_ reply: BSONDocument, kind: WriteKind) throws(InvalidReplyError) -> WriteResult {
        guard let n = reply["n"]?.exactInteger, n >= 0 else { throw InvalidReplyError(field: "n") }
        var result = WriteResult(writeErrors: try writeErrors(reply["writeErrors"]))
        switch kind {
        case .insert:
            result.inserted = n
        case .delete:
            result.deleted = n
        case .update:
            guard let modified = reply["nModified"]?.exactInteger, modified >= 0 else { throw InvalidReplyError(field: "nModified") }
            result.upserted = try upserts(reply["upserted"])
            // An update's `n` counts upserted documents as well as matched ones.
            result.matched = max(n - result.upserted.count, 0)
            result.modified = modified
        }
        if let concern = reply["writeConcernError"]?.documentValue {
            result.writeConcernError = serverError(concern)
        }
        return result
    }

    private static func writeErrors(_ value: BSONValue?) throws(InvalidReplyError) -> [WriteError] {
        guard let value else { return [] }
        guard let entries = value.arrayValue else { throw InvalidReplyError(field: "writeErrors") }
        var errors: [WriteError] = []
        errors.reserveCapacity(entries.count)
        for entry in entries {
            guard let entry = entry.documentValue else { throw InvalidReplyError(field: "writeErrors") }
            guard let index = entry["index"]?.exactInteger, index >= 0 else { throw InvalidReplyError(field: "writeErrors.index") }
            errors.append(WriteError(index: index, error: serverError(entry), keyPattern: entry["keyPattern"]?.documentValue))
        }
        return errors
    }

    private static func upserts(_ value: BSONValue?) throws(InvalidReplyError) -> [WriteResult.Upsert] {
        guard let value else { return [] }
        guard let entries = value.arrayValue else { throw InvalidReplyError(field: "upserted") }
        var upserts: [WriteResult.Upsert] = []
        for entry in entries {
            guard let entry = entry.documentValue else { throw InvalidReplyError(field: "upserted") }
            guard let index = entry["index"]?.exactInteger, index >= 0 else { throw InvalidReplyError(field: "upserted.index") }
            guard let id = entry["_id"] else { throw InvalidReplyError(field: "upserted._id") }
            upserts.append(WriteResult.Upsert(index: index, id: id))
        }
        return upserts
    }

    /// A write error or write-concern error, quoted as the server said it.
    private static func serverError(_ entry: BSONDocument) -> ServerError {
        ServerError(
            code: entry["code"]?.exactInteger,
            codeName: entry["codeName"]?.stringValue,
            message: entry["errmsg"]?.stringValue ?? "The server refused the write without giving a reason."
        )
    }
}
