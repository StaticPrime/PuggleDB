import AppKit
import PuggleDBKit
import SwiftUI

/// The Explain tab: how the server runs the query. The winning plan's stages are shown in the order the documents go
/// through them (an index or collection scan first, the result last), with what each one examined and returned, and the
/// whole reply can be shown as JSON.
struct ExplainView: View {
    let model: CollectionTabModel
    @State private var showsJSON = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    model.explain(verbosity: .executionStats)
                } label: {
                    Label("Run Explain", systemImage: "play.fill")
                }
                .controlSize(.small)
                .help("Run the query bar’s query with explain (⇧⌘E)")
                Button {
                    model.explain(verbosity: .allPlansExecution)
                } label: {
                    Text("Run Full Explain")
                }
                .controlSize(.small)
                .help("Also try every plan the server considered")
                if model.isExplaining { ProgressView().controlSize(.small) }
                Spacer()
                Toggle("View JSON", isOn: $showsJSON)
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .disabled(model.explanation == nil)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            Divider()
            if let error = model.explainError {
                EmptyStateView(symbol: "xmark.octagon", title: "Explain Failed", message: error)
            } else if let explanation = model.explanation {
                if showsJSON {
                    CodeEditor(text: .constant(ShellSyntax.formatPretty(explanation)), isEditable: false, wraps: false)
                } else {
                    PlanView(plan: ExplainPlan(explanation))
                }
            } else {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "Explain the Query",
                               message: "See how the server runs the query bar’s query: whether it uses an index, and how many documents it reads to find the results.",
                               buttonTitle: "Run Explain") { model.explain() }
            }
        }
    }
}

/// What an explain reply says, read for display.
struct ExplainPlan {
    struct Stage: Identifiable {
        let id = UUID()
        var name: String
        var detail: String?
        var returned: Int?
        var examined: Int?
        var keysExamined: Int?
        var milliseconds: Int?
    }

    /// The winning plan's stages, the first one the documents pass through first.
    var stages: [Stage] = []
    var returned: Int?
    var documentsExamined: Int?
    var keysExamined: Int?
    var milliseconds: Int?
    var usesIndex = false
    var namespace: String?
    var rejectedPlans = 0

    init(_ reply: BSONDocument) {
        // An aggregation whose later stages the query layer can't run explains in a list: a `$cursor` stage (the
        // query's own plan) and then each further stage, with its statistics.
        if let stages = reply["stages"]?.arrayValue?.compactMap(\.documentValue), !stages.isEmpty {
            read(stages.first?["$cursor"]?.documentValue ?? [:])
            if returned == nil { returned = stages.last?["nReturned"]?.exactInteger }
            for stage in stages.dropFirst() {
                guard let name = stage.keys.first, name.hasPrefix("$") else { continue }
                let detail = stage[name].map { value -> String in
                    if case .document(let document) = value { return ShellSyntax.format(.document(document)) }
                    return ShellSyntax.format(value)
                }
                let step = Stage(name: name, detail: detail, returned: stage["nReturned"]?.exactInteger, examined: nil, keysExamined: nil,
                                 milliseconds: stage["executionTimeMillisEstimate"]?.exactInteger)
                self.stages.append(step)
            }
            return
        }
        read(reply)
    }

    /// The query's plan and statistics: what an `explain` of a find gives, or an aggregation's `$cursor` stage.
    private mutating func read(_ reply: BSONDocument) {
        let planner = reply["queryPlanner"]?.documentValue ?? [:]
        namespace = planner["namespace"]?.stringValue
        var winning = planner["winningPlan"]?.documentValue ?? [:]
        if let queryPlan = winning["queryPlan"]?.documentValue { winning = queryPlan }
        rejectedPlans = planner["rejectedPlans"]?.arrayValue?.count ?? 0
        let execution = reply["executionStats"]?.documentValue
        returned = execution?["nReturned"]?.exactInteger
        documentsExamined = execution?["totalDocsExamined"]?.exactInteger
        keysExamined = execution?["totalKeysExamined"]?.exactInteger
        milliseconds = execution?["executionTimeMillis"]?.exactInteger
        // Statistics per stage come from executionStages, which has the same shape as the plan.
        let executionStages = execution?["executionStages"]?.documentValue
        stages = Self.flatten(winning, statistics: executionStages).reversed()
        usesIndex = stages.contains { Self.indexStages.contains($0.name) }
    }

