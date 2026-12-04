import Foundation

// MARK: Status

/// SQL Server Agent on the server: whether it runs, and what the login may do with it.
public struct SQLServerAgentStatus: Hashable, Sendable {
    /// Whether Agent’s service is running; nil when the login can’t see other sessions (VIEW SERVER STATE) to tell.
    public var isRunning: Bool?
    /// The `Agent XPs` option, which Agent turns on when it starts (off when it never has, as on Linux by default).
    public var agentXPsEnabled: Bool
    /// The login is a sysadmin.
    public var isSysadmin: Bool
    /// The login’s msdb roles for Agent: SQLAgentUserRole, SQLAgentReaderRole, SQLAgentOperatorRole.
    public var roles: [String]
    /// The server’s platform, for the advice on turning Agent on.
    public var hostPlatform: String

    public init(isRunning: Bool?, agentXPsEnabled: Bool, isSysadmin: Bool, roles: [String] = [], hostPlatform: String = "Linux") {
        self.isRunning = isRunning
        self.agentXPsEnabled = agentXPsEnabled
        self.isSysadmin = isSysadmin
        self.roles = roles
        self.hostPlatform = hostPlatform
    }

    /// Sees every job, not just its own (sysadmin, SQLAgentReaderRole or SQLAgentOperatorRole).
    public var canSeeAllJobs: Bool { isSysadmin || roles.contains("SQLAgentReaderRole") || roles.contains("SQLAgentOperatorRole") }
    /// Starts, stops, enables and disables any job (sysadmin or SQLAgentOperatorRole).
    public var canOperateAllJobs: Bool { isSysadmin || roles.contains("SQLAgentOperatorRole") }
    /// May use Agent at all.
    public var canUseAgent: Bool { isSysadmin || !roles.isEmpty }

    /// Why Agent can’t be used (or does nothing now), as a sentence with what to do; nil when it’s running and usable.
    public var problem: String? {
        if !canUseAgent {
            return "Your login can’t use SQL Server Agent: it needs to be a sysadmin, or a member of one of msdb’s roles SQLAgentUserRole, "
                + "SQLAgentReaderRole or SQLAgentOperatorRole."
        }
        if !agentXPsEnabled || isRunning == false {
            if SQLServerPathStyle(hostPlatform: hostPlatform) == .posix {
                return "SQL Server Agent is turned off on this server. Turn it on in SQL Server’s configuration (sqlagent.enabled), or for a container "
                    + "with the environment variable MSSQL_AGENT_ENABLED=true, then restart SQL Server."
            }
            return "SQL Server Agent isn’t running: start its service on the server. Jobs can still be edited, but nothing runs until it starts."
        }
        return nil
    }
}

// MARK: Outcomes

/// How a job or step run ended.
public enum SQLServerAgentRunOutcome: String, Hashable, Sendable, CaseIterable {
    case failed
    case succeeded
    /// Failed, and waiting to try again.
    case retry
    case canceled
    case inProgress
    case unknown

    /// The outcome from sysjobhistory’s `run_status` (0 failed, 1 succeeded, 2 retry, 3 canceled, 4 in progress).
    public init(runStatus: Int) {
        self = switch runStatus {
        case 0: .failed
        case 1: .succeeded
        case 2: .retry
        case 3: .canceled
        case 4: .inProgress
        default: .unknown
        }
    }

    /// The outcome from sysjobservers’ and sysjobsteps’ `last_run_outcome` (0 failed, 1 succeeded, 2 retry, 3 canceled,
    /// 5 unknown).
    public init(lastRunOutcome: Int) {
        self = lastRunOutcome == 5 ? .unknown : SQLServerAgentRunOutcome(runStatus: lastRunOutcome)
    }

    /// "Failed", "Succeeded", "Retry", "Canceled", "In progress", "Unknown".
    public var displayName: String {
        switch self {
        case .failed: "Failed"
        case .succeeded: "Succeeded"
        case .retry: "Retry"
        case .canceled: "Canceled"
        case .inProgress: "In progress"
        case .unknown: "Unknown"
        }
    }
}

// MARK: Jobs

/// A job as the job activity list shows it: what it is, whether it runs now, how it last ended and when it runs next.
/// Times are the server’s local times (see `SQLServerServerClock`).
public struct SQLServerAgentJob: Hashable, Sendable, Identifiable {
    /// msdb’s ID for the job.
    public var id: UUID
    /// The job’s name.
    public var name: String
    /// What the job is for.
    public var description: String
    /// Whether the job may run.
    public var isEnabled: Bool
    /// The job’s category.
    public var category: String
    /// The login that owns the job.
    public var owner: String
    /// When the job was made, in the server’s time.
    public var created: Date?
    /// When the job was last changed, in the server’s time.
    public var modified: Date?
    /// Running now, in Agent’s current session.
    public var isRunning: Bool
    /// When the run going on started.
    public var runStarted: Date?
    /// The step the running job finished last; nil before its first step finishes.
    public var lastExecutedStep: Int?
    /// How the job last ended; nil before its first run.
    public var lastRunOutcome: SQLServerAgentRunOutcome?
    /// When the job last ran, in the server’s time.
    public var lastRun: Date?
    /// Seconds.
    public var lastRunDuration: Int?
    /// What the job’s last run reported.
    public var lastRunMessage: String?
    /// When the job runs next, in the server’s time; nil when it isn’t scheduled.
    public var nextRun: Date?
    /// How many steps the job has.
    public var stepCount: Int
    /// Enabled schedules.
    public var scheduleCount: Int
    /// The job targets this server (sp_add_jobserver), without which it can’t run.
    public var hasTarget: Bool

