import Foundation

// MARK: Options

/// The groups the Options page shows a database’s settings in.
public enum SQLServerDatabaseOptionGroup: String, Hashable, Sendable, Codable, CaseIterable {
    case general
    case automatic
    case containment
    case cursor
    case miscellaneous
    case recovery
    case serviceBroker
    case state

    public var displayName: String {
        switch self {
        case .general: "General"
        case .automatic: "Automatic"
        case .containment: "Containment"
        case .cursor: "Cursor"
        case .miscellaneous: "Miscellaneous"
        case .recovery: "Recovery"
        case .serviceBroker: "Service Broker"
        case .state: "State"
        }
    }
}

/// A database setting ALTER DATABASE changes, with how it reads and how it’s written.
public enum SQLServerDatabaseOption: String, Hashable, Sendable, Codable, CaseIterable {
    case collation
    case recoveryModel
    case compatibilityLevel
    case containment
    case autoClose
    case autoCreateStatistics
    case autoCreateStatisticsIncremental
    case autoShrink
    case autoUpdateStatistics
    case autoUpdateStatisticsAsync
    case defaultFullTextLanguage
    case defaultLanguage
    case nestedTriggers
    case transformNoiseWords
    case twoDigitYearCutoff
    case cursorCloseOnCommit
    case defaultCursor
    case acceleratedDatabaseRecovery
    case allowSnapshotIsolation
    case ansiNullDefault
    case ansiNulls
    case ansiPadding
    case ansiWarnings
    case arithAbort
    case concatNullYieldsNull
    case crossDatabaseOwnershipChaining
    case dateCorrelationOptimization
    case delayedDurability
    case readCommittedSnapshot
    case numericRoundAbort
    case parameterization
    case quotedIdentifier
    case recursiveTriggers
    case trustworthy
    case isLedger
    case pageVerify
    case targetRecoveryTime
    case brokerEnabled
    case honorBrokerPriority
    case readOnly
    case encryption
    case restrictAccess

    /// What the Options page calls it.
    public var displayName: String {
        switch self {
        case .collation: "Collation"
        case .recoveryModel: "Recovery model"
        case .compatibilityLevel: "Compatibility level"
        case .containment: "Containment type"
        case .autoClose: "Auto close"
        case .autoCreateStatistics: "Auto create statistics"
        case .autoCreateStatisticsIncremental: "Auto create incremental statistics"
        case .autoShrink: "Auto shrink"
        case .autoUpdateStatistics: "Auto update statistics"
        case .autoUpdateStatisticsAsync: "Auto update statistics asynchronously"
        case .defaultFullTextLanguage: "Default full-text language"
        case .defaultLanguage: "Default language"
        case .nestedTriggers: "Nested triggers"
        case .transformNoiseWords: "Transform noise words"
        case .twoDigitYearCutoff: "Two-digit year cutoff"
        case .cursorCloseOnCommit: "Close cursors on commit"
        case .defaultCursor: "Default cursor"
        case .acceleratedDatabaseRecovery: "Accelerated database recovery"
        case .allowSnapshotIsolation: "Allow snapshot isolation"
        case .ansiNullDefault: "ANSI NULL default"
        case .ansiNulls: "ANSI NULLS"
        case .ansiPadding: "ANSI padding"
        case .ansiWarnings: "ANSI warnings"
        case .arithAbort: "Arithmetic abort"
        case .concatNullYieldsNull: "Concatenating NULL yields NULL"
        case .crossDatabaseOwnershipChaining: "Cross-database ownership chaining"
        case .dateCorrelationOptimization: "Date correlation optimization"
        case .delayedDurability: "Delayed durability"
        case .readCommittedSnapshot: "Read committed snapshot"
        case .numericRoundAbort: "Numeric round-abort"
        case .parameterization: "Parameterization"
        case .quotedIdentifier: "Quoted identifiers"
        case .recursiveTriggers: "Recursive triggers"
        case .trustworthy: "Trustworthy"
        case .isLedger: "Ledger database"
        case .pageVerify: "Page verify"
        case .targetRecoveryTime: "Target recovery time (seconds)"
        case .brokerEnabled: "Service Broker"
        case .honorBrokerPriority: "Honor broker priority"
        case .readOnly: "Read-only"
        case .encryption: "Encryption"
        case .restrictAccess: "Restrict access"
        }
    }

