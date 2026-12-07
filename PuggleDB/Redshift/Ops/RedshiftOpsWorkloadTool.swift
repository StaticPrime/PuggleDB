import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Workload tab of a Redshift connection: on a provisioned cluster, WLM's queues (`RedshiftOpsWorkload`) with their
/// slots, memory, timeouts and priorities, how full each one is, the rules that send queries to it and the rules that
/// watch them, and the queries in each; on Serverless, what SQL can't show about a workgroup's queues, and the queues,
/// query limits and query group in the workgroup's settings (`RedshiftOpsServerlessWorkload`), read through the AWS API
/// (`RedshiftWindowController.redshiftAWSControl(for:)`) when the tab opens and on Refresh, never by itself. Below, the
/// query group of each of the person's consoles on the connection, with Set Query Group….
///
/// The configuration is read-only here: a cluster's WLM is its parameter group's, and a workgroup's queues its settings.
@Observable
final class RedshiftOpsWorkloadModel: RedshiftOpsTool {
    static let identity = RedshiftOpsToolKind.workload.identity

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { autoRefresh.window = hostWindow } }
    let reading = RedshiftOpsReading()
    let autoRefresh: RedshiftOpsAutoRefresh
    private(set) var snapshot: RedshiftOpsWorkload.Snapshot?
    /// Serverless: the queues, query limits and query group in the workgroup's settings; nil until they're read.
    private(set) var workgroup: RedshiftOpsServerlessWorkload?
    /// Serverless: why the workgroup's settings weren't read, in a sentence; nil when they were.
    private(set) var workgroupProblem: String?
    private(set) var isReadingWorkgroup = false
    /// Serverless: when the workgroup's settings were last asked for, for the status bar.
    private(set) var shownAt: Date?
    var selection: Set<Int> = []
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var hasAppeared = false

    init(connection: RelationalOpenConnection) {
        self.connection = connection
        autoRefresh = RedshiftOpsAutoRefresh(deployment: RedshiftOpsTools.deployment(of: connection))
    }

    var tabTitle: String { RedshiftOpsToolKind.workload.title }
    var tabSymbol: String { RedshiftOpsToolKind.workload.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftOpsWorkloadView(model: self)) }

    func appeared() {
        if !hasAppeared {
            hasAppeared = true
            refresh()
        }
        autoRefresh.shown { [weak self] in await self?.read() }
    }

    func disappeared() {
        autoRefresh.hidden()
    }

    func close() {
        autoRefresh.stop()
    }

    func refresh() {
        Task { await read() }
    }

    /// Said in place of a Serverless workgroup's queues when the connection has no AWS settings to read them with.
    static let noAWSSettings = "Add AWS settings to this connection to read the workgroup’s queues."

    /// A provisioned cluster's queues, from its WLM views. Serverless has none, so no SQL is sent there: the workgroup's
    /// settings are read instead.
    func read() async {
        guard deployment == .provisioned else {
            await readWorkgroup()
            return
        }
        let viewer = snapshot?.viewer
        guard let found = await reading.read(on: connection, { session in try await RedshiftOpsWorkload.read(on: session, viewer: viewer) }) else { return }
        snapshot = found
        let ids = Set(found.queues.map(\.serviceClass))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    /// Serverless: the workgroup's queues, query limits and query group, from its settings through the AWS API (GetWorkgroup),
    /// which isn't billed as a query. The connection's AWS settings name the keys; without them it says so.
    func readWorkgroup() async {
        guard !isReadingWorkgroup, let controller = windowController, let profile = connection.redshiftProfile else { return }
        isReadingWorkgroup = true
        defer {
            isReadingWorkgroup = false
            shownAt = Date()
        }
        do {
            guard let control = try await controller.redshiftAWSControl(for: connection) else {
                workgroup = nil
                workgroupProblem = Self.noAWSSettings
                return
            }
            let described = try await control.workgroup(try await control.name(of: profile.awsTarget))
            workgroup = RedshiftOpsServerlessWorkload(parameters: described.configParameters)
            workgroupProblem = nil
        } catch {
            // Keys AWS refused may have been revoked: the next read finds them again.
            if (error as? AWSServiceError)?.isCredentialFailure == true { controller.forgetRedshiftAWSClient(for: connection) }
            workgroupProblem = OpenConnection.message(error)
        }
    }

    var selected: RedshiftOpsWorkload.Queue? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return snapshot?.queues.first { $0.serviceClass == id }
    }

    /// The sentences under the header.
    var notes: [String] {
        guard deployment == .provisioned else { return [] }
        guard let snapshot else { return [] }
        var notes = snapshot.problems
        if snapshot.configurationVisibility != .shown { notes.append(snapshot.configurationVisibility.note) }
        if snapshot.queriesMayBeOwnOnly { notes.append(RedshiftOpsViewer.ownRowsNote(.queuedQueries)) }
        notes.append("WLM’s configuration is the cluster’s parameter group’s, so it’s shown here, not changed.")
        return notes
    }

    /// What a Serverless window says about the queues before the workgroup's own.
    var serverlessNotes: [String] { RedshiftOpsWorkload.serverlessExplanation }

    /// The person's consoles on the connection, and the query group PuggleDB keeps for each.
    var consoles: [(console: RelationalConsoleModel, processID: Int?)] {
        guard let workspace = windowController?.workspace else { return [] }
        return RedshiftOpsConsoles.consoles(on: connection, in: workspace)
    }
}

