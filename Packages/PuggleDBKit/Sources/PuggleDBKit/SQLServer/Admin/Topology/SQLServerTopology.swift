import Foundation

// MARK: Resource Governor

/// A Resource Governor resource pool: its limits, and what it uses now.
public struct SQLServerResourcePool: Hashable, Sendable, Identifiable {
    public var poolID: Int
    public var name: String
    /// Processor share, in percent: guaranteed, allowed when others want it, and the hard cap.
    public var minimumCPUPercent: Int
    public var maximumCPUPercent: Int
    public var capCPUPercent: Int
    public var minimumMemoryPercent: Int
    public var maximumMemoryPercent: Int
    /// I/O operations per second per disk volume, guaranteed and allowed; 0 means none set.
    public var minimumIOPSPerVolume: Int
    public var maximumIOPSPerVolume: Int
    public var totalCPUMilliseconds: Int64?
    public var usedMemoryKB: Int64?
    public var activeMemoryGrants: Int?

    public var id: Int { poolID }

    public init(poolID: Int, name: String, minimumCPUPercent: Int = 0, maximumCPUPercent: Int = 100, capCPUPercent: Int = 100, minimumMemoryPercent: Int = 0,
                maximumMemoryPercent: Int = 100, minimumIOPSPerVolume: Int = 0, maximumIOPSPerVolume: Int = 0, totalCPUMilliseconds: Int64? = nil,
                usedMemoryKB: Int64? = nil, activeMemoryGrants: Int? = nil) {
        self.poolID = poolID
        self.name = name
        self.minimumCPUPercent = minimumCPUPercent
        self.maximumCPUPercent = maximumCPUPercent
        self.capCPUPercent = capCPUPercent
        self.minimumMemoryPercent = minimumMemoryPercent
        self.maximumMemoryPercent = maximumMemoryPercent
        self.minimumIOPSPerVolume = minimumIOPSPerVolume
        self.maximumIOPSPerVolume = maximumIOPSPerVolume
        self.totalCPUMilliseconds = totalCPUMilliseconds
        self.usedMemoryKB = usedMemoryKB
        self.activeMemoryGrants = activeMemoryGrants
    }
}

/// A Resource Governor workload group: the sessions its classifier sends there, their limits, and what they do now.
public struct SQLServerWorkloadGroup: Hashable, Sendable, Identifiable {
    public var groupID: Int
    public var name: String
    public var poolID: Int
    public var pool: String?
    /// “Low”, “Medium” or “High”.
    public var importance: String
    public var requestMaxMemoryGrantPercent: Double
    public var requestMaxCPUTimeSeconds: Int
    public var requestMemoryGrantTimeoutSeconds: Int
    /// 0 for the server’s setting.
    public var maxDegreeOfParallelism: Int
    /// 0 for no limit.
    public var maxRequests: Int
    public var totalRequests: Int64?
    public var activeRequests: Int?
    public var queuedRequests: Int?
    public var totalCPUMilliseconds: Int64?
    public var blockedTasks: Int?

    public var id: Int { groupID }

    public init(groupID: Int, name: String, poolID: Int = 2, pool: String? = nil, importance: String = "Medium", requestMaxMemoryGrantPercent: Double = 25,
                requestMaxCPUTimeSeconds: Int = 0, requestMemoryGrantTimeoutSeconds: Int = 0, maxDegreeOfParallelism: Int = 0, maxRequests: Int = 0,
                totalRequests: Int64? = nil, activeRequests: Int? = nil, queuedRequests: Int? = nil, totalCPUMilliseconds: Int64? = nil, blockedTasks: Int? = nil) {
        self.groupID = groupID
        self.name = name
        self.poolID = poolID
        self.pool = pool
        self.importance = importance
        self.requestMaxMemoryGrantPercent = requestMaxMemoryGrantPercent
        self.requestMaxCPUTimeSeconds = requestMaxCPUTimeSeconds
        self.requestMemoryGrantTimeoutSeconds = requestMemoryGrantTimeoutSeconds
        self.maxDegreeOfParallelism = maxDegreeOfParallelism
        self.maxRequests = maxRequests
        self.totalRequests = totalRequests
        self.activeRequests = activeRequests
        self.queuedRequests = queuedRequests
        self.totalCPUMilliseconds = totalCPUMilliseconds
        self.blockedTasks = blockedTasks
    }
}

