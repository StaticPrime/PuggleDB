import Foundation

// MARK: Firewall and resources

/// A firewall rule: an IPv4 address range allowed to connect, to the whole logical server or to one database.
public struct SQLServerFirewallRule: Hashable, Sendable, Identifiable {
    public var ruleID: Int
    public var name: String
    public var startAddress: String
    public var endAddress: String
    public var created: Date?
    public var modified: Date?
    /// A rule of one database rather than of the server.
    public var isDatabaseLevel: Bool

    public var id: String { (isDatabaseLevel ? "database/" : "server/") + name }

    /// The rule 0.0.0.0–0.0.0.0, which lets Azure’s own services in.
    public var allowsAzureServices: Bool { startAddress == "0.0.0.0" && endAddress == "0.0.0.0" }

    public init(ruleID: Int = 0, name: String, startAddress: String, endAddress: String, created: Date? = nil, modified: Date? = nil, isDatabaseLevel: Bool = false) {
        self.ruleID = ruleID
        self.name = name
        self.startAddress = startAddress
        self.endAddress = endAddress
        self.created = created
        self.modified = modified
        self.isDatabaseLevel = isDatabaseLevel
    }
}

/// A database’s use of its limits over five minutes, as `master` keeps it for 14 days (`sys.resource_stats`).
public struct SQLServerResourceUsage: Hashable, Sendable, Identifiable {
    public var start: Date
    public var end: Date
    public var database: String
    /// The service tier: “GeneralPurpose”, “Standard”…
    public var sku: String?
    public var storageMB: Double?
    public var allocatedStorageMB: Double?
    public var cpuPercent: Double
    public var dataIOPercent: Double
    public var logWritePercent: Double
    public var workersPercent: Double
    public var sessionsPercent: Double
    public var dtuLimit: Int?
    public var cpuLimit: Double?

    public var id: Date { start }

    public init(start: Date, end: Date, database: String, sku: String? = nil, storageMB: Double? = nil, allocatedStorageMB: Double? = nil, cpuPercent: Double = 0,
                dataIOPercent: Double = 0, logWritePercent: Double = 0, workersPercent: Double = 0, sessionsPercent: Double = 0, dtuLimit: Int? = nil,
                cpuLimit: Double? = nil) {
        self.start = start
        self.end = end
        self.database = database
        self.sku = sku
        self.storageMB = storageMB
        self.allocatedStorageMB = allocatedStorageMB
        self.cpuPercent = cpuPercent
        self.dataIOPercent = dataIOPercent
        self.logWritePercent = logWritePercent
        self.workersPercent = workersPercent
        self.sessionsPercent = sessionsPercent
        self.dtuLimit = dtuLimit
        self.cpuLimit = cpuLimit
    }
}

/// A database’s service tier and size.
public struct SQLServerServiceObjective: Hashable, Sendable, Identifiable {
    public var database: String
    /// “Basic”, “Standard”, “Premium”, “GeneralPurpose”, “BusinessCritical”, “Hyperscale”.
    public var edition: String
    /// “S0”, “GP_Gen5_2”, “HS_S_Gen5_4”, or “ElasticPool”.
    public var serviceObjective: String
    public var maxSizeBytes: Int64?
    /// The elastic pool it’s in, if any.
    public var elasticPool: String?

    public var id: String { database }

    public init(database: String, edition: String, serviceObjective: String, maxSizeBytes: Int64? = nil, elasticPool: String? = nil) {
        self.database = database
        self.edition = edition
        self.serviceObjective = serviceObjective
        self.maxSizeBytes = maxSizeBytes
        self.elasticPool = elasticPool
    }
}

/// A long operation Azure runs on a database: scaling, copying, making a secondary (`sys.dm_operation_status`).
public struct SQLServerAzureOperation: Hashable, Sendable, Identifiable {
    public var database: String
    /// “ALTER DATABASE”, “CREATE DATABASE COPY”…
    public var operation: String
    /// “PENDING”, “IN_PROGRESS”, “COMPLETED”, “FAILED”, “CANCELLED”.
    public var state: String
    public var percentComplete: Int
    public var start: Date?
    public var lastModified: Date?
    public var errorCode: Int?
    public var errorDescription: String?

    public var id: String { "\(database)/\(operation)/\(start.map { String($0.timeIntervalSince1970) } ?? "")" }

    public init(database: String, operation: String, state: String, percentComplete: Int = 0, start: Date? = nil, lastModified: Date? = nil,
                errorCode: Int? = nil, errorDescription: String? = nil) {
        self.database = database
        self.operation = operation
        self.state = state
        self.percentComplete = percentComplete
        self.start = start
        self.lastModified = lastModified
        self.errorCode = errorCode
        self.errorDescription = errorDescription
    }
}