struct RedshiftOpsWorkloadView: View {
    @Bindable var model: RedshiftOpsWorkloadModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: RedshiftOpsToolKind.workload.title) {
                if model.deployment == .serverless { RelationalBadge(text: "Serverless", color: Theme.textSecondary) }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            RedshiftOpsNotes(problem: model.reading.problem, notes: model.notes) { model.refresh() }
            if model.deployment == .serverless {
                serverless
            } else {
                queues
                if let queue = model.selected {
                    Divider()
                    RedshiftOpsQueueDetail(queue: queue)
                }
            }
            Divider()
            RedshiftOpsQueryGroups(model: model)
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                if model.deployment == .provisioned {
                    Text(RedshiftOpsText.count(model.snapshot?.queues.count ?? 0, "queue") + (model.snapshot?.isAutomatic == true ? ", automatic WLM" : ""))
                    Spacer()
                    RedshiftOpsRefreshControls(autoRefresh: model.autoRefresh, readAt: model.snapshot?.readAt, isReading: model.reading.isReading) {
                        model.refresh()
                    }
                } else {
                    Text("The workgroup’s settings, through the AWS API: no query is run.")
                    Spacer()
                    RedshiftOpsRefreshControls(autoRefresh: model.autoRefresh, readAt: model.shownAt, isReading: model.isReadingWorkgroup) {
                        model.refresh()
                    }
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
        .onDisappear { model.disappeared() }
    }

    private var serverless: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Label("Amazon Redshift Serverless", systemImage: "cloud").font(.db(13, .semibold))
                ForEach(model.serverlessNotes, id: \.self) { sentence in
                    Text(sentence).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                Divider()
                RedshiftOpsWorkgroupQueues(workgroup: model.workgroup, problem: model.workgroupProblem, isReading: model.isReadingWorkgroup)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var queues: some View {
        Table(model.snapshot?.queues ?? [], selection: $model.selection) {
            TableColumn("Queue") { queue in
                HStack(spacing: 4) {
                    Text(queue.title).lineLimit(1)
                    if queue.kind.isRedshiftsOwn { RelationalBadge(text: "Redshift", color: Theme.textSecondary) }
                }
            }
            .width(min: 120, ideal: 180)
            TableColumn("Service Class") { queue in Text("\(queue.serviceClass) · \(queue.kind.title)").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 90, ideal: 160)
            TableColumn("Waiting") { queue in Text(queue.waitingCount.formatted()).monospacedDigit().foregroundStyle(queue.waitingCount > 0 ? Theme.warning : Theme.textSecondary) }
                .width(min: 50, ideal: 60, max: 80)
            TableColumn("Running") { queue in Text(queue.runningCount.formatted()).monospacedDigit() }
                .width(min: 50, ideal: 60, max: 80)
            TableColumn("Slots") { queue in Text(queue.slots.map(String.init) ?? "Auto").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 50, max: 70)
            TableColumn("Memory per Slot") { queue in Text(queue.memoryPerSlot.map { "\($0) MB" } ?? "Auto").foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 100, max: 130)
            TableColumn("Timeout") { queue in
                Text(queue.timeout.map { RedshiftOpsText.seconds(Double($0) / 1000) } ?? "None").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70, max: 100)
            TableColumn("Priority") { queue in Text(queue.priority).foregroundStyle(Theme.textSecondary) }
                .width(min: 50, ideal: 70, max: 100)
            TableColumn("Concurrency Scaling") { queue in Text(queue.concurrencyScaling).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 90, max: 120)
            TableColumn("Run Since Start") { queue in Text(queue.executed.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 90, max: 120)
        }
        .font(.db(12))
        .overlay {
            RedshiftOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: (model.snapshot?.queues ?? []).isEmpty && model.reading.problem == nil,
                                   symbol: "tray.2", title: "No Queues Shown",
                                   message: model.snapshot?.configurationVisibility == .shown ? "Redshift lists no WLM queue." : "None of your queries is in a queue now.")
        }
    }
}

/// A Serverless workgroup's queues, query limits and query group, as its settings have them: read-only, since they
/// change through the AWS API.
struct RedshiftOpsWorkgroupQueues: View {
    let workgroup: RedshiftOpsServerlessWorkload?
    let problem: String?
    let isReading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("The workgroup’s queues and limits", systemImage: "tray.2").font(.db(12.5, .semibold))
                if isReading { ProgressView().controlSize(.small) }
            }
            if let problem {
                Text(problem).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let workgroup {
                if !workgroup.problem.isEmpty {
                    Label(workgroup.problem, systemImage: "exclamationmark.triangle.fill").font(.db(12)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if workgroup.isEmpty {
                    Text("The workgroup has no query queues and no query limits: its queries share its capacity as they come.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(workgroup.queues) { queue in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(queue.name).font(.db(12, .semibold))
                        fact("User roles", queue.userRoles.isEmpty ? "Any" : queue.userRoles.joined(separator: ", ")
                            + (queue.userGroupWildcard ? " (with wildcards)" : ""))
                        fact("Query groups", queue.queryGroups.isEmpty ? "Any" : queue.queryGroups.joined(separator: ", ")
                            + (queue.queryGroupWildcard ? " (with wildcards)" : ""))
                        fact("Rules", queue.rules.isEmpty ? "None" : queue.rules.map { ($0.name.isEmpty ? "" : $0.name + ": ") + $0.summary }
                            .joined(separator: "; "))
                    }
                }
                if !workgroup.limits.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Limits on every query").font(.db(12, .semibold))
                        ForEach(workgroup.limits) { limit in fact(limit.title, limit.value) }
                    }
                }
                Text(workgroup.queryGroup.isEmpty ? "The workgroup sets no query group of its own."
                    : "The workgroup’s own query group: \(workgroup.queryGroup). A console’s SET query_group takes its place.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Text("These are the workgroup’s settings, which the AWS console or the AWS API changes: they’re shown here, not changed.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.db(11.5)).foregroundStyle(Theme.textSecondary).frame(width: 150, alignment: .leading)
            Text(value).font(.db(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A queue in full: what sends queries to it, the rules that watch them, and the queries in it now.
struct RedshiftOpsQueueDetail: View {
    let queue: RedshiftOpsWorkload.Queue

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(queue.title) (service class \(queue.serviceClass))").font(.db(12, .semibold))
                if let target = queue.targetSlots, target != queue.slots {
                    Text("Moving to \(target) slots, as the latest configuration change asked.").font(.db(11)).foregroundStyle(Theme.warning)
                }
                section("Sends queries here", queue.conditions.isEmpty ? ["Nothing the configuration names."] : queue.conditions)
                if queue.userGroupWildcard || queue.queryGroupWildcard {
                    Text("Its user groups or query groups match with wildcards.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                section("Query monitoring rules", queue.rules.isEmpty ? ["None."] : queue.rules.map { "\($0.name): \($0.summary)" })
                section("Queries in it now", queue.queries.isEmpty ? ["None."] : queue.queries.map(line))
                if let evicted = queue.evicted, evicted > 0 {
                    Text("\(RedshiftOpsText.count(evicted, "query", "queries")) restarted or moved since the cluster started.").font(.db(11))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: 180)
        .background(Theme.surface)
    }

    private func section(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.db(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func line(_ query: RedshiftOpsWorkload.QueuedQuery) -> String {
        var parts = [query.state]
        if let id = query.clusterQueryID, id > 0 { parts.append("query \(id)") }
        if let xid = query.transactionID { parts.append("transaction \(xid)") }
        let queued = RedshiftOpsText.micros(query.queueTime)
        if !queued.isEmpty, query.queueTime != 0 { parts.append("queued " + queued) }
        let ran = RedshiftOpsText.micros(query.executionTime)
        if !ran.isEmpty, query.executionTime != 0 { parts.append("running " + ran) }
        if let slots = query.slotCount, slots > 1 { parts.append("\(slots) slots") }
        if !query.priority.isEmpty { parts.append("priority " + query.priority) }
        return parts.joined(separator: ", ")
    }
}

/// The query group of each of the person's consoles on the connection, with Set Query Group… for each.
struct RedshiftOpsQueryGroups: View {
    let model: RedshiftOpsWorkloadModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Query group").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            Text("A console’s query group labels its statements in the query history, and sends them to the queue whose query groups match it.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            let consoles = model.consoles
            if consoles.isEmpty {
                Text("No console is open on this connection.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            ForEach(Array(consoles.enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 8) {
                    Image(systemName: "terminal").foregroundStyle(Theme.textSecondary)
                    Text("Console in \(entry.console.database)" + (entry.processID.map { ", session \($0)" } ?? "")).font(.db(12))
                    let group = RedshiftOpsQueryGroupSheet.queryGroup(of: entry.console)
                    Text(group.isEmpty ? "No query group" : group).font(.code(12)).foregroundStyle(group.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                    Spacer(minLength: 0)
                    BarButton(title: "Set…", help: RedshiftOpsQueryGroupSheet.refusal(for: entry.console) ?? "Set this console’s query group",
                              isDisabled: RedshiftOpsQueryGroupSheet.refusal(for: entry.console) != nil) {
                        RedshiftOpsQueryGroupSheet.present(for: entry.console, viewer: model.snapshot?.viewer, over: model.hostWindow)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }
}
