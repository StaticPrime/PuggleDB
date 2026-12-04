import Foundation
import Security

/// Accounts: users and roles with their sign-in, password rules, limits and roles; the server’s account-wide settings;
/// privileges at every level, as grants and as SHOW GRANTS writes them; and the statements that create, change, lock and
/// drop accounts and grant and revoke privileges and roles. Reads run on the session’s pooled connections and need
/// SELECT on the `mysql` system schema, which Amazon Aurora’s master user has; every change comes back as a
/// `MySQLServerAdminChange` to show and then apply.
///
/// On Amazon Aurora, and on Amazon RDS for MySQL (by its Amazon RDS name or what it said as PuggleDB signed in,
/// `MySQLAmazonRDS.manages`), the platform’s own accounts and roles (`rdsadmin`, `rds_superuser_role`…) are flagged
/// (`MySQLAccount.reservation`) and offered no changes. On Aurora the master user can grant only the privileges
/// `rds_superuser_role` has (`grantProblems` says which it can’t), and IAM users are made with
/// `IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'`.
public enum MySQLAccounts {
    typealias Admin = MySQLServerAdmin
    typealias Statements = MySQLAccountStatements

    // MARK: Accounts

    /// Every user and role, in name order, with how it signs in, its password rules and status, limits, TLS
    /// requirement, comment, roles, default roles, partial revokes and (for roles) members. Never reads a password or its
    /// hash.
    public static func accounts(session: any MySQLSession) async throws -> [MySQLAccount] {
        if session.server.isMariaDB { return try await MariaDBAccounts.accounts(session: session) }
        let server = session.server
        let refusal = Admin.refusal("Reading accounts", needs: "SELECT on the mysql system schema")
        let rows = try await Admin.rows(Statements.accountsQuery(server: server), session: session, refusal: refusal)
        let edges = try await Admin.rows(Statements.roleEdgesQuery, session: session, refusal: refusal)
        let defaults = try await Admin.rows(Statements.defaultRolesQuery, session: session, refusal: refusal)
        let isAmazonRDS = MySQLAmazonRDS.manages(session: session)
        return Statements.assemble(rows.map { Statements.account(from: $0, server: server, isAmazonRDS: isAmazonRDS) }, edges: edges, defaults: defaults)
    }

    /// The users (accounts that aren’t roles), for the explorer’s Users folder.
    public static func users(session: any MySQLSession) async throws -> [MySQLAccount] {
        try await accounts(session: session).filter { !$0.isRole }
    }

    /// The roles, for the explorer’s Roles folder.
    public static func roles(session: any MySQLSession) async throws -> [MySQLAccount] {
        try await accounts(session: session).filter(\.isRole)
    }

    /// The server’s account-wide settings: password expiry, history and reuse, mandatory roles, the default plug-in,
    /// `partial_revokes`, the password validation component’s minimum length when it’s installed, and the authentication
    /// plug-ins that are active.
    public static func settings(session: any MySQLSession) async throws -> MySQLAccountSettings {
        if session.server.isMariaDB { return try await MariaDBAccounts.settings(session: session) }
        let row = try await Admin.rows(Statements.settingsQuery(server: session.server), session: session).first
        let validation = (try? await Admin.rows(Statements.passwordValidationQuery, session: session)) ?? []
        let plugins = try? await Admin.rows(Statements.activePluginsQuery, session: session)
        return Statements.settings(from: row, validation: validation, plugins: plugins)
    }

    /// Whether an account belongs to MySQL or (on Amazon Aurora) to Aurora; nil for accounts people made.
    public static func reservation(of name: MySQLAccountName, server: MySQLServerInfo) -> MySQLAccountReservation? {
        MySQLPrivileges.reservation(of: name, server: server)
    }

