import Foundation

// MARK: Server facts

/// What a server is: the General page of its properties, read-only.
public struct SQLServerServerOverview: Hashable, Sendable {
    public var name: String
    public var instanceName: String?
    /// “SQL Server 2022”, “Azure SQL Database”.
    public var product: String
    public var edition: String
    public var version: String
    public var productLevel: String
    public var updateLevel: String?
    /// The host’s operating system: “Windows” or “Linux”, its distribution and release; nil on Azure SQL Database.
    public var platform: String?
    public var distribution: String?
    public var release: String?
    /// The default language of the server’s sessions (`@@LANGUAGE`): “us_english”.
    public var language: String?
    public var memoryMB: Int64?
    public var processors: Int?
    public var collation: String
    public var isClustered: Bool
    /// Always On availability groups are turned on.
    public var isHadrEnabled: Bool
    /// In-memory OLTP is available.
    public var isXTPSupported: Bool
    public var isPolyBaseInstalled: Bool
    /// Only Windows sign-ins are accepted (no SQL logins).
    public var isIntegratedSecurityOnly: Bool
    /// Where new databases’ files and backups go by default; the backup folder from SQL Server 2019.
    public var defaultDataPath: String?
    public var defaultLogPath: String?
    public var defaultBackupPath: String?
    /// The error log file.
    public var errorLogPath: String?
    public var startTime: Date?

    public init(name: String, instanceName: String? = nil, product: String = "", edition: String = "", version: String = "", productLevel: String = "",
                updateLevel: String? = nil, platform: String? = nil, distribution: String? = nil, release: String? = nil, language: String? = nil,
                memoryMB: Int64? = nil, processors: Int? = nil, collation: String = "", isClustered: Bool = false, isHadrEnabled: Bool = false,
                isXTPSupported: Bool = false, isPolyBaseInstalled: Bool = false, isIntegratedSecurityOnly: Bool = false, defaultDataPath: String? = nil,
                defaultLogPath: String? = nil, defaultBackupPath: String? = nil, errorLogPath: String? = nil, startTime: Date? = nil) {
        self.name = name
        self.instanceName = instanceName
        self.product = product
        self.edition = edition
        self.version = version
        self.productLevel = productLevel
        self.updateLevel = updateLevel
        self.platform = platform
        self.distribution = distribution
        self.release = release
        self.language = language
        self.memoryMB = memoryMB
        self.processors = processors
        self.collation = collation
        self.isClustered = isClustered
        self.isHadrEnabled = isHadrEnabled
        self.isXTPSupported = isXTPSupported
        self.isPolyBaseInstalled = isPolyBaseInstalled
        self.isIntegratedSecurityOnly = isIntegratedSecurityOnly
        self.defaultDataPath = defaultDataPath
        self.defaultLogPath = defaultLogPath
        self.defaultBackupPath = defaultBackupPath
        self.errorLogPath = errorLogPath
        self.startTime = startTime
    }
}

// MARK: Settings

/// The pages of a server’s properties that settings are shown on.
public enum SQLServerServerPropertiesPage: String, Hashable, Sendable, Codable, CaseIterable {
    case memory
    case processors
    case security
    case connections
    case databaseSettings
    case advanced

    /// The page’s title: “Database Settings”.
    public var displayName: String {
        switch self {
        case .memory: "Memory"
        case .processors: "Processors"
        case .security: "Security"
        case .connections: "Connections"
        case .databaseSettings: "Database Settings"
        case .advanced: "Advanced"
        }
    }
}

/// A server setting (`sys.configurations`, changed with `sp_configure`): its configured and running values, whether
/// a change needs a restart, and SQL Server’s default.
public struct SQLServerConfigurationOption: Hashable, Sendable, Identifiable {
    public var configurationID: Int
    /// SQL Server’s name for it: “max server memory (MB)”.
    public var name: String
    /// The configured value, and the one the server runs with now.
    public var value: Int64
    public var valueInUse: Int64
    public var minimum: Int64
    public var maximum: Int64
    /// It takes effect with RECONFIGURE; otherwise only when SQL Server restarts.
    public var isDynamic: Bool
    /// Shown only with “show advanced options” on.
    public var isAdvanced: Bool
    /// The server’s own description.
    public var description: String
    /// SQL Server’s documented default; nil when PuggleDB doesn’t know it.
    public var defaultValue: Int64?
    /// The properties page that shows it; nil for settings only the full list shows.
    public var page: SQLServerServerPropertiesPage?
    /// The page’s words for it: “Maximum server memory (MB)”; nil when there are none.
    public var label: String?

