import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// The Server Status tab: Charts, Activity, Locks and Settings, chosen in the header.
struct PostgresServerStatusView: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolHeader(connection: model.connection, tool: "Server Status") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(PostgresServerStatusModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Divider()
            switch model.pane {
            case .charts: PostgresChartsPane(model: model)
            case .activity: PostgresActivityPane(model: model)
            case .locks: PostgresLocksPane(model: model)
            case .settings: PostgresSettingsPane(model: model)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }
}

// MARK: Charts

private struct PostgresChartsPane: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolFilterBar {
                PostgresServerSummary(model: model)
                Spacer()
                Picker("Every", selection: $model.interval) {
                    ForEach(PostgresServerStatusModel.chartIntervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
                }
                .fixedSize()
                .help("How often the charts ask the server")
                BarButton(title: model.isPaused ? "Resume" : "Pause", symbol: model.isPaused ? "play.fill" : "pause.fill",
                          help: model.isPaused ? "Resume the charts" : "Pause the charts") { model.isPaused.toggle() }
                Menu {
                    ForEach(PostgresServerStatusModel.Chart.allCases) { chart in
                        Toggle(chart.rawValue, isOn: Binding(get: { !model.hiddenCharts.contains(chart) },
                                                             set: { if $0 { model.hiddenCharts.remove(chart) } else { model.hiddenCharts.insert(chart) } }))
                    }
                } label: {
                    Label("Charts", systemImage: "chart.xyaxis.line")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose the charts to show")
            }
            Divider()
            if let problem = model.chartProblem {
                NoticeBar(text: problem)
                Divider()
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                    ForEach(model.shownCharts) { chart in
                        PostgresChartCard(chart: chart, points: model.points[chart] ?? [], maxConnections: model.latest?.maxConnections)
                    }
                }
                .padding(12)
            }
            .overlay {
                if model.latest == nil && model.chartProblem == nil {
                    ProgressView("Asking the server…").controlSize(.small)
                }
            }
        }
        .background(Theme.canvas)
    }
}

/// The server in a line: version, how long it's been up, connections, the cache, deadlocks.
private struct PostgresServerSummary: View {
    let model: PostgresServerStatusModel

    var body: some View {
        HStack(spacing: 14) {
            item("server.rack", "PostgreSQL \(model.session.serverVersion.short)")
            if let started = model.serverStarted { item("clock", "up \(Self.uptime(since: started))") }
            if let sample = model.latest {
                item("person.2", "\(model.connectionCount.formatted()) of \(sample.maxConnections.formatted()) connections")
                    .foregroundStyle(Double(model.connectionCount) >= Double(sample.maxConnections) * 0.9 ? Theme.warning : Theme.textSecondary)
                if sample.deadlocks > 0 {
                    item("exclamationmark.triangle", "\(sample.deadlocks.formatted()) \(sample.deadlocks == 1 ? "deadlock" : "deadlocks")")
                        .foregroundStyle(Theme.warning)
                        .help("Deadlocks the server found and broke since its statistics were last reset")
                }
            }
        }
        .font(.db(11.5))
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
    }

    private func item(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).labelStyle(.titleAndIcon)
    }

    static func uptime(since date: Date) -> String {
        Duration.seconds(max(Date().timeIntervalSince(date), 0).rounded())
            .formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }
}

