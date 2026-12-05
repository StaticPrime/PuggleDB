import AppKit
import Observation
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The SQL window's commands for query plans (Plans area): Include Actual Plan and Include Live Query Statistics (for
/// the console in front), Compare Plans…, Open Plan File… and Save Plan As…, Open Plan in New Tab, and how the plan in
/// front shows (diagram, tree or the server's text). Show Estimated Plan (⇧⌘E) and Show Actual Plan (⌥⇧⌘E) are shared
/// commands: with a console in front they go to the Console area, which asks the Plans area for the plan
/// (`RelationalWorkspaceModel.plans`, see `RelationalPlansArea`); with a plan tab in front they come here through
/// `performPlansCommand` and make the tab's plan again, estimated or actual.
///
/// Other areas open plans here: `openPlan(text:title:in:database:)` (a showplan from a result's cell),
/// `openStoredPlan(_:in:connection:)` and `compareStoredPlans(_:_:in:connection:)` (Query Store), and
/// `watchLivePlan(sessionID:database:title:in:)` (a session that's running, from Server Status).
extension RelationalWindowController {
    /// Whether a plans command can run now; nil for a command that isn't the area's. The shared commands are asked only
    /// while a plan tab is the selected tab.
    func canPerformPlansCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(explainQuery(_:)), #selector(explainAnalyze(_:)):
            return selectedPlanTab?.document.canMakeAgain ?? false
        case #selector(toggleActualPlan(_:)):
            return selectedConsole.map { $0.connection.planSupport != nil && $0.connection.session != nil } ?? false
        case #selector(toggleLiveQueryStatistics(_:)):
            return selectedConsole.map { workspace.plans.canWatchLive($0) } ?? false
        case #selector(comparePlans(_:)):
            return planConnection != nil
        case #selector(openPlanFile(_:)):
            return planConnection != nil
        case #selector(savePlanFile(_:)):
            return workspace.plans.frontDocument?.canSave ?? false
        case #selector(openPlanInNewTab(_:)):
            return workspace.selectedTab?.area == .console && workspace.plans.frontDocument?.plan != nil
        case #selector(showPlanDiagram(_:)), #selector(showPlanTree(_:)), #selector(showPlanSource(_:)):
            return workspace.plans.frontDocument?.plan != nil
        default:
            return nil
        }
    }

    /// Sets a plans command's item's title and checkmark just before it shows: Include Actual Plan's and Include Live
    /// Query Statistics' checkmarks for the console in front, and which way the plan in front shows. The title starts
    /// as the menu bar's (`MenuBuilder.followedTitle`).
    func updatePlansItem(_ menuItem: NSMenuItem) {
        let plans = workspace.plans
        switch menuItem.action {
        case #selector(toggleActualPlan(_:)):
            menuItem.state = selectedConsole.map(plans.includesActualPlan) == true ? .on : .off
        case #selector(toggleLiveQueryStatistics(_:)):
            menuItem.state = selectedConsole.map(plans.includesLiveStatistics) == true ? .on : .off
        case #selector(showPlanDiagram(_:)):
            menuItem.state = plans.frontDocument?.mode == .diagram && plans.frontDocument?.plan != nil ? .on : .off
        case #selector(showPlanTree(_:)):
            menuItem.state = plans.frontDocument?.mode == .tree && plans.frontDocument?.plan != nil ? .on : .off
        case #selector(showPlanSource(_:)):
            menuItem.state = plans.frontDocument?.mode == .source && plans.frontDocument?.plan != nil ? .on : .off
            menuItem.title = "Show Plan " + (plans.frontDocument?.support?.planSourceName ?? "XML")
        default:
            break
        }
    }

    /// A shared command for the selected plan tab: Show Estimated Plan and Show Actual Plan make its plan again.
    func performPlansCommand(_ action: Selector, sender: Any?) {
        guard let document = selectedPlanTab?.document, document.canMakeAgain else { return }
        switch action {
        case #selector(explainQuery(_:)): document.makeAgain(analyze: false)
        case #selector(explainAnalyze(_:)): document.makeAgain(analyze: true)
        default: break
        }
    }

    /// The selected tab, when it's a plan tab.
    var selectedPlanTab: RelationalPlanTabModel? { workspace.selectedTab?.model as? RelationalPlanTabModel }

    /// The connection plan files and comparisons belong to: the selected one when its kind shows plans, else the first
    /// connected one that does.
    var planConnection: RelationalOpenConnection? {
        if let connection = selectedConnection, connection.planSupport != nil { return connection }
        return workspace.connections.first { $0.planSupport != nil }
    }

    // MARK: Consoles

    /// Query ▸ Include Actual Plan: every run of the console in front shows its actual plan too, in its Plan pane.
    @objc func toggleActualPlan(_ sender: Any?) {
        guard let console = selectedConsole else { return }
        workspace.plans.setIncludesActualPlan(!workspace.plans.includesActualPlan(console), for: console)
    }

    /// Query ▸ Include Live Query Statistics: while the console in front runs, its plan shows how far each operator has
    /// got, read every second on a second connection.
    @objc func toggleLiveQueryStatistics(_ sender: Any?) {
        guard let console = selectedConsole else { return }
        workspace.plans.setIncludesLiveStatistics(!workspace.plans.includesLiveStatistics(console), for: console)
    }

    /// Query ▸ Open Plan in New Tab: the console's plan in a tab of its own, to keep while the console makes others.
    @objc func openPlanInNewTab(_ sender: Any?) {
        guard let document = workspace.plans.frontDocument else { return }
        openInNewTab(document)
    }

    /// A copy of a plan in a tab of its own.
    @discardableResult
    func openInNewTab(_ document: RelationalPlanDocument) -> RelationalPlanTabModel? {
        guard let plan = document.plan, let connection = document.connection ?? planConnection else { return nil }
        let copy = RelationalPlanDocument(title: document.title, plan: plan, rolledBack: document.rolledBack, support: document.support,
                                          connection: connection, database: document.database)
        copy.remember(batch: document.batch)
        copy.choose(statement: document.statementIndex)
        copy.mode = document.mode
        let model = RelationalPlanTabModel(connection: connection, document: copy)
        workspace.add(model)
        return model
    }

    // MARK: How the plan shows

    /// View ▸ Show Plan as Diagram.
    @objc func showPlanDiagram(_ sender: Any?) { workspace.plans.frontDocument?.mode = .diagram }

    /// View ▸ Show Plan as Tree.
    @objc func showPlanTree(_ sender: Any?) { workspace.plans.frontDocument?.mode = .tree }

    /// View ▸ Show Plan XML: the plan as the server sent it.
    @objc func showPlanSource(_ sender: Any?) { workspace.plans.frontDocument?.mode = .source }

    // MARK: Comparing

    /// Query ▸ Compare Plans…: two plans side by side, their matching parts lined up.
    @objc func comparePlans(_ sender: Any?) {
        comparePlans(startingWith: workspace.plans.frontDocument)
    }

    /// The Compare Plans sheet, with a plan chosen as the first.
    func comparePlans(startingWith document: RelationalPlanDocument?) {
        guard let connection = document?.connection ?? planConnection else { return }
        let database = document?.database ?? selectedDatabase ?? connection.initialDatabase
        let model = RelationalComparePlansModel(connection: connection, documents: workspace.plans.openDocuments, startingWith: document, database: database)
        model.compareChosen = { [weak self] left, right, ignoresDatabase in
            self?.openComparison(left: left, right: right, in: connection, ignoresDatabase: ignoresDatabase)
        }
        RelationalSheet.present("Compare Plans", over: window) { closer in
            model.close = { closer.close() }
            DispatchQueue.main.async { model.window = closer.window }
            return RelationalComparePlansSheet(model: model)
        }
    }

    /// Opens two plans' comparison in a tab of its own.
    @discardableResult
    func openComparison(left: RelationalPlanDocument, right: RelationalPlanDocument, in connection: RelationalOpenConnection,
                        ignoresDatabase: Bool = true) -> RelationalPlanComparisonTabModel {
        let comparison = RelationalPlanComparisonModel(left: left, right: right)
        if comparison.ignoresDatabase != ignoresDatabase { comparison.ignoresDatabase = ignoresDatabase }
        let model = RelationalPlanComparisonTabModel(connection: connection, comparison: comparison)
        workspace.add(model)
        return model
    }

    // MARK: Files

    /// The file types plan files open and save as: the kind's (`.sqlplan`), and XML; or the kind's own list (SQLite's
    /// JSON).
    static func planFileTypes(_ support: any RelationalPlanSupport) -> [UTType] {
        if let types = support.planFileTypes { return types }
        return [UTType(filenameExtension: support.planFileExtension, conformingTo: .xml), .xml].compactMap { $0 }
    }

    /// File ▸ Open Plan File…: a saved plan (.sqlplan) in a tab of its own.
    @objc func openPlanFile(_ sender: Any?) {
        guard let connection = planConnection, let support = connection.planSupport else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.planFileTypes(support)
        panel.allowsMultipleSelection = true
        panel.message = "Choose \(support.planFileKind) files to open."
        let open: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls { self?.openPlanFile(at: url, in: connection) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: open) } else { open(panel.runModal()) }
    }

    /// Opens a plan file in a tab of its own (or brings forward the tab that has it), read off the main thread; says
    /// what went wrong in an alert.
    func openPlanFile(at url: URL, in connection: RelationalOpenConnection) {
        guard let support = connection.planSupport else { return }
        if workspace.existingTab(RelationalPlanTabModel.fileIdentity(url), in: connection) != nil { return }
        Task { [weak self] in
            do {
                let plan = try await RelationalPlanDocument.read(url, support: support)
                guard let self else { return }
                let document = RelationalPlanDocument(title: url.lastPathComponent, plan: plan, support: support, connection: connection)
                document.fileURL = url
                self.workspace.add(RelationalPlanTabModel(connection: connection, document: document))
            } catch {
                tell("“\(url.lastPathComponent)” Couldn’t Be Opened", error.localizedDescription, over: self?.window)
            }
        }
    }

    /// File ▸ Save Plan As…: the plan in front as a .sqlplan file.
    @objc func savePlanFile(_ sender: Any?) {
        guard let document = workspace.plans.frontDocument else { return }
        savePlan(document)
    }

    /// Asks where to save a plan, then saves it there.
    func savePlan(_ document: RelationalPlanDocument) {
        guard let support = document.support, document.canSave else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = Self.planFileTypes(support).prefix(1).map { $0 }
        panel.nameFieldStringValue = Self.fileName(for: document)
        panel.message = support.planFileSaveNote ?? "Other tools open \(support.planFileKind) files too."
        let save: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try self?.savePlan(document, to: url)
            } catch {
                tell("The Plan Couldn’t Be Saved", error.localizedDescription, over: self?.window)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: save) } else { save(panel.runModal()) }
    }

    /// Saves a plan to a file, which it's then known by.
    func savePlan(_ document: RelationalPlanDocument, to url: URL) throws {
        guard let data = document.fileData else { throw RelationalPlanProblem("There’s no plan to save.") }
        try data.write(to: url, options: .atomic)
        document.fileURL = url
    }

    /// A file name for a plan: its file's, else its title's.
    static func fileName(for document: RelationalPlanDocument) -> String {
        if let url = document.fileURL { return url.lastPathComponent }
        let name = document.title.map { "/:\\".contains($0) ? "-" : $0 }
        return String(name) + "." + (document.support?.planFileExtension ?? "xml")
    }

    // MARK: Plans other areas open

    /// Opens a plan document's text (a result's cell holding a showplan, a plan another tool kept) in a tab of its own,
    /// read off the main thread; says what went wrong in an alert.
    func openPlan(text: String, title: String, in connection: RelationalOpenConnection, database: String? = nil) {
        guard let support = connection.planSupport else { return }
        Task { [weak self] in
            do {
                let plan = try await RelationalPlanDocument.read(text: text, support: support)
                guard let self else { return }
                let document = RelationalPlanDocument(title: title, plan: plan, support: support, connection: connection, database: database)
                self.workspace.add(RelationalPlanTabModel(connection: connection, document: document))
            } catch {
                tell("The Plan Couldn’t Be Opened", error.localizedDescription, over: self?.window)
            }
        }
    }

    /// Opens a plan the server keeps by number (Query Store's) in a tab of its own.
    func openStoredPlan(_ id: Int, in database: String, connection: RelationalOpenConnection) {
        guard let support = connection.planSupport, let session = connection.session else { return }
        Task { [weak self] in
            do {
                let plan = try await support.storedPlan(id, in: database, session: session)
                guard let self else { return }
                let document = RelationalPlanDocument(title: "\(support.storedPlansName ?? "Kept") Plan \(id)", plan: plan, support: support,
                                                      connection: connection, database: database)
                self.workspace.add(RelationalPlanTabModel(connection: connection, document: document))
            } catch {
                if connection.noteFailure(error) { return }
                tell("The Plan Couldn’t Be Opened", error.localizedDescription, over: self?.window)
            }
        }
    }

    /// Compares two plans the server keeps by number (Query Store's plans of a query) in a tab of its own.
    func compareStoredPlans(_ first: Int, _ second: Int, in database: String, connection: RelationalOpenConnection) {
        guard let support = connection.planSupport, let session = connection.session else { return }
        Task { [weak self] in
            do {
                let left = try await support.storedPlan(first, in: database, session: session)
                let right = try await support.storedPlan(second, in: database, session: session)
                guard let self else { return }
                let name = support.storedPlansName ?? "Kept"
                self.openComparison(left: RelationalPlanDocument(title: "\(name) Plan \(first)", plan: left, support: support, connection: connection, database: database),
                                    right: RelationalPlanDocument(title: "\(name) Plan \(second)", plan: right, support: support, connection: connection, database: database),
                                    in: connection)
            } catch {
                if connection.noteFailure(error) { return }
                tell("The Plans Couldn’t Be Compared", error.localizedDescription, over: self?.window)
            }
        }
    }

    /// Watches a running session's plan live (Server Status' processes) in a tab of its own, until its query ends.
    @discardableResult
    func watchLivePlan(sessionID: Int, database: String, title: String? = nil, in connection: RelationalOpenConnection) -> RelationalPlanTabModel? {
        guard let support = connection.planSupport, let session = connection.session, support.supportsLiveStatistics(session: session) else { return nil }
        let document = RelationalPlanDocument(title: title ?? "Live Plan of Session \(sessionID)", support: support, connection: connection, database: database)
        let model = RelationalPlanTabModel(connection: connection, document: document)
        workspace.add(model)
        document.watch(sessionID: sessionID, database: database, session: session, interval: workspace.plans.liveInterval)
        return model
    }

    /// A missing index's script in a new console on its database, ready to run.
    func openMissingIndex(_ index: RelationalMissingIndex, from document: RelationalPlanDocument) {
        guard let connection = document.connection, connection.session != nil, let support = document.support else { return }
        let database = index.database.isEmpty ? (document.database ?? connection.initialDatabase) : index.database
        workspace.openConsole(in: connection, database: database, script: support.missingIndexScript(index))
    }

    // MARK: What the area adds to the window

    /// The inspector's Plan pane: the chosen operator's properties.
    var plansPanels: [RelationalPanel] {
        [RelationalPanel(id: RelationalPlansArea.propertiesPaneID, place: .inspector, title: "Plan", symbol: "point.3.connected.trianglepath.dotted") { workspace, _ in
            AnyView(RelationalPlanPropertiesPane(workspace: workspace))
        }]
    }

    /// The plans area's own menu items: how the plan shows (View) and Open Plan in New Tab (Query).
    static var plansMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Show Plan as Diagram", #selector(showPlanDiagram(_:)), symbol: "point.3.connected.trianglepath.dotted")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Show Plan as Tree", #selector(showPlanTree(_:)), symbol: "list.bullet.indent")),
            MenuBuilder.Extra(menu: .view, item: MenuBuilder.item("Show Plan XML", #selector(showPlanSource(_:)), symbol: "chevron.left.forwardslash.chevron.right")),
            MenuBuilder.Extra(menu: .query, item: MenuBuilder.item("Open Plan in New Tab", #selector(openPlanInNewTab(_:)))),
        ]
    }

    /// Toolbar buttons the plans area adds: none.
    var plansToolbarButtons: [RelationalToolbarButton] { [] }
}

/// A plan in a tab of its own (Plans area): one opened from a file, a console's, one the server kept, or a session's
/// running query watched live. The window opens it (`RelationalWorkspaceModel.openPlan`, or `add` with a document);
/// a comparison has a tab of its own (`RelationalPlanComparisonTabModel`).
///
/// A console opening its plan here passes what the Kit's explanation says: `rolledBack` for an actual plan made in a
/// transaction that was rolled back (every ⌥⇧⌘E plan), and the `batch` and `database` it was made from, so Show
/// Estimated Plan, Show Actual Plan and Refresh make it again in the tab.
@Observable
final class RelationalPlanTabModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// What the tab shows.
    let document: RelationalPlanDocument
    /// What the tab shows, when it's one tab per something (a console's plan tab), so opening it again brings it
    /// forward; a file's tab is known by its file.
    let identity: String?

    init(connection: RelationalOpenConnection, plan: RelationalPlan, title: String, rolledBack: Bool = false, batch: String? = nil,
         database: String? = nil, identity: String? = nil) {
        self.connection = connection
        self.identity = identity
        document = RelationalPlanDocument(title: title, plan: plan, rolledBack: rolledBack, support: connection.planSupport, connection: connection,
                                          database: database)
        document.remember(batch: batch)
    }

    init(connection: RelationalOpenConnection, document: RelationalPlanDocument, identity: String? = nil) {
        self.connection = connection
        self.document = document
        self.identity = identity
    }

    /// The plan shown (an empty one while a live plan waits for its first reading).
    var plan: RelationalPlan { document.plan ?? RelationalPlan(statements: []) }

    /// The tab's name: the file's, or what the plan is.
    var title: String { document.title }

    var tabArea: RelationalTabArea { .plans }

    var tabTitle: String { title }

    var tabSymbol: String { document.live != nil ? "waveform.path.ecg" : "point.3.connected.trianglepath.dotted" }

    /// A file's plan opens once, and so does a console's plan tab.
    var tabIdentity: String? { identity ?? document.fileURL.map(Self.fileIdentity) }

    /// The identity of a plan file's tab.
    static func fileIdentity(_ url: URL) -> String { "plan:file:" + url.standardizedFileURL.path }

    /// Refresh (⌘R): the plan is made again, as it was (estimated or actual), when it knows its batch.
    func refresh() {
        guard document.canMakeAgain else { return }
        document.makeAgain(analyze: document.plan?.isActual ?? false)
    }

    func close() {
        document.stop()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalPlanPane(document: document, app: app))
    }
}
