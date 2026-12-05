import Foundation

/// A table's structure edits made the way SQLite can make them.
///
/// In place where ALTER TABLE allows it: renaming a column, adding one SQLite can add (no key, a constant default, NOT
/// NULL only with a default, a generated column only VIRTUAL), dropping one nothing else needs, and creating and
/// dropping indexes. These run as separate statements in one transaction.
///
/// Everything else is the rebuild SQLite documents, as one script: foreign keys off; in one transaction a new table
/// with the changes, the rows copied (rowids kept), the old table dropped, the new one renamed to its name, its indexes
/// and triggers made again from the statements SQLite keeps, renamed columns renamed (so indexes, triggers and views
/// follow), new indexes made, AUTOINCREMENT's last number kept, and the foreign keys checked; foreign keys on again.
/// A failure anywhere leaves the table as it was. A change that would lose data is refused with a sentence.
struct SQLiteTablePlanner {
    let details: RelationalTableDetails
    /// Whether the connection enforces foreign keys: a rebuild then turns them off while it runs and on again after,
    /// and checks the rows against them before it commits.
    let enforcesForeignKeys: Bool

    /// The prefix of the table a rebuild makes before it takes the table's name.
    static let rebuildPrefix = "puggledb_rebuild_"

    private var ref: RelationalObjectRef { details.object.ref }
    private var table: String { SQLiteNames.qualified(ref.database, ref.name) }

    func plan(_ edits: [RelationalTableEdit]) -> RelationalChangePlan {
        guard !edits.isEmpty else { return RelationalChangePlan() }
        let traits = details.object.traits
        if details.object.kind == .view { return Self.refusal("“\(ref.name)” is a view: SQLite changes a view by dropping it and creating it again.") }
        if traits.contains(.virtual) { return Self.refusal("“\(ref.name)” is a virtual table: its module sets its columns, so they can’t be changed.") }
        if traits.contains(.shadow) {
            return Self.refusal("“\(ref.name)” belongs to a virtual table, which keeps it up to date, so its structure can’t be changed.")
        }
        if traits.contains(.system) || ref.name.lowercased().hasPrefix("sqlite_") { return Self.refusal("SQLite keeps “\(ref.name)” itself, so it can’t be changed.") }
        guard let sql = details.definition, let definition = SQLiteTableDefinition(sql: sql) else {
            return Self.refusal("The table’s CREATE statement couldn’t be read, so its structure can’t be changed here.")
        }
        do {
            if let statements = try inPlace(edits, definition: definition) {
                return RelationalChangePlan(statements: statements, requiresRebuild: false, notes: [], runsInTransaction: true)
            }
            return try rebuild(edits, definition: definition)
        } catch let refusal as SQLitePlanRefusal {
            return Self.refusal(refusal.message)
        } catch {
            return Self.refusal(error.localizedDescription)
        }
    }

    static func refusal(_ message: String) -> RelationalChangePlan {
        RelationalChangePlan(statements: [], requiresRebuild: false, notes: [message], runsInTransaction: true)
    }

    // MARK: In place

