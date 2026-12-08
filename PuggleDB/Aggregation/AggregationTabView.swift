import AppKit
import PuggleDBKit
import SwiftUI

/// An aggregation editor tab: where it is and its commands, the list of stages beside the selected stage's editor,
/// and below them the pipeline's output, the selected stage's input and output, Query Code and Explain.
struct AggregationTabView: View {
    let model: AggregationTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            AggregationHeader(model: model, app: app)
            Divider()
            if let problem = model.runProblem {
                HStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(3)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.danger.opacity(0.08))
                Divider()
            }
            VSplitView {
                HSplitView {
                    StageList(model: model)
                        .frame(minWidth: 220, idealWidth: 270, maxWidth: 380)
                    StageEditor(model: model)
                        .frame(minWidth: 360, maxWidth: .infinity)
                }
                .frame(minHeight: 200, idealHeight: 280)
                AggregationLowerPane(model: model, app: app)
                    .frame(minHeight: 220, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

/// Connection › database › collection, and Run, Explain, Options, the pipeline's text, history and saving.
private struct AggregationHeader: View {
    let model: AggregationTabModel
    let app: AppModel
    @State private var showsOptions = false
    @State private var showsHistory = false

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.profile.color), size: 8)
            Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            chevron
            Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.namespace.database).font(.db(12)).foregroundStyle(Theme.textSecondary)
            chevron
            Image(systemName: "tablecells").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.namespace.collection).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary)
            Text("Aggregation")
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
            Spacer()
            BarButton(title: "Run", symbol: "play.fill", help: "Run the Pipeline (⌘↩)", isProminent: true) { model.run() }
            BarButton(title: "Explain", symbol: "list.bullet.indent", help: "Show how the server runs the pipeline (⇧⌘E)") { model.explain() }
            BarButton(symbol: "slider.horizontal.3", help: "Options: allow disk use, collation, index hint") { showsOptions = true }
                .popover(isPresented: $showsOptions, arrowEdge: .bottom) { AggregateOptionsForm(model: model) }
            BarButton(symbol: "clock.arrow.circlepath", help: "Aggregation History") { showsHistory = true }
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                    QueryHistoryList(queries: app.queries, kind: .aggregation, database: model.namespace.database, collection: model.namespace.collection,
                                     hostWindow: model.hostWindow) { entry in
                        if case .aggregation(let query) = entry.body {
                            model.query = query
                            model.selectedStageID = query.stages.first?.id
                        }
                        showsHistory = false
                    }
                }
            Menu {
                Button("Copy Pipeline") { model.copyPipeline() }
                Button("Paste Pipeline") { model.pastePipeline() }
                Divider()
                Button("Open in Shell") {
                    if let statement = try? model.query.shellStatement(collection: model.namespace.collection) {
                        model.connection.workspace?.openShell(in: model.connection, database: model.namespace.database, script: statement)
                    }
                }
                Button("Create View…") { createView() }
                    .disabled(model.connection.isReadOnly)
                Button("Export Results…") {
                    (model.hostWindow?.windowController as? MainWindowController)?.exportSelectedTab()
                }
                .disabled(model.query.writes)
                Divider()
                Button("Save Aggregation…") { save() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Copy or paste the pipeline, open it in the shell, make a view from it, or save it")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }

    private func save() {
        SaveQuerySheet.show(body: .aggregation(model.query), target: model.target, existing: model.savedQueryID,
                            suggestedName: "\(model.namespace.collection) aggregation", queries: app.queries, over: model.hostWindow) { id in
            model.markSaved(as: id)
        }
    }

    private func createView() {
        let alert = NSAlert()
        alert.messageText = "Create a view from this pipeline"
        alert.informativeText = "The view shows \(model.namespace.collection)’s documents through the pipeline’s switched-on stages."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "View name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Create View")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        Task { @MainActor in
            guard await CollectionTabModel.confirm(alert, over: model.hostWindow) else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            if let problem = await model.createView(named: name) {
                let failed = NSAlert()
                failed.messageText = "The view couldn’t be created."
                failed.informativeText = problem
                _ = await CollectionTabModel.confirm(failed, over: model.hostWindow)
            }
        }
    }
}

