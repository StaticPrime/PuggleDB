import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// One number in the overview: its symbol, its value written short, and what it is.
struct RedisOverviewMetric: Identifiable {
    let id: String
    let symbol: String
    let text: String
    let help: String

    /// The metrics a reading has, in the strip's order; those the server didn't report (INFO restricted, a proxy that
    /// reports no CPU time) are left out.
    static func metrics(of overview: RedisOverview, keysInDatabase: Int64?, database: Int?) -> [RedisOverviewMetric] {
        var metrics: [RedisOverviewMetric] = []
        switch overview.cpu {
        case .calculating:
            metrics.append(RedisOverviewMetric(id: "cpu", symbol: "cpu", text: "Calculating…",
                                               help: "CPU use is worked out from two readings, so it shows from the next one on."))
        case .percent(let value, let maximum):
            let limit = maximum > 100 ? ", of up to \(RedisToolFormat.percent(maximum)) with its I/O threads" : ""
            metrics.append(RedisOverviewMetric(id: "cpu", symbol: "cpu", text: RedisToolFormat.percent(value),
                                               help: "CPU: \(value.formatted(.number.precision(.fractionLength(0...4))))% of one core\(limit)"))
        case .unavailable:
            break
        }
        if let rate = overview.commandsPerSecond {
            metrics.append(RedisOverviewMetric(id: "ops", symbol: "bolt.horizontal", text: RedisToolFormat.compact(rate) + "/s",
                                               help: "Commands per second: \(RedisToolFormat.rate(rate))"))
        }
        if let memory = overview.usedMemory {
            var help = "Memory used: \(RedisToolFormat.bytes(memory))"
            if let peak = overview.peakMemory { help += ", at most \(RedisToolFormat.bytes(peak)) since the server started" }
            if let limit = overview.maxMemory, limit > 0 { help += ", of a limit of \(RedisToolFormat.bytes(limit))" }
            metrics.append(RedisOverviewMetric(id: "memory", symbol: "memorychip", text: RedisToolFormat.bytes(memory), help: help))
        }
        if let keys = overview.totalKeys {
            var help = "\(RedisToolFormat.count(keys)) \(keys == 1 ? "key" : "keys")" + (overview.mode == .cluster ? " in the cluster" : " in every database")
            if let database, let inDatabase = keysInDatabase, inDatabase != keys { help += "; \(RedisToolFormat.count(inDatabase)) in db\(database)" }
            metrics.append(RedisOverviewMetric(id: "keys", symbol: "key", text: RedisToolFormat.compact(Double(keys)), help: help))
        }
        if let clients = overview.connectedClients {
            let whole = clients.rounded() == clients
            let text = whole ? RedisToolFormat.compact(clients) : "~" + RedisToolFormat.compact(clients.rounded())
            metrics.append(RedisOverviewMetric(id: "clients", symbol: "person.2", text: text,
                                               help: overview.mode == .cluster ? "Connected clients, on the median node" : "Connected clients"))
        }
        if let input = overview.networkInputKbps, let output = overview.networkOutputKbps {
            metrics.append(RedisOverviewMetric(id: "network", symbol: "network",
                                               text: "↓" + RedisToolFormat.compact(input) + " ↑" + RedisToolFormat.compact(output),
                                               help: "Network: \(RedisToolFormat.kilobits(input)) in, \(RedisToolFormat.kilobits(output)) out"))
        }
        return metrics
    }
}

/// The toolbar's overview (Tools area): the connection in front at a glance (`workspace.frontConnection`): CPU,
/// commands per second, memory, keys, clients and network traffic, in two short rows so it fits beside the toolbar's
/// buttons. Clicking it shows the details: a sparkline for each metric, each node's numbers in a cluster, and how often
/// to read the server.
struct RedisOverviewStrip: View {
    let workspace: RedisWorkspaceModel
    /// The strip keeps one width, whatever its numbers say, so the toolbar never shuffles its buttons as they change:
    /// room for two rows of three short numbers (and "Calculating…" for CPU).
    static let width: CGFloat = 176

