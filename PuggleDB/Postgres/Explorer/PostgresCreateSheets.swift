import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// New Table…, New Schema… and New Database…: a form, the SQL it makes shown under it as it's filled in, and Create.
@MainActor
enum PostgresCreateSheets {
    /// New Table… in a schema: its columns in a grid. `done` gets the new table.
    static func newTable(in schema: String, database: String, connection: PostgresOpenConnection, over window: NSWindow?,
                         done: @escaping (PGRelationRef) -> Void) {
        let existing = Set(connection.database(database)?.schema(schema)?.relations?.map { ScalarName($0.ref.name) } ?? [])
        let form = PostgresNewTableForm(database: database, schema: schema, existing: existing)
        let flow = PostgresFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let relation = form.relation
            let state = PostgresChangeState(title: "Create the table “\(relation.name)”", message: "", actionTitle: "Create Table", connection: connection,
                                            change: PostgresChange(statements: form.statements, database: database))
            state.onDone = { done(relation) }
            return state
        }
        PostgresFormFlow.present("New Table", over: window, flow: flow, form: form) {
            PostgresNewTableView(form: form, flow: flow)
        }
        Task { form.typeChoices = await PostgresColumnTypes.load(in: schema, database: database, connection: connection) }
    }

    /// New Schema… in a database. `done` gets the new schema's name.
    static func newSchema(in database: String, connection: PostgresOpenConnection, over window: NSWindow?, done: @escaping (String) -> Void) {
        let existing = Set(connection.database(database)?.schemas?.map { ScalarName($0.name) } ?? [])
        let form = PostgresNewSchemaForm(database: database, user: connection.session?.user ?? "", existing: existing)
        let flow = PostgresFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.trimmedName
            let state = PostgresChangeState(title: "Create the schema “\(name)”", message: "", actionTitle: "Create Schema", connection: connection,
                                            change: PostgresChange(statements: form.statements, database: database))
            state.onDone = { done(name) }
            return state
        }
        PostgresFormFlow.present("New Schema", over: window, flow: flow, form: form) {
            PostgresNewSchemaView(form: form, flow: flow)
        }
        Task { form.owners = await PostgresColumnTypes.owners(connection: connection, database: database) }
    }

    /// New Database… on a server. It runs on its own, outside a transaction, in the connection's own database.
    /// `done` gets the new database's name.
    static func newDatabase(connection: PostgresOpenConnection, over window: NSWindow?, done: @escaping (String) -> Void) {
        let databases = connection.databases?.compactMap(\.info) ?? []
        let form = PostgresNewDatabaseForm(user: connection.session?.user ?? "", databases: databases)
        let flow = PostgresFormFlow()
        let home = connection.profile.initialDatabase
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.trimmedName
            let state = PostgresChangeState(title: "Create the database “\(name)”", message: "", actionTitle: "Create Database", connection: connection,
                                            change: PostgresChange(statements: form.statements, mode: .eachOnItsOwn, database: home))
            state.onDone = { done(name) }
            return state
        }
        PostgresFormFlow.present("New Database", over: window, flow: flow, form: form) {
            PostgresNewDatabaseView(form: form, flow: flow)
        }
        Task {
            form.owners = await PostgresColumnTypes.owners(connection: connection, database: home)
            if let session = connection.session, let all = try? await session.databases() {
                form.setDatabases(all)
            }
        }
    }
}

// MARK: - New Table

@Observable
final class PostgresNewTableForm {
    struct Row: Identifiable {
        let id = UUID()
        var column: PostgresChangeSQL.Column
    }

    let database: String
    let schema: String
    /// The names already taken in the schema, scalar by scalar: one that differs only in how an accent is written is
    /// another name to PostgreSQL.
    let existing: Set<ScalarName>
    var name = ""
    var comment = ""
    var rows = [Row(column: .init(name: "id", type: "bigint", identity: .always, isPrimaryKey: true)), Row(column: .init(name: "", type: "text"))]
    var typeChoices = PostgresColumnTypes.common

