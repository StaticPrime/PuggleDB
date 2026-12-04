import Foundation

// MARK: Logins

/// How a login proves who it is, as `sys.server_principals.type` says.
public enum SQLServerLoginKind: String, Hashable, Sendable, Codable, CaseIterable {
    /// A SQL Server login with a password (S).
    case sqlLogin = "S"
    /// A Windows user (U) or group (G).
    case windowsUser = "U"
    case windowsGroup = "G"
    /// A Microsoft Entra user or application (E), or group (X).
    case entraUser = "E"
    case entraGroup = "X"
    /// A login mapped to a certificate (C) or an asymmetric key (K), for signing code; it can’t connect.
    case certificate = "C"
    case asymmetricKey = "K"

    /// What a list shows: “SQL login”, “Windows group”.
    public var displayName: String {
        switch self {
        case .sqlLogin: "SQL login"
        case .windowsUser: "Windows user"
        case .windowsGroup: "Windows group"
        case .entraUser: "Microsoft Entra user"
        case .entraGroup: "Microsoft Entra group"
        case .certificate: "Certificate"
        case .asymmetricKey: "Asymmetric key"
        }
    }

    /// Whether someone can connect with it (certificate and key logins only sign code).
    public var canConnect: Bool { self != .certificate && self != .asymmetricKey }
}

/// A login (a server principal), with its password policy and status: a row of Security’s Logins list.
public struct SQLServerLogin: Hashable, Sendable, Identifiable {
    public var name: String
    public var principalID: Int
    public var kind: SQLServerLoginKind
    /// Its security identifier as hex (“0x…”): a SQL login made again elsewhere with the same SID keeps its users.
    public var sid: String?
    public var isDisabled: Bool
    public var created: Date?
    public var modified: Date?
    public var defaultDatabase: String?
    public var defaultLanguage: String?
    /// The Windows password policy applies (CHECK_POLICY), and so does its expiration (CHECK_EXPIRATION); SQL logins
    /// only.
    public var checksPolicy: Bool
    public var checksExpiration: Bool
    /// Locked out after too many bad passwords, expired, or asked to change its password at its next sign-in.
    public var isLocked: Bool
    public var isExpired: Bool
    public var mustChangePassword: Bool
    public var daysUntilExpiration: Int?
    public var passwordLastSet: Date?
    public var badPasswordCount: Int?
    /// The credential mapped to it, and the certificate or key a signing login comes from.
    public var credential: String?
    public var certificate: String?
    public var asymmetricKey: String?
    /// Whether it may connect at all (CONNECT SQL): granted, denied, or nil when neither was said (it’s granted when
    /// a login is made).
    public var connectPermission: SQLServerPermissionState?
    /// The server roles it’s a member of, `public` aside.
    public var serverRoles: [String]

    public var id: String { name }

    /// SQL Server’s own logins (`##MS_…##`, `NT SERVICE\…`, `NT AUTHORITY\…`), which a list keeps apart.
    public var isSystem: Bool {
        name.hasPrefix("##") || name.uppercased().hasPrefix("NT SERVICE\\") || name.uppercased().hasPrefix("NT AUTHORITY\\")
    }

    public init(name: String, principalID: Int = 0, kind: SQLServerLoginKind = .sqlLogin, sid: String? = nil, isDisabled: Bool = false, created: Date? = nil,
                modified: Date? = nil, defaultDatabase: String? = "master", defaultLanguage: String? = nil, checksPolicy: Bool = false,
                checksExpiration: Bool = false, isLocked: Bool = false, isExpired: Bool = false, mustChangePassword: Bool = false,
                daysUntilExpiration: Int? = nil, passwordLastSet: Date? = nil, badPasswordCount: Int? = nil, credential: String? = nil,
                certificate: String? = nil, asymmetricKey: String? = nil, connectPermission: SQLServerPermissionState? = .grant, serverRoles: [String] = []) {
        self.name = name
        self.principalID = principalID
        self.kind = kind
        self.sid = sid
        self.isDisabled = isDisabled
        self.created = created
        self.modified = modified
        self.defaultDatabase = defaultDatabase
        self.defaultLanguage = defaultLanguage
        self.checksPolicy = checksPolicy
        self.checksExpiration = checksExpiration
        self.isLocked = isLocked
        self.isExpired = isExpired
        self.mustChangePassword = mustChangePassword
        self.daysUntilExpiration = daysUntilExpiration
        self.passwordLastSet = passwordLastSet
        self.badPasswordCount = badPasswordCount
        self.credential = credential
        self.certificate = certificate
        self.asymmetricKey = asymmetricKey
        self.connectPermission = connectPermission
        self.serverRoles = serverRoles
    }
}