    public var group: SQLServerDatabaseOptionGroup {
        switch self {
        case .collation, .recoveryModel, .compatibilityLevel, .containment: .general
        case .autoClose, .autoCreateStatistics, .autoCreateStatisticsIncremental, .autoShrink, .autoUpdateStatistics, .autoUpdateStatisticsAsync: .automatic
        case .defaultFullTextLanguage, .defaultLanguage, .nestedTriggers, .transformNoiseWords, .twoDigitYearCutoff: .containment
        case .cursorCloseOnCommit, .defaultCursor: .cursor
        case .acceleratedDatabaseRecovery, .allowSnapshotIsolation, .ansiNullDefault, .ansiNulls, .ansiPadding, .ansiWarnings, .arithAbort, .concatNullYieldsNull,
             .crossDatabaseOwnershipChaining, .dateCorrelationOptimization, .delayedDurability, .readCommittedSnapshot, .numericRoundAbort, .parameterization,
             .quotedIdentifier, .recursiveTriggers, .trustworthy, .isLedger:
            .miscellaneous
        case .pageVerify, .targetRecoveryTime: .recovery
        case .brokerEnabled, .honorBrokerPriority: .serviceBroker
        case .readOnly, .encryption, .restrictAccess: .state
        }
    }

    /// The values it takes, as T-SQL writes them; empty for a number (or, for collation and language, a name).
    public var choices: [String] {
        switch self {
        case .recoveryModel: ["FULL", "BULK_LOGGED", "SIMPLE"]
        case .containment: ["NONE", "PARTIAL"]
        case .defaultCursor: ["LOCAL", "GLOBAL"]
        case .delayedDurability: ["DISABLED", "ALLOWED", "FORCED"]
        case .parameterization: ["SIMPLE", "FORCED"]
        case .pageVerify: ["CHECKSUM", "TORN_PAGE_DETECTION", "NONE"]
        case .restrictAccess: ["MULTI_USER", "RESTRICTED_USER", "SINGLE_USER"]
        case .compatibilityLevel, .defaultFullTextLanguage, .twoDigitYearCutoff, .targetRecoveryTime, .collation, .defaultLanguage: []
        default: ["ON", "OFF"]
        }
    }

    /// The change needs the database to itself: others are disconnected by a termination clause, or it waits.
    public var needsExclusiveAccess: Bool {
        switch self {
        case .readCommittedSnapshot, .brokerEnabled, .readOnly, .restrictAccess, .collation: true
        default: false
        }
    }

    /// Only a contained database (CONTAINMENT = PARTIAL) has it.
    public var needsContainment: Bool { group == .containment }
}

/// How a change that needs the database to itself treats other connections.
public enum SQLServerTermination: Hashable, Sendable {
    /// Disconnects them now, rolling back their transactions (WITH ROLLBACK IMMEDIATE).
    case rollbackImmediate
    /// Gives them this many seconds, then disconnects them (WITH ROLLBACK AFTER n SECONDS).
    case rollbackAfter(seconds: Int)
    /// Fails at once if anyone else is connected (WITH NO_WAIT).
    case noWait

    /// The clause: ` WITH ROLLBACK IMMEDIATE`.
    var clause: String {
        switch self {
        case .rollbackImmediate: " WITH ROLLBACK IMMEDIATE"
        case .rollbackAfter(let seconds): " WITH ROLLBACK AFTER \(max(seconds, 0)) SECONDS"
        case .noWait: " WITH NO_WAIT"
        }
    }
}

/// One database setting as it stands: its value, the values it takes, and why it can’t be changed here, if it can’t.
public struct SQLServerDatabaseOptionValue: Hashable, Sendable, Identifiable {
    public var option: SQLServerDatabaseOption
    /// As T-SQL writes it: “ON”, “FULL”, “160”, “CHECKSUM”, “60”.
    public var value: String
    /// The values it takes on this server; empty for a number or a name.
    public var choices: [String]
    /// The sentence that says why it can’t be changed here (the platform, the version, containment); nil when it can.
    public var unavailableReason: String?

