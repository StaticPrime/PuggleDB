import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Dump (File ▸ Dump to SQL File…): a database, some of its schemas or some tables written as one SQL script that makes
/// them again: their definitions, their rows (as COPY blocks or INSERTs), and if asked DROPs first and owners and
/// privileges. PostgreSQL's own command-line client can run the script, and so can Restore. The dump runs in the
/// background, in Operations, and can be saved as a task.
@MainActor
enum PostgresDumpSheet {
    @discardableResult
    static func show(scope: PGDumpJob.Scope, connection: PostgresOpenConnection, over window: NSWindow?) -> PostgresDumpState? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = PostgresDumpState(scope: scope, connection: connection, session: session, app: app, closer: closer)
        let host = NSHostingController(rootView: PostgresDumpView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Dump"
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.loadSchemas()
        return state
    }
}

@MainActor
@Observable
final class PostgresDumpState {
    enum ScopeKind: Hashable {
        case database, schemas, tables
    }

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    let app: AppModel
    let closer: SheetCloser
    var database: String
    var scopeKind: ScopeKind
    var chosenSchemas: Set<String>
    /// The tables the dump was asked for, when it was.
    let tables: [PGRelationRef]
    var includesDefinitions = true
    var includesRows = true
    var rowsAsInserts = false
    var includesDrops = false
    var includesOwnersAndPrivileges = false
    var datesTaskFiles = false
    private(set) var schemaNames: [String] = []
    private(set) var problem: String?

    init(scope: PGDumpJob.Scope, connection: PostgresOpenConnection, session: any PostgresSession, app: AppModel, closer: SheetCloser) {
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        switch scope {
        case .database(let database):
            self.database = database
            scopeKind = .database
            chosenSchemas = []
            tables = []
        case .schemas(let database, let schemas):
            self.database = database
            scopeKind = .schemas
            chosenSchemas = Set(schemas)
            tables = []
        case .relations(let refs):
            database = refs.first?.database ?? session.profile.initialDatabase
            scopeKind = .tables
            chosenSchemas = Set(refs.map(\.schema))
            tables = refs
        }
    }

    var databaseNames: [String] {
        (connection.databases ?? []).filter { $0.info?.allowsConnections != false && $0.info?.isTemplate != true }.map(\.name)
    }

    var scope: PGDumpJob.Scope {
        switch scopeKind {
        case .database: .database(database)
        case .schemas: .schemas(database: database, schemaNames.filter(chosenSchemas.contains))
        case .tables: .relations(tables)
        }
    }

    /// "pugshop", "pugshop.public", "orders", "pugshop 3 tables".
    var fileName: String {
        switch scopeKind {
        case .database: return database
        case .schemas:
            let chosen = schemaNames.filter(chosenSchemas.contains)
            return chosen.count == 1 ? "\(database).\(chosen[0])" : database
        case .tables: return tables.count == 1 ? tables[0].name : "\(database) \(tables.count) tables"
        }
    }

    func loadSchemas() {
        let session = session
        let database = database
        Task {
            let schemas = (try? await PostgresCatalog.schemas(in: database, session: session)) ?? []
            schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            if scopeKind == .schemas { chosenSchemas = chosenSchemas.intersection(schemaNames) }
        }
    }

    private func check() -> Bool {
        problem = nil
        if !includesDefinitions, !includesRows {
            problem = "Choose definitions, rows or both to dump."
            return false
        }
        if scopeKind == .schemas, schemaNames.filter(chosenSchemas.contains).isEmpty {
            problem = "Choose at least one schema."
            return false
        }
        return true
    }

