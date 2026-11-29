import AppKit
import Observation
import PuggleDBKit

/// The time series editor's model: what `TS.INFO` says, a chart of a chosen range (raw, or aggregated into buckets),
/// zoomed by dragging across it, the range's samples newest first in pages of 500, adding a sample, deleting a range,
/// changing the retention, duplicate policy and labels, and the compaction rules.
@MainActor
@Observable
final class RedisTimeSeriesModel: RedisModuleEditor {
    enum Pane: String, CaseIterable, Identifiable {
        case chart = "Chart"
        case samples = "Samples"
        case rules = "Rules"
        var id: Self { self }
    }

    /// The span the chart and the table show, back from the series' last sample.
    enum Span: String, CaseIterable, Identifiable {
        case hour = "Last Hour"
        case day = "Last Day"
        case week = "Last Week"
        case month = "Last 30 Days"
        case all = "Everything"
        case custom = "Custom"
        var id: Self { self }

        var milliseconds: Int64? {
            switch self {
            case .hour: 3_600_000
            case .day: 86_400_000
            case .week: 604_800_000
            case .month: 2_592_000_000
            case .all, .custom: nil
            }
        }
    }

    /// A unit for a bucket's or a retention's length.
    enum TimeUnit: String, CaseIterable, Identifiable {
        case milliseconds = "ms"
        case seconds = "s"
        case minutes = "min"
        case hours = "h"
        case days = "d"
        var id: Self { self }

        var milliseconds: Int64 {
            switch self {
            case .milliseconds: 1
            case .seconds: 1000
            case .minutes: 60_000
            case .hours: 3_600_000
            case .days: 86_400_000
            }
        }

        /// The largest unit a length is a whole number of, and that number.
        static func split(_ milliseconds: Int64) -> (Int64, TimeUnit) {
            for unit in allCases.reversed() where milliseconds > 0 && milliseconds % unit.milliseconds == 0 {
                return (milliseconds / unit.milliseconds, unit)
            }
            return (milliseconds, .milliseconds)
        }
    }

    /// The most raw samples the chart draws; with more, it asks for an aggregation.
    static let chartLimit = 5000
    /// Samples per page in the table.
    static let pageSize = 500

    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    var pane: Pane = .chart

    private(set) var info: RedisTimeSeriesInfo?

    // MARK: The range

    var span: Span = .all
    var customStart = Date().addingTimeInterval(-86_400)
    var customEnd = Date()
    /// How samples are combined into buckets; nil draws raw samples.
    var aggregation: RedisTimeSeriesAggregation?
    var bucketText = "1"
    var bucketUnit = TimeUnit.minutes
    /// The part of the range the chart is zoomed to (dragged across); nil for the whole range.
    private(set) var zoom: ClosedRange<Int64>?

    // MARK: What's shown

    private(set) var points: [RedisTimeSeriesSample] = []
    /// Whether the chart stopped at `chartLimit` raw samples.
    private(set) var pointsCapped = false
    private(set) var samples: [RedisTimeSeriesSample] = []
    private(set) var hasMoreSamples = false
    var selectedSamples: Set<Int64> = []

    init(context: RedisKeyContext) {
        self.context = context
    }

    private func series(_ session: any RedisSession) -> RedisTimeSeries {
        RedisTimeSeries(session: session, database: context.database)
    }

    // MARK: Reading

    func reload() async {
        await read(replacing: phase != .ready) { session in
            try await self.readInfo(session)
            try await self.readPoints(session)
            try await self.readSamples(session)
        }
    }

    private func readInfo(_ session: any RedisSession) async throws {
        do {
            info = try await series(session).info(of: context.key)
        } catch let error as RedisError where error.message.lowercased().contains("does not exist") {
            throw RedisModuleMissingKey()
        }
    }

    /// Reads the chart's and the table's samples again for the range chosen.
    func applyRange() async {
        if let problem = rangeProblem {
            notice = .error(problem)
            return
        }
        notice = nil
        await read(replacing: false) { session in
            try await self.readPoints(session)
            try await self.readSamples(session)
        }
    }

    /// The range's ends as the queries send them.
    var bounds: (from: RedisTimeSeriesBound, to: RedisTimeSeriesBound) {
        if let zoom { return (.milliseconds(zoom.lowerBound), .milliseconds(zoom.upperBound)) }
        switch span {
        case .all:
            return (.earliest, .latest)
        case .custom:
            return (.milliseconds(Int64(customStart.timeIntervalSince1970 * 1000)), .milliseconds(Int64(customEnd.timeIntervalSince1970 * 1000) + 999))
        default:
            let last = info?.lastTimestamp ?? Int64(Date().timeIntervalSince1970 * 1000)
            return (.milliseconds(max(0, last - (span.milliseconds ?? 0))), .latest)
        }
    }

