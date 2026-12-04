import Foundation

/// Security: logins, server roles and credentials on the server; users, roles, application roles and schemas in each
/// database; permissions on any securable, explicit and effective; and SQL Server Audit. Reads run on the session’s
/// pooled connections (server-level ones in `master` on Azure SQL Database). Every change comes back as an
/// `SQLServerAdminChange` to show and then apply; nothing here changes the server by itself.
public enum SQLServerSecurity {
    typealias Admin = SQLServerServerAdmin

    // MARK: Logins

    /// Every login the caller can see, in name order, with its password policy, status and server roles. A login
    /// without VIEW ANY DEFINITION sees only itself and SQL Server’s own. On Azure SQL Database the logins are those in
    /// `master` (SQL and Microsoft Entra ones), without lockout details.
    public static func logins(session: any SQLServerSession) async throws -> [SQLServerLogin] {
        let rows = try await Admin.rows(SQLServerLoginStatements.loginsQuery(server: session.server), in: Admin.serverDatabase(session), session: session,
                                        refusal: Admin.refusal("Reading logins", needs: "VIEW ANY DEFINITION"))
        return try rows.map(SQLServerLoginStatements.login(from:))
    }

    /// What’s wrong with a login draft, each in a sentence (empty when nothing is): a missing name or password, policy
    /// choices SQL Server refuses together (a password that must change needs both checks), kinds of login the server
    /// doesn’t have. `existing` is the login being changed, nil for a new one.
    public static func loginProblems(_ draft: SQLServerLoginDraft, existing: SQLServerLogin? = nil, server: SQLServerServerInfo) -> [String] {
        SQLServerLoginStatements.problems(draft, existing: existing, server: server)
    }

    /// Why a password can’t be sent, in a sentence naming it `subject` (“The old password”); nil when it can. SQL Server
    /// takes passwords only as quoted text, which drops a backslash at the end of a line along with the line break and
    /// can’t hold a NUL, so such a password can’t be set or given at all. `loginProblems` and `userProblems` check their
    /// drafts’ own; this is for the rest (an application role’s, a user’s old one).
    public static func passwordProblem(_ password: String, named subject: String = "The password") -> String? {
        SQLServerLoginStatements.passwordProblem(password, subject)
    }

    /// CREATE LOGIN with every option the draft sets (Azure SQL Database takes only a password and a SID), then its
    /// server roles, then DISABLE or DENY CONNECT SQL when the draft asks. Runs in `master`; the password is one of the
    /// change’s secrets.
    public static func createLogin(_ draft: SQLServerLoginDraft, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerLoginStatements.create(draft, server: server)
    }

    /// The statements that take a login to the draft: renaming first, the password policy (turned on before a password
    /// that must change, expiration off before policy), the password with OLD_PASSWORD, MUST_CHANGE and UNLOCK as
    /// asked (unlocking without a new password turns the policy off and on), defaults, credential, ENABLE or DISABLE,
    /// CONNECT SQL, and server roles. Empty when nothing changed.
    public static func alterLogin(_ login: SQLServerLogin, to draft: SQLServerLoginDraft, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerLoginStatements.alter(login, to: draft, server: server)
    }

    /// DROP LOGIN. The login’s database users stay, without a login; the note says so.
    public static func dropLogin(_ login: SQLServerLogin) -> SQLServerAdminChange {
        SQLServerLoginStatements.drop(login.name)
    }

    /// The databases a login can be mapped into: those online that the caller may open, system databases first. On
    /// Azure SQL Database, the databases `master` lists.
    public static func mappableDatabases(session: any SQLServerSession) async throws -> [String] {
        try await Admin.rows(SQLServerLoginStatements.mappableDatabasesQuery, in: Admin.serverDatabase(session), session: session).compactMap { $0.text("name") }
    }

