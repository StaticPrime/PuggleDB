import Foundation

// SQLite's structure changes (ALTER TABLE where SQLite can, else a safe rebuild keeping indexes, triggers and views) and
// scripting, for the shared relational code.

extension SQLiteDialect {
    // MARK: Structure changes

    /// SQLite's column types for the forms; no index methods, cascading drops or online builds; names as long as wanted.
    public var ddlOptions: RelationalDDLOptions {
        RelationalDDLOptions(columnTypes: SQLiteVocabulary.columnTypes, indexMethods: [], dropsCascade: false, buildsIndexesOnline: false,
                             truncateOptions: [], maxIdentifierLength: 1024)
    }

    /// CREATE TABLE with the columns and the table's comment (on the line of its opening parenthesis, where SQLite keeps
    /// it). An identity column is the table's INTEGER PRIMARY KEY AUTOINCREMENT.
    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        createTable(object, columns: columns, constraints: [], comment: comment)
    }

    /// CREATE TABLE with its constraints too, and WITHOUT ROWID and STRICT: SQLite adds a key, a check or a foreign key
    /// to a table that exists only by making it again, so a new table (and a copy of one) is made with them at once.
    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], constraints: [RelationalConstraintDraft], comment: String,
                            withoutRowID: Bool = false, isStrict: Bool = false) -> [String] {
        [SQLiteDDL.createTable(object, columns: columns, constraints: constraints, comment: comment, withoutRowID: withoutRowID, isStrict: isStrict)]
    }

    /// ALTER TABLE … ADD COLUMN. SQLite refuses a column it can't add that way (a key, a default that isn't constant,
    /// NOT NULL without a default, a stored generated column): `plan` makes those with a rebuild.
    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        ["ALTER TABLE \(qualifiedName(object)) ADD COLUMN " + SQLiteDDL.column(column).definition]
    }

    /// RENAME COLUMN when only the name changes, else the rebuild `plan` makes.
    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        plan([.alterColumn(name: column.name, draft: edit)], for: details).statements
    }

    /// ALTER TABLE … DROP COLUMN. SQLite refuses to drop a column a key, an index, a check, a foreign key or a generated
    /// column uses: `plan` makes those with a rebuild.
    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        ["ALTER TABLE \(qualifiedName(object)) DROP COLUMN \(SQLiteNames.quoted(name))"]
    }

    /// CREATE [UNIQUE] INDEX database.name ON table (keys) [WHERE …].
    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        [SQLiteDDL.createIndex(index, schema: object.database, table: object.name)]
    }

    /// A UNIQUE constraint as the unique index SQLite would make for it. SQLite adds a primary key, a check or a foreign
    /// key only by making the table again, which needs its details: nothing here, `plan` makes those.
    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        guard constraint.kind == .unique, !constraint.columns.isEmpty else { return [] }
        let name = constraint.name.trimmingCharacters(in: .whitespaces).isEmpty ? ([object.name] + constraint.columns + ["unique"]).joined(separator: "_") : constraint.name
        let index = RelationalIndexDraft(name: name, keys: constraint.columns.map { RelationalIndexKey(column: $0) }, isUnique: true)
        return [SQLiteDDL.createIndex(index, schema: object.database, table: object.name)]
    }

    /// DROP TABLE, VIEW, INDEX or TRIGGER. A constraint goes only by making its table again (`plan`), and a database is
    /// detached rather than dropped: nothing for those.
    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        switch item {
        case .object(let object, let kind):
            return [(kind == .view ? "DROP VIEW " : "DROP TABLE ") + qualifiedName(object)]
        case .index(let table, let name):
            return ["DROP INDEX " + SQLiteNames.qualified(table.database, name)]
        case .trigger(let table, let name):
            return ["DROP TRIGGER " + SQLiteNames.qualified(table.database, name)]
        case .other(let kind, let database, _, let name, let parent) where kind == "index" || kind == "trigger":
            guard let database = database ?? parent?.database else { return [] }
            return ["DROP " + kind.uppercased() + " " + SQLiteNames.qualified(database, name)]
        case .routine, .constraint, .schema, .database, .other:
            return []
        }
    }

    /// ALTER TABLE … RENAME TO for a table (a virtual one too). SQLite can't rename a view, an index or a trigger: they
    /// are dropped and made again under the new name (Script As writes that), so nothing here.
    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        guard kind == .table else { return [] }
        return ["ALTER TABLE \(qualifiedName(object)) RENAME TO \(SQLiteNames.quoted(name))"]
    }

    /// DELETE FROM each table: SQLite's fast way to empty one. AUTOINCREMENT goes on from its last number. Several tables
    /// are emptied in one transaction with their foreign keys checked as it commits (`defer_foreign_keys`, which ends
    /// with the transaction), so a table can be emptied before the tables that point at it; rows left pointing at
    /// them from a table not emptied still stop it.
    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        let deletes = objects.map { "DELETE FROM " + qualifiedName($0) }
        return objects.count > 1 ? ["PRAGMA defer_foreign_keys = ON"] + deletes : deletes
    }

    /// Nothing: SQLite keeps comments only in a table's CREATE statement, which `plan` writes again with a comment
    /// (`.setComment`).
    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] { [] }

    /// Nothing: SQLite has no schemas inside a database file.
    public func createSchema(_ name: String, owner: String) -> [String] { [] }

    /// Nothing: a SQLite database is a file, created and attached by the connection rather than by SQL.
    public func createDatabase(_ name: String, options: [String: String]) -> [String] { [] }

    /// In place where ALTER TABLE can make the edits, else the rebuild SQLite documents, as one script that turns
    /// foreign keys off and on again around it (see `SQLiteTablePlanner`); refused with a sentence when it would lose
    /// data. Written for a connection that enforces foreign keys, as connections do unless told not to:
    /// `plan(_:for:session:)` asks the connection.
    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        SQLiteTablePlanner(details: table, enforcesForeignKeys: true).plan(edits)
    }

    /// `plan(_:for:)` for the session's connections: a rebuild leaves foreign keys alone, and doesn't check them, when
    /// they don't enforce them.
    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalChangePlan {
        let enforces = (session as? any SQLiteSession)?.profile.enforcesForeignKeys ?? true
        return SQLiteTablePlanner(details: table, enforcesForeignKeys: enforces).plan(edits)
    }

    // MARK: Scripting

    /// CREATE, DROP, DROP and CREATE for tables, views, indexes and triggers; SELECT for tables and views; INSERT,
    /// UPDATE and DELETE templates for tables. SQLite's own tables only SELECT.
    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { SQLiteScripter.kinds(for: target) }

    /// A script of the statements SQLite keeps, written back as they were with the object's database before its name.
    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        try await SQLiteScripter(session: session).script(kind, for: target, options: options)
    }

    /// Generate Scripts in dependency order (see `SQLiteScripter`), gathered.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        let script = SQLiteScriptText()
        try await scriptObjects(targets, options: options, session: session, progress: progress) { await script.append($0) }
        return await script.text
    }

    /// Generate Scripts in dependency order, handed over a piece at a time: a table's rows a batch of INSERTs at a time,
    /// so a dump of a big database never sits in memory whole.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await SQLiteScripter(session: session).scriptObjects(targets, options: options, progress: progress, write: write)
    }

    /// What an object uses (a view's tables and views, a table's foreign keys' tables, a trigger's table and what its
    /// statements name) and what uses it (indexes, triggers, views, tables whose foreign keys refer to it).
    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await SQLiteScripter(session: session).dependencies(of: target)
    }
}

/// A script gathered from its pieces.
private actor SQLiteScriptText {
    var text = ""

    func append(_ piece: String) {
        text += piece
    }
}
