import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Replication tab of a MySQL connection, showing only what applies to the server: its binary log (on or off, its
/// format, GTIDs, retention, the file being written) and the files it keeps; its replica channels when it replicates
/// from another server (their threads, lag and last errors); and on Amazon Aurora, Aurora's own settings with how long
/// it keeps binary logs (Set Retention…, shown first as `mysql.rds_set_configuration`). Aurora's own readers aren't
/// replicas here: they're in the cluster's topology.
@Observable
final class MySQLReplicationModel: MySQLServerTool {
    static let identity = "mysql.replication"
    static let title = "Replication"
    static let symbol = "arrow.triangle.2.circlepath"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var status: MySQLBinaryLogStatus?
    private(set) var files: [MySQLBinaryLogFile] = []
    private(set) var filesProblem: String?
    private(set) var channels: [MySQLReplicaChannel] = []
    private(set) var auroraSettings: [AuroraConfigurationSetting] = []
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { Self.title }
    var tabSymbol: String { Self.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLReplicationView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    var hasLoaded: Bool { reading.hasFinished }
    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// Reads each part in turn, keeping those read before one the server refuses.
    func load() async {
        await reading.read(on: connection) { session in
            channels = try await MySQLReplication.replicaChannels(session: session)
            status = try await MySQLReplication.binaryLogStatus(session: session)
            if let reason = MySQLReplication.binaryLogsUnavailableReason(server: session.server) {
                files = []
                filesProblem = reason
            } else {
                files = try await MySQLReplication.binaryLogs(session: session)
                filesProblem = nil
            }
            auroraSettings = isAurora ? (try await MySQLReplication.auroraConfiguration(session: session)) : []
        }
    }

    /// Whether anything applies: a binary log, replica channels, or Aurora's settings.
    var hasAnything: Bool { status?.isOn == true || !channels.isEmpty || !auroraSettings.isEmpty }

    /// What the tab says of a server that replicates from no other.
    var notAReplica: String {
        isAurora ? "This Aurora instance replicates from no server outside its cluster, whose readers are in the Aurora Cluster view."
            : "This server isn’t a replica of another server."
    }

    /// How many of the binary log's files are listed, the newest.
    static let listedFiles = 20

    /// The binary log's files in words: how many there are, their size, and how many are listed when not all.
    var filesSummary: String {
        "\(MySQLServerText.plural(files.count, "file")), \(MySQLServerText.bytes(files.reduce(0) { $0 + $1.sizeBytes }))"
            + (files.count > Self.listedFiles ? "; the newest \(Self.listedFiles) are listed" : "")
    }

    /// `gtid_mode` in words; what the server says when it isn't one of MySQL's modes.
    static func gtids(_ mode: String) -> String {
        switch mode.uppercased() {
        case "ON": "On"
        case "OFF": "Off"
        case "ON_PERMISSIVE": "On for new transactions; replicated ones may have none"
        case "OFF_PERMISSIVE": "Off for new transactions; replicated ones may have them"
        default: mode
        }
    }

    /// `enforce_gtid_consistency` in words.
    static func gtidConsistency(_ value: String) -> String {
        switch value.uppercased() {
        case "ON", "1": "Enforced: statements that can’t be logged with GTIDs are refused"
        case "OFF", "0": "Not enforced"
        case "WARN", "2": "Not enforced: statements that can’t be logged with GTIDs get a warning"
        default: value
        }
    }

    /// How long Aurora keeps binary logs, in hours; nil for Aurora's default.
    var retentionHours: Int? { MySQLReplication.binlogRetentionHours(in: auroraSettings) }

    var retentionRefusal: String? { editRefusal(.replication) }

    /// Set Retention…: how long Amazon Aurora keeps binary logs.
    func setRetention() {
        guard retentionRefusal == nil else { return }
        let state = MySQLRetentionState(connection: connection, hours: retentionHours)
        state.onDone = { [weak self] in
            guard let self else { return }
            Task {
                await self.load()
                self.notice = (self.retentionHours.map { "Amazon Aurora now keeps binary logs for \(MySQLServerText.plural($0, "hour"))." }
                    ?? "Amazon Aurora now keeps binary logs as long as its default.", false)
            }
        }
        state.present(over: hostWindow)
    }
}

/// The Set Retention sheet's contents: hours (1 to 2,160) or Aurora's default, and the CALL that sets it.
@MainActor
@Observable
final class MySQLRetentionState {
    static weak var shown: MySQLRetentionState?

    let connection: RelationalOpenConnection
    var usesDefault: Bool
    var hours: Int
    let runner = MySQLServerChangeRunner()
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(connection: RelationalOpenConnection, hours: Int?) {
        self.connection = connection
        usesDefault = hours == nil
        self.hours = hours ?? 24
    }

    var change: MySQLServerAdminChange {
        guard let server = connection.mySQLServerInfo else { return MySQLServerAdminChange() }
        return MySQLReplication.setBinlogRetention(hours: usesDefault ? nil : hours, server: server)
    }

    var areaRefusal: String? { MySQLServerAccess.of(connection).refusal(.replication) }

    var canApply: Bool {
        let change = change
        return !runner.isRunning && change.refusal == nil && !change.isEmpty && areaRefusal == nil && connection.mySQLSession != nil && !connection.isReadOnly
    }

    func apply() async -> Bool {
        guard canApply else { return false }
        guard await runner.run(change, on: connection, area: .replication, risk: .edit, title: "Change the binary log retention?", action: "Apply",
                               window: window) else { return false }
        close()
        onDone?()
        return true
    }

    func present(over window: NSWindow?) {
        self.window = window
        Self.shown = self
        RelationalSheet.present("Binary Log Retention", over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if Self.shown === self { Self.shown = nil }
            }
            return MySQLRetentionSheet(state: self)
        }
    }
}

/// The Set Retention sheet.
struct MySQLRetentionSheet: View {
    @Bindable var state: MySQLRetentionState

    var body: some View {
        let change = state.change
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("How long Amazon Aurora keeps binary logs").font(.db(15, .bold))
                Toggle("Aurora’s default (it cleans them up as it needs)", isOn: $state.usesDefault).toggleStyle(.checkbox)
                if !state.usesDefault {
                    Stepper(value: $state.hours, in: 1...2_160) {
                        Text("\(MySQLServerText.plural(state.hours, "hour"))\(state.hours >= 24 ? " (\(String(format: "%.1f", Double(state.hours) / 24)) days)" : "")")
                            .monospacedDigit()
                    }
                    .accessibilityLabel("Hours to keep binary logs")
                    .accessibilityValue(MySQLServerText.plural(state.hours, "hour"))
                }
                MySQLServerScriptPreview(change: change, connection: state.connection)
                MySQLServerChangeStatus(change: change, problems: [], runner: state.runner, areaRefusal: state.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, runner: state.runner, connection: state.connection, actionTitle: "Apply", canApply: state.canApply,
                                     cancel: { state.close() }, apply: { Task { await state.apply() } })
                .padding(14)
        }
        .frame(width: 520)
    }
}

