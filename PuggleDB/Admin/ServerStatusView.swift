import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// The Server Status tab: Charts, Current Operations and Server Info, chosen in the header.
struct ServerStatusView: View {
    @Bindable var model: ServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, tool: "Server Status") {
                Picker("Show", selection: $model.pane) {
                    ForEach(ServerStatusModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .onChange(of: model.pane) { _, pane in
                    if pane == .operations { model.refreshOperations() }
                    if pane == .info { model.loadInfo(model.info) }
                }
            }
            Divider()
            switch model.pane {
            case .charts: ChartsPane(model: model)
            case .operations: OperationsPane(model: model)
            case .info: InfoPane(model: model)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }
}

// MARK: Charts

private struct ChartsPane: View {
    @Bindable var model: ServerStatusModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SummaryLine(model: model)
                Spacer()
                Picker("Every", selection: $model.interval) {
                    ForEach(ServerStatusModel.intervals, id: \.self) { seconds in Text("\(Int(seconds)) s").tag(seconds) }
                }
                .fixedSize()
                .help("How often the charts ask the server")
                BarButton(title: model.isPaused ? "Resume" : "Pause", symbol: model.isPaused ? "play.fill" : "pause.fill",
                          help: model.isPaused ? "Resume the charts" : "Pause the charts") { model.isPaused.toggle() }
                Menu {
                    ForEach(ServerStatusModel.Chart.allCases) { chart in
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
            .font(.db(12))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.bar)
            Divider()
            if let problem = model.chartProblem {
                NoticeBar(text: problem)
                Divider()
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
                    ForEach(model.shownCharts) { chart in
                        ChartCard(chart: chart, points: model.points[chart] ?? [])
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

/// The server in a line: version, process, how long it's been up, connections and storage engine.
private struct SummaryLine: View {
    let model: ServerStatusModel

    var body: some View {
        if let sample = model.latest {
            HStack(spacing: 14) {
                item("server.rack", "\(sample.process) \(sample.version)")
                item("clock", "up \(Self.uptime(sample.uptime))")
                item("person.2", "\(sample.currentConnections.formatted()) connected")
                if let engine = sample.storageEngine { item("internaldrive", engine) }
                if let set = sample.replicaSetName {
                    item("point.3.connected.trianglepath.dotted", "\(set) · \(sample.isWritablePrimary == true ? "primary" : "secondary")")
                }
            }
            .font(.db(11.5))
            .foregroundStyle(Theme.textSecondary)
        }
    }

    private func item(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).labelStyle(.titleAndIcon)
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }
}

private struct ChartCard: View {
    let chart: ServerStatusModel.Chart
    let points: [ServerStatusModel.Point]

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
            } else {
                Chart(points) { point in
                    LineMark(x: .value("Time", point.time), y: .value(chart.unit, point.value))
                        .foregroundStyle(by: .value("Series", point.series))
                        .interpolationMethod(.monotone)
                }
                .chartLegend(position: .bottom, alignment: .leading)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel { if let number = value.as(Double.self) { Text(format(number)) } }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour().minute().second())
                    }
                }
                .frame(height: 150)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }

    /// The latest value of each line.
    private var latestText: String {
        guard let time = points.last?.time else { return "" }
        return points.filter { $0.time == time }.map { "\($0.series) \(format($0.value))" }.joined(separator: " · ")
    }

    private func format(_ value: Double) -> String {
        if value == 0 { return "0" }
        switch chart {
        case .network, .cache:
            return Int64(value).fileSize
        default:
            return abs(value) < 10 ? value.formatted(.number.precision(.fractionLength(0...1))) : Int(value.rounded()).formatted()
        }
    }
}

// MARK: Current operations

private struct OperationsPane: View {
    @Bindable var model: ServerStatusModel