    public init(id: UUID, name: String, description: String = "", isEnabled: Bool = true, category: String = "[Uncategorized (Local)]", owner: String = "",
                created: Date? = nil, modified: Date? = nil, isRunning: Bool = false, runStarted: Date? = nil, lastExecutedStep: Int? = nil,
                lastRunOutcome: SQLServerAgentRunOutcome? = nil, lastRun: Date? = nil, lastRunDuration: Int? = nil, lastRunMessage: String? = nil,
                nextRun: Date? = nil, stepCount: Int = 0, scheduleCount: Int = 0, hasTarget: Bool = true) {
        self.id = id
        self.name = name
        self.description = description
        self.isEnabled = isEnabled
        self.category = category
        self.owner = owner
        self.created = created
        self.modified = modified
        self.isRunning = isRunning
        self.runStarted = runStarted
        self.lastExecutedStep = lastExecutedStep
        self.lastRunOutcome = lastRunOutcome
        self.lastRun = lastRun
        self.lastRunDuration = lastRunDuration
        self.lastRunMessage = lastRunMessage
        self.nextRun = nextRun
        self.stepCount = stepCount
        self.scheduleCount = scheduleCount
        self.hasTarget = hasTarget
    }

    /// It can run: it has steps and targets this server.
    public var isRunnable: Bool { stepCount > 0 && hasTarget }
    /// It has an enabled schedule.
    public var isScheduled: Bool { scheduleCount > 0 }
}

/// What a step runs in: T-SQL, which PuggleDB edits, or another subsystem, shown read-only.
public enum SQLServerAgentSubsystem: Hashable, Sendable {
    case tsql
    case cmdExec
    case powerShell
    case ssis
    case analysisCommand
    case analysisQuery
    case distribution
    case snapshot
    case logReader
    case merge
    case queueReader
    case activeScripting
    case other(String)

    /// The subsystem from its name in msdb (`TSQL`, `CmdExec`…), without regard to case.
    public init(name: String) {
        self = switch name.uppercased() {
        case "TSQL": .tsql
        case "CMDEXEC": .cmdExec
        case "POWERSHELL": .powerShell
        case "SSIS": .ssis
        case "ANALYSISCOMMAND": .analysisCommand
        case "ANALYSISQUERY": .analysisQuery
        case "DISTRIBUTION": .distribution
        case "SNAPSHOT": .snapshot
        case "LOGREADER": .logReader
        case "MERGE": .merge
        case "QUEUEREADER": .queueReader
        case "ACTIVESCRIPTING": .activeScripting
        default: .other(name)
        }
    }

    /// Its name as sp_add_jobstep takes it.
    public var name: String {
        switch self {
        case .tsql: "TSQL"
        case .cmdExec: "CmdExec"
        case .powerShell: "PowerShell"
        case .ssis: "SSIS"
        case .analysisCommand: "ANALYSISCOMMAND"
        case .analysisQuery: "ANALYSISQUERY"
        case .distribution: "Distribution"
        case .snapshot: "Snapshot"
        case .logReader: "LogReader"
        case .merge: "Merge"
        case .queueReader: "QueueReader"
        case .activeScripting: "ActiveScripting"
        case .other(let name): name
        }
    }

    /// "Transact-SQL script (T-SQL)", "Operating system (CmdExec)"…
    public var displayName: String {
        switch self {
        case .tsql: "Transact-SQL script (T-SQL)"
        case .cmdExec: "Operating system (CmdExec)"
        case .powerShell: "PowerShell"
        case .ssis: "Integration Services package"
        case .analysisCommand: "Analysis Services command"
        case .analysisQuery: "Analysis Services query"
        case .distribution: "Replication distributor"
        case .snapshot: "Replication snapshot"
        case .logReader: "Replication transaction-log reader"
        case .merge: "Replication merge"
        case .queueReader: "Replication queue reader"
        case .activeScripting: "ActiveX script"
        case .other(let name): name
        }
    }

    /// Whether PuggleDB edits steps of this kind; the others are shown read-only, as they need Windows and proxies.
    public var isEditable: Bool { self == .tsql }
}

/// What happens after a step succeeds or fails.
public enum SQLServerAgentStepAction: Hashable, Sendable {
    /// Ends the job, reporting success (1).
    case quitWithSuccess
    /// Ends the job, reporting failure (2).
    case quitWithFailure
    /// Goes on to the next step (3).
    case goToNextStep
    /// Goes on to the step with this ID (4).
    case goToStep(Int)

    /// The action from msdb’s numbers.
    public init(action: Int, stepID: Int) {
        self = switch action {
        case 1: .quitWithSuccess
        case 3: .goToNextStep
        case 4: .goToStep(stepID)
        default: .quitWithFailure
        }
    }

    /// msdb’s number for it.
    public var code: Int {
        switch self {
        case .quitWithSuccess: 1
        case .quitWithFailure: 2
        case .goToNextStep: 3
        case .goToStep: 4
        }
    }

    /// The step it goes to, 0 for the others.
    public var stepID: Int {
        if case .goToStep(let id) = self { id } else { 0 }
    }
}

/// Where a step’s output goes, as sp_add_jobstep’s `@flags` add up.
public struct SQLServerAgentStepFlags: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Appends to the output file rather than replacing it (2).
    public static let appendToOutputFile = SQLServerAgentStepFlags(rawValue: 2)
    /// Puts a T-SQL step’s output in the step’s history (4).
    public static let outputToStepHistory = SQLServerAgentStepFlags(rawValue: 4)
    /// Writes the step’s output to msdb’s step log table (8).
    public static let logToTable = SQLServerAgentStepFlags(rawValue: 8)
    /// Appends to the step log table rather than replacing it (16).
    public static let appendToTable = SQLServerAgentStepFlags(rawValue: 16)
    /// Puts all of the output in the job’s history (32).
    public static let allOutputToHistory = SQLServerAgentStepFlags(rawValue: 32)
}

/// One step of a job.
public struct SQLServerAgentStep: Hashable, Sendable, Identifiable {
    /// The step’s number in the job, from 1.
    public var id: Int
    /// The step’s name.
    public var name: String
    /// What the step runs in.
    public var subsystem: SQLServerAgentSubsystem
    /// What the step runs: its T-SQL, or another subsystem’s command.
    public var command: String
    /// The database a T-SQL step runs in.
    public var database: String?
    /// The user a T-SQL step runs as (sysadmin only); nil for the job owner’s context.
    public var databaseUser: String?
    /// What happens after the step succeeds.
    public var onSuccess: SQLServerAgentStepAction
    /// What happens after the step fails (and its retries).
    public var onFailure: SQLServerAgentStepAction
    /// How many times a failed step is tried again.
    public var retryAttempts: Int
    /// Minutes between tries.
    public var retryIntervalMinutes: Int
    /// A file on the server the output goes to (sysadmin only).
    public var outputFile: String?
    /// Where the step’s output goes.
    public var flags: SQLServerAgentStepFlags
    /// The proxy a step of another subsystem runs as.
    public var proxy: String?
    /// msdb’s ID for the step, for its log.
    public var uid: UUID?
    /// How the step last ended; nil before it first ran.
    public var lastRunOutcome: SQLServerAgentRunOutcome?
    /// When the step last ran, in the server’s time.
    public var lastRun: Date?
    /// Seconds.
    public var lastRunDuration: Int?

