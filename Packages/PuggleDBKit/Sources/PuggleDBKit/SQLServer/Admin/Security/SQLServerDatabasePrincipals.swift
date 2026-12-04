import Foundation

// MARK: Users

/// What a database user is, as `sys.database_principals.type` says.
public enum SQLServerUserKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// A SQL user: with a login, with a password of its own (contained), or without either.
    case sqlUser = "S"
    case windowsUser = "U"
    case windowsGroup = "G"
    /// A Microsoft Entra user or application (E), or group (X).
    case entraUser = "E"
    case entraGroup = "X"
    /// Mapped to a certificate (C) or an asymmetric key (K), for signing code.
    case certificate = "C"
    case asymmetricKey = "K"
}

/// How a database user signs in, as `sys.database_principals.authentication_type` says.
public enum SQLServerUserAuthentication: Int, Hashable, Sendable, Codable, CaseIterable {
    /// No sign-in: a user without a login, or mapped to a certificate or key.
    case none = 0
    /// Through a login on the server.
    case instance = 1
    /// With a password of its own, in a contained database (or on Azure SQL Database).
    case database = 2
    case windows = 3
    case entra = 4
}

/// A database user: a row of Security’s Users list for one database.
public struct SQLServerDatabaseUser: Hashable, Sendable, Identifiable {
    public var name: String
    public var principalID: Int
    public var kind: SQLServerUserKind
    public var authentication: SQLServerUserAuthentication
    public var defaultSchema: String?
    /// A contained user’s default language.
    public var defaultLanguage: String?
    public var created: Date?
    public var modified: Date?
    public var sid: String?
    /// The login it’s mapped to; nil without one (and always on Azure SQL Database, whose logins live in `master`).
    public var login: String?
    /// Mapped to a login that no longer exists, or to none on this server (after a restore from another server).
    public var isOrphaned: Bool
    /// CONNECT on the database: granted, denied, or nil when neither was said.
    public var connectPermission: SQLServerPermissionState?
    public var ownedSchemas: [String]
    /// The database roles it’s a member of (`public` aside).
    public var roles: [String]

    public var id: String { name }

    /// `dbo`, `guest`, `INFORMATION_SCHEMA`, `sys`, and SQL Server’s `##MS_…##` users, which a list keeps apart.
    public var isSystem: Bool { (1...4).contains(principalID) || name.hasPrefix("##") }

    /// What a list shows: “SQL user with login”, “SQL user with password”, “SQL user without login”, “Windows group”…
    public var displayKind: String {
        switch (kind, authentication) {
        case (.sqlUser, .instance): "SQL user with login"
        case (.sqlUser, .database): "SQL user with password"
        case (.sqlUser, _): "SQL user without login"
        case (.windowsUser, _): "Windows user"
        case (.windowsGroup, _): "Windows group"
        case (.entraUser, _): "Microsoft Entra user"
        case (.entraGroup, _): "Microsoft Entra group"
        case (.certificate, _): "User mapped to a certificate"
        case (.asymmetricKey, _): "User mapped to an asymmetric key"
        }
    }

    public init(name: String, principalID: Int = 5, kind: SQLServerUserKind = .sqlUser, authentication: SQLServerUserAuthentication = .instance,
                defaultSchema: String? = "dbo", defaultLanguage: String? = nil, created: Date? = nil, modified: Date? = nil, sid: String? = nil,
                login: String? = nil, isOrphaned: Bool = false, connectPermission: SQLServerPermissionState? = .grant, ownedSchemas: [String] = [],
                roles: [String] = []) {
        self.name = name
        self.principalID = principalID
        self.kind = kind
        self.authentication = authentication
        self.defaultSchema = defaultSchema
        self.defaultLanguage = defaultLanguage
        self.created = created
        self.modified = modified
        self.sid = sid
        self.login = login
        self.isOrphaned = isOrphaned
        self.connectPermission = connectPermission
        self.ownedSchemas = ownedSchemas
        self.roles = roles
    }
}

