import AppKit
import Observation
import PuggleDBKit

/// One result card in a Workbench: a command's result, or a whole run's when results are grouped, with how it's shown
/// (the views `RedisVisualization.choice` allows, Text first), whether it's open, and its text as escaped or raw output.
/// Each card is one entry of the connection's Workbench history (`historyRun`), so it comes back when a Workbench opens
/// on the connection again, unless its reply is larger than the history keeps.
@Observable
final class RedisWorkbenchCard: Identifiable {
    /// What the card holds.
    nonisolated enum Content: Sendable {
        /// One command's result.
        case result(RedisWorkbenchResult)
        /// A whole run in one card (Group Results, or a script's `[results=silent]`): each command and its reply.
        case run(RedisWorkbenchRun)
    }

    let id: UUID
    let content: Content
    var isExpanded: Bool
    /// The view it shows.
    var view: RedisVisualization
    /// The views that apply, Text first.
    let choice: RedisVisualizationChoice
    /// How its strings are shown: escaped (every byte visible) or raw UTF-8.
    var replyMode: RedisReplyText.Mode
    /// The reply is larger than the history keeps (1 MB): it shows now, but won't come back.
    let isTooLargeToStore: Bool
    /// It came from the history rather than a run in this Workbench.
    let isFromHistory: Bool
    /// Text formatted away from the main thread, for big replies, by mode.
    private(set) var formatted: [RedisReplyText.Mode: String] = [:]
    /// Text formatted on the spot, for small replies, by mode.
    @ObservationIgnored private var textCache: [RedisReplyText.Mode: String] = [:]
    @ObservationIgnored private var formatting: Set<RedisReplyText.Mode> = []
    @ObservationIgnored private var searchCache: RedisSearchReply??
    @ObservationIgnored private var chartCache: [RedisTimeSeriesSeries]??
    @ObservationIgnored private var clientsCache: [RedisClientInfo]?
    @ObservationIgnored private var pointsCache: [RedisGeoPoint]??

    /// A reply bigger than this is formatted away from the main thread.
    static let formatsInBackgroundAbove = 64 * 1024

    init(id: UUID = UUID(), content: Content, replyMode: RedisReplyText.Mode, isExpanded: Bool = true, isFromHistory: Bool = false,
         prefersChart: Bool = true) {
        self.id = id
        self.content = content
        self.replyMode = replyMode
        self.isExpanded = isExpanded
        self.isFromHistory = isFromHistory
        switch content {
        case .result(let result):
            let stored: Bool = if case .notStored = result.outcome { false } else { true }
            choice = result.outcome.reply != nil && stored ? RedisVisualization.choice(for: result.command, reply: result.outcome.reply) : .textOnly
            isTooLargeToStore = Self.estimatedSize(of: result) > RedisWorkbenchHistory.maximumStoredResultBytes
        case .run(let run):
            choice = .textOnly
            isTooLargeToStore = run.results.reduce(0) { $0 + Self.estimatedSize(of: $1) } > RedisWorkbenchHistory.maximumStoredResultBytes
        }
        var view = choice.defaultView
        if view == .chart, !prefersChart { view = .text }
        self.view = view
    }

    // MARK: What it holds

    var result: RedisWorkbenchResult? {
        if case .result(let result) = content { result } else { nil }
    }

    var run: RedisWorkbenchRun? {
        if case .run(let run) = content { run } else { nil }
    }

    /// The command, for a single result.
    var command: RedisCommand? { result?.command }

    /// The command as written (with `[db3]` before it in another database than 0), or a grouped run's summary.
    var title: String {
        switch content {
        case .result(let result): result.text
        case .run(let run): run.summary
        }
    }

    /// The commands a grouped run ran, one per line, for the card's tooltip and Copy Command.
    var commandText: String {
        switch content {
        case .result(let result): result.text
        case .run(let run): RedisScript(run.script).commands.map(\.text).joined(separator: "\n")
        }
    }

    var isSuccess: Bool {
        switch content {
        case .result(let result): result.outcome.isSuccess
        case .run(let run): run.failed == 0 && !run.wasCancelled
        }
    }

    /// Whether its reply is only a note that it wasn't kept.
    var isNotStored: Bool {
        if case .notStored? = result?.outcome { true } else { false }
    }

    var executedAt: Date {
        switch content {
        case .result(let result): result.executedAt
        case .run(let run): run.startedAt
        }
    }

    var roundTrip: Duration {
        switch content {
        case .result(let result): result.roundTrip
        case .run(let run): run.duration
        }
    }

    var database: Int {
        switch content {
        case .result(let result): result.database
        case .run(let run): run.results.first?.database ?? run.database
        }
    }

    /// The server it ran on (nil when it ran on every primary).
    var node: RedisNode? { result?.node }

    /// How many commands shared its round trip (a pipeline).
    var batchCount: Int { result?.batchCount ?? 1 }

    /// "Succeeded", "Failed: …" for VoiceOver.
    var statusDescription: String {
        if isSuccess { return "Succeeded" }
        return "Failed" + (result?.outcome.problem.map { ": " + $0 } ?? "")
    }

    // MARK: Text

