import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// The Query Store tab: its state, the report and its choices at the top, the report's chart and list, and the
/// selected query's plans below.
struct SQLServerQueryStoreView: View {
    @Bindable var model: SQLServerQueryStoreTabModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerDataConnectionDisplay(model.connection), database: model.database, tool: "Query Store") {
                BarButton(title: "Settings…", symbol: "gearshape", help: "Query Store’s settings for the database", isDisabled: model.status == nil) { model.editSettings() }
                BarButton(title: "Purge…", symbol: "trash", help: "Delete everything Query Store collected",
                          isDisabled: model.status == nil || !model.canChange) { model.purge() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read again") { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let status = model.status, !status.readOnlyReasons.isEmpty {
                SQLServerDataBanner(text: status.readOnlyReasons.joined(separator: " "))
                Divider()
            } else if model.status?.settings.mode == .off {
                SQLServerDataBanner(text: "Query Store is off in “\(model.database)”: turn it on in its settings to collect queries and plans.")
                Divider()
            }
            RelationalToolFilterBar {
                Picker("Report", selection: $model.report) {
                    ForEach(SQLServerQueryStoreTabModel.Report.allCases) { report in Text(report.rawValue).tag(report) }
                }
                .labelsHidden()
                .fixedSize()
                if model.report.hasMetric {
                    Picker("Metric", selection: $model.metric) {
                        ForEach(SQLServerQueryStoreMetric.allCases, id: \.self) { metric in Text(metric.title).tag(metric) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("What the queries are ranked by")
                    if model.report != .highVariation && model.report != .tracked {
                        Picker("Statistic", selection: $model.statistic) {
                            ForEach(SQLServerQueryStoreStatistic.allCases, id: \.self) { statistic in Text(statistic.title).tag(statistic) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .help("How each query’s runs are summed up")
                    }
                }
                switch model.report {
                case .regressed:
                    Picker("Recent", selection: $model.recentChoice) { rangeOptions }.fixedSize()
                    Picker("History", selection: $model.historyChoice) { rangeOptions }.fixedSize()
                case .forcedPlans, .tracked:
                    EmptyView()
                default:
                    Picker("Range", selection: $model.rangeChoice) { rangeOptions }.labelsHidden().fixedSize()
                }
                if model.rangeChoice == .custom || model.recentChoice == .custom || model.historyChoice == .custom {
                    DatePicker("From", selection: $model.customStart).labelsHidden()
                    DatePicker("To", selection: $model.customEnd).labelsHidden()
                    Button("Read") { model.loadReport() }
                }
                Spacer()
                if [.topConsuming, .regressed, .highVariation, .waits].contains(model.report) {
                    Picker("Show", selection: $model.limit) {
                        ForEach([10, 25, 50, 100], id: \.self) { count in Text("Top \(count)").tag(count) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Divider()
            Group {
                switch model.report {
                case .overall:
                    SQLServerQueryStoreOverall(model: model)
                default:
                    VSplitView {
                        SQLServerQueryStoreReportList(model: model).frame(minHeight: 200, idealHeight: 330)
                        SQLServerQueryStorePlansPane(model: model).frame(minHeight: 200, idealHeight: 300)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(model.statusText)
                Spacer()
                Text("Times are this Mac’s; Query Store keeps UTC.").foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    @ViewBuilder
    private var rangeOptions: some View {
        ForEach(SQLServerQueryStoreTabModel.RangeChoice.allCases) { choice in Text(choice.rawValue).tag(choice) }
    }
}

/// A report's queries: a chart of the top ones and their table (or the wait categories, the forced plans, or the
/// tracked query's search).
private struct SQLServerQueryStoreReportList: View {
    @Bindable var model: SQLServerQueryStoreTabModel

    var body: some View {
        switch model.report {
        case .topConsuming, .highVariation:
            HSplitView {
                queryChart(model.queries.prefix(15).map { ($0.queryID, $0.value) }).frame(minWidth: 220, idealWidth: 300, maxWidth: 420)
                queryTable(model.queries)
            }
        case .regressed:
            HSplitView {
                queryChart(model.regressions.prefix(15).map { ($0.queryID, $0.regression) }).frame(minWidth: 220, idealWidth: 300, maxWidth: 420)
                regressionTable
            }
        case .forcedPlans:
            forcedTable
        case .waits:
            HSplitView {
                waitChart.frame(minWidth: 220, idealWidth: 300, maxWidth: 420)
                VSplitView {
                    waitTable.frame(minHeight: 90, idealHeight: 140)
                    queryTable(model.waitingQueries, metric: .waitTime).frame(minHeight: 90)
                }
            }
        case .tracked:
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    TextField("A query’s ID, or text it holds", text: $model.trackedSearch)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.findTracked() }
                        .accessibilityLabel("Query to track")
                    Button("Find") { model.findTracked() }
                }
                .padding(10)
                Divider()
                queryTable(model.foundQueries)
            }
        case .overall:
            EmptyView()
        }
    }

    private func queryChart(_ values: [(Int64, Double)]) -> some View {
        Chart(values, id: \.0) { item in
            BarMark(x: .value(model.metric.title, item.1), y: .value("Query", "Query \(item.0)"))
                .foregroundStyle(item.0 == model.selectedQueryID ? Theme.accent : Theme.accent.opacity(0.45))
        }
        .chartXAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel { if let number = value.as(Double.self) { Text(model.valueText(number)) } }
            }
        }
        .chartYAxis { AxisMarks { _ in AxisValueLabel() } }
        .padding(12)
        .accessibilityLabel("Queries by \(model.metric.title)")
    }

    private func queryTable(_ rows: [SQLServerQueryStoreQueryStats], metric: SQLServerQueryStoreMetric? = nil) -> some View {
        Table(rows.sorted(using: model.queryOrder), selection: $model.selectedQueryID, sortOrder: $model.queryOrder) {
            TableColumn("Query", value: \.queryID) { row in Text(String(row.queryID)).monospacedDigit() }
                .width(min: 40, ideal: 60)
            TableColumn("Text", value: \.textWithObject) { row in
                Text((row.objectName.map { "[\($0)] " } ?? "") + SQLServerDataText.oneLine(row.text)).font(.code(11)).lineLimit(1).help(row.text)
            }
            .width(min: 180, ideal: 340)
            TableColumn((metric ?? model.metric).title + " (" + (model.report == .highVariation ? "Std Dev" : model.statistic.title) + ")", value: \.value) { row in
                Text(model.valueText(row.value, metric: metric)).monospacedDigit()
            }
            .width(min: 90, ideal: 130)
            TableColumn("Executions", value: \.executions) { row in Text(row.executions.formatted(.number.precision(.fractionLength(0)))).monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Plans", value: \.planCount) { row in Text("\(row.planCount)").monospacedDigit() }
                .width(min: 30, ideal: 45)
            TableColumn("Last Ran", value: \.lastRunOrNever) { row in Text(SQLServerDataTime.short(row.lastRun)).foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 110)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int64.self) { ids in queryMenu(ids) }
        .overlay {
            if rows.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "chart.bar.xaxis", title: "No Queries", message: "Query Store collected no queries in the time shown.")
            }
        }
    }

    @ViewBuilder
    private func queryMenu(_ ids: Set<Int64>) -> some View {
        if let id = ids.first {
            Button("Track This Query") { model.selectedQueryID = id; model.trackSelected() }
            Button("Open in a Console") { model.selectedQueryID = id; model.openQueryInConsole() }
            Button("Copy the Text") { model.selectedQueryID = id; model.copyQueryText() }
            Divider()
            Button("Remove from Query Store…") { model.selectedQueryID = id; model.removeSelectedQuery() }.disabled(!model.canChange)
        }
    }

    private var regressionTable: some View {
        Table(model.regressions.sorted(using: model.regressionOrder), selection: $model.selectedQueryID, sortOrder: $model.regressionOrder) {
            TableColumn("Query", value: \.queryID) { row in Text(String(row.queryID)).monospacedDigit() }.width(min: 40, ideal: 60)
            TableColumn("Text", value: \.textWithObject) { row in
                Text((row.objectName.map { "[\($0)] " } ?? "") + SQLServerDataText.oneLine(row.text)).font(.code(11)).lineLimit(1).help(row.text)
            }
            .width(min: 160, ideal: 300)
            TableColumn("Recent", value: \.recentValue) { row in Text(model.valueText(row.recentValue)).monospacedDigit() }.width(min: 70, ideal: 100)
            TableColumn("History", value: \.historyValue) { row in Text(model.valueText(row.historyValue)).monospacedDigit().foregroundStyle(Theme.textSecondary) }.width(min: 70, ideal: 100)
            TableColumn("Worse By", value: \.regression) { row in Text(model.valueText(row.regression)).monospacedDigit().foregroundStyle(Theme.warning) }.width(min: 70, ideal: 100)
            TableColumn("Runs (recent / history)", value: \.recentExecutions) { row in
                Text("\(row.recentExecutions.formatted(.number.precision(.fractionLength(0)))) / \(row.historyExecutions.formatted(.number.precision(.fractionLength(0))))")
                    .monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 100, ideal: 140)
            TableColumn("Plans", value: \.planCount) { row in Text("\(row.planCount)").monospacedDigit() }.width(min: 30, ideal: 45)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int64.self) { ids in queryMenu(ids) }
        .overlay {
            if model.regressions.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "chart.line.uptrend.xyaxis", title: "Nothing Regressed", message: "No query did worse recently than in its history.")
            }
        }
    }

    private var forcedTable: some View {
        Table(model.forcedPlans.sorted(using: model.forcedPlanOrder),
              selection: Binding(get: { model.selectedQueryID.flatMap { id in model.forcedPlans.first { $0.plan.queryID == id }?.id } },
                                 set: { id in model.selectedQueryID = model.forcedPlans.first { $0.id == id }?.plan.queryID }),
              sortOrder: $model.forcedPlanOrder) {
            TableColumn("Query", value: \.plan.queryID) { row in Text(String(row.plan.queryID)).monospacedDigit() }.width(min: 40, ideal: 60)
            TableColumn("Plan", value: \.plan.planID) { row in Text(String(row.plan.planID)).monospacedDigit() }.width(min: 40, ideal: 60)
            TableColumn("Text", value: \.oneLineText) { row in Text(SQLServerDataText.oneLine(row.text)).font(.code(11)).lineLimit(1).help(row.text) }.width(min: 160, ideal: 320)
            TableColumn("Forced By", value: \.forcedByText) { row in Text(row.plan.forcingType == "AUTO" ? "Automatic tuning" : "Someone").foregroundStyle(Theme.textSecondary) }
                .width(min: 80, ideal: 110)
            TableColumn("Failures", value: \.plan.forceFailureCount) { row in
                Text(row.plan.forceFailureCount == 0 ? "" : "\(row.plan.forceFailureCount): \(row.plan.lastForceFailureReason ?? "")")
                    .foregroundStyle(Theme.danger).lineLimit(1)
            }
            .width(min: 60, ideal: 150)
            TableColumn("Last Ran", value: \.lastRunOrNever) { row in Text(SQLServerDataTime.short(row.plan.lastRun)).foregroundStyle(Theme.textSecondary) }.width(min: 70, ideal: 110)
        }
        .font(.db(12))
        .overlay {
            if model.forcedPlans.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "pin", title: "No Forced Plans", message: "SQL Server chooses every query’s plan itself.")
            }
        }
    }

    private var waitChart: some View {
        Chart(model.waitCategories) { category in
            BarMark(x: .value("Waited", category.totalMS), y: .value("Category", category.name))
                .foregroundStyle(category.category == model.selectedWaitCategory ? Theme.accent : Theme.accent.opacity(0.45))
        }
        .chartXAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel { if let number = value.as(Double.self) { Text(SQLServerDataTime.milliseconds(number)) } }
            }
        }
        .padding(12)
        .accessibilityLabel("Time waited by category")
    }

    private var waitTable: some View {
        Table(model.waitCategories.sorted(using: model.waitCategoryOrder), selection: $model.selectedWaitCategory, sortOrder: $model.waitCategoryOrder) {
            TableColumn("Category", value: \.name) { category in Text(category.name) }.width(min: 100, ideal: 160)
            TableColumn("Waited", value: \.totalMS) { category in Text(SQLServerDataTime.milliseconds(category.totalMS)).monospacedDigit() }.width(min: 70, ideal: 100)
            TableColumn("Per Run", value: \.averageMS) { category in Text(SQLServerDataTime.milliseconds(category.averageMS)).monospacedDigit() }.width(min: 70, ideal: 100)
            TableColumn("Longest", value: \.maximumMS) { category in Text(SQLServerDataTime.milliseconds(category.maximumMS)).monospacedDigit() }.width(min: 70, ideal: 100)
        }
        .font(.db(12))
    }
}

