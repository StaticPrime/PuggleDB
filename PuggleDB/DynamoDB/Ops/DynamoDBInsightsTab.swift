import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's Contributor Insights tab: whether CloudWatch Contributor Insights is on for the table and each global
/// secondary index (and in which mode), turning it on (after saying that keys go to CloudWatch as plain text, and what
/// it costs) or off, and, for one that's on, its rules' top keys over a window: the most accessed and most throttled
/// partition keys and items (GetInsightRuleReport).
@Observable
final class DynamoDBInsightsModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    let table: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = DynamoDBOpsReading()
    private(set) var targets: [DynamoDBContributorInsights] = []
    /// The index whose reports show; nil for the table.
    var index: String? { didSet { if index != oldValue { readReports() } } }
    var window: DynamoDBMetricWindow = .hour { didSet { if window != oldValue { readReports() } } }
    private(set) var reports: [String: DynamoDBInsightReport] = [:]
    private(set) var reportProblems: [String: String] = [:]
    private(set) var isReadingReports = false
    private(set) var isWatching = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var reportTask: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false

    init(connection: DynamoDBOpenConnection, table: String, index: String? = nil) {
        self.connection = connection
        self.table = table
        self.index = index
    }

    var tabTitle: String { DynamoDBOpsTool.insights.title }
    var tabSymbol: String { DynamoDBOpsTool.insights.symbol }
    var tableName: String? { table }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBInsightsView(model: self)) }

    var refusal: String? { DynamoDBContributorInsightsReading.connectionRefusal(connection.profile) }

    func appeared() {
        guard !hasLoaded, refusal == nil else { return }
        hasLoaded = true
        refresh()
    }

    func close() {
        task?.cancel()
        reportTask?.cancel()
        watch?.cancel()
    }

    func refresh() {
        guard refusal == nil else { return }
        task?.cancel()
        task = Task { await read() }
    }

    /// Contributor Insights on the table and each of its global secondary indexes, then the chosen one's reports.
    func read() async {
        let table = table
        guard let found = await reading.read(on: connection, { client -> [DynamoDBContributorInsights] in
            let description = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)),
                                               connectionRegion: client.profile.effectiveRegion)
            return try await DynamoDBContributorInsightsReading.read(table: table, indexes: description.globalIndexNames, client: client)
        }) else { return }
        guard !Task.isCancelled else { return }
        targets = found
        if let index, !found.contains(where: { $0.indexName == index }) { self.index = nil }
        if found.contains(where: \.isChanging) { follow() }
        readReports()
    }

    /// The chosen table's or index's Contributor Insights.
    var current: DynamoDBContributorInsights? {
        targets.first { $0.indexName == index }
    }

    func readReports() {
        reportTask?.cancel()
        guard let current, current.isEnabled, let client = connection.session?.client else {
            reports = [:]
            reportProblems = [:]
            return
        }
        let (rules, window) = (current.rules, window)
        isReadingReports = true
        reportTask = Task {
            do {
                let found = try await DynamoDBContributorInsightsReading.reports(rules, window: window, client: client)
                guard !Task.isCancelled else { return }
                reports = found.reports
                reportProblems = found.problems
            } catch is CancellationError {
            } catch {
                if !connection.noteFailure(error) { reading.fail(DynamoDBOpenConnection.message(error)) }
            }
            isReadingReports = false
        }
    }

    /// Reads the chosen one again every few seconds until it's no longer turning on or off.
    private func follow() {
        guard watch == nil, let current, let client = connection.session?.client else { return }
        isWatching = true
        let (table, index) = (table, current.indexName)
        watch = Task { [weak self] in
            do {
                let settled = try await DynamoDBContributorInsightsReading.waitUntilSettled(table: table, index: index, client: client)
                guard let self else { return }
                if let place = targets.firstIndex(where: { $0.indexName == index }) {
                    var updated = settled
                    if updated.indexName == nil { updated.indexName = index }
                    targets[place] = updated
                }
                if settled.status == "FAILED" { notice = ("Contributor Insights couldn’t be turned on. " + (settled.failure ?? ""), true) }
                readReports()
            } catch is CancellationError {
            } catch {
                guard let self else { return }
                if !connection.noteFailure(error) { reading.fail(DynamoDBOpenConnection.message(error)) }
            }
            self?.isWatching = false
            self?.watch = nil
        }
    }

    // MARK: Changes

    func changeRefusal(enable: Bool) -> String? {
        if let refusal { return refusal }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        guard let current else { return "It isn’t read yet." }
        if current.isChanging { return "It’s \(current.statusWords.lowercased()). Wait until it’s done." }
        if enable, current.isEnabled { return "It’s on." }
        if !enable, !current.isEnabled, current.status != "FAILED" { return "It’s off." }
        return nil
    }

    func turnOn() {
        guard changeRefusal(enable: true) == nil else { return }
        let what = index.map { "the index \($0)" } ?? "“\(table)”"
        var mode = DynamoDBContributorInsightsMode.accessedAndThrottledKeys
        RelationalSheet.present("Turn On Contributor Insights", over: hostWindow) { closer in
            DynamoDBInsightsSheet(what: what, mode: Binding(get: { mode }, set: { mode = $0 }), cancel: { closer.close() }) { [weak self] in
                closer.close()
                self?.send(enable: true, mode: mode)
            }
        }
    }

    func turnOff() {
        guard changeRefusal(enable: false) == nil else { return }
        let what = index.map { "the index \($0)" } ?? "“\(table)”"
        Task {
            guard await ask("Turn off Contributor Insights for \(what)?", "DynamoDB deletes its CloudWatch rules, and their reports go with them.",
                            action: "Turn Off", over: hostWindow) else { return }
            send(enable: false, mode: nil)
        }
    }

    /// Turns it on (in `mode`) or off for the table or index shown, and follows the change.
    func send(enable: Bool, mode: DynamoDBContributorInsightsMode?) {
        guard let client = connection.session?.client else { return }
        let request = DynamoDBUpdateContributorInsightsRequest(tableName: table, indexName: index, enable: enable, mode: mode)
        Task {
            do {
                var changed = try await client.send(request)
                if changed.indexName == nil { changed.indexName = index }
                if let place = targets.firstIndex(where: { $0.indexName == index }) {
                    targets[place].status = changed.status
                    targets[place].mode = changed.mode ?? targets[place].mode
                }
                notice = (enable ? "Turning on Contributor Insights: its first reports come within a few minutes." : "Turning off Contributor Insights.", false)
                follow()
            } catch {
                if !connection.noteFailure(error) { notice = (DynamoDBOpenConnection.message(error), true) }
            }
        }
    }
}