    public var id: String { option.rawValue }

    public init(option: SQLServerDatabaseOption, value: String, choices: [String]? = nil, unavailableReason: String? = nil) {
        self.option = option
        self.value = value
        self.choices = choices ?? option.choices
        self.unavailableReason = unavailableReason
    }
}

/// A database’s properties: the General page’s facts and every setting the Options page shows.
public struct SQLServerDatabaseProperties: Hashable, Sendable {
    public var name: String
    public var databaseID: Int
    /// “ONLINE”, “OFFLINE”, “RESTORING”…
    public var state: String
    public var owner: String?
    public var created: Date?
    public var collation: String?
    /// Megabytes allocated to its files, and how many of them are free; nil when the database can’t be opened.
    public var sizeMB: Double?
    public var spaceAvailableMB: Double?
    /// Its users (SQL Server’s own aside); nil when it can’t be opened.
    public var userCount: Int?
    /// When its last full and log backups finished, from msdb; nil on Azure SQL Database, which backs up on its own.
    public var lastFullBackup: Date?
    public var lastLogBackup: Date?
    public var options: [SQLServerDatabaseOptionValue]

    public init(name: String, databaseID: Int = 0, state: String = "ONLINE", owner: String? = nil, created: Date? = nil, collation: String? = nil,
                sizeMB: Double? = nil, spaceAvailableMB: Double? = nil, userCount: Int? = nil, lastFullBackup: Date? = nil, lastLogBackup: Date? = nil,
                options: [SQLServerDatabaseOptionValue] = []) {
        self.name = name
        self.databaseID = databaseID
        self.state = state
        self.owner = owner
        self.created = created
        self.collation = collation
        self.sizeMB = sizeMB
        self.spaceAvailableMB = spaceAvailableMB
        self.userCount = userCount
        self.lastFullBackup = lastFullBackup
        self.lastLogBackup = lastLogBackup
        self.options = options
    }

    /// A setting’s value, or nil when the server didn’t report it.
    public func value(of option: SQLServerDatabaseOption) -> String? {
        options.first { $0.option == option }?.value
    }
}

/// A database scoped configuration (`sys.database_scoped_configurations`): MAXDOP, LEGACY_CARDINALITY_ESTIMATION…
public struct SQLServerScopedConfiguration: Hashable, Sendable, Identifiable {
    public var configurationID: Int
    public var name: String
    public var value: String?
    /// The value on readable secondaries; nil means the same as the primary (“PRIMARY”).
    public var valueForSecondary: String?
    public var isDefault: Bool?

    public var id: Int { configurationID }

    public init(configurationID: Int, name: String, value: String?, valueForSecondary: String? = nil, isDefault: Bool? = nil) {
        self.configurationID = configurationID
        self.name = name
        self.value = value
        self.valueForSecondary = valueForSecondary
        self.isDefault = isDefault
    }
}

/// Change tracking for a database: whether it’s on, how long changes are kept, and whether old ones are cleaned up.
public struct SQLServerChangeTracking: Hashable, Sendable {
    public enum RetentionUnit: String, Hashable, Sendable, Codable, CaseIterable {
        case days = "DAYS"
        case hours = "HOURS"
        case minutes = "MINUTES"
    }

    public var isEnabled: Bool
    public var retention: Int
    public var retentionUnit: RetentionUnit
    public var autoCleanup: Bool

    public init(isEnabled: Bool = false, retention: Int = 2, retentionUnit: RetentionUnit = .days, autoCleanup: Bool = true) {
        self.isEnabled = isEnabled
        self.retention = retention
        self.retentionUnit = retentionUnit
        self.autoCleanup = autoCleanup
    }
}

// MARK: Reading and writing

/// Database properties: reading `sys.databases` and the database’s own views, which options each server has, and the
/// statements that change them.
enum SQLServerDatabasePropertyStatements {
    typealias Admin = SQLServerServerAdmin

