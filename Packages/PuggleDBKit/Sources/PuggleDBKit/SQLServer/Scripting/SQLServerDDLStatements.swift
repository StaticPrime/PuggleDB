import Foundation

/// The T-SQL the structure tab and the create, alter and drop forms run. Each string is one batch, sent as it is and in
/// order on one connection; names are bracketed, comments are `MS_Description` extended properties, and what the form
/// typed (types, defaults, checks, filters) goes in as typed. What SQL Server can’t do becomes a `THROW` that says so,
/// so nothing fails silently.
enum SQLServerDDLStatements {
    typealias Text = SQLServerScriptText
    typealias Statements = SQLServerScriptStatements

    // MARK: Options

    /// What the forms offer: SQL Server’s types, its index kinds, no cascading drops, online index builds where the
    /// edition has them (Enterprise and Developer, and Azure).
    static func ddlOptions(server: SQLServerServerInfo?) -> RelationalDDLOptions {
        var types = ["int", "bigint", "smallint", "tinyint", "bit", "decimal(18, 2)", "numeric(18, 0)", "money", "smallmoney", "float", "real", "date",
                     "time(7)", "datetime2(7)", "datetimeoffset(7)", "datetime", "smalldatetime", "char(10)", "varchar(50)", "varchar(max)", "nchar(10)",
                     "nvarchar(50)", "nvarchar(max)", "binary(16)", "varbinary(max)", "uniqueidentifier", "xml", "geography", "geometry", "hierarchyid",
                     "sql_variant", "rowversion"]
        if server?.supportsJSONType ?? false { types.append("json") }
        if server?.supportsVectorType ?? false { types.append("vector(3)") }
        let online: Bool
        switch server?.engineEdition {
        case .enterprise?, .sqlDatabase?, .managedInstance?: online = true
        case nil: online = true
        default: online = false
        }
        return RelationalDDLOptions(columnTypes: types, indexMethods: ["nonclustered", "clustered", "nonclustered columnstore", "clustered columnstore"],
                                    dropsCascade: false, buildsIndexesOnline: online, truncateOptions: [], maxIdentifierLength: 128)
    }

    // MARK: Columns

    /// A column as CREATE TABLE and ADD write it: `[name] type [COLLATE …] [CONSTRAINT [df] DEFAULT …] [IDENTITY(s, i)]
    /// NULL|NOT NULL`, or `[name] AS (expression) [PERSISTED [NOT NULL]]`. Names are written as they are (forms trim what’s
    /// typed): one that begins with a space is another column’s without it.
    static func columnDefinition(_ column: RelationalColumnDraft, sparse: Bool = false) -> String {
        let name = Text.quote(column.name)
        if let expression = column.computedExpression?.trimmingCharacters(in: .whitespacesAndNewlines), !expression.isEmpty {
            var text = name + " AS " + Text.parenthesized(expression)
            if column.isPersisted { text += " PERSISTED" + (column.isNullable ? "" : " NOT NULL") }
            return text
        }
        var parts = [name, column.type.trimmingCharacters(in: .whitespaces)]
        if let collation = column.collation?.trimmingCharacters(in: .whitespaces), !collation.isEmpty { parts.append("COLLATE " + collation) }
        if sparse { parts.append("SPARSE") }
        if let expression = column.defaultExpression?.trimmingCharacters(in: .whitespacesAndNewlines), !expression.isEmpty, column.identity == nil {
            if let constraint = column.defaultConstraintName, !constraint.allSatisfy(\.isWhitespace) {
                parts.append("CONSTRAINT " + Text.quote(constraint))
            }
            parts.append("DEFAULT " + Text.parenthesized(expression))
        }
        if let identity = column.identity {
            parts.append("IDENTITY(\(identity.seed.isEmpty ? "1" : identity.seed), \(identity.increment.isEmpty ? "1" : identity.increment))")
        }
        parts.append(column.isNullable ? "NULL" : "NOT NULL")
        return parts.joined(separator: " ")
    }