private struct PostgresChartCard: View {
    let chart: PostgresServerStatusModel.Chart
    let points: [PostgresServerStatusModel.Point]
    let maxConnections: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(chart.rawValue).font(.db(12.5, .semibold))
                Text(chart.unit).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            Text(latestText.isEmpty ? " " : latestText)
                .font(.db(11, .medium))
                .foregroundStyle(Theme.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
            if points.isEmpty {
                Text("Waiting for a second sample…").font(.db(11)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 150)
            } else if chart == .connections {
                Chart(points) { point in
                    AreaMark(x: .value("Time", point.time), y: .value("Connections", point.value), stacking: .standard)
                        .foregroundStyle(by: .value("State", point.series))
                        .interpolationMethod(.stepEnd)
                }
                .chartLegend(position: .bottom, alignment: .leading)
                .chartYAxis { axis }
                .chartXAxis { timeAxis }
                .frame(height: 150)
            } else {
                Chart(points) { point in
                    LineMark(x: .value("Time", point.time), y: .value(chart.unit, point.value), series: .value("Line", "\(point.series) \(point.segment)"))
                        .foregroundStyle(by: .value("Series", point.series))
                        .interpolationMethod(.monotone)
                }
                .chartLegend(position: .bottom, alignment: .leading)
                .chartYScale(domain: yDomain)
                .chartYAxis { axis }
                .chartXAxis { timeAxis }
                .frame(height: 150)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }

    /// From zero for counts and rates; for the cache, from just under its lowest ratio to 100, so small falls show.
    private var yDomain: ClosedRange<Double> {
        let values = points.map(\.value)
        let high = values.max() ?? 1
        guard chart == .cacheHits else { return 0...max(high * 1.1, chart == .temporaryFiles ? 1024 : 1) }
        let low = values.min() ?? 0
        return max(0, min(low, 99) - 1)...100
    }

    private var axis: some AxisContent {
        AxisMarks(position: .leading) { value in
            AxisGridLine()
            AxisValueLabel { if let number = value.as(Double.self) { Text(format(number)) } }
        }
    }

    private var timeAxis: some AxisContent {
        AxisMarks(values: .automatic(desiredCount: 4)) { _ in
            AxisGridLine()
            AxisValueLabel(format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute().second())
        }
    }

    /// The latest value of each line.
    private var latestText: String {
        guard let time = points.last?.time else { return "" }
        let latest = points.filter { $0.time == time }
        var text = latest.map { "\($0.series) \(format($0.value))" }.joined(separator: " · ")
        if chart == .connections {
            let total = Int(latest.map(\.value).reduce(0, +))
            text = "\(total.formatted())" + (maxConnections.map { " of \($0.formatted())" } ?? "") + " · " + text
        }
        return text
    }

    private func format(_ value: Double) -> String {
        switch chart {
        case .temporaryFiles:
            return value == 0 ? "0" : Int64(value).fileSize
        case .cacheHits:
            return value.formatted(.number.precision(.fractionLength(0...2))) + "%"
        default:
            if value == 0 { return "0" }
            return abs(value) < 10 ? value.formatted(.number.precision(.fractionLength(0...1))) : Int(value.rounded()).formatted()
        }
    }
}

// MARK: Activity

private struct PostgresActivityPane: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolFilterBar {
                Toggle("Idle", isOn: $model.showsIdle).help("Show connections that are waiting for their next statement")
                Toggle("Server’s own", isOn: $model.showsBackground).help("Show the server’s background processes: autovacuum, the checkpointer, WAL writers…")
                PostgresSearchField(text: $model.activitySearch, placeholder: "Search processes", width: 170)
                Spacer()
                Toggle("Refresh every", isOn: $model.refreshesActivity)
                Picker("Every", selection: $model.activityInterval) {
                    ForEach(PostgresServerStatusModel.activityIntervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!model.refreshesActivity)
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshActivity() }
                BarDivider()
                BarButton(title: "Cancel Query", symbol: "stop.circle", help: "Stop what the selected processes are running; their connections stay open",
                          isDisabled: model.stoppableSelection.isEmpty || model.isReadOnly) { model.stopSelected(terminating: false) }
                BarButton(title: "Terminate", symbol: "xmark.octagon", help: "Close the selected processes’ connections",
                          isDisabled: model.stoppableSelection.isEmpty || model.isReadOnly) { model.stopSelected(terminating: true) }
            }
            Divider()
            if let notice = model.activityNotice, !notice.text.isEmpty {
                NoticeBar(text: notice.text, isError: notice.isError) { model.activityNotice = nil }
                Divider()
            }
            VSplitView {
                processTable
                    .frame(minHeight: 160, idealHeight: 320)
                PostgresProcessDetail(model: model)
                    .frame(minHeight: 140, idealHeight: 200)
            }
            Divider()
            PostgresStatusBar {
                if model.isLoadingActivity { ProgressView().controlSize(.small) }
                Text(summary)
                if blockedCount > 0 {
                    Label("\(blockedCount) waiting on another", systemImage: "hourglass").foregroundStyle(Theme.warning)
                }
                Spacer()
                if model.isReadOnly {
                    Text("Read-only: PuggleDB doesn’t stop processes from here.").foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }

    private var summary: String {
        let clients = model.processes.filter(PostgresServerStatusModel.isClient)
        let active = clients.filter { $0.state == "active" }.count
        return "\(clients.count) \(clients.count == 1 ? "connection" : "connections"), \(active) running a statement"
    }

    private var blockedCount: Int { model.processes.filter { !$0.blockedBy.isEmpty }.count }

    private var processTable: some View {
        Table(model.shownProcesses, selection: $model.selectedProcessIDs) {
            TableColumn("PID") { process in
                Text(String(process.processID)).font(.code(11)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 50)
            TableColumn("State") { process in
                PostgresProcessState(process: process)
            }
            .width(min: 70, ideal: 115)
            TableColumn("Database") { process in Text(process.database ?? "").lineLimit(1) }
                .width(min: 50, ideal: 75)
            TableColumn("User") { process in Text(process.user ?? "").lineLimit(1) }
                .width(min: 40, ideal: 65)
            TableColumn("Application") { process in
                Text(process.application.isEmpty ? (PostgresServerStatusModel.isClient(process) ? "" : process.backendType) : process.application)
                    .foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 60, ideal: 100)
            TableColumn("Client") { process in Text(process.clientAddress ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 95)
            TableColumn("For") { process in
                let since = PostgresProcessText.since(process)
                Text(PostgresAdmin.elapsed(since: since))
                    .monospacedDigit()
                    .foregroundStyle(PostgresProcessText.isLong(process) ? Theme.warning : Theme.textSecondary)
                    .help(PostgresProcessText.sinceHelp(process))
            }
            .width(min: 40, ideal: 55)
            TableColumn("Waiting For") { process in
                Text(process.waitEvent ?? "").foregroundStyle(process.waitEvent?.hasPrefix("Lock") == true ? Theme.warning : Theme.textSecondary)
                    .lineLimit(1)
            }
            .width(min: 50, ideal: 95)
            TableColumn("Blocked By") { process in
                Text(process.blockedBy.map(String.init).joined(separator: ", "))
                    .font(.code(11))
                    .foregroundStyle(Theme.danger)
                    .help(process.blockedBy.isEmpty ? "" : "It’s waiting for a lock that these processes hold")
            }
            .width(min: 50, ideal: 75)
            TableColumn("Query") { process in
                Text(PostgresProcessText.oneLine(process.query))
                    .font(.code(11))
                    .foregroundStyle(process.state == "active" ? Theme.textPrimary : Theme.textTertiary)
                    .lineLimit(1)
            }
            .width(min: 120, ideal: 200)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int32.self) { ids in
            if let process = model.processes.first(where: { ids.contains($0.processID) }) {
                Button("Open the Query in a Console") { model.openInConsole(process) }
                    .disabled(process.query.isEmpty || process.query.hasPrefix("<"))
                Button("Copy the Query") { model.copyQuery(process) }
                Divider()
                Button(ids.count == 1 ? "Cancel Query…" : "Cancel \(ids.count) Queries…") {
                    model.selectedProcessIDs = ids
                    model.stopSelected(terminating: false)
                }
                .disabled(model.isReadOnly)
                Button(ids.count == 1 ? "Terminate…" : "Terminate \(ids.count) Processes…") {
                    model.selectedProcessIDs = ids
                    model.stopSelected(terminating: true)
                }
                .disabled(model.isReadOnly)
            }
        }
        .overlay {
            if model.shownProcesses.isEmpty && model.hasLoadedActivity {
                EmptyStateView(symbol: "bolt.horizontal", title: "Nothing Running",
                               message: model.showsIdle ? "No process matches." : "No connection is running a statement. Tick Idle to see the idle ones.")
            }
        }
    }
}

/// A process's state as a colored dot and its words.
private struct PostgresProcessState: View {
    let process: PGActivity

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).lineLimit(1)
        }
        .help(help)
    }

