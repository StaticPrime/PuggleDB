import Foundation
import PuggleDBKit

/// What an edit does to a row the structure tab shows.
enum RelationalStructureChange: Hashable {
    case none
    case added
    case altered
    case dropped
}

/// A column as the structure tab shows it: as the pending edits leave it, and what they do to it.
struct RelationalStructureColumnRow: Identifiable, Hashable {
    /// The column’s name in the table, or “new:” and the edit’s place for one an edit adds.
    let id: String
    var draft: RelationalColumnDraft
    /// The column as the table has it; nil for one an edit adds.
    var original: RelationalColumnInfo?
    var change: RelationalStructureChange
    var isPrimaryKey: Bool
    var isForeignKey: Bool

    var name: String { draft.name }

    /// "identity (1, 1)", "computed, persisted", "row version", "generated always".
    var generation: String {
        if let expression = draft.computedExpression, !expression.isEmpty { return draft.isPersisted ? "computed, persisted" : "computed" }
        if let identity = draft.identity { return "identity (\(identity.seed), \(identity.increment))" }
        if original?.isRowVersion == true { return "row version" }
        if original?.isGeneratedAlways == true { return original?.isHidden == true ? "generated always, hidden" : "generated always" }
        return ""
    }
}

/// A key, constraint or index as the structure tab shows it: as the pending edits leave it.
struct RelationalStructurePartRow: Identifiable, Hashable {
    var id: String { name }
    var name: String
    /// A constraint’s kind; nil for an index.
    var kind: RelationalConstraint.Kind?
    var columns: [String]
    /// The constraint’s definition, or an index’s method, keys and filter, in words.
    var detail: String
    var change: RelationalStructureChange
    /// The constraint as the table has it, or the one an edit adds.
    var constraint: RelationalConstraint?
    var constraintDraft: RelationalConstraintDraft?
    /// The index as the table has it, or the one an edit adds.
    var index: RelationalIndex?
    var indexDraft: RelationalIndexDraft?
}

/// The table as the pending edits leave it: what the structure tab shows.
struct RelationalStructurePreview {
    var columns: [RelationalStructureColumnRow]
    var keys: [RelationalStructurePartRow]
    var constraints: [RelationalStructurePartRow]
    var indexes: [RelationalStructurePartRow]
    var comment: String?
    var commentChanged: Bool

