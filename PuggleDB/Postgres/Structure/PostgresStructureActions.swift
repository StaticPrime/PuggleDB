import AppKit
import PuggleDBKit
import SwiftUI

/// The changes a table's structure can have, each shown as SQL before it runs: Add Column…, Edit Column…, Drop
/// Column, Add Index…, Drop Index, Add Foreign Key…, Add Check and Unique Constraints…, Drop Constraint and Drop
/// Trigger. The structure tab and the explorer's menus both use them; `done` gets a sentence saying what was done.
@MainActor
enum PostgresStructureActions {
    typealias Done = (String) -> Void

    // MARK: Columns

    static func addColumn(to details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?, done: @escaping Done) {
        let form = PostgresColumnForm(details: details, original: nil)
        showColumnForm(form, connection: connection, over: window, done: done)
    }

    static func editColumn(_ column: PGColumnInfo, of details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?,
                           done: @escaping Done) {
        let form = PostgresColumnForm(details: details, original: column)
        showColumnForm(form, connection: connection, over: window, done: done)
    }

    private static func showColumnForm(_ form: PostgresColumnForm, connection: PostgresOpenConnection, over window: NSWindow?, done: @escaping Done) {
        let flow = PostgresFormFlow()
        let relation = form.relation
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.name.trimmingCharacters(in: .whitespaces)
            let state = PostgresChangeState(
                title: form.original.map { "Change the column “\($0.name)”" } ?? "Add the column “\(name)”",
                message: "In \(relation.qualifiedName), on \(connection.name).",
                actionTitle: form.original == nil ? "Add Column" : "Change Column", connection: connection,
                change: PostgresChange(statements: form.statements(), database: relation.database), warning: form.warning)
            state.onDone = { done(form.original == nil ? "The column “\(name)” was added." : "The column “\(name)” was changed.") }
            return state
        }
        PostgresFormFlow.present(form.original == nil ? "Add Column" : "Edit Column", over: window, flow: flow, form: form) {
            PostgresColumnFormView(form: form, flow: flow)
        }
        Task {
            form.typeChoices = await PostgresColumnTypes.load(in: relation.schema, database: relation.database, connection: connection)
        }
    }

    static func dropColumn(_ column: PGColumnInfo, of details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?,
                           done: @escaping Done) {
        let relation = details.relation.ref
        let state = PostgresChangeState(
            title: "Drop the column “\(column.name)”?",
            message: "Its values are deleted from every row of \(relation.qualifiedName), and the indexes and constraints that use it go too. This can’t be undone.",
            actionTitle: "Drop Column", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop what depends on it too (CASCADE)",
                                           help: "Views that use the column, and foreign keys that point at it, are dropped with it.", isOn: false)]
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.dropColumn(column.name, from: relation, cascade: options["cascade"] == true)],
                           database: relation.database)
        }
        state.onDone = { done("The column “\(column.name)” was dropped.") }
        state.present(over: window)
    }

    // MARK: Indexes

    static func addIndex(to details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?, startingWith column: String? = nil,
                         done: @escaping Done) {
        let form = PostgresIndexForm(details: details, column: column)
        let flow = PostgresFormFlow()
        let relation = details.relation.ref
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let state = PostgresChangeState(
                title: "Create the index" + (form.trimmedName.isEmpty ? "" : " “\(form.trimmedName)”"),
                message: "On \(relation.qualifiedName), on \(connection.name)." + (form.concurrently ? "" : " Writes to the table wait while it’s built."),
                actionTitle: "Create Index", connection: connection, change: form.change())
            state.onDone = { done(form.trimmedName.isEmpty ? "The index was created." : "The index “\(form.trimmedName)” was created.") }
            return state
        }
        PostgresFormFlow.present("Add Index", over: window, flow: flow, form: form) {
            PostgresIndexFormView(form: form, flow: flow)
        }
    }

    static func dropIndex(_ index: PGIndex, of details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?,
                          done: @escaping Done) {
        let relation = details.relation.ref
        if let constraint = index.constraint {
            tell("The index “\(index.name)” belongs to the constraint “\(constraint)”.",
                 "It’s made and dropped with the constraint: drop the constraint instead.", over: window)
            return
        }
        let state = PostgresChangeState(
            title: "Drop the index “\(index.name)”?",
            message: "Queries that use it will read the table another way, which may be slower. It can be made again.",
            actionTitle: "Drop Index", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "concurrently", title: "Without locking the table (CONCURRENTLY)",
                                           help: "Reads and writes go on while it’s dropped; it runs outside a transaction.", isOn: false)]
        ) { options in
            let concurrently = options["concurrently"] == true
            return PostgresChange(statements: [PostgresChangeSQL.dropIndex(index.name, on: relation, concurrently: concurrently, cascade: false)],
                                  mode: concurrently ? .eachOnItsOwn : .together, database: relation.database)
        }
        state.onDone = { done("The index “\(index.name)” was dropped.") }
        state.present(over: window)
    }

    // MARK: Constraints

    static func addForeignKey(to details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?, startingWith column: String? = nil,
                              done: @escaping Done) {
        let form = PostgresForeignKeyForm(details: details, connection: connection, column: column)
        let flow = PostgresFormFlow()
        let relation = details.relation.ref
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let state = PostgresChangeState(
                title: "Add a foreign key to \(relation.name)",
                message: "Every row’s values must then be in \(form.target?.qualifiedName ?? "the other table"); the rows already there are checked now.",
                actionTitle: "Add Foreign Key", connection: connection,
                change: PostgresChange(statements: [form.statement()], database: relation.database))
            state.onDone = { done("The foreign key was added.") }
            return state
        }
        PostgresFormFlow.present("Add Foreign Key", over: window, flow: flow, form: form) {
            PostgresForeignKeyFormView(form: form, flow: flow)
        }
        Task { await form.loadTargets() }
    }

    static func addConstraint(_ kind: PostgresConstraintForm.Kind, to details: PGTableDetails, connection: PostgresOpenConnection,
                              over window: NSWindow?, done: @escaping Done) {
        let form = PostgresConstraintForm(details: details, kind: kind)
        let flow = PostgresFormFlow()
        let relation = details.relation.ref
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let state = PostgresChangeState(
                title: kind == .check ? "Add a check constraint to \(relation.name)" : "Add a unique constraint to \(relation.name)",
                message: kind == .check ? "Every row must then pass the check; the rows already there are checked now."
                    : "No two rows may then have the same values in these columns; the rows already there are checked now.",
                actionTitle: kind == .check ? "Add Check" : "Add Unique Constraint", connection: connection,
                change: PostgresChange(statements: [form.statement()], database: relation.database))
            state.onDone = { done("The constraint was added.") }
            return state
        }
        PostgresFormFlow.present(kind == .check ? "Add Check Constraint" : "Add Unique Constraint", over: window, flow: flow, form: form) {
            PostgresConstraintFormView(form: form, flow: flow)
        }
    }

    static func dropConstraint(_ constraint: PGConstraint, of details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?,
                               done: @escaping Done) {
        let relation = details.relation.ref
        let what = switch constraint.kind {
        case .primaryKey: "Rows are no longer kept unique by it, and its index goes too."
        case .unique: "Rows are no longer kept unique by it, and its index goes too."
        case .foreignKey: "Rows no longer have to point at rows that exist."
        default: "Rows are no longer checked against it."
        }
        let referenced = (constraint.kind == .primaryKey || constraint.kind == .unique) && !details.referencedBy.isEmpty
        let state = PostgresChangeState(
            title: "Drop the constraint “\(constraint.name)”?",
            message: what + " It can be added again, if the rows still allow it.",
            actionTitle: "Drop Constraint", isDestructive: true, connection: connection,
            options: [PostgresChangeOption(id: "cascade", title: "Drop what depends on it too (CASCADE)",
                                           help: "Foreign keys in other tables that point at this key are dropped with it.", isOn: false)],
            warning: referenced ? "Foreign keys in other tables point at \(relation.name): the key they use can only go with CASCADE." : nil
        ) { options in
            PostgresChange(statements: [PostgresChangeSQL.dropConstraint(constraint.name, on: relation, cascade: options["cascade"] == true)],
                           database: relation.database)
        }
        state.onDone = { done("The constraint “\(constraint.name)” was dropped.") }
        state.present(over: window)
    }

    // MARK: Triggers

    static func dropTrigger(_ trigger: PGTrigger, of details: PGTableDetails, connection: PostgresOpenConnection, over window: NSWindow?,
                            done: @escaping Done) {
        let relation = details.relation.ref
        let state = PostgresChangeState(
            title: "Drop the trigger “\(trigger.name)”?",
            message: "\(trigger.function)() no longer runs when rows of \(relation.qualifiedName) change. The function itself stays.",
            actionTitle: "Drop Trigger", isDestructive: true, connection: connection,
            change: PostgresChange(statements: [PostgresChangeSQL.dropTrigger(trigger.name, on: relation, cascade: false)], database: relation.database))
        state.onDone = { done("The trigger “\(trigger.name)” was dropped.") }
        state.present(over: window)
    }
}

