import Foundation

/// Builds the explorer’s nodes: their ids, titles, symbols and labels.
///
/// An id is the path of its ancestors’ components and its own, joined by "/". A folder’s component is its kind
/// (“tables”); an item’s is its kind, a colon and its name (“table:dbo.Orders”), with “%”, “/”, “:” and “.” in names
/// percent-escaped so the path reads back unambiguously.
///
/// Ids are compared as Swift compares text, which takes two names that differ only in how an accent is written (`é`,
/// and `e` followed by U+0301) for one, as SQL Server’s usual collations do. Under a binary collation they’re two names,
/// so there every scalar past ASCII is escaped too, as its UTF-8 bytes, and their ids stay two. Which collation compares
/// the names under a node is its `name_collation` value (`nameCollation`): the server’s at the top, set on the roots;
/// a database’s below its node. Folders and items inherit it.
enum SQLServerExplorerNodes {
    // MARK: Ids

    /// The value that names the collation the names under a node are compared by.
    static let nameCollation = "name_collation"

    /// A name made safe for an id’s component: “%”, “/”, “:” and “.” as `%25`, `%2F`, `%3A` and `%2E`; with
    /// `binary`, every scalar past ASCII as its UTF-8 bytes too (“é” as `%C3%A9`).
    static func escape(_ name: String, binary: Bool = false) -> String {
        ScalarText.rewriting(name) { scalar in
            switch scalar {
            case "%": "%25"
            case "/": "%2F"
            case ":": "%3A"
            case ".": "%2E"
            default: binary && !scalar.isASCII ? String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined() : nil
            }
        }
    }

    /// An item’s component: its kind, then its name’s parts (schema and name) escaped and joined by "."; `binary` as
    /// `escape` takes it.
    static func component(_ kind: SQLServerExplorerKind, _ parts: String..., binary: Bool = false) -> String {
        kind.rawValue + ":" + parts.map { escape($0, binary: binary) }.joined(separator: ".")
    }

    /// Whether the names under `node` are compared scalar by scalar: its `name_collation` is binary.
    static func comparesScalars(under node: RelationalExplorerNode?) -> Bool {
        SQLServerNameRule.isBinary(node?.values[nameCollation])
    }

    /// The values a root carries: the server’s collation, which compares the names under it (empty when unknown).
    static func rootValues(collation: String?) -> [String: String] {
        guard let collation, !collation.isEmpty else { return [:] }
        return [nameCollation: collation]
    }

    static func id(_ parent: String?, _ component: String) -> String {
        guard let parent, !parent.isEmpty else { return component }
        return parent + "/" + component
    }

    // MARK: Nodes

    /// A folder under `parent` (nil for a root). It inherits its parent’s database, object and the values that say
    /// where it is (the schema it’s grouped under, the parent object’s type and name, the collation its names are
    /// compared by).
    static func folder(_ kind: SQLServerExplorerKind, under parent: RelationalExplorerNode?, title: String? = nil, symbol: String? = nil,
                       detail: String? = nil, badges: [RelationalExplorerBadge] = [], isExpandable: Bool = true, isDimmed: Bool = false,
                       values: [String: String] = [:]) -> RelationalExplorerNode {
        var inherited: [String: String] = [:]
        for key in ["schema_group", "parent_type", "availability_group", nameCollation] {
            if let value = parent?.values[key] { inherited[key] = value }
        }
        inherited.merge(values) { _, new in new }
        return RelationalExplorerNode(id: id(parent?.id, kind.rawValue), kind: kind.rawValue, title: title ?? Self.title(kind), detail: detail,
                                      symbol: symbol ?? folderSymbol(kind), badges: badges, isExpandable: isExpandable, isDimmed: isDimmed,
                                      database: parent?.database, object: parent?.object, values: inherited)
    }

