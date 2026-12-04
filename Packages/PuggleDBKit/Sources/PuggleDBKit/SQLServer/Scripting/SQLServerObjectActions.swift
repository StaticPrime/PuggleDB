import Foundation

// MARK: Public types

/// Choices for deleting objects.
public struct SQLServerDropOptions: Hashable, Sendable, Codable {
    /// Drops the foreign keys in other tables that point at a table being deleted (otherwise they stop it).
    public var dropsReferencingForeignKeys: Bool
    /// Closes other connections to a database being deleted first (SINGLE_USER WITH ROLLBACK IMMEDIATE); not on Azure
    /// SQL Database.
    public var closesConnections: Bool
    /// Each DROP runs only when the object is still there.
    public var checkExistence: Bool

    /// The choices; by default nothing beyond what was chosen is dropped.
    public init(dropsReferencingForeignKeys: Bool = false, closesConnections: Bool = false, checkExistence: Bool = false) {
        self.dropsReferencingForeignKeys = dropsReferencingForeignKeys
        self.closesConnections = closesConnections
        self.checkExistence = checkExistence
    }
}

/// What deleting objects runs, in order, and what the delete sheet shows before it does.
public struct SQLServerDropPlan: Hashable, Sendable {
    /// The batches, in order: foreign keys first, then what uses something before what it uses.
    public var statements: [String]
    /// What the person should know: what stops working, what stops the drop, what stays.
    public var notes: [String]
    /// Objects outside the selection that use what’s deleted.
    public var dependents: [RelationalDefinitionTarget]
    /// Foreign keys in tables outside the selection that point at a table being deleted: they stop the drop unless
    /// `dropsReferencingForeignKeys` is set.
    public var referencingForeignKeys: [RelationalConstraintReference]
    /// The batches run in one transaction (not when a database is deleted: SQL Server doesn’t allow it).
    public var runsInTransaction: Bool

    /// A plan of drops.
    public init(statements: [String] = [], notes: [String] = [], dependents: [RelationalDefinitionTarget] = [],
                referencingForeignKeys: [RelationalConstraintReference] = [], runsInTransaction: Bool = true) {
        self.statements = statements
        self.notes = notes
        self.dependents = dependents
        self.referencingForeignKeys = referencingForeignKeys
        self.runsInTransaction = runsInTransaction
    }
}

// MARK: Rename and delete

/// Renames and deletes objects. A view, procedure, function or trigger is renamed by making it again under the new name
/// and dropping the old one, because `sp_rename` leaves the old name in the module’s stored text; everything else goes
/// through `sp_rename` or `ALTER … WITH NAME`. Deleting drops what uses something before what it uses, and says what
/// else depends on it.
enum SQLServerObjectActions {
    typealias Text = SQLServerScriptText

    // MARK: Rename