// MARK: - Add Column and Edit Column

/// Add Column… and Edit Column…: name, type, NOT NULL, default, identity (when adding) and comment.
@Observable
final class PostgresColumnForm {
    let details: PGTableDetails
    /// The column being edited; nil when adding one.
    let original: PGColumnInfo?
    /// The name as it's typed. It's held by its scalars (`typedName`), so retyping it only in how an accent is written is
    /// a change the sheet sees at once: what it says of the change, and whether it can be saved.
    var name: String {
        get { typedName.text }
        set { typedName = ScalarName(newValue) }
    }
    var type: String
    var isNotNull: Bool
    var defaultExpression: String
    var identity: PostgresChangeSQL.Column.Identity = .none
    var comment: String
    var typeChoices = PostgresColumnTypes.common
    /// The name, by its scalars: one written the other way isn't equal to it, so setting it is a change Observation
    /// passes on rather than one it takes for none.
    private var typedName: ScalarName

    init(details: PGTableDetails, original: PGColumnInfo?) {
        self.details = details
        self.original = original
        typedName = ScalarName(original?.name ?? "")
        type = original?.type.name ?? "text"
        isNotNull = original.map { !$0.isNullable } ?? false
        defaultExpression = original?.defaultExpression ?? ""
        comment = original?.comment ?? ""
    }