    /// The plug-ins a new user can sign in with on this server, the server’s default first: caching_sha2_password,
    /// mysql_native_password where the server has it (`hasNativePassword`), and on Amazon Aurora IAM database
    /// authentication.
    public static func authenticationChoices(server: MySQLServerInfo, settings: MySQLAccountSettings? = nil) -> [MySQLAuthenticationPlugin] {
        if server.isMariaDB { return MariaDBAccounts.authenticationChoices(server: server, settings: settings) }
        let preferred = settings?.defaultPlugin ?? (server.isAurora && server.auroraMajorVersion == 3 ? .native : .cachingSHA2)
        var choices: [MySQLAuthenticationPlugin] = [.cachingSHA2]
        if hasNativePassword(server: server, settings: settings) { choices.append(.native) }
        if let index = choices.firstIndex(of: preferred), index > 0 { choices.swapAt(0, index) }
        if server.isAurora { choices.append(.awsIAM) }
        return choices
    }

    /// Whether accounts on this server can sign in with mysql_native_password: always on Amazon Aurora (8.4 keeps it on);
    /// on MySQL as its active plug-ins say when `settings` read them, otherwise by version (on through 8.0, off by default
    /// on 8.4, removed in 9.0).
    public static func hasNativePassword(server: MySQLServerInfo, settings: MySQLAccountSettings? = nil) -> Bool {
        if server.isAurora || server.isMariaDB { return true }
        if let plugins = settings?.activePlugins { return plugins.contains(MySQLAuthenticationPlugin.native.pluginName) }
        return !server.isAtLeast(8, 4)
    }

    /// What’s wrong with an account draft, each in a sentence (empty when nothing is): a missing name or password,
    /// values out of range, options the server’s version doesn’t have, IAM sign-in off Aurora, default roles that
    /// aren’t granted, and accounts that belong to MySQL or Aurora. `existing` is the account being changed, nil for a
    /// new one.
    public static func problems(_ draft: MySQLAccountDraft, existing: MySQLAccount? = nil, server: MySQLServerInfo,
                                settings: MySQLAccountSettings? = nil) -> [String] {
        if server.isMariaDB { return MariaDBAccounts.problems(draft, existing: existing, server: server, settings: settings) }
        return Statements.problems(draft, existing: existing, server: server, settings: settings)
    }

    /// CREATE USER with every option the draft sets (or CREATE ROLE), then GRANT for its roles, SET DEFAULT ROLE, and
    /// PASSWORD EXPIRE when asked. The password is one of the change’s secrets. `settings` say what the server asks of a
    /// password, for one it refuses.
    public static func create(_ draft: MySQLAccountDraft, server: MySQLServerInfo, settings: MySQLAccountSettings? = nil) -> MySQLServerAdminChange {
        if server.isMariaDB { return MariaDBAccounts.create(draft, server: server, settings: settings) }
        return Statements.create(draft, server: server, settings: settings)
    }

    /// The statements that take an account to the draft: RENAME USER, one ALTER USER with each changed option, DISCARD
    /// OLD PASSWORD, role grants and revokes, SET DEFAULT ROLE, and PASSWORD EXPIRE. Empty when nothing changed. `settings`
    /// say what the server asks of a password, for one it refuses. Renaming an account MySQL writes another way in
    /// mysql.procs_priv (`leavesRoutinePrivilegesBehind`) also grants its privileges on routines, among `routineGrants`
    /// (its grants as read), again to the new name, and removes the rows RENAME USER leaves under the other spelling when
    /// `accounts` (the server’s, as listed) show that no account has it.
    public static func alter(_ account: MySQLAccount, to draft: MySQLAccountDraft, server: MySQLServerInfo,
                             settings: MySQLAccountSettings? = nil, routineGrants: [MySQLGrant] = [], accounts: [MySQLAccountName]? = nil) -> MySQLServerAdminChange {
        if server.isMariaDB { return MariaDBAccounts.alter(account, to: draft, server: server, settings: settings, routineGrants: routineGrants, accounts: accounts) }
        return Statements.alter(account, to: draft, server: server, settings: settings, routineGrants: routineGrants, accounts: accounts)
    }

