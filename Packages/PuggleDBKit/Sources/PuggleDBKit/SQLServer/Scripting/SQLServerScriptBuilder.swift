import Foundation

/// What a definition target is, once the catalog has said where needed: the thing scripting writes.
enum SQLServerScriptSubject: Sendable {
    case table(SQLServerQualifiedName)
    case view(SQLServerQualifiedName)
    /// A procedure, function, aggregate, DML trigger, rule or default object, in a schema.
    case module(SQLServerQualifiedName)
    case sequence(SQLServerQualifiedName)
    case synonym(SQLServerQualifiedName)
    case type(SQLServerQualifiedName)
    case xmlSchemaCollection(SQLServerQualifiedName)
    case schema(String)
    /// A user, database role or application role.
    case databasePrincipal(String)
    /// A login or server role.
    case serverPrincipal(String, isRole: Bool)
    case database(String)
    case partitionFunction(String)
    case partitionScheme(String)
    case assembly(String)
    case databaseTrigger(String)
    case serverTrigger(String)
    case index(SQLServerQualifiedName, String)
    case statistics(SQLServerQualifiedName, String)
    case constraint(SQLServerQualifiedName, String)
    case column(SQLServerQualifiedName, String)

    /// How progress and notes name it.
    var displayName: String {
        switch self {
        case .table(let name), .view(let name), .module(let name), .sequence(let name), .synonym(let name), .type(let name), .xmlSchemaCollection(let name):
            name.display
        case .schema(let name), .databasePrincipal(let name), .serverPrincipal(let name, _), .database(let name), .partitionFunction(let name),
             .partitionScheme(let name), .assembly(let name), .databaseTrigger(let name), .serverTrigger(let name):
            name
        case .index(let table, let name), .statistics(let table, let name), .constraint(let table, let name), .column(let table, let name):
            table.display + "." + name
        }
    }

    /// Whether it lives on the server rather than in a database.
    var isServerLevel: Bool {
        switch self {
        case .serverPrincipal, .serverTrigger, .database: true
        default: false
        }
    }
}

/// Turns definition targets into scripts: Script As for every kind of object, and each object’s parts for Generate
/// Scripts.
enum SQLServerScriptBuilder {
    // MARK: Kinds

    /// The kinds of script a target offers, in menu order. CREATE OR ALTER is offered where the server has it.
    static func scriptKinds(for target: RelationalDefinitionTarget, server: SQLServerServerInfo?) -> [RelationalScriptKind] {
        let createOrAlter = server?.supportsCreateOrAlter ?? true
        let module: [RelationalScriptKind] = [.create, .alter] + (createOrAlter ? [.createOrAlter] : []) + [.drop, .dropAndCreate]
        let basic: [RelationalScriptKind] = [.create, .drop, .dropAndCreate]
        switch target {
        case .object(_, let kind):
            switch kind {
            case .table, .partitionedTable, .foreignTable: return basic + [.select, .insert, .update, .delete]
            case .externalTable: return basic + [.select]
            case .view, .materializedView: return module + [.select, .insert, .update, .delete]
            case .sequence: return [.create, .alter, .drop, .dropAndCreate]
            case .synonym: return basic
            }
        case .routine(let routine):
            switch routine.kind {
            case .procedure: return module + [.execute]
            case .function, .tableFunction, .window: return module + [.select]
            case .aggregate: return basic
            }
        case .trigger:
            return module
        case .index, .schema:
            return basic
        case .other(let word, _, _, _, let parent):
            guard let kind = SQLServerScriptTargetKind(word: word, hasParent: parent != nil) else { return [] }
            switch kind {
            case .databaseTrigger, .serverTrigger: return module
            case .column: return [.create, .drop]
            case .object: return parent != nil ? module : basic
            default: return basic
            }
        }
    }

    // MARK: Subjects

