import AppKit
import PuggleDBKit
import SwiftUI

/// The Tasks window's editor for a DynamoDB task (Edit…): an export's connection, tables, format and folder; an import's
/// connection, table, file and options; a copy's connections, tables, region and options; a backup's connection,
/// tables and how many backups it keeps; a PartiQL task's statements. Each is saved from its sheet (Save as Task…), or
/// from the Backups tab (Back Up on a Schedule…).
@MainActor
@Observable
final class DynamoDBTaskEditorState: Identifiable {
    enum Kind {
        case export, `import`, copy, backup, partiQL

        var title: String {
            switch self {
            case .export: "DynamoDB Export"
            case .import: "DynamoDB Import"
            case .copy: "DynamoDB Copy"
            case .backup: "DynamoDB Backup"
            case .partiQL: "DynamoDB PartiQL"
            }
        }
    }

    /// The editor being shown, for the self-test.
    static weak var shown: DynamoDBTaskEditorState?

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    let kind: Kind
    /// The DynamoDB connections in the library.
    let connections: [DynamoDBConnectionChoice]
    var connectionID: ConnectionProfile.ID
    @ObservationIgnored weak var window: NSWindow?

    /// The tables, separated by commas: an export's, a copy's, a backup's.
    var tables = ""
    var capacityShare = 0.5

    // An export's.
    private var export: DynamoDBExportTask?
    var format: DynamoDBFileFormat = .dynamoDBJSON
    var layout: DynamoDBJSONLayout = .lines
    var pretty = false
    var csvDelimiter = ","
    var datesFileNames = true
    private(set) var location: TaskLocation?
    var locationProblem: String?

    // An import's.
    private var importTask: DynamoDBImportTask?
    var tableName = ""
    var mode: DynamoDBImportMode = .replace
    var stopsAtFirstError = false

    // A copy's.
    private var copy: DynamoDBCopyTask?
    var targetID: ConnectionProfile.ID
    var targetRegion = ""
    var createsMissingTables = true
    var makesOnDemand = false
    var copiesIntoTablesWithItems = false

    // A backup's.
    private var backup: DynamoDBBackupTask?
    var keepsSome = false
    var keepsLast = 7
    var waitsUntilAvailable = true

    // A PartiQL task's.
    private var partiQL: DynamoDBPartiQLTask?
    var statements = ""
    var allowsChanges = false

    init?(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        connections = model.app.map { DynamoDBConnectionChoice.all(in: $0) } ?? []
        switch task.job {
        case .dynamoDBExport(let job):
            kind = .export
            export = job
            connectionID = job.connectionID
            targetID = job.connectionID
            tables = job.tableNames.joined(separator: ", ")
            format = job.options.format
            layout = job.options.layout
            pretty = job.options.pretty
            csvDelimiter = job.options.csvDelimiter
            datesFileNames = job.datesFileNames
            location = job.destination
            capacityShare = job.capacityShare ?? 0.5
        case .dynamoDBImport(let job):
            kind = .import
            importTask = job
            connectionID = job.connectionID
            targetID = job.connectionID
            tableName = job.tableName
            format = job.format
            mode = job.mode
            stopsAtFirstError = job.stopsAtFirstError
            location = job.source
        case .dynamoDBCopy(let job):
            kind = .copy
            copy = job
            connectionID = job.sourceConnectionID
            targetID = job.targetConnectionID
            tables = job.tableNames.joined(separator: ", ")
            targetRegion = job.targetRegion ?? ""
            createsMissingTables = job.createsMissingTables
            makesOnDemand = job.newTableBillingMode == "PAY_PER_REQUEST"
            copiesIntoTablesWithItems = job.copiesIntoTablesWithItems
            capacityShare = job.capacityShare
        case .dynamoDBBackup(let job):
            kind = .backup
            backup = job
            connectionID = job.connectionID
            targetID = job.connectionID
            tables = job.tableNames.joined(separator: ", ")
            keepsSome = job.keepsLast != nil
            keepsLast = job.keepsLast ?? 7
            waitsUntilAvailable = job.waitsUntilAvailable
        case .dynamoDBPartiQL(let job):
            kind = .partiQL
            partiQL = job
            connectionID = job.connectionID
            targetID = job.connectionID
            statements = job.statements
            allowsChanges = job.allowsChanges
            stopsAtFirstError = job.stopsAtFirstError
        default:
            return nil
        }
    }