    var relation: PGRelationRef { details.relation.ref }

    /// An identity or generated column's values come from its sequence or its expression, so it takes no default.
    var valuesComeFromElsewhere: Bool {
        identity != .none || original.map { $0.identity != .none || $0.generatedExpression != nil } == true
    }

    var column: PostgresChangeSQL.Column {
        PostgresChangeSQL.Column(name: name, type: type, isNotNull: isNotNull, defaultExpression: defaultExpression, identity: identity, comment: comment)
    }

    func statements() -> [String] {
        guard let original else { return PostgresChangeSQL.addColumn(column, to: relation) }
        var edit = PostgresChangeSQL.ColumnEdit(original)
        edit.name = name
        edit.type = type
        edit.isNullable = !isNotNull
        edit.defaultExpression = defaultExpression
        edit.comment = comment
        return PostgresChangeSQL.alterColumn(original, to: edit, on: relation)
    }

    var problem: String? {
        // A name the column has already is one it can have. Names are told apart scalar by scalar, as PostgreSQL does:
        // another column's name written the other way is free.
        if !Self.isName(name, of: original) {
            if let problem = PostgresChangeSQL.problem(withName: name, what: "column") { return problem }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if !Self.isName(trimmed, of: original), details.columns.contains(where: { ScalarName.same($0.name, trimmed) }) {
                return "\(relation.name) already has a column named “\(trimmed)”."
            }
        }
        if type.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the column a type." }
        if original == nil { return column.problem }
        return statements().isEmpty ? "Nothing has been changed yet." : nil
    }