    /// `sys.databases`’ columns for each option, as text the options read; the newer ones only where the server has
    /// them (accelerated database recovery from 2019, ledger from 2022).
    static func optionColumns(server: SQLServerServerInfo) -> [(SQLServerDatabaseOption, String)] {
        var columns: [(SQLServerDatabaseOption, String)] = [
            (.collation, "d.collation_name"), (.recoveryModel, "d.recovery_model_desc"), (.compatibilityLevel, "CONVERT(nvarchar(10), d.compatibility_level)"),
            (.containment, "d.containment_desc"), (.autoClose, onOff("d.is_auto_close_on")), (.autoCreateStatistics, onOff("d.is_auto_create_stats_on")),
            (.autoCreateStatisticsIncremental, onOff("d.is_auto_create_stats_incremental_on")), (.autoShrink, onOff("d.is_auto_shrink_on")),
            (.autoUpdateStatistics, onOff("d.is_auto_update_stats_on")), (.autoUpdateStatisticsAsync, onOff("d.is_auto_update_stats_async_on")),
            (.defaultFullTextLanguage, "CONVERT(nvarchar(10), d.default_fulltext_language_lcid)"), (.defaultLanguage, "d.default_language_name"),
            (.nestedTriggers, onOff("d.is_nested_triggers_on")), (.transformNoiseWords, onOff("d.is_transform_noise_words_on")),
            (.twoDigitYearCutoff, "CONVERT(nvarchar(10), d.two_digit_year_cutoff)"), (.cursorCloseOnCommit, onOff("d.is_cursor_close_on_commit_on")),
            (.defaultCursor, "CASE WHEN d.is_local_cursor_default = 1 THEN N'LOCAL' ELSE N'GLOBAL' END"),
            (.allowSnapshotIsolation, "CASE WHEN d.snapshot_isolation_state IN (1, 3) THEN N'ON' ELSE N'OFF' END"),
            (.ansiNullDefault, onOff("d.is_ansi_null_default_on")), (.ansiNulls, onOff("d.is_ansi_nulls_on")), (.ansiPadding, onOff("d.is_ansi_padding_on")),
            (.ansiWarnings, onOff("d.is_ansi_warnings_on")), (.arithAbort, onOff("d.is_arithabort_on")), (.concatNullYieldsNull, onOff("d.is_concat_null_yields_null_on")),
            (.crossDatabaseOwnershipChaining, onOff("d.is_db_chaining_on")), (.dateCorrelationOptimization, onOff("d.is_date_correlation_on")),
            (.delayedDurability, "d.delayed_durability_desc"), (.readCommittedSnapshot, onOff("d.is_read_committed_snapshot_on")),
            (.numericRoundAbort, onOff("d.is_numeric_roundabort_on")),
            (.parameterization, "CASE WHEN d.is_parameterization_forced = 1 THEN N'FORCED' ELSE N'SIMPLE' END"),
            (.quotedIdentifier, onOff("d.is_quoted_identifier_on")), (.recursiveTriggers, onOff("d.is_recursive_triggers_on")),
            (.trustworthy, onOff("d.is_trustworthy_on")), (.pageVerify, "d.page_verify_option_desc"),
            (.targetRecoveryTime, "CONVERT(nvarchar(10), d.target_recovery_time_in_seconds)"), (.brokerEnabled, onOff("d.is_broker_enabled")),
            (.honorBrokerPriority, onOff("d.is_honor_broker_priority_on")), (.readOnly, onOff("d.is_read_only")), (.encryption, onOff("d.is_encrypted")),
            (.restrictAccess, "d.user_access_desc"),
        ]
        let cloud = server.engineEdition.isCloud
        if cloud || server.majorVersion >= 15 { columns.append((.acceleratedDatabaseRecovery, onOff("d.is_accelerated_database_recovery_on"))) }
        if cloud || server.majorVersion >= 16 { columns.append((.isLedger, onOff("d.is_ledger_on"))) }
        return columns
    }

    private static func onOff(_ column: String) -> String {
        "CASE WHEN \(column) = 1 THEN N'ON' ELSE N'OFF' END"
    }

