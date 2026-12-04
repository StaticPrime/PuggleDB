import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Generate Scripts… (File menu): scripts for a database's objects, in three steps. First the objects (the whole
/// database, or schemas, tables, views, synonyms, sequences and routines chosen from a list with a search field); then
/// what the scripts hold (a preset, or options one by one, which can be saved as a preset of one's own: rows as
/// multi-row INSERTs, existence checks, indexes, triggers, permissions, the server version to write for); then where they
/// go (one file, a file per object, the clipboard or a new console). The objects are scripted in dependency order by the
/// kind's scripting (`RelationalScripting.scriptObjects`) in Operations, with progress and Stop on the sheet. A script
/// to one file of a whole database, of schemas or of tables can be saved as a task.
@MainActor
enum RelationalGenerateScriptsSheet {
    /// Opens the wizard on `database` of `connection`, with `chosen` ticked (the whole database when nothing is).
    @discardableResult
    static func show(connection: RelationalOpenConnection, database: String, chosen: [RelationalDefinitionTarget] = [],
                     over window: NSWindow?) -> RelationalGenerateScriptsState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        guard let scripting = session.dialect as? any RelationalScripting else {
            tell("PuggleDB can’t script \(connection.kind.displayName) databases yet.", "Export the tables’ rows instead.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = RelationalGenerateScriptsState(connection: connection, session: session, scripting: scripting, database: database, chosen: chosen,
                                                   app: app, closer: closer)
        RelationalTransferSheet.present("Generate Scripts", size: NSSize(width: 720, height: 600), over: window, closer: closer,
                                        content: RelationalGenerateScriptsView(state: state))
        state.loadItems()
        return state
    }
}

/// A set of script options with a name, saved by the person; or one of PuggleDB's own presets, which set only what the
/// scripts hold of rows and whether they run again, over the other options.
struct RelationalScriptPreset: Identifiable, Hashable {
    /// PuggleDB's own presets.
    enum BuiltIn: String, CaseIterable, Identifiable {
        case schemaOnly, schemaAndData, dataOnly, rerunnable

        var id: Self { self }

        /// What it's called: where objects aren't in schemas (MySQL, whose schemas are its databases), by the definitions it scripts.
        func name(usesSchemas: Bool) -> String {
            switch self {
            case .schemaOnly: usesSchemas ? "Schema Only" : "Definitions Only"
            case .schemaAndData: usesSchemas ? "Schema and Data" : "Definitions and Data"
            case .dataOnly: "Data Only"
            case .rerunnable: "Re-runnable"
            }
        }

        /// The options with the preset's choices made.
        func applied(to options: RelationalScriptOptions) -> RelationalScriptOptions {
            var options = options
            switch self {
            case .schemaOnly:
                options.data = .none
                options.checkExistence = false
            case .schemaAndData:
                options.data = .schemaAndData
            case .dataOnly:
                options.data = .dataOnly
            case .rerunnable:
                options.data = .none
                options.checkExistence = true
            }
            return options
        }

        /// The preset the options match.
        init(options: RelationalScriptOptions) {
            switch options.data {
            case .dataOnly: self = .dataOnly
            case .schemaAndData: self = .schemaAndData
            case .none: self = options.checkExistence ? .rerunnable : .schemaOnly
            }
        }
    }

    var name: String
    var options: RelationalScriptOptions
    var id: String { name }

    /// Where the person's presets are kept: their options by name, as JSON.
    static let defaultsKey = "PuggleDBScriptPresets"

    /// The defaults they're kept in: the app's, or in a sample or automated run the sample's, so those never change the
    /// person's.
    static var defaults: UserDefaults {
        #if DEBUG
        if DebugLaunchOptions.usesSampleData { return DebugLaunchOptions.sampleDefaults }
        #endif
        return .standard
    }

    /// The person's presets, by name.
    static func saved(in defaults: UserDefaults = RelationalScriptPreset.defaults) -> [RelationalScriptPreset] {
        guard let data = defaults.data(forKey: defaultsKey),
              let stored = try? JSONDecoder().decode([String: RelationalScriptOptions].self, from: data) else { return [] }
        return stored.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { name in
            stored[name].map { RelationalScriptPreset(name: name, options: $0) }
        }
    }