    /// Whether `name` is the column's own name, scalar by scalar (never, when adding one).
    private static func isName(_ name: String, of column: PGColumnInfo?) -> Bool {
        column.map { ScalarName.same(name, $0.name) } ?? false
    }

    /// What's worth knowing before the change runs.
    var warning: String? {
        if let original {
            if type.trimmingCharacters(in: .whitespaces) != original.type.name {
                return "Each value is converted to the new type. If one can’t be, the server refuses the change and nothing is changed."
            }
            if isNotNull, original.isNullable { return "If a row has no value in it, the server refuses the change." }
            return nil
        }
        if isNotNull, defaultExpression.trimmingCharacters(in: .whitespaces).isEmpty, identity == .none, details.relation.estimatedRows != 0 {
            return "A NOT NULL column needs a default for the rows already in the table: without one, the server refuses it unless the table is empty."
        }
        return nil
    }
}

private struct PostgresColumnFormView: View {
    @Bindable var form: PostgresColumnForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: form.original.map { "Edit Column “\($0.name)”" } ?? "Add Column",
                          subtitle: "In \(form.relation.qualifiedName).", flow: flow, problem: form.problem) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    label("Name")
                    TextField("column_name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12))
                }
                GridRow {
                    label("Type")
                    ComboField(text: $form.type, choices: form.typeChoices, placeholder: "text").font(.code(12))
                }
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Toggle("Not null: every row must have a value", isOn: $form.isNotNull)
                        .toggleStyle(.checkbox)
                        .disabled(form.identity != .none || form.original?.isPrimaryKey == true)
                }
                GridRow {
                    label("Default")
                    TextField("None", text: $form.defaultExpression, prompt: Text("An SQL expression: 0, 'text', now()"))
                        .textFieldStyle(.roundedBorder).font(.code(12))
                        .disabled(form.valuesComeFromElsewhere)
                }
                if form.original == nil {
                    GridRow {
                        label("Identity")
                        Picker("Identity", selection: $form.identity) {
                            ForEach(PostgresChangeSQL.Column.Identity.allCases, id: \.self) { identity in Text(identity.title).tag(identity) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        .help("Numbers the rows by itself: Always refuses values you give it, By Default takes them")
                    }
                }
                GridRow {
                    label("Comment")
                    TextField("What it holds", text: $form.comment).textFieldStyle(.roundedBorder)
                }
            }
            .font(.db(12))
            if let original = form.original {
                if let expression = original.generatedExpression {
                    note("It’s generated from \(expression): its values are worked out from other columns.")
                } else if original.identity != .none {
                    note("It’s an identity column: its values come from its own sequence.")
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
    }

    private func note(_ text: String) -> some View {
        Label(text, systemImage: "info.circle").font(.db(11)).foregroundStyle(Theme.textSecondary)
    }
}

// MARK: - Add Index

/// Add Index…: the columns (or expressions) in order, the method, unique, a partial index's condition, and
/// CONCURRENTLY.
@Observable
final class PostgresIndexForm {
    struct Key: Identifiable {
        let id = UUID()
        var text: String
        var isDescending = false
    }

    static let methods = ["btree", "hash", "gin", "gist", "brin", "spgist"]

    let details: PGTableDetails
    var name = ""
    var keys: [Key]
    var method = "btree"
    var isUnique = false
    var usesCondition = false
    var condition = ""
    var concurrently = false

    init(details: PGTableDetails, column: String?) {
        self.details = details
        keys = [Key(text: column ?? "")]
    }

    var relation: PGRelationRef { details.relation.ref }
    var columnNames: [String] { details.columns.map(\.name) }
    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var filledKeys: [Key] { keys.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty } }

    /// The name the server would give it: the table's, its columns', then "idx".
    var suggestedName: String {
        let parts = [relation.name] + filledKeys.map { key in
            let text = key.text.trimmingCharacters(in: .whitespaces)
            return columnNames.containsByScalars(text) ? text : "expr"
        }
        return String((parts.joined(separator: "_") + "_idx").utf8.prefix(63)) ?? relation.name + "_idx"
    }

    var problem: String? {
        if filledKeys.isEmpty { return "Choose a column to index, or write an expression." }
        if isUnique, method != "btree" { return "Only btree indexes can be unique." }
        if trimmedName.utf8.count > 63 { return "PostgreSQL keeps only the first 63 bytes of a name: make it shorter." }
        if usesCondition, condition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Write the condition, or turn it off." }
        return nil
    }

    func change() -> PostgresChange {
        let statement = PostgresChangeSQL.createIndex(
            name: trimmedName, on: relation, keys: filledKeys.map { PostgresChangeSQL.IndexKey(text: $0.text, isDescending: $0.isDescending) },
            columns: Set(columnNames), method: method, isUnique: isUnique, predicate: usesCondition ? condition : "", concurrently: concurrently)
        return PostgresChange(statements: [statement], mode: concurrently ? .eachOnItsOwn : .together, database: relation.database)
    }
}