// MARK: Tuning, replication and copies

/// One automatic tuning option: FORCE_LAST_GOOD_PLAN, CREATE_INDEX, DROP_INDEX.
public struct SQLServerTuningOption: Hashable, Sendable, Identifiable {
    public var name: String
    /// “ON”, “OFF” or “DEFAULT” (inherits), and what’s in effect.
    public var desiredState: String
    public var actualState: String
    /// Why the actual state differs, when it does.
    public var reason: String?

    public var id: String { name }

    public init(name: String, desiredState: String, actualState: String, reason: String? = nil) {
        self.name = name
        self.desiredState = desiredState
        self.actualState = actualState
        self.reason = reason
    }
}

/// A recommendation automatic tuning made: forcing a plan, making or dropping an index.
public struct SQLServerTuningRecommendation: Hashable, Sendable, Identifiable {
    public var name: String
    /// “FORCE_LAST_GOOD_PLAN”, “CREATE_INDEX”, “DROP_INDEX”.
    public var type: String
    public var reason: String
    public var validSince: Date?
    public var lastRefresh: Date?
    /// The recommendation’s state and details as SQL Server writes them (JSON).
    public var state: String?
    public var details: String?
    public var isExecutable: Bool
    public var isRevertable: Bool
    public var executionStart: Date?
    public var initiatedBy: String?

    public var id: String { name }

    public init(name: String, type: String, reason: String = "", validSince: Date? = nil, lastRefresh: Date? = nil, state: String? = nil, details: String? = nil,
                isExecutable: Bool = false, isRevertable: Bool = false, executionStart: Date? = nil, initiatedBy: String? = nil) {
        self.name = name
        self.type = type
        self.reason = reason
        self.validSince = validSince
        self.lastRefresh = lastRefresh
        self.state = state
        self.details = details
        self.isExecutable = isExecutable
        self.isRevertable = isRevertable
        self.executionStart = executionStart
        self.initiatedBy = initiatedBy
    }
}

/// A database’s automatic tuning: its mode, options and recommendations.
public struct SQLServerAutomaticTuning: Hashable, Sendable {
    /// “AUTO”, “INHERIT” or “CUSTOM” (Azure SQL Database), wanted and in effect; nil where there’s no mode.
    public var desiredMode: String?
    public var actualMode: String?
    public var options: [SQLServerTuningOption]
    public var recommendations: [SQLServerTuningRecommendation]

    public init(desiredMode: String? = nil, actualMode: String? = nil, options: [SQLServerTuningOption] = [], recommendations: [SQLServerTuningRecommendation] = []) {
        self.desiredMode = desiredMode
        self.actualMode = actualMode
        self.options = options
        self.recommendations = recommendations
    }
}

/// A geo-replication link: the database’s partner on another server, and how replication is doing.
public struct SQLServerGeoReplicationLink: Hashable, Sendable, Identifiable {
    public var linkID: String
    public var partnerServer: String
    public var partnerDatabase: String
    /// “SEEDING”, “CATCH_UP”…
    public var replicationState: String?
    /// “PRIMARY” or “SECONDARY”: this database’s role.
    public var role: String?
    public var secondaryAllowsConnections: String?
    public var lastReplication: Date?
    public var lagSeconds: Int?

    public var id: String { linkID }

    public init(linkID: String, partnerServer: String, partnerDatabase: String, replicationState: String? = nil, role: String? = nil,
                secondaryAllowsConnections: String? = nil, lastReplication: Date? = nil, lagSeconds: Int? = nil) {
        self.linkID = linkID
        self.partnerServer = partnerServer
        self.partnerDatabase = partnerDatabase
        self.replicationState = replicationState
        self.role = role
        self.secondaryAllowsConnections = secondaryAllowsConnections
        self.lastReplication = lastReplication
        self.lagSeconds = lagSeconds
    }
}

/// A database copy being made on this server (`CREATE DATABASE … AS COPY OF`).
public struct SQLServerDatabaseCopy: Hashable, Sendable, Identifiable {
    public var database: String
    /// The database’s state: “COPYING” until it’s done.
    public var state: String
    public var percentComplete: Double?
    public var replicationState: String?
    public var errorCode: Int?
    public var errorDescription: String?
    public var start: Date?

    public var id: String { database }

    public init(database: String, state: String, percentComplete: Double? = nil, replicationState: String? = nil, errorCode: Int? = nil,
                errorDescription: String? = nil, start: Date? = nil) {
        self.database = database
        self.state = state
        self.percentComplete = percentComplete
        self.replicationState = replicationState
        self.errorCode = errorCode
        self.errorDescription = errorDescription
        self.start = start
    }
}

