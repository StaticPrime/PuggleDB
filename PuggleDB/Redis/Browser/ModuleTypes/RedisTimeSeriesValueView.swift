import Charts
import PuggleDBKit
import SwiftUI

/// The editor for a time series: its summary, a chart of a chosen range (raw samples, or aggregated into buckets) that
/// zooms where it's dragged across, the range's samples, adding a sample, deleting a range, its settings and labels,
/// and its compaction rules.
struct RedisTimeSeriesValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisTimeSeriesModel.init) { model in
            RedisTimeSeriesEditor(model: model)
        }
    }
}

private struct RedisTimeSeriesEditor: View {
    @Bindable var model: RedisTimeSeriesModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "time series") { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Show", selection: $model.pane) {
                        ForEach(RedisTimeSeriesModel.Pane.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    RedisModuleEditButton(title: "Add Sample…", symbol: "plus", help: "Add a sample to the series", editor: model) {
                        RedisTimeSeriesSheets.addSample(model)
                    }
                    RedisModuleEditButton(title: "Delete Range…", symbol: "trash", help: "Delete the samples in a range", editor: model) {
                        RedisTimeSeriesSheets.deleteRange(model)
                    }
                    RedisModuleEditButton(title: "Settings…", symbol: "slider.horizontal.3", help: "Change the retention, duplicate policy and labels",
                                          editor: model) {
                        RedisTimeSeriesSheets.settings(model)
                    }
                    BarDivider()
                    BarButton(symbol: "arrow.clockwise", help: "Read the series again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                RedisModuleSummary(facts: model.facts, minimumWidth: 140)
                    .padding(10)
                switch model.pane {
                case .chart:
                    RedisTimeSeriesRangeBar(model: model)
                    RedisTimeSeriesKeyChart(model: model)
                case .samples:
                    RedisTimeSeriesRangeBar(model: model)
                    RedisTimeSeriesSamples(model: model)
                case .rules:
                    RedisTimeSeriesRules(model: model)
                }
            }
            .background(Theme.canvas)
        }
    }
}

// MARK: The range

