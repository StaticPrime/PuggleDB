import Foundation

/// The commands the Server Status, Current Operations and statistics views send. Like `CommandBuilder`'s, each names
/// the command first and carries the app's comment and a `maxTimeMS`, so a busy server gives up rather than leaving a
/// view waiting.
enum MonitoringCommands {
    /// The comment on the Current Operations listing's own `$currentOp`, by which the listing leaves itself out.
    static let currentOperationsComment = CommandBuilder.defaultComment + " current operations"

    /// The server's NoReplicationEnabled: a server that isn't a replica set member.
    static let noReplicationCode = 76
    /// The server's CommandNotSupportedOnView: `collStats` asked of a view.
    static let viewCode = 166
    /// Refusals of `collStats` that `$collStats` gets past: a server without the command (CommandNotFound), or one
    /// that keeps to the Stable API (APIStrictError, APIDeprecationError).
    static let collStatsRefusalCodes: Set<Int> = [ErrorMapping.commandNotFoundCode, 323, 324]

    static func serverStatus() -> BSONDocument { described("serverStatus") }
    static func hostInfo() -> BSONDocument { described("hostInfo") }
    static func commandLineOptions() -> BSONDocument { described("getCmdLineOpts") }
    static func replicaSetStatus() -> BSONDocument { described("replSetGetStatus") }
    static func databaseStatistics() -> BSONDocument { described("dbStats") }

    /// `{ killOp: 1, op }`: the opid as `$currentOp` gave it, a number or, through a router, "shard:number".
    static func killOperation(_ opid: BSONValue) -> BSONDocument {
        [
            "killOp": .int32(1),
            "op": opid,
            "maxTimeMS": .integer(CommandBuilder.metadataMaxTimeMS),
            "comment": .string(CommandBuilder.defaultComment),
        ]
    }

    /// `{ aggregate: 1 }` on `admin` running `currentOperationsPipeline`, its whole result in one batch where it fits.
    static func currentOperations(_ filter: CurrentOperationFilter, allUsers: Bool) -> BSONDocument {
        [
            "aggregate": .int32(1),
            "pipeline": .array(currentOperationsPipeline(filter, allUsers: allUsers).map(BSONValue.document)),
            "cursor": .document(["batchSize": .int32(10_000)]),
            "maxTimeMS": .integer(CommandBuilder.metadataMaxTimeMS),
            "comment": .string(currentOperationsComment),
        ]
    }

    /// `$currentOp` with the filter's choices, then a `$match` that keeps what the filter asks for.
    static func currentOperationsPipeline(_ filter: CurrentOperationFilter, allUsers: Bool) -> [BSONDocument] {
        let options: BSONDocument = [
            "allUsers": .bool(allUsers),
            "idleConnections": .bool(filter.includesIdle),
            "idleSessions": .bool(filter.includesIdle),
            "idleCursors": .bool(filter.includesIdle),
        ]
        return [["$currentOp": .document(options)], ["$match": .document(currentOperationsMatch(filter))]]
    }

    /// The listing's own `$currentOp` left out, and the filter's conditions: a running time, kinds of operation, a
    /// database (any namespace in it) or a collection (exactly), and the server's own threads left out unless asked
    /// for. The last is `CurrentOperation.isSystem` as a query, so the two always agree.
    static func currentOperationsMatch(_ filter: CurrentOperationFilter) -> BSONDocument {
        var match: BSONDocument = ["command.comment": .document(["$ne": .string(currentOperationsComment)])]
        if let seconds = filter.minimumSeconds, seconds > 0 {
            match.append("secs_running", .document(["$gte": .integer(seconds)]))
        }
        if !filter.operations.isEmpty {
            match.append("op", .document(["$in": .array(filter.operations.sorted().map(BSONValue.string))]))
        }
        if let namespace = filter.namespace?.trimmingCharacters(in: .whitespaces), !namespace.isEmpty {
            // Database names can't hold a dot, so a dot means a collection.
            if namespace.contains(".") {
                match.append("ns", .string(namespace))
            } else {
                match.append("ns", .document(["$regex": .string("^" + Condition.escaped(namespace) + "\\.")]))
            }
        }
        if !filter.includesSystem {
            match.append("isFromUserConnection", .document(["$ne": .bool(false)]))
            match.append("$or", .array([
                .document(["isFromUserConnection": .bool(true)]),
                .document(["type": .document(["$in": .array([.string("idleSession"), .string("idleCursor")])])]),
                .document(["client": .document(["$exists": .bool(true)])]),
                .document(["client_s": .document(["$exists": .bool(true)])]),
                .document(["connectionId": .document(["$exists": .bool(true)])]),
            ]))
        }
        return match
    }

    /// The rest of the listing, when it didn't fit in the first batch.
    static func moreOperations(cursorID: Int64) -> BSONDocument {
        CommandBuilder.getMore(cursorID: cursorID, collection: "$cmd.aggregate", batchSize: 10_000, comment: currentOperationsComment)
    }

    /// `collStats`' figures from the `$collStats` stage: one document per shard on a sharded collection.
    static let collectionStatisticsPipeline: [BSONDocument] = [
        ["$collStats": .document(["storageStats": .document([:]), "count": .document([:])])],
    ]

    private static func described(_ name: String) -> BSONDocument {
        [
            name: .int32(1),
            "maxTimeMS": .integer(CommandBuilder.metadataMaxTimeMS),
            "comment": .string(CommandBuilder.defaultComment),
        ]
    }
}
