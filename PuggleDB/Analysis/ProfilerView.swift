import AppKit
import PuggleDBKit
import SwiftUI

/// The Query Profiler tab: the profiler's switch, the recorded queries grouped and sorted, and the selected group's
/// runs with what to do with its query.
struct ProfilerView: View {
    @Bindable var model: ProfilerModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.database, tool: "Query Profiler") {
                SegmentedPicker("Profiler", selection: $model.level, options: [
                    (value: ProfilerModel.Level.off, label: "Off"),
                    (value: ProfilerModel.Level.slow, label: "Slow Operations"),
                    (value: ProfilerModel.Level.all, label: "Every Operation"),
                ])
                .labelsHidden()
                .layoutPriority(1)
                .disabled(model.isReadOnly)
                .onChange(of: model.level) { old, new in if model.status.map({ $0.level != new.rawValue }) ?? true, old != new { model.applyLevel() } }
                if model.level == .slow {
                    TextField("100", value: $model.slowMS, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 60)
                        .onSubmit { model.applyLevel() }
                    Text("ms").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read what the profiler recorded again") { model.load() }
            }
            Divider()
            HStack(spacing: 12) {
                Picker("Group", selection: $model.grouping) {
                    Text("By query shape").tag(ProfiledQueryGroup.Grouping.shape)
                    Text("By exact query").tag(ProfiledQueryGroup.Grouping.exact)
                }
                .fixedSize()
                Picker("Sort by", selection: $model.order) {
                    ForEach(ProfilerModel.Order.allCases) { order in Text(order.rawValue).tag(order) }
                }
                .fixedSize()
                Picker("Collection", selection: $model.collection) {
                    Text("Every collection").tag(String?.none)
                    ForEach(model.collectionNames, id: \.self) { name in Text(name).tag(Optional(name)) }
                }
                .fixedSize()
                .onChange(of: model.collection) { _, _ in model.load() }
                Picker("From", selection: $model.window) {
                    ForEach(ProfilerModel.Window.allCases) { window in Text(window.rawValue).tag(window) }
                }
                .fixedSize()
                .onChange(of: model.window) { _, _ in model.load() }
                Spacer()
                if model.isLoading { ProgressView().controlSize(.small) }
            }
            .font(.db(12))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.bar)
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if model.operations.isEmpty && !model.isLoading {
                EmptyStateView(symbol: "stopwatch", title: "Nothing Recorded",
                               message: model.level == .off
                                   ? "The profiler is off. Turn it on to record slow operations (or every one), then run your app’s queries."
                                   : "Nothing has been recorded yet. Queries the profiler records show here, grouped.")
            } else {
                VSplitView {
                    groupTable.frame(minHeight: 160, idealHeight: 260)
                    GroupDetail(model: model).frame(minHeight: 200)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { if model.status == nil { model.load() } }
    }

    private var groupTable: some View {
        Table(model.groups, selection: $model.selectedGroupID) {
            TableColumn("Kind") { group in Text(group.kind) }.width(min: 60, ideal: 80)
            TableColumn("Collection") { group in Text(group.namespace).font(.code(11.5)) }.width(min: 90, ideal: 150)
            TableColumn("Query") { group in
                Text(ShellSyntax.format(.document(group.command))).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            TableColumn("Count") { group in Text(group.count.formatted()).monospacedDigit() }.width(min: 50, ideal: 60)
            TableColumn("Average") { group in Text(Self.ms(group.averageMS)).monospacedDigit() }.width(min: 60, ideal: 80)
            TableColumn("Longest") { group in Text(Self.ms(Double(group.maximumMS))).monospacedDigit() }.width(min: 60, ideal: 80)
            TableColumn("Total") { group in Text(Self.ms(Double(group.totalMS))).monospacedDigit() }.width(min: 60, ideal: 80)
            TableColumn("Last") { group in
                Text(group.lastSeen.map { $0.formatted(date: .omitted, time: .standard) } ?? "").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 70, ideal: 90)
        }
        .font(.db(12))
    }

    static func ms(_ value: Double) -> String {
        value < 10 ? "\(value.formatted(.number.precision(.fractionLength(0...1)))) ms" : "\(Int(value.rounded()).formatted()) ms"
    }
}

/// The selected group: each run, and the query to open, explain or run in a shell.
private struct GroupDetail: View {
    @Bindable var model: ProfilerModel

    /// When an operation ran, short: the time alone for today's, the day and time for older ones.
    static func when(_ time: Date) -> String {
        Calendar.current.isDateInToday(time)
            ? time.formatted(date: .omitted, time: .standard)
            : time.formatted(.dateTime.month(.abbreviated).day().hour().minute().second())
    }

    var body: some View {
        if let group = model.selectedGroup {
            HSplitView {
                Table(group.operations, selection: $model.selectedOperationID) {
                    TableColumn("When") { operation in
                        Text(Self.when(operation.time)).help(operation.time.formatted(date: .complete, time: .standard))
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("Time") { operation in Text("\(operation.durationMS) ms").monospacedDigit() }.width(min: 44, ideal: 52)
                    TableColumn("Plan") { operation in
                        Text(operation.planSummary ?? "")
                            .foregroundStyle(operation.planSummary == "COLLSCAN" ? Theme.warning : Theme.textSecondary)
                            .lineLimit(1)
                            .help(operation.planSummary == "COLLSCAN" ? "Scanned the whole collection: an index could help" : (operation.planSummary ?? ""))
                    }
                    .width(min: 70, ideal: 110)
                    TableColumn("Keys") { operation in Text(operation.keysExamined.map { $0.formatted() } ?? "").monospacedDigit() }.width(min: 36, ideal: 46)
                    TableColumn("Documents") { operation in Text(operation.documentsExamined.map { $0.formatted() } ?? "").monospacedDigit() }
                        .width(min: 60, ideal: 72)
                    TableColumn("Returned") { operation in Text(operation.returned.map { $0.formatted() } ?? "").monospacedDigit() }.width(min: 50, ideal: 64)
                }
                .font(.db(12))
                .frame(minWidth: 380)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("Open") { if let operation = model.selectedOperation { model.open(operation) } }
                            .disabled(model.selectedOperation?.query == nil)
                        Button("Explain") { if let operation = model.selectedOperation { model.open(operation, explaining: true) } }
                            .disabled(model.selectedOperation?.query == nil)
                        Button("Open in Shell") { if let operation = model.selectedOperation { model.openInShell(operation) } }
                            .disabled(model.selectedOperation?.query == nil)
                        Spacer()
                        Button("Show JSON") { if let operation = model.selectedOperation { model.showJSON(operation) } }
                    }
                    .font(.db(12))
                    CodeEditor(text: .constant(model.selectedOperation.map { ShellSyntax.formatPretty($0.command) } ?? ""), isEditable: false, wraps: true)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
                .padding(10)
                .frame(minWidth: 300)
            }
        } else {
            EmptyStateView(symbol: "stopwatch", title: "Select a Query", message: "Each time it ran shows here.")
        }
    }
}