private struct RedisTimeSeriesRangeBar: View {
    @Bindable var model: RedisTimeSeriesModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Picker("Range", selection: $model.span) {
                    ForEach(RedisTimeSeriesModel.Span.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: model.span) { _, span in
                    if span == .custom { model.prepareCustomRange() } else { Task { await model.resetZoomAndApply() } }
                }
                if model.span == .custom {
                    DatePicker("From", selection: $model.customStart, displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                        .environment(\.timeZone, model.timeZone)
                    Text("to").foregroundStyle(Theme.textSecondary)
                    DatePicker("To", selection: $model.customEnd, displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                        .environment(\.timeZone, model.timeZone)
                }
                Divider().frame(height: 16)
                Picker("Aggregation", selection: $model.aggregation) {
                    Text("Raw Samples").tag(RedisTimeSeriesAggregation?.none)
                    Divider()
                    ForEach(RedisTimeSeriesAggregation.allCases, id: \.self) { Text(RedisTimeSeriesModel.name(of: $0)).tag(Optional($0)) }
                }
                .labelsHidden()
                .fixedSize()
                if model.aggregation != nil {
                    Text("per").foregroundStyle(Theme.textSecondary)
                    TextField("Bucket", text: $model.bucketText).frame(width: 46)
                        .onSubmit { Task { await model.applyRange() } }
                        .accessibilityLabel("Bucket length")
                    Picker("Unit", selection: $model.bucketUnit) {
                        ForEach(RedisTimeSeriesModel.TimeUnit.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Button("Show") { Task { await model.applyRange() } }
                Spacer(minLength: 4)
                if model.zoom != nil {
                    Button("Reset Zoom") { Task { await model.resetZoom() } }.buttonStyle(.link)
                }
            }
            .font(.db(12))
            .controlSize(.small)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.surface)
            Divider()
        }
    }
}

extension RedisTimeSeriesModel {
    /// Leaves the zoom and reads the span chosen.
    func resetZoomAndApply() async {
        if zoom != nil { await resetZoom() } else { await applyRange() }
    }
}

// MARK: The chart

private struct RedisTimeSeriesKeyChart: View {
    let model: RedisTimeSeriesModel
    @State private var dragStart: CGFloat?
    @State private var dragEnd: CGFloat?
    @State private var hovered: RedisTimeSeriesSample?

    private var drawn: [RedisTimeSeriesSample] { model.points.filter { $0.value.isFinite } }

    var body: some View {
        if drawn.isEmpty {
            EmptyStateView(symbol: "chart.xyaxis.line", title: "No Samples in This Range",
                           message: model.info?.totalSamples == 0 ? "The series is empty. Samples you add show here." : "Choose a wider range.")
                .background(Theme.surface)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(model.rangeSummary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    Spacer()
                    if let hovered {
                        Text("\(model.timestamp(hovered.timestamp))  ·  \(hovered.text)")
                            .font(.db(11.5, .medium))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textPrimary)
                    } else {
                        Text("Drag across the chart to zoom in; double-click to zoom out.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
                if model.pointsCapped {
                    RedisModuleNote(text: "Showing the first \(RedisTimeSeriesModel.chartLimit.formatted()) samples. Choose an aggregation to see the whole range.",
                                    symbol: "exclamationmark.triangle", color: Theme.warning)
                }
                chart
            }
            .padding(12)
            .background(Theme.surface)
        }
    }

    private var domain: ClosedRange<Double> {
        let values = drawn.map(\.value)
        let low = values.min() ?? 0, high = values.max() ?? 1
        let pad = high > low ? (high - low) * 0.08 : max(1, abs(high) * 0.1)
        return (low - pad)...(high + pad)
    }

    private var chart: some View {
        let floor = domain.lowerBound
        return Chart {
            ForEach(drawn, id: \.timestamp) { point in
                AreaMark(x: .value("Time", point.date), yStart: .value("Floor", floor), yEnd: .value("Value", point.value))
                    .foregroundStyle(Theme.accent.opacity(0.12))
                    .interpolationMethod(model.aggregation == nil ? .linear : .stepStart)
                LineMark(x: .value("Time", point.date), y: .value("Value", point.value))
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 1.6))
                    .interpolationMethod(model.aggregation == nil ? .linear : .stepStart)
                if drawn.count <= 80 {
                    PointMark(x: .value("Time", point.date), y: .value("Value", point.value))
                        .foregroundStyle(Theme.accent)
                        .symbolSize(14)
                }
            }
            if let hovered {
                RuleMark(x: .value("Time", hovered.date))
                    .foregroundStyle(Theme.textTertiary.opacity(0.6))
                PointMark(x: .value("Time", hovered.date), y: .value("Value", hovered.value))
                    .foregroundStyle(Theme.accent)
                    .symbolSize(50)
            }
        }
        .chartYScale(domain: domain)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: axisFormat)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel { if let number = value.as(Double.self) { Text(RedisModuleFormat.number(number)) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = proxy.plotFrame.map { geometry[$0] } ?? CGRect(origin: .zero, size: geometry.size)
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { Task { await model.resetZoom() } }
                        .gesture(DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                dragStart = value.startLocation.x
                                dragEnd = value.location.x
                            }
                            .onEnded { _ in
                                defer {
                                    dragStart = nil
                                    dragEnd = nil
                                }
                                guard let start = dragStart, let end = dragEnd, abs(end - start) > 6,
                                      let from = proxy.value(atX: min(start, end) - plot.minX, as: Date.self),
                                      let to = proxy.value(atX: max(start, end) - plot.minX, as: Date.self) else { return }
                                let range = Int64(from.timeIntervalSince1970 * 1000)...Int64(to.timeIntervalSince1970 * 1000)
                                Task { await model.zoom(to: range) }
                            })
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                hovered = proxy.value(atX: location.x - plot.minX, as: Date.self).flatMap(nearest)
                            case .ended:
                                hovered = nil
                            }
                        }
                    if let start = dragStart, let end = dragEnd {
                        Rectangle()
                            .fill(Theme.accent.opacity(0.14))
                            .overlay(Rectangle().strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1))
                            .frame(width: abs(end - start), height: plot.height)
                            .offset(x: min(start, end), y: plot.minY)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .environment(\.timeZone, model.timeZone)
        .frame(minHeight: 180)
        .accessibilityLabel("Chart of the series’ values")
    }

    /// How the time axis writes its times: hours and minutes over two days or less, else days; in the time zone
    /// Settings show Redis timestamps in.
    private var axisFormat: Date.FormatStyle {
        let span = (drawn.last?.timestamp ?? 0) - (drawn.first?.timestamp ?? 0)
        var style: Date.FormatStyle = span <= 2 * 86_400_000 ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day()
        style.timeZone = model.timeZone
        return style
    }

    /// The sample closest in time to a moment.
    private func nearest(_ date: Date) -> RedisTimeSeriesSample? {
        let target = Int64(date.timeIntervalSince1970 * 1000)
        let points = drawn
        guard !points.isEmpty else { return nil }
        var low = 0, high = points.count - 1
        while low < high {
            let middle = (low + high) / 2
            if points[middle].timestamp < target { low = middle + 1 } else { high = middle }
        }
        if low > 0, abs(points[low - 1].timestamp - target) < abs(points[low].timestamp - target) { return points[low - 1] }
        return points[low]
    }
}

// MARK: Samples

private struct RedisTimeSeriesSamples: View {
    @Bindable var model: RedisTimeSeriesModel

