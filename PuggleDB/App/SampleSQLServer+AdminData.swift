#if DEBUG
import Foundation
import os
import PuggleDBKit

/// The AdminData area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): answers to the queries backups,
/// restores, the server's folders, database tasks, SQL Server Agent, Extended Events, the Query Profiler and Query Store
/// send, and success for the changes they make. The server's clock is UTC; times are counted back from now, so the
/// history always looks recent. `pugshop` has three days of backups (a full one, two differentials and a log backup
/// every six hours, in one chain); its files are in /var/opt/mssql/backup, with a detached database's files
/// (`petstore_old.mdf`) in /var/opt/mssql/data. Query Store's query 917 is the Plans area's, whose plans 9171 and 9172
/// it answers.
nonisolated extension SampleSQLServerData {
    static var adminData: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.respond = SampleSQLServerAdminData.respond
        return canned
    }
}

/// What the sample server answers for the AdminData area.
nonisolated enum SampleSQLServerAdminData {
    // MARK: Answering

    static func respond(_ request: SampleSQLServerRequest) -> [RelationalEvent]? {
        let key = request.key
        // The server's clock and folders.
        if key.hasPrefix("select convert(varchar(33), sysdatetime(), 126) as local_now") { return clock() }
        if key.contains("serverproperty('instancedefaultdatapath')) as data_path") { return folders() }
        if key.contains("from sys.dm_os_enumerate_filesystem(") { return listing(key) }
        if key.contains("from sys.dm_os_file_exists(") { return fileExists(key) }
        if key.contains("from sys.dm_os_enumerate_fixed_drives") {
            return table(["fixed_drive_path", "free_space_in_bytes"], [["/", "45097156608"]])
        }
        // Backups and restores.
        if key.contains("left join sys.database_recovery_status as rs") { return backupFacts(key) }
        if key.contains("from msdb.dbo.backupset as bs join msdb.dbo.backupmediaset as bms") { return history(key) }
        if key.contains("from msdb.dbo.restorehistory as rh") { return restores(key) }
        if key.contains("max(case when bs.type = 'd' then bs.backup_finish_date end)") { return lastBackups() }
        if key.hasPrefix("select backup_file_id, logical_database_name, backup_type,") { return azureBackups() }
        if key.hasPrefix("select db_name() as name,") && key.hasSuffix("from sys.dm_database_backups") { return azureLastBackups(request.database) }
        if key.hasPrefix("restore labelonly from ") { return label(key) }
        if key.hasPrefix("restore headeronly from ") { return header(key) }
        if key.hasPrefix("restore filelistonly from ") { return fileList(key) }
        if key.hasPrefix("backup database ") || key.hasPrefix("backup log ") { return backupRun(key) }
        if key.hasPrefix("declare @position int = (select top (1) bs.position from msdb.dbo.backupset") {
            return [info(3262, "The backup set on file 1 is valid.")]
        }
        if key.contains("restore database [") || key.contains("restore log [") { return restoreRun(key) }
        if key.hasPrefix("if databasepropertyex(") && key.contains("set multi_user") { return [] }
        if key.hasPrefix("if databasepropertyex(") && key.contains("backup log [") { return backupRun(key) }
        if key.hasPrefix("exec msdb.dbo.sp_delete_backuphistory") || key.hasPrefix("exec msdb.dbo.sp_delete_database_backuphistory") { return [] }
        // Database tasks.
        if key.contains("as in_availability_group") { return databaseStatus(key) }
        if key.contains("as used_bytes from sys.database_files as f left join sys.filegroups as fg") { return fileSpace(request.database) }
        if key.contains("from sys.dm_exec_requests as r where r.session_id =") {
            return table(["command", "percent_complete", "estimated_completion_time", "elapsed_seconds"], [])
        }
        if key.hasPrefix("dbcc checkprimaryfile (") { return primaryFile(key) }
        if key.hasPrefix("alter database [") && (key.contains(" set offline") || key.hasSuffix(" set online")) { return [] }
        if key.hasPrefix("alter database [") && key.contains("set single_user with rollback immediate; exec master.dbo.sp_detach_db") { return [] }
        if key.hasPrefix("exec master.dbo.sp_detach_db") { return [] }
        if key.hasPrefix("create database ["), key.hasSuffix("for attach") || key.hasSuffix("for attach_rebuild_log") { return [] }
        if key.hasPrefix("alter authorization on database::") { return [] }
        if key.hasPrefix("dbcc shrinkdatabase (") || key.hasPrefix("dbcc shrinkfile (") {
            return [info(2528, "DBCC execution completed. If DBCC printed error messages, contact your system administrator.")]
        }
        // SQL Server Agent.
        if key.contains("program_name like n'sqlagent - %'") { return agentStatus() }
        if key.contains("from msdb.dbo.sysjobsteps as st left join msdb.dbo.sysproxies as p") { return jobDetails(key) }
        if key.contains("from msdb.dbo.sysjobs_view as j") { return jobsResult(nil) }
        if key.contains("from msdb.dbo.sysschedules as s order by s.name") { return schedulesResult(SampleAgent.sharedSchedules) }
        if key.hasPrefix("select name from msdb.dbo.syscategories where category_class = 1") {
            return table(["name"], [["[Uncategorized (Local)]"], ["Data Collector"], ["Database Maintenance"], ["Jobs from MSX"], ["Log Shipping"]])
        }
        if key.contains("from msdb.dbo.sysjobhistory as h") { return jobHistory(key) }
        if key.contains("from msdb.dbo.sysjobstepslogs as l") {
            return table(["log"], [["Job 'Nightly pugshop backup' : Step 1, 'Back up pugshop' : Began Executing\n10 percent processed.\n…\nBACKUP DATABASE successfully processed 8458 pages in 0.452 seconds (146.152 MB/sec)."]])
        }
        if key.contains("from msdb.dbo.sysoperators") { return operators() }
        if key.contains("from msdb.dbo.sysproxies as p") { return proxies() }
        if key.hasPrefix("exec sys.sp_enumerrorlogs 2") { return logArchives() }
        if key.hasPrefix("exec sys.sp_readerrorlog @p1 = ") { return agentLog(key) }
        if key.hasPrefix("set xact_abort on; begin transaction;") || key.hasPrefix("exec msdb.dbo.sp_") { return [] }
        // Extended Events and the Query Profiler.
        if key.contains("from sys.server_event_sessions as s left join sys.dm_xe_sessions as r") { return eventSessions(scope: .server) }
        if key.contains("from sys.database_event_sessions as s left join sys.dm_xe_database_sessions as r") { return eventSessions(scope: .database) }
        if key.hasPrefix("declare @id int = (select event_session_id from ") { return sessionDefinition(key) }
        if key.contains("from sys.dm_xe_objects as o join sys.dm_xe_packages as p on p.guid = o.package_guid left join") { return SampleXE.library() }
        if key.contains("from sys.dm_xe_object_columns as c join sys.dm_xe_packages as p on p.guid = c.object_package_guid where c.object_name =") {
            return SampleXE.columns(literal(after: "c.object_name = n'", in: key) ?? "")
        }
        if key.contains("as target_data, s.dropped_event_count from") { return SampleXE.liveRingBuffer(key) }
        if key.hasPrefix("select convert(nvarchar(max), t.target_data) as target_data from") { return SampleXE.targetData(key) }
        if key.contains("from sys.fn_xe_file_target_read_file(") { return SampleXE.fileReading() }
        if key.hasPrefix("select has_perms_by_name(null, null, n'view server state') as sees_all;")
            || key.hasPrefix("select has_perms_by_name(db_name(), n'database', n'view database state') as sees_all;") {
            return SampleXE.leftovers()
        }
        if key.hasPrefix("select @@spid as spid, convert(varchar(23), login_time, 121) as login_time") {
            return table(["spid", "login_time"], [[String(request.processID), "2026-11-30 09:00:00.123"]])
        }
        if key.hasPrefix("create event session [") || key.hasPrefix("alter event session [") || key.hasPrefix("drop event session [") { return [] }
        // Query Store.
        if key.contains("actual_state_additional_info from sys.database_query_store_options") { return SampleQueryStore.status() }
        if key.contains("from recent join history on history.query_id = recent.query_id") { return SampleQueryStore.regressions() }
        if key.contains("group by q.query_id, q.object_id, qt.query_sql_text") { return SampleQueryStore.topQueries(waits: key.contains("total_wait")) }
        if key.contains("group by rsi.runtime_stats_interval_id, rsi.start_time, rsi.end_time") { return SampleQueryStore.intervals() }
        if key.contains("where p.is_forced_plan = 1") { return SampleQueryStore.forcedPlans() }
        if key.contains("group by ws.wait_category, ws.wait_category_desc") { return SampleQueryStore.waitCategories() }
        if key.contains("group by rs.plan_id, p.is_forced_plan, rsi.start_time, rsi.end_time, rs.execution_type") { return SampleQueryStore.planSummary(key) }
        // Before the plans: its plan count reads sys.query_store_plan too.
        if key.contains("where qt.query_sql_text like n'%") { return SampleQueryStore.find(key) }
        if key.contains("from sys.query_store_plan as p where p.query_id = ") { return SampleQueryStore.plans(key) }
        if key.hasPrefix("select qt.query_sql_text from sys.query_store_query as q") { return SampleQueryStore.text(key) }
        if key.contains("from sys.query_store_query_hints") { return SampleQueryStore.hints() }
        if key.hasPrefix("exec sys.sp_query_store_") || (key.hasPrefix("alter database ") && key.contains(" set query_store")) { return [] }
        return nil
    }

    // MARK: Pieces

    static let textType = RelationalColumnType(name: "nvarchar(max)", category: .text)

    /// A result of text columns.
    static func table(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        SampleSQLServerData.result(columns.map { RelationalColumn(name: $0, type: textType) }, rows)
    }

    /// An informational message, as SQL Server sends them.
    static func info(_ number: Int, _ text: String) -> RelationalEvent {
        .message(RelationalMessage(severity: .info, code: String(number), number: number, state: 1, level: 0, message: text, line: 1, server: "PUGSHOP-SQL"))
    }

    /// An error message, as SQL Server sends them.
    static func error(_ number: Int, _ text: String) -> RelationalEvent {
        .message(RelationalMessage(severity: .error, code: String(number), number: number, state: 1, level: 16, message: text, line: 1, server: "PUGSHOP-SQL"))
    }

    /// The N'…' literal after `prefix` in a key (in lower case, as keys are).
    static func literal(after prefix: String, in key: String) -> String? {
        guard let start = key.range(of: prefix) else { return nil }
        var text = ""
        var index = start.upperBound
        while index < key.endIndex {
            let character = key[index]
            let next = key.index(after: index)
            if character == "'" {
                if next < key.endIndex, key[next] == "'" {
                    text.append("'")
                    index = key.index(after: next)
                    continue
                }
                return text
            }
            text.append(character)
            index = next
        }
        return text
    }

    /// The sample server's time zone: UTC.
    static let utc = TimeZone(identifier: "UTC")!

    /// A date as the server writes local times (UTC): "2026-11-30T09:45:00.000".
    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
        return formatter.string(from: date)
    }

    /// Agent's date (yyyyMMdd) and time (HHmmss) numbers of a date.
    static func agentNumbers(_ date: Date) -> (date: String, time: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyyMMdd"
        let day = formatter.string(from: date)
        formatter.dateFormat = "HHmmss"
        return (day, String(Int(formatter.string(from: date)) ?? 0))
    }

    /// Now, to the second.
    static var now: Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    static func clock() -> [RelationalEvent] {
        table(["local_now", "offset_minutes", "zone_name"], [[stamp(Date()), "0", "(UTC) Coordinated Universal Time"]])
    }

    static func folders() -> [RelationalEvent] {
        table(["data_path", "log_path", "backup_path", "error_log"], [["/var/opt/mssql/data/", "/var/opt/mssql/data/", "/var/opt/mssql/backup/", "/var/opt/mssql/log/errorlog"]])
    }

    // MARK: The server's files

    /// The folders the sample server has, and what's in each (a name ending in "/" is a folder).
    static var tree: [String: [(name: String, size: Int64)]] {
        let sets = SampleBackups.sets(for: "pugshop") + SampleBackups.sets(for: "analytics")
        let backups: [(name: String, size: Int64)] = sets.flatMap { set in
            set.devices.map { device -> (name: String, size: Int64) in (SQLServerServerPath.lastComponent(device.path), set.compressedSize ?? 0) }
        }
        return [
            "/": [("var/", 0)],
            "/var": [("opt/", 0)],
            "/var/opt": [("mssql/", 0)],
            "/var/opt/mssql": [("backup/", 0), ("data/", 0), ("log/", 0), ("secrets/", 0)],
            "/var/opt/mssql/backup": [("old/", 0)] + backups,
            "/var/opt/mssql/backup/old": [],
            "/var/opt/mssql/data": [("master.mdf", 4_194_304), ("mastlog.ldf", 2_097_152), ("model.mdf", 8_388_608), ("modellog.ldf", 8_388_608),
                                    ("msdbdata.mdf", 16_777_216), ("msdblog.ldf", 4_194_304), ("pugshop.mdf", 67_108_864), ("pugshop_log.ldf", 16_777_216),
                                    ("analytics.mdf", 8_388_608), ("analytics_log.ldf", 4_194_304), ("archive.mdf", 8_388_608), ("archive_log.ldf", 4_194_304),
                                    ("petstore_old.mdf", 8_388_608), ("petstore_old_log.ldf", 8_388_608), ("tempdb.mdf", 8_388_608), ("templog.ldf", 8_388_608)],
            "/var/opt/mssql/log": [("errorlog", 186_112), ("errorlog.1", 204_800), ("sqlagent.out", 12_288), ("system_health_0_134404567938790000.xel", 1_048_576),
                                   ("slow_queries_0_134404567938790000.xel", 262_144)],
            "/var/opt/mssql/secrets": [],
        ]
    }

    static func listing(_ key: String) -> [RelationalEvent] {
        let folder = SQLServerServerPath.trimmingTrailingSeparators(literal(after: "sys.dm_os_enumerate_filesystem(n'", in: key) ?? "")
        let columns = ["file_or_directory_name", "full_filesystem_path", "level", "is_directory", "is_read_only", "is_hidden", "size_in_bytes", "last_write_time"]
        guard let entries = tree[folder] else { return table(columns, []) }
        let written = stamp(now.addingTimeInterval(-3 * 3600))
        return table(columns, entries.map { entry in
            let isFolder = entry.name.hasSuffix("/")
            let name = isFolder ? String(entry.name.dropLast()) : entry.name
            return [name, SQLServerServerPath.join(folder, name, style: .posix), "0", isFolder ? "1" : "0", "0", "0", isFolder ? "0" : String(entry.size), written]
        })
    }

    static func fileExists(_ key: String) -> [RelationalEvent] {
        let path = SQLServerServerPath.trimmingTrailingSeparators(literal(after: "sys.dm_os_file_exists(n'", in: key) ?? "")
        let parent = SQLServerServerPath.folder(of: path)
        let name = SQLServerServerPath.lastComponent(path)
        let isFolder = tree[path] != nil
        let isFile = tree[parent]?.contains { $0.name == name } == true
        return table(["file_exists", "is_directory", "parent_exists"], [[isFile ? "1" : "0", isFolder ? "1" : "0", tree[parent] != nil ? "1" : "0"]])
    }

    // MARK: Backups

    static func backupFacts(_ key: String) -> [RelationalEvent] {
        let name = literal(after: "where d.name = n'", in: key) ?? ""
        let columns = ["name", "recovery_model_desc", "state_desc", "is_read_only", "is_in_standby", "has_log_chain"]
        let known = ["pugshop": ("FULL", "ONLINE", "1"), "analytics": ("SIMPLE", "ONLINE", "0"), "archive": ("FULL", "OFFLINE", "1"),
                     "master": ("SIMPLE", "ONLINE", "0"), "model": ("FULL", "ONLINE", "0"), "msdb": ("SIMPLE", "ONLINE", "0")]
        guard let facts = known[name] else { return table(columns, []) }
        return table(columns, [[name, facts.0, facts.1, "0", "0", facts.2]])
    }

    static let historyColumns = [
        "backup_set_id", "database_name", "server_name", "machine_name", "type", "is_copy_only", "name", "description", "position", "user_name", "recovery_model",
        "compatibility_level", "first_lsn", "last_lsn", "checkpoint_lsn", "database_backup_lsn", "differential_base_lsn", "fork_point_lsn", "differential_base_guid",
        "backup_set_uuid", "family_guid", "first_recovery_fork_guid", "last_recovery_fork_guid", "has_bulk_logged_data", "is_damaged", "has_backup_checksums",
        "is_snapshot", "backup_start_date", "backup_finish_date", "expiration_date", "backup_size", "compressed_backup_size", "software_version", "is_encrypted",
        "media_family_count", "family_sequence_number", "physical_device_name", "device_type",
    ]

    static func history(_ key: String) -> [RelationalEvent] {
        let database = literal(after: "where database_name = n'", in: key) ?? ""
        let sets = SampleBackups.sets(for: database).sorted { ($0.historyID ?? 0) > ($1.historyID ?? 0) }
        let types: [SQLServerBackupSetType: String] = [.full: "D", .differential: "I", .log: "L"]
        return table(historyColumns, sets.map { set in
            [String(set.historyID ?? 0), set.database, set.serverName, set.machineName, types[set.type] ?? "D", set.isCopyOnly ? "1" : "0", set.name, set.description,
             String(set.position), set.userName, set.recoveryModel, "160", set.firstLSN?.digits, set.lastLSN?.digits, set.checkpointLSN?.digits,
             set.databaseBackupLSN?.digits, set.differentialBaseLSN?.digits, nil, set.differentialBaseGUID?.uuidString, set.backupSetGUID?.uuidString,
             set.familyGUID?.uuidString, set.firstRecoveryForkGUID?.uuidString, set.lastRecoveryForkGUID?.uuidString, "0", "0", "1", "0",
             set.started.map(stamp), set.finished.map(stamp), nil, set.size.map(String.init), set.compressedSize.map(String.init), "16.0.4135",
             "0", "1", "1", set.devices.first?.path, "2"]
        })
    }

    static func restores(_ key: String) -> [RelationalEvent] {
        let columns = ["restore_history_id", "restore_date", "destination_database_name", "user_name", "restore_type", "replace", "recovery", "stop_at",
                       "source_database", "source_server", "backup_type", "backup_finish_date", "physical_device_name"]
        let database = literal(after: "where destination_database_name = n'", in: key) ?? "pugshop_copy"
        guard let full = SampleBackups.sets(for: "pugshop").first(where: { $0.type == .full }) else { return table(columns, []) }
        return table(columns, [
            ["41", stamp(now.addingTimeInterval(-26 * 3600)), database, "sa", "D", "1", "1", nil, "pugshop", "PUGSHOP-SQL", "D", full.finished.map(stamp),
             full.devices.first?.path],
        ])
    }

    static func lastBackups() -> [RelationalEvent] {
        let columns = ["name", "recovery_model", "last_full", "last_diff", "last_log"]
        func last(_ database: String, _ type: SQLServerBackupSetType) -> String? {
            SampleBackups.sets(for: database).filter { $0.type == type }.compactMap(\.finished).max().map(stamp)
        }
        return table(columns, [
            ["analytics", "SIMPLE", last("analytics", .full), nil, nil], ["archive", "FULL", nil, nil, nil], ["master", "SIMPLE", nil, nil, nil],
            ["model", "FULL", nil, nil, nil], ["msdb", "SIMPLE", nil, nil, nil],
            ["pugshop", "FULL", last("pugshop", .full), last("pugshop", .differential), last("pugshop", .log)],
        ])
    }

    /// Azure SQL Database's automatic backups of the last week, newest first: differentials and log backups, and a full
    /// one six days ago.
    static var azureSets: [(id: String, type: String, start: Date, end: Date)] {
        (0..<7).map { day in
            let end = now.addingTimeInterval(-Double(day) * 86_400 - 1800)
            return ("F\(day)", day == 6 ? "D" : (day % 2 == 0 ? "I" : "L"), end.addingTimeInterval(-300), end)
        }
    }

    static func azureBackups() -> [RelationalEvent] {
        table(["backup_file_id", "logical_database_name", "backup_type", "in_retention", "backup_start_date", "backup_finish_date"],
              azureSets.map { [$0.id, "pugshop", $0.type, "1", stamp($0.start), stamp($0.end)] })
    }

    /// When an Azure SQL Database was last backed up, from its automatic backups.
    static func azureLastBackups(_ database: String) -> [RelationalEvent] {
        func last(_ type: String) -> String? { azureSets.first { $0.type == type }.map { stamp($0.end) } }
        return table(["name", "recovery_model", "last_full", "last_diff", "last_log"], [[database, "FULL", last("D"), last("I"), last("L")]])
    }

    /// The backup set a file holds, by its path.
    static func set(at path: String) -> SQLServerBackupSet? {
        (SampleBackups.sets(for: "pugshop") + SampleBackups.sets(for: "analytics")).first { set in set.devices.contains { $0.path.lowercased() == path } }
    }

    static func label(_ key: String) -> [RelationalEvent] {
        let path = literal(after: "disk = n'", in: key) ?? ""
        guard let set = set(at: path) else {
            return [error(3201, "Cannot open backup device '\(path)'. Operating system error 2(The system cannot find the file specified.)."),
                    error(3013, "RESTORE LABELONLY is terminating abnormally.")]
        }
        return table(["MediaName", "MediaSetId", "FamilyCount", "FamilySequenceNumber", "MediaFamilyId", "MediaDescription", "SoftwareName", "MediaDate",
                      "MirrorCount", "IsCompressed"],
                     [[nil, set.backupSetGUID?.uuidString, "1", "1", set.familyGUID?.uuidString, nil, "Microsoft SQL Server", set.finished.map(stamp), "1", "1"]])
    }

    static func header(_ key: String) -> [RelationalEvent] {
        let path = literal(after: "disk = n'", in: key) ?? ""
        guard let set = set(at: path) else {
            return [error(3201, "Cannot open backup device '\(path)'. Operating system error 2(The system cannot find the file specified.)."),
                    error(3013, "RESTORE HEADERONLY is terminating abnormally.")]
        }
        let types: [SQLServerBackupSetType: String] = [.full: "1", .log: "2", .differential: "5"]
        let columns = ["BackupName", "BackupDescription", "BackupType", "ExpirationDate", "Compressed", "Position", "DeviceType", "UserName", "ServerName",
                       "DatabaseName", "DatabaseVersion", "BackupSize", "FirstLSN", "LastLSN", "CheckpointLSN", "DatabaseBackupLSN", "BackupStartDate",
                       "BackupFinishDate", "CompatibilityLevel", "SoftwareVersionMajor", "SoftwareVersionMinor", "SoftwareVersionBuild", "MachineName",
                       "RecoveryForkID", "FamilyGUID", "HasBulkLoggedData", "IsSnapshot", "HasBackupChecksums", "IsDamaged", "IsCopyOnly",
                       "FirstRecoveryForkID", "ForkPointLSN", "RecoveryModel", "DifferentialBaseLSN", "DifferentialBaseGUID", "BackupSetGUID",
                       "CompressedBackupSize", "KeyAlgorithm"]
        return table(columns, [[
            set.name, set.description, types[set.type] ?? "1", nil, "1", "1", "2", set.userName, set.serverName, set.database, "957", set.size.map(String.init),
            set.firstLSN?.digits, set.lastLSN?.digits, set.checkpointLSN?.digits, set.databaseBackupLSN?.digits, set.started.map(stamp), set.finished.map(stamp),
            "160", "16", "0", "4135", set.machineName, set.lastRecoveryForkGUID?.uuidString, set.familyGUID?.uuidString, "0", "0", "1", "0", set.isCopyOnly ? "1" : "0",
            set.firstRecoveryForkGUID?.uuidString, nil, set.recoveryModel, set.differentialBaseLSN?.digits, set.differentialBaseGUID?.uuidString,
            set.backupSetGUID?.uuidString, set.compressedSize.map(String.init), nil,
        ]])
    }

    static func fileList(_ key: String) -> [RelationalEvent] {
        let path = literal(after: "disk = n'", in: key) ?? ""
        let database = set(at: path)?.database ?? "pugshop"
        let columns = ["LogicalName", "PhysicalName", "Type", "FileGroupName", "Size", "MaxSize", "FileID", "IsReadOnly", "IsPresent"]
        return table(columns, [
            [database, "/var/opt/mssql/data/\(database).mdf", "D", "PRIMARY", "67108864", "35184372080640", "1", "0", "1"],
            [database + "_log", "/var/opt/mssql/data/\(database)_log.ldf", "L", nil, "16777216", "2199023255552", "2", "0", "1"],
        ])
    }

    /// A backup's messages: progress every ten percent, then what it processed.
    static func backupRun(_ key: String) -> [RelationalEvent] {
        let isLog = key.contains("backup log [")
        let database = literal(after: isLog ? "backup log [" : "backup database [", in: key.replacingOccurrences(of: "]", with: "'")) ?? "pugshop"
        let progress = stride(from: 10, through: 100, by: 10).map { info(3211, "\($0) percent processed.") }
        let processed = isLog
            ? [info(4035, "Processed 214 pages for database '\(database)', file '\(database)_log' on file 1."),
               info(3014, "BACKUP LOG successfully processed 214 pages in 0.031 seconds (53.932 MB/sec).")]
            : [info(4035, "Processed 8456 pages for database '\(database)', file '\(database)' on file 1."),
               info(4035, "Processed 2 pages for database '\(database)', file '\(database)_log' on file 1."),
               info(3014, "BACKUP DATABASE successfully processed 8458 pages in 0.452 seconds (146.152 MB/sec).")]
        return progress + processed
    }

    /// A restore step's messages.
    static func restoreRun(_ key: String) -> [RelationalEvent] {
        let isLog = key.contains("restore log [")
        let progress = stride(from: 20, through: 100, by: 20).map { info(3211, "\($0) percent processed.") }
        return progress + [info(3014, isLog ? "RESTORE LOG successfully processed 0 pages in 0.012 seconds (0.000 MB/sec)."
                                            : "RESTORE DATABASE successfully processed 8458 pages in 0.388 seconds (170.288 MB/sec).")]
    }

    // MARK: Database tasks

    static func databaseStatus(_ key: String) -> [RelationalEvent] {
        let name = literal(after: "where d.name = n'", in: key) ?? ""
        let columns = ["name", "state_desc", "user_access_desc", "is_read_only", "recovery_model_desc", "is_in_standby", "is_replicated", "is_snapshot",
                       "snapshot_count", "is_mirrored", "in_availability_group", "connections"]
        let known: [String: (String, String, String)] = ["pugshop": ("ONLINE", "FULL", "3"), "analytics": ("ONLINE", "SIMPLE", "0"), "archive": ("OFFLINE", "FULL", "0"),
                                                         "master": ("ONLINE", "SIMPLE", "0"), "model": ("ONLINE", "FULL", "0"), "msdb": ("ONLINE", "SIMPLE", "1"),
                                                         "tempdb": ("ONLINE", "SIMPLE", "0")]
        guard let status = known[name] else { return table(columns, []) }
        return table(columns, [[name, status.0, "MULTI_USER", "0", status.1, "0", "0", "0", "0", "0", "0", status.2]])
    }

    static func fileSpace(_ database: String) -> [RelationalEvent] {
        let columns = ["file_id", "name", "type_desc", "filegroup_name", "physical_name", "size_bytes", "used_bytes"]
        let name = database.lowercased()
        return table(columns, [
            ["1", name, "ROWS", "PRIMARY", "/var/opt/mssql/data/\(name).mdf", "67108864", "43253760"],
            ["2", name + "_log", "LOG", nil, "/var/opt/mssql/data/\(name)_log.ldf", "16777216", "3145728"],
        ])
    }

    static func primaryFile(_ key: String) -> [RelationalEvent] {
        let path = literal(after: "dbcc checkprimaryfile (n'", in: key) ?? ""
        guard path.hasSuffix("petstore_old.mdf") else {
            return [error(5120, "Unable to open the physical file \"\(path)\". Operating system error 2: \"2(The system cannot find the file specified.)\".")]
        }
        if key.contains("', 2)") {
            return table(["property", "value"], [["Database name", "petstore"], ["Database version", "957"], ["Collation", "SQL_Latin1_General_CP1_CI_AS"]])
        }
        return table(["status", "fileid", "name", "filename"], [
            ["2", "1", "petstore", "/var/opt/mssql/data/petstore_old.mdf"], ["66", "2", "petstore_log", "/var/opt/mssql/data/petstore_old_log.ldf"],
        ])
    }

    // MARK: SQL Server Agent

    static func agentStatus() -> [RelationalEvent] {
        table(["agent_sessions", "view_server_state", "agent_xps", "is_sysadmin", "user_role", "reader_role", "operator_role"], [["1", "1", "1", "1", "0", "0", "0"]])
    }

    static let jobColumns = [
        "job_id", "name", "description", "enabled", "category", "owner", "date_created", "date_modified", "start_step_id", "notify_level_eventlog",
        "notify_level_email", "notify_level_netsend", "notify_level_page", "email_operator", "page_operator", "netsend_operator", "delete_level",
        "start_execution_date", "last_executed_step_id", "next_scheduled_run_date", "is_running", "last_run_outcome", "last_run_date", "last_run_time",
        "last_run_duration", "last_outcome_message", "step_count", "schedule_count", "target_count", "next_run_number",
    ]

    static func jobsResult(_ only: String?) -> [RelationalEvent] {
        let jobs = SampleAgent.jobs.filter { only == nil || $0.id.uuidString.lowercased() == only }
        return table(jobColumns, jobs.map { job in
            let last = job.lastRun.map(agentNumbers)
            return [job.id.uuidString, job.name, job.description, job.isEnabled ? "1" : "0", job.category, "sa", stamp(now.addingTimeInterval(-90 * 86_400)),
                    stamp(now.addingTimeInterval(-6 * 86_400)), "1", "2", job.name.hasPrefix("Nightly") ? "2" : "0", "0", "0",
                    job.name.hasPrefix("Nightly") ? "DBA team" : nil, nil, nil, "0", job.isRunning ? stamp(now.addingTimeInterval(-180)) : nil,
                    job.isRunning ? "1" : nil, job.nextRun.map(stamp), job.isRunning ? "1" : "0", job.lastOutcome, last?.date, last?.time,
                    String(job.lastDuration), job.lastMessage, String(job.steps.count), job.isEnabled ? "1" : "0", "1", nil]
        })
    }

    static func jobDetails(_ key: String) -> [RelationalEvent] {
        let id = literal(after: "where j.job_id = n'", in: key) ?? ""
        guard let job = SampleAgent.jobs.first(where: { $0.id.uuidString.lowercased() == id }) else {
            return table(jobColumns, []) + table(["step_id"], []) + table(["schedule_id"], []) + table(["name"], [])
        }
        let stepColumns = ["step_id", "step_name", "subsystem", "command", "database_name", "database_user_name", "on_success_action", "on_success_step_id",
                           "on_fail_action", "on_fail_step_id", "retry_attempts", "retry_interval", "output_file_name", "flags", "proxy_name", "step_uid",
                           "last_run_outcome", "last_run_date", "last_run_time", "last_run_duration"]
        let last = job.lastRun.map(agentNumbers)
        let steps: [[String?]] = job.steps.enumerated().map { index, step in
            let isLast = index == job.steps.count - 1
            return [String(index + 1), step.name, step.subsystem, step.command, step.subsystem == "TSQL" ? step.database : nil, nil, isLast ? "1" : "3", "0", "2", "0",
                    "0", "0", nil, "4", nil, UUID().uuidString, "1", last?.date, last?.time, "21"]
        }
        let schedules = SampleAgent.sharedSchedules.filter { job.scheduleIDs.contains($0.id) }
        return jobsResult(id) + table(stepColumns, steps) + schedulesResult(schedules) + table(["name"], [])
    }

    static func schedulesResult(_ schedules: [SQLServerAgentSchedule]) -> [RelationalEvent] {
        let columns = ["schedule_id", "schedule_uid", "name", "enabled", "freq_type", "freq_interval", "freq_subday_type", "freq_subday_interval",
                       "freq_relative_interval", "freq_recurrence_factor", "active_start_date", "active_end_date", "active_start_time", "active_end_time", "job_count"]
        return table(columns, schedules.map { schedule in
            let values = Dictionary(uniqueKeysWithValues: schedule.parameters.map { ($0.name, String($0.value)) })
            return [String(schedule.id), UUID().uuidString, schedule.name, schedule.isEnabled ? "1" : "0", values["freq_type"], values["freq_interval"],
                    values["freq_subday_type"], values["freq_subday_interval"], values["freq_relative_interval"], values["freq_recurrence_factor"],
                    values["active_start_date"], values["active_end_date"], values["active_start_time"], values["active_end_time"], String(schedule.jobCount ?? 1)]
        })
    }

    static func jobHistory(_ key: String) -> [RelationalEvent] {
        let columns = ["instance_id", "job_id", "job_name", "step_id", "step_name", "sql_message_id", "sql_severity", "message", "run_status", "run_date",
                       "run_time", "run_duration", "retries_attempted"]
        let only = literal(after: "h.job_id = n'", in: key)
        var rows: [[String?]] = []
        var instance = 1000
        func row(_ job: SampleAgent.Job, step: Int, name: String, status: Int, at date: Date, duration: Int, message: String, error: Int? = nil) {
            instance += 1
            let numbers = agentNumbers(date)
            rows.append([String(instance), job.id.uuidString, job.name, String(step), name, error.map(String.init) ?? "0", error == nil ? "0" : "16", message,
                         String(status), numbers.date, numbers.time, String(duration), "0"])
        }
        for job in SampleAgent.jobs where only == nil || job.id.uuidString.lowercased() == only {
            for day in (1...4).reversed() {
                let start = now.addingTimeInterval(-Double(day) * 86_400 - 3600)
                let fails = job.name == "Index maintenance" && day == 1
                for (index, step) in job.steps.enumerated() {
                    let failed = fails && index == job.steps.count - 1
                    row(job, step: index + 1, name: step.name, status: failed ? 0 : 1, at: start.addingTimeInterval(Double(index) * 20), duration: 18,
                        message: failed ? "Transaction (Process ID 64) was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction. [SQLSTATE 40001] (Error 1205). The step failed."
                                        : "Executed as user: dbo. \(step.name) finished. The step succeeded.", error: failed ? 1205 : nil)
                }
                let duration = job.name == "Purge old page views" && day == 4 ? 1_023_000 : 41
                row(job, step: 0, name: "(Job outcome)", status: fails ? 0 : 1, at: start, duration: duration,
                    message: fails ? "The job failed.  The Job was invoked by Schedule 2 (Weekly Sunday).  The last step to run was step \(job.steps.count) (\(job.steps.last?.name ?? ""))."
                                   : "The job succeeded.  The Job was invoked by Schedule 1 (Nightly 02:00).  The last step to run was step \(job.steps.count) (\(job.steps.last?.name ?? "")).")
            }
            if job.isRunning {
                row(job, step: 1, name: job.steps[0].name, status: 1, at: now.addingTimeInterval(-170), duration: 12, message: "Executed as user: dbo. The step succeeded.")
            }
        }
        return table(columns, rows)
    }

    static func operators() -> [RelationalEvent] {
        let columns = ["id", "name", "enabled", "email_address", "pager_address", "netsend_address", "pager_days", "weekday_pager_start_time", "weekday_pager_end_time",
                       "saturday_pager_start_time", "saturday_pager_end_time", "sunday_pager_start_time", "sunday_pager_end_time", "last_email_date",
                       "last_email_time", "last_pager_date", "last_pager_time", "last_netsend_date", "last_netsend_time"]
        let mailed = agentNumbers(now.addingTimeInterval(-26 * 3600))
        return table(columns, [
            ["1", "DBA team", "1", "dba@pugshop.example", nil, nil, "62", "90000", "180000", "90000", "180000", "90000", "180000", mailed.date, mailed.time, "0", "0", "0", "0"],
        ])
    }

    static func proxies() -> [RelationalEvent] {
        table(["proxy_id", "name", "enabled", "description", "credential_name", "credential_identity", "subsystems", "principals"],
              [["1", "Backup copier", "1", "Copies backup files off the server", "BackupShare", "PUGSHOP\\svc_backup", "CmdExec", "PUGSHOP\\backup"]])
    }

    static func logArchives() -> [RelationalEvent] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "MM/dd/yyyy  HH:mm"
        return table(["Archive #", "Date", "Log File Size (Byte)"], [
            ["0", formatter.string(from: now), "12288"], ["1", formatter.string(from: now.addingTimeInterval(-7 * 86_400)), "20480"],
            ["2", formatter.string(from: now.addingTimeInterval(-30 * 86_400)), "16384"],
        ])
    }

    static func agentLog(_ key: String) -> [RelationalEvent] {
        let search = literal(after: "@p3 = n'", in: key)
        let lines: [(TimeInterval, String, String)] = [
            (-7200, "3", "[393] Waiting for SQL Server to recover database 'msdb'..."),
            (-7190, "3", "[100] Microsoft SQLServerAgent version 16.0.4135.4 (X64 unicode retail build) : Process ID 412"),
            (-7180, "3", "[101] SQL Server PUGSHOP-SQL version 16.00.4135 (Process ID 1)"),
            (-7170, "2", "[396] An idle CPU condition has not been defined - OnIdle job schedules will have no effect"),
            (-7160, "3", "[129] SQLSERVERAGENT starting under Windows NT service control"),
            (-3600, "1", "[355] Job 'Index maintenance' reported failure: deadlock victim in step 2"),
            (-600, "3", "[146] Request to run job Nightly pugshop backup (from User sa) refused because the job is already running"),
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let rows: [[String?]] = lines.filter { search == nil || $0.2.lowercased().contains(search ?? "") }.map { line in
            [formatter.string(from: now.addingTimeInterval(line.0)), line.1, line.2]
        }
        return table(["LogDate", "ErrorLevel", "Text"], rows)
    }

    // MARK: Extended Events

    static func eventSessions(scope: SQLServerXEScope) -> [RelationalEvent] {
        let columns = ["event_session_id", "name", "is_running", "startup_state", "event_count", "targets", "create_time", "dropped_event_count", "dropped_buffer_count"]
        let started = stamp(now.addingTimeInterval(-2 * 3600))
        if scope == .database {
            return table(columns, [["65536", "pugshop_waits", "1", "0", "1", "ring_buffer", started, "0", "0"]])
        }
        return table(columns, [
            ["65536", "AlwaysOn_health", "0", "0", "5", "event_file", nil, nil, nil],
            ["65537", "pugshop_errors", "1", "0", "1", "ring_buffer", started, "3", "0"],
            ["65538", "slow_queries", "0", "1", "2", "event_file", nil, nil, nil],
            ["65539", "system_health", "1", "1", "18", "event_file,ring_buffer", started, "0", "0"],
        ])
    }

    static func sessionDefinition(_ key: String) -> [RelationalEvent] {
        let name = literal(after: "where name = n'", in: key) ?? ""
        let sessionColumns = ["name", "event_retention_mode_desc", "max_dispatch_latency", "max_memory", "max_event_size", "memory_partition_mode_desc",
                              "track_causality", "startup_state"]
        let events = ["event_id", "package", "name", "predicate"]
        let actions = ["event_id", "package", "name"]
        let targets = ["target_id", "package", "name"]
        let fields = ["object_id", "name", "value"]
        switch name {
        case "pugshop_errors", "pugshop_waits":
            return table(sessionColumns, [[name, "ALLOW_SINGLE_EVENT_LOSS", "5000", "4096", "0", "NONE", "0", "0"]])
                + table(events, [["1", "sqlserver", "error_reported", "([severity]>=(11))"]])
                + table(actions, [["1", "package0", "event_sequence"], ["1", "sqlserver", "client_app_name"], ["1", "sqlserver", "database_name"], ["1", "sqlserver", "sql_text"]])
                + table(targets, [["2", "package0", "ring_buffer"]])
                + table(fields, [["2", "max_memory", "4096"], ["2", "max_events_limit", "5000"]])
        case "slow_queries":
            return table(sessionColumns, [[name, "ALLOW_SINGLE_EVENT_LOSS", "5000", "4096", "0", "NONE", "0", "1"]])
                + table(events, [["1", "sqlserver", "rpc_completed", "([duration]>(1000000))"], ["2", "sqlserver", "sql_batch_completed", "([duration]>(1000000))"]])
                + table(actions, [["1", "sqlserver", "client_app_name"], ["1", "sqlserver", "database_name"], ["2", "sqlserver", "client_app_name"], ["2", "sqlserver", "database_name"]])
                + table(targets, [["3", "package0", "event_file"]])
                + table(fields, [["3", "filename", "/var/opt/mssql/log/slow_queries.xel"], ["3", "max_file_size", "100"], ["3", "max_rollover_files", "5"]])
        case "system_health", "alwayson_health":
            return table(sessionColumns, [[name, "ALLOW_SINGLE_EVENT_LOSS", "120000", "4096", "0", "NONE", "0", "1"]])
                + table(events, [["1", "sqlserver", "error_reported", "([severity]>=(20))"], ["2", "sqlserver", "xml_deadlock_report", nil]])
                + table(actions, [["1", "sqlserver", "session_id"], ["1", "sqlserver", "sql_text"]])
                + table(targets, [["3", "package0", "event_file"], ["4", "package0", "ring_buffer"]])
                + table(fields, [["3", "filename", name + ".xel"], ["3", "max_file_size", "5"], ["3", "max_rollover_files", "4"], ["4", "max_memory", "4096"]])
        default:
            return table(sessionColumns, []) + table(events, []) + table(actions, []) + table(targets, []) + table(fields, [])
        }
    }
}

