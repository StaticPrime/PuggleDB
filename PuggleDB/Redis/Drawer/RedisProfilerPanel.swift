import AppKit
import PuggleDBKit
import SwiftUI

/// The drawer's Profiler panel (Tools area): every command the server in front runs, as `MONITOR` reports it, with the
/// time, logical database and client of each, and in a cluster its node. A warning about what MONITOR costs stays in
/// view until it starts; while it runs, the bar counts the commands and the time, and offers Pause, Stop, Clear and
/// Save Log…. The list keeps to its newest line unless scrolled up.
struct RedisProfilerPanel: View {
    let drawer: RedisDrawerModel
    let app: AppModel

    var body: some View {
        let profiler = drawer.profiler
        VStack(spacing: 0) {
            RedisProfilerBar(drawer: drawer, profiler: profiler)
            Divider()
            if let problem = profiler.problem {
                NoticeBar(text: problem) { profiler.problem = nil }
                Divider()
            }
            if !profiler.hasStarted {
                RedisProfilerWelcome(drawer: drawer, profiler: profiler)
            } else if profiler.lines.isEmpty {
                VStack(spacing: 6) {
                    if profiler.isRunning {
                        ProgressView().controlSize(.small)
                        Text("Waiting for commands on “\(profiler.connection?.name ?? "")”…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    } else {
                        Text(profiler.status.receivedCount == 0 ? "No commands were seen." : "The list is empty.")
                            .font(.db(12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RedisRowTable(rows: profiler.lines, columns: columns(profiler), revision: profiler.revision,
                                 copyText: { line in profiler.showsNodes ? "[\(line.node?.address ?? "")] \(line.text)" : line.text },
                                 rowHeight: 17, accessibilityLabel: "Commands the server ran")
            }
        }
        .background(Theme.surface)
    }

    private func columns(_ profiler: RedisProfilerModel) -> [RedisRowTableColumn<RedisMonitorLine>] {
        let settings = app.settings
        var columns: [RedisRowTableColumn<RedisMonitorLine>] = [
            RedisRowTableColumn(id: "time-" + settings.redisTimestampStyle, title: "Time", width: settings.redisTimestampWidth, minWidth: 70,
                              text: { settings.redisTimestamp($0.time) }, color: { _ in Theme.textSecondaryNS },
                              tooltip: { line in "Sent by the server as \(line.timestamp)" }),
            RedisRowTableColumn(id: "db", title: "DB", width: 30, minWidth: 24, isNumeric: true, text: { String($0.database) },
                              color: { _ in Theme.textSecondaryNS }),
            RedisRowTableColumn(id: "client", title: "Client", width: 128, minWidth: 60, isMonospaced: true, text: { $0.source.text },
                              color: { _ in Theme.textSecondaryNS }),
        ]
        if profiler.showsNodes {
            columns.append(RedisRowTableColumn(id: "node", title: "Node", width: 120, minWidth: 60, isMonospaced: true, text: { $0.node?.address ?? "" },
                                             color: { _ in Theme.textSecondaryNS }))
        }
        columns.append(RedisRowTableColumn(id: "command", title: "Command", width: 520, minWidth: 120, isMonospaced: true, text: { $0.commandText },
                                         color: { _ in Theme.textPrimaryNS }, tooltip: { $0.commandText }))
        return columns
    }
}

/// The Profiler's bar: what it's watching and for how long, how many commands, and its commands.
private struct RedisProfilerBar: View {
    let drawer: RedisDrawerModel
    @Bindable var profiler: RedisProfilerModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: profiler.isRunning ? "record.circle" : profiler.isPaused ? "pause.circle" : "circle")
                .foregroundStyle(profiler.isRunning ? Theme.danger : Theme.textTertiary)
                .accessibilityHidden(true)
            Text(stateText).font(.db(11.5, .medium)).lineLimit(1).truncationMode(.middle)
            if profiler.hasStarted {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RedisToolFormat.duration(seconds: Int64(profiler.runningTime(at: context.date))))
                        .font(.db(11).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                Text(countText).font(.db(11).monospacedDigit()).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    .help(profiler.status.filterProblem ?? "")
            }
            Spacer(minLength: 6)
            Toggle("Hide PuggleDB’s Own", isOn: $profiler.hidesOwnConnections)
                .toggleStyle(.checkbox)
                .font(.db(11))
                .disabled(profiler.isRunning || profiler.isPaused || profiler.isStarting)
                .help("Leave out the commands PuggleDB itself runs (the overview’s readings, the Browser’s scans…). It takes effect when the Profiler starts.")
            BarDivider()
            if profiler.isRunning {
                BarButton(symbol: "pause.fill", help: "Pause the Profiler: its connections close until you resume") { Task { await profiler.pause() } }
                BarButton(symbol: "stop.fill", help: "Stop the Profiler") { profiler.stop() }
            } else if profiler.isPaused {
                BarButton(symbol: "play.fill", help: "Resume the Profiler") { Task { await profiler.resume() } }
                BarButton(symbol: "stop.fill", help: "Stop the Profiler") { profiler.stop() }
            } else {
                BarButton(title: "Start", symbol: "record.circle", help: startHelp, isDisabled: drawer.connection?.session == nil || profiler.isStarting) {
                    start()
                }
            }
            BarButton(symbol: "trash", help: "Clear the list (the server isn’t touched)", isDisabled: profiler.lines.isEmpty) { profiler.clear() }
            BarButton(symbol: "square.and.arrow.down", help: "Save Log…: every command the Profiler kept since it started",
                      isDisabled: !profiler.hasStarted || profiler.status.keptCount + profiler.lines.count == 0) {
                profiler.saveLog(over: drawer.workspace?.hostWindow)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Theme.bar)
    }

    private var stateText: String {
        let name = profiler.connection?.name ?? drawer.connection?.name ?? ""
        if profiler.isStarting { return "Starting on “\(name)”…" }
        switch profiler.status.state {
        case .running: return "Profiling “\(name)”"
        case .paused: return "Paused on “\(name)”"
        case .stopped: return "Stopped on “\(name)”"
        case .ready: return drawer.connection.map { "Ready to profile “\($0.name)”" } ?? "Not connected"
        }
    }

    private var countText: String {
        let status = profiler.status
        var text = "\(RedisToolFormat.count(status.receivedCount - status.hiddenCount)) \(status.receivedCount - status.hiddenCount == 1 ? "command" : "commands")"
        if status.hiddenCount > 0 { text += " · \(RedisToolFormat.count(status.hiddenCount)) of PuggleDB’s left out" }
        if status.keptCount >= RedisProfilerModel.capacity { text += " · newest \(RedisToolFormat.count(RedisProfilerModel.capacity)) shown" }
        return text
    }

    private var startHelp: String {
        guard let connection = drawer.connection else { return "Connect to a Redis server to profile it" }
        return "See every command “\(connection.name)” runs, as it runs it"
    }

    private func start() {
        guard let connection = drawer.connection else { return }
        let controller = drawer.workspace?.hostWindow?.windowController as? RedisWindowController
        Task { await profiler.start(on: connection, controller: controller) }
    }
}

/// What the Profiler does, what it costs, and Start.
private struct RedisProfilerWelcome: View {
    let drawer: RedisDrawerModel
    let profiler: RedisProfilerModel

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("See every command the server runs, from every client, as it runs it.")
                    .font(.db(12.5))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
                    Text("Profiling uses MONITOR, which makes the server send PuggleDB every command it runs. On a busy server that costs real throughput, so profile briefly, and think twice before profiling a production server.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: 520)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.warning.opacity(0.1)))
                Button(drawer.connection.map { "Start Profiling “\($0.name)”" } ?? "Start Profiling") {
                    guard let connection = drawer.connection else { return }
                    let controller = drawer.workspace?.hostWindow?.windowController as? RedisWindowController
                    Task { await profiler.start(on: connection, controller: controller) }
                }
                .disabled(drawer.connection?.session == nil || profiler.isStarting)
            }
            .padding(16)
            .frame(maxWidth: .infinity)
        }
    }
}