/// A login as the login sheet edits it: made new (`SQLServerSecurity.createLogin`) or changed from what the server has
/// (`alterLogin`).
public struct SQLServerLoginDraft: Hashable, Sendable {
    /// How a new login proves who it is.
    public enum Source: Hashable, Sendable {
        /// A SQL login, with `password`.
        case sqlLogin
        /// A Windows user or group, named `DOMAIN\name`.
        case windows
        /// A Microsoft Entra user, group or application, by its display name, and optionally its object ID (needed
        /// when two share a name).
        case entra(objectID: String?)
        /// Mapped to a certificate or an asymmetric key in `master`, for signing code.
        case certificate(String)
        case asymmetricKey(String)
    }

    public var name: String
    public var source: Source
    /// A new login’s password, or a new password for an existing one; nil or empty keeps the password.
    public var password: String?
    /// The current password, when a login changes its own (OLD_PASSWORD).
    public var oldPassword: String?
    /// Asks for a new password at the next sign-in (MUST_CHANGE), which needs both checks on and a new password.
    public var mustChangePassword: Bool
    public var checksPolicy: Bool
    public var checksExpiration: Bool
    /// Unlocks a login that too many bad passwords locked out.
    public var unlocks: Bool
    public var defaultDatabase: String
    /// Nil for the server’s default language.
    public var defaultLanguage: String?
    public var credential: String?
    /// A new SQL login’s SID as hex (“0x…”), to match users of a database restored from another server; nil for a new
    /// one.
    public var sid: String?
    public var serverRoles: [String]
    public var isEnabled: Bool
    /// CONNECT SQL: granted, denied, or nil to leave it as it is (a new login gets it granted).
    public var connectPermission: SQLServerPermissionState?

    public init(name: String, source: Source = .sqlLogin, password: String? = nil, oldPassword: String? = nil, mustChangePassword: Bool = false,
                checksPolicy: Bool = true, checksExpiration: Bool = false, unlocks: Bool = false, defaultDatabase: String = "master",
                defaultLanguage: String? = nil, credential: String? = nil, sid: String? = nil, serverRoles: [String] = [], isEnabled: Bool = true,
                connectPermission: SQLServerPermissionState? = nil) {
        self.name = name
        self.source = source
        self.password = password
        self.oldPassword = oldPassword
        self.mustChangePassword = mustChangePassword
        self.checksPolicy = checksPolicy
        self.checksExpiration = checksExpiration
        self.unlocks = unlocks
        self.defaultDatabase = defaultDatabase
        self.defaultLanguage = defaultLanguage
        self.credential = credential
        self.sid = sid
        self.serverRoles = serverRoles
        self.isEnabled = isEnabled
        self.connectPermission = connectPermission
    }

    /// A draft of an existing login, for its sheet: everything as the server has it, without a new password.
    public init(_ login: SQLServerLogin) {
        let source: Source
        switch login.kind {
        case .sqlLogin: source = .sqlLogin
        case .windowsUser, .windowsGroup: source = .windows
        case .entraUser, .entraGroup: source = .entra(objectID: nil)
        case .certificate: source = .certificate(login.certificate ?? "")
        case .asymmetricKey: source = .asymmetricKey(login.asymmetricKey ?? "")
        }
        self.init(name: login.name, source: source, mustChangePassword: login.mustChangePassword, checksPolicy: login.checksPolicy,
                  checksExpiration: login.checksExpiration, defaultDatabase: login.defaultDatabase ?? "master", defaultLanguage: login.defaultLanguage,
                  credential: login.credential, sid: login.sid, serverRoles: login.serverRoles, isEnabled: !login.isDisabled,
                  connectPermission: login.connectPermission)
    }
}

/// A server role, fixed (`sysadmin`, `##MS_ServerStateReader##`) or made by someone, with its members.
public struct SQLServerServerRole: Hashable, Sendable, Identifiable {
    public var name: String
    public var principalID: Int
    /// One of SQL Server’s own roles, which can’t be changed or dropped (`public` included).
    public var isFixed: Bool
    public var owner: String?
    public var members: [String]

    public var id: String { name }

    public init(name: String, principalID: Int = 0, isFixed: Bool = false, owner: String? = nil, members: [String] = []) {
        self.name = name
        self.principalID = principalID
        self.isFixed = isFixed
        self.owner = owner
        self.members = members
    }
}

/// A credential: an identity and a secret SQL Server uses outside itself (a proxy account, a storage account, a
/// linked server), kept on the server or in one database. The secret is never shown.
public struct SQLServerCredential: Hashable, Sendable, Identifiable {
    public var credentialID: Int
    public var name: String
    /// The account or kind of secret: “DOMAIN\backup”, “SHARED ACCESS SIGNATURE”, “Managed Identity”.
    public var identity: String
    public var created: Date?
    public var modified: Date?
    /// The extensible key management provider it belongs to, if any.
    public var provider: String?
    /// Kept in one database (CREATE DATABASE SCOPED CREDENTIAL) rather than on the server.
    public var isDatabaseScoped: Bool

