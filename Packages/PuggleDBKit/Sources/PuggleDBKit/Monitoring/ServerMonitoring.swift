import Foundation

// MARK: Server status

/// Operations counted since the server started (`opcounters`).
public struct OperationCounts: Hashable, Sendable {
    public var insert: Int64
    public var query: Int64
    public var update: Int64
    public var delete: Int64
    public var getmore: Int64
    public var command: Int64

    public init(insert: Int64 = 0, query: Int64 = 0, update: Int64 = 0, delete: Int64 = 0, getmore: Int64 = 0, command: Int64 = 0) {
        self.insert = insert
        self.query = query
        self.update = update
        self.delete = delete
        self.getmore = getmore
        self.command = command
    }
}

/// The numbers the Server Status charts draw, read from one `serverStatus` reply. What the reply lacks (a mongos has
/// no storage engine, a user may not see everything) is nil. Numbers are read whatever their BSON type; a counter the
/// reply lacks is 0.
public struct ServerStatusSample: Hashable, Sendable {
    /// When the sample was taken: the reply's `localTime`, else when it arrived.
    public var time: Date
    public var host: String
    public var version: String
    /// "mongod" or "mongos".
    public var process: String
    /// Seconds since the server started: `uptimeMillis`, else `uptime`.
    public var uptime: TimeInterval
    /// "wiredTiger", "inMemory"; nil on a mongos.
    public var storageEngine: String?
    public var operations: OperationCounts
    public var currentConnections: Int
    public var availableConnections: Int
    public var activeConnections: Int?
    public var totalConnectionsCreated: Int64
    public var bytesIn: Int64
    public var bytesOut: Int64
    public var requests: Int64
    /// Memory in MiB; nil where the platform doesn't report it.
    public var residentMemoryMB: Int?
    public var virtualMemoryMB: Int?
    /// Operations waiting for a lock (`globalLock.currentQueue`).
    public var queuedReaders: Int?
    public var queuedWriters: Int?
    /// Clients running an operation (`globalLock.activeClients`).
    public var activeReaders: Int?
    public var activeWriters: Int?
    /// The storage engine's cache: bytes in it, and its size. Only WiredTiger has one.
    public var cacheBytes: Int64?
    public var cacheMaximumBytes: Int64?
    /// A replica set member's set, and whether it's the primary.
    public var replicaSetName: String?
    public var isWritablePrimary: Bool?
    /// The whole reply.
    public var document: BSONDocument

    public init(document: BSONDocument, receivedAt: Date) {
        let counters = document["opcounters"]?.documentValue ?? [:]
        let connections = document["connections"]?.documentValue ?? [:]
        let network = document["network"]?.documentValue ?? [:]
        let memory = document["mem"]?.documentValue
        let globalLock = document["globalLock"]?.documentValue
        let queue = globalLock?["currentQueue"]?.documentValue
        let activeClients = globalLock?["activeClients"]?.documentValue
        let cache = document["wiredTiger"]?.documentValue?["cache"]?.documentValue
        let replication = document["repl"]?.documentValue

        time = StatusReading.date(document["localTime"]) ?? receivedAt
        host = document["host"]?.stringValue ?? ""
        version = document["version"]?.stringValue ?? ""
        process = document["process"]?.stringValue ?? ""
        uptime = StatusReading.int64(document["uptimeMillis"]).map { TimeInterval($0) / 1000 } ?? StatusReading.double(document["uptime"]) ?? 0
        storageEngine = StatusReading.text(document["storageEngine"]?.documentValue?["name"])
        operations = OperationCounts(
            insert: StatusReading.int64(counters["insert"]) ?? 0,
            query: StatusReading.int64(counters["query"]) ?? 0,
            update: StatusReading.int64(counters["update"]) ?? 0,
            delete: StatusReading.int64(counters["delete"]) ?? 0,
            getmore: StatusReading.int64(counters["getmore"]) ?? 0,
            command: StatusReading.int64(counters["command"]) ?? 0
        )
        currentConnections = StatusReading.int(connections["current"]) ?? 0
        availableConnections = StatusReading.int(connections["available"]) ?? 0
        activeConnections = StatusReading.int(connections["active"])
        totalConnectionsCreated = StatusReading.int64(connections["totalCreated"]) ?? 0
        bytesIn = StatusReading.int64(network["bytesIn"]) ?? 0
        bytesOut = StatusReading.int64(network["bytesOut"]) ?? 0
        requests = StatusReading.int64(network["numRequests"]) ?? 0
        residentMemoryMB = StatusReading.int(memory?["resident"])
        virtualMemoryMB = StatusReading.int(memory?["virtual"])
        queuedReaders = StatusReading.int(queue?["readers"])
        queuedWriters = StatusReading.int(queue?["writers"])
        activeReaders = StatusReading.int(activeClients?["readers"])
        activeWriters = StatusReading.int(activeClients?["writers"])
        cacheBytes = StatusReading.int64(cache?["bytes currently in the cache"])
        cacheMaximumBytes = StatusReading.int64(cache?["maximum bytes configured"])
        replicaSetName = StatusReading.text(replication?["setName"])
        isWritablePrimary = StatusReading.bool(replication?["isWritablePrimary"] ?? replication?["ismaster"])
        self.document = document
    }
}

