import Foundation

/// An Amazon Redshift table's structure changes (dg/r_ALTER_TABLE.html): made in place where Redshift can, else by a
/// rebuild that keeps the rows, a deep copy (dg/performing-a-deep-copy.html).
///
/// In place, each change its own ALTER TABLE: adding a column without an identity, dropping one (the keys that use it
/// go first), renaming one, making a VARCHAR longer (one without a default, outside the table's keys), comments, and
/// primary, unique and foreign keys added or dropped.
/// **Redshift makes a VARCHAR longer only outside a transaction block**, so a plan with one runs its statements one at a
/// time; every other plan runs in one transaction.
///
/// Anything else rebuilds the table in one transaction: a copy with the changes is made with the table's layout
/// (distribution, sort key, encodings, BACKUP), the rows are copied in with INSERT … SELECT, the views over the table and
/// other tables' foreign keys to it are set aside, the table is dropped (never with CASCADE, so anything else that
/// depends on it stops the rebuild) and the copy is renamed in its place; then its keys, owner, comments and grants are
/// given back, and the foreign keys and views made again. Nothing is ever emptied with TRUNCATE, which would commit the
/// transaction. What the table's details don't say is read first (`RedshiftRebuildFacts`); without it, the plan is what
/// a form shows while it's filled in.
public struct RedshiftTablePlanner: Sendable {
    /// The prefix of the copy's name until it takes the table's.
    public static let rebuildPrefix = "puggledb_rebuild_"

    public let details: RelationalTableDetails
    public let names: RedshiftDDLNames
    /// What a rebuild keeps that the details don't say; nil writes the plan from the details alone.
    public let facts: RedshiftRebuildFacts?

    public init(details: RelationalTableDetails, names: RedshiftDDLNames = RedshiftDDLNames(), facts: RedshiftRebuildFacts? = nil) {
        self.details = details
        self.names = names
        self.facts = facts
    }

    /// The plan a dialect's session writes.
    public init(details: RelationalTableDetails, dialect: RedshiftDialect, facts: RedshiftRebuildFacts? = nil) {
        self.init(details: details, names: RedshiftDDLNames(dialect), facts: facts)
    }

    private var ref: RelationalObjectRef { details.object.ref }
    private var table: String { names.qualified(ref) }
    private var alter: RedshiftTableAlter { RedshiftTableAlter(ref, names: names) }

    /// The table's layout: the facts', else what its details say (`layout(of:)`); nil when neither says.
    var knownLayout: RedshiftTableLayout? { facts?.layout ?? Self.layout(of: details) }

    /// What a table's details say of its layout, with ENCODE AUTO when they don't say whether it has it: SHOW TABLE
    /// never writes it, and SVV_TABLE_INFO, which says, shows only a superuser, and only a table with rows. ENCODE AUTO
    /// is what Redshift gives a table unless told otherwise, and it starts from the encodings the columns have.
    public static func layout(of details: RelationalTableDetails) -> RedshiftTableLayout? {
        guard var layout = RedshiftTableLayout(details: details) else { return nil }
        if !knowsEncodeAuto(details) { layout.encodesAutomatically = true }
        return layout
    }

    /// Whether the details say whether the table has ENCODE AUTO (`RedshiftTableLayout.Property.encoding`).
    public static func knowsEncodeAuto(_ details: RelationalTableDetails) -> Bool {
        RedshiftDDLText.nonEmpty(details.properties[RedshiftTableLayout.Property.encoding]) != nil
    }

    // MARK: Plans

    /// The statements that make the edits: in place where Redshift can, else a rebuild.
    public func plan(_ edits: [RelationalTableEdit]) -> RelationalChangePlan {
        plan(edits, rebuilding: false)
    }

    /// The plan, rebuilt even when the edits could be made in place (`rebuilding`): what an import's widening runs inside
    /// its own transaction, where ALTER COLUMN … TYPE can't run.
    func plan(_ edits: [RelationalTableEdit], rebuilding: Bool) -> RelationalChangePlan {
        guard !edits.isEmpty else { return RelationalChangePlan() }
        let name = ref.name
        switch details.object.kind {
        case .view, .materializedView:
            return viewPlan(edits)
        case .externalTable, .foreignTable:
            return Self.refusal("“\(name)” is an external table, whose rows are files Redshift reads where they are: change it with ALTER TABLE in a console.")
        case .sequence, .synonym:
            return Self.refusal("“\(name)” has no columns to change.")
        case .table, .partitionedTable:
            break
        }
        do {
            if !rebuilding {
                var state = State(planner: self)
                if let statements = try inPlace(edits, state: &state) {
                    let alone = statements.contains(where: RedshiftDDLTransactions.runsAlone)
                    var notes = state.notes
                    if alone, let note = RedshiftDDLTransactions.oneAtATimeNote(for: statements) {
                        notes.insert(note, at: 0)
                    }
                    return RelationalChangePlan(statements: statements, requiresRebuild: false, notes: notes, runsInTransaction: !alone)
                }
            }
            return try rebuild(edits)
        } catch let refusal as RedshiftPlanRefusal {
            return Self.refusal(refusal.message)
        } catch {
            return Self.refusal(error.localizedDescription)
        }
    }