    /// The ALTER TABLE, CREATE INDEX and DROP INDEX statements that make the edits, when every one of them can be made in
    /// place; nil when one needs a rebuild.
    private func inPlace(_ edits: [RelationalTableEdit], definition: SQLiteTableDefinition) throws -> [String]? {
        var statements: [String] = []
        var droppedIndexes: Set<String> = []
        // Each column's name now and in the table as it is (nil for one added here), following the edits.
        var names: [(current: String, original: String?)] = definition.columns.map { ($0.name, $0.name) }
        func position(_ name: String) -> Int? { names.firstIndex { SQLiteNames.same($0.current, name) } }
        for edit in edits {
            switch edit {
            case .renameColumn(let name, let newName):
                guard let index = position(name) else { throw SQLitePlanRefusal("The column “\(name)” isn’t in the table any more.") }
                statements.append("ALTER TABLE \(table) RENAME COLUMN \(SQLiteNames.quoted(names[index].current)) TO \(SQLiteNames.quoted(newName))")
                names[index].current = newName
            case .alterColumn(let name, let draft):
                guard let index = position(name) else { throw SQLitePlanRefusal("The column “\(name)” isn’t in the table any more.") }
                guard let original = names[index].original, let info = info(original), sameExceptName(draft, Self.draft(of: info)) else { return nil }
                if draft.name != names[index].current {
                    statements.append("ALTER TABLE \(table) RENAME COLUMN \(SQLiteNames.quoted(names[index].current)) TO \(SQLiteNames.quoted(draft.name))")
                    names[index].current = draft.name
                }
            case .addColumn(let draft):
                try checkDraft(draft, original: nil)
                guard canAddInPlace(draft) else { return nil }
                statements.append("ALTER TABLE \(table) ADD COLUMN " + SQLiteDDL.column(draft).definition)
                names.append((draft.name, nil))
            case .dropColumn(let name):
                guard let index = position(name) else { continue }
                if let original = names[index].original {
                    try checkDrop(original, definition: definition)
                    guard canDropInPlace(original, definition: definition, droppedIndexes: droppedIndexes) else { return nil }
                }
                statements.append("ALTER TABLE \(table) DROP COLUMN \(SQLiteNames.quoted(names[index].current))")
                names.remove(at: index)
            case .addIndex(let draft):
                statements.append(SQLiteDDL.createIndex(draft, schema: ref.database, table: ref.name))
            case .dropIndex(let name):
                guard let index = details.indexes.first(where: { SQLiteNames.same($0.name, name) }), !index.definition.isEmpty else { return nil }
                statements.append("DROP INDEX " + SQLiteNames.qualified(ref.database, index.name))
                droppedIndexes.insert(SQLiteNames.folded(index.name))
            case .moveColumn, .addConstraint, .dropConstraint, .setComment:
                return nil
            }
        }
        return statements
    }

    /// Whether ALTER TABLE ADD COLUMN takes the column: no key, a constant default (not CURRENT_… nor an expression),
    /// NOT NULL only with a default that isn't NULL, a generated column only VIRTUAL.
    private func canAddInPlace(_ draft: RelationalColumnDraft) -> Bool {
        guard draft.identity == nil else { return false }
        if draft.computedExpression != nil { return !draft.isPersisted }
        let value = SQLiteDDL.trimmed(draft.defaultExpression)
        if let value, !SQLiteDDL.isConstant(value, allowingCurrent: false) { return false }
        if !draft.isNullable { return value.map { $0.lowercased() != "null" } ?? false }
        return true
    }

    /// Whether ALTER TABLE DROP COLUMN takes the column: it isn't in a key, an index, another column's or the table's
    /// CHECK, one of the table's foreign keys, or a generated column's expression.
    private func canDropInPlace(_ name: String, definition: SQLiteTableDefinition, droppedIndexes: Set<String>) -> Bool {
        let written = SQLiteConstraintNames.written(definition)
        for constraint in written {
            switch constraint.kind {
            case .primaryKey, .unique, .foreignKey:
                if constraint.columns.contains(where: { SQLiteNames.same($0, name) }) { return false }
            case .check:
                let ownColumn: Bool = if case .column(let column, _) = constraint.place { SQLiteNames.same(definition.columns[column].name, name) } else { false }
                if !ownColumn, SQLiteConstraintText.mentions(constraint.expression ?? constraint.text, name) { return false }
            default:
                break
            }
        }
        if details.indexes.contains(where: { !droppedIndexes.contains(SQLiteNames.folded($0.name)) && uses($0, name) }) { return false }
        return !definition.columns.contains { column in
            !SQLiteNames.same(column.name, name) && column.constraint(.generated).map { SQLiteConstraintText.mentions($0.text, name) } == true
        }
    }

    // MARK: Refusals

    /// Refuses a draft SQLite can't have.
    private func checkDraft(_ draft: RelationalColumnDraft, original: String?) throws {
        guard !draft.name.trimmingCharacters(in: .whitespaces).isEmpty else { throw SQLitePlanRefusal("A column needs a name.") }
        if draft.identity != nil, draft.type.trimmingCharacters(in: .whitespaces).uppercased() != "INTEGER" {
            throw SQLitePlanRefusal("AUTOINCREMENT needs a column of type INTEGER, so “\(draft.name)” can’t have it as \(draft.type.isEmpty ? "a column without a type" : draft.type).")
        }
        if draft.identity != nil, details.columns.contains(where: { $0.isPrimaryKey && !SQLiteNames.same($0.name, original ?? "") }) {
            throw SQLitePlanRefusal("AUTOINCREMENT makes “\(draft.name)” the primary key, and the table has one already.")
        }
    }

