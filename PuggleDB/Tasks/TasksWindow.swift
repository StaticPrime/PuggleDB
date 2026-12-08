import AppKit
import PuggleDBKit
import SwiftUI

/// The Tasks window (Window ▸ Tasks, ⌥⌘T): every saved task with what it does, when it runs by itself and how its
/// last run went, and each task's recent runs. Tasks are saved from the Export, Import, Paste Collections, shell and
/// Compare screens, and from a Redis window's Export Keys…, Import Keys…, Copy Keys To… and Upload Commands… (Save as
/// Task…); a Redis task, a SQL window's script, export, import, copy or dump, and a DynamoDB window's export, import,
/// copy, backup or PartiQL task can be edited here (Edit…).
@MainActor
final class TasksWindowController: NSWindowController {
    private static var shared: TasksWindowController?
    private static var state: TasksWindowState?

    static func show(_ model: TaskLibraryModel, selecting id: UUID? = nil) {
        if shared == nil {
            let state = TasksWindowState(model: model)
            let host = NSHostingController(rootView: TasksView(state: state))
            let window = NSWindow(contentViewController: host)
            window.title = "Tasks"
            window.identifier = NSUserInterfaceItemIdentifier("PuggleDBTasks")
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 940, height: 600))
            window.setFrameAutosaveName("PuggleDBTasks")
            state.window = window
            shared = TasksWindowController(window: window)
            Self.state = state
            window.center()
        }
        if let id { state?.selection = [id] }
        shared?.showWindow(nil)
        shared?.window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
@Observable
final class TasksWindowState {
    let model: TaskLibraryModel
    var selection: Set<UUID> = []
    var editingSchedule: ScheduleEditorState?
    /// The SQL Server backup or restore task being edited (`SQLServerBackupTaskEditor`).
    var editingSQLServerBackup: SQLServerBackupTaskEditorState?
    /// The Redis task being edited.
    var editingRedis: RedisTaskEditorState?
    /// The SQL task being edited (a SQL window's script, export, import, copy or dump).
    var editingRelational: RelationalTaskEditorState?
    /// The SQL Server maintenance task being edited (see SQLServerMaintenanceTaskEditor.swift).
    var editingSQLServerMaintenance: SQLServerMaintenanceTaskEditorState?
    /// The SQLite maintenance or backup task being edited (`SQLiteTaskEditor`).
    var editingSQLite: SQLiteTaskEditorState?
    /// The DynamoDB task being edited (`DynamoDBTaskEditor`).
    var editingDynamoDB: DynamoDBTaskEditorState?
    @ObservationIgnored weak var window: NSWindow?

    init(model: TaskLibraryModel) {
        self.model = model
    }

    var selected: TaskDefinition? {
        selection.count == 1 ? selection.first.flatMap { model.library[$0] } : nil
    }

    func runSelected() {
        for id in selection { if let task = model.library[id] { model.run(task) } }
    }

    func rename() {
        guard let task = selected else { return }
        Task {
            guard let name = await askForText("Rename “\(task.name)”", "The task’s new name:", value: task.name, action: "Rename", over: window),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            var renamed = task
            renamed.name = name.trimmingCharacters(in: .whitespaces)
            model.save(renamed)
        }
    }

    func duplicate() {
        guard let task = selected else { return }
        model.edit { library in
            if let copy = library.duplicate(task.id) { selection = [copy.id] }
        }
    }

    func delete() {
        let tasks = selection.compactMap { model.library[$0] }
        guard !tasks.isEmpty else { return }
        Task {
            let title = tasks.count == 1 ? "Delete the task “\(tasks[0].name)”?" : "Delete \(tasks.count) tasks?"
            guard await ask(title, "Their schedules and run history go too. What they made stays.", action: "Delete", destructive: true, over: window) else { return }
            model.edit { $0.remove(Set(tasks.map(\.id))) }
            selection = []
        }
    }

    func editSchedule() {
        guard let task = selected else { return }
        editingSchedule = ScheduleEditorState(task: task, model: model)
    }

    /// Whether the selected task is a Redis one, which Edit… changes.
    var selectedIsRedis: Bool {
        guard let task = selected else { return false }
        return RedisTaskEditorState.isRedis(task.job)
    }

    /// Edit…: the selected Redis task's settings.
    func editRedisTask() {
        guard let task = selected else { return }
        editingRedis = RedisTaskEditorState(task: task, model: model)
    }