/// The selected query's plans: a chart of each plan's metric over time, and the plans with what can be done with them.
private struct SQLServerQueryStorePlansPane: View {
    @Bindable var model: SQLServerQueryStoreTabModel

    var body: some View {
        if model.selectedQueryID == nil {
            EmptyStateView(symbol: "point.topleft.down.to.point.bottomright.curvepath", title: "Select a Query",
                           message: "Its plans over time, and what can be done with them, show here.")
        } else {
            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Query \(model.selectedQueryID ?? 0): its plans’ \((model.metric == .waitTime ? SQLServerQueryStoreMetric.duration : model.metric).title.lowercased()) per run")
                            .font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                    }
                    if model.planPoints.isEmpty {
                        Text("No runs in the time shown.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Chart(model.planPoints) { point in
                            LineMark(x: .value("Time", point.start), y: .value("Value", point.average), series: .value("Plan", "Plan \(point.planID)"))
                                .foregroundStyle(by: .value("Plan", "Plan \(point.planID)"))
                            PointMark(x: .value("Time", point.start), y: .value("Value", point.average))
                                .foregroundStyle(by: .value("Plan", "Plan \(point.planID)"))
                                .symbol(point.isForced ? .diamond : .circle)
                                .symbolSize(point.planID == model.selectedPlanID ? 70 : 30)
                        }
                        .chartLegend(position: .bottom, alignment: .leading)
                        .chartYAxis {
                            AxisMarks(position: .leading) { value in
                                AxisGridLine()
                                AxisValueLabel { if let number = value.as(Double.self) { Text(model.valueText(number, metric: model.metric == .waitTime ? .duration : nil)) } }
                            }
                        }
                        .accessibilityLabel("Plans over time")
                    }
                    if let text = model.queryText {
                        Text(SQLServerDataText.oneLine(text)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(2).textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(minWidth: 320, idealWidth: 480)
                VStack(alignment: .leading, spacing: 6) {
                    Table(model.plans.sorted(using: model.planOrder), selection: $model.selectedPlanID, sortOrder: $model.planOrder) {
                        TableColumn("Plan", value: \.planID) { plan in
                            HStack(spacing: 4) {
                                Text(String(plan.planID)).monospacedDigit()
                                if plan.isForced { RelationalBadge(text: "Forced", color: Theme.accentText, symbol: "pin.fill") }
                                if plan.forceFailureCount > 0 { RelationalBadge(text: "Failed", color: Theme.danger) }
                            }
                        }
                        .width(min: 70, ideal: 120)
                        TableColumn("Parallel", value: \.parallelText) { plan in Text(plan.isParallel ? "Yes" : "").foregroundStyle(Theme.textSecondary) }.width(min: 40, ideal: 55)
                        TableColumn("Level", value: \.levelOrNone) { plan in Text(plan.compatibilityLevel.map(String.init) ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 40, ideal: 50)
                        TableColumn("Last Ran", value: \.lastRunOrNever) { plan in Text(SQLServerDataTime.short(plan.lastRun)).foregroundStyle(Theme.textSecondary) }.width(min: 70, ideal: 110)
                    }
                    .font(.db(12))
                    .contextMenu(forSelectionType: Int64.self) { ids in
                        if let id = ids.first, let plan = model.plans.first(where: { $0.planID == id }) {
                            Button("Open Plan") { model.openPlan(id) }
                            Button(plan.isForced ? "Unforce Plan…" : "Force Plan…") {
                                model.selectedPlanID = id
                                plan.isForced ? model.unforceSelectedPlan() : model.forceSelectedPlan()
                            }
                            .disabled(!model.canChange)
                        }
                    } primaryAction: { ids in
                        if let id = ids.first { model.openPlan(id) }
                    }
                    if let plan = model.selectedPlan, plan.forceFailureCount > 0 {
                        Text("Forcing failed \(plan.forceFailureCount) times: \(plan.lastForceFailureReason ?? "").").font(.db(11)).foregroundStyle(Theme.danger)
                    }
                    HStack {
                        Button("Open Plan") { if let id = model.selectedPlanID { model.openPlan(id) } }.disabled(model.selectedPlanID == nil)
                        Button("Compare") { model.comparePlans() }
                            .disabled(model.comparisonPair == nil)
                            .help(model.comparisonPair.map { "Compare plans \($0.0) and \($0.1)" } ?? "The query has one plan")
                        if model.selectedPlan?.isForced == true {
                            Button("Unforce…") { model.unforceSelectedPlan() }.disabled(!model.canChange)
                        } else {
                            Button("Force…") { model.forceSelectedPlan() }.disabled(model.selectedPlan == nil || !model.canChange)
                        }
                        Spacer()
                        Menu("Query") {
                            Button("Open in a Console") { model.openQueryInConsole() }
                            Button("Copy the Text") { model.copyQueryText() }
                            Button("Track This Query") { model.trackSelected() }
                            if model.offersHints {
                                Divider()
                                Button("Set Hints…") { model.setHints() }.disabled(!model.canChange)
                                Button("Clear Hints…") { model.clearHints() }.disabled(!model.canChange || model.selectedHints.isEmpty)
                            }
                            Divider()
                            Button("Remove from Query Store…") { model.removeSelectedQuery() }.disabled(!model.canChange)
                        }
                        .fixedSize()
                    }
                    if let hint = model.selectedHints.first {
                        Text("Hints: " + hint.hints + (hint.failureCount > 0 ? " (failed \(hint.failureCount) times: \(hint.lastFailureReason ?? ""))" : ""))
                            .font(.code(11)).foregroundStyle(hint.failureCount > 0 ? Theme.danger : Theme.textSecondary).lineLimit(2)
                    }
                }
                .padding(12)
                .frame(minWidth: 300, idealWidth: 380)
            }
        }
    }
}

/// Overall Resource Consumption: the database's totals per hour, day or week, four charts.
private struct SQLServerQueryStoreOverall: View {
    @Bindable var model: SQLServerQueryStoreTabModel

