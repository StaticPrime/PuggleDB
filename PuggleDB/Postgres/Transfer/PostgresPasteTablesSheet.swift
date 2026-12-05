import AppKit
import PuggleDBKit
import SwiftUI

/// PostgreSQL tables copied in the explorer (Copy Tables, or dragged), as the pasteboard holds them: which connection
/// they're on and their names. Pasting copies their definitions and rows onto a schema of any PostgreSQL connection, in
/// any window.
nonisolated struct PostgresTableClipboard: Codable, Equatable {
    static let type = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.postgres-tables")

    var connectionID: ConnectionProfile.ID
    var connectionName: String
    var tables: [PGRelationRef]

    @MainActor
    init(connection: PostgresOpenConnection, tables: [PGRelationRef]) {
        connectionID = connection.id
        connectionName = connection.name
        self.tables = tables
    }

    /// "“orders”", "3 tables".
    var summary: String {
        tables.count == 1 ? "“\(tables[0].name)”" : "\(tables.count) tables"
    }

    /// For the pasteboard: this, and the tables' names as text for other apps.
    @MainActor
    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) { item.setData(data, forType: Self.type) }
        item.setString(tables.map(\.qualifiedName).joined(separator: "\n"), forType: .string)
        return item
    }

    @MainActor
    func write(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.writeObjects([pasteboardItem])
    }

    /// What the pasteboard holds. Several rows dragged together are an item each: they're read as one, every table of the
    /// first one's connection, each once.
    @MainActor
    static func read(from pasteboard: NSPasteboard = .general) -> PostgresTableClipboard? {
        let all = (pasteboard.pasteboardItems ?? []).compactMap { $0.data(forType: type) }
            .compactMap { try? JSONDecoder().decode(PostgresTableClipboard.self, from: $0) }
        guard var clipboard = all.first else { return nil }
        for other in all.dropFirst() where other.connectionID == clipboard.connectionID {
            for table in other.tables where !clipboard.tables.contains(table) { clipboard.tables.append(table) }
        }
        return clipboard
    }
}

/// Paste Tables: where each copied table goes and under what name, what happens when one is already there, and whether
/// rows and foreign keys come too. The copy runs in the background, in Operations.
@MainActor
enum PostgresPasteTablesSheet {
    /// Asks how to paste `clipboard` onto `schema` of `database` on `target` (either asked on the sheet when nil). Says
    /// why not when the tables' connection isn't connected in any window.
    @discardableResult
    static func show(_ clipboard: PostgresTableClipboard, into target: PostgresOpenConnection, database: String?, schema: String?,
                     over window: NSWindow?) -> PostgresPasteTablesState? {
        guard let app = target.workspace?.app else { return nil }
        guard let source = app.openPostgresConnection(clipboard.connectionID), let sourceSession = source.session else {
            tell("“\(clipboard.connectionName)” isn’t connected.", "The tables are copied from it: connect to it, then paste again.", over: window)
            return nil
        }
        guard let targetSession = target.session else { return nil }
        let closer = SheetCloser()
        let state = PostgresPasteTablesState(clipboard: clipboard, source: source, sourceSession: sourceSession, target: target, targetSession: targetSession,
                                             database: database, schema: schema, app: app, closer: closer)
        let host = NSHostingController(rootView: PostgresPasteTablesView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Paste Tables"
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.loadTarget()
        return state
    }

    /// Duplicate Table: a copy of a table beside it, under a new name, with its rows or without.
    static func duplicate(_ table: PGRelationRef, in connection: PostgresOpenConnection, over window: NSWindow?) {
        guard let session = connection.session, let app = connection.workspace?.app else { return }
        // By the names' scalars, as PostgreSQL tells `é` and `e` with U+0301 apart.
        let existing = Set((connection.database(table.database)?.schema(table.schema)?.relations ?? []).map { ScalarName($0.ref.name) })
        var name = table.name + "_copy"
        var number = 2
        while existing.contains(ScalarName(name)) {
            name = "\(table.name)_copy_\(number)"
            number += 1
        }
        let alert = NSAlert()
        alert.messageText = "Duplicate “\(table.name)”"
        alert.informativeText = "A new table in \(table.schema) with its columns, defaults, constraints, indexes and comments."
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 30, width: 280, height: 24)
        let rows = NSButton(checkboxWithTitle: "With its rows", target: nil, action: nil)
        rows.state = .on
        rows.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        accessory.addSubview(field)
        accessory.addSubview(rows)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Duplicate")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !newName.isEmpty, !ScalarName.same(newName, table.name) else { return }
            guard !existing.contains(ScalarName(newName)) else {
                tell("There’s already a table named “\(newName)”.", "Choose another name for the copy.", over: window)
                return
            }
            duplicate(table, as: newName, withRows: rows.state == .on, in: connection, session: session, app: app)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    @discardableResult
    static func duplicate(_ table: PGRelationRef, as name: String, withRows: Bool, in connection: PostgresOpenConnection, session: any PostgresSession,
                          app: AppModel) -> OperationsModel.Operation {
        let copy = PGTableCopy(sources: [table], targetDatabase: table.database, targetSchema: table.schema, renames: [table: name], existing: .append,
                               createsTables: true, copiesRows: withRows, copiesForeignKeys: false)
        return app.operations.start("Duplicate \(table.name)", detail: "as \(name)", symbol: "plus.square.on.square", connections: [connection.id],
                                    unit: .rows) { stop, progress in
            let report = try await copy.run(from: session, to: session, stop: stop, progress: progress)
            if report.failed > 0, let issue = report.issues.first { throw TransferError("\(issue.location): \(issue.message)") }
            return report
        } finished: { _ in
            PostgresTransferRefresh.schema(table.schema, of: table.database, on: connection)
        }
    }
}

@MainActor
@Observable
final class PostgresPasteTablesState {
    struct Row: Identifiable {
        let source: PGRelationRef
        var name: String
        var id: String { source.database + "." + source.qualifiedName }
    }

