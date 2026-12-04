import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The structure area’s form sheets: each keeps its state in an object of its own (so the self-tests can fill it in),
/// and the one shown is `shown`.
@MainActor
enum RelationalStructureForms {
    /// The form being shown, for the self-tests: a `RelationalColumnForm`, `RelationalKeyForm`…
    static weak var shown: AnyObject?
    /// Closes the form being shown.
    static var close: () -> Void = {}

    /// Shows a form’s view over a window, remembering its state as the one shown.
    static func present<Content: View>(_ title: String, form: AnyObject, over window: NSWindow?, resizable: Bool = false, content: () -> Content) {
        shown = form
        let view = content()
        RelationalSheet.present(title, over: window, resizable: resizable) { closer in
            close = { [weak form] in
                closer.close()
                if shown === form { shown = nil }
            }
            return view
        }
    }
}

/// A form sheet’s frame: its title, its fields, the SQL its change makes on its own (and whether that rebuilds the
/// table), what’s wrong, Cancel and its action.
struct RelationalStructureFormFrame<Fields: View>: View {
    let title: String
    var subtitle: String?
    /// Why the form can’t be used yet, or nil.
    let problem: String?
    /// The SQL the change makes, colored by `syntax`; nil to show none.
    var sql: String?
    var syntax: (any RelationalSyntax)?
    /// What to know about the SQL (“It rebuilds the table…”).
    var sqlNote: String?
    let action: String
    var width: CGFloat = 560
    let done: () -> Void
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.db(15, .bold))
                if let subtitle {
                    Text(subtitle).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                fields()
                if let sql, let syntax, !sql.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        RelationalSQLText(text: sql, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 11.5, accessibilityLabel: "SQL preview")
                            .frame(height: min(max(RelationalSQLText.height(of: sql, width: width - 36, fontSize: 11.5), 48), 180))
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                        if let sqlNote {
                            Label(sqlNote, systemImage: "info.circle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(18)
            Divider()
            HStack(spacing: 8) {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { RelationalStructureForms.close() }
                    .keyboardShortcut(.cancelAction)
                Button(action) { done() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
            .padding(14)
        }
        .frame(width: width)
    }
}

/// Columns picked in order (an index’s keys, a key’s columns): each can be moved up or down, made descending when the
/// kind allows, or taken out; Add Column ▾ adds one of the rest.
struct RelationalOrderedColumns: View {
    @Binding var picked: [RelationalIndexKey]
    let available: [String]
    var allowsDescending = true
    var label = "Columns"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(picked.enumerated()), id: \.element.column) { place, key in
                HStack(spacing: 6) {
                    Text("\(place + 1).").font(.db(11.5)).foregroundStyle(Theme.textTertiary).monospacedDigit().frame(width: 18, alignment: .trailing)
                    Text(key.column).font(.code(12))
                    Spacer(minLength: 8)
                    if allowsDescending {
                        Picker("Order of \(key.column)", selection: Binding(get: { picked[place].isDescending }, set: { picked[place].isDescending = $0 })) {
                            Text("Ascending").tag(false)
                            Text("Descending").tag(true)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                        .controlSize(.small)
                    }
                    IconButton(symbol: "chevron.up", help: "Move \(key.column) up", size: 20, iconSize: 10, isDisabled: place == 0) {
                        picked.swapAt(place, place - 1)
                    }
                    IconButton(symbol: "chevron.down", help: "Move \(key.column) down", size: 20, iconSize: 10, isDisabled: place == picked.count - 1) {
                        picked.swapAt(place, place + 1)
                    }
                    IconButton(symbol: "minus.circle", help: "Take out \(key.column)", size: 20, iconSize: 11) { picked.remove(at: place) }
                }
            }
            let rest = available.filter { name in !picked.contains { $0.column == name } }
            Menu {
                ForEach(rest, id: \.self) { name in Button(name) { picked.append(RelationalIndexKey(column: name)) } }
            } label: {
                Label(picked.isEmpty ? "Add Column" : "Add Another Column", systemImage: "plus").font(.db(12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(rest.isEmpty)
            .accessibilityLabel("Add a column to \(label.lowercased())")
        }
    }
}

// MARK: Columns

/// The Add Column and Change Column sheet’s state.
@Observable
final class RelationalColumnForm {
    var name: String
    var type: String
    var isNullable: Bool
    var defaultExpression: String
    var hasIdentity: Bool
    var seed: String
    var increment: String
    var isComputed: Bool
    var computedExpression: String
    var isPersisted: Bool
    var collation: String
    var comment: String
    /// The column as it was, when it’s changed rather than added.
    let original: RelationalColumnDraft?
    let types: [String]
    let takenNames: Set<String>
    let hasIdentityColumns: Bool
    let hasComputedColumns: Bool
    let words: RelationalStructureFormWords
    let maxNameLength: Int

    init(original: RelationalColumnDraft?, types: [String], takenNames: Set<String>, capabilities: RelationalCapabilities,
         words: RelationalStructureFormWords = .sqlServer, maxNameLength: Int = 128) {
        self.original = original
        self.types = types
        self.takenNames = takenNames
        self.words = words
        self.maxNameLength = maxNameLength
        hasIdentityColumns = capabilities.contains(.identityColumns)
        hasComputedColumns = capabilities.contains(.computedColumns)
        name = original?.name ?? ""
        type = original?.type ?? (types.first { $0.hasPrefix("nvarchar(") } ?? types.first ?? "")
        isNullable = original?.isNullable ?? true
        defaultExpression = original?.defaultExpression ?? ""
        hasIdentity = original?.identity != nil
        seed = original?.identity?.seed ?? "1"
        increment = original?.identity?.increment ?? "1"
        isComputed = !(original?.computedExpression ?? "").isEmpty
        computedExpression = original?.computedExpression ?? ""
        isPersisted = original?.isPersisted ?? false
        collation = original?.collation ?? ""
        comment = original?.comment ?? ""
    }

    /// The column’s name: the one it has, as it is, until it’s edited (one that begins with a space is another column’s without
    /// it), and one that’s typed without the spaces around it.
    private var givenName: String {
        name == original?.name ? name : name.trimmingCharacters(in: .whitespaces)
    }

    /// The column as the form describes it.
    var draft: RelationalColumnDraft {
        func value(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var draft = RelationalColumnDraft(name: givenName, type: type.trimmingCharacters(in: .whitespaces), isNullable: isNullable,
                                          defaultExpression: isComputed || hasIdentity ? nil : value(defaultExpression),
                                          defaultConstraintName: original?.defaultConstraintName, collation: value(collation),
                                          comment: comment == original?.comment ? comment : value(comment))
        if hasIdentity, !isComputed {
            draft.identity = .init(seed: seed.trimmingCharacters(in: .whitespaces), increment: increment.trimmingCharacters(in: .whitespaces),
                                   isAlways: original?.identity?.isAlways ?? true)
        }
        if isComputed {
            draft.computedExpression = value(computedExpression)
            draft.isPersisted = isPersisted
            if !words.computedColumnsHaveTypes, original?.computedExpression != nil { draft.type = original?.type ?? draft.type }
        }
        if draft.defaultExpression == nil { draft.defaultConstraintName = original?.defaultExpression == nil ? original?.defaultConstraintName : nil }
        return draft
    }

    var problem: String? {
        let name = givenName
        if name.isEmpty { return "Enter the column’s name." }
        if name.count > maxNameLength { return "Names are at most \(maxNameLength) characters long." }
        if name.lowercased() != original?.name.lowercased(), takenNames.contains(name.lowercased()) {
            return "The table already has something named “\(name)”."
        }
        if isComputed, computedExpression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return words.expressionMissing }
        if !isComputed || words.computedColumnsHaveTypes, type.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the column’s type." }
        if hasIdentity, !isComputed {
            let whole = { (text: String) in Int64(text.trimmingCharacters(in: .whitespaces)) != nil }
            if !whole(seed) || !whole(increment) || Int64(increment.trimmingCharacters(in: .whitespaces)) == 0 {
                return "Enter the identity’s first value and step as whole numbers (the step can’t be 0)."
            }
        }
        if words.needsDefault, !isNullable, original == nil, !hasIdentity, !isComputed, defaultExpression.trimmingCharacters(in: .whitespaces).isEmpty {
            return "A new column that can’t be NULL needs a default for the rows already there."
        }
        return words.commentProblem(comment)
    }
}

struct RelationalColumnFormView: View {
    @Bindable var form: RelationalColumnForm
    let preview: (RelationalColumnDraft) -> (sql: String, note: String?)
    let syntax: any RelationalSyntax
    let done: (RelationalColumnDraft) -> Void

    var body: some View {
        let shown = form.problem == nil ? preview(form.draft) : (sql: "", note: nil)
        RelationalStructureFormFrame(title: form.original == nil ? "Add Column" : "Change Column “\(form.original?.name ?? "")”",
                                     subtitle: "Nothing changes until Review Changes… applies the table’s changes.", problem: form.problem, sql: shown.sql,
                                     syntax: syntax, sqlNote: shown.note, action: form.original == nil ? "Add Column" : "Change Column",
                                     done: { done(form.draft) }) {
            FieldRow("Name") {
                TextField("Column name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
            }
            if form.hasComputedColumns {
                FieldRow("") {
                    Toggle(form.words.computed, isOn: $form.isComputed).toggleStyle(.checkbox)
                }
            }
            if form.isComputed {
                FieldRow("Expression") {
                    TextField("Price * Quantity", text: $form.computedExpression).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Expression")
                }
                FieldRow("") {
                    Toggle(form.words.stored, isOn: $form.isPersisted).toggleStyle(.checkbox)
                }
            }
            if !form.isComputed || form.words.computedColumnsHaveTypes {
                FieldRow("Type") {
                    HStack(spacing: 4) {
                        TextField(form.words.type, text: $form.type).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Type")
                        Menu {
                            ForEach(form.types, id: \.self) { type in Button(type) { form.type = type } }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Choose a type")
                    }
                }
                FieldRow("") {
                    Toggle("Allows NULL", isOn: $form.isNullable).toggleStyle(.checkbox)
                }
            }
            if !form.isComputed {
                if form.hasIdentityColumns {
                    FieldRow("") {
                        Toggle("Identity: the server numbers new rows", isOn: $form.hasIdentity).toggleStyle(.checkbox)
                    }
                    if form.hasIdentity {
                        FieldRow("Starting at") {
                            HStack(spacing: 8) {
                                TextField("1", text: $form.seed).textFieldStyle(.roundedBorder).frame(width: 90).accessibilityLabel("First value")
                                Text("step").font(.db(12)).foregroundStyle(Theme.textSecondary)
                                TextField("1", text: $form.increment).textFieldStyle(.roundedBorder).frame(width: 90).accessibilityLabel("Step")
                            }
                        }
                    }
                }
                if !form.hasIdentity {
                    FieldRow("Default") {
                        TextField(form.words.defaultValue, text: $form.defaultExpression).textFieldStyle(.roundedBorder)
                            .font(.code(12)).accessibilityLabel("Default")
                    }
                }
            }
            if !form.isComputed || form.words.computedColumnsHaveTypes {
                FieldRow("Collation") {
                    TextField("The database’s own", text: $form.collation).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Collation")
                }
            }
            FieldRow("Description") {
                TextField("What the column holds", text: $form.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Description")
            }
        }
    }
}

// MARK: Keys and constraints

/// The Add Primary Key, Add Unique Key and Add Check sheets’ state.
@Observable
final class RelationalKeyForm {
    let kind: RelationalConstraint.Kind
    var name: String
    var keys: [RelationalIndexKey] = []
    var isClustered: Bool
    var expression = ""
    var checksExistingRows = true
    let columns: [String]
    let takenNames: Set<String>
    let hasClusteredIndexes: Bool
    let words: RelationalStructureFormWords

    init(kind: RelationalConstraint.Kind, table: RelationalObjectRef, columns: [String], takenNames: Set<String>, capabilities: RelationalCapabilities,
         hasClusteredIndex: Bool, words: RelationalStructureFormWords = .sqlServer, maxNameLength: Int = 128) {
        self.kind = kind
        self.columns = columns
        self.takenNames = takenNames
        self.words = words
        hasClusteredIndexes = capabilities.contains(.clusteredIndexes)
        isClustered = kind == .primaryKey && !hasClusteredIndex && capabilities.contains(.clusteredIndexes)
        let prefix = switch kind {
        case .primaryKey: "PK"
        case .unique: "UQ"
        default: "CK"
        }
        let fixed = kind == .primaryKey ? words.primaryKeyName : nil
        name = fixed ?? RelationalStructureNames.unique(prefix + "_" + table.name, taken: takenNames, maxLength: maxNameLength)
    }

    /// The key's name is the server's for every primary key (MySQL's PRIMARY): shown, and not changed.
    var hasFixedName: Bool { kind == .primaryKey && words.primaryKeyName != nil }

    var title: String {
        switch kind {
        case .primaryKey: "Add Primary Key"
        case .unique: "Add Unique Key"
        default: "Add Check"
        }
    }

    var draft: RelationalConstraintDraft {
        let name = hasFixedName ? words.primaryKeyName ?? name : name.trimmingCharacters(in: .whitespaces)
        return RelationalConstraintDraft(name: name, kind: kind, columns: keys.map(\.column),
                                         expression: kind == .check ? expression.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                                         isClustered: kind == .check || !hasClusteredIndexes ? nil : isClustered, checksExistingRows: checksExistingRows)
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !hasFixedName, trimmed.isEmpty { return "Enter a name." }
        if !hasFixedName, takenNames.contains(trimmed.lowercased()) { return "The table already has something named “\(trimmed)”." }
        if kind == .check {
            if expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter the condition every row must meet." }
        } else if keys.isEmpty {
            return "Choose the key’s columns."
        }
        return nil
    }
}

struct RelationalKeyFormView: View {
    @Bindable var form: RelationalKeyForm
    let preview: (RelationalConstraintDraft) -> (sql: String, note: String?)
    let syntax: any RelationalSyntax
    let done: (RelationalConstraintDraft) -> Void

    var body: some View {
        let shown = form.problem == nil ? preview(form.draft) : (sql: "", note: nil)
        RelationalStructureFormFrame(title: form.title, subtitle: "Nothing changes until Review Changes… applies the table’s changes.", problem: form.problem,
                                     sql: shown.sql, syntax: syntax, sqlNote: shown.note, action: form.title, done: { done(form.draft) }) {
            FieldRow("Name") {
                TextField("Name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
                    .disabled(form.hasFixedName)
                    .help(form.hasFixedName ? "The server calls every primary key \(form.name)." : "")
            }
            if form.kind == .check {
                FieldRow("Condition") {
                    TextField("Price >= 0", text: $form.expression).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Condition")
                }
            } else {
                FieldRow("Columns") {
                    RelationalOrderedColumns(picked: $form.keys, available: form.columns, label: "Key")
                }
                if form.hasClusteredIndexes {
                    FieldRow("") {
                        Toggle("Clustered: the table’s rows are kept in its order", isOn: $form.isClustered).toggleStyle(.checkbox)
                    }
                }
            }
            if form.words.uncheckedKinds.contains(form.kind) {
                FieldRow("") {
                    Toggle("Check the rows already there", isOn: $form.checksExistingRows).toggleStyle(.checkbox).help(form.words.unchecked)
                }
            }
        }
    }
}

/// The Add Foreign Key sheet’s state: the columns here, the table they point at and its columns, and what deleting or
/// changing a row there does here.
@Observable
final class RelationalForeignKeyForm {
    var name: String
    var columns: [RelationalIndexKey] = []
    var targetTable: RelationalObjectRef?
    var targetColumns: [String] = []
    var onDelete: RelationalConstraint.Action = .noAction
    var onUpdate: RelationalConstraint.Action = .noAction
    var checksExistingRows = true
    /// The tables it can point at, once read.
    var tables: [RelationalObjectRef] = []
    /// The chosen table’s columns, once read, and its key columns (picked first).
    var targetAvailable: [String] = []
    var isLoadingTarget = false
    var loadProblem: String?
    let table: RelationalObjectRef
    let ownColumns: [String]
    let takenNames: Set<String>
    let words: RelationalStructureFormWords

    init(table: RelationalObjectRef, columns: [String], takenNames: Set<String>, startingWith column: String?, words: RelationalStructureFormWords = .sqlServer,
         maxNameLength: Int = 128) {
        self.table = table
        ownColumns = columns
        self.takenNames = takenNames
        self.words = words
        name = RelationalStructureNames.unique("FK_" + table.name, taken: takenNames, maxLength: maxNameLength)
        if let column { self.columns = [RelationalIndexKey(column: column)] }
    }

    var draft: RelationalConstraintDraft {
        RelationalConstraintDraft(name: name.trimmingCharacters(in: .whitespaces), kind: .foreignKey, columns: columns.map(\.column),
                                  foreignKey: targetTable.map { RelationalForeignKeyTarget(table: $0, columns: targetColumns) },
                                  onUpdate: onUpdate, onDelete: onDelete, checksExistingRows: checksExistingRows)
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter a name." }
        if takenNames.contains(trimmed.lowercased()) { return "The table already has something named “\(trimmed)”." }
        if columns.isEmpty { return "Choose the columns here that point at the other table." }
        if targetTable == nil { return "Choose the table it points at." }
        if targetColumns.count != columns.count { return "Choose a column there for each column here." }
        return nil
    }
}

struct RelationalForeignKeyFormView: View {
    @Bindable var form: RelationalForeignKeyForm
    let preview: (RelationalConstraintDraft) -> (sql: String, note: String?)
    let syntax: any RelationalSyntax
    let chooseTable: (RelationalObjectRef) -> Void
    let done: (RelationalConstraintDraft) -> Void

    var body: some View {
        let shown = form.problem == nil ? preview(form.draft) : (sql: "", note: nil)
        RelationalStructureFormFrame(title: "Add Foreign Key", subtitle: "Nothing changes until Review Changes… applies the table’s changes.",
                                     problem: form.loadProblem ?? form.problem, sql: shown.sql, syntax: syntax, sqlNote: shown.note, action: "Add Foreign Key",
                                     width: 600, done: { done(form.draft) }) {
            FieldRow("Name", width: 110) {
                TextField("Name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Name")
            }
            FieldRow("Columns here", width: 110) {
                RelationalOrderedColumns(picked: $form.columns, available: form.ownColumns, allowsDescending: false, label: "Columns here")
            }
            FieldRow("Points to", width: 110) {
                HStack(spacing: 8) {
                    Picker("Table", selection: Binding(get: { form.targetTable }, set: { table in if let table { chooseTable(table) } })) {
                        Text("Choose a Table").tag(RelationalObjectRef?.none)
                        ForEach(form.tables, id: \.self) { table in Text(table.displayName).tag(RelationalObjectRef?.some(table)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Table it points to")
                    if form.isLoadingTarget { ProgressView().controlSize(.small) }
                }
            }
            if form.targetTable != nil {
                FieldRow("Columns there", width: 110) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(form.columns.enumerated()), id: \.element.column) { place, key in
                            HStack(spacing: 6) {
                                Text(key.column).font(.code(12)).frame(width: 140, alignment: .leading)
                                Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary)
                                Picker("Column there for \(key.column)", selection: Binding(
                                    get: { form.targetColumns.indices.contains(place) ? form.targetColumns[place] : "" },
                                    set: { value in
                                        while form.targetColumns.count <= place { form.targetColumns.append("") }
                                        form.targetColumns[place] = value
                                        form.targetColumns = Array(form.targetColumns.prefix(form.columns.count))
                                    })) {
                                    Text("Choose").tag("")
                                    ForEach(form.targetAvailable, id: \.self) { Text($0).tag($0) }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                    }
                }
            }
            FieldRow("On delete", width: 110) { actionPicker($form.onDelete, label: "On delete") }
            FieldRow("On update", width: 110) { actionPicker($form.onUpdate, label: "On update") }
            FieldRow("", width: 110) {
                Toggle("Check the rows already there", isOn: $form.checksExistingRows).toggleStyle(.checkbox).help(form.words.uncheckedKey)
            }
        }
    }

    private func actionPicker(_ selection: Binding<RelationalConstraint.Action>, label: String) -> some View {
        Picker(label, selection: selection) {
            Text("Nothing: refuse while rows point at it").tag(RelationalConstraint.Action.noAction)
            Text("Cascade to the rows here").tag(RelationalConstraint.Action.cascade)
            Text("Set the columns here to NULL").tag(RelationalConstraint.Action.setNull)
            if form.words.setsDefaults { Text("Set the columns here to their defaults").tag(RelationalConstraint.Action.setDefault) }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }
}

// MARK: Indexes

/// The Add Index sheet’s state (and New Object ▸ Index…’s).
@Observable
final class RelationalIndexForm {
    var name: String
    var keys: [RelationalIndexKey] = []
    var included: [RelationalIndexKey] = []
    var isUnique = false
    var method: String
    var predicate = ""
    var isOnline = false
    let columns: [String]
    let methods: [String]
    let takenNames: Set<String>
    let capabilities: RelationalCapabilities
    let buildsOnline: Bool

    init(table: RelationalObjectRef, columns: [String], takenNames: Set<String>, options: RelationalDDLOptions, capabilities: RelationalCapabilities,
         startingWith column: String?) {
        self.columns = columns
        self.takenNames = takenNames
        self.capabilities = capabilities
        methods = options.indexMethods
        buildsOnline = options.buildsIndexesOnline
        method = options.indexMethods.first ?? ""
        let base = "IX_" + table.name + (column.map { "_" + $0 } ?? "")
        name = RelationalStructureNames.unique(base, taken: takenNames, maxLength: options.maxIdentifierLength)
        if let column { keys = [RelationalIndexKey(column: column)] }
    }

    var isColumnstore: Bool { method.lowercased().contains("columnstore") }
    var isClusteredColumnstore: Bool { isColumnstore && !method.lowercased().contains("nonclustered") }

    var draft: RelationalIndexDraft {
        let lowered = method.lowercased()
        let clustered = lowered.contains("clustered") && !lowered.contains("nonclustered")
        let trimmedPredicate = predicate.trimmingCharacters(in: .whitespacesAndNewlines)
        return RelationalIndexDraft(name: name.trimmingCharacters(in: .whitespaces), keys: isClusteredColumnstore ? [] : keys,
                                    includedColumns: isColumnstore ? [] : included.map(\.column), isUnique: isColumnstore ? false : isUnique,
                                    isClustered: clustered, method: method, predicate: trimmedPredicate.isEmpty || isColumnstore ? nil : trimmedPredicate,
                                    isOnline: buildsOnline && isOnline)
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the index’s name." }
        if takenNames.contains(trimmed.lowercased()) { return "The table already has something named “\(trimmed)”." }
        if keys.isEmpty, !isClusteredColumnstore { return "Choose the index’s columns." }
        if let column = included.first(where: { key in keys.contains { $0.column == key.column } }) {
            return "“\(column.column)” is a key already, so it can’t be included as well."
        }
        return nil
    }
}

struct RelationalIndexFormView: View {
    @Bindable var form: RelationalIndexForm
    let title: String
    let subtitle: String
    let action: String
    let preview: (RelationalIndexDraft) -> (sql: String, note: String?)
    let syntax: any RelationalSyntax
    let done: (RelationalIndexDraft) -> Void

    var body: some View {
        let shown = form.problem == nil ? preview(form.draft) : (sql: "", note: nil)
        RelationalStructureFormFrame(title: title, subtitle: subtitle, problem: form.problem, sql: shown.sql, syntax: syntax, sqlNote: shown.note,
                                     action: action, width: 600, done: { done(form.draft) }) {
            RelationalIndexFields(form: form)
        }
    }
}

/// Names the structure area suggests.
enum RelationalStructureNames {
    /// `base`, or `base_2`, `base_3`… when it’s taken (compared without case), cut to leave room for the number.
    static func unique(_ base: String, taken: Set<String>, maxLength: Int = 128) -> String {
        let trimmed = String(base.prefix(maxLength - 8))
        guard taken.contains(trimmed.lowercased()) else { return trimmed }
        var number = 2
        while taken.contains("\(trimmed)_\(number)".lowercased()) { number += 1 }
        return "\(trimmed)_\(number)"
    }
}

// MARK: Showing the forms

extension RelationalStructureModel {
    /// What a single edit makes on its own, at once, as the kind runs it, and whether that rebuilds the table: what an
    /// edit form shows while it’s filled in.
    func quickPreview(_ edit: RelationalTableEdit) -> (sql: String, note: String?) {
        guard let details, let kind = structureKind else { return ("", nil) }
        let plan = kind.quickPlan([edit], for: details)
        guard !plan.statements.isEmpty else { return ("", plan.notes.last) }
        let note = plan.requiresRebuild ? "This change rebuilds the table: Review Changes… shows the whole script and what it makes again or loses." : nil
        return (kind.change(for: plan, database: object.database).script, note)
    }

    /// Add Column… (nil) or Change Column….
    func showColumnForm(_ row: RelationalStructureColumnRow?) {
        guard canChange, let kind = structureKind else { return }
        var taken = takenNames
        if let row { taken.remove(row.name.lowercased()) }
        let options = kind.dialect.ddlOptions
        let form = RelationalColumnForm(original: row?.draft, types: options.columnTypes, takenNames: taken, capabilities: kind.capabilities, words: formWords,
                                        maxNameLength: options.maxIdentifierLength)
        let rowID = row?.id
        RelationalStructureForms.present(row == nil ? "Add Column" : "Change Column", form: form, over: hostWindow) {
            RelationalColumnFormView(form: form, preview: { [weak self] draft in
                guard let self else { return ("", nil) }
                if let rowID, !rowID.hasPrefix("new:") { return quickPreview(.alterColumn(name: rowID, draft: draft)) }
                return quickPreview(.addColumn(draft))
            }, syntax: kind.dialect) { [weak self] draft in
                guard let self else { return }
                if let rowID { changeColumn(rowID, to: draft) } else { addColumn(draft) }
                RelationalStructureForms.close()
            }
        }
    }

    /// Add Primary Key… or Add Unique Key….
    func showKeyForm(_ kindOfKey: RelationalConstraint.Kind) {
        guard canChange, let kind = structureKind else { return }
        let hasClustered = details?.indexes.contains { $0.isClustered } ?? false
        let form = RelationalKeyForm(kind: kindOfKey, table: object, columns: liveColumns.map(\.name), takenNames: takenNames, capabilities: kind.capabilities,
                                     hasClusteredIndex: hasClustered, words: formWords, maxNameLength: kind.dialect.ddlOptions.maxIdentifierLength)
        RelationalStructureForms.present(form.title, form: form, over: hostWindow) {
            RelationalKeyFormView(form: form, preview: { [weak self] in self?.quickPreview(.addConstraint($0)) ?? ("", nil) }, syntax: kind.dialect) {
                [weak self] draft in
                self?.addConstraint(draft)
                RelationalStructureForms.close()
            }
        }
    }

    /// Add Check….
    func showCheckForm() {
        guard canChange, let kind = structureKind else { return }
        let form = RelationalKeyForm(kind: .check, table: object, columns: liveColumns.map(\.name), takenNames: takenNames, capabilities: kind.capabilities,
                                     hasClusteredIndex: true, words: formWords, maxNameLength: kind.dialect.ddlOptions.maxIdentifierLength)
        RelationalStructureForms.present(form.title, form: form, over: hostWindow) {
            RelationalKeyFormView(form: form, preview: { [weak self] in self?.quickPreview(.addConstraint($0)) ?? ("", nil) }, syntax: kind.dialect) {
                [weak self] draft in
                self?.addConstraint(draft)
                RelationalStructureForms.close()
            }
        }
    }

    /// Add Foreign Key…, from a column when one is given.
    func showForeignKeyForm(column: String? = nil) {
        guard canChange, let kind = structureKind, let session = connection.session else { return }
        let form = RelationalForeignKeyForm(table: object, columns: liveColumns.map(\.name), takenNames: takenNames, startingWith: column, words: formWords,
                                            maxNameLength: kind.dialect.ddlOptions.maxIdentifierLength)
        let database = object.database
        Task {
            do {
                form.tables = try await kind.dialect.catalog.allObjects(in: database, session: session)
                    .filter { ($0.kind == .table || $0.kind == .partitionedTable) && !$0.traits.contains(.system) }.map(\.ref)
                    .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            } catch {
                form.loadProblem = "The tables couldn’t be listed: " + OpenConnection.message(error)
            }
        }
        RelationalStructureForms.present("Add Foreign Key", form: form, over: hostWindow) {
            RelationalForeignKeyFormView(form: form, preview: { [weak self] in self?.quickPreview(.addConstraint($0)) ?? ("", nil) }, syntax: kind.dialect,
                                         chooseTable: { table in
                                             form.targetTable = table
                                             form.targetColumns = []
                                             form.isLoadingTarget = true
                                             Task {
                                                 defer { form.isLoadingTarget = false }
                                                 do {
                                                     let details = try await kind.dialect.catalog.details(of: table, session: session)
                                                     form.targetAvailable = details.columns.sorted { $0.position < $1.position }.map(\.name)
                                                     let key = details.constraints.first { $0.kind == .primaryKey }?.columns ?? []
                                                     if key.count == form.columns.count { form.targetColumns = key }
                                                     form.loadProblem = nil
                                                 } catch {
                                                     form.loadProblem = "Its columns couldn’t be read: " + OpenConnection.message(error)
                                                 }
                                             }
                                         }) { [weak self] draft in
                self?.addConstraint(draft)
                RelationalStructureForms.close()
            }
        }
    }

    /// Add Index…, on a column when one is given.
    func showIndexForm(column: String? = nil) {
        guard canChange, let kind = structureKind else { return }
        let form = RelationalIndexForm(table: object, columns: liveColumns.map(\.name), takenNames: takenNames, options: kind.dialect.ddlOptions,
                                       capabilities: kind.capabilities, startingWith: column)
        RelationalStructureForms.present("Add Index", form: form, over: hostWindow) {
            RelationalIndexFormView(form: form, title: "Add Index", subtitle: "Nothing changes until Review Changes… applies the table’s changes.",
                                    action: "Add Index", preview: { [weak self] in self?.quickPreview(.addIndex($0)) ?? ("", nil) }, syntax: kind.dialect) {
                [weak self] draft in
                self?.addIndex(draft)
                RelationalStructureForms.close()
            }
        }
    }
}
