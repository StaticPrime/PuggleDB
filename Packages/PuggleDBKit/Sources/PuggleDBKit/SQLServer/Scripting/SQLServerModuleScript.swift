import Foundation

/// A view, procedure, function, aggregate, trigger, rule or default object as the catalog describes it: its stored text
/// (or, for CLR modules, the method it runs), the settings it was created under, its parameters and what hangs on it.
struct SQLServerModuleDefinition: Sendable {
    /// Where the module lives: in a schema, on the database (DDL triggers) or on the server.
    enum Scope: Sendable {
        case schema, database, server
    }

    /// A parameter, or with ID 0 a function’s return type.
    struct Parameter: Hashable, Sendable {
        var id: Int
        var name: String
        var sqlType: String
        var isOutput: Bool
        var hasDefault: Bool
        var defaultValue: String?
        var isReadOnly: Bool
        /// The type’s name alone ("int", "nvarchar"): for literals.
        var baseType: String
    }

    var scope: Scope
    var objectID: Int
    var schema: String
    var name: String
    /// `sys.objects.type`: P, PC, FN, IF, TF, FS, FT, AF, V, TR, TA, R or D.
    var typeCode: String
    var definition: String?
    var usesAnsiNulls = true
    var usesQuotedIdentifier = true
    var isSchemaBound = false
    /// A DML trigger’s table or view.
    var parent: SQLServerQualifiedName?
    var parentIsView = false
    var isDisabled = false
    var isInsteadOf = false
    var assembly: String?
    var assemblyClass: String?
    var assemblyMethod: String?
    /// A CLR module’s EXECUTE AS: nil for CALLER, -2 for OWNER, else a user’s ID (`executeAs` names it).
    var executeAsPrincipalID: Int?
    var executeAs: String?
    var nullOnNullInput = false
    var owner: String?
    var parameters: [Parameter] = []
    /// A CLR table-valued function’s result columns, as `[name] type`.
    var resultColumns: [String] = []
    var events: [SQLServerTableDefinition.TriggerEvent] = []
    var properties: [SQLServerScriptRow] = []
    var permissions: [SQLServerScriptRow] = []

    var qualifiedName: SQLServerQualifiedName { SQLServerQualifiedName(schema: schema, name: name) }
    /// "dbo.usp_orders", or a trigger’s name alone outside a schema.
    var displayName: String { scope == .schema ? qualifiedName.display : name }
    var isCLR: Bool { ["PC", "FS", "FT", "AF", "TA"].contains(typeCode) }
    var isTrigger: Bool { typeCode == "TR" || typeCode == "TA" }
    var isProcedure: Bool { ["P", "PC", "RF", "X"].contains(typeCode) }
    var isFunction: Bool { ["FN", "IF", "TF", "FS", "FT"].contains(typeCode) }
    var isTableFunction: Bool { ["IF", "TF", "FT"].contains(typeCode) }
    var settings: SQLServerScriptSettings { SQLServerScriptSettings(ansiNulls: usesAnsiNulls, quotedIdentifier: usesQuotedIdentifier) }
    /// Neither text nor a CLR method: created WITH ENCRYPTION.
    var isEncrypted: Bool { definition == nil && assembly == nil }
    /// The parameters without the return value.
    var arguments: [Parameter] { parameters.filter { $0.id > 0 } }
}

// MARK: Reading

extension SQLServerModuleDefinition {
    static let schemaTypes = "'P', 'PC', 'RF', 'X', 'FN', 'IF', 'TF', 'FS', 'FT', 'AF', 'V', 'TR', 'TA', 'R', 'D'"

