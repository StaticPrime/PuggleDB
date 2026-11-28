import CryptoKit
import Foundation

/// The profiler: `profile`, and the entries it writes to `<db>.system.profile`, as MongoDB 8.0 keeps them.
///
/// The level and the filter are each database's; `slowms` and `sampleRate` are the server's, shared by every database.
/// `profile` answers with the settings as they were (`was`, `slowms`, `sampleRate`, the old `filter` in its parsed
/// form, and a `note` when a filter was or is being set), then applies the new ones. A level outside 0…2 only reads
/// them, though `slowms` and `sampleRate` still change, as on 8.0. A level above 0 makes `system.profile`, capped at
/// 1 MB, unless the database has one (of any size made with `create`); a profiler that finds it gone makes it again.
/// Only the profiler writes to it: inserts, updates, deletes and index changes there are refused (InvalidNamespace),
/// and so is dropping it while the database is profiled (IllegalOperation).
///
/// After each operation on a database whose level is above 0, an entry is written: at level 2 for every operation, at
/// level 1 for those that match the filter or, without one, those that took at least `slowms` milliseconds and fall in
/// the sample (`sampleRate`, drawn from the server's seed). `millis` is the time the operation really took here, which
/// is almost always 0, so tests that want every operation use level 2, or level 1 with `slowms: 0`, which records
/// everything on 8.0 too. Updates and deletes get an entry per statement (`op: "update"`, `op: "remove"`, the statement
/// as `command`), each timed on its own; inserts one per command. What 8.0 doesn't profile isn't profiled: the
/// handshake, `ping`, `buildInfo`, status and listing commands (`listCollections`, `listDatabases`), sign-in, sessions,
/// users and roles, `renameCollection`, `profile` itself, and a `drop` of a collection that isn't there. Reads of
/// `system.profile` are profiled too.
///
/// Entries carry what the sample server knows, in 8.0's order: `op`, `ns`, `command` (and a getMore's
/// `originatingCommand`), `cursorid`, `keysExamined`, `docsExamined`, `hasSortStage`, `nBatches`, `cursorExhausted`, the
/// write counts (`ninserted`, `nMatched`, `nModified`, `nUpserted`, `ndeleted`), `numYield`, `nreturned`, the plan cache
/// and query shape hashes and `planSummary` as its explain gives them, a failure's `ok`, `errMsg`, `errName` and
/// `errCode`, `responseLength`, `protocol`, `millis`, `ts`, `client`, `allUsers` and `user`. Locks, storage and CPU
/// figures, which it doesn't have, are left out, and so is `appName`, since connections don't keep their handshake.
/// The plan's figures are its explain's, for the collection as the operation left it.
extension InMemoryMongoServer {
    /// The size `system.profile` is made with.
    static let profileCollectionSize = 1_048_576

    static let profilerFilterNote = "When a filter expression is set, slowms and sampleRate are not used for profiling and slow-query log lines."

    /// The commands 8.0 records (updates and deletes by statement, through `noteProfiledStatement`).
    private static let profiledCommands: Set<String> = [
        "find", "getMore", "aggregate", "count", "distinct", "findAndModify", "findandmodify", "insert", "explain", "createIndexes",
        "dropIndexes", "deleteIndexes", "collMod", "killCursors", "listIndexes", "collStats", "dbStats", "dbstats", "create", "drop", "currentOp",
    ]

    /// The fields any command may carry beside its own.
    private static let genericCommandFields: Set<String> = [
        "$db", "lsid", "$clusterTime", "$readPreference", "comment", "maxTimeMS", "readConcern", "writeConcern", "apiVersion", "apiStrict",
        "apiDeprecationErrors", "$audit", "$client", "txnNumber", "autocommit", "startTransaction", "stmtId", "mayBypassWriteBlocking",
    ]

    // MARK: The profile command