    public init(id: Int, name: String, subsystem: SQLServerAgentSubsystem = .tsql, command: String = "", database: String? = "master", databaseUser: String? = nil,
                onSuccess: SQLServerAgentStepAction = .quitWithSuccess, onFailure: SQLServerAgentStepAction = .quitWithFailure, retryAttempts: Int = 0,
                retryIntervalMinutes: Int = 0, outputFile: String? = nil, flags: SQLServerAgentStepFlags = [], proxy: String? = nil, uid: UUID? = nil,
                lastRunOutcome: SQLServerAgentRunOutcome? = nil, lastRun: Date? = nil, lastRunDuration: Int? = nil) {
        self.id = id
        self.name = name
        self.subsystem = subsystem
        self.command = command
        self.database = database
        self.databaseUser = databaseUser
        self.onSuccess = onSuccess
        self.onFailure = onFailure
        self.retryAttempts = retryAttempts
        self.retryIntervalMinutes = retryIntervalMinutes
        self.outputFile = outputFile
        self.flags = flags
        self.proxy = proxy
        self.uid = uid
        self.lastRunOutcome = lastRunOutcome
        self.lastRun = lastRun
        self.lastRunDuration = lastRunDuration
    }

    /// The step as it’s defined, without what its last run did, to compare two definitions.
    var definition: SQLServerAgentStep {
        var copy = self
        copy.uid = nil
        copy.lastRunOutcome = nil
        copy.lastRun = nil
        copy.lastRunDuration = nil
        return copy
    }

    /// Whether `other` is defined as this step is (`definition`), its database’s name compared scalar by scalar: `==`
    /// takes two names that differ only in how an accent is written for one, which a binary collation keeps apart.
    func isDefined(like other: SQLServerAgentStep) -> Bool {
        definition == other.definition && ScalarName.same(database ?? "", other.database ?? "")
    }
}

// MARK: Schedules

/// A time of day, as SQL Server Agent keeps it (HHmmss).
public struct SQLServerAgentTime: Hashable, Sendable, Comparable {
    /// The hour, 0 to 23.
    public var hour: Int
    /// The minute, 0 to 59.
    public var minute: Int
    /// The second, 0 to 59.
    public var second: Int

    public init(hour: Int, minute: Int = 0, second: Int = 0) {
        self.hour = min(max(hour, 0), 23)
        self.minute = min(max(minute, 0), 59)
        self.second = min(max(second, 0), 59)
    }

    /// The time from Agent’s HHmmss number.
    public init(encoded: Int) {
        self.init(hour: encoded / 10_000, minute: encoded / 100 % 100, second: encoded % 100)
    }

    /// Agent’s HHmmss number.
    public var encoded: Int { hour * 10_000 + minute * 100 + second }

    /// 12:00:00 AM, a day’s start.
    public static let midnight = SQLServerAgentTime(hour: 0)
    /// 11:59:59 PM, the end of a daily window.
    public static let endOfDay = SQLServerAgentTime(hour: 23, minute: 59, second: 59)

    public static func < (lhs: SQLServerAgentTime, rhs: SQLServerAgentTime) -> Bool { lhs.encoded < rhs.encoded }
}

/// A date, as SQL Server Agent keeps it (yyyyMMdd).
public struct SQLServerAgentDay: Hashable, Sendable, Comparable {
    /// The year.
    public var year: Int
    /// The month, 1 to 12.
    public var month: Int
    /// The day of the month, 1 to 31.
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// The date from Agent’s yyyyMMdd number; nil for 0.
    public init?(encoded: Int) {
        guard encoded > 0 else { return nil }
        self.init(year: encoded / 10_000, month: encoded / 100 % 100, day: encoded % 100)
    }

    /// The date of `date` in `calendar`’s time zone.
    public init(_ date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// Agent’s yyyyMMdd number.
    public var encoded: Int { year * 10_000 + month * 100 + day }

    /// The end date that means no end: December 31, 9999.
    public static let noEnd = SQLServerAgentDay(year: 9999, month: 12, day: 31)

    public static func < (lhs: SQLServerAgentDay, rhs: SQLServerAgentDay) -> Bool { lhs.encoded < rhs.encoded }
}

/// A day of the week, with SQL Server Agent’s numbering (1 Sunday … 7 Saturday) and bit.
public enum SQLServerAgentWeekday: Int, Hashable, Sendable, CaseIterable, Comparable {
    case sunday = 1, monday, tuesday, wednesday, thursday, friday, saturday

    /// Its bit in a weekly schedule’s `freq_interval` (1 Sunday … 64 Saturday).
    public var bit: Int { 1 << (rawValue - 1) }

    /// “Sunday” … “Saturday”.
    public var name: String {
        ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"][rawValue - 1]
    }

    public static func < (lhs: SQLServerAgentWeekday, rhs: SQLServerAgentWeekday) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// When and how often a job runs, as SQL Server Agent schedules it.
public struct SQLServerAgentSchedule: Hashable, Sendable, Identifiable {
    /// How often, in days, weeks or months.
    public enum Frequency: Hashable, Sendable {
        /// Once, on `startDate` at this time.
        case once(at: SQLServerAgentTime)
        /// Every so many days.
        case daily(every: Int)
        /// Every so many weeks, on these days.
        case weekly(every: Int, on: Set<SQLServerAgentWeekday>)
        /// On this day of every so many months.
        case monthly(every: Int, day: Int)
        /// On, say, the last weekday of every so many months.
        case monthlyRelative(every: Int, week: RelativeWeek, day: RelativeDay)
        /// When SQL Server Agent starts.
        case whenAgentStarts
        /// Whenever the CPUs become idle (not on Managed Instance).
        case whenIdle
    }