    public var id: String { "\(isDatabaseScoped ? "database" : "server")/\(name)" }

    public init(credentialID: Int = 0, name: String, identity: String, created: Date? = nil, modified: Date? = nil, provider: String? = nil,
                isDatabaseScoped: Bool = false) {
        self.credentialID = credentialID
        self.name = name
        self.identity = identity
        self.created = created
        self.modified = modified
        self.provider = provider
        self.isDatabaseScoped = isDatabaseScoped
    }
}

/// How a login is mapped into one database: its user there, the user’s default schema and roles, and whether the
/// database lets in logins without a user (guest).
public struct SQLServerLoginMapping: Hashable, Sendable, Identifiable {
    public var database: String
    /// The login’s user in the database; nil when it has none.
    public var user: String?
    public var defaultSchema: String?
    /// The database roles the user is a member of (`public` aside).
    public var roles: [String]
    /// The guest user may connect, so the login gets in even without a user.
    public var guestEnabled: Bool

    public var id: String { database }

    public init(database: String, user: String? = nil, defaultSchema: String? = nil, roles: [String] = [], guestEnabled: Bool = false) {
        self.database = database
        self.user = user
        self.defaultSchema = defaultSchema
        self.roles = roles
        self.guestEnabled = guestEnabled
    }
}

// MARK: Reading and writing

/// Logins, server roles, credentials and login mappings: their queries, how their rows read, and the statements that
/// change them.
enum SQLServerLoginStatements {
    typealias Admin = SQLServerServerAdmin

    static func loginsQuery(server: SQLServerServerInfo) -> String {
        let roles = Admin.jsonNames("r.name", from: """
            sys.server_role_members AS rm JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id \
            WHERE rm.member_principal_id = sp.principal_id
            """)
        if server.isAzureSQLDatabase {
            return """
                SELECT sp.principal_id, sp.name, sp.type, CONVERT(varchar(172), sp.sid, 1) AS sid, CONVERT(int, sp.is_disabled) AS is_disabled,
                       \(Admin.utcText(local: "sp.create_date")) AS create_date, \(Admin.utcText(local: "sp.modify_date")) AS modify_date,
                       sp.default_database_name, sp.default_language_name, CONVERT(int, sl.is_policy_checked) AS is_policy_checked,
                       CONVERT(int, sl.is_expiration_checked) AS is_expiration_checked, \(roles) AS server_roles
                FROM sys.server_principals AS sp
                LEFT JOIN sys.sql_logins AS sl ON sl.principal_id = sp.principal_id
                WHERE sp.type IN ('S', 'E', 'X')
                ORDER BY sp.name
                """
        }
        return """
            SELECT sp.principal_id, sp.name, sp.type, CONVERT(varchar(172), sp.sid, 1) AS sid, CONVERT(int, sp.is_disabled) AS is_disabled,
                   \(Admin.utcText(local: "sp.create_date")) AS create_date, \(Admin.utcText(local: "sp.modify_date")) AS modify_date,
                   sp.default_database_name, sp.default_language_name, CONVERT(int, sl.is_policy_checked) AS is_policy_checked,
                   CONVERT(int, sl.is_expiration_checked) AS is_expiration_checked,
                   CASE WHEN sp.type = 'S' THEN CONVERT(int, LOGINPROPERTY(sp.name, 'IsLocked')) END AS is_locked,
                   CASE WHEN sp.type = 'S' THEN CONVERT(int, LOGINPROPERTY(sp.name, 'IsExpired')) END AS is_expired,
                   CASE WHEN sp.type = 'S' THEN CONVERT(int, LOGINPROPERTY(sp.name, 'IsMustChange')) END AS is_must_change,
                   CASE WHEN sp.type = 'S' THEN CONVERT(int, LOGINPROPERTY(sp.name, 'DaysUntilExpiration')) END AS days_until_expiration,
                   CASE WHEN sp.type = 'S' THEN \(Admin.utcText(local: "CONVERT(datetime, LOGINPROPERTY(sp.name, 'PasswordLastSetTime'))")) END AS password_last_set,
                   CASE WHEN sp.type = 'S' THEN CONVERT(int, LOGINPROPERTY(sp.name, 'BadPasswordCount')) END AS bad_password_count,
                   c.name AS credential_name, cert.name AS certificate_name, ak.name AS asymmetric_key_name,
                   (SELECT TOP (1) p.state FROM sys.server_permissions AS p
                     WHERE p.grantee_principal_id = sp.principal_id AND p.class = 100 AND p.type = 'COSQ') AS connect_state,
                   \(roles) AS server_roles
            FROM sys.server_principals AS sp
            LEFT JOIN sys.sql_logins AS sl ON sl.principal_id = sp.principal_id
            LEFT JOIN sys.credentials AS c ON c.credential_id = sp.credential_id
            LEFT JOIN master.sys.certificates AS cert ON sp.type = 'C' AND cert.sid = sp.sid
            LEFT JOIN master.sys.asymmetric_keys AS ak ON sp.type = 'K' AND ak.sid = sp.sid
            WHERE sp.type IN ('S', 'U', 'G', 'E', 'X', 'C', 'K')
            ORDER BY sp.name
            """
    }

