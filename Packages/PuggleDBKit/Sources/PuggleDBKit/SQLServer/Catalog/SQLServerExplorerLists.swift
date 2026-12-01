import Foundation

/// A folder whose children are the rows of one query, each row naming a node: `name`, and optionally `schema_name`,
/// `detail`, `disabled` (dims the node and badges it), `badge` (a warning badge’s text) and `id`.
struct SQLServerExplorerList: Sendable {
    /// Where the query runs.
    enum Place: Sendable {
        /// master: server-level objects.
        case master
        /// msdb: SQL Server Agent.
        case msdb
        /// The folder’s database.
        case database
    }

    var item: SQLServerExplorerKind
    /// What the folder lists, for an error’s sentence: “the credentials”.
    var what: String
    /// SELECT … FROM …, without WHERE or ORDER BY.
    var select: String
    var conditions: [String] = []
    var order: String
    var place: Place = .database
    /// Columns a filter compares: the name, and for schema-scoped objects the schema’s name.
    var nameColumn: String
    var schemaColumn: String? = nil
    var ownerColumn: String? = nil
    var createdColumn: String? = nil
    /// Its nodes can be written out or acted on by name (`target` is `.other(kind: item, …)`).
    var scriptable = false
    var expandable = false
}

extension SQLServerExplorerTree {
    // MARK: Running queries

    /// A folder query’s rows, an error said with what was being listed.
    func rows(_ what: String, _ sql: String, _ parameters: [RelationalParameter] = [], in database: String, _ context: SQLServerExplorerContext) async throws
        -> [SQLServerCatalogRow] {
        do {
            return try await context.session.query(sql, parameters: parameters, in: database).catalogRows
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SQLServerCatalogErrors.listing(what, error)
        }
    }

    /// A folder batch’s result sets, an error said with what was being listed.
    func results(_ what: String, _ sql: String, _ parameters: [RelationalParameter] = [], in database: String, count: Int,
                 _ context: SQLServerExplorerContext) async throws -> [[SQLServerCatalogRow]] {
        let sets: [RelationalResult]
        do {
            sets = try await context.session.execute(sql, parameters: parameters, in: database).filter(\.hasResultSet)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw SQLServerCatalogErrors.listing(what, error)
        }
        guard sets.count >= count else { throw DatabaseError.invalidReply(InvalidReplyError(field: what)) }
        return sets.map(\.catalogRows)
    }

