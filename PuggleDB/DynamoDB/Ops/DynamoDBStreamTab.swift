import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's Stream Records tab: the changes its DynamoDB stream recorded (kept for 24 hours), read from DynamoDB
/// Streams. It lists the table's streams (the current one, and those turned off in the last day), shows the chosen
/// stream's shards as a family (each closed shard's records go on in its children), and reads records from the oldest
/// kept or from now on, through every shard with each parent read before its children, or from one shard (at or after
/// a sequence number too). Follow keeps reading as the table changes. Each record shows its event, keys, the
/// attributes it changed, and the old and new images the stream keeps.
@Observable
final class DynamoDBStreamModel: DynamoDBTabModel {
    /// Where reading starts.
    enum Start: String, CaseIterable, Identifiable {
        case oldest, now, atSequence, afterSequence

        var id: String { rawValue }

        var title: String {
            switch self {
            case .oldest: "Oldest Kept"
            case .now: "From Now On"
            case .atSequence: "At Sequence Number"
            case .afterSequence: "After Sequence Number"
            }
        }
    }

    /// Which events the list shows.
    enum EventFilter: String, CaseIterable, Identifiable {
        case all, insert, modify, remove

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: "All Events"
            case .insert: "Inserts"
            case .modify: "Modifications"
            case .remove: "Removals"
            }
        }
    }

    /// The most records the tab keeps: the oldest go first beyond it.
    static let maxRecords = 5000
    /// The most records one Read brings without Follow.
    static let readLimit = 1000

    let connection: DynamoDBOpenConnection
    let table: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = DynamoDBOpsReading()
    private(set) var streams: [DynamoDBStreamSummary] = []
    var streamARN: String? { didSet { if streamARN != oldValue { describe() } } }
    private(set) var stream: DynamoDBStreamDescription?
    private(set) var tree = DynamoDBShardTree()
    /// The shard read alone; nil for the whole stream.
    var shard: String? { didSet { if shard == nil, start.needsSequence { start = .oldest } } }
    var start: Start = .oldest
    var sequenceText = ""
    var follows = false
    private(set) var records: [DynamoDBStreamRecord] = []
    private(set) var isRunning = false
    private(set) var isFinished = false
    private(set) var notes: [String] = []
    /// Records the tab let go of beyond `maxRecords`.
    private(set) var dropped = 0
    var selection: Set<String> = []
    var search = ""
    var eventFilter: EventFilter = .all
    @ObservationIgnored private var reader: DynamoDBStreamReader?
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var describing: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false

    init(connection: DynamoDBOpenConnection, table: String) {
        self.connection = connection
        self.table = table
    }

    var tabTitle: String { DynamoDBOpsTool.stream.title }
    var tabSymbol: String { DynamoDBOpsTool.stream.symbol }
    var tableName: String? { table }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBStreamView(model: self)) }

    var pendingWork: String? { nil }

    func appeared() {
        guard !hasLoaded else { return }
        hasLoaded = true
        refresh()
    }

    func close() {
        stop()
        describing?.cancel()
    }

    /// Lists the table's streams again and describes the chosen one (reading goes on as it was).
    func refresh() {
        describing?.cancel()
        describing = Task { await load() }
    }

    private func load() async {
        let table = table
        guard let found = await reading.read(on: connection, { client -> ([DynamoDBStreamSummary], DynamoDBOpsTable) in
            let description = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)),
                                               connectionRegion: client.profile.effectiveRegion)
            return (try await DynamoDBStreams.streams(of: table, client: client), description)
        }) else { return }
        var list = found.0
        // The table's latest stream first, even when ListStreams is slow to name it.
        if let latest = found.1.stream?.latestARN, !list.contains(where: { $0.arn == latest }) {
            list.insert(DynamoDBStreamSummary(arn: latest, tableName: table, label: found.1.stream?.latestLabel ?? ""), at: 0)
        }
        streams = list
        if streamARN == nil || !list.contains(where: { $0.arn == streamARN }) {
            streamARN = found.1.stream?.latestARN ?? list.first?.arn
        } else {
            await describeNow()
        }
    }

    private func describe() {
        describing?.cancel()
        describing = Task { await describeNow() }
    }

    private func describeNow() async {
        guard let arn = streamARN else {
            stream = nil
            tree = DynamoDBShardTree()
            return
        }
        guard let described = await reading.read(on: connection, { try await DynamoDBStreams.describe(arn, client: $0) }) else { return }
        guard !Task.isCancelled, arn == streamARN else { return }
        stream = described
        tree = DynamoDBShardTree(described.shards)
        if let shard, tree.shard(shard) == nil { self.shard = nil }
    }

    /// Whether the chosen stream is the table's current one.
    func isCurrent(_ summary: DynamoDBStreamSummary) -> Bool {
        summary.arn == streams.first?.arn && stream?.status != "DISABLED"
    }

    // MARK: Reading records

    /// Why reading can't start; nil when it can.
    var startRefusal: String? {
        if stream == nil { return streams.isEmpty ? "The table has no stream." : "The stream isn’t described yet." }
        if start.needsSequence {
            let text = sequenceText.trimmingCharacters(in: .whitespaces)
            if shard == nil { return "A sequence number is a shard’s: choose the shard first." }
            if !DynamoDBSequenceNumber.isValid(text) { return "Type a sequence number: up to 40 digits." }
        }
        return nil
    }

    /// Reads from the start chosen, from scratch: up to `readLimit` records, then on as the table changes while Follow is
    /// on.
    func startReading() {
        guard startRefusal == nil, let stream, let client = connection.session?.client else {
            if connection.session == nil { reading.fail("“\(connection.name)” isn’t connected. Connect it again to read its stream.") }
            return
        }
        stop()
        let position: DynamoDBShardPosition = switch start {
        case .oldest: .trimHorizon
        case .now: .latest
        case .atSequence: .atSequenceNumber(sequenceText.trimmingCharacters(in: .whitespaces))
        case .afterSequence: .afterSequenceNumber(sequenceText.trimmingCharacters(in: .whitespaces))
        }
        var described = stream
        described.shards = tree.shards
        reader = DynamoDBStreamReader(client: client, stream: described, scope: shard.map { .shard($0) } ?? .wholeStream, start: position)
        records = []
        notes = []
        dropped = 0
        selection = []
        isFinished = false
        continueReading()
    }

    /// Reads on with the reader as it is: the next records after the last Read.
    func continueReading() {
        guard let reader, !isRunning else { return }
        isRunning = true
        run = Task { [weak self] in
            var brought = 0
            while !Task.isCancelled {
                guard let self else { return }
                let batch: DynamoDBStreamReader.Batch?
                do {
                    batch = try await reader.read(limit: 200)
                    reading.clearProblem()
                } catch is CancellationError {
                    break
                } catch {
                    if !connection.noteFailure(error) { reading.fail(DynamoDBOpenConnection.message(error)) }
                    break
                }
                guard let batch, !Task.isCancelled else { break }
                take(batch)
                brought += batch.records.count
                if batch.isFinished { break }
                if batch.isCaughtUp || brought >= Self.readLimit {
                    guard follows else { break }
                    brought = 0
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            self?.isRunning = false
        }
    }

    func stop() {
        run?.cancel()
        run = nil
        isRunning = false
    }

    func clear() {
        records = []
        selection = []
        dropped = 0
    }

    private func take(_ batch: DynamoDBStreamReader.Batch) {
        records += batch.records
        if records.count > Self.maxRecords {
            let extra = records.count - Self.maxRecords
            records.removeFirst(extra)
            dropped += extra
        }
        for note in batch.notes where !notes.contains(note) { notes.append(note) }
        tree = batch.tree
        isFinished = batch.isFinished
    }

    // MARK: What the list shows

    var shown: [DynamoDBStreamRecord] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return records.filter { record in
            switch eventFilter {
            case .all: break
            case .insert: if record.eventName != "INSERT" { return false }
            case .modify: if record.eventName != "MODIFY" { return false }
            case .remove: if record.eventName != "REMOVE" { return false }
            }
            guard !text.isEmpty else { return true }
            return Self.keysText(record).localizedCaseInsensitiveContains(text) || record.sequenceNumber.contains(text)
                || record.changedAttributes.contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }

    var selected: DynamoDBStreamRecord? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return records.first { $0.id == id }
    }

    static func keysText(_ record: DynamoDBStreamRecord) -> String {
        DynamoDBPlainJSON.text(record.keys)
    }

    /// The status line's words: how many, from where, and what reading does now.
    var statusWords: String {
        var parts = [DynamoDBOpsText.count(records.count, "record")]
        if dropped > 0 { parts.append("\(dropped.formatted()) older let go") }
        parts.append(DynamoDBOpsText.count(tree.shards.count, "shard") + ", \(tree.openCount.formatted()) open")
        if let stream { parts.append(DynamoDBStreams.viewTypeWords(stream.viewType)) }
        if isRunning { parts.append(follows ? "following" : "reading") } else if isFinished { parts.append("read to the end") }
        return parts.joined(separator: " · ")
    }
}

