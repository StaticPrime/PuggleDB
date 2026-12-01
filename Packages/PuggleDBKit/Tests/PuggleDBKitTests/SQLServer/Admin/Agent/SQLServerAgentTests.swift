import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server Agent read from msdb: status and its advice, the job activity list, a job’s details, history grouped into
/// runs, alerts, operators, proxies and the Agent log; and changes run with Agent’s refusals in sentences.
@Suite("SQL Server Agent", .timeLimit(.minutes(1)))
struct SQLServerAgentTests {
    private static let jobID = "11111111-2222-3333-4444-555555555555"
    private static let job = UUID(uuidString: jobID)!

    private static func jobRow(running: Bool = false, overrides: [String: String?] = [:]) -> [String: String?] {
        var row: [String: String?] = [
            "job_id": jobID, "name": "Nightly", "description": "Back up shop", "enabled": "1", "category": "[Uncategorized (Local)]", "owner": "sa",
            "date_created": "2026-11-01T10:00:00", "date_modified": "2026-11-02T10:00:00", "start_step_id": "1", "notify_level_eventlog": "2",
            "notify_level_email": "2", "notify_level_netsend": "0", "notify_level_page": "0", "email_operator": "DBA", "page_operator": nil,
            "netsend_operator": nil, "delete_level": "0", "start_execution_date": running ? "2026-11-29T09:40:00" : nil,
            "last_executed_step_id": running ? "1" : nil, "next_scheduled_run_date": nil, "is_running": running ? "1" : "0", "last_run_outcome": "1",
            "last_run_date": "20261129", "last_run_time": "20000", "last_run_duration": "130", "last_outcome_message": "The job succeeded.",
            "step_count": "2", "schedule_count": "1", "target_count": "1", "next_run_number": "20261130020000",
        ]
        for (key, value) in overrides { row[key] = value }
        return row
    }

    // MARK: Status

    @Test("Agent’s status reads whether it runs and the login’s roles, with advice for turning it on that fits the platform: catches “Agent is stopped” with no way forward")
    func status() async throws {
        let session = AdminDataTest.session([("SQLAgent - %", AdminDataTest.table([["agent_sessions": "3", "view_server_state": "1", "agent_xps": "1",
                                                                                     "is_sysadmin": "0", "user_role": "1", "reader_role": "1", "operator_role": "0"]]))])
        let status = try await SQLServerAgent.status(session: session)
        #expect(status.isRunning == true && status.roles == ["SQLAgentUserRole", "SQLAgentReaderRole"] && status.canSeeAllJobs && !status.canOperateAllJobs)
        #expect(status.problem == nil && session.calls[0].database == "msdb")
        let off = SQLServerAgentStatus(isRunning: false, agentXPsEnabled: false, isSysadmin: true, hostPlatform: "Linux")
        #expect(off.problem?.contains("MSSQL_AGENT_ENABLED=true") == true)
        #expect(SQLServerAgentStatus(isRunning: false, agentXPsEnabled: true, isSysadmin: true, hostPlatform: "Windows").problem?.hasPrefix("SQL Server Agent isn’t running") == true)
        #expect(SQLServerAgentStatus(isRunning: true, agentXPsEnabled: true, isSysadmin: false).problem?.contains("SQLAgentUserRole") == true)
        let blind = AdminDataTest.session([("SQLAgent - %", AdminDataTest.table([["agent_sessions": "0", "view_server_state": "0", "agent_xps": "1", "is_sysadmin": "0",
                                                                                   "user_role": "1", "reader_role": "0", "operator_role": "0"]]))])
        #expect(try await SQLServerAgent.status(session: blind).isRunning == nil)
    }

