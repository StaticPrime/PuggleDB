import Foundation

/// A Snowflake table's structure changes: made in place with ALTER TABLE where Snowflake can, else by a rebuild that
/// swaps a new table in.
///
/// In place: adding, dropping and renaming columns; making a VARCHAR longer or a NUMBER's precision larger (its scale
/// kept), or writing a type by another of its names; NOT NULL set or dropped; a default dropped, or set to a sequence's
/// next value; comments; primary keys, unique and foreign keys added or dropped; a hybrid table's indexes.
///
/// Anything else (moving a column, another change of type or of collation, an identity added, changed or taken away, a
/// default that isn't a sequence's) rebuilds the table: a new table with the changes takes the old one's grants
/// (`CREATE … LIKE … COPY GRANTS`, then `CREATE OR REPLACE … COPY GRANTS`), the rows are copied into it, it's swapped
/// in (`ALTER TABLE … SWAP WITH …`), and the old table, now under the new one's name, is dropped. Snowflake commits each
/// DDL statement on its own, so nothing runs in a transaction: a step that fails leaves the table as it was, with the
/// copy (`PUGGLEDB_REBUILD_…`) left behind until the swap.
struct SnowflakeTablePlanner {
    /// The prefix of the name the new table has until it's swapped in.
    static let rebuildPrefix = "PUGGLEDB_REBUILD_"

    let details: RelationalTableDetails

    private var ref: RelationalObjectRef { details.object.ref }
    private var table: String { SnowflakeNames.qualified(ref) }
    private var kind: SnowflakeTableKind { SnowflakeTableKind(details) }
    private var alterTable: String { "ALTER " + kind.alterWords + "TABLE " + table }

    func plan(_ edits: [RelationalTableEdit]) -> RelationalChangePlan {
        guard !edits.isEmpty else { return RelationalChangePlan(runsInTransaction: false) }
        let name = ref.name
        switch details.object.kind {
        case .view: return Self.refusal("“\(name)” is a view: change its query with CREATE OR REPLACE VIEW in a console.")
        case .materializedView: return Self.refusal("“\(name)” is a materialized view: change its query with CREATE OR REPLACE MATERIALIZED VIEW in a console.")
        case .externalTable: return Self.refusal("“\(name)” is an external table, whose columns are read from its files: change it with SQL in a console.")
        case .sequence, .synonym: return Self.refusal("“\(name)” has no columns to change.")
        case .table, .partitionedTable, .foreignTable: break
        }
        if kind == .dynamic {
            return Self.refusal("“\(name)” is a dynamic table, whose columns come from its query: change it with CREATE OR REPLACE DYNAMIC TABLE in a console.")
        }
        do {
            var state = State(details: details)
            if let statements = try inPlace(edits, state: &state) {
                return RelationalChangePlan(statements: statements, requiresRebuild: false, notes: state.notes, runsInTransaction: false)
            }
            return try rebuild(edits)
        } catch let refusal as SnowflakePlanRefusal {
            return Self.refusal(refusal.message)
        } catch {
            return Self.refusal(error.localizedDescription)
        }
    }

    static func refusal(_ message: String) -> RelationalChangePlan {
        RelationalChangePlan(statements: [], requiresRebuild: false, notes: [message], runsInTransaction: false)
    }

    // MARK: The table as the edits leave it

    /// A column as the edits leave it, with the column it was (nil for a new one).
    struct Column {
        var draft: RelationalColumnDraft
        var origin: String?
    }

    /// The table's columns, constraints and comment, edit by edit.
    struct State {
        var columns: [Column]
        var constraints: [RelationalConstraintDraft]
        var comment: String
        var notes: [String] = []

        init(details: RelationalTableDetails) {
            columns = details.columns.sorted { $0.position < $1.position }.map { info in
                let identity = info.identity == .none ? nil
                    : RelationalColumnDraft.Identity(seed: info.identitySeed ?? "1", increment: info.identityIncrement ?? "1")
                let draft = RelationalColumnDraft(name: info.name, type: info.type.name, isNullable: info.isNullable,
                                                  defaultExpression: identity == nil ? info.defaultExpression : nil, identity: identity,
                                                  collation: info.collation, comment: info.comment)
                return Column(draft: draft, origin: info.name)
            }
            constraints = details.constraints.filter { [.primaryKey, .unique, .foreignKey].contains($0.kind) }.map { constraint in
                RelationalConstraintDraft(name: constraint.name, kind: constraint.kind, columns: constraint.columns, foreignKey: constraint.foreignKey,
                                          onUpdate: constraint.onUpdate, onDelete: constraint.onDelete)
            }
            comment = details.object.comment ?? ""
        }

