import Foundation
@testable import PuggleDBKit

// Shared by the SQL Server scripting suites.

/// Server facts for the versions scripting writes for.
enum ScriptingServers {
    static let sql2016 = SQLServerServerInfo(productVersion: "13.0.6300.2", majorVersion: 13, productLevel: "SP3", edition: "Developer Edition (64-bit)",
                                             engineEdition: .enterprise)
    /// SQL Server 2016 before SP1, which has no CREATE OR ALTER.
    static let sql2016RTM = SQLServerServerInfo(productVersion: "13.0.1601.5", majorVersion: 13, productLevel: "RTM", edition: "Developer Edition (64-bit)",
                                                engineEdition: .enterprise)
    static let sql2017 = SQLServerServerInfo(productVersion: "14.0.3465.1", majorVersion: 14, productLevel: "RTM", edition: "Developer Edition (64-bit)",
                                             engineEdition: .enterprise)
    static let sql2022 = SQLServerServerInfo(productVersion: "16.0.4325.4", majorVersion: 16, productLevel: "RTM", edition: "Developer Edition (64-bit)",
                                             engineEdition: .enterprise, collation: "SQL_Latin1_General_CP1_CI_AS")
    static let sql2025 = SQLServerServerInfo(productVersion: "17.0.5065.9", majorVersion: 17, productLevel: "RTM", edition: "Enterprise Developer Edition (64-bit)",
                                             engineEdition: .enterprise)
    static let standard2019 = SQLServerServerInfo(productVersion: "15.0.4385.2", majorVersion: 15, productLevel: "RTM", edition: "Standard Edition (64-bit)",
                                                  engineEdition: .standard)
    static let azure = SQLServerServerInfo(productVersion: "12.0.2000.8", majorVersion: 12, productLevel: "RTM", edition: "SQL Azure",
                                           engineEdition: .sqlDatabase)
    static let managedInstance = SQLServerServerInfo(productVersion: "12.0.2000.8", majorVersion: 12, productLevel: "RTM", edition: "SQL Azure",
                                                     engineEdition: .managedInstance)
}

/// One SELECT’s answer: the rows for the SELECT whose text contains `marker`, in a batch that contains `scope` (the
/// object’s name in the batch’s first statement, say), or in any batch when it’s nil.
struct ScriptingAnswer: Sendable {
    var marker: String
    var scope: String?
    var columns: [String]
    var rows: [RelationalRow]

    init(_ marker: String, scope: String? = nil, _ rows: [[String: String?]]) {
        self.marker = marker
        self.scope = scope
        var names: [String] = []
        for row in rows {
            for key in row.keys.sorted() where !names.contains(key) { names.append(key) }
        }
        columns = names.isEmpty ? ["none"] : names
        self.rows = rows.map { row in names.map { row[$0] ?? nil } }
    }
}