    /// Which week of the month a relative monthly schedule means, with Agent’s numbers.
    public enum RelativeWeek: Int, Hashable, Sendable, CaseIterable {
        case first = 1, second = 2, third = 4, fourth = 8, last = 16

        /// “first” … “last”, as a schedule’s summary writes it.
        public var name: String {
            switch self {
            case .first: "first"
            case .second: "second"
            case .third: "third"
            case .fourth: "fourth"
            case .last: "last"
            }
        }
    }

    /// Which day of that week a relative monthly schedule means, with Agent’s numbers.
    public enum RelativeDay: Int, Hashable, Sendable, CaseIterable {
        case sunday = 1, monday, tuesday, wednesday, thursday, friday, saturday, day, weekday, weekendDay

        /// “Sunday” … “Saturday”, “day”, “weekday” or “weekend day”, as a schedule’s summary writes it.
        public var name: String {
            switch self {
            case .day: "day"
            case .weekday: "weekday"
            case .weekendDay: "weekend day"
            default: SQLServerAgentWeekday(rawValue: rawValue)!.name
            }
        }
    }

    /// When during a day the job runs.
    public enum DailyFrequency: Hashable, Sendable {
        /// Once, at this time.
        case once(at: SQLServerAgentTime)
        /// Every so many hours, minutes or seconds between two times.
        case every(Int, Unit, from: SQLServerAgentTime, to: SQLServerAgentTime)

        /// What a repeat within a day counts in, with SQL Server Agent’s numbers.
        public enum Unit: Int, Hashable, Sendable, CaseIterable {
            case seconds = 2, minutes = 4, hours = 8

            /// “second”, “minute” or “hour”.
            public var name: String {
                switch self {
                case .seconds: "second"
                case .minutes: "minute"
                case .hours: "hour"
                }
            }
        }
    }

    /// msdb’s ID for it; 0 for a schedule not saved yet.
    public var id: Int
    /// msdb’s unique ID for the schedule.
    public var uid: UUID?
    /// The schedule’s name.
    public var name: String
    /// Whether the schedule runs its jobs.
    public var isEnabled: Bool
    /// How often it runs, in days, weeks or months.
    public var frequency: Frequency
    /// Ignored for `.once`, `.whenAgentStarts` and `.whenIdle`.
    public var dailyFrequency: DailyFrequency
    /// The first day it runs.
    public var startDate: SQLServerAgentDay
    /// Nil for no end.
    public var endDate: SQLServerAgentDay?
    /// How many jobs use it (a shared schedule can serve several); nil when not read.
    public var jobCount: Int?

    public init(id: Int = 0, uid: UUID? = nil, name: String, isEnabled: Bool = true, frequency: Frequency, dailyFrequency: DailyFrequency = .once(at: .midnight),
                startDate: SQLServerAgentDay, endDate: SQLServerAgentDay? = nil, jobCount: Int? = nil) {
        self.id = id
        self.uid = uid
        self.name = name
        self.isEnabled = isEnabled
        self.frequency = frequency
        self.dailyFrequency = dailyFrequency
        self.startDate = startDate
        self.endDate = endDate
        self.jobCount = jobCount
    }

    /// The schedule from sp_add_schedule’s numbers, as msdb keeps them.
    public init(id: Int, uid: UUID? = nil, name: String, isEnabled: Bool, freqType: Int, freqInterval: Int, freqSubdayType: Int, freqSubdayInterval: Int,
                freqRelativeInterval: Int, freqRecurrenceFactor: Int, activeStartDate: Int, activeEndDate: Int, activeStartTime: Int, activeEndTime: Int,
                jobCount: Int? = nil) {
        let start = SQLServerAgentTime(encoded: activeStartTime)
        let frequency: Frequency = switch freqType {
        case 1: .once(at: start)
        case 4: .daily(every: max(freqInterval, 1))
        case 8: .weekly(every: max(freqRecurrenceFactor, 1), on: Set(SQLServerAgentWeekday.allCases.filter { freqInterval & $0.bit != 0 }))
        case 16: .monthly(every: max(freqRecurrenceFactor, 1), day: freqInterval)
        case 32: .monthlyRelative(every: max(freqRecurrenceFactor, 1), week: RelativeWeek(rawValue: freqRelativeInterval) ?? .first,
                                  day: RelativeDay(rawValue: freqInterval) ?? .day)
        case 64: .whenAgentStarts
        default: .whenIdle
        }
        let daily: DailyFrequency = if let unit = DailyFrequency.Unit(rawValue: freqSubdayType), freqSubdayInterval > 0 {
            .every(freqSubdayInterval, unit, from: start, to: SQLServerAgentTime(encoded: activeEndTime))
        } else {
            .once(at: start)
        }
        let end = SQLServerAgentDay(encoded: activeEndDate)
        self.init(id: id, uid: uid, name: name, isEnabled: isEnabled, frequency: frequency, dailyFrequency: daily,
                  startDate: SQLServerAgentDay(encoded: activeStartDate) ?? SQLServerAgentDay(year: 1990, month: 1, day: 1),
                  endDate: end == .noEnd ? nil : end, jobCount: jobCount)
    }

    /// sp_add_schedule’s numbers for it: freq_type, freq_interval, freq_subday_type, freq_subday_interval,
    /// freq_relative_interval, freq_recurrence_factor, active_start_date, active_end_date, active_start_time and
    /// active_end_time, by name.
    public var parameters: [(name: String, value: Int)] {
        var type = 1, interval = 0, relative = 0, recurrence = 0
        switch frequency {
        case .once: type = 1
        case .daily(let every): (type, interval) = (4, max(every, 1))
        case .weekly(let every, let days): (type, interval, recurrence) = (8, days.reduce(0) { $0 | $1.bit }, max(every, 1))
        case .monthly(let every, let day): (type, interval, recurrence) = (16, min(max(day, 1), 31), max(every, 1))
        case .monthlyRelative(let every, let week, let day): (type, interval, relative, recurrence) = (32, day.rawValue, week.rawValue, max(every, 1))
        case .whenAgentStarts: type = 64
        case .whenIdle: type = 128
        }
        var subdayType = 1, subdayInterval = 0
        var startTime = SQLServerAgentTime.midnight, endTime = SQLServerAgentTime.endOfDay
        switch (frequency, dailyFrequency) {
        case (.once(let at), _):
            startTime = at
        case (.whenAgentStarts, _), (.whenIdle, _):
            break
        case (_, .once(let at)):
            startTime = at
        case (_, .every(let count, let unit, let from, let to)):
            (subdayType, subdayInterval, startTime, endTime) = (unit.rawValue, max(count, 1), from, to)
        }
        return [("freq_type", type), ("freq_interval", interval), ("freq_subday_type", subdayType), ("freq_subday_interval", subdayInterval),
                ("freq_relative_interval", relative), ("freq_recurrence_factor", recurrence), ("active_start_date", startDate.encoded),
                ("active_end_date", (endDate ?? .noEnd).encoded), ("active_start_time", startTime.encoded), ("active_end_time", endTime.encoded)]
    }

