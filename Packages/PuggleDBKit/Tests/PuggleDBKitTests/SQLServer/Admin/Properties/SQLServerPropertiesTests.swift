import Foundation
import Testing
@testable import PuggleDBKit

/// Server and database properties: the server’s facts and settings with restart badges, sign-in settings, database
/// options by platform and version, scoped configurations, change tracking, and files and filegroups.
@Suite("SQL Server properties", .timeLimit(.minutes(1)))
struct SQLServerPropertiesTests {
    // MARK: Server

    @Test("The overview reads the server’s facts and host, and Azure SQL Database’s leaves out what it doesn’t have: catches an Azure overview failing on sys.dm_os_host_info")
    func overview() async throws {
        let session = ServerAdminSession(replies: [("SERVERPROPERTY('ServerName')", ServerAdminTest.rows(
            ["server_name", "instance_name", "edition", "product_version", "product_level", "update_level", "collation", "is_clustered", "is_hadr_enabled",
             "is_xtp_supported", "is_polybase_installed", "is_integrated_security_only", "language_name", "default_data_path", "default_log_path",
             "default_backup_path", "error_log_path", "cpu_count", "memory_mb", "start_time", "host_platform", "host_distribution", "host_release"],
            [["BOX", nil, "Developer Edition (64-bit)", "16.0.4135.4", "RTM", "CU15", "SQL_Latin1_General_CP1_CI_AS", "0", "1", "1", "0", "0", "us_english",
              "/var/opt/mssql/data/", "/var/opt/mssql/data/", "/var/opt/mssql/data/", "/var/opt/mssql/log/errorlog", "4", "7958", "2026-11-29T08:00:00.000",
              "Linux", "Ubuntu", "22.04"]]))])
        let overview = try await SQLServerServerProperties.overview(session: session)
        #expect(overview.product == "SQL Server 2022" && overview.isHadrEnabled && overview.isXTPSupported && overview.memoryMB == 7_958)
        #expect(overview.platform == "Linux" && overview.distribution == "Ubuntu" && overview.defaultBackupPath == "/var/opt/mssql/data/")
        #expect(overview.startTime == ServerAdminTest.utc("2026-11-29T08:00:00"))
        let azure = SQLServerServerPropertyStatements.overviewQuery(server: ServerAdminTest.azure)
        #expect(!azure.contains("sys.dm_os_host_info") && !azure.contains("sys.dm_os_sys_info"))
    }

    private static let configColumns = ["configuration_id", "name", "value", "value_in_use", "minimum", "maximum", "is_dynamic", "is_advanced", "description"]

