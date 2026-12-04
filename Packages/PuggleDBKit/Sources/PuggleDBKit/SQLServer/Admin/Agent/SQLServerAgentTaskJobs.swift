import Foundation

/// PuggleDB’s backup and maintenance tasks made into SQL Server Agent jobs (“schedule on the server”), so they run on the
/// server around the clock rather than only while PuggleDB is open. The jobs are plain T-SQL steps, shown before
/// they’re made, and appear in the Agent tab like any other.
public enum SQLServerAgentTaskJobs {
    /// Why tasks can’t be scheduled on this server, as a sentence; nil when they can.
    public static func unavailableReason(server: SQLServerServerInfo) -> String? {
        SQLServerAgent.unavailableReason(server: server)
    }

    // MARK: Backups

    /// A job that backs up as `task` does, its file named when the job runs, in the server’s time, from the task’s
    /// template; then verified when the task verifies. Throws a sentence when the backup couldn’t be taken here.
    public static func backupJob(_ task: SQLServerBackupTask, name: String, schedules: [SQLServerAgentSchedule], folders: SQLServerServerFolders?,
                                 server: SQLServerServerInfo) throws -> SQLServerAgentJobDraft {
        let step = SQLServerAgentStep(id: 1, name: "Back up \(task.database)", command: try backupStepSQL(task, folders: folders, server: server), database: "master",
                                      flags: .outputToStepHistory)
        return SQLServerAgentJobDraft(name: name, description: "Made by PuggleDB from its task: " + SQLServerBackupTask.summaryText(task) + ".", steps: [step],
                                      schedules: schedules)
    }

