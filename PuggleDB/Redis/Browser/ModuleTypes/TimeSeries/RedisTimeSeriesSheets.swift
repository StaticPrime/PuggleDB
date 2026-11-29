import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The time series editor's sheets: Add Sample, Delete Range, Settings and Labels, and New Rule.
@MainActor
enum RedisTimeSeriesSheets {
    static func addSample(_ model: RedisTimeSeriesModel) {
        let state = RedisTimeSeriesAddSampleState(model: model)
        RedisModuleSheet.show("Add Sample", over: model.context.hostWindow) { closer in
            RedisTimeSeriesAddSampleView(state: state, close: closer.close)
        }
    }

    static func deleteRange(_ model: RedisTimeSeriesModel) {
        let state = RedisTimeSeriesDeleteRangeState(model: model)
        RedisModuleSheet.show("Delete Samples", over: model.context.hostWindow) { closer in
            RedisTimeSeriesDeleteRangeView(state: state, close: closer.close)
        }
    }

    static func settings(_ model: RedisTimeSeriesModel) {
        let state = RedisTimeSeriesSettingsState(model: model)
        RedisModuleSheet.show("Settings and Labels", over: model.context.hostWindow) { closer in
            RedisTimeSeriesSettingsView(state: state, close: closer.close)
        }
    }

    static func newRule(_ model: RedisTimeSeriesModel) {
        let state = RedisTimeSeriesRuleState(model: model)
        RedisModuleSheet.show("New Rule", over: model.context.hostWindow) { closer in
            RedisTimeSeriesRuleView(state: state, close: closer.close)
        }
    }
}

// MARK: Add Sample

/// Add Sample's form: now (the server's clock) or a time to the millisecond, the value, and what to do when a sample is
/// there already.
@MainActor
@Observable
final class RedisTimeSeriesAddSampleState {
    let model: RedisTimeSeriesModel
    var isNow = true
    var date = Date()
    var millisecondsText = "0"
    var valueText = ""
    /// Nil follows the series' policy.
    var onDuplicate: RedisTimeSeriesDuplicatePolicy?
    private(set) var isWorking = false

    init(model: RedisTimeSeriesModel) {
        self.model = model
        if let last = model.info?.lastTimestamp, last > 0 {
            date = Date(timeIntervalSince1970: Double(last / 1000) + 1)
        }
    }

    var value: Double? {
        Double(valueText.trimmingCharacters(in: .whitespaces)).flatMap { $0.isNaN || $0.isFinite ? $0 : nil }
    }

    var timestamp: RedisTimeSeriesTimestamp? {
        if isNow { return .now }
        guard let extra = RedisModuleInput.integer(millisecondsText), (0...999).contains(extra) else { return nil }
        return .milliseconds(Int64((date.timeIntervalSince1970).rounded(.down)) * 1000 + extra)
    }

    var problem: String? {
        if valueText.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the sample’s value." }
        if value == nil { return "“\(valueText)” isn’t a number." }
        if timestamp == nil { return "The milliseconds must be from 0 to 999." }
        return nil
    }

    /// Whether to warn about Redis 8.12 dropping rules when a sample replaces another outside database 0.
    var warnsAboutRules: Bool { model.context.database != 0 && !(model.info?.rules.isEmpty ?? true) }

    func save() async -> Bool {
        guard problem == nil, let value, let timestamp else { return false }
        isWorking = true
        defer { isWorking = false }
        return await model.addSample(at: timestamp, value: value, onDuplicate: onDuplicate)
    }
}

private struct RedisTimeSeriesAddSampleView: View {
    @Bindable var state: RedisTimeSeriesAddSampleState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Add a Sample to “\(state.model.context.key.text)”", problem: state.problem, action: "Add Sample",
                        canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                Picker("Time:", selection: $state.isNow) {
                    Text("Now, by the server’s clock").tag(true)
                    Text("At:").tag(false)
                }
                .pickerStyle(.radioGroup)
                if !state.isNow {
                    LabeledContent("") {
                        HStack(spacing: 6) {
                            DatePicker("Time", selection: $state.date, displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                                .environment(\.timeZone, state.model.timeZone)
                            Text("and").foregroundStyle(Theme.textSecondary)
                            TextField("ms", text: $state.millisecondsText).frame(width: 50)
                                .accessibilityLabel("Milliseconds")
                            Text("ms").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
                TextField("Value:", text: $state.valueText, prompt: Text("21.5")).frame(width: 220)
                Picker("If there’s a sample then:", selection: $state.onDuplicate) {
                    Text("Do as the series says").tag(RedisTimeSeriesDuplicatePolicy?.none)
                    Divider()
                    ForEach(RedisTimeSeriesDuplicatePolicy.allCases, id: \.self) { policy in
                        Text(RedisTimeSeriesModel.name(of: policy)).tag(Optional(policy))
                    }
                }
                .fixedSize()
            }
            .formStyle(.columns)
            if state.warnsAboutRules {
                RedisModuleNote(text: "On Redis 8.12, a sample that replaces another in a database other than 0 drops the series’ compaction rules.",
                                symbol: "exclamationmark.triangle", color: Theme.warning)
            }
        }
    }
}

// MARK: Delete Range

/// Delete Range's form: from and to, both included, to the second.
@MainActor
@Observable
final class RedisTimeSeriesDeleteRangeState {
    let model: RedisTimeSeriesModel
    var start: Date
    var end: Date
    private(set) var isWorking = false