/// Answers scripting’s catalog batches: each SELECT in a batch (statements end at a line ending with “;”) gets the rows
/// of the first answer whose marker it contains, else an empty result set, so result sets keep their places. Every
/// run is recorded by the session it serves.
enum ScriptingResponder {
    static func events(for sql: String, answers: [ScriptingAnswer]) -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        let answers = answers.filter { $0.scope.map { sql.contains($0) } ?? true }
        for statement in statements(sql) {
            let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.uppercased().hasPrefix("SELECT") || trimmed.uppercased().hasPrefix("WITH") else { continue }
            if let answer = answers.first(where: { trimmed.contains($0.marker) }) {
                events += Scripted.resultSet(answer.columns, answer.rows)
            } else {
                events += Scripted.resultSet(["none"], [])
            }
        }
        return events
    }

    /// The batch’s statements: text up to each line that ends with a semicolon.
    static func statements(_ sql: String) -> [String] {
        var statements: [String] = []
        var current: [Substring] = []
        for line in sql.split(separator: "\n", omittingEmptySubsequences: false) {
            current.append(line)
            if line.trimmingCharacters(in: .whitespaces).hasSuffix(";") {
                statements.append(current.joined(separator: "\n"))
                current = []
            }
        }
        if !current.isEmpty { statements.append(current.joined(separator: "\n")) }
        return statements
    }

    /// A session that answers scripting’s batches, the dialect built for `server`.
    static func session(server: SQLServerServerInfo? = ScriptingServers.sql2022, defaultDatabase: String = "shop", _ answers: [ScriptingAnswer])
        -> ScriptedRelationalSession {
        ScriptedRelationalSession(dialect: SQLServerDialect(server: server), defaultDatabase: defaultDatabase) { sql, _, _ in
            events(for: sql, answers: answers)
        }
    }

    /// The feature probe’s answer with every newer catalog column present.
    static let allFeatures = ScriptingAnswer("COL_LENGTH(N'sys.tables', N'ledger_type')", [[
        "ledger": "1", "vector_columns": "1", "vector_base_type": "1", "sequential_key": "1", "xml_compression": "1", "columnstore_order": "1",
        "statistics_auto_drop": "1", "vector_indexes": "0", "json_indexes": "0", "json_index_paths": "0", "edge_constraints": "1", "file_tables": "1",
        "external_tables": "1", "sensitivity_classifications": "1",
    ]])
}

/// Builds table definitions for the writers’ tests.
enum ScriptingTables {
    typealias Table = SQLServerTableDefinition

    static func context(_ server: SQLServerServerInfo? = ScriptingServers.sql2022, options: RelationalScriptOptions = RelationalScriptOptions(),
                        features: SQLServerCatalogFeatures = .all) -> SQLServerScriptContext {
        SQLServerScriptContext(source: server, options: options, features: features)
    }

    static func column(_ id: Int, _ name: String, _ type: String, length: Int = 0, precision: Int = 0, scale: Int = 0, nullable: Bool = true,
                       collation: String? = nil) -> Table.Column {
        let systemType = type
        return Table.Column(id: id, name: name, typeName: type, typeSchema: "sys", systemTypeName: systemType, isUserDefinedType: false,
                            isAssemblyType: ["geography", "geometry", "hierarchyid"].contains(type), maxLength: length, precision: precision, scale: scale,
                            collation: collation, isNullable: nullable, isIdentity: false, isComputed: false, isRowGuidCol: false, isFileStream: false,
                            isSparse: false, isColumnSet: false, xmlCollection: nil, isXMLDocument: false, identitySeed: nil, identityIncrement: nil,
                            identityNotForReplication: false, computedDefinition: nil, isPersisted: false, defaultName: nil, defaultDefinition: nil,
                            defaultIsSystemNamed: false, defaultObjectID: nil, maskingFunction: nil, generatedAlwaysType: 0, isHidden: false, graphType: 0,
                            encryptionKey: nil, encryptionType: nil, encryptionAlgorithm: nil, boundRule: nil, boundDefault: nil, isDroppedLedgerColumn: false,
                            vectorDimensions: nil, vectorBaseType: nil)
    }

    static func identity(_ id: Int, _ name: String, _ type: String = "int", seed: String = "1", increment: String = "1") -> Table.Column {
        var column = column(id, name, type, nullable: false)
        column.isIdentity = true
        column.identitySeed = seed
        column.identityIncrement = increment
        return column
    }