// MARK: The backup history

/// The sample's backup history: pugshop has a full backup three days ago, a differential each day after, and a log backup
/// every six hours, every one continuing the log from the one before; analytics (simple recovery) has a full backup.
nonisolated enum SampleBackups {
    static let family = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    static let fork = UUID(uuidString: "0B57E2C8-35E7-4AF4-8E36-3C2F6A0F1A11")!
    static let fullID = UUID(uuidString: "D7B5D0C0-1B9A-4C1F-9E4B-7C4C6C2B1A01")!

    /// The backups of a database, oldest first, each in a file of its own in /var/opt/mssql/backup.
    static func sets(for database: String) -> [SQLServerBackupSet] {
        let now = SampleSQLServerAdminData.now
        // Backups land on the hour, so the history reads the same way every time.
        let hour = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        let start = hour.addingTimeInterval(-72 * 3600)
        func lsn(_ date: Date) -> SQLServerLSN { SQLServerLSN(String(1_000_000_000_000 + Int64(date.timeIntervalSince(start) * 10)))! }
        func file(_ kind: String, _ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = SampleSQLServerAdminData.utc
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            return "/var/opt/mssql/backup/\(database)_\(kind)_\(formatter.string(from: date)).\(kind == "log" ? "trn" : "bak")"
        }
        var id = database == "pugshop" ? 100 : 50
        func make(_ type: SQLServerBackupSetType, finished: Date, first: SQLServerLSN, last: SQLServerLSN, baseLSN: SQLServerLSN? = nil, size: Int64,
                  guid: UUID = UUID()) -> SQLServerBackupSet {
            id += 1
            let kind = type == .full ? "full" : type == .differential ? "differential" : "log"
            return SQLServerBackupSet(id: "history:\(id)", historyID: id, database: database, serverName: "PUGSHOP-SQL", machineName: "pugshop-sql", type: type,
                                      name: "\(database) \(kind) backup", position: 1, devices: [SQLServerBackupDevice(kind: .disk, path: file(kind, finished))],
                                      firstLSN: first, lastLSN: last, checkpointLSN: type == .log ? nil : first, databaseBackupLSN: type == .full ? nil : lsn(start),
                                      differentialBaseLSN: baseLSN, differentialBaseGUID: baseLSN == nil ? nil : fullID, backupSetGUID: guid, familyGUID: family,
                                      firstRecoveryForkGUID: fork, lastRecoveryForkGUID: fork, hasChecksums: true, recoveryModel: database == "pugshop" ? "FULL" : "SIMPLE",
                                      started: finished.addingTimeInterval(type == .full ? -95 : -20), finished: finished, size: size,
                                      compressedSize: size / 3, userName: "sa")
        }
        guard database == "pugshop" else {
            guard database == "analytics" else { return [] }
            let finished = start.addingTimeInterval(24 * 3600 + 900)
            return [make(.full, finished: finished, first: lsn(finished.addingTimeInterval(-60)), last: lsn(finished), size: 12_582_912)]
        }
        var sets = [make(.full, finished: start, first: lsn(start.addingTimeInterval(-120)), last: lsn(start), size: 67_108_864, guid: fullID)]
        var previous = lsn(start.addingTimeInterval(-120))
        var step = 1
        while true {
            let finished = start.addingTimeInterval(Double(step) * 6 * 3600)
            guard finished < now.addingTimeInterval(-600) else { break }
            sets.append(make(.log, finished: finished, first: previous, last: lsn(finished), size: 2_097_152 + Int64(step) * 65_536))
            previous = lsn(finished)
            if step % 4 == 0 {
                let differential = finished.addingTimeInterval(300)
                sets.append(make(.differential, finished: differential, first: lsn(differential.addingTimeInterval(-60)), last: lsn(differential),
                                 baseLSN: lsn(start.addingTimeInterval(-120)), size: 8_388_608))
            }
            step += 1
        }
        return sets
    }
}

