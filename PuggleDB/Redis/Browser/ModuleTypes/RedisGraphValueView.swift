import Observation
import PuggleDBKit
import SwiftUI

/// The view of a graph key: how many nodes it has, and that graph keys are read-only here, since the graph module is
/// no longer developed.
struct RedisGraphValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisGraphModel.init) { model in
            RedisGraphSummary(model: model)
        }
    }
}

/// A graph key's node count (`GRAPH.RO_QUERY`, which only reads, so it works on replicas and read-only connections).
@MainActor
@Observable
final class RedisGraphModel: RedisModuleEditor {
    let context: RedisKeyContext
    var phase: RedisModulePhase = .loading
    var notice: RedisModuleNotice?
    var isWorking = false
    private(set) var nodeCount: Int64?

    init(context: RedisKeyContext) {
        self.context = context
    }

    func reload() async {
        await read(replacing: true) { session in
            self.nodeCount = try await RedisGraphKeys(session: session, database: self.context.database).nodeCount(of: self.context.key)
        }
    }
}

extension RedisGraphModel: RedisModuleValueCommands {
    func canPerform(_ command: RedisModuleValueCommand) -> Bool { command == .refresh }
    func perform(_ command: RedisModuleValueCommand) { if command == .refresh { Task { await reload() } } }
    func title(for command: RedisModuleValueCommand) -> String? { nil }
}

private struct RedisGraphSummary: View {
    let model: RedisGraphModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "graph") { Task { await model.reload() } }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                Text(RedisModuleFormat.count(model.nodeCount ?? 0, "node", "nodes"))
                    .font(.db(17, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                Text("Graph keys are read-only here: the graph module is no longer developed. To look into this graph, run GRAPH.RO_QUERY in a Workbench.")
                    .font(.db(12.5))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("Count Again") { Task { await model.reload() } }
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
        }
    }
}
