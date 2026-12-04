import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL Server Agent job's sheet (New Job… or Edit Job…): its name, owner, category and description (General), its
/// steps, T-SQL ones edited with T-SQL's coloring and other subsystems' shown read-only (Steps), its schedules, new or
/// picked from the shared ones (Schedules), and who it tells when it ends (Notifications). The msdb procedure calls a
/// save makes show under it, in one transaction that rolls back at the first that fails.
@MainActor
@Observable
final class SQLServerJobSheetModel {
    enum Page: String, CaseIterable, Identifiable {
        case general = "General"
        case steps = "Steps"
        case schedules = "Schedules"
        case notifications = "Notifications"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerJobSheetModel?

    let connection: RelationalOpenConnection
    /// The job as it is on the server; nil for a new one.
    let old: SQLServerAgentJobDetails?
    var draft: SQLServerAgentJobDraft
    var page: Page = .general
    var selectedStepID: Int?
    /// The selected schedule's place in the list.
    var selectedSchedule: Int?
    private(set) var categories: [String] = []
    private(set) var operators: [String] = []
    private(set) var sharedSchedules: [SQLServerAgentSchedule] = []
    private(set) var isSaving = false
    private(set) var failure: String?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private let onSaved: (String) -> Void
    @ObservationIgnored var close: () -> Void = {}
    /// Each step's command editor, kept while the sheet is open.
    @ObservationIgnored private var commandModels: [Int: SQLServerStepCommandModel] = [:]

    init(connection: RelationalOpenConnection, details: SQLServerAgentJobDetails?, onSaved: @escaping (String) -> Void) {
        self.connection = connection
        old = details
        self.onSaved = onSaved
        if let details {
            draft = SQLServerAgentJobDraft(details)
        } else {
            draft = SQLServerAgentJobDraft(name: "", steps: [SQLServerAgentStep(id: 1, name: "Step 1", command: "", database: connection.initialDatabase,
                                                                              flags: .outputToStepHistory)])
        }
        selectedStepID = draft.steps.first?.id
    }

    @discardableResult
    static func present(connection: RelationalOpenConnection, details: SQLServerAgentJobDetails?, over window: NSWindow?,
                        onSaved: @escaping (String) -> Void) -> SQLServerJobSheetModel {
        let model = SQLServerJobSheetModel(connection: connection, details: details, onSaved: onSaved)
        shown = model
        RelationalSheet.present(details == nil ? "New Job" : "Job Properties", over: window, resizable: true) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerJobSheetModel.shown === model { SQLServerJobSheetModel.shown = nil }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerJobSheet(model: model)
        }
        Task { await model.load() }
        return model
    }

    /// Reads the job categories, the operators and the shared schedules.
    func load() async {
        guard let session = connection.sqlServerSession else { return }
        categories = (try? await SQLServerAgent.categories(session: session)) ?? []
        operators = ((try? await SQLServerAgent.operators(session: session)) ?? []).map(\.name)
        sharedSchedules = (try? await SQLServerAgent.schedules(session: session)) ?? []
        if !categories.contains(draft.category) { categories.insert(draft.category, at: 0) }
    }

    var isNew: Bool { old == nil }

    /// The databases a T-SQL step can run in.
    var databaseNames: [String] {
        (connection.databases ?? []).map(\.name)
    }

    // MARK: What it runs

    /// The batch a save sends: the whole job for a new one, else only what changed.
    var sql: String {
        if let old { return SQLServerAgentStatements.changes(from: old, to: draft) ?? "-- Nothing has changed." }
        return SQLServerAgentStatements.createJob(draft)
    }

    var hasChanges: Bool {
        guard let old else { return true }
        return SQLServerAgentStatements.changes(from: old, to: draft) != nil
    }

    var problems: [String] { draft.problems }

