import Foundation

/// The constraints a table's CREATE statement writes, each with the name the catalog gives it: its own (`CONSTRAINT
/// name`), or one that says what it is ("PRIMARY KEY", "UNIQUE (a, b)", "CHECK (price > 0)",
/// "FOREIGN KEY (customer_id) REFERENCES customers (id)"), the same every time the statement is read, so a structure edit
/// can find a constraint by the name the structure tab showed. Two that would get the same name get " 2", " 3" after it.
enum SQLiteConstraintNames {
    /// Where a constraint is written: on a column (the column's index, the constraint's index among its constraints),
    /// or among the table's constraints.
    enum Place: Hashable, Sendable {
        case column(Int, Int)
        case table(Int)
    }

    /// A constraint as the statement writes it.
    struct Written: Hashable, Sendable {
        var kind: RelationalConstraint.Kind
        var name: String
        /// Whether `name` is the constraint's own rather than made up.
        var isNamed: Bool
        /// A key's columns, a foreign key's columns in this table, the columns a CHECK mentions.
        var columns: [String]
        /// The constraint's text without its name: a column's REFERENCES as `FOREIGN KEY (column) REFERENCES …`.
        var text: String
        /// A CHECK's condition.
        var expression: String?
        var foreignKey: SQLiteConstraintText.ForeignKey?
        var place: Place
        var comment: String?
    }

    /// Every PRIMARY KEY, UNIQUE, CHECK and foreign key the statement writes, in the order it writes them.
    static func written(_ definition: SQLiteTableDefinition) -> [Written] {
        var found: [Written] = []
        for (columnIndex, column) in definition.columns.enumerated() {
            for (index, constraint) in column.constraints.enumerated() {
                let place = Place.column(columnIndex, index)
                switch constraint.kind {
                case .primaryKey:
                    found.append(Written(kind: .primaryKey, name: constraint.name ?? "PRIMARY KEY", isNamed: constraint.name != nil, columns: [column.name],
                                         text: constraint.text, place: place))
                case .unique:
                    found.append(Written(kind: .unique, name: constraint.name ?? unique([column.name]), isNamed: constraint.name != nil, columns: [column.name],
                                         text: constraint.text, place: place))
                case .check:
                    let expression = SQLiteConstraintText.parenthesized(constraint.text) ?? constraint.text
                    found.append(Written(kind: .check, name: constraint.name ?? check(expression), isNamed: constraint.name != nil, columns: [column.name],
                                         text: constraint.text, expression: expression, place: place))
                case .references:
                    guard let key = SQLiteConstraintText.foreignKey(constraint.text, column: column.name) else { continue }
                    found.append(Written(kind: .foreignKey, name: constraint.name ?? foreignKeyName(columns: key.columns, table: key.table, referenced: key.referencedColumns),
                                         isNamed: constraint.name != nil, columns: key.columns,
                                         text: "FOREIGN KEY (" + SQLiteNames.quoted(column.name) + ") " + constraint.text, foreignKey: key, place: place))
                default:
                    continue
                }
            }
        }
        for (index, constraint) in definition.constraints.enumerated() {
            let place = Place.table(index)
            switch constraint.kind {
            case .primaryKey:
                found.append(Written(kind: .primaryKey, name: constraint.name ?? "PRIMARY KEY", isNamed: constraint.name != nil,
                                     columns: SQLiteConstraintText.columnList(constraint.text), text: constraint.text, place: place, comment: constraint.comment))
            case .unique:
                let columns = SQLiteConstraintText.columnList(constraint.text)
                found.append(Written(kind: .unique, name: constraint.name ?? unique(columns), isNamed: constraint.name != nil, columns: columns,
                                     text: constraint.text, place: place, comment: constraint.comment))
            case .check:
                let expression = SQLiteConstraintText.parenthesized(constraint.text) ?? constraint.text
                let columns = definition.columns.map(\.name).filter { SQLiteConstraintText.mentions(expression, $0) }
                found.append(Written(kind: .check, name: constraint.name ?? check(expression), isNamed: constraint.name != nil, columns: columns,
                                     text: constraint.text, expression: expression, place: place, comment: constraint.comment))
            case .foreignKey:
                guard let key = SQLiteConstraintText.foreignKey(constraint.text) else { continue }
                found.append(Written(kind: .foreignKey, name: constraint.name ?? foreignKeyName(columns: key.columns, table: key.table, referenced: key.referencedColumns),
                                     isNamed: constraint.name != nil, columns: key.columns, text: constraint.text, foreignKey: key, place: place,
                                     comment: constraint.comment))
            }
        }
        var used: [String: Int] = [:]
        for index in found.indices {
            let folded = SQLiteNames.folded(found[index].name)
            used[folded, default: 0] += 1
            if let count = used[folded], count > 1 { found[index].name += " \(count)" }
        }
        return found
    }

    /// The foreign keys the statement writes.
    static func foreignKeys(of definition: SQLiteTableDefinition) -> [Written] {
        written(definition).filter { $0.kind == .foreignKey }
    }

    static func unique(_ columns: [String]) -> String {
        "UNIQUE (" + columns.map(SQLiteNames.quoted).joined(separator: ", ") + ")"
    }

