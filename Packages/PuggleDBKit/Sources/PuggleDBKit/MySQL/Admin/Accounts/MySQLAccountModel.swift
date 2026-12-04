import Foundation

// MARK: Account names

/// An account as MySQL names it: a user name and the host it may connect from, `'jane'@'%'`. Roles are accounts too,
/// usually with the host `%`.
public struct MySQLAccountName: Hashable, Sendable, Codable, Comparable, Identifiable, CustomStringConvertible {
    public var user: String
    /// Where the account may connect from: `%` for anywhere, `localhost`, an address, a pattern (`10.0.%`) or an address
    /// with a netmask.
    public var host: String

    public init(user: String, host: String = "%") {
        self.user = user
        self.host = host
    }

    /// The name as statements write it, each part in backticks: `` `jane`@`%` ``. Backticks quote account names
    /// whatever `sql_mode` says.
    public var sqlName: String { MySQLServerAdmin.quote(user) + "@" + MySQLServerAdmin.quote(host) }

    /// `jane@%`: how lists show it.
    public var description: String { user + "@" + host }

    /// The name as a statement on this server writes it: `sqlName`, except that MariaDB names a role (an account without
    /// a host) by its name alone, `` `editors` ``.
    public func sqlName(on server: MySQLServerInfo) -> String {
        server.isMariaDB && host.isEmpty ? MySQLServerAdmin.quote(user) : sqlName
    }

    /// How a list on this server shows it: `description`, except that MariaDB’s roles show by their name alone.
    public func description(on server: MySQLServerInfo) -> String {
        server.isMariaDB && host.isEmpty ? user : description
    }

    /// Unique even when a user name holds an `@`, and for names that look alike but are written with other characters
    /// (`é`, or `e` and a combining accent), which Swift’s strings take for the same: a name outside ASCII has its
    /// characters’ code points after it.
    public var id: String {
        let name = sqlName
        guard !name.unicodeScalars.allSatisfy(\.isASCII) else { return name }
        return name + " " + name.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: ".")
    }

    /// The same user name and host, character for character: MySQL compares account names by their bytes, so `café`
    /// written with `é` and with `e` and a combining accent are two accounts, which Swift’s strings would take for one.
    public static func == (lhs: MySQLAccountName, rhs: MySQLAccountName) -> Bool {
        lhs.user.utf8.elementsEqual(rhs.user.utf8) && lhs.host.utf8.elementsEqual(rhs.host.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(user.utf8))
        hasher.combine(Array(host.utf8))
    }

    /// Reads an account name as people and statements write it: `` `jane`@`%` ``, `'jane'@'localhost'`, `"jane"@"%"`,
    /// `jane@10.0.%`, or `jane` alone (any host). Nil for an empty user name or unbalanced quotes.
    public init?(parsing text: String) {
        var scanner = MySQLGrantScanner(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let name = scanner.accountName(), scanner.isAtEnd else { return nil }
        self = name
    }

    /// The account `CURRENT_USER()` names, `jane@%`: its host follows the last `@`. Nil for text without one.
    public init?(currentUser text: String) {
        let scalars = text.unicodeScalars
        guard let at = scalars.lastIndex(of: "@") else { return nil }
        self.init(user: String(scalars[..<at]), host: String(scalars[scalars.index(after: at)...]))
    }

    /// By user name, then host, as people read names (without regard to case, numbers by value); names that read alike,
    /// by their bytes.
    public static func < (lhs: MySQLAccountName, rhs: MySQLAccountName) -> Bool {
        let users = lhs.user.localizedStandardCompare(rhs.user)
        if users != .orderedSame { return users == .orderedAscending }
        let hosts = lhs.host.localizedStandardCompare(rhs.host)
        if hosts != .orderedSame { return hosts == .orderedAscending }
        if !lhs.user.utf8.elementsEqual(rhs.user.utf8) { return lhs.user.utf8.lexicographicallyPrecedes(rhs.user.utf8) }
        return lhs.host.utf8.lexicographicallyPrecedes(rhs.host.utf8)
    }
}

/// A role granted to an account, with or without the right to grant it to others (WITH ADMIN OPTION).
public struct MySQLRoleGrant: Hashable, Sendable, Codable, Identifiable {
    public var role: MySQLAccountName
    public var withAdminOption: Bool