    /// Saves the job (asking first on a production connection), then tells the tab.
    func save() async {
        guard problems.isEmpty, hasChanges, !isSaving, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller = connection.dataWindowController {
            guard await controller.confirm(.edit, on: connection, title: (isNew ? "Make" : "Save") + " the job “\(draft.name)”?",
                                           message: "This connection is a production server.", action: isNew ? "Make Job" : "Save") else { return }
        }
        isSaving = true
        failure = nil
        defer { isSaving = false }
        do {
            if let old {
                try await SQLServerAgent.save(draft, over: old, session: session)
            } else {
                try await SQLServerAgent.create(draft, session: session)
            }
            close()
            onSaved(draft.name)
        } catch {
            if connection.noteFailure(error) { return }
            failure = SQLServerDataText.message(error)
        }
    }

    // MARK: Steps

    var selectedStep: SQLServerAgentStep? { draft.steps.first { $0.id == selectedStepID } }

    /// The selected step, to edit.
    func updateStep(_ change: (inout SQLServerAgentStep) -> Void) {
        guard let index = draft.steps.firstIndex(where: { $0.id == selectedStepID }) else { return }
        change(&draft.steps[index])
    }

    /// A step's command editor: T-SQL colored as it's typed, written back into the step.
    func commandModel(for step: SQLServerAgentStep) -> SQLServerStepCommandModel {
        if let model = commandModels[step.id], model.script == step.command { return model }
        let model = SQLServerStepCommandModel(script: step.command, syntax: connection.dataSyntax) { [weak self] text in
            guard let self, let index = draft.steps.firstIndex(where: { $0.id == step.id }) else { return }
            if draft.steps[index].command != text { draft.steps[index].command = text }
        }
        commandModels[step.id] = model
        return model
    }

    /// New Step: a T-SQL step at the end (after the selected one when `inserting`).
    func addStep(inserting: Bool = false) {
        let position = inserting ? (draft.steps.firstIndex { $0.id == selectedStepID } ?? draft.steps.count) : draft.steps.count
        let step = SQLServerAgentStep(id: position + 1, name: "Step \(draft.steps.count + 1)", command: "", database: connection.initialDatabase,
                                      flags: .outputToStepHistory)
        var steps = draft.steps
        steps.insert(step, at: position)
        renumber(steps, inserted: position)
        selectedStepID = position + 1
        commandModels = [:]
    }

    /// Delete Step: the steps after it move up a number, and steps that went to it go on to the next.
    func deleteStep() {
        guard let index = draft.steps.firstIndex(where: { $0.id == selectedStepID }) else { return }
        var steps = draft.steps
        steps.remove(at: index)
        renumber(steps, removed: index)
        selectedStepID = steps.isEmpty ? nil : min(index, steps.count - 1) + 1
        commandModels = [:]
    }

    /// Moves the selected step up or down one place.
    func moveStep(by offset: Int) {
        guard let index = draft.steps.firstIndex(where: { $0.id == selectedStepID }) else { return }
        let target = index + offset
        guard draft.steps.indices.contains(target) else { return }
        var steps = draft.steps
        steps.swapAt(index, target)
        // Keep "go to step" pointing at the same steps.
        let oldIDs = steps.map(\.id)
        renumber(steps, mapping: Dictionary(uniqueKeysWithValues: oldIDs.enumerated().map { ($1, $0 + 1) }))
        selectedStepID = target + 1
        commandModels = [:]
    }

    /// Numbers steps from 1 in order, keeping go-to-step actions and the start step pointing at the same steps.
    private func renumber(_ steps: [SQLServerAgentStep], inserted: Int? = nil, removed: Int? = nil, mapping: [Int: Int]? = nil) {
        func map(_ id: Int) -> Int? {
            if let mapping { return mapping[id] }
            if let inserted { return id > inserted ? id + 1 : id }
            if let removed { return id == removed + 1 ? nil : (id > removed + 1 ? id - 1 : id) }
            return id
        }
        func action(_ action: SQLServerAgentStepAction) -> SQLServerAgentStepAction {
            guard case .goToStep(let target) = action else { return action }
            return map(target).map { .goToStep($0) } ?? .goToNextStep
        }
        var renumbered = steps
        for index in renumbered.indices {
            renumbered[index].onSuccess = action(renumbered[index].onSuccess)
            renumbered[index].onFailure = action(renumbered[index].onFailure)
        }
        for index in renumbered.indices { renumbered[index].id = index + 1 }
        // The last step can't go on to a next step.
        if let last = renumbered.indices.last {
            if renumbered[last].onSuccess == .goToNextStep { renumbered[last].onSuccess = .quitWithSuccess }
            if renumbered[last].onFailure == .goToNextStep { renumbered[last].onFailure = .quitWithFailure }
        }
        draft.steps = renumbered
        draft.startStepID = map(draft.startStepID).flatMap { $0 <= renumbered.count ? $0 : nil } ?? 1
    }