    /// Keeps (or with nil options, forgets) one of the person's presets.
    static func save(_ name: String, options: RelationalScriptOptions?, in defaults: UserDefaults = RelationalScriptPreset.defaults) {
        var stored = defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([String: RelationalScriptOptions].self, from: $0) } ?? [:]
        stored[name] = options
        if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: defaultsKey) }
    }
}

@MainActor
@Observable
final class RelationalGenerateScriptsState {
    enum Step: Int, CaseIterable {
        case objects, options, destination, progress

        var title: String {
            switch self {
            case .objects: "Objects"
            case .options: "Options"
            case .destination: "Destination"
            case .progress: "Scripts"
            }
        }
    }

    enum Scope: Hashable {
        /// The whole database: every schema, object and routine in it, the system's left out.
        case database
        /// The objects ticked.
        case chosen
    }

    enum Destination: Hashable {
        case file
        case filePerObject
        case clipboard
        case console
    }

    /// Where a run's scripts went.
    enum Place: Hashable {
        case file(URL)
        case folder(URL)
        case clipboard
        case console
    }

    /// A group of the list: "Tables", "Stored Procedures". A kind's own scripting may list groups the catalog doesn't
    /// (users, roles, types…: `RelationalGenerateScriptsSource`).
    struct Group: Hashable, Identifiable {
        /// Unique among the groups: "tables".
        let id: String
        let title: String
        /// An SF Symbol's name.
        let symbol: String
        /// Where it comes in the list: the order a script makes objects in.
        let rank: Int

        // The groups the catalog's objects fall in.
        static let schemas = Group(id: "schemas", title: "Schemas", symbol: "folder", rank: 3)
        static let sequences = Group(id: "sequences", title: "Sequences", symbol: "number", rank: 12)
        static let synonyms = Group(id: "synonyms", title: "Synonyms", symbol: "arrow.triangle.turn.up.right.diamond", rank: 13)
        static let tables = Group(id: "tables", title: "Tables", symbol: "tablecells", rank: 14)
        static let views = Group(id: "views", title: "Views", symbol: "eye", rank: 15)
        static let functions = Group(id: "functions", title: "Functions", symbol: "function", rank: 16)
        static let procedures = Group(id: "procedures", title: "Stored Procedures", symbol: "gearshape", rank: 17)
    }