    /// DROP USER (DROP ROLE for a role). Its privileges go with it; objects it made stay, and the note says what happens
    /// to those it’s the DEFINER of. Given the `server`, it warns when the account is the one PuggleDB is signed in as. For
    /// an account MySQL writes another way in mysql.procs_priv (`leavesRoutinePrivilegesBehind`), it also removes the
    /// rows DROP USER leaves under the other spelling, when `accounts` (the server’s, as listed) show that no account has it.
    public static func drop(_ account: MySQLAccount, server: MySQLServerInfo? = nil, accounts: [MySQLAccountName]? = nil) -> MySQLServerAdminChange {
        if let server, server.isMariaDB { return MariaDBAccounts.drop(account, server: server, accounts: accounts) }
        return Statements.drop(account, server: server, accounts: accounts)
    }

    /// Whether MySQL writes the account’s privileges on routines in mysql.procs_priv under another spelling of its name (its
    /// user name isn’t ASCII), which RENAME USER and DROP USER leave behind: renaming it wants its grants read first, for
    /// `alter` to grant those on routines again.
    public static func leavesRoutinePrivilegesBehind(_ name: MySQLAccountName) -> Bool {
        Statements.routineTableSpelling(of: name) != nil
    }

    /// For a DROP USER or DROP ROLE made elsewhere (the explorer’s Drop…): the statement that removes what it leaves of the
    /// account in mysql.procs_priv under the other spelling (`leavesRoutinePrivilegesBehind`), as `drop` does, and a note
    /// saying why. Nil when there’s nothing to remove, or when `accounts` (the server’s) show that an account has that
    /// spelling. On MariaDB (`server`), as MariaDB’s `drop` does.
    public static func routinePrivilegesCleanup(afterDropping name: MySQLAccountName, isRole: Bool, accounts: [MySQLAccountName],
                                                server: MySQLServerInfo? = nil) -> (statement: String, note: String)? {
        if let server, server.isMariaDB { return MariaDBAccounts.routinePrivilegesCleanup(afterDropping: name, isRole: isRole, accounts: accounts) }
        guard let left = Statements.routinePrivilegesLeftByDrop(of: name, isRole: isRole, accounts: accounts) else { return nil }
        let drop = isRole ? "DROP ROLE" : "DROP USER"
        return (left.statement, "MySQL keeps \(name.description)’s privileges on routines under a misspelling of its name, \(left.spelling.description), "
            + "which \(drop) leaves behind: \(left.statement) removes them.")
    }

    /// Whether an account is the one PuggleDB is signed in as (`CURRENT_USER()`): the statements that change it, lock it,
    /// expire its password, drop it or take privileges away from it warn of what that means for the connection.
    public static func isSignedIn(as name: MySQLAccountName, server: MySQLServerInfo) -> Bool {
        Statements.isSignedIn(as: name, server: server)
    }

    /// `ALTER USER … ACCOUNT LOCK`: no one can sign in as the account until it’s unlocked.
    public static func lock(_ name: MySQLAccountName, server: MySQLServerInfo) -> MySQLServerAdminChange {
        Statements.lock(name, locked: true, server: server)
    }

    /// `ALTER USER … ACCOUNT UNLOCK`, which also ends a lock that failed sign-ins started.
    public static func unlock(_ name: MySQLAccountName, server: MySQLServerInfo) -> MySQLServerAdminChange {
        Statements.lock(name, locked: false, server: server)
    }

    /// `ALTER USER … PASSWORD EXPIRE`: the next sign-in must change the password.
    public static func expirePassword(_ name: MySQLAccountName, server: MySQLServerInfo) -> MySQLServerAdminChange {
        Statements.expirePassword(name, server: server)
    }