    /// What a target is. Objects named only by name are looked up.
    static func subject(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> SQLServerScriptSubject {
        switch target {
        case .object(let ref, let kind):
            let name = SQLServerQualifiedName(schema: ref.schema, name: ref.name)
            switch kind {
            case .table, .partitionedTable, .foreignTable, .externalTable: return .table(name)
            case .view, .materializedView: return .view(name)
            case .sequence: return .sequence(name)
            case .synonym: return .synonym(name)
            }
        case .routine(let routine):
            return .module(SQLServerQualifiedName(schema: routine.schema, name: routine.name))
        case .trigger(let ref, let name):
            return .module(SQLServerQualifiedName(schema: ref.schema, name: name))
        case .schema(_, let name):
            return .schema(name)
        case .index(let ref, let name):
            return .index(SQLServerQualifiedName(schema: ref.schema, name: ref.name), name)
        case .other(let word, let database, let schema, let name, let parent):
            guard let kind = SQLServerScriptTargetKind(word: word, hasParent: parent != nil) else {
                throw SQLServerScriptingError(.notScriptable, "PuggleDB can’t script this kind of object (“\(word)”) yet.")
            }
            let qualified = SQLServerQualifiedName(schema: schema ?? parent?.schema ?? "dbo", name: name)
            let parentName = parent.map { SQLServerQualifiedName(schema: $0.schema, name: $0.name) }
            switch kind {
            case .database: return .database(name)
            case .login: return .serverPrincipal(name, isRole: false)
            case .serverRole: return .serverPrincipal(name, isRole: true)
            case .serverTrigger: return .serverTrigger(name)
            case .user, .role, .applicationRole: return .databasePrincipal(name)
            case .type: return .type(qualified)
            case .xmlSchemaCollection: return .xmlSchemaCollection(qualified)
            case .partitionFunction: return .partitionFunction(name)
            case .partitionScheme: return .partitionScheme(name)
            case .assembly: return .assembly(name)
            case .rule, .default: return .module(qualified)
            case .databaseTrigger: return .databaseTrigger(name)
            case .schema: return .schema(name)
            case .statistics, .constraint, .column, .index:
                guard let parentName else {
                    throw SQLServerScriptingError(.notScriptable, "“\(name)” needs the table it belongs to, so it can’t be scripted alone.")
                }
                switch kind {
                case .statistics: return .statistics(parentName, name)
                case .constraint: return .constraint(parentName, name)
                case .index: return .index(parentName, name)
                default: return .column(parentName, name)
                }
            case .object:
                if let parentName { return .module(SQLServerQualifiedName(schema: parentName.schema, name: name)) }
                return try await lookUp(qualified, database: database ?? session.defaultDatabase, session: session)
            }
        }
    }

    /// An object in a schema named only by name: a table, view, module, sequence or synonym, as `sys.objects` says.
    static func lookUp(_ name: SQLServerQualifiedName, database: String, session: any RelationalSession) async throws -> SQLServerScriptSubject {
        let sql = "SELECT o.type FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(name.schema))) "
            + "AND o.name = \(SQLServerScriptText.literal(name.name)) AND o.parent_object_id = 0;"
        guard let type = try await SQLServerScriptCatalog.rows(sql, in: database, session: session).first?.text("type").trimmingCharacters(in: .whitespaces) else {
            throw SQLServerScriptingError.notFound("“\(name.display)”", database: database)
        }
        switch type {
        case "U": return .table(name)
        case "V": return .view(name)
        case "SO": return .sequence(name)
        case "SN": return .synonym(name)
        default: return .module(name)
        }
    }

    // MARK: Script As

    /// One kind of script for one target.
    static func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions, server: SQLServerServerInfo?,
                       session: any RelationalSession) async throws -> String {
        let database = target.database ?? session.defaultDatabase
        let subject = try await subject(of: target, session: session)
        let probeDatabase = subject.isServerLevel ? SQLServerScriptCatalog.serverDatabase : database
        let context = try await SQLServerScriptContext.make(options: options, server: server, session: session, database: probeDatabase)
        var assembler = SQLServerScriptAssembler()
        if options.includeUse, context.allowsUse {
            assembler.add("USE \(SQLServerScriptText.quote(subject.isServerLevel ? SQLServerScriptCatalog.serverDatabase : database));")
        }
        switch kind {
        case .create:
            assembler.add(try await objectScript(for: subject, database: database, context: context, session: session).batches)
        case .alter, .createOrAlter:
            assembler.add(try await alterScript(for: subject, kind: kind, database: database, context: context, session: session))
        case .drop:
            assembler.add(try await dropStatements(for: subject, database: database, context: context, session: session).joined(separator: "\n"))
        case .dropAndCreate:
            assembler.add(try await dropStatements(for: subject, database: database, context: context, session: session).joined(separator: "\n"))
            assembler.add(try await objectScript(for: subject, database: database, context: context, session: session).batches)
        case .select, .insert, .update, .delete, .execute:
            assembler.add(try await dmlScript(kind, for: subject, database: database, context: context, session: session))
        }
        return SQLServerScriptText.script(assembler.finish())
    }