        func index(of name: String) -> Int? {
            columns.firstIndex { ScalarName.same($0.draft.name, name) }
        }

        /// The column named `name`, or a refusal saying it isn't there.
        func column(_ name: String) throws -> Column {
            guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
            return columns[index]
        }

        mutating func apply(_ edit: RelationalTableEdit) throws {
            switch edit {
            case .addColumn(let draft):
                columns.append(Column(draft: draft, origin: nil))
            case .alterColumn(let name, let draft):
                guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                rename(name, to: draft.name)
                columns[index].draft = draft
            case .dropColumn(let name):
                guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                columns.remove(at: index)
                let kept = constraints.filter { !$0.columns.contains { ScalarName.same($0, name) } }
                for constraint in constraints where !kept.contains(constraint) {
                    notes.append("The constraint “\(constraint.name)” used “\(name)”, so it goes with it.")
                }
                constraints = kept
            case .renameColumn(let name, let newName):
                guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                rename(name, to: newName)
                columns[index].draft.name = newName
            case .moveColumn(let name, let position):
                guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                let column = columns.remove(at: index)
                columns.insert(column, at: max(0, min(position, columns.count)))
            case .addConstraint(let constraint):
                switch constraint.kind {
                case .notNull:
                    for name in constraint.columns {
                        guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                        columns[index].draft.isNullable = false
                    }
                case .default:
                    for name in constraint.columns {
                        guard let index = index(of: name) else { throw SnowflakePlanRefusal(message: "The table has no column “\(name)”.") }
                        columns[index].draft.defaultExpression = constraint.expression
                    }
                case .check, .exclusion:
                    throw SnowflakePlanRefusal(message: "Snowflake has no CHECK constraints, so this one can’t be added.")
                case .primaryKey, .unique, .foreignKey:
                    constraints.append(constraint)
                }
            case .dropConstraint(let name):
                constraints.removeAll { ScalarName.same($0.name, name) }
            case .addIndex, .dropIndex:
                break
            case .setComment(let column, let text):
                if let column {
                    guard let index = index(of: column) else { throw SnowflakePlanRefusal(message: "The table has no column “\(column)”.") }
                    columns[index].draft.comment = text.isEmpty ? nil : text
                } else {
                    comment = text
                }
            }
        }

        /// A column's new name in the constraints that use it.
        private mutating func rename(_ name: String, to newName: String) {
            guard !ScalarName.same(name, newName) else { return }
            for index in constraints.indices {
                constraints[index].columns = constraints[index].columns.map { ScalarName.same($0, name) ? newName : $0 }
            }
        }
    }

    // MARK: In place

    /// The ALTER statements that make the edits, one after another; nil when one of them needs a rebuild.
    private func inPlace(_ edits: [RelationalTableEdit], state: inout State) throws -> [String]? {
        var statements: [String] = []
        for edit in edits {
            switch edit {
            case .addColumn(let draft):
                statements.append(alterTable + " ADD COLUMN " + SnowflakeDDL.column(draft))
            case .dropColumn(let name):
                statements.append(alterTable + " DROP COLUMN " + SnowflakeNames.quoted(name))
            case .renameColumn(let name, let newName):
                if !ScalarName.same(name, newName) {
                    statements.append(alterTable + " RENAME COLUMN " + SnowflakeNames.quoted(name) + " TO " + SnowflakeNames.quoted(newName))
                }
            case .moveColumn:
                return nil
            case .alterColumn(let name, let draft):
                guard let altered = alterColumn(try state.column(name).draft, to: draft) else { return nil }
                statements += altered
            case .addConstraint(let constraint):
                switch constraint.kind {
                case .notNull:
                    for column in constraint.columns {
                        statements.append(alterTable + " ALTER COLUMN " + SnowflakeNames.quoted(column) + " SET NOT NULL")
                    }
                case .default:
                    guard let expression = SnowflakeDDL.nonEmpty(constraint.expression), Self.isSequenceDefault(expression) else { return nil }
                    for column in constraint.columns {
                        statements.append(alterTable + " ALTER COLUMN " + SnowflakeNames.quoted(column) + " SET DEFAULT " + expression)
                    }
                case .check, .exclusion:
                    throw SnowflakePlanRefusal(message: "Snowflake has no CHECK constraints, so this one can’t be added.")
                case .primaryKey, .unique, .foreignKey:
                    guard let text = SnowflakeDDL.constraint(constraint) else {
                        throw SnowflakePlanRefusal(message: "The constraint needs its columns, and a foreign key the table it points at.")
                    }
                    statements.append(alterTable + " ADD " + text)
                }
            case .dropConstraint(let name):
                statements.append(alterTable + " DROP CONSTRAINT " + SnowflakeNames.quoted(name))
            case .addIndex(let index):
                guard kind == .hybrid else {
                    throw SnowflakePlanRefusal(message: "Only hybrid tables have indexes in Snowflake; a standard table is pruned by its clustering instead.")
                }
                var sql = "CREATE INDEX " + SnowflakeNames.quoted(index.name) + " ON " + table + " ("
                    + index.keys.map { $0.isExpression ? $0.column : SnowflakeNames.quoted($0.column) }.joined(separator: ", ") + ")"
                if !index.includedColumns.isEmpty { sql += " INCLUDE (" + index.includedColumns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")" }
                statements.append(sql)
            case .dropIndex(let name):
                statements.append("DROP INDEX " + table + "." + SnowflakeNames.quoted(name))
            case .setComment(let column, let text):
                if let column {
                    statements.append(alterTable + " ALTER COLUMN " + SnowflakeNames.quoted(column)
                        + (text.isEmpty ? " UNSET COMMENT" : " COMMENT " + SnowflakeNames.literal(text)))
                } else {
                    statements.append(alterTable + (text.isEmpty ? " UNSET COMMENT" : " SET COMMENT = " + SnowflakeNames.literal(text)))
                }
            }
            try state.apply(edit)
        }
        return statements
    }