    /// Reads a module in a schema (a DML trigger’s schema is its table’s). Throws when it isn’t there.
    static func read(schema: String, name: String, database: String, session: any RelationalSession) async throws -> SQLServerModuleDefinition {
        let prologue = """
            DECLARE @id int = (SELECT o.object_id FROM sys.objects AS o WHERE o.schema_id = SCHEMA_ID(\(SQLServerScriptText.literal(schema)))
                AND o.name = \(SQLServerScriptText.literal(name)) AND o.type IN (\(schemaTypes)));
            """
        let main = """
            SELECT o.object_id, o.type, SCHEMA_NAME(o.schema_id) AS schema_name, o.name, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier,
                m.is_schema_bound, OBJECT_SCHEMA_NAME(NULLIF(o.parent_object_id, 0)) AS parent_schema, OBJECT_NAME(NULLIF(o.parent_object_id, 0)) AS parent_name,
                OBJECTPROPERTY(NULLIF(o.parent_object_id, 0), N'IsView') AS parent_is_view,
                tr.is_disabled, tr.is_instead_of_trigger, a.name AS assembly_name, am.assembly_class, am.assembly_method, am.execute_as_principal_id,
                USER_NAME(am.execute_as_principal_id) AS execute_as, am.null_on_null_input, USER_NAME(o.principal_id) AS owner
            FROM sys.objects AS o
            LEFT JOIN sys.sql_modules AS m ON m.object_id = o.object_id
            LEFT JOIN sys.triggers AS tr ON tr.object_id = o.object_id
            LEFT JOIN sys.assembly_modules AS am ON am.object_id = o.object_id
            LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
            WHERE o.object_id = @id;
            """
        let sets = try await SQLServerScriptCatalog.named([("module", main), ("parameters", parametersSQL), ("columns", resultColumnsSQL),
                                                           ("events", "SELECT te.type_desc, te.is_first, te.is_last FROM sys.trigger_events AS te WHERE te.object_id = @id ORDER BY te.type;"),
                                                           ("properties", propertiesSQL), ("permissions", permissionsSQL)],
                                                          prologue: prologue, in: database, session: session)
        guard let row = sets["module"]?.first else {
            throw SQLServerScriptingError.notFound("“\(SQLServerScriptText.display(schema, name))”", database: database)
        }
        var module = SQLServerModuleDefinition(scope: .schema, objectID: row.int("object_id") ?? 0, schema: row.text("schema_name"), name: row.text("name"),
                                               typeCode: row.text("type").trimmingCharacters(in: .whitespaces))
        module.fill(row: row, sets: sets)
        return module
    }

    /// Reads a trigger on the database (`ON DATABASE`).
    static func readDatabaseTrigger(_ name: String, database: String, session: any RelationalSession) async throws -> SQLServerModuleDefinition {
        let prologue = "DECLARE @id int = (SELECT tr.object_id FROM sys.triggers AS tr WHERE tr.parent_class = 0 AND tr.name = \(SQLServerScriptText.literal(name)));"
        let main = """
            SELECT tr.object_id, tr.type, tr.name, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier, tr.is_disabled,
                a.name AS assembly_name, am.assembly_class, am.assembly_method
            FROM sys.triggers AS tr
            LEFT JOIN sys.sql_modules AS m ON m.object_id = tr.object_id
            LEFT JOIN sys.assembly_modules AS am ON am.object_id = tr.object_id
            LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
            WHERE tr.object_id = @id;
            """
        let events = "SELECT COALESCE(te.event_group_type_desc, te.type_desc) AS type_desc, te.is_first, te.is_last FROM sys.trigger_events AS te WHERE te.object_id = @id;"
        let sets = try await SQLServerScriptCatalog.named([("module", main), ("events", events), ("properties", propertiesSQL)], prologue: prologue,
                                                          in: database, session: session)
        guard let row = sets["module"]?.first else { throw SQLServerScriptingError.notFound("The database trigger “\(name)”", database: database) }
        var module = SQLServerModuleDefinition(scope: .database, objectID: row.int("object_id") ?? 0, schema: "", name: row.text("name"),
                                               typeCode: row.text("type").trimmingCharacters(in: .whitespaces))
        module.fill(row: row, sets: sets)
        return module
    }

