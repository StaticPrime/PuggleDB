/// MongoDB 8.0's built-in roles in the groups and order its documentation uses, each summarized in a sentence. Six
/// roles exist in every database (`enableSharding` among them); the rest only in `admin`. `searchCoordinator`, which 8.0 servers have for their
/// search processes, is listed with the cluster roles; the internal `__system` and `__queryableBackup` aren't listed.
extension BuiltinRoles {
    static let catalog: [Role] = [
        Role(name: "read", summary: "Read every collection of the database except its system ones (system.js aside).",
             group: "Database User Roles", isAdminOnly: false),
        Role(name: "readWrite", summary: "What read allows, plus inserting, changing and deleting documents and creating and dropping collections and indexes.",
             group: "Database User Roles", isAdminOnly: false),

        Role(name: "dbAdmin", summary: "Look after the database’s collections, indexes, validation rules, statistics and profiling, without reading their documents or managing users.",
             group: "Database Administration Roles", isAdminOnly: false),
        Role(name: "dbOwner", summary: "Do anything to the database: readWrite, dbAdmin and userAdmin together.",
             group: "Database Administration Roles", isAdminOnly: false),
        Role(name: "userAdmin", summary: "Create and change the database’s users and roles, which lets the holder give anyone, themselves included, any privilege on it.",
             group: "Database Administration Roles", isAdminOnly: false),

        Role(name: "clusterAdmin", summary: "Run the deployment: what clusterManager, clusterMonitor and hostManager allow, plus dropping databases.",
             group: "Cluster Administration Roles", isAdminOnly: true),
        Role(name: "clusterManager", summary: "Manage and monitor replica sets and sharding, the config and local databases included.",
             group: "Cluster Administration Roles", isAdminOnly: true),
        Role(name: "clusterMonitor", summary: "Watch the deployment without changing it: status, statistics, logs, and replica set and sharding state.",
             group: "Cluster Administration Roles", isAdminOnly: true),
        Role(name: "directShardOperations", summary: "Run maintenance commands on a shard directly, which can break a sharded cluster when misused.",
             group: "Cluster Administration Roles", isAdminOnly: true),
        Role(name: "enableSharding", summary: "Shard databases and collections, and change or analyze their shard keys.",
             group: "Cluster Administration Roles", isAdminOnly: false),
        Role(name: "hostManager", summary: "Look after the servers themselves: logs, parameters, connections, fsync, stopping operations and shutting down.",
             group: "Cluster Administration Roles", isAdminOnly: true),
        Role(name: "searchCoordinator", summary: "Lets the deployment’s search processes read every database and keep their own data; meant for them, not for people.",
             group: "Cluster Administration Roles", isAdminOnly: true),

        Role(name: "backup", summary: "What backing up the deployment’s data needs: reading every collection, users and roles included.",
             group: "Backup and Restoration Roles", isAdminOnly: true),
        Role(name: "restore", summary: "What restoring a backup needs: writing every collection and recreating users and roles.",
             group: "Backup and Restoration Roles", isAdminOnly: true),

        Role(name: "readAnyDatabase", summary: "What read allows, in every database but local and config, and listing all databases.",
             group: "All-Database Roles", isAdminOnly: true),
        Role(name: "readWriteAnyDatabase", summary: "What readWrite allows, in every database but local and config, and listing all databases.",
             group: "All-Database Roles", isAdminOnly: true),
        Role(name: "userAdminAnyDatabase", summary: "What userAdmin allows, in every database but local and config; in effect, a superuser.",
             group: "All-Database Roles", isAdminOnly: true),
        Role(name: "dbAdminAnyDatabase", summary: "What dbAdmin allows, in every database but local and config, and listing all databases.",
             group: "All-Database Roles", isAdminOnly: true),

        Role(name: "root", summary: "Everything: readWriteAnyDatabase, dbAdminAnyDatabase, userAdminAnyDatabase, clusterAdmin, backup and restore together.",
             group: "Superuser Roles", isAdminOnly: true),
    ]
}