    public init(role: MySQLAccountName, withAdminOption: Bool = false) {
        self.role = role
        self.withAdminOption = withAdminOption
    }

    public var id: String { role.id }
}

// MARK: Signing in

/// How an account proves who it is: the authentication plug-in `mysql.user.plugin` names.
public enum MySQLAuthenticationPlugin: Hashable, Sendable, Codable {
    /// `caching_sha2_password`: MySQL 8’s default, and Aurora MySQL 8.4’s.
    case cachingSHA2
    /// `mysql_native_password`: Aurora MySQL 3’s default, and its master user’s; still on in Aurora MySQL 8.4.
    case native
    /// `sha256_password`, which MySQL deprecates.
    case sha256
    /// `AWSAuthenticationPlugin`: an Amazon Aurora user who signs in with an IAM token.
    case awsIAM
    /// `auth_socket`: an operating-system user on the server’s machine.
    case socket
    /// `ed25519`: MariaDB’s Ed25519 signatures of a password.
    case ed25519
    /// `parsec`: MariaDB’s salted password authentication (MariaDB 11.6 and later).
    case parsec
    /// Any other plug-in, by name.
    case other(String)

    /// The plug-in a `mysql.user.plugin` value names.
    public init(pluginName: String) {
        switch pluginName {
        case "caching_sha2_password": self = .cachingSHA2
        case "mysql_native_password": self = .native
        case "sha256_password": self = .sha256
        case "AWSAuthenticationPlugin": self = .awsIAM
        case "auth_socket": self = .socket
        case "ed25519": self = .ed25519
        case "parsec": self = .parsec
        default: self = .other(pluginName)
        }
    }

    /// The name statements and `mysql.user` use: “caching_sha2_password”, “AWSAuthenticationPlugin”.
    public var pluginName: String {
        switch self {
        case .cachingSHA2: "caching_sha2_password"
        case .native: "mysql_native_password"
        case .sha256: "sha256_password"
        case .awsIAM: "AWSAuthenticationPlugin"
        case .socket: "auth_socket"
        case .ed25519: "ed25519"
        case .parsec: "parsec"
        case .other(let name): name
        }
    }

    /// What a list shows: “Caching SHA-2 password”, “IAM database authentication”.
    public var displayName: String {
        switch self {
        case .cachingSHA2: "Caching SHA-2 password"
        case .native: "Native password"
        case .sha256: "SHA-256 password"
        case .awsIAM: "IAM database authentication"
        case .socket: "Operating-system user (socket)"
        case .ed25519: "Ed25519 password"
        case .parsec: "PARSEC password"
        case .other(let name): name
        }
    }

    /// Whether the account signs in with a password that `IDENTIFIED BY` sets.
    public var usesPassword: Bool {
        switch self {
        case .cachingSHA2, .native, .sha256, .ed25519, .parsec: true
        case .awsIAM, .socket, .other: false
        }
    }
}

/// When an account’s password expires.
public enum MySQLPasswordLifetime: Hashable, Sendable, Codable {
    /// As the server’s `default_password_lifetime` says (`PASSWORD EXPIRE DEFAULT`).
    case serverDefault
    /// Never (`PASSWORD EXPIRE NEVER`).
    case never
    /// So many days after it was set (`PASSWORD EXPIRE INTERVAL n DAY`).
    case days(Int)
}

/// Whether changing the account’s own password needs the current one (`PASSWORD REQUIRE CURRENT`).
public enum MySQLPasswordRequireCurrent: String, Hashable, Sendable, Codable, CaseIterable {
    /// As the server’s `password_require_current` says.
    case serverDefault
    case required
    case optional
}

/// How long an account stays locked after too many failed sign-ins (`PASSWORD_LOCK_TIME`).
public enum MySQLPasswordLockTime: Hashable, Sendable, Codable {
    /// So many days; 0 turns the lock off.
    case days(Int)
    /// Until an administrator unlocks it (`UNBOUNDED`).
    case unbounded
}

