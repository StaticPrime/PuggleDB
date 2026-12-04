import Foundation

/// MariaDB’s accounts. MariaDB keeps every user and role in `mysql.global_priv` as JSON (`mysql.user` is a view of it,
/// without its newer privileges), roles as accounts without a host, which statements name by their name alone, role
/// grants in `mysql.roles_mapping`, and one default role per user. Its account statements are its own: `IDENTIFIED VIA
/// plugin USING PASSWORD(…)`, `MAX_STATEMENT_TIME`, `SET DEFAULT ROLE … FOR`, one role per GRANT; and it has no password
/// history or reuse rules per account, no current-password rule, no second passwords, no comments and no mandatory roles.
/// SHOW GRANTS writes password hashes, which PuggleDB takes out before showing a line.
enum MariaDBAccounts {
    typealias Admin = MySQLServerAdmin
    typealias Row = MySQLServerAdmin.Row
    typealias Statements = MySQLAccountStatements

    // MARK: Reading accounts

    /// Every user and role from `mysql.global_priv`, without its authentication string (only whether it has one). An
    /// account with more than one way to sign in (`IDENTIFIED VIA ed25519 … OR mysql_native_password …`) shows the first.
    static let accountsQuery = """
        SELECT g.User AS user, g.Host AS host, JSON_VALUE(g.Priv, '$.plugin') AS plugin, JSON_VALUE(g.Priv, '$.auth_or[0].plugin') AS first_plugin,
        (IFNULL(JSON_VALUE(g.Priv, '$.authentication_string'), '') <> '' OR IFNULL(JSON_VALUE(g.Priv, '$.auth_or[0].authentication_string'), '') <> '') AS has_password,
        JSON_VALUE(g.Priv, '$.account_locked') AS locked, JSON_VALUE(g.Priv, '$.password_last_changed') AS password_changed,
        JSON_VALUE(g.Priv, '$.password_lifetime') AS lifetime, JSON_VALUE(g.Priv, '$.max_questions') AS max_questions,
        JSON_VALUE(g.Priv, '$.max_updates') AS max_updates, JSON_VALUE(g.Priv, '$.max_connections') AS max_connections,
        JSON_VALUE(g.Priv, '$.max_user_connections') AS max_user_connections, JSON_VALUE(g.Priv, '$.max_statement_time') AS max_statement_time,
        JSON_VALUE(g.Priv, '$.ssl_type') AS ssl_type, JSON_VALUE(g.Priv, '$.ssl_cipher') AS ssl_cipher, JSON_VALUE(g.Priv, '$.x509_issuer') AS x509_issuer,
        JSON_VALUE(g.Priv, '$.x509_subject') AS x509_subject, JSON_VALUE(g.Priv, '$.is_role') AS is_role, JSON_VALUE(g.Priv, '$.default_role') AS default_role
        FROM mysql.global_priv g ORDER BY g.User, g.Host
        """

    /// Which roles are granted to which users and roles.
    static let roleEdgesQuery = "SELECT User, Host, Role, Admin_option FROM mysql.roles_mapping ORDER BY User, Host, Role"

    static func accounts(session: any MySQLSession) async throws -> [MySQLAccount] {
        let server = session.server
        let refusal = Admin.refusal("Reading accounts", needs: "SELECT on the mysql system schema")
        let rows = try await Admin.rows(accountsQuery, session: session, refusal: refusal)
        let edges = try await Admin.rows(roleEdgesQuery, session: session, refusal: refusal)
        let isAmazonRDS = MySQLAmazonRDS.manages(session: session)
        return assemble(rows.map { account(from: $0, server: server, isAmazonRDS: isAmazonRDS) }, edges: edges)
    }

    /// An account from a row of `accountsQuery`, with its default role but without its roles (`assemble` adds those).
    /// A password last changed at 0 has expired; a lifetime of -1 or none is the server’s default.
    static func account(from row: Row, server: MySQLServerInfo, isAmazonRDS: Bool = false) -> MySQLAccount {
        let isRole = row.flag("is_role")
        let name = MySQLAccountName(user: row.string("user"), host: row.string("host"))
        let pluginName = row.trimmed("first_plugin") ?? row.trimmed("plugin") ?? "mysql_native_password"
        let plugin = isRole ? MySQLAuthenticationPlugin.other("") : MySQLAuthenticationPlugin(pluginName: pluginName)
        let lifetime: MySQLPasswordLifetime
        switch row.int("lifetime") {
        case nil, .some(-1): lifetime = .serverDefault
        case 0?: lifetime = .never
        case let days?: lifetime = .days(days)
        }
        let tls: MySQLTLSRequirement
        switch row.int("ssl_type") {
        case 1?: tls = .ssl
        case 2?: tls = .x509
        case 3?: tls = .specified(issuer: row.trimmed("x509_issuer"), subject: row.trimmed("x509_subject"), cipher: row.trimmed("ssl_cipher"))
        default: tls = .none
        }
        let limits = MySQLResourceLimits(queriesPerHour: row.int("max_questions") ?? 0, updatesPerHour: row.int("max_updates") ?? 0,
                                         connectionsPerHour: row.int("max_connections") ?? 0, userConnections: row.int("max_user_connections") ?? 0,
                                         statementSeconds: row.double("max_statement_time") ?? 0)
        return MySQLAccount(name: name, isRole: isRole, plugin: plugin, hasPassword: !isRole && plugin.usesPassword && row.flag("has_password"),
                            isLocked: !isRole && row.flag("locked"), isPasswordExpired: !isRole && row.double("password_changed") == 0,
                            passwordLastChanged: row.date("password_changed"), passwordOptions: MySQLPasswordOptions(lifetime: lifetime), limits: limits,
                            tls: tls, defaultRoles: row.trimmed("default_role").map { [MySQLAccountName(user: $0, host: "")] } ?? [],
                            reservation: MySQLPrivileges.reservation(of: name, server: server, isAmazonRDS: isAmazonRDS))
    }