    /// ALTER or CREATE OR ALTER: a module’s text rewritten, or a sequence’s ALTER SEQUENCE.
    private static func alterScript(for subject: SQLServerScriptSubject, kind: RelationalScriptKind, database: String, context: SQLServerScriptContext,
                                    session: any RelationalSession) async throws -> [SQLServerScriptBatch] {
        let mode: SQLServerModuleScript.Mode = kind == .alter ? .alter : .createOrAlter
        switch subject {
        case .module(let name), .view(let name):
            let module = try await SQLServerModuleDefinition.read(schema: name.schema, name: name.name, database: database, session: session)
            let script = try await SQLServerModuleScript.script(module, mode: mode, database: database, context: context, session: session)
            return script.create + script.indexes.map { SQLServerScriptBatch($0) }
        case .databaseTrigger(let name):
            let module = try await SQLServerModuleDefinition.readDatabaseTrigger(name, database: database, session: session)
            return try SQLServerModuleScript.batches(for: module, mode: mode, context: context)
        case .serverTrigger(let name):
            try requireServerObjects(context)
            let module = try await SQLServerModuleDefinition.readServerTrigger(name, session: session)
            return try SQLServerModuleScript.batches(for: module, mode: mode, context: context)
        case .sequence(let name) where kind == .alter:
            return [SQLServerScriptBatch(try await SQLServerObjectScripts.alterSequence(schema: name.schema, name: name.name, database: database, session: session))]
        case .table(let name):
            throw SQLServerScriptingError(.notScriptable, "SQL Server has no statement that rewrites a whole table, so “\(name.display)” can’t be scripted as "
                                                          + "\(kind.displayName). Change it in its structure tab, or script DROP and CREATE.")
        default:
            throw SQLServerScriptingError(.notScriptable, "“\(subject.displayName)” can’t be scripted as \(kind.displayName).")
        }
    }

    /// SELECT, INSERT, UPDATE and DELETE templates for tables and views, EXECUTE for procedures, SELECT for functions.
    private static func dmlScript(_ kind: RelationalScriptKind, for subject: SQLServerScriptSubject, database: String, context: SQLServerScriptContext,
                                  session: any RelationalSession) async throws -> String {
        switch subject {
        case .table(let name), .view(let name):
            let isView: Bool
            if case .view = subject { isView = true } else { isView = false }
            let parts: SQLServerTableDefinition.Parts = isView ? [] : [.header]
            let table = try await SQLServerTableDefinition.read(isView ? .view : .table, schema: name.schema, name: name.name, database: database, parts: parts,
                                                                 context: context, session: session)
            switch kind {
            case .select: return SQLServerDMLScripts.select(name, columns: table.columns, isEdge: table.isEdge)
            case .insert: return SQLServerDMLScripts.insert(name, columns: table.columns, isEdge: table.isEdge)
            case .update: return SQLServerDMLScripts.update(name, columns: table.columns)
            case .delete: return SQLServerDMLScripts.delete(name)
            default: break
            }
        case .module(let name):
            let module = try await SQLServerModuleDefinition.read(schema: name.schema, name: name.name, database: database, session: session)
            if kind == .execute, module.isProcedure { return SQLServerDMLScripts.execute(module) }
            if kind == .select, module.isFunction { return SQLServerDMLScripts.selectFunction(module) }
            if kind == .execute {
                throw SQLServerScriptingError(.notScriptable, "Only a procedure can be scripted as EXECUTE; “\(name.display)” isn’t one.")
            }
        default:
            break
        }
        throw SQLServerScriptingError(.notScriptable, "“\(subject.displayName)” can’t be scripted as \(kind.displayName).")
    }

    // MARK: CREATE