/// An account’s password rules: expiry, history, reuse, whether changing it needs the current one, and locking after
/// failed sign-ins (MySQL 8.0.19 and later).
public struct MySQLPasswordOptions: Hashable, Sendable, Codable {
    public var lifetime: MySQLPasswordLifetime
    /// How many recent passwords can’t be used again; nil follows the server’s `password_history`.
    public var history: Int?
    /// How many days must pass before a password can be used again; nil follows the server’s
    /// `password_reuse_interval`.
    public var reuseIntervalDays: Int?
    public var requiresCurrent: MySQLPasswordRequireCurrent
    /// Failed sign-ins in a row that lock the account for `lockTime`; 0 turns locking off.
    public var failedLoginAttempts: Int
    public var lockTime: MySQLPasswordLockTime

    public init(lifetime: MySQLPasswordLifetime = .serverDefault, history: Int? = nil, reuseIntervalDays: Int? = nil,
                requiresCurrent: MySQLPasswordRequireCurrent = .serverDefault, failedLoginAttempts: Int = 0, lockTime: MySQLPasswordLockTime = .days(0)) {
        self.lifetime = lifetime
        self.history = history
        self.reuseIntervalDays = reuseIntervalDays
        self.requiresCurrent = requiresCurrent
        self.failedLoginAttempts = failedLoginAttempts
        self.lockTime = lockTime
    }

    /// Whether failed sign-ins lock the account: both a number of attempts and a lock time are set.
    public var locksAfterFailedSignIns: Bool {
        failedLoginAttempts > 0 && lockTime != .days(0)
    }
}

/// How much an account may do in an hour, and how many connections it may hold at once. 0 means no limit (for
/// `userConnections`, the server’s `max_user_connections`).
public struct MySQLResourceLimits: Hashable, Sendable, Codable {
    public var queriesPerHour: Int
    public var updatesPerHour: Int
    public var connectionsPerHour: Int
    public var userConnections: Int
    /// MariaDB’s `MAX_STATEMENT_TIME`: seconds any one statement may run before the server stops it; 0 for no limit (and
    /// always on MySQL, which has no such limit).
    public var statementSeconds: Double

    public init(queriesPerHour: Int = 0, updatesPerHour: Int = 0, connectionsPerHour: Int = 0, userConnections: Int = 0, statementSeconds: Double = 0) {
        self.queriesPerHour = queriesPerHour
        self.updatesPerHour = updatesPerHour
        self.connectionsPerHour = connectionsPerHour
        self.userConnections = userConnections
        self.statementSeconds = statementSeconds
    }

    /// Whether every limit is 0.
    public var isUnlimited: Bool {
        queriesPerHour == 0 && updatesPerHour == 0 && connectionsPerHour == 0 && userConnections == 0 && statementSeconds == 0
    }
}

/// What an account’s connections must use: nothing in particular, TLS, a client certificate, or one with a given
/// issuer, subject or cipher (`REQUIRE …`).
public enum MySQLTLSRequirement: Hashable, Sendable, Codable {
    case none
    /// TLS (`REQUIRE SSL`).
    case ssl
    /// TLS with a valid client certificate (`REQUIRE X509`).
    case x509
    /// TLS with a client certificate from this issuer, with this subject, or this cipher, as far as each is given.
    case specified(issuer: String?, subject: String?, cipher: String?)

    /// What a list shows: “None”, “TLS”, “Client certificate”.
    public var displayName: String {
        switch self {
        case .none: "None"
        case .ssl: "TLS"
        case .x509: "Client certificate"
        case .specified: "Specific certificate or cipher"
        }
    }
}

/// An account that belongs to the server or the platform rather than to the people using it.
public enum MySQLAccountReservation: String, Hashable, Sendable, Codable {
    /// One of MySQL’s own accounts (`mysql.sys`, `mysql.session`, `mysql.infoschema`), which the server uses itself.
    case mysql
    /// One of Amazon Aurora’s own accounts and roles (`rdsadmin`, `rds_superuser_role`, `AWS_LOAD_S3_ACCESS`…).
    case aurora
    /// One of Amazon RDS’s own accounts and roles on Amazon RDS for MySQL (`rdsadmin`, `rds_superuser_role`…).
    case amazonRDS
    /// MariaDB’s own account (`mariadb.sys`, which owns the `mysql.user` view).
    case mariaDB

