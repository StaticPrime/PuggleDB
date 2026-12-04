import Foundation

extension SQLServerExplorerTree {
    // MARK: Dispatch

    /// A node’s children by its kind.
    func children(of node: RelationalExplorerNode, kind: SQLServerExplorerKind, filter: SQLServerExplorerFilter?, context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        if let list = Self.list(for: kind, node: node, context) {
            let nodes = try await run(list, under: node, filter: filter, context)
            guard let system = Self.systemSubfolder(kind), context.showsSystem else { return nodes }
            return [SQLServerExplorerNodes.folder(system, under: node)] + nodes
        }
        switch kind {
        case .databases: return try await databases(under: node, filter: filter, context)
        case .systemDatabases: return try await databases(under: node, filter: filter, context, place: .system)
        case .databaseSnapshots: return try await databases(under: node, filter: filter, context, place: .snapshot)
        case .serverSecurity: return serverSecurity(node, context)
        case .logins: return try await logins(under: node, filter: filter, context)
        case .serverObjects: return serverObjects(node, context)
        case .alwaysOn: return [SQLServerExplorerNodes.folder(.availabilityGroups, under: node)]
        case .availabilityGroups: return try await availabilityGroups(under: node, context)
        case .availabilityGroup: return availabilityGroupFolders(node)
        case .availabilityReplicas, .availabilityDatabases, .availabilityGroupListeners: return try await availabilityGroupItems(kind, under: node, context)
        case .management: return management(node, context)
        case .extendedEvents: return [SQLServerExplorerNodes.folder(.eventSessions, under: node)]
        case .eventSessions: return try await eventSessions(under: node, context)
        case .serverLogs: return try await logs(under: node, item: .serverLog, sql: "EXEC sys.sp_enumerrorlogs", context)
        case .agentLogs: return try await logs(under: node, item: .agentLog, sql: "EXEC sys.xp_enumerrorlogs 2", context)
        case .resourceGovernor: return [SQLServerExplorerNodes.folder(.resourcePools, under: node)]
        case .resourcePool: return try await workloadGroups(under: node, context)
        case .agent: return agent(node, context)
        case .jobs: return try await jobs(under: node, filter: filter, context)
        default: return try await databaseChildren(of: node, kind: kind, filter: filter, context: context)
        }
    }

    // MARK: Roots

    /// The server’s top folders: Databases and Security everywhere; Server Objects, Always On (not on Managed
    /// Instance), Management and SQL Server Agent (where there is one) everywhere but Azure SQL Database.
    func serverRoots(_ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let values = context.rootValues
        var roots = [SQLServerExplorerNodes.folder(.databases, under: nil, values: values), SQLServerExplorerNodes.folder(.serverSecurity, under: nil, values: values)]
        guard !context.isAzureSQLDatabase else { return roots }
        roots.append(SQLServerExplorerNodes.folder(.serverObjects, under: nil, values: values))
        if !context.isManagedInstance {
            let enabled = context.features.isHadrEnabled
            roots.append(SQLServerExplorerNodes.folder(.alwaysOn, under: nil, detail: enabled ? nil : "Not enabled",
                                                       badges: enabled ? [] : [RelationalExplorerBadge("Not enabled")], isExpandable: enabled, isDimmed: !enabled,
                                                       values: values))
        }
        roots.append(SQLServerExplorerNodes.folder(.management, under: nil, values: values))
        if context.hasAgent { roots.append(try await agentRoot(context)) }
        return roots
    }

