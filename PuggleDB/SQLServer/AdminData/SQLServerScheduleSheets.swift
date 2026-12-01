import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL Server Agent schedule's sheet: once, daily, weekly, monthly (by day or by weekday), when Agent starts or when the
/// CPUs are idle; once a day or every so many hours, minutes or seconds in a window; from a date, until one. Its summary
/// says it in words, and the times are the server's.
@MainActor
@Observable
final class SQLServerScheduleSheetModel {
    enum Kind: String, CaseIterable, Identifiable {
        case once = "Once"
        case daily = "Daily"
        case weekly = "Weekly"
        case monthly = "Monthly"
        case monthlyRelative = "Monthly by Weekday"
        case agentStarts = "When Agent Starts"
        case idle = "When Idle"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerScheduleSheetModel?

    let original: SQLServerAgentSchedule
    let isNew: Bool
    var name: String
    var isEnabled: Bool
    var kind: Kind
    var every = 1
    var weekdays: Set<SQLServerAgentWeekday> = [.monday]
    var dayOfMonth = 1
    var relativeWeek: SQLServerAgentSchedule.RelativeWeek = .first
    var relativeDay: SQLServerAgentSchedule.RelativeDay = .monday
    var repeats = false
    /// Times of day and dates as the server writes them, kept as UTC dates so no zone moves them.
    var atTime: Date
    var repeatEvery = 15
    var repeatUnit: SQLServerAgentSchedule.DailyFrequency.Unit = .minutes
    var fromTime: Date
    var toTime: Date
    var startDate: Date
    var hasEnd = false
    var endDate: Date
    @ObservationIgnored private let save: (SQLServerAgentSchedule) -> Void
    @ObservationIgnored var close: () -> Void = {}

    /// UTC, in which Agent's times and dates are held as they're written.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func date(_ time: SQLServerAgentTime) -> Date { Date(timeIntervalSince1970: Double(time.hour * 3600 + time.minute * 60 + time.second)) }

    static func time(_ date: Date) -> SQLServerAgentTime {
        let parts = utc.dateComponents([.hour, .minute, .second], from: date)
        return SQLServerAgentTime(hour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0)
    }

    static func date(_ day: SQLServerAgentDay) -> Date {
        utc.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) ?? Date()
    }

    static func day(_ date: Date) -> SQLServerAgentDay { SQLServerAgentDay(date, calendar: utc) }

    init(_ schedule: SQLServerAgentSchedule, isNew: Bool, save: @escaping (SQLServerAgentSchedule) -> Void) {
        original = schedule
        self.isNew = isNew
        self.save = save
        name = schedule.name
        isEnabled = schedule.isEnabled
        startDate = Self.date(schedule.startDate)
        hasEnd = schedule.endDate != nil
        endDate = Self.date(schedule.endDate ?? schedule.startDate)
        atTime = Self.date(SQLServerAgentTime(hour: 2))
        fromTime = Self.date(.midnight)
        toTime = Self.date(.endOfDay)
        switch schedule.frequency {
        case .once(let at):
            kind = .once
            atTime = Self.date(at)
        case .daily(let every):
            kind = .daily
            self.every = every
        case .weekly(let every, let days):
            kind = .weekly
            self.every = every
            weekdays = days
        case .monthly(let every, let day):
            kind = .monthly
            self.every = every
            dayOfMonth = day
        case .monthlyRelative(let every, let week, let day):
            kind = .monthlyRelative
            self.every = every
            relativeWeek = week
            relativeDay = day
        case .whenAgentStarts:
            kind = .agentStarts
        case .whenIdle:
            kind = .idle
        }
        switch schedule.dailyFrequency {
        case .once(let at):
            if case .once = schedule.frequency {} else { atTime = Self.date(at) }
        case .every(let count, let unit, let from, let to):
            repeats = true
            repeatEvery = count
            repeatUnit = unit
            fromTime = Self.date(from)
            toTime = Self.date(to)
        }
    }

