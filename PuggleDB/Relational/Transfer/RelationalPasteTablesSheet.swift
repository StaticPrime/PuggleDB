import AppKit
import PuggleDBKit
import SwiftUI

/// SQL tables copied in a SQL window (Table ▸ Copy Table, or dragged out of the explorer), as the pasteboard holds them:
/// the connection they're on, its kind, and their names. Pasting copies their definitions and rows into a schema of any
/// connection of the same kind (SQL Server and Azure SQL Database are one), in any window.
nonisolated struct RelationalTableClipboard: Codable, Equatable {
    static let type = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.relational-tables")

    var connectionID: ConnectionProfile.ID
    var connectionName: String
    /// The kind of window the tables' connection opens in (`DatabaseKind.windowKind`'s raw value): tables paste only
    /// into connections of that kind.
    var kind: String
    var tables: [RelationalObjectRef]

    @MainActor
    init(connection: RelationalOpenConnection, tables: [RelationalObjectRef]) {
        connectionID = connection.id
        connectionName = connection.name
        kind = connection.kind.windowKind.rawValue
        self.tables = tables
    }

    /// "“Orders”", "3 tables".
    var summary: String {
        tables.count == 1 ? "“\(tables[0].name)”" : "\(tables.count.formatted()) tables"
    }

    /// Whether the tables can be pasted into a connection of `kind`.
    func pastes(into kind: DatabaseKind) -> Bool {
        self.kind == kind.windowKind.rawValue
    }

    /// For the pasteboard: this, and the tables' names as text for other apps.
    @MainActor
    var pasteboardItem: NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) { item.setData(data, forType: Self.type) }
        item.setString(tables.map(\.displayName).joined(separator: "\n"), forType: .string)
        return item
    }

    @MainActor
    func write(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.writeObjects([pasteboardItem])
    }

    @MainActor
    static func read(from pasteboard: NSPasteboard = .general) -> RelationalTableClipboard? {
        guard let data = pasteboard.data(forType: type) else { return nil }
        return try? JSONDecoder().decode(RelationalTableClipboard.self, from: data)
    }
}

/// Paste Tables… (and a drop of tables on the explorer): where each copied table goes and under what name, what happens
/// when one is already there, and what comes with the rows: keys, checks and indexes, foreign keys among the tables,
/// identity values. The copy runs in Operations (`RelationalTableCopy`), a table at a time, each in a transaction of its
/// own, with the bulk load where the kind has one; it can be saved as a task.
@MainActor
enum RelationalPasteTablesSheet {
    /// The sheet opened last, while it's there: for the self-tests, which drop tables on the explorer.
    static weak var shown: RelationalPasteTablesState?

    /// Asks how to paste `clipboard` into `schema` of `database` on `target` (either asked on the sheet when nil). Says
    /// why not when the tables' connection isn't connected in any window, or is of another kind.
    @discardableResult
    static func show(_ clipboard: RelationalTableClipboard, into target: RelationalOpenConnection, database: String?, schema: String?,
                     over window: NSWindow?) -> RelationalPasteTablesState? {
        guard let app = target.workspace?.app else { return nil }
        guard clipboard.pastes(into: target.kind) else {
            tell("These tables can’t be pasted into “\(target.name)”.",
                 "Tables copy only between databases of the same kind, and “\(target.name)” is \(target.kind.displayName).", over: window)
            return nil
        }
        guard !target.isReadOnly else {
            tell("“\(target.name)” is read-only.", "PuggleDB never writes to a read-only connection.", over: window)
            return nil
        }
        guard let source = app.openRelationalConnection(clipboard.connectionID), let sourceSession = source.session else {
            tell("“\(clipboard.connectionName)” isn’t connected.", "The tables are copied from it: connect to it, then paste again.", over: window)
            return nil
        }
        guard let targetSession = target.session else { return nil }
        let closer = SheetCloser()
        let state = RelationalPasteTablesState(clipboard: clipboard, source: source, sourceSession: sourceSession, target: target, targetSession: targetSession,
                                               database: database, schema: schema, app: app, closer: closer)
        shown = state
        RelationalTransferSheet.present("Paste Tables", size: nil, over: window, closer: closer, content: RelationalPasteTablesView(state: state))
        state.loadTarget()
        return state
    }

