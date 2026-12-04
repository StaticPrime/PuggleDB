import Foundation

/// Reads SQL Server’s catalog (`sys.*`) on SQL Server 2017 to 2025, Azure SQL Database and Managed Instance: schemas,
/// objects with their traits, columns, table details, routines, definitions and exact counts.
///
/// Every read runs on the session’s pooled connections to the database it names, so on Azure SQL Database each
/// database is read on a connection of its own and no statement names another database. Which catalog columns a
/// server has is asked once per session (`SQLServerCatalogFeatures`), so the same reader works across versions.
public struct SQLServerCatalogReader: RelationalCatalogReader {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?

    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    /// What the explorer shows under a schema when it’s drawn schema by schema: tables (external ones included), views,
    /// synonyms, sequences, and the procedures and functions.
    public var folders: [RelationalObjectFolder] {
        [RelationalObjectFolder(id: "tables", title: "Tables", symbol: "tablecells", kinds: [.table, .externalTable]),
         RelationalObjectFolder(id: "views", title: "Views", symbol: "eye", kinds: [.view]),
         RelationalObjectFolder(id: "synonyms", title: "Synonyms", symbol: "arrowshape.turn.up.right", kinds: [.synonym]),
         RelationalObjectFolder(id: "sequences", title: "Sequences", symbol: "number", kinds: [.sequence]),
         RelationalObjectFolder(id: "programmability", title: "Procedures and Functions", symbol: "function", holdsRoutines: true)]
    }

    /// Whether the server is Azure SQL Database, from what it said or, before that, from what the probe found.
    func isAzureSQLDatabase(_ features: SQLServerCatalogFeatures, session: any RelationalSession) -> Bool {
        if let server = server ?? (session as? any SQLServerSession)?.server { return server.isAzureSQLDatabase }
        return features.engineEdition == .sqlDatabase
    }

    // MARK: Schemas and objects