    @discardableResult
    static func present(_ schedule: SQLServerAgentSchedule, isNew: Bool, over window: NSWindow?,
                        save: @escaping (SQLServerAgentSchedule) -> Void) -> SQLServerScheduleSheetModel {
        let model = SQLServerScheduleSheetModel(schedule, isNew: isNew, save: save)
        shown = model
        RelationalSheet.present(isNew ? "New Schedule" : "Schedule", over: window) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerScheduleSheetModel.shown === model { SQLServerScheduleSheetModel.shown = nil }
            }
            return SQLServerScheduleSheet(model: model)
        }
        return model
    }

    /// The schedule as set.
    var schedule: SQLServerAgentSchedule {
        let frequency: SQLServerAgentSchedule.Frequency = switch kind {
        case .once: .once(at: Self.time(atTime))
        case .daily: .daily(every: max(every, 1))
        case .weekly: .weekly(every: max(every, 1), on: weekdays)
        case .monthly: .monthly(every: max(every, 1), day: dayOfMonth)
        case .monthlyRelative: .monthlyRelative(every: max(every, 1), week: relativeWeek, day: relativeDay)
        case .agentStarts: .whenAgentStarts
        case .idle: .whenIdle
        }
        let daily: SQLServerAgentSchedule.DailyFrequency = repeats && hasDailyFrequency
            ? .every(repeatEvery, repeatUnit, from: Self.time(fromTime), to: Self.time(toTime)) : .once(at: Self.time(atTime))
        var schedule = original
        schedule.name = name
        schedule.isEnabled = isEnabled
        schedule.frequency = frequency
        schedule.dailyFrequency = daily
        schedule.startDate = Self.day(startDate)
        schedule.endDate = hasEnd && kind != .once ? Self.day(endDate) : nil
        return schedule
    }

    /// Whether the frequency runs on days, at times of them.
    var hasDailyFrequency: Bool { ![.once, .agentStarts, .idle].contains(kind) }

    var problem: String? { schedule.problem }

    func finish() {
        guard problem == nil else { return }
        let saved = schedule
        close()
        save(saved)
    }
}

struct SQLServerScheduleSheet: View {
    @Bindable var model: SQLServerScheduleSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.isNew ? "New Schedule" : "“\(model.original.name)”").font(.db(15, .bold))
            if (model.original.jobCount ?? 0) > 1 {
                Label("\(model.original.jobCount ?? 0) jobs use this schedule: changing it changes when each of them runs.", systemImage: "info.circle")
                    .font(.db(11.5)).foregroundStyle(Theme.warning)
            }
            FieldRow("Name", width: 80) { TextField("Nightly", text: $model.name).textFieldStyle(.roundedBorder) }
            FieldRow("", width: 80) { Toggle("Enabled", isOn: $model.isEnabled).toggleStyle(.checkbox) }
            FieldRow("Runs", width: 80) {
                Picker("Runs", selection: $model.kind) {
                    ForEach(SQLServerScheduleSheetModel.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                }
                .labelsHidden()
                .fixedSize()
            }
            frequencyFields
            if model.hasDailyFrequency {
                FieldRow("Each day", width: 80) {
                    Picker("Each day", selection: $model.repeats) {
                        Text("Once").tag(false)
                        Text("Every").tag(true)
                    }
                    .labelsHidden()
                    .fixedSize()
                    if model.repeats {
                        TextField("15", value: $model.repeatEvery, format: .number).textFieldStyle(.roundedBorder).frame(width: 50)
                            .accessibilityLabel("Every")
                        Picker("Unit", selection: $model.repeatUnit) {
                            Text("seconds").tag(SQLServerAgentSchedule.DailyFrequency.Unit.seconds)
                            Text("minutes").tag(SQLServerAgentSchedule.DailyFrequency.Unit.minutes)
                            Text("hours").tag(SQLServerAgentSchedule.DailyFrequency.Unit.hours)
                        }
                        .labelsHidden()
                        .fixedSize()
                    } else {
                        timePicker("At", $model.atTime)
                    }
                }
                if model.repeats {
                    FieldRow("Between", width: 80) {
                        timePicker("From", $model.fromTime)
                        Text("and")
                        timePicker("To", $model.toTime)
                    }
                }
            }
            if model.kind == .once {
                FieldRow("On", width: 80) {
                    datePicker("On", $model.startDate)
                    timePicker("At", $model.atTime)
                }
            } else if model.hasDailyFrequency {
                FieldRow("From", width: 80) {
                    datePicker("From", $model.startDate)
                    Toggle("Until", isOn: $model.hasEnd).toggleStyle(.checkbox)
                    datePicker("Until", $model.endDate).disabled(!model.hasEnd)
                }
            }
            Text(model.problem ?? model.schedule.summary() + ".")
                .font(.db(12)).foregroundStyle(model.problem == nil ? Theme.textSecondary : Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
            Text("Times are the server’s, as SQL Server Agent keeps them.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            HStack {
                Spacer()
                Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction)
                Button(model.isNew ? "Add" : "Done") { model.finish() }.keyboardShortcut(.defaultAction).disabled(model.problem != nil)
            }
        }
        .font(.db(12))
        .padding(18)
        .frame(width: 520)
    }

    @ViewBuilder
    private var frequencyFields: some View {
        switch model.kind {
        case .daily:
            FieldRow("Every", width: 80) { amount; Text(model.every == 1 ? "day" : "days") }
        case .weekly:
            FieldRow("Every", width: 80) { amount; Text(model.every == 1 ? "week, on" : "weeks, on") }
            FieldRow("", width: 80) {
                HStack(spacing: 4) {
                    ForEach(SQLServerAgentWeekday.allCases, id: \.self) { day in
                        Toggle(String(day.name.prefix(3)), isOn: Binding(get: { model.weekdays.contains(day) },
                                                                          set: { on in if on { model.weekdays.insert(day) } else { model.weekdays.remove(day) } }))
                            .toggleStyle(.button)
                            .accessibilityLabel(day.name)
                    }
                }
            }
        case .monthly:
            FieldRow("Day", width: 80) {
                TextField("1", value: $model.dayOfMonth, format: .number).textFieldStyle(.roundedBorder).frame(width: 50).accessibilityLabel("Day of the month")
                Text("of every")
                amount
                Text(model.every == 1 ? "month" : "months")
            }
        case .monthlyRelative:
            FieldRow("The", width: 80) {
                Picker("Week", selection: $model.relativeWeek) {
                    ForEach(SQLServerAgentSchedule.RelativeWeek.allCases, id: \.self) { week in Text(week.name).tag(week) }
                }
                .labelsHidden()
                .fixedSize()
                Picker("Day", selection: $model.relativeDay) {
                    ForEach(SQLServerAgentSchedule.RelativeDay.allCases, id: \.self) { day in Text(day.name).tag(day) }
                }
                .labelsHidden()
                .fixedSize()
                Text("of every")
                amount
                Text(model.every == 1 ? "month" : "months")
            }
        case .once, .agentStarts, .idle:
            EmptyView()
        }
    }

    private var amount: some View {
        TextField("1", value: $model.every, format: .number).textFieldStyle(.roundedBorder).frame(width: 50).accessibilityLabel("How many")
    }

    private func timePicker(_ label: String, _ selection: Binding<Date>) -> some View {
        DatePicker(label, selection: selection, displayedComponents: .hourAndMinute)
            .labelsHidden()
            .environment(\.timeZone, TimeZone(identifier: "UTC")!)
    }

    private func datePicker(_ label: String, _ selection: Binding<Date>) -> some View {
        DatePicker(label, selection: selection, displayedComponents: .date)
            .labelsHidden()
            .environment(\.timeZone, TimeZone(identifier: "UTC")!)
    }
}

