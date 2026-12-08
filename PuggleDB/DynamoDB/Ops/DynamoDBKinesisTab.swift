import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's Kinesis Data Streams tab: the Kinesis data streams DynamoDB writes the table's changes to, with each
/// destination's status and the precision of its change times. A destination is turned on (choosing one of the
/// account's data streams in the region), changed to another precision, or turned off; the tab follows each change until
/// DynamoDB settles it.
@Observable
final class DynamoDBKinesisModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    let table: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = DynamoDBOpsReading()
    private(set) var destinations: [DynamoDBKinesisDestination] = []
    var selection: Set<String> = []
    var notice: (text: String, isError: Bool)?
    private(set) var isWatching = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false

    init(connection: DynamoDBOpenConnection, table: String) {
        self.connection = connection
        self.table = table
    }

    var tabTitle: String { DynamoDBOpsTool.kinesis.title }
    var tabSymbol: String { DynamoDBOpsTool.kinesis.symbol }
    var tableName: String? { table }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBKinesisView(model: self)) }

    var refusal: String? { DynamoDBKinesisDestinations.connectionRefusal(connection.profile) }

    func appeared() {
        guard !hasLoaded, refusal == nil else { return }
        hasLoaded = true
        refresh()
    }

    func close() {
        task?.cancel()
        watch?.cancel()
    }

    func refresh() {
        guard refusal == nil else { return }
        task?.cancel()
        task = Task { await read() }
    }

    func read() async {
        let table = table
        guard let found = await reading.read(on: connection, { try await $0.send(DynamoDBDescribeKinesisDestinationsRequest(tableName: table)) }) else {
            return
        }
        guard !Task.isCancelled else { return }
        destinations = found
        selection = selection.intersection(Set(found.map(\.id)))
        if found.contains(where: \.isChanging) { follow() }
    }

    var selected: DynamoDBKinesisDestination? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return destinations.first { $0.id == id }
    }

    private func follow() {
        guard watch == nil, let client = connection.session?.client else { return }
        isWatching = true
        let table = table
        watch = Task { [weak self] in
            do {
                let settled = try await DynamoDBKinesisDestinations.waitUntilSettled(table: table, client: client)
                guard let self else { return }
                destinations = settled
                if let failed = settled.first(where: { $0.status == "ENABLE_FAILED" }) {
                    notice = ("Writing to \(failed.streamName) couldn’t be turned on. " + (failed.statusDescription ?? ""), true)
                }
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

    var changeRefusal: String? {
        if let refusal { return refusal }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        if let changing = destinations.first(where: \.isChanging) { return "\(changing.streamName) is \(changing.statusWords.lowercased()). Wait until it’s done." }
        return nil
    }

    func turnOffRefusal(_ destination: DynamoDBKinesisDestination?) -> String? {
        guard let destination else { return "Select a destination." }
        if let refusal = changeRefusal { return refusal }
        return destination.isOn ? nil : "It’s \(destination.statusWords.lowercased())."
    }

    func turnOn() {
        guard changeRefusal == nil, let client = connection.session?.client else { return }
        let form = DynamoDBKinesisForm(taken: Set(destinations.filter(\.isOn).map(\.streamARN)))
        RelationalSheet.present("Write Changes to Kinesis", over: hostWindow, resizable: false) { closer in
            DynamoDBKinesisSheet(form: form, table: table, cancel: { closer.close() }) { [weak self] in
                guard let self, let arn = form.streamARN else { return }
                closer.close()
                send(DynamoDBEnableKinesisDestinationRequest(tableName: table, streamARN: arn, precision: form.precision),
                     done: "Turning on writing changes to \(form.streams.first { $0.arn == arn }?.name ?? arn).")
            }
            .task { await form.load(client: client) }
        }
    }

    func turnOff(_ destination: DynamoDBKinesisDestination) {
        guard turnOffRefusal(destination) == nil else { return }
        Task {
            guard await ask("Stop writing changes to \(destination.streamName)?", "DynamoDB stops writing “\(table)”’s changes to the data stream. "
                + "The records already there stay for as long as it keeps them.", action: "Turn Off", over: hostWindow) else { return }
            send(DynamoDBDisableKinesisDestinationRequest(tableName: table, streamARN: destination.streamARN),
                 done: "Turning off writing changes to \(destination.streamName).")
        }
    }

    func setPrecision(_ precision: DynamoDBKinesisTimePrecision, of destination: DynamoDBKinesisDestination) {
        guard changeRefusal == nil, destination.isOn, destination.precision != precision else { return }
        send(DynamoDBUpdateKinesisDestinationRequest(tableName: table, streamARN: destination.streamARN, precision: precision),
             done: "Changing \(destination.streamName)’s change times to \(precision.title.lowercased()).")
    }

    /// Sends a destination change, says `done`, and follows it until DynamoDB settles it.
    func send<Request: DynamoDBRequest>(_ request: Request, done: String) {
        guard let client = connection.session?.client else { return }
        Task {
            do {
                _ = try await client.send(request)
                notice = (done, false)
                await read()
                follow()
            } catch {
                if !connection.noteFailure(error) { notice = (DynamoDBOpenConnection.message(error), true) }
            }
        }
    }
}

struct DynamoDBKinesisView: View {
    @Bindable var model: DynamoDBKinesisModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: (symbol: "tablecells", name: model.table), tool: DynamoDBOpsTool.kinesis.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read the destinations again") { model.refresh() }.disabled(model.refusal != nil)
            }
            Divider()
            if let refusal = model.refusal {
                EmptyStateView(symbol: DynamoDBOpsTool.kinesis.symbol, title: "No Kinesis Destinations", message: refusal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RelationalToolFilterBar {
                    BarButton(title: "Turn On…", symbol: "plus", help: model.changeRefusal ?? "Write the table’s changes to a Kinesis data stream",
                              isDisabled: model.changeRefusal != nil) { model.turnOn() }
                    BarButton(title: "Turn Off…", symbol: "minus", help: model.turnOffRefusal(model.selected) ?? "Stop writing changes to the data stream",
                              isDisabled: model.turnOffRefusal(model.selected) != nil) {
                        if let selected = model.selected { model.turnOff(selected) }
                    }
                    Spacer(minLength: 0)
                }
                Divider()
                if let notice = model.notice {
                    NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                    Divider()
                }
                if let problem = model.reading.problem {
                    DynamoDBOpsProblemBar(text: problem) { model.refresh() }
                    Divider()
                }
                DynamoDBOpsInfoBar(text: DynamoDBKinesisDestinations.explanation)
                Divider()
                list
                Divider()
                RelationalStatusBar {
                    if model.reading.isReading || model.isWatching { ProgressView().controlSize(.small) }
                    Text(DynamoDBOpsText.count(model.destinations.filter(\.isOn).count, "data stream") + " written to")
                    Spacer()
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private var list: some View {
        Table(model.destinations, selection: $model.selection) {
            TableColumn("Data Stream") { destination in Text(destination.streamName).font(.code(12)).lineLimit(1).help(destination.streamARN) }
                .width(min: 120, ideal: 220)
            TableColumn("Status") { destination in
                Text(destination.statusWords)
                    .foregroundStyle(destination.status == "ACTIVE" ? Theme.success : destination.status == "ENABLE_FAILED" ? Theme.danger : Theme.textSecondary)
                    .help(destination.statusDescription ?? destination.statusWords)
            }
            .width(min: 70, ideal: 110)
            TableColumn("Change Times") { destination in Text(destination.precision?.title ?? "Milliseconds").foregroundStyle(Theme.textSecondary) }
                .width(min: 80, ideal: 110)
            TableColumn("Detail") { destination in Text(destination.statusDescription ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 80, ideal: 240)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let destination = model.destinations.first(where: { ids.contains($0.id) }) {
                Menu("Change Times") {
                    ForEach(DynamoDBKinesisTimePrecision.allCases, id: \.self) { precision in
                        Button(precision.title) { model.setPrecision(precision, of: destination) }
                            .disabled(!destination.isOn || destination.precision == precision || model.changeRefusal != nil)
                    }
                }
                Button("Turn Off…") { model.turnOff(destination) }.disabled(model.turnOffRefusal(destination) != nil)
                Divider()
                Button("Copy Stream ARN") { DynamoDBOpsText.copy(destination.streamARN) }
            }
        }
        .overlay {
            if model.destinations.isEmpty {
                if !model.reading.hasFinished {
                    ProgressView().controlSize(.small)
                } else if model.reading.problem == nil {
                    EmptyStateView(symbol: DynamoDBOpsTool.kinesis.symbol, title: "Not Written to Kinesis",
                                   message: "DynamoDB writes the table’s changes to no Kinesis data stream.")
                }
            }
        }
    }
}

/// Write Changes to Kinesis: the account's data streams in the region, and how precise the change times are.
@Observable
final class DynamoDBKinesisForm {
    /// The streams already written to.
    let taken: Set<String>
    private(set) var streams: [DynamoDBKinesisStream] = []
    private(set) var problem: String?
    private(set) var isLoading = true
    var streamARN: String?
    var precision: DynamoDBKinesisTimePrecision = .millisecond

    init(taken: Set<String>) {
        self.taken = taken
    }

    func load(client: DynamoDBClient) async {
        do {
            streams = try await DynamoDBKinesisDestinations.streams(client: client).filter { !taken.contains($0.arn) }
            streamARN = streamARN ?? streams.first { $0.status == "ACTIVE" }?.arn
        } catch {
            problem = DynamoDBOpenConnection.message(error)
        }
        isLoading = false
    }
}

struct DynamoDBKinesisSheet: View {
    @Bindable var form: DynamoDBKinesisForm
    let table: String
    let cancel: () -> Void
    let turnOn: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Write “\(table)”’s changes to Kinesis").font(.db(15, .bold))
            Text(DynamoDBKinesisDestinations.explanation).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if form.isLoading {
                ProgressView().controlSize(.small)
            } else if let problem = form.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(12)).foregroundStyle(Theme.danger)
            } else if form.streams.isEmpty {
                Text("The account has no other Kinesis data stream in this region. Make one in Kinesis first.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                Picker("Data stream", selection: $form.streamARN) {
                    ForEach(form.streams) { stream in
                        Text(stream.name + (stream.mode.map { _ in " · \(stream.modeWords)" } ?? "") + (stream.status == "ACTIVE" ? "" : " · \(stream.status.lowercased())"))
                            .tag(String?.some(stream.arn))
                    }
                }
                .frame(width: 380)
                Picker("Change times in", selection: $form.precision) {
                    ForEach(DynamoDBKinesisTimePrecision.allCases, id: \.self) { precision in Text(precision.title).tag(precision) }
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Turn On", action: turnOn).keyboardShortcut(.defaultAction).disabled(form.streamARN == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .font(.db(12))
    }
}
