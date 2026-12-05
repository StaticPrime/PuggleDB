import Foundation

/// SQLite's structure statements written from the forms' drafts: column definitions, CREATE TABLE with its constraints,
/// CREATE INDEX, and the statements SQLite keeps given their database again so they're made in the right file.
enum SQLiteDDL {
    /// A column's definition from a form's draft: its type, PRIMARY KEY AUTOINCREMENT for an identity, NOT NULL,
    /// DEFAULT, COLLATE and a generated column's expression, with its comment.
    static func column(_ draft: RelationalColumnDraft) -> SQLiteTableDefinition.Column {
        var column = SQLiteTableDefinition.Column(name: draft.name, type: draft.type.trimmingCharacters(in: .whitespacesAndNewlines), constraints: [],
                                                  comment: trimmed(draft.comment))
        if draft.identity != nil { column.constraints.append(.init(kind: .primaryKey, name: nil, text: "PRIMARY KEY AUTOINCREMENT")) }
        apply(draft, to: &column)
        return column
    }

    /// Writes a draft's NOT NULL, DEFAULT, COLLATE and generated expression onto a column in place of its own, keeping its
    /// keys, checks and references as written.
    static func apply(_ draft: RelationalColumnDraft, to column: inout SQLiteTableDefinition.Column) {
        let replaced: Set<SQLiteTableDefinition.ColumnConstraintKind> = [.notNull, .null, .defaultValue, .collate, .generated]
        column.constraints.removeAll { replaced.contains($0.kind) }
        if !draft.isNullable { column.constraints.append(.init(kind: .notNull, name: nil, text: "NOT NULL")) }
        if let expression = trimmed(draft.computedExpression) {
            column.constraints.append(.init(kind: .generated, name: nil, text: "GENERATED ALWAYS AS (" + expression + ")" + (draft.isPersisted ? " STORED" : "")))
        } else if let value = trimmed(draft.defaultExpression) {
            column.constraints.append(.init(kind: .defaultValue, name: nil, text: "DEFAULT " + defaultText(value)))
        }
        if let collation = trimmed(draft.collation) { column.constraints.append(.init(kind: .collate, name: nil, text: "COLLATE " + SQLiteNames.quoted(collation))) }
    }

    /// A DEFAULT's value as SQLite takes it: a literal, a signed number, NULL, TRUE, FALSE and CURRENT_… as they are,
    /// anything else in parentheses.
    static func defaultText(_ expression: String) -> String {
        isConstant(expression) || isParenthesized(expression) ? expression : "(" + expression + ")"
    }

    /// Whether a DEFAULT is one ALTER TABLE ADD COLUMN takes: a literal, a signed number, NULL, TRUE or FALSE (not
    /// CURRENT_… nor an expression in parentheses).
    static func isConstant(_ expression: String, allowingCurrent: Bool = true) -> Bool {
        let source = SQLiteSource(expression)
        let code = source.codeTokens
        if code.count == 1, [.string, .number, .blob].contains(code[0].kind) { return true }
        if code.count == 1, let word = source.word(code[0]) {
            return ["null", "true", "false"].contains(word) || (allowingCurrent && ["current_time", "current_date", "current_timestamp"].contains(word))
        }
        return code.count == 2 && (source.isMark(code[0], "-") || source.isMark(code[0], "+")) && code[1].kind == .number
    }

    /// Whether the whole text is one parenthesized group.
    static func isParenthesized(_ text: String) -> Bool {
        let source = SQLiteSource(text)
        let code = source.codeTokens
        guard let first = code.first, source.isMark(first, "("), let last = code.last, source.isMark(last, ")") else { return false }
        var depth = 0
        for (index, token) in code.enumerated() {
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0 { return index == code.count - 1 }
        }
        return false
    }

