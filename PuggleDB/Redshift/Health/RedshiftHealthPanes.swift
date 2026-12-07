import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Recommendations

/// The Recommendations pane: SVV_ALTER_TABLE_RECOMMENDATIONS, with the selected one's reason, whether Redshift applies
/// it on its own, Redshift's statement and Apply….
struct RedshiftHealthRecommendationsPane: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search tables", width: 170)
                Spacer(minLength: 0)
                let selected = model.selectedRecommendation
                BarButton(title: "Apply…", symbol: "wand.and.stars",
                          help: model.changeRefusal ?? (selected == nil ? "Select a recommendation" : "Review Redshift’s statement, then run it"),
                          isDisabled: selected == nil || model.changeRefusal != nil) {
                    if let selected { model.applyRecommendation(selected) }
                }
            }
            Divider()
            VSplitView {
                list.frame(minHeight: 110, idealHeight: 220)
                detail.frame(minHeight: 110, idealHeight: 220)
            }
            Divider()
            RelationalStatusBar {
                if model.loading.contains(.recommendations) { ProgressView().controlSize(.small) }
                if let recommendations = model.recommendations {
                    Text(RedshiftHealthFormat.count(recommendations.count, "recommendation"))
                }
                Spacer()
                if let read = model.readAt[.recommendations] {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var list: some View {
        Table(model.shownRecommendations, selection: $model.recommendationSelection, sortOrder: $model.recommendationSort) {
            TableColumn("Table", value: \.tableTitle) { row in Text(row.tableTitle).font(.code(12)).lineLimit(1) }
                .width(min: 100, ideal: 170)
            TableColumn("Change", value: \.changeText) { row in Text(row.changeText).lineLimit(1).help(row.recommendation.ddl) }
                .width(min: 140, ideal: 300)
            TableColumn("Kind", value: \.kindTitle) { row in Text(row.kindTitle) }
                .width(min: 60, ideal: 90, max: 120)
            TableColumn("Redshift Applies It", value: \.automaticTitle) { row in
                Text(row.automaticTitle).foregroundStyle(row.recommendation.isAutoEligible ? Theme.textPrimary : Theme.textSecondary)
                    .help(row.recommendation.automaticSentence)
            }
            .width(min: 60, ideal: 110, max: 140)
            TableColumn("Group", value: \.groupRank) { row in
                Text(row.recommendation.groupID > 0 ? String(row.recommendation.groupID) : "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 50, max: 70)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1, let row = model.recommendationRows.first(where: { ids.contains($0.id) }) {
                Button("Apply…") { model.applyRecommendation(row) }.disabled(model.changeRefusal != nil)
                Button("Copy Statement") { copy(row.recommendation.ddl) }
            }
        } primaryAction: { ids in
            if ids.count == 1, let row = model.recommendationRows.first(where: { ids.contains($0.id) }), model.changeRefusal == nil {
                model.applyRecommendation(row)
            }
        }
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.recommendations == nil && model.problems[.recommendations] == nil,
                                      isEmpty: model.shownRecommendations.isEmpty, symbol: "lightbulb",
                                      title: model.search.isEmpty ? "No Recommendations" : "No Recommendations Match",
                                      message: model.search.isEmpty ? "Redshift’s Advisor recommends no change to \(model.database)’s tables now. It "
                                          + "studies the workload over days, and recommends a change when it finds one worth making."
                                          : "No recommendation’s table matches.")
        }
    }

    @ViewBuilder private var detail: some View {
        if let row = model.selectedRecommendation {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "lightbulb").foregroundStyle(Theme.accent)
                        Text(row.changeText).font(.db(13, .semibold)).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Apply…") { model.applyRecommendation(row) }.disabled(model.changeRefusal != nil)
                    }
                    Text(row.recommendation.reason).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                    Text(row.recommendation.automaticSentence).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    let mates = RedshiftHealthRecommendations.groupMates(of: row.recommendation, in: model.recommendations ?? [])
                    if !mates.isEmpty {
                        Text("Redshift’s Advisor says to apply it with the \(mates.count == 1 ? "other recommendation" : "\(mates.count) others") in group "
                             + "\(row.recommendation.groupID), for the full benefit.")
                            .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Text("Redshift’s statement").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Copy") { copy(row.recommendation.ddl) }.buttonStyle(.borderless).font(.db(11))
                    }
                    RelationalSQLText(text: row.recommendation.ddl, syntax: model.syntax, showsLineNumbers: false, wraps: true, fontSize: 12,
                                      accessibilityLabel: "Redshift’s statement")
                        .frame(height: min(max(RelationalSQLText.height(of: row.recommendation.ddl, width: 520), 40), 160))
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.canvas)
        } else {
            EmptyStateView(symbol: "lightbulb", title: "Select a Recommendation",
                           message: "Why Redshift recommends it, whether it applies it on its own, and its statement show here.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.canvas)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: Vacuum

/// The Vacuum pane: SYS_VACUUM_HISTORY, with SVV_VACUUM_SUMMARY and one table's STL_VACUUM rows on a provisioned
/// cluster, and the vacuums running now.
struct RedshiftHealthVacuumPane: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                if !model.isServerless {
                    Picker("List", selection: $model.vacuumList) {
                        ForEach(RedshiftHealthModel.VacuumList.allCases) { list in
                            Text(list.title).tag(list)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                if model.vacuumList != .events || model.isServerless {
                    RelationalSearchField(text: $model.search, placeholder: "Search tables", width: 170)
                }
                Spacer(minLength: 0)
                let target = vacuumTarget
                BarButton(title: "Vacuum…", symbol: "wind", help: model.changeRefusal ?? "VACUUM \(model.target(target))",
                          isDisabled: model.changeRefusal != nil) { model.showVacuum(for: target) }
            }
            Divider()
            let running = model.runningVacuums
            if !running.isEmpty {
                RedshiftHealthInfoBar(text: "Running now: " + running.map(RedshiftHealthVacuumSheet.describe).joined(separator: "; ") + ".",
                                      symbol: "wind")
                Divider()
            }
            switch model.isServerless ? .history : model.vacuumList {
            case .history: history
            case .summary: summary
            case .events: events
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading(.vacuum) { ProgressView().controlSize(.small) }
                if let record = model.selectedVacuum, model.vacuumList == .history || model.isServerless {
                    Text("\(record.tableTitle): \(record.sentence)").lineLimit(1).help(record.sentence)
                } else if let history = model.vacuumHistory {
                    Text(RedshiftHealthFormat.count(history.count, "vacuum"))
                }
                Spacer()
                if let read = model.readAt[.vacuumHistory] {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    /// What Vacuum… works on: the table of the vacuum selected in History, else the table selected in Tables, else the
    /// whole database.
    private var vacuumTarget: RelationalObjectRef? {
        if let record = model.selectedVacuum, !record.table.isEmpty {
            return RelationalObjectRef(database: model.database, schema: record.schema, name: record.table)
        }
        return model.selectedTable?.object
    }

    private var history: some View {
        Table(model.shownVacuumHistory, selection: $model.vacuumSelection, sortOrder: $model.vacuumSort) {
            TableColumn("Table", value: \.tableTitle) { record in Text(record.tableTitle).font(.code(12)).lineLimit(1) }
                .width(min: 100, ideal: 170)
            TableColumn("Kind", value: \.kindTitle) { record in Text(record.kindTitle) }
                .width(min: 50, ideal: 90, max: 120)
            TableColumn("By", value: \.byTitle) { record in Text(record.byTitle).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Status", value: \.status) { record in
                Text(record.isRunning ? "Running: \(record.status)" : record.status)
                    .foregroundStyle(record.isRunning ? Theme.accentText : Theme.textPrimary).lineLimit(1)
            }
            .width(min: 60, ideal: 100, max: 160)
            TableColumn("Started", value: \.startRank) { record in Text(RedshiftHealthFormat.time(record.start)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 160, max: 210)
            TableColumn("Took", value: \.durationRank) { record in Text(RedshiftHealthFormat.duration(record.duration)).monospacedDigit() }
                .width(min: 40, ideal: 70, max: 100)
            TableColumn("Reclaimed Rows", value: \.reclaimedRank) { record in Text(RedshiftHealthFormat.number(record.reclaimedRows)).monospacedDigit() }
                .width(min: 50, ideal: 100, max: 130)
            TableColumn("Sorted Rows", value: \.sortedRank) { record in Text(RedshiftHealthFormat.number(record.sortedRowsAdded)).monospacedDigit() }
                .width(min: 50, ideal: 100, max: 130)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.vacuumHistory == nil && model.problems[.vacuumHistory] == nil,
                                      isEmpty: model.shownVacuumHistory.isEmpty, symbol: "wind",
                                      title: model.search.isEmpty ? "No Vacuums" : "No Vacuums Match",
                                      message: model.search.isEmpty ? "SYS_VACUUM_HISTORY has no vacuums of \(model.database)’s tables."
                                          : "No vacuum’s table matches.")
        }
    }

    private var summary: some View {
        Table(model.shownSummaries, sortOrder: $model.summarySort) {
            TableColumn("Table", value: \.table) { row in Text(row.table).font(.code(12)).lineLimit(1) }
                .width(min: 100, ideal: 160)
            TableColumn("Transaction", value: \.transactionRank) { row in Text(RedshiftHealthFormat.number(row.transactionID)).monospacedDigit() }
                .width(min: 60, ideal: 90, max: 120)
            TableColumn("Took", value: \.elapsedRank) { row in Text(RedshiftHealthFormat.duration(row.elapsed)).monospacedDigit() }
                .width(min: 40, ideal: 70, max: 100)
            TableColumn("Rows", value: \.rowDeltaRank) { row in Text(signed(row.rowDelta)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 130)
            TableColumn("Sorted Rows", value: \.sortedDeltaRank) { row in Text(signed(row.sortedRowDelta)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 130)
            TableColumn("Blocks", value: \.blockDeltaRank) { row in Text(signed(row.blockDelta)).monospacedDigit() }
                .width(min: 40, ideal: 70, max: 100)
            TableColumn("Sort Partitions", value: \.partitionsRank) { row in Text(RedshiftHealthFormat.number(row.sortPartitions)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 120)
            TableColumn("Merges", value: \.mergesRank) { row in Text(RedshiftHealthFormat.number(row.mergeIncrements)).monospacedDigit() }
                .width(min: 40, ideal: 60, max: 90)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.vacuumSummaries == nil && model.problems[.vacuumSummary] == nil,
                                      isEmpty: model.shownSummaries.isEmpty, symbol: "wind", title: "No Vacuum Summaries",
                                      message: "SVV_VACUUM_SUMMARY has no vacuums that changed a table here.")
        }
    }

    @ViewBuilder private var events: some View {
        if let title = model.eventsTableTitle {
            VStack(spacing: 0) {
                RedshiftHealthInfoBar(text: "STL_VACUUM’s rows for \(title): each vacuum starting, finishing or skipping it, with why.", symbol: "list.bullet")
                Divider()
                Table(model.shownEvents, sortOrder: $model.eventSort) {
                    TableColumn("Time", value: \.timeRank) { event in Text(RedshiftHealthFormat.time(event.time)).monospacedDigit().lineLimit(1) }
                        .width(min: 90, ideal: 160, max: 210)
                    TableColumn("Status", value: \.status) { event in
                        Text(event.status).lineLimit(1).foregroundStyle(event.isAutomatic ? Theme.textSecondary : Theme.textPrimary)
                            .help(event.isAutomatic ? "Redshift’s own vacuum" : event.status)
                    }
                    .width(min: 80, ideal: 190)
                    TableColumn("Rows", value: \.rowsRank) { event in Text(RedshiftHealthFormat.number(event.rows)).monospacedDigit() }
                        .width(min: 50, ideal: 90, max: 130)
                    TableColumn("Sorted Rows", value: \.sortedRowsRank) { event in Text(RedshiftHealthFormat.number(event.sortedRows)).monospacedDigit() }
                        .width(min: 50, ideal: 90, max: 130)
                    TableColumn("Blocks", value: \.blocksRank) { event in Text(RedshiftHealthFormat.number(event.blocks)).monospacedDigit() }
                        .width(min: 40, ideal: 70, max: 100)
                    TableColumn("Reclaimable Rows", value: \.reclaimableRank) { event in
                        Text(RedshiftHealthFormat.number(event.reclaimableRows)).monospacedDigit()
                    }
                    .width(min: 50, ideal: 110, max: 140)
                    TableColumn("Transaction", value: \.transactionRank) { event in Text(RedshiftHealthFormat.number(event.transactionID)).monospacedDigit() }
                        .width(min: 60, ideal: 90, max: 120)
                }
                .font(.db(12))
                .overlay {
                    RedshiftHealthListOverlay(isLoading: model.vacuumEvents == nil && model.problems[.vacuumEvents] == nil, isEmpty: model.shownEvents.isEmpty,
                                              symbol: "wind", title: "No Vacuum Events", message: "STL_VACUUM has nothing about \(title) now.")
                }
            }
        } else {
            EmptyStateView(symbol: "list.bullet", title: "Choose a Table",
                           message: "Select a vacuum in History, or a table in Tables, to see its table’s vacuums start, finish or skip.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func signed(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return value > 0 ? "+" + value.formatted() : value.formatted()
    }
}

// MARK: Analyze

/// The Analyze pane: SYS_ANALYZE_HISTORY, Redshift's own ANALYZEs and the person's.
struct RedshiftHealthAnalyzePane: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search tables", width: 170)
                Spacer(minLength: 0)
                let target = analyzeTarget
                BarButton(title: "Analyze…", symbol: "chart.bar", help: model.changeRefusal ?? "ANALYZE \(model.target(target))",
                          isDisabled: model.changeRefusal != nil) { model.showAnalyze(for: target) }
            }
            Divider()
            list
            Divider()
            RelationalStatusBar {
                if model.loading.contains(.analyzeHistory) { ProgressView().controlSize(.small) }
                if let history = model.analyzeHistory {
                    Text(RedshiftHealthFormat.count(history.count, "ANALYZE") + " · Redshift skips a table fewer than 10% of whose rows changed")
                }
                Spacer()
                if let read = model.readAt[.analyzeHistory] {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    /// What Analyze… works on: the table of the ANALYZE selected, else the table selected in Tables, else the database.
    private var analyzeTarget: RelationalObjectRef? {
        if analyzeSelectionCount == 1, let id = model.analyzeSelection.first, let record = model.analyzeHistory?.first(where: { $0.id == id }),
           !record.table.isEmpty {
            return RelationalObjectRef(database: model.database, schema: record.schema, name: record.table)
        }
        return model.selectedTable?.object
    }

    private var analyzeSelectionCount: Int { model.analyzeSelection.count }

    private var list: some View {
        Table(model.shownAnalyzeHistory, selection: $model.analyzeSelection, sortOrder: $model.analyzeSort) {
            TableColumn("Table", value: \.tableTitle) { record in Text(record.tableTitle).font(.code(12)).lineLimit(1) }
                .width(min: 100, ideal: 170)
            TableColumn("By", value: \.byTitle) { record in Text(record.byTitle).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Status", value: \.statusTitle) { record in
                Text(record.statusTitle).foregroundStyle(record.statusTitle == "Skipped" ? Theme.textSecondary : Theme.textPrimary)
            }
            .width(min: 60, ideal: 120, max: 160)
            TableColumn("Started", value: \.startRank) { record in Text(RedshiftHealthFormat.time(record.start)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 160, max: 210)
            TableColumn("Took", value: \.durationRank) { record in Text(RedshiftHealthFormat.duration(record.duration)).monospacedDigit() }
                .width(min: 40, ideal: 60, max: 90)
            TableColumn("Rows", value: \.rowsRank) { record in Text(RedshiftHealthFormat.number(record.rows)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 130)
            TableColumn("Changed", value: \.modifiedRank) { record in Text(RedshiftHealthFormat.percent(record.modifiedPercent)).monospacedDigit() }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Threshold", value: \.thresholdRank) { record in Text(RedshiftHealthFormat.percent(record.thresholdPercent)).monospacedDigit() }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Analyzed Before", value: \.lastAnalyzedRank) { record in
                Text(RedshiftHealthFormat.time(record.lastAnalyzed)).monospacedDigit().lineLimit(1)
            }
            .width(min: 90, ideal: 160, max: 210)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.analyzeHistory == nil && model.problems[.analyzeHistory] == nil,
                                      isEmpty: model.shownAnalyzeHistory.isEmpty, symbol: "chart.bar",
                                      title: model.search.isEmpty ? "No ANALYZE History" : "Nothing Matches",
                                      message: model.search.isEmpty ? "SYS_ANALYZE_HISTORY has no ANALYZE of \(model.database)’s tables."
                                          : "No ANALYZE’s table matches.")
        }
    }
}

// MARK: Storage

/// The Storage pane: the cluster's nodes and their managed storage, or the workgroup's storage and billed RPU-hours a day
/// at a time, then each schema's share from SVV_TABLE_INFO.
struct RedshiftHealthStoragePane: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RedshiftHealthInfoBar(text: summary, symbol: model.isServerless ? "cloud" : "server.rack")
            Divider()
            VSplitView {
                Group {
                    if model.isServerless { days } else { nodes }
                }
                .frame(minHeight: 90, idealHeight: 160)
                schemas.frame(minHeight: 90, idealHeight: 200)
            }
            Divider()
            RedshiftHealthInfoBar(text: (model.isServerless ? RedshiftHealthStorage.serverlessNote : RedshiftHealthStorage.clusterNote) + " "
                                      + RedshiftHealthStorage.tablesNote)
            Divider()
            RelationalStatusBar {
                if model.isLoading(.storage) { ProgressView().controlSize(.small) }
                Text(RedshiftHealthFormat.count(model.shownSchemas.count, "schema") + " · " + RedshiftHealthText.megabytes(model.totalMB) + " in tables")
                Spacer()
                if let read = model.readAt[.storage] {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var summary: String {
        if model.isServerless {
            guard let storage = model.serverlessStorage else { return "The workgroup’s storage shows here once it’s read." }
            return "The workgroup stores \(RedshiftHealthText.megabytes(storage.storageMB))"
                + (storage.asOf.map { ", as of \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "") + "."
        }
        guard let cluster = model.clusterStorage else { return "The cluster’s storage shows here once it’s read." }
        return "The cluster: \(cluster.sentence), on \(RedshiftHealthFormat.count(cluster.nodes.count, "node"))."
    }

    private var nodes: some View {
        Table(model.shownNodes, sortOrder: $model.nodeSort) {
            TableColumn("Node", value: \.node) { node in Text(String(node.node)).monospacedDigit() }
                .width(min: 40, ideal: 60, max: 80)
            TableColumn("Used", value: \.usedMB) { node in Text(RedshiftHealthText.megabytes(node.usedMB)).monospacedDigit() }
                .width(min: 60, ideal: 100, max: 140)
            TableColumn("Capacity", value: \.capacityRank) { node in Text(RedshiftHealthFormat.megabytes(node.capacityMB)).monospacedDigit() }
                .width(min: 60, ideal: 100, max: 140)
            TableColumn("Used Share", value: \.percentRank) { node in Text(RedshiftHealthFormat.percent(node.percentUsed)).monospacedDigit() }
                .width(min: 60, ideal: 90, max: 120)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.clusterStorage == nil && model.problems[.storage] == nil, isEmpty: model.shownNodes.isEmpty,
                                      symbol: "server.rack", title: "No Nodes", message: "STV_NODE_STORAGE_CAPACITY listed no nodes.")
        }
    }

    private var days: some View {
        Table(model.shownDays, sortOrder: $model.daySort) {
            TableColumn("Day", value: \.day) { day in Text(RedshiftHealthFormat.day(day.day)).monospacedDigit() }
                .width(min: 80, ideal: 120, max: 160)
            TableColumn("Billed RPU-Hours", value: \.chargedSeconds) { day in
                Text(day.chargedRPUHours.formatted(.number.precision(.fractionLength(0...2)))).monospacedDigit()
            }
            .width(min: 70, ideal: 120, max: 150)
            TableColumn("Compute Time", value: \.computeRank) { day in Text(RedshiftHealthFormat.duration(day.computeSeconds)).monospacedDigit() }
                .width(min: 60, ideal: 100, max: 140)
            TableColumn("Average Storage", value: \.averageRank) { day in Text(RedshiftHealthFormat.megabytes(day.averageStorageMB)).monospacedDigit() }
                .width(min: 60, ideal: 110, max: 140)
            TableColumn("Peak Storage", value: \.peakRank) { day in Text(RedshiftHealthFormat.megabytes(day.peakStorageMB)).monospacedDigit() }
                .width(min: 60, ideal: 110, max: 140)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.serverlessDays == nil && model.problems[.storage] == nil, isEmpty: model.shownDays.isEmpty,
                                      symbol: "cloud", title: "No Usage", message: "SYS_SERVERLESS_USAGE has no usage from the last 7 days.")
        }
    }

    private var schemas: some View {
        Table(model.shownSchemas, sortOrder: $model.schemaSort) {
            TableColumn("Schema", value: \.schema) { use in Text(use.schema).font(.code(12)).lineLimit(1) }
                .width(min: 80, ideal: 160)
            TableColumn("Size", value: \.sizeMB) { use in Text(RedshiftHealthText.megabytes(use.sizeMB)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 120)
            TableColumn("Tables", value: \.tableCount) { use in Text(use.tableCount.formatted()).monospacedDigit() }
                .width(min: 40, ideal: 60, max: 90)
            TableColumn("Rows", value: \.rows) { use in Text(use.rows.formatted()).monospacedDigit() }
                .width(min: 50, ideal: 100, max: 140)
            TableColumn("Share of Capacity", value: \.shareRank) { use in Text(RedshiftHealthFormat.percent(use.percentUsed)).monospacedDigit() }
                .width(min: 60, ideal: 110, max: 140)
        }
        .font(.db(12))
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.tables == nil && model.problems[.tables] == nil, isEmpty: model.shownSchemas.isEmpty,
                                      symbol: "square.stack.3d.up", title: "No Tables", message: "SVV_TABLE_INFO lists no tables with rows here.")
        }
    }
}