    let clipboard: PostgresTableClipboard
    let source: PostgresOpenConnection
    let sourceSession: any PostgresSession
    let target: PostgresOpenConnection
    let targetSession: any PostgresSession
    let app: AppModel
    let closer: SheetCloser
    /// The database pasted into, by its name's scalars: choosing `é` after `e` with U+0301 is a change the sheet sees,
    /// and lists that database's schemas and tables, though a `String`'s `==` takes the two for one.
    var chosenDatabase: ScalarName
    /// The database pasted into, as written.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    var schema: String
    var rows: [Row]
    var existing: PGExistingTablePolicy = .append
    var createsTables = true
    var copiesRows = true
    var copiesForeignKeys = true
    private(set) var schemaNames: [String] = []
    /// The target schema's tables, by their names' scalars.
    private(set) var targetTables: Set<ScalarName> = []
    private(set) var problem: String?

    init(clipboard: PostgresTableClipboard, source: PostgresOpenConnection, sourceSession: any PostgresSession, target: PostgresOpenConnection,
         targetSession: any PostgresSession, database: String?, schema: String?, app: AppModel, closer: SheetCloser) {
        self.clipboard = clipboard
        self.source = source
        self.sourceSession = sourceSession
        self.target = target
        self.targetSession = targetSession
        self.app = app
        self.closer = closer
        let first = clipboard.tables.first
        let database = database ?? (source.id == target.id ? first?.database : nil) ?? targetSession.profile.initialDatabase
        let schema = schema ?? first?.schema ?? "public"
        chosenDatabase = ScalarName(database)
        self.schema = schema
        // Pasted beside itself, a table is named as a copy.
        rows = clipboard.tables.map { table in
            let ontoItself = source.id == target.id && ScalarName.same(table.database, database) && ScalarName.same(table.schema, schema)
            return Row(source: table, name: ontoItself ? table.name + "_copy" : table.name)
        }
    }

    var databaseNames: [String] {
        (target.databases ?? []).filter { $0.info?.allowsConnections != false && $0.info?.isTemplate != true }.map(\.name)
    }

