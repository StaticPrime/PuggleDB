import AppKit
import PuggleDBKit
import SwiftUI

/// The Table Health tab: its header with the panes and Refresh, what the last change did, the maintenance running, what
/// the pane may leave out, and the pane.
struct RedshiftHealthView: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: "Table Health") {
                Picker("Pane", selection: $model.pane) {
                    ForEach(RedshiftHealthModel.Pane.allCases) { pane in
                        Text(pane.title).tag(pane)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                BarButton(symbol: "arrow.clockwise", help: model.refreshHelp) { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            ForEach(model.jobs) { job in
                RedshiftHealthJobBar(job: job) { model.stop(job) }
                Divider()
            }
            if let problem = model.problem(in: model.pane) {
                RedshiftHealthProblemBar(text: problem) { model.refresh() }
                Divider()
            }
            ForEach(model.notes(for: model.pane), id: \.self) { note in
                RedshiftHealthInfoBar(text: note)
                Divider()
            }
            switch model.pane {
            case .tables: RedshiftHealthTablesPane(model: model)
            case .recommendations: RedshiftHealthRecommendationsPane(model: model)
            case .vacuum: RedshiftHealthVacuumPane(model: model)
            case .analyze: RedshiftHealthAnalyzePane(model: model)
            case .storage: RedshiftHealthStoragePane(model: model)
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }
}

// MARK: Bars

/// A VACUUM, ANALYZE or ALTER running from the tab: what it is, how long it has run, what the server last said, and Stop.
struct RedshiftHealthJobBar: View {
    let job: RedshiftHealthJob
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(job.title).font(.code(12)).lineLimit(1).truncationMode(.middle)
            TimelineView(.periodic(from: job.startedAt, by: 1)) { context in
                Text(RedshiftHealthText.duration(context.date.timeIntervalSince(job.startedAt))).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            if let status = job.status {
                Text(status).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail).help(status)
            }
            Spacer(minLength: 8)
            BarButton(title: job.isStopping ? "Stopping…" : "Stop", symbol: "stop.fill", help: "Stop it: Redshift stops the statement, and keeps what’s done",
                      isDisabled: job.isStopping, action: stop)
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Theme.accent.opacity(0.07))
    }
}

/// What a pane may leave out, or that it may be out of date.
struct RedshiftHealthInfoBar: View {
    let text: String
    var symbol = "info.circle"

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Theme.textSecondary)
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }
}

/// Why a pane couldn't be read, in the server's words, with Try Again.
struct RedshiftHealthProblemBar: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            BarButton(title: "Try Again", symbol: "arrow.clockwise", help: "Read this pane again", action: retry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.danger.opacity(0.08))
    }
}

/// What a list shows while it's first read, or when it has nothing.
struct RedshiftHealthListOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        if isEmpty {
            if isLoading {
                ProgressView()
            } else {
                EmptyStateView(symbol: symbol, title: title, message: message)
            }
        }
    }
}

/// A severity's mark: an orange triangle for a warning, a blue circle for advice, a green check for none.
struct RedshiftHealthSeverityMark: View {
    let severity: RedshiftHealthProblem.Severity?

    var body: some View {
        switch severity {
        case .warning?:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityLabel("Warning")
        case .advice?:
            Image(systemName: "info.circle.fill").foregroundStyle(Theme.accent).accessibilityLabel("Advice")
        case nil:
            Image(systemName: "checkmark.circle").foregroundStyle(Theme.success).accessibilityLabel("Healthy")
        }
    }
}

/// How Table Health writes what it shows.
enum RedshiftHealthFormat {
    static func number(_ value: Int64?) -> String { value.map { $0.formatted() } ?? "—" }

    static func percent(_ value: Double?) -> String { value.map(RedshiftHealthText.percent) ?? "—" }

    static func megabytes(_ value: Int64?) -> String { value.map(RedshiftHealthText.megabytes) ?? "—" }

    static func duration(_ seconds: Double?) -> String { seconds.map(RedshiftHealthText.duration) ?? "—" }

