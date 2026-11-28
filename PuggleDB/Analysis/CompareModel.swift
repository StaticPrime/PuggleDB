import AppKit
import Observation
import PuggleDBKit

/// The Compare tab: two collections (on the same connection or two) compared document by document, with what differs
/// side by side, and buttons that copy documents or fields across, or delete them, to bring the two in line.
@Observable
final class CompareModel {
    /// One side: a connection and a collection on it.
    struct Side: Equatable {
        var connectionID: ConnectionProfile.ID
        var namespace: CollectionNamespace
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All Differences"
        case different = "Different"
        case onlyInSource = "Only in Source"
        case onlyInTarget = "Only in Target"
        var id: Self { self }
    }

    @ObservationIgnored let app: AppModel
    var source: Side?
    var target: Side?
    var matchFieldsText = "_id"
    var ignoredFieldsText = ""
    var filterText = ""
    var numbersAsEqual = false
    private(set) var result: CompareResult?
    private(set) var isRunning = false
    private(set) var progress = TransferProgress()
    var problem: String?
    var shown: Filter = .all
    var selection: BSONDocument?
    private(set) var isSyncing = false
    @ObservationIgnored private var stopSignal = TransferStopSignal()
    @ObservationIgnored weak var hostWindow: NSWindow?

    init(app: AppModel, source: Side? = nil, target: Side? = nil) {
        self.app = app
        self.source = source
        self.target = target
    }

    func connection(_ side: Side?) -> OpenConnection? {
        side.flatMap { app.workspace.connection($0.connectionID) }
    }

    /// "shop.orders on Local".
    func describe(_ side: Side?) -> String {
        guard let side else { return "Choose a collection" }
        return "\(side.namespace.description) · \(connection(side)?.name ?? "not connected")"
    }

    var options: CompareOptions? {
        let filter: BSONDocument
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { filter = [:] } else if let parsed = try? ShellSyntax.parseDocument(trimmed) { filter = parsed } else { return nil }
        let fields = Self.list(matchFieldsText)
        var ignored = Self.list(ignoredFieldsText)
        // Matched on other fields, the two sides' `_id`s differ by nature: they don't count as a difference.
        if !fields.isEmpty, fields != ["_id"], !ignored.contains("_id") { ignored.append("_id") }
        return CompareOptions(matchFields: fields.isEmpty ? ["_id"] : fields, numbersAsEqual: numbersAsEqual, ignoredFields: ignored, filter: filter)
    }

    static func list(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    var differences: [DocumentDifference] {
        guard let result else { return [] }
        return result.differences.filter { difference in
            switch shown {
            case .all: true
            case .different: difference.kind == .different
            case .onlyInSource: difference.kind == .onlyInSource
            case .onlyInTarget: difference.kind == .onlyInTarget
            }
        }
    }

    var selected: DocumentDifference? {
        result?.differences.first { $0.key == selection }
    }

    var canRun: Bool {
        source != nil && target != nil && connection(source)?.session != nil && connection(target)?.session != nil && !isRunning
    }

    // MARK: Running

    func run() {
        guard let source, let target, let sourceSession = connection(source)?.session, let targetSession = connection(target)?.session else {
            problem = "Choose two collections on connected servers."
            return
        }
        guard let options else {
            problem = "The query isn’t a document in shell syntax."
            return
        }
        problem = nil
        isRunning = true
        result = nil
        selection = nil
        stopSignal = TransferStopSignal()
        let signal = stopSignal
        Task {
            defer { isRunning = false }
            do {
                result = try await DataCompare.run(source: source.namespace, in: sourceSession, target: target.namespace, in: targetSession,
                                                   options: options, stop: signal) { progress in
                    Task { @MainActor in self.progress = progress }
                }
                selection = result?.differences.first?.key
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    func stop() {
        stopSignal.stop()
    }

    func swapSides() {
        swap(&source, &target)
        result = nil
    }

    // MARK: Syncing

    func copy(_ difference: DocumentDifference, _ direction: DataCompare.Direction) {
        sync(difference) { result, source, target in
            try await DataCompare.copyDocument(difference, direction, result: result, sourceSession: source, targetSession: target)
        }
    }

    func delete(_ difference: DocumentDifference, from side: DataCompare.Direction) {
        let name = side == .toTarget ? "the target" : "the source"
        Task {
            guard await ask("Delete the document from \(name)?", "This can’t be undone.", action: "Delete", destructive: true, over: hostWindow) else { return }
            sync(difference) { result, source, target in
                try await DataCompare.deleteDocument(difference, from: side, result: result, sourceSession: source, targetSession: target)
            }
        }
    }

    func copy(_ field: FieldDifference, of difference: DocumentDifference, _ direction: DataCompare.Direction) {
        sync(difference) { result, source, target in
            try await DataCompare.copyField(field, of: difference, direction, result: result, sourceSession: source, targetSession: target)
        }
    }

    /// Runs one sync step and puts what it left in the results (removing the difference once there's none).
    private func sync(_ difference: DocumentDifference,
                      _ step: @escaping (CompareResult, any MongoSession, any MongoSession) async throws -> DocumentDifference?) {
        guard let result, let sourceSession = connection(source)?.session, let targetSession = connection(target)?.session else { return }
        isSyncing = true
        Task {
            defer { isSyncing = false }
            do {
                let updated = try await step(result, sourceSession, targetSession)
                guard var current = self.result, let index = current.differences.firstIndex(where: { $0.key == difference.key }) else { return }
                if let updated {
                    current.differences[index] = updated
                } else {
                    current.differences.remove(at: index)
                    current.identical += 1
                    switch difference.kind {
                    case .different: current.different -= 1
                    case .onlyInSource: current.onlyInSource -= 1
                    case .onlyInTarget: current.onlyInTarget -= 1
                    }
                    selection = current.differences.indices.contains(index) ? current.differences[index].key : current.differences.last?.key
                }
                self.result = current
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    // MARK: Saving as a task

    func saveAsTask() {
        guard let source, let target else { return }
        let fields = Self.list(matchFieldsText)
        let task = CompareTask(sourceConnectionID: source.connectionID, source: source.namespace, targetConnectionID: target.connectionID,
                               target: target.namespace, matchFields: fields.isEmpty ? ["_id"] : fields, numbersAsEqual: numbersAsEqual,
                               ignoredFields: Self.list(ignoredFieldsText))
        app.tasks.saveNew(.compare(task), suggestedName: "Compare \(source.namespace.collection)", over: hostWindow)
    }

    // MARK: Exporting

    func exportCSV() {
        guard let result else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(result.source.collection) differences.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        let text = result.csv()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do { try Data(text.utf8).write(to: url, options: .atomic) } catch { self?.problem = OpenConnection.message(error) }
        }
        if let hostWindow { panel.beginSheetModal(for: hostWindow, completionHandler: finish) } else { finish(panel.runModal()) }
    }
}