    init(model: RedisTimeSeriesModel) {
        self.model = model
        let first = model.points.first?.timestamp ?? model.info?.firstTimestamp ?? 0
        let last = model.points.last?.timestamp ?? model.info?.lastTimestamp ?? 0
        start = Date(timeIntervalSince1970: Double(first) / 1000)
        end = Date(timeIntervalSince1970: Double(last) / 1000)
    }

    /// The range in milliseconds: from the start of its first minute to the end of its last.
    var milliseconds: (Int64, Int64) {
        let from = Int64((start.timeIntervalSince1970 / 60).rounded(.down)) * 60_000
        let to = Int64((end.timeIntervalSince1970 / 60).rounded(.down)) * 60_000 + 59_999
        return (max(0, from), max(0, to))
    }

    var problem: String? { start > end ? "The range starts after it ends." : nil }

    func save() async -> Bool {
        guard problem == nil else { return false }
        isWorking = true
        defer { isWorking = false }
        let (from, to) = milliseconds
        return await model.deleteSamples(from: from, to: to)
    }
}

private struct RedisTimeSeriesDeleteRangeView: View {
    @Bindable var state: RedisTimeSeriesDeleteRangeState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Delete Samples from “\(state.model.context.key.text)”",
                        message: "Every sample from the start of the first minute to the end of the last is deleted. The series stays.",
                        problem: state.problem, action: "Delete", isDestructive: true, canSave: state.problem == nil, isWorking: state.isWorking,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                DatePicker("From:", selection: $state.start, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, state.model.timeZone)
                DatePicker("To:", selection: $state.end, displayedComponents: [.date, .hourAndMinute])
                    .environment(\.timeZone, state.model.timeZone)
            }
            .formStyle(.columns)
        }
    }
}

// MARK: Settings and Labels

/// Settings and Labels' form: the retention, the duplicate policy and the labels (which replace every label).
@MainActor
@Observable
final class RedisTimeSeriesSettingsState {
    struct Label: Identifiable {
        let id = UUID()
        var name: String
        var value: String
    }

    let model: RedisTimeSeriesModel
    var retentionText: String
    var retentionUnit: RedisTimeSeriesModel.TimeUnit
    var duplicatePolicy: RedisTimeSeriesDuplicatePolicy?
    var labels: [Label]
    private let originalRetention: Int64
    private let originalPolicy: RedisTimeSeriesDuplicatePolicy?
    private let originalLabels: [RedisTimeSeriesLabel]
    private(set) var isWorking = false

    init(model: RedisTimeSeriesModel) {
        self.model = model
        let info = model.info
        originalRetention = info?.retentionMilliseconds ?? 0
        let (count, unit) = RedisTimeSeriesModel.TimeUnit.split(originalRetention)
        retentionText = String(count)
        retentionUnit = originalRetention == 0 ? .days : unit
        originalPolicy = info?.duplicatePolicy
        duplicatePolicy = info?.duplicatePolicy
        originalLabels = info?.labels ?? []
        labels = (info?.labels ?? []).map { Label(name: $0.name, value: $0.value ?? "") }
    }

    var retentionMilliseconds: Int64? {
        guard let count = RedisModuleInput.integer(retentionText), count >= 0 else { return nil }
        let (product, overflow) = count.multipliedReportingOverflow(by: retentionUnit.milliseconds)
        return overflow ? nil : product
    }

    /// The labels as they'd be saved: rows with a name.
    var newLabels: [RedisTimeSeriesLabel] {
        labels.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { RedisTimeSeriesLabel(name: $0.name.trimmingCharacters(in: .whitespaces), value: $0.value) }
    }

    /// The changes to send: only what differs from the series' settings.
    var settings: RedisTimeSeriesSettings {
        var settings = RedisTimeSeriesSettings()
        if let retention = retentionMilliseconds, retention != originalRetention { settings.retentionMilliseconds = retention }
        if let policy = duplicatePolicy, policy != originalPolicy { settings.duplicatePolicy = policy }
        if newLabels != originalLabels { settings.labels = newLabels }
        return settings
    }

    var problem: String? {
        if retentionMilliseconds == nil { return "The retention must be a whole number, 0 to keep samples forever." }
        return RedisTimeSeriesModel.labelProblem(newLabels)
    }

    var hasChanges: Bool { settings != RedisTimeSeriesSettings() }

    /// Whether to mention that Redis 8.12 shares the label index across databases.
    var mentionsSharedIndex: Bool { (model.context.session?.server.version ?? RedisVersion(0)) >= RedisVersion(8, 12) }

    func save() async -> Bool {
        guard problem == nil else { return false }
        guard hasChanges else { return true }
        isWorking = true
        defer { isWorking = false }
        return await model.alter(settings)
    }
}