    /// An item under `parent`, named by `parts` in its id, escaped by the collation its parent’s names are compared by.
    /// It inherits that collation unless `values` names another (a database’s own).
    static func item(_ kind: SQLServerExplorerKind, _ parts: [String], under parent: RelationalExplorerNode, title: String, detail: String? = nil,
                     symbol: String? = nil, badges: [RelationalExplorerBadge] = [], isExpandable: Bool = false, isDimmed: Bool = false,
                     database: String? = nil, object: RelationalObjectRef? = nil, target: RelationalDefinitionTarget? = nil,
                     values: [String: String] = [:]) -> RelationalExplorerNode {
        var inherited: [String: String] = [:]
        for key in ["schema_group", nameCollation] {
            if let value = parent.values[key] { inherited[key] = value }
        }
        inherited.merge(values) { _, new in new }
        let binary = comparesScalars(under: parent)
        let component = kind.rawValue + ":" + parts.map { escape($0, binary: binary) }.joined(separator: ".")
        return RelationalExplorerNode(id: id(parent.id, component), kind: kind.rawValue, title: title, detail: detail, symbol: symbol ?? itemSymbol(kind),
                                      badges: badges, isExpandable: isExpandable, isDimmed: isDimmed, database: database ?? parent.database,
                                      object: object, target: target, values: inherited)
    }

    // MARK: Words and symbols

    /// A folder’s title.
    static func title(_ kind: SQLServerExplorerKind) -> String {
        switch kind {
        case .databases: "Databases"
        case .systemDatabases: "System Databases"
        case .databaseSnapshots: "Database Snapshots"
        case .serverSecurity, .databaseSecurity: "Security"
        case .logins: "Logins"
        case .serverRoles: "Server Roles"
        case .credentials: "Credentials"
        case .cryptographicProviders: "Cryptographic Providers"
        case .audits: "Audits"
        case .serverAuditSpecifications: "Server Audit Specifications"
        case .serverObjects: "Server Objects"
        case .backupDevices: "Backup Devices"
        case .endpoints: "Endpoints"
        case .systemEndpoints: "System Endpoints"
        case .linkedServers: "Linked Servers"
        case .serverTriggers, .triggers: "Triggers"
        case .alwaysOn: "Always On High Availability"
        case .availabilityGroups: "Availability Groups"
        case .availabilityReplicas: "Availability Replicas"
        case .availabilityDatabases: "Availability Databases"
        case .availabilityGroupListeners: "Availability Group Listeners"
        case .management: "Management"
        case .extendedEvents: "Extended Events"
        case .eventSessions: "Sessions"
        case .serverLogs: "SQL Server Logs"
        case .resourceGovernor: "Resource Governor"
        case .resourcePools: "Resource Pools"
        case .agent: "SQL Server Agent"
        case .jobs: "Jobs"
        case .alerts: "Alerts"
        case .operators: "Operators"
        case .proxies: "Proxies"
        case .agentLogs: "Error Logs"
        case .databaseDiagrams: "Database Diagrams"
        case .tables: "Tables"
        case .systemTables: "System Tables"
        case .fileTables: "FileTables"
        case .externalTables: "External Tables"
        case .graphTables: "Graph Tables"
        case .droppedLedgerTables: "Dropped Ledger Tables"
        case .columns: "Columns"
        case .keys: "Keys"
        case .constraints: "Constraints"
        case .indexes: "Indexes"
        case .statistics: "Statistics"
        case .views: "Views"
        case .systemViews: "System Views"
        case .droppedLedgerViews: "Dropped Ledger Views"
        case .externalResources: "External Resources"
        case .externalDataSources: "External Data Sources"
        case .externalFileFormats: "External File Formats"
        case .externalLanguages: "External Languages"
        case .externalLibraries: "External Libraries"
        case .externalModels: "External Models"
        case .synonyms: "Synonyms"
        case .programmability: "Programmability"
        case .storedProcedures: "Stored Procedures"
        case .systemStoredProcedures: "System Stored Procedures"
        case .parameters: "Parameters"
        case .functions: "Functions"
        case .tableValuedFunctions: "Table-valued Functions"
        case .scalarValuedFunctions: "Scalar-valued Functions"
        case .aggregateFunctions: "Aggregate Functions"
        case .systemFunctions: "System Functions"
        case .databaseTriggers: "Database Triggers"
        case .assemblies: "Assemblies"
        case .types: "Types"
        case .systemDataTypes: "System Data Types"
        case .userDefinedDataTypes: "User-Defined Data Types"
        case .userDefinedTableTypes: "User-Defined Table Types"
        case .userDefinedTypes: "User-Defined Types"
        case .xmlSchemaCollections: "XML Schema Collections"
        case .rules: "Rules"
        case .defaults: "Defaults"
        case .planGuides: "Plan Guides"
        case .sequences: "Sequences"
        case .queryStore: "Query Store"
        case .serviceBroker: "Service Broker"
        case .messageTypes: "Message Types"
        case .systemMessageTypes: "System Message Types"
        case .contracts: "Contracts"
        case .systemContracts: "System Contracts"
        case .eventNotifications: "Event Notifications"
        case .queues: "Queues"
        case .systemQueues: "System Queues"
        case .services: "Services"
        case .systemServices: "System Services"
        case .routes: "Routes"
        case .remoteServiceBindings: "Remote Service Bindings"
        case .brokerPriorities: "Broker Priorities"
        case .storage: "Storage"
        case .fullTextCatalogs: "Full-Text Catalogs"
        case .partitionSchemes: "Partition Schemes"
        case .partitionFunctions: "Partition Functions"
        case .fullTextStoplists: "Full-Text Stoplists"
        case .searchPropertyLists: "Search Property Lists"
        case .users: "Users"
        case .roles: "Roles"
        case .databaseRoles: "Database Roles"
        case .applicationRoles: "Application Roles"
        case .schemas: "Schemas"
        case .asymmetricKeys: "Asymmetric Keys"
        case .certificates: "Certificates"
        case .symmetricKeys: "Symmetric Keys"
        case .alwaysEncryptedKeys: "Always Encrypted Keys"
        case .columnMasterKeys: "Column Master Keys"
        case .columnEncryptionKeys: "Column Encryption Keys"
        case .databaseAuditSpecifications: "Database Audit Specifications"
        case .securityPolicies: "Security Policies"
        case .databaseScopedCredentials: "Database Scoped Credentials"
        case .builtInSchemas: "Built-in Schemas"
        case .jobActivity: "Job Activity"
        default: kind.rawValue
        }
    }