    public var id: Int { configurationID }

    /// Configured differently from what runs, and only a restart applies it: a “restart needed” badge.
    public var needsRestart: Bool { !isApplied && !isDynamic }
    /// Configured differently from what runs, and RECONFIGURE (which a change from PuggleDB always runs) applies it.
    public var needsReconfigure: Bool { !isApplied && isDynamic }

    /// What runs is what’s configured, as SQL Server reports them. `min server memory (MB)` set below 16 runs at 16,
    /// the least SQL Server takes, so 0 configured and 16 in use isn’t a change waiting.
    public var isApplied: Bool {
        if value == valueInUse { return true }
        return name.lowercased() == "min server memory (mb)" && value < 16 && valueInUse == 16
    }
    /// Set to SQL Server’s default (true when the default isn’t known).
    public var isDefault: Bool { defaultValue.map { $0 == value } ?? true }

    public init(configurationID: Int, name: String, value: Int64, valueInUse: Int64, minimum: Int64 = 0, maximum: Int64 = Int64(Int32.max),
                isDynamic: Bool = true, isAdvanced: Bool = false, description: String = "", defaultValue: Int64? = nil,
                page: SQLServerServerPropertiesPage? = nil, label: String? = nil) {
        self.configurationID = configurationID
        self.name = name
        self.value = value
        self.valueInUse = valueInUse
        self.minimum = minimum
        self.maximum = maximum
        self.isDynamic = isDynamic
        self.isAdvanced = isAdvanced
        self.description = description
        self.defaultValue = defaultValue
        self.page = page
        self.label = label
    }
}

/// How SQL Server lets people sign in.
public enum SQLServerAuthenticationMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Windows sign-ins only.
    case windowsOnly
    /// SQL logins as well as Windows sign-ins.
    case mixed
}

/// Which sign-ins SQL Server writes to its error log.
public enum SQLServerLoginAuditing: Int, Hashable, Sendable, Codable, CaseIterable {
    case none = 0
    case successfulOnly = 1
    case failedOnly = 2
    case both = 3

    /// What the Security page says: “Failed logins only”.
    public var displayName: String {
        switch self {
        case .none: "None"
        case .successfulOnly: "Successful logins only"
        case .failedOnly: "Failed logins only"
        case .both: "Both failed and successful logins"
        }
    }
}

/// The server’s sign-in settings, which SQL Server keeps outside `sys.configurations` (in the registry on Windows).
public struct SQLServerServerSecuritySettings: Hashable, Sendable {
    public var authenticationMode: SQLServerAuthenticationMode
    /// Nil when the server doesn’t say (the registry can’t be read: not a sysadmin, or not Windows).
    public var loginAuditing: SQLServerLoginAuditing?

    public init(authenticationMode: SQLServerAuthenticationMode, loginAuditing: SQLServerLoginAuditing? = nil) {
        self.authenticationMode = authenticationMode
        self.loginAuditing = loginAuditing
    }
}

// MARK: Reading and writing

/// Server properties: the overview, `sys.configurations` with what PuggleDB knows of each setting, and the
/// statements that change them.
enum SQLServerServerPropertyStatements {
    typealias Admin = SQLServerServerAdmin

    static func overviewQuery(server: SQLServerServerInfo) -> String {
        let properties = """
            CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) AS server_name, CONVERT(nvarchar(128), SERVERPROPERTY('InstanceName')) AS instance_name,
                   CONVERT(nvarchar(128), SERVERPROPERTY('Edition')) AS edition, CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')) AS product_version,
                   CONVERT(nvarchar(128), SERVERPROPERTY('ProductLevel')) AS product_level,
                   CONVERT(nvarchar(128), SERVERPROPERTY('ProductUpdateLevel')) AS update_level, CONVERT(nvarchar(128), SERVERPROPERTY('Collation')) AS collation,
                   CONVERT(int, SERVERPROPERTY('IsClustered')) AS is_clustered, CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS is_hadr_enabled,
                   CONVERT(int, SERVERPROPERTY('IsXTPSupported')) AS is_xtp_supported, CONVERT(int, SERVERPROPERTY('IsPolyBaseInstalled')) AS is_polybase_installed,
                   CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly')) AS is_integrated_security_only, @@LANGUAGE AS language_name
            """
        if server.isAzureSQLDatabase { return "SELECT " + properties }
        return """
            SELECT \(properties),
                   CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultDataPath')) AS default_data_path,
                   CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultLogPath')) AS default_log_path,
                   CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultBackupPath')) AS default_backup_path,
                   CONVERT(nvarchar(260), SERVERPROPERTY('ErrorLogFileName')) AS error_log_path,
                   si.cpu_count, si.physical_memory_kb / 1024 AS memory_mb, \(Admin.utcText(local: "si.sqlserver_start_time")) AS start_time,
                   hi.host_platform, hi.host_distribution, hi.host_release
            FROM sys.dm_os_sys_info AS si
            CROSS JOIN sys.dm_os_host_info AS hi
            """
    }

