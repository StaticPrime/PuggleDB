import Foundation

// MARK: Objects to choose from

/// An object Generate Scripts can include, as its chooser lists them by group.
public struct SQLServerScriptableObject: Hashable, Sendable, Identifiable {
    /// The groups of the chooser, in the order a script makes them.
    public enum Group: String, Hashable, Sendable, CaseIterable {
        case users, roles, applicationRoles, schemas, assemblies, xmlSchemaCollections, types, tableTypes, partitionFunctions, partitionSchemes
        case rules, defaults, sequences, synonyms, tables, views, functions, procedures, aggregates, databaseTriggers

        /// The group’s title: "Tables", "XML Schema Collections".
        public var title: String {
            switch self {
            case .users: "Users"
            case .roles: "Database Roles"
            case .applicationRoles: "Application Roles"
            case .schemas: "Schemas"
            case .assemblies: "Assemblies"
            case .xmlSchemaCollections: "XML Schema Collections"
            case .types: "User-Defined Types"
            case .tableTypes: "Table Types"
            case .partitionFunctions: "Partition Functions"
            case .partitionSchemes: "Partition Schemes"
            case .rules: "Rules"
            case .defaults: "Defaults"
            case .sequences: "Sequences"
            case .synonyms: "Synonyms"
            case .tables: "Tables"
            case .views: "Views"
            case .functions: "Functions"
            case .procedures: "Stored Procedures"
            case .aggregates: "Aggregates"
            case .databaseTriggers: "Database Triggers"
            }
        }
    }

    /// What a script takes for it.
    public var target: RelationalDefinitionTarget
    /// The group it’s listed under.
    public var group: Group
    /// "dbo.Orders", or a name alone for objects outside schemas.
    public var displayName: String

    /// Its group and name, unique in a database.
    public var id: String { group.rawValue + "\u{0}" + displayName }

    /// An object for the chooser.
    public init(target: RelationalDefinitionTarget, group: Group, displayName: String) {
        self.target = target
        self.group = group
        self.displayName = displayName
    }
}

// MARK: The public API

/// SQL Server’s scripting: Script As for every kind of object, Generate Scripts in dependency order with rows, View
/// Dependencies, the structure tab’s change plans, renames and deletes with what depends on them, Select Top, and
/// Execute Procedure. Every call reads the server as it is now through the session’s pooled connections, in the
/// object’s own database (never `USE`, so Azure SQL Database’s one-database connections work), and works on SQL Server
/// 2017 to 2025, Azure SQL Database and Azure SQL Managed Instance.
///
/// Scripts are clean and deterministic: no dates or banners, options written only when they differ from SQL Server’s
/// defaults, batches ending in `GO` lines. Errors are `SQLServerScriptingError` sentences, or the server’s own error.
public enum SQLServerScripting {
    // MARK: Script As

    /// The kinds of script a target offers, in menu order (CREATE OR ALTER where `server` has it).
    public static func scriptKinds(for target: RelationalDefinitionTarget, server: SQLServerServerInfo?) -> [RelationalScriptKind] {
        SQLServerScriptBuilder.scriptKinds(for: target, server: server)
    }