    /// Whether the selected task is a SQL window's, which Edit… changes.
    var selectedIsRelational: Bool {
        guard let task = selected else { return false }
        return RelationalTaskEditorState.isRelational(task.job)
    }

    /// Edit…: the selected SQL task's settings.
    func editRelationalTask() {
        guard let task = selected else { return }
        editingRelational = RelationalTaskEditorState(task: task, model: model)
    }

    /// Whether the selected task is a DynamoDB one, which Edit… changes.
    var selectedIsDynamoDB: Bool {
        guard let task = selected else { return false }
        return DynamoDBTaskEditorState.isDynamoDB(task.job)
    }

    /// Edit…: the selected DynamoDB task's settings.
    func editDynamoDBTask() {
        guard let task = selected else { return }
        editingDynamoDB = DynamoDBTaskEditorState(task: task, model: model)
    }

    /// Lets a script task change data without asking (a task can't ask), or not.
    func toggleAllowsChanges() {
        guard let task = selected, case .script(var script) = task.job else { return }
        script.allowsChanges.toggle()
        var edited = task
        edited.job = .script(script)
        model.save(edited)
    }

    var selectedScriptAllowsChanges: Bool? {
        guard let task = selected, case .script(let script) = task.job else { return nil }
        return script.allowsChanges
    }

    func editScript() {
        if let task = selected, case .postgresScript(var script) = task.job, case .text(let text) = script.script {
            Task {
                guard let edited = await askForScript(text) else { return }
                script.script = .text(edited)
                var changed = task
                changed.job = .postgresScript(script)
                model.save(changed)
            }
            return
        }
        guard let task = selected, case .script(let script) = task.job else { return }
        Task {
            guard let text = await askForScript(script.script) else { return }
            var edited = task
            edited.job = .script(ScriptTask(connectionID: script.connectionID, database: script.database, script: text))
            model.save(edited)
        }
    }

    /// Whether the selected task runs SQL kept with it, which can be edited.
    var selectedHasPostgresScript: Bool {
        guard let task = selected, case .postgresScript(let script) = task.job, case .text = script.script else { return false }
        return true
    }

    private func askForScript(_ script: String) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Edit the script"
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 240)
        (scroll.documentView as? NSTextView)?.string = script
        (scroll.documentView as? NSTextView)?.font = Theme.codeFont(12)
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard await CollectionTabModel.confirm(alert, over: window) else { return nil }
        return (scroll.documentView as? NSTextView)?.string
    }

    func connectionName(_ id: ConnectionProfile.ID) -> String {
        model.app?.library.connections.first { $0.id == id }?.name ?? "a deleted connection"
    }

    /// What a task does, in a line; a Redis task names its connections and databases (“Export keys matching user:* from
    /// Pug Cache db0 as JSON Lines to keys.jsonl”).
    func summary(_ task: TaskDefinition) -> String {
        guard RedisTaskEditorState.isRedis(task.job) || RelationalTaskEditorState.isRelational(task.job) || DynamoDBTaskEditorState.isDynamoDB(task.job)
        else { return task.summary }
        return task.summary { id in model.app?.library.connections.first { $0.id == id }?.displayName }
    }
}