    static func overview(from row: Admin.Row, server: SQLServerServerInfo) -> SQLServerServerOverview {
        SQLServerServerOverview(
            name: row.string("server_name"), instanceName: row.text("instance_name"), product: Admin.productName(server), edition: row.string("edition"),
            version: row.string("product_version"), productLevel: row.string("product_level"), updateLevel: row.text("update_level"),
            platform: row.trimmed("host_platform"), distribution: row.trimmed("host_distribution"), release: row.trimmed("host_release"),
            language: row.text("language_name"), memoryMB: row.int64("memory_mb"), processors: row.int("cpu_count"), collation: row.string("collation"),
            isClustered: row.flag("is_clustered"), isHadrEnabled: row.flag("is_hadr_enabled"), isXTPSupported: row.flag("is_xtp_supported"),
            isPolyBaseInstalled: row.flag("is_polybase_installed"), isIntegratedSecurityOnly: row.flag("is_integrated_security_only"),
            defaultDataPath: row.text("default_data_path"), defaultLogPath: row.text("default_log_path"), defaultBackupPath: row.text("default_backup_path"),
            errorLogPath: row.text("error_log_path"), startTime: row.date("start_time"))
    }

    static let configurationsQuery = """
        SELECT configuration_id, name, CONVERT(bigint, value) AS value, CONVERT(bigint, value_in_use) AS value_in_use, CONVERT(bigint, minimum) AS minimum,
               CONVERT(bigint, maximum) AS maximum, CONVERT(int, is_dynamic) AS is_dynamic, CONVERT(int, is_advanced) AS is_advanced,
               CONVERT(nvarchar(255), description) AS description
        FROM sys.configurations
        ORDER BY name
        """

    static func option(from row: Admin.Row) throws -> SQLServerConfigurationOption {
        let name = try row.required("name")
        let known = knownSettings[name.lowercased()]
        return SQLServerConfigurationOption(
            configurationID: row.int("configuration_id") ?? 0, name: name, value: row.int64("value") ?? 0, valueInUse: row.int64("value_in_use") ?? 0,
            minimum: row.int64("minimum") ?? 0, maximum: row.int64("maximum") ?? Int64(Int32.max), isDynamic: row.flag("is_dynamic"),
            isAdvanced: row.flag("is_advanced"), description: row.string("description"), defaultValue: known?.defaultValue, page: known?.page,
            label: known?.label)
    }

    /// What PuggleDB knows of a setting: SQL Server’s default, and the page and words its properties show it with.
    struct KnownSetting {
        var defaultValue: Int64?
        var page: SQLServerServerPropertiesPage?
        var label: String?
    }