private struct PostgresIndexFormView: View {
    @Bindable var form: PostgresIndexForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "Add Index", subtitle: "On \(form.relation.qualifiedName).", flow: flow, problem: form.problem, width: 600) {
            VStack(alignment: .leading, spacing: 14) {
                FieldRow("Name", width: 70) {
                    TextField(form.suggestedName, text: $form.name).textFieldStyle(.roundedBorder).font(.code(12))
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        SectionTitle("Columns")
                        Spacer()
                        Button {
                            form.keys.append(.init(text: ""))
                        } label: {
                            Label("Add Column", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                    }
                    ForEach($form.keys) { $key in
                        HStack(spacing: 8) {
                            ComboField(text: $key.text, choices: form.columnNames, placeholder: "A column, or an expression such as lower(name)")
                                .font(.code(12))
                            Picker("Order", selection: $key.isDescending) {
                                Text("Ascending").tag(false)
                                Text("Descending").tag(true)
                            }
                            .labelsHidden()
                            .frame(width: 120)
                            .disabled(form.method != "btree")
                            IconButton(symbol: "minus.circle", help: "Remove this column", size: 22, isDisabled: form.keys.count < 2) {
                                form.keys.removeAll { $0.id == key.id }
                            }
                        }
                    }
                    Text("The order matters: an index helps queries that use its first columns.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle("Options")
                    HStack(spacing: 18) {
                        Picker("Method", selection: $form.method) {
                            ForEach(PostgresIndexForm.methods, id: \.self) { Text($0).tag($0) }
                        }
                        .fixedSize()
                        Toggle("Unique", isOn: $form.isUnique).disabled(form.method != "btree")
                    }
                    Toggle("Without locking the table (CONCURRENTLY): slower, and runs outside a transaction", isOn: $form.concurrently)
                    Toggle("Only rows that match a condition (partial)", isOn: $form.usesCondition)
                    if form.usesCondition {
                        TextField("status <> 'cancelled'", text: $form.condition).textFieldStyle(.roundedBorder).font(.code(12))
                    }
                }
                .toggleStyle(.checkbox)
            }
            .font(.db(12))
        }
    }
}

// MARK: - Add Foreign Key