/// What changed per second between two samples: the rates the charts draw.
public struct ServerStatusRates: Hashable, Sendable {
    /// Seconds between the samples.
    public var interval: TimeInterval
    /// Operations per second, of each kind.
    public var insert: Double
    public var query: Double
    public var update: Double
    public var delete: Double
    public var getmore: Double
    public var command: Double
    public var bytesInPerSecond: Double
    public var bytesOutPerSecond: Double
    public var requestsPerSecond: Double
    public var connectionsCreatedPerSecond: Double

    /// Nil when no time passed between them, or a counter went backwards (the server restarted, or they're from
    /// different servers). The time between them is their `time`s', or when those are no help (the same `localTime`),
    /// their uptimes'. Samples from different hosts or processes, or with a later uptime that's shorter, are from
    /// different runs of a server, so they give nil too.
    public init?(from earlier: ServerStatusSample, to later: ServerStatusSample) {
        guard earlier.host == later.host, earlier.process == later.process else { return nil }
        if earlier.uptime > 0, later.uptime > 0, later.uptime < earlier.uptime { return nil }
        var interval = later.time.timeIntervalSince(earlier.time)
        if interval <= 0 { interval = later.uptime - earlier.uptime }
        guard interval > 0, interval.isFinite else { return nil }
        let counters: [(earlier: Int64, later: Int64)] = [
            (earlier.operations.insert, later.operations.insert), (earlier.operations.query, later.operations.query),
            (earlier.operations.update, later.operations.update), (earlier.operations.delete, later.operations.delete),
            (earlier.operations.getmore, later.operations.getmore), (earlier.operations.command, later.operations.command),
            (earlier.bytesIn, later.bytesIn), (earlier.bytesOut, later.bytesOut), (earlier.requests, later.requests),
            (earlier.totalConnectionsCreated, later.totalConnectionsCreated),
        ]
        guard counters.allSatisfy({ $0.later >= $0.earlier }) else { return nil }
        func rate(_ from: Int64, _ to: Int64) -> Double { (Double(to) - Double(from)) / interval }
        self.interval = interval
        insert = rate(earlier.operations.insert, later.operations.insert)
        query = rate(earlier.operations.query, later.operations.query)
        update = rate(earlier.operations.update, later.operations.update)
        delete = rate(earlier.operations.delete, later.operations.delete)
        getmore = rate(earlier.operations.getmore, later.operations.getmore)
        command = rate(earlier.operations.command, later.operations.command)
        bytesInPerSecond = rate(earlier.bytesIn, later.bytesIn)
        bytesOutPerSecond = rate(earlier.bytesOut, later.bytesOut)
        requestsPerSecond = rate(earlier.requests, later.requests)
        connectionsCreatedPerSecond = rate(earlier.totalConnectionsCreated, later.totalConnectionsCreated)
    }
}

