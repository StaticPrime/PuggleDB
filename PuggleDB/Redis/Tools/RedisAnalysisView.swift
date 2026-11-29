import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// A Database Analysis tab (Tools area): New Report with its options, each node's progress while it runs, and the
/// report: a summary, keys and memory by type, the namespaces and keys that take the most, how soon keys expire and
/// the memory that frees up as they do, and tips. Earlier reports open from the picker in the header.
struct RedisAnalysisView: View {
    @Bindable var model: RedisAnalysisModel
    let app: AppModel
    @State private var showsOptions = false

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, database: model.database, tool: "Database Analysis") {
                trailing
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            }
            if let problem = model.reportProblem {
                NoticeBar(text: problem) { model.reportProblem = nil }
                Divider()
            }
            if model.isRunning {
                RedisAnalysisProgressView(progress: model.progress, cancel: model.cancel)
            } else if let report = model.report {
                RedisAnalysisReportView(model: model, report: report)
            } else {
                EmptyStateView(symbol: "chart.pie", title: "No Reports Yet",
                               message: "A report looks at up to \(RedisToolFormat.count(model.sampleSize)) keys of db\(model.database) on each primary: what types they are, the memory they use, the namespaces and keys that take the most, and how soon they expire, with tips.",
                               buttonTitle: model.canRun ? "New Report" : nil) { model.run() }
            }
        }
        .background(Theme.canvas)
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 6) {
            if !model.reports.isEmpty {
                Picker("Report", selection: Binding(get: { model.report?.id }, set: { model.open($0) })) {
                    ForEach(model.reports) { summary in
                        Text(Self.title(summary, settings: app.settings)).tag(Optional(summary.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(model.isRunning)
                .help("This database’s reports: the newest 5 are kept")
                IconButton(symbol: "trash", help: "Delete This Report", size: 24, iconSize: 12, isDisabled: model.report == nil || model.isRunning) {
                    model.deleteReport()
                }
            }
            BarButton(symbol: "slider.horizontal.3", help: "Options for the next report: which keys, the delimiter, the sample’s size",
                      isDisabled: model.isRunning) {
                showsOptions.toggle()
            }
            .popover(isPresented: $showsOptions, arrowEdge: .bottom) {
                RedisAnalysisOptionsView(model: model)
            }
            if model.isRunning {
                BarButton(title: "Stop", symbol: "stop.fill", help: "Stop the analysis") { model.cancel() }
            } else {
                BarButton(title: "New Report", symbol: "play.fill", help: "Analyze the database’s keys", isProminent: true, isDisabled: !model.canRun) {
                    model.run()
                }
            }
        }
        .fixedSize()
    }

    /// "2026-11-28 09:41:07.123 · 3,200 keys" (the date as the settings write it), and "filtered" for a report of
    /// some keys only.
    static func title(_ summary: RedisAnalysisReportSummary, settings: AppSettings) -> String {
        var title = settings.redisTimestamp(summary.createdAt) + " · " + RedisToolFormat.count(summary.keysSampled) + (summary.keysSampled == 1 ? " key" : " keys")
        if summary.isFiltered { title += " · filtered" }
        return title
    }
}

// MARK: Options

/// The next report's options: which keys, of which type, the delimiter namespaces are split at, and the sample's size.
private struct RedisAnalysisOptionsView: View {
    @Bindable var model: RedisAnalysisModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Next Report").font(.db(13, .semibold))
            FieldRow("Keys", width: 84) {
                TextField("Every key", text: $model.pattern)
                    .font(.code(12))
                    .textFieldStyle(.roundedBorder)
                    .help("A pattern such as user:* analyzes only the keys it matches")
            }
            FieldRow("Type", width: 84) {
                Picker("Type", selection: $model.typeFilter) {
                    Text("Every type").tag(RedisKeyType?.none)
                    Divider()
                    ForEach(RedisKeyType.filterable, id: \.rawValue) { type in
                        Text(type.displayName).tag(Optional(type))
                    }
                }
                .labelsHidden()
                .disabled(!model.canFilterByType)
                .help(model.canFilterByType ? "Analyze keys of one type only" : "Analyzing one type of key needs Redis 6.0 or later.")
            }
            FieldRow("Namespaces", width: 84) {
                Picker("Namespaces", selection: $model.delimiter) {
                    ForEach(model.delimiters, id: \.self) { delimiter in
                        Text("Split at “\(delimiter)”").tag(delimiter)
                    }
                }
                .labelsHidden()
                .help("Key names are grouped by what comes before this, as the Browser’s tree groups them")
            }
            FieldRow("Sample", width: 84) {
                Picker("Sample", selection: $model.sampleSize) {
                    ForEach(RedisAnalysisModel.sampleSizes, id: \.self) { size in
                        Text("Up to \(RedisToolFormat.count(size)) keys per primary").tag(size)
                    }
                }
                .labelsHidden()
            }
            Text("Larger samples take longer and ask more of the server. A report of some keys only counts those, so its numbers aren’t scaled up to the whole database.")
                .font(.db(11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("New Report") { model.run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canRun)
            }
        }
        .padding(14)
        .frame(width: 380)
    }
}

// MARK: Progress

/// A report in the making: how much is done, and what each node is doing.
private struct RedisAnalysisProgressView: View {
    let progress: RedisAnalysisProgress?
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Text("Analyzing…").font(.db(16, .semibold)).foregroundStyle(Theme.textPrimary)
            ProgressView(value: progress?.fraction ?? 0)
                .frame(width: 360)
            Text(summary).font(.db(12)).foregroundStyle(Theme.textSecondary).monospacedDigit()
            if let nodes = progress?.nodes, nodes.count > 1 || nodes.first?.phase == .failed {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    ForEach(nodes) { node in
                        GridRow {
                            Text(node.node.address).font(.code(11))
                            Text(Self.phase(node)).font(.db(11.5)).foregroundStyle(node.phase == .failed ? Theme.danger : Theme.textSecondary)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
            }
            Button("Stop", action: cancel)
                .keyboardShortcut(.cancelAction)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var summary: String {
        guard let progress else { return "Starting…" }
        if progress.nodes.count == 1, let node = progress.nodes.first { return Self.phase(node) }
        let measured = progress.keysMeasured
        return "\(RedisToolFormat.count(measured)) \(measured == 1 ? "key" : "keys") measured on \(progress.nodes.count) primaries"
    }

    static func phase(_ node: RedisAnalysisProgress.Node) -> String {
        switch node.phase {
        case .waiting: "Waiting…"
        case .counting: "Counting keys…"
        case .scanning: "Finding keys: \(RedisToolFormat.count(node.keysFound)) so far…"
        case .measuring: "Measuring keys: \(RedisToolFormat.count(node.keysMeasured)) of \(RedisToolFormat.count(node.keysFound))…"
        case .reviewing: "Looking for tips…"
        case .finished: "Done: \(RedisToolFormat.count(node.keysMeasured)) keys"
        case .failed: node.problem ?? "Couldn’t be analyzed."
        }
    }
}

// MARK: The report

/// A report: its summary, then each section.
private struct RedisAnalysisReportView: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(coverageLine)
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    tiles
                    notes
                    RedisAnalysisTypesCard(model: model, report: report).id("types")
                    RedisAnalysisNamespacesCard(model: model, report: report).id("namespaces")
                    RedisAnalysisTopKeysCard(model: model, report: report).id("topKeys")
                    RedisAnalysisExpiryCard(model: model, report: report).id("expiry")
                    RedisAnalysisMemoryFreedCard(model: model, report: report).id("freed")
                    tips.id("tips")
                }
                .padding(14)
            }
            .onAppear { scroll(proxy) }
            .onChange(of: model.scrollTarget) { scroll(proxy) }
        }
    }

    /// Scrolls to the section asked for, once the report is laid out.
    private func scroll(_ proxy: ScrollViewProxy) {
        guard let target = model.scrollTarget else { return }
        model.scrollTarget = nil
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            proxy.scrollTo(target, anchor: .top)
        }
    }

    /// "3,200 of 3,200 keys sampled (all of them), analyzed Today, 09:41 in 0.4 s."
    private var coverageLine: String {
        var line = "\(RedisToolFormat.count(report.keysSampled)) \(report.keysSampled == 1 ? "key" : "keys") sampled"
        if let total = report.totalKeys {
            if report.nodes.allSatisfy(\.isComplete) && !report.isFiltered {
                line += " — every key in db\(report.database)"
            } else if let coverage = report.coverage {
                line += " of \(RedisToolFormat.count(total)) in db\(report.database) (\(coverage < 0.01 && coverage > 0 ? "under 1" : String(Int((coverage * 100).rounded())))%)"
            }
        }
        line += ", analyzed \(model.connection.workspace?.app.settings.redisTimestamp(report.createdAt) ?? "") in \(report.duration.formatted(.number.precision(.fractionLength(0...1)))) s."
        line += " Namespaces split at “\(report.delimiter)”."
        return line
    }

    private var tiles: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
            RedisStatTile(label: "Keys in db\(report.database)", value: report.totalKeys.map(RedisToolFormat.count) ?? "Unknown",
                          detail: "\(RedisToolFormat.count(report.keysSampled)) sampled", symbol: "key")
            let memory = report.estimate(report.totalMemory, extrapolated: model.extrapolatesTypes)
            RedisStatTile(label: "Memory", value: report.memoryMeasured ? memory.text(RedisToolFormat.bytes) : "Not measured",
                          detail: report.memoryMeasured ? (memory.isExtrapolated ? "Estimated for every key" : "Used by the keys sampled")
                              : "The server didn’t answer MEMORY USAGE.",
                          symbol: "memorychip")
            let expiring = report.expiration.filter(\.expiry.isExpiring).reduce(0) { $0 + $1.keys }
            RedisStatTile(label: "Expiring", value: RedisToolFormat.count(expiring),
                          detail: report.keysSampled > 0 ? "\(RedisToolFormat.percent(Double(expiring) / Double(report.keysSampled) * 100)) of the keys sampled" : nil,
                          symbol: "timer")
            if let biggest = report.topKeysByMemory.first, let memory = biggest.memory {
                RedisStatTile(label: "Biggest Key", value: RedisToolFormat.bytes(memory), detail: biggest.key.text, symbol: "arrow.up.right.square")
            } else {
                RedisStatTile(label: "Types", value: "\(report.types.count)", detail: report.types.prefix(3).map(\.type.displayName).joined(separator: ", "),
                              symbol: "square.stack.3d.up")
            }
        }
    }

    @ViewBuilder private var notes: some View {
        let lines = noteLines
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { line in
                    Label(line, systemImage: "info.circle")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var noteLines: [String] {
        var lines: [String] = []
        if report.isFiltered {
            var filter: [String] = []
            if let pattern = report.pattern { filter.append("matching “\(RedisKey(pattern).text)”") }
            if let type = report.type { filter.append("of type \(type.displayName)") }
            lines.append("Only keys \(filter.joined(separator: " and ")) were analyzed, so the numbers aren’t scaled up to the whole database.")
        }
        if report.estimatedMemoryKeys > 0 {
            lines.append("\(report.estimatedMemoryKeys) \(report.estimatedMemoryKeys == 1 ? "key was" : "keys were") too big to measure exactly without holding up the server; their memory is estimated from a sample of their elements.")
        }
        for node in report.nodes {
            if let problem = node.problem { lines.append("\(node.address) couldn’t be analyzed: \(problem)") }
        }
        return lines
    }

    @ViewBuilder private var tips: some View {
        RedisReportCard(title: "Tips", subtitle: report.recommendations.isEmpty ? nil : "Also in the Tips pane") {
            if report.recommendations.isEmpty {
                Text("Nothing to improve came up in the sample.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(report.recommendations) { recommendation in
                        RedisTipCard(recommendation: recommendation)
                    }
                }
            }
        }
    }
}