    static func index(_ id: Int, _ name: String, type: Int = 2, keys: [String], descending: Set<String> = [], included: [String] = [], unique: Bool = false,
                      primaryKey: Bool = false, uniqueConstraint: Bool = false, dataSpace: String? = "PRIMARY") -> Table.Index {
        var index = Table.Index(id: id, name: name, type: type, typeDescription: type == 1 ? "CLUSTERED" : "NONCLUSTERED", isUnique: unique || primaryKey || uniqueConstraint,
                                isPrimaryKey: primaryKey, isUniqueConstraint: uniqueConstraint, isSystemNamed: false, constraintObjectID: nil,
                                ignoreDuplicateKeys: false, fillFactor: 0, isPadded: false, allowsRowLocks: true, allowsPageLocks: true, filter: nil,
                                compressionDelay: nil, isDisabled: false, dataSpace: dataSpace, dataSpaceType: dataSpace == nil ? nil : "FG", noRecompute: false,
                                isIncremental: false, optimizeForSequentialKey: false, bucketCount: nil, xmlIndexType: nil, secondaryXMLType: nil,
                                primaryXMLIndex: nil, tessellation: nil, boundingBox: [], gridLevels: [], cellsPerObject: nil)
        index.columns = keys.enumerated().map { Table.IndexColumn(name: $0.element, keyOrdinal: $0.offset + 1, isDescending: descending.contains($0.element),
                                                                   isIncluded: false, partitionOrdinal: 0, columnstoreOrder: 0) }
            + included.map { Table.IndexColumn(name: $0, keyOrdinal: 0, isDescending: false, isIncluded: true, partitionOrdinal: 0, columnstoreOrder: 0) }
        return index
    }

    static func table(_ schema: String = "dbo", _ name: String, columns: [Table.Column], indexes: [Table.Index] = []) -> Table {
        var table = Table(source: .table, schema: schema, name: name, sets: [:])
        table.objectID = 100
        table.columns = columns
        table.indexes = indexes
        table.dataSpace = "PRIMARY"
        table.dataSpaceType = "FG"
        table.defaultFilegroup = "PRIMARY"
        table.databaseCollation = "SQL_Latin1_General_CP1_CI_AS"
        return table
    }

    /// The Orders table most tests start from: an identity key, a name, a dated default, a computed total.
    static var orders: Table {
        var id = identity(1, "OrderID")
        id.name = "OrderID"
        var note = column(2, "Note", "nvarchar", length: 400, collation: "SQL_Latin1_General_CP1_CI_AS")
        note.isNullable = true
        var created = column(3, "Created", "datetime2", precision: 27, scale: 7, nullable: false)
        created.defaultName = "DF_Orders_Created"
        created.defaultDefinition = "(sysutcdatetime())"
        created.defaultObjectID = 301
        var quantity = column(4, "Quantity", "int", nullable: false)
        quantity.defaultName = "DF__Orders__Quantity__1A2B3C4D"
        quantity.defaultDefinition = "((1))"
        quantity.defaultIsSystemNamed = true
        let price = column(5, "Price", "decimal", precision: 10, scale: 2, nullable: false)
        var total = column(6, "Total", "decimal", precision: 21, scale: 2)
        total.isComputed = true
        total.computedDefinition = "([Quantity]*[Price])"
        total.isPersisted = true
        var primary = index(1, "PK_Orders", type: 1, keys: ["OrderID"], primaryKey: true)
        primary.constraintObjectID = 300
        return table("dbo", "Orders", columns: [id, note, created, quantity, price, total], indexes: [primary])
    }

    /// Details for the change planner, shaped like the catalog reader’s.
    static func details(_ name: String = "Orders", columns: [RelationalColumnInfo], constraints: [RelationalConstraint] = [], indexes: [RelationalIndex] = [],
                        triggers: [RelationalTrigger] = [], referencedBy: [RelationalConstraintReference] = [], traits: RelationalObjectTraits = [],
                        comment: String? = nil) -> RelationalTableDetails {
        let object = RelationalObject(ref: RelationalObjectRef(database: "shop", schema: "dbo", name: name), kind: .table, traits: traits, comment: comment)
        return RelationalTableDetails(object: object, columns: columns, constraints: constraints, indexes: indexes, triggers: triggers, referencedBy: referencedBy)
    }

