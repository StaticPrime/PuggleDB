import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Dump to SQL File… (File menu): a database, some of its schemas or some tables written as one SQL script that makes
/// them again, in dependency order, with their rows as multi-row INSERTs when asked: what moves a database between
/// servers, restored by Run SQL File… on any server of the kind (for SQL Server: SQL Server, Azure SQL Database or
/// Managed Instance). It runs `RelationalDumpJob` (the kind's scripting) in Operations, and can be saved as a task.
@MainActor
enum RelationalDumpSheet {
    @discardableResult
    static func show(scope: RelationalDumpScope, connection: RelationalOpenConnection, over window: NSWindow?) -> RelationalDumpState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        guard session.dialect is any RelationalScripting else {
            tell("PuggleDB can’t script \(connection.kind.displayName) databases yet.", "Export the tables’ rows instead.", over: window)
            return nil
        }
        let closer = SheetCloser()
        let state = RelationalDumpState(scope: scope, connection: connection, session: session, app: app, closer: closer)
        RelationalTransferSheet.present("Dump to SQL File", size: nil, over: window, closer: closer, content: RelationalDumpView(state: state))
        state.loadSchemas()
        return state
    }
}

@MainActor
@Observable
final class RelationalDumpState {
    enum ScopeKind: Hashable {
        case database, schemas, tables
    }

    let connection: RelationalOpenConnection
    let session: any RelationalSession
    let app: AppModel
    let closer: SheetCloser
    /// The database chosen, by its name's scalars: choosing `é` after `e` with U+0301 (two databases where a binary
    /// collation tells them apart) is a change the sheet sees, and lists that database's schemas, though a `String`'s
    /// `==` takes the two for one.
    var chosenDatabase: ScalarName
    /// The database chosen, as written.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    var scopeKind: ScopeKind
    /// The schemas chosen, by their names' scalars: `é` and `e` with U+0301 are two schemas.
    var chosenSchemas: Set<ScalarName>
    /// The tables the dump was asked for, when it was.
    let tables: [RelationalObjectRef]
    var options: RelationalScriptOptions
    var datesTaskFiles = false
    private(set) var schemaNames: [String] = []
    private(set) var problem: String?

    init(scope: RelationalDumpScope, connection: RelationalOpenConnection, session: any RelationalSession, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        options = RelationalScriptOptions(includeUse: false, checkExistence: false, includeExtendedProperties: true, includePermissions: false,
                                          includeIndexes: true, includeTriggers: true, data: .schemaAndData)
        switch scope {
        case .database(let database):
            chosenDatabase = ScalarName(database)
            scopeKind = .database
            chosenSchemas = []
            tables = []
        case .schemas(let database, let schemas):
            chosenDatabase = ScalarName(database)
            scopeKind = .schemas
            chosenSchemas = Set(schemas.map(ScalarName.init))
            tables = []
        case .objects(let refs):
            chosenDatabase = ScalarName(refs.first?.database ?? connection.initialDatabase)
            scopeKind = .tables
            chosenSchemas = Set(refs.map { ScalarName($0.schema) })
            tables = refs
        }
    }