// MARK: SQL Server Agent

/// The sample's SQL Server Agent: the jobs the explorer lists (a nightly backup, index maintenance running now, a disabled
/// purge that once took 102 hours), with their steps and shared schedules.
nonisolated enum SampleAgent {
    struct Step {
        let name: String
        let subsystem: String
        let command: String
        let database: String
    }

    struct Job {
        let id: UUID
        let name: String
        let description: String
        let category: String
        let isEnabled: Bool
        let isRunning: Bool
        let lastOutcome: String
        let lastRun: Date?
        let lastDuration: Int
        let lastMessage: String
        let nextRun: Date?
        let steps: [Step]
        let scheduleIDs: [Int]
    }

    static var jobs: [Job] {
        let now = SampleSQLServerAdminData.now
        let calendar: Calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = SampleSQLServerAdminData.utc
            return calendar
        }()
        let tomorrow2am = calendar.date(bySettingHour: 2, minute: 0, second: 0, of: now.addingTimeInterval(86_400))
        return [
            Job(id: UUID(uuidString: "5A9D7E4C-2B1F-4E3A-9C8D-1F2E3D4C5B6A")!, name: "Nightly pugshop backup", description: "Backs up pugshop in full every night.",
                category: "Database Maintenance", isEnabled: true, isRunning: false, lastOutcome: "1", lastRun: now.addingTimeInterval(-7 * 3600), lastDuration: 52,
                lastMessage: "The job succeeded.  The Job was invoked by Schedule 1 (Nightly 02:00).  The last step to run was step 2 (Verify the backup).",
                nextRun: tomorrow2am,
                steps: [Step(name: "Back up pugshop", subsystem: "TSQL", command: "BACKUP DATABASE [pugshop] TO DISK = N'/var/opt/mssql/backup/pugshop_nightly.bak'\n    WITH INIT, CHECKSUM, COMPRESSION, STATS = 10;", database: "master"),
                        Step(name: "Verify the backup", subsystem: "TSQL", command: "RESTORE VERIFYONLY FROM DISK = N'/var/opt/mssql/backup/pugshop_nightly.bak' WITH CHECKSUM;", database: "master")],
                scheduleIDs: [1]),
            Job(id: UUID(uuidString: "8C3B2A1D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!, name: "Index maintenance", description: "Reorganizes and rebuilds fragmented indexes.",
                category: "Database Maintenance", isEnabled: true, isRunning: true, lastOutcome: "0", lastRun: now.addingTimeInterval(-25 * 3600), lastDuration: 1314,
                lastMessage: "The job failed.  The Job was invoked by Schedule 2 (Weekly Sunday).  The last step to run was step 2 (Rebuild indexes).",
                nextRun: now.addingTimeInterval(5 * 86_400),
                steps: [Step(name: "Update statistics", subsystem: "TSQL", command: "EXEC sys.sp_updatestats;", database: "pugshop"),
                        Step(name: "Rebuild indexes", subsystem: "TSQL", command: "ALTER INDEX ALL ON dbo.Orders REBUILD;", database: "pugshop"),
                        Step(name: "Copy the report", subsystem: "CmdExec", command: "cp /var/opt/mssql/log/maintenance.txt /mnt/reports/", database: "master")],
                scheduleIDs: [2]),
            Job(id: UUID(uuidString: "1E2D3C4B-5A69-4788-9776-655443322110")!, name: "Purge old page views", description: "Deletes page views older than a year.",
                category: "[Uncategorized (Local)]", isEnabled: false, isRunning: false, lastOutcome: "1", lastRun: now.addingTimeInterval(-40 * 86_400),
                lastDuration: 1_023_000, lastMessage: "The job succeeded.  The Job was invoked by User sa.  The last step to run was step 1 (Delete old rows).",
                nextRun: nil,
                steps: [Step(name: "Delete old rows", subsystem: "TSQL", command: "DELETE TOP (10000) FROM dbo.PageViews WHERE ViewedAt < DATEADD(YEAR, -1, SYSDATETIME());", database: "analytics")],
                scheduleIDs: [3]),
        ]
    }

    static var sharedSchedules: [SQLServerAgentSchedule] {
        let start = SQLServerAgentDay(year: 2026, month: 1, day: 1)
        return [
            SQLServerAgentSchedule(id: 1, name: "Nightly 02:00", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)), startDate: start, jobCount: 1),
            SQLServerAgentSchedule(id: 2, name: "Weekly Sunday", frequency: .weekly(every: 1, on: [.sunday]), dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)),
                                   startDate: start, jobCount: 1),
            SQLServerAgentSchedule(id: 3, name: "Every 15 minutes", frequency: .daily(every: 1),
                                   dailyFrequency: .every(15, .minutes, from: .midnight, to: .endOfDay), startDate: start, jobCount: 1),
        ]
    }
}

