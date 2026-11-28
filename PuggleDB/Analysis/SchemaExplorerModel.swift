import AppKit
import Observation
import PuggleDBKit

/// The Schema Explorer tab: a sample of a collection's documents described field by field, with how often each field
/// is there, its types, and its values' statistics, and a way to find the documents behind each.
@Observable
final class SchemaExplorerModel {
    enum SampleKind: String, CaseIterable, Identifiable {
        case random = "Random"
        case first = "First"
        case last = "Last"
        case all = "All"
        var id: Self { self }
    }

    let namespace: CollectionNamespace
    let connection: OpenConnection
    let session: any MongoSession
    @ObservationIgnored private let app: AppModel
    var sampleKind: SampleKind = .random
    var sampleSize = 1000
    var filterText = ""
    var omitsArrayElements = true
    private(set) var analysis: SchemaAnalysis?
    private(set) var isRunning = false
    private(set) var progress = TransferProgress()
    var problem: String?
    var selectedPath: String?
    var selectedType: BSONType?
    @ObservationIgnored private var stopSignal = TransferStopSignal()
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(namespace: CollectionNamespace, connection: OpenConnection, session: any MongoSession, app: AppModel) {
        self.namespace = namespace
        self.connection = connection
        self.session = session
        self.app = app
    }

    var options: SchemaAnalysisOptions? {
        let filter: BSONDocument
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            filter = [:]
        } else if let parsed = try? ShellSyntax.parseDocument(trimmed) {
            filter = parsed
        } else {
            return nil
        }
        let size = max(sampleSize, 1)
        let sample: SchemaAnalysisOptions.Sample = switch sampleKind {
        case .random: .random(size)
        case .first: .first(size)
        case .last: .last(size)
        case .all: .all
        }
        return SchemaAnalysisOptions(sample: sample, filter: filter, omitsArrayElements: omitsArrayElements)
    }

    var selectedField: FieldSummary? {
        analysis?.allFields.first { $0.path == selectedPath }
    }

    var selectedTypeSummary: TypeSummary? {
        guard let field = selectedField else { return nil }
        return field.types.first { $0.type == selectedType } ?? field.types.first
    }

    // MARK: Running

    func run() {
        guard let options else {
            problem = "The query isn’t a document in shell syntax."
            return
        }
        problem = nil
        isRunning = true
        progress = TransferProgress()
        stopSignal = TransferStopSignal()
        let signal = stopSignal
        let session = session
        let namespace = namespace
        Task {
            defer { isRunning = false }
            do {
                let result = try await SchemaAnalysis.run(namespace, options: options, session: session, stop: signal) { progress in
                    Task { @MainActor in self.progress = progress }
                }
                analysis = result
                if selectedField == nil { selectedPath = result.fields.first?.path }
                selectedType = selectedField?.types.first?.type
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    func stop() {
        stopSignal.stop()
    }

    // MARK: The documents behind a field

    /// Opens the documents that have (or don't have) the field, or have it with the type, in a collection tab: all of
    /// the collection's, not just the sample's.
    func showDocuments(of field: FieldSummary, present: Bool = true, type: BSONType? = nil) {
        var filter = type.map { field.filter(type: $0) } ?? field.filter(present: present)
        if let base = try? ShellSyntax.parseDocument(filterText), !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filter = ["$and": .array([.document(base), .document(filter)])]
        }
        let model = connection.workspace?.openCollection(namespace, in: connection)
        model?.query = QueryText(filter: ShellSyntax.format(.document(filter)))
        model?.run()
    }

    // MARK: Exporting

    func exportCSV() {
        guard let analysis else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(namespace.collection) schema.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        let text = analysis.csv()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
            } catch {
                self?.problem = OpenConnection.message(error)
            }
        }
        if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Opens Validation Rules with a schema made from the analysis.
    func makeValidationRules() {
        guard let analysis else { return }
        ValidationRulesSheet.show(namespace, connection: connection, app: app, over: hostWindow, startingWith: analysis.jsonSchema())
    }
}