    /// Refuses dropping a column that a rebuild can't drop either: one other tables' foreign keys refer to, one a
    /// trigger or a generated column uses, or a WITHOUT ROWID table's key.
    private func checkDrop(_ name: String, definition: SQLiteTableDefinition) throws {
        if let reference = details.referencedBy.first(where: { $0.referencedColumns.contains { SQLiteNames.same($0, name) } }) {
            throw SQLitePlanRefusal("“\(reference.table.name)” refers to “\(name)” with a foreign key, so it can’t be dropped: drop that foreign key first.")
        }
        if let trigger = details.triggers.first(where: { triggerUses($0, name) }) {
            throw SQLitePlanRefusal("The trigger “\(trigger.name)” uses “\(name)”, so it can’t be dropped: change or drop the trigger first.")
        }
        if let generated = definition.columns.first(where: { column in
            !SQLiteNames.same(column.name, name) && column.constraint(.generated).map { SQLiteConstraintText.mentions($0.text, name) } == true
        }) {
            throw SQLitePlanRefusal("The generated column “\(generated.name)” is computed from “\(name)”, so it can’t be dropped: change or drop “\(generated.name)” first.")
        }
        if definition.withoutRowID, SQLiteConstraintNames.written(definition).contains(where: { $0.kind == .primaryKey && $0.columns.contains { SQLiteNames.same($0, name) } }) {
            throw SQLitePlanRefusal("“\(name)” is in the primary key of a WITHOUT ROWID table, which needs one, so it can’t be dropped.")
        }
        if definition.columns.count == 1 { throw SQLitePlanRefusal("“\(name)” is the table’s only column, and a table needs one.") }
    }

    // MARK: Rebuild

    /// A column of the table a rebuild makes.
    private struct PlannedColumn {
        /// Its name in the new table: a kept column's own (so the indexes, triggers and views made again still find it),
        /// renamed at the end when it changes.
        var name: String
        var finalName: String
        /// Its name in the table now; nil for one added here.
        var original: String?
        var definition: SQLiteTableDefinition.Column
        /// The names the catalog gives the constraints written on it, by place among its constraints.
        var catalogNames: [String?]
        /// Whether its values are copied from the table now: false for a column added here or made generated.
        var copiesValues: Bool { original != nil && definition.constraint(.generated) == nil }
    }

    private struct PlannedConstraint {
        var constraint: SQLiteTableDefinition.TableConstraint
        var catalogName: String?
        /// Whether it's new: its rows are checked only when the edit asked.
        var checksExistingRows = true
    }