    static func check(_ expression: String) -> String {
        "CHECK (" + expression.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") + ")"
    }

    /// "FOREIGN KEY (customer_id) REFERENCES customers (id)"; without the parent's columns when the key doesn't name them.
    static func foreignKeyName(columns: [String], table: String, referenced: [String]) -> String {
        var name = "FOREIGN KEY (" + columns.map(SQLiteNames.quoted).joined(separator: ", ") + ") REFERENCES " + SQLiteNames.quoted(table)
        if !referenced.isEmpty { name += " (" + referenced.map(SQLiteNames.quoted).joined(separator: ", ") + ")" }
        return name
    }
}

/// A table's constraints for the shared model: keys and checks from its statement, foreign keys from
/// `pragma_foreign_key_list` (actions, MATCH) with what the statement adds (names, DEFERRABLE, comments).
enum SQLiteCatalogConstraints {
    static func constraints(definition: SQLiteTableDefinition?, columns: [RelationalColumnInfo], foreignKeys: [SQLiteForeignKeyRow], schema: String)
        -> [RelationalConstraint] {
        var result: [RelationalConstraint] = []
        let written = definition.map(SQLiteConstraintNames.written) ?? []
        for constraint in written where constraint.kind != .foreignKey {
            result.append(RelationalConstraint(name: constraint.name, kind: constraint.kind, columns: constraint.columns,
                                               definition: constraint.kind == .check ? constraint.expression ?? constraint.text : constraint.text,
                                               comment: constraint.comment))
        }
        if definition == nil {
            let keys = columns.filter(\.isPrimaryKey).map(\.name)
            if !keys.isEmpty { result.append(RelationalConstraint(name: "PRIMARY KEY", kind: .primaryKey, columns: keys)) }
        }
        var groups = Dictionary(grouping: foreignKeys, by: \.id).sorted { $0.key < $1.key }.map(\.value)
        var used = Set(result.map { SQLiteNames.folded($0.name) })
        func constraint(_ rows: [SQLiteForeignKeyRow], written: SQLiteConstraintNames.Written?) -> RelationalConstraint {
            let first = rows[0]
            var name = written?.name ?? SQLiteConstraintNames.foreignKeyName(columns: rows.map(\.from), table: first.table,
                                                                            referenced: first.isImplicit ? [] : rows.compactMap(\.to))
            if written == nil, used.contains(SQLiteNames.folded(name)) {
                var count = 2
                while used.contains(SQLiteNames.folded(name + " \(count)")) { count += 1 }
                name += " \(count)"
            }
            used.insert(SQLiteNames.folded(name))
            let key = written?.foreignKey
            let text = written?.text ?? SQLiteConstraintNames.foreignKeyName(columns: rows.map(\.from), table: first.table, referenced: rows.compactMap(\.to))
                + Self.actions(first)
            return RelationalConstraint(name: name, kind: .foreignKey, columns: rows.map(\.from), definition: text,
                                        foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: schema, schema: "", name: first.table),
                                                                               columns: rows.map { $0.to ?? "" }),
                                        onUpdate: RelationalConstraint.Action(rawValue: first.onUpdate), onDelete: RelationalConstraint.Action(rawValue: first.onDelete),
                                        isDeferrable: key.map { $0.isDeferrable && $0.isInitiallyDeferred } ?? false, comment: written?.comment)
        }
        for key in written where key.kind == .foreignKey {
            guard let parts = key.foreignKey else { continue }
            let match = groups.firstIndex { rows in
                rows.map { SQLiteNames.folded($0.from) } == parts.columns.map(SQLiteNames.folded) && SQLiteNames.same(rows[0].table, parts.table)
            }
            guard let match else { continue }
            result.append(constraint(groups.remove(at: match), written: key))
        }
        for rows in groups where !rows.isEmpty { result.append(constraint(rows, written: nil)) }
        return result
    }

    /// " ON DELETE CASCADE" and the like, for what isn't NO ACTION.
    static func actions(_ row: SQLiteForeignKeyRow) -> String {
        var text = ""
        if row.onDelete != "NO ACTION" { text += " ON DELETE " + row.onDelete }
        if row.onUpdate != "NO ACTION" { text += " ON UPDATE " + row.onUpdate }
        return text
    }
}

/// Whether a table's rows have a column that is their rowid under another name.
enum SQLiteRowID {
    /// The INTEGER PRIMARY KEY column that is the table's rowid, or nil: the table's only key column, declared exactly
    /// `INTEGER`, in a table with a rowid, and not a column's `PRIMARY KEY DESC` (which SQLite doesn't make the rowid).
    static func aliasColumn(of definition: SQLiteTableDefinition) -> String? {
        guard !definition.withoutRowID else { return nil }
        var keys: [(column: String, isDescending: Bool)] = []
        for column in definition.columns {
            if let key = column.constraint(.primaryKey) { keys.append((column.name, SQLiteConstraintText.isDescending(key.text))) }
        }
        for constraint in definition.constraints where constraint.kind == .primaryKey {
            keys += SQLiteConstraintText.columnList(constraint.text).map { ($0, false) }
        }
        guard keys.count == 1, let key = keys.first, !key.isDescending, let column = definition.column(key.column),
              column.type.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("INTEGER") == .orderedSame else { return nil }
        return column.name
    }
}