    var body: some View {
        @Bindable var model = workspace.overview
        Button {
            model.showsDetails.toggle()
        } label: {
            content(model)
                .padding(.horizontal, 7)
                .frame(width: Self.width, height: 30, alignment: .leading)
                .clipped()
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.hover.opacity(0.6)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $model.showsDetails, arrowEdge: .bottom) {
            RedisOverviewPopover(model: model, workspace: workspace)
        }
        .help(helpText(model))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Overview")
        .accessibilityValue(spokenValue(model))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.showsDetails.toggle() }
    }

    @ViewBuilder private func content(_ model: RedisOverviewModel) -> some View {
        if let overview = model.overview, model.connection != nil {
            let metrics = RedisOverviewMetric.metrics(of: overview, keysInDatabase: model.keysInFrontDatabase, database: workspace.frontDatabase)
            if metrics.isEmpty {
                line("gauge.with.dots.needle.0percent", "No Metrics")
            } else {
                let half = (metrics.count + 1) / 2
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 7) { ForEach(metrics.prefix(half)) { cell($0) } }
                    HStack(spacing: 7) { ForEach(metrics.dropFirst(half)) { cell($0) } }
                }
            }
        } else if let connection = workspace.frontConnection {
            if connection.session == nil {
                line("gauge.with.dots.needle.0percent", connection.wasLost ? "Connection Lost" : "Connecting…")
            } else {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Reading…").font(.db(10.5)).foregroundStyle(Theme.textSecondary)
                }
            }
        } else {
            line("gauge.with.dots.needle.0percent", "Not Connected")
        }
    }

    private func cell(_ metric: RedisOverviewMetric) -> some View {
        HStack(spacing: 2) {
            Image(systemName: metric.symbol)
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 10)
            Text(metric.text)
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            Text(text).font(.db(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).fixedSize()
        }
    }

    private func helpText(_ model: RedisOverviewModel) -> String {
        guard let connection = workspace.frontConnection else { return "Connect to a Redis server to see how it’s doing." }
        if model.overview?.isRestricted == true, model.overview?.hasMetrics == false {
            return "“\(connection.name)” doesn’t let this user run INFO, so the overview has nothing to show. Click for details."
        }
        return "How “\(connection.name)” is doing, read \(RedisRefreshInterval.title(model.interval).lowercased()). Click for details."
    }

    private func spokenValue(_ model: RedisOverviewModel) -> String {
        guard let overview = model.overview else { return workspace.frontConnection == nil ? "Not connected" : "Reading" }
        let metrics = RedisOverviewMetric.metrics(of: overview, keysInDatabase: model.keysInFrontDatabase, database: workspace.frontDatabase)
        return metrics.isEmpty ? "No metrics" : metrics.map(\.help).joined(separator: ". ")
    }
}

// MARK: Details