// MARK: Current operations

/// An operation running on a server (or an idle connection, session or cursor), as `$currentOp` describes it.
public struct CurrentOperation: Hashable, Sendable, Identifiable {
    /// What `killOp` takes: a number, or "shard:number" on a sharded cluster. Nil for idle entries.
    public var opid: BSONValue?
    /// The op ID's text; for an idle cursor or session, its cursor or session ID; for anything else idle, its
    /// description ("conn42"). Unique in a listing from `currentOperations(_:)`, which numbers repeats.
    public var id: String
    /// "op", "idleSession" or "idleCursor". An idle connection is an "op" that isn't active.
    public var type: String?
    /// `op`: "query", "insert", "update", "remove", "getmore", "command", "killcursors", "none". "none" for an entry
    /// without one (an idle connection or cursor).
    public var operation: String
    /// "shop.orders"; nil for the server's own threads, whose `ns` is empty.
    public var namespace: String?
    public var isActive: Bool
    public var secondsRunning: Int?
    public var microsecondsRunning: Int64?
    /// The client's address ("127.0.0.1:53322"): `client`, or `client_s` from a router.
    public var client: String?
    /// The client application's name, from its handshake.
    public var appName: String?
    /// `desc`: "conn42", or a system thread's name.
    public var description: String?
    public var connectionID: Int?
    /// The server running it.
    public var host: String?
    public var shard: String?
    /// "ann@admin", for each user running it.
    public var users: [String]
    /// The command, or for a getMore (and an idle cursor) the command that opened its cursor.
    public var command: BSONDocument?
    public var planSummary: String?
    public var waitingForLock: Bool
    public var numYields: Int?
    /// The whole entry, for Show JSON.
    public var document: BSONDocument

    /// Nil only for a document that describes no operation at all (no type, opid, description, `op`, connection,
    /// cursor or session).
    public init?(document: BSONDocument) {
        let markers = ["type", "opid", "desc", "op", "connectionId", "cursor", "lsid"]
        guard markers.contains(where: { document[$0] != nil }) else { return nil }
        let type = document["type"]?.stringValue
        let opid = document["opid"].flatMap { $0 == .null ? nil : $0 }
        let shard = StatusReading.text(document["shard"])
        self.opid = opid
        id = CurrentOperationListing.identifier(of: document, opid: opid, type: type, shard: shard)
        self.type = type
        operation = StatusReading.text(document["op"]) ?? "none"
        namespace = StatusReading.text(document["ns"])
        isActive = StatusReading.bool(document["active"]) ?? false
        secondsRunning = StatusReading.int(document["secs_running"])
        microsecondsRunning = StatusReading.int64(document["microsecs_running"])
        client = StatusReading.text(document["client"]) ?? StatusReading.text(document["client_s"])
        appName = StatusReading.text(document["appName"])
        description = StatusReading.text(document["desc"])
        connectionID = StatusReading.int(document["connectionId"])
        host = StatusReading.text(document["host"])
        self.shard = shard
        users = (document["effectiveUsers"]?.arrayValue ?? []).compactMap { value in
            guard let user = value.documentValue?["user"]?.stringValue else { return nil }
            guard let database = value.documentValue?["db"]?.stringValue else { return user }
            return "\(user)@\(database)"
        }
        command = CurrentOperationListing.command(of: document)
        planSummary = StatusReading.text(document["planSummary"]) ?? StatusReading.text(document["cursor"]?.documentValue?["planSummary"])
        waitingForLock = StatusReading.bool(document["waitingForLock"]) ?? false
        numYields = StatusReading.int(document["numYields"])
        self.document = document
    }