    private func rebuild(_ edits: [RelationalTableEdit], definition: SQLiteTableDefinition) throws -> RelationalChangePlan {
        let written = SQLiteConstraintNames.written(definition)
        var columns = definition.columns.map { column in
            PlannedColumn(name: column.name, finalName: column.name, original: column.name, definition: column, catalogNames: column.constraints.map { _ in nil })
        }
        var constraints = definition.constraints.map { PlannedConstraint(constraint: $0, catalogName: nil) }
        for constraint in written {
            switch constraint.place {
            case .column(let column, let index): columns[column].catalogNames[index] = constraint.name
            case .table(let index): constraints[index].catalogName = constraint.name
            }
        }
        var tableComment = definition.comment
        var dropped: [String] = []
        var droppedIndexes: Set<String> = []
        var addedIndexes: [RelationalIndexDraft] = []
        var notes: [String] = []
        var skipsChecks = false

        func position(_ name: String) -> Int? {
            columns.firstIndex { SQLiteNames.same($0.finalName, name) } ?? columns.firstIndex { $0.original.map { SQLiteNames.same($0, name) } == true }
        }
        /// A name in the new table for an added column that no other column has.
        func freeName(_ wanted: String) -> String {
            guard columns.contains(where: { SQLiteNames.same($0.name, wanted) }) else { return wanted }
            var number = 1
            while columns.contains(where: { SQLiteNames.same($0.name, "puggledb_new_\(number)") }) { number += 1 }
            return "puggledb_new_\(number)"
        }
        /// An expression written with the columns' names after the change, with the names the new table has.
        func modelNames(_ expression: String) -> String {
            let renamed = columns.filter { $0.name != $0.finalName }
            guard !renamed.isEmpty else { return expression }
            let source = SQLiteSource(expression)
            let tokens = source.tokens
            var result = ""
            var last = 0
            for (index, token) in tokens.enumerated() where token.kind == .word || token.kind == .quoted {
                guard let name = source.name(token), let column = renamed.first(where: { SQLiteNames.same($0.finalName, name) }) else { continue }
                if let next = tokens[(index + 1)...].first(where: { $0.kind != .comment }), source.isMark(next, "(") { continue }
                result += source.text(NSRange(location: last, length: token.location - last)) + SQLiteNames.quoted(column.name)
                last = token.end
            }
            return result + source.text(NSRange(location: last, length: source.units.count - last))
        }
        /// Takes a constraint away by the name the catalog gives it; false when there's none of that name.
        func dropConstraint(_ name: String) -> Bool {
            if let index = constraints.firstIndex(where: { $0.catalogName == name }) ?? constraints.firstIndex(where: { $0.catalogName.map { SQLiteNames.same($0, name) } == true }) {
                constraints.remove(at: index)
                return true
            }
            for column in columns.indices {
                if let index = columns[column].catalogNames.firstIndex(where: { $0.map { SQLiteNames.same($0, name) } == true }) {
                    columns[column].definition.constraints.remove(at: index)
                    columns[column].catalogNames.remove(at: index)
                    return true
                }
            }
            return false
        }

        for edit in edits {
            switch edit {
            case .addColumn(var draft):
                try checkDraft(draft, original: nil)
                draft.computedExpression = draft.computedExpression.map(modelNames)
                let column = SQLiteDDL.column(draft)
                columns.append(PlannedColumn(name: freeName(draft.name), finalName: draft.name, original: nil, definition: column,
                                             catalogNames: column.constraints.map { _ in nil }))
            case .alterColumn(let name, let draft):
                guard let index = position(name) else { throw SQLitePlanRefusal("The column “\(name)” isn’t in the table any more.") }
                try checkDraft(draft, original: columns[index].original)
                var mapped = draft
                mapped.computedExpression = draft.computedExpression.map(modelNames)
                try alter(&columns[index], to: mapped)
                columns[index].finalName = draft.name
            case .dropColumn(let name):
                guard let index = position(name) else { continue }
                if let original = columns[index].original {
                    try checkDrop(original, definition: definition)
                    dropped.append(original)
                }
                columns.remove(at: index)
                guard !columns.isEmpty else { throw SQLitePlanRefusal("A table needs at least one column.") }
            case .renameColumn(let name, let newName):
                guard let index = position(name) else { throw SQLitePlanRefusal("The column “\(name)” isn’t in the table any more.") }
                columns[index].finalName = newName
            case .moveColumn(let name, let target):
                guard let index = position(name) else { continue }
                let column = columns.remove(at: index)
                columns.insert(column, at: min(max(target, 0), columns.count))
            case .addConstraint(let draft):
                var mapped = draft
                mapped.expression = draft.expression.map(modelNames)
                mapped.columns = try draft.columns.map { name in
                    guard let index = position(name) else { throw SQLitePlanRefusal("The column “\(name)” isn’t in the table.") }
                    return columns[index].name
                }
                if var target = mapped.foreignKey, SQLiteNames.same(target.table.name, ref.name), target.table.database.isEmpty || SQLiteNames.same(target.table.database, ref.database) {
                    target.columns = target.columns.map { name in position(name).map { columns[$0].name } ?? name }
                    mapped.foreignKey = target
                }
                if draft.kind == .primaryKey, columns.contains(where: { $0.definition.constraint(.primaryKey) != nil })
                    || constraints.contains(where: { $0.constraint.kind == .primaryKey }) {
                    throw SQLitePlanRefusal("The table has a primary key already: drop it first.")
                }
                let constraint = try SQLiteDDL.tableConstraint(mapped, schema: ref.database).get()
                constraints.append(PlannedConstraint(constraint: constraint, catalogName: nil, checksExistingRows: draft.checksExistingRows))
                if !draft.checksExistingRows { skipsChecks = true }
            case .dropConstraint(let name):
                if dropConstraint(name) { continue }
                if let index = details.indexes.first(where: { SQLiteNames.same($0.name, name) }) {
                    if let owner = index.constraint, dropConstraint(owner) { continue }
                    if !index.definition.isEmpty {
                        droppedIndexes.insert(SQLiteNames.folded(index.name))
                        continue
                    }
                }
                throw SQLitePlanRefusal("The constraint “\(name)” isn’t in the table any more.")
            case .addIndex(let draft):
                addedIndexes.append(draft)
            case .dropIndex(let name):
                if let added = addedIndexes.firstIndex(where: { SQLiteNames.same($0.name, name) }) {
                    addedIndexes.remove(at: added)
                } else if let index = details.indexes.first(where: { SQLiteNames.same($0.name, name) }) {
                    if index.definition.isEmpty {
                        guard let owner = index.constraint, dropConstraint(owner) else {
                            throw SQLitePlanRefusal("“\(name)” is made by a constraint of the table: drop the constraint instead.")
                        }
                    } else {
                        droppedIndexes.insert(SQLiteNames.folded(index.name))
                    }
                }
            case .setComment(let column, let text):
                let comment = SQLiteDDL.trimmed(text)
                if let column {
                    guard let index = position(column) else { throw SQLitePlanRefusal("The column “\(column)” isn’t in the table any more.") }
                    columns[index].definition.comment = comment
                } else {
                    tableComment = comment
                }
            }
        }

        // What goes with a dropped column: keys and foreign keys it's in, checks that use it, and its indexes.
        for name in dropped {
            constraints.removeAll { planned in
                let text = planned.constraint.text
                let goes = switch planned.constraint.kind {
                case .primaryKey, .unique: SQLiteConstraintText.columnList(text).contains { SQLiteNames.same($0, name) }
                case .foreignKey: SQLiteConstraintText.foreignKey(text)?.columns.contains { SQLiteNames.same($0, name) } ?? false
                case .check: SQLiteConstraintText.mentions(text, name)
                }
                if goes { notes.append("The constraint “\(planned.catalogName ?? planned.constraint.name ?? text)” goes with “\(name)”.") }
                return goes
            }
            for column in columns.indices {
                for index in columns[column].definition.constraints.indices.reversed() where columns[column].definition.constraints[index].kind == .check {
                    guard SQLiteConstraintText.mentions(columns[column].definition.constraints[index].text, name) else { continue }
                    notes.append("The constraint “\(columns[column].catalogNames[index] ?? columns[column].definition.constraints[index].text)” goes with “\(name)”.")
                    columns[column].definition.constraints.remove(at: index)
                    columns[column].catalogNames.remove(at: index)
                }
            }
        }
        let hasPrimaryKey = columns.contains { $0.definition.constraint(.primaryKey) != nil } || constraints.contains { $0.constraint.kind == .primaryKey }
        if definition.withoutRowID, !hasPrimaryKey { throw SQLitePlanRefusal("A WITHOUT ROWID table needs a primary key, so its primary key can’t be dropped.") }

        // The new table and the rows copied into it, rowids kept.
        let newName = Self.rebuildPrefix + ref.name
        let newTable = SQLiteNames.qualified(ref.database, newName)
        let newDefinition = SQLiteTableDefinition(name: newName, columns: columns.map { column in
            var definition = column.definition
            definition.name = column.name
            return definition
        }, constraints: constraints.map(\.constraint), withoutRowID: definition.withoutRowID, isStrict: definition.isStrict, comment: tableComment)
        var targets = columns.filter(\.copiesValues).map { SQLiteNames.quoted($0.name) }
        var sources = columns.filter(\.copiesValues).compactMap { $0.original.map(SQLiteNames.quoted) }
        if let rowID = rowIDCopy(old: definition, new: newDefinition) {
            targets.insert(rowID.target, at: 0)
            sources.insert(rowID.source, at: 0)
        }
        var script: [String] = []
        if enforcesForeignKeys { script.append("PRAGMA foreign_keys = OFF") }
        script.append("BEGIN")
        script.append(newDefinition.sql(schema: ref.database, name: newName))
        if skipsChecks { script.append("PRAGMA ignore_check_constraints = ON") }
        if !targets.isEmpty {
            script.append("INSERT INTO \(newTable) (" + targets.joined(separator: ", ") + ")\n  SELECT " + sources.joined(separator: ", ") + " FROM " + table)
        }
        if skipsChecks { script.append("PRAGMA ignore_check_constraints = OFF") }
        let keepsSequence = Self.hasAutoIncrement(definition) && Self.hasAutoIncrement(newDefinition)
        if keepsSequence {
            let sequence = SQLiteNames.qualified(ref.database, "sqlite_sequence")
            script.append("DELETE FROM \(sequence) WHERE name = \(SQLiteNames.literal(newName))")
            script.append("INSERT INTO \(sequence) (name, seq) SELECT \(SQLiteNames.literal(newName)), seq FROM \(sequence) WHERE name = \(SQLiteNames.literal(ref.name))")
            notes.append("AUTOINCREMENT goes on from the last number it gave.")
        }
        script.append("DROP TABLE " + table)
        // Views that use the table name it while it's gone: the rename leaves them unread, as SQLite's own procedure
        // says, and they find the table again under its name.
        script.append("PRAGMA legacy_alter_table = ON")
        script.append("ALTER TABLE \(newTable) RENAME TO \(SQLiteNames.quoted(ref.name))")
        script.append("PRAGMA legacy_alter_table = OFF")

        // The table's indexes and triggers again, from what SQLite keeps of them.
        for index in details.indexes where !index.definition.isEmpty {
            if droppedIndexes.contains(SQLiteNames.folded(index.name)) { continue }
            if let name = dropped.first(where: { uses(index, $0) }) {
                notes.append("The index “\(index.name)” goes with “\(name)”.")
                continue
            }
            script.append(SQLiteDDL.inDatabase(index.definition, schema: ref.database))
        }
        for trigger in details.triggers {
            script.append(SQLiteDDL.inDatabase(trigger.definition, schema: ref.database))
        }
        let remade = details.indexes.filter { !$0.definition.isEmpty && !droppedIndexes.contains(SQLiteNames.folded($0.name)) }.count + details.triggers.count
        if remade > 0 { notes.append("The table’s indexes and triggers are made again as they were.") }

        // Renamed columns take their names, so indexes, triggers and views follow; then the new indexes.
        script += renames(columns.map { ($0.name, $0.finalName) })
        for index in addedIndexes { script.append(SQLiteDDL.createIndex(index, schema: ref.database, table: ref.name)) }

        if enforcesForeignKeys, !skipsChecks, let check = foreignKeyCheck(checksOwnKeys: !SQLiteConstraintNames.foreignKeys(of: newDefinition).isEmpty) {
            script += check
            notes.append("The rows are checked against the foreign keys before the change is kept.")
        }
        script.append("COMMIT")
        if enforcesForeignKeys { script.append("PRAGMA foreign_keys = ON") }
        notes.insert("SQLite can’t make this change in place, so the table is made again with it and its rows copied, in one transaction.", at: 0)
        if skipsChecks { notes.append("The rows already in the table aren’t checked against the new constraint.") }
        return RelationalChangePlan(statements: [script.joined(separator: ";\n")], requiresRebuild: true, notes: notes, runsInTransaction: true)
    }