/// The overview's details: the server, a sparkline for each metric, each node's numbers in a cluster, and how often to
/// read the server.
struct RedisOverviewPopover: View {
    @Bindable var model: RedisOverviewModel
    let workspace: RedisWorkspaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let overview = model.overview, model.connection != nil {
                if overview.hasMetrics {
                    charts(overview)
                    if overview.nodes.count > 1 { nodes(overview) }
                } else {
                    Text("This user may not run INFO on the server, so there’s nothing to show. Sign in as a user who may run it, or ask the server’s administrator.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(overview.problems) { problem in
                    Label("\(problem.node.address): \(problem.message)", systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if workspace.frontConnection == nil {
                Text("Connect to a Redis server to see how it’s doing.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            } else {
                ProgressView("Reading the server…").controlSize(.small)
            }
            if let problem = model.problem {
                Label(problem, systemImage: "xmark.octagon.fill")
                    .font(.db(11))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 460)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let connection = workspace.frontConnection {
                ColorDot(color: Theme.connectionColor(connection.color), size: 8)
                Text(connection.name).font(.db(13, .semibold)).lineLimit(1)
                Text(serverLine).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            } else {
                Text("Overview").font(.db(13, .semibold))
            }
            Spacer()
        }
    }

    /// "Redis 8.2.1 · primary · up 3d 4h".
    private var serverLine: String {
        guard let overview = model.overview else { return "" }
        var parts: [String] = []
        if let version = overview.version { parts.append((overview.serverName == "redis" ? "Redis " : overview.serverName + " ") + version.description) }
        switch overview.mode {
        case .cluster: parts.append("cluster of \(overview.nodes.count) nodes")
        case .sentinel: parts.append("through Sentinel")
        case .standalone: if let role = overview.role { parts.append(role == .primary ? "primary" : "replica") }
        }
        if let uptime = overview.uptimeSeconds { parts.append("up " + RedisToolFormat.duration(seconds: uptime)) }
        return parts.joined(separator: " · ")
    }

    private func charts(_ overview: RedisOverview) -> some View {
        let history = model.history
        let settings = workspace.app?.settings
        let stamp: (Date) -> String = { date in settings?.redisTimestamp(date) ?? date.formatted(date: .omitted, time: .standard) }
        func series(_ value: (RedisMetricsPoint) -> Double?) -> [RedisSparkPoint] {
            history.compactMap { point in value(point).map { RedisSparkPoint(date: point.date, value: $0) } }
        }
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            if overview.cpu != .unavailable {
                RedisSparkCard(title: "CPU", value: overview.cpu.percentValue.map(RedisToolFormat.percent) ?? "Calculating…",
                               points: series(\.cpuPercent), format: RedisToolFormat.percent, timestamp: stamp)
            }
            if let rate = overview.commandsPerSecond {
                RedisSparkCard(title: "Commands per Second", value: RedisToolFormat.rate(rate), points: series(\.commandsPerSecond),
                               format: RedisToolFormat.rate, timestamp: stamp)
            }
            if let memory = overview.usedMemory {
                RedisSparkCard(title: "Memory", value: RedisToolFormat.bytes(memory), points: series { $0.usedMemory.map(Double.init) },
                               format: RedisToolFormat.bytes, timestamp: stamp)
            }
            if let keys = overview.totalKeys {
                RedisSparkCard(title: "Keys", value: RedisToolFormat.count(keys), points: series { $0.totalKeys.map(Double.init) },
                               format: { RedisToolFormat.count(Int64($0.rounded())) }, timestamp: stamp)
            }
            if let clients = overview.connectedClients {
                RedisSparkCard(title: "Connected Clients", value: RedisToolFormat.compact(clients), points: series(\.connectedClients),
                               format: RedisToolFormat.compact, timestamp: stamp)
            }
            if let input = overview.networkInputKbps {
                RedisSparkCard(title: "Network In", value: RedisToolFormat.kilobits(input), points: series(\.networkInputKbps),
                               format: RedisToolFormat.kilobits, timestamp: stamp)
            }
            if let output = overview.networkOutputKbps {
                RedisSparkCard(title: "Network Out", value: RedisToolFormat.kilobits(output), points: series(\.networkOutputKbps),
                               format: RedisToolFormat.kilobits, timestamp: stamp)
            }
        }
    }

    private func nodes(_ overview: RedisOverview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Nodes").font(.db(12, .semibold))
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                GridRow {
                    ForEach(["Node", "Role", "CPU", "Commands/s", "Memory", "Keys", "Clients"], id: \.self) { title in
                        Text(title).font(.db(10.5, .medium)).foregroundStyle(Theme.textTertiary)
                    }
                }
                ForEach(overview.nodes) { node in
                    GridRow {
                        Text(node.node.address).font(.code(10.5)).lineLimit(1)
                        Text(node.role == .replica ? "replica" : "primary").foregroundStyle(Theme.textSecondary)
                        Text(node.cpu.percentValue.map(RedisToolFormat.percent) ?? (node.cpu == .calculating ? "…" : "—"))
                        Text(node.commandsPerSecond.map(RedisToolFormat.rate) ?? "—")
                        Text(node.usedMemory.map(RedisToolFormat.bytes) ?? "—")
                        Text(node.keys.map(RedisToolFormat.count) ?? "—")
                        Text(node.connectedClients.map(RedisToolFormat.count) ?? "—")
                    }
                    .font(.db(11).monospacedDigit())
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("Read").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            Picker("Read the server", selection: $model.interval) {
                ForEach(RedisRefreshInterval.choices, id: \.self) { seconds in Text(RedisRefreshInterval.short(seconds)).tag(seconds) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("How often the overview reads the server in front")
            Spacer()
            if model.isReading { ProgressView().controlSize(.small) }
            Button("Refresh") { model.refresh() }
                .controlSize(.small)
                .disabled(workspace.frontConnection?.session == nil)
        }
    }
}

/// One value of a sparkline.
struct RedisSparkPoint: Identifiable {
    let date: Date
    let value: Double
    var id: Date { date }
}

/// A metric's card in the overview's details: its name and latest value over a small chart of its history; pointing
/// at the chart reads the value at that time.
struct RedisSparkCard: View {
    let title: String
    let value: String
    let points: [RedisSparkPoint]
    let format: (Double) -> String
    /// How a reading's time is written (the settings' way).
    var timestamp: (Date) -> String = { $0.formatted(date: .omitted, time: .standard) }
    @State private var selection: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                Spacer(minLength: 4)
                if let selected {
                    Text(timestamp(selected.date)).font(.db(10)).foregroundStyle(Theme.textTertiary)
                }
                Text(selected.map { format($0.value) } ?? value).font(.db(12, .semibold).monospacedDigit()).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            if points.count < 2 {
                Text("Gathering readings…")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .center)
            } else {
                Chart {
                    ForEach(points) { point in
                        AreaMark(x: .value("Time", point.date), y: .value(title, point.value))
                            .foregroundStyle(Theme.accent.opacity(0.1))
                            .interpolationMethod(.monotone)
                        LineMark(x: .value("Time", point.date), y: .value(title, point.value))
                            .foregroundStyle(Theme.accent)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                            .interpolationMethod(.monotone)
                    }
                    if let selected {
                        RuleMark(x: .value("Time", selected.date)).foregroundStyle(Theme.divider).lineStyle(StrokeStyle(lineWidth: 1))
                        PointMark(x: .value("Time", selected.date), y: .value(title, selected.value))
                            .foregroundStyle(Theme.accent)
                            .symbolSize(40)
                    }
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
                .chartYScale(domain: 0...max(points.map(\.value).max() ?? 1, 0.000_001) * 1.1)
                .chartXSelection(value: $selection)
                .frame(height: 34)
                .accessibilityLabel("\(title) over the last readings")
                .accessibilityValue("Latest \(value)")
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.canvas))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }

    /// The reading nearest the pointer.
    private var selected: RedisSparkPoint? {
        guard let selection else { return nil }
        return points.min { abs($0.date.timeIntervalSince(selection)) < abs($1.date.timeIntervalSince(selection)) }
    }
}