/// A database user as the user sheet edits it.
public struct SQLServerUserDraft: Hashable, Sendable {
    /// How a new user signs in.
    public enum Source: Hashable, Sendable {
        /// Through a login (FOR LOGIN).
        case login(String)
        /// With a password of its own: a contained database on SQL Server, any database on Azure SQL Database.
        case password(String)
        /// Neither: for impersonation (EXECUTE AS USER) and signing.
        case withoutLogin
        case certificate(String)
        case asymmetricKey(String)
        /// A Windows user or group, through its login or (in a contained database) without one.
        case windows(login: String?)
        /// A Microsoft Entra user, group or application, by display name, optionally with its object ID.
        case entra(objectID: String?)
    }

    public var name: String
    public var source: Source
    /// Nil leaves it unset (`dbo` for a new user). Certificate and key users can’t have one.
    public var defaultSchema: String?
    /// A contained user’s default language; nil for the database’s.
    public var defaultLanguage: String?
    public var roles: [String]
    public var ownedSchemas: [String]

    public init(name: String, source: Source, defaultSchema: String? = nil, defaultLanguage: String? = nil, roles: [String] = [], ownedSchemas: [String] = []) {
        self.name = name
        self.source = source
        self.defaultSchema = defaultSchema
        self.defaultLanguage = defaultLanguage
        self.roles = roles
        self.ownedSchemas = ownedSchemas
    }

    /// A draft of an existing user, for its sheet: everything as the server has it, without a new password.
    public init(_ user: SQLServerDatabaseUser) {
        let source: Source
        switch (user.kind, user.authentication) {
        case (.sqlUser, .instance): source = .login(user.login ?? user.name)
        case (.sqlUser, .database): source = .password("")
        case (.sqlUser, _): source = .withoutLogin
        case (.windowsUser, _), (.windowsGroup, _): source = .windows(login: user.login)
        case (.entraUser, _), (.entraGroup, _): source = .entra(objectID: nil)
        case (.certificate, _): source = .certificate("")
        case (.asymmetricKey, _): source = .asymmetricKey("")
        }
        self.init(name: user.name, source: source, defaultSchema: user.defaultSchema, defaultLanguage: user.defaultLanguage, roles: user.roles,
                  ownedSchemas: user.ownedSchemas)
    }
}

// MARK: Roles and schemas

/// A database role, fixed (`db_owner`, `db_datareader`…) or made by someone, with its members.
public struct SQLServerDatabaseRole: Hashable, Sendable, Identifiable {
    public var name: String
    public var principalID: Int
    /// One of SQL Server’s own roles, which can’t be changed or dropped (`public` included).
    public var isFixed: Bool
    public var owner: String?
    public var members: [String]
    public var ownedSchemas: [String]
    public var created: Date?
    public var modified: Date?

    public var id: String { name }

    public init(name: String, principalID: Int = 0, isFixed: Bool = false, owner: String? = "dbo", members: [String] = [], ownedSchemas: [String] = [],
                created: Date? = nil, modified: Date? = nil) {
        self.name = name
        self.principalID = principalID
        self.isFixed = isFixed
        self.owner = owner
        self.members = members
        self.ownedSchemas = ownedSchemas
        self.created = created
        self.modified = modified
    }
}

/// An application role: permissions an application takes on with a password (`sp_setapprole`), whoever signed in.
public struct SQLServerApplicationRole: Hashable, Sendable, Identifiable {
    public var name: String
    public var principalID: Int
    public var defaultSchema: String?
    public var ownedSchemas: [String]
    public var created: Date?
    public var modified: Date?

    public var id: String { name }

    public init(name: String, principalID: Int = 0, defaultSchema: String? = "dbo", ownedSchemas: [String] = [], created: Date? = nil, modified: Date? = nil) {
        self.name = name
        self.principalID = principalID
        self.defaultSchema = defaultSchema
        self.ownedSchemas = ownedSchemas
        self.created = created
        self.modified = modified
    }
}

/// A schema as Security shows it: its owner and how many objects it holds.
public struct SQLServerSecuritySchema: Hashable, Sendable, Identifiable {
    public var schemaID: Int
    public var name: String
    public var owner: String?
    public var objectCount: Int

    public var id: String { name }