    /// The accounts with their roles and members filled in, in name order.
    static func assemble(_ accounts: [MySQLAccount], edges: [Row]) -> [MySQLAccount] {
        var byName: [MySQLAccountName: MySQLAccount] = [:]
        for account in accounts { byName[account.name] = account }
        for edge in edges {
            let grantee = MySQLAccountName(user: edge.string("User"), host: edge.string("Host"))
            let role = MySQLAccountName(user: edge.string("Role"), host: "")
            byName[grantee]?.roles.append(MySQLRoleGrant(role: role, withAdminOption: edge.flag("Admin_option")))
            byName[role]?.members.append(grantee)
        }
        return byName.values.map { account in
            var account = account
            account.roles.sort { $0.role < $1.role }
            account.members.sort()
            return account
        }.sorted { $0.name < $1.name }
    }

    /// MariaDB’s own account, and on Amazon RDS the platform’s.
    static func reservation(of name: MySQLAccountName, isAmazonRDS: Bool) -> MySQLAccountReservation? {
        if name.user == "mariadb.sys", name.host == "localhost" { return .mariaDB }
        let isRDS = MySQLPrivileges.rdsReservedNames.contains { $0.caseInsensitiveCompare(name.user) == .orderedSame }
        return isAmazonRDS && isRDS ? .amazonRDS : nil
    }

    // MARK: Account settings

    static let settingsQuery = "SELECT @@default_password_lifetime AS lifetime, @@max_password_errors AS max_password_errors"

    /// The authentication and password validation plug-ins the server has active.
    static let pluginsQuery = "SELECT PLUGIN_NAME AS name, PLUGIN_TYPE AS type FROM information_schema.PLUGINS "
        + "WHERE PLUGIN_TYPE IN ('AUTHENTICATION', 'PASSWORD VALIDATION') AND PLUGIN_STATUS = 'ACTIVE'"

    /// The simple_password_check plug-in’s minimum length, when it’s installed.
    static let minimumLengthQuery = "SHOW GLOBAL VARIABLES LIKE 'simple\\_password\\_check\\_minimal\\_length'"

    static func settings(session: any MySQLSession) async throws -> MySQLAccountSettings {
        let row = try await Admin.rows(settingsQuery, session: session).first
        let plugins = try? await Admin.rows(pluginsQuery, session: session)
        let length = (try? await Admin.rows(minimumLengthQuery, session: session)) ?? []
        return settings(from: row, plugins: plugins, minimumLength: length)
    }

    /// The settings from their rows: mysql_native_password is what new accounts get; a `max_password_errors` of
    /// 4,294,967,295 (the default) means no limit.
    static func settings(from row: Row?, plugins: [Row]?, minimumLength: [Row] = []) -> MySQLAccountSettings {
        func names(_ type: String) -> [String] {
            (plugins ?? []).filter { $0.string("type").uppercased() == type }.map { $0.string("name") }.filter { !$0.isEmpty }
        }
        let validators = names("PASSWORD VALIDATION")
        let length = Statements.variables(minimumLength)["simple_password_check_minimal_length"].flatMap { Int($0) }
        let errors = row?.int64("max_password_errors").flatMap { $0 > 0 && $0 < 4_294_967_295 ? Int($0) : nil }
        return MySQLAccountSettings(defaultPasswordLifetime: row?.int("lifetime") ?? 0, defaultPlugin: .native, validatesPasswords: !validators.isEmpty,
                                    minimumPasswordLength: validators.contains("simple_password_check") ? length : nil,
                                    activePlugins: plugins.map { _ in Set(names("AUTHENTICATION")) }, maxPasswordErrors: errors)
    }

    /// mysql_native_password first, then ed25519 and parsec when the server has them active (`settings` read them), and
    /// on Amazon RDS IAM database authentication.
    static func authenticationChoices(server: MySQLServerInfo, settings: MySQLAccountSettings?) -> [MySQLAuthenticationPlugin] {
        var choices: [MySQLAuthenticationPlugin] = [.native]
        if let plugins = settings?.activePlugins {
            if plugins.contains(MySQLAuthenticationPlugin.ed25519.pluginName) { choices.append(.ed25519) }
            if plugins.contains(MySQLAuthenticationPlugin.parsec.pluginName) { choices.append(.parsec) }
        }
        if server.isAmazonRDS { choices.append(.awsIAM) }
        return choices
    }

    // MARK: Problems

    /// The longest user or role name MariaDB takes.
    static let longestName = 128