    /// SQL Server’s documented defaults, by setting name in lower case, with the page and label of those its
    /// properties show.
    static let knownSettings: [String: KnownSetting] = {
        var map: [String: KnownSetting] = [:]
        func add(_ name: String, _ value: Int64?, _ page: SQLServerServerPropertiesPage? = nil, _ label: String? = nil) {
            map[name.lowercased()] = KnownSetting(defaultValue: value, page: page, label: label)
        }
        add("min server memory (MB)", 0, .memory, "Minimum server memory (MB)")
        add("max server memory (MB)", 2_147_483_647, .memory, "Maximum server memory (MB)")
        add("index create memory (KB)", 0, .memory, "Index creation memory (KB, 0 = dynamic)")
        add("min memory per query (KB)", 1024, .memory, "Minimum memory per query (KB)")
        add("affinity mask", 0, .processors, "Processor affinity")
        add("affinity I/O mask", 0, .processors, "I/O affinity")
        add("affinity64 mask", 0, .processors, "Processor affinity (processors 33–64)")
        add("affinity64 I/O mask", 0, .processors, "I/O affinity (processors 33–64)")
        add("max worker threads", 0, .processors, "Maximum worker threads (0 = automatic)")
        add("common criteria compliance enabled", 0, .security, "Common Criteria compliance")
        add("c2 audit mode", 0, .security, "C2 audit tracing")
        add("cross db ownership chaining", 0, .security, "Cross-database ownership chaining")
        add("user connections", 0, .connections, "Maximum concurrent connections (0 = unlimited)")
        add("query governor cost limit", 0, .connections, "Query governor cost limit (0 = none)")
        add("user options", 0, .connections, "Default connection options")
        add("remote access", 1, .connections, "Allow remote connections to this server")
        add("remote query timeout (s)", 600, .connections, "Remote query timeout (seconds, 0 = none)")
        add("remote proc trans", 0, .connections, "Require distributed transactions for server-to-server calls")
        add("fill factor (%)", 0, .databaseSettings, "Default index fill factor")
        add("media retention", 0, .databaseSettings, "Default backup media retention (days)")
        add("backup compression default", 0, .databaseSettings, "Compress backups")
        add("backup checksum default", 0, .databaseSettings, "Backup checksums")
        add("recovery interval (min)", 0, .databaseSettings, "Recovery interval (minutes)")
        add("contained database authentication", 0, .advanced, "Contained databases")
        add("filestream access level", 0, .advanced, "FILESTREAM access level")
        add("nested triggers", 1, .advanced, "Allow triggers to fire others")
        add("blocked process threshold (s)", 0, .advanced, "Blocked process threshold (seconds)")
        add("priority boost", 0, .advanced, "Boost SQL Server priority")
        add("cursor threshold", -1, .advanced, "Cursor threshold")
        add("default full-text language", 1033, .advanced, "Default full-text language")
        add("default language", 0, .advanced, "Default language")
        add("max text repl size (B)", 65_536, .advanced, "Maximum text replication size (bytes)")
        add("optimize for ad hoc workloads", 0, .advanced, "Optimize for ad hoc workloads")
        add("scan for startup procs", 0, .advanced, "Scan for startup procedures")
        add("two digit year cutoff", 2049, .advanced, "Two-digit year cutoff")
        add("lightweight pooling", 0, .advanced, "Use Windows fibers (lightweight pooling)")
        add("network packet size (B)", 4096, .advanced, "Network packet size (bytes)")
        add("remote login timeout (s)", 10, .advanced, "Remote login timeout (seconds)")
        add("cost threshold for parallelism", 5, .advanced, "Cost threshold for parallelism")
        add("locks", 0, .advanced, "Locks (0 = dynamic)")
        add("max degree of parallelism", 0, .advanced, "Maximum degree of parallelism (0 = all processors)")
        add("query wait (s)", -1, .advanced, "Query wait (seconds, -1 = automatic)")
        for (name, value) in [("access check cache bucket count", 0), ("access check cache quota", 0), ("ad hoc distributed queries", 0), ("Agent XPs", 0),
                              ("allow filesystem enumeration", 1), ("allow polybase export", 0), ("allow updates", 0), ("automatic soft-NUMA disabled", 0),
                              ("backup compression algorithm", 0), ("clr enabled", 0), ("clr strict security", 1), ("column encryption enclave type", 0),
                              ("Database Mail XPs", 0), ("default trace enabled", 1), ("disallow results from triggers", 0), ("EKM provider enabled", 0),
                              ("external scripts enabled", 0), ("ft crawl bandwidth (max)", 100), ("ft crawl bandwidth (min)", 0),
                              ("ft notify bandwidth (max)", 100), ("ft notify bandwidth (min)", 0), ("hadoop connectivity", 0),
                              ("in-doubt xact resolution", 0), ("max full-text crawl range", 4), ("Ole Automation Procedures", 0), ("open objects", 0),
                              ("PH timeout (s)", 60), ("polybase enabled", 0), ("polybase network encryption", 1), ("precompute rank", 0),
                              ("remote admin connections", 0), ("remote data archive", 0), ("Replication XPs", 0), ("server trigger recursion", 1),
                              ("set working set size", 0), ("show advanced options", 0), ("SMO and DMO XPs", 1), ("tempdb metadata memory-optimized", 0),
                              ("transform noise words", 0), ("xp_cmdshell", 0)] as [(String, Int64)] {
            add(name, value)
        }
        return map
    }()

    // MARK: Changing settings