    /// The database a node’s queries run in.
    func database(of node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> String {
        node.database ?? context.session.defaultDatabase
    }

    // MARK: Filters

    /// The conditions a filter adds to a folder’s query, its values added to `parameters`: the name compared as the
    /// filter says (LIKE with `\` escaping for the partial matches), and the schema, owner, creation dates and flags
    /// for the columns the folder has (nil for those it doesn’t).
    static func conditions(_ filter: SQLServerExplorerFilter?, name: String, schema: String? = nil, owner: String? = nil, created: String? = nil,
                           memoryOptimized: String? = nil, nativelyCompiled: String? = nil, inPrimaryKey: String? = nil,
                           parameters: inout [RelationalParameter]) -> [String] {
        guard let filter else { return [] }
        var conditions: [String] = []
        if !filter.name.isEmpty {
            let escaped = SQLServerCatalogText.likeEscaped(filter.name)
            switch filter.nameMatch {
            case .contains:
                conditions.append("\(name) LIKE @filter_name ESCAPE N'\\'")
                parameters.append(SQLServerCatalogText.text("@filter_name", "%" + escaped + "%"))
            case .startsWith:
                conditions.append("\(name) LIKE @filter_name ESCAPE N'\\'")
                parameters.append(SQLServerCatalogText.text("@filter_name", escaped + "%"))
            case .doesNotContain:
                conditions.append("\(name) NOT LIKE @filter_name ESCAPE N'\\'")
                parameters.append(SQLServerCatalogText.text("@filter_name", "%" + escaped + "%"))
            case .equals:
                conditions.append("\(name) = @filter_name")
                parameters.append(SQLServerCatalogText.text("@filter_name", filter.name))
            case .doesNotEqual:
                conditions.append("\(name) <> @filter_name")
                parameters.append(SQLServerCatalogText.text("@filter_name", filter.name))
            }
        }
        if let schemaName = filter.schema, let schema {
            conditions.append("\(schema) = @filter_schema")
            parameters.append(SQLServerCatalogText.name("@filter_schema", schemaName))
        }
        if let ownerName = filter.owner, let owner {
            conditions.append("\(owner) = @filter_owner")
            parameters.append(SQLServerCatalogText.name("@filter_owner", ownerName))
        }
        if let after = filter.createdAfter, let created {
            conditions.append("\(created) >= CONVERT(datetime2, @filter_after, 126)")
            parameters.append(SQLServerCatalogText.text("@filter_after", isoText(after)))
        }
        if let before = filter.createdBefore, let created {
            conditions.append("\(created) < CONVERT(datetime2, @filter_before, 126)")
            parameters.append(SQLServerCatalogText.text("@filter_before", isoText(before)))
        }
        if let wanted = filter.isMemoryOptimized, let memoryOptimized { conditions.append("ISNULL(\(memoryOptimized), 0) = \(wanted ? 1 : 0)") }
        if let wanted = filter.isNativelyCompiled, let nativelyCompiled { conditions.append("ISNULL(\(nativelyCompiled), 0) = \(wanted ? 1 : 0)") }
        if let wanted = filter.inPrimaryKey, let inPrimaryKey { conditions.append("\(inPrimaryKey) = \(wanted ? 1 : 0)") }
        return conditions
    }

    /// A moment as ISO 8601 text in the server’s clock’s terms (UTC, which `create_date` is close enough to for a
    /// filter): `2026-11-29T14:05:00`.
    static func isoText(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d", parts.year ?? 2000, parts.month ?? 1, parts.day ?? 1, parts.hour ?? 0, parts.minute ?? 0,
                      parts.second ?? 0)
    }

    // MARK: Lists