/// Add Foreign Key…: the table's columns, the table and columns they refer to, and what happens when those rows are
/// deleted or changed.
@Observable
final class PostgresForeignKeyForm {
    /// A column of this table and the one it refers to. Names are compared scalar by scalar, as PostgreSQL compares
    /// them: a pair whose column becomes the one whose name differs only in how an accent is written has changed, so
    /// its picker shows the new choice.
    struct Pair: Identifiable, Equatable {
        let id = UUID()
        var column: String
        var referenced: String

        static func == (lhs: Pair, rhs: Pair) -> Bool {
            lhs.id == rhs.id && ScalarName.same(lhs.column, rhs.column) && ScalarName.same(lhs.referenced, rhs.referenced)
        }
    }

    static let actions: [PGConstraint.Action] = [.noAction, .restrict, .cascade, .setNull, .setDefault]

    let details: PGTableDetails
    let connection: PostgresOpenConnection
    var name = ""
    /// Tables in the database it can refer to.
    private(set) var targets: [PGRelationRef] = []
    private(set) var target: PGRelationRef?
    private(set) var targetColumns: [PGColumnInfo] = []
    var pairs: [Pair]
    var onDelete: PGConstraint.Action = .noAction
    var onUpdate: PGConstraint.Action = .noAction
    private(set) var loadProblem: String?

    init(details: PGTableDetails, connection: PostgresOpenConnection, column: String?) {
        self.details = details
        self.connection = connection
        pairs = [Pair(column: column ?? "", referenced: "")]
    }

    var relation: PGRelationRef { details.relation.ref }
    var columnNames: [String] { details.columns.map(\.name) }

    func loadTargets() async {
        guard let session = connection.session else { return }
        do {
            let relations = try await PostgresCatalog.allRelations(in: relation.database, session: session)
            targets = relations.filter { $0.kind == .table || $0.kind == .partitionedTable }.map(\.ref)
        } catch {
            loadProblem = OpenConnection.message(error)
        }
    }

    /// Picks the table it refers to, and pairs columns with its primary key's (by name when this table has the same).
    func choose(_ table: PGRelationRef?) async {
        target = table
        targetColumns = []
        guard let table, let session = connection.session else { return }
        do {
            targetColumns = try await PostgresCatalog.columns(of: table, session: session)
        } catch {
            loadProblem = OpenConnection.message(error)
            return
        }
        let key = targetColumns.filter(\.isPrimaryKey).map(\.name)
        guard !key.isEmpty else { return }
        let chosen = pairs.map(\.column).filter { !$0.isEmpty }
        pairs = key.enumerated().map { index, referenced in
            let column = chosen.indices.contains(index) ? chosen[index] : (columnNames.containsByScalars(referenced) ? referenced : "")
            return Pair(column: column, referenced: referenced)
        }
    }

    var problem: String? {
        if let loadProblem { return loadProblem }
        guard target != nil else { return "Choose the table it refers to." }
        if pairs.isEmpty || pairs.contains(where: { $0.column.isEmpty || $0.referenced.isEmpty }) {
            return "Pair each of this table’s columns with the column it refers to."
        }
        if pairs.map(\.column).uniqueByScalars().count < pairs.count { return "Use each of this table’s columns once." }
        if name.trimmingCharacters(in: .whitespaces).utf8.count > 63 { return "PostgreSQL keeps only the first 63 bytes of a name: make it shorter." }
        return nil
    }

    func statement() -> String {
        PostgresChangeSQL.addForeignKey(name: name, on: relation, columns: pairs.map(\.column), references: target ?? relation,
                                        referencedColumns: pairs.map(\.referenced), onDelete: onDelete, onUpdate: onUpdate)
    }
}