    /// The schemas every database has (`dbo`, `guest`, `INFORMATION_SCHEMA`, `sys` and the fixed roles’ own), which
    /// can’t be dropped.
    public var isBuiltIn: Bool { schemaID <= 4 || schemaID >= 16_384 }

    public init(schemaID: Int, name: String, owner: String? = "dbo", objectCount: Int = 0) {
        self.schemaID = schemaID
        self.name = name
        self.owner = owner
        self.objectCount = objectCount
    }
}

// MARK: Reading and writing

/// Database users, roles, application roles and schemas: their queries, how their rows read, and the statements that
/// change them. Each runs in its database.
enum SQLServerPrincipalStatements {
    typealias Admin = SQLServerServerAdmin

    static func ownedSchemasColumn(_ principal: String) -> String {
        Admin.jsonNames("s.name", from: "sys.schemas AS s WHERE s.principal_id = \(principal)")
    }

    static func rolesColumn(_ principal: String) -> String {
        Admin.jsonNames("r.name", from: """
            sys.database_role_members AS rm JOIN sys.database_principals AS r ON r.principal_id = rm.role_principal_id \
            WHERE rm.member_principal_id = \(principal)
            """)
    }

    static func usersQuery(server: SQLServerServerInfo) -> String {
        let azure = server.isAzureSQLDatabase
        return """
            SELECT dp.principal_id, dp.name, dp.type, dp.authentication_type, dp.default_schema_name, dp.default_language_name,
                   \(Admin.utcText(local: "dp.create_date")) AS create_date, \(Admin.utcText(local: "dp.modify_date")) AS modify_date,
                   CONVERT(varchar(172), dp.sid, 1) AS sid, \(azure ? "CONVERT(sysname, NULL)" : "sp.name") AS login_name,
                   \(azure ? "0" : """
                       CASE WHEN dp.type IN ('S', 'U', 'G') AND dp.authentication_type = 1 AND dp.principal_id > 4 AND sp.sid IS NULL THEN 1 ELSE 0 END
                       """) AS is_orphaned,
                   (SELECT TOP (1) p.state FROM sys.database_permissions AS p
                     WHERE p.grantee_principal_id = dp.principal_id AND p.class = 0 AND p.type = 'CO') AS connect_state,
                   \(ownedSchemasColumn("dp.principal_id")) AS owned_schemas, \(rolesColumn("dp.principal_id")) AS roles
            FROM sys.database_principals AS dp
            \(azure ? "" : "LEFT JOIN sys.server_principals AS sp ON sp.sid = dp.sid")
            WHERE dp.type IN ('S', 'U', 'G', 'E', 'X', 'C', 'K')
            ORDER BY dp.name
            """
    }

    static func user(from row: Admin.Row) throws -> SQLServerDatabaseUser {
        SQLServerDatabaseUser(
            name: try row.required("name"), principalID: row.int("principal_id") ?? 0,
            kind: SQLServerUserKind(rawValue: row.trimmed("type") ?? "S") ?? .sqlUser,
            authentication: SQLServerUserAuthentication(rawValue: row.int("authentication_type") ?? 0) ?? .none,
            defaultSchema: row.text("default_schema_name"), defaultLanguage: row.text("default_language_name"), created: row.date("create_date"),
            modified: row.date("modify_date"), sid: Admin.hex(row.text("sid")), login: row.text("login_name"), isOrphaned: row.flag("is_orphaned"),
            connectPermission: row.trimmed("connect_state").flatMap(SQLServerPermissionState.init(rawValue:)), ownedSchemas: row.names("owned_schemas"),
            roles: row.names("roles").filter { $0 != "public" })
    }