    /// One kind of script for one target. Kinds that don’t apply (ALTER for a table) throw a sentence; an encrypted
    /// module scripts only as DROP.
    public static func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                              server: SQLServerServerInfo?, session: any RelationalSession) async throws -> String {
        try await SQLServerScriptBuilder.script(kind, for: target, options: options, server: server, session: session)
    }

    // MARK: Generate Scripts

    /// Every object Generate Scripts can include from a database, by group (the system’s own left out).
    public static func scriptableObjects(in database: String, session: any RelationalSession) async throws -> [SQLServerScriptableObject] {
        try await SQLServerScriptableObjects.list(in: database, session: session)
    }

    /// The order the targets would be scripted in, with notes on references to other databases and to objects that
    /// aren’t there, for the sheet to show before it runs.
    public static func order(_ targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> SQLServerScriptOrder {
        try await SQLServerScriptGenerator.order(targets, session: session)
    }

    /// One script for many objects, in dependency order, with their rows when the options say so (multi-row INSERTs in
    /// clustered-key order, `IDENTITY_INSERT` around them). Progress counts objects (and tables again for their rows)
    /// and names the current one; cancelling the task stops it with `CancellationError`.
    public static func generateScript(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: SQLServerServerInfo?,
                                      session: any RelationalSession, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> String {
        try await SQLServerScriptGenerator.generate(targets, options: options, server: server, session: session, progress: progress)
    }

    /// The same script handed to `write` a piece at a time as it’s written: rows go out as they’re read, so a dump of a
    /// big database never sits in memory whole (only one database’s definitions are held at once). The pieces, joined
    /// in order, are what `generateScript` returns.
    public static func generateScript(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, server: SQLServerServerInfo?,
                                      session: any RelationalSession, progress: @escaping @Sendable (TransferProgress) -> Void = { _ in },
                                      write: @escaping @Sendable (String) async throws -> Void) async throws {
        try await SQLServerScriptGenerator.generate(targets, options: options, server: server, session: session, progress: progress, write: write)
    }

    // MARK: Dependencies

    /// What a target uses and what uses it, with a note on what can’t be found (dynamic SQL).
    public static func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies {
        try await SQLServerDependencyReader.dependencies(of: target, session: session)
    }

    // MARK: Structure changes

    /// The statements that make a table’s edits, from its details alone: in place where SQL Server can, else a rebuild
    /// that keeps the rows. What the details don’t include (permissions, the actions of other tables’ foreign keys) a
    /// rebuild can’t carry over exactly, and its notes say so; `changePlan(_:for:server:session:)` reads them.
    public static func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan {
        SQLServerTableChangePlanner.plan(edits, for: table)
    }

    /// The statements that make a table’s edits, with what its details lack read from the server first (indexes with
    /// every option, constraints with their state, triggers with their settings, statistics, extended properties,
    /// permissions, storage, and other tables’ foreign keys), so whatever is dropped comes back exactly. Prefer this
    /// one when a session is at hand.
    public static func changePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, server: SQLServerServerInfo?,
                                  session: any RelationalSession) async throws -> RelationalChangePlan {
        try await SQLServerObjectActions.changePlan(edits, for: table, server: server, session: session)
    }

    /// A plan as one script to review, save or run in a console: its notes as comments, then `SET XACT_ABORT ON` and
    /// its batches in one transaction (when it runs in one), each later batch refusing to run once an earlier one has
    /// rolled the transaction back. A statement that must start its batch (CREATE VIEW, TRIGGER, PROCEDURE, FUNCTION,
    /// SCHEMA…) gets that check as a batch of its own just before it, which stops a run that stops at the first error.
    public static func changeScript(_ plan: RelationalChangePlan) -> String {
        var batches: [String] = []
        let notes = plan.notes.map(SQLServerScriptText.comment)
        if plan.runsInTransaction, !plan.statements.isEmpty {
            batches.append((notes + ["SET XACT_ABORT ON;", "BEGIN TRANSACTION;"]).joined(separator: "\n"))
            let guardLine = "IF @@TRANCOUNT = 0 THROW 50000, N'An earlier batch failed and the transaction was rolled back, so this one doesn’t run.', 1;"
            for statement in plan.statements {
                if SQLServerScriptText.startsItsBatch(statement) {
                    batches += [guardLine, statement]
                } else {
                    batches.append(guardLine + "\n" + statement)
                }
            }
            batches.append("COMMIT TRANSACTION;")
        } else {
            if !notes.isEmpty { batches.append(notes.joined(separator: "\n")) }
            batches += plan.statements
        }
        return SQLServerScriptText.script(batches)
    }

    // MARK: Object actions

    /// Renames an object. Views, procedures, functions and triggers are made again under the new name (with their
    /// permissions, extended properties, a view’s indexes and triggers) and the old one dropped, so their stored text
    /// names them right; tables, columns, indexes, constraints, statistics, sequences, synonyms and types go through
    /// `sp_rename`; databases, logins, users and roles through `ALTER … NAME`. Notes list what still uses the old name.
    public static func renamePlan(_ target: RelationalDefinitionTarget, to name: String, server: SQLServerServerInfo?,
                                  session: any RelationalSession) async throws -> RelationalChangePlan {
        try await SQLServerObjectActions.renamePlan(target, to: name, server: server, session: session)
    }

    /// Deletes objects: foreign keys between them first (and other tables’ that point at them when asked), then each
    /// object after what uses it, a system-versioned table’s versioning turned off first. Lists what depends on them.
    public static func dropPlan(_ targets: [RelationalDefinitionTarget], options: SQLServerDropOptions = SQLServerDropOptions(),
                                server: SQLServerServerInfo?, session: any RelationalSession) async throws -> SQLServerDropPlan {
        try await SQLServerObjectActions.dropPlan(targets, options: options, server: server, session: session)
    }

    /// `SELECT TOP (n) …` for a table or view, every column `SELECT *` returns named, the database named except on Azure
    /// SQL Database: what Select Top (1,000 rows) and Edit Top (200) open. Nil rows selects them all.
    public static func selectTopSQL(_ object: RelationalObjectRef, isView: Bool = false, rows: Int?, server: SQLServerServerInfo?,
                                    session: any RelationalSession) async throws -> String {
        let context = try await SQLServerScriptContext.make(options: RelationalScriptOptions(), server: server, session: session, database: object.database)
        let table = try await SQLServerTableDefinition.read(isView ? .view : .tableOrView, schema: object.schema, name: object.name, database: object.database,
                                                            parts: isView ? [] : [.header], context: context, session: session)
        return SQLServerDMLScripts.selectTop(object, columns: table.columns, isEdge: table.isEdge, rows: rows, namesDatabase: !context.readsAzureSQLDatabase)
    }

    /// A procedure’s parameters for the Execute Procedure sheet, with the defaults its text declares.
    public static func procedureParameters(of procedure: RelationalDefinitionTarget, session: any RelationalSession) async throws -> [SQLServerProcedureParameter] {
        let database = procedure.database ?? session.defaultDatabase
        guard case .module(let name) = try await SQLServerScriptBuilder.subject(of: procedure, session: session) else {
            throw SQLServerScriptingError(.notScriptable, "Only a procedure takes parameters to run.")
        }
        let module = try await SQLServerModuleDefinition.read(schema: name.schema, name: name.name, database: database, session: session)
        guard module.isProcedure else { throw SQLServerScriptingError(.notScriptable, "“\(module.displayName)” isn’t a procedure.") }
        return SQLServerDMLScripts.parameters(of: module)
    }

    /// The batch that runs a procedure with the sheet’s values, by parameter name: values written as their types need,
    /// NULL, or left to the procedure’s default; output parameters selected after the call, then the return value.
    public static func executeSQL(procedure: RelationalObjectRef, parameters: [SQLServerProcedureParameter],
                                  arguments: [String: SQLServerProcedureArgument]) -> String {
        SQLServerDMLScripts.execute(procedure: SQLServerQualifiedName(schema: procedure.schema, name: procedure.name), parameters: parameters, arguments: arguments)
    }
}