    /// A plan that runs nothing, saying why.
    static func refusal(_ message: String) -> RelationalChangePlan {
        RelationalChangePlan(statements: [], requiresRebuild: false, notes: [message], runsInTransaction: false)
    }

    /// A view's or materialized view's comments, which COMMENT ON changes; its query changes only in a console.
    private func viewPlan(_ edits: [RelationalTableEdit]) -> RelationalChangePlan {
        var statements: [String] = []
        for edit in edits {
            guard case .setComment(let column, let text) = edit else {
                return Self.refusal(details.object.kind == .materializedView
                    ? "“\(ref.name)” is a materialized view: change its query by making it again (DROP and CREATE MATERIALIZED VIEW) in a console."
                    : "“\(ref.name)” is a view: change its query with CREATE OR REPLACE VIEW in a console.")
            }
            if let column {
                statements.append(RedshiftDDL.comment(on: "COLUMN " + table + "." + names.quoted(column), text: text))
            } else {
                statements.append(RedshiftDDL.comment(on: "VIEW " + table, text: text))
            }
        }
        return RelationalChangePlan(statements: statements)
    }

    // MARK: The table as the edits leave it

    /// A column as the edits leave it, with the column it was (nil for a new one).
    struct Column: Hashable {
        var draft: RelationalColumnDraft
        var origin: String?
    }

    /// The table's columns, keys, comment and layout, edit by edit. Names typed for something new are folded as Redshift
    /// folds them, so they compare with the names Redshift keeps.
    struct State {
        var columns: [Column]
        var constraints: [RelationalConstraintDraft]
        var comment: String
        var layout: RedshiftTableLayout
        var notes: [String] = []
        let names: RedshiftDDLNames
        let details: RelationalTableDetails

        init(planner: RedshiftTablePlanner) {
            names = planner.names
            details = planner.details
            columns = planner.details.columns.enumerated().sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }.map { item in
                Column(draft: RedshiftTablePlanner.draft(of: item.element), origin: item.element.name)
            }
            constraints = planner.details.constraints.filter { [.primaryKey, .unique, .foreignKey].contains($0.kind) }.map { constraint in
                RelationalConstraintDraft(name: constraint.name, kind: constraint.kind, columns: constraint.columns, foreignKey: constraint.foreignKey)
            }
            comment = planner.details.object.comment ?? ""
            layout = planner.knownLayout ?? RedshiftTableLayout()
        }

        func index(of name: String) -> Int? {
            columns.firstIndex { ScalarName.same($0.draft.name, name) } ?? columns.firstIndex { ScalarName.same($0.draft.name, names.newName(name)) }
        }

        /// The column named `name`, or a refusal saying it isn't there.
        func column(_ name: String) throws -> Column {
            guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
            return columns[index]
        }

        /// The column the table had as `name`, as its details give it.
        func original(_ name: String) -> RelationalColumnInfo? {
            details.columns.first { ScalarName.same($0.name, name) }
        }