    static func userProblems(_ draft: SQLServerUserDraft, existing: SQLServerDatabaseUser?, server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        if draft.name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the user’s name.") }
        let isNew = existing == nil
        switch draft.source {
        case .login(let login):
            if login.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Choose the login the user signs in with.") }
        case .password(let password):
            if isNew && password.isEmpty { problems.append("Enter a password for the user.") }
            if let problem = SQLServerLoginStatements.passwordProblem(password) { problems.append(problem) }
        case .certificate(let name), .asymmetricKey(let name):
            if isNew && name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Choose the certificate or key the user comes from.") }
            if let schema = draft.defaultSchema, !schema.isEmpty, schema != existing?.defaultSchema {
                problems.append("A user mapped to a certificate or key can’t have a default schema.")
            }
        case .windows:
            if server.isAzureSQLDatabase || server.isManagedInstance { problems.append("\(Admin.productName(server)) has no Windows users.") }
        case .entra(let objectID):
            if !server.engineEdition.isCloud && server.majorVersion < 16 { problems.append("Microsoft Entra users need SQL Server 2022 or later.") }
            if let objectID, !objectID.isEmpty, UUID(uuidString: objectID) == nil {
                problems.append("Write the object ID as a GUID: 6f9619ff-8b86-d011-b42d-00c04fc964ff.")
            }
        case .withoutLogin:
            break
        }
        if let language = draft.defaultLanguage, !language.isEmpty, server.isAzureSQLDatabase {
            problems.append("Azure SQL Database users can’t have a default language of their own.")
        }
        return problems
    }

    static func createUser(_ draft: SQLServerUserDraft, in database: String, server: SQLServerServerInfo) -> SQLServerAdminChange {
        let name = Admin.quote(draft.name)
        var options: [String] = []
        let schema = draft.defaultSchema.flatMap { $0.isEmpty ? nil : $0 }
        var secrets: [String] = []
        var notes: [String] = []
        let statement: String
        switch draft.source {
        case .login(let login):
            statement = "CREATE USER \(name) FOR LOGIN \(Admin.quote(login))"
            if let schema { options.append("DEFAULT_SCHEMA = " + Admin.quote(schema)) }
        case .password(let password):
            let literal = Admin.literal(password)
            secrets.append(literal)
            statement = "CREATE USER \(name)"
            options.append("PASSWORD = " + literal)
            if let schema { options.append("DEFAULT_SCHEMA = " + Admin.quote(schema)) }
            if let language = draft.defaultLanguage, !language.isEmpty, !server.isAzureSQLDatabase {
                options.append("DEFAULT_LANGUAGE = " + Admin.quote(language))
            }
            if !server.isAzureSQLDatabase {
                notes.append("A user with a password needs a contained database (CONTAINMENT = PARTIAL) and contained database authentication on the server, and signs in by naming the database.")
            }
        case .withoutLogin:
            statement = "CREATE USER \(name) WITHOUT LOGIN"
            if let schema { options.append("DEFAULT_SCHEMA = " + Admin.quote(schema)) }
        case .certificate(let certificate):
            statement = "CREATE USER \(name) FOR CERTIFICATE \(Admin.quote(certificate))"
        case .asymmetricKey(let key):
            statement = "CREATE USER \(name) FROM ASYMMETRIC KEY \(Admin.quote(key))"
        case .windows(let login):
            statement = "CREATE USER \(name)" + (login.flatMap { $0.isEmpty ? nil : " FOR LOGIN " + Admin.quote($0) } ?? "")
            if let schema { options.append("DEFAULT_SCHEMA = " + Admin.quote(schema)) }
        case .entra(let objectID):
            statement = "CREATE USER \(name) FROM EXTERNAL PROVIDER"
            if let objectID, !objectID.isEmpty { options.append("OBJECT_ID = " + SQLServerScriptText.plainLiteral(objectID)) }
            if let schema { options.append("DEFAULT_SCHEMA = " + Admin.quote(schema)) }
        }
        var batches = [statement + (options.isEmpty ? "" : " WITH " + options.joined(separator: ", "))]
        for role in Admin.unique(draft.roles) where role != "public" {
            batches.append("ALTER ROLE \(Admin.quote(role)) ADD MEMBER \(name)")
        }
        for schema in Admin.unique(draft.ownedSchemas) {
            batches.append("ALTER AUTHORIZATION ON SCHEMA::\(Admin.quote(schema)) TO \(name)")
        }
        return SQLServerAdminChange(batches: batches, database: database, notes: notes, secrets: secrets)
    }