    static func problems(_ values: [String: Int64], options: [SQLServerConfigurationOption], server: SQLServerServerInfo) -> [String] {
        if server.isAzureSQLDatabase { return [noServerSettings] }
        var problems: [String] = []
        for (name, value) in values.sorted(by: { $0.key < $1.key }) {
            guard let option = options.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                problems.append("This server has no setting named “\(name)”.")
                continue
            }
            if value < option.minimum || value > option.maximum {
                problems.append("“\(option.name)” takes a value from \(option.minimum) to \(option.maximum).")
            }
        }
        return problems
    }

    static let noServerSettings = "Azure SQL Database has no server settings; its databases have database scoped configuration instead."

    /// `sp_configure` for each changed setting, then RECONFIGURE (WITH OVERRIDE when asked, for values outside the
    /// recommended range). Advanced settings need “show advanced options” on, so it’s turned on first and back off
    /// afterwards when it was off. Settings that aren’t dynamic take effect when SQL Server restarts; the notes say
    /// which.
    static func configure(_ values: [String: Int64], options: [SQLServerConfigurationOption], override: Bool) -> SQLServerAdminChange {
        var changes: [(option: SQLServerConfigurationOption, value: Int64)] = []
        for (name, value) in values {
            guard let option = options.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }), option.value != value else { continue }
            changes.append((option, value))
        }
        changes.sort { $0.option.name.lowercased() < $1.option.name.lowercased() }
        guard !changes.isEmpty else { return SQLServerAdminChange(database: "master") }
        let showAdvanced = options.first { $0.name == "show advanced options" }
        let showsAdvanced = (showAdvanced?.valueInUse ?? 0) == 1 || changes.contains { $0.option.name == "show advanced options" && $0.value == 1 }
        let needsAdvanced = changes.contains { $0.option.isAdvanced } && !showsAdvanced
        let reconfigure = override ? "RECONFIGURE WITH OVERRIDE" : "RECONFIGURE"
        var batches: [String] = []
        if needsAdvanced { batches.append("EXEC sys.sp_configure N'show advanced options', 1;\nRECONFIGURE") }
        batches.append(changes.map { "EXEC sys.sp_configure \(Admin.literal($0.option.name)), \($0.value);" }.joined(separator: "\n") + "\n" + reconfigure)
        if needsAdvanced { batches.append("EXEC sys.sp_configure N'show advanced options', 0;\nRECONFIGURE") }
        let notes = changes.filter { !$0.option.isDynamic }.map { "SQL Server applies “\($0.option.name)” when it restarts." }
        return SQLServerAdminChange(batches: batches, database: "master", notes: notes)
    }

    // MARK: Sign-in settings

    static let registryKey = "Software\\Microsoft\\MSSQLServer\\MSSQLServer"

    static let auditLevelQuery = """
        EXEC master.sys.xp_instance_regread N'HKEY_LOCAL_MACHINE', N'\(registryKey)', N'AuditLevel'
        """

    /// Why sign-in settings can’t be changed with T-SQL here, or nil.
    static func registryUnavailableReason(server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase { return "Azure SQL Database always takes SQL logins and Microsoft Entra ID; it has no sign-in settings to change." }
        if server.isManagedInstance { return "Azure SQL Managed Instance’s sign-in settings are set in Azure." }
        if server.hostPlatform.lowercased() != "windows" {
            return "On Linux, SQL Server keeps its sign-in settings in its configuration file on the server, so they can’t be changed with T-SQL."
        }
        return nil
    }

    static func setAuthenticationMode(_ mode: SQLServerAuthenticationMode) -> SQLServerAdminChange {
        let value = mode == .mixed ? 2 : 1
        var notes = ["SQL Server applies the new sign-in mode when it restarts."]
        if mode == .mixed { notes.append("The sa login isn’t turned on by this; enable it and give it a strong password if it’s needed.") }
        return SQLServerAdminChange(batches: ["EXEC master.sys.xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'\(registryKey)', N'LoginMode', REG_DWORD, \(value)"],
                                    database: "master", notes: notes)
    }

    static func setLoginAuditing(_ auditing: SQLServerLoginAuditing) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["EXEC master.sys.xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'\(registryKey)', N'AuditLevel', REG_DWORD, \(auditing.rawValue)"],
                             database: "master", notes: ["SQL Server applies the new login auditing when it restarts."])
    }
}