private struct RedisTimeSeriesSettingsView: View {
    @Bindable var state: RedisTimeSeriesSettingsState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "Settings and Labels of “\(state.model.context.key.text)”", problem: state.problem, action: "Save",
                        canSave: state.problem == nil && state.hasChanges, isWorking: state.isWorking, width: 540,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                LabeledContent("Keep samples for:") {
                    HStack(spacing: 6) {
                        TextField("Retention", text: $state.retentionText).frame(width: 90).labelsHidden()
                        Picker("Unit", selection: $state.retentionUnit) {
                            ForEach(RedisTimeSeriesModel.TimeUnit.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Text("(0 keeps them forever)").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Picker("If there’s a sample then:", selection: $state.duplicatePolicy) {
                    if state.duplicatePolicy == nil { Text("Do as the server says").tag(RedisTimeSeriesDuplicatePolicy?.none) }
                    ForEach(RedisTimeSeriesDuplicatePolicy.allCases, id: \.self) { policy in
                        Text(RedisTimeSeriesModel.name(of: policy)).tag(Optional(policy))
                    }
                }
                .fixedSize()
            }
            .formStyle(.columns)
            VStack(alignment: .leading, spacing: 6) {
                Text("Labels").font(.db(12, .semibold))
                ForEach($state.labels) { $label in
                    HStack {
                        TextField("Name", text: $label.name).font(.code(12))
                        Text("=").foregroundStyle(Theme.textTertiary)
                        TextField("Value", text: $label.value).font(.code(12))
                        IconButton(symbol: "minus.circle", help: "Remove this label", size: 24, iconSize: 12) {
                            state.labels.removeAll { $0.id == label.id }
                        }
                    }
                }
                Button {
                    state.labels.append(RedisTimeSeriesSettingsState.Label(name: "", value: ""))
                } label: {
                    Label("Add Label", systemImage: "plus")
                }
                RedisModuleNote(text: "Searches by label (TS.MRANGE, TS.MGET, TS.QUERYINDEX) find series by these."
                                + (state.mentionsSharedIndex ? " Redis 8.12 keeps one label index for every logical database, so those searches can list series of other databases too." : ""))
            }
        }
    }
}

// MARK: New Rule

/// New Rule's form: the series samples are aggregated into (made when it doesn't exist, if asked), the aggregation and
/// the bucket.
@MainActor
@Observable
final class RedisTimeSeriesRuleState {
    let model: RedisTimeSeriesModel
    var destination: String
    var createsDestination = true
    var aggregation = RedisTimeSeriesAggregation.average
    var bucketText = "1"
    var bucketUnit = RedisTimeSeriesModel.TimeUnit.hours
    private(set) var isWorking = false

    init(model: RedisTimeSeriesModel) {
        self.model = model
        destination = model.context.key.text + ":hourly"
    }

    var bucketMilliseconds: Int64? {
        guard let count = RedisModuleInput.integer(bucketText), count > 0 else { return nil }
        let (product, overflow) = count.multipliedReportingOverflow(by: bucketUnit.milliseconds)
        return overflow ? nil : product
    }

    var problem: String? {
        if destination.isEmpty { return "Enter the series to aggregate into." }
        if destination == model.context.key.text { return "A series can’t be aggregated into itself." }
        if model.info?.rules.contains(where: { $0.destination.text == destination }) == true { return "The series already has a rule into “\(destination)”." }
        if bucketMilliseconds == nil { return "A bucket must be a whole number of at least 1." }
        return nil
    }

    func save() async -> Bool {
        guard problem == nil, let bucket = bucketMilliseconds else { return false }
        isWorking = true
        defer { isWorking = false }
        return await model.createRule(to: RedisKey(destination), aggregation: aggregation, bucketMilliseconds: bucket, createDestination: createsDestination)
    }
}

private struct RedisTimeSeriesRuleView: View {
    @Bindable var state: RedisTimeSeriesRuleState
    let close: () -> Void

    var body: some View {
        RedisModuleForm(title: "New Rule for “\(state.model.context.key.text)”",
                        message: "A compaction rule aggregates the samples added from now on into another series, a bucket at a time.",
                        problem: state.problem, action: "Add Rule", canSave: state.problem == nil, isWorking: state.isWorking, width: 520,
                        cancel: close, save: { Task { if await state.save() { close() } } }) {
            Form {
                TextField("Into the series:", text: $state.destination).font(.code(12))
                Toggle("Make it as an empty series if it doesn’t exist", isOn: $state.createsDestination).toggleStyle(.checkbox)
                Picker("Aggregation:", selection: $state.aggregation) {
                    ForEach(RedisTimeSeriesAggregation.allCases, id: \.self) { Text(RedisTimeSeriesModel.name(of: $0)).tag($0) }
                }
                .fixedSize()
                LabeledContent("Buckets of:") {
                    HStack(spacing: 6) {
                        TextField("Bucket", text: $state.bucketText).frame(width: 80).labelsHidden()
                        Picker("Unit", selection: $state.bucketUnit) {
                            ForEach(RedisTimeSeriesModel.TimeUnit.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            .formStyle(.columns)
            RedisModuleNote(text: "The series it aggregates into can’t have rules of its own.")
        }
    }
}
