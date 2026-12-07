import Foundation

/// Snowflake's structure changes and scripts for the shared code (sf-catalog): ALTER TABLE where Snowflake can, else a
/// rebuild that swaps the new table in; scripts from GET_DDL; dependencies.
extension SnowflakeDialect {
    /// Snowflake's column types for the forms; no index methods (only hybrid tables have indexes, all alike), drops that
    /// can take what depends on the object (CASCADE), no online builds or TRUNCATE options; names up to 255 characters.
    public var ddlOptions: RelationalDDLOptions {
        RelationalDDLOptions(columnTypes: SnowflakeVocabulary.columnTypes, indexMethods: [], dropsCascade: true, buildsIndexesOnline: false,
                             truncateOptions: [], maxIdentifierLength: 255)
    }

    /// CREATE TABLE with the columns, one to a line, and the table's comment.
    public func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        [SnowflakeDDL.createTable(object, columns: columns, comment: comment)]
    }

    public func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String] {
        ["ALTER TABLE " + SnowflakeNames.qualified(object) + " ADD COLUMN " + SnowflakeDDL.column(column)]
    }

    /// ALTER TABLE … ALTER COLUMN where Snowflake can, else the rebuild `plan` makes.
    public func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String] {
        plan([.alterColumn(name: column.name, draft: edit)], for: details).statements
    }

    public func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        ["ALTER TABLE " + SnowflakeNames.qualified(object) + " DROP COLUMN " + SnowflakeNames.quoted(name)]
    }

    /// A hybrid table's index: `CREATE INDEX name ON table (keys) [INCLUDE (…)]` (Snowflake's indexes are all of one
    /// kind, and a unique one is a UNIQUE constraint).
    public func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        var sql = "CREATE INDEX " + SnowflakeNames.quoted(index.name) + " ON " + SnowflakeNames.qualified(object) + " ("
            + index.keys.map { $0.isExpression ? $0.column : SnowflakeNames.quoted($0.column) }.joined(separator: ", ") + ")"
        if !index.includedColumns.isEmpty { sql += " INCLUDE (" + index.includedColumns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")" }
        return [sql]
    }

    /// ALTER TABLE … ADD a primary key, unique or foreign key; NOT NULL on its columns; nothing for a CHECK, which
    /// Snowflake doesn't have, or a default (`plan` sets a sequence's).
    public func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        let table = "ALTER TABLE " + SnowflakeNames.qualified(object)
        if constraint.kind == .notNull {
            return constraint.columns.map { table + " ALTER COLUMN " + SnowflakeNames.quoted($0) + " SET NOT NULL" }
        }
        return SnowflakeDDL.constraint(constraint).map { [table + " ADD " + $0] } ?? []
    }

    /// DROP for each kind of object, by its whole name: a routine with its argument types, a hybrid table's index as
    /// `table.index`, a constraint with ALTER TABLE; a column (an `.other` target whose parent is its table) with ALTER
    /// TABLE … DROP COLUMN; other objects in their own words (`DROP STAGE`, `DROP WAREHOUSE`). Snowflake has no
    /// triggers. CASCADE also drops what refers to a table, schema or database.
    public func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String] {
        let cascading = cascade ? " CASCADE" : ""
        switch item {
        case .object(let ref, let kind):
            let takesCascade = kind == .table || kind == .externalTable || kind == .sequence
            return ["DROP " + SnowflakeDDL.objectWords(kind) + " " + SnowflakeNames.qualified(ref) + (takesCascade ? cascading : "")]
        case .routine(let routine):
            return ["DROP " + (routine.kind == .procedure ? "PROCEDURE " : "FUNCTION ") + SnowflakeDDL.routineName(routine)]
        case .index(let table, let name):
            return ["DROP INDEX " + SnowflakeNames.qualified(table) + "." + SnowflakeNames.quoted(name)]
        case .constraint(let table, let name):
            return ["ALTER TABLE " + SnowflakeNames.qualified(table) + " DROP CONSTRAINT " + SnowflakeNames.quoted(name) + cascading]
        case .trigger:
            return []
        case .schema(let database, let name):
            return ["DROP SCHEMA " + SnowflakeNames.qualified([database, name]) + cascading]
        case .database(let name):
            return ["DROP DATABASE " + SnowflakeNames.quoted(name) + cascading]
        case .other(let kind, let database, let schema, let name, let parent):
            if kind.lowercased() == "column", let parent {
                return ["ALTER TABLE " + SnowflakeNames.qualified(parent) + " DROP COLUMN " + SnowflakeNames.quoted(name)]
            }
            let words = SnowflakeDDL.otherWords(kind)
            let takesCascade = ["DYNAMIC TABLE", "ICEBERG TABLE", "EVENT TABLE", "HYBRID TABLE", "DATABASE", "SCHEMA"].contains(words)
            return ["DROP " + words + " " + SnowflakeDDL.otherName(database: database, schema: schema, name: name) + (takesCascade ? cascading : "")]
        }
    }

    /// `ALTER TABLE|VIEW|MATERIALIZED VIEW|SEQUENCE SHOP.PUBLIC.OLD RENAME TO SHOP.PUBLIC.NEW`, the new name in the same
    /// schema; nothing for an external table or a synonym, which Snowflake doesn't rename.
    public func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String] {
        guard kind != .externalTable, kind != .synonym else { return [] }
        let renamed = RelationalObjectRef(database: object.database, schema: object.schema, name: name)
        return ["ALTER " + SnowflakeDDL.objectWords(kind) + " " + SnowflakeNames.qualified(object) + " RENAME TO " + SnowflakeNames.qualified(renamed)]
    }

    public func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String] {
        objects.map { "TRUNCATE TABLE " + SnowflakeNames.qualified($0) }
    }

    /// `COMMENT ON … IS '…'`, and for an empty text `ALTER … UNSET COMMENT`. A column is an `.other` target of kind
    /// "column" whose parent is its table; a function or procedure is named with its argument types.
    public func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        let removes = text.isEmpty
        let literal = SnowflakeNames.literal(text)
        switch target {
        case .object(let ref, let kind):
            let words = SnowflakeDDL.objectWords(kind)
            let name = SnowflakeNames.qualified(ref)
            return [removes ? "ALTER " + words + " " + name + " UNSET COMMENT" : "COMMENT ON " + words + " " + name + " IS " + literal]
        case .routine(let routine):
            let name = (routine.kind == .procedure ? "PROCEDURE " : "FUNCTION ") + SnowflakeDDL.routineName(routine)
            return ["ALTER " + name + (removes ? " UNSET COMMENT" : " SET COMMENT = " + literal)]
        case .schema(let database, let name):
            let schema = SnowflakeNames.qualified([database, name])
            return [removes ? "ALTER SCHEMA " + schema + " UNSET COMMENT" : "COMMENT ON SCHEMA " + schema + " IS " + literal]
        case .index, .trigger:
            return []
        case .other(let kind, let database, let schema, let name, let parent):
            if kind.lowercased() == "column", let parent {
                let table = SnowflakeNames.qualified(parent)
                return [removes ? "ALTER TABLE " + table + " ALTER COLUMN " + SnowflakeNames.quoted(name) + " UNSET COMMENT"
                    : "COMMENT ON COLUMN " + table + "." + SnowflakeNames.quoted(name) + " IS " + literal]
            }
            let words = SnowflakeDDL.otherWords(kind)
            let object = SnowflakeDDL.otherName(database: database, schema: schema, name: name)
            return [removes ? "ALTER " + words + " " + object + " UNSET COMMENT" : "COMMENT ON " + words + " " + object + " IS " + literal]
        }
    }

    /// CREATE SCHEMA in the database the connection works in, and its ownership given to a role when one is named.
    public func createSchema(_ name: String, owner: String) -> [String] {
        var statements = ["CREATE SCHEMA " + SnowflakeNames.quoted(name)]
        if let role = SnowflakeDDL.nonEmpty(owner) {
            statements.append("GRANT OWNERSHIP ON SCHEMA " + SnowflakeNames.quoted(name) + " TO ROLE " + SnowflakeNames.quoted(role) + " COPY CURRENT GRANTS")
        }
        return statements
    }

    /// CREATE [TRANSIENT] DATABASE with the options a form gives: "TRANSIENT" ("true"), "DATA_RETENTION_TIME_IN_DAYS",
    /// "COMMENT".
    public func createDatabase(_ name: String, options: [String: String]) -> [String] {
        let transient = options["TRANSIENT"].map { ["TRUE", "YES", "1"].contains($0.uppercased()) } ?? false
        var sql = "CREATE " + (transient ? "TRANSIENT " : "") + "DATABASE " + SnowflakeNames.quoted(name)
        if let days = options["DATA_RETENTION_TIME_IN_DAYS"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            sql += " DATA_RETENTION_TIME_IN_DAYS = \(days)"
        }
        if let comment = SnowflakeDDL.nonEmpty(options["COMMENT"]) { sql += " COMMENT = " + SnowflakeNames.literal(comment) }
        return [sql]
    }

    /// ALTER TABLE where Snowflake can, else a rebuild that swaps a new table in (`SnowflakeTablePlanner`). DDL commits
    /// on its own in Snowflake, so the statements don't run in a transaction.
    public func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        SnowflakeTablePlanner(details: table).plan(edits)
    }

    // MARK: Scripting

    /// CREATE, DROP and DROP and CREATE for what GET_DDL (or SHOW) writes out; SELECT, INSERT, UPDATE and DELETE for
    /// tables, SELECT for views and functions, EXECUTE (CALL) for procedures (`SnowflakeScripter`).
    public func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind] { SnowflakeScripter.kinds(for: target) }

    public func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                       session: any RelationalSession) async throws -> String {
        try await SnowflakeScripter(session: session).script(kind, for: target, options: options)
    }

    /// Generate Scripts in dependency order (see `SnowflakeScripter`), gathered.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String {
        let script = SnowflakeScriptText()
        try await scriptObjects(targets, options: options, session: session, progress: progress) { await script.append($0) }
        return await script.text
    }

    /// Generate Scripts in dependency order, handed over a piece at a time: a table's rows a batch of INSERTs at a time,
    /// so a dump of a big database never sits in memory whole.
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await SnowflakeScripter(session: session).scriptObjects(targets, options: options, progress: progress, write: write)
    }

    /// What an object uses and what uses it in its database (`SnowflakeDependencies`).
    public func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await SnowflakeScripter(session: session).dependencies(of: target)
    }
}

/// A script gathered from its pieces.
private actor SnowflakeScriptText {
    var text = ""

    func append(_ piece: String) {
        text += piece
    }
}