/// Azure SQL Database’s automatic tuning modes.
public enum SQLServerTuningMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Azure’s defaults.
    case auto = "AUTO"
    /// The logical server’s settings.
    case inherit = "INHERIT"
    /// The database’s own options.
    case custom = "CUSTOM"
}

/// The automatic tuning options.
public enum SQLServerTuningOptionName: String, Hashable, Sendable, Codable, CaseIterable {
    case forceLastGoodPlan = "FORCE_LAST_GOOD_PLAN"
    case createIndex = "CREATE_INDEX"
    case dropIndex = "DROP_INDEX"
}

/// What an automatic tuning option is set to.
public enum SQLServerTuningState: String, Hashable, Sendable, Codable, CaseIterable {
    case on = "ON"
    case off = "OFF"
    /// Inherits the mode’s or the server’s setting.
    case `default` = "DEFAULT"
}

// MARK: Reading and writing

/// Azure SQL Database’s queries, how their rows read, and the statements that change what Azure lets T-SQL change.
enum SQLServerAzureStatements {
    typealias Admin = SQLServerServerAdmin

    static func firewallQuery(databaseLevel: Bool) -> String {
        """
        SELECT id, name, start_ip_address, end_ip_address, \(Admin.utcText(utc: "create_date")) AS create_date, \(Admin.utcText(utc: "modify_date")) AS modify_date
        FROM \(databaseLevel ? "sys.database_firewall_rules" : "sys.firewall_rules")
        ORDER BY name
        """
    }