/// Resource Governor as it stands: on or off, its classifier, pools and groups.
public struct SQLServerResourceGovernorState: Hashable, Sendable {
    public var isEnabled: Bool
    /// The classifier function, `dbo.fn_classify`, and its body; nil without one.
    public var classifier: String?
    public var classifierDefinition: String?
    public var maxOutstandingIOPerVolume: Int
    public var pools: [SQLServerResourcePool]
    public var groups: [SQLServerWorkloadGroup]
    /// The edition can use Resource Governor (Enterprise and Developer, Standard from SQL Server 2025, Managed
    /// Instance); other editions still show the built-in pools.
    public var isEditionSupported: Bool

    public init(isEnabled: Bool = false, classifier: String? = nil, classifierDefinition: String? = nil, maxOutstandingIOPerVolume: Int = 0,
                pools: [SQLServerResourcePool] = [], groups: [SQLServerWorkloadGroup] = [], isEditionSupported: Bool = true) {
        self.isEnabled = isEnabled
        self.classifier = classifier
        self.classifierDefinition = classifierDefinition
        self.maxOutstandingIOPerVolume = maxOutstandingIOPerVolume
        self.pools = pools
        self.groups = groups
        self.isEditionSupported = isEditionSupported
    }
}

// MARK: Always On

/// An availability group’s listener.
public struct SQLServerAvailabilityListener: Hashable, Sendable, Identifiable {
    public var name: String
    public var port: Int?
    public var addresses: String?

    public var id: String { name }

    public init(name: String, port: Int? = nil, addresses: String? = nil) {
        self.name = name
        self.port = port
        self.addresses = addresses
    }
}

/// A replica of an availability group, with how it’s doing.
public struct SQLServerAvailabilityReplica: Hashable, Sendable, Identifiable {
    public var replicaID: String
    public var server: String
    public var endpointURL: String?
    /// “SYNCHRONOUS_COMMIT”, “ASYNCHRONOUS_COMMIT”, “CONFIGURATION_ONLY”.
    public var availabilityMode: String
    /// “AUTOMATIC”, “MANUAL”, “EXTERNAL”.
    public var failoverMode: String
    /// Connections it takes as primary and as secondary: “ALL”, “READ_WRITE”, “NO”, “READ_ONLY”.
    public var primaryConnections: String?
    public var secondaryConnections: String?
    /// “PRIMARY”, “SECONDARY”, “RESOLVING”; nil when this server can’t see it.
    public var role: String?
    public var operationalState: String?
    public var connectedState: String?
    /// “HEALTHY”, “PARTIALLY_HEALTHY”, “NOT_HEALTHY”.
    public var synchronizationHealth: String?
    public var lastConnectErrorNumber: Int?
    public var lastConnectErrorDescription: String?
    public var lastConnectErrorTime: Date?
    /// The replica on the server PuggleDB is connected to.
    public var isLocal: Bool

    public var id: String { replicaID }

    public init(replicaID: String, server: String, endpointURL: String? = nil, availabilityMode: String = "SYNCHRONOUS_COMMIT", failoverMode: String = "AUTOMATIC",
                primaryConnections: String? = nil, secondaryConnections: String? = nil, role: String? = nil, operationalState: String? = nil,
                connectedState: String? = nil, synchronizationHealth: String? = nil, lastConnectErrorNumber: Int? = nil,
                lastConnectErrorDescription: String? = nil, lastConnectErrorTime: Date? = nil, isLocal: Bool = false) {
        self.replicaID = replicaID
        self.server = server
        self.endpointURL = endpointURL
        self.availabilityMode = availabilityMode
        self.failoverMode = failoverMode
        self.primaryConnections = primaryConnections
        self.secondaryConnections = secondaryConnections
        self.role = role
        self.operationalState = operationalState
        self.connectedState = connectedState
        self.synchronizationHealth = synchronizationHealth
        self.lastConnectErrorNumber = lastConnectErrorNumber
        self.lastConnectErrorDescription = lastConnectErrorDescription
        self.lastConnectErrorTime = lastConnectErrorTime
        self.isLocal = isLocal
    }
}