    // MARK: Schedules

    /// New Schedule…: the schedule sheet, then the schedule added (made with the job).
    func newSchedule() {
        let today = SQLServerAgentDay(Date(), calendar: Self.serverCalendar(connection))
        let schedule = SQLServerAgentSchedule(name: draft.name.isEmpty ? "Daily" : "\(draft.name) daily", frequency: .daily(every: 1),
                                              dailyFrequency: .once(at: SQLServerAgentTime(hour: 2)), startDate: today)
        SQLServerScheduleSheetModel.present(schedule, isNew: true, over: window) { [weak self] saved in self?.draft.schedules.append(saved) }
    }

    /// Edit Schedule…: the selected schedule in the schedule sheet (a shared one changes for every job using it).
    func editSchedule() {
        guard let index = selectedSchedule, draft.schedules.indices.contains(index) else { return }
        SQLServerScheduleSheetModel.present(draft.schedules[index], isNew: false, over: window) { [weak self] saved in
            guard let self, draft.schedules.indices.contains(index) else { return }
            draft.schedules[index] = saved
        }
    }

    /// Pick: a shared schedule another job uses too, attached.
    func pick(_ schedule: SQLServerAgentSchedule) {
        guard !draft.schedules.contains(where: { $0.id == schedule.id && $0.id != 0 }) else { return }
        draft.schedules.append(schedule)
    }

    /// Remove: the selected schedule, detached (and deleted when no other job uses it).
    func removeSchedule() {
        guard let index = selectedSchedule, draft.schedules.indices.contains(index) else { return }
        draft.schedules.remove(at: index)
        selectedSchedule = nil
    }

    /// The schedules as rows, by their place in the list (new ones have no ID yet).
    var scheduleRows: [SQLServerJobScheduleRow] {
        draft.schedules.enumerated().map { SQLServerJobScheduleRow(id: $0.offset, schedule: $0.element) }
    }

    /// A calendar in which Agent's dates are read as the server writes them.
    static func serverCalendar(_ connection: RelationalOpenConnection) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = connection.adminData.clock?.timeZone ?? .current
        return calendar
    }
}

/// A schedule in the job sheet's list, by its place in it.
struct SQLServerJobScheduleRow: Identifiable {
    let id: Int
    let schedule: SQLServerAgentSchedule
}

/// A job step's command, edited with T-SQL's coloring: what the shared SQL editor works on.
@MainActor
final class SQLServerStepCommandModel: RelationalEditorModel {
    var script: String {
        didSet { if script != oldValue { onChange(script) } }
    }
    var editorSelection = NSRange(location: 0, length: 0)
    var editorProblemRange: NSRange?
    weak var editor: RelationalSQLTextView?
    let editorUndoManager = UndoManager()
    var onCompletionsReady: ((Int) -> Void)?
    let editorSyntax: any RelationalSyntax
    private let onChange: (String) -> Void

    init(script: String, syntax: any RelationalSyntax, onChange: @escaping (String) -> Void) {
        self.script = script
        editorSyntax = syntax
        self.onChange = onChange
    }

    func completions(cursor: Int) -> ShellCompletions {
        ShellCompletions(range: NSRange(location: cursor, length: 0), items: [])
    }
}

// MARK: The sheet

