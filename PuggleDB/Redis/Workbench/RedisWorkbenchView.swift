import AppKit
import PuggleDBKit
import SwiftUI

/// A Workbench tab (Workbench area): the editor on top, the result cards under it (the split between them is
/// remembered), the run's progress with Stop, and, when it's shown, the Search query builder docked on the right.
struct RedisWorkbenchView: View {
    let model: RedisWorkbenchModel
    let app: AppModel
    /// The editor's height, above the results (remembered between launches).
    @AppStorage("RedisWorkbenchEditorHeight") private var editorHeight: Double = 190

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, database: model.database, tool: "Workbench") {
                RedisWorkbenchHeaderButtons(model: model)
            }
            Divider()
            HStack(spacing: 0) {
                GeometryReader { proxy in
                    let maximum = max(proxy.size.height - 140, 90)
                    VStack(spacing: 0) {
                        RedisWorkbenchEditorArea(model: model)
                            .frame(height: min(max(editorHeight, 90), maximum))
                        RedisWorkbenchSplitHandle(height: $editorHeight, maximum: maximum)
                        RedisWorkbenchResultsArea(model: model)
                    }
                }
                if model.showsQueryBuilder {
                    Divider()
                    RedisWorkbenchQueryBuilderSlot(model: model)
                        .frame(width: 440)
                }
            }
        }
        .background(Theme.canvas)
    }
}

/// Run, Run All and Stop, in the tab's header.
private struct RedisWorkbenchHeaderButtons: View {
    let model: RedisWorkbenchModel

    var body: some View {
        HStack(spacing: 4) {
            if model.isRunning {
                BarButton(title: "Stop", symbol: "stop.fill", help: "Stop the running commands (⌘.)") { model.stop() }
            }
            BarButton(title: model.editorSelection.length > 0 ? "Run Selection" : "Run", symbol: "play.fill",
                      help: "Run the command at the caret, or the selected commands (⌘↩)", isProminent: true,
                      isDisabled: model.isRunning || model.connection.session == nil) {
                model.run(all: false)
            }
            BarButton(title: "Run All", symbol: "forward.end.fill", help: "Run every command in the editor (⇧⌘↩)",
                      isDisabled: model.isRunning || model.connection.session == nil) {
                model.run(all: true)
            }
        }
    }
}

/// The editor, and the line under it: what's wrong with the underlined command, or how to run, and the output toggles.
private struct RedisWorkbenchEditorArea: View {
    @Bindable var model: RedisWorkbenchModel

    var body: some View {
        VStack(spacing: 0) {
            RedisCommandEditor(model: model)
            Rectangle().fill(Theme.divider).frame(height: 1)
            HStack(spacing: 10) {
                if let problem = model.problem {
                    Label(problem.message, systemImage: "exclamationmark.circle.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(problem.message)
                } else {
                    Text("⌘↩ runs the command at the caret or the selection, ⇧⌘↩ runs them all. ⌃Space completes.")
                        .font(.db(11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                if model.connection.isCluster {
                    Toggle("Every Primary", isOn: $model.runsOnEveryPrimary)
                        .help("Run commands about the whole server (DBSIZE, INFO, KEYS…) on every primary of the cluster, with a reply from each")
                }
                Toggle("Raw Output", isOn: $model.rawOutput)
                    .help("Show replies’ text as it is, rather than with every byte outside plain ASCII escaped")
                Toggle("Group Results", isOn: $model.groupResults)
                    .help("Put a run’s results in one card, as text, rather than a card each")
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.db(11))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Theme.bar)
        }
    }
}

/// The divider between the editor and the results: dragged, it makes the editor taller or shorter (VoiceOver can
/// adjust it too).
private struct RedisWorkbenchSplitHandle: View {
    @Binding var height: Double
    let maximum: CGFloat
    @State private var startHeight: Double?

    var body: some View {
        Theme.bar
            .frame(height: 6)
            .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startHeight ?? min(height, Double(maximum))
                        if startHeight == nil { startHeight = start }
                        height = min(max(start + value.translation.height, 90), Double(maximum))
                    }
                    .onEnded { _ in startHeight = nil }
            )
            .accessibilityElement()
            .accessibilityLabel("Editor height")
            .accessibilityValue("\(Int(height)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: height = min(height + 40, Double(maximum))
                case .decrement: height = max(height - 40, 90)
                @unknown default: break
                }
            }
    }
}

/// The result cards, newest run first, with the run's progress above them, or how to begin when there are none.
private struct RedisWorkbenchResultsArea: View {
    let model: RedisWorkbenchModel

    var body: some View {
        VStack(spacing: 0) {
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
            }
            if model.cards.isEmpty && !model.isRunning {
                if model.isLoadingHistory {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Results Yet",
                                   message: "Type commands above, then press ⌘↩ to run the one at the caret or ⇧⌘↩ to run them all. New to Redis? The tutorials have commands to try.",
                                   buttonTitle: "Show Tutorials") {
                        model.connection.workspace?.inspector.show(.tutorials)
                    }
                }
            } else {
                resultsBar
                Divider()
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            Color.clear.frame(height: 0).id("top")
                            if let progress = model.progress {
                                RedisWorkbenchProgressRow(progress: progress) { model.stop() }
                            }
                            ForEach(model.cards) { card in
                                RedisWorkbenchCardView(card: card, model: model)
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: model.isRunning) { _, running in
                        if running { withAnimation { reader.scrollTo("top", anchor: .top) } }
                    }
                }
            }
        }
    }

    private var resultsBar: some View {
        HStack(spacing: 6) {
            Text(model.cards.count == 1 ? "1 result" : "\(model.cards.count) results")
                .font(.db(11.5, .semibold))
                .foregroundStyle(Theme.textSecondary)
            if model.isLoadingHistory { ProgressView().controlSize(.mini) }
            Spacer()
            BarButton(symbol: "rectangle.expand.vertical", help: "Open every result") { model.setAllExpanded(true) }
            BarButton(symbol: "rectangle.compress.vertical", help: "Close every result") { model.setAllExpanded(false) }
            BarButton(title: "Clear Results", symbol: "trash", help: "Delete every result, and the Workbench history of this connection",
                      isDisabled: model.cards.isEmpty || model.isRunning) {
                model.clearResults()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(Theme.bar)
    }
}

/// A run in progress: the command it's on, how many have run, and Stop.
private struct RedisWorkbenchProgressRow: View {
    let progress: RedisWorkbenchModel.Progress
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(progress.current.isEmpty ? "Running…" : progress.current)
                    .font(.code(12))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
                    Text(progress.total > 1 ? "\(progress.done) of \(progress.total) done · \(Self.elapsed(since: progress.startedAt, now: context.date))"
                         : "Waiting for the reply · \(Self.elapsed(since: progress.startedAt, now: context.date))")
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer()
            Button("Stop", action: stop)
                .controlSize(.small)
                .help("Stop the running commands (⌘.)")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.accent.opacity(0.5), lineWidth: 1))
    }

    static func elapsed(since start: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(start))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }
}

/// Where the Search query builder docks (⌘B): the panel its area provides (`RedisWorkbenchModel.queryBuilderPanel`),
/// or, until then, a note.
struct RedisWorkbenchQueryBuilderSlot: View {
    let model: RedisWorkbenchModel

    var body: some View {
        if let panel = RedisWorkbenchModel.queryBuilderPanel {
            panel(model)
        } else {
            EmptyStateView(symbol: "square.stack.3d.up", title: "Visual Query Builder",
                           message: "Build a search here by dragging its parts together, then put it in the editor.")
                .background(Theme.surface)
        }
    }
}
