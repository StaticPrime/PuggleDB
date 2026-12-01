import AppKit
import PuggleDBKit
import SwiftUI

/// The Tasks window's editor for a SQL Server maintenance task (Edit…): its connection and databases, and which of an
/// integrity check, index maintenance (under its fragmentation thresholds) and updating statistics it runs. A
/// maintenance task is saved from a database's Table Health tab (Save as Task…).
@MainActor
@Observable
final class SQLServerMaintenanceTaskEditorState: Identifiable {
    /// The editor being shown, for the self-tests.
    static weak var shown: SQLServerMaintenanceTaskEditorState?

    let id = UUID()
    let task: TaskDefinition
    let model: TaskLibraryModel
    /// The SQL Server and Azure SQL Database connections in the library.
    let connections: [RelationalTaskConnectionChoice]
    var connectionID: ConnectionProfile.ID
    var everyDatabase: Bool
    /// The databases, one per line or separated by commas, when it isn't every one.
    var databases: String
    var checksIntegrity: Bool
    var physicalOnly: Bool
    var maintainsIndexes: Bool
    var reorganizeAbove: Double
    var rebuildAbove: Double
    var minimumPageCount: Int
    var rebuildsOnline: Bool
    var updatesStatistics: Bool
    var statisticsFullScan: Bool

    init(task: TaskDefinition, model: TaskLibraryModel) {
        self.task = task
        self.model = model
        let maintenance: SQLServerMaintenanceTask
        if case .sqlServerMaintenance(let saved) = task.job { maintenance = saved } else { maintenance = SQLServerMaintenanceTask(connectionID: ConnectionProfile.ID(UUID())) }
        connections = model.app.map { RelationalTaskConnectionChoice.all(in: $0).filter { $0.kind.windowKind == .sqlServer } } ?? []
        connectionID = maintenance.connectionID
        everyDatabase = maintenance.databases.isEmpty
        databases = maintenance.databases.joined(separator: ", ")
        checksIntegrity = maintenance.checksIntegrity
        physicalOnly = maintenance.physicalOnly
        maintainsIndexes = maintenance.maintainsIndexes
        reorganizeAbove = maintenance.reorganizeAbove
        rebuildAbove = maintenance.rebuildAbove
        minimumPageCount = maintenance.minimumPageCount
        rebuildsOnline = maintenance.rebuildsOnline
        updatesStatistics = maintenance.updatesStatistics
        statisticsFullScan = maintenance.statisticsFullScan
    }

    /// Whether Edit… opens this editor for a task.
    static func isMaintenance(_ job: TaskDefinition.Job) -> Bool {
        if case .sqlServerMaintenance = job { true } else { false }
    }