    @Test("Azure SQL Database and Express say they have no Agent before anything is sent, and alerts and proxies say where they’re missing: catches msdb queried on Azure")
    func unavailable() async {
        #expect(SQLServerAgent.unavailableReason(server: AdminDataTest.azure)?.contains("elastic jobs") == true)
        #expect(SQLServerAgent.unavailableReason(server: AdminDataTest.express)?.hasPrefix("Express edition has no SQL Server Agent") == true)
        #expect(SQLServerAgent.unavailableReason(server: AdminDataTest.managedInstance) == nil && SQLServerAgent.unavailableReason(server: AdminDataTest.sql2022) == nil)
        #expect(SQLServerAgent.alertsUnavailableReason(server: AdminDataTest.sql2022) == "SQL Server on Linux has no SQL Server Agent alerts.")
        #expect(SQLServerAgent.alertsUnavailableReason(server: AdminDataTest.windows2019) == nil)
        #expect(SQLServerAgent.proxiesUnavailableReason(server: AdminDataTest.managedInstance) != nil)
        let azure = AdminDataTest.session(server: AdminDataTest.azure)
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerAgent.jobs(session: azure) }
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerAgent.alerts(session: AdminDataTest.session()) }
        #expect(azure.sentSQL.isEmpty)
    }

    // MARK: Jobs

    @Test("The job activity list reads each job’s state, last run with decoded date and duration, and next run: catches a 1:30 run shown as 130 seconds")
    func jobs() async throws {
        let session = AdminDataTest.session([("FROM msdb.dbo.sysjobs_view AS j", AdminDataTest.table([Self.jobRow(running: true)]))])
        let jobs = try await SQLServerAgent.jobs(clock: AdminDataTest.newYorkClock, session: session)
        let job = try #require(jobs.first)
        #expect(job.id == Self.job && job.name == "Nightly" && job.isEnabled && job.isRunning && job.lastExecutedStep == 1)
        #expect(job.runStarted == AdminDataTest.local("2026-11-29T09:40:00") && job.lastRunOutcome == .succeeded && job.lastRunDuration == 90)
        #expect(job.lastRun == AdminDataTest.local("2026-11-29T02:00:00") && job.nextRun == AdminDataTest.local("2026-11-30T02:00:00"))
        #expect(job.isRunnable && job.isScheduled && job.created == AdminDataTest.local("2026-11-01T10:00:00"))
        #expect(session.sentSQL[0].contains("ja.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)"))
        let idle = AdminDataTest.session([("sysjobs_view", AdminDataTest.table([Self.jobRow(overrides: ["next_scheduled_run_date": "2026-11-30T03:00:00", "target_count": "0"])]))])
        let quiet = try #require(try await SQLServerAgent.jobs(clock: AdminDataTest.newYorkClock, session: idle).first)
        #expect(!quiet.isRunning && quiet.runStarted == nil && quiet.lastExecutedStep == nil && !quiet.isRunnable)
        #expect(quiet.nextRun == AdminDataTest.local("2026-11-30T03:00:00"))
    }

    @Test("A job Agent hasn’t scheduled yet, just made, gets its next run from its schedules: catches a new scheduled job shown as never running")
    func nextRunNotWrittenYet() async throws {
        let schedule = ["job_id": Self.jobID, "schedule_id": "9", "name": "Later", "enabled": "1", "freq_type": "1", "freq_interval": "0", "freq_subday_type": "1",
                        "freq_subday_interval": "0", "freq_relative_interval": "0", "freq_recurrence_factor": "0", "active_start_date": "20990101",
                        "active_end_date": "99991231", "active_start_time": "100000", "active_end_time": "235959"]
        let session = AdminDataTest.session([("FROM msdb.dbo.sysjobs_view AS j", AdminDataTest.table([Self.jobRow(overrides: ["next_run_number": nil])])),
                                             ("FROM msdb.dbo.sysjobschedules AS js\nJOIN", AdminDataTest.table([schedule]))])
        let job = try #require(try await SQLServerAgent.jobs(clock: AdminDataTest.newYorkClock, session: session).first)
        #expect(job.nextRun == AdminDataTest.local("2099-01-01T10:00:00"))
        let written = AdminDataTest.session([("FROM msdb.dbo.sysjobs_view AS j", AdminDataTest.table([Self.jobRow()]))])
        _ = try await SQLServerAgent.jobs(clock: AdminDataTest.newYorkClock, session: written)
        #expect(!written.sentSQL.contains { $0.contains("FROM msdb.dbo.sysjobschedules AS js\nJOIN") })
    }

    @Test("Next runs follow Agent’s rules: weeks from the start date’s week, every so many days or months, a day’s repeats, the last weekday, a missing 31st skipped: catches a biweekly job shown a week early")
    func nextRuns() throws {
        func day(_ text: String) -> SQLServerAgentDay {
            let parts = text.split(separator: "-").compactMap { Int($0) }
            return SQLServerAgentDay(year: parts[0], month: parts[1], day: parts[2])
        }
        func utc(_ text: String) -> Date { AdminDataTest.utc(text + "Z") }
        let tuesday = utc("2026-12-01T04:20:00")
        let weekly = SQLServerAgentSchedule(name: "w", frequency: .weekly(every: 1, on: [.monday, .thursday]), dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)),
                                            startDate: day("2026-11-29"))
        #expect(weekly.nextRun(after: tuesday, offsetSeconds: 0) == utc("2026-12-03T03:00:00"))
        // In New York it’s still Monday evening, past Monday’s 3:00.
        #expect(weekly.nextRun(after: tuesday, offsetSeconds: -18_000) == utc("2026-12-03T08:00:00"))
        let biweekly = SQLServerAgentSchedule(name: "b", frequency: .weekly(every: 2, on: [.monday]), startDate: day("2026-11-29"))
        #expect(biweekly.nextRun(after: tuesday, offsetSeconds: 0) == utc("2026-12-14T00:00:00"))
        let everyOtherDay = SQLServerAgentSchedule(name: "d", frequency: .daily(every: 2), dailyFrequency: .once(at: SQLServerAgentTime(hour: 9)), startDate: day("2026-11-29"))
        #expect(everyOtherDay.nextRun(after: utc("2026-11-30T10:00:00"), offsetSeconds: 0) == utc("2026-12-01T09:00:00"))
        let quarterHours = SQLServerAgentSchedule(name: "q", frequency: .daily(every: 1),
                                                  dailyFrequency: .every(15, .minutes, from: SQLServerAgentTime(hour: 9), to: SQLServerAgentTime(hour: 17)),
                                                  startDate: day("2026-01-01"))
        #expect(quarterHours.nextRun(after: utc("2026-11-30T09:20:00"), offsetSeconds: 0) == utc("2026-11-30T09:30:00"))
        #expect(quarterHours.nextRun(after: utc("2026-11-30T17:00:00"), offsetSeconds: 0) == utc("2026-12-01T09:00:00"))
        let thirtyFirst = SQLServerAgentSchedule(name: "m", frequency: .monthly(every: 1, day: 31), startDate: day("2026-11-01"))
        #expect(thirtyFirst.nextRun(after: utc("2026-11-15T00:00:00"), offsetSeconds: 0) == utc("2026-12-31T00:00:00"))
        let lastWeekday = SQLServerAgentSchedule(name: "l", frequency: .monthlyRelative(every: 1, week: .last, day: .weekday),
                                                 dailyFrequency: .once(at: SQLServerAgentTime(hour: 18)), startDate: day("2026-01-01"))
        #expect(lastWeekday.nextRun(after: utc("2026-11-15T00:00:00"), offsetSeconds: 0) == utc("2026-11-30T18:00:00"))
        let secondSunday = SQLServerAgentSchedule(name: "s", frequency: .monthlyRelative(every: 1, week: .second, day: .sunday), startDate: day("2026-01-01"))
        #expect(secondSunday.nextRun(after: utc("2026-11-15T00:00:00"), offsetSeconds: 0) == utc("2026-12-13T00:00:00"))
        let once = SQLServerAgentSchedule(name: "o", frequency: .once(at: SQLServerAgentTime(hour: 10)), startDate: day("2026-11-29"))
        #expect(once.nextRun(after: utc("2026-11-29T09:00:00"), offsetSeconds: 0) == utc("2026-11-29T10:00:00"))
        #expect(once.nextRun(after: utc("2026-11-29T11:00:00"), offsetSeconds: 0) == nil)
        var off = weekly
        off.isEnabled = false
        var ended = weekly
        ended.endDate = day("2026-11-30")
        let atStart = SQLServerAgentSchedule(name: "a", frequency: .whenAgentStarts, startDate: day("2026-01-01"))
        #expect([off, ended, atStart].allSatisfy { $0.nextRun(after: tuesday, offsetSeconds: 0) == nil })
    }

    @Test("A job’s details read its steps with their actions, its schedules and notifications, and the alerts that run it: catches a step’s go-to target lost")
    func details() async throws {
        let steps = AdminDataTest.table([
            ["step_id": "1", "step_name": "Back up", "subsystem": "TSQL", "command": "BACKUP DATABASE [shop] TO DISK = N'/b/s.bak';", "database_name": "master",
             "database_user_name": nil, "on_success_action": "3", "on_success_step_id": "0", "on_fail_action": "4", "on_fail_step_id": "2", "retry_attempts": "1",
             "retry_interval": "5", "output_file_name": nil, "flags": "4", "proxy_name": nil, "step_uid": "AAAAAAAA-0000-0000-0000-000000000001",
             "last_run_outcome": "1", "last_run_date": "20261129", "last_run_time": "20000", "last_run_duration": "100"],
            ["step_id": "2", "step_name": "Shell", "subsystem": "CmdExec", "command": "dir", "database_name": nil, "database_user_name": nil,
             "on_success_action": "1", "on_success_step_id": "0", "on_fail_action": "2", "on_fail_step_id": "0", "retry_attempts": "0", "retry_interval": "0",
             "output_file_name": nil, "flags": "0", "proxy_name": "Runner", "step_uid": nil, "last_run_outcome": "0", "last_run_date": "0", "last_run_time": "0",
             "last_run_duration": "0"],
        ])
        let schedules = AdminDataTest.table([["schedule_id": "5", "schedule_uid": nil, "name": "Daily", "enabled": "1", "freq_type": "4", "freq_interval": "1",
                                              "freq_subday_type": "1", "freq_subday_interval": "0", "freq_relative_interval": "0", "freq_recurrence_factor": "0",
                                              "active_start_date": "20261129", "active_end_date": "99991231", "active_start_time": "20000",
                                              "active_end_time": "235959", "job_count": "1"]])
        let alerts = AdminDataTest.rows(["name"], [["Severity 17"]])
        let session = AdminDataTest.session([("sysjobsteps AS st", AdminDataTest.table([Self.jobRow()]) + steps + schedules + alerts)])
        let details = try await SQLServerAgent.job(Self.job, clock: AdminDataTest.newYorkClock, session: session)
        #expect(details.steps.count == 2 && details.steps[0].onSuccess == .goToNextStep && details.steps[0].onFailure == .goToStep(2))
        #expect(details.steps[0].flags == .outputToStepHistory && details.steps[0].lastRunDuration == 60 && details.steps[0].retryIntervalMinutes == 5)
        #expect(details.steps[1].subsystem == .cmdExec && !details.steps[1].subsystem.isEditable && details.steps[1].proxy == "Runner")
        #expect(details.steps[1].lastRunOutcome == nil && details.steps[1].database == nil)
        #expect(details.schedules == [SQLServerAgentSchedule(id: 5, name: "Daily", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)),
                                                             startDate: SQLServerAgentDay(year: 2026, month: 11, day: 29), jobCount: 1)])
        #expect(details.notifications.emailOperator == "DBA" && details.notifications.emailLevel == .onFailure && details.notifications.eventLogLevel == .onFailure)
        #expect(details.alerts == ["Severity 17"] && details.startStepID == 1 && session.calls.allSatisfy { $0.database == "msdb" })
        let gone = AdminDataTest.session([("sysjobsteps AS st", AdminDataTest.table([]) + AdminDataTest.table([]) + AdminDataTest.table([]) + alerts)])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerAgent.job(Self.job, clock: AdminDataTest.newYorkClock, session: gone) }
    }

    // MARK: History

    @Test("History groups step rows into the run their outcome row closes, newest first, with a run going on at the end: catches a run’s steps shown under the next run")
    func history() async throws {
        func row(_ instance: Int, step: Int, status: Int, date: Int = 20_261_129, time: Int, duration: Int, message: String = "") -> [String: String?] {
            ["instance_id": String(instance), "job_id": Self.jobID, "job_name": "Nightly", "step_id": String(step), "step_name": step == 0 ? "(Job outcome)" : "Step \(step)",
             "sql_message_id": step == 2 && status == 0 ? "50000" : "0", "sql_severity": step == 2 && status == 0 ? "16" : "0", "message": message,
             "run_status": String(status), "run_date": String(date), "run_time": String(time), "run_duration": String(duration), "retries_attempted": "0"]
        }
        let session = AdminDataTest.session([("sysjobhistory AS h", AdminDataTest.table([
            row(10, step: 1, status: 1, time: 20_000, duration: 5), row(11, step: 2, status: 0, time: 20_005, duration: 1, message: "Boom."),
            row(12, step: 0, status: 0, time: 20_000, duration: 6, message: "The job failed."),
            row(13, step: 1, status: 1, time: 1_023_000 / 100, duration: 1_023_000), row(14, step: 0, status: 1, time: 10_230, duration: 1_023_000),
            row(15, step: 1, status: 1, date: 20_261_130, time: 20_000, duration: 4),
        ]))])
        let runs = try await SQLServerAgent.history(of: Self.job, runs: 10, clock: AdminDataTest.newYorkClock, session: session)
        #expect(runs.map(\.id) == [15, 14, 12] && runs.map(\.outcome) == [.inProgress, .succeeded, .failed])
        #expect(runs[2].steps.map(\.stepID) == [1, 2] && runs[2].steps[1].message == "Boom." && runs[2].steps[1].sqlSeverity == 16 && runs[2].duration == 6)
        #expect(runs[1].duration == 102 * 3600 + 30 * 60 && runs[0].steps.count == 1 && runs[0].started == AdminDataTest.local("2026-11-30T02:00:00"))
        #expect(session.sentSQL[0].contains("SELECT TOP (11) h.instance_id") && session.sentSQL[0].contains("HAVING COUNT(*) = 11"))
        #expect(session.sentSQL[0].contains("h.job_id = N'\(Self.jobID)'"))
        let all = AdminDataTest.session([("sysjobhistory AS h", AdminDataTest.table([]))])
        _ = try await SQLServerAgent.history(of: nil, clock: AdminDataTest.newYorkClock, session: all)
        #expect(all.sentSQL[0].contains("WHERE 1 = 1 AND h.step_id = 0"))
    }

    @Test("A step’s log comes from msdb’s step log table: catches the log of another job’s step read")
    func stepLog() async throws {
        let session = AdminDataTest.session([("sysjobstepslogs", AdminDataTest.rows(["log"], [["Processed 10 pages."]]))])
        #expect(try await SQLServerAgent.stepLog(job: Self.job, step: 2, session: session) == "Processed 10 pages.")
        #expect(session.sentSQL[0].contains("s.job_id = N'\(Self.jobID)' AND s.step_id = 2"))
    }

    // MARK: Alerts, operators, proxies, the log

    @Test("Alerts read their kind, counts and last times from sp_help_alert: catches a performance alert read as an event alert")
    func alerts() async throws {
        let session = AdminDataTest.session(server: AdminDataTest.windows2019, [("sp_help_alert", AdminDataTest.table([
            ["id": "1", "name": "Severity 17", "enabled": "1", "type": "1", "message_id": "0", "severity": "17", "database_name": nil, "event_description_keyword": nil,
             "delay_between_responses": "60", "include_event_description": "1", "notification_message": nil, "occurrence_count": "4", "last_occurrence_date": "20261129",
             "last_occurrence_time": "93000", "last_response_date": "0", "last_response_time": "0", "has_notification": "1",
             "job_id": "00000000-0000-0000-0000-000000000000", "job_name": nil, "category_name": "[Uncategorized]", "performance_condition": nil,
             "wmi_namespace": nil, "wmi_query": nil],
            ["id": "2", "name": "Log 90%", "enabled": "0", "type": "2", "message_id": "0", "severity": "0", "database_name": nil, "event_description_keyword": nil,
             "delay_between_responses": "0", "include_event_description": "0", "notification_message": nil, "occurrence_count": "0", "last_occurrence_date": "0",
             "last_occurrence_time": "0", "last_response_date": "0", "last_response_time": "0", "has_notification": "0", "job_id": Self.jobID, "job_name": "Nightly",
             "category_name": nil, "performance_condition": "SQLServer:Databases|Percent Log Used|shop|>|90", "wmi_namespace": nil, "wmi_query": nil],
        ]))])
        let alerts = try await SQLServerAgent.alerts(clock: AdminDataTest.newYorkClock, session: session)
        #expect(alerts.map(\.name) == ["Log 90%", "Severity 17"])
        #expect(alerts[1].condition == .event(messageID: 0, severity: 17, database: nil, keyword: nil) && alerts[1].jobID == nil && alerts[1].occurrenceCount == 4)
        #expect(alerts[1].lastOccurrence == AdminDataTest.local("2026-11-29T09:30:00") && alerts[1].lastResponse == nil)
        #expect(alerts[0].condition == .performance("SQLServer:Databases|Percent Log Used|shop|>|90") && alerts[0].jobID == Self.job && !alerts[0].isEnabled)
    }

    @Test("Operators read their addresses and pager days, and proxies their subsystems and principals: catches a pager’s days read from the wrong bits")
    func operatorsAndProxies() async throws {
        let session = AdminDataTest.session(server: AdminDataTest.windows2019, [
            ("FROM msdb.dbo.sysoperators", AdminDataTest.table([["id": "1", "name": "DBA", "enabled": "1", "email_address": "dba@example.com", "pager_address": nil,
                                                                  "netsend_address": nil, "pager_days": "62", "weekday_pager_start_time": "80000",
                                                                  "weekday_pager_end_time": "170000", "saturday_pager_start_time": "90000",
                                                                  "saturday_pager_end_time": "180000", "sunday_pager_start_time": "90000", "sunday_pager_end_time": "180000",
                                                                  "last_email_date": "20261128", "last_email_time": "235959", "last_pager_date": "0", "last_pager_time": "0",
                                                                  "last_netsend_date": "0", "last_netsend_time": "0"]])),
            ("FROM msdb.dbo.sysproxies", AdminDataTest.table([["proxy_id": "1", "name": "Runner", "enabled": "1", "description": nil, "credential_name": "RunAs",
                                                                "credential_identity": "CORP\\runner", "subsystems": "PowerShell\u{1F}CmdExec", "principals": "pug"]])),
        ])
        let person = try #require(try await SQLServerAgent.operators(clock: AdminDataTest.newYorkClock, session: session).first)
        #expect(person.pagerDays == [.monday, .tuesday, .wednesday, .thursday, .friday] && person.weekdayPagerStart == SQLServerAgentTime(hour: 8))
        #expect(person.lastEmail == AdminDataTest.local("2026-11-28T23:59:59") && person.lastPage == nil && person.emailAddress == "dba@example.com")
        let proxy = try #require(try await SQLServerAgent.proxies(session: session).first)
        #expect(proxy.subsystems == ["CmdExec", "PowerShell"] && proxy.principals == ["pug"] && proxy.credentialIdentity == "CORP\\runner")
        #expect(session.sentSQL.last?.contains("pl.flags WHEN 2") == true)
    }

    @Test("The Agent log reads newest first, its message numbers split from its text, and its archives with their dates: catches the log shown oldest first")
    func log() async throws {
        let session = AdminDataTest.session([
            ("sp_readerrorlog", AdminDataTest.rows(["LogDate", "ErrorLevel", "Text"], [
                ["2026-11-29 20:09:18.000", "3", "[508] Logging SQL Server Agent messages in file '/var/opt/mssql/log/sqlagent.out'."],
                ["2026-11-29 20:09:26.000", "2", "[375] Warning: The AlertEngine engine has been disabled"],
            ])),
            ("sp_enumerrorlogs", AdminDataTest.rows(["Archive #", "Date", "Log File Size (Byte)"], [["2", "11/29/2026  20:02", "6912"], ["0", "11/29/2026  20:09", "100"]])),
        ])
        let entries = try await SQLServerAgent.log(search: "Alert", clock: AdminDataTest.newYorkClock, session: session)
        #expect(entries.map(\.code) == [375, 508] && entries[0].level == .warning && entries[0].text == "Warning: The AlertEngine engine has been disabled")
        #expect(entries[1].date == AdminDataTest.local("2026-11-29T20:09:18") && entries.map(\.id) == [0, 1])
        #expect(session.sentSQL[0] == "EXEC sys.sp_readerrorlog @p1 = 0, @p2 = 2, @p3 = N'Alert';" && session.calls[0].database == "master")
        let archives = try await SQLServerAgent.logArchives(clock: AdminDataTest.newYorkClock, session: session)
        #expect(archives.map(\.id) == [0, 2] && archives[1].date == AdminDataTest.local("2026-11-29T20:02:00") && archives[1].sizeBytes == 6912)
        // A list without the current log, as Linux servers can send, still starts with it.
        let older = AdminDataTest.session([("sp_enumerrorlogs", AdminDataTest.rows(["Archive #", "Date", "Log File Size (Byte)"], [["1", "11/28/2026  08:00", "512"]]))])
        let listed = try await SQLServerAgent.logArchives(clock: AdminDataTest.newYorkClock, session: older)
        #expect(listed.map(\.id) == [0, 1] && listed[0].date == nil && listed[1].date == AdminDataTest.local("2026-11-28T08:00:00"))
    }

    // MARK: Changes

    @Test("Starting a job while Agent is stopped says to start Agent, and other refusals say what the login needs: catches error 22022 shown raw")
    func refusals() async throws {
        let stopped = AdminDataTest.session([("sp_start_job", [AdminDataTest.error("SQLServerAgent is not currently running so it cannot be notified of this action.", number: 22022)])])
        do {
            try await SQLServerAgent.start(Self.job, session: stopped)
            Issue.record("Starting should fail.")
        } catch let error as SQLServerToolsError {
            #expect(error.kind == .unavailable && error.message == "SQL Server Agent isn’t running, so PuggleDB can’t start the job: start SQL Server Agent on the server first.")
        }
        let denied = AdminDataTest.session([("sp_update_job", [AdminDataTest.error("Only members of sysadmin can change another user’s job.", number: 14260)])])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerAgent.setEnabled(Self.job, false, session: denied) }
        let fine = AdminDataTest.session([("sp_", [])])
        try await SQLServerAgent.stop(Self.job, session: fine)
        try await SQLServerAgent.delete(Self.job, session: fine)
        try await SQLServerAgent.run([SQLServerAgentStatements.cycleLog()], session: fine)
        #expect(fine.sentSQL == [SQLServerAgentStatements.stopJob(Self.job), SQLServerAgentStatements.deleteJob(Self.job), "EXEC msdb.dbo.sp_cycle_agent_errorlog;"])
        #expect(fine.calls.allSatisfy { $0.database == "msdb" })
    }

    @Test("Making or saving a job checks the draft first and sends nothing when nothing changed: catches a job without steps’ names sent to fail")
    func createAndSave() async throws {
        let session = AdminDataTest.session([("sp_add_job", []), ("sp_update_job", [])])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerAgent.create(SQLServerAgentJobDraft(name: ""), session: session) }
        #expect(session.sentSQL.isEmpty)
        try await SQLServerAgent.create(SQLServerAgentJobDraft(name: "Nightly", steps: [SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;")]), session: session)
        #expect(session.sentSQL.count == 1 && session.sentSQL[0].contains("sp_add_job"))
        let old = SQLServerAgentJobDetails(job: SQLServerAgentJob(id: Self.job, name: "Nightly", owner: "sa"), steps: [SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;")])
        try await SQLServerAgent.save(SQLServerAgentJobDraft(old), over: old, session: session)
        #expect(session.sentSQL.count == 1)
    }
}