    /// Whether text is an IPv4 address: four numbers from 0 to 255.
    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isNumber) && (Int(part) ?? 256) <= 255
        }
    }

    /// An IPv4 address as a number, for comparing a range’s ends.
    static func ipv4Value(_ text: String) -> UInt32? {
        guard isIPv4(text) else { return nil }
        return text.split(separator: ".").reduce(UInt32(0)) { $0 << 8 | UInt32($1)! }
    }

    static func firewallProblems(name: String, start: String, end: String) -> [String] {
        var problems: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the rule’s name.") }
        if name.count > 128 { problems.append("A rule’s name can be at most 128 characters.") }
        guard let first = ipv4Value(start) else { return problems + ["Write the first address as an IPv4 address: 203.0.113.10."] }
        guard let last = ipv4Value(end) else { return problems + ["Write the last address as an IPv4 address: 203.0.113.10."] }
        if first > last { problems.append("The first address must come before the last one.") }
        return problems
    }

    static func setFirewallRule(name: String, start: String, end: String, databaseLevel: Bool, database: String?) -> SQLServerAdminChange {
        let procedure = databaseLevel ? "sp_set_database_firewall_rule" : "sp_set_firewall_rule"
        var notes = databaseLevel ? [] : ["Server rules apply to every database on the logical server; a rule of the same name is replaced."]
        if start == "0.0.0.0" && end == "0.0.0.0" { notes.append("0.0.0.0 to 0.0.0.0 lets Azure’s own services connect, those of other customers included.") }
        return SQLServerAdminChange(
            // A procedure’s argument takes no expression, so a name one literal can’t hold goes in a variable.
            batches: [TSQLVariables.declaring {
                "EXEC sys.\(procedure) @name = \($0.text(name)), @start_ip_address = \($0.text(start)), @end_ip_address = \($0.text(end))"
            }],
            database: databaseLevel ? database : "master", notes: notes)
    }

    static func deleteFirewallRule(name: String, databaseLevel: Bool, database: String?) -> SQLServerAdminChange {
        let procedure = databaseLevel ? "sp_delete_database_firewall_rule" : "sp_delete_firewall_rule"
        var notes: [String] = []
        if !databaseLevel { notes.append("If this is the rule that lets PuggleDB in, the connection works until it closes and can’t connect again.") }
        return SQLServerAdminChange(batches: [TSQLVariables.declaring { "EXEC sys.\(procedure) @name = \($0.text(name))" }], database: databaseLevel ? database : "master",
                                    notes: notes)
    }

    static func resourceHistoryQuery(database: String, hours: Int) -> String {
        """
        SELECT \(Admin.utcText(utc: "start_time")) AS start_time, \(Admin.utcText(utc: "end_time")) AS end_time, database_name, sku, storage_in_megabytes,
               allocated_storage_in_megabytes, avg_cpu_percent, avg_data_io_percent, avg_log_write_percent, max_worker_percent, max_session_percent, dtu_limit,
               cpu_limit
        FROM sys.resource_stats
        WHERE database_name = \(Admin.literal(database)) AND start_time >= DATEADD(hour, -\(min(max(hours, 1), 14 * 24)), SYSUTCDATETIME())
        ORDER BY start_time DESC
        """
    }

    static func usage(from row: Admin.Row) -> SQLServerResourceUsage? {
        guard let start = row.date("start_time"), let end = row.date("end_time") else { return nil }
        return SQLServerResourceUsage(
            start: start, end: end, database: row.string("database_name"), sku: row.trimmed("sku"), storageMB: row.double("storage_in_megabytes"),
            allocatedStorageMB: row.double("allocated_storage_in_megabytes"), cpuPercent: row.double("avg_cpu_percent") ?? 0,
            dataIOPercent: row.double("avg_data_io_percent") ?? 0, logWritePercent: row.double("avg_log_write_percent") ?? 0,
            workersPercent: row.double("max_worker_percent") ?? 0, sessionsPercent: row.double("max_session_percent") ?? 0, dtuLimit: row.int("dtu_limit"),
            cpuLimit: row.double("cpu_limit"))
    }

    static let serviceObjectiveQuery = """
        SELECT DB_NAME() AS database_name, CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Edition')) AS edition,
               CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'ServiceObjective')) AS service_objective,
               CONVERT(bigint, DATABASEPROPERTYEX(DB_NAME(), 'MaxSizeInBytes')) AS max_size_bytes, so.elastic_pool_name
        FROM (SELECT 1 AS one) AS o
        LEFT JOIN sys.database_service_objectives AS so ON so.database_id = DB_ID()
        """

    static let serviceObjectivesQuery = """
        SELECT d.name AS database_name, so.edition, so.service_objective, so.elastic_pool_name
        FROM sys.databases AS d
        JOIN sys.database_service_objectives AS so ON so.database_id = d.database_id
        ORDER BY d.name
        """

    static func objective(from row: Admin.Row) -> SQLServerServiceObjective? {
        guard let database = row.text("database_name") else { return nil }
        return SQLServerServiceObjective(database: database, edition: row.string("edition"), serviceObjective: row.string("service_objective"),
                                         maxSizeBytes: row.int64("max_size_bytes"), elasticPool: row.text("elastic_pool_name"))
    }

    static let editions = ["Basic", "Standard", "Premium", "GeneralPurpose", "BusinessCritical", "Hyperscale"]

    static func scaleProblems(edition: String?, serviceObjective: String?, maxSizeGB: Int?, elasticPool: String?) -> [String] {
        var problems: [String] = []
        if edition == nil && serviceObjective == nil && maxSizeGB == nil && elasticPool == nil { problems.append("Choose what to change.") }
        if let edition, !editions.contains(edition) { problems.append("The edition is one of \(Admin.list(editions, conjunction: "or")).") }
        if let serviceObjective, !SQLServerDatabasePropertyStatements.isKeyword(serviceObjective) {
            problems.append("Write the service objective as Azure names it: S0, GP_Gen5_2, HS_S_Gen5_4.")
        }
        if let maxSizeGB, maxSizeGB <= 0 { problems.append("The largest size is a number of gigabytes above 0.") }
        if elasticPool != nil, serviceObjective != nil { problems.append("A database in an elastic pool takes the pool’s service objective.") }
        return problems
    }

    static func scale(database: String, edition: String?, serviceObjective: String?, maxSizeGB: Int?, elasticPool: String?) -> SQLServerAdminChange {
        var options: [String] = []
        if let edition { options.append("EDITION = " + SQLServerScriptText.plainLiteral(edition)) }
        if let elasticPool, !elasticPool.isEmpty {
            options.append("SERVICE_OBJECTIVE = ELASTIC_POOL (name = \(Admin.quote(elasticPool)))")
        } else if let serviceObjective {
            options.append("SERVICE_OBJECTIVE = " + SQLServerScriptText.plainLiteral(serviceObjective))
        }
        if let maxSizeGB { options.append("MAXSIZE = \(maxSizeGB) GB") }
        guard !options.isEmpty else { return SQLServerAdminChange(database: "master") }
        return SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) MODIFY (" + options.joined(separator: ", ") + ")"], database: "master",
                                    notes: ["Azure scales the database in the background; it stays online, and its connections drop briefly when the change finishes."])
    }

    static func operationsQuery(database: String?) -> String {
        """
        SELECT TOP (100) major_resource_id, operation, state_desc, percent_complete, \(Admin.utcText(utc: "start_time")) AS start_time,
               \(Admin.utcText(utc: "last_modify_time")) AS last_modify_time, error_code, error_desc
        FROM sys.dm_operation_status
        \(database.map { "WHERE major_resource_id = \(Admin.literal($0))" } ?? "")
        ORDER BY start_time DESC
        """
    }

    static func operation(from row: Admin.Row) -> SQLServerAzureOperation? {
        guard let operation = row.text("operation") else { return nil }
        return SQLServerAzureOperation(
            database: row.string("major_resource_id"), operation: operation, state: row.trimmed("state_desc") ?? "", percentComplete: row.int("percent_complete") ?? 0,
            start: row.date("start_time"), lastModified: row.date("last_modify_time"), errorCode: row.int("error_code").flatMap { $0 == 0 ? nil : $0 },
            errorDescription: row.text("error_desc").flatMap { $0.isEmpty ? nil : $0 })
    }

    static func tuningQuery(server: SQLServerServerInfo) -> String {
        let mode = server.isAzureSQLDatabase ? "SELECT desired_state_desc, actual_state_desc FROM sys.database_automatic_tuning_mode;" : "SELECT CONVERT(nvarchar(60), NULL) AS desired_state_desc, CONVERT(nvarchar(60), NULL) AS actual_state_desc;"
        return """
            \(mode)
            SELECT name, desired_state_desc, actual_state_desc, reason_desc FROM sys.database_automatic_tuning_options ORDER BY name;
            SELECT name, type, reason, \(Admin.utcText(utc: "valid_since")) AS valid_since, \(Admin.utcText(utc: "last_refresh")) AS last_refresh, state,
                   CONVERT(int, is_executable_action) AS is_executable_action, CONVERT(int, is_revertable_action) AS is_revertable_action,
                   \(Admin.utcText(utc: "execute_action_start_time")) AS execute_action_start_time, execute_action_initiated_by, details
            FROM sys.dm_db_tuning_recommendations
            ORDER BY last_refresh DESC;
            """
    }

    static func tuning(from sets: [[Admin.Row]]) -> SQLServerAutomaticTuning {
        let mode = sets.first?.first
        let options = (sets.count > 1 ? sets[1] : []).compactMap { row -> SQLServerTuningOption? in
            guard let name = row.trimmed("name") else { return nil }
            return SQLServerTuningOption(name: name, desiredState: row.trimmed("desired_state_desc") ?? "", actualState: row.trimmed("actual_state_desc") ?? "",
                                         reason: row.trimmed("reason_desc"))
        }
        let recommendations = (sets.count > 2 ? sets[2] : []).compactMap { row -> SQLServerTuningRecommendation? in
            guard let name = row.text("name") else { return nil }
            return SQLServerTuningRecommendation(
                name: name, type: row.string("type"), reason: row.string("reason"), validSince: row.date("valid_since"), lastRefresh: row.date("last_refresh"),
                state: row.text("state"), details: row.text("details"), isExecutable: row.flag("is_executable_action"),
                isRevertable: row.flag("is_revertable_action"), executionStart: row.date("execute_action_start_time"), initiatedBy: row.text("execute_action_initiated_by"))
        }
        return SQLServerAutomaticTuning(desiredMode: mode?.trimmed("desired_state_desc"), actualMode: mode?.trimmed("actual_state_desc"), options: options,
                                        recommendations: recommendations)
    }

    static let geoReplicationQuery = """
        SELECT CONVERT(nvarchar(36), link_guid) AS link_guid, partner_server, partner_database, replication_state_desc, role_desc,
               secondary_allow_connections_desc, \(Admin.utcText(offset: "last_replication")) AS last_replication, replication_lag_sec
        FROM sys.dm_geo_replication_link_status
        """

    static func link(from row: Admin.Row) -> SQLServerGeoReplicationLink? {
        guard let id = row.text("link_guid") else { return nil }
        return SQLServerGeoReplicationLink(linkID: id, partnerServer: row.string("partner_server"), partnerDatabase: row.string("partner_database"),
                                           replicationState: row.trimmed("replication_state_desc"), role: row.trimmed("role_desc"),
                                           secondaryAllowsConnections: row.trimmed("secondary_allow_connections_desc"), lastReplication: row.date("last_replication"),
                                           lagSeconds: row.int("replication_lag_sec"))
    }

    static let copiesQuery = """
        SELECT d.name AS database_name, d.state_desc, c.percent_complete, c.replication_state_desc, c.error_code, c.error_desc,
               \(Admin.utcText(utc: "c.start_date")) AS start_date
        FROM sys.dm_database_copies AS c
        JOIN sys.databases AS d ON d.database_id = c.database_id
        ORDER BY d.name
        """

    static func copy(from row: Admin.Row) -> SQLServerDatabaseCopy? {
        guard let database = row.text("database_name") else { return nil }
        return SQLServerDatabaseCopy(database: database, state: row.trimmed("state_desc") ?? "", percentComplete: row.double("percent_complete"),
                                     replicationState: row.trimmed("replication_state_desc"), errorCode: row.int("error_code").flatMap { $0 == 0 ? nil : $0 },
                                     errorDescription: row.text("error_desc").flatMap { $0.isEmpty ? nil : $0 }, start: row.date("start_date"))
    }

    /// A server name as `AS COPY OF` and `ON SERVER` take it: without `.database.windows.net`.
    static func shortServerName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let dot = trimmed.range(of: ".database.windows.net", options: [.caseInsensitive, .backwards]) { return String(trimmed[..<dot.lowerBound]) }
        return trimmed
    }
}