    init(database: String, schema: String, existing: Set<ScalarName>) {
        self.database = database
        self.schema = schema
        self.existing = existing
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    var relation: PGRelationRef { PGRelationRef(database: database, schema: schema, name: trimmedName) }

    /// The rows that make columns: a row without a name is left out.
    var columns: [PostgresChangeSQL.Column] {
        rows.map(\.column).filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var problem: String? {
        if let problem = PostgresChangeSQL.problem(withName: name, what: "table") { return problem }
        if existing.contains(ScalarName(trimmedName)) { return "\(schema) already has something named “\(trimmedName)”." }
        let columns = columns
        if columns.isEmpty { return "Give the table a column." }
        // Scalar by scalar: two columns whose names differ only in how an accent is written are two columns to PostgreSQL.
        var seen: Set<ScalarName> = []
        for column in columns {
            let name = column.name.trimmingCharacters(in: .whitespaces)
            if !seen.insert(ScalarName(name)).inserted { return "Two columns are named “\(name)”." }
            if let problem = column.problem { return problem }
        }
        return nil
    }

    var statements: [String] { PostgresChangeSQL.createTable(relation, columns: columns, comment: comment) }

    /// The SQL as the preview shows it, as far as it can be written.
    var preview: String {
        guard !trimmedName.isEmpty else { return "-- Name the table to see its SQL." }
        return PostgresChange(statements: statements, database: database).script
    }
}

private struct PostgresNewTableView: View {
    @Bindable var form: PostgresNewTableForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "New Table", subtitle: "In the schema \(form.schema) of \(form.database).", flow: flow, problem: form.problem,
                          preview: (form.preview, "Create Table"), width: 780) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    FieldRow("Name", width: 64) {
                        TextField("pets", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    }
                    FieldRow("Comment", width: 64) {
                        TextField("What it holds", text: $form.comment).textFieldStyle(.roundedBorder)
                    }
                }
                HStack {
                    SectionTitle("Columns")
                    Spacer()
                    Button {
                        form.rows.append(.init(column: .init(name: "", type: "text")))
                    } label: {
                        Label("Add Column", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                }
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            header("Name")
                            header("Type")
                            header("Primary Key").gridColumnAlignment(.center)
                            header("Not Null").gridColumnAlignment(.center)
                            header("Default")
                            header("Identity")
                            Color.clear.frame(width: 22, height: 1)
                        }
                        ForEach($form.rows) { $row in
                            GridRow {
                                TextField("column", text: $row.column.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 140)
                                ComboField(text: $row.column.type, choices: form.typeChoices, placeholder: "text").font(.code(12)).frame(width: 150)
                                Toggle("Primary key", isOn: $row.column.isPrimaryKey).labelsHidden().toggleStyle(.checkbox)
                                Toggle("Not null", isOn: Binding(get: { row.column.isNotNull || row.column.isPrimaryKey || row.column.identity != .none },
                                                                 set: { row.column.isNotNull = $0 }))
                                    .labelsHidden().toggleStyle(.checkbox)
                                    .disabled(row.column.isPrimaryKey || row.column.identity != .none)
                                TextField("None", text: $row.column.defaultExpression).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 120)
                                    .disabled(row.column.identity != .none)
                                Picker("Identity", selection: $row.column.identity) {
                                    ForEach(PostgresChangeSQL.Column.Identity.allCases, id: \.self) { identity in Text(identity.title).tag(identity) }
                                }
                                .labelsHidden()
                                .frame(width: 110)
                                IconButton(symbol: "minus.circle", help: "Remove this column", size: 22, isDisabled: form.rows.count < 2) {
                                    form.rows.removeAll { $0.id == row.id }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: min(CGFloat(form.rows.count) * 30 + 30, 220))
                Text("A default is an SQL expression: 0, 'text', now(). An identity numbers the rows by itself.")
                    .font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .font(.db(12))
        }
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
    }
}

// MARK: - New Schema

@Observable
final class PostgresNewSchemaForm {
    let database: String
    /// The role the session signed in as: the owner unless another is chosen.
    let user: String
    /// The database's schemas, scalar by scalar.
    let existing: Set<ScalarName>
    var name = ""
    var owner: String
    var owners: [String] = []
    var comment = ""

    init(database: String, user: String, existing: Set<ScalarName>) {
        self.database = database
        self.user = user
        self.existing = existing
        owner = user
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var problem: String? {
        if let problem = PostgresChangeSQL.problem(withName: name, what: "schema") { return problem }
        if existing.contains(ScalarName(trimmedName)) { return "\(database) already has a schema named “\(trimmedName)”." }
        if trimmedName.hasPrefix("pg_") { return "Names starting with pg_ are PostgreSQL’s own." }
        return nil
    }

    var statements: [String] {
        let owner = owner.trimmingCharacters(in: .whitespaces)
        var statements = [PostgresChangeSQL.createSchema(trimmedName, owner: owner == user ? "" : owner)]
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statements.append(PostgresChangeSQL.commentOnSchema(trimmedName, comment))
        }
        return statements
    }