    /// SQL Server Agent’s folder, badged when its procedures are turned off (Agent XPs) or the service isn’t running.
    func agentRoot(_ context: SQLServerExplorerContext) async throws -> RelationalExplorerNode {
        let sql = """
            SELECT (SELECT CAST(c.value_in_use AS int) FROM sys.configurations AS c WHERE c.name = N'Agent XPs') AS agent_xps;
            IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') = 1
                SELECT TOP (1) s.status_desc FROM sys.dm_server_services AS s WHERE s.servicename LIKE N'SQL Server Agent%';
            ELSE
                SELECT CAST(NULL AS nvarchar(256)) AS status_desc WHERE 1 = 0;
            """
        var badges: [RelationalExplorerBadge] = []
        if let sets = try? await results("SQL Server Agent’s state", sql, in: context.master, count: 2, context) {
            if !context.isManagedInstance, sets[0].first?.int("agent_xps") == 0 { badges.append(RelationalExplorerBadge("Agent XPs off", style: .warning)) }
            if let status = sets[1].first?.optional("status_desc"), status.caseInsensitiveCompare("Running") != .orderedSame {
                badges.append(RelationalExplorerBadge(status.capitalized, style: .warning))
            }
        }
        return SQLServerExplorerNodes.folder(.agent, under: nil, badges: badges, values: context.rootValues)
    }

    // MARK: Databases

    /// Which of the Databases folders a list is for.
    enum DatabasePlace {
        case user, system, snapshot
    }

    /// The query that lists databases with what their badges need, and (where the server has them) the local
    /// availability replicas’ roles and mirroring states.
    static func databasesSQL(_ context: SQLServerExplorerContext, conditions: [String]) -> String {
        let ledger = context.features.databaseLedger ? "d.is_ledger_on" : "CAST(0 AS bit) AS is_ledger_on"
        let access = context.isAzureSQLDatabase ? "CAST(1 AS int)" : "HAS_DBACCESS(d.name)"
        let replicas = !context.isInstalled || !context.features.isHadrEnabled
            ? "SELECT CAST(NULL AS sysname) AS name, CAST(NULL AS nvarchar(60)) AS synchronization_state_desc, CAST(NULL AS nvarchar(60)) AS role_desc WHERE 1 = 0;"
            : """
              IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') = 1
                  SELECT DB_NAME(rs.database_id) AS name, rs.synchronization_state_desc, ars.role_desc
                  FROM sys.dm_hadr_database_replica_states AS rs
                  JOIN sys.dm_hadr_availability_replica_states AS ars ON ars.replica_id = rs.replica_id
                  WHERE rs.is_local = 1;
              ELSE
                  SELECT CAST(NULL AS sysname) AS name, CAST(NULL AS nvarchar(60)) AS synchronization_state_desc, CAST(NULL AS nvarchar(60)) AS role_desc WHERE 1 = 0;
              """
        let mirroring = context.isInstalled
            ? "SELECT DB_NAME(m.database_id) AS name, m.mirroring_role_desc, m.mirroring_state_desc FROM sys.database_mirroring AS m WHERE m.mirroring_guid IS NOT NULL;"
            : "SELECT CAST(NULL AS sysname) AS name, CAST(NULL AS nvarchar(60)) AS mirroring_role_desc, CAST(NULL AS nvarchar(60)) AS mirroring_state_desc WHERE 1 = 0;"
        return """
            SELECT d.database_id, d.name, d.state, d.state_desc, d.user_access, d.user_access_desc, d.is_read_only, d.is_in_standby, d.collation_name,
                   d.compatibility_level, d.recovery_model_desc, d.create_date, SUSER_SNAME(d.owner_sid) AS owner, d.source_database_id, \(ledger),
                   \(access) AS has_access,
                   CAST(CASE WHEN d.name IN (N'master', N'model', N'msdb', N'tempdb')\(context.isAzureSQLDatabase ? "" : " OR d.is_distributor = 1") THEN 1 ELSE 0 END AS bit) AS is_system
            FROM sys.databases AS d\(conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND "))
            ORDER BY d.name;
            \(replicas)
            \(mirroring)
            """
    }