    var body: some View {
        let buckets = SQLServerQueryStore.buckets(model.intervals, by: model.bucket.component)
        VStack(alignment: .leading, spacing: 10) {
            Picker("Bucket", selection: $model.bucket) {
                ForEach(SQLServerQueryStoreTabModel.Bucket.allCases) { bucket in Text(bucket.rawValue).tag(bucket) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if buckets.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "chart.bar", title: "Nothing Collected", message: "Query Store has no runs in the time shown.")
            } else {
                Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                    GridRow {
                        chart("Duration", buckets.map { ($0.start, $0.totals[.duration] ?? 0) }, metric: .duration)
                        chart("Execution Count", buckets.map { ($0.start, $0.executions) }, metric: .executionCount)
                    }
                    GridRow {
                        chart("CPU Time", buckets.map { ($0.start, $0.totals[.cpuTime] ?? 0) }, metric: .cpuTime)
                        chart("Logical Reads", buckets.map { ($0.start, $0.totals[.logicalReads] ?? 0) }, metric: .logicalReads)
                    }
                }
            }
        }
        .padding(14)
    }

    private func chart(_ title: String, _ values: [(Date, Double)], metric: SQLServerQueryStoreMetric) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.db(12, .semibold))
            Chart(values, id: \.0) { item in
                BarMark(x: .value("Time", item.0, unit: model.bucket.component), y: .value(title, item.1))
                    .foregroundStyle(Theme.accent)
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine()
                    AxisValueLabel { if let number = value.as(Double.self) { Text(model.valueText(number, metric: metric)) } }
                }
            }
            .accessibilityLabel(title + " over time")
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}

