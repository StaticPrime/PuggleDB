/// The commands a read-only connection refuses in `runCommand`, before anything is sent. Every
/// write the session's own methods make is refused before this list is needed; this catches
/// writes typed by hand.
enum ReadOnlyCommands {
    /// Commands that change data, schema, users, roles, indexes or the deployment.
    static let writeCommands: Set<String> = [
        // Documents
        "insert", "update", "delete", "findAndModify", "findandmodify", "bulkWrite", "applyOps",
        "commitTransaction", "abortTransaction",
        // Collections, views and databases
        "create", "drop", "dropDatabase", "renameCollection", "collMod", "convertToCapped", "cloneCollectionAsCapped",
        "compact", "compactStructuredEncryptionData", "cleanupStructuredEncryptionData", "reIndex", "emptycapped",
        // Indexes
        "createIndexes", "dropIndexes", "deleteIndexes", "setIndexCommitQuorum",
        "createSearchIndexes", "dropSearchIndex", "updateSearchIndex",
        // Users and roles
        "createUser", "updateUser", "dropUser", "dropAllUsersFromDatabase", "grantRolesToUser", "revokeRolesFromUser",
        "createRole", "updateRole", "dropRole", "dropAllRolesFromDatabase", "grantPrivilegesToRole",
        "revokePrivilegesFromRole", "grantRolesToRole", "revokeRolesFromRole", "invalidateUserCache",
        // Sharding
        "enableSharding", "shardCollection", "reshardCollection", "refineCollectionShardKey", "unshardCollection",
        "moveCollection", "movePrimary", "moveChunk", "moveRange", "split", "splitChunk", "mergeChunks", "clearJumboFlag",
        "addShard", "removeShard", "addShardToZone", "removeShardFromZone", "updateZoneKeyRange", "cleanupOrphaned",
        "configureCollectionBalancing", "balancerStart", "balancerStop",
        // The deployment
        "shutdown", "fsync", "fsyncUnlock", "setFeatureCompatibilityVersion", "setParameter", "setClusterParameter",
        "setDefaultRWConcern", "replSetInitiate", "replSetReconfig", "replSetStepDown", "replSetFreeze",
        "replSetMaintenance", "replSetSyncFrom", "logRotate", "rotateCertificates", "dropConnections",
        "killOp", "killSessions", "killAllSessions", "killAllSessionsByPattern",
        "planCacheClear", "planCacheClearFilters", "planCacheSetFilter",
    ]

    /// Whether `command` writes: a listed command, an aggregation whose pipeline ends in `$out` or
    /// `$merge`, a map-reduce that doesn't return its results inline, or `profile` with a level
    /// (`profile: -1` only reads it). The command's name is its first key.
    static func writes(_ command: BSONDocument) -> Bool {
        guard let name = command.keys.first else { return false }
        if writeCommands.contains(name) { return true }
        switch name {
        case "aggregate":
            let stages = command["pipeline"]?.arrayValue?.compactMap(\.documentValue) ?? []
            return CommandBuilder.pipelineWrites(stages)
        case "mapReduce", "mapreduce":
            guard let out = command["out"] else { return true }
            return out.documentValue?["inline"] == nil
        case "profile":
            return command["profile"]?.exactInteger != -1
        default:
            return false
        }
    }
}