    private var text: String {
        if !process.blockedBy.isEmpty { return "waiting" }
        if let state = process.state { return state }
        return PostgresServerStatusModel.isClient(process) ? "hidden" : "background"
    }

    private var color: Color {
        if !process.blockedBy.isEmpty { return Theme.danger }
        switch process.state {
        case "active": return Theme.success
        case "idle in transaction": return Theme.warning
        case "idle in transaction (aborted)": return Theme.danger
        case "idle": return Theme.textTertiary.opacity(0.6)
        default: return Theme.accent.opacity(0.6)
        }
    }

    private var help: String {
        if !process.blockedBy.isEmpty { return "Waiting for a lock another process holds" }
        switch process.state {
        case "active": return "Running a statement"
        case "idle in transaction": return "In a transaction, between statements: it holds its locks until it ends"
        case "idle in transaction (aborted)": return "In a transaction that failed: it waits for a rollback"
        case "idle": return "Connected, waiting for its next statement"
        case nil: return PostgresServerStatusModel.isClient(process) ? "Another role’s: seeing it takes the pg_read_all_stats role" : process.backendType
        default: return process.state ?? ""
        }
    }
}

/// The selected process: its whole statement, what it's waiting on and who's waiting on it, and its locks.
private struct PostgresProcessDetail: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        if let process = model.selectedProcess {
            HSplitView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Process \(String(process.processID))").font(.db(12.5, .semibold))
                        Text(facts(process)).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Button("Open in Console") { model.openInConsole(process) }
                            .disabled(process.query.isEmpty || process.query.hasPrefix("<"))
                    }
                    .font(.db(12))
                    relations(process)
                    PostgresSQLPreview(text: process.query, fontSize: 11.5)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
                .padding(10)
                .frame(minWidth: 360)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Its Locks").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    Table(model.locks(of: process.processID)) {
                        TableColumn("Mode") { lock in Text(lock.mode).lineLimit(1) }.width(min: 90, ideal: 130)
                        TableColumn("On") { lock in Text(lock.relation ?? lock.lockType).font(.code(11)).lineLimit(1) }
                        TableColumn("") { lock in
                            Text(lock.isGranted ? "held" : "waiting").foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                        }
                        .width(50)
                    }
                    .font(.db(11.5))
                }
                .padding(10)
                .frame(minWidth: 240, idealWidth: 320)
            }
        } else {
            EmptyStateView(symbol: "bolt.horizontal", title: "Select a Process",
                           message: "Its whole statement, what it’s waiting on and the locks it holds show here.")
        }
    }

    private func facts(_ process: PGActivity) -> String {
        var parts: [String] = []
        if !process.backendType.isEmpty, process.backendType != "client backend" { parts.append(process.backendType) }
        if let started = process.backendStart { parts.append("connected \(PostgresAdmin.when(started))") }
        if let start = process.transactionStart { parts.append("transaction since \(PostgresAdmin.when(start))") }
        if let start = process.queryStart, process.state == "active" { parts.append("statement since \(PostgresAdmin.when(start))") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func relations(_ process: PGActivity) -> some View {
        let blocking = model.blocked(by: process.processID)
        if !process.blockedBy.isEmpty || !blocking.isEmpty {
            HStack(spacing: 6) {
                if !process.blockedBy.isEmpty {
                    Image(systemName: "hourglass").foregroundStyle(Theme.danger)
                    Text("Waiting on").foregroundStyle(Theme.textSecondary)
                    ForEach(process.blockedBy, id: \.self) { id in
                        Button(String(id)) { model.reveal(id) }.buttonStyle(.link)
                    }
                }
                if !blocking.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                    Text(blocking.count == 1 ? "Holding up" : "Holding up \(blocking.count):").foregroundStyle(Theme.textSecondary)
                    ForEach(blocking.prefix(8), id: \.self) { id in
                        Button(String(id)) { model.reveal(id) }.buttonStyle(.link)
                    }
                }
            }
            .font(.db(11.5))
        }
    }
}

