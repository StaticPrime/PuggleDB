import Foundation

extension SQLServerCatalogReader {
    /// The T-SQL that creates the target as it is now, ending with a newline: a module’s own text (with its current
    /// name when it was renamed since), or a statement written from the catalog for tables, indexes, constraints,
    /// sequences, synonyms, schemas, types, XML schema collections, partition functions and schemes, statistics, plan
    /// guides, databases, users, roles and logins. Statements that must start a batch of their own are separated by
    /// `GO` lines. An encrypted module, and kinds PuggleDB doesn’t write out, throw a sentence.
    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        let text: String
        switch target {
        case .object(let ref, let kind):
            switch kind {
            case .table, .partitionedTable, .externalTable, .foreignTable: text = try await tableDefinition(ref, session: session)
            case .view, .materializedView: text = try await moduleDefinition(ref, session: session)
            case .sequence: text = try await sequenceDefinition(ref, session: session)
            case .synonym: text = try await synonymDefinition(ref, session: session)
            }
        case .routine(let routine):
            text = try await moduleDefinition(RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name), session: session)
        case .schema(let database, let name):
            text = try await schemaDefinition(name, database: database, session: session)
        case .index(let ref, let name):
            let details = try await self.details(of: ref, session: session)
            guard let index = details.indexes.first(where: { $0.name == name }) else { throw SQLServerCatalogErrors.missing("The index “\(name)”") }
            text = index.definition + ";"
        case .trigger(let ref, let name):
            text = try await triggerDefinition(SQLServerCatalogSQL.tableTrigger, name: name, owner: ref, database: ref.database, session: session)
        case .other(let kind, let database, let schema, let name, let parent):
            text = try await otherDefinition(kind: kind, database: database ?? parent?.database ?? session.defaultDatabase, schema: schema, name: name,
                                             parent: parent, session: session)
        }
        return text.hasSuffix("\n") ? text : text + "\n"
    }

    /// Definitions of the kinds `RelationalDefinitionTarget.other` names, by `SQLServerExplorerKind`’s words.
    func otherDefinition(kind: String, database: String, schema: String?, name: String, parent: RelationalObjectRef?,
                         session: any RelationalSession) async throws -> String {
        let ref = RelationalObjectRef(database: database, schema: schema ?? parent?.schema ?? "dbo", name: name)
        switch SQLServerExplorerKind(rawValue: kind) {
        case .table, .externalTable: return try await tableDefinition(ref, session: session)
        case .view, .storedProcedure, .function, .rule, .default: return try await moduleDefinition(ref, session: session)
        case .sequence: return try await sequenceDefinition(ref, session: session)
        case .synonym: return try await synonymDefinition(ref, session: session)
        case .schema: return try await schemaDefinition(name, database: database, session: session)
        case .userDefinedDataType, .userDefinedTableType, .userDefinedType: return try await typeDefinition(ref, session: session)
        case .xmlSchemaCollection: return try await xmlSchemaCollectionDefinition(ref, session: session)
        case .partitionFunction: return try await partitionFunctionDefinition(name, database: database, session: session)
        case .partitionScheme: return try await partitionSchemeDefinition(name, database: database, session: session)
        case .databaseTrigger:
            return try await triggerDefinition(SQLServerCatalogSQL.databaseTrigger, name: name, owner: nil, database: database, session: session)
        case .serverTrigger:
            return try await triggerDefinition(SQLServerCatalogSQL.serverTrigger, name: name, owner: nil, database: "master", session: session)
        case .trigger:
            guard let parent else { break }
            return try await triggerDefinition(SQLServerCatalogSQL.tableTrigger, name: name, owner: parent, database: database, session: session)
        case .index:
            guard let parent else { break }
            return try await definition(of: .index(parent, name), session: session)
        case .primaryKey, .uniqueKey, .foreignKey, .checkConstraint, .defaultConstraint, .edgeConstraint:
            guard let parent else { break }
            return try await constraintDefinition(name, on: parent, session: session)
        case .column:
            guard let parent else { break }
            let facts = try await sqlServerDetails(of: parent, session: session)
            guard let index = facts.details.columns.firstIndex(where: { $0.name == name }) else { throw SQLServerCatalogErrors.missing("The column “\(name)”") }
            return "ALTER TABLE \(SQLServerCatalogText.qualified(parent)) ADD " + Self.columnLine(facts.details.columns[index], facts: facts.columns[index], in: facts) + ";"
        case .statistic:
            guard let parent else { break }
            return try await SQLServerStatistics.createStatement(name, on: parent, session: session) + ";"
        case .planGuide: return try await planGuideDefinition(name, database: database, session: session)
        case .database: return try await databaseDefinition(name, session: session)
        case .user, .databaseRole, .applicationRole: return try await principalDefinition(name, database: database, session: session)
        case .login: return try await loginDefinition(name, session: session)
        default: break
        }
        throw SQLServerCatalogError("PuggleDB can’t write out a definition for “\(name)”.")
    }

    // MARK: Modules

    /// A view’s, procedure’s, function’s, rule’s or default’s text, with its current name when it was renamed; a CLR
    /// module’s CREATE … EXTERNAL NAME statement.
    func moduleDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        let features = await SQLServerCatalogFeatures.of(session, in: ref.database)
        let sql = SQLServerCatalogSQL.module(isAzureSQLDatabase: isAzureSQLDatabase(features, session: session))
        guard let row = try await session.query(sql, parameters: [SQLServerCatalogText.objectName(ref)], in: ref.database)
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("“\(ref.displayName)”") }
        if row.bool("is_encrypted") { throw Self.encrypted(ref.displayName) }
        if let text = row.optional("definition") { return SQLServerModuleHeader.definition(text, renamedTo: ref) }
        if let assembly = row.optional("assembly_name") {
            let (routine, parameters) = try await self.routine(ref, session: session)
            return Self.clrDefinition(routine, parameters: parameters, assembly: assembly, assemblyClass: row.optional("assembly_class") ?? "",
                                      method: row.optional("assembly_method"))
        }
        throw SQLServerCatalogError("There’s no definition to show for “\(ref.displayName)”: the server keeps no text for it.")
    }

    /// The sentence for an encrypted module.
    static func encrypted(_ name: String) -> SQLServerCatalogError {
        SQLServerCatalogError("“\(name)” is encrypted (WITH ENCRYPTION), so its definition can’t be shown or scripted.")
    }

    /// A CLR procedure’s, function’s or aggregate’s statement: its parameters and result, and the assembly code it runs.
    static func clrDefinition(_ routine: RelationalRoutine, parameters: [SQLServerParameterInfo], assembly: String, assemblyClass: String,
                              method: String?) -> String {
        let name = SQLServerCatalogText.qualified(routine.schema, routine.name)
        let arguments = parameters.filter { $0.position > 0 }.map(\.declaration).joined(separator: ", ")
        let external = "EXTERNAL NAME " + SQLServerCatalogText.quote(assembly) + "." + SQLServerCatalogText.quote(assemblyClass)
            + (method.map { "." + SQLServerCatalogText.quote($0) } ?? "")
        switch routine.kind {
        case .procedure:
            return "CREATE PROCEDURE \(name)" + (arguments.isEmpty ? "" : " " + arguments) + "\nAS " + external + ";"
        case .aggregate:
            return "CREATE AGGREGATE \(name) (\(arguments))\nRETURNS \(routine.result)\n" + external + ";"
        case .function, .tableFunction, .window:
            return "CREATE FUNCTION \(name) (\(arguments))\nRETURNS \(routine.result)\nAS " + external + ";"
        }
    }

    /// A trigger’s text from one of the trigger queries (`@trigger` names it, `@name` its table when it has one).
    func triggerDefinition(_ sql: String, name: String, owner: RelationalObjectRef?, database: String, session: any RelationalSession) async throws -> String {
        var parameters = [SQLServerCatalogText.name("@trigger", name)]
        if let owner { parameters.append(SQLServerCatalogText.objectName(owner)) }
        guard let row = try await session.query(sql, parameters: parameters, in: database).catalogRows.first else {
            throw SQLServerCatalogErrors.missing("The trigger “\(name)”")
        }
        if row.bool("is_encrypted") { throw Self.encrypted(name) }
        guard let text = row.optional("definition") else {
            throw SQLServerCatalogError("“\(name)” is a CLR trigger; its code is in an assembly, so there’s no T-SQL to show.")
        }
        if let owner { return SQLServerModuleHeader.definition(text, renamedTo: RelationalObjectRef(database: database, schema: owner.schema, name: name)) }
        return text
    }

    // MARK: Tables

    func tableDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        Self.createTable(try await sqlServerDetails(of: ref, session: session))
    }

    /// CREATE TABLE for a table as it is: its columns, keys and constraints, the period and system versioning, graph,
    /// memory-optimized and ledger options, where it’s stored, then its other indexes and its triggers. An external
    /// table gets CREATE EXTERNAL TABLE, its location one literal, as SQL Server takes it only as quoted text: when the
    /// text ends a line with a backslash, which SQL Server drops there along with the line break, a comment before the
    /// statement says so in the words the scripts that run it refuse it with.
    static func createTable(_ facts: SQLServerTableDetails) -> String {
        let details = facts.details
        let object = details.object
        let table = SQLServerCatalogText.qualified(object.ref)
        var lines: [String] = []
        for (column, columnFacts) in zip(details.columns, facts.columns) where columnFacts.graphColumn == nil {
            lines.append(columnLine(column, facts: columnFacts, in: facts))
        }
        if object.kind == .externalTable {
            var options: [String] = []
            var note = ""
            if let location = facts.externalLocation {
                options.append("LOCATION = N'" + ScalarText.doubling("'", in: location) + "'")
                if let problem = TSQLText.quotedOnlyProblem(location, "The location of “\(object.ref.displayName)”", takes: "an external table’s location") {
                    note = SQLServerScriptText.comment(problem) + "\n"
                }
            }
            if let source = facts.externalDataSource { options.append("DATA_SOURCE = " + SQLServerCatalogText.quote(source)) }
            if let format = facts.externalFileFormat { options.append("FILE_FORMAT = " + SQLServerCatalogText.quote(format)) }
            return note + "CREATE EXTERNAL TABLE \(table) (\n" + lines.map { "    " + $0 }.joined(separator: ",\n") + "\n)"
                + (options.isEmpty ? "" : "\nWITH (" + options.joined(separator: ", ") + ")") + ";"
        }
        if let start = facts.periodStart, let end = facts.periodEnd {
            lines.append("PERIOD FOR SYSTEM_TIME (\(SQLServerCatalogText.quote(start)), \(SQLServerCatalogText.quote(end)))")
        }
        for constraint in details.constraints where constraint.kind != .default {
            lines.append("CONSTRAINT \(SQLServerCatalogText.quote(constraint.name)) " + (constraint.kind == .check ? "CHECK " : "") + constraint.definition)
        }
        for edge in facts.edgeConstraints {
            lines.append("CONSTRAINT \(SQLServerCatalogText.quote(edge.name)) " + edge.definition + (edge.onDelete == .cascade ? " ON DELETE CASCADE" : ""))
        }
        var sql = "CREATE TABLE \(table) (\n" + lines.map { "    " + $0 }.joined(separator: ",\n") + "\n)"
        if object.traits.contains(.graphNode) { sql += " AS NODE" }
        if object.traits.contains(.graphEdge) { sql += " AS EDGE" }
        if !object.traits.contains(.memoryOptimized) {
            if let scheme = facts.partitionScheme, let column = facts.partitionColumn {
                sql += "\nON " + SQLServerCatalogText.quote(scheme) + "(" + SQLServerCatalogText.quote(column) + ")"
            } else if let filegroup = facts.filegroup, filegroup != "PRIMARY" {
                sql += "\nON " + SQLServerCatalogText.quote(filegroup)
            }
            if let lob = facts.largeValueFilegroup, lob != "PRIMARY", details.columns.contains(where: { isLargeValue($0.type.name) }) {
                sql += " TEXTIMAGE_ON " + SQLServerCatalogText.quote(lob)
            }
        }
        var options: [String] = []
        if object.traits.contains(.memoryOptimized) {
            options.append("MEMORY_OPTIMIZED = ON")
            if let durability = facts.durability { options.append("DURABILITY = " + durability) }
        }
        if let history = details.historyTable, object.traits.contains(.temporal) || facts.ledgerKind == "UPDATABLE" {
            var versioning = "HISTORY_TABLE = " + SQLServerCatalogText.qualified(history)
            if let retention = facts.historyRetention { versioning += ", HISTORY_RETENTION_PERIOD = " + retention }
            options.append("SYSTEM_VERSIONING = ON (" + versioning + ")")
        }
        if facts.ledgerKind == "UPDATABLE" { options.append("LEDGER = ON") }
        if facts.ledgerKind == "APPEND_ONLY" { options.append("LEDGER = ON (APPEND_ONLY = ON)") }
        if let compression = facts.compression, compression == "ROW" || compression == "PAGE",
           !details.indexes.contains(where: { $0.isClustered && $0.constraint == nil }) {
            options.append("DATA_COMPRESSION = " + compression)
        }
        if !options.isEmpty { sql += "\nWITH (" + options.joined(separator: ", ") + ")" }
        sql += ";"
        if let escalation = facts.lockEscalation, escalation != "TABLE" {
            sql += "\nALTER TABLE \(table) SET (LOCK_ESCALATION = \(escalation));"
        }
        for index in details.indexes where index.constraint == nil && !index.definition.isEmpty {
            sql += "\n" + index.definition + ";"
        }
        for trigger in details.triggers where !trigger.definition.isEmpty {
            sql += "\nGO\n" + trigger.definition.trimmingCharacters(in: .whitespacesAndNewlines) + "\nGO"
        }
        return sql
    }

    /// Whether a type keeps its values off the row (TEXTIMAGE_ON applies to it).
    static func isLargeValue(_ type: String) -> Bool {
        let lower = type.lowercased()
        return lower.hasSuffix("(max)") || ["text", "ntext", "image", "xml", "json"].contains(lower) || lower.hasPrefix("vector")
    }

    /// A column as CREATE TABLE writes it; `namesDefault` writes its default’s constraint name (table types can’t).
    static func columnLine(_ column: RelationalColumnInfo, facts: SQLServerColumnFacts, in table: SQLServerTableDetails, namesDefault: Bool = true) -> String {
        let name = SQLServerCatalogText.quote(column.name)
        if facts.isColumnSet { return name + " xml COLUMN_SET FOR ALL_SPARSE_COLUMNS" }
        if let computed = column.computedExpression {
            return name + " AS " + computed + (column.isPersisted ? " PERSISTED" : "") + (column.isPersisted && !column.isNullable ? " NOT NULL" : "")
        }
        var type = facts.userType.map { quoteTypeName($0, schema: facts.userTypeSchema) } ?? column.type.name
        if let collection = facts.xmlSchemaCollection {
            type = "xml(" + (facts.isXMLDocument ? "DOCUMENT " : "CONTENT ") + quoteTypeName(collection, schema: facts.xmlSchemaCollectionSchema) + ")"
        }
        var line = name + " " + type
        if let collation = column.collation, collation != table.databaseCollation, facts.userType == nil { line += " COLLATE " + collation }
        if column.isSparse { line += " SPARSE" }
        if facts.isFileStream { line += " FILESTREAM" }
        if column.identity != .none {
            line += " IDENTITY(\(column.identitySeed ?? "1"),\(column.identityIncrement ?? "1"))"
            if facts.isIdentityNotForReplication { line += " NOT FOR REPLICATION" }
        }
        if facts.isRowGUID { line += " ROWGUIDCOL" }
        if let generated = facts.generatedAlways {
            line += " GENERATED ALWAYS AS " + generated.clause + (column.isHidden ? " HIDDEN" : "")
        }
        if let masking = facts.maskingFunction { line += " MASKED WITH (FUNCTION = \(SQLServerScriptText.plainLiteral(masking)))" }
        if let encryption = facts.encryptionType, let key = facts.encryptionKey {
            line += " ENCRYPTED WITH (COLUMN_ENCRYPTION_KEY = \(SQLServerCatalogText.quote(key)), ENCRYPTION_TYPE = \(encryption)"
                + (facts.encryptionAlgorithm.map { ", ALGORITHM = '\($0)'" } ?? "") + ")"
        }
        line += column.isNullable ? " NULL" : " NOT NULL"
        if let expression = column.defaultExpression, facts.boundDefault == nil {
            if namesDefault, let constraint = column.defaultConstraintName { line += " CONSTRAINT " + SQLServerCatalogText.quote(constraint) }
            line += " DEFAULT " + expression
        }
        return line
    }

    /// A type’s name as a statement writes it: a user’s `schema.name` bracketed (`[dbo].[Phone]`), a system alias
    /// such as `sysname` as it is. The name is parted after `schema` when it starts with it, since a schema’s name may
    /// have a dot in it, else at its first dot.
    static func quoteTypeName(_ name: String, schema: String? = nil) -> String {
        let scalars = name.unicodeScalars
        if let schema, scalars.starts(with: (schema + ".").unicodeScalars) {
            return SQLServerCatalogText.qualified(schema, String(scalars.dropFirst(schema.unicodeScalars.count + 1)))
        }
        guard let dot = scalars.firstIndex(of: ".") else { return name }
        return SQLServerCatalogText.qualified(String(scalars[..<dot]), String(scalars[scalars.index(after: dot)...]))
    }

    /// ALTER TABLE … ADD CONSTRAINT for one of a table’s constraints.
    func constraintDefinition(_ name: String, on table: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        let facts = try await sqlServerDetails(of: table, session: session)
        let quotedTable = SQLServerCatalogText.qualified(table)
        if let edge = facts.edgeConstraints.first(where: { $0.name == name }) {
            return "ALTER TABLE \(quotedTable) ADD CONSTRAINT \(SQLServerCatalogText.quote(name)) " + edge.definition
                + (edge.onDelete == .cascade ? " ON DELETE CASCADE" : "") + ";"
        }
        guard let constraint = facts.details.constraints.first(where: { $0.name == name }) else {
            throw SQLServerCatalogErrors.missing("The constraint “\(name)”")
        }
        if constraint.kind == .default {
            return "ALTER TABLE \(quotedTable) ADD CONSTRAINT \(SQLServerCatalogText.quote(name)) DEFAULT \(constraint.definition) FOR "
                + SQLServerCatalogText.quote(constraint.columns.first ?? "") + ";"
        }
        let check = constraint.kind == .check || constraint.kind == .foreignKey ? (constraint.isTrusted ? " WITH CHECK" : " WITH NOCHECK") : ""
        var sql = "ALTER TABLE \(quotedTable)\(check) ADD CONSTRAINT \(SQLServerCatalogText.quote(name)) " + (constraint.kind == .check ? "CHECK " : "")
            + constraint.definition + ";"
        if !constraint.isEnabled, constraint.kind == .check || constraint.kind == .foreignKey {
            sql += "\nALTER TABLE \(quotedTable) NOCHECK CONSTRAINT \(SQLServerCatalogText.quote(name));"
        }
        return sql
    }

    // MARK: Sequences, synonyms, schemas and types

    func sequenceDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        guard let row = try await session.query(SQLServerCatalogSQL.sequence, parameters: [SQLServerCatalogText.objectName(ref)], in: ref.database)
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("The sequence “\(ref.displayName)”") }
        let userType = row.optional("type_name") ?? "bigint"
        let systemType = row.optional("system_type_name") ?? userType
        let type = userType.lowercased() == systemType.lowercased()
            ? SQLServerCatalogTypes.name(systemType, maxLength: nil, precision: row.int("precision"), scale: row.int("scale"))
            : TSQLText.quoteIdentifier(userType)
        var sql = "CREATE SEQUENCE \(SQLServerCatalogText.qualified(ref)) AS \(type)"
        sql += "\n    START WITH \(row.optional("start_value") ?? "1")"
        sql += "\n    INCREMENT BY \(row.optional("increment") ?? "1")"
        if let minimum = row.optional("minimum_value") { sql += "\n    MINVALUE \(minimum)" }
        if let maximum = row.optional("maximum_value") { sql += "\n    MAXVALUE \(maximum)" }
        sql += row.bool("is_cycling") ? "\n    CYCLE" : "\n    NO CYCLE"
        if !row.bool("is_cached") {
            sql += "\n    NO CACHE"
        } else if let size = row.int("cache_size") {
            sql += "\n    CACHE \(size)"
        } else {
            sql += "\n    CACHE"
        }
        return sql + ";"
    }

    func synonymDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        guard let row = try await session.query(SQLServerCatalogSQL.synonym, parameters: [SQLServerCatalogText.objectName(ref)], in: ref.database)
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("The synonym “\(ref.displayName)”") }
        return "CREATE SYNONYM \(SQLServerCatalogText.qualified(ref)) FOR \(try row.text("base_object_name"));"
    }

    func schemaDefinition(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        guard let row = try await session.query(SQLServerCatalogSQL.schema, parameters: [SQLServerCatalogText.name("@schema", name)], in: database)
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("The schema “\(name)”") }
        return "CREATE SCHEMA \(SQLServerCatalogText.quote(name))" + (row.optional("owner").map { " AUTHORIZATION " + SQLServerCatalogText.quote($0) } ?? "") + ";"
    }

    /// CREATE TYPE for an alias type (FROM), a table type (AS TABLE, from its hidden table’s details) or a CLR type
    /// (EXTERNAL NAME).
    func typeDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        let parameters = [SQLServerCatalogText.name("@schema", ref.schema), SQLServerCatalogText.name("@type", ref.name)]
        guard let row = try await session.query(SQLServerCatalogSQL.userType, parameters: parameters, in: ref.database).catalogRows.first else {
            throw SQLServerCatalogErrors.missing("The type “\(ref.displayName)”")
        }
        let name = SQLServerCatalogText.qualified(ref)
        if row.bool("is_assembly_type") {
            return "CREATE TYPE \(name)\nEXTERNAL NAME \(SQLServerCatalogText.quote(row.optional("assembly_name") ?? "")).\(SQLServerCatalogText.quote(row.optional("assembly_class") ?? ""));"
        }
        if row.bool("is_table_type"), let tableSchema = row.optional("table_schema"), let tableName = row.optional("table_name") {
            let facts = try await sqlServerDetails(of: RelationalObjectRef(database: ref.database, schema: tableSchema, name: tableName), session: session)
            // A table type’s constraints can’t be named, so its defaults are written without their names.
            var lines = zip(facts.details.columns, facts.columns).map { Self.columnLine($0, facts: $1, in: facts, namesDefault: false) }
            for constraint in facts.details.constraints where constraint.kind != .default {
                lines.append(constraint.kind == .check ? "CHECK " + constraint.definition : constraint.definition)
            }
            for index in facts.details.indexes where index.constraint == nil {
                let kind = index.method.contains("hash") ? "NONCLUSTERED HASH" : index.isClustered ? "CLUSTERED" : "NONCLUSTERED"
                lines.append("INDEX \(SQLServerCatalogText.quote(index.name)) \(index.isUnique ? "UNIQUE " : "")\(kind) (" + SQLServerTableDetailsReader.keys(index.keys) + ")")
            }
            return "CREATE TYPE \(name) AS TABLE (\n" + lines.map { "    " + $0 }.joined(separator: ",\n") + "\n)"
                + (row.bool("is_memory_optimized") ? "\nWITH (MEMORY_OPTIMIZED = ON)" : "") + ";"
        }
        let base = SQLServerCatalogTypes.name(row.optional("system_type_name") ?? "", maxLength: row.int("max_length"), precision: row.int("precision"),
                                              scale: row.int("scale"))
        return "CREATE TYPE \(name) FROM \(base)" + (row.bool("is_nullable") ? " NULL" : " NOT NULL") + ";"
    }

    func xmlSchemaCollectionDefinition(_ ref: RelationalObjectRef, session: any RelationalSession) async throws -> String {
        let parameters = [SQLServerCatalogText.name("@schema", ref.schema), SQLServerCatalogText.name("@collection", ref.name)]
        guard let content = try await session.query(SQLServerCatalogSQL.xmlSchemaCollection, parameters: parameters, in: ref.database)
            .catalogRows.first?.optional("content") else { throw SQLServerCatalogErrors.missing("The XML schema collection “\(ref.displayName)”") }
        // The collection’s text is a constant or a variable, never text joined on.
        return TSQLVariables.declaring { "CREATE XML SCHEMA COLLECTION \(SQLServerCatalogText.qualified(ref)) AS \($0.text(content));" }
    }

    // MARK: Storage

    func partitionFunctionDefinition(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        let results = try await session.execute(SQLServerCatalogSQL.partitionFunction, parameters: [SQLServerCatalogText.name("@function", name)],
                                                in: database).filter(\.hasResultSet)
        guard results.count >= 2, let row = results[0].catalogRows.first else { throw SQLServerCatalogErrors.missing("The partition function “\(name)”") }
        let systemType = row.optional("system_type_name") ?? "int"
        let userType = row.optional("type_name") ?? systemType
        let type = userType.lowercased() == systemType.lowercased()
            ? SQLServerCatalogTypes.name(systemType, maxLength: row.int("max_length"), precision: row.int("precision"), scale: row.int("scale"))
            : TSQLText.quoteIdentifier(userType)
        let category = SQLServerCatalogTypes.category(systemType)
        let values = results[1].catalogRows.map { literal($0.optional("value"), category: category) }
        return "CREATE PARTITION FUNCTION \(SQLServerCatalogText.quote(name)) (\(type))\nAS RANGE \(row.bool("boundary_value_on_right") ? "RIGHT" : "LEFT") FOR VALUES ("
            + values.joined(separator: ", ") + ");"
    }

    /// A boundary value written as a literal of its category: numbers and binary as they are, everything else quoted.
    /// A boundary value is a constant expression, so text one literal can’t hold (a backslash right before a line break,
    /// which SQL Server would drop with the break) is joined from pieces (`TSQLText.stringLiteral`).
    func literal(_ text: String?, category: RelationalValueCategory) -> String {
        guard let text else { return "NULL" }
        switch category {
        case .integer, .decimal, .floatingPoint, .money, .boolean, .binary: return text
        default: return TSQLText.stringLiteral(text)
        }
    }

    func partitionSchemeDefinition(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        let results = try await session.execute(SQLServerCatalogSQL.partitionScheme, parameters: [SQLServerCatalogText.name("@scheme", name)], in: database)
            .filter(\.hasResultSet)
        guard results.count >= 2, let row = results[0].catalogRows.first else { throw SQLServerCatalogErrors.missing("The partition scheme “\(name)”") }
        let filegroups = results[1].catalogRows.compactMap { $0.optional("filegroup") }.map(SQLServerCatalogText.quote)
        return "CREATE PARTITION SCHEME \(SQLServerCatalogText.quote(name))\nAS PARTITION \(SQLServerCatalogText.quote(try row.text("function_name")))\nTO ("
            + filegroups.joined(separator: ", ") + ");"
    }

    func planGuideDefinition(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        guard let row = try await session.query(SQLServerCatalogSQL.planGuide, parameters: [SQLServerCatalogText.name("@guide", name)], in: database)
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("The plan guide “\(name)”") }
        // A procedure’s argument takes no expression, so text one literal can’t hold (a statement with a backslash
        // right before a line break) goes in a variable declared first.
        var variables = TSQLVariables()
        func text(_ value: String?) -> String { value.map { variables.text($0) } ?? "NULL" }
        let guide = variables.text(name)
        var arguments = ["@name = " + guide, "@stmt = " + text(row.optional("query_text") ?? "")]
        switch row.optional("scope_type_desc") {
        case "OBJECT":
            arguments.append("@type = N'OBJECT'")
            arguments.append("@module_or_batch = " + text(SQLServerCatalogText.qualified(row.optional("scope_schema") ?? "dbo", row.optional("scope_name") ?? "")))
        case "TEMPLATE":
            arguments.append("@type = N'TEMPLATE'")
            arguments.append("@module_or_batch = NULL")
        default:
            arguments.append("@type = N'SQL'")
            arguments.append("@module_or_batch = " + text(row.optional("scope_batch")))
        }
        arguments.append("@params = " + text(row.optional("parameters")))
        arguments.append("@hints = " + text(row.optional("hints")))
        var sql = "EXEC sys.sp_create_plan_guide\n    " + arguments.joined(separator: ",\n    ") + ";"
        if row.bool("is_disabled") { sql += "\nEXEC sys.sp_control_plan_guide @operation = N'DISABLE', @name = \(guide);" }
        return variables.statement(sql)
    }

    // MARK: Databases and principals

    func databaseDefinition(_ name: String, session: any RelationalSession) async throws -> String {
        let row = try await session.query(SQLServerCatalogSQL.database, parameters: [SQLServerCatalogText.name("@database", name)], in: "master")
            .catalogRows.first
        guard let row else { throw SQLServerCatalogErrors.missing("The database “\(name)”") }
        var sql = "CREATE DATABASE \(SQLServerCatalogText.quote(name))"
        if let collation = row.optional("collation_name"), collation != row.optional("server_collation") { sql += " COLLATE " + collation }
        return sql + ";"
    }

    /// CREATE USER, ROLE or APPLICATION ROLE, with a role’s members. Passwords can’t be read back, so a password clause
    /// is left empty for the person to fill in.
    func principalDefinition(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        let results = try await session.execute(SQLServerCatalogSQL.databasePrincipal, parameters: [SQLServerCatalogText.name("@principal", name)],
                                                in: database).filter(\.hasResultSet)
        guard results.count >= 2, let row = results[0].catalogRows.first else { throw SQLServerCatalogErrors.missing("The user or role “\(name)”") }
        let quoted = SQLServerCatalogText.quote(name)
        let schema = row.optional("default_schema_name").map { " WITH DEFAULT_SCHEMA = " + SQLServerCatalogText.quote($0) } ?? ""
        let password = "PASSWORD = N'' /* Enter a password: the server doesn’t give it back. */"
        switch row.optional("type") {
        case "R":
            var sql = "CREATE ROLE \(quoted)" + (row.optional("owner").map { " AUTHORIZATION " + SQLServerCatalogText.quote($0) } ?? "") + ";"
            for member in results[1].catalogRows.compactMap({ $0.optional("member") }) {
                sql += "\nALTER ROLE \(quoted) ADD MEMBER \(SQLServerCatalogText.quote(member));"
            }
            return sql
        case "A":
            return "CREATE APPLICATION ROLE \(quoted) WITH " + (row.optional("default_schema_name").map { "DEFAULT_SCHEMA = " + SQLServerCatalogText.quote($0) + ", " } ?? "")
                + password + ";"
        case "E", "X":
            return "CREATE USER \(quoted) FROM EXTERNAL PROVIDER" + schema + ";"
        case "C", "K":
            throw SQLServerCatalogError("“\(name)” is mapped to a certificate or key; PuggleDB doesn’t write out such users.")
        default:
            if let login = row.optional("login_name") { return "CREATE USER \(quoted) FOR LOGIN \(SQLServerCatalogText.quote(login))" + schema + ";" }
            if row.optional("authentication_type_desc") == "DATABASE" {
                return "CREATE USER \(quoted) WITH " + password + (row.optional("default_schema_name").map { ", DEFAULT_SCHEMA = " + SQLServerCatalogText.quote($0) } ?? "") + ";"
            }
            return "CREATE USER \(quoted) WITHOUT LOGIN" + schema + ";"
        }
    }

    func loginDefinition(_ name: String, session: any RelationalSession) async throws -> String {
        guard let row = try await session.query(SQLServerCatalogSQL.login, parameters: [SQLServerCatalogText.name("@principal", name)], in: "master")
            .catalogRows.first else { throw SQLServerCatalogErrors.missing("The login “\(name)”") }
        let quoted = SQLServerCatalogText.quote(name)
        var options: [String] = []
        if let database = row.optional("default_database_name") { options.append("DEFAULT_DATABASE = " + SQLServerCatalogText.quote(database)) }
        if let language = row.optional("default_language_name") { options.append("DEFAULT_LANGUAGE = " + SQLServerCatalogText.quote(language)) }
        var sql: String
        switch row.optional("type") {
        case "U", "G":
            sql = "CREATE LOGIN \(quoted) FROM WINDOWS" + (options.isEmpty ? "" : " WITH " + options.joined(separator: ", ")) + ";"
        case "E", "X":
            sql = "CREATE LOGIN \(quoted) FROM EXTERNAL PROVIDER;"
        case "S":
            options.insert("PASSWORD = N'' /* Enter a password: the server doesn’t give it back. */", at: 0)
            options.append("CHECK_POLICY = " + (row.bool("is_policy_checked") ? "ON" : "OFF"))
            options.append("CHECK_EXPIRATION = " + (row.bool("is_expiration_checked") ? "ON" : "OFF"))
            sql = "CREATE LOGIN \(quoted) WITH " + options.joined(separator: ", ") + ";"
        default:
            throw SQLServerCatalogError("“\(name)” is mapped to a certificate or key; PuggleDB doesn’t write out such logins.")
        }
        if row.bool("is_disabled") { sql += "\nALTER LOGIN \(quoted) DISABLE;" }
        return sql
    }
}