        mutating func apply(_ edit: RelationalTableEdit) throws {
            switch edit {
            case .addColumn(var draft):
                try RedshiftTablePlanner.check(draft)
                draft.name = names.newName(draft.name)
                guard index(of: draft.name) == nil else { throw RedshiftPlanRefusal("The table already has a column “\(draft.name)”.") }
                columns.append(Column(draft: draft, origin: nil))
            case .alterColumn(let name, var draft):
                try RedshiftTablePlanner.check(draft)
                guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                draft.name = names.newName(draft.name)
                rename(columns[index].draft.name, to: draft.name)
                columns[index].draft = draft
            case .dropColumn(let name):
                guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                let dropped = columns.remove(at: index).draft.name
                let kept = constraints.filter { !$0.columns.contains { ScalarName.same($0, dropped) } }
                for constraint in constraints where !kept.contains(constraint) {
                    notes.append(constraint.name.isEmpty ? "A key used “\(dropped)”, so it goes with it." : "The key “\(constraint.name)” used “\(dropped)”, so it goes with it.")
                }
                constraints = kept
                if layout.isDistributionKey(dropped) {
                    layout.distribution = .auto
                    notes.append("“\(dropped)” was the distribution key, so the table gets AUTO distribution.")
                }
                if layout.isSortKey(dropped) {
                    layout.sortKey = layout.sortKey.removing(dropped)
                    notes.append(layout.sortKey == .auto ? "“\(dropped)” was the sort key, so the table gets an AUTO sort key."
                        : "“\(dropped)” was in the sort key, so the key goes on without it.")
                }
                if let key = layout.encodings.keys.first(where: { ScalarName.same($0, dropped) }) { layout.encodings[key] = nil }
            case .renameColumn(let name, let newName):
                guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                let folded = names.newName(newName)
                guard RedshiftDDLText.nonEmpty(folded) != nil else { throw RedshiftPlanRefusal("A column needs a name.") }
                rename(columns[index].draft.name, to: folded)
                columns[index].draft.name = folded
            case .moveColumn(let name, let position):
                guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                let column = columns.remove(at: index)
                columns.insert(column, at: max(0, min(position, columns.count)))
            case .addConstraint(let constraint):
                switch constraint.kind {
                case .notNull:
                    for name in constraint.columns {
                        guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                        columns[index].draft.isNullable = false
                    }
                case .default:
                    for name in constraint.columns {
                        guard let index = index(of: name) else { throw RedshiftPlanRefusal("The table has no column “\(name)”.") }
                        columns[index].draft.defaultExpression = constraint.expression
                    }
                case .check, .exclusion:
                    throw RedshiftPlanRefusal("Redshift has no CHECK constraints, so this one can’t be added.")
                case .primaryKey, .unique, .foreignKey:
                    var added = constraint
                    added.columns = constraint.columns.map(names.newName)
                    for column in added.columns where index(of: column) == nil { throw RedshiftPlanRefusal("The table has no column “\(column)”.") }
                    if (constraint.onUpdate ?? .noAction) != .noAction || (constraint.onDelete ?? .noAction) != .noAction {
                        notes.append("Redshift’s foreign keys take no ON UPDATE or ON DELETE action, so none is written.")
                    }
                    constraints.append(added)
                }
            case .dropConstraint(let name):
                if constraints.contains(where: { ScalarName.same($0.name, name) }) {
                    constraints.removeAll { ScalarName.same($0.name, name) }
                } else if let pseudo = details.constraints.first(where: { ScalarName.same($0.name, name) && [.notNull, .default].contains($0.kind) }) {
                    for column in pseudo.columns {
                        guard let index = index(of: column) else { continue }
                        if pseudo.kind == .notNull { columns[index].draft.isNullable = true } else { columns[index].draft.defaultExpression = nil }
                    }
                } else {
                    throw RedshiftPlanRefusal("The table has no key “\(name)”.")
                }
            case .addIndex, .dropIndex:
                throw RedshiftPlanRefusal("Redshift has no indexes: a table’s sort key keeps its rows in order. Change it in Storage.")
            case .setComment(let column, let text):
                if let column {
                    guard let index = index(of: column) else { throw RedshiftPlanRefusal("The table has no column “\(column)”.") }
                    columns[index].draft.comment = text.isEmpty ? nil : text
                } else {
                    comment = text
                }
            }
        }