    /// How a login is mapped into one database: its user (found by SID), the user’s default schema and roles, and
    /// whether guest may connect there. Read on demand, one database at a time, since servers can have hundreds.
    public static func loginMapping(for login: SQLServerLogin, in database: String, session: any SQLServerSession) async throws -> SQLServerLoginMapping {
        let rows = try await Admin.rows(SQLServerLoginStatements.mappingQuery(for: login), in: database, session: session,
                                        refusal: "PuggleDB can’t read \(database)’s users, because this login can’t open it.")
        return SQLServerLoginStatements.mapping(from: rows.first, database: database)
    }

    /// The statements that take a login’s mapping in one database from `old` to `new`, in that database: CREATE USER
    /// … FOR LOGIN for a new mapping, DROP USER to take one away, ALTER USER for a rename or default schema, and role
    /// memberships.
    public static func remapLogin(_ login: String, from old: SQLServerLoginMapping, to new: SQLServerLoginMapping) -> SQLServerAdminChange {
        SQLServerLoginStatements.remap(login: login, from: old, to: new)
    }

    // MARK: Server roles

    /// Every server role, SQL Server’s own first, with its owner and members.
    public static func serverRoles(session: any SQLServerSession) async throws -> [SQLServerServerRole] {
        let rows = try await Admin.rows(SQLServerLoginStatements.serverRolesQuery, in: Admin.serverDatabase(session), session: session)
        return try rows.map(SQLServerLoginStatements.serverRole(from:))
    }