private struct PostgresForeignKeyFormView: View {
    @Bindable var form: PostgresForeignKeyForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: "Add Foreign Key", subtitle: "Rows of \(form.relation.qualifiedName) will refer to rows of another table.",
                          flow: flow, problem: form.problem, width: 600) {
            VStack(alignment: .leading, spacing: 14) {
                FieldRow("Name", width: 80) {
                    TextField("\(form.relation.name)_\(form.pairs.first?.column ?? "")_fkey", text: $form.name)
                        .textFieldStyle(.roundedBorder).font(.code(12))
                }
                FieldRow("Refers to", width: 80) {
                    Picker("Refers to", selection: Binding(get: { form.target }, set: { table in Task { await form.choose(table) } })) {
                        Text("Choose a table").tag(PGRelationRef?.none)
                        ForEach(form.targets, id: \.self) { table in Text(table.qualifiedName).tag(PGRelationRef?.some(table)) }
                    }
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        SectionTitle("Columns")
                        Spacer()
                        Button {
                            form.pairs.append(.init(column: "", referenced: ""))
                        } label: {
                            Label("Add Pair", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                    }
                    ForEach($form.pairs) { $pair in
                        HStack(spacing: 8) {
                            Picker("Column", selection: $pair.column.scalarName) {
                                Text("Choose").tag(ScalarName(""))
                                ForEach(form.columnNames, id: \.scalarName) { Text($0).tag($0.scalarName) }
                            }
                            .labelsHidden()
                            Image(systemName: "arrow.right").foregroundStyle(Theme.textTertiary)
                            Picker("Refers to", selection: $pair.referenced.scalarName) {
                                Text("Choose").tag(ScalarName(""))
                                ForEach(form.targetColumns.map(\.name), id: \.scalarName) { Text($0).tag($0.scalarName) }
                            }
                            .labelsHidden()
                            .disabled(form.target == nil)
                            IconButton(symbol: "minus.circle", help: "Remove this pair", size: 22, isDisabled: form.pairs.count < 2) {
                                form.pairs.removeAll { $0.id == pair.id }
                            }
                        }
                        .id([form.columnNames.twinPosition(of: pair.column), form.targetColumns.map(\.name).twinPosition(of: pair.referenced)])
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("When a row it refers to is deleted").foregroundStyle(Theme.textSecondary)
                        actionPicker($form.onDelete)
                    }
                    GridRow {
                        Text("When its key changes").foregroundStyle(Theme.textSecondary)
                        actionPicker($form.onUpdate)
                    }
                }
            }
            .font(.db(12))
        }
    }

    private func actionPicker(_ selection: Binding<PGConstraint.Action>) -> some View {
        Picker("Action", selection: selection) {
            ForEach(PostgresForeignKeyForm.actions, id: \.self) { action in Text(Self.title(action)).tag(action) }
        }
        .labelsHidden()
        .fixedSize()
    }

    static func title(_ action: PGConstraint.Action) -> String {
        switch action {
        case .noAction: "Refuse it (NO ACTION)"
        case .restrict: "Refuse it at once (RESTRICT)"
        case .cascade: "Do the same here (CASCADE)"
        case .setNull: "Set these columns to NULL"
        case .setDefault: "Set these columns to their defaults"
        }
    }
}

private extension Array where Element == String {
    /// Where `name` is among the names here written alike with it, told apart scalar by scalar: names that differ only in
    /// how an accent is written (`é`, and `e` followed by U+0301, which `==` takes for one) are 0, 1… in order, and a
    /// name without such a twin is 0. A form's row is identified by its pickers' places, so a choice moving to another of
    /// such names draws the row anew: SwiftUI takes their labels for one, and would go on showing the old one's.
    func twinPosition(of name: String) -> Int {
        filter { $0 == name }.firstIndex { ScalarName.same($0, name) } ?? 0
    }
}

// MARK: - Add Check and Unique Constraints

/// Add Check Constraint… (an expression every row must pass) and Add Unique Constraint… (columns no two rows may
/// share values in).
@Observable
final class PostgresConstraintForm {
    enum Kind { case check, unique }

    /// A column of a unique constraint, its name compared scalar by scalar, as a foreign key's pair is.
    struct Column: Identifiable, Equatable {
        let id = UUID()
        var name: String