    /// Makes a draft's changes to a column in a rebuild: its type, NOT NULL, DEFAULT, COLLATE, generated expression,
    /// AUTOINCREMENT and comment; its keys, checks and references stay as written.
    private func alter(_ column: inout PlannedColumn, to draft: RelationalColumnDraft) throws {
        guard let original = column.original else {
            // A column added here is written from the draft again.
            let name = column.definition.name
            column.definition = SQLiteDDL.column(draft)
            column.definition.name = name
            column.catalogNames = column.definition.constraints.map { _ in nil }
            return
        }
        if let info = info(original), info.computedExpression == nil, draft.computedExpression != nil {
            throw SQLitePlanRefusal("Making “\(original)” a generated column would replace the values it holds: add a generated column instead.")
        }
        var definition = column.definition
        let before = definition.constraints
        definition.type = draft.type.trimmingCharacters(in: .whitespacesAndNewlines)
        SQLiteDDL.apply(draft, to: &definition)
        definition.comment = SQLiteDDL.trimmed(draft.comment)
        if let key = definition.constraints.firstIndex(where: { $0.kind == .primaryKey }) {
            let text = definition.constraints[key].text
            let hasAutoIncrement = SQLiteConstraintText.isAutoIncrement(text)
            if draft.identity != nil, !hasAutoIncrement { definition.constraints[key].text = text + " AUTOINCREMENT" }
            if draft.identity == nil, hasAutoIncrement {
                let source = SQLiteSource(text)
                definition.constraints[key].text = source.codeTokens.filter { !source.isWord($0, "autoincrement") }.map { source.text(of: $0) }.joined(separator: " ")
            }
        } else if draft.identity != nil {
            definition.constraints.insert(.init(kind: .primaryKey, name: nil, text: "PRIMARY KEY AUTOINCREMENT"), at: 0)
        }
        // The catalog's names follow the constraints that stay.
        column.catalogNames = definition.constraints.map { constraint in
            before.firstIndex(of: constraint).flatMap { column.catalogNames.indices.contains($0) ? column.catalogNames[$0] : nil }
                ?? before.firstIndex { $0.kind == constraint.kind && $0.kind == .primaryKey }.flatMap { column.catalogNames[$0] }
        }
        column.definition = definition
    }