    init(details: RelationalTableDetails, edits: [RelationalTableEdit]) {
        let foreign = Set(details.constraints.filter { $0.kind == .foreignKey }.flatMap(\.columns))
        var columns = details.columns.sorted { $0.position < $1.position }.map { info in
            RelationalStructureColumnRow(id: info.name, draft: Self.draft(of: info, in: details), original: info, change: .none, isPrimaryKey: info.isPrimaryKey,
                                         isForeignKey: foreign.contains(info.name) || info.references != nil)
        }
        var keys = details.constraints.filter { [.primaryKey, .unique, .foreignKey].contains($0.kind) }.map { Self.row($0) }
        var constraints = details.constraints.filter { ![.primaryKey, .unique, .foreignKey, .notNull].contains($0.kind) }.map { Self.row($0) }
        let constraintNames = Set(details.constraints.map(\.name))
        var indexes = details.indexes.map { Self.row($0, isConstraint: $0.constraint != nil || constraintNames.contains($0.name)) }
        comment = details.object.comment
        commentChanged = false
        func live(_ name: String) -> Int? { columns.firstIndex { $0.name == name && $0.change != .dropped } }
        for (place, edit) in edits.enumerated() {
            switch edit {
            case .addColumn(let draft):
                columns.append(RelationalStructureColumnRow(id: "new:\(place)", draft: draft, original: nil, change: .added, isPrimaryKey: false,
                                                            isForeignKey: false))
            case .alterColumn(let name, let draft):
                guard let index = live(name) else { continue }
                columns[index].draft = draft
                if columns[index].change == .none { columns[index].change = .altered }
            case .dropColumn(let name):
                guard let index = live(name) else { continue }
                columns[index].change = .dropped
            case .renameColumn(let name, let newName):
                guard let index = live(name) else { continue }
                columns[index].draft.name = newName
                if columns[index].change == .none { columns[index].change = .altered }
            case .moveColumn(let name, let position):
                guard let index = live(name) else { continue }
                let row = columns.remove(at: index)
                columns.insert(row, at: min(max(position, 0), columns.count))
            case .addConstraint(let draft):
                let row = Self.row(draft)
                if draft.kind == .primaryKey || draft.kind == .unique || draft.kind == .foreignKey { keys.append(row) } else { constraints.append(row) }
                if draft.kind == .primaryKey {
                    for index in columns.indices where draft.columns.contains(columns[index].name) { columns[index].isPrimaryKey = true }
                }
                if draft.kind == .foreignKey {
                    for index in columns.indices where draft.columns.contains(columns[index].name) { columns[index].isForeignKey = true }
                }
            case .dropConstraint(let name):
                if let index = keys.firstIndex(where: { $0.name == name }) { keys[index].change = .dropped }
                if let index = constraints.firstIndex(where: { $0.name == name }) { constraints[index].change = .dropped }
                if let index = indexes.firstIndex(where: { $0.name == name }) { indexes[index].change = .dropped }
            case .addIndex(let draft):
                indexes.append(Self.row(draft))
            case .dropIndex(let name):
                if let index = indexes.firstIndex(where: { $0.name == name }) { indexes[index].change = .dropped }
            case .setComment(let column, let text):
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let column {
                    guard let index = live(column) else { continue }
                    columns[index].draft.comment = value.isEmpty ? nil : value
                    if columns[index].change == .none { columns[index].change = .altered }
                } else {
                    comment = value.isEmpty ? nil : value
                    commentChanged = true
                }
            }
        }
        self.columns = columns
        self.keys = keys
        self.constraints = constraints
        self.indexes = indexes
    }

    /// A column of the table as a draft, the way the kind’s change planner starts from it.
    static func draft(of info: RelationalColumnInfo, in details: RelationalTableDetails) -> RelationalColumnDraft {
        var draft = RelationalColumnDraft(name: info.name, type: info.type.name, isNullable: info.isNullable, defaultExpression: info.defaultExpression,
                                          defaultConstraintName: info.defaultConstraintName, computedExpression: info.computedExpression,
                                          isPersisted: info.isPersisted, collation: info.collation, comment: info.comment)
        if info.identity != .none {
            draft.identity = .init(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1", isAlways: info.identity == .always)
        }
        if draft.defaultConstraintName == nil, let constraint = details.constraints.first(where: { $0.kind == .default && $0.columns == [info.name] }) {
            draft.defaultConstraintName = constraint.name
            if draft.defaultExpression == nil, !constraint.definition.isEmpty { draft.defaultExpression = constraint.definition }
        }
        return draft
    }

    static func row(_ constraint: RelationalConstraint) -> RelationalStructurePartRow {
        RelationalStructurePartRow(name: constraint.name, kind: constraint.kind, columns: constraint.columns, detail: detail(of: constraint), change: .none,
                                   constraint: constraint)
    }

    static func row(_ draft: RelationalConstraintDraft) -> RelationalStructurePartRow {
        let constraint = RelationalConstraint(name: draft.name, kind: draft.kind, columns: draft.columns, definition: draft.expression ?? "",
                                              foreignKey: draft.foreignKey, onUpdate: draft.onUpdate, onDelete: draft.onDelete,
                                              isTrusted: draft.checksExistingRows)
        return RelationalStructurePartRow(name: draft.name, kind: draft.kind, columns: draft.columns, detail: detail(of: constraint), change: .added,
                                          constraint: constraint, constraintDraft: draft)
    }

    static func row(_ index: RelationalIndex, isConstraint: Bool) -> RelationalStructurePartRow {
        RelationalStructurePartRow(name: index.name, kind: nil, columns: index.keys.map(\.column), detail: detail(of: index), change: .none, index: index)
    }

    static func row(_ draft: RelationalIndexDraft) -> RelationalStructurePartRow {
        let index = RelationalIndex(name: draft.name, keys: draft.keys, includedColumns: draft.includedColumns, method: draft.method, isUnique: draft.isUnique,
                                    isClustered: draft.isClustered, predicate: draft.predicate)
        return RelationalStructurePartRow(name: draft.name, kind: nil, columns: draft.keys.map(\.column), detail: detail(of: index), change: .added, index: index,
                                          indexDraft: draft)
    }

    /// A constraint in words: “→ dbo.Customers (CustomerID), on delete cascade”, a check’s or default’s expression.
    static func detail(of constraint: RelationalConstraint) -> String {
        switch constraint.kind {
        case .foreignKey:
            guard let target = constraint.foreignKey else { return constraint.definition }
            var text = "→ " + target.table.displayName + " (" + target.columns.joined(separator: ", ") + ")"
            if let action = constraint.onDelete, action != .noAction { text += ", on delete " + action.rawValue.lowercased() }
            if let action = constraint.onUpdate, action != .noAction { text += ", on update " + action.rawValue.lowercased() }
            return text
        case .primaryKey, .unique:
            return constraint.columns.joined(separator: ", ")
        default:
            return constraint.definition
        }
    }

    /// An index in words: “nonclustered: CustomerID, including OrderedAt, Total”.
    static func detail(of index: RelationalIndex) -> String {
        var text = index.keys.map { $0.column + ($0.isDescending ? " desc" : "") }.joined(separator: ", ")
        if !index.includedColumns.isEmpty { text += ", including " + index.includedColumns.joined(separator: ", ") }
        if let predicate = index.predicate, !predicate.isEmpty { text += " where " + predicate }
        return text
    }
}

// MARK: Making edits

extension RelationalStructureModel {
    /// The table as the pending edits leave it; nil until it’s read.
    var preview: RelationalStructurePreview? {
        details.map { RelationalStructurePreview(details: $0, edits: edits) }
    }

