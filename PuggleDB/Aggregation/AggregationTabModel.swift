import AppKit
import Observation
import PuggleDBKit

/// An aggregation editor tab: a pipeline of stages on one collection, edited a stage at a time, with the whole
/// pipeline's output, the selected stage's input and output, the pipeline as code, and its plan.
@Observable
final class AggregationTabModel {
    enum LowerPane: Hashable {
        case output, stage, queryCode, explain
    }

    let namespace: CollectionNamespace
    let connection: OpenConnection
    let session: any MongoSession
    private let settings: AppSettings
    @ObservationIgnored private let queries: QueryLibraryModel

    /// The stages and options being edited.
    var query: AggregationQuery {
        didSet { if query.stages.map(\.id) != oldValue.stages.map(\.id) || query.stages != oldValue.stages { hasChanges = true } }
    }
    var selectedStageID: UUID?
    var lowerPane: LowerPane = .output
    /// The saved query this aggregation was loaded from or saved as, so Save updates it.
    var savedQueryID: UUID?
    /// Changed since it was last saved (or opened).
    private(set) var hasChanges = false
    /// Why the pipeline couldn't run, when a stage doesn't read.
    private(set) var runProblem: String?

    /// The whole pipeline's results.
    let output: CollectionTabModel
    /// The documents going into the selected stage, and coming out of it.
    let stageInput: CollectionTabModel
    let stageOutput: CollectionTabModel

    @ObservationIgnored weak var hostWindow: NSWindow? {
        didSet {
            for model in [output, stageInput, stageOutput] { model.hostWindow = hostWindow }
        }
    }