    func profile(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        for element in command.dropFirst() where !["slowms", "sampleRate", "filter"].contains(element.key) && !Self.genericCommandFields.contains(element.key) {
            throw ServerError(code: 40415, codeName: "IDLUnknownField", message: "BSON field 'profile.\(element.key)' is an unknown field.")
        }
        guard let level = try Self.profileNumber(command, "profile") else {
            throw ServerError(code: 40414, codeName: "IDLFailedToParse", message: "BSON field 'profile.profile' is missing but a required field")
        }
        let slowMS = try Self.profileNumber(command, "slowms")
        let sampleRate = try Self.profileNumber(command, "sampleRate")
        // A filter, "unset", or nothing.
        var requestedFilter: BSONDocument??
        if let value = command["filter"] {
            switch value {
            case .document(let filter): requestedFilter = .some(filter)
            case .string("unset"): requestedFilter = .some(nil)
            default: throw .badValue("Expected an object, or the string 'unset'.")
            }
        }
        if let sampleRate, !(0...1).contains(sampleRate) { throw .badValue("'sampleRate' must be between 0.0 and 1.0 inclusive") }

        let old = (level: profiler.levels[database] ?? 0, filter: profiler.filters[database])
        let (oldSlowMS, oldSampleRate) = (profiler.slowMS, profiler.sampleRate)
        let truncated = level.rounded(.towardZero)
        if truncated >= 0, truncated <= 2 {
            if let requestedFilter {
                if let filter = requestedFilter {
                    _ = try QueryMatcher(filter)
                    profiler.filters[database] = filter
                } else {
                    profiler.filters[database] = nil
                }
            }
            profiler.levels[database] = Int(truncated)
            if truncated > 0, collection(database, "system.profile") == nil {
                storage[database, default: StoredDatabase()].collections["system.profile"] = Self.newProfileCollection(database)
            }
        }
        var reply: BSONDocument = ["was": .integer(old.level), "slowms": .int32(oldSlowMS), "sampleRate": .double(oldSampleRate)]
        if let filter = old.filter { reply.append("filter", .document(Self.parsedQuery(filter))) }
        if old.filter != nil || requestedFilter != nil { reply.append("note", .string(Self.profilerFilterNote)) }
        reply.append("ok", .double(1))
        if let slowMS {
            // 8.0 keeps slowms as a 32-bit integer, wrapping larger values.
            let whole = slowMS.rounded(.towardZero)
            profiler.slowMS = Int32(truncatingIfNeeded: Int64(exactly: whole) ?? (whole < 0 ? .min : .max))
        }
        if let sampleRate { profiler.sampleRate = sampleRate }
        return reply
    }

    /// A number field of `profile`: nil when it's missing or null.
    private static func profileNumber(_ command: BSONDocument, _ key: String) throws(ServerError) -> Double? {
        guard let value = command[key], value != .null else { return nil }
        guard value.isNumber, let number = NumericValue(value)?.doubleValue else {
            throw .typeMismatch("BSON field 'profile.\(key)' is the wrong type '\(value.type.queryAlias)', expected types '[double, int, long, decimal']")
        }
        return number
    }

    /// The commands that write to the collection they name, which 8.0 refuses for `system.profile`.
    private static let collectionWrites: Set<String> = [
        "insert", "update", "delete", "findAndModify", "findandmodify", "createIndexes", "dropIndexes", "deleteIndexes", "collMod",
    ]

    /// Refuses writes to `system.profile`, which only the profiler writes, and dropping it while the profiler is on, as
    /// 8.0 does.
    func refuseProfileWrites(_ name: String, _ command: BSONDocument, database: String) throws(ServerError) {
        guard command[name]?.stringValue == "system.profile" else { return }
        if Self.collectionWrites.contains(name) { throw .invalidNamespace("cannot write to \(database).system.profile") }
        if name == "drop", (profiler.levels[database] ?? 0) > 0 {
            throw ServerError(code: 20, codeName: "IllegalOperation", message: "turn off profiling before dropping system.profile collection")
        }
    }

    private static func newProfileCollection(_ database: String) -> StoredCollection {
        StoredCollection(kind: .collection, options: ["capped": .bool(true), "size": .integer(profileCollectionSize)], documents: [], indexes: [],
                         uuid: uuid(for: "\(database).system.profile"))
    }

    // MARK: Recording

    /// Records a command that just finished, if its database is being profiled, with the statements its updates and
    /// deletes noted on the way; and remembers the command that opened a cursor, for its getMores' entries.
    func profileFinished(_ name: String, _ command: BSONDocument, database: String, reply: BSONDocument, elapsed: Duration, connectionID: Int) {
        // The cursor's command is forgotten once its last getMore is recorded.
        defer { rememberCursorOrigin(name, command, database: database, reply: reply) }
        let statements = profiler.statements
        profiler.statements = []
        guard (profiler.levels[database] ?? 0) > 0 else { return }
        for statement in statements {
            var entry = statement.entry
            appendClient(to: &entry, connectionID: connectionID)
            record(entry, database: database, millis: statement.millis)
        }
        guard Self.profiledCommands.contains(name), let entry = entry(name, command, database: database, reply: reply, millis: Self.milliseconds(elapsed),
                                                                        connectionID: connectionID) else { return }
        record(entry, database: database, millis: Self.milliseconds(elapsed))
    }

