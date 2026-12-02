import Foundation

/// Accounts and their privileges: the queries that read `mysql.user`, the role tables and the privilege tables, how
/// their rows read, and the statements that change them.
enum MySQLAccountStatements {
    typealias Admin = MySQLServerAdmin
    typealias Row = MySQLServerAdmin.Row

    // MARK: Reading accounts

    /// Every account in `mysql.user`, without its authentication string (only whether it has one). Columns a version
    /// doesn’t have yet are read as NULL: `User_attributes` from 8.0.14 (failed-login locking from 8.0.19, comments from
    /// 8.0.21) and `Password_require_current` from 8.0.13.
    static func accountsQuery(server: MySQLServerInfo) -> String {
        let attributes = server.isAtLeast(8, 0, 14)
        let requireCurrent = server.isAtLeast(8, 0, 13)
        return """
            SELECT u.User AS user, u.Host AS host, u.plugin AS plugin, LENGTH(u.authentication_string) > 0 AS has_password,
            u.account_locked AS locked, u.password_expired AS expired, UNIX_TIMESTAMP(u.password_last_changed) AS password_changed,
            u.password_lifetime AS lifetime, u.Password_reuse_history AS history, u.Password_reuse_time AS reuse_days,
            \(requireCurrent ? "u.Password_require_current" : "NULL") AS require_current,
            u.max_questions AS max_questions, u.max_updates AS max_updates, u.max_connections AS max_connections,
            u.max_user_connections AS max_user_connections, u.ssl_type AS ssl_type, CONVERT(u.ssl_cipher USING utf8mb4) AS ssl_cipher,
            CONVERT(u.x509_issuer USING utf8mb4) AS x509_issuer, CONVERT(u.x509_subject USING utf8mb4) AS x509_subject,
            \(attributes ? "JSON_EXTRACT(u.User_attributes, '$.Password_locking.failed_login_attempts')" : "NULL") AS failed_attempts,
            \(attributes ? "JSON_EXTRACT(u.User_attributes, '$.Password_locking.password_lock_time_days')" : "NULL") AS lock_days,
            \(attributes ? "JSON_CONTAINS_PATH(u.User_attributes, 'one', '$.additional_password')" : "NULL") AS has_secondary,
            \(attributes ? "JSON_UNQUOTE(JSON_EXTRACT(u.User_attributes, '$.metadata.comment'))" : "NULL") AS comment,
            \(attributes ? "JSON_REMOVE(JSON_EXTRACT(u.User_attributes, '$.metadata'), '$.comment')" : "NULL") AS attributes
            FROM mysql.user u ORDER BY u.User, u.Host
            """
    }

    /// Which roles are granted to which accounts.
    static let roleEdgesQuery = "SELECT FROM_USER, FROM_HOST, TO_USER, TO_HOST, WITH_ADMIN_OPTION FROM mysql.role_edges"

    /// Which roles each account turns on at sign-in.
    static let defaultRolesQuery = "SELECT USER, HOST, DEFAULT_ROLE_USER, DEFAULT_ROLE_HOST FROM mysql.default_roles"

    /// An account from a row of `accountsQuery`, without its roles (`assemble` adds those).
    static func account(from row: Row, server: MySQLServerInfo) -> MySQLAccount {
        let name = MySQLAccountName(user: row.string("user"), host: row.string("host"))
        let plugin = MySQLAuthenticationPlugin(pluginName: row.string("plugin"))
        let lifetime: MySQLPasswordLifetime
        switch row.int("lifetime") {
        case nil: lifetime = .serverDefault
        case 0?: lifetime = .never
        case let days?: lifetime = .days(days)
        }
        let requiresCurrent: MySQLPasswordRequireCurrent
        switch row.text("require_current")?.uppercased() {
        case "Y"?: requiresCurrent = .required
        case "N"?: requiresCurrent = .optional
        default: requiresCurrent = .serverDefault
        }
        let lockTime: MySQLPasswordLockTime
        switch row.int("lock_days") {
        case .some(-1): lockTime = .unbounded
        case let days?: lockTime = .days(max(days, 0))
        case nil: lockTime = .days(0)
        }
        let tls: MySQLTLSRequirement
        switch row.string("ssl_type").uppercased() {
        case "ANY": tls = .ssl
        case "X509": tls = .x509
        case "SPECIFIED": tls = .specified(issuer: row.trimmed("x509_issuer"), subject: row.trimmed("x509_subject"), cipher: row.trimmed("ssl_cipher"))
        default: tls = .none
        }
        let attributes = row.trimmed("attributes").flatMap { $0 == "{}" || $0 == "null" ? nil : $0 }
        let comment = row.text("comment").flatMap { $0.isEmpty || $0 == "null" ? nil : $0 }
        return MySQLAccount(name: name, plugin: plugin, hasPassword: plugin.usesPassword && row.flag("has_password"),
                            hasSecondaryPassword: row.flag("has_secondary"), isLocked: row.flag("locked"), isPasswordExpired: row.flag("expired"),
                            passwordLastChanged: row.date("password_changed"),
                            passwordOptions: MySQLPasswordOptions(lifetime: lifetime, history: row.int("history"), reuseIntervalDays: row.int("reuse_days"),
                                                                  requiresCurrent: requiresCurrent, failedLoginAttempts: row.int("failed_attempts") ?? 0,
                                                                  lockTime: lockTime),
                            limits: MySQLResourceLimits(queriesPerHour: row.int("max_questions") ?? 0, updatesPerHour: row.int("max_updates") ?? 0,
                                                        connectionsPerHour: row.int("max_connections") ?? 0,
                                                        userConnections: row.int("max_user_connections") ?? 0),
                            tls: tls, comment: comment, attributes: attributes, reservation: MySQLPrivileges.reservation(of: name, server: server))
    }

    /// The accounts with their roles, default roles and members filled in, in name order. An account made with CREATE
    /// ROLE (locked, its password expired and empty) or granted to another account is a role.
    static func assemble(_ accounts: [MySQLAccount], edges: [Row], defaults: [Row]) -> [MySQLAccount] {
        var byName: [MySQLAccountName: MySQLAccount] = [:]
        for account in accounts { byName[account.name] = account }
        var grantedRoles: Set<MySQLAccountName> = []
        for edge in edges {
            let role = MySQLAccountName(user: edge.string("FROM_USER"), host: edge.string("FROM_HOST"))
            let grantee = MySQLAccountName(user: edge.string("TO_USER"), host: edge.string("TO_HOST"))
            grantedRoles.insert(role)
            byName[grantee]?.roles.append(MySQLRoleGrant(role: role, withAdminOption: edge.flag("WITH_ADMIN_OPTION")))
            byName[role]?.members.append(grantee)
        }
        for row in defaults {
            let account = MySQLAccountName(user: row.string("USER"), host: row.string("HOST"))
            let role = MySQLAccountName(user: row.string("DEFAULT_ROLE_USER"), host: row.string("DEFAULT_ROLE_HOST"))
            grantedRoles.insert(role)
            byName[account]?.defaultRoles.append(role)
        }
        return byName.values.map { account in
            var account = account
            account.isRole = grantedRoles.contains(account.name) || (account.isLocked && account.isPasswordExpired && !account.hasPassword
                && account.plugin.usesPassword)
            account.roles.sort { $0.role < $1.role }
            account.defaultRoles.sort()
            account.members.sort()
            return account
        }.sorted { $0.name < $1.name }
    }