/// A database on one replica of an availability group, with its synchronization and queues.
public struct SQLServerAvailabilityDatabase: Hashable, Sendable, Identifiable {
    public var database: String
    public var replica: String
    public var isPrimaryReplica: Bool
    /// “SYNCHRONIZED”, “SYNCHRONIZING”, “NOT SYNCHRONIZING”…
    public var synchronizationState: String?
    public var synchronizationHealth: String?
    public var isSuspended: Bool
    public var suspendReason: String?
    /// Log not yet sent to this replica, and how fast it’s sent, in KB and KB per second.
    public var logSendQueueKB: Int64?
    public var logSendRateKBPerSecond: Int64?
    /// Log received but not yet redone here, and how fast it’s redone.
    public var redoQueueKB: Int64?
    public var redoRateKBPerSecond: Int64?
    public var lastCommitTime: Date?
    public var lastHardenedTime: Date?
    public var lastRedoneTime: Date?
    /// How far behind the primary this secondary is, in seconds.
    public var secondaryLagSeconds: Int64?
    public var isFailoverReady: Bool?
    /// About how long redoing its queue would take (redo queue ÷ redo rate), in seconds.
    public var estimatedRecoverySeconds: Double?
    /// About how much would be lost if the primary failed now (the primary’s last commit less this one’s), in seconds.
    public var estimatedDataLossSeconds: Double?

    public var id: String { replica + "/" + database }

    public init(database: String, replica: String, isPrimaryReplica: Bool = false, synchronizationState: String? = nil, synchronizationHealth: String? = nil,
                isSuspended: Bool = false, suspendReason: String? = nil, logSendQueueKB: Int64? = nil, logSendRateKBPerSecond: Int64? = nil,
                redoQueueKB: Int64? = nil, redoRateKBPerSecond: Int64? = nil, lastCommitTime: Date? = nil, lastHardenedTime: Date? = nil,
                lastRedoneTime: Date? = nil, secondaryLagSeconds: Int64? = nil, isFailoverReady: Bool? = nil, estimatedRecoverySeconds: Double? = nil,
                estimatedDataLossSeconds: Double? = nil) {
        self.database = database
        self.replica = replica
        self.isPrimaryReplica = isPrimaryReplica
        self.synchronizationState = synchronizationState
        self.synchronizationHealth = synchronizationHealth
        self.isSuspended = isSuspended
        self.suspendReason = suspendReason
        self.logSendQueueKB = logSendQueueKB
        self.logSendRateKBPerSecond = logSendRateKBPerSecond
        self.redoQueueKB = redoQueueKB
        self.redoRateKBPerSecond = redoRateKBPerSecond
        self.lastCommitTime = lastCommitTime
        self.lastHardenedTime = lastHardenedTime
        self.lastRedoneTime = lastRedoneTime
        self.secondaryLagSeconds = secondaryLagSeconds
        self.isFailoverReady = isFailoverReady
        self.estimatedRecoverySeconds = estimatedRecoverySeconds
        self.estimatedDataLossSeconds = estimatedDataLossSeconds
    }
}

/// An availability group with its listeners, replicas and databases.
public struct SQLServerAvailabilityGroup: Hashable, Sendable, Identifiable {
    public var groupID: String
    public var name: String
    /// “WSFC”, “EXTERNAL” or “NONE” (Linux without a cluster manager).
    public var clusterType: String?
    public var primaryReplica: String?
    public var synchronizationHealth: String?
    public var primaryRecoveryHealth: String?
    public var isDistributed: Bool
    public var listeners: [SQLServerAvailabilityListener]
    public var replicas: [SQLServerAvailabilityReplica]
    public var databases: [SQLServerAvailabilityDatabase]

    public var id: String { groupID }

    public init(groupID: String, name: String, clusterType: String? = nil, primaryReplica: String? = nil, synchronizationHealth: String? = nil,
                primaryRecoveryHealth: String? = nil, isDistributed: Bool = false, listeners: [SQLServerAvailabilityListener] = [],
                replicas: [SQLServerAvailabilityReplica] = [], databases: [SQLServerAvailabilityDatabase] = []) {
        self.groupID = groupID
        self.name = name
        self.clusterType = clusterType
        self.primaryReplica = primaryReplica
        self.synchronizationHealth = synchronizationHealth
        self.primaryRecoveryHealth = primaryRecoveryHealth
        self.isDistributed = isDistributed
        self.listeners = listeners
        self.replicas = replicas
        self.databases = databases
    }
}