    /// One object the list offers.
    struct Item: Identifiable, Hashable {
        let target: RelationalDefinitionTarget
        let group: Group
        /// "dbo.Orders", "sales".
        let title: String
        var id: RelationalDefinitionTarget { target }
    }

    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let scripting: any RelationalScripting
    let app: AppModel
    let closer: SheetCloser
    let choices: RelationalTransferChoices
    /// The database scripted, by its name's scalars: choosing `é` after `e` with U+0301 (two databases to MySQL) is a
    /// change the wizard sees, and lists that database's objects, though a `String`'s `==` takes the two for one.
    var chosenDatabase: ScalarName
    /// The database scripted, as written.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    var step: Step = .objects
    var scope: Scope
    private(set) var items: [Item] = []
    var chosen: Set<RelationalDefinitionTarget>
    var search = ""
    var options = RelationalScriptOptions()
    var destination: Destination = .file
    private(set) var savedPresets: [RelationalScriptPreset] = RelationalScriptPreset.saved()
    /// What the kind's scripting noticed about the order the objects would be scripted in (references to other
    /// databases, to objects that aren't there), for the last step to show before it runs.
    private(set) var orderNotes: [String] = []
    private(set) var isLoading = false
    private(set) var loadProblem: String?
    private(set) var operation: OperationsModel.Operation?
    /// Where the last run's scripts went.
    private(set) var place: Place?
    private(set) var problem: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var notesTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, session: any RelationalSession, scripting: any RelationalScripting, database: String,
         chosen: [RelationalDefinitionTarget], app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.scripting = scripting
        self.app = app
        self.closer = closer
        choices = RelationalTransferChoices.choices(for: connection.kind)
        chosenDatabase = ScalarName(database)
        self.chosen = Set(chosen)
        scope = chosen.isEmpty ? .database : .chosen
    }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    /// The person's preset the options are, if they're one's.
    var savedPreset: RelationalScriptPreset? { savedPresets.first { $0.options == options } }

    /// PuggleDB's preset the options match.
    var builtInPreset: RelationalScriptPreset.BuiltIn { RelationalScriptPreset.BuiltIn(options: options) }

    /// The preset's name the options go by: the person's preset they are, else PuggleDB's they match.
    var presetName: String { savedPreset?.name ?? builtInPreset.name(usesSchemas: usesSchemas) }

    /// Whether the kind keeps objects in schemas.
    var usesSchemas: Bool { session.dialect.capabilities.contains(.schemas) }

    /// The groups the list has, in order.
    var groups: [Group] {
        var seen = Set<String>()
        return items.map(\.group).filter { seen.insert($0.id).inserted }
    }

    /// The items the search leaves, by group.
    var shownItems: [Item] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(text) }
    }

    /// What's scripted: every item for the whole database, else those ticked, in the list's order.
    var targets: [RelationalDefinitionTarget] {
        switch scope {
        case .database: items.map(\.target)
        case .chosen: items.filter { chosen.contains($0.target) }.map(\.target)
        }
    }

    /// The file's name without its extension: the database's, or the object's when there's one.
    var fileName: String {
        let targets = targets
        if scope == .chosen, targets.count == 1, let item = items.first(where: { $0.target == targets[0] }) { return item.title }
        return database
    }

    // MARK: The objects

    /// Lists what the database holds to script: what the kind's own scripting lists (`RelationalGenerateScriptsSource`),
    /// else the catalog's schemas, objects and routines (the system's left out, and history tables, which come with
    /// their tables).
    func loadItems() {
        let session = session
        let database = database
        let source = choices.generateScriptsSource
        loadTask?.cancel()
        isLoading = true
        loadProblem = nil
        loadTask = Task {
            defer { isLoading = false }
            do {
                var kindsOwn = try await source?.items(in: database, session: session)
                if kindsOwn == nil { kindsOwn = try await Self.items(in: database, session: session) }
                let found = kindsOwn ?? []
                guard !Task.isCancelled else { return }
                items = found
                let listed = Set(found.map(\.target))
                chosen = chosen.intersection(listed)
            } catch {
                guard !Task.isCancelled else { return }
                items = []
                loadProblem = "The objects couldn’t be listed: \(OpenConnection.message(error))"
            }
        }
    }

    /// A database's objects as the list offers them.
    static func items(in database: String, session: any RelationalSession) async throws -> [Item] {
        let catalog = session.dialect.catalog
        let usesSchemas = session.dialect.capabilities.contains(.schemas)
        let schemas = usesSchemas ? try await catalog.schemas(in: database, session: session).filter { !$0.isSystem }.map(\.name) : [""]
        let system = try await RelationalTransferItems.systemSchemas(in: database, session: session)
        var items: [Item] = schemas.filter { !$0.isEmpty }.map { Item(target: .schema(database: database, name: $0), group: .schemas, title: $0) }
        let objects = try await catalog.allObjects(in: database, session: session)
            .filter { !$0.traits.contains(.system) && !$0.traits.contains(.historyTable) && !system.contains($0.ref.schema) }
        for object in objects {
            let group: Group = switch object.kind {
            case .view, .materializedView: .views
            case .synonym: .synonyms
            case .sequence: .sequences
            case .table, .partitionedTable, .foreignTable, .externalTable: .tables
            }
            items.append(Item(target: .object(object.ref, object.kind), group: group, title: object.ref.displayName))
        }
        for schema in schemas {
            for routine in try await catalog.routines(in: schema, database: database, session: session) {
                let title = routine.schema.isEmpty ? routine.name : routine.schema + "." + routine.name
                items.append(Item(target: .routine(routine), group: routine.kind == .procedure ? .procedures : .functions, title: title))
            }
        }
        return sorted(items)
    }

    /// Items by their group's rank, then by name.
    static func sorted(_ items: [Item]) -> [Item] {
        items.sorted { lhs, rhs in
            lhs.group.rank != rhs.group.rank ? lhs.group.rank < rhs.group.rank : lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    func databaseChanged() {
        chosen = []
        scope = .database
        loadItems()
    }

    func isChosen(_ item: Item) -> Bool { chosen.contains(item.target) }

    func setChosen(_ item: Item, _ on: Bool) {
        if on { chosen.insert(item.target) } else { chosen.remove(item.target) }
        scope = .chosen
    }

    /// Ticks (or unticks) every item the search shows.
    func setAllShown(_ on: Bool) {
        for item in shownItems {
            if on { chosen.insert(item.target) } else { chosen.remove(item.target) }
        }
        scope = .chosen
    }

    // MARK: The steps

    /// Why the step can't be left for the next, or nil.
    var stepProblem: String? {
        switch step {
        case .objects:
            if isLoading { return nil }
            if items.isEmpty { return loadProblem ?? "\(database) has nothing to script." }
            if scope == .chosen, targets.isEmpty { return "Choose at least one object." }
            return nil
        case .options, .destination, .progress:
            return nil
        }
    }

    func next() {
        problem = stepProblem
        guard problem == nil, let following = Step(rawValue: step.rawValue + 1), following != .progress else { return }
        step = following
        if following == .destination { loadOrderNotes() }
    }

    /// Asks the kind's scripting what it notices about the order the objects would be scripted in.
    func loadOrderNotes() {
        orderNotes = []
        guard let source = choices.generateScriptsSource else { return }
        let targets = targets
        let session = session
        notesTask?.cancel()
        notesTask = Task {
            let notes = (try? await source.orderNotes(for: targets, session: session)) ?? []
            guard !Task.isCancelled else { return }
            orderNotes = notes
        }
    }

    func back() {
        problem = nil
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    // MARK: Presets

    func apply(_ preset: RelationalScriptPreset) {
        options = preset.options
    }

    func apply(_ preset: RelationalScriptPreset.BuiltIn) {
        options = preset.applied(to: options)
    }

    /// Saves the options as a preset of one's own, asking for its name.
    func savePreset() {
        let options = options
        Task {
            guard let name = await askForText("Save the Options as a Preset", "The preset’s name:", value: "", action: "Save Preset", over: closer.window)?
                .trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }
            savePreset(named: name, options: options)
        }
    }

    func savePreset(named name: String, options: RelationalScriptOptions) {
        RelationalScriptPreset.save(name, options: options)
        savedPresets = RelationalScriptPreset.saved()
    }

    func deletePreset(_ preset: RelationalScriptPreset) {
        RelationalScriptPreset.save(preset.name, options: nil)
        savedPresets = RelationalScriptPreset.saved()
    }

    // MARK: Generating

    /// Asks where (a file or a folder), then starts.
    func generate() {
        problem = nil
        guard !targets.isEmpty else {
            problem = "Choose at least one object."
            return
        }
        switch destination {
        case .file:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = fileName + ".sql"
            panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText]
            panel.allowsOtherFileTypes = true
            panel.canCreateDirectories = true
            panel.prompt = "Save"
            RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.start(to: .file(url)) }
        case .filePerObject:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Save"
            panel.message = "Choose the folder for the scripts: a file for each object, named after it."
            RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.start(to: .folder(url)) }
        case .clipboard:
            start(to: .clipboard)
        case .console:
            start(to: .console)
        }
    }

    /// Scripts the objects to `place` in Operations, the sheet showing its progress. Nil when there's nothing to script.
    @discardableResult
    func start(to place: Place) -> OperationsModel.Operation? {
        let targets = targets
        guard !targets.isEmpty, operation?.isRunning != true else { return nil }
        let titles = Dictionary(items.map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
        let names = place.isFolder ? Self.fileNames(targets.map { titles[$0] }) : []
        let scripting = scripting
        let options = options
        let session = session
        problem = nil
        self.place = place
        step = .progress
        let detail = switch place {
        case .file(let url), .folder(let url): "to \(url.lastPathComponent)"
        case .clipboard: "to the clipboard"
        case .console: "to a new console"
        }
        let connection = connection
        let database = database
        let operation = app.operations.start("Generate scripts for \(database)", detail: detail, symbol: "scroll", connections: [connection.id],
                                             unit: .objects) { stop, progress in
            var report = TransferReport()
            let clock = ContinuousClock()
            let started = clock.now
            switch place {
            case .file(let url):
                guard try await Self.write(targets, scripting: scripting, options: options, session: session, stop: stop, progress: progress, to: url) else {
                    report.wasStopped = true
                    break
                }
                report.documents = targets.count
                report.output = url
            case .folder(let folder):
                report.output = folder
                for (index, target) in targets.enumerated() {
                    if stop.isStopped {
                        report.wasStopped = true
                        break
                    }
                    let name = titles[target]?.title ?? target.name
                    progress(TransferProgress(documents: index, expectedDocuments: targets.count, item: name))
                    do {
                        guard let script = try await Self.script([target], scripting: scripting, options: options, session: session, stop: stop,
                                                                 progress: { _ in }) else {
                            report.wasStopped = true
                            break
                        }
                        try Self.write(script, to: folder.appendingPathComponent(names[index] + ".sql"))
                        report.documents += 1
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as DatabaseError where error.isConnectionFailure {
                        throw error
                    } catch {
                        report.failed += 1
                        report.issues.append(TransferIssue(location: name, message: RelationalTransferText.message(error)))
                    }
                }
                progress(TransferProgress(documents: report.documents + report.failed, expectedDocuments: targets.count))
            case .clipboard, .console:
                guard let script = try await Self.script(targets, scripting: scripting, options: options, session: session, stop: stop, progress: progress) else {
                    report.wasStopped = true
                    break
                }
                report.documents = targets.count
                report.text = script
            }
            report.duration = started.duration(to: clock.now)
            return report
        } finished: { report in
            guard !report.wasStopped, let text = report.text else {
                if report.failed > 0 { TransferReportSheet.show(report, title: "Generate scripts for \(database)", unit: .objects) }
                return
            }
            switch place {
            case .clipboard:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            case .console:
                connection.workspace?.openConsole(in: connection, database: database, script: text)
            case .file, .folder:
                break
            }
        }
        self.operation = operation
        return operation
    }

    func stop() {
        operation?.stop()
    }

    /// The scripts for `targets` in one, or nil when the run was stopped first: the kind's scripting runs while a
    /// watcher looks for Stop, which cancels it.
    nonisolated static func script(_ targets: [RelationalDefinitionTarget], scripting: any RelationalScripting, options: RelationalScriptOptions,
                                   session: any RelationalSession, stop: TransferStopSignal,
                                   progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try await scripting.scriptObjects(targets, options: options, session: session, progress: progress)
            }
            group.addTask {
                while !stop.isStopped { try await Task.sleep(for: .milliseconds(100)) }
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
    }

    /// Writes the scripts for `targets` to `url` a piece at a time as the kind's scripting hands them over (rows as
    /// they're read), to a file beside it moved into place at the end, so a stopped or failed run leaves none. False
    /// when the run was stopped.
    nonisolated static func write(_ targets: [RelationalDefinitionTarget], scripting: any RelationalScripting, options: RelationalScriptOptions,
                                  session: any RelationalSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
                                  to url: URL) async throws -> Bool {
        let file = try RelationalScriptFile(destination: url)
        do {
            let finished = try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await scripting.scriptObjects(targets, options: options, session: session, progress: progress) { piece in try file.append(piece) }
                    return true
                }
                group.addTask {
                    while !stop.isStopped { try await Task.sleep(for: .milliseconds(100)) }
                    return false
                }
                defer { group.cancelAll() }
                return try await group.next() ?? false
            }
            guard finished else {
                file.discard()
                return false
            }
            try file.finish()
            return true
        } catch {
            file.discard()
            throw error
        }
    }

    /// Writes a script to a file, ending with a line break, all at once (a failed write leaves no part of it).
    nonisolated static func write(_ script: String, to url: URL) throws {
        let text = script.hasSuffix("\n") || script.isEmpty ? script : script + "\n"
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    /// The files' names for a file per object: "dbo.Orders.Table", "dbo.usp_PlaceOrder.StoredProcedure", each unique as
    /// a Mac's disk compares names, without characters a file name can't hold.
    static func fileNames(_ items: [Item?]) -> [String] {
        var used = Set<String>()
        return items.enumerated().map { index, item in
            let kind = item.map { kindWord($0.target) } ?? "Object"
            let base = (item?.title ?? "object \(index + 1)").map { "/:\\".contains($0) ? "_" : $0 }
            let name = String(base) + "." + kind
            var unique = name
            var suffix = 2
            while !used.insert(unique.lowercased()).inserted {
                unique = "\(name) \(suffix)"
                suffix += 1
            }
            return unique
        }
    }

    /// What a file's name says the object is: "Table", "StoredProcedure", "User".
    static func kindWord(_ target: RelationalDefinitionTarget) -> String {
        switch target {
        case .object(_, let kind): kind.displayName.replacingOccurrences(of: " ", with: "")
        case .routine(let routine):
            switch routine.kind {
            case .procedure: "StoredProcedure"
            case .aggregate: "Aggregate"
            case .function, .tableFunction, .window: "Function"
            }
        case .schema: "Schema"
        case .index: "Index"
        case .trigger: "Trigger"
        case .other(let kind, _, _, _, _): kind.prefix(1).uppercased() + kind.dropFirst()
        }
    }

    // MARK: Saving as a task

    /// The dump a task runs for these scripts, when they go to one file and are of a whole database, of schemas or of
    /// objects (not routines, which a dump scripts only with their schema).
    var taskScope: RelationalDumpScope? {
        guard destination == .file else { return nil }
        if scope == .database { return .database(database) }
        let targets = targets
        guard !targets.isEmpty else { return nil }
        var refs: [RelationalObjectRef] = []
        var schemas: [String] = []
        for target in targets {
            switch target {
            case .object(let ref, _): refs.append(ref)
            case .schema(_, let name): schemas.append(name)
            default: return nil
            }
        }
        if schemas.isEmpty { return .objects(refs) }
        if refs.isEmpty { return .schemas(database: database, schemas) }
        return nil
    }

    var canSaveAsTask: Bool { taskScope != nil }

    func saveAsTask() {
        guard canSaveAsTask else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the task writes \(fileName).sql to."
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] folder in self?.saveAsTask(in: folder) }
    }

    /// The task's job for scripts written in `folder`: the same script the sheet writes, even for a kind with a dump of
    /// its own (MySQL's).
    func taskJob(in folder: URL) throws -> TaskDefinition.Job? {
        guard let taskScope else { return nil }
        let location = try TaskLocation(url: folder.appendingPathComponent(fileName + ".sql"), isFolder: false, bookmarksFolder: true)
        var task = RelationalDumpTask(connectionID: connection.id, scope: taskScope, options: options, destination: location)
        task.usesGenerateScripts = true
        return .relationalDump(task)
    }

    /// Saves the scripts as a task writing in `folder`: named `taskName`, or asked for a name.
    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        do {
            guard let job = try taskJob(in: folder) else { return }
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: job))
            } else {
                app.tasks.saveNew(job, suggestedName: "Scripts for \(fileName)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

extension RelationalGenerateScriptsState.Place {
    var isFolder: Bool {
        if case .folder = self { true } else { false }
    }
}

private struct RelationalGenerateScriptsView: View {
    @Bindable var state: RelationalGenerateScriptsState

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch state.step {
                case .objects: objectsStep
                case .options: optionsStep
                case .destination: destinationStep
                case .progress: progressStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            buttons.padding(14)
        }
        .frame(minWidth: 660, minHeight: 520)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Generate Scripts").font(.db(15, .bold))
            Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            Spacer()
            ForEach(RelationalGenerateScriptsState.Step.allCases.filter { $0 != .progress }, id: \.self) { step in
                HStack(spacing: 4) {
                    Text("\(step.rawValue + 1)")
                        .font(.db(10.5, .semibold))
                        .frame(width: 17, height: 17)
                        .background(Circle().fill(state.step == step ? Theme.accentFill : Theme.divider))
                        .foregroundStyle(state.step == step ? Theme.onAccent : Theme.textSecondary)
                    Text(step.title).font(.db(11.5, state.step == step ? .semibold : .regular))
                        .foregroundStyle(state.step == step ? Theme.textPrimary : Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(state.step == step ? .isSelected : [])
                if step != .destination {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: Objects

    private var objectsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Database").foregroundStyle(Theme.textSecondary)
                RelationalTransferDatabasePicker(database: $state.database, names: state.databaseNames)
                    .onChange(of: state.chosenDatabase) { _, _ in state.databaseChanged() }
                if state.isLoading { ProgressView().controlSize(.small) }
            }
            .font(.db(12))
            Picker("What", selection: $state.scope) {
                Text(state.session.dialect.capabilities.contains(.schemas) ? "The whole database: every schema, table, view and routine in it"
                     : "The whole database: every table, view, routine, trigger and event in it").tag(RelationalGenerateScriptsState.Scope.database)
                Text("The objects chosen below").tag(RelationalGenerateScriptsState.Scope.chosen)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            .font(.db(12))
            HStack(spacing: 8) {
                TextField("Search", text: $state.search).textFieldStyle(.roundedBorder).frame(maxWidth: 260).accessibilityLabel("Search the objects")
                Spacer()
                Text(chosenCount).font(.db(11)).foregroundStyle(Theme.textTertiary)
                Button("All") { state.setAllShown(true) }.buttonStyle(.link)
                Button("None") { state.setAllShown(false) }.buttonStyle(.link)
            }
            .font(.db(11.5))
            List {
                ForEach(state.groups) { group in
                    let items = state.shownItems.filter { $0.group == group }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { item in
                                Toggle(isOn: Binding(get: { state.scope == .database || state.isChosen(item) }, set: { state.setChosen(item, $0) })) {
                                    Label(item.title, systemImage: group.symbol).labelStyle(.titleAndIcon)
                                }
                                .toggleStyle(.checkbox)
                                .font(.db(12))
                                .disabled(state.scope == .database)
                            }
                        }
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .overlay {
                if !state.isLoading, state.items.isEmpty {
                    Text(state.loadProblem ?? "Nothing to script.").font(.db(12)).foregroundStyle(Theme.textTertiary).padding()
                }
            }
        }
        .padding(18)
    }

    private var chosenCount: String {
        let count = state.targets.count
        return count == 1 ? "1 object" : "\(count.formatted()) objects"
    }

    // MARK: Options

    private var optionsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("Preset").foregroundStyle(Theme.textSecondary)
                    Menu(state.presetName) {
                        ForEach(RelationalScriptPreset.BuiltIn.allCases) { preset in Button(preset.name(usesSchemas: state.usesSchemas)) { state.apply(preset) } }
                        if !state.savedPresets.isEmpty {
                            Divider()
                            ForEach(state.savedPresets) { preset in Button(preset.name) { state.apply(preset) } }
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Preset")
                    Button("Save as Preset…") { state.savePreset() }
                    if let preset = state.savedPreset {
                        Button("Delete Preset") { state.deletePreset(preset) }
                    }
                }
                .font(.db(12))
                VStack(alignment: .leading, spacing: 5) {
                    SectionTitle("What the Scripts Hold")
                    Picker("Holds", selection: $state.options.data) {
                        Text("Definitions only").tag(RelationalScriptOptions.DataScope.none)
                        Text("Definitions and rows").tag(RelationalScriptOptions.DataScope.schemaAndData)
                        Text("Rows only").tag(RelationalScriptOptions.DataScope.dataOnly)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    HStack(spacing: 6) {
                        Text("Rows in each INSERT").foregroundStyle(Theme.textSecondary)
                        Picker("Rows in each INSERT", selection: $state.options.rowsPerInsert) {
                            ForEach([1, 100, 500, 1000], id: \.self) { count in Text(count.formatted()).tag(count) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .padding(.leading, 20)
                    .disabled(state.options.data == .none)
                }
                VStack(alignment: .leading, spacing: 5) {
                    SectionTitle("Definitions")
                    Toggle("Make each object only when it isn’t there, so the script runs again", isOn: $state.options.checkExistence)
                    Toggle("Indexes", isOn: $state.options.includeIndexes)
                    Toggle("Triggers", isOn: $state.options.includeTriggers)
                    Toggle("Statistics", isOn: $state.options.includeStatistics)
                    Toggle("Comments (extended properties)", isOn: $state.options.includeExtendedProperties)
                    Toggle("Permissions", isOn: $state.options.includePermissions)
                    Toggle("Owners", isOn: $state.options.includeOwner)
                    Toggle("Every column’s collation, even the database’s own", isOn: $state.options.includeCollation)
                    Toggle("Start with USE, naming the database", isOn: $state.options.includeUse)
                }
                .disabled(state.options.data == .dataOnly)
                if !state.choices.serverVersions.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        SectionTitle("Server Version")
                        Picker("Write for", selection: $state.options.targetVersion) {
                            Text("This server’s own").tag(Int?.none)
                            ForEach(state.choices.serverVersions, id: \.version) { version in Text(version.name).tag(Optional(version.version)) }
                        }
                        .fixedSize()
                        RelationalTransferNote("The scripts leave out what that server can’t run.")
                    }
                }
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Destination

    private var destinationStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("Where the Scripts Go")
            Picker("Destination", selection: $state.destination) {
                Text("One file").tag(RelationalGenerateScriptsState.Destination.file)
                Text("A file for each object, in a folder").tag(RelationalGenerateScriptsState.Destination.filePerObject)
                Text("The clipboard").tag(RelationalGenerateScriptsState.Destination.clipboard)
                Text("A new console").tag(RelationalGenerateScriptsState.Destination.console)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            RelationalTransferNote("Files are UTF-8 text, replaced when they’re there. The objects come in the order they need one another; in a file for each object, each script stands on its own.")
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text("Summary").font(.db(12, .semibold))
                Text(summary).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                ForEach(Array(state.orderNotes.enumerated()), id: \.offset) { _, note in
                    Label(note, systemImage: "exclamationmark.triangle").font(.db(11.5)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
        }
        .font(.db(12))
        .padding(18)
    }

    private var summary: String {
        let what = state.scope == .database ? "The whole of \(state.database) (\(chosenCount))" : "\(chosenCount) of \(state.database)"
        let one = state.targets.count == 1
        let holds = switch state.options.data {
        case .none: one ? "its definition" : "their definitions"
        case .schemaAndData: one ? "its definition and rows" : "their definitions and rows"
        case .dataOnly: one ? "its rows" : "their rows"
        }
        let preset = state.savedPreset.map { ", as “\($0.name)” has it" } ?? ""
        let version = state.options.targetVersion.flatMap(state.choices.versionName).map { ", for \($0)" } ?? ""
        return "\(what): \(holds)\(preset)\(version)."
    }

    // MARK: Progress

    private var progressStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let operation = state.operation {
                Text(progressHeadline(operation)).font(.db(13, .semibold)).foregroundStyle(progressColor(operation))
                if operation.isRunning {
                    if let fraction = operation.progress.fraction {
                        ProgressView(value: fraction).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                Text(operation.status).font(.db(12)).foregroundStyle(Theme.textSecondary)
                if let report = operation.report, !report.issues.isEmpty {
                    List(Array(report.issues.enumerated()), id: \.offset) { _, issue in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(issue.location).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                            Text(issue.message).font(.db(12)).textSelection(.enabled)
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                }
            }
            Spacer()
        }
        .padding(18)
    }

    private func progressHeadline(_ operation: OperationsModel.Operation) -> String {
        switch operation.state {
        case .running: return operation.isStopping ? "Stopping…" : "Writing the scripts…"
        case .failed(let message): return message
        case .finished(let report):
            if report.wasStopped { return "Stopped: nothing was written." }
            switch state.place {
            case .clipboard?: return "The scripts are on the clipboard."
            case .console?: return "The scripts are in a new console."
            case .folder(let url)?:
                return report.failed > 0 ? "Done, with objects that couldn’t be scripted." : "The scripts are in “\(url.lastPathComponent)”, a file for each object."
            case .file(let url)?: return "The scripts are in “\(url.lastPathComponent)”."
            case nil: return "Done."
            }
        }
    }

    private func progressColor(_ operation: OperationsModel.Operation) -> Color {
        switch operation.state {
        case .running: Theme.textPrimary
        case .failed: Theme.danger
        case .finished(let report): report.failed > 0 ? Theme.warning : Theme.success
        }
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        HStack {
            RelationalTransferProblem(text: state.problem ?? (state.step == .objects ? state.stepProblem : nil))
            Spacer()
            switch state.step {
            case .objects:
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Next") { state.next() }.keyboardShortcut(.defaultAction).disabled(state.isLoading || state.stepProblem != nil)
            case .options:
                Button("Back") { state.back() }
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Next") { state.next() }.keyboardShortcut(.defaultAction)
            case .destination:
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help(state.canSaveAsTask ? "Save these scripts to write again from Tasks, now or on a schedule"
                          : "A task writes one file for a whole database, \(state.usesSchemas ? "for schemas, or" : "or") for tables and views")
                Button("Back") { state.back() }
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button(state.destination == .file || state.destination == .filePerObject ? "Generate…" : "Generate") { state.generate() }
                    .keyboardShortcut(.defaultAction)
            case .progress:
                if let operation = state.operation, operation.isRunning {
                    Button("Stop") { state.stop() }.disabled(operation.isStopping).help("Stop the scripts; nothing is written")
                    Button("Close") { state.closer.close() }.help("Close this sheet: the scripts go on being written, in Operations")
                } else {
                    if let url = finishedURL {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    private var finishedURL: URL? {
        guard let report = state.operation?.report, !report.wasStopped else { return nil }
        return report.output
    }
}