    // MARK: Account settings

    /// The server’s account-wide settings. `default_authentication_plugin` is gone in 8.4, where `authentication_policy`
    /// names the default.
    static func settingsQuery(server: MySQLServerInfo) -> String {
        let plugin = server.isAtLeast(8, 4) ? "@@authentication_policy" : "@@default_authentication_plugin"
        return """
            SELECT @@default_password_lifetime AS lifetime, @@password_history AS history, @@password_reuse_interval AS reuse,
            \(server.isAtLeast(8, 0, 13) ? "@@password_require_current" : "0") AS require_current, @@mandatory_roles AS mandatory_roles,
            @@activate_all_roles_on_login AS all_roles, \(server.isAtLeast(8, 0, 16) ? "@@partial_revokes" : "0") AS partial_revokes,
            \(plugin) AS default_plugin
            """
    }

    /// The password validation component’s settings, when it’s installed.
    static let passwordValidationQuery = "SHOW GLOBAL VARIABLES LIKE 'validate\\_password%'"

    /// The settings from their rows. An `authentication_policy` of `*` (or `*,,`) means `caching_sha2_password`.
    static func settings(from row: Row?, validation: [Row]) -> MySQLAccountSettings {
        var pluginName = row?.string("default_plugin") ?? ""
        if let first = pluginName.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) {
            pluginName = first.hasPrefix("*:") ? String(first.dropFirst(2)) : first
        }
        if pluginName.isEmpty || pluginName == "*" { pluginName = "caching_sha2_password" }
        var length: Int?
        var validates = false
        for variable in validation {
            let name = variable.string("Variable_name")
            if name.hasPrefix("validate_password") { validates = true }
            if name == "validate_password.length" || name == "validate_password_length" { length = variable.int("Value") }
        }
        return MySQLAccountSettings(defaultPasswordLifetime: row?.int("lifetime") ?? 0, passwordHistory: row?.int("history") ?? 0,
                                    passwordReuseInterval: row?.int("reuse") ?? 0, passwordRequireCurrent: row?.flag("require_current") ?? false,
                                    mandatoryRoles: row?.string("mandatory_roles") ?? "", activatesAllRolesOnLogin: row?.flag("all_roles") ?? false,
                                    defaultPlugin: MySQLAuthenticationPlugin(pluginName: pluginName), partialRevokes: row?.flag("partial_revokes") ?? false,
                                    validatesPasswords: validates, minimumPasswordLength: validates ? length : nil)
    }

    // MARK: Reading grants

    /// Which privilege rows a read wants: one account’s, those at one level, or all.
    enum GrantFilter {
        case account(MySQLAccountName)
        case level(MySQLPrivilegeLevel)
        case all
    }

    /// The statements that read privileges for a filter, each with the kind of rows it gives. Levels below the server
    /// skip `mysql.user` and `mysql.global_grants`; a database level reads its own row of `mysql.db` only.
    static func grantQueries(_ filter: GrantFilter, server: MySQLServerInfo) -> [(source: GrantSource, sql: String)] {
        func literal(_ text: String) -> String { Admin.literal(text, server: server) }
        func accountCondition(_ user: String, _ host: String) -> String? {
            guard case .account(let name) = filter else { return nil }
            return "\(user) = \(literal(name.user)) AND \(host) = \(literal(name.host))"
        }
        func whereClause(_ conditions: [String?]) -> String {
            let conditions = conditions.compactMap { $0 }
            return conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        }
        var queries: [(GrantSource, String)] = []
        var level: MySQLPrivilegeLevel?
        if case .level(let wanted) = filter { level = wanted }
        if level == nil || level == .global {
            let columns = MySQLPrivileges.privilegeColumns.map(\.column).joined(separator: ", ")
            queries.append((.user, "SELECT User, Host, \(columns), Grant_priv FROM mysql.user" + whereClause([accountCondition("User", "Host")])
                + " ORDER BY User, Host"))
            queries.append((.globalGrants, "SELECT USER, HOST, PRIV, WITH_GRANT_OPTION FROM mysql.global_grants"
                + whereClause([accountCondition("USER", "HOST")]) + " ORDER BY USER, HOST, PRIV"))
        }
        switch level {
        case nil, .database?:
            var databaseCondition: String?
            if case .database(let pattern)? = level { databaseCondition = "Db = \(literal(pattern))" }
            let columns = Self.databaseColumns.map(\.column).joined(separator: ", ")
            queries.append((.database, "SELECT User, Host, Db, \(columns), Grant_priv FROM mysql.db"
                + whereClause([accountCondition("User", "Host"), databaseCondition]) + " ORDER BY Db, User, Host"))
        default:
            break
        }
        switch level {
        case nil, .table?, .column?:
            var tableCondition: String?
            if let level, case .table(let database, let table) = level {
                tableCondition = "Db = \(literal(database)) AND Table_name = \(literal(table))"
            } else if let level, case .column(let database, let table, _) = level {
                tableCondition = "Db = \(literal(database)) AND Table_name = \(literal(table))"
            }
            queries.append((.table, "SELECT User, Host, Db, Table_name, Grantor, Table_priv FROM mysql.tables_priv"
                + whereClause([accountCondition("User", "Host"), tableCondition]) + " ORDER BY Db, Table_name, User, Host"))
            var columnCondition = tableCondition
            if let level, case .column(_, _, let column) = level, let condition = tableCondition {
                columnCondition = condition + " AND Column_name = \(literal(column))"
            }
            queries.append((.column, "SELECT User, Host, Db, Table_name, Column_name, Column_priv FROM mysql.columns_priv"
                + whereClause([accountCondition("User", "Host"), columnCondition]) + " ORDER BY Db, Table_name, Column_name, User, Host"))
        default:
            break
        }
        switch level {
        case nil, .procedure?, .function?:
            var routineCondition: String?
            if let level, case .procedure(let database, let name) = level {
                routineCondition = "Db = \(literal(database)) AND Routine_name = \(literal(name)) AND Routine_type = 'PROCEDURE'"
            } else if let level, case .function(let database, let name) = level {
                routineCondition = "Db = \(literal(database)) AND Routine_name = \(literal(name)) AND Routine_type = 'FUNCTION'"
            }
            queries.append((.routine, "SELECT User, Host, Db, Routine_name, Routine_type, Grantor, Proc_priv FROM mysql.procs_priv"
                + whereClause([accountCondition("User", "Host"), routineCondition]) + " ORDER BY Db, Routine_name, User, Host"))
        default:
            break
        }
        return queries
    }

    /// The privilege table a grant query reads.
    enum GrantSource {
        case user, globalGrants, database, table, column, routine
    }

    /// The `mysql.db` columns that hold static privileges.
    static let databaseColumns: [(column: String, privilege: String)] = MySQLPrivileges.privilegeColumns.filter {
        MySQLPrivileges.databasePrivileges.contains($0.privilege)
    }

    /// The grants in one privilege table’s rows. `mysql.user` and `mysql.db` rows give one grant each (USAGE WITH GRANT
    /// OPTION when only the option is set; nothing when nothing is); `global_grants` rows are gathered into the
    /// dynamic privileges with the option and those without; a table’s `Grant` is its grant’s option.
    static func grants(from rows: [Row], source: GrantSource) -> [MySQLGrant] {
        func grantee(_ row: Row, user: String = "User", host: String = "Host") -> MySQLAccountName {
            MySQLAccountName(user: row.string(user), host: row.string(host))
        }
        switch source {
        case .user:
            return rows.compactMap { row in
                let privileges = MySQLPrivileges.privilegeColumns.filter { row.flag($0.column) }.map(\.privilege)
                let option = row.flag("Grant_priv")
                guard !privileges.isEmpty || option else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .global, privileges: privileges, withGrantOption: option)
            }
        case .globalGrants:
            var gathered: [MySQLAccountName: (plain: [String], grantable: [String])] = [:]
            var order: [MySQLAccountName] = []
            for row in rows {
                let name = grantee(row, user: "USER", host: "HOST")
                if gathered[name] == nil {
                    gathered[name] = ([], [])
                    order.append(name)
                }
                let privilege = row.string("PRIV").uppercased()
                if row.flag("WITH_GRANT_OPTION") {
                    gathered[name]?.grantable.append(privilege)
                } else {
                    gathered[name]?.plain.append(privilege)
                }
            }
            return order.flatMap { name -> [MySQLGrant] in
                let lists = gathered[name] ?? ([], [])
                var grants: [MySQLGrant] = []
                if !lists.plain.isEmpty { grants.append(MySQLGrant(grantee: name, level: .global, privileges: lists.plain.sorted())) }
                if !lists.grantable.isEmpty {
                    grants.append(MySQLGrant(grantee: name, level: .global, privileges: lists.grantable.sorted(), withGrantOption: true))
                }
                return grants
            }
        case .database:
            return rows.compactMap { row in
                let privileges = databaseColumns.filter { row.flag($0.column) }.map(\.privilege)
                let option = row.flag("Grant_priv")
                guard !privileges.isEmpty || option else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .database(row.string("Db")), privileges: privileges, withGrantOption: option)
            }
        case .table:
            return rows.compactMap { row in
                let (privileges, option) = MySQLPrivileges.privileges(fromSet: row.text("Table_priv"))
                guard !privileges.isEmpty || option else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .table(database: row.string("Db"), table: row.string("Table_name")), privileges: privileges,
                                  withGrantOption: option, grantor: row.trimmed("Grantor"))
            }
        case .column:
            return rows.compactMap { row in
                let (privileges, _) = MySQLPrivileges.privileges(fromSet: row.text("Column_priv"))
                guard !privileges.isEmpty else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .column(database: row.string("Db"), table: row.string("Table_name"), column: row.string("Column_name")),
                                  privileges: privileges)
            }
        case .routine:
            return rows.compactMap { row in
                let (privileges, option) = MySQLPrivileges.privileges(fromSet: row.text("Proc_priv"))
                guard !privileges.isEmpty || option else { return nil }
                let database = row.string("Db")
                let name = row.string("Routine_name")
                let level: MySQLPrivilegeLevel = row.string("Routine_type").uppercased() == "FUNCTION" ? .function(database: database, name: name)
                    : .procedure(database: database, name: name)
                return MySQLGrant(grantee: grantee(row), level: level, privileges: privileges, withGrantOption: option, grantor: row.trimmed("Grantor"))
            }
        }
    }

    // MARK: SHOW GRANTS

    /// `SHOW GRANTS FOR account`, with `USING` the roles whose privileges to fold in.
    static func showGrantsStatement(for account: MySQLAccountName, using roles: [MySQLAccountName]) -> String {
        "SHOW GRANTS FOR " + account.sqlName + (roles.isEmpty ? "" : " USING " + roles.map(\.sqlName).joined(separator: ", "))
    }

    /// The grants, roles and partial revokes in SHOW GRANTS’ statements (see `MySQLParsedGrants`).
    static func parse(_ statements: [String]) -> MySQLParsedGrants {
        var parsed = MySQLParsedGrants()
        for statement in statements {
            var scanner = MySQLGrantScanner(statement)
            if scanner.keyword("GRANT") {
                if !parseGrant(&scanner, into: &parsed) { parsed.unread.append(statement) }
            } else if scanner.keyword("REVOKE") {
                guard let (items, level) = privilegeList(&scanner), scanner.keyword("FROM"), let grantee = scanner.accountName() else {
                    parsed.unread.append(statement)
                    continue
                }
                parsed.partialRevokes += grants(items, level: level, grantee: grantee, withGrantOption: false)
            } else {
                parsed.unread.append(statement)
            }
        }
        parsed.grants = normalized(parsed.grants)
        return parsed
    }

    /// Reads the rest of a GRANT statement: privileges ON a level TO an account, roles TO an account, or PROXY.
    private static func parseGrant(_ scanner: inout MySQLGrantScanner, into parsed: inout MySQLParsedGrants) -> Bool {
        if scanner.isNext("PROXY") {
            var lookahead = scanner
            _ = lookahead.keyword("PROXY")
            if lookahead.keyword("ON"), let proxied = lookahead.accountName(), lookahead.keyword("TO"), let grantee = lookahead.accountName() {
                let option = lookahead.keyword("WITH") && lookahead.keyword("GRANT") && lookahead.keyword("OPTION")
                parsed.proxies.append(MySQLProxyGrant(grantee: grantee, proxiedAccount: proxied, withGrantOption: option))
                return true
            }
        }
        if let next = scanner.peek(), next == "`" || next == "'" || next == "\"" {
            var roles: [MySQLAccountName] = []
            repeat {
                guard let role = scanner.accountName() else { return false }
                roles.append(role)
            } while scanner.take(",")
            guard scanner.keyword("TO"), let grantee = scanner.accountName() else { return false }
            let admin = scanner.keyword("WITH") && scanner.keyword("ADMIN") && scanner.keyword("OPTION")
            for role in roles { parsed.roles.append(MySQLParsedGrants.RoleGrant(grantee: grantee, grant: MySQLRoleGrant(role: role, withAdminOption: admin))) }
            return true
        }
        guard let (items, level) = privilegeList(&scanner), scanner.keyword("TO"), let grantee = scanner.accountName() else { return false }
        let option = scanner.keyword("WITH") && scanner.keyword("GRANT") && scanner.keyword("OPTION")
        parsed.grants += grants(items, level: level, grantee: grantee, withGrantOption: option)
        return true
    }

    /// A privilege list and its ON clause: `SELECT (a, b), INSERT ON db.t`, with each privilege’s columns.
    private static func privilegeList(_ scanner: inout MySQLGrantScanner) -> ([(privilege: String, columns: [String])], MySQLPrivilegeLevel)? {
        var items: [(String, [String])] = []
        while true {
            var words: [String] = []
            while let word = scanner.word() {
                let upper = word.uppercased()
                if upper == "ON" || upper == "TO" || upper == "FROM" { return nil }
                words.append(upper)
                if scanner.peek() == "," || scanner.peek() == "(" || scanner.isNext("ON") { break }
            }
            guard !words.isEmpty else { return nil }
            var columns: [String] = []
            if scanner.take("(") {
                repeat {
                    guard let column = scanner.namePart() else { return nil }
                    columns.append(column)
                } while scanner.take(",")
                guard scanner.take(")") else { return nil }
            }
            items.append((words.joined(separator: " "), columns))
            if scanner.take(",") { continue }
            guard scanner.keyword("ON") else { return nil }
            break
        }
        guard let level = onTarget(&scanner) else { return nil }
        return (items, level)
    }

    /// The ON clause’s target: `*.*`, `` `db`.* ``, `` `db`.`t` ``, `TABLE …`, `PROCEDURE …`, `FUNCTION …`.
    private static func onTarget(_ scanner: inout MySQLGrantScanner) -> MySQLPrivilegeLevel? {
        var routine: String?
        if scanner.keyword("PROCEDURE") {
            routine = "PROCEDURE"
        } else if scanner.keyword("FUNCTION") {
            routine = "FUNCTION"
        } else {
            _ = scanner.keyword("TABLE")
        }
        let first: String
        if scanner.take("*") {
            first = "*"
        } else if let name = scanner.namePartBeforeDot() {
            first = name
        } else {
            return nil
        }
        guard scanner.take(".") else { return nil }
        if scanner.take("*") {
            if first == "*" { return .global }
            return routine == nil ? .database(first) : nil
        }
        guard first != "*", let second = scanner.namePartBeforeDot() else { return nil }
        switch routine {
        case "PROCEDURE"?: return .procedure(database: first, name: second)
        case "FUNCTION"?: return .function(database: first, name: second)
        default: return .table(database: first, table: second)
        }
    }

    /// The grants of a privilege list at a level: column privileges as column grants of their table, the rest as the
    /// level’s grant (with the option), and USAGE as no privileges.
    private static func grants(_ items: [(privilege: String, columns: [String])], level: MySQLPrivilegeLevel, grantee: MySQLAccountName,
                               withGrantOption: Bool) -> [MySQLGrant] {
        var levelPrivileges: [String] = []
        var byColumn: [String: [String]] = [:]
        var columnOrder: [String] = []
        for item in items {
            if item.columns.isEmpty {
                switch item.privilege {
                case "USAGE": break
                case "ALL", "ALL PRIVILEGES": levelPrivileges += MySQLPrivileges.privileges(for: level.kind, dynamic: [])
                default: levelPrivileges.append(item.privilege)
                }
                continue
            }
            guard case .table = level else { continue }
            for column in item.columns {
                if byColumn[column] == nil { columnOrder.append(column) }
                byColumn[column, default: []].append(item.privilege)
            }
        }
        var grants: [MySQLGrant] = []
        let statics = levelPrivileges.filter { !MySQLPrivileges.isDynamic($0) }
        let dynamics = levelPrivileges.filter(MySQLPrivileges.isDynamic)
        // USAGE WITH GRANT OPTION, or a table’s option over column privileges, is a grant with no privileges.
        if !statics.isEmpty || (withGrantOption && dynamics.isEmpty) {
            grants.append(MySQLGrant(grantee: grantee, level: level, privileges: MySQLPrivileges.ordered(statics), withGrantOption: withGrantOption))
        }
        if !dynamics.isEmpty {
            grants.append(MySQLGrant(grantee: grantee, level: level, privileges: dynamics.sorted(), withGrantOption: withGrantOption))
        }
        if case .table(let database, let table) = level {
            for column in columnOrder {
                grants.append(MySQLGrant(grantee: grantee, level: .column(database: database, table: table, column: column),
                                         privileges: MySQLPrivileges.ordered(byColumn[column] ?? [])))
            }
        }
        return grants
    }

    /// Grants merged into one per grantee, level, option and kind of privilege (static or dynamic), with their
    /// privileges in MySQL’s order; empty ones without the option dropped.
    static func normalized(_ grants: [MySQLGrant]) -> [MySQLGrant] {
        struct Key: Hashable {
            var grantee: MySQLAccountName
            var level: MySQLPrivilegeLevel
            var option: Bool
            var dynamic: Bool
        }
        var merged: [Key: MySQLGrant] = [:]
        var order: [Key] = []
        for grant in grants {
            let statics = grant.privileges.map { $0.uppercased() }.filter { !MySQLPrivileges.isDynamic($0) }
            let dynamics = grant.privileges.map { $0.uppercased() }.filter(MySQLPrivileges.isDynamic)
            var parts: [(Bool, [String])] = []
            if !statics.isEmpty || dynamics.isEmpty { parts.append((false, statics)) }
            if !dynamics.isEmpty { parts.append((true, dynamics)) }
            for (dynamic, privileges) in parts {
                let option = grant.level.kind == .column ? false : grant.withGrantOption
                let key = Key(grantee: grant.grantee, level: grant.level, option: option, dynamic: dynamic)
                if var existing = merged[key] {
                    existing.privileges = MySQLPrivileges.ordered(existing.privileges + privileges)
                    existing.grantor = existing.grantor ?? grant.grantor
                    merged[key] = existing
                } else {
                    merged[key] = MySQLGrant(grantee: grant.grantee, level: grant.level, privileges: MySQLPrivileges.ordered(privileges), withGrantOption: option,
                                             grantor: grant.grantor)
                    order.append(key)
                }
            }
        }
        return order.compactMap { merged[$0] }.filter { !$0.privileges.isEmpty || $0.withGrantOption }
    }

    // MARK: Problems

    /// What’s wrong with an account draft, each in a sentence.
    static func problems(_ draft: MySQLAccountDraft, existing: MySQLAccount?, server: MySQLServerInfo) -> [String] {
        var problems: [String] = []
        if let existing, let reservation = existing.reservation {
            return [reservation.explanation(for: existing.name)]
        }
        if draft.name.user.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the account’s user name.") }
        if draft.name.user.count > 32 { problems.append("MySQL user names are at most 32 characters long.") }
        if draft.name.host.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append("Enter the host the account connects from, or % for anywhere.")
        } else if draft.name.host.count > 255 {
            problems.append("MySQL host names are at most 255 characters long.")
        }
        if existing == nil, let reservation = MySQLPrivileges.reservation(of: draft.name, server: server) {
            problems.append(reservation.explanation(for: draft.name))
        }
        let newPassword = draft.password.flatMap { $0.isEmpty ? nil : $0 }
        if draft.kind == .user {
            switch draft.authentication {
            case .password(let plugin):
                if !plugin.usesPassword {
                    problems.append("Choose caching_sha2_password or mysql_native_password to sign in with a password.")
                } else if existing == nil, newPassword == nil {
                    problems.append("Enter a password for the new account.")
                } else if let existing, existing.plugin != plugin, newPassword == nil {
                    problems.append("Changing how the account signs in needs a new password.")
                }
            case .awsIAM:
                if !server.isAurora {
                    problems.append("IAM database authentication is Amazon Aurora’s; this MySQL server doesn’t have AWSAuthenticationPlugin.")
                }
            case .none:
                if existing == nil { problems.append("Choose how the new account signs in: a password, or IAM database authentication on Amazon Aurora.") }
            }
            if draft.retainsCurrentPassword {
                if !server.isAtLeast(8, 0, 14) {
                    problems.append("Keeping the current password as a second one needs MySQL 8.0.14 or later.")
                } else if newPassword == nil {
                    problems.append("Keeping the current password as a second one needs a new password.")
                } else if let existing, case .password(let plugin) = draft.authentication, existing.plugin != plugin {
                    problems.append("MySQL can’t keep the current password while the account changes how it signs in.")
                } else if existing == nil {
                    problems.append("A new account has no current password to keep.")
                }
            }
            if draft.discardsOldPassword, existing?.hasSecondaryPassword != true {
                problems.append("The account has no second password to discard.")
            }
        }
        let options = draft.passwordOptions
        if case .days(let days) = options.lifetime, !(1...65_535).contains(days) {
            problems.append("A password lifetime is a number of days from 1 to 65,535.")
        }
        if let history = options.history, history < 0 { problems.append("Password history can’t be negative.") }
        if let days = options.reuseIntervalDays, days < 0 { problems.append("The password reuse interval can’t be negative.") }
        if options.requiresCurrent != (existing?.passwordOptions.requiresCurrent ?? .serverDefault), !server.isAtLeast(8, 0, 13) {
            problems.append("Asking for the current password needs MySQL 8.0.13 or later.")
        }
        let lockChanged = options.failedLoginAttempts != (existing?.passwordOptions.failedLoginAttempts ?? 0)
            || options.lockTime != (existing?.passwordOptions.lockTime ?? .days(0))
        if lockChanged, !server.isAtLeast(8, 0, 19) {
            problems.append("Locking an account after failed sign-ins needs MySQL 8.0.19 or later.")
        }
        if !(0...32_767).contains(options.failedLoginAttempts) { problems.append("Failed sign-ins before locking is a number from 0 to 32,767.") }
        if case .days(let days) = options.lockTime, !(0...32_767).contains(days) { problems.append("The lock time is a number of days from 0 to 32,767.") }
        let limits = draft.limits
        if limits.queriesPerHour < 0 || limits.updatesPerHour < 0 || limits.connectionsPerHour < 0 || limits.userConnections < 0 {
            problems.append("Resource limits can’t be negative.")
        }
        if (draft.comment ?? "") != (existing?.comment ?? ""), !server.isAtLeast(8, 0, 21) {
            problems.append("Account comments need MySQL 8.0.21 or later.")
        }
        let granted = Set(draft.roles.map(\.role))
        let missing = draft.defaultRoles.filter { !granted.contains($0) }
        if !missing.isEmpty {
            problems.append("Default roles must be granted to the account first: " + Admin.list(missing.map(\.description)) + (missing.count == 1 ? " isn’t." : " aren’t."))
        }
        if draft.roles.contains(where: { $0.role == draft.name }) { problems.append("An account can’t be granted to itself.") }
        return problems
    }

    // MARK: Writing accounts

    /// CREATE USER with every option the draft sets (or CREATE ROLE), then its roles and default roles, then `PASSWORD
    /// EXPIRE` when asked. The password is one of the change’s secrets.
    static func create(_ draft: MySQLAccountDraft, server: MySQLServerInfo) -> MySQLServerAdminChange {
        let account = draft.name.sqlName
        var change = MySQLServerAdminChange(privilegeAdvice: accountAdvice(server))
        if draft.kind == .role {
            change.statements.append("CREATE ROLE " + account)
            if let comment = draft.comment, !comment.isEmpty, server.isAtLeast(8, 0, 21) {
                change.statements.append("ALTER USER \(account) COMMENT " + Admin.literal(comment, server: server))
            }
        } else {
            var clauses: [String] = []
            switch draft.authentication {
            case .password(let plugin):
                if let password = draft.password, !password.isEmpty {
                    let secret = Admin.literal(password, server: server)
                    change.secrets.append(secret)
                    clauses.append("IDENTIFIED WITH \(plugin.pluginName) BY \(secret)")
                } else {
                    // Without BY, MySQL would make the account with an empty password.
                    change.refusal = "Enter a password for the new account."
                }
            case .awsIAM:
                clauses.append("IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'")
                change.notes.append(iamNote)
            case .none:
                change.refusal = "Choose how the new account signs in: a password, or IAM database authentication on Amazon Aurora."
            }
            if draft.tls != .none { clauses.append(tlsClause(draft.tls, server: server)) }
            let limits = limitsClause(draft.limits, from: MySQLResourceLimits())
            if !limits.isEmpty { clauses.append(limits) }
            clauses += passwordClauses(draft.passwordOptions, from: MySQLPasswordOptions(), server: server)
            if draft.isLocked { clauses.append("ACCOUNT LOCK") }
            if let comment = draft.comment, !comment.isEmpty, server.isAtLeast(8, 0, 21) { clauses.append("COMMENT " + Admin.literal(comment, server: server)) }
            change.statements.append((["CREATE USER " + account] + clauses).joined(separator: " "))
        }
        change.statements += roleStatements(for: draft.name, from: [], to: draft.roles, defaults: [], to: draft.defaultRoles, isRole: draft.kind == .role)
        if draft.kind == .user, draft.expiresPasswordNow { change.statements.append("ALTER USER \(account) PASSWORD EXPIRE") }
        return change
    }

    /// The statements that take an account to the draft: RENAME USER first, then one ALTER USER with each changed option
    /// (how it signs in or a new password, with REPLACE and RETAIN CURRENT PASSWORD as asked, TLS, limits, password
    /// rules, the lock, the comment), DISCARD OLD PASSWORD, the roles and default roles, and PASSWORD EXPIRE last. Empty
    /// when nothing changed.
    static func alter(_ account: MySQLAccount, to draft: MySQLAccountDraft, server: MySQLServerInfo) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange(privilegeAdvice: accountAdvice(server))
        if draft.name != account.name {
            change.statements.append("RENAME USER \(account.name.sqlName) TO \(draft.name.sqlName)")
            change.notes.append("Views, routines, triggers and events whose DEFINER is \(account.name.description) keep that name, so they stop working until their DEFINER is changed.")
        }
        let name = draft.name.sqlName
        var clauses: [String] = []
        let newPassword = draft.password.flatMap { $0.isEmpty ? nil : $0 }
        if draft.kind == .user {
            switch draft.authentication {
            case .password(let plugin):
                if plugin != account.plugin {
                    if let newPassword {
                        let secret = Admin.literal(newPassword, server: server)
                        change.secrets.append(secret)
                        clauses.append("IDENTIFIED WITH \(plugin.pluginName) BY \(secret)")
                    } else {
                        change.refusal = "Changing how the account signs in needs a new password."
                    }
                } else if let newPassword {
                    let secret = Admin.literal(newPassword, server: server)
                    change.secrets.append(secret)
                    var clause = "IDENTIFIED BY \(secret)"
                    if let current = draft.currentPassword, !current.isEmpty {
                        let currentSecret = Admin.literal(current, server: server)
                        change.secrets.append(currentSecret)
                        clause += " REPLACE \(currentSecret)"
                    }
                    if draft.retainsCurrentPassword { clause += " RETAIN CURRENT PASSWORD" }
                    clauses.append(clause)
                }
            case .awsIAM:
                if account.plugin != .awsIAM {
                    clauses.append("IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'")
                    change.notes.append(iamNote)
                }
            case .none:
                break
            }
        }
        if draft.tls != account.tls { clauses.append(tlsClause(draft.tls, server: server)) }
        let limits = limitsClause(draft.limits, from: account.limits)
        if !limits.isEmpty { clauses.append(limits) }
        clauses += passwordClauses(draft.passwordOptions, from: account.passwordOptions, server: server)
        if draft.isLocked != account.isLocked { clauses.append(draft.isLocked ? "ACCOUNT LOCK" : "ACCOUNT UNLOCK") }
        if (draft.comment ?? "") != (account.comment ?? ""), server.isAtLeast(8, 0, 21) {
            clauses.append("COMMENT " + Admin.literal(draft.comment ?? "", server: server))
        }
        if !clauses.isEmpty { change.statements.append((["ALTER USER " + name] + clauses).joined(separator: " ")) }
        if draft.kind == .user, draft.discardsOldPassword { change.statements.append("ALTER USER \(name) DISCARD OLD PASSWORD") }
        change.statements += roleStatements(for: draft.name, from: account.roles, to: draft.roles, defaults: account.defaultRoles, to: draft.defaultRoles,
                                            isRole: draft.kind == .role)
        if draft.kind == .user, draft.expiresPasswordNow { change.statements.append("ALTER USER \(name) PASSWORD EXPIRE") }
        return change
    }

    /// DROP USER, or DROP ROLE for a role.
    static func drop(_ account: MySQLAccount) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange(statements: [(account.isRole ? "DROP ROLE " : "DROP USER ") + account.name.sqlName])
        if account.isRole {
            if !account.members.isEmpty {
                change.notes.append("The role is taken from the \(account.members.count == 1 ? "account" : "\(account.members.count) accounts") it’s granted to.")
            }
        } else {
            change.notes.append("Objects the account made stay. If it’s the DEFINER of views, routines, triggers or events, MySQL refuses to drop it unless this account may set any definer (SET_USER_ID, or SET_ANY_DEFINER from MySQL 8.2), and those objects stop working.")
        }
        return change
    }

    /// `ALTER USER … ACCOUNT LOCK` or `ACCOUNT UNLOCK`.
    static func lock(_ name: MySQLAccountName, locked: Bool, server: MySQLServerInfo) -> MySQLServerAdminChange {
        MySQLServerAdminChange(statements: ["ALTER USER \(name.sqlName) ACCOUNT \(locked ? "LOCK" : "UNLOCK")"], privilegeAdvice: accountAdvice(server))
    }

    /// `ALTER USER … PASSWORD EXPIRE`.
    static func expirePassword(_ name: MySQLAccountName, server: MySQLServerInfo) -> MySQLServerAdminChange {
        MySQLServerAdminChange(statements: ["ALTER USER \(name.sqlName) PASSWORD EXPIRE"],
                         notes: ["The account can sign in only to change its password until it does."], privilegeAdvice: accountAdvice(server))
    }

    /// The REQUIRE clause.
    static func tlsClause(_ requirement: MySQLTLSRequirement, server: MySQLServerInfo) -> String {
        switch requirement {
        case .none: return "REQUIRE NONE"
        case .ssl: return "REQUIRE SSL"
        case .x509: return "REQUIRE X509"
        case .specified(let issuer, let subject, let cipher):
            var parts: [String] = []
            if let issuer, !issuer.isEmpty { parts.append("ISSUER " + Admin.literal(issuer, server: server)) }
            if let subject, !subject.isEmpty { parts.append("SUBJECT " + Admin.literal(subject, server: server)) }
            if let cipher, !cipher.isEmpty { parts.append("CIPHER " + Admin.literal(cipher, server: server)) }
            return parts.isEmpty ? "REQUIRE X509" : "REQUIRE " + parts.joined(separator: " AND ")
        }
    }

    /// The WITH clause for the limits that differ from `old`; empty when none do.
    static func limitsClause(_ limits: MySQLResourceLimits, from old: MySQLResourceLimits) -> String {
        var parts: [String] = []
        if limits.queriesPerHour != old.queriesPerHour { parts.append("MAX_QUERIES_PER_HOUR \(max(limits.queriesPerHour, 0))") }
        if limits.updatesPerHour != old.updatesPerHour { parts.append("MAX_UPDATES_PER_HOUR \(max(limits.updatesPerHour, 0))") }
        if limits.connectionsPerHour != old.connectionsPerHour { parts.append("MAX_CONNECTIONS_PER_HOUR \(max(limits.connectionsPerHour, 0))") }
        if limits.userConnections != old.userConnections { parts.append("MAX_USER_CONNECTIONS \(max(limits.userConnections, 0))") }
        return parts.isEmpty ? "" : "WITH " + parts.joined(separator: " ")
    }

    /// The password options that differ from `old`, each as ALTER USER and CREATE USER write it. Failed-login locking
    /// is left out before MySQL 8.0.19, and the current-password rule before 8.0.13.
    static func passwordClauses(_ options: MySQLPasswordOptions, from old: MySQLPasswordOptions, server: MySQLServerInfo) -> [String] {
        var clauses: [String] = []
        if options.lifetime != old.lifetime {
            switch options.lifetime {
            case .serverDefault: clauses.append("PASSWORD EXPIRE DEFAULT")
            case .never: clauses.append("PASSWORD EXPIRE NEVER")
            case .days(let days): clauses.append("PASSWORD EXPIRE INTERVAL \(days) DAY")
            }
        }
        if options.history != old.history { clauses.append("PASSWORD HISTORY " + (options.history.map { String(max($0, 0)) } ?? "DEFAULT")) }
        if options.reuseIntervalDays != old.reuseIntervalDays {
            clauses.append("PASSWORD REUSE INTERVAL " + (options.reuseIntervalDays.map { "\(max($0, 0)) DAY" } ?? "DEFAULT"))
        }
        if options.requiresCurrent != old.requiresCurrent, server.isAtLeast(8, 0, 13) {
            switch options.requiresCurrent {
            case .serverDefault: clauses.append("PASSWORD REQUIRE CURRENT DEFAULT")
            case .required: clauses.append("PASSWORD REQUIRE CURRENT")
            case .optional: clauses.append("PASSWORD REQUIRE CURRENT OPTIONAL")
            }
        }
        if server.isAtLeast(8, 0, 19) {
            if options.failedLoginAttempts != old.failedLoginAttempts { clauses.append("FAILED_LOGIN_ATTEMPTS \(max(options.failedLoginAttempts, 0))") }
            if options.lockTime != old.lockTime {
                switch options.lockTime {
                case .days(let days): clauses.append("PASSWORD_LOCK_TIME \(max(days, 0))")
                case .unbounded: clauses.append("PASSWORD_LOCK_TIME UNBOUNDED")
                }
            }
        }
        return clauses
    }

    /// The statements that take an account’s roles from `old` to `new` and its default roles from `oldDefaults` to
    /// `newDefaults`: REVOKE for roles taken away (and for those losing the admin option, which MySQL can only take
    /// away with the role), GRANT for roles added (those with the admin option in a statement of their own), then SET
    /// DEFAULT ROLE when the defaults changed (a role can be a default only once granted). Roles have no default roles.
    static func roleStatements(for account: MySQLAccountName, from old: [MySQLRoleGrant], to new: [MySQLRoleGrant], defaults oldDefaults: [MySQLAccountName],
                               to newDefaults: [MySQLAccountName], isRole: Bool) -> [String] {
        var statements: [String] = []
        let oldByRole = Dictionary(old.map { ($0.role, $0.withAdminOption) }, uniquingKeysWith: { $0 || $1 })
        let newByRole = Dictionary(new.map { ($0.role, $0.withAdminOption) }, uniquingKeysWith: { $0 || $1 })
        // Taken away, or losing the admin option (which MySQL can only take away with the role).
        let revoked = oldByRole.keys.filter { role in
            guard let admin = newByRole[role] else { return true }
            return oldByRole[role] == true && !admin
        }.sorted()
        if !revoked.isEmpty { statements.append("REVOKE " + revoked.map(\.sqlName).joined(separator: ", ") + " FROM " + account.sqlName) }
        let revokedSet = Set(revoked)
        // New without the option, or granted again after losing it; and those gaining the option.
        let plain = newByRole.filter { !$0.value && (oldByRole[$0.key] == nil || revokedSet.contains($0.key)) }.map(\.key)
        let admin = newByRole.filter { $0.value && oldByRole[$0.key] != true }.map(\.key)
        if !plain.isEmpty { statements.append("GRANT " + plain.sorted().map(\.sqlName).joined(separator: ", ") + " TO " + account.sqlName) }
        if !admin.isEmpty {
            statements.append("GRANT " + admin.sorted().map(\.sqlName).joined(separator: ", ") + " TO " + account.sqlName + " WITH ADMIN OPTION")
        }
        if !isRole, Set(oldDefaults) != Set(newDefaults) {
            let roles = newDefaults.isEmpty ? "NONE" : newDefaults.sorted().map(\.sqlName).joined(separator: ", ")
            statements.append("SET DEFAULT ROLE \(roles) TO \(account.sqlName)")
        }
        return statements
    }

    /// The note an IAM user’s change carries.
    static let iamNote = "The account signs in only with IAM tokens, over TLS: an IAM policy must allow rds-db:connect for this user name on the cluster."

    /// The sentence for an account statement the server refuses for want of a privilege.
    static func accountAdvice(_ server: MySQLServerInfo) -> String {
        server.isAurora
            ? "Amazon Aurora’s master user can manage accounts with CREATE USER, ALTER USER, GRANT and the other account statements; this account lacks a privilege they need, or the account belongs to Aurora."
            : "Changing accounts needs CREATE USER (and to grant roles, ROLE_ADMIN or the roles with ADMIN OPTION), which this account doesn’t have."
    }

    // MARK: Writing privileges

    /// What’s wrong with a change of an account’s grants, each in a sentence: privileges at a level they don’t apply to,
    /// and on Amazon Aurora, privileges the master user can’t grant because it doesn’t have them.
    static func grantProblems(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo) -> [String] {
        var problems: [String] = []
        for grant in new where grant.grantee == grantee {
            let misplaced = grant.privileges.filter { !MySQLPrivileges.applies($0, to: grant.level.kind) }
            if !misplaced.isEmpty {
                let where_: String
                switch grant.level.kind {
                case .global: where_ = "the server"
                case .database: where_ = "a database"
                case .table: where_ = "a table"
                case .column: where_ = "a column"
                case .routine: where_ = "a routine"
                }
                problems.append(Admin.list(misplaced) + (misplaced.count == 1 ? " can’t be granted on " : " can’t be granted on ") + where_ + ".")
            }
        }
        if server.isAurora {
            let allowed = MySQLPrivileges.auroraMasterPrivileges(majorLine: server.auroraMajorVersion ?? 3)
            let before = Set(old.filter { $0.grantee == grantee }.flatMap(\.privileges))
            let added = MySQLPrivileges.ordered(new.filter { $0.grantee == grantee }.flatMap(\.privileges).filter { !before.contains($0) && !allowed.contains($0) })
            if !added.isEmpty {
                problems.append("Amazon Aurora doesn’t let its master user grant " + Admin.list(added, conjunction: "or")
                    + ": it can grant only the privileges rds_superuser_role has.")
            }
        }
        return problems
    }

    /// GRANT and REVOKE statements that take an account’s privileges from `old` to `new` (both may hold other accounts’
    /// grants, which are ignored): REVOKEs first (privileges taken away, then grant options), then GRANTs, level by
    /// level, column privileges together per table. A dynamic privilege losing its grant option is revoked and granted
    /// again without it, since MySQL keeps that option per privilege. A privilege an account keeps isn’t touched.
    static func grantChanges(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo) -> MySQLServerAdminChange {
        let before = FlatGrants(old, grantee: grantee)
        let after = FlatGrants(new, grantee: grantee)
        let account = grantee.sqlName
        var statements: [String] = []

        // Static privileges taken away, level by level; columns gathered per table.
        let levels = MySQLAccountStatements.orderedLevels(Set(before.privileges.keys).union(after.privileges.keys))
        var columnRevokes: [TableKey: [String: [String]]] = [:]
        var columnGrants: [TableKey: [String: [String]]] = [:]
        for level in levels {
            let removed = (before.privileges[level] ?? []).subtracting(after.privileges[level] ?? [])
            let added = (after.privileges[level] ?? []).subtracting(before.privileges[level] ?? [])
            if case .column(let database, let table, let column) = level {
                let key = TableKey(database: database, table: table)
                for privilege in removed { columnRevokes[key, default: [:]][privilege, default: []].append(column) }
                for privilege in added { columnGrants[key, default: [:]][privilege, default: []].append(column) }
                continue
            }
            if !removed.isEmpty {
                statements.append("REVOKE " + MySQLPrivileges.ordered(removed).joined(separator: ", ") + " ON \(level.onTarget) FROM \(account)")
            }
        }
        for key in columnRevokes.keys.sorted() {
            statements.append("REVOKE " + columnList(columnRevokes[key] ?? [:]) + " ON " + MySQLServerAdmin.quote(database: key.database, name: key.table) + " FROM " + account)
        }
        // Grant options taken away.
        for level in MySQLAccountStatements.orderedLevels(before.grantOption.subtracting(after.grantOption)) {
            statements.append("REVOKE GRANT OPTION ON \(level.onTarget) FROM \(account)")
        }
        let globalOptionRevoked = before.grantOption.contains(.global) && !after.grantOption.contains(.global)
        // Dynamic privileges taken away, or losing their grant option.
        let dynamicRevokes = before.dynamic.keys.filter { privilege in
            guard let option = after.dynamic[privilege] else { return true }
            return before.dynamic[privilege] == true && !option
        }.sorted()
        if !dynamicRevokes.isEmpty { statements.append("REVOKE " + dynamicRevokes.joined(separator: ", ") + " ON *.* FROM \(account)") }

        // Static privileges added, with the grant option where it’s new.
        for level in levels {
            guard level.kind != .column else { continue }
            let added = (after.privileges[level] ?? []).subtracting(before.privileges[level] ?? [])
            let optionAdded = after.grantOption.contains(level) && !before.grantOption.contains(level)
            if !added.isEmpty {
                statements.append("GRANT " + MySQLPrivileges.ordered(added).joined(separator: ", ") + " ON \(level.onTarget) TO \(account)"
                    + (optionAdded ? " WITH GRANT OPTION" : ""))
            } else if optionAdded {
                statements.append("GRANT GRANT OPTION ON \(level.onTarget) TO \(account)")
            }
        }
        for level in MySQLAccountStatements.orderedLevels(after.grantOption.subtracting(before.grantOption)) where !levels.contains(level) {
            statements.append("GRANT GRANT OPTION ON \(level.onTarget) TO \(account)")
        }
        for key in columnGrants.keys.sorted() {
            statements.append("GRANT " + columnList(columnGrants[key] ?? [:]) + " ON " + MySQLServerAdmin.quote(database: key.database, name: key.table) + " TO " + account)
        }
        // Dynamic privileges added, gaining the option, revoked above to drop it, or (after the server’s grant option was
        // taken away) keeping theirs.
        let revokedSet = Set(dynamicRevokes)
        var plain: [String] = []
        var grantable: [String] = []
        for (privilege, option) in after.dynamic {
            let had = before.dynamic[privilege]
            if had == nil || revokedSet.contains(privilege) || (option && had != true) || (option && globalOptionRevoked) {
                if option { grantable.append(privilege) } else { plain.append(privilege) }
            }
        }
        if !plain.isEmpty { statements.append("GRANT " + plain.sorted().joined(separator: ", ") + " ON *.* TO \(account)") }
        if !grantable.isEmpty { statements.append("GRANT " + grantable.sorted().joined(separator: ", ") + " ON *.* TO \(account) WITH GRANT OPTION") }

        return MySQLServerAdminChange(statements: statements, privilegeAdvice: grantAdvice(server))
    }

    /// `SELECT (a, b), UPDATE (a)`: each privilege with the columns it applies to, in MySQL’s order.
    private static func columnList(_ columnsByPrivilege: [String: [String]]) -> String {
        MySQLPrivileges.ordered(columnsByPrivilege.keys).map { privilege in
            privilege + " (" + (columnsByPrivilege[privilege] ?? []).sorted().map(MySQLServerAdmin.quote).joined(separator: ", ") + ")"
        }.joined(separator: ", ")
    }

    /// The sentence for a GRANT or REVOKE the server refuses for want of a privilege.
    static func grantAdvice(_ server: MySQLServerInfo) -> String {
        server.isAurora
            ? "Amazon Aurora’s master user can grant only the privileges rds_superuser_role has (SUPER, FILE, SHUTDOWN and SYSTEM_VARIABLES_ADMIN aren’t among them), and this account may lack some of those."
            : "Granting and revoking privileges needs them with the grant option (or CREATE USER to revoke), which this account doesn’t have."
    }

    /// Levels in a stable order: the server first, then databases, tables, columns and routines, each by name.
    static func orderedLevels(_ levels: Set<MySQLPrivilegeLevel>) -> [MySQLPrivilegeLevel] {
        func rank(_ level: MySQLPrivilegeLevel) -> Int {
            switch level.kind {
            case .global: 0
            case .database: 1
            case .table: 2
            case .column: 3
            case .routine: 4
            }
        }
        return levels.sorted { lhs, rhs in
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// A table, for gathering its columns’ privileges.
    struct TableKey: Hashable, Comparable {
        var database: String
        var table: String

        static func < (lhs: TableKey, rhs: TableKey) -> Bool {
            (lhs.database, lhs.table) < (rhs.database, rhs.table)
        }
    }

    /// One account’s grants as sets: static privileges per level (columns as levels of their own), the levels with
    /// the grant option, and dynamic privileges with whether each has the option.
    struct FlatGrants {
        var privileges: [MySQLPrivilegeLevel: Set<String>] = [:]
        var grantOption: Set<MySQLPrivilegeLevel> = []
        var dynamic: [String: Bool] = [:]

        init(_ grants: [MySQLGrant], grantee: MySQLAccountName) {
            for grant in grants where grant.grantee == grantee {
                let names = grant.privileges.map { $0.uppercased() }
                let statics = names.filter { !MySQLPrivileges.isDynamic($0) && $0 != "USAGE" }
                let dynamics = names.filter(MySQLPrivileges.isDynamic)
                if case .column(let database, let table, _) = grant.level {
                    privileges[grant.level, default: []].formUnion(statics)
                    if grant.withGrantOption { grantOption.insert(.table(database: database, table: table)) }
                    continue
                }
                if !statics.isEmpty { privileges[grant.level, default: []].formUnion(statics) }
                if grant.withGrantOption, !statics.isEmpty || dynamics.isEmpty { grantOption.insert(grant.level) }
                if grant.level == .global {
                    for privilege in dynamics { dynamic[privilege] = (dynamic[privilege] ?? false) || grant.withGrantOption }
                }
            }
            privileges = privileges.filter { !$0.value.isEmpty }
        }
    }
}

// MARK: Parsed grants

/// What SHOW GRANTS’ statements say: the account’s privileges as grants, the roles granted to it, PROXY grants, and the
/// partial revokes `partial_revokes` allows (privileges taken back from one database).
public struct MySQLParsedGrants: Hashable, Sendable {
    /// A role granted to an account, as a GRANT statement names both.
    public struct RoleGrant: Hashable, Sendable {
        public var grantee: MySQLAccountName
        public var grant: MySQLRoleGrant
    }

    public var grants: [MySQLGrant] = []
    public var roles: [RoleGrant] = []
    public var proxies: [MySQLProxyGrant] = []
    /// `REVOKE … ON db.* FROM …` lines: privileges held globally but taken back from one database.
    public var partialRevokes: [MySQLGrant] = []
    /// Statements PuggleDB couldn’t read, as they were.
    public var unread: [String] = []

    public init() {}
}

/// A PROXY grant: the grantee may act as the proxied account.
public struct MySQLProxyGrant: Hashable, Sendable {
    public var grantee: MySQLAccountName
    public var proxiedAccount: MySQLAccountName
    public var withGrantOption: Bool

    public init(grantee: MySQLAccountName, proxiedAccount: MySQLAccountName, withGrantOption: Bool = false) {
        self.grantee = grantee
        self.proxiedAccount = proxiedAccount
        self.withGrantOption = withGrantOption
    }
}
