import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server Agent’s changes as T-SQL: a job made in one transaction, a job’s changes as the fewest msdb calls, and
/// every other msdb procedure the Agent tab uses.
@Suite("SQL Server Agent statements", .timeLimit(.minutes(1)))
struct SQLServerAgentStatementsTests {
    private static let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private static let start = SQLServerAgentDay(year: 2026, month: 11, day: 29)

    private static func details(steps: [SQLServerAgentStep], schedules: [SQLServerAgentSchedule] = []) -> SQLServerAgentJobDetails {
        SQLServerAgentJobDetails(job: SQLServerAgentJob(id: id, name: "Nightly", description: "Old", owner: "sa", stepCount: steps.count), startStepID: 1, steps: steps,
                                 schedules: schedules)
    }

    @Test("A new job is made in one transaction that rolls back at the first failing procedure, with its server, steps and schedules: catches a half-made job without a target server")
    func create() {
        let draft = SQLServerAgentJobDraft(name: "Nightly", description: "Back up shop", steps: [
            SQLServerAgentStep(id: 1, name: "Back up", command: "BACKUP DATABASE [shop] TO DISK = N'/b/shop.bak';", onSuccess: .goToNextStep, flags: .outputToStepHistory),
            SQLServerAgentStep(id: 2, name: "Tidy", command: "PRINT 'done';", database: "shop", onFailure: .goToStep(1), retryAttempts: 2, retryIntervalMinutes: 5),
        ], schedules: [SQLServerAgentSchedule(name: "Daily", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)), startDate: Self.start),
                       SQLServerAgentSchedule(id: 7, name: "Shared", frequency: .whenAgentStarts, startDate: Self.start)])
        let sql = SQLServerAgentStatements.createJob(draft)
        #expect(sql.hasPrefix("SET XACT_ABORT ON;\nBEGIN TRANSACTION;\nDECLARE @jobId uniqueidentifier;\nDECLARE @rc int;\n"))
        #expect(sql.contains("EXEC @rc = msdb.dbo.sp_add_job @job_name = N'Nightly', @enabled = 1, @description = N'Back up shop', @category_name = N'[Uncategorized (Local)]', @notify_level_eventlog = 2, @notify_level_email = 0, @notify_level_page = 0, @notify_level_netsend = 0, @delete_level = 0, @start_step_id = 1, @job_id = @jobId OUTPUT;"))
        #expect(sql.contains("EXEC @rc = msdb.dbo.sp_add_jobserver @job_id = @jobId, @server_name = N'(local)';"))
        #expect(sql.contains("EXEC @rc = msdb.dbo.sp_add_jobstep @job_id = @jobId, @step_id = 1, @step_name = N'Back up', @subsystem = N'TSQL', @command = N'BACKUP DATABASE [shop] TO DISK = N''/b/shop.bak'';', @database_name = N'master', @on_success_action = 3, @on_success_step_id = 0, @on_fail_action = 2, @on_fail_step_id = 0, @retry_attempts = 0, @retry_interval = 0, @flags = 4;"))
        #expect(sql.contains("@step_id = 2, @step_name = N'Tidy'") && sql.contains("@database_name = N'shop', @on_success_action = 1, @on_success_step_id = 0, @on_fail_action = 4, @on_fail_step_id = 1, @retry_attempts = 2, @retry_interval = 5"))
        #expect(sql.contains("EXEC @rc = msdb.dbo.sp_add_jobschedule @job_id = @jobId, @name = N'Daily', @enabled = 1, @freq_type = 4, @freq_interval = 1, @freq_subday_type = 1, @freq_subday_interval = 0, @freq_relative_interval = 0, @freq_recurrence_factor = 0, @active_start_date = 20261129, @active_end_date = 99991231, @active_start_time = 20000, @active_end_time = 235959;"))
        #expect(sql.contains("EXEC @rc = msdb.dbo.sp_attach_schedule @job_id = @jobId, @schedule_id = 7;"))
        #expect(sql.components(separatedBy: "IF @@ERROR <> 0 OR @rc <> 0 GOTO Failed;").count == 7)
        #expect(sql.hasSuffix("COMMIT TRANSACTION;\nRETURN;\nFailed:\nIF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;"))
    }

    @Test("A job’s changes update steps in place, add and delete only at the end, and send only what changed: catches every step rewritten for a renamed job")
    func changes() throws {
        let one = SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;")
        let two = SQLServerAgentStep(id: 2, name: "Two", command: "SELECT 2;")
        let three = SQLServerAgentStep(id: 3, name: "Three", command: "SELECT 3;")
        let old = Self.details(steps: [one, two, three])
        var draft = SQLServerAgentJobDraft(old)
        #expect(SQLServerAgentStatements.changes(from: old, to: draft) == nil)
        draft.name = "Nightly backup"
        let renamed = try #require(SQLServerAgentStatements.changes(from: old, to: draft))
        #expect(renamed.contains("EXEC @rc = msdb.dbo.sp_update_job @job_id = N'11111111-2222-3333-4444-555555555555', @new_name = N'Nightly backup';"))
        #expect(!renamed.contains("sp_update_jobstep") && !renamed.contains("sp_add_jobstep"))
        var edited = SQLServerAgentJobDraft(old)
        edited.steps = [one, SQLServerAgentStep(id: 2, name: "Two", command: "SELECT 22;")]
        let sql = try #require(SQLServerAgentStatements.changes(from: old, to: edited))
        #expect(sql.contains("sp_update_jobstep @job_id = N'11111111-2222-3333-4444-555555555555', @step_id = 2, @step_name = N'Two', @subsystem = N'TSQL', @command = N'SELECT 22;'"))
        #expect(sql.contains("sp_delete_jobstep @job_id = N'11111111-2222-3333-4444-555555555555', @step_id = 3;") && !sql.contains("@step_id = 1,"))
        var grown = SQLServerAgentJobDraft(old)
        grown.steps.append(SQLServerAgentStep(id: 4, name: "Four", command: "SELECT 4;"))
        grown.startStepID = 4
        let added = try #require(SQLServerAgentStatements.changes(from: old, to: grown))
        let addIndex = try #require(added.range(of: "sp_add_jobstep")?.lowerBound)
        let startIndex = try #require(added.range(of: "@start_step_id = 4")?.lowerBound)
        #expect(addIndex < startIndex)
    }

    @Test("A step moved to the database whose name differs only in how an accent is written is updated, to that database: catches a binary collation’s other database taken for the step’s own, and the move never sent")
    func stepMovedToTwinDatabase() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let old = Self.details(steps: [SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;", database: composed)])
        var draft = SQLServerAgentJobDraft(old)
        #expect(SQLServerAgentStatements.changes(from: old, to: draft) == nil)
        draft.steps[0].database = decomposed
        let sql = try #require(SQLServerAgentStatements.changes(from: old, to: draft))
        #expect(sql.contains("sp_update_jobstep @job_id = N'11111111-2222-3333-4444-555555555555', @step_id = 1,"))
        /// Whether the batch holds `text` as written, byte by byte (`contains` takes either way of writing the accent).
        func holds(_ text: String) -> Bool {
            let bytes = Array(sql.utf8), wanted = Array(text.utf8)
            return bytes.indices.contains { bytes[$0...].starts(with: wanted) }
        }
        #expect(holds("@database_name = N'" + decomposed + "'") && !holds(composed))
    }

    @Test("Schedules removed are detached and deleted when unused, changed ones updated, new ones made and picked ones attached: catches a shared schedule deleted with one job")
    func scheduleChanges() throws {
        let daily = SQLServerAgentSchedule(id: 5, name: "Daily", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)), startDate: Self.start, jobCount: 1)
        let weekly = SQLServerAgentSchedule(id: 6, name: "Weekly", frequency: .weekly(every: 1, on: [.monday]), startDate: Self.start, jobCount: 3)
        let old = Self.details(steps: [SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;")], schedules: [daily, weekly])
        var draft = SQLServerAgentJobDraft(old)
        var changed = weekly
        changed.jobCount = 2
        #expect(SQLServerAgentStatements.changes(from: old, to: { var d = draft; d.schedules = [daily, changed]; return d }()) == nil)
        var later = daily
        later.dailyFrequency = .once(at: SQLServerAgentTime(hour: 4))
        draft.schedules = [later, SQLServerAgentSchedule(name: "New", frequency: .whenAgentStarts, startDate: Self.start),
                           SQLServerAgentSchedule(id: 9, name: "Picked", frequency: .whenIdle, startDate: Self.start)]
        let sql = try #require(SQLServerAgentStatements.changes(from: old, to: draft))
        #expect(sql.contains("sp_detach_schedule @job_id = N'11111111-2222-3333-4444-555555555555', @schedule_id = 6, @delete_unused_schedule = 1;"))
        #expect(sql.contains("sp_update_schedule @schedule_id = 5, @new_name = N'Daily', @enabled = 1, @freq_type = 4") && sql.contains("@active_start_time = 40000"))
        #expect(sql.contains("sp_add_jobschedule @job_id = N'11111111-2222-3333-4444-555555555555', @name = N'New', @enabled = 1, @freq_type = 64"))
        #expect(sql.contains("sp_attach_schedule @job_id = N'11111111-2222-3333-4444-555555555555', @schedule_id = 9;"))
    }

    @Test("Notifications change only what changed, naming operators: catches every notification reset to never on a rename")
    func notificationChanges() throws {
        let old = Self.details(steps: [SQLServerAgentStep(id: 1, name: "One", command: "SELECT 1;")])
        var draft = SQLServerAgentJobDraft(old)
        draft.notifications.emailOperator = "DBA"
        draft.notifications.emailLevel = .onFailure
        draft.notifications.deleteLevel = .onSuccess
        let sql = try #require(SQLServerAgentStatements.changes(from: old, to: draft))
        #expect(sql.contains("sp_update_job @job_id = N'11111111-2222-3333-4444-555555555555', @notify_level_email = 2, @notify_email_operator_name = N'DBA', @delete_level = 1;"))
    }

    @Test("A draft says what Agent wouldn’t take: catches a step that goes to itself and a job with no name")
    func draftProblems() {
        var draft = SQLServerAgentJobDraft(name: " ", steps: [SQLServerAgentStep(id: 1, name: "A", command: "SELECT 1;", onFailure: .goToStep(1)),
                                                              SQLServerAgentStep(id: 3, name: "a", command: " ")])
        draft.startStepID = 5
        let problems = draft.problems
        #expect(problems.contains("Give the job a name.") && problems.contains("Steps must be numbered from 1 in order.")
                && problems.contains("Step 1 goes to step 1, which isn’t another step of the job.") && problems.contains("Step 3 has no T-SQL to run.")
                && problems.contains("The job starts at step 5, which it doesn’t have.") && problems.contains("Two steps have the same name."))
        #expect(SQLServerAgentJobDraft(name: "Fine", steps: [SQLServerAgentStep(id: 1, name: "A", command: "SELECT 1;")]).problems.isEmpty)
    }

    @Test("Every other msdb procedure is written with its documented parameters: catches a job started by name where the ID was meant")
    func procedures() {
        let id = Self.id.uuidString
        let clock = AdminDataTest.newYorkClock
        #expect(SQLServerAgentStatements.startJob(Self.id) == "EXEC msdb.dbo.sp_start_job @job_id = N'\(id)';")
        #expect(SQLServerAgentStatements.startJob(Self.id, atStep: "Tidy") == "EXEC msdb.dbo.sp_start_job @job_id = N'\(id)', @step_name = N'Tidy';")
        #expect(SQLServerAgentStatements.stopJob(Self.id) == "EXEC msdb.dbo.sp_stop_job @job_id = N'\(id)';")
        #expect(SQLServerAgentStatements.setJobEnabled(Self.id, false) == "EXEC msdb.dbo.sp_update_job @job_id = N'\(id)', @enabled = 0;")
        #expect(SQLServerAgentStatements.deleteJob(Self.id) == "EXEC msdb.dbo.sp_delete_job @job_id = N'\(id)', @delete_unused_schedule = 1;")
        #expect(SQLServerAgentStatements.purgeHistory(of: Self.id, olderThan: AdminDataTest.local("2026-01-01T00:00:00"), clock: clock)
            == "EXEC msdb.dbo.sp_purge_jobhistory @job_id = N'\(id)', @oldest_date = N'2026-01-01T00:00:00';")
        #expect(SQLServerAgentStatements.purgeHistory(of: nil, clock: clock) == "EXEC msdb.dbo.sp_purge_jobhistory;")
        #expect(SQLServerAgentStatements.deleteStep(2, of: Self.id) == "EXEC msdb.dbo.sp_delete_jobstep @job_id = N'\(id)', @step_id = 2;")
        #expect(SQLServerAgentStatements.attachSchedule(4, to: Self.id) == "EXEC msdb.dbo.sp_attach_schedule @job_id = N'\(id)', @schedule_id = 4;")
        #expect(SQLServerAgentStatements.detachSchedule(4, from: Self.id, deletesUnused: false)
            == "EXEC msdb.dbo.sp_detach_schedule @job_id = N'\(id)', @schedule_id = 4, @delete_unused_schedule = 0;")
        #expect(SQLServerAgentStatements.setScheduleEnabled(4, true) == "EXEC msdb.dbo.sp_update_schedule @schedule_id = 4, @enabled = 1;")
        #expect(SQLServerAgentStatements.deleteSchedule(4, force: true) == "EXEC msdb.dbo.sp_delete_schedule @schedule_id = 4, @force_delete = 1;")
        #expect(SQLServerAgentStatements.addSchedule(SQLServerAgentSchedule(name: "S", frequency: .whenIdle, startDate: Self.start))
            .hasPrefix("EXEC msdb.dbo.sp_add_schedule @schedule_name = N'S', @enabled = 1, @freq_type = 128"))
        #expect(SQLServerAgentStatements.addCategory("Backups") == "EXEC msdb.dbo.sp_add_category @class = N'JOB', @type = N'LOCAL', @name = N'Backups';")
        #expect(SQLServerAgentStatements.renameCategory("Backups", to: "Nightly") == "EXEC msdb.dbo.sp_update_category @class = N'JOB', @name = N'Backups', @new_name = N'Nightly';")
        #expect(SQLServerAgentStatements.deleteCategory("Nightly") == "EXEC msdb.dbo.sp_delete_category @class = N'JOB', @name = N'Nightly';")
        #expect(SQLServerAgentStatements.cycleLog() == "EXEC msdb.dbo.sp_cycle_agent_errorlog;")
        let step = SQLServerAgentStep(id: 2, name: "Shell", subsystem: .cmdExec, command: "dir", database: "shop", proxy: "Runner")
        #expect(SQLServerAgentStatements.addStep(step, to: Self.id).contains("@subsystem = N'CmdExec', @command = N'dir', @on_success_action = 1")
                && SQLServerAgentStatements.addStep(step, to: Self.id).hasSuffix("@flags = 0, @proxy_name = N'Runner';"))
        #expect(SQLServerAgentStatements.updateStep(step, of: Self.id).hasPrefix("EXEC msdb.dbo.sp_update_jobstep @job_id = N'\(id)', @step_id = 2"))
    }

    @Test("Alerts, notifications, operators and proxies are written through their msdb procedures: catches an alert’s condition lost")
    func alertsOperatorsProxies() {
        let severity = SQLServerAgentAlert(id: 0, name: "Severity 17", condition: .event(messageID: 0, severity: 17, database: nil, keyword: nil),
                                           delayBetweenResponses: 60, includeEventDescription: 1, jobID: Self.id)
        #expect(SQLServerAgentStatements.addAlert(severity) == "EXEC msdb.dbo.sp_add_alert @name = N'Severity 17', @enabled = 1, @delay_between_responses = 60, @include_event_description_in = 1, @message_id = 0, @severity = 17, @job_id = N'\(Self.id.uuidString)';")
        let log = SQLServerAgentAlert(id: 0, name: "Log 90%", condition: .performance("SQLServer:Databases|Percent Log Used|shop|>|90"))
        #expect(SQLServerAgentStatements.updateAlert(log, renamedFrom: "Log").contains("@name = N'Log', @new_name = N'Log 90%', @enabled = 1")
                && SQLServerAgentStatements.updateAlert(log).contains("@performance_condition = N'SQLServer:Databases|Percent Log Used|shop|>|90'"))
        #expect(SQLServerAgentStatements.setAlertEnabled("Log 90%", false) == "EXEC msdb.dbo.sp_update_alert @name = N'Log 90%', @enabled = 0;")
        #expect(SQLServerAgentStatements.deleteAlert("Log 90%") == "EXEC msdb.dbo.sp_delete_alert @name = N'Log 90%';")
        #expect(SQLServerAgentStatements.addNotification(alert: "Severity 17", operator: "DBA", methods: [.email, .pager])
            == "EXEC msdb.dbo.sp_add_notification @alert_name = N'Severity 17', @operator_name = N'DBA', @notification_method = 3;")
        #expect(SQLServerAgentStatements.deleteNotification(alert: "Severity 17", operator: "DBA")
            == "EXEC msdb.dbo.sp_delete_notification @alert_name = N'Severity 17', @operator_name = N'DBA';")
        let dba = SQLServerAgentOperator(name: "DBA", emailAddress: "dba@example.com", pagerDays: [.monday, .friday])
        #expect(SQLServerAgentStatements.addOperator(dba).hasPrefix("EXEC msdb.dbo.sp_add_operator @name = N'DBA', @enabled = 1, @email_address = N'dba@example.com', @pager_address = N'', @netsend_address = N'', @pager_days = 34, @weekday_pager_start_time = 90000"))
        #expect(SQLServerAgentStatements.updateOperator(dba, renamedFrom: "Ops").hasPrefix("EXEC msdb.dbo.sp_update_operator @name = N'Ops', @new_name = N'DBA'"))
        #expect(SQLServerAgentStatements.setOperatorEnabled("DBA", false) == "EXEC msdb.dbo.sp_update_operator @name = N'DBA', @enabled = 0;")
        #expect(SQLServerAgentStatements.deleteOperator("DBA", reassigningTo: "Ops") == "EXEC msdb.dbo.sp_delete_operator @name = N'DBA', @reassign_to_operator = N'Ops';")
        #expect(SQLServerAgentStatements.addProxy("Runner", credential: "RunAs") == "EXEC msdb.dbo.sp_add_proxy @proxy_name = N'Runner', @credential_name = N'RunAs', @enabled = 1;")
        #expect(SQLServerAgentStatements.setProxyEnabled("Runner", false) == "EXEC msdb.dbo.sp_update_proxy @proxy_name = N'Runner', @enabled = 0;")
        #expect(SQLServerAgentStatements.deleteProxy("Runner") == "EXEC msdb.dbo.sp_delete_proxy @proxy_name = N'Runner';")
        #expect(SQLServerAgentStatements.grantProxy("Runner", toSubsystem: .cmdExec) == "EXEC msdb.dbo.sp_grant_proxy_to_subsystem @proxy_name = N'Runner', @subsystem_name = N'CmdExec';")
        #expect(SQLServerAgentStatements.revokeProxy("Runner", fromSubsystem: .powerShell) == "EXEC msdb.dbo.sp_revoke_proxy_from_subsystem @proxy_name = N'Runner', @subsystem_name = N'PowerShell';")
        #expect(SQLServerAgentStatements.grantLogin("pug", toProxy: "Runner") == "EXEC msdb.dbo.sp_grant_login_to_proxy @login_name = N'pug', @proxy_name = N'Runner';")
        #expect(SQLServerAgentStatements.revokeLogin("pug", fromProxy: "Runner") == "EXEC msdb.dbo.sp_revoke_login_from_proxy @name = N'pug', @proxy_name = N'Runner';")
    }
}