/// Always On as this server sees it.
public struct SQLServerAlwaysOnState: Hashable, Sendable {
    /// Availability groups are turned on for this server.
    public var isHadrEnabled: Bool
    public var groups: [SQLServerAvailabilityGroup]

    public init(isHadrEnabled: Bool = false, groups: [SQLServerAvailabilityGroup] = []) {
        self.isHadrEnabled = isHadrEnabled
        self.groups = groups
    }
}

// MARK: Linked servers

/// How a local login reaches a linked server.
public struct SQLServerLinkedServerLogin: Hashable, Sendable, Identifiable {
    /// The local login; nil for everyone without a mapping of their own.
    public var localLogin: String?
    /// Signs in to the linked server as itself.
    public var usesSelfCredential: Bool
    /// The remote login it uses otherwise.
    public var remoteUser: String?

    public var id: String { localLogin ?? "" }

    public init(localLogin: String? = nil, usesSelfCredential: Bool = true, remoteUser: String? = nil) {
        self.localLogin = localLogin
        self.usesSelfCredential = usesSelfCredential
        self.remoteUser = remoteUser
    }
}

/// A linked server: another data source SQL Server queries through a provider.
public struct SQLServerLinkedServer: Hashable, Sendable, Identifiable {
    public var serverID: Int
    public var name: String
    public var product: String
    /// “MSOLEDBSQL”, “SQLNCLI11”…
    public var provider: String
    public var dataSource: String?
    public var location: String?
    public var providerString: String?
    public var catalog: String?
    /// Procedures may be called on it (RPC OUT), and its data queried (DATA ACCESS).
    public var allowsRPCOut: Bool
    public var allowsDataAccess: Bool
    public var connectTimeoutSeconds: Int
    public var queryTimeoutSeconds: Int
    public var modified: Date?
    public var logins: [SQLServerLinkedServerLogin]

    public var id: Int { serverID }

    public init(serverID: Int, name: String, product: String = "", provider: String = "", dataSource: String? = nil, location: String? = nil,
                providerString: String? = nil, catalog: String? = nil, allowsRPCOut: Bool = false, allowsDataAccess: Bool = true, connectTimeoutSeconds: Int = 0,
                queryTimeoutSeconds: Int = 0, modified: Date? = nil, logins: [SQLServerLinkedServerLogin] = []) {
        self.serverID = serverID
        self.name = name
        self.product = product
        self.provider = provider
        self.dataSource = dataSource
        self.location = location
        self.providerString = providerString
        self.catalog = catalog
        self.allowsRPCOut = allowsRPCOut
        self.allowsDataAccess = allowsDataAccess
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.queryTimeoutSeconds = queryTimeoutSeconds
        self.modified = modified
        self.logins = logins
    }
}

/// What Test Connection found for a linked server.
public struct SQLServerLinkedServerTest: Hashable, Sendable {
    public var succeeded: Bool
    /// What happened, in a sentence (the linked server’s error, when it failed).
    public var message: String

    public init(succeeded: Bool, message: String) {
        self.succeeded = succeeded
        self.message = message
    }
}

// MARK: Reading

/// The read-only topology views’ queries and how their rows read.
enum SQLServerTopologyReading {
    typealias Admin = SQLServerServerAdmin

    static let resourceGovernorQuery = """
        SELECT CONVERT(int, c.is_enabled) AS is_enabled, c.max_outstanding_io_per_volume,
               OBJECT_SCHEMA_NAME(c.classifier_function_id, 1) + N'.' + OBJECT_NAME(c.classifier_function_id, 1) AS classifier,
               (SELECT m.definition FROM master.sys.sql_modules AS m WHERE m.object_id = c.classifier_function_id) AS classifier_definition
        FROM sys.resource_governor_configuration AS c;
        SELECT p.pool_id, p.name, p.min_cpu_percent, p.max_cpu_percent, p.cap_cpu_percent, p.min_memory_percent, p.max_memory_percent,
               p.min_iops_per_volume, p.max_iops_per_volume, d.total_cpu_usage_ms, d.used_memory_kb, d.active_memgrant_count
        FROM sys.resource_governor_resource_pools AS p
        LEFT JOIN sys.dm_resource_governor_resource_pools AS d ON d.pool_id = p.pool_id
        ORDER BY p.pool_id;
        SELECT g.group_id, g.name, g.pool_id, p.name AS pool_name, g.importance, g.request_max_memory_grant_percent, g.request_max_cpu_time_sec,
               g.request_memory_grant_timeout_sec, g.max_dop, g.group_max_requests, d.total_request_count, d.active_request_count, d.queued_request_count,
               d.total_cpu_usage_ms, d.blocked_task_count
        FROM sys.resource_governor_workload_groups AS g
        LEFT JOIN sys.resource_governor_resource_pools AS p ON p.pool_id = g.pool_id
        LEFT JOIN sys.dm_resource_governor_workload_groups AS d ON d.group_id = g.group_id
        ORDER BY g.group_id;
        """

