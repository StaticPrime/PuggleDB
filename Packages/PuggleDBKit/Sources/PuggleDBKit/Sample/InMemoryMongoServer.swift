import CryptoKit
import Foundation

/// A MongoDB server that lives in the app's own process, for the self-test, screenshots and tests: databases of
/// collections held in memory and answered with MongoDB 8.0's commands, replies and errors. `InMemoryTransportFactory`
/// connects the real client to it, so everything above the network runs exactly as it does against a real server.
///
/// It's a standalone server. It answers the handshake (`hello`/`isMaster`), `buildInfo`, `ping`, `serverStatus`,
/// `connectionStatus`, `listDatabases`, `listCollections`, `listIndexes`, `createIndexes`, `dropIndexes`, `create`
/// (collections, views, capped and time-series collections, validators), `collMod` (validation rules, views, hiding
/// indexes and their TTLs), `drop`, `dropDatabase`, `renameCollection`, `collStats`, `dbStats`, `find`, `getMore`,
/// `killCursors`, `count`, `distinct`, `aggregate`, `insert`, `update`, `delete`, `findAndModify`, `explain`,
/// `currentOp` and `$currentOp`, `killOp`, `profile` (with the profiler's entries in `system.profile`,
/// `InMemoryMongoServer+Profiler`), `replSetGetStatus` (as a standalone does), `getCmdLineOpts`, `hostInfo`,
/// `usersInfo`, `rolesInfo`, the user commands (`createUser`, `updateUser`, `dropUser`, `dropAllUsersFromDatabase`,
/// `grantRolesToUser`, `revokeRolesFromUser`), the role commands (`createRole`, `updateRole`, `dropRole`,
/// `dropAllRolesFromDatabase`, `grantPrivilegesToRole`, `revokePrivilegesFromRole`, `grantRolesToRole`,
/// `revokeRolesFromRole`), `saslStart`/`saslContinue` and a few session and diagnostic commands; anything else is
/// CommandNotFound. Queries, projections, updates and pipelines follow MongoDB's semantics (`QueryMatcher` with
/// `$jsonSchema`, `QueryProjection`, `UpdateApplier`, `AggregationPipeline`). Unique indexes (`_id` and any created
/// `unique`) are enforced, and so are validators, with their levels and actions (`InMemoryMongoServer+Writes`); other
/// indexes and TTLs are kept as metadata, with the uses `$indexStats` counts. A pipeline's last `$out` or `$merge` writes
/// its results (`InMemoryMongoServer+Out`). Transactions and server-side JavaScript aren't supported.
///
/// With users at `init(users:)`, connections must sign in with SCRAM-SHA-256 or SCRAM-SHA-1 before anything but the
/// handshake, and proofs are checked for real. Without them, everything is allowed, even after `createUser` adds
/// users: whether sign-in is required is decided once. Users and roles are kept with their roles, privileges and
/// restrictions (`InMemoryMongoServer+UserAdmin`), but authorization isn't enforced: a signed-in user may do anything,
/// whatever their roles, and authentication restrictions don't limit where they sign in from.
///
/// `handle(_:)` answers as one shared connection. For connections with their own sign-in state, open them with
/// `openConnection()`.
public actor InMemoryMongoServer: MongoCommandHandler {
    /// Settings that make the server deterministic for tests.
    public struct Configuration: Sendable {
        /// The server's clock: `localTime`, `$currentDate`, `$$NOW`, uptime and the time in new ObjectIds.
        public var clock: @Sendable () -> Date
        /// The five bytes in the middle of every ObjectId the server makes.
        public var objectIdProcessBytes: [UInt8]
        /// The counter (the last three bytes) of the first ObjectId the server makes; each one after adds 1.
        public var objectIdCounterStart: UInt32
        /// The server's half of SCRAM nonces; nil makes random ones, as a real server does.
        public var nonceGenerator: (@Sendable () -> String)?
        /// Seeds cursor IDs and `$sample`, so they repeat from run to run.
        public var seed: UInt64
        /// The host name `serverStatus` and explain report.
        public var hostName: String
        public var port: Int

        public init(
            clock: @escaping @Sendable () -> Date = { Date() },
            objectIdProcessBytes: [UInt8] = [0x50, 0x75, 0x67, 0x67, 0x6C],
            objectIdCounterStart: UInt32 = 0x0A_0000,
            nonceGenerator: (@Sendable () -> String)? = nil,
            seed: UInt64 = 0x5075_6767_6C65_4442,
            hostName: String = "localhost",
            port: Int = 27017
        ) {
            self.clock = clock
            self.objectIdProcessBytes = objectIdProcessBytes
            self.objectIdCounterStart = objectIdCounterStart
            self.nonceGenerator = nonceGenerator
            self.seed = seed
            self.hostName = hostName
            self.port = port
        }
    }

    /// The version `buildInfo` and `serverStatus` report.
    public static let version = "8.0.4"
    /// The wire version `hello` reports: MongoDB 8.0's.
    public static let maxWireVersion = 25
    static let maxBSONObjectSize = 16 * 1024 * 1024
    static let maxMessageSizeBytes = 48_000_000
    static let maxWriteBatchSize = 100_000

    let configuration: Configuration
    var storage: [String: StoredDatabase]
    /// Users by "database.username".
    var users: [String: StoredUser]
    /// Whether connections must sign in: there were users at `init`.
    let requiresAuthentication: Bool
    /// User-defined roles by "database.role".
    var roles: [String: StoredRole] = [:]
    var connections: [Int: ConnectionState] = [:]
    var nextConnectionID = 1
    var totalConnectionsCreated = 0
    var conversations: [Int32: ScramConversation] = [:]
    var nextConversationID: Int32 = 0
    var cursors: [Int64: ServerCursor] = [:]
    var cursorIDGenerator: SampleRandom
    var objectIdCounter: UInt32
    var timestampIncrement: UInt32 = 0
    var counters = OperationCounters()
    var profiler = ProfilerState()
    let startDate: Date
    /// `topologyVersion.processId` in `hello`.
    let processID: ObjectId

    /// - Parameters:
    ///   - databases: the server's contents (`SampleData.makeDatabases()` for the app's sample).
    ///   - users: who may sign in. Empty means no authentication.
    public init(databases: [SampleDatabase] = [], users: [SampleUser] = [], configuration: Configuration = Configuration()) {
        self.configuration = configuration
        storage = Self.makeStorage(databases)
        var stored: [String: StoredUser] = [:]
        for user in users { stored["\(user.database).\(user.username)"] = StoredUser(user) }
        self.users = stored
        requiresAuthentication = !stored.isEmpty
        cursorIDGenerator = SampleRandom(seed: configuration.seed)
        objectIdCounter = configuration.objectIdCounterStart & 0xFF_FFFF
        startDate = configuration.clock()
        let seconds = UInt64(UInt32(clamping: Int64(startDate.timeIntervalSince1970)))
        processID = ObjectId(head: seconds << 32 | 0x5075_6767, tail: 0x6C00_0001)
    }

    // MARK: Connections

    /// A connection with its own sign-in state. `handle(_:)` on the server itself is one shared connection.
    public struct Connection: MongoCommandHandler {
        public let server: InMemoryMongoServer
        /// The `connectionId` its `hello` reports.
        public let id: Int

        public func handle(_ command: BSONDocument) async -> BSONDocument {
            await server.handle(command, connectionID: id)
        }
    }

    /// Opens a connection that signs in on its own, as each socket to a real server does.
    public func openConnection() -> Connection {
        nextConnectionID += 1
        return Connection(server: self, id: nextConnectionID)
    }

    /// The server's contents as databases of collections, in name order, for tests and diagnostics. Seeding a new
    /// server with them gives one with the same contents.
    public func snapshot() -> [SampleDatabase] {
        storage.keys.sorted().map { name in
            let database = storage[name] ?? StoredDatabase()
            return SampleDatabase(name: name, collections: database.collections.keys.sorted().compactMap { collectionName in
                guard let collection = database.collections[collectionName] else { return nil }
                return SampleCollection(name: collectionName, options: collection.options, documents: collection.documents,
                                        indexes: collection.indexes)
            })
        }
    }

    // MARK: Commands

    /// Answers one command (its name first, `$db` naming the database) as the shared connection, whose `hello`
    /// reports `connectionId: 1`. Never throws: failures are `{ ok: 0, errmsg, code, codeName }` replies.
    public func handle(_ command: BSONDocument) -> BSONDocument {
        handle(command, connectionID: 1)
    }

    func handle(_ command: BSONDocument, connectionID: Int) -> BSONDocument {
        if connections[connectionID] == nil {
            connections[connectionID] = ConnectionState()
            totalConnectionsCreated += 1
        }
        guard let name = command.keys.first else {
            return ServerError(code: 59, codeName: "CommandNotFound", message: "no such command: ''").replyDocument
        }
        guard case .string(let database)? = command["$db"] else {
            return ServerError.location(40571, "OP_MSG requests require a $db argument").replyDocument
        }
        counters.record(name)
        if requiresAuthentication, connections[connectionID]?.user == nil, !Self.commandsAllowedBeforeAuthentication.contains(name) {
            return ServerError.unauthorized("Command \(name) requires authentication").replyDocument
        }
        if command["txnNumber"] != nil || command["startTransaction"] != nil || command["autocommit"] != nil {
            return ServerError(code: 20, codeName: "IllegalOperation",
                               message: "Transaction numbers are only allowed on a replica set member or mongos").replyDocument
        }
        let started = ContinuousClock.now
        let reply: BSONDocument
        do {
            try refuseProfileWrites(name, command, database: database)
            reply = try run(name, command, database: database, connectionID: connectionID)
        } catch {
            counters.userAsserts += 1
            reply = error.replyDocument
        }
        profileFinished(name, command, database: database, reply: reply, elapsed: started.duration(to: .now), connectionID: connectionID)
        return reply
    }

    private func run(_ name: String, _ command: BSONDocument, database: String, connectionID: Int) throws(ServerError) -> BSONDocument {
        switch name {
        case "hello", "isMaster", "ismaster": return hello(command, database: database, connectionID: connectionID, legacy: name != "hello")
        case "buildInfo", "buildinfo": return buildInfo()
        case "ping": return ["ok": .double(1)]
        case "serverStatus": return serverStatus()
        case "connectionStatus": return connectionStatus(command, connectionID: connectionID)
        case "listDatabases": return try listDatabases(command, database: database)
        case "listCollections": return try listCollections(command, database: database)
        case "listIndexes": return try listIndexes(command, database: database)
        case "createIndexes": return try createIndexes(command, database: database)
        case "dropIndexes", "deleteIndexes": return try dropIndexes(command, database: database)
        case "create": return try create(command, database: database)
        case "drop": return try drop(command, database: database)
        case "dropDatabase": return dropDatabase(database)
        case "renameCollection": return try renameCollection(command, database: database)
        case "collStats": return try collStats(command, database: database)
        case "dbStats", "dbstats": return try dbStats(command, database: database)
        case "find": return try find(command, database: database)
        case "getMore": return try getMore(command, database: database)
        case "killCursors": return try killCursors(command, database: database)
        case "count": return try count(command, database: database)
        case "distinct": return try distinct(command, database: database)
        case "aggregate" where Self.runsCurrentOp(command): return try currentOpAggregate(command, database: database, connectionID: connectionID)
        case "aggregate": return try aggregate(command, database: database)
        case "insert": return try insert(command, database: database)
        case "update": return try update(command, database: database)
        case "delete": return try delete(command, database: database)
        case "findAndModify", "findandmodify": return try findAndModify(command, database: database)
        case "explain": return try explain(command, database: database)
        case "currentOp": return try currentOp(command, database: database, connectionID: connectionID)
        case "killOp": return try killOp(command, database: database)
        case "profile": return try profile(command, database: database)
        case "replSetGetStatus": return try replSetGetStatus(database: database)
        case "saslStart": return try saslStart(command, database: database, connectionID: connectionID)
        case "saslContinue": return try saslContinue(command, connectionID: connectionID)
        case "logout":
            connections[connectionID]?.user = nil
            return ["ok": .double(1)]
        case "endSessions", "killSessions", "killAllSessions", "refreshSessions": return ["ok": .double(1)]
        case "startSession": return startSession()
        case "getParameter": return try getParameter(command)
        case "getCmdLineOpts": return try commandLineOptions(database: database)
        case "hostInfo": return hostInfo()
        case "usersInfo": return try usersInfo(command, database: database)
        case "rolesInfo": return try rolesInfo(command, database: database)
        case "createUser": return try createUser(command, database: database)
        case "updateUser": return try updateUser(command, database: database)
        case "dropUser": return try dropUser(command, database: database)
        case "dropAllUsersFromDatabase": return dropAllUsers(database: database)
        case "grantRolesToUser", "revokeRolesFromUser": return try changeUserRoles(command, database: database, granting: name == "grantRolesToUser")
        case "createRole": return try createRole(command, database: database)
        case "updateRole": return try updateRole(command, database: database)
        case "dropRole": return try dropRole(command, database: database)
        case "dropAllRolesFromDatabase": return dropAllRoles(database: database)
        case "grantPrivilegesToRole", "revokePrivilegesFromRole":
            return try changeRolePrivileges(command, database: database, granting: name == "grantPrivilegesToRole")
        case "grantRolesToRole", "revokeRolesFromRole": return try changeRoleRoles(command, database: database, granting: name == "grantRolesToRole")
        case "collMod": return try collMod(command, database: database)
        case "whatsmyuri": return ["you": .string("127.0.0.1:\(52_000 + connectionID)"), "ok": .double(1)]
        case "getLog": return ["totalLinesWritten": .int32(0), "log": .array([]), "ok": .double(1)]
        default: throw ServerError(code: 59, codeName: "CommandNotFound", message: "no such command: '\(name)'")
        }
    }

    // MARK: Helpers shared by the commands

    var now: BSONDate { BSONDate(configuration.clock()) }

    /// A new ObjectId: the clock's seconds, the process bytes, and the next counter value.
    func makeObjectId() -> ObjectId {
        let seconds = UInt64(UInt32(clamping: max(Int64(configuration.clock().timeIntervalSince1970), 0)))
        let process = (configuration.objectIdProcessBytes + [0, 0, 0, 0, 0]).prefix(5).map(UInt64.init)
        let counter = objectIdCounter
        objectIdCounter = (objectIdCounter &+ 1) & 0xFF_FFFF
        let head = seconds << 32 | process[0] << 24 | process[1] << 16 | process[2] << 8 | process[3]
        let tail = UInt32(process[4]) << 24 | counter
        return ObjectId(head: head, tail: tail)
    }

    /// A timestamp for `$currentDate`: the clock's seconds and a counter.
    func makeTimestamp() -> BSONTimestamp {
        timestampIncrement &+= 1
        return BSONTimestamp(seconds: UInt32(clamping: max(Int64(configuration.clock().timeIntervalSince1970), 0)), increment: timestampIncrement)
    }

    func collection(_ database: String, _ name: String) -> StoredCollection? {
        storage[database]?.collections[name]
    }

    /// What a read sees: a collection's documents, or a view's pipeline run on what it's on (views on views too).
    /// Empty when there's no such collection.
    func readableDocuments(_ database: String, _ name: String, depth: Int = 0) throws(ServerError) -> [BSONDocument] {
        guard let stored = collection(database, name) else { return [] }
        guard stored.kind == .view else { return stored.documents }
        guard depth < 20 else {
            throw ServerError(code: 149, codeName: "ViewDepthLimitExceeded", message: "View depth too deep or view cycle detected. Maximum depth is 20")
        }
        let (source, pipeline) = try viewDefinition(stored)
        let documents = try readableDocuments(database, source, depth: depth + 1)
        return try pipeline.run(documents, context: aggregationContext(database))
    }

    func viewDefinition(_ view: StoredCollection) throws(ServerError) -> (source: String, pipeline: AggregationPipeline) {
        guard case .string(let source)? = view.options["viewOn"] else { return ("", try AggregationPipeline([])) }
        var stages: [BSONDocument] = []
        if case .array(let values)? = view.options["pipeline"] {
            for value in values {
                if case .document(let stage) = value { stages.append(stage) }
            }
        }
        return (source, try AggregationPipeline(stages))
    }

    func aggregationContext(_ database: String) -> AggregationContext {
        AggregationContext(now: now, seed: configuration.seed) { name throws(ServerError) in
            try self.readableDocuments(database, name)
        }
    }

    /// A non-zero cursor ID that looks like a real server's.
    func makeCursorID() -> Int64 {
        while true {
            let id = Int64(bitPattern: cursorIDGenerator.next() & 0x7FFF_FFFF_FFFF_FFFF)
            if id != 0, cursors[id] == nil { return id }
        }
    }

    /// A cursor reply's first batch, keeping the rest on a new cursor when there's more.
    func cursorReply(_ documents: [BSONDocument], namespace: String, batchSize: Int?, singleBatch: Bool = false) -> BSONDocument {
        let (batch, rest) = Self.batch(documents[...], size: batchSize ?? 101)
        var id: Int64 = 0
        if !rest.isEmpty, !singleBatch {
            id = makeCursorID()
            cursors[id] = ServerCursor(namespace: namespace, remaining: rest)
        }
        let cursor: BSONDocument = [
            "firstBatch": .array(batch.map(BSONValue.document)),
            "id": .int64(id),
            "ns": .string(namespace),
        ]
        return ["cursor": .document(cursor), "ok": .double(1)]
    }

    /// Up to `size` documents (nil: no limit), stopping before 16 MiB unless the batch would otherwise be empty.
    static func batch(_ documents: ArraySlice<BSONDocument>, size: Int?) -> (ArraySlice<BSONDocument>, ArraySlice<BSONDocument>) {
        var end = documents.startIndex
        var bytes = 0
        let limit = size.map { documents.startIndex + min(max($0, 0), documents.count) } ?? documents.endIndex
        while end < documents.endIndex, end < limit {
            let next = BSONSize.of(documents[end])
            if end > documents.startIndex, bytes + next > maxBSONObjectSize { break }
            bytes += next
            end += 1
        }
        return (documents[documents.startIndex..<end], documents[end...])
    }

    /// Closes the cursors reading a namespace (dropped or renamed) or a database (`"db."` prefix).
    func closeCursors(where predicate: (String) -> Bool) {
        for (id, cursor) in cursors where predicate(cursor.namespace) {
            cursors[id] = nil
        }
    }

    // MARK: Storage

    private static func makeStorage(_ databases: [SampleDatabase]) -> [String: StoredDatabase] {
        var storage: [String: StoredDatabase] = [:]
        for database in databases {
            var stored = storage[database.name] ?? StoredDatabase()
            for collection in database.collections {
                stored.collections[collection.name] = StoredCollection(seed: collection, database: database.name)
            }
            // Views are listed in system.views, as MongoDB keeps them.
            let views = database.collections.filter { $0.options["viewOn"] != nil }
            if !views.isEmpty {
                var system = stored.collections["system.views"]
                    ?? StoredCollection(kind: .collection, options: [:], documents: [], indexes: [], uuid: Self.uuid(for: "\(database.name).system.views"))
                for view in views {
                    system.documents.removeAll { $0["_id"] == .string("\(database.name).\(view.name)") }
                    system.documents.append(Self.viewDocument(database: database.name, name: view.name, options: view.options))
                }
                stored.collections["system.views"] = system
            }
            if !stored.collections.isEmpty { storage[database.name] = stored }
        }
        return storage
    }

    static func viewDocument(database: String, name: String, options: BSONDocument) -> BSONDocument {
        ["_id": .string("\(database).\(name)"), "viewOn": options["viewOn"] ?? .string(""), "pipeline": options["pipeline"] ?? .array([])]
    }

    /// A collection's UUID: derived from its namespace, so it's the same on every run.
    static func uuid(for namespace: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("puggledb sample collection|\(namespace)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: - Contents

/// A database to seed the server with.
public struct SampleDatabase: Hashable, Sendable {
    public var name: String
    public var collections: [SampleCollection]

    public init(name: String, collections: [SampleCollection]) {
        self.name = name
        self.collections = collections
    }
}

/// A collection, view or time-series collection to seed the server with.
public struct SampleCollection: Hashable, Sendable {
    public var name: String
    /// Options as `create` takes them: `viewOn` and `pipeline` make a view, `timeseries` a time-series collection;
    /// `capped`, `size`, `max`, `validator`, `validationLevel` and the rest are kept as they are.
    public var options: BSONDocument
    /// Documents in insertion order. Each should have an `_id`; one is added when missing.
    public var documents: [BSONDocument]
    /// Indexes besides `_id_`, as `createIndexes` takes them: `{ key, name, unique, … }`.
    public var indexes: [BSONDocument]

    public init(name: String, options: BSONDocument = [:], documents: [BSONDocument] = [], indexes: [BSONDocument] = []) {
        self.name = name
        self.options = options
        self.documents = documents
        self.indexes = indexes
    }
}

struct StoredDatabase: Sendable {
    var collections: [String: StoredCollection] = [:]
}

struct StoredCollection: Sendable {
    enum Kind: Sendable {
        case collection
        case view
        case timeseries
    }

    var kind: Kind
    /// As `listCollections` reports them.
    var options: BSONDocument
    var documents: [BSONDocument]
    /// Every index but `_id_`, as `listIndexes` reports them: `{ v: 2, key, name, … }`.
    var indexes: [BSONDocument]
    var uuid: UUID
    /// What `$indexStats` reports, by index name; an index without an entry hasn't been used since the server started.
    var indexUsage: [String: IndexUsage] = [:]

    init(kind: Kind, options: BSONDocument, documents: [BSONDocument], indexes: [BSONDocument], uuid: UUID) {
        self.kind = kind
        self.options = options
        self.documents = documents
        self.indexes = indexes
        self.uuid = uuid
    }

    init(seed: SampleCollection, database: String) {
        if seed.options["viewOn"] != nil {
            kind = .view
            options = ["viewOn": seed.options["viewOn"] ?? .string(""), "pipeline": seed.options["pipeline"] ?? .array([])]
        } else if case .document(let timeseries)? = seed.options["timeseries"] {
            kind = .timeseries
            options = seed.options
            options["timeseries"] = .document(StoredCollection.normalizedTimeseries(timeseries))
        } else {
            kind = .collection
            options = seed.options
        }
        // A seed document without an `_id` gets one from its position, so it's the same on every run.
        documents = seed.documents.enumerated().map { index, document in
            guard document["_id"] == nil else { return UpdateApplier.movingIDToFront(document) }
            let id = ObjectId(head: 0x5EED_0000_0000_0000 | UInt64(index), tail: 0)
            return BSONDocument(elements: [BSONElement(key: "_id", value: .objectId(id))] + document.elements)
        }
        indexes = seed.indexes.map(StoredCollection.normalizedIndex)
        uuid = InMemoryMongoServer.uuid(for: "\(database).\(seed.name)")
    }

    /// `{ v: 2, key, name, … }`, naming the index from its key when it has no name.
    static func normalizedIndex(_ specification: BSONDocument) -> BSONDocument {
        var index: BSONDocument = ["v": .int32(2)]
        let key = specification["key"]?.documentValue ?? [:]
        index.append("key", .document(key))
        index.append("name", specification["name"] ?? .string(defaultIndexName(key)))
        for element in specification where !["v", "key", "name", "ns", "background"].contains(element.key) {
            // The simple collation is no collation: a server keeps no `collation` for it.
            if element.key == "collation", element.value.documentValue?["locale"] == .string("simple") { continue }
            index.append(element.key, element.value)
        }
        return index
    }

    /// "lastName_1_firstName_-1", as drivers name indexes.
    static func defaultIndexName(_ key: BSONDocument) -> String {
        key.map { element in
            let direction: String = switch element.value {
            case .string(let kind): kind
            default: ServerText.value(element.value).replacingOccurrences(of: ".0", with: "")
            }
            return "\(element.key)_\(direction)"
        }.joined(separator: "_")
    }

    /// Adds the defaults a server fills in: granularity "seconds" and the bucket span that goes with it.
    static func normalizedTimeseries(_ options: BSONDocument) -> BSONDocument {
        var normalized = options
        if normalized["granularity"] == nil, normalized["bucketMaxSpanSeconds"] == nil { normalized["granularity"] = .string("seconds") }
        if normalized["bucketMaxSpanSeconds"] == nil {
            let span: Int32 = switch normalized["granularity"]?.stringValue {
            case "minutes": 86_400
            case "hours": 2_592_000
            default: 3_600
            }
            normalized["bucketMaxSpanSeconds"] = .int32(span)
        }
        return normalized
    }
}

/// A connection's state: who signed in on it.
struct ConnectionState: Sendable {
    var user: (database: String, name: String)?
}

/// An open cursor: the documents its next batches will return.
struct ServerCursor: Sendable {
    let namespace: String
    var remaining: ArraySlice<BSONDocument>
}

/// `serverStatus.opcounters` and friends.
struct OperationCounters: Sendable {
    var insert: Int64 = 0
    var query: Int64 = 0
    var update: Int64 = 0
    var delete: Int64 = 0
    var getmore: Int64 = 0
    var command: Int64 = 0
    var requests: Int64 = 0
    var userAsserts: Int32 = 0

    mutating func record(_ name: String) {
        requests += 1
        switch name {
        case "find": query += 1
        case "getMore": getmore += 1
        case "insert", "update", "delete": break
        default: command += 1
        }
    }
}

/// Reads a command's fields, failing with the server's type errors.
struct CommandFields {
    let command: BSONDocument
    let name: String

    init(_ command: BSONDocument) {
        self.command = command
        name = command.keys.first ?? ""
    }

    private func wrongType(_ key: String, _ value: BSONValue, expected: String) -> ServerError {
        .typeMismatch("BSON field '\(name).\(key)' is the wrong type '\(value.type.queryAlias)', expected type '\(expected)'")
    }

    /// The command's own value as a collection name.
    func collectionName() throws(ServerError) -> String {
        guard case .string(let collection)? = command[name] else {
            throw .invalidNamespace("collection name has invalid type \(command[name]?.type.queryAlias ?? "missing")")
        }
        guard !collection.isEmpty else { throw .invalidNamespace("Invalid namespace specified '\(collection)'") }
        return collection
    }

    func string(_ key: String) throws(ServerError) -> String? {
        guard let value = command[key] else { return nil }
        guard case .string(let string) = value else { throw wrongType(key, value, expected: "string") }
        return string
    }

    func document(_ key: String) throws(ServerError) -> BSONDocument? {
        guard let value = command[key], value != .null else { return nil }
        guard case .document(let document) = value else { throw wrongType(key, value, expected: "object") }
        return document
    }

    func array(_ key: String) throws(ServerError) -> [BSONValue]? {
        guard let value = command[key] else { return nil }
        guard case .array(let elements) = value else { throw wrongType(key, value, expected: "array") }
        return elements
    }

    func integer(_ key: String) throws(ServerError) -> Int? {
        guard let value = command[key], value != .null else { return nil }
        guard value.isNumber, let number = NumericValue(value), let integer = QueryMatcher.truncatedInteger(number) else {
            throw .typeMismatch("BSON field '\(name).\(key)' is the wrong type '\(value.type.queryAlias)', expected types '[long, int, decimal, double]'")
        }
        return Int(clamping: integer)
    }

    /// A count that may not be negative (skip, limit, batchSize).
    func nonNegative(_ key: String) throws(ServerError) -> Int? {
        guard let value = try integer(key) else { return nil }
        guard value >= 0 else { throw .badValue("BSON field '\(key)' value must be >= 0, actual value '\(value)'") }
        return value
    }

    func bool(_ key: String) throws(ServerError) -> Bool? {
        guard let value = command[key], value != .null else { return nil }
        switch value {
        case .bool(let bool): return bool
        case .int32, .int64, .double, .decimal128: return value.isTruthyQueryFlag
        default: throw wrongType(key, value, expected: "bool")
        }
    }
}