    /// Reads a trigger on the server (`ON ALL SERVER`), in master.
    static func readServerTrigger(_ name: String, session: any RelationalSession) async throws -> SQLServerModuleDefinition {
        let prologue = "DECLARE @id int = (SELECT tr.object_id FROM sys.server_triggers AS tr WHERE tr.name = \(SQLServerScriptText.literal(name)));"
        let main = """
            SELECT tr.object_id, tr.type, tr.name, m.definition, m.uses_ansi_nulls, m.uses_quoted_identifier, tr.is_disabled,
                a.name AS assembly_name, am.assembly_class, am.assembly_method
            FROM sys.server_triggers AS tr
            LEFT JOIN sys.server_sql_modules AS m ON m.object_id = tr.object_id
            LEFT JOIN sys.server_assembly_modules AS am ON am.object_id = tr.object_id
            LEFT JOIN sys.assemblies AS a ON a.assembly_id = am.assembly_id
            WHERE tr.object_id = @id;
            """
        let events = "SELECT COALESCE(te.event_group_type_desc, te.type_desc) AS type_desc, te.is_first, te.is_last FROM sys.server_trigger_events AS te WHERE te.object_id = @id;"
        let sets = try await SQLServerScriptCatalog.named([("module", main), ("events", events)], prologue: prologue,
                                                          in: SQLServerScriptCatalog.serverDatabase, session: session)
        guard let row = sets["module"]?.first else { throw SQLServerScriptingError.notFound("The server trigger “\(name)”", database: nil) }
        var module = SQLServerModuleDefinition(scope: .server, objectID: row.int("object_id") ?? 0, schema: "", name: row.text("name"),
                                               typeCode: row.text("type").trimmingCharacters(in: .whitespaces))
        module.fill(row: row, sets: sets)
        return module
    }

    private mutating func fill(row: SQLServerScriptRow, sets: [String: [SQLServerScriptRow]]) {
        definition = row.optional("definition")
        usesAnsiNulls = row.optional("uses_ansi_nulls") == nil || row.bool("uses_ansi_nulls")
        usesQuotedIdentifier = row.optional("uses_quoted_identifier") == nil || row.bool("uses_quoted_identifier")
        isSchemaBound = row.bool("is_schema_bound")
        if let parentName = row.optional("parent_name") {
            parent = SQLServerQualifiedName(schema: row.text("parent_schema"), name: parentName)
            parentIsView = row.bool("parent_is_view")
        }
        isDisabled = row.bool("is_disabled")
        isInsteadOf = row.bool("is_instead_of_trigger")
        assembly = row.optional("assembly_name")
        assemblyClass = row.optional("assembly_class")
        assemblyMethod = row.optional("assembly_method")
        executeAsPrincipalID = row.int("execute_as_principal_id")
        executeAs = row.optional("execute_as")
        nullOnNullInput = row.bool("null_on_null_input")
        owner = row.optional("owner")
        parameters = (sets["parameters"] ?? []).map(Self.parameter)
        resultColumns = (sets["columns"] ?? []).map { column in
            let type = SQLServerScriptText.typeName(column.text("type_name"), schema: column.optional("type_schema"), isUserDefined: column.bool("is_user_defined"),
                                                    maxLength: column.int("max_length") ?? 0, precision: column.int("precision") ?? 0,
                                                    scale: column.int("scale") ?? 0)
            return SQLServerScriptText.quote(column.text("name")) + " " + type
        }
        events = (sets["events"] ?? []).map {
            SQLServerTableDefinition.TriggerEvent(type: $0.text("type_desc"), isFirst: $0.bool("is_first"), isLast: $0.bool("is_last"))
        }
        properties = sets["properties"] ?? []
        permissions = sets["permissions"] ?? []
    }

    static func parameter(_ row: SQLServerScriptRow) -> Parameter {
        let xml = row.optional("xml_collection").map { (schema: row.text("xml_collection_schema"), name: $0, isDocument: row.bool("is_xml_document")) }
        let typeName = row.text("type_name")
        let sqlType = SQLServerScriptText.typeName(typeName, schema: row.optional("type_schema"), isUserDefined: row.bool("is_user_defined"),
                                                   maxLength: row.int("max_length") ?? 0, precision: row.int("precision") ?? 0, scale: row.int("scale") ?? 0,
                                                   xmlCollection: xml)
        return Parameter(id: row.int("parameter_id") ?? 0, name: row.text("name"), sqlType: sqlType, isOutput: row.bool("is_output"),
                         hasDefault: row.bool("has_default_value"), defaultValue: row.optional("default_value"), isReadOnly: row.bool("is_readonly"),
                         baseType: row.bool("is_user_defined") ? (row.optional("base_type") ?? typeName) : typeName)
    }