/// How the activity list describes a process.
enum PostgresProcessText {
    /// What its time counts from: a running statement's start, an open transaction's, else its last statement's (or
    /// for the server's own processes, their start).
    static func since(_ process: PGActivity) -> Date? {
        switch process.state {
        case "active", "fastpath function call": process.queryStart
        case let state? where state.hasPrefix("idle in transaction"): process.transactionStart ?? process.queryStart
        case "idle": process.queryStart ?? process.backendStart
        default: process.backendStart
        }
    }

    static func sinceHelp(_ process: PGActivity) -> String {
        switch process.state {
        case "active", "fastpath function call": "How long its statement has been running"
        case let state? where state.hasPrefix("idle in transaction"): "How long its transaction has been open"
        case "idle": "How long since its last statement"
        default: "How long since it started"
        }
    }

    /// A statement running ten seconds or more, or a transaction open as long.
    static func isLong(_ process: PGActivity) -> Bool {
        guard process.state != "idle", process.state != nil, let since = since(process) else { return false }
        return Date().timeIntervalSince(since) >= 10
    }

    /// A statement on one line, its runs of spaces and line breaks made single spaces.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

// MARK: Locks

private struct PostgresLocksPane: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolFilterBar {
                Toggle("Only those waited for", isOn: $model.onlyAwaitedLocks)
                PostgresSearchField(text: $model.locksSearch, placeholder: "Search locks", width: 170)
                Spacer()
                Toggle("Refresh every", isOn: $model.refreshesActivity)
                Picker("Every", selection: $model.activityInterval) {
                    ForEach(PostgresServerStatusModel.activityIntervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!model.refreshesActivity)
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshActivity() }
            }
            Divider()
            if let notice = model.activityNotice, notice.isError {
                NoticeBar(text: notice.text) { model.activityNotice = nil }
                Divider()
            }
            Table(model.shownLocks) {
                TableColumn("PID") { lock in
                    Text(lock.processID == 0 ? "prepared" : String(lock.processID)).font(.code(11)).foregroundStyle(Theme.textSecondary)
                        .help(lock.processID == 0 ? "A prepared transaction’s lock, which no process holds" : "")
                }
                .width(min: 50, ideal: 64)
                TableColumn("Status") { lock in
                    Label(lock.isGranted ? "Held" : "Waiting", systemImage: lock.isGranted ? "lock.fill" : "hourglass")
                        .foregroundStyle(lock.isGranted ? Theme.textSecondary : Theme.warning)
                }
                .width(min: 70, ideal: 80)
                TableColumn("Mode") { lock in Text(lock.mode).lineLimit(1) }
                    .width(min: 100, ideal: 150)
                TableColumn("Kind") { lock in Text(lock.lockType).foregroundStyle(Theme.textSecondary) }
                    .width(min: 70, ideal: 100)
                TableColumn("Relation") { lock in Text(lock.relation ?? "").font(.code(11.5)).lineLimit(1) }
                TableColumn("Database") { lock in Text(lock.database ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 70, ideal: 110)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: PGLock.ID.self) { ids in
                if let lock = model.locks.first(where: { ids.contains($0.id) }), lock.processID != 0 {
                    Button("Show Process \(String(lock.processID))") { model.reveal(lock.processID) }
                }
            } primaryAction: { ids in
                if let lock = model.locks.first(where: { ids.contains($0.id) }), lock.processID != 0 { model.reveal(lock.processID) }
            }
            .overlay {
                if model.shownLocks.isEmpty && model.hasLoadedActivity {
                    EmptyStateView(symbol: "lock.open", title: model.onlyAwaitedLocks ? "Nobody Is Waiting" : "No Locks",
                                   message: model.onlyAwaitedLocks ? "No process is waiting for a lock." : "No other process holds a lock now.")
                }
            }
            Divider()
            PostgresStatusBar {
                if model.isLoadingActivity { ProgressView().controlSize(.small) }
                Text("\(model.locks.count) \(model.locks.count == 1 ? "lock" : "locks")")
                if model.awaitedLockCount > 0 {
                    Label("\(model.awaitedLockCount) waited for", systemImage: "hourglass").foregroundStyle(Theme.warning)
                }
                Spacer()
                Text("Double-click a lock to see its process.").foregroundStyle(Theme.textTertiary)
            }
        }
        .onAppear { if !model.hasLoadedActivity { model.refreshActivity() } }
    }
}