    /// A folder’s symbol: a plain folder, but for the server’s top folders.
    static func folderSymbol(_ kind: SQLServerExplorerKind) -> String {
        switch kind {
        case .databases: "cylinder.split.1x2"
        case .serverSecurity, .databaseSecurity: "lock.shield"
        case .serverObjects: "server.rack"
        case .alwaysOn: "arrow.triangle.2.circlepath"
        case .management: "wrench.and.screwdriver"
        case .agent: "clock.arrow.circlepath"
        case .queryStore: "chart.bar.xaxis"
        default: "folder"
        }
    }

    /// An item’s symbol.
    static func itemSymbol(_ kind: SQLServerExplorerKind) -> String {
        switch kind {
        case .database: "cylinder"
        case .table, .userDefinedTableType: "tablecells"
        case .externalTable: "tablecells.badge.ellipsis"
        case .view: "eye"
        case .column: "circle.dashed"
        case .primaryKey: "key.fill"
        case .uniqueKey: "checkmark.seal"
        case .foreignKey: "key"
        case .checkConstraint: "checkmark.shield"
        case .defaultConstraint, .default: "equal.square"
        case .edgeConstraint: "point.3.connected.trianglepath.dotted"
        case .trigger, .databaseTrigger, .serverTrigger: "bolt"
        case .index: "list.number"
        case .statistic: "chart.bar"
        case .synonym: "arrowshape.turn.up.right"
        case .storedProcedure: "gearshape"
        case .parameter: "arrow.right.circle"
        case .returnValue: "arrow.uturn.left.circle"
        case .function: "function"
        case .assembly: "shippingbox"
        case .systemDataType, .userDefinedDataType: "t.square"
        case .userDefinedType: "cube"
        case .xmlSchemaCollection: "chevron.left.forwardslash.chevron.right"
        case .rule: "ruler"
        case .planGuide: "map"
        case .sequence: "number"
        case .queryStoreReport: "chart.bar.xaxis"
        case .messageType: "envelope"
        case .contract: "doc.text"
        case .eventNotification: "bell"
        case .queue: "tray.full"
        case .service: "antenna.radiowaves.left.and.right"
        case .route: "arrow.triangle.turn.up.right.diamond"
        case .remoteServiceBinding, .linkedServer: "link"
        case .brokerPriority: "flag"
        case .fullTextCatalog: "text.magnifyingglass"
        case .partitionScheme: "square.split.2x2"
        case .partitionFunction: "divide.square"
        case .fullTextStoplist: "text.badge.minus"
        case .searchPropertyList: "list.bullet.rectangle"
        case .user: "person"
        case .databaseRole: "person.2"
        case .applicationRole: "app.badge"
        case .schema: "square.3.layers.3d"
        case .asymmetricKey, .symmetricKey: "key.horizontal"
        case .certificate: "rosette"
        case .columnMasterKey: "key.viewfinder"
        case .columnEncryptionKey: "lock.rectangle"
        case .databaseAuditSpecification, .audit, .serverAuditSpecification: "list.clipboard"
        case .securityPolicy: "hand.raised"
        case .databaseScopedCredential, .credential: "person.badge.key"
        case .login: "person.crop.circle"
        case .serverRole: "person.2.circle"
        case .cryptographicProvider: "cpu"
        case .backupDevice: "externaldrive"
        case .endpoint: "network"
        case .availabilityGroup: "rectangle.3.group"
        case .availabilityReplica: "server.rack"
        case .availabilityDatabase: "cylinder"
        case .availabilityGroupListener: "dot.radiowaves.left.and.right"
        case .eventSession: "waveform.path.ecg"
        case .serverLog, .agentLog: "doc.text"
        case .resourcePool: "drop"
        case .workloadGroup: "person.3"
        case .job: "clock"
        case .jobActivity: "list.bullet.clipboard"
        case .alert: "exclamationmark.bubble"
        case .operator: "person.wave.2"
        case .proxy: "person.fill.checkmark"
        case .databaseDiagram: "rectangle.connected.to.line.below"
        case .externalDataSource: "externaldrive.connected.to.line.below"
        case .externalFileFormat: "doc.plaintext"
        case .externalLanguage: "chevron.left.forwardslash.chevron.right"
        case .externalLibrary: "books.vertical"
        case .externalModel: "brain"
        default: "circle"
        }
    }

