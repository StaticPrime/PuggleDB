import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// The Server Status tab: Charts, Processes, Waits, File I/O, Expensive Queries and Locks, chosen in the header,
/// beside the refresh interval and Pause, which every pane shares.
struct SQLServerServerStatusView: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), tool: "Server Status") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(SQLServerServerStatusModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Server Status pane")
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            Group {
                switch model.pane {
                case .charts: SQLServerStatusChartsPane(model: model)
                case .processes: SQLServerStatusProcessesPane(model: model)
                case .waits: SQLServerStatusWaitsPane(model: model)
                case .files: SQLServerStatusFilesPane(model: model)
                case .queries: SQLServerStatusQueriesPane(model: model)
                case .locks: SQLServerStatusLocksPane(model: model)
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            RelationalStatusBar {
                if model.isRefreshing { ProgressView().controlSize(.small) }
                SQLServerStatusSummary(model: model)
                Spacer()
                if let reason = model.holdReason {
                    Label(reason, systemImage: "pause.circle").foregroundStyle(Theme.textTertiary)
                }
                Text("Refresh every").foregroundStyle(Theme.textTertiary)
                Picker("Refresh every", selection: $model.interval) {
                    ForEach(SQLServerServerStatusModel.intervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help(model.lastRefresh.map { "Last refreshed at \($0.formatted(date: .omitted, time: .standard))" } ?? "How often Server Status asks the server")
                BarButton(title: model.isPaused ? "Resume" : "Pause", symbol: model.isPaused ? "play.fill" : "pause.fill",
                          help: model.isPaused ? "Resume refreshing" : "Pause refreshing") { model.isPaused.toggle() }
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }
}

/// The pane's counts, in the status bar.
private struct SQLServerStatusSummary: View {
    let model: SQLServerServerStatusModel

    var body: some View {
        switch model.pane {
        case .charts:
            HStack(spacing: 12) {
                if let start = model.serverStart { Label("Up \(SQLServerAdminText.elapsed(since: start))", systemImage: "clock") }
                if let sample = model.latestSample {
                    Label("\(SQLServerAdminText.plural(sample.userSessions, "user session")), \(sample.activeRequests) running",
                          systemImage: "person.2")
                }
            }
        case .processes:
            HStack(spacing: 10) {
                Text("\(model.shownProcesses.count) of \(SQLServerAdminText.plural(model.processes.count, "session"))")
                if model.blockedCount > 0 {
                    Label("\(model.blockedCount) blocked", systemImage: "hourglass").foregroundStyle(Theme.warning)
                }
            }
        case .waits:
            Text(SQLServerAdminText.plural(model.shownWaits.count, "wait category", "wait categories"))
        case .files:
            Text(SQLServerAdminText.plural(model.fileRates.count, "file"))
        case .queries:
            Text(model.queryMode == .recent ? SQLServerAdminText.plural(model.recentQueries.count, "query", "queries")
                 : SQLServerAdminText.plural(model.activeQueries.count, "running query", "running queries"))
        case .locks:
            HStack(spacing: 10) {
                Text(SQLServerAdminText.plural(model.locks.count, "lock"))
                if model.waitedLockCount > 0 {
                    Label("\(model.waitedLockCount) waited for", systemImage: "hourglass").foregroundStyle(Theme.warning)
                }
            }
        }
    }
}

// MARK: Charts

private struct SQLServerStatusChartsPane: View {
    let model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.chartProblem {
                NoticeBar(text: problem)
                Divider()
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                    if model.isAzure {
                        SQLServerChartCard(title: "Resource Use", unit: "percent of the database’s limits", points: model.resourceChart.points,
                                           maximum: 100, format: SQLServerAdminText.percent,
                                           waiting: "Azure SQL Database writes its resource use every 15 seconds…")
                    } else {
                        SQLServerChartCard(title: "Processor Time", unit: "percent of every processor", points: model.processorChart.points,
                                           maximum: 100, format: SQLServerAdminText.percent)
                    }
                    SQLServerChartCard(title: "Waiting Tasks", unit: "waiting for a processor, I/O, memory or a lock",
                                       points: model.waitingChart.points)
                    SQLServerChartCard(title: "Database I/O", unit: "megabytes per second", points: model.ioChart.points,
                                       format: { $0 == 0 ? "0" : SQLServerAdminText.number($0) + " MB" })
                    SQLServerChartCard(title: "Batch Requests", unit: "per second", points: model.batchChart.points)
                }
                .padding(12)
            }
            .overlay {
                if model.latestSample == nil && model.chartProblem == nil {
                    ProgressView("Asking the server…").controlSize(.small)
                }
            }
        }
        .background(Theme.canvas)
    }
}

// MARK: Processes

private struct SQLServerStatusProcessesPane: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Sleeping", isOn: $model.showsSleeping).help("Show sessions waiting for their next batch")
                Toggle("SQL Server’s own", isOn: $model.showsSystemSessions).help("Show SQL Server’s background sessions")
                Toggle("Only blocking", isOn: $model.onlyBlocking).help("Show only the sessions in a blocking chain")
                RelationalSearchField(text: $model.processSearch, placeholder: "Search sessions", width: 170)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshNow() }
                BarDivider()
                BarButton(title: "Kill Process…", symbol: "xmark.octagon", help: model.killRefusal ?? "Stop the selected session",
                          isDisabled: model.killRefusal != nil) { model.killSelected() }
            }
            Divider()
            if let problem = model.processesProblem {
                SQLServerRetryBar(text: problem, retry: { model.refreshNow() }, dismiss: { model.processesProblem = nil })
                Divider()
            }
            VSplitView {
                VStack(spacing: 0) {
                    if !model.chains.isEmpty {
                        SQLServerBlockingTree(model: model)
                            .frame(height: SQLServerBlockingTree.height(model.chains))
                        Divider()
                    }
                    processTable
                }
                .frame(minHeight: 180, idealHeight: 340)
                SQLServerProcessDetailView(model: model)
                    .frame(minHeight: 150, idealHeight: 220)
            }
        }
    }

    private var processTable: some View {
        Table(model.shownProcesses, selection: $model.selectedProcessIDs, sortOrder: $model.processOrder) {
            TableColumn("Session", value: \.sessionID) { process in
                HStack(spacing: 4) {
                    Text(String(process.sessionID)).font(.code(11)).foregroundStyle(Theme.textSecondary)
                    if process.isOwnSession {
                        Image(systemName: "person.crop.circle").foregroundStyle(Theme.accent).help("PuggleDB’s own session")
                    }
                }
            }
            .width(min: 45, ideal: 60)
            TableColumn("Status", value: \.stateText) { process in SQLServerProcessState(process: process) }
                .width(min: 70, ideal: 105)
            TableColumn("Login", value: \.login) { process in Text(process.login).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Database", value: \.databaseText) { process in Text(process.database ?? "").lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Command", value: \.commandText) { process in
                Text(process.command ?? "").font(.code(11)).foregroundStyle(process.taskState == nil ? Theme.textTertiary : Theme.textPrimary).lineLimit(1)
            }
            .width(min: 60, ideal: 110)
            TableColumn("Application", value: \.application) { process in Text(process.application).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 120)
            TableColumn("Waiting For", value: \.waitText) { process in
                Text(waitText(process)).foregroundStyle(process.isBlocked ? Theme.warning : Theme.textSecondary).lineLimit(1)
                    .help(process.waitResource ?? "")
            }
            .width(min: 60, ideal: 120)
            TableColumn("Blocked By", value: \.blockerText) { process in
                Text(process.blockedBy.map(String.init) ?? process.specialBlocker?.displayName ?? "")
                    .font(.code(11)).foregroundStyle(Theme.danger).lineLimit(1)
            }
            .width(min: 50, ideal: 70)
            TableColumn("CPU", value: \.cpuMilliseconds) { process in
                Text(SQLServerAdminText.milliseconds(Double(process.cpuMilliseconds))).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Host", value: \.hostText) { process in Text(process.hostName ?? process.clientAddress ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let process = model.processes.first(where: { ids.contains($0.id) }) {
                Button("Kill Session \(process.sessionID)…") { model.kill(process) }
                    .disabled(SQLServerServerStatus.killRefusal(for: process) != nil || model.isReadOnly)
                if process.taskState != nil {
                    Button("Show Live Plan") { model.showLivePlan(of: process.sessionID) }
                }
                if let blocker = process.blockedBy {
                    Button("Show Blocking Session \(blocker)") { model.reveal(blocker) }
                }
                Divider()
                Button("Copy Session ID") { SQLServerAdminText.copy(String(process.sessionID)) }
            }
        }
        .overlay {
            SQLServerLoadOverlay(isLoading: !model.hasLoadedProcesses, isEmpty: model.shownProcesses.isEmpty, problem: model.processesProblem,
                                 emptySymbol: "bolt.horizontal", emptyTitle: "No Sessions",
                                 emptyMessage: "No session matches the search and filters.")
        }
    }

    private func waitText(_ process: SQLServerProcess) -> String { process.waitText }
}