// MARK: Settings

/// Query Store's settings sheet: its mode, how often it writes to disk and sums up, its size, which queries it
/// captures (with a custom capture policy), clean-up and wait statistics, with the ALTER DATABASE it runs; the state is
/// read again once it's applied.
@MainActor
@Observable
final class SQLServerQueryStoreSettingsModel {
    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerQueryStoreSettingsModel?

    let connection: RelationalOpenConnection
    let database: String
    let original: SQLServerQueryStoreStatus
    var settings: SQLServerQueryStoreSettings
    private(set) var isApplying = false
    private(set) var failure: String?
    @ObservationIgnored private let onApplied: (SQLServerQueryStoreStatus) -> Void
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, database: String, status: SQLServerQueryStoreStatus, onApplied: @escaping (SQLServerQueryStoreStatus) -> Void) {
        self.connection = connection
        self.database = database
        original = status
        settings = status.settings
        self.onApplied = onApplied
    }

    @discardableResult
    static func present(connection: RelationalOpenConnection, database: String, status: SQLServerQueryStoreStatus, over window: NSWindow?,
                        onApplied: @escaping (SQLServerQueryStoreStatus) -> Void) -> SQLServerQueryStoreSettingsModel {
        let model = SQLServerQueryStoreSettingsModel(connection: connection, database: database, status: status, onApplied: onApplied)
        shown = model
        RelationalSheet.present("Query Store Settings", over: window) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerQueryStoreSettingsModel.shown === model { SQLServerQueryStoreSettingsModel.shown = nil }
            }
            return SQLServerQueryStoreSettingsSheet(model: model)
        }
        return model
    }

    var sql: String {
        guard let server = connection.sqlServerInfo else { return "" }
        return SQLServerQueryStore.settingsSQL(settings, database: database, server: server)
    }

    var problems: [String] {
        guard let server = connection.sqlServerInfo else { return ["The connection isn’t connected."] }
        return SQLServerQueryStore.problems(settings, server: server)
    }

    var hasChanges: Bool { settings != original.settings }

    /// Whether a custom capture policy can be set (SQL Server 2019 and later, Azure).
    var offersCustomCapture: Bool {
        guard let server = connection.sqlServerInfo else { return false }
        return server.engineEdition.isCloud || server.majorVersion >= 15
    }

    func apply() async {
        guard problems.isEmpty, hasChanges, !isApplying, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller = connection.dataWindowController {
            guard await controller.confirm(.edit, on: connection, title: "Change “\(database)”’s Query Store?", message: "This connection is a production server.",
                                           action: "Apply") else { return }
        }
        isApplying = true
        failure = nil
        defer { isApplying = false }
        do {
            try await SQLServerQueryStore.apply(settings, database: database, session: session)
            let read = try await SQLServerQueryStore.status(in: database, session: session)
            close()
            onApplied(read)
        } catch {
            if connection.noteFailure(error) { return }
            failure = SQLServerDataText.message(error)
        }
    }
}