    private static let kinds = ["query", "insert", "update", "remove", "getmore", "command", "killcursors", "none"]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Running at least", selection: $model.slowerThan) {
                    Text("Any time").tag(0)
                    Text("1 s").tag(1)
                    Text("3 s").tag(3)
                    Text("10 s").tag(10)
                    Text("30 s").tag(30)
                }
                .fixedSize()
                .onChange(of: model.slowerThan) { _, _ in model.refreshOperations() }
                Menu {
                    ForEach(Self.kinds, id: \.self) { kind in
                        Toggle(kind, isOn: Binding(get: { model.filter.operations.isEmpty || model.filter.operations.contains(kind) }, set: { on in
                            var kinds = model.filter.operations.isEmpty ? Set(Self.kinds) : model.filter.operations
                            if on { kinds.insert(kind) } else { kinds.remove(kind) }
                            model.filter.operations = kinds.count == Self.kinds.count ? [] : kinds
                            model.refreshOperations()
                        }))
                    }
                } label: {
                    Text(model.filter.operations.isEmpty ? "Every kind" : model.filter.operations.sorted().joined(separator: ", "))
                }
                .fixedSize()
                Toggle("Idle", isOn: $model.filter.includesIdle).onChange(of: model.filter.includesIdle) { _, _ in model.refreshOperations() }
                    .help("Show idle connections, sessions and cursors too")
                Toggle("Server’s own", isOn: $model.filter.includesSystem).onChange(of: model.filter.includesSystem) { _, _ in model.refreshOperations() }
                    .help("Show the server’s internal operations too")
                Toggle("Only mine", isOn: $model.filter.ownOnly).onChange(of: model.filter.ownOnly) { _, _ in model.refreshOperations() }
                Spacer()
                Toggle("Refresh", isOn: $model.autoRefreshesOperations).help("Refresh as often as the charts")
                BarButton(symbol: "arrow.clockwise", help: "Refresh now") { model.refreshOperations() }
                BarButton(title: "Kill", symbol: "xmark.octagon", help: "Ask the server to stop the selected operations",
                          isDisabled: model.selectedOperationEntries.isEmpty || model.isReadOnly) { model.killSelected() }
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.bar)
            Divider()
            if let notice = model.operationsNotice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.operationsNotice = nil }
                Divider()
            }
            Table(model.operations, selection: $model.selectedOperations) {
                TableColumn("Op") { operation in
                    Text(operation.opid.map { CopyText.rawValue($0) ?? ShellSyntax.format($0) } ?? "—").font(.code(11)).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 50, ideal: 70)
                TableColumn("Kind") { operation in
                    Text(kind(operation)).foregroundStyle(operation.isActive ? Theme.textPrimary : Theme.textTertiary)
                }
                .width(min: 60, ideal: 80)
                TableColumn("Namespace") { operation in Text(operation.namespace ?? "").font(.code(11.5)).lineLimit(1) }
                    .width(min: 90, ideal: 160)
                TableColumn("Running") { operation in
                    Text(running(operation)).monospacedDigit().foregroundStyle((operation.secondsRunning ?? 0) >= 3 ? Theme.warning : Theme.textSecondary)
                }
                .width(min: 60, ideal: 80)
                TableColumn("Client") { operation in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(operation.client ?? (operation.isSystem ? "server" : "")).font(.db(11.5)).lineLimit(1)
                        if let app = operation.appName { Text(app).font(.db(10)).foregroundStyle(Theme.textTertiary).lineLimit(1) }
                    }
                }
                .width(min: 90, ideal: 150)
                TableColumn("Plan") { operation in
                    Text(operation.planSummary ?? (operation.waitingForLock ? "waiting for a lock" : "")).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .width(min: 70, ideal: 140)
                TableColumn("Command") { operation in
                    Text(operation.command.map { ShellSyntax.format(.document($0)) } ?? operation.description ?? "")
                        .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let operation = model.operations.first(where: { ids.contains($0.id) }) {
                    Button("Show Details") { model.showJSON(operation) }
                    Button("Kill…") { model.selectedOperations = ids; model.killSelected() }
                        .disabled(model.isReadOnly || operation.opid == nil)
                }
            } primaryAction: { ids in
                if let operation = model.operations.first(where: { ids.contains($0.id) }) { model.showJSON(operation) }
            }
            Divider()
            HStack {
                if model.isLoadingOperations { ProgressView().controlSize(.small) }
                Text("\(model.operations.count) \(model.operations.count == 1 ? "operation" : "operations")")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                if model.operationsAreOwnOnly {
                    Text("· Only your own: seeing everyone’s needs the inprog privilege.").font(.db(11.5)).foregroundStyle(Theme.warning)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.bar)
        }
    }

    /// "query", "update"…; "idle" for a connection, session or cursor waiting; the server's own threads by name.
    private func kind(_ operation: CurrentOperation) -> String {
        if let type = operation.type, type != "op" { return type == "idleSession" ? "idle session" : type == "idleCursor" ? "idle cursor" : type }
        if !operation.isActive { return operation.isSystem ? "waiting" : "idle" }
        return operation.operation
    }

    private func running(_ operation: CurrentOperation) -> String {
        if let micro = operation.microsecondsRunning {
            let seconds = Double(micro) / 1_000_000
            return seconds < 1 ? String(format: "%.0f ms", seconds * 1000) : String(format: "%.1f s", seconds)
        }
        return operation.secondsRunning.map { "\($0) s" } ?? ""
    }
}