    /// Whether Edit… opens this editor for a task.
    static func isDynamoDB(_ job: TaskDefinition.Job) -> Bool {
        switch job {
        case .dynamoDBExport, .dynamoDBImport, .dynamoDBCopy, .dynamoDBBackup, .dynamoDBPartiQL: true
        default: false
        }
    }

    /// The tables named, without repeats.
    var tableNames: [String] {
        var seen: Set<String> = []
        return tables.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// An export that reads a Query, a Scan or a SELECT rather than tables: its tables can't be edited here.
    var exportsRequest: Bool { export.map { $0.request != nil || $0.statement != nil } ?? false }

    /// What's wrong with the task as edited, each a sentence.
    var problems: [String] {
        var list: [String] = []
        if !connections.contains(where: { $0.id == connectionID }) { list.append("Choose the connection the task runs on: its own was deleted.") }
        let isReadOnly = connections.first(where: { $0.id == connectionID })?.isReadOnly == true
        switch kind {
        case .export:
            if !exportsRequest, tableNames.isEmpty { list.append("Name the tables to export.") }
            if location == nil { list.append("Choose where the task exports to.") }
        case .import:
            if tableName.trimmingCharacters(in: .whitespaces).isEmpty { list.append("Name the table to import into.") }
            if location == nil { list.append("Choose the file the task imports.") }
            if isReadOnly { list.append("The connection is read-only.") }
        case .copy:
            if tableNames.isEmpty { list.append("Name the tables to copy.") }
            if !connections.contains(where: { $0.id == targetID }) { list.append("Choose the connection to copy into: its own was deleted.") }
            if connections.first(where: { $0.id == targetID })?.isReadOnly == true { list.append("The connection copied into is read-only.") }
            if targetID == connectionID, targetRegion.trimmingCharacters(in: .whitespaces).isEmpty, copy?.targetNames.isEmpty != false {
                list.append("A table can’t be copied into itself: choose another connection or region.")
            }
        case .backup:
            if tableNames.isEmpty { list.append("Name the tables to back up.") }
            if keepsSome, keepsLast < 1 { list.append("Keep at least one backup of each table.") }
            if isReadOnly { list.append("The connection is read-only.") }
        case .partiQL:
            if statements.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { list.append("Enter the statements to run.") }
            if allowsChanges, isReadOnly { list.append("The connection is read-only, so the task can’t make changes.") }
        }
        return list
    }

    /// The task as edited.
    var editedJob: TaskDefinition.Job? {
        switch kind {
        case .export:
            guard var job = export, let location else { return nil }
            job.connectionID = connectionID
            if !exportsRequest { job.tableNames = tableNames }
            job.options.format = format
            job.options.layout = layout
            job.options.pretty = pretty
            job.options.csvDelimiter = csvDelimiter
            job.datesFileNames = location.isFolder || datesFileNames
            job.destination = location
            job.capacityShare = capacityShare
            return .dynamoDBExport(job)
        case .import:
            guard var job = importTask, let location else { return nil }
            job.connectionID = connectionID
            job.tableName = tableName.trimmingCharacters(in: .whitespaces)
            job.format = format
            job.mode = mode
            job.stopsAtFirstError = stopsAtFirstError
            job.source = location
            return .dynamoDBImport(job)
        case .copy:
            guard var job = copy else { return nil }
            job.sourceConnectionID = connectionID
            job.targetConnectionID = targetID
            job.tableNames = tableNames
            job.targetNames = job.targetNames.filter { tableNames.contains($0.key) }
            let region = targetRegion.trimmingCharacters(in: .whitespaces)
            job.targetRegion = region.isEmpty ? nil : region
            job.createsMissingTables = createsMissingTables
            job.newTableBillingMode = makesOnDemand ? "PAY_PER_REQUEST" : nil
            job.copiesIntoTablesWithItems = copiesIntoTablesWithItems
            job.capacityShare = capacityShare
            return .dynamoDBCopy(job)
        case .backup:
            guard var job = backup else { return nil }
            job.connectionID = connectionID
            job.tableNames = tableNames
            job.keepsLast = keepsSome ? keepsLast : nil
            job.waitsUntilAvailable = waitsUntilAvailable
            return .dynamoDBBackup(job)
        case .partiQL:
            guard var job = partiQL else { return nil }
            job.connectionID = connectionID
            job.statements = statements
            job.allowsChanges = allowsChanges
            job.stopsAtFirstError = stopsAtFirstError
            return .dynamoDBPartiQL(job)
        }
    }

    /// What the task will do, as the Tasks window says it.
    var summary: String {
        guard let job = editedJob else { return "Choose where the task reads or writes." }
        return TaskDefinition(name: task.name, job: job).summary { [connections] id in connections.first { $0.id == id }?.name }
    }

    /// Where the task reads or writes, for showing.
    var locationPath: String { location?.path ?? "None chosen" }

    /// Choose…: the folder or file the task exports to, or the file it imports, chosen again.
    func chooseLocation() {
        let isFolder = location?.isFolder ?? false
        let window = window
        Task {
            do {
                switch kind {
                case .export:
                    if isFolder {
                        guard let folder = await DynamoDBSheets.chooseFolder(prompt: "Choose", message: "Choose the folder the task exports to.", over: window) else { return }
                        location = try TaskLocation(url: folder, isFolder: true)
                    } else {
                        let name = location.map { $0.fileName ?? $0.name } ?? "items.json"
                        guard let file = await DynamoDBSheets.saveFile(named: name, message: "Choose the file the task exports to.", over: window) else { return }
                        location = try TaskLocation(url: file, isFolder: false, bookmarksFolder: true)
                    }
                case .import:
                    guard let file = await DynamoDBSheets.chooseFile(message: "Choose the file the task imports.", over: window) else { return }
                    location = try TaskLocation(url: file, isFolder: false)
                default:
                    return
                }
                locationProblem = nil
            } catch {
                locationProblem = OpenConnection.message(error)
            }
        }
    }

    /// Saves the task as edited; false when it has problems.
    func save() -> Bool {
        guard problems.isEmpty, let job = editedJob else { return false }
        var changed = task
        changed.job = job
        model.save(changed)
        return true
    }
}

/// The DynamoDB task editor's sheet.
struct DynamoDBTaskEditor: View {
    @Bindable var state: DynamoDBTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.kind.title).font(.db(15, .bold)).padding([.horizontal, .top], 18).padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    FormRow(label: state.kind == .copy ? "From:" : "Connection:") { connectionPicker($state.connectionID) }
                    switch state.kind {
                    case .export: export
                    case .import: importing
                    case .copy: copy
                    case .backup: backup
                    case .partiQL: partiQL
                    }
                    Label(state.summary, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    ForEach(state.problems, id: \.self) { problem in DynamoDBSheetProblem(text: problem) }
                    DynamoDBSheetProblem(text: state.locationProblem)
                    Text("Tasks run while PuggleDB is open, on the connection as it’s open in a window, or connecting for the run alone.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .font(.db(12))
                .padding(18)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { if state.save() { close() } }.keyboardShortcut(.defaultAction).disabled(!state.problems.isEmpty)
            }
            .padding(14)
        }
        .frame(width: 580, height: state.kind == .partiQL ? 540 : 500)
        .background(DynamoDBTaskEditorWindowReader { state.window = $0 })
        .onAppear { DynamoDBTaskEditorState.shown = state }
        .onDisappear { if DynamoDBTaskEditorState.shown === state { DynamoDBTaskEditorState.shown = nil } }
    }

    private func connectionPicker(_ selection: Binding<ConnectionProfile.ID>) -> some View {
        Picker("Connection", selection: selection) {
            if !state.connections.contains(where: { $0.id == selection.wrappedValue }) { Text("A deleted connection").tag(selection.wrappedValue) }
            ForEach(state.connections) { choice in Text(choice.title).tag(choice.id) }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var tablesField: some View {
        FormRow(label: "Tables:") {
            TextField("orders, customers", text: $state.tables).textFieldStyle(.roundedBorder).font(.code(12))
        }
    }

    private var locationRow: some View {
        FormRow(label: state.kind == .import ? "File:" : (state.location?.isFolder == true ? "Folder:" : "File:")) {
            VStack(alignment: .leading, spacing: 4) {
                Text(state.locationPath).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2).truncationMode(.middle)
                Button("Choose…") { state.chooseLocation() }
            }
        }
    }

    private var formatPicker: some View {
        FormRow(label: "Format:") {
            Picker("Format", selection: $state.format) {
                ForEach(DynamoDBFileFormat.allCases, id: \.self) { format in Text(format.displayName).tag(format) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var capacityRow: some View {
        FormRow(label: "Capacity:") {
            DynamoDBCapacitySharePicker(share: $state.capacityShare, label: "Of a provisioned table’s capacity")
        }
    }

    @ViewBuilder private var export: some View {
        if state.exportsRequest {
            FormRow(label: "Reads:") {
                Text("The Query, Scan or SELECT saved with the task").foregroundStyle(Theme.textSecondary)
            }
        } else {
            tablesField
        }
        formatPicker
        if state.format == .csv {
            FormRow(label: "Delimiter:") {
                Picker("Delimiter", selection: $state.csvDelimiter) {
                    Text("Comma").tag(",")
                    Text("Semicolon").tag(";")
                    Text("Tab").tag("\t")
                    Text("Vertical bar").tag("|")
                }
                .labelsHidden()
                .fixedSize()
            }
        } else {
            FormRow(label: "Layout:") {
                HStack(spacing: 12) {
                    Picker("Layout", selection: $state.layout) {
                        ForEach(DynamoDBJSONLayout.allCases, id: \.self) { layout in Text(layout.displayName).tag(layout) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Toggle("Pretty", isOn: $state.pretty).disabled(state.layout == .lines)
                }
            }
        }
        locationRow
        if state.location?.isFolder == false {
            FormRow(label: "") {
                Toggle("A file for each run, its name ending with the run’s date and time", isOn: $state.datesFileNames)
            }
        }
        capacityRow
    }

    @ViewBuilder private var importing: some View {
        FormRow(label: "Into table:") {
            TextField("orders", text: $state.tableName).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
        }
        formatPicker
        locationRow
        FormRow(label: "Items there:") {
            Picker("Items there", selection: $state.mode) {
                ForEach(DynamoDBImportMode.allCases, id: \.self) { mode in Text(mode.displayName).tag(mode) }
            }
            .labelsHidden()
            .fixedSize()
        }
        FormRow(label: "") {
            Toggle("Stop at the first item that can’t be written", isOn: $state.stopsAtFirstError)
        }
    }

    @ViewBuilder private var copy: some View {
        FormRow(label: "Into:") { connectionPicker($state.targetID) }
        FormRow(label: "Region:") {
            TextField("The connection’s own", text: $state.targetRegion).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
        }
        tablesField
        FormRow(label: "") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Make a table that isn’t there, with the source’s keys and indexes", isOn: $state.createsMissingTables)
                Toggle("Make new tables on-demand", isOn: $state.makesOnDemand).disabled(!state.createsMissingTables)
                Toggle("Copy into a table that already has items", isOn: $state.copiesIntoTablesWithItems)
            }
        }
        capacityRow
    }

    @ViewBuilder private var backup: some View {
        tablesField
        FormRow(label: "Keep:") {
            HStack(spacing: 8) {
                Toggle("Only the last", isOn: $state.keepsSome)
                TextField("7", value: $state.keepsLast, format: .number).textFieldStyle(.roundedBorder).frame(width: 50).disabled(!state.keepsSome)
                    .accessibilityLabel("Backups kept of each table")
                Text("backups of each table the task made").foregroundStyle(Theme.textSecondary)
            }
        }
        FormRow(label: "") {
            Toggle("Wait until each backup is AVAILABLE", isOn: $state.waitsUntilAvailable)
        }
        Text("The task deletes only on-demand backups it made itself, oldest first, once a new one is AVAILABLE.")
            .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var partiQL: some View {
        FormRow(label: "Statements:") {
            CodeEditor(text: $state.statements, isEditable: true, wraps: true, highlights: false)
                .frame(height: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.fieldBorder))
        }
        FormRow(label: "") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Allow INSERT, UPDATE and DELETE without asking", isOn: $state.allowsChanges)
                Toggle("Stop at the first statement that fails", isOn: $state.stopsAtFirstError)
            }
        }
    }
}

/// Hands the editor's window to `found` once the view is in one, for the panels shown as sheets over it.
private struct DynamoDBTaskEditorWindowReader: NSViewRepresentable {
    let found: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { found(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