        static func == (lhs: Column, rhs: Column) -> Bool {
            lhs.id == rhs.id && ScalarName.same(lhs.name, rhs.name)
        }
    }

    let details: PGTableDetails
    let kind: Kind
    var name = ""
    var expression = ""
    var columns = [Column(name: "")]

    init(details: PGTableDetails, kind: Kind) {
        self.details = details
        self.kind = kind
    }

    var relation: PGRelationRef { details.relation.ref }
    var columnNames: [String] { details.columns.map(\.name) }

    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).utf8.count > 63 { return "PostgreSQL keeps only the first 63 bytes of a name: make it shorter." }
        switch kind {
        case .check:
            return expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Write the condition every row must meet." : nil
        case .unique:
            let chosen = columns.map(\.name).filter { !$0.isEmpty }
            if chosen.isEmpty { return "Choose the columns." }
            return chosen.uniqueByScalars().count < chosen.count ? "Use each column once." : nil
        }
    }

    func statement() -> String {
        switch kind {
        case .check: PostgresChangeSQL.addCheck(name: name, on: relation, expression: expression)
        case .unique: PostgresChangeSQL.addUnique(name: name, on: relation, columns: columns.map(\.name).filter { !$0.isEmpty })
        }
    }
}

private struct PostgresConstraintFormView: View {
    @Bindable var form: PostgresConstraintForm
    @Bindable var flow: PostgresFormFlow

    var body: some View {
        PostgresFormSheet(title: form.kind == .check ? "Add Check Constraint" : "Add Unique Constraint", subtitle: "On \(form.relation.qualifiedName).",
                          flow: flow, problem: form.problem) {
            VStack(alignment: .leading, spacing: 14) {
                FieldRow("Name", width: 70) {
                    TextField(form.kind == .check ? "\(form.relation.name)_check" : "\(form.relation.name)_key", text: $form.name)
                        .textFieldStyle(.roundedBorder).font(.code(12))
                }
                switch form.kind {
                case .check:
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Condition")
                        TextField("price > 0", text: $form.expression, axis: .vertical)
                            .lineLimit(2...5)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                        Text("Every row must make it true (or NULL). Columns: \(form.columnNames.joined(separator: ", ")).")
                            .font(.db(10.5)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                    }
                case .unique:
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            SectionTitle("Columns")
                            Spacer()
                            Button {
                                form.columns.append(.init(name: ""))
                            } label: {
                                Label("Add Column", systemImage: "plus")
                            }
                            .buttonStyle(.borderless)
                        }
                        ForEach($form.columns) { $column in
                            HStack(spacing: 8) {
                                Picker("Column", selection: $column.name.scalarName) {
                                    Text("Choose").tag(ScalarName(""))
                                    ForEach(form.columnNames, id: \.scalarName) { Text($0).tag($0.scalarName) }
                                }
                                .labelsHidden()
                                IconButton(symbol: "minus.circle", help: "Remove this column", size: 22, isDisabled: form.columns.count < 2) {
                                    form.columns.removeAll { $0.id == column.id }
                                }
                            }
                            .id(form.columnNames.twinPosition(of: column.name))
                        }
                    }
                }
            }
            .font(.db(12))
        }
    }
}

#if DEBUG
extension PostgresStructureActions {
    /// The sheets' forms as they're shown, for the self-test's checks, which lay them out where nothing is on screen.
    static func formView(_ form: PostgresColumnForm) -> AnyView {
        AnyView(PostgresColumnFormView(form: form, flow: PostgresFormFlow()))
    }

    static func formView(_ form: PostgresForeignKeyForm) -> AnyView {
        AnyView(PostgresForeignKeyFormView(form: form, flow: PostgresFormFlow()))
    }

    static func formView(_ form: PostgresConstraintForm) -> AnyView {
        AnyView(PostgresConstraintFormView(form: form, flow: PostgresFormFlow()))
    }
}
#endif