    static func problems(_ draft: MySQLAccountDraft, existing: MySQLAccount?, server: MySQLServerInfo, settings: MySQLAccountSettings?) -> [String] {
        if let existing, let reservation = existing.reservation { return [reservation.explanation(for: existing.name)] }
        var problems: [String] = []
        let user = draft.name.user
        let isRole = draft.kind == .role
        if user.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append(isRole ? "Enter the role’s name." : "Enter the account’s user name.")
        } else if user.count > longestName {
            problems.append("MariaDB user and role names are at most \(longestName) characters long.")
        }
        if isRole {
            if ["NONE", "PUBLIC"].contains(user.uppercased()) { problems.append("\(user) is one of MariaDB’s own words for roles; give the role another name.") }
            if let existing, existing.name.user != user { problems.append(renameRoleRefusal) }
        } else if draft.name.host.trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append("Enter the host the account connects from, or % for anywhere.")
        } else if draft.name.host.count > 255 {
            problems.append("MariaDB host names are at most 255 characters long.")
        }
        if existing == nil, let reservation = MySQLPrivileges.reservation(of: draft.name, server: server) {
            problems.append(reservation.explanation(for: draft.name))
        }
        let newPassword = draft.password.flatMap { $0.isEmpty ? nil : $0 }
        if !isRole {
            switch draft.authentication {
            case .password(let plugin):
                let choices = authenticationChoices(server: server, settings: settings)
                let setsPlugin = existing == nil || newPassword != nil || existing?.plugin != plugin
                if !plugin.usesPassword || plugin == .cachingSHA2 || plugin == .sha256 {
                    problems.append("Choose mysql_native_password, ed25519 or parsec to sign in with a password.")
                } else if setsPlugin, plugin != .native, settings?.activePlugins != nil, !choices.contains(plugin) {
                    problems.append("This server doesn’t have the \(plugin.pluginName) plug-in active. Choose mysql_native_password, or install \(plugin.pluginName) first.")
                } else if existing == nil, newPassword == nil {
                    problems.append("Enter a password for the new account.")
                } else if let existing, existing.plugin != plugin, newPassword == nil {
                    problems.append("Changing how the account signs in needs a new password.")
                }
            case .awsIAM:
                if !server.isAmazonRDS, existing?.plugin != .awsIAM {
                    problems.append("IAM database authentication is Amazon RDS’s; this MariaDB server doesn’t have AWSAuthenticationPlugin.")
                }
            case .none:
                if existing == nil { problems.append(Statements.chooseSignIn(server)) }
            }
            if draft.retainsCurrentPassword || draft.discardsOldPassword {
                problems.append("MariaDB keeps one password per account, so it can’t keep the current one as a second password.")
            }
        }
        let options = draft.passwordOptions
        let old = existing?.passwordOptions ?? MySQLPasswordOptions()
        if case .days(let days) = options.lifetime, !(1...65_535).contains(days) {
            problems.append("A password lifetime is a number of days from 1 to 65,535.")
        }
        if options.history != old.history || options.reuseIntervalDays != old.reuseIntervalDays {
            problems.append("MariaDB keeps no password history per account: its password_reuse_check plug-in refuses old passwords for every account.")
        }
        if options.requiresCurrent != old.requiresCurrent { problems.append("MariaDB doesn’t ask for the current password when one changes.") }
        if options.failedLoginAttempts != old.failedLoginAttempts || options.lockTime != old.lockTime {
            problems.append("MariaDB doesn’t lock one account after failed sign-ins: max_password_errors blocks any account after that many wrong passwords in a row.")
        }
        let limits = draft.limits
        if limits.queriesPerHour < 0 || limits.updatesPerHour < 0 || limits.connectionsPerHour < 0 || limits.userConnections < 0 || limits.statementSeconds < 0 {
            problems.append("Resource limits can’t be negative.")
        }
        if (draft.comment ?? "") != (existing?.comment ?? "") { problems.append("MariaDB accounts have no comments.") }
        let granted = Set(draft.roles.map(\.role.user))
        let missing = draft.defaultRoles.filter { !granted.contains($0.user) }
        if !missing.isEmpty {
            problems.append("A default role must be granted to the account first: " + Admin.list(missing.map(\.user)) + (missing.count == 1 ? " isn’t." : " aren’t."))
        }
        if !isRole, draft.defaultRoles.count > 1 { problems.append("MariaDB turns on one default role at sign-in: choose one.") }
        if draft.roles.contains(where: { $0.role.user == user && (isRole || $0.role.host == draft.name.host) }) {
            problems.append("An account can’t be granted to itself.")
        }
        return problems
    }

    static let renameRoleRefusal = "MariaDB can’t rename a role. Create one with the new name, grant it what this one has, then drop this one."

    // MARK: Writing accounts

    /// A user as MariaDB’s statements name it, or a role by its name alone.
    static func sqlName(_ name: MySQLAccountName, isRole: Bool) -> String {
        isRole || name.host.isEmpty ? Admin.quote(name.user) : name.sqlName
    }

    /// CREATE USER with every option the draft sets (or CREATE ROLE), then its roles and default role, then `PASSWORD
    /// EXPIRE` when asked. The password is one of the change’s secrets.
    static func create(_ draft: MySQLAccountDraft, server: MySQLServerInfo, settings: MySQLAccountSettings?) -> MySQLServerAdminChange {
        let isRole = draft.kind == .role
        let account = sqlName(draft.name, isRole: isRole)
        let shown = isRole ? draft.name.user : draft.name.description
        var change = MySQLServerAdminChange(privilegeAdvice: accountAdvice(server), errorAdvice: [
            Statements.operationFailed: "The server already has a user or role named \(shown). Give the new one another name or host, or change that one in Accounts and Roles.",
            Statements.passwordRefused: passwordRefusal(settings),
        ])
        if isRole {
            change.statements.append("CREATE ROLE " + account)
            change.notes.append("MariaDB grants a new role to the account that creates it, with the admin option.")
        } else {
            var clauses: [String] = []
            switch draft.authentication {
            case .password(let plugin):
                if let password = draft.password, !password.isEmpty {
                    let secret = Admin.literal(password, server: server)
                    change.secrets.append(secret)
                    clauses.append(identified(plugin, secret: secret))
                } else {
                    change.refusal = "Enter a password for the new account."
                }
            case .awsIAM:
                clauses.append(iamClause)
                change.notes.append(iamNote)
            case .none:
                change.refusal = Statements.chooseSignIn(server)
            }
            if draft.tls != .none { clauses.append(Statements.tlsClause(draft.tls, server: server)) }
            let limits = limitsClause(draft.limits, from: MySQLResourceLimits())
            if !limits.isEmpty { clauses.append(limits) }
            if draft.isLocked { clauses.append("ACCOUNT LOCK") }
            clauses += passwordClauses(draft.passwordOptions, from: MySQLPasswordOptions())
            change.statements.append((["CREATE USER " + account] + clauses).joined(separator: " "))
        }
        change.statements += roleStatements(for: draft.name, from: [], to: draft.roles, defaults: [], to: draft.defaultRoles, isRole: isRole)
        if !isRole, draft.expiresPasswordNow { change.statements.append("ALTER USER \(account) PASSWORD EXPIRE") }
        return change
    }

    /// RENAME USER first (MariaDB can’t rename a role), then one ALTER USER with each changed option (how it signs in or a
    /// new password, TLS, limits, the lock, the password’s lifetime), the roles and default role, and PASSWORD EXPIRE last.
    /// Empty when nothing changed. MariaDB writes an account whose user name isn’t ASCII another way in mysql.procs_priv,
    /// as MySQL does (`MySQLAccountStatements.routineTableSpelling`): renaming one grants its privileges on routines,
    /// among `routineGrants`, again to the new name, and removes the rows RENAME USER leaves when `accounts` show that no
    /// account has that spelling.
    static func alter(_ account: MySQLAccount, to draft: MySQLAccountDraft, server: MySQLServerInfo, settings: MySQLAccountSettings?,
                      routineGrants: [MySQLGrant] = [], accounts: [MySQLAccountName]? = nil) -> MySQLServerAdminChange {
        let isRole = draft.kind == .role
        var change = accountChange(account.name, isRole: isRole, server: server)
        change.errorAdvice[Statements.passwordRefused] = passwordRefusal(settings)
        if draft.name != account.name {
            if isRole {
                change.refusal = renameRoleRefusal
                return change
            }
            change.errorAdvice[Statements.operationFailed] = "The server couldn’t rename \(account.name.description): it isn’t there any more (dropped or renamed since the list was read), "
                + "or there’s already a user named \(draft.name.description)."
            change.statements.append("RENAME USER \(account.name.sqlName) TO \(draft.name.sqlName)")
            change.notes.append("Views, routines, triggers and events whose DEFINER is \(account.name.description) keep that name, so they stop working until their DEFINER is changed.")
            if let written = Statements.routineTableSpelling(of: account.name) {
                let regranted = grantChanges(for: draft.name, from: [], to: routineGrants.compactMap { grant in
                    guard grant.grantee == account.name, grant.level.kind == .routine else { return nil }
                    var grant = grant
                    grant.grantee = draft.name
                    return grant
                }, server: server)
                change.statements += regranted.statements
                let removes = written != draft.name && accounts.map { !$0.contains(written) } ?? false
                if removes { change.statements.append("DROP USER IF EXISTS \(written.sqlName)") }
                var note = "MariaDB keeps \(account.name.description)’s privileges on routines under a misspelling of its name, \(written.description), "
                    + "which RENAME USER leaves behind: "
                note += regranted.isEmpty ? "" : "they’re granted again to \(draft.name.description)" + (removes ? ", and " : ".")
                note += removes ? "the misspelled rows are removed." : ""
                if !regranted.isEmpty || removes { change.notes.append(note) }
            }
        }
        let name = sqlName(draft.name, isRole: isRole)
        var clauses: [String] = []
        let newPassword = draft.password.flatMap { $0.isEmpty ? nil : $0 }
        if !isRole {
            switch draft.authentication {
            case .password(let plugin):
                if let newPassword {
                    let secret = Admin.literal(newPassword, server: server)
                    change.secrets.append(secret)
                    clauses.append(identified(plugin, secret: secret))
                } else if plugin != account.plugin {
                    change.refusal = "Changing how the account signs in needs a new password."
                }
            case .awsIAM:
                if account.plugin != .awsIAM {
                    clauses.append(iamClause)
                    change.notes.append(iamNote)
                }
            case .none:
                break
            }
            if draft.tls != account.tls { clauses.append(Statements.tlsClause(draft.tls, server: server)) }
            let limits = limitsClause(draft.limits, from: account.limits)
            if !limits.isEmpty { clauses.append(limits) }
            if draft.isLocked != account.isLocked { clauses.append(draft.isLocked ? "ACCOUNT LOCK" : "ACCOUNT UNLOCK") }
            clauses += passwordClauses(draft.passwordOptions, from: account.passwordOptions)
        }
        if !clauses.isEmpty { change.statements.append((["ALTER USER " + name] + clauses).joined(separator: " ")) }
        change.statements += roleStatements(for: draft.name, from: account.roles, to: draft.roles, defaults: account.defaultRoles, to: draft.defaultRoles,
                                            isRole: isRole)
        if !isRole, draft.expiresPasswordNow { change.statements.append("ALTER USER \(name) PASSWORD EXPIRE") }
        if !change.isEmpty, !isRole {
            var consequences: [String] = []
            if draft.name.user != account.name.user {
                consequences.append("once it’s renamed, new consoles and connecting again are refused until the connection’s settings have the user name \(draft.name.user).")
            } else if draft.name != account.name {
                consequences.append("once it’s renamed, new consoles and connecting again are refused unless \(draft.name.description) may connect from this Mac.")
            }
            if draft.isLocked, !account.isLocked { consequences.append(lockedConsequence) }
            if draft.expiresPasswordNow { consequences.append(expiredConsequence) }
            change.warnings = signedInWarnings(account.name, consequences.isEmpty ? ["the change applies to this connection too."] : consequences, server: server)
        }
        return change
    }

    /// DROP USER, or DROP ROLE for a role; for a user whose name isn’t ASCII, then what MariaDB leaves of it in
    /// mysql.procs_priv, when `accounts` show that no account has that spelling.
    static func drop(_ account: MySQLAccount, server: MySQLServerInfo, accounts: [MySQLAccountName]? = nil) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange(statements: [(account.isRole ? "DROP ROLE " : "DROP USER ") + sqlName(account.name, isRole: account.isRole)],
                                            privilegeAdvice: accountAdvice(server), errorAdvice: [Statements.operationFailed: goneAdvice(account.name, isRole: account.isRole)])
        if !account.isRole, let accounts, let left = Statements.routinePrivilegesLeftByDrop(of: account.name, isRole: false, accounts: accounts) {
            change.statements.append(left.statement)
            change.notes.append("MariaDB keeps the account’s privileges on routines under a misspelling of its name, \(left.spelling.description), "
                + "which DROP USER leaves behind: the second statement removes them.")
        }
        if account.isRole {
            if !account.members.isEmpty {
                change.notes.append("The role is taken from the \(account.members.count == 1 ? "account" : "\(account.members.count) accounts") it’s granted to.")
            }
        } else {
            change.warnings = signedInWarnings(account.name, ["once it’s dropped, new consoles and connecting again are refused."], server: server)
            change.notes.append("Objects the account made stay. Views, routines, triggers and events whose DEFINER it is stop working until their DEFINER is changed.")
        }
        return change
    }

    /// For a DROP USER made elsewhere: what `drop` removes after it, with a note that says why. Nil for a role, as `drop`
    /// has it.
    static func routinePrivilegesCleanup(afterDropping name: MySQLAccountName, isRole: Bool, accounts: [MySQLAccountName]) -> (statement: String, note: String)? {
        guard !isRole, let left = Statements.routinePrivilegesLeftByDrop(of: name, isRole: false, accounts: accounts) else { return nil }
        return (left.statement, "MariaDB keeps \(name.description)’s privileges on routines under a misspelling of its name, \(left.spelling.description), "
            + "which DROP USER leaves behind: \(left.statement) removes them.")
    }

    /// `IDENTIFIED VIA plugin USING PASSWORD(…)`: the server makes the plug-in’s hash of the password.
    static func identified(_ plugin: MySQLAuthenticationPlugin, secret: String) -> String {
        "IDENTIFIED VIA \(plugin.pluginName) USING PASSWORD(\(secret))"
    }

    /// An IAM user on Amazon RDS for MariaDB.
    static let iamClause = "IDENTIFIED VIA AWSAuthenticationPlugin USING 'RDS'"

    static let iamNote = "The account signs in only with IAM tokens, over TLS: an IAM policy must allow rds-db:connect for this user name on the instance."

    /// The WITH clause for the limits that differ from `old`, MAX_STATEMENT_TIME among them; empty when none do.
    static func limitsClause(_ limits: MySQLResourceLimits, from old: MySQLResourceLimits) -> String {
        var clause = Statements.limitsClause(limits, from: old)
        if limits.statementSeconds != old.statementSeconds {
            let part = "MAX_STATEMENT_TIME " + seconds(limits.statementSeconds)
            clause = clause.isEmpty ? "WITH " + part : clause + " " + part
        }
        return clause
    }

    /// Seconds as MariaDB takes them, to the microsecond, without trailing zeros: 3.5, 10.
    static func seconds(_ value: Double) -> String {
        var text = String(format: "%.6f", max(value, 0))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// The password’s lifetime when it differs from `old`: the only password rule MariaDB keeps per account.
    static func passwordClauses(_ options: MySQLPasswordOptions, from old: MySQLPasswordOptions) -> [String] {
        guard options.lifetime != old.lifetime else { return [] }
        switch options.lifetime {
        case .serverDefault: return ["PASSWORD EXPIRE DEFAULT"]
        case .never: return ["PASSWORD EXPIRE NEVER"]
        case .days(let days): return ["PASSWORD EXPIRE INTERVAL \(days) DAY"]
        }
    }

    /// The statements that take an account’s roles from `old` to `new` and its default role from `oldDefaults` to
    /// `newDefaults`: REVOKE for roles taken away, REVOKE ADMIN OPTION FOR those keeping the role without the option, a
    /// GRANT per role added or gaining the option (MariaDB grants one role per statement), then SET DEFAULT ROLE … FOR
    /// when the default changed. Roles have no default role.
    static func roleStatements(for account: MySQLAccountName, from old: [MySQLRoleGrant], to new: [MySQLRoleGrant], defaults oldDefaults: [MySQLAccountName],
                               to newDefaults: [MySQLAccountName], isRole: Bool) -> [String] {
        let grantee = sqlName(account, isRole: isRole)
        let oldByRole = Dictionary(old.map { ($0.role.user, $0.withAdminOption) }, uniquingKeysWith: { $0 || $1 })
        let newByRole = Dictionary(new.map { ($0.role.user, $0.withAdminOption) }, uniquingKeysWith: { $0 || $1 })
        var statements: [String] = []
        for role in oldByRole.keys.sorted() where newByRole[role] == nil {
            statements.append("REVOKE \(Admin.quote(role)) FROM \(grantee)")
        }
        for (role, admin) in oldByRole.sorted(by: { $0.key < $1.key }) where admin && newByRole[role] == false {
            statements.append("REVOKE ADMIN OPTION FOR \(Admin.quote(role)) FROM \(grantee)")
        }
        for (role, admin) in newByRole.sorted(by: { $0.key < $1.key }) {
            if oldByRole[role] == nil, !admin {
                statements.append("GRANT \(Admin.quote(role)) TO \(grantee)")
            } else if admin, oldByRole[role] != true {
                statements.append("GRANT \(Admin.quote(role)) TO \(grantee) WITH ADMIN OPTION")
            }
        }
        if !isRole, Set(oldDefaults.map(\.user)) != Set(newDefaults.map(\.user)) {
            statements.append("SET DEFAULT ROLE \(newDefaults.map(\.user).min().map(Admin.quote) ?? "NONE") FOR \(grantee)")
        }
        return statements
    }

    // MARK: Advice

    static func accountAdvice(_ server: MySQLServerInfo) -> String {
        server.isAmazonRDS
            ? "Amazon RDS’s master user can manage accounts with CREATE USER, ALTER USER, GRANT and the other account statements; this account lacks a privilege they need, or the account belongs to Amazon RDS."
            : "Changing accounts needs CREATE USER (and to grant a role, the role with ADMIN OPTION), which this account doesn’t have."
    }

    private static func accountChange(_ name: MySQLAccountName, isRole: Bool, server: MySQLServerInfo) -> MySQLServerAdminChange {
        MySQLServerAdminChange(privilegeAdvice: accountAdvice(server), errorAdvice: [Statements.operationFailed: goneAdvice(name, isRole: isRole)])
    }

    private static func goneAdvice(_ name: MySQLAccountName, isRole: Bool) -> String {
        "The server has no user or role named \(isRole ? name.user : name.description) any more: it was dropped or renamed since the list was read. Refresh the list."
    }

    private static func passwordRefusal(_ settings: MySQLAccountSettings?) -> String {
        let length = settings?.minimumPasswordLength.map { " It asks for at least \($0) characters, with letters in both cases, digits and other characters." } ?? ""
        return "The server refused the password: it doesn’t meet the server’s password policy." + (length.isEmpty ? " Choose a longer or more varied one." : length)
    }

    private static func signedInWarnings(_ name: MySQLAccountName, _ consequences: [String], server: MySQLServerInfo) -> [String] {
        Statements.isSignedIn(as: name, server: server) ? consequences.map { "You’re signed in as \(name.description): " + $0 } : []
    }

    private static let lockedConsequence = "once it’s locked, new consoles and connecting again are refused until another account unlocks it."
    private static let expiredConsequence = "once its password has expired, new consoles are refused until you disconnect, connect again and choose a new one."

    // MARK: Reading privileges

    /// The statements that read privileges for a filter: the server’s from `mysql.global_priv`’s bits, databases’ from
    /// `mysql.db` with MariaDB’s columns, and tables’, columns’ and routines’ as on MySQL.
    static func grantQueries(_ filter: Statements.GrantFilter, server: MySQLServerInfo) -> [(source: Statements.GrantSource, sql: String)] {
        func literal(_ text: String) -> String { Admin.literal(text, server: server) }
        func whereClause(_ conditions: [String]) -> String { conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ") }
        var account: [String] = []
        if case .account(let name) = filter { account = ["User = \(literal(name.user))", "Host = \(literal(name.host))"] }
        var queries: [(Statements.GrantSource, String)] = []
        for (source, sql) in Statements.grantQueries(filter, server: server) {
            switch source {
            case .user:
                queries.append((.user, "SELECT User, Host, JSON_VALUE(Priv, '$.access') AS access FROM mysql.global_priv" + whereClause(account)
                    + " ORDER BY User, Host"))
            case .globalGrants:
                continue
            case .database:
                var conditions = account
                if case .level(.database(let pattern)) = filter { conditions.append("Db = \(literal(pattern))") }
                let columns = MariaDBPrivileges.databaseColumns(server).map(\.column).joined(separator: ", ")
                queries.append((.database, "SELECT User, Host, Db, \(columns), Grant_priv FROM mysql.db" + whereClause(conditions) + " ORDER BY Db, User, Host"))
            case .table, .column, .routine:
                queries.append((source, sql))
            }
        }
        return queries
    }

    /// The grants in one privilege table’s rows, with MariaDB’s privilege names.
    static func grants(from rows: [Row], source: Statements.GrantSource, filter: Statements.GrantFilter = .all, server: MySQLServerInfo) -> [MySQLGrant] {
        func grantee(_ row: Row) -> MySQLAccountName { MySQLAccountName(user: row.string("User"), host: row.string("Host")) }
        switch source {
        case .user:
            return rows.compactMap { row in
                guard let access = row.uint64("access") else { return nil }
                let (privileges, option) = MariaDBPrivileges.privileges(fromAccess: access, server: server)
                guard !privileges.isEmpty || option else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .global, privileges: privileges, withGrantOption: option)
            }
        case .database:
            let columns = MariaDBPrivileges.databaseColumns(server)
            return rows.compactMap { row in
                let privileges = MariaDBPrivileges.ordered(columns.filter { row.flag($0.column) }.map(\.privilege))
                let option = row.flag("Grant_priv")
                guard !privileges.isEmpty || option else { return nil }
                return MySQLGrant(grantee: grantee(row), level: .database(row.string("Db")), privileges: privileges, withGrantOption: option)
            }
        case .globalGrants:
            return []
        case .table, .column, .routine:
            return Statements.grants(from: rows, source: source, filter: filter).map { grant in
                var grant = grant
                grant.privileges = MariaDBPrivileges.ordered(grant.privileges)
                return grant
            }
        }
    }

    static func readGrants(_ filter: Statements.GrantFilter, session: any MySQLSession) async throws -> [MySQLGrant] {
        let refusal = Admin.refusal("Reading privileges", needs: "SELECT on the mysql system schema")
        var grants: [MySQLGrant] = []
        for (source, sql) in grantQueries(filter, server: session.server) {
            let rows = try await Admin.rows(sql, session: session, refusal: refusal)
            grants += self.grants(from: rows, source: source, filter: filter, server: session.server)
        }
        return grants
    }

    // MARK: SHOW GRANTS

    /// SHOW GRANTS for a user or a role (by its name alone).
    static func showGrantsStatement(for account: MySQLAccountName) -> String {
        "SHOW GRANTS FOR " + sqlName(account, isRole: false)
    }

    /// The lines SHOW GRANTS writes for an account, then for each of `roles` (MariaDB has no USING), without password
    /// hashes.
    static func showGrants(for account: MySQLAccountName, using roles: [MySQLAccountName], session: any MySQLSession) async throws -> [String] {
        var lines: [String] = []
        for name in [account] + roles.map({ MySQLAccountName(user: $0.user, host: "") }) {
            let results = try await Admin.results(showGrantsStatement(for: name), session: session,
                                                  refusal: Admin.refusal("Reading another account’s grants", needs: "SELECT on the mysql system schema"))
            for line in results.last(where: \.hasResultSet)?.rows.compactMap({ $0.first ?? nil }) ?? [] {
                let shown = withoutPassword(line)
                if !lines.contains(shown) { lines.append(shown) }
            }
        }
        return lines
    }

    /// What an account can do with its roles on: its own SHOW GRANTS, and that of each role (all it has unless `roles`
    /// says) and of the roles those have, read into grants as the account’s.
    static func effectiveGrants(for account: MySQLAccount, roles: [MySQLAccountName]?, session: any MySQLSession) async throws -> MySQLParsedGrants {
        var parsed = parse(try await showGrants(for: account.name, using: [], session: session), server: session.server)
        var pending = (roles ?? account.roles.map(\.role)).map(\.user)
        var seen: Set<String> = []
        while let role = pending.first {
            pending.removeFirst()
            guard seen.insert(role).inserted else { continue }
            let roleName = MySQLAccountName(user: role, host: "")
            let own = parse(try await showGrants(for: roleName, using: [], session: session), server: session.server)
            parsed.grants += own.grants.filter { $0.grantee == roleName }.map { grant in
                var grant = grant
                grant.grantee = account.name
                return grant
            }
            pending += own.roles.filter { $0.grantee == roleName }.map(\.grant.role.user)
        }
        parsed.grants = merged(parsed.grants)
        return parsed
    }

    /// SHOW GRANTS’ lines read into grants, roles and PROXY grants: a name without a host is a role; `ALL PRIVILEGES` is
    /// spelled out as the level’s privileges on this server; what a line says of the password, TLS and limits is left
    /// out, and SET DEFAULT ROLE lines are skipped (the account list has the default role).
    static func parse(_ statements: [String], server: MySQLServerInfo) -> MySQLParsedGrants {
        var parsed = Statements.parse(statements.compactMap { forParsing($0, server: server) }, bareNameHost: "")
        parsed.grants = merged(parsed.grants)
        return parsed
    }

    /// A SHOW GRANTS line as the grant reader takes it; nil for a line that isn’t a grant (SET DEFAULT ROLE).
    static func forParsing(_ statement: String, server: MySQLServerInfo) -> String? {
        var words = words(statement)
        guard let first = words.first?.text else { return nil }
        if first == "SET" { return nil }
        guard first == "GRANT" else { return statement }
        var text = statement
        if let cut = words.firstIndex(where: { ["IDENTIFIED", "REQUIRE", "WITH"].contains($0.text) }) {
            let rest = words[cut...].map(\.text)
            let pairs = zip(rest, rest.dropFirst()).map { $0 + " " + $1 }
            text = String(statement.unicodeScalars[..<words[cut].start]).trimmingCharacters(in: .whitespaces)
            if pairs.contains("GRANT OPTION") {
                text += " WITH GRANT OPTION"
            } else if pairs.contains("ADMIN OPTION") {
                text += " WITH ADMIN OPTION"
            }
            words = self.words(text)
        }
        if words.count > 3, words[1].text == "ALL" {
            let on = words[2].text == "PRIVILEGES" ? 3 : 2
            guard words.count > on + 1, words[on].text == "ON" else { return text }
            let target = words[on + 1].text
            let kind: MySQLPrivilegeLevel.Kind = ["PROCEDURE", "FUNCTION"].contains(target) ? .routine
                : target == "*.*" ? .global : target.hasSuffix(".*") ? .database : .table
            text = "GRANT " + MariaDBPrivileges.privileges(for: kind, server: server).joined(separator: ", ") + " " + String(text.unicodeScalars[words[on].start...])
        }
        return text
    }

    /// A SHOW GRANTS line without what it says of the password: MariaDB writes its hash after IDENTIFIED (`IDENTIFIED BY
    /// PASSWORD '*…'`, `IDENTIFIED VIA ed25519 USING '…'`), which PuggleDB never shows.
    static func withoutPassword(_ statement: String) -> String {
        let words = words(statement)
        guard let identified = words.firstIndex(where: { $0.text == "IDENTIFIED" }) else { return statement }
        let end = words.dropFirst(identified + 2).first { $0.text == "REQUIRE" || $0.text == "WITH" }?.start ?? statement.endIndex
        let before = String(statement.unicodeScalars[..<words[identified].start]).trimmingCharacters(in: .whitespaces)
        let after = String(statement.unicodeScalars[end...])
        return after.isEmpty ? before : before + " " + after
    }

    /// The words of a statement outside quotes (backticks, single and double quotes), upper case, each with where it starts.
    static func words(_ statement: String) -> [(text: String, start: String.Index)] {
        let scalars = statement.unicodeScalars
        var words: [(String, String.Index)] = []
        var index = scalars.startIndex
        var start: String.Index?
        var quote: Unicode.Scalar?
        func close(at end: String.Index) {
            if let begun = start { words.append((String(scalars[begun..<end]).uppercased(), begun)) }
            start = nil
        }
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if let open = quote {
                if scalar == "\\", open != "`" {
                    index = scalars.index(after: index)
                } else if scalar == open {
                    let next = scalars.index(after: index)
                    if next < scalars.endIndex, scalars[next] == open {
                        index = next
                    } else {
                        quote = nil
                    }
                }
            } else if scalar.properties.isWhitespace {
                close(at: index)
            } else {
                if start == nil { start = index }
                if scalar == "`" || scalar == "'" || scalar == "\"" { quote = scalar }
            }
            if index < scalars.endIndex { index = scalars.index(after: index) }
        }
        close(at: scalars.endIndex)
        return words
    }

    /// Grants merged into one per grantee, level and option, with MariaDB’s privilege names in its order (MySQL’s reading
    /// keeps the privileges MySQL lacks apart).
    static func merged(_ grants: [MySQLGrant]) -> [MySQLGrant] {
        struct Key: Hashable {
            var grantee: MySQLAccountName
            var level: MySQLPrivilegeLevel
            var option: Bool
        }
        var byKey: [Key: MySQLGrant] = [:]
        var order: [Key] = []
        for grant in grants {
            let key = Key(grantee: grant.grantee, level: grant.level, option: grant.level.kind == .column ? false : grant.withGrantOption)
            if var existing = byKey[key] {
                existing.privileges = MariaDBPrivileges.ordered(existing.privileges + grant.privileges)
                existing.grantor = existing.grantor ?? grant.grantor
                byKey[key] = existing
            } else {
                var grant = grant
                grant.privileges = MariaDBPrivileges.ordered(grant.privileges)
                grant.withGrantOption = key.option
                byKey[key] = grant
                order.append(key)
            }
        }
        return order.compactMap { byKey[$0] }.filter { !$0.privileges.isEmpty || $0.withGrantOption }
    }

    // MARK: Writing privileges

    /// Privileges at a level they don’t apply to on this server, and on Amazon RDS, SUPER, which nobody there can grant.
    static func grantProblems(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo) -> [String] {
        var problems: [String] = []
        for grant in new where grant.grantee == grantee {
            let misplaced = grant.privileges.filter { !MySQLPrivileges.applies($0, to: grant.level.kind, server: server) && $0.uppercased() != "USAGE" }
            guard !misplaced.isEmpty else { continue }
            let place: String
            switch grant.level.kind {
            case .global: place = "the server"
            case .database: place = "a database"
            case .table: place = "a table"
            case .column: place = "a column"
            case .routine: place = "a routine"
            }
            problems.append(Admin.list(misplaced) + " can’t be granted on " + place + " on this server.")
        }
        if server.isAmazonRDS {
            let before = Set(old.filter { $0.grantee == grantee }.flatMap(\.privileges).map(MariaDBPrivileges.canonical))
            let added = new.filter { $0.grantee == grantee }.flatMap(\.privileges).map(MariaDBPrivileges.canonical)
            if added.contains("SUPER"), !before.contains("SUPER") { problems.append("Amazon RDS doesn’t let anyone grant SUPER.") }
        }
        return problems
    }

    /// GRANT and REVOKE statements that take an account’s privileges from `old` to `new`: REVOKEs first (privileges, then
    /// grant options), then GRANTs, level by level, with a column’s privileges together per table. MariaDB keeps the grant
    /// option per level, so a level gaining only the option is granted USAGE … WITH GRANT OPTION.
    static func grantChanges(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo) -> MySQLServerAdminChange {
        let before = Flat(old, grantee: grantee)
        let after = Flat(new, grantee: grantee)
        let account = sqlName(grantee, isRole: false)
        var statements: [String] = []
        let levels = Statements.orderedLevels(Set(before.privileges.keys).union(after.privileges.keys))
        var columnRevokes: [Statements.TableKey: [String: [String]]] = [:]
        var columnGrants: [Statements.TableKey: [String: [String]]] = [:]
        for level in levels {
            let removed = (before.privileges[level] ?? []).subtracting(after.privileges[level] ?? [])
            let added = (after.privileges[level] ?? []).subtracting(before.privileges[level] ?? [])
            if case .column(let database, let table, let column) = level {
                let key = Statements.TableKey(database: database, table: table)
                for privilege in removed { columnRevokes[key, default: [:]][privilege, default: []].append(column) }
                for privilege in added { columnGrants[key, default: [:]][privilege, default: []].append(column) }
            } else if !removed.isEmpty {
                statements.append("REVOKE " + MariaDBPrivileges.ordered(removed).joined(separator: ", ") + " ON \(level.onTarget) FROM \(account)")
            }
        }
        for key in columnRevokes.keys.sorted() {
            statements.append("REVOKE " + columnList(columnRevokes[key] ?? [:]) + " ON " + Admin.quote(database: key.database, name: key.table) + " FROM " + account)
        }
        for level in Statements.orderedLevels(before.grantOption.subtracting(after.grantOption)) {
            statements.append("REVOKE GRANT OPTION ON \(level.onTarget) FROM \(account)")
        }
        let optionAdded = after.grantOption.subtracting(before.grantOption)
        for level in levels where level.kind != .column {
            let added = (after.privileges[level] ?? []).subtracting(before.privileges[level] ?? [])
            if !added.isEmpty {
                statements.append("GRANT " + MariaDBPrivileges.ordered(added).joined(separator: ", ") + " ON \(level.onTarget) TO \(account)"
                    + (optionAdded.contains(level) ? " WITH GRANT OPTION" : ""))
            }
        }
        for level in Statements.orderedLevels(optionAdded) where (after.privileges[level] ?? []).subtracting(before.privileges[level] ?? []).isEmpty {
            statements.append("GRANT USAGE ON \(level.onTarget) TO \(account) WITH GRANT OPTION")
        }
        for key in columnGrants.keys.sorted() {
            statements.append("GRANT " + columnList(columnGrants[key] ?? [:]) + " ON " + Admin.quote(database: key.database, name: key.table) + " TO " + account)
        }
        var warnings: [String] = []
        if statements.contains(where: { $0.hasPrefix("REVOKE ") }) {
            warnings += signedInWarnings(grantee, ["what’s taken away here you can’t do any more, nor give back yourself."], server: server)
        }
        let routineWrittenWrongly = levels.contains { level in
            let names: [String]
            switch level {
            case .procedure(let database, let name), .function(let database, let name): names = [grantee.user, database, name]
            default: return false
            }
            guard names.contains(where: { Statements.routineTableName($0) != $0 }) else { return false }
            return !(after.privileges[level] ?? []).subtracting(before.privileges[level] ?? []).isEmpty || optionAdded.contains(level)
        }
        if routineWrittenWrongly {
            warnings.append("MariaDB writes down privileges on a routine wrongly when the routine’s name, its database’s or the account’s has characters "
                + "outside ASCII: it forgets them when it restarts or privileges are flushed. Grant them again then.")
        }
        return MySQLServerAdminChange(statements: statements, warnings: warnings, privilegeAdvice: Statements.grantAdvice(server))
    }

    /// `SELECT (a, b), UPDATE (a)`.
    private static func columnList(_ columnsByPrivilege: [String: [String]]) -> String {
        MariaDBPrivileges.ordered(columnsByPrivilege.keys).map { privilege in
            privilege + " (" + (columnsByPrivilege[privilege] ?? []).sorted().map(Admin.quote).joined(separator: ", ") + ")"
        }.joined(separator: ", ")
    }

    /// One account’s grants as sets: privileges per level (columns as levels of their own) and the levels with the grant
    /// option (a column’s option is its table’s).
    struct Flat {
        var privileges: [MySQLPrivilegeLevel: Set<String>] = [:]
        var grantOption: Set<MySQLPrivilegeLevel> = []

        init(_ grants: [MySQLGrant], grantee: MySQLAccountName) {
            for grant in grants where grant.grantee == grantee {
                let names = grant.privileges.map(MariaDBPrivileges.canonical).filter { $0 != "USAGE" }
                privileges[grant.level, default: []].formUnion(names)
                guard grant.withGrantOption else { continue }
                if case .column(let database, let table, _) = grant.level {
                    grantOption.insert(.table(database: database, table: table))
                } else {
                    grantOption.insert(grant.level)
                }
            }
            privileges = privileges.filter { !$0.value.isEmpty }
        }
    }
}