    var usesSchemas: Bool { session.dialect.capabilities.contains(.schemas) }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: connection, keeping: database) }

    /// The schemas listed that are chosen, in the list's order.
    var chosenSchemaNames: [String] { schemaNames.filter { chosenSchemas.contains(ScalarName($0)) } }

    var scope: RelationalDumpScope {
        switch scopeKind {
        case .database: .database(database)
        case .schemas: .schemas(database: database, chosenSchemaNames)
        case .tables: .objects(tables)
        }
    }

    /// "pugshop", "pugshop.sales", "Orders", "pugshop 3 tables".
    var fileName: String {
        switch scopeKind {
        case .database: return database
        case .schemas:
            let chosen = chosenSchemaNames
            return chosen.count == 1 ? "\(database).\(chosen[0])" : database
        case .tables: return tables.count == 1 ? tables[0].name : "\(database) \(tables.count) tables"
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

    func loadSchemas() {
        let session = session
        let database = database
        guard usesSchemas else { return }
        Task {
            let schemas = (try? await session.dialect.catalog.schemas(in: database, session: session)) ?? []
            schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            if scopeKind == .schemas { chosenSchemas = chosenSchemas.intersection(schemaNames.map(ScalarName.init)) }
        }
    }

    private func check() -> Bool {
        problem = nil
        if scopeKind == .schemas, chosenSchemaNames.isEmpty {
            problem = "Choose at least one schema."
            return false
        }
        if database.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Choose the database to dump."
            return false
        }
        return true
    }

    func job(to file: URL) -> RelationalDumpJob {
        RelationalDumpJob(scope: scope, options: options, file: file)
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
        guard check() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose the folder the task writes \(fileName).sql to."
        RelationalTransferSheet.run(panel, over: closer.window) { [weak self] folder in self?.saveAsTask(in: folder) }
    }

    /// The task's job for a dump written in `folder`.
    func taskJob(in folder: URL) throws -> TaskDefinition.Job? {
        guard check() else { return nil }
        let location = try TaskLocation(url: folder.appendingPathComponent(fileName + ".sql"), isFolder: false, bookmarksFolder: true)
        return .relationalDump(RelationalDumpTask(connectionID: connection.id, scope: scope, options: options, destination: location, datesFileNames: datesTaskFiles))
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

private struct RelationalDumpView: View {
    @Bindable var state: RelationalDumpState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Dump to a SQL File").font(.db(15, .bold))
                Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle("What")
                Picker("What", selection: $state.scopeKind) {
                    Text("The whole database").tag(RelationalDumpState.ScopeKind.database)
                    if state.usesSchemas {
                        Text("Some of its schemas").tag(RelationalDumpState.ScopeKind.schemas)
                    }
                    if !state.tables.isEmpty {
                        Text(state.tables.count == 1 ? "The table “\(state.tables[0].name)”" : "These \(state.tables.count.formatted()) tables")
                            .tag(RelationalDumpState.ScopeKind.tables)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                if state.scopeKind != .tables {
                    FieldRow("Database", width: 64) {
                        RelationalTransferDatabasePicker(database: $state.database, names: state.databaseNames)
                            .onChange(of: state.chosenDatabase) { _, _ in state.loadSchemas() }
                    }
                }
                if state.scopeKind == .schemas {
                    List(state.schemaNames.map(ScalarName.init), id: \.self) { name in
                        Toggle(name.text, isOn: Binding(get: { state.chosenSchemas.contains(name) },
                                                        set: { on in if on { state.chosenSchemas.insert(name) } else { state.chosenSchemas.remove(name) } }))
                            .toggleStyle(.checkbox)
                            .font(.db(12))
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(height: 120)
                }
                if state.scopeKind == .tables {
                    Text(state.tables.map(\.displayName).joined(separator: ", "))
                        .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(3)
                    RelationalTransferNote(RelationalSheetWords.dumpedTablesNote(state.session.dialect))
                }
            }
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
                Toggle("Make each object only when it isn’t there, so the script runs again", isOn: $state.options.checkExistence)
                    .disabled(!state.includesDefinitions)
                if RelationalSheetWords.haveIndexesAndTriggers(state.session.dialect) {
                    Toggle("Indexes and triggers", isOn: Binding(get: { state.options.includeIndexes && state.options.includeTriggers },
                                                                 set: { on in
                                                                     state.options.includeIndexes = on
                                                                     state.options.includeTriggers = on
                                                                 }))
                        .disabled(!state.includesDefinitions)
                }
                Toggle("Comments (extended properties)", isOn: $state.options.includeExtendedProperties)
                    .disabled(!state.includesDefinitions)
                Toggle("Permissions and owners", isOn: Binding(get: { state.options.includePermissions && state.options.includeOwner },
                                                               set: { on in
                                                                   state.options.includePermissions = on
                                                                   state.options.includeOwner = on
                                                               }))
                    .disabled(!state.includesDefinitions)
                if RelationalSheetWords.dumpsStartWithUse(state.session.dialect) {
                    Toggle("Start with USE, naming the database", isOn: $state.options.includeUse)
                }
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            VStack(alignment: .leading, spacing: 4) {
                RelationalTransferNote("Objects come in the order they need one another: what’s used before what uses it, foreign keys after every table’s rows. Run SQL File… restores the script on any server of the kind.")
                Toggle("Saved as a task, each run writes its own file, with the date in its name", isOn: $state.datesTaskFiles)
                    .toggleStyle(.checkbox).font(.db(11.5))
            }
            RelationalTransferProblem(text: state.problem)
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .help("Save this dump to run again from Tasks, now or on a schedule")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Dump…") { state.dump() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 580)
    }
}