    /// A column’s symbol, from its type’s category.
    static func symbol(_ category: RelationalValueCategory) -> String {
        switch category {
        case .boolean: "checkmark.square"
        case .integer, .decimal, .floatingPoint, .money, .bitString: "number"
        case .text: "textformat"
        case .binary: "doc"
        case .json: "curlybraces"
        case .xml: "chevron.left.forwardslash.chevron.right"
        case .uuid: "barcode"
        case .date: "calendar"
        case .time: "clock"
        case .timestamp, .timestampWithTimeZone: "calendar.badge.clock"
        case .interval: "timer"
        case .spatial, .geometric: "globe"
        case .hierarchy: "list.bullet.indent"
        case .vector: "arrow.up.right"
        default: "circle.dashed"
        }
    }

    /// A count for a folder’s or table’s detail: “1 row”, “12,345 rows”.
    static func rows(_ count: Int64) -> String? {
        guard count >= 0 else { return nil }
        return count.formatted(.number.grouping(.automatic)) + (count == 1 ? " row" : " rows")
    }

    /// The badges an object’s traits give it.
    static func badges(_ traits: RelationalObjectTraits, ledgerKind: Int? = nil, isDropped: Bool = false) -> [RelationalExplorerBadge] {
        var badges: [RelationalExplorerBadge] = []
        if isDropped { badges.append(RelationalExplorerBadge("Dropped", style: .warning)) }
        if ledgerKind == 2 { badges.append(RelationalExplorerBadge("Updatable ledger", style: .info)) }
        if ledgerKind == 3 { badges.append(RelationalExplorerBadge("Append-only ledger", style: .info)) }
        if traits.contains(.temporal) { badges.append(RelationalExplorerBadge("System-versioned", style: .info)) }
        if traits.contains(.historyTable) { badges.append(RelationalExplorerBadge("History", style: .neutral)) }
        if traits.contains(.memoryOptimized) { badges.append(RelationalExplorerBadge("Memory-optimized", style: .info)) }
        if traits.contains(.graphNode) { badges.append(RelationalExplorerBadge("Node", style: .info)) }
        if traits.contains(.graphEdge) { badges.append(RelationalExplorerBadge("Edge", style: .info)) }
        if traits.contains(.fileTable) { badges.append(RelationalExplorerBadge("FileTable", style: .info)) }
        if traits.contains(.external) { badges.append(RelationalExplorerBadge("External", style: .info)) }
        if traits.contains(.partitioned) { badges.append(RelationalExplorerBadge("Partitioned", style: .neutral)) }
        if traits.contains(.encryptedModule) { badges.append(RelationalExplorerBadge("Encrypted", style: .neutral)) }
        return badges
    }