    static func supportsResourceGovernor(_ server: SQLServerServerInfo) -> Bool {
        server.engineEdition == .enterprise || server.isManagedInstance || (server.engineEdition == .standard && server.majorVersion >= 17)
    }

    static func resourceGovernor(from sets: [[Admin.Row]], server: SQLServerServerInfo) throws -> SQLServerResourceGovernorState {
        let configuration = sets.first?.first
        let pools = try (sets.count > 1 ? sets[1] : []).map { row in
            SQLServerResourcePool(
                poolID: row.int("pool_id") ?? 0, name: try row.required("name"), minimumCPUPercent: row.int("min_cpu_percent") ?? 0,
                maximumCPUPercent: row.int("max_cpu_percent") ?? 100, capCPUPercent: row.int("cap_cpu_percent") ?? 100,
                minimumMemoryPercent: row.int("min_memory_percent") ?? 0, maximumMemoryPercent: row.int("max_memory_percent") ?? 100,
                minimumIOPSPerVolume: row.int("min_iops_per_volume") ?? 0, maximumIOPSPerVolume: row.int("max_iops_per_volume") ?? 0,
                totalCPUMilliseconds: row.int64("total_cpu_usage_ms"), usedMemoryKB: row.int64("used_memory_kb"), activeMemoryGrants: row.int("active_memgrant_count"))
        }
        let groups = try (sets.count > 2 ? sets[2] : []).map { row in
            SQLServerWorkloadGroup(
                groupID: row.int("group_id") ?? 0, name: try row.required("name"), poolID: row.int("pool_id") ?? 0, pool: row.text("pool_name"),
                importance: row.trimmed("importance") ?? "Medium", requestMaxMemoryGrantPercent: row.double("request_max_memory_grant_percent") ?? 25,
                requestMaxCPUTimeSeconds: row.int("request_max_cpu_time_sec") ?? 0, requestMemoryGrantTimeoutSeconds: row.int("request_memory_grant_timeout_sec") ?? 0,
                maxDegreeOfParallelism: row.int("max_dop") ?? 0, maxRequests: row.int("group_max_requests") ?? 0, totalRequests: row.int64("total_request_count"),
                activeRequests: row.int("active_request_count"), queuedRequests: row.int("queued_request_count"),
                totalCPUMilliseconds: row.int64("total_cpu_usage_ms"), blockedTasks: row.int("blocked_task_count"))
        }
        return SQLServerResourceGovernorState(isEnabled: configuration?.flag("is_enabled") ?? false, classifier: configuration?.text("classifier"),
                                              classifierDefinition: configuration?.text("classifier_definition"),
                                              maxOutstandingIOPerVolume: configuration?.int("max_outstanding_io_per_volume") ?? 0, pools: pools, groups: groups,
                                              isEditionSupported: supportsResourceGovernor(server))
    }