// MARK: The view

/// The Replication tab: what applies to the server, a section each.
struct MySQLReplicationView: View {
    @Bindable var model: MySQLReplicationModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: MySQLReplicationModel.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read the replication status again") { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem, model.hasAnything {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            if !model.hasLoaded, model.problem == nil {
                ProgressView("Asking the server…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.canvas)
            } else if !model.hasAnything, let problem = model.problem {
                // Nothing could be read (an account without REPLICATION CLIENT, say): the sentence says what's needed.
                MySQLServerUnavailableView(symbol: "exclamationmark.triangle", title: "Couldn’t Read Replication", reason: problem)
            } else if !model.hasAnything {
                MySQLServerUnavailableView(symbol: MySQLReplicationModel.symbol, title: "Nothing Replicates Here",
                                           reason: model.isAurora ? "This Aurora instance keeps no binary log and replicates from no other server. Its cluster’s readers are in the Aurora Cluster view."
                                               : "This server keeps no binary log and isn’t a replica of another server.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(model.channels) { channel in channelSection(channel) }
                        if model.channels.isEmpty {
                            MySQLServerSection(title: "Replica") { Text(model.notAReplica).font(.db(12)).foregroundStyle(Theme.textSecondary) }
                        }
                        if let status = model.status, status.isOn { binaryLog(status) }
                        if model.isAurora, !model.auroraSettings.isEmpty { auroraSection }
                    }
                    .padding(12)
                }
                .background(Theme.canvas)
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private func channelSection(_ channel: MySQLReplicaChannel) -> some View {
        MySQLServerSection(title: channel.channel.isEmpty ? "Replicating" : "Channel \(channel.channel)",
                           subtitle: [channel.sourceHost.map { "from \($0)\(channel.sourcePort.map { ":\($0)" } ?? "")" }, channel.sourceUser.map { "as \($0)" }]
                            .compactMap { $0 }.joined(separator: " ")) {
            HStack(spacing: 6) {
                RelationalBadge(text: channel.isRunning ? "Running" : "Stopped", color: channel.isRunning ? Theme.success : Theme.warning)
                if channel.hasError { RelationalBadge(text: "Error", color: Theme.danger) }
            }
            MySQLServerFactRow(label: "Behind the source", value: channel.secondsBehindSource.map { MySQLServerText.wholeSeconds($0) } ?? "Unknown")
            MySQLServerFactRow(label: "Receiving", value: "\(channel.receiverRunning)\(channel.receiverState.map { ": \($0)" } ?? "")")
            MySQLServerFactRow(label: "Applying", value: "\(channel.applierRunning)\(channel.applierState.map { ": \($0)" } ?? "")")
            if let error = channel.lastReceiverError, !error.isEmpty {
                MySQLServerFactRow(label: "Receiving error", value: "\(channel.lastReceiverErrorNumber.map { "\($0): " } ?? "")\(error)")
            }
            if let error = channel.lastApplierError, !error.isEmpty {
                MySQLServerFactRow(label: "Applying error", value: "\(channel.lastApplierErrorNumber.map { "\($0): " } ?? "")\(error)")
            }
            MySQLServerFactRow(label: "Positions", value: channel.usesAutoPosition ? "By GTID" : "By file and position")
            if let gtids = channel.executedGTIDSet, !gtids.isEmpty { MySQLServerFactRow(label: "Applied GTIDs", value: gtids, isCode: true) }
            if channel.delay > 0 { MySQLServerFactRow(label: "Delay", value: MySQLServerText.wholeSeconds(channel.delay)) }
        }
    }

