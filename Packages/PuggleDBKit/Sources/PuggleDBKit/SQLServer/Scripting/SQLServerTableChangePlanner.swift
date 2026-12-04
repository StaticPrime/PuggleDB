import Foundation

/// What the session-reading plan knows beyond a table’s details, so that what a change drops and makes again comes back
/// exactly: the whole definition (indexes with every option, constraints with their state, triggers with their
/// settings, statistics, extended properties, permissions, storage), the foreign keys other tables point at it with,
/// and the schema-bound objects that would stop a rebuild.
struct SQLServerTableFacts: Sendable {
    /// A foreign key in another table that points at this one.
    struct ReferencingKey: Sendable {
        var table: SQLServerQualifiedName
        var key: SQLServerTableDefinition.ForeignKey
    }

    var table: SQLServerTableDefinition
    var referencingKeys: [ReferencingKey]
    var schemaBoundDependents: [String]
    var context: SQLServerScriptContext
}

/// Works out the statements that make a table’s edits: in place with ALTER TABLE wherever SQL Server can, dropping and
/// making again only what a change touches; and a rebuild that keeps every row, in one transaction, only when one is
/// unavoidable (a new column order, identity added, removed or changed, a stored column made computed or back). Notes
/// say what a plan re-creates or loses.
enum SQLServerTableChangePlanner {
    typealias Text = SQLServerScriptText

    // MARK: The working model

    /// A column as the edits leave it.
    struct Column {
        var original: RelationalColumnInfo?
        var draft: RelationalColumnDraft

        var name: String { draft.name }
        var isComputed: Bool { !(draft.computedExpression?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) }
        var isRowVersion: Bool { ["timestamp", "rowversion"].contains(Text.baseType(draft.type)) }
        var isSparse: Bool { original?.isSparse ?? false }
    }

    /// A primary key, unique, foreign key or check constraint as the edits leave it.
    struct Constraint {
        var name: String
        var kind: RelationalConstraint.Kind
        var columns: [String]
        var expression: String?
        var foreignKey: RelationalForeignKeyTarget?
        var onUpdate: RelationalConstraint.Action?
        var onDelete: RelationalConstraint.Action?
        var isClustered: Bool?
        var descending: Set<String>
        var isEnabled: Bool
        var isTrusted: Bool
        /// Its name in the table before the edits; nil for one the edits add.
        var originalName: String?
    }

    /// An index (not a constraint’s) as the edits leave it.
    struct Index {
        var name: String
        var original: RelationalIndex?
        var draft: RelationalIndexDraft?
        var columns: [String]
    }

    struct Model {
        var columns: [Column]
        var constraints: [Constraint]
        var indexes: [Index]
        var tableComment: String?
        var tableCommentChanged = false
        var moved = false
    }

    // MARK: Planning

    static func plan(_ edits: [RelationalTableEdit], for details: RelationalTableDetails, facts: SQLServerTableFacts? = nil) -> RelationalChangePlan {
        let ref = details.object.ref
        let traits = details.object.traits
        var model = startingModel(details)
        var notes: [String] = []
        for edit in edits { apply(edit, to: &model, notes: &notes) }

        let originalOrder = details.columns.sorted { $0.position < $1.position }.map(\.name)
        let rebuildReasons = rebuildReasons(model, originalOrder: originalOrder)
        let memoryOptimized = traits.contains(.memoryOptimized)
        if !rebuildReasons.isEmpty {
            if let refusal = rebuildRefusal(traits, table: ref.displayName) {
                return RelationalChangePlan(statements: [], requiresRebuild: true, notes: rebuildReasons + [refusal], runsInTransaction: false)
            }
            var plan = rebuild(model, details: details, facts: facts)
            plan.notes = rebuildReasons + plan.notes + notes
            return plan
        }
        var plan = inPlace(model, details: details, facts: facts)
        plan.notes = notes + plan.notes
        if memoryOptimized {
            plan.runsInTransaction = false
            plan.notes.append("SQL Server doesn’t change a memory-optimized table inside a transaction, so each statement takes effect as it runs.")
        }
        return plan
    }

