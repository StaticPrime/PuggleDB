import Foundation

/// SQL Server Agent’s changes as T-SQL, every one through msdb’s own procedures (never by writing its tables), for the
/// sheets to show before they run. A job made or changed is one batch in a transaction that rolls back at the first
/// procedure that fails, so a job is never left half made.
public enum SQLServerAgentStatements {
    typealias Argument = AdminDataSQL.Argument

    // MARK: Jobs

    /// The batch that makes a job: sp_add_job, sp_add_jobserver (without which it can’t run), its steps, and its
    /// schedules (new ones made with sp_add_jobschedule, shared ones picked with sp_attach_schedule).
    public static func createJob(_ draft: SQLServerAgentJobDraft) -> String {
        var calls: [Call] = [Call("sp_add_job", jobArguments(draft, old: nil, job: nil) + [("job_id", .raw("@jobId OUTPUT"))]),
                             Call("sp_add_jobserver", [("job_id", .raw("@jobId")), ("server_name", .text("(local)"))])]
        calls += draft.steps.map { Call("sp_add_jobstep", stepArguments($0, job: .raw("@jobId"))) }
        calls += draft.schedules.map { scheduleCall($0, job: .raw("@jobId")) }
        return transaction(calls, declaring: "DECLARE @jobId uniqueidentifier;\n")
    }

    /// The batch that turns `old` into `draft`: steps updated in place by position, added at the end or deleted from the
    /// end; schedules detached (and deleted when no other job uses them), updated, made or picked; then sp_update_job
    /// with only what changed (its start step last, once the steps are there). Nil when nothing changed.
    public static func changes(from old: SQLServerAgentJobDetails, to draft: SQLServerAgentJobDraft) -> String? {
        let job: Argument = .text(old.job.id.uuidString)
        var calls: [Call] = []
        let oldSteps = old.steps.sorted { $0.id < $1.id }
        for (index, step) in draft.steps.enumerated() where index < oldSteps.count && !oldSteps[index].isDefined(like: step) {
            calls.append(Call("sp_update_jobstep", stepArguments(step, job: job)))
        }
        if draft.steps.count > oldSteps.count {
            calls += draft.steps[oldSteps.count...].map { Call("sp_add_jobstep", stepArguments($0, job: job)) }
        }
        if oldSteps.count > draft.steps.count {
            calls += oldSteps[draft.steps.count...].reversed().map { Call("sp_delete_jobstep", [("job_id", job), ("step_id", .number($0.id))]) }
        }
        let kept = Set(draft.schedules.map(\.id))
        for schedule in old.schedules where !kept.contains(schedule.id) {
            calls.append(Call("sp_detach_schedule", [("job_id", job), ("schedule_id", .number(schedule.id)), ("delete_unused_schedule", .flag(true))]))
        }
        let existing = Dictionary(old.schedules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for schedule in draft.schedules {
            if let before = existing[schedule.id] {
                if definition(before) != definition(schedule) { calls.append(Call("sp_update_schedule", updateScheduleArguments(schedule))) }
            } else {
                calls.append(scheduleCall(schedule, job: job))
            }
        }
        let update = jobArguments(draft, old: old, job: job)
        if update.count > 1 { calls.append(Call("sp_update_job", update)) }
        return calls.isEmpty ? nil : transaction(calls, declaring: "")
    }

    /// `EXEC msdb.dbo.sp_delete_job …`: deletes the job, its steps and history, and the schedules no other job uses.
    public static func deleteJob(_ id: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_job", [("job_id", .text(id.uuidString)), ("delete_unused_schedule", .flag(true))])
    }

    /// `EXEC msdb.dbo.sp_start_job …`, at a step when one is named. It returns once the job is queued.
    public static func startJob(_ id: UUID, atStep step: String? = nil) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_start_job", [("job_id", .text(id.uuidString))] + (step.map { [("step_name", .text($0))] } ?? []))
    }

    /// `EXEC msdb.dbo.sp_stop_job …`.
    public static func stopJob(_ id: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_stop_job", [("job_id", .text(id.uuidString))])
    }