    static let alwaysOnQuery = """
        SELECT CONVERT(nvarchar(36), ag.group_id) AS group_id, ag.name, ag.cluster_type_desc, CONVERT(int, ag.is_distributed) AS is_distributed,
               ags.primary_replica, ags.synchronization_health_desc, ags.primary_recovery_health_desc
        FROM sys.availability_groups AS ag
        LEFT JOIN sys.dm_hadr_availability_group_states AS ags ON ags.group_id = ag.group_id
        ORDER BY ag.name;
        SELECT CONVERT(nvarchar(36), l.group_id) AS group_id, l.dns_name, l.port, l.ip_configuration_string_from_cluster
        FROM sys.availability_group_listeners AS l;
        SELECT CONVERT(nvarchar(36), ar.group_id) AS group_id, CONVERT(nvarchar(36), ar.replica_id) AS replica_id, ar.replica_server_name, ar.endpoint_url,
               ar.availability_mode_desc, ar.failover_mode_desc, ar.primary_role_allow_connections_desc, ar.secondary_role_allow_connections_desc,
               ars.role_desc, ars.operational_state_desc, ars.connected_state_desc, ars.synchronization_health_desc, ars.last_connect_error_number,
               ars.last_connect_error_description, \(Admin.utcText(local: "ars.last_connect_error_timestamp")) AS last_connect_error_timestamp,
               CONVERT(int, ars.is_local) AS is_local
        FROM sys.availability_replicas AS ar
        LEFT JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = ar.replica_id
        ORDER BY ar.replica_server_name;
        SELECT CONVERT(nvarchar(36), drs.group_id) AS group_id, CONVERT(nvarchar(36), drs.group_database_id) AS group_database_id,
               ar.replica_server_name, DB_NAME(drs.database_id) AS database_name, dcs.database_name AS cluster_database_name,
               CONVERT(int, drs.is_primary_replica) AS is_primary_replica, drs.synchronization_state_desc, drs.synchronization_health_desc,
               CONVERT(int, drs.is_suspended) AS is_suspended, drs.suspend_reason_desc, drs.log_send_queue_size, drs.log_send_rate, drs.redo_queue_size,
               drs.redo_rate, \(Admin.utcText(local: "drs.last_commit_time")) AS last_commit_time,
               \(Admin.utcText(local: "drs.last_hardened_time")) AS last_hardened_time, \(Admin.utcText(local: "drs.last_redone_time")) AS last_redone_time,
               drs.secondary_lag_seconds, CONVERT(int, dcs.is_failover_ready) AS is_failover_ready
        FROM sys.dm_hadr_database_replica_states AS drs
        JOIN sys.availability_replicas AS ar ON ar.replica_id = drs.replica_id
        LEFT JOIN sys.dm_hadr_database_replica_cluster_states AS dcs ON dcs.replica_id = drs.replica_id AND dcs.group_database_id = drs.group_database_id
        ORDER BY database_name, ar.replica_server_name;
        """

    static func alwaysOn(from sets: [[Admin.Row]]) throws -> [SQLServerAvailabilityGroup] {
        guard sets.count >= 4 else { return [] }
        var listeners: [String: [SQLServerAvailabilityListener]] = [:]
        for row in sets[1] {
            guard let group = row.text("group_id"), let name = row.text("dns_name") else { continue }
            listeners[group, default: []].append(SQLServerAvailabilityListener(name: name, port: row.int("port"), addresses: row.text("ip_configuration_string_from_cluster")))
        }
        var replicas: [String: [SQLServerAvailabilityReplica]] = [:]
        for row in sets[2] {
            guard let group = row.text("group_id"), let id = row.text("replica_id") else { continue }
            replicas[group, default: []].append(SQLServerAvailabilityReplica(
                replicaID: id, server: row.string("replica_server_name"), endpointURL: row.text("endpoint_url"),
                availabilityMode: row.trimmed("availability_mode_desc") ?? "", failoverMode: row.trimmed("failover_mode_desc") ?? "",
                primaryConnections: row.trimmed("primary_role_allow_connections_desc"), secondaryConnections: row.trimmed("secondary_role_allow_connections_desc"),
                role: row.trimmed("role_desc"), operationalState: row.trimmed("operational_state_desc"), connectedState: row.trimmed("connected_state_desc"),
                synchronizationHealth: row.trimmed("synchronization_health_desc"), lastConnectErrorNumber: row.int("last_connect_error_number"),
                lastConnectErrorDescription: row.text("last_connect_error_description"), lastConnectErrorTime: row.date("last_connect_error_timestamp"),
                isLocal: row.flag("is_local")))
        }
        // The primary’s last commit per database, for each secondary’s data-loss estimate.
        var primaryCommit: [String: Date] = [:]
        for row in sets[3] where row.flag("is_primary_replica") {
            if let key = row.text("group_database_id"), let commit = row.date("last_commit_time") { primaryCommit[key] = commit }
        }
        var databases: [String: [SQLServerAvailabilityDatabase]] = [:]
        for row in sets[3] {
            guard let group = row.text("group_id") else { continue }
            let isPrimary = row.flag("is_primary_replica")
            let redoQueue = row.int64("redo_queue_size")
            let redoRate = row.int64("redo_rate")
            let commit = row.date("last_commit_time")
            var loss: Double?
            if !isPrimary, let commit, let key = row.text("group_database_id"), let primary = primaryCommit[key] {
                loss = max(primary.timeIntervalSince(commit), 0)
            }
            databases[group, default: []].append(SQLServerAvailabilityDatabase(
                database: row.text("database_name") ?? row.string("cluster_database_name"), replica: row.string("replica_server_name"), isPrimaryReplica: isPrimary,
                synchronizationState: row.trimmed("synchronization_state_desc"), synchronizationHealth: row.trimmed("synchronization_health_desc"),
                isSuspended: row.flag("is_suspended"), suspendReason: row.trimmed("suspend_reason_desc"), logSendQueueKB: row.int64("log_send_queue_size"),
                logSendRateKBPerSecond: row.int64("log_send_rate"), redoQueueKB: redoQueue, redoRateKBPerSecond: redoRate, lastCommitTime: commit,
                lastHardenedTime: row.date("last_hardened_time"), lastRedoneTime: row.date("last_redone_time"), secondaryLagSeconds: row.int64("secondary_lag_seconds"),
                isFailoverReady: row.optionalFlag("is_failover_ready"),
                estimatedRecoverySeconds: isPrimary ? nil : recoverySeconds(queue: redoQueue, rate: redoRate),
                estimatedDataLossSeconds: loss))
        }
        return try sets[0].map { row in
            let id = try row.required("group_id")
            return SQLServerAvailabilityGroup(groupID: id, name: row.string("name"), clusterType: row.trimmed("cluster_type_desc"),
                                              primaryReplica: row.text("primary_replica"), synchronizationHealth: row.trimmed("synchronization_health_desc"),
                                              primaryRecoveryHealth: row.trimmed("primary_recovery_health_desc"), isDistributed: row.flag("is_distributed"),
                                              listeners: listeners[id] ?? [], replicas: replicas[id] ?? [], databases: databases[id] ?? [])
        }
    }