private struct TasksView: View {
    @Bindable var state: TasksWindowState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                BarButton(title: "Run", symbol: "play.fill", help: "Run the selected tasks now", isProminent: true, isDisabled: state.selection.isEmpty) {
                    state.runSelected()
                }
                BarButton(title: "Schedule…", symbol: "calendar.badge.clock", help: "When the task runs by itself", isDisabled: state.selected == nil) {
                    state.editSchedule()
                }
                BarDivider()
                BarButton(symbol: "pencil", help: "Rename", isDisabled: state.selected == nil) { state.rename() }
                if state.selectedHasPostgresScript {
                    BarButton(symbol: "curlybraces", help: "Edit the script") { state.editScript() }
                }
                if state.selectedIsSQLServerBackup {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s database, files on the server and options") { state.editSQLServerBackupTask() }
                }
                if state.selectedIsRedis {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s keys, connections, file and options") { state.editRedisTask() }
                }
                if state.selectedIsRelational {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s connections, tables, file and options") { state.editRelationalTask() }
                }
                if state.selectedIsSQLServerMaintenance {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s databases, steps and thresholds") { state.editSQLServerMaintenanceTask() }
                }
                if state.selectedIsSQLite {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s database, steps or file") { state.editSQLiteTask() }
                }
                if state.selectedIsDynamoDB {
                    BarButton(symbol: "slider.horizontal.3", help: "Edit the task’s connections, tables, file and options") { state.editDynamoDBTask() }
                }
                if let allows = state.selectedScriptAllowsChanges {
                    BarButton(symbol: "curlybraces", help: "Edit the script") { state.editScript() }
                    Toggle("Allow changes without asking", isOn: Binding(get: { allows }, set: { _ in state.toggleAllowsChanges() }))
                        .toggleStyle(.checkbox)
                        .font(.db(12))
                        .help("A task can’t ask before an update, a delete or a drop: without this, the script stops there instead")
                }
                BarButton(symbol: "plus.square.on.square", help: "Duplicate", isDisabled: state.selected == nil) { state.duplicate() }
                BarButton(symbol: "trash", help: "Delete", isDisabled: state.selection.isEmpty) { state.delete() }
                Spacer()
                Text("Save a task from the Export, Import, Copy, Paste, Dump, Restore, Upload, shell or Compare screens.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Theme.bar)
            Divider()
            if let problem = state.model.loadProblem {
                NoticeBar(text: problem)
                Divider()
            }
            if state.model.library.tasks.isEmpty {
                EmptyStateView(symbol: "checklist", title: "No Tasks",
                               message: "Save an export, an import, a copy of collections, tables or keys, a dump, a script, an upload of Redis commands or a comparison as a task to run it again, now or on a schedule. Tasks run while PuggleDB is open.")
            } else {
                VSplitView {
                    taskTable.frame(minHeight: 200, idealHeight: 340)
                    RunsList(state: state).frame(minHeight: 140)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 420)
        .sheet(item: $state.editingSchedule) { editor in ScheduleEditor(state: editor) { state.editingSchedule = nil } }
        .sheet(item: $state.editingSQLServerBackup) { editor in SQLServerBackupTaskEditor(state: editor) { state.editingSQLServerBackup = nil } }
        .sheet(item: $state.editingRedis) { editor in RedisTaskEditor(state: editor) { state.editingRedis = nil } }
        .sheet(item: $state.editingRelational) { editor in RelationalTaskEditor(state: editor) { state.editingRelational = nil } }
        .sheet(item: $state.editingSQLServerMaintenance) { editor in SQLServerMaintenanceTaskEditor(state: editor) { state.editingSQLServerMaintenance = nil } }
        .sheet(item: $state.editingSQLite) { editor in SQLiteTaskEditor(state: editor) { state.editingSQLite = nil } }
        .sheet(item: $state.editingDynamoDB) { editor in DynamoDBTaskEditor(state: editor) { state.editingDynamoDB = nil } }
    }

    /// A date in a table: without its year when it's this year's ("Nov 28, 3:00 AM").
    static func shortDate(_ date: Date) -> String {
        Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            ? date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            : date.formatted(date: .abbreviated, time: .shortened)
    }

    private var taskTable: some View {
        Table(state.model.library.tasks, selection: $state.selection) {
            TableColumn("Name") { task in
                HStack(spacing: 6) {
                    Image(systemName: Self.symbol(task.job)).foregroundStyle(Theme.accent).frame(width: 16)
                    Text(task.name).font(.db(12.5, .medium))
                    if state.model.isRunning(task.id) { ProgressView().controlSize(.mini) }
                }
            }
            .width(min: 140, ideal: 180)
            TableColumn("What It Does") { task in Text(state.summary(task)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(state.summary(task)) }
                .width(min: 140, ideal: 200)
            TableColumn("Schedule") { task in
                Text(task.schedule.map { $0.isEnabled ? $0.summary() : "Off" } ?? "Not scheduled")
                    .foregroundStyle(task.schedule?.isEnabled == true ? Theme.textPrimary : Theme.textTertiary).lineLimit(1)
            }
            .width(min: 120, ideal: 180)
            TableColumn("Last Run") { task in
                if let run = state.model.library.lastRun(of: task.id) {
                    HStack(spacing: 4) {
                        Image(systemName: Self.symbol(run.outcome)).foregroundStyle(Self.color(run.outcome))
                        Text(Self.shortDate(run.started)).help(run.started.formatted(date: .complete, time: .standard))
                    }
                } else {
                    Text("Never").foregroundStyle(Theme.textTertiary)
                }
            }
            .width(min: 110, ideal: 140)
            TableColumn("Next Run") { task in
                Text(state.model.library.nextRun(of: task).map(Self.shortDate) ?? "—")
                    .foregroundStyle(Theme.textSecondary)
            }
            .width(min: 100, ideal: 120)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("Run Now") { state.selection = ids; state.runSelected() }
            if ids.count == 1 {
                Button("Schedule…") { state.selection = ids; state.editSchedule() }
                if let id = ids.first, let task = state.model.library[id], SQLServerBackupTaskEditorState.isSQLServerBackup(task.job) {
                    Button("Edit…") { state.selection = ids; state.editSQLServerBackupTask() }
                }
                if let id = ids.first, let task = state.model.library[id], SQLServerScheduleOnServerModel.canSchedule(task.job) {
                    Button("Schedule on the Server…") { state.scheduleOnServer(task) }
                }
                if let id = ids.first, let task = state.model.library[id], RedisTaskEditorState.isRedis(task.job) {
                    Button("Edit…") { state.selection = ids; state.editRedisTask() }
                }
                if let id = ids.first, let task = state.model.library[id], RelationalTaskEditorState.isRelational(task.job) {
                    Button("Edit…") { state.selection = ids; state.editRelationalTask() }
                }
                if let id = ids.first, let task = state.model.library[id], SQLServerMaintenanceTaskEditorState.isMaintenance(task.job) {
                    Button("Edit…") { state.selection = ids; state.editSQLServerMaintenanceTask() }
                }
                if let id = ids.first, let task = state.model.library[id], SQLiteTaskEditorState.isSQLite(task.job) {
                    Button("Edit…") { state.selection = ids; state.editSQLiteTask() }
                }
                if let id = ids.first, let task = state.model.library[id], DynamoDBTaskEditorState.isDynamoDB(task.job) {
                    Button("Edit…") { state.selection = ids; state.editDynamoDBTask() }
                }
                Button("Rename…") { state.selection = ids; state.rename() }
                Button("Duplicate") { state.selection = ids; state.duplicate() }
            }
            Divider()
            Button("Delete…") { state.selection = ids; state.delete() }
        } primaryAction: { ids in
            state.selection = ids
            state.runSelected()
        }
    }

    static func symbol(_ job: TaskDefinition.Job) -> String {
        switch job {
        case .export: "square.and.arrow.up"
        case .importData: "square.and.arrow.down"
        case .copy: "doc.on.doc"
        case .restore: "square.and.arrow.down.on.square"
        case .script, .postgresScript: "terminal"
        case .compare: "arrow.left.arrow.right"
        case .postgresExport: "square.and.arrow.up"
        case .postgresImport: "square.and.arrow.down"
        case .postgresCopy: "doc.on.doc"
        case .postgresDump: "externaldrive"
        case .redisExport: "square.and.arrow.up"
        case .redisImport: "square.and.arrow.down"
        case .redisCopy: "doc.on.doc"
        case .redisUpload: "terminal"
        case .relationalScript: "terminal"
        case .relationalExport: "square.and.arrow.up"
        case .relationalImport: "square.and.arrow.down"
        case .relationalCopy: "doc.on.doc"
        case .relationalDump: "externaldrive"
        case .sqlServerBackup: "archivebox"
        case .sqlServerRestore: "square.and.arrow.down.on.square"
        case .sqlServerMaintenance: "wrench.and.screwdriver"
        case .sqliteMaintenance: "wrench.and.screwdriver"
        case .sqliteBackup: "archivebox"
        case .dynamoDBExport: "square.and.arrow.up"
        case .dynamoDBImport: "square.and.arrow.down"
        case .dynamoDBCopy: "doc.on.doc"
        case .dynamoDBBackup: "archivebox"
        case .dynamoDBPartiQL: "terminal"
        }
    }

    static func symbol(_ outcome: TaskRun.Outcome) -> String {
        switch outcome {
        case .succeeded: "checkmark.circle.fill"
        case .stopped: "stop.circle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    static func color(_ outcome: TaskRun.Outcome) -> Color {
        switch outcome {
        case .succeeded: Theme.success
        case .stopped: Theme.textTertiary
        case .failed: Theme.danger
        }
    }
}

/// The selected task's recent runs.
private struct RunsList: View {
    let state: TasksWindowState
    @State private var shownOutput: TaskRun?

    var body: some View {
        let runs = state.selected.map { state.model.library.runs(of: $0.id) } ?? []
        let unit = state.selected.map { state.model.unit(of: $0.job) } ?? .documents
        VStack(alignment: .leading, spacing: 0) {
            Text(state.selected.map { "Runs of “\($0.name)”" } ?? "Select a task to see its runs")
                .font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary).padding(10)
            Divider()
            Table(runs) {
                TableColumn("Started") { run in Text(run.started.formatted(date: .abbreviated, time: .standard)) }.width(min: 130, ideal: 160)
                TableColumn("Took") { run in Text(OperationsModel.Operation.duration(.seconds(run.finished.timeIntervalSince(run.started)))) }
                    .width(min: 50, ideal: 70)
                TableColumn("Result") { run in
                    HStack(spacing: 4) {
                        Image(systemName: TasksView.symbol(run.outcome)).foregroundStyle(TasksView.color(run.outcome))
                        Text(Self.text(run, unit: unit)).lineLimit(1)
                    }
                }
                TableColumn("") { run in
                    HStack {
                        if run.details != nil { Button("Details…") { shownOutput = run }.buttonStyle(.link) }
                        if let path = run.outputPath {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }.buttonStyle(.link)
                        }
                    }
                }
                .width(min: 120, ideal: 160)
            }
            .font(.db(12))
        }
        .sheet(item: $shownOutput) { run in
            VStack(alignment: .leading, spacing: 10) {
                Text(Self.text(run, unit: unit)).font(.db(13, .semibold))
                CodeEditor(text: .constant(run.details ?? ""), isEditable: false, wraps: true, highlights: false)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                HStack { Spacer(); Button("Done") { shownOutput = nil }.keyboardShortcut(.defaultAction) }
            }
            .padding(16)
            .frame(width: 560, height: 380)
        }
    }

    static func text(_ run: TaskRun, unit: OperationUnit = .documents) -> String {
        let scheduled = run.wasScheduled ? " (scheduled)" : ""
        switch run.outcome {
        case .failed(let message): return message + scheduled
        case .stopped: return "Stopped after \(run.documents.formatted()) \(unit.plural)" + scheduled
        case .succeeded:
            var text = unit.count(run.documents)
            if run.skipped > 0 { text += ", \(run.skipped.formatted()) skipped" }
            if run.failed > 0 { text += ", \(run.failed.formatted()) failed" }
            return text + scheduled
        }
    }
}

extension TaskRun {
    /// What Details… shows of the run: its notes (how a MySQL import's rows went in), what it printed, and its issues, a
    /// line each; nil when it has none of them.
    var details: String? {
        let lines = (notes ?? []) + [output].compactMap { $0 } + issues
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// The schedule editor's contents.
@MainActor
@Observable
final class ScheduleEditorState: Identifiable {
    enum Kind: String, CaseIterable, Identifiable {
        case once = "Once"
        case every = "Repeatedly"
        case daily = "Every Day"
        case weekly = "Every Week"
        case monthly = "Every Month"
        var id: Self { self }
    }

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    var isEnabled: Bool
    var kind: Kind
    var start: Date
    var hasEnd: Bool
    var end: Date
    var everyAmount: Int
    var everyHours: Bool
    var time: Date
    var weekdays: Set<Int>
    var monthDays: Set<Int>

    init(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        let schedule = task.schedule
        isEnabled = schedule?.isEnabled ?? true
        start = schedule?.start ?? Date()
        hasEnd = schedule?.end != nil
        end = schedule?.end ?? Date().addingTimeInterval(30 * 86_400)
        everyAmount = 1
        everyHours = true
        weekdays = [Calendar.current.component(.weekday, from: Date())]
        monthDays = [1]
        var components = DateComponents()
        components.hour = 3
        components.minute = 0
        time = Calendar.current.date(from: components) ?? Date()
        switch schedule?.recurrence {
        case .once(let date)?:
            kind = .once
            start = date
        case .every(let minutes)?:
            kind = .every
            everyHours = minutes % 60 == 0
            everyAmount = everyHours ? minutes / 60 : minutes
        case .daily(let hour, let minute)?:
            kind = .daily
            time = Self.time(hour, minute)
        case .weekly(let days, let hour, let minute)?:
            kind = .weekly
            weekdays = days
            time = Self.time(hour, minute)
        case .monthly(let days, let hour, let minute)?:
            kind = .monthly
            monthDays = days
            time = Self.time(hour, minute)
        case nil:
            kind = .daily
        }
    }

    private static func time(_ hour: Int, _ minute: Int) -> Date {
        Calendar.current.date(from: DateComponents(hour: hour, minute: minute)) ?? Date()
    }

    var schedule: TaskSchedule {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        let recurrence: TaskSchedule.Recurrence = switch kind {
        case .once: .once(start)
        case .every: .every(minutes: max(everyAmount, 1) * (everyHours ? 60 : 1))
        case .daily: .daily(hour: hour, minute: minute)
        case .weekly: .weekly(weekdays: weekdays.isEmpty ? [2] : weekdays, hour: hour, minute: minute)
        case .monthly: .monthly(days: monthDays.isEmpty ? [1] : monthDays, hour: hour, minute: minute)
        }
        return TaskSchedule(recurrence: recurrence, start: start, end: hasEnd ? end : nil, isEnabled: isEnabled)
    }

    /// Saves the schedule. A repeating one starts from now at the earliest, so an occurrence missed before it was set
    /// doesn't run the moment it's saved.
    func save() {
        var task = task
        var schedule = schedule
        if kind != .once, schedule.start < Date() { schedule.start = Date() }
        task.schedule = schedule
        model.save(task)
    }

    func removeSchedule() {
        var task = task
        task.schedule = nil
        model.save(task)
    }
}

private struct ScheduleEditor: View {
    @Bindable var state: ScheduleEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Schedule “\(state.task.name)”").font(.db(15, .bold))
            Toggle("Run this task by itself", isOn: $state.isEnabled).toggleStyle(.checkbox)
            Picker("Runs", selection: $state.kind) {
                ForEach(ScheduleEditorState.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .pickerStyle(.segmented)
            .disabled(!state.isEnabled)
            Group {
                switch state.kind {
                case .once:
                    DatePicker("On", selection: $state.start)
                case .every:
                    HStack {
                        Text("Every")
                        TextField("1", value: $state.everyAmount, format: .number).textFieldStyle(.roundedBorder).frame(width: 60)
                        Picker("Unit", selection: $state.everyHours) {
                            Text("minutes").tag(false)
                            Text("hours").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    DatePicker("Starting", selection: $state.start)
                case .daily:
                    DatePicker("At", selection: $state.time, displayedComponents: .hourAndMinute)
                    DatePicker("Starting", selection: $state.start, displayedComponents: .date)
                case .weekly:
                    HStack(spacing: 6) {
                        ForEach(1...7, id: \.self) { day in
                            Toggle(Calendar.current.shortWeekdaySymbols[day - 1], isOn: Binding(get: { state.weekdays.contains(day) }, set: { on in
                                if on { state.weekdays.insert(day) } else { state.weekdays.remove(day) }
                            }))
                            .toggleStyle(.button)
                        }
                    }
                    DatePicker("At", selection: $state.time, displayedComponents: .hourAndMinute)
                    DatePicker("Starting", selection: $state.start, displayedComponents: .date)
                case .monthly:
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 4), count: 7), spacing: 4) {
                        ForEach(1...31, id: \.self) { day in
                            Toggle("\(day)", isOn: Binding(get: { state.monthDays.contains(day) }, set: { on in
                                if on { state.monthDays.insert(day) } else { state.monthDays.remove(day) }
                            }))
                            .toggleStyle(.button)
                        }
                    }
                    DatePicker("At", selection: $state.time, displayedComponents: .hourAndMinute)
                    DatePicker("Starting", selection: $state.start, displayedComponents: .date)
                }
                if state.kind != .once {
                    HStack {
                        Toggle("Until", isOn: $state.hasEnd).toggleStyle(.checkbox)
                        DatePicker("Until", selection: $state.end, displayedComponents: .date).labelsHidden().disabled(!state.hasEnd)
                    }
                }
            }
            .disabled(!state.isEnabled)
            Text(state.isEnabled ? state.schedule.summary() + "." : "The task runs only when you run it.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary)
            Text("Tasks run while PuggleDB is open. A run missed while it was closed runs once, when it next opens.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary)
            HStack {
                if state.task.schedule != nil {
                    Button("Remove Schedule") { state.removeSchedule(); close() }
                }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { state.save(); close() }.keyboardShortcut(.defaultAction)
            }
        }
        .font(.db(12))
        .padding(18)
        .frame(width: 520)
    }
}
