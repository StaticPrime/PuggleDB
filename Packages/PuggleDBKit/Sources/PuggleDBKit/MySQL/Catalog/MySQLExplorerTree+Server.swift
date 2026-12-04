import Foundation

extension MySQLExplorerTree {
    // MARK: Databases

    /// The databases the tree shows, by name, each with its default collation; with system databases shown, a System
    /// Databases folder first (or, inside it, the system’s own).
    func databases(under node: RelationalExplorerNode, system: Bool, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        let databases = try await listing("the databases") { try await context.reader.databases(session: context.session) }
        let options = context.options
        if options.listsOneDatabase {
            guard !system else { return [] }
            let found = databases.first { MySQLQuoting.isSameText($0.name, options.database) }
            return [MySQLExplorerNodes.database(options.database, system: false, showsAllDatabases: false, characterSet: found?.characterSet,
                                                collation: found?.collation)]
        }
        var nodes: [RelationalExplorerNode] = []
        if !system, context.showsSystem, databases.contains(where: \.isSystem) {
            nodes.append(MySQLExplorerNodes.folder(.systemDatabases, under: node))
        }
        for database in databases where database.isSystem == system {
            guard !database.isSystem || context.showsSystem else { continue }
            nodes.append(MySQLExplorerNodes.database(database.name, system: database.isSystem, showsAllDatabases: true, characterSet: database.characterSet,
                                                     collation: database.collation))
        }
        return nodes
    }

    // MARK: Accounts

    /// The server’s users or roles, from the admin layer’s `MySQLAccounts` (each named `` `user`@`host` `` in its
    /// target, as the admin screens name it): MySQL’s own accounts show only with system databases, reserved ones are
    /// badged, locked users dimmed. A session that isn’t a MySQL session reads the `mysql` system schema itself.
    func accounts(under node: RelationalExplorerNode, roles: Bool, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let mySQL = context.session as? any MySQLSession else { return try await accountRows(under: node, roles: roles, context) }
        let accounts = try await listing(roles ? "the roles" : "the users") {
            try await roles ? MySQLAccounts.roles(session: mySQL) : MySQLAccounts.users(session: mySQL)
        }
        return accounts.compactMap { account in
            if account.reservation == .mysql, !context.showsSystem { return nil }
            var badges: [RelationalExplorerBadge] = []
            if account.isReserved { badges.append(RelationalExplorerBadge("Reserved")) }
            if account.usesIAM { badges.append(RelationalExplorerBadge("IAM", style: .info)) }
            if account.isLocked, !account.isRole { badges.append(RelationalExplorerBadge("Locked", style: .warning)) }
            let kind: MySQLExplorerKind = account.isRole ? .role : .user
            let name = account.name
            return MySQLExplorerNodes.item(kind, [name.user, name.host], under: node, title: name.description,
                                           detail: account.isRole ? nil : account.plugin.displayName, badges: badges,
                                           isDimmed: account.isLocked && !account.isRole, database: nil,
                                           target: .other(kind: kind.rawValue, database: nil, schema: nil, name: name.sqlName, parent: nil),
                                           values: ["user": name.user, "host": name.host, "account": name.sqlName])
        }
    }

    /// The users or roles read from the `mysql` system schema, for a session that isn’t a MySQL session.
    func accountRows(under node: RelationalExplorerNode, roles: Bool, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        let rows = try await listing(roles ? "the roles" : "the users") {
            try await context.session.query(isMariaDBServer(context.server) ? MariaDBCatalogSQL.accounts : MySQLCatalogSQL.accounts, in: "").mySQLCatalogRows
        }
        return rows.compactMap { row in
            guard let user = row.optional("user"), let host = row.optional("host") else { return nil }
            let isRole = Self.isRole(row)
            guard isRole == roles else { return nil }
            if Self.isMySQLAccount(user), !context.showsSystem { return nil }
            let isLocked = (row.optional("account_locked") ?? "N").uppercased() == "Y"
            let account = MySQLCatalogText.account(user: user, host: host)
            let kind: MySQLExplorerKind = isRole ? .role : .user
            return MySQLExplorerNodes.item(kind, [user, host], under: node, title: user + "@" + host, detail: isRole ? nil : row.optional("plugin"),
                                           badges: isLocked && !isRole ? [RelationalExplorerBadge("Locked", style: .warning)] : [],
                                           isDimmed: isLocked && !isRole, database: nil,
                                           target: .other(kind: kind.rawValue, database: nil, schema: nil, name: account, parent: nil),
                                           values: ["user": user, "host": host, "account": account])
        }
    }