    func job(to file: URL) -> PGDumpJob {
        PGDumpJob(scope: scope, includesDefinitions: includesDefinitions, includesRows: includesRows, rowsAsInserts: rowsAsInserts,
                  includesDrops: includesDrops, includesOwnersAndPrivileges: includesOwnersAndPrivileges, file: file)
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
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.start(to: url)
        }
        if let window = closer.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Starts the dump to `file` in Operations and closes the sheet.
    @discardableResult
    func start(to file: URL) -> OperationsModel.Operation? {
        guard check() else { return nil }
        let job = job(to: file)
        let session = session
        let operation = app.operations.start("Dump \(fileName)", detail: "to \(file.lastPathComponent)", symbol: "externaldrive", connections: [connection.id],
                                             unit: .rows) { stop, progress in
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
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            self?.saveAsTask(in: folder)
        }
        if let window = closer.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        guard check() else { return }
        do {
            let location = try TaskLocation(url: folder.appendingPathComponent(fileName + ".sql"), isFolder: false, bookmarksFolder: true)
            let task = PGDumpTask(connectionID: connection.id, scope: scope, includesDefinitions: includesDefinitions, includesRows: includesRows,
                                  rowsAsInserts: rowsAsInserts, includesDrops: includesDrops, includesOwnersAndPrivileges: includesOwnersAndPrivileges,
                                  destination: location, datesFileNames: datesTaskFiles)
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: .postgresDump(task)))
            } else {
                app.tasks.saveNew(.postgresDump(task), suggestedName: "Dump \(fileName)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct PostgresDumpView: View {
    @Bindable var state: PostgresDumpState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Dump to a SQL File").font(.db(15, .bold))
                Text(state.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle("What")
                Picker("What", selection: $state.scopeKind) {
                    Text("The whole database").tag(PostgresDumpState.ScopeKind.database)
                    Text("Some of its schemas").tag(PostgresDumpState.ScopeKind.schemas)
                    if !state.tables.isEmpty {
                        Text(state.tables.count == 1 ? "The table “\(state.tables[0].name)”" : "These \(state.tables.count) tables")
                            .tag(PostgresDumpState.ScopeKind.tables)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                if state.scopeKind != .tables {
                    FieldRow("Database", width: 64) {
                        Picker("Database", selection: $state.database) {
                            ForEach(state.databaseNames, id: \.self) { name in Text(name).tag(name) }
                            if !state.databaseNames.contains(state.database) { Text(state.database).tag(state.database) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .onChange(of: state.database) { _, _ in state.loadSchemas() }
                    }
                }
                if state.scopeKind == .schemas {
                    List(state.schemaNames, id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { state.chosenSchemas.contains(name) },
                                                   set: { on in if on { state.chosenSchemas.insert(name) } else { state.chosenSchemas.remove(name) } }))
                            .toggleStyle(.checkbox)
                            .font(.db(12))
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .frame(height: 120)
                }
                if state.scopeKind == .tables {
                    Text(state.tables.map { "\($0.schema).\($0.name)" }.joined(separator: ", "))
                        .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(3)
                    Text("Their sequences and partitions come with them; foreign keys to tables left out are left out too.")
                        .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                SectionTitle("What It Holds")
                Toggle("Definitions: the statements that make each object", isOn: $state.includesDefinitions)
                Toggle("Rows", isOn: $state.includesRows)
                Toggle("As INSERTs any client can run, rather than faster COPY blocks", isOn: $state.rowsAsInserts)
                    .padding(.leading, 20)
                    .disabled(!state.includesRows)
                Toggle("DROP … IF EXISTS before each object, so it restores over an earlier restore", isOn: $state.includesDrops)
                    .disabled(!state.includesDefinitions)
                Toggle("Owners and privileges (OWNER TO, GRANT and REVOKE)", isOn: $state.includesOwnersAndPrivileges)
                    .disabled(!state.includesDefinitions)
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            VStack(alignment: .leading, spacing: 4) {
                Text("Every table’s rows are read at one moment, so they agree with one another. PostgreSQL’s own command-line client can run the script, and so can Restore.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                Toggle("Saved as a task, each run writes its own file, with the date in its name", isOn: $state.datesTaskFiles)
                    .toggleStyle(.checkbox).font(.db(11.5))
            }
            if let problem = state.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .help("Save this dump to run again from Tasks, now or on a schedule")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Dump…") { state.dump() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}