    /// The rowid copied with the rows when both tables have one that no column holds: from the old table's rowid (or the
    /// column that is it), into the new one's.
    private func rowIDCopy(old: SQLiteTableDefinition, new: SQLiteTableDefinition) -> (source: String, target: String)? {
        guard !old.withoutRowID, !new.withoutRowID, SQLiteRowID.aliasColumn(of: new) == nil else { return nil }
        let free = ["rowid", "_rowid_", "oid"]
        guard let source = SQLiteRowID.aliasColumn(of: old).map(SQLiteNames.quoted) ?? free.first(where: { name in !old.columns.contains { SQLiteNames.same($0.name, name) } }),
              let target = free.first(where: { name in !new.columns.contains { SQLiteNames.same($0.name, name) } }) else { return nil }
        return (source, target)
    }

    /// RENAME COLUMN statements that take each column from its name to its final one: through names of their own
    /// first when one would take a name another column has yet to give up.
    private func renames(_ pairs: [(name: String, final: String)]) -> [String] {
        let changing = pairs.filter { $0.name != $0.final }
        guard !changing.isEmpty else { return [] }
        let names = pairs.map(\.name)
        let collides = changing.contains { pair in names.contains { !SQLiteNames.same($0, pair.name) && SQLiteNames.same($0, pair.final) } }
        func rename(_ from: String, _ to: String) -> String {
            "ALTER TABLE \(table) RENAME COLUMN \(SQLiteNames.quoted(from)) TO \(SQLiteNames.quoted(to))"
        }
        guard collides else { return changing.map { rename($0.name, $0.final) } }
        let steps = changing.enumerated().map { (index, pair) in (pair, "puggledb_rename_\(index + 1)") }
        return steps.map { rename($0.0.name, $0.1) } + steps.map { rename($0.1, $0.0.final) }
    }