    /// A table constraint from a form's draft, or why SQLite can't have it. Column names are written as given.
    static func tableConstraint(_ draft: RelationalConstraintDraft, schema: String) -> Result<SQLiteTableDefinition.TableConstraint, SQLitePlanRefusal> {
        let columns = "(" + draft.columns.map(SQLiteNames.quoted).joined(separator: ", ") + ")"
        let name = draft.name.trimmingCharacters(in: .whitespaces).isEmpty ? nil : draft.name
        switch draft.kind {
        case .primaryKey:
            return .success(.init(kind: .primaryKey, name: name, text: "PRIMARY KEY " + columns))
        case .unique:
            return .success(.init(kind: .unique, name: name, text: "UNIQUE " + columns))
        case .check:
            guard let expression = trimmed(draft.expression) else { return .failure(SQLitePlanRefusal("A CHECK constraint needs a condition.")) }
            return .success(.init(kind: .check, name: name, text: "CHECK (" + expression + ")"))
        case .foreignKey:
            guard let target = draft.foreignKey else { return .failure(SQLitePlanRefusal("A foreign key needs the table it refers to.")) }
            guard target.table.database.isEmpty || SQLiteNames.same(target.table.database, schema) else {
                return .failure(SQLitePlanRefusal("A foreign key can only refer to a table in its own database (“\(schema)”), not one in “\(target.table.database)”."))
            }
            var text = "FOREIGN KEY " + columns + " REFERENCES " + SQLiteNames.quoted(target.table.name)
            if !target.columns.isEmpty { text += " (" + target.columns.map(SQLiteNames.quoted).joined(separator: ", ") + ")" }
            if let action = draft.onUpdate, action != .noAction { text += " ON UPDATE " + action.rawValue }
            if let action = draft.onDelete, action != .noAction { text += " ON DELETE " + action.rawValue }
            if draft.isDeferrable { text += " DEFERRABLE INITIALLY DEFERRED" }
            return .success(.init(kind: .foreignKey, name: name, text: text))
        case .notNull, .default:
            return .failure(SQLitePlanRefusal("SQLite keeps NOT NULL and DEFAULT on the column: change the column instead."))
        case .exclusion:
            return .failure(SQLitePlanRefusal("SQLite has no exclusion constraints."))
        }
    }

    /// CREATE TABLE with columns, constraints, a comment, and WITHOUT ROWID and STRICT. A single-column primary key on an
    /// identity column is the column's own PRIMARY KEY AUTOINCREMENT.
    static func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], constraints: [RelationalConstraintDraft], comment: String,
                            withoutRowID: Bool, isStrict: Bool) -> String {
        let identities = Set(columns.filter { $0.identity != nil }.map { SQLiteNames.folded($0.name) })
        let tableConstraints = constraints.compactMap { draft -> SQLiteTableDefinition.TableConstraint? in
            if draft.kind == .primaryKey, draft.columns.count == 1, identities.contains(SQLiteNames.folded(draft.columns[0])) { return nil }
            return try? tableConstraint(draft, schema: object.database).get()
        }
        let definition = SQLiteTableDefinition(name: object.name, columns: columns.map(column), constraints: tableConstraints, withoutRowID: withoutRowID,
                                               isStrict: isStrict, comment: trimmed(comment))
        return definition.sql(schema: object.database.isEmpty ? nil : object.database, name: object.name)
    }

    /// CREATE [UNIQUE] INDEX database.name ON table (keys) [WHERE …]: expression keys as written, names quoted.
    static func createIndex(_ index: RelationalIndexDraft, schema: String, table: String, ifNotExists: Bool = false) -> String {
        let keys = index.keys.map { key in
            (key.isExpression ? key.column : SQLiteNames.quoted(key.column)) + (key.isDescending ? " DESC" : "")
        }
        var text = "CREATE " + (index.isUnique ? "UNIQUE " : "") + "INDEX " + (ifNotExists ? "IF NOT EXISTS " : "") + SQLiteNames.qualified(schema, index.name)
            + " ON " + SQLiteNames.quoted(table) + " (" + keys.joined(separator: ", ") + ")"
        if let predicate = trimmed(index.predicate) { text += " WHERE " + predicate }
        return text
    }

    /// A CREATE statement as SQLite keeps it (without its database, TEMP or IF NOT EXISTS) with the database before the
    /// object's name, so it's made in that database again (none for nil), and IF NOT EXISTS after CREATE … when
    /// `ifNotExists`. Tables, virtual tables, views, indexes and triggers.
    static func inDatabase(_ sql: String, schema: String?, ifNotExists: Bool = false) -> String {
        let source = SQLiteSource(sql)
        let code = source.codeTokens
        guard source.isWord(code.first, "create") else { return sql }
        let kinds: Set<String> = ["table", "index", "trigger", "view"]
        var index = 1
        var kindEnd = 1
        var hasIfNotExists = false
        while index < code.count, let word = source.word(code[index]),
              ["unique", "temp", "temporary", "virtual", "if", "not", "exists"].contains(word) || (kinds.contains(word) && kindEnd == 1) {
            if word == "if" { hasIfNotExists = true }
            if kinds.contains(word) { kindEnd = index + 1 }
            index += 1
        }
        guard index < code.count, kindEnd < code.count else { return sql }
        func text(_ from: Int, _ to: Int) -> String { source.text(NSRange(location: from, length: to - from)) }
        let isQualified = index + 1 < code.count && source.isMark(code[index + 1], ".")
        var result = text(0, code[kindEnd].location)
        if ifNotExists, !hasIfNotExists { result += "IF NOT EXISTS " }
        result += text(code[kindEnd].location, code[index].location)
        if let schema, !isQualified { result += SQLiteNames.quoted(schema) + "." }
        return result + text(code[index].location, source.units.count)
    }

    static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// Why SQLite can't make a change, in a sentence.
struct SQLitePlanRefusal: Error, Hashable, Sendable {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}