    /// The stages that read an index: scans of one, `_id` lookups, text and geospatial searches.
    static let indexStages: Set<String> = [
        "IXSCAN", "EXPRESS_IXSCAN", "COUNT_SCAN", "DISTINCT_SCAN", "IDHACK", "EXPRESS_IDHACK", "CLUSTERED_IXSCAN",
        "EXPRESS_CLUSTERED_IXSCAN", "TEXT_MATCH", "TEXT_OR", "GEO_NEAR_2D", "GEO_NEAR_2DSPHERE",
    ]

    /// A stage and the stages under it (`inputStage`, the first of `inputStages`, or on a sharded cluster the first
    /// shard's plan), the last one first.
    private static func flatten(_ stage: BSONDocument, statistics: BSONDocument?) -> [Stage] {
        guard let name = stage["stage"]?.stringValue else { return [] }
        var detail: [String] = []
        let shards = stage["shards"]?.arrayValue?.compactMap(\.documentValue) ?? []
        if let first = shards.first {
            let shardName = first["shardName"]?.stringValue ?? "a shard"
            detail.append(shards.count == 1 ? "on \(shardName)" : "\(shards.count) shards; the plan on \(shardName)")
        }
        if let index = stage["indexName"]?.stringValue { detail.append("index \(index)") }
        if let keyPattern = stage["keyPattern"]?.documentValue {
            detail.append(ShellSyntax.format(.document(keyPattern)))
        } else if let keyPattern = stage["keyPattern"]?.stringValue {
            detail.append(keyPattern)  // MongoDB 8.0's express plans give it as text
        }
        if let filter = stage["filter"]?.documentValue { detail.append("filter " + ShellSyntax.format(.document(filter))) }
        if let sort = stage["sortPattern"]?.documentValue { detail.append("sort " + ShellSyntax.format(.document(sort))) }
        if let limit = stage["limitAmount"]?.exactInteger { detail.append("limit \(limit)") }
        if let skip = stage["skipAmount"]?.exactInteger { detail.append("skip \(skip)") }
        let current = Stage(name: name, detail: detail.isEmpty ? nil : detail.joined(separator: " · "),
                            returned: statistics?["nReturned"]?.exactInteger,
                            examined: statistics?["docsExamined"]?.exactInteger,
                            keysExamined: statistics?["keysExamined"]?.exactInteger,
                            milliseconds: statistics?["executionTimeMillisEstimate"]?.exactInteger)
        if let first = shards.first {
            var plan = first["winningPlan"]?.documentValue ?? [:]
            if let queryPlan = plan["queryPlan"]?.documentValue { plan = queryPlan }
            let shardStatistics = statistics?["shards"]?.arrayValue?.first?.documentValue?["executionStages"]?.documentValue
            return [current] + flatten(plan, statistics: shardStatistics)
        }
        let input = stage["inputStage"]?.documentValue ?? stage["inputStages"]?.arrayValue?.first?.documentValue
        let inputStatistics = statistics?["inputStage"]?.documentValue ?? statistics?["inputStages"]?.arrayValue?.first?.documentValue
        return [current] + (input.map { flatten($0, statistics: inputStatistics) } ?? [])
    }
}