    static func time(_ date: Date?) -> String { date.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "—" }

    static func day(_ date: Date) -> String { date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt)) }

    /// "1 table", "3 tables".
    static func count(_ number: Int, _ noun: String) -> String { number == 1 ? "1 \(noun)" : "\(number.formatted()) \(noun)s" }
}

// MARK: Tables

/// The Tables pane: SVV_TABLE_INFO's tables, worst first when sorted by Problems, with the selected one's problems,
/// recommendations and compression suggestions under the list.
struct RedshiftHealthTablesPane: View {
    @Bindable var model: RedshiftHealthModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Only tables with problems", isOn: $model.onlyProblems)
                RelationalSearchField(text: $model.search, placeholder: "Search tables", width: 170)
                Spacer(minLength: 0)
                let table = model.selectedTable
                BarButton(title: "Vacuum…", symbol: "wind", help: model.changeRefusal ?? "VACUUM \(model.target(table?.object))",
                          isDisabled: model.changeRefusal != nil) { model.showVacuum(for: table?.object) }
                BarButton(title: "Analyze…", symbol: "chart.bar", help: model.changeRefusal ?? "ANALYZE \(model.target(table?.object))",
                          isDisabled: model.changeRefusal != nil) { model.showAnalyze(for: table?.object) }
                BarButton(title: "Analyze Compression…", symbol: "archivebox",
                          help: model.changeRefusal ?? "Ask Redshift which encodings would store \(model.target(table?.object)) in less space",
                          isDisabled: model.changeRefusal != nil) { model.showCompression(for: table?.object) }
            }
            Divider()
            VSplitView {
                list.frame(minHeight: 120, idealHeight: 260)
                RedshiftHealthTableDetail(model: model).frame(minHeight: 120, idealHeight: 240)
            }
            Divider()
            RelationalStatusBar {
                if model.loading.contains(.tables) { ProgressView().controlSize(.small) }
                if let tables = model.tables {
                    let troubled = tables.filter { !$0.problems.isEmpty }.count
                    Text(RedshiftHealthFormat.count(tables.count, "table") + " · " + RedshiftHealthText.megabytes(model.totalMB)
                         + (troubled == 0 ? "" : " · \(troubled) with problems"))
                }
                Spacer()
                if let read = model.readAt[.tables] {
                    Text("Read at \(read.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var list: some View {
        Table(model.shownTables, selection: $model.tableSelection, sortOrder: $model.tableSort) {
            TableColumn("Table", value: \.healthTitle) { table in
                HStack(spacing: 6) {
                    RedshiftHealthSeverityMark(severity: table.worstSeverity)
                    Text(table.healthTitle).font(.code(12)).lineLimit(1)
                }
            }
            .width(min: 120, ideal: 200)
            TableColumn("Problems", value: \.problemRank) { table in
                let problems = table.problems
                Text(problems.first.map { $0.finding + (problems.count > 1 ? " (+\(problems.count - 1) more)" : "") } ?? "None")
                    .foregroundStyle(problems.isEmpty ? Theme.textTertiary : Theme.textPrimary).lineLimit(1)
                    .help(problems.map(\.finding).joined(separator: "\n"))
            }
            .width(min: 120, ideal: 260)
            TableColumn("Size", value: \.sizeRank) { table in Text(RedshiftHealthFormat.megabytes(table.sizeMB)).monospacedDigit() }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Rows", value: \.rowsRank) { table in Text(RedshiftHealthFormat.number(table.rows)).monospacedDigit() }
                .width(min: 50, ideal: 90, max: 130)
            TableColumn("Unsorted", value: \.unsortedRank) { table in Text(RedshiftHealthFormat.percent(table.unsortedPercent)).monospacedDigit() }
                .width(min: 50, ideal: 70, max: 90)
            TableColumn("Stats Off", value: \.statsOffRank) { table in Text(RedshiftHealthFormat.percent(table.statsOff)).monospacedDigit() }
                .width(min: 50, ideal: 70, max: 90)
            TableColumn("Skew", value: \.skewRank) { table in Text(table.rowSkew.map(RedshiftHealthText.ratio) ?? "—").monospacedDigit() }
                .width(min: 40, ideal: 50, max: 80)
            TableColumn("Distribution", value: \.distributionTitle) { table in Text(table.distributionTitle).lineLimit(1) }
                .width(min: 60, ideal: 110, max: 180)
            TableColumn("Sort Key", value: \.sortKeyTitle) { table in Text(table.sortKeyTitle).lineLimit(1) }
                .width(min: 60, ideal: 110, max: 180)
            TableColumn("Encoded", value: \.encodingTitle) { table in Text(table.encodingTitle) }
                .width(min: 50, ideal: 60, max: 80)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let table = model.tables?.first(where: { ids.contains($0.tableID) }), ids.count == 1 {
                Button("Vacuum…") { model.showVacuum(for: table.object) }.disabled(model.changeRefusal != nil)
                Button("Analyze…") { model.showAnalyze(for: table.object) }.disabled(model.changeRefusal != nil)
                Button("Analyze Compression…") { model.showCompression(for: table.object) }.disabled(model.changeRefusal != nil)
                Divider()
                Button("Copy Name") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(table.healthTitle, forType: .string)
                }
            }
        }
        .overlay {
            RedshiftHealthListOverlay(isLoading: model.tables == nil && model.problems[.tables] == nil, isEmpty: model.shownTables.isEmpty,
                                      symbol: "stethoscope", title: model.onlyProblems || !model.search.isEmpty ? "No Tables Match" : "No Tables",
                                      message: model.onlyProblems && model.search.isEmpty ? "No table has a problem Table Health knows of."
                                          : model.search.isEmpty ? "SVV_TABLE_INFO lists only tables with rows in \(model.database)."
                                          : "No table’s name matches.")
        }
    }
}