    /// A Databases folder’s children. The user databases’ folder holds System Databases and Database Snapshots folders
    /// first (when there are any to show); when the tree shows only one database, it holds just that one.
    func databases(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext, place: DatabasePlace = .user)
        async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = Self.conditions(filter, name: "d.name", owner: "SUSER_SNAME(d.owner_sid)", created: "d.create_date", parameters: &parameters)
        let only = context.options.showsAllDatabases ? nil : (context.options.database.isEmpty ? context.session.defaultDatabase : context.options.database)
        if let only {
            conditions.append("d.name = @only")
            parameters.append(SQLServerCatalogText.name("@only", only))
        }
        let sets: [[SQLServerCatalogRow]]
        do {
            sets = try await results("the databases", Self.databasesSQL(context, conditions: conditions), parameters, in: context.master, count: 3, context)
        } catch {
            // A contained user may not reach the logical server’s master: show the database it signed in to.
            guard context.isAzureSQLDatabase, !(error is CancellationError) else { throw error }
            let name = only ?? context.session.defaultDatabase
            return place == .user ? [databaseNode(name, row: nil, under: node, replica: nil, mirroring: nil, context)] : []
        }
        // By the names’ scalars: the server wrote both lists’ names, and under a binary collation two databases whose
        // names differ only in how an accent is written are two.
        var replicas: [ScalarName: SQLServerCatalogRow] = [:]
        for row in sets[1] { if let name = row.optional("name") { replicas[ScalarName(name)] = row } }
        var mirrors: [ScalarName: SQLServerCatalogRow] = [:]
        for row in sets[2] { if let name = row.optional("name") { mirrors[ScalarName(name)] = row } }
        let rows = sets[0]
        func make(_ row: SQLServerCatalogRow, under parent: RelationalExplorerNode) -> RelationalExplorerNode? {
            guard let name = row.optional("name") else { return nil }
            return databaseNode(name, row: row, under: parent, replica: replicas[ScalarName(name)], mirroring: mirrors[ScalarName(name)], context)
        }
        if only != nil { return place == .user ? rows.compactMap { make($0, under: node) } : [] }
        let isSnapshot: (SQLServerCatalogRow) -> Bool = { $0.optional("source_database_id") != nil }
        switch place {
        case .system:
            return rows.filter { $0.bool("is_system") && !isSnapshot($0) }.compactMap { make($0, under: node) }
        case .snapshot:
            return rows.filter(isSnapshot).compactMap { make($0, under: node) }
        case .user:
            var nodes: [RelationalExplorerNode] = []
            let system = rows.filter { $0.bool("is_system") && !isSnapshot($0) }
            let snapshots = rows.filter(isSnapshot)
            if context.showsSystem, !system.isEmpty {
                nodes.append(SQLServerExplorerNodes.folder(.systemDatabases, under: node, detail: String(system.count)))
            }
            if !snapshots.isEmpty { nodes.append(SQLServerExplorerNodes.folder(.databaseSnapshots, under: node, detail: String(snapshots.count))) }
            return nodes + rows.filter { !$0.bool("is_system") && !isSnapshot($0) }.compactMap { make($0, under: node) }
        }
    }

    /// A database’s node: badges for its state, access, read-only and user-access settings, availability replica role
    /// and synchronization, mirroring and ledger; dimmed and not expandable when it can’t be read.
    func databaseNode(_ name: String, row: SQLServerCatalogRow?, under parent: RelationalExplorerNode, replica: SQLServerCatalogRow?,
                      mirroring: SQLServerCatalogRow?, _ context: SQLServerExplorerContext) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        var canOpen = true
        var isDimmed = false
        if let row {
            switch row.int("state") ?? 0 {
            case 1: badges.append(RelationalExplorerBadge("Restoring", style: .warning)); canOpen = false
            case 2: badges.append(RelationalExplorerBadge("Recovering", style: .warning)); canOpen = false
            case 3: badges.append(RelationalExplorerBadge("Recovery pending", style: .critical)); canOpen = false
            case 4: badges.append(RelationalExplorerBadge("Suspect", style: .critical)); canOpen = false
            case 5: badges.append(RelationalExplorerBadge("Emergency", style: .critical))
            case 6: badges.append(RelationalExplorerBadge("Offline")); canOpen = false
            case 7: badges.append(RelationalExplorerBadge("Copying", style: .info)); canOpen = false
            case 10: badges.append(RelationalExplorerBadge("Offline secondary")); canOpen = false
            default: break
            }
            if row.bool("is_in_standby") { badges.append(RelationalExplorerBadge("Standby", style: .info)) }
            if row.bool("is_read_only") { badges.append(RelationalExplorerBadge("Read-only", style: .info)) }
            switch row.int("user_access") {
            case 1: badges.append(RelationalExplorerBadge("Single user", style: .warning))
            case 2: badges.append(RelationalExplorerBadge("Restricted", style: .warning))
            default: break
            }
            if canOpen, row.int("has_access") == 0 {
                badges.append(RelationalExplorerBadge("No access"))
                canOpen = false
            }
            if row.bool("is_ledger_on") { badges.append(RelationalExplorerBadge("Ledger", style: .info)) }
            isDimmed = !canOpen
        }
        if let role = replica?.optional("role_desc") {
            let primary = role.caseInsensitiveCompare("PRIMARY") == .orderedSame
            badges.append(RelationalExplorerBadge(primary ? "Primary" : role.caseInsensitiveCompare("SECONDARY") == .orderedSame ? "Secondary" : role.capitalized,
                                                  style: primary ? .accent : .info))
        }
        if let state = replica?.optional("synchronization_state_desc") {
            let words = state.replacingOccurrences(of: "_", with: " ").lowercased()
            let healthy = state == "SYNCHRONIZED" || state == "SYNCHRONIZING"
            badges.append(RelationalExplorerBadge(words.prefix(1).uppercased() + words.dropFirst(), style: healthy ? .info : .warning))
        }
        if let role = mirroring?.optional("mirroring_role_desc") {
            let state = mirroring?.optional("mirroring_state_desc").map { ", " + $0.lowercased() } ?? ""
            badges.append(RelationalExplorerBadge(role.capitalized + state, style: .info))
        }
        var values: [String: String] = ["name": name]
        if let row {
            for (key, column) in [("database_id", "database_id"), ("state", "state_desc"), ("compatibility_level", "compatibility_level"),
                                  ("collation", "collation_name"), ("recovery_model", "recovery_model_desc"), ("owner", "owner"),
                                  ("create_date", "create_date"), ("user_access", "user_access_desc")] {
                if let value = row.optional(column) { values[key] = value }
            }
            // The database’s collation compares the names in it; its own name, the server’s.
            if let collation = row.optional("collation_name") { values[SQLServerExplorerNodes.nameCollation] = collation }
        }
        return SQLServerExplorerNodes.item(.database, [name], under: parent, title: name, badges: badges, isExpandable: canOpen, isDimmed: isDimmed,
                                           database: name, target: .other(kind: SQLServerExplorerKind.database.rawValue, database: name, schema: nil, name: name,
                                                                          parent: nil), values: values)
    }

    // MARK: Server security and objects

    func serverSecurity(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        let kinds: [SQLServerExplorerKind] = context.isAzureSQLDatabase
            ? [.logins]
            : [.logins, .serverRoles, .credentials, .cryptographicProviders, .audits, .serverAuditSpecifications]
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    /// The logins, badged when disabled or denied CONNECT SQL. The system’s certificate logins (`##MS_…##`) are left
    /// out when system objects are hidden.
    func logins(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        var conditions = ["p.type IN ('U', 'G', 'S', 'C', 'K', 'E', 'X')"]
        if context.isInstalled || context.isManagedInstance {
            conditions += ["p.principal_id NOT BETWEEN 101 AND 255", "p.name <> N'##MS_AgentSigningCertificate##'"]
        }
        if !context.showsSystem { conditions.append("p.name NOT LIKE N'##%##'") }
        conditions += Self.conditions(filter, name: "p.name", created: "p.create_date", parameters: &parameters)
        let denied = context.isAzureSQLDatabase
            ? "CAST(0 AS bit)"
            : "CAST(CASE WHEN EXISTS (SELECT 1 FROM sys.server_permissions AS sp WHERE sp.grantee_principal_id = p.principal_id AND sp.type = 'COSQ' AND sp.state = 'D') THEN 1 ELSE 0 END AS bit)"
        let sql = """
            SELECT p.principal_id AS id, p.name, RTRIM(p.type) AS type, p.is_disabled, p.default_database_name, p.create_date, \(denied) AS connect_denied
            FROM sys.server_principals AS p
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY p.name
            """
        return try await rows("the logins", sql, parameters, in: context.master, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let kind: String = switch row.optional("type") {
            case "S": "SQL login"
            case "U": "Windows login"
            case "G": "Windows group"
            case "E": "Microsoft Entra login"
            case "X": "Microsoft Entra group"
            case "C": "Certificate"
            case "K": "Asymmetric key"
            default: ""
            }
            var badges: [RelationalExplorerBadge] = []
            let isDisabled = row.bool("is_disabled")
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if row.bool("connect_denied") { badges.append(RelationalExplorerBadge("Connect denied", style: .warning)) }
            var values = ["name": name, "type": row.optional("type") ?? ""]
            if let id = row.optional("id") { values["id"] = id }
            if let database = row.optional("default_database_name") { values["default_database"] = database }
            return SQLServerExplorerNodes.item(.login, [name], under: node, title: name, detail: kind, badges: badges, isDimmed: isDisabled, database: nil,
                                               target: .other(kind: SQLServerExplorerKind.login.rawValue, database: nil, schema: nil, name: name, parent: nil),
                                               values: values)
        }
    }

    func serverObjects(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [SQLServerExplorerKind] = []
        if !context.isManagedInstance { kinds.append(.backupDevices) }
        kinds += [.endpoints, .linkedServers, .serverTriggers]
        return kinds.map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    // MARK: Always On

    func availabilityGroups(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let sql = """
            SELECT CAST(ag.group_id AS nvarchar(36)) AS group_id, ag.name FROM sys.availability_groups AS ag ORDER BY ag.name;
            IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') = 1
                SELECT CAST(ars.group_id AS nvarchar(36)) AS group_id, ars.role_desc FROM sys.dm_hadr_availability_replica_states AS ars WHERE ars.is_local = 1;
            ELSE
                SELECT CAST(NULL AS nvarchar(36)) AS group_id, CAST(NULL AS nvarchar(60)) AS role_desc WHERE 1 = 0;
            """
        let sets = try await results("the availability groups", sql, in: context.master, count: 2, context)
        var roles: [String: String] = [:]
        for row in sets[1] { if let id = row.optional("group_id"), let role = row.optional("role_desc") { roles[id] = role } }
        return sets[0].compactMap { row in
            guard let name = row.optional("name") else { return nil }
            var badges: [RelationalExplorerBadge] = []
            if let role = row.optional("group_id").flatMap({ roles[$0] }) {
                let primary = role.caseInsensitiveCompare("PRIMARY") == .orderedSame
                badges.append(RelationalExplorerBadge(primary ? "Primary" : "Secondary", style: primary ? .accent : .info))
            }
            return SQLServerExplorerNodes.item(.availabilityGroup, [name], under: node, title: name, badges: badges, isExpandable: true, database: nil,
                                               target: .other(kind: SQLServerExplorerKind.availabilityGroup.rawValue, database: nil, schema: nil, name: name, parent: nil),
                                               values: ["name": name, "availability_group": name, "group_id": row.optional("group_id") ?? ""])
        }
    }

    func availabilityGroupFolders(_ node: RelationalExplorerNode) -> [RelationalExplorerNode] {
        [SQLServerExplorerKind.availabilityReplicas, .availabilityDatabases, .availabilityGroupListeners].map { SQLServerExplorerNodes.folder($0, under: node) }
    }

    func availabilityGroupItems(_ folder: SQLServerExplorerKind, under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        guard let group = node.values["availability_group"] else { return [] }
        let (item, what, sql): (SQLServerExplorerKind, String, String) = switch folder {
        case .availabilityReplicas:
            (.availabilityReplica, "the availability replicas", """
                SELECT ar.replica_server_name AS name, ar.availability_mode_desc + N', ' + ar.failover_mode_desc AS detail
                FROM sys.availability_replicas AS ar JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
                WHERE ag.name = @group ORDER BY ar.replica_server_name
                """)
        case .availabilityDatabases:
            (.availabilityDatabase, "the availability databases", """
                SELECT adc.database_name AS name, CAST(NULL AS nvarchar(60)) AS detail
                FROM sys.availability_databases_cluster AS adc JOIN sys.availability_groups AS ag ON ag.group_id = adc.group_id
                WHERE ag.name = @group ORDER BY adc.database_name
                """)
        default:
            (.availabilityGroupListener, "the availability group listeners", """
                SELECT l.dns_name AS name, N'Port ' + CAST(l.port AS nvarchar(10)) AS detail
                FROM sys.availability_group_listeners AS l JOIN sys.availability_groups AS ag ON ag.group_id = l.group_id
                WHERE ag.name = @group ORDER BY l.dns_name
                """)
        }
        return try await rows(what, sql, [SQLServerCatalogText.name("@group", group)], in: context.master, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            return SQLServerExplorerNodes.item(item, [name], under: node, title: name, detail: row.optional("detail"), database: nil,
                                               values: ["name": name, "availability_group": group])
        }
    }

    // MARK: Management

    func management(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        [SQLServerExplorerNodes.folder(.extendedEvents, under: node), SQLServerExplorerNodes.folder(.serverLogs, under: node),
         SQLServerExplorerNodes.folder(.resourceGovernor, under: node)]
    }

    /// Extended Events sessions: the server’s, or on Azure SQL Database the database’s, badged Running or Stopped.
    func eventSessions(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        let isDatabase = node.database != nil
        // Only Azure SQL Database has sessions of a database’s own.
        guard !isDatabase || context.features.databaseEventSessions else { return [] }
        let sql = isDatabase
            ? """
              SELECT s.event_session_id AS id, s.name FROM sys.database_event_sessions AS s ORDER BY s.name;
              IF HAS_PERMS_BY_NAME(NULL, N'DATABASE', N'VIEW DATABASE STATE') = 1
                  SELECT x.name FROM sys.dm_xe_database_sessions AS x;
              ELSE
                  SELECT CAST(NULL AS nvarchar(256)) AS name WHERE 1 = 0;
              """
            : """
              SELECT s.event_session_id AS id, s.name FROM sys.server_event_sessions AS s ORDER BY s.name;
              IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE') = 1
                  SELECT x.name FROM sys.dm_xe_sessions AS x;
              ELSE
                  SELECT CAST(NULL AS nvarchar(256)) AS name WHERE 1 = 0;
              """
        let database = isDatabase ? self.database(of: node, context) : context.master
        let sets = try await results("the Extended Events sessions", sql, in: database, count: 2, context)
        let running = Set(sets[1].compactMap { $0.optional("name") })
        let knowsState = !sets[1].isEmpty
        return sets[0].compactMap { row in
            guard let name = row.optional("name") else { return nil }
            let isRunning = running.contains(name)
            let badges = knowsState || isRunning ? [isRunning ? RelationalExplorerBadge("Running", style: .accent) : RelationalExplorerBadge("Stopped")] : []
            return SQLServerExplorerNodes.item(.eventSession, [name], under: node, title: name, badges: badges, database: isDatabase ? database : nil,
                                               target: .other(kind: SQLServerExplorerKind.eventSession.rawValue, database: isDatabase ? database : nil, schema: nil,
                                                              name: name, parent: nil),
                                               values: ["name": name, "id": row.optional("id") ?? "", "running": isRunning ? "1" : "0"])
        }
    }

    /// The error logs, newest first: “Current” and each archive, with its date. When the server won’t list them (a
    /// read-only connection sends no procedure calls, and listing needs permission), the current log is still there
    /// to open.
    func logs(under node: RelationalExplorerNode, item: SQLServerExplorerKind, sql: String, _ context: SQLServerExplorerContext) async throws
        -> [RelationalExplorerNode] {
        let current = SQLServerExplorerNodes.item(item, ["0"], under: node, title: "Current", database: nil, values: ["archive": "0"])
        guard let rows = try? await context.session.query(sql, in: context.master).catalogRows, !rows.isEmpty else { return [current] }
        return rows.compactMap { row in
            guard let archive = row.int("Archive #") else { return nil }
            let date = row.optional("Date")
            return SQLServerExplorerNodes.item(item, [String(archive)], under: node, title: archive == 0 ? "Current" : "Archive #\(archive)", detail: date,
                                               database: nil, values: ["archive": String(archive), "size": row.optional("Log File Size (Byte)") ?? ""])
        }
    }

    func workloadGroups(under node: RelationalExplorerNode, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let pool = node.values["id"].flatMap(Int.init) else { return [] }
        let sql = "SELECT g.group_id AS id, g.name FROM sys.resource_governor_workload_groups AS g WHERE g.pool_id = @pool ORDER BY g.name"
        return try await rows("the workload groups", sql, [SQLServerCatalogText.int("@pool", pool)], in: context.master, context).compactMap { row in
            guard let name = row.optional("name") else { return nil }
            return SQLServerExplorerNodes.item(.workloadGroup, [name], under: node, title: name, database: nil,
                                               values: ["name": name, "id": row.optional("id") ?? "", "pool_id": String(pool)])
        }
    }

    // MARK: SQL Server Agent

    /// Jobs, Job Activity, Alerts (not on Linux or Managed Instance), Operators, Proxies (not on Managed Instance) and
    /// the Agent’s error logs.
    func agent(_ node: RelationalExplorerNode, _ context: SQLServerExplorerContext) -> [RelationalExplorerNode] {
        var nodes = [SQLServerExplorerNodes.folder(.jobs, under: node),
                     SQLServerExplorerNodes.item(.jobActivity, ["activity"], under: node, title: SQLServerExplorerNodes.title(.jobActivity), database: nil)]
        if !context.isLinux && !context.isManagedInstance { nodes.append(SQLServerExplorerNodes.folder(.alerts, under: node)) }
        nodes.append(SQLServerExplorerNodes.folder(.operators, under: node))
        if !context.isManagedInstance { nodes.append(SQLServerExplorerNodes.folder(.proxies, under: node)) }
        nodes.append(SQLServerExplorerNodes.folder(.agentLogs, under: node))
        return nodes
    }

    /// The jobs the login may see, with their categories; badged Disabled (and dimmed) or Running.
    func jobs(under node: RelationalExplorerNode, filter: SQLServerExplorerFilter?, _ context: SQLServerExplorerContext) async throws -> [RelationalExplorerNode] {
        var parameters: [RelationalParameter] = []
        let conditions = Self.conditions(filter, name: "j.name", owner: "SUSER_SNAME(j.owner_sid)", created: "j.date_created", parameters: &parameters)
        let sql = """
            SELECT CAST(j.job_id AS nvarchar(36)) AS job_id, j.name, j.enabled, c.name AS category, SUSER_SNAME(j.owner_sid) AS owner
            FROM msdb.dbo.sysjobs_view AS j
            LEFT JOIN msdb.dbo.syscategories AS c ON c.category_id = j.category_id\(conditions.isEmpty ? "" : "\nWHERE " + conditions.joined(separator: " AND "))
            ORDER BY j.name
            """
        let rows = try await rows("SQL Server Agent’s jobs", sql, parameters, in: "msdb", context)
        let runningSQL = """
            SELECT CAST(ja.job_id AS nvarchar(36)) AS job_id
            FROM msdb.dbo.sysjobactivity AS ja
            WHERE ja.session_id = (SELECT MAX(s.session_id) FROM msdb.dbo.syssessions AS s)
              AND ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL
            """
        let running = Set((try? await context.session.query(runningSQL, in: "msdb").catalogRows.compactMap { $0.optional("job_id")?.uppercased() }) ?? [])
        return rows.compactMap { row in
            guard let name = row.optional("name"), let id = row.optional("job_id") else { return nil }
            let isDisabled = !row.bool("enabled")
            var badges: [RelationalExplorerBadge] = []
            if isDisabled { badges.append(RelationalExplorerBadge("Disabled")) }
            if running.contains(id.uppercased()) { badges.append(RelationalExplorerBadge("Running", style: .accent)) }
            return SQLServerExplorerNodes.item(.job, [name], under: node, title: name, detail: row.optional("category"), badges: badges, isDimmed: isDisabled,
                                               database: nil, target: .other(kind: SQLServerExplorerKind.job.rawValue, database: nil, schema: nil, name: name, parent: nil),
                                               values: ["name": name, "job_id": id, "owner": row.optional("owner") ?? ""])
        }
    }
}