    /// Whether an account row is a role: locked with an expired, empty password (what CREATE ROLE makes), or granted
    /// to another account.
    static func isRole(_ row: MySQLCatalogRow) -> Bool {
        if row.bool("is_granted") { return true }
        let locked = (row.optional("account_locked") ?? "N").uppercased() == "Y"
        let expired = (row.optional("password_expired") ?? "N").uppercased() == "Y"
        return locked && expired && row.bool("empty_password")
    }

    /// MySQL’s own accounts: `mysql.sys`, `mysql.session`, `mysql.infoschema`.
    static func isMySQLAccount(_ user: String) -> Bool {
        user.hasPrefix("mysql.")
    }

    // MARK: The Aurora cluster

    /// The Cluster node: the cluster’s identifier (from the profile’s AWS settings, else the endpoint’s name) and its
    /// Aurora version.
    func clusterNode(_ context: MySQLExplorerContext) -> RelationalExplorerNode {
        let profile = (context.session as? any MySQLSession)?.profile
        var title = profile?.aws?.clusterIdentifier.flatMap { $0.isEmpty ? nil : $0 } ?? ""
        if title.isEmpty, let host = profile?.host, !host.isEmpty { title = Self.clusterName(fromHost: host) }
        if title.isEmpty { title = MySQLExplorerKind.cluster.title }
        var values: [String: String] = [:]
        if let version = context.server?.auroraVersion { values["aurora_version"] = version }
        return MySQLExplorerNodes.folder(.cluster, under: nil, title: title,
                                         detail: context.server?.auroraVersion.map { "Aurora MySQL " + $0 }, values: values)
    }

    /// A cluster’s identifier from an endpoint’s name: "puggledb-test" for
    /// "puggledb-test.cluster-ro-c0ffee123abc.us-east-1.rds.amazonaws.com"; an instance endpoint gives the instance.
    static func clusterName(fromHost host: String) -> String {
        let lower = host.lowercased()
        guard lower.contains(".rds.amazonaws.com") || lower.contains(".rds.amazonaws.com.cn") else { return host }
        return String(host.prefix { $0 != "." })
    }

    /// The cluster’s instances as the instance the session reached sees them: the writer first, each badged writer or
    /// reader, the one reached marked, with replica lag and CPU; a row not updated for five minutes is dimmed.
    func instances(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async -> [RelationalExplorerNode] {
        guard let mySQL = context.session as? any MySQLSession else { return [] }
        var info = await mySQL.aurora
        if info == nil {
            try? await mySQL.refreshAurora()
            info = await mySQL.aurora
        }
        guard let info else { return [] }
        let instances = info.topology.isEmpty
            ? [AuroraReplicaStatus(serverID: info.serverID, sessionID: info.isWriter ? AuroraReplicaStatus.writerSessionID : "", isWriter: info.isWriter)]
            : info.topology
        return instances.map { instance in
            var badges = [instance.isWriter ? RelationalExplorerBadge("Writer", style: .accent) : RelationalExplorerBadge("Reader", style: .info)]
            if instance.serverID == info.serverID { badges.append(RelationalExplorerBadge("Connected")) }
            var isStale = false
            if let lastUpdate = instance.lastUpdate, info.readAt.timeIntervalSince(lastUpdate) > 300 {
                isStale = true
                badges.append(RelationalExplorerBadge("Not reporting", style: .warning))
            }
            var details: [String] = []
            if !instance.isWriter, let lag = instance.replicaLagMs { details.append("lag \(Int(lag.rounded())) ms") }
            if let cpu = instance.cpuPercent { details.append("CPU \(Int(cpu.rounded()))%") }
            var values = ["server_id": instance.serverID, "session_id": instance.sessionID, "role": instance.isWriter ? "writer" : "reader"]
            if let lag = instance.replicaLagMs { values["replica_lag_ms"] = String(lag) }
            return MySQLExplorerNodes.item(.instance, [instance.serverID], under: node, title: instance.serverID,
                                           detail: details.isEmpty ? nil : details.joined(separator: " · "), badges: badges, isDimmed: isStale,
                                           database: nil, values: values)
        }
    }
}