    /// Seconds to redo a queue at its rate: 0 for an empty queue, nil when the rate isn’t known.
    static func recoverySeconds(queue: Int64?, rate: Int64?) -> Double? {
        guard let queue else { return nil }
        if queue == 0 { return 0 }
        guard let rate, rate > 0 else { return nil }
        return Double(queue) / Double(rate)
    }

    static let linkedServersQuery = """
        SELECT s.server_id, s.name, s.product, s.provider, s.data_source, s.location, s.provider_string, s.catalog, CONVERT(int, s.is_rpc_out_enabled) AS rpc_out,
               CONVERT(int, s.is_data_access_enabled) AS data_access, s.connect_timeout, s.query_timeout, \(Admin.utcText(local: "s.modify_date")) AS modify_date
        FROM sys.servers AS s
        WHERE s.is_linked = 1
        ORDER BY s.name;
        SELECT ll.server_id, CASE WHEN ll.local_principal_id = 0 THEN NULL ELSE SUSER_NAME(ll.local_principal_id) END AS local_login,
               CONVERT(int, ll.uses_self_credential) AS uses_self_credential, ll.remote_name
        FROM sys.linked_logins AS ll;
        """

    static func linkedServers(from sets: [[Admin.Row]]) throws -> [SQLServerLinkedServer] {
        var logins: [Int: [SQLServerLinkedServerLogin]] = [:]
        for row in sets.count > 1 ? sets[1] : [] {
            guard let id = row.int("server_id") else { continue }
            logins[id, default: []].append(SQLServerLinkedServerLogin(localLogin: row.text("local_login"), usesSelfCredential: row.flag("uses_self_credential"),
                                                                      remoteUser: row.text("remote_name")))
        }
        return try (sets.first ?? []).map { row in
            let id = row.int("server_id") ?? 0
            return SQLServerLinkedServer(
                serverID: id, name: try row.required("name"), product: row.string("product"), provider: row.string("provider"), dataSource: row.text("data_source"),
                location: row.text("location"), providerString: row.text("provider_string"), catalog: row.text("catalog"), allowsRPCOut: row.flag("rpc_out"),
                allowsDataAccess: row.flag("data_access"), connectTimeoutSeconds: row.int("connect_timeout") ?? 0, queryTimeoutSeconds: row.int("query_timeout") ?? 0,
                modified: row.date("modify_date"), logins: logins[id] ?? [])
        }
    }
}