struct SQLServerQueryStoreSettingsSheet: View {
    @Bindable var model: SQLServerQueryStoreSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("“\(model.database)”’s Query Store").font(.db(15, .bold))
                Text("It’s \(model.original.actualState.replacingOccurrences(of: "_", with: "-").lowercased()) now, using \(model.original.currentSizeMB.formatted()) of \(model.original.settings.maxSizeMB.formatted()) MB.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
                if model.original.settings.maxSizeMB > 0 {
                    ProgressView(value: min(Double(model.original.currentSizeMB) / Double(model.original.settings.maxSizeMB), 1))
                        .controlSize(.small)
                        .accessibilityLabel("Space used")
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 11) {
                FieldRow("Mode", width: 150) {
                    Picker("Mode", selection: $model.settings.mode) {
                        Text("Off").tag(SQLServerQueryStoreSettings.Mode.off)
                        Text("Read Only").tag(SQLServerQueryStoreSettings.Mode.readOnly)
                        Text("Read Write").tag(SQLServerQueryStoreSettings.Mode.readWrite)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                Group {
                    FieldRow("Write to disk every", width: 150) { number($model.settings.flushIntervalMinutes, "minutes") }
                    FieldRow("Sum up every", width: 150) {
                        Picker("Statistics interval", selection: $model.settings.intervalLengthMinutes) {
                            ForEach(SQLServerQueryStoreSettings.intervalLengths, id: \.self) { minutes in
                                Text(minutes == 1440 ? "day" : minutes == 60 ? "hour" : "\(minutes) minutes").tag(minutes)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    FieldRow("Use at most", width: 150) { number($model.settings.maxSizeMB, "MB") }
                    FieldRow("Keep per query", width: 150) { number($model.settings.maxPlansPerQuery, "plans") }
                    FieldRow("Capture", width: 150) {
                        Picker("Capture", selection: $model.settings.captureMode) {
                            Text("Every query").tag(SQLServerQueryStoreSettings.CaptureMode.all)
                            Text("Queries that matter (SQL Server decides)").tag(SQLServerQueryStoreSettings.CaptureMode.auto)
                            Text("No new queries").tag(SQLServerQueryStoreSettings.CaptureMode.none)
                            if model.offersCustomCapture { Text("Queries meeting a policy").tag(SQLServerQueryStoreSettings.CaptureMode.custom) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    if model.settings.captureMode == .custom {
                        let policy = Binding(get: { model.settings.capturePolicy ?? SQLServerQueryStoreSettings.CapturePolicy() },
                                             set: { model.settings.capturePolicy = $0 })
                        FieldRow("After", width: 150) {
                            number(policy.executionCount, "runs, or")
                            number(policy.totalCompileCPUms, "ms compiling, or")
                            number(policy.totalExecutionCPUms, "ms running")
                        }
                        FieldRow("Within", width: 150) { number(policy.staleThresholdHours, "hours") }
                    }
                    FieldRow("Forget queries after", width: 150) { number($model.settings.staleQueryThresholdDays, "days unused") }
                    FieldRow("", width: 150) {
                        Toggle("Clean up the oldest data as it nears its size", isOn: $model.settings.cleansUpBySize).toggleStyle(.checkbox)
                    }
                    FieldRow("", width: 150) {
                        Toggle("Collect wait statistics per query", isOn: $model.settings.capturesWaitStatistics).toggleStyle(.checkbox)
                    }
                }
                .disabled(model.settings.mode == .off)
                SQLServerDataSQLBox(sql: model.sql, syntax: model.connection.dataSyntax, width: 564)
                SQLServerDataProblems(problems: model.problems)
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
            }
            .font(.db(12))
            .padding(18)
            .disabled(model.isApplying)
            Divider()
            HStack {
                Spacer()
                if model.isApplying { ProgressView().controlSize(.small) }
                Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isApplying)
                Button("Apply") { Task { await model.apply() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.problems.isEmpty || !model.hasChanges || model.isApplying || model.connection.isReadOnly)
            }
            .padding(14)
        }
        .frame(width: 600)
    }

    private func number(_ value: Binding<Int>, _ unit: String) -> some View {
        HStack(spacing: 4) {
            TextField("", value: value, format: .number).textFieldStyle(.roundedBorder).frame(width: 70).accessibilityLabel(unit)
            Text(unit).foregroundStyle(Theme.textSecondary)
        }
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by, blanks first; a regression's runs sort by its
/// recent ones, and a forced plan's failures by how many there were.
fileprivate extension SQLServerQueryStoreQueryStats {
    var textWithObject: String { (objectName.map { "[\($0)] " } ?? "") + SQLServerDataText.oneLine(text) }
    var lastRunOrNever: Date { lastRun ?? .distantPast }
}

fileprivate extension SQLServerQueryStoreRegression {
    var textWithObject: String { (objectName.map { "[\($0)] " } ?? "") + SQLServerDataText.oneLine(text) }
}

fileprivate extension SQLServerQueryStoreForcedPlan {
    var oneLineText: String { SQLServerDataText.oneLine(text) }
    var forcedByText: String { plan.forcingType == "AUTO" ? "Automatic tuning" : "Someone" }
    var lastRunOrNever: Date { plan.lastRun ?? .distantPast }
}

fileprivate extension SQLServerQueryStorePlan {
    var parallelText: String { isParallel ? "Yes" : "" }
    var levelOrNone: Int { compatibilityLevel ?? -1 }
    var lastRunOrNever: Date { lastRun ?? .distantPast }
}
