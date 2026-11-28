/// The built-in roles the sample server has, with the privileges MongoDB 8.0 gives them: every privilege of the
/// database roles (`read`, `readWrite`, `dbAdmin`, `dbOwner`, `userAdmin`, `enableSharding`), and for the roles of
/// `admin` the privileges on whole databases, on `system.js` and `system.profile`, on the cluster and on any resource.
/// The special privileges some of those have on other system collections (`admin.system.users` and the like) and on
/// time series buckets are left out. Actions are in the server's order.
enum BuiltinRolePrivileges {
    /// What a privilege is on.
    enum Resource {
        /// Every collection of a database: nil is the role's own database, "" every database.
        case database(String?)
        /// One collection, in the role's own database (nil), every database ("") or a named one.
        case collection(String, in: String?)
        case cluster
        case anyResource
    }

    /// The built-in roles of a database, by name: those of every database, and in `admin` the ones across all of
    /// them, the internal `__queryableBackup` and `__system` included. `$external` has none.
    static func names(in database: String) -> [String] {
        guard database != "$external" else { return [] }
        let everyDatabase = ["dbAdmin", "dbOwner", "enableSharding", "read", "readWrite", "userAdmin"]
        guard database == "admin" else { return everyDatabase }
        return table.keys.sorted { BSONValue.compareUTF8($0, $1) == .orderedAscending }
    }

    /// A built-in role's privileges in `database`, as `rolesInfo` lists them.
    static func privileges(of role: String, in database: String) -> [BSONDocument] {
        (table[role] ?? []).map { resource, actions in
            let document: BSONDocument = switch resource {
            case .database(let name): ["db": .string(name ?? database), "collection": .string("")]
            case .collection(let collection, let name): ["db": .string(name ?? database), "collection": .string(collection)]
            case .cluster: ["cluster": .bool(true)]
            case .anyResource: ["anyResource": .bool(true)]
            }
            let names = actions.split(separator: " ").map { BSONValue.string(String($0)) }
            return ["resource": .document(document), "actions": .array(names)]
        }
    }