    /// The parts of a subject’s CREATE script.
    static func objectScript(for subject: SQLServerScriptSubject, database: String, context: SQLServerScriptContext,
                             session: any RelationalSession) async throws -> SQLServerObjectScript {
        switch subject {
        case .table(let name):
            let table = try await SQLServerTableDefinition.read(.table, schema: name.schema, name: name.name, database: database, parts: .all, context: context,
                                                                 session: session)
            return try SQLServerTableScript.script(table, context: context)
        case .view(let name), .module(let name):
            let module = try await SQLServerModuleDefinition.read(schema: name.schema, name: name.name, database: database, session: session)
            return try await SQLServerModuleScript.script(module, mode: .create, database: database, context: context, session: session)
        case .databaseTrigger(let name):
            let module = try await SQLServerModuleDefinition.readDatabaseTrigger(name, database: database, session: session)
            return try await SQLServerModuleScript.script(module, mode: .create, database: database, context: context, session: session)
        case .serverTrigger(let name):
            try requireServerObjects(context)
            let module = try await SQLServerModuleDefinition.readServerTrigger(name, session: session)
            return try await SQLServerModuleScript.script(module, mode: .create, database: SQLServerScriptCatalog.serverDatabase, context: context,
                                                          session: session)
        case .sequence(let name):
            return try await SQLServerObjectScripts.sequence(schema: name.schema, name: name.name, database: database, context: context, session: session)
        case .synonym(let name):
            return try await SQLServerObjectScripts.synonym(schema: name.schema, name: name.name, database: database, context: context, session: session)
        case .type(let name):
            return try await SQLServerObjectScripts.type(schema: name.schema, name: name.name, database: database, context: context, session: session)
        case .xmlSchemaCollection(let name):
            return try await SQLServerObjectScripts.xmlSchemaCollection(schema: name.schema, name: name.name, database: database, context: context,
                                                                        session: session)
        case .schema(let name):
            return try await SQLServerObjectScripts.schema(name, database: database, context: context, session: session)
        case .databasePrincipal(let name):
            return try await SQLServerPrincipalScripts.databasePrincipal(name, database: database, context: context, session: session)
        case .serverPrincipal(let name, _):
            return try await SQLServerPrincipalScripts.serverPrincipal(name, context: context, session: session)
        case .database(let name):
            return try await SQLServerPrincipalScripts.database(name, context: context, session: session)
        case .partitionFunction(let name):
            return try await SQLServerObjectScripts.partitionFunction(name, database: database, context: context, session: session)
        case .partitionScheme(let name):
            return try await SQLServerObjectScripts.partitionScheme(name, database: database, context: context, session: session)
        case .assembly(let name):
            return try await SQLServerObjectScripts.assembly(name, database: database, context: context, session: session)
        case .index(let table, let name):
            let definition = try await parent(table, database: database, parts: [.header, .indexes], context: context, session: session)
            return try indexScript(name, in: definition, context: context)
        case .statistics(let table, let name):
            let definition = try await parent(table, database: database, parts: [.header, .statistics], context: context, session: session)
            guard let statistic = definition.statistics.first(where: { $0.name == name }) else {
                throw SQLServerScriptingError.notFound("The statistics “\(name)” on “\(table.display)”", database: database)
            }
            return SQLServerObjectScript(create: [SQLServerScriptBatch(SQLServerTableScript.statistic(statistic, table: definition, context: context))])
        case .constraint(let table, let name):
            let definition = try await parent(table, database: database, parts: [.header, .indexes, .constraints, .properties], context: context, session: session)
            return try constraintScript(name, in: definition, context: context)
        case .column(let table, let name):
            let definition = try await parent(table, database: database, parts: [.header], context: context, session: session)
            guard let column = definition.columns.first(where: { $0.name == name }) else {
                throw SQLServerScriptingError.notFound("The column “\(name)” of “\(table.display)”", database: database)
            }
            let add = "ALTER TABLE \(table.sql) ADD " + SQLServerTableScript.columnDefinition(column, table: definition, context: context) + ";"
            return SQLServerObjectScript(create: [SQLServerScriptBatch(add)])
        }
    }

    private static func parent(_ table: SQLServerQualifiedName, database: String, parts: SQLServerTableDefinition.Parts, context: SQLServerScriptContext,
                               session: any RelationalSession) async throws -> SQLServerTableDefinition {
        try await SQLServerTableDefinition.read(.tableOrView, schema: table.schema, name: table.name, database: database, parts: parts, context: context,
                                                session: session)
    }

    private static func indexScript(_ name: String, in table: SQLServerTableDefinition, context: SQLServerScriptContext) throws -> SQLServerObjectScript {
        guard let index = table.indexes.first(where: { $0.name == name }) else {
            throw SQLServerScriptingError.notFound("The index “\(name)” on “\(table.qualifiedName.display)”", database: nil)
        }
        let statement: String
        if index.isConstraint {
            statement = "ALTER TABLE \(table.qualifiedName.sql) ADD " + SQLServerTableScript.keyConstraint(index, table: table, context: context) + ";"
        } else if table.isMemoryOptimized {
            statement = "ALTER TABLE \(table.qualifiedName.sql) ADD " + SQLServerTableScript.inlineIndex(index, table: table) + ";"
        } else {
            return SQLServerObjectScript(create: SQLServerTableScript.createIndex(index, table: table, context: context).map { SQLServerScriptBatch($0) })
        }
        return SQLServerObjectScript(create: [SQLServerScriptBatch(statement)])
    }