/// The selected table's facts, its problems with what to do about each, its recommendations, and ANALYZE COMPRESSION's
/// suggestions once it has run.
struct RedshiftHealthTableDetail: View {
    let model: RedshiftHealthModel

    var body: some View {
        if let table = model.selectedTable {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        RedshiftHealthSeverityMark(severity: table.worstSeverity)
                        Text(table.healthTitle).font(.code(13, .semibold)).textSelection(.enabled)
                        if table.distribution.isAutomatic || table.sortKey.isAutomatic || table.isAutoEncoded {
                            RedshiftHealthTag(text: "Automatic table optimization", color: Theme.accentText)
                        }
                        Spacer()
                    }
                    facts(table)
                    problems(table)
                    recommendations(table)
                    compression(table)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Theme.canvas)
        } else {
            EmptyStateView(symbol: "tablecells", title: model.tableSelection.count > 1 ? "\(model.tableSelection.count) Tables Selected" : "Select a Table",
                           message: "A table’s problems, what to do about each, its recommendations and its compression suggestions show here.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.canvas)
        }
    }

    private func facts(_ table: RedshiftHealthTable) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
            GridRow {
                fact("Size", RedshiftHealthFormat.megabytes(table.sizeMB))
                fact("Rows", RedshiftHealthFormat.number(table.rows))
                fact("Deleted, not vacuumed", RedshiftHealthFormat.number(table.deletedRows))
            }
            GridRow {
                fact("Unsorted", RedshiftHealthFormat.percent(table.unsortedPercent))
                fact("Sorting would speed scans by", RedshiftHealthFormat.percent(table.vacuumSortBenefit))
                fact("Statistics off by", RedshiftHealthFormat.percent(table.statsOff))
            }
            GridRow {
                fact("Row skew", table.rowSkew.map(RedshiftHealthText.ratio) ?? "—")
                fact("Sort key skew", table.sortKeySkew.map(RedshiftHealthText.ratio) ?? "—")
                fact("Share of capacity", RedshiftHealthFormat.percent(table.percentUsed))
            }
            GridRow {
                fact("Distribution", table.distribution.title)
                fact("Sort key", table.sortKey.title)
                fact("Encoded", table.encodingTitle.isEmpty ? "—" : table.encodingTitle)
            }
            GridRow {
                fact("Longest VARCHAR", table.maxVarchar.map { $0.formatted() } ?? "—")
                fact("Created", RedshiftHealthFormat.time(table.createTime))
                fact("Table ID", String(table.tableID))
            }
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            Text(value).font(.db(12)).monospacedDigit().textSelection(.enabled)
        }
    }

    @ViewBuilder private func problems(_ table: RedshiftHealthTable) -> some View {
        let problems = table.problems
        VStack(alignment: .leading, spacing: 8) {
            Text("Problems").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            if problems.isEmpty {
                Text("None that Table Health knows of.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            ForEach(problems) { problem in
                HStack(alignment: .top, spacing: 8) {
                    RedshiftHealthSeverityMark(severity: problem.severity)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(problem.finding).font(.db(12, .medium)).fixedSize(horizontal: false, vertical: true)
                        Text(problem.advice).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let fix = problem.fix {
                        Button(fixTitle(fix)) { perform(fix, on: table) }
                            .controlSize(.small)
                            .disabled(model.changeRefusal != nil)
                            .help(model.changeRefusal ?? fixTitle(fix))
                    }
                }
            }
        }
    }

    private func fixTitle(_ fix: RedshiftHealthProblem.Fix) -> String {
        switch fix {
        case .vacuum(let kind): "Vacuum \(kind.title)…"
        case .analyze: "Analyze…"
        case .analyzeCompression: "Analyze Compression…"
        }
    }

    private func perform(_ fix: RedshiftHealthProblem.Fix, on table: RedshiftHealthTable) {
        switch fix {
        case .vacuum(let kind): model.showVacuum(for: table.object, kind: kind)
        case .analyze: model.showAnalyze(for: table.object)
        case .analyzeCompression: model.showCompression(for: table.object)
        }
    }

    @ViewBuilder private func recommendations(_ table: RedshiftHealthTable) -> some View {
        if model.recommendations != nil {
            let found = model.recommendationRows.filter { $0.recommendation.tableID == table.tableID }
            VStack(alignment: .leading, spacing: 8) {
                Text("Recommendations").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                if found.isEmpty {
                    Text("Redshift’s Advisor recommends no change to it now.").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                ForEach(found) { row in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "lightbulb").foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.changeText).font(.db(12, .medium)).fixedSize(horizontal: false, vertical: true)
                            Text(row.recommendation.automaticSentence).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Apply…") { model.applyRecommendation(row) }
                            .controlSize(.small)
                            .disabled(model.changeRefusal != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder private func compression(_ table: RedshiftHealthTable) -> some View {
        if let finding = model.compressionFinding(for: table) {
            let refusal = model.encodingsRefusal(for: table)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Compression suggestions, \(finding.readAt.formatted(date: .omitted, time: .shortened))").font(.db(11, .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Copy") { model.copySuggestions(finding) }.controlSize(.small)
                    Button("Apply Encodings…") { Task { _ = await model.applyEncodings(for: table) } }
                        .controlSize(.small)
                        .disabled(refusal != nil)
                        .help(refusal ?? "Change the columns’ encodings in place, after a review")
                }
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 3) {
                    GridRow {
                        Text("Column").foregroundStyle(Theme.textTertiary)
                        Text("Suggested encoding").foregroundStyle(Theme.textTertiary)
                        Text("Space saved").foregroundStyle(Theme.textTertiary)
                    }
                    .font(.db(10.5))
                    ForEach(finding.suggestions) { suggestion in
                        GridRow {
                            Text(suggestion.column).font(.code(12))
                            Text(suggestion.encoding.uppercased()).font(.code(12))
                            Text(RedshiftHealthFormat.percent(suggestion.reductionPercent)).font(.db(12)).monospacedDigit()
                        }
                    }
                }
                if let refusal {
                    Text(refusal).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