    static let parametersSQL = """
        SELECT p.parameter_id, p.name, tp.name AS type_name, SCHEMA_NAME(tp.schema_id) AS type_schema, tp.is_user_defined, bt.name AS base_type,
            p.max_length, p.precision, p.scale, p.is_output, p.has_default_value, CONVERT(nvarchar(4000), p.default_value) AS default_value, p.is_readonly,
            xsc.name AS xml_collection, SCHEMA_NAME(xsc.schema_id) AS xml_collection_schema, p.is_xml_document
        FROM sys.parameters AS p
        JOIN sys.types AS tp ON tp.user_type_id = p.user_type_id
        LEFT JOIN sys.types AS bt ON bt.user_type_id = tp.system_type_id
        LEFT JOIN sys.xml_schema_collections AS xsc ON xsc.xml_collection_id = p.xml_collection_id AND p.xml_collection_id <> 0
        WHERE p.object_id = @id
        ORDER BY p.parameter_id;
        """

    static let resultColumnsSQL = """
        SELECT c.name, tp.name AS type_name, SCHEMA_NAME(tp.schema_id) AS type_schema, tp.is_user_defined, c.max_length, c.precision, c.scale
        FROM sys.columns AS c
        JOIN sys.types AS tp ON tp.user_type_id = c.user_type_id
        WHERE c.object_id = @id AND OBJECTPROPERTY(@id, N'IsTableFunction') = 1 AND OBJECTPROPERTY(@id, N'IsInlineFunction') = 0
            AND NOT EXISTS (SELECT 1 FROM sys.sql_modules AS m WHERE m.object_id = @id)
        ORDER BY c.column_id;
        """

    /// Extended properties on the module, its columns (a view’s) and its parameters.
    static let propertiesSQL = """
        SELECT ep.class, ep.minor_id, ep.name,
            CASE WHEN CAST(SQL_VARIANT_PROPERTY(ep.value, 'BaseType') AS sysname) IN (N'varchar', N'char')
                THEN CONVERT(nvarchar(max), CONVERT(varchar(8000), ep.value)) ELSE CONVERT(nvarchar(4000), ep.value) END AS value,
            CASE WHEN ep.class = 1 AND ep.minor_id > 0 THEN COL_NAME(ep.major_id, ep.minor_id) END AS column_name,
            (SELECT p.name FROM sys.parameters AS p WHERE ep.class = 2 AND p.object_id = ep.major_id AND p.parameter_id = ep.minor_id) AS parameter_name
        FROM sys.extended_properties AS ep
        WHERE ep.major_id = @id AND ep.class IN (1, 2)
        ORDER BY ep.class, ep.minor_id, ep.name;
        """

    static let permissionsSQL = """
        SELECT perm.state, perm.permission_name, COL_NAME(perm.major_id, perm.minor_id) AS column_name, USER_NAME(perm.grantee_principal_id) AS grantee
        FROM sys.database_permissions AS perm
        WHERE perm.class = 1 AND perm.major_id = @id AND perm.state IN ('G', 'W', 'D')
        ORDER BY perm.minor_id, grantee, perm.permission_name;
        """
}

// MARK: Writing

/// Writes modules: their stored text with the header made CREATE, ALTER or CREATE OR ALTER and their name made right,
/// the SET lines they need, CLR modules from their methods, and what follows them (a trigger’s state and order, a view’s
/// indexes and triggers, extended properties, permissions).
enum SQLServerModuleScript {
    /// What a module script makes.
    enum Mode: Sendable {
        /// CREATE, or for a script that runs again CREATE OR ALTER (or a stub and ALTER).
        case create
        case alter
        case createOrAlter
    }

