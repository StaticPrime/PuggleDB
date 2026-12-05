import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// New Table…, New View… and New Object ▸: a sheet for each kind that shows the SQL it runs under its form and makes
/// the object with its action button (a procedure, function or trigger opens the kind’s template in a console
/// instead). Once an object is made the explorer reads its folder again, and a new table’s structure opens.
@MainActor
enum RelationalNewObjects {
    /// The form being shown, for the self-tests (a `RelationalNewTableForm`, `RelationalSequenceForm`…).
    static var shownForm: AnyObject? { RelationalFormFlow.shown?.form }

    // MARK: Tables and views

    static func newTable(in database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let kind = RelationalStructureKind(connection), let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = RelationalNewTableForm(schema: schema, types: kind.dialect.ddlOptions.columnTypes, capabilities: kind.capabilities)
        form.needsSchema = connection.kind.windowKind != .sqlite
        loadSchemas(into: { form.schemas = $0 }, database: database, connection: connection)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let ref = form.ref(in: database)
            let change = kind.change(form.statements(dialect: kind.dialect, database: database), database: database)
            let state = RelationalChangeState(title: "New Table", message: "", actionTitle: "Create Table", connection: runner, change: change)
            state.onDone = {
                RelationalStructureRefresh.objectsChanged(in: database, on: connection)
                connection.workspace?.openStructure(ref, in: connection)
            }
            return state
        }
        RelationalFormFlow.present("New Table", over: window, flow: flow, form: form, resizable: false) {
            RelationalNewTableView(form: form, flow: flow, syntax: kind.dialect) { form.statements(dialect: kind.dialect, database: database) } script: {
                kind.change($0, database: database).script
            }
        }
    }

    static func newView(in database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let kind = RelationalStructureKind(connection), let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = RelationalNewViewForm(schema: schema)
        form.needsSchema = connection.kind.windowKind != .sqlite
        loadSchemas(into: { form.schemas = $0 }, database: database, connection: connection)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = kind.change([form.statement(dialect: kind.dialect, database: database)], database: database)
            let state = RelationalChangeState(title: "New View", message: "", actionTitle: "Create View", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: database, on: connection) }
            return state
        }
        RelationalFormFlow.present("New View", over: window, flow: flow, form: form, resizable: false) {
            RelationalNewViewView(form: form, flow: flow, syntax: kind.dialect) {
                kind.change([form.statement(dialect: kind.dialect, database: database)], database: database).script
            }
        }
    }

    // MARK: Other kinds

    /// New Object ▸ a kind: its sheet, or its template in a console.
    static func newObject(_ id: String, in database: String, schema: String, table: RelationalObjectRef?, on connection: RelationalOpenConnection,
                          workspace: RelationalWorkspaceModel, over window: NSWindow?) {
        guard let kind = RelationalStructureKind(connection) else { return }
        switch id {
        case "procedure", "function", "trigger":
            guard let text = kind.template(id, schema: table?.schema ?? schema, table: id == "trigger" ? table : nil) else { return }
            workspace.openConsole(in: connection, database: database, script: text)
        case "index", "statistics":
            guard let table, let session = connection.session else { return }
            Task {
                do {
                    let details = try await kind.dialect.catalog.details(of: table, session: session)
                    if id == "index" { newIndex(on: details, kind: kind, connection: connection, over: window) } else {
                        newStatistics(on: details, kind: kind, connection: connection, over: window)
                    }
                } catch {
                    tell("Its columns couldn’t be read", OpenConnection.message(error), over: window)
                }
            }
        case "sequence", "synonym", "type":
            newSchemaObject(id, in: database, schema: schema, kind: kind, connection: connection, over: window)
        default:
            break
        }
    }

    /// New Object ▸ Index… on a table: the index sheet, made at once.
    static func newIndex(on table: RelationalTableDetails, kind: RelationalStructureKind, connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let runner = RelationalConnectionChangeRunner(connection) else { return }
        let ref = table.object.ref
        let taken = Set((table.indexes.map(\.name) + table.constraints.map(\.name)).map { $0.lowercased() })
        let form = RelationalIndexForm(table: ref, columns: table.columns.sorted { $0.position < $1.position }.map(\.name), takenNames: taken,
                                       options: kind.dialect.ddlOptions, capabilities: kind.capabilities, startingWith: nil)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = kind.change(kind.dialect.createIndex(form.draft, on: ref), database: ref.database)
            let state = RelationalChangeState(title: "New Index", message: "", actionTitle: "Create Index", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectChanged(ref, on: connection) }
            return state
        }
        RelationalFormFlow.present("New Index", over: window, flow: flow, form: form) {
            RelationalNewIndexView(form: form, flow: flow, syntax: kind.dialect, tableName: ref.displayName) {
                kind.change(kind.dialect.createIndex($0, on: ref), database: ref.database).script
            }
        }
    }

    /// New Object ▸ Statistics… on a table: the statistics sheet, made at once.
    static func newStatistics(on table: RelationalTableDetails, kind: RelationalStructureKind, connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let runner = RelationalConnectionChangeRunner(connection) else { return }
        let ref = table.object.ref
        let form = RelationalStatisticsForm(table: ref, columns: table.columns.sorted { $0.position < $1.position }.map(\.name),
                                            takenNames: Set(table.indexes.map { $0.name.lowercased() }))
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = kind.change(kind.statisticsStatements(.create(form.draft), on: ref), database: ref.database)
            let state = RelationalChangeState(title: "New Statistics", message: "", actionTitle: "Create Statistics", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectChanged(ref, on: connection) }
            return state
        }
        RelationalFormFlow.present("New Statistics", over: window, flow: flow, form: form) {
            RelationalStatisticsFormView(form: form, flow: flow, syntax: kind.dialect, script: { draft in
                kind.change(kind.statisticsStatements(.create(draft), on: ref), database: ref.database).script
            }, tableName: ref.displayName)
        }
    }

    /// New Object ▸ Sequence…, Synonym… or Type…: the kind’s sheet, made at once.
    static func newSchemaObject(_ id: String, in database: String, schema: String, kind: RelationalStructureKind, connection: RelationalOpenConnection,
                                over window: NSWindow?) {
        guard let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = RelationalSchemaObjectForm(kind: id, schema: schema, types: kind.dialect.ddlOptions.columnTypes)
        loadSchemas(into: { form.schemas = $0 }, database: database, connection: connection)
        let flow = RelationalFormFlow()
        let title = form.title
        flow.makeChange = {
            guard let statements = try? kind.newObjectStatements(form.draft) else { return nil }
            let change = kind.change(statements, database: database)
            let state = RelationalChangeState(title: title, message: "", actionTitle: "Create \(form.kindName)", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: database, on: connection) }
            return state
        }
        RelationalFormFlow.present(title, over: window, flow: flow, form: form) {
            RelationalSchemaObjectView(form: form, flow: flow, syntax: kind.dialect) { draft in
                do {
                    return (kind.change(try kind.newObjectStatements(draft), database: database).script, nil)
                } catch {
                    return ("", OpenConnection.message(error))
                }
            }
        }
    }

    /// Lists a database’s schemas (the system’s left out) for a form’s schema menu.
    private static func loadSchemas(into set: @escaping ([String]) -> Void, database: String, connection: RelationalOpenConnection) {
        guard let session = connection.session, let dialect = connection.dialect else { return }
        Task {
            guard let schemas = try? await dialect.catalog.schemas(in: database, session: session) else { return }
            set(schemas.filter { !$0.isSystem }.map(\.name))
        }
    }
}