struct DynamoDBInsightsView: View {
    @Bindable var model: DynamoDBInsightsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: (symbol: "tablecells", name: model.table), tool: DynamoDBOpsTool.insights.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read it again") { model.refresh() }.disabled(model.refusal != nil)
            }
            Divider()
            if let refusal = model.refusal {
                EmptyStateView(symbol: DynamoDBOpsTool.insights.symbol, title: "No Contributor Insights", message: refusal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                bar
                Divider()
                if let notice = model.notice {
                    NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                    Divider()
                }
                if let problem = model.reading.problem {
                    DynamoDBOpsProblemBar(text: problem) { model.refresh() }
                    Divider()
                }
                content
                Divider()
                RelationalStatusBar {
                    if model.reading.isReading || model.isReadingReports || model.isWatching { ProgressView().controlSize(.small) }
                    Text(statusWords).lineLimit(1)
                    Spacer()
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private var statusWords: String {
        guard let current = model.current else { return "" }
        let mode = current.mode.map { " · \($0.title.lowercased())" } ?? ""
        return "\(current.statusWords)\(mode)" + (current.lastUpdated.map { " · changed \(DynamoDBOpsText.time($0))" } ?? "")
    }

    private var bar: some View {
        RelationalToolFilterBar {
            Picker("Of", selection: $model.index) {
                ForEach(model.targets, id: \.indexName) { target in
                    Text((target.indexName.map { "Index \($0)" } ?? "Table \(model.table)") + " · \(target.statusWords)").tag(target.indexName)
                }
            }
            .fixedSize()
            Picker("Last", selection: $model.window) {
                ForEach(DynamoDBMetricWindow.allCases, id: \.self) { window in Text(window.title).tag(window) }
            }
            .fixedSize()
            Spacer(minLength: 0)
            BarButton(title: "Turn On…", symbol: "power", help: model.changeRefusal(enable: true) ?? "Turn on Contributor Insights",
                      isDisabled: model.changeRefusal(enable: true) != nil) { model.turnOn() }
            BarButton(title: "Turn Off…", symbol: "poweroff", help: model.changeRefusal(enable: false) ?? "Turn off Contributor Insights",
                      isDisabled: model.changeRefusal(enable: false) != nil) { model.turnOff() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let current = model.current, current.isEnabled {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                    ForEach(current.rules) { rule in
                        DynamoDBInsightRuleCard(rule: rule, report: model.reports[rule.name], problem: model.reportProblems[rule.name])
                    }
                }
                .padding(12)
            }
        } else if let current = model.current {
            EmptyStateView(symbol: DynamoDBOpsTool.insights.symbol, title: "Contributor Insights Is \(current.statusWords)",
                           message: current.failure ?? DynamoDBContributorInsightsReading.plaintextWarning + " " + DynamoDBContributorInsightsReading.costNote)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Group {
                if !model.reading.hasFinished { ProgressView().controlSize(.small) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One rule's top keys in a card: each key's values and count, with a bar for its share.
struct DynamoDBInsightRuleCard: View {
    let rule: DynamoDBContributorInsightsRule
    let report: DynamoDBInsightReport?
    let problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(rule.kind.title).font(.db(12.5, .semibold))
                Text(rule.kind.unit).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                Spacer()
                if let total = report?.aggregateValue { Text(DynamoDBOpsText.number(total)).font(.db(11, .medium)).foregroundStyle(Theme.textSecondary) }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.db(11)).foregroundStyle(Theme.warning)
            } else if let report {
                if report.contributors.isEmpty {
                    Text("No keys in this window.").font(.db(11)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    let top = report.contributors.map(\.total).max() ?? 1
                    ForEach(report.contributors) { contributor in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(contributor.keys.joined(separator: " · ")).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                                    .help(zip(report.keyLabels, contributor.keys).map { "\($0): \($1)" }.joined(separator: "\n"))
                                Spacer()
                                Text(DynamoDBOpsText.number(contributor.total)).font(.db(11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                            }
                            GeometryReader { proxy in
                                RoundedRectangle(cornerRadius: 2).fill(Theme.accent.opacity(0.5))
                                    .frame(width: max(proxy.size.width * contributor.total / max(top, 1), 2))
                            }
                            .frame(height: 4)
                        }
                        .contextMenu { Button("Copy Key") { DynamoDBOpsText.copy(contributor.keys.joined(separator: "\t")) } }
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}

/// Turn On Contributor Insights: the mode, what goes to CloudWatch, and what it costs.
struct DynamoDBInsightsSheet: View {
    let what: String
    @Binding var mode: DynamoDBContributorInsightsMode
    let cancel: () -> Void
    let turnOn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Turn on Contributor Insights for \(what)").font(.db(15, .bold))
            Picker("Report", selection: $mode) {
                ForEach(DynamoDBContributorInsightsMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.radioGroup)
            Label(DynamoDBContributorInsightsReading.plaintextWarning, systemImage: "exclamationmark.triangle.fill")
                .font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
            Text(DynamoDBContributorInsightsReading.costNote).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Turn On", action: turnOn).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