    /// The bucket's length, when it's a whole number above 0.
    var bucketMilliseconds: Int64? {
        guard let count = RedisModuleInput.integer(bucketText), count > 0 else { return nil }
        let (product, overflow) = count.multipliedReportingOverflow(by: bucketUnit.milliseconds)
        return overflow ? nil : product
    }

    var rangeProblem: String? {
        if span == .custom, zoom == nil, customStart > customEnd { return "The range starts after it ends." }
        if aggregation != nil, bucketMilliseconds == nil { return "A bucket must be a whole number of at least 1." }
        return nil
    }

    private func readPoints(_ session: any RedisSession) async throws {
        let (from, to) = bounds
        var query = RedisTimeSeriesQuery(from: from, to: to)
        if let aggregation, let bucket = bucketMilliseconds {
            query.bucketing = RedisTimeSeriesBucketing(aggregation, bucketMilliseconds: bucket)
        } else {
            query.count = Self.chartLimit
        }
        points = try await series(session).samples(of: context.key, query)
        pointsCapped = aggregation == nil && points.count >= Self.chartLimit
    }

    private func readSamples(_ session: any RedisSession) async throws {
        let (from, to) = bounds
        let page = try await series(session).samples(of: context.key, RedisTimeSeriesQuery(from: from, to: to, newestFirst: true, count: Self.pageSize))
        samples = page
        hasMoreSamples = page.count >= Self.pageSize
        selectedSamples = selectedSamples.intersection(Set(page.map(\.timestamp)))
    }

    /// The next page of the table: the samples before the oldest shown.
    func loadMoreSamples() async {
        guard hasMoreSamples, let oldest = samples.last?.timestamp, oldest > 0 else { return }
        let from = bounds.from
        await read(replacing: false) { session in
            let page = try await self.series(session).samples(of: self.context.key, RedisTimeSeriesQuery(from: from, to: .milliseconds(oldest - 1),
                                                                                                          newestFirst: true, count: Self.pageSize))
            self.samples += page
            self.hasMoreSamples = page.count >= Self.pageSize
        }
    }

    /// Zooms the chart to a part of the range (dragged across it).
    func zoom(to range: ClosedRange<Int64>) async {
        guard range.upperBound > range.lowerBound else { return }
        zoom = range
        await applyRange()
    }

    func resetZoom() async {
        guard zoom != nil else { return }
        zoom = nil
        await applyRange()
    }

    /// Sets the custom range to what's shown, before switching to it.
    func prepareCustomRange() {
        if let first = points.first?.date, let last = points.last?.date {
            customStart = first
            customEnd = last
        } else if let info, info.totalSamples > 0 {
            customStart = Date(timeIntervalSince1970: Double(info.firstTimestamp) / 1000)
            customEnd = Date(timeIntervalSince1970: Double(info.lastTimestamp) / 1000)
        }
    }

    // MARK: Editing

    /// Adds a sample (at the server's time when `timestamp` is `.now`); says whether it was added. On Redis 8.12, a
    /// sample that replaces another outside database 0 drops the series' rules: when that happens, the notice says so.
    @discardableResult
    func addSample(at timestamp: RedisTimeSeriesTimestamp, value: Double, onDuplicate: RedisTimeSeriesDuplicatePolicy?) async -> Bool {
        let rulesBefore = info?.rules ?? []
        var added: Int64 = 0
        let made = await change(.edit, title: "Add a sample to “\(context.key.text)”?", message: "The sample is added to the production series.",
                                action: "Add Sample") { session in
            added = try await self.series(session).add(to: self.context.key, at: timestamp, value: value, onDuplicate: onDuplicate)
            return .saying("Added \(RedisModuleFormat.number(value)) at \(self.timestamp(added)).")
        }
        if made {
            await reload()
            if !rulesBefore.isEmpty, info?.rules.isEmpty == true, context.database != 0 {
                notice = .error("The sample replaced another, and Redis dropped the series’ compaction rules, which Redis 8.12 does outside database 0. Add the rules again under Rules.")
            }
        }
        return made
    }