    /// A module’s whole script.
    static func script(_ module: SQLServerModuleDefinition, mode: Mode, database: String, context: SQLServerScriptContext,
                       session: any RelationalSession) async throws -> SQLServerObjectScript {
        var script = SQLServerObjectScript()
        script.create = try batches(for: module, mode: mode, context: context)
        if module.isTrigger || module.scope != .schema {
            script.create += stateBatches(for: module, context: context).map { SQLServerScriptBatch($0) }
        }
        if module.typeCode == "V" {
            let options = context.options
            let wantsIndexes = options.includeIndexes || mode == .alter
            if wantsIndexes || options.includeTriggers || options.includeStatistics {
                var parts: SQLServerTableDefinition.Parts = []
                if wantsIndexes { parts.insert(.indexes) }
                if options.includeTriggers, mode != .alter { parts.insert(.triggers) }
                if options.includeStatistics, mode != .alter { parts.insert(.statistics) }
                let view = try await SQLServerTableDefinition.read(.view, schema: module.schema, name: module.name, database: database, parts: parts,
                                                                    context: context, session: session)
                var viewContext = context
                viewContext.options.includeIndexes = wantsIndexes
                let viewParts = SQLServerTableScript.viewParts(of: view, context: viewContext)
                script.indexes = viewParts.indexes
                script.triggers = viewParts.triggers
            }
        }
        guard mode != .alter else { return script }
        if context.options.includeOwner, let owner = module.owner, module.scope == .schema {
            script.properties.append(SQLServerScriptStatements.owner("OBJECT::" + module.qualifiedName.sql, owner: owner))
        }
        if context.options.includeExtendedProperties {
            script.properties += properties(of: module, context: context)
        }
        if context.options.includePermissions, module.scope == .schema {
            script.permissions = SQLServerScriptStatements.permissions(module.permissions, on: module.qualifiedName.sql)
        }
        return script
    }

    /// The batches that make the module itself.
    static func batches(for module: SQLServerModuleDefinition, mode: Mode, context: SQLServerScriptContext) throws -> [SQLServerScriptBatch] {
        if module.isEncrypted {
            throw SQLServerScriptingError(.notScriptable, "“\(module.displayName)” is encrypted (WITH ENCRYPTION), so SQL Server doesn’t show its text "
                                                          + "and it can’t be scripted. Only DROP can be.")
        }
        let target = module.isTrigger && module.scope == .schema ? module.parent : nil
        let name = module.scope == .schema ? module.qualifiedName : nil
        let text = try module.definition ?? clrText(module)
        let stub = stub(for: module)
        return try batches(text: text, keyword: keyword(module), name: name, target: target, mode: mode, settings: module.settings,
                           existence: existenceCondition(module, exists: false), stub: stub, context: context, display: module.displayName)
    }

    /// The batches that make a module from its text, in the way the mode and the target ask.
    static func batches(text: String, keyword: String, name: SQLServerQualifiedName?, target: SQLServerQualifiedName?, mode: Mode,
                        settings: SQLServerScriptSettings, existence: String, stub: String?, context: SQLServerScriptContext,
                        display: String) throws -> [SQLServerScriptBatch] {
        func written(_ verb: SQLServerScriptModuleHeader.Verb) throws -> String {
            if let rewritten = SQLServerScriptModuleHeader.rewrite(text, verb: verb, name: name, target: target) {
                return trimmed(rewritten)
            }
            guard verb == .create else {
                throw SQLServerScriptingError(.notScriptable, "The text of “\(display)” doesn’t start with CREATE \(keyword), so it can’t be scripted as ALTER.")
            }
            return trimmed(text)
        }
        let canCreateOrAlter = keyword != "RULE" && keyword != "DEFAULT" && keyword != "AGGREGATE"
        switch mode {
        case .alter:
            return [SQLServerScriptBatch(try written(.alter), settings: settings)]
        case .createOrAlter:
            guard context.target.hasCreateOrAlter else {
                throw SQLServerScriptingError(.unavailable, "\(context.target.displayName) doesn’t have CREATE OR ALTER. Script CREATE or ALTER instead.")
            }
            guard canCreateOrAlter else {
                throw SQLServerScriptingError(.notScriptable, "SQL Server can’t CREATE OR ALTER a \(keyword.lowercased()).")
            }
            return [SQLServerScriptBatch(try written(.createOrAlter), settings: settings)]
        case .create:
            guard context.options.checkExistence else { return [SQLServerScriptBatch(try written(.create), settings: settings)] }
            if canCreateOrAlter, context.target.hasCreateOrAlter {
                return [SQLServerScriptBatch(try written(.createOrAlter), settings: settings)]
            }
            if canCreateOrAlter, let stub {
                return [SQLServerScriptBatch(executed(stub, unless: existence)), SQLServerScriptBatch(try written(.alter), settings: settings)]
            }
            return [SQLServerScriptBatch(executed(try written(.create), unless: existence), settings: settings)]
        }
    }