    static func alterUser(_ user: SQLServerDatabaseUser, to draft: SQLServerUserDraft, newPassword: String?, oldPassword: String?, in database: String,
                          server: SQLServerServerInfo) -> SQLServerAdminChange {
        var options: [String] = []
        var secrets: [String] = []
        if draft.name != user.name { options.append("NAME = " + Admin.quote(draft.name)) }
        let schema = draft.defaultSchema.flatMap { $0.isEmpty ? nil : $0 }
        if schema != user.defaultSchema, let schema, user.kind != .certificate, user.kind != .asymmetricKey {
            options.append("DEFAULT_SCHEMA = " + Admin.quote(schema))
        }
        if case .login(let login) = draft.source, user.kind == .sqlUser, login != user.login || user.isOrphaned {
            options.append("LOGIN = " + Admin.quote(login))
        }
        if let newPassword, !newPassword.isEmpty, user.authentication == .database {
            let literal = Admin.literal(newPassword)
            secrets.append(literal)
            var password = "PASSWORD = " + literal
            if let oldPassword, !oldPassword.isEmpty {
                let old = Admin.literal(oldPassword)
                secrets.append(old)
                password += " OLD_PASSWORD = " + old
            }
            options.append(password)
        }
        let language = draft.defaultLanguage.flatMap { $0.isEmpty ? nil : $0 }
        if language != user.defaultLanguage, let language, user.authentication == .database, !server.isAzureSQLDatabase {
            options.append("DEFAULT_LANGUAGE = " + Admin.quote(language))
        }
        var batches: [String] = []
        if !options.isEmpty { batches.append("ALTER USER \(Admin.quote(user.name)) WITH " + options.joined(separator: ", ")) }
        let name = Admin.quote(draft.name)
        for role in Admin.unique(user.roles) where !draft.roles.contains(role) && role != "public" {
            batches.append("ALTER ROLE \(Admin.quote(role)) DROP MEMBER \(name)")
        }
        for role in Admin.unique(draft.roles) where !user.roles.contains(role) && role != "public" {
            batches.append("ALTER ROLE \(Admin.quote(role)) ADD MEMBER \(name)")
        }
        batches += schemaOwnershipChanges(from: user.ownedSchemas, to: draft.ownedSchemas, owner: name)
        return SQLServerAdminChange(batches: batches, database: database, secrets: secrets)
    }

    /// ALTER AUTHORIZATION for schemas the principal takes on, and for those it gives up, back to `dbo`.
    static func schemaOwnershipChanges(from old: [String], to new: [String], owner: String) -> [String] {
        let before = Admin.unique(old)
        let after = Admin.unique(new)
        return before.filter { !after.contains($0) }.map { "ALTER AUTHORIZATION ON SCHEMA::\(Admin.quote($0)) TO [dbo]" }
            + after.filter { !before.contains($0) }.map { "ALTER AUTHORIZATION ON SCHEMA::\(Admin.quote($0)) TO \(owner)" }
    }

    /// Schemas the principal owns go back to `dbo` first, since DROP fails while it owns one.
    static func dropUser(_ user: SQLServerDatabaseUser, in database: String) -> SQLServerAdminChange {
        var batches = schemaOwnershipChanges(from: user.ownedSchemas, to: [], owner: "")
        batches.append("DROP USER \(Admin.quote(user.name))")
        let notes = user.ownedSchemas.isEmpty ? [] : ["The schemas the user owns go to dbo first."]
        return SQLServerAdminChange(batches: batches, database: database, notes: notes)
    }

    // MARK: Roles

    static let rolesQuery = """
        SELECT r.principal_id, r.name, CONVERT(int, r.is_fixed_role) AS is_fixed_role, USER_NAME(r.owning_principal_id) AS owner_name,
               \(Admin.utcText(local: "r.create_date")) AS create_date, \(Admin.utcText(local: "r.modify_date")) AS modify_date,
               \(Admin.jsonNames("m.name", from: """
                   sys.database_role_members AS rm JOIN sys.database_principals AS m ON m.principal_id = rm.member_principal_id \
                   WHERE rm.role_principal_id = r.principal_id
                   """)) AS members,
               \(Admin.jsonNames("s.name", from: "sys.schemas AS s WHERE s.principal_id = r.principal_id")) AS owned_schemas
        FROM sys.database_principals AS r
        WHERE r.type = 'R'
        ORDER BY r.is_fixed_role DESC, r.name
        """