    /// Deletes the samples between two timestamps (both included), after asking; the series stays.
    @discardableResult
    func deleteSamples(from start: Int64, to end: Int64) async -> Bool {
        let made = await change(.delete, title: "Delete the samples from \(timestamp(start)) to \(timestamp(end))?",
                                message: "Deleted samples can’t be brought back. The series stays, even when it’s left empty.", action: "Delete") { session in
            let count = try await self.series(session).delete(from: self.context.key, between: start, and: end)
            return .saying("Deleted \(RedisModuleFormat.count(count, "sample", "samples")).")
        }
        if made { await reload() }
        return made
    }

    /// Deletes the samples selected in the table, after asking.
    @discardableResult
    func deleteSelectedSamples() async -> Bool {
        let timestamps = selectedSamples.sorted()
        guard !timestamps.isEmpty else { return false }
        let made = await change(.delete, title: timestamps.count == 1 ? "Delete the sample at \(timestamp(timestamps[0]))?"
                                    : "Delete \(timestamps.count.formatted()) samples?",
                                message: "Deleted samples can’t be brought back.", action: "Delete") { session in
            var count = 0
            let series = self.series(session)
            for timestamp in timestamps { count += try await series.delete(from: self.context.key, between: timestamp, and: timestamp) }
            return .saying("Deleted \(RedisModuleFormat.count(count, "sample", "samples")).")
        }
        if made {
            selectedSamples = []
            await reload()
        }
        return made
    }

    /// Changes the series' settings (only those given) and labels (all of them, when given).
    @discardableResult
    func alter(_ settings: RedisTimeSeriesSettings) async -> Bool {
        let made = await change(.edit, title: "Change the settings of “\(context.key.text)”?", message: "The production series’ settings change.",
                                action: "Save") { session in
            try await self.series(session).alter(self.context.key, settings)
            return .saying("Saved the series’ settings.")
        }
        if made { await reload() }
        return made
    }

    /// Adds a compaction rule into another series, making that series first when asked and it doesn't exist.
    @discardableResult
    func createRule(to destination: RedisKey, aggregation: RedisTimeSeriesAggregation, bucketMilliseconds: Int64, createDestination: Bool) async -> Bool {
        let made = await change(.edit, title: "Add a rule to “\(context.key.text)”?",
                                message: "Samples added from now on are aggregated into “\(destination.text)”.", action: "Add Rule") { session in
            let series = self.series(session)
            if createDestination {
                let exists = try await session.send(RedisCommand("EXISTS", RedisArgument(destination.bytes)), database: self.context.database)
                if (exists.int ?? 0) == 0 { _ = try await series.create(destination) }
            }
            try await series.createRule(from: self.context.key, to: destination, aggregation, bucketMilliseconds: bucketMilliseconds)
            return .saying("Samples are now aggregated into “\(destination.text)”.")
        }
        if made { await reload() }
        return made
    }

    /// Removes a compaction rule, after asking; the destination keeps its samples.
    @discardableResult
    func deleteRule(_ rule: RedisTimeSeriesRule) async -> Bool {
        let made = await change(.delete, title: "Remove the rule into “\(rule.destination.text)”?",
                                message: "Samples stop being aggregated into it. It keeps the samples it has.", action: "Remove Rule") { session in
            try await self.series(session).deleteRule(from: self.context.key, to: rule.destination)
            return .saying("Removed the rule into “\(rule.destination.text)”.")
        }
        if made { await reload() }
        return made
    }

    // MARK: Describing