        /// A column's new name in the keys and the layout that use it.
        private mutating func rename(_ name: String, to newName: String) {
            guard name != newName else { return }
            for index in constraints.indices {
                constraints[index].columns = constraints[index].columns.map { ScalarName.same($0, name) ? newName : $0 }
            }
            layout = layout.renaming(name, to: newName)
        }
    }

    /// A column as a draft, its identity read from the default Redshift keeps it as when the catalog didn't say.
    static func draft(of info: RelationalColumnInfo) -> RelationalColumnDraft {
        var identity: RelationalColumnDraft.Identity?
        switch info.identity {
        case .always: identity = RelationalColumnDraft.Identity(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1", isAlways: true)
        case .byDefault: identity = RelationalColumnDraft.Identity(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1", isAlways: false)
        case .none: identity = RedshiftTableDefinition.identity(inDefault: info.defaultExpression)
        }
        return RelationalColumnDraft(name: info.name, type: info.type.name, isNullable: info.isNullable,
                                     defaultExpression: identity == nil ? RedshiftDDLText.nonEmpty(info.defaultExpression) : nil, identity: identity,
                                     collation: RedshiftDDLText.nonEmpty(info.collation), comment: RedshiftDDLText.nonEmpty(info.comment))
    }

    /// What Redshift's columns can't be, refused in a sentence: computed, or a collation other than its two.
    static func check(_ draft: RelationalColumnDraft) throws {
        if RedshiftDDLText.nonEmpty(draft.computedExpression) != nil {
            throw RedshiftPlanRefusal("Redshift has no computed columns: “\(draft.name)” can have a default instead.")
        }
        if let collation = RedshiftDDLText.nonEmpty(draft.collation), RedshiftDDL.collation(collation) == nil {
            throw RedshiftPlanRefusal("A Redshift column’s collation is CASE_SENSITIVE or CASE_INSENSITIVE, not “\(collation)”.")
        }
        if RedshiftDDLText.nonEmpty(draft.name) == nil { throw RedshiftPlanRefusal("A column needs a name.") }
    }

    // MARK: In place

    /// The ALTER statements that make the edits, one after another; nil when one of them needs a rebuild.
    private func inPlace(_ edits: [RelationalTableEdit], state: inout State) throws -> [String]? {
        var statements: [String] = []
        for edit in edits {
            switch edit {
            case .addColumn(let draft):
                try Self.check(draft)
                guard draft.identity == nil else { return nil }
                statements.append(alter.addColumn(draft))
                if let comment = RedshiftDDLText.nonEmpty(draft.comment) {
                    statements.append(RedshiftDDL.comment(on: "COLUMN " + table + "." + names.quotedNew(draft.name), text: comment))
                }
            case .dropColumn(let name):
                let column = try state.column(name).draft.name
                guard state.columns.count > 1 else { throw RedshiftPlanRefusal("A table needs at least one column, so “\(column)” can’t be dropped.") }
                if state.layout.isDistributionKey(column) || state.layout.isSortKey(column) { return nil }
                for constraint in state.constraints where constraint.columns.contains(where: { ScalarName.same($0, column) }) {
                    guard let key = RedshiftDDLText.nonEmpty(constraint.name) else { return nil }
                    statements.append(alter.dropConstraint(key))
                }
                for reference in incomingKeys where reference.referencedColumns.contains(where: { ScalarName.same($0, column) }) {
                    statements.append(RedshiftTableAlter(reference.table, names: names).dropConstraint(reference.constraint))
                    state.notes.append("The foreign key “\(reference.constraint)” of “\(reference.table.name)” points at “\(column)”, so it’s dropped too.")
                }
                statements.append(alter.dropColumn(column))
            case .renameColumn(let name, let newName):
                let column = try state.column(name).draft.name
                if column != names.newName(newName) { statements.append(alter.renameColumn(column, to: newName)) }
            case .moveColumn:
                return nil
            case .alterColumn(let name, let draft):
                try Self.check(draft)
                guard let altered = alterInPlace(try state.column(name), to: draft, layout: state.layout, keys: state.constraints) else { return nil }
                statements += altered
            case .addConstraint(let constraint):
                switch constraint.kind {
                case .notNull, .default:
                    return nil
                case .check, .exclusion:
                    throw RedshiftPlanRefusal("Redshift has no CHECK constraints, so this one can’t be added.")
                case .primaryKey, .unique, .foreignKey:
                    guard let sql = alter.addConstraint(constraint) else {
                        throw RedshiftPlanRefusal("A key needs its columns, and a foreign key the table it points at.")
                    }
                    if (constraint.onUpdate ?? .noAction) != .noAction || (constraint.onDelete ?? .noAction) != .noAction {
                        state.notes.append("Redshift’s foreign keys take no ON UPDATE or ON DELETE action, so none is written.")
                    }
                    statements.append(sql)
                }
            case .dropConstraint(let name):
                if !state.constraints.contains(where: { ScalarName.same($0.name, name) }),
                   details.constraints.contains(where: { ScalarName.same($0.name, name) && [.notNull, .default].contains($0.kind) }) {
                    return nil
                }
                statements.append(alter.dropConstraint(name))
            case .addIndex, .dropIndex:
                throw RedshiftPlanRefusal("Redshift has no indexes: a table’s sort key keeps its rows in order. Change it in Storage.")
            case .setComment(let column, let text):
                if let column {
                    let name = try state.column(column).draft.name
                    statements.append(RedshiftDDL.comment(on: "COLUMN " + table + "." + names.quoted(name), text: text))
                } else {
                    statements.append(RedshiftDDL.comment(on: "TABLE " + table, text: text))
                }
            }
            try state.apply(edit)
        }
        return statements
    }

    /// The statements that change a column in place, its name first; nil when the change needs a rebuild: Redshift
    /// changes a column's name, comment and a VARCHAR's length in place, and nothing else. It makes a VARCHAR longer only
    /// when the column has no default, isn't in a distribution, sort, primary, unique or foreign key (another table's
    /// included), and has no BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K encoding (dg/r_ALTER_TABLE.html).
    private func alterInPlace(_ current: Column, to new: RelationalColumnDraft, layout: RedshiftTableLayout,
                              keys: [RelationalConstraintDraft]) -> [String]? {
        let old = current.draft
        let newName = names.newName(new.name)
        guard Self.identityKey(old.identity) == Self.identityKey(new.identity), old.isNullable == new.isNullable,
              RedshiftDDL.collation(old.collation) == RedshiftDDL.collation(new.collation) else { return nil }
        if new.identity == nil, RedshiftDDLText.nonEmpty(old.defaultExpression) != RedshiftDDLText.nonEmpty(new.defaultExpression) { return nil }
        var statements: [String] = []
        if old.name != newName { statements.append(alter.renameColumn(old.name, to: new.name)) }
        let oldType = RedshiftDDLType(RedshiftDDL.typeText(old.type))
        let newType = RedshiftDDLType(RedshiftDDL.typeText(new.type))
        if oldType != newType {
            let inKey = keys.contains { key in key.columns.contains { ScalarName.same($0, old.name) } }
                || incomingKeys.contains { reference in reference.referencedColumns.contains { ScalarName.same($0, old.name) } }
            guard newType.widens(oldType), RedshiftDDLText.nonEmpty(old.defaultExpression) == nil, !layout.isDistributionKey(old.name),
                  !layout.isSortKey(old.name), layout.encoding(of: old.name)?.allowsWidening ?? true, !inKey else { return nil }
            statements.append(alter.widen(newName, to: new.type))
        }
        if RedshiftDDLText.nonEmpty(old.comment) != RedshiftDDLText.nonEmpty(new.comment) {
            statements.append(RedshiftDDL.comment(on: "COLUMN " + table + "." + names.quoted(newName), text: RedshiftDDLText.nonEmpty(new.comment) ?? ""))
        }
        return statements
    }

    /// An identity's seed, step and kind, as they compare.
    private static func identityKey(_ identity: RelationalColumnDraft.Identity?) -> String? {
        identity.map { RedshiftDDL.number($0.seed) + "/" + RedshiftDDL.number($0.increment) + ($0.isAlways ? "/always" : "/default") }
    }

    /// Other tables' foreign keys that point at this one.
    private var incomingKeys: [RelationalConstraintReference] {
        details.referencedBy.filter { !(ScalarName.same($0.table.schema, ref.schema) && ScalarName.same($0.table.name, ref.name)) }
    }

    // MARK: Rebuild

    /// The identity columns whose values the copy keeps, by their names in the table: the ones whose numbering goes on
    /// past their values (`RedshiftRebuildFacts.identityRanges`).
    func carriedIdentityColumns(_ edits: [RelationalTableEdit]) -> [String] {
        var state = State(planner: self)
        for edit in edits {
            guard (try? state.apply(edit)) != nil else { return [] }
        }
        return state.columns.compactMap { column in column.draft.identity == nil ? nil : column.origin }
    }

    private func rebuild(_ edits: [RelationalTableEdit]) throws -> RelationalChangePlan {
        let name = ref.name
        if facts?.isTemporary == true || ref.schema.lowercased().hasPrefix("pg_temp") {
            throw RedshiftPlanRefusal("“\(name)” is a temporary table, which only the session that made it sees: make this change with SQL in that session’s console.")
        }
        var state = State(planner: self)
        for edit in edits { try state.apply(edit) }
        guard !state.columns.isEmpty else { throw RedshiftPlanRefusal("A table needs at least one column.") }
        var notes: [String] = []
        let copyColumns = try copyDrafts(state, notes: &notes)
        let layout = copyLayout(state, notes: &notes)

        let copy = RelationalObjectRef(database: ref.database, schema: ref.schema, name: RedshiftDDL.scratchName(Self.rebuildPrefix, for: ref.name))
        let copyName = names.qualified(copy)
        var statements = [RedshiftDDL.createTable(copy, columns: copyColumns, layout: layout, names: names)]
        if layout.sortKey == .none, let none = RedshiftTableAlter(copy, names: names).sortKey(.none) { statements.append(none) }

        // The rows, each kept column cast where its type changes.
        var mapping: [String: String] = [:]
        var targets: [String] = []
        var sources: [String] = []
        for column in state.columns {
            guard let origin = column.origin, let old = state.original(origin) else { continue }
            mapping[origin] = column.draft.name
            targets.append(names.quotedNew(column.draft.name))
            let source = names.quoted(origin)
            let before = RedshiftDDLType(RedshiftDDL.typeText(old.type.name))
            let after = RedshiftDDLType(RedshiftDDL.typeText(column.draft.type))
            let sameKind = before.base == after.base && (before.base != .other || before.other == after.other)
            sources.append(sameKind ? source : "CAST(" + source + " AS " + RedshiftDDL.typeText(column.draft.type) + ")")
            if !column.draft.isNullable, old.isNullable {
                notes.append("“\(column.draft.name)” becomes NOT NULL: a row without a value in it stops the change.")
            }
        }
        if targets.isEmpty {
            notes.append("No column the table has now is kept, so its rows aren’t.")
        } else {
            statements.append("INSERT INTO " + copyName + " (" + targets.joined(separator: ", ") + ")\nSELECT " + sources.joined(separator: ", ")
                + "\nFROM " + table)
        }

        // What depends on the table, set aside.
        let dependents = facts?.dependents ?? []
        for view in dependents.reversed() {
            statements.append("DROP " + (view.kind == .materializedView ? "MATERIALIZED VIEW " : "VIEW ") + names.qualified(view.ref))
        }
        let incoming = incomingKeys
        for reference in incoming {
            statements.append(RedshiftTableAlter(reference.table, names: names).dropConstraint(reference.constraint))
        }
        statements.append("DROP TABLE " + table)
        statements.append("ALTER TABLE " + copyName + " RENAME TO " + names.quoted(ref.name))

        // The table's keys, owner, comments and grants.
        let keys = state.constraints.filter { $0.kind != .foreignKey } + state.constraints.filter { $0.kind == .foreignKey }
        statements += keys.compactMap(alter.addConstraint)
        let owner = details.object.owner
        let user = facts?.user ?? ""
        if !owner.isEmpty, user.isEmpty || owner != user { statements.append(alter.owner(owner)) }
        if let comment = RedshiftDDLText.nonEmpty(state.comment) { statements.append(RedshiftDDL.comment(on: "TABLE " + table, text: comment)) }
        for column in state.columns {
            guard let comment = RedshiftDDLText.nonEmpty(column.draft.comment) else { continue }
            statements.append(RedshiftDDL.comment(on: "COLUMN " + table + "." + names.quotedNew(column.draft.name), text: comment))
        }
        for constraint in state.constraints {
            guard let key = RedshiftDDLText.nonEmpty(constraint.name),
                  let comment = details.constraints.first(where: { ScalarName.same($0.name, key) }).flatMap({ RedshiftDDLText.nonEmpty($0.comment) }) else { continue }
            statements.append(RedshiftDDL.comment(on: "CONSTRAINT " + names.quotedNew(key) + " ON " + table, text: comment))
        }
        if let grants = facts?.grants {
            statements += RedshiftGrantSQL.restoring(grants, on: .table(ref), owner: owner.isEmpty ? nil : owner) { old in
                mapping.first { ScalarName.same($0.key, old) }?.value
            }
        }

        // Other tables' foreign keys, and the views, made again.
        for reference in incoming {
            let columns = reference.referencedColumns.map { old in mapping.first { ScalarName.same($0.key, old) }?.value }
            let kept = columns.compactMap { $0 }
            guard kept.count == columns.count else {
                notes.append("The foreign key “\(reference.constraint)” of “\(reference.table.name)” points at a column that’s dropped, so it isn’t added again.")
                continue
            }
            let isKey = state.constraints.contains { constraint in
                constraint.kind != .foreignKey && constraint.columns.count == kept.count
                    && zip(constraint.columns, kept).allSatisfy { ScalarName.same($0, $1) }
            }
            guard isKey else {
                notes.append("The foreign key “\(reference.constraint)” of “\(reference.table.name)” needs a primary or unique key on what it points at, "
                    + "which “\(name)” won’t have, so it isn’t added again.")
                continue
            }
            let draft = RelationalConstraintDraft(name: reference.constraint, kind: .foreignKey, columns: reference.columns,
                                                  foreignKey: RelationalForeignKeyTarget(table: ref, columns: kept))
            if let sql = RedshiftTableAlter(reference.table, names: names).addConstraint(draft) { statements.append(sql) }
        }
        for view in dependents {
            statements += recreating(view, user: user)
        }

        return RelationalChangePlan(statements: statements, requiresRebuild: true,
                                    notes: rebuildNotes(state: state, layout: layout, dependents: dependents, incoming: incoming) + notes + state.notes
                                        + (facts?.notes ?? []),
                                    runsInTransaction: true, acknowledgment: facts.flatMap(Self.acknowledgment(for:)))
    }

    /// What a rebuild by someone who isn't a superuser (or who couldn't be told to be one) asks them to accept: SHOW
    /// GRANTS shows them only the grants to themselves and to roles they own or hold, so the others go with the old
    /// table (dg/r_SHOW_GRANTS.html, "Required permissions"). Nil for a superuser's.
    public static let grantsAcknowledgment = "Grants that SHOW GRANTS doesn’t list to you won’t be given back."

    /// The rebuild's `grantsAcknowledgment`, unless the facts say the user is a superuser.
    static func acknowledgment(for facts: RedshiftRebuildFacts) -> String? {
        facts.isSuperuser == true ? nil : grantsAcknowledgment
    }

    /// The copy's columns: an identity whose values the copy keeps is GENERATED BY DEFAULT, since an INSERT can't give
    /// IDENTITY values, and its numbering goes on past the values it has.
    private func copyDrafts(_ state: State, notes: inout [String]) throws -> [RelationalColumnDraft] {
        var drafts: [RelationalColumnDraft] = []
        for column in state.columns {
            var draft = column.draft
            if var identity = draft.identity {
                let type = RedshiftDDL.typeText(draft.type)
                guard RedshiftDDLType(type).canBeIdentity else {
                    throw RedshiftPlanRefusal("“\(draft.name)” is \(type): only an INTEGER or BIGINT column can be an identity column.")
                }
                guard let seed = RedshiftDDLText.wholeNumber(identity.seed).flatMap({ Int64($0) }),
                      let step = RedshiftDDLText.wholeNumber(identity.increment).flatMap({ Int64($0) }), step != 0 else {
                    throw RedshiftPlanRefusal("An identity column’s seed and step are whole numbers, and its step isn’t 0.")
                }
                if let origin = column.origin {
                    if identity.isAlways {
                        identity.isAlways = false
                        notes.append("“\(draft.name)” keeps its values, so the copy makes it GENERATED BY DEFAULT AS IDENTITY: Redshift doesn’t let "
                            + "rows give an IDENTITY column values.")
                    }
                    if let facts {
                        if let range = facts.identityRanges[origin] {
                            let next = step > 0 ? range.highest.addingReportingOverflow(step) : range.lowest.addingReportingOverflow(step)
                            if !next.overflow, step > 0 ? next.partialValue > seed : next.partialValue < seed {
                                identity.seed = String(next.partialValue)
                                notes.append("New rows in “\(draft.name)” are numbered from \(next.partialValue) on, after the values it has.")
                            }
                        }
                    } else {
                        notes.append("“\(draft.name)” keeps its values, and new rows are numbered from its seed again.")
                    }
                }
                draft.identity = identity
            }
            drafts.append(draft)
        }
        return drafts
    }

    /// The copy's layout: the table's, without keys on columns that can't be keys any more, and with every column's
    /// encoding when Redshift doesn't choose them (ENCODE AUTO) — its own where it still fits, else Redshift's first
    /// choice for its type.
    private func copyLayout(_ state: State, notes: inout [String]) -> RedshiftTableLayout {
        var layout = state.layout
        func type(of name: String) -> String? {
            state.columns.first { ScalarName.same($0.draft.name, name) }.map { RedshiftDDL.typeText($0.draft.type) }
        }
        if let key = layout.distribution.keyColumn, let keyType = type(of: key), !RedshiftDDLType(keyType).canBeKey {
            layout.distribution = .auto
            notes.append("“\(key)” can’t be the distribution key as \(keyType), so the table gets AUTO distribution.")
        }
        for column in layout.sortKey.columns {
            guard let columnType = type(of: column), !RedshiftDDLType(columnType).canBeKey else { continue }
            layout.sortKey = layout.sortKey.removing(column)
            notes.append(layout.sortKey == .auto ? "“\(column)” can’t be the sort key as \(columnType), so the table gets an AUTO sort key."
                : "“\(column)” can’t be in the sort key as \(columnType), so the key goes on without it.")
        }
        var encodings: [String: RedshiftEncoding] = [:]
        for column in state.columns {
            let name = column.draft.name
            let columnType = RedshiftDDL.typeText(column.draft.type)
            if let kept = layout.encoding(of: name), kept.fits(columnType) {
                encodings[name] = kept
            } else if !layout.encodesAutomatically {
                encodings[name] = RedshiftEncoding.initial(for: columnType, isSortKey: layout.isSortKey(name))
            }
        }
        layout.encodings = encodings
        return layout
    }

    /// A view made again as it was: its statement, owner (a materialized view is the user's), comments and grants.
    private func recreating(_ view: RedshiftDependentView, user: String) -> [String] {
        let name = names.qualified(view.ref)
        var statements = [view.definition]
        if view.kind == .view, !view.owner.isEmpty, user.isEmpty || view.owner != user {
            statements.append("ALTER TABLE " + name + " OWNER TO " + names.quoted(view.owner))
        }
        if let comment = view.comment { statements.append(RedshiftDDL.comment(on: "VIEW " + name, text: comment)) }
        for column in view.columnComments.keys.sorted() {
            statements.append(RedshiftDDL.comment(on: "COLUMN " + name + "." + names.quoted(column), text: view.columnComments[column] ?? ""))
        }
        let type: RedshiftGrantObjectType = view.kind == .materializedView ? .materializedView : .view
        statements += RedshiftGrantSQL.restoring(view.grants, on: .relation(type, view.ref), owner: view.owner.isEmpty ? nil : view.owner)
        return statements
    }

    /// What a rebuild does and keeps, in sentences, before the notes on single columns.
    private func rebuildNotes(state: State, layout: RedshiftTableLayout, dependents: [RedshiftDependentView],
                              incoming: [RelationalConstraintReference]) -> [String] {
        let name = ref.name
        var notes = ["Redshift can’t make this change to “\(name)” in place, so the table is rebuilt in one transaction: a copy with the change is made "
            + "and the rows copied into it, then “\(name)” is dropped and the copy takes its name. If a step fails, nothing changes."]
        notes.append("The copy takes as much room as “\(name)” until the old table is dropped, and copying takes as long as writing every row.")
        let guessesEncodeAuto = !(facts?.knowsEncodeAuto ?? Self.knowsEncodeAuto(details)) && layout.encodesAutomatically && !layout.encodings.isEmpty
        if let facts {
            if facts.layout != nil {
                notes.append("The table keeps its distribution, sort key, encodings and BACKUP setting.")
            }
            if facts.grants != nil {
                notes.append("Its owner, comments and grants are given back; grants as SHOW GRANTS lists them to you, so one you can’t see isn’t.")
            }
        } else {
            if knownLayout == nil { notes.append("The table’s distribution, sort key and encodings aren’t known here, so the copy gets Redshift’s AUTO ones.") }
            notes.append("Its grants and the views over it aren’t read here: the plan that runs reads them first.")
        }
        if guessesEncodeAuto {
            notes.append("Redshift doesn’t say whether “\(name)” has ENCODE AUTO, so the copy has it, as new tables do, starting with the encodings its "
                + "columns have now.")
        }
        if !dependents.isEmpty {
            let views = dependents.map { "“\($0.ref.name)”" }.joined(separator: ", ")
            notes.append("The views over it (\(views)) are dropped and made again from their SQL: one that uses a column that’s renamed or dropped stops the change.")
            if dependents.contains(where: { $0.kind == .materializedView }) {
                notes.append("Materialized views over it are computed again from the copy, and belong to you afterwards.")
            }
        }
        if !incoming.isEmpty {
            let tables = Array(Set(incoming.map(\.table.name))).sorted().map { "“\($0)”" }.joined(separator: ", ")
            notes.append("The foreign keys of \(tables) that point at it are dropped and added again.")
        }
        return notes
    }
}

extension RedshiftTablePlanner {
    /// The plan for the edits, with what it needs read from the server first (`RedshiftRebuildFacts`): the table's
    /// layout always, and for a rebuild its grants, the views over it and its identity columns' values.
    public static func plan(_ edits: [RelationalTableEdit], for details: RelationalTableDetails, dialect: RedshiftDialect,
                            session: any RelationalSession) async throws -> RelationalChangePlan {
        try await plan(edits, for: details, dialect: dialect, session: session, sources: .standard(dialect))
    }

    static func plan(_ edits: [RelationalTableEdit], for details: RelationalTableDetails, dialect: RedshiftDialect, session: any RelationalSession,
                     sources: RedshiftDDLSources) async throws -> RelationalChangePlan {
        guard !edits.isEmpty, details.object.kind == .table || details.object.kind == .partitionedTable else {
            return RedshiftTablePlanner(details: details, dialect: dialect).plan(edits)
        }
        let facts = try await RedshiftRebuildFacts.read(for: edits, details: details, dialect: dialect, session: session, sources: sources)
        return RedshiftTablePlanner(details: details, dialect: dialect, facts: facts).plan(edits)
    }
}

/// Why a change can't be planned, in a sentence.
struct RedshiftPlanRefusal: Error {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}