    /// An internal operation of the server's own (replication, the TTL monitor…), with no client connection: 8.0 marks
    /// them `isFromUserConnection: false`. Idle cursors and sessions belong to clients, so they never are.
    public var isSystem: Bool {
        CurrentOperationListing.isSystem(document, type: type)
    }
}

/// Which operations the Current Operations list asks for.
public struct CurrentOperationFilter: Hashable, Sendable {
    /// Idle connections, sessions and cursors too.
    public var includesIdle: Bool
    /// The server's own operations too.
    public var includesSystem: Bool
    /// Only the signed-in user's operations: all a user without the `inprog` privilege may see.
    public var ownOnly: Bool
    /// Only operations running at least this many seconds (0 or nil for any), which leaves out idle entries.
    public var minimumSeconds: Int?
    /// Only these kinds (`op`: "query", "update"…); empty for every kind.
    public var operations: Set<String>
    /// Only operations on this database or collection ("shop", "shop.orders").
    public var namespace: String?

    public init(includesIdle: Bool = false, includesSystem: Bool = true, ownOnly: Bool = false, minimumSeconds: Int? = nil,
                operations: Set<String> = [], namespace: String? = nil) {
        self.includesIdle = includesIdle
        self.includesSystem = includesSystem
        self.ownOnly = ownOnly
        self.minimumSeconds = minimumSeconds
        self.operations = operations
        self.namespace = namespace
    }
}

// MARK: Statistics

/// A collection's statistics (`collStats`, or `$collStats` on servers without it). Reads either reply: `collStats`'
/// fields at the top, or `$collStats`' inside `storageStats`.
public struct CollectionStatistics: Hashable, Sendable {
    public struct IndexSize: Hashable, Sendable {
        public var name: String
        public var bytes: Int64

        public init(name: String, bytes: Int64) {
            self.name = name
            self.bytes = bytes
        }
    }

    public var namespace: String
    public var count: Int64
    /// The documents' size in bytes, uncompressed. 0 for a view, which stores nothing of its own.
    public var size: Int64
    public var averageObjectSize: Int64?
    /// Bytes on disk, and of those, free for reuse. Nil for a view.
    public var storageSize: Int64?
    public var freeStorageSize: Int64?
    public var totalIndexSize: Int64?
    /// In the reply's order.
    public var indexSizes: [IndexSize]
    public var isCapped: Bool
    public var maxSize: Int64?
    public var maxDocuments: Int64?
    /// The whole reply; for a view, `{ ns, count }`.
    public var document: BSONDocument

    public init(document: BSONDocument) {
        let stats = document["storageStats"]?.documentValue ?? document
        namespace = document["ns"]?.stringValue ?? stats["ns"]?.stringValue ?? ""
        count = StatusReading.int64(stats["count"] ?? document["count"]) ?? 0
        size = StatusReading.int64(stats["size"]) ?? 0
        averageObjectSize = StatusReading.int64(stats["avgObjSize"])
        storageSize = StatusReading.int64(stats["storageSize"])
        freeStorageSize = StatusReading.int64(stats["freeStorageSize"])
        totalIndexSize = StatusReading.int64(stats["totalIndexSize"])
        indexSizes = (stats["indexSizes"]?.documentValue ?? [:]).map { IndexSize(name: $0.key, bytes: StatusReading.int64($0.value) ?? 0) }
        isCapped = StatusReading.bool(stats["capped"]) ?? false
        maxSize = StatusReading.int64(stats["maxSize"])
        maxDocuments = StatusReading.int64(stats["max"])
        self.document = document
    }
}

/// A database's statistics (`dbStats`).
public struct DatabaseStatistics: Hashable, Sendable {
    public var database: String
    public var collections: Int
    public var views: Int
    public var objects: Int64
    public var averageObjectSize: Double?
    public var dataSize: Int64
    public var storageSize: Int64?
    public var indexes: Int
    public var indexSize: Int64?
    public var totalSize: Int64?
    /// The file system the database is on: used and total bytes. Nil when the server doesn't say, as for a database
    /// that doesn't exist yet (it reports 0 for both).
    public var fsUsedSize: Int64?
    public var fsTotalSize: Int64?
    public var document: BSONDocument