    init(namespace: CollectionNamespace, connection: OpenConnection, session: any MongoSession, settings: AppSettings, queries: QueryLibraryModel,
         query: AggregationQuery? = nil) {
        self.namespace = namespace
        self.connection = connection
        self.session = session
        self.settings = settings
        self.queries = queries
        // A new aggregation starts with a $match, as most do.
        self.query = query ?? AggregationQuery(stages: [PipelineStage(operatorName: "$match", body: "{}")])
        output = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: settings)
        stageInput = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: settings)
        stageOutput = CollectionTabModel(namespace: namespace, connection: connection, session: session, settings: settings)
        selectedStageID = self.query.stages.first?.id
    }

    var problems: [UUID: PipelineStageError] { query.problems }

    var selectedIndex: Int? {
        query.stages.firstIndex { $0.id == selectedStageID }
    }

    var selectedStage: PipelineStage? {
        selectedIndex.map { query.stages[$0] }
    }

    var target: QueryTarget {
        QueryTarget(connectionID: connection.id, connectionName: connection.name, database: namespace.database, collection: namespace.collection)
    }

    /// The aggregation as Query Code writes it out: every stage switched on, whether or not it reads yet.
    var queryCodeInput: QueryCodeInput? {
        guard let pipeline = try? query.pipeline() else { return nil }
        return .aggregate(namespace, pipeline: pipeline, options: query.options)
    }

    // MARK: Stages

    /// Changes the stage with this ID.
    func updateStage(_ id: UUID, _ change: (inout PipelineStage) -> Void) {
        guard let index = query.stages.firstIndex(where: { $0.id == id }) else { return }
        change(&query.stages[index])
    }

    /// Adds a stage after the selected one (or at the end), or before it, and selects it.
    func addStage(_ stageOperator: StageOperator = StageOperators.all[0], before: Bool = false) {
        let stage = PipelineStage(operatorName: stageOperator.name, body: stageOperator.template)
        let index = selectedIndex.map { before ? $0 : $0 + 1 } ?? query.stages.count
        query.stages.insert(stage, at: min(index, query.stages.count))
        selectedStageID = stage.id
    }

    func duplicateSelectedStage() {
        guard let index = selectedIndex else { return }
        var copy = query.stages[index]
        copy.id = UUID()
        query.stages.insert(copy, at: index + 1)
        selectedStageID = copy.id
    }

    func deleteSelectedStage() {
        guard let index = selectedIndex else { return }
        query.stages.remove(at: index)
        selectedStageID = query.stages.indices.contains(index) ? query.stages[index].id : query.stages.last?.id
    }

    /// Moves the selected stage up (-1) or down (+1).
    func moveSelectedStage(by offset: Int) {
        guard let index = selectedIndex, query.stages.indices.contains(index + offset) else { return }
        query.stages.swapAt(index, index + offset)
    }

    /// Moves stages, as dragging them in the stage list does.
    func moveStages(from source: IndexSet, to destination: Int) {
        query.stages.move(fromOffsets: source, toOffset: destination)
    }

    /// Changes the selected stage's operator. Its body becomes the new operator's template unless it was changed from
    /// the old one's (so typed work is never thrown away).
    func changeOperator(of id: UUID, to name: String, template: StageOperator.Template? = nil) {
        updateStage(id) { stage in
            let old = StageOperators.named(stage.operatorName)
            let untouched = old?.templates.contains { $0.body == stage.body } ?? false
            let trimmed = stage.body.trimmingCharacters(in: .whitespacesAndNewlines)
            stage.operatorName = name.hasPrefix("$") ? name : "$" + name
            if let template {
                stage.body = template.body
            } else if untouched || trimmed.isEmpty || trimmed == "{}", let new = StageOperators.named(name) {
                stage.body = new.template
            }
        }
    }

    // MARK: Running

    /// Runs the whole pipeline and shows its output. A pipeline that writes ($out, $merge) asks first.
    func run() {
        runProblem = nil
        let pipeline: [BSONDocument]
        do {
            pipeline = try query.pipeline()
        } catch {
            runProblem = message(error)
            return
        }
        // The output shows the run, unless Query Code is open.
        if lowerPane != .queryCode { lowerPane = .output }
        queries.record(.aggregation(query), target: target)
        guard query.writes else { return output.run(pipeline: pipeline, options: query.options) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stage = query.stages.last(where: \.isEnabled)
            let alert = NSAlert()
            alert.messageText = "Run a pipeline that writes?"
            alert.informativeText = "Its last stage, \(stage?.operatorName ?? ""), writes the results to a collection, changing what's in it. This can’t be undone."
            alert.addButton(withTitle: "Run").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            guard await CollectionTabModel.confirm(alert, over: hostWindow) else { return }
            output.run(pipeline: pipeline, options: query.options)
        }
    }

    /// Shows the documents going into the selected stage and coming out of it. A stage that writes shows what it
    /// would write (its input), never running the write.
    func runSelectedStage() {
        runProblem = nil
        guard let index = selectedIndex else { return }
        lowerPane = .stage
        do {
            let input = try query.pipeline(through: index, including: false)
            stageInput.run(pipeline: input, options: query.options)
            if query.stages[index].writes || !query.stages[index].isEnabled {
                stageOutput.run(pipeline: input, options: query.options)
            } else {
                stageOutput.run(pipeline: try query.pipeline(through: index, including: true), options: query.options)
            }
        } catch {
            runProblem = message(error)
        }
    }

    /// Runs the pipeline and shows its plan (without its writing stage).
    func explain() {
        runProblem = nil
        do {
            var pipeline = try query.pipeline()
            if query.writes { pipeline.removeLast() }
            lowerPane = .explain
            output.run(pipeline: pipeline, options: query.options)
            output.explain()
        } catch {
            runProblem = message(error)
        }
    }

    func stop() {
        for model in [output, stageInput, stageOutput] { model.stop() }
    }

    private func message(_ error: any Error) -> String {
        guard let stageError = error as? PipelineStageError,
              let index = query.stages.firstIndex(where: { $0.id == stageError.stageID }) else { return error.localizedDescription }
        return "Stage \(index + 1) (\(query.stages[index].operatorName)): \(stageError.message)"
    }

    // MARK: Text

    /// The pipeline as a shell statement, for the clipboard.
    func copyPipeline() {
        do {
            let text = try query.shellStatement(collection: namespace.collection)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } catch {
            runProblem = message(error)
        }
    }

    /// Replaces the stages with a pipeline from the clipboard (`[ … ]` or a `….aggregate([ … ])` statement), asking
    /// first when there are stages to replace.
    func pastePipeline() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        do {
            let parsed = try AggregationQuery.parse(text)
            query = parsed.query
            selectedStageID = query.stages.first?.id
            runProblem = nil
        } catch {
            runProblem = error.localizedDescription
        }
    }

    /// Marks the aggregation saved (as `id`).
    func markSaved(as id: UUID) {
        savedQueryID = id
        hasChanges = false
    }

    // MARK: Views

    /// Makes a view on the collection from the pipeline (switched-on stages, none that write).
    func createView(named name: String) async -> String? {
        do {
            let pipeline = try query.pipeline()
            guard !query.writes else { return "A view’s pipeline can’t end with $out or $merge." }
            try await session.createCollection(CollectionNamespace(database: namespace.database, collection: name),
                                               options: ["viewOn": .string(namespace.collection), "pipeline": .array(pipeline.map(BSONValue.document))])
            await connection.database(namespace.database)?.loadCollections()
            connection.workspace?.treeChanged()
            return nil
        } catch {
            return error is PipelineStageError ? message(error) : OpenConnection.message(error)
        }
    }

    func close() {
        for model in [output, stageInput, stageOutput] { model.close() }
    }
}