    /// Adds a column.
    func addColumn(_ draft: RelationalColumnDraft) {
        edits.append(.addColumn(draft))
        selectedColumn = "new:\(edits.count - 1)"
    }

    /// Changes a column shown in the Columns section into the draft: an added column’s edit is changed instead, and a
    /// column changed back to what it was loses its edit.
    func changeColumn(_ rowID: String, to draft: RelationalColumnDraft) {
        if rowID.hasPrefix("new:"), let place = Int(rowID.dropFirst(4)), edits.indices.contains(place) {
            edits[place] = .addColumn(draft)
            return
        }
        guard let details, let original = details.columns.first(where: { $0.name == rowID }) else { return }
        edits.removeAll { if case .alterColumn(let name, _) = $0 { name == rowID } else { false } }
        if draft != RelationalStructurePreview.draft(of: original, in: details) { edits.append(.alterColumn(name: rowID, draft: draft)) }
    }

    /// Drops a column (an added one just loses its edit).
    func dropColumn(_ rowID: String) {
        if rowID.hasPrefix("new:"), let place = Int(rowID.dropFirst(4)), edits.indices.contains(place) {
            edits.remove(at: place)
            selectedColumn = nil
            return
        }
        edits.removeAll { if case .alterColumn(let name, _) = $0 { name == rowID } else { false } }
        if !edits.contains(.dropColumn(name: rowID)) { edits.append(.dropColumn(name: rowID)) }
    }

    /// Keeps a column after all: its drop is taken back.
    func restoreColumn(_ rowID: String) {
        edits.removeAll { if case .dropColumn(let name) = $0 { name == rowID } else { false } }
    }

    func addConstraint(_ draft: RelationalConstraintDraft) {
        edits.append(.addConstraint(draft))
    }

    /// Drops a key or constraint (an added one just loses its edit).
    func dropConstraint(_ name: String) {
        if let place = edits.firstIndex(where: { if case .addConstraint(let draft) = $0 { draft.name == name } else { false } }) {
            edits.remove(at: place)
            return
        }
        if !edits.contains(.dropConstraint(name: name)) { edits.append(.dropConstraint(name: name)) }
    }

    func addIndex(_ draft: RelationalIndexDraft) {
        edits.append(.addIndex(draft))
    }