    private struct Row: Identifiable {
        let sample: RedisTimeSeriesSample
        var id: Int64 { sample.timestamp }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.samples.isEmpty {
                EmptyStateView(symbol: "tablecells", title: "No Samples in This Range", message: "Choose a wider range, or add a sample.")
                    .background(Theme.surface)
            } else {
                Table(model.samples.map(Row.init), selection: $model.selectedSamples) {
                    TableColumn("Time") { row in Text(model.timestamp(row.sample.timestamp)).monospacedDigit() }
                        .width(min: 150, ideal: 210)
                    TableColumn("Timestamp") { row in Text(String(row.sample.timestamp)).font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                        .width(min: 100, ideal: 130)
                    TableColumn("Value") { row in Text(row.sample.text).font(.code(12)).foregroundStyle(Color(nsColor: Theme.numberNS)) }
                        .width(min: 80, ideal: 140)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: Int64.self) { timestamps in
                    if !timestamps.isEmpty {
                        Button(timestamps.count == 1 ? "Copy Sample" : "Copy \(timestamps.count.formatted()) Samples") {
                            model.selectedSamples = timestamps
                            model.perform(.copyValue)
                        }
                        Divider()
                        Button(timestamps.count == 1 ? "Delete Sample…" : "Delete \(timestamps.count.formatted()) Samples…") {
                            model.selectedSamples = timestamps
                            Task { await model.deleteSelectedSamples() }
                        }
                        .disabled(!model.canEdit)
                    }
                }
                .onDeleteCommand { if model.canEdit, !model.selectedSamples.isEmpty { Task { await model.deleteSelectedSamples() } } }
            }
            RedisModuleStatusBar {
                Text(RedisModuleFormat.count(model.samples.count, "sample", "samples") + (model.hasMoreSamples ? " so far" : "") + ", newest first")
                    .monospacedDigit()
                if model.aggregation != nil { Text("(raw, not aggregated)").foregroundStyle(Theme.textTertiary) }
                Spacer()
                if model.hasMoreSamples {
                    Button("Load \(RedisTimeSeriesModel.pageSize.formatted()) More") { Task { await model.loadMoreSamples() } }.buttonStyle(.link)
                }
            }
        }
    }
}

// MARK: Rules

private struct RedisTimeSeriesRules: View {
    @Bindable var model: RedisTimeSeriesModel
    @State private var selection: String?

    private struct Row: Identifiable {
        let rule: RedisTimeSeriesRule
        var id: String { rule.destination.text }
    }

    var body: some View {
        VStack(spacing: 0) {
            RedisModuleBar(height: 34) {
                if let source = model.info?.sourceKey {
                    Label("Compacted from “\(source.text)”", systemImage: "arrow.down.right.circle").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                RedisModuleEditButton(title: "New Rule…", symbol: "plus", help: "Aggregate this series into another", editor: model) {
                    RedisTimeSeriesSheets.newRule(model)
                }
                RedisModuleEditButton(title: "Remove Rule", symbol: "trash", help: "Stop aggregating into the selected series", editor: model,
                                      isDisabled: selectedRule == nil) {
                    if let rule = selectedRule { Task { await model.deleteRule(rule) } }
                }
            }
            if let rules = model.info?.rules, !rules.isEmpty {
                Table(rules.map(Row.init), selection: $selection) {
                    TableColumn("Into") { row in Text(row.rule.destination.text).font(.code(12, .medium)).lineLimit(1) }
                        .width(min: 120, ideal: 220)
                    TableColumn("Aggregation") { row in
                        Text(row.rule.aggregation.map(RedisTimeSeriesModel.name(of:)) ?? row.rule.aggregationName)
                    }
                    .width(min: 90, ideal: 150)
                    TableColumn("Bucket") { row in Text(RedisModuleFormat.duration(milliseconds: row.rule.bucketMilliseconds)).monospacedDigit() }
                        .width(min: 60, ideal: 90)
                    TableColumn("Aligned To") { row in
                        Text(row.rule.alignment.map { $0 == 0 ? "Default" : model.timestamp($0) } ?? "—").foregroundStyle(Theme.textSecondary)
                            .help("Where buckets start; by default at midnight UTC on January 1, 1970.")
                    }
                    .width(min: 60, ideal: 120)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: String.self) { names in
                    if let name = names.first, let rule = rules.first(where: { $0.destination.text == name }) {
                        Button("Copy Series Name") { model.copy(name, saying: "the series’ name") }
                        Divider()
                        Button("Remove Rule…") { Task { await model.deleteRule(rule) } }.disabled(!model.canEdit)
                    }
                }
            } else {
                EmptyStateView(symbol: "arrow.triangle.merge", title: "No Rules",
                               message: "A compaction rule aggregates this series’ samples into another series as they’re added: averages per hour, say.",
                               buttonTitle: model.canEdit ? "New Rule…" : nil, action: model.canEdit ? { RedisTimeSeriesSheets.newRule(model) } : nil)
                    .background(Theme.surface)
            }
        }
    }

    private var selectedRule: RedisTimeSeriesRule? {
        model.info?.rules.first { $0.destination.text == selection }
    }
}