    private func binaryLog(_ status: MySQLBinaryLogStatus) -> some View {
        MySQLServerSection(title: "Binary Log") {
            MySQLServerFactRow(label: "Format", value: status.format ?? "")
            MySQLServerFactRow(label: "GTIDs", value: status.gtidMode.map(MySQLReplicationModel.gtids) ?? "", help: "gtid_mode = \(status.gtidMode ?? "")")
            MySQLServerFactRow(label: "GTID consistency", value: status.enforcesGTIDConsistency.map(MySQLReplicationModel.gtidConsistency) ?? "",
                               help: "enforce_gtid_consistency = \(status.enforcesGTIDConsistency ?? "")")
            MySQLServerFactRow(label: "Kept for", value: status.expireSeconds.map { $0 == 0 ? "Until purged" : MySQLServerText.duration(seconds: Double($0)) } ?? "")
            MySQLServerFactRow(label: "Writing", value: [status.currentFile, status.currentPosition.map { "at \($0)" }].compactMap { $0 }.joined(separator: " "),
                               isCode: true)
            if let gtids = status.executedGTIDSet, !gtids.isEmpty { MySQLServerFactRow(label: "GTIDs written", value: gtids, isCode: true) }
            if let id = status.serverID { MySQLServerFactRow(label: "Server ID", value: String(id)) }
            if let problem = model.filesProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            } else if !model.files.isEmpty {
                Divider()
                Text(model.filesSummary).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(model.files.suffix(MySQLReplicationModel.listedFiles)) { file in
                    HStack {
                        Text(file.name).font(.code(11.5))
                        Spacer()
                        Text(MySQLServerText.bytes(file.sizeBytes)).font(.db(11.5)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                        if file.isEncrypted == true { Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(Theme.textTertiary).help("Encrypted") }
                    }
                }
            }
        }
    }

    private var auroraSection: some View {
        MySQLServerSection(title: "Amazon Aurora’s Settings") {
            ForEach(model.auroraSettings) { setting in
                MySQLServerFactRow(label: setting.name, value: setting.value ?? "Aurora’s default", help: setting.summary)
            }
            HStack {
                Spacer()
                Button("Set Retention…") { model.setRetention() }
                    .disabled(model.retentionRefusal != nil)
                    .help(model.retentionRefusal ?? "Choose how long Amazon Aurora keeps binary logs")
            }
        }
    }
}