// MARK: Extended Events

/// The sample's Extended Events: the event library, events' fields, what targets hold, and ring buffers that fill as
/// they're read (a running session's, and the Query Profiler's), so live data has something new each time.
nonisolated enum SampleXE {
    /// How many times each session's ring buffer was read live.
    private static let readings = OSAllocatedUnfairLock(initialState: [String: Int]())

    static func library() -> [RelationalEvent] {
        let events: [[String?]] = [
            ["sqlserver", "attention", "Occurs when an attention signal is received", "execution", "Analytic"],
            ["sqlserver", "blocked_process_report", "Occurs when a task has been blocked longer than the blocked process threshold", "errors", "Analytic"],
            ["sqlserver", "error_reported", "Occurs when an error is reported", "errors", "Admin"],
            ["sqlserver", "existing_connection", "Occurs for each connection already open when the session starts", "session", "Analytic"],
            ["sqlserver", "login", "Occurs when a successful connection is made", "session", "Analytic"],
            ["sqlserver", "logout", "Occurs when a connection is closed", "session", "Analytic"],
            ["sqlserver", "rpc_completed", "Occurs when a remote procedure call has completed", "execution", "Analytic"],
            ["sqlserver", "rpc_starting", "Occurs when a remote procedure call has started", "execution", "Analytic"],
            ["sqlserver", "sp_statement_completed", "Occurs when a statement inside a stored procedure has completed", "execution", "Analytic"],
            ["sqlserver", "sql_batch_completed", "Occurs when a Transact-SQL batch has finished executing", "execution", "Analytic"],
            ["sqlserver", "sql_batch_starting", "Occurs when a Transact-SQL batch has started executing", "execution", "Analytic"],
            ["sqlserver", "sql_statement_completed", "Occurs when a Transact-SQL statement has completed", "execution", "Analytic"],
            ["sqlos", "wait_completed", "Occurs when a wait has completed", "wait", "Debug"],
            ["sqlserver", "xml_deadlock_report", "Produces a deadlock report in XML", "errors", "Admin"],
        ]
        var objects: [[String?]] = []
        for (package, name, description) in [("package0", "event_sequence", "Collect event sequence number"), ("sqlserver", "client_app_name", "Collect client application name"),
                                              ("sqlserver", "client_hostname", "Collect client hostname"), ("sqlserver", "client_pid", "Collect client process ID"),
                                              ("sqlserver", "database_name", "Collect database name"), ("sqlserver", "nt_username", "Collect NT username"),
                                              ("sqlserver", "plan_handle", "Collect plan handle"), ("sqlserver", "query_hash", "Collect query hash"),
                                              ("sqlserver", "server_principal_name", "Collect server principal name"), ("sqlserver", "session_id", "Collect session ID"),
                                              ("sqlserver", "sql_text", "Collect SQL text"), ("sqlserver", "username", "Collect username")] {
            objects.append([package, name, description, "action"])
        }
        for (name, description) in [("event_counter", "Use the event_counter target to count the number of occurrences of each event in the event session."),
                                    ("event_file", "Use the event_file target to save the event data to an XEL file."),
                                    ("histogram", "Use the histogram target to aggregate event data based on a specific event data field or action."),
                                    ("pair_matching", "Pairing target"),
                                    ("ring_buffer", "Asynchronous ring buffer target.")] {
            objects.append(["package0", name, description, "target"])
        }
        for (package, name) in [("package0", "equal_boolean"), ("package0", "equal_uint64"), ("package0", "greater_than_uint64"), ("package0", "less_than_uint64"),
                                ("sqlserver", "equal_i_sql_unicode_string"), ("sqlserver", "like_i_sql_unicode_string")] {
            objects.append([package, name, "Comparator", "pred_compare"])
        }
        for name in ["client_app_name", "database_id", "database_name", "is_system", "server_principal_name", "session_id", "sql_text", "username"] {
            objects.append(["sqlserver", name, "Get the current \(name.replacingOccurrences(of: "_", with: " "))", "pred_source"])
        }
        let parameters: [[String?]] = [
            ["package0", "event_file", "filename", "unicode_string_ptr", nil, "Specifies the location and file name of the log", "mandatory"],
            ["package0", "event_file", "max_file_size", "uint64", "1024", "Maximum file size in MB", nil],
            ["package0", "event_file", "max_rollover_files", "uint32", "5", "Maximum number of files to retain", nil],
            ["package0", "histogram", "filtering_event_name", "unicode_string_ptr", nil, "Event name to filter on", nil],
            ["package0", "histogram", "slots", "uint32", "256", "Maximum number of buckets", nil],
            ["package0", "histogram", "source", "unicode_string_ptr", nil, "Event column or action to bucket on", "mandatory"],
            ["package0", "histogram", "source_type", "int32", "1", "0 for an event column, 1 for an action", nil],
            ["package0", "ring_buffer", "max_events_limit", "uint32", "1000", "Maximum number of events to keep", nil],
            ["package0", "ring_buffer", "max_memory", "uint32", "0", "Maximum amount of memory in KB to use", nil],
        ]
        return SampleSQLServerAdminData.table(["package", "name", "description", "category", "channel"], events)
            + SampleSQLServerAdminData.table(["package", "name", "description", "object_type"], objects)
            + SampleSQLServerAdminData.table(["package", "object_name", "name", "type_name", "column_value", "description", "capabilities_desc"], parameters)
    }

    static func columns(_ event: String) -> [RelationalEvent] {
        var data: [(String, String)] = [("duration", "uint64"), ("cpu_time", "uint64"), ("logical_reads", "uint64"), ("physical_reads", "uint64"),
                                        ("writes", "uint64"), ("row_count", "uint64"), ("result", "map_value")]
        var settable: [(String, String)] = []
        switch event {
        case "sql_batch_completed", "sql_batch_starting":
            data.append(("batch_text", "unicode_string"))
            settable = [("collect_batch_text", "1")]
        case "rpc_completed", "rpc_starting":
            data += [("object_name", "unicode_string"), ("statement", "unicode_string")]
            settable = [("collect_statement", "1"), ("collect_data_stream", "0"), ("collect_output_parameters", "0")]
        case "error_reported":
            data = [("error_number", "int32"), ("severity", "int32"), ("state", "int32"), ("user_defined", "boolean"), ("message", "unicode_string")]
        case "login":
            data = [("is_cached", "boolean"), ("options_text", "unicode_string")]
            settable = [("collect_options_text", "0")]
        default:
            break
        }
        let rows: [[String?]] = data.map { [$0.0, $0.1, "data", nil, "The \($0.0.replacingOccurrences(of: "_", with: " "))", nil] }
            + settable.map { [$0.0, "boolean", "customizable", $0.1, "Collects \($0.0.dropFirst(8).replacingOccurrences(of: "_", with: " "))", nil] }
        return SampleSQLServerAdminData.table(["name", "type_name", "column_type", "column_value", "description", "capabilities_desc"], rows)
    }

    /// An event as event XML writes it.
    static func eventXML(_ name: String, package: String = "sqlserver", at date: Date, fields: [(String, String)], actions: [(String, String, String)]) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let stamp = SampleSQLServerAdminData.stamp(date) + "Z"
        var xml = "<event name=\"\(name)\" package=\"\(package)\" timestamp=\"\(stamp)\">"
        for (field, value) in fields { xml += "<data name=\"\(field)\"><value>\(escape(value))</value></data>" }
        for (actionPackage, action, value) in actions { xml += "<action name=\"\(action)\" package=\"\(actionPackage)\"><value>\(escape(value))</value></action>" }
        return xml + "</event>"
    }

    static let statements = ["SELECT c.Name, o.OrderID, o.OrderedAt, o.Total FROM dbo.Orders AS o JOIN dbo.Customers AS c ON c.CustomerID = o.CustomerID WHERE o.Total > 100 ORDER BY o.OrderedAt DESC",
                             "EXEC dbo.usp_PlaceOrder @CustomerID = 3, @ProductID = 2, @Quantity = 1",
                             "SELECT TOP (20) * FROM dbo.Products WHERE InStock = 1 ORDER BY Name",
                             "UPDATE dbo.Orders SET Status = N'shipped' WHERE OrderID = 4",
                             "SELECT COUNT(*) FROM dbo.OrderLines"]

    /// The events of the `count`th reading of a session's ring buffer: the newest 40 of a stream that grows by three each
    /// reading.
    static func ringBufferEvents(for session: String, count: Int) -> [String] {
        let total = 4 + 3 * count
        let now = Date()
        let isErrors = session.contains("errors")
        return (max(1, total - 39)...total).map { sequence in
            let at = now.addingTimeInterval(-Double(total - sequence) * 0.7)
            let common: [(String, String, String)] = [("package0", "event_sequence", String(sequence)), ("sqlserver", "client_app_name", sequence % 3 == 0 ? "Pug Reports" : "Pug Shop Web"),
                                                      ("sqlserver", "client_hostname", "web-\(sequence % 2 + 1)"), ("sqlserver", "database_name", "pugshop"),
                                                      ("sqlserver", "server_principal_name", "pug"), ("sqlserver", "session_id", String(60 + sequence % 7))]
            if isErrors {
                return eventXML("error_reported", at: at, fields: [("error_number", "547"), ("severity", "16"), ("state", "0"),
                                                                    ("message", "The DELETE statement conflicted with the REFERENCE constraint \"FK_Orders_Customers\".")],
                                actions: common + [("sqlserver", "sql_text", "DELETE FROM dbo.Customers WHERE CustomerID = 2")])
            }
            let statement = statements[sequence % statements.count]
            let isRPC = statement.hasPrefix("EXEC")
            let duration = String(1_200 + (sequence * 7_919) % 48_000)
            return eventXML(isRPC ? "rpc_completed" : "sql_batch_completed", at: at,
                            fields: [("duration", duration), ("cpu_time", String(Int(duration)! / 2)), ("logical_reads", String(12 + sequence % 40)), ("writes", isRPC ? "2" : "0"),
                                     ("row_count", String(sequence % 25)), ("result", "OK"), (isRPC ? "statement" : "batch_text", statement)],
                            actions: common + [("sqlserver", "nt_username", ""), ("sqlserver", "client_pid", "4242")])
        }
    }

    static func ringBufferXML(_ events: [String], dropped: Int = 0) -> String {
        "<RingBufferTarget truncated=\"0\" processingTime=\"0\" totalEventsProcessed=\"\(events.count)\" eventCount=\"\(events.count)\" droppedCount=\"\(dropped)\" memoryUsed=\"20480\">"
            + events.joined() + "</RingBufferTarget>"
    }

    static func liveRingBuffer(_ key: String) -> [RelationalEvent] {
        let name = SampleSQLServerAdminData.literal(after: "where s.name = n'", in: key) ?? ""
        let running = name.hasPrefix("puggledb_profiler_") || ["pugshop_errors", "system_health", "pugshop_waits"].contains(name) || name.hasPrefix("puggledb_t_")
        guard running else { return SampleSQLServerAdminData.table(["target_data", "dropped_event_count"], []) }
        let count = readings.withLock { readings in
            defer { readings[name, default: 0] += 1 }
            return readings[name, default: 0]
        }
        return SampleSQLServerAdminData.table(["target_data", "dropped_event_count"],
                                              [[ringBufferXML(ringBufferEvents(for: name, count: count)), name == "pugshop_errors" ? "3" : "0"]])
    }

    static func targetData(_ key: String) -> [RelationalEvent] {
        let name = SampleSQLServerAdminData.literal(after: "where s.name = n'", in: key) ?? ""
        let target = SampleSQLServerAdminData.literal(after: "t.target_name = n'", in: key) ?? ""
        guard ["pugshop_errors", "system_health", "pugshop_waits"].contains(name) else { return SampleSQLServerAdminData.table(["target_data"], []) }
        let xml: String
        switch target {
        case "ring_buffer": xml = ringBufferXML(ringBufferEvents(for: name, count: 1))
        case "event_file":
            xml = "<EventFileTarget truncated=\"0\"><Buffers logged=\"12\" dropped=\"0\" /><File name=\"/var/opt/mssql/log/system_health_0_134404567938790000.xel\" /></EventFileTarget>"
        case "histogram":
            xml = "<HistogramTarget truncated=\"0\" buckets=\"256\"><Slot count=\"42\"><value>pugshop</value></Slot><Slot count=\"7\"><value>analytics</value></Slot></HistogramTarget>"
        case "event_counter":
            xml = "<CounterTarget truncated=\"0\"><Packages><Package name=\"sqlserver\"><Event name=\"error_reported\" count=\"118\" /></Package></Packages></CounterTarget>"
        default:
            return SampleSQLServerAdminData.table(["target_data"], [])
        }
        return SampleSQLServerAdminData.table(["target_data"], [[xml]])
    }

    static func fileReading() -> [RelationalEvent] {
        let at = Date().addingTimeInterval(-3600)
        let rows: [[String?]] = (0..<2).map { index in
            ["sql_batch_completed", eventXML("sql_batch_completed", at: at.addingTimeInterval(Double(index) * 60),
                                             fields: [("duration", "2400000"), ("batch_text", statements[0])], actions: [("sqlserver", "database_name", "pugshop")]),
             "/var/opt/mssql/log/slow_queries_0_134404567938790000.xel", String(4096 * (index + 1))]
        }
        return SampleSQLServerAdminData.table(["running", "dropped_event_count"], [["0", nil]])
            + SampleSQLServerAdminData.table(["object_name", "event_data", "file_name", "file_offset"], rows)
    }

    /// A Query Profiler session a crash left behind (its connection, 77, is gone), for the clean-up to drop.
    static func leftovers() -> [RelationalEvent] {
        SampleSQLServerAdminData.table(["sees_all"], [["1"]])
            + SampleSQLServerAdminData.table(["name"], [["puggledb_profiler_77_20261130081500123"]])
            + SampleSQLServerAdminData.table(["session_id", "login_time"], [["51", "2026-11-30 08:00:00.000"], ["52", "2026-11-30 08:00:01.000"]])
    }
}