// MARK: New Table

/// The New Table sheet’s state: the table’s schema and name, its columns (the ones marked as its primary key become
/// one), and its description.
@Observable
final class RelationalNewTableForm {
    struct Column: Identifiable, Hashable {
        let id = UUID()
        var name: String
        var type: String
        var isNullable: Bool
        var isPrimaryKey: Bool
        var hasIdentity: Bool
    }

    var schema: String
    /// Whether the table goes in a schema chosen here: SQLite's databases have none.
    var needsSchema = true
    var name = ""
    var columns: [Column]
    var comment = ""
    var schemas: [String] = []
    let types: [String]
    let hasIdentityColumns: Bool

    init(schema: String, types: [String], capabilities: RelationalCapabilities) {
        self.schema = schema
        self.types = types
        hasIdentityColumns = capabilities.contains(.identityColumns)
        let integer = types.first { $0 == "int" || $0 == "integer" } ?? types.first ?? "int"
        let text = types.first { $0.hasPrefix("nvarchar(") || $0 == "text" } ?? types.first ?? "nvarchar(100)"
        columns = [Column(name: "ID", type: integer, isNullable: false, isPrimaryKey: true, hasIdentity: capabilities.contains(.identityColumns)),
                   Column(name: "Name", type: text, isNullable: true, isPrimaryKey: false, hasIdentity: false)]
    }

