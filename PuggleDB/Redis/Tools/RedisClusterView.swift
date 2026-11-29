import AppKit
import Charts
import PuggleDBKit
import SwiftUI

/// A Cluster Details tab (Tools area): the cluster's state, slots, nodes and epoch; a chart comparing its primaries'
/// keys, memory or commands per second; and every primary with its replicas beneath, each with its address, role,
/// slots, numbers, version, uptime and (for a replica) how far behind its primary it is.
struct RedisClusterView: View {
    @Bindable var model: RedisClusterModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, tool: "Cluster Details") {
                HStack(spacing: 6) {
                    if let date = model.details?.date {
                        Text("Read at \(app.settings.redisTimestamp(date))").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                    BarButton(symbol: "arrow.clockwise", help: "Read the cluster again (⌘R)", isDisabled: !model.isCluster) { model.refresh() }
                }
                .fixedSize()
            }
            Divider()
            if let problem = model.problem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
                    Text(problemText(problem)).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Theme.warning.opacity(0.08))
                Divider()
            }
            if !model.isCluster && model.details == nil {
                EmptyStateView(symbol: "circle.hexagongrid", title: "Not a Cluster",
                               message: "Cluster Details are for cluster connections, and “\(model.connection.name)” is a single server. Its numbers are in the overview in the toolbar.")
            } else if let details = model.details {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        summary(details)
                        RedisClusterChart(model: model, details: details)
                        RedisClusterNodesTable(details: details)
                    }
                    .padding(14)
                }
            } else {
                ProgressView("Reading the cluster…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.canvas)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    /// "The cluster didn’t answer: …. Trying again in 20 s." — said quietly, the last details still shown.
    private func problemText(_ problem: String) -> String {
        var text = "The cluster couldn’t be read: \(problem)"
        if let next = model.nextRead {
            let seconds = max(1, Int(next.timeIntervalSinceNow.rounded()))
            text += " Trying again in \(seconds) s."
        }
        return text
    }

    private func summary(_ details: RedisClusterDetails) -> some View {
        let info = details.info
        let replicas = details.shards.reduce(0) { $0 + $1.replicas.count } + details.otherNodes.count
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 12) {
            RedisStatTile(label: "State", value: info.isOK ? "OK" : info.state.capitalized,
                          detail: info.isOK ? "Every slot is served" : "\(RedisToolFormat.count(info.slotsUnassigned + info.slotsFailing)) slots aren’t served",
                          symbol: info.isOK ? "checkmark.seal" : "exclamationmark.triangle")
            RedisStatTile(label: "Slots", value: "\(RedisToolFormat.count(info.slotsOK)) of \(RedisToolFormat.count(RedisSlots.count))",
                          detail: slotDetail(info), symbol: "square.grid.3x3")
            RedisStatTile(label: "Nodes", value: "\(details.shards.count + replicas)",
                          detail: "\(details.shards.count) \(details.shards.count == 1 ? "primary" : "primaries"), \(replicas) \(replicas == 1 ? "replica" : "replicas")",
                          symbol: "circle.hexagongrid")
            RedisStatTile(label: "Epoch", value: "\(info.currentEpoch)", detail: "This node’s: \(info.myEpoch)", symbol: "clock.arrow.circlepath")
            RedisStatTile(label: "Version", value: details.version.map { "Redis \($0)" } ?? "—",
                          detail: details.uptimeSeconds.map { "Up \(RedisToolFormat.duration(seconds: $0))" }, symbol: "server.rack")
            RedisStatTile(label: "Signed In As", value: details.user.isEmpty ? "default" : details.user, detail: "The ACL user", symbol: "person")
        }
    }

    private func slotDetail(_ info: RedisClusterDetails.Info) -> String {
        var parts: [String] = []
        if info.slotsPossiblyFailing > 0 { parts.append("\(RedisToolFormat.count(info.slotsPossiblyFailing)) possibly failing") }
        if info.slotsFailing > 0 { parts.append("\(RedisToolFormat.count(info.slotsFailing)) failing") }
        if info.slotsUnassigned > 0 { parts.append("\(RedisToolFormat.count(info.slotsUnassigned)) unassigned") }
        return parts.isEmpty ? "All assigned and served" : parts.joined(separator: ", ")
    }
}

/// One primary's bar.
private struct RedisClusterBar: Identifiable {
    let address: String
    let value: Double
    var id: String { address }
}

/// The primaries side by side: keys, memory or commands per second, one bar each.
private struct RedisClusterChart: View {
    @Bindable var model: RedisClusterModel
    let details: RedisClusterDetails
    @State private var selected: String?