    static func login(from row: Admin.Row) throws -> SQLServerLogin {
        let name = try row.required("name")
        let kind = SQLServerLoginKind(rawValue: row.trimmed("type") ?? "S") ?? .sqlLogin
        return SQLServerLogin(
            name: name, principalID: row.int("principal_id") ?? 0, kind: kind, sid: Admin.hex(row.text("sid")), isDisabled: row.flag("is_disabled"),
            created: row.date("create_date"), modified: row.date("modify_date"), defaultDatabase: row.text("default_database_name"),
            defaultLanguage: row.text("default_language_name"), checksPolicy: row.flag("is_policy_checked"), checksExpiration: row.flag("is_expiration_checked"),
            isLocked: row.flag("is_locked"), isExpired: row.flag("is_expired"), mustChangePassword: row.flag("is_must_change"),
            daysUntilExpiration: row.int("days_until_expiration"), passwordLastSet: row.date("password_last_set"),
            badPasswordCount: row.int("bad_password_count"), credential: row.text("credential_name"), certificate: row.text("certificate_name"),
            asymmetricKey: row.text("asymmetric_key_name"),
            connectPermission: row.trimmed("connect_state").flatMap(SQLServerPermissionState.init(rawValue:)), serverRoles: row.names("server_roles"))
    }

    // MARK: Checking a draft

    static func problems(_ draft: SQLServerLoginDraft, existing: SQLServerLogin?, server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { problems.append("Enter the login’s name.") }
        if name.count > 128 { problems.append("A login’s name can be at most 128 characters.") }
        let isNew = existing == nil
        let password = draft.password ?? ""
        switch draft.source {
        case .sqlLogin:
            if isNew && password.isEmpty { problems.append("Enter a password for the login.") }
            if password.count > 128 { problems.append("A password can be at most 128 characters.") }
            if let problem = passwordProblem(password) { problems.append(problem) }
            if let old = draft.oldPassword, let problem = passwordProblem(old, "The old password") { problems.append(problem) }
            if !server.isAzureSQLDatabase {
                if draft.checksExpiration && !draft.checksPolicy { problems.append("Password expiration needs the password policy checked too.") }
                if draft.mustChangePassword && !(draft.checksPolicy && draft.checksExpiration) {
                    problems.append("Asking for a new password at the next sign-in needs the password policy and expiration both checked.")
                }
                if draft.mustChangePassword && !(existing?.mustChangePassword ?? false) && password.isEmpty {
                    problems.append("To ask for a new password at the next sign-in, give the login a new password now.")
                }
            } else if draft.mustChangePassword && !(existing?.mustChangePassword ?? false) {
                problems.append("Azure SQL Database doesn’t ask logins for a new password at their next sign-in.")
            }
            if let sid = draft.sid, isNew, !sid.isEmpty, Admin.hex(sid) == nil || !sid.lowercased().hasPrefix("0x") {
                problems.append("Write the SID as 0x followed by hex digits.")
            }
        case .windows:
            if server.isAzureSQLDatabase { problems.append("Azure SQL Database has no Windows logins: make a SQL login or a Microsoft Entra one.") }
            if server.isManagedInstance { problems.append("Azure SQL Managed Instance has no Windows logins: make a SQL login or a Microsoft Entra one.") }
            if isNew && !name.contains("\\") { problems.append("Write a Windows login as DOMAIN\\name.") }
        case .entra(let objectID):
            if !server.engineEdition.isCloud && server.majorVersion < 16 {
                problems.append("Microsoft Entra logins need SQL Server 2022 or later, connected to Azure Arc.")
            }
            if let objectID, !objectID.isEmpty {
                if UUID(uuidString: objectID) == nil { problems.append("Write the object ID as a GUID: 6f9619ff-8b86-d011-b42d-00c04fc964ff.") }
                if !server.engineEdition.isCloud && server.majorVersion < 17 { problems.append("Naming a login’s object ID needs SQL Server 2025 or later.") }
            }
        case .certificate(let certificate), .asymmetricKey(let certificate):
            if server.isAzureSQLDatabase { problems.append("Azure SQL Database has no certificate or key logins.") }
            if isNew && certificate.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Choose the certificate or key the login comes from.") }
        }
        if !isNew, let existing, existing.kind == .sqlLogin, draft.oldPassword != nil, password.isEmpty {
            problems.append("Enter the new password as well as the old one.")
        }
        return problems
    }