// MARK: Info

private struct InfoPane: View {
    @Bindable var model: ServerStatusModel

    var body: some View {
        HSplitView {
            List(selection: $model.info) {
                ForEach(ServerStatusModel.Info.allCases) { info in Text(info.rawValue).tag(info) }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 170, idealWidth: 200, maxWidth: 260)
            .onChange(of: model.info) { _, info in model.loadInfo(info) }
            Group {
                if model.info == .overview {
                    Overview(model: model)
                } else if let problem = model.infoProblems[model.info] {
                    EmptyStateView(symbol: "info.circle", title: model.info.rawValue, message: problem)
                } else if let document = model.infoDocuments[model.info] {
                    CodeEditor(text: .constant(ShellSyntax.formatPretty(document)), isEditable: false, wraps: false)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The server's main facts, from its status, build and host replies.
private struct Overview: View {
    let model: ServerStatusModel

    var body: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).font(.db(12)).foregroundStyle(Theme.textSecondary)
                        Text(row.1).font(.db(12.5)).textSelection(.enabled)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var rows: [(String, String)] {
        var rows: [(String, String)] = []
        let server = model.connection.session?.server
        if let sample = model.latest {
            rows.append(("Host", sample.host))
            rows.append(("Version", sample.version))
            rows.append(("Process", sample.process))
            rows.append(("Up for", SummaryLine.uptime(sample.uptime)))
            if let engine = sample.storageEngine { rows.append(("Storage engine", engine)) }
            rows.append(("Connections", "\(sample.currentConnections.formatted()) open, \(sample.availableConnections.formatted()) available"))
            if let resident = sample.residentMemoryMB { rows.append(("Memory", "\(resident.formatted()) MiB resident")) }
        }
        if let server {
            let topology = switch server.topology {
            case .standalone: "A standalone server"
            case .replicaSet: "A replica set" + (server.replicaSetName.map { " (\($0))" } ?? "")
            case .sharded: "A sharded cluster’s routers"
            case .loadBalanced: "Behind a load balancer"
            }
            rows.append(("Deployment", topology))
            rows.append(("Servers", server.hosts.joined(separator: ", ")))
            if let primary = server.primary { rows.append(("Primary", primary)) }
        }
        if let build = model.infoDocuments[.buildInfo] {
            if let git = build["gitVersion"]?.stringValue { rows.append(("Build", git)) }
            if let modules = build["modules"]?.arrayValue, !modules.isEmpty {
                rows.append(("Modules", modules.compactMap(\.stringValue).joined(separator: ", ")))
            }
        }
        if let host = model.infoDocuments[.hostInfo] {
            if let os = host["os"]?.documentValue {
                rows.append(("Operating system", [os["name"]?.stringValue, os["version"]?.stringValue].compactMap { $0 }.joined(separator: " ")))
            }
            if let system = host["system"]?.documentValue {
                let cores = system["numCores"].flatMap(\.exactInteger).map { "\($0) cores" }
                let memory = system["memSizeMB"].flatMap(\.exactInteger).map { "\($0.formatted()) MB of memory" }
                let arch = system["cpuArch"]?.stringValue
                let text = [cores, arch, memory].compactMap { $0 }.joined(separator: ", ")
                if !text.isEmpty { rows.append(("Machine", text)) }
            }
        }
        return rows
    }
}