    /// The databases named, without repeats.
    var databaseNames: [String] {
        var seen: Set<String> = []
        return databases.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// The task as edited.
    var edited: SQLServerMaintenanceTask {
        SQLServerMaintenanceTask(connectionID: connectionID, databases: everyDatabase ? [] : databaseNames, checksIntegrity: checksIntegrity,
                                 physicalOnly: physicalOnly, maintainsIndexes: maintainsIndexes, reorganizeAbove: reorganizeAbove, rebuildAbove: rebuildAbove,
                                 minimumPageCount: minimumPageCount, rebuildsOnline: rebuildsOnline, updatesStatistics: updatesStatistics,
                                 statisticsFullScan: statisticsFullScan)
    }

    /// What's wrong with the task as edited, each a sentence.
    var problems: [String] {
        var list: [String] = []
        if !connections.contains(where: { $0.id == connectionID }) { list.append("Choose the connection the task runs on: its own was deleted.") }
        if !checksIntegrity, !maintainsIndexes, !updatesStatistics {
            list.append("Choose what the task does: an integrity check, index maintenance or statistics.")
        }
        if !everyDatabase, databaseNames.isEmpty { list.append("Name the databases to maintain, or choose every user database.") }
        if maintainsIndexes {
            if reorganizeAbove < 0 || rebuildAbove > 100 { list.append("Fragmentation thresholds are percentages, from 0 to 100.") }
            if reorganizeAbove >= rebuildAbove { list.append("Rebuilding should start above where reorganizing does.") }
            if minimumPageCount < 0 { list.append("The smallest index to look at can’t have fewer than 0 pages.") }
        }
        return list
    }

    /// What the task will do, as the Tasks window says it.
    var summary: String {
        TaskDefinition(name: task.name, job: .sqlServerMaintenance(edited)).summary
    }

    /// Saves the task as edited; false when it has problems.
    func save() -> Bool {
        guard problems.isEmpty else { return false }
        var changed = task
        changed.job = .sqlServerMaintenance(edited)
        model.save(changed)
        return true
    }
}

/// The maintenance task editor's sheet.
struct SQLServerMaintenanceTaskEditor: View {
    @Bindable var state: SQLServerMaintenanceTaskEditorState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("SQL Server Maintenance").font(.db(15, .bold)).padding([.horizontal, .top], 18).padding(.bottom, 4)
            Text("“\(state.task.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 18)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SQLServerFormRow(label: "Connection") {
                        Picker("Connection", selection: $state.connectionID) {
                            if !state.connections.contains(where: { $0.id == state.connectionID }) { Text("A deleted connection").tag(state.connectionID) }
                            ForEach(state.connections) { choice in Text(choice.title).tag(choice.id) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    SQLServerFormRow(label: "Databases") {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Databases", selection: $state.everyDatabase) {
                                Text("Every user database it can reach").tag(true)
                                Text("These:").tag(false)
                            }
                            .labelsHidden().pickerStyle(.radioGroup)
                            TextField("shop, analytics", text: $state.databases).textFieldStyle(.roundedBorder).disabled(state.everyDatabase)
                        }
                    }
                    Divider()
                    Toggle("Check integrity (DBCC CHECKDB)", isOn: $state.checksIntegrity).font(.db(12.5, .medium))
                    Toggle("Physical structure only: much faster on big databases", isOn: $state.physicalOnly).padding(.leading, 20)
                        .disabled(!state.checksIntegrity)
                    Toggle("Reorganize or rebuild fragmented indexes", isOn: $state.maintainsIndexes).font(.db(12.5, .medium))
                    HStack(spacing: 6) {
                        Text("Reorganize above")
                        TextField("5", value: $state.reorganizeAbove, format: .number).textFieldStyle(.roundedBorder).frame(width: 50)
                        Text("%, rebuild above")
                        TextField("30", value: $state.rebuildAbove, format: .number).textFieldStyle(.roundedBorder).frame(width: 50)
                        Text("%, from")
                        TextField("1000", value: $state.minimumPageCount, format: .number).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("pages")
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.leading, 20)
                    .disabled(!state.maintainsIndexes)
                    Toggle("Rebuild online, where the edition allows it", isOn: $state.rebuildsOnline).padding(.leading, 20).disabled(!state.maintainsIndexes)
                    Toggle("Update statistics", isOn: $state.updatesStatistics).font(.db(12.5, .medium))
                    Toggle("Read every row (FULLSCAN) rather than a sample", isOn: $state.statisticsFullScan).padding(.leading, 20)
                        .disabled(!state.updatesStatistics)
                    Label(state.summary, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    ForEach(state.problems, id: \.self) { problem in
                        SQLServerProblemBox(text: problem, symbol: "exclamationmark.circle.fill", color: Theme.warning)
                    }
                    Text("Tasks run while PuggleDB is open. Statistics of indexes the task just rebuilt are fresh already and left alone.")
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
        .frame(width: 560, height: 560)
        .onAppear { SQLServerMaintenanceTaskEditorState.shown = state }
        .onDisappear { if SQLServerMaintenanceTaskEditorState.shown === state { SQLServerMaintenanceTaskEditorState.shown = nil } }
    }
}

extension TasksWindowState {
    /// Whether the selected task is a SQL Server maintenance task, which Edit… changes.
    var selectedIsSQLServerMaintenance: Bool {
        guard let task = selected else { return false }
        return SQLServerMaintenanceTaskEditorState.isMaintenance(task.job)
    }

    /// Edit…: the selected maintenance task's databases, steps and thresholds.
    func editSQLServerMaintenanceTask() {
        guard let task = selected, SQLServerMaintenanceTaskEditorState.isMaintenance(task.job) else { return }
        editingSQLServerMaintenance = SQLServerMaintenanceTaskEditorState(task: task, model: model)
    }
}
