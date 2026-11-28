import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// The Schema Explorer tab: which documents to read along the top, every field on the left with how often it's there
/// and its types, and the selected field's statistics and charts on the right.
struct SchemaExplorerView: View {
    @Bindable var model: SchemaExplorerModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.namespace.database, item: ("tablecells", model.namespace.collection), tool: "Schema") {
                if model.isRunning {
                    BarButton(title: "Stop", symbol: "stop.fill", help: "Stop, keeping what was read") { model.stop() }
                } else {
                    BarButton(title: "Analyze", symbol: "play.fill", help: "Read the documents and describe them", isProminent: true) { model.run() }
                }
                Menu {
                    Button("Export as CSV…") { model.exportCSV() }
                    Button("Make Validation Rules…") { model.makeValidationRules() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.analysis == nil)
                .help("Export the analysis, or make validation rules from it")
            }
            Divider()
            optionsBar
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            }
            if let analysis = model.analysis {
                HSplitView {
                    FieldOutline(model: model, analysis: analysis)
                        .frame(minWidth: 280, idealWidth: 360, maxWidth: 520)
                    FieldDetail(model: model, analysis: analysis)
                        .frame(minWidth: 380, maxWidth: .infinity)
                }
            } else if model.isRunning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("\(model.progress.documents.formatted()) documents read").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(symbol: "chart.bar.doc.horizontal", title: "Analyze the Schema",
                               message: "Read a sample of \(model.namespace.collection)’s documents to see every field, how often it’s there, its types and its values.",
                               buttonTitle: "Analyze") { model.run() }
            }
        }
        .background(Theme.surface)
    }

    private var optionsBar: some View {
        HStack(spacing: 10) {
            Picker("Read", selection: $model.sampleKind) {
                ForEach(SchemaExplorerModel.SampleKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .fixedSize()
            if model.sampleKind != .all {
                TextField("1000", value: $model.sampleSize, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Text("documents").foregroundStyle(Theme.textSecondary)
            }
            Divider().frame(height: 16)
            Text("Query").foregroundStyle(Theme.textSecondary)
            TextField("{ status: \"active\" }", text: $model.filterText)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .onSubmit { model.run() }
            Toggle("Leave out array items", isOn: $model.omitsArrayElements)
                .toggleStyle(.checkbox)
                .help("Describe arrays by what's in them, without a field for each position")
            if let analysis = model.analysis {
                Text("\(analysis.documentCount.formatted()) documents")
                    .font(.db(11.5)).foregroundStyle(Theme.textTertiary)
            }
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.bar)
    }
}

extension FieldSummary {
    /// The children for an outline: nil for a field without any.
    var childrenIfAny: [FieldSummary]? { children.isEmpty ? nil : children }
}

/// Every field, nested, with how often it's there and its types.
private struct FieldOutline: View {
    @Bindable var model: SchemaExplorerModel
    let analysis: SchemaAnalysis

    var body: some View {
        List(analysis.fields, children: \.childrenIfAny, selection: $model.selectedPath) { field in
            HStack(spacing: 8) {
                Text(field.name).font(.code(12, .medium)).lineLimit(1)
                Spacer(minLength: 6)
                ForEach(field.types.prefix(3)) { type in
                    TypeChip(type: type.type)
                }
                ProbabilityBar(value: field.probability)
                    .frame(width: 46, height: 5)
                Text(Self.percent(field.probability)).font(.db(11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .frame(width: 40, alignment: .trailing)
            }
            .tag(field.path)
            .contextMenu {
                Button("Show Documents With This Field") { model.showDocuments(of: field) }
                Button("Show Documents Without It") { model.showDocuments(of: field, present: false) }
                if field.types.count > 1 {
                    Menu("Show Documents Where It’s") {
                        ForEach(field.types) { type in
                            Button(type.type.displayName) { model.showDocuments(of: field, type: type.type) }
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .onChange(of: model.selectedPath) { _, _ in model.selectedType = model.selectedField?.types.first?.type }
    }

    static func percent(_ value: Double) -> String {
        value >= 0.995 ? "100%" : value < 0.005 && value > 0 ? "<1%" : "\(Int((value * 100).rounded()))%"
    }
}

/// A short colored label for a BSON type.
struct TypeChip: View {
    let type: BSONType

    var body: some View {
        Text(type.displayName)
            .font(.db(10, .medium))
            .foregroundStyle(Theme.valueColor(type))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Theme.valueColor(type).opacity(0.12)))
    }
}

private struct ProbabilityBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.divider)
                Capsule().fill(Theme.accent).frame(width: max(geometry.size.width * value, value > 0 ? 2 : 0))
            }
        }
    }
}

/// The selected field: how often it's there, its types, and the chosen type's statistics and charts.
private struct FieldDetail: View {
    @Bindable var model: SchemaExplorerModel
    let analysis: SchemaAnalysis
    @State private var dates: DatePart = .month

    enum DatePart: String, CaseIterable, Identifiable {
        case hour = "Hour", weekday = "Weekday", month = "Month", year = "Year"
        var id: Self { self }
    }

    var body: some View {
        if let field = model.selectedField {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(field.path).font(.code(15, .semibold)).textSelection(.enabled)
                        Text("In \(FieldOutline.percent(field.probability)) of the documents read (\(field.count.formatted()) of \(analysis.documentCount.formatted()))")
                            .font(.db(12)).foregroundStyle(Theme.textSecondary)
                    }
                    HStack(spacing: 8) {
                        ForEach(field.types) { type in
                            Button {
                                model.selectedType = type.type
                            } label: {
                                HStack(spacing: 4) {
                                    TypeChip(type: type.type)
                                    Text(FieldOutline.percent(type.probability)).font(.db(11)).monospacedDigit()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 6).fill(model.selectedTypeSummary?.type == type.type ? Theme.selection : .clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if let type = model.selectedTypeSummary {
                        statistics(type)
                        charts(type)
                    }
                    HStack {
                        Button("Documents With This Field") { model.showDocuments(of: field) }
                        Button("Without It") { model.showDocuments(of: field, present: false) }
                        if let type = model.selectedTypeSummary, field.types.count > 1 {
                            Button("Where It’s \(type.type.displayName)") { model.showDocuments(of: field, type: type.type) }
                        }
                    }
                    .font(.db(12))
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyStateView(symbol: "list.bullet.indent", title: "Select a Field", message: "Its types and values show here.")
        }
    }

    @ViewBuilder private func statistics(_ type: TypeSummary) -> some View {
        let stats = type.statistics
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
            row("Values", "\(type.count.formatted())")
            row("Different values", stats.distinctIsCapped ? "more than \(stats.distinctCount.formatted())" : stats.distinctCount.formatted())
            if let minimum = stats.minimum, let maximum = stats.maximum {
                row("Smallest", minimum.formatted())
                row("Largest", maximum.formatted())
            }
            if let average = stats.average { row("Average", average.formatted(.number.precision(.fractionLength(0...3)))) }
            if let shortest = stats.minimumLength, let longest = stats.maximumLength {
                row("Length", "\(shortest.formatted()) to \(longest.formatted()) characters" + (stats.averageLength.map { ", \($0.formatted(.number.precision(.fractionLength(0...1)))) on average" } ?? ""))
            }
            if let earliest = stats.earliest, let latest = stats.latest {
                row("Earliest", earliest.formatted(date: .abbreviated, time: .shortened))
                row("Latest", latest.formatted(date: .abbreviated, time: .shortened))
            }
            if type.type == .bool {
                row("True", stats.trueCount.formatted())
                row("False", stats.falseCount.formatted())
            }
            if let fewest = stats.minimumItems, let most = stats.maximumItems {
                row("Items", "\(fewest.formatted()) to \(most.formatted())" + (stats.averageItems.map { ", \($0.formatted(.number.precision(.fractionLength(0...1)))) on average" } ?? ""))
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary)
            Text(value).font(.db(12.5, .medium)).textSelection(.enabled)
        }
    }

    @ViewBuilder private func charts(_ type: TypeSummary) -> some View {
        let stats = type.statistics
        if !stats.histogram.isEmpty {
            chartCard("Values") {
                Chart(Array(stats.histogram.enumerated()), id: \.offset) { _, bucket in
                    // A little gap between neighbouring bars, so each bucket reads as its own.
                    RectangleMark(xStart: .value("From", bucket.lower + (bucket.upper - bucket.lower) * 0.04),
                                  xEnd: .value("To", bucket.upper - (bucket.upper - bucket.lower) * 0.04),
                                  yStart: .value("Values", 0), yEnd: .value("Values", bucket.count))
                        .foregroundStyle(Theme.accent)
                }
                .chartXScale(domain: (stats.histogram.first?.lower ?? 0)...(stats.histogram.last?.upper ?? 1))
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { value in
                        AxisGridLine()
                        AxisTick()
                        AxisValueLabel {
                            if let number = value.as(Double.self) { Text(number.formatted(.number.notation(.compactName))) }
                        }
                    }
                }
            }
        }
        if !stats.byHour.isEmpty {
            chartCard("When") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("By", selection: $dates) {
                        ForEach(DatePart.allCases) { part in Text("By \(part.rawValue)").tag(part) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    Chart(datePoints(stats), id: \.0) { point in
                        BarMark(x: .value("When", point.0), y: .value("Values", point.1)).foregroundStyle(Theme.accent)
                    }
                }
            }
        }
        if !stats.topValues.isEmpty, type.type != .document, type.type != .array {
            chartCard("Most Common Values", minHeight: 0) {
                let most = stats.topValues.map(\.count).max() ?? 0
                if most > 1 {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                        ForEach(Array(stats.topValues.enumerated()), id: \.offset) { _, entry in
                            GridRow {
                                Text(Self.label(entry.value))
                                    .font(.code(12))
                                    .foregroundStyle(Theme.valueColor(entry.value.type))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 180, alignment: .leading)
                                    .help(Self.label(entry.value))
                                ProbabilityBar(value: Double(entry.count) / Double(most))
                                    .frame(height: 6)
                                    .gridColumnAlignment(.leading)
                                Text(entry.count.formatted())
                                    .font(.db(12).monospacedDigit())
                                    .foregroundStyle(Theme.textSecondary)
                                    .gridColumnAlignment(.trailing)
                            }
                        }
                    }
                } else {
                    Text("No value appears more than once in the documents read.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func chartCard<Content: View>(_ title: String, minHeight: CGFloat = 160, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.db(12.5, .semibold))
            content().frame(minHeight: minHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }

    private func datePoints(_ stats: ValueStatistics) -> [(String, Int)] {
        let calendar = Calendar(identifier: .gregorian)
        switch dates {
        case .hour: return stats.byHour.enumerated().map { (String(format: "%02d", $0.offset), $0.element) }
        case .weekday: return stats.byWeekday.enumerated().map { (calendar.shortWeekdaySymbols[$0.offset % 7], $0.element) }
        case .month: return stats.byMonth.enumerated().map { (calendar.shortMonthSymbols[$0.offset % 12], $0.element) }
        case .year: return stats.byYear.map { (String($0.year), $0.count) }
        }
    }

    /// A value for a chart's axis: short, on one line.
    static func label(_ value: BSONValue) -> String {
        let text = CopyText.rawValue(value) ?? ShellSyntax.format(value)
        return text.count > 32 ? String(text.prefix(31)) + "…" : text
    }
}