struct SQLServerJobSheet: View {
    @Bindable var model: SQLServerJobSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.isNew ? "New Job" : "“\(model.old?.job.name ?? "")”").font(.db(15, .bold))
                Text("SQL Server Agent runs it on the server, “\(model.connection.name)”.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Picker("Page", selection: $model.page) {
                ForEach(SQLServerJobSheetModel.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Divider()
            Group {
                switch model.page {
                case .general: general
                case .steps: SQLServerJobStepsPage(model: model)
                case .schedules: schedules
                case .notifications: notifications
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.isSaving)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                SQLServerDataSQLBox(sql: model.sql, syntax: model.connection.dataSyntax, width: 724, maximumHeight: 140)
                SQLServerDataProblems(problems: model.problems)
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
            }
            .padding(18)
            Divider()
            HStack {
                Spacer()
                if model.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isSaving)
                Button(model.isNew ? "Make Job" : "Save") { Task { await model.save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.problems.isEmpty || !model.hasChanges || model.isSaving || model.connection.isReadOnly)
            }
            .padding(14)
        }
        .frame(minWidth: 760, idealWidth: 780, minHeight: 600, idealHeight: 720)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldRow("Name") { TextField("Nightly backup", text: $model.draft.name).textFieldStyle(.roundedBorder) }
            FieldRow("Owner") {
                TextField("The login making it", text: Binding(get: { model.draft.owner ?? "" }, set: { model.draft.owner = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.roundedBorder)
            }
            FieldRow("Category") {
                Picker("Category", selection: $model.draft.category) {
                    ForEach(model.categories.isEmpty ? [model.draft.category] : model.categories, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Description") {
                TextEditor(text: $model.draft.description)
                    .font(.db(12))
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("Description")
            }
            FieldRow("") { Toggle("Enabled: its schedules run it", isOn: $model.draft.isEnabled).toggleStyle(.checkbox) }
            if let old = model.old {
                FieldRow("") {
                    Text("Made \(SQLServerDataTime.full(old.job.created, in: model.connection.adminData.clock?.timeZone ?? .current)), changed \(SQLServerDataTime.full(old.job.modified, in: model.connection.adminData.clock?.timeZone ?? .current)).")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .font(.db(12))
        .padding(18)
    }

    private var schedules: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(model.scheduleRows, selection: $model.selectedSchedule) {
                TableColumn("Name") { item in
                    HStack(spacing: 5) {
                        Image(systemName: "calendar").foregroundStyle(item.schedule.isEnabled ? Theme.accent : Theme.textTertiary)
                        Text(item.schedule.name)
                        if item.schedule.id == 0 { RelationalBadge(text: "New") }
                        if (item.schedule.jobCount ?? 0) > 1 { RelationalBadge(text: "Shared", color: Theme.textSecondary) }
                    }
                }
                .width(min: 120, ideal: 200)
                TableColumn("When") { item in Text(item.schedule.summary()).foregroundStyle(Theme.textSecondary).lineLimit(2) }
                    .width(min: 200, ideal: 420)
                TableColumn("Enabled") { item in Text(item.schedule.isEnabled ? "Yes" : "No").foregroundStyle(Theme.textSecondary) }
                    .width(50)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: Int.self) { indexes in
                if let index = indexes.first {
                    Button("Edit Schedule…") { model.selectedSchedule = index; model.editSchedule() }
                    Button("Remove") { model.selectedSchedule = index; model.removeSchedule() }
                }
            } primaryAction: { indexes in
                if let index = indexes.first { model.selectedSchedule = index; model.editSchedule() }
            }
            .overlay {
                if model.draft.schedules.isEmpty {
                    Text("Without a schedule, the job runs only when it’s started.").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            HStack {
                Button("New Schedule…") { model.newSchedule() }
                Menu("Pick a Shared Schedule") {
                    ForEach(model.sharedSchedules.filter { shared in !model.draft.schedules.contains { $0.id == shared.id } }) { schedule in
                        Button(schedule.name + " — " + schedule.summary()) { model.pick(schedule) }
                    }
                }
                .fixedSize()
                .disabled(model.sharedSchedules.isEmpty)
                Button("Edit…") { model.editSchedule() }.disabled(model.selectedSchedule == nil)
                Button("Remove") { model.removeSchedule() }.disabled(model.selectedSchedule == nil)
                Spacer()
                Text("Times are the server’s.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(18)
    }

    private var notifications: some View {
        VStack(alignment: .leading, spacing: 12) {
            notifyRow("E-mail", operatorName: $model.draft.notifications.emailOperator, level: $model.draft.notifications.emailLevel)
            notifyRow("Page", operatorName: $model.draft.notifications.pageOperator, level: $model.draft.notifications.pageLevel)
            notifyRow("Net send", operatorName: $model.draft.notifications.netSendOperator, level: $model.draft.notifications.netSendLevel)
            FieldRow("Event log") { levelPicker("Write to the event log", selection: $model.draft.notifications.eventLogLevel) }
            FieldRow("Delete") { levelPicker("Delete the job", selection: $model.draft.notifications.deleteLevel) }
            Text("E-mail and pages go through Database Mail, set up on the server for SQL Server Agent. The event log is Windows’s.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.db(12))
        .padding(18)
    }

    private func notifyRow(_ label: String, operatorName: Binding<String?>, level: Binding<SQLServerAgentNotifyLevel>) -> some View {
        FieldRow(label) {
            Picker("Operator", selection: operatorName) {
                Text("Nobody").tag(String?.none)
                ForEach(model.operators, id: \.self) { name in Text(name).tag(Optional(name)) }
                if let name = operatorName.wrappedValue, !model.operators.contains(name) { Text(name).tag(Optional(name)) }
            }
            .labelsHidden()
            .fixedSize()
            levelPicker("When", selection: level)
                .disabled(operatorName.wrappedValue == nil)
        }
    }

    private func levelPicker(_ label: String, selection: Binding<SQLServerAgentNotifyLevel>) -> some View {
        Picker(label, selection: selection) {
            Text("Never").tag(SQLServerAgentNotifyLevel.never)
            Text("When it succeeds").tag(SQLServerAgentNotifyLevel.onSuccess)
            Text("When it fails").tag(SQLServerAgentNotifyLevel.onFailure)
            Text("When it ends").tag(SQLServerAgentNotifyLevel.always)
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }
}

/// The job sheet's steps: the list on the left, the selected step's editor on the right.
struct SQLServerJobStepsPage: View {
    @Bindable var model: SQLServerJobSheetModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(model.draft.steps, selection: $model.selectedStepID) { step in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(step.id). \(step.name)").font(.db(12.5, .medium)).lineLimit(1)
                        Text(step.subsystem.displayName).font(.db(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .tag(step.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                HStack(spacing: 2) {
                    IconButton(symbol: "plus", help: "Add a step at the end", size: 24, iconSize: 11) { model.addStep() }
                    IconButton(symbol: "text.insert", help: "Insert a step before the selected one", size: 24, iconSize: 11,
                               isDisabled: model.selectedStepID == nil) { model.addStep(inserting: true) }
                    IconButton(symbol: "minus", help: "Delete the selected step", size: 24, iconSize: 11, isDisabled: model.selectedStepID == nil) { model.deleteStep() }
                    Spacer()
                    IconButton(symbol: "chevron.up", help: "Move the step up", size: 24, iconSize: 11,
                               isDisabled: model.selectedStepID == nil || model.selectedStepID == 1) { model.moveStep(by: -1) }
                    IconButton(symbol: "chevron.down", help: "Move the step down", size: 24, iconSize: 11,
                               isDisabled: model.selectedStepID == nil || model.selectedStepID == model.draft.steps.count) { model.moveStep(by: 1) }
                }
                .padding(4)
                FieldRow("Starts at", width: 56) {
                    Picker("Starts at", selection: $model.draft.startStepID) {
                        ForEach(model.draft.steps) { step in Text("\(step.id). \(step.name)").tag(step.id) }
                    }
                    .labelsHidden()
                }
                .padding(6)
            }
            .frame(minWidth: 180, idealWidth: 200, maxWidth: 260)
            Group {
                if let step = model.selectedStep {
                    SQLServerJobStepEditor(model: model, step: step).id(step.id)
                } else {
                    EmptyStateView(symbol: "list.number", title: "No Step Selected", message: "A job runs its steps in order, from the one it starts at.")
                }
            }
            .frame(minWidth: 420)
        }
        .padding(12)
    }
}

/// One step's editor: its name, what it runs in, its command, and what happens after it.
private struct SQLServerJobStepEditor: View {
    let model: SQLServerJobSheetModel
    let step: SQLServerAgentStep

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldRow("Name", width: 70) {
                TextField("Name", text: binding(\.name)).textFieldStyle(.roundedBorder)
            }
            FieldRow("Runs in", width: 70) {
                Text(step.subsystem.displayName).foregroundStyle(Theme.textSecondary)
                if step.subsystem == .tsql {
                    // By the names' scalars, read from the model: of two that differ only in how an accent is written, each
                    // is a choice, and choosing the other shows.
                    Picker("Database", selection: Binding(get: { currentDatabase.scalarName }, set: { value in model.updateStep { $0.database = value.text } })) {
                        ForEach(databaseChoices, id: \.scalarName) { name in Text(name).tag(name.scalarName) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if step.subsystem.isEditable {
                RelationalSQLEditor(model: model.commandModel(for: step))
                    .frame(minHeight: 150)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.divider))
            } else {
                Text("A \(step.subsystem.displayName) step, shown as it is: PuggleDB edits T-SQL steps; this one needs Windows and a proxy to change.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                RelationalSQLText(text: step.command, syntax: model.connection.dataSyntax, showsLineNumbers: false, wraps: true, fontSize: 11.5)
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.divider))
            }
            VStack(alignment: .leading, spacing: 6) {
                FieldRow("On success", width: 70) { actionPicker("On success", selection: binding(\.onSuccess)) }
                FieldRow("On failure", width: 70) { actionPicker("On failure", selection: binding(\.onFailure)) }
                FieldRow("Retry", width: 70) {
                    TextField("0", value: binding(\.retryAttempts), format: .number).textFieldStyle(.roundedBorder).frame(width: 44).accessibilityLabel("Retries")
                    Text("times, every")
                    TextField("0", value: binding(\.retryIntervalMinutes), format: .number).textFieldStyle(.roundedBorder).frame(width: 44)
                        .accessibilityLabel("Minutes between retries")
                    Text("minutes")
                }
                FieldRow("", width: 70) {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Keep its output in the step’s history", isOn: flag(.outputToStepHistory))
                        Toggle("Log its output to msdb’s table", isOn: flag(.logToTable))
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .disabled(!step.subsystem.isEditable)
        }
        .font(.db(12))
        .padding(.leading, 12)
        .padding(.trailing, 2)
    }

    /// The database the step runs in, as the model has it now.
    private var currentDatabase: String {
        (model.selectedStep ?? step).database ?? "master"
    }

    /// The databases the step can run in, with its own among them (`databaseChoices`).
    private var databaseChoices: [String] {
        model.connection.databaseChoices(model.databaseNames, keeping: currentDatabase)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<SQLServerAgentStep, Value>) -> Binding<Value> {
        Binding(get: { model.selectedStep?[keyPath: keyPath] ?? step[keyPath: keyPath] },
                set: { value in model.updateStep { $0[keyPath: keyPath] = value } })
    }

    private func flag(_ flag: SQLServerAgentStepFlags) -> Binding<Bool> {
        Binding(get: { (model.selectedStep ?? step).flags.contains(flag) },
                set: { on in model.updateStep { if on { $0.flags.insert(flag) } else { $0.flags.remove(flag) } } })
    }

    private func actionPicker(_ label: String, selection: Binding<SQLServerAgentStepAction>) -> some View {
        Picker(label, selection: selection) {
            Text("Quit, reporting success").tag(SQLServerAgentStepAction.quitWithSuccess)
            Text("Quit, reporting failure").tag(SQLServerAgentStepAction.quitWithFailure)
            if step.id < model.draft.steps.count { Text("Go to the next step").tag(SQLServerAgentStepAction.goToNextStep) }
            ForEach(model.draft.steps.filter { $0.id != step.id }) { other in
                Text("Go to step \(other.id): \(other.name)").tag(SQLServerAgentStepAction.goToStep(other.id))
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}