/// The aggregation's options: allow disk use, collation and index hint.
private struct AggregateOptionsForm: View {
    let model: AggregationTabModel
    @State private var collation = ""
    @State private var hint = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Options").font(.db(13, .bold))
            Toggle("Allow disk use (for stages that need more memory)", isOn: Binding(
                get: { model.query.options.allowDiskUse ?? false },
                set: { model.query.options.allowDiskUse = $0 ? true : nil }))
            LabeledContent("Collation:") {
                TextField("{ locale: \"en\", strength: 2 }", text: $collation).font(.code(12)).frame(width: 260)
            }
            LabeledContent("Index hint:") {
                TextField("an index name, or { field: 1 }", text: $hint).font(.code(12)).frame(width: 260)
            }
            if let problem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger)
            }
            HStack {
                Spacer()
                Button("Apply") { apply() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 400)
        .onAppear {
            collation = model.query.options.collation.map { ShellSyntax.format(.document($0)) } ?? ""
            switch model.query.options.hint {
            case .indexName(let name)?: hint = name
            case .keyPattern(let pattern)?: hint = ShellSyntax.format(.document(pattern))
            case nil: hint = ""
            }
        }
    }

    private func apply() {
        problem = nil
        let collationText = collation.trimmingCharacters(in: .whitespacesAndNewlines)
        let hintText = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            model.query.options.collation = collationText.isEmpty ? nil : try ShellSyntax.parseDocument(collationText)
            if hintText.isEmpty {
                model.query.options.hint = nil
            } else if hintText.hasPrefix("{") {
                model.query.options.hint = .keyPattern(try ShellSyntax.parseDocument(hintText))
            } else {
                model.query.options.hint = .indexName(hintText)
            }
        } catch {
            problem = error.localizedDescription
        }
    }
}

// MARK: - Stages

/// The pipeline's stages in order: each with its switch, number, operator and name. Drag stages to reorder them.
private struct StageList: View {
    let model: AggregationTabModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Text("Pipeline").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    Button("Add Stage After the Selected Stage") { model.addStage() }
                    Button("Add Stage Before the Selected Stage") { model.addStage(before: true) }
                    Divider()
                    ForEach(StageOperators.all) { stageOperator in
                        Button("\(stageOperator.name) — \(stageOperator.summary)") { model.addStage(stageOperator) }
                    }
                } label: {
                    Image(systemName: "plus")
                } primaryAction: {
                    model.addStage()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Add a stage after the selected one (hold for more)")
                IconButton(symbol: "plus.square.on.square", help: "Duplicate the Stage", size: 22, iconSize: 11, isDisabled: model.selectedStage == nil) {
                    model.duplicateSelectedStage()
                }
                IconButton(symbol: "arrow.up", help: "Move the Stage Up", size: 22, iconSize: 11, isDisabled: (model.selectedIndex ?? 0) == 0) {
                    model.moveSelectedStage(by: -1)
                }
                IconButton(symbol: "arrow.down", help: "Move the Stage Down", size: 22, iconSize: 11,
                           isDisabled: model.selectedIndex.map { $0 >= model.query.stages.count - 1 } ?? true) {
                    model.moveSelectedStage(by: 1)
                }
                IconButton(symbol: "trash", help: "Delete the Stage", size: 22, iconSize: 11, isDisabled: model.selectedStage == nil) {
                    model.deleteSelectedStage()
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            Divider()
            List(selection: Binding(get: { model.selectedStageID }, set: { model.selectedStageID = $0 })) {
                ForEach(Array(model.query.stages.enumerated()), id: \.element.id) { index, stage in
                    StageRow(model: model, stage: stage, number: index + 1, problem: model.problems[stage.id]?.message)
                        .tag(stage.id)
                        .contextMenu {
                            Button("Add Stage Before This Stage") { model.selectedStageID = stage.id; model.addStage(before: true) }
                            Button("Add Stage After This Stage") { model.selectedStageID = stage.id; model.addStage() }
                            Button("Duplicate This Stage") { model.selectedStageID = stage.id; model.duplicateSelectedStage() }
                            Button(stage.isEnabled ? "Exclude This Stage from the Pipeline" : "Include This Stage in the Pipeline") {
                                model.updateStage(stage.id) { $0.isEnabled.toggle() }
                            }
                            Divider()
                            Button("Show This Stage’s Input and Output") { model.selectedStageID = stage.id; model.runSelectedStage() }
                            Divider()
                            Button("Delete This Stage") { model.selectedStageID = stage.id; model.deleteSelectedStage() }
                        }
                }
                .onMove { source, destination in model.moveStages(from: source, to: destination) }
            }
            .listStyle(.sidebar)
            .overlay {
                if model.query.stages.isEmpty {
                    EmptyStateView(symbol: "line.3.horizontal.decrease", title: "No Stages",
                                   message: "An empty pipeline returns the collection’s documents.", buttonTitle: "Add Stage") { model.addStage() }
                }
            }
        }
        .background(Theme.surface)
    }
}