    /// The table before the edits.
    static func startingModel(_ details: RelationalTableDetails) -> Model {
        let columns = details.columns.sorted { $0.position < $1.position }.map { info -> Column in
            var draft = RelationalColumnDraft(name: info.name, type: info.type.name, isNullable: info.isNullable, defaultExpression: info.defaultExpression,
                                              defaultConstraintName: info.defaultConstraintName, computedExpression: info.computedExpression,
                                              isPersisted: info.isPersisted, collation: info.collation, comment: info.comment)
            if info.identity != .none { draft.identity = .init(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1") }
            if draft.defaultConstraintName == nil,
               let constraint = details.constraints.first(where: { $0.kind == .default && $0.columns == [info.name] }) {
                draft.defaultConstraintName = constraint.name
                if draft.defaultExpression == nil, !constraint.definition.isEmpty { draft.defaultExpression = constraint.definition }
            }
            return Column(original: info, draft: draft)
        }
        let constraints = details.constraints.filter { [.primaryKey, .unique, .foreignKey, .check].contains($0.kind) }.map { constraint -> Constraint in
            let index = details.indexes.first { $0.name == constraint.index || $0.constraint == constraint.name }
            return Constraint(name: constraint.name, kind: constraint.kind, columns: constraint.columns,
                              expression: constraint.kind == .check ? constraint.definition : nil, foreignKey: constraint.foreignKey,
                              onUpdate: constraint.onUpdate, onDelete: constraint.onDelete, isClustered: index?.isClustered,
                              descending: Set(index?.keys.filter(\.isDescending).map(\.column) ?? []), isEnabled: constraint.isEnabled,
                              isTrusted: constraint.isTrusted, originalName: constraint.name)
        }
        let constraintNames = Set(constraints.map(\.name))
        let indexes = details.indexes.filter { $0.constraint == nil && !$0.isPrimary && !constraintNames.contains($0.name) }.map {
            Index(name: $0.name, original: $0, draft: nil, columns: $0.keys.filter { !$0.isExpression }.map(\.column) + $0.includedColumns)
        }
        return Model(columns: columns, constraints: constraints, indexes: indexes, tableComment: details.object.comment)
    }

    /// Applies one edit to the model.
    static func apply(_ edit: RelationalTableEdit, to model: inout Model, notes: inout [String]) {
        switch edit {
        case .addColumn(let draft):
            model.columns.append(Column(original: nil, draft: draft))
        case .alterColumn(let name, let draft):
            guard let index = model.columns.firstIndex(where: { $0.name == name }) else { return }
            let oldName = model.columns[index].name
            model.columns[index].draft = draft
            if oldName != draft.name { renameReferences(in: &model, from: oldName, to: draft.name) }
        case .dropColumn(let name):
            model.columns.removeAll { $0.name == name }
        case .renameColumn(let name, let newName):
            guard let index = model.columns.firstIndex(where: { $0.name == name }) else { return }
            model.columns[index].draft.name = newName
            renameReferences(in: &model, from: name, to: newName)
        case .moveColumn(let name, let position):
            guard let index = model.columns.firstIndex(where: { $0.name == name }) else { return }
            let column = model.columns.remove(at: index)
            model.columns.insert(column, at: min(max(position, 0), model.columns.count))
            model.moved = true
        case .addConstraint(let draft):
            if draft.kind == .default {
                if let column = draft.columns.first, let index = model.columns.firstIndex(where: { $0.name == column }) {
                    model.columns[index].draft.defaultExpression = draft.expression
                    model.columns[index].draft.defaultConstraintName = draft.name.isEmpty ? nil : draft.name
                }
                return
            }
            model.constraints.append(Constraint(name: draft.name, kind: draft.kind, columns: draft.columns, expression: draft.expression,
                                                foreignKey: draft.foreignKey, onUpdate: draft.onUpdate, onDelete: draft.onDelete, isClustered: draft.isClustered,
                                                descending: [], isEnabled: true, isTrusted: draft.checksExistingRows, originalName: nil))
            if draft.kind == .primaryKey {
                for column in draft.columns {
                    guard let index = model.columns.firstIndex(where: { $0.name == column }), model.columns[index].draft.isNullable else { continue }
                    model.columns[index].draft.isNullable = false
                    notes.append("“\(column)” becomes NOT NULL, as a primary key’s columns must be.")
                }
            }
        case .dropConstraint(let name):
            if let index = model.columns.firstIndex(where: { $0.draft.defaultConstraintName == name }) {
                model.columns[index].draft.defaultExpression = nil
                model.columns[index].draft.defaultConstraintName = nil
                return
            }
            model.constraints.removeAll { $0.name == name }
        case .addIndex(let draft):
            model.indexes.append(Index(name: draft.name, original: nil, draft: draft, columns: draft.keys.map(\.column) + draft.includedColumns))
        case .dropIndex(let name):
            if model.constraints.contains(where: { $0.name == name && ($0.kind == .primaryKey || $0.kind == .unique) }) {
                model.constraints.removeAll { $0.name == name }
            } else {
                model.indexes.removeAll { $0.name == name }
            }
        case .setComment(let column, let text):
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let column {
                if let index = model.columns.firstIndex(where: { $0.name == column }) { model.columns[index].draft.comment = value.isEmpty ? nil : value }
            } else {
                model.tableComment = value.isEmpty ? nil : value
                model.tableCommentChanged = true
            }
        }
    }

    /// A column’s new name in the constraints and indexes that name it.
    static func renameReferences(in model: inout Model, from old: String, to new: String) {
        for index in model.constraints.indices {
            model.constraints[index].columns = model.constraints[index].columns.map { $0 == old ? new : $0 }
            if model.constraints[index].descending.remove(old) != nil { model.constraints[index].descending.insert(new) }
            if let expression = model.constraints[index].expression {
                model.constraints[index].expression = expression.replacingOccurrences(of: Text.quote(old), with: Text.quote(new))
            }
        }
        for index in model.indexes.indices {
            model.indexes[index].columns = model.indexes[index].columns.map { $0 == old ? new : $0 }
        }
    }

    // MARK: What changed

    /// How a surviving column changed.
    struct ColumnChange {
        var column: Column
        var original: RelationalColumnInfo
        var renamed: Bool { original.name != column.name }
        var typeChanged: Bool { Text.normalizedType(original.type.name) != Text.normalizedType(column.draft.type) }
        var baseTypeChanged: Bool { Text.baseType(original.type.name) != Text.baseType(column.draft.type) }
        var nullabilityChanged: Bool { original.isNullable != column.draft.isNullable }
        var collationChanged: Bool {
            guard let collation = column.draft.collation, !collation.isEmpty else { return false }
            return collation.caseInsensitiveCompare(original.collation ?? "") != .orderedSame
        }
        var identityChanged: Bool {
            let wasIdentity = original.identity != .none
            guard let identity = column.draft.identity else { return wasIdentity }
            return !wasIdentity || identity.seed != (original.identitySeed ?? "1") || identity.increment != (original.identityIncrement ?? "1")
        }
        var wasComputed: Bool { original.computedExpression != nil }
        var computedSwitch: Bool { wasComputed != column.isComputed }
        var computedChanged: Bool {
            guard wasComputed, column.isComputed else { return false }
            return normalized(original.computedExpression) != normalized(column.draft.computedExpression) || original.isPersisted != column.draft.isPersisted
                || (original.isPersisted && original.isNullable != column.draft.isNullable)
        }
        var rowVersionSwitch: Bool { original.isRowVersion != column.isRowVersion }
        var defaultChanged: Bool {
            normalized(original.defaultExpression) != normalized(column.draft.defaultExpression)
                || (column.draft.defaultExpression != nil && (column.draft.defaultConstraintName ?? original.defaultConstraintName) != original.defaultConstraintName)
        }
        /// ALTER COLUMN is needed: its type, nullability or collation changes on a stored column.
        var altersInPlace: Bool { !column.isComputed && !wasComputed && !rowVersionSwitch && (typeChanged || nullabilityChanged || collationChanged) }
        /// The column is dropped and added again at the end: a computed column’s expression, or a switch to or from
        /// rowversion.
        var isReAdded: Bool { computedChanged || rowVersionSwitch }
        var commentChanged: Bool { normalized(original.comment) != normalized(column.draft.comment) }
    }

    /// A definition compared without white space and outer parentheses: `((0))` and `0` are the same default.
    static func normalized(_ text: String?) -> String? {
        guard var value = text?.filter({ !$0.isWhitespace }), !value.isEmpty else { return nil }
        while value.hasPrefix("("), value.hasSuffix(")"), Text.isWrapped(value) { value = String(value.dropFirst().dropLast()) }
        return value.lowercased()
    }

    static func changes(_ model: Model) -> [ColumnChange] {
        model.columns.compactMap { column in column.original.map { ColumnChange(column: column, original: $0) } }
    }

    /// Why the edits need a rebuild, a sentence each; empty when they can be made in place.
    static func rebuildReasons(_ model: Model, originalOrder: [String]) -> [String] {
        var reasons: [String] = []
        let survivors = model.columns.compactMap(\.original?.name)
        let expected = originalOrder.filter { survivors.contains($0) }
        let firstNew = model.columns.firstIndex { $0.original == nil } ?? model.columns.count
        let lastOriginal = model.columns.lastIndex { $0.original != nil } ?? -1
        if survivors != expected || (model.moved && firstNew < lastOriginal) {
            reasons.append("SQL Server can’t change the order of a table’s columns, so the table is rebuilt.")
        }
        for change in changes(model) {
            if change.identityChanged {
                reasons.append("SQL Server can’t add, remove or change IDENTITY on an existing column (“\(change.column.name)”), so the table is rebuilt.")
            } else if change.computedSwitch {
                reasons.append("“\(change.column.name)” changes between a stored and a computed column, so the table is rebuilt to keep its values and place.")
            }
        }
        return reasons
    }

    /// Why a table can’t be rebuilt, or nil.
    static func rebuildRefusal(_ traits: RelationalObjectTraits, table: String) -> String? {
        let kind: String?
        if traits.contains(.temporal) || traits.contains(.historyTable) {
            kind = "a system-versioned table (or its history)"
        } else if traits.contains(.ledger) {
            kind = "a ledger table"
        } else if traits.contains(.graphNode) || traits.contains(.graphEdge) {
            kind = "a graph table, whose node and edge IDs can’t be copied"
        } else if traits.contains(.memoryOptimized) {
            kind = "a memory-optimized table"
        } else if traits.contains(.fileTable) || traits.contains(.external) {
            kind = "a FileTable or an external table"
        } else {
            kind = nil
        }
        return kind.map { "“\(table)” is \($0), which PuggleDB doesn’t rebuild. Make the change another way, such as copying it into a new table yourself." }
    }

    // MARK: In place

    static func inPlace(_ model: Model, details: RelationalTableDetails, facts: SQLServerTableFacts?) -> RelationalChangePlan {
        let ref = details.object.ref
        let table = Text.qualified(ref)
        var notes: [String] = []
        let changes = changes(model)
        let survivors = Set(model.columns.compactMap(\.original?.name))
        let droppedColumns = details.columns.map(\.name).filter { !survivors.contains($0) }
        let byOriginal = Dictionary(changes.map { ($0.original.name, $0) }, uniquingKeysWith: { first, _ in first })
        // Columns whose dependents must be dropped first: altered in place, re-added, or dropped.
        var touched = Set(droppedColumns)
        for change in changes where change.altersInPlace || change.isReAdded { touched.insert(change.original.name) }
        // Computed columns that use a touched column are re-added too (and dropped for good when it goes).
        var computedDropped: [String] = []
        var computedReAdded: Set<String> = []
        for change in changes where change.wasComputed && !change.computedSwitch {
            guard let expression = change.original.computedExpression else { continue }
            if droppedColumns.contains(where: { Text.mentions(expression, column: $0) }) {
                computedDropped.append(change.original.name)
            } else if change.isReAdded || touched.contains(where: { $0 != change.original.name && Text.mentions(expression, column: $0) }) {
                computedReAdded.insert(change.original.name)
            }
        }
        touched.formUnion(computedReAdded)
        touched.formUnion(computedDropped)
        // A change that only lengthens a variable-length column keeps its indexes (not a primary key’s).
        func onlyGrows(_ change: ColumnChange) -> Bool {
            guard !change.baseTypeChanged, !change.nullabilityChanged, !change.collationChanged,
                  ["varchar", "nvarchar", "varbinary"].contains(Text.baseType(change.original.type.name)) else { return false }
            return length(change.column.draft.type) >= length(change.original.type.name)
        }
        func touches(_ column: String, keepsGrowing: Bool) -> Bool {
            guard touched.contains(column) else { return false }
            if keepsGrowing, let change = byOriginal[column], change.altersInPlace, onlyGrows(change), !change.isReAdded { return false }
            return true
        }

        // Original constraints and indexes, and what happens to each: kept, dropped, or dropped and made again.
        let finalConstraints = Dictionary(model.constraints.compactMap { constraint in constraint.originalName.map { ($0, constraint) } },
                                          uniquingKeysWith: { first, _ in first })
        var dropConstraints: [RelationalConstraint] = []
        var recreateConstraints: [Constraint] = []
        for original in details.constraints where [.primaryKey, .unique, .foreignKey, .check].contains(original.kind) {
            guard let final = finalConstraints[original.name] else {
                dropConstraints.append(original)
                continue
            }
            let usesDropped = original.columns.contains { droppedColumns.contains($0) }
                || (original.kind == .check && droppedColumns.contains { Text.mentions(original.definition, column: $0) })
            let isPrimary = original.kind == .primaryKey
            let touchedColumns = original.columns.contains { touches($0, keepsGrowing: !isPrimary && original.kind != .foreignKey) }
                || (original.kind == .check && touched.contains { Text.mentions(original.definition, column: $0) })
            if usesDropped {
                dropConstraints.append(original)
                notes.append("The constraint “\(original.name)” is dropped with the column it uses.")
            } else if touchedColumns {
                dropConstraints.append(original)
                recreateConstraints.append(final)
            }
        }
        let newConstraints = model.constraints.filter { $0.originalName == nil }
        let finalIndexes = Dictionary(model.indexes.compactMap { index in index.original.map { ($0.name, index) } }, uniquingKeysWith: { first, _ in first })
        var dropIndexes: [RelationalIndex] = []
        var recreateIndexes: [Index] = []
        let constraintNames = Set(details.constraints.map(\.name))
        for original in details.indexes where original.constraint == nil && !original.isPrimary && !constraintNames.contains(original.name) {
            guard let final = finalIndexes[original.name] else {
                dropIndexes.append(original)
                continue
            }
            let columns = original.keys.filter { !$0.isExpression }.map(\.column) + original.includedColumns
            let filterUses = original.predicate.map { predicate in touched.contains { Text.mentions(predicate, column: $0) } } ?? false
            if columns.contains(where: { droppedColumns.contains($0) }) {
                dropIndexes.append(original)
                notes.append("The index “\(original.name)” is dropped with the column it uses.")
            } else if columns.contains(where: { touches($0, keepsGrowing: true) }) || filterUses {
                dropIndexes.append(original)
                recreateIndexes.append(final)
            }
        }
        let newIndexes = model.indexes.filter { $0.original == nil }

        // Foreign keys in other tables that point at a key that’s dropped (and maybe made again).
        let droppedKeys = dropConstraints.filter { $0.kind == .primaryKey || $0.kind == .unique }
        let referencing = details.referencedBy.filter { reference in
            droppedKeys.contains { Set($0.columns) == Set(reference.referencedColumns) }
        }
        let recreatedKeyColumns = recreateConstraints.filter { $0.kind == .primaryKey || $0.kind == .unique }
            .compactMap { constraint in constraint.originalName.flatMap { name in details.constraints.first { $0.name == name }.map { Set($0.columns) } } }
        let restoredReferences = referencing.filter { reference in recreatedKeyColumns.contains(Set(reference.referencedColumns)) }
        for reference in referencing where !restoredReferences.contains(reference) {
            notes.append("The foreign key “\(reference.constraint)” in “\(reference.table.displayName)” points at a key that goes, so it’s dropped too.")
        }
        if !restoredReferences.isEmpty {
            notes.append("Foreign keys in other tables that point at the table’s key are dropped while it changes, and made again as they were: "
                         + restoredReferences.map { "“\($0.constraint)”" }.joined(separator: ", ") + ".")
        }
        let retyped = Set(changes.filter(\.typeChanged).map(\.original.name))
        for reference in restoredReferences where reference.referencedColumns.contains(where: retyped.contains) {
            notes.append("A foreign key’s columns must have the same type as the key it points at: change "
                         + reference.columns.map { "“\($0)”" }.joined(separator: ", ") + " in “\(reference.table.displayName)” too, "
                         + "or making “\(reference.constraint)” again fails.")
        }

        var statements: [String] = []
        // 1. What depends on the changing columns goes first.
        if !restoredReferences.isEmpty, facts == nil {
            statements.append(captureReferencingKeys(table: ref, names: restoredReferences.map(\.constraint), renames: renames(changes)))
        }
        for reference in referencing {
            statements.append("ALTER TABLE \(Text.qualified(reference.table)) DROP CONSTRAINT \(Text.quote(reference.constraint));")
        }
        for constraint in dropConstraints where constraint.kind == .foreignKey {
            statements.append("ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(constraint.name));")
        }
        for index in dropIndexes {
            statements.append("DROP INDEX \(Text.quote(index.name)) ON \(table);")
        }
        for constraint in dropConstraints where constraint.kind != .foreignKey {
            statements.append("ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(constraint.name));")
        }
        // Defaults that go, or must be made again around their column’s change.
        var recreateDefaults: [Column] = []
        for change in changes {
            guard let name = change.original.defaultConstraintName, change.original.defaultExpression != nil else {
                if change.column.draft.defaultExpression != nil, !change.isReAdded { recreateDefaults.append(change.column) }
                continue
            }
            let mustGo = change.defaultChanged || change.baseTypeChanged || change.isReAdded || change.column.isComputed
            if mustGo {
                statements.append("ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(name));")
                if change.column.draft.defaultExpression != nil, !change.isReAdded { recreateDefaults.append(change.column) }
            }
        }
        for column in details.columns where droppedColumns.contains(column.name) {
            if let name = column.defaultConstraintName, column.defaultExpression != nil {
                statements.append("ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(name));")
            }
        }
        // Statistics on columns that change or go would stop the change: drop them (the server makes its own again).
        let statisticsColumns = changes.filter { $0.altersInPlace && !onlyGrows($0) }.map(\.original.name) + droppedColumns
        if !statisticsColumns.isEmpty {
            statements.append(dropStatistics(table: ref, columns: statisticsColumns))
            if let facts {
                if facts.table.statistics.contains(where: { $0.columns.contains(where: statisticsColumns.contains) }) {
                    notes.append("Statistics made by hand on the changed columns are dropped first and made again after.")
                }
            } else {
                notes.append("Statistics on the changed columns are dropped first; SQL Server makes its own again as queries need them, "
                             + "but statistics made by hand on them aren’t made again.")
            }
        }
        // 2. Columns: computed columns that must go, dropped columns, renames, changes, new columns.
        for name in computedDropped + computedReAdded.sorted() where !droppedColumns.contains(name) {
            statements.append("ALTER TABLE \(table) DROP COLUMN \(Text.quote(name));")
        }
        for name in computedDropped where !droppedColumns.contains(name) {
            notes.append("The computed column “\(name)” uses a column that goes, so it goes too.")
        }
        for change in changes where change.isReAdded && !computedReAdded.contains(change.original.name) {
            statements.append("ALTER TABLE \(table) DROP COLUMN \(Text.quote(change.original.name));")
        }
        if !droppedColumns.isEmpty {
            statements.append("ALTER TABLE \(table) DROP COLUMN " + droppedColumns.map(Text.quote).joined(separator: ", ") + ";")
        }
        statements += renameStatements(changes.filter { $0.renamed && !$0.isReAdded && !computedReAdded.contains($0.original.name) }, table: ref)
        if changes.contains(where: \.renamed) {
            notes.append("SQL Server doesn’t change the text of views, procedures and functions that name a renamed column: change them by hand.")
        }
        for change in changes where change.altersInPlace {
            let column = change.column
            if change.nullabilityChanged, !column.draft.isNullable, let expression = column.draft.defaultExpression,
               !expression.lowercased().contains("newsequentialid") {
                statements.append("UPDATE \(table) SET \(Text.quote(column.name)) = \(Text.parenthesized(expression)) WHERE \(Text.quote(column.name)) IS NULL;")
                notes.append("Rows where “\(column.name)” is NULL get its default before it becomes NOT NULL.")
            }
            var definition = Text.quote(column.name) + " " + column.draft.type
            if let collation = column.draft.collation, !collation.isEmpty, ["char", "varchar", "nchar", "nvarchar", "text", "ntext"].contains(Text.baseType(column.draft.type)) {
                definition += " COLLATE " + collation
            }
            if column.isSparse { definition += " SPARSE" }
            definition += column.draft.isNullable ? " NULL" : " NOT NULL"
            statements.append("ALTER TABLE \(table) ALTER COLUMN \(definition);")
        }
        let reAdded = model.columns.filter { column in
            guard let original = column.original else { return false }
            return computedReAdded.contains(original.name) || byOriginal[original.name]?.isReAdded == true
        }
        for column in reAdded {
            statements.append("ALTER TABLE \(table) ADD " + SQLServerDDLStatements.columnDefinition(column.draft, sparse: column.isSparse) + ";")
            notes.append("“\(column.name)” is made again at the end of the table: SQL Server can’t change it in place.")
        }
        for column in model.columns where column.original == nil {
            statements += SQLServerDDLStatements.addColumn(column.draft, to: ref).prefix(1)
        }
        // 3. What was dropped comes back, and what’s new is added.
        for column in recreateDefaults {
            guard let expression = column.draft.defaultExpression else { continue }
            let name = column.draft.defaultConstraintName.map { "CONSTRAINT \(Text.quote($0)) " } ?? ""
            statements.append("ALTER TABLE \(table) ADD \(name)DEFAULT \(Text.parenthesized(expression)) FOR \(Text.quote(column.name));")
        }
        for column in reAdded where column.isComputed == false {
            if let expression = column.draft.defaultExpression {
                let name = column.draft.defaultConstraintName.map { "CONSTRAINT \(Text.quote($0)) " } ?? ""
                statements.append("ALTER TABLE \(table) ADD \(name)DEFAULT \(Text.parenthesized(expression)) FOR \(Text.quote(column.name));")
            }
        }
        let renameMap = renames(changes)
        for constraint in (recreateConstraints + newConstraints) where constraint.kind == .check {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        for constraint in (recreateConstraints + newConstraints) where constraint.kind == .primaryKey || constraint.kind == .unique {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        for index in recreateIndexes + newIndexes {
            statements += indexStatements(index, table: ref, facts: facts, renames: renameMap)
        }
        for constraint in (recreateConstraints + newConstraints) where constraint.kind == .foreignKey {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        if let facts, !statisticsColumns.isEmpty {
            // Statistics made by hand on the changed columns come back; those on dropped columns can’t.
            let renamed = renamedDefinition(facts.table, renames: renameMap)
            let gone = Set(droppedColumns.map { renameMap[$0] ?? $0 })
            let changed = Set(statisticsColumns.map { renameMap[$0] ?? $0 })
            var context = facts.context
            context.options.checkExistence = false
            for statistic in renamed.statistics where statistic.columns.contains(where: changed.contains) && !statistic.columns.contains(where: gone.contains) {
                statements.append(SQLServerTableScript.statistic(statistic, table: renamed, context: context))
            }
        }
        if !restoredReferences.isEmpty {
            if let facts {
                for reference in restoredReferences {
                    guard let key = facts.referencingKeys.first(where: { $0.key.name == reference.constraint }) else { continue }
                    statements += referencingKeyStatements(key, renames: renameMap, context: facts.context)
                }
            } else {
                statements.append(restoreReferencingKeys())
            }
        }
        // 4. Comments.
        if model.tableCommentChanged {
            statements.append(SQLServerScriptStatements.setProperty("MS_Description", value: model.tableComment ?? "",
                                                                    levels: .object(schema: ref.schema, type: "TABLE", name: ref.name)))
        }
        for column in model.columns {
            let change = column.original.flatMap { byOriginal[$0.name] }
            let readded = reAdded.contains { $0.name == column.name }
            guard column.original == nil ? column.draft.comment != nil : (change?.commentChanged == true || (readded && column.draft.comment != nil)) else { continue }
            statements.append(SQLServerScriptStatements.setProperty("MS_Description", value: column.draft.comment ?? "",
                                                                    levels: .object(schema: ref.schema, type: "TABLE", name: ref.name, part: ("COLUMN", column.name))))
        }
        return RelationalChangePlan(statements: statements, requiresRebuild: false, notes: notes, runsInTransaction: true)
    }

    /// The length a type allows, `max` the most: for telling a column that only grows.
    static func length(_ type: String) -> Int {
        let normalized = Text.normalizedType(type)
        guard let open = normalized.firstIndex(of: "("), let close = normalized.lastIndex(of: ")") else { return 1 }
        let inside = normalized[normalized.index(after: open)..<close]
        return inside == "max" ? Int.max : Int(inside.split(separator: ",").first ?? "") ?? 1
    }

    /// Old name → new name for renamed columns.
    static func renames(_ changes: [ColumnChange]) -> [String: String] {
        Dictionary(changes.filter(\.renamed).map { ($0.original.name, $0.column.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// `sp_rename` for each column; when a new name is another renamed column’s old one (a swap), every rename goes
    /// through a temporary name first.
    static func renameStatements(_ changes: [ColumnChange], table: RelationalObjectRef) -> [String] {
        func rename(_ from: String, _ to: String) -> String {
            Text.declaring { "EXEC sys.sp_rename @objname = \($0.text(Text.qualified(table, from))), @newname = \($0.text(to)), @objtype = N'COLUMN';" }
        }
        let oldNames = Set(changes.map(\.original.name))
        guard changes.contains(where: { oldNames.contains($0.column.name) }) else {
            return changes.map { rename($0.original.name, $0.column.name) }
        }
        let temporary = changes.enumerated().map { ($0.element, "puggledb_rename_\($0.offset + 1)") }
        return temporary.map { rename($0.0.original.name, $0.1) } + temporary.map { rename($0.1, $0.0.column.name) }
    }

    /// Drops the statistics made on any of the columns (not indexes’), found when the batch runs.
    static func dropStatistics(table: RelationalObjectRef, columns: [String]) -> String {
        let tableLiteral = Text.literal(Text.qualified(table))
        let names = columns.map(Text.literal).joined(separator: ", ")
        return """
            DECLARE @sql nvarchar(max) = N'';
            SELECT @sql += N'DROP STATISTICS ' + \(tableLiteral) + N'.' + QUOTENAME(s.name) + N';'
            FROM sys.stats AS s
            WHERE s.object_id = OBJECT_ID(\(tableLiteral)) AND NOT EXISTS (SELECT 1 FROM sys.indexes AS i WHERE i.object_id = s.object_id AND i.index_id = s.stats_id)
                AND EXISTS (SELECT 1 FROM sys.stats_columns AS sc JOIN sys.columns AS c ON c.object_id = sc.object_id AND c.column_id = sc.column_id
                    WHERE sc.object_id = s.object_id AND sc.stats_id = s.stats_id AND c.name IN (\(names)));
            EXEC sys.sp_executesql @sql;
            """
    }

    // MARK: Making constraints and indexes again

    static func constraintStatements(_ constraint: Constraint, table: RelationalObjectRef, facts: SQLServerTableFacts?, renames: [String: String]) -> [String] {
        if let facts, let original = constraint.originalName, constraint.name == original {
            let renamed = renamedDefinition(facts.table, renames: renames)
            if let key = renamed.foreignKeys.first(where: { $0.name == original }) {
                return SQLServerTableScript.foreignKey(key, table: renamed, context: facts.context)
            }
            if let check = renamed.checks.first(where: { $0.name == original }) {
                return SQLServerTableScript.check(check, table: renamed, context: facts.context)
            }
            if let index = renamed.indexes.first(where: { $0.isConstraint && $0.name == original }) {
                return ["ALTER TABLE \(Text.qualified(table)) ADD " + SQLServerTableScript.keyConstraint(index, table: renamed, context: facts.context) + ";"]
            }
        }
        let tableName = Text.qualified(table)
        let named = constraint.name.isEmpty ? "" : "CONSTRAINT \(Text.quote(constraint.name)) "
        switch constraint.kind {
        case .primaryKey, .unique:
            let clustered = constraint.isClustered.map { $0 ? " CLUSTERED" : " NONCLUSTERED" } ?? ""
            let columns = constraint.columns.map { Text.quote($0) + (constraint.descending.contains($0) ? " DESC" : "") }.joined(separator: ", ")
            return ["ALTER TABLE \(tableName) ADD \(named)\(constraint.kind == .primaryKey ? "PRIMARY KEY" : "UNIQUE")\(clustered) (\(columns));"]
        case .check:
            var statements = ["ALTER TABLE \(tableName)\(constraint.isTrusted ? "" : " WITH NOCHECK") ADD \(named)CHECK \(Text.parenthesized(constraint.expression ?? ""));"]
            if !constraint.isEnabled { statements.append("ALTER TABLE \(tableName) NOCHECK CONSTRAINT \(Text.quote(constraint.name));") }
            return statements
        case .foreignKey:
            guard let target = constraint.foreignKey else { return [] }
            var text = "ALTER TABLE \(tableName)\(constraint.isTrusted ? "" : " WITH NOCHECK") ADD \(named)FOREIGN KEY ("
                + constraint.columns.map(Text.quote).joined(separator: ", ") + ")\n    REFERENCES \(Text.qualified(target.table)) ("
                + target.columns.map { Text.quote(target.table == table ? renames[$0] ?? $0 : $0) }.joined(separator: ", ") + ")"
            if let action = SQLServerDDLStatements.action(constraint.onDelete) { text += "\n    ON DELETE " + action }
            if let action = SQLServerDDLStatements.action(constraint.onUpdate) { text += "\n    ON UPDATE " + action }
            var statements = [text + ";"]
            if !constraint.isEnabled { statements.append("ALTER TABLE \(tableName) NOCHECK CONSTRAINT \(Text.quote(constraint.name));") }
            return statements
        default:
            return []
        }
    }

    static func indexStatements(_ index: Index, table: RelationalObjectRef, facts: SQLServerTableFacts?, renames: [String: String]) -> [String] {
        if let draft = index.draft { return SQLServerDDLStatements.createIndex(draft, on: table) }
        guard let original = index.original else { return [] }
        if let facts {
            let renamed = renamedDefinition(facts.table, renames: renames)
            if let definition = renamed.indexes.first(where: { $0.name == original.name }) {
                return SQLServerTableScript.createIndex(definition, table: renamed, context: facts.context)
            }
        }
        let method = original.method.lowercased()
        if method.contains("spatial") || method.contains("xml") || method.contains("hash") || method.contains("vector") || method.contains("json") {
            let definition = original.definition.trimmingCharacters(in: .whitespacesAndNewlines)
            if definition.uppercased().hasPrefix("CREATE") || definition.uppercased().hasPrefix("ALTER") {
                return [definition.hasSuffix(";") ? definition : definition + ";"]
            }
        }
        let draft = RelationalIndexDraft(name: original.name, keys: original.keys.map { RelationalIndexKey(column: renames[$0.column] ?? $0.column,
                                                                                                           isDescending: $0.isDescending,
                                                                                                           isExpression: $0.isExpression) },
                                         includedColumns: original.includedColumns.map { renames[$0] ?? $0 }, isUnique: original.isUnique,
                                         isClustered: original.isClustered, method: original.method, predicate: original.predicate.map {
                                             renames.reduce($0) { $0.replacingOccurrences(of: Text.quote($1.key), with: Text.quote($1.value)) }
                                         })
        var statements = SQLServerDDLStatements.createIndex(draft, on: table)
        if !original.isValid { statements.append("ALTER INDEX \(Text.quote(original.name)) ON \(Text.qualified(table)) DISABLE;") }
        return statements
    }

    /// The facts’ definition with renamed columns under their new names.
    static func renamedDefinition(_ table: SQLServerTableDefinition, renames: [String: String]) -> SQLServerTableDefinition {
        guard !renames.isEmpty else { return table }
        var renamed = table
        for index in renamed.columns.indices { renamed.columns[index].name = renames[renamed.columns[index].name] ?? renamed.columns[index].name }
        for index in renamed.indexes.indices {
            for column in renamed.indexes[index].columns.indices {
                renamed.indexes[index].columns[column].name = renames[renamed.indexes[index].columns[column].name] ?? renamed.indexes[index].columns[column].name
            }
            renamed.indexes[index].filter = renamed.indexes[index].filter.map { rewrite($0, renames) }
        }
        for index in renamed.foreignKeys.indices {
            renamed.foreignKeys[index].columns = renamed.foreignKeys[index].columns.map { renames[$0] ?? $0 }
            if renamed.foreignKeys[index].referenced == renamed.qualifiedName {
                renamed.foreignKeys[index].referencedColumns = renamed.foreignKeys[index].referencedColumns.map { renames[$0] ?? $0 }
            }
        }
        for index in renamed.checks.indices { renamed.checks[index].definition = rewrite(renamed.checks[index].definition, renames) }
        for index in renamed.statistics.indices {
            renamed.statistics[index].columns = renamed.statistics[index].columns.map { renames[$0] ?? $0 }
        }
        for index in renamed.permissions.indices {
            renamed.permissions[index].column = renamed.permissions[index].column.map { renames[$0] ?? $0 }
        }
        return renamed
    }

    private static func rewrite(_ definition: String, _ renames: [String: String]) -> String {
        renames.reduce(definition) { $0.replacingOccurrences(of: Text.quote($1.key), with: Text.quote($1.value)) }
    }

    // MARK: Foreign keys in other tables

    /// Saves the foreign keys in other tables that point at the table (named), as the statements that make them again,
    /// in a temporary table, before they’re dropped: their actions and state come back exactly.
    static func captureReferencingKeys(table: RelationalObjectRef, names: [String], renames: [String: String]) -> String {
        let tableLiteral = Text.literal(Text.qualified(table))
        let referencedColumn = renames.isEmpty ? "COL_NAME(c.referenced_object_id, c.referenced_column_id)"
            : "CASE COL_NAME(c.referenced_object_id, c.referenced_column_id) "
                + renames.keys.sorted().map { "WHEN \(Text.literal($0)) THEN \(Text.literal(renames[$0] ?? $0)) " }.joined() + "ELSE COL_NAME(c.referenced_object_id, c.referenced_column_id) END"
        let nameList = names.map(Text.literal).joined(separator: ", ")
        return """
            IF OBJECT_ID(N'tempdb..#puggledb_foreign_keys') IS NOT NULL DROP TABLE #puggledb_foreign_keys;
            SELECT N'ALTER TABLE ' + QUOTENAME(OBJECT_SCHEMA_NAME(fk.parent_object_id)) + N'.' + QUOTENAME(OBJECT_NAME(fk.parent_object_id))
                + CASE WHEN fk.is_not_trusted = 1 THEN N' WITH NOCHECK' ELSE N'' END + N' ADD CONSTRAINT ' + QUOTENAME(fk.name) + N' FOREIGN KEY ('
                + (SELECT STRING_AGG(QUOTENAME(COL_NAME(c.parent_object_id, c.parent_column_id)), N', ') WITHIN GROUP (ORDER BY c.constraint_column_id)
                    FROM sys.foreign_key_columns AS c WHERE c.constraint_object_id = fk.object_id)
                + N') REFERENCES ' + \(tableLiteral) + N' ('
                + (SELECT STRING_AGG(QUOTENAME(\(referencedColumn)), N', ') WITHIN GROUP (ORDER BY c.constraint_column_id)
                    FROM sys.foreign_key_columns AS c WHERE c.constraint_object_id = fk.object_id) + N')'
                + CASE fk.delete_referential_action WHEN 1 THEN N' ON DELETE CASCADE' WHEN 2 THEN N' ON DELETE SET NULL' WHEN 3 THEN N' ON DELETE SET DEFAULT' ELSE N'' END
                + CASE fk.update_referential_action WHEN 1 THEN N' ON UPDATE CASCADE' WHEN 2 THEN N' ON UPDATE SET NULL' WHEN 3 THEN N' ON UPDATE SET DEFAULT' ELSE N'' END
                + CASE WHEN fk.is_not_for_replication = 1 THEN N' NOT FOR REPLICATION' ELSE N'' END + N';'
                + CASE WHEN fk.is_disabled = 1 THEN N' ALTER TABLE ' + QUOTENAME(OBJECT_SCHEMA_NAME(fk.parent_object_id)) + N'.'
                    + QUOTENAME(OBJECT_NAME(fk.parent_object_id)) + N' NOCHECK CONSTRAINT ' + QUOTENAME(fk.name) + N';' ELSE N'' END AS statement
            INTO #puggledb_foreign_keys
            FROM sys.foreign_keys AS fk
            WHERE fk.referenced_object_id = OBJECT_ID(\(tableLiteral)) AND fk.parent_object_id <> fk.referenced_object_id AND fk.name IN (\(nameList));
            """
    }

    /// Makes the saved foreign keys again, and forgets them.
    static func restoreReferencingKeys() -> String {
        """
        DECLARE @keys nvarchar(max) = N'';
        SELECT @keys += statement + NCHAR(10) FROM #puggledb_foreign_keys;
        EXEC sys.sp_executesql @keys;
        DROP TABLE #puggledb_foreign_keys;
        """
    }

    static func referencingKeyStatements(_ key: SQLServerTableFacts.ReferencingKey, renames: [String: String], context: SQLServerScriptContext) -> [String] {
        var foreignKey = key.key
        foreignKey.referencedColumns = foreignKey.referencedColumns.map { renames[$0] ?? $0 }
        let parent = SQLServerTableDefinition(source: .table, schema: key.table.schema, name: key.table.name, sets: [:])
        var options = context
        options.options.checkExistence = false
        return SQLServerTableScript.foreignKey(foreignKey, table: parent, context: options)
    }

    // MARK: Rebuild

    static func rebuild(_ model: Model, details: RelationalTableDetails, facts: SQLServerTableFacts?) -> RelationalChangePlan {
        let ref = details.object.ref
        let table = Text.qualified(ref)
        let temporaryName = "Tmp_" + String(ref.name.prefix(120))
        let temporary = Text.qualified(ref.schema, temporaryName)
        let changes = changes(model)
        let renameMap = renames(changes)
        var statements: [String] = []
        var notes = ["The table is copied into a new one with the changes, its rows kept, and the old one dropped, all in one transaction."]

        // Foreign keys other tables point at it with go first, and come back last.
        let referencing = details.referencedBy
        if !referencing.isEmpty {
            if facts == nil { statements.append(captureReferencingKeys(table: ref, names: referencing.map(\.constraint), renames: renameMap)) }
            for reference in referencing {
                statements.append("ALTER TABLE \(Text.qualified(reference.table)) DROP CONSTRAINT \(Text.quote(reference.constraint));")
            }
            notes.append("Foreign keys in other tables that point at the table are dropped and made again as they were: "
                         + referencing.map { "“\($0.constraint)” in “\($0.table.displayName)”" }.joined(separator: ", ") + ".")
        }
        // Defaults keep their names on the new table, so the old ones go first.
        for column in details.columns {
            if let name = column.defaultConstraintName, column.defaultExpression != nil {
                statements.append("ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(name));")
            }
        }
        // The new table.
        let definitions = model.columns.map { column -> String in
            if let facts, let original = column.original, let change = changes.first(where: { $0.original.name == original.name }),
               !change.typeChanged, !change.nullabilityChanged, !change.collationChanged, !change.identityChanged, !change.computedChanged, !change.computedSwitch,
               !change.rowVersionSwitch, var definition = facts.table.columns.first(where: { $0.name == original.name }) {
                definition.name = column.name
                definition.defaultDefinition = nil
                return SQLServerTableScript.columnDefinition(definition, table: facts.table, context: facts.context)
            }
            var draft = column.draft
            draft.defaultExpression = nil
            return SQLServerDDLStatements.columnDefinition(draft, sparse: column.isSparse)
        }
        var create = "CREATE TABLE \(temporary) (\n    " + definitions.joined(separator: ",\n    ") + "\n)"
        if let facts {
            if let space = SQLServerTableScript.tableDataSpace(facts.table, context: facts.context) { create += " " + space }
            if let lob = SQLServerTableScript.textImageSpace(facts.table, context: facts.context) { create += " TEXTIMAGE_ON " + Text.quote(lob) }
        }
        statements.append(create + ";")
        for column in model.columns {
            guard let expression = column.draft.defaultExpression, column.draft.identity == nil, !column.isComputed else { continue }
            let name = column.draft.defaultConstraintName.map { "CONSTRAINT \(Text.quote($0)) " } ?? ""
            statements.append("ALTER TABLE \(temporary) ADD \(name)DEFAULT \(Text.parenthesized(expression)) FOR \(Text.quote(column.name));")
        }
        // The rows.
        let copied = model.columns.filter { column in
            guard let original = column.original, !column.isComputed, !column.isRowVersion else { return false }
            return !original.isRowVersion
        }
        let identity = copied.first { $0.draft.identity != nil }
        if !copied.isEmpty {
            if identity != nil { statements.append("SET IDENTITY_INSERT \(temporary) ON;") }
            let targets = copied.map { Text.quote($0.name) }.joined(separator: ", ")
            let sources = copied.map { column -> String in
                guard let original = column.original else { return "NULL" }
                var source = Text.quote(original.name)
                if Text.normalizedType(original.type.name) != Text.normalizedType(column.draft.type) {
                    source = "CONVERT(\(column.draft.type), \(source))"
                }
                if original.isNullable, !column.draft.isNullable, let expression = column.draft.defaultExpression, !expression.lowercased().contains("newsequentialid") {
                    source = "ISNULL(\(source), \(Text.parenthesized(expression)))"
                }
                return source
            }.joined(separator: ", ")
            statements.append("INSERT INTO \(temporary) (\(targets))\nSELECT \(sources)\nFROM \(table) WITH (HOLDLOCK TABLOCKX);")
            if let identity {
                statements.append("SET IDENTITY_INSERT \(temporary) OFF;")
                if identity.original.map({ $0.identity != .none }) == true,
                   changes.first(where: { $0.column.name == identity.name })?.identityChanged == false {
                    // The new table goes on from where the old one was, not from its largest row (rows deleted at the end
                    // keep their numbers used). EXEC (…) joins only literals and variables, so the statement is built
                    // in a variable first; DBCC takes no expression either, so inside it a name one literal can’t hold
                    // is set in a variable of its own.
                    var start = "N'DBCC CHECKIDENT (' + \(Text.literal(Text.literal(temporary))) + N', RESEED, '"
                    if Text.splits(temporary) {
                        var inner = Text.variables()
                        let target = inner.text(temporary)
                        start = Text.literal(inner.statement("DBCC CHECKIDENT (\(target), RESEED, "))
                    }
                    statements.append("""
                        DECLARE @next numeric(38, 0) = IDENT_CURRENT(\(Text.literal(table)));
                        DECLARE @reseed nvarchar(max) = \(start) + CONVERT(nvarchar(40), @next) + N') WITH NO_INFOMSGS;';
                        IF @next IS NOT NULL
                            EXEC (@reseed);
                        """)
                } else {
                    notes.append("The identity column “\(identity.name)” keeps its values, and goes on after the largest one.")
                }
            }
        }
        statements.append("DROP TABLE \(table);")
        statements.append(Text.declaring { "EXEC sys.sp_rename @objname = \($0.text(temporary)), @newname = \($0.text(ref.name)), @objtype = N'OBJECT';" })

        // Keys, checks, indexes, foreign keys and triggers on the new table.
        for constraint in model.constraints where constraint.kind == .primaryKey || constraint.kind == .unique {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        for constraint in model.constraints where constraint.kind == .check {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        for index in model.indexes {
            statements += indexStatements(index, table: ref, facts: facts, renames: renameMap)
        }
        for constraint in model.constraints where constraint.kind == .foreignKey {
            statements += constraintStatements(constraint, table: ref, facts: facts, renames: renameMap)
        }
        statements += triggerStatements(details: details, facts: facts, renames: renameMap)
        if !referencing.isEmpty {
            if let facts {
                for key in facts.referencingKeys { statements += referencingKeyStatements(key, renames: renameMap, context: facts.context) }
            } else {
                statements.append(restoreReferencingKeys())
            }
        }
        // Comments, and what only the facts know.
        let survivors = Set(model.columns.compactMap(\.original?.name))
        if let facts {
            var renamed = renamedDefinition(facts.table, renames: renameMap)
            let droppedIDs = Set(facts.table.columns.filter { !survivors.contains($0.name) }.map(\.id))
            renamed.properties = renamed.properties.filter { !($0.classCode == 1 && $0.majorID == renamed.objectID && droppedIDs.contains($0.minorID)) }
            var context = facts.context
            context.options.checkExistence = false
            statements += SQLServerTableScript.properties(of: renamed, levelType: "TABLE", context: context)
            statements += renamed.statistics.filter { $0.columns.allSatisfy { column in model.columns.contains { $0.name == column } } }
                .map { SQLServerTableScript.statistic($0, table: renamed, context: context) }
            statements += renamed.permissions.filter { permission in permission.column.map { column in model.columns.contains { $0.name == column } } ?? true }
                .map { SQLServerScriptStatements.permission(state: $0.state, permission: $0.permission, on: table, column: $0.column, grantee: $0.grantee) }
            if renamed.lockEscalation != "TABLE" { statements.append("ALTER TABLE \(table) SET (LOCK_ESCALATION = \(renamed.lockEscalation));") }
            if renamed.changeTracking {
                statements.append("ALTER TABLE \(table) ENABLE CHANGE_TRACKING WITH (TRACK_COLUMNS_UPDATED = \(renamed.trackColumnsUpdated ? "ON" : "OFF"));")
                notes.append("Change tracking is turned on again, but what it had tracked so far is lost.")
            }
            if facts.table.isTrackedByCDC { notes.append("Change data capture stops for the table: enable it again afterwards.") }
            if !facts.schemaBoundDependents.isEmpty {
                notes.append("These are bound to the table with SCHEMABINDING and stop the rebuild until they’re dropped: "
                             + facts.schemaBoundDependents.map { "“\($0)”" }.joined(separator: ", ") + ".")
            }
            notes.append("Its permissions, extended properties, statistics and storage are made again.")
        } else {
            if let comment = model.tableComment {
                statements.append(SQLServerScriptStatements.addProperty("MS_Description", value: comment,
                                                                        levels: .object(schema: ref.schema, type: "TABLE", name: ref.name), checkExistence: false))
            }
            for column in model.columns {
                guard let comment = column.draft.comment else { continue }
                statements.append(SQLServerScriptStatements.addProperty("MS_Description", value: comment,
                                                                        levels: .object(schema: ref.schema, type: "TABLE", name: ref.name, part: ("COLUMN", column.name)),
                                                                        checkExistence: false))
            }
            notes.append("Its keys, checks, defaults, indexes, triggers and comments are made again.")
            notes.append("Permissions on the table, extended properties other than comments, statistics made by hand, change tracking, compression and "
                         + "its filegroup aren’t carried over, nor columns’ masks, ROWGUIDCOL and Always Encrypted settings.")
            notes.append("Views and functions bound to the table with SCHEMABINDING stop the rebuild until they’re dropped; change data capture stops for it.")
        }
        return RelationalChangePlan(statements: statements, requiresRebuild: true, notes: notes, runsInTransaction: true)
    }

    /// The table’s triggers again, each its own batch, then their state.
    static func triggerStatements(details: RelationalTableDetails, facts: SQLServerTableFacts?, renames: [String: String]) -> [String] {
        if let facts {
            let renamed = renamedDefinition(facts.table, renames: renames)
            var context = facts.context
            context.options.checkExistence = false
            var assembler = SQLServerScriptAssembler(current: .standard)
            for trigger in renamed.triggers { assembler.add(SQLServerTableScript.trigger(trigger, table: renamed, context: context)) }
            return assembler.finish()
        }
        let ref = details.object.ref
        let name = SQLServerQualifiedName(schema: ref.schema, name: ref.name)
        var statements: [String] = []
        for trigger in details.triggers {
            let definition = trigger.definition.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !definition.isEmpty else { continue }
            statements.append(SQLServerScriptModuleHeader.rewrite(definition, verb: .create, name: SQLServerQualifiedName(schema: ref.schema, name: trigger.name),
                                                            target: name) ?? definition)
            if !trigger.isEnabled { statements.append("DISABLE TRIGGER \(Text.qualified(ref.schema, trigger.name)) ON \(Text.qualified(ref));") }
        }
        return statements
    }
}