    /// The summary's facts.
    var facts: [RedisModuleFact] {
        guard let info else { return [] }
        var facts = [RedisModuleFact("Samples", info.totalSamples.formatted())]
        if let memory = info.memoryUsage { facts.append(RedisModuleFact("Memory", RedisModuleFormat.bytes(memory))) }
        if info.totalSamples > 0 {
            facts.append(RedisModuleFact("First Sample", timestamp(info.firstTimestamp)))
            facts.append(RedisModuleFact("Last Sample", timestamp(info.lastTimestamp)))
        }
        facts.append(RedisModuleFact("Retention", info.retentionMilliseconds == 0 ? "Forever" : RedisModuleFormat.duration(milliseconds: info.retentionMilliseconds),
                                     help: "How long samples are kept"))
        if let count = info.chunkCount {
            let size = info.chunkSize.map { " of " + RedisModuleFormat.bytes($0) } ?? ""
            facts.append(RedisModuleFact("Chunks", "\(count.formatted())\(size)" + (info.chunkType.map { ", \($0)" } ?? "")))
        }
        facts.append(RedisModuleFact("Duplicates", info.duplicatePolicy.map(Self.name(of:)) ?? "Server’s setting",
                                     help: "What happens to a sample at a time that has one"))
        facts.append(RedisModuleFact("Labels", info.labels.isEmpty ? "None" : info.labels.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: ", ")))
        facts.append(RedisModuleFact("Rules", info.rules.isEmpty ? "None" : info.rules.map { $0.destination.text }.joined(separator: ", ")))
        if let source = info.sourceKey { facts.append(RedisModuleFact("Compacted From", source.text)) }
        return facts
    }

    /// Why labels can't be saved, as a sentence: two with one name, one without a value, or a space in a name or a
    /// value (which searches by label can't match); nil when they can. Settings and Labels and New Key check with it.
    static func labelProblem(_ labels: [RedisTimeSeriesLabel]) -> String? {
        let names = labels.map(\.name)
        if Set(names).count != names.count { return "Two labels have the same name." }
        if labels.contains(where: { $0.value?.isEmpty ?? true }) { return "Every label needs a value." }
        if labels.contains(where: { $0.name.contains(" ") || ($0.value ?? "").contains(" ") }) { return "Labels’ names and values can’t hold spaces." }
        return nil
    }

    static func name(of policy: RedisTimeSeriesDuplicatePolicy) -> String {
        switch policy {
        case .block: "Refuse"
        case .first: "Keep the first"
        case .last: "Keep the last"
        case .minimum: "Keep the smaller"
        case .maximum: "Keep the larger"
        case .sum: "Add them"
        }
    }

    static func name(of aggregation: RedisTimeSeriesAggregation) -> String {
        switch aggregation {
        case .average: "Average"
        case .first: "First"
        case .last: "Last"
        case .minimum: "Minimum"
        case .maximum: "Maximum"
        case .sum: "Sum"
        case .range: "Range"
        case .count: "Count"
        case .populationStandardDeviation: "Standard Deviation (Population)"
        case .sampleStandardDeviation: "Standard Deviation (Sample)"
        case .populationVariance: "Variance (Population)"
        case .sampleVariance: "Variance (Sample)"
        case .timeWeightedAverage: "Time-Weighted Average"
        }
    }

    /// What the chart's caption says about the range shown.
    var rangeSummary: String {
        let count = RedisModuleFormat.count(points.count, aggregation == nil ? "sample" : "bucket", aggregation == nil ? "samples" : "buckets")
        guard let first = points.first?.timestamp, let last = points.last?.timestamp else { return "No samples in this range" }
        return "\(count) from \(timestamp(first)) to \(timestamp(last))"
    }

    /// A sample's time, written as Settings write Redis timestamps.
    func timestamp(_ milliseconds: Int64) -> String {
        RedisModuleFormat.timestamp(milliseconds: milliseconds, in: context)
    }

    /// The time zone Settings show Redis timestamps in, for the date pickers and the chart's axis.
    var timeZone: TimeZone { RedisModuleFormat.timeZone(for: context) }
}

// MARK: The Value menu

extension RedisTimeSeriesModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool {
        guard phase == .ready else { return command == .refresh }
        switch command {
        case .addElement: return canEdit
        case .deleteElement: return canEdit && (pane != .samples || !selectedSamples.isEmpty)
        case .copyValue: return pane == .samples && !selectedSamples.isEmpty
        case .refresh: return true
        case .editValue: return canEdit
        case .loadWholeValue, .saveValueToFile: return false
        }
    }

    func perform(_ command: RedisModuleValueCommand) {
        switch command {
        case .addElement: RedisTimeSeriesSheets.addSample(self)
        case .deleteElement:
            if pane == .samples, !selectedSamples.isEmpty { Task { await deleteSelectedSamples() } } else { RedisTimeSeriesSheets.deleteRange(self) }
        case .copyValue:
            let lines = samples.filter { selectedSamples.contains($0.timestamp) }.map { "\($0.timestamp)\t\($0.text)" }
            copy(lines.joined(separator: "\n"), saying: lines.count == 1 ? "the sample" : "the samples")
        case .editValue: RedisTimeSeriesSheets.settings(self)
        case .refresh: Task { await reload() }
        case .loadWholeValue, .saveValueToFile: break
        }
    }

    func title(for command: RedisModuleValueCommand) -> String? {
        switch command {
        case .addElement: "Add Sample…"
        case .deleteElement: pane == .samples && !selectedSamples.isEmpty ? "Delete Samples…" : "Delete Range…"
        case .editValue: "Edit Settings and Labels…"
        case .copyValue: "Copy Samples"
        default: nil
        }
    }
}