    var title: String {
        "Paste \(clipboard.summary) from \(clipboard.connectionName)"
    }

    /// Lists the target database's schemas, and the target schema's tables.
    func loadTarget() {
        let session = targetSession
        let database = database.trimmingCharacters(in: .whitespaces)
        let schema = schema.trimmingCharacters(in: .whitespaces)
        guard !database.isEmpty else { return }
        Task {
            let schemas = (try? await PostgresCatalog.schemas(in: database, session: session)) ?? []
            schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            let relations = (try? await PostgresCatalog.relations(in: schema, database: database, session: session)) ?? []
            targetTables = Set(relations.map { ScalarName($0.ref.name) })
        }
    }

    /// A row pasting onto itself: same connection, same database and schema, same name.
    func pastesOntoItself(_ row: Row) -> Bool {
        source.id == target.id && ScalarName.same(row.source.database, database.trimmingCharacters(in: .whitespaces))
            && ScalarName.same(row.source.schema, schema.trimmingCharacters(in: .whitespaces))
            && ScalarName.same(row.name.trimmingCharacters(in: .whitespaces), row.source.name)
    }

    var renames: [PGRelationRef: String] {
        var renames: [PGRelationRef: String] = [:]
        for row in rows where !ScalarName.same(row.name.trimmingCharacters(in: .whitespaces), row.source.name) {
            renames[row.source] = row.name.trimmingCharacters(in: .whitespaces)
        }
        return renames
    }

    private func check() -> Bool {
        problem = nil
        if target.isReadOnly {
            problem = "“\(target.name)” is read-only: PuggleDB never writes to a read-only connection."
            return false
        }
        if database.trimmingCharacters(in: .whitespaces).isEmpty || schema.trimmingCharacters(in: .whitespaces).isEmpty {
            problem = "Choose the database and schema to paste into."
            return false
        }
        if let row = rows.first(where: pastesOntoItself) {
            problem = "“\(row.name)” would be pasted onto itself. Give it another name."
            return false
        }
        let names = rows.map { $0.name.trimmingCharacters(in: .whitespaces) }
        if names.contains(where: \.isEmpty) {
            problem = "Every table needs a name."
            return false
        }
        if names.uniqueByScalars().count != names.count {
            problem = "Two tables would get the same name."
            return false
        }
        if !createsTables, !copiesRows {
            problem = "Choose to make the tables, copy their rows, or both."
            return false
        }
        return true
    }

    var copy: PGTableCopy {
        PGTableCopy(sources: rows.map(\.source), targetDatabase: database.trimmingCharacters(in: .whitespaces),
                    targetSchema: schema.trimmingCharacters(in: .whitespaces), renames: renames, existing: existing, createsTables: createsTables,
                    copiesRows: copiesRows, copiesForeignKeys: copiesForeignKeys)
    }

    /// Starts the copy in Operations and closes the sheet. A schema that isn't there yet is made first.
    @discardableResult
    func paste() -> OperationsModel.Operation? {
        guard check() else { return nil }
        let copy = copy
        let sourceSession = sourceSession
        let targetSession = targetSession
        let target = target
        let makesSchema = !schemaNames.isEmpty && !schemaNames.containsByScalars(copy.targetSchema)
        let place = "\(copy.targetDatabase).\(PostgresSQL.quoteIdentifier(copy.targetSchema))"
        let detail = source.id == target.id ? "into \(place)" : "into \(target.name) · \(place)"
        let title = rows.count == 1 ? "Copy \(rows[0].source.name)" : "Copy \(rows.count) tables"
        let operation = app.operations.start(title, detail: detail, symbol: "doc.on.doc", connections: [source.id, target.id], unit: .rows) { stop, progress in
            if makesSchema {
                _ = try await targetSession.execute("CREATE SCHEMA IF NOT EXISTS " + PostgresSQL.quoteIdentifier(copy.targetSchema), in: copy.targetDatabase)
            }
            return try await copy.run(from: sourceSession, to: targetSession, stop: stop, progress: progress)
        } finished: { report in
            PostgresTransferRefresh.schema(copy.targetSchema, of: copy.targetDatabase, on: target)
            if report.failed > 0 { TransferReportSheet.show(report, title: title, unit: .rows) }
        }
        closer.close()
        return operation
    }