    /// Why a password (or secret) can’t be sent, in a sentence naming it `subject`; nil when it can. SQL Server takes
    /// them only as quoted text, not as a variable, so text a literal can’t hold in one piece can’t be sent at all.
    static func passwordProblem(_ password: String, _ subject: String = "The password", takes what: String = "a password") -> String? {
        TSQLText.quotedOnlyProblem(password, subject, takes: what)
    }

    /// What’s wrong with a credential’s identity and secret, each in a sentence: SQL Server takes both only as quoted
    /// text.
    static func credentialProblems(identity: String, secret: String?) -> [String] {
        [passwordProblem(identity, "The identity", takes: "a credential’s identity"),
         secret.flatMap { passwordProblem($0, "The secret", takes: "a credential’s secret") }].compactMap { $0 }
    }

    // MARK: Statements

    static func create(_ draft: SQLServerLoginDraft, server: SQLServerServerInfo) -> SQLServerAdminChange {
        let name = Admin.quote(draft.name)
        let azure = server.isAzureSQLDatabase
        var batches: [String] = []
        var secrets: [String] = []
        var defaults = ["DEFAULT_DATABASE = " + Admin.quote(draft.defaultDatabase.isEmpty ? "master" : draft.defaultDatabase)]
        if let language = draft.defaultLanguage, !language.isEmpty { defaults.append("DEFAULT_LANGUAGE = " + Admin.quote(language)) }
        switch draft.source {
        case .sqlLogin:
            let password = Admin.literal(draft.password ?? "")
            secrets.append(password)
            var options = ["PASSWORD = " + password + (draft.mustChangePassword && !azure ? " MUST_CHANGE" : "")]
            if !azure {
                options += defaults
                options.append("CHECK_EXPIRATION = " + (draft.checksExpiration ? "ON" : "OFF"))
                options.append("CHECK_POLICY = " + (draft.checksPolicy ? "ON" : "OFF"))
                if let credential = draft.credential, !credential.isEmpty { options.append("CREDENTIAL = " + Admin.quote(credential)) }
            }
            if let sid = draft.sid.flatMap(Admin.hex) { options.append("SID = " + sid) }
            batches.append("CREATE LOGIN \(name) WITH " + options.joined(separator: ", "))
        case .windows:
            batches.append("CREATE LOGIN \(name) FROM WINDOWS WITH " + defaults.joined(separator: ", "))
        case .entra(let objectID):
            var options: [String] = []
            if let objectID, !objectID.isEmpty { options.append("OBJECT_ID = " + SQLServerScriptText.plainLiteral(objectID)) }
            if !azure { options += defaults }
            batches.append("CREATE LOGIN \(name) FROM EXTERNAL PROVIDER" + (options.isEmpty ? "" : " WITH " + options.joined(separator: ", ")))
        case .certificate(let certificate):
            batches.append("CREATE LOGIN \(name) FROM CERTIFICATE \(Admin.quote(certificate))")
        case .asymmetricKey(let key):
            batches.append("CREATE LOGIN \(name) FROM ASYMMETRIC KEY \(Admin.quote(key))")
        }
        for role in Admin.unique(draft.serverRoles) where role != "public" {
            batches.append("ALTER SERVER ROLE \(Admin.quote(role)) ADD MEMBER \(name)")
        }
        if !draft.isEnabled { batches.append("ALTER LOGIN \(name) DISABLE") }
        if !azure, draft.connectPermission == .deny { batches.append("DENY CONNECT SQL TO \(name)") }
        var notes: [String] = []
        if case .certificate = draft.source { notes.append("A login mapped to a certificate signs code; nobody can connect with it.") }
        if case .asymmetricKey = draft.source { notes.append("A login mapped to an asymmetric key signs code; nobody can connect with it.") }
        return SQLServerAdminChange(batches: batches, database: "master", notes: notes, secrets: secrets)
    }