    /// Drops an index (an added one just loses its edit).
    func dropIndex(_ name: String) {
        if let place = edits.firstIndex(where: { if case .addIndex(let draft) = $0 { draft.name == name } else { false } }) {
            edits.remove(at: place)
            return
        }
        if !edits.contains(.dropIndex(name: name)) { edits.append(.dropIndex(name: name)) }
    }

    /// Takes back a drop of a key, constraint or index.
    func restorePart(_ name: String) {
        edits.removeAll { edit in
            switch edit {
            case .dropConstraint(let dropped), .dropIndex(let dropped): dropped == name
            default: false
            }
        }
    }

    /// Changes the table’s description (empty removes it); setting it back to what it was loses the edit. One the server
    /// can’t keep as it’s typed (`formWords.commentProblem`) changes nothing, and what’s wrong is returned.
    @discardableResult
    func setTableComment(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = formWords.commentProblem(value) { return problem }
        edits.removeAll { if case .setComment(nil, _) = $0 { true } else { false } }
        if value != (details?.object.comment ?? "") { edits.append(.setComment(column: nil, text: value)) }
        return nil
    }

    /// Takes back one pending edit.
    func removeEdit(at place: Int) {
        guard edits.indices.contains(place) else { return }
        edits.remove(at: place)
    }

    /// Forgets every pending edit.
    func discardEdits() {
        edits = []
    }

    /// The names a new column, key, constraint or index can’t have: every name the table has or the edits add.
    var takenNames: Set<String> {
        guard let preview else { return [] }
        return Set((preview.columns.map(\.name) + preview.keys.map(\.name) + preview.constraints.map(\.name) + preview.indexes.map(\.name)).map { $0.lowercased() })
    }

    /// The names of the columns as the edits leave them, those dropped left out.
    var liveColumns: [RelationalStructureColumnRow] {
        preview?.columns.filter { $0.change != .dropped } ?? []
    }
}

// MARK: Words

/// The structure area’s words for objects and edits.
enum RelationalStructureWords {
    /// What an edit does, in a sentence fragment for lists: “Add the column “Note” (nvarchar(200), allows NULL)”.
    static func describe(_ edit: RelationalTableEdit, words: RelationalStructureFormWords) -> String {
        switch edit {
        case .addColumn(let draft):
            return "Add the column “\(draft.name)” (\(columnSummary(draft, words: words)))"
        case .alterColumn(let name, let draft):
            return draft.name == name ? "Change the column “\(name)” (\(columnSummary(draft, words: words)))"
                : "Change the column “\(name)” into “\(draft.name)” (\(columnSummary(draft, words: words)))"
        case .dropColumn(let name):
            return "Drop the column “\(name)”"
        case .renameColumn(let name, let newName):
            return "Rename the column “\(name)” to “\(newName)”"
        case .moveColumn(let name, let position):
            return "Move the column “\(name)” to position \(position + 1)"
        case .addConstraint(let draft):
            let name = draft.name.isEmpty ? "" : " “\(draft.name)”"
            switch draft.kind {
            case .primaryKey: return "Add the primary key\(name) on \(draft.columns.joined(separator: ", "))"
            case .unique: return "Add the unique key\(name) on \(draft.columns.joined(separator: ", "))"
            case .foreignKey:
                return "Add the foreign key\(name) from \(draft.columns.joined(separator: ", ")) to \(draft.foreignKey?.table.displayName ?? "another table")"
            case .check: return "Add the check\(name): \(draft.expression ?? "")"
            case .default: return "Add the default\(name) for \(draft.columns.joined(separator: ", "))"
            default: return "Add the constraint\(name)"
            }
        case .dropConstraint(let name):
            return "Drop the constraint “\(name)”"
        case .addIndex(let draft):
            return "Add the index “\(draft.name)” on \(draft.keys.map(\.column).joined(separator: ", "))"
        case .dropIndex(let name):
            return "Drop the index “\(name)”"
        case .setComment(let column, let text):
            let what = column.map { "the column “\($0)”’s description" } ?? "the table’s description"
            return text.isEmpty ? "Remove \(what)" : "Set \(what)"
        }
    }