    private static func constraintScript(_ name: String, in table: SQLServerTableDefinition, context: SQLServerScriptContext) throws -> SQLServerObjectScript {
        let tableName = table.qualifiedName.sql
        var statements: [String]
        var objectID: Int?
        if let key = table.foreignKeys.first(where: { $0.name == name }) {
            statements = SQLServerTableScript.foreignKey(key, table: table, context: context)
            objectID = key.objectID
        } else if let check = table.checks.first(where: { $0.name == name }) {
            statements = SQLServerTableScript.check(check, table: table, context: context)
            objectID = check.objectID
        } else if let index = table.indexes.first(where: { $0.isConstraint && $0.name == name }) {
            statements = ["ALTER TABLE \(tableName) ADD " + SQLServerTableScript.keyConstraint(index, table: table, context: context) + ";"]
            objectID = index.constraintObjectID
        } else if let column = table.columns.first(where: { $0.defaultName == name }), let definition = column.defaultDefinition {
            statements = ["ALTER TABLE \(tableName) ADD CONSTRAINT \(SQLServerScriptText.quote(name)) DEFAULT \(SQLServerScriptText.parenthesized(definition)) "
                          + "FOR \(SQLServerScriptText.quote(column.name));"]
            objectID = column.defaultObjectID
        } else {
            throw SQLServerScriptingError.notFound("The constraint “\(name)” on “\(table.qualifiedName.display)”", database: nil)
        }
        var script = SQLServerObjectScript(create: statements.map { SQLServerScriptBatch($0) })
        if context.options.includeExtendedProperties, let objectID {
            var only = table
            only.properties = table.properties.filter { $0.classCode == 1 && $0.majorID == objectID }
            script.properties = SQLServerTableScript.properties(of: only, levelType: table.source == .view ? "VIEW" : "TABLE", context: context)
        }
        return script
    }

    // MARK: DROP