    /// The statements that change a column in place, in order (its name first); nil when the change needs a rebuild.
    private func alterColumn(_ old: RelationalColumnDraft, to new: RelationalColumnDraft) -> [String]? {
        var statements: [String] = []
        if !ScalarName.same(old.name, new.name) {
            statements.append(alterTable + " RENAME COLUMN " + SnowflakeNames.quoted(old.name) + " TO " + SnowflakeNames.quoted(new.name))
        }
        let column = alterTable + " ALTER COLUMN " + SnowflakeNames.quoted(new.name)
        let oldType = SnowflakeColumnTypes.normalized(SnowflakeDDL.typeText(old.type))
        let newType = SnowflakeColumnTypes.normalized(SnowflakeDDL.typeText(new.type))
        if oldType != newType {
            guard Self.widens(old.type, to: new.type) else { return nil }
            statements.append(column + " SET DATA TYPE " + SnowflakeDDL.typeText(new.type))
        }
        guard (SnowflakeDDL.nonEmpty(old.collation) ?? "").lowercased() == (SnowflakeDDL.nonEmpty(new.collation) ?? "").lowercased(),
              old.identity.map(Self.identityKey) == new.identity.map(Self.identityKey) else { return nil }
        let oldDefault = new.identity == nil ? SnowflakeDDL.nonEmpty(old.defaultExpression) : nil
        let newDefault = new.identity == nil ? SnowflakeDDL.nonEmpty(new.defaultExpression) : nil
        if oldDefault != newDefault {
            if let newDefault {
                guard Self.isSequenceDefault(newDefault) else { return nil }
                statements.append(column + " SET DEFAULT " + newDefault)
            } else {
                statements.append(column + " DROP DEFAULT")
            }
        }
        if old.isNullable != new.isNullable {
            statements.append(column + (new.isNullable ? " DROP NOT NULL" : " SET NOT NULL"))
        }
        let oldComment = SnowflakeDDL.nonEmpty(old.comment)
        let newComment = SnowflakeDDL.nonEmpty(new.comment)
        if oldComment != newComment {
            statements.append(column + (newComment.map { " COMMENT " + SnowflakeNames.literal($0) } ?? " UNSET COMMENT"))
        }
        return statements
    }

    /// Whether Snowflake changes a column's type in place: a longer VARCHAR, or a NUMBER with a larger precision and
    /// the same scale.
    static func widens(_ old: String, to new: String) -> Bool {
        let before = SnowflakeColumnTypes.parse(SnowflakeDDL.typeText(old))
        let after = SnowflakeColumnTypes.parse(SnowflakeDDL.typeText(new))
        switch (before.base, after.base) {
        case (.varchar, .varchar):
            return (after.length ?? 16_777_216) >= (before.length ?? 16_777_216)
        case (.number, .number):
            return after.scale == before.scale && (after.precision ?? 38) >= (before.precision ?? 38)
        default:
            return false
        }
    }

    /// A default Snowflake sets on a column that exists: a sequence's next value (`SHOP.PUBLIC.IDS.NEXTVAL`).
    static func isSequenceDefault(_ expression: String) -> Bool {
        expression.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasSuffix(".NEXTVAL")
    }

