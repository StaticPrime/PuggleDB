import Foundation

/// Scripts for the objects that aren’t tables or modules: schemas, sequences, synonyms, alias, table and CLR types, XML
/// schema collections, partition functions and schemes, and assemblies. Each reads what it needs from the catalog and
/// writes CREATE (and its DROP) with its extended properties and permissions.
enum SQLServerObjectScripts {
    typealias Statements = SQLServerScriptStatements

    // MARK: Schemas

    /// The schemas every database has: `dbo`, `guest`, `sys`, `INFORMATION_SCHEMA` and the fixed roles’ schemas.
    static let builtInSchemas: Set<String> = ["dbo", "guest", "sys", "information_schema", "db_owner", "db_accessadmin", "db_securityadmin", "db_ddladmin",
                                              "db_backupoperator", "db_datareader", "db_datawriter", "db_denydatareader", "db_denydatawriter"]

    /// Whether a schema is one every database has, which a script never makes.
    static func isBuiltInSchema(_ name: String) -> Bool {
        builtInSchemas.contains(name.lowercased())
    }

    static func schema(_ name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws -> SQLServerObjectScript {
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("schema", "SELECT s.schema_id, s.name, USER_NAME(s.principal_id) AS owner FROM sys.schemas AS s WHERE s.name = \(literal);"),
            ("properties", propertiesSQL(classCode: 3, idExpression: "SCHEMA_ID(\(literal))")),
            ("permissions", permissionsSQL(classCode: 3, idExpression: "SCHEMA_ID(\(literal))")),
        ], prologue: "", in: database, session: session)
        guard let row = sets["schema"]?.first else { throw SQLServerScriptingError.notFound("The schema “\(name)”", database: database) }
        if let id = row.int("schema_id"), id < 5 || id >= 16384 {
            throw SQLServerScriptingError(.notScriptable, "The schema “\(name)” is built into SQL Server, so it isn’t scripted.")
        }
        var script = SQLServerObjectScript()
        var create = "CREATE SCHEMA " + SQLServerScriptText.quote(name)
        if let owner = row.optional("owner"), owner != "dbo" || context.options.includeOwner {
            create += " AUTHORIZATION " + SQLServerScriptText.quote(owner)
        }
        create += ";"
        if context.options.checkExistence {
            // sp_executesql takes its statement as a constant or a variable, never as text joined on.
            var variables = SQLServerScriptText.variables()
            let statement = variables.text(create)
            create = variables.statement(Statements.guarded("SCHEMA_ID(\(literal)) IS NULL", "EXEC sys.sp_executesql \(statement);"))
        }
        script.create = [SQLServerScriptBatch(create)]
        if context.options.includeExtendedProperties {
            script.properties = (sets["properties"] ?? []).map {
                Statements.addProperty($0.text("name"), value: $0.optional("value"), levels: .init([("SCHEMA", name)]),
                                       checkExistence: context.options.checkExistence)
            }
        }
        if context.options.includePermissions {
            script.permissions = Statements.permissions(sets["permissions"] ?? [], on: "SCHEMA::" + SQLServerScriptText.quote(name))
        }
        return script
    }

    static func dropSchema(_ name: String, context: SQLServerScriptContext) -> String {
        Statements.drop("SCHEMA", SQLServerScriptText.quote(name), checkExistence: context.options.checkExistence, target: context.target,
                        exists: "SCHEMA_ID(\(SQLServerScriptText.literal(name))) IS NOT NULL")
    }

    // MARK: Sequences

    /// What a sequence’s CREATE and ALTER say.
    struct Sequence: Sendable {
        var name: SQLServerQualifiedName
        var type: String
        var start: String
        var increment: String
        var minimum: String
        var maximum: String
        var isCycling: Bool
        var isCached: Bool
        var cacheSize: Int?
        var current: String?
        var lastUsed: String?
    }

    static func readSequence(schema: String, name: String, database: String, session: any RelationalSession) async throws -> (Sequence, [String: [SQLServerScriptRow]]) {
        let prologue = "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema))) "
            + "AND o.name = \(SQLServerScriptText.literal(name)) AND o.type = 'SO');"
        let main = """
            SELECT tp.name AS type_name, SCHEMA_NAME(tp.schema_id) AS type_schema, tp.is_user_defined, sq.precision, sq.scale,
                CONVERT(nvarchar(50), sq.start_value) AS start_value, CONVERT(nvarchar(50), sq.increment) AS increment,
                CONVERT(nvarchar(50), sq.minimum_value) AS minimum_value, CONVERT(nvarchar(50), sq.maximum_value) AS maximum_value,
                sq.is_cycling, sq.is_cached, sq.cache_size, CONVERT(nvarchar(50), sq.current_value) AS current_value,
                CONVERT(nvarchar(50), sq.last_used_value) AS last_used_value, USER_NAME(sq.principal_id) AS owner
            FROM sys.sequences AS sq
            JOIN sys.types AS tp ON tp.user_type_id = sq.user_type_id
            WHERE sq.object_id = @id;
            """
        let sets = try await SQLServerScriptCatalog.named([("sequence", main), ("properties", propertiesSQL(classCode: 1, idExpression: "@id")),
                                                           ("permissions", permissionsSQL(classCode: 1, idExpression: "@id"))],
                                                          prologue: prologue, in: database, session: session)
        guard let row = sets["sequence"]?.first else {
            throw SQLServerScriptingError.notFound("The sequence “\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        let typeName = row.text("type_name")
        let type = row.bool("is_user_defined")
            ? SQLServerScriptText.qualified(row.text("type_schema"), typeName)
            : (["decimal", "numeric"].contains(typeName) ? "\(typeName)(\(row.int("precision") ?? 18), 0)" : typeName)
        let sequence = Sequence(name: SQLServerQualifiedName(schema: schema, name: name), type: type, start: row.text("start_value"),
                                increment: row.text("increment"), minimum: row.text("minimum_value"), maximum: row.text("maximum_value"),
                                isCycling: row.bool("is_cycling"), isCached: row.bool("is_cached"), cacheSize: row.int("cache_size"),
                                current: row.optional("current_value"), lastUsed: row.optional("last_used_value"))
        return (sequence, sets)
    }

    static func sequence(schema: String, name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let (sequence, sets) = try await readSequence(schema: schema, name: name, database: database, session: session)
        var create = "CREATE SEQUENCE \(sequence.name.sql)\n    AS \(sequence.type)\n    START WITH \(sequence.start)\n    INCREMENT BY \(sequence.increment)\n"
            + "    MINVALUE \(sequence.minimum)\n    MAXVALUE \(sequence.maximum)\n    \(sequence.isCycling ? "CYCLE" : "NO CYCLE")\n    "
            + cacheClause(sequence) + ";"
        if context.options.checkExistence {
            create = Statements.guarded(Statements.objectMissing(sequence.name, type: "SO"), create)
        }
        var script = SQLServerObjectScript(create: [SQLServerScriptBatch(create)])
        if context.options.includeOwner, let owner = sets["sequence"]?.first?.optional("owner") {
            script.properties.append(Statements.owner("OBJECT::" + sequence.name.sql, owner: owner))
        }
        script.properties += objectProperties(sets["properties"] ?? [], schema: schema, type: "SEQUENCE", name: name, context: context)
        if context.options.includePermissions {
            script.permissions = Statements.permissions(sets["permissions"] ?? [], on: sequence.name.sql)
        }
        return script
    }

    /// ALTER SEQUENCE with every option as it is now, ready to change; RESTART is left as a comment.
    static func alterSequence(schema: String, name: String, database: String, session: any RelationalSession) async throws -> String {
        let (sequence, _) = try await readSequence(schema: schema, name: name, database: database, session: session)
        let restart = "    -- RESTART WITH \(sequence.start)\n"
        return "ALTER SEQUENCE \(sequence.name.sql)\n" + restart + "    INCREMENT BY \(sequence.increment)\n    MINVALUE \(sequence.minimum)\n"
            + "    MAXVALUE \(sequence.maximum)\n    \(sequence.isCycling ? "CYCLE" : "NO CYCLE")\n    " + cacheClause(sequence) + ";"
    }

    private static func cacheClause(_ sequence: Sequence) -> String {
        guard sequence.isCached else { return "NO CACHE" }
        return sequence.cacheSize.map { "CACHE \($0)" } ?? "CACHE"
    }

    // MARK: Synonyms

    static func synonym(schema: String, name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let prologue = "DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema))) "
            + "AND o.name = \(SQLServerScriptText.literal(name)) AND o.type = 'SN');"
        let sets = try await SQLServerScriptCatalog.named([
            ("synonym", "SELECT sn.base_object_name, USER_NAME(sn.principal_id) AS owner FROM sys.synonyms AS sn WHERE sn.object_id = @id;"),
            ("properties", propertiesSQL(classCode: 1, idExpression: "@id")), ("permissions", permissionsSQL(classCode: 1, idExpression: "@id")),
        ], prologue: prologue, in: database, session: session)
        guard let row = sets["synonym"]?.first else {
            throw SQLServerScriptingError.notFound("The synonym “\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        let qualified = SQLServerQualifiedName(schema: schema, name: name)
        var create = "CREATE SYNONYM \(qualified.sql) FOR \(row.text("base_object_name"));"
        if context.options.checkExistence { create = Statements.guarded(Statements.objectMissing(qualified, type: "SN"), create) }
        var script = SQLServerObjectScript(create: [SQLServerScriptBatch(create)])
        if context.options.includeOwner, let owner = row.optional("owner") {
            script.properties.append(Statements.owner("OBJECT::" + qualified.sql, owner: owner))
        }
        script.properties += objectProperties(sets["properties"] ?? [], schema: schema, type: "SYNONYM", name: name, context: context)
        if context.options.includePermissions { script.permissions = Statements.permissions(sets["permissions"] ?? [], on: qualified.sql) }
        return script
    }

    // MARK: Types

    /// Which kind of user-defined type a name is.
    enum TypeKind: Sendable {
        case alias, table, clr
    }

    /// Finds a user-defined type’s kind and ID.
    static func typeKind(schema: String, name: String, database: String, session: any RelationalSession) async throws -> (TypeKind, Int) {
        let sql = """
            SELECT tp.user_type_id, tp.is_table_type, tp.is_assembly_type FROM sys.types AS tp
            WHERE tp.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema))) AND tp.name = \(SQLServerScriptText.literal(name)) AND tp.is_user_defined = 1;
            """
        guard let row = try await SQLServerScriptCatalog.rows(sql, in: database, session: session).first, let id = row.int("user_type_id") else {
            throw SQLServerScriptingError.notFound("The type “\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        return (row.bool("is_table_type") ? .table : row.bool("is_assembly_type") ? .clr : .alias, id)
    }

    static func type(schema: String, name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let (kind, id) = try await typeKind(schema: schema, name: name, database: database, session: session)
        let qualified = SQLServerQualifiedName(schema: schema, name: name)
        let sets = try await SQLServerScriptCatalog.named([
            ("type", """
                SELECT bt.name AS base_type, tp.max_length, tp.precision, tp.scale, tp.is_nullable, tp.collation_name, at.assembly_class, a.name AS assembly_name,
                    OBJECT_SCHEMA_NAME(NULLIF(tp.rule_object_id, 0)) AS rule_schema, OBJECT_NAME(NULLIF(tp.rule_object_id, 0)) AS rule_name,
                    OBJECT_SCHEMA_NAME(NULLIF(tp.default_object_id, 0)) AS default_schema, OBJECT_NAME(NULLIF(tp.default_object_id, 0)) AS default_name,
                    tt.is_memory_optimized, CAST(DATABASEPROPERTYEX(DB_NAME(), 'Collation') AS nvarchar(128)) AS database_collation
                FROM sys.types AS tp
                LEFT JOIN sys.types AS bt ON bt.user_type_id = tp.system_type_id
                LEFT JOIN sys.assembly_types AS at ON at.user_type_id = tp.user_type_id
                LEFT JOIN sys.assemblies AS a ON a.assembly_id = at.assembly_id
                LEFT JOIN sys.table_types AS tt ON tt.user_type_id = tp.user_type_id
                WHERE tp.user_type_id = \(id);
                """),
            ("properties", propertiesSQL(classCode: 6, idExpression: String(id))),
            ("permissions", permissionsSQL(classCode: 6, idExpression: String(id))),
        ], prologue: "", in: database, session: session)
        guard let row = sets["type"]?.first else { throw SQLServerScriptingError.notFound("The type “\(qualified.display)”", database: database) }
        var script = SQLServerObjectScript()
        var create: String
        var after: [String] = []
        // The bindings’ batch: a procedure’s argument takes no expression, so a name a literal can’t hold in one piece
        // goes in a variable.
        var variables = SQLServerScriptText.variables()
        switch kind {
        case .alias:
            let base = SQLServerScriptText.systemTypeName(row.text("base_type"), maxLength: row.int("max_length") ?? 0, precision: row.int("precision") ?? 0,
                                                          scale: row.int("scale") ?? 0)
            create = "CREATE TYPE \(qualified.sql) FROM \(base) \(row.bool("is_nullable") ? "NULL" : "NOT NULL");"
            if let rule = row.optional("rule_name") {
                after.append("EXEC sys.sp_bindrule @rulename = \(variables.text(SQLServerQualifiedName(schema: row.text("rule_schema"), name: rule).sql)), "
                             + "@objname = \(variables.text(qualified.sql));")
            }
            if let boundDefault = row.optional("default_name") {
                after.append("EXEC sys.sp_bindefault @defname = \(variables.text(SQLServerQualifiedName(schema: row.text("default_schema"), name: boundDefault).sql)), "
                             + "@objname = \(variables.text(qualified.sql));")
            }
        case .clr:
            create = "CREATE TYPE \(qualified.sql)\nEXTERNAL NAME \(SQLServerScriptText.quote(row.text("assembly_name"))).\(SQLServerScriptText.quote(row.text("assembly_class")));"
        case .table:
            let table = try await SQLServerTableDefinition.read(.tableType, schema: schema, name: name, database: database, parts: [.indexes, .constraints],
                                                                 context: context, session: session)
            create = tableType(table, name: qualified, isMemoryOptimized: row.bool("is_memory_optimized"), context: context)
        }
        if context.options.checkExistence {
            create = Statements.guarded("TYPE_ID(\(SQLServerScriptText.literal(qualified.sql))) IS NULL", create)
        }
        script.create = [SQLServerScriptBatch(create)] + (after.isEmpty ? [] : [SQLServerScriptBatch(variables.statement(after.joined(separator: "\n")))])
        if context.options.includeExtendedProperties {
            script.properties = (sets["properties"] ?? []).map {
                Statements.addProperty($0.text("name"), value: $0.optional("value"), levels: .object(schema: schema, type: "TYPE", name: name),
                                       checkExistence: context.options.checkExistence)
            }
        }
        if context.options.includePermissions {
            script.permissions = Statements.permissions(sets["permissions"] ?? [], on: "TYPE::" + qualified.sql)
        }
        return script
    }

    /// CREATE TYPE … AS TABLE: columns with their defaults inline (a table type can’t be altered), unnamed keys and
    /// checks (a table type’s constraints have no names), and indexes.
    static func tableType(_ table: SQLServerTableDefinition, name: SQLServerQualifiedName, isMemoryOptimized: Bool, context: SQLServerScriptContext) -> String {
        var memory = table
        memory.isMemoryOptimized = isMemoryOptimized
        var elements = memory.declaredColumns.map { SQLServerTableScript.columnDefinition($0, table: memory, context: context) }
        for index in memory.indexes where index.isConstraint {
            elements.append(SQLServerTableScript.keyConstraint(index, table: memory, context: context))
        }
        for check in memory.checks {
            elements.append("CHECK " + SQLServerScriptText.parenthesized(check.definition))
        }
        for index in memory.indexes where !index.isConstraint {
            if isMemoryOptimized {
                elements.append(SQLServerTableScript.inlineIndex(index, table: memory))
            } else {
                elements.append("INDEX \(SQLServerScriptText.quote(index.name)) " + (index.isClustered ? "CLUSTERED" : "NONCLUSTERED")
                                + " (" + SQLServerTableScript.keyList(index, directions: true, table: memory) + ")")
            }
        }
        return "CREATE TYPE \(name.sql) AS TABLE (\n    " + elements.joined(separator: ",\n    ") + "\n)"
            + (isMemoryOptimized ? "\nWITH (MEMORY_OPTIMIZED = ON)" : "") + ";"
    }

    static func dropType(_ name: SQLServerQualifiedName, context: SQLServerScriptContext) -> String {
        Statements.drop("TYPE", name.sql, checkExistence: context.options.checkExistence, target: context.target,
                        exists: "TYPE_ID(\(SQLServerScriptText.literal(name.sql))) IS NOT NULL")
    }

    // MARK: XML schema collections

    static func xmlSchemaCollection(schema: String, name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let qualified = SQLServerQualifiedName(schema: schema, name: name)
        let idExpression = "(SELECT x.xml_collection_id FROM sys.xml_schema_collections AS x WHERE x.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema))) "
            + "AND x.name = \(SQLServerScriptText.literal(name)))"
        let sets = try await SQLServerScriptCatalog.named([
            ("collection", "SELECT CONVERT(nvarchar(max), XML_SCHEMA_NAMESPACE(\(SQLServerScriptText.literal(schema)), \(SQLServerScriptText.literal(name)))) AS content "
                + "WHERE \(idExpression) IS NOT NULL;"),
            ("properties", propertiesSQL(classCode: 10, idExpression: idExpression)), ("permissions", permissionsSQL(classCode: 10, idExpression: idExpression)),
        ], prologue: "", in: database, session: session)
        guard let row = sets["collection"]?.first, let content = row.optional("content") else {
            throw SQLServerScriptingError.notFound("The XML schema collection “\(qualified.display)”", database: database)
        }
        // The collection’s text is a constant or a variable, never text joined on.
        var variables = SQLServerScriptText.variables()
        var create = "CREATE XML SCHEMA COLLECTION \(qualified.sql) AS \(variables.text(content));"
        if context.options.checkExistence {
            create = Statements.guarded("NOT EXISTS (SELECT 1 FROM sys.xml_schema_collections WHERE schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema))) "
                                        + "AND name = \(SQLServerScriptText.literal(name)))", create)
        }
        var script = SQLServerObjectScript(create: [SQLServerScriptBatch(variables.statement(create))])
        if context.options.includeExtendedProperties {
            script.properties = (sets["properties"] ?? []).map {
                Statements.addProperty($0.text("name"), value: $0.optional("value"), levels: .object(schema: schema, type: "XML SCHEMA COLLECTION", name: name),
                                       checkExistence: context.options.checkExistence)
            }
        }
        if context.options.includePermissions {
            script.permissions = Statements.permissions(sets["permissions"] ?? [], on: "XML SCHEMA COLLECTION::" + qualified.sql)
        }
        return script
    }

    static func dropXMLSchemaCollection(_ name: SQLServerQualifiedName, context: SQLServerScriptContext) -> String {
        let drop = "DROP XML SCHEMA COLLECTION \(name.sql);"
        guard context.options.checkExistence else { return drop }
        return Statements.guarded("EXISTS (SELECT 1 FROM sys.xml_schema_collections WHERE schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(name.schema))) "
                                  + "AND name = \(SQLServerScriptText.literal(name.name)))", drop)
    }

    // MARK: Partition functions and schemes

    static func partitionFunction(_ name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("function", """
                SELECT pf.boundary_value_on_right, tp.name AS type_name, pp.max_length, pp.precision, pp.scale, pp.collation_name
                FROM sys.partition_functions AS pf
                JOIN sys.partition_parameters AS pp ON pp.function_id = pf.function_id
                JOIN sys.types AS tp ON tp.user_type_id = pp.user_type_id
                WHERE pf.name = \(literal);
                """),
            ("values", """
                SELECT prv.boundary_id, CAST(SQL_VARIANT_PROPERTY(prv.value, 'BaseType') AS sysname) AS base_type,
                    CASE WHEN CAST(SQL_VARIANT_PROPERTY(prv.value, 'BaseType') AS sysname) IN (N'date', N'datetime', N'datetime2', N'smalldatetime')
                            THEN CONVERT(nvarchar(4000), CONVERT(datetime2(7), prv.value), 126)
                        WHEN CAST(SQL_VARIANT_PROPERTY(prv.value, 'BaseType') AS sysname) = N'datetimeoffset'
                            THEN CONVERT(nvarchar(4000), CONVERT(datetimeoffset(7), prv.value), 127)
                        WHEN CAST(SQL_VARIANT_PROPERTY(prv.value, 'BaseType') AS sysname) = N'time'
                            THEN CONVERT(nvarchar(4000), CONVERT(time(7), prv.value), 114)
                        WHEN CAST(SQL_VARIANT_PROPERTY(prv.value, 'BaseType') AS sysname) IN (N'binary', N'varbinary')
                            THEN CONVERT(nvarchar(4000), CONVERT(varbinary(8000), prv.value), 1)
                        ELSE CONVERT(nvarchar(4000), prv.value) END AS value
                FROM sys.partition_range_values AS prv
                JOIN sys.partition_functions AS pf ON pf.function_id = prv.function_id
                WHERE pf.name = \(literal)
                ORDER BY prv.boundary_id;
                """),
        ], prologue: "", in: database, session: session)
        guard let row = sets["function"]?.first else { throw SQLServerScriptingError.notFound("The partition function “\(name)”", database: database) }
        let typeName = row.text("type_name")
        let type = SQLServerScriptText.systemTypeName(typeName, maxLength: row.int("max_length") ?? 0, precision: row.int("precision") ?? 0,
                                                      scale: row.int("scale") ?? 0)
        let values = (sets["values"] ?? []).map { value -> String in
            let base = value.optional("base_type") ?? typeName
            return SQLServerScriptLiterals.value(value.optional("value"), baseType: ["date", "datetime2", "datetimeoffset", "time"].contains(base) ? "nvarchar" : base)
        }
        var create = "CREATE PARTITION FUNCTION \(SQLServerScriptText.quote(name)) (\(type))\nAS RANGE \(row.bool("boundary_value_on_right") ? "RIGHT" : "LEFT") "
            + "FOR VALUES (" + values.joined(separator: ", ") + ");"
        if context.options.checkExistence {
            create = Statements.guarded("NOT EXISTS (SELECT 1 FROM sys.partition_functions WHERE name = \(literal))", create)
        }
        return SQLServerObjectScript(create: [SQLServerScriptBatch(create)])
    }

    static func partitionScheme(_ name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("scheme", """
                SELECT pf.name AS function_name FROM sys.partition_schemes AS ps JOIN sys.partition_functions AS pf ON pf.function_id = ps.function_id
                WHERE ps.name = \(literal);
                """),
            ("destinations", """
                SELECT ds.name FROM sys.partition_schemes AS ps
                JOIN sys.destination_data_spaces AS dds ON dds.partition_scheme_id = ps.data_space_id
                JOIN sys.data_spaces AS ds ON ds.data_space_id = dds.data_space_id
                WHERE ps.name = \(literal)
                ORDER BY dds.destination_id;
                """),
        ], prologue: "", in: database, session: session)
        guard let row = sets["scheme"]?.first else { throw SQLServerScriptingError.notFound("The partition scheme “\(name)”", database: database) }
        let destinations = (sets["destinations"] ?? []).map { $0.text("name") }
        let to: String
        if !context.target.hasFilegroups || (!destinations.isEmpty && Set(destinations).count == 1) {
            to = "ALL TO (" + SQLServerScriptText.quote(context.target.hasFilegroups ? destinations.first ?? "PRIMARY" : "PRIMARY") + ")"
        } else {
            to = "TO (" + destinations.map(SQLServerScriptText.quote).joined(separator: ", ") + ")"
        }
        var create = "CREATE PARTITION SCHEME \(SQLServerScriptText.quote(name))\nAS PARTITION \(SQLServerScriptText.quote(row.text("function_name"))) \(to);"
        if context.options.checkExistence {
            create = Statements.guarded("NOT EXISTS (SELECT 1 FROM sys.partition_schemes WHERE name = \(literal))", create)
        }
        return SQLServerObjectScript(create: [SQLServerScriptBatch(create)])
    }

    static func dropPartition(_ keyword: String, name: String, catalogView: String, context: SQLServerScriptContext) -> String {
        let drop = "DROP PARTITION \(keyword) \(SQLServerScriptText.quote(name));"
        guard context.options.checkExistence else { return drop }
        return Statements.guarded("EXISTS (SELECT 1 FROM sys.\(catalogView) WHERE name = \(SQLServerScriptText.literal(name)))", drop)
    }

    // MARK: Assemblies

    static func assembly(_ name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws -> SQLServerObjectScript {
        if context.target.isAzureSQLDatabase {
            throw SQLServerScriptingError(.unavailable, "Azure SQL Database doesn’t run CLR assemblies, so “\(name)” can’t be scripted for it.")
        }
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("assembly", "SELECT a.assembly_id, a.is_user_defined, a.permission_set_desc, USER_NAME(a.principal_id) AS owner FROM sys.assemblies AS a WHERE a.name = \(literal);"),
            ("files", """
                SELECT af.file_id, af.name, CONVERT(varchar(max), af.content, 1) AS content
                FROM sys.assembly_files AS af JOIN sys.assemblies AS a ON a.assembly_id = af.assembly_id
                WHERE a.name = \(literal)
                ORDER BY af.file_id;
                """),
            ("permissions", permissionsSQL(classCode: 5, idExpression: "(SELECT a.assembly_id FROM sys.assemblies AS a WHERE a.name = \(literal))")),
        ], prologue: "", in: database, session: session)
        guard let row = sets["assembly"]?.first else { throw SQLServerScriptingError.notFound("The assembly “\(name)”", database: database) }
        guard row.bool("is_user_defined") else {
            throw SQLServerScriptingError(.notScriptable, "The assembly “\(name)” is built into SQL Server, so it isn’t scripted.")
        }
        let files = sets["files"] ?? []
        guard let main = files.first, let content = main.optional("content") else {
            throw SQLServerScriptingError(.notScriptable, "The assembly “\(name)” has no file this login may read, so it can’t be scripted.")
        }
        var create = "CREATE ASSEMBLY \(SQLServerScriptText.quote(name))"
        if let owner = row.optional("owner") { create += "\nAUTHORIZATION " + SQLServerScriptText.quote(owner) }
        create += "\nFROM \(content)\nWITH PERMISSION_SET = \(permissionSet(row.text("permission_set_desc")));"
        if context.options.checkExistence {
            create = Statements.guarded("NOT EXISTS (SELECT 1 FROM sys.assemblies WHERE name = \(literal))", create)
        }
        var batches = [SQLServerScriptBatch(create)]
        for file in files.dropFirst() {
            guard let bytes = file.optional("content") else { continue }
            let fileName = file.text("name")
            if let problem = SQLServerScriptText.quotedOnlyProblem(fileName, "The name of the assembly “\(name)”’s file “\(fileName)”", takes: "an assembly file’s name") {
                throw SQLServerScriptingError(.notScriptable, problem)
            }
            batches.append(SQLServerScriptBatch("ALTER ASSEMBLY \(SQLServerScriptText.quote(name)) ADD FILE FROM \(bytes) AS \(SQLServerScriptText.literal(fileName));"))
        }
        var script = SQLServerObjectScript(create: batches)
        if context.options.includePermissions {
            script.permissions = Statements.permissions(sets["permissions"] ?? [], on: "ASSEMBLY::" + SQLServerScriptText.quote(name))
        }
        return script
    }

    /// SAFE, EXTERNAL_ACCESS or UNSAFE, from `permission_set_desc` ("SAFE_ACCESS", "UNSAFE_ACCESS"…).
    private static func permissionSet(_ description: String) -> String {
        switch description.uppercased() {
        case "EXTERNAL_ACCESS": "EXTERNAL_ACCESS"
        case "UNSAFE_ACCESS": "UNSAFE"
        default: "SAFE"
        }
    }

    // MARK: Shared queries

    /// Extended properties of one class and major ID.
    static func propertiesSQL(classCode: Int, idExpression: String) -> String {
        """
        SELECT ep.minor_id, ep.name,
            CASE WHEN CAST(SQL_VARIANT_PROPERTY(ep.value, 'BaseType') AS sysname) IN (N'varchar', N'char')
                THEN CONVERT(nvarchar(max), CONVERT(varchar(8000), ep.value)) ELSE CONVERT(nvarchar(4000), ep.value) END AS value
        FROM sys.extended_properties AS ep
        WHERE ep.class = \(classCode) AND ep.major_id = \(idExpression) AND ep.minor_id = 0
        ORDER BY ep.name;
        """
    }

    /// Permissions on a securable of one class and major ID.
    static func permissionsSQL(classCode: Int, idExpression: String) -> String {
        """
        SELECT perm.state, perm.permission_name, CAST(NULL AS sysname) AS column_name, USER_NAME(perm.grantee_principal_id) AS grantee
        FROM sys.database_permissions AS perm
        WHERE perm.class = \(classCode) AND perm.major_id = \(idExpression) AND perm.state IN ('G', 'W', 'D')
        ORDER BY grantee, perm.permission_name;
        """
    }

    /// Extended properties on an object in a schema (level 1 of `type`).
    static func objectProperties(_ rows: [SQLServerScriptRow], schema: String, type: String, name: String, context: SQLServerScriptContext) -> [String] {
        guard context.options.includeExtendedProperties else { return [] }
        return rows.map {
            Statements.addProperty($0.text("name"), value: $0.optional("value"), levels: .object(schema: schema, type: type, name: name),
                                   checkExistence: context.options.checkExistence)
        }
    }
}