    /// Why SQL Server Agent wouldn’t take the schedule, as a sentence; nil when it would.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the schedule a name." }
        if case .weekly(_, let days) = frequency, days.isEmpty { return "Choose at least one day of the week." }
        if case .every(let count, let unit, let from, let to) = dailyFrequency {
            switch frequency {
            case .once, .whenAgentStarts, .whenIdle: break
            default:
                if count < 1 { return "Repeat at least every 1 \(unit.name)." }
                if unit == .seconds, count < 10 { return "SQL Server Agent repeats a schedule every 10 seconds at most." }
                if unit == .hours, count > 23 { return "Repeat at most every 23 hours, or schedule it daily." }
                if to < from { return "The daily window must end after it starts." }
            }
        }
        if let endDate, endDate < startDate { return "The schedule must end after it starts." }
        return nil
    }

    /// The schedule in words: "Every day at 2:00 AM", "Every 2 weeks on Monday and Thursday at 9:30 PM", "The last
    /// weekday of every month, every 15 minutes between 9:00 AM and 5:00 PM", with ", from Nov 29, 2026" and
    /// ", until Dec 31, 2026"; times and dates written as `locale` writes them.
    public func summary(locale: Locale = .current) -> String {
        let time = { (value: SQLServerAgentTime) in Self.words(value, locale: locale) }
        let daily: String = switch dailyFrequency {
        case .once(let at): " at " + time(at)
        case .every(let count, let unit, let from, let to):
            ", every " + (count == 1 ? unit.name : "\(count) \(unit.name)s") + " between " + time(from) + " and " + time(to)
        }
        var text: String
        switch frequency {
        case .once(let at):
            return "Once on " + Self.words(startDate, locale: locale) + " at " + time(at)
        case .whenAgentStarts:
            return "When SQL Server Agent starts"
        case .whenIdle:
            return "Whenever the CPUs become idle"
        case .daily(let every):
            text = (every == 1 ? "Every day" : "Every \(every) days") + daily
        case .weekly(let every, let days):
            let names = AdminDataText.list(days.sorted().map(\.name))
            text = (every == 1 ? "Every week" : "Every \(every) weeks") + " on " + names + daily
        case .monthly(let every, let day):
            text = "Day \(day) of every " + (every == 1 ? "month" : "\(every) months") + daily
        case .monthlyRelative(let every, let week, let day):
            text = "The \(week.name) \(day.name) of every " + (every == 1 ? "month" : "\(every) months") + daily
        }
        text += ", from " + Self.words(startDate, locale: locale)
        if let endDate { text += ", until " + Self.words(endDate, locale: locale) }
        return text
    }

    static func words(_ time: SQLServerAgentTime, locale: Locale) -> String {
        let zone = TimeZone(identifier: "UTC")!
        return AdminDataTime.timeWords(Date(timeIntervalSince1970: Double(time.hour * 3600 + time.minute * 60 + time.second)), zone: zone, locale: locale)
    }

    static func words(_ day: SQLServerAgentDay, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let seconds = Double(AdminDataTime.daysFromCivil(day.year, day.month, day.day)) * 86_400
        return formatter.string(from: Date(timeIntervalSince1970: seconds))
    }
}

// MARK: Next runs

extension SQLServerAgentSchedule {
    /// The first time after `date` the schedule runs its jobs, worked out as SQL Server Agent does in the server’s
    /// local time (`offsetSeconds` east of UTC): weeks counted from the start date’s week (from Sunday), months from
    /// its month, and a month without the day a monthly schedule names skipped. Nil when the schedule is disabled, has
    /// ended, runs when Agent starts or the CPUs are idle, or doesn’t run in the next ten years. Agent writes its own
    /// next run some moments after a schedule is saved; this fills the gap.
    public func nextRun(after date: Date, offsetSeconds: Int) -> Date? {
        guard isEnabled else { return nil }
        let local = Int(date.timeIntervalSince1970.rounded(.down)) + offsetSeconds
        let today = Self.floorDivide(local, 86_400)
        let now = local - today * 86_400
        let start = AdminDataTime.daysFromCivil(startDate.year, startDate.month, startDate.day)
        let end = endDate.map { AdminDataTime.daysFromCivil($0.year, $0.month, $0.day) } ?? Int.max
        func moment(_ day: Int, _ second: Int) -> Date { Date(timeIntervalSince1970: Double(day * 86_400 + second - offsetSeconds)) }
        let times: [Int]
        switch (frequency, dailyFrequency) {
        case (.whenAgentStarts, _), (.whenIdle, _):
            return nil
        case (.once(let at), _):
            let second = Self.seconds(at)
            return start > today || (start == today && second > now) ? moment(start, second) : nil
        case (_, .once(let at)):
            times = [Self.seconds(at)]
        case (_, .every(let count, let unit, let from, let to)):
            let step = max(count, 1) * (unit == .hours ? 3600 : unit == .minutes ? 60 : 1)
            times = Array(stride(from: Self.seconds(from), through: Self.seconds(to), by: step))
        }
        var day = max(today, start)
        let last = min(end, today + 3_660)
        while day <= last {
            if runs(on: day, start: start), let second = times.first(where: { day > today || $0 > now }) { return moment(day, second) }
            day += 1
        }
        return nil
    }