    /// An update or delete statement that just ran, for the command's entries: `op` "update" or "remove", the statement
    /// as `command`, and its counts (`nMatched`, `nModified`, `nUpserted`, or `ndeleted`), or its error.
    func noteProfiledStatement(_ statement: BSONValue, deleting: Bool, counts: BSONDocument, failure: (any Error)?, in collection: StoredCollection?,
                               database: String, name: String, started: ContinuousClock.Instant) {
        guard (profiler.levels[database] ?? 0) > 0, name != "system.profile", case .document(let parts) = statement else { return }
        let elapsed = Self.milliseconds(started.duration(to: ContinuousClock.now))
        let namespace = "\(database).\(name)"
        let filter = parts["q"]?.documentValue ?? [:]
        var recorded: BSONDocument = ["q": .document(filter)]
        if deleting {
            recorded.append("limit", parts["limit"] ?? .int32(0))
        } else {
            recorded.append("u", parts["u"] ?? .document([:]))
            for key in ["arrayFilters", "hint", "collation"] { if let value = parts[key] { recorded.append(key, value) } }
            recorded.append("multi", .bool(parts["multi"]?.isTruthyQueryFlag ?? false))
            recorded.append("upsert", .bool(parts["upsert"]?.isTruthyQueryFlag ?? false))
        }
        var entry: BSONDocument = ["op": .string(deleting ? "remove" : "update"), "ns": .string(namespace), "command": .document(recorded)]
        let plan = profilePlan(filter: filter, hint: parts["hint"], collection: collection)
        if failure == nil {
            if let plan {
                entry.append("keysExamined", .integer(plan.keys))
                entry.append("docsExamined", .integer(plan.documents))
            }
            for element in counts { entry.append(element.key, element.value) }
        }
        entry.append("numYield", .int32(0))
        appendShapeHashes(to: &entry, filter: filter, namespace: namespace, queryShape: false)
        if let failure { appendFailure(failure, to: &entry) }
        entry.append("millis", .integer(elapsed))
        if let summary = plan?.summary { entry.append("planSummary", .string(summary)) }
        profiler.statements.append(ProfilerState.Statement(entry: entry, millis: elapsed))
    }

    /// Writes an entry when the database's level asks for it.
    private func record(_ entry: BSONDocument, database: String, millis: Int) {
        guard let level = profiler.levels[database], level > 0 else { return }
        if level == 1 {
            if let filter = profiler.filters[database] {
                guard (try? QueryMatcher(filter))?.matches(entry) == true else { return }
            } else {
                guard millis >= Int(profiler.slowMS) else { return }
                var random = profiler.random ?? SampleRandom(seed: configuration.seed ^ 0x5052_4F46_494C_4552)
                defer { profiler.random = random }
                guard random.unit() < profiler.sampleRate else { return }
            }
        }
        var profile = collection(database, "system.profile") ?? Self.newProfileCollection(database)
        profile.documents.append(entry)
        trimProfile(&profile, database: database)
        storage[database, default: StoredDatabase()].collections["system.profile"] = profile
    }

    /// Keeps `system.profile` within its size (and its document limit, when it has one), dropping the oldest entries.
    /// The size is kept as entries are added, and counted again when the collection changed some other way.
    private func trimProfile(_ profile: inout StoredCollection, database: String) {
        let sizeLimit = profile.options["size"]?.exactInteger ?? Self.profileCollectionSize
        let countLimit = profile.options["max"]?.exactInteger ?? 0
        var tally = profiler.sizes[database] ?? (count: -1, bytes: 0)
        if tally.count != profile.documents.count - 1 {
            tally = (profile.documents.count - 1, profile.documents.dropLast().reduce(0) { $0 + BSONSize.of($1) })
        }
        tally.count += 1
        tally.bytes += BSONSize.of(profile.documents[profile.documents.count - 1])
        var removed = 0
        while removed < profile.documents.count - 1,
              (sizeLimit > 0 && tally.bytes > sizeLimit) || (countLimit > 0 && tally.count - removed > countLimit) {
            tally.bytes -= BSONSize.of(profile.documents[removed])
            removed += 1
        }
        if removed > 0 { profile.documents.removeFirst(removed) }
        tally.count -= removed
        profiler.sizes[database] = tally
    }