    /// The T-SQL a backup job’s step runs: the file name made from the template with the server’s clock, the BACKUP, and
    /// the verification.
    public static func backupStepSQL(_ task: SQLServerBackupTask, folders: SQLServerServerFolders?, server: SQLServerServerInfo) throws -> String {
        if let reason = unavailableReason(server: server) { throw SQLServerToolsError(.unavailable, reason) }
        // The options with a placeholder file, to check them and write the statement.
        let clock = SQLServerServerClock(now: Date())
        let sample = SQLServerBackup.options(for: task, folders: folders, serverName: server.serverName, at: clock.now, clock: clock)
        if let problem = SQLServerBackup.problems(sample, facts: nil, server: server).first { throw SQLServerToolsError(.invalid, problem) }
        guard let destination = sample.destinations.first else { throw SQLServerToolsError(.invalid, "Choose where the backup goes.") }
        let isURL = destination.kind == .url
        let folder = isURL ? String(destination.path[..<(destination.path.unicodeScalars.lastIndex(of: "/") ?? destination.path.endIndex)]) + "/"
            : SQLServerServerPath.join(SQLServerServerPath.folder(of: destination.path), "", style: folders?.style ?? SQLServerPathStyle(server: server))
        let template = task.fileNameTemplate.trimmingCharacters(in: .whitespaces).isEmpty ? "{database}_{kind}_{date}_{time}.{extension}" : task.fileNameTemplate
        let two = { (part: String) in "RIGHT(N'0' + CONVERT(nvarchar(2), DATEPART(\(part), @now)), 2)" }
        let replacements: [(String, String)] = [
            ("{database}", AdminDataSQL.literal(SQLServerServerPath.safeFileName(task.database))), ("{kind}", AdminDataSQL.literal(task.kind.rawValue)),
            ("{date}", "CONVERT(char(10), @now, 23)"), ("{time}", "REPLACE(CONVERT(char(8), @now, 108), N':', N'-')"),
            ("{year}", "CONVERT(char(4), DATEPART(year, @now))"), ("{month}", two("month")), ("{day}", two("day")), ("{hour}", two("hour")),
            ("{minute}", two("minute")), ("{second}", two("second")), ("{server}", "REPLACE(@@SERVERNAME, N'\\', N'_')"),
            ("{extension}", AdminDataSQL.literal(task.kind == .log ? "trn" : "bak")),
        ]
        var lines = ["DECLARE @now datetime2(0) = SYSDATETIME();", "DECLARE @name nvarchar(4000) = \(AdminDataSQL.literal(template));"]
        lines += replacements.map { "SET @name = REPLACE(@name, \(AdminDataSQL.literal($0.0)), \($0.1));" }
        lines.append("DECLARE @path nvarchar(4000) = \(AdminDataSQL.literal(folder)) + @name;")
        var options = sample
        options.statsPercent = 10
        var variables = TSQLVariables()
        lines.append(SQLServerBackup.backupStatement(options, clock: nil, devices: (isURL ? "URL" : "DISK") + " = @path", variables: &variables))
        if task.verify {
            lines.append("""
                DECLARE @position int = (SELECT TOP (1) bs.position FROM msdb.dbo.backupset AS bs
                                         JOIN msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id
                                         WHERE bs.database_name = \(AdminDataSQL.literal(task.database)) AND bmf.physical_device_name = @path
                                         ORDER BY bs.backup_set_id DESC);
                IF @position IS NULL
                    RAISERROR(N'The backup can’t be verified: msdb’s backup history has no record of it.', 16, 1);
                ELSE
                    RESTORE VERIFYONLY FROM \(isURL ? "URL" : "DISK") = @path WITH FILE = @position\(task.checksum ? ", CHECKSUM" : "");
                """)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Maintenance

    /// A job that maintains as `task` does: a step for each part chosen (integrity, indexes, statistics), in that order,
    /// each going on to the next when it succeeds; a step that finds problems fails the job, with what it found in the
    /// step’s history.
    public static func maintenanceJob(_ task: SQLServerMaintenanceTask, name: String, schedules: [SQLServerAgentSchedule],
                                      server: SQLServerServerInfo) throws -> SQLServerAgentJobDraft {
        if let reason = unavailableReason(server: server) { throw SQLServerToolsError(.unavailable, reason) }
        var parts: [(String, String)] = []
        if task.checksIntegrity { parts.append(("Check integrity", integrityStepSQL(task))) }
        if task.maintainsIndexes { parts.append(("Maintain indexes", indexStepSQL(task, server: server))) }
        if task.updatesStatistics { parts.append(("Update statistics", statisticsStepSQL(task))) }
        guard !parts.isEmpty else { throw SQLServerToolsError(.invalid, "The task does no maintenance: choose integrity checks, indexes or statistics.") }
        let steps = parts.enumerated().map { index, part in
            SQLServerAgentStep(id: index + 1, name: part.0, command: part.1, database: "master",
                               onSuccess: index == parts.count - 1 ? .quitWithSuccess : .goToNextStep, onFailure: .quitWithFailure, flags: .outputToStepHistory)
        }
        let summary = task.summary(connectionName: { _ in nil })
        return SQLServerAgentJobDraft(name: name, description: "Made by PuggleDB from its task: " + summary + ".", steps: steps, schedules: schedules)
    }

    /// DBCC CHECKDB on each of the task’s databases (or every user database online), physical only when the task asks.
    public static func integrityStepSQL(_ task: SQLServerMaintenanceTask) -> String {
        let inner = "DBCC CHECKDB WITH NO_INFOMSGS, ALL_ERRORMSGS\(task.physicalOnly ? ", PHYSICAL_ONLY" : "");"
        return eachDatabase(task.databases, includesReadOnly: true, inner: inner, failure: "DBCC CHECKDB found problems")
    }

    /// Reorganizes the rowstore indexes fragmented above the task’s threshold and rebuilds those above its rebuild
    /// threshold (online where the edition allows it, and the task asks), leaving small indexes alone.
    public static func indexStepSQL(_ task: SQLServerMaintenanceTask, server: SQLServerServerInfo) -> String {
        let online = task.rebuildsOnline && (server.engineEdition == .enterprise || server.engineEdition.isCloud) ? " WITH (ONLINE = ON)" : ""
        let inner = """
            DECLARE @command nvarchar(max);
            DECLARE indexes CURSOR LOCAL FAST_FORWARD FOR
                SELECT N'ALTER INDEX ' + QUOTENAME(i.name) + N' ON ' + QUOTENAME(s.name) + N'.' + QUOTENAME(o.name)
                       + CASE WHEN MAX(ps.avg_fragmentation_in_percent) >= \(number(task.rebuildAbove)) THEN N' REBUILD\(online)' ELSE N' REORGANIZE' END
                FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, N'LIMITED') AS ps
                JOIN sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
                JOIN sys.objects AS o ON o.object_id = i.object_id
                JOIN sys.schemas AS s ON s.schema_id = o.schema_id
                WHERE i.type IN (1, 2) AND i.is_disabled = 0 AND i.is_hypothetical = 0 AND o.is_ms_shipped = 0 AND ps.alloc_unit_type_desc = N'IN_ROW_DATA'
                GROUP BY i.name, s.name, o.name
                HAVING SUM(ps.page_count) >= \(max(task.minimumPageCount, 0)) AND MAX(ps.avg_fragmentation_in_percent) >= \(number(task.reorganizeAbove));
            OPEN indexes;
            FETCH NEXT FROM indexes INTO @command;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                PRINT @command;
                EXEC (@command);
                FETCH NEXT FROM indexes INTO @command;
            END
            CLOSE indexes;
            DEALLOCATE indexes;
            """
        return eachDatabase(task.databases, includesReadOnly: false, inner: inner, failure: "Index maintenance failed")
    }

    /// Updates statistics in each database: those with changes from a sample (`sp_updatestats`), or every table’s from
    /// every row when the task asks for a full scan.
    public static func statisticsStepSQL(_ task: SQLServerMaintenanceTask) -> String {
        let inner = task.statisticsFullScan ? """
            DECLARE @command nvarchar(max);
            DECLARE tables CURSOR LOCAL FAST_FORWARD FOR
                SELECT N'UPDATE STATISTICS ' + QUOTENAME(s.name) + N'.' + QUOTENAME(t.name) + N' WITH FULLSCAN'
                FROM sys.tables AS t JOIN sys.schemas AS s ON s.schema_id = t.schema_id
                WHERE t.is_ms_shipped = 0;
            OPEN tables;
            FETCH NEXT FROM tables INTO @command;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                EXEC (@command);
                FETCH NEXT FROM tables INTO @command;
            END
            CLOSE tables;
            DEALLOCATE tables;
            """ : "EXEC sys.sp_updatestats;"
        return eachDatabase(task.databases, includesReadOnly: false, inner: inner, failure: "Updating statistics failed")
    }

    // MARK: Schedules

    /// SQL Server Agent schedules that run as a PuggleDB task schedule does. Times of day are kept as they are and become
    /// the server’s local times; a monthly schedule on several days becomes one schedule for each day; repeating every
    /// so many minutes keeps its phase within the day. Dates come from `calendar`.
    public static func schedules(for schedule: TaskSchedule, name: String, calendar: Calendar = .current) -> [SQLServerAgentSchedule] {
        let start = SQLServerAgentDay(schedule.start, calendar: calendar)
        let end = schedule.end.map { SQLServerAgentDay($0, calendar: calendar) }
        let startParts = calendar.dateComponents([.hour, .minute, .second], from: schedule.start)
        let startTime = SQLServerAgentTime(hour: startParts.hour ?? 0, minute: startParts.minute ?? 0, second: startParts.second ?? 0)
        func make(_ name: String, _ frequency: SQLServerAgentSchedule.Frequency, _ daily: SQLServerAgentSchedule.DailyFrequency) -> SQLServerAgentSchedule {
            SQLServerAgentSchedule(name: String(name.prefix(128)), isEnabled: schedule.isEnabled, frequency: frequency, dailyFrequency: daily, startDate: start,
                                   endDate: end)
        }
        switch schedule.recurrence {
        case .once(let date):
            let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
            var once = make(name, .once(at: SQLServerAgentTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0)),
                            .once(at: .midnight))
            once.startDate = SQLServerAgentDay(date, calendar: calendar)
            return [once]
        case .every(let minutes):
            let minutes = max(minutes, 1)
            if minutes % 1440 == 0 { return [make(name, .daily(every: minutes / 1440), .once(at: startTime))] }
            let seconds = startTime.hour * 3600 + startTime.minute * 60 + startTime.second
            let phase = seconds % (minutes * 60)
            let from = SQLServerAgentTime(hour: phase / 3600, minute: phase / 60 % 60, second: phase % 60)
            let repeating: SQLServerAgentSchedule.DailyFrequency = minutes % 60 == 0 && minutes / 60 <= 23
                ? .every(minutes / 60, .hours, from: from, to: .endOfDay) : .every(minutes, .minutes, from: from, to: .endOfDay)
            return [make(name, .daily(every: 1), repeating)]
        case .daily(let hour, let minute):
            return [make(name, .daily(every: 1), .once(at: SQLServerAgentTime(hour: hour, minute: minute)))]
        case .weekly(let weekdays, let hour, let minute):
            let days = Set(weekdays.compactMap(SQLServerAgentWeekday.init(rawValue:)))
            return [make(name, .weekly(every: 1, on: days), .once(at: SQLServerAgentTime(hour: hour, minute: minute)))]
        case .monthly(let days, let hour, let minute):
            let sorted = days.filter { (1...31).contains($0) }.sorted()
            return sorted.map { day in
                make(sorted.count == 1 ? name : "\(name) (day \(day))", .monthly(every: 1, day: day), .once(at: SQLServerAgentTime(hour: hour, minute: minute)))
            }
        }
    }

    // MARK: Pieces

    /// A step that runs `inner` in each database of `databases` (or every user database online, without snapshots and,
    /// unless `includesReadOnly`, read-only ones), one at a time; a database that fails is noted in the output and the
    /// rest go on, and the step fails at the end when any did.
    static func eachDatabase(_ databases: [String], includesReadOnly: Bool, inner: String, failure: String) -> String {
        let list = databases.isEmpty
            ? "INSERT @databases (name) SELECT name FROM sys.databases WHERE database_id > 4 AND state = 0 AND source_database_id IS NULL"
                + (includesReadOnly ? "" : " AND is_read_only = 0") + ";"
            : "INSERT @databases (name) VALUES " + databases.map { "(\(AdminDataSQL.literal($0)))" }.joined(separator: ", ") + ";"
        return """
            DECLARE @databases TABLE (name sysname PRIMARY KEY);
            \(list)
            DECLARE @db sysname, @sql nvarchar(max), @failed int = 0;
            DECLARE databases CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM @databases ORDER BY name;
            OPEN databases;
            FETCH NEXT FROM databases INTO @db;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                BEGIN TRY
                    SET @sql = N'USE ' + QUOTENAME(@db) + N';' + NCHAR(10) + \(AdminDataSQL.literal(inner));
                    EXEC sys.sp_executesql @sql;
                END TRY
                BEGIN CATCH
                    SET @failed += 1;
                    PRINT @db + N': ' + ERROR_MESSAGE();
                END CATCH;
                FETCH NEXT FROM databases INTO @db;
            END
            CLOSE databases;
            DEALLOCATE databases;
            IF @failed > 0
                RAISERROR(N'\(failure) in %d database(s): see the step’s output.', 16, 1, @failed);
            """
    }

    /// A threshold as T-SQL writes it: "30", "12.5".
    static func number(_ value: Double) -> String {
        AdminDataText.decimal(max(value, 0), digits: 2)
    }
}

extension SQLServerBackupTask {
    /// The task in a line, for a job’s description: "Back up shop (full) to /var/opt/mssql/backup".
    static func summaryText(_ task: SQLServerBackupTask) -> String {
        task.summary(connectionName: { _ in nil })
    }
}