    public init(document: BSONDocument) {
        database = document["db"]?.stringValue ?? ""
        collections = StatusReading.int(document["collections"]) ?? 0
        views = StatusReading.int(document["views"]) ?? 0
        objects = StatusReading.int64(document["objects"]) ?? 0
        averageObjectSize = StatusReading.double(document["avgObjSize"])
        dataSize = StatusReading.int64(document["dataSize"]) ?? 0
        storageSize = StatusReading.int64(document["storageSize"])
        indexes = StatusReading.int(document["indexes"]) ?? 0
        indexSize = StatusReading.int64(document["indexSize"])
        totalSize = StatusReading.int64(document["totalSize"])
        let fsTotal = StatusReading.int64(document["fsTotalSize"])
        fsTotalSize = fsTotal == 0 ? nil : fsTotal
        fsUsedSize = fsTotalSize == nil ? nil : StatusReading.int64(document["fsUsedSize"])
        self.document = document
    }
}

// MARK: The session

/// These commands go where `runCommand` sends them: the primary, or the one server of a direct connection. Each carries
/// the app's comment and a 15-second `maxTimeMS`. The statistics' fallbacks (`$collStats`, a count) are reads, which
/// follow the connection's read preference.
extension MongoSession {
    /// The `serverStatus` reply.
    public func serverStatus() async throws -> BSONDocument {
        try await runCommand(MonitoringCommands.serverStatus(), on: "admin")
    }

    public func serverStatusSample() async throws -> ServerStatusSample {
        let reply = try await serverStatus()
        return ServerStatusSample(document: reply, receivedAt: Date())
    }

    /// The `buildInfo` reply.
    public func buildInfo() async throws -> BSONDocument {
        try await runCommand(CommandBuilder.buildInfo(), on: "admin")
    }

    /// The `hostInfo` reply.
    public func hostInfo() async throws -> BSONDocument {
        try await runCommand(MonitoringCommands.hostInfo(), on: "admin")
    }

    /// The `getCmdLineOpts` reply: how the server was started.
    public func commandLineOptions() async throws -> BSONDocument {
        try await runCommand(MonitoringCommands.commandLineOptions(), on: "admin")
    }

    /// The `replSetGetStatus` reply, or nil when the server isn't a replica set member: a standalone (which answers
    /// NoReplicationEnabled) or a router (asked nothing, since it has no set of its own). A member started for a set
    /// that hasn't been initiated throws the server's NotYetInitialized, which says so.
    public func replicaSetStatus() async throws -> BSONDocument? {
        if server.topology == .sharded || server.topology == .loadBalanced { return nil }
        do {
            return try await runCommand(MonitoringCommands.replicaSetStatus(), on: "admin")
        } catch let error as DatabaseError where error.serverCode == MonitoringCommands.noReplicationCode
            || error.serverCode == ErrorMapping.commandNotFoundCode {
            // Only a router doesn't know the command.
            return nil
        }
    }

    /// The operations running now (`$currentOp` on `admin`), longest-running first. A user who may only see their own
    /// operations gets those, rather than an error.
    public func currentOperations(_ filter: CurrentOperationFilter) async throws -> [CurrentOperation] {
        try await currentOperationsReport(filter).operations
    }

