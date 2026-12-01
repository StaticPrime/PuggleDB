import Foundation

/// SQL Server Agent: its status, the job activity list, a job’s steps and schedules, history with decoded dates and
/// durations, alerts, operators, proxies, categories and its error log, all read from msdb; and running the changes
/// `SQLServerAgentStatements` writes. Times are the server’s local times, read with the server’s clock.
public enum SQLServerAgent {
    /// Why this server has no SQL Server Agent, as a sentence; nil when it has one (it may still be stopped: see
    /// `SQLServerAgentStatus.problem`).
    public static func unavailableReason(server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase {
            return "Azure SQL Database has no SQL Server Agent: schedule T-SQL there with elastic jobs, which are set up in Azure."
        }
        if server.engineEdition == .express { return "Express edition has no SQL Server Agent: PuggleDB’s own tasks can run backups and maintenance instead." }
        if !server.hasAgent { return "This server has no SQL Server Agent." }
        return nil
    }

    /// Why alerts aren’t available here, as a sentence; nil when they are.
    public static func alertsUnavailableReason(server: SQLServerServerInfo) -> String? {
        if server.isManagedInstance { return "Managed Instance has no SQL Server Agent alerts." }
        if SQLServerPathStyle(server: server) == .posix { return "SQL Server on Linux has no SQL Server Agent alerts." }
        return nil
    }

