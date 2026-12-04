import Foundation

/// MySQL’s SQL that makes and changes objects (the structure tab and the create, alter and drop forms), with
/// `ALGORITHM=INSTANT` where the server can, and scripts them: Script As (from `SHOW CREATE …`), Generate Scripts and
/// dependencies. The work is done in `MySQLDDLStatements`, `MySQLAlterPlanner` and `MySQLScripting`, which has the rest
/// of it (change plans read from the server, options plans, Select Top, Call).
extension MySQLDialect {
    // MARK: Structure changes

    /// MySQL’s column types, BTREE, FULLTEXT, SPATIAL and HASH indexes, no cascading drops (MySQL ignores CASCADE),
    /// indexes built without blocking writes, and 64-character names.
    public var ddlOptions: RelationalDDLOptions {
        MySQLDDLStatements.ddlOptions(server: server)
    }

    /// CREATE TABLE with the columns and comment. An AUTO_INCREMENT column (a draft with `identity`) must be a key, so
    /// the first one becomes the primary key; `createTable(_ draft: MySQLTableDraft)` writes a whole table at once (New
    /// Table…). The columns are taken as read from a table (Duplicate Table…): a default or expression MySQL didn’t give
    /// back whole, or an ENUM or SET label it shows as “?” in a character set that holds emoji, is refused.
    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        if let problem = columns.lazy.compactMap({ MySQLDDLStatements.lostTextProblem($0, isCopy: true, server: server) }).first { return [MySQLDDLStatements.refusal(problem)] }
        return MySQLDDLStatements.naming([object.name] + columns.map(\.name), comments: [comment] + columns.map(\.comment), server: server) {
            MySQLDDLStatements.createTable(object, columns: columns, comment: comment, server: server)
        }
    }

    /// ALTER TABLE … ADD COLUMN, letting MySQL pick the fastest way. An AUTO_INCREMENT column gets a unique key.
    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        if let problem = MySQLDDLStatements.lostTextProblem(column, server: server) { return [MySQLDDLStatements.refusal(problem)] }
        return MySQLDDLStatements.naming([column.name], comments: [column.comment], server: server) { MySQLDDLStatements.addColumn(column, to: object, server: server) }
    }

    /// The ALTER TABLE that changes one column to the draft: MODIFY (or CHANGE, for a new name) with the whole column
    /// definition, keeping what the draft doesn’t carry (INVISIBLE), with the algorithm the change allows.
    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        MySQLAlterPlanner.plan([.alterColumn(name: column.name, draft: edit)], for: details, server: server).statements
    }

    /// ALTER TABLE … DROP COLUMN; MySQL takes the column out of its indexes by itself.
    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        MySQLDDLStatements.dropColumn(name, from: object)
    }

    /// CREATE INDEX of the draft’s kind, with prefixes (`` `body`(100) ``), descending and expression parts; WHERE
    /// conditions and included columns, which MySQL doesn’t have, fail with a sentence.
    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        MySQLDDLStatements.createIndex(index, on: object, server: server)
    }

    /// ALTER TABLE … ADD for a key, foreign key, check or default; a foreign key that doesn’t check existing rows is
    /// added with `FOREIGN_KEY_CHECKS` off. Exclusion constraints fail with a sentence.
    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        MySQLDDLStatements.addConstraint(constraint, to: object, server: server)
    }

    /// The DROP for any kind of object MySQL has; `cascade` changes nothing in MySQL.
    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        MySQLDDLStatements.drop(item, server: server)
    }

    /// The DROP for an item, read with `session` where MariaDB needs it: a CHECK MariaDB keeps in a column’s definition is
    /// dropped by writing the column again without it, as the table’s structure changes do. Anything else, and any other
    /// server, gets `drop(_:cascade:)`’s statements.
    public func dropStatements(for item: RelationalDropTarget, cascade: Bool, session: any RelationalSession) async throws -> [String] {
        if isMariaDBServer(server), case .constraint(let table, let name) = item {
            let details = try await MySQLCatalogReader(server: server).mysqlDetails(of: table, session: session).details
            if let statements = MariaDBDDL.columnCheckDrop(name, details: details, server: server) { return statements }
        }
        return drop(item, cascade: cascade)
    }

    /// RENAME TABLE, for a table or a view.
    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        MySQLDDLStatements.rename(object, kind: kind, to: name, server: server)
    }

    /// TRUNCATE TABLE for each.
    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        MySQLDDLStatements.truncate(objects)
    }

    /// Sets a table’s, routine’s or event’s comment (an empty text removes it). A column’s comment changes through
    /// `plan([.setComment(column:text:)], for:)`, which knows the rest of its definition.
    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        MySQLDDLStatements.setComment(text, on: target, server: server)
    }

    /// CREATE DATABASE: MySQL’s schema is its database, so a new schema is a new database (`owner` doesn’t apply).
    public func createSchema(_ name: String, owner: String) -> [String] {
        MySQLDDLStatements.createDatabase(name, options: [:], server: server)
    }

    /// CREATE DATABASE with options by name: "CHARACTER SET", "COLLATE" and "ENCRYPTION".
    public func createDatabase(_ name: String, options: [String: String]) -> [String] {
        MySQLDDLStatements.createDatabase(name, options: options, server: server)
    }

    /// The structure tab’s edits as one ALTER TABLE with the fastest algorithm MySQL allows (`MySQLChangePlan` says
    /// which); it never runs in a transaction, since MySQL commits structure changes as they run.
    /// `MySQLScripting.changePlan(_:for:session:)` reads the table fresh first.
    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        MySQLAlterPlanner.plan(edits, for: table, server: server).relationalPlan
    }

    /// The structure tab’s edits with how MySQL makes them: the algorithm and lock, and whether the table is rebuilt.
    public func mySQLPlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> MySQLChangePlan {
        MySQLAlterPlanner.plan(edits, for: table, server: server)
    }

    /// One CREATE TABLE with every column, key, index, foreign key, check, option and partition the draft has.
    public func createTable(_ draft: MySQLTableDraft) -> [String] {
        if let problem = draft.indexes.lazy.compactMap({ MariaDBDDL.indexProblem($0, server: server) }).first { return [MySQLDDLStatements.refusal(problem)] }
        return MySQLDDLStatements.naming(draft.names, comments: draft.comments, server: server) { [draft.createStatement(server: server)] }
    }

    // MARK: Scripting

    /// The kinds of script a target offers, in menu order.
    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        MySQLScripting.scriptKinds(for: target)
    }

    /// Script As: one kind of script for one target, read from the server as it is now.
    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        try await MySQLScripting.script(kind, for: target, options: options, server: server, session: session)
    }

    /// Generate Scripts: the targets in dependency order, with their rows when the options say so.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        try await MySQLScripting.generateScript(targets, options: options, server: server, session: session, progress: progress)
    }

    /// Generate Scripts handed over a piece at a time: rows go out as they’re read, so a dump never holds them all.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await MySQLScripting.generateScript(targets, options: options, server: server, session: session, progress: progress, write: write)
    }

    /// What a target uses and what uses it, with a note on what MySQL doesn’t track.
    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await MySQLScripting.dependencies(of: target, session: session)
    }
}