// MARK: Schedule on the server

/// Schedule on the Server…: a PuggleDB backup or maintenance task made a SQL Server Agent job of plain T-SQL steps, so it
/// runs on the server around the clock rather than only while PuggleDB is open. The job's schedules come from the
/// task's (times of day kept as the server's), its T-SQL shows before it's made, and it then shows in the SQL Server
/// Agent tab like any other. The task's own schedule can be turned off, so it doesn't run twice.
@MainActor
@Observable
final class SQLServerScheduleOnServerModel {
    /// The task made a job.
    enum TaskKind {
        case backup(SQLServerBackupTask)
        case maintenance(SQLServerMaintenanceTask)

        var connectionID: ConnectionProfile.ID {
            switch self {
            case .backup(let task): task.connectionID
            case .maintenance(let task): task.connectionID
            }
        }

        /// The task kind of a library task; nil for any other.
        init?(_ job: TaskDefinition.Job) {
            switch job {
            case .sqlServerBackup(let task): self = .backup(task)
            case .sqlServerMaintenance(let task): self = .maintenance(task)
            default: return nil
            }
        }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerScheduleOnServerModel?

    let task: TaskKind
    let taskName: String
    /// The library's task, when it came from there (its own schedule can then be turned off).
    let definition: TaskDefinition?
    @ObservationIgnored weak var app: AppModel?
    var jobName: String
    var schedules: [SQLServerAgentSchedule] = []
    var selectedSchedule: Int?
    var turnsOffTaskSchedule: Bool
    private(set) var server: SQLServerServerInfo?
    private(set) var folders: SQLServerServerFolders?
    private(set) var isConnecting = false
    private(set) var connectProblem: String?
    private(set) var isCreating = false
    private(set) var failure: String?
    private(set) var isDone = false
    @ObservationIgnored private var session: (any SQLServerSession)?
    @ObservationIgnored private var lender: SessionLender?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}