// MARK: Listing what can be scripted

/// Lists a database’s objects for Generate Scripts’ chooser.
enum SQLServerScriptableObjects {
    static func list(in database: String, session: any RelationalSession) async throws -> [SQLServerScriptableObject] {
        let sets = try await SQLServerScriptCatalog.named([
            ("objects", """
                SELECT o.type, SCHEMA_NAME(o.schema_id) AS schema_name, o.name, o.object_id
                FROM sys.objects AS o
                WHERE o.is_ms_shipped = 0 AND o.parent_object_id = 0
                    AND o.type IN ('U', 'V', 'P', 'PC', 'FN', 'IF', 'TF', 'FS', 'FT', 'AF', 'SO', 'SN', 'R', 'D')
                    AND NOT EXISTS (SELECT 1 FROM sys.extended_properties AS ep WHERE ep.class = 1 AND ep.major_id = o.object_id AND ep.minor_id = 0
                        AND ep.name = N'microsoft_database_tools_support')
                ORDER BY schema_name, o.name;
                """),
            ("types", "SELECT SCHEMA_NAME(tp.schema_id) AS schema_name, tp.name, tp.is_table_type FROM sys.types AS tp WHERE tp.is_user_defined = 1 ORDER BY schema_name, tp.name;"),
            ("collections", "SELECT SCHEMA_NAME(x.schema_id) AS schema_name, x.name FROM sys.xml_schema_collections AS x WHERE x.schema_id <> 4 ORDER BY schema_name, x.name;"),
            ("schemas", "SELECT s.name FROM sys.schemas AS s WHERE s.schema_id BETWEEN 5 AND 16383 ORDER BY s.name;"),
            ("principals", """
                SELECT dp.name, dp.type FROM sys.database_principals AS dp
                WHERE dp.principal_id >= 5 AND dp.is_fixed_role = 0 AND dp.type IN ('S', 'U', 'G', 'E', 'X', 'C', 'K', 'R', 'A') AND dp.name NOT LIKE N'##%'
                ORDER BY dp.name;
                """),
            ("functions", "SELECT pf.name FROM sys.partition_functions AS pf ORDER BY pf.name;"),
            ("schemes", "SELECT ps.name FROM sys.partition_schemes AS ps ORDER BY ps.name;"),
            ("assemblies", "SELECT a.name FROM sys.assemblies AS a WHERE a.is_user_defined = 1 ORDER BY a.name;"),
            ("triggers", "SELECT tr.name FROM sys.triggers AS tr WHERE tr.parent_class = 0 AND tr.is_ms_shipped = 0 ORDER BY tr.name;"),
        ], prologue: "", in: database, session: session)
        var objects: [SQLServerScriptableObject] = []
        for row in sets["principals"] ?? [] {
            let name = row.text("name")
            let type = row.text("type").trimmingCharacters(in: .whitespaces)
            let kind: SQLServerScriptTargetKind = type == "R" ? .role : type == "A" ? .applicationRole : .user
            let group: SQLServerScriptableObject.Group = type == "R" ? .roles : type == "A" ? .applicationRoles : .users
            objects.append(SQLServerScriptableObject(target: kind.target(database: database, name: name), group: group, displayName: name))
        }
        for row in sets["schemas"] ?? [] {
            objects.append(SQLServerScriptableObject(target: .schema(database: database, name: row.text("name")), group: .schemas, displayName: row.text("name")))
        }
        for row in sets["assemblies"] ?? [] {
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.assembly.target(database: database, name: row.text("name")),
                                                     group: .assemblies, displayName: row.text("name")))
        }
        for row in sets["collections"] ?? [] {
            let name = SQLServerQualifiedName(schema: row.text("schema_name"), name: row.text("name"))
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.xmlSchemaCollection.target(database: database, schema: name.schema, name: name.name),
                                                     group: .xmlSchemaCollections, displayName: name.display))
        }
        for row in sets["types"] ?? [] {
            let name = SQLServerQualifiedName(schema: row.text("schema_name"), name: row.text("name"))
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.type.target(database: database, schema: name.schema, name: name.name),
                                                     group: row.bool("is_table_type") ? .tableTypes : .types, displayName: name.display))
        }
        for row in sets["functions"] ?? [] {
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.partitionFunction.target(database: database, name: row.text("name")),
                                                     group: .partitionFunctions, displayName: row.text("name")))
        }
        for row in sets["schemes"] ?? [] {
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.partitionScheme.target(database: database, name: row.text("name")),
                                                     group: .partitionSchemes, displayName: row.text("name")))
        }
        for row in sets["objects"] ?? [] {
            let type = row.text("type").trimmingCharacters(in: .whitespaces)
            let name = SQLServerQualifiedName(schema: row.text("schema_name"), name: row.text("name"))
            let group: SQLServerScriptableObject.Group
            switch type {
            case "U": group = .tables
            case "V": group = .views
            case "P", "PC": group = .procedures
            case "AF": group = .aggregates
            case "SO": group = .sequences
            case "SN": group = .synonyms
            case "R": group = .rules
            case "D": group = .defaults
            default: group = .functions
            }
            let target = SQLServerDependencyIndex.target(type: type, name: name, parent: nil, id: row.int("object_id"), database: database)
            objects.append(SQLServerScriptableObject(target: target, group: group, displayName: name.display))
        }
        for row in sets["triggers"] ?? [] {
            objects.append(SQLServerScriptableObject(target: SQLServerScriptTargetKind.databaseTrigger.target(database: database, name: row.text("name")),
                                                     group: .databaseTriggers, displayName: row.text("name")))
        }
        let order = Dictionary(SQLServerScriptableObject.Group.allCases.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return objects.enumerated().sorted { lhs, rhs in
            let left = order[lhs.element.group] ?? 0
            let right = order[rhs.element.group] ?? 0
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
    }
}