    func saveAsTask() {
        guard check() else { return }
        let copy = copy
        let task = PGCopyTask(sourceConnectionID: source.id, targetConnectionID: target.id, sources: copy.sources, targetDatabase: copy.targetDatabase,
                              targetSchema: copy.targetSchema, renames: copy.renames, existing: existing, createsTables: createsTables,
                              copiesRows: copiesRows, copiesForeignKeys: copiesForeignKeys)
        let parent = closer.window?.sheetParent
        closer.close()
        app.tasks.saveNew(.postgresCopy(task), suggestedName: rows.count == 1 ? "Copy \(rows[0].source.name)" : "Copy \(rows.count) tables", over: parent)
    }
}

private struct PostgresPasteTablesView: View {
    @Bindable var state: PostgresPasteTablesState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.title).font(.db(15, .bold))
            VStack(alignment: .leading, spacing: 6) {
                FieldRow("Into", width: 64) {
                    HStack(spacing: 4) {
                        Text(state.target.name).foregroundStyle(Theme.textSecondary)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                        Picker("Database", selection: $state.chosenDatabase) {
                            ForEach(state.databaseNames.map(ScalarName.init), id: \.self) { name in Text(name.text).tag(name) }
                            if !state.databaseNames.containsByScalars(state.database) { Text(state.database).tag(state.chosenDatabase) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .onChange(of: state.chosenDatabase) { _, _ in state.loadTarget() }
                    }
                }
                FieldRow("Schema", width: 64) {
                    ComboField(text: $state.schema, choices: state.schemaNames, placeholder: "Schema")
                        .frame(width: 240)
                        .onChange(of: state.schema) { _, _ in state.loadTarget() }
                }
                if !state.schemaNames.isEmpty, !state.schemaNames.containsByScalars(state.schema.trimmingCharacters(in: .whitespaces)),
                   !state.schema.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("A new schema is made for them.").font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.leading, 72)
                }
            }
            .font(.db(12))
            VStack(alignment: .leading, spacing: 4) {
                Text("Tables (click a name to change it)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                List {
                    ForEach($state.rows) { $row in
                        HStack(spacing: 8) {
                            Text(row.source.qualifiedName).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .leading)
                                .lineLimit(1).truncationMode(.middle)
                                .help("\(row.source.database).\(row.source.qualifiedName)")
                            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                            TextField("Name", text: $row.name).textFieldStyle(.plain).font(.db(12, .medium))
                            if state.pastesOntoItself(row) {
                                Label("Itself", systemImage: "exclamationmark.triangle.fill").font(.db(10.5)).foregroundStyle(Theme.danger)
                            } else if state.targetTables.contains(ScalarName(row.name.trimmingCharacters(in: .whitespaces))) {
                                Text("exists").font(.db(10.5)).foregroundStyle(Theme.warning)
                            } else {
                                Text("new").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(minHeight: 90, maxHeight: 200)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("When a table is already there").font(.db(12, .semibold))
                Picker("Existing", selection: $state.existing) {
                    Text("Add the rows to it").tag(PGExistingTablePolicy.append)
                    Text("Empty it first, then add the rows").tag(PGExistingTablePolicy.truncate)
                    Text("Replace it: drop it and make it again").tag(PGExistingTablePolicy.replace)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Make missing tables, with their columns, defaults, constraints, indexes and comments", isOn: $state.createsTables)
                Toggle("Copy the rows", isOn: $state.copiesRows)
                Toggle("Copy foreign keys between the tables pasted", isOn: $state.copiesForeignKeys)
                Text("A view is pasted as a table of its rows. Each table is copied in a transaction of its own.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.leading, 20)
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            if let problem = state.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .help("Save this copy to run again from Tasks, now or on a schedule")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Paste") { state.paste() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 580)
    }
}
