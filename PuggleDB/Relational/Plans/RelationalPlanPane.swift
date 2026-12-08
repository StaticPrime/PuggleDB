import AppKit
import PuggleDBKit
import SwiftUI

/// A plan, as a plan tab shows it and as a console's Plan pane can (`RelationalPlansArea.plan(for:)`): a bar to switch
/// between the diagram, the tree and the server's text, to choose the batch's statement, to zoom, compare, save and open
/// it in a tab of its own; then the plan. The diagram has the statement's header over it: its share of the batch's
/// estimated cost, its text, what to know about it, and the indexes it misses with their CREATE INDEX (Copy, Open in
/// Console). While a query is watched live, a bar shows how far it has got.
struct RelationalPlanPane: View {
    @Bindable var document: RelationalPlanDocument
    let app: AppModel
    /// Offers Open in New Tab: a console's plan.
    var opensInTab = false

    var body: some View {
        VStack(spacing: 0) {
            RelationalPlanBar(document: document, opensInTab: opensInTab)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.surface)
    }

    @ViewBuilder private var content: some View {
        if let live = document.live, document.plan == nil {
            VStack(spacing: 0) {
                RelationalLivePlanBar(document: document, live: live)
                Divider()
                EmptyStateView(symbol: "waveform.path.ecg", title: live.isWatching ? "Waiting for the Plan" : "No Plan",
                               message: live.error ?? (live.isWatching
                                   ? "The query is starting. Its plan shows as soon as the server makes it available, and updates every second."
                                   : "The query ended before the server made its plan available."))
            }
        } else {
            switch document.phase {
            case .empty:
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Plan Yet",
                               message: RelationalConsoleWords.words(for: document.connection?.kind ?? .sqlServer).noPlanYet)
            case .making(let analyze):
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(analyze ? "Running the \(document.unit) for its actual plan…" : "Asking the server for the plan…")
                        .font(.db(12.5))
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message, let offersActualPlan):
                EmptyStateView(symbol: "xmark.octagon", title: "No Plan", message: message, buttonTitle: offersActualPlan && document.canMakeAgain ? "Show Actual Plan" : nil) {
                    document.makeAgain(analyze: true)
                }
            case .made:
                made
            }
        }
    }

    @ViewBuilder private var made: some View {
        VStack(spacing: 0) {
            if let live = document.live {
                RelationalLivePlanBar(document: document, live: live)
                Divider()
            }
            switch document.mode {
            case .diagram:
                if document.plan?.statements.isEmpty ?? true {
                    EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Statements",
                                   message: "The plan has no statements in it: the server planned nothing for the \(document.unit).")
                } else {
                    RelationalPlanStatementHeader(document: document)
                    Divider()
                    if document.statement?.root == nil {
                        EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Plan for This Statement",
                                       message: "This statement has no plan of its own: it sets something or declares a variable, which the server does without one."
                                           + ((document.plan?.statements.count ?? 0) > 1 ? " Choose another of the batch’s statements." : ""))
                    } else {
                        RelationalPlanDiagramView(document: document) {
                            document.connection?.workspace?.inspector.show(RelationalPlansArea.propertiesPaneID)
                        }
                    }
                }
            case .tree:
                if let plan = document.plan {
                    RelationalPlanView(plan: plan, analyzed: document.isActual, rolledBack: document.rolledBack, words: document.words)
                }
            case .source:
                if document.plan?.source.isEmpty ?? true {
                    EmptyStateView(symbol: "doc.plaintext", title: "No \(document.support?.planSourceName ?? "Text")",
                                   message: "This plan wasn’t read from the server’s text, so there’s none to show.")
                } else if let text = document.readableSource {
                    CodeEditor(text: .constant(text), isEditable: false, wraps: false, highlights: false)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Laying out the plan’s \(document.support?.planSourceName ?? "text")…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { document.prepareSource() }
                }
            }
        }
    }
}

/// The bar over a plan: how it shows, its statement, whether it's estimated, actual or live, zoom, and what can be done
/// with it.
struct RelationalPlanBar: View {
    @Bindable var document: RelationalPlanDocument
    var opensInTab = false

    private var controller: RelationalWindowController? {
        document.connection?.workspace?.hostWindow?.windowController as? RelationalWindowController
    }