    /// Statements that stop the script with a sentence when rows of the table (when it has foreign keys), or of the
    /// tables whose foreign keys refer to it, don't match them: a temporary trigger raises it. Nil when no foreign key
    /// involves the table.
    private func foreignKeyCheck(checksOwnKeys: Bool) -> [String]? {
        let name = SQLiteNames.literal(ref.name)
        let schema = SQLiteNames.literal(ref.database)
        var referring: [String] = []
        for reference in details.referencedBy where !SQLiteNames.same(reference.table.name, ref.name) && SQLiteNames.same(reference.table.database, ref.database) {
            if !referring.contains(where: { SQLiteNames.same($0, reference.table.name) }) { referring.append(reference.table.name) }
        }
        let sentence = "'Rows of “' || f.\"table\" || '” would refer to rows of “' || f.parent || '” that aren’t there, so nothing was changed.'"
        var checks = referring.map { "SELECT \(sentence) FROM pragma_foreign_key_check(\(SQLiteNames.literal($0)), \(schema)) AS f WHERE f.parent = \(name) COLLATE NOCASE" }
        if checksOwnKeys { checks.insert("SELECT \(sentence) FROM pragma_foreign_key_check(\(name), \(schema)) AS f", at: 0) }
        guard !checks.isEmpty else { return nil }
        return [
            "CREATE TEMP TABLE puggledb_foreign_key_check (message TEXT)",
            "CREATE TEMP TRIGGER puggledb_foreign_key_check_raise BEFORE INSERT ON puggledb_foreign_key_check BEGIN SELECT RAISE(ABORT, new.message); END",
            "INSERT INTO temp.puggledb_foreign_key_check (message)\n  " + checks.joined(separator: "\n  UNION ALL ") + "\n  LIMIT 1",
            "DROP TABLE temp.puggledb_foreign_key_check",
        ]
    }