    /// A strong random password made on this Mac (never by the server, so it isn’t in any log): letters, digits and
    /// a few punctuation marks that need no quoting anywhere, `length` characters (at least 12).
    public static func generatePassword(length: Int = 24) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_.!@#%^*+=")
        let count = max(length, 12)
        var bytes = [UInt8](repeating: 0, count: count * 2)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        }
        // Rejection sampling keeps every character equally likely.
        let limit = 256 - 256 % alphabet.count
        var password = ""
        var index = 0
        while password.count < count {
            if index >= bytes.count {
                bytes = (0..<count).map { _ in UInt8.random(in: 0...255) }
                index = 0
            }
            let byte = Int(bytes[index])
            index += 1
            if byte < limit { password.append(alphabet[byte % alphabet.count]) }
        }
        return password
    }

    // MARK: Privileges

    /// An account’s own privileges at every level, from the privilege tables (`mysql.user`, `global_grants`, `db`,
    /// `tables_priv`, `columns_priv`, `procs_priv`), without those its roles bring: server, then databases, tables,
    /// columns and routines. `effectiveGrants` folds roles in.
    public static func grants(for account: MySQLAccountName, session: any MySQLSession) async throws -> [MySQLGrant] {
        try await readGrants(.account(account), session: session)
    }

    /// An account’s own partial revokes, by database, from its attributes in `mysql.user`: what it has on the whole server
    /// (`grants(for:session:)`) but not in those databases. Empty before MySQL 8.0.16, which has none, without asking.
    public static func partialRevokes(for account: MySQLAccountName, session: any MySQLSession) async throws -> [MySQLPartialRevoke] {
        guard let sql = Statements.partialRevokesQuery(for: account, server: session.server) else { return [] }
        let rows = try await Admin.rows(sql, session: session, refusal: Admin.refusal("Reading partial revokes", needs: "SELECT on the mysql system schema"))
        return Statements.partialRevokes(of: account, restrictions: rows.first?.text("restrictions"))
    }

    /// Who has privileges exactly at one level: a database’s grants (not its tables’), a table’s with its columns’, a
    /// column’s, or a routine’s.
    public static func grants(on level: MySQLPrivilegeLevel, session: any MySQLSession) async throws -> [MySQLGrant] {
        try await readGrants(.level(level), session: session)
    }

    /// Every account’s privileges at every level.
    public static func allGrants(session: any MySQLSession) async throws -> [MySQLGrant] {
        try await readGrants(.all, session: session)
    }

    /// The statements SHOW GRANTS writes for an account, with `roles` folded in (`USING`), exactly as the server writes
    /// them: what an account can do, for reading or copying.
    public static func showGrants(for account: MySQLAccountName, using roles: [MySQLAccountName] = [], session: any MySQLSession) async throws -> [String] {
        if session.server.isMariaDB { return try await MariaDBAccounts.showGrants(for: account, using: roles, session: session) }
        let rows = try await Admin.results(Statements.showGrantsStatement(for: account, using: roles), session: session,
                                           refusal: Admin.refusal("Reading another account’s grants", needs: "SELECT on the mysql system schema"))
        return rows.last(where: \.hasResultSet)?.rows.compactMap { $0.first ?? nil } ?? []
    }

    /// What an account can do with its roles turned on: SHOW GRANTS … USING its roles (all of them unless `roles`
    /// says), read into grants.
    public static func effectiveGrants(for account: MySQLAccount, roles: [MySQLAccountName]? = nil, session: any MySQLSession) async throws -> MySQLParsedGrants {
        if session.server.isMariaDB { return try await MariaDBAccounts.effectiveGrants(for: account, roles: roles, session: session) }
        return parseGrants(try await showGrants(for: account.name, using: roles ?? account.roles.map(\.role), session: session))
    }

    /// Reads SHOW GRANTS’ statements into grants (as the privilege tables give them), role grants, PROXY grants and
    /// partial revokes; statements it can’t read are kept in `unread`. `ALL PRIVILEGES` is spelled out as the level’s
    /// privileges.
    public static func parseGrants(_ statements: [String]) -> MySQLParsedGrants {
        Statements.parse(statements)
    }

    /// `parseGrants(_:)` for this server: on MariaDB a name without a host is a role, `ALL PRIVILEGES` is MariaDB’s list,
    /// and what a line says of the password, TLS and limits is left out.
    public static func parseGrants(_ statements: [String], server: MySQLServerInfo) -> MySQLParsedGrants {
        server.isMariaDB ? MariaDBAccounts.parse(statements, server: server) : Statements.parse(statements)
    }

    /// The dynamic privileges this server has (`SHOW PRIVILEGES`), with what each allows, in name order. Pass their
    /// names to `MySQLPrivileges.privileges(for:dynamic:)` for the server level’s list.
    public static func dynamicPrivileges(session: any MySQLSession) async throws -> [MySQLDynamicPrivilege] {
        // MariaDB has none: its whole list is `MySQLPrivileges.privileges(for:server:)`.
        if session.server.isMariaDB { return [] }
        let rows = try await Admin.rows("SHOW PRIVILEGES", session: session)
        return rows.compactMap { row -> MySQLDynamicPrivilege? in
            let name = row.string("Privilege").uppercased()
            guard MySQLPrivileges.isDynamic(name), name.contains("_") else { return nil }
            return MySQLDynamicPrivilege(name: name, summary: row.string("Comment"))
        }.sorted { $0.name < $1.name }
    }

    /// What’s wrong with a change of an account’s grants, each in a sentence: privileges at a level they don’t apply to
    /// (`PROCESS` on a database), and on Amazon Aurora, privileges the master user can’t grant.
    public static func grantProblems(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo) -> [String] {
        if server.isMariaDB { return MariaDBAccounts.grantProblems(for: grantee, from: old, to: new, server: server) }
        return Statements.grantProblems(for: grantee, from: old, to: new, server: server)
    }

    /// GRANT and REVOKE statements that take an account’s privileges from `old` to `new`: REVOKEs first (privileges,
    /// then grant options), then GRANTs, level by level, with a column’s privileges together per table. Privileges the
    /// account keeps aren’t touched. Both lists may hold other accounts’ grants, which are ignored. Given the account’s
    /// `partialRevokes`, the change’s `warnings` say which of them MySQL drops with it: those of a privilege taken away on
    /// the whole server, and the one in a database the privilege is granted on.
    public static func grantChanges(for grantee: MySQLAccountName, from old: [MySQLGrant], to new: [MySQLGrant], server: MySQLServerInfo,
                                    partialRevokes: [MySQLPartialRevoke] = []) -> MySQLServerAdminChange {
        if server.isMariaDB { return MariaDBAccounts.grantChanges(for: grantee, from: old, to: new, server: server) }
        return Statements.grantChanges(for: grantee, from: old, to: new, server: server, partialRevokes: partialRevokes)
    }

    /// GRANT and REVOKE statements for roles alone: those taken away (or losing the admin option), those added, and
    /// SET DEFAULT ROLE when the defaults changed.
    public static func roleChanges(for account: MySQLAccountName, from old: [MySQLRoleGrant], to new: [MySQLRoleGrant],
                                   defaultRoles oldDefaults: [MySQLAccountName] = [], to newDefaults: [MySQLAccountName] = [], isRole: Bool = false,
                                   server: MySQLServerInfo) -> MySQLServerAdminChange {
        if server.isMariaDB {
            return MySQLServerAdminChange(statements: MariaDBAccounts.roleStatements(for: account, from: old, to: new, defaults: oldDefaults, to: newDefaults, isRole: isRole),
                                          privilegeAdvice: MariaDBAccounts.accountAdvice(server))
        }
        return MySQLServerAdminChange(statements: Statements.roleStatements(for: account, from: old, to: new, defaults: oldDefaults, to: newDefaults, isRole: isRole),
                         privilegeAdvice: Statements.accountAdvice(server))
    }

    // MARK: Reading

    private static func readGrants(_ filter: Statements.GrantFilter, session: any MySQLSession) async throws -> [MySQLGrant] {
        if session.server.isMariaDB { return try await MariaDBAccounts.readGrants(filter, session: session) }
        let refusal = Admin.refusal("Reading privileges", needs: "SELECT on the mysql system schema")
        var grants: [MySQLGrant] = []
        for (source, sql) in Statements.grantQueries(filter, server: session.server) {
            let rows = try await Admin.rows(sql, session: session, refusal: refusal)
            grants += Statements.grants(from: rows, source: source, filter: filter)
        }
        return grants
    }
}