    static func renamePlan(_ target: RelationalDefinitionTarget, to newName: String, server: SQLServerServerInfo?,
                           session: any RelationalSession) async throws -> RelationalChangePlan {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SQLServerScriptingError(.notScriptable, "Enter the new name.") }
        guard name.count <= 128 else { throw SQLServerScriptingError(.notScriptable, "SQL Server names are at most 128 characters long.") }
        let database = target.database ?? session.defaultDatabase
        let subject = try await SQLServerScriptBuilder.subject(of: target, session: session)
        let probeDatabase = subject.isServerLevel ? SQLServerScriptCatalog.serverDatabase : database
        var options = RelationalScriptOptions(includeExtendedProperties: true, includePermissions: true, includeIndexes: true, includeTriggers: true)
        options.checkExistence = false
        let context = try await SQLServerScriptContext.make(options: options, server: server, session: session, database: probeDatabase)
        func spRename(_ objectName: String, type: String) -> String {
            Text.declaring { "EXEC sys.sp_rename @objname = \($0.text(objectName)), @newname = \($0.text(name)), @objtype = \(Text.literal(type));" }
        }
        switch subject {
        case .table(let old), .sequence(let old), .synonym(let old):
            let notes = try await usersNotes(of: old, database: database, session: session)
            return RelationalChangePlan(statements: [spRename(old.sql, type: "OBJECT")], notes: notes)
        case .view(let old), .module(let old):
            let module = try await SQLServerModuleDefinition.read(schema: old.schema, name: old.name, database: database, session: session)
            return try await recreate(module, as: name, database: database, context: context, session: session)
        case .databaseTrigger(let old):
            let module = try await SQLServerModuleDefinition.readDatabaseTrigger(old, database: database, session: session)
            return try await recreate(module, as: name, database: database, context: context, session: session)
        case .serverTrigger(let old):
            let module = try await SQLServerModuleDefinition.readServerTrigger(old, session: session)
            return try await recreate(module, as: name, database: SQLServerScriptCatalog.serverDatabase, context: context, session: session)
        case .column(let table, let old):
            let notes = try await columnUsersNotes(table: table, column: old, database: database, session: session)
            return RelationalChangePlan(statements: [spRename(table.sql + "." + Text.quote(old), type: "COLUMN")], notes: notes)
        case .index(let table, let old):
            return RelationalChangePlan(statements: [spRename(table.sql + "." + Text.quote(old), type: "INDEX")])
        case .statistics(let table, let old):
            return RelationalChangePlan(statements: [spRename(table.sql + "." + Text.quote(old), type: "STATISTICS")])
        case .constraint(let table, let old):
            return RelationalChangePlan(statements: [spRename(SQLServerQualifiedName(schema: table.schema, name: old).sql, type: "OBJECT")])
        case .type(let old):
            return RelationalChangePlan(statements: [spRename(old.sql, type: "USERDATATYPE")])
        case .database(let old):
            return RelationalChangePlan(statements: ["ALTER DATABASE \(Text.quote(old)) MODIFY NAME = \(Text.quote(name));"],
                                        notes: ["Connections that name the database by its old name must be changed."], runsInTransaction: false)
        case .serverPrincipal(let old, let isRole):
            return RelationalChangePlan(statements: ["ALTER \(isRole ? "SERVER ROLE" : "LOGIN") \(Text.quote(old)) WITH NAME = \(Text.quote(name));"])
        case .databasePrincipal(let old):
            let keyword = try await SQLServerPrincipalScripts.dropKeyword(old, database: database, session: session)
            return RelationalChangePlan(statements: ["ALTER \(keyword) \(Text.quote(old)) WITH NAME = \(Text.quote(name));"])
        case .schema:
            throw SQLServerScriptingError(.notScriptable, "SQL Server can’t rename a schema. Make a new schema and move the objects into it "
                                                          + "with ALTER SCHEMA … TRANSFER.")
        case .xmlSchemaCollection, .partitionFunction, .partitionScheme, .assembly:
            throw SQLServerScriptingError(.notScriptable, "SQL Server can’t rename “\(subject.displayName)”: make it again under the new name instead.")
        }
    }

    /// A module made again under its new name, with what hangs on it, and the old one dropped.
    private static func recreate(_ module: SQLServerModuleDefinition, as newName: String, database: String, context: SQLServerScriptContext,
                                 session: any RelationalSession) async throws -> RelationalChangePlan {
        var renamed = module
        renamed.name = newName
        if module.isEncrypted, module.scope != .schema {
            throw SQLServerScriptingError(.notScriptable, "“\(module.displayName)” is encrypted, so it can’t be made again under a new name.")
        }
        if module.scope == .schema, module.isEncrypted || module.isCLR {
            // Its text can’t be read (or it has none), so sp_rename is the only way; nothing stale is shown.
            let statement = Text.declaring {
                "EXEC sys.sp_rename @objname = \($0.text(module.qualifiedName.sql)), @newname = \($0.text(newName)), @objtype = N'OBJECT';"
            }
            return RelationalChangePlan(statements: [statement], notes: ["“\(module.displayName)” is renamed with sp_rename: its text can’t be read to make it again."])
        }
        var assembler = SQLServerScriptAssembler(current: .standard)
        assembler.add(try SQLServerModuleScript.batches(for: renamed, mode: .create, context: context))
        if module.typeCode == "V" {
            var view = try await SQLServerTableDefinition.read(.view, schema: module.schema, name: module.name, database: database,
                                                                parts: [.indexes, .triggers, .statistics], context: context, session: session)
            view.name = newName
            for index in view.indexes { assembler.add(SQLServerTableScript.createIndex(index, table: view, context: context)) }
            for trigger in view.triggers { assembler.add(SQLServerTableScript.trigger(trigger, table: view, context: context)) }
        }
        assembler.add(SQLServerModuleScript.drop(module, context: context))
        assembler.add(SQLServerModuleScript.stateBatches(for: renamed, context: context))
        if module.scope == .schema {
            assembler.add(SQLServerScriptStatements.permissions(module.permissions, on: renamed.qualifiedName.sql))
        }
        assembler.add(SQLServerModuleScript.properties(of: renamed, context: context))
        var notes = ["“\(module.displayName)” is made again under the new name and the old one dropped, so its text names it right; "
                     + "its permissions and extended properties come along."]
        if module.scope == .schema {
            notes += try await usersNotes(of: module.qualifiedName, database: database, session: session)
        }
        return RelationalChangePlan(statements: assembler.finish(), notes: notes)
    }

    /// Notes on the objects that use an object by name: they keep the old name, and schema-bound ones stop the change.
    private static func usersNotes(of name: SQLServerQualifiedName, database: String, session: any RelationalSession) async throws -> [String] {
        let sql = """
            SELECT DISTINCT SCHEMA_NAME(o.schema_id) AS schema_name, o.name, d.is_schema_bound_reference
            FROM sys.sql_expression_dependencies AS d
            JOIN sys.objects AS o ON o.object_id = d.referencing_id
            WHERE d.referenced_id = OBJECT_ID(\(Text.literal(name.sql))) AND d.referencing_id <> d.referenced_id AND o.type NOT IN ('C', 'D');
            """
        let rows = try await SQLServerScriptCatalog.rows(sql, in: database, session: session)
        let bound = rows.filter { $0.bool("is_schema_bound_reference") }.map { "“" + Text.display($0.text("schema_name"), $0.text("name")) + "”" }
        let named = rows.filter { !$0.bool("is_schema_bound_reference") }.map { "“" + Text.display($0.text("schema_name"), $0.text("name")) + "”" }
        var notes: [String] = []
        if !named.isEmpty {
            notes.append("These still use the old name and stop working until they’re changed: " + named.joined(separator: ", ") + ".")
        }
        if !bound.isEmpty {
            notes.append("These are bound to it with SCHEMABINDING and stop the change until they’re dropped or altered: " + bound.joined(separator: ", ") + ".")
        }
        return notes
    }

    private static func columnUsersNotes(table: SQLServerQualifiedName, column: String, database: String, session: any RelationalSession) async throws -> [String] {
        let sql = """
            SELECT DISTINCT SCHEMA_NAME(o.schema_id) AS schema_name, o.name, d.is_schema_bound_reference
            FROM sys.sql_expression_dependencies AS d
            JOIN sys.objects AS o ON o.object_id = d.referencing_id
            WHERE d.referenced_id = OBJECT_ID(\(Text.literal(table.sql))) AND d.referenced_minor_id = COLUMNPROPERTY(OBJECT_ID(\(Text.literal(table.sql))), \(Text.literal(column)), 'ColumnId')
                AND o.type NOT IN ('C', 'D') AND o.object_id <> d.referenced_id;
            """
        let rows = try await SQLServerScriptCatalog.rows(sql, in: database, session: session)
        var notes = ["Checks, defaults and computed columns follow the new name; views, procedures and functions don’t."]
        let names = rows.map { "“" + Text.display($0.text("schema_name"), $0.text("name")) + "”" }
        if !names.isEmpty {
            notes.append("These name the column and must be changed: " + names.joined(separator: ", ") + ".")
        }
        if rows.contains(where: { $0.bool("is_schema_bound_reference") }) {
            notes.append("Objects bound to the table with SCHEMABINDING stop the rename until they’re dropped or altered.")
        }
        return notes
    }

    // MARK: Delete

    static func dropPlan(_ targets: [RelationalDefinitionTarget], options: SQLServerDropOptions, server: SQLServerServerInfo?,
                         session: any RelationalSession) async throws -> SQLServerDropPlan {
        guard !targets.isEmpty else { return SQLServerDropPlan() }
        var items: [SQLServerScriptOrdering.Item] = []
        for target in targets {
            items.append(SQLServerScriptOrdering.Item(target: target, subject: try await SQLServerScriptBuilder.subject(of: target, session: session)))
        }
        let serverLevel = items.filter(\.subject.isServerLevel)
        let databases = Set(items.filter { !$0.subject.isServerLevel }.map { $0.target.database ?? session.defaultDatabase })
        if databases.count > 1 || (!databases.isEmpty && !serverLevel.isEmpty) {
            throw SQLServerScriptingError(.notScriptable, "Delete the objects of one database at a time, and logins and databases apart from them.")
        }
        let database = databases.first ?? SQLServerScriptCatalog.serverDatabase
        var scriptOptions = RelationalScriptOptions()
        scriptOptions.checkExistence = options.checkExistence
        let context = try await SQLServerScriptContext.make(options: scriptOptions, server: server, session: session, database: database)
        let index = databases.isEmpty ? nil : try await SQLServerDependencyIndex.read(database: database, session: session)
        // What uses something goes before what it uses: the reverse of the order they’re made in.
        let ordered = Array(SQLServerScriptOrdering.order(items, index: index).reversed())

        var plan = SQLServerDropPlan()
        var selectedIDs: Set<Int> = []
        var selectedTables: [SQLServerQualifiedName] = []
        for item in items {
            switch item.subject {
            case .table(let name):
                selectedTables.append(name)
                if let id = index?.ids[name] { selectedIDs.insert(id) }
            case .view(let name), .module(let name), .sequence(let name), .synonym(let name):
                if let id = index?.ids[name] { selectedIDs.insert(id) }
            default:
                break
            }
        }

        // Foreign keys first: those between selected tables always (so their order doesn’t matter), and those from
        // other tables when asked.
        if !selectedTables.isEmpty {
            let keys = try await referencingKeys(selectedTables, database: database, session: session)
            for key in keys {
                let parentSelected = selectedTables.contains(key.parent)
                if parentSelected {
                    plan.statements.append("ALTER TABLE \(key.parent.sql) DROP CONSTRAINT \(Text.quote(key.name));")
                } else {
                    let ref = RelationalObjectRef(database: database, schema: key.parent.schema, name: key.parent.name)
                    let reference = RelationalConstraintReference(table: ref, constraint: key.name, columns: key.columns, referencedColumns: key.referencedColumns)
                    plan.referencingForeignKeys.append(reference)
                    if options.dropsReferencingForeignKeys {
                        plan.statements.append("ALTER TABLE \(key.parent.sql) DROP CONSTRAINT \(Text.quote(key.name));")
                    }
                }
            }
            if !plan.referencingForeignKeys.isEmpty {
                let names = plan.referencingForeignKeys.map { "“\($0.constraint)” in “\($0.table.displayName)”" }.joined(separator: ", ")
                plan.notes.append(options.dropsReferencingForeignKeys
                                  ? "These foreign keys point at a table being deleted, so they’re dropped first: \(names)."
                                  : "These foreign keys point at a table being deleted and stop the drop unless they’re dropped too: \(names).")
            }
        }

        // The drops.
        var dropsDatabase = false
        for item in ordered {
            switch item.subject {
            case .database(let name):
                dropsDatabase = true
                if options.closesConnections, !(context.readsAzureSQLDatabase || context.target.isAzureSQLDatabase) {
                    plan.statements.append("IF DB_ID(\(Text.literal(name))) IS NOT NULL\n    ALTER DATABASE \(Text.quote(name)) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;")
                }
                plan.statements.append(SQLServerPrincipalScripts.dropDatabase(name, context: context))
            case .table(let name):
                let statements = try await SQLServerScriptBuilder.dropStatements(for: item.subject, database: database, context: context, session: session)
                plan.statements += statements.filter { !$0.hasPrefix("--") }
                if let history = try? await historyTable(of: name, database: database, session: session), !selectedTables.contains(history) {
                    plan.notes.append("The history table “\(history.display)” of “\(name.display)” stays, as an ordinary table.")
                }
            default:
                do {
                    plan.statements += try await SQLServerScriptBuilder.dropStatements(for: item.subject, database: database, context: context, session: session)
                        .filter { !$0.hasPrefix("--") }
                } catch let error as SQLServerScriptingError where error.reason == .notFound {
                    plan.notes.append(error.message)
                }
            }
        }
        plan.runsInTransaction = !dropsDatabase

        // What else depends on what’s deleted.
        if let index {
            var dependents: Set<Int> = []
            var bound: Set<Int> = []
            for id in selectedIDs {
                for (referencing, referenced) in index.references where referenced.contains(id) && !selectedIDs.contains(referencing) {
                    guard let object = index.objects[referencing], object.parentID == nil else { continue }
                    dependents.insert(referencing)
                    if index.schemaBound.contains(SQLServerDependencyIndex.Pair(referencing: referencing, referenced: id)) { bound.insert(referencing) }
                }
            }
            let sorted = dependents.sorted { (index.objects[$0]?.name.display ?? "") < (index.objects[$1]?.name.display ?? "") }
            plan.dependents = sorted.compactMap { index.target(for: $0) }
            let names = sorted.filter { !bound.contains($0) }.compactMap { index.objects[$0].map { "“\($0.name.display)”" } }
            let boundNames = sorted.filter(bound.contains).compactMap { index.objects[$0].map { "“\($0.name.display)”" } }
            if !names.isEmpty {
                plan.notes.append("These use what’s deleted and stop working: " + names.joined(separator: ", ") + ".")
            }
            if !boundNames.isEmpty {
                plan.notes.append("These are bound with SCHEMABINDING to what’s deleted and stop the drop unless they’re deleted too: "
                                  + boundNames.joined(separator: ", ") + ".")
            }
        }
        for item in items {
            switch item.subject {
            case .schema(let name):
                plan.notes.append("SQL Server drops the schema “\(name)” only when it’s empty.")
            case .type(let name):
                plan.notes.append("SQL Server drops the type “\(name.display)” only when no column or parameter uses it.")
            case .serverPrincipal(let name, false):
                plan.notes.append("Users mapped to the login “\(name)” stay in their databases, without a login.")
            case .databasePrincipal(let name):
                plan.notes.append("SQL Server drops “\(name)” only when it owns no schema or object.")
            default:
                break
            }
        }
        if dropsDatabase {
            plan.notes.append("Deleting a database can’t be undone and doesn’t run in a transaction.")
        }
        return plan
    }

    /// A foreign key that points at one of the tables.
    struct ReferencingKey: Hashable, Sendable {
        var parent: SQLServerQualifiedName
        var name: String
        var columns: [String]
        var referencedColumns: [String]
    }

    static func referencingKeys(_ tables: [SQLServerQualifiedName], database: String, session: any RelationalSession) async throws -> [ReferencingKey] {
        let list = tables.map { "OBJECT_ID(\(Text.literal($0.sql)))" }.joined(separator: ", ")
        let sql = """
            SELECT fk.object_id, fk.name, OBJECT_SCHEMA_NAME(fk.parent_object_id) AS parent_schema, OBJECT_NAME(fk.parent_object_id) AS parent_name,
                COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name, COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
            FROM sys.foreign_keys AS fk
            JOIN sys.foreign_key_columns AS fkc ON fkc.constraint_object_id = fk.object_id
            WHERE fk.referenced_object_id IN (\(list)) AND fk.parent_object_id <> fk.referenced_object_id
            ORDER BY parent_schema, parent_name, fk.name, fkc.constraint_column_id;
            """
        var keys: [ReferencingKey] = []
        for row in try await SQLServerScriptCatalog.rows(sql, in: database, session: session) {
            let parent = SQLServerQualifiedName(schema: row.text("parent_schema"), name: row.text("parent_name"))
            let name = row.text("name")
            if let last = keys.indices.last, keys[last].parent == parent, keys[last].name == name {
                keys[last].columns.append(row.text("column_name"))
                keys[last].referencedColumns.append(row.text("referenced_column"))
            } else {
                keys.append(ReferencingKey(parent: parent, name: name, columns: [row.text("column_name")], referencedColumns: [row.text("referenced_column")]))
            }
        }
        return keys
    }

    private static func historyTable(of table: SQLServerQualifiedName, database: String, session: any RelationalSession) async throws -> SQLServerQualifiedName? {
        let sql = """
            SELECT SCHEMA_NAME(h.schema_id) AS schema_name, h.name FROM sys.tables AS t JOIN sys.tables AS h ON h.object_id = t.history_table_id
            WHERE t.object_id = OBJECT_ID(\(Text.literal(table.sql))) AND t.temporal_type = 2;
            """
        return try await SQLServerScriptCatalog.rows(sql, in: database, session: session).first.map {
            SQLServerQualifiedName(schema: $0.text("schema_name"), name: $0.text("name"))
        }
    }

    // MARK: The change plan, read from the server

    /// The change plan with what the table’s details lack read from the server, so a rebuild makes everything again.
    static func changePlan(_ edits: [RelationalTableEdit], for details: RelationalTableDetails, server: SQLServerServerInfo?,
                           session: any RelationalSession) async throws -> RelationalChangePlan {
        let ref = details.object.ref
        var options = RelationalScriptOptions(includeExtendedProperties: true, includePermissions: true, includeIndexes: true, includeTriggers: true,
                                              includeStatistics: true)
        options.checkExistence = false
        let context = try await SQLServerScriptContext.make(options: options, server: server, session: session, database: ref.database)
        let table = try await SQLServerTableDefinition.read(.table, schema: ref.schema, name: ref.name, database: ref.database, parts: .all, context: context,
                                                            session: session)
        let tableLiteral = Text.literal(table.qualifiedName.sql)
        let sets = try await SQLServerScriptCatalog.named([
            ("keys", """
                SELECT fk.object_id, fk.name, fk.is_system_named, fk.is_disabled, fk.is_not_trusted, fk.is_not_for_replication, fk.delete_referential_action,
                    fk.update_referential_action, OBJECT_SCHEMA_NAME(fk.parent_object_id) AS parent_schema, OBJECT_NAME(fk.parent_object_id) AS parent_name
                FROM sys.foreign_keys AS fk
                WHERE fk.referenced_object_id = OBJECT_ID(\(tableLiteral)) AND fk.parent_object_id <> fk.referenced_object_id
                ORDER BY fk.name;
                """),
            ("keyColumns", """
                SELECT fkc.constraint_object_id, COL_NAME(fkc.parent_object_id, fkc.parent_column_id) AS column_name,
                    COL_NAME(fkc.referenced_object_id, fkc.referenced_column_id) AS referenced_column
                FROM sys.foreign_key_columns AS fkc
                WHERE fkc.referenced_object_id = OBJECT_ID(\(tableLiteral)) AND fkc.parent_object_id <> fkc.referenced_object_id
                ORDER BY fkc.constraint_object_id, fkc.constraint_column_id;
                """),
            ("bound", """
                SELECT DISTINCT SCHEMA_NAME(o.schema_id) AS schema_name, o.name
                FROM sys.sql_expression_dependencies AS d JOIN sys.objects AS o ON o.object_id = d.referencing_id
                WHERE d.referenced_id = OBJECT_ID(\(tableLiteral)) AND d.is_schema_bound_reference = 1 AND o.object_id <> d.referenced_id;
                """),
        ], prologue: "", in: ref.database, session: session)
        var keys: [Int: SQLServerTableFacts.ReferencingKey] = [:]
        var order: [Int] = []
        for row in sets["keys"] ?? [] {
            guard let id = row.int("object_id") else { continue }
            let key = SQLServerTableDefinition.ForeignKey(objectID: id, name: row.text("name"), isSystemNamed: false, isDisabled: row.bool("is_disabled"),
                                                         isNotTrusted: row.bool("is_not_trusted"), isNotForReplication: row.bool("is_not_for_replication"),
                                                         deleteAction: row.int("delete_referential_action") ?? 0,
                                                         updateAction: row.int("update_referential_action") ?? 0, referenced: table.qualifiedName)
            keys[id] = SQLServerTableFacts.ReferencingKey(table: SQLServerQualifiedName(schema: row.text("parent_schema"), name: row.text("parent_name")), key: key)
            order.append(id)
        }
        for row in sets["keyColumns"] ?? [] {
            guard let id = row.int("constraint_object_id") else { continue }
            keys[id]?.key.columns.append(row.text("column_name"))
            keys[id]?.key.referencedColumns.append(row.text("referenced_column"))
        }
        let bound = (sets["bound"] ?? []).map { Text.display($0.text("schema_name"), $0.text("name")) }
        let facts = SQLServerTableFacts(table: table, referencingKeys: order.compactMap { keys[$0] }, schemaBoundDependents: bound, context: context)
        return SQLServerTableChangePlanner.plan(edits, for: details, facts: facts)
    }
}