    func ref(in database: String) -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name.trimmingCharacters(in: .whitespaces))
    }

    /// The columns as drafts: a key column can’t be NULL.
    var drafts: [RelationalColumnDraft] {
        columns.map { column in
            var draft = RelationalColumnDraft(name: column.name.trimmingCharacters(in: .whitespaces), type: column.type.trimmingCharacters(in: .whitespaces),
                                              isNullable: column.isNullable && !column.isPrimaryKey)
            if column.hasIdentity { draft.identity = .init(isAlways: true) }
            return draft
        }
    }

    /// CREATE TABLE, then the primary key, as the kind writes them. SQLite adds a key only by making a table again, so
    /// its CREATE TABLE has the key in it.
    func statements(dialect: any RelationalDialect, database: String) -> [String] {
        let ref = ref(in: database)
        let key = columns.filter(\.isPrimaryKey).map { $0.name.trimmingCharacters(in: .whitespaces) }
        if let sqlite = dialect as? SQLiteDialect {
            return sqlite.createTable(ref, columns: drafts, constraints: key.isEmpty ? [] : [RelationalConstraintDraft(kind: .primaryKey, columns: key)],
                                      comment: comment.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var statements = dialect.createTable(ref, columns: drafts, comment: comment.trimmingCharacters(in: .whitespacesAndNewlines))
        if !key.isEmpty {
            statements += dialect.addConstraint(RelationalConstraintDraft(name: "PK_" + ref.name, kind: .primaryKey, columns: key,
                                                                          isClustered: dialect.capabilities.contains(.clusteredIndexes) ? true : nil), to: ref)
        }
        return statements
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the table’s name." }
        if trimmed.count > 128 { return "Names are at most 128 characters long." }
        if needsSchema, schema.isEmpty { return "Choose the schema the table goes in." }
        if columns.isEmpty { return "Add a column." }
        if let column = columns.first(where: { $0.name.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return column.type.isEmpty ? "Enter each column’s name and type." : "Enter each column’s name."
        }
        if columns.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Enter each column’s type." }
        let names = columns.map { $0.name.trimmingCharacters(in: .whitespaces).lowercased() }
        if Set(names).count != names.count { return "Two columns have the same name." }
        if columns.filter(\.hasIdentity).count > 1 { return "A table has at most one identity column." }
        return nil
    }
}

struct RelationalNewTableView: View {
    @Bindable var form: RelationalNewTableForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let statements: () -> [String]
    let script: ([String]) -> String

    var body: some View {
        RelationalFormSheet(title: "New Table", subtitle: "A table with these columns; more can be added in its structure afterwards.", flow: flow,
                            syntax: syntax, problem: form.problem, preview: (sql: form.problem == nil ? script(statements()) : "", action: "Create Table"),
                            width: 640) {
            RelationalSchemaNameFields(schema: $form.schema, name: $form.name, schemas: form.schemas, placeholder: "Table name", showsSchema: form.needsSchema)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Column").frame(width: 150, alignment: .leading)
                    Text("Type").frame(width: 160, alignment: .leading)
                    Text("NULL").frame(width: 40)
                    Text("Key").frame(width: 34)
                    if form.hasIdentityColumns { Text("Identity").frame(width: 56) }
                }
                .font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ForEach($form.columns) { $column in
                    HStack(spacing: 6) {
                        TextField("Name", text: $column.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 150).accessibilityLabel("Column name")
                        HStack(spacing: 2) {
                            TextField("Type", text: $column.type).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Type")
                            Menu {
                                ForEach(form.types, id: \.self) { type in Button(type) { column.type = type } }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .accessibilityLabel("Choose a type")
                        }
                        .frame(width: 160)
                        Toggle("Allows NULL", isOn: $column.isNullable).toggleStyle(.checkbox).labelsHidden().frame(width: 40)
                            .disabled(column.isPrimaryKey)
                        Toggle("Primary key", isOn: $column.isPrimaryKey).toggleStyle(.checkbox).labelsHidden().frame(width: 34)
                        if form.hasIdentityColumns {
                            Toggle("Identity", isOn: $column.hasIdentity).toggleStyle(.checkbox).labelsHidden().frame(width: 56)
                        }
                        IconButton(symbol: "minus.circle", help: "Take out this column", size: 20, iconSize: 11, isDisabled: form.columns.count == 1) {
                            form.columns.removeAll { $0.id == column.id }
                        }
                    }
                }
                Button {
                    form.columns.append(.init(name: "", type: form.types.first { $0.hasPrefix("nvarchar(") } ?? form.types.first ?? "", isNullable: true,
                                              isPrimaryKey: false, hasIdentity: false))
                } label: {
                    Label("Add Column", systemImage: "plus").font(.db(12))
                }
                .buttonStyle(.borderless)
            }
            FieldRow("Description") {
                TextField("What the table holds", text: $form.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Description")
            }
        }
    }
}

/// The schema menu and name field a new object’s sheet starts with.
struct RelationalSchemaNameFields: View {
    @Binding var schema: String
    @Binding var name: String
    let schemas: [String]
    let placeholder: String
    /// Whether the schema can be chosen: SQLite's databases have none.
    var showsSchema = true

    var body: some View {
        if showsSchema {
            FieldRow("Schema") {
                Picker("Schema", selection: $schema) {
                    ForEach(schemas.contains(schema) ? schemas : [schema] + schemas, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Schema")
            }
        }
        FieldRow("Name") {
            TextField(placeholder, text: $name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
        }
    }
}

// MARK: New View

/// The New View sheet’s state.
@Observable
final class RelationalNewViewForm {
    var schema: String
    /// Whether the view goes in a schema chosen here: SQLite's databases have none.
    var needsSchema = true
    var name = ""
    var query = "SELECT\nFROM "
    var schemas: [String] = []

    init(schema: String) {
        self.schema = schema
    }

    /// CREATE VIEW, the query as written.
    func statement(dialect: any RelationalDialect, database: String) -> String {
        let ref = RelationalObjectRef(database: database, schema: schema, name: name.trimmingCharacters(in: .whitespaces))
        var query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        while query.hasSuffix(";") { query.removeLast() }
        return "CREATE VIEW \(dialect.qualifiedName(ref))\nAS\n\(query)"
    }

    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the view’s name." }
        if needsSchema, schema.isEmpty { return "Choose the schema the view goes in." }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !words.hasPrefix("SELECT") && !words.hasPrefix("WITH") { return "Enter the SELECT that gives the view’s rows." }
        if words == "SELECT\nFROM" || words.count < 10 { return "Enter the SELECT that gives the view’s rows." }
        return nil
    }
}

struct RelationalNewViewView: View {
    @Bindable var form: RelationalNewViewForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let script: () -> String

    var body: some View {
        RelationalFormSheet(title: "New View", subtitle: "A view shows the rows its SELECT returns, as if it were a table.", flow: flow, syntax: syntax,
                            problem: form.problem, preview: (sql: form.problem == nil ? script() : "", action: "Create View"), width: 620) {
            RelationalSchemaNameFields(schema: $form.schema, name: $form.name, schemas: form.schemas, placeholder: "View name", showsSchema: form.needsSchema)
            VStack(alignment: .leading, spacing: 4) {
                Text("Its rows").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextEditor(text: $form.query)
                    .font(.code(12))
                    .frame(height: 120)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("The view’s SELECT")
            }
        }
    }
}

// MARK: New Index (from New Object ▸)

struct RelationalNewIndexView: View {
    @Bindable var form: RelationalIndexForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    let tableName: String
    let script: (RelationalIndexDraft) -> String

    var body: some View {
        RelationalFormSheet(title: "New Index", subtitle: "An index on \(tableName), made at once.", flow: flow, syntax: syntax, problem: form.problem,
                            preview: (sql: form.problem == nil ? script(form.draft) : "", action: "Create Index"), width: 620) {
            RelationalIndexFields(form: form)
        }
    }
}

/// An index form’s fields on their own, for the New Index sheet.
struct RelationalIndexFields: View {
    @Bindable var form: RelationalIndexForm

    var body: some View {
        FieldRow("Name", width: 100) {
            TextField("Index name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
        }
        if form.methods.count > 1 {
            FieldRow("Kind", width: 100) {
                Picker("Kind", selection: $form.method) {
                    ForEach(form.methods, id: \.self) { method in Text(method.prefix(1).uppercased() + method.dropFirst()).tag(method) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Kind of index")
            }
        }
        if !form.isClusteredColumnstore {
            FieldRow(form.isColumnstore ? "Columns" : "Keys", width: 100) {
                RelationalOrderedColumns(picked: $form.keys, available: form.columns, allowsDescending: !form.isColumnstore, label: "Keys")
            }
        }
        if !form.isColumnstore {
            if form.capabilities.contains(.includedColumns) {
                FieldRow("Included", width: 100) {
                    RelationalOrderedColumns(picked: $form.included, available: form.columns.filter { name in !form.keys.contains { $0.column == name } },
                                             allowsDescending: false, label: "Included columns")
                }
            }
            FieldRow("", width: 100) {
                Toggle("Unique: no two rows have the same keys", isOn: $form.isUnique).toggleStyle(.checkbox)
            }
            if form.capabilities.contains(.filteredIndexes) {
                FieldRow("Only rows where", width: 100) {
                    TextField("Optional: Status <> N'shipped'", text: $form.predicate).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Filter")
                }
            }
        }
        if form.buildsOnline {
            FieldRow("", width: 100) {
                Toggle("Build it without blocking writes (online)", isOn: $form.isOnline).toggleStyle(.checkbox)
            }
        }
    }
}

// MARK: Sequences, synonyms and types

/// The New Sequence, New Synonym and New Type sheets’ state.
@Observable
final class RelationalSchemaObjectForm {
    /// "sequence", "synonym" or "type".
    let kind: String
    var schema: String
    var name = ""
    var schemas: [String] = []
    // A sequence’s.
    var sequenceType = "bigint"
    var start = "1"
    var increment = "1"
    var minimum = ""
    var maximum = ""
    var cycles = false
    var cache = ""
    // A synonym’s.
    var target = ""
    // A type’s.
    var baseType = "nvarchar(50)"
    var isNullable = true
    let types: [String]

    init(kind: String, schema: String, types: [String]) {
        self.kind = kind
        self.schema = schema
        self.types = types
    }

    var kindName: String {
        switch kind {
        case "sequence": "Sequence"
        case "synonym": "Synonym"
        default: "Type"
        }
    }

    var title: String { "New \(kindName)" }

    var draft: RelationalNewObjectDraft {
        let name = name.trimmingCharacters(in: .whitespaces)
        switch kind {
        case "sequence":
            return .sequence(RelationalSequenceDraft(schema: schema, name: name, type: sequenceType, start: start, increment: increment, minimum: minimum,
                                                     maximum: maximum, cycles: cycles, cache: cache))
        case "synonym":
            return .synonym(RelationalSynonymDraft(schema: schema, name: name, target: target))
        default:
            return .type(RelationalTypeDraft(schema: schema, name: name, baseType: baseType, isNullable: isNullable))
        }
    }
}

struct RelationalSchemaObjectView: View {
    @Bindable var form: RelationalSchemaObjectForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    /// The script a draft makes, or why it can’t be made.
    let script: (RelationalNewObjectDraft) -> (sql: String, problem: String?)

    var body: some View {
        let made = script(form.draft)
        RelationalFormSheet(title: form.title, subtitle: subtitle, flow: flow, syntax: syntax, problem: made.problem,
                            preview: (sql: made.sql, action: "Create \(form.kindName)")) {
            RelationalSchemaNameFields(schema: $form.schema, name: $form.name, schemas: form.schemas, placeholder: "\(form.kindName) name")
            switch form.kind {
            case "sequence":
                FieldRow("Type") {
                    Picker("Type", selection: $form.sequenceType) {
                        ForEach(["tinyint", "smallint", "int", "bigint", "decimal(18, 0)"], id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("Starting at") {
                    HStack(spacing: 8) {
                        TextField("1", text: $form.start).textFieldStyle(.roundedBorder).frame(width: 110).accessibilityLabel("First number")
                        Text("step").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        TextField("1", text: $form.increment).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Step")
                    }
                }
                FieldRow("Between") {
                    HStack(spacing: 8) {
                        TextField("The type’s smallest", text: $form.minimum).textFieldStyle(.roundedBorder).frame(width: 140).accessibilityLabel("Smallest number")
                        Text("and").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        TextField("The type’s largest", text: $form.maximum).textFieldStyle(.roundedBorder).frame(width: 140).accessibilityLabel("Largest number")
                    }
                }
                FieldRow("") {
                    Toggle("Start again from the smallest after the largest", isOn: $form.cycles).toggleStyle(.checkbox)
                }
                FieldRow("Kept ready") {
                    TextField("The server’s choice (0 for none)", text: $form.cache).textFieldStyle(.roundedBorder).frame(width: 220)
                        .accessibilityLabel("Numbers kept ready in memory")
                }
            case "synonym":
                FieldRow("For") {
                    TextField("schema.object, or database.schema.object", text: $form.target).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("The object it names")
                }
            default:
                FieldRow("Based on") {
                    HStack(spacing: 4) {
                        TextField("nvarchar(50)", text: $form.baseType).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Base type")
                        Menu {
                            ForEach(form.types, id: \.self) { type in Button(type) { form.baseType = type } }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Choose a base type")
                    }
                }
                FieldRow("") {
                    Toggle("Allows NULL", isOn: $form.isNullable).toggleStyle(.checkbox)
                }
            }
        }
    }

    private var subtitle: String {
        switch form.kind {
        case "sequence": "A sequence hands out numbers in order (NEXT VALUE FOR), apart from any table."
        case "synonym": "A synonym is another name for an object, maybe in another database."
        default: "A type gives a base type (and whether it allows NULL) a name of its own, for columns and parameters."
        }
    }
}