    /// Why proxies aren’t available here, as a sentence; nil when they are.
    public static func proxiesUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isManagedInstance ? "Managed Instance has no SQL Server Agent proxies." : nil
    }

    // MARK: Status

    /// Whether Agent runs (when the login may see other sessions), whether its procedures are turned on, and the
    /// login’s rights.
    public static func status(session: any SQLServerSession) async throws -> SQLServerAgentStatus {
        try requireAgent(session)
        let result = try await AdminDataFailure.explaining("read SQL Server Agent’s status") {
            try await session.query("""
                SELECT (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE program_name LIKE N'SQLAgent - %') AS agent_sessions,
                       HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') AS view_server_state,
                       (SELECT CONVERT(int, value_in_use) FROM sys.configurations WHERE name = N'Agent XPs') AS agent_xps,
                       IS_SRVROLEMEMBER(N'sysadmin') AS is_sysadmin, IS_MEMBER(N'SQLAgentUserRole') AS user_role,
                       IS_MEMBER(N'SQLAgentReaderRole') AS reader_role, IS_MEMBER(N'SQLAgentOperatorRole') AS operator_role
                """, in: "msdb")
        }
        guard let row = AdminDataRows(result).all.first else { throw SQLServerToolsError(.failed, "PuggleDB couldn’t read SQL Server Agent’s status.") }
        let sees = row.flag("view_server_state")
        let roles = [("user_role", "SQLAgentUserRole"), ("reader_role", "SQLAgentReaderRole"), ("operator_role", "SQLAgentOperatorRole")]
            .filter { row.flag($0.0) }.map(\.1)
        return SQLServerAgentStatus(isRunning: sees ? (row.int("agent_sessions") ?? 0) > 0 : nil, agentXPsEnabled: row.flag("agent_xps", otherwise: true),
                                    isSysadmin: row.flag("is_sysadmin"), roles: roles, hostPlatform: session.server.hostPlatform)
    }

    // MARK: Jobs

    /// Every job the login can see, in name order, as the job activity list shows them: running now (in Agent’s
    /// current session), how and when they last ran, and when they run next (worked out from its schedules while Agent
    /// hasn’t written it yet, as just after a job is made).
    public static func jobs(clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> [SQLServerAgentJob] {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let result = try await readMsdb("read SQL Server Agent’s jobs", session: session) { jobsSQL(nil) }
        var jobs = AdminDataRows(result).all.compactMap { job($0, clock: clock) }
        guard jobs.contains(where: { $0.nextRun == nil && $0.isEnabled && $0.isScheduled }) else { return jobs }
        let links = try await readMsdb("read SQL Server Agent’s schedules", session: session) { jobSchedulesSQL }
        var schedules: [UUID: [SQLServerAgentSchedule]] = [:]
        for row in AdminDataRows(links).all {
            if let id = row.uuid("job_id") { schedules[id, default: []].append(schedule(row)) }
        }
        for index in jobs.indices where jobs[index].nextRun == nil && jobs[index].isEnabled {
            jobs[index].nextRun = nextRun(of: schedules[jobs[index].id] ?? [], clock: clock)
        }
        return jobs
    }

    /// The soonest run of any of a job’s schedules, as Agent works them out, from now in the server’s time.
    static func nextRun(of schedules: [SQLServerAgentSchedule], clock: SQLServerServerClock) -> Date? {
        let now = max(clock.now, Date())
        return schedules.compactMap { $0.nextRun(after: now, offsetSeconds: clock.utcOffsetSeconds) }.min()
    }

    /// One job with its steps, schedules, notifications and the alerts that run it.
    public static func job(_ id: UUID, clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> SQLServerAgentJobDetails {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let key = AdminDataSQL.literal(id.uuidString)
        let results = try await AdminDataFailure.explaining("read the job", permission: "its owner, a sysadmin or a member of msdb’s SQLAgentReaderRole") {
            try await session.execute("""
                \(jobsSQL(id))
                SELECT st.step_id, st.step_name, st.subsystem, st.command, st.database_name, st.database_user_name, st.on_success_action, st.on_success_step_id,
                       st.on_fail_action, st.on_fail_step_id, st.retry_attempts, st.retry_interval, st.output_file_name, st.flags, p.name AS proxy_name,
                       \(AdminDataSQL.guid("st.step_uid")) AS step_uid, st.last_run_outcome, st.last_run_date, st.last_run_time, st.last_run_duration
                FROM msdb.dbo.sysjobsteps AS st
                LEFT JOIN msdb.dbo.sysproxies AS p ON p.proxy_id = st.proxy_id
                WHERE st.job_id = \(key)
                ORDER BY st.step_id;
                \(schedulesSQL(job: key))
                SELECT name FROM msdb.dbo.sysalerts WHERE job_id = \(key) ORDER BY name;
                """, in: "msdb")
        }
        guard results.count >= 4, let row = AdminDataRows(results[0]).all.first, var job = job(row, clock: clock) else {
            throw SQLServerToolsError(.notFound, "The job isn’t on the server any more.")
        }
        let steps = AdminDataRows(results[1]).all.map { step($0, clock: clock) }
        let schedules = AdminDataRows(results[2]).all.map(schedule)
        if job.nextRun == nil, job.isEnabled { job.nextRun = nextRun(of: schedules, clock: clock) }
        let notifications = SQLServerAgentNotifications(
            emailOperator: row.nonEmpty("email_operator"), emailLevel: level(row.int("notify_level_email")), pageOperator: row.nonEmpty("page_operator"),
            pageLevel: level(row.int("notify_level_page")), netSendOperator: row.nonEmpty("netsend_operator"), netSendLevel: level(row.int("notify_level_netsend")),
            eventLogLevel: level(row.int("notify_level_eventlog")), deleteLevel: level(row.int("delete_level")))
        return SQLServerAgentJobDetails(job: job, startStepID: row.int("start_step_id") ?? 1, steps: steps, schedules: schedules, notifications: notifications,
                                        alerts: AdminDataRows(results[3]).all.map { $0.string("name") })
    }

    /// Every schedule, shared or a job’s own, in name order, with how many jobs use it: what a job can pick.
    public static func schedules(session: any SQLServerSession) async throws -> [SQLServerAgentSchedule] {
        try requireAgent(session)
        let result = try await readMsdb("read SQL Server Agent’s schedules", session: session) { schedulesSQL(job: nil) }
        return AdminDataRows(result).all.map(schedule)
    }

    /// The job categories, in name order.
    public static func categories(session: any SQLServerSession) async throws -> [String] {
        try requireAgent(session)
        let result = try await readMsdb("read the job categories", session: session) {
            "SELECT name FROM msdb.dbo.syscategories WHERE category_class = 1 ORDER BY name"
        }
        return AdminDataRows(result).all.map { $0.string("name") }
    }

    // MARK: History

    /// The newest `runs` runs of a job (or of every job), newest first, each with its steps’ runs in order. A run going on
    /// has the steps done so far and is `.inProgress`. Dates and durations are decoded from Agent’s numbers, durations
    /// past 24 hours included.
    public static func history(of job: UUID?, runs: Int = 50, clock: SQLServerServerClock? = nil,
                               session: any SQLServerSession) async throws -> [SQLServerAgentJobRun] {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let filter = job.map { "h.job_id = \(AdminDataSQL.literal($0.uuidString))" } ?? "1 = 1"
        let result = try await readMsdb("read SQL Server Agent’s job history", session: session) {
            """
            DECLARE @floor int = 0;
            SELECT @floor = MIN(instance_id)
            FROM (SELECT TOP (\(max(runs, 1) + 1)) h.instance_id FROM msdb.dbo.sysjobhistory AS h WHERE \(filter) AND h.step_id = 0 ORDER BY h.instance_id DESC) AS newest
            HAVING COUNT(*) = \(max(runs, 1) + 1);
            SELECT h.instance_id, \(AdminDataSQL.guid("h.job_id")) AS job_id, j.name AS job_name, h.step_id, h.step_name, h.sql_message_id, h.sql_severity,
                   h.message, h.run_status, h.run_date, h.run_time, h.run_duration, h.retries_attempted
            FROM msdb.dbo.sysjobhistory AS h
            LEFT JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
            WHERE \(filter) AND h.instance_id > ISNULL(@floor, 0)
            ORDER BY h.instance_id;
            """
        }
        return runsFrom(AdminDataRows(result), clock: clock).prefix(max(runs, 1)).map { $0 }
    }

    /// What a step wrote to msdb’s step log table (when it logs to the table); nil when it wrote nothing there.
    public static func stepLog(job: UUID, step: Int, session: any SQLServerSession) async throws -> String? {
        try requireAgent(session)
        let result = try await readMsdb("read the step’s log", session: session) {
            """
            SELECT l.log FROM msdb.dbo.sysjobstepslogs AS l
            JOIN msdb.dbo.sysjobsteps AS s ON s.step_uid = l.step_uid
            WHERE s.job_id = \(AdminDataSQL.literal(job.uuidString)) AND s.step_id = \(step)
            """
        }
        return AdminDataRows(result).all.first?.text("log")
    }

    // MARK: Alerts, operators, proxies

    /// Every alert (`sp_help_alert`), in name order.
    public static func alerts(clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> [SQLServerAgentAlert] {
        try requireAgent(session)
        if let reason = alertsUnavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let result = try await readMsdb("read SQL Server Agent’s alerts", session: session) { "EXEC msdb.dbo.sp_help_alert;" }
        return AdminDataRows(result).all.map { row in
            let condition: SQLServerAgentAlert.Condition = switch row.int("type") {
            case 2: .performance(row.string("performance_condition"))
            case 3: .wmi(namespace: row.string("wmi_namespace"), query: row.string("wmi_query"))
            default: .event(messageID: row.int("message_id") ?? 0, severity: row.int("severity") ?? 0, database: row.nonEmpty("database_name"),
                            keyword: row.nonEmpty("event_description_keyword"))
            }
            let offset = clock.utcOffsetSeconds
            return SQLServerAgentAlert(
                id: row.int("id") ?? 0, name: row.string("name"), isEnabled: row.flag("enabled"), condition: condition,
                delayBetweenResponses: row.int("delay_between_responses") ?? 0, includeEventDescription: row.int("include_event_description") ?? 0,
                notificationMessage: row.nonEmpty("notification_message"), occurrenceCount: row.int("occurrence_count") ?? 0,
                lastOccurrence: AdminDataTime.agentDate(row.int("last_occurrence_date"), row.int("last_occurrence_time"), offsetSeconds: offset),
                lastResponse: AdminDataTime.agentDate(row.int("last_response_date"), row.int("last_response_time"), offsetSeconds: offset),
                notificationCount: row.int("has_notification") ?? 0, jobID: row.uuid("job_id").flatMap { $0 == nullGUID ? nil : $0 },
                jobName: row.nonEmpty("job_name"), category: row.nonEmpty("category_name"))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every operator, in name order.
    public static func operators(clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> [SQLServerAgentOperator] {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let result = try await readMsdb("read SQL Server Agent’s operators", session: session) {
            """
            SELECT id, name, \(AdminDataSQL.flag("enabled")) AS enabled, email_address, pager_address, netsend_address, pager_days,
                   weekday_pager_start_time, weekday_pager_end_time, saturday_pager_start_time, saturday_pager_end_time, sunday_pager_start_time,
                   sunday_pager_end_time, last_email_date, last_email_time, last_pager_date, last_pager_time, last_netsend_date, last_netsend_time
            FROM msdb.dbo.sysoperators
            ORDER BY name
            """
        }
        let offset = clock.utcOffsetSeconds
        return AdminDataRows(result).all.map { row in
            let days = row.int("pager_days") ?? 0
            let time = { (column: String) in SQLServerAgentTime(encoded: row.int(column) ?? 0) }
            return SQLServerAgentOperator(
                id: row.int("id") ?? 0, name: row.string("name"), isEnabled: row.flag("enabled"), emailAddress: row.nonEmpty("email_address"),
                pagerAddress: row.nonEmpty("pager_address"), netSendAddress: row.nonEmpty("netsend_address"),
                pagerDays: Set(SQLServerAgentWeekday.allCases.filter { days & $0.bit != 0 }), weekdayPagerStart: time("weekday_pager_start_time"),
                weekdayPagerEnd: time("weekday_pager_end_time"), saturdayPagerStart: time("saturday_pager_start_time"),
                saturdayPagerEnd: time("saturday_pager_end_time"), sundayPagerStart: time("sunday_pager_start_time"), sundayPagerEnd: time("sunday_pager_end_time"),
                lastEmail: AdminDataTime.agentDate(row.int("last_email_date"), row.int("last_email_time"), offsetSeconds: offset),
                lastPage: AdminDataTime.agentDate(row.int("last_pager_date"), row.int("last_pager_time"), offsetSeconds: offset),
                lastNetSend: AdminDataTime.agentDate(row.int("last_netsend_date"), row.int("last_netsend_time"), offsetSeconds: offset))
        }
    }

    /// Every proxy with its credential, subsystems and the principals allowed to use it, in name order.
    public static func proxies(session: any SQLServerSession) async throws -> [SQLServerAgentProxy] {
        try requireAgent(session)
        if let reason = proxiesUnavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let result = try await readMsdb("read SQL Server Agent’s proxies", session: session) {
            """
            SELECT p.proxy_id, p.name, \(AdminDataSQL.flag("p.enabled")) AS enabled, p.description, c.name AS credential_name, c.credential_identity,
                   (SELECT STRING_AGG(ss.subsystem, NCHAR(31)) FROM msdb.dbo.sysproxysubsystem AS ps
                    JOIN msdb.dbo.syssubsystems AS ss ON ss.subsystem_id = ps.subsystem_id WHERE ps.proxy_id = p.proxy_id) AS subsystems,
                   (SELECT STRING_AGG(CASE pl.flags WHEN 2 THEN pr.name ELSE SUSER_SNAME(pl.sid) END, NCHAR(31))
                    FROM msdb.dbo.sysproxylogin AS pl LEFT JOIN msdb.sys.database_principals AS pr ON pr.sid = pl.sid
                    WHERE pl.proxy_id = p.proxy_id) AS principals
            FROM msdb.dbo.sysproxies AS p
            LEFT JOIN sys.credentials AS c ON c.credential_id = p.credential_id
            ORDER BY p.name
            """
        }
        let split = { (text: String?) in (text ?? "").split(separator: "\u{1F}").map(String.init).sorted() }
        return AdminDataRows(result).all.map { row in
            SQLServerAgentProxy(id: row.int("proxy_id") ?? 0, name: row.string("name"), isEnabled: row.flag("enabled"), description: row.nonEmpty("description"),
                                credential: row.nonEmpty("credential_name"), credentialIdentity: row.nonEmpty("credential_identity"),
                                subsystems: split(row.text("subsystems")), principals: split(row.text("principals")))
        }
    }

    // MARK: The log

    /// Agent’s error log files, the current one (0) first; it’s listed even when the server’s list leaves it out, as it
    /// can on Linux, since Agent always writes one.
    public static func logArchives(clock: SQLServerServerClock? = nil, session: any SQLServerSession) async throws -> [SQLServerAgentLogArchive] {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        let result = try await AdminDataFailure.explaining("list SQL Server Agent’s error logs", permission: "a sysadmin or a member of securityadmin") {
            try await session.query("EXEC sys.sp_enumerrorlogs 2;", in: "master")
        }
        let listed = AdminDataRows(result).all.compactMap { row -> SQLServerAgentLogArchive? in
            guard let number = row.int("Archive #") else { return nil }
            return SQLServerAgentLogArchive(id: number, date: row.text("Date").flatMap { archiveDate($0, clock: clock) }, sizeBytes: row.int64("Log File Size (Byte)"))
        }
        let current = listed.contains { $0.id == 0 } ? [] : [SQLServerAgentLogArchive(id: 0, date: nil, sizeBytes: nil)]
        return (current + listed).sorted { $0.id < $1.id }
    }

    /// One of Agent’s error log files (0 is the current one), newest line first, only lines holding `search` when it’s
    /// given (the server searches).
    public static func log(archive: Int = 0, search: String? = nil, clock: SQLServerServerClock? = nil,
                           session: any SQLServerSession) async throws -> [SQLServerAgentLogEntry] {
        try requireAgent(session)
        let clock = try await SQLServerBackupHistory.clockOrRead(clock, session: session)
        var arguments: [(String, AdminDataSQL.Argument)] = [("p1", .number(max(archive, 0))), ("p2", .number(2))]
        if let search, !search.isEmpty { arguments.append(("p3", .text(search))) }
        let sql = AdminDataSQL.exec("sys.sp_readerrorlog", arguments)
        let result = try await AdminDataFailure.explaining("read SQL Server Agent’s error log", permission: "a sysadmin or a member of securityadmin") {
            try await session.query(sql, in: "master")
        }
        let rows = AdminDataRows(result).all.reversed()
        return rows.enumerated().map { index, row in
            var text = row.string("Text")
            var code: Int?
            if text.hasPrefix("["), let close = text.firstIndex(of: "]"), let number = Int(text[text.index(after: text.startIndex)..<close]) {
                code = number
                text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            }
            return SQLServerAgentLogEntry(id: index, date: row.text("LogDate").flatMap(clock.date(fromServerTime:)),
                                          level: SQLServerAgentLogEntry.Level(rawValue: row.int("ErrorLevel") ?? 3) ?? .information, code: code, text: text)
        }
    }

    // MARK: Changes

    /// Runs statements `SQLServerAgentStatements` wrote, in msdb, one after another, stopping at the first the server
    /// refuses with its reason in a sentence. Agent not running is said plainly.
    public static func run(_ statements: [String], session: any SQLServerSession) async throws {
        for statement in statements {
            try await change(statement, action: "change SQL Server Agent", session: session)
        }
    }

    /// Starts a job (at a step, when one is named); it returns once Agent has queued the job.
    public static func start(_ job: UUID, atStep step: String? = nil, session: any SQLServerSession) async throws {
        try await change(SQLServerAgentStatements.startJob(job, atStep: step), action: "start the job", session: session)
    }

    /// Stops a running job.
    public static func stop(_ job: UUID, session: any SQLServerSession) async throws {
        try await change(SQLServerAgentStatements.stopJob(job), action: "stop the job", session: session)
    }

    /// Enables or disables a job.
    public static func setEnabled(_ job: UUID, _ enabled: Bool, session: any SQLServerSession) async throws {
        try await change(SQLServerAgentStatements.setJobEnabled(job, enabled), action: enabled ? "enable the job" : "disable the job", session: session)
    }

    /// Deletes a job with its history, and the schedules no other job uses.
    public static func delete(_ job: UUID, session: any SQLServerSession) async throws {
        try await change(SQLServerAgentStatements.deleteJob(job), action: "delete the job", session: session)
    }

    /// Makes a job from a draft, after checking it (`SQLServerAgentJobDraft.problems`).
    public static func create(_ draft: SQLServerAgentJobDraft, session: any SQLServerSession) async throws {
        if let problem = draft.problems.first { throw SQLServerToolsError(.invalid, problem) }
        try await change(SQLServerAgentStatements.createJob(draft), action: "make the job", session: session)
    }

    /// Saves a job’s changes, after checking the draft; nothing is sent when nothing changed.
    public static func save(_ draft: SQLServerAgentJobDraft, over old: SQLServerAgentJobDetails, session: any SQLServerSession) async throws {
        if let problem = draft.problems.first { throw SQLServerToolsError(.invalid, problem) }
        guard let sql = SQLServerAgentStatements.changes(from: old, to: draft) else { return }
        try await change(sql, action: "save the job", session: session)
    }

    // MARK: Pieces

    static func requireAgent(_ session: any SQLServerSession) throws {
        if let reason = unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
    }

    static func readMsdb(_ action: String, session: any SQLServerSession, _ sql: () -> String) async throws -> RelationalResult {
        let text = sql()
        return try await AdminDataFailure.explaining(action, permission: "a sysadmin or a member of one of msdb’s SQL Server Agent roles") {
            try await session.query(text, in: "msdb")
        }
    }

    /// Runs one change in msdb, turning the server’s refusal into a sentence about `action`, Agent not running included.
    static func change(_ sql: String, action: String, session: any SQLServerSession) async throws {
        try requireAgent(session)
        do {
            _ = try await session.execute(sql, parameters: [], in: "msdb", options: RelationalExecuteOptions(timeout: .seconds(120)))
        } catch let error as any RelationalServerError where !error.isTimeout {
            let message = error.serverMessage
            switch message.number {
            case 22_022:
                throw SQLServerToolsError(.unavailable, "SQL Server Agent isn’t running, so PuggleDB can’t \(action): start SQL Server Agent on the server first.",
                                          serverMessage: message)
            case 14_261:
                throw SQLServerToolsError(.invalid, "PuggleDB couldn’t \(action): the name is taken. \(message.message)", serverMessage: message)
            default:
                throw AdminDataFailure.sentence(for: message, action: action, permission: "its owner, a sysadmin or a member of msdb’s SQLAgentOperatorRole")
            }
        }
    }

    static func jobsSQL(_ id: UUID?) -> String {
        let filter = id.map { "WHERE j.job_id = \(AdminDataSQL.literal($0.uuidString))" } ?? ""
        return """
            SELECT \(AdminDataSQL.guid("j.job_id")) AS job_id, j.name, j.description, \(AdminDataSQL.flag("j.enabled")) AS enabled, c.name AS category,
                   SUSER_SNAME(j.owner_sid) AS owner, \(AdminDataSQL.localTime("j.date_created")) AS date_created,
                   \(AdminDataSQL.localTime("j.date_modified")) AS date_modified, j.start_step_id, j.notify_level_eventlog, j.notify_level_email,
                   j.notify_level_netsend, j.notify_level_page, oe.name AS email_operator, op.name AS page_operator, onet.name AS netsend_operator, j.delete_level,
                   \(AdminDataSQL.localTime("ja.start_execution_date")) AS start_execution_date, ja.last_executed_step_id,
                   \(AdminDataSQL.localTime("ja.next_scheduled_run_date")) AS next_scheduled_run_date,
                   CASE WHEN ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL THEN 1 ELSE 0 END AS is_running,
                   sv.last_run_outcome, sv.last_run_date, sv.last_run_time, sv.last_run_duration, sv.last_outcome_message,
                   (SELECT COUNT(*) FROM msdb.dbo.sysjobsteps AS st WHERE st.job_id = j.job_id) AS step_count,
                   (SELECT COUNT(*) FROM msdb.dbo.sysjobschedules AS js JOIN msdb.dbo.sysschedules AS s ON s.schedule_id = js.schedule_id
                    WHERE js.job_id = j.job_id AND s.enabled = 1) AS schedule_count,
                   (SELECT COUNT(*) FROM msdb.dbo.sysjobservers AS t WHERE t.job_id = j.job_id) AS target_count,
                   (SELECT MIN(CONVERT(bigint, js.next_run_date) * 1000000 + js.next_run_time) FROM msdb.dbo.sysjobschedules AS js
                    JOIN msdb.dbo.sysschedules AS s ON s.schedule_id = js.schedule_id WHERE js.job_id = j.job_id AND s.enabled = 1 AND js.next_run_date > 0) AS next_run_number
            FROM msdb.dbo.sysjobs_view AS j
            LEFT JOIN msdb.dbo.syscategories AS c ON c.category_id = j.category_id
            LEFT JOIN msdb.dbo.sysoperators AS oe ON oe.id = j.notify_email_operator_id
            LEFT JOIN msdb.dbo.sysoperators AS op ON op.id = j.notify_page_operator_id
            LEFT JOIN msdb.dbo.sysoperators AS onet ON onet.id = j.notify_netsend_operator_id
            LEFT JOIN msdb.dbo.sysjobactivity AS ja ON ja.job_id = j.job_id AND ja.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
            OUTER APPLY (SELECT TOP (1) * FROM msdb.dbo.sysjobservers AS s WHERE s.job_id = j.job_id) AS sv
            \(filter)
            ORDER BY j.name;
            """
    }

    /// Every job’s schedules, each row with its job’s ID: for working out next runs Agent hasn’t written yet.
    static var jobSchedulesSQL: String {
        """
        SELECT \(AdminDataSQL.guid("js.job_id")) AS job_id, s.schedule_id, s.name, \(AdminDataSQL.flag("s.enabled")) AS enabled, s.freq_type, s.freq_interval,
               s.freq_subday_type, s.freq_subday_interval, s.freq_relative_interval, s.freq_recurrence_factor, s.active_start_date, s.active_end_date,
               s.active_start_time, s.active_end_time
        FROM msdb.dbo.sysjobschedules AS js
        JOIN msdb.dbo.sysschedules AS s ON s.schedule_id = js.schedule_id
        ORDER BY js.job_id, s.name;
        """
    }

    static func schedulesSQL(job: String?) -> String {
        let source = job.map { "msdb.dbo.sysjobschedules AS js JOIN msdb.dbo.sysschedules AS s ON s.schedule_id = js.schedule_id WHERE js.job_id = \($0)" }
            ?? "msdb.dbo.sysschedules AS s"
        return """
            SELECT s.schedule_id, \(AdminDataSQL.guid("s.schedule_uid")) AS schedule_uid, s.name, \(AdminDataSQL.flag("s.enabled")) AS enabled, s.freq_type,
                   s.freq_interval, s.freq_subday_type, s.freq_subday_interval, s.freq_relative_interval, s.freq_recurrence_factor, s.active_start_date,
                   s.active_end_date, s.active_start_time, s.active_end_time,
                   (SELECT COUNT(*) FROM msdb.dbo.sysjobschedules AS o WHERE o.schedule_id = s.schedule_id) AS job_count
            FROM \(source)
            ORDER BY s.name;
            """
    }

    static func job(_ row: AdminDataRow, clock: SQLServerServerClock) -> SQLServerAgentJob? {
        guard let id = row.uuid("job_id") else { return nil }
        let offset = clock.utcOffsetSeconds
        let nextNumber = row.int64("next_run_number")
        let next = row.text("next_scheduled_run_date").flatMap(clock.date(fromServerTime:))
            ?? nextNumber.flatMap { AdminDataTime.agentDate(Int($0 / 1_000_000), Int($0 % 1_000_000), offsetSeconds: offset) }
        let running = row.flag("is_running")
        let lastStep = row.int("last_executed_step_id")
        return SQLServerAgentJob(
            id: id, name: row.string("name"), description: row.string("description"), isEnabled: row.flag("enabled"),
            category: row.nonEmpty("category") ?? "[Uncategorized (Local)]", owner: row.string("owner"),
            created: row.text("date_created").flatMap(clock.date(fromServerTime:)), modified: row.text("date_modified").flatMap(clock.date(fromServerTime:)),
            isRunning: running, runStarted: running ? row.text("start_execution_date").flatMap(clock.date(fromServerTime:)) : nil,
            lastExecutedStep: running ? lastStep : nil, lastRunOutcome: row.int("last_run_outcome").map(SQLServerAgentRunOutcome.init(lastRunOutcome:)),
            lastRun: AdminDataTime.agentDate(row.int("last_run_date"), row.int("last_run_time"), offsetSeconds: offset),
            lastRunDuration: row.int("last_run_duration").map(AdminDataTime.agentDuration), lastRunMessage: row.nonEmpty("last_outcome_message"),
            nextRun: next, stepCount: row.int("step_count") ?? 0, scheduleCount: row.int("schedule_count") ?? 0, hasTarget: (row.int("target_count") ?? 0) > 0)
    }

    static func step(_ row: AdminDataRow, clock: SQLServerServerClock) -> SQLServerAgentStep {
        let ran = row.int("last_run_date").map { $0 > 0 } ?? false
        return SQLServerAgentStep(
            id: row.int("step_id") ?? 0, name: row.string("step_name"), subsystem: SQLServerAgentSubsystem(name: row.string("subsystem")),
            command: row.string("command"), database: row.nonEmpty("database_name"), databaseUser: row.nonEmpty("database_user_name"),
            onSuccess: SQLServerAgentStepAction(action: row.int("on_success_action") ?? 1, stepID: row.int("on_success_step_id") ?? 0),
            onFailure: SQLServerAgentStepAction(action: row.int("on_fail_action") ?? 2, stepID: row.int("on_fail_step_id") ?? 0),
            retryAttempts: row.int("retry_attempts") ?? 0, retryIntervalMinutes: row.int("retry_interval") ?? 0, outputFile: row.nonEmpty("output_file_name"),
            flags: SQLServerAgentStepFlags(rawValue: row.int("flags") ?? 0), proxy: row.nonEmpty("proxy_name"), uid: row.uuid("step_uid"),
            lastRunOutcome: ran ? row.int("last_run_outcome").map(SQLServerAgentRunOutcome.init(lastRunOutcome:)) : nil,
            lastRun: AdminDataTime.agentDate(row.int("last_run_date"), row.int("last_run_time"), offsetSeconds: clock.utcOffsetSeconds),
            lastRunDuration: ran ? row.int("last_run_duration").map(AdminDataTime.agentDuration) : nil)
    }

    static func schedule(_ row: AdminDataRow) -> SQLServerAgentSchedule {
        SQLServerAgentSchedule(id: row.int("schedule_id") ?? 0, uid: row.uuid("schedule_uid"), name: row.string("name"), isEnabled: row.flag("enabled"),
                               freqType: row.int("freq_type") ?? 1, freqInterval: row.int("freq_interval") ?? 0, freqSubdayType: row.int("freq_subday_type") ?? 1,
                               freqSubdayInterval: row.int("freq_subday_interval") ?? 0, freqRelativeInterval: row.int("freq_relative_interval") ?? 0,
                               freqRecurrenceFactor: row.int("freq_recurrence_factor") ?? 0, activeStartDate: row.int("active_start_date") ?? 0,
                               activeEndDate: row.int("active_end_date") ?? 0, activeStartTime: row.int("active_start_time") ?? 0,
                               activeEndTime: row.int("active_end_time") ?? 235_959, jobCount: row.int("job_count"))
    }

    static func level(_ value: Int?) -> SQLServerAgentNotifyLevel {
        SQLServerAgentNotifyLevel(rawValue: value ?? 0) ?? .never
    }

    /// History rows (oldest first) grouped into runs, newest first: each outcome row (step 0) closes the run whose step
    /// rows came before it, per job; step rows after a job’s last outcome are a run going on.
    static func runsFrom(_ rows: AdminDataRows, clock: SQLServerServerClock) -> [SQLServerAgentJobRun] {
        var pending: [UUID: [SQLServerAgentStepRun]] = [:]
        var names: [UUID: String] = [:]
        var runs: [SQLServerAgentJobRun] = []
        let offset = clock.utcOffsetSeconds
        for row in rows.all {
            guard let job = row.uuid("job_id"), let instance = row.int("instance_id") else { continue }
            names[job] = row.nonEmpty("job_name") ?? names[job] ?? ""
            let started = AdminDataTime.agentDate(row.int("run_date"), row.int("run_time"), offsetSeconds: offset)
            let duration = AdminDataTime.agentDuration(row.int("run_duration") ?? 0)
            let outcome = SQLServerAgentRunOutcome(runStatus: row.int("run_status") ?? -1)
            let stepID = row.int("step_id") ?? 0
            if stepID == 0 {
                runs.append(SQLServerAgentJobRun(id: instance, jobID: job, jobName: names[job] ?? "", outcome: outcome, started: started, duration: duration,
                                                 message: row.string("message"), steps: pending[job] ?? []))
                pending[job] = nil
            } else {
                pending[job, default: []].append(SQLServerAgentStepRun(
                    id: instance, stepID: stepID, stepName: row.string("step_name"), outcome: outcome, started: started, duration: duration,
                    message: row.string("message"), sqlMessageID: row.int("sql_message_id").flatMap { $0 == 0 ? nil : $0 },
                    sqlSeverity: row.int("sql_severity").flatMap { $0 == 0 ? nil : $0 }, retriesAttempted: row.int("retries_attempted") ?? 0))
            }
        }
        for (job, steps) in pending where !steps.isEmpty {
            let first = steps[0]
            let end = steps.compactMap { step in step.started.map { $0.addingTimeInterval(Double(step.duration)) } }.max()
            runs.append(SQLServerAgentJobRun(id: steps.last!.id, jobID: job, jobName: names[job] ?? "", outcome: .inProgress, started: first.started,
                                             duration: end.flatMap { end in first.started.map { Int(end.timeIntervalSince($0)) } } ?? 0,
                                             message: "The job is running.", steps: steps))
        }
        return runs.sorted { $0.id > $1.id }
    }

    /// sp_enumerrorlogs’ date, "11/29/2026  20:02" (or ISO 8601 text), in the server’s time.
    static func archiveDate(_ text: String, clock: SQLServerServerClock) -> Date? {
        SQLServerErrorLogReading.logFileDate(text, offsetSeconds: clock.utcOffsetSeconds)
    }

    /// The GUID msdb writes for “no job”.
    static let nullGUID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}