    /// `EXEC sys.sp_executesql` of `statement` under `IF <existence>`. sp_executesql takes its statement as a constant
    /// or a variable, never as text joined on, so a statement with a backslash right before a line break (a comment
    /// that ends with a folder’s path) goes in a variable declared before the IF.
    static func executed(_ statement: String, unless existence: String) -> String {
        var variables = SQLServerScriptText.variables()
        let text = variables.text(statement)
        return variables.statement(SQLServerScriptStatements.guarded(existence, "EXEC sys.sp_executesql \(text);"))
    }

    /// A trigger’s state after CREATE: DISABLE when it’s disabled, and its firing order.
    static func stateBatches(for module: SQLServerModuleDefinition, context: SQLServerScriptContext) -> [String] {
        var statements: [String] = []
        let on: String
        let triggerName: String
        let namespace: String?
        switch module.scope {
        case .schema:
            guard module.isTrigger, let parent = module.parent else { return [] }
            on = parent.sql
            triggerName = module.qualifiedName.sql
            namespace = nil
        case .database:
            on = "DATABASE"
            triggerName = SQLServerScriptText.quote(module.name)
            namespace = "DATABASE"
        case .server:
            on = "ALL SERVER"
            triggerName = SQLServerScriptText.quote(module.name)
            namespace = "SERVER"
        }
        if module.isDisabled { statements.append("DISABLE TRIGGER \(triggerName) ON \(on);") }
        var variables = SQLServerScriptText.variables()
        statements += triggerOrder(trigger: triggerName, events: module.events, namespace: namespace, variables: &variables)
        return statements.isEmpty ? [] : [variables.statement(statements.joined(separator: "\n"))]
    }

    /// `EXEC sys.sp_settriggerorder …` for each event the trigger fires first or last on. A procedure’s argument takes
    /// no expression, so a trigger name a literal can’t hold in one piece goes in one of `variables`, which the batch
    /// declares first.
    static func triggerOrder(trigger: String, events: [SQLServerTableDefinition.TriggerEvent], namespace: String?, variables: inout TSQLVariables) -> [String] {
        guard events.contains(where: { $0.isFirst || $0.isLast }) else { return [] }
        let name = variables.text(trigger)
        return events.flatMap { event -> [String] in
            var orders: [String] = []
            if event.isFirst { orders.append("First") }
            if event.isLast { orders.append("Last") }
            return orders.map { order in
                "EXEC sys.sp_settriggerorder @triggername = \(name), @order = \(SQLServerScriptText.literal(order)), "
                    + "@stmttype = \(SQLServerScriptText.literal(event.type))" + (namespace.map { ", @namespace = \(SQLServerScriptText.literal($0))" } ?? "") + ";"
            }
        }
    }

    /// The module’s extended properties: on the module, a view’s columns, and parameters.
    static func properties(of module: SQLServerModuleDefinition, context: SQLServerScriptContext) -> [String] {
        let type = propertyType(module)
        return module.properties.compactMap { row in
            let levels: SQLServerScriptStatements.PropertyLevels
            switch module.scope {
            case .schema:
                var part: (type: String, name: String)?
                if row.int("class") == 2, let parameter = row.optional("parameter_name") {
                    part = ("PARAMETER", parameter)
                } else if let column = row.optional("column_name") {
                    part = ("COLUMN", column)
                } else if (row.int("minor_id") ?? 0) != 0 {
                    return nil
                }
                if module.isTrigger, let parent = module.parent {
                    levels = .object(schema: parent.schema, type: module.parentIsView ? "VIEW" : "TABLE", name: parent.name, part: ("TRIGGER", module.name))
                } else {
                    levels = .object(schema: module.schema, type: type, name: module.name, part: part)
                }
            case .database:
                levels = SQLServerScriptStatements.PropertyLevels([("TRIGGER", module.name)])
            case .server:
                return nil
            }
            return SQLServerScriptStatements.addProperty(row.text("name"), value: row.optional("value"), levels: levels,
                                                         checkExistence: context.options.checkExistence)
        }
    }

    // MARK: Pieces

    /// The keyword CREATE and DROP use for the module.
    static func keyword(_ module: SQLServerModuleDefinition) -> String {
        switch module.typeCode {
        case "P", "PC", "RF", "X": "PROCEDURE"
        case "FN", "IF", "TF", "FS", "FT": "FUNCTION"
        case "AF": "AGGREGATE"
        case "V": "VIEW"
        case "TR", "TA": "TRIGGER"
        case "R": "RULE"
        case "D": "DEFAULT"
        default: "PROCEDURE"
        }
    }