    /// A copy of a table beside it under a new name, with its rows or without (for Duplicate Table…): its columns,
    /// keys, checks and indexes come too. Runs in Operations; nil when the connection isn't connected.
    @discardableResult
    static func duplicate(_ table: RelationalObjectRef, as name: String, withRows: Bool, in connection: RelationalOpenConnection) -> OperationsModel.Operation? {
        guard let session = connection.session, let app = connection.workspace?.app else { return nil }
        let copy = RelationalTableCopy(sources: [table], targetDatabase: table.database, targetSchema: table.schema, renames: [table: name], existing: .append,
                                       createsTables: true, copiesRows: withRows, copiesForeignKeys: false)
        return app.operations.start("Duplicate \(table.name)", detail: "as \(name)", symbol: "plus.square.on.square", connections: [connection.id],
                                    unit: .rows) { stop, progress in
            let report = try await copy.run(from: session, to: session, stop: stop, progress: progress)
            if report.failed > 0, let issue = report.issues.first { throw TransferError("\(issue.location): \(issue.message)") }
            return report
        } finished: { _ in
            RelationalTransferRefresh.objectsChanged(in: table.database, on: connection)
        }
    }
}

@MainActor
@Observable
final class RelationalPasteTablesState {
    /// A table pasted, and the name it's pasted as.
    struct Row: Identifiable {
        let source: RelationalObjectRef
        var name: String
        var id: String { source.database + "." + source.schema + "." + source.name }
    }

    let clipboard: RelationalTableClipboard
    let source: RelationalOpenConnection
    let sourceSession: any RelationalSession
    let target: RelationalOpenConnection
    let targetSession: any RelationalSession
    let app: AppModel
    let closer: SheetCloser
    /// The database pasted into, by its name's scalars: choosing `é` after `e` with U+0301 (two databases to MySQL) is a
    /// change the sheet sees, and lists that database's schemas and tables, though a `String`'s `==` takes the two for one.
    var chosenDatabase: ScalarName
    /// The database pasted into, as written.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    var schema: String
    var rows: [Row]
    var existing: RelationalExistingTablePolicy = .append
    var createsTables = true
    var copiesRows = true
    var copiesIndexes = true
    var copiesForeignKeys = true
    var keepsIdentity = true
    var usesBulkLoad = true
    var batchSize = 10_000
    private(set) var schemaNames: [String] = []
    /// The target schema's objects' names, as listed.
    private(set) var targetTables: Set<String> = []
    private(set) var problem: String?
    @ObservationIgnored private var targetTask: Task<Void, Never>?

    init(clipboard: RelationalTableClipboard, source: RelationalOpenConnection, sourceSession: any RelationalSession, target: RelationalOpenConnection,
         targetSession: any RelationalSession, database: String?, schema: String?, app: AppModel, closer: SheetCloser) {
        self.clipboard = clipboard
        self.source = source
        self.sourceSession = sourceSession
        self.target = target
        self.targetSession = targetSession
        self.app = app
        self.closer = closer
        let first = clipboard.tables.first
        let database = database ?? (source.id == target.id ? first?.database : nil) ?? target.initialDatabase
        let schema = schema ?? first?.schema ?? RelationalTransferChoices.choices(for: target.kind).defaultSchema
        chosenDatabase = ScalarName(database)
        self.schema = schema
        // Pasted beside itself, a table is named as a copy.
        rows = clipboard.tables.map { table in
            let ontoItself = source.id == target.id && table.database.caseInsensitiveCompare(database) == .orderedSame
                && table.schema.caseInsensitiveCompare(schema) == .orderedSame
            return Row(source: table, name: ontoItself ? table.name + "_copy" : table.name)
        }
        usesBulkLoad = targetSession.dialect.capabilities.contains(.bulkLoad)
    }