    static func info(_ position: Int, _ name: String, _ type: String, nullable: Bool = true, defaultExpression: String? = nil, defaultName: String? = nil,
                     identity: Bool = false, computed: String? = nil, collation: String? = nil, comment: String? = nil) -> RelationalColumnInfo {
        RelationalColumnInfo(name: name, position: position, type: RelationalColumnType(name: type), isNullable: nullable, defaultExpression: defaultExpression,
                             defaultConstraintName: defaultName, identity: identity ? .always : .none, identitySeed: identity ? "1" : nil,
                             identityIncrement: identity ? "1" : nil, computedExpression: computed, collation: collation, comment: comment)
    }

    /// The Orders table’s details: an identity key, a customer, a note, an amount with a default.
    static var orderDetails: RelationalTableDetails {
        details(columns: [info(1, "OrderID", "int", nullable: false, identity: true), info(2, "CustomerID", "int", nullable: false),
                          info(3, "Note", "nvarchar(200)", collation: "SQL_Latin1_General_CP1_CI_AS"),
                          info(4, "Amount", "decimal(10,2)", nullable: false, defaultExpression: "((0))", defaultName: "DF_Orders_Amount")],
                constraints: [RelationalConstraint(name: "PK_Orders", kind: .primaryKey, columns: ["OrderID"], index: "PK_Orders"),
                              RelationalConstraint(name: "FK_Orders_Customers", kind: .foreignKey, columns: ["CustomerID"],
                                                   foreignKey: RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "dbo", name: "Customers"),
                                                                                          columns: ["CustomerID"]), onDelete: .cascade),
                              RelationalConstraint(name: "CK_Orders_Amount", kind: .check, columns: ["Amount"], definition: "([Amount]>=(0))")],
                indexes: [RelationalIndex(name: "PK_Orders", keys: [RelationalIndexKey(column: "OrderID")], method: "clustered", isUnique: true, isPrimary: true,
                                          isClustered: true, constraint: "PK_Orders"),
                          RelationalIndex(name: "IX_Orders_Customer", keys: [RelationalIndexKey(column: "CustomerID")], includedColumns: ["Amount"],
                                          method: "nonclustered")],
                triggers: [RelationalTrigger(name: "trg_Orders_Audit", timing: "AFTER", events: ["INSERT"],
                                             definition: "CREATE TRIGGER [dbo].[trg_Orders_Audit] ON [dbo].[Orders] AFTER INSERT AS SET NOCOUNT ON;")],
                referencedBy: [RelationalConstraintReference(table: RelationalObjectRef(database: "shop", schema: "dbo", name: "OrderLines"),
                                                              constraint: "FK_OrderLines_Orders", columns: ["OrderID"], referencedColumns: ["OrderID"])],
                comment: "Customer orders")
    }
}

extension String {
    /// Whether the text holds every one of the pieces, in order.
    func containsInOrder(_ pieces: [String]) -> Bool {
        var rest = self[...]
        for piece in pieces {
            guard let range = rest.range(of: piece) else { return false }
            rest = rest[range.upperBound...]
        }
        return true
    }
}

/// Catalog answers for the end-to-end suites, by what the scripting batches ask.
enum ScriptingCatalog {
    static let header = "OBJECTPROPERTY(t.object_id, N'IsQuotedIdentOn')"
    static let columns = "LEFT JOIN sys.identity_columns AS ic"
    static let indexes = "LEFT JOIN sys.key_constraints AS kc ON kc.parent_object_id = i.object_id"
    static let indexColumns = "ic.is_included_column, ic.partition_ordinal"
    static let foreignKeys = "WHERE fk.parent_object_id = @id"
    static let foreignKeyColumns = "WHERE fkc.parent_object_id = @id"
    static let checks = "FROM sys.check_constraints AS cc"
    static let triggers = "tr.is_instead_of_trigger, m.definition"
    static let properties = "OR (ep.class = 7 AND ep.major_id = @id)"
    static let permissions = "WHERE perm.class = 1 AND perm.major_id = @id AND perm.state"
    static let module = "LEFT JOIN sys.assembly_modules AS am ON am.object_id = o.object_id"
    static let parameters = "FROM sys.parameters AS p\nJOIN sys.types AS tp"
    static let dependencyObjects = "NULLIF(o.parent_object_id, 0) AS parent_id"
    static let dependencyReferences = "ro.type NOT IN ('TR', 'TA')"
    static let dependencyHistory = "WHERE t.history_table_id IS NOT NULL"
    static let dependencyForeignKeys = "SELECT DISTINCT fk.parent_object_id, fk.referenced_object_id"