    static func alter(_ login: SQLServerLogin, to draft: SQLServerLoginDraft, server: SQLServerServerInfo) -> SQLServerAdminChange {
        let azure = server.isAzureSQLDatabase
        var batches: [String] = []
        var secrets: [String] = []
        if draft.name != login.name {
            batches.append("ALTER LOGIN \(Admin.quote(login.name)) WITH NAME = \(Admin.quote(draft.name))")
        }
        let name = Admin.quote(draft.name)
        let isSQL = login.kind == .sqlLogin
        let password = draft.password ?? ""
        if isSQL && !azure {
            // Turning the checks on comes before a password that must change; turning them off, expiration first.
            if draft.checksPolicy != login.checksPolicy || draft.checksExpiration != login.checksExpiration {
                var options: [String] = []
                if draft.checksPolicy {
                    options.append("CHECK_POLICY = ON")
                    if draft.checksExpiration != login.checksExpiration || !login.checksPolicy {
                        options.append("CHECK_EXPIRATION = " + (draft.checksExpiration ? "ON" : "OFF"))
                    }
                } else {
                    if login.checksExpiration || draft.checksExpiration != login.checksExpiration { options.append("CHECK_EXPIRATION = OFF") }
                    options.append("CHECK_POLICY = OFF")
                }
                batches.append("ALTER LOGIN \(name) WITH " + options.joined(separator: ", "))
            }
        }
        if isSQL && !password.isEmpty {
            let literal = Admin.literal(password)
            secrets.append(literal)
            var statement = "ALTER LOGIN \(name) WITH PASSWORD = \(literal)"
            if let old = draft.oldPassword, !old.isEmpty {
                let oldLiteral = Admin.literal(old)
                secrets.append(oldLiteral)
                statement += " OLD_PASSWORD = \(oldLiteral)"
            }
            if !azure && draft.mustChangePassword { statement += " MUST_CHANGE" }
            if !azure && draft.unlocks { statement += " UNLOCK" }
            batches.append(statement)
        } else if isSQL && !azure && draft.unlocks && login.isLocked && draft.checksPolicy {
            // Without a new password, turning the policy off and on again clears the lockout (a draft that turns the
            // policy off has cleared it already).
            batches.append("ALTER LOGIN \(name) WITH CHECK_POLICY = OFF")
            batches.append("ALTER LOGIN \(name) WITH CHECK_POLICY = ON" + (draft.checksExpiration ? ", CHECK_EXPIRATION = ON" : ""))
        }
        if !azure {
            var defaults: [String] = []
            let database = draft.defaultDatabase.isEmpty ? "master" : draft.defaultDatabase
            // Scalar by scalar: a binary collation keeps apart two databases whose names differ only in how an accent is written.
            if !ScalarName.same(database, login.defaultDatabase ?? "master") { defaults.append("DEFAULT_DATABASE = " + Admin.quote(database)) }
            let language = draft.defaultLanguage.flatMap { $0.isEmpty ? nil : $0 }
            if language != login.defaultLanguage, let language { defaults.append("DEFAULT_LANGUAGE = " + Admin.quote(language)) }
            if !defaults.isEmpty { batches.append("ALTER LOGIN \(name) WITH " + defaults.joined(separator: ", ")) }
            let credential = draft.credential.flatMap { $0.isEmpty ? nil : $0 }
            if credential != login.credential {
                batches.append("ALTER LOGIN \(name) WITH " + (credential.map { "CREDENTIAL = " + Admin.quote($0) } ?? "NO CREDENTIAL"))
            }
        }
        if draft.isEnabled == login.isDisabled {
            batches.append("ALTER LOGIN \(name) " + (draft.isEnabled ? "ENABLE" : "DISABLE"))
        }
        if !azure, let permission = draft.connectPermission, permission != login.connectPermission {
            switch permission {
            case .grant: batches.append("GRANT CONNECT SQL TO \(name)")
            case .grantWithGrantOption: batches.append("GRANT CONNECT SQL TO \(name) WITH GRANT OPTION")
            case .deny: batches.append("DENY CONNECT SQL TO \(name)")
            }
        }
        let before = Admin.unique(login.serverRoles.filter { $0 != "public" })
        let after = Admin.unique(draft.serverRoles.filter { $0 != "public" })
        for role in before where !after.contains(role) {
            batches.append("ALTER SERVER ROLE \(Admin.quote(role)) DROP MEMBER \(name)")
        }
        for role in after where !before.contains(role) {
            batches.append("ALTER SERVER ROLE \(Admin.quote(role)) ADD MEMBER \(name)")
        }
        return SQLServerAdminChange(batches: batches, database: "master", secrets: secrets)
    }