private struct PlanView: View {
    let plan: ExplainPlan

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    summary("Returned", plan.returned)
                    summary("Documents examined", plan.documentsExamined)
                    summary("Index keys examined", plan.keysExamined)
                    summary("Time", plan.milliseconds.map { "\($0) ms" })
                }
                Label(plan.usesIndex ? "The query uses an index." : "The query reads every document in the collection (no index is used).",
                      systemImage: plan.usesIndex ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.db(12.5))
                    .foregroundStyle(plan.usesIndex ? Theme.success : Theme.warning)
                if plan.rejectedPlans > 0 {
                    Text("The server also considered \(plan.rejectedPlans) other \(plan.rejectedPlans == 1 ? "plan" : "plans").")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let namespace = plan.namespace {
                        stageBox(name: "Collection", detail: namespace, statistics: nil, symbol: "tablecells")
                        arrow(nil)
                    }
                    ForEach(Array(plan.stages.enumerated()), id: \.element.id) { index, stage in
                        stageBox(name: Self.title(stage.name), detail: stage.detail, statistics: stage, symbol: Self.symbol(stage.name))
                        arrow(stage.returned)
                    }
                    stageBox(name: "Result", detail: plan.returned.map { "\($0.formatted()) \($0 == 1 ? "document" : "documents")" },
                             statistics: nil, symbol: "checkmark.seal")
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summary(_ title: String, _ value: Int?) -> some View {
        summary(title, value.map { $0.formatted() })
    }

    private func summary(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value ?? "—").font(.db(18, .semibold)).monospacedDigit().foregroundStyle(Theme.textPrimary)
            Text(title).font(.db(11)).foregroundStyle(Theme.textSecondary)
        }
        .padding(10)
        .frame(minWidth: 120, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.canvas))
    }

    private func stageBox(name: String, detail: String?, statistics: ExplainPlan.Stage?, symbol: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(Theme.accent).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary)
                if let detail {
                    Text(detail).font(.code(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                }
                if let statistics {
                    let parts = [statistics.examined.map { "\($0.formatted()) documents examined" },
                                 statistics.keysExamined.map { "\($0.formatted()) keys examined" },
                                 statistics.milliseconds.map { "about \($0) ms" }].compactMap { $0 }
                    if !parts.isEmpty {
                        Text(parts.joined(separator: " · ")).font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: 520, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }

    private func arrow(_ count: Int?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            if let count {
                Text("\(count.formatted())").font(.db(11)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.leading, 20)
        .frame(height: 22)
    }

    /// Stage names in words.
    static func title(_ stage: String) -> String {
        switch stage {
        case "COLLSCAN": "Collection scan"
        case "IXSCAN", "EXPRESS_IXSCAN": "Index scan"
        case "FETCH": "Fetch documents"
        case "SORT": "Sort in memory"
        case "SORT_KEY_GENERATOR": "Sort keys"
        case "PROJECTION_SIMPLE", "PROJECTION_DEFAULT", "PROJECTION_COVERED": "Projection"
        case "LIMIT": "Limit"
        case "SKIP": "Skip"
        case "COUNT", "COUNT_SCAN", "RECORD_STORE_FAST_COUNT": "Count"
        case "IDHACK", "EXPRESS_IDHACK", "EXPRESS_CLUSTERED_IXSCAN": "Find by _id"
        case "SHARD_MERGE", "SHARD_MERGE_SORT", "SINGLE_SHARD": "Shards"
        case "SHARDING_FILTER": "Shard filter"
        case "TEXT_MATCH", "TEXT_OR": "Text search"
        case "EOF": "No collection"
        case let name where name.hasPrefix("$"): name
        default: stage.capitalized.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func symbol(_ stage: String) -> String {
        switch stage {
        case "COLLSCAN": "tablecells"
        case "IXSCAN", "EXPRESS_IXSCAN", "COUNT_SCAN": "list.number"
        case "FETCH": "doc.on.doc"
        case "SORT", "SORT_KEY_GENERATOR": "arrow.up.arrow.down"
        case "LIMIT", "SKIP": "line.3.horizontal.decrease"
        case "IDHACK", "EXPRESS_IDHACK": "key.horizontal"
        case let name where name.hasPrefix("$"): "square.stack.3d.up"
        default: "gearshape"
        }
    }
}