    static func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String] {
        let table = Text.qualified(object)
        var statements = ["CREATE TABLE \(table) (\n    " + columns.map { columnDefinition($0) }.joined(separator: ",\n    ") + "\n);"]
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            statements.append(Statements.addProperty("MS_Description", value: trimmed, levels: .object(schema: object.schema, type: "TABLE", name: object.name),
                                                     checkExistence: false))
        }
        for column in columns {
            guard let text = column.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            statements.append(Statements.addProperty("MS_Description", value: text,
                                                     levels: .object(schema: object.schema, type: "TABLE", name: object.name, part: ("COLUMN", column.name)),
                                                     checkExistence: false))
        }
        return statements
    }

    /// ALTER TABLE … ADD: a nullable column with a default gets the default in its existing rows (WITH VALUES), as a NOT
    /// NULL one does by itself.
    static func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef, sparse: Bool = false) -> [String] {
        let hasDefault = !(column.defaultExpression?.trimmingCharacters(in: .whitespaces).isEmpty ?? true) && column.identity == nil
            && column.computedExpression == nil
        var statements = ["ALTER TABLE \(Text.qualified(object)) ADD " + columnDefinition(column, sparse: sparse) + (hasDefault && column.isNullable ? " WITH VALUES" : "") + ";"]
        if let text = column.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            statements.append(Statements.setProperty("MS_Description", value: text,
                                                     levels: .object(schema: object.schema, type: "TABLE", name: object.name, part: ("COLUMN", column.name))))
        }
        return statements
    }

    /// DROP COLUMN, after dropping the column’s default constraint (which would stop it). With `cascade`, the
    /// statistics, indexes, keys, checks and foreign keys that use the column go first too.
    static func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String] {
        let table = Text.qualified(object)
        let tableLiteral = Text.literal(table)
        var lines = [
            "DECLARE @table int = OBJECT_ID(\(tableLiteral));",
            "DECLARE @column int = COLUMNPROPERTY(@table, \(Text.literal(name)), 'ColumnId');",
            "DECLARE @sql nvarchar(max) = N'';",
            "SELECT @sql += N'ALTER TABLE ' + \(tableLiteral) + N' DROP CONSTRAINT ' + QUOTENAME(dc.name) + N';' FROM sys.default_constraints AS dc "
                + "WHERE dc.parent_object_id = @table AND dc.parent_column_id = @column;",
        ]
        if cascade {
            lines += [
                "SELECT @sql += N'ALTER TABLE ' + QUOTENAME(OBJECT_SCHEMA_NAME(fk.parent_object_id)) + N'.' + QUOTENAME(OBJECT_NAME(fk.parent_object_id)) "
                    + "+ N' DROP CONSTRAINT ' + QUOTENAME(fk.name) + N';' FROM sys.foreign_keys AS fk WHERE EXISTS (SELECT 1 FROM sys.foreign_key_columns AS fkc "
                    + "WHERE fkc.constraint_object_id = fk.object_id AND ((fkc.parent_object_id = @table AND fkc.parent_column_id = @column) "
                    + "OR (fkc.referenced_object_id = @table AND fkc.referenced_column_id = @column)));",
                "SELECT @sql += N'ALTER TABLE ' + \(tableLiteral) + N' DROP CONSTRAINT ' + QUOTENAME(cc.name) + N';' FROM sys.check_constraints AS cc "
                    + "WHERE cc.parent_object_id = @table AND (cc.parent_column_id = @column OR EXISTS (SELECT 1 FROM sys.sql_expression_dependencies AS d "
                    + "WHERE d.referencing_id = cc.object_id AND d.referenced_id = @table AND d.referenced_minor_id = @column));",
                "SELECT @sql += CASE WHEN i.is_primary_key = 1 OR i.is_unique_constraint = 1 THEN N'ALTER TABLE ' + \(tableLiteral) + N' DROP CONSTRAINT ' "
                    + "+ QUOTENAME(i.name) ELSE N'DROP INDEX ' + QUOTENAME(i.name) + N' ON ' + \(tableLiteral) + N'' END + N';' FROM sys.indexes AS i "
                    + "WHERE i.object_id = @table AND EXISTS (SELECT 1 FROM sys.index_columns AS ic WHERE ic.object_id = i.object_id "
                    + "AND ic.index_id = i.index_id AND ic.column_id = @column);",
                "SELECT @sql += N'DROP STATISTICS ' + \(tableLiteral) + N'.' + QUOTENAME(s.name) + N';' FROM sys.stats AS s "
                    + "WHERE s.object_id = @table AND s.user_created = 1 AND EXISTS (SELECT 1 FROM sys.stats_columns AS sc WHERE sc.object_id = s.object_id "
                    + "AND sc.stats_id = s.stats_id AND sc.column_id = @column);",
            ]
        }
        lines.append("EXEC sys.sp_executesql @sql;")
        return [lines.joined(separator: "\n"), "ALTER TABLE \(table) DROP COLUMN \(Text.quote(name));"]
    }

    // MARK: Indexes and constraints

    static func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String] {
        let table = Text.qualified(object)
        let name = Text.quote(index.name)
        let method = index.method.lowercased()
        let keys = index.keys.map { ($0.isExpression ? $0.column : Text.quote($0.column)) + ($0.isDescending ? " DESC" : "") }.joined(separator: ", ")
        var options = index.options.keys.sorted().map { "\($0.uppercased()) = \(index.options[$0] ?? "")" }
        if index.isOnline, !index.options.keys.contains(where: { $0.uppercased() == "ONLINE" }) { options.insert("ONLINE = ON", at: 0) }
        var text: String
        if method.contains("columnstore") {
            let clustered = method.contains("nonclustered") ? false : (method.contains("clustered") || index.isClustered)
            text = clustered ? "CREATE CLUSTERED COLUMNSTORE INDEX \(name) ON \(table)"
                : "CREATE NONCLUSTERED COLUMNSTORE INDEX \(name) ON \(table) (" + index.keys.map { Text.quote($0.column) }.joined(separator: ", ") + ")"
        } else if method.contains("spatial") {
            text = "CREATE SPATIAL INDEX \(name) ON \(table) (" + index.keys.map { Text.quote($0.column) }.joined(separator: ", ") + ")"
        } else if method.contains("xml") {
            text = "CREATE PRIMARY XML INDEX \(name) ON \(table) (" + index.keys.map { Text.quote($0.column) }.joined(separator: ", ") + ")"
        } else {
            let clustered = method.contains("nonclustered") ? false : (method.contains("clustered") || index.isClustered)
            text = "CREATE " + (index.isUnique ? "UNIQUE " : "") + (clustered ? "CLUSTERED" : "NONCLUSTERED") + " INDEX \(name) ON \(table) (\(keys))"
            if !index.includedColumns.isEmpty { text += "\nINCLUDE (" + index.includedColumns.map(Text.quote).joined(separator: ", ") + ")" }
        }
        if let predicate = index.predicate?.trimmingCharacters(in: .whitespacesAndNewlines), !predicate.isEmpty, !method.contains("spatial"), !method.contains("xml") {
            text += "\nWHERE " + predicate
        }
        if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
        var statements = [text + ";"]
        if let comment = index.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
            statements.append(parentTypeDeclaration(object) + "\n"
                + Statements.setProperty("MS_Description", value: comment,
                                         levels: .object(schema: object.schema, type: parentType, name: object.name, part: ("INDEX", index.name))))
        }
        return statements
    }

    static func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String] {
        let table = Text.qualified(object)
        let named = constraint.name.trimmingCharacters(in: .whitespaces).isEmpty ? "" : "CONSTRAINT \(Text.quote(constraint.name)) "
        let columns = constraint.columns.map(Text.quote).joined(separator: ", ")
        let check = constraint.checksExistingRows ? "" : " WITH NOCHECK"
        switch constraint.kind {
        case .primaryKey, .unique:
            let clustered = constraint.isClustered.map { $0 ? " CLUSTERED" : " NONCLUSTERED" } ?? ""
            return ["ALTER TABLE \(table) ADD \(named)\(constraint.kind == .primaryKey ? "PRIMARY KEY" : "UNIQUE")\(clustered) (\(columns));"]
        case .foreignKey:
            guard let target = constraint.foreignKey else { return [refusal("A foreign key needs the table it points at.")] }
            var text = "ALTER TABLE \(table)\(check) ADD \(named)FOREIGN KEY (\(columns))\n    REFERENCES \(Text.qualified(target.table)) ("
                + target.columns.map(Text.quote).joined(separator: ", ") + ")"
            if let action = action(constraint.onDelete) { text += "\n    ON DELETE " + action }
            if let action = action(constraint.onUpdate) { text += "\n    ON UPDATE " + action }
            return [text + ";"]
        case .check:
            let expression = constraint.expression?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !expression.isEmpty else { return [refusal("A check needs its condition.")] }
            return ["ALTER TABLE \(table)\(check) ADD \(named)CHECK \(Text.parenthesized(expression));"]
        case .default:
            let expression = constraint.expression?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let column = constraint.columns.first, !expression.isEmpty else { return [refusal("A default needs its column and its value.")] }
            return ["ALTER TABLE \(table) ADD \(named)DEFAULT \(Text.parenthesized(expression)) FOR \(Text.quote(column));"]
        case .exclusion:
            return [refusal("SQL Server has no exclusion constraints.")]
        case .notNull:
            return [refusal("In SQL Server, NOT NULL belongs to the column: change the column instead.")]
        }
    }

    /// What `ON DELETE` or `ON UPDATE` says, or nil for NO ACTION (RESTRICT, which T-SQL doesn’t have, is the same).
    static func action(_ action: RelationalConstraint.Action?) -> String? {
        switch action {
        case .cascade?: "CASCADE"
        case .setNull?: "SET NULL"
        case .setDefault?: "SET DEFAULT"
        default: nil
        }
    }

    /// A batch that fails with the sentence, for what SQL Server can’t do.
    static func refusal(_ sentence: String) -> String {
        "THROW 50000, \(Text.literal(sentence)), 1;"
    }

    // MARK: Drops and renames

    static func drop(_ item: RelationalDropTarget, cascade: Bool, server: SQLServerServerInfo?) -> [String] {
        switch item {
        case .object(let ref, let kind):
            let name = Text.qualified(ref)
            switch kind {
            case .table, .partitionedTable:
                return [systemVersioningOff(ref, server: server), "DROP TABLE \(name);"]
            case .view, .materializedView: return ["DROP VIEW \(name);"]
            case .externalTable, .foreignTable: return ["DROP EXTERNAL TABLE \(name);"]
            case .sequence: return ["DROP SEQUENCE \(name);"]
            case .synonym: return ["DROP SYNONYM \(name);"]
            }
        case .routine(let routine):
            let keyword = routine.kind == .procedure ? "PROCEDURE" : routine.kind == .aggregate ? "AGGREGATE" : "FUNCTION"
            return ["DROP \(keyword) \(Text.qualified(routine.schema, routine.name));"]
        case .index(let ref, let name):
            let table = Text.qualified(ref)
            let condition = "EXISTS (SELECT 1 FROM sys.key_constraints WHERE parent_object_id = OBJECT_ID(\(Text.literal(table))) AND name = \(Text.literal(name)))"
            return ["IF \(condition)\n    ALTER TABLE \(table) DROP CONSTRAINT \(Text.quote(name));\nELSE\n    DROP INDEX \(Text.quote(name)) ON \(table);"]
        case .constraint(let ref, let name):
            return ["ALTER TABLE \(Text.qualified(ref)) DROP CONSTRAINT \(Text.quote(name));"]
        case .trigger(let ref, let name):
            return ["DROP TRIGGER \(Text.qualified(ref.schema, name));"]
        case .schema(_, let name):
            return ["DROP SCHEMA \(Text.quote(name));"]
        case .database(let name):
            let quoted = Text.quote(name)
            if cascade, !(server?.isAzureSQLDatabase ?? false) {
                return ["ALTER DATABASE \(quoted) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;", "DROP DATABASE \(quoted);"]
            }
            return ["DROP DATABASE \(quoted);"]
        case .other(let word, _, let schema, let name, let parent):
            guard let kind = SQLServerScriptTargetKind(word: word, hasParent: parent != nil) else {
                return [refusal("PuggleDB can’t drop this kind of object (“\(word)”).")]
            }
            let qualified = Text.qualified(schema ?? parent?.schema ?? "dbo", name)
            switch kind {
            case .database: return drop(.database(name), cascade: cascade, server: server)
            case .login: return ["DROP LOGIN \(Text.quote(name));"]
            case .serverRole: return ["DROP SERVER ROLE \(Text.quote(name));"]
            case .serverTrigger: return ["DROP TRIGGER \(Text.quote(name)) ON ALL SERVER;"]
            case .user: return ["DROP USER \(Text.quote(name));"]
            case .role: return ["DROP ROLE \(Text.quote(name));"]
            case .applicationRole: return ["DROP APPLICATION ROLE \(Text.quote(name));"]
            case .type: return ["DROP TYPE \(qualified);"]
            case .xmlSchemaCollection: return ["DROP XML SCHEMA COLLECTION \(qualified);"]
            case .partitionFunction: return ["DROP PARTITION FUNCTION \(Text.quote(name));"]
            case .partitionScheme: return ["DROP PARTITION SCHEME \(Text.quote(name));"]
            case .assembly: return ["DROP ASSEMBLY \(Text.quote(name));"]
            case .rule: return ["DROP RULE \(qualified);"]
            case .default: return ["DROP DEFAULT \(qualified);"]
            case .databaseTrigger: return ["DROP TRIGGER \(Text.quote(name)) ON DATABASE;"]
            case .statistics:
                guard let parent else { return [refusal("Statistics need their table.")] }
                return ["DROP STATISTICS \(Text.qualified(parent)).\(Text.quote(name));"]
            case .constraint:
                guard let parent else { return [refusal("A constraint needs its table.")] }
                return ["ALTER TABLE \(Text.qualified(parent)) DROP CONSTRAINT \(Text.quote(name));"]
            case .column:
                guard let parent else { return [refusal("A column needs its table.")] }
                return dropColumn(name, from: parent, cascade: cascade)
            case .index:
                guard let parent else { return [refusal("An index needs its table.")] }
                return drop(.index(parent, name), cascade: cascade, server: server)
            case .schema:
                return drop(.schema(database: "", name: name), cascade: cascade, server: server)
            case .object:
                return [refusal("Say what kind of object “\(name)” is to drop it.")]
            }
        }
    }

    /// Turns a system-versioned table’s versioning off before it’s dropped (a ledger table keeps it: SQL Server drops
    /// those as they are).
    static func systemVersioningOff(_ ref: RelationalObjectRef, server: SQLServerServerInfo?) -> String {
        let table = Text.qualified(ref)
        let literal = Text.literal(table)
        let mayHaveLedger = server.map { $0.engineEdition.isCloud || $0.majorVersion >= 16 } ?? false
        let condition = mayHaveLedger
            ? "EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID(\(literal)) AND temporal_type = 2 AND ledger_type = 0)"
            : "OBJECTPROPERTY(OBJECT_ID(\(literal)), N'TableTemporalType') = 2"
        return "IF \(condition)\n    ALTER TABLE \(table) SET (SYSTEM_VERSIONING = OFF);"
    }

    /// `sp_rename` for a table, view, sequence or synonym. A view keeps its old name in its text; the scripting
    /// actions’ rename re-creates it instead.
    static func rename(_ object: RelationalObjectRef, to name: String) -> [String] {
        [Text.declaring { "EXEC sys.sp_rename @objname = \($0.text(Text.qualified(object))), @newname = \($0.text(name)), @objtype = N'OBJECT';" }]
    }

    static func truncate(_ objects: [RelationalObjectRef]) -> [String] {
        objects.map { "TRUNCATE TABLE \(Text.qualified($0));" }
    }

    // MARK: Comments

    /// The level-1 type of a table or view, read when the batch runs: `@parent` holds TABLE or VIEW.
    static let parentType = "@parent"

    static func parentTypeDeclaration(_ object: RelationalObjectRef) -> String {
        "DECLARE @parent varchar(10) = CASE WHEN OBJECTPROPERTY(OBJECT_ID(\(Text.literal(Text.qualified(object)))), N'IsView') = 1 THEN 'VIEW' ELSE 'TABLE' END;"
    }

    /// Sets a comment (`MS_Description`), adding or updating it; an empty text removes it.
    static func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String] {
        func set(_ levels: Statements.PropertyLevels, parent: RelationalObjectRef? = nil) -> [String] {
            let statement = Statements.setProperty("MS_Description", value: text, levels: levels)
            return [parent.map { parentTypeDeclaration($0) + "\n" + statement } ?? statement]
        }
        switch target {
        case .object(let ref, let kind):
            let type: String
            switch kind {
            case .view, .materializedView: type = "VIEW"
            case .sequence: type = "SEQUENCE"
            case .synonym: type = "SYNONYM"
            default: type = "TABLE"
            }
            return set(.object(schema: ref.schema, type: type, name: ref.name))
        case .routine(let routine):
            let type = routine.kind == .procedure ? "PROCEDURE" : routine.kind == .aggregate ? "AGGREGATE" : "FUNCTION"
            return set(.object(schema: routine.schema, type: type, name: routine.name))
        case .schema(_, let name):
            return set(.init([("SCHEMA", name)]))
        case .index(let ref, let name):
            return set(.object(schema: ref.schema, type: parentType, name: ref.name, part: ("INDEX", name)), parent: ref)
        case .trigger(let ref, let name):
            return set(.object(schema: ref.schema, type: parentType, name: ref.name, part: ("TRIGGER", name)), parent: ref)
        case .other(let word, _, let schema, let name, let parent):
            guard let kind = SQLServerScriptTargetKind(word: word, hasParent: parent != nil) else { return [] }
            let schemaName = schema ?? parent?.schema ?? "dbo"
            switch kind {
            case .column, .constraint:
                guard let parent else { return [] }
                return set(.object(schema: parent.schema, type: parentType, name: parent.name, part: (kind == .column ? "COLUMN" : "CONSTRAINT", name)),
                           parent: parent)
            case .type: return set(.object(schema: schemaName, type: "TYPE", name: name))
            case .xmlSchemaCollection: return set(.object(schema: schemaName, type: "XML SCHEMA COLLECTION", name: name))
            case .rule: return set(.object(schema: schemaName, type: "RULE", name: name))
            case .default: return set(.object(schema: schemaName, type: "DEFAULT", name: name))
            case .user, .role, .applicationRole: return set(.init([("USER", name)]))
            case .database: return set(.init([]))
            case .databaseTrigger: return set(.init([("TRIGGER", name)]))
            case .partitionFunction: return set(.init([("PARTITION FUNCTION", name)]))
            case .partitionScheme: return set(.init([("PARTITION SCHEME", name)]))
            case .assembly: return set(.init([("ASSEMBLY", name)]))
            case .object: return set(.object(schema: schemaName, type: "TABLE", name: name))
            case .index:
                guard let parent else { return [] }
                return set(.object(schema: parent.schema, type: parentType, name: parent.name, part: ("INDEX", name)), parent: parent)
            case .schema: return set(.init([("SCHEMA", name)]))
            case .login, .serverRole, .serverTrigger, .statistics: return []
            }
        }
    }

    // MARK: Schemas and databases

    static func createSchema(_ name: String, owner: String) -> [String] {
        let trimmed = owner.trimmingCharacters(in: .whitespaces)
        return ["CREATE SCHEMA \(Text.quote(name))" + (trimmed.isEmpty ? "" : " AUTHORIZATION \(Text.quote(trimmed))") + ";"]
    }

    /// CREATE DATABASE with CONTAINMENT and COLLATE inline, Azure SQL Database’s EDITION, SERVICE_OBJECTIVE and MAXSIZE
    /// in its options list, and any other option an ALTER DATABASE … SET of its own (in name order).
    static func createDatabase(_ name: String, options: [String: String], server: SQLServerServerInfo?) -> [String] {
        let quoted = Text.quote(name)
        var remaining = Dictionary(options.map { ($0.key.uppercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        var create = "CREATE DATABASE \(quoted)"
        if let containment = remaining.removeValue(forKey: "CONTAINMENT"), !containment.isEmpty { create += "\n    CONTAINMENT = " + containment.uppercased() }
        if let collation = remaining.removeValue(forKey: "COLLATE") ?? remaining.removeValue(forKey: "COLLATION"), !collation.isEmpty {
            create += "\n    COLLATE " + collation
        }
        let azureKeys = ["EDITION", "SERVICE_OBJECTIVE", "MAXSIZE"]
        let azure = azureKeys.compactMap { key in remaining.removeValue(forKey: key).map { (key, $0) } }
        if !azure.isEmpty {
            create += "\n    (" + azure.map { key, value in key == "MAXSIZE" ? "MAXSIZE = \(value)" : "\(key) = \(Text.plainLiteral(value))" }.joined(separator: ", ") + ")"
        }
        var statements = [create + ";"]
        for key in remaining.keys.sorted() {
            let value = remaining[key] ?? ""
            statements.append(key == "COMPATIBILITY_LEVEL" ? "ALTER DATABASE \(quoted) SET COMPATIBILITY_LEVEL = \(value);" : "ALTER DATABASE \(quoted) SET \(key) \(value);")
        }
        return statements
    }
}