    static func drop(_ name: String) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["DROP LOGIN \(Admin.quote(name))"], database: "master",
                             notes: ["The login’s users in databases aren’t dropped with it: they’re left without a login until they’re mapped again or dropped."])
    }

    // MARK: Server roles

    static let serverRolesQuery = """
        SELECT r.principal_id, r.name, CONVERT(int, r.is_fixed_role) AS is_fixed_role, o.name AS owner_name,
               \(Admin.jsonNames("m.name", from: """
                   sys.server_role_members AS rm JOIN sys.server_principals AS m ON m.principal_id = rm.member_principal_id \
                   WHERE rm.role_principal_id = r.principal_id
                   """)) AS members
        FROM sys.server_principals AS r
        LEFT JOIN sys.server_principals AS o ON o.principal_id = r.owning_principal_id
        WHERE r.type = 'R'
        ORDER BY r.is_fixed_role DESC, r.name
        """

    static func serverRole(from row: Admin.Row) throws -> SQLServerServerRole {
        let name = try row.required("name")
        return SQLServerServerRole(name: name, principalID: row.int("principal_id") ?? 0, isFixed: row.flag("is_fixed_role") || name == "public",
                                   owner: row.text("owner_name"), members: row.names("members"))
    }

    static func createServerRole(_ name: String, owner: String?, members: [String]) -> SQLServerAdminChange {
        let role = Admin.quote(name)
        var batches = ["CREATE SERVER ROLE \(role)" + (owner.flatMap { $0.isEmpty ? nil : " AUTHORIZATION " + Admin.quote($0) } ?? "")]
        for member in Admin.unique(members) { batches.append("ALTER SERVER ROLE \(role) ADD MEMBER \(Admin.quote(member))") }
        return SQLServerAdminChange(batches: batches, database: "master")
    }

    static func alterServerRole(_ role: SQLServerServerRole, name: String, owner: String?, members: [String]) -> SQLServerAdminChange {
        var batches: [String] = []
        if name != role.name { batches.append("ALTER SERVER ROLE \(Admin.quote(role.name)) WITH NAME = \(Admin.quote(name))") }
        let quoted = Admin.quote(name)
        if let owner, !owner.isEmpty, owner != role.owner { batches.append("ALTER AUTHORIZATION ON SERVER ROLE::\(quoted) TO \(Admin.quote(owner))") }
        batches += membershipChanges(of: quoted, from: role.members, to: members, statement: "ALTER SERVER ROLE")
        return SQLServerAdminChange(batches: batches, database: "master")
    }

    static func dropServerRole(_ role: SQLServerServerRole) -> SQLServerAdminChange {
        let quoted = Admin.quote(role.name)
        var batches = Admin.unique(role.members).map { "ALTER SERVER ROLE \(quoted) DROP MEMBER \(Admin.quote($0))" }
        batches.append("DROP SERVER ROLE \(quoted)")
        return SQLServerAdminChange(batches: batches, database: "master")
    }

    /// DROP MEMBER for members no longer there, then ADD MEMBER for new ones (`statement` is “ALTER ROLE” or “ALTER
    /// SERVER ROLE”).
    static func membershipChanges(of role: String, from old: [String], to new: [String], statement: String) -> [String] {
        let before = Admin.unique(old)
        let after = Admin.unique(new)
        return before.filter { !after.contains($0) }.map { "\(statement) \(role) DROP MEMBER \(Admin.quote($0))" }
            + after.filter { !before.contains($0) }.map { "\(statement) \(role) ADD MEMBER \(Admin.quote($0))" }
    }

    // MARK: Credentials

    static let credentialsQuery = """
        SELECT c.credential_id, c.name, c.credential_identity, \(Admin.utcText(local: "c.create_date")) AS create_date,
               \(Admin.utcText(local: "c.modify_date")) AS modify_date, p.name AS provider_name
        FROM sys.credentials AS c
        LEFT JOIN sys.cryptographic_providers AS p ON p.provider_id = c.target_id AND c.target_type = 'CRYPTOGRAPHIC PROVIDER'
        ORDER BY c.name
        """

    static let databaseScopedCredentialsQuery = """
        SELECT c.credential_id, c.name, c.credential_identity, \(Admin.utcText(local: "c.create_date")) AS create_date,
               \(Admin.utcText(local: "c.modify_date")) AS modify_date
        FROM sys.database_scoped_credentials AS c
        ORDER BY c.name
        """

    static func credential(from row: Admin.Row, databaseScoped: Bool) throws -> SQLServerCredential {
        SQLServerCredential(credentialID: row.int("credential_id") ?? 0, name: try row.required("name"), identity: row.string("credential_identity"),
                            created: row.date("create_date"), modified: row.date("modify_date"), provider: row.text("provider_name"),
                            isDatabaseScoped: databaseScoped)
    }

    static func createCredential(_ name: String, identity: String, secret: String?, database: String?) -> SQLServerAdminChange {
        let scope = database == nil ? "CREDENTIAL" : "DATABASE SCOPED CREDENTIAL"
        var statement = "CREATE \(scope) \(Admin.quote(name)) WITH IDENTITY = \(Admin.literal(identity))"
        var secrets: [String] = []
        if let secret, !secret.isEmpty {
            let literal = Admin.literal(secret)
            secrets.append(literal)
            statement += ", SECRET = \(literal)"
        }
        let notes = database == nil ? [] : ["A database scoped credential needs the database’s master key (CREATE MASTER KEY) first."]
        return SQLServerAdminChange(batches: [statement], database: database ?? "master", notes: notes, secrets: secrets)
    }

    static func alterCredential(_ name: String, identity: String, secret: String?, database: String?) -> SQLServerAdminChange {
        let scope = database == nil ? "CREDENTIAL" : "DATABASE SCOPED CREDENTIAL"
        var statement = "ALTER \(scope) \(Admin.quote(name)) WITH IDENTITY = \(Admin.literal(identity))"
        var secrets: [String] = []
        var notes: [String] = []
        if let secret, !secret.isEmpty {
            let literal = Admin.literal(secret)
            secrets.append(literal)
            statement += ", SECRET = \(literal)"
        } else {
            notes.append("Changing a credential without its secret clears the secret.")
        }
        return SQLServerAdminChange(batches: [statement], database: database ?? "master", notes: notes, secrets: secrets)
    }

    static func dropCredential(_ name: String, database: String?) -> SQLServerAdminChange {
        SQLServerAdminChange(batches: ["DROP \(database == nil ? "CREDENTIAL" : "DATABASE SCOPED CREDENTIAL") \(Admin.quote(name))"], database: database ?? "master")
    }

    // MARK: Login mappings

    /// The databases a login can be mapped into: online ones the caller may open.
    static let mappableDatabasesQuery = """
        SELECT name FROM sys.databases WHERE state = 0 AND HAS_DBACCESS(name) = 1 ORDER BY CASE WHEN database_id <= 4 THEN 0 ELSE 1 END, name
        """

    /// The login’s user in the database it runs in (found by SID, else by name), with its default schema and roles,
    /// and whether guest may connect there. One row even when the login has no user.
    static func mappingQuery(for login: SQLServerLogin) -> String {
        let match = login.sid.flatMap(Admin.hex).map { "dp.sid = \($0)" } ?? "dp.name = \(Admin.literal(login.name))"
        return """
            SELECT dp.name AS user_name, dp.default_schema_name,
                   \(Admin.jsonNames("r.name", from: """
                       sys.database_role_members AS rm JOIN sys.database_principals AS r ON r.principal_id = rm.role_principal_id \
                       WHERE rm.member_principal_id = dp.principal_id
                       """)) AS roles,
                   CASE WHEN EXISTS (SELECT 1 FROM sys.database_permissions AS gp
                                     WHERE gp.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'guest') AND gp.class = 0 AND gp.type = 'CO'
                                       AND gp.state IN ('G', 'W')) THEN 1 ELSE 0 END AS guest_enabled
            FROM (SELECT 1 AS one) AS o
            LEFT JOIN sys.database_principals AS dp ON \(match) AND dp.type IN ('S', 'U', 'G', 'E', 'X', 'C', 'K')
            """
    }

    static func mapping(from row: Admin.Row?, database: String) -> SQLServerLoginMapping {
        guard let row else { return SQLServerLoginMapping(database: database) }
        return SQLServerLoginMapping(database: database, user: row.text("user_name"), defaultSchema: row.text("default_schema_name"),
                                     roles: row.names("roles").filter { $0 != "public" }, guestEnabled: row.flag("guest_enabled"))
    }

    static func remap(login: String, from old: SQLServerLoginMapping, to new: SQLServerLoginMapping) -> SQLServerAdminChange {
        var batches: [String] = []
        var notes: [String] = []
        switch (old.user, new.user) {
        case (nil, let user?):
            var statement = "CREATE USER \(Admin.quote(user)) FOR LOGIN \(Admin.quote(login))"
            if let schema = new.defaultSchema, !schema.isEmpty { statement += " WITH DEFAULT_SCHEMA = \(Admin.quote(schema))" }
            batches.append(statement)
            for role in Admin.unique(new.roles) where role != "public" {
                batches.append("ALTER ROLE \(Admin.quote(role)) ADD MEMBER \(Admin.quote(user))")
            }
        case (let user?, nil):
            batches.append("DROP USER \(Admin.quote(user))")
            notes.append("Dropping the user fails while it owns a schema; give its schemas to another user first.")
        case (let oldUser?, let newUser?):
            var options: [String] = []
            if newUser != oldUser { options.append("NAME = \(Admin.quote(newUser))") }
            let schema = new.defaultSchema.flatMap { $0.isEmpty ? nil : $0 }
            if schema != old.defaultSchema, let schema { options.append("DEFAULT_SCHEMA = \(Admin.quote(schema))") }
            if !options.isEmpty { batches.append("ALTER USER \(Admin.quote(oldUser)) WITH " + options.joined(separator: ", ")) }
            for role in Admin.unique(old.roles) where !new.roles.contains(role) && role != "public" {
                batches.append("ALTER ROLE \(Admin.quote(role)) DROP MEMBER \(Admin.quote(newUser))")
            }
            for role in Admin.unique(new.roles) where !old.roles.contains(role) && role != "public" {
                batches.append("ALTER ROLE \(Admin.quote(role)) ADD MEMBER \(Admin.quote(newUser))")
            }
        case (nil, nil):
            break
        }
        return SQLServerAdminChange(batches: batches, database: new.database, notes: notes)
    }
}