    var preview: String {
        trimmedName.isEmpty ? "-- Name the schema to see its SQL." : PostgresChange(statements: statements, database: database).script
    }
}

private struct PostgresNewSchemaView: View {
    @Bindable var form: PostgresNewSchemaForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "New Schema", subtitle: "In the database \(form.database).", flow: flow, problem: form.problem,
                          preview: (form.preview, "Create Schema")) {
            VStack(alignment: .leading, spacing: 10) {
                FieldRow("Name", width: 70) {
                    TextField("reports", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12))
                }
                FieldRow("Owner", width: 70) {
                    ComboField(text: $form.owner, choices: form.owners, placeholder: form.user)
                }
                FieldRow("Comment", width: 70) {
                    TextField("What it’s for", text: $form.comment).textFieldStyle(.roundedBorder)
                }
            }
            .font(.db(12))
        }
    }
}

// MARK: - New Database

@Observable
final class PostgresNewDatabaseForm {
    static let encodings = ["UTF8", "SQL_ASCII", "LATIN1", "LATIN9", "WIN1252", "EUC_JP", "EUC_KR", "EUC_CN", "KOI8R"]

    let user: String
    var name = ""
    var owner: String
    var owners: [String] = []
    var encoding = "UTF8"
    var template = "template1"
    var comment = ""
    private(set) var databases: [PGDatabase]

    init(user: String, databases: [PGDatabase]) {
        self.user = user
        self.databases = databases
        owner = user
    }

    /// Every database on the server, the template ones included (the explorer may hide them).
    func setDatabases(_ all: [PGDatabase]) {
        databases = all
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// The databases a new one can be copied from: the templates first. Names are told apart scalar by scalar, as
    /// PostgreSQL tells them apart: two that differ only in how an accent is written are two databases.
    var templates: [String] {
        let marked = databases.filter(\.isTemplate).map(\.name)
        return (["template1", "template0"] + marked).uniqueByScalars()
    }

    var problem: String? {
        if let problem = PostgresChangeSQL.problem(withName: name, what: "database") { return problem }
        if databases.contains(where: { ScalarName.same($0.name, trimmedName) }) { return "The server already has a database named “\(trimmedName)”." }
        if template != "template0", let source = databases.first(where: { ScalarName.same($0.name, template) }), !encoding.isEmpty,
           source.encoding.uppercased() != encoding.uppercased() {
            return "\(template) is in \(source.encoding): a database in \(encoding) is copied from template0."
        }
        return nil
    }

    var statements: [String] {
        let owner = owner.trimmingCharacters(in: .whitespaces)
        var statements = [PostgresChangeSQL.createDatabase(trimmedName, owner: owner == user ? "" : owner, encoding: encoding,
                                                           template: template == "template1" ? "" : template)]
        if !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            statements.append(PostgresChangeSQL.commentOnDatabase(trimmedName, comment))
        }
        return statements
    }

    var preview: String {
        trimmedName.isEmpty ? "-- Name the database to see its SQL." : PostgresChange(statements: statements, mode: .eachOnItsOwn, database: "").script
    }
}

private struct PostgresNewDatabaseView: View {
    @Bindable var form: PostgresNewDatabaseForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "New Database", subtitle: "CREATE DATABASE runs on its own, outside a transaction.", flow: flow,
                          problem: form.problem, preview: (form.preview, "Create Database")) {
            VStack(alignment: .leading, spacing: 10) {
                FieldRow("Name", width: 80) {
                    TextField("pugshop", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12))
                }
                FieldRow("Owner", width: 80) {
                    ComboField(text: $form.owner, choices: form.owners, placeholder: form.user)
                }
                FieldRow("Encoding", width: 80) {
                    ComboField(text: $form.encoding, choices: PostgresNewDatabaseForm.encodings, placeholder: "UTF8").frame(width: 200)
                }
                FieldRow("Template", width: 80) {
                    Picker("Template", selection: $form.template.scalarName) {
                        ForEach(form.templates, id: \.scalarName) { Text($0).tag($0.scalarName) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("", width: 80) {
                    Text("template1 brings whatever was added to it; template0 is PostgreSQL’s untouched one, for another encoding.")
                        .font(.db(10.5)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
                FieldRow("Comment", width: 80) {
                    TextField("What it’s for", text: $form.comment).textFieldStyle(.roundedBorder)
                }
            }
            .font(.db(12))
        }
    }
}
