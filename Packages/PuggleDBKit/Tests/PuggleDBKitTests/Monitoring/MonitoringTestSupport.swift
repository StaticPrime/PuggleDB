import Foundation
@testable import PuggleDBKit

/// Sessions on in-process servers for the monitoring tests, and replies MongoDB 8.0.38 gave, written in shell syntax
/// as the app shows them: cut to the sections the app reads, with host names and addresses changed and other clients'
/// handshakes replaced by PuggleDB's own.
enum MonitoringTest {
    /// A session on `handler` through the whole client, wire protocol included.
    static func session(_ handler: some MongoCommandHandler, readOnly: Bool = false) async throws -> any MongoSession {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Monitoring")
        profile.isReadOnly = readOnly
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: handler), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
        return try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
    }

    static func document(_ text: String) throws -> BSONDocument {
        try ShellSyntax.parseDocument(text)
    }

    /// A standalone's `serverStatus`, 94 seconds after it started.
    static let standaloneStatus = #"""
        {
          host: "db1.example.net",
          version: "8.0.38",
          process: "mongod",
          service: ["shard"],
          pid: NumberLong(1),
          uptime: 94.0,
          uptimeMillis: NumberLong(94492),
          uptimeEstimate: NumberLong(94),
          localTime: ISODate("2026-11-28T00:06:50.766Z"),
          asserts: { regular: 0, warning: 0, msg: 0, user: 14, tripwire: 0, rollovers: 0 },
          connections: {
            current: 1, available: 100299, totalCreated: 9, rejected: 0, active: 1, queuedForEstablishment: NumberLong(0),
            establishmentRateLimit: { rejected: NumberLong(0), exempted: NumberLong(0), interruptedDueToClientDisconnect: NumberLong(0) },
            threaded: 1, exhaustIsMaster: NumberLong(0), exhaustHello: NumberLong(0), awaitingTopologyChanges: NumberLong(0),
            loadBalanced: NumberLong(0)
          },
          globalLock: {
            totalTime: NumberLong(94667000),
            currentQueue: { total: 0, readers: 0, writers: 0 },
            activeClients: { total: 0, readers: 0, writers: 0 }
          },
          network: {
            bytesIn: NumberLong(4430), bytesOut: NumberLong(242198), physicalBytesIn: NumberLong(4430), physicalBytesOut: NumberLong(242198),
            numSlowDNSOperations: NumberLong(0), numSlowSSLOperations: NumberLong(0), numRequests: NumberLong(20)
          },
          opcounters: {
            insert: NumberLong(0), query: NumberLong(1), update: NumberLong(0), delete: NumberLong(0), getmore: NumberLong(0),
            command: NumberLong(21)
          },
          storageEngine: {
            name: "wiredTiger", supportsCommittedReads: true, oldestRequiredTimestampForCrashRecovery: Timestamp({ t: 0, i: 0 }),
            supportsPendingDrops: true, dropPendingIdents: NumberLong(0), supportsSnapshotReadConcern: true, readOnly: false,
            persistent: true, backupCursorOpen: false
          },
          wiredTiger: {
            uri: "statistics:",
            cache: {
              "bytes currently in the cache": 52290,
              "bytes read into cache": 0,
              "bytes written from cache": 26611,
              "maximum bytes configured": NumberLong(3571449856),
              "tracked dirty bytes in the cache": 1097
            }
          },
          mem: { bits: 64, resident: 196, virtual: 3657, supported: true, secureAllocByteCount: 0, secureAllocBytesInPages: 0 },
          ok: 1.0
        }
        """#

    /// The `repl` section of a replica set's primary.
    static let primaryReplication = #"""
        {
          topologyVersion: { processId: ObjectId("6b0a1ac7394566fe094f70c4"), counter: NumberLong(6) },
          hosts: ["db2.example.net:27998"],
          setName: "rs0",
          setVersion: 1,
          isWritablePrimary: true,
          secondary: false,
          primary: "db2.example.net:27998",
          me: "db2.example.net:27998",
          electionId: ObjectId("7fffffff0000000000000001"),
          rbid: 1
        }
        """#

    /// The `$currentOp` aggregate listing itself, with idle connections, sessions and cursors.
    static let runningAggregate = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "conn30",
          connectionId: 30,
          client: "203.0.113.7:17226",
          appName: "PuggleDB",
          clientMetadata: {
            application: { name: "PuggleDB" },
            driver: { name: "PuggleDB", version: "1.0.0" },
            os: { type: "Darwin", name: "macOS", architecture: "arm64", version: "27.2.0" },
            platform: "Swift"
          },
          active: true,
          currentOpTime: "2026-11-28T00:07:21.768+00:00",
          isFromUserConnection: true,
          threaded: true,
          opid: 45058,
          secs_running: NumberLong(0),
          microsecs_running: NumberLong(93),
          op: "command",
          ns: "admin.$cmd.aggregate",
          redacted: false,
          command: {
            aggregate: 1,
            pipeline: [{ $currentOp: { allUsers: true, idleConnections: true, idleSessions: true, idleCursors: true } }],
            cursor: {},
            comment: "PuggleDB current operations",
            $db: "admin"
          },
          queryFramework: "classic",
          numYields: 0,
          numInterruptChecks: NumberLong(1),
          queues: {
            ingress: { admissions: 1, totalTimeQueuedMicros: NumberLong(0) },
            execution: { admissions: 0, totalTimeQueuedMicros: NumberLong(0) }
          },
          currentQueue: null,
          locks: {},
          waitingForLock: false,
          lockStats: {},
          waitingForFlowControl: false,
          flowControlStats: {}
        }
        """#

    /// A find that has run for eight seconds (a `$where` that sleeps).
    static let slowQuery = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "conn20",
          connectionId: 20,
          client: "127.0.0.1:41378",
          appName: "Orders",
          clientMetadata: { application: { name: "Orders" }, driver: { name: "PuggleDB", version: "1.0.0" } },
          active: true,
          currentOpTime: "2026-11-28T00:07:21.768+00:00",
          effectiveUsers: [{ user: "ann", db: "shop" }],
          isFromUserConnection: true,
          threaded: true,
          opid: 35841,
          lsid: { id: UUID("d81b95b7-2e5b-443d-a6a2-140619afcbdd"), uid: BinData(0, "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=") },
          secs_running: NumberLong(8),
          microsecs_running: NumberLong(8418688),
          op: "query",
          ns: "shop.one",
          redacted: false,
          command: {
            find: "one",
            filter: { $where: "sleep(40000); return true" },
            lsid: { id: UUID("d81b95b7-2e5b-443d-a6a2-140619afcbdd") },
            $db: "shop"
          },
          queryFramework: "classic",
          planSummary: "COLLSCAN",
          numYields: 0,
          numInterruptChecks: NumberLong(19),
          currentQueue: null,
          queryShapeHash: "CE4421D0ACEB59302974A9D52AB0CB299AA06CD69422A0B09F496F938E14FB2F",
          locks: { Global: "r" },
          waitingForLock: false,
          lockStats: { Global: { acquireCount: { r: NumberLong(3) } } },
          waitingForFlowControl: false,
          flowControlStats: {}
        }
        """#

    /// A connection that isn't running anything, listed with `idleConnections`.
    static let idleConnection = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "conn28",
          connectionId: 28,
          client: "127.0.0.1:41452",
          appName: "Reports",
          clientMetadata: { application: { name: "Reports" }, driver: { name: "PuggleDB", version: "1.0.0" } },
          active: false,
          currentOpTime: "2026-11-28T00:07:21.768+00:00",
          isFromUserConnection: true,
          threaded: true
        }
        """#

    /// The server's own threads: one running (WiredTiger's checkpoints), others idle, two of them with one name.
    static let checkpointer = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "Checkpointer",
          active: true,
          currentOpTime: "2026-11-28T00:06:50.787+00:00",
          isFromUserConnection: false,
          opid: 4097,
          op: "none",
          ns: "",
          redacted: false,
          command: {},
          numYields: 0,
          numInterruptChecks: NumberLong(0),
          currentQueue: null,
          locks: {},
          waitingForLock: false,
          lockStats: {},
          waitingForFlowControl: false,
          flowControlStats: {}
        }
        """#

    static let ttlMonitor = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "TTLMonitor",
          active: false,
          currentOpTime: "2026-11-28T00:06:50.787+00:00",
          effectiveUsers: [{ user: "__system", db: "local" }],
          isFromUserConnection: false
        }
        """#

    static let javaScriptThread = #"""
        {
          type: "op",
          host: "db1.example.net:27017",
          desc: "js",
          active: false,
          currentOpTime: "2026-11-28T00:07:21.768+00:00",
          isFromUserConnection: false
        }
        """#

    /// A cursor left open between batches, listed with `idleCursors`.
    static let idleCursor = #"""
        {
          type: "idleCursor",
          host: "db1.example.net:27017",
          ns: "shop.big",
          lsid: { id: UUID("5ae26b54-ceef-41da-9ce8-31874e4d1065"), uid: BinData(0, "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=") },
          planSummary: "COLLSCAN",
          cursor: {
            cursorId: NumberLong("4241657957863859533"),
            createdDate: ISODate("2026-11-28T00:07:13.409Z"),
            lastAccessDate: ISODate("2026-11-28T00:07:13.409Z"),
            nDocsReturned: NumberLong(2),
            nBatchesReturned: NumberLong(1),
            noCursorTimeout: false,
            tailable: false,
            awaitData: false,
            originatingCommand: {
              find: "big",
              filter: { n: { $gte: 0 } },
              batchSize: 2,
              lsid: { id: UUID("5ae26b54-ceef-41da-9ce8-31874e4d1065") },
              $db: "shop"
            }
          }
        }
        """#

    /// Every entry above, in the order the server listed them.
    static func listing() throws -> [BSONDocument] {
        try [runningAggregate, idleConnection, slowQuery, javaScriptThread, javaScriptThread, checkpointer, ttlMonitor, idleCursor].map(document)
    }

    /// `collStats` of a collection with a second index, its storage engine's details left out.
    static let collStats = #"""
        {
          ns: "shop.big", size: 1050, count: 50, avgObjSize: 21, numOrphanDocs: 0, storageSize: 20480, freeStorageSize: 0,
          capped: false, wiredTiger: { type: "file" }, nindexes: 2, indexDetails: {}, indexBuilds: [], totalIndexSize: 40960,
          indexSizes: { _id_: 20480, n_1: 20480 }, totalSize: 61440, scaleFactor: 1, ok: 1.0
        }
        """#

    /// `collStats` of a capped collection.
    static let cappedCollStats = #"""
        {
          ns: "shop.capped", size: 58, count: 2, avgObjSize: 29, numOrphanDocs: 0, storageSize: 20480, freeStorageSize: 0,
          capped: true, max: 50, maxSize: 100000, nindexes: 1, indexDetails: {}, indexBuilds: [], totalIndexSize: 20480,
          indexSizes: { _id_: 20480 }, totalSize: 40960, scaleFactor: 1, ok: 1.0
        }
        """#

    /// What `$collStats: { storageStats: {}, count: {} }` gives for the same collection as `collStats`.
    static let collStatsStage = #"""
        {
          ns: "shop.big",
          host: "db1.example.net:27017",
          localTime: ISODate("2026-11-28T00:09:33.314Z"),
          storageStats: {
            size: 1050, count: 50, avgObjSize: 21, numOrphanDocs: 0, storageSize: 20480, freeStorageSize: 0, capped: false,
            nindexes: 2, indexBuilds: [], totalIndexSize: 40960, indexSizes: { _id_: 20480, n_1: 20480 }, totalSize: 61440,
            scaleFactor: 1
          },
          count: 50
        }
        """#

    /// `dbStats`, whose sizes are Doubles.
    static let dbStats = #"""
        {
          db: "shop", collections: NumberLong(5), views: NumberLong(2), objects: NumberLong(56), avgObjSize: 28.303571428571427,
          dataSize: 1585.0, storageSize: 102400.0, indexes: NumberLong(5), indexSize: 102400.0, totalSize: 204800.0,
          scaleFactor: NumberLong(1), fsUsedSize: 115347722240.0, fsTotalSize: 1962747092992.0, ok: 1.0
        }
        """#

    /// `dbStats` of a database that doesn't exist.
    static let missingDBStats = #"""
        {
          db: "nothere", collections: NumberLong(0), views: NumberLong(0), objects: NumberLong(0), avgObjSize: 0.0, dataSize: 0.0,
          storageSize: 0.0, indexes: NumberLong(0), indexSize: 0.0, totalSize: 0.0, scaleFactor: NumberLong(1), fsUsedSize: 0.0,
          fsTotalSize: 0.0, ok: 1.0
        }
        """#
}

/// Passes commands on to a server and keeps each one, for tests that check what was sent.
struct CommandTap: MongoCommandHandler {
    let inner: any MongoCommandHandler
    let log = LockedValue<[BSONDocument]>([])

    func handle(_ command: BSONDocument) async -> BSONDocument {
        log.withLock { $0.append(command) }
        return await inner.handle(command)
    }

    /// The commands received with this name.
    func received(_ name: String) -> [BSONDocument] {
        log.value.filter { $0.keys.first == name }
    }

    func reset() {
        log.set([])
    }
}