    // MARK: Entries

    /// A command's entry, or nil for one 8.0 doesn't record.
    private func entry(_ name: String, _ command: BSONDocument, database: String, reply: BSONDocument, millis: Int, connectionID: Int) -> BSONDocument? {
        let target = command[name]?.stringValue ?? ""
        // What would change system.profile is refused, and not profiled.
        if target == "system.profile", Self.collectionWrites.contains(name) || name == "drop" || name == "create" { return nil }
        let failed = reply["ok"] != .double(1)
        var entry: BSONDocument
        var summary: String?
        switch name {
        case "find":
            let namespace = "\(database).\(target)"
            entry = ["op": .string("query"), "ns": .string(namespace), "command": .document(command)]
            if !failed {
                let filter = command["filter"]?.documentValue ?? [:]
                let plan = profilePlan(filter: filter, hint: command["hint"], collection: collection(database, target))
                appendCursor(reply, to: &entry, plan: plan, sorted: Self.sortsInMemory(command["sort"]))
                appendShapeHashes(to: &entry, filter: filter, namespace: namespace, queryShape: true)
                summary = plan?.summary
            }
        case "getMore":
            let collectionName = command["collection"]?.stringValue ?? ""
            let namespace = "\(database).\(collectionName)"
            entry = ["op": .string("getmore"), "ns": .string(namespace), "command": .document(command)]
            let origin = command["getMore"].flatMap { value -> BSONDocument? in
                if case .int64(let id) = value { return profiler.cursorOrigins[id] } else { return nil }
            }
            if let origin { entry.append("originatingCommand", .document(origin)) }
            if !failed {
                if let id = command["getMore"] { entry.append("cursorid", id) }
                entry.append("keysExamined", .int32(0))
                entry.append("docsExamined", .int32(0))
                entry.append("nBatches", .int32(1))
                let cursor = reply["cursor"]?.documentValue
                if cursor?["id"] == .int64(0) { entry.append("cursorExhausted", .bool(true)) }
                entry.append("numYield", .int32(0))
                entry.append("nreturned", .integer(cursor?["nextBatch"]?.arrayValue?.count ?? 0))
                if let origin, origin.keys.first == "find" {
                    appendShapeHashes(to: &entry, filter: origin["filter"]?.documentValue ?? [:], namespace: namespace, queryShape: false)
                    summary = profilePlan(filter: origin["filter"]?.documentValue ?? [:], hint: origin["hint"], collection: collection(database, collectionName))?.summary
                }
            }
        case "aggregate", "currentOp":
            let onCollection = name == "aggregate" && command["aggregate"]?.stringValue != nil
            let namespace = onCollection ? "\(database).\(target)" : "\(database).$cmd.aggregate"
            entry = ["op": .string("command"), "ns": .string(namespace), "command": .document(command)]
            if !failed, name == "aggregate" {
                let stages = command["pipeline"]?.arrayValue?.compactMap(\.documentValue) ?? []
                let query = Self.leadingQuery(stages)
                let plan = onCollection ? profilePlan(filter: query.filter, hint: command["hint"], collection: collection(database, target)) : nil
                appendCursor(reply, to: &entry, plan: plan, sorted: false, batches: false)
                if onCollection { appendShapeHashes(to: &entry, filter: query.filter, namespace: namespace, queryShape: true) }
                summary = plan?.summary
            } else if !failed {
                entry.append("numYield", .int32(0))
            }
        case "count", "distinct":
            let namespace = "\(database).\(target)"
            entry = ["op": .string("command"), "ns": .string(namespace), "command": .document(command)]
            if !failed {
                let filter = command["query"]?.documentValue ?? [:]
                let plan = profilePlan(filter: filter, hint: command["hint"], collection: collection(database, target))
                if let plan {
                    entry.append("keysExamined", .integer(plan.keys))
                    entry.append("docsExamined", .integer(plan.documents))
                }
                entry.append("numYield", .int32(0))
                appendShapeHashes(to: &entry, filter: filter, namespace: namespace, queryShape: name == "distinct")
                summary = plan?.summary
            }
        case "findAndModify", "findandmodify":
            let namespace = "\(database).\(target)"
            entry = ["op": .string("command"), "ns": .string(namespace), "command": .document(command)]
            if !failed {
                let filter = command["query"]?.documentValue ?? [:]
                let plan = profilePlan(filter: filter, hint: command["hint"], collection: collection(database, target))
                if let plan {
                    entry.append("keysExamined", .integer(plan.keys))
                    entry.append("docsExamined", .integer(plan.documents))
                }
                let outcome = reply["lastErrorObject"]?.documentValue ?? [:]
                let found = outcome["n"]?.exactInteger ?? 0
                if command["remove"]?.isTruthyQueryFlag == true {
                    entry.append("ndeleted", .integer(found))
                } else {
                    entry.append("nMatched", .integer(outcome["updatedExisting"] == .bool(true) ? found : 0))
                    entry.append("nUpserted", .integer(outcome["upserted"] == nil ? 0 : 1))
                }
                entry.append("numYield", .int32(0))
                summary = plan?.summary
            }
        case "insert":
            entry = ["op": .string("insert"), "ns": .string("\(database).\(target)"), "command": .document(command)]
            if !failed { entry.append("ninserted", .integer(reply["n"]?.exactInteger ?? 0)) }
            entry.append("numYield", .int32(0))
        case "drop":
            // 8.0 records a drop only when there was a collection to drop.
            guard reply["ns"] != nil || failed else { return nil }
            entry = ["op": .string("command"), "ns": .string("\(database).\(target)"), "command": .document(command), "numYield": .int32(0)]
        case "dbStats", "dbstats":
            entry = ["op": .string("command"), "ns": .string(database), "command": .document(command), "numYield": .int32(0)]
        case "explain":
            let explained = command["explain"]?.documentValue
            let collectionName = explained?.first?.value.stringValue ?? ""
            entry = ["op": .string("command"), "ns": .string("\(database).\(collectionName)"), "command": .document(command), "numYield": .int32(0)]
        default:
            entry = ["op": .string("command"), "ns": .string("\(database).\(target)"), "command": .document(command), "numYield": .int32(0)]
        }
        if failed {
            if entry["numYield"] == nil { entry.append("numYield", .int32(0)) }
            appendFailure(ServerError(reply: reply), to: &entry)
        }
        entry.append("responseLength", .integer(BSONSize.of(reply)))
        entry.append("protocol", .string("op_msg"))
        entry.append("millis", .integer(millis))
        if let summary { entry.append("planSummary", .string(summary)) }
        appendClient(to: &entry, connectionID: connectionID)
        return entry
    }