    @Test("Settings read their configured and running values, defaults and pages, and a restart badge only where a restart is what’s missing: catches a dynamic setting badged as needing a restart")
    func configurationOptions() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.configurations", ServerAdminTest.rows(Self.configColumns, [
            ["1544", "max server memory (MB)", "4096", "2147483647", "128", "2147483647", "1", "1", "Maximum size of server memory (MB)"],
            ["503", "max worker threads", "512", "0", "128", "65535", "0", "1", "Maximum worker threads"],
            ["518", "show advanced options", "0", "0", "0", "1", "1", "0", "show advanced options"],
            ["9999", "something new", "1", "1", "0", "1", "1", "0", "?"],
        ]))])
        let options = try await SQLServerServerProperties.configurationOptions(session: session)
        let memory = options[0]
        #expect(memory.page == .memory && memory.label == "Maximum server memory (MB)" && memory.defaultValue == 2_147_483_647 && !memory.isDefault)
        #expect(memory.needsReconfigure && !memory.needsRestart)
        #expect(options[1].needsRestart && options[1].page == .processors)
        #expect(options[3].defaultValue == nil && options[3].isDefault && options[3].page == nil)
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerServerProperties.configurationOptions(session: azure) }
    }

    @Test("Minimum server memory configured at 0 runs at 16, as SQL Server always reports it, and isn’t badged as waiting for RECONFIGURE; a real change still is: catches a badge that never goes away")
    func minimumMemory() {
        let floor = SQLServerConfigurationOption(configurationID: 1543, name: "min server memory (MB)", value: 0, valueInUse: 16)
        #expect(floor.isApplied && !floor.needsReconfigure && !floor.needsRestart)
        let raised = SQLServerConfigurationOption(configurationID: 1543, name: "min server memory (MB)", value: 1_024, valueInUse: 16)
        #expect(!raised.isApplied && raised.needsReconfigure)
        let other = SQLServerConfigurationOption(configurationID: 1544, name: "max server memory (MB)", value: 0, valueInUse: 16)
        #expect(other.needsReconfigure)
    }

    @Test("Changing an advanced setting turns “show advanced options” on around it and back off, and names what waits for a restart: catches sp_configure refusing an advanced option")
    func configuring() {
        let options = [
            SQLServerConfigurationOption(configurationID: 1544, name: "max server memory (MB)", value: 2_147_483_647, valueInUse: 2_147_483_647, minimum: 128,
                                         maximum: 2_147_483_647, isDynamic: true, isAdvanced: true),
            SQLServerConfigurationOption(configurationID: 503, name: "max worker threads", value: 0, valueInUse: 0, minimum: 128, maximum: 65_535,
                                         isDynamic: false, isAdvanced: true),
            SQLServerConfigurationOption(configurationID: 518, name: "show advanced options", value: 0, valueInUse: 0, maximum: 1, isAdvanced: false),
            SQLServerConfigurationOption(configurationID: 117, name: "remote access", value: 1, valueInUse: 1, maximum: 1, isDynamic: false),
        ]
        let change = SQLServerServerProperties.configure(["max server memory (MB)": 8_192, "Max Worker Threads": 1_024, "remote access": 1], options: options)
        #expect(change.batches == [
            "EXEC sys.sp_configure N'show advanced options', 1;\nRECONFIGURE",
            "EXEC sys.sp_configure N'max server memory (MB)', 8192;\nEXEC sys.sp_configure N'max worker threads', 1024;\nRECONFIGURE",
            "EXEC sys.sp_configure N'show advanced options', 0;\nRECONFIGURE",
        ])
        #expect(change.notes == ["SQL Server applies “max worker threads” when it restarts."] && change.database == "master")
        var shown = options
        shown[2].valueInUse = 1
        #expect(SQLServerServerProperties.configure(["max server memory (MB)": 8_192], options: shown, override: true).batches
            == ["EXEC sys.sp_configure N'max server memory (MB)', 8192;\nRECONFIGURE WITH OVERRIDE"])
        #expect(SQLServerServerProperties.configure(["remote access": 1], options: options).isEmpty)
        #expect(SQLServerServerProperties.configurationProblems(["max worker threads": 5, "nope": 1], options: options, server: ServerAdminTest.sql2022)
            == ["“max worker threads” takes a value from 128 to 65535.", "This server has no setting named “nope”."])
        #expect(SQLServerServerProperties.configurationProblems([:], options: options, server: ServerAdminTest.azure).count == 1)
    }

    @Test("Sign-in settings read the mode everywhere and login auditing only where the registry can be read: catches a Linux server asked for its registry")
    func securitySettings() async throws {
        let windows = ServerAdminSession(server: ServerAdminTest.sql2019, replies: [
            ("IsIntegratedSecurityOnly", ServerAdminTest.rows(["windows_only"], [["0"]])),
            ("xp_instance_regread", ServerAdminTest.rows(["Value", "Data"], [["AuditLevel", "2"]])),
        ])
        let settings = try await SQLServerServerProperties.securitySettings(session: windows)
        #expect(settings == SQLServerServerSecuritySettings(authenticationMode: .mixed, loginAuditing: .failedOnly))
        let linux = ServerAdminSession(server: ServerAdminTest.sql2022, replies: [("IsIntegratedSecurityOnly", ServerAdminTest.rows(["windows_only"], [["1"]]))])
        #expect(try await SQLServerServerProperties.securitySettings(session: linux) == SQLServerServerSecuritySettings(authenticationMode: .windowsOnly))
        #expect(linux.calls.count == 1)
        #expect(SQLServerServerProperties.securitySettingsUnavailableReason(server: ServerAdminTest.sql2022)?.contains("Linux") == true)
        #expect(SQLServerServerProperties.securitySettingsUnavailableReason(server: ServerAdminTest.sql2019) == nil)
        let mixed = SQLServerServerProperties.setAuthenticationMode(.mixed)
        #expect(mixed.batches == ["EXEC master.sys.xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\\Microsoft\\MSSQLServer\\MSSQLServer', N'LoginMode', REG_DWORD, 2"])
        #expect(mixed.notes.count == 2)
        #expect(SQLServerServerProperties.setLoginAuditing(.both).batches[0].hasSuffix("N'AuditLevel', REG_DWORD, 3"))
    }

    // MARK: Databases

    private static func propertiesRow(_ server: SQLServerServerInfo, overrides: [SQLServerDatabaseOption: String] = [:]) -> [RelationalEvent] {
        let options = SQLServerDatabasePropertyStatements.optionColumns(server: server).map(\.0)
        var defaults: [SQLServerDatabaseOption: String] = [.collation: "SQL_Latin1_General_CP1_CI_AS", .recoveryModel: "FULL", .compatibilityLevel: "160",
                                                           .containment: "NONE", .defaultCursor: "GLOBAL", .delayedDurability: "DISABLED",
                                                           .parameterization: "SIMPLE", .pageVerify: "CHECKSUM", .targetRecoveryTime: "60",
                                                           .restrictAccess: "MULTI_USER", .twoDigitYearCutoff: "2049", .defaultFullTextLanguage: "1033"]
        defaults.merge(overrides) { _, new in new }
        let columns = ["database_id", "name", "state_desc", "owner_name", "create_date"] + options.map(\.rawValue) + ["last_full_backup", "last_log_backup"]
        let values: RelationalRow = ["5", "shop", "ONLINE", "sa", "2026-01-01T00:00:00.000"] + options.map { defaults[$0] ?? "OFF" }
            + ["2026-11-28T03:00:00.000", nil]
        return ServerAdminTest.rows(columns, [values])
    }

    @Test("Database properties read every option, say why one can’t change here, and read size and users in the database: catches a recovery model offered on Azure SQL Database")
    func databaseProperties() async throws {
        let session = ServerAdminSession(replies: [
            ("FROM sys.databases AS d", Self.propertiesRow(ServerAdminTest.sql2022, overrides: [.readCommittedSnapshot: "ON"])),
            ("FROM sys.database_files AS f", ServerAdminTest.rows(["size_mb", "free_mb", "user_count"], [["16.000000", "3.250000", "4"]])),
        ])
        let properties = try await SQLServerDatabaseSettings.properties(of: "shop", session: session)
        #expect(properties.value(of: .readCommittedSnapshot) == "ON" && properties.value(of: .recoveryModel) == "FULL" && properties.owner == "sa")
        #expect(properties.sizeMB == 16 && properties.spaceAvailableMB == 3.25 && properties.userCount == 4 && session.calls[1].database == "shop")
        #expect(properties.lastFullBackup == ServerAdminTest.utc("2026-11-28T03:00:00") && properties.lastLogBackup == nil)
        let contained = try #require(properties.options.first { $0.option == .twoDigitYearCutoff })
        #expect(contained.unavailableReason?.contains("contained") == true)
        #expect(properties.options.first { $0.option == .compatibilityLevel }?.choices == ["100", "110", "120", "130", "140", "150", "160"])
        #expect(properties.options.first { $0.option == .isLedger }?.unavailableReason != nil)

        let old = SQLServerDatabasePropertyStatements.propertiesQuery(database: "shop", server: ServerAdminTest.sql2017)
        #expect(!old.contains("is_accelerated_database_recovery_on") && !old.contains("is_ledger_on") && old.contains("msdb.dbo.backupset"))
        let azure = SQLServerDatabasePropertyStatements.propertiesQuery(database: "shop", server: ServerAdminTest.azure)
        #expect(azure.contains("is_ledger_on") && !azure.contains("msdb"))
        #expect(SQLServerDatabasePropertyStatements.unavailableReason(.recoveryModel, server: ServerAdminTest.azure, containment: "NONE") != nil)
        #expect(SQLServerDatabasePropertyStatements.unavailableReason(.readOnly, server: ServerAdminTest.managedInstance, containment: "NONE") != nil)
        #expect(SQLServerDatabasePropertyStatements.unavailableReason(.readOnly, server: ServerAdminTest.sql2022, containment: "NONE") == nil)
        #expect(SQLServerDatabaseSettings.compatibilityLevels(server: ServerAdminTest.sql2025).last == 170)
        #expect(SQLServerDatabaseSettings.compatibilityLevels(server: ServerAdminTest.azure).last == 170)
        #expect(SQLServerDatabaseSettings.compatibilityLevels(server: ServerAdminTest.managedInstance).last == 160)

        let missing = ServerAdminSession(replies: [("FROM sys.databases AS d", ServerAdminTest.rows(["database_id"], []))])
        await #expect(throws: DatabaseError.self) { try await SQLServerDatabaseSettings.properties(of: "gone", session: missing) }
    }

    @Test("Option changes are one ALTER DATABASE each, containment first, with the termination clause only where exclusive access is needed: catches every option disconnecting users")
    func alteringOptions() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.databases AS d", Self.propertiesRow(ServerAdminTest.sql2022)), ("FROM sys.database_files", [])])
        let current = try await SQLServerDatabaseSettings.properties(of: "shop", session: session)
        let change = SQLServerDatabaseSettings.alterOptions(of: "shop", from: current, changes: [
            .twoDigitYearCutoff: "2060", .containment: "PARTIAL", .readCommittedSnapshot: "ON", .recoveryModel: "simple", .brokerEnabled: "ON",
            .autoShrink: "OFF", .targetRecoveryTime: "120",
        ], termination: .rollbackImmediate, server: ServerAdminTest.sql2022)
        #expect(change.batches == [
            "ALTER DATABASE [shop] SET CONTAINMENT = PARTIAL",
            "ALTER DATABASE [shop] SET RECOVERY SIMPLE",
            "ALTER DATABASE [shop] SET TWO_DIGIT_YEAR_CUTOFF = 2060",
            "ALTER DATABASE [shop] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE",
            "ALTER DATABASE [shop] SET TARGET_RECOVERY_TIME = 120 SECONDS",
            "ALTER DATABASE [shop] SET ENABLE_BROKER WITH ROLLBACK IMMEDIATE",
        ])
        #expect(change.database == "master" && change.notes.allSatisfy { $0.contains("disconnects everyone else") })
        let waiting = SQLServerDatabaseSettings.alterOptions(of: "shop", changes: [.readOnly: "ON", .collation: "Latin1_General_100_CI_AS_SC_UTF8"],
                                                             server: ServerAdminTest.azure)
        #expect(waiting.batches == ["ALTER DATABASE [shop] COLLATE Latin1_General_100_CI_AS_SC_UTF8", "ALTER DATABASE [shop] SET READ_ONLY"])
        #expect(waiting.database == "shop" && waiting.notes.contains { $0.contains("waits until no one else") })
        #expect(SQLServerDatabaseSettings.optionProblems([.recoveryModel: "FAST", .twoDigitYearCutoff: "20x0"], containment: "PARTIAL", server: ServerAdminTest.sql2022)
            == ["Recovery model takes FULL, BULK_LOGGED or SIMPLE.", "Two-digit year cutoff takes a whole number."])
        #expect(SQLServerDatabaseSettings.optionProblems([.nestedTriggers: "ON"], containment: "NONE", server: ServerAdminTest.sql2022).count == 1)
        #expect(SQLServerDatabaseSettings.optionProblems([.containment: "PARTIAL", .nestedTriggers: "ON"], containment: "NONE", server: ServerAdminTest.sql2022).isEmpty)
        #expect(SQLServerDatabaseSettings.setOwner(of: "shop", to: "sa", server: ServerAdminTest.sql2022).batches == ["ALTER AUTHORIZATION ON DATABASE::[shop] TO [sa]"])
    }

    @Test("Scoped configurations read in the database and are set by word or number only: catches a value that breaks out of its statement")
    func scopedConfigurations() async throws {
        let session = ServerAdminSession(replies: [("sys.database_scoped_configurations", ServerAdminTest.rows(
            ["configuration_id", "name", "value", "value_for_secondary", "is_value_default"],
            [["1", "MAXDOP", "4", nil, "0"], ["2", "LEGACY_CARDINALITY_ESTIMATION", "0", "1", "1"]]))])
        let list = try await SQLServerDatabaseSettings.scopedConfigurations(in: "shop", session: session)
        #expect(list[0].value == "4" && list[0].isDefault == false && list[1].valueForSecondary == "1" && session.calls[0].database == "shop")
        #expect(SQLServerDatabaseSettings.setScopedConfiguration(named: "maxdop", to: "8", forSecondary: true, in: "shop").batches
            == ["ALTER DATABASE SCOPED CONFIGURATION FOR SECONDARY SET MAXDOP = 8"])
        #expect(SQLServerDatabaseSettings.scopedConfigurationProblem(name: "MAXDOP", value: "4; DROP TABLE x") != nil)
        #expect(SQLServerDatabaseSettings.scopedConfigurationProblem(name: "PARAMETER_SNIFFING", value: "OFF") == nil)
    }

    @Test("Change tracking reads off without a row, and turning it on, changing and off each write their statement: catches retention changed by turning it on twice")
    func changeTracking() async throws {
        let off = ServerAdminSession(replies: [("sys.change_tracking_databases", ServerAdminTest.rows(["retention_period"], []))])
        #expect(try await SQLServerDatabaseSettings.changeTracking(of: "shop", session: off) == SQLServerChangeTracking())
        let on = ServerAdminSession(replies: [("sys.change_tracking_databases", ServerAdminTest.rows(
            ["retention_period", "retention_period_units_desc", "is_auto_cleanup_on"], [["7", "HOURS", "0"]]))])
        let tracking = try await SQLServerDatabaseSettings.changeTracking(of: "shop", session: on)
        #expect(tracking == SQLServerChangeTracking(isEnabled: true, retention: 7, retentionUnit: .hours, autoCleanup: false))
        let box = ServerAdminTest.sql2022
        #expect(SQLServerDatabaseSettings.changeTrackingChange(of: "shop", from: SQLServerChangeTracking(), to: tracking, server: box).batches
            == ["ALTER DATABASE [shop] SET CHANGE_TRACKING = ON (CHANGE_RETENTION = 7 HOURS, AUTO_CLEANUP = OFF)"])
        var longer = tracking
        longer.retention = 3
        longer.retentionUnit = .days
        #expect(SQLServerDatabaseSettings.changeTrackingChange(of: "shop", from: tracking, to: longer, server: box).batches
            == ["ALTER DATABASE [shop] SET CHANGE_TRACKING (CHANGE_RETENTION = 3 DAYS, AUTO_CLEANUP = OFF)"])
        let disabled = SQLServerDatabaseSettings.changeTrackingChange(of: "shop", from: tracking, to: SQLServerChangeTracking(), server: box)
        #expect(disabled.batches == ["ALTER DATABASE [shop] SET CHANGE_TRACKING = OFF"] && disabled.notes.count == 1)
    }

    // MARK: Files

    @Test("Files read their growth in megabytes or percent and an unlimited log as unlimited, and changing one writes only what changed: catches a 2 TB log limit shown as a limit")
    func files() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.database_files AS f", ServerAdminTest.rows(
            ["file_id", "name", "type_desc", "filegroup_name", "physical_name", "size_pages", "used_pages", "growth", "is_percent_growth", "max_size", "state_desc",
             "is_read_only"],
            [["1", "shop", "ROWS", "PRIMARY", "/var/opt/mssql/data/shop.mdf", "1024", "512", "8192", "0", "-1", "ONLINE", "0"],
             ["2", "shop_log", "LOG", nil, "/var/opt/mssql/data/shop_log.ldf", "1024", "100", "10", "1", "268435456", "ONLINE", "0"],
             ["3", "archive", "ROWS", "ARCHIVE", "/data/archive.ndf", "128", nil, "0", "0", "12800", "ONLINE", "1"]])
            + ServerAdminTest.rows(["data_space_id", "name", "type_desc", "is_default", "is_read_only", "is_autogrow_all_files", "file_count"],
                                   [["1", "PRIMARY", "ROWS_FILEGROUP", "1", "0", "0", "1"], ["2", "ARCHIVE", "ROWS_FILEGROUP", "0", "1", "1", "1"]]))])
        let storage = try await SQLServerDatabaseSettings.storage(of: "shop", session: session)
        let data = storage.files[0]
        #expect(data.sizeMB == 8 && data.usedMB == 4 && data.growth == .megabytes(64) && data.maxSize == .unlimited)
        #expect(storage.files[1].growth == .percent(10) && storage.files[1].maxSize == .unlimited && storage.files[1].isLog)
        #expect(storage.files[2].growth == SQLServerFileGrowth.none && storage.files[2].maxSize == .megabytes(100) && storage.files[2].isReadOnly)
        #expect(storage.filegroups[1].isReadOnly && storage.filegroups[1].autogrowsAllFiles && storage.filegroups[0].isDefault)

        #expect(SQLServerDatabaseSettings.modifyFile(data, in: "shop", sizeMB: 16, growth: .percent(10), maxSize: .unlimited, newName: "shop_data").batches
            == ["ALTER DATABASE [shop] MODIFY FILE (NAME = N'shop', SIZE = 16MB, FILEGROWTH = 10%, NEWNAME = N'shop_data')"])
        #expect(SQLServerDatabaseSettings.modifyFile(data, in: "shop", sizeMB: 8).isEmpty)
        #expect(SQLServerDatabaseSettings.fileProblems(data, sizeMB: 4, server: ServerAdminTest.sql2022) == ["A file can’t be made smaller here; shrinking it is a database task."])
        #expect(SQLServerDatabaseSettings.fileProblems(data, newName: "x", server: ServerAdminTest.managedInstance) == ["Azure SQL Managed Instance can’t rename database files."])
        #expect(SQLServerDatabaseSettings.fileProblems(data, server: ServerAdminTest.azure).count == 1)
    }

    @Test("Adding files names their path except on Managed Instance, and filegroups change and go with their statements: catches ADD FILE refused on Managed Instance for its path")
    func addingFilesAndFilegroups() {
        let draft = SQLServerFileDraft(logicalName: "shop2", path: "/data/shop2.ndf", sizeMB: 64, growth: .megabytes(128.5), maxSize: .megabytes(10_240), filegroup: "ARCHIVE")
        #expect(SQLServerDatabaseSettings.addFile(draft, to: "shop", server: ServerAdminTest.sql2022).batches
            == ["ALTER DATABASE [shop] ADD FILE (NAME = N'shop2', FILENAME = N'/data/shop2.ndf', SIZE = 64MB, FILEGROWTH = 128.5MB, MAXSIZE = 10240MB) TO FILEGROUP [ARCHIVE]"])
        #expect(SQLServerDatabaseSettings.addFile(draft, to: "shop", server: ServerAdminTest.managedInstance).batches
            == ["ALTER DATABASE [shop] ADD FILE (NAME = N'shop2', SIZE = 64MB, FILEGROWTH = 128.5MB, MAXSIZE = 10240MB) TO FILEGROUP [ARCHIVE]"])
        let log = SQLServerFileDraft(logicalName: "shop_log2", path: "/data/l2.ldf", growth: .none, isLog: true)
        #expect(SQLServerDatabaseSettings.addFile(log, to: "shop", server: ServerAdminTest.sql2022).batches
            == ["ALTER DATABASE [shop] ADD LOG FILE (NAME = N'shop_log2', FILENAME = N'/data/l2.ldf', SIZE = 8MB, FILEGROWTH = 0, MAXSIZE = UNLIMITED)"])
        let file = SQLServerFileProperties(fileID: 3, logicalName: "archive")
        #expect(SQLServerDatabaseSettings.removeFile(file, from: "shop").batches == ["ALTER DATABASE [shop] REMOVE FILE [archive]"])
        #expect(SQLServerDatabaseSettings.addFilegroup(named: "MEM", kind: .memoryOptimized, to: "shop").batches
            == ["ALTER DATABASE [shop] ADD FILEGROUP [MEM] CONTAINS MEMORY_OPTIMIZED_DATA"])
        #expect(SQLServerDatabaseSettings.modifyFilegroup(named: "ARCHIVE", in: "shop", change: .rename("OLD")).batches
            == ["ALTER DATABASE [shop] MODIFY FILEGROUP [ARCHIVE] NAME = [OLD]"])
        #expect(SQLServerDatabaseSettings.modifyFilegroup(named: "ARCHIVE", in: "shop", change: .readOnly).notes.count == 1)
        #expect(SQLServerDatabaseSettings.removeFilegroup(named: "ARCHIVE", from: "shop").batches == ["ALTER DATABASE [shop] REMOVE FILEGROUP [ARCHIVE]"])
    }
}
