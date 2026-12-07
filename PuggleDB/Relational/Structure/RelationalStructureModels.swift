import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table’s or a view’s structure: its columns, keys, indexes, constraints, triggers, storage and options, read from
/// the catalog. The window opens it (`RelationalWorkspaceModel.openStructure`).
///
/// Changes to a table’s columns, keys, constraints and indexes are made in sheets and kept as edits until they’re
/// applied together (`edits`): the tab shows the table as they leave it, and Review Changes… shows the plan the kind
/// makes of them (ALTER first) in the review sheet before anything runs. When the edits can’t be made in place the
/// review is a rebuild, with the whole script and what it makes again or loses; reordering columns is Rebuild Table…
/// of its own. Settings (Storage, Options), triggers and statistics change at once, each through the review sheet.
/// After a change the tab reads the table again.
@Observable
final class RelationalStructureModel: RelationalDatabaseTabModel {
    /// The tab’s sections; which ones show depends on the object (`sections`).
    enum Section: String, CaseIterable, Identifiable, Hashable {
        case columns = "Columns"
        case keys = "Keys"
        case indexes = "Indexes"
        case constraints = "Constraints"
        case triggers = "Triggers"
        case storage = "Storage"
        case options = "Options"
        case definition = "Definition"

        var id: Self { self }
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The table or view.
    let object: RelationalObjectRef

    /// The object as last read; nil until it’s read.
    private(set) var details: RelationalTableDetails?
    /// Why it couldn’t be read.
    private(set) var loadError: String?
    private(set) var isLoading = false
    /// The Storage and Options sections’ facts and settings, as last read.
    private(set) var settings: RelationalStructureSettings?
    private(set) var settingsError: String?
    /// Its statistics, when the kind keeps them; nil until they’re read.
    private(set) var statistics: [RelationalStatisticInfo]?
    private(set) var statisticsError: String?
    /// What was done, or what went wrong, under the header.
    var notice: (text: String, isError: Bool)?
    var section: Section = .columns
    /// The Indexes section shows the statistics instead of the indexes.
    var showsStatistics = false
    var selectedColumn: String?
    var selectedKey: String?
    /// A foreign key in another table that points here (`RelationalStructureModel.referenceID`).
    var selectedReference: String?
    var selectedIndex: String?
    var selectedStatistic: String?
    var selectedConstraint: String?
    var selectedTrigger: String?
    /// The edits not applied yet, in the order they were made.
    var edits: [RelationalTableEdit] = []
    /// Review Changes… is reading what the plan needs.
    var isPlanning = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var extrasTask: Task<Void, Never>?
    @ObservationIgnored var planTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, object: RelationalObjectRef) {
        self.connection = connection
        self.object = object
    }

    /// What a structure tab shows, so opening the same object's structure again brings it forward.
    static func identity(for object: RelationalObjectRef) -> String {
        RelationalTabIdentity.make("structure", object.database, object.schema, object.name)
    }

    var database: String { object.database }

    var tabArea: RelationalTabArea { .structure }

    var tabTitle: String { object.name }

    var tabSymbol: String { "list.bullet.rectangle" }

    var tabIdentity: String? { Self.identity(for: object) }

    func refresh() { load() }