// MARK: Query Store

/// The sample's Query Store in pugshop: four queries over the last month (917 is the Plans area's, with plans 9171 and
/// 9172, the second forced), a regression, waits by category and hints on one query.
nonisolated enum SampleQueryStore {
    struct Query {
        let id: Int64
        let object: String?
        let text: String
        let planIDs: [Int64]
        let executions: Double
        let totalMicroseconds: Double
    }

    static let queries = [
        Query(id: 917, object: nil, text: SampleSQLServerPlans.joinSQL, planIDs: [9171, 9172], executions: 1_840, totalMicroseconds: 96_400_000),
        Query(id: 918, object: nil, text: "SELECT * FROM dbo.Products WHERE Price > @p", planIDs: [9181], executions: 12_200, totalMicroseconds: 31_200_000),
        Query(id: 919, object: "dbo.usp_PlaceOrder", text: "UPDATE dbo.Orders SET Status = @s WHERE OrderID = @id", planIDs: [9191], executions: 640, totalMicroseconds: 12_800_000),
        Query(id: 920, object: nil, text: "SELECT COUNT(*) FROM dbo.OrderLines", planIDs: [9201, 9202], executions: 85, totalMicroseconds: 4_100_000),
    ]

    static var nowMilliseconds: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func status() -> [RelationalEvent] {
        let columns = ["desired_state_desc", "actual_state_desc", "readonly_reason", "current_storage_size_mb", "max_storage_size_mb", "flush_interval_seconds",
                       "interval_length_minutes", "stale_query_threshold_days", "max_plans_per_query", "query_capture_mode_desc", "size_based_cleanup_mode_desc",
                       "wait_stats_capture_mode_desc", "capture_policy_execution_count", "capture_policy_total_compile_cpu_time_ms",
                       "capture_policy_total_execution_cpu_time_ms", "capture_policy_stale_threshold_hours", "actual_state_additional_info"]
        return SampleSQLServerAdminData.table(columns, [["READ_WRITE", "READ_WRITE", "0", "112", "1000", "900", "60", "30", "200", "AUTO", "AUTO", "ON", "30",
                                                          "1000", "100", "24", nil]])
    }

    static func topQueries(waits: Bool) -> [RelationalEvent] {
        let columns = ["query_id", "object_name", "query_sql_text", "executions", "plan_count", "total_value", "avg_value", "min_value", "max_value", "stdev_value",
                       "last_run_ms"]
        let shown = waits ? Array(queries.prefix(2)) : queries
        let now = nowMilliseconds
        let rows: [[String?]] = shown.map { query -> [String?] in
            let total: Double = waits ? query.totalMicroseconds / 4_000 : query.totalMicroseconds
            let average: Double = total / max(query.executions, 1)
            let lastRun: Int64 = now - (120_000 * query.id) % 3_600_000
            return [String(query.id), query.object, query.text, String(query.executions), String(query.planIDs.count), String(total), String(average),
                    String(average / 4), String(average * 6), String(average / 2), String(lastRun)]
        }
        return SampleSQLServerAdminData.table(columns, rows)
    }

    static func regressions() -> [RelationalEvent] {
        SampleSQLServerAdminData.table(["query_id", "object_name", "query_sql_text", "recent_value", "history_value", "recent_executions", "history_executions",
                                        "plan_count", "regression"],
                                       [["917", nil, queries[0].text, "84000", "31000", "120", "1840", "2", "6360000"],
                                        ["919", "dbo.usp_PlaceOrder", queries[2].text, "36000", "20000", "40", "640", "1", "640000"]])
    }

    static func intervals() -> [RelationalEvent] {
        let columns = ["start_ms", "end_ms", "executions", "total_duration", "total_cpuTime", "total_clrTime", "total_logicalReads", "total_logicalWrites",
                       "total_physicalReads", "total_rowCount"]
        let hour: Int64 = 3_600_000
        let end = nowMilliseconds / hour * hour
        let rows: [[String?]] = (0..<(30 * 4)).map { index -> [String?] in
            let start: Int64 = end - Int64(30 * 4 - index) * 6 * hour
            let wave: Double = 1 + Double((index * 37) % 11) / 10
            let executions = String(Int(400 * wave))
            let duration = String(9_000_000 * wave)
            let cpu = String(4_100_000 * wave)
            let reads = String(52_000 * wave)
            return [String(start), String(start + hour), executions, duration, cpu, "0", reads, String(800 * wave), String(1_200 * wave), String(Int(9_000 * wave))]
        }
        return SampleSQLServerAdminData.table(columns, rows)
    }

    static let planColumns = ["plan_id", "query_id", "is_forced_plan", "plan_forcing_type_desc", "force_failure_count", "last_force_failure_reason_desc",
                              "is_parallel_plan", "compatibility_level", "last_run_ms"]

    static func forcedPlans() -> [RelationalEvent] {
        SampleSQLServerAdminData.table(planColumns + ["query_sql_text", "object_name"],
                                       [["9172", "917", "1", "MANUAL", "0", "NONE", "0", "160", String(nowMilliseconds - 600_000), queries[0].text, nil]])
    }

    static func waitCategories() -> [RelationalEvent] {
        SampleSQLServerAdminData.table(["wait_category", "wait_category_desc", "total_ms", "max_ms", "avg_ms"],
                                       [["1", "CPU", "52000", "840", "2.1"], ["3", "Lock", "12000", "4200", "9.6"], ["6", "Buffer IO", "6800", "310", "0.8"],
                                        ["14", "Network IO", "2100", "95", "0.2"]])
    }

    /// The query a key names (`p.query_id = 917`).
    static func queryID(after prefix: String, in key: String) -> Int64? {
        guard let range = key.range(of: prefix) else { return nil }
        return Int64(key[range.upperBound...].prefix { $0.isNumber })
    }

    static func planSummary(_ key: String) -> [RelationalEvent] {
        let columns = ["plan_id", "is_forced", "start_ms", "end_ms", "execution_type", "executions", "avg_value", "min_value", "max_value", "stdev_value"]
        guard let id = queryID(after: "where p.query_id = ", in: key), let query = queries.first(where: { $0.id == id }) else {
            return SampleSQLServerAdminData.table(columns, [])
        }
        let hour: Int64 = 3_600_000
        let end = nowMilliseconds / hour * hour
        var rows: [[String?]] = []
        for index in 0..<24 {
            let start = end - Int64(24 - index) * hour
            for (position, plan) in query.planIDs.enumerated() {
                // The first plan runs the first half of the day, the second (forced, when there are two) after it, faster.
                guard query.planIDs.count == 1 || (position == 0 ? index < 12 : index >= 12) else { continue }
                let average: Double = position == 0 ? 52_000 + Double((index * 13) % 7) * 4_000 : 18_000 + Double((index * 7) % 5) * 1_500
                let forced: String = position == 1 && query.id == 917 ? "1" : "0"
                let runs = String(60 + index % 9)
                let row: [String?] = [String(plan), forced, String(start), String(start + hour), "Regular", runs, String(average), String(average / 3),
                                      String(average * 4), String(average / 5)]
                rows.append(row)
            }
        }
        return SampleSQLServerAdminData.table(columns, rows)
    }

    static func plans(_ key: String) -> [RelationalEvent] {
        guard let id = queryID(after: "where p.query_id = ", in: key), let query = queries.first(where: { $0.id == id }) else {
            return SampleSQLServerAdminData.table(planColumns, [])
        }
        let lastRun = String(nowMilliseconds - 300_000)
        let rows: [[String?]] = query.planIDs.map { plan -> [String?] in [String(plan), String(query.id), "0", "NONE", "0", "NONE", "0", "160", lastRun] }
        return SampleSQLServerAdminData.table(planColumns, rows)
    }

    static func text(_ key: String) -> [RelationalEvent] {
        let id = queryID(after: "where q.query_id = ", in: key)
        let rows: [[String?]] = queries.filter { $0.id == id }.map { query -> [String?] in [query.text] }
        return SampleSQLServerAdminData.table(["query_sql_text"], rows)
    }

    static func find(_ key: String) -> [RelationalEvent] {
        var pattern = SampleSQLServerAdminData.literal(after: "where qt.query_sql_text like n'", in: key) ?? ""
        pattern = pattern.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "[[]", with: "[").replacingOccurrences(of: "[_]", with: "_")
        let found = queries.filter { $0.text.lowercased().contains(pattern) }
        let lastRun = String(nowMilliseconds - 60_000)
        let rows: [[String?]] = found.map { query -> [String?] in [String(query.id), query.object, query.text, String(query.planIDs.count), lastRun] }
        return SampleSQLServerAdminData.table(["query_id", "object_name", "query_sql_text", "plan_count", "last_run_ms"], rows)
    }

    static func hints() -> [RelationalEvent] {
        SampleSQLServerAdminData.table(["query_hint_id", "query_id", "query_hint_text", "last_query_hint_failure_reason_desc", "query_hint_failure_count", "source_desc"],
                                       [["1", "918", "OPTION(RECOMPILE)", "NONE", "0", "User"]])
    }
}
#endif