    /// The database’s row in `sys.databases` with every option as text, read where the server keeps it (`master` on
    /// Azure SQL Database), with msdb’s last backups on SQL Server and Managed Instance.
    static func propertiesQuery(database: String, server: SQLServerServerInfo) -> String {
        let options = optionColumns(server: server).map { "\($0.1) AS [\($0.0.rawValue)]" }.joined(separator: ",\n       ")
        let backups = server.isAzureSQLDatabase ? "" : """
            ,
                   (SELECT \(Admin.utcText(local: "MAX(b.backup_finish_date)")) FROM msdb.dbo.backupset AS b WHERE b.database_name = d.name AND b.type = 'D') AS last_full_backup,
                   (SELECT \(Admin.utcText(local: "MAX(b.backup_finish_date)")) FROM msdb.dbo.backupset AS b WHERE b.database_name = d.name AND b.type = 'L') AS last_log_backup
            """
        return """
            SELECT d.database_id, d.name, d.state_desc, SUSER_SNAME(d.owner_sid) AS owner_name, \(Admin.utcText(local: "d.create_date")) AS create_date,
                   \(options)\(backups)
            FROM sys.databases AS d
            WHERE d.name = \(Admin.literal(database))
            """
    }

    /// Size, free space and users, read in the database itself.
    static let spaceQuery = """
        SELECT SUM(CONVERT(bigint, f.size)) / 128.0 AS size_mb,
               SUM(CONVERT(bigint, f.size) - CONVERT(bigint, ISNULL(FILEPROPERTY(f.name, 'SpaceUsed'), 0))) / 128.0 AS free_mb,
               (SELECT COUNT(*) FROM sys.database_principals WHERE type IN ('S', 'U', 'G', 'E', 'X') AND principal_id > 4 AND name NOT LIKE N'##%') AS user_count
        FROM sys.database_files AS f
        WHERE f.type IN (0, 1)
        """

    static func properties(from row: Admin.Row, server: SQLServerServerInfo) -> SQLServerDatabaseProperties {
        let containment = row.trimmed(SQLServerDatabaseOption.containment.rawValue) ?? "NONE"
        let options = optionColumns(server: server).map { option, _ -> SQLServerDatabaseOptionValue in
            let value = row.trimmed(option.rawValue) ?? ""
            return SQLServerDatabaseOptionValue(option: option, value: value, choices: choices(for: option, server: server),
                                                unavailableReason: unavailableReason(option, server: server, containment: containment))
        }
        return SQLServerDatabaseProperties(
            name: row.string("name"), databaseID: row.int("database_id") ?? 0, state: row.trimmed("state_desc") ?? "", owner: row.text("owner_name"),
            created: row.date("create_date"), collation: row.text(SQLServerDatabaseOption.collation.rawValue), lastFullBackup: row.date("last_full_backup"),
            lastLogBackup: row.date("last_log_backup"), options: options)
    }

    /// The values an option takes on this server: compatibility levels by version, the rest as T-SQL lists them.
    static func choices(for option: SQLServerDatabaseOption, server: SQLServerServerInfo) -> [String] {
        option == .compatibilityLevel ? compatibilityLevels(server: server).map(String.init) : option.choices
    }

    /// The compatibility levels a server takes: from 100 up to its own (140 for 2017 … 170 for 2025 and Azure SQL
    /// Database; 160 for Managed Instance).
    static func compatibilityLevels(server: SQLServerServerInfo) -> [Int] {
        let highest: Int
        if server.isAzureSQLDatabase {
            highest = 170
        } else if server.isManagedInstance {
            highest = 160
        } else {
            highest = max(min((server.majorVersion > 0 ? server.majorVersion : 17) * 10, 170), 100)
        }
        return Array(stride(from: 100, through: highest, by: 10))
    }