/// A session's state as a colored dot and its words.
private struct SQLServerProcessState: View {
    let process: SQLServerProcess

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).lineLimit(1)
        }
        .help(help)
    }

    private var text: String { process.stateText }

    private var color: Color {
        if process.isHeadBlocker || process.isBlocked { return Theme.danger }
        if process.taskState != nil { return Theme.success }
        if process.openTransactionCount > 0 { return Theme.warning }
        return Theme.textTertiary.opacity(0.6)
    }

    private var help: String {
        if process.isHeadBlocker {
            return "Heads a blocking chain: \(SQLServerAdminText.plural(process.blockedSessionCount, "session")) wait on it"
                + (process.taskState == nil ? ", though it runs nothing: it holds an open transaction’s locks" : "")
        }
        if process.isBlocked { return "Waiting for a lock another session holds" }
        if process.openTransactionCount > 0 { return "Sleeping with an open transaction: it holds its locks until it ends" }
        return process.taskState == nil ? "Connected, waiting for its next batch" : "Running a request"
    }
}

/// The blocking chains as a tree, always open: each head blocker, then the sessions waiting on it, indented under the
/// session they wait on. Clicking a row selects its session in the list.
private struct SQLServerBlockingTree: View {
    let model: SQLServerServerStatusModel

    /// The chains' sessions in tree order, each with its depth.
    static func rows(_ chains: [SQLServerBlockingChain], depth: Int = 0) -> [(depth: Int, chain: SQLServerBlockingChain)] {
        chains.flatMap { [(depth, $0)] + rows($0.waiters, depth: depth + 1) }
    }