/// The read-only topology views: Resource Governor’s pools and groups, Always On availability groups with their
/// replicas and databases, and linked servers with Test Connection.
public enum SQLServerTopology {
    typealias Admin = SQLServerServerAdmin

    /// Why Resource Governor can’t be shown here (Azure SQL Database manages it), or nil.
    public static func resourceGovernorUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database manages its resources itself; Resource Governor isn’t yours to see or set." : nil
    }

    /// Resource Governor’s configuration, pools and groups with what each uses now. Editions without Resource Governor
    /// still show the built-in pools; `isEditionSupported` says whether more can be made.
    public static func resourceGovernor(session: any SQLServerSession) async throws -> SQLServerResourceGovernorState {
        try Admin.require(resourceGovernorUnavailableReason(server: session.server))
        let sets = try await Admin.resultSets(SQLServerTopologyReading.resourceGovernorQuery, in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading Resource Governor", server: session.server))
        return try SQLServerTopologyReading.resourceGovernor(from: sets, server: session.server)
    }

    /// Why Always On can’t be shown here, or nil.
    public static func alwaysOnUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database’s replicas are managed by Azure; its geo-replication links are under Azure." : nil
    }

    /// Always On as this server sees it: whether it’s on, and each availability group with its listeners, replicas
    /// (state, health, last connection error) and databases (synchronization, queues, estimated recovery time and data
    /// loss). Without Always On turned on, no group is read.
    public static func alwaysOn(session: any SQLServerSession) async throws -> SQLServerAlwaysOnState {
        try Admin.require(alwaysOnUnavailableReason(server: session.server))
        let enabled = try await Admin.rows("SELECT CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS is_hadr_enabled", in: session.defaultDatabase, session: session)
        guard enabled.first?.flag("is_hadr_enabled") == true else { return SQLServerAlwaysOnState() }
        let sets = try await Admin.resultSets(SQLServerTopologyReading.alwaysOnQuery, in: session.defaultDatabase, session: session,
                                              refusal: Admin.stateRefusal("Reading availability groups", server: session.server))
        return SQLServerAlwaysOnState(isHadrEnabled: true, groups: try SQLServerTopologyReading.alwaysOn(from: sets))
    }

    /// Why linked servers can’t be shown here (Azure SQL Database has none), or nil.
    public static func linkedServersUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database has no linked servers; it reaches other databases with elastic queries." : nil
    }

    /// The server’s linked servers with their providers, options and login mappings.
    public static func linkedServers(session: any SQLServerSession) async throws -> [SQLServerLinkedServer] {
        try Admin.require(linkedServersUnavailableReason(server: session.server))
        let sets = try await Admin.resultSets(SQLServerTopologyReading.linkedServersQuery, in: session.defaultDatabase, session: session)
        return try SQLServerTopologyReading.linkedServers(from: sets)
    }

    /// Test Connection for a linked server (`sp_testlinkedserver`): success, or why it failed in the linked server’s
    /// own words. It needs no change to anything, but a read-only connection refuses procedures it can’t vouch for.
    public static func testLinkedServer(named name: String, session: any SQLServerSession) async throws -> SQLServerLinkedServerTest {
        try Admin.require(linkedServersUnavailableReason(server: session.server))
        // A procedure’s argument takes no expression, so a name one literal can’t hold goes in a variable.
        let statement = TSQLVariables.declaring { "EXEC sys.sp_testlinkedserver \($0.text(name))" }
        let messages = try await session.withConnection(to: session.defaultDatabase) { connection in
            var messages: [RelationalMessage] = []
            for try await event in connection.run(statement, parameters: [],
                                                  options: RelationalExecuteOptions(timeout: .seconds(120))) {
                if case .message(let message) = event { messages.append(message) }
            }
            // Stopped between its events, a run ends without an error, as if the linked server had answered.
            try Task.checkCancellation()
            return messages
        }
        let errors = messages.filter(\.isError)
        guard !errors.isEmpty else { return SQLServerLinkedServerTest(succeeded: true, message: "SQL Server reached \(name).") }
        return SQLServerLinkedServerTest(succeeded: false, message: "SQL Server couldn’t reach \(name): " + errors.map(\.message).joined(separator: " "))
    }
}