    /// A cursor reply's figures: the cursor while it's open, the plan's, the batch, and how many came back.
    private func appendCursor(_ reply: BSONDocument, to entry: inout BSONDocument, plan: ProfilePlan?, sorted: Bool, batches: Bool = true) {
        let cursor = reply["cursor"]?.documentValue
        let id = cursor?["id"] ?? .int64(0)
        if id != .int64(0) { entry.append("cursorid", id) }
        if let plan {
            entry.append("keysExamined", .integer(plan.keys))
            entry.append("docsExamined", .integer(plan.documents))
        }
        if sorted { entry.append("hasSortStage", .bool(true)) }
        if batches { entry.append("nBatches", .int32(1)) }
        if id == .int64(0) { entry.append("cursorExhausted", .bool(true)) }
        entry.append("numYield", .int32(0))
        entry.append("nreturned", .integer(cursor?["firstBatch"]?.arrayValue?.count ?? 0))
    }

    /// A sort the sample server makes by sorting what it found, as every sort but `$natural` is.
    private static func sortsInMemory(_ sort: BSONValue?) -> Bool {
        guard case .document(let sort)? = sort, !sort.isEmpty else { return false }
        return sort["$natural"] == nil
    }

    private func appendShapeHashes(to entry: inout BSONDocument, filter: BSONDocument, namespace: String, queryShape: Bool) {
        let shape = Self.shapeText(filter)
        entry.append("planCacheShapeHash", .string(Self.shortHash(shape)))
        entry.append("queryHash", .string(Self.shortHash(shape)))
        entry.append("planCacheKey", .string(Self.shortHash(namespace + shape)))
        if queryShape { entry.append("queryShapeHash", .string(HexCoding.encode(SHA256.hash(data: Data(shape.utf8))).uppercased())) }
    }