    /// The batch scope for an object: its name as the batch’s first statement writes it.
    static func scope(_ name: String) -> String { "o.name = N'\(name)'" }

    /// A column row for the columns query.
    static func column(_ id: Int, _ name: String, _ type: String, length: Int = 4, precision: Int = 0, scale: Int = 0, nullable: Bool = true,
                       identity: Bool = false, extra: [String: String?] = [:]) -> [String: String?] {
        var row: [String: String?] = ["object_id": "100", "column_id": String(id), "name": name, "type_name": type, "type_schema": "sys", "system_type_name": type,
                                      "is_user_defined": "0", "is_assembly_type": "0", "max_length": String(length), "precision": String(precision),
                                      "scale": String(scale), "is_nullable": nullable ? "1" : "0", "is_identity": identity ? "1" : "0",
                                      "identity_seed": identity ? "1" : nil, "identity_increment": identity ? "1" : nil,
                                      "collation_name": ["nvarchar", "varchar", "nchar", "char"].contains(type) ? "SQL_Latin1_General_CP1_CI_AS" : nil,
                                      "generated_always_type": "0", "graph_type": nil]
        row.merge(extra) { _, new in new }
        return row
    }

    /// The answers a table’s read gets: its header, columns, a clustered primary key on its first column, and what’s given.
    static func table(_ name: String, id: Int = 100, columns: [[String: String?]], primaryKey: String? = nil, header: [String: String?] = [:],
                      extra: [ScriptingAnswer] = []) -> [ScriptingAnswer] {
        var headerRow: [String: String?] = ["object_id": String(id), "uses_ansi_nulls": "1", "quoted_identifier": "1", "lock_escalation_desc": "TABLE",
                                            "is_memory_optimized": "0", "durability_desc": "SCHEMA_AND_DATA", "temporal_type": "0", "data_space": "PRIMARY",
                                            "data_space_type": "FG", "database_collation": "SQL_Latin1_General_CP1_CI_AS", "default_filegroup": "PRIMARY"]
        headerRow.merge(header) { _, new in new }
        var answers = extra.map { answer -> ScriptingAnswer in
            var scoped = answer
            scoped.scope = scoped.scope ?? scope(name)
            return scoped
        }
        answers.append(ScriptingAnswer(Self.header, scope: scope(name), [headerRow]))
        answers.append(ScriptingAnswer(Self.columns, scope: scope(name), columns))
        if let primaryKey, let first = columns.first?["name"] ?? nil {
            answers.append(ScriptingAnswer(indexes, scope: scope(name), [["index_id": "1", "name": primaryKey, "type": "1", "type_desc": "CLUSTERED", "is_unique": "1",
                                                                           "is_primary_key": "1", "is_unique_constraint": "0", "is_system_named": "0",
                                                                           "data_space": "PRIMARY", "data_space_type": "FG", "allow_row_locks": "1",
                                                                           "allow_page_locks": "1"]]))
            answers.append(ScriptingAnswer(indexColumns, scope: scope(name), [["index_id": "1", "name": first, "key_ordinal": "1", "is_descending_key": "0",
                                                                                "is_included_column": "0", "partition_ordinal": "0"]]))
        }
        return answers
    }
}
