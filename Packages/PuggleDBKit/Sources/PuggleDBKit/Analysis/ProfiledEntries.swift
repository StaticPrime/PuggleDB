import CryptoKit
import Foundation

/// How the profiler's commands are sent and its entries read: `profile` replies, `system.profile` documents, and the
/// queries they ran.
enum ProfiledEntries {
    /// A `profile` command with the app's comment and a `maxTimeMS`, as the monitoring views send theirs.
    static func profileCommand(_ command: BSONDocument) -> BSONDocument {
        command
            .appending("maxTimeMS", .integer(CommandBuilder.metadataMaxTimeMS))
            .appending("comment", .string(CommandBuilder.defaultComment))
    }

    /// `{ was, slowms, sampleRate, filter }`, as `profile` answers; a number of any type reads.
    static func status(from reply: BSONDocument) -> ProfilerStatus {
        ProfilerStatus(
            level: StatusReading.int(reply["was"]) ?? 0,
            slowMS: StatusReading.int(reply["slowms"]) ?? 100,
            sampleRate: StatusReading.double(reply["sampleRate"]) ?? 1,
            filter: reply["filter"]?.documentValue
        )
    }

    /// The newest entries first (`$natural: -1`, the order a capped collection was written in), in one batch.
    static func readCommand(database: String, collection: String?, since: Date?, limit: Int) -> BSONDocument {
        var filter = BSONDocument()
        if let collection {
            filter.append("ns", .string(database + "." + collection))
        } else {
            filter.append("ns", .document(["$ne": .string(database + ".system.profile")]))
        }
        if let since { filter.append("ts", .document(["$gte": .date(BSONDate(since))])) }
        return [
            "find": .string("system.profile"),
            "filter": .document(filter),
            "sort": .document(["$natural": .int32(-1)]),
            "limit": .integer(limit),
            "batchSize": .integer(limit),
            "singleBatch": .bool(true),
            "maxTimeMS": .integer(CommandBuilder.defaultFindMaxTimeMS),
            "comment": .string(CommandBuilder.defaultComment),
        ]
    }

    /// An entry's ID: a hash of the whole entry, which has no `_id` of its own.
    static func identifier(of document: BSONDocument) -> String {
        let digest = SHA256.hash(data: Data(ExtendedJSON.canonicalString(document).utf8))
        return HexCoding.encode(Array(digest.prefix(12)))
    }

    /// Operations whose entries are the same (two identical operations in the same millisecond) get IDs of their own:
    /// the second "…-2", and so on.
    static func uniquelyIdentified(_ operations: [ProfiledOperation]) -> [ProfiledOperation] {
        var seen: [String: Int] = [:]
        return operations.map { operation in
            var operation = operation
            let repeats = seen[operation.id, default: 0] + 1
            seen[operation.id] = repeats
            if repeats > 1 { operation.id += "-\(repeats)" }
            return operation
        }
    }

    // MARK: Queries

    /// A find's or an aggregation's command as a query to open, on its own namespace: the database is the command's
    /// `$db`, or the entry's namespace up to its first dot.
    static func query(from command: BSONDocument, namespace: String) -> QueryCodeInput? {
        guard let name = command.keys.first else { return nil }
        let database = command["$db"]?.stringValue ?? String(namespace.prefix { $0 != "." })
        switch name {
        case "find":
            guard let collection = command["find"]?.stringValue else { return nil }
            let limit = command["limit"]?.exactInteger ?? 0
            let spec = QuerySpec(
                filter: command["filter"]?.documentValue ?? [:],
                projection: command["projection"]?.documentValue,
                sort: command["sort"]?.documentValue,
                skip: max(command["skip"]?.exactInteger ?? 0, 0),
                limit: limit > 0 ? limit : nil,
                hint: hint(command["hint"]),
                collation: command["collation"]?.documentValue,
                allowDiskUse: flag(command["allowDiskUse"])
            )
            return .find(CollectionNamespace(database: database, collection: collection), spec)
        case "aggregate":
            guard let collection = command["aggregate"]?.stringValue, let stages = command["pipeline"]?.arrayValue else { return nil }
            let options = AggregateOptions(allowDiskUse: flag(command["allowDiskUse"]), collation: command["collation"]?.documentValue, hint: hint(command["hint"]))
            return .aggregate(CollectionNamespace(database: database, collection: collection), pipeline: stages.compactMap(\.documentValue), options: options)
        default:
            return nil
        }
    }

    private static func hint(_ value: BSONValue?) -> QueryHint? {
        switch value {
        case .string(let name)?: .indexName(name)
        case .document(let pattern)?: .keyPattern(pattern)
        default: nil
        }
    }

    private static func flag(_ value: BSONValue?) -> Bool? {
        guard case .bool(let flag)? = value else { return nil }
        return flag
    }
}