private struct StageRow: View {
    let model: AggregationTabModel
    let stage: PipelineStage
    let number: Int
    let problem: String?

    var body: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: Binding(get: { stage.isEnabled }, set: { on in model.updateStage(stage.id) { $0.isEnabled = on } }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help(stage.isEnabled ? "Leave this stage out of the pipeline" : "Put this stage back in the pipeline")
            Text("\(number)")
                .font(.db(11, .semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.textTertiary)
                .frame(minWidth: 16, alignment: .trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(stage.operatorName.isEmpty ? "(no operator)" : stage.operatorName)
                    .font(.code(12.5, .semibold))
                    .foregroundStyle(stage.isEnabled ? Theme.textPrimary : Theme.textTertiary)
                    .italic(!stage.isEnabled)
                if !stage.name.isEmpty {
                    Text(stage.name).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if problem != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.warning)
                    .help(problem ?? "")
            }
        }
        .opacity(stage.isEnabled ? 1 : 0.7)
        .accessibilityElement(children: .combine)
    }
}

/// The selected stage: its operator (with the operator's templates), its name, and its body.
private struct StageEditor: View {
    let model: AggregationTabModel

    var body: some View {
        if let stage = model.selectedStage, let index = model.selectedIndex {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Stage \(index + 1)").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    OperatorMenu(model: model, stage: stage)
                    TextField("Name (optional)", text: Binding(get: { stage.name }, set: { name in model.updateStage(stage.id) { $0.name = name } }))
                        .textFieldStyle(.roundedBorder)
                        .font(.db(12))
                        .frame(maxWidth: 220)
                    Spacer()
                    BarButton(title: "Input / Output", symbol: "rectangle.split.2x1", help: "Show the documents going into this stage and coming out of it") {
                        model.runSelectedStage()
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                if let summary = StageOperators.named(stage.operatorName)?.summary {
                    HStack {
                        Text(summary).font(.db(11)).foregroundStyle(Theme.textTertiary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
                }
                Divider()
                CodeEditor(text: Binding(get: { stage.body }, set: { body in model.updateStage(stage.id) { $0.body = body } }))
                    .id(stage.id)
                if let problem = model.problems[stage.id] {
                    Divider()
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                        Text(problem.message).font(.db(11.5)).foregroundStyle(Theme.textPrimary).lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.warning.opacity(0.08))
                }
            }
        } else {
            EmptyStateView(symbol: "square.stack.3d.up", title: "No Stage Selected", message: "Select a stage to edit it, or add one.",
                           buttonTitle: "Add Stage") { model.addStage() }
        }
    }
}

/// The operator of a stage: every listed stage (with its templates), or one typed by hand.
private struct OperatorMenu: View {
    let model: AggregationTabModel
    let stage: PipelineStage
    @State private var typing = false
    @State private var typed = ""