    private static let table: [String: [(Resource, String)]] = [
        "dbAdmin": [
            (.database(nil), "analyze bypassDocumentValidation collMod collStats compact configureQueryAnalyzer convertToCapped createCollection createIndex createSearchIndexes dbStats dropCollection dropDatabase dropIndex dropSearchIndex enableProfiler listCollections listIndexes listSearchIndexes updateSearchIndex planCacheIndexFilter planCacheRead planCacheWrite reIndex renameCollectionSameDB storageDetails validate"),
            (.collection("system.profile", in: nil), "changeStream collStats convertToCapped createCollection dbHash dbStats dropCollection find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
        ],
        "dbOwner": [
            (.database(nil), "analyze bypassDocumentValidation changeCustomData changePassword changeStream cleanupStructuredEncryptionData collMod collStats compact compactStructuredEncryptionData configureQueryAnalyzer convertToCapped createCollection createIndex createRole createSearchIndexes createUser dbHash dbStats dropCollection dropDatabase dropIndex dropRole dropSearchIndex dropUser enableProfiler find grantRole insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheIndexFilter planCacheRead planCacheWrite reIndex remove renameCollectionSameDB revokeRole setAuthenticationRestriction storageDetails update validate viewRole viewUser"),
            (.collection("system.js", in: nil), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
            (.collection("system.profile", in: nil), "changeStream collStats convertToCapped createCollection dbHash dbStats dropCollection find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
        ],
        "enableSharding": [
            (.database(""), "analyzeShardKey enableSharding moveCollection refineCollectionShardKey reshardCollection unshardCollection"),
            (.cluster, "enableSharding"),
        ],
        "read": [
            (.database(nil), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.js", in: nil), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
        ],
        "readWrite": [
            (.database(nil), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
            (.collection("system.js", in: nil), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
        ],
        "userAdmin": [
            (.database(nil), "changeCustomData changePassword createRole createUser dropRole dropUser grantRole revokeRole setAuthenticationRestriction viewRole viewUser"),
        ],
        "__queryableBackup": [
            (.anyResource, "collStats listCollections listIndexes listSearchIndexes"),
            (.database(""), "find"),
            (.cluster, "getParameter listDatabases useUUID"),
            (.database("config"), "find"),
            (.database("local"), "find"),
            (.collection("system.js", in: ""), "find"),
            (.collection("system.profile", in: ""), "find"),
        ],
        "__system": [
            (.anyResource, "anyAction"),
        ],
        "backup": [
            (.anyResource, "collStats listCollections listIndexes listSearchIndexes"),
            (.database(""), "find"),
            (.cluster, "appendOplogNote getParameter listDatabases readBackupFile serverStatus setUserWriteBlockMode useUUID"),
            (.database("config"), "find"),
            (.database("local"), "find"),
            (.collection("system.js", in: ""), "find"),
            (.collection("system.profile", in: ""), "find"),
        ],
        "clusterAdmin": [
            (.database("config"), "analyzeShardKey changeStream clearJumboFlag collStats configureQueryAnalyzer dbHash dbStats enableSharding find getDatabaseVersion getShardVersion indexStats insert killCursors listCollections listIndexes listSearchIndexes moveChunk moveCollection planCacheRead refineCollectionShardKey remove reshardCollection splitChunk splitVector unshardCollection update"),
            (.collection("system.js", in: "config"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("local"), "analyzeShardKey changeStream clearJumboFlag collStats configureQueryAnalyzer dbHash dbStats enableSharding find getDatabaseVersion getShardVersion indexStats insert killCursors listCollections listIndexes listSearchIndexes moveChunk moveCollection planCacheRead refineCollectionShardKey remove reshardCollection splitChunk splitVector unshardCollection update"),
            (.collection("system.js", in: "local"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.cluster, "addShard listClusterCatalog allCollectionStats appendOplogNote applicationMessage auditConfigure checkMetadataConsistency cleanupOrphaned compact connPoolStats connPoolSync dropConnections enableSharding flushRouterConfig fsync getClusterParameter getDefaultRWConcern getCmdLineOpts getLog getParameter getShardMap hostInfo inprog invalidateUserCache killAnyCursor killAnySession killop listDatabases listSampledQueries listSessions listShards logRotate netstat oidcListKeys oidcRefreshKeys oidReset operationMetrics querySettings queryStatsRead queryStatsReadTransformed removeShard replSetConfigure replSetGetConfig replSetGetStatus replSetResizeOplog replSetStateChange resync rotateCertificates runTenantMigration serverStatus setClusterParameter setDefaultRWConcern setFeatureCompatibilityVersion setParameter shardedDataDistribution shardingState shutdown top touch trafficRecord transitionFromDedicatedConfigServer transitionToDedicatedConfigServer unlock useUUID setChangeStreamState getChangeStreamState"),
            (.database(""), "analyzeShardKey clearJumboFlag collStats configureQueryAnalyzer dbStats dropDatabase enableSharding getDatabaseVersion getShardVersion indexStats killCursors moveChunk moveCollection refineCollectionShardKey reshardCollection splitChunk splitVector unshardCollection"),
            (.collection("system.profile", in: ""), "find"),
            (.anyResource, "dbCheck exportCollection importCollection"),
        ],
        "clusterManager": [
            (.database(""), "analyzeShardKey clearJumboFlag configureQueryAnalyzer enableSharding moveChunk moveCollection refineCollectionShardKey reshardCollection splitChunk splitVector unshardCollection"),
            (.cluster, "addShard appendOplogNote applicationMessage checkMetadataConsistency cleanupOrphaned enableSharding flushRouterConfig getClusterParameter getDefaultRWConcern listSessions listShards querySettings removeShard replSetConfigure replSetGetConfig replSetGetStatus replSetStateChange resync runTenantMigration setClusterParameter setDefaultRWConcern setFeatureCompatibilityVersion transitionFromDedicatedConfigServer transitionToDedicatedConfigServer setChangeStreamState getChangeStreamState"),
            (.database("config"), "analyzeShardKey changeStream clearJumboFlag collStats configureQueryAnalyzer dbHash dbStats enableSharding find insert killCursors listCollections listIndexes listSearchIndexes moveChunk moveCollection planCacheRead refineCollectionShardKey remove reshardCollection splitChunk splitVector unshardCollection update"),
            (.collection("system.js", in: "config"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("local"), "analyzeShardKey clearJumboFlag configureQueryAnalyzer enableSharding insert moveChunk moveCollection refineCollectionShardKey remove reshardCollection splitChunk splitVector unshardCollection update"),
            (.anyResource, "dbCheck"),
        ],
        "clusterMonitor": [
            (.database("config"), "changeStream collStats dbHash dbStats find getDatabaseVersion getShardVersion indexStats killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.js", in: "config"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("local"), "changeStream collStats dbHash dbStats find getDatabaseVersion getShardVersion indexStats killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.js", in: "local"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.cluster, "listClusterCatalog allCollectionStats connPoolStats getDefaultRWConcern getCmdLineOpts getLog getParameter getShardMap hostInfo inprog listDatabases listSampledQueries listSessions listShards netstat operationMetrics queryStatsRead queryStatsReadTransformed replSetGetConfig replSetGetStatus serverStatus shardedDataDistribution shardingState top useUUID"),
            (.database(""), "collStats dbStats getDatabaseVersion getShardVersion indexStats"),
            (.collection("system.profile", in: ""), "find"),
        ],
        "dbAdminAnyDatabase": [
            (.cluster, "listDatabases applyOps"),
            (.database(""), "analyze bypassDocumentValidation collMod collStats compact configureQueryAnalyzer convertToCapped createCollection createIndex createSearchIndexes dbStats dropCollection dropDatabase dropIndex dropSearchIndex enableProfiler listCollections listIndexes listSearchIndexes updateSearchIndex planCacheIndexFilter planCacheRead planCacheWrite reIndex renameCollectionSameDB storageDetails validate"),
            (.collection("system.profile", in: ""), "changeStream collStats convertToCapped createCollection dbHash dbStats dropCollection find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
        ],
        "directShardOperations": [
            (.cluster, "issueDirectShardOperations"),
        ],
        "hostManager": [
            (.cluster, "applicationMessage auditConfigure compact connPoolSync dropConnections flushRouterConfig fsync invalidateUserCache killAnyCursor killAnySession killop logRotate oidcListKeys oidcRefreshKeys oidReset replSetResizeOplog resync rotateCertificates setParameter shutdown touch trafficRecord unlock"),
            (.database(""), "killCursors"),
        ],
        "readAnyDatabase": [
            (.database(""), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.cluster, "listDatabases"),
            (.collection("system.js", in: ""), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
        ],
        "readWriteAnyDatabase": [
            (.database(""), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
            (.cluster, "listDatabases"),
            (.collection("system.js", in: ""), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
        ],
        "restore": [
            (.cluster, "bypassWriteBlockingMode forceUUID getParameter setUserWriteBlockMode useUUID applyOps"),
            (.database("local"), "bypassDocumentValidation collMod convertToCapped createCollection createIndex createSearchIndexes dropCollection insert updateSearchIndex"),
            (.database("config"), "bypassDocumentValidation collMod convertToCapped createCollection createIndex createSearchIndexes dropCollection insert updateSearchIndex"),
            (.anyResource, "listCollections"),
            (.database(""), "bypassDocumentValidation changeCustomData changePassword collMod convertToCapped createCollection createIndex createRole createSearchIndexes createUser dropCollection dropRole dropUser grantRole insert updateSearchIndex revokeRole setAuthenticationRestriction viewRole viewUser"),
            (.collection("system.js", in: ""), "bypassDocumentValidation collMod convertToCapped createCollection createIndex createSearchIndexes dropCollection insert updateSearchIndex"),
        ],
        "root": [
            (.database("config"), "analyzeShardKey bypassDocumentValidation changeCustomData changePassword changeStream clearJumboFlag collMod collStats configureQueryAnalyzer convertToCapped createCollection createIndex createRole createSearchIndexes createUser dbHash dbStats dropCollection dropRole dropUser enableSharding find getDatabaseVersion getShardVersion grantRole indexStats insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex moveChunk moveCollection planCacheRead refineCollectionShardKey remove reshardCollection revokeRole setAuthenticationRestriction splitChunk splitVector unshardCollection update viewRole viewUser"),
            (.collection("system.js", in: "config"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("local"), "analyzeShardKey bypassDocumentValidation changeCustomData changePassword changeStream clearJumboFlag collMod collStats configureQueryAnalyzer convertToCapped createCollection createIndex createRole createSearchIndexes createUser dbHash dbStats dropCollection dropRole dropUser enableSharding find getDatabaseVersion getShardVersion grantRole indexStats insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex moveChunk moveCollection planCacheRead refineCollectionShardKey remove reshardCollection revokeRole setAuthenticationRestriction splitChunk splitVector unshardCollection update viewRole viewUser"),
            (.collection("system.js", in: "local"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.cluster, "addShard listClusterCatalog allCollectionStats appendOplogNote applicationMessage auditConfigure authSchemaUpgrade bypassDefaultMaxTimeMS bypassWriteBlockingMode checkMetadataConsistency cleanupOrphaned compact connPoolStats connPoolSync dropConnections enableSharding flushRouterConfig forceUUID fsync getClusterParameter getDefaultRWConcern getCmdLineOpts getLog getParameter getShardMap hostInfo inprog invalidateUserCache issueDirectShardOperations killAnyCursor killAnySession killop listDatabases listSampledQueries listSessions listShards logRotate netstat oidcListKeys oidcRefreshKeys oidReset operationMetrics querySettings queryStatsRead queryStatsReadTransformed readBackupFile removeShard replSetConfigure replSetGetConfig replSetGetStatus replSetResizeOplog replSetStateChange resync rotateCertificates runTenantMigration serverStatus setClusterParameter setDefaultRWConcern setFeatureCompatibilityVersion setParameter setUserWriteBlockMode shardedDataDistribution shardingState shutdown top touch trafficRecord transitionFromDedicatedConfigServer transitionToDedicatedConfigServer unlock useTenant useUUID viewUser applyOps setChangeStreamState getChangeStreamState"),
            (.database(""), "analyze analyzeShardKey bypassDocumentValidation changeCustomData changePassword changeStream clearJumboFlag cleanupStructuredEncryptionData collMod collStats compact compactStructuredEncryptionData configureQueryAnalyzer convertToCapped createCollection createIndex createRole createSearchIndexes createUser dbHash dbStats dropCollection dropDatabase dropIndex dropRole dropSearchIndex dropUser enableProfiler enableSharding find getDatabaseVersion getShardVersion grantRole indexStats insert killCursors listCachedAndActiveUsers listCollections listIndexes listSearchIndexes updateSearchIndex moveChunk moveCollection planCacheIndexFilter planCacheRead planCacheWrite refineCollectionShardKey reIndex remove renameCollectionSameDB reshardCollection revokeRole setAuthenticationRestriction splitChunk splitVector storageDetails unshardCollection update validate viewRole viewUser"),
            (.collection("system.profile", in: ""), "changeStream collStats convertToCapped createCollection dbHash dbStats dropCollection find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.anyResource, "collStats dbCheck exportCollection importCollection listCollections listIndexes listSearchIndexes validate"),
            (.collection("system.js", in: ""), "bypassDocumentValidation changeStream cleanupStructuredEncryptionData collMod collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
        ],
        "searchCoordinator": [
            (.database("config"), "changeStream collStats dbHash dbStats find getDatabaseVersion getShardVersion indexStats killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.js", in: "config"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("local"), "changeStream collStats dbHash dbStats find getDatabaseVersion getShardVersion indexStats killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.js", in: "local"), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.cluster, "listClusterCatalog allCollectionStats bypassDefaultMaxTimeMS connPoolStats getDefaultRWConcern getCmdLineOpts getLog getParameter getShardMap hostInfo inprog issueDirectShardOperations listDatabases listSampledQueries listSessions listShards netstat operationMetrics queryStatsRead queryStatsReadTransformed replSetGetConfig replSetGetStatus serverStatus shardedDataDistribution shardingState top useUUID"),
            (.database(""), "changeStream collStats dbHash dbStats find getDatabaseVersion getShardVersion indexStats killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.collection("system.profile", in: ""), "find"),
            (.collection("system.js", in: ""), "changeStream collStats dbHash dbStats find killCursors listCollections listIndexes listSearchIndexes planCacheRead"),
            (.database("__mdb_internal_search"), "changeStream cleanupStructuredEncryptionData collStats compactStructuredEncryptionData convertToCapped createCollection createIndex createSearchIndexes dbHash dbStats dropCollection dropIndex dropSearchIndex find insert killCursors listCollections listIndexes listSearchIndexes updateSearchIndex planCacheRead remove renameCollectionSameDB update"),
        ],
        "userAdminAnyDatabase": [
            (.database(""), "changeCustomData changePassword createRole createUser dropRole dropUser grantRole listCachedAndActiveUsers revokeRole setAuthenticationRestriction viewRole viewUser"),
            (.database("local"), "changeCustomData changePassword createRole createUser dropRole dropUser grantRole revokeRole setAuthenticationRestriction viewRole viewUser"),
            (.database("config"), "changeCustomData changePassword createRole createUser dropRole dropUser grantRole revokeRole setAuthenticationRestriction viewRole viewUser"),
            (.cluster, "authSchemaUpgrade invalidateUserCache listDatabases viewUser"),
        ],
    ]
}