    /// The children of a folder that’s one query’s rows.
    func run(_ list: SQLServerExplorerList, under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = list.conditions
        if let schemaColumn = list.schemaColumn, let group = node.values["schema_group"] {
            conditions.append("\(schemaColumn) = @schema_group")
            parameters.append(SQLServerCatalogText.name("@schema_group", group))
        }
        conditions += Self.conditions(filter, name: list.nameColumn, schema: list.schemaColumn, owner: list.ownerColumn, created: list.createdColumn,
                                      parameters: &parameters)
        let sql = list.select + (conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")) + " ORDER BY " + list.order
        let isServerLevel = list.place != .database
        let database = switch list.place {
        case .master: context.master
        case .msdb: "msdb"
        case .database: self.database(of: node, context)
        }
        return try await rows(list.what, sql, parameters, in: database, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let schema = row.optional("schema_name")
            let isDisabled = row.bool("disabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if let badge = row.optional("badge") { badges.append(RelationalExplorerBadge(badge, style: .warning)) }
            var values = ["name": name]
            if let schema { values["schema"] = schema }
            if let id = row.optional("id") { values["id"] = id }
            let target: RelationalDefinitionTarget? = list.scriptable
                ? .other(kind: list.item.rawValue, database: isServerLevel ? nil : database, schema: schema, name: name, parent: nil) : nil
            return SQLServerExplorerNodes.item(list.item, schema.map { [$0, name] } ?? [name], under: node, title: schema.map { $0 + "." + name } ?? name,
                                               detail: row.optional("detail", emptyIsNil: true), badges: badges, isExpandable: list.expandable,
                                               isDimmed: isDisabled, database: isServerLevel ? nil : database, target: target, values: values)
        }
    }

    /// The query behind each folder that’s a plain list, for this server; nil for folders built otherwise.
    static func list(for folder: SQLServerExplorerKind, node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> SQLServerExplorerList? {
        let showsSystem = context.showsSystem
        let brokerSystem = "(x.name = N'DEFAULT' OR x.name LIKE N'http://schemas.microsoft.com/SQL/%')"
        switch folder {
        // Server level.
        case .serverRoles:
            return SQLServerExplorerList(item: .serverRole, what: "the server roles",
                                         select: "SELECT p.principal_id AS id, p.name, CASE WHEN p.is_fixed_role = 1 THEN N'Fixed role' END AS detail FROM sys.server_principals AS p",
                                         conditions: ["p.type = 'R'"], order: "p.name", place: .master, nameColumn: "p.name", scriptable: true)
        case .credentials:
            return SQLServerExplorerList(item: .credential, what: "the credentials",
                                         select: "SELECT c.credential_id AS id, c.name, c.credential_identity AS detail FROM sys.credentials AS c",
                                         order: "c.name", place: .master, nameColumn: "c.name", scriptable: true)
        case .cryptographicProviders:
            return SQLServerExplorerList(item: .cryptographicProvider, what: "the cryptographic providers",
                                         select: "SELECT cp.provider_id AS id, cp.name, CAST(CASE WHEN cp.is_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.cryptographic_providers AS cp",
                                         order: "cp.name", place: .master, nameColumn: "cp.name")
        case .audits:
            return SQLServerExplorerList(item: .audit, what: "the audits",
                                         select: "SELECT a.audit_id AS id, a.name, a.type_desc AS detail, CAST(CASE WHEN a.is_state_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.server_audits AS a",
                                         order: "a.name", place: .master, nameColumn: "a.name", scriptable: true)
        case .serverAuditSpecifications:
            return SQLServerExplorerList(item: .serverAuditSpecification, what: "the server audit specifications",
                                         select: "SELECT s.server_specification_id AS id, s.name, CAST(CASE WHEN s.is_state_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.server_audit_specifications AS s",
                                         order: "s.name", place: .master, nameColumn: "s.name", scriptable: true)
        case .backupDevices:
            return SQLServerExplorerList(item: .backupDevice, what: "the backup devices",
                                         select: "SELECT d.name, d.physical_name AS detail FROM sys.backup_devices AS d", order: "d.name", place: .master,
                                         nameColumn: "d.name", scriptable: true)
        case .systemEndpoints, .endpoints:
            let condition = folder == .systemEndpoints ? "e.endpoint_id < 65536" : "e.endpoint_id >= 65536"
            return SQLServerExplorerList(item: .endpoint, what: "the endpoints",
                                         select: """
                                             SELECT e.endpoint_id AS id, e.name, e.protocol_desc + N', ' + e.type_desc AS detail, \
                                             CAST(CASE WHEN e.state_desc <> N'STARTED' THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.endpoints AS e
                                             """,
                                         conditions: [condition], order: "e.name", place: .master, nameColumn: "e.name", scriptable: folder == .endpoints)
        case .linkedServers:
            return SQLServerExplorerList(item: .linkedServer, what: "the linked servers",
                                         select: "SELECT s.server_id AS id, s.name, COALESCE(s.data_source, s.product) AS detail FROM sys.servers AS s",
                                         conditions: ["s.server_id <> 0", "s.is_linked = 1"], order: "s.name", place: .master, nameColumn: "s.name", scriptable: true)
        case .serverTriggers:
            return SQLServerExplorerList(item: .serverTrigger, what: "the server triggers",
                                         select: "SELECT t.object_id AS id, t.name, t.type_desc AS detail, t.is_disabled AS disabled FROM sys.server_triggers AS t",
                                         conditions: ["t.parent_class = 100"], order: "t.name", place: .master, nameColumn: "t.name", scriptable: true)
        case .resourcePools:
            return SQLServerExplorerList(item: .resourcePool, what: "the resource pools",
                                         select: "SELECT p.pool_id AS id, p.name FROM sys.resource_governor_resource_pools AS p", order: "p.pool_id",
                                         place: .master, nameColumn: "p.name", expandable: true)
        case .alerts:
            return SQLServerExplorerList(item: .alert, what: "SQL Server Agent’s alerts",
                                         select: """
                                             SELECT a.id, a.name, CAST(CASE WHEN a.enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled, \
                                             CASE WHEN a.message_id <> 0 THEN N'Error ' + CAST(a.message_id AS nvarchar(20)) \
                                             WHEN a.severity <> 0 THEN N'Severity ' + CAST(a.severity AS nvarchar(20)) END AS detail FROM msdb.dbo.sysalerts AS a
                                             """,
                                         order: "a.name", place: .msdb, nameColumn: "a.name", scriptable: true)
        case .operators:
            return SQLServerExplorerList(item: .operator, what: "SQL Server Agent’s operators",
                                         select: "SELECT o.id, o.name, o.email_address AS detail, CAST(CASE WHEN o.enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM msdb.dbo.sysoperators AS o",
                                         order: "o.name", place: .msdb, nameColumn: "o.name", scriptable: true)
        case .proxies:
            return SQLServerExplorerList(item: .proxy, what: "SQL Server Agent’s proxies",
                                         select: "SELECT p.proxy_id AS id, p.name, p.description AS detail, CAST(CASE WHEN p.enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM msdb.dbo.sysproxies AS p",
                                         order: "p.name", place: .msdb, nameColumn: "p.name", scriptable: true)

        // Database level.
        case .externalDataSources:
            return SQLServerExplorerList(item: .externalDataSource, what: "the external data sources",
                                         select: "SELECT ds.data_source_id AS id, ds.name, ds.location AS detail FROM sys.external_data_sources AS ds",
                                         order: "ds.name", nameColumn: "ds.name", scriptable: true)
        case .externalFileFormats:
            return SQLServerExplorerList(item: .externalFileFormat, what: "the external file formats",
                                         select: "SELECT ff.file_format_id AS id, ff.name, ff.format_type AS detail FROM sys.external_file_formats AS ff",
                                         order: "ff.name", nameColumn: "ff.name", scriptable: true)
        case .externalLanguages where context.features.externalLanguages:
            return SQLServerExplorerList(item: .externalLanguage, what: "the external languages",
                                         select: "SELECT el.external_language_id AS id, el.language AS name FROM sys.external_languages AS el",
                                         order: "el.language", nameColumn: "el.language", scriptable: true)
        case .externalLibraries where context.features.externalLibraries:
            return SQLServerExplorerList(item: .externalLibrary, what: "the external libraries",
                                         select: "SELECT el.external_library_id AS id, el.name, el.language AS detail FROM sys.external_libraries AS el",
                                         order: "el.name", nameColumn: "el.name", scriptable: true)
        case .externalModels where context.features.externalModels:
            return SQLServerExplorerList(item: .externalModel, what: "the external models", select: "SELECT em.name FROM sys.external_models AS em",
                                         order: "em.name", nameColumn: "em.name", scriptable: true)
        case .databaseTriggers:
            return SQLServerExplorerList(item: .databaseTrigger, what: "the database triggers",
                                         select: "SELECT t.object_id AS id, t.name, t.type_desc AS detail, t.is_disabled AS disabled FROM sys.triggers AS t",
                                         conditions: ["t.parent_class = 0"], order: "t.name", nameColumn: "t.name", createdColumn: "t.create_date", scriptable: true)
        case .assemblies:
            return SQLServerExplorerList(item: .assembly, what: "the assemblies",
                                         select: "SELECT a.assembly_id AS id, a.name, a.permission_set_desc AS detail FROM sys.assemblies AS a",
                                         conditions: showsSystem ? [] : ["a.is_user_defined = 1"], order: "a.name", nameColumn: "a.name",
                                         ownerColumn: "USER_NAME(a.principal_id)", createdColumn: "a.create_date", scriptable: true)
        case .userDefinedTypes:
            return SQLServerExplorerList(item: .userDefinedType, what: "the user-defined types",
                                         select: "SELECT at.user_type_id AS id, SCHEMA_NAME(at.schema_id) AS schema_name, at.name, at.assembly_class AS detail FROM sys.assembly_types AS at",
                                         conditions: ["at.is_user_defined = 1"], order: "SCHEMA_NAME(at.schema_id), at.name", nameColumn: "at.name",
                                         schemaColumn: "SCHEMA_NAME(at.schema_id)", scriptable: true)
        case .xmlSchemaCollections:
            return SQLServerExplorerList(item: .xmlSchemaCollection, what: "the XML schema collections",
                                         select: "SELECT x.xml_collection_id AS id, SCHEMA_NAME(x.schema_id) AS schema_name, x.name FROM sys.xml_schema_collections AS x",
                                         conditions: ["x.schema_id <> 4"], order: "SCHEMA_NAME(x.schema_id), x.name", nameColumn: "x.name",
                                         schemaColumn: "SCHEMA_NAME(x.schema_id)", scriptable: true)
        case .rules, .defaults:
            return SQLServerExplorerList(item: folder == .rules ? .rule : .default, what: folder == .rules ? "the rules" : "the defaults",
                                         select: "SELECT o.object_id AS id, SCHEMA_NAME(o.schema_id) AS schema_name, o.name FROM sys.objects AS o",
                                         conditions: ["o.type = '\(folder == .rules ? "R" : "D")'", "o.parent_object_id = 0"], order: "SCHEMA_NAME(o.schema_id), o.name",
                                         nameColumn: "o.name", schemaColumn: "SCHEMA_NAME(o.schema_id)", createdColumn: "o.create_date", scriptable: true)
        case .planGuides:
            return SQLServerExplorerList(item: .planGuide, what: "the plan guides",
                                         select: "SELECT pg.plan_guide_id AS id, pg.name, pg.scope_type_desc AS detail, pg.is_disabled AS disabled FROM sys.plan_guides AS pg",
                                         order: "pg.name", nameColumn: "pg.name", createdColumn: "pg.create_date", scriptable: true)
        case .messageTypes, .systemMessageTypes:
            return SQLServerExplorerList(item: .messageType, what: "the message types",
                                         select: "SELECT x.message_type_id AS id, x.name, x.validation_desc AS detail FROM sys.service_message_types AS x",
                                         conditions: [folder == .systemMessageTypes ? brokerSystem : "NOT " + brokerSystem], order: "x.name", nameColumn: "x.name",
                                         scriptable: folder == .messageTypes)
        case .contracts, .systemContracts:
            return SQLServerExplorerList(item: .contract, what: "the contracts",
                                         select: "SELECT x.service_contract_id AS id, x.name FROM sys.service_contracts AS x",
                                         conditions: [folder == .systemContracts ? brokerSystem : "NOT " + brokerSystem], order: "x.name", nameColumn: "x.name",
                                         scriptable: folder == .contracts)
        case .eventNotifications:
            return SQLServerExplorerList(item: .eventNotification, what: "the event notifications",
                                         select: "SELECT en.object_id AS id, en.name FROM sys.event_notifications AS en", conditions: ["en.parent_class = 0"],
                                         order: "en.name", nameColumn: "en.name", scriptable: true)
        case .queues, .systemQueues:
            return SQLServerExplorerList(item: .queue, what: "the queues",
                                         select: """
                                             SELECT q.object_id AS id, SCHEMA_NAME(q.schema_id) AS schema_name, q.name, \
                                             CAST(CASE WHEN q.is_receive_enabled = 0 OR q.is_enqueue_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.service_queues AS q
                                             """,
                                         conditions: [folder == .systemQueues ? "q.is_ms_shipped = 1" : "q.is_ms_shipped = 0"], order: "SCHEMA_NAME(q.schema_id), q.name",
                                         nameColumn: "q.name", schemaColumn: "SCHEMA_NAME(q.schema_id)", createdColumn: "q.create_date", scriptable: folder == .queues)
        case .services, .systemServices:
            let system = "x.name LIKE N'http://schemas.microsoft.com/SQL/%'"
            return SQLServerExplorerList(item: .service, what: "the services", select: "SELECT x.service_id AS id, x.name FROM sys.services AS x",
                                         conditions: [folder == .systemServices ? system : "NOT " + system], order: "x.name", nameColumn: "x.name",
                                         scriptable: folder == .services)
        case .routes:
            return SQLServerExplorerList(item: .route, what: "the routes", select: "SELECT r.route_id AS id, r.name, r.address AS detail FROM sys.routes AS r",
                                         order: "r.name", nameColumn: "r.name", scriptable: true)
        case .remoteServiceBindings:
            return SQLServerExplorerList(item: .remoteServiceBinding, what: "the remote service bindings",
                                         select: "SELECT b.remote_service_binding_id AS id, b.name, b.remote_service_name AS detail FROM sys.remote_service_bindings AS b",
                                         order: "b.name", nameColumn: "b.name", scriptable: true)
        case .brokerPriorities:
            return SQLServerExplorerList(item: .brokerPriority, what: "the broker priorities",
                                         select: "SELECT p.priority_id AS id, p.name, N'Priority ' + CAST(p.priority AS nvarchar(10)) AS detail FROM sys.conversation_priorities AS p",
                                         order: "p.name", nameColumn: "p.name", scriptable: true)
        case .fullTextCatalogs:
            return SQLServerExplorerList(item: .fullTextCatalog, what: "the full-text catalogs",
                                         select: "SELECT c.fulltext_catalog_id AS id, c.name, CASE WHEN c.is_default = 1 THEN N'Default' END AS detail FROM sys.fulltext_catalogs AS c",
                                         order: "c.name", nameColumn: "c.name", scriptable: true)
        case .partitionSchemes:
            return SQLServerExplorerList(item: .partitionScheme, what: "the partition schemes",
                                         select: "SELECT ps.data_space_id AS id, ps.name, pf.name AS detail FROM sys.partition_schemes AS ps JOIN sys.partition_functions AS pf ON pf.function_id = ps.function_id",
                                         order: "ps.name", nameColumn: "ps.name", scriptable: true)
        case .partitionFunctions:
            return SQLServerExplorerList(item: .partitionFunction, what: "the partition functions",
                                         select: """
                                             SELECT pf.function_id AS id, pf.name, CASE WHEN pf.boundary_value_on_right = 1 THEN N'Range right' ELSE N'Range left' END \
                                             + N', ' + CAST(pf.fanout AS nvarchar(10)) + N' partitions' AS detail FROM sys.partition_functions AS pf
                                             """,
                                         order: "pf.name", nameColumn: "pf.name", createdColumn: "pf.create_date", scriptable: true)
        case .fullTextStoplists:
            return SQLServerExplorerList(item: .fullTextStoplist, what: "the full-text stoplists",
                                         select: "SELECT s.stoplist_id AS id, s.name FROM sys.fulltext_stoplists AS s", order: "s.name", nameColumn: "s.name",
                                         createdColumn: "s.create_date", scriptable: true)
        case .searchPropertyLists:
            return SQLServerExplorerList(item: .searchPropertyList, what: "the search property lists",
                                         select: "SELECT l.property_list_id AS id, l.name FROM sys.registered_search_property_lists AS l", order: "l.name",
                                         nameColumn: "l.name", createdColumn: "l.create_date", scriptable: true)
        case .databaseRoles:
            return SQLServerExplorerList(item: .databaseRole, what: "the database roles",
                                         select: """
                                             SELECT p.principal_id AS id, p.name, CASE WHEN p.principal_id = 0 OR p.principal_id BETWEEN 16384 AND 16399 \
                                             THEN N'Fixed role' END AS detail FROM sys.database_principals AS p
                                             """,
                                         conditions: ["p.type = 'R'"], order: "p.name", nameColumn: "p.name", ownerColumn: "USER_NAME(p.owning_principal_id)",
                                         createdColumn: "p.create_date", scriptable: true)
        case .applicationRoles:
            return SQLServerExplorerList(item: .applicationRole, what: "the application roles",
                                         select: "SELECT p.principal_id AS id, p.name, p.default_schema_name AS detail FROM sys.database_principals AS p",
                                         conditions: ["p.type = 'A'"], order: "p.name", nameColumn: "p.name", createdColumn: "p.create_date", scriptable: true)
        case .asymmetricKeys:
            return SQLServerExplorerList(item: .asymmetricKey, what: "the asymmetric keys",
                                         select: "SELECT k.asymmetric_key_id AS id, k.name, k.algorithm_desc AS detail FROM sys.asymmetric_keys AS k",
                                         order: "k.name", nameColumn: "k.name", ownerColumn: "USER_NAME(k.principal_id)", scriptable: true)
        case .certificates:
            return SQLServerExplorerList(item: .certificate, what: "the certificates",
                                         select: """
                                             SELECT c.certificate_id AS id, c.name, c.subject AS detail, \
                                             CASE WHEN c.expiry_date < SYSUTCDATETIME() THEN N'Expired' END AS badge FROM sys.certificates AS c
                                             """,
                                         order: "c.name", nameColumn: "c.name", ownerColumn: "USER_NAME(c.principal_id)", scriptable: true)
        case .symmetricKeys:
            return SQLServerExplorerList(item: .symmetricKey, what: "the symmetric keys",
                                         select: "SELECT k.symmetric_key_id AS id, k.name, k.algorithm_desc AS detail FROM sys.symmetric_keys AS k",
                                         conditions: ["k.symmetric_key_id <> 101"], order: "k.name", nameColumn: "k.name", ownerColumn: "USER_NAME(k.principal_id)",
                                         createdColumn: "k.create_date", scriptable: true)
        case .columnMasterKeys:
            return SQLServerExplorerList(item: .columnMasterKey, what: "the column master keys",
                                         select: "SELECT k.column_master_key_id AS id, k.name, k.key_store_provider_name AS detail FROM sys.column_master_keys AS k",
                                         order: "k.name", nameColumn: "k.name", createdColumn: "k.create_date", scriptable: true)
        case .columnEncryptionKeys:
            return SQLServerExplorerList(item: .columnEncryptionKey, what: "the column encryption keys",
                                         select: "SELECT k.column_encryption_key_id AS id, k.name FROM sys.column_encryption_keys AS k", order: "k.name",
                                         nameColumn: "k.name", createdColumn: "k.create_date", scriptable: true)
        case .databaseAuditSpecifications:
            return SQLServerExplorerList(item: .databaseAuditSpecification, what: "the database audit specifications",
                                         select: "SELECT s.database_specification_id AS id, s.name, CAST(CASE WHEN s.is_state_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.database_audit_specifications AS s",
                                         order: "s.name", nameColumn: "s.name", createdColumn: "s.create_date", scriptable: true)
        case .securityPolicies:
            return SQLServerExplorerList(item: .securityPolicy, what: "the security policies",
                                         select: """
                                             SELECT p.object_id AS id, SCHEMA_NAME(p.schema_id) AS schema_name, p.name, \
                                             CAST(CASE WHEN p.is_enabled = 0 THEN 1 ELSE 0 END AS bit) AS disabled FROM sys.security_policies AS p
                                             """,
                                         order: "SCHEMA_NAME(p.schema_id), p.name", nameColumn: "p.name", schemaColumn: "SCHEMA_NAME(p.schema_id)",
                                         createdColumn: "p.create_date", scriptable: true)
        case .databaseScopedCredentials:
            return SQLServerExplorerList(item: .databaseScopedCredential, what: "the database scoped credentials",
                                         select: "SELECT c.credential_id AS id, c.name, c.credential_identity AS detail FROM sys.database_scoped_credentials AS c",
                                         order: "c.name", nameColumn: "c.name", createdColumn: "c.create_date", scriptable: true)
        default:
            return nil
        }
    }
}