    var usesSchemas: Bool { targetSession.dialect.capabilities.contains(.schemas) }

    var hasBulkLoad: Bool { targetSession.dialect.capabilities.contains(.bulkLoad) }

    var databaseNames: [String] { RelationalTransferDatabases.names(on: target, keeping: database) }

    var title: String {
        "Paste \(clipboard.summary) from \(clipboard.connectionName)"
    }

    private var trimmedDatabase: String { database.trimmingCharacters(in: .whitespaces) }
    private var trimmedSchema: String { usesSchemas ? schema.trimmingCharacters(in: .whitespaces) : "" }

    /// Lists the target database's schemas, and the target schema's tables.
    func loadTarget() {
        let session = targetSession
        let database = trimmedDatabase
        let schema = trimmedSchema
        let usesSchemas = usesSchemas
        guard !database.isEmpty else { return }
        targetTask?.cancel()
        targetTask = Task {
            let catalog = session.dialect.catalog
            if usesSchemas {
                let schemas = (try? await catalog.schemas(in: database, session: session)) ?? []
                guard !Task.isCancelled else { return }
                schemaNames = schemas.filter { !$0.isSystem }.map(\.name)
            }
            let objects = (try? await catalog.objects(in: schema, database: database, session: session)) ?? []
            guard !Task.isCancelled else { return }
            targetTables = Set(objects.map { $0.ref.name.lowercased() })
        }
    }