// MARK: Settings

private struct PostgresSettingsPane: View {
    @Bindable var model: PostgresServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolFilterBar {
                PostgresSearchField(text: $model.settingsSearch, placeholder: "Search settings", width: 190)
                Picker("Category", selection: $model.settingsCategory) {
                    Text("Every category").tag("")
                    ForEach(model.settingCategories, id: \.self) { category in Text(category).tag(category) }
                }
                .fixedSize()
                Toggle("Changed", isOn: $model.onlyChangedSettings).help("Only settings that don’t have their default value")
                Toggle("Needing a restart", isOn: $model.onlyPendingRestart)
                    .help("Only settings changed in the configuration that take effect when the server restarts")
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the settings again") { model.loadSettings() }
            }
            Divider()
            if let problem = model.settingsProblem {
                NoticeBar(text: problem) { model.settingsProblem = nil }
                Divider()
            }
            Table(model.shownSettings, selection: $model.selectedSetting) {
                TableColumn("Name") { setting in
                    HStack(spacing: 5) {
                        Text(setting.name).font(.code(11.5, .medium)).lineLimit(1)
                        if setting.pendingRestart {
                            PostgresBadge(text: "Restart needed", color: Theme.warning, symbol: "arrow.clockwise")
                                .help("Changed in the configuration: the new value takes effect when the server restarts")
                        }
                    }
                }
                .width(min: 150, ideal: 250)
                TableColumn("Value") { setting in
                    Text(PostgresSettingText.value(setting))
                        .font(.code(11.5))
                        .foregroundStyle(setting.source == "default" ? Theme.textSecondary : Theme.textPrimary)
                        .lineLimit(1)
                        .help(setting.unit.map { "\(setting.value) × \($0)" } ?? setting.value)
                }
                .width(min: 80, ideal: 130)
                TableColumn("Set By") { setting in
                    Text(setting.source).foregroundStyle(setting.source == "default" ? Theme.textTertiary : Theme.accentText).lineLimit(1)
                }
                .width(min: 60, ideal: 110)
                TableColumn("Category") { setting in Text(setting.category).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 90, ideal: 170)
                TableColumn("What It Does") { setting in
                    Text(setting.description).foregroundStyle(Theme.textSecondary).lineLimit(1).help(setting.description)
                }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: PGSetting.ID.self) { ids in
                if let setting = model.settings.first(where: { ids.contains($0.id) }) {
                    Button("Copy “\(setting.name) = \(PostgresSettingText.value(setting))”") { model.copySetting(setting) }
                }
            }
            .overlay {
                if model.isLoadingSettings && model.settings.isEmpty {
                    ProgressView("Reading the settings…").controlSize(.small)
                } else if model.shownSettings.isEmpty && !model.settings.isEmpty {
                    EmptyStateView(symbol: "slider.horizontal.3", title: "No Matches", message: "No setting matches the search and filters.")
                }
            }
            Divider()
            PostgresStatusBar {
                if model.isLoadingSettings { ProgressView().controlSize(.small) }
                Text("\(model.shownSettings.count) of \(model.settings.count) settings")
                if model.pendingRestartCount > 0 {
                    Button {
                        model.onlyPendingRestart = true
                    } label: {
                        Label("\(model.pendingRestartCount) \(model.pendingRestartCount == 1 ? "needs" : "need") a restart", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(Theme.warning)
                }
                Spacer()
                Text("Values are shown in their units: 16384 blocks of 8 kB as 128 MB.").foregroundStyle(Theme.textTertiary)
            }
        }
        .onAppear { if model.settings.isEmpty && !model.isLoadingSettings { model.loadSettings() } }
    }
}
