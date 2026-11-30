import Foundation

/// T-SQL that makes and changes objects (the structure tab and the create, alter and drop forms), and scripts them:
/// Script As, Generate Scripts and dependencies. The work is done in `SQLServer/Scripting/`; `SQLServerScripting` has
/// the rest of it (change plans read from the server, renames, deletes with dependents, Select Top, Execute Procedure).
extension SQLServerDialect {
    // MARK: Structure changes

    /// SQL Server’s column types (json and vector where the server has them), its index kinds, no cascading drops, and
    /// online index builds on the editions that have them.
    public var ddlOptions: RelationalDDLOptions {
        SQLServerDDLStatements.ddlOptions(server: server)
    }

    /// CREATE TABLE, then the table’s and columns' comments as `MS_Description` extended properties.
    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        SQLServerDDLStatements.createTable(object, columns: columns, comment: comment)
    }

    /// ALTER TABLE … ADD; a nullable column with a default gets it in existing rows too (WITH VALUES).
    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        SQLServerDDLStatements.addColumn(column, to: object)
    }

    /// The statements that change one column: ALTER COLUMN with what depends on it dropped and made again around it
    /// (defaults, keys, indexes, checks, statistics), or a rebuild when SQL Server can’t change it in place (identity).
    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        SQLServerTableChangePlanner.plan([.alterColumn(name: column.name, draft: edit)], for: details).statements
    }

    /// DROP COLUMN after the column’s default constraint; with `cascade`, after the statistics, indexes, keys, checks and
    /// foreign keys that use it too.
    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        SQLServerDDLStatements.dropColumn(name, from: object, cascade: cascade)
    }

    /// CREATE INDEX of the draft’s kind (rowstore, columnstore, spatial or XML), filtered, with INCLUDE and options.
    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        SQLServerDDLStatements.createIndex(index, on: object)
    }

    /// ALTER TABLE … ADD CONSTRAINT for a key, foreign key, check or default; WITH NOCHECK when existing rows aren’t
    /// checked. Exclusion and NOT NULL constraints, which T-SQL doesn’t have, fail with a sentence.
    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        SQLServerDDLStatements.addConstraint(constraint, to: object)
    }

    /// The DROP for any kind of object; a system-versioned table’s versioning is turned off first, and with `cascade`
    /// a database’s other connections are closed first.
    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        SQLServerDDLStatements.drop(item, cascade: cascade, server: server)
    }

    /// `sp_rename`. A view keeps its old name in its stored text; `SQLServerScripting.renamePlan` makes it again instead.
    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        SQLServerDDLStatements.rename(object, to: name)
    }

    /// TRUNCATE TABLE for each.
    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        SQLServerDDLStatements.truncate(objects)
    }

    /// Adds, updates or (for empty text) removes the `MS_Description` extended property.
    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        SQLServerDDLStatements.setComment(text, on: target)
    }

    /// CREATE SCHEMA, AUTHORIZATION the owner when one is named.
    public func createSchema(_ name: String, owner: String) -> [String] {
        SQLServerDDLStatements.createSchema(name, owner: owner)
    }

    /// CREATE DATABASE with CONTAINMENT, COLLATE and Azure SQL Database’s service options, then an ALTER DATABASE for
    /// each other option.
    public func createDatabase(_ name: String, options: [String: String]) -> [String] {
        SQLServerDDLStatements.createDatabase(name, options: options, server: server)
    }

    /// The structure tab’s edits, ALTER first, from the table’s details. `SQLServerScripting.changePlan` reads what
    /// the details lack, so a rebuild makes everything again exactly.
    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        SQLServerTableChangePlanner.plan(edits, for: table)
    }

    // MARK: Scripting

    /// The kinds of script a target offers, CREATE OR ALTER where the server has it.
    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] {
        SQLServerScripting.scriptKinds(for: target, server: server)
    }

    /// Script As: one kind of script for one target, read from the server as it is now.
    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        try await SQLServerScripting.script(kind, for: target, options: options, server: server, session: session)
    }

    /// Generate Scripts: the targets in dependency order, with their rows when the options say so.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        try await SQLServerScripting.generateScript(targets, options: options, server: server, session: session, progress: progress)
    }

    /// Generate Scripts handed over a piece at a time: rows go out as they’re read, so a dump never holds them all.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await SQLServerScripting.generateScript(targets, options: options, server: server, session: session, progress: progress, write: write)
    }

    /// What a target uses and what uses it, with a note on what can’t be found.
    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await SQLServerScripting.dependencies(of: target, session: session)
    }
}
