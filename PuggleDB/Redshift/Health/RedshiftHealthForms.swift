import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: VACUUM

/// The Vacuum sheet's choices: the kind, the threshold, BOOST and FORCE, with the vacuums running now (read as the
/// sheet opens) so the review can say so.
@Observable
final class RedshiftHealthVacuumForm {
    /// The table or materialized view; nil vacuums every table in the database.
    let table: RelationalObjectRef?
    /// SVV_TABLE_INFO's row for it, when Table Health has read it.
    let tableInfo: RedshiftHealthTable?
    /// It's a materialized view, which takes FULL, SORT ONLY and DELETE ONLY.
    let isMaterializedView: Bool
    var kind: RedshiftHealthVacuumKind
    var usesThreshold = false
    var threshold = RedshiftHealthVacuum.defaultThresholdPercent
    var boost = false
    var force = false
    /// The vacuums running now; nil until read.
    private(set) var running: [RedshiftHealthRunningVacuum]?
    /// Why they couldn't be read.
    private(set) var runningProblem: String?

    init(table: RelationalObjectRef?, tableInfo: RedshiftHealthTable?, isMaterializedView: Bool = false, kind: RedshiftHealthVacuumKind) {
        self.table = table
        self.tableInfo = tableInfo
        self.isMaterializedView = isMaterializedView
        self.kind = isMaterializedView && kind.needsTable ? .full : kind
    }

    /// The kinds it may choose from: all but REINDEX and RECLUSTER for a materialized view.
    var kinds: [RedshiftHealthVacuumKind] {
        isMaterializedView ? RedshiftHealthVacuumKind.allCases.filter { !$0.needsTable } : RedshiftHealthVacuumKind.allCases
    }

    /// The options as chosen, without those the kind doesn't take or that need a table.
    var options: RedshiftHealthVacuumOptions {
        let hasTable = table != nil
        return RedshiftHealthVacuumOptions(kind: kind, table: table, thresholdPercent: usesThreshold && kind.takesThreshold && hasTable ? threshold : nil,
                                           boost: boost && kind.takesBoost && hasTable, force: force && kind.takesForce && hasTable,
                                           isMaterializedView: isMaterializedView)
    }

    /// What keeps Review SQL… from going on.
    func problem(isReadOnly: Bool) -> String? {
        if let problem = RedshiftHealthVacuum.problems(options, table: tableInfo, isReadOnly: isReadOnly).first { return problem }
        return running == nil && runningProblem == nil ? "Looking for vacuums running now…" : nil
    }

    /// Reads the vacuums running now, the cheapest way that sees them.
    func readRunning(on connection: RelationalOpenConnection, database: String, deployment: RedshiftDeployment, isSuperuser: Bool) async {
        guard let session = connection.redshiftSession else {
            running = []
            return
        }
        do {
            running = try await RedshiftHealthVacuum.running(deployment: deployment, isSuperuser: isSuperuser, in: database, on: session)
        } catch {
            connection.noteFailure(error)
            runningProblem = OpenConnection.message(error)
            running = []
        }
    }
}

struct RedshiftHealthVacuumSheet: View {
    let model: RedshiftHealthModel
    @Bindable var form: RedshiftHealthVacuumForm
    @Bindable var flow: RelationalFormFlow

    var body: some View {
        RelationalFormSheet(title: "Vacuum", subtitle: form.table == nil ? "Every table in \(model.database) that needs it, one after another."
                                : model.target(form.table), flow: flow, syntax: model.syntax,
                            problem: form.problem(isReadOnly: model.connection.isReadOnly)) {
            Picker("Kind", selection: $form.kind) {
                ForEach(form.kinds) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.radioGroup)
            .accessibilityLabel("Kind of vacuum")
            Text(form.kind.summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Toggle("Stop at a threshold:", isOn: $form.usesThreshold)
                    TextField("", value: $form.threshold, format: .number).frame(width: 48).disabled(!form.usesThreshold)
                        .accessibilityLabel("Threshold percent")
                    Text("percent sorted, or not deleted").foregroundStyle(Theme.textSecondary)
                }
                .disabled(!form.kind.takesThreshold || form.table == nil)
                .help("TO n PERCENT: VACUUM skips sorting a table at least this sorted, and stops reclaiming once this share of its rows isn’t deleted")
                Toggle("BOOST: use more of the cluster to finish sooner, blocking deletes and updates on the table meanwhile", isOn: $form.boost)
                    .disabled(!form.kind.takesBoost || form.table == nil)
                Toggle("FORCE: reclaim every deleted row, even ones materialized views on the table haven’t caught up with", isOn: $form.force)
                    .disabled(!form.kind.takesForce || form.table == nil)
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            running
        }
    }

