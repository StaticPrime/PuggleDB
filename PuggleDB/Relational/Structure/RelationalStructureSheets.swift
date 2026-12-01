import AppKit
import Charts
import Observation
import PuggleDBKit
import SwiftUI

// MARK: Rebuild Table…

/// The Rebuild Table… sheet’s state: the table’s columns (as the pending edits leave them) in the order they’ll have.
@Observable
final class RelationalRebuildForm {
    var order: [String]
    let original: [String]
    var selected: String?

    init(columns: [String]) {
        order = columns
        original = columns
    }

    /// Whether the order is new.
    var isChanged: Bool { order != original }

    /// Moves a column up (-1) or down (1).
    func move(_ name: String, by offset: Int) {
        guard let index = order.firstIndex(of: name), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
    }

    /// The moves that put the columns in this order, from the first place on.
    var moves: [RelationalTableEdit] {
        guard isChanged else { return [] }
        return order.enumerated().map { .moveColumn(name: $1, to: $0) }
    }
}

struct RelationalRebuildSheetView: View {
    @Bindable var form: RelationalRebuildForm
    let tableName: String
    let pending: Int
    let review: () -> Void

    var body: some View {
        RelationalStructureFormFrame(
            title: "Rebuild \(tableName)",
            subtitle: "Put the columns in a new order. A table’s columns can’t be reordered in place, so the table is rebuilt: its rows are copied into a new "
                + "table, and the old one dropped. The review shows the whole script and what it makes again or loses before anything runs."
                + (pending > 0 ? " The changes not applied yet are part of it." : ""),
            problem: form.isChanged ? nil : "Move a column to give the table a new order.", action: "Review Rebuild…", width: 520, done: review) {
            List(selection: $form.selected) {
                ForEach(form.order, id: \.self) { name in
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundStyle(Theme.textTertiary)
                        Text(name).font(.code(12))
                        Spacer()
                        if let was = form.original.firstIndex(of: name), was != form.order.firstIndex(of: name) {
                            Text("was \(was + 1)").font(.db(11)).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .tag(name)
                }
                .onMove { form.order.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: 240)
            .accessibilityLabel("Columns in their new order")
            HStack(spacing: 8) {
                Button("Move Up") { if let name = form.selected { form.move(name, by: -1) } }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(form.selected == nil || form.order.first == form.selected)
                Button("Move Down") { if let name = form.selected { form.move(name, by: 1) } }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(form.selected == nil || form.order.last == form.selected)
                Spacer()
                Button("Put Back") { form.order = form.original }.disabled(!form.isChanged)
            }
            .controlSize(.small)
        }
    }
}

// MARK: Statistics

/// The New Statistics sheet’s state.
@Observable
final class RelationalStatisticsForm {
    enum Sampling: String, CaseIterable, Identifiable {
        case automatic = "The server’s choice"
        case fullScan = "Every row"
        case percent = "A sample"
        var id: Self { self }
    }

    var name: String
    var keys: [RelationalIndexKey] = []
    var filter = ""
    var sampling: Sampling = .automatic
    var percent = "25"
    var noRecompute = false
    var isIncremental = false
    let columns: [String]
    let takenNames: Set<String>

    init(table: RelationalObjectRef, columns: [String], takenNames: Set<String>) {
        self.columns = columns
        self.takenNames = takenNames
        name = RelationalStructureNames.unique("ST_" + table.name, taken: takenNames)
    }

    var samplingValue: RelationalStatisticsSampling {
        switch sampling {
        case .automatic: .automatic
        case .fullScan: .fullScan
        case .percent: .percent(Double(percent.trimmingCharacters(in: .whitespaces)) ?? 0)
        }
    }

    var draft: RelationalStatisticsDraft {
        RelationalStatisticsDraft(name: name.trimmingCharacters(in: .whitespaces), columns: keys.map(\.column), filter: filter, sampling: samplingValue,
                                  noRecompute: noRecompute, isIncremental: isIncremental)
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter a name for the statistics." }
        if takenNames.contains(trimmed.lowercased()) { return "The table already has statistics or an index named “\(trimmed)”." }
        if keys.isEmpty { return "Choose the columns." }
        if keys.count > 32 { return "Statistics take at most 32 columns." }
        if sampling == .percent, !(Double(percent.trimmingCharacters(in: .whitespaces)).map { $0 > 0 && $0 <= 100 } ?? false) {
            return "Enter the sample as a percentage from 0 to 100."
        }
        return nil
    }
}

/// How UPDATE STATISTICS reads the rows: the Update Statistics sheet’s state.
@Observable
final class RelationalUpdateStatisticsForm {
    var sampling: RelationalStatisticsForm.Sampling = .automatic
    var percent = "25"
    /// The statistic to update; nil for all of the table’s.
    let name: String?

    init(name: String?) {
        self.name = name
    }

    var samplingValue: RelationalStatisticsSampling {
        switch sampling {
        case .automatic: .automatic
        case .fullScan: .fullScan
        case .percent: .percent(Double(percent.trimmingCharacters(in: .whitespaces)) ?? 0)
        }
    }

    var problem: String? {
        if sampling == .percent, !(Double(percent.trimmingCharacters(in: .whitespaces)).map { $0 > 0 && $0 <= 100 } ?? false) {
            return "Enter the sample as a percentage from 0 to 100."
        }
        return nil
    }
}

/// How rows are read, for the statistics sheets.
struct RelationalSamplingPicker: View {
    @Binding var sampling: RelationalStatisticsForm.Sampling
    @Binding var percent: String

    var body: some View {
        HStack(spacing: 8) {
            Picker("Rows read", selection: $sampling) {
                ForEach(RelationalStatisticsForm.Sampling.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Rows read")
            if sampling == .percent {
                TextField("25", text: $percent).textFieldStyle(.roundedBorder).frame(width: 60).accessibilityLabel("Sample percentage")
                Text("percent").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// The New Statistics sheet: its form, the SQL it makes, and Create Statistics.
struct RelationalStatisticsFormView: View {
    @Bindable var form: RelationalStatisticsForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let script: (RelationalStatisticsDraft) -> String
    let tableName: String

    var body: some View {
        RelationalFormSheet(title: "New Statistics", subtitle: "Statistics on \(tableName) help the server plan queries that filter or join on these columns.",
                            flow: flow, syntax: syntax, problem: form.problem,
                            preview: (sql: form.problem == nil ? script(form.draft) : "", action: "Create Statistics")) {
            FieldRow("Name", width: 100) {
                TextField("Name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
            }
            FieldRow("Columns", width: 100) {
                RelationalOrderedColumns(picked: $form.keys, available: form.columns, allowsDescending: false, label: "Columns")
            }
            FieldRow("Only rows where", width: 100) {
                TextField("Optional: Status = N'new'", text: $form.filter).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Filter")
            }
            FieldRow("Rows read", width: 100) { RelationalSamplingPicker(sampling: $form.sampling, percent: $form.percent) }
            FieldRow("", width: 100) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Keep them as they are: don’t update them as rows change", isOn: $form.noRecompute).toggleStyle(.checkbox)
                    Toggle("Keep them per partition (incremental)", isOn: $form.isIncremental).toggleStyle(.checkbox)
                }
            }
        }
    }
}

struct RelationalUpdateStatisticsView: View {
    @Bindable var form: RelationalUpdateStatisticsForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let script: (RelationalStatisticsSampling) -> String
    let tableName: String

    var body: some View {
        RelationalFormSheet(title: form.name.map { "Update Statistics “\($0)”" } ?? "Update All Statistics",
                            subtitle: form.name == nil ? "Every statistic on \(tableName) is read again from its rows." : "The statistic is read again from \(tableName)’s rows.",
                            flow: flow, syntax: syntax, problem: form.problem,
                            preview: (sql: form.problem == nil ? script(form.samplingValue) : "", action: "Update Statistics")) {
            FieldRow("Rows read", width: 100) { RelationalSamplingPicker(sampling: $form.sampling, percent: $form.percent) }
        }
    }
}

// MARK: Properties

/// An index’s Properties sheet’s state: its facts and settings as read, and the settings chosen since.
@Observable
final class RelationalIndexPropertiesForm {
    let index: RelationalIndex
    var settings: RelationalStructureSettings?
    var error: String?
    /// The choice made for each setting changed, by the setting’s ID.
    var chosen: [String: String] = [:]

    init(index: RelationalIndex) {
        self.index = index
    }

    /// The settings changed, with their new choices, in the order they’re listed.
    var changes: [(setting: RelationalStructureSetting, choice: RelationalStructureSetting.Choice)] {
        (settings?.settings ?? []).compactMap { setting in
            guard let id = chosen[setting.id], id != setting.current, let choice = setting.choices.first(where: { $0.id == id }) else { return nil }
            return (setting, choice)
        }
    }

    var statements: [String] { changes.flatMap(\.choice.statements) }

    /// Some change runs on its own, outside a transaction.
    var runsAlone: Bool { changes.contains { $0.setting.runsAlone } }

    var problem: String? {
        if let error { return error }
        if settings == nil { return "Reading the index’s settings…" }
        return changes.isEmpty ? "Choose another value for a setting to change it." : nil
    }
}

struct RelationalIndexPropertiesView: View {
    @Bindable var form: RelationalIndexPropertiesForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let script: ([String], Bool) -> String
    let canChange: Bool

    var body: some View {
        RelationalFormSheet(title: "Index “\(form.index.name)”", subtitle: RelationalStructureView.indexKind(form.index), flow: flow, syntax: syntax,
                            problem: canChange ? form.problem : "The connection is read-only, so the index can’t be changed.", width: 620) {
            if let settings = form.settings {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        RelationalStructureFactsList(facts: settings.options + settings.storage, settings: [], canChange: false) { _, _ in }
                        if !settings.settings.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Settings").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                                ForEach(settings.settings) { setting in
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(setting.title).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .trailing)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Picker(setting.title, selection: Binding(get: { form.chosen[setting.id] ?? setting.current },
                                                                                     set: { form.chosen[setting.id] = $0 })) {
                                                ForEach(setting.choices) { Text($0.title).tag($0.id) }
                                            }
                                            .labelsHidden()
                                            .fixedSize()
                                            .disabled(!canChange)
                                            .accessibilityLabel(setting.title)
                                            if let note = setting.note, form.chosen[setting.id].map({ $0 != setting.current }) == true {
                                                Text(note).font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                                            } else if let help = setting.help {
                                                Text(help).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 330)
            } else if let error = form.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.db(12)).foregroundStyle(Theme.warning)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
    }
}

/// A statistic’s Properties sheet’s state.
@Observable
final class RelationalStatisticsPropertiesForm {
    let name: String
    var details: RelationalStatisticDetails?
    var error: String?

    init(name: String) {
        self.name = name
    }
}

/// A statistic’s Properties sheet: what it is, when it was updated and how many rows it read, its histogram and its
/// density, with Update Statistics… and (for one made by someone) Drop.
struct RelationalStatisticsPropertiesView: View {
    @Bindable var form: RelationalStatisticsPropertiesForm
    let canChange: Bool
    let update: () -> Void
    let drop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Statistics “\(form.name)”").font(.db(15, .bold))
                if let statistic = form.details?.statistic {
                    Text("Made by: \(statistic.origin.rawValue.lowercased()) · \(statistic.columns.joined(separator: ", "))").font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            Group {
                if let details = form.details {
                    content(details)
                } else if let error = form.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.db(12)).foregroundStyle(Theme.warning).padding(18)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            Divider()
            HStack {
                if form.details?.statistic.origin == .user {
                    Button("Drop Statistics…", role: .destructive) { drop() }.disabled(!canChange)
                }
                Spacer()
                Button("Update Statistics…") { update() }.disabled(!canChange || form.details == nil)
                Button("Close") { RelationalStructureForms.close() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 640)
    }

    private func content(_ details: RelationalStatisticDetails) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                RelationalStructureFactsList(facts: facts(details.statistic), settings: [], canChange: false) { _, _ in }
                if !details.histogram.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Histogram").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                        Chart {
                            ForEach(Array(details.histogram.enumerated()), id: \.offset) { place, step in
                                BarMark(x: .value("Step", String(place + 1)), y: .value("Rows", step.rangeRows))
                                    .foregroundStyle(by: .value("Rows", "Between keys"))
                                BarMark(x: .value("Step", String(place + 1)), y: .value("Rows", step.equalRows))
                                    .foregroundStyle(by: .value("Rows", "Equal to the key"))
                            }
                        }
                        .chartForegroundStyleScale(["Between keys": Theme.accent.opacity(0.45), "Equal to the key": Theme.accent])
                        .chartXAxisLabel("Step")
                        .chartYAxisLabel("Rows")
                        .frame(height: 170)
                        .accessibilityLabel("Histogram of \(details.histogram.count) steps")
                        Table(Array(details.histogram.enumerated()).map { HistogramRow(step: $0.offset + 1, value: $0.element) }) {
                            TableColumn("Step") { row in Text("\(row.step)").monospacedDigit() }.width(40)
                            TableColumn("Up to Key") { row in Text(row.value.rangeHighKey ?? "NULL").font(.code(11.5)).lineLimit(1) }.width(min: 90, ideal: 140)
                            TableColumn("Rows Equal") { row in Text(row.value.equalRows.formatted()).monospacedDigit() }.width(min: 70, ideal: 90)
                            TableColumn("Rows Between") { row in Text(row.value.rangeRows.formatted()).monospacedDigit() }.width(min: 70, ideal: 100)
                            TableColumn("Distinct Between") { row in Text(row.value.distinctRangeRows.formatted()).monospacedDigit() }.width(min: 70, ideal: 110)
                        }
                        .font(.db(11.5))
                        .frame(height: 160)
                    }
                }
                if !details.density.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Density").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                        ForEach(Array(details.density.enumerated()), id: \.offset) { _, density in
                            HStack(spacing: 10) {
                                Text(density.columns).font(.code(11.5)).frame(width: 240, alignment: .leading)
                                Text(density.density.map { "1 in \(Int((1 / max($0, 1e-12)).rounded()).formatted()) rows alike" } ?? "—")
                                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
                if let note = details.note {
                    Label(note, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
        .frame(height: 420)
    }

    private func facts(_ statistic: RelationalStatisticInfo) -> [RelationalStructureFact] {
        var facts = [RelationalStructureFact(group: "Statistics", title: "Columns", value: statistic.columns.joined(separator: ", ")),
                     RelationalStructureFact(group: "Statistics", title: "Made by", value: statistic.origin.rawValue)]
        if let filter = statistic.filter { facts.append(RelationalStructureFact(group: "Statistics", title: "Only rows where", value: filter)) }
        facts.append(RelationalStructureFact(group: "Statistics", title: "Last updated", value: statistic.lastUpdated ?? "Never"))
        if let sampled = statistic.sampledText { facts.append(RelationalStructureFact(group: "Statistics", title: "Rows read", value: sampled)) }
        if let steps = statistic.steps { facts.append(RelationalStructureFact(group: "Statistics", title: "Histogram steps", value: steps.formatted())) }
        if let changes = statistic.modifications {
            facts.append(RelationalStructureFact(group: "Statistics", title: "Changes since", value: changes.formatted(),
                                                 help: "Changes to the leading column since the statistics were last updated."))
        }
        if statistic.noRecompute { facts.append(RelationalStructureFact(group: "Statistics", title: "Updates", value: "Kept as they are")) }
        if statistic.isIncremental { facts.append(RelationalStructureFact(group: "Statistics", title: "Kept", value: "Per partition")) }
        return facts
    }

    struct HistogramRow: Identifiable {
        let step: Int
        let value: RelationalHistogramStep
        var id: Int { step }
    }
}

// MARK: Showing them

extension RelationalStructureModel {
    /// Rebuild Table…: the column order, then the review of the rebuild.
    func showRebuildSheet() {
        guard canChange else { return }
        let form = RelationalRebuildForm(columns: liveColumns.map(\.name))
        let pending = edits.count
        RelationalStructureForms.present("Rebuild Table", form: form, over: hostWindow) {
            RelationalRebuildSheetView(form: form, tableName: object.displayName, pending: pending) { [weak self] in
                guard let self else { return }
                let reviewed = edits + form.moves
                RelationalStructureForms.close()
                review(reviewed, includesPending: true)
            }
        }
    }

    /// New Statistics…: a sheet that makes statistics on the table at once.
    func showStatisticsForm() {
        guard canRunChanges, let kind = structureKind, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let taken = Set((statistics?.map(\.name) ?? []).map { $0.lowercased() } + (details?.indexes.map { $0.name.lowercased() } ?? []))
        let form = RelationalStatisticsForm(table: object, columns: liveColumns.filter { $0.original != nil }.map(\.name), takenNames: taken)
        let flow = RelationalFormFlow()
        let object = object
        flow.makeChange = { [weak self] in
            guard let self, form.problem == nil else { return nil }
            let change = kind.change(kind.statisticsStatements(.create(form.draft), on: object), database: object.database)
            let state = RelationalChangeState(title: "New Statistics", message: "", actionTitle: "Create Statistics", connection: runner, change: change)
            let name = form.draft.name
            state.onDone = { [weak self] in self?.changed("Made the statistics “\(name)”.") }
            return state
        }
        RelationalFormFlow.present("New Statistics", over: hostWindow, flow: flow, form: form) {
            RelationalStatisticsFormView(form: form, flow: flow, syntax: kind.dialect, script: { draft in
                kind.change(kind.statisticsStatements(.create(draft), on: object), database: object.database).script
            }, tableName: object.displayName)
        }
    }

    /// Update Statistics…: one statistic, or all of the table’s (nil).
    func showUpdateStatistics(_ name: String?) {
        guard canRunChanges, let kind = structureKind, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = RelationalUpdateStatisticsForm(name: name)
        let flow = RelationalFormFlow()
        let object = object
        flow.makeChange = { [weak self] in
            guard let self, form.problem == nil else { return nil }
            let change = kind.change(kind.statisticsStatements(.update(name, form.samplingValue), on: object), database: object.database)
            let state = RelationalChangeState(title: "Update Statistics", message: "", actionTitle: "Update Statistics", connection: runner, change: change)
            state.onDone = { [weak self] in self?.changed(name.map { "Updated the statistics “\($0)”." } ?? "Updated the table’s statistics.") }
            return state
        }
        RelationalFormFlow.present("Update Statistics", over: hostWindow, flow: flow, form: form) {
            RelationalUpdateStatisticsView(form: form, flow: flow, syntax: kind.dialect, script: { sampling in
                kind.change(kind.statisticsStatements(.update(name, sampling), on: object), database: object.database).script
            }, tableName: object.displayName)
        }
    }

    /// A statistic’s Properties sheet.
    func showStatisticsProperties(_ name: String) {
        guard let kind = structureKind, let session = connection.session else { return }
        let form = RelationalStatisticsPropertiesForm(name: name)
        let object = object
        Task {
            do {
                form.details = try await kind.statistic(name, of: object, session: session)
            } catch {
                form.error = OpenConnection.message(error)
            }
        }
        RelationalStructureForms.present("Statistics", form: form, over: hostWindow) {
            RelationalStatisticsPropertiesView(form: form, canChange: canRunChanges, update: { [weak self] in
                RelationalStructureForms.close()
                self?.showUpdateStatistics(name)
            }, drop: { [weak self] in
                RelationalStructureForms.close()
                self?.dropStatistics(name)
            })
        }
    }

    /// An index’s Properties sheet: its facts, and settings that change at once through the sheet’s SQL.
    func showIndexProperties(_ name: String) {
        guard let details, let index = details.indexes.first(where: { $0.name == name }), let kind = structureKind, let session = connection.session,
              let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = RelationalIndexPropertiesForm(index: index)
        let flow = RelationalFormFlow()
        let object = object
        Task {
            do {
                form.settings = try await kind.indexSettings(index, of: details, session: session)
            } catch {
                form.error = OpenConnection.message(error)
            }
        }
        flow.makeChange = { [weak self] in
            guard let self, form.problem == nil else { return nil }
            let change = kind.change(form.statements, together: !form.runsAlone, database: object.database)
            let described = form.changes.map { "• \($0.setting.title): \($0.setting.currentChoice?.title ?? $0.setting.current) → \($0.choice.title)" }
            let state = RelationalChangeState(title: "Change the index “\(name)”?", message: described.joined(separator: "\n"), actionTitle: "Apply Changes",
                                              connection: runner, change: change, notes: form.changes.compactMap(\.setting.note))
            state.onDone = { [weak self] in self?.changed("Changed the index “\(name)”.") }
            return state
        }
        RelationalFormFlow.present("Index Properties", over: hostWindow, flow: flow, form: form) {
            RelationalIndexPropertiesView(form: form, flow: flow, syntax: kind.dialect, script: { statements, together in
                kind.change(statements, together: together, database: object.database).script
            }, canChange: canRunChanges)
        }
    }
}
