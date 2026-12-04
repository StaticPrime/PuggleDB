import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Dump to SQL File… in a MySQL window: a database, several databases or chosen tables written as one SQL script that
/// makes them again (`MySQLDatabaseDump`): each table's definition and its rows as multi-row INSERTs, then functions and
/// procedures, views, triggers and events, every table's rows read from one consistent snapshot. Its options are MySQL's
/// own: which kinds of object it holds, definitions and rows, DROP … IF EXISTS first, CREATE DATABASE and USE, and
/// whether definers are kept. It runs in Operations, and Run SQL File… restores it on any MySQL or Amazon Aurora MySQL
/// server. Saved as a task it runs as the shared dump task, which keeps every option but leaving out views, functions,
/// procedures or events.
@MainActor
enum MySQLDatabaseDumpSheet {
    @discardableResult
    static func show(scope: RelationalDumpScope, connection: RelationalOpenConnection, over window: NSWindow?) -> MySQLDatabaseDumpState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = MySQLDatabaseDumpState(scope: scope, connection: connection, session: session, app: app, closer: closer)
        RelationalTransferSheet.present("Dump to SQL File", size: nil, over: window, closer: closer, content: MySQLDatabaseDumpView(state: state))
        return state
    }
}

/// What the MySQL dump sheet is set to.
@MainActor
@Observable
final class MySQLDatabaseDumpState {
    enum ScopeKind: Hashable {
        case database, databases, tables
    }

    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let app: AppModel
    let closer: SheetCloser
    var database: String
    var scopeKind: ScopeKind
    /// The databases a dump of several holds, by their names' scalars: MySQL keeps `é` and `e` with U+0301 as two.
    var chosenDatabases: Set<ScalarName>
    /// The tables (and views) the dump was asked for, when it was.
    let tables: [RelationalObjectRef]
    var options = MySQLDatabaseDumpOptions()
    var datesTaskFiles = false
    private(set) var problem: String?

    init(scope: RelationalDumpScope, connection: RelationalOpenConnection, session: any RelationalSession, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        switch scope {
        case .database(let database):
            self.database = database
            scopeKind = .database
            chosenDatabases = [ScalarName(database)]
            tables = []
        case .schemas(let database, let names):
            self.database = database
            scopeKind = .databases
            chosenDatabases = Set((names.isEmpty ? [database] : names).map(ScalarName.init))
            tables = []
        case .objects(let refs):
            let database = refs.first?.database ?? connection.initialDatabase
            self.database = database
            scopeKind = .tables
            chosenDatabases = [ScalarName(database)]
            tables = refs
        }
    }

    /// The server's databases a dump can hold (the system's left out), with the one chosen kept.
    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    /// The databases a dump of several holds, in the server's order.
    var databasesChosen: [String] {
        databaseNames.filter { chosenDatabases.contains(ScalarName($0)) }
            + chosenDatabases.map(\.text).filter { !databaseNames.containsByScalars($0) }.sorted()
    }

    var scope: RelationalDumpScope {
        switch scopeKind {
        case .database: .database(database)
        case .databases: .schemas(database: databasesChosen.first ?? database, databasesChosen)
        case .tables: .objects(tables)
        }
    }

    /// "pugshop", "pugshop and 2 more", "orders", "pugshop 3 tables".
    var fileName: String {
        switch scopeKind {
        case .database: database
        case .databases: databasesChosen.count > 1 ? "\(databasesChosen[0]) and \((databasesChosen.count - 1).formatted()) more" : databasesChosen.first ?? database
        case .tables: tables.count == 1 ? tables[0].name : "\(database) \(tables.count) tables"
        }
    }

    /// Whether the dump holds definitions.
    var includesDefinitions: Bool {
        get { options.data != .dataOnly }
        set { options.data = newValue ? (includesRows ? .schemaAndData : .none) : .dataOnly }
    }

    /// Whether it holds rows.
    var includesRows: Bool {
        get { options.data != .none }
        set { options.data = newValue ? (includesDefinitions ? .schemaAndData : .dataOnly) : .none }
    }

    /// Whether it starts each database with CREATE DATABASE and USE: always for several databases.
    var createsDatabase: Bool {
        get { scopeKind == .databases || options.createsDatabase }
        set { options.createsDatabase = newValue }
    }