    /// Why a server role can’t be made here (Azure SQL Database has only SQL Server’s own), or nil.
    public static func serverRoleUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database has only SQL Server’s own server roles; it can’t make new ones." : nil
    }

    /// CREATE SERVER ROLE, with its owner and first members.
    public static func createServerRole(named name: String, owner: String? = nil, members: [String] = []) -> SQLServerAdminChange {
        SQLServerLoginStatements.createServerRole(name, owner: owner, members: members)
    }

    /// Renames a server role, gives it to another owner, and changes its members.
    public static func alterServerRole(_ role: SQLServerServerRole, name: String, owner: String?, members: [String]) -> SQLServerAdminChange {
        SQLServerLoginStatements.alterServerRole(role, name: name, owner: owner, members: members)
    }

    /// Takes every member out of a server role, then DROP SERVER ROLE (which fails while it has members).
    public static func dropServerRole(_ role: SQLServerServerRole) -> SQLServerAdminChange {
        SQLServerLoginStatements.dropServerRole(role)
    }

    // MARK: Credentials

    /// The server’s credentials (the secrets themselves are never readable). Azure SQL Database keeps credentials per
    /// database only (`databaseScopedCredentials`).
    public static func credentials(session: any SQLServerSession) async throws -> [SQLServerCredential] {
        try Admin.require(session.server.isAzureSQLDatabase ? "Azure SQL Database keeps credentials in each database; open a database’s credentials instead." : nil)
        let rows = try await Admin.rows(SQLServerLoginStatements.credentialsQuery, in: session.defaultDatabase, session: session,
                                        refusal: Admin.refusal("Reading credentials", needs: "VIEW ANY DEFINITION"))
        return try rows.map { try SQLServerLoginStatements.credential(from: $0, databaseScoped: false) }
    }

    /// One database’s scoped credentials.
    public static func databaseScopedCredentials(in database: String, session: any SQLServerSession) async throws -> [SQLServerCredential] {
        let rows = try await Admin.rows(SQLServerLoginStatements.databaseScopedCredentialsQuery, in: database, session: session,
                                        refusal: Admin.refusal("Reading the database’s credentials", needs: "VIEW DEFINITION"))
        return try rows.map { try SQLServerLoginStatements.credential(from: $0, databaseScoped: true) }
    }

    /// What’s wrong with a credential’s identity and secret, each in a sentence (empty when nothing is): SQL Server takes
    /// both only as quoted text, which drops a backslash at the end of a line along with the line break and can’t hold
    /// a NUL.
    public static func credentialProblems(identity: String, secret: String?) -> [String] {
        SQLServerLoginStatements.credentialProblems(identity: identity, secret: secret)
    }

    /// CREATE CREDENTIAL on the server, or CREATE DATABASE SCOPED CREDENTIAL in `database` when one is given. The
    /// secret is one of the change’s secrets.
    public static func createCredential(named name: String, identity: String, secret: String?, database: String? = nil) -> SQLServerAdminChange {
        SQLServerLoginStatements.createCredential(name, identity: identity, secret: secret, database: database)
    }

    /// ALTER CREDENTIAL (or DATABASE SCOPED CREDENTIAL). SQL Server can’t keep the old secret: without a new one, the
    /// secret is cleared, and the note says so.
    public static func alterCredential(named name: String, identity: String, secret: String?, database: String? = nil) -> SQLServerAdminChange {
        SQLServerLoginStatements.alterCredential(name, identity: identity, secret: secret, database: database)
    }

    public static func dropCredential(named name: String, database: String? = nil) -> SQLServerAdminChange {
        SQLServerLoginStatements.dropCredential(name, database: database)
    }

    // MARK: Users

    /// A database’s users, in name order, with their logins (none on Azure SQL Database, whose logins live in
    /// `master`), whether they’re orphaned, their owned schemas and roles. `dbo`, `guest`, `INFORMATION_SCHEMA` and
    /// `sys` are in the list; `isSystem` tells them apart.
    public static func users(in database: String, session: any SQLServerSession) async throws -> [SQLServerDatabaseUser] {
        let rows = try await Admin.rows(SQLServerPrincipalStatements.usersQuery(server: session.server), in: database, session: session,
                                        refusal: "PuggleDB can’t read \(database)’s users, because this login can’t open it.")
        return try rows.map(SQLServerPrincipalStatements.user(from:))
    }

    /// What’s wrong with a user draft, each in a sentence (empty when nothing is).
    public static func userProblems(_ draft: SQLServerUserDraft, existing: SQLServerDatabaseUser? = nil, server: SQLServerServerInfo) -> [String] {
        SQLServerPrincipalStatements.userProblems(draft, existing: existing, server: server)
    }

    /// CREATE USER for the draft’s kind, then its role memberships and the schemas it owns, in `database`. A user with
    /// a password needs a contained database on SQL Server; the note says so.
    public static func createUser(_ draft: SQLServerUserDraft, in database: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.createUser(draft, in: database, server: server)
    }

    /// ALTER USER for a rename, default schema, another login (which also maps an orphaned user again), a contained
    /// user’s new password (with the old one when changing one’s own) or language; then role memberships, and schemas
    /// it takes on or gives back to `dbo`.
    public static func alterUser(_ user: SQLServerDatabaseUser, to draft: SQLServerUserDraft, newPassword: String? = nil, oldPassword: String? = nil,
                                 in database: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.alterUser(user, to: draft, newPassword: newPassword, oldPassword: oldPassword, in: database, server: server)
    }

    /// Gives the user’s schemas to `dbo` (DROP USER fails while it owns one), then DROP USER.
    public static func dropUser(_ user: SQLServerDatabaseUser, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.dropUser(user, in: database)
    }

    // MARK: Roles

    /// A database’s roles, the fixed ones first, with their owners, members and owned schemas.
    public static func roles(in database: String, session: any SQLServerSession) async throws -> [SQLServerDatabaseRole] {
        let rows = try await Admin.rows(SQLServerPrincipalStatements.rolesQuery, in: database, session: session)
        return try rows.map(SQLServerPrincipalStatements.role(from:))
    }

    public static func createRole(named name: String, owner: String? = nil, members: [String] = [], ownedSchemas: [String] = [],
                                  in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.createRole(name, owner: owner, members: members, ownedSchemas: ownedSchemas, in: database)
    }

    /// Renames a role, gives it to another owner, changes its members and the schemas it owns.
    public static func alterRole(_ role: SQLServerDatabaseRole, name: String, owner: String?, members: [String], ownedSchemas: [String],
                                 in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.alterRole(role, name: name, owner: owner, members: members, ownedSchemas: ownedSchemas, in: database)
    }

    /// Takes the members out and gives the schemas to `dbo` (DROP ROLE fails otherwise), then DROP ROLE.
    public static func dropRole(_ role: SQLServerDatabaseRole, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.dropRole(role, in: database)
    }

    // MARK: Application roles

    public static func applicationRoles(in database: String, session: any SQLServerSession) async throws -> [SQLServerApplicationRole] {
        let rows = try await Admin.rows(SQLServerPrincipalStatements.applicationRolesQuery, in: database, session: session)
        return try rows.map(SQLServerPrincipalStatements.applicationRole(from:))
    }

    /// CREATE APPLICATION ROLE with its password (one of the change’s secrets) and default schema.
    public static func createApplicationRole(named name: String, password: String, defaultSchema: String? = nil, ownedSchemas: [String] = [],
                                             in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.createApplicationRole(name, password: password, defaultSchema: defaultSchema, ownedSchemas: ownedSchemas, in: database)
    }

    /// ALTER APPLICATION ROLE for a rename, a new password (nil keeps it) or default schema, and owned schemas.
    public static func alterApplicationRole(_ role: SQLServerApplicationRole, name: String, password: String?, defaultSchema: String?,
                                            ownedSchemas: [String], in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.alterApplicationRole(role, name: name, password: password, defaultSchema: defaultSchema, ownedSchemas: ownedSchemas,
                                                          in: database)
    }

    public static func dropApplicationRole(_ role: SQLServerApplicationRole, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.dropApplicationRole(role, in: database)
    }

    // MARK: Schemas

    /// A database’s schemas with their owners and how many objects each holds.
    public static func schemas(in database: String, session: any SQLServerSession) async throws -> [SQLServerSecuritySchema] {
        let rows = try await Admin.rows(SQLServerPrincipalStatements.schemasQuery, in: database, session: session)
        return try rows.map(SQLServerPrincipalStatements.schema(from:))
    }

    /// CREATE SCHEMA, owned by `owner` (the caller when nil), in a batch of its own as T-SQL requires.
    public static func createSchema(named name: String, owner: String? = nil, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.createSchema(name, owner: owner, in: database)
    }

    public static func alterSchemaOwner(named name: String, to owner: String, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.alterSchemaOwner(name, to: owner, in: database)
    }

    /// ALTER SCHEMA … TRANSFER: moves an object, type or XML schema collection into another schema of its database.
    /// Its permissions don’t follow it; the note says so.
    public static func transfer(_ object: RelationalObjectRef, kind: SQLServerSchemaTransferKind = .object, to schema: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.transfer(object, kind: kind, to: schema)
    }

    /// DROP SCHEMA, which works only on an empty schema; the note says so.
    public static func dropSchema(named name: String, in database: String) -> SQLServerAdminChange {
        SQLServerPrincipalStatements.dropSchema(name, in: database)
    }

    // MARK: Permissions

    /// Everyone’s explicit permissions on a securable: the Permissions grid. Server-level securables are read in
    /// `master`; Azure SQL Database has none (it grants server-wide rights through server roles).
    public static func permissions(on securable: SQLServerSecurable, session: any SQLServerSession) async throws -> [SQLServerPermission] {
        let sql: String
        let database: String
        if let owner = securable.database {
            sql = SQLServerPermissionStatements.databasePermissionsQuery(.securable(securable))
            database = owner
        } else {
            try Admin.require(session.server.isAzureSQLDatabase ? noServerPermissions : nil)
            sql = SQLServerPermissionStatements.serverPermissionsQuery(.securable(securable))
            database = Admin.serverDatabase(session)
        }
        let rows = try await Admin.rows(sql, in: database, session: session)
        return rows.compactMap { SQLServerPermissionStatements.permission(from: $0, securable: securable) }
    }

    /// A principal’s explicit permissions on every securable: in `database` for a user or role, or on the server for
    /// a login or server role (`database` nil).
    public static func permissions(of principal: String, in database: String?, session: any SQLServerSession) async throws -> [SQLServerPermission] {
        if let database {
            let rows = try await Admin.rows(SQLServerPermissionStatements.databasePermissionsQuery(.grantee(principal)), in: database, session: session)
            return rows.compactMap { row in
                SQLServerPermissionStatements.databaseSecurable(from: row).flatMap { SQLServerPermissionStatements.permission(from: row, securable: $0) }
            }
        }
        try Admin.require(session.server.isAzureSQLDatabase ? noServerPermissions : nil)
        let rows = try await Admin.rows(SQLServerPermissionStatements.serverPermissionsQuery(.grantee(principal)), in: Admin.serverDatabase(session),
                                        session: session)
        return rows.compactMap { row in
            SQLServerPermissionStatements.serverSecurable(from: row).flatMap { SQLServerPermissionStatements.permission(from: row, securable: $0) }
        }
    }

    /// The permissions a kind of securable can be granted, from the server itself (`sys.fn_builtin_permissions`), so
    /// each version’s list is its own; with what covers each one.
    public static func builtinPermissions(for securable: SQLServerSecurable, session: any SQLServerSession) async throws -> [SQLServerBuiltinPermission] {
        let rows = try await Admin.rows(SQLServerPermissionStatements.builtinPermissionsQuery(className: securable.className), in: session.defaultDatabase,
                                        session: session)
        return try rows.map { row in
            SQLServerBuiltinPermission(name: try row.required("permission_name"), coveringPermission: row.trimmed("covering_permission_name"),
                                       parentClass: row.trimmed("parent_class_desc"), parentCoveringPermission: row.trimmed("parent_covering_permission_name"))
        }
    }

    /// The GRANT, DENY and REVOKE statements that take a securable’s permissions from `old` to `new` (the grid as read,
    /// and as edited), one per changed cell, revokes and denies first. With Grant is allowed everywhere; taking back a
    /// permission granted with it uses CASCADE, which the note explains.
    public static func permissionChange(on securable: SQLServerSecurable, from old: [SQLServerPermission], to new: [SQLServerPermission]) -> SQLServerAdminChange {
        SQLServerPermissionStatements.change(on: securable, from: old, to: new)
    }

    /// The permissions someone has in effect on a securable, however they came (`sys.fn_my_permissions`): the caller’s
    /// own when `principal` is nil, else as that login or user. Acting as someone else (EXECUTE AS … REVERT) happens
    /// on a connection of its own that’s closed afterwards, so a failure can’t leave a pooled connection acting as
    /// them; it needs IMPERSONATE on them. Azure SQL Database can act only as a user.
    public static func effectivePermissions(on securable: SQLServerSecurable, for principal: SQLServerEffectivePrincipal? = nil,
                                            session: any SQLServerSession) async throws -> [SQLServerEffectivePermission] {
        guard let batch = SQLServerPermissionStatements.effectivePermissionsBatch(on: securable, for: principal) else {
            throw DatabaseError.configuration(message: "SQL Server can’t work out effective permissions on a \(securable.className.lowercased()).")
        }
        if case .login? = principal, session.server.isAzureSQLDatabase {
            throw DatabaseError.configuration(message: "Azure SQL Database can’t act as a login; ask for a database user’s permissions instead.")
        }
        let database = securable.database ?? Admin.serverDatabase(session)
        let result: RelationalResult?
        if principal == nil {
            result = try await Admin.results(batch, in: database, session: session).last(where: \.hasResultSet)
        } else {
            let connection = try await session.openConnection(database: database)
            var collector = RelationalResultCollector(clock: nil)
            do {
                for try await event in connection.run(batch, parameters: [], options: RelationalExecuteOptions()) {
                    collector.add(event)
                }
            } catch {
                await connection.close()
                throw error
            }
            await connection.close()
            if let error = collector.firstError {
                if let number = error.number, Admin.permissionErrors.contains(number) {
                    let who: String
                    switch principal {
                    case .login(let name)?: who = "the login \(name)"
                    case .user(let name)?: who = "the user \(name)"
                    case nil: who = "them"
                    }
                    throw DatabaseError.configuration(message: "PuggleDB can’t act as \(who) to work out their permissions: that needs IMPERSONATE on them, or CONTROL.")
                }
                throw RelationalStatementError(error)
            }
            result = collector.finish().last(where: \.hasResultSet)
        }
        // A stopped task’s run ends early without an error: no permissions came, which isn’t having none.
        try Task.checkCancellation()
        guard let result else { return [] }
        return SQLServerServerAdmin.Rows(result).all.compactMap { row in
            guard let name = row.trimmed("permission_name") else { return nil }
            return SQLServerEffectivePermission(permission: name, column: row.trimmed("subentity_name"))
        }
    }

    static let noServerPermissions = "Azure SQL Database has no server-level permissions: it grants server-wide rights through server roles and master’s database roles."

    // MARK: Audits

    /// Why SQL Server Audit can’t be set up here (Azure SQL Database’s auditing is set up in Azure), or nil.
    public static func auditUnavailableReason(server: SQLServerServerInfo) -> String? {
        server.isAzureSQLDatabase ? "Azure SQL Database’s auditing is set up in Azure, not with T-SQL; its records can still be read from Blob storage." : nil
    }

    /// The server’s audits with where they write and whether they run.
    public static func audits(session: any SQLServerSession) async throws -> [SQLServerAudit] {
        try Admin.require(auditUnavailableReason(server: session.server))
        let rows = try await Admin.rows(SQLServerAuditStatements.auditsQuery, in: session.defaultDatabase, session: session,
                                        refusal: Admin.refusal("Reading audits", needs: "ALTER ANY SERVER AUDIT or VIEW SERVER STATE"))
        return try rows.map(SQLServerAuditStatements.audit(from:))
    }

    /// What’s wrong with an audit as edited, each in a sentence: a missing folder, a destination this server doesn’t
    /// have, a queue delay SQL Server refuses.
    public static func auditProblems(_ audit: SQLServerAudit, server: SQLServerServerInfo) -> [String] {
        SQLServerAuditStatements.problems(audit, server: server)
    }

    /// CREATE SERVER AUDIT, then turns it on when `isEnabled`.
    public static func createAudit(_ audit: SQLServerAudit) -> SQLServerAdminChange {
        SQLServerAuditStatements.create(audit)
    }

    /// ALTER SERVER AUDIT, with the audit turned off around the change (SQL Server changes audits only while they’re
    /// off) and back on when it should be; a rename is MODIFY NAME.
    public static func alterAudit(_ audit: SQLServerAudit, to edited: SQLServerAudit) -> SQLServerAdminChange {
        SQLServerAuditStatements.alter(audit, to: edited)
    }

    /// Turns the audit off when it’s on, then DROP SERVER AUDIT. Its files stay on the server.
    public static func dropAudit(_ audit: SQLServerAudit) -> SQLServerAdminChange {
        SQLServerAuditStatements.drop(audit)
    }

    /// The server audit specifications, with their actions.
    public static func serverAuditSpecifications(session: any SQLServerSession) async throws -> [SQLServerAuditSpecification] {
        try Admin.require(auditUnavailableReason(server: session.server))
        let sets = try await Admin.resultSets(SQLServerAuditStatements.serverSpecificationsQuery, in: session.defaultDatabase, session: session,
                                              refusal: Admin.refusal("Reading audit specifications", needs: "ALTER ANY SERVER AUDIT or VIEW SERVER STATE"))
        return try SQLServerAuditStatements.specifications(from: sets, database: nil)
    }

    /// One database’s audit specifications, with their actions.
    public static func databaseAuditSpecifications(in database: String, session: any SQLServerSession) async throws -> [SQLServerAuditSpecification] {
        try Admin.require(auditUnavailableReason(server: session.server))
        let sets = try await Admin.resultSets(SQLServerAuditStatements.databaseSpecificationsQuery, in: database, session: session,
                                              refusal: Admin.refusal("Reading the database’s audit specifications", needs: "ALTER ANY DATABASE AUDIT"))
        return try SQLServerAuditStatements.specifications(from: sets, database: database)
    }

    /// The action groups and database actions audit specifications can name, from the server.
    public static func auditActionCatalog(session: any SQLServerSession) async throws -> SQLServerAuditActionCatalog {
        let rows = try await Admin.rows(SQLServerAuditStatements.actionCatalogQuery, in: session.defaultDatabase, session: session)
        return SQLServerAuditStatements.actionCatalog(from: rows)
    }

    /// CREATE SERVER (or DATABASE, when the specification names one) AUDIT SPECIFICATION with its actions.
    public static func createAuditSpecification(_ specification: SQLServerAuditSpecification) -> SQLServerAdminChange {
        SQLServerAuditStatements.createSpecification(specification)
    }

    /// The specification turned off, its audit and actions changed, and turned back on when it should be.
    public static func alterAuditSpecification(_ specification: SQLServerAuditSpecification, to edited: SQLServerAuditSpecification) -> SQLServerAdminChange {
        SQLServerAuditStatements.alterSpecification(specification, to: edited)
    }

    public static func dropAuditSpecification(_ specification: SQLServerAuditSpecification) -> SQLServerAdminChange {
        SQLServerAuditStatements.dropSpecification(specification)
    }

    /// A file audit’s records, the newest first (its folder’s files, only those with its GUID in their names). Throws a
    /// sentence for audits that write elsewhere: the Windows logs can’t be read with T-SQL, and Azure’s need their
    /// storage URL (`auditRecords(pattern:…)`).
    public static func auditRecords(of audit: SQLServerAudit, query: SQLServerAuditLogQuery = SQLServerAuditLogQuery(),
                                    session: any SQLServerSession) async throws -> [SQLServerAuditRecord] {
        let pattern: String
        switch audit.destination {
        case .file:
            pattern = SQLServerAuditStatements.filePattern(of: audit) ?? ""
        case .url(let path, _):
            pattern = path
        case .applicationLog, .securityLog:
            throw DatabaseError.configuration(message: "\(audit.name) writes to a Windows event log, which T-SQL can’t read; read it on the server itself.")
        case .externalMonitor:
            throw DatabaseError.configuration(message: "\(audit.name) writes to Azure Monitor, which T-SQL can’t read.")
        }
        return try await auditRecords(pattern: pattern, guid: audit.guid, query: query, session: session)
    }

    /// The records in audit files matching a pattern (`/var/opt/mssql/audit/Logins_*.sqlaudit`, or an Azure Blob
    /// storage URL), the newest first; with `guid`, only that audit’s files.
    public static func auditRecords(pattern: String, guid: String? = nil, query: SQLServerAuditLogQuery = SQLServerAuditLogQuery(),
                                    session: any SQLServerSession) async throws -> [SQLServerAuditRecord] {
        let permission = session.server.majorVersion >= 16 && !session.server.engineEdition.isCloud ? "VIEW SERVER SECURITY AUDIT (or CONTROL SERVER)" : "CONTROL SERVER"
        let rows = try await Admin.rows(SQLServerAuditStatements.recordsQuery(pattern: pattern, guid: guid, query: query), in: session.defaultDatabase,
                                        session: session, refusal: Admin.refusal("Reading audit records", needs: permission))
        return rows.compactMap(SQLServerAuditStatements.record(from:))
    }
}