    private func appendFailure(_ failure: any Error, to entry: inout BSONDocument) {
        let error = failure as? ServerError ?? ServerError(code: 8, codeName: "UnknownError", message: String(describing: failure))
        entry.append("ok", .int32(0))
        entry.append("errMsg", .string(error.message))
        entry.append("errName", .string(error.codeName ?? "UnknownError"))
        entry.append("errCode", .integer(error.code ?? 8))
    }

    /// When the operation finished, and who ran it.
    private func appendClient(to entry: inout BSONDocument, connectionID: Int) {
        entry.append("ts", .date(now))
        entry.append("client", .string("127.0.0.1"))
        if let user = connections[connectionID]?.user {
            entry.append("allUsers", .array([.document(["user": .string(user.name), "db": .string(user.database)])]))
            entry.append("user", .string("\(user.name)@\(user.database)"))
        } else {
            entry.append("allUsers", .array([]))
            entry.append("user", .string(""))
        }
    }

    /// What explain would say of a filter on a collection: the keys and documents its scan looks at, and the plan's
    /// summary ("COLLSCAN", "IXSCAN { status: 1 }", "EOF" for a collection that isn't there). Nil for a view.
    private func profilePlan(filter: BSONDocument, hint: BSONValue?, collection: StoredCollection?) -> ProfilePlan? {
        if collection?.kind == .view { return nil }
        let documents = collection?.documents ?? []
        switch accessPlan(filter: filter, hint: hint, collection: collection) {
        case .endOfFile:
            return ProfilePlan(keys: 0, documents: 0, summary: "EOF")
        case .collectionScan:
            return ProfilePlan(keys: 0, documents: documents.count, summary: "COLLSCAN")
        case .indexScan(let index, _):
            let key = index["key"]?.documentValue ?? [:]
            var inBounds = documents.count
            if let field = key.keys.first, let condition = Self.indexableConditions(filter)[field], let matcher = try? QueryMatcher([field: condition]) {
                inBounds = documents.reduce(0) { $0 + (matcher.matches($1) ? 1 : 0) }
            }
            return ProfilePlan(keys: inBounds, documents: inBounds, summary: "IXSCAN " + ServerText.spacedDocument(key))
        }
    }

    /// Keeps the command that opened each cursor while the cursor is open, for its getMores' `originatingCommand`.
    private func rememberCursorOrigin(_ name: String, _ command: BSONDocument, database: String, reply: BSONDocument) {
        switch name {
        case "find", "aggregate":
            if case .int64(let id)? = reply["cursor"]?.documentValue?["id"], id != 0 {
                var origin = command
                origin["$db"] = .string(database)
                profiler.cursorOrigins[id] = origin
            }
        case "getMore":
            if case .int64(let id)? = command["getMore"], reply["cursor"]?.documentValue?["id"] == .int64(0) { profiler.cursorOrigins[id] = nil }
        case "killCursors":
            for case .int64(let id) in command["cursors"]?.arrayValue ?? [] { profiler.cursorOrigins[id] = nil }
        default:
            break
        }
        // Cursors closed some other way (a drop, a disconnect) are forgotten now and then.
        if profiler.cursorOrigins.count > cursors.count + 64 {
            profiler.cursorOrigins = profiler.cursorOrigins.filter { cursors[$0.key] != nil }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }
}

/// What a plan looks at, for an entry.
struct ProfilePlan {
    var keys: Int
    var documents: Int
    var summary: String
}

/// The profiler's settings, and what it's keeping track of between commands.
struct ProfilerState: Sendable {
    /// An update or delete statement's entry, before the client's part is added.
    struct Statement: Sendable {
        var entry: BSONDocument
        var millis: Int
    }

    /// Each database's level, and filter when it has one.
    var levels: [String: Int] = [:]
    var filters: [String: BSONDocument] = [:]
    /// The server's own: every database's.
    var slowMS: Int32 = 100
    var sampleRate = 1.0
    /// For `sampleRate`, made from the server's seed when first needed.
    var random: SampleRandom?
    /// The commands that opened the cursors still open, by cursor ID.
    var cursorOrigins: [Int64: BSONDocument] = [:]
    /// The statements of the update or delete running now.
    var statements: [Statement] = []
    /// Each database's `system.profile`: its entries and their bytes, as last counted.
    var sizes: [String: (count: Int, bytes: Int)] = [:]
}