/// Server properties: what the server is, its settings with restart badges, and its sign-in settings. Changes come
/// back as `SQLServerAdminChange`s.
public enum SQLServerServerProperties {
    typealias Admin = SQLServerServerAdmin

    /// The server’s identity, platform, memory, processors, collation, features and default folders.
    public static func overview(session: any SQLServerSession) async throws -> SQLServerServerOverview {
        let rows = try await Admin.rows(SQLServerServerPropertyStatements.overviewQuery(server: session.server), in: session.defaultDatabase, session: session,
                                        refusal: Admin.stateRefusal("Reading the server’s properties", server: session.server))
        guard let row = rows.first else { throw DatabaseError.invalidReply(InvalidReplyError(field: "SERVERPROPERTY")) }
        return SQLServerServerPropertyStatements.overview(from: row, server: session.server)
    }

    /// Every setting in `sys.configurations`, advanced ones included, in name order, with SQL Server’s default and the
    /// page that shows it. Azure SQL Database has none (its databases have database scoped configuration instead).
    public static func configurationOptions(session: any SQLServerSession) async throws -> [SQLServerConfigurationOption] {
        try Admin.require(session.server.isAzureSQLDatabase ? SQLServerServerPropertyStatements.noServerSettings : nil)
        let rows = try await Admin.rows(SQLServerServerPropertyStatements.configurationsQuery, in: session.defaultDatabase, session: session)
        return try rows.map(SQLServerServerPropertyStatements.option(from:))
    }

    /// What’s wrong with new setting values, each in a sentence: an unknown setting, a value out of its range.
    public static func configurationProblems(_ values: [String: Int64], options: [SQLServerConfigurationOption], server: SQLServerServerInfo) -> [String] {
        SQLServerServerPropertyStatements.problems(values, options: options, server: server)
    }

    /// `sp_configure` for each setting whose value changes (by name, without regard to case), then RECONFIGURE (WITH
    /// OVERRIDE when `override`), with “show advanced options” turned on around advanced ones when it’s off. Notes name
    /// the settings that wait for a restart. Changing settings needs ALTER SETTINGS (sysadmin or serveradmin).
    public static func configure(_ values: [String: Int64], options: [SQLServerConfigurationOption], override: Bool = false) -> SQLServerAdminChange {
        SQLServerServerPropertyStatements.configure(values, options: options, override: override)
    }

    /// How the server lets people sign in, and which sign-ins it logs. Login auditing comes from the registry, which
    /// only a sysadmin on Windows can read; elsewhere it’s nil.
    public static func securitySettings(session: any SQLServerSession) async throws -> SQLServerServerSecuritySettings {
        let overview = try await Admin.rows("SELECT CONVERT(int, SERVERPROPERTY('IsIntegratedSecurityOnly')) AS windows_only", in: session.defaultDatabase,
                                            session: session)
        let mode: SQLServerAuthenticationMode = overview.first?.flag("windows_only") == true ? .windowsOnly : .mixed
        guard SQLServerServerPropertyStatements.registryUnavailableReason(server: session.server) == nil, !session.isReadOnly else {
            return SQLServerServerSecuritySettings(authenticationMode: mode)
        }
        let auditing = try? await Admin.rows(SQLServerServerPropertyStatements.auditLevelQuery, in: session.defaultDatabase, session: session)
        let level = auditing?.first.flatMap { $0.int("Data") ?? $0.int("data") }
        return SQLServerServerSecuritySettings(authenticationMode: mode, loginAuditing: level.flatMap(SQLServerLoginAuditing.init(rawValue:)))
    }

    /// Why the sign-in settings can’t be changed with T-SQL here (Azure, or Linux, which keeps them in a file), or nil.
    public static func securitySettingsUnavailableReason(server: SQLServerServerInfo) -> String? {
        SQLServerServerPropertyStatements.registryUnavailableReason(server: server)
    }

    /// Writes the sign-in mode to the registry (sysadmin, Windows only); SQL Server applies it when it restarts.
    public static func setAuthenticationMode(_ mode: SQLServerAuthenticationMode) -> SQLServerAdminChange {
        SQLServerServerPropertyStatements.setAuthenticationMode(mode)
    }

    /// Writes login auditing to the registry (sysadmin, Windows only); SQL Server applies it when it restarts.
    public static func setLoginAuditing(_ auditing: SQLServerLoginAuditing) -> SQLServerAdminChange {
        SQLServerServerPropertyStatements.setLoginAuditing(auditing)
    }
}