    /// Why it can’t be changed, as a sentence that names the account.
    public func explanation(for name: MySQLAccountName) -> String {
        switch self {
        case .mysql: "\(name.user) is one of MySQL’s own accounts, which the server uses itself; leave it as it is."
        case .aurora: "\(name.user) belongs to Amazon Aurora, which doesn’t let anyone change it."
        case .amazonRDS: "\(name.user) belongs to Amazon RDS, which doesn’t let anyone change it."
        case .mariaDB: "\(name.user) is one of MariaDB’s own accounts, which the server uses itself; leave it as it is."
        }
    }
}

// MARK: Accounts

/// A user or role, with how it signs in, its password rules, limits, TLS requirement, roles and status: a row of the
/// Accounts list. Nothing here holds a password or its hash.
public struct MySQLAccount: Hashable, Sendable, Identifiable {
    public var name: MySQLAccountName
    /// Made with CREATE ROLE (locked, its password expired and empty), or granted to another account as a role.
    public var isRole: Bool
    public var plugin: MySQLAuthenticationPlugin
    /// Whether it has a password (or other authentication string) set. IAM users and roles don’t.
    public var hasPassword: Bool
    /// Whether it also has a second password kept from a change with RETAIN CURRENT PASSWORD (MySQL 8.0.14 and later).
    public var hasSecondaryPassword: Bool
    /// Locked with ACCOUNT LOCK: no one can sign in as it.
    public var isLocked: Bool
    /// Its password expired: the next sign-in may only change it.
    public var isPasswordExpired: Bool
    public var passwordLastChanged: Date?
    public var passwordOptions: MySQLPasswordOptions
    public var limits: MySQLResourceLimits
    public var tls: MySQLTLSRequirement
    /// The account’s comment (MySQL 8.0.21 and later); nil when it has none.
    public var comment: String?
    /// The account’s other attributes as JSON text (`ATTRIBUTE '…'`); nil when it has none.
    public var attributes: String?
    /// The roles granted to it.
    public var roles: [MySQLRoleGrant]
    /// The roles turned on when it signs in (`SET DEFAULT ROLE`).
    public var defaultRoles: [MySQLAccountName]
    /// The accounts it’s granted to, when it’s used as a role.
    public var members: [MySQLAccountName]
    /// Whether the server or the platform owns it; nil for accounts people made.
    public var reservation: MySQLAccountReservation?
    /// The privileges it has on the whole server but not in some databases, by database; empty when there are none, and
    /// before MySQL 8.0.16.
    public var partialRevokes: [MySQLPartialRevoke]

    public var id: String { name.id }

    public init(name: MySQLAccountName, isRole: Bool = false, plugin: MySQLAuthenticationPlugin = .cachingSHA2, hasPassword: Bool = true,
                hasSecondaryPassword: Bool = false, isLocked: Bool = false, isPasswordExpired: Bool = false, passwordLastChanged: Date? = nil,
                passwordOptions: MySQLPasswordOptions = MySQLPasswordOptions(), limits: MySQLResourceLimits = MySQLResourceLimits(),
                tls: MySQLTLSRequirement = .none, comment: String? = nil, attributes: String? = nil, roles: [MySQLRoleGrant] = [],
                defaultRoles: [MySQLAccountName] = [], members: [MySQLAccountName] = [], reservation: MySQLAccountReservation? = nil,
                partialRevokes: [MySQLPartialRevoke] = []) {
        self.name = name
        self.isRole = isRole
        self.plugin = plugin
        self.hasPassword = hasPassword
        self.hasSecondaryPassword = hasSecondaryPassword
        self.isLocked = isLocked
        self.isPasswordExpired = isPasswordExpired
        self.passwordLastChanged = passwordLastChanged
        self.passwordOptions = passwordOptions
        self.limits = limits
        self.tls = tls
        self.comment = comment
        self.attributes = attributes
        self.roles = roles
        self.defaultRoles = defaultRoles
        self.members = members
        self.reservation = reservation
        self.partialRevokes = partialRevokes
    }

    /// Whether the server or the platform owns it, so PuggleDB offers no changes to it.
    public var isReserved: Bool { reservation != nil }