    /// The statements that drop a subject.
    static func dropStatements(for subject: SQLServerScriptSubject, database: String, context: SQLServerScriptContext,
                               session: any RelationalSession) async throws -> [String] {
        let options = context.options
        let target = context.target
        switch subject {
        case .table(let name):
            let table = try await SQLServerTableDefinition.read(.table, schema: name.schema, name: name.name, database: database, parts: [.header],
                                                                 context: context, session: session)
            return try SQLServerTableScript.drop(table, context: context)
        case .view(let name):
            return [SQLServerScriptStatements.drop("VIEW", name.sql, checkExistence: options.checkExistence, target: target,
                                                   exists: SQLServerScriptStatements.objectExists(name, type: "V"))]
        case .module(let name):
            let module = try await SQLServerModuleDefinition.read(schema: name.schema, name: name.name, database: database, session: session)
            return [SQLServerModuleScript.drop(module, context: context)]
        case .databaseTrigger(let name):
            let module = SQLServerModuleDefinition(scope: .database, objectID: 0, schema: "", name: name, typeCode: "TR")
            return [SQLServerModuleScript.drop(module, context: context)]
        case .serverTrigger(let name):
            try requireServerObjects(context)
            let module = SQLServerModuleDefinition(scope: .server, objectID: 0, schema: "", name: name, typeCode: "TR")
            return [SQLServerModuleScript.drop(module, context: context)]
        case .sequence(let name):
            return [SQLServerScriptStatements.drop("SEQUENCE", name.sql, checkExistence: options.checkExistence, target: target,
                                                   exists: SQLServerScriptStatements.objectExists(name, type: "SO"))]
        case .synonym(let name):
            return [SQLServerScriptStatements.drop("SYNONYM", name.sql, checkExistence: options.checkExistence, target: target,
                                                   exists: SQLServerScriptStatements.objectExists(name, type: "SN"))]
        case .type(let name):
            return [SQLServerObjectScripts.dropType(name, context: context)]
        case .xmlSchemaCollection(let name):
            return [SQLServerObjectScripts.dropXMLSchemaCollection(name, context: context)]
        case .schema(let name):
            return [SQLServerObjectScripts.dropSchema(name, context: context)]
        case .databasePrincipal(let name):
            let keyword = try await SQLServerPrincipalScripts.dropKeyword(name, database: database, session: session)
            return [SQLServerPrincipalScripts.dropDatabasePrincipal(name, keyword: keyword, context: context)]
        case .serverPrincipal(let name, let isRole):
            return [SQLServerPrincipalScripts.dropServerPrincipal(name, isRole: isRole, context: context)]
        case .database(let name):
            return [SQLServerPrincipalScripts.dropDatabase(name, context: context)]
        case .partitionFunction(let name):
            return [SQLServerObjectScripts.dropPartition("FUNCTION", name: name, catalogView: "partition_functions", context: context)]
        case .partitionScheme(let name):
            return [SQLServerObjectScripts.dropPartition("SCHEME", name: name, catalogView: "partition_schemes", context: context)]
        case .assembly(let name):
            return [SQLServerScriptStatements.drop("ASSEMBLY", SQLServerScriptText.quote(name), checkExistence: options.checkExistence, target: target,
                                                   exists: "EXISTS (SELECT 1 FROM sys.assemblies WHERE name = \(SQLServerScriptText.literal(name)))")]
        case .index(let table, let name):
            let definition = try await parent(table, database: database, parts: [.header, .indexes], context: context, session: session)
            guard let index = definition.indexes.first(where: { $0.name == name }) else {
                throw SQLServerScriptingError.notFound("The index “\(name)” on “\(table.display)”", database: database)
            }
            if index.isConstraint { return [dropConstraint(name, on: table, context: context)] }
            if definition.isMemoryOptimized { return ["ALTER TABLE \(table.sql) DROP INDEX \(SQLServerScriptText.quote(name));"] }
            return [dropIndex(name, on: table, context: context)]
        case .statistics(let table, let name):
            let drop = "DROP STATISTICS \(table.sql).\(SQLServerScriptText.quote(name));"
            guard options.checkExistence else { return [drop] }
            return [SQLServerScriptStatements.guarded("EXISTS (SELECT 1 FROM sys.stats WHERE object_id = OBJECT_ID(\(SQLServerScriptText.literal(table.sql))) "
                                                      + "AND name = \(SQLServerScriptText.literal(name)))", drop)]
        case .constraint(let table, let name):
            return [dropConstraint(name, on: table, context: context)]
        case .column(let table, let name):
            let drop = "ALTER TABLE \(table.sql) DROP COLUMN \(options.checkExistence && target.hasDropIfExists ? "IF EXISTS " : "")\(SQLServerScriptText.quote(name));"
            return [drop]
        }
    }

    static func dropIndex(_ name: String, on table: SQLServerQualifiedName, context: SQLServerScriptContext) -> String {
        let quoted = SQLServerScriptText.quote(name)
        guard context.options.checkExistence else { return "DROP INDEX \(quoted) ON \(table.sql);" }
        if context.target.hasDropIfExists { return "DROP INDEX IF EXISTS \(quoted) ON \(table.sql);" }
        return SQLServerScriptStatements.guarded("EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(\(SQLServerScriptText.literal(table.sql))) "
                                                 + "AND name = \(SQLServerScriptText.literal(name)))", "DROP INDEX \(quoted) ON \(table.sql);")
    }

    static func dropConstraint(_ name: String, on table: SQLServerQualifiedName, context: SQLServerScriptContext) -> String {
        let quoted = SQLServerScriptText.quote(name)
        guard context.options.checkExistence else { return "ALTER TABLE \(table.sql) DROP CONSTRAINT \(quoted);" }
        if context.target.hasDropIfExists { return "ALTER TABLE \(table.sql) DROP CONSTRAINT IF EXISTS \(quoted);" }
        let constraint = SQLServerQualifiedName(schema: table.schema, name: name)
        return SQLServerScriptStatements.guarded("OBJECT_ID(\(SQLServerScriptText.literal(constraint.sql))) IS NOT NULL",
                                                 "ALTER TABLE \(table.sql) DROP CONSTRAINT \(quoted);")
    }

    /// Server triggers don’t exist on Azure SQL Database.
    private static func requireServerObjects(_ context: SQLServerScriptContext) throws {
        if context.readsAzureSQLDatabase {
            throw SQLServerScriptingError(.unavailable, "Azure SQL Database has no server triggers.")
        }
    }
}