    /// Unapplied edits are asked about before the tab closes.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard !edits.isEmpty else {
            close()
            return
        }
        let count = edits.count
        Task {
            let closes = await ask("Close “\(object.name)” without applying its changes?",
                                   "\(count == 1 ? "A change" : "\(count) changes") to its structure \(count == 1 ? "hasn’t" : "haven’t") been applied. "
                                       + "Closing the tab forgets \(count == 1 ? "it" : "them").",
                                   action: "Close Tab", destructive: true, over: window)
            if closes { close() }
        }
    }

    func close() {
        task?.cancel()
        extrasTask?.cancel()
        planTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalStructureView(model: self))
    }

    // MARK: What it is

    /// The kind of object, as last read (a table until then).
    var kind: RelationalObjectKind { details?.object.kind ?? .table }

    var isView: Bool { kind == .view || kind == .materializedView }

    /// Whether ALTER TABLE changes it: a table that the server doesn’t write itself (not a history table) and that holds
    /// its own rows.
    var isTable: Bool {
        guard kind == .table || kind == .partitionedTable else { return false }
        let traits = details?.object.traits ?? []
        // SQLite's virtual tables keep their rows in their module, and their shadow tables change only through them.
        return traits.isDisjoint(with: [.historyTable, .external, .system, .virtual, .shadow])
    }

    /// Whether changes can be made: connected, not read-only, and a table.
    var canChange: Bool { connection.session != nil && !connection.isReadOnly && isTable }

    /// Whether anything can be changed through the review sheet: connected and not read-only.
    var canRunChanges: Bool { connection.session != nil && !connection.isReadOnly }

    /// The sections its kind has (MySQL's views have no indexes or triggers; SQLite's views no indexes or options, and its
    /// tables no options).
    var sections: [Section] {
        let isSQLite = connection.kind.windowKind == .sqlite
        if isView, isSQLite { return [.columns, .triggers, .definition] }
        if isView { return connection.kind.windowKind == .mySQL ? [.columns, .options, .definition] : [.columns, .indexes, .triggers, .options, .definition] }
        if isSQLite, kind == .table { return [.columns, .keys, .indexes, .constraints, .triggers, .storage] }
        // Snowflake's tables have no triggers, and indexes only when they're hybrid; their facts are SHOW TABLES'.
        if connection.kind.windowKind == .snowflake { return isView ? [.columns, .definition] : [.columns, .keys, .constraints, .storage] }
        if connection.kind.windowKind == .redshift { return redshiftSections }
        switch kind {
        case .table, .partitionedTable: return [.columns, .keys, .indexes, .constraints, .triggers, .storage, .options]
        default: return [.columns, .storage, .options]
        }
    }

    var symbol: String {
        switch kind {
        case .view, .materializedView: "eye"
        case .externalTable, .foreignTable: "externaldrive.connected.to.line.below"
        default: "tablecells"
        }
    }

    /// The kind’s structure support, while connected.
    var structureKind: RelationalStructureKind? { RelationalStructureKind(connection) }

    // MARK: Reading

    /// Reads the object (again), then its Storage and Options facts and its statistics.
    func load() {
        task?.cancel()
        guard let session = connection.session, let kind = structureKind else {
            loadError = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        let object = object
        task = Task { [weak self] in
            do {
                let details = try await kind.dialect.catalog.details(of: object, session: session)
                guard let self, !Task.isCancelled else { return }
                self.details = details
                loadError = nil
                isLoading = false
                if !sections.contains(section) { section = .columns }
                loadExtras(details, kind: kind, session: session)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isLoading = false
                if connection.noteFailure(error) { return }
                loadError = OpenConnection.message(error)
            }
        }
    }

    /// Reads what the Storage and Options sections and the statistics show, after the details.
    private func loadExtras(_ details: RelationalTableDetails, kind: RelationalStructureKind, session: any RelationalSession) {
        extrasTask?.cancel()
        let object = object
        // A view has statistics only when it’s indexed.
        let readsStatistics = kind.hasStatistics && (!isView || details.indexes.contains { $0.isClustered })
        extrasTask = Task { [weak self] in
            do {
                let settings = try await kind.settings(of: details, session: session)
                guard let self, !Task.isCancelled else { return }
                self.settings = settings
                settingsError = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                settingsError = OpenConnection.message(error)
            }
            guard readsStatistics else { return }
            do {
                let statistics = try await kind.statistics(of: object, session: session)
                guard let self, !Task.isCancelled else { return }
                self.statistics = statistics
                statisticsError = nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                statisticsError = OpenConnection.message(error)
            }
        }
    }

    /// Shows a section with one of its rows selected (the explorer’s Show in Structure opens it this way).
    func select(_ section: Section, _ name: String) {
        self.section = section
        switch section {
        case .columns: selectedColumn = name
        case .keys: selectedKey = name
        case .indexes:
            showsStatistics = false
            selectedIndex = name
        case .constraints: selectedConstraint = name
        case .triggers: selectedTrigger = name
        case .storage, .options, .definition: break
        }
    }

    /// The key a foreign key pointing here is selected by.
    static func referenceID(_ reference: RelationalConstraintReference) -> String {
        reference.table.displayName + "/" + reference.constraint
    }
}