    /// An Amazon Aurora user who signs in with an IAM token.
    public var usesIAM: Bool { plugin == .awsIAM }
}

/// The server’s account-wide settings, which accounts follow unless they set their own: password expiry, history and
/// reuse, roles every account has, the default plug-in, and how database names in grants are read.
public struct MySQLAccountSettings: Hashable, Sendable {
    /// `default_password_lifetime` in days; 0 means passwords don’t expire.
    public var defaultPasswordLifetime: Int
    /// `password_history`.
    public var passwordHistory: Int
    /// `password_reuse_interval` in days.
    public var passwordReuseInterval: Int
    /// `password_require_current`.
    public var passwordRequireCurrent: Bool
    /// `mandatory_roles`, as the server writes the list; empty for none.
    public var mandatoryRoles: String
    /// `activate_all_roles_on_login`: every granted role is on at sign-in, not only the default roles.
    public var activatesAllRolesOnLogin: Bool
    /// The plug-in new accounts get: `default_authentication_plugin` (MySQL 8.0 and Aurora MySQL 3), or the first
    /// factor of `authentication_policy` (8.4).
    public var defaultPlugin: MySQLAuthenticationPlugin
    /// `partial_revokes`: database names in grants are taken literally, and a global privilege can be taken back for
    /// one database. Off, `_` and `%` in a database-level grant’s name are wildcards.
    public var partialRevokes: Bool
    /// Whether the password validation component checks new passwords (`validate_password.policy` exists).
    public var validatesPasswords: Bool
    /// `validate_password.length`, when passwords are validated.
    public var minimumPasswordLength: Int?
    /// What the server asks of new passwords, when they’re validated.
    public var passwordPolicy: MySQLPasswordPolicy?
    /// The authentication plug-ins the server has active (`information_schema.PLUGINS`), by name: on MySQL 8.4
    /// `mysql_native_password` is there only when it was turned on, and from 9.0 never. Nil when they weren’t read.
    public var activePlugins: Set<String>?
    /// MariaDB’s `max_password_errors`: wrong passwords in a row before an account can’t sign in until FLUSH PRIVILEGES or
    /// a restart; nil for no limit, and on MySQL.
    public var maxPasswordErrors: Int?

    public init(defaultPasswordLifetime: Int = 0, passwordHistory: Int = 0, passwordReuseInterval: Int = 0, passwordRequireCurrent: Bool = false,
                mandatoryRoles: String = "", activatesAllRolesOnLogin: Bool = false, defaultPlugin: MySQLAuthenticationPlugin = .cachingSHA2,
                partialRevokes: Bool = false, validatesPasswords: Bool = false, minimumPasswordLength: Int? = nil,
                passwordPolicy: MySQLPasswordPolicy? = nil, activePlugins: Set<String>? = nil, maxPasswordErrors: Int? = nil) {
        self.defaultPasswordLifetime = defaultPasswordLifetime
        self.passwordHistory = passwordHistory
        self.passwordReuseInterval = passwordReuseInterval
        self.passwordRequireCurrent = passwordRequireCurrent
        self.mandatoryRoles = mandatoryRoles
        self.activatesAllRolesOnLogin = activatesAllRolesOnLogin
        self.defaultPlugin = defaultPlugin
        self.partialRevokes = partialRevokes
        self.validatesPasswords = validatesPasswords
        self.minimumPasswordLength = minimumPasswordLength
        self.passwordPolicy = passwordPolicy
        self.activePlugins = activePlugins
        self.maxPasswordErrors = maxPasswordErrors
    }
}