    static func role(from row: Admin.Row) throws -> SQLServerDatabaseRole {
        let name = try row.required("name")
        return SQLServerDatabaseRole(name: name, principalID: row.int("principal_id") ?? 0, isFixed: row.flag("is_fixed_role") || name == "public",
                                     owner: row.text("owner_name"), members: row.names("members"), ownedSchemas: row.names("owned_schemas"),
                                     created: row.date("create_date"), modified: row.date("modify_date"))
    }

    static func createRole(_ name: String, owner: String?, members: [String], ownedSchemas: [String], in database: String) -> SQLServerAdminChange {
        let role = Admin.quote(name)
        var batches = ["CREATE ROLE \(role)" + (owner.flatMap { $0.isEmpty ? nil : " AUTHORIZATION " + Admin.quote($0) } ?? "")]
        batches += SQLServerLoginStatements.membershipChanges(of: role, from: [], to: members, statement: "ALTER ROLE")
        batches += schemaOwnershipChanges(from: [], to: ownedSchemas, owner: role)
        return SQLServerAdminChange(batches: batches, database: database)
    }

    static func alterRole(_ role: SQLServerDatabaseRole, name: String, owner: String?, members: [String], ownedSchemas: [String],
                          in database: String) -> SQLServerAdminChange {
        var batches: [String] = []
        if name != role.name { batches.append("ALTER ROLE \(Admin.quote(role.name)) WITH NAME = \(Admin.quote(name))") }
        let quoted = Admin.quote(name)
        if let owner, !owner.isEmpty, owner != role.owner { batches.append("ALTER AUTHORIZATION ON ROLE::\(quoted) TO \(Admin.quote(owner))") }
        batches += SQLServerLoginStatements.membershipChanges(of: quoted, from: role.members, to: members, statement: "ALTER ROLE")
        batches += schemaOwnershipChanges(from: role.ownedSchemas, to: ownedSchemas, owner: quoted)
        return SQLServerAdminChange(batches: batches, database: database)
    }

    /// Members leave and schemas go back to `dbo` first, since DROP ROLE fails otherwise.
    static func dropRole(_ role: SQLServerDatabaseRole, in database: String) -> SQLServerAdminChange {
        let quoted = Admin.quote(role.name)
        var batches = SQLServerLoginStatements.membershipChanges(of: quoted, from: role.members, to: [], statement: "ALTER ROLE")
        batches += schemaOwnershipChanges(from: role.ownedSchemas, to: [], owner: "")
        batches.append("DROP ROLE \(quoted)")
        return SQLServerAdminChange(batches: batches, database: database)
    }

    // MARK: Application roles

    static let applicationRolesQuery = """
        SELECT a.principal_id, a.name, a.default_schema_name, \(Admin.utcText(local: "a.create_date")) AS create_date,
               \(Admin.utcText(local: "a.modify_date")) AS modify_date,
               \(Admin.jsonNames("s.name", from: "sys.schemas AS s WHERE s.principal_id = a.principal_id")) AS owned_schemas
        FROM sys.database_principals AS a
        WHERE a.type = 'A'
        ORDER BY a.name
        """

    static func applicationRole(from row: Admin.Row) throws -> SQLServerApplicationRole {
        SQLServerApplicationRole(name: try row.required("name"), principalID: row.int("principal_id") ?? 0, defaultSchema: row.text("default_schema_name"),
                                 ownedSchemas: row.names("owned_schemas"), created: row.date("create_date"), modified: row.date("modify_date"))
    }