    var body: some View {
        HStack(spacing: 8) {
            SegmentedPicker("Show", selection: $document.mode, options: [
                (value: RelationalPlanDocument.Mode.diagram, label: "Diagram"),
                (value: RelationalPlanDocument.Mode.tree, label: "Tree"),
                (value: RelationalPlanDocument.Mode.source, label: document.support?.planSourceName ?? "Text"),
            ])
            .labelsHidden()
            .layoutPriority(1)
            .disabled(document.plan == nil)
            .help("Show the plan as a diagram, as a tree with cost bars, or as the server sent it")
            if let plan = document.plan, plan.statements.count > 1, document.mode == .diagram {
                Picker("Statement", selection: Binding(get: { document.statementIndex }, set: { document.choose(statement: $0) })) {
                    ForEach(Array(plan.statements.enumerated()), id: \.offset) { index, statement in
                        Text(RelationalPlanText.title(of: statement)).tag(index)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("The batch’s statements, each with its share of the batch’s estimated cost")
            }
            if document.plan != nil || document.live != nil {
                RelationalBadge(text: kindText, color: document.live != nil ? Theme.success : (document.isActual ? Theme.accentText : Theme.textSecondary),
                                symbol: document.live != nil ? "waveform.path.ecg" : (document.isActual ? "stopwatch" : "list.bullet.indent"))
                    .help(kindHelp)
            }
            Spacer(minLength: 8)
            if document.mode == .diagram, document.plan != nil {
                IconButton(symbol: "minus.magnifyingglass", help: "Zoom Out", size: 24, iconSize: 12) { document.diagram?.zoomOut() }
                IconButton(symbol: "plus.magnifyingglass", help: "Zoom In", size: 24, iconSize: 12) { document.diagram?.zoomIn() }
                IconButton(symbol: "1.magnifyingglass", help: "Actual Size", size: 24, iconSize: 12) { document.diagram?.zoomToActualSize() }
                IconButton(symbol: "arrow.up.left.and.down.right.magnifyingglass", help: "Zoom to Fit", size: 24, iconSize: 12) { document.diagram?.zoomToFit() }
                BarDivider()
            }
            if opensInTab {
                IconButton(symbol: "macwindow.badge.plus", help: "Open Plan in New Tab", size: 24, iconSize: 12, isDisabled: document.plan == nil) {
                    controller?.openInNewTab(document)
                }
            }
            IconButton(symbol: "rectangle.split.2x1", help: "Compare Plans…", size: 24, iconSize: 12, isDisabled: document.plan == nil) {
                controller?.comparePlans(startingWith: document)
            }
            IconButton(symbol: "square.and.arrow.down", help: "Save Plan As…", size: 24, iconSize: 12, isDisabled: !document.canSave) {
                controller?.savePlan(document)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Theme.bar)
    }

    private var kindText: String {
        if document.live != nil { return "Live" }
        return document.isActual ? "Actual" : "Estimated"
    }

    private var kindHelp: String {
        if document.live != nil { return "Live Query Statistics: what each operator has done so far, read every second while the query runs" }
        return document.isActual ? "An actual plan: measured while the \(document.unit) ran" : "An estimated plan: the \(document.unit) didn’t run"
    }
}

/// Over the diagram: which statement it is and its share of the batch, its text, what's worth knowing about it, and
/// the indexes it misses.
struct RelationalPlanStatementHeader: View {
    let document: RelationalPlanDocument

    var body: some View {
        if let plan = document.plan, let statement = document.statement {
            VStack(alignment: .leading, spacing: 6) {
                if plan.statements.count > 1 {
                    RelationalPlanCostShareBar(document: document, plan: plan)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Statement \(statement.id) of \(plan.statements.count)" + (statement.kind.isEmpty ? "" : " · " + statement.kind))
                        .font(.db(12.5, .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if plan.statements.count > 1, let share = statement.costShare {
                        Text("\(Int((share * 100).rounded()))% of the batch’s estimated cost")
                            .font(.db(12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer(minLength: 8)
                    figures(statement)
                }
                if !statement.text.isEmpty {
                    Text(statement.text)
                        .font(.code(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                        .help(String(statement.text.prefix(2000)))
                }
                notes(statement)
                if !statement.missingIndexes.isEmpty {
                    RelationalPlanMissingIndexes(document: document, indexes: statement.missingIndexes)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The statement's figures: its estimated cost, or in an actual plan its time; its threads and memory.
    private func figures(_ statement: RelationalPlanStatement) -> some View {
        HStack(spacing: 12) {
            if document.isActual, let time = statement.executionTime {
                figure("Elapsed", RelationalPlanText.milliseconds(time))
            }
            if let cost = statement.estimatedCost ?? statement.root?.estimatedCost {
                figure("Estimated cost", RelationalPlanNodeText.number(cost))
            }
            if let threads = statement.degreeOfParallelism, threads > 1 {
                figure("Threads", threads.formatted())
            }
            if let grant = statement.memoryGrantKB, grant > 0 {
                figure("Memory grant", Int64(grant * 1024).formatted(.byteCount(style: .memory)))
            }
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.db(11)).foregroundStyle(Theme.textTertiary)
            Text(value).font(.db(11.5, .medium)).monospacedDigit().foregroundStyle(Theme.textPrimary)
        }
    }

    /// Rolled back, what the server warned about, and an early end to optimizing; at most three warnings here (the
    /// inspector has them all).
    @ViewBuilder private func notes(_ statement: RelationalPlanStatement) -> some View {
        if document.rolledBack {
            Label(document.support?.rolledBackNote ?? RelationalPlanView.Words().rolledBack, systemImage: "arrow.uturn.backward.circle.fill")
                .font(.db(12))
                .foregroundStyle(Theme.accentText)
        }
        ForEach(Array(statement.warnings.prefix(3).enumerated()), id: \.offset) { _, warning in
            Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                .font(.db(12))
                .foregroundStyle(Theme.warning)
                .lineLimit(2)
                .help(warning.message)
        }
        if statement.warnings.count > 3 {
            Text("And \(statement.warnings.count - 3) more warnings: choose the statement’s node to see them all in the inspector.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textTertiary)
        }
        if let reason = statement.earlyAbortReason {
            Label("The optimizer stopped looking for a better plan early (\(reason)), so this one may not be the best.", systemImage: "hourglass")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
        }
    }
}

/// The batch's statements as a bar, each as wide as its share of the batch's estimated cost; clicking one shows it.
struct RelationalPlanCostShareBar: View {
    let document: RelationalPlanDocument
    let plan: RelationalPlan

    var body: some View {
        GeometryReader { geometry in
            let gaps = CGFloat(max(plan.statements.count - 1, 0))
            let width = max(geometry.size.width - gaps, 0)
            HStack(spacing: 1) {
                ForEach(Array(plan.statements.enumerated()), id: \.offset) { index, statement in
                    let share = statement.costShare ?? 0
                    Rectangle()
                        .fill(index == document.statementIndex ? Theme.accent : Theme.accent.opacity(statement.root == nil ? 0.12 : 0.32))
                        .frame(width: max(3, width * share))
                        .contentShape(Rectangle())
                        .onTapGesture { document.choose(statement: index) }
                        .help(RelationalPlanText.title(of: statement) + (statement.text.isEmpty ? "" : ": " + String(statement.text.prefix(120))))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 6)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

/// The indexes a statement's plan misses: the first in full, the rest a click away.
struct RelationalPlanMissingIndexes: View {
    let document: RelationalPlanDocument
    let indexes: [RelationalMissingIndex]
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array((showsAll ? indexes : Array(indexes.prefix(1))).enumerated()), id: \.offset) { _, index in
                RelationalPlanMissingIndexRow(document: document, index: index)
            }
            if indexes.count > 1 {
                Button(showsAll ? "Show Fewer" : "Show \(indexes.count - 1) More Missing \(indexes.count == 2 ? "Index" : "Indexes")") { showsAll.toggle() }
                    .buttonStyle(.link)
                    .font(.db(11.5))
            }
        }
    }
}

/// An index the plan misses: its table and the gain the optimizer expects, its named CREATE INDEX, Copy, and Open in
/// Console (a script that says what the plan expects of it, in the index's database).
struct RelationalPlanMissingIndexRow: View {
    let document: RelationalPlanDocument
    let index: RelationalMissingIndex

    private var table: String { [index.schema, index.table].filter { !$0.isEmpty }.joined(separator: ".") }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lightbulb.fill")
                .foregroundStyle(Theme.success)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("An index on \(table) could make this statement about \(Int(index.impact.rounded()))% cheaper. It’s the optimizer’s hint: check the table’s indexes first, since a similar one may serve.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if !index.createStatement.isEmpty {
                    Text(index.createStatement)
                        .font(.code(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(index.createStatement, forType: .string)
            }
            .controlSize(.small)
            .help("Copy the CREATE INDEX statement")
            .disabled(index.createStatement.isEmpty)
            Button("Open in Console") {
                (document.connection?.workspace?.hostWindow?.windowController as? RelationalWindowController)?.openMissingIndex(index, from: document)
            }
            .controlSize(.small)
            .help("A new console on \(index.database.isEmpty ? "the database" : "“\(index.database)”") with the index’s script, ready to run")
            .disabled(document.connection?.session == nil)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.success.opacity(0.08)))
    }
}

/// While a query is watched: how far it has got, how long it has run, and Stop Watching.
struct RelationalLivePlanBar: View {
    let document: RelationalPlanDocument
    let live: RelationalPlanDocument.Live

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .foregroundStyle(live.isWatching ? Theme.success : Theme.textTertiary)
                .accessibilityHidden(true)
            if let progress = live.overallProgress {
                ProgressView(value: min(max(progress, 0), 1))
                    .frame(width: 130)
                    .accessibilityLabel("Query progress")
            }
            Text(state)
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
            if let elapsed = live.elapsed {
                Text(RelationalPlanNodeText.clock(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15))
                    .font(.db(12))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textSecondary)
            }
            if let error = live.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(2)
                    .help(error)
            } else if let note = live.note {
                Text(note)
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .help(note)
            }
            Spacer(minLength: 8)
            if live.isWatching {
                Button("Stop Watching") { document.stopWatching() }
                    .controlSize(.small)
                    .help("Stop reading the query’s progress; the query itself goes on")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .background(Theme.bar)
    }

    private var state: String {
        switch live.state {
        case .waiting: return "Waiting for the query’s plan…"
        case .running:
            guard let progress = live.overallProgress else { return live.isWatching ? "Running…" : "Stopped watching" }
            return (live.isWatching ? "Running: about " : "Last seen about ") + "\(Int((progress * 100).rounded()))% done"
        case .finished: return "Finished"
        }
    }
}