/// A user or role as the account sheet edits it: made new (`MySQLAccounts.create`) or changed from what the server has
/// (`MySQLAccounts.alter`). Privileges are edited on their own (`MySQLAccounts.grantChanges`).
public struct MySQLAccountDraft: Hashable, Sendable {
    /// A user (CREATE USER) or a role (CREATE ROLE).
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case user
        case role
    }

    /// How the account signs in.
    public enum Authentication: Hashable, Sendable {
        /// With a password, checked by this plug-in (`caching_sha2_password` or `mysql_native_password`).
        case password(MySQLAuthenticationPlugin)
        /// With an IAM token, on Amazon Aurora: `IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'`.
        case awsIAM
        /// Without a password of its own: a role, or an account that keeps whatever it has.
        case none
    }

    public var kind: Kind
    public var name: MySQLAccountName
    public var authentication: Authentication
    /// A new account’s password, or a new password for an existing one; nil or empty keeps the password.
    public var password: String?
    /// The current password, for an account changing its own password when it must give it (`REPLACE '…'`).
    public var currentPassword: String?
    /// Keeps the current password as a second one while applications move to the new one (`RETAIN CURRENT
    /// PASSWORD`, MySQL 8.0.14 and later).
    public var retainsCurrentPassword: Bool
    /// Throws away the second password kept by an earlier change (`DISCARD OLD PASSWORD`).
    public var discardsOldPassword: Bool
    /// Marks the password expired now, so the next sign-in must change it (`PASSWORD EXPIRE`).
    public var expiresPasswordNow: Bool
    public var passwordOptions: MySQLPasswordOptions
    public var limits: MySQLResourceLimits
    public var tls: MySQLTLSRequirement
    public var isLocked: Bool
    /// Nil or empty for no comment.
    public var comment: String?
    /// The roles granted to it.
    public var roles: [MySQLRoleGrant]
    /// The roles turned on when it signs in; each must be among `roles`.
    public var defaultRoles: [MySQLAccountName]

    public init(kind: Kind = .user, name: MySQLAccountName, authentication: Authentication = .password(.cachingSHA2), password: String? = nil,
                currentPassword: String? = nil, retainsCurrentPassword: Bool = false, discardsOldPassword: Bool = false, expiresPasswordNow: Bool = false,
                passwordOptions: MySQLPasswordOptions = MySQLPasswordOptions(), limits: MySQLResourceLimits = MySQLResourceLimits(),
                tls: MySQLTLSRequirement = .none, isLocked: Bool = false, comment: String? = nil, roles: [MySQLRoleGrant] = [],
                defaultRoles: [MySQLAccountName] = []) {
        self.kind = kind
        self.name = name
        self.authentication = authentication
        self.password = password
        self.currentPassword = currentPassword
        self.retainsCurrentPassword = retainsCurrentPassword
        self.discardsOldPassword = discardsOldPassword
        self.expiresPasswordNow = expiresPasswordNow
        self.passwordOptions = passwordOptions
        self.limits = limits
        self.tls = tls
        self.isLocked = isLocked
        self.comment = comment
        self.roles = roles
        self.defaultRoles = defaultRoles
    }

    /// A draft of an existing account, for its sheet: everything as the server has it, without a new password.
    public init(_ account: MySQLAccount) {
        let authentication: Authentication
        if account.isRole {
            authentication = .none
        } else if account.plugin == .awsIAM {
            authentication = .awsIAM
        } else if account.plugin.usesPassword {
            authentication = .password(account.plugin)
        } else {
            authentication = .none
        }
        self.init(kind: account.isRole ? .role : .user, name: account.name, authentication: authentication, passwordOptions: account.passwordOptions,
                  limits: account.limits, tls: account.tls, isLocked: account.isLocked, comment: account.comment, roles: account.roles,
                  defaultRoles: account.defaultRoles)
    }

    /// Has what wasn’t changed from `old` follow the account as the server has it now, so that the changes from there undo
    /// nothing that changed meanwhile: after part of a change was applied, or another program changed the account.
    public mutating func follow(_ account: MySQLAccount, from old: MySQLAccount) {
        let before = MySQLAccountDraft(old), now = MySQLAccountDraft(account)
        func following<Value: Equatable>(_ value: Value, _ path: KeyPath<MySQLAccountDraft, Value>) -> Value {
            value == before[keyPath: path] ? now[keyPath: path] : value
        }
        name = following(name, \.name)
        authentication = following(authentication, \.authentication)
        passwordOptions.lifetime = following(passwordOptions.lifetime, \.passwordOptions.lifetime)
        passwordOptions.history = following(passwordOptions.history, \.passwordOptions.history)
        passwordOptions.reuseIntervalDays = following(passwordOptions.reuseIntervalDays, \.passwordOptions.reuseIntervalDays)
        passwordOptions.requiresCurrent = following(passwordOptions.requiresCurrent, \.passwordOptions.requiresCurrent)
        passwordOptions.failedLoginAttempts = following(passwordOptions.failedLoginAttempts, \.passwordOptions.failedLoginAttempts)
        passwordOptions.lockTime = following(passwordOptions.lockTime, \.passwordOptions.lockTime)
        limits.queriesPerHour = following(limits.queriesPerHour, \.limits.queriesPerHour)
        limits.updatesPerHour = following(limits.updatesPerHour, \.limits.updatesPerHour)
        limits.connectionsPerHour = following(limits.connectionsPerHour, \.limits.connectionsPerHour)
        limits.userConnections = following(limits.userConnections, \.limits.userConnections)
        limits.statementSeconds = following(limits.statementSeconds, \.limits.statementSeconds)
        tls = following(tls, \.tls)
        isLocked = following(isLocked, \.isLocked)
        comment = following(comment, \.comment)
        let given = now.roles.filter { grant in !(before.roles + roles).contains { $0.role == grant.role } }
        roles = roles.compactMap { grant in before.roles.contains(grant) ? now.roles.first { $0.role == grant.role } : grant } + given
        let madeDefault = now.defaultRoles.filter { role in !(before.defaultRoles + defaultRoles).contains(role) && roles.contains { $0.role == role } }
        defaultRoles = defaultRoles.filter { !before.defaultRoles.contains($0) || now.defaultRoles.contains($0) } + madeDefault
    }
}

