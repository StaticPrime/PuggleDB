import Foundation

/// Every kind of node in SQL Server’s explorer tree. A node’s `kind` is one of these raw values, which pick its menu;
/// `RelationalDefinitionTarget.other` uses the same words for the objects it names (`.other(kind: "login", …)`).
/// The shared menus rely on "database", "schema", "table", "view" and "column".
public enum SQLServerExplorerKind: String, Hashable, Sendable, Codable, CaseIterable {
    // MARK: Server: folders

    case databases, systemDatabases, databaseSnapshots
    /// The server’s Security folder.
    case serverSecurity
    case logins, serverRoles, credentials, cryptographicProviders, audits, serverAuditSpecifications
    case serverObjects, backupDevices, endpoints, systemEndpoints, linkedServers, serverTriggers
    /// Always On High Availability.
    case alwaysOn
    case availabilityGroups, availabilityReplicas, availabilityDatabases, availabilityGroupListeners
    case management
    /// Extended Events, and its Sessions folder (server-wide, or a database’s on Azure SQL Database).
    case extendedEvents, eventSessions
    /// SQL Server Logs.
    case serverLogs
    case resourceGovernor, resourcePools
    /// SQL Server Agent.
    case agent
    case jobs, alerts, operators, proxies
    /// SQL Server Agent’s own logs.
    case agentLogs

    // MARK: Server: items

    case database, login, serverRole, credential, cryptographicProvider, audit, serverAuditSpecification
    case backupDevice, endpoint, linkedServer, serverTrigger
    case availabilityGroup, availabilityReplica, availabilityDatabase, availabilityGroupListener
    case eventSession, serverLog, resourcePool, workloadGroup
    case job
    /// The list of jobs with what each is doing now, opened rather than expanded.
    case jobActivity
    case alert, `operator`, proxy, agentLog

    // MARK: Database: folders

    case databaseDiagrams
    case tables, systemTables, fileTables, externalTables, graphTables, droppedLedgerTables
    /// A table’s or view’s folders.
    case columns, keys, constraints, triggers, indexes, statistics
    case views, systemViews, droppedLedgerViews
    case externalResources, externalDataSources, externalFileFormats, externalLanguages, externalLibraries, externalModels
    case synonyms
    case programmability, storedProcedures, systemStoredProcedures
    /// A procedure’s or function’s parameters.
    case parameters
    case functions, tableValuedFunctions, scalarValuedFunctions, aggregateFunctions, systemFunctions
    case databaseTriggers, assemblies
    case types, systemDataTypes, systemDataTypeCategory, userDefinedDataTypes, userDefinedTableTypes, userDefinedTypes, xmlSchemaCollections
    case rules, defaults, planGuides, sequences
    case queryStore
    case serviceBroker, messageTypes, systemMessageTypes, contracts, systemContracts, eventNotifications, queues, systemQueues
    case services, systemServices, routes, remoteServiceBindings, brokerPriorities
    case storage, fullTextCatalogs, partitionSchemes, partitionFunctions, fullTextStoplists, searchPropertyLists
    /// A database’s Security folder.
    case databaseSecurity
    case users, roles, databaseRoles, applicationRoles, schemas, asymmetricKeys, certificates, symmetricKeys
    case alwaysEncryptedKeys, columnMasterKeys, columnEncryptionKeys, databaseAuditSpecifications, securityPolicies, databaseScopedCredentials
    /// The fixed database roles’ schemas and the system’s, when objects are grouped by schema.
    case builtInSchemas

    // MARK: Database: items

    case databaseDiagram
    /// A table of any kind (temporal, history, ledger, graph, memory-optimized, FileTable…); its `values["traits"]`
    /// says which.
    case table
    case externalTable
    case column
    case primaryKey, uniqueKey, foreignKey, checkConstraint, defaultConstraint, edgeConstraint
    /// A DML trigger on a table or view.
    case trigger
    case index
    case statistic
    case view
    case externalDataSource, externalFileFormat, externalLanguage, externalLibrary, externalModel
    case synonym
    case storedProcedure
    case parameter
    /// A procedure’s or function’s return value, the last row of its Parameters folder.
    case returnValue
    /// A function of any kind; its `values["type"]` is its `sys.objects.type` (FN, IF, TF, FS, FT, AF).
    case function
    case databaseTrigger, assembly
    case systemDataType, userDefinedDataType, userDefinedTableType, userDefinedType, xmlSchemaCollection
    case rule, `default`, planGuide, sequence
    /// One of Query Store’s reports, opened rather than expanded.
    case queryStoreReport
    case messageType, contract, eventNotification, queue, service, route, remoteServiceBinding, brokerPriority
    case fullTextCatalog, partitionScheme, partitionFunction, fullTextStoplist, searchPropertyList
    case user, databaseRole, applicationRole
    /// A schema: in the Security folder, or holding its objects’ folders when objects are grouped by schema.
    case schema
    case asymmetricKey, certificate, symmetricKey, columnMasterKey, columnEncryptionKey, databaseAuditSpecification, securityPolicy
    case databaseScopedCredential

    /// Whether nodes of this kind hold other nodes by kind alone (folders), rather than standing for something.
    public var isFolder: Bool {
        switch self {
        case .databases, .systemDatabases, .databaseSnapshots, .serverSecurity, .logins, .serverRoles, .credentials, .cryptographicProviders, .audits,
             .serverAuditSpecifications, .serverObjects, .backupDevices, .endpoints, .systemEndpoints, .linkedServers, .serverTriggers, .alwaysOn,
             .availabilityGroups, .availabilityReplicas, .availabilityDatabases, .availabilityGroupListeners, .management, .extendedEvents,
             .eventSessions, .serverLogs, .resourceGovernor, .resourcePools, .agent, .jobs, .alerts, .operators, .proxies, .agentLogs,
             .databaseDiagrams, .tables, .systemTables, .fileTables, .externalTables, .graphTables, .droppedLedgerTables, .columns, .keys,
             .constraints, .triggers, .indexes, .statistics, .views, .systemViews, .droppedLedgerViews, .externalResources, .externalDataSources,
             .externalFileFormats, .externalLanguages, .externalLibraries, .externalModels, .synonyms, .programmability, .storedProcedures,
             .systemStoredProcedures, .parameters, .functions, .tableValuedFunctions, .scalarValuedFunctions, .aggregateFunctions, .systemFunctions,
             .databaseTriggers, .assemblies, .types, .systemDataTypes, .systemDataTypeCategory, .userDefinedDataTypes, .userDefinedTableTypes,
             .userDefinedTypes, .xmlSchemaCollections, .rules, .defaults, .planGuides, .sequences, .queryStore, .serviceBroker, .messageTypes,
             .systemMessageTypes, .contracts, .systemContracts, .eventNotifications, .queues, .systemQueues, .services, .systemServices, .routes,
             .remoteServiceBindings, .brokerPriorities, .storage, .fullTextCatalogs, .partitionSchemes, .partitionFunctions, .fullTextStoplists,
             .searchPropertyLists, .databaseSecurity, .users, .roles, .databaseRoles, .applicationRoles, .schemas, .asymmetricKeys, .certificates,
             .symmetricKeys, .alwaysEncryptedKeys, .columnMasterKeys, .columnEncryptionKeys, .databaseAuditSpecifications, .securityPolicies,
             .databaseScopedCredentials, .builtInSchemas:
            true
        default:
            false
        }
    }
}