    @ViewBuilder private var running: some View {
        if let running = form.running {
            if running.isEmpty {
                Label(form.runningProblem.map { "PuggleDB couldn’t see whether another VACUUM is running: \($0)" } ?? "No other VACUUM is running now.",
                      systemImage: "checkmark.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            } else {
                Label("Another VACUUM is running now: " + running.map(Self.describe).joined(separator: "; ") + ".", systemImage: "exclamationmark.triangle.fill")
                    .font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Looking for vacuums running now…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    static func describe(_ vacuum: RedshiftHealthRunningVacuum) -> String {
        let table = vacuum.table.isEmpty ? "a table" : vacuum.table
        let left = vacuum.timeRemaining.map { ", about \($0) left" } ?? ""
        return vacuum.status.isEmpty ? table : "\(table) (\(vacuum.status)\(left))"
    }
}

// MARK: ANALYZE

/// The Analyze sheet's choices: which columns, whether to analyze even a table that has hardly changed, and VERBOSE.
@Observable
final class RedshiftHealthAnalyzeForm {
    enum Columns: String, CaseIterable, Identifiable {
        case all, predicate, chosen

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: "All columns"
            case .predicate: "Predicate columns: those queries filter, join or group on, and the keys"
            case .chosen: "These columns:"
            }
        }
    }

    let table: RelationalObjectRef?
    let tableInfo: RedshiftHealthTable?
    let isMaterializedView: Bool
    var columnsChoice = Columns.all
    var chosen: Set<String> = []
    /// The table's columns, read when they're first wanted.
    private(set) var columns: [RedshiftHealthColumn]?
    private(set) var columnsProblem: String?
    /// Analyzes even a table few of whose rows changed (`analyze_threshold_percent` 0).
    var analyzeAll = false
    var verbose = true

    init(table: RelationalObjectRef?, tableInfo: RedshiftHealthTable?, isMaterializedView: Bool) {
        self.table = table
        self.tableInfo = tableInfo
        self.isMaterializedView = isMaterializedView
    }

    var options: RedshiftHealthAnalyzeOptions {
        let columns: RedshiftHealthAnalyzeColumns = switch columnsChoice {
        case .all: .all
        case .predicate: .predicate
        case .chosen: .chosen((self.columns ?? []).map(\.name).filter(chosen.contains))
        }
        return RedshiftHealthAnalyzeOptions(table: table, columns: columns, verbose: verbose, thresholdPercent: analyzeAll ? 0 : nil,
                                            isMaterializedView: isMaterializedView)
    }

    func problem(isReadOnly: Bool) -> String? {
        RedshiftHealthAnalyze.problems(options, isReadOnly: isReadOnly).first
    }

    /// Reads the table's columns, once.
    func readColumns(on connection: RelationalOpenConnection) async {
        guard columns == nil, let table, let session = connection.redshiftSession else { return }
        do {
            columns = try await RedshiftHealthCompression.columns(of: table, on: session)
        } catch {
            connection.noteFailure(error)
            columnsProblem = OpenConnection.message(error)
        }
    }
}

struct RedshiftHealthAnalyzeSheet: View {
    let model: RedshiftHealthModel
    @Bindable var form: RedshiftHealthAnalyzeForm
    @Bindable var flow: RelationalFormFlow

    var body: some View {
        RelationalFormSheet(title: "Analyze", subtitle: form.table == nil ? "Every table in \(model.database) that needs it, and the system catalog’s."
                                : model.target(form.table), flow: flow, syntax: model.syntax,
                            problem: form.problem(isReadOnly: model.connection.isReadOnly)) {
            Picker("Columns", selection: $form.columnsChoice) {
                ForEach(RedshiftHealthAnalyzeForm.Columns.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.radioGroup)
            .accessibilityLabel("Columns to analyze")
            .onChange(of: form.columnsChoice) {
                if form.columnsChoice == .chosen { Task { await form.readColumns(on: model.connection) } }
            }
            if form.columnsChoice == .chosen {
                RedshiftHealthColumnChooser(columns: form.columns, problem: form.columnsProblem, chosen: $form.chosen)
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Analyze even if few rows changed since the last ANALYZE (threshold 0)", isOn: $form.analyzeAll)
                    .help("Redshift skips a table fewer than 10% of whose rows changed, and says ANALYZE SKIP")
                Toggle("VERBOSE: Redshift reports each table as it goes", isOn: $form.verbose)
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
        }
    }
}

// MARK: ANALYZE COMPRESSION

/// The Analyze Compression sheet's choices: the columns and the sample's size.
@Observable
final class RedshiftHealthCompressionForm {
    let table: RelationalObjectRef?
    let tableInfo: RedshiftHealthTable?
    let isMaterializedView: Bool
    var allColumns = true
    var chosen: Set<String> = []
    private(set) var columns: [RedshiftHealthColumn]?
    private(set) var columnsProblem: String?
    var usesSampleRows = false
    var sampleRows = 1_000_000

    init(table: RelationalObjectRef?, tableInfo: RedshiftHealthTable?, isMaterializedView: Bool) {
        self.table = table
        self.tableInfo = tableInfo
        self.isMaterializedView = isMaterializedView
    }

    var options: RedshiftHealthCompressionOptions {
        RedshiftHealthCompressionOptions(table: table, columns: allColumns || table == nil ? [] : (columns ?? []).map(\.name).filter(chosen.contains),
                                         sampleRows: usesSampleRows && table != nil ? sampleRows : nil, isMaterializedView: isMaterializedView)
    }

    func problem(isReadOnly: Bool) -> String? {
        if let problem = RedshiftHealthCompression.problems(options, isReadOnly: isReadOnly).first { return problem }
        if !allColumns, table != nil, options.columns.isEmpty { return "Choose at least one column." }
        return nil
    }

    func readColumns(on connection: RelationalOpenConnection) async {
        guard columns == nil, let table, let session = connection.redshiftSession else { return }
        do {
            columns = try await RedshiftHealthCompression.columns(of: table, on: session)
        } catch {
            connection.noteFailure(error)
            columnsProblem = OpenConnection.message(error)
        }
    }
}

struct RedshiftHealthCompressionSheet: View {
    let model: RedshiftHealthModel
    @Bindable var form: RedshiftHealthCompressionForm
    @Bindable var flow: RelationalFormFlow

    var body: some View {
        RelationalFormSheet(title: "Analyze Compression", subtitle: form.table == nil ? "Every table in \(model.database), one after another."
                                : model.target(form.table), flow: flow, syntax: model.syntax,
                            problem: form.problem(isReadOnly: model.connection.isReadOnly)) {
            Label("ANALYZE COMPRESSION locks \(form.table == nil ? "each table" : "the table") exclusively while it samples it: no other session can "
                  + "read or write it until it’s done.", systemImage: "lock.fill")
                .font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            if form.table != nil {
                Toggle("Every column", isOn: $form.allColumns)
                    .toggleStyle(.checkbox).font(.db(12))
                    .onChange(of: form.allColumns) {
                        if !form.allColumns { Task { await form.readColumns(on: model.connection) } }
                    }
                if !form.allColumns {
                    RedshiftHealthColumnChooser(columns: form.columns, problem: form.columnsProblem, chosen: $form.chosen)
                }
                HStack(spacing: 6) {
                    Toggle("Sample", isOn: $form.usesSampleRows).toggleStyle(.checkbox)
                    TextField("", value: $form.sampleRows, format: .number).frame(width: 110).disabled(!form.usesSampleRows)
                        .accessibilityLabel("Rows to sample")
                    Text("rows across the slices (COMPROWS)").foregroundStyle(Theme.textSecondary)
                }
                .font(.db(12))
                .help("Without COMPROWS, Redshift samples 100,000 rows on each slice")
            }
            Text("It only suggests encodings; it changes nothing. Apply them from Tables once it’s done.")
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A list of a table's columns to tick, read when it's first shown.
struct RedshiftHealthColumnChooser: View {
    let columns: [RedshiftHealthColumn]?
    let problem: String?
    @Binding var chosen: Set<String>

    var body: some View {
        if let problem {
            Label(problem, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
        } else if let columns {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(columns) { column in
                        Toggle(isOn: Binding(get: { chosen.contains(column.name) }, set: { isOn in
                            if isOn { chosen.insert(column.name) } else { chosen.remove(column.name) }
                        })) {
                            HStack(spacing: 6) {
                                Text(column.name).font(.code(12))
                                Text(column.dataType).font(.db(11)).foregroundStyle(Theme.textTertiary)
                                if column.isInSortKey { RedshiftHealthTag(text: "Sort key") }
                                if column.isDistributionKey { RedshiftHealthTag(text: "Dist key") }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(height: min(CGFloat(columns.count) * 22 + 16, 170))
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Reading the columns…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// A small word beside a name: "Sort key", "Auto".
struct RedshiftHealthTag: View {
    let text: String
    var color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(.db(10, .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
            .fixedSize()
    }
}

// MARK: Showing them

extension RedshiftHealthModel {
    /// The connection's SQL, for coloring the sheets.
    var syntax: any RelationalSyntax { connection.dialect ?? RedshiftDialect() }

    /// The Vacuum sheet for a table or materialized view (nil for the whole database), its kind the one the table's
    /// problems call for unless `kind` says.
    @discardableResult
    func showVacuum(for table: RelationalObjectRef?, isMaterializedView: Bool = false, kind: RedshiftHealthVacuumKind? = nil) -> RedshiftHealthVacuumForm {
        let info = isMaterializedView ? nil : tableInfo(for: table)
        let suggested = info?.problems.lazy.compactMap { problem -> RedshiftHealthVacuumKind? in
            if case .vacuum(let kind)? = problem.fix { return kind }
            return nil
        }.first
        let form = RedshiftHealthVacuumForm(table: table, tableInfo: info, isMaterializedView: isMaterializedView, kind: kind ?? suggested ?? .full)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let self, let form else { return nil }
            let options = form.options
            let change = RedshiftHealthVacuum.change(options, table: form.tableInfo, running: form.running ?? [], deployment: deployment,
                                                     dialect: connection.dialect as? RedshiftDialect ?? RedshiftDialect())
            return review(change, title: "Vacuum \(target(table))", message: options.kind.summary, action: "Run VACUUM", work: .vacuum(options),
                          jobTitle: "VACUUM \(options.kind.rawValue) \(target(table))")
        }
        RelationalFormFlow.present("Vacuum", over: hostWindow, flow: flow, form: form) {
            RedshiftHealthVacuumSheet(model: self, form: form, flow: flow)
        }
        let (connection, database, deployment) = (connection, database, deployment)
        Task { [weak self] in
            await self?.readAccess()
            await form.readRunning(on: connection, database: database, deployment: deployment, isSuperuser: self?.access?.isSuperuser ?? false)
        }
        return form
    }

    /// The Analyze sheet for a table or materialized view (nil for the whole database).
    @discardableResult
    func showAnalyze(for table: RelationalObjectRef?, isMaterializedView: Bool = false) -> RedshiftHealthAnalyzeForm {
        let form = RedshiftHealthAnalyzeForm(table: table, tableInfo: tableInfo(for: table), isMaterializedView: isMaterializedView)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let self, let form else { return nil }
            let options = form.options
            let change = RedshiftHealthAnalyze.change(options, table: form.tableInfo, deployment: deployment,
                                                      dialect: connection.dialect as? RedshiftDialect ?? RedshiftDialect())
            return review(change, title: "Analyze \(target(table))", message: "ANALYZE updates the statistics the planner uses for \(target(table)).",
                          action: "Run ANALYZE", work: .analyze(options), jobTitle: "ANALYZE \(target(table))")
        }
        RelationalFormFlow.present("Analyze", over: hostWindow, flow: flow, form: form) {
            RedshiftHealthAnalyzeSheet(model: self, form: form, flow: flow)
        }
        return form
    }

    /// The Analyze Compression sheet for a table (nil for the whole database).
    @discardableResult
    func showCompression(for table: RelationalObjectRef?, isMaterializedView: Bool = false) -> RedshiftHealthCompressionForm {
        let form = RedshiftHealthCompressionForm(table: table, tableInfo: tableInfo(for: table), isMaterializedView: isMaterializedView)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak self, weak form] in
            guard let self, let form else { return nil }
            let options = form.options
            let change = RedshiftHealthCompression.change(options, table: form.tableInfo, deployment: deployment,
                                                          dialect: connection.dialect as? RedshiftDialect ?? RedshiftDialect())
            return review(change, title: "Analyze Compression of \(target(table))",
                          message: "ANALYZE COMPRESSION suggests an encoding for each column of \(target(table)), with the space it would save.",
                          action: "Run ANALYZE COMPRESSION", work: .compression(options), jobTitle: "ANALYZE COMPRESSION \(target(table))")
        }
        RelationalFormFlow.present("Analyze Compression", over: hostWindow, flow: flow, form: form) {
            RedshiftHealthCompressionSheet(model: self, form: form, flow: flow)
        }
        return form
    }

    /// Apply…: Redshift's statement for a recommendation, shown for review.
    @discardableResult
    func applyRecommendation(_ row: RedshiftHealthRecommendationRow) -> RelationalChangeState? {
        if let refusal = changeRefusal {
            tell("Can’t Apply the Recommendation", refusal, over: hostWindow)
            return nil
        }
        let mates = RedshiftHealthRecommendations.groupMates(of: row.recommendation, in: recommendations ?? [])
        do {
            let change = try RedshiftHealthRecommendations.change(applying: row.recommendation, groupSize: mates.count + 1, table: row.table,
                                                                  writer: alterWriter)
            let kind = row.kindTitle.lowercased()
            let state = review(change, title: "Apply the \(kind) recommendation for \(row.tableTitle)", message: row.changeText, action: "Apply",
                               work: .alter(table: row.table?.object ?? row.recommendation.table,
                                            done: "Applied the \(kind) recommendation to \(row.tableTitle)."),
                               jobTitle: "Applying the \(kind) recommendation to \(row.tableTitle)")
            state?.present(over: hostWindow)
            return state
        } catch {
            tell("Can’t Apply the Recommendation", OpenConnection.message(error), over: hostWindow)
            return nil
        }
    }

    /// Why ANALYZE COMPRESSION's suggestions for a table can't be applied from here; nil when they can.
    func encodingsRefusal(for table: RedshiftHealthTable) -> String? {
        if let refusal = changeRefusal { return refusal }
        if alterWriter == nil {
            return "This build of PuggleDB can’t change encodings in place. Copy the suggestions, and run ALTER TABLE … ALTER COLUMN … ENCODE in a "
                + "console."
        }
        guard let finding = compressionFinding(for: table) else { return "Run Analyze Compression… first: Apply Encodings applies its suggestions." }
        if table.sortKey.isInterleaved { return "Redshift can’t change the encodings of a table with an interleaved sort key in place." }
        if !finding.suggestions.contains(where: \.isEncoding) { return "Redshift suggested no encodings for it." }
        return nil
    }

    /// Apply Encodings…: the table's columns are read, and the ALTERs that give them ANALYZE COMPRESSION's suggestions
    /// shown for review, a column each to leave out.
    func applyEncodings(for table: RedshiftHealthTable) async -> RelationalChangeState? {
        if let refusal = encodingsRefusal(for: table) {
            tell("Can’t Apply the Encodings", refusal, over: hostWindow)
            return nil
        }
        guard let finding = compressionFinding(for: table), let writer = alterWriter, let session = connection.redshiftSession else { return nil }
        do {
            let columns = try await RedshiftHealthCompression.columns(of: table.object, on: session)
            let change = try RedshiftHealthCompression.change(applying: finding.suggestions, to: table.object, columns: columns, tableInfo: table,
                                                              writer: writer)
            let plan = RedshiftHealthCompression.plan(finding.suggestions, columns: columns)
            let options = plan.changes.compactMap { alteration -> RelationalChangeOption? in
                guard case .encoding(let column, let encoding) = alteration else { return nil }
                let current = columns.first { $0.name == column }?.encodingName ?? "RAW"
                let saving = finding.suggestions.first { $0.column == column }?.reductionPercent
                return RelationalChangeOption(id: column, title: "\(column): \(current) → \(encoding)",
                                              help: saving.map { "Saves about \(RedshiftHealthText.percent($0)) of its space" }, isOn: true)
            }
            let make: ([String: Bool]) -> RedshiftHealthChange? = { chosen in
                let picked = finding.suggestions.filter { chosen[$0.column] == true }
                return try? RedshiftHealthCompression.change(applying: picked, to: table.object, columns: columns, tableInfo: table, writer: writer)
            }
            let state = review(change, title: "Apply New Encodings to \(table.healthTitle)",
                               message: "The encodings ANALYZE COMPRESSION suggested, changed in place. Untick a column to leave it as it is.",
                               action: "Apply", work: .alter(table: table.object, done: "Applied the new encodings to \(table.healthTitle)."),
                               jobTitle: "Changing the encodings of \(table.healthTitle)", options: options, make: make)
            state?.present(over: hostWindow)
            return state
        } catch {
            connection.noteFailure(error)
            tell("Can’t Apply the Encodings", OpenConnection.message(error), over: hostWindow)
            return nil
        }
    }

    /// Copies ANALYZE COMPRESSION's suggestions for a table, a line each.
    func copySuggestions(_ finding: RedshiftHealthCompressionFinding) {
        let lines = finding.suggestions.map { suggestion in
            "\(suggestion.column)\t\(suggestion.encoding)\t" + (suggestion.reductionPercent.map { RedshiftHealthText.percent($0) } ?? "")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}