    /// A column’s detail as the tree shows it: “PK, FK, nvarchar(50), not null”, “Computed, int, null”,
    /// “dbo.Phone(nvarchar(20)), null”.
    static func columnDetail(_ column: RelationalColumnInfo, facts: SQLServerColumnFacts, isForeignKey: Bool, isView: Bool) -> String {
        var parts: [String] = []
        let keys = [column.isPrimaryKey ? "PK" : nil, isForeignKey ? "FK" : nil].compactMap { $0 }
        if !keys.isEmpty { parts.append(keys.joined(separator: ", ")) }
        if facts.isColumnSet { parts.append("Column Set") }
        if column.computedExpression != nil && !isView { parts.append("Computed") }
        if let userType = facts.userType {
            parts.append(userType + "(" + column.type.name + ")")
        } else if let collection = facts.xmlSchemaCollection {
            parts.append("xml(" + (facts.isXMLDocument ? "DOCUMENT " : "CONTENT ") + collection + ")")
        } else {
            parts.append(column.type.name)
        }
        parts.append(column.isNullable ? "null" : "not null")
        return parts.joined(separator: ", ")
    }

    /// An index’s detail: “Clustered”, “Unique, Non-Clustered”, “Non-Clustered Columnstore”, “Primary XML”…
    static func indexDetail(type: Int, isUnique: Bool, xmlType: Int?) -> String {
        switch type {
        case 1: return isUnique ? "Unique, Clustered" : "Clustered"
        case 2: return isUnique ? "Unique, Non-Clustered" : "Non-Unique, Non-Clustered"
        case 3: return xmlType == nil || xmlType == 0 ? "Primary XML" : xmlType == 2 ? "Selective XML" : "Secondary XML"
        case 4: return "Spatial"
        case 5: return "Clustered Columnstore"
        case 6: return "Non-Clustered Columnstore"
        case 7: return isUnique ? "Unique, Hash" : "Non-Unique, Hash"
        case 8: return "Vector"
        case 9: return "JSON"
        default: return "Heap"
        }
    }
}