    /// The tree's height: a line per session and the title, up to a point.
    static func height(_ chains: [SQLServerBlockingChain]) -> CGFloat {
        min(CGFloat(rows(chains).count) * 22 + 34, 200)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                Text(model.chains.count == 1 ? "A blocking chain" : "\(model.chains.count) blocking chains").font(.db(11.5, .semibold))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Theme.warning.opacity(0.08))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Self.rows(model.chains), id: \.chain.id) { row in
                        Button { model.reveal(row.chain.process.sessionID) } label: {
                            line(row.chain)
                                .padding(.leading, 12 + CGFloat(row.depth) * 18)
                                .padding(.trailing, 12)
                                .frame(height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(model.selectedProcess?.sessionID == row.chain.process.sessionID ? Theme.selection : .clear)
                        .accessibilityLabel("Session \(row.chain.process.sessionID)")
                        .accessibilityHint("Selects the session in the list")
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    private func line(_ chain: SQLServerBlockingChain) -> some View {
        HStack(spacing: 8) {
            Image(systemName: chain.process.isHeadBlocker ? "octagon.fill" : "arrow.turn.down.right")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(chain.process.isHeadBlocker ? Theme.danger : Theme.textTertiary)
            Text("Session \(chain.process.sessionID)").font(.code(11.5, .semibold))
            Text(chain.process.login).foregroundStyle(Theme.textSecondary)
            if chain.process.isHeadBlocker {
                RelationalBadge(text: "Head blocker", color: Theme.danger)
                Text("\(SQLServerAdminText.plural(chain.blockedCount, "session")) waiting, the longest for \(SQLServerAdminText.milliseconds(Double(chain.longestWaitMilliseconds)))")
                    .foregroundStyle(Theme.textSecondary)
                if chain.process.taskState == nil, chain.process.openTransactionCount > 0 {
                    Text("Sleeping with an open transaction").foregroundStyle(Theme.warning)
                }
            } else if let type = chain.process.waitType {
                Text("\(type) for \(SQLServerAdminText.milliseconds(Double(chain.process.waitTimeMilliseconds)))").foregroundStyle(Theme.textSecondary)
            }
            if let command = chain.process.command, chain.process.taskState != nil {
                Text(command).font(.code(11)).foregroundStyle(Theme.textTertiary)
            }
            Spacer()
        }
        .font(.db(11.5))
        .lineLimit(1)
    }
}

/// The selected session: its last batch, what it runs now, its locks, and Kill.
private struct SQLServerProcessDetailView: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        if let process = model.selectedProcess {
            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Session \(process.sessionID)").font(.db(12.5, .semibold))
                        Text(facts(process)).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        if process.command?.uppercased().contains("KILLED") == true {
                            Button("Rollback Progress") { model.readRollbackProgress() }
                        }
                        Button("Open in Console") { model.openInConsole(model.details?.lastBatch, database: process.database) }
                            .disabled(model.details?.lastBatch?.isEmpty != false)
                        Button("Kill Process…") { model.kill(process) }
                            .disabled(model.killRefusal != nil)
                            .help(model.killRefusal ?? "Stop this session")
                    }
                    .font(.db(12))
                    if let progress = model.rollbackProgress {
                        Text(progress).font(.db(11.5)).foregroundStyle(Theme.warning).textSelection(.enabled)
                    }
                    if let problem = model.detailsProblem {
                        Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
                    }
                    if let running = model.details?.runningStatement, !running.isEmpty {
                        Text(model.details?.runningObject.map { "Running now, in \($0)" } ?? "Running now").font(.db(11, .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        RelationalSQLPreview(text: running, syntax: syntax, fontSize: 11.5)
                            .frame(minHeight: 40, maxHeight: 90)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    }
                    Text(lastBatchTitle).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    RelationalSQLPreview(text: model.details?.lastBatch ?? "", syntax: syntax, fontSize: 11.5)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
                .padding(10)
                .frame(minWidth: 380)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Its Locks").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    Table((model.details?.locks ?? []).sorted(using: model.detailLockOrder), sortOrder: $model.detailLockOrder) {
                        TableColumn("Mode", value: \.mode) { lock in Text(lock.mode).lineLimit(1) }.width(min: 40, ideal: 60)
                        TableColumn("On", value: \.onText) { lock in Text(lock.object ?? lock.resourceType).font(.code(11)).lineLimit(1).help(lock.resourceDescription ?? "") }
                        TableColumn("") { lock in
                            Text(lock.isWaiting ? "waiting" : "held").foregroundStyle(lock.isWaiting ? Theme.warning : Theme.textSecondary)
                        }
                        .width(55)
                    }
                    .font(.db(11.5))
                }
                .padding(10)
                .frame(minWidth: 240, idealWidth: 320)
            }
        } else {
            EmptyStateView(symbol: "bolt.horizontal", title: "Select a Session",
                           message: "Its last batch, what it runs now and the locks it holds or waits for show here.")
        }
    }

    private var syntax: any RelationalSyntax { model.connection.dialect ?? SQLServerDialect(server: nil) }

    private var lastBatchTitle: String {
        switch model.details?.lastBatchKind {
        case "RPC Event"?: "Last procedure call"
        case "No Event"?: "No batch sent yet"
        default: "Last batch"
        }
    }

    private func facts(_ process: SQLServerProcess) -> String {
        var parts: [String] = [process.login]
        if let host = process.hostName { parts.append("from \(host)") }
        if !process.application.isEmpty { parts.append(process.application) }
        if let login = process.loginTime { parts.append("signed in \(SQLServerAdminText.when(login))") }
        if process.openTransactionCount > 0 { parts.append(SQLServerAdminText.plural(process.openTransactionCount, "open transaction")) }
        if let percent = process.percentComplete, percent > 0 { parts.append(SQLServerAdminText.percent(percent) + " done") }
        if process.memoryKB > 0 { parts.append(SQLServerAdminText.kilobytes(process.memoryKB) + " of memory") }
        if let group = process.workloadGroup { parts.append("workload group \(group)") }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: Waits

private struct SQLServerStatusWaitsPane: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Idle and requested waits", isOn: $model.showsIdleWaits)
                    .help("Show background sleeps and waits a session asked for (WAITFOR), which say nothing about load")
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshNow() }
            }
            Divider()
            if let problem = model.waitsProblem {
                SQLServerRetryBar(text: problem, retry: { model.refreshNow() }, dismiss: { model.waitsProblem = nil })
                Divider()
            }
            Table(model.shownWaits, sortOrder: $model.waitOrder) {
                TableColumn("Category", value: \.categoryText) { rate in Text(rate.category.displayName).font(.db(12, .medium)) }
                    .width(min: 90, ideal: 130)
                TableColumn("Wait Time", value: \.waitTimePerSecond) { rate in Text(SQLServerAdminText.number(rate.waitTimePerSecond) + " ms/s").monospacedDigit() }
                    .width(min: 70, ideal: 90)
                TableColumn("Recent", value: \.recentWaitTimePerSecond) { rate in
                    Text(SQLServerAdminText.number(rate.recentWaitTimePerSecond) + " ms/s").monospacedDigit().foregroundStyle(Theme.textSecondary)
                        .help("The wait time, smoothed over the last readings")
                }
                .width(min: 70, ideal: 90)
                TableColumn("Average Waiters", value: \.averageWaiters) { rate in Text(SQLServerAdminText.number(rate.averageWaiters)).monospacedDigit() }
                    .width(min: 60, ideal: 100)
                TableColumn("Waiting Now", value: \.currentWaiters) { rate in Text(String(rate.currentWaiters)).monospacedDigit() }
                    .width(min: 50, ideal: 80)
                TableColumn("Since Start", value: \.cumulativeSeconds) { rate in
                    Text(SQLServerAdminText.duration(seconds: rate.cumulativeSeconds)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                }
                .width(min: 60, ideal: 90)
                TableColumn("Wait Types", value: \.waitTypesText) { rate in
                    Text(rate.waitTypes.joined(separator: ", ")).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        .help(rate.waitTypes.joined(separator: "\n"))
                }
            }
            .font(.db(12))
            .overlay {
                SQLServerLoadOverlay(isLoading: !model.hasWaitBaseline || model.waitRates.isEmpty && model.waitsProblem == nil,
                                     isEmpty: model.shownWaits.isEmpty, problem: model.waitsProblem, emptySymbol: "hourglass",
                                     emptyTitle: "No Waits", emptyMessage: "Nothing waited between the last two readings.",
                                     loadingText: "Measuring the waits between two readings…")
            }
        }
    }
}