    /// Whether a row's name is taken in the target schema.
    func exists(_ row: Row) -> Bool {
        targetTables.contains(row.name.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// A row pasting onto itself: same connection, same database and schema, same name.
    func pastesOntoItself(_ row: Row) -> Bool {
        source.id == target.id && row.source.database.caseInsensitiveCompare(trimmedDatabase) == .orderedSame
            && row.source.schema.caseInsensitiveCompare(trimmedSchema) == .orderedSame
            && row.name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(row.source.name) == .orderedSame
    }

    /// Whether the schema isn't there yet, so it's made first.
    var makesSchema: Bool {
        usesSchemas && !schemaNames.isEmpty && !schemaNames.contains { $0.caseInsensitiveCompare(trimmedSchema) == .orderedSame }
    }

    var renames: [RelationalObjectRef: String] {
        var renames: [RelationalObjectRef: String] = [:]
        for row in rows where row.name.trimmingCharacters(in: .whitespaces) != row.source.name {
            renames[row.source] = row.name.trimmingCharacters(in: .whitespaces)
        }
        return renames
    }

    /// Why it can't be pasted as set up, or nil.
    var setupProblem: String? {
        if target.isReadOnly { return RelationalTransferText.readOnly(target) }
        if trimmedDatabase.isEmpty || (usesSchemas && trimmedSchema.isEmpty) {
            return usesSchemas ? "Choose the database and schema to paste into." : "Choose the database to paste into."
        }
        if let row = rows.first(where: pastesOntoItself) { return "“\(row.name)” would be pasted onto itself. Give it another name." }
        let names = rows.map { $0.name.trimmingCharacters(in: .whitespaces) }
        if names.contains(where: \.isEmpty) { return "Every table needs a name." }
        if Set(names.map { $0.lowercased() }).count != names.count { return "Two tables would get the same name." }
        if !createsTables, !copiesRows { return "Choose to make the tables, copy their rows, or both." }
        return nil
    }

    private func check() -> Bool {
        problem = setupProblem
        return problem == nil
    }

    var copy: RelationalTableCopy {
        RelationalTableCopy(sources: rows.map(\.source), targetDatabase: trimmedDatabase, targetSchema: trimmedSchema, renames: renames, existing: existing,
                            createsTables: createsTables, copiesRows: copiesRows, copiesIndexes: copiesIndexes, copiesForeignKeys: copiesForeignKeys,
                            keepsIdentity: keepsIdentity, usesBulkLoad: usesBulkLoad, batchSize: batchSize)
    }

    var operationTitle: String {
        rows.count == 1 ? "Copy \(rows[0].source.name)" : "Copy \(rows.count.formatted()) tables"
    }

    /// Starts the copy in Operations and closes the sheet, once a production target has confirmed it (by typing, when it
    /// empties or replaces tables). A schema that isn't there yet is made first. Nil when it can't run as set up or
    /// wasn't confirmed.
    @discardableResult
    func paste() async -> OperationsModel.Operation? {
        guard check() else { return nil }
        let risk: RelationalChangeRisk = existing == .append ? .edit : .bulk
        let what = switch existing {
        case .append: "copies \(clipboard.summary) into \(trimmedDatabase)"
        case .truncate: "copies \(clipboard.summary) into \(trimmedDatabase), emptying tables of the same names first"
        case .replace: "copies \(clipboard.summary) into \(trimmedDatabase), dropping and making again tables of the same names"
        }
        guard await RelationalTransferSheet.confirm(risk, on: target, title: "Paste into “\(target.name)”?", message: "This \(what), on a production connection.",
                                                    action: "Paste") else { return nil }
        return run()
    }

    /// Starts the copy as set up, without asking.
    @discardableResult
    func run() -> OperationsModel.Operation? {
        guard check() else { return nil }
        let copy = copy
        let sourceSession = sourceSession
        let targetSession = targetSession
        let target = target
        let createSchema = makesSchema ? targetSession.dialect.createSchema(copy.targetSchema, owner: "") : []
        let place = copy.targetDatabase + (copy.targetSchema.isEmpty ? "" : "." + copy.targetSchema)
        let detail = source.id == target.id ? "into \(place)" : "into \(target.name) · \(place)"
        let title = operationTitle
        let operation = app.operations.start(title, detail: detail, symbol: "doc.on.doc", connections: [source.id, target.id], unit: .rows) { stop, progress in
            if !createSchema.isEmpty {
                try await targetSession.withConnection(to: copy.targetDatabase) { connection in
                    for statement in createSchema { _ = try await connection.execute(statement) }
                }
            }
            return try await copy.run(from: sourceSession, to: targetSession, stop: stop, progress: progress)
        } finished: { report in
            RelationalTransferRefresh.objectsChanged(in: copy.targetDatabase, on: target)
            if report.failed > 0 || !report.issues.isEmpty { TransferReportSheet.show(report, title: title, unit: .rows) }
        }
        closer.close()
        return operation
    }

    /// The task's job for this copy.
    var taskJob: TaskDefinition.Job? {
        guard setupProblem == nil else { return nil }
        let copy = copy
        return .relationalCopy(RelationalCopyTask(sourceConnectionID: source.id, targetConnectionID: target.id, sources: copy.sources,
                                                  targetDatabase: copy.targetDatabase, targetSchema: copy.targetSchema, renames: copy.renames,
                                                  existing: copy.existing, createsTables: copy.createsTables, copiesRows: copy.copiesRows,
                                                  copiesIndexes: copy.copiesIndexes, copiesForeignKeys: copy.copiesForeignKeys,
                                                  keepsIdentity: copy.keepsIdentity, usesBulkLoad: copy.usesBulkLoad, batchSize: copy.batchSize))
    }

    /// Saves the copy as a task: named `taskName`, or asked for a name.
    func saveAsTask(named taskName: String? = nil) {
        guard check(), let job = taskJob else { return }
        let parent = closer.window?.sheetParent
        closer.close()
        if let taskName {
            app.tasks.save(TaskDefinition(name: taskName, job: job))
        } else {
            app.tasks.saveNew(job, suggestedName: operationTitle, over: parent)
        }
    }
}

private struct RelationalPasteTablesView: View {
    @Bindable var state: RelationalPasteTablesState

    /// What the target's kind says about its copies.
    private var choices: RelationalTransferChoices { RelationalTransferChoices.choices(for: state.target.kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(state.title).font(.db(15, .bold))
            VStack(alignment: .leading, spacing: 6) {
                FieldRow("Into", width: 64) {
                    HStack(spacing: 4) {
                        Text(state.target.name).foregroundStyle(Theme.textSecondary)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                            .accessibilityHidden(true)
                        RelationalTransferDatabasePicker(database: $state.database, names: state.databaseNames)
                            .onChange(of: state.chosenDatabase) { _, _ in state.loadTarget() }
                    }
                }
                if state.usesSchemas {
                    FieldRow("Schema", width: 64) {
                        ComboField(text: $state.schema, choices: state.schemaNames, placeholder: "Schema")
                            .frame(width: 240)
                            .onChange(of: state.schema) { _, _ in state.loadTarget() }
                    }
                    if state.makesSchema {
                        RelationalTransferNote("A new schema is made for them.").padding(.leading, 72)
                    }
                }
            }
            .font(.db(12))
            VStack(alignment: .leading, spacing: 4) {
                Text("Tables (click a name to change it)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                List {
                    ForEach($state.rows) { $row in
                        HStack(spacing: 8) {
                            Text(row.source.displayName).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .leading)
                                .lineLimit(1).truncationMode(.middle)
                                .help(RelationalTransferText.fullName(row.source))
                            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                            TextField("Name", text: $row.name).textFieldStyle(.plain).font(.db(12, .medium)).accessibilityLabel("The name \(row.source.name) gets")
                            if state.pastesOntoItself(row) {
                                Label("Itself", systemImage: "exclamationmark.triangle.fill").font(.db(10.5)).foregroundStyle(Theme.danger)
                            } else if state.exists(row) {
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
                    Text("Add the rows to it").tag(RelationalExistingTablePolicy.append)
                    Text("Empty it first, then add the rows").tag(RelationalExistingTablePolicy.truncate)
                    Text("Replace it: drop it and make it again").tag(RelationalExistingTablePolicy.replace)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Make missing tables, with their columns, defaults, \(choices.identityName), keys and checks", isOn: $state.createsTables)
                Toggle("Their indexes too", isOn: $state.copiesIndexes)
                    .padding(.leading, 20)
                    .disabled(!state.createsTables)
                Toggle("Copy the rows", isOn: $state.copiesRows)
                Toggle("Keep \(choices.identityName) values, so foreign keys still line up", isOn: $state.keepsIdentity)
                    .padding(.leading, 20)
                    .disabled(!state.copiesRows)
                Toggle("Copy foreign keys between the tables pasted", isOn: $state.copiesForeignKeys)
                if state.hasBulkLoad {
                    HStack(spacing: 8) {
                        Toggle("Bulk load the rows, fastest", isOn: $state.usesBulkLoad)
                        Picker("Rows at a time", selection: $state.batchSize) {
                            ForEach([1_000, 10_000, 50_000], id: \.self) { size in Text("\(size.formatted()) rows at a time").tag(size) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Rows at a time")
                    }
                    .disabled(!state.copiesRows)
                }
                RelationalTransferNote(choices.copyNote
                    ?? "A view is pasted as a table of its rows. Each table is copied in a transaction of its own, and keys and indexes are made after its rows.")
                    .padding(.leading, 20)
            }
            .toggleStyle(.checkbox)
            .font(.db(12))
            RelationalTransferProblem(text: state.problem)
            HStack {
                Button("Save as Task…") { state.saveAsTask() }
                    .help("Save this copy to run again from Tasks, now or on a schedule")
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Paste") { Task { await state.paste() } }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 600)
    }
}