    /// `EXEC msdb.dbo.sp_update_job … @enabled = 0|1;`.
    public static func setJobEnabled(_ id: UUID, _ enabled: Bool) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_job", [("job_id", .text(id.uuidString)), ("enabled", .flag(enabled))])
    }

    /// `EXEC msdb.dbo.sp_purge_jobhistory`: a job’s history (or every job’s), older than a date in the server’s time when
    /// one is given, else all of it.
    public static func purgeHistory(of job: UUID?, olderThan date: Date? = nil, clock: SQLServerServerClock) -> String {
        var arguments: [(String, Argument)] = []
        if let job { arguments.append(("job_id", .text(job.uuidString))) }
        if let date { arguments.append(("oldest_date", .text(clock.serverTime(date)))) }
        return AdminDataSQL.exec("msdb.dbo.sp_purge_jobhistory", arguments)
    }

    // MARK: Steps

    /// `EXEC msdb.dbo.sp_add_jobstep …` for a step added to a job.
    public static func addStep(_ step: SQLServerAgentStep, to job: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_jobstep", stepArguments(step, job: .text(job.uuidString)))
    }

    /// `EXEC msdb.dbo.sp_update_jobstep …` with the step’s whole definition.
    public static func updateStep(_ step: SQLServerAgentStep, of job: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_jobstep", stepArguments(step, job: .text(job.uuidString)))
    }

    /// `EXEC msdb.dbo.sp_delete_jobstep …`; the steps after it move up a number.
    public static func deleteStep(_ stepID: Int, of job: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_jobstep", [("job_id", .text(job.uuidString)), ("step_id", .number(stepID))])
    }

    // MARK: Schedules

    /// `EXEC msdb.dbo.sp_add_schedule …`: a shared schedule of its own, for jobs to pick.
    public static func addSchedule(_ schedule: SQLServerAgentSchedule) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_schedule", [("schedule_name", .text(schedule.name)), ("enabled", .flag(schedule.isEnabled))]
                            + schedule.parameters.map { ($0.name, .number($0.value)) })
    }

    /// `EXEC msdb.dbo.sp_attach_schedule …`: a job picks a shared schedule.
    public static func attachSchedule(_ scheduleID: Int, to job: UUID) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_attach_schedule", [("job_id", .text(job.uuidString)), ("schedule_id", .number(scheduleID))])
    }

    /// `EXEC msdb.dbo.sp_detach_schedule …`, deleting the schedule when no other job uses it (when asked).
    public static func detachSchedule(_ scheduleID: Int, from job: UUID, deletesUnused: Bool = true) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_detach_schedule", [("job_id", .text(job.uuidString)), ("schedule_id", .number(scheduleID)),
                                                          ("delete_unused_schedule", .flag(deletesUnused))])
    }

    /// `EXEC msdb.dbo.sp_update_schedule …` with the schedule’s whole definition; every job using it changes.
    public static func updateSchedule(_ schedule: SQLServerAgentSchedule) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_schedule", updateScheduleArguments(schedule))
    }

    /// `EXEC msdb.dbo.sp_update_schedule … @enabled = 0|1;`.
    public static func setScheduleEnabled(_ scheduleID: Int, _ enabled: Bool) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_schedule", [("schedule_id", .number(scheduleID)), ("enabled", .flag(enabled))])
    }

    /// `EXEC msdb.dbo.sp_delete_schedule …`; `force` deletes it even while jobs use it.
    public static func deleteSchedule(_ scheduleID: Int, force: Bool = false) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_schedule", [("schedule_id", .number(scheduleID)), ("force_delete", .flag(force))])
    }

    // MARK: Categories

    /// `EXEC msdb.dbo.sp_add_category …` for a local job category.
    public static func addCategory(_ name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_category", [("class", .text("JOB")), ("type", .text("LOCAL")), ("name", .text(name))])
    }

    /// `EXEC msdb.dbo.sp_update_category …`, renaming a job category.
    public static func renameCategory(_ name: String, to newName: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_category", [("class", .text("JOB")), ("name", .text(name)), ("new_name", .text(newName))])
    }

    /// `EXEC msdb.dbo.sp_delete_category …`; its jobs go to “[Uncategorized (Local)]”.
    public static func deleteCategory(_ name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_category", [("class", .text("JOB")), ("name", .text(name))])
    }

    // MARK: Alerts

    /// `EXEC msdb.dbo.sp_add_alert …` for an alert on an event, a performance condition or a WMI event.
    public static func addAlert(_ alert: SQLServerAgentAlert) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_alert", [("name", .text(alert.name))] + alertArguments(alert))
    }

    /// `EXEC msdb.dbo.sp_update_alert …` with the alert’s whole definition.
    public static func updateAlert(_ alert: SQLServerAgentAlert, renamedFrom name: String? = nil) -> String {
        var arguments: [(String, Argument)] = [("name", .text(name ?? alert.name))]
        if let name, name != alert.name { arguments.append(("new_name", .text(alert.name))) }
        return AdminDataSQL.exec("msdb.dbo.sp_update_alert", arguments + alertArguments(alert))
    }

    /// `EXEC msdb.dbo.sp_update_alert … @enabled = 0|1;`.
    public static func setAlertEnabled(_ name: String, _ enabled: Bool) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_alert", [("name", .text(name)), ("enabled", .flag(enabled))])
    }

    /// `EXEC msdb.dbo.sp_delete_alert …`.
    public static func deleteAlert(_ name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_alert", [("name", .text(name))])
    }

    /// How an operator is notified of an alert, added up as msdb takes it.
    public struct NotificationMethods: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// By e-mail.
        public static let email = NotificationMethods(rawValue: 1)
        /// By pager.
        public static let pager = NotificationMethods(rawValue: 2)
        /// By net send.
        public static let netSend = NotificationMethods(rawValue: 4)
    }

    /// `EXEC msdb.dbo.sp_add_notification …`: an alert notifies an operator.
    public static func addNotification(alert: String, operator name: String, methods: NotificationMethods) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_notification", [("alert_name", .text(alert)), ("operator_name", .text(name)), ("notification_method", .number(methods.rawValue))])
    }

    /// `EXEC msdb.dbo.sp_update_notification …`.
    public static func updateNotification(alert: String, operator name: String, methods: NotificationMethods) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_notification", [("alert_name", .text(alert)), ("operator_name", .text(name)), ("notification_method", .number(methods.rawValue))])
    }

    /// `EXEC msdb.dbo.sp_delete_notification …`.
    public static func deleteNotification(alert: String, operator name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_notification", [("alert_name", .text(alert)), ("operator_name", .text(name))])
    }

    // MARK: Operators

    /// `EXEC msdb.dbo.sp_add_operator …`.
    public static func addOperator(_ person: SQLServerAgentOperator) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_operator", [("name", .text(person.name))] + operatorArguments(person))
    }

    /// `EXEC msdb.dbo.sp_update_operator …`, renaming it when its name changed.
    public static func updateOperator(_ person: SQLServerAgentOperator, renamedFrom name: String? = nil) -> String {
        var arguments: [(String, Argument)] = [("name", .text(name ?? person.name))]
        if let name, name != person.name { arguments.append(("new_name", .text(person.name))) }
        return AdminDataSQL.exec("msdb.dbo.sp_update_operator", arguments + operatorArguments(person))
    }

    /// `EXEC msdb.dbo.sp_update_operator … @enabled = 0|1;`.
    public static func setOperatorEnabled(_ name: String, _ enabled: Bool) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_operator", [("name", .text(name)), ("enabled", .flag(enabled))])
    }

    /// `EXEC msdb.dbo.sp_delete_operator …`, handing its alerts and jobs to another operator when one is named.
    public static func deleteOperator(_ name: String, reassigningTo other: String? = nil) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_operator", [("name", .text(name))] + (other.map { [("reassign_to_operator", .text($0))] } ?? []))
    }

    // MARK: Proxies

    /// `EXEC msdb.dbo.sp_add_proxy …` over a credential.
    public static func addProxy(_ name: String, credential: String, enabled: Bool = true, description: String? = nil) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_add_proxy", [("proxy_name", .text(name)), ("credential_name", .text(credential)), ("enabled", .flag(enabled))]
                            + (description.map { [("description", .text($0))] } ?? []))
    }

    /// `EXEC msdb.dbo.sp_update_proxy … @enabled = 0|1;`.
    public static func setProxyEnabled(_ name: String, _ enabled: Bool) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_update_proxy", [("proxy_name", .text(name)), ("enabled", .flag(enabled))])
    }

    /// `EXEC msdb.dbo.sp_delete_proxy …`.
    public static func deleteProxy(_ name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_delete_proxy", [("proxy_name", .text(name))])
    }

    /// `EXEC msdb.dbo.sp_grant_proxy_to_subsystem …`.
    public static func grantProxy(_ name: String, toSubsystem subsystem: SQLServerAgentSubsystem) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_grant_proxy_to_subsystem", [("proxy_name", .text(name)), ("subsystem_name", .text(subsystem.name))])
    }

    /// `EXEC msdb.dbo.sp_revoke_proxy_from_subsystem …`.
    public static func revokeProxy(_ name: String, fromSubsystem subsystem: SQLServerAgentSubsystem) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_revoke_proxy_from_subsystem", [("proxy_name", .text(name)), ("subsystem_name", .text(subsystem.name))])
    }

    /// `EXEC msdb.dbo.sp_grant_login_to_proxy …`: a login may use the proxy.
    public static func grantLogin(_ login: String, toProxy name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_grant_login_to_proxy", [("login_name", .text(login)), ("proxy_name", .text(name))])
    }

    /// `EXEC msdb.dbo.sp_revoke_login_from_proxy …`.
    public static func revokeLogin(_ login: String, fromProxy name: String) -> String {
        AdminDataSQL.exec("msdb.dbo.sp_revoke_login_from_proxy", [("name", .text(login)), ("proxy_name", .text(name))])
    }

    // MARK: The log

    /// `EXEC msdb.dbo.sp_cycle_agent_errorlog;`: starts a new Agent error log, keeping the old ones as archives.
    public static func cycleLog() -> String {
        AdminDataSQL.exec("msdb.dbo.sp_cycle_agent_errorlog", [])
    }

    // MARK: Pieces

    /// One msdb procedure call in a transactional batch.
    struct Call {
        var procedure: String
        var arguments: [(String, Argument)]

        init(_ procedure: String, _ arguments: [(String, Argument)]) {
            self.procedure = procedure
            self.arguments = arguments
        }
    }

    /// Calls in a transaction, each checked: a procedure that fails (its error goes to the client) rolls everything
    /// back. Text an argument can’t hold as a constant is set in a variable first (`AdminDataSQL.arguments`).
    static func transaction(_ calls: [Call], declaring: String) -> String {
        var text = "SET XACT_ABORT ON;\nBEGIN TRANSACTION;\n" + declaring + "DECLARE @rc int;\n"
        var variables = 0
        for call in calls {
            let written = AdminDataSQL.arguments(call.arguments, counting: &variables)
            let arguments = written.list
            text += written.declarations
            text += "EXEC @rc = msdb.dbo.\(call.procedure)\(arguments.isEmpty ? "" : " " + arguments);\n"
            text += "IF @@ERROR <> 0 OR @rc <> 0 GOTO Failed;\n"
        }
        text += "COMMIT TRANSACTION;\nRETURN;\nFailed:\nIF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;"
        return text
    }

    static func jobArguments(_ draft: SQLServerAgentJobDraft, old: SQLServerAgentJobDetails?, job: Argument?) -> [(String, Argument)] {
        var arguments: [(String, Argument)] = []
        if let job { arguments.append(("job_id", job)) }
        func changed<T: Equatable>(_ new: T, _ before: T?) -> Bool { old == nil || before != new }
        if old == nil { arguments.append(("job_name", .text(draft.name))) } else if changed(draft.name, old?.job.name) { arguments.append(("new_name", .text(draft.name))) }
        if changed(draft.isEnabled, old?.job.isEnabled) { arguments.append(("enabled", .flag(draft.isEnabled))) }
        if changed(draft.description, old?.job.description) { arguments.append(("description", .text(draft.description))) }
        if changed(draft.category, old?.job.category) { arguments.append(("category_name", .text(draft.category))) }
        if let owner = draft.owner, changed(owner, old?.job.owner) { arguments.append(("owner_login_name", .text(owner))) }
        let notifications = draft.notifications
        let before = old?.notifications
        if changed(notifications.eventLogLevel, before?.eventLogLevel) { arguments.append(("notify_level_eventlog", .number(notifications.eventLogLevel.rawValue))) }
        if changed(notifications.emailLevel, before?.emailLevel) { arguments.append(("notify_level_email", .number(notifications.emailLevel.rawValue))) }
        if let name = notifications.emailOperator, changed(name, before?.emailOperator) { arguments.append(("notify_email_operator_name", .text(name))) }
        if changed(notifications.pageLevel, before?.pageLevel) { arguments.append(("notify_level_page", .number(notifications.pageLevel.rawValue))) }
        if let name = notifications.pageOperator, changed(name, before?.pageOperator) { arguments.append(("notify_page_operator_name", .text(name))) }
        if changed(notifications.netSendLevel, before?.netSendLevel) { arguments.append(("notify_level_netsend", .number(notifications.netSendLevel.rawValue))) }
        if let name = notifications.netSendOperator, changed(name, before?.netSendOperator) { arguments.append(("notify_netsend_operator_name", .text(name))) }
        if changed(notifications.deleteLevel, before?.deleteLevel) { arguments.append(("delete_level", .number(notifications.deleteLevel.rawValue))) }
        if changed(draft.startStepID, old?.startStepID), !draft.steps.isEmpty || old == nil { arguments.append(("start_step_id", .number(max(draft.startStepID, 1)))) }
        return arguments
    }

    static func stepArguments(_ step: SQLServerAgentStep, job: Argument) -> [(String, Argument)] {
        var arguments: [(String, Argument)] = [("job_id", job), ("step_id", .number(step.id)), ("step_name", .text(step.name)), ("subsystem", .text(step.subsystem.name)),
                                               ("command", .text(step.command))]
        if step.subsystem == .tsql {
            arguments.append(("database_name", .text(step.database ?? "master")))
            if let user = step.databaseUser, !user.isEmpty { arguments.append(("database_user_name", .text(user))) }
        }
        arguments += [("on_success_action", .number(step.onSuccess.code)), ("on_success_step_id", .number(step.onSuccess.stepID)),
                      ("on_fail_action", .number(step.onFailure.code)), ("on_fail_step_id", .number(step.onFailure.stepID)),
                      ("retry_attempts", .number(max(step.retryAttempts, 0))), ("retry_interval", .number(max(step.retryIntervalMinutes, 0)))]
        if let file = step.outputFile, !file.isEmpty { arguments.append(("output_file_name", .text(file))) }
        arguments.append(("flags", .number(step.flags.rawValue)))
        if let proxy = step.proxy, !proxy.isEmpty, step.subsystem != .tsql { arguments.append(("proxy_name", .text(proxy))) }
        return arguments
    }

    static func scheduleCall(_ schedule: SQLServerAgentSchedule, job: Argument) -> Call {
        if schedule.id != 0 { return Call("sp_attach_schedule", [("job_id", job), ("schedule_id", .number(schedule.id))]) }
        return Call("sp_add_jobschedule", [("job_id", job), ("name", .text(schedule.name)), ("enabled", .flag(schedule.isEnabled))]
                        + schedule.parameters.map { ($0.name, .number($0.value)) })
    }

    static func updateScheduleArguments(_ schedule: SQLServerAgentSchedule) -> [(String, Argument)] {
        [("schedule_id", .number(schedule.id)), ("new_name", .text(schedule.name)), ("enabled", .flag(schedule.isEnabled))]
            + schedule.parameters.map { ($0.name, .number($0.value)) }
    }

    /// A schedule as it’s defined, without how many jobs use it.
    static func definition(_ schedule: SQLServerAgentSchedule) -> SQLServerAgentSchedule {
        var copy = schedule
        copy.jobCount = nil
        copy.uid = nil
        return copy
    }

    static func alertArguments(_ alert: SQLServerAgentAlert) -> [(String, Argument)] {
        var arguments: [(String, Argument)] = [("enabled", .flag(alert.isEnabled)), ("delay_between_responses", .number(max(alert.delayBetweenResponses, 0))),
                                               ("include_event_description_in", .number(alert.includeEventDescription))]
        if let message = alert.notificationMessage { arguments.append(("notification_message", .text(message))) }
        switch alert.condition {
        case .event(let messageID, let severity, let database, let keyword):
            arguments += [("message_id", .number(messageID)), ("severity", .number(severity))]
            if let database, !database.isEmpty { arguments.append(("database_name", .text(database))) }
            if let keyword, !keyword.isEmpty { arguments.append(("event_description_keyword", .text(keyword))) }
        case .performance(let condition):
            arguments.append(("performance_condition", .text(condition)))
        case .wmi(let namespace, let query):
            arguments += [("wmi_namespace", .text(namespace)), ("wmi_query", .text(query))]
        }
        if let job = alert.jobID { arguments.append(("job_id", .text(job.uuidString))) }
        if let category = alert.category, !category.isEmpty { arguments.append(("category_name", .text(category))) }
        return arguments
    }

    static func operatorArguments(_ person: SQLServerAgentOperator) -> [(String, Argument)] {
        [("enabled", .flag(person.isEnabled)), ("email_address", .text(person.emailAddress ?? "")), ("pager_address", .text(person.pagerAddress ?? "")),
         ("netsend_address", .text(person.netSendAddress ?? "")), ("pager_days", .number(person.pagerDays.reduce(0) { $0 | $1.bit })),
         ("weekday_pager_start_time", .number(person.weekdayPagerStart.encoded)), ("weekday_pager_end_time", .number(person.weekdayPagerEnd.encoded)),
         ("saturday_pager_start_time", .number(person.saturdayPagerStart.encoded)), ("saturday_pager_end_time", .number(person.saturdayPagerEnd.encoded)),
         ("sunday_pager_start_time", .number(person.sundayPagerStart.encoded)), ("sunday_pager_end_time", .number(person.sundayPagerEnd.encoded))]
    }
}