    /// The level-1 type extended properties use for the module.
    static func propertyType(_ module: SQLServerModuleDefinition) -> String {
        switch module.typeCode {
        case "V": "VIEW"
        case "FN", "IF", "TF", "FS", "FT": "FUNCTION"
        case "AF": "AGGREGATE"
        case "R": "RULE"
        case "D": "DEFAULT"
        default: "PROCEDURE"
        }
    }

    /// The `OBJECT_ID` type codes that find the module.
    static func objectTypes(_ module: SQLServerModuleDefinition) -> [String] {
        switch module.typeCode {
        case "P", "PC", "RF", "X": ["P", "PC"]
        case "FN", "IF", "TF", "FS", "FT": ["FN", "IF", "TF", "FS", "FT"]
        default: [module.typeCode]
        }
    }

    /// The condition that the module is (or, `exists` false, isn’t) there.
    static func existenceCondition(_ module: SQLServerModuleDefinition, exists: Bool) -> String {
        let quotedName = SQLServerScriptText.literal(module.name)
        switch module.scope {
        case .database:
            return (exists ? "" : "NOT ") + "EXISTS (SELECT 1 FROM sys.triggers WHERE parent_class = 0 AND name = \(quotedName))"
        case .server:
            return (exists ? "" : "NOT ") + "EXISTS (SELECT 1 FROM sys.server_triggers WHERE name = \(quotedName))"
        case .schema:
            let types = objectTypes(module).map { "N'\($0)'" }.joined(separator: ", ")
            return (exists ? "" : "NOT ") + "EXISTS (SELECT 1 FROM sys.objects WHERE object_id = OBJECT_ID(\(SQLServerScriptText.literal(module.qualifiedName.sql))) AND type IN (\(types)))"
        }
    }

    /// The smallest module of the same kind, made when one is missing so ALTER can follow (keeping permissions when the
    /// script runs again); nil for kinds ALTER can’t change.
    static func stub(for module: SQLServerModuleDefinition) -> String? {
        let name = module.scope == .schema ? module.qualifiedName.sql : SQLServerScriptText.quote(module.name)
        switch module.typeCode {
        case "P": return "CREATE PROCEDURE \(name) AS RETURN;"
        case "V": return "CREATE VIEW \(name) AS SELECT 1 AS [stub];"
        case "FN": return "CREATE FUNCTION \(name)() RETURNS int AS BEGIN RETURN 0; END;"
        case "IF": return "CREATE FUNCTION \(name)() RETURNS TABLE AS RETURN (SELECT 1 AS [stub]);"
        case "TF": return "CREATE FUNCTION \(name)() RETURNS @stub TABLE ([stub] int) AS BEGIN RETURN; END;"
        case "TR":
            let event = module.events.first?.type ?? (module.scope == .schema ? "INSERT" : "CREATE_TABLE")
            switch module.scope {
            case .schema:
                guard let parent = module.parent else { return nil }
                return "CREATE TRIGGER \(name) ON \(parent.sql) \(module.isInsteadOf ? "INSTEAD OF" : "AFTER") \(event) AS BEGIN RETURN; END;"
            case .database:
                return "CREATE TRIGGER \(name) ON DATABASE FOR \(event) AS BEGIN RETURN; END;"
            case .server:
                return "CREATE TRIGGER \(name) ON ALL SERVER FOR \(event) AS BEGIN RETURN; END;"
            }
        default:
            return nil
        }
    }