/// Azure SQL Database’s own tools: firewall rules, resource use, service objective and scaling, Azure’s operations,
/// automatic tuning, geo-replication and database copies. Each says in a sentence when the server isn’t Azure SQL
/// Database. Server-wide things are read in `master`; a database’s own in that database.
public enum SQLServerAzure {
    typealias Admin = SQLServerServerAdmin

    /// Why these tools aren’t available on this server (it isn’t Azure SQL Database), or nil.
    public static func unavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? nil : "These are Azure SQL Database’s tools; \(Admin.productName(server)) doesn’t have them."
    }

    // MARK: Firewall

    /// The logical server’s firewall rules (`databaseLevel` false, read in `master`), or one database’s.
    public static func firewallRules(databaseLevel: Bool = false, database: String? = nil, session: any SQLServerSession) async throws -> [SQLServerFirewallRule] {
        try Admin.require(unavailableReason(server: session.server))
        let place = databaseLevel ? (database ?? session.defaultDatabase) : "master"
        let rows = try await Admin.rows(SQLServerAzureStatements.firewallQuery(databaseLevel: databaseLevel), in: place, session: session,
                                        refusal: databaseLevel ? Admin.refusal("Reading the database’s firewall rules", needs: "CONTROL on the database")
                                            : "Only the server admin and the Microsoft Entra admin can read the server’s firewall rules.")
        return try rows.map { row in
            SQLServerFirewallRule(ruleID: row.int("id") ?? 0, name: try row.required("name"), startAddress: row.string("start_ip_address"),
                                  endAddress: row.string("end_ip_address"), created: row.date("create_date"), modified: row.date("modify_date"),
                                  isDatabaseLevel: databaseLevel)
        }
    }

    /// What’s wrong with a rule, each in a sentence: a missing name, an address that isn’t IPv4, a range that runs
    /// backwards.
    public static func firewallRuleProblems(name: String, startAddress: String, endAddress: String) -> [String] {
        SQLServerAzureStatements.firewallProblems(name: name, start: startAddress, end: endAddress)
    }

    /// Makes or replaces a rule (`sp_set_firewall_rule` in `master`, or `sp_set_database_firewall_rule` in the
    /// database).
    public static func setFirewallRule(named name: String, startAddress: String, endAddress: String, databaseLevel: Bool = false,
                                       database: String? = nil) -> SQLServerAdminChange {
        SQLServerAzureStatements.setFirewallRule(name: name, start: startAddress, end: endAddress, databaseLevel: databaseLevel, database: database)
    }

    public static func deleteFirewallRule(named name: String, databaseLevel: Bool = false, database: String? = nil) -> SQLServerAdminChange {
        SQLServerAzureStatements.deleteFirewallRule(name: name, databaseLevel: databaseLevel, database: database)
    }

    // MARK: Resources and scale

    /// A database’s use of its limits in five-minute rows over the last `hours` (at most 14 days), the newest first,
    /// read in `master`. The last hour in 15-second rows is `SQLServerServerStatus.resourceStatistics`.
    public static func resourceHistory(of database: String, hours: Int = 24, session: any SQLServerSession) async throws -> [SQLServerResourceUsage] {
        try Admin.require(unavailableReason(server: session.server))
        let rows = try await Admin.rows(SQLServerAzureStatements.resourceHistoryQuery(database: database, hours: hours), in: "master", session: session,
                                        refusal: "Reading resource history needs the server admin, a Microsoft Entra admin, or the dbmanager role in master.")
        return rows.compactMap(SQLServerAzureStatements.usage(from:))
    }

    /// A database’s edition, service objective, largest size and elastic pool, read in the database.
    public static func serviceObjective(of database: String, session: any SQLServerSession) async throws -> SQLServerServiceObjective {
        try Admin.require(unavailableReason(server: session.server))
        let rows = try await Admin.rows(SQLServerAzureStatements.serviceObjectiveQuery, in: database, session: session)
        guard let objective = rows.first.flatMap(SQLServerAzureStatements.objective(from:)) else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "ServiceObjective"))
        }
        return objective
    }

    /// Every database’s service objective on the logical server, read in `master`.
    public static func serviceObjectives(session: any SQLServerSession) async throws -> [SQLServerServiceObjective] {
        try Admin.require(unavailableReason(server: session.server))
        return try await Admin.rows(SQLServerAzureStatements.serviceObjectivesQuery, in: "master", session: session)
            .compactMap(SQLServerAzureStatements.objective(from:))
    }

    /// Service objectives people use most, for the scale sheet’s suggestions: which a region offers can’t be read
    /// with T-SQL, so any other can be typed.
    public static let commonServiceObjectives = ["Basic", "S0", "S1", "S2", "S3", "S4", "S6", "S7", "S9", "S12", "P1", "P2", "P4", "P6", "P11", "P15",
                                                 "GP_Gen5_2", "GP_Gen5_4", "GP_Gen5_8", "GP_Gen5_16", "GP_S_Gen5_1", "GP_S_Gen5_2", "GP_S_Gen5_4",
                                                 "BC_Gen5_2", "BC_Gen5_4", "BC_Gen5_8", "HS_Gen5_2", "HS_Gen5_4", "HS_S_Gen5_2"]

    /// The editions ALTER DATABASE … MODIFY takes.
    public static var editions: [String] { SQLServerAzureStatements.editions }

    /// What’s wrong with a scale change, each in a sentence.
    public static func scaleProblems(edition: String? = nil, serviceObjective: String? = nil, maxSizeGB: Int? = nil, elasticPool: String? = nil) -> [String] {
        SQLServerAzureStatements.scaleProblems(edition: edition, serviceObjective: serviceObjective, maxSizeGB: maxSizeGB, elasticPool: elasticPool)
    }

    /// `ALTER DATABASE … MODIFY (EDITION, SERVICE_OBJECTIVE or ELASTIC_POOL, MAXSIZE)` in `master`. Azure does it in
    /// the background; `operations` follows it.
    public static func scale(_ database: String, edition: String? = nil, serviceObjective: String? = nil, maxSizeGB: Int? = nil,
                             elasticPool: String? = nil) -> SQLServerAdminChange {
        SQLServerAzureStatements.scale(database: database, edition: edition, serviceObjective: serviceObjective, maxSizeGB: maxSizeGB, elasticPool: elasticPool)
    }

    /// Azure’s long operations on the logical server’s databases (or one), the newest first: scaling, copies,
    /// secondaries. Read in `master`.
    public static func operations(of database: String? = nil, session: any SQLServerSession) async throws -> [SQLServerAzureOperation] {
        try Admin.require(unavailableReason(server: session.server))
        return try await Admin.rows(SQLServerAzureStatements.operationsQuery(database: database), in: "master", session: session)
            .compactMap(SQLServerAzureStatements.operation(from:))
    }

    // MARK: Automatic tuning

    /// Why automatic tuning can’t be shown here (before SQL Server 2017), or nil.
    public static func automaticTuningUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.engineEdition.isCloud || server.majorVersion >= 14 ? nil : "Automatic tuning needs SQL Server 2017 or later."
    }

    /// A database’s automatic tuning: its mode (Azure SQL Database), options and recommendations. SQL Server 2017 and
    /// later and Managed Instance have it too, with FORCE_LAST_GOOD_PLAN only.
    public static func automaticTuning(of database: String, session: any SQLServerSession) async throws -> SQLServerAutomaticTuning {
        try Admin.require(automaticTuningUnavailableReason(server: session.server))
        let sets = try await Admin.resultSets(SQLServerAzureStatements.tuningQuery(server: session.server), in: database, session: session,
                                              refusal: Admin.refusal("Reading automatic tuning", needs: "VIEW DATABASE STATE"))
        return SQLServerAzureStatements.tuning(from: sets)
    }

    /// `ALTER DATABASE CURRENT SET AUTOMATIC_TUNING = AUTO | INHERIT | CUSTOM`, in the database (Azure SQL Database).
    public static func setAutomaticTuningMode(_ mode: SQLServerTuningMode, in database: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER DATABASE CURRENT SET AUTOMATIC_TUNING = \(mode.rawValue)"], database: database)
    }

    /// `ALTER DATABASE CURRENT SET AUTOMATIC_TUNING (<option> = ON | OFF | DEFAULT)`, in the database. Only Azure SQL
    /// Database has CREATE_INDEX and DROP_INDEX; the note says so elsewhere.
    public static func setAutomaticTuningOption(_ option: SQLServerTuningOptionName, to state: SQLServerTuningState, in database: String,
                                                server: SQLServerServerInfo) -> SQLServerAdminChange {
        let notes = option != .forceLastGoodPlan && !server.isAzureSQLDatabase ? ["Only Azure SQL Database makes and drops indexes on its own."] : []
        return SQLServerAdminChange(batches: ["ALTER DATABASE CURRENT SET AUTOMATIC_TUNING (\(option.rawValue) = \(state.rawValue))"], database: database, notes: notes)
    }

    // MARK: Geo-replication and copies

    /// The database’s geo-replication links, read in the database. Failover groups are set up in Azure and only their
    /// links show here.
    public static func geoReplicationLinks(of database: String, session: any SQLServerSession) async throws -> [SQLServerGeoReplicationLink] {
        try Admin.require(unavailableReason(server: session.server))
        return try await Admin.rows(SQLServerAzureStatements.geoReplicationQuery, in: database, session: session)
            .compactMap(SQLServerAzureStatements.link(from:))
    }

    /// `ALTER DATABASE … ADD SECONDARY ON SERVER …` in `master` of the primary’s server: a readable (or not) copy kept in
    /// step on another logical server.
    public static func addSecondary(of database: String, onServer partner: String, allowsConnections: Bool = true,
                                    serviceObjective: String? = nil) -> SQLServerAdminChange {
        var options = ["ALLOW_CONNECTIONS = " + (allowsConnections ? "ALL" : "NO")]
        if let serviceObjective, SQLServerDatabasePropertyStatements.isKeyword(serviceObjective) { options.append("SERVICE_OBJECTIVE = '\(serviceObjective)'") }
        let server = SQLServerAzureStatements.shortServerName(partner)
        return SQLServerAdminChange(
            batches: ["ALTER DATABASE \(Admin.quote(database)) ADD SECONDARY ON SERVER \(Admin.quote(server)) WITH (" + options.joined(separator: ", ") + ")"],
            database: "master", notes: ["Seeding the secondary runs in the background; the login needs dbmanager on both servers."])
    }

    public static func removeSecondary(of database: String, onServer partner: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) REMOVE SECONDARY ON SERVER \(Admin.quote(SQLServerAzureStatements.shortServerName(partner)))"],
                             database: "master", notes: ["The secondary stays, as a database of its own that no longer follows the primary."])
    }

    /// `ALTER DATABASE … FAILOVER` (planned, no data lost), or `FORCE_FAILOVER_ALLOW_DATA_LOSS`, run in `master` of the
    /// secondary’s server.
    public static func failover(of database: String, allowingDataLoss: Bool = false) -> SQLServerAdminChange {
        let verb = allowingDataLoss ? "FORCE_FAILOVER_ALLOW_DATA_LOSS" : "FAILOVER"
        var notes = ["Run this connected to the secondary’s server: its copy becomes the primary."]
        if allowingDataLoss { notes.append("Changes the old primary hadn’t sent yet are lost.") }
        return SQLServerAdminChange(batches: ["ALTER DATABASE \(Admin.quote(database)) \(verb)"], database: "master", notes: notes)
    }

    /// `CREATE DATABASE … AS COPY OF …` in `master` of this server: a transactionally consistent copy of a database
    /// here or on another server, made in the background (`databaseCopies` follows it).
    public static func copyDatabase(_ source: String, fromServer sourceServer: String? = nil, as copy: String,
                                    serviceObjective: String? = nil) -> SQLServerAdminChange {
        var from = Admin.quote(source)
        if let sourceServer, !sourceServer.isEmpty { from = Admin.quote(SQLServerAzureStatements.shortServerName(sourceServer)) + "." + from }
        var statement = "CREATE DATABASE \(Admin.quote(copy)) AS COPY OF \(from)"
        if let serviceObjective, SQLServerDatabasePropertyStatements.isKeyword(serviceObjective) { statement += " (SERVICE_OBJECTIVE = '\(serviceObjective)')" }
        return SQLServerAdminChange(batches: [statement], database: "master",
                                    notes: ["The copy is made in the background; the login needs dbmanager here and db_owner on the source."])
    }

    /// The copies being made on this server, read in `master`.
    public static func databaseCopies(session: any SQLServerSession) async throws -> [SQLServerDatabaseCopy] {
        try Admin.require(unavailableReason(server: session.server))
        return try await Admin.rows(SQLServerAzureStatements.copiesQuery, in: "master", session: session).compactMap(SQLServerAzureStatements.copy(from:))
    }
}