    var body: some View {
        let bars = details.shards.map { shard in
            RedisClusterBar(address: shard.primary.address, value: value(shard.primary.stats))
        }
        RedisReportCard(title: "Primaries", subtitle: "Compared by \(model.measure.title.lowercased())") {
            Picker("Compare", selection: $model.measure) {
                ForEach(RedisClusterModel.Measure.allCases) { measure in Text(measure.title).tag(measure) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        } content: {
            Chart(bars) { bar in
                BarMark(x: .value(model.measure.title, bar.value), y: .value("Primary", bar.address), height: .fixed(14))
                    .foregroundStyle(Theme.accent.opacity(selected == nil || selected == bar.address ? 1 : 0.45))
                    .cornerRadius(3)
                    .annotation(position: .trailing, spacing: 4) {
                        Text(format(bar.value)).font(.db(10.5).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                    }
            }
            .chartXScale(domain: 0...(ticks(bars).last ?? 1))
            .chartXAxis {
                AxisMarks(values: ticks(bars)) { value in
                    AxisGridLine().foregroundStyle(Theme.divider)
                    AxisValueLabel { if let number = value.as(Double.self) { Text(number == 0 ? "0" : format(number)).font(.db(10)) } }
                }
            }
            .chartYAxis { AxisMarks(position: .leading) { _ in AxisValueLabel().font(.code(10)) } }
            .chartYSelection(value: $selected)
            // Each primary's address sits above its bar, so each gets room for both.
            .frame(height: CGFloat(max(bars.count, 1)) * 46 + 26)
        }
    }

    /// The value axis' ticks, up to the longest bar.
    private func ticks(_ bars: [RedisClusterBar]) -> [Double] {
        let top = bars.map(\.value).max() ?? 0
        return model.measure == .memory ? RedisChartAxis.byteTicks(upTo: top) : RedisChartAxis.countTicks(upTo: top)
    }

    private func value(_ stats: RedisClusterNodeStats?) -> Double {
        switch model.measure {
        case .keys: Double(stats?.keys ?? 0)
        case .memory: Double(stats?.usedMemory ?? 0)
        case .commands: stats?.commandsPerSecond ?? 0
        }
    }

    private func format(_ value: Double) -> String {
        switch model.measure {
        case .keys: RedisToolFormat.compact(value)
        case .memory: RedisToolFormat.bytes(value)
        case .commands: RedisToolFormat.rate(value)
        }
    }
}

/// A node's row: a primary, or one of its replicas beneath it.
nonisolated private struct RedisClusterNodeRow: Identifiable, Sendable {
    let node: RedisClusterDetails.Node
    var children: [RedisClusterNodeRow]

    var id: String { node.id }
    var address: String { node.address }
    var keys: Int64 { node.stats?.keys ?? -1 }
    var memory: Int64 { node.stats?.usedMemory ?? -1 }
    var commands: Double { node.stats?.commandsPerSecond ?? -1 }
    var clients: Int { node.stats?.connectedClients ?? -1 }
    var slots: Int { node.slotCount }
}

/// Every primary with its replicas beneath.
private struct RedisClusterNodesTable: View {
    let details: RedisClusterDetails
    @State private var sortOrder = [KeyPathComparator(\RedisClusterNodeRow.address)]
    @State private var selection: Set<RedisClusterNodeRow.ID> = []
    /// Primaries whose replicas are folded away; every primary starts open.
    @State private var collapsed: Set<RedisClusterNodeRow.ID> = []

    var body: some View {
        let rows = (details.shards.map { shard in
            RedisClusterNodeRow(node: shard.primary, children: shard.replicas.map { RedisClusterNodeRow(node: $0, children: []) })
        } + details.otherNodes.map { RedisClusterNodeRow(node: $0, children: []) }).sorted(using: sortOrder)
        let count = rows.reduce(0) { $0 + 1 + $1.children.count }
        RedisReportCard(title: "Nodes", subtitle: "Primaries, with their replicas beneath") {
            Table(of: RedisClusterNodeRow.self, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Address", value: \.address) { row in
                    HStack(spacing: 5) {
                        Circle().fill(healthColor(row.node.health)).frame(width: 7, height: 7)
                            .help(healthText(row.node.health))
                        Text(row.address).font(.code(11.5)).lineLimit(1)
                        if row.node.isMyself { PostgresBadge(text: "asked", color: Theme.textSecondary).help("The node PuggleDB asked about the cluster") }
                    }
                }
                .width(min: 130, ideal: 150)
                TableColumn("Role") { row in
                    Text(row.node.role == .primary ? "Primary" : "Replica").foregroundStyle(row.node.role == .primary ? Theme.textPrimary : Theme.textSecondary)
                }
                .width(min: 50, ideal: 60)
                TableColumn("Slots", value: \.slots) { row in
                    Text(slotText(row.node)).font(.code(11)).lineLimit(1).help(slotHelp(row.node))
                }
                .width(min: 55, ideal: 80)
                TableColumn("Keys", value: \.keys) { row in
                    number(row.keys < 0 ? nil : RedisToolFormat.count(row.keys))
                }
                .width(min: 50, ideal: 65)
                TableColumn("Memory", value: \.memory) { row in
                    number(row.memory < 0 ? nil : RedisToolFormat.bytes(row.memory))
                }
                .width(min: 50, ideal: 70)
                TableColumn("Commands/s", value: \.commands) { row in
                    number(row.commands < 0 ? nil : RedisToolFormat.rate(row.commands))
                }
                .width(min: 50, ideal: 80)
                TableColumn("Clients", value: \.clients) { row in
                    number(row.clients < 0 ? nil : RedisToolFormat.count(row.clients))
                }
                .width(min: 40, ideal: 55)
                Group {
                    TableColumn("Network In / Out") { (row: RedisClusterNodeRow) in
                        if let stats = row.node.stats, let input = stats.networkInputKbps, let output = stats.networkOutputKbps {
                            Text(RedisToolFormat.kilobits(in: input, out: output)).monospacedDigit().lineLimit(1)
                        } else {
                            Text("—").foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .width(min: 80, ideal: 105)
                    TableColumn("Version") { (row: RedisClusterNodeRow) in
                        Text(row.node.stats?.version ?? "—").foregroundStyle(Theme.textSecondary)
                    }
                    .width(min: 45, ideal: 50)
                    TableColumn("Uptime") { (row: RedisClusterNodeRow) in
                        Text(row.node.stats?.uptimeSeconds.map(RedisToolFormat.duration(seconds:)) ?? "—").foregroundStyle(Theme.textSecondary)
                    }
                    .width(min: 45, ideal: 60)
                    TableColumn("Replica Lag") { (row: RedisClusterNodeRow) in
                        if row.node.role == .replica {
                            Text(lagText(row.node)).foregroundStyle(lagColor(row.node)).help(lagHelp(row.node))
                        } else {
                            Text("")
                        }
                    }
                    .width(min: 60, ideal: 80)
                }
            } rows: {
                ForEach(rows) { row in
                    if row.children.isEmpty {
                        TableRow(row)
                    } else {
                        DisclosureTableRow(row, isExpanded: Binding(get: { !collapsed.contains(row.id) },
                                                                     set: { if $0 { collapsed.remove(row.id) } else { collapsed.insert(row.id) } })) {
                            ForEach(row.children) { TableRow($0) }
                        }
                    }
                }
            }
            .font(.db(12))
            .frame(height: CGFloat(min(max(count, 3), 14)) * 24 + 30)
            .contextMenu(forSelectionType: RedisClusterNodeRow.ID.self) { ids in
                let addresses = (details.nodes.filter { ids.contains($0.id) }).map(\.address)
                if !addresses.isEmpty {
                    Button(addresses.count == 1 ? "Copy Address" : "Copy Addresses") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(addresses.joined(separator: "\n"), forType: .string)
                    }
                }
            }
            if details.nodes.contains(where: { $0.statsProblem != nil }) {
                ForEach(details.nodes.filter { $0.statsProblem != nil }) { node in
                    Label("\(node.address): \(node.statsProblem ?? "")", systemImage: "info.circle")
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func number(_ text: String?) -> some View {
        Text(text ?? "—")
            .monospacedDigit()
            .foregroundStyle(text == nil ? Theme.textTertiary : Theme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// "0-5460", or "3 ranges" for several.
    private func slotText(_ node: RedisClusterDetails.Node) -> String {
        guard node.role == .primary else { return "" }
        if node.slots.isEmpty { return "none" }
        if node.slots.count == 1, let range = node.slots.first { return range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)" }
        return "\(node.slots.count) ranges"
    }

    private func slotHelp(_ node: RedisClusterDetails.Node) -> String {
        guard node.role == .primary else { return "A replica serves its primary’s slots only when it takes over" }
        var text = node.slots.map { $0.lowerBound == $0.upperBound ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ", ")
        text += " (\(RedisToolFormat.count(node.slotCount)) slots)"
        if !node.migrating.isEmpty { text += "; \(node.migrating.count) moving away" }
        if !node.importing.isEmpty { text += "; \(node.importing.count) coming in" }
        return text
    }

    private func healthColor(_ health: RedisClusterDetails.Health) -> Color {
        switch health {
        case .online: Theme.success
        case .possiblyFailing, .loading: Theme.warning
        case .failed: Theme.danger
        case .unknown: Theme.textTertiary
        }
    }

    private func healthText(_ health: RedisClusterDetails.Health) -> String {
        switch health {
        case .online: "Online"
        case .possiblyFailing: "Another node can’t reach it"
        case .failed: "The cluster agrees it failed"
        case .loading: "Loading its data"
        case .unknown: "Joining, or without an address"
        }
    }

    private func lagText(_ node: RedisClusterDetails.Node) -> String {
        if node.stats?.primaryLinkUp == false { return "Link down" }
        guard let lag = node.replicationLag else { return "—" }
        return lag == 0 ? "In step" : RedisToolFormat.bytes(lag) + " behind"
    }

    private func lagColor(_ node: RedisClusterDetails.Node) -> Color {
        if node.stats?.primaryLinkUp == false { return Theme.danger }
        return (node.replicationLag ?? 0) > 1_000_000 ? Theme.warning : Theme.textSecondary
    }

    private func lagHelp(_ node: RedisClusterDetails.Node) -> String {
        var text = "How much of its primary’s replication stream it hasn’t applied yet"
        if let seconds = node.stats?.secondsSincePrimaryIO { text += "; it last heard from its primary \(seconds) s ago" }
        return text
    }
}