// MARK: Privileges

/// Where a privilege applies, as GRANT’s ON clause names it: the whole server, a database (whose name may be a pattern),
/// a table, a table’s column, or a routine.
public enum MySQLPrivilegeLevel: Hashable, Sendable, Codable {
    /// `ON *.*`: every database, and the server’s own privileges (PROCESS, the dynamic ones).
    case global
    /// `ON db.*`, with the database name as MySQL keeps it. Unless `partial_revokes` is on, an unescaped `_` or `%`
    /// in it is a wildcard and `\_`, `\%` stand for themselves; `database(exactly:partialRevokes:)` writes a name that
    /// means one database.
    case database(String)
    /// `ON db.table`.
    case table(database: String, table: String)
    /// One column of a table: `SELECT (column) ON db.table`.
    case column(database: String, table: String, column: String)
    /// `ON PROCEDURE db.name`.
    case procedure(database: String, name: String)
    /// `ON FUNCTION db.name`.
    case function(database: String, name: String)

    /// The kinds of level, for the privilege lists each offers.
    public enum Kind: String, Hashable, Sendable, Codable, CaseIterable {
        case global
        case database
        case table
        case column
        case routine
    }

    public var kind: Kind {
        switch self {
        case .global: .global
        case .database: .database
        case .table: .table
        case .column: .column
        case .procedure, .function: .routine
        }
    }

    /// A database level that means exactly the database named, whatever characters its name has: `_`, `%` and `\`
    /// escaped with a backslash unless `partial_revokes` is on (then names are taken literally).
    public static func database(exactly name: String, partialRevokes: Bool) -> MySQLPrivilegeLevel {
        .database(partialRevokes ? name : MySQLQuoting.escapedForLike(name, escape: "\\"))
    }

    /// The database it’s in, as people read the name (escapes taken out of a database pattern); nil for the global
    /// level.
    public var database: String? {
        switch self {
        case .global: nil
        case .database(let pattern): Self.unescaped(pattern)
        case .table(let database, _), .column(let database, _, _), .procedure(let database, _), .function(let database, _): database
        }
    }

    /// Whether a database level’s name holds a wildcard (`_` or `%` not escaped), so it covers more than one
    /// database; only when `partial_revokes` is off do they act as wildcards.
    public var isPattern: Bool {
        guard case .database(let pattern) = self else { return false }
        var escaping = false
        for scalar in pattern.unicodeScalars {
            if escaping {
                escaping = false
            } else if scalar == "\\" {
                escaping = true
            } else if scalar == "_" || scalar == "%" {
                return true
            }
        }
        return false
    }