    /// The CREATE statement of a CLR module, built from the method it runs and its parameters.
    static func clrText(_ module: SQLServerModuleDefinition) throws -> String {
        guard let assembly = module.assembly, let assemblyClass = module.assemblyClass else {
            throw SQLServerScriptingError(.notScriptable, "“\(module.displayName)” has no text and no CLR method, so it can’t be scripted.")
        }
        let classPath = SQLServerScriptText.quote(assembly) + "." + SQLServerScriptText.quote(assemblyClass)
        let external = "EXTERNAL NAME " + classPath + (module.assemblyMethod.map { "." + SQLServerScriptText.quote($0) } ?? "")
        let name = module.scope == .schema ? module.qualifiedName.sql : SQLServerScriptText.quote(module.name)
        var options: [String] = []
        if module.nullOnNullInput, module.isFunction { options.append("RETURNS NULL ON NULL INPUT") }
        switch module.executeAsPrincipalID {
        case nil: break
        case -2: options.append("EXECUTE AS OWNER")
        default:
            if let user = module.executeAs {
                if let problem = SQLServerScriptText.quotedOnlyProblem(user, "The user “\(user)” that “\(module.displayName)” runs as", takes: "the user a module runs as") {
                    throw SQLServerScriptingError(.notScriptable, problem)
                }
                options.append("EXECUTE AS " + SQLServerScriptText.literal(user))
            }
        }
        let with = options.isEmpty ? "" : "\nWITH " + options.joined(separator: ", ")
        let arguments = module.arguments.map(parameterDeclaration)
        switch module.typeCode {
        case "PC":
            let list = arguments.isEmpty ? "" : "\n    " + arguments.joined(separator: ",\n    ")
            return "CREATE PROCEDURE \(name)\(list)\(with)\nAS \(external)"
        case "FS", "FT":
            let returns: String
            if module.typeCode == "FT" {
                returns = "TABLE (" + module.resultColumns.joined(separator: ", ") + ")"
            } else {
                returns = module.parameters.first { $0.id == 0 }?.sqlType ?? "sql_variant"
            }
            return "CREATE FUNCTION \(name) (\(arguments.joined(separator: ", ")))\nRETURNS \(returns)\(with)\nAS \(external)"
        case "AF":
            let returns = module.parameters.first { $0.id == 0 }?.sqlType ?? "sql_variant"
            return "CREATE AGGREGATE \(name) (\(arguments.joined(separator: ", ")))\nRETURNS \(returns)\nEXTERNAL NAME \(classPath)"
        case "TA":
            let events = module.events.map(\.type).joined(separator: ", ")
            switch module.scope {
            case .schema:
                guard let parent = module.parent else { break }
                return "CREATE TRIGGER \(name) ON \(parent.sql) \(module.isInsteadOf ? "INSTEAD OF" : "AFTER") \(events)\nAS \(external)"
            case .database:
                return "CREATE TRIGGER \(name) ON DATABASE FOR \(events)\nAS \(external)"
            case .server:
                return "CREATE TRIGGER \(name) ON ALL SERVER FOR \(events)\nAS \(external)"
            }
        default:
            break
        }
        throw SQLServerScriptingError(.notScriptable, "“\(module.displayName)” is a CLR module PuggleDB can’t script yet.")
    }

    /// `@name type [= default] [OUTPUT] [READONLY]`.
    static func parameterDeclaration(_ parameter: SQLServerModuleDefinition.Parameter) -> String {
        var text = parameter.name + " " + parameter.sqlType
        if parameter.hasDefault {
            text += " = " + SQLServerScriptLiterals.parameterDefault(parameter.defaultValue, baseType: parameter.baseType)
        }
        if parameter.isOutput { text += " OUTPUT" }
        if parameter.isReadOnly { text += " READONLY" }
        return text
    }

    /// The DROP statement for a module.
    static func drop(_ module: SQLServerModuleDefinition, context: SQLServerScriptContext) -> String {
        let keyword = keyword(module)
        switch module.scope {
        case .schema:
            return SQLServerScriptStatements.drop(keyword, module.qualifiedName.sql, checkExistence: context.options.checkExistence, target: context.target,
                                                  exists: existenceCondition(module, exists: true))
        case .database, .server:
            let on = module.scope == .database ? " ON DATABASE" : " ON ALL SERVER"
            let name = SQLServerScriptText.quote(module.name)
            guard context.options.checkExistence else { return "DROP TRIGGER \(name)\(on);" }
            if context.target.hasDropIfExists { return "DROP TRIGGER IF EXISTS \(name)\(on);" }
            return SQLServerScriptStatements.guarded(existenceCondition(module, exists: true), "DROP TRIGGER \(name)\(on);")
        }
    }

    /// The text without white space at its end.
    static func trimmed(_ text: String) -> String {
        var result = Substring(text)
        while let last = result.last, last.isWhitespace { result = result.dropLast() }
        return String(result)
    }
}