    private static func identityKey(_ identity: RelationalColumnDraft.Identity) -> String {
        identity.seed.trimmingCharacters(in: .whitespaces) + "/" + identity.increment.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Rebuild

    private func rebuild(_ edits: [RelationalTableEdit]) throws -> RelationalChangePlan {
        switch kind {
        case .hybrid, .iceberg, .event:
            throw SnowflakePlanRefusal(message: "Snowflake can’t make this change to “\(ref.name)” in place, and a \(kind.rawValue.lowercased()) table "
                + "can’t be swapped for a rebuilt one: make the change with SQL in a console.")
        default:
            break
        }
        var state = State(details: details)
        for edit in edits {
            try state.apply(edit)
            if case .addIndex = edit {
                throw SnowflakePlanRefusal(message: "Only hybrid tables have indexes in Snowflake; a standard table is pruned by its clustering instead.")
            }
        }
        guard !state.columns.isEmpty else { throw SnowflakePlanRefusal(message: "A table needs at least one column.") }
        let copy = RelationalObjectRef(database: ref.database, schema: ref.schema, name: Self.rebuildPrefix + ref.name)
        let copyName = SnowflakeNames.qualified(copy)
        var statements = ["CREATE OR REPLACE " + kind.createWords + "TABLE " + copyName + " LIKE " + table + " COPY GRANTS"]
        statements.append(SnowflakeDDL.createTable(copy, columns: state.columns.map(\.draft), constraints: state.constraints, comment: state.comment,
                                                   kind: kind, orReplace: true, options: options, copyGrants: true))
        let carried = state.columns.compactMap { column -> (target: String, source: String)? in
            guard let origin = column.origin, let old = details.columns.first(where: { ScalarName.same($0.name, origin) }) else { return nil }
            let source = SnowflakeNames.quoted(origin)
            let sameType = SnowflakeColumnTypes.normalized(old.type.name) == SnowflakeColumnTypes.normalized(SnowflakeDDL.typeText(column.draft.type))
            return (SnowflakeNames.quoted(column.draft.name), sameType ? source : "CAST(" + source + " AS " + SnowflakeDDL.typeText(column.draft.type) + ")")
        }
        if !carried.isEmpty {
            statements.append("INSERT INTO " + copyName + " (" + carried.map(\.target).joined(separator: ", ") + ") SELECT "
                + carried.map(\.source).joined(separator: ", ") + " FROM " + table)
        }
        statements.append("ALTER TABLE " + table + " SWAP WITH " + copyName)
        statements.append("DROP TABLE " + copyName)

        var notes = ["Snowflake can’t make this change in place, so a new table is made with it and the rows copied in, then it’s swapped in for "
            + "“\(ref.name)” and the old table dropped. Each step commits on its own: if one fails, “\(ref.name)” stays as it was."]
        notes.append("The table’s grants are copied to the new one; it belongs to the role that runs the change"
            + (details.object.owner.isEmpty ? "." : " (the old one belonged to \(details.object.owner))."))
        notes.append("Time Travel can’t reach back past the change: the old table’s history goes with it, which UNDROP TABLE can bring back as "
            + "“\(copy.name)” while it’s kept.")
        notes.append("Streams on “\(ref.name)” stop working, and masking and row access policies, tags and search optimization aren’t copied: "
            + "set them up again.")
        if state.columns.contains(where: { $0.draft.identity != nil && $0.origin != nil }) {
            notes.append("Identity columns keep their values, but their numbering starts again from START: set START past the largest value, "
                + "or new rows may repeat values.")
        }
        if !details.referencedBy.isEmpty {
            notes.append("Other tables’ foreign keys that point at “\(ref.name)” may go with the old table: check them afterwards.")
        }
        notes += state.notes
        return RelationalChangePlan(statements: statements, requiresRebuild: true, notes: notes, runsInTransaction: false)
    }

    /// The table's options a rebuild keeps: its clustering key, Time Travel's retention and change tracking.
    private var options: [String] {
        var options: [String] = []
        if let key = SnowflakeDDL.nonEmpty(details.properties[SnowflakeTableProperties.clusteringKey]) {
            var expressions = key
            if expressions.uppercased().hasPrefix("LINEAR("), expressions.hasSuffix(")") {
                expressions = String(expressions.dropFirst("LINEAR(".count).dropLast())
            }
            options.append("CLUSTER BY (" + expressions + ")")
        }
        if let days = details.properties[SnowflakeTableProperties.retentionDays].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            options.append("DATA_RETENTION_TIME_IN_DAYS = \(days)")
        }
        if details.properties[SnowflakeTableProperties.changeTracking]?.uppercased() == "ON" {
            options.append("CHANGE_TRACKING = TRUE")
        }
        return options
    }
}

/// Why a change can't be planned, in a sentence.
struct SnowflakePlanRefusal: Error {
    let message: String
}