    /// Whether functions, procedures and events can be in it: only a whole database's (or several) dump holds them.
    var holdsRoutinesAndEvents: Bool { scopeKind != .tables }

    /// What keeping definers, or leaving them out, means for the account that restores the script.
    var definersNote: String {
        guard options.keepsDefiners else { return "Left out, whoever restores the script becomes the definer of its views, routines, triggers and events." }
        return "Restoring then needs SET_ANY_DEFINER (SET_USER_ID before MySQL 8.2\(connection.isAurora ? ", as on Aurora MySQL 3" : "")) when a definer "
            + "isn’t the account restoring it, and every definer must be on that server."
    }

    /// Whether a task can run it: a task's dump always holds views, functions, procedures and events.
    var canSaveAsTask: Bool {
        options.includesViews && (!holdsRoutinesAndEvents || (options.includesRoutines && options.includesEvents))
    }

    /// The options the dump runs with, CREATE DATABASE and USE always on for several databases.
    var runOptions: MySQLDatabaseDumpOptions {
        var options = options
        options.createsDatabase = createsDatabase
        return options
    }

    /// The options a task keeps of a MySQL dump (the shared dump task's, which MySQL's dump reads back): rows and
    /// definitions, drops, CREATE DATABASE and USE, triggers, definers and rows per INSERT.
    static func taskOptions(_ options: MySQLDatabaseDumpOptions) -> RelationalScriptOptions {
        RelationalScriptOptions(includeUse: options.createsDatabase, checkExistence: options.dropsExisting, includeTriggers: options.includesTriggers,
                                includeOwner: options.keepsDefiners, data: options.data, rowsPerInsert: options.rowsPerInsert)
    }

