import Foundation

/// `$currentOp`, the `currentOp` command and `killOp`, with MongoDB 8.0's entries and errors.
///
/// The server answers one command at a time, so the only operation ever running is the one asking: the `$currentOp`
/// aggregate itself (or `currentOp`), on its connection. With `idleConnections`, the server's other connections are
/// listed idle, as are a few threads of its own (`isFromUserConnection: false`); with `idleCursors`, its open
/// cursors. It has no transactions, so no idle sessions. Connections don't keep their handshake, so entries have no
/// `appName`. `killOp` is accepted, with nothing to stop.
extension InMemoryMongoServer {
    /// The `$currentOp` stage's options.
    struct CurrentOpOptions {
        var allUsers = false
        var idleConnections = false
        var idleCursors = false
        var idleSessions = true

        /// Options that take the "The 'allUsers' parameter…" wording when they aren't booleans; the rest take
        /// "Field 'idleConnections' should be…".
        private static let parameters: Set<String> = ["allUsers", "localOps"]
        private static let fields: Set<String> = ["idleConnections", "idleCursors", "idleSessions", "backtrace", "truncateOps"]

        init() {}

        init(_ value: BSONValue?) throws(ServerError) {
            guard case .document(let options)? = value else {
                throw .typeMismatch("$currentOp options must be specified in an object, but found: \(ServerText.typeName(value))")
            }
            for element in options {
                let name = element.key
                if name == "targetAllNodes" {
                    guard element.value != .bool(true) else {
                        throw .failedToParse("$currentOp supports targetAllNodes parameter only for sharded clusters")
                    }
                    continue
                }
                guard Self.parameters.contains(name) || Self.fields.contains(name) else {
                    throw ServerError(code: 40415, codeName: "IDLUnknownField", message: "BSON field '$currentOp.\(name)' is an unknown field.")
                }
                guard case .bool(let flag) = element.value else {
                    let found = ServerText.typeName(element.value)
                    throw .typeMismatch(Self.parameters.contains(name)
                        ? "The '\(name)' parameter of the $currentOp stage must be a boolean value, but found: \(found)"
                        : "Field '\(name)' should be a boolean value, but found: \(found)")
                }
                switch name {
                case "allUsers": allUsers = flag
                case "idleConnections": idleConnections = flag
                case "idleCursors": idleCursors = flag
                case "idleSessions": idleSessions = flag
                default: break
                }
            }
        }
    }

    /// The server's own threads that `idleConnections` shows, as a standalone with the in-memory engine has them.
    private static let systemThreads = ["LogicalSessionCacheReap", "LogicalSessionCacheRefresh", "clientcursormon", "TTLMonitor", "ftdc"]

    /// The `currentOp` command's own fields, and the generic ones drivers add; the rest filter the entries.
    private static let currentOpCommandFields: Set<String> = [
        "currentOp", "$all", "$ownOps", "$db", "lsid", "$clusterTime", "$readPreference", "comment", "maxTimeMS", "apiVersion",
        "apiStrict", "apiDeprecationErrors", "$audit", "$client", "readConcern", "writeConcern",
    ]

    /// Whether an aggregate has `$currentOp` among its stages, which `currentOpAggregate` answers.
    static func runsCurrentOp(_ command: BSONDocument) -> Bool {
        guard case .array(let stages)? = command["pipeline"] else { return false }
        return stages.contains { $0.documentValue?.keys.first == "$currentOp" }
    }

    /// An aggregate with `$currentOp`: valid only as `{ aggregate: 1 }` on `admin`, as the first stage. The entries go
    /// through the rest of the pipeline as a `$documents` stage would, so `$match`, `$sort`, `$project` and the cursor
    /// work as they do for any aggregate, and a misplaced stage fails as it does there.
    func currentOpAggregate(_ command: BSONDocument, database: String, connectionID: Int) throws(ServerError) -> BSONDocument {
        let isAggregateOne = command["aggregate"].map { $0.isNumber && NumericValue($0)?.doubleValue == 1 } ?? false
        guard database == "admin", isAggregateOne else {
            throw .invalidNamespace("$currentOp must be run against the 'admin' database with {aggregate: 1}")
        }
        guard case .array(var stages)? = command["pipeline"], case .document(let first)? = stages.first, first.count == 1,
              first.keys.first == "$currentOp", command["cursor"] != nil else {
            return try aggregate(command, database: database)
        }
        let options = try CurrentOpOptions(first["$currentOp"])
        let entries = currentOperationEntries(options, command: command, connectionID: connectionID)
        stages[0] = .document(["$documents": .array(entries.map(BSONValue.document))])
        var listing = command
        listing["pipeline"] = .array(stages)
        return try aggregate(listing, database: database)
    }