    /// Every schema in name order with its owner and description; the system’s and the fixed roles’ are marked.
    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        try await session.query(SQLServerCatalogSQL.schemas, in: database).catalogRows.map { row in
            let name = try row.text("name")
            return RelationalSchema(name: name, owner: row.optional("owner") ?? "", comment: row.optional("comment"),
                                    isSystem: Self.isSystemSchema(name, id: row.int("schema_id")))
        }
    }

    /// Whether a schema is the system’s: `sys`, `INFORMATION_SCHEMA`, `guest` and the fixed database roles’ schemas
    /// (`db_owner`…), which hold nothing of the user’s. `dbo` is the user’s.
    public static func isSystemSchema(_ name: String, id: Int? = nil) -> Bool {
        if let id { return id == 2 || id == 3 || id == 4 || (16384...16399).contains(id) }
        let fixed: Set<String> = ["sys", "information_schema", "guest", "db_owner", "db_accessadmin", "db_securityadmin", "db_ddladmin",
                                  "db_backupoperator", "db_datareader", "db_datawriter", "db_denydatareader", "db_denydatawriter"]
        return fixed.contains(name.lowercased())
    }

    /// A schema’s tables (external ones too), views, synonyms and sequences in name order, with their traits, row
    /// estimates, reserved sizes and descriptions. System schemas list the system’s views.
    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        let features = await SQLServerCatalogFeatures.of(session, in: database)
        let options = SQLServerCatalogSQL.ObjectOptions(filter: "s.name = @schema", sizes: true)
        let sql = SQLServerCatalogSQL.objects(options, features: features)
        return try await session.query(sql, parameters: [SQLServerCatalogText.name("@schema", schema)], in: database).catalogRows.map {
            try Self.object($0, database: database)
        }
    }

    /// Every table, view, synonym and sequence in the database, the system’s included, schema by schema, without sizes.
    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        let features = await SQLServerCatalogFeatures.of(session, in: database)
        let sql = SQLServerCatalogSQL.objects(SQLServerCatalogSQL.ObjectOptions(), features: features)
        return try await session.query(sql, in: database).catalogRows.map { try Self.object($0, database: database) }
    }

    /// The kind of object for a `sys.objects.type` code and its table flags.
    static func kind(type: String, isExternal: Bool) -> RelationalObjectKind {
        switch type {
        case "V": .view
        case "SN": .synonym
        case "SO": .sequence
        case "ET": .externalTable
        default: isExternal ? .externalTable : .table
        }
    }

    /// The traits a row of `SQLServerCatalogSQL.objects` (or the details’ object row) gives an object.
    static func traits(_ row: SQLServerCatalogRow) -> RelationalObjectTraits {
        var traits: RelationalObjectTraits = []
        let schema = row.optional("schema_name") ?? ""
        if row.bool("is_ms_shipped") || row.bool("is_tools_object") || schema == "sys" || schema.caseInsensitiveCompare("INFORMATION_SCHEMA") == .orderedSame {
            traits.insert(.system)
        }
        let temporal = row.int("temporal_type") ?? 0
        let ledger = row.int("ledger_type") ?? 0
        if temporal == 2 { traits.insert(.temporal) }
        if temporal == 1 || ledger == 1 { traits.insert(.historyTable) }
        if ledger == 2 || ledger == 3 || row.int("ledger_view_type") == 1 || row.bool("is_dropped_ledger_table") || row.bool("is_dropped_ledger_view") {
            traits.insert(.ledger)
        }
        if row.bool("is_node") { traits.insert(.graphNode) }
        if row.bool("is_edge") { traits.insert(.graphEdge) }
        if row.bool("is_memory_optimized") { traits.insert(.memoryOptimized) }
        if row.bool("is_filetable") { traits.insert(.fileTable) }
        if row.optional("type") == "ET" || row.bool("is_external") { traits.insert(.external) }
        if row.bool("is_partitioned") { traits.insert(.partitioned) }
        if row.bool("is_encrypted") { traits.insert(.encryptedModule) }
        return traits
    }

    /// An object from a row of `SQLServerCatalogSQL.objects`.
    static func object(_ row: SQLServerCatalogRow, database: String) throws -> RelationalObject {
        let type = row.optional("type") ?? "U"
        let kind = kind(type: type, isExternal: row.bool("is_external"))
        let rows = kind == .table || kind == .view ? row.int64("row_count") ?? -1 : -1
        return RelationalObject(ref: RelationalObjectRef(database: database, schema: try row.text("schema_name"), name: try row.text("name")), kind: kind,
                                traits: traits(row), objectID: row.optional("object_id") ?? "", owner: row.optional("owner") ?? "",
                                estimatedRows: rows, totalSize: row.int64("total_size"), comment: row.optional("comment"))
    }

    // MARK: Columns

    /// An object’s columns in order (a synonym’s are its object’s). Graph tables’ internal columns are left out.
    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        try await columnsWithFacts(of: object, session: session).map(\.column)
    }

    /// An object’s columns with what SQL Server adds about each (`SQLServerColumnFacts`). A synonym’s are those of
    /// the object it names in the same database (none for one elsewhere). One that isn’t there throws an error like
    /// the server’s own.
    public func columnsWithFacts(of object: RelationalObjectRef, session: any RelationalSession) async throws
        -> [(column: RelationalColumnInfo, facts: SQLServerColumnFacts)] {
        let features = await SQLServerCatalogFeatures.of(session, in: object.database)
        let results = try await session.execute(SQLServerCatalogSQL.objectColumns(features: features), parameters: [SQLServerCatalogText.objectName(object)],
                                                in: object.database).filter(\.hasResultSet)
        guard results.count >= 2, let found = results[0].catalogRows.first, found.optional("object_id") != nil else {
            throw SQLServerCatalogErrors.missing("“\(object.displayName)”")
        }
        return try results[1].catalogRows.map { try Self.column($0, database: object.database) }
    }

    /// The columns of a schema’s tables, external tables and views, by object.
    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObjectRef: [RelationalColumnInfo]] {
        let features = await SQLServerCatalogFeatures.of(session, in: database)
        let sql = SQLServerCatalogSQL.columns(filter: "o.schema_id = SCHEMA_ID(@schema) AND o.type IN ('U', 'ET', 'V')", features: features)
        var byObject: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for row in try await session.query(sql, parameters: [SQLServerCatalogText.name("@schema", schema)], in: database).catalogRows {
            let object = RelationalObjectRef(database: database, schema: schema, name: try row.text("object_name"))
            byObject[object, default: []].append(try Self.column(row, database: database).column)
        }
        return byObject
    }

    /// A column and its facts from a row of `SQLServerCatalogSQL.columns`.
    static func column(_ row: SQLServerCatalogRow, database: String) throws -> (column: RelationalColumnInfo, facts: SQLServerColumnFacts) {
        let (type, userType) = SQLServerCatalogTypes.columnType(row)
        let graph = row.int("graph_type").flatMap(SQLServerColumnFacts.GraphColumn.init(code:))
        let generated = row.int("generated_always_type").flatMap(SQLServerColumnFacts.GeneratedAlways.init(code:))
        let isIdentity = row.bool("is_identity")
        var references: RelationalForeignKeyTarget?
        if let table = row.optional("referenced_table"), let schema = row.optional("referenced_schema"), let column = row.optional("referenced_column") {
            references = RelationalForeignKeyTarget(table: RelationalObjectRef(database: database, schema: schema, name: table), columns: [column])
        }
        var defaultExpression = row.optional("default_definition")
        if defaultExpression == nil, let bound = row.optional("bound_default_definition") { defaultExpression = boundValue(bound) }
        let column = RelationalColumnInfo(
            name: try row.text("name"), position: row.int("column_id") ?? 0, type: type, isNullable: row.bool("is_nullable"),
            defaultExpression: defaultExpression, defaultConstraintName: row.optional("default_name"), identity: isIdentity ? .always : .none,
            identitySeed: isIdentity ? row.optional("identity_seed") : nil, identityIncrement: isIdentity ? row.optional("identity_increment") : nil,
            // A graph table’s $from_id and $to_id are given on insert, and its $node_id or $edge_id is the server’s.
            computedExpression: graph == nil ? row.optional("computed_definition") : nil, isPersisted: row.bool("is_persisted"),
            isRowVersion: row.optional("system_type_name")?.lowercased() == "timestamp", isGeneratedAlways: generated != nil || graph == .id,
            isHidden: row.bool("is_hidden"), isSparse: row.bool("is_sparse"), collation: row.optional("collation_name"), comment: row.optional("comment"),
            isPrimaryKey: row.bool("in_primary_key"), references: references)
        var xmlCollection: String?
        if let name = row.optional("xml_collection") { xmlCollection = (row.optional("xml_collection_schema").map { $0 + "." } ?? "") + name }
        let ledgerView: String? = switch row.int("ledger_view_column_type") {
        case 1: "TRANSACTION_ID"
        case 2: "SEQUENCE_NUMBER"
        case 3: "OPERATION_TYPE"
        case 4: "OPERATION_TYPE_DESC"
        default: nil
        }
        let encryption = row.optional("encryption_type_desc", emptyIsNil: true)
        let facts = SQLServerColumnFacts(
            name: column.name, userType: userType, isRowGUID: row.bool("is_rowguidcol"), isFileStream: row.bool("is_filestream"),
            isColumnSet: row.bool("is_column_set"), xmlSchemaCollection: xmlCollection, isXMLDocument: row.bool("is_xml_document"),
            generatedAlways: generated, maskingFunction: row.bool("is_masked") ? row.optional("masking_function") : nil,
            encryptionType: encryption, encryptionKey: encryption == nil ? nil : row.optional("encryption_key"),
            encryptionAlgorithm: encryption == nil ? nil : row.optional("encryption_algorithm_name"), graphColumn: graph,
            identityLastValue: isIdentity ? row.optional("identity_last_value") : nil, isIdentityNotForReplication: row.bool("identity_not_for_replication"),
            boundDefault: row.optional("bound_default"), boundRule: row.optional("bound_rule"), ledgerViewColumn: ledgerView,
            userTypeSchema: userType != nil && row.bool("type_is_user_defined") ? row.optional("type_schema") ?? "sys" : nil,
            xmlSchemaCollectionSchema: xmlCollection == nil ? nil : row.optional("xml_collection_schema"))
        return (column, facts)
    }

    /// The value of a default made with CREATE DEFAULT and bound to a column: what follows AS in its text.
    static func boundValue(_ definition: String) -> String {
        guard let header = SQLServerModuleHeader(definition) else { return definition }
        var rest = definition[header.nameRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.count >= 2, rest.prefix(2).caseInsensitiveCompare("AS") == .orderedSame, rest.dropFirst(2).first?.isWhitespace ?? true {
            rest = rest.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while rest.hasSuffix(";") { rest.removeLast() }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Details

    /// The object’s columns, keys and constraints with their T-SQL, indexes with the statements that make them,
    /// triggers, the foreign keys that point at it, sizes and storage facts (`properties`), read in one batch.
    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        try await sqlServerDetails(of: object, session: session).details
    }

    /// The object’s details with everything SQL Server adds (`SQLServerTableDetails`), read in one batch. One that isn’t
    /// there throws an error like the server’s own.
    public func sqlServerDetails(of object: RelationalObjectRef, session: any RelationalSession) async throws -> SQLServerTableDetails {
        let features = await SQLServerCatalogFeatures.of(session, in: object.database)
        let sql = SQLServerCatalogSQL.details(features: features, isAzureSQLDatabase: isAzureSQLDatabase(features, session: session))
        let results = try await session.execute(sql, parameters: [SQLServerCatalogText.objectName(object)], in: object.database)
        return try SQLServerTableDetailsReader.read(results.filter(\.hasResultSet), object: object)
    }

    // MARK: Counting

    /// `COUNT_BIG(*)` of the object, cancelled as a timeout after `timeout`.
    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        let results = try await session.execute(SQLServerCatalogSQL.exactCount(object), parameters: [], in: object.database,
                                                options: RelationalExecuteOptions(timeout: timeout))
        guard let count = results.last(where: \.hasResultSet)?.catalogRows.first?.int64("row_count") else {
            throw DatabaseError.invalidReply(InvalidReplyError(field: "row_count"))
        }
        return count
    }
}