    static func createApplicationRole(_ name: String, password: String, defaultSchema: String?, ownedSchemas: [String], in database: String) -> SQLServerAdminChange {
        let role = Admin.quote(name)
        let literal = Admin.literal(password)
        var options = ["PASSWORD = " + literal]
        if let defaultSchema, !defaultSchema.isEmpty { options.append("DEFAULT_SCHEMA = " + Admin.quote(defaultSchema)) }
        var batches = ["CREATE APPLICATION ROLE \(role) WITH " + options.joined(separator: ", ")]
        batches += schemaOwnershipChanges(from: [], to: ownedSchemas, owner: role)
        return SQLServerAdminChange(batches: batches, database: database, secrets: [literal])
    }

    static func alterApplicationRole(_ role: SQLServerApplicationRole, name: String, password: String?, defaultSchema: String?, ownedSchemas: [String],
                                     in database: String) -> SQLServerAdminChange {
        var options: [String] = []
        var secrets: [String] = []
        if name != role.name { options.append("NAME = " + Admin.quote(name)) }
        if let password, !password.isEmpty {
            let literal = Admin.literal(password)
            secrets.append(literal)
            options.append("PASSWORD = " + literal)
        }
        if let defaultSchema, !defaultSchema.isEmpty, defaultSchema != role.defaultSchema { options.append("DEFAULT_SCHEMA = " + Admin.quote(defaultSchema)) }
        var batches: [String] = []
        if !options.isEmpty { batches.append("ALTER APPLICATION ROLE \(Admin.quote(role.name)) WITH " + options.joined(separator: ", ")) }
        batches += schemaOwnershipChanges(from: role.ownedSchemas, to: ownedSchemas, owner: Admin.quote(name))
        return SQLServerAdminChange(batches: batches, database: database, secrets: secrets)
    }

    static func dropApplicationRole(_ role: SQLServerApplicationRole, in database: String) -> SQLServerAdminChange {
        var batches = schemaOwnershipChanges(from: role.ownedSchemas, to: [], owner: "")
        batches.append("DROP APPLICATION ROLE \(Admin.quote(role.name))")
        return SQLServerAdminChange(batches: batches, database: database)
    }

    // MARK: Schemas

    static let schemasQuery = """
        SELECT s.schema_id, s.name, USER_NAME(s.principal_id) AS owner_name,
               (SELECT COUNT(*) FROM sys.objects AS o WHERE o.schema_id = s.schema_id AND o.parent_object_id = 0) AS object_count
        FROM sys.schemas AS s
        ORDER BY s.name
        """

    static func schema(from row: Admin.Row) throws -> SQLServerSecuritySchema {
        SQLServerSecuritySchema(schemaID: row.int("schema_id") ?? 0, name: try row.required("name"), owner: row.text("owner_name"),
                                objectCount: row.int("object_count") ?? 0)
    }

    static func createSchema(_ name: String, owner: String?, in database: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["CREATE SCHEMA \(Admin.quote(name))" + (owner.flatMap { $0.isEmpty ? nil : " AUTHORIZATION " + Admin.quote($0) } ?? "")],
                             database: database)
    }

    static func alterSchemaOwner(_ name: String, to owner: String, in database: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["ALTER AUTHORIZATION ON SCHEMA::\(Admin.quote(name)) TO \(Admin.quote(owner))"], database: database)
    }

    static func transfer(_ object: RelationalObjectRef, kind: SQLServerSchemaTransferKind, to schema: String) -> SQLServerAdminChange {
        let prefix: String
        switch kind {
        case .object: prefix = ""
        case .type: prefix = "TYPE::"
        case .xmlSchemaCollection: prefix = "XML SCHEMA COLLECTION::"
        }
        return SQLServerAdminChange(batches: ["ALTER SCHEMA \(Admin.quote(schema)) TRANSFER \(prefix)\(Admin.quote(object))"], database: object.database,
                                    notes: ["Permissions granted on the object are dropped when it moves to another schema."])
    }

    static func dropSchema(_ name: String, in database: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["DROP SCHEMA \(Admin.quote(name))"], database: database,
                             notes: ["A schema can only be dropped when it holds no objects."])
    }
}

/// What kind of thing moves to another schema (ALTER SCHEMA … TRANSFER), which decides how it’s named.
public enum SQLServerSchemaTransferKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// A table, view, procedure, function, synonym, sequence or queue.
    case object
    case type
    case xmlSchemaCollection
}