    /// Why an option can’t be changed with T-SQL on this server or database, or nil.
    static func unavailableReason(_ option: SQLServerDatabaseOption, server: SQLServerServerInfo, containment: String) -> String? {
        if option == .isLedger { return "A database is made a ledger database when it’s created, and stays one." }
        if server.isAzureSQLDatabase {
            switch option {
            case .recoveryModel: return "Azure SQL Database always uses the full recovery model."
            case .containment, .defaultFullTextLanguage, .defaultLanguage, .nestedTriggers, .transformNoiseWords, .twoDigitYearCutoff:
                return "Azure SQL Database databases are contained already; this setting isn’t offered."
            case .crossDatabaseOwnershipChaining, .trustworthy: return "Azure SQL Database doesn’t have cross-database ownership or trustworthy databases."
            case .brokerEnabled, .honorBrokerPriority: return "Azure SQL Database doesn’t have Service Broker."
            case .acceleratedDatabaseRecovery: return "Azure SQL Database always uses accelerated database recovery."
            case .pageVerify, .targetRecoveryTime, .autoClose, .collation: return "Azure manages this setting for Azure SQL Database."
            default: break
            }
        }
        if server.isManagedInstance {
            switch option {
            case .readOnly, .restrictAccess, .pageVerify, .autoClose, .brokerEnabled, .recoveryModel:
                return "Azure SQL Managed Instance doesn’t let this setting change."
            default: break
            }
        }
        if option.needsContainment, containment.uppercased() != "PARTIAL" {
            return "Only a contained database (containment type PARTIAL) has this setting."
        }
        return nil
    }

    // MARK: Changing options