    /// Whether the schedule runs on a day (counted from 1970-01-01), its start day being `start`.
    private func runs(on day: Int, start: Int) -> Bool {
        switch frequency {
        case .daily(let every):
            return (day - start) % max(every, 1) == 0
        case .weekly(let every, let days):
            guard let weekday = SQLServerAgentWeekday(rawValue: Self.weekday(day)), days.contains(weekday) else { return false }
            let weeks = (day - (Self.weekday(day) - 1) - (start - (Self.weekday(start) - 1))) / 7
            return weeks % max(every, 1) == 0
        case .monthly(let every, let monthDay):
            let date = AdminDataTime.civil(fromDays: day)
            return date.day == monthDay && Self.months(from: start, to: day) % max(every, 1) == 0
        case .monthlyRelative(let every, let week, let relativeDay):
            guard Self.months(from: start, to: day) % max(every, 1) == 0 else { return false }
            let date = AdminDataTime.civil(fromDays: day)
            let first = AdminDataTime.daysFromCivil(date.year, date.month, 1)
            let next = date.month == 12 ? AdminDataTime.daysFromCivil(date.year + 1, 1, 1) : AdminDataTime.daysFromCivil(date.year, date.month + 1, 1)
            let matching = (first..<next).filter { candidate in
                let weekday = Self.weekday(candidate)
                switch relativeDay {
                case .day: return true
                case .weekday: return (2...6).contains(weekday)
                case .weekendDay: return weekday == 1 || weekday == 7
                default: return weekday == relativeDay.rawValue
                }
            }
            let index: Int? = switch week {
            case .first: 0
            case .second: 1
            case .third: 2
            case .fourth: 3
            case .last: matching.count - 1
            }
            return index.map { $0 >= 0 && $0 < matching.count && matching[$0] == day } ?? false
        case .once, .whenAgentStarts, .whenIdle:
            return false
        }
    }

    /// Seconds from midnight.
    private static func seconds(_ time: SQLServerAgentTime) -> Int { time.hour * 3600 + time.minute * 60 + time.second }

    /// Agent’s weekday number of a day counted from 1970-01-01 (a Thursday): 1 Sunday … 7 Saturday.
    private static func weekday(_ day: Int) -> Int { ((day + 4) % 7 + 7) % 7 + 1 }

    /// Whole months from one day’s month to another’s.
    private static func months(from start: Int, to day: Int) -> Int {
        let a = AdminDataTime.civil(fromDays: start)
        let b = AdminDataTime.civil(fromDays: day)
        return (b.year - a.year) * 12 + b.month - a.month
    }

    private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        value >= 0 ? value / divisor : -((-value + divisor - 1) / divisor)
    }
}

// MARK: Notifications

/// When a job notifies someone, with msdb’s numbers.
public enum SQLServerAgentNotifyLevel: Int, Hashable, Sendable, CaseIterable {
    case never = 0
    case onSuccess = 1
    case onFailure = 2
    case always = 3
}

/// Who a job tells when it ends, and whether it deletes itself.
public struct SQLServerAgentNotifications: Hashable, Sendable {
    /// The operator e-mailed.
    public var emailOperator: String?
    /// When the operator is e-mailed.
    public var emailLevel: SQLServerAgentNotifyLevel
    /// The operator paged.
    public var pageOperator: String?
    /// When the operator is paged.
    public var pageLevel: SQLServerAgentNotifyLevel
    /// The operator sent a net send message.
    public var netSendOperator: String?
    /// When the net send message is sent.
    public var netSendLevel: SQLServerAgentNotifyLevel
    /// Writes to the Windows application event log.
    public var eventLogLevel: SQLServerAgentNotifyLevel
    /// Deletes the job when it ends this way.
    public var deleteLevel: SQLServerAgentNotifyLevel

    public init(emailOperator: String? = nil, emailLevel: SQLServerAgentNotifyLevel = .never, pageOperator: String? = nil, pageLevel: SQLServerAgentNotifyLevel = .never,
                netSendOperator: String? = nil, netSendLevel: SQLServerAgentNotifyLevel = .never, eventLogLevel: SQLServerAgentNotifyLevel = .onFailure,
                deleteLevel: SQLServerAgentNotifyLevel = .never) {
        self.emailOperator = emailOperator
        self.emailLevel = emailLevel
        self.pageOperator = pageOperator
        self.pageLevel = pageLevel
        self.netSendOperator = netSendOperator
        self.netSendLevel = netSendLevel
        self.eventLogLevel = eventLogLevel
        self.deleteLevel = deleteLevel
    }
}

/// A job with everything about it: its steps, schedules and notifications.
public struct SQLServerAgentJobDetails: Hashable, Sendable {
    /// The job as the activity list shows it.
    public var job: SQLServerAgentJob
    /// The step the job starts at.
    public var startStepID: Int
    /// Its steps, in order.
    public var steps: [SQLServerAgentStep]
    /// Its schedules.
    public var schedules: [SQLServerAgentSchedule]
    /// Who it tells when it ends.
    public var notifications: SQLServerAgentNotifications
    /// The alerts that run the job.
    public var alerts: [String]

    public init(job: SQLServerAgentJob, startStepID: Int = 1, steps: [SQLServerAgentStep] = [], schedules: [SQLServerAgentSchedule] = [],
                notifications: SQLServerAgentNotifications = SQLServerAgentNotifications(), alerts: [String] = []) {
        self.job = job
        self.startStepID = startStepID
        self.steps = steps
        self.schedules = schedules
        self.notifications = notifications
        self.alerts = alerts
    }
}

/// A job as the job sheet edits it, new or changed.
public struct SQLServerAgentJobDraft: Hashable, Sendable {
    /// The job’s name.
    public var name: String
    /// What the job is for.
    public var description: String
    /// Whether the job may run.
    public var isEnabled: Bool
    /// "[Uncategorized (Local)]" unless chosen.
    public var category: String
    /// The owner’s login; nil for the login making it.
    public var owner: String?
    /// The step the job starts at.
    public var startStepID: Int
    /// Its steps, numbered from 1 in order. Steps of other subsystems are kept as they are.
    public var steps: [SQLServerAgentStep]
    /// Its schedules: new ones (ID 0) are made, others are picked.
    public var schedules: [SQLServerAgentSchedule]
    /// Who it tells when it ends.
    public var notifications: SQLServerAgentNotifications