    // MARK: Helpers

    private func info(_ name: String) -> RelationalColumnInfo? {
        details.columns.first { SQLiteNames.same($0.name, name) }
    }

    /// The draft the structure forms start from for a column.
    static func draft(of info: RelationalColumnInfo) -> RelationalColumnDraft {
        var draft = RelationalColumnDraft(name: info.name, type: info.type.name, isNullable: info.isNullable, defaultExpression: info.defaultExpression,
                                          computedExpression: info.computedExpression, isPersisted: info.isPersisted, collation: info.collation, comment: info.comment)
        if info.identity != .none { draft.identity = .init(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1", isAlways: info.identity == .always) }
        return draft
    }

    /// Whether two drafts differ only in their names.
    private func sameExceptName(_ one: RelationalColumnDraft, _ other: RelationalColumnDraft) -> Bool {
        func text(_ value: String?) -> String { value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        return text(one.type) == text(other.type) && one.isNullable == other.isNullable && text(one.defaultExpression) == text(other.defaultExpression)
            && (one.identity != nil) == (other.identity != nil) && text(one.computedExpression) == text(other.computedExpression)
            && (one.computedExpression == nil || one.isPersisted == other.isPersisted) && text(one.collation).lowercased() == text(other.collation).lowercased()
            && text(one.comment) == text(other.comment)
    }

    /// Whether an index uses a column: as a key, in a key's expression, or in its WHERE.
    private func uses(_ index: RelationalIndex, _ name: String) -> Bool {
        if index.keys.contains(where: { $0.isExpression ? SQLiteConstraintText.mentions($0.column, name) : SQLiteNames.same($0.column, name) }) { return true }
        return index.predicate.map { SQLiteConstraintText.mentions($0, name) } ?? false
    }

    /// Whether a trigger's statement names a column (a bare name, or one after NEW., OLD. or the table's name).
    private func triggerUses(_ trigger: RelationalTrigger, _ name: String) -> Bool {
        let source = SQLiteSource(trigger.definition)
        let code = source.codeTokens
        for (index, token) in code.enumerated() where (token.kind == .word || token.kind == .quoted) && source.name(token).map({ SQLiteNames.same($0, name) }) == true {
            if index + 1 < code.count, source.isMark(code[index + 1], "(") { continue }
            guard index >= 2, source.isMark(code[index - 1], ".") else { return true }
            if let qualifier = source.name(code[index - 2]), ["new", "old"].contains(qualifier.lowercased()) || SQLiteNames.same(qualifier, ref.name) { return true }
        }
        return false
    }

    static func hasAutoIncrement(_ definition: SQLiteTableDefinition) -> Bool {
        definition.columns.contains { $0.constraint(.primaryKey).map { SQLiteConstraintText.isAutoIncrement($0.text) } == true }
    }
}