    /// A column’s type and nullability, and what else it has: “int, NOT NULL, identity”.
    static func columnSummary(_ draft: RelationalColumnDraft, words: RelationalStructureFormWords) -> String {
        let computed = draft.computedExpression?.isEmpty == false ? (draft.isPersisted ? words.storedColumn : words.computedColumn) : nil
        if let computed, !words.computedColumnsHaveTypes { return computed }
        var parts = [draft.type, draft.isNullable ? "allows NULL" : "NOT NULL"]
        if let computed { parts.append(computed) }
        if draft.identity != nil { parts.append(words.numberedColumn) }
        if let value = draft.defaultExpression, !value.isEmpty { parts.append("default " + value) }
        return parts.joined(separator: ", ")
    }

    /// Whether an edit removes something (a column, key, constraint or index).
    static func isDestructive(_ edit: RelationalTableEdit) -> Bool {
        switch edit {
        case .dropColumn, .dropConstraint, .dropIndex: true
        default: false
        }
    }

    /// What kind of object a target is, in words: “Table”, “Index”, “Stored Procedure”.
    static func kindName(of target: RelationalDefinitionTarget) -> String {
        switch target {
        case .object(_, let kind): kind.displayName
        case .routine(let routine):
            switch routine.kind {
            case .procedure: "Stored Procedure"
            case .tableFunction: "Table Function"
            case .aggregate: "Aggregate"
            case .function, .window: "Function"
            }
        case .schema: "Schema"
        case .index: "Index"
        case .trigger: "Trigger"
        case .other(let kind, _, _, _, _): otherKindName(kind)
        }
    }

    /// A kind’s own word for an object, as a title: "databaseTrigger" → “Database Trigger”.
    static func otherKindName(_ kind: String) -> String {
        switch kind.lowercased() {
        case "statistics", "statistic": "Statistics"
        case "constraint", "key": "Constraint"
        case "type": "Type"
        case "database": "Database"
        case "login": "Login"
        case "user": "User"
        case "role": "Role"
        default:
            kind.unicodeScalars.reduce(into: "") { text, scalar in
                if CharacterSet.uppercaseLetters.contains(scalar), !text.isEmpty { text += " " }
                text.unicodeScalars.append(scalar)
            }.capitalized
        }
    }

    /// The SF Symbol a target shows with.
    static func symbol(of target: RelationalDefinitionTarget) -> String {
        switch target {
        case .object(_, let kind):
            switch kind {
            case .view, .materializedView: "eye"
            case .sequence: "number"
            case .synonym: "arrow.triangle.turn.up.right.diamond"
            case .externalTable, .foreignTable: "externaldrive.connected.to.line.below"
            default: "tablecells"
            }
        case .routine(let routine): routine.kind == .procedure ? "gearshape" : "function"
        case .schema: "folder"
        case .index: "list.number"
        case .trigger: "bolt"
        case .other(let kind, _, _, _, _):
            switch kind.lowercased() {
            case "database": "cylinder"
            case "statistics", "statistic": "chart.bar"
            case "constraint", "key": "key"
            case "type": "t.square"
            case "login", "user": "person"
            case "role", "serverrole": "person.2"
            default: "doc.plaintext"
            }
        }
    }

    /// A file name for a script: “dbo.Orders.sql”, “dbo.Orders (DROP).sql”.
    static func fileName(for target: RelationalDefinitionTarget, kind: RelationalScriptKind) -> String {
        let name: String = switch target {
        case .object(let ref, _): ref.displayName
        case .routine(let routine): routine.schema.isEmpty ? routine.name : routine.schema + "." + routine.name
        case .index(let ref, let index), .trigger(let ref, let index): ref.displayName + "." + index
        case .schema(_, let name): name
        case .other(_, _, let schema, let name, let parent):
            parent.map { $0.displayName + "." + name } ?? (schema.map { $0.isEmpty ? name : $0 + "." + name } ?? name)
        }
        let safe = name.map { "/:\\".contains($0) ? "-" : $0 }
        return String(safe) + (kind == .create ? "" : " (\(kind.displayName))") + ".sql"
    }
}