    public init(name: String, description: String = "", isEnabled: Bool = true, category: String = "[Uncategorized (Local)]", owner: String? = nil,
                startStepID: Int = 1, steps: [SQLServerAgentStep] = [], schedules: [SQLServerAgentSchedule] = [],
                notifications: SQLServerAgentNotifications = SQLServerAgentNotifications()) {
        self.name = name
        self.description = description
        self.isEnabled = isEnabled
        self.category = category
        self.owner = owner
        self.startStepID = startStepID
        self.steps = steps
        self.schedules = schedules
        self.notifications = notifications
    }

    /// The draft of a job as it is, to edit.
    public init(_ details: SQLServerAgentJobDetails) {
        self.init(name: details.job.name, description: details.job.description, isEnabled: details.job.isEnabled, category: details.job.category,
                  owner: details.job.owner.isEmpty ? nil : details.job.owner, startStepID: details.startStepID, steps: details.steps,
                  schedules: details.schedules, notifications: details.notifications)
    }

    /// Why SQL Server Agent wouldn’t take the job, as sentences; empty when it would.
    public var problems: [String] {
        var problems: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Give the job a name.") }
        if name.count > 128 { problems.append("A job’s name can be 128 characters at most.") }
        if steps.enumerated().contains(where: { $0.element.id != $0.offset + 1 }) { problems.append("Steps must be numbered from 1 in order.") }
        for step in steps {
            if step.name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Step \(step.id) needs a name.") }
            if step.subsystem == .tsql, step.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("Step \(step.id) has no T-SQL to run.") }
            for action in [step.onSuccess, step.onFailure] {
                if case .goToStep(let target) = action, !steps.contains(where: { $0.id == target }) || target == step.id {
                    problems.append("Step \(step.id) goes to step \(target), which isn’t another step of the job.")
                }
            }
        }
        if !steps.isEmpty, !steps.contains(where: { $0.id == startStepID }) { problems.append("The job starts at step \(startStepID), which it doesn’t have.") }
        let names = steps.map { $0.name.lowercased() }
        if Set(names).count < names.count { problems.append("Two steps have the same name.") }
        problems += schedules.compactMap(\.problem)
        return problems
    }
}

// MARK: History

/// One run of a job, with its steps’ runs, from sysjobhistory. Times are the server’s local times.
public struct SQLServerAgentJobRun: Hashable, Sendable, Identifiable {
    /// The run’s outcome row’s instance_id (the newest step’s for a run going on).
    public var id: Int
    /// The job that ran.
    public var jobID: UUID
    /// The job’s name.
    public var jobName: String
    /// How the run ended.
    public var outcome: SQLServerAgentRunOutcome
    /// When the run started, in the server’s time.
    public var started: Date?
    /// Seconds.
    public var duration: Int
    /// What the run reported.
    public var message: String
    /// The steps that ran, in order.
    public var steps: [SQLServerAgentStepRun]

    public init(id: Int, jobID: UUID, jobName: String, outcome: SQLServerAgentRunOutcome, started: Date? = nil, duration: Int = 0, message: String = "",
                steps: [SQLServerAgentStepRun] = []) {
        self.id = id
        self.jobID = jobID
        self.jobName = jobName
        self.outcome = outcome
        self.started = started
        self.duration = duration
        self.message = message
        self.steps = steps
    }
}

/// One step’s run within a job run.
public struct SQLServerAgentStepRun: Hashable, Sendable, Identifiable {
    /// The step row’s instance_id in sysjobhistory.
    public var id: Int
    /// The step’s number.
    public var stepID: Int
    /// The step’s name.
    public var stepName: String
    /// How the step ended.
    public var outcome: SQLServerAgentRunOutcome
    /// When the step started, in the server’s time.
    public var started: Date?
    /// Seconds.
    public var duration: Int
    /// What the step reported: its output when it’s kept in history, or its error.
    public var message: String
    /// The number of the error the step raised, when it raised one.
    public var sqlMessageID: Int?
    /// That error’s severity.
    public var sqlSeverity: Int?
    /// How many times the step was tried again.
    public var retriesAttempted: Int

    public init(id: Int, stepID: Int, stepName: String, outcome: SQLServerAgentRunOutcome, started: Date? = nil, duration: Int = 0, message: String = "",
                sqlMessageID: Int? = nil, sqlSeverity: Int? = nil, retriesAttempted: Int = 0) {
        self.id = id
        self.stepID = stepID
        self.stepName = stepName
        self.outcome = outcome
        self.started = started
        self.duration = duration
        self.message = message
        self.sqlMessageID = sqlMessageID
        self.sqlSeverity = sqlSeverity
        self.retriesAttempted = retriesAttempted
    }
}

// MARK: Alerts, operators, proxies, the log

/// An alert: an event, a performance condition or a WMI event the server watches for, and what it does then.
public struct SQLServerAgentAlert: Hashable, Sendable, Identifiable {
    /// What the alert watches for.
    public enum Condition: Hashable, Sendable {
        /// An error by number, or any of a severity, optionally in one database or with text in its message.
        case event(messageID: Int, severity: Int, database: String?, keyword: String?)
        /// A performance counter crossing a value: "SQLServer:Databases|Percent Log Used|shop|>|90".
        case performance(String)
        /// A WMI event.
        case wmi(namespace: String, query: String)
    }

    /// msdb’s ID for the alert.
    public var id: Int
    /// The alert’s name.
    public var name: String
    /// Whether the alert fires.
    public var isEnabled: Bool
    /// What the alert watches for.
    public var condition: Condition
    /// Seconds between two responses.
    public var delayBetweenResponses: Int
    /// Includes the error’s text in e-mail (1), pager (2) and net send (4) notifications, added up.
    public var includeEventDescription: Int
    /// Text added to the alert’s notifications.
    public var notificationMessage: String?
    /// How many times the alert has fired.
    public var occurrenceCount: Int
    /// When the alert last fired, in the server’s time.
    public var lastOccurrence: Date?
    /// When the alert last responded, in the server’s time.
    public var lastResponse: Date?
    /// Operators it notifies.
    public var notificationCount: Int
    /// The job it runs.
    public var jobID: UUID?
    /// The name of the job it runs.
    public var jobName: String?
    /// The alert’s category.
    public var category: String?