extension DynamoDBStreamModel.Start {
    var needsSequence: Bool { self == .atSequence || self == .afterSequence }
}

extension DynamoDBStreamRecord {
    var timeText: String { approximateCreation.map(DynamoDBOpsText.time) ?? "" }
    var changedText: String { changedAttributes.joined(separator: ", ") }
    var sizeText: String { sizeBytes.map { "\($0.formatted()) B" } ?? "" }
    var keysText: String { DynamoDBStreamModel.keysText(self) }
}

struct DynamoDBStreamView: View {
    @Bindable var model: DynamoDBStreamModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: (symbol: "tablecells", name: model.table), tool: DynamoDBOpsTool.stream.title) {
                BarButton(symbol: "arrow.clockwise", help: "List the table’s streams and shards again") { model.refresh() }
            }
            Divider()
            if model.streams.isEmpty, model.reading.hasFinished, model.reading.problem == nil {
                EmptyStateView(symbol: DynamoDBOpsTool.stream.symbol, title: "No Stream",
                               message: "“\(model.table)” has no stream. Turn one on in the table’s settings to keep its changes here for 24 hours.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                controls
                Divider()
                if let problem = model.reading.problem {
                    DynamoDBOpsProblemBar(text: problem) { model.refresh() }
                    Divider()
                }
                ForEach(model.notes, id: \.self) { note in
                    DynamoDBOpsInfoBar(text: note)
                    Divider()
                }
                HSplitView {
                    shards.frame(minWidth: 180, idealWidth: 230, maxWidth: 360)
                    VSplitView {
                        list.frame(minHeight: 140)
                        detail.frame(minHeight: 120, idealHeight: 200)
                    }
                    .frame(minWidth: 360)
                }
                Divider()
                RelationalStatusBar {
                    if model.isRunning { ProgressView().controlSize(.small) }
                    Text(model.statusWords).lineLimit(1)
                    Spacer()
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private var controls: some View {
        RelationalToolFilterBar {
            Picker("Stream", selection: $model.streamARN) {
                ForEach(model.streams) { summary in
                    Text(summary.label + (model.isCurrent(summary) ? " (current)" : "")).tag(String?.some(summary.arn))
                }
            }
            .fixedSize()
            .help("The table’s streams: the current one, and those turned off in the last 24 hours")
            Picker("Shards", selection: $model.shard) {
                Text("All, parents first").tag(String?.none)
                ForEach(model.tree.rows) { row in
                    Text(String(repeating: "  ", count: row.depth) + row.shard.id).tag(String?.some(row.shard.id))
                }
            }
            .fixedSize()
            .help("Every shard, each read after its parent, or one shard alone")
            Picker("Start", selection: $model.start) {
                ForEach(DynamoDBStreamModel.Start.allCases) { start in
                    Text(start.title).tag(start).disabled(start.needsSequence && model.shard == nil)
                }
            }
            .fixedSize()
            if model.start.needsSequence {
                TextField("Sequence number", text: $model.sequenceText)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .frame(width: 200)
            }
            Toggle("Follow", isOn: $model.follows)
                .help("Keep reading as the table changes")
            if model.isRunning {
                BarButton(title: "Stop", symbol: "stop.fill", help: "Stop reading") { model.stop() }
            } else {
                BarButton(title: "Read", symbol: "play.fill", help: model.startRefusal ?? "Read records from the start chosen", isProminent: true,
                          isDisabled: model.startRefusal != nil) { model.startReading() }
                BarButton(title: "More", symbol: "forward.fill", help: "Read on after the last record read",
                          isDisabled: model.records.isEmpty || model.isFinished) { model.continueReading() }
            }
            BarDivider()
            Picker("Events", selection: $model.eventFilter) {
                ForEach(DynamoDBStreamModel.EventFilter.allCases) { filter in Text(filter.title).tag(filter) }
            }
            .labelsHidden()
            .fixedSize()
            RelationalSearchField(text: $model.search, placeholder: "Search keys", width: 150)
            Spacer(minLength: 0)
            BarButton(symbol: "trash", help: "Clear the records read", isDisabled: model.records.isEmpty) { model.clear() }
        }
    }

    private var shards: some View {
        List(model.tree.rows) { row in
            HStack(spacing: 5) {
                Image(systemName: row.shard.isOpen ? "circle.fill" : "checkmark.circle")
                    .font(.system(size: 9))
                    .foregroundStyle(row.shard.isOpen ? Theme.success : Theme.textTertiary)
                Text(row.shard.id).font(.code(11)).lineLimit(1).truncationMode(.middle)
            }
            .padding(.leading, CGFloat(row.depth) * 12)
            .help([row.shard.isOpen ? "Open: DynamoDB writes to it now" : "Closed: its records go on in its children",
                   row.shard.startingSequenceNumber.map { "From \($0)" }, row.shard.endingSequenceNumber.map { "to \($0)" }]
                .compactMap { $0 }.joined(separator: " "))
            .contextMenu {
                Button("Read This Shard Alone") {
                    model.shard = row.shard.id
                    model.startReading()
                }
                Button("Copy Shard ID") { DynamoDBOpsText.copy(row.shard.id) }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if model.tree.shards.isEmpty, model.stream != nil {
                Text("No shards yet").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private var list: some View {
        Table(model.shown, selection: $model.selection) {
            TableColumn("Time") { record in Text(record.timeText).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 90, max: 170)
            TableColumn("Event") { record in
                Text(record.eventWords).foregroundStyle(record.eventName == "REMOVE" ? Theme.danger : record.eventName == "INSERT" ? Theme.success : Theme.textPrimary)
            }
            .width(min: 50, ideal: 70, max: 150)
            TableColumn("Keys") { record in Text(record.keysText).font(.code(11.5)).lineLimit(1).help(record.keysText) }
                .width(min: 120, ideal: 220)
            TableColumn("Changed") { record in Text(record.changedText).foregroundStyle(Theme.textSecondary).lineLimit(1).help(record.changedText) }
                .width(min: 60, ideal: 120)
            TableColumn("Size") { record in Text(record.sizeText).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 56, max: 80)
            TableColumn("Sequence") { record in Text(record.sequenceNumber).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 80, ideal: 140)
            TableColumn("Shard") { record in Text(record.shardID).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle) }
                .width(min: 60, ideal: 110)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let record = model.records.first(where: { ids.contains($0.id) }) {
                Button("Copy Keys") { DynamoDBOpsText.copy(record.keysText) }
                Button("Copy New Image") { DynamoDBOpsText.copy(record.newImage.map { DynamoDBPlainJSON.text($0, pretty: true) } ?? "") }
                    .disabled(record.newImage == nil)
                Button("Copy Old Image") { DynamoDBOpsText.copy(record.oldImage.map { DynamoDBPlainJSON.text($0, pretty: true) } ?? "") }
                    .disabled(record.oldImage == nil)
                Button("Copy Sequence Number") { DynamoDBOpsText.copy(record.sequenceNumber) }
                Divider()
                Button("Read This Shard From Here") {
                    model.shard = record.shardID
                    model.start = .atSequence
                    model.sequenceText = record.sequenceNumber
                    model.startReading()
                }
            }
        }
        .overlay {
            if model.shown.isEmpty {
                if model.isRunning {
                    Text(model.follows ? "Waiting for changes…" : "Reading…").font(.db(12)).foregroundStyle(Theme.textTertiary)
                } else if model.records.isEmpty {
                    EmptyStateView(symbol: DynamoDBOpsTool.stream.symbol, title: "No Records Read",
                                   message: model.isFinished ? "The stream has no records from the start chosen." : "Choose where to start and click Read.")
                } else {
                    Text("No record matches.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let record = model.selected {
            HStack(alignment: .top, spacing: 0) {
                image("Keys", record.keys)
                Divider()
                image("Old Image", record.oldImage)
                Divider()
                image("New Image", record.newImage)
            }
        } else {
            Text(model.selection.count > 1 ? "\(model.selection.count) records selected" : "Select a record to see its images.")
                .font(.db(12))
                .foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func image(_ title: String, _ item: DynamoDBItem?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ScrollView {
                Text(item.map { DynamoDBPlainJSON.text($0, pretty: true) } ?? "The stream doesn’t keep it.")
                    .font(item == nil ? .db(11.5) : .code(11.5))
                    .foregroundStyle(item == nil ? Theme.textTertiary : Theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