// MARK: Types

/// Keys and memory by type: a donut of each, and a legend that's also their table.
private struct RedisAnalysisTypesCard: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport

    var body: some View {
        let slices = RedisAnalysisTypeSlice.slices(of: report)
        RedisReportCard(title: "Keys and Memory by Type") {
            if report.canExtrapolate { RedisExtrapolationToggle(isOn: $model.extrapolatesTypes) }
        } content: {
            if slices.isEmpty {
                Text("The sample has no keys.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 24) { donuts(slices); legend(slices) }
                    VStack(alignment: .leading, spacing: 16) { donuts(slices); legend(slices) }
                }
            }
        }
    }

    private func donuts(_ slices: [RedisAnalysisTypeSlice]) -> some View {
        HStack(spacing: 18) {
            if report.memoryMeasured {
                RedisTypeDonut(title: "Memory", slices: slices, value: { Double($0.memory) },
                               format: { estimate($0).text(RedisToolFormat.bytes) })
            }
            RedisTypeDonut(title: "Keys", slices: slices, value: { Double($0.keys) },
                           format: { estimate($0).text(RedisToolFormat.count) })
        }
    }

    private func estimate(_ value: Double) -> RedisAnalysisEstimate {
        report.estimate(Int64(value.rounded()), extrapolated: model.extrapolatesTypes)
    }

    private func legend(_ slices: [RedisAnalysisTypeSlice]) -> some View {
        let totalKeys = max(slices.reduce(0) { $0 + $1.keys }, 1)
        let totalMemory = max(slices.reduce(Int64(0)) { $0 + $1.memory }, 1)
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
            GridRow {
                Text("Type")
                Text("Keys").gridColumnAlignment(.trailing)
                Text("")
                if report.memoryMeasured {
                    Text("Memory").gridColumnAlignment(.trailing)
                    Text("")
                }
            }
            .font(.db(10.5, .medium))
            .foregroundStyle(Theme.textTertiary)
            ForEach(slices) { slice in
                GridRow {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(slice.color).frame(width: 10, height: 10)
                        Text(slice.title).foregroundStyle(Theme.textPrimary)
                            .help(slice.type == nil ? slice.names.joined(separator: ", ") : slice.title)
                    }
                    Text(report.estimate(slice.keys, extrapolated: model.extrapolatesTypes).text(RedisToolFormat.count))
                    Text(RedisToolFormat.percent(Double(slice.keys) / Double(totalKeys) * 100)).foregroundStyle(Theme.textTertiary)
                    if report.memoryMeasured {
                        Text(report.estimate(slice.memory, extrapolated: model.extrapolatesTypes).text(RedisToolFormat.bytes))
                        Text(RedisToolFormat.percent(Double(slice.memory) / Double(totalMemory) * 100)).foregroundStyle(Theme.textTertiary)
                    }
                }
                .font(.db(12).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}

/// A donut of a type split: slices in the types' fixed order, with a gap between them; pointing at a slice names it and
/// gives its value in the middle.
private struct RedisTypeDonut: View {
    let title: String
    let slices: [RedisAnalysisTypeSlice]
    let value: (RedisAnalysisTypeSlice) -> Double
    let format: (Double) -> String
    @State private var angle: Double?

    var body: some View {
        let total = slices.reduce(0) { $0 + value($1) }
        Chart(slices) { slice in
            SectorMark(angle: .value(title, value(slice)), innerRadius: .ratio(0.64), angularInset: 1.2)
                .foregroundStyle(slice.color)
                .cornerRadius(2.5)
                .opacity(selected == nil || selected?.id == slice.id ? 1 : 0.4)
                .accessibilityLabel(slice.title)
                .accessibilityValue(format(value(slice)))
        }
        .chartLegend(.hidden)
        .chartAngleSelection(value: $angle)
        .chartBackground { proxy in
            GeometryReader { geometry in
                if let plot = proxy.plotFrame {
                    let frame = geometry[plot]
                    VStack(spacing: 1) {
                        Text(selected?.title ?? title).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        Text(format(selected.map(value) ?? total)).font(.db(14, .semibold).monospacedDigit()).foregroundStyle(Theme.textPrimary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                        if let selected, total > 0 {
                            Text(RedisToolFormat.percent(value(selected) / total * 100)).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .frame(width: frame.width * 0.56)
                    .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .frame(width: 168, height: 168)
    }

    /// The slice under the pointer: the one whose share of the circle holds the angle.
    private var selected: RedisAnalysisTypeSlice? {
        guard let angle else { return nil }
        var running = 0.0
        for slice in slices {
            running += value(slice)
            if angle <= running { return slice }
        }
        return nil
    }
}

// MARK: Namespaces

/// A namespace's row, or one of its types' beneath it.
nonisolated private struct RedisNamespaceRow: Identifiable, Sendable {
    let id: String
    let pattern: String
    let namespace: RedisAnalysisReport.Namespace
    /// The type of a row beneath a namespace; nil for the namespace's own row.
    let type: RedisKeyType?
    let types: [RedisKeyType]
    let memory: Double
    let keys: Double
    var children: [RedisNamespaceRow]
}

/// The namespaces that take the most memory, or have the most keys, each with its types beneath it.
private struct RedisAnalysisNamespacesCard: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport
    @State private var sortOrder = [KeyPathComparator(\RedisNamespaceRow.memory, order: .reverse)]
    @State private var selection: Set<RedisNamespaceRow.ID> = []

    var body: some View {
        let rows = self.rows.sorted(using: sortOrder)
        RedisReportCard(title: "Top Namespaces", subtitle: "The \(RedisAnalysisReport.topLimit) biggest, split at “\(report.delimiter)”") {
            HStack(spacing: 10) {
                if report.canExtrapolate { RedisExtrapolationToggle(isOn: $model.extrapolatesNamespaces) }
                Picker("Rank", selection: Binding(get: { model.namespaceOrder }, set: { order in
                    model.namespaceOrder = order
                    sortOrder = [order == .memory ? KeyPathComparator(\RedisNamespaceRow.memory, order: .reverse)
                                    : KeyPathComparator(\RedisNamespaceRow.keys, order: .reverse)]
                })) {
                    ForEach(RedisAnalysisModel.NamespaceOrder.allCases) { order in Text(order.title).tag(order) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!report.memoryMeasured)
            }
        } content: {
            if rows.isEmpty {
                Text("No key name in the sample holds “\(report.delimiter)”, so there are no namespaces. A report split at another delimiter (in its options) may find some.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Table(of: RedisNamespaceRow.self, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Key Pattern", value: \.pattern) { row in
                        Text(row.type == nil ? row.pattern : row.type?.displayName ?? "")
                            .font(row.type == nil ? .code(11.5) : .db(11.5))
                            .foregroundStyle(row.type == nil ? Theme.textPrimary : Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.pattern)
                    }
                    .width(min: 120, ideal: 200)
                    TableColumn("Types") { row in
                        HStack(spacing: 6) {
                            ForEach(row.types.prefix(4), id: \.rawValue) { RedisTypeBadge(type: $0) }
                            if row.types.count > 4 { Text("+\(row.types.count - 4)").font(.db(11)).foregroundStyle(Theme.textTertiary) }
                        }
                    }
                    .width(min: 90, ideal: 170)
                    TableColumn("Memory", value: \.memory) { row in
                        Text(report.memoryMeasured ? estimate(row.memory).text(RedisToolFormat.bytes) : "—")
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("Keys", value: \.keys) { row in
                        Text(estimate(row.keys).text(RedisToolFormat.count))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .width(min: 50, ideal: 70)
                } rows: {
                    ForEach(rows) { row in
                        if row.children.isEmpty {
                            TableRow(row)
                        } else {
                            DisclosureTableRow(row) {
                                ForEach(row.children) { TableRow($0) }
                            }
                        }
                    }
                }
                .font(.db(12))
                .frame(height: CGFloat(min(max(rows.count, 3), 12)) * 24 + 30)
                .contextMenu(forSelectionType: RedisNamespaceRow.ID.self) { ids in
                    if let row = allRows.first(where: { ids.contains($0.id) }) {
                        Button("Show Keys in the Browser") { model.openNamespace(row.namespace, type: row.type) }
                        Button("Copy Pattern") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.pattern, forType: .string)
                        }
                    }
                } primaryAction: { ids in
                    if let row = allRows.first(where: { ids.contains($0.id) }) { model.openNamespace(row.namespace, type: row.type) }
                }
                Text("Double-click a namespace to list its keys in the Browser.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func estimate(_ value: Double) -> RedisAnalysisEstimate {
        report.estimate(Int64(value.rounded()), extrapolated: model.extrapolatesNamespaces)
    }

    private var rows: [RedisNamespaceRow] {
        let namespaces = model.namespaceOrder == .memory && report.memoryMeasured ? report.namespacesByMemory : report.namespacesByKeys
        return namespaces.map { namespace in
            let pattern = RedisKey(namespace.pattern(delimiter: report.delimiter)).text
            let children = namespace.types.count > 1 ? namespace.types.map { part in
                RedisNamespaceRow(id: pattern + "\u{0}" + part.type.rawValue, pattern: pattern, namespace: namespace, type: part.type, types: [part.type],
                                  memory: Double(part.memory), keys: Double(part.keys), children: [])
            } : []
            return RedisNamespaceRow(id: pattern, pattern: pattern, namespace: namespace, type: nil, types: namespace.types.map(\.type),
                                     memory: Double(namespace.memory), keys: Double(namespace.keys), children: children)
        }
    }

    private var allRows: [RedisNamespaceRow] { rows.flatMap { [$0] + $0.children } }
}

// MARK: Top keys

/// A key in the top keys' table.
nonisolated private struct RedisTopKeyRow: Identifiable, Sendable {
    let key: RedisAnalysisKey
    let name: String
    let memory: Int64
    let length: Int64
    /// Seconds to live, or `Int64.max` for a key that never expires (so they sort last).
    let ttlOrder: Int64

    var id: Data { key.name }

    init(_ key: RedisAnalysisKey) {
        self.key = key
        name = key.key.text
        memory = key.memory ?? -1
        length = key.length ?? -1
        ttlOrder = key.ttl < 0 ? .max : key.ttl
    }
}

/// The 15 keys that take the most memory, or the 15 longest: real keys, never scaled up. Double-clicking one opens it in
/// the Browser.
private struct RedisAnalysisTopKeysCard: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport
    @State private var sortOrder = [KeyPathComparator(\RedisTopKeyRow.memory, order: .reverse)]
    @State private var selection: Set<RedisTopKeyRow.ID> = []

    /// A key this big is worth splitting.
    static let bigMemory: Int64 = 5_000_000
    /// A collection this long is worth splitting.
    static let longLength: Int64 = 5_000

    var body: some View {
        let source = model.topKeyOrder == .memory && report.memoryMeasured ? report.topKeysByMemory : report.topKeysByLength
        let rows = source.map(RedisTopKeyRow.init).sorted(using: sortOrder)
        RedisReportCard(title: rows.count >= RedisAnalysisReport.topLimit ? "Top \(RedisAnalysisReport.topLimit) Keys" : "Top Keys",
                        subtitle: "Real keys from the sample") {
            Picker("Rank", selection: Binding(get: { model.topKeyOrder }, set: { order in
                model.topKeyOrder = order
                sortOrder = [order == .memory ? KeyPathComparator(\RedisTopKeyRow.memory, order: .reverse)
                                : KeyPathComparator(\RedisTopKeyRow.length, order: .reverse)]
            })) {
                ForEach(RedisAnalysisModel.TopKeyOrder.allCases) { order in Text(order.title).tag(order) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(!report.memoryMeasured)
        } content: {
            if rows.isEmpty {
                Text("The sample has no keys.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                Table(rows, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("Type") { row in RedisTypeBadge(type: row.key.type) }
                        .width(min: 70, ideal: 90)
                    TableColumn("Key", value: \.name) { row in
                        Text(row.name).font(.code(11.5)).lineLimit(1).truncationMode(.middle).help(row.name)
                    }
                    .width(min: 160, ideal: 300)
                    TableColumn("Time to Live", value: \.ttlOrder) { row in
                        Text(RedisToolFormat.ttl(row.key.expiry)).foregroundStyle(row.key.ttl < 0 ? Theme.textTertiary : Theme.textSecondary)
                    }
                    .width(min: 70, ideal: 95)
                    TableColumn("Memory", value: \.memory) { row in
                        let big = row.memory >= Self.bigMemory
                        Text(row.memory < 0 ? "—" : (row.key.memoryIsEstimate ? "~" : "") + RedisToolFormat.bytes(row.memory))
                            .monospacedDigit()
                            .foregroundStyle(big ? Theme.warning : Theme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .help(big ? "A key this big is slow to read, copy or delete: consider splitting it." : row.memory < 0 ? "" : "\(RedisToolFormat.count(row.memory)) bytes")
                    }
                    .width(min: 70, ideal: 95)
                    TableColumn("Length", value: \.length) { row in
                        let long = row.length >= Self.longLength && [.hash, .list, .set, .sortedSet].contains(row.key.type)
                        Text(row.length < 0 ? "—" : RedisToolFormat.count(row.length))
                            .monospacedDigit()
                            .foregroundStyle(long ? Theme.warning : Theme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .help(long ? "A collection this long is slow to read whole: consider splitting it." : Self.lengthHelp(row.key.type))
                    }
                    .width(min: 60, ideal: 85)
                }
                .font(.db(12))
                .frame(height: CGFloat(min(max(rows.count, 3), 15)) * 24 + 30)
                .contextMenu(forSelectionType: RedisTopKeyRow.ID.self) { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) {
                        Button("Open in the Browser") { model.openKey(row.key.name) }
                        Button("Copy Key Name") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.name, forType: .string)
                        }
                    }
                } primaryAction: { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { model.openKey(row.key.name) }
                }
                Text("Double-click a key to open it in the Browser.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    /// What a type's length counts.
    static func lengthHelp(_ type: RedisKeyType) -> String {
        switch type {
        case .string: "Bytes"
        case .hash: "Fields"
        case .list, .set, .sortedSet, .vectorSet: "Elements"
        case .stream: "Entries"
        case .json: "Top-level members"
        case .timeSeries: "Samples"
        default: ""
        }
    }
}

// MARK: Expiry

/// One bar of the time to live chart.
private struct RedisExpiryBar: Identifiable {
    let expiry: RedisAnalysisExpiry
    let value: Double
    let keys: Int
    let memory: Int64
    var id: RedisAnalysisExpiry { expiry }
}

/// How soon keys expire: memory (or keys) in each bucket, keys that never expire set apart in gray.
private struct RedisAnalysisExpiryCard: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport
    @State private var selected: String?

    var body: some View {
        let measure = report.memoryMeasured ? model.expiryMeasure : .keys
        let bars = report.expiration.map { group in
            RedisExpiryBar(expiry: group.expiry, value: Double(measure == .memory ? group.memory : Int64(group.keys)), keys: group.keys, memory: group.memory)
        }
        let expiring = bars.filter(\.expiry.isExpiring)
        let never = bars.first { !$0.expiry.isExpiring }
        let top = max((model.showsNoExpiry ? bars : expiring).map(\.value).max() ?? 0, 1)
        RedisReportCard(title: "Time to Live", subtitle: "How soon the sampled keys expire") {
            HStack(spacing: 10) {
                if report.canExtrapolate { RedisExtrapolationToggle(isOn: $model.extrapolatesExpiry) }
                Toggle("No Expiry", isOn: $model.showsNoExpiry)
                    .toggleStyle(.checkbox)
                    .font(.db(11))
                    .help("Show the keys that never expire, set apart")
                Picker("Count", selection: $model.expiryMeasure) {
                    ForEach(RedisAnalysisModel.ExpiryMeasure.allCases) { measure in Text(measure.title).tag(measure) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!report.memoryMeasured)
            }
        } content: {
            HStack(alignment: .bottom, spacing: 10) {
                chart(expiring, top: top, measure: measure, color: Theme.accent)
                if model.showsNoExpiry, let never {
                    Rectangle().fill(Theme.divider).frame(width: 1, height: 150)
                    chart([never], top: top, measure: measure, color: RedisChartColors.other)
                        .frame(width: 96)
                }
            }
            Text(caption(expiring, measure: measure)).font(.db(11)).foregroundStyle(Theme.textTertiary)
        }
    }

    private func chart(_ bars: [RedisExpiryBar], top: Double, measure: RedisAnalysisModel.ExpiryMeasure, color: Color) -> some View {
        Chart {
            ForEach(bars) { bar in
                BarMark(x: .value("Expires", bar.expiry.displayName), y: .value(measure.title, scaled(bar.value)), width: .fixed(min(24, 400 / CGFloat(max(bars.count, 1)))))
                    .foregroundStyle(color.opacity(selected == nil || selected == bar.expiry.displayName ? 1 : 0.45))
                    .cornerRadius(3)
                    .annotation(position: .top, spacing: 3) {
                        if selected == bar.expiry.displayName {
                            Text(text(bar, measure: measure)).font(.db(10.5).monospacedDigit()).foregroundStyle(Theme.textPrimary)
                        }
                    }
            }
        }
        .chartYScale(domain: 0...(ticks(top, measure: measure).last ?? 1))
        .chartYAxis {
            AxisMarks(position: .leading, values: ticks(top, measure: measure)) { value in
                AxisGridLine().foregroundStyle(Theme.divider)
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(measure == .memory ? RedisChartAxis.bytes(number) : RedisToolFormat.compact(number)).font(.db(10))
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks { _ in
                AxisValueLabel().font(.db(10))
            }
        }
        .chartXSelection(value: $selected)
        .frame(height: 170)
    }

    /// The value axis' ticks: bytes or counts, up to the tallest bar.
    private func ticks(_ top: Double, measure: RedisAnalysisModel.ExpiryMeasure) -> [Double] {
        measure == .memory ? RedisChartAxis.byteTicks(upTo: scaled(top)) : RedisChartAxis.countTicks(upTo: scaled(top))
    }

    private func scaled(_ value: Double) -> Double {
        report.estimate(Int64(value.rounded()), extrapolated: model.extrapolatesExpiry).value
    }

    private func text(_ bar: RedisExpiryBar, measure: RedisAnalysisModel.ExpiryMeasure) -> String {
        let keys = report.estimate(bar.keys, extrapolated: model.extrapolatesExpiry).text(RedisToolFormat.count)
        guard measure == .memory else { return keys + (bar.keys == 1 ? " key" : " keys") }
        return report.estimate(bar.memory, extrapolated: model.extrapolatesExpiry).text(RedisToolFormat.bytes) + " · " + keys + (bar.keys == 1 ? " key" : " keys")
    }

    private func caption(_ expiring: [RedisExpiryBar], measure: RedisAnalysisModel.ExpiryMeasure) -> String {
        let keys = expiring.reduce(0) { $0 + $1.keys }
        var caption = keys == 0 ? "No key in the sample has a time to live."
            : "Point at a bar to read it. \(report.estimate(keys, extrapolated: model.extrapolatesExpiry).text(RedisToolFormat.count)) \(keys == 1 ? "key expires" : "keys expire") in all."
        if !model.showsNoExpiry, let never = report.expiration.first(where: { !$0.expiry.isExpiring }), never.keys > 0 {
            let amount = measure == .memory ? report.estimate(never.memory, extrapolated: model.extrapolatesExpiry).text(RedisToolFormat.bytes)
                : report.estimate(never.keys, extrapolated: model.extrapolatesExpiry).text(RedisToolFormat.count) + (never.keys == 1 ? " key" : " keys")
            caption += " Keys that never expire hold \(amount) (tick No Expiry to show them)."
        }
        return caption
    }
}

/// A step of the memory freed chart.
private struct RedisFreedPoint: Identifiable {
    let label: String
    let memory: Double
    var id: String { label }
}

/// The memory that frees up as keys expire: how much is gone within an hour, four hours, a day, a week, a month.
private struct RedisAnalysisMemoryFreedCard: View {
    @Bindable var model: RedisAnalysisModel
    let report: RedisAnalysisReport
    @State private var selected: String?

    var body: some View {
        let points = self.points
        RedisReportCard(title: "Memory Freed over Time", subtitle: "As keys expire") {
            if report.canExtrapolate { RedisExtrapolationToggle(isOn: $model.extrapolatesExpiry) }
        } content: {
            if !report.memoryMeasured {
                Text("The server didn’t measure memory, so this can’t be shown.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else if (points.last?.memory ?? 0) == 0 {
                Text("No key in the sample expires, so no memory frees up by itself.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                Chart {
                    ForEach(points) { point in
                        AreaMark(x: .value("Within", point.label), y: .value("Memory", point.memory))
                            .foregroundStyle(Theme.accent.opacity(0.1))
                            .interpolationMethod(.stepEnd)
                        LineMark(x: .value("Within", point.label), y: .value("Memory", point.memory))
                            .foregroundStyle(Theme.accent)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                            .interpolationMethod(.stepEnd)
                        if selected == point.label {
                            PointMark(x: .value("Within", point.label), y: .value("Memory", point.memory))
                                .foregroundStyle(Theme.accent)
                                .symbolSize(50)
                                .annotation(position: .top) {
                                    Text(prefix + RedisToolFormat.bytes(point.memory)).font(.db(10.5).monospacedDigit()).foregroundStyle(Theme.textPrimary)
                                }
                        }
                    }
                }
                .chartYScale(domain: 0...(RedisChartAxis.byteTicks(upTo: points.last?.memory ?? 1).last ?? 1))
                .chartYAxis {
                    AxisMarks(position: .leading, values: RedisChartAxis.byteTicks(upTo: points.last?.memory ?? 1)) { value in
                        AxisGridLine().foregroundStyle(Theme.divider)
                        AxisValueLabel { if let number = value.as(Double.self) { Text(RedisChartAxis.bytes(number)).font(.db(10)) } }
                    }
                }
                .chartXAxis { AxisMarks { _ in AxisValueLabel().font(.db(10)) } }
                .chartXSelection(value: $selected)
                .frame(height: 150)
                Text(summary(points)).font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private var prefix: String { report.canExtrapolate && model.extrapolatesExpiry ? "~" : "" }

    /// The memory freed by the end of each expiring bucket, added up.
    private var points: [RedisFreedPoint] {
        let labels: [RedisAnalysisExpiry: String] = [
            .underOneHour: "1 hour", .oneToFourHours: "4 hours", .fourToTwelveHours: "12 hours", .twelveToTwentyFourHours: "1 day",
            .oneToSevenDays: "1 week", .sevenToThirtyDays: "30 days", .overThirtyDays: "Later",
        ]
        var running: Int64 = 0
        return report.expiration.filter(\.expiry.isExpiring).map { group in
            running += group.memory
            return RedisFreedPoint(label: labels[group.expiry] ?? group.expiry.displayName,
                                   memory: report.estimate(running, extrapolated: model.extrapolatesExpiry).value)
        }
    }

    private func summary(_ points: [RedisFreedPoint]) -> String {
        guard let day = points.first(where: { $0.label == "1 day" }), let all = points.last else { return "" }
        return "\(prefix)\(RedisToolFormat.bytes(day.memory)) frees up within a day, \(prefix)\(RedisToolFormat.bytes(all.memory)) in all."
    }
}