    public init(id: Int, name: String, isEnabled: Bool = true, condition: Condition, delayBetweenResponses: Int = 0, includeEventDescription: Int = 0,
                notificationMessage: String? = nil, occurrenceCount: Int = 0, lastOccurrence: Date? = nil, lastResponse: Date? = nil, notificationCount: Int = 0,
                jobID: UUID? = nil, jobName: String? = nil, category: String? = nil) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.condition = condition
        self.delayBetweenResponses = delayBetweenResponses
        self.includeEventDescription = includeEventDescription
        self.notificationMessage = notificationMessage
        self.occurrenceCount = occurrenceCount
        self.lastOccurrence = lastOccurrence
        self.lastResponse = lastResponse
        self.notificationCount = notificationCount
        self.jobID = jobID
        self.jobName = jobName
        self.category = category
    }
}

/// Someone SQL Server Agent notifies, by e-mail, pager or net send.
public struct SQLServerAgentOperator: Hashable, Sendable, Identifiable {
    /// msdb’s ID for the operator; 0 for one not saved yet.
    public var id: Int
    /// The operator’s name.
    public var name: String
    /// Whether the operator is notified.
    public var isEnabled: Bool
    /// The operator’s e-mail address.
    public var emailAddress: String?
    /// The address the operator’s pager is e-mailed at.
    public var pagerAddress: String?
    /// The address net send messages go to.
    public var netSendAddress: String?
    /// Days the pager is on duty.
    public var pagerDays: Set<SQLServerAgentWeekday>
    /// When the pager’s duty starts on weekdays.
    public var weekdayPagerStart: SQLServerAgentTime
    /// When it ends on weekdays.
    public var weekdayPagerEnd: SQLServerAgentTime
    /// When the pager’s duty starts on Saturdays.
    public var saturdayPagerStart: SQLServerAgentTime
    /// When it ends on Saturdays.
    public var saturdayPagerEnd: SQLServerAgentTime
    /// When the pager’s duty starts on Sundays.
    public var sundayPagerStart: SQLServerAgentTime
    /// When it ends on Sundays.
    public var sundayPagerEnd: SQLServerAgentTime
    /// When the operator was last e-mailed, in the server’s time.
    public var lastEmail: Date?
    /// When the operator was last paged.
    public var lastPage: Date?
    /// When the operator was last sent a net send message.
    public var lastNetSend: Date?

    public init(id: Int = 0, name: String, isEnabled: Bool = true, emailAddress: String? = nil, pagerAddress: String? = nil, netSendAddress: String? = nil,
                pagerDays: Set<SQLServerAgentWeekday> = [], weekdayPagerStart: SQLServerAgentTime = SQLServerAgentTime(hour: 9),
                weekdayPagerEnd: SQLServerAgentTime = SQLServerAgentTime(hour: 18), saturdayPagerStart: SQLServerAgentTime = SQLServerAgentTime(hour: 9),
                saturdayPagerEnd: SQLServerAgentTime = SQLServerAgentTime(hour: 18), sundayPagerStart: SQLServerAgentTime = SQLServerAgentTime(hour: 9),
                sundayPagerEnd: SQLServerAgentTime = SQLServerAgentTime(hour: 18), lastEmail: Date? = nil, lastPage: Date? = nil, lastNetSend: Date? = nil) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.emailAddress = emailAddress
        self.pagerAddress = pagerAddress
        self.netSendAddress = netSendAddress
        self.pagerDays = pagerDays
        self.weekdayPagerStart = weekdayPagerStart
        self.weekdayPagerEnd = weekdayPagerEnd
        self.saturdayPagerStart = saturdayPagerStart
        self.saturdayPagerEnd = saturdayPagerEnd
        self.sundayPagerStart = sundayPagerStart
        self.sundayPagerEnd = sundayPagerEnd
        self.lastEmail = lastEmail
        self.lastPage = lastPage
        self.lastNetSend = lastNetSend
    }
}

/// A proxy: a credential steps of other subsystems run as.
public struct SQLServerAgentProxy: Hashable, Sendable, Identifiable {
    /// msdb’s ID for the proxy.
    public var id: Int
    /// The proxy’s name.
    public var name: String
    /// Whether steps may run as the proxy.
    public var isEnabled: Bool
    /// What the proxy is for.
    public var description: String?
    /// The credential it runs as.
    public var credential: String?
    /// The account the credential signs in as.
    public var credentialIdentity: String?
    /// The subsystems it may be used for.
    public var subsystems: [String]
    /// The logins and roles allowed to use it.
    public var principals: [String]

    public init(id: Int, name: String, isEnabled: Bool = true, description: String? = nil, credential: String? = nil, credentialIdentity: String? = nil,
                subsystems: [String] = [], principals: [String] = []) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.description = description
        self.credential = credential
        self.credentialIdentity = credentialIdentity
        self.subsystems = subsystems
        self.principals = principals
    }
}

/// A line of SQL Server Agent’s error log.
public struct SQLServerAgentLogEntry: Hashable, Sendable, Identifiable {
    /// How serious it is, as Agent writes it.
    public enum Level: Int, Hashable, Sendable, CaseIterable {
        case error = 1
        case warning = 2
        case information = 3
    }

    /// Its place in the log, from 0 for the newest.
    public var id: Int
    /// When it was written, in the server’s time.
    public var date: Date?
    /// How serious it is.
    public var level: Level
    /// Agent’s message number, from the “[508]” its text starts with.
    public var code: Int?
    /// The text without the message number.
    public var text: String

    public init(id: Int, date: Date?, level: Level, code: Int? = nil, text: String) {
        self.id = id
        self.date = date
        self.level = level
        self.code = code
        self.text = text
    }
}

/// One of SQL Server Agent’s error log files: 0 is the current one, higher numbers are older.
public struct SQLServerAgentLogArchive: Hashable, Sendable, Identifiable {
    /// The file’s number: 0 is the current one.
    public var id: Int
    /// When it was last written to.
    public var date: Date?
    /// The file’s size in bytes.
    public var sizeBytes: Int64?

    public init(id: Int, date: Date? = nil, sizeBytes: Int64? = nil) {
        self.id = id
        self.date = date
        self.sizeBytes = sizeBytes
    }
}