    init(task: TaskKind, taskName: String, definition: TaskDefinition?, schedule: TaskSchedule?, app: AppModel?, onDone: (() -> Void)?) {
        self.task = task
        self.taskName = taskName
        self.definition = definition
        self.app = app
        self.onDone = onDone
        jobName = String("PuggleDB: \(taskName)".prefix(128))
        turnsOffTaskSchedule = definition?.schedule?.isEnabled == true
        let name = jobName
        if let schedule = schedule ?? definition?.schedule {
            schedules = SQLServerAgentTaskJobs.schedules(for: schedule, name: name)
        } else {
            schedules = [SQLServerAgentSchedule(name: name, frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)),
                                                startDate: SQLServerAgentDay(Date(), calendar: SQLServerScheduleSheetModel.utc))]
        }
    }

    /// From a sheet: a task made from what the sheet's set to, on a connection in a window.
    @discardableResult
    static func present(task: TaskKind, taskName: String, schedule: TaskSchedule?, connection: RelationalOpenConnection,
                        over window: NSWindow?) -> SQLServerScheduleOnServerModel {
        let model = SQLServerScheduleOnServerModel(task: task, taskName: taskName, definition: nil, schedule: schedule, app: connection.workspace?.app, onDone: nil)
        show(model, over: window)
        return model
    }

    /// From the Tasks window or the Agent tab: one of the library's tasks.
    @discardableResult
    static func present(definition: TaskDefinition, app: AppModel?, over window: NSWindow?, onDone: (() -> Void)? = nil) -> SQLServerScheduleOnServerModel? {
        guard let kind = TaskKind(definition.job) else { return nil }
        let model = SQLServerScheduleOnServerModel(task: kind, taskName: definition.name, definition: definition, schedule: nil, app: app, onDone: onDone)
        show(model, over: window)
        return model
    }

    private static func show(_ model: SQLServerScheduleOnServerModel, over window: NSWindow?) {
        shown = model
        RelationalSheet.present("Schedule on the Server", over: window) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerScheduleOnServerModel.shown === model { SQLServerScheduleOnServerModel.shown = nil }
                if let model { Task { await model.lender?.closeOpened() } }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerScheduleOnServerSheet(model: model)
        }
        Task { await model.connect() }
    }

    /// Whether a library task can be scheduled on the server: a backup or maintenance task.
    static func canSchedule(_ job: TaskDefinition.Job) -> Bool { TaskKind(job) != nil }

    /// The task's connection's name.
    var connectionName: String {
        app?.library.connections.first { $0.id == task.connectionID }?.displayName ?? "a deleted connection"
    }

    /// Takes the session of the task's connection: the one open in a window, else one connected for the sheet.
    func connect() async {
        guard let app else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let lender = SessionLender(app: app)
            self.lender = lender
            let relational = try await lender.relationalSession(for: task.connectionID)
            guard let session = relational as? any SQLServerSession else {
                connectProblem = "The task’s connection isn’t a SQL Server one."
                return
            }
            self.session = session
            // The server's default folders come first: a job is worked out once `server` is set, and a backup without a
            // folder of its own would otherwise show a path problem until they arrived.
            if case .backup(let backup) = task, backup.folder.trimmingCharacters(in: .whitespaces).isEmpty, SQLServerServerFiles.unavailableReason(server: session.server) == nil {
                folders = try? await SQLServerServerFiles.folders(session: session)
            }
            server = session.server
            connectProblem = nil
        } catch {
            connectProblem = SQLServerDataText.message(error)
        }
    }

    /// The job as it would be made, or why it can't be.
    var draft: Result<SQLServerAgentJobDraft, SQLServerToolsError> {
        guard let server else { return .failure(SQLServerToolsError(.unavailable, connectProblem ?? "Connecting to “\(connectionName)”…")) }
        do {
            switch task {
            case .backup(let backup):
                return .success(try SQLServerAgentTaskJobs.backupJob(backup, name: jobName, schedules: schedules, folders: folders, server: server))
            case .maintenance(let maintenance):
                return .success(try SQLServerAgentTaskJobs.maintenanceJob(maintenance, name: jobName, schedules: schedules, server: server))
            }
        } catch let error as SQLServerToolsError {
            return .failure(error)
        } catch {
            return .failure(SQLServerToolsError(.failed, SQLServerDataText.message(error)))
        }
    }

    var sql: String {
        switch draft {
        case .success(let draft): SQLServerAgentStatements.createJob(draft)
        case .failure: ""
        }
    }

    var problems: [String] {
        switch draft {
        case .success(let draft): draft.problems
        case .failure(let error): [error.message]
        }
    }

    func newSchedule() {
        let schedule = SQLServerAgentSchedule(name: jobName, frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)),
                                              startDate: SQLServerAgentDay(Date(), calendar: SQLServerScheduleSheetModel.utc))
        SQLServerScheduleSheetModel.present(schedule, isNew: true, over: window) { [weak self] saved in self?.schedules.append(saved) }
    }

    func editSchedule() {
        guard let index = selectedSchedule, schedules.indices.contains(index) else { return }
        SQLServerScheduleSheetModel.present(schedules[index], isNew: false, over: window) { [weak self] saved in
            guard let self, schedules.indices.contains(index) else { return }
            schedules[index] = saved
        }
    }

    func removeSchedule() {
        guard let index = selectedSchedule, schedules.indices.contains(index) else { return }
        schedules.remove(at: index)
        selectedSchedule = nil
    }

    /// Makes the job, turns the task's own schedule off when asked, and refreshes the connection's Agent tabs.
    func create() async {
        guard case .success(let draft) = draft, draft.problems.isEmpty, !isCreating, let session else { return }
        isCreating = true
        failure = nil
        defer { isCreating = false }
        do {
            try await SQLServerAgent.create(draft, session: session)
            isDone = true
            if turnsOffTaskSchedule, var definition, definition.schedule != nil, let app {
                definition.schedule?.isEnabled = false
                app.tasks.save(definition)
            }
            refreshAgentTabs()
            onDone?()
        } catch {
            failure = SQLServerDataText.message(error)
        }
    }

    private func refreshAgentTabs() {
        guard let app else { return }
        for window in app.sqlServerWindows {
            for tab in window.workspace.tabs where tab.connection.id == task.connectionID {
                (tab.model as? SQLServerAgentTabModel)?.loadJobs()
            }
        }
    }

    var scheduleRows: [SQLServerJobScheduleRow] {
        schedules.enumerated().map { SQLServerJobScheduleRow(id: $0.offset, schedule: $0.element) }
    }
}