// MARK: File I/O

private struct SQLServerStatusFilesPane: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.filesProblem {
                SQLServerRetryBar(text: problem, retry: { model.refreshNow() }, dismiss: { model.filesProblem = nil })
                Divider()
            }
            Table(model.shownFileRates, sortOrder: $model.fileOrder) {
                TableColumn("Database", value: \.databaseText) { rate in Text(rate.file.database ?? "Database \(rate.file.databaseID)").lineLimit(1) }
                    .width(min: 70, ideal: 110)
                TableColumn("File", value: \.fileText) { rate in Text(rate.file.logicalName ?? "File \(rate.file.fileID)").font(.code(11.5)).lineLimit(1) }
                    .width(min: 70, ideal: 120)
                TableColumn("Kind", value: \.kindText) { rate in Text(rate.file.kind ?? "").foregroundStyle(Theme.textSecondary) }
                    .width(min: 40, ideal: 60)
                TableColumn("Read", value: \.readMegabytesPerSecond) { rate in Text(SQLServerAdminText.number(rate.readMegabytesPerSecond) + " MB/s").monospacedDigit() }
                    .width(min: 60, ideal: 80)
                TableColumn("Written", value: \.writtenMegabytesPerSecond) { rate in Text(SQLServerAdminText.number(rate.writtenMegabytesPerSecond) + " MB/s").monospacedDigit() }
                    .width(min: 60, ideal: 80)
                TableColumn("Response Time", value: \.responseTimeMilliseconds) { rate in
                    Text(SQLServerAdminText.milliseconds(rate.responseTimeMilliseconds)).monospacedDigit()
                        .foregroundStyle(rate.responseTimeMilliseconds > 20 ? Theme.warning : Theme.textPrimary)
                        .help("How long a read or write took, on average, between the last two readings")
                }
                .width(min: 70, ideal: 100)
                TableColumn("Size", value: \.file.sizeOnDiskBytes) { rate in Text(SQLServerAdminText.bytes(rate.file.sizeOnDiskBytes)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 50, ideal: 70)
                TableColumn("Path", value: \.pathText) { rate in
                    Text(rate.file.path ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                        .help(rate.file.path ?? "")
                }
            }
            .font(.db(12))
            .overlay {
                SQLServerLoadOverlay(isLoading: !model.hasFileBaseline || model.fileRates.isEmpty && model.filesProblem == nil,
                                     isEmpty: model.fileRates.isEmpty, problem: model.filesProblem, emptySymbol: "internaldrive",
                                     emptyTitle: "No Files", emptyMessage: "The server listed no database files.",
                                     loadingText: "Measuring the files’ I/O between two readings…")
            }
        }
    }
}