    /// The card's text in a mode: the reply as Redis's own command line writes it (or what went wrong), or a grouped
    /// run's transcript. Nil while a big reply is being formatted (`formatted` changes when it's ready).
    func text(in mode: RedisReplyText.Mode) -> String? {
        if let text = textCache[mode] ?? formatted[mode] { return text }
        guard estimatedReplySize > Self.formatsInBackgroundAbove else {
            let text = makeText(mode)
            textCache[mode] = text
            return text
        }
        guard !formatting.contains(mode) else { return nil }
        formatting.insert(mode)
        let content = content
        Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) { RedisWorkbenchCard.text(of: content, mode: mode) }.value
            self?.formatted[mode] = text
            self?.formatting.remove(mode)
        }
        return nil
    }

    /// The text shown now (the card's mode), formatted on the spot if need be: for Copy.
    var copyText: String { textCache[replyMode] ?? formatted[replyMode] ?? makeText(replyMode) }

    private func makeText(_ mode: RedisReplyText.Mode) -> String { Self.text(of: content, mode: mode) }

    nonisolated static func text(of content: Content, mode: RedisReplyText.Mode) -> String {
        switch content {
        case .result(let result):
            if result.nodeResults.isEmpty { return result.text(mode: mode) }
            // On every primary: each node's reply under its address.
            return result.nodeResults.map { node in
                node.node.address + "\n" + node.outcome.text(for: result.command, mode: mode)
            }.joined(separator: "\n\n")
        case .run(let run):
            return run.results.isEmpty ? "Every command succeeded." : run.transcript(mode: mode)
        }
    }

    private var estimatedReplySize: Int {
        switch content {
        case .result(let result): Self.estimatedSize(of: result)
        case .run(let run): run.results.reduce(0) { $0 + Self.estimatedSize(of: $1) }
        }
    }

    // MARK: Views

    /// The search command's reply, read for its table, plan or profile.
    var searchReply: RedisSearchReply? {
        if let cached = searchCache { return cached }
        let read = result.flatMap { result in result.outcome.reply.flatMap { RedisSearch.interpret($0, for: result.command) } }
        searchCache = .some(read)
        return read
    }

    /// The time series' samples, for the chart.
    var chartSeries: [RedisTimeSeriesSeries]? {
        if let cached = chartCache { return cached }
        let read = result.flatMap { result in result.outcome.reply.flatMap { RedisTimeSeries.chartSeries(for: result.command, reply: $0) } }
        chartCache = .some(read)
        return read
    }

    /// `CLIENT LIST`'s connections.
    var clients: [RedisClientInfo] {
        if let cached = clientsCache { return cached }
        let read = result.flatMap { $0.outcome.reply.flatMap(RedisReplyText.plainText) }.map { RedisClientList.parse($0, node: result?.node) } ?? []
        clientsCache = read
        return read
    }

    /// A GEO command's places.
    var points: [RedisGeoPoint]? {
        if let cached = pointsCache { return cached }
        var read: [RedisGeoPoint]?
        if let result, let reply = result.outcome.reply {
            if case .geo(let points)? = searchReply { read = points } else { read = RedisGeo.points(for: result.command, reply: reply) }
        }
        pointsCache = .some(read)
        return read
    }

    // MARK: History

    /// The card as one entry of the Workbench history.
    var historyRun: RedisWorkbenchRun {
        switch content {
        case .result(let result):
            var stored = result
            stored.id = 0
            let succeeded = result.outcome.isSuccess
            return RedisWorkbenchRun(id: id, script: result.text, resultsMode: .separate, replyMode: replyMode, results: [stored], commandCount: 1,
                                     succeeded: succeeded ? 1 : 0, failed: succeeded ? 0 : 1, startedAt: result.executedAt, duration: result.roundTrip,
                                     wasCancelled: result.outcome == .cancelled, database: result.database)
        case .run(let run):
            var stored = run
            stored.id = id
            stored.replyMode = replyMode
            return stored
        }
    }

    /// Cards for a run read back from the history: one per result, or one for a grouped run.
    static func cards(from run: RedisWorkbenchRun, prefersChart: (Int) -> Bool) -> [RedisWorkbenchCard] {
        if run.resultsMode == .separate, run.results.count == 1, let result = run.results.first {
            return [RedisWorkbenchCard(id: run.id, content: .result(result), replyMode: run.replyMode, isExpanded: false, isFromHistory: true,
                                       prefersChart: prefersChart(result.database))]
        }
        if run.resultsMode == .separate {
            return run.results.map { result in
                RedisWorkbenchCard(content: .result(result), replyMode: run.replyMode, isExpanded: false, isFromHistory: true,
                                   prefersChart: prefersChart(result.database))
            }
        }
        return [RedisWorkbenchCard(id: run.id, content: .run(run), replyMode: run.replyMode, isExpanded: false, isFromHistory: true)]
    }

    /// Roughly how much of the history's 1 MB a result takes, as JSON: strings that aren't UTF-8 are stored as base64.
    nonisolated static func estimatedSize(of result: RedisWorkbenchResult) -> Int {
        var size = 200 + result.text.utf8.count + result.arguments.reduce(0) { $0 + $1.count + 8 }
        if let reply = result.outcome.reply { size += estimatedSize(of: reply) }
        for node in result.nodeResults { size += node.outcome.reply.map(estimatedSize(of:)) ?? 64 }
        return size
    }

    nonisolated static func estimatedSize(of value: RedisValue) -> Int {
        switch value {
        case .bulk(let data): String(data: data, encoding: .utf8) != nil ? data.count + 16 : data.count * 4 / 3 + 16
        case .simple(let text), .bigNumber(let text): text.utf8.count + 16
        case .verbatim(_, let text): text.utf8.count + 24
        case .error(let error): error.message.utf8.count + 16
        case .integer, .double, .boolean, .null: 24
        case .array(let values), .set(let values), .push(let values): values.reduce(16) { $0 + estimatedSize(of: $1) }
        case .map(let pairs): pairs.reduce(16) { $0 + estimatedSize(of: $1.key) + estimatedSize(of: $1.value) }
        }
    }
}