/// An object’s SQL, read-only, as Show DDL and Script As ▸ write it (`RelationalScriptKind`), with Open in Console, Copy
/// and Save As… The window opens it (`RelationalWorkspaceModel.openDDL`). The script options (USE, existence checks,
/// permissions, the server it’s written for…) are kept for the connection while it’s open.
@Observable
final class RelationalDDLModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// What the script is of.
    let target: RelationalDefinitionTarget
    /// The kind of script: CREATE for Show DDL.
    let kind: RelationalScriptKind
    /// The script as last read; nil until it’s read.
    private(set) var text: String?
    private(set) var error: String?
    private(set) var isLoading = false
    /// What the script holds besides the definition.
    var options: RelationalScriptOptions {
        didSet {
            guard options != oldValue else { return }
            connection.areaState("structure.scriptOptions") { RelationalScriptOptionsBox() }.options = options
            load()
        }
    }
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: RelationalOpenConnection, target: RelationalDefinitionTarget, kind: RelationalScriptKind) {
        self.connection = connection
        self.target = target
        self.kind = kind
        options = connection.areaState("structure.scriptOptions") { RelationalScriptOptionsBox() }.options
    }

    /// What a definition tab shows, so asking for the same script of the same object again brings it forward.
    static func identity(for target: RelationalDefinitionTarget, kind: RelationalScriptKind) -> String {
        "ddl:\(kind.rawValue):\(String(reflecting: target))"
    }

    var tabArea: RelationalTabArea { .structure }

    /// The object’s name (with the kind of script, unless it’s CREATE).
    var tabTitle: String { kind == .create ? target.name : "\(target.name) (\(kindTitle))" }

    /// The kind of script in the connection’s words, as Script As ▸ names it (CALL for MySQL’s EXECUTE).
    var kindTitle: String { MenuBuilder.title(kind.displayName, in: connection.kind) }

    var tabSymbol: String { "doc.plaintext" }

    var tabIdentity: String? { Self.identity(for: target, kind: kind) }

    func refresh() { load() }

    func close() {
        task?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalDDLView(model: self))
    }

    /// The database the script is read in.
    var database: String { target.database ?? connection.initialDatabase }

    /// The object’s name as the header shows it.
    var displayName: String {
        switch target {
        case .object(let ref, _): ref.displayName
        case .routine(let routine): routine.schema.isEmpty ? routine.name : routine.schema + "." + routine.name
        case .schema(_, let name): name
        case .index(let ref, let name), .trigger(let ref, let name): ref.displayName + " · " + name
        case .other(_, _, let schema, let name, let parent):
            parent.map { $0.displayName + " · " + name } ?? (schema.map { $0.isEmpty ? name : $0 + "." + name } ?? name)
        }
    }

    /// What kind of object it is, in words: “Table”, “Index”, “Stored Procedure”.
    var kindName: String { RelationalStructureWords.kindName(of: target) }

    var symbol: String { RelationalStructureWords.symbol(of: target) }

    var lineCount: Int { text.map { $0.reduce(into: 0) { count, character in if character == "\n" { count += 1 } } } ?? 0 }

    /// Reads the script (again).
    func load() {
        task?.cancel()
        guard let session = connection.session, let dialect = connection.dialect else {
            error = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        let (target, kind, options) = (target, kind, options)
        task = Task { [weak self] in
            do {
                let text: String
                if let scripting = dialect as? any RelationalScripting {
                    text = try await scripting.script(kind, for: target, options: options, session: session)
                } else if kind == .create {
                    text = try await dialect.catalog.definition(of: target, session: session)
                } else {
                    throw RelationalStructureError("This kind of database writes only the SQL that creates an object.")
                }
                guard let self, !Task.isCancelled else { return }
                self.text = text
                error = nil
                isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isLoading = false
                if connection.noteFailure(error) { return }
                self.error = OpenConnection.message(error)
            }
        }
    }

    /// Copies the script (to `pasteboard`, the general one unless given).
    func copy(to pasteboard: NSPasteboard = .general) {
        guard let text else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Opens the script in a new console on the object’s database, to change and run (a database’s own script in the
    /// connection’s, since it can’t run inside the database it makes).
    @discardableResult
    func openInConsole() -> RelationalConsoleModel? {
        guard let text, let workspace = connection.workspace else { return nil }
        let place: String = if case .other(let kind, _, _, _, _) = target, kind == "database" { connection.initialDatabase } else { database }
        return workspace.openConsole(in: connection, database: place, script: text)
    }

    /// Asks where to save the script, and saves it there as UTF-8.
    func saveAs() {
        guard let text else { return }
        let panel = NSSavePanel()
        panel.title = "Save Script"
        panel.nameFieldStringValue = RelationalStructureWords.fileName(for: target, kind: kind)
        panel.allowedContentTypes = [.init(filenameExtension: "sql") ?? .plainText]
        panel.canCreateDirectories = true
        let save = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                self?.error = "The script couldn’t be saved: \(error.localizedDescription)"
            }
        }
        if let window = hostWindow { panel.beginSheetModal(for: window, completionHandler: save) } else { save(panel.runModal()) }
    }
}

/// The script options a connection’s definition tabs share while it’s open (`RelationalOpenConnection.areaState`).
final class RelationalScriptOptionsBox {
    var options = RelationalScriptOptions()
}