// MARK: Expensive queries

private struct SQLServerStatusQueriesPane: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Picker("Show", selection: $model.queryMode) {
                    ForEach(SQLServerServerStatusModel.QueryMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Which queries")
                if model.queryMode == .recent {
                    // By the names' scalars: of two that differ only in how an accent is written, each is a choice.
                    Picker("From", selection: $model.queryDatabaseName) {
                        Text("Every database (plan cache)").tag(ScalarName?.none)
                        ForEach(model.queryDatabases, id: \.scalarName) { name in Text(name).tag(ScalarName?.some(name.scalarName)) }
                    }
                    .fixedSize()
                    .help("A database whose Query Store is on keeps its queries’ numbers through restarts")
                }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshNow() }
            }
            Divider()
            if model.queryMode == .recent {
                HStack(spacing: 6) {
                    Image(systemName: model.querySource == .planCache ? "memorychip" : "archivebox").foregroundStyle(Theme.accent)
                    Text(model.querySource.explanation).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Theme.bar)
                Divider()
            }
            if let problem = model.queriesProblem {
                SQLServerRetryBar(text: problem, retry: { model.refreshNow() }, dismiss: { model.queriesProblem = nil })
                Divider()
            }
            switch model.queryMode {
            case .recent: recentTable
            case .running: runningTable
            }
        }
    }

    private var recentTable: some View {
        Table(model.shownRecentQueries, selection: $model.selectedQueryIDs, sortOrder: $model.recentQueryOrder) {
            TableColumn("Query", value: \.queryText) { query in
                Text(SQLServerAdminText.oneLine(query.statement ?? query.queryHash)).font(.code(11)).lineLimit(1).help(query.statement ?? "")
            }
            .width(min: 160, ideal: 280)
            TableColumn("Executions", value: \.executionsPerMinute) { query in Text(SQLServerAdminText.number(query.executionsPerMinute) + "/min").monospacedDigit() }
                .width(min: 60, ideal: 85)
            TableColumn("CPU", value: \.cpuPerSecond) { query in Text(SQLServerAdminText.number(query.cpuPerSecond) + " ms/s").monospacedDigit() }
                .width(min: 60, ideal: 80)
            TableColumn("Logical Reads", value: \.logicalReadsPerSecond) { query in Text(SQLServerAdminText.number(query.logicalReadsPerSecond) + "/s").monospacedDigit() }
                .width(min: 60, ideal: 90)
            TableColumn("Physical Reads", value: \.physicalReadsPerSecond) { query in Text(SQLServerAdminText.number(query.physicalReadsPerSecond) + "/s").monospacedDigit() }
                .width(min: 60, ideal: 90)
            TableColumn("Writes", value: \.logicalWritesPerSecond) { query in Text(SQLServerAdminText.number(query.logicalWritesPerSecond) + "/s").monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Average", value: \.averageOrNone) { query in
                Text(query.averageDurationMilliseconds.map(SQLServerAdminText.milliseconds) ?? "—").monospacedDigit()
            }
            .width(min: 50, ideal: 75)
            TableColumn("Plans", value: \.planCount) { query in
                Text(String(query.planCount)).monospacedDigit().foregroundStyle(query.planCount > 5 ? Theme.warning : Theme.textSecondary)
                    .help(query.planCount > 5 ? "Many plans for one query: it may want parameters" : "Plans cached for the query")
            }
            .width(min: 35, ideal: 45)
            TableColumn("Database", value: \.databaseText) { query in Text(query.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let query = model.recentQueries.first(where: { ids.contains($0.id) }) {
                Button("Open in Console") { model.openInConsole(query.statement, database: query.database) }.disabled(query.statement == nil)
                Button("Copy the Query") { SQLServerAdminText.copy(query.statement ?? "") }.disabled(query.statement == nil)
                if query.source == .planCache {
                    Button("Show Plan") { model.showPlan(of: query) }.disabled(query.planHandle == nil)
                }
            }
        } primaryAction: { ids in
            if let query = model.recentQueries.first(where: { ids.contains($0.id) }) { model.openInConsole(query.statement, database: query.database) }
        }
        .overlay {
            SQLServerLoadOverlay(isLoading: model.isMeasuringQueries, isEmpty: model.recentQueries.isEmpty, problem: model.queriesProblem,
                                 emptySymbol: "flame", emptyTitle: "No Expensive Queries",
                                 emptyMessage: "No query did work worth showing since the last reading.",
                                 loadingText: "Measuring: the first numbers come after \(Int(max(model.interval, SQLServerServerStatusModel.minimumQuerySpan))) seconds…")
        }
    }

    private var runningTable: some View {
        Table(model.shownActiveQueries, selection: $model.selectedQueryIDs, sortOrder: $model.activeQueryOrder) {
            TableColumn("Session", value: \.sessionID) { query in Text(String(query.sessionID)).font(.code(11)).foregroundStyle(Theme.textSecondary) }
                .width(min: 45, ideal: 60)
            TableColumn("Query", value: \.queryText) { query in
                Text(SQLServerAdminText.oneLine(query.statement ?? query.command)).font(.code(11)).lineLimit(1).help(query.statement ?? "")
            }
            .width(min: 160, ideal: 260)
            TableColumn("For", value: \.elapsedMilliseconds) { query in Text(SQLServerAdminText.milliseconds(Double(query.elapsedMilliseconds))).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("CPU", value: \.cpuMilliseconds) { query in Text(SQLServerAdminText.milliseconds(Double(query.cpuMilliseconds))).monospacedDigit() }
                .width(min: 50, ideal: 70)
            TableColumn("Logical Reads", value: \.logicalReads) { query in Text(query.logicalReads.formatted()).monospacedDigit() }
                .width(min: 60, ideal: 90)
            TableColumn("Rows", value: \.rowCount) { query in Text(query.rowCount.formatted()).monospacedDigit() }
                .width(min: 40, ideal: 60)
            TableColumn("Memory", value: \.grantedMemoryOrNone) { query in
                Text(query.grantedMemoryKB.map(SQLServerAdminText.kilobytes) ?? "").foregroundStyle(Theme.textSecondary)
                    .help(memoryHelp(query))
            }
            .width(min: 50, ideal: 75)
            TableColumn("Waiting For", value: \.waitTypeText) { query in
                Text(query.waitType ?? "").foregroundStyle(query.blockedBy != nil ? Theme.warning : Theme.textSecondary).lineLimit(1)
            }
            .width(min: 60, ideal: 100)
            TableColumn("Database", value: \.databaseText) { query in Text(query.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let query = model.activeQueries.first(where: { ids.contains($0.id) }) {
                Button("Show Live Plan") { model.showLivePlan(of: query.sessionID) }
                Button("Open in Console") { model.openInConsole(query.statement, database: query.database) }.disabled(query.statement == nil)
                Button("Copy the Query") { SQLServerAdminText.copy(query.statement ?? "") }.disabled(query.statement == nil)
                Divider()
                Button("Show Session \(query.sessionID)") { model.reveal(query.sessionID) }
            }
        } primaryAction: { ids in
            if let query = model.activeQueries.first(where: { ids.contains($0.id) }) { model.showLivePlan(of: query.sessionID) }
        }
        .overlay {
            if model.activeQueries.isEmpty {
                EmptyStateView(symbol: "flame", title: "Nothing Running", message: "No other session is running a query now.")
            }
        }
    }

    private func memoryHelp(_ query: SQLServerActiveQuery) -> String {
        var parts: [String] = []
        if let value = query.requestedMemoryKB { parts.append("asked for \(SQLServerAdminText.kilobytes(value))") }
        if let value = query.grantedMemoryKB { parts.append("granted \(SQLServerAdminText.kilobytes(value))") }
        if let value = query.usedMemoryKB { parts.append("using \(SQLServerAdminText.kilobytes(value))") }
        return parts.joined(separator: ", ")
    }
}

// MARK: Locks

private struct SQLServerStatusLocksPane: View {
    @Bindable var model: SQLServerServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Toggle("Only those waited for", isOn: $model.onlyWaitedLocks)
                Toggle("Database locks", isOn: $model.includesDatabaseLocks).help("Show the shared lock every session holds on its database")
                RelationalSearchField(text: $model.lockSearch, placeholder: "Search locks", width: 170)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshNow() }
            }
            Divider()
            if let problem = model.locksProblem {
                SQLServerRetryBar(text: problem, retry: { model.refreshNow() }, dismiss: { model.locksProblem = nil })
                Divider()
            }
            Table(model.shownLocks, sortOrder: $model.lockOrder) {
                TableColumn("Session", value: \.sessionID) { lock in Text(String(lock.sessionID)).font(.code(11)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 45, ideal: 60)
                TableColumn("Status", value: \.stateText) { lock in
                    Label(lock.isWaiting ? lock.status.capitalized : "Held", systemImage: lock.isWaiting ? "hourglass" : "lock.fill")
                        .foregroundStyle(lock.isWaiting ? Theme.warning : Theme.textSecondary)
                }
                .width(min: 60, ideal: 80)
                TableColumn("Mode", value: \.mode) { lock in Text(lock.mode).font(.code(11.5)).lineLimit(1) }
                    .width(min: 40, ideal: 60)
                TableColumn("Kind", value: \.resourceType) { lock in Text(lock.resourceType).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 50, ideal: 80)
                TableColumn("Object", value: \.objectText) { lock in Text(lock.object ?? "").font(.code(11.5)).lineLimit(1) }
                    .width(min: 70, ideal: 130)
                TableColumn("Resource", value: \.resourceText) { lock in
                    Text(lock.resourceDescription ?? "").font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .width(min: 60, ideal: 110)
                TableColumn("Database", value: \.databaseText) { lock in Text(lock.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 50, ideal: 80)
                TableColumn("Count", value: \.count) { lock in Text(String(lock.count)).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                    .width(min: 35, ideal: 45)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let lock = model.locks.first(where: { ids.contains($0.id) }) {
                    Button("Show Session \(lock.sessionID)") { model.reveal(lock.sessionID) }
                }
            } primaryAction: { ids in
                if let lock = model.locks.first(where: { ids.contains($0.id) }) { model.reveal(lock.sessionID) }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: !model.hasLoadedLocks, isEmpty: model.shownLocks.isEmpty, problem: model.locksProblem,
                                     emptySymbol: "lock.open", emptyTitle: model.onlyWaitedLocks ? "Nobody Is Waiting" : "No Locks",
                                     emptyMessage: model.onlyWaitedLocks ? "No session is waiting for a lock." : "No other session holds a lock now.")
            }
        }
    }
}

// MARK: What the columns sort by

/// What a session's columns show, which a click on their header sorts by.
fileprivate extension SQLServerProcess {
    var stateText: String {
        if isHeadBlocker { return "blocking" }
        if isBlocked { return "blocked" }
        if let state = taskState { return state.lowercased() }
        return status
    }

    var waitText: String {
        guard let type = waitType, waitTimeMilliseconds > 0 || isBlocked else { return waitType ?? "" }
        return "\(type) · \(SQLServerAdminText.milliseconds(Double(waitTimeMilliseconds)))"
    }

    var databaseText: String { database ?? "" }
    var commandText: String { command ?? "" }
    var blockerText: String { blockedBy.map(String.init) ?? specialBlocker?.displayName ?? "" }
    var hostText: String { hostName ?? clientAddress ?? "" }
}

fileprivate extension SQLServerWaitRate {
    var categoryText: String { category.displayName }
    var waitTypesText: String { waitTypes.joined(separator: ", ") }
}

fileprivate extension SQLServerFileIORate {
    var databaseText: String { file.database ?? "Database \(file.databaseID)" }
    var fileText: String { file.logicalName ?? "File \(file.fileID)" }
    var kindText: String { file.kind ?? "" }
    var pathText: String { file.path ?? "" }
}

fileprivate extension SQLServerExpensiveQuery {
    var queryText: String { SQLServerAdminText.oneLine(statement ?? queryHash) }
    /// The average duration; a query without one goes first.
    var averageOrNone: Double { averageDurationMilliseconds ?? -1 }
    var databaseText: String { database ?? "" }
}

fileprivate extension SQLServerActiveQuery {
    var queryText: String { SQLServerAdminText.oneLine(statement ?? command) }
    var grantedMemoryOrNone: Int64 { grantedMemoryKB ?? -1 }
    var waitTypeText: String { waitType ?? "" }
    var databaseText: String { database ?? "" }
}

fileprivate extension SQLServerLock {
    var stateText: String { isWaiting ? status.capitalized : "Held" }
    var onText: String { object ?? resourceType }
    var objectText: String { object ?? "" }
    var resourceText: String { resourceDescription ?? "" }
    var databaseText: String { database ?? "" }
}