    /// `currentOp`: the entries in `inprog`. `$all` adds idle connections and the server's threads, `$ownOps` keeps the
    /// user's own, and any other field filters the entries, as a query does.
    func currentOp(_ command: BSONDocument, database: String, connectionID: Int) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("currentOp may only be run against the admin database.") }
        var options = CurrentOpOptions()
        options.idleConnections = command["$all"]?.isTruthyQueryFlag == true
        options.allUsers = command["$ownOps"]?.isTruthyQueryFlag != true
        let filter = BSONDocument(elements: command.elements.filter { !Self.currentOpCommandFields.contains($0.key) })
        let matcher = try QueryMatcher(filter)
        let entries = currentOperationEntries(options, command: command, connectionID: connectionID).filter { matcher.matches($0) }
        return ["inprog": .array(entries.map(BSONValue.document)), "ok": .double(1)]
    }

    /// `killOp`: an operation ID that fits in 32 bits, on `admin`. Nothing is ever running between commands, so there's
    /// nothing to stop, which the server's reply doesn't say either way.
    func killOp(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        guard database == "admin" else { throw .unauthorized("killOp may only be run against the admin database.") }
        guard let op = command["op"] else { throw ServerError(code: 4, codeName: "NoSuchKey", message: "Missing expected field \"op\"") }
        guard op.isNumber, let number = NumericValue(op) else {
            throw .typeMismatch("Expected field \"op\" to have numeric type, but found \(ServerText.typeName(op))")
        }
        let opid: Int64? = switch number {
        case .integer(let integer): integer
        case .double(let double): Int64(exactly: double)
        }
        guard let opid else {
            throw .badValue("Expected field \"op\" to have a value exactly representable as a 64-bit integer, but found op: \(ServerText.value(op))")
        }
        guard Int32(exactly: opid) != nil else {
            throw .location(26823, "invalid op : \(opid). Op ID cannot be represented with 32 bits")
        }
        return ["info": .string("attempting to kill op"), "ok": .double(1)]
    }

    // MARK: Entries

    /// What `$currentOp` lists for `command` on its connection: the command itself first, then other connections (the
    /// newest first) and the server's threads, then cursors. With users, `allUsers: false` keeps the entries of the
    /// connection's own user; without users, everything is anyone's.
    func currentOperationEntries(_ options: CurrentOpOptions, command: BSONDocument, connectionID: Int) -> [BSONDocument] {
        let host = "\(configuration.hostName):\(configuration.port)"
        let time = (now.iso8601String ?? "").replacingOccurrences(of: "Z", with: "+00:00")
        let user = connections[connectionID]?.user
        let ownOnly = !users.isEmpty && !options.allUsers
        var entries = [runningEntry(command, connectionID: connectionID, host: host, time: time)]
        if options.idleConnections {
            for id in connections.keys.sorted(by: >) where id != connectionID {
                let other = connections[id]?.user
                if ownOnly, other?.database != user?.database || other?.name != user?.name { continue }
                entries.append(connectionEntry(id, host: host, time: time))
            }
            if !ownOnly {
                entries += Self.systemThreads.map { name in
                    var entry: BSONDocument = ["type": .string("op"), "host": .string(host), "desc": .string(name), "active": .bool(false)]
                    entry.append("currentOpTime", .string(time))
                    if name == "TTLMonitor" {
                        entry.append("effectiveUsers", .array([.document(["user": .string("__system"), "db": .string("local")])]))
                    }
                    entry.append("isFromUserConnection", .bool(false))
                    return entry
                }
            }
        }
        if options.idleCursors, !ownOnly {
            for (id, cursor) in cursors.sorted(by: { $0.key < $1.key }) {
                entries.append([
                    "type": .string("idleCursor"),
                    "host": .string(host),
                    "ns": .string(cursor.namespace),
                    "cursor": .document([
                        "cursorId": .int64(id), "noCursorTimeout": .bool(false), "tailable": .bool(false), "awaitData": .bool(false),
                    ]),
                ])
            }
        }
        return entries
    }

    /// The command asking, running on its connection. Its opid is the server's request count, which grows with every
    /// command, as opids do.
    private func runningEntry(_ command: BSONDocument, connectionID: Int, host: String, time: String) -> BSONDocument {
        var entry = connectionHeader(connectionID, host: host, active: true, time: time)
        entry.append("isFromUserConnection", .bool(true))
        entry.append("threaded", .bool(true))
        entry.append("opid", .int32(Int32(truncatingIfNeeded: counters.requests)))
        if let session = command["lsid"] { entry.append("lsid", session) }
        entry.append("secs_running", .int64(0))
        entry.append("microsecs_running", .int64(0))
        entry.append("op", .string("command"))
        entry.append("ns", .string("admin.$cmd.aggregate"))
        entry.append("redacted", .bool(false))
        entry.append("command", .document(command))
        entry.append("numYields", .int32(0))
        entry.append("locks", .document([:]))
        entry.append("waitingForLock", .bool(false))
        entry.append("lockStats", .document([:]))
        entry.append("waitingForFlowControl", .bool(false))
        entry.append("flowControlStats", .document([:]))
        return entry
    }

    /// Another connection, not running anything.
    private func connectionEntry(_ id: Int, host: String, time: String) -> BSONDocument {
        var entry = connectionHeader(id, host: host, active: false, time: time)
        entry.append("isFromUserConnection", .bool(true))
        entry.append("threaded", .bool(true))
        return entry
    }

    /// What every entry of a client connection starts with, its user among them when it signed in.
    private func connectionHeader(_ id: Int, host: String, active: Bool, time: String) -> BSONDocument {
        var entry: BSONDocument = [
            "type": .string("op"),
            "host": .string(host),
            "desc": .string("conn\(id)"),
            "connectionId": .integer(id),
            "client": .string("127.0.0.1:\(52_000 + id)"),
            "active": .bool(active),
            "currentOpTime": .string(time),
        ]
        if let user = connections[id]?.user {
            entry.append("effectiveUsers", .array([.document(["user": .string(user.name), "db": .string(user.database)])]))
        }
        return entry
    }
}