/// A database's diagram (or one schema's): its tables and the foreign keys between them, generated from the catalog
/// and laid out automatically, which tables can be moved around, zoomed and copied as an image. The window opens it
/// (`RelationalWorkspaceModel.openDiagram`).
@Observable
final class RelationalDiagramModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let database: String
    /// The schema it shows; nil for every schema.
    let schema: String?
    /// The diagram as last read; nil until it’s read.
    private(set) var data: RelationalDiagramData?
    /// Where each table is drawn.
    private(set) var layout: RelationalDiagramLayout?
    private(set) var error: String?
    private(set) var isLoading = false
    /// The table picked in the diagram.
    var selectedTable: RelationalObjectRef?
    /// How big the diagram is drawn: 1 for its actual size.
    var zoom: CGFloat = 1
    /// The view drawing it, for zooming to fit and copying it as an image.
    @ObservationIgnored weak var canvas: RelationalDiagramCanvasView?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: RelationalOpenConnection, database: String, schema: String?) {
        self.connection = connection
        self.database = database
        self.schema = schema
    }

    /// What a diagram tab shows, so asking for the same diagram again brings it forward.
    static func identity(database: String, schema: String?) -> String {
        RelationalTabIdentity.make("diagram", database, schema)
    }

    var tabArea: RelationalTabArea { .structure }

    var tabTitle: String { schema.map { "\($0) Diagram" } ?? "Diagram" }

    var tabSymbol: String { "point.3.connected.trianglepath.dotted" }

    var tabIdentity: String? { Self.identity(database: database, schema: schema) }

    func refresh() { load() }

    func close() {
        task?.cancel()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalDiagramView(model: self))
    }

    /// The zoom range: a fifth of the actual size to three times it.
    static let zoomRange: ClosedRange<CGFloat> = 0.2...3

    /// Reads the diagram (again), and lays it out off the main thread.
    func load() {
        task?.cancel()
        guard let session = connection.session, let kind = RelationalStructureKind(connection) else {
            error = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        let (database, schema) = (database, schema)
        let metrics = RelationalDiagramLayout.Metrics.standard
        task = Task { [weak self] in
            do {
                let data = try await kind.diagram(database: database, schema: schema, session: session)
                let layout = await RelationalDiagramLayout.make(data, metrics: metrics)
                guard let self, !Task.isCancelled else { return }
                self.data = data
                self.layout = layout
                error = nil
                isLoading = false
                if let selected = selectedTable, layout.frames[selected] == nil { selectedTable = nil }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isLoading = false
                if connection.noteFailure(error) { return }
                self.error = OpenConnection.message(error)
            }
        }
    }

    /// Lays the tables out again, as when the diagram was first read.
    func arrangeAgain() {
        guard let data else { return }
        let metrics = RelationalDiagramLayout.Metrics.standard
        Task { [weak self] in
            let layout = await RelationalDiagramLayout.make(data, metrics: metrics)
            self?.layout = layout
        }
    }

    /// Moves a table to a new place (dragged, or moved with the keyboard).
    func move(_ table: RelationalObjectRef, to origin: CGPoint) {
        layout?.move(table, to: origin)
    }

    func zoomIn() { zoom = min(Self.zoomRange.upperBound, (zoom * 1.25 * 100).rounded() / 100) }

    func zoomOut() { zoom = max(Self.zoomRange.lowerBound, (zoom / 1.25 * 100).rounded() / 100) }

    func zoomToActualSize() { zoom = 1 }

    /// Zooms so the whole diagram fits the tab.
    func zoomToFit() {
        guard let layout, let canvas else { return }
        let visible = canvas.visibleSize
        guard layout.size.width > 0, layout.size.height > 0, visible.width > 0, visible.height > 0 else { return }
        let fit = min(visible.width / layout.size.width, visible.height / layout.size.height)
        zoom = min(max(fit, Self.zoomRange.lowerBound), 1)
    }

    /// Copies the diagram as an image (PDF and PNG) to `pasteboard` (the general one unless given); false when there’s
    /// nothing to copy yet.
    @discardableResult
    func copyImage(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let layout, let data else { return false }
        let image = RelationalDiagramImage(data: data, layout: layout, selected: nil)
        guard let pdf = image.pdfData(), let png = image.pngData() else { return false }
        pasteboard.clearContents()
        pasteboard.declareTypes([.pdf, .png], owner: nil)
        pasteboard.setData(pdf, forType: .pdf)
        pasteboard.setData(png, forType: .png)
        return true
    }

    /// Opens a table’s structure.
    func openStructure(_ table: RelationalObjectRef) {
        connection.workspace?.openStructure(table, in: connection)
    }

    /// Opens a table’s rows.
    func openRows(_ table: RelationalObjectRef) {
        connection.workspace?.openTable(table, in: connection)
    }

    /// Opens a table’s CREATE script.
    func showDDL(_ table: RelationalObjectRef) {
        connection.workspace?.openDDL(.object(table, .table), in: connection)
    }
}