    static func problems(_ changes: [SQLServerDatabaseOption: String], server: SQLServerServerInfo, containment: String) -> [String] {
        var problems: [String] = []
        for (option, value) in changes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if let reason = unavailableReason(option, server: server, containment: changes[.containment] ?? containment) {
                problems.append("\(option.displayName): \(reason)")
                continue
            }
            let choices = choices(for: option, server: server)
            let text = value.trimmingCharacters(in: .whitespaces).uppercased()
            if !choices.isEmpty, !choices.contains(text) {
                problems.append("\(option.displayName) takes \(Admin.list(choices, conjunction: "or")).")
            } else if choices.isEmpty, [.targetRecoveryTime, .twoDigitYearCutoff, .defaultFullTextLanguage].contains(option), Int(text) == nil {
                problems.append("\(option.displayName) takes a whole number.")
            } else if option == .twoDigitYearCutoff, let year = Int(text), !(1753...9999).contains(year) {
                problems.append("The two-digit year cutoff is a year from 1753 to 9999.")
            } else if [.collation, .defaultLanguage].contains(option), text.isEmpty {
                problems.append("Enter a name for \(option.displayName.lowercased()).")
            }
        }
        return problems
    }

    /// The SET clause for one option: `RECOVERY SIMPLE`, `COMPATIBILITY_LEVEL = 160`, `ENABLE_BROKER`.
    static func clause(_ option: SQLServerDatabaseOption, _ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespaces)
        let keyword = text.uppercased()
        switch option {
        case .recoveryModel: return "RECOVERY " + keyword
        case .compatibilityLevel: return "COMPATIBILITY_LEVEL = " + keyword
        case .containment: return "CONTAINMENT = " + keyword
        case .autoClose: return "AUTO_CLOSE " + keyword
        case .autoCreateStatistics: return "AUTO_CREATE_STATISTICS " + keyword
        case .autoCreateStatisticsIncremental: return "AUTO_CREATE_STATISTICS ON (INCREMENTAL = \(keyword))"
        case .autoShrink: return "AUTO_SHRINK " + keyword
        case .autoUpdateStatistics: return "AUTO_UPDATE_STATISTICS " + keyword
        case .autoUpdateStatisticsAsync: return "AUTO_UPDATE_STATISTICS_ASYNC " + keyword
        case .defaultFullTextLanguage: return "DEFAULT_FULLTEXT_LANGUAGE = " + keyword
        case .defaultLanguage: return "DEFAULT_LANGUAGE = " + Admin.quote(text)
        case .nestedTriggers: return "NESTED_TRIGGERS = " + keyword
        case .transformNoiseWords: return "TRANSFORM_NOISE_WORDS = " + keyword
        case .twoDigitYearCutoff: return "TWO_DIGIT_YEAR_CUTOFF = " + keyword
        case .cursorCloseOnCommit: return "CURSOR_CLOSE_ON_COMMIT " + keyword
        case .defaultCursor: return "CURSOR_DEFAULT " + keyword
        case .acceleratedDatabaseRecovery: return "ACCELERATED_DATABASE_RECOVERY = " + keyword
        case .allowSnapshotIsolation: return "ALLOW_SNAPSHOT_ISOLATION " + keyword
        case .ansiNullDefault: return "ANSI_NULL_DEFAULT " + keyword
        case .ansiNulls: return "ANSI_NULLS " + keyword
        case .ansiPadding: return "ANSI_PADDING " + keyword
        case .ansiWarnings: return "ANSI_WARNINGS " + keyword
        case .arithAbort: return "ARITHABORT " + keyword
        case .concatNullYieldsNull: return "CONCAT_NULL_YIELDS_NULL " + keyword
        case .crossDatabaseOwnershipChaining: return "DB_CHAINING " + keyword
        case .dateCorrelationOptimization: return "DATE_CORRELATION_OPTIMIZATION " + keyword
        case .delayedDurability: return "DELAYED_DURABILITY = " + keyword
        case .readCommittedSnapshot: return "READ_COMMITTED_SNAPSHOT " + keyword
        case .numericRoundAbort: return "NUMERIC_ROUNDABORT " + keyword
        case .parameterization: return "PARAMETERIZATION " + keyword
        case .quotedIdentifier: return "QUOTED_IDENTIFIER " + keyword
        case .recursiveTriggers: return "RECURSIVE_TRIGGERS " + keyword
        case .trustworthy: return "TRUSTWORTHY " + keyword
        case .pageVerify: return "PAGE_VERIFY " + keyword
        case .targetRecoveryTime: return "TARGET_RECOVERY_TIME = \(keyword) SECONDS"
        case .brokerEnabled: return keyword == "ON" ? "ENABLE_BROKER" : "DISABLE_BROKER"
        case .honorBrokerPriority: return "HONOR_BROKER_PRIORITY " + keyword
        case .readOnly: return keyword == "ON" ? "READ_ONLY" : "READ_WRITE"
        case .encryption: return "ENCRYPTION " + keyword
        case .restrictAccess: return keyword
        case .collation, .isLedger: return ""
        }
    }

    /// One ALTER DATABASE per changed option, each a batch of its own (ALTER DATABASE can’t run in a transaction),
    /// run in `master` (in the database itself on Azure SQL Database), in the order the Options page lists them. Options
    /// that need the database to themselves take the termination clause; collation is ALTER DATABASE … COLLATE.
    /// Containment changes first, since the contained settings need it.
    static func change(database: String, from current: SQLServerDatabaseProperties?, to changes: [SQLServerDatabaseOption: String],
                       termination: SQLServerTermination?, server: SQLServerServerInfo) -> SQLServerAdminChange {
        let name = Admin.quote(database)
        var batches: [String] = []
        var notes: [String] = []
        let ordered = SQLServerDatabaseOption.allCases.filter { changes[$0] != nil }
            .sorted { ($0 == .containment ? 0 : 1, SQLServerDatabaseOption.allCases.firstIndex(of: $0) ?? 0)
                < ($1 == .containment ? 0 : 1, SQLServerDatabaseOption.allCases.firstIndex(of: $1) ?? 0) }
        for option in ordered {
            guard let value = changes[option], option != .isLedger else { continue }
            if let current, current.value(of: option)?.caseInsensitiveCompare(value.trimmingCharacters(in: .whitespaces)) == .orderedSame { continue }
            let suffix = option.needsExclusiveAccess ? (termination?.clause ?? "") : ""
            if option == .collation {
                batches.append("ALTER DATABASE \(name) COLLATE \(value.trimmingCharacters(in: .whitespaces))")
                notes.append("Changing the collation needs the database to itself; existing columns keep their collation.")
            } else {
                batches.append("ALTER DATABASE \(name) SET \(clause(option, value))\(suffix)")
            }
            if option.needsExclusiveAccess && option != .collation {
                notes.append(termination == nil ? "\(option.displayName) waits until no one else is connected to \(database)."
                    : "\(option.displayName) disconnects everyone else from \(database).")
            }
            if option == .readOnly, value.uppercased() == "ON" { notes.append("A read-only database can’t be written to until it’s made read-write again.") }
        }
        return SQLServerAdminChange(batches: batches, database: server.isAzureSQLDatabase ? database : "master", notes: SQLServerServerAdmin.unique(notes))
    }

    // MARK: Scoped configurations, change tracking, owner

    static let scopedConfigurationsQuery = """
        SELECT configuration_id, name, CONVERT(nvarchar(4000), value) AS value, CONVERT(nvarchar(4000), value_for_secondary) AS value_for_secondary,
               CONVERT(int, is_value_default) AS is_value_default
        FROM sys.database_scoped_configurations
        ORDER BY name
        """

    static func scopedConfiguration(from row: Admin.Row) throws -> SQLServerScopedConfiguration {
        SQLServerScopedConfiguration(configurationID: row.int("configuration_id") ?? 0, name: try row.required("name"), value: row.text("value"),
                                     valueForSecondary: row.text("value_for_secondary"), isDefault: row.optionalFlag("is_value_default"))
    }

    /// A word or number T-SQL takes as a scoped configuration’s name or value: letters, digits and underscores.
    static func isKeyword(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    static func setScopedConfiguration(_ name: String, value: String, forSecondary: Bool, in database: String) -> SQLServerAdminChange {
        let secondary = forSecondary ? " FOR SECONDARY" : ""
        return SQLServerAdminChange(batches: ["ALTER DATABASE SCOPED CONFIGURATION\(secondary) SET \(name.uppercased()) = \(value.uppercased())"],
                                    database: database)
    }

    static func changeTrackingQuery(database: String) -> String {
        """
        SELECT ct.retention_period, ct.retention_period_units_desc, CONVERT(int, ct.is_auto_cleanup_on) AS is_auto_cleanup_on
        FROM sys.change_tracking_databases AS ct
        WHERE ct.database_id = DB_ID(\(Admin.literal(database)))
        """
    }

    static func changeTracking(from row: Admin.Row?) -> SQLServerChangeTracking {
        guard let row else { return SQLServerChangeTracking() }
        return SQLServerChangeTracking(isEnabled: true, retention: row.int("retention_period") ?? 2,
                                       retentionUnit: SQLServerChangeTracking.RetentionUnit(rawValue: row.trimmed("retention_period_units_desc") ?? "DAYS") ?? .days,
                                       autoCleanup: row.flag("is_auto_cleanup_on", otherwise: true))
    }

    static func changeTrackingChange(database: String, from old: SQLServerChangeTracking, to new: SQLServerChangeTracking,
                                     server: SQLServerServerInfo) -> SQLServerAdminChange {
        let name = Admin.quote(database)
        let options = "(CHANGE_RETENTION = \(max(new.retention, 1)) \(new.retentionUnit.rawValue), AUTO_CLEANUP = \(new.autoCleanup ? "ON" : "OFF"))"
        var batches: [String] = []
        var notes: [String] = []
        switch (old.isEnabled, new.isEnabled) {
        case (false, true): batches.append("ALTER DATABASE \(name) SET CHANGE_TRACKING = ON \(options)")
        case (true, false):
            batches.append("ALTER DATABASE \(name) SET CHANGE_TRACKING = OFF")
            notes.append("Change tracking must be off on every table before it can be turned off for the database.")
        case (true, true) where old != new: batches.append("ALTER DATABASE \(name) SET CHANGE_TRACKING \(options)")
        default: break
        }
        return SQLServerAdminChange(batches: batches, database: server.isAzureSQLDatabase ? database : "master", notes: notes)
    }

    static func setOwner(database: String, login: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER AUTHORIZATION ON DATABASE::\(Admin.quote(database)) TO \(Admin.quote(login))"],
                             database: server.isAzureSQLDatabase ? database : "master",
                             notes: ["The new owner becomes the database’s dbo; if it has a user in the database already, that user must be dropped first."])
    }
}