struct SQLServerScheduleOnServerSheet: View {
    @Bindable var model: SQLServerScheduleOnServerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Schedule “\(model.taskName)” on the Server").font(.db(15, .bold))
                Text("A SQL Server Agent job on “\(model.connectionName)” runs it around the clock, even while PuggleDB is closed.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                FieldRow("Job name", width: 80) { TextField("Job name", text: $model.jobName).textFieldStyle(.roundedBorder) }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Schedules (the server’s times)").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    Table(model.scheduleRows, selection: $model.selectedSchedule) {
                        TableColumn("Name") { row in Text(row.schedule.name) }.width(min: 100, ideal: 160)
                        TableColumn("When") { row in Text(row.schedule.summary()).foregroundStyle(Theme.textSecondary).lineLimit(2) }.width(min: 200, ideal: 360)
                    }
                    .font(.db(12))
                    .frame(height: 90)
                    .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { indexes in
                        if let index = indexes.first { model.selectedSchedule = index; model.editSchedule() }
                    }
                    HStack {
                        Button("New Schedule…") { model.newSchedule() }
                        Button("Edit…") { model.editSchedule() }.disabled(model.selectedSchedule == nil)
                        Button("Remove") { model.removeSchedule() }.disabled(model.selectedSchedule == nil)
                    }
                }
                if model.definition?.schedule?.isEnabled == true {
                    Toggle("Stop running the task from PuggleDB, so it doesn’t run twice", isOn: $model.turnsOffTaskSchedule).toggleStyle(.checkbox)
                }
                if model.isConnecting { ProgressView("Connecting to “\(model.connectionName)”…").controlSize(.small) }
                SQLServerDataSQLBox(sql: model.sql, syntax: SQLServerDialect(server: model.server), width: 604, maximumHeight: 180)
                if !model.isDone { SQLServerDataProblems(problems: model.problems) }
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
                if model.isDone {
                    SQLServerDataSuccess(text: "SQL Server Agent has the job “\(model.jobName)”: it shows in the SQL Server Agent tab, where it can be started now.")
                }
            }
            .font(.db(12))
            .padding(18)
            .disabled(model.isCreating || model.isDone)
            Divider()
            HStack {
                Spacer()
                if model.isCreating { ProgressView().controlSize(.small) }
                if model.isDone {
                    Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isCreating)
                    Button("Make Job") { Task { await model.create() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.problems.isEmpty || model.isCreating)
                }
            }
            .padding(14)
        }
        .frame(width: 640)
    }
}