    var body: some View {
        Menu {
            ForEach(StageOperators.all) { stageOperator in
                if stageOperator.templates.count > 1 {
                    Menu(stageOperator.name) {
                        ForEach(stageOperator.templates, id: \.title) { template in
                            Button(template.title) { model.changeOperator(of: stage.id, to: stageOperator.name, template: template) }
                        }
                    }
                } else {
                    Button(stageOperator.name) { model.changeOperator(of: stage.id, to: stageOperator.name) }
                }
            }
            Divider()
            Button("Other…") {
                typed = stage.operatorName
                typing = true
            }
        } label: {
            Text(stage.operatorName.isEmpty ? "Operator" : stage.operatorName).font(.code(12.5, .semibold))
        }
        .fixedSize()
        .help("The stage’s operator; choosing another starts its body from that operator’s template")
        .popover(isPresented: $typing) {
            HStack {
                TextField("$operator", text: $typed).font(.code(12)).frame(width: 180)
                    .onSubmit { commit() }
                Button("Set") { commit() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
    }

    private func commit() {
        let name = typed.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { model.changeOperator(of: stage.id, to: name) }
        typing = false
    }
}

// MARK: - Below the stages

/// Pipeline Output, Stage Input / Output, Query Code and Explain.
private struct AggregationLowerPane: View {
    let model: AggregationTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                SegmentedPicker("Show", selection: Binding(get: { model.lowerPane }, set: { pane in
                    model.lowerPane = pane
                    if pane == .explain, model.output.explanation == nil, !model.output.isExplaining { model.explain() }
                }), options: [
                    (value: AggregationTabModel.LowerPane.output, label: "Pipeline Output"),
                    (value: AggregationTabModel.LowerPane.stage, label: "Stage Input / Output"),
                    (value: AggregationTabModel.LowerPane.queryCode, label: "Query Code"),
                    (value: AggregationTabModel.LowerPane.explain, label: "Explain"),
                ])
                .labelsHidden()
                .fixedSize()
                .padding(.leading, 10)
                Spacer()
            }
            .frame(height: 34)
            .background(Theme.bar)
            Divider()
            switch model.lowerPane {
            case .output:
                if model.output.spec == nil {
                    EmptyStateView(symbol: "play.circle", title: "Run the Pipeline", message: "Its results show here.", buttonTitle: "Run") { model.run() }
                } else {
                    ResultsArea(model: model.output, app: app, showsLowerTabs: false)
                }
            case .stage:
                HSplitView {
                    StagePanel(title: "Input", model: model.stageInput, parent: model, app: app)
                    StagePanel(title: "Output", model: model.stageOutput, parent: model, app: app)
                }
            case .queryCode:
                QueryCodeView(input: model.queryCodeInput, connection: model.connection, settings: app.settings) { code in
                    model.connection.workspace?.openShell(in: model.connection, database: model.namespace.database, script: code)
                }
            case .explain:
                ExplainView(model: model.output)
            }
        }
    }
}

/// The documents going into the selected stage, or coming out of it.
private struct StagePanel: View {
    let title: String
    let model: CollectionTabModel
    let parent: AggregationTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(parent.selectedIndex.map { "Stage \($0 + 1) \(title)" } ?? title).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                if title == "Output", parent.selectedStage?.writes == true {
                    Text("(what it writes)").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                IconButton(symbol: "play.fill", help: "Show the selected stage’s input and output", size: 22, iconSize: 10) { parent.runSelectedStage() }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(Theme.bar)
            Divider()
            if model.spec == nil {
                EmptyStateView(symbol: "rectangle.split.2x1", title: "Stage \(title)", message: "Select a stage and click ▶ to see its documents.")
            } else {
                ResultsArea(model: model, app: app, showsLowerTabs: false)
            }
        }
        .frame(minWidth: 300)
    }
}