    /// The operations running now, as `currentOperations(_:)` lists them, and whether they're only the user's own:
    /// because the filter asked (`ownOnly`), or because the server refused to show the user anyone else's (a user
    /// without the `inprog` privilege), so the listing asked again for the user's own. `onlyOwn && !filter.ownOnly`
    /// is the second case, for "Showing only your operations".
    public func currentOperationsReport(_ filter: CurrentOperationFilter) async throws -> (operations: [CurrentOperation], onlyOwn: Bool) {
        do {
            let documents = try await listCurrentOperations(filter, allUsers: !filter.ownOnly)
            return (CurrentOperationListing.listed(documents.compactMap(CurrentOperation.init(document:))), filter.ownOnly)
        } catch let error as DatabaseError where error.serverCode == DatabaseError.unauthorizedCode && !filter.ownOnly {
            let documents = try await listCurrentOperations(filter, allUsers: false)
            return (CurrentOperationListing.listed(documents.compactMap(CurrentOperation.init(document:))), true)
        }
    }

    /// Every entry of one `$currentOp` listing, through `getMore` when it doesn't fit in one batch.
    private func listCurrentOperations(_ filter: CurrentOperationFilter, allUsers: Bool) async throws -> [BSONDocument] {
        var reply = try await runCommand(MonitoringCommands.currentOperations(filter, allUsers: allUsers), on: "admin")
        var documents: [BSONDocument] = []
        while true {
            let batch: CommandReplies.CursorBatch
            do {
                batch = try CommandReplies.cursorBatch(reply)
            } catch {
                throw DatabaseError.invalidReply(error)
            }
            documents += batch.documents
            guard !batch.isExhausted else { return documents }
            reply = try await runCommand(MonitoringCommands.moreOperations(cursorID: batch.cursorID), on: "admin")
        }
    }

    /// Asks the server to stop an operation (`killOp`). Refused on a read-only connection. The server answers the same
    /// whether or not the operation was still running.
    public func killOperation(_ opid: BSONValue) async throws {
        _ = try await runCommand(MonitoringCommands.killOperation(opid), on: "admin")
    }

    /// `collStats`, or `$collStats` from a server that refuses it (one without the command, or keeping to the Stable
    /// API), whose per-shard documents are added up. A view has no storage of its own, so its statistics are its
    /// count alone; so are a time-series collection's count, which `collStats` leaves out. A collection that doesn't
    /// exist has empty statistics.
    public func statistics(of namespace: CollectionNamespace) async throws -> CollectionStatistics {
        var statistics: CollectionStatistics
        do {
            statistics = CollectionStatistics(document: try await runCommand(CommandBuilder.collStats(namespace.collection), on: namespace.database))
        } catch let error as DatabaseError where MonitoringCommands.collStatsRefusalCodes.contains(error.serverCode ?? 0) {
            do {
                let documents = try await aggregate(namespace, pipeline: MonitoringCommands.collectionStatisticsPipeline, limit: 10_000)
                statistics = CollectionStatistics(document: StatisticsReading.combined(documents, namespace: namespace.description))
            } catch let error as DatabaseError where error.serverCode == ErrorMapping.namespaceNotFoundCode {
                return CollectionStatistics(document: StatisticsReading.empty(namespace: namespace.description))
            } catch let error as DatabaseError where error.serverCode == MonitoringCommands.viewCode {
                return try await viewStatistics(namespace)
            }
        } catch let error as DatabaseError where error.serverCode == MonitoringCommands.viewCode {
            return try await viewStatistics(namespace)
        }
        let stats = statistics.document["storageStats"]?.documentValue ?? statistics.document
        if stats["count"] == nil, statistics.document["count"] == nil {
            statistics.count = Int64(try await count(of: namespace, spec: QuerySpec()))
        }
        return statistics
    }

    private func viewStatistics(_ namespace: CollectionNamespace) async throws -> CollectionStatistics {
        let count = try await count(of: namespace, spec: QuerySpec())
        return CollectionStatistics(document: ["ns": .string(namespace.description), "count": .int64(Int64(count))])
    }

    /// `dbStats`.
    public func statistics(ofDatabase database: String) async throws -> DatabaseStatistics {
        DatabaseStatistics(document: try await runCommand(MonitoringCommands.databaseStatistics(), on: database))
    }
}