    private func check() -> Bool {
        problem = nil
        if !includesDefinitions, !includesRows {
            problem = "Choose definitions, rows or both."
            return false
        }
        if scopeKind == .databases, databasesChosen.isEmpty {
            problem = "Choose at least one database."
            return false
        }
        if scopeKind == .database, database.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Choose the database to dump."
            return false
        }
        return true
    }

    func job(to file: URL) -> MySQLDatabaseDump {
        MySQLDatabaseDump(scope: scope, options: runOptions, file: file)
    }

    /// Asks where, then starts the dump.
    func dump() {
        guard check() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName + ".sql"
        panel.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText]
        panel.allowsOtherFileTypes = true
        panel.canCreateDirectories = true
        panel.prompt = "Dump"
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] url in self?.start(to: url) }
    }

    /// Starts the dump to `file` in Operations and closes the sheet.
    @discardableResult
    func start(to file: URL) -> OperationsModel.Operation? {
        guard check() else { return nil }
        let job = job(to: file)
        let session = session
        let operation = app.operations.start("Dump \(fileName)", detail: "to \(file.lastPathComponent)", symbol: "externaldrive", connections: [connection.id],
                                             unit: .objects) { stop, progress in
            try await job.run(session: session, stop: stop, progress: progress)
        }
        closer.close()
        return operation
    }

    func saveAsTask() {
        guard check(), canSaveAsTask else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the task writes \(fileName).sql to."
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] folder in self?.saveAsTask(in: folder) }
    }

    /// The task's job for a dump written in `folder`; nil when it can't be saved as set up.
    func taskJob(in folder: URL) throws -> TaskDefinition.Job? {
        guard check() else { return nil }
        guard canSaveAsTask else {
            problem = "A saved dump always holds views, functions, procedures and events. Include them to save it as a task."
            return nil
        }
        let location = try TaskLocation(url: folder.appendingPathComponent(fileName + ".sql"), isFolder: false, bookmarksFolder: true)
        return .relationalDump(RelationalDumpTask(connectionID: connection.id, scope: scope, options: Self.taskOptions(runOptions), destination: location,
                                                  datesFileNames: datesTaskFiles))
    }

    /// Saves the dump as a task writing in `folder`: named `taskName`, or asked for a name.
    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        do {
            guard let job = try taskJob(in: folder) else { return }
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: job))
            } else {
                app.tasks.saveNew(job, suggestedName: "Dump \(fileName)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct MySQLDatabaseDumpView: View {
    @Bindable var state: MySQLDatabaseDumpState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Dump to a SQL File").font(.db(15, .bold))
                Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            what
            holds
            restoring
            VStack(alignment: .leading, spacing: 4) {
                RelationalTransferNote("Every table’s rows are read from one consistent snapshot (START TRANSACTION WITH CONSISTENT SNAPSHOT), so they’re as they were at one moment, and no table is locked. Run SQL File… restores the script on any MySQL or Amazon Aurora MySQL server.")
                Toggle("Saved as a task, each run writes its own file, with the date in its name", isOn: $state.datesTaskFiles)
                    .toggleStyle(.checkbox).font(.db(11.5))
            }
            RelationalTransferProblem(text: state.problem)
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .disabled(!state.canSaveAsTask)
                    .help(state.canSaveAsTask ? "Save this dump to run again from Tasks, now or on a schedule"
                          : "A saved dump always holds views, functions, procedures and events: include them to save it as a task")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Dump…") { state.dump() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 600)
    }

    private var what: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("What")
            Picker("What", selection: $state.scopeKind) {
                Text("A database").tag(MySQLDatabaseDumpState.ScopeKind.database)
                Text("Several databases").tag(MySQLDatabaseDumpState.ScopeKind.databases)
                if !state.tables.isEmpty {
                    Text(state.tables.count == 1 ? "The table “\(state.tables[0].name)”" : "These \(state.tables.count.formatted()) tables")
                        .tag(MySQLDatabaseDumpState.ScopeKind.tables)
                }
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            switch state.scopeKind {
            case .database:
                FieldRow("Database", width: 64) {
                    RelationalTransferDatabasePicker(database: $state.database, names: state.databaseNames)
                }
            case .databases:
                List(state.databaseNames.map(ScalarName.init), id: \.self) { name in
                    Toggle(name.text, isOn: Binding(get: { state.chosenDatabases.contains(name) },
                                                    set: { on in if on { state.chosenDatabases.insert(name) } else { state.chosenDatabases.remove(name) } }))
                        .toggleStyle(.checkbox)
                        .font(.db(12))
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 110)
                .accessibilityLabel("Databases to dump")
            case .tables:
                Text(state.tables.map(\.name).joined(separator: ", "))
                    .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(3)
                RelationalTransferNote("Their keys, indexes and triggers come with them; foreign keys to tables left out are left out too.")
            }
        }
    }

    private var holds: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionTitle("What It Holds")
            Toggle("Definitions: the statements that make each object", isOn: $state.includesDefinitions)
            Toggle("Rows, as INSERT statements of many rows each", isOn: $state.includesRows)
            HStack(spacing: 6) {
                Text("Rows in each INSERT").foregroundStyle(Theme.textSecondary)
                Picker("Rows in each INSERT", selection: $state.options.rowsPerInsert) {
                    ForEach([100, 500, 1000], id: \.self) { count in Text(count.formatted()).tag(count) }
                }
                .labelsHidden()
                .fixedSize()
            }
            .padding(.leading, 20)
            .disabled(!state.includesRows)
            HStack(spacing: 16) {
                Toggle("Views", isOn: $state.options.includesViews)
                Toggle("Functions and procedures", isOn: $state.options.includesRoutines)
                    .disabled(!state.holdsRoutinesAndEvents)
                Toggle("Triggers", isOn: $state.options.includesTriggers)
                Toggle("Events", isOn: $state.options.includesEvents)
                    .disabled(!state.holdsRoutinesAndEvents)
            }
            .padding(.top, 2)
            .disabled(!state.includesDefinitions)
            .help(state.holdsRoutinesAndEvents ? "" : "A dump of chosen tables holds their triggers, not functions, procedures or events")
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }

    private var restoring: some View {
        VStack(alignment: .leading, spacing: 5) {
            SectionTitle("Restoring It")
            Toggle("Drop each object first (DROP … IF EXISTS), so the script restores over what’s there", isOn: $state.options.dropsExisting)
                .disabled(!state.includesDefinitions)
            Toggle("Start with CREATE DATABASE and USE, so it restores into a database of its own name", isOn: $state.createsDatabase)
                .disabled(state.scopeKind == .databases)
            Toggle("Keep each object’s DEFINER", isOn: $state.options.keepsDefiners)
                .disabled(!state.includesDefinitions)
            RelationalTransferNote(state.definersNote)
                .padding(.leading, 20)
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }
}