    /// What a list shows: “Server”, “shop”, “shop.orders”, “shop.orders (total)”, “shop.refresh_totals()”.
    public var displayName: String {
        switch self {
        case .global: "Server"
        case .database(let pattern): Self.unescaped(pattern)
        case .table(let database, let table): database + "." + table
        case .column(let database, let table, let column): database + "." + table + " (" + column + ")"
        case .procedure(let database, let name), .function(let database, let name): database + "." + name + "()"
        }
    }

    /// The ON clause’s target: `*.*`, `` `shop`.* ``, `` `shop`.`orders` `` (a column’s table), `` PROCEDURE
    /// `shop`.`p` ``.
    var onTarget: String {
        switch self {
        case .global: "*.*"
        case .database(let pattern): MySQLServerAdmin.quote(pattern) + ".*"
        case .table(let database, let table), .column(let database, let table, _): MySQLServerAdmin.quote(database: database, name: table)
        case .procedure(let database, let name): "PROCEDURE " + MySQLServerAdmin.quote(database: database, name: name)
        case .function(let database, let name): "FUNCTION " + MySQLServerAdmin.quote(database: database, name: name)
        }
    }

    /// A database pattern with its escapes taken out: `my\_db` → `my_db`.
    private static func unescaped(_ pattern: String) -> String {
        var result = String.UnicodeScalarView()
        var escaping = false
        for scalar in pattern.unicodeScalars {
            if escaping {
                result.append(scalar)
                escaping = false
            } else if scalar == "\\" {
                escaping = true
            } else {
                result.append(scalar)
            }
        }
        if escaping { result.append("\\") }
        return String(result)
    }
}

/// Privileges an account has at one level, as GRANT writes them: `GRANT SELECT, INSERT ON shop.* TO …`, with or without
/// the right to grant them on (WITH GRANT OPTION).
///
/// The grant option belongs to a level for MySQL’s static privileges (one flag for the database, table or routine), and
/// to each privilege for the dynamic ones (`BACKUP_ADMIN`, `CONNECTION_ADMIN`…), so the global level can have two grants:
/// the dynamic privileges with the option and those without. A column’s privileges share their table’s grant option,
/// which the table’s grant carries (with no privileges of its own when only the option was granted there).
public struct MySQLGrant: Hashable, Sendable, Identifiable {
    public var grantee: MySQLAccountName
    public var level: MySQLPrivilegeLevel
    /// Privilege names in GRANT’s words, upper case: “SELECT”, “ALTER ROUTINE”, “SHOW DATABASES”, “BACKUP_ADMIN”.
    public var privileges: [String]
    public var withGrantOption: Bool
    /// Who granted it, for table and routine privileges, which keep it (“admin@%”); nil otherwise.
    public var grantor: String?

    public init(grantee: MySQLAccountName, level: MySQLPrivilegeLevel, privileges: [String], withGrantOption: Bool = false, grantor: String? = nil) {
        self.grantee = grantee
        self.level = level
        self.privileges = privileges
        self.withGrantOption = withGrantOption
        self.grantor = grantor
    }

    /// The grantee, level and grant option: one row of the grid.
    public var id: String {
        "\(grantee.id)/\(level.onTarget)/\(level.kind.rawValue)/\(level.displayName)/\(withGrantOption)/\(privileges.first.map(MySQLPrivileges.isDynamic) == true)"
    }
}

/// A partial revoke: privileges an account has on the whole server, taken back in one database (`REVOKE INSERT ON mysql.*
/// FROM …`), which MySQL 8.0.16 and later allow while `partial_revokes` is on. MySQL keeps them as restrictions in the
/// account’s attributes in `mysql.user`, and SHOW GRANTS writes each database’s as a REVOKE statement.
public struct MySQLPartialRevoke: Hashable, Sendable, Identifiable {
    /// The account whose privileges are taken back.
    public var account: MySQLAccountName
    /// The database, as MySQL keeps its name: `_`, `%` and `\` in it stand for themselves.
    public var database: String
    /// The privileges it doesn’t have there, in GRANT’s words and MySQL’s order.
    public var privileges: [String]

    public init(account: MySQLAccountName, database: String, privileges: [String]) {
        self.account = account
        self.database = database
        self.privileges = privileges
    }

    /// The account and the database, which has at most one.
    public var id: String { account.id + "/" + database }
}
